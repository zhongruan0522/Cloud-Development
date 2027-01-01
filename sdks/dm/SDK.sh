#!/usr/bin/env bash
# ==========================================
# 达梦 DM8 本地数据库挂载式部署脚本（随仓库自带，官方模板）
# ==========================================
# 契约（详见 sdks/README.md）：二进制不在镜像内，首启从本仓库 GitHub Release
# （tag No）下载 dm_x86_Ubuntu22_64.zip（约 860MB，sha256 门禁），解出 ISO 内
# DMInstall.bin 以 dmdba 身份静默安装到 sdk/dmdbms（官方安装器要求安装路径
# dmdba 可写，安装与后续运行日志均在 sdk/dmdbms 内），安装介质与临时解压目录
# 落在 tmp/、部署完成后整体删除。sdk/ 在挂载卷上跨容器重建持久，已部署时只做
# 系统路径软链与配置对齐，秒过。
# 系统路径：/opt/dmdbms 每次启动软链到 sdk/dmdbms（supervisord、客户端入口
# 与 DM_HOME 固定路径不变）。sdk/dmdbms 属主为 SDK_OWNER、属组 dmdba 且组可写
# （dmserver 运行期在 DM_HOME 下写日志）；home 目录 /var/lib/dm8 由镜像预建
# （Dockerfile.base 系统账号 dmdba）。
# 数据目录 /var/lib/dm8/data/DAMENG 在挂载目录之外，默认落容器可写层——容器
# 重建即全新、docker restart 保留；需要跨重建保留时在 compose 为 /var/lib/dm8
# 挂卷。dminit 按 DB_NAME 建库目录。检测判据 dm.ctl（dminit 产物；写入早于
# 初始化完成，中断残留由 .initializing 标记识别强制重初始化。标记放数据目录之外
# 的卷根 /var/lib/dm8——dminit 要求 PATH 目录为空）。
# 端口：DM_PORT（端口约定见 sdks/README.md），即 dm.ini 的 PORT_NUM（静态参数，
# dmserver 启动时读取）：首启由 dminit 写入，之后每次启动对齐为同一约定值，
# 与实例是新建还是随数据卷已有无关。
# 密码：SYSDBA 与 SYSAUDITOR（达梦强制并存的审计员账号）均取统一变量
# DB_PASSWORD，经 dminit 命令行参数写入。dminit 以命令行参数接收密码，经
# runuser 直传 argv（不经中间 shell 二次求值，密码含单引号等字符安全）。密码须满足
# 达梦复杂度（8-48 位且含大写/小写/数字），弱密码 dminit 直接失败退出（尽早失败）。
# 仅首启初始化生效，已有数据不追溯。
# 初始化参数对齐官方 Docker 镜像常用值：PAGE_SIZE=16 / EXTENT_SIZE=32 /
# CHARSET=1（UTF-8）/ CASE_SENSITIVE=Y（默认，Oracle 迁移主流形态）；
# LOG_SIZE=256 取下限（缺省 4096×2 个日志文件会预写 8G，开发容器不必要）。
# AUTO_ADJ_MEM=4096：内存类参数（MEMORY_POOL、BUFFER、RECYCLE、MAX_SESSIONS 等）由
# dminit 在初始化时按此预算推导并写入 dm.ini，之后改它不再重算。
# PAGE_SIZE/CHARSET/CASE_SENSITIVE 仅初始化时生效，建库后不可改。
# 监听：dmserver 默认即监听 *:DM_PORT（dm.ini 无需放开），对外暴露由
# compose 端口映射控制；达梦无 local socket 免密通道，TCP 一律密码认证。
# 容器内连接：disql 'SYSDBA/"$DB_PASSWORD"@localhost:15236'（连接串里密码含 @ 等字符
# 时须整体双引号括起，disql 语义）；密码本身含双引号时连接串无法表达，改
# disql SYSDBA@localhost:15236 按提示输入。
# AVX-512 运行时门禁：此 DM8 构建（20260817）的 libdmdpi.so 含无条件
# AVX-512 指令（vcvtusi2sd），不支持 AVX-512 的 CPU 上 dmserver/dminit/disql
# 一律 SIGILL。下载前先查 /proc/cpuinfo，不满足时 FATAL 不下载不拉起、容器不
# 终止（其余服务不受影响；可设 ENABLE_DM=0 跳过）。
# 安装器强装补丁：此构建的 DMInstall.bin 安装脚本内 disql() shell 探针会执行
# disql help（上述 AVX-512 指令触发 SIGILL），而无 AVX-512 的 CPU 上安装动作
# 本身不执行任何达梦原生码；对两处探针调用做 sed 同行替换为 true（不改行数——
# makeself skip=761 的 payload 偏移依赖行号）。门禁：替换前探针行数必须恰为 2、
# 替换后必须为 0，上游脚本改版即响亮失败。
# 版本门禁不用 dmserver -v（版本串运行时计算、安装树无明文可 grep；且新 CPU 上
# 也无需执行），改为钉死关键二进制 sha256：dmserver + libdmdpi.so，升级换介质
# 须同步换此二值。
# 授权：介质自带试用授权（20260817 构建至 2027-07-07 到期），到期前换新介质
# 即可；正式授权时将 dm.key 挂载覆盖 /opt/dmdbms/bin/dm.key（即
# sdks/dm/sdk/dmdbms/bin/dm.key）。
# 版本升级流程：官网下载新介质并校验 sha → `gh release upload No <新zip> --clobber`
# 转存 → 重新核对探针补丁（行数门禁）与两份二进制 sha256 → 改本脚本的下载 URL、
# zip/二进制 sha256、介质文件名与 DM_STAMP_VALUE，并删掉 sdks/dm/sdk/ 重新部署。
# 运行中随时可手动拉起：supervisorctl start dm
# ==========================================
set -euo pipefail

SDK_NAME="dm"
SDK_DIR="${SDK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SDK_OWNER="${SDK_OWNER:-}"
DM_PORT=15236
SDK_ROOT="${SDK_DIR}/sdk"
SDK_TMP="${SDK_DIR}/tmp"
DM_HOME="/opt/dmdbms"
DM_HOME_SDK="${SDK_ROOT}/dmdbms"
DM_STAMP="${SDK_ROOT}/.installed"
DM_STAMP_VALUE="20260817"
DM_ZIP_URL="https://github.com/zhongruan0522/Cloud-Development/releases/download/No/dm_x86_Ubuntu22_64.zip"
DM_ZIP_SHA256="18103060e2223ea5054a8f82fea14f5289fa3ce994a1bb4b6461b175bc687bca"
DM_ISO_NAME="dm8_20260817_x86_Ubuntu22_64.iso"
DM_DMSERVER_SHA256="8316bfb6f0a971db7e1a9f5634644ac39d1a685eed30d7b5f6a7609ca917c506"
DM_LIBDMDPI_SHA256="9c1690e8c8dbfeaa7456a1796f75f35e5650ff983a72f7b2e5bfa809ac404c98"

log()   { echo "==> [${SDK_NAME}] $*"; }
fatal() { echo "==> [${SDK_NAME}] FATAL: $*" >&2; exit 1; }

# 入口模块库（镜像内）：supervisorctl_start 等待 supervisord 控制通道就绪后拉起程序段，
# 以程序段进入 RUNNING 为成功判据
[ -f /usr/local/share/entrypoint.d/lib.sh ] \
    || fatal "未找到 /usr/local/share/entrypoint.d/lib.sh（镜像入口模块库）"
source /usr/local/share/entrypoint.d/lib.sh

[ -n "${DB_PASSWORD:-}" ] || fatal "DB_PASSWORD 未设置（统一数据库密码，达梦用户 SYSDBA）"

# AVX-512 运行时门禁：尽早明确报错（先于下载 860MB 介质）
if ! grep -qw avx512f /proc/cpuinfo; then
    fatal "DM8 当前构建要求 AVX-512 指令集，当前 CPU 不支持（需换用非 AVX-512 的达梦介质构建；可设 ENABLE_DM=0 跳过）"
fi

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
# 文件；不改属组，dmdbms 目录的 dmdba 组与组写权限保留）；只查顶层属主，相符
# 不递归遍历。
align_sdk_owner() {
    local user="${SDK_OWNER:-}" uid
    [ "$(id -u)" = "0" ] || return 0
    [ -n "${user}" ] && [ "${user}" != "root" ] || return 0
    uid="$(id -u "${user}" 2>/dev/null)" || fatal "SDK_OWNER 账号不存在：${user}"
    if [ "$(stat -c '%u' "${SDK_ROOT}")" != "${uid}" ]; then
        chown -R "${user}" "${SDK_ROOT}" || fatal "SDK 目录属主对齐失败：${SDK_ROOT}"
    fi
}

deploy_dm() {
    if [ -f "${DM_STAMP}" ] && [ "$(cat "${DM_STAMP}")" = "${DM_STAMP_VALUE}" ] \
        && [ -x "${DM_HOME_SDK}/bin/dmserver" ]; then
        log "DM8 已部署（${DM_HOME_SDK}），跳过下载"
        return 0
    fi
    command -v bsdtar >/dev/null 2>&1 \
        || fatal "未找到 bsdtar（libarchive-tools，Base 镜像应内置）"
    log "部署 DM8 → ${DM_HOME_SDK}（GitHub Release No 介质，约 860MB）"
    rm -rf "${SDK_ROOT}" "${SDK_TMP}"
    mkdir -p "${DM_HOME_SDK}" "${SDK_TMP}/iso"
    chown dmdba:dmdba "${DM_HOME_SDK}" || fatal "DM8 安装目录属主设置失败"
    curl -fsSL --retry 5 --retry-all-errors --connect-timeout 30 \
        -o "${SDK_TMP}/dm8.zip" "${DM_ZIP_URL}" \
        || fatal "DM8 安装介质下载失败（${DM_ZIP_URL}）"
    echo "${DM_ZIP_SHA256}  ${SDK_TMP}/dm8.zip" | sha256sum -c - \
        || fatal "DM8 安装介质 sha256 校验失败"
    unzip -q "${SDK_TMP}/dm8.zip" -d "${SDK_TMP}/iso" "${DM_ISO_NAME}" \
        || fatal "DM8 安装介质解压失败（${DM_ISO_NAME}）"
    bsdtar -xf "${SDK_TMP}/iso/${DM_ISO_NAME}" -C "${SDK_TMP}/iso" DMInstall.bin \
        || fatal "DM8 ISO 解包 DMInstall.bin 失败"
    chmod 755 "${SDK_TMP}/iso/DMInstall.bin" || fatal "DMInstall.bin 权限设置失败"
    DM_PROBE_COUNT=$(grep -c '"$TMP_DIR_INSTALL_PATH/source/bin/disql" help' "${SDK_TMP}/iso/DMInstall.bin" || true)
    [ "${DM_PROBE_COUNT}" = "2" ] \
        || fatal "DM 安装器 disql 探针行数=${DM_PROBE_COUNT}（期望 2），上游脚本改版，强装补丁需重新适配"
    sed -i 's|"$TMP_DIR_INSTALL_PATH/source/bin/disql" help|true|g' "${SDK_TMP}/iso/DMInstall.bin"
    ! grep -q '"$TMP_DIR_INSTALL_PATH/source/bin/disql" help' "${SDK_TMP}/iso/DMInstall.bin" \
        || fatal "DM 安装器 disql 探针补丁未生效"
    cat > "${SDK_TMP}/dm_install.properties" <<EOF \
        || fatal "DM8 静默安装配置写入失败"
<?xml version="1.0"?>
<DATABASE>
<LANGUAGE>EN</LANGUAGE>
<TIME_ZONE>+08:00</TIME_ZONE>
<KEY></KEY>
<INSTALL_TYPE>1</INSTALL_TYPE>
<INSTALL_PATH>${DM_HOME_SDK}</INSTALL_PATH>
<INIT_DB>N</INIT_DB>
</DATABASE>
EOF
    chown dmdba:dmdba "${SDK_TMP}/dm_install.properties" \
        || fatal "DM8 静默安装配置属主设置失败"
    runuser -u dmdba -- "${SDK_TMP}/iso/DMInstall.bin" -q "${SDK_TMP}/dm_install.properties" \
        || fatal "DM8 静默安装失败（详见任务日志）"
    # 裁剪非运行必需内容：doc（PDF 手册）/ uninstall（安装树持久化，卸载无意义）/ samples
    rm -rf "${DM_HOME_SDK}/doc" "${DM_HOME_SDK}/uninstall" "${DM_HOME_SDK}/samples" \
        "${DM_HOME_SDK}/uninstall.sh"
    echo "${DM_DMSERVER_SHA256}  ${DM_HOME_SDK}/bin/dmserver" | sha256sum -c - \
        || fatal "DM8 dmserver 二进制校验失败"
    echo "${DM_LIBDMDPI_SHA256}  ${DM_HOME_SDK}/bin/libdmdpi.so" | sha256sum -c - \
        || fatal "DM8 libdmdpi.so 二进制校验失败"
    mkdir -p "${DM_HOME_SDK}/log" || fatal "DM8 日志目录创建失败"
    # 属主 SDK_OWNER、属组 dmdba 且组可写：宿主机上主账号可直接管理，运行期
    # dmserver（以 dmdba 运行）在 DM_HOME 下写日志不受限
    chown -R "${SDK_OWNER:-root}:dmdba" "${DM_HOME_SDK}" || fatal "DM8 安装目录属主设置失败"
    chmod -R g+rwX "${DM_HOME_SDK}" || fatal "DM8 安装目录权限设置失败"
    echo "${DM_STAMP_VALUE}" > "${DM_STAMP}"
    rm -rf "${SDK_TMP}"
    log "DM8 部署完成（安装介质已清理）"
}

wire_system_paths() {
    ensure_symlink "${DM_HOME}" "${DM_HOME_SDK}"
}

# 客户端命令入口 /usr/local/bin/disql：包装脚本转执行真正的 disql。/usr/local/bin 在镜像
# ENV PATH 与登录 shell 默认 PATH 上，任何账号的登录/非登录 shell 均可直接调用。
# 每次启动重建，内容固定故幂等；写入同目录临时文件再 mv 原子替换，路径上已有的
# 旧入口（含软链）被整体替换。位于初始化之前：初始化失败时客户端同样可用。
install_client_entry() {
    local entry="/usr/local/bin/disql"
    local tmp="/usr/local/bin/.disql.$$"
    cat > "${tmp}" <<'EOF' \
        || { rm -f "${tmp}"; fatal "disql 命令入口写入失败"; }
#!/bin/sh
# 达梦客户端入口：由 /opt/sdks/dm/SDK.sh 每次容器启动重建
exec /opt/dmdbms/bin/disql "$@"
EOF
    chmod 755 "${tmp}" \
        || { rm -f "${tmp}"; fatal "disql 命令入口权限设置失败"; }
    mv -f "${tmp}" "${entry}" \
        || { rm -f "${tmp}"; fatal "disql 命令入口安装失败"; }
}

init_and_start_dm() {
    DM_DATA=/var/lib/dm8/data/DAMENG
    DM_MARKER=/var/lib/dm8/.initializing
    if [ -f "${DM_MARKER}" ]; then
        echo "==> [DM8] 检测到上次后台初始化未完成（残留标记），清理残缺数据重新初始化"
        DM_NEED_INIT=1
    elif [ ! -f "${DM_DATA}/dm.ctl" ]; then
        DM_NEED_INIT=1
    else
        DM_NEED_INIT=0
    fi
    if [ "${DM_NEED_INIT}" = "1" ]; then
        echo "==> [DM8] 数据目录为空，后台初始化实例 (dminit)"
        # 挂卷时卷根下没有 data/ 子目录，先补建再清理归零
        mkdir -p /var/lib/dm8/data
        find /var/lib/dm8/data -mindepth 1 -delete 2>/dev/null || true
        # 标记在 wipe 之后写入（避免被 find 清掉），成功后移除
        touch "${DM_MARKER}" || fatal "DM8 初始化标记创建失败"
        chown -R dmdba:dmdba /var/lib/dm8 \
            || fatal "DM8 数据目录属主设置失败"
        if ! runuser -u dmdba -- "${DM_HOME}/bin/dminit" \
                PATH=/var/lib/dm8/data PAGE_SIZE=16 EXTENT_SIZE=32 LOG_SIZE=256 AUTO_ADJ_MEM=4096 \
                CHARSET=1 CASE_SENSITIVE=Y PORT_NUM="${DM_PORT}" \
                SYSDBA_PWD="${DB_PASSWORD}" SYSAUDITOR_PWD="${DB_PASSWORD}"; then
            fatal "DM8 实例初始化失败（密码需 8-48 位且含大写/小写/数字，详见任务日志），可重新执行本脚本重试（残留 .initializing 标记会触发清理重建）"
        fi
        rm -f "${DM_MARKER}"
    fi
    # 端口对齐：dm.ini 的 PORT_NUM 每次启动置为约定值，只换数字、保留行内注释。
    # 先于属主对齐执行，挂卷带入的实例文件由此一并归到 dmdba 名下。
    sed -i -E -e 's/^([[:space:]]*PORT_NUM[[:space:]]*=[[:space:]]*)[0-9]+/\1@PORT@/' \
        -e "s/@PORT@/${DM_PORT}/" "${DM_DATA}/dm.ini"

    # 数据目录属主对齐：数据文件归数据库自己的系统账号。卷根（compose 挂卷时的挂载点，
    # Docker 代建的宿主目录归 root）或实例目录的属主与之不符即递归 chown；相符则不遍历
    # （大卷无条件遍历会拖垮启动时序）。
    if ! owner_matches dmdba /var/lib/dm8 "${DM_DATA}"; then
        echo "==> [DM8] 数据目录属主对齐为 dmdba"
        chown -R dmdba:dmdba /var/lib/dm8 \
            || fatal "DM8 数据目录属主对齐失败"
    fi
    supervisorctl_start dm || fatal "DM8 拉起失败"
    log "DM8 就绪：TCP 0.0.0.0:${DM_PORT}（SYSDBA + DB_PASSWORD）/ 容器内连接 disql SYSDBA/密码@localhost:${DM_PORT}（密码含特殊字符时整体加双引号）"
}

deploy_dm
align_sdk_owner
wire_system_paths
install_client_entry
init_and_start_dm
