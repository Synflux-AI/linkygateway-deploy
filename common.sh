#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")"

fail() {
    echo "$*" >&2
    exit 1
}

# 同目录并发安装可能生成两套密钥。锁目录也用于原子替换 .env。
lock_deploy() {
    mkdir .deploy.lock 2>/dev/null || fail '无法创建 .deploy.lock，请检查权限与正在执行的部署'
    trap 'rm -f .deploy.lock/env; rmdir .deploy.lock' EXIT
}

load_env() {
    [[ -f .env ]] || fail '请先按 .env.example 创建 .env'
    chmod 600 .env
    local line
    while IFS= read -r line || [[ -n $line ]]; do
        [[ -z $line || $line == '#'* ]] && continue
        [[ $line =~ ^[A-Z][A-Z0-9_]*= ]] || fail '.env 格式应为 KEY=value'
        grep -qE "^(# )?${line%%=*}=" .env.example || fail "未知变量 ${line%%=*}"
        export "${line?}"
    done < .env
    : "${STACK_NAME:=linkygateway}" "${IMAGE_REGISTRY:=ghcr.io/synflux-ai}"
    [[ $STACK_NAME =~ ^[a-z][a-z0-9-]*$ ]] || fail '栈名须以小写字母开头，仅限小写字母、数字与短横线'
    if [[ -z ${IMAGE_TAG:-} ]]; then
        [[ -s VERSION ]] || fail '缺少交付版本 VERSION'
        IMAGE_TAG=$(<VERSION)
        export IMAGE_TAG
    fi
    if [[ ${CH_MEMORY_BYTES:-auto} == auto ]]; then
        local memory_kib
        memory_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || true)
        CH_MEMORY_BYTES=3221225472
        if [[ $memory_kib =~ ^[0-9]+$ ]] && (( memory_kib > 10 * 1024 * 1024 )); then
            CH_MEMORY_BYTES=8589934592
        fi
        export CH_MEMORY_BYTES
    fi
    [[ ${IMAGE_TAG:-} =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ ]] || fail '请在 .env 填写有效 IMAGE_TAG'
    local password
    for password in POSTGRES_PASSWORD CLICKHOUSE_PASSWORD REDIS_PASSWORD; do
        [[ ${!password:-} =~ ^([A-Za-z0-9_-]{32,})?$ ]] || fail "$password 须至少 32 位，只用字母、数字、下划线和短横线"
    done
    [[ ${ENCRYPTION_KEY:-} =~ ^([a-fA-F0-9]{64})?$ ]] || fail 'ENCRYPTION_KEY 须为 64 位十六进制'
    [[ -z ${CONSOLE_JWT_SECRET:-} || ${#CONSOLE_JWT_SECRET} -ge 32 ]] || fail 'CONSOLE_JWT_SECRET 须至少 32 位'
}

# 仅升级预检临时设为 yes，避免继承外部环境而放宽部署验收。
CHECK_CURRENT=no
infra=(postgres pgbouncer redis clickhouse)
apps=(gateway console go-worker web)
services=("${infra[@]}" "${apps[@]}" edge)

manager() {
    [[ $(docker info -f '{{.Swarm.ControlAvailable}}') == true ]] || fail '请在 Swarm 管理节点执行'
    [[ $(docker node ls -q | wc -l) -eq 1 ]] || fail '本地卷交付包仅支持单节点 Swarm'
}

image_for() {
    case $1 in
        gateway) echo "$IMAGE_REGISTRY/linkygateway:$IMAGE_TAG" ;;
        go-worker) echo "$IMAGE_REGISTRY/linkygateway-worker:$IMAGE_TAG" ;;
        console|web) echo "$IMAGE_REGISTRY/linkygateway-$1:$IMAGE_TAG" ;;
        *)
            local ref
            ref=$(awk -v name="$1:" '$1 == name {found=1} found && $1 == "image:" {print $2; exit}' stack.yml)
            if [[ -f .offline ]]; then
                ref="lg-base:${ref##*@sha256:}"
            fi
            echo "$ref"
            ;;
    esac
}

prepare_images() {
    local service image id
    for service in "${services[@]}"; do
        image=$(image_for "$service")
        if ! id=$(docker image inspect -f '{{.Id}}' "$image" 2>/dev/null); then
            [[ ! -f .offline ]] || fail "缺少离线镜像 $image"
            docker pull "$image"
            id=$(docker image inspect -f '{{.Id}}' "$image")
        fi
        # 单节点使用本地 ID，避免执行器按标签拉取。迁移、部署和验收共用这次解析。
        [[ $id =~ ^sha256:[0-9a-f]{64}$ ]] || fail "镜像 ID 无效：$image"
        export "IMAGE_ID_${service//-/_}=$id"
    done
}

target_id() {
    local key="IMAGE_ID_${1//-/_}"
    echo "${!key}"
}

# 保留 YAML 锚点及变量，由 stack deploy 只展开一次。
render_stack() {
    # Swarm config 不可变，内容变化时只更新使用该配置的服务。
    awk -v phase="${1:-full}" \
        -v edge="$(cksum < Caddyfile.edge | awk '{print $1}')" \
        -v redis="$(cksum < redis.conf | awk '{print $1}')" \
        -v ch="$(cksum < memory.xml | awk '{print $1}')" '
        {gsub(/edge_conf/, "edge_conf_" edge); gsub(/redis_conf/, "redis_conf_" redis); gsub(/ch_conf/, "ch_conf_" ch)}
        /^  [a-z-]+:$/ {service=$1; sub(/:$/, "", service); gsub(/-/, "_", service)}
        $1 == "image:" {
            id = ENVIRON["IMAGE_ID_" service]
            if (!id) exit 1
            $0 = "    image: " id
        }
        /^  gateway:$/ {skip = (phase == "infra")}
        /^networks:$/ {skip = 0}
        !skip {print}
    ' stack.yml
}

deploy() {
    local stack
    stack=$(render_stack "$1")
    docker stack deploy --resolve-image never --with-registry-auth -c - "$STACK_NAME" <<< "$stack"
}

container() {
    docker ps -q --filter "label=com.docker.swarm.service.name=${STACK_NAME}_$1" --filter status=running
}

wait_one() {
    local service=$1 expected id state actual status
    if [[ $CHECK_CURRENT == yes ]]; then
        expected=$(docker service inspect -f '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "${STACK_NAME}_$service")
        expected=$(docker image inspect -f '{{.Id}}' "$expected")
    else
        expected=$(target_id "$service")
    fi
    local deadline=$((SECONDS + 900))
    while (( SECONDS < deadline )); do
        state=$(docker service inspect -f '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}' "${STACK_NAME}_$service")
        case "$CHECK_CURRENT:$state" in
            yes:rollback_completed) ;; # 旧版本已恢复，仍需检查实际镜像和健康状态。
            *:paused|*:rollback*) fail "$service 更新异常，$state" ;;
            *:updating) sleep 2; continue ;;
        esac
        id=$(container "$service")
        if [[ -n $id && $id != *$'\n'* ]]; then
            actual=$(docker inspect -f '{{.Image}}' "$id" 2>/dev/null || true)
            status=$(docker inspect -f '{{.State.Health.Status}}' "$id" 2>/dev/null || true)
            if [[ $status == healthy && $actual == "$expected" ]]; then
                echo "$service healthy $actual"
                return
            fi
        fi
        sleep 2
    done
    docker service ps "${STACK_NAME}_$service"
    fail "$service 等待超时"
}

wait_all() {
    local service pid result=0 pids=()
    for service in "$@"; do
        wait_one "$service" &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do
        wait "$pid" || result=1
    done
    return "$result"
}

migrate() {
    export DATABASE_URL="postgresql://linkygateway:$POSTGRES_PASSWORD@postgres:5432/linkygateway"
    export CLICKHOUSE_DICT_PG_URL="$DATABASE_URL"
    docker run --rm --pull never --network "${STACK_NAME}_internal" \
        -e DATABASE_URL -e CLICKHOUSE_DICT_PG_URL -e CLICKHOUSE_ADDR=clickhouse:9000 \
        -e CLICKHOUSE_DATABASE=linkygateway -e CLICKHOUSE_USER=linkygateway \
        -e CLICKHOUSE_PASSWORD -e CLICKHOUSE_LOG_RETENTION_DAYS -e CLICKHOUSE_CONTENT_RETENTION_DAYS \
        --entrypoint migrate "$(target_id go-worker)"
}
