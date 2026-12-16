#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"

load_env
prepare_images
arch=$(docker info -f '{{.Architecture}}')
archive="linkygateway-$IMAGE_TAG-$arch.tar.gz"
tmp=$(mktemp -d .export.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/selfhost"
# 显式白名单，杜绝带出 .env、证书或备份。
cp .env.example README.md stack.yml memory.xml redis.conf Caddyfile.edge nginx.example.conf \
    common.sh install.sh upgrade.sh doctor.sh backup.sh export-offline.sh load-offline.sh "$tmp/selfhost/"
printf '%s\n' "$IMAGE_TAG" > "$tmp/selfhost/VERSION"
images=()
for service in "${services[@]}"; do
    image=$(image_for "$service")
    # 经典 Docker image store 经 save/load 会丢失 RepoDigests。
    if [[ $image == *@sha256:* ]]; then
        alias_name="lg-base:${image##*@sha256:}"
        docker tag "$image" "$alias_name"
        image=$alias_name
    fi
    images+=("$image")
    docker image inspect -f '{{.Id}}' "$image" >> "$tmp/selfhost/image-ids"
done
printf '%s\n' "$arch" "$IMAGE_REGISTRY" "$IMAGE_TAG" > "$tmp/selfhost/release"
docker save -o "$tmp/selfhost/images.tar" "${images[@]}"
COPYFILE_DISABLE=1 tar -czf "$tmp/bundle" -C "$tmp" selfhost
mv "$tmp/bundle" "$archive"
echo "$archive"
