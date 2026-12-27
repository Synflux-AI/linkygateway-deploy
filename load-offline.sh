#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"

repair=no
if [[ $# == 1 && $1 == --repair-tools ]]; then
    lock_deploy restore
    repair=yes
    shift
else
    lock_deploy
fi
tmp=.deploy.lock
trap 'rm -rf "$tmp"' EXIT
[[ -f release && -f image-ids && -x restore.sh ]] || fail '请在解压的交付目录运行'
host=$(docker info -f '{{.Architecture}}')
arch=$(linux_arch "$host")
[[ $arch == "$(sed -n '1p' release)" ]] || fail '镜像与 Docker 主机架构不一致'
IMAGE_REGISTRY=$(sed -n '2p' release)
IMAGE_TAG=$(sed -n '3p' release)
[[ $IMAGE_TAG =~ ^v[0-9]+[.][0-9]+[.][0-9]+$ && $IMAGE_TAG == "$(<VERSION)" ]] || fail '交付版本不一致'
kind=$(bundle_type)
if [[ $repair == no ]]; then
    if [[ -s .offline ]]; then
        sha256sum checksums | cmp -s - <(grep '  checksums$' .offline) || fail '交付清单已变化，请在空目录解压原包'
    fi
    bundle_checksums "$kind" | cmp -s - checksums || fail '交付包损坏，请重新校验、解压'
fi
pull=no
base=
case $#:${1:-} in
    0:) ;;
    1:--pull) pull=yes ;;
    2:--base) base=$2; [[ -d $base ]] || fail '请指定解压的基础包目录' ;;
    *) fail '用法：./load-offline.sh [--pull|--base ../base]' ;;
esac

# 应用包的清单也锁定公共镜像，不能仅凭本地标签决定复用。
matches() {
    local actual
    actual=$(image_identity "$1" 2>/dev/null) && [[ $actual == "$2" ]]
}

prepare_public() {
    local service ref alias_name expected
    while read -r service expected; do
        ref=$(public_ref "$service")
        alias_name="lg-base:${ref##*@sha256:}"
        if matches "$alias_name" "$expected"; then continue; fi
        if ! matches "$ref" "$expected"; then
            [[ $pull == yes ]] || fail "缺少匹配的 linux/$arch 镜像 ${ref}，请预拉、使用 --base 或 --pull 重试"
            docker pull "$ref" || fail "拉取 $ref 失败，请检查 Docker 出口后重试或使用 --base"
            matches "$ref" "$expected" || fail "$service 版本、架构或镜像内容不符，请核对后重试或使用 --base"
        fi
        docker tag "$ref" "$alias_name"
    done < "$tmp/public"
}

if [[ $repair == yes ]]; then
    [[ -s .offline ]] || fail '请在已导入的同版目录补齐工具'
elif [[ $kind == apps ]]; then
    command -v python3 >/dev/null || fail '应用包需要 Python 3，请安装或使用完整离线包'
    paste -d ' ' <(printf '%s\n' "${delivery[@]}") image-ids |
        awk '$1 !~ /^(gateway|console|go-worker|web)$/' > "$tmp/public"
    if [[ -n $base ]]; then
        (cd "$base" && bundle_checksums base | cmp -s - checksums) || fail '基础包损坏，请重新校验、解压'
        [[ $(<"$base/platform") == "$arch" ]] || fail '基础包架构不匹配'
        cut -d ' ' -f2 "$tmp/public" | cmp -s - "$base/image-ids" || fail '基础包版本不匹配，请按本包 stack.yml 重新导出'
        cp "$base/age.tar.gz" "$tmp/age.tar.gz"
    elif [[ ! -f age.tar.gz ]]; then
        [[ $pull == yes ]] || fail '请预置 age.tar.gz，或使用 --base、--pull 重试'
        fetch_age "$arch" "$tmp/age.tar.gz"
    fi
elif (( $# )); then
    fail '完整离线包请直接执行 ./load-offline.sh'
fi
archive=age.tar.gz
if [[ -f $tmp/age.tar.gz ]]; then archive=$tmp/age.tar.gz; fi
verify_age "$arch" "$archive"
tar -xzf "$archive" -C "$tmp" age/age age/age-keygen age/LICENSE
[[ ! -L age ]] || fail 'age 目录异常'
for file in age/age age/age-keygen age/LICENSE .offline; do
    [[ ! -d $file && ! -L $file ]] || fail "路径异常：$file"
done
if [[ $repair == yes ]]; then
    verify_imported_bundle "$kind" "$tmp" || fail '原包或工具与导入记录不符，请核对原始交付摘要'
    mkdir -p age
    mv -f "$tmp"/age/* age/
    echo '同版工具已补齐。若正在恢复，请继续执行 ./restore.sh --resume'
    exit 0
fi
if [[ $kind == apps ]]; then
    if [[ -n $base ]]; then docker load -i "$base/images.tar"; fi
    prepare_public
    edge=$(public_ref edge)
    docker save -o "$tmp/edge.tar" "lg-base:${edge##*@sha256:}"
    python3 layers.py load apps.tar "$tmp/edge.tar" "$tmp/images.tar" || fail '共享层还原失败，请核对应用包与基础包'
    docker load -i "$tmp/images.tar"
else
    docker load -i images.tar
fi
for service in "${delivery[@]}"; do
    image=$(image_for "$service")
    if [[ $image == *@sha256:* ]]; then
        image="lg-base:${image##*@sha256:}"
    fi
    image_identity "$image" >> "$tmp/ids"
done
cmp -s image-ids "$tmp/ids" || fail '导入镜像与交付清单不符，请核对版本和架构后重新导入'
verify_web "$(image_for web)"
if [[ $archive != age.tar.gz ]]; then mv "$archive" age.tar.gz; fi
offline_record "$kind" "$tmp" > "$tmp/verified"
mkdir -p age
mv -f "$tmp"/age/* age/
mv "$tmp/verified" .offline
echo "已导入 IMAGE_REGISTRY=$IMAGE_REGISTRY IMAGE_TAG=$IMAGE_TAG"
