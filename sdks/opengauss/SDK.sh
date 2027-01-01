#!/usr/bin/env bash
# ==========================================
# openGauss 7.0.0 本地数据库挂载式部署脚本（随仓库自带，官方模板）
# ==========================================
# 契约（详见 sdks/README.md）：二进制不在镜像内，首启从华为云 OBS（国内）下载
# openGauss-All-7.0.0-CentOS7-x86_64.tar.gz（sha256 门禁），展开 Server 子包到
# sdk/opengauss（其余 OM/CM/upgrade_sql 子包留 sdk/opengauss/packages 仅作完整
# 分发），安装包落在 tmp/、部署完成后整体删除；sdk/ 在挂载卷上跨容器重建持久，
# 已部署时只做系统路径软链、依赖注册与配置对齐，秒过。
# 系统路径：/opt/opengauss 每次启动软链到 sdk/opengauss（supervisord、客户端
# 包装脚本与 GAUSSHOME 固定路径不变）。
# Debian 13 适配（依赖库由本脚本经系统 apt 源（镜像自带 Debian trixie 配置）
# 下载 .deb 解包到 sdk/usr/lib/x86_64-linux-gnu 并经
# /etc/ld.so.conf.d/zz-sdk-opengauss.conf 注册进 ldconfig，安装包随后清理）：
#   - liblapacke：gaussdb 硬需 LAPACKE_* 符号，Debian 的 openblas 不含 LAPACKE 层
#     （CentOS 的含），运行期经 supervisord/SDK.sh 以 LD_PRELOAD 注入；
#   - ncurses5/tinfo5/edit.so.0/readline.so.6 为 CentOS 时代 SONAME，每次启动在
#     真实库所在目录软链至 Debian 13 对应新 SONAME（符号集超集，向前兼容）；
#   - libaio.so.1 同为 CentOS 时代 SONAME：libaio1t64 的库文件名是 libaio.so.1t64
#     （导出符号版本仍为 LIBAIO_0.1/0.4），软链补齐；
#   - 包内自带旧 libstdc++ 会反向拖累系统 libicu 加载（GLIBCXX_3.4.30 报错），
#     部署时替换为指向系统 libstdc++ 的软链；
#   - libodbc2：dblink.so 硬依赖 unixODBC（官方 openEuler/CentOS 环境自带，
#     Debian 需显式安装）；缺失后果：B 兼容库首连时 dolphin 插件
#     自动 create extension dblink 即 FATAL，整库不可用（A/C/PG 模式正常，
#     但 CREATE EXTENSION dblink 同样装不上）；部署后以 ldd 门禁把关。
# 已知缺口（冷门插件，显式启用才报错，Debian 无对应包）：
# chparser.so 缺 libscws.so.1（中文分词）、spqplugin.so 缺 libxerces-c-3.1.so、
# libaws-cpp-sdk-* 缺 libcrypto.so.10（S3 归档备份）。
# 数据目录 /var/lib/opengauss/data 在挂载目录之外，默认落容器可写层——容器重建
# 即全新、docker restart 保留；需要跨重建保留时在 compose 为 /var/lib/opengauss
# 挂卷。检测判据为数据目录 PG_VERSION（gs_initdb 产物），对"空目录 / 挂空卷 /
# 挂已有数据卷"三场景统一且幂等。
# 华为 GaussDB 企业版无公开安装包，免费可得的最完整版本即开源 openGauss 7.0.0 LTS。
# 初始化中断恢复：.initializing 标记放数据目录之外的卷根（gs_initdb 拒绝非空数据
# 目录），残留即强制清理重初始化。
# 密码：openGauss 内核强制 TCP 连接一律密码认证（pg_hba trust 不豁免）；
# 初始用户 omm 的密码即统一变量 DB_PASSWORD，经 gs_initdb --pwfile 原样传入。
# gs_initdb 对初始用户密码的校验（官方《设置密码安全策略》）：不少于 8 位且
# 大写/小写/数字/特殊字符至少三类，不得与用户名相同或互为倒序；字符仅限数字、
# 字母与官方表列出的特殊字符（~!@#$%^&*()-_=+\|[{}]:;,.<>/?）——空格、双引号、
# 反引号不在其列，单引号虽在 CREATE USER 的规则内但 gs_initdb 同样拒绝。
# 不满足时 initdb 直接失败退出（尽早失败）。仅首启初始化生效，已有数据不追溯。
# 监听：首启初始化后统一置 listen_addresses='*' 并向 pg_hba.conf 追加 0.0.0.0/0
# 放行行（同样仅新数据目录生效）；对外暴露由 compose 端口映射控制，TCP 一律密码。
# 内存：首启初始化后向 postgresql.conf 追加实例内存上限 max_process_memory 与四个共享
# 缓冲区（shared_buffers、clog_buffers、csnlog_buffers、cstore_buffers）的取值，同属仅新
# 数据目录生效。openGauss 只在扣掉共享缓冲区与线程预留后留给查询的动态内存不少于 2GB
# 时才启用内存限额。
# 端口：15433（supervisord 命令行 -p 15433；端口约定见 sdks/README.md）。
# gaussdb 另固定监听 port+1（15434，官方"通信矩阵"所称
# 内部工具连接端口 dataPortBase+1，安装后默认开启）；单节点未配置
# replconninfo，启动期 "could not create any HA TCP/IP sockets" 警告属预期。
# 容器内连接：local socket 免密仅限初始用户 omm 以系统账号 omm 身份连接
# （官方通信矩阵：local trust 仅限初始化用户且与运行数据库的 OS 用户同名），
# 即 healthcheck.sh 的 su 形式；其余连接一律密码。gsql 命令入口
# /usr/local/bin/gsql 由本脚本每次启动重建（install_client_entry），不认
# PGPASSWORD，-W 须直接带密码参数：
#   gsql -h 127.0.0.1 -p 15433 -U omm -W "$DB_PASSWORD" -d postgres
# gs_initdb 拒绝 root 运行，以镜像预建系统账号 omm（Dockerfile.base）执行；
# --dbcompatibility=A 为 Oracle 兼容模式（国产化迁移场景默认）。首启初始化约
# 10-30s（后台并行进行）。
# 版本升级（7.0.0→8.x）需同步修改本脚本的下载 URL、sha256 与 OG_VERSION，并
# 删掉 sdks/opengauss/sdk/ 重新部署。
# 运行中随时可手动拉起：supervisorctl start opengauss
# ==========================================
set -euo pipefail

SDK_NAME="opengauss"
SDK_DIR="${SDK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SDK_OWNER="${SDK_OWNER:-}"
SDK_ROOT="${SDK_DIR}/sdk"
SDK_TMP="${SDK_DIR}/tmp"
OG_VERSION="7.0.0"
OG_URL="https://opengauss.obs.cn-south-1.myhuaweicloud.com/7.0.0/CentOS7/x86/openGauss-All-7.0.0-CentOS7-x86_64.tar.gz"
OG_SHA256="88bdb16ac28c8eedea69ca6e973566a0835fe04dc38f1c02d941c6fb8d1463c3"
OG_SERVER_TAR="openGauss-Server-${OG_VERSION}-CentOS7-x86_64.tar.bz2"
OG_STAMP="${SDK_ROOT}/.installed"
OG_DEPS_PACKAGES=(
    libaio1t64
    bzip2
    libedit2
    libncurses6
    libreadline8t64
    libopenblas0-pthread
    liblapacke
    libnuma1
    liblz4-1
    libxml2
    libodbc2
)

log()   { echo "==> [${SDK_NAME}] $*"; }
fatal() { echo "==> [${SDK_NAME}] FATAL: $*" >&2; exit 1; }

# 入口模块库（镜像内）：supervisorctl_start 等待 supervisord 控制通道就绪后拉起程序段，
# 以程序段进入 RUNNING 为成功判据
[ -f /usr/local/share/entrypoint.d/lib.sh ] \
    || fatal "未找到 /usr/local/share/entrypoint.d/lib.sh（镜像入口模块库）"
source /usr/local/share/entrypoint.d/lib.sh

[ -n "${DB_PASSWORD:-}" ] || fatal "DB_PASSWORD 未设置（统一数据库密码，openGauss 用户 omm）"

# 系统路径软链：已指向目标则保留，其他形态整体替换
ensure_symlink() {
    local path="$1" target="$2"
    mkdir -p "$(dirname "${path}")" || fatal "目录创建失败：$(dirname "${path}")"
    if [ -L "${path}" ] && [ "$(readlink "${path}")" = "${target}" ]; then
        return 0
    fi
    rm -rf "${path}" || fatal "旧路径清理失败：${path}"
    ln -s "${target}" "${path}" || fatal "软链创建失败：${path} -> ${target}"
}

# sdk 内依赖库目录注册进 ldconfig（依赖 .deb 解包在 sdk/usr/lib/x86_64-linux-gnu）；
# 多个 SDK 并发部署时以 flock 串行化，保证最后一次 ldconfig 能看到全部配置
setup_ldconfig() {
    local conf="/etc/ld.so.conf.d/zz-sdk-${SDK_NAME}.conf" dir
    mkdir -p /etc/ld.so.conf.d || fatal "ldconfig 配置目录创建失败"
    {
        flock 9 || fatal "ldconfig 锁获取失败"
        {
            for dir in "${SDK_ROOT}/usr/lib/x86_64-linux-gnu" "${SDK_ROOT}/lib/x86_64-linux-gnu"; do
                [ -d "${dir}" ] && printf '%s\n' "${dir}"
            done
        } > "${conf}" || fatal "ldconfig 配置写入失败：${conf}"
        ldconfig || fatal "ldconfig 刷新失败"
    } 9>/run/ldconfig-sdk.lock
}

# 经系统 apt 源（镜像自带 Debian trixie 配置）下载指定包及其未安装依赖到
# tmp/apt，再逐个解包进 sdk/：下载缓存（.deb 与索引）随 tmp/ 在部署完成后整体
# 删除；不执行包 maintainer 脚本，也不改动系统已装软件（依赖解析以容器现有
# dpkg 状态为准，只取缺失项）。apt 状态目录指向 tmp/ 下的独立目录，不碰系统
# apt 缓存与索引。
fetch_debs() {
    local aptroot="${SDK_TMP}/apt" deb n=0
    local -a opts=()
    rm -rf "${aptroot}"
    mkdir -p "${aptroot}/lists/partial" "${aptroot}/debs/partial"
    opts=(
        -o "Dir::State::lists=${aptroot}/lists"
        -o "Dir::Cache::archives=${aptroot}/debs"
        -o "Dir::Cache::pkgcache=${aptroot}/pkgcache.bin"
        -o "Dir::Cache::srcpkgcache=${aptroot}/srcpkgcache.bin"
        -o "APT::Sandbox::User=root"
        -o "APT::Get::List-Cleanup=0"
        -o "Acquire::Languages=none"
    )
    apt-get "${opts[@]}" update || fatal "apt 索引刷新失败（检查容器网络/代理与 /etc/apt 源配置）"
    apt-get "${opts[@]}" --download-only --no-install-recommends -y install "$@" \
        || fatal "apt 包下载失败：$*"
    for deb in "${aptroot}"/debs/*.deb; do
        [ -f "${deb}" ] || continue
        dpkg-deb -x "${deb}" "${SDK_ROOT}" || fatal "解包失败：${deb}"
        n=$((n + 1))
    done
    [ "${n}" -gt 0 ] || fatal "apt 未下载到任何安装包：$*"
    log "已下载并解包 ${n} 个 .deb 到 ${SDK_ROOT}"
}

# 数据目录属主对齐的判据：所给路径的 uid:gid 全部等于该系统账号的 uid:gid
owner_matches() {
    local user="$1" path want
    want="$(id -u "${user}"):$(id -g "${user}")"
    for path in "${@:2}"; do
        [ "$(stat -c '%u:%g' "${path}")" = "${want}" ] || return 1
    done
}

# SDK 产物在挂载卷上：属主对齐为 SDK_OWNER（主账号，宿主机上可直接管理这些
# 文件）；只查顶层属主，相符不递归遍历。
align_sdk_owner() {
    local user="${SDK_OWNER:-}" uid
    [ "$(id -u)" = "0" ] || return 0
    [ -n "${user}" ] && [ "${user}" != "root" ] || return 0
    uid="$(id -u "${user}" 2>/dev/null)" || fatal "SDK_OWNER 账号不存在：${user}"
    if [ "$(stat -c '%u' "${SDK_ROOT}")" != "${uid}" ]; then
        chown -R "${user}" "${SDK_ROOT}" || fatal "SDK 目录属主对齐失败：${SDK_ROOT}"
    fi
}

deploy_opengauss() {
    if [ -f "${OG_STAMP}" ] && [ "$(cat "${OG_STAMP}")" = "${OG_VERSION}" ] \
        && [ -x "${SDK_ROOT}/opengauss/bin/gaussdb" ]; then
        log "openGauss ${OG_VERSION} 已部署（${SDK_ROOT}），跳过下载"
        return 0
    fi
    log "部署 openGauss ${OG_VERSION} → ${SDK_ROOT}/opengauss（华为云 OBS 下载）"
    rm -rf "${SDK_ROOT}" "${SDK_TMP}"
    mkdir -p "${SDK_ROOT}" "${SDK_TMP}"
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 30 \
        -o "${SDK_TMP}/openGauss-All.tar.gz" "${OG_URL}" \
        || fatal "openGauss 安装包下载失败（${OG_URL}）"
    echo "${OG_SHA256}  ${SDK_TMP}/openGauss-All.tar.gz" | sha256sum -c - \
        || fatal "openGauss 安装包 sha256 校验失败"
    mkdir -p "${SDK_TMP}/pkg" "${SDK_TMP}/stage/opengauss"
    tar -xzf "${SDK_TMP}/openGauss-All.tar.gz" -C "${SDK_TMP}/pkg" \
        || fatal "openGauss 安装包解压失败"
    tar -xjf "${SDK_TMP}/pkg/${OG_SERVER_TAR}" -C "${SDK_TMP}/stage/opengauss" \
        || fatal "openGauss Server 子包解压失败（${OG_SERVER_TAR}）"
    mkdir -p "${SDK_TMP}/stage/opengauss/packages"
    mv "${SDK_TMP}/pkg/"* "${SDK_TMP}/stage/opengauss/packages/" \
        || fatal "openGauss 子包归档失败"
    mv "${SDK_TMP}/stage/opengauss" "${SDK_ROOT}/opengauss" \
        || fatal "openGauss 部署目录落位失败"
    # 包内旧 libstdc++ 替换为系统 libstdc++ 软链（避免反向拖累系统 libicu）
    rm -f "${SDK_ROOT}/opengauss/lib/libstdc++.so.6"
    ln -s /usr/lib/x86_64-linux-gnu/libstdc++.so.6 "${SDK_ROOT}/opengauss/lib/libstdc++.so.6" \
        || fatal "openGauss libstdc++ 软链设置失败"
    fetch_debs "${OG_DEPS_PACKAGES[@]}"
    [ -x "${SDK_ROOT}/opengauss/bin/gaussdb" ] \
        || fatal "openGauss 部署后未找到 opengauss/bin/gaussdb"
    echo "${OG_VERSION}" > "${OG_STAMP}"
    rm -rf "${SDK_TMP}"
    log "openGauss ${OG_VERSION} 部署完成（安装包已清理）"
}

# CentOS 时代 SONAME 兼容软链：建在真实库所在目录（优先 sdk 内，其次系统库目录）
compat_link() {
    local link="$1" target="$2" dir
    for dir in "${SDK_ROOT}/usr/lib/x86_64-linux-gnu" /usr/lib/x86_64-linux-gnu; do
        if [ -e "${dir}/${target}" ]; then
            ln -sfn "${target}" "${dir}/${link}" \
                || fatal "兼容软链创建失败：${dir}/${link} -> ${target}"
            return 0
        fi
    done
    fatal "未找到 ${target}（openGauss 兼容软链 ${link} 无法建立；删掉 ${SDK_ROOT} 后重启容器重新部署）"
}

wire_system_paths() {
    ensure_symlink /opt/opengauss "${SDK_ROOT}/opengauss"
    # 安装树属主对齐为 omm（gaussdb 以 omm 运行并在 GAUSSHOME 下写运行期文件，
    # 与原镜像安装时的属主一致）；只查顶层，相符不递归遍历
    if [ "$(stat -c '%u:%g' "${SDK_ROOT}/opengauss")" != "$(id -u omm):$(id -g omm)" ]; then
        chown -R omm:omm "${SDK_ROOT}/opengauss" || fatal "openGauss 安装目录属主对齐失败"
    fi
    compat_link libncurses.so.5 libncurses.so.6
    compat_link libtinfo.so.5 libtinfo.so.6
    compat_link libedit.so.0 libedit.so.2
    compat_link libreadline.so.6 libreadline.so.8
    compat_link libaio.so.1 libaio.so.1t64
    setup_ldconfig
}

# 部署后依赖自检：gaussdb 能以系统账号 omm 输出预期版本，且 dblink.so 依赖的
# unixODBC 可解析（与旧构建期门禁等价，运行期部署后把关）
verify_opengauss() {
    local ver
    if ! ver="$(su -s /bin/bash omm -c 'LD_LIBRARY_PATH=/opt/opengauss/lib:/opt/opengauss/lib/postgresql LD_PRELOAD=liblapacke.so.3 /opt/opengauss/bin/gaussdb --version' 2>&1)"; then
        fatal "openGauss 自检失败（gaussdb --version）：${ver:-无输出}（删掉 ${SDK_ROOT} 后重启容器重新部署）"
    fi
    printf '%s\n' "${ver}" | grep -q "openGauss ${OG_VERSION}" \
        || fatal "openGauss 版本与预期不符（期望 openGauss ${OG_VERSION}）：${ver}"
    LD_LIBRARY_PATH=/opt/opengauss/lib:/opt/opengauss/lib/postgresql \
        ldd /opt/opengauss/lib/postgresql/dblink.so 2>/dev/null | grep -q 'libodbc.so.2 => /' \
        || fatal "openGauss dblink.so 缺少 libodbc.so.2（依赖库部署不完整；删掉 ${SDK_ROOT} 后重启容器重新部署）"
}

# 客户端命令入口 /usr/local/bin/gsql：包装脚本导出包内库路径 LD_LIBRARY_PATH 后转执行
# 真正的 gsql。/usr/local/bin 在镜像 ENV PATH 与登录 shell 默认 PATH 上，任何账号的
# 登录/非登录 shell 均可直接调用。每次启动重建，内容固定故幂等；写入同目录临时文件
# 再 mv 原子替换，路径上已有的旧入口（含软链）被整体替换。位于初始化之前：初始化
# 失败时客户端同样可用。
install_client_entry() {
    local entry="/usr/local/bin/gsql"
    local tmp="/usr/local/bin/.gsql.$$"
    cat > "${tmp}" <<'EOF' \
        || { rm -f "${tmp}"; fatal "gsql 命令入口写入失败"; }
#!/bin/sh
# openGauss 客户端入口：由 /opt/sdks/opengauss/SDK.sh 每次容器启动重建
export LD_LIBRARY_PATH=/opt/opengauss/lib:/opt/opengauss/lib/postgresql
exec /opt/opengauss/bin/gsql "$@"
EOF
    chmod 755 "${tmp}" \
        || { rm -f "${tmp}"; fatal "gsql 命令入口权限设置失败"; }
    mv -f "${tmp}" "${entry}" \
        || { rm -f "${tmp}"; fatal "gsql 命令入口安装失败"; }
}

init_and_start_opengauss() {
    OG_DATA="/var/lib/opengauss/data"
    # GAUSSLOG 日志目录：缺失时 gaussdb 启动刷 "[EXECUTOR] Failed to obtain
    # environment value $GAUSSLOG" 警告（supervisord 已传同名 env 指向此处）。
    # 可写层目录，每次启动幂等补建（与数据目录是否初始化无关）。
    OG_LOG="/var/log/opengauss"
    mkdir -p "${OG_LOG}"
    chown omm:omm "${OG_LOG}" \
        || fatal "openGauss 日志目录属主设置失败"
    # 中断标记放数据目录之外的卷根（挂卷时为 ./opengauss:/var/lib/opengauss）：
    # gs_initdb 拒绝非空数据目录，标记不能落在 OG_DATA 内。
    OG_MARKER="/var/lib/opengauss/.initializing"
    if [ -f "${OG_MARKER}" ]; then
        echo "==> [openGauss] 检测到上次后台初始化未完成（残留标记），清理残缺数据重新初始化"
        OG_NEED_INIT=1
    elif [ ! -f "${OG_DATA}/PG_VERSION" ]; then
        OG_NEED_INIT=1
    else
        OG_NEED_INIT=0
    fi
    if [ "${OG_NEED_INIT}" = "1" ]; then
        echo "==> [openGauss] 数据目录为空，后台初始化单节点集群 (gs_initdb)"
        # 挂卷时卷根下没有 data/ 子目录，先补建再清理归零
        mkdir -p "${OG_DATA}"
        find "${OG_DATA}" -mindepth 1 -delete 2>/dev/null || true
        # 标记在 wipe 之后写入（避免被 find 清掉），成功后移除
        touch "${OG_MARKER}" || fatal "openGauss 初始化标记创建失败"
        chown omm:omm "${OG_DATA}" \
            || fatal "openGauss 数据目录属主设置失败"
        # 密码经 --pwfile 传递（mktemp 路径无特殊字符，su -c 单引号串安全）；
        # 须 omm 可读（gs_initdb 以 omm 运行），失败/成功路径均用后即删。
        OG_PWFILE=$(mktemp /tmp/.ogpw.XXXXXX)
        printf '%s' "${DB_PASSWORD}" > "${OG_PWFILE}" \
            || { rm -f "${OG_PWFILE}"; fatal "openGauss 密码文件写入失败"; }
        chown omm:omm "${OG_PWFILE}" && chmod 600 "${OG_PWFILE}" \
            || { rm -f "${OG_PWFILE}"; fatal "openGauss 密码文件权限设置失败"; }
        if ! su -s /bin/bash omm -c "export GAUSSHOME=/opt/opengauss LD_LIBRARY_PATH=/opt/opengauss/lib:/opt/opengauss/lib/postgresql LD_PRELOAD=liblapacke.so.3; /opt/opengauss/bin/gs_initdb --pgdata='${OG_DATA}' --nodename=sgnode --encoding=UTF-8 --dbcompatibility=A --pwfile='${OG_PWFILE}'"; then
            rm -f "${OG_PWFILE}"
            fatal "openGauss 集群初始化失败（密码须 >=8 位、含大小写/数字/特殊字符至少三类，且仅限数字、字母与官方文档列出的特殊字符，不含空格与引号；详见任务日志），可重新执行本脚本重试（残留 .initializing 标记会触发清理重建）"
        fi
        rm -f "${OG_PWFILE}"
        # 各库统一 0.0.0.0 监听 + pg_hba 全接口放行（TCP 仍内核强制密码认证，对外暴露由
        # compose 端口映射控制），以及实例内存上限与共享缓冲区取值。配置在数据目录内随
        # 数据保留，仅新建数据目录时执行一次；直改文件离线生效，不依赖 gs_guc 运行环境。
        cat >> "${OG_DATA}/postgresql.conf" <<'EOF'
listen_addresses = '*'
max_process_memory = 4GB
shared_buffers = 512MB
clog_buffers = 32MB
csnlog_buffers = 32MB
cstore_buffers = 256MB
EOF
        echo "host all all 0.0.0.0/0 sha256" >> "${OG_DATA}/pg_hba.conf"
        rm -f "${OG_MARKER}"
    fi
    # 数据目录属主对齐：数据文件归数据库自己的系统账号。卷根（compose 挂卷时的挂载点，
    # Docker 代建的宿主目录归 root）或数据目录的属主与之不符即递归 chown；相符则不遍历
    # （大卷无条件遍历会拖垮启动时序）。
    if ! owner_matches omm "$(dirname "${OG_DATA}")" "${OG_DATA}"; then
        echo "==> [openGauss] 数据目录属主对齐为 omm"
        chown -R omm:omm "$(dirname "${OG_DATA}")" \
            || fatal "openGauss 数据目录属主对齐失败"
    fi
    supervisorctl_start opengauss || fatal "openGauss 拉起失败"
    log 'openGauss 7.0 就绪：TCP 0.0.0.0:15433（omm + DB_PASSWORD）/ 容器内连接：gsql -h 127.0.0.1 -p 15433 -U omm -W "$DB_PASSWORD" -d postgres'
}

deploy_opengauss
align_sdk_owner
wire_system_paths
verify_opengauss
install_client_entry
init_and_start_opengauss
