#!/usr/bin/env bash
source "$(dirname "$0")/common.sh"

load_env
manager
docker stack services "$STACK_NAME" --format '{{.Name}} {{.Replicas}} {{.Image}}'
result=0
for service in "${services[@]}"; do
    if ! service_healthy "$service"; then
        echo "$service 版本、副本、更新或健康状态异常" >&2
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
# 改用 system.parts 统计物理行数、分区与占盘，避免全史 request_logs FINAL 拖垮库。
ch "SELECT table, uniqExact(partition) AS partitions, count() AS parts, sum(rows) AS total_rows, sum(bytes_on_disk) AS total_bytes_on_disk, formatReadableSize(sum(bytes_on_disk)) AS size FROM system.parts WHERE database = currentDatabase() AND active AND table IN ('request_logs', 'request_logs_metrics', 'request_contents', 'request_content_blocks') GROUP BY table ORDER BY table" || result=1
ch "SELECT 'request_logs_recent_24h', count(), maxOrNull(created_at) FROM request_logs WHERE created_at >= now() - INTERVAL 1 DAY" || result=1
echo 'Redis XPENDING log:stream（首行为待确认数）'
docker exec "$(container redis)" redis-cli -e XPENDING log:stream log-worker || result=1

check_disk() {
    local label=$1 path=$2 usage
    shift 2
    "$@" df -h "$path" || result=1
    usage=$("$@" df -Pk "$path" | awk 'NR==2 {sub(/%$/, "", $5); print $5}') || { result=1; return 0; }
    if [[ ! $usage =~ ^[0-9]+$ ]]; then
        echo "无法解析 ${label} 磁盘使用率" >&2
        result=1
    elif (( usage > 80 )); then
        echo "告警：${label} 磁盘使用率 ${usage}% 超过 80% 阈值" >&2
        result=1
    fi
}
check_disk "postgres 数据卷" /var/lib/postgresql/data docker exec "$(container postgres)"
check_disk "clickhouse 数据卷" /var/lib/clickhouse docker exec "$(container clickhouse)"
check_disk "部署目录" .
exit "$result"
