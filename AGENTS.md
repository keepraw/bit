<!-- ops:common:start 这一段从 keepraw/ops 的 AGENTS-common.md 原样复制，不要在项目里改 -->
## 通用规则

### 改动范围

- 只改任务涉及的内容，不做无关的重构、改名、文件移动或格式调整。
- 新增框架或依赖、更换构建工具或升级大版本前，说明要改什么、现有方案为什么不够用，并征得用户同意。
- 沿用仓库的目录结构、命名、错误处理和测试方式。
- 只针对实际可能出现的情况添加判断、兜底逻辑或重试。
- 不得删除或跳过已有测试。

### 配置和日志

- 项目参数从环境变量读取。本地开发使用 `.env`。新增配置项时，在 `.env.example` 中列出变量名并说明用途。外部工具自行维护的凭据留在其配置中。
- 仓库、日志和错误信息中不得包含密钥。
- 日志只写入标准输出，不写入文件。

### 测试

改动代码后，执行下方“本项目”中列出的测试命令。报告中只列实际运行过的测试结果，其余测试注明“未运行”。

### 部署

按 [keepraw/ops 部署规范](https://github.com/keepraw/ops/blob/main/DEPLOY-STANDARD.md) 执行。不得自行更改部署架构。已批准的例外只在本项目说明。

- 宿主环境由 ops 一次准备。80/443 归宿主 Caddy。项目只管理自己的站点，验证后重载。
- 管理和 Web 入口只绑定 `127.0.0.1`。沿用登记端口，有新监听时更新 [registry.md](https://github.com/keepraw/ops/blob/main/registry.md#端口登记)。
- 管理操作由 root 或已有权限的管理员执行，日常任务用普通账号。不要隐式提权、写死个人账号或给 AI 助手系统管理权限。
- 升级保留原账号、配置、数据和授权。敏感备份单独授权。运行版本可追溯，恢复使用备份对应的版本。

### 文档

- 用平实的中文写明命令和路径。部署变化同步更新 `DEPLOY.md` 的基本信息、首次部署、升级、备份、恢复、下线六节。
- 新项目 `README.md` 依次介绍这是什么、本地运行、测试、配置、部署。部署一节链接 `DEPLOY.md`，可附一键命令和必要前提。

### Git

- 每个任务使用一个分支，提交一个 PR。不得直接推送到主分支。
- 提交说明用一句话概括改动。
<!-- ops:common:end -->

## 本项目

### 这是什么
在 Debian / Ubuntu 上安装、升级、备份和恢复 Vaultwarden 的单文件 Bash 脚本。

### 技术栈
Bash、Docker Engine、Docker Compose v2、Vaultwarden（本地 SQLite）、宿主机 Caddy、systemd、tar/gzip、rclone。

### 目录
- `Bitwarden.sh`：部署入口，同时生成 Compose、站点和备份任务。
- `tests/update.sh`：使用模拟 Docker 和真实 tar 的回归测试。
- `.github/workflows/test.yml`：CI。部署目录为 `/opt/vaultwarden`，不随仓库名改成 `/opt/bit`。

### 命令（本地运行、测试、检查格式和类型）
- 查看用法：`bash Bitwarden.sh --help`。部署以 root 运行，见 DEPLOY.md。
- 语法及回归：`bash -n Bitwarden.sh`、`bash -n tests/update.sh`、`bash tests/update.sh`。
- 独立的格式、类型检查命令：未知。

### 不许动的地方
保留 `./data:/data`、归档格式、升级前镜像引用和配套数据回退机制。普通升级只替换 Compose 镜像摘要，不迁移入口、重写 .env、更新 Caddy 或清理镜像。保留备份定时器和 rclone 远端名。

### 本项目的特殊约定
- 站点文件由 `Bitwarden.sh` 按 `.env` 里的 `DOMAIN` 生成：域名在安装时填写，安装入口只下载一个脚本。宿主机只保留 `/etc/caddy/sites/vaultwarden.caddy`。
- README 和 DEPLOY.md 面向非工程师，保持简短：README 不超过 100 行，DEPLOY.md 不超过 130 行；同一件事只写在一处；不写脚本内部实现。
- 安装和升级解析 `vaultwarden/server:latest`，按摘要启动。比较实际镜像 ID，记录旧镜像摘要（没有摘要时记录 ID）。恢复不追最新版本。
