#!/usr/bin/env bash
# snell-v6-manager-script
# Snell v6 (v6.0.0) 部署与管理脚本
# 目标环境: Debian 12, 单网卡 eth0, systemd 托管 + 开机自启
# 参考文档:
#   - https://kb.nssurge.com/surge-knowledge-base/release-notes/snell
#   - https://nssurge.com/blog/snell-v6/
#   - https://wiki.metacubex.one/en/config/proxies/snell/

set -euo pipefail

readonly SNELL_VERSION="6.0.0"
readonly SNELL_BIN="/usr/local/bin/snell-server"
readonly SNELL_CONF_DIR="/etc/snell"
readonly SNELL_CONF="/etc/snell/snell-server.conf"
readonly SNELL_SERVICE_NAME="snell-server.service"
readonly SNELL_SERVICE_FILE="/etc/systemd/system/${SNELL_SERVICE_NAME}"
readonly SNELL_USER="snell"
readonly NET_IFACE="eth0"
readonly SHORTCUT_BIN="/usr/local/bin/s"
readonly SCRIPT_MARKER="# snell-v6-manager-script"

TMP_DIR=""
cleanup() {
  if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

# 颜色定义（非 TTY 时自动禁用）
if [[ -t 1 ]]; then
  C_RED='\033[0;31m'
  C_GREEN='\033[0;32m'
  C_YELLOW='\033[0;33m'
  C_CYAN='\033[0;36m'
  C_BOLD='\033[1m'
  C_RESET='\033[0m'
else
  C_RED='' C_GREEN='' C_YELLOW='' C_CYAN='' C_BOLD='' C_RESET=''
fi

info()  { printf "%b[INFO]%b %s\n" "${C_CYAN}" "${C_RESET}" "$*"; }
ok()    { printf "%b[OK]%b %s\n" "${C_GREEN}" "${C_RESET}" "$*"; }
warn()  { printf "%b[WARN]%b %s\n" "${C_YELLOW}" "${C_RESET}" "$*"; }
err()   { printf "%b[ERROR]%b %s\n" "${C_RED}" "${C_RESET}" "$*" >&2; }

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    err "请使用 root 权限运行此脚本（例如: sudo bash $0 或 sudo s）"
    exit 1
  fi
}

install_shortcut() {
  local src="${BASH_SOURCE[0]:-}"
  if [[ -z "${src}" || ! -f "${src}" || ! -r "${src}" ]]; then
    warn "当前以非文件方式运行，跳过快捷命令 ${SHORTCUT_BIN} 注册。"
    return 0
  fi

  local src_real dst_real=""
  src_real="$(readlink -f "${src}" 2>/dev/null || echo "${src}")"
  if [[ -e "${SHORTCUT_BIN}" || -L "${SHORTCUT_BIN}" ]]; then
    dst_real="$(readlink -f "${SHORTCUT_BIN}" 2>/dev/null || echo "${SHORTCUT_BIN}")"
  fi

  # 已从快捷命令自身启动
  if [[ "${src_real}" == "${dst_real}" ]]; then
    return 0
  fi

  if [[ -e "${SHORTCUT_BIN}" || -L "${SHORTCUT_BIN}" ]]; then
    if [[ -f "${SHORTCUT_BIN}" ]] && cmp -s "${src_real}" "${SHORTCUT_BIN}" 2>/dev/null; then
      return 0
    fi
    if [[ -f "${SHORTCUT_BIN}" ]] && grep -qF "${SCRIPT_MARKER}" "${SHORTCUT_BIN}" 2>/dev/null; then
      install -m 0755 -o root -g root "${src_real}" "${SHORTCUT_BIN}"
      ok "已更新快捷命令: ${SHORTCUT_BIN}（任意目录输入 s 即可呼出交互界面）"
      return 0
    fi
    warn "检测到 ${SHORTCUT_BIN} 已存在且非本脚本创建，跳过自动覆盖。"
    local ans
    read -r -p "是否将其覆盖为 Snell v6 快捷命令 s? [y/N]: " ans
    if [[ ! "${ans}" =~ ^[Yy]$ ]]; then
      return 0
    fi
  else
    local existing=""
    existing="$(command -v s 2>/dev/null || true)"
    if [[ -n "${existing}" && "${existing}" != "${SHORTCUT_BIN}" ]]; then
      warn "检测到系统中已存在同名命令 s (${existing})。"
      local ans
      read -r -p "是否仍安装快捷命令 ${SHORTCUT_BIN}? [y/N]: " ans
      if [[ ! "${ans}" =~ ^[Yy]$ ]]; then
        return 0
      fi
    fi
  fi

  install -d -m 0755 /usr/local/bin
  install -m 0755 -o root -g root "${src_real}" "${SHORTCUT_BIN}"
  ok "已注册快捷命令: ${SHORTCUT_BIN}（之后在终端输入 s 即可呼出交互界面）"
}

check_environment() {
  if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
    err "未检测到运行中的 systemd，本脚本依赖 systemd 实现稳定托管与开机自启。"
    exit 1
  fi

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    if [[ "${ID:-}" != "debian" || "${VERSION_ID:-}" != "12" ]]; then
      warn "当前系统为 ${PRETTY_NAME:-unknown}，本脚本针对 Debian 12 优化，仍将继续运行。"
    fi
  fi

  if ! ip link show dev "${NET_IFACE}" >/dev/null 2>&1; then
    warn "未检测到指定网卡 ${NET_IFACE}，IP 检测将回退至公网探测。"
  fi
}

detect_arch() {
  local machine
  machine="$(uname -m)"
  case "${machine}" in
    x86_64|amd64)   echo "amd64" ;;
    aarch64|arm64)  echo "aarch64" ;;
    i386|i686)      echo "i386" ;;
    *)
      err "不支持的 CPU 架构: ${machine}（Snell v${SNELL_VERSION} 官方 Linux 仅提供 amd64 / aarch64 / i386）"
      return 1
      ;;
  esac
}

ensure_dependencies() {
  local missing=()
  command -v curl  >/dev/null 2>&1 || missing+=(curl)
  command -v unzip >/dev/null 2>&1 || missing+=(unzip)
  command -v ss    >/dev/null 2>&1 || missing+=(iproute2)
  [[ -e /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)

  if (( ${#missing[@]} > 0 )); then
    info "安装缺失依赖: ${missing[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${missing[@]}"
  fi
}

ensure_snell_user() {
  if ! id -u "${SNELL_USER}" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "${SNELL_USER}"
    info "已创建低权限系统用户: ${SNELL_USER}"
  fi
}

install_snell_binary() {
  local arch url current_ver
  arch="$(detect_arch)"
  url="https://dl.nssurge.com/snell/snell-server-v${SNELL_VERSION}-linux-${arch}.zip"

  if [[ -x "${SNELL_BIN}" ]]; then
    current_ver="$("${SNELL_BIN}" -v 2>&1 || true)"
    if [[ "${current_ver}" == *"v${SNELL_VERSION}"* ]]; then
      ok "已安装目标版本二进制: ${current_ver}"
      local reinstall
      read -r -p "是否重新下载覆盖 snell-server v${SNELL_VERSION}? [y/N]: " reinstall
      if [[ ! "${reinstall}" =~ ^[Yy]$ ]]; then
        return 0
      fi
    else
      info "检测到现有版本 (${current_ver:-unknown})，将更新至 v${SNELL_VERSION}"
    fi
  fi

  TMP_DIR="$(mktemp -d)"
  info "正在下载官方二进制: ${url}"
  curl -fsSL --retry 3 --connect-timeout 15 -o "${TMP_DIR}/snell.zip" "${url}"

  unzip -qo "${TMP_DIR}/snell.zip" -d "${TMP_DIR}"
  if [[ ! -f "${TMP_DIR}/snell-server" ]]; then
    err "压缩包中未找到 snell-server 二进制文件。"
    return 1
  fi

  chmod 0755 "${TMP_DIR}/snell-server"
  local new_ver
  if ! new_ver="$("${TMP_DIR}/snell-server" -v 2>&1)"; then
    err "下载的 snell-server 二进制无法执行，请检查系统架构与 glibc 兼容性。"
    return 1
  fi

  # 若服务运行中，先停止再原子替换二进制
  if systemctl is-active --quiet "${SNELL_SERVICE_NAME}" 2>/dev/null; then
    systemctl stop "${SNELL_SERVICE_NAME}"
  fi

  install -m 0755 -o root -g root "${TMP_DIR}/snell-server" "${SNELL_BIN}"
  rm -rf "${TMP_DIR}"
  TMP_DIR=""
  ok "已安装 ${new_ver} -> ${SNELL_BIN}"
}

# 判断 IPv4 是否为内网/保留地址
is_private_ipv4() {
  local ip="$1"
  [[ "${ip}" =~ ^10\. ]] && return 0
  [[ "${ip}" =~ ^127\. ]] && return 0
  [[ "${ip}" =~ ^169\.254\. ]] && return 0
  [[ "${ip}" =~ ^192\.168\. ]] && return 0
  [[ "${ip}" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] && return 0
  [[ "${ip}" =~ ^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\. ]] && return 0
  return 1
}

is_valid_ipv4() {
  local ip="$1"
  [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS='.'
  local -a octets
  read -r -a octets <<< "${ip}"
  local o
  for o in "${octets[@]}"; do
    (( 10#${o} >= 0 && 10#${o} <= 255 )) || return 1
  done
  return 0
}

detect_public_ipv4() {
  local iface_ip="" ip=""
  if ip link show dev "${NET_IFACE}" >/dev/null 2>&1; then
    iface_ip="$(ip -4 -o addr show dev "${NET_IFACE}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
    if [[ -n "${iface_ip}" ]] && is_valid_ipv4 "${iface_ip}" && ! is_private_ipv4 "${iface_ip}"; then
      echo "${iface_ip}"
      return 0
    fi
  fi

  local curl_iface=()
  if ip link show dev "${NET_IFACE}" >/dev/null 2>&1; then
    curl_iface=(--interface "${NET_IFACE}")
  fi

  local ep
  for ep in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
    ip="$(curl -4fsS "${curl_iface[@]}" --max-time 4 "${ep}" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -n "${ip}" ]] && is_valid_ipv4 "${ip}"; then
      echo "${ip}"
      return 0
    fi
  done

  # 回退至网卡本地 IP（即便为私网地址）
  if [[ -n "${iface_ip}" ]]; then
    echo "${iface_ip}"
    return 0
  fi
  return 1
}

detect_public_ipv6() {
  local ipv6=""
  if ip link show dev "${NET_IFACE}" >/dev/null 2>&1; then
    ipv6="$(ip -6 -o addr show dev "${NET_IFACE}" scope global -temporary 2>/dev/null \
      | awk '{print $4}' | cut -d/ -f1 \
      | grep -Eiv '^(fc|fd|fe80:)' | head -n1 || true)"
  fi
  if [[ -n "${ipv6}" ]]; then
    echo "${ipv6}"
    return 0
  fi
  return 1
}

ipv6_socket_available() {
  [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]] || return 1
  [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" == "0" ]] || return 1
  if [[ -r "/proc/sys/net/ipv6/conf/${NET_IFACE}/disable_ipv6" ]]; then
    [[ "$(cat "/proc/sys/net/ipv6/conf/${NET_IFACE}/disable_ipv6")" == "0" ]] || return 1
  fi
  return 0
}

is_port_in_use_by_other() {
  local port="$1"
  local listeners
  listeners="$(ss -Htlpn "sport = :${port}" 2>/dev/null || true)"
  [[ -z "${listeners}" ]] && return 1
  # 如果仅被当前 snell-server 占用，允许重新配置时复用同端口
  if grep -qv '"snell-server"' <<< "${listeners}"; then
    return 0
  fi
  return 1
}

generate_random_port() {
  local port attempt
  for attempt in $(seq 1 50); do
    port="$(shuf -i 10000-60000 -n 1)"
    if ! is_port_in_use_by_other "${port}"; then
      echo "${port}"
      return 0
    fi
  done
  echo "44046"
}

generate_psk() {
  # 生成 32 位高随机性字母数字 PSK（官方推荐 32 位，无 INI/Surge/YAML 特殊字符）
  local raw="" psk=""
  if command -v openssl >/dev/null 2>&1; then
    raw="$(openssl rand -base64 64 | tr -dc 'A-Za-z0-9' || true)"
    psk="${raw:0:32}"
  fi
  if (( ${#psk} < 32 )); then
    raw="$(dd if=/dev/urandom bs=512 count=1 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9' || true)"
    psk="${raw:0:32}"
  fi
  echo "${psk}"
}

# 解析 /etc/snell/snell-server.conf 到全局变量 CFG_*
CFG_LISTEN=""
CFG_PORT=""
CFG_PSK=""
CFG_MODE="default"
CFG_DNS=""
CFG_DNS_IP_PREF="default"

load_current_config() {
  CFG_LISTEN=""
  CFG_PORT=""
  CFG_PSK=""
  CFG_MODE="default"
  CFG_DNS=""
  CFG_DNS_IP_PREF="default"

  if [[ ! -f "${SNELL_CONF}" ]]; then
    return 1
  fi

  local line key val
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line//$'\r'/}"
    # 去除首尾空白
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "${line}" || "${line}" == \#* || "${line}" == \;* || "${line}" == \[* ]] && continue
    [[ "${line}" != *=* ]] && continue

    key="${line%%=*}"
    val="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"

    case "${key}" in
      listen)             CFG_LISTEN="${val}" ;;
      psk)                CFG_PSK="${val}" ;;
      mode)               CFG_MODE="${val}" ;;
      dns)                CFG_DNS="${val}" ;;
      dns-ip-preference)  CFG_DNS_IP_PREF="${val}" ;;
    esac
  done < "${SNELL_CONF}"

  if [[ -n "${CFG_LISTEN}" ]]; then
    local first_addr="${CFG_LISTEN%%,*}"
    first_addr="${first_addr//[[:space:]]/}"
    CFG_PORT="${first_addr##*:}"
  fi

  [[ -n "${CFG_PORT}" && -n "${CFG_PSK}" ]]
}

write_systemd_service() {
  cat > "${SNELL_SERVICE_FILE}" <<EOF
[Unit]
Description=Snell Server v${SNELL_VERSION}
Documentation=https://kb.nssurge.com/surge-knowledge-base/release-notes/snell
After=network-online.target nss-lookup.target
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
User=${SNELL_USER}
Group=${SNELL_USER}
ExecStart=${SNELL_BIN} -c ${SNELL_CONF}
Restart=on-failure
RestartSec=3s
LimitNOFILE=65536
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "${SNELL_SERVICE_FILE}"
  systemctl daemon-reload
}

prompt_ufw_allow() {
  local port="$1"
  if command -v ufw >/dev/null 2>&1; then
    local ufw_status
    ufw_status="$(ufw status 2>/dev/null | head -n1 || true)"
    if [[ "${ufw_status}" == *"Status: active"* ]]; then
      local ans
      warn "检测到 UFW 防火墙已启用，Snell v6 需要放行 TCP 端口 ${port}（v6 已移除 QUIC，无需开放 UDP）。"
      read -r -p "是否立即执行 ufw allow ${port}/tcp? [y/N]: " ans
      if [[ "${ans}" =~ ^[Yy]$ ]]; then
        ufw allow "${port}/tcp" comment "snell-v6"
        ok "已放行 TCP 端口 ${port}"
      fi
    fi
  else
    info "如系统或云厂商安全组启用了防火墙，请放行 TCP 端口 ${port}（Snell v6 的 UDP 经由 TCP 转发，无需放行 UDP）。"
  fi
}

# ============================================================
# 功能 1: 生成 Snell v6 配置（安装 + 配置 + systemd 自启）
# ============================================================
action_generate_config() {
  echo ""
  printf "%b=== 1. 生成 Snell v%s 配置 ===%b\n" "${C_BOLD}" "${SNELL_VERSION}" "${C_RESET}"

  if [[ -f "${SNELL_CONF}" ]]; then
    warn "检测到现有配置文件: ${SNELL_CONF}"
    local overwrite
    read -r -p "继续将覆盖现有配置并重启服务，是否继续? [y/N]: " overwrite
    if [[ ! "${overwrite}" =~ ^[Yy]$ ]]; then
      info "已取消。"
      return 0
    fi
  fi

  ensure_dependencies
  ensure_snell_user
  install_shortcut
  install_snell_binary

  # 1) 监听协议栈选择
  local listen_stack="ipv4"
  if ipv6_socket_available; then
    local detected_v6=""
    detected_v6="$(detect_public_ipv6 || true)"
    echo ""
    echo "选择监听协议栈:"
    echo "  1) 仅 IPv4 (0.0.0.0:<port>)"
    if [[ -n "${detected_v6}" ]]; then
      echo "  2) IPv4 + IPv6 双栈 (0.0.0.0:<port>,[::]:<port>) [检测到 ${NET_IFACE} 公网 IPv6: ${detected_v6}]"
    else
      echo "  2) IPv4 + IPv6 双栈 (0.0.0.0:<port>,[::]:<port>)"
    fi
    local stack_choice
    read -r -p "请选择 [1-2，默认 1]: " stack_choice
    case "${stack_choice:-1}" in
      1) listen_stack="ipv4" ;;
      2) listen_stack="dual" ;;
      *) warn "无效选项，使用默认: 仅 IPv4"; listen_stack="ipv4" ;;
    esac
  else
    info "系统未启用 IPv6，将使用仅 IPv4 监听 (0.0.0.0:<port>)。"
  fi

  # 2) 监听端口
  local default_port port
  default_port="$(generate_random_port)"
  while true; do
    read -r -p "监听端口 [1-65535，默认 ${default_port}]: " port
    port="${port:-${default_port}}"
    if [[ ! "${port}" =~ ^[0-9]+$ ]] || (( 10#${port} < 1 || 10#${port} > 65535 )); then
      err "端口必须是 1 到 65535 之间的整数。"
      continue
    fi
    port="$((10#${port}))"
    if is_port_in_use_by_other "${port}"; then
      err "TCP 端口 ${port} 已被其他进程占用，请更换端口。"
      continue
    fi
    break
  done

  local listen_addr
  if [[ "${listen_stack}" == "dual" ]]; then
    listen_addr="0.0.0.0:${port},[::]:${port}"
  else
    listen_addr="0.0.0.0:${port}"
  fi

  # 3) PSK
  local default_psk psk
  default_psk="$(generate_psk)"
  while true; do
    read -r -p "预共享密钥 PSK [12-255 字符，默认自动生成 32 位随机密钥]: " psk
    psk="${psk:-${default_psk}}"
    if (( ${#psk} < 12 || ${#psk} > 255 )); then
      err "Snell v6 要求 PSK 长度在 12 到 255 字节之间（当前 ${#psk}）。"
      continue
    fi
    if [[ "${psk}" =~ [[:space:],] ]]; then
      err "为兼容 Surge/Mihomo 配置语法，PSK 不能包含空白字符或英文逗号。"
      continue
    fi
    break
  done

  # 4) 传输模式 (mode)
  echo ""
  echo "选择 Snell v6 传输模式 (客户端 mode 必须与服务端一致):"
  echo "  1) default     - 默认模式：AES 加密 + PSK 派生动态流量特征（推荐）"
  echo "  2) unshaped    - 关闭流量塑形，仅 AES 加密（吞吐约提升 10%）"
  echo "  3) unsafe-raw  - 明文转发（无加密无混淆，仅限可信内网/安全隧道）"
  local mode_choice mode
  read -r -p "请选择 [1-3，默认 1]: " mode_choice
  case "${mode_choice:-1}" in
    1) mode="default" ;;
    2) mode="unshaped" ;;
    3) mode="unsafe-raw" ;;
    *) warn "无效选项，使用默认: default"; mode="default" ;;
  esac

  # 5) dns-ip-preference
  echo ""
  echo "选择服务端出站 DNS IP 偏好 (dns-ip-preference):"
  echo "  1) default     - 跟随系统默认（推荐）"
  echo "  2) prefer-ipv4 - 优先 IPv4"
  echo "  3) prefer-ipv6 - 优先 IPv6"
  echo "  4) ipv4-only   - 仅 IPv4"
  echo "  5) ipv6-only   - 仅 IPv6"
  local pref_choice dns_pref
  read -r -p "请选择 [1-5，默认 1]: " pref_choice
  case "${pref_choice:-1}" in
    1) dns_pref="default" ;;
    2) dns_pref="prefer-ipv4" ;;
    3) dns_pref="prefer-ipv6" ;;
    4) dns_pref="ipv4-only" ;;
    5) dns_pref="ipv6-only" ;;
    *) warn "无效选项，使用默认: default"; dns_pref="default" ;;
  esac

  # 6) 自定义 DNS（可选）
  local custom_dns
  read -r -p "自定义 DNS 服务器（可选，逗号分隔如 1.1.1.1,8.8.8.8，留空使用系统 DNS）: " custom_dns
  custom_dns="${custom_dns//[[:space:]]/}"

  # 写入配置文件（最小权限 0640 root:snell）
  install -d -m 0750 -o root -g "${SNELL_USER}" "${SNELL_CONF_DIR}"
  local tmp_conf
  tmp_conf="$(mktemp "${SNELL_CONF_DIR}/.snell-server.conf.XXXXXX")"
  {
    echo "[snell-server]"
    echo "listen = ${listen_addr}"
    echo "psk = ${psk}"
    echo "mode = ${mode}"
    echo "dns-ip-preference = ${dns_pref}"
    if [[ -n "${custom_dns}" ]]; then
      echo "dns = ${custom_dns}"
    fi
  } > "${tmp_conf}"
  chown root:"${SNELL_USER}" "${tmp_conf}"
  chmod 0640 "${tmp_conf}"
  mv -f "${tmp_conf}" "${SNELL_CONF}"

  # 写入并启用 systemd 服务（开机自启 + 故障自拉起）
  write_systemd_service
  systemctl enable "${SNELL_SERVICE_NAME}" >/dev/null
  systemctl restart "${SNELL_SERVICE_NAME}"

  sleep 1
  if systemctl is-active --quiet "${SNELL_SERVICE_NAME}"; then
    ok "Snell v${SNELL_VERSION} 服务已启动并配置为 reboot 后自动启动！"
    echo ""
    echo "  配置文件: ${SNELL_CONF}"
    echo "  监听地址: ${listen_addr}"
    echo "  PSK 密钥: ${psk}"
    echo "  传输模式: ${mode}"
    echo "  DNS 偏好: ${dns_pref}"
    [[ -n "${custom_dns}" ]] && echo "  自定义DNS: ${custom_dns}"
    echo "  自启状态: $(systemctl is-enabled "${SNELL_SERVICE_NAME}" 2>/dev/null || echo unknown)"
    echo ""
    prompt_ufw_allow "${port}"
  else
    err "Snell 服务启动失败！最近日志如下:"
    journalctl -u "${SNELL_SERVICE_NAME}" -n 25 --no-pager || true
    return 1
  fi
}

# ============================================================
# 功能 2: 查看当前 Snell 配置
# ============================================================
action_view_config() {
  echo ""
  printf "%b=== 2. 当前 Snell v6 状态与配置 ===%b\n" "${C_BOLD}" "${C_RESET}"

  if ! load_current_config; then
    warn "未检测到有效 Snell 配置文件 (${SNELL_CONF})，请先执行“1. 生成 snell 配置”。"
    return 0
  fi

  local bin_ver="未安装"
  if [[ -x "${SNELL_BIN}" ]]; then
    bin_ver="$("${SNELL_BIN}" -v 2>&1 || echo "未知")"
  fi

  local active_state enabled_state main_pid pub_v4 pub_v6
  active_state="$(systemctl is-active "${SNELL_SERVICE_NAME}" 2>/dev/null || true)"
  enabled_state="$(systemctl is-enabled "${SNELL_SERVICE_NAME}" 2>/dev/null || true)"
  main_pid="$(systemctl show -p MainPID --value "${SNELL_SERVICE_NAME}" 2>/dev/null || echo "0")"
  pub_v4="$(detect_public_ipv4 || echo "未检测到")"
  pub_v6="$(detect_public_ipv6 || echo "未检测到")"

  echo "二进制版本   : ${bin_ver}"
  echo "服务运行状态 : ${active_state:-unknown} (PID: ${main_pid})"
  echo "开机自启状态 : ${enabled_state:-unknown}"
  echo "网卡 ${NET_IFACE} IPv4: ${pub_v4}"
  echo "网卡 ${NET_IFACE} IPv6: ${pub_v6}"
  echo "--------------------------------------------"
  echo "监听地址     : ${CFG_LISTEN}"
  echo "服务端口     : ${CFG_PORT}"
  echo "PSK 密钥     : ${CFG_PSK}"
  echo "传输模式     : ${CFG_MODE}"
  echo "DNS IP 偏好  : ${CFG_DNS_IP_PREF}"
  [[ -n "${CFG_DNS}" ]] && echo "自定义 DNS   : ${CFG_DNS}"

  echo ""
  echo "--- 原始配置文件 (${SNELL_CONF}) ---"
  cat "${SNELL_CONF}"

  echo ""
  echo "--- 端口实际监听状态 ---"
  ss -Htlpn "sport = :${CFG_PORT}" 2>/dev/null || echo "(未检测到监听套接字)"

  echo ""
  echo "--- 最近服务日志 (journalctl) ---"
  journalctl -u "${SNELL_SERVICE_NAME}" -n 6 --no-pager 2>/dev/null || echo "(无日志)"
}

# 辅助：获取用于客户端导出的服务器地址与节点名
prompt_client_endpoint() {
  local default_name default_server pub_v4 pub_v6
  default_name="Snell-v6-$(hostname -s 2>/dev/null || echo node)"
  pub_v4="$(detect_public_ipv4 || true)"
  pub_v6="$(detect_public_ipv6 || true)"
  default_server="${pub_v4:-${pub_v6:-YOUR_SERVER_IP}}"

  if [[ -n "${pub_v4}" || -n "${pub_v6}" ]]; then
    info "自动检测到 ${NET_IFACE} 地址 -> IPv4: ${pub_v4:-无} | IPv6: ${pub_v6:-无}"
  fi

  read -r -p "节点名称 [默认 ${default_name}]: " EXPORT_NAME
  EXPORT_NAME="${EXPORT_NAME:-${default_name}}"

  read -r -p "服务器地址（IP 或域名）[默认 ${default_server}]: " EXPORT_SERVER
  EXPORT_SERVER="${EXPORT_SERVER:-${default_server}}"
}

# ============================================================
# 功能 3: 生成 Surge 版本的 Snell 配置
# ============================================================
action_export_surge() {
  echo ""
  printf "%b=== 3. 生成 Surge 版本 Snell v6 配置 ===%b\n" "${C_BOLD}" "${C_RESET}"

  if ! load_current_config; then
    warn "未检测到有效 Snell 配置文件 (${SNELL_CONF})，请先执行“1. 生成 snell 配置”。"
    return 0
  fi

  local EXPORT_NAME="" EXPORT_SERVER=""
  prompt_client_endpoint

  local reuse_ans reuse_val="true"
  read -r -p "是否启用连接复用 reuse=true? [Y/n]: " reuse_ans
  if [[ "${reuse_ans}" =~ ^[Nn]$ ]]; then
    reuse_val="false"
  fi

  local tfo_ans tfo_part=""
  read -r -p "是否启用 TCP Fast Open (tfo=true，公网环境不建议开启)? [y/N]: " tfo_ans
  if [[ "${tfo_ans}" =~ ^[Yy]$ ]]; then
    tfo_part=", tfo=true"
  fi

  # Surge 中名称不能含等号或逗号，做提示但不强改
  local surge_line
  surge_line="${EXPORT_NAME} = snell, ${EXPORT_SERVER}, ${CFG_PORT}, psk=${CFG_PSK}, version=6, mode=${CFG_MODE}, reuse=${reuse_val}${tfo_part}"

  echo ""
  ok "请将以下内容直接复制到 Surge 配置文件的 [Proxy] 段下:"
  echo "------------------------------------------------------------------------"
  echo "[Proxy]"
  echo "${surge_line}"
  echo "------------------------------------------------------------------------"
  info "说明: Snell v6 需 Surge 支持 v6 的版本；v6 已内置 PSK 派生流量特征，无需配置 obfs。"
}

# YAML 双引号转义
yaml_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  echo "${s}"
}

# ============================================================
# 功能 4: 生成 Mihomo 版本的 Snell 配置
# ============================================================
action_export_mihomo() {
  echo ""
  printf "%b=== 4. 生成 Mihomo 版本 Snell v6 配置 ===%b\n" "${C_BOLD}" "${C_RESET}"

  if ! load_current_config; then
    warn "未检测到有效 Snell 配置文件 (${SNELL_CONF})，请先执行“1. 生成 snell 配置”。"
    return 0
  fi

  local EXPORT_NAME="" EXPORT_SERVER=""
  prompt_client_endpoint

  local udp_ans udp_val="true"
  read -r -p "是否启用 UDP 转发 (udp: true)? [Y/n]: " udp_ans
  if [[ "${udp_ans}" =~ ^[Nn]$ ]]; then
    udp_val="false"
  fi

  local reuse_ans reuse_val="false"
  read -r -p "是否启用连接复用 (reuse: true，mihomo 默认为 false)? [y/N]: " reuse_ans
  if [[ "${reuse_ans}" =~ ^[Yy]$ ]]; then
    reuse_val="true"
  fi

  local y_name y_server y_psk
  y_name="$(yaml_escape "${EXPORT_NAME}")"
  y_server="$(yaml_escape "${EXPORT_SERVER}")"
  y_psk="$(yaml_escape "${CFG_PSK}")"

  echo ""
  ok "请将以下配置导入 Mihomo 配置文件（可直接将 - name 项粘贴至现有 proxies: 列表中）:"
  echo "------------------------------------------------------------------------"
  cat <<EOF
proxies:
  - name: "${y_name}"
    type: snell
    server: "${y_server}"
    port: ${CFG_PORT}
    psk: "${y_psk}"
    version: 6
    mode: ${CFG_MODE}
    udp: ${udp_val}
    reuse: ${reuse_val}
EOF
  echo "------------------------------------------------------------------------"
  info "说明: 需使用支持 Snell v6 的 Mihomo 内核；v6 不可配置 obfs-opts 的 http/tls 模式，mode 需与服务端一致。"
}

# ============================================================
# 功能 5: 删除 Snell 节点
# ============================================================
action_delete_node() {
  echo ""
  printf "%b=== 5. 删除 Snell 节点 ===%b\n" "${C_BOLD}" "${C_RESET}"

  local old_port=""
  if load_current_config; then
    old_port="${CFG_PORT}"
  fi

  if [[ ! -f "${SNELL_SERVICE_FILE}" && ! -d "${SNELL_CONF_DIR}" && ! -f "${SNELL_BIN}" && ! -f "${SHORTCUT_BIN}" ]]; then
    warn "未检测到已安装的 Snell 节点（服务、配置与二进制均不存在）。"
    return 0
  fi

  local has_own_shortcut="0"
  if [[ -f "${SHORTCUT_BIN}" ]] && grep -qF "${SCRIPT_MARKER}" "${SHORTCUT_BIN}" 2>/dev/null; then
    has_own_shortcut="1"
  fi

  echo "将执行以下清理操作:"
  echo "  - 停止并禁用 systemd 服务: ${SNELL_SERVICE_NAME}"
  echo "  - 删除服务单元文件: ${SNELL_SERVICE_FILE}"
  echo "  - 删除配置目录及文件: ${SNELL_CONF_DIR}"
  echo "  - 删除二进制文件: ${SNELL_BIN}"
  echo "  - 删除系统用户: ${SNELL_USER}"
  [[ "${has_own_shortcut}" == "1" ]] && echo "  - 删除快捷命令: ${SHORTCUT_BIN}"
  echo ""

  local confirm
  read -r -p "确认彻底删除当前 Snell 节点? [y/N]: " confirm
  if [[ ! "${confirm}" =~ ^[Yy]$ ]]; then
    info "已取消删除。"
    return 0
  fi

  if systemctl list-unit-files "${SNELL_SERVICE_NAME}" >/dev/null 2>&1; then
    systemctl stop "${SNELL_SERVICE_NAME}" 2>/dev/null || true
    systemctl disable "${SNELL_SERVICE_NAME}" 2>/dev/null || true
  fi

  rm -f "${SNELL_SERVICE_FILE}"
  systemctl daemon-reload
  systemctl reset-failed "${SNELL_SERVICE_NAME}" 2>/dev/null || true

  rm -rf "${SNELL_CONF_DIR}"
  rm -f "${SNELL_BIN}"
  if [[ "${has_own_shortcut}" == "1" ]]; then
    rm -f "${SHORTCUT_BIN}"
  fi

  if id -u "${SNELL_USER}" >/dev/null 2>&1; then
    userdel "${SNELL_USER}" 2>/dev/null || true
  fi

  ok "Snell 节点已彻底删除。"

  if [[ -n "${old_port}" ]] && command -v ufw >/dev/null 2>&1; then
    local ufw_out
    ufw_out="$(ufw status 2>/dev/null || true)"
    if grep -q "Status: active" <<< "${ufw_out}" && grep -qE "^${old_port}/tcp([[:space:]]|$)" <<< "${ufw_out}"; then
      local del_ufw
      read -r -p "检测到 UFW 存在 ${old_port}/tcp 放行规则，是否一并删除? [y/N]: " del_ufw
      if [[ "${del_ufw}" =~ ^[Yy]$ ]]; then
        ufw delete allow "${old_port}/tcp" || true
        ok "已移除 UFW 规则: ${old_port}/tcp"
      fi
    fi
  fi
}

show_menu() {
  local svc_state="未安装"
  if [[ -f "${SNELL_SERVICE_FILE}" ]]; then
    svc_state="$(systemctl is-active "${SNELL_SERVICE_NAME}" 2>/dev/null || echo "inactive")"
  fi

  echo ""
  printf "%b============================================%b\n" "${C_CYAN}" "${C_RESET}"
  printf "%b   Snell v%s 管理脚本 (Debian 12 / %s)%b\n" "${C_BOLD}" "${SNELL_VERSION}" "${NET_IFACE}" "${C_RESET}"
  printf "%b   当前服务状态: %s%b\n" "${C_CYAN}" "${svc_state}" "${C_RESET}"
  if [[ -x "${SHORTCUT_BIN}" ]]; then
    printf "%b   快捷呼出命令: s%b\n" "${C_CYAN}" "${C_RESET}"
  fi
  printf "%b============================================%b\n" "${C_CYAN}" "${C_RESET}"
  echo "  1. 生成 snell 配置"
  echo "  2. 查看当前 snell 配置"
  echo "  3. 生成 surge 版本的 snell 配置"
  echo "  4. 生成 mihomo 版本的 snell 配置"
  echo "  5. 删除 snell 节点"
  echo "  0. 退出"
  echo "============================================"
}

main() {
  require_root
  check_environment
  install_shortcut

  while true; do
    show_menu
    local choice
    if ! read -r -p "请输入选项 [0-5]: " choice; then
      echo ""
      break
    fi

    case "${choice}" in
      1) action_generate_config || true ;;
      2) action_view_config || true ;;
      3) action_export_surge || true ;;
      4) action_export_mihomo || true ;;
      5) action_delete_node || true ;;
      s|S) continue ;;
      0) info "已退出。"; break ;;
      *) warn "无效选项: ${choice}，请输入 0-5。" ;;
    esac
  done
}

main "$@"
