#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"

files=(VERSION .env.example README.md stack.yml memory.xml redis.conf Caddyfile.edge nginx.example.conf
       bootstrap.sh common.sh install.sh upgrade.sh backup.sh doctor.sh export-offline.sh load-offline.sh)
stable='^v[0-9]+[.][0-9]+[.][0-9]+$'
base=${DEPLOY_REPO_RAW_BASE:-https://raw.githubusercontent.com/Synflux-AI/linkygateway-deploy}
sync=yes
target=
backup=.deploy.lock/previous
restore=no
cleanup() {
    local file
    if [[ $restore == yes ]]; then
        for file in "${files[@]}"; do
            if [[ -f $backup/$file ]]; then
                mv -f "$backup/$file" "$file"
            else
                rm -f "$file"
            fi
        done
    fi
    rm -rf .deploy.lock/bundle "$backup"
    rm -f .deploy.lock/env .deploy.lock/owner
    rmdir .deploy.lock
}
forward_signal() {
    pending=$1
    if [[ -n $CHILD_PID ]]; then
        kill -s "$1" "$CHILD_PID" 2>/dev/null || true
    fi
}

run_synced() {
    local CHILD_PID='' pending='' status
    trap 'forward_signal TERM' TERM
    trap 'forward_signal INT' INT
    trap 'forward_signal HUP' HUP
    # Bash 默认让后台任务忽略 INT，启动新版入口前恢复信号处理。
    (trap - INT; exec ./upgrade.sh --synced "$target") &
    CHILD_PID=$!
    if [[ -n $pending ]]; then forward_signal "$pending"; fi
    # 信号会中断 wait。继续持锁，直到拿到子进程自己的退出码。
    while true; do
        pending=
        status=0
        wait "$CHILD_PID" || status=$?
        [[ -n $pending && $status -gt 128 ]] || break
    done
    trap '' TERM INT HUP
    if (( status == 0 )); then restore=no; fi
    exit "$status"
}

if [[ ${1:-} == --synced ]]; then
    # 外层持锁并保留备份，即使新版入口启动失败也能恢复。
    [[ -f .deploy.lock/owner && $(<.deploy.lock/owner) == "$PPID" ]] || fail '无效的升级锁'
    sync=no
    shift
else
    lock_deploy
    trap cleanup EXIT
fi
for arg in "$@"; do
    case $arg in
        --no-sync) sync=no ;;
        latest) fail '不支持 latest 标签；直接运行 ./upgrade.sh 即可自动升级到最新稳定版，或指定具体版本（如 ./upgrade.sh v0.1.78）。' ;;
        *)
            [[ -z $target && $arg =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ ]] || fail '用法：./upgrade.sh [--no-sync] [版本标签]'
            target=$arg ;;
    esac
done
unset IMAGE_TAG
load_env
manager
docker service inspect "${STACK_NAME}_console" >/dev/null
[[ ! -f .offline ]] || sync=no

current_healthy() {
    local service id image
    for service in "${apps[@]}"; do
        id=$(container "$service") || return 1
        image=$(docker image inspect -f '{{.Id}}' "$(image_for "$service")") || return 1
        [[ -n $id && $id != *$'\n'* && $(docker inspect -f '{{.Image}} {{.State.Health.Status}}' "$id") == "$image healthy" ]] || return 1
    done
}

if [[ -z $target ]]; then
    if [[ $sync == yes ]]; then
        target=$(curl -fsSL --retry 3 "$base/main/VERSION")
    else
        target=$(<VERSION)
    fi
    [[ $target =~ $stable ]] || fail 'VERSION 应使用 vX.Y.Z 格式'
    if [[ $target == "$IMAGE_TAG" && -f VERSION && $(<VERSION) == "$target" ]] && current_healthy; then
        echo "当前已是最新版本 ${target}，无需升级"
        exit 0
    fi
fi

if [[ $sync == yes && $target =~ $stable ]]; then
    stage=.deploy.lock/bundle
    mkdir "$stage"
    for file in "${files[@]}"; do
        [[ ! -d $file && ! -L $file ]] || fail "托管路径异常：$file"
        curl -fsSL --retry 3 "$base/$target/$file" -o "$stage/$file"
        [[ -s $stage/$file ]] || fail "交付文件为空：$file"
    done
    [[ $(<"$stage/VERSION") == "$target" ]] || fail '交付版本不匹配'
    for script in "$stage"/*.sh; do bash -n "$script"; done
    chmod +x "$stage"/*.sh
    mkdir "$backup"
    for file in "${files[@]}"; do
        if [[ -f $file ]]; then cp -p "$file" "$backup/$file"; fi
    done
    restore=yes
    for file in "${files[@]}"; do mv -f "$stage/$file" "$file"; done
    if [[ $target != v0.1.77 ]] || grep -q -- '--synced' upgrade.sh; then
        echo "$$" > .deploy.lock/owner
        run_synced
    fi
    # v0.1.77 的入口只接受单个标签。沿用当前锁与升级流程，加载旧版部署函数。
    source ./common.sh
    load_env
fi
export IMAGE_TAG=$target
docker stack config -c stack.yml >/dev/null
prepare_images
CHECK_CURRENT=yes wait_all "${infra[@]}"
migrate
deploy full
wait_all "${services[@]}"
tmp=.deploy.lock/env
awk -v tag="IMAGE_TAG=$IMAGE_TAG" '/^IMAGE_TAG=/ {$0=tag; found=1} {print} END {if (!found) print tag}' .env > "$tmp"
mv "$tmp" .env
restore=no
