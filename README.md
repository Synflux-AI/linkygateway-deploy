# LinkyGateway 客户内网私有化安装、升级与备份

## 一行命令零参数安装

在已安装 Docker Engine、Bash、curl 和 OpenSSL 的 Linux 单机上执行。先限制入口仅安装人员可访问，空库的首位提交者将成为超管。

~~~bash
curl -fsSL https://raw.githubusercontent.com/Synflux-AI/linkygateway-deploy/main/bootstrap.sh | bash
~~~

默认安装到 `/opt/linkygateway`。按终端指引打开网页，设置管理员邮箱、密码和控制台访问地址。可将命令末尾的 `bash` 换成 `VERSION=v0.1.77 INSTALL_DIR=/srv/linkygateway bash` 指定镜像版本和目录。

## 给 AI Agent 的复制 Prompt

> 请检查这台 Linux 主机的 Docker、磁盘和端口，确认是单节点且入口仅安装人员可访问。执行 `curl -fsSL https://raw.githubusercontent.com/Synflux-AI/linkygateway-deploy/main/bootstrap.sh | bash`，等待服务健康后只返回访问地址和验活结果。由我在浏览器完成初始化，请勿输出密钥或代设密码。

## 无需应用仓库权限的安装

有公网出口时，接收[应用包](#精简交付)，按需下载公共镜像和备份工具。已有相同依赖时，同一个应用包也能断网升级。隔离环境可另备基础包，或选完整离线包。

## 纯离线包方案

联网机用 `./export-offline.sh` 打包，目标机解压后进入 selfhost，依次执行 `./load-offline.sh` 和 `./install.sh`。首次安装自动采用包内仓库名，详见[离线交付](#离线交付)。

## 手动安装与配置

适用于单机 Linux、Docker Engine（含 Swarm）、Bash、OpenSSL。以下时间按镜像已就绪估算。所有脚本在管理节点运行，使用同一目录，串行执行。主机需能解析容器服务名以外的上游域名，并按需放行模型服务出口。

| 规格 | 日请求量规划参考 | SSD 起步 | CH_MEMORY_BYTES（auto） | 日志留存 |
| --- | --- | --- | --- | --- |
| 2C4G（仅试用，不开正文留存） | 少量试用 | 80 GB | 1610612736（1.5 GiB） | 30 天 |
| 4C8G（正式支持起步） | 2.5 万～10 万 | 150 GB | 3221225472（3 GiB） | 90 天 |
| 8C16G | 约 50 万 | 300～500 GB | 6442450944（6 GiB） | 90～180 天 |
| ≥24 GiB 内存 | 50 万以上 | 按实测规划 | 8589934592（8 GiB 上限） | 90～180 天 |

正式支持 4C8G 起；2C4G 仅适合试用且不开请求内容留存。按请求元数据约 1 KB／条估算，另留合并、WAL、镜像、备份空间，磁盘使用率到 70% 时复查增长（`./doctor.sh` 超过 80% 会告警并返回非零）。Redis 上限 1 GB，采用 noeviction。吞吐取决于并发、上下文和上游耗时，请在投产前压测。

#### 开启请求内容留存容量规划

| 流量与内容形态 | 单条压缩后参考体积 | 留存天数 | 预估净体积（含块与正文） | 建议 SSD 起步 |
| --- | --- | --- | --- | --- |
| 日 10 万 · 纯文本为主 | 约 10 KiB／条 | 31 天 | 约 25～35 GiB | 150 GB |
| 日 10 万 · 含图片样本 | 约 58 KiB／条 | 31 天 | 约 145～170 GiB | 400～500 GB |
| 日 10 万 · 含图片样本 | 约 58 KiB／条 | 7 天 | 约 35～40 GiB | 150～200 GB |

按实际情况通过 `CLICKHOUSE_CONTENT_RETENTION_DAYS` 缩短留存天数，或在管理端「系统设置 › 内容留存」调低内嵌图片留存阈值以控制体积；另留至少 1 份冷备及合并临时空间。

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
- `CH_MEMORY_BYTES` 为空或 `auto` 时，按宿主机物理内存的 3/8 计算，下限 1 GiB、上限 8 GiB（4G→1.5G、8G→3G、16G→6G、≥24G→8G；探测失败回落 3 GiB）。`WORKER_GOMEMLIMIT` 是 worker 的 Go 软内存上限，默认 `768MiB`。`CONSOLE_ALLOW_PRIVATE_UPSTREAMS` 默认 `false`，需要连接内网推理服务时设为 `true`。
- `BACKUP_KEEP_COUNT` 默认留空（不删旧备份）。设为正整数后，`./backup.sh` 仅在新归档落盘且 SHA-256 校验通过后再清理超出份数的最旧归档；同时停机前会预检备份目标分区剩余空间，不足时直接中止且不进入维护窗口。
- 纯 HTTP 保留 `SITE_ADDRESS=:80`，宿主端口由 `HTTP_PORT` 指定。自动 HTTPS 填域名，确保域名解析、证书签发及 80、443 可达。封闭网络可由企业 LB 终止 TLS。
- 已有 Nginx 可参考 `nginx.example.conf`，设置 `HTTP_PORT=18080`、`HTTPS_PORT=18443`，限制仅代理访问。若需透传客户端 IP，在 `Caddyfile.edge` 的全局 `servers` 中将 `trusted_proxies` 限定为实际 LB 地址，核对日志。离线包请在导入成功后、安装前设置。应用的 `TRUSTED_PROXIES` 应覆盖入口所在 overlay 网段。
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

## 精简交付

### 交付方分包

在干净的交付目录准备目标平台的四个应用镜像与下文的 .env。应用包包含网关、控制台、worker（含 migrate）、web、全部部署脚本和清单。导出时需能访问对应平台的公共镜像以记录指纹。web 和 edge 共有的 Caddy 层从 edge 复用，构建基底不同时自动保留应用需要的独有层，体积会随版本变化。

~~~bash
./export-offline.sh --apps linux/amd64
sha256sum linkygateway-apps-*.tar.gz
~~~

按架构提供应用包和独立可信的 SHA-256。应用包导出与导入额外要求 Python 3（仅标准库）。完整包沿用原依赖。主机需足够的临时磁盘空间保存还原的四个镜像及 edge。所有操作在单节点管理机上串行执行。先核对摘要，在新目录解压，避免覆盖运行目录。

### 客户首次安装

以下命令适用于同目录只有一个目标版本的应用包。联网仅在显式加 `--pull` 时开启。无须登录应用仓库。Docker 守护进程需能访问 Docker Hub 的认证、仓库及镜像层下载地址，主机 curl 需能访问 GitHub Releases 及其重定向下载地址。模型 API、价格源等运行期出口另行配置。

~~~bash
tar -xzf linkygateway-apps-*.tar.gz
cd selfhost
./load-offline.sh --pull
./install.sh
./doctor.sh
~~~

可在安装前按需复制 .env.example 为 .env，已有 .env 时按导入输出填写 `IMAGE_REGISTRY` 和 `IMAGE_TAG`。按上文限制访问并完成首位管理员初始化。导入后完整保留解压目录，包括 `.offline`、`apps.tar`、`age/`、`age.tar.gz`、`release`、`checksums` 和 `image-ids`。

### 客户预置或断网导入

公共依赖统一锁在 `stack.yml`。postgres、pgbouncer、redis、clickhouse、edge 各自的 `image` 包含版本与索引摘要，`x-archive` 固定备份所用的 Debian GNU tar 镜像。按摘要拉取，勿删改摘要或单独换标签。任选以下路径替代上面的导入命令。

- 已装过相同依赖时，从旧交付目录复制校验过的 `age.tar.gz`，直接运行 `./load-offline.sh`。脚本复用通过运行配置和有序层摘要校验的镜像。缺少镜像时按提示补齐，或用 `--pull` 只下载缺失项。
- 在目标机手动预拉时，在解压的 selfhost 内执行以下命令。将官方 age v1.4.0 对应架构压缩包放到同目录并命名为 age.tar.gz，随后运行 `./load-offline.sh`。从其他机器搬运时建议使用下一种方式，避免 Docker 导入丢失仓库摘要。

~~~bash
bash -c 'source ./common.sh
for name in "${public[@]}"; do
    ref=$(public_ref "$name")
    docker pull "$ref"
done'
~~~

- 在任意能联网的机器上用配套脚本生成独立基础包。只需六个公共镜像和 age，无需 .env 或应用仓库权限。按实际平台替换 linux/amd64。相同平台和依赖清单的应用版本间可复用。通过独立可信渠道核对基础包摘要，再在目标机与 selfhost 同级目录解压。

~~~bash
# 联网机，使用干净的交付目录
./export-offline.sh --base linux/amd64
sha256sum linkygateway-base-*.tar.gz

# 目标机
tar -xzf linkygateway-base-amd64.tar.gz
cd selfhost
./load-offline.sh --base ../base
~~~

无参数和 `--base` 导入均离线执行。校验失败时停止，检查主机架构、交付摘要、磁盘空间和网络，重新获取损坏的包或工具，在新目录重试。公共下载中断可在原目录重试。导入只准备镜像与工具。导入成功后再运行安装、升级或恢复命令。首次导入失败时直接重试，安装脚本在导入检查通过后才写入 .env。已有 .env 时只核对并修正仓库和目标版，保留原有密钥。

### 应用包离线升级

先在旧目录按[备份与恢复](#备份与恢复)完成加密冷备并独立保存摘要。保留原版镜像、交付目录、配置和工具。先核对目标版迁移前置条件以及自定义配置。以下示例在新解压的 selfhost 目录执行，旧目录已有配套 age。公共依赖变化时改用对应基础包或显式联网导入。

~~~bash
old=/opt/linkygateway-old/selfhost
cp "$old/age.tar.gz" .
./load-offline.sh
cp -p "$old/.env" "$old/backup.agepub" .
# 若入口有定制，核对新旧 Caddyfile.edge，将原有 LB 设置合入新模板
# 仓库名前缀变化时，只将 .env 中的 IMAGE_REGISTRY 改为导入输出的值
./upgrade.sh
./doctor.sh
~~~

保持原栈名与全部密钥。脚本在验活后写回目标版本。应用包绑定本次交付版本，回退请使用原版目录及对应镜像并按下文核对迁移兼容性。空机恢复同样先备好同版本应用包与匹配的基础包，导入后跳过安装，按下文执行恢复。

## 离线交付

在联网机的干净交付目录复制模板为 .env，填写实际镜像仓库和版本。每个架构单独导出，业务镜像也须提供对应架构。源码目录的 `VERSION` 为 `UNRELEASED`，必须显式填入 `IMAGE_TAG=vX.Y.Z`。使用已发布交付包时，版本须与包内 `VERSION` 一致。导出前会核对 web 镜像内的版本。

~~~bash
./export-offline.sh
sha256sum linkygateway-*.tar.gz
~~~

默认导出本机架构。跨架构可用 `./export-offline.sh linux/amd64` 或 `linux/arm64`，要求 Docker 支持指定平台检查和保存镜像，并能执行目标架构的 web 镜像。打包机需能下载 age v1.4.0 对应的 Linux 发布包，也可预先将官方 `age-v1.4.0-linux-amd64.tar.gz` 或 arm64 版放入目录并改名 `age.tar.gz`。脚本会核对内置 SHA-256。

归档包含脚本、模板、九个服务镜像、用于 GNU tar 的 Debian 工具镜像、镜像清单和 age。通过独立可信渠道传递校验值。目标机核对 SHA-256 后在空目录解压。

~~~bash
tar -xzf linkygateway-v*.tar.gz
cd selfhost
./load-offline.sh
~~~

导入时核对发行版本、CPU 架构、镜像运行配置与有序层摘要，并解出 `age/age` 和 `age/age-keygen`。按导入输出填写 .env 中的仓库与标签，再执行安装。保留整个解压目录，包括 `images.tar`。基础镜像使用索引摘要命名的本地标签，兼容导入时丢失 RepoDigests 的 Docker 存储驱动。离线升级在新目录导入新包，安全复制原 .env 和 backup.agepub 后执行升级。

新版应用包和完整包在成功导入后原子写入 `.offline`，记录类型、平台、仓库、版本及清单和工具摘要。安装、升级、备份和恢复会重新核对交付文件与本地镜像。镜像按平台、Linux 运行配置和有序层指纹比对，支持在 Docker CLI 27.5.1、28.1.1 和 28.2 及以后版本之间搬运。旧版完整包的空标记只用于原版本目录，请勿手动创建或复制标记。

每次导入都核验整包原件。导入后可定制 `Caddyfile.edge`，保留为非空普通文件。完整包升级也要在新目录导入后合入原有入口设置。若需重新导入，先另存定制配置，核对原包摘要并还原入口模板，导入成功后再合入设置。保留原始 `checksums` 和 `.offline`，其余交付文件须与原包一致。

## 备份与恢复

### 首次备份前单独保管私钥

备份、升级与恢复须串行执行。准备 Linux 主机上的 Bash、Docker、OpenSSL、tar、gzip、sha256sum、timeout 和 age。在线环境请安装 age v1.4.0，离线环境使用 `./load-offline.sh` 解出的工具，将下文的 `age-keygen`、`age` 换成 `./age/age-keygen`、`./age/age`。手动运行包内工具前，先在导入目录执行 `bash -c 'source ./common.sh; verify_offline tools'` 并确认成功。备份与恢复脚本在首次调用工具前自动完成校验。

在客户控制的可信设备上，将私钥直接生成到独立加密介质。只将 `backup.agepub` 复制到部署目录，核对公钥并限制目录写权限。

~~~bash
umask 077
age-keygen -o /media/keys/linkygateway.agekey
age-keygen -y /media/keys/linkygateway.agekey > backup.agepub
~~~

**私钥丢失将无法恢复对应备份。** 请分开保管私钥副本、密文和可信摘要。日常备份只使用公钥。换公钥后仍须保存各历史私钥。`ENCRYPTION_KEY` 用于解封业务凭据，随 .env 一起加密备份，无法代替 age 私钥。

### 安排维护窗口

确认九个副本健康，部署目录、镜像和运行配置一致，预留至少六个数据卷总量的可用空间。先在负载均衡或防火墙处暂停新流量，等长请求结束，停止所有外部写入。脚本会暂停整个单节点栈，停机时长包括排空、冷卷读取、压缩加密和服务重启，大库请先在演练机测时。

~~~bash
./backup.sh
~~~

脚本关闭入口及写入端，最多等待 120 秒让日志、审计、正文消费组完成投递和确认。旧版已确认的历史记录可保留。停 worker 后再次检查，随后检查 ClickHouse 迁移、物理表和可读性，核实 Redis 持久化状态并在同一连接写删探针和等待 AOF 刷盘。遇待回放请求 WAL、异常退出或卷仍在使用时中止，请保留原 WAL 和去重标记，待原实例正常回放后重试。

若报告 AOF 异常，请继续隔离外部流量，保持 Redis 运行，避免重启、删卷或清空 AOF。检查磁盘空间、权限和 I/O，修复后用容器内的 `redis-cli INFO persistence` 确认 AOF 已启用、写入和最近一次重写状态为 ok、重写已结束、缓冲与待刷盘数归零，再重新备份。

中止、收到终止信号或正常完成时，脚本都会尝试恢复服务并验活。遇断电或恢复失败，先确认原备份进程已退出、Docker 可用，保留 `.deploy.lock/paused` 并运行 `./backup.sh --resume`。核对健康后再恢复流量。

成功时输出 SHA-256 与 `backups/*.tar.gz.age` 路径。密文文件权限 0600，目录 0700。将密文异机保管，另存可信摘要和同版本、同架构交付包。age 校验密文完整性，独立摘要用于确认备份来源。定期做隔离恢复演练。

| 冷备内容 | 恢复语义 |
| --- | --- |
| pg_data | PostgreSQL 全实例，含用户、密封凭据、配置与事务状态。 |
| redis_data | 完整 AOF、RDB、消费组、额度与去重状态、会话吊销计数。按原配置启动，过期键按时间自然失效。 |
| ch_data | ClickHouse 表、元数据、字典、请求日志、留存正文与块。原有保留期继续生效。 |
| gateway_wal、worker_data | 网关 WAL 及检查点、worker 暂存文件，随整组卷恢复。禁止额外导入旧流、单独拼接或手工重放。 |
| certs | Caddy 证书、私钥与账户。内网 IP 继续使用原 `SITE_ADDRESS=:80`。 |
| 配置和版本 | .env、公钥、VERSION、stack.yml、redis.conf、memory.xml、Caddyfile.edge、实际版本及九个服务镜像指纹。连接池运行日志 pool_logs 由新实例重建，外置代理及 DNS 由客户另存。 |

### 在空机恢复

1. 隔离入口和外部自动任务，确认旧实例已停写。在空目录准备备份当时的交付文件及镜像，离线先运行 `./load-offline.sh`（旧版十行清单按[历史备份](#历史备份)的顺序操作）。导入后放回备份时的 `Caddyfile.edge`，须与密文中配置逐字节一致。保持目录中没有 .env 和 backup.agepub，跳过 `install.sh`。在未启用 Swarm 的新单机上先执行 `docker swarm init`。
2. 从独立渠道取回原 SHA-256，接入密文与只读私钥介质。下面的第三个参数替换为 64 位摘要。

~~~bash
./restore.sh /media/backups/instance.tar.gz.age /media/keys/linkygateway.agekey 原始摘要
./doctor.sh
~~~

3. 脚本先核对摘要、完整解密认证、交付配置、镜像和同名资源，再向全新卷解包。同版本直接启动基础服务，检查用户表和 AOF，按源库迁移和表清单核验 ClickHouse，再启动应用。v0.1.88 及更早版本未应用正文迁移时只检查历史表，应用过正文迁移的实例同时检查正文和块。保留期及后台合并仍会影响行数。遇配置差异时请先找回原配置。需要从已核对摘要的备份取回自定义配置时，在独立权限 0700 的空目录执行 `age -d -i /media/keys/linkygateway.agekey /media/backups/instance.tar.gz.age | tar -xzf - stack.yml redis.conf memory.xml Caddyfile.edge VERSION`，核对后再使用。
4. 解包失败会尝试清理本次新卷。首次恢复和续启都在全栈就绪后逐项复核九个服务的单副本、目标镜像与容器健康，最后在 PostgreSQL 容器中实际查询用户表。通过后才移除 `.restore-ready`。已完成解包且启动或复核失败时，保持入口隔离，保留恢复目录、配置和六卷，排障后在原目录运行 `./restore.sh --resume` 继续启动。若缺少 age 工具，核对最初交付包的可信摘要，在独立空目录解压补取缺件（应用包的 age.tar.gz 来自配套基础包或官方归档）。在原恢复目录保留 .env、公钥、六卷、.offline 和 .restore-ready，补回原版缺失的归档后执行 `./load-offline.sh --repair-tools`，校验成功后执行 `./restore.sh --resume`。补件仅从已核验的 age.tar.gz 还原工具，不重新导入镜像或解包数据卷。断电后先确认原进程已退出，检查锁目录里受保护的配置及本次创建的卷，妥善清理残留锁。若解包中断且有残留卷，请换空机重试。
5. 移除私钥介质，核对账号、凭据可用性、请求量、留存正文、额度、字典、消费积压、证书和访问地址，再切换流量。避免新旧实例同时接单或发送通知。

### 历史备份

旧版加密冷备若配套完整包的 `release` 为三行、`image-ids` 为十行且没有 `checksums`，空机首次导入须保留原包的 `common.sh` 和 `load-offline.sh`。使用与导出时匹配的 Docker CLI，27.x 至 28.1 与 28.2 及以后版本的旧指纹口径不同。先通过独立渠道核对原包和新版脚本来源及摘要。以下示例在刚解压的原版 selfhost 目录执行，按实际路径替换 CLI 所在目录和新版交付目录。

~~~bash
(
    set -e
    new=/opt/linkygateway-new/selfhost
    PATH=/opt/docker-27.5.1:$PATH ./load-offline.sh
    cp -p "$new/common.sh" "$new/backup.sh" "$new/restore.sh" .
)
~~~

导入失败时核对导出端 CLI 版本及原包，成功后再换这三份脚本。保留原版加载器、镜像清单、VERSION、stack.yml 和其余配置，按[在空机恢复](#在空机恢复)放回定制入口并继续初始化 Swarm 和恢复。此时可使用主机默认 CLI，无须再次导入。

旧版 `.tar.gz` 含明文密钥，先在受控环境限制读取权限，用 `age -R backup.agepub -o legacy.tar.gz.age 旧备份.tar.gz` 加密到新路径，核验可解密后按客户策略清理原件。旧格式仅有 .env、PostgreSQL 转储和 Redis RDB。需用原版本隔离恢复，PG 通过 pg_restore 导入空库，Redis 先关闭 AOF 载入 RDB，再启用 AOF 并确认重写完成。其余卷需另有同一时间点的快照，缺失内容无法补回。仍可运行的旧实例请先在独立目录复制原版交付文件和 .env，换入新版 `common.sh`、`backup.sh` 和 `restore.sh`，保留原版 stack.yml、配置、VERSION 和镜像标签。按上文准备 age、公钥及归档工具镜像，旧离线包需从同架构新版离线包补齐这两项工具。制作完整冷备并留存这套恢复文件后，再从原目录升级。

## 升级与故障定位

~~~bash
cd /opt/linkygateway && ./backup.sh && ./upgrade.sh && ./doctor.sh
~~~

在线无参升级读取公开交付仓 `main/VERSION`，按对应 tag 下载并校验配套文件。同版本、九个服务健康且未检测到配置／环境变量／留存天数漂移时直接退出。修改 `.env`（如留存天数、内存上限）或基础设施配置后，可直接运行 `./upgrade.sh --reconfigure` 强制同版重配，或运行无参 `./upgrade.sh` 自动检测漂移并生效。请将自定义内容放在托管文件之外，脚本保留 `.env`、备份和自定义文件，只在验活后更新 `IMAGE_TAG`。

涉及 `memory.xml` 或基础设施配置变更的升级（如日志表禁用、TTL 调整、健康检查优化）将触发一次短维护窗口；旧加密冷备仍需配合原版交付包与原 `memory.xml` 恢复。

指定版本或回滚用 `./upgrade.sh v0.1.77`，先确认数据库迁移向后兼容，回滚到 v0.1.88 或更早另见[下文](#回滚到-v0188-或更早)。回滚至旧脚本后，再次升级需先换回新版交付文件。已备好配套文件时用 `./upgrade.sh --no-sync v0.1.78`。自定义测试标签也使用本地文件。请勿使用 `latest`。

完整包离线升级先备份，在新包目录运行 `./load-offline.sh`，保留 `.offline`，复制原 `.env` 和 `backup.agepub` 并确认镜像仓库一致，再执行 `./upgrade.sh && ./doctor.sh`。脚本使用本地 `VERSION` 和已导入的镜像。也可显式指定本目录的交付版本。切换或回退到其他版本时，在对应版本的交付目录核对镜像和迁移兼容性后执行升级。

普通升级沿用已运行的三库和连接池，预拉、验活并迁移后只提交应用和入口。gateway、console、web 先启动新副本，worker 先停止旧副本。请为两份应用临时共存预留内存，入口配置变更可能短暂中断访问。

若更换基础镜像、调整 Redis 或 ClickHouse 配置或内存上限，先安排维护窗口，像冷备一样暂停外部流量和写入。脚本停流排空，确认 AOF 落盘，停止需更换的基础副本，分阶段部署并验活基础服务，再迁移和启动应用。维护时间含排空、数据库重启、迁移和全栈验活。失败会尝试拉起已停副本。若中断后仍有零副本，在确认原进程已退出且数据安全后，先对受影响的基础服务逐个执行 `docker service scale 栈名_服务名=1`，验活后再恢复应用、入口。

安装和升级先查本地镜像，缺失时在线拉取。若复用标签，先导入或拉取新镜像。脚本按本地镜像 ID 执行迁移和部署，并行确认各容器实际 ID 和健康状态，全部通过后写回版本。

失败时查看 `docker stack ps 栈名 --no-trunc` 和 `docker service logs 栈名_服务名 --tail 100`。`./doctor.sh` 会拦截副本数异常、镜像偏差、更新暂停及回滚状态。自动回滚只作用于服务，回退版本前确认数据库迁移向后兼容。回滚完成且服务健康后可重试升级。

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
