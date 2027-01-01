# SDK 可扩展挂载目录

镜像本体不含 Flutter / Android SDK / Gradle / Rust / apk-tools。这些组件以 **挂载式 SDK** 形态提供：compose 把本目录挂进容器 `/opt/sdks`，entrypoint **第三波【可选组件】** 后台执行各 `SDK.sh`，自动部署并注入环境变量。

内置数据库与 Redis 走同一机制：二进制不在镜像内，首启下载并解包到各自 `sdk/`，安装包部署后清理；目录在即启用、自动初始化，数据默认随容器重建清空（见[数据库 SDK](#数据库-sdk)）。

apt 安装清单（`apt-list`）同样随仓库自带：在 `packages.txt` 里维护第三方 apt 源与待安装包（支持版本锁定），容器启动时自动装上尚未安装的包（见 [apt 安装清单](#apt-安装清单)）。

## 目录结构

```
sdks/                          ← compose 挂载 → /opt/sdks
├── flutter/                   ← 工具链 SDK
│   ├── SDK.sh                 ← 部署入口（随仓库自带，官方模板）
│   ├── sdk/                   ← SDK 本体（首启下载解压，持久，运行期生成）
│   ├── cache/                 ← 持久性缓存（pub-cache 等，跨重建保留，运行期生成）
│   └── tmp/                   ← 一次性产物（下载包），部署完成即清理，平时不存在
├── android/                   ← 同上；sdk/ 即 ANDROID_SDK_ROOT（含增量包）
├── gradle/                    ← 同上；cache/gradle-home 即 GRADLE_USER_HOME
├── rust/                      ← 同上；sdk/rustup + sdk/cargo 即 RUSTUP/CARGO_HOME
├── apk-tools/                 ← 同上；bin/ 为统一 wrapper 目录
├── apt-list/                  ← apt 安装清单：SDK.sh + packages.txt（支持第三方源与版本锁定）；cache/ 为安装包缓存
├── pg/                        ← 数据库 SDK：SDK.sh + healthcheck.sh；sdk/ 存解包产物，tmp/ 为 apt/下载临时目录
├── mysql/                     ← 同上；sdk/ 为 Oracle MySQL 包与依赖库解包产物
├── opengauss/                 ← 同上；sdk/opengauss 即安装目录（/opt/opengauss 软链至此）
├── kingbase/                  ← 同上；sdk/opt/Kingbase/ES/Server（/opt/Kingbase 软链至此）
├── dm/                        ← 同上；sdk/dmdbms（/opt/dmdbms 软链至此）
└── redis/                     ← 同上
```

工具链 SDK 的 `sdk/` 与 `cache/` 均在挂载卷上：**容器重建不丢，换版本 = 删掉 `sdk/`（或改版本 env）下次启动自动重拉**。已加入 `.gitignore`，clone 仓库不会拖带 GB 级二进制。数据库 SDK 的 `sdk/` 同样在挂载卷上（二进制与依赖库），数据不落在这里。

## SDK.sh 契约（自定义 SDK 按此编写）

1. **入口唯一**：目录内放一个可执行入口 `SDK.sh`，entrypoint 只认 `<目录名>/SDK.sh`；目录名即组件名（task tag / 日志名 / 停用开关变量名）。
2. **运行时机**：entrypoint 第三波以 root 后台执行，`bash SDK.sh` 调用（无需 +x）；环境变量注入：
   - `SDK_DIR`：本组件目录（手动重跑可省略，脚本自动取自身所在目录）；
   - `SDK_OWNER`：主账号名（非 root 时部署完成后需 `chown -R` 给它）；
   - 容器已导出的环境变量原样继承（如数据库统一密码 `DB_PASSWORD`）。
3. **并发闸门**：全部 SDK 共用一个闸门，**同时在途最多 3 个，完成一个补位一个**；下发顺序为目录名字典序。排队中的任务在 `docker logs` 里是"排队"状态行，获得槽位后变"部署中"。
4. **幂等**：每次容器启动（含 docker restart）都会重跑。已部署时只做 env 注入与软链修复，秒过；版本变更走增量或整目录重部署。
5. **一次性产物及时清理**：下载包、临时解压目录一律落在 `tmp/`，部署完成立即 `rm -rf`；需要跨重建保留的（依赖缓存等）放 `cache/`。
6. **env 注入**：写 `/etc/profile.d/zz-sdk-<组件名>.sh`（登录/SSH/agent 会话生效；文件名字典序保证在 `opencode-env.sh` 之后追加 PATH）。同时把主命令软链到 `/usr/local/bin`，保证 `docker exec` 等非登录 shell 也可用。
7. **失败语义**：尽早失败（依赖自检前置）、`==> [组件名] FATAL: ...` 暴露并非零退出；不终止容器，`docker logs` 出一行"失败"状态行并附日志路径。完整日志落 `/var/log/init/sdk-<组件名>.log`（成功后归档为 `第三波-sdk-<组件名>.log`）；`docker logs` 对任务只输出状态行。常驻程序（数据库）自身的运行日志在 `/var/log/supervisor/<程序段名>.log`（见下方[日志位置](#日志位置)）。
8. **健康检查（可选）**：目录内放 `healthcheck.sh` 即参与容器健康判定——`base/healthcheck.sh` 每次以 `bash` 逐个执行，退出码 0 为健康，非 0 则容器判不健康。常驻服务类 SDK（如数据库）应提供。
9. **停用开关**：compose `environment:` 设 `ENABLE_<目录名大写>=0` 即跳过——不下发部署、不参与健康检查，`docker logs` 打一行"跳过"。目录名转变量名：字母转大写，其余字符逐个转下划线（`apk-tools` → `ENABLE_APK_TOOLS`）。

模板骨架（复制到 `sdks/<你的组件>/SDK.sh` 改造即可）：

```bash
#!/usr/bin/env bash
set -euo pipefail
SDK_NAME="my-sdk"
SDK_DIR="${SDK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SDK_OWNER="${SDK_OWNER:-}"
log()   { echo "==> [${SDK_NAME}] $*"; }
fatal() { echo "==> [${SDK_NAME}] FATAL: $*" >&2; exit 1; }

TARGET="${SDK_DIR}/sdk/my-sdk"
if [ ! -x "${TARGET}/bin/my-sdk" ]; then
    log "部署 my-sdk → ${TARGET}"
    mkdir -p "${SDK_DIR}/tmp" "${SDK_DIR}/sdk"
    curl -fL --retry 5 --retry-all-errors --connect-timeout 30 \
        -o "${SDK_DIR}/tmp/my-sdk.tar.gz" "https://example.com/my-sdk.tar.gz"
    tar --no-same-owner -xzf "${SDK_DIR}/tmp/my-sdk.tar.gz" -C "${SDK_DIR}/sdk"
    rm -rf "${SDK_DIR}/tmp"            # 一次性产物即时清理
else
    log "已部署，跳过下载"
fi

mkdir -p /etc/profile.d && cat > /etc/profile.d/zz-sdk-my-sdk.sh <<EOF
export PATH="\${PATH}:${TARGET}/bin"
EOF
if [ "$(id -u)" = "0" ] && [ -n "${SDK_OWNER}" ] && [ "${SDK_OWNER}" != "root" ]; then
    chown -R "${SDK_OWNER}" "${SDK_DIR}"
fi
log "my-sdk 就绪"
```

## apt 安装清单

`apt-list` 只有一个需要维护的文件 `packages.txt`，采用分节文本格式（空行与 `#` 注释忽略）：

- **`[repo:<名称>]`**（可选）：声明第三方 apt 源（公钥下载、指纹校验与仓库配置）。仅在存在待安装包时按需补齐公钥并写入 `/etc/apt/sources.list.d/<名称>.sources`（或 `.list`）；若 `/etc/apt` 下已手动配置同一 URI 或存在非本脚本托管的同名文件，保留现有配置不重复写入。
- **`[packages]`**（可省略节头，未写节头时默认归属本节）：每行一个包：
  - `<包名>`：未安装时安装最新版；已安装即跳过（不重装、不覆盖）。
  - `<包名>=<版本号>`：锁定版本安装；已装同版本即跳过，安装后自动 `apt-mark hold` 防止误升级；修改清单版本号后重启容器自动切换。

```ini
[repo:vscode]
key_url    = https://packages.microsoft.com/keys/microsoft.asc
key_path   = /usr/share/keyrings/microsoft.gpg
key_mode   = dearmor
key_fpr    = BC528686B50D79E339D3721CEB3E94ADBE1229CF
uri        = https://packages.microsoft.com/repos/code
suites     = stable
components = main
arch       = $(arch)
format     = sources

[packages]
code
cowsay
fonts-wqy-microhei   # 行内注释
```

`[repo:<名称>]` 字段说明：`key_url`（公钥地址，必填）、`key_path`（公钥保存路径，必填）、`key_mode`（`raw` 默认原样保存 `.asc` / `dearmor` 转二进制 `.gpg`）、`key_fpr`（可选，40 位十六进制主指纹校验）、`uri`（仓库地址，必填）、`suites`（发行版代号，必填，支持 `$(codename)`）、`components`（组件，必填）、`arch`（可选，支持 `$(arch)`，默认当前架构）、`format`（`sources` 默认 deb822 / `list` 单行格式）。

- **生效时机**：改完清单后重启容器；容器内手动执行是 `sudo bash /opt/sdks/apt-list/SDK.sh`。
- **幂等与保留**：所有包均已安装且满足版本要求时，脚本立即退出，不访问网络、不动 `/etc/apt`、不重复安装覆盖用户配置。`docker restart` 保留已装软件包；容器重建后下次启动自动补齐公钥、源配置并重装。
- **安装包缓存**：安装时下载的 `.deb` 留在 `sdks/apt-list/cache/archives/`（已加入 `.gitignore`，随挂载卷跨容器重建保留）。容器重建后的重装里，版本相同的包直接取缓存，不再重新下载（apt 索引仍需联网刷新）。安装成功后，清单里每个包在缓存里只保留一版安装包：锁版本的包是清单里的版本，不锁版本的包是仓库当前最新版（即重建时会装的那一版）。修改清单里的版本号并重启容器，新版本下载并留下安装包，旧版本的安装包随即清掉。清空缓存即删除该目录，下次有包要装时自动重建。
- **为已装的包补齐缓存**：缓存是空的时（例如刚启用、或删过缓存），容器重建后的首次安装仍会下载一遍并留下安装包，之后的重建才取用缓存。要让下一次重建直接取用，在容器里手动预热一次，只下载不安装：

  ```bash
  sudo bash /opt/sdks/apt-list/SDK.sh --warm-cache
  ```

  清单里的包按锁定版本下载（未锁版本的取仓库当前最新版），已安装的包不会被重装或改动，缓存同样只保留这些版本。容器启动时的自动执行不带这个参数，已满足时照旧不联网。
- **勿整目录挂载 `/etc/apt`**：把宿主机目录挂到整个 `/etc/apt` 会遮蔽镜像自带的 `sources.list.d/debian.sources`、`apt.conf.d/`、`keyrings/` 与 `trusted.gpg.d/`，清单里的包因基础依赖无法解析而装不上；挂载目录为空时，脚本检测到 `/etc/apt/apt.conf.d` 缺失即以 FATAL 退出。`/etc/apt` 无需持久化：第三方源配置由本脚本写入，公钥落在 `/usr/share/keyrings/`，容器重建后自动补齐并重装。
- **出错**：任意一行语法、包名、版本号、字段或指纹不合法时整份清单不执行并指出行号；安装日志全量落在 `/var/log/init/` 下 `apt-list` 的任务日志里。环境变量 `APT_NO_INSTALL_RECOMMENDS=1` 可跳过推荐包安装（默认跟随官方推荐行为安装）。

### 内置 GUI 软件数据与策略文件清单

仓库自带的 `sdks/apt-list/packages.txt` 默认声明了 **Claude Desktop**（锁定 `19.28495.1`）、**VS Code**（`code`，锁定 `1.151.0-1797318014`）与 **ChatGPT Desktop**（`chatgpt`，不锁版本，安装仓库当前最新版）。以下路径按需自行挂入 `docker-compose.yml`，未直接写入仓库默认 compose：

#### 1. Claude Desktop

| 类别 | 容器内路径 | 说明 |
|---|---|---|
| MDM 组织策略（Desktop） | `/etc/claude-desktop/managed-settings.json` | Claude Desktop Linux 托管策略文件（3P / 网关 / 组织策略）。**严格权限要求**：`/etc/claude-desktop` 目录（推荐 `0755`）与 `managed-settings.json` 文件（推荐 `0644`）均须为真实路径（非软链）、属主 `root:root` 且不可对组或其他用户可写，否则应用拒绝加载该文件并同时禁用本地配置（原因见 `main.log`） |
| 组织策略（Claude Code） | `/etc/claude-code/managed-settings.json` | Claude Code 托管策略（Code 标签页与 CLI 共用）；托管 MCP 可选挂 `/etc/claude-code/managed-mcp.json` |
| 标准版用户数据 | `/home/development/.config/Claude` | 标准模式配置（含 `claude_desktop_config.json`）、登录态、本地存储与日志（`logs/main.log`） |
| 3P 模式用户数据 | `/home/development/.config/Claude-3p` | 3P 模式配置（`configLibrary/`）、会话、记忆、缓存与日志（`logs/`） |
| 产物与定时任务输出 | `/home/development/Claude` | Live artifacts 与定时任务输出目录 |
| Claude Code 共享数据 | `/home/development/.claude`、`/home/development/.claude.json` | Code 标签页与终端 CLI 共用的配置与会话记录（默认 compose 已挂载） |
| 密钥环（可选） | `/home/development/.local/share/keyrings` | GNOME Keyring 保存登录凭据时持久化此目录 |

#### 2. VS Code

| 类别 | 容器内路径 | 说明 |
|---|---|---|
| 用户配置与状态 | `/home/development/.config/Code` | `User/settings.json`、`keybindings.json`、`snippets/`、`globalStorage/`、`workspaceStorage/` 与界面状态 |
| 客户端扩展与启动参数 | `/home/development/.vscode` | 图形客户端安装的扩展（`extensions/`）与 `argv.json` |
| 共享数据（可选） | `/home/development/.vscode-shared` | VS Code 跨配置共享目录 |
| Remote-SSH 服务端 | `/home/development/.vscode-server` | 远程开发服务端数据（默认 compose 已挂载） |
| 组织策略（可选） | `/etc/vscode/policy.json` | VS Code 1.106+ Linux JSON 托管策略文件 |

#### 3. ChatGPT Desktop（内置 Codex）

原生 Chromium 壳（内核 Chromium 159，非 Electron），桌面入口 ID 为 `chatgpt`，注册 `codex://` URL scheme。

| 类别 | 容器内路径 | 说明 |
|---|---|---|
| MDM 组织策略 | `/etc/opt/codex/policies` | Chromium 风格 JSON 托管策略目录（`managed/` 与 `recommended/`） |
| 用户数据 | `/home/development/.config/Codex` | 登录态、本地配置、Codex 运行时元数据与日志 |
| 缓存 | `/home/development/.cache/Codex` | Codex 运行时包下载缓存（可挂卷避免重建后重复下载） |

## 数据库 SDK

| 目录 | 组件 | 端口 | 账号 | 容器内连接 |
|---|---|---|---|---|
| `pg` | PostgreSQL 17 | 15432 | postgres | `psql -U postgres`（socket 免密） |
| `mysql` | MySQL 8.4 | 13306（X 插件 23360） | root | `mysql -u root -p"$DB_PASSWORD"` |
| `opengauss` | openGauss 7.0.0（Oracle 兼容模式） | 15433 | omm | `gsql -h 127.0.0.1 -p 15433 -U omm -W "$DB_PASSWORD" -d postgres` |
| `kingbase` | KingbaseES V9R2（oracle 模式） | 54321 | system | `ksql -p 54321 -U system -d test`（socket 免密） |
| `dm` | 达梦 DM8 | 15236 | SYSDBA | `disql 'SYSDBA/"$DB_PASSWORD"@localhost:15236'` |
| `redis` | Redis 8 | 16379 | redis（另保留官方默认用户 default） | `REDISCLI_AUTH="$DB_PASSWORD" redis-cli -p 16379` |

- **部署与安装包**：二进制不在镜像内，首启由各 `SDK.sh` 下载并解包到 `sdks/<目录>/sdk/`：PostgreSQL 与 Redis 经系统 apt 源（镜像自带 Debian trixie 配置）下载，openGauss 主包经华为云 OBS 下载、缺失依赖经系统 apt 源下载，MySQL 主包经教育网联合镜像站的 Oracle 官方源（`mirrors.cernet.edu.cn`，统一入口自动跳转就近成员镜像，`MYSQL_MIRROR` / `MYSQL_KEY_URL` 可覆盖）下载、缺失依赖经系统 apt 源下载，KingbaseES 经阿里云 OSS 下载，DM8 经本仓库 GitHub Release（tag `No`）下载。只解包不执行包脚本、不改动系统已装软件；安装包与 apt 索引落在 `tmp/`，部署完成即整体删除。系统路径（`/usr/lib/postgresql/17`、`/usr/share/postgresql/17`、`/usr/sbin/mysqld`、`/usr/lib/mysql`、`/usr/share/mysql-8.4`、`/opt/opengauss`、`/opt/Kingbase`、`/opt/dmdbms` 等）每次启动软链到 `sdk/`，缺失依赖库解包在 `sdk/usr/lib/x86_64-linux-gnu` 并经 `/etc/ld.so.conf.d/zz-sdk-<目录>.conf` 注册 ldconfig；删掉某库的 `sdk/` 后重启容器即重新部署。
- **密码**：统一取 `DB_PASSWORD`。五个关系库仅首启初始化时写入，已有数据不追溯（改密进容器 `ALTER USER`）；Redis 每次启动按当前值重写配置，密码始终与该变量一致。openGauss 初始用户密码的字符仅限数字、字母与官方文档列出的特殊字符（`~!@#$%^&*()-_=+\|[{}]:;,.<>/?`），不能含空格与引号；openGauss / DM8 有强制复杂度（见 compose 注释）。
- **内存预算**：达梦与 openGauss 各按 4GB 配置，和密码一样仅首启初始化时写入，已有数据不追溯。达梦由初始化工具按 4GB 预算推导全部内存参数；openGauss 写入实例内存上限 `max_process_memory` 与四个共享缓冲区的取值，它只在扣掉这些之后留给查询的动态内存不少于 2GB 时才启用内存限额，所以不要单独调大这几个缓冲区。
- **连接**：上表命令以主账号身份直接执行。各库客户端命令由各自 `SDK.sh` 每次启动重建入口：`/usr/local/bin` 下的包装脚本（PostgreSQL 全部客户端、`gsql`、`ksql`、`disql`）转执行 SDK 内的全路径二进制（PostgreSQL 客户端入口设默认 `PGPORT=15432`，`gsql` 入口导出包内库路径 `LD_LIBRARY_PATH`），MySQL 与 Redis 的客户端软链到 `/usr/bin`（指向 SDK 内二进制）。`/usr/local/bin` 在镜像 `PATH` 与登录 shell 默认 `PATH` 上，登录 shell 与 `docker exec` 等非登录 shell 均可直接调用。socket 免密的范围：PostgreSQL 与 KingbaseES 对任意系统账号开放；openGauss 仅初始用户 omm 以系统账号 omm 身份可免密；MySQL、达梦、Redis 一律密码。达梦密码本身含双引号时连接串无法表达，改用 `disql SYSDBA@localhost:15236` 按提示输入密码。各库走 TCP 均为 `127.0.0.1` 加上表端口；PostgreSQL 的客户端入口默认端口即 15432，`psql -U postgres` 走 socket 免密不必带端口，直接调用 sdk 内二进制（`/usr/lib/postgresql/17/bin/` 下）时须显式带 `-p 15432`（socket 文件名含端口号）。
- **监听与端口**：各库统一 `0.0.0.0`，对外暴露由 compose 端口映射控制（默认不发布端口）。端口即上表"端口"列：PostgreSQL、openGauss、MySQL、达梦、Redis 在 5432、5433、3306、5236、6379 的基础上各加 10000，MySQL 的 X 插件端口同样加 10000 为 23360，KingbaseES 保持官方默认 54321，以错开默认端口，容器以宿主网络运行时不与宿主机上已有的服务抢端口。端口是各 `SDK.sh`、`healthcheck.sh` 与 `base/supervisord.conf` 的共同约定，改动须同步。
- **数据位置与生命周期**：数据目录在挂载目录之外（`/var/lib/postgresql`、`/var/lib/mysql`、`/var/lib/opengauss`、`/var/lib/kingbase`、`/var/lib/dm8`、`/var/lib/redis`），默认落容器可写层——**容器重建即全新**（换镜像、`docker compose down` 后再 `up`）；`docker restart`、宿主重启、异常自动拉起仍是同一个容器，数据保留。需要跨重建保留某个库的数据时，在 compose 为对应路径挂卷即可，`SDK.sh` 对"镜像留空数据目录 / 挂空卷 / 挂已有数据卷"三种场景统一幂等。挂卷时，挂载目录与其中的数据文件由各 `SDK.sh` 每次启动对齐为该库自己的系统账号，宿主上由 Docker 代建的目录可直接挂用；属主已相符时不遍历数据卷。
- **首启耗时**：首次部署含下载安装介质，耗时取决于网络（DM8 约 860MB，其余为数十至数百 MB 量级），与各库初始化（5-30s）都在后台进行，不阻塞 SSH / 主服务就绪；已部署后启动秒过。初始化期间容器被停止，下次启动由各脚本的 `.initializing` 标记识别并清理重建。
- **拉起方式**：`SDK.sh` 只做初始化并经 `supervisorctl` 拉起 `base/supervisord.conf` 中对应的程序段（`autostart=false`）。手动重跑：`sudo bash /opt/sdks/<目录>/SDK.sh`；已初始化时直接 `supervisorctl start <程序名>`。
- **DM8 的 CPU 要求**：当前构建要求 AVX-512 指令集，不支持的 CPU 上 SDK 部署失败（FATAL 提示）、容器照常运行；此类机器设 `ENABLE_DM=0` 跳过。

## 日志位置

`docker logs`（容器 stdout）只有状态行：波次行、每个任务的下发与成功/失败状态行（附任务日志路径）、OpenChamber 与 Magpie 的 Web UI 入口地址行，以及入口脚本同步段的 `[组件] - …` 提示行（账号、SSH、OpenChamber 密码、GitHub 私钥、X11 显示）。过程细节分三类文件，都在容器可写层、容器内全员可读：

| 日志 | 位置 | 内容 |
|---|---|---|
| 任务日志 | `/var/log/init/<阶段>-<tag>.log`（失败任务保持 `<tag>.log`，不带阶段前缀） | `SDK.sh` 等后台任务的完整输出；拉起常驻程序的任务日志写明该程序的日志路径 |
| 程序日志 | `/var/log/supervisor/<程序段名>.log` | supervisord 托管程序（`openchamber`、`magpie`、`dockerd`、`postgresql`、`mysql`、`opengauss`、`kingbase`、`dm`、`redis`）的 stdout 与 stderr 合并输出；跨启动追加，每次拉起前有一行带时间戳的启动分隔行（`===== <日期 时间> 启动 <程序段名> =====`），程序自身的输出多不带时间戳，跨启动的时间定位靠这一行与 `/tmp/supervisord.log` 里启动、退出的时间戳；按大小轮转，现行文件 10MB，另保留 `.log.1`、`.log.2`。`magpie.log` 含 Magpie 横幅里的登录链接，贴日志给别人时注意 |
| supervisord 自身日志 | `/tmp/supervisord.log` | 程序段的状态迁移（spawned / exited / gave up 等） |

查看示例（宿主机上执行）：`docker exec Development tail -n 100 /var/log/supervisor/redis.log`。数据库自带的日志文件不在此列，仍按各自约定落盘：openGauss 在数据目录的 `pg_log`，KingbaseES 在数据目录的 `sys_log`，达梦在 `/opt/dmdbms/log`（即 `sdks/dm/sdk/dmdbms/log`）。

## 官方组件与版本覆盖

| 组件 | 默认版本 | 覆盖 env | 备注 |
|---|---|---|---|
| flutter | 3.44.4 | `FLUTTER_VERSION` | 依赖同挂载的 android 组件 + JDK 21；首启自动预热 Dart 缓存 |
| android | cmdline-tools 11076708 | `ANDROID_CMDLINE_TOOLS_BUILD`、`ANDROID_SDK_PACKAGES` | 包清单变更走 sdkmanager 增量安装 |
| gradle | 9.6.0 | `GRADLE_VERSION` | 多版本共存（按版本分目录）；依赖缓存随挂载持久 |
| rust | 1.95.0 | `RUST_VERSION`、`RUST_MIRROR` | rustup 机制，换版本增量装、旧工具链保留；镜像默认国内 rsproxy.cn（rustup-init/dist/crates 全链路），安装失败自动退化官方源重试一次，`RUST_MIRROR=official` 强制官方，显式设 `RUSTUP_DIST_SERVER`/`RUSTUP_UPDATE_ROOT` 则完全尊重外部值 |
| apk-tools | 3.0.2 / 1.5.5 / 2.4.35 / 1.3.0 | `APKTOOL_VERSION` 等 4 个同名 env | 任一版本变更整目录重部署 |

覆盖方式：`docker-compose.yml` 的 `environment:` 加一行（如 `- FLUTTER_VERSION=3.45.0`），或直接修改对应 `SDK.sh` 的默认值（挂载卷上的文件，立即生效，无需重建镜像）。数据库主版本升级改对应 `SDK.sh` 里的版本号、包名与校验值，删掉该库的 `sdk/` 后重启容器重新部署；`base/supervisord.conf` 与 `healthcheck.sh` 里硬编码的版本路径（如 PostgreSQL 17）须同步修改。

## 注意事项

- **首启下载量**：官方五个工具链合计约 6-7GB（flutter ~1G tarball + dart 缓存 ~1G、android ~2G、rust ~1G、gradle ~140M、apk-tools ~100M）。第三波与主服务并行，不阻塞 SSH/OpenChamber 就绪；只要其中几个 → compose `environment:` 设 `ENABLE_<目录名大写>=0`。
- **首次启动的部署顺序**：目录名字典序、闸门 3 个在途。android / flutter / rust 这类大体积下载会长时间占用槽位，排在后面的数据库要等前面的任务完成才开始初始化；SDK 已部署后各任务秒过，数据库随即 3 个一批初始化。
- **手动重跑**：容器内 `sudo bash /opt/sdks/<组件>/SDK.sh`（写 `/etc/profile.d` 需要 root）。
- **docker exec 非登录 shell**：不 source profile.d，SDK env 不在——用 `bash -l` 或直接用 `/usr/local/bin` 下的软链命令。
- **非 root 主账号**：部署产物已按 `SDK_OWNER` chown；Flutter 的 dubious ownership 由 SDK.sh 写系统级 `git safe.directory` 处理。
- **本目录不触发 CI 构建**：`sdks/**` 在各 workflow paths 白名单之外（纯运行期内容），改 SDK.sh 无需重建镜像。
