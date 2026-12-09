<!-- ops:common:start 这一段从 keepraw/ops 的 AGENTS-common.md 原样复制，不要在项目里改 -->
## 通用规则

### 改动范围

- 只做任务要求的事。不顺手重构、改名、挪文件、调格式。
- 不经用户同意，不新增框架、不新增依赖、不换构建工具、不升级大版本。确实需要时先问，说明要加什么、为什么现有的不够。
- 沿用本仓库已有的目录结构、命名方式、错误处理方式和测试方式。和你的习惯不同也照仓库的来。
- 不写防御性代码：不为不会发生的情况加判断、兜底、重试。
- 不删除、不跳过已有的测试。

### 配置和日志

- 配置只从环境变量读，本地放在 `.env`。新增一项配置时同时写进 `.env.example` 并加一句说明。
- 密钥不进仓库，不进日志，不进报错信息。
- 日志打到标准输出，不写日志文件。

### 测试

- 改了代码就跑本仓库的测试命令（见下方“本项目”）。
- 只汇报实际跑过的测试。没跑的、跑不了的，直接说没跑。

### 部署

- 部署遵守 keepraw/ops 的 `DEPLOY-STANDARD.md`，要点：
  - 80/443 只归宿主机 Caddy，项目不带反向代理、证书、CA。
  - 容器端口只绑 `127.0.0.1`，端口号用 `DEPLOY.md` 里登记的那个，不许换。新项目从 keepraw/ops 的 `registry.md` 领下一段空闲端口，并在报告里写明领了哪一段。
  - 目录 `/opt/<项目名>`；`compose.yaml` 写 `name:`，不写 `container_name`，不建自定义网络。
  - 站点配置只有一个来源：仓库里的 `deploy/site.caddy`，或者由安装脚本生成，二选一。服务器上只有 `/etc/caddy/sites/<项目名>.caddy` 一份，不留副本。
- 不许自行设计新的部署架构。现有方式解决不了时，停下来问用户。
- 改了部署（端口、域名、数据位置、备份方式）就在同一次任务里更新 `DEPLOY.md`，端口或域名变了时，告诉用户需要更新 keepraw/ops 的 `registry.md`。

### 文档

- `README.md` 的章节和顺序固定：这是什么、本地运行、测试、配置、部署（只写一句“见 DEPLOY.md”）。
- `DEPLOY.md` 的章节和顺序固定：基本信息、首次部署、升级、备份、恢复、下线。
- 文档用平实的话写，写具体的命令和路径。行为变了就在同一次任务里改文档。

### Git

- 一次任务一个分支、一个 PR，不直接推到主分支。
- 提交说明写做了什么，一句话。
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
