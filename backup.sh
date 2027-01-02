#!/usr/bin/env bash
set +x
set -euo pipefail
ulimit -c 0
source "$(dirname "$0")/common.sh"

cleanup() {
    local status=$?
    trap '' INT HUP TERM
    if [[ -n ${tmp:-} ]]; then rm -f "$tmp"; fi
    if [[ -f .deploy.lock/paused ]]; then
        echo '恢复服务并等待健康检查。' >&2
        if ! resume_services; then
            fail '恢复服务失败。请排除故障后执行 ./backup.sh --resume'
        fi
    fi
    rm -rf .deploy.lock
    exit "$status"
}

if [[ ${1:-} == --resume ]]; then
    load_env
    manager
    [[ -f .deploy.lock/paused && $(<.deploy.lock/paused) == "$STACK_NAME" ]] || fail '未找到本栈维护标记'
    owner=$(<.deploy.lock/backup-pid)
    if [[ $owner =~ ^[0-9]+$ ]] && kill -0 "$owner" 2>/dev/null; then fail '备份进程仍在运行'; fi
    echo "$$" > .deploy.lock/backup-pid
    resume_services || fail '恢复服务失败，请检查 Docker 和服务状态后重试'
    rm -rf .deploy.lock
    exit
fi
(( $# == 0 )) || fail '用法：./backup.sh 或 ./backup.sh --resume'
lock_deploy
tmp=
trap cleanup EXIT
trap 'exit 1' INT HUP TERM
echo "$$" > .deploy.lock/backup-pid
snapshot_tools
command -v timeout >/dev/null || fail '请安装 timeout'
[[ -f backup.agepub && ! -L backup.agepub ]] || fail '首次备份请按手册在独立介质生成 age 密钥，仅将公钥放到 backup.agepub'
recipient=$(<backup.agepub)
[[ $recipient =~ ^age1[a-z0-9]+$ ]] || fail 'backup.agepub 应仅含一个 age 公钥'
"$age_bin" -r "$recipient" </dev/null >/dev/null 2>&1 || fail 'age 公钥无效'
load_env
if [[ -n ${BACKUP_KEEP_COUNT:-} && ! $BACKUP_KEEP_COUNT =~ ^[0-9]+$ ]]; then
    fail 'BACKUP_KEEP_COUNT 须为空或非负整数'
fi
for field in POSTGRES_PASSWORD REDIS_PASSWORD CLICKHOUSE_PASSWORD ENCRYPTION_KEY CONSOLE_JWT_SECRET; do
    grep -q "^$field=." .env || fail "请将 $field 保存在 .env"
    export -n "${field?}"
done
manager
snapshot_images
for file in "${snapshot_config[@]}"; do
    [[ -s $file && ! -L $file ]] || fail "备份文件异常：$file"
done
[[ ! -L backups ]] || fail '备份目录异常'
mkdir -p backups
chmod 700 backups
tmp=$(mktemp backups/.partial.XXXXXXXX)
archive="backups/$STACK_NAME-$(date -u +%Y%m%dT%H%M%SZ)-${tmp##*.}.tar.gz.age"

# 核对实际挂载，避免 Docker 在卷名错误时悄悄新建空卷。敏感配置只在 shell 内比较。
for service in "${services[@]}"; do
    spec=$(docker service inspect -f '{{.Spec.Mode.Replicated.Replicas}} {{index .Spec.Labels "com.docker.stack.namespace"}}{{if .UpdateStatus}} {{.UpdateStatus.State}}{{end}}' "${STACK_NAME}_$service")
    [[ $spec == "1 $STACK_NAME" || $spec == "1 $STACK_NAME completed" ]] || fail "$service 栈名、副本数或更新状态异常"
    id=$(container "$service")
    [[ -n $id && $id != *$'\n'* ]] || fail "$service 副本异常"
    state=$(docker inspect -f '{{.Image}} {{.State.Health.Status}}' "$id")
    [[ $state == "$(target_id "$service") healthy" ]] || fail "$service 镜像或健康状态不一致"
    case $service in
        postgres) volume=pg_data; credential=POSTGRES_PASSWORD ;;
        redis) volume=redis_data; credential=REDISCLI_AUTH ;;
        clickhouse) volume=ch_data; credential=CLICKHOUSE_PASSWORD ;;
        gateway) volume=gateway_wal; credential=ENCRYPTION_KEY ;;
        go-worker) volume=worker_data; credential=ENCRYPTION_KEY ;;
        edge) volume=certs; credential= ;;
        console) volume=; credential=CONSOLE_JWT_SECRET ;;
        *) continue ;;
    esac
    if [[ -n $volume ]]; then
        actual=$(docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Name}}{{end}}{{end}}' "$id")
        [[ $actual == "${STACK_NAME}_$volume" ]] || fail "$service 卷与交付配置不一致"
    fi
    if [[ -n $credential ]]; then
        field=$credential
        if [[ $field == REDISCLI_AUTH ]]; then field=REDIS_PASSWORD; fi
        raw=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$id")
        [[ -n ${!field:-} && $'\n'$raw$'\n' == *$'\n'"$credential=${!field}"$'\n'* ]] || fail "$service 密钥与 .env 不一致"
        unset raw
    fi
done

# 停机前预检备份目标分区剩余空间：估算 6 个卷实际占用并留 20% + 100 MiB 安全余量，不足则直接中止。
snapshot_mounts ',readonly'
volume_kib=$(docker run "${mounts[@]}" "$(target_id archive)" sh -ec '
    sum=0
    for dir in "$@"; do
        kb=$(du -sk "$dir" 2>/dev/null | cut -f1 || true)
        sum=$((sum + ${kb:-0}))
    done
    echo "$sum"
' sh "${snapshot_volumes[@]}") || fail '无法估算待备份卷占用空间，未进入维护窗口'
avail_kib=$(df -Pk backups | awk 'NR==2 {print $4}') || fail '无法读取备份目录可用空间，未进入维护窗口'
[[ $volume_kib =~ ^[0-9]+$ && $avail_kib =~ ^[0-9]+$ ]] || fail '磁盘空间预检输出异常，未进入维护窗口'
required_kib=$(( volume_kib + volume_kib / 5 + 102400 ))
if (( avail_kib < required_kib )); then
    fail "备份目标分区可用空间不足（可用 ${avail_kib} KiB，预估至少需要 ${required_kib} KiB），已中止且未进入维护窗口"
fi

echo '进入维护窗口，等待现有请求结束。' >&2
echo "$STACK_NAME" > .deploy.lock/paused
quiesce
stop_group pgbouncer
snapshot_ch >> .deploy.lock/images
redis_barrier
stop_group redis postgres clickhouse

for volume in "${snapshot_volumes[@]}"; do
    docker volume inspect "${STACK_NAME}_$volume" >/dev/null
    writers=$(docker ps -q --filter "volume=${STACK_NAME}_$volume")
    [[ -z $writers ]] || fail "$volume 仍在使用"
done
snapshot_mounts ',readonly'
for file in "${snapshot_config[@]}"; do
    mounts+=(--mount "type=bind,src=$PWD/$file,dst=/snapshot/$file,readonly")
done
mounts+=(--mount "type=bind,src=$PWD/.deploy.lock/images,dst=/snapshot/images,readonly")
# 只读挂载冷卷。去重标记有时限，拒绝把仍会回放的请求跨期带回。
docker run "${mounts[@]}" "$(target_id archive)" sh -ec '
    pending=$(find gateway_wal -name "requestlog*-*.wal" -size +0c -print -quit)
    test -z "$pending" || { echo "网关 WAL 未排空，请待正常回放后重试" >&2; exit 1; }
    test -s pg_data/PG_VERSION && test -s redis_data/appendonlydir/appendonly.aof.manifest &&
        test -d ch_data/metadata || exit 1
    exec tar --numeric-owner -cf - "$@" images
' sh "${snapshot_config[@]}" "${snapshot_volumes[@]}" | gzip -1 | "$age_bin" -r "$recipient" > "$tmp"
[[ -s $tmp ]] || fail '备份为空'
resume_services || fail '恢复服务失败，请检查 Docker 和服务状态'
rm .deploy.lock/paused
digest=$(sha256sum < "$tmp")
ln "$tmp" "$archive"
verified=$(sha256sum < "$archive")
[[ -s $archive && $verified == "$digest" ]] || fail '备份归档校验失败，保留全部旧备份'
printf '%s  %s\n' "${digest%% *}" "$archive"

# 仅在新备份落盘且 SHA-256 校验通过后，按 BACKUP_KEEP_COUNT 清理最旧的同格式归档。
if [[ -n ${BACKUP_KEEP_COUNT:-} ]] && (( BACKUP_KEEP_COUNT > 0 )); then
    old_archives=()
    while IFS= read -r path; do
        [[ -n $path ]] && old_archives+=("$path")
    done < <(LC_ALL=C compgen -G "backups/${STACK_NAME}-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z-*.tar.gz.age" | LC_ALL=C sort || true)
    total=${#old_archives[@]}
    if (( total > BACKUP_KEEP_COUNT )); then
        remove_count=$(( total - BACKUP_KEEP_COUNT ))
        for (( i = 0; i < remove_count; i++ )); do
            candidate=${old_archives[i]}
            [[ $candidate == "$archive" ]] && continue
            rm -f -- "$candidate"
            echo "已清理超出保留份数（${BACKUP_KEEP_COUNT}）的旧备份：$candidate" >&2
        done
    fi
fi
