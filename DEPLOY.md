## 基本信息

| 项目 | 内容 |
| --- | --- |
| 域名 | 见 zzvw/ops 的 inventory.md；安装时填写，保存在 `.env` 的 `DOMAIN` |
| 服务器 | 见 zzvw/ops 的 inventory.md |
| 目录 | `/opt/vaultwarden`；以下命令按默认目录，以 root 执行 |
| 本机端口 | `127.0.0.1:8100`，明文 HTTP 转到容器的 80 |
| 公网端口 | 80、443 只归宿主机 Caddy；UDP 443 可选，用于 HTTP/3 |
| 数据位置 | `/opt/vaultwarden/data/`：SQLite、附件、Send 文件、密钥及设置；归档在 `/opt/vaultwarden/backups/` |
| 密钥 | 安装脚本没有定义密钥变量；rclone 凭据由 root 的 `rclone config` 管理 |
| 外部服务 | DNS、Docker 软件源和镜像仓库、Caddy 使用的证书签发服务、rclone 远端 `d:` |

`vaultwarden/server:latest` 是已知例外：升级按镜像 ID 判断是否有变化，并保存旧镜像的 digest（无 digest 时保存 ID）。不要清理回退需要的镜像。查看本机部署：

```bash
cd /opt/vaultwarden
docker compose ps -a
systemctl status caddy --no-pager
```

## 首次部署

在 Debian / Ubuntu 上把域名解析到本机；有 AAAA 记录时也要能通过 IPv6 访问。放行宿主机 80/443，不开放 8100。先从 **zzvw/ops 仓库根目录**运行宿主机准备脚本；它负责 apt 安装和 systemd 管理的 Caddy。`/etc/caddy/Caddyfile` 只有 `import sites/*.caddy` 一行，站点目录为 `/etc/caddy/sites`。

```bash
bash host/bootstrap.sh
systemctl is-active caddy
curl -fsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh \
  && bash /root/Bitwarden.sh install
```

项目脚本要求目标目录不存在，按提示填写域名和邮箱（兼容旧参数，邮箱不修改宿主机 Caddy 配置）。它准备 Docker、Compose 和 rclone，从保存的 `DOMAIN` 生成唯一的 `/etc/caddy/sites/vaultwarden.caddy`。脚本启动后端并执行：

```bash
caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile && systemctl reload caddy
```

创建所需账户后立即关闭注册。若通过后台保存过同名设置，还需检查后台设置。

```bash
cd /opt/vaultwarden
sed -i 's/^SIGNUPS_ALLOWED=true$/SIGNUPS_ALLOWED=false/' .env
docker compose up -d --no-deps vaultwarden
```

## 升级

**普通升级**不切换入口。旧双服务部署继续检查、备份旧 `Caddyfile`，不要求安装宿主机 Caddy。新部署只检查 `.env`、`compose.yaml` 和整个 `data/`。先读 Vaultwarden 发布说明，留出停服时间和备份空间；使用自定义 `INSTALL_DIR` 时每次都要传入原值。

```bash
curl -fsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh \
  && bash /root/Bitwarden.sh update
```

只拉取 `vaultwarden` 服务。有新镜像才停服、做本地快照、写配套的 `.image` 并重建后端；无变化不重启。若新版可能已迁移数据库，**不能只降级镜像**。保留故障现场，按 README 的“升级失败怎么办”使用同一批次的整套数据与旧镜像回退。升级快照不自动上传或清理。

**旧机器切换入口**是单独的维护操作。请先确认旧服务能用，root 的 rclone 远端可写，已按 zzvw/ops 准备宿主机 Caddy、站点目录和主配置。若旧容器正占着 80/443，不需提前停它来强启宿主机 Caddy；已安装但未运行的服务会在脚本释放端口后启动。宿主机准备工作未完成时不要开始切换。

```bash
cd /opt/vaultwarden
docker compose ps -a
rclone lsf d:data/bitwarden
command -v caddy
systemctl cat caddy.service >/dev/null
test "$(cat /etc/caddy/Caddyfile)" = 'import sites/*.caddy'
curl -fsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh \
  && bash /root/Bitwarden.sh migrate-caddy
```

先由旧任务停服、做完整备份、重启后端并上传；任务不成功或没有本次的新归档就不切换。之后锁住部署，核对宿主机和镜像，保存旧配置及备份脚本，写新 Compose、站点和备份脚本，用旧 Compose 停旧入口及后端，复用原镜像启动新后端，校验并重载宿主机 Caddy。检查 `https://域名/alive` 时验证证书并要求 HTTP 200，每次失败后最多等 5 秒再试，连同请求用时总共最多 180 秒。成功后才删本地旧 `Caddyfile`；定时器和远端配置不改。

切换失败时脚本恢复旧 Compose、旧 `Caddyfile`、旧备份脚本和宿主机站点原状，恢复宿主机 Caddy 原来的运行状态，再启动旧服务并检查旧入口。若报 `Rollback could not be verified`，**不要运行普通升级**。先查 Docker、端口及 Caddy 日志；脚本保留切换现场并打印 `Saved files`。以下是修复报错后，在同一维护窗口、默认部署目录中手工完成回退的命令；使用本次打印的目录，不要猜时间戳：

```bash
read -r -e -p '本次 Saved files 的完整路径：' saved
bash -s -- "$saved" <<'ROLLBACK'
set -euo pipefail
source /root/Bitwarden.sh
cd /opt/vaultwarden
saved=$1
for f in backup.sh Caddyfile compose.yaml; do test -f "$saved/$f"; done
active=$(cat "$saved/host-active")
[[ "$active" == true || "$active" == false ]]
acquire_update_lock
docker compose -p vaultwarden stop vaultwarden
cp -p -- "$saved/compose.yaml" "$saved/Caddyfile" .
cp -p -- "$saved/backup.sh" /usr/local/sbin/vaultwarden-backup.sh
if [[ -f "$saved/site.caddy" ]]; then cp -p -- "$saved/site.caddy" /etc/caddy/sites/vaultwarden.caddy
else rm -f -- /etc/caddy/sites/vaultwarden.caddy; fi
if [[ "$active" == true ]]; then
  reload_caddy
else
  systemctl stop caddy
fi
docker compose up -d --no-deps --pull never --wait --wait-timeout 180 vaultwarden
docker compose start caddy
wait_alive "$(saved_domain /opt/vaultwarden)"
ROLLBACK
```

切换成功后检查入口，再用客户端验证登录、同步及附件。确认后才另行运行 `update`。旧 `caddy-data/`、`caddy-config/` 默认保留；确认不再需要旧证书或退回旧入口后才可手工删除。切换后请同步更新 zzvw/ops 的 `inventory.md`。

```bash
cd /opt/vaultwarden
docker compose ps -a
domain=$(sed -n 's/^DOMAIN=//p' .env)
curl -fsS "https://$domain/alive"
# 可选，仅在验证完成且不再保留旧入口后执行：
# rm -r -- /opt/vaultwarden/caddy-data /opt/vaultwarden/caddy-config
```

## 备份

服务器本地时间每天 03:30 短暂停止 Vaultwarden，归档后先重启，再上传 `d:data/bitwarden`。默认本地和远端保留 14 天，只清理 `vaultwarden-full-*.tar.gz`。新归档含 `.env`、`compose.yaml`、整个 `data/`；未切换的旧归档多一项 `Caddyfile`。不含容器、镜像、证书、rclone 凭据或 systemd 配置。

以 root 配置远端名 `d` 后启用定时器。手动开始一次完整备份会短暂停服；检查本次生成的新文件，而不只看服务退出码：

```bash
rclone config
rclone listremotes
systemctl enable --now vaultwarden-backup.timer
systemctl list-timers vaultwarden-backup.timer
systemctl start vaultwarden-backup.service
journalctl -u vaultwarden-backup.service -n 100 --no-pager
ls -lt /opt/vaultwarden/backups/
rclone lsf d:data/bitwarden
```

从远端取回指定归档并检查是否完整可读。定期在独立的恢复机按下节演练，用客户端实际打开密码库、附件并同步；仅能列出文件不代表恢复成功。

```bash
read -r -p '上面列出的完整备份文件名：' name
umask 077
rclone copyto "d:data/bitwarden/$name" "/root/$name" \
  && gzip -t -- "/root/$name" \
  && tar -tzf "/root/$name" .env compose.yaml data/db.sqlite3
```

## 恢复

**重装后优先使用 `restore-config 归档路径`。** 安装 [Docker Engine 和 Compose v2](https://docs.docker.com/engine/install/)，按“首次部署”准备并启动宿主机 Caddy。安装 rclone，需要从远端取档时先恢复 root 的 rclone 配置或重新配置 `d:`。Docker 容器、镜像及这些系统配置均不在归档中。

```bash
apt-get update && apt-get install -y rclone
systemctl enable --now docker
docker info
docker compose version
systemctl is-active caddy
curl -fsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh
read -r -e -p '用于恢复的可信完整归档绝对路径：' archive
tar -tzf "$archive" && bash /root/Bitwarden.sh restore-config "$archive"
```

目标 `/opt/vaultwarden` 必须不存在或为空；任何已有 Vaultwarden 容器（包括已停止的）都会让恢复在解包前退出，提示已有部署应使用 `update` 或 `migrate-caddy`。只解出 `.env`、`compose.yaml` 和整个 `data/`，**不要只拷 `db.sqlite3`**；须包括存在的 `db.sqlite3-wal`、`db.sqlite3-shm`、附件、Send 和 RSA 密钥。脚本不改写解出的数据文件，在首次启动前另存 `/opt/vaultwarden/backups/vaultwarden-before-first-start-*.tar.gz`。启动后 Vaultwarden 自身可能写入或迁移数据库。

新旧归档都忽略其中的 `Caddyfile`，站点一律由脚本根据归档 `.env` 中的 `DOMAIN` 生成。旧双服务 Compose 先转换为新布局，新 Compose 原样使用。拉取配置声明的镜像（默认 `latest`）并创建后端后，脚本校验、重载 Caddy，复用安装流程写入 `/usr/local/sbin/vaultwarden-backup.sh`、`/etc/default/vaultwarden-backup`、`/etc/systemd/system/vaultwarden-backup.{service,timer}`，最后检查 HTTPS `/alive`。没有 `d:` 时会提示，任务已安装、定时器不启用；配置好后按“备份”启用。未另存的证书由宿主机 Caddy 重新签发，需 DNS 和公网端口可达。

失败时脚本停在报出的阶段，保留已解出的数据和已完成的启动前副本。不要清空目录、运行 `docker compose down -v` 或反复运行 `update`。容器列表为空说明尚未创建容器；恢复不是普通升级。检查服务、登录、密码库、同步、附件都正常后，才运行以后的升级：

```bash
cd /opt/vaultwarden
docker compose ps -a
docker compose logs --tail=100 vaultwarden
# 完成客户端验证后再执行；若镜像未变，不会重启：
bash /root/Bitwarden.sh update
```

**手工备用：** 以下是从可信归档、在空目标上开始的完整步骤，不要在自动恢复失败的非空目录上重新解包。先满足上面的 Docker、Caddy 和 rclone 前提。仍用脚本生成站点，不把旧 `Caddyfile` 装到宿主机。

```bash
read -r -e -p '可信归档的绝对路径：' archive
bash -s -- "$archive" <<'RESTORE'
set -euo pipefail
source /root/Bitwarden.sh
dir=/opt/vaultwarden
archive=$1
umask 077
check_archive "$archive"
acquire_update_lock
require_no_vaultwarden
[[ ! -L "$dir" && ( ! -e "$dir" || ( -d "$dir" && -z "$(find "$dir" -mindepth 1 -maxdepth 1 -print -quit)" ) ) ]] || fail "目标目录必须不存在或为空"
require_host_caddy
install -d -m 0750 "$dir"
tar --keep-old-files -xzf "$archive" -C "$dir" -- .env compose.yaml data
install -d -m 0750 "$dir/backups"
copy="$dir/backups/vaultwarden-before-first-start-$(date +%Y%m%d-%H%M%S)-$$.tar.gz"
tar -C "$dir" -czf "$copy.partial" data
mv -- "$copy.partial" "$copy"
domain=$(saved_domain "$dir")
services=$(compose "$dir" config --services)
case "$services" in
  vaultwarden) ;;
  $'vaultwarden\ncaddy'|$'caddy\nvaultwarden') convert_legacy_compose "$dir" ;;
  *) fail "无法识别归档中的服务" ;;
esac
write_site "$domain"
compose "$dir" config --quiet
compose "$dir" pull vaultwarden
compose "$dir" up -d --no-deps --wait --wait-timeout 180 vaultwarden
compose "$dir" ps -a
reload_caddy
write_backup_files "$dir"
wait_alive "$domain"
RESTORE
```

## 下线

从新布局下线前，先按“备份”完成最后一次上传并检查归档，暂停定时器。持共用锁停本项目、撤本站并重载 Caddy；共用锁忙则退出，等正在运行的备份或升级结束再试。数据、归档和宿主机 Caddy 保留。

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
