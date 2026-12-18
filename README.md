# Vaultwarden

## 这是什么

单文件 Bash 安装器，管理密码库、升级快照和定时备份。

## 本地运行

普通账号在仓库根目录运行 `bash Bitwarden.sh --help` 查看命令。

## 测试

`bash tests/update.sh` 使用模拟 Docker 和临时文件。

## 配置

见 [.env.example](.env.example)。首次创建账号后立即关闭注册。敏感备份须单独授权并加密，普通升级不会切换旧任务。

## 部署

见 [DEPLOY.md](DEPLOY.md)。
