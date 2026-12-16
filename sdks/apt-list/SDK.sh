#!/usr/bin/env bash
# ==========================================
# apt 安装清单挂载式部署脚本（随仓库自带，官方模板）
# ==========================================
# 清单是同目录的 packages.txt，由使用者维护：
#   - [repo:<名称>] 节声明第三方 apt 源（公钥、指纹校验、URI 等）
#   - [packages] 节（或省略节头时的默认节）声明待安装包：
#       <包名>          未安装时安装最新版；已安装即跳过
#       <包名>=<版本号>  锁定版本安装（已装同版本即跳过，安装后自动 apt-mark hold）
# 本脚本每次容器启动时对照清单，仅安装尚未安装（或锁版本不一致）的包到容器
# 可写层（docker restart 保留且秒过；容器重建后下次启动自动补齐源并重装）。
# 清单里所有包都已满足时不访问网络也不修改 /etc/apt。
#
# 安装包缓存是同目录的 cache/archives/（随挂载卷跨容器重建保留）：安装时下载的
# .deb 留在这里，容器重建后重装直接取用。清单里每个包只保留一版安装包：锁版本的
# 包是清单里的版本，不锁版本的包是仓库当前最新版；改了版本号，旧版安装包随即清掉。
# 手动执行 `bash SDK.sh --warm-cache` 只下载不安装，为清单里的包补齐缓存。
# 任一行校验不合法则整份清单不执行并指出行号。
# 契约详见 sdks/README.md。
# ==========================================
set -euo pipefail

SDK_NAME="apt-list"
SDK_DIR="${SDK_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
LIST_FILE="${SDK_DIR}/packages.txt"
DEB_CACHE_DIR="${SDK_DIR}/cache/archives"
MANAGED_MARKER="# Managed by sdks/apt-list"

log()   { echo "==> [${SDK_NAME}] $*"; }
warn()  { echo "==> [${SDK_NAME}] WARNING: $*" >&2; }
fatal() { echo "==> [${SDK_NAME}] FATAL: $*" >&2; exit 1; }

[ -f "${LIST_FILE}" ] || fatal "未找到清单 ${LIST_FILE}"

# 手动执行时的可选参数：--warm-cache 只下载不安装，把清单里的包按锁定版本（未锁版本
# 取仓库当前最新版）下载进安装包缓存，供容器重建后的首次安装取用
WARM_CACHE=0
case "${1:-}" in
    "") ;;
    --warm-cache) WARM_CACHE=1 ;;
    *) fatal "未知参数：$1（仅支持 --warm-cache）" ;;
esac

# 安装包缓存目录的属主：entrypoint 注入 SDK_OWNER；手动经 sudo 执行时取发起 sudo 的账号
CACHE_OWNER="${SDK_OWNER:-${SUDO_USER:-}}"

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "${s}"
}

# ==========================================
# 解析并校验 packages.txt（任一错误立即中止，不执行任何写入/安装）
# ==========================================
section="packages"
current_repo=""
lineno=0

declare -a repo_names=()
declare -A repo_seen=()
declare -A repo_line=()
declare -A repo_key_url=()
declare -A repo_key_path=()
declare -A repo_key_mode=()
declare -A repo_key_fpr=()
declare -A repo_uri=()
declare -A repo_suites=()
declare -A repo_components=()
declare -A repo_arch=()
declare -A repo_format=()

declare -a pkg_names=()
declare -a pkg_versions=()
declare -A pkg_seen=()

while IFS= read -r raw_line || [ -n "${raw_line}" ]; do
    lineno=$((lineno + 1))
    line="${raw_line%$'\r'}"
    trimmed="$(trim "${line}")"
    if [ -z "${trimmed}" ] || [[ "${trimmed}" == '#'* ]]; then
        continue
    fi

    # 节头：[packages] 或 [repo:<名称>]
    if [[ "${trimmed}" =~ ^\[(.*)\]$ ]]; then
        header="$(trim "${BASH_REMATCH[1]}")"
        if [ "${header}" = "packages" ]; then
            section="packages"
            current_repo=""
            continue
        elif [[ "${header}" =~ ^repo:(.+)$ ]]; then
            rname="$(trim "${BASH_REMATCH[1]}")"
            if [[ ! "${rname}" =~ ^[a-z0-9][a-z0-9._-]*$ ]]; then
                fatal "${LIST_FILE} 第 ${lineno} 行源名称不合法（仅允许小写字母、数字及 . _ -）：${rname}"
            fi
            if [ -n "${repo_seen[${rname}]+x}" ]; then
                fatal "${LIST_FILE} 第 ${lineno} 行重复定义源 [repo:${rname}]"
            fi
            repo_seen["${rname}"]=1
            repo_line["${rname}"]="${lineno}"
            repo_names+=("${rname}")
            section="repo"
            current_repo="${rname}"
            continue
        else
            fatal "${LIST_FILE} 第 ${lineno} 行不支持的节头：[${header}]（仅支持 [packages] 或 [repo:<名称>]）"
        fi
    fi

    if [ "${section}" = "packages" ]; then
        entry="$(trim "${trimmed%%#*}")"
        [ -z "${entry}" ] && continue
        if [[ "${entry}" == *=* ]]; then
            pkg="${entry%%=*}"
            ver="${entry#*=}"
            if [[ ! "${pkg}" =~ ^[a-z0-9][a-z0-9+.-]+$ ]]; then
                fatal "${LIST_FILE} 第 ${lineno} 行不是合法的包名：${pkg}"
            fi
            if [[ ! "${ver}" =~ ^[0-9][A-Za-z0-9.+:~-]*$ ]]; then
                fatal "${LIST_FILE} 第 ${lineno} 行不是合法的版本号：${ver}"
            fi
        else
            pkg="${entry}"
            ver=""
            if [[ ! "${pkg}" =~ ^[a-z0-9][a-z0-9+.-]+$ ]]; then
                fatal "${LIST_FILE} 第 ${lineno} 行不是合法的包名：${pkg}"
            fi
        fi
        if [ -n "${pkg_seen[${pkg}]+x}" ]; then
            fatal "${LIST_FILE} 第 ${lineno} 行重复声明包：${pkg}"
        fi
        pkg_seen["${pkg}"]=1
        pkg_names+=("${pkg}")
        pkg_versions+=("${ver}")
    else
        # [repo:<名称>] 节：key = value（剥离前面带空白的 # 行内注释）
        if [[ "${trimmed}" != *=* ]]; then
            fatal "${LIST_FILE} 第 ${lineno} 行缺少 '='（期望 key = value）：${trimmed}"
        fi
        key="$(trim "${trimmed%%=*}")"
        val="${trimmed#*=}"
        val="$(printf '%s' "${val}" | sed -E 's/[[:space:]]+#.*$//')"
        val="$(trim "${val}")"
        [ -n "${val}" ] || fatal "${LIST_FILE} 第 ${lineno} 行键 ${key} 的值不能为空"

        case "${key}" in
            key_url)
                if [[ ! "${val}" =~ ^https?://[^[:space:]]+$ ]]; then
                    fatal "${LIST_FILE} 第 ${lineno} 行 key_url 不合法：${val}"
                fi
                repo_key_url["${current_repo}"]="${val}"
                ;;
            key_path)
                if [[ "${val}" != /* ]] || [[ "${val}" =~ [[:space:]] ]] || [[ "${val}" == *"/../"* ]] || [[ "${val}" == *"/.." ]]; then
                    fatal "${LIST_FILE} 第 ${lineno} 行 key_path 须为不含空白与 '..' 的绝对路径：${val}"
                fi
                repo_key_path["${current_repo}"]="${val}"
                ;;
            key_mode)
                case "${val}" in
                    raw|dearmor) repo_key_mode["${current_repo}"]="${val}" ;;
                    *) fatal "${LIST_FILE} 第 ${lineno} 行 key_mode 仅支持 raw 或 dearmor：${val}" ;;
                esac
                ;;
            key_fpr)
                fpr="$(printf '%s' "${val}" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
                if [[ ! "${fpr}" =~ ^[0-9A-F]{40}$ ]]; then
                    fatal "${LIST_FILE} 第 ${lineno} 行 key_fpr 须为 40 位十六进制指纹：${val}"
                fi
                repo_key_fpr["${current_repo}"]="${fpr}"
                ;;
            uri)
                if [[ ! "${val}" =~ ^https?://[^[:space:]]+$ ]]; then
                    fatal "${LIST_FILE} 第 ${lineno} 行 uri 不合法：${val}"
                fi
                repo_uri["${current_repo}"]="${val}"
                ;;
            suites)
                re_suites='^[A-Za-z0-9._/$()+-]([A-Za-z0-9._/$()+-]|[[:space:]])*$'
                if [[ ! "${val}" =~ ${re_suites} ]]; then
                    fatal "${LIST_FILE} 第 ${lineno} 行 suites 含非法字符：${val}"
                fi
                repo_suites["${current_repo}"]="${val}"
                ;;
            components)
                if [[ ! "${val}" =~ ^[A-Za-z0-9._/-]([A-Za-z0-9._/-]|[[:space:]])*$ ]]; then
                    fatal "${LIST_FILE} 第 ${lineno} 行 components 含非法字符：${val}"
                fi
                repo_components["${current_repo}"]="${val}"
                ;;
            arch)
                re_arch='^[A-Za-z0-9,_$()-]([A-Za-z0-9,_$()-]|[[:space:]])*$'
                if [[ ! "${val}" =~ ${re_arch} ]]; then
                    fatal "${LIST_FILE} 第 ${lineno} 行 arch 含非法字符：${val}"
                fi
                repo_arch["${current_repo}"]="${val}"
                ;;
            format)
                case "${val}" in
                    sources|list) repo_format["${current_repo}"]="${val}" ;;
                    *) fatal "${LIST_FILE} 第 ${lineno} 行 format 仅支持 sources 或 list：${val}" ;;
                esac
                ;;
            *)
                fatal "${LIST_FILE} 第 ${lineno} 行 [repo:${current_repo}] 含未知键名：${key}"
                ;;
        esac
    fi
done < "${LIST_FILE}"

# 校验每个 [repo:<名称>] 节的必填键
for rname in "${repo_names[@]}"; do
    for req in key_url key_path uri suites components; do
        var_name="repo_${req}[${rname}]"
        if [ -z "${!var_name:-}" ]; then
            fatal "${LIST_FILE} 第 ${repo_line[${rname}]} 行 [repo:${rname}] 缺少必填项：${req}"
        fi
    done
done

if [ "${#pkg_names[@]}" -eq 0 ]; then
    log "清单为空，无需安装"
    exit 0
fi

# ==========================================
# 幂等检测：已安装的包不重复安装（避免重复启动覆盖配置或浪费网络）
# ==========================================
to_install=()
hold_pkgs=()
unhold_pkgs=()
need_downgrade=0

for i in "${!pkg_names[@]}"; do
    pkg="${pkg_names[${i}]}"
    ver="${pkg_versions[${i}]}"
    # 预热缓存：清单里的包全部进入下载列表（已装的包由 --reinstall 触发下载）
    if [ "${WARM_CACHE}" = "1" ]; then
        to_install+=("${pkg}${ver:+=${ver}}")
        continue
    fi
    status=""
    installed_ver=""
    if out="$(dpkg-query -W -f='${db:Status-Status}\t${Version}\n' "${pkg}" 2>/dev/null)"; then
        IFS=$'\t' read -r status installed_ver <<< "${out}"
    fi

    if [ "${status}" = "installed" ]; then
        if [ -z "${ver}" ] || [ "${installed_ver}" = "${ver}" ]; then
            continue
        fi
        log "包 ${pkg} 当前版本 ${installed_ver} 与清单锁定版本 ${ver} 不一致，将切换版本"
        to_install+=("${pkg}=${ver}")
        unhold_pkgs+=("${pkg}")
        hold_pkgs+=("${pkg}")
        need_downgrade=1
    else
        if [ -n "${ver}" ]; then
            to_install+=("${pkg}=${ver}")
            hold_pkgs+=("${pkg}")
        else
            to_install+=("${pkg}")
        fi
    fi
done

if [ "${#to_install[@]}" -eq 0 ]; then
    log "清单里的 ${#pkg_names[@]} 个包都已安装且满足版本要求，无需处理"
    exit 0
fi

# ==========================================
# 前置自检：确认 /etc/apt 未被宿主机空目录挂载遮蔽
# ==========================================
if [ ! -d /etc/apt/apt.conf.d ]; then
    fatal "/etc/apt/apt.conf.d 不存在，/etc/apt 已被宿主机空目录挂载遮蔽（缺少镜像自带的基础源与 apt 配置）；请移除 compose 中对整个 /etc/apt 的挂载并重建容器（第三方源由 packages.txt 的 [repo:<名称>] 自动托管）"
fi

# ==========================================
# 按需准备第三方 apt 源（仅在存在待安装包时执行）
# ==========================================
HOST_ARCH="$(dpkg --print-architecture)"
OS_CODENAME="$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/, "", $2); print $2; exit}' /etc/os-release 2>/dev/null || true)"

tmp_dir="$(mktemp -d /tmp/apt-list.XXXXXX)"
cleanup() {
    rm -rf "${tmp_dir}"
}
trap cleanup EXIT

extract_primary_fpr() {
    local key_file="$1" gnupg_home="${tmp_dir}/gnupg"
    mkdir -p "${gnupg_home}"
    chmod 700 "${gnupg_home}"
    GNUPGHOME="${gnupg_home}" gpg --batch --show-keys --with-colons "${key_file}" 2>/dev/null \
        | awk -F: '$1=="pub"{seen_pub=1; next} seen_pub && $1=="fpr"{print toupper($10); exit}'
}

ensure_keyring() {
    local rname="$1" key_url="$2" key_path="$3" key_mode="$4" key_fpr="$5"
    local got_fpr tmp_dl tmp_out

    if [ -s "${key_path}" ] && [ ! -L "${key_path}" ]; then
        if [ -n "${key_fpr}" ]; then
            got_fpr="$(extract_primary_fpr "${key_path}")"
            if [ "${got_fpr}" != "${key_fpr}" ]; then
                fatal "现有公钥 ${key_path} 指纹不匹配（期望 ${key_fpr}，实际 ${got_fpr:-无法解析}）"
            fi
        fi
        log "源 ${rname}：复用现有公钥 ${key_path}"
        return 0
    fi

    log "源 ${rname}：下载公钥 → ${key_path}"
    mkdir -p "$(dirname "${key_path}")"
    tmp_dl="${tmp_dir}/${rname}.key.raw"
    tmp_out="${tmp_dir}/${rname}.key.out"
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 -o "${tmp_dl}" "${key_url}" \
        || fatal "源 ${rname} 下载公钥失败：${key_url}"

    got_fpr="$(extract_primary_fpr "${tmp_dl}")"
    [ -n "${got_fpr}" ] || fatal "源 ${rname} 下载的公钥不是有效的 OpenPGP 数据：${key_url}"
    if [ -n "${key_fpr}" ] && [ "${got_fpr}" != "${key_fpr}" ]; then
        fatal "源 ${rname} 公钥指纹校验失败（期望 ${key_fpr}，实际 ${got_fpr}）"
    fi

    if [ "${key_mode}" = "dearmor" ]; then
        GNUPGHOME="${tmp_dir}/gnupg" gpg --batch --yes --dearmor -o "${tmp_out}" "${tmp_dl}" \
            || fatal "源 ${rname} 公钥 dearmor 失败"
    else
        cp "${tmp_dl}" "${tmp_out}"
    fi
    rm -f "${key_path}"
    install -m 0644 "${tmp_out}" "${key_path}"
}

# 检查其他 apt 源文件中是否已配置同一 URI（避免重复源与 Signed-By 冲突）
find_existing_repo_file() {
    local target_file="$1" uri="${2%/}" src
    for src in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [ -f "${src}" ] || continue
        [ "${src}" = "${target_file}" ] && continue
        if awk -v u="${uri}" '
            { sub(/#.*$/, ""); p = index($0, u) }
            p > 0 {
                nextc = substr($0, p + length(u), 1)
                if (nextc == "" || nextc == "/" || nextc ~ /[[:space:]]/) { found = 1; exit }
            }
            END { exit !found }
        ' "${src}" 2>/dev/null; then
            printf '%s\n' "${src}"
            return 0
        fi
    done
    return 1
}

is_managed_file() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ "$(head -n 1 "$1" 2>/dev/null || true)" = "${MANAGED_MARKER}" ]
}

declare -A managed_source_files=()

if [ "${#repo_names[@]}" -gt 0 ]; then
    mkdir -p /etc/apt/sources.list.d
    for rname in "${repo_names[@]}"; do
        key_url="${repo_key_url[${rname}]}"
        key_path="${repo_key_path[${rname}]}"
        key_mode="${repo_key_mode[${rname}]:-raw}"
        key_fpr="${repo_key_fpr[${rname}]:-}"
        uri="${repo_uri[${rname}]}"
        suites="${repo_suites[${rname}]}"
        components="${repo_components[${rname}]}"
        arch_raw="${repo_arch[${rname}]:-${HOST_ARCH}}"
        fmt="${repo_format[${rname}]:-sources}"

        tok_codename='$(codename)'
        tok_arch='$(arch)'
        if [[ "${suites}" == *"${tok_codename}"* ]]; then
            [ -n "${OS_CODENAME}" ] || fatal "源 ${rname} 使用了 ${tok_codename}，但无法从 /etc/os-release 读取 VERSION_CODENAME"
            suites="${suites//"${tok_codename}"/${OS_CODENAME}}"
        fi
        arch_expanded="${arch_raw//"${tok_arch}"/${HOST_ARCH}}"
        arch_space="$(printf '%s' "${arch_expanded}" | tr ',' ' ' | xargs)"
        arch_comma="$(printf '%s' "${arch_space}" | tr ' ' ',')"
        for a in ${arch_space}; do
            if [[ ! "${a}" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
                fatal "源 ${rname} 展开后的架构不合法：${a}"
            fi
        done

        ensure_keyring "${rname}" "${key_url}" "${key_path}" "${key_mode}" "${key_fpr}"

        if [ "${fmt}" = "list" ]; then
            src_file="/etc/apt/sources.list.d/${rname}.list"
            src_content="$(printf '%s\n%s\n' "${MANAGED_MARKER}" \
                "deb [arch=${arch_comma} signed-by=${key_path}] ${uri} ${suites} ${components}")"
        else
            src_file="/etc/apt/sources.list.d/${rname}.sources"
            src_content="$(printf '%s\nTypes: deb\nURIs: %s\nSuites: %s\nComponents: %s\nArchitectures: %s\nSigned-By: %s\n' \
                "${MANAGED_MARKER}" "${uri}" "${suites}" "${components}" "${arch_space}" "${key_path}")"
        fi

        if other_src="$(find_existing_repo_file "${src_file}" "${uri}")"; then
            log "源 ${rname}（${uri}）已在 ${other_src} 中配置，保留现有源不重复写入"
            if is_managed_file "${src_file}"; then
                rm -f "${src_file}"
            fi
            continue
        fi

        if [ -e "${src_file}" ] && ! is_managed_file "${src_file}"; then
            log "源 ${rname}：${src_file} 已存在且非本脚本管理，保持原样"
            continue
        fi

        managed_source_files["${src_file}"]=1
        tmp_src="${tmp_dir}/${rname}.src"
        printf '%s\n' "${src_content}" > "${tmp_src}"
        if [ ! -f "${src_file}" ] || ! cmp -s "${tmp_src}" "${src_file}"; then
            install -m 0644 "${tmp_src}" "${src_file}"
            log "源 ${rname}：已写入 ${src_file}"
        fi
    done
fi

# 检查是否存在非本脚本托管的基础系统源（常见陷阱：compose 挂载覆盖了整个 /etc/apt）
has_deb_entries() {
    local f="$1"
    case "${f}" in
        *.sources)
            grep -qE '^[[:space:]]*Types:[[:space:]]+([^#]*[[:space:]])?deb([[:space:]]|$)' "${f}" 2>/dev/null
            ;;
        *)
            grep -qE '^[[:space:]]*deb[[:space:]]' "${f}" 2>/dev/null
            ;;
    esac
}

has_base_source=0
if [ -f /etc/apt/sources.list ] && has_deb_entries /etc/apt/sources.list; then
    has_base_source=1
else
    for src in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [ -f "${src}" ] || continue
        is_managed_file "${src}" && continue
        [ -n "${managed_source_files[${src}]+x}" ] && continue
        if has_deb_entries "${src}"; then
            has_base_source=1
            break
        fi
    done
fi
if [ "${has_base_source}" = "0" ]; then
    warn "未在 /etc/apt 中检测到 Debian 基础系统源；请勿将宿主机目录挂载到整个 /etc/apt（会遮蔽镜像自带的基础源与配置），否则依赖解析可能失败"
fi

# 安装（预热）成功后收尾安装包缓存：
#   - 清掉未下完的残片（partial）；
#   - 清单里每个包只保留一版安装包：锁版本的包是清单里的版本，不锁版本的包是仓库
#     当前最新版（容器重建时会装的那一版），其余版本的安装包删除；仓库里已没有
#     可用版本的包不动它的缓存；
#   - 目录归主账号，便于在宿主机上查看与清理；挂载的文件系统不支持改属主时保留
#     root 属主并给出 WARNING，缓存照常可用。
# 各包要留在缓存里的版本，与 pkg_names 同下标。未锁版本的包取仓库当前候选版本，
# 它来自本次刷新的索引，须在索引清掉之前记下。
cache_target_versions=()
remember_cache_targets() {
    local i pkg ver
    cache_target_versions=()
    for i in "${!pkg_names[@]}"; do
        pkg="${pkg_names[${i}]}"
        ver="${pkg_versions[${i}]}"
        if [ -z "${ver}" ]; then
            ver="$(LC_ALL=C apt-cache policy "${pkg}" 2>/dev/null | sed -n 's/^  Candidate: //p' || true)"
            if [ -z "${ver}" ] || [ "${ver}" = "(none)" ]; then
                warn "包 ${pkg} 在当前的源里没有可用版本，缓存里它的安装包保持不动"
                ver=""
            fi
        fi
        cache_target_versions+=("${ver}")
    done
}

finish_deb_cache() {
    local i pkg ver removed
    rm -rf "${DEB_CACHE_DIR}/partial"
    for i in "${!pkg_names[@]}"; do
        ver="${cache_target_versions[${i}]}"
        [ -n "${ver}" ] || continue
        pkg="${pkg_names[${i}]}"
        while IFS= read -r removed; do
            [ -n "${removed}" ] || continue
            rm -f "${removed}"
            log "清理其它版本的安装包：${removed##*/}"
        done < <(find "${DEB_CACHE_DIR}" -maxdepth 1 -type f -name "${pkg}_*.deb" ! -name "${pkg}_${ver#*:}_*.deb")
    done
    if [ "$(id -u)" = "0" ] && [ -n "${CACHE_OWNER}" ] && [ "${CACHE_OWNER}" != "root" ]; then
        chown -R "${CACHE_OWNER}" "${SDK_DIR}/cache" 2>/dev/null \
            || warn "安装包缓存 ${SDK_DIR}/cache 的属主未能交给 ${CACHE_OWNER}（挂载的文件系统不支持改属主）"
    fi
}

# ==========================================
# 执行安装
# ==========================================
# 安装包缓存落在挂载卷的 cache/archives/：镜像自带的 docker-clean 钩子只清
# /var/cache/apt/archives，把 apt 的归档目录指到这里，下载的 .deb 就会留下来。
# partial 目录按 Debian 惯例归 _apt 所有，下载仍以 _apt 身份落盘；挂载的文件系统
# 不支持改属主时保持 root 所有，apt 会改为以 root 身份下载并在输出里给出 W: 提示。
mkdir -p "${DEB_CACHE_DIR}"
if getent passwd _apt >/dev/null 2>&1; then
    install -d -o _apt -g root -m 0700 "${DEB_CACHE_DIR}/partial" 2>/dev/null || mkdir -p "${DEB_CACHE_DIR}/partial"
else
    mkdir -p "${DEB_CACHE_DIR}/partial"
fi
apt_cache_args=(-o "Dir::Cache::Archives=${DEB_CACHE_DIR}")

if [ "${WARM_CACHE}" = "1" ]; then
    log "预热安装包缓存：下载 ${#to_install[@]} 个包（不安装）→ ${DEB_CACHE_DIR}"
else
    log "安装 ${#to_install[@]} 个包：${to_install[*]}（安装包缓存：${DEB_CACHE_DIR}）"
fi
export DEBIAN_FRONTEND=noninteractive

if [ "${#unhold_pkgs[@]}" -gt 0 ]; then
    apt-mark unhold "${unhold_pkgs[@]}" || true
fi

# 源列表只服务于本次安装，成败都清掉，不在可写层里留下几十 MB 的索引。
drop_lists() { rm -rf /var/lib/apt/lists/*; }
apt-get update "${apt_cache_args[@]}" || { drop_lists; fatal "apt-get update 失败（见上方输出）"; }

install_args=(
    -y
    -o Dpkg::Options::="--force-confdef"
    -o Dpkg::Options::="--force-confold"
)
if [ "${APT_NO_INSTALL_RECOMMENDS:-0}" = "1" ]; then
    install_args+=(--no-install-recommends)
fi
if [ "${need_downgrade}" = "1" ] || [ "${WARM_CACHE}" = "1" ]; then
    install_args+=(--allow-downgrades)
fi
if [ "${WARM_CACHE}" = "1" ]; then
    # 已装的包显式重装才会下载；清单里锁定的包处于 hold 状态，一并放行
    install_args+=(--download-only --reinstall --allow-change-held-packages)
fi

rc=0
apt-get install "${apt_cache_args[@]}" "${install_args[@]}" "${to_install[@]}" || rc=$?
if [ "${rc}" = 0 ]; then
    remember_cache_targets
fi
drop_lists
if [ "${rc}" != 0 ]; then
    if [ "${has_base_source}" = "0" ]; then
        fatal "apt-get install 失败（${to_install[*]}）；且当前 /etc/apt 缺少基础系统源（请确认 compose 未将宿主机目录挂载到整个 /etc/apt）"
    fi
    fatal "apt-get install 失败：${to_install[*]}（见上方输出）"
fi

finish_deb_cache
if [ "${WARM_CACHE}" = "1" ]; then
    log "安装包缓存已就绪：${DEB_CACHE_DIR}"
    exit 0
fi

if [ "${#hold_pkgs[@]}" -gt 0 ]; then
    apt-mark hold "${hold_pkgs[@]}"
    log "已锁定版本（apt-mark hold）：${hold_pkgs[*]}"
fi

log "已安装：${to_install[*]}"
