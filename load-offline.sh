#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"

[[ -f release && -f image-ids && -f images.tar ]] || fail '请在解压的交付目录运行'
[[ $(docker info -f '{{.Architecture}}') == "$(sed -n '1p' release)" ]] || fail '镜像与 Docker 主机架构不一致'
IMAGE_REGISTRY=$(sed -n '2p' release)
IMAGE_TAG=$(sed -n '3p' release)
docker load -i images.tar
tmp=$(mktemp .ids.XXXXXX)
trap 'rm -f "$tmp"' EXIT
for service in "${services[@]}"; do
    image=$(image_for "$service")
    if [[ $image == *@sha256:* ]]; then
        image="lg-base:${image##*@sha256:}"
    fi
    docker image inspect -f '{{.Id}}' "$image" >> "$tmp"
done
cmp -s image-ids "$tmp" || fail '导入镜像 ID 与交付清单不符'
touch .offline
echo "已导入 IMAGE_REGISTRY=$IMAGE_REGISTRY IMAGE_TAG=$IMAGE_TAG"
