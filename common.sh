#!/usr/bin/env bash
set -euo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")"

fail() {
    echo "$*" >&2
    exit 1
}

# 同目录并发安装可能生成两套密钥。锁目录也用于原子替换 .env。
lock_deploy() {
    [[ ! -e .restore-ready || ${1:-} == restore ]] || fail '恢复未完成，请执行 ./restore.sh --resume'
    mkdir .deploy.lock 2>/dev/null || fail '无法创建 .deploy.lock，请检查权限与正在执行的部署'
    trap 'rm -f .deploy.lock/env; rmdir .deploy.lock' EXIT
}

require_import() {
    if [[ -e checksums || -e apps.tar || -e images.tar || -s release || -e image-ids || -e .offline || -L .offline ]]; then
        [[ -f .offline && ! -L .offline ]] || fail '请先执行 ./load-offline.sh 导入交付包'
        # 只有历史完整包使用空标记。禁止残缺的新包进入兼容路径。
        if [[ ! -s .offline ]]; then
            [[ ! -e checksums && ! -e apps.tar && -f images.tar && -s image-ids && $(wc -l < release) -eq 3 ]] ||
                fail '离线记录不完整，请重新导入交付包'
        fi
    fi
}

load_env() {
    local file=${1:-.env} line
    require_import
    [[ -f $file && ! -L $file ]] || fail '请先按 .env.example 创建 .env'
    chmod 600 "$file"
    while IFS= read -r line || [[ -n $line ]]; do
        [[ -z $line || $line == '#'* ]] && continue
        [[ $line =~ ^[A-Z][A-Z0-9_]*= ]] || fail '.env 格式应为 KEY=value'
        grep -qE "^(# )?${line%%=*}=" .env.example || fail "未知变量 ${line%%=*}"
        export "${line?}"
    done < "$file"
    : "${STACK_NAME:=linkygateway}" "${IMAGE_REGISTRY:=ghcr.io/synflux-ai}"
    [[ $STACK_NAME =~ ^[a-z][a-z0-9-]*$ ]] || fail '栈名须以小写字母开头，仅限小写字母、数字与短横线'
    if [[ -z ${IMAGE_TAG:-} ]]; then
        [[ -s VERSION ]] || fail '缺少交付版本 VERSION'
        IMAGE_TAG=$(<VERSION)
        export IMAGE_TAG
    fi
    if [[ ${CH_MEMORY_BYTES:-auto} == auto ]]; then
        local memory_kib
        memory_kib=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || true)
        CH_MEMORY_BYTES=$(auto_ch_memory_bytes "$memory_kib")
        export CH_MEMORY_BYTES
    fi
    [[ ${IMAGE_TAG:-} =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ ]] || fail '请在 .env 填写有效 IMAGE_TAG'
    [[ $IMAGE_TAG != UNRELEASED ]] || fail '源码目录须在 .env 指定实际 IMAGE_TAG，或使用已发布交付包'
    local password
    for password in POSTGRES_PASSWORD CLICKHOUSE_PASSWORD REDIS_PASSWORD; do
        [[ ${!password:-} =~ ^([A-Za-z0-9_-]{32,})?$ ]] || fail "$password 须至少 32 位，只用字母、数字、下划线和短横线"
    done
    [[ ${ENCRYPTION_KEY:-} =~ ^([a-fA-F0-9]{64})?$ ]] || fail 'ENCRYPTION_KEY 须为 64 位十六进制'
    [[ -z ${CONSOLE_JWT_SECRET:-} || ${#CONSOLE_JWT_SECRET} -ge 32 ]] || fail 'CONSOLE_JWT_SECRET 须至少 32 位'
}

# 按宿主机物理内存 3/8 计算 ClickHouse 内存上限，下限 1 GiB、上限 8 GiB；探测失败回落 3 GiB。
auto_ch_memory_bytes() {
    local memory_kib=${1:-} bytes
    if [[ ! $memory_kib =~ ^[0-9]+$ ]] || (( memory_kib <= 0 )); then
        echo 3221225472
        return 0
    fi
    bytes=$(( memory_kib * 384 ))
    if (( bytes < 1073741824 )); then
        bytes=1073741824
    elif (( bytes > 8589934592 )); then
        bytes=8589934592
    fi
    echo "$bytes"
}

# 仅升级预检临时设为 yes，避免继承外部环境而放宽部署验收。
CHECK_CURRENT=no
infra=(postgres pgbouncer redis clickhouse)
apps=(gateway console go-worker web)
services=("${infra[@]}" "${apps[@]}" edge)
delivery=("${services[@]}" archive)
# export-offline.sh 也可只打公共镜像。
# shellcheck disable=SC2034
public=("${infra[@]}" edge archive)

manager() {
    [[ $(docker info -f '{{.Swarm.ControlAvailable}}') == true ]] || fail '请在 Swarm 管理节点执行'
    [[ $(docker node ls -q | wc -l) -eq 1 ]] || fail '本地卷交付包仅支持单节点 Swarm'
}

image_for() {
    case $1 in
        gateway) echo "$IMAGE_REGISTRY/linkygateway:$IMAGE_TAG" ;;
        go-worker) echo "$IMAGE_REGISTRY/linkygateway-worker:$IMAGE_TAG" ;;
        console|web) echo "$IMAGE_REGISTRY/linkygateway-$1:$IMAGE_TAG" ;;
        *)
            local ref
            ref=$(public_ref "$1") || return 1
            if [[ -f .offline ]]; then
                ref="lg-base:${ref##*@sha256:}"
            fi
            echo "$ref"
            ;;
    esac
}

public_ref() {
    local ref
    if [[ $1 == archive ]]; then
        ref=$(awk '$1 == "x-archive:" {print $2}' stack.yml)
        # 为历史冷备保留原版 stack.yml（按字节校验）。
        if [[ -z $ref && ! -f apps.tar ]]; then
            ref=debian:12-slim@sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c
        fi
    else
        ref=$(awk -v name="$1:" '/^  [a-z-]+:$/ {found=($1 == name)} found && $1 == "image:" {print $2}' stack.yml)
    fi
    [[ $ref =~ ^[^[:space:]]+@sha256:[a-f0-9]{64}$ ]] || fail "stack.yml 缺少 $1 的固定摘要"
    echo "$ref"
}

fetch_age() {
    curl -fsSL --retry 3 "https://github.com/FiloSottile/age/releases/download/v1.4.0/age-v1.4.0-linux-$1.tar.gz" \
        -o "$2" || fail '下载 age 失败，请检查网络后重试，或预置官方 age.tar.gz'
}

bundle_files=(VERSION .env.example README.md stack.yml memory.xml redis.conf Caddyfile.edge nginx.example.conf
       bootstrap.sh common.sh install.sh upgrade.sh backup.sh restore.sh doctor.sh export-offline.sh load-offline.sh layers.py)

# 用同一份白名单重建清单，拒绝缺行、重复、额外路径或归档内容损坏。
bundle_checksums() {
    local names=(image-ids)
    [[ $1 == base || ( -f Caddyfile.edge && -s Caddyfile.edge && ! -L Caddyfile.edge ) ]] || return 1
    case $1 in
        apps) names+=("${bundle_files[@]}" release apps.tar) ;;
        full) names+=("${bundle_files[@]}" release images.tar age.tar.gz) ;;
        base) names+=(platform images.tar age.tar.gz) ;;
        *) return 1 ;;
    esac
    sha256sum "${names[@]}"
}

bundle_type() {
    case $(sed -n '4p' release) in
        'offline-v2 apps') echo apps ;;
        'offline-v2 full') echo full ;;
        *) fail '缺少交付类型，请重新解压同版交付包' ;;
    esac
}

# 与解出的工具一并核对，禁止把残缺或截断的导入记录当作旧版空标记。
offline_record() {
    printf '# offline-v2 %s %s %s %s\n' "$1" "$(sed -n '1p' release)" "$(sed -n '2p' release)" "$(<VERSION)"
    sha256sum release image-ids checksums age.tar.gz || return 1
    (cd "$2" && sha256sum age/age age/age-keygen)
}

verify_imported_bundle() {
    # 先核对导入时的原始清单。仅入口配置允许现场定制，恢复时另与密文逐字节比对。
    offline_record "$1" "$2" | cmp -s - .offline || return 1
    local config='s/^[0-9a-f]{64}  Caddyfile\.edge$/Caddyfile.edge/'
    bundle_checksums "$1" | sed -E "$config" | cmp -s - <(sed -E "$config" checksums)
}

verify_offline() {
    local kind tool
    require_import
    [[ -f .offline ]] || return 0
    if [[ -s .offline ]]; then
        kind=$(bundle_type)
        if ! verify_imported_bundle "$kind" .; then
            fail '交付清单、归档或备份工具已变化，请核对同版原包，重新导入。恢复续启补件见手册'
        fi
    fi
    if [[ ${1:-} == tools ]]; then
        # 使用私钥前独立核对内置的官方归档摘要，包括旧版空标记的工具。
        verify_age "$(linux_arch "$(sed -n '1p' release)")" age.tar.gz
        for tool in age/age age/age-keygen; do
            tar -xOzf age.tar.gz "$tool" | cmp -s - "$tool" || fail '离线备份工具与官方归档不符'
        done
    fi
}

prepare_images() {
    local service image id verify=no
    if (( $# == 0 )); then set -- "${services[@]}"; fi
    verify_offline
    # 旧版完整包允许显式切换已导入的版本。新包始终锁定本目录的仓库与版本。
    if [[ -s .offline || ( -f .offline && $(wc -l < image-ids) -eq ${#delivery[@]} && $IMAGE_TAG == "$(sed -n '3p' release)" ) ]]; then
        [[ $IMAGE_REGISTRY == "$(sed -n '2p' release)" && $IMAGE_TAG == "$(sed -n '3p' release)" ]] ||
            fail '仓库或目标版本与交付清单不符，请在对应版本的目录操作'
        verify=yes
        set -- "${delivery[@]}"
    fi
    for service in "$@"; do
        image=$(image_for "$service")
        if ! id=$(docker image inspect -f '{{.Id}}' "$image" 2>/dev/null); then
            [[ ! -f .offline ]] || fail "缺少离线镜像 $image"
            docker pull "$image"
            id=$(docker image inspect -f '{{.Id}}' "$image")
        fi
        # 单节点使用本地 ID，避免执行器按标签拉取。迁移、部署和验收共用这次解析。
        [[ $id =~ ^sha256:[0-9a-f]{64}$ ]] || fail "镜像 ID 无效：$image"
        export "IMAGE_ID_${service//-/_}=$id"
    done
    if [[ $verify == yes ]] && ! image_list image_identity "$@" | cmp -s image-ids -; then
        if [[ -s .offline ]] || ! image_list legacy_identity "$@" | cmp -s image-ids -; then
            fail '本地镜像已变化，请重新运行 ./load-offline.sh'
        fi
    fi
}

linux_arch() {
    case $1 in
        x86_64|amd64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        *) fail '交付支持 linux/amd64 和 linux/arm64' ;;
    esac
}

verify_age() {
    local digest
    case $1 in
        amd64) digest=sha256:63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd ;;
        arm64) digest=sha256:2d6f8a8c3eb30f365103993601a71fce71e57eeccf6a4c43c42192f899eab436 ;;
        *) fail '缺少对应架构的 age' ;;
    esac
    [[ $(sha256sum < "$2") == "${digest#*:}  -" ]] || fail 'age v1.4.0 校验失败'
}

verify_web() {
    local version
    version=$(docker run --rm --pull never --network none --log-driver none \
        --entrypoint cat "${@:2}" "$1" /srv/version.json)
    [[ $version == "{\"version\":\"${IMAGE_TAG#v}\"}" ]] || fail 'web 镜像内版本与交付版本不一致'
}

# 镜像索引、单架构 manifest 和经典存储的 .Id 可能不同。核对实际平台、运行配置及有序层摘要。
# shellcheck disable=SC2016
image_identity() {
    # 固定 Linux 镜像配置的字段、顺序和空值省略规则，兼容 28.2 起的历史指纹。
    # 更早的 CLI 会在整个 .Config 中额外序列化容器专用字段，并改变字段顺序。
    local field fmt='{{.Os}}/{{.Architecture}} {{print "{"}}{{$sep := ""}}'
    for field in User ExposedPorts Env Entrypoint Cmd Volumes WorkingDir Labels StopSignal ArgsEscaped Healthcheck OnBuild Shell; do
        fmt+="{{with .Config.$field}}{{\$sep}}\"$field\":"'{{json .}}{{$sep = ","}}{{end}}'
    done
    fmt+='} {{json .RootFS.Layers}}'
    docker image inspect -f "$fmt" "$@" | sha256sum | cut -d ' ' -f1
}

# 只用于比对由 27.x 至 28.1 CLI 写出的旧清单和冷备。还原旧版空容器字段与顺序。
legacy_identity() {
    local fmt='{{.Os}}/{{.Architecture}} {"Hostname":"","Domainname":"","User":{{json .Config.User}}'
    fmt+=',"AttachStdin":false,"AttachStdout":false,"AttachStderr":false{{with .Config.ExposedPorts}},"ExposedPorts":{{json .}}{{end}}'
    fmt+=',"Tty":false,"OpenStdin":false,"StdinOnce":false,"Env":{{json .Config.Env}},"Cmd":{{json .Config.Cmd}}'
    fmt+='{{with .Config.Healthcheck}},"Healthcheck":{{json .}}{{end}}{{if .Config.ArgsEscaped}},"ArgsEscaped":true{{end}}'
    fmt+=',"Image":"","Volumes":{{json .Config.Volumes}},"WorkingDir":{{json .Config.WorkingDir}},"Entrypoint":{{json .Config.Entrypoint}}'
    fmt+=',"OnBuild":{{json .Config.OnBuild}},"Labels":{{json .Config.Labels}}{{with .Config.StopSignal}},"StopSignal":{{json .}}{{end}}'
    fmt+='{{with .Config.Shell}},"Shell":{{json .}}{{end}}} {{json .RootFS.Layers}}'
    docker image inspect -f "$fmt" "$@" | sha256sum | cut -d ' ' -f1
}

image_list() {
    local identity=$1 service
    shift
    for service in "$@"; do
        "$identity" "$(target_id "$service")" || return 1
    done
}

snapshot_volumes=(pg_data redis_data ch_data gateway_wal worker_data certs)

snapshot_tools() {
    # 备份和恢复共用同一份白名单。
    # shellcheck disable=SC2034
    snapshot_config=(.env VERSION stack.yml memory.xml redis.conf Caddyfile.edge backup.agepub)
    verify_offline tools
    age_bin=age
    if [[ -f .offline ]]; then age_bin=./age/age; fi
    "$age_bin" --version >/dev/null 2>&1 || fail '请安装 age，离线包请先运行 ./load-offline.sh'
    command -v sha256sum >/dev/null || fail '请安装 sha256sum'
    command -v gzip >/dev/null || fail '请安装 gzip'
}

snapshot_images() {
    prepare_images "${delivery[@]}"
    verify_web "$(target_id web)"
    snapshot_manifest image_identity
}

snapshot_manifest() {
    printf 'cold-v2\n%s\n' "$IMAGE_TAG" > .deploy.lock/images
    image_list "$1" "${services[@]}" >> .deploy.lock/images
}

snapshot_mounts() {
    local name
    mounts=(--network none --log-driver none --rm --pull never --workdir /snapshot)
    for name in "${snapshot_volumes[@]}"; do
        mounts+=(--mount "type=volume,src=${STACK_NAME}_$name,dst=/snapshot/$name,volume-nocopy$1")
    done
}

target_id() {
    local key="IMAGE_ID_${1//-/_}"
    echo "${!key}"
}

# 保留 YAML 锚点及变量，由 stack deploy 只展开一次。
render_stack() {
    # Swarm config 不可变，内容变化时只更新使用该配置的服务。
    awk -v phase="${1:-full}" \
        -v edge="$(cksum < Caddyfile.edge | awk '{print $1}')" \
        -v redis="$(cksum < redis.conf | awk '{print $1}')" \
        -v ch="$(cksum < memory.xml | awk '{print $1}')" '
        {gsub(/edge_conf/, "edge_conf_" edge); gsub(/redis_conf/, "redis_conf_" redis); gsub(/ch_conf/, "ch_conf_" ch)}
        /^  [a-z-]+:$/ {service=$1; sub(/:$/, "", service); gsub(/-/, "_", service)}
        $1 == "image:" {
            id = ENVIRON["IMAGE_ID_" service]
            if (!id) exit 1
            $0 = "    image: " id
        }
        /^  postgres:$/ {skip = (phase == "apps")}
        /^  gateway:$/ {skip = (phase == "infra")}
        /^networks:$/ {skip = 0}
        !skip {print}
    ' stack.yml
}

deploy() {
    local stack
    stack=$(render_stack "$1")
    docker stack deploy --resolve-image never --with-registry-auth -c - "$STACK_NAME" <<< "$stack"
}

container() {
    docker ps -q --filter "label=com.docker.swarm.service.name=${STACK_NAME}_$1" --filter status=running
}

# 解析 docker stack config 渲染出的目标服务关键字段（环境、健康检查、资源上下限），与线上 Swarm spec 对齐。
desired_service_spec() {
    local service=$1 rendered=$2
    awk -v target="  $service:" '
        function unquote(s,    first, last) {
            sub(/^[[:space:]]+/, "", s)
            sub(/[[:space:]]+$/, "", s)
            if (length(s) >= 2) {
                first = substr(s, 1, 1); last = substr(s, length(s), 1)
                if (first == "\"" && last == "\"") {
                    s = substr(s, 2, length(s) - 2)
                    gsub(/\\"/, "\"", s); gsub(/\\\\/, "\\", s)
                } else if (first == "\x27" && last == "\x27") {
                    s = substr(s, 2, length(s) - 2)
                    gsub(/\x27\x27/, "\x27", s)
                }
            }
            return s
        }
        function dur_ns(s,    total, rest, num, unit, mult) {
            rest = unquote(s); total = 0
            if (rest == "" || rest == "0") return "0"
            while (match(rest, /^[0-9]+(\.[0-9]+)?(ns|us|µs|ms|s|m|h)/)) {
                tok = substr(rest, RSTART, RLENGTH)
                rest = substr(rest, RSTART + RLENGTH)
                match(tok, /^[0-9]+(\.[0-9]+)?/)
                num = substr(tok, RSTART, RLENGTH) + 0
                unit = substr(tok, RSTART + RLENGTH)
                mult = 1
                if (unit == "us" || unit == "µs") mult = 1000
                else if (unit == "ms") mult = 1000000
                else if (unit == "s") mult = 1000000000
                else if (unit == "m") mult = 60000000000
                else if (unit == "h") mult = 3600000000000
                total += num * mult
            }
            return sprintf("%.0f", total)
        }
        function mem_bytes(s,    raw, num, unit, mult) {
            raw = unquote(s)
            if (raw == "" || raw == "0") return "0"
            if (match(raw, /^[0-9]+(\.[0-9]+)?/)) {
                num = substr(raw, RSTART, RLENGTH) + 0
                unit = tolower(substr(raw, RSTART + RLENGTH))
                mult = 1
                if (unit == "k" || unit == "kb" || unit == "ki" || unit == "kib") mult = 1024
                else if (unit == "m" || unit == "mb" || unit == "mi" || unit == "mib") mult = 1048576
                else if (unit == "g" || unit == "gb" || unit == "gi" || unit == "gib") mult = 1073741824
                return sprintf("%.0f", num * mult)
            }
            return "0"
        }
        function cpu_nano(s,    raw) {
            raw = unquote(s)
            if (raw == "" || raw == "0") return "0"
            return sprintf("%.0f", (raw + 0) * 1000000000)
        }
        BEGIN {
            in_svc = 0; section = ""; hc_sub = ""; res_sub = ""
            hc_int = "0"; hc_to = "0"; hc_ret = "0"; hc_sp = "0"
            lim_cpu = "0"; lim_mem = "0"; res_cpu = "0"; res_mem = "0"
            n_env = 0; n_test = 0
        }
        $0 == target { in_svc = 1; next }
        in_svc && /^  [^ ]/ { in_svc = 0 }
        in_svc && /^[^ ]/ { in_svc = 0 }
        !in_svc { next }
        /^    [a-z_]+:/ {
            section = $1; sub(/:$/, "", section)
            hc_sub = ""; res_sub = ""
            next
        }
        section == "environment" && /^      [A-Za-z_][A-Za-z0-9_]*:/ {
            pos = index($0, ":")
            k = substr($0, 7, pos - 7)
            v = unquote(substr($0, pos + 1))
            envs[++n_env] = "env " k "=" v
        }
        section == "healthcheck" {
            if ($0 ~ /^      test:/) { hc_sub = "test"; next }
            if ($0 ~ /^      interval:/) { hc_int = dur_ns(substr($0, index($0, ":") + 1)); hc_sub = ""; next }
            if ($0 ~ /^      timeout:/) { hc_to = dur_ns(substr($0, index($0, ":") + 1)); hc_sub = ""; next }
            if ($0 ~ /^      retries:/) { hc_ret = unquote(substr($0, index($0, ":") + 1)); hc_sub = ""; next }
            if ($0 ~ /^      start_period:/) { hc_sp = dur_ns(substr($0, index($0, ":") + 1)); hc_sub = ""; next }
            if (hc_sub == "test" && $0 ~ /^      (  )?- /) {
                item = $0; sub(/^ +- /, "", item)
                tests[++n_test] = "test " unquote(item)
            }
        }
        section == "deploy" {
            if ($0 ~ /^        limits:/) { res_sub = "limits"; next }
            if ($0 ~ /^        reservations:/) { res_sub = "reservations"; next }
            if ($0 ~ /^      [a-z_]+:/ && $0 !~ /^      resources:/) { res_sub = ""; next }
            if (res_sub == "limits" && $0 ~ /^          cpus:/) { lim_cpu = cpu_nano(substr($0, index($0, ":") + 1)) }
            if (res_sub == "limits" && $0 ~ /^          memory:/) { lim_mem = mem_bytes(substr($0, index($0, ":") + 1)) }
            if (res_sub == "reservations" && $0 ~ /^          cpus:/) { res_cpu = cpu_nano(substr($0, index($0, ":") + 1)) }
            if (res_sub == "reservations" && $0 ~ /^          memory:/) { res_mem = mem_bytes(substr($0, index($0, ":") + 1)) }
        }
        END {
            for (i = 1; i <= n_env; i++) print envs[i]
            for (i = 1; i <= n_test; i++) print tests[i]
            print "hc_interval " hc_int
            print "hc_timeout " hc_to
            print "hc_retries " hc_ret
            print "hc_start_period " hc_sp
            print "res_limits_cpu " lim_cpu
            print "res_limits_mem " lim_mem
            print "res_reserve_cpu " res_cpu
            print "res_reserve_mem " res_mem
        }
    ' <<< "$rendered" | awk 'NF' | LC_ALL=C sort
}

live_service_spec() {
    local service=$1
    docker service inspect -f '{{range .Spec.TaskTemplate.ContainerSpec.Env}}{{println "env" .}}{{end}}{{with .Spec.TaskTemplate.ContainerSpec.Healthcheck}}{{range .Test}}{{println "test" .}}{{end}}{{printf "hc_interval %d\nhc_timeout %d\nhc_retries %d\nhc_start_period %d\n" .Interval .Timeout .Retries .StartPeriod}}{{else}}hc_interval 0
hc_timeout 0
hc_retries 0
hc_start_period 0
{{end}}{{with .Spec.TaskTemplate.Resources}}{{with .Limits}}{{printf "res_limits_cpu %d\nres_limits_mem %d\n" .NanoCPUs .MemoryBytes}}{{else}}res_limits_cpu 0
res_limits_mem 0
{{end}}{{with .Reservations}}{{printf "res_reserve_cpu %d\nres_reserve_mem %d" .NanoCPUs .MemoryBytes}}{{else}}res_reserve_cpu 0
res_reserve_mem 0{{end}}{{else}}res_limits_cpu 0
res_limits_mem 0
res_reserve_cpu 0
res_reserve_mem 0{{end}}' "${STACK_NAME}_$service" | awk 'NF' | LC_ALL=C sort
}

service_spec_drifted() {
    local service=$1 rendered=$2 desired live
    desired=$(desired_service_spec "$service" "$rendered") || return 0
    live=$(live_service_spec "$service") || return 0
    [[ $desired != "$live" ]]
}

# 核对 ClickHouse 中 request_logs / request_contents 实际 TTL 是否与当前 .env 一致。
# 查询失败按有漂移处理，避免配置变更被静默跳过。
retention_drifted() {
    local ch_id engines log_days content_days log_line content_line
    ch_id=$(container clickhouse) || return 0
    [[ -n $ch_id ]] || return 0
    engines=$(docker exec "$ch_id" clickhouse-client --user linkygateway --database linkygateway \
        --query "SELECT name, engine_full FROM system.tables WHERE database = currentDatabase() AND name IN ('request_logs', 'request_contents')") || return 0
    log_days=${CLICKHOUSE_LOG_RETENTION_DAYS:-90}
    content_days=${CLICKHOUSE_CONTENT_RETENTION_DAYS:-30}
    [[ $log_days =~ ^[0-9]+$ && $content_days =~ ^[0-9]+$ ]] || return 0
    log_line=$(awk -F'\t' '$1 == "request_logs" {print $2}' <<< "$engines")
    content_line=$(awk -F'\t' '$1 == "request_contents" {print $2}' <<< "$engines")
    if [[ $log_days == 0 ]]; then
        [[ $log_line != *"TTL "* ]] || return 0
    else
        [[ $log_line == *"TTL toDateTime(created_at) + toIntervalDay($log_days)"* ]] || return 0
    fi
    if [[ -n $content_line ]]; then
        if [[ $content_days == 0 ]]; then
            [[ $content_line != *"TTL "* ]] || return 0
        else
            [[ $content_line == *"TTL day + toIntervalDay($((content_days + 1)))"* ]] || return 0
        fi
    fi
    return 1
}

config_drifted() {
    local rendered configs service
    configs=$(docker service inspect -f '{{range .Spec.TaskTemplate.ContainerSpec.Configs}}{{println .ConfigName}}{{end}}' \
        "${STACK_NAME}_redis" "${STACK_NAME}_clickhouse" "${STACK_NAME}_edge") || return 0
    grep -Fxq "${STACK_NAME}_redis_conf_$(cksum < redis.conf | awk '{print $1}')" <<< "$configs" || return 0
    grep -Fxq "${STACK_NAME}_ch_conf_$(cksum < memory.xml | awk '{print $1}')" <<< "$configs" || return 0
    grep -Fxq "${STACK_NAME}_edge_conf_$(cksum < Caddyfile.edge | awk '{print $1}')" <<< "$configs" || return 0
    rendered=$(docker stack config -c stack.yml) || return 0
    for service in "${services[@]}"; do
        if service_spec_drifted "$service" "$rendered"; then return 0; fi
    done
    if retention_drifted; then return 0; fi
    return 1
}

# 普通升级只提交应用，避免 Swarm 因任务模板或日志选项变化重建存储服务。
infra_changes() {
    local service image configs memory rendered
    for service in "${infra[@]}"; do
        image=$(docker inspect -f '{{.Image}}' "$(container "$service")") || return 1
        if [[ $image != "$(target_id "$service")" ]]; then echo "$service"; fi
    done
    configs=$(docker service inspect -f '{{range .Spec.TaskTemplate.ContainerSpec.Configs}}{{println .ConfigName}}{{end}}' \
        "${STACK_NAME}_redis" "${STACK_NAME}_clickhouse") || return 1
    grep -Fxq "${STACK_NAME}_redis_conf_$(cksum < redis.conf | awk '{print $1}')" <<< "$configs" || echo redis
    grep -Fxq "${STACK_NAME}_ch_conf_$(cksum < memory.xml | awk '{print $1}')" <<< "$configs" || echo clickhouse
    memory=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$(container clickhouse)" |
        awk -F= '$1 == "CH_MEMORY_BYTES" {print $2}') || return 1
    if [[ $memory != "$CH_MEMORY_BYTES" ]]; then echo clickhouse; fi
    rendered=$(docker stack config -c stack.yml) || return 1
    for service in "${infra[@]}"; do
        if service_spec_drifted "$service" "$rendered"; then echo "$service"; fi
    done
}

service_status() {
    docker service inspect -f '{{.Spec.Mode.Replicated.Replicas}}:{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}' "${STACK_NAME}_$1"
}

service_healthy() {
    local image
    image=$(docker image inspect -f '{{.Id}}' "$(image_for "$1")") || return 1
    healthy_container "$1" "$image" >/dev/null
}

healthy_container() {
    local id state actual
    state=$(service_status "$1") || return 1
    [[ $state == 1: || $state == 1:completed ]] || return 1
    id=$(container "$1") || return 1
    [[ -n $id && $id != *$'\n'* && -n $2 ]] || return 1
    actual=$(docker inspect -f '{{.Image}} {{.State.Health.Status}}' "$id") || return 1
    [[ $actual == "$2 healthy" ]] || return 1
    echo "$id"
}

wait_one() {
    local service=$1 expected id state actual
    if [[ $CHECK_CURRENT == yes ]]; then
        expected=$(docker service inspect -f '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "${STACK_NAME}_$service")
        expected=$(docker image inspect -f '{{.Id}}' "$expected")
    else
        expected=$(target_id "$service")
    fi
    local deadline=$((SECONDS + 900))
    while (( SECONDS < deadline )); do
        state=$(service_status "$service")
        [[ $state == 1:* ]] || fail "$service 期望副本数异常"
        state=${state#*:}
        case "$CHECK_CURRENT:$state" in
            yes:rollback_completed) ;; # 旧版本已恢复，仍需检查实际镜像和健康状态。
            *:updating) sleep 2; continue ;;
            *:|*:completed) ;;
            *) fail "$service 更新异常，$state" ;;
        esac
        id=$(container "$service")
        if [[ -n $id && $id != *$'\n'* ]]; then
            actual=$(docker inspect -f '{{.Image}} {{.State.Health.Status}}' "$id" 2>/dev/null || true)
            if [[ $actual == "$expected healthy" ]]; then
                echo "$service healthy $expected"
                # EXIT 陷阱内的裸 return 会沿用触发清理的错误码。
                return 0
            fi
        fi
        sleep 2
    done
    docker service ps "${STACK_NAME}_$service"
    fail "$service 等待超时"
}

wait_all() {
    local service pid result=0 pids=()
    for service in "$@"; do
        wait_one "$service" &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do
        wait "$pid" || result=1
    done
    return "$result"
}

migrate() {
    export DATABASE_URL="postgresql://linkygateway:$POSTGRES_PASSWORD@postgres:5432/linkygateway"
    export CLICKHOUSE_DICT_PG_URL="$DATABASE_URL"
    docker run --rm --pull never --network "${STACK_NAME}_internal" \
        -e DATABASE_URL -e CLICKHOUSE_DICT_PG_URL -e CLICKHOUSE_ADDR=clickhouse:9000 \
        -e CLICKHOUSE_DATABASE=linkygateway -e CLICKHOUSE_USER=linkygateway \
        -e CLICKHOUSE_PASSWORD -e CLICKHOUSE_LOG_RETENTION_DAYS -e CLICKHOUSE_CONTENT_RETENTION_DAYS \
        --entrypoint migrate "$(target_id go-worker)"
}

resume_one() {
    local name="${STACK_NAME}_$1" replicas
    replicas=$(docker service inspect -f '{{.Spec.Mode.Replicated.Replicas}}' "$name") || return 1
    [[ $replicas == 1 ]] || docker service scale --detach=true "$name=1" >/dev/null
}

resume_services() {
    local service result=0
    # 即使一项失败，也继续尝试恢复其余服务。只在全栈健康后解除维护标记。
    for service in "${infra[@]}"; do
        resume_one "$service" || result=1
    done
    if (( result == 0 )); then CHECK_CURRENT=yes wait_all "${infra[@]}" >/dev/null || result=1; fi
    for service in "${apps[@]}" edge; do
        resume_one "$service" || result=1
    done
    (( result == 0 )) && CHECK_CURRENT=yes wait_all "${services[@]}" >/dev/null
}

stop_group() {
    local service id waiter i=0 pids=() args=()
    for service in "$@"; do
        id=$(container "$service")
        [[ -n $id && $id != *$'\n'* ]] || fail "$service 副本异常"
        # Swarm 缩容会删除容器，必须在缩容前订阅退出状态。
        timeout 700 docker wait "$id" > ".deploy.lock/bundle/$service" &
        pids+=("$!")
        args+=("${STACK_NAME}_$service=0")
    done
    sleep 1
    docker service scale --detach=true "${args[@]}" >/dev/null
    for service in "$@"; do
        waiter=${pids[i++]}
        wait "$waiter" || fail "$service 停机超时或状态丢失"
        case $service in
            web|pgbouncer) continue ;;
        esac
        [[ $(<".deploy.lock/bundle/$service") == 0 ]] || fail "$service 未正常退出"
    done
}

# XACK 后历史记录仍可保留。lag 未知时直接查投递游标之后是否还有记录。
streams_drained() {
    local redis=$1 result
    result=$(docker exec "$redis" redis-cli -e --raw EVAL_RO '
        local function drained(stream, group)
            if redis.call("EXISTS", stream) == 0 then return true end
            for _, row in ipairs(redis.call("XINFO", "GROUPS", stream)) do
                local g = {}
                for i = 1, #row, 2 do g[row[i]] = row[i+1] end
                if g.name == group then
                    if g.pending ~= 0 or (g.lag and g.lag ~= 0) then return false end
                    return #redis.call("XRANGE", stream, "(" .. g["last-delivered-id"], "+", "COUNT", 1) == 0
                end
            end
            return redis.call("XLEN", stream) == 0
        end
        for i, key in ipairs(KEYS) do
            if not drained(key, ARGV[i]) then return 0 end
        end
        return 1
    ' 3 log:stream auth:audit:stream content:stream log-worker auth-audit-worker content-worker) || fail 'Redis 消费组检查失败'
    [[ $result == 1 ]]
}

quiesce() {
    local redis deadline
    mkdir -p .deploy.lock/bundle
    stop_group edge web
    stop_group gateway console
    redis=$(container redis)
    deadline=$((SECONDS + 120))
    until streams_drained "$redis"; do
        (( SECONDS < deadline )) || fail 'Redis 消费组未排空'
        sleep 1
    done
    stop_group go-worker
    streams_drained "$redis" || fail '停止 worker 后仍有积压'
}

aof_healthy() {
    local info field
    info=$(docker exec "$1" redis-cli -e --raw INFO persistence | tr -d '\r') || return 1
    for field in loading:0 aof_enabled:1 aof_last_write_status:ok aof_last_bgrewrite_status:ok \
        aof_rewrite_in_progress:0 aof_rewrite_scheduled:0 aof_buffer_length:0 aof_pending_bio_fsync:0; do
        grep -Fxq "$field" <<< "$info" || return 1
    done
}

redis_barrier() {
    local redis probe reply error='Redis AOF 异常，请保持 Redis 运行，修复磁盘并确认持久化正常后重试'
    redis=$(container redis)
    aof_healthy "$redis" || fail "$error"
    # WAITAOF 只等待本连接的写入。原子写删探针，校验写入、删除和本地刷盘的全部响应。
    probe=$(openssl rand -hex 16)
    reply=$(docker exec -i "$redis" redis-cli -e --raw <<EOF
EVAL "local v=redis.call('SET',KEYS[1],'1','NX','EX',60); if not v then return 0 end; return {v,redis.call('DEL',KEYS[1])}" 1 backup:$probe
WAITAOF 1 0 10000
EOF
    ) || fail "$error"
    [[ $reply == $'OK\n1\n1\n0' ]] || fail "$error"
    aof_healthy "$redis" || fail "$error"
}

snapshot_ch() {
    local versions catalog table
    local ch=(docker exec "$(container clickhouse)" clickhouse-client --user linkygateway --database linkygateway --query)
    versions=$("${ch[@]}" 'SELECT version FROM schema_migrations FINAL ORDER BY version')
    catalog=$("${ch[@]}" "SELECT name, uuid FROM system.tables WHERE database = currentDatabase() AND engine LIKE '%MergeTree' ORDER BY name")
    local tables=(request_logs account_test_logs request_logs_metrics request_logs_user_last_used)
    grep -Fxq 0001_request_logs.sql <<< "$versions" || fail 'ClickHouse 缺少请求日志迁移'
    if grep -Fxq 0006_request_contents.sql <<< "$versions"; then
        tables+=(request_contents request_content_blocks)
    elif [[ ! $IMAGE_TAG =~ ^v0\.1\.(7[6-9]|8[0-8])$ || ${versions##*$'\n'} > 0006_ ]] || grep -q '^request_content' <<< "$catalog"; then
        fail 'ClickHouse 缺少正文迁移'
    fi
    # 不输出业务行。TTL 和合并会改变行数，核对迁移及物理表身份并实际读取每张表。
    for table in "${tables[@]}"; do
        grep -q "^$table"$'\t' <<< "$catalog" || fail "ClickHouse 缺少 $table"
        "${ch[@]}" "SELECT * FROM $table LIMIT 1 FORMAT Null" >/dev/null
    done
    printf '%s\n%s\n' "$versions" "$catalog" | sha256sum | cut -d ' ' -f1
}
