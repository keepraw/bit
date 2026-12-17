<!-- ops:version bd81365 -->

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

部署遵循 keepraw/ops 的 [`DEPLOY-STANDARD.md`](https://github.com/keepraw/ops/blob/main/DEPLOY-STANDARD.md)。不得自行更改部署架构。现有方案无法满足需求时，暂停并征求用户意见。

- 80 和 443 端口仅供宿主机 Caddy 使用。项目不另设反向代理，不自带证书或 CA。
- 容器端口只绑定 `127.0.0.1`，不得更换 `DEPLOY.md` 中登记的端口号。
- 新项目从 keepraw/ops 的 [`registry.md`](https://github.com/keepraw/ops/blob/main/registry.md#端口登记) 选取下一段空闲端口，并在任务报告中注明范围。
- 系统管理由 root 或已有权限的管理员执行，日常任务默认使用普通账号。不要写死用户名、隐式调用 sudo 或为 AI 助手授予系统管理权限。
- 先核对实际运行账号、文件属主和凭据来源。升级保留原账号和数据。个人任务可复用运行账号的 rclone 授权，不默认复制整份配置。敏感备份单独授权。
- 宿主机部署目录为 `/opt/<项目名>`。原生用户服务保留原账号的家目录和配置。使用 Compose 时设置 `name:`，省略 `container_name`，不创建自定义网络。
- 站点配置从仓库的 `deploy/site.caddy` 复制，或由安装脚本生成。服务器上只保留 `/etc/caddy/sites/<项目名>.caddy` 一份。
- 修改部署时（包括运行账号、授权来源、端口、域名、数据位置和备份方式），同步更新 `DEPLOY.md`。端口变更还需提醒用户更新 keepraw/ops 的 `registry.md`。

### 文档

| 文件 | 章节名称和顺序（固定） |
| --- | --- |
| `README.md` | 这是什么、本地运行、测试、配置、部署 |
| `DEPLOY.md` | 基本信息、首次部署、升级、备份、恢复、下线 |

`README.md` 的“部署”一节只写“见 DEPLOY.md”。

文档使用平实的中文，注明具体命令和路径。行为变更时同步更新文档。

### Git

- 每个任务使用一个分支，提交一个 PR。不得直接推送到主分支。
- 提交说明用一句话概括改动。
<!-- ops:common:end -->

## 本项目
以下内容优先于上面的通用规则。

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
保留 `./data:/data`、归档格式、升级前镜像引用和配套数据回退机制。不要在普通升级时迁移入口、重写配置、更新 Caddy 或清理镜像。备份定时器、rclone 远端名和镜像标签沿用现有约定。

### 本项目的特殊约定
- 站点文件由 `Bitwarden.sh` 按 `.env` 里的 `DOMAIN` 生成：域名在安装时填写，安装入口只下载一个脚本。宿主机只保留 `/etc/caddy/sites/vaultwarden.caddy`。
- README 和 DEPLOY.md 面向非工程师，保持简短：README 不超过 100 行，DEPLOY.md 不超过 130 行；同一件事只写在一处；不写脚本内部实现。
- Vaultwarden 使用 `latest`；升级比较实际镜像 ID，记录旧镜像 digest（无 digest 时记录 ID）。
