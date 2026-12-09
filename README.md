# Vaultwarden 一键部署与升级

使用 `Bitwarden.sh` 部署 Vaultwarden + Caddy 自动 HTTPS，配置每日 rclone 备份；以后再次运行同一条命令，即可升级 Vaultwarden。

> Vaultwarden 是兼容 Bitwarden 客户端的第三方自托管服务端，并非 Bitwarden 官方服务端。

## 快速开始

### 准备条件

- Debian / Ubuntu，使用 systemd，以 **root** 执行（普通用户先运行 `sudo -i`）。
- 一个已解析到服务器的域名；如果配置了 AAAA 记录，也要确认 IPv6 可达。
- 防火墙 / 安全组放行 TCP **80、443**；UDP 443 可选，用于 HTTP/3。
- 能访问 Docker 官方软件源、镜像仓库及证书签发服务；本机已安装 `curl`。
- 首次安装时，安装目录、`vaultwarden` / `vaultwarden-caddy` 容器名及 TCP 80、443 端口未被占用。

### 一条命令：首次部署，以后升级

```bash
curl -fsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh \
  && bash /root/Bitwarden.sh
```

默认检查 `/opt/vaultwarden`：目录不存在时进行全新安装；目录已存在时进入升级流程。未知或不完整的目录会报错退出，**不会被覆盖或删除**。

采用「下载成功后再执行」而不是 `curl | bash`，既能避免下载失败后执行，也不会占用首次安装时的交互输入。执行前也可以先检查 `/root/Bitwarden.sh` 的内容。

首次安装会询问：

1. 域名，例如 `vault.example.com`，不带 `https://` 和路径；
2. HTTPS 证书通知邮箱。

安装完成后访问 `https://你的域名` 创建账户。**默认开放注册，创建所需账户后请立即关闭注册**，方法见下文。

### 只允许升级，避免误安装

如果服务器已经部署完成，推荐使用明确的 `update` 命令：

```bash
curl -fsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh \
  && bash /root/Bitwarden.sh update
```

之前使用本项目旧版脚本安装的环境可以直接升级，无需重新安装，也不必先配置 rclone。

| 命令 | 行为 |
| --- | --- |
| `bash /root/Bitwarden.sh` | 自动判断安装或升级，与 `auto` 相同 |
| `bash /root/Bitwarden.sh install` | 仅全新安装；目录已存在则退出 |
| `bash /root/Bitwarden.sh update` | 仅升级；部署不存在则退出，`upgrade` 是别名 |
| `bash /root/Bitwarden.sh --help` | 显示帮助，不要求 root |

## 首次安装配置

安装时自动准备 Docker Engine、Compose 插件、rclone，以及以下服务：

| 项目 | 默认配置 |
| --- | --- |
| Vaultwarden | `vaultwarden/server:latest`，容器名 `vaultwarden` |
| Caddy | `caddy:2`，容器名 `vaultwarden-caddy`，自动申请 HTTPS 证书 |
| 安装目录 | `/opt/vaultwarden` |
| 每日备份 | 服务器本地时间 03:30，默认保留 14 天 |
| rclone 远端路径 | `d:data/bitwarden` |

下载脚本后，可以通过环境变量非交互安装：

```bash
DOMAIN=vault.example.com \
ACME_EMAIL=admin@example.com \
SIGNUPS_ALLOWED=true \
INSTALL_DIR=/opt/vaultwarden \
bash /root/Bitwarden.sh install
```

| 变量 | 默认值 | 作用范围 / 说明 |
| --- | --- | --- |
| `DOMAIN` | 交互询问 | 安装：域名，不带协议和路径 |
| `ACME_EMAIL` | 交互询问 | 安装：HTTPS 证书通知邮箱 |
| `SIGNUPS_ALLOWED` | `true` | 安装：是否允许新用户注册，取值 `true` / `false` |
| `INSTALL_DIR` | `/opt/vaultwarden` | 安装和升级：部署目录，必须使用绝对路径 |

**自定义目录时，每次升级也必须传入相同的 `INSTALL_DIR`**，建议同时指定 `update`，防止在默认目录误建新部署：

```bash
curl -fsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh \
  && INSTALL_DIR=/srv/vaultwarden bash /root/Bitwarden.sh update
```

## 升级机制与边界

建议先阅读 [Vaultwarden 发布说明](https://github.com/dani-garcia/vaultwarden/releases)，并预留短暂停服窗口及足够的备份空间。

升级依次执行：

1. 检查部署文件、Docker / Compose、运行中的 Vaultwarden 容器及其 `/data` 挂载。
2. 获取与每日备份共用的锁；有其他备份或升级运行时直接退出，稍后重试即可。
3. **仅拉取 `vaultwarden` 服务的镜像**，此时原服务继续运行。
4. 镜像 ID 没有变化时直接结束，不停服、不重建，也不生成重复备份。
5. 有新镜像时，短暂停止 Vaultwarden，备份 `.env`、`Caddyfile`、`compose.yaml` 和整个 `data/`。
6. 只重建 Vaultwarden，不重建 Caddy；等待最多 **180 秒**，由 Compose 根据镜像的健康检查判断就绪（未定义健康检查时只检查运行状态）。

升级会保留现有配置、注册开关、密码库、附件、Caddy 证书和备份任务；不会重新询问域名 / 邮箱、重写部署文件、安装系统软件包、更新 Caddy、清理旧镜像或删除已有备份。升级显式读取安装目录的 `.env`，忽略本次命令中的安装参数 `DOMAIN`、`ACME_EMAIL`、`SIGNUPS_ALLOWED`，避免意外覆盖已保存的设置。升级沿用现有 `compose.yaml` 的镜像地址；如果自行固定了版本标签或 digest，就不会自动跳到 `latest`。

本功能面向**本项目脚本创建的本地 SQLite 部署**：需要 `.env`、`compose.yaml`、`Caddyfile` 和 `data/`，其中配置文件及 `data/` 不应为符号链接，运行中的 `/data` 必须绑定到该目录。外部 PostgreSQL / MySQL、外置数据 / 附件、其他部署结构或历史迁移，应先制定独立备份与升级方案。已有服务未运行时也会拒绝升级，请先排除原故障。

升级要求 Compose v2 支持 `up --wait-timeout`；旧版插件会在停服前提示退出。使用 Docker 官方 apt 源的环境可手工运行 `apt-get update && apt-get install -y docker-compose-plugin` 更新插件。

### 升级前备份

每次有新镜像时，在 `backups/` 中生成：

```text
vaultwarden-upgrade-YYYYMMDD-HHMMSS-PID.tar.gz
vaultwarden-upgrade-YYYYMMDD-HHMMSS-PID.tar.gz.image
```

- `.tar.gz` 是停服后的数据与配置快照，包含 SQLite 数据库、附件、密钥及上述部署文件。
- `.image` 记录升级前镜像的不可变 digest；本地镜像没有 digest 时记录 image ID，便于配套回退。只有 image ID 时，恢复依赖本机仍保留该镜像。
- **不依赖 rclone，不自动上传，也不按每日备份的 14 天规则清理**。确认升级无误并另存安全副本后，再自行清理这两类配套文件；它们含敏感数据，需留意磁盘容量。
- 不包含 Docker 镜像文件、Caddy 证书目录和 rclone 配置；这不是整台服务器的镜像备份。

### 升级失败怎么办

| 失败阶段 | 处理方式 |
| --- | --- |
| 预检查 / 获取锁 / 拉取镜像 | 不停止现有 Vaultwarden，解决原因后重试 |
| 停服 / 创建备份 | 不启动新镜像，尝试重新启动原容器，并清理不完整的备份；若重启也失败会告警 |
| 新容器重建 / 就绪检查 | 返回非零退出码，输出已完成的备份路径，不自动降级；先检查日志 |

```bash
cd /opt/vaultwarden
docker compose ps -a
docker compose logs --tail=100 vaultwarden
df -h .
```

**不要仅把镜像改回旧版本来回退**：新版本可能已经迁移数据库，旧镜像不一定能读取新数据。

确需回退时，请在维护窗口内按以下顺序操作：

1. 选定本次升级生成的 `.tar.gz` 和配套 `.image`，先用 `tar -tzf /完整路径/备份.tar.gz` 检查归档，并用 `cat /完整路径/备份.tar.gz.image` 获取旧镜像引用。确认旧镜像仍在本机；若记录的是仓库 digest，也可先按该引用拉取。
2. 暂停备份定时器，确认正在运行的备份或升级已结束，再停止 Vaultwarden；不要让备份、升级与恢复同时操作数据。
3. 将当前数据和配置另存保留。从归档恢复**整套** `data/`、`.env`、`compose.yaml`、`Caddyfile`，不要把新旧数据库目录合并，也不要直接覆盖仍在运行的数据库。
4. 将恢复后的 `compose.yaml` 中 **`vaultwarden` 服务的 `image`** 改为 `.image` 记录的旧镜像引用，不能继续使用已指向新版的 `latest`。
5. 运行 `docker compose up -d --no-deps --wait --wait-timeout 180 vaultwarden`。确认登录、同步和附件均正常后，按原来的启用状态恢复备份定时器。

回退会丢失该快照之后的服务端更改，操作前务必保留故障现场。固定旧镜像后，一键升级也会沿用该引用；问题解决后再自行调整目标版本。

## 系统重装后的恢复（重要）

**恢复备份文件不等于恢复 Docker 容器和镜像。** 本项目的每日备份及升级前快照包含部署配置和 `data/`，但不包含 Docker Engine 数据目录、已创建的容器或镜像。重装系统后，如果只把 `/opt/vaultwarden` 恢复回来，Docker 中仍然可能没有任何容器。此时直接运行脚本的默认命令或 `update`，会报：

```text
[Bitwarden] ERROR: Expected exactly one existing Vaultwarden container.
```

这是因为 `update` **只负责升级已经创建并运行的部署，不负责首次重建容器**；该检查会在修改数据或更新镜像之前退出。

### 恢复步骤

以下以默认目录 `/opt/vaultwarden` 为例；使用自定义目录时，请将命令中的路径替换为原来的 `INSTALL_DIR`。

1. **先安装 Docker Engine 和 Docker Compose v2 插件，并启动 Docker。** Debian / Ubuntu 可按 [Docker 官方安装说明](https://docs.docker.com/engine/install/) 操作。确认以下命令正常：

   ```bash
   systemctl enable --now docker
   docker info
   docker compose version
   ```

2. **恢复完整的部署配置和数据目录。** 如果使用本项目生成的每日备份或升级前快照，先检查归档，再解压到原安装目录：

   ```bash
   tar -tzf /path/to/vaultwarden-backup.tar.gz
   install -d -m 0750 /opt/vaultwarden
   tar -xzf /path/to/vaultwarden-backup.tar.gz -C /opt/vaultwarden
   ```

   确认以下内容均已恢复：`.env`、`compose.yaml`、`Caddyfile` 和整个 `data/` 目录。**必须恢复整个 `data/`，包括 SQLite 的 `db.sqlite3-wal`、`db.sqlite3-shm`（如果存在）、附件、Send 文件和 RSA 密钥；不要只挑出 `db.sqlite3` 单独复制。** 首次启动前建议再对恢复后的 `data/` 做一份本地副本：

   ```bash
   umask 077
   tar -czf "/root/vaultwarden-before-first-start-$(date +%Y%m%d-%H%M%S).tar.gz" -C /opt/vaultwarden data
   ```

3. **重新拉取镜像并创建容器。** 这是重装系统后必须执行的一步：

   ```bash
   cd /opt/vaultwarden
   docker compose config --quiet
   docker compose pull
   docker compose up -d
   docker compose ps -a
   ```

   `docker compose pull` 会重新下载配置中声明的镜像；`docker compose up -d` 会根据恢复的 `compose.yaml` 创建并启动 `vaultwarden` 和 `caddy` 容器，数据仍挂载到恢复的 `./data`。确认两个服务都已启动后，再访问网站检查登录、密码库和附件。

4. **之后再使用本项目升级脚本。**

   ```bash
   bash /root/Bitwarden.sh update
   ```

   如果第 3 步已经拉取并启动了当前配置所指向的最新镜像，这次 `update` 可能提示已经是最新版本并正常结束；后续版本升级再使用该命令即可。

### 恢复时的注意事项

- 每日备份和升级前快照都不是整机镜像：它们不会恢复 Docker、容器、镜像、rclone 配置或 Docker 的其他系统状态。
- 本项目的归档不包含 `caddy-data/` 和 `caddy-config/`。如果没有单独备份并恢复这两个目录，Caddy 会在域名解析正确且 80/443 端口可达时重新申请 HTTPS 证书。
- `docker compose ps -a` 为空时，说明容器尚未创建；先执行第 3 步，**不要反复运行 `Bitwarden.sh update`**。
- 恢复后首次启动会使用 `compose.yaml` 当前声明的镜像标签（默认 `latest`）。新版本可能迁移数据库，因此首次启动前务必保留恢复数据的独立副本。
- 不要运行 `docker compose down -v`，也不要删除或清空 `data/` 来解决容器识别错误。

## 创建账户后关闭注册

```bash
cd /opt/vaultwarden
sed -i 's/^SIGNUPS_ALLOWED=true$/SIGNUPS_ALLOWED=false/' .env
docker compose up -d --no-deps vaultwarden
```

升级不会把注册开关重置为 `true`。如果曾通过 Vaultwarden 管理页面保存同名设置，`data/config.json` 中的配置可能优先于环境变量，请一并检查。

## 每日自动备份

安装时创建以下文件；升级不会覆盖它们：

```text
/usr/local/sbin/vaultwarden-backup.sh
/etc/default/vaultwarden-backup
/etc/systemd/system/vaultwarden-backup.service
/etc/systemd/system/vaultwarden-backup.timer
```

每天服务器本地时间 **03:30**：短暂停止 Vaultwarden → 备份数据及部署配置 → 重新启动 Vaultwarden → 上传到 rclone → 清理过期备份。Caddy 不停止，但停服期间密码库请求会暂时不可用。

- 本地目录：`/opt/vaultwarden/backups/`，自定义安装目录时相应变化。
- 远端目录：`d:data/bitwarden`。
- 默认保留 14 天，仅清理 `vaultwarden-full-*.tar.gz`，不会清理 `vaultwarden-upgrade-*`；本地按 `find -mtime +14` 的整天规则处理，实际清理时间可能略晚。
- 使用 `rclone copyto` 上传、`rclone delete --min-age` 清理远端，**不使用 `rclone sync`**；不生成 SHA256 文件。
- 上传失败会让任务报错，但已生成的本地备份仍保留，Vaultwarden 已在上传前重新启动。

### 配置 rclone 并启用定时器

脚本不会写入 rclone 密钥。请以 **root** 配置名为 `d` 的远端，备份任务使用 `/root` 下的 rclone 配置：

```bash
rclone config
rclone listremotes
```

列表应包含 `d:`。未配置时，安装程序只创建备份任务，不启用定时器；配置好后运行：

```bash
systemctl enable --now vaultwarden-backup.timer
```

检查定时器及手工测试完整备份（会短暂停服）：

```bash
systemctl list-timers vaultwarden-backup.timer
systemctl start vaultwarden-backup.service
journalctl -u vaultwarden-backup.service -n 100 --no-pager
ls -lh /opt/vaultwarden/backups/
rclone lsf d:data/bitwarden
```

可在 `/etc/default/vaultwarden-backup` 调整远端路径及保留天数，在 `vaultwarden-backup.timer` 中调整时间；修改 systemd 单元后运行 `systemctl daemon-reload` 和 `systemctl restart vaultwarden-backup.timer`。建议定期验证备份能否恢复，不要只依赖任务执行状态。

## 常用管理命令

以下命令在安装目录内执行；自定义目录时请自行替换路径：

```bash
cd /opt/vaultwarden
docker compose ps -a                      # 服务状态
docker compose logs -f --tail=100          # 实时日志，Ctrl+C 退出
docker compose restart vaultwarden        # 重启后端，不更新镜像
docker compose logs --tail=100 caddy       # HTTPS / 反向代理排查
```

如需单独更新 Caddy，应另外安排维护窗口，手工运行 `docker compose pull caddy` 和 `docker compose up -d --no-deps caddy`。Vaultwarden 的一键升级不会替你更新 Caddy；也不会自动执行 `docker image prune`，以免影响回退。

## 目录结构与安全

```text
/opt/vaultwarden/
├── .env                 # 域名、邮箱、注册开关
├── compose.yaml         # 服务、镜像和挂载定义
├── Caddyfile            # 自动 HTTPS 和反向代理
├── data/                # 密码库、附件、密钥及管理配置
├── backups/             # 每日备份、升级前快照及旧镜像引用
├── caddy-data/          # HTTPS 证书等数据
└── caddy-config/
```

不要把 `.env`、数据库、附件、私钥、rclone 配置或备份提交到公开仓库。旧环境清理、跨目录迁移、外部数据库备份不在脚本职责内；不要删除已有目录来绕过检查。

## 开发验证

```bash
bash -n Bitwarden.sh
bash -n tests/update.sh
bash tests/update.sh
```

回归测试使用模拟 Docker、目录权限和锁，以及真实 tar 归档，覆盖安装 / 升级路由、配置保留、重复执行、备份内容、中断及各阶段失败处理；不需要 root、Docker 或网络，不会操作真实服务。上线前仍应在 Debian / Ubuntu 测试机上验证实际容器升级和备份恢复。
