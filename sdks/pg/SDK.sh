#!/usr/bin/env bash
# ==========================================
# PostgreSQL 17 本地数据库挂载式部署脚本（随仓库自带，官方模板）
# ==========================================
# 契约（详见 sdks/README.md）：二进制不在镜像内，首启经系统 apt 源（镜像自带
# Debian trixie 配置）下载 postgresql-17 / postgresql-client-17 及缺失依赖的
# .deb，解包到 sdk/（usr/ 根布局，不执行包 maintainer 脚本、不改动系统已装软件）；
# 安装包与 apt 索引落在 tmp/，部署完成后整体删除。sdk/ 在挂载卷上跨容器重建
# 持久，已部署时只做系统路径软链、ldconfig 刷新与配置对齐，秒过。
# 系统路径：/usr/lib/postgresql/17 与 /usr/share/postgresql/17 每次启动软链到
# sdk/ 对应目录（二进制编译路径与 base/supervisord.conf、healthcheck.sh 的固定
# 路径不变）；缺失依赖库解包在 sdk/usr/lib/x86_64-linux-gnu，经
# /etc/ld.so.conf.d/zz-sdk-pg.conf 注册进 ldconfig；/usr/local/bin 下的客户端
# 命令入口由本脚本每次启动重建（包装脚本设默认 PGPORT=15432 后转执行 sdk 内
# 对应二进制）。
# 数据目录 /var/lib/postgresql/17/main 与配置（postgresql.conf / pg_hba.conf，
# 随数据目录保存）在挂载目录之外，默认落容器可写层——容器重建即全新、docker
# restart 保留；需要跨重建保留时在 compose 为 /var/lib/postgresql 挂卷，脚本对
# "无数据目录 / 挂空卷 / 挂已有数据卷"三场景统一且幂等。
# 初始化在本脚本进行：openchamber 等主服务先行启动，初始化完成后经 supervisorctl
# 运行期拉起（supervisord.conf 恒 autostart=false）。检测判据 PG_VERSION（initdb
# 产物），docker restart 重跑本脚本时判据文件已在即跳过，绝不重复初始化。
# 初始化中断恢复：后台 init 期间容器被停止会留下残缺数据目录，而 PG_VERSION
# 由 initdb 早期写入、不能代表初始化完成——以 .initializing 标记识别（放数据
# 目录之外的卷根：initdb 拒绝非空数据目录），见标记即强制清理重初始化。
# 密码：postgres 超级用户密码由统一变量 DB_PASSWORD 在首启初始化时经
# initdb --pwfile 写入（PG17 默认 scram-sha-256 存储，与官方 postgres 镜像
# POSTGRES_PASSWORD 同机制）；仅首启生效，已有数据不追溯。
# 认证：local socket 一律 trust（容器内 CLI 免密）；
# TCP 一律 scram-sha-256（连接须带密码；监听 0.0.0.0 + pg_hba 全接口放行行，
# 对外暴露由 compose 端口映射控制）。
# 端口：PG_PORT（端口约定见 sdks/README.md）。每次启动把监听地址、端口与本地
# socket 目录写入数据目录 postgresql.conf 的托管块（先删旧块再追加，幂等）：首启
# 新建的数据目录与卷带入的已有数据目录同等生效。socket 文件名带端口号，客户端
# 入口默认 PGPORT=15432，容器内 psql -U postgres 走 socket 免密，其余 libpq
# 客户端走 socket 须显式带 -p 15432。
# 版本升级（如 17→18）需同步修改本脚本（包名、路径与 PG_STAMP_VALUE）、
# base/supervisord.conf 与同目录 healthcheck.sh 中硬编码的 17 版本路径，并删掉
# sdks/pg/sdk/ 重新部署。
# 运行中随时可手动拉起：supervisorctl start postgresql
# ==========================================
set -euo pipefail

SDK_NAME="pg"
SDK_DIR="${SDK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SDK_OWNER="${SDK_OWNER:-}"
PG_PORT=15432
SDK_ROOT="${SDK_DIR}/sdk"
SDK_TMP="${SDK_DIR}/tmp"
PG_STAMP="${SDK_ROOT}/.installed"
PG_STAMP_VALUE="17"
PG_BIN="/usr/lib/postgresql/17/bin"

log()   { echo "==> [${SDK_NAME}] $*"; }
fatal() { echo "==> [${SDK_NAME}] FATAL: $*" >&2; exit 1; }

# 入口模块库（镜像内）：supervisorctl_start 等待 supervisord 控制通道就绪后拉起程序段，
# 以程序段进入 RUNNING 为成功判据
[ -f /usr/local/share/entrypoint.d/lib.sh ] \
    || fatal "未找到 /usr/local/share/entrypoint.d/lib.sh（镜像入口模块库）"
source /usr/local/share/entrypoint.d/lib.sh

[ -n "${DB_PASSWORD:-}" ] || fatal "DB_PASSWORD 未设置（统一数据库密码，PostgreSQL 用户 postgres）"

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

deploy_postgresql() {
    if [ -f "${PG_STAMP}" ] && [ "$(cat "${PG_STAMP}")" = "${PG_STAMP_VALUE}" ] \
        && [ -x "${SDK_ROOT}/usr/lib/postgresql/17/bin/postgres" ]; then
        log "PostgreSQL 17 已部署（${SDK_ROOT}），跳过下载"
        return 0
    fi
    log "部署 PostgreSQL 17 → ${SDK_ROOT}（Debian trixie 包解包）"
    rm -rf "${SDK_ROOT}" "${SDK_TMP}"
    mkdir -p "${SDK_ROOT}" "${SDK_TMP}"
    fetch_debs postgresql-17 postgresql-client-17
    [ -x "${SDK_ROOT}/usr/lib/postgresql/17/bin/postgres" ] \
        || fatal "PostgreSQL 17 解包后未找到 postgres 二进制"
    echo "${PG_STAMP_VALUE}" > "${PG_STAMP}"
    rm -rf "${SDK_TMP}"
    log "PostgreSQL 17 部署完成（安装包已清理）"
}

# 客户端命令入口：/usr/local/bin/<工具> 包装脚本设默认 PGPORT 后转执行 sdk 内
# 二进制（/usr/local/bin 在镜像 PATH 与登录 shell 默认 PATH 上，登录 shell 与
# docker exec 等非登录 shell 均可直接调用）；每次启动重建，写入同目录临时文件
# 再 mv 原子替换。
install_client_entries() {
    local tool entry tmp
    for tool in psql pg_dump pg_dumpall pg_restore pg_isready pg_basebackup \
                createdb dropdb createuser dropuser clusterdb reindexdb vacuumdb \
                vacuumlo pgbench pg_amcheck pg_combinebackup pg_config \
                pg_receivewal pg_recvlogical pg_verifybackup; do
        [ -x "${PG_BIN}/${tool}" ] \
            || fatal "PostgreSQL 客户端二进制缺失：${PG_BIN}/${tool}（删掉 ${SDK_ROOT} 后重启容器重新部署）"
        entry="/usr/local/bin/${tool}"
        tmp="/usr/local/bin/.${tool}.$$"
        cat > "${tmp}" <<EOF \
            || { rm -f "${tmp}"; fatal "PostgreSQL 客户端入口写入失败：${entry}"; }
#!/bin/sh
# PostgreSQL 客户端入口：由 /opt/sdks/pg/SDK.sh 每次容器启动重建
export PGPORT="\${PGPORT:-${PG_PORT}}"
exec ${PG_BIN}/${tool} "\$@"
EOF
        chmod 755 "${tmp}" \
            || { rm -f "${tmp}"; fatal "PostgreSQL 客户端入口权限设置失败：${entry}"; }
        mv -f "${tmp}" "${entry}" \
            || { rm -f "${tmp}"; fatal "PostgreSQL 客户端入口安装失败：${entry}"; }
    done
}

wire_system_paths() {
    ensure_symlink /usr/lib/postgresql/17 "${SDK_ROOT}/usr/lib/postgresql/17"
    ensure_symlink /usr/share/postgresql/17 "${SDK_ROOT}/usr/share/postgresql/17"
    setup_ldconfig
    install_client_entries
}

# 配置对齐（每次启动，幂等）：配置随数据目录保存，initdb 产物与卷带入的已有
# 数据目录同等处理：
#   - postgresql.conf 末尾写入托管块（先删旧块再追加）：监听全部接口、约定端口、
#     本地 socket 目录；
#   - pg_hba.conf：local socket 一律 trust（容器内 CLI 免密），追加 TCP 全接口
#     放行行（远程仍 scram-sha-256 密码认证；对外暴露由 compose 端口映射控制）。
manage_postgresql_conf() {
    local conf="${PG_DATA}/postgresql.conf" hba="${PG_DATA}/pg_hba.conf"
    # 卷带入的旧布局数据目录可能没有数据目录内配置（原 Debian 布局配置在
    # /etc/postgresql 下）：缺失时补建默认文件
    if [ ! -f "${conf}" ]; then
        : > "${conf}" || fatal "PostgreSQL postgresql.conf 创建失败"
    fi
    if [ ! -f "${hba}" ]; then
        printf 'local all all trust\nhost all all all scram-sha-256\n' > "${hba}" \
            || fatal "PostgreSQL pg_hba.conf 创建失败"
    fi
    sed -i '/^# >>> sdks-pg-managed >>>$/,/^# <<< sdks-pg-managed <<<$/d' "${conf}" \
        || fatal "PostgreSQL postgresql.conf 托管块清理失败"
    cat >> "${conf}" <<EOF || fatal "PostgreSQL postgresql.conf 写入失败"
# >>> sdks-pg-managed >>>
listen_addresses = '*'
port = ${PG_PORT}
unix_socket_directories = '/var/run/postgresql'
# <<< sdks-pg-managed <<<
EOF
    sed -i 's/\bpeer\b/trust/g' "${hba}" || fatal "PostgreSQL pg_hba.conf 改写失败"
    grep -q '^host all all all scram-sha-256$' "${hba}" \
        || echo 'host all all all scram-sha-256' >> "${hba}"
    chown postgres:postgres "${conf}" "${hba}" \
        || fatal "PostgreSQL 配置文件属主对齐失败"
    chmod 600 "${conf}" "${hba}" \
        || fatal "PostgreSQL 配置文件权限设置失败"
}

init_and_start_postgresql() {
    PG_DATA="/var/lib/postgresql/17/main"
    # 中断标记放数据目录之外的卷根（挂卷时为 ./postgres:/var/lib/postgresql）：
    # initdb 拒绝非空数据目录，标记不能落在 PG_DATA 内。
    PG_MARKER="/var/lib/postgresql/.initializing"
    mkdir -p "$(dirname "${PG_MARKER}")"
    if [ -f "${PG_MARKER}" ]; then
        echo "==> [PostgreSQL] 检测到上次后台初始化未完成（残留标记），清理残缺数据重新初始化"
        PG_NEED_INIT=1
    elif [ ! -f "${PG_DATA}/PG_VERSION" ]; then
        PG_NEED_INIT=1
    else
        PG_NEED_INIT=0
    fi
    if [ "${PG_NEED_INIT}" = "1" ]; then
        echo "==> [PostgreSQL] 数据目录为空，后台初始化集群 (initdb --pwfile)"
        # 兼容挂载点残留（如 lost+found），initdb 要求空目录
        mkdir -p "${PG_DATA}"
        find "${PG_DATA}" -mindepth 1 -delete 2>/dev/null || true
        # 标记在 wipe 之后写入（避免被 find 清掉），成功后移除
        touch "${PG_MARKER}" || fatal "PostgreSQL 初始化标记创建失败"
        chown postgres:postgres "$(dirname "${PG_DATA}")" "${PG_DATA}" \
            || fatal "PostgreSQL 数据目录属主设置失败"
        chmod 700 "${PG_DATA}" || fatal "PostgreSQL 数据目录权限设置失败"
        # 以 postgres 身份直跑 initdb：--pwfile 把 DB_PASSWORD 设为 postgres 超级
        # 用户密码（密码文件须 postgres 可读，用后即删；密码含单引号等字符时无需
        # 转义，文件原样读取）；--auth-local=trust --auth-host=scram-sha-256 与
        # 下方 pg_hba 对齐规则一致。
        PG_PWFILE=$(mktemp /tmp/.pgpw.XXXXXX)
        printf '%s' "${DB_PASSWORD}" > "${PG_PWFILE}" \
            || { rm -f "${PG_PWFILE}"; fatal "PostgreSQL 密码文件写入失败"; }
        chown postgres:postgres "${PG_PWFILE}" && chmod 600 "${PG_PWFILE}" \
            || { rm -f "${PG_PWFILE}"; fatal "PostgreSQL 密码文件权限设置失败"; }
        if ! runuser -u postgres -- "${PG_BIN}/initdb" \
                -D "${PG_DATA}" -U postgres --pwfile="${PG_PWFILE}" \
                -E UTF8 --locale=zh_CN.UTF-8 --auth-local=trust --auth-host=scram-sha-256; then
            rm -f "${PG_PWFILE}"
            fatal "PostgreSQL 集群初始化失败（详见任务日志），可重新执行本脚本重试（残留 .initializing 标记会触发清理重建）"
        fi
        rm -f "${PG_PWFILE}"
        rm -f "${PG_MARKER}"
    fi
    manage_postgresql_conf
    # 数据目录属主对齐：数据文件归数据库自己的系统账号。卷根（compose 挂卷时的挂载点，
    # Docker 代建的宿主目录归 root）或数据目录的属主与之不符即递归 chown；相符则不遍历
    # （大卷无条件遍历会拖垮启动时序）。
    if ! owner_matches postgres "$(dirname "${PG_DATA}")" "${PG_DATA}"; then
        echo "==> [PostgreSQL] 数据目录属主对齐为 postgres"
        chown -R postgres:postgres "$(dirname "${PG_DATA}")" \
            || fatal "PostgreSQL 数据目录属主对齐失败"
    fi
    mkdir -p /var/run/postgresql && chown postgres:postgres /var/run/postgresql \
        || fatal "PostgreSQL 运行目录创建失败"
    supervisorctl_start postgresql || fatal "PostgreSQL 拉起失败"
    log "PostgreSQL 17 就绪：TCP 0.0.0.0:${PG_PORT}（postgres + DB_PASSWORD）/ 容器内 socket 免密（psql -U postgres）"
}

deploy_postgresql
align_sdk_owner
wire_system_paths
init_and_start_postgresql
