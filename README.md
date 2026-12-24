# LinkyGateway 客户内网私有化安装、升级与备份

## 一行命令零参数安装

在已安装 Docker Engine、Bash、curl 和 OpenSSL 的 Linux 单机上执行。先限制入口仅安装人员可访问，空库的首位提交者将成为超管。

~~~bash
curl -fsSL https://raw.githubusercontent.com/Synflux-AI/linkygateway-deploy/main/bootstrap.sh | bash
~~~

默认安装到 `/opt/linkygateway`。按终端指引打开网页，设置管理员邮箱、密码和控制台访问地址。可将命令末尾的 `bash` 换成 `VERSION=v0.1.77 INSTALL_DIR=/srv/linkygateway bash` 指定镜像版本和目录。

## 给 AI Agent 的复制 Prompt

> 请检查这台 Linux 主机的 Docker、磁盘和端口，确认是单节点且入口仅安装人员可访问。执行 `curl -fsSL https://raw.githubusercontent.com/Synflux-AI/linkygateway-deploy/main/bootstrap.sh | bash`，等待服务健康后只返回访问地址和验活结果。由我在浏览器完成初始化，请勿输出密钥或代设密码。

## 纯离线包方案

联网机用 `./export-offline.sh` 打包，目标机解压后进入 selfhost，依次执行 `./load-offline.sh` 和 `./install.sh`。自有镜像仓库需先按导入输出填写 .env，详见[离线交付](#离线交付)。

## 手动安装与配置

适用于单机 Linux、Docker Engine（含 Swarm）、Bash、OpenSSL。以下时间按镜像已就绪估算。所有脚本在管理节点运行，使用同一目录，串行执行。主机需能解析容器服务名以外的上游域名，并按需放行模型服务出口。

| 规格 | 日请求量规划参考 | SSD 起步 | CH_MEMORY_BYTES | 日志留存 |
| --- | --- | --- | --- | --- |
| 4C8G | 2.5 万～10 万 | 150 GB | 3221225472 | 90 天 |
| 8C16G | 约 50 万 | 300～500 GB | 8589934592 | 90～180 天 |

按请求元数据约 1 KB／条估算，另留合并、WAL、镜像、备份空间，磁盘使用率到 70% 时复查增长。Redis 上限 1 GB，采用 noeviction。吞吐取决于并发、上下文和上游耗时，请在投产前压测。

### 第 0～2 分钟：准备主机

确认客户端可访问入口端口，防火墙仅允许授权来源。数据使用本地卷，脚本会在未启用 Swarm 时初始化单节点。多网卡主机可先运行 `docker swarm init --advertise-addr 管理地址`。已有多节点集群请使用独立主机。

~~~bash
docker info
ulimit -n 65535
cp .env.example .env
chmod 600 .env
~~~

### 第 2～4 分钟：填写 .env

每行一个 `KEY=value`，使用原值，省略引号、行尾注释和变量引用。保留模板中的变量名，首次安装把末尾五个密钥留空。

- `IMAGE_TAG` 留空读取 `VERSION`，也可填交付标签（含 v 前缀），四个业务镜像须同版本。使用只读拉取账号登录镜像仓库，镜像已导入时可跳过。自有仓库修改 `IMAGE_REGISTRY`，保留镜像名。
- `CONSOLE_BOOTSTRAP_ADMIN_EMAIL` 与 `CONSOLE_FRONTEND_URL` 均可留空。预填邮箱会创建待激活超管并打印一次性链接。控制台地址可在系统设置中修改，清空后回落到环境变量。
- `CH_MEMORY_BYTES` 为空或 `auto` 时，主机内存不超过 10 GiB 或探测失败使用 3 GiB，否则使用 8 GiB。`CONSOLE_ALLOW_PRIVATE_UPSTREAMS` 默认 `false`，需要连接内网推理服务时设为 `true`。
- 纯 HTTP 保留 `SITE_ADDRESS=:80`，宿主端口由 `HTTP_PORT` 指定。自动 HTTPS 填域名，确保域名解析、证书签发及 80、443 可达。封闭网络可由企业 LB 终止 TLS。
- 已有 Nginx 可参考 `nginx.example.conf`，设置 `HTTP_PORT=18080`、`HTTPS_PORT=18443`，限制仅代理访问。若需透传客户端 IP，在 Caddy 全局 servers 中将 trusted_proxies 限定为实际 LB 地址，核对日志。应用的 `TRUSTED_PROXIES` 应覆盖入口所在 overlay 网段。
- `CLICKHOUSE_LOG_RETENTION_DAYS` 默认 90，0 表示取消 TTL。缩短期限会清除过期记录。`CLICKHOUSE_CONTENT_RETENTION_DAYS` 是请求正文的保留天数，默认 30，规则相同。开启请求内容留存前，预留约 1.3 GB 内存（网关与 worker 各约 500 MB，Redis 约 320 MB），并给 console 留 2 GB；Go 软内存上限用 `CONSOLE_GOMEMLIMIT` 调整，默认 `1600MiB`。`GATEWAY_CONTENT_BUFFER_MB`（默认 64）与 `GATEWAY_CONTENT_STREAM_MB`（默认 256）是网关缓冲与 Redis 中待落库正文的上限，后者不宜超过 Redis `maxmemory`（1 GB）的三分之一。完全隔离时，将 `LITELLM_PRICES_URL` 指向可达的兼容价格 JSON 镜像，空值使用公共源。

### 第 4～10 分钟：启动与首登

~~~bash
./install.sh
./doctor.sh
~~~

安装程序生成 5 个随机密钥，写入权限 0600 的 .env，依次等待基础设施、执行迁移、启动应用。默认通过网页完成初始化。预填邮箱时在私密终端打开末尾的一次性链接设置密码，若链接丢失或过期，在部署目录运行以下命令。

~~~bash
bash -c 'source ./common.sh; load_env; docker exec "$(container console)" console setup-link -email "$CONSOLE_BOOTSTRAP_ADMIN_EMAIL"'
~~~

通过入口检查 `/healthz` 和 `/readyz` 均返回 200，`/metrics` 返回 404。仅 edge 以 host 模式发布端口。入口日志删除请求头、响应头和 URI；企业代理也需避免记录查询串及密钥。

## 离线交付

在与目标机 CPU 架构相同的联网机准备交付目录，复制模板为 .env 并填写镜像仓库和版本。每个架构单独导出，业务镜像也须提供对应架构。

~~~bash
./export-offline.sh
sha256sum linkygateway-*.tar.gz
~~~

通过可信渠道传递归档和校验值。归档包含脚本、模板、九个镜像和 ID 清单。目标机核对 SHA-256 后在空目录解压。

~~~bash
tar -xzf linkygateway-*.tar.gz
cd selfhost
./load-offline.sh
~~~

按导入输出填写 .env 中的仓库与标签，再执行安装。保留 .offline 标记，基础镜像使用索引摘要命名的本地标签，兼容导入时丢失 RepoDigests 的 Docker 存储驱动。离线升级在新目录导入新包，安全复制原 .env 后执行升级。

## 备份与恢复

~~~bash
./backup.sh
~~~

将 backups 下的归档加密后异机保存。包含 PostgreSQL 自定义格式转储、Redis RDB 和明文 .env。**丢失 ENCRYPTION_KEY 将无法解密已有凭据**。限制 Docker 管理权限，服务配置包含口令。定期在隔离环境验证恢复。

- 两库快照分时生成。严格一致性要求下先暂停写入并排空队列。另行快照 ClickHouse、gateway_wal、worker_data 和证书卷，留存同一版本的交付包。
- 恢复时先还原 .env 和对应镜像，保持原栈名，隔离外部访问。启动基础服务，将 PostgreSQL 转储通过 pg_restore 恢复至空库。Redis 停机后将 dump.rdb 放到空数据卷根目录，确保属主正确，首次以关闭 AOF 的方式载入，随后开启 AOF 并确认重写完成。
- 挂载配套日志与应用卷后执行迁移、启动应用，核对账号、字典、请求量及积压，再恢复入口流量。

## 升级与故障定位

~~~bash
cd /opt/linkygateway && ./backup.sh && ./upgrade.sh && ./doctor.sh
~~~

在线无参升级读取公开交付仓 `main/VERSION`，按对应 tag 下载并校验配套文件。同版本且应用健康时直接退出。请将自定义内容放在托管文件之外，脚本保留 `.env`、备份和自定义文件，只在验活后更新 `IMAGE_TAG`。

指定版本或回滚用 `./upgrade.sh v0.1.77`，先确认数据库迁移向后兼容，回滚到 v0.1.88 或更早另见[下文](#回滚到-v0188-或更早)。回滚至旧脚本后，再次升级需先换回新版交付文件。已备好配套文件时用 `./upgrade.sh --no-sync v0.1.78`。自定义测试标签也使用本地文件。请勿使用 `latest`。

离线升级先备份，在新包目录运行 `./load-offline.sh`，保留 `.offline`，复制原 `.env` 并确认镜像仓库一致，再执行 `./upgrade.sh && ./doctor.sh`。脚本使用本地 `VERSION` 和已导入的镜像，也可显式指定已导入的版本。

升级先预拉并迁移，gateway、console、web 先启动新副本，worker 先停止旧副本。请为两份应用临时共存预留内存。数据库配置和入口配置变化可能重启相应单副本，应安排维护窗口。

安装和升级先查本地镜像，缺失时在线拉取。若复用标签，先导入或拉取新镜像。脚本按本地镜像 ID 执行迁移和部署，并行确认各容器实际 ID 和健康状态，全部通过后写回版本。

失败时查看 `docker stack ps 栈名 --no-trunc` 和 `docker service logs 栈名_服务名 --tail 100`。自动回滚只作用于服务，回退版本前确认数据库迁移向后兼容。回滚完成且服务健康后可重试升级。

诊断会检查九个副本、四个应用探针、字典回源、请求记录、Redis 待确认量及磁盘。若待确认量持续上升，检查 worker 和 ClickHouse。更换主机时连同 .env 迁移数据卷，避免清空或重建密钥。

异常断电后若残留 `.deploy.lock`，先确认安装和升级进程均已退出，再核对锁内暂存的 env、原 .env 与运行版本，保存密钥后清理锁目录。

### 回滚到 v0.1.88 或更早

这些版本不认识请求内容留存，也不会给额度计数去重。先按顺序做完下面几步，再运行 `./upgrade.sh v0.1.88`。演练用时约 33 秒，期间请求没有失败。

1. 在「系统设置 › 内容留存」停用留存，没开过的跳过。不停用的话，再升回来会立刻恢复保存。
2. 确认 Redis 正常运行 10 秒以上，再执行以下命令。两个数都是 0 才继续，分别是等待入库的正文和网关待回放的日志。日志没回放完就回滚，会让额度计数多算，请求日志和金额不受影响。

   ~~~bash
   bash -c 'source ./common.sh; load_env
   docker exec "$(container redis)" redis-cli XLEN content:stream
   docker exec "$(container gateway)" sh -c "cat /data/gateway/wal/*.wal 2>/dev/null | wc -l"'
   ~~~

3. 删掉 `.env` 里旧版没有的变量，否则旧脚本会报「未知变量」并退出，服务保持原样。改过的值请先记下，升回来时补上。

   ~~~bash
   sed -i -E '/^(CLICKHOUSE_CONTENT_RETENTION_DAYS|GATEWAY_CONTENT_BUFFER_MB|GATEWAY_CONTENT_STREAM_MB|GATEWAY_GOMEMLIMIT|CONSOLE_GOMEMLIMIT)=/d' .env
   ~~~

已保存的正文在旧版中看不到，仍会按保留期删除。再升回来后留存保持关闭，没到期的正文照常可按权限查看。

### 给 AI Agent 的升级 Prompt

> 请执行 `cd /opt/linkygateway && ./backup.sh && ./upgrade.sh && ./doctor.sh`。失败时停止，报告失败阶段和服务状态。成功后报告版本和健康检查结果。请勿输出密钥或自行回滚。

### 现场核验命令

在部署目录进入 Bash，执行以下只读命令。请在对外分享日志前移除业务数据。

~~~bash
source ./common.sh
load_env
docker stack config -c stack.yml >/dev/null
docker stack services "$STACK_NAME"
docker service ps "${STACK_NAME}_gateway" --no-trunc
docker service inspect "${STACK_NAME}_edge" --format '{{json .Endpoint.Ports}}'
docker volume ls --filter "label=com.docker.stack.namespace=$STACK_NAME"
~~~
