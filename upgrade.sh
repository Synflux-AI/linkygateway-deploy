#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"

lock_deploy
load_env
manager
[[ ${1:-} =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ ]] || fail '用法：./upgrade.sh 新版本标签'
docker service inspect "${STACK_NAME}_console" >/dev/null
export IMAGE_TAG=$1
docker stack config -c stack.yml >/dev/null
prepare_images
CHECK_CURRENT=yes wait_all "${infra[@]}"
migrate
deploy full
wait_all "${services[@]}"
tmp=.deploy.lock/env
sed "s/^IMAGE_TAG=.*/IMAGE_TAG=$IMAGE_TAG/" .env > "$tmp"
mv "$tmp" .env
