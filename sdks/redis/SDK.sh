#!/usr/bin/env bash
# ==========================================
# Redis 8 本地缓存/数据库挂载式部署脚本（随仓库自带，官方模板）
# ==========================================
# 契约（详见 sdks/README.md）：二进制不在镜像内，首启经系统 apt 源（镜像自带
# Debian trixie 配置）下载 redis-server / redis-tools（v8）及缺失依赖的 .deb，
# 解包到 sdk/（usr/ 根布局，不执行包 maintainer 脚本、不改动系统已装软件）；
# 安装包与 apt 索引落在 tmp/，部署完成后整体删除。sdk/ 在挂载卷上跨容器重建
# 持久，已部署时只做系统路径软链、ldconfig
# 刷新与配置对齐，秒过。系统路径：sdk/usr/bin 下的 redis-server / redis-cli 等
# 每次启动软链到 /usr/bin（包模板 /etc/redis/redis.conf 从 sdk/etc/redis 复制），
# 缺失依赖库解包在 sdk/usr/lib/x86_64-linux-gnu，经 /etc/ld.so.conf.d/
# zz-sdk-redis.conf 注册进 ldconfig。
# 本脚本每次启动写入密码并经 supervisorctl 拉起；运行形态（前台运行、监听
# 0.0.0.0:16379、日志经 supervisord 落程序日志）由 base/supervisord.conf 的
# [program:redis] 命令行覆盖包配置决定。
# 数据目录 /var/lib/redis 在挂载目录之外，默认落容器可写层——容器重建即全新、
# docker restart 保留（SIGTERM 关停时按默认 save 点落 RDB 快照，同一容器内数据
# 仍在）；需要跨重建保留时在 compose 为该路径挂卷，挂载目录与其中的数据文件由本
# 脚本每次启动对齐为 redis 账号。
# 认证：密码即统一变量 DB_PASSWORD。requirepass 对应 Redis 官方默认 ACL 用户
# default（只带密码的客户端均以它连接）；另建同名 ACL 用户 redis（同密码、
# 全权限），需要用户名的客户端用 redis://redis:<DB_PASSWORD>@host:16379/0。
# 进程系统账号亦为 redis（镜像预建，Dockerfile.base）。
# 系统级配置 /etc/redis/redis.conf 首次启动从 sdk/ 内包模板复制（容器内可自行
# 修改，docker restart 保留，容器重建后重新生成），密码行每次启动按当前
# DB_PASSWORD 重写（非仅首启），密码始终与该变量一致。
# 密码写入用 Redis 7+ 配置文件引号串（仅 " 与 \ 需转义），空格、单引号、#、中文等
# 原样生效；经 printf 追加而非 sed 替换串（& 与 \ 会被 sed 解释）。
# 端口：REDIS_PORT（端口约定见 sdks/README.md）。容器以宿主网络运行时端口就是宿主机
# 端口，拉起前预检占用。容器内连接 redis-cli -p 16379。
# 运行中随时可手动拉起：supervisorctl start redis
# ==========================================
set -euo pipefail

SDK_NAME="redis"
SDK_DIR="${SDK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SDK_OWNER="${SDK_OWNER:-}"
REDIS_PORT=16379
REDIS_CONF="/etc/redis/redis.conf"
SDK_ROOT="${SDK_DIR}/sdk"
SDK_TMP="${SDK_DIR}/tmp"
REDIS_STAMP="${SDK_ROOT}/.installed"
REDIS_STAMP_VALUE="8"

log()   { echo "==> [${SDK_NAME}] $*"; }
fatal() { echo "==> [${SDK_NAME}] FATAL: $*" >&2; exit 1; }

# 入口模块库（镜像内）：supervisorctl_start 等待 supervisord 控制通道就绪后拉起程序段，
# 以程序段进入 RUNNING 为成功判据
[ -f /usr/local/share/entrypoint.d/lib.sh ] \
    || fatal "未找到 /usr/local/share/entrypoint.d/lib.sh（镜像入口模块库）"
source /usr/local/share/entrypoint.d/lib.sh

[ -x /usr/bin/ss ] || fatal "未找到 /usr/bin/ss（iproute2，端口占用预检用）"
[ -n "${DB_PASSWORD:-}" ] || fatal "DB_PASSWORD 未设置（统一数据库密码，Redis 用户 redis）"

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

deploy_redis() {
    if [ -f "${REDIS_STAMP}" ] && [ "$(cat "${REDIS_STAMP}")" = "${REDIS_STAMP_VALUE}" ] \
        && [ -x "${SDK_ROOT}/usr/bin/redis-server" ] && [ -x "${SDK_ROOT}/usr/bin/redis-cli" ]; then
        log "Redis 8 已部署（${SDK_ROOT}），跳过下载"
        return 0
    fi
    log "部署 Redis 8 → ${SDK_ROOT}（Debian trixie 包解包）"
    rm -rf "${SDK_ROOT}" "${SDK_TMP}"
    mkdir -p "${SDK_ROOT}" "${SDK_TMP}"
    fetch_debs redis-server redis-tools
    [ -x "${SDK_ROOT}/usr/bin/redis-server" ] || fatal "Redis 解包后未找到 usr/bin/redis-server"
    [ -x "${SDK_ROOT}/usr/bin/redis-cli" ] || fatal "Redis 解包后未找到 usr/bin/redis-cli"
    [ -f "${SDK_ROOT}/etc/redis/redis.conf" ] || fatal "Redis 解包后未找到包配置模板 etc/redis/redis.conf"
    echo "${REDIS_STAMP_VALUE}" > "${REDIS_STAMP}"
    rm -rf "${SDK_TMP}"
    log "Redis 8 部署完成（安装包已清理）"
}

# sdk/usr/bin 下的 redis-server / redis-cli / redis-benchmark 等链接到 /usr/bin
# （已有同名真实文件的不覆盖）
link_binaries() {
    local f b
    for f in "${SDK_ROOT}/usr/bin"/*; do
        [ -e "${f}" ] || continue
        b="${f##*/}"
        if [ -e "/usr/bin/${b}" ] && [ ! -L "/usr/bin/${b}" ]; then
            continue
        fi
        ln -sfn "${f}" "/usr/bin/${b}" || fatal "Redis 命令软链失败：/usr/bin/${b}"
    done
}

wire_system_paths() {
    link_binaries
    setup_ldconfig
}

verify_redis() {
    redis-server --version 2>/dev/null | grep -q 'v=8\.' \
        || fatal "Redis 版本校验失败（期望 8.x，当前：$(redis-server --version 2>&1 || true)）；删掉 ${SDK_ROOT} 后重启容器重新部署"
}

# 系统级配置：首次启动从 sdk 内包模板复制（容器内可自行修改，docker restart
# 保留，容器重建后重新生成）
ensure_redis_conf() {
    mkdir -p /etc/redis || fatal "Redis 配置目录创建失败"
    if [ ! -f "${REDIS_CONF}" ]; then
        cp "${SDK_ROOT}/etc/redis/redis.conf" "${REDIS_CONF}" \
            || fatal "Redis 配置模板复制失败：${REDIS_CONF}"
    fi
}

redis_quote() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '"%s"' "${s}"
}

deploy_redis
align_sdk_owner
wire_system_paths
verify_redis
ensure_redis_conf

# 端口占用预检：容器以宿主网络运行时，宿主机上已有的服务可能占着同一端口，
# redis-server 绑定失败即启动即退。先于一切改动把冲突的监听地址报出来；程序段
# 已在运行时端口归本进程，不预检。
if [ "$(supervisorctl_state redis)" != RUNNING ]; then
    REDIS_TAKEN="$(ss -Hltn "sport = :${REDIS_PORT}" | awk '{print $4}' | tr '\n' ' ')"
    [ -z "${REDIS_TAKEN}" ] \
        || fatal "端口 ${REDIS_PORT} 已被其他进程占用（监听地址 ${REDIS_TAKEN% }），Redis 无法监听：请释放该端口，或在 compose 设 ENABLE_REDIS=0 改用已有 Redis"
fi

# 幂等：先清掉上次写入的密码行，再按当前 DB_PASSWORD 追加
sed -i -e '/^[[:space:]]*requirepass /d' -e '/^[[:space:]]*user /d' "${REDIS_CONF}"
REDIS_PW_ESC="$(redis_quote "${DB_PASSWORD}")"
printf 'requirepass %s\n' "${REDIS_PW_ESC}" >> "${REDIS_CONF}"
printf 'user redis on >%s ~* &* +@all\n' "${REDIS_PW_ESC}" >> "${REDIS_CONF}"
# pidfile 目录（包配置 pidfile /run/redis/redis-server.pid）
mkdir -p /run/redis && chown redis:redis /run/redis \
    || fatal "Redis 运行目录创建失败"

# 数据目录属主对齐：数据文件归 Redis 自己的系统账号。卷根（compose 挂卷时的挂载点，
# Docker 代建的宿主目录归 root）属主与之不符即递归 chown；相符则不遍历。目录须对
# redis 可写，否则关停时按 save 点落 RDB 快照会因权限被拒。
REDIS_DATA=/var/lib/redis
if ! owner_matches redis "${REDIS_DATA}"; then
    echo "==> [redis] 数据目录属主对齐为 redis"
    chown -R redis:redis "${REDIS_DATA}" \
        || fatal "Redis 数据目录属主对齐失败"
fi

supervisorctl_start redis || fatal "Redis 拉起失败"

# 认证自检：密码经配置文件引号串往返后必须可认证。redis-cli 对 NOAUTH/WRONGPASS
# 应答的退出码为 0，判据只能是应答内容（PONG）。
[ "$(REDISCLI_AUTH="${DB_PASSWORD}" redis-cli -h 127.0.0.1 -p "${REDIS_PORT}" ping 2>/dev/null)" = PONG ] \
    || fatal "Redis 认证探活失败（DB_PASSWORD 写入配置后应答非 PONG，详见程序日志 /var/log/supervisor/redis.log）"
[ "$(REDISCLI_AUTH="${DB_PASSWORD}" redis-cli --user redis -h 127.0.0.1 -p "${REDIS_PORT}" ping 2>/dev/null)" = PONG ] \
    || fatal "Redis ACL 用户 redis 认证探活失败"
log "Redis 就绪：TCP 0.0.0.0:${REDIS_PORT}（用户 redis / default + DB_PASSWORD）/ 容器内 REDISCLI_AUTH=\"\$DB_PASSWORD\" redis-cli -p ${REDIS_PORT}"
