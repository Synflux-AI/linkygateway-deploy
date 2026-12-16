#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"

load_env
manager
echo '备份包含明文 .env 和 ENCRYPTION_KEY，请加密后异机保管。丢失密钥将无法解密上游凭据。' >&2
mkdir -p backups
tmp=$(mktemp -d backups/.backup.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
cp .env "$tmp/.env"
docker exec "$(container postgres)" pg_dump -U linkygateway -Fc linkygateway > "$tmp/postgres.dump"
redis=$(container redis)
rdb=/tmp/backup-$$.rdb
docker exec "$redis" redis-cli --rdb "$rdb"
docker exec "$redis" cat "$rdb" > "$tmp/dump.rdb"
docker exec "$redis" rm -f "$rdb"
[[ -s $tmp/postgres.dump && -s $tmp/dump.rdb ]] || fail '空备份'
archive="backups/$STACK_NAME-$(date -u +%Y%m%dT%H%M%SZ)-$$.tar.gz"
tar -czf "$tmp/archive" -C "$tmp" .env postgres.dump dump.rdb
mv "$tmp/archive" "$archive"
echo "$archive"
