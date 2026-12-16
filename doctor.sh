#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"

load_env
manager
docker stack services "$STACK_NAME" --format '{{.Name}} {{.Replicas}} {{.Image}}'
result=0
for service in "${services[@]}"; do
    id=$(container "$service")
    if ! docker inspect -f '{{.Name}} {{.State.Health.Status}}' "$id" | grep ' healthy$'; then
        echo "$service 副本异常" >&2
        result=1
    fi
done

check_http() {
    docker exec "$(container "$1")" wget -qO /dev/null "http://127.0.0.1:$2" || result=1
}
check_http gateway 8088/readyz
check_http console 8090/healthz
check_http go-worker 9088/livez
check_http web 8080/healthz

ch() {
    docker exec "$(container clickhouse)" clickhouse-client --user linkygateway \
        --database linkygateway --query "$1"
}
# 首次读取触发惰性加载。刷新失败时仍可读到缓存，需另查最后一次异常。
dicts=(dim_users dim_api_keys dim_routing_groups dim_supplier_channels
       dim_supplier_accounts dim_departments dim_model_variants)
for name in "${dicts[@]}"; do
    ch "SELECT '$name', count() FROM $name" || result=1
done
states=$(ch 'SELECT name, status, empty(last_exception) FROM system.dictionaries WHERE database = currentDatabase()') || result=1
for name in "${dicts[@]}"; do
    if ! grep -Fxq "$name"$'\tLOADED\t1' <<< "$states"; then
        echo "$name 缺失、未加载或最近一次刷新失败" >&2
        result=1
    fi
done
ch "SELECT 'request_logs', count(), maxOrNull(created_at) FROM request_logs FINAL" || result=1
echo 'Redis XPENDING log:stream（首行为待确认数）'
docker exec "$(container redis)" redis-cli -e XPENDING log:stream log-worker || result=1
docker exec "$(container postgres)" df -h /var/lib/postgresql/data || result=1
docker exec "$(container clickhouse)" df -h /var/lib/clickhouse || result=1
df -h .
exit "$result"
