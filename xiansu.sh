#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

readonly INSTALL_PATH="/usr/local/bin/xx"
readonly CONFIG_FILE="/etc/global-limit.conf"
readonly STATE_FILE="/run/global-limit.state"
readonly SERVICE_NAME="global-limit.service"
readonly SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}"

die() {
    echo "错误: $*" >&2
    exit 1
}

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "请使用 root 权限运行此脚本 (例如: sudo bash $0 或 sudo xx)"
    fi
}

check_dependencies() {
    if ! command -v tc >/dev/null 2>&1 || ! command -v ip >/dev/null 2>&1; then
        echo "检测到缺少 iproute2 (tc/ip)，正在尝试安装..."
        apt-get update -qq && apt-get install -y -qq iproute2
    fi
    command -v tc >/dev/null 2>&1 || die "未找到 tc 命令，请先安装 iproute2"
    command -v ip >/dev/null 2>&1 || die "未找到 ip 命令，请先安装 iproute2"
}

has_systemd() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

install_shortcut() {
    local self_path=""
    if [[ -f "$0" ]]; then
        self_path="$(readlink -f "$0" 2>/dev/null || true)"
    fi

    if [[ -n "$self_path" && "$self_path" != "$INSTALL_PATH" ]]; then
        if [[ ! -f "$INSTALL_PATH" ]] || ! cmp -s "$self_path" "$INSTALL_PATH"; then
            install -m 755 "$self_path" "$INSTALL_PATH"
            echo "已安装快捷命令: xx (后续在终端输入 xx 即可呼出交互界面)"
        fi
    fi
}

ensure_service_file() {
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Global Network Bandwidth Limit (Ingress & Egress)
After=network-online.target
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

detect_interfaces() {
    local -A seen=()
    local -a ifaces=()
    local dev

    while IFS= read -r dev; do
        [[ -z "$dev" || "$dev" == "lo" || "$dev" == ifb* ]] && continue
        [[ -d "/sys/class/net/${dev}" ]] || continue
        if [[ -z "${seen[$dev]+x}" ]]; then
            seen["$dev"]=1
            ifaces+=("$dev")
        fi
    done < <(
        {
            ip -4 route show default 2>/dev/null
            ip -6 route show default 2>/dev/null
        } | awk '{for (i=1; i<=NF; i++) if ($i=="dev" && (i+1)<=NF) print $(i+1)}'
    )

    if [[ "${#ifaces[@]}" -eq 0 ]]; then
        for path in /sys/class/net/*; do
            [[ -e "$path" ]] || continue
            dev="$(basename "$path")"
            [[ "$dev" == "lo" || "$dev" == ifb* ]] && continue
            [[ -e "${path}/device" ]] || continue
            local state
            state="$(cat "${path}/operstate" 2>/dev/null || true)"
            if [[ "$state" == "up" || "$state" == "unknown" ]]; then
                ifaces+=("$dev")
            fi
        done
    fi

    if [[ "${#ifaces[@]}" -gt 0 ]]; then
        printf '%s\n' "${ifaces[@]}"
    fi
}

wait_for_interfaces() {
    local max_wait="${1:-15}"
    local i=0
    local out=""
    while (( i < max_wait )); do
        out="$(detect_interfaces)"
        if [[ -n "$out" ]]; then
            printf '%s\n' "$out"
            return 0
        fi
        sleep 1
        ((i += 1))
    done
    return 1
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

apply_qdisc() {
    local dev="$1"
    local rate_tc="$2"
    local direction="$3" # egress | ingress

    tc qdisc del dev "$dev" root 2>/dev/null || true

    local -a cake_args=(bandwidth "$rate_tc" besteffort)
    if [[ "$direction" == "ingress" ]]; then
        cake_args+=(ingress)
    fi

    if tc qdisc replace dev "$dev" root cake "${cake_args[@]}" 2>/dev/null; then
        echo "cake"
        return 0
    fi

    tc qdisc replace dev "$dev" root handle 1: htb default 10
    tc class replace dev "$dev" parent 1: classid 1:1 htb rate "$rate_tc" ceil "$rate_tc" quantum 15000
    tc class replace dev "$dev" parent 1:1 classid 1:10 htb rate "$rate_tc" ceil "$rate_tc" quantum 15000
    tc qdisc replace dev "$dev" parent 1:10 handle 10: fq_codel 2>/dev/null || true
    echo "htb+fq_codel"
}

clear_limits() {
    local -A iface_seen=()
    local -a ifaces=()
    local iface ifb _engine

    if [[ -f "$STATE_FILE" ]]; then
        while IFS=' ' read -r iface ifb _engine; do
            [[ -z "$iface" ]] && continue
            if [[ -z "${iface_seen[$iface]+x}" ]]; then
                iface_seen["$iface"]=1
                ifaces+=("$iface")
            fi
        done < "$STATE_FILE"
    fi

    while IFS= read -r iface; do
        [[ -z "$iface" ]] && continue
        if [[ -z "${iface_seen[$iface]+x}" ]]; then
            iface_seen["$iface"]=1
            ifaces+=("$iface")
        fi
    done < <(detect_interfaces)

    for iface in "${ifaces[@]}"; do
        if [[ -d "/sys/class/net/${iface}" ]]; then
            tc qdisc del dev "$iface" ingress 2>/dev/null || true
            tc qdisc del dev "$iface" clsact 2>/dev/null || true
            tc qdisc del dev "$iface" root 2>/dev/null || true
        fi
    done

    for path in /sys/class/net/ifb_gl*; do
        [[ -e "$path" ]] || continue
        ifb="$(basename "$path")"
        tc qdisc del dev "$ifb" root 2>/dev/null || true
        ip link set dev "$ifb" down 2>/dev/null || true
        ip link del dev "$ifb" 2>/dev/null || true
    done

    rm -f "$STATE_FILE"
}

read_config() {
    RATE_TC=""
    RATE_DISPLAY=""
    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$CONFIG_FILE"
    fi
}

apply_limits() {
    local rate_tc="${1:-}"
    local wait_secs="${2:-1}"

    if [[ -z "$rate_tc" ]]; then
        read_config
        rate_tc="${RATE_TC:-}"
    fi

    if [[ -z "$rate_tc" ]]; then
        clear_limits
        return 0
    fi

    load_modules
    clear_limits

    local -a ifaces=()
    mapfile -t ifaces < <(wait_for_interfaces "$wait_secs" || true)
    if [[ "${#ifaces[@]}" -eq 0 ]]; then
        die "未检测到可用外网网卡"
    fi

    local idx=0
    local iface ifb mtu engine
    : > "$STATE_FILE"

    for iface in "${ifaces[@]}"; do
        ifb="ifb_gl${idx}"
        idx=$((idx + 1))

        mtu="$(cat "/sys/class/net/${iface}/mtu" 2>/dev/null || echo 1500)"

        ip link del dev "$ifb" 2>/dev/null || true
        if ! ip link add name "$ifb" type ifb 2>/dev/null; then
            clear_limits
            die "创建 IFB 设备 (${ifb}) 失败，请确认当前内核支持 ifb 模块"
        fi
        ip link set dev "$ifb" mtu "$mtu" up

        # 出方向限速
        if ! engine="$(apply_qdisc "$iface" "$rate_tc" "egress")"; then
            clear_limits
            die "网卡 ${iface} 出方向限速配置失败"
        fi

        # 入方向重定向至 IFB 并限速
        tc qdisc add dev "$iface" handle ffff: ingress
        if ! tc filter add dev "$iface" parent ffff: protocol all prio 1 matchall action mirred egress redirect dev "$ifb" 2>/dev/null; then
            if ! tc filter add dev "$iface" parent ffff: protocol all prio 1 u32 match u32 0 0 action mirred egress redirect dev "$ifb" 2>/dev/null; then
                clear_limits
                die "网卡 ${iface} 入方向重定向至 ${ifb} 失败，请确认内核支持 act_mirred"
            fi
        fi

        if ! apply_qdisc "$ifb" "$rate_tc" "ingress" >/dev/null; then
            clear_limits
            die "网卡 ${iface} 入方向限速配置失败"
        fi
        echo "${iface} ${ifb} ${engine}" >> "$STATE_FILE"
    done
}

parse_rate_input() {
    local raw="$1"
    # 去除首尾空白
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]*}"}"
    local lower="${raw,,}"

    if [[ "$lower" == "0" ]]; then
        PARSED_TC="0"
        PARSED_DISPLAY="0"
        return 0
    fi

    if [[ ! "$lower" =~ ^([0-9]+(\.[0-9]+)?)[[:space:]]*(k|kb|kbit|kbps|m|mb|mbit|mbps|g|gb|gbit|gbps)?$ ]]; then
        return 1
    fi

    local num="${BASH_REMATCH[1]}"
    local unit="${BASH_REMATCH[3]}"
    local kbit

    case "$unit" in
        k|kb|kbit|kbps)
            kbit="$(LC_ALL=C awk -v n="$num" 'BEGIN { printf "%.0f", n }')"
            PARSED_DISPLAY="${num} Kbps"
            ;;
        ""|m|mb|mbit|mbps)
            kbit="$(LC_ALL=C awk -v n="$num" 'BEGIN { printf "%.0f", n * 1000 }')"
            PARSED_DISPLAY="${num} Mbps"
            ;;
        g|gb|gbit|gbps)
            kbit="$(LC_ALL=C awk -v n="$num" 'BEGIN { printf "%.0f", n * 1000000 }')"
            PARSED_DISPLAY="${num} Gbps"
            ;;
        *)
            return 1
            ;;
    esac

    if [[ -z "$kbit" || "$kbit" -lt 1 ]]; then
        return 1
    fi

    if (( kbit % 1000 == 0 )); then
        PARSED_TC="$((kbit / 1000))mbit"
    else
        PARSED_TC="${kbit}kbit"
    fi
    return 0
}

get_live_rate() {
    local dev="$1"
    [[ -d "/sys/class/net/${dev}" ]] || { echo "未生效"; return 0; }

    local qdisc_out rate
    qdisc_out="$(tc qdisc show dev "$dev" 2>/dev/null || true)"

    if grep -q 'qdisc cake ' <<< "$qdisc_out"; then
        rate="$(awk '$2=="cake" {for (i=1; i<=NF; i++) if ($i=="bandwidth") {print $(i+1); exit}}' <<< "$qdisc_out")"
        [[ -n "$rate" ]] && { echo "${rate} (cake)"; return 0; }
    fi

    if grep -q 'qdisc htb ' <<< "$qdisc_out"; then
        rate="$(tc class show dev "$dev" 2>/dev/null | awk '$2=="htb" && $3=="1:10" {for (i=1; i<=NF; i++) if ($i=="rate") {print $(i+1); exit}}')"
        [[ -n "$rate" ]] && { echo "${rate} (htb+fq_codel)"; return 0; }
    fi

    echo "未限速"
}

show_current_limit() {
    read_config
    echo ""
    echo "---------- 当前限速状态 ----------"
    if [[ -n "${RATE_TC:-}" ]]; then
        echo "配置限速: ${RATE_DISPLAY:-$RATE_TC} (入/出相同)"
    else
        echo "配置限速: 未开启限速"
    fi

    if has_systemd; then
        local boot_state
        boot_state="$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || echo "disabled")"
        echo "开机保留: ${boot_state}"
    else
        echo "开机保留: 未检测到 systemd"
    fi

    if [[ -f "$STATE_FILE" ]] && [[ -s "$STATE_FILE" ]]; then
        echo "生效详情:"
        local iface ifb _engine eg ig
        while IFS=' ' read -r iface ifb _engine; do
            [[ -z "$iface" ]] && continue
            eg="$(get_live_rate "$iface")"
            ig="$(get_live_rate "$ifb")"
            echo "  网卡 ${iface} -> 出方向: ${eg} | 入方向: ${ig}"
        done < "$STATE_FILE"
    else
        local -a ifaces=()
        mapfile -t ifaces < <(detect_interfaces)
        if [[ "${#ifaces[@]}" -gt 0 ]]; then
            echo "网卡状态:"
            local iface eg
            for iface in "${ifaces[@]}"; do
                eg="$(get_live_rate "$iface")"
                echo "  网卡 ${iface} -> 出方向: ${eg} | 入方向: 未限速"
            done
        fi
    fi
    echo "----------------------------------"
}

action_set_limit() {
    echo ""
    echo "请输入全局限速数值 (默认单位 Mbps，支持 k/m/g 后缀，如 100、50m、500k、1g)"
    echo "输入 0 可取消全局限速"
    local input=""
    read -r -p "限速数值: " input || return 0

    if ! parse_rate_input "$input"; then
        echo "输入无效，请输入正数 (如 100、50.5、500k、1g) 或 0。"
        return 0
    fi

    if [[ "$PARSED_TC" == "0" ]]; then
        rm -f "$CONFIG_FILE"
        if has_systemd && [[ -f "$SERVICE_FILE" ]]; then
            systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
        fi
        clear_limits
        echo "已取消全局限速并关闭开机自启。"
        return 0
    fi

    apply_limits "$PARSED_TC" 3

    cat > "$CONFIG_FILE" <<EOF
RATE_TC="${PARSED_TC}"
RATE_DISPLAY="${PARSED_DISPLAY}"
EOF

    if has_systemd && [[ -x "$INSTALL_PATH" ]]; then
        ensure_service_file
        systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
        systemctl restart "$SERVICE_NAME"
    fi

    echo "全局限速已生效: 入/出均为 ${PARSED_DISPLAY} (${PARSED_TC})，重启后自动保留。"
}

action_uninstall() {
    echo ""
    echo "此操作将清除所有限速规则与 IFB 设备，关闭并移除开机服务，同时删除以下文件:"
    echo "  - ${CONFIG_FILE}"
    echo "  - ${STATE_FILE}"
    echo "  - ${SERVICE_FILE}"
    echo "  - ${INSTALL_PATH}"

    local confirm=""
    read -r -p "确认删除全部相关文件与操作? [y/N]: " confirm || return 0
    if [[ "${confirm,,}" != "y" ]]; then
        echo "已取消。"
        return 0
    fi

    if has_systemd; then
        systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
    fi

    clear_limits
    rm -f "$CONFIG_FILE" "$STATE_FILE" "$SERVICE_FILE" "$INSTALL_PATH"

    if has_systemd; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl reset-failed "$SERVICE_NAME" >/dev/null 2>&1 || true
    fi

    echo "已清除全部限速操作并删除所有相关文件。"

    local self_path=""
    if [[ -f "$0" ]]; then
        self_path="$(readlink -f "$0" 2>/dev/null || true)"
    fi
    if [[ -n "$self_path" && "$self_path" != "$INSTALL_PATH" && -f "$self_path" ]]; then
        echo "提示: 当前运行的原始脚本文件仍位于 ${self_path}，如需删除请手动执行: rm -f \"${self_path}\""
    fi
    exit 0
}

interactive_menu() {
    while true; do
        read_config
        echo ""
        echo "========== Debian 12 全局限速 =========="
        if [[ -n "${RATE_TC:-}" ]]; then
            echo "当前限速: ${RATE_DISPLAY:-$RATE_TC} (入/出相同)"
        else
            echo "当前限速: 未开启"
        fi
        echo "----------------------------------------"
        echo "1. 设置全局限速数值 (输入 0 取消限速)"
        echo "2. 查看当前限速数值"
        echo "3. 删除全部相关文件与操作"
        echo "0. 退出"
        echo "========================================"

        local choice=""
        read -r -p "请选择 [0-3]: " choice || exit 0
        case "$choice" in
            1) action_set_limit ;;
            2) show_current_limit ;;
            3) action_uninstall ;;
            0) exit 0 ;;
            *) echo "无效选项，请输入 0、1、2 或 3。" ;;
        esac
    done
}

main() {
    require_root
    check_dependencies

    case "${1:-}" in
        --apply)
            apply_limits "" 15
            ;;
        --clear)
            clear_limits
            ;;
        "")
            install_shortcut
            interactive_menu
            ;;
        *)
            die "未知参数: $1"
            ;;
    esac
}

main "$@"
