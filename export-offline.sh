#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"

lock_deploy
mode=full
case ${1:-} in
    --apps|--base) mode=${1#--}; shift ;;
esac
if [[ $mode != base ]]; then
    load_env
    [[ $IMAGE_TAG =~ ^v[0-9]+[.][0-9]+[.][0-9]+$ ]] || fail '请指定实际发布版本 vX.Y.Z'
    [[ $(<VERSION) == UNRELEASED || $(<VERSION) == "$IMAGE_TAG" ]] || fail 'VERSION 与 IMAGE_TAG 不一致'
fi
host=$(docker info -f '{{.Architecture}}')
arch=$(linux_arch "$host")
if (( $# )); then
    [[ $# == 1 && $1 =~ ^linux/(amd64|arm64)$ ]] || fail '用法：./export-offline.sh [--apps|--base] [linux/amd64|linux/arm64]'
    arch=${1#linux/}
    set -- --platform "$1"
fi
tmp=.deploy.lock
trap 'rm -rf "$tmp"' EXIT
if [[ $mode == base ]]; then
    dir=base
    archive="linkygateway-base-$arch.tar.gz"
    mkdir "$tmp/$dir"
    printf '%s\n' "$arch" > "$tmp/$dir/platform"
    selection=("${public[@]}")
else
    dir=selfhost
    archive="linkygateway-$IMAGE_TAG-$arch.tar.gz"
    if [[ $mode == apps ]]; then archive="linkygateway-apps-$IMAGE_TAG-$arch.tar.gz"; fi
    mkdir "$tmp/$dir"
    # 显式白名单，杜绝带出 .env、证书或备份。
    for file in "${bundle_files[@]}"; do
        [[ -s $file && ! -L $file ]] || fail "交付文件异常：$file"
    done
    for field in POSTGRES_PASSWORD REDIS_PASSWORD CLICKHOUSE_PASSWORD ENCRYPTION_KEY CONSOLE_JWT_SECRET; do
        grep -qx "$field=" .env.example || fail '密钥模板异常'
    done
    cp "${bundle_files[@]}" "$tmp/$dir/"
    printf '%s\n' "$IMAGE_TAG" > "$tmp/$dir/VERSION"
    printf '%s\n' "$arch" "$IMAGE_REGISTRY" "$IMAGE_TAG" "offline-v2 $mode" > "$tmp/$dir/release"
    selection=("${delivery[@]}")
fi
dest=$tmp/$dir
if [[ $mode != apps ]]; then
    if [[ -f age.tar.gz ]]; then
        cp age.tar.gz "$dest/"
    else
        [[ ! -f .offline ]] || fail '缺少离线 age.tar.gz'
        fetch_age "$arch" "$dest/age.tar.gz"
    fi
    verify_age "$arch" "$dest/age.tar.gz"
fi
images=()
for service in "${selection[@]}"; do
    image=$(image_for "$service")
    if ! docker image inspect "$@" "$image" >/dev/null 2>&1; then
        [[ ! -f .offline ]] || fail "缺少离线镜像 $image"
        docker pull "$@" "$image" >&2
    fi
    actual=$(docker image inspect "$@" -f '{{.Os}}/{{.Architecture}}' "$image")
    [[ $actual == "linux/$arch" ]] || fail "$service 的镜像架构不匹配"
    if [[ $service == web ]]; then verify_web "$image" "$@"; fi
    image_identity "$@" "$image" >> "$dest/image-ids"
    case $service in
        gateway|console|go-worker|web) ;;
        *)
            if [[ $mode == apps ]]; then
                if [[ $service == edge ]]; then docker save "$@" -o "$tmp/edge.tar" "$image"; fi
                continue
            fi
            # 经典 Docker image store 经 save/load 会丢失 RepoDigests。
            if [[ $image == *@sha256:* ]]; then
                alias_name="lg-base:${image##*@sha256:}"
                docker tag "$image" "$alias_name"
                image=$alias_name
            fi ;;
    esac
    images+=("$image")
done
if [[ $mode == apps ]]; then
    docker save "$@" -o "$tmp/images.tar" "${images[@]}"
    python3 layers.py pack "$tmp/images.tar" "$tmp/edge.tar" "$dest/apps.tar"
else
    docker save "$@" -o "$dest/images.tar" "${images[@]}"
fi
(cd "$dest" && bundle_checksums "$mode") > "$dest/checksums"
COPYFILE_DISABLE=1 tar --format ustar -czf "$tmp/bundle" -C "$tmp" "$dir"
ln "$tmp/bundle" "$archive"
echo "$archive"
