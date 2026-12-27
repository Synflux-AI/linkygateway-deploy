#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"

limit=$(ulimit -n)
if [[ $limit != unlimited && $limit -lt 65535 ]]; then
    ulimit -Sn 65535 2>/dev/null || true
    limit=$(ulimit -n)
fi
[[ $limit == unlimited || $limit -ge 65535 ]] || fail '请先提高 nofile 至至少 65535'
lock_deploy
require_import
config=.env
if [[ ! -e .env && ! -L .env ]]; then
    config=.deploy.lock/env
    if [[ -f .offline && -f release ]]; then
        awk -v registry="$(sed -n '2p' release)" '/^IMAGE_REGISTRY=/ {$0="IMAGE_REGISTRY=" registry} {print}' \
            .env.example > "$config"
    else
        cp .env.example "$config"
    fi
fi
load_env "$config"
prepare_images
state=$(docker info -f '{{.Swarm.LocalNodeState}}')
if [[ $state == inactive ]]; then
    docker swarm init >/dev/null
fi
manager
if docker service inspect "${STACK_NAME}_console" >/dev/null 2>&1; then
    fail '已有 console，请使用 upgrade.sh；重签链接见手册'
fi

if [[ $config != .env ]]; then mv "$config" .env; fi
tmp=.deploy.lock/env
existing=$(docker volume ls -q --filter "label=com.docker.stack.namespace=$STACK_NAME")
for key in POSTGRES_PASSWORD CLICKHOUSE_PASSWORD REDIS_PASSWORD ENCRYPTION_KEY CONSOLE_JWT_SECRET; do
    if [[ -z ${!key:-} ]]; then
        [[ -z $existing ]] || fail '发现已有数据卷，请先恢复原 .env'
        secret=$(openssl rand -hex 32)
    else
        secret=${!key}
    fi
    printf '%s=%s\n' "$key" "$secret" >> "$tmp"
done
grep -Ev '^(POSTGRES_PASSWORD|CLICKHOUSE_PASSWORD|REDIS_PASSWORD|ENCRYPTION_KEY|CONSOLE_JWT_SECRET)=' .env >> "$tmp"
mv "$tmp" .env
load_env
docker stack config -c stack.yml >/dev/null
deploy infra
wait_all "${infra[@]}"
migrate
deploy full
wait_all "${services[@]}"
if [[ -n ${CONSOLE_BOOTSTRAP_ADMIN_EMAIL:-} ]]; then
    docker exec "$(container console)" console setup-link -email "$CONSOLE_BOOTSTRAP_ADMIN_EMAIL"
else
    ip=$(ip -o -4 addr show scope global 2>/dev/null | awk '$2 !~ /^(lo|docker|br-|veth)/ && !found {split($4,a,"/"); print a[1]; found=1}' || true)
    if [[ -z $ip ]]; then
        ip=$(hostname -I 2>/dev/null | awk '{for(i=1;i<=NF;i++) if ($i ~ /^[0-9]+[.]/ && $i !~ /^127[.]/) {print $i; exit}}' || true)
    fi
    address="http://${ip:-<服务器IP>}"
    if [[ ${HTTP_PORT:-80} != 80 ]]; then address+=":$HTTP_PORT"; fi
    if [[ ${SITE_ADDRESS:-:80} != :80 ]]; then address="https://$SITE_ADDRESS"; fi
    echo "打开 ${CONSOLE_FRONTEND_URL:-$address} 完成首个管理员创建与初始化。"
fi
