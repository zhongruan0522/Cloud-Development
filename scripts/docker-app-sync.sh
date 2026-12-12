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
      --clean             清理该容器在宿主机生成的 .desktop、图标与 GNOME 应用文件夹
  -h, --help              显示此帮助并退出
EOF
}

CNAME=""
TARGET_USER=""
TARGET_DISPLAY=""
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

HOST_DIR="${HOME}/.local/share/applications"
ICON_DIR="${HOME}/.local/share/icons/docker-${SAFE_CNAME}"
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
    rm -rf "${ICON_DIR}"
}

if [ "${CLEAN_ONLY}" = "1" ]; then
    cleanup_host_entries
    dconf_unregister_folder
    if command -v update-desktop-database >/dev/null 2>&1 && [ -d "${HOST_DIR}" ]; then
        update-desktop-database "${HOST_DIR}" 2>/dev/null || true
    fi
    echo "已清理容器 ${CNAME} 在宿主机同步的应用菜单项与图标。"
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

mkdir -p "${HOST_DIR}" "${ICON_DIR}"
cleanup_host_entries
mkdir -p "${ICON_DIR}"

count=0
skipped=0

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

    exec_prefix="docker exec -d"
    exec_prefix+=" -u $(desktop_quote_arg "${RUN_USER}")"
    exec_prefix+=" -e $(desktop_quote_arg "HOME=${RUN_HOME}")"
    exec_prefix+=" -e $(desktop_quote_arg "USER=${RUN_USER}")"
    exec_prefix+=" -e $(desktop_quote_arg "LOGNAME=${RUN_USER}")"
    exec_prefix+=" -e $(desktop_quote_arg "DISPLAY=${EFFECTIVE_DISPLAY}")"
    exec_prefix+=" -w $(desktop_quote_arg "${RUN_WORKDIR}")"
    exec_prefix+=" $(desktop_quote_arg "${CNAME}")"

    out_desktop="${HOST_DIR}/docker-${SAFE_CNAME}-${safe_id}.desktop"
    {
        echo "[Desktop Entry]"
        echo "Type=Application"
        echo "Version=1.0"
        echo "Name=${d_name} (${CNAME})"
        [ -n "${d_generic}" ] && echo "GenericName=${d_generic}"
        [ -n "${d_comment}" ] && echo "Comment=${d_comment}"
        echo "Exec=${exec_prefix} ${cleaned_exec}"
        echo "Icon=${new_icon}"
        echo "Terminal=false"
        [ -n "${d_wmclass}" ] && echo "StartupWMClass=${d_wmclass}"
        echo "Categories=Development;${CAT_ID};"
    } > "${out_desktop}"
    chmod 0644 "${out_desktop}"

    echo "  + ${d_name} ← ${entry}"
    count=$((count + 1))
done

if [ "${count}" -eq 0 ]; then
    rm -rf "${ICON_DIR}"
    dconf_unregister_folder
else
    dconf_register_folder
fi

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "${HOST_DIR}" 2>/dev/null || true
fi

echo "已从容器 ${CNAME} 同步 ${count} 个应用（跳过 ${skipped} 个隐藏/终端/无效项；账号 ${RUN_USER}，HOME=${RUN_HOME}，DISPLAY=${EFFECTIVE_DISPLAY}）。"
if [ "${count}" -gt 0 ]; then
    echo "提示：若点击后无窗口显示，请在宿主机执行 xhost +si:localuser:#${RUN_UID} 放行容器账号。"
fi
