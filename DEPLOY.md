## 基本信息

以下均由 root 在 /root 执行，指定 cd 的命令组在相应目录执行。备份任务需要控制 Docker 和读取密码库数据，也由 root 执行。
默认目录是 `/opt/vaultwarden`：`data/` 放密码库，`backups/` 放备份。
Caddy 是服务器上负责 HTTPS 的程序，独占公网 80 和 443 端口。
密码库只使用本机地址 `127.0.0.1:8100`。
安装和升级时查询 `vaultwarden/server:latest`，启动和备份使用 `compose.yaml` 里的固定摘要。日常重启不会自动升级。

使用独立容器数字身份 `10810:10810`，容器内监听 8080。宿主 8100 不变。系统 Docker 应采用普通 UID 映射，确认该编号未分配。需要 Python 3。旧 root 容器禁止直接升级，先停写、停机冷备，再按恢复步骤迁移。由安装脚本按 .env 生成唯一 /etc/caddy/sites/vaultwarden.caddy。中断时保留目录，先核对容器和站点，切勿重装覆盖。

## 首次部署

先把域名指到服务器，放行 TCP 80 和 443，限制仅管理员访问。新机先按 [ops](https://github.com/keepraw/ops#初始化服务器) 准备 Docker、Compose 和宿主 Caddy，另执行 `apt-get update && apt-get install -y rclone`。已有依赖跳过。执行以下命令，按提示输入域名。

```bash
curl -qfsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh &&
  bash /root/Bitwarden.sh install
```

- 成功：能通过自己的域名打开密码库并创建账户。
  随即在 /opt/vaultwarden 执行 `sed -i 's/^SIGNUPS_ALLOWED=true$/SIGNUPS_ALLOWED=false/' .env && docker compose up -d --no-deps vaultwarden`。用 `docker compose top vaultwarden` 和 `stat -c '%u:%g' data data/db.sqlite3` 核对身份和写入，确认注册已关闭再开放。
- 失败：核对域名和端口，用 `journalctl -u caddy -n 50 --no-pager` 查看 Caddy 的报错。

## 升级

由 root 一键升级。脚本会先拉取最新镜像并验证摘要，再停服冷备。实际镜像没有变化时只补齐摘要，不重启。
```bash
curl -qfsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh &&
  bash /root/Bitwarden.sh update
```

- 成功：显示 `update completed` 或 `already up to date`，客户端仍能登录和同步。
- 失败：用 `docker compose -f /opt/vaultwarden/compose.yaml logs --tail=100 vaultwarden` 查看原因。

**回退必须同时恢复旧镜像和同一次升级前的快照（当时保存的配置和数据）。**
回退后看不到快照之后的新改动。
把 `<快照绝对路径>` 换成本次升级输出的 `vaultwarden-upgrade-` 开头的 `.tar.gz` 完整路径。
在同一个终端逐步执行，哪一步报错就停在哪一步。

1. 等其他备份或升级结束，进入维护终端：`flock /run/lock/vaultwarden-backup.lock bash`
2. 进入密码库目录：`cd /opt/vaultwarden`
3. 选中快照：`snap='<快照绝对路径>'`
4. 确认能列出配置和数据库：`tar -tzf "$snap" .env compose.yaml data/db.sqlite3`
5. 给配套 `.image` 文件记录的旧镜像起本机名字：`docker image tag "$(cat "$snap.image")" vaultwarden-rollback:local`
6. 记下定时备份是否显示 `active`：`systemctl show --property=ActiveState --value vaultwarden-backup.timer`
7. 暂停定时备份：`systemctl stop vaultwarden-backup.timer`
8. 停止密码库：`docker compose stop vaultwarden`
9. 为当前文件建一个保留目录：`keep=$(mktemp -d "$PWD/backups/before-rollback.XXXXXXXX")`
10. 把当前配置和数据移进去：`mv -- .env compose.yaml data "$keep/"`
11. 恢复快照中的配置和全部数据：`tar --keep-old-files -xzf "$snap" -- .env compose.yaml data`
12. 指定第 5 步的旧镜像：`sed -i -E 's|^([[:space:]]+image: ).*|\1vaultwarden-rollback:local|' compose.yaml`
13. 确认只显示 `vaultwarden-rollback:local` 再继续：`docker compose config --images vaultwarden`
14. 启动密码库：`docker compose up -d --no-deps --pull never --wait --wait-timeout 180 vaultwarden`
15. 验证登录、同步和附件后退出维护终端：`exit`
16. 核对下方镜像摘要后，仅当第 6 步显示 `active` 时恢复定时备份：`systemctl start vaultwarden-backup.timer`

- 成功：快照里的密码和附件都能打开。
  回退后使用本机标签。恢复定时备份或重新升级前，将 `compose.yaml` 的镜像改成这次 `.image` 对应的原摘要，核对运行镜像 ID。只有本机 ID 时先找回匹配的原摘要。
- 失败：保留快照和现场文件，不要启动其他版本。
  若第 5 步缺镜像且 `.image` 含 `@sha256:`，可用 `docker pull "$(cat "$snap.image")"` 取回后重做这一步。
  若只记录了 `sha256:` 编号，必须找回本机的旧镜像才能继续。

## 备份

本地 backups 目录须使用加密存储，归档只压缩。每天 03:30 备份，默认保留 14 天。定时任务只使用专用配置，不读取个人或 root 默认的 rclone 配置。
在存储端创建只允许管理密码库备份的凭据。用它配置远端 `d`，使用加密存储（如 rclone crypt）。配置和解密密钥不在归档里，另行加密保管。
```bash
install -d -m 700 /etc/vaultwarden-backup
umask 077
rclone --config /etc/vaultwarden-backup/rclone.conf config
chmod 600 /etc/vaultwarden-backup/rclone.conf
```

**旧版切换**：普通升级不改备份任务。先下载新版脚本，保留原授权和旧脚本副本，再执行 `bash /root/Bitwarden.sh setup-backup`。它只替换备份脚本，定时器开关不变。验证失败时暂停定时器，恢复旧脚本和原开关。

首次安装或恢复时，专用配置缺少 `d:` 就不会启用定时器。授权后先做一次备份（密码库会短暂停用），看到本次的 `vaultwarden-full-` 文件再启用定时器。
```bash
systemctl start vaultwarden-backup.service
rclone --config /etc/vaultwarden-backup/rclone.conf lsf d:data/bitwarden
systemctl enable --now vaultwarden-backup.timer
systemctl list-timers vaultwarden-backup.timer
```

核对 `NEXT` 时间、异机加密副本并定期隔离试恢复。失败时用 `journalctl -u vaultwarden-backup.service -n 50 --no-pager` 查看原因。

## 恢复

按[首次部署](#首次部署)准备宿主机与 rclone，只下载脚本（执行 curl，去掉末尾 `&&`），不要运行安装。
目标目录必须不存在或为空，机器上不能有 Vaultwarden 容器（包括已停止的）。

如需从远端下载，先按[备份](#备份)恢复专用授权和解密密钥，再执行其中的 `lsf` 命令查看文件。
把 `<备份文件名>` 换成远端列表中选定的 `.tar.gz` 文件名：
```bash
rclone --config /etc/vaultwarden-backup/rclone.conf copyto 'd:data/bitwarden/<备份文件名>' '/root/<备份文件名>'
```
- 成功：选中的文件出现在 `/root/` 下。
- 失败：先核对远端名称和文件名。

恢复使用归档内的固定摘要。若旧归档只有 `latest`，需在归档旁放置同名追加 `.image` 的文件，内容为当时的 `vaultwarden/server@sha256:…`。没有可信摘要时停止，不猜版本。含自带 Caddy 的双服务归档需先离线迁移。

旧版单服务 root 归档须在隔离空主机明确给下方命令追加 `--migrate-user`。它只改变解包副本的身份和内部端口，保留原归档和启动前副本。切换前验证解密和附件，失败则停新服务并恢复旧机原镜像与原库。
从本机文件恢复时，把 `<备份绝对路径>` 换成选定的 `.tar.gz` 文件的完整路径：
```bash
bash /root/Bitwarden.sh restore-config '<备份绝对路径>'
```

- 成功：用原账户登录，确认密码库能同步，附件能打开。
- 如果最后的 HTTPS 检查因域名还没指向新机器而超时，服务已经装好。
  把域名指过来后自己访问确认，不要重新运行恢复命令。
- 其他失败：记下报错的步骤并保留现场，不要清空目录，也不要运行 `docker compose down -v`。

## 下线

先按[备份](#备份)确认最后一次上传成功，再停止本站并保留数据：
```bash
systemctl disable --now vaultwarden-backup.timer
bash -euo pipefail <<'OFFLINE'
source /root/Bitwarden.sh
acquire_update_lock
cd /opt/vaultwarden
docker compose stop vaultwarden
rm -- /etc/caddy/sites/vaultwarden.caddy
caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile && systemctl reload caddy
OFFLINE
```

- 成功：本站不能再登录，其他站点仍能访问。
- 失败：如果提示备份或升级正在运行，等它结束再试。
  Caddy 报错时查看[首次部署](#首次部署)中的日志。
