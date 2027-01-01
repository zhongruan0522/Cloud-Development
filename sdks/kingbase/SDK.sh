#!/usr/bin/env bash
# ==========================================
# KingbaseES V9R2 本地数据库挂载式部署脚本（随仓库自带，官方模板）
# ==========================================
# 契约（详见 sdks/README.md）：二进制不在镜像内，首启下载官方 DEB 精简包（V9R2
# C016B0006 Oracle 兼容版，阿里云 OSS 公开桶 + 官网 Referer，sha256 门禁）并用
# dpkg-deb -x 解包到 sdk/（opt/Kingbase/ES/Server 布局；不执行包 maintainer
# 脚本），安装包落在 tmp/、部署完成后删除。sdk/ 在挂载卷上跨容器重建持久，
# 已部署时只做系统路径软链与配置对齐，秒过。
# 系统路径：/opt/Kingbase 每次启动软链到 sdk/opt/Kingbase（supervisord、
# /usr/local/bin/ksql 入口的固定路径不变）。官方包 preinst 的 kingbase 账号
# 创建由镜像预建账号（Dockerfile.base）承担；postinst 的 initdb、systemd 服务
# 注册与弱密码 profile 不执行——数据初始化归本脚本，服务由 supervisord 托管。
# 数据目录 /var/lib/kingbase/data 在挂载目录之外，默认落容器可写层——容器重建
# 即全新、docker restart 保留；需要跨重建保留时在 compose 为 /var/lib/kingbase
# 挂卷。检测判据为数据目录 SYS_VERSION（initdb 产物，对应 PostgreSQL 的
# PG_VERSION），对"无数据目录 / 挂空卷 / 挂已有数据卷"三场景统一且幂等；初始化
# 中断恢复：.initializing 标记放数据目录之外的卷根（initdb 拒绝非空数据目录），
# 残留即强制清理重初始化。
# 人大金仓。端口 54321（官方默认；其余各库的端口约定见 sdks/README.md）。
# 初始用户 system 的密码即统一变量 DB_PASSWORD（经 initdb --pwfile 传入，
# 与 PG/openGauss 同机制）；initdb -m oracle 取 Oracle 兼容模式（金仓最主流
# 模式，license 四种 dbmode 全开，改 -m 可换 mysql/postgresql/sqlserver）。
# 仅首启初始化生效，已有数据不追溯。
# 介质自带 180 天浮动试用授权（首次加载起算，每个新容器满额），无需单独授权
# 文件；需正式授权时将 license.dat 挂载覆盖 /opt/Kingbase/ES/Server/bin/license.dat
# 即可。
# 版本升级（如 C016→C0xx）需同步修改本脚本的下载 URL、sha256 与
# KES_STAMP_VALUE，并删掉 sdks/kingbase/sdk/ 重新部署。
# 运行中随时可手动拉起：supervisorctl start kingbase
# ==========================================
set -euo pipefail

SDK_NAME="kingbase"
SDK_DIR="${SDK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SDK_OWNER="${SDK_OWNER:-}"
SDK_ROOT="${SDK_DIR}/sdk"
SDK_TMP="${SDK_DIR}/tmp"
KES_STAMP="${SDK_ROOT}/.installed"
KES_STAMP_VALUE="V009R002C016"
KES_DEB_URL="https://kingbase.oss-cn-beijing.aliyuncs.com/upload/KESV9-baseline/oracle/V009R002C016/deb%E7%B2%BE%E7%AE%80%E5%8C%85/KingbaseES-Server-V009R002-C016B0006.amd64.deb"
KES_DEB_SHA256="35c2c14ed538297ffc4c1de30eaa758d3d2045cd2e4f8abb8949579253d37147"
KES_BIN="/opt/Kingbase/ES/Server/bin"

log()   { echo "==> [${SDK_NAME}] $*"; }
fatal() { echo "==> [${SDK_NAME}] FATAL: $*" >&2; exit 1; }

# 入口模块库（镜像内）：supervisorctl_start 等待 supervisord 控制通道就绪后拉起程序段，
# 以程序段进入 RUNNING 为成功判据
[ -f /usr/local/share/entrypoint.d/lib.sh ] \
    || fatal "未找到 /usr/local/share/entrypoint.d/lib.sh（镜像入口模块库）"
source /usr/local/share/entrypoint.d/lib.sh

[ -n "${DB_PASSWORD:-}" ] || fatal "DB_PASSWORD 未设置（统一数据库密码，KingbaseES 用户 system）"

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

deploy_kingbase() {
    if [ -f "${KES_STAMP}" ] && [ "$(cat "${KES_STAMP}")" = "${KES_STAMP_VALUE}" ] \
        && [ -x "${SDK_ROOT}/opt/Kingbase/ES/Server/bin/kingbase" ]; then
        log "KingbaseES ${KES_STAMP_VALUE} 已部署（${SDK_ROOT}），跳过下载"
        return 0
    fi
    log "部署 KingbaseES ${KES_STAMP_VALUE} → ${SDK_ROOT}（官方 DEB 精简包，阿里云 OSS 下载）"
    rm -rf "${SDK_ROOT}" "${SDK_TMP}"
    mkdir -p "${SDK_ROOT}" "${SDK_TMP}"
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 30 \
        -e "https://www.kingbase.com.cn/" \
        -o "${SDK_TMP}/kingbase-server.deb" "${KES_DEB_URL}" \
        || fatal "KingbaseES 安装包下载失败（${KES_DEB_URL}）"
    echo "${KES_DEB_SHA256}  ${SDK_TMP}/kingbase-server.deb" | sha256sum -c - \
        || fatal "KingbaseES 安装包 sha256 校验失败"
    dpkg-deb -x "${SDK_TMP}/kingbase-server.deb" "${SDK_ROOT}" \
        || fatal "KingbaseES 安装包解包失败"
    rm -f "${SDK_TMP}/kingbase-server.deb"
    [ -x "${SDK_ROOT}/opt/Kingbase/ES/Server/bin/kingbase" ] \
        || fatal "KingbaseES 解包后未找到 opt/Kingbase/ES/Server/bin/kingbase"
    # 版本门禁：以镜像预建系统账号 kingbase 执行 -V（不加载 license）
    su -s /bin/bash kingbase -c "${SDK_ROOT}/opt/Kingbase/ES/Server/bin/kingbase -V" \
        | grep -q "${KES_STAMP_VALUE}" \
        || fatal "KingbaseES 版本校验失败（期望 ${KES_STAMP_VALUE}）"
    echo "${KES_STAMP_VALUE}" > "${KES_STAMP}"
    rm -rf "${SDK_TMP}"
    log "KingbaseES ${KES_STAMP_VALUE} 部署完成（安装包已清理）"
}

wire_system_paths() {
    ensure_symlink /opt/Kingbase "${SDK_ROOT}/opt/Kingbase"
}

# 客户端命令入口 /usr/local/bin/ksql：包装脚本转执行真正的 ksql。/usr/local/bin 在镜像
# ENV PATH 与登录 shell 默认 PATH 上，任何账号的登录/非登录 shell 均可直接调用。
# 每次启动重建，内容固定故幂等；写入同目录临时文件再 mv 原子替换，路径上已有的
# 旧入口（含软链）被整体替换。位于初始化之前：初始化失败时客户端同样可用。
install_client_entry() {
    local entry="/usr/local/bin/ksql"
    local tmp="/usr/local/bin/.ksql.$$"
    cat > "${tmp}" <<'EOF' \
        || { rm -f "${tmp}"; fatal "ksql 命令入口写入失败"; }
#!/bin/sh
# KingbaseES 客户端入口：由 /opt/sdks/kingbase/SDK.sh 每次容器启动重建
exec /opt/Kingbase/ES/Server/bin/ksql "$@"
EOF
    chmod 755 "${tmp}" \
        || { rm -f "${tmp}"; fatal "ksql 命令入口权限设置失败"; }
    mv -f "${tmp}" "${entry}" \
        || { rm -f "${tmp}"; fatal "ksql 命令入口安装失败"; }
}

init_and_start_kingbase() {
    KES_DATA=/var/lib/kingbase/data
    # 中断标记放数据目录之外的卷根（挂卷时为 ./kingbase:/var/lib/kingbase）：
    # initdb 拒绝非空数据目录，标记不能落在 KES_DATA 内。
    KES_MARKER=/var/lib/kingbase/.initializing
    if [ -f "${KES_MARKER}" ]; then
        echo "==> [KingbaseES] 检测到上次后台初始化未完成（残留标记），清理残缺数据重新初始化"
        KES_NEED_INIT=1
    elif [ ! -f "${KES_DATA}/SYS_VERSION" ]; then
        KES_NEED_INIT=1
    else
        KES_NEED_INIT=0
    fi
    if [ "${KES_NEED_INIT}" = "1" ]; then
        echo "==> [KingbaseES] 数据目录为空，后台初始化实例 (initdb -m oracle)"
        # 挂卷时卷根下没有 data/ 子目录，先补建再清理归零
        mkdir -p "${KES_DATA}"
        find "${KES_DATA}" -mindepth 1 -delete 2>/dev/null || true
        # 标记在 wipe 之后写入（避免被 find 清掉），成功后移除
        touch "${KES_MARKER}" || fatal "KingbaseES 初始化标记创建失败"
        chown kingbase:kingbase "${KES_DATA}" \
            || fatal "KingbaseES 数据目录属主设置失败"
        # 密码经 --pwfile 传递（原样读取，密码含单引号亦不破坏）；
        # 须 kingbase 可读，失败/成功路径均用后即删。
        # --auth-local=trust --auth-host=scram-sha-256：容器内 local socket 免密，
        # TCP 一律 scram 密码认证。
        KES_PWFILE=$(mktemp /tmp/.kespw.XXXXXX)
        printf '%s' "${DB_PASSWORD}" > "${KES_PWFILE}" \
            || { rm -f "${KES_PWFILE}"; fatal "KingbaseES 密码文件写入失败"; }
        chown kingbase:kingbase "${KES_PWFILE}" && chmod 600 "${KES_PWFILE}" \
            || { rm -f "${KES_PWFILE}"; fatal "KingbaseES 密码文件权限设置失败"; }
        if ! su -s /bin/bash kingbase -c "${KES_BIN}/initdb -D '${KES_DATA}' -U system --pwfile='${KES_PWFILE}' -E UTF8 --locale=zh_CN.UTF-8 -m oracle --auth-local=trust --auth-host=scram-sha-256"; then
            rm -f "${KES_PWFILE}"
            fatal "KingbaseES 实例初始化失败，详见任务日志，可重新执行本脚本重试（残留 .initializing 标记会触发清理重建）"
        fi
        rm -f "${KES_PWFILE}"
        # 各库统一 0.0.0.0 监听 + 远程连接放行（TCP 仍 scram 密码认证，对外
        # 暴露由 compose 端口映射控制）。金仓配置文件对应 postgresql.conf/
        # pg_hba.conf 的改名件：kingbase.conf / sys_hba.conf。配置在数据目录
        # 内随数据保留，仅新建数据目录时执行一次；直改文件离线生效。
        printf "listen_addresses = '*'\nport = 54321\n" >> "${KES_DATA}/kingbase.conf"
        echo "host all all 0.0.0.0/0 scram-sha-256" >> "${KES_DATA}/sys_hba.conf"
        chown kingbase:kingbase "${KES_DATA}/kingbase.conf" "${KES_DATA}/sys_hba.conf"
        rm -f "${KES_MARKER}"
    fi
    # 数据目录属主对齐：数据文件归数据库自己的系统账号。卷根（compose 挂卷时的挂载点，
    # Docker 代建的宿主目录归 root）或数据目录的属主与之不符即递归 chown；相符则不遍历
    # （大卷无条件遍历会拖垮启动时序）。
    if ! owner_matches kingbase "$(dirname "${KES_DATA}")" "${KES_DATA}"; then
        echo "==> [KingbaseES] 数据目录属主对齐为 kingbase"
        chown -R kingbase:kingbase "$(dirname "${KES_DATA}")" \
            || fatal "KingbaseES 数据目录属主对齐失败"
    fi
    supervisorctl_start kingbase || fatal "KingbaseES 拉起失败"
    log 'KingbaseES V9R2 就绪：TCP 0.0.0.0:54321（system + DB_PASSWORD，oracle 模式）/ 容器内 socket 免密 ksql -p 54321 -U system -d test'
}

deploy_kingbase
align_sdk_owner
wire_system_paths
install_client_entry
init_and_start_kingbase
