#!/usr/bin/env bash
# GLOBAL_LIMIT_ETH0_DEBIAN12
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

readonly SCRIPT_MARKER="GLOBAL_LIMIT_ETH0_DEBIAN12"
readonly IFACE="eth0"
readonly IFB_DEV="ifb_eth0"
readonly INSTALL_PATH="/usr/local/bin/xx"
readonly CONFIG_FILE="/etc/global-limit.conf"
readonly SERVICE_NAME="global-limit.service"
readonly SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}"

SELF_PATH=""
if [[ -f "$0" ]]; then
    SELF_PATH="$(readlink -f "$0" 2>/dev/null || true)"
fi

die() {
    echo "错误: $*" >&2
    exit 1
}

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        if [[ -z "${1:-}" && -t 0 ]] && command -v sudo >/dev/null 2>&1 && [[ -n "$SELF_PATH" ]]; then
            exec sudo bash "$SELF_PATH"
        fi
        die "请使用 root 权限运行此脚本"
    fi
}

check_dependencies() {
    local auto_install="${1:-0}"
    if ! command -v tc >/dev/null 2>&1 || ! command -v ip >/dev/null 2>&1; then
        if [[ "$auto_install" == "1" ]]; then
            echo "正在安装依赖 iproute2..."
            DEBIAN_FRONTEND=noninteractive apt-get update -qq &&
                DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iproute2
        fi
    fi
    command -v tc >/dev/null 2>&1 || die "未找到 tc 命令，请安装 iproute2"
    command -v ip >/dev/null 2>&1 || die "未找到 ip 命令，请安装 iproute2"
}

has_systemd() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

is_our_script() {
    local target="$1"
    [[ -n "$target" && -f "$target" && ! -L "$target" ]] && grep -Fq "$SCRIPT_MARKER" "$target" 2>/dev/null
}

read_config() {
    CFG_RATE_MBPS=""
    CFG_RATE_KBIT=""
    CFG_ORIGIN_SCRIPT=""
    [[ -f "$CONFIG_FILE" ]] || return 0

    local key val
    while IFS='=' read -r key val || [[ -n "$key" ]]; do
        case "$key" in
            RATE_MBPS) CFG_RATE_MBPS="$val" ;;
            RATE_KBIT) CFG_RATE_KBIT="$val" ;;
            ORIGIN_SCRIPT) CFG_ORIGIN_SCRIPT="$val" ;;
        esac
    done < "$CONFIG_FILE"
}

write_config() {
    local rate_mbps="$1"
    local rate_kbit="$2"
    local origin_script="$3"

    if [[ "$origin_script" == *$'\n'* || "$origin_script" == *$'\r'* ]]; then
        origin_script=""
    fi

    umask 022
    cat > "$CONFIG_FILE" <<EOF
RATE_MBPS=${rate_mbps}
RATE_KBIT=${rate_kbit}
ORIGIN_SCRIPT=${origin_script}
EOF
}

install_shortcut() {
    local quiet="${1:-0}"
    if [[ -n "$SELF_PATH" && "$SELF_PATH" != "$INSTALL_PATH" ]]; then
        if [[ -e "$INSTALL_PATH" || -L "$INSTALL_PATH" ]] && ! is_our_script "$INSTALL_PATH"; then
            die "快捷命令路径 ${INSTALL_PATH} 已被其他文件占用，为避免覆盖原有命令已中止"
        fi
        if [[ ! -f "$INSTALL_PATH" ]] || ! cmp -s "$SELF_PATH" "$INSTALL_PATH"; then
            install -m 755 "$SELF_PATH" "$INSTALL_PATH"
            if [[ "$quiet" != "1" ]]; then
                echo "已安装快捷命令: xx (在终端输入 xx 即可呼出交互界面)"
            fi
        fi
        read_config
        if [[ "$CFG_ORIGIN_SCRIPT" != "$SELF_PATH" ]]; then
            write_config "$CFG_RATE_MBPS" "$CFG_RATE_KBIT" "$SELF_PATH"
        fi
    fi
}

ensure_service_file() {
    umask 022
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Global Bandwidth Limit on ${IFACE} (Ingress & Egress)
After=network-pre.target network.target network-online.target networking.service systemd-networkd.service NetworkManager.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${INSTALL_PATH} --apply
ExecStop=${INSTALL_PATH} --clear

[Install]
WantedBy=multi-user.target
EOF
    if has_systemd; then
        systemctl daemon-reload
    fi
}

wait_for_eth0() {
    local max_wait="${1:-15}"
    local wait_up="${2:-0}"
    local i=0
    while (( i < max_wait )); do
        if [[ -d "/sys/class/net/${IFACE}" ]]; then
            break
        fi
        sleep 1
        i=$((i + 1))
    done
    [[ -d "/sys/class/net/${IFACE}" ]] || return 1

    if [[ "$wait_up" == "1" ]]; then
        local up_wait=0
        local state=""
        while (( up_wait < 10 )); do
            state="$(cat "/sys/class/net/${IFACE}/operstate" 2>/dev/null || true)"
            if [[ "$state" == "up" ]]; then
                break
            fi
            sleep 1
            up_wait=$((up_wait + 1))
        done
    fi
    return 0
}

load_modules() {
    modprobe ifb numifbs=0 2>/dev/null || modprobe ifb 2>/dev/null || true
    modprobe sch_ingress 2>/dev/null || true
    modprobe act_mirred 2>/dev/null || true
    modprobe cls_matchall 2>/dev/null || true
    modprobe cls_u32 2>/dev/null || true
    modprobe sch_cake 2>/dev/null || true
    modprobe sch_htb 2>/dev/null || true
    modprobe sch_fq_codel 2>/dev/null || true
}

compute_htb_burst() {
    local kbit="$1"
    LC_ALL=C awk -v k="$kbit" 'BEGIN {
        b = int((k * 1000 / 8) / 100)
        if (b < 65536) b = 65536
        if (b > 16777216) b = 16777216
        printf "%db", b
    }'
}

has_ingress_redirect() {
    [[ -d "/sys/class/net/${IFB_DEV}" ]] &&
        tc filter show dev "$IFACE" parent ffff: 2>/dev/null | grep -Fq " ${IFB_DEV})"
}

apply_qdisc() {
    local dev="$1"
    local rate_kbit="$2"
    local direction="$3"
    local mtu="${4:-1500}"
    local rate_tc="${rate_kbit}kbit"

    local -a cake_args=(bandwidth "$rate_tc" besteffort)
    if [[ "$direction" == "ingress" ]]; then
        cake_args+=(ingress)
    fi

    if tc qdisc replace dev "$dev" root handle 1: cake "${cake_args[@]}" 2>/dev/null; then
        return 0
    fi

    tc qdisc del dev "$dev" root 2>/dev/null || true
    if tc qdisc add dev "$dev" root handle 1: cake "${cake_args[@]}" 2>/dev/null; then
        return 0
    fi

    local burst_bytes quantum
    burst_bytes="$(compute_htb_burst "$rate_kbit")"
    quantum="$mtu"
    if [[ ! "$quantum" =~ ^[0-9]+$ ]] || (( quantum < 1514 )); then
        quantum=1514
    elif (( quantum > 60000 )); then
        quantum=60000
    fi

    if tc qdisc add dev "$dev" root handle 1: htb default 10 2>/dev/null &&
       tc class add dev "$dev" parent 1: classid 1:1 htb rate "$rate_tc" ceil "$rate_tc" burst "$burst_bytes" cburst "$burst_bytes" quantum "$quantum" 2>/dev/null &&
       tc class add dev "$dev" parent 1:1 classid 1:10 htb rate "$rate_tc" ceil "$rate_tc" burst "$burst_bytes" cburst "$burst_bytes" quantum "$quantum" 2>/dev/null; then
        tc qdisc add dev "$dev" parent 1:10 handle 10: fq_codel 2>/dev/null || true
        return 0
    fi

    tc qdisc del dev "$dev" root 2>/dev/null || true
    return 1
}

clear_limits() {
    if ! command -v tc >/dev/null 2>&1 || ! command -v ip >/dev/null 2>&1; then
        return 0
    fi

    if [[ -d "/sys/class/net/${IFACE}" ]]; then
        tc qdisc del dev "$IFACE" ingress 2>/dev/null || true
        tc qdisc del dev "$IFACE" clsact 2>/dev/null || true
        tc qdisc del dev "$IFACE" root 2>/dev/null || true
    fi

    if [[ -d "/sys/class/net/${IFB_DEV}" ]]; then
        tc qdisc del dev "$IFB_DEV" root 2>/dev/null || true
        ip link set dev "$IFB_DEV" down 2>/dev/null || true
        ip link del dev "$IFB_DEV" 2>/dev/null || true
    fi
}

apply_limits() {
    local rate_kbit="${1:-}"
    local wait_secs="${2:-1}"
    local wait_up="${3:-0}"

    if [[ -z "$rate_kbit" ]]; then
        read_config
        rate_kbit="${CFG_RATE_KBIT:-}"
    fi

    if [[ -z "$rate_kbit" ]]; then
        clear_limits
        return 0
    fi

    if [[ ! "$rate_kbit" =~ ^[0-9]+$ ]] || (( rate_kbit < 1 )); then
        echo "错误: 无效的限速配置参数 (${rate_kbit})" >&2
        return 1
    fi

    if ! wait_for_eth0 "$wait_secs" "$wait_up"; then
        echo "错误: 未检测到网卡 ${IFACE}" >&2
        return 1
    fi

    load_modules

    local mtu
    mtu="$(cat "/sys/class/net/${IFACE}/mtu" 2>/dev/null || echo 1500)"
    [[ "$mtu" =~ ^[0-9]+$ ]] || mtu=1500

    if [[ ! -d "/sys/class/net/${IFB_DEV}" ]]; then
        if ! ip link add name "$IFB_DEV" type ifb 2>/dev/null; then
            echo "错误: 创建虚拟设备 ${IFB_DEV} 失败，请确认内核支持 ifb 模块" >&2
            return 1
        fi
    fi
    if ! ip link set dev "$IFB_DEV" mtu "$mtu" up; then
        clear_limits
        echo "错误: 启动虚拟设备 ${IFB_DEV} 失败" >&2
        return 1
    fi

    # 1. 入方向限速 (先配置 ifb_eth0 root，确保重定向后首包即受限)
    if ! apply_qdisc "$IFB_DEV" "$rate_kbit" "ingress" "$mtu"; then
        clear_limits
        echo "错误: ${IFACE} 入方向限速配置失败" >&2
        return 1
    fi

    # 2. 入方向重定向至 IFB (已存在则复用，避免拆建丢包)
    if ! has_ingress_redirect; then
        tc qdisc del dev "$IFACE" ingress 2>/dev/null || true
        tc qdisc del dev "$IFACE" clsact 2>/dev/null || true
        if ! tc qdisc add dev "$IFACE" handle ffff: ingress 2>/dev/null; then
            clear_limits
            echo "错误: ${IFACE} 开启 ingress 队列失败，请确认内核支持 sch_ingress 模块" >&2
            return 1
        fi

        if ! tc filter add dev "$IFACE" parent ffff: protocol all prio 1 matchall action mirred egress redirect dev "$IFB_DEV" 2>/dev/null; then
            if ! tc filter add dev "$IFACE" parent ffff: protocol all prio 1 u32 match u32 0 0 action mirred egress redirect dev "$IFB_DEV" 2>/dev/null; then
                clear_limits
                echo "错误: ${IFACE} 入方向重定向至 ${IFB_DEV} 失败，请确认内核支持 act_mirred 模块" >&2
                return 1
            fi
        fi
    fi

    # 3. 出方向限速 (eth0 root)
    if ! apply_qdisc "$IFACE" "$rate_kbit" "egress" "$mtu"; then
        clear_limits
        echo "错误: ${IFACE} 出方向限速配置失败" >&2
        return 1
    fi

    return 0
}

parse_rate_mbps() {
    local raw="$1"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]*}"}"
    local lower="${raw,,}"

    if [[ ! "$lower" =~ ^([0-9]+(\.[0-9]+)?)[[:space:]]*(mbps)?$ ]]; then
        return 1
    fi

    local num="${BASH_REMATCH[1]}"
    local parsed
    parsed="$(LC_ALL=C awk -v n="$num" 'BEGIN {
        val = n + 0
        if (val <= 0 || val > 1000000) exit 1
        kbit = int(val * 1000 + 0.5)
        if (kbit < 1) exit 1
        disp = sprintf("%.3f", kbit / 1000)
        sub(/0+$/, "", disp)
        sub(/\.$/, "", disp)
        printf "%s %d\n", disp, kbit
    }')" || return 1

    PARSED_MBPS="${parsed%% *}"
    PARSED_KBIT="${parsed#* }"
    return 0
}

format_tc_rate_to_mbps() {
    local raw_rate="$1"
    LC_ALL=C awk -v s="$raw_rate" 'BEGIN {
        if (s ~ /^[0-9]+(\.[0-9]+)?(bit|Kbit|kbit|Mbit|mbit|Gbit|gbit|Tbit|tbit)$/) {
            val = s; sub(/[A-Za-z]+$/, "", val); val += 0
            unit = s; sub(/^[0-9.]+/, "", unit); unit = tolower(unit)
            if (unit == "bit")       mbps = val / 1000000
            else if (unit == "kbit") mbps = val / 1000
            else if (unit == "mbit") mbps = val
            else if (unit == "gbit") mbps = val * 1000
            else if (unit == "tbit") mbps = val * 1000000
            disp = sprintf("%.3f", mbps)
            sub(/0+$/, "", disp)
            sub(/\.$/, "", disp)
            printf "%s Mbps\n", disp
        } else {
            printf "%s\n", s
        }
    }'
}

get_live_rate_mbps() {
    local dev="$1"
    [[ -d "/sys/class/net/${dev}" ]] || { echo "未生效"; return 0; }

    local qdisc_out raw_rate
    qdisc_out="$(tc qdisc show dev "$dev" 2>/dev/null || true)"

    if grep -q 'qdisc cake ' <<< "$qdisc_out"; then
        raw_rate="$(awk '$2=="cake" {for (i=1; i<=NF; i++) if ($i=="bandwidth") {print $(i+1); exit}}' <<< "$qdisc_out")"
        if [[ -n "$raw_rate" ]]; then
            format_tc_rate_to_mbps "$raw_rate"
            return 0
        fi
    fi

    if grep -q 'qdisc htb ' <<< "$qdisc_out"; then
        local class_out
        class_out="$(tc class show dev "$dev" 2>/dev/null || true)"
        raw_rate="$(awk '$2=="htb" && $3=="1:10" {for (i=1; i<=NF; i++) if ($i=="rate") {print $(i+1); exit}}' <<< "$class_out")"
        if [[ -n "$raw_rate" ]]; then
            format_tc_rate_to_mbps "$raw_rate"
            return 0
        fi
    fi

    echo "未限速"
}

get_live_summary() {
    if [[ ! -d "/sys/class/net/${IFACE}" ]]; then
        echo "网卡 ${IFACE} 不存在"
        return 0
    fi
    local eg_rate ig_rate
    eg_rate="$(get_live_rate_mbps "$IFACE")"
    if has_ingress_redirect; then
        ig_rate="$(get_live_rate_mbps "$IFB_DEV")"
    else
        ig_rate="未限速"
    fi

    if [[ "$eg_rate" == "$ig_rate" ]]; then
        if [[ "$eg_rate" == "未限速" ]]; then
            echo "未限速"
        else
            echo "${eg_rate} (入/出相同，已生效)"
        fi
    else
        echo "出向 ${eg_rate} / 入向 ${ig_rate}"
    fi
}

show_current_limit() {
    read_config
    echo ""
    echo "---------- 当前限速状态 (${IFACE}) ----------"
    if [[ -n "$CFG_RATE_MBPS" ]]; then
        echo "配置限速: ${CFG_RATE_MBPS} Mbps (入/出相同)"
    else
        echo "配置限速: 未设置"
    fi

    if [[ ! -d "/sys/class/net/${IFACE}" ]]; then
        echo "实时生效: 网卡 ${IFACE} 不存在"
    else
        local eg_rate ig_rate
        eg_rate="$(get_live_rate_mbps "$IFACE")"
        if has_ingress_redirect; then
            ig_rate="$(get_live_rate_mbps "$IFB_DEV")"
        else
            ig_rate="未限速"
        fi
        echo "出向生效: ${eg_rate}"
        echo "入向生效: ${ig_rate}"
    fi

    if has_systemd; then
        if systemctl is-enabled "$SERVICE_NAME" >/dev/null 2>&1; then
            echo "重启保留: 已启用"
        else
            echo "重启保留: 未启用"
        fi
    else
        echo "重启保留: 未检测到 systemd"
    fi
    echo "--------------------------------------------"
}

action_set_limit() {
    echo ""
    local input=""
    read -r -p "请输入全局限速数值 (单位: Mbps): " input || return 0

    if ! parse_rate_mbps "$input"; then
        echo "输入无效，请输入大于 0 的数值 (单位: Mbps，例如 100 或 20.5)。"
        return 0
    fi

    if ! apply_limits "$PARSED_KBIT" 3 0; then
        return 0
    fi

    read_config
    local origin="${CFG_ORIGIN_SCRIPT}"
    if [[ -z "$origin" && -n "$SELF_PATH" && "$SELF_PATH" != "$INSTALL_PATH" ]]; then
        origin="$SELF_PATH"
    fi
    write_config "$PARSED_MBPS" "$PARSED_KBIT" "$origin"

    local persist_ok=0
    if has_systemd; then
        install_shortcut 1
        if [[ -x "$INSTALL_PATH" ]]; then
            if ensure_service_file && systemctl enable "$SERVICE_NAME" >/dev/null 2>&1; then
                if systemctl is-active --quiet "$SERVICE_NAME" || systemctl start "$SERVICE_NAME" >/dev/null 2>&1; then
                    persist_ok=1
                fi
            fi
        fi
    fi

    if [[ "$persist_ok" == "1" ]]; then
        echo "已设置 ${IFACE} 全局入/出限速: ${PARSED_MBPS} Mbps (重启后自动保留)。"
    else
        echo "已设置 ${IFACE} 全局入/出限速: ${PARSED_MBPS} Mbps。"
        echo "警告: 开机自启服务配置失败或系统无 systemd，重启后可能不会自动恢复。" >&2
    fi
}

action_uninstall() {
    read_config

    local service_wants="/etc/systemd/system/multi-user.target.wants/${SERVICE_NAME}"
    local -a files_to_remove=()
    if [[ -e "$CONFIG_FILE" || -L "$CONFIG_FILE" ]]; then
        files_to_remove+=("$CONFIG_FILE")
    fi
    if [[ -e "$SERVICE_FILE" || -L "$SERVICE_FILE" ]]; then
        files_to_remove+=("$SERVICE_FILE")
    fi
    if [[ -L "$service_wants" ]]; then
        files_to_remove+=("$service_wants")
    fi
    if is_our_script "$INSTALL_PATH" || [[ -L "$INSTALL_PATH" && ! -e "$INSTALL_PATH" ]]; then
        files_to_remove+=("$INSTALL_PATH")
    fi

    local origin_to_remove=""
    if [[ -n "$CFG_ORIGIN_SCRIPT" && "$CFG_ORIGIN_SCRIPT" != "$INSTALL_PATH" ]] && is_our_script "$CFG_ORIGIN_SCRIPT"; then
        origin_to_remove="$CFG_ORIGIN_SCRIPT"
        files_to_remove+=("$origin_to_remove")
    fi
    if [[ -n "$SELF_PATH" && "$SELF_PATH" != "$INSTALL_PATH" && "$SELF_PATH" != "$origin_to_remove" ]] && is_our_script "$SELF_PATH"; then
        files_to_remove+=("$SELF_PATH")
    fi

    echo ""
    echo "将清除 ${IFACE} 全部限速规则、移除开机自启服务，并删除相关文件:"
    if (( ${#files_to_remove[@]} > 0 )); then
        local f
        for f in "${files_to_remove[@]}"; do
            echo "  - ${f}"
        done
    else
        echo "  (无残留文件)"
    fi

    local confirm=""
    read -r -p "确认删除全部相关文件与操作? [y/N]: " confirm || return 0
    confirm="${confirm//[[:space:]]/}"
    if [[ "${confirm,,}" != "y" ]]; then
        echo "已取消。"
        return 0
    fi

    if has_systemd; then
        systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
    fi

    clear_limits

    if has_systemd; then
        rm -f "$SERVICE_FILE" "$service_wants"
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl reset-failed "$SERVICE_NAME" >/dev/null 2>&1 || true
    fi

    echo "已清除全部限速操作并删除所有相关文件。"
    {
        rm -f "$CONFIG_FILE" "$SERVICE_FILE" "$service_wants"
        if (( ${#files_to_remove[@]} > 0 )); then
            rm -f "${files_to_remove[@]}"
        fi
        exit 0
    }
}

interactive_menu() {
    while true; do
        read_config
        local live_summary
        live_summary="$(get_live_summary)"
        echo ""
        echo "======== Debian 12 全局限速 (${IFACE}) ========"
        echo "当前状态: ${live_summary}"
        if [[ -n "$CFG_RATE_MBPS" && "$live_summary" == "未限速" ]]; then
            echo "已存配置: ${CFG_RATE_MBPS} Mbps (当前未生效)"
        fi
        echo "--------------------------------------------"
        echo "1. 设置全局限速数值"
        echo "2. 查看当前限速数值"
        echo "3. 删除全部相关文件与操作"
        echo "0. 退出"
        echo "============================================"

        local choice=""
        read -r -p "请选择 [0-3]: " choice || exit 0
        choice="${choice//[[:space:]]/}"
        case "$choice" in
            1) action_set_limit ;;
            2) show_current_limit ;;
            3) action_uninstall ;;
            0) exit 0 ;;
            *) echo "无效选项，请输入 0-3。" ;;
        esac
    done
}

main() {
    require_root "$@"

    case "${1:-}" in
        --apply)
            check_dependencies 0
            apply_limits "" 30 1 || exit 1
            ;;
        --clear)
            clear_limits
            ;;
        "")
            check_dependencies 1
            install_shortcut 0
            interactive_menu
            ;;
        *)
            die "未知参数: $1"
            ;;
    esac
}

main "$@"
