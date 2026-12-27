#!/usr/bin/env bash
set +x
set -euo pipefail
ulimit -c 0
source "$(dirname "$0")/common.sh"

lock_deploy restore
attempt=
owner() {
    docker volume inspect -f '{{index .Labels "com.linkygateway.restore"}}' "${STACK_NAME}_$1"
}

cleanup() {
    local status=$? volume
    trap '' INT HUP TERM
    # 仅清理本次尚未交给服务的卷。部署开始后只能继续启动，严禁重复解包。
    if [[ -n $attempt && ! -e .restore-ready ]]; then
        for volume in "${snapshot_volumes[@]}"; do
            if [[ $(owner "$volume" 2>/dev/null) == "$attempt" ]]; then
                docker volume rm "${STACK_NAME}_$volume" >/dev/null || echo "$volume 仍被占用，请检查残留卷" >&2
            fi
        done
    fi
    rm -rf .deploy.lock
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' INT HUP TERM

check_empty() {
    local kind names
    for kind in service volume network config; do
        names=$(docker "$kind" ls --format '{{.Name}}')
        if grep -q "^${STACK_NAME}_" <<< "$names"; then
            fail "已存在同名 ${kind}，请在空机恢复"
        fi
    done
}

decrypt() {
    "$age_bin" -d -i "$identity" < "$archive" 2>/dev/null | gzip -dc
}

check_postgres() {
    local id result
    id=$(healthy_container postgres "$(target_id postgres)") ||
        fail 'postgres 版本、副本或健康状态异常，排障后执行 ./restore.sh --resume'
    if ! result=$(docker exec "$id" psql -XAtq -U linkygateway -v ON_ERROR_STOP=1 \
        -c "SET statement_timeout = '15s'" -c 'SELECT EXISTS (SELECT 1 FROM users)') ||
        [[ $result != t && $result != f ]]; then
        fail 'postgres 用户表查询失败，排障后执行 ./restore.sh --resume'
    fi
}

start_stack() {
    local volume token service
    token=$(<.restore-ready/attempt)
    [[ $token =~ ^[a-f0-9]{32}$ ]] || fail '恢复标记异常'
    for volume in "${snapshot_volumes[@]}"; do
        [[ $(owner "$volume") == "$token" ]] || fail "$volume 与本次恢复不匹配"
    done
    if [[ ! -e .env ]]; then ln .restore-ready/.env .env; fi
    if [[ ! -e backup.agepub ]]; then ln .restore-ready/backup.agepub backup.agepub; fi
    sha256sum -c .restore-ready/config >/dev/null || fail '已恢复的配置发生变化'
    deploy infra
    wait_all "${infra[@]}"
    check_postgres
    aof_healthy "$(container redis)" || fail 'Redis AOF 异常'
    snapshot_ch >> .deploy.lock/images
    if [[ $format == cold-v2 ]]; then
        cmp -s .restore-ready/images .deploy.lock/images || fail 'ClickHouse 迁移或表清单与备份不一致'
    fi
    deploy full
    wait_all "${services[@]}"
    # 并行等待中先返回的服务可能已失效。按部署时锁定的镜像逐项复核，最后在已核验的 PG 容器读用户表。
    for service in "${services[@]}"; do
        [[ $service == postgres ]] && continue
        healthy_container "$service" "$(target_id "$service")" >/dev/null ||
            fail "$service 版本、副本或健康状态异常，排障后执行 ./restore.sh --resume"
    done
    check_postgres
    rm -rf .restore-ready
    echo '恢复完成。请运行 ./doctor.sh 并核对业务数据后开放访问。'
}

check_images() {
    snapshot_images
    format=$(head -n 1 "$1/images")
    # 早期演练包只有镜像指纹。新版末行为源端 ClickHouse 指纹，基础服务启动后比对。
    if [[ $format == cold-v1 ]]; then
        sed '1s/cold-v1/cold-v2/' "$1/images"
    else
        sed '$d' "$1/images"
    fi > .deploy.lock/expected
    if ! cmp -s .deploy.lock/expected .deploy.lock/images; then
        snapshot_manifest legacy_identity
        cmp -s .deploy.lock/expected .deploy.lock/images || fail '镜像或版本与备份不一致'
    fi
}

manager
if [[ ${1:-} == --resume ]]; then
    [[ -d .restore-ready && ! -L .restore-ready ]] || fail '缺少已完成解包的恢复标记'
    load_env .restore-ready/.env
    check_images .restore-ready
    start_stack
    exit
fi

(( $# == 3 )) || fail '用法：./restore.sh 备份文件 私钥文件 可信的SHA256值'
archive=$1
identity=$2
for path in .env backup.agepub .restore-ready; do
    [[ ! -e $path && ! -L $path ]] || fail "已有 ${path}，请使用空交付目录"
done
snapshot_tools
[[ -f $archive && -f $identity && $3 =~ ^[0-9a-f]{64}$ ]] || fail '请检查备份、私钥文件与摘要'
[[ $(sha256sum < "$archive") == "$3  -" ]] || fail '备份摘要不匹配'
ready=.deploy.lock/ready
mkdir "$ready"
# 完整读到归档末尾并通过 age 认证后才允许建卷。只在私有目录内取出固定的配置文件。
decrypt | tar -xf - -C "$ready" "${snapshot_config[@]}" images 2>/dev/null || fail '私钥、认证或归档校验失败'
for file in "${snapshot_config[@]}" images; do
    [[ -s $ready/$file && ! -L $ready/$file ]] || fail "备份缺少 $file"
    case $file in
        .env|backup.agepub|images) continue ;;
    esac
    cmp -s "$ready/$file" "$file" || fail "请准备与备份一致的 $file"
done
load_env "$ready/.env"
check_empty
docker stack config -c stack.yml >/dev/null
check_images "$ready"
(cd "$ready" && sha256sum "${snapshot_config[@]}") > "$ready/config"
attempt=$(openssl rand -hex 16)
echo "$attempt" > "$ready/attempt"
for volume in "${snapshot_volumes[@]}"; do
    docker volume create --label "com.docker.stack.namespace=$STACK_NAME" \
        --label "com.linkygateway.restore=$attempt" "${STACK_NAME}_$volume" >/dev/null
    [[ $(owner "$volume") == "$attempt" ]] || fail "$volume 已被占用"
done
snapshot_mounts ''
decrypt | docker run -i "${mounts[@]}" "$(target_id archive)" sh -ec '
    tar --numeric-owner -xpf - "$@"
    test -s pg_data/PG_VERSION
    test -s redis_data/appendonlydir/appendonly.aof.manifest
    test -d ch_data/metadata
' sh "${snapshot_volumes[@]}"
mv "$ready" .restore-ready
attempt=
start_stack
