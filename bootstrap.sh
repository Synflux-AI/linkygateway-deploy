#!/usr/bin/env bash
set -euo pipefail
umask 077

for tool in docker openssl curl; do
    command -v "$tool" >/dev/null || { echo "请先安装 $tool" >&2; exit 1; }
done
docker info >/dev/null
base=https://raw.githubusercontent.com/Synflux-AI/linkygateway-deploy/main
mkdir -p -- "${INSTALL_DIR:-/opt/linkygateway}"
cd -- "${INSTALL_DIR:-/opt/linkygateway}"
require_empty() {
    local entry
    entry=$(find . -mindepth 1 -maxdepth 1 ! -name "$1" -print -quit)
    if [[ -n $entry ]]; then
        echo '安装目录非空。请指定空的 INSTALL_DIR，或进入已有交付目录直接运行 ./install.sh。' >&2
        exit 1
    fi
}
require_empty ''
stage=$(mktemp -d .bootstrap.XXXXXX)
trap 'rm -rf -- "$stage"' EXIT
files=(VERSION .env.example README.md stack.yml memory.xml redis.conf Caddyfile.edge nginx.example.conf
       bootstrap.sh common.sh install.sh upgrade.sh backup.sh restore.sh doctor.sh export-offline.sh load-offline.sh layers.py)
for file in "${files[@]}"; do
    curl -fsSL --retry 3 "$base/$file" -o "$stage/$file"
done
if [[ -n ${VERSION:-} ]]; then
    [[ $VERSION =~ ^v[0-9]+[.][0-9]+[.][0-9]+$ ]] || { echo 'VERSION 应使用 vX.Y.Z 格式' >&2; exit 1; }
    printf '%s\n' "$VERSION" > "$stage/VERSION"
fi
chmod +x "$stage"/*.sh
require_empty "$stage"
# 暂存目录与目标同盘。即使复查后出现同名文件，硬链接也会失败并保留原文件。
for file in "${files[@]}"; do
    ln "$stage/$file" .
done
./install.sh
