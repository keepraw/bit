# Vaultwarden 密码库

## 这是什么

Vaultwarden 让你把密码库放在自己的服务器上，仍然使用 Bitwarden 客户端。
这个脚本适用于 Debian 和 Ubuntu。

## 安装命令

先按[首次部署](DEPLOY.md#首次部署)准备服务器，再用 root（管理员）下载脚本：

```bash
curl -fsSL https://raw.githubusercontent.com/keepraw/bit/main/Bitwarden.sh -o /root/Bitwarden.sh
```

下载成功后，只有首次安装才运行下面这条命令。
按提示输入域名（不带 `https://`）和邮箱。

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
| `restore-config` | 从指定备份恢复密码库 |
| `--help` | 查看用法 |

## 关闭注册

创建好需要的账户后，立即关闭注册：

```bash
cd /opt/vaultwarden
sed -i 's/^SIGNUPS_ALLOWED=true$/SIGNUPS_ALLOWED=false/' .env
docker compose up -d --no-deps vaultwarden
```

成功时，已有账户仍能登录，新用户不能注册。
如果仍能注册，请检查 Vaultwarden 管理页面里的注册设置。

## 部署手册

[首次部署、升级与回退、备份、恢复、下线：见 DEPLOY.md](DEPLOY.md)。

## 开发验证

在仓库根目录运行：

```bash
bash -n Bitwarden.sh
bash -n tests/update.sh
bash tests/update.sh
```
