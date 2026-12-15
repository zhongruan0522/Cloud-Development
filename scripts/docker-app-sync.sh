#!/usr/bin/env bash
# ==========================================
# docker-app-sync.sh
# ==========================================
# 将 Docker 容器内用户安装的 GUI 应用（.desktop 启动器与图标）同步到宿主机
# 桌面应用菜单（~/.local/share/applications），并在 GNOME 下归类到以容器命名的
# 应用文件夹。在宿主机运行；容器内增删软件后重新执行即可增量对齐。
#
# 默认仅同步“用户安装”的 GUI 应用：
#   - 系统目录（/usr/share/applications、/usr/local/share/applications）：取容器
#     可写层新增的 .desktop（docker diff 的 A 行），自动过滤镜像预装项；
#   - 主账号家目录（<家目录>/.local/share/applications）：全部纳入扫描；
#   - NoDisplay=true、Hidden=true、Terminal=true 与非 Application 条目一律跳过。
# 传入 --all 可同时包含镜像预装的可见 GUI 应用。
#
# 按应用追加启动参数、环境变量与启动前命令的设置写在启动清单里（默认为脚本同目录
# 的 docker-app-sync.conf），格式见该文件头部；清单、容器与启动前命令引用的文件
# 都校验通过后才开始改动宿主机上已有的菜单项。
# ==========================================
set -euo pipefail

usage() {
    cat <<'EOF'
用法: docker-app-sync.sh [选项] [容器名]

将 Docker 容器内用户安装的 GUI 应用同步到宿主机应用菜单（默认容器名: Development）。

选项:
  -u, --user <账号>       容器内启动应用使用的账号（默认自动探测 development）
      --display <显示>    X11 DISPLAY 值（默认依次取容器环境 DISPLAY、宿主机 DISPLAY、:0）
      --all               包含镜像预装的可见 GUI 应用（默认仅同步用户安装的应用）
  -c, --conf <文件>       启动清单：按应用追加启动参数、环境变量与启动前命令
                         （默认：脚本同目录的 docker-app-sync.conf）
      --clean             清理该容器在宿主机生成的 .desktop、启动器脚本、图标与 GNOME 应用文件夹
  -h, --help              显示此帮助并退出
EOF
}

CNAME=""
TARGET_USER=""
TARGET_DISPLAY=""
CONF_FILE=""
INCLUDE_ALL=0
CLEAN_ONLY=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        -u|--user)
            [ "$#" -ge 2 ] || { echo "FATAL: $1 需要指定账号名" >&2; exit 1; }
            TARGET_USER="$2"
            shift 2
            ;;
        --display)
            [ "$#" -ge 2 ] || { echo "FATAL: $1 需要指定 DISPLAY 值" >&2; exit 1; }
            TARGET_DISPLAY="$2"
            shift 2
            ;;
        --all)
            INCLUDE_ALL=1
            shift
            ;;
        -c|--conf)
            [ "$#" -ge 2 ] || { echo "FATAL: $1 需要指定清单文件" >&2; exit 1; }
            CONF_FILE="$2"
            shift 2
            ;;
        --clean)
            CLEAN_ONLY=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "FATAL: 未知选项：$1（运行 $0 --help 查看用法）" >&2
            exit 1
            ;;
        *)
            if [ -n "${CNAME}" ]; then
                echo "FATAL: 多余的位置参数：$1（一次仅同步一个容器）" >&2
                exit 1
            fi
            CNAME="$1"
            shift
            ;;
    esac
done

CNAME="${CNAME:-Development}"
if [[ "${CNAME}" =~ [[:space:]] ]] || [ -z "${CNAME}" ]; then
    echo "FATAL: 容器名不能为空或含空白字符：${CNAME}" >&2
    exit 1
fi

SAFE_CNAME="$(printf '%s' "${CNAME}" | tr -c 'A-Za-z0-9._-' '_' | tr -s '_')"
SAFE_CNAME="${SAFE_CNAME#_}"
SAFE_CNAME="${SAFE_CNAME%_}"
[ -n "${SAFE_CNAME}" ] || { echo "FATAL: 无法从容器名生成合法标识符：${CNAME}" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_DIR="${HOME}/.local/share/applications"
ICON_DIR="${HOME}/.local/share/icons/docker-${SAFE_CNAME}"
LAUNCHER_DIR="${HOME}/.local/share/docker-app-sync/${SAFE_CNAME}"
LOG_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/docker-app-sync"
FOLDER_ID="docker-${SAFE_CNAME}"
CAT_ID="X-Docker-${SAFE_CNAME}"

# ==========================================
# GNOME App Folder（dconf）工具函数
# ==========================================
dconf_folder_children_parse() {
    local raw="$1"
    raw="${raw#@as }"
    raw="${raw#[}"
    raw="${raw%]}"
    printf '%s' "${raw}" | awk -F"'" '{
        for (i = 2; i <= NF; i += 2) {
            if ($i != "") print $i
        }
    }'
}

dconf_folder_children_format() {
    local item out=""
    for item in "$@"; do
        [ -n "${item}" ] || continue
        if [ -z "${out}" ]; then
            out="'${item}'"
        else
            out="${out}, '${item}'"
        fi
    done
    if [ -z "${out}" ]; then
        printf '@as []'
    else
        printf '[%s]' "${out}"
    fi
}

dconf_register_folder() {
    command -v dconf >/dev/null 2>&1 || return 0
    local current item exists=0
    local -a items=()
    current="$(dconf read /org/gnome/desktop/app-folders/folder-children 2>/dev/null || true)"
    while IFS= read -r item; do
        [ -n "${item}" ] || continue
        items+=("${item}")
        [ "${item}" = "${FOLDER_ID}" ] && exists=1
    done < <(dconf_folder_children_parse "${current}")

    if [ "${exists}" = "0" ]; then
        items+=("${FOLDER_ID}")
        dconf write /org/gnome/desktop/app-folders/folder-children "$(dconf_folder_children_format "${items[@]}")"
    fi
    local escaped_name="${CNAME//\'/\\\'}"
    dconf write "/org/gnome/desktop/app-folders/folders/${FOLDER_ID}/name" "'Docker: ${escaped_name}'"
    dconf write "/org/gnome/desktop/app-folders/folders/${FOLDER_ID}/categories" "['${CAT_ID}']"
}

dconf_unregister_folder() {
    command -v dconf >/dev/null 2>&1 || return 0
    local current item changed=0
    local -a items=()
    current="$(dconf read /org/gnome/desktop/app-folders/folder-children 2>/dev/null || true)"
    while IFS= read -r item; do
        [ -n "${item}" ] || continue
        if [ "${item}" = "${FOLDER_ID}" ]; then
            changed=1
            continue
        fi
        items+=("${item}")
    done < <(dconf_folder_children_parse "${current}")

    if [ "${changed}" = "1" ]; then
        dconf write /org/gnome/desktop/app-folders/folder-children "$(dconf_folder_children_format "${items[@]}")"
    fi
    dconf reset -f "/org/gnome/desktop/app-folders/folders/${FOLDER_ID}/" 2>/dev/null || true
}

cleanup_host_entries() {
    if [ -d "${HOST_DIR}" ]; then
        find "${HOST_DIR}" -maxdepth 1 -type f -name "docker-${SAFE_CNAME}-*.desktop" -delete
    fi
    rm -rf "${ICON_DIR}" "${LAUNCHER_DIR}"
    rmdir "${LAUNCHER_DIR%/*}" 2>/dev/null || true
}

if [ "${CLEAN_ONLY}" = "1" ]; then
    cleanup_host_entries
    dconf_unregister_folder
    if command -v update-desktop-database >/dev/null 2>&1 && [ -d "${HOST_DIR}" ]; then
        update-desktop-database "${HOST_DIR}" 2>/dev/null || true
    fi
    echo "已清理容器 ${CNAME} 在宿主机同步的应用菜单项、启动器脚本与图标。"
    exit 0
fi

# ==========================================
# 检查目标容器与运行身份（账号、HOME、DISPLAY、工作目录）
# ==========================================
command -v docker >/dev/null 2>&1 || { echo "FATAL: 未找到 docker 命令" >&2; exit 1; }

if ! docker inspect "${CNAME}" >/dev/null 2>&1; then
    echo "FATAL: 未找到容器：${CNAME}" >&2
    exit 1
fi
if [ "$(docker inspect -f '{{.State.Running}}' "${CNAME}")" != "true" ]; then
    echo "FATAL: 容器 ${CNAME} 未在运行，请先启动容器" >&2
    exit 1
fi

resolve_user_entry() {
    docker exec "${CNAME}" getent passwd "$1" 2>/dev/null | head -n 1 || true
}

passwd_line=""
if [ -n "${TARGET_USER}" ]; then
    passwd_line="$(resolve_user_entry "${TARGET_USER}")"
    [ -n "${passwd_line}" ] || { echo "FATAL: 容器 ${CNAME} 中不存在账号：${TARGET_USER}" >&2; exit 1; }
else
    # 优先使用本项目的预建主账号 development；其他镜像按容器默认 User 或 uid 1000 探测
    passwd_line="$(resolve_user_entry development)"
    if [ -z "${passwd_line}" ]; then
        cfg_user="$(docker inspect -f '{{.Config.User}}' "${CNAME}" 2>/dev/null || true)"
        cfg_user="${cfg_user%%:*}"
        if [ -n "${cfg_user}" ] && [ "${cfg_user}" != "0" ] && [ "${cfg_user}" != "root" ]; then
            passwd_line="$(resolve_user_entry "${cfg_user}")"
        fi
    fi
    if [ -z "${passwd_line}" ]; then
        passwd_line="$(resolve_user_entry 1000)"
    fi
    [ -n "${passwd_line}" ] || { echo "FATAL: 无法自动探测容器 ${CNAME} 的非 root 主账号，请用 -u <账号> 显式指定" >&2; exit 1; }
fi

IFS=: read -r RUN_USER _ RUN_UID RUN_GID _ RUN_HOME _ <<< "${passwd_line}"
if [ -z "${RUN_USER}" ] || [ -z "${RUN_HOME}" ] || [[ "${RUN_HOME}" != /* ]]; then
    echo "FATAL: 容器 ${CNAME} 账号信息异常：${passwd_line}" >&2
    exit 1
fi

if [ -n "${TARGET_DISPLAY}" ]; then
    EFFECTIVE_DISPLAY="${TARGET_DISPLAY}"
else
    EFFECTIVE_DISPLAY="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${CNAME}" 2>/dev/null \
        | awk -F= '$1=="DISPLAY" && $2!=""{print $2; exit}' || true)"
    EFFECTIVE_DISPLAY="${EFFECTIVE_DISPLAY:-${DISPLAY:-:0}}"
fi

if docker exec "${CNAME}" test -d /workspace 2>/dev/null; then
    RUN_WORKDIR="/workspace"
else
    RUN_WORKDIR="${RUN_HOME}"
fi

# ==========================================
# 解析启动清单：按应用追加启动参数、环境变量与启动前命令
# ==========================================
CONF_FILE="${CONF_FILE:-${SCRIPT_DIR}/docker-app-sync.conf}"
[ -f "${CONF_FILE}" ] || { echo "FATAL: 未找到启动清单：${CONF_FILE}" >&2; exit 1; }

conf_sections=()
declare -A conf_head_line=() conf_args=() conf_env=() conf_before=() conf_before_line=() conf_when=()

trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "${s}"
}

conf_fatal() {
    echo "FATAL: 启动清单 ${CONF_FILE} 第 ${conf_lineno} 行：$*" >&2
    exit 1
}

# conf_list <数组名> <换行分隔的多行文本>：把清单里累积的多行值拆成数组，空行忽略
conf_list() {
    local -n _target="$1"
    local _item
    _target=()
    while IFS= read -r _item; do
        [ -n "${_item}" ] || continue
        _target+=("${_item}")
    done <<< "${2}"
}

conf_lineno=0
conf_section=""
while IFS= read -r conf_raw || [ -n "${conf_raw}" ]; do
    conf_lineno=$((conf_lineno + 1))
    conf_line="${conf_raw%$'\r'}"
    conf_trimmed="$(trim "${conf_line}")"
    [ -n "${conf_trimmed}" ] || continue
    [[ "${conf_trimmed}" == '#'* ]] && continue

    if [[ "${conf_trimmed}" == \[* ]]; then
        if [[ ! "${conf_trimmed}" =~ ^\[([A-Za-z0-9][A-Za-z0-9._-]*)\]$ ]]; then
            conf_fatal "节头不合法：${conf_trimmed}（应写成 [应用ID]；应用 ID 即容器内 .desktop 的文件名去掉 .desktop，仅含字母、数字及 . _ -）"
        fi
        conf_section="${BASH_REMATCH[1]}"
        [ -z "${conf_head_line[${conf_section}]+x}" ] || conf_fatal "重复定义节 [${conf_section}]"
        conf_head_line["${conf_section}"]="${conf_lineno}"
        conf_sections+=("${conf_section}")
        continue
    fi
    [ -n "${conf_section}" ] || conf_fatal "设置须写在 [应用ID] 节内：${conf_trimmed}"

    conf_key="$(trim "${conf_trimmed%%=*}")"
    conf_val=""
    if [[ "${conf_trimmed}" == *=* ]]; then
        conf_val="$(trim "${conf_trimmed#*=}")"
    fi
    case "${conf_key}" in
        args)
            [ -z "${conf_args[${conf_section}]+x}" ] || conf_fatal "节 [${conf_section}] 的 args 只能写一行"
            [ -n "${conf_val}" ] || conf_fatal "args 的值不能为空"
            conf_args["${conf_section}"]="${conf_val}"
            ;;
        env)
            [[ "${conf_val}" =~ ^[A-Za-z_][A-Za-z0-9_]*=.+$ ]] || conf_fatal "env 须写成 KEY=VALUE（变量名仅含字母、数字与下划线）：${conf_trimmed}"
            conf_env["${conf_section}"]="${conf_env[${conf_section}]:-}"$'\n'"${conf_val}"
            ;;
        before)
            [ -n "${conf_val}" ] || conf_fatal "before 的值不能为空"
            conf_before["${conf_section}"]="${conf_before[${conf_section}]:-}"$'\n'"${conf_val}"
            conf_before_line["${conf_section}"]="${conf_before_line[${conf_section}]:-}"$'\n'"${conf_lineno}"
            ;;
        when)
            [ -z "${conf_when[${conf_section}]+x}" ] || conf_fatal "节 [${conf_section}] 的 when 只能写一行"
            [ -n "${conf_val}" ] || conf_fatal "when 的值不能为空"
            conf_when["${conf_section}"]="${conf_val}"
            ;;
        *)
            conf_fatal "节 [${conf_section}] 含未知键名：${conf_key}（仅支持 args、env、before、when）"
            ;;
    esac
done < "${CONF_FILE}"

has_before=0
for conf_section in "${conf_sections[@]}"; do
    conf_list _befores "${conf_before[${conf_section}]:-}"
    if [ "${#_befores[@]}" -gt 0 ]; then
        has_before=1
    elif [ -n "${conf_when[${conf_section}]+x}" ]; then
        echo "FATAL: 启动清单 ${CONF_FILE} 第 ${conf_head_line[${conf_section}]} 行的节 [${conf_section}] 写了 when 却没有 before" >&2
        exit 1
    fi
done
if [ "${has_before}" = "1" ] && ! command -v flock >/dev/null 2>&1; then
    echo "FATAL: 宿主机缺少 flock（util-linux），无法串行执行启动前命令" >&2
    exit 1
fi

# 写成单个文件路径的启动前命令，同步时即确认它在容器内存在且可执行
for conf_section in "${conf_sections[@]}"; do
    conf_list _befores "${conf_before[${conf_section}]:-}"
    conf_list _before_lines "${conf_before_line[${conf_section}]:-}"
    for i in "${!_befores[@]}"; do
        if [[ "${_befores[$i]}" =~ ^/[A-Za-z0-9._/+-]+$ ]]; then
            if ! docker exec "${CNAME}" test -f "${_befores[$i]}" 2>/dev/null; then
                echo "FATAL: 启动清单 ${CONF_FILE} 第 ${_before_lines[$i]} 行：容器 ${CNAME} 内不存在 ${_befores[$i]}" >&2
                exit 1
            fi
            if ! docker exec "${CNAME}" test -x "${_befores[$i]}" 2>/dev/null; then
                echo "FATAL: 启动清单 ${CONF_FILE} 第 ${_before_lines[$i]} 行：容器 ${CNAME} 内的 ${_befores[$i]} 不可执行（需要执行权限，或改写成 bash <脚本路径>）" >&2
                exit 1
            fi
        fi
    done
done

# ==========================================
# 收集待同步的 .desktop 列表
# ==========================================
declare -a desktop_entries=()
declare -A seen_entries=()

add_entry() {
    local p="$1"
    [ -n "${p}" ] || return 0
    if [ -z "${seen_entries[${p}]+x}" ]; then
        seen_entries["${p}"]=1
        desktop_entries+=("${p}")
    fi
}

if [ "${INCLUDE_ALL}" = "1" ]; then
    while IFS= read -r p; do
        add_entry "${p}"
    done < <(docker exec "${CNAME}" sh -c '
        for dir in /usr/share/applications /usr/local/share/applications "$1/.local/share/applications"; do
            [ -d "$dir" ] || continue
            for f in "$dir"/*.desktop; do
                [ -f "$f" ] && printf "%s\n" "$f"
            done
        done
    ' _ "${RUN_HOME}" | sort)
else
    # 1) 容器可写层新增的系统桌面项（docker diff 的 A 行），天然过滤镜像预装项
    while IFS= read -r diff_line; do
        case "${diff_line}" in
            "A /usr/share/applications/"*.desktop|"A /usr/local/share/applications/"*.desktop)
                p="${diff_line#A }"
                dir="${p%/*}"
                if [ "${dir}" = "/usr/share/applications" ] || [ "${dir}" = "/usr/local/share/applications" ]; then
                    add_entry "${p}"
                fi
                ;;
        esac
    done < <(docker diff "${CNAME}")

    # 2) 主账号家目录中的用户桌面项（家目录可能来自宿主机绑定挂载，不在 docker diff 覆盖范围内）
    while IFS= read -r p; do
        add_entry "${p}"
    done < <(docker exec "${CNAME}" sh -c '
        dir="$1/.local/share/applications"
        [ -d "$dir" ] || exit 0
        for f in "$dir"/*.desktop; do
            [ -f "$f" ] && printf "%s\n" "$f"
        done
    ' _ "${RUN_HOME}" | sort)
fi

# ==========================================
# 解析 [Desktop Entry]、优选图标并生成宿主机 .desktop
# ==========================================
# 按 Desktop Entry 规范转义参数（含空白或特殊字符时加双引号，% 写作 %%）
desktop_quote_arg() {
    local s="$1"
    if [[ "${s}" =~ ^[A-Za-z0-9._/:=@+-]+$ ]]; then
        printf '%s' "${s}"
    else
        s="${s//\\/\\\\}"
        s="${s//\"/\\\"}"
        s="${s//\`/\\\`}"
        s="${s//\$/\\\$}"
        s="${s//%/%%}"
        printf '"%s"' "${s}"
    fi
}

# 清理源 Exec 中的字段码（%f %F %u %U %d %D %n %N %i %c %k %v %m），保留 %% 与引号结构，
# 并剥离前导 @ 标记。
clean_desktop_exec() {
    awk '{
        line = $0
        sub(/^[[:space:]]+/, "", line)
        sub(/^@/, "", line)
        out = ""
        n = length(line)
        i = 1
        while (i <= n) {
            c = substr(line, i, 1)
            if (c == "\\" && i < n) {
                out = out substr(line, i, 2)
                i += 2
                continue
            }
            if (c == "%" && i < n) {
                nxt = substr(line, i + 1, 1)
                if (nxt == "%") {
                    out = out "%%"
                    i += 2
                    continue
                }
                if (index("fFuUdDnNickvm", nxt) > 0) {
                    i += 2
                    continue
                }
            }
            out = out c
            i++
        }
        gsub(/[[:space:]]+""([[:space:]]|$)/, " ", out)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", out)
        print out
    }'
}

# 在容器内按清晰度优选图标：绝对路径 > SVG > 高分辨率 PNG > 普通 PNG > XPM
# 使用 POSIX awk（兼容容器内默认 mawk，不依赖 gawk 三参数 match 扩展）
resolve_container_icon() {
    local icon="$1"
    [ -n "${icon}" ] && [ "${icon}" != "-" ] || return 0
    docker exec "${CNAME}" sh -c '
        icon="$1"
        run_home="$2"
        if [ "${icon#/}" != "$icon" ]; then
            [ -f "$icon" ] && printf "%s\n" "$icon"
            exit 0
        fi
        set --
        for d in /usr/share/icons /usr/local/share/icons "$run_home/.local/share/icons" /usr/share/pixmaps; do
            [ -d "$d" ] && set -- "$@" "$d"
        done
        [ "$#" -gt 0 ] || exit 0
        find "$@" \( -type f -o -type l \) \( -iname "${icon}.svg" -o -iname "${icon}.png" -o -iname "${icon}.xpm" -o -iname "${icon}" \) 2>/dev/null
    ' _ "${icon}" "${RUN_HOME}" 2>/dev/null | awk '
        {
            p = $0
            lp = tolower(p)
            score = 0
            if (lp ~ /\.svg$/) {
                score = 100000
            } else if (lp ~ /\.png$/) {
                score = 50000
                if (match(lp, /\/[0-9]+x[0-9]+\//)) {
                    sz = substr(lp, RSTART + 1, RLENGTH - 2)
                    sub(/x.*/, "", sz)
                    score += sz + 0
                } else if (lp ~ /\/pixmaps\//) {
                    score += 200
                } else {
                    score += 100
                }
            } else if (lp ~ /\.xpm$/) {
                score = 10000
            } else {
                score = 1000
            }
            if (lp ~ /\/hicolor\//) score += 50
            if (lp ~ /\/apps\//) score += 20
            if (score > best_score) {
                best_score = score
                best = p
            }
        }
        END { if (best != "") print best }
    ' || true
}

# 生成 bash 字符串字面量（双引号形式，非 ASCII 字符保持可读）
bash_literal() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//\$/\\\$}"
    s="${s//\`/\\\`}"
    printf '"%s"' "${s}"
}

# 输出启动器脚本：先在容器内执行启动前命令，全部通过再启动应用。
# 取当前应用的 safe_id、d_name、run_args、launch_befores、launch_when。
emit_launcher() {
    local a
    printf '#!/usr/bin/env bash\n'
    printf '# docker-app-sync.sh 生成：容器 %s 的应用 %s（%s）。重新同步即覆盖本文件。\n' "${CNAME}" "${safe_id}" "${d_name}"
    cat <<'LAUNCHER'
# 先在容器内执行启动前命令，全部通过再启动应用；任一条失败即中止本次启动并提示。
set -euo pipefail

LAUNCHER
    printf 'app=%s\n' "$(bash_literal "${d_name} (${CNAME})")"
    printf 'log=%s\n' "$(bash_literal "${LOG_DIR}/${SAFE_CNAME}-${safe_id}.log")"
    printf 'when_cmd=%s\n' "$(bash_literal "${launch_when}")"
    printf 'exec_args=(\n'
    for a in "${run_args[@]}"; do
        printf '    %q\n' "${a}"
    done
    printf ')\nbefore_cmds=(\n'
    for a in "${launch_befores[@]}"; do
        printf '    %q\n' "${a}"
    done
    printf ')\n\n'
    cat <<'LAUNCHER'
mkdir -p "$(dirname "${log}")"

# 同一应用的启动串行执行：上一次的启动前命令未结束时，这一次等它结束
exec 9>"${log}.lock"
flock 9

# in_container <类别> <命令>：以应用账号在容器内执行命令，输出追加到日志；返回命令的退出码
in_container() {
    local out rc=0
    out="$(docker exec "${exec_args[@]}" bash -c "${2}" 2>&1)" || rc=$?
    {
        printf '===== %s %s =====\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${1}"
        printf '%s\n' "${2}"
        [ -z "${out}" ] || printf '%s\n' "${out}"
        printf '退出码：%s\n\n' "${rc}"
    } >>"${log}"
    return "${rc}"
}

# abort <原因>：中止本次启动；原因写标准错误，宿主机装有 notify-send 时同时弹出桌面提示
abort() {
    echo "${app} 未启动：$1；完整输出见 ${log}" >&2
    if command -v notify-send >/dev/null 2>&1; then
        notify-send -u critical -a "${app}" "${app} 未启动" "$1。完整输出见 ${log}"
    fi
    exit 1
}

skip_before=0
if [ -n "${when_cmd}" ]; then
    rc=0
    in_container "执行条件" "${when_cmd}" || rc=$?
    case "${rc}" in
        0) ;;
        1) skip_before=1 ;;
        *) abort "启动前命令的执行条件出错（退出码 ${rc}）" ;;
    esac
fi

if [ "${skip_before}" = "0" ]; then
    for cmd in "${before_cmds[@]}"; do
        in_container "启动前命令" "${cmd}" || abort "启动前命令失败（退出码 $?）：${cmd}"
    done
fi

exec docker exec -d "${exec_args[@]}" "$@"
LAUNCHER
}

mkdir -p "${HOST_DIR}" "${ICON_DIR}"
cleanup_host_entries
mkdir -p "${ICON_DIR}"

count=0
skipped=0
customized_count=0
declare -A conf_used=()

for entry in "${desktop_entries[@]}"; do
    content="$(docker exec "${CNAME}" cat "${entry}" 2>/dev/null || true)"
    [ -n "${content}" ] || continue

    # 仅解析 [Desktop Entry] 节（遇到下一个 [...] 节立即停止，避免被 [Desktop Action] 节干扰）
    parsed="$(printf '%s\n' "${content}" | awk '
        BEGIN {
            n = split("Type Name GenericName Comment Exec Icon Terminal NoDisplay Hidden StartupWMClass", arr, " ")
            for (i = 1; i <= n; i++) keep[arr[i]] = 1
            in_main = 0
        }
        { sub(/\r$/, "") }
        /^\[Desktop Entry\][[:space:]]*$/ { in_main = 1; next }
        /^\[/ { if (in_main) exit; next }
        !in_main || /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        {
            p = index($0, "=")
            if (p == 0) next
            k = substr($0, 1, p - 1)
            v = substr($0, p + 1)
            if ((k in keep) && !(k in seen)) {
                seen[k] = 1
                printf "%s=%s\n", k, v
            }
        }
    ')"

    d_type="" d_name="" d_generic="" d_comment="" d_exec="" d_icon=""
    d_terminal="" d_nodisplay="" d_hidden="" d_wmclass=""
    while IFS= read -r kv; do
        [ -n "${kv}" ] || continue
        k="${kv%%=*}"
        v="${kv#*=}"
        case "${k}" in
            Type) d_type="${v}" ;;
            Name) d_name="${v}" ;;
            GenericName) d_generic="${v}" ;;
            Comment) d_comment="${v}" ;;
            Exec) d_exec="${v}" ;;
            Icon) d_icon="${v}" ;;
            Terminal) d_terminal="${v,,}" ;;
            NoDisplay) d_nodisplay="${v,,}" ;;
            Hidden) d_hidden="${v,,}" ;;
            StartupWMClass) d_wmclass="${v}" ;;
        esac
    done <<< "${parsed}"

    if [ "${d_type}" != "Application" ] || [ -z "${d_name}" ] || [ -z "${d_exec}" ]; then
        skipped=$((skipped + 1))
        continue
    fi
    if [ "${d_nodisplay}" = "true" ] || [ "${d_hidden}" = "true" ] || [ "${d_terminal}" = "true" ]; then
        skipped=$((skipped + 1))
        continue
    fi

    cleaned_exec="$(printf '%s\n' "${d_exec}" | clean_desktop_exec)"
    if [ -z "${cleaned_exec}" ]; then
        skipped=$((skipped + 1))
        continue
    fi

    # 以源 .desktop 文件名生成唯一安全 ID（避免中文 Name 清洗后碰撞覆盖）
    base_name="$(basename "${entry}" .desktop)"
    safe_id="$(printf '%s' "${base_name}" | tr -c 'A-Za-z0-9._-' '_' | tr -s '_')"
    safe_id="${safe_id#_}"
    safe_id="${safe_id%_}"
    [ -n "${safe_id}" ] || safe_id="app_${count}"

    # 启动清单按应用 ID（.desktop 文件名去掉 .desktop）匹配
    customized=0 launch_args="" launch_when=""
    launch_envs=() launch_befores=()
    if [ -n "${conf_head_line[${base_name}]+x}" ]; then
        customized=1
        conf_used["${base_name}"]=1
        launch_args="${conf_args[${base_name}]:-}"
        launch_when="${conf_when[${base_name}]:-}"
        conf_list launch_envs "${conf_env[${base_name}]:-}"
        conf_list launch_befores "${conf_before[${base_name}]:-}"
    fi

    new_icon="application-x-executable"
    icon_path="$(resolve_container_icon "${d_icon}")"
    if [ -n "${icon_path}" ]; then
        icon_file="$(basename "${icon_path}")"
        ext="${icon_file##*.}"
        if [ "${ext}" = "${icon_file}" ] || [ -z "${ext}" ]; then
            cp_icon="${ICON_DIR}/${safe_id}"
        else
            cp_icon="${ICON_DIR}/${safe_id}.${ext}"
        fi
        if docker exec "${CNAME}" cat "${icon_path}" > "${cp_icon}" 2>/dev/null && [ -s "${cp_icon}" ]; then
            new_icon="${cp_icon}"
        else
            rm -f "${cp_icon}"
        fi
    fi

    # docker exec 的公共参数：账号、环境变量、工作目录与容器名（清单里的环境变量排在 DISPLAY 之前）
    run_args=(-u "${RUN_USER}" -e "HOME=${RUN_HOME}" -e "USER=${RUN_USER}" -e "LOGNAME=${RUN_USER}")
    for kv in "${launch_envs[@]}"; do
        run_args+=(-e "${kv}")
    done
    run_args+=(-e "DISPLAY=${EFFECTIVE_DISPLAY}" -w "${RUN_WORKDIR}" "${CNAME}")

    exec_tail="${cleaned_exec}${launch_args:+ ${launch_args}}"
    if [ "${#launch_befores[@]}" -gt 0 ]; then
        launcher="${LAUNCHER_DIR}/${safe_id}.sh"
        mkdir -p "${LAUNCHER_DIR}"
        emit_launcher > "${launcher}"
        chmod 0755 "${launcher}"
        exec_line="${launcher} ${exec_tail}"
    else
        exec_line="docker exec -d"
        for a in "${run_args[@]}"; do
            exec_line+=" $(desktop_quote_arg "${a}")"
        done
        exec_line+=" ${exec_tail}"
    fi

    out_desktop="${HOST_DIR}/docker-${SAFE_CNAME}-${safe_id}.desktop"
    {
        echo "[Desktop Entry]"
        echo "Type=Application"
        echo "Version=1.0"
        echo "Name=${d_name} (${CNAME})"
        [ -n "${d_generic}" ] && echo "GenericName=${d_generic}"
        [ -n "${d_comment}" ] && echo "Comment=${d_comment}"
        echo "Exec=${exec_line}"
        echo "Icon=${new_icon}"
        echo "Terminal=false"
        [ -n "${d_wmclass}" ] && echo "StartupWMClass=${d_wmclass}"
        echo "Categories=Development;${CAT_ID};"
    } > "${out_desktop}"
    chmod 0644 "${out_desktop}"

    custom_note=""
    if [ "${customized}" = "1" ]; then
        tags=()
        [ -n "${launch_args}" ] && tags+=("追加参数")
        [ "${#launch_envs[@]}" -gt 0 ] && tags+=("注入环境变量")
        [ "${#launch_befores[@]}" -gt 0 ] && tags+=("启动前命令")
        if [ "${#tags[@]}" -gt 0 ]; then
            custom_note="（启动清单：$(IFS='、'; echo "${tags[*]}")）"
        fi
        customized_count=$((customized_count + 1))
    fi
    echo "  + ${d_name} ← ${entry}${custom_note}"
    count=$((count + 1))
done

unused=()
for conf_section in "${conf_sections[@]}"; do
    [ -n "${conf_used[${conf_section}]+x}" ] || unused+=("[${conf_section}]")
done
if [ "${#unused[@]}" -gt 0 ]; then
    echo "提示：启动清单里 ${unused[*]} 没有匹配到本次同步的应用（节名须是容器内 .desktop 的文件名去掉 .desktop）。"
fi

if [ "${count}" -eq 0 ]; then
    rm -rf "${ICON_DIR}" "${LAUNCHER_DIR}"
    dconf_unregister_folder
else
    dconf_register_folder
fi

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "${HOST_DIR}" 2>/dev/null || true
fi

echo "已从容器 ${CNAME} 同步 ${count} 个应用（跳过 ${skipped} 个隐藏/终端/无效项；账号 ${RUN_USER}，HOME=${RUN_HOME}，DISPLAY=${EFFECTIVE_DISPLAY}）。"
if [ "${customized_count}" -gt 0 ]; then
    echo "其中 ${customized_count} 个应用按启动清单 ${CONF_FILE} 追加了启动参数、环境变量或启动前命令。"
fi
if [ "${count}" -gt 0 ]; then
    echo "提示：若点击后无窗口显示，请在宿主机执行 xhost +si:localuser:#${RUN_UID} 放行容器账号。"
fi
