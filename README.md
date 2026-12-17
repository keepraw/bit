快速部署vaultwarden

## 安装命令

先按[首次部署](DEPLOY.md#首次部署)准备服务器，再用 root（管理员）下载脚本：

```bash
curl -fsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh
```

下载成功后，只有首次安装才运行下面这条命令。按提示输入域名（不带 `https://`）和邮箱。

```bash
bash /root/Bitwarden.sh install
```

## 命令一览表

把子命令放在 `bash /root/Bitwarden.sh` 后面。

| 子命令 | 做什么 |
| --- | --- |
| `install` | 全新安装；已有安装目录时退出 |
| `update` 或 `upgrade` | 升级已运行的密码库 |
| `auto` 或不填 | 安装目录不存在就安装，已存在就升级 |
| `setup-backup` | 将旧版备份任务切换到[专用 rclone 授权](DEPLOY.md#备份)，不改变定时器开关 |
| `restore-config` | 从指定备份恢复密码库 |
| `--help` | 查看用法 |

安装完成后按[备份说明](DEPLOY.md#备份)单独授权。普通升级保留原有备份任务。

## 关闭注册

创建好需要的账户后，关闭注册

```bash
cd /opt/vaultwarden
sed -i 's/^SIGNUPS_ALLOWED=true$/SIGNUPS_ALLOWED=false/' .env
docker compose up -d --no-deps vaultwarden
```

## 部署手册

[首次部署、升级与回退、备份、恢复、下线：见 DEPLOY.md](DEPLOY.md)。
