#!/usr/bin/env bash
# ==========================================
# MySQL 8.4 本地数据库挂载式部署脚本（随仓库自带，官方模板）
# ==========================================
# 契约（详见 sdks/README.md）：二进制不在镜像内，首启经系统 apt 源（镜像自带
# Debian trixie 配置）下载缺失的系统依赖，并从 Oracle MySQL 官方 apt 源的
# 教育网联合镜像站（mirrors.cernet.edu.cn，统一入口自动跳转就近成员镜像；
# trixie mysql-8.4-lts 组件，MYSQL_MIRROR / MYSQL_KEY_URL 可覆盖）下载
# mysql-community-server-core / mysql-community-client-core /
# mysql-community-client / mysql-community-client-plugins / mysql-common，统一
# 解包到 sdk/（usr/ 根布局，只解包不执行包 maintainer 脚本、不改动系统已装
# 软件）；安装包与 apt 索引落在 tmp/，部署完成后整体删除。sdk/ 在挂载卷上跨
# 容器重建持久，已部署时只做系统路径软链、ldconfig 刷新与配置对齐，秒过。
# 系统路径：/usr/sbin/mysqld、/usr/lib/mysql、/usr/share/mysql-8.4（及
# /usr/share/mysql）、/usr/bin/mysql* 每次启动软链到 sdk/ 对应文件（mysqld 编译
# 路径与 base/supervisord.conf、healthcheck.sh 固定路径不变）；缺失依赖库解包在
# sdk/usr/lib/x86_64-linux-gnu，经 /etc/ld.so.conf.d/zz-sdk-mysql.conf 注册进
# ldconfig。系统级配置 /etc/mysql/my.cnf 由本脚本在容器首次启动时生成（错误日志
# 不落文件：mysqld 写 stderr，由 supervisord 收进 /var/log/supervisor/mysql.log）。
# 数据目录 /var/lib/mysql 在挂载目录之外，默认落容器可写层——容器重建即全新、
# docker restart 保留；需要跨重建保留时在 compose 为该路径挂卷，脚本对"空目录 /
# 挂空卷 / 挂已有数据卷"三场景统一且幂等。检测判据为系统库目录 mysql/。
# root 密码由统一变量 DB_PASSWORD 按以下流程写入：
# --initialize-insecure 建空密码 root -> 拉起 skip-networking 临时实例
# （独享 socket）-> ALTER USER root@localhost 设密 + 建 root@'%'（远程 TCP 用，
#   同密码全权限；root@localhost 仅回环，双账号并存与官方镜像一致）
# -> 干净关停 -> 交 supervisord 正式拉起。
# 仅首启生效，已有数据不追溯；首启含下载部署与初始化，后台并行进行，不阻塞主服务。
# 默认认证插件 caching_sha2_password，PyMySQL 需 cryptography，镜像已内置。
# 监听：0.0.0.0:13306，X 插件 23360（supervisord 命令行 --bind-address、--port、
# --mysqlx-port 覆盖包默认的回环地址、3306 与 X 插件 33060；端口约定见
# sdks/README.md），对外暴露由 compose 端口映射控制。
# 容器内 mysql 客户端默认走 socket，连接命令不带端口。
# 初始化中断恢复：.initializing 标记（mysqld --initialize 忽略 datadir 中的 dotfile）
# 全程在场，完整成功后移除；期间容器被停止 → 残留标记触发清理重初始化（幂等）。
# 运行中随时可手动拉起：supervisorctl start mysql
# ==========================================
set -euo pipefail

SDK_NAME="mysql"
SDK_DIR="${SDK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SDK_OWNER="${SDK_OWNER:-}"
SDK_ROOT="${SDK_DIR}/sdk"
SDK_TMP="${SDK_DIR}/tmp"
MYSQL_STAMP="${SDK_ROOT}/.installed"
MYSQL_STAMP_VALUE="8.4"
MYSQL_REPO="${MYSQL_MIRROR:-https://mirrors.cernet.edu.cn/mysql/apt/debian}"
MYSQL_KEY_URL="${MYSQL_KEY_URL:-https://mirrors.cernet.edu.cn/mysql/RPM-GPG-KEY-mysql-2025}"
MYSQL_APT_PACKAGES=(
    mysql-community-server-core
    mysql-community-client-core
    mysql-community-client
    mysql-community-client-plugins
    mysql-common
)
MYSQL_APT_SOURCES=()

log()   { echo "==> [${SDK_NAME}] $*"; }
fatal() { echo "==> [${SDK_NAME}] FATAL: $*" >&2; exit 1; }

# 入口模块库（镜像内）：supervisorctl_start 等待 supervisord 控制通道就绪后拉起程序段，
# 以程序段进入 RUNNING 为成功判据
[ -f /usr/local/share/entrypoint.d/lib.sh ] \
    || fatal "未找到 /usr/local/share/entrypoint.d/lib.sh（镜像入口模块库）"
source /usr/local/share/entrypoint.d/lib.sh

[ -n "${DB_PASSWORD:-}" ] || fatal "DB_PASSWORD 未设置（统一数据库密码，MySQL 用户 root）"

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
# dpkg 状态为准，只取缺失项）。MYSQL_APT_SOURCES 中的额外 apt 源行（Oracle
# MySQL 官方源的国内镜像与公钥，由 deploy_mysql 填入）写入临时 sourceparts
# 目录（系统 /etc/apt/sources.list.d 的副本 + 一个额外 .list），不改动系统
# apt 配置。
fetch_debs() {
    local aptroot="${SDK_TMP}/apt" deb n=0 f
    local -a opts=()
    rm -rf "${aptroot}"
    mkdir -p "${aptroot}/lists/partial" "${aptroot}/debs/partial" \
        "${aptroot}/sources.list.d"
    for f in /etc/apt/sources.list.d/*; do
        [ -f "${f}" ] || continue
        cp -L "${f}" "${aptroot}/sources.list.d/${f##*/}" \
            || fatal "apt 源配置复制失败：${f}"
    done
    if [ "${#MYSQL_APT_SOURCES[@]}" -gt 0 ]; then
        printf '%s\n' "${MYSQL_APT_SOURCES[@]}" \
            > "${aptroot}/sources.list.d/zz-sdk-mysql.list" \
            || fatal "MySQL 额外 apt 源写入失败"
    fi
    opts=(
        -o "Dir::Etc::sourceparts=${aptroot}/sources.list.d"
        -o "Dir::State::lists=${aptroot}/lists"
        -o "Dir::Cache::archives=${aptroot}/debs"
        -o "Dir::Cache::pkgcache=${aptroot}/pkgcache.bin"
        -o "Dir::Cache::srcpkgcache=${aptroot}/srcpkgcache.bin"
        -o "APT::Sandbox::User=root"
        -o "APT::Get::List-Cleanup=0"
        -o "Acquire::Languages=none"
    )
    apt-get "${opts[@]}" update \
        || fatal "apt 索引刷新失败（检查容器网络/代理、/etc/apt 源配置与 MySQL 镜像 ${MYSQL_REPO} 可用性）"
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

deploy_mysql() {
    if [ -f "${MYSQL_STAMP}" ] && [ "$(cat "${MYSQL_STAMP}")" = "${MYSQL_STAMP_VALUE}" ] \
        && [ -x "${SDK_ROOT}/usr/sbin/mysqld" ]; then
        log "MySQL 8.4 已部署（${SDK_ROOT}），跳过下载"
        return 0
    fi
    log "部署 MySQL 8.4 → ${SDK_ROOT}（Oracle MySQL 国内镜像源 + 系统 Debian 源依赖 .deb 解包）"
    rm -rf "${SDK_ROOT}" "${SDK_TMP}"
    mkdir -p "${SDK_ROOT}" "${SDK_TMP}"
    # MySQL 仓库公钥（ASCII armor 转二进制 keyring，供临时 apt 源 signed-by 使用）
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 30 "${MYSQL_KEY_URL}" \
        | gpg --batch --quiet --yes --dearmor -o "${SDK_TMP}/mysql.gpg" \
        || fatal "MySQL 仓库公钥下载失败（${MYSQL_KEY_URL}）"
    MYSQL_APT_SOURCES=("deb [signed-by=${SDK_TMP}/mysql.gpg] ${MYSQL_REPO} trixie mysql-8.4-lts")
    fetch_debs "${MYSQL_APT_PACKAGES[@]}"
    [ -x "${SDK_ROOT}/usr/sbin/mysqld" ] || fatal "MySQL 解包后未找到 usr/sbin/mysqld"
    [ -x "${SDK_ROOT}/usr/bin/mysql" ] || fatal "MySQL 解包后未找到 usr/bin/mysql"
    [ -x "${SDK_ROOT}/usr/bin/mysqladmin" ] || fatal "MySQL 解包后未找到 usr/bin/mysqladmin"
    echo "${MYSQL_STAMP_VALUE}" > "${MYSQL_STAMP}"
    rm -rf "${SDK_TMP}"
    log "MySQL 8.4 部署完成（安装包已清理）"
}

# 客户端命令软链：sdk/usr/bin 下的 mysql / mysqladmin / mysqldump 等链接到
# /usr/bin（已有同名真实文件的不覆盖）
link_client_binaries() {
    local f b
    for f in "${SDK_ROOT}/usr/bin"/*; do
        [ -e "${f}" ] || continue
        b="${f##*/}"
        if [ -e "/usr/bin/${b}" ] && [ ! -L "/usr/bin/${b}" ]; then
            continue
        fi
        ln -sfn "${f}" "/usr/bin/${b}" || fatal "MySQL 客户端命令软链失败：/usr/bin/${b}"
    done
}

wire_system_paths() {
    ensure_symlink /usr/sbin/mysqld "${SDK_ROOT}/usr/sbin/mysqld"
    # mysqld 编译期路径：plugin / basedir-share 目录（/usr/share/mysql 为兼容兜底）
    ensure_symlink /usr/lib/mysql "${SDK_ROOT}/usr/lib/mysql"
    ensure_symlink /usr/share/mysql-8.4 "${SDK_ROOT}/usr/share/mysql-8.4"
    ensure_symlink /usr/share/mysql "${SDK_ROOT}/usr/share/mysql-8.4"
    link_client_binaries
    setup_ldconfig
}

# 系统级配置：首次启动生成，容器内可自行修改（docker restart 保留，容器重建后
# 重新生成）。不写 log-error，错误日志落 stderr 由 supervisord 收进程序日志。
ensure_mysql_conf() {
    local conf="/etc/mysql/my.cnf"
    if [ -f "${conf}" ]; then
        return 0
    fi
    mkdir -p /etc/mysql || fatal "MySQL 配置目录创建失败"
    rm -f "${conf}"
    cat > "${conf}" <<'EOF' || fatal "MySQL 配置文件写入失败：${conf}"
# MySQL 系统级配置：由 /opt/sdks/mysql/SDK.sh 首次启动生成
[mysqld]
pid-file = /var/run/mysqld/mysqld.pid
socket   = /var/run/mysqld/mysqld.sock
datadir  = /var/lib/mysql

[client]
socket   = /var/run/mysqld/mysqld.sock
EOF
}

init_and_start_mysql() {
    MYSQL_DATA="/var/lib/mysql"
    MYSQL_MARKER="${MYSQL_DATA}/.initializing"
    # socket/pid 目录 /var/run/mysqld：临时实例与正式实例都落在这里，须先于临时实例
    # 就位。/run 为 tmpfs 的运行时里容器启动后不在，故每次启动补建。
    mkdir -p /var/run/mysqld && chown mysql:mysql /var/run/mysqld \
        || fatal "MySQL 运行目录创建失败"
    if [ -f "${MYSQL_MARKER}" ]; then
        echo "==> [MySQL] 检测到上次后台初始化未完成（残留标记），清理残缺数据重新初始化"
        MYSQL_NEED_INIT=1
    elif [ ! -d "${MYSQL_DATA}/mysql" ]; then
        MYSQL_NEED_INIT=1
    else
        MYSQL_NEED_INIT=0
    fi
    if [ "${MYSQL_NEED_INIT}" = "1" ]; then
        echo "==> [MySQL] 数据目录为空，后台初始化 (mysqld --initialize-insecure + 临时实例设 root 密码)"
        mkdir -p "${MYSQL_DATA}"
        find "${MYSQL_DATA}" -mindepth 1 -delete 2>/dev/null || true
        # 标记在 wipe 之后写入（避免被 find 清掉），完整成功后移除
        touch "${MYSQL_MARKER}" || fatal "MySQL 初始化标记创建失败"
        chown mysql:mysql "${MYSQL_DATA}"
        if ! mysqld --initialize-insecure --user=mysql; then
            fatal "MySQL 初始化失败（详见任务日志），可重新执行本脚本重试（残留 .initializing 标记会触发清理重建）"
        fi
        # --- 临时实例（skip-networking + 独享 socket）设 root 密码 ---
        # root@'%' 同步创建（监听 0.0.0.0 后供端口映射/跨容器 TCP 使用，同 DB_PASSWORD）
        MYSQL_INIT_SOCK="/tmp/mysql-init.sock"
        mysqld --user=mysql --skip-networking --socket="${MYSQL_INIT_SOCK}" >/tmp/mysql-init.log 2>&1 &
        MYSQL_INIT_PID=$!
        MYSQL_READY=0
        for _ in $(seq 1 60); do
            mysqladmin --socket="${MYSQL_INIT_SOCK}" -u root ping >/dev/null 2>&1 && MYSQL_READY=1 && break
            sleep 1
        done
        # heredoc 定界符无引号（需展开变量），展开值不二次求值（$/反引号安全），
        # 唯一注入面是 SQL 字符串字面量：反斜杠是 MySQL 字面量的转义符（不构成转义
        # 序列时被吞掉），先加倍；单引号按 SQL 标准写成 ''。密码含二者亦原样入库。
        MYSQL_PW_ESC="${DB_PASSWORD//\\/\\\\}"
        MYSQL_PW_ESC="${MYSQL_PW_ESC//\'/\'\'}"
        if [ "${MYSQL_READY}" != "1" ] \
            || ! mysql --socket="${MYSQL_INIT_SOCK}" -u root <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED BY '${MYSQL_PW_ESC}';
CREATE USER 'root'@'%' IDENTIFIED BY '${MYSQL_PW_ESC}';
GRANT ALL PRIVILEGES ON *.* TO 'root'@'%' WITH GRANT OPTION;
SQL
        then
            kill "${MYSQL_INIT_PID}" 2>/dev/null || true
            echo "==> [${SDK_NAME}] 临时实例日志尾部：" >&2
            tail -n 15 /tmp/mysql-init.log >&2 || true
            fatal "MySQL root 密码设置失败（详见上方临时实例日志），可重新执行本脚本重试"
        fi
        if ! mysqladmin --socket="${MYSQL_INIT_SOCK}" -u root -p"${DB_PASSWORD}" shutdown; then
            kill "${MYSQL_INIT_PID}" 2>/dev/null || true
            fatal "MySQL 临时实例关停失败"
        fi
        rm -f "${MYSQL_MARKER}"
    fi
    # 数据目录属主对齐：数据文件归数据库自己的系统账号（挂卷时的挂载点即数据目录，
    # Docker 代建的宿主目录归 root）；属主相符则不遍历（大卷无条件遍历会拖垮启动时序）。
    if ! owner_matches mysql "${MYSQL_DATA}"; then
        echo "==> [MySQL] 数据目录属主对齐为 mysql"
        chown -R mysql:mysql "${MYSQL_DATA}" \
            || fatal "MySQL 数据目录属主对齐失败"
    fi
    supervisorctl_start mysql || fatal "MySQL 拉起失败"
    log 'MySQL 8.4 就绪：TCP 0.0.0.0:13306、X 插件 23360（root + DB_PASSWORD）/ 容器内连接 mysql -u root -p"$DB_PASSWORD"'
}

deploy_mysql
align_sdk_owner
wire_system_paths
ensure_mysql_conf
init_and_start_mysql
