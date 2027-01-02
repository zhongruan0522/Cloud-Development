# ==========================================
# Magpie 多 Agent 统一模型网关 + Web UI（默认关闭，ENABLE_MAGPIE=1 开启）
# 第三波组件：supervisord.conf autostart 恒为 false，ENABLE_MAGPIE=1 时后台
# 任务校验参数、确保数据与缓存目录就绪并经 supervisorctl 运行期拉起（非重资源
# 数据库，走 run_bg 不占数据库并发闸门）。
# 认证：Web UI 无独立用户名，由 MAGPIE_WEB_KEY 保护（须 >=16 位且仅含
# [A-Za-z0-9._~-]）。留空时由 entrypoint.sh 每次启动随机生成并置
# MAGPIE_WEB_KEY_GENERATED=1，带 key 的登录链接以状态行进容器日志；设了固定密钥时
# 状态行只有不带 key 的入口地址。
# 持久化：配置/密钥/路由/用量落 /home/development/.config/magpie，插件 Bun 与模型目录
# 缓存落 /home/development/.cache/magpie（与容器内 Agent 共用主账号家目录，CLI 零配置对齐）。
# 运行中随时可手动拉起：supervisorctl start magpie
# ==========================================
init_and_start_magpie() {
    if [ ! -x /usr/local/bin/magpie ]; then
        log_fatal "未找到 /usr/local/bin/magpie（仅动态层镜像内置 Magpie）"
        return 1
    fi

    if [ -n "${MAGPIE_WEB_KEY:-}" ]; then
        if [ "${#MAGPIE_WEB_KEY}" -lt 16 ]; then
            log_fatal "MAGPIE_WEB_KEY 长度不足 16 位（当前 ${#MAGPIE_WEB_KEY} 位），可用 openssl rand -hex 16 生成"
            return 1
        fi
        case "${MAGPIE_WEB_KEY}" in
            *[!A-Za-z0-9._~-]*)
                log_fatal "MAGPIE_WEB_KEY 仅允许字母、数字及 - . _ ~（可用 openssl rand -hex 16 生成）"
                return 1
                ;;
        esac
    fi

    # 两个目录由 entrypoint 账号段预建并对齐属主，这里只保证存在。
    mkdir -p "${RUN_HOME}/.config/magpie" "${RUN_HOME}/.cache/magpie"

    supervisorctl_start magpie || { log_fatal "Magpie 拉起失败"; return 1; }
    # Web UI 入口状态行：入口地址取 Magpie 本次启动打印的横幅——程序日志里最后一个启动
    # 分隔行之后的 "magpie web on <地址>" 与各 "on the network <地址>" 行（横幅只留入口
    # 地址，密钥不打进程序日志）。链接的规则（对外地址 MAGPIE_PUBLIC_URL、TLS、本机各地
    # 址的枚举）以 Magpie 为准，这里不另拼。带密钥的登录链接经 magpie web link 取；密钥
    # 是随机生成的（MAGPIE_WEB_KEY_GENERATED=1）时以 log_link 原样输出（取不到时退回
    # 入口地址手工拼 ?k=），只写容器 stdout，不落任务日志——容器日志里取得登录链接的
    # 地方；密钥是固定值时去掉查询串只留入口地址，并另打一行登录办法（log_status）。
    local log="${PROGRAM_LOG_DIR}/magpie.log" start line keyed i
    local -a links=()
    for i in $(seq 1 30); do
        start="$(grep -n '^===== [0-9-]\{10\} [0-9:]\{8\} 启动 magpie =====$' "${log}" | tail -n 1 | cut -d: -f1)"
        if [ -z "${start}" ]; then
            log_fatal "程序日志 ${log} 里没有本次启动的分隔行"
            return 1
        fi
        links=()
        while IFS= read -r line; do
            case "${line}" in
                *'magpie web on'*|*'on the network'*)
                    [[ "${line}" =~ (https?://[^[:space:]]+) ]] && links+=("${BASH_REMATCH[1]}")
                    ;;
            esac
        done < <(tail -n +"$((start + 1))" "${log}" | head -n 60)
        [ "${#links[@]}" -gt 0 ] && break
        sleep 0.5
    done
    if [ "${#links[@]}" -eq 0 ]; then
        log_fatal "Magpie 启动后 15 秒内未在程序日志里打印 Web 入口地址（横幅格式可能已变，见 ${log}）"
        return 1
    fi
    keyed=""
    for i in $(seq 1 30); do
        keyed="$(timeout 5 runuser -u development -- env HOME="${RUN_HOME}" /usr/local/bin/magpie web link 2>/dev/null \
            | grep -oE 'https?://[^[:space:]]+' | head -n 1)"
        [ -n "${keyed}" ] && break
        sleep 0.5
    done
    if [ "${MAGPIE_WEB_KEY_GENERATED:-0}" = "1" ]; then
        [ -z "${keyed}" ] && keyed="${links[0]}?k=${MAGPIE_WEB_KEY}"
        log_link "[第三波][Magpie] - Web UI ${keyed}"
    else
        for line in "${links[@]}"; do
            log_status "[第三波][Magpie] - Web UI ${line%%\?*}"
        done
        log_status "[第三波][Magpie] - 登录：在入口地址后加 ?k=<MAGPIE_WEB_KEY>"
    fi
    echo "==> Magpie 就绪：Web UI ${MAGPIE_WEB_ADDR} / 网关 ${MAGPIE_ADDR}"
}
if [ "${ENABLE_MAGPIE:-0}" = "1" ]; then
    run_bg 第三波 "Magpie" magpie-init init_and_start_magpie
fi
