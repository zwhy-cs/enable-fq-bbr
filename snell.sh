#!/usr/bin/env bash
# snell-v6-manager-script
# Snell v6 部署与管理脚本
# 目标环境: Debian 12, 单网卡 eth0, systemd 托管 + reboot 后自启
# 参考文档:
#   - https://kb.nssurge.com/surge-knowledge-base/release-notes/snell
#   - https://nssurge.com/blog/snell-v6/
#   - https://wiki.metacubex.one/en/config/proxies/snell/

set -euo pipefail

# 保存调用方原始 PATH，并补全 Debian 12 系统管理路径（兼容 su 未带 - 的场景）
readonly ORIG_PATH="${PATH:-}"
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${ORIG_PATH}"

readonly SNELL_FALLBACK_VERSION="6.0.0"
readonly SNELL_RELEASE_NOTES_MD="https://kb.nssurge.com/surge-knowledge-base/release-notes/snell.md"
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
  if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR}" ]]; then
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

trim_spaces() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf "%s" "${s}"
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    local src="${BASH_SOURCE[0]:-}"
    if command -v sudo >/dev/null 2>&1 && [[ -n "${src}" && -f "${src}" ]]; then
      info "当前非 root 用户，正在通过 sudo 提权呼出交互界面..."
      exec sudo bash "${src}" "$@"
    fi
    err "请使用 root 权限运行此脚本（例如: su - 后执行 s，或 sudo bash $0）"
    exit 1
  fi
}

install_shortcut() {
  local src="${BASH_SOURCE[0]:-}"
  if [[ -z "${src}" || ! -f "${src}" || ! -r "${src}" ]]; then
    if [[ -f "${SHORTCUT_BIN}" ]] && grep -qF "${SCRIPT_MARKER}" "${SHORTCUT_BIN}" 2>/dev/null; then
      return 0
    fi
    warn "当前以管道/非文件方式运行，请将脚本保存为本地文件后执行一次以注册快捷命令 s。"
    return 0
  fi

  local src_real
  src_real="$(readlink -f "${src}" 2>/dev/null || echo "${src}")"

  # 已从 /usr/local/bin/s 独立实体文件自身启动
  if [[ "${src_real}" == "${SHORTCUT_BIN}" && ! -L "${SHORTCUT_BIN}" ]]; then
    return 0
  fi

  install -d -m 0755 /usr/local/bin

  # 准备去除潜在 CRLF 的干净临时副本
  local tmp_short
  tmp_short="$(mktemp /usr/local/bin/.s.XXXXXX)"
  tr -d '\r' < "${src_real}" > "${tmp_short}"
  chown root:root "${tmp_short}"
  chmod 0755 "${tmp_short}"

  if [[ -e "${SHORTCUT_BIN}" || -L "${SHORTCUT_BIN}" ]]; then
    if [[ -f "${SHORTCUT_BIN}" && ! -L "${SHORTCUT_BIN}" ]] && cmp -s "${tmp_short}" "${SHORTCUT_BIN}" 2>/dev/null; then
      rm -f "${tmp_short}"
      return 0
    fi
    if [[ -f "${SHORTCUT_BIN}" ]] && grep -qF "${SCRIPT_MARKER}" "${SHORTCUT_BIN}" 2>/dev/null; then
      mv -f "${tmp_short}" "${SHORTCUT_BIN}"
      ok "已同步更新快捷命令: ${SHORTCUT_BIN}（任意目录输入 s 即可呼出交互界面）"
      return 0
    fi
    warn "检测到 ${SHORTCUT_BIN} 已存在且非本脚本创建。"
    local ans=""
    read -r -p "是否将其覆盖为 Snell v6 快捷命令 s? [y/N]: " ans
    if [[ ! "${ans}" =~ ^[Yy]$ ]]; then
      rm -f "${tmp_short}"
      return 0
    fi
  else
    local existing=""
    existing="$(command -v s 2>/dev/null || true)"
    if [[ -n "${existing}" && "${existing}" != "${SHORTCUT_BIN}" ]]; then
      warn "检测到系统中已存在同名命令 s (${existing})。"
      local ans=""
      read -r -p "是否仍安装快捷命令 ${SHORTCUT_BIN}? [y/N]: " ans
      if [[ ! "${ans}" =~ ^[Yy]$ ]]; then
        rm -f "${tmp_short}"
        return 0
      fi
    fi
  fi

  mv -f "${tmp_short}" "${SHORTCUT_BIN}"
  ok "已注册快捷命令: ${SHORTCUT_BIN}（之后在终端输入 s 即可呼出交互界面）"
  if [[ ":${ORIG_PATH}:" != *":/usr/local/bin:"* ]]; then
    warn "当前 Shell 的 PATH 未包含 /usr/local/bin，请确保 /usr/local/bin 在 PATH 中以便直接输入 s。"
  fi
}

check_environment() {
  if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
    err "未检测到运行中的 systemd，本脚本依赖 systemd 实现稳定托管与 reboot 自启。"
    exit 1
  fi

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    if [[ "${ID:-}" != "debian" || "${VERSION_ID:-}" != "12" ]]; then
      warn "当前系统为 ${PRETTY_NAME:-unknown}，本脚本针对 Debian 12 优化，仍将继续运行。"
    fi
  fi

  # 通过内核 sysfs 判断网卡存在性，避免最小化系统未装 iproute2 前误报
  if [[ ! -d "/sys/class/net/${NET_IFACE}" ]]; then
    warn "未检测到指定网卡 ${NET_IFACE}，IP 检测将回退至公网探测或手动输入。"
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
      err "不支持的 CPU 架构: ${machine}（Snell v6 官方 Linux 仅提供 amd64 / aarch64 / i386）"
      return 1
      ;;
  esac
}

ensure_dependencies() {
  local missing=()
  command -v curl  >/dev/null 2>&1 || missing+=(curl)
  command -v unzip >/dev/null 2>&1 || missing+=(unzip)
  if ! command -v ip >/dev/null 2>&1 || ! command -v ss >/dev/null 2>&1; then
    missing+=(iproute2)
  fi
  [[ -e /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)

  if (( ${#missing[@]} > 0 )); then
    info "正在安装缺失依赖: ${missing[*]}"
    if ! DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 update -qq; then
      err "apt-get update 失败，请检查软件源或网络连接。"
      return 1
    fi
    if ! DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y -qq --no-install-recommends "${missing[@]}"; then
      err "依赖安装失败: ${missing[*]}"
      return 1
    fi
  fi
}

ensure_snell_user() {
  if ! id -u "${SNELL_USER}" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "${SNELL_USER}"
    info "已创建低权限系统用户: ${SNELL_USER}"
  fi
}

# 从官方 Release Notes 自动解析最新 Snell v6 版本号，网络受限时回退至内置稳定版本
resolve_snell_v6_version() {
  local arch="$1"
  local md="" latest=""
  md="$(curl -fsSL --connect-timeout 3 --max-time 5 "${SNELL_RELEASE_NOTES_MD}" 2>/dev/null || true)"
  if [[ -n "${md}" ]]; then
    latest="$(grep -Eo "snell-server-v6\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?-linux-${arch}\.zip" <<< "${md}" \
      | head -n1 \
      | sed -E "s/^snell-server-v//; s/-linux-${arch}\.zip$//" || true)"
  fi
  if [[ -n "${latest}" ]]; then
    echo "${latest}"
  else
    echo "${SNELL_FALLBACK_VERSION}"
  fi
}

get_installed_snell_version() {
  if [[ -x "${SNELL_BIN}" ]]; then
    local out ver
    out="$("${SNELL_BIN}" -v 2>&1 || true)"
    ver="$(grep -Eo 'snell-server v[^[:space:]]+' <<< "${out}" | head -n1 | awk '{print $2}' || true)"
    echo "${ver:-unknown}"
    return 0
  fi
  return 1
}

# 下载并校验二进制到暂存路径 STAGED_BIN（交互完成前不停止或覆盖现有运行中服务）
STAGED_BIN=""
TARGET_SNELL_VERSION=""

stage_snell_binary() {
  STAGED_BIN=""
  local arch url installed_ver=""
  arch="$(detect_arch)" || return 1
  TARGET_SNELL_VERSION="$(resolve_snell_v6_version "${arch}")"
  url="https://dl.nssurge.com/snell/snell-server-v${TARGET_SNELL_VERSION}-linux-${arch}.zip"

  if installed_ver="$(get_installed_snell_version)"; then
    if [[ "${installed_ver}" == "v${TARGET_SNELL_VERSION}" ]]; then
      ok "已安装最新版本二进制: snell-server ${installed_ver}"
      local reinstall=""
      read -r -p "是否重新下载覆盖 snell-server v${TARGET_SNELL_VERSION}? [y/N]: " reinstall
      if [[ ! "${reinstall}" =~ ^[Yy]$ ]]; then
        return 0
      fi
    else
      info "检测到现有版本 (${installed_ver})，将更新至官方版本 v${TARGET_SNELL_VERSION}"
    fi
  fi

  [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]] || TMP_DIR="$(mktemp -d)"
  info "正在下载官方二进制: ${url}"
  if ! curl -fsSL --retry 3 --connect-timeout 15 -o "${TMP_DIR}/snell.zip" "${url}"; then
    err "下载失败: ${url}"
    return 1
  fi

  if ! unzip -qo "${TMP_DIR}/snell.zip" -d "${TMP_DIR}"; then
    err "解压失败: ${TMP_DIR}/snell.zip"
    return 1
  fi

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

  STAGED_BIN="${TMP_DIR}/snell-server"
  ok "二进制校验通过: $(grep -Eo 'snell-server v[^)]+\)' <<< "${new_ver}" | head -n1 || echo "v${TARGET_SNELL_VERSION}")"
}

commit_staged_binary() {
  [[ -z "${STAGED_BIN}" ]] && return 0
  install -d -m 0755 /usr/local/bin
  local tmp_bin
  tmp_bin="$(mktemp /usr/local/bin/.snell-server.XXXXXX)"
  install -m 0755 -o root -g root "${STAGED_BIN}" "${tmp_bin}"
  # mv 原子替换 inode，不中断正在运行的进程，直到后续执行 systemctl restart
  mv -f "${tmp_bin}" "${SNELL_BIN}"
  ok "已部署二进制 -> ${SNELL_BIN}"
}

# 判断 IPv4 是否为内网/保留/CGNAT 地址
is_private_ipv4() {
  local ip="$1"
  [[ "${ip}" =~ ^0\. ]] && return 0
  [[ "${ip}" =~ ^10\. ]] && return 0
  [[ "${ip}" =~ ^127\. ]] && return 0
  [[ "${ip}" =~ ^169\.254\. ]] && return 0
  [[ "${ip}" =~ ^192\.168\. ]] && return 0
  [[ "${ip}" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] && return 0
  [[ "${ip}" =~ ^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\. ]] && return 0
  return 1
}

# 严格对齐 POSIX inet_pton(AF_INET) 规则（拒绝前导 0，如 01.1.1.1）
is_valid_ipv4() {
  local ip="$1"
  [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS='.'
  local -a octets=()
  read -r -a octets <<< "${ip}"
  [[ "${#octets[@]}" -eq 4 ]] || return 1
  local o
  for o in "${octets[@]}"; do
    [[ "${o}" =~ ^0[0-9]+$ ]] && return 1
    (( 10#${o} >= 0 && 10#${o} <= 255 )) || return 1
  done
  return 0
}

# 严格对齐 POSIX inet_pton(AF_INET6) 规则的纯 Bash IPv6 字面量校验
_count_ipv6_part_groups() {
  local part="$1" allow_v4_tail="$2"
  if [[ -z "${part}" ]]; then
    echo "0"
    return 0
  fi
  [[ "${part}" == :* || "${part}" == *: ]] && return 1

  local IFS=':'
  local -a segs=()
  read -r -a segs <<< "${part}"
  local idx count=0 total="${#segs[@]}" seg
  for (( idx = 0; idx < total; idx++ )); do
    seg="${segs[$idx]}"
    [[ -z "${seg}" ]] && return 1
    if (( allow_v4_tail == 1 && idx == total - 1 )) && [[ "${seg}" == *.* ]]; then
      is_valid_ipv4 "${seg}" || return 1
      count=$(( count + 2 ))
    else
      [[ "${seg}" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
      count=$(( count + 1 ))
    fi
  done
  echo "${count}"
}

is_valid_ipv6() {
  local ip="$1"
  [[ -z "${ip}" ]] && return 1
  [[ "${ip}" == *":::"* ]] && return 1
  local without_dc="${ip/::/}"
  [[ "${without_dc}" == *"::"* ]] && return 1

  if [[ "${ip}" == *"::"* ]]; then
    local left="${ip%%::*}"
    local right="${ip#*::}"
    local lc rc
    lc="$(_count_ipv6_part_groups "${left}" 0)" || return 1
    rc="$(_count_ipv6_part_groups "${right}" 1)" || return 1
    (( lc + rc <= 7 )) || return 1
    return 0
  else
    local gc
    gc="$(_count_ipv6_part_groups "${ip}" 1)" || return 1
    (( gc == 8 )) || return 1
    return 0
  fi
}

get_iface_ipv4() {
  command -v ip >/dev/null 2>&1 || return 1
  [[ -d "/sys/class/net/${NET_IFACE}" ]] || return 1
  local iface_ip=""
  iface_ip="$(ip -4 -o addr show dev "${NET_IFACE}" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
  if [[ -n "${iface_ip}" ]] && is_valid_ipv4 "${iface_ip}"; then
    echo "${iface_ip}"
    return 0
  fi
  return 1
}

detect_public_ipv4() {
  local iface_ip="" ip=""
  local has_iface=0
  [[ -d "/sys/class/net/${NET_IFACE}" ]] && has_iface=1

  if (( has_iface == 1 )); then
    iface_ip="$(get_iface_ipv4 || true)"
    # 网卡直配公网 IPv4 时直接返回，零网络延迟
    if [[ -n "${iface_ip}" ]] && ! is_private_ipv4 "${iface_ip}"; then
      echo "${iface_ip}"
      return 0
    fi
    # 网卡存在但未配置任何 IPv4（纯 IPv6 环境）时跳过无效的外部 IPv4 探测
    if [[ -z "${iface_ip}" ]] && command -v ip >/dev/null 2>&1; then
      return 1
    fi
  fi

  if command -v curl >/dev/null 2>&1; then
    local curl_iface=()
    if (( has_iface == 1 )); then
      curl_iface=(--interface "${NET_IFACE}")
    fi

    local ep
    for ep in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
      ip="$(curl -4fsS "${curl_iface[@]}" --connect-timeout 2 --max-time 3 "${ep}" 2>/dev/null | tr -d '[:space:]' || true)"
      if [[ -n "${ip}" ]] && is_valid_ipv4 "${ip}"; then
        echo "${ip}"
        return 0
      fi
    done
  fi

  # 离线或外网探测不可达时回退至网卡本地 IPv4
  if [[ -n "${iface_ip}" ]]; then
    echo "${iface_ip}"
    return 0
  fi
  return 1
}

detect_public_ipv6() {
  command -v ip >/dev/null 2>&1 || return 1
  [[ -d "/sys/class/net/${NET_IFACE}" ]] || return 1

  local ipv6=""
  # 过滤临时隐私地址、已过期(deprecated)、DAD 未完成(tentative/dadfailed)、ULA(fc00::/7) 与链路本地(fe80::/10)
  ipv6="$(ip -6 -o addr show dev "${NET_IFACE}" scope global -temporary -deprecated -tentative -dadfailed 2>/dev/null \
    | awk '{print $4}' | cut -d/ -f1 \
    | grep -Eiv '^(fc[0-9a-f]{0,2}:|fd[0-9a-f]{0,2}:|fe[89ab][0-9a-f]:)' \
    | head -n1 || true)"

  if [[ -n "${ipv6}" ]] && is_valid_ipv6 "${ipv6}"; then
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
  local listeners=""
  listeners="$(ss -Htlpn "sport = :${port}" 2>/dev/null || true)"
  [[ -z "${listeners}" ]] && return 1
  # 仅被当前 snell-server 占用时，允许重配复用原端口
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
  # 生成严格 32 位高随机性字母数字 PSK（官方推荐 32 位，兼容 INI / Surge / YAML）
  local psk="" chunk=""
  while (( ${#psk} < 32 )); do
    if command -v openssl >/dev/null 2>&1; then
      chunk="$(openssl rand -base64 64 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9' || true)"
    else
      chunk="$(dd if=/dev/urandom bs=256 count=1 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9' || true)"
    fi
    psk+="${chunk}"
  done
  echo "${psk:0:32}"
}

# 校验并规范化逗号分隔的自定义 DNS 列表（防止 snell-server 因非法 IP 字面量触发 SIGABRT）
normalize_and_validate_dns_list() {
  local raw="$1"
  raw="${raw//[[:space:]]/}"
  # 去除首尾多余逗号
  while [[ "${raw}" == ,* ]]; do raw="${raw#,}"; done
  while [[ "${raw}" == *, ]]; do raw="${raw%,}"; done
  if [[ -z "${raw}" ]]; then
    echo ""
    return 0
  fi

  local IFS=','
  local -a items=() normalized=()
  read -r -a items <<< "${raw}"
  local item clean_item
  for item in "${items[@]}"; do
    [[ -z "${item}" ]] && continue
    clean_item="${item}"
    # 若用户误为 IPv6 加上方括号 [2606:4700:4700::1111]，自动剥离（snell-server dns 参数要求纯 IP 字面量）
    if [[ "${clean_item}" == \[*\] ]]; then
      clean_item="${clean_item#\[}"
      clean_item="${clean_item%\]}"
    fi
    if ! is_valid_ipv4 "${clean_item}" && ! is_valid_ipv6 "${clean_item}"; then
      err "无效的 DNS 服务器 IP 字面量: ${item}（Snell 仅支持纯 IPv4/IPv6 地址，不支持域名或 DoH URL）"
      return 1
    fi
    normalized+=("${clean_item}")
  done

  if (( ${#normalized[@]} == 0 )); then
    echo ""
    return 0
  fi

  local out="" i
  for (( i = 0; i < ${#normalized[@]}; i++ )); do
    (( i > 0 )) && out+=","
    out+="${normalized[$i]}"
  done
  echo "${out}"
}

# 解析 /etc/snell/snell-server.conf 到全局变量 CFG_*
CFG_LISTEN=""
CFG_PORT=""
CFG_PSK=""
CFG_MODE="default"
CFG_DNS=""
CFG_DNS_IP_PREF="default"
CFG_HAS_IPV4_LISTEN=0
CFG_HAS_IPV6_LISTEN=0

load_current_config() {
  CFG_LISTEN=""
  CFG_PORT=""
  CFG_PSK=""
  CFG_MODE="default"
  CFG_DNS=""
  CFG_DNS_IP_PREF="default"
  CFG_HAS_IPV4_LISTEN=0
  CFG_HAS_IPV6_LISTEN=0

  [[ -f "${SNELL_CONF}" && -r "${SNELL_CONF}" ]] || return 1

  local line key val
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line//$'\r'/}"
    line="$(trim_spaces "${line}")"
    [[ -z "${line}" || "${line}" == \#* || "${line}" == \;* || "${line}" == \[* ]] && continue
    [[ "${line}" != *=* ]] && continue

    key="$(trim_spaces "${line%%=*}")"
    val="$(trim_spaces "${line#*=}")"

    case "${key}" in
      listen)                         CFG_LISTEN="${val}" ;;
      psk)                            CFG_PSK="${val}" ;;
      mode)                           CFG_MODE="${val}" ;;
      dns)                            CFG_DNS="${val}" ;;
      dns-ip-preference|ipv-preference) CFG_DNS_IP_PREF="${val}" ;;
    esac
  done < "${SNELL_CONF}"

  if [[ -n "${CFG_LISTEN}" ]]; then
    local IFS=','
    local -a addrs=()
    read -r -a addrs <<< "${CFG_LISTEN}"
    local addr host_part port_part
    for addr in "${addrs[@]}"; do
      addr="${addr//[[:space:]]/}"
      [[ -z "${addr}" ]] && continue
      port_part="${addr##*:}"
      host_part="${addr%:*}"
      if [[ -z "${CFG_PORT}" ]]; then
        CFG_PORT="${port_part}"
      fi
      if [[ "${host_part}" == \[*\] || "${host_part}" == *:* ]]; then
        CFG_HAS_IPV6_LISTEN=1
      else
        CFG_HAS_IPV4_LISTEN=1
      fi
    done
  fi

  [[ "${CFG_PORT}" =~ ^[0-9]+$ ]] || return 1
  (( 10#${CFG_PORT} >= 1 && 10#${CFG_PORT} <= 65535 )) || return 1
  [[ -n "${CFG_PSK}" ]] || return 1
  return 0
}

write_systemd_service() {
  local ver_desc
  ver_desc="$(get_installed_snell_version || echo "v6")"
  cat > "${SNELL_SERVICE_FILE}" <<EOF
[Unit]
Description=Snell Server (${ver_desc})
Documentation=https://kb.nssurge.com/surge-knowledge-base/release-notes/snell
After=network.target network-online.target nss-lookup.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=${SNELL_USER}
Group=${SNELL_USER}
ExecStart=${SNELL_BIN} -c ${SNELL_CONF}
Restart=always
RestartSec=3s
TimeoutStopSec=10s
# snell-server v6 启动时内部目标 RLIMIT_NOFILE 为 102400，与之严格对齐
LimitNOFILE=102400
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

verify_service_running() {
  local port="$1"
  local i listeners=""
  # 先等待短暂窗口以捕获启动期配置/绑定异常，再轮询确认服务稳定存活且端口已实际监听
  sleep 0.6
  for i in 1 2 3 4 5; do
    if systemctl is-active --quiet "${SNELL_SERVICE_NAME}"; then
      listeners="$(ss -Htlpn "sport = :${port}" 2>/dev/null || true)"
      if [[ -n "${listeners}" ]]; then
        return 0
      fi
    fi
    sleep 0.5
  done
  return 1
}

prompt_ufw_allow() {
  local port="$1"
  if command -v ufw >/dev/null 2>&1; then
    local ufw_status
    ufw_status="$(ufw status 2>/dev/null | head -n1 || true)"
    if [[ "${ufw_status}" == *"Status: active"* ]]; then
      local ans=""
      warn "检测到 UFW 防火墙已启用，Snell v6 需放行 TCP 端口 ${port}（v6 已移除 QUIC，无需开放 UDP）。"
      read -r -p "是否立即执行 ufw allow ${port}/tcp? [y/N]: " ans
      if [[ "${ans}" =~ ^[Yy]$ ]]; then
        ufw allow "${port}/tcp" comment "snell-v6"
        ok "已放行 UFW TCP 端口 ${port}"
      fi
    fi
  else
    info "若系统或云厂商安全组启用了防火墙，请确保放行 TCP 端口 ${port}（Snell v6 的 UDP 经由 TCP 承载，无需放行 UDP）。"
  fi
}

# ============================================================
# 功能 1: 生成 Snell v6 配置（下载/校验 + 交互配置 + systemd 自启）
# ============================================================
action_generate_config() {
  echo ""
  printf "%b=== 1. 生成 Snell v6 配置 ===%b\n" "${C_BOLD}" "${C_RESET}"

  local prev_port=""
  if [[ -f "${SNELL_CONF}" ]]; then
    if load_current_config; then
      prev_port="${CFG_PORT}"
    fi
    warn "检测到现有配置文件: ${SNELL_CONF}${prev_port:+（当前端口: ${prev_port}）}"
    local overwrite=""
    read -r -p "继续将生成新配置并重启服务，是否继续? [y/N]: " overwrite
    if [[ ! "${overwrite}" =~ ^[Yy]$ ]]; then
      info "已取消。"
      return 0
    fi
  fi

  TMP_DIR="$(mktemp -d)"
  ensure_dependencies
  install_shortcut
  stage_snell_binary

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
    local stack_choice=""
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
  local default_port port=""
  default_port="$(generate_random_port)"
  echo ""
  if [[ -n "${prev_port}" ]]; then
    info "提示: 如需继续复用防火墙已放行的原端口，可输入 ${prev_port}。"
  fi
  while true; do
    read -r -p "监听端口 [1-65535，默认 ${default_port}]: " port
    port="$(trim_spaces "${port:-${default_port}}")"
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

  # 3) PSK 密钥（按字节长度 12-255 严格校验 ASCII 可打印字符，排除空白与 INI/Surge 分隔符）
  local default_psk psk="" psk_bytes=0
  default_psk="$(generate_psk)"
  while true; do
    read -r -p "预共享密钥 PSK [12-255 字节，默认自动生成 32 位随机密钥]: " psk
    psk="${psk:-${default_psk}}"
    psk_bytes="$(LC_ALL=C printf "%s" "${psk}" | wc -c)"
    if (( psk_bytes < 12 || psk_bytes > 255 )); then
      err "Snell v6 要求 PSK 长度在 12 到 255 字节之间（当前 ${psk_bytes} 字节）。"
      continue
    fi
    if ! LC_ALL=C grep -qE '^[!-~]+$' <<< "${psk}" || [[ "${psk}" =~ [,#\;] ]]; then
      err "为确保服务端 INI 与 Surge/Mihomo 配置解析一致，PSK 仅限可见 ASCII 字符且不能含空格、逗号、# 或 ;。"
      continue
    fi
    break
  done

  # 4) 传输模式 (mode)
  echo ""
  echo "选择 Snell v6 传输模式 (客户端 mode 必须与服务端一致):"
  echo "  1) default     - 默认模式：AES 加密 + PSK 派生动态流量特征（推荐）"
  echo "  2) unshaped    - 关闭流量塑形，仅 AES 加密（吞吐约提升 10%）"
  echo "  3) unsafe-raw  - 明文转发（无加密无混淆，仅限可信内网/安全隧道内）"
  local mode_choice="" mode="default"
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
  local pref_choice="" dns_pref="default"
  read -r -p "请选择 [1-5，默认 1]: " pref_choice
  case "${pref_choice:-1}" in
    1) dns_pref="default" ;;
    2) dns_pref="prefer-ipv4" ;;
    3) dns_pref="prefer-ipv6" ;;
    4) dns_pref="ipv4-only" ;;
    5) dns_pref="ipv6-only" ;;
    *) warn "无效选项，使用默认: default"; dns_pref="default" ;;
  esac

  # 6) 自定义 DNS（可选，严格校验纯 IPv4/IPv6 字面量）
  local raw_dns="" custom_dns=""
  echo ""
  while true; do
    read -r -p "自定义 DNS 服务器（可选，逗号分隔纯 IP 如 1.1.1.1,2606:4700:4700::1111，留空使用系统 DNS）: " raw_dns
    if custom_dns="$(normalize_and_validate_dns_list "${raw_dns}")"; then
      break
    fi
  done

  # 全部交互校验通过后，再原子落盘部署（中途 Ctrl+C 不会破坏现有运行中的服务）
  ensure_snell_user
  commit_staged_binary

  install -d -m 0750 -o root -g "${SNELL_USER}" "${SNELL_CONF_DIR}"
  local conf_backup=""
  if [[ -f "${SNELL_CONF}" ]]; then
    conf_backup="${TMP_DIR}/snell-server.conf.bak"
    cp -pf "${SNELL_CONF}" "${conf_backup}"
  fi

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

  write_systemd_service
  systemctl reset-failed "${SNELL_SERVICE_NAME}" 2>/dev/null || true
  systemctl enable "${SNELL_SERVICE_NAME}" >/dev/null
  systemctl restart "${SNELL_SERVICE_NAME}"

  if verify_service_running "${port}"; then
    local running_ver
    running_ver="$(get_installed_snell_version || echo "v${TARGET_SNELL_VERSION}")"
    ok "Snell (${running_ver}) 服务已启动，并已配置为异常自愈 + reboot 后自动启动！"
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
    err "Snell 服务启动或端口监听异常！最近日志如下:"
    journalctl -u "${SNELL_SERVICE_NAME}" -n 25 --no-pager || true
    if [[ -n "${conf_backup}" && -f "${conf_backup}" ]]; then
      warn "正在自动回滚至修改前的配置文件并尝试恢复原服务..."
      cp -pf "${conf_backup}" "${SNELL_CONF}"
      chown root:"${SNELL_USER}" "${SNELL_CONF}"
      chmod 0640 "${SNELL_CONF}"
      systemctl restart "${SNELL_SERVICE_NAME}" 2>/dev/null || true
    fi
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
    bin_ver="$("${SNELL_BIN}" -v 2>&1 | head -n1 || echo "未知")"
  fi

  local active_state enabled_state main_pid iface_v4 pub_v4 pub_v6
  active_state="$(systemctl is-active "${SNELL_SERVICE_NAME}" 2>/dev/null || true)"
  enabled_state="$(systemctl is-enabled "${SNELL_SERVICE_NAME}" 2>/dev/null || true)"
  main_pid="$(systemctl show -p MainPID --value "${SNELL_SERVICE_NAME}" 2>/dev/null || echo "0")"
  iface_v4="$(get_iface_ipv4 || true)"
  pub_v4="$(detect_public_ipv4 || true)"
  pub_v6="$(detect_public_ipv6 || true)"

  echo "二进制版本   : ${bin_ver}"
  echo "服务运行状态 : ${active_state:-unknown} (PID: ${main_pid})"
  echo "开机自启状态 : ${enabled_state:-unknown}"
  if [[ -n "${iface_v4}" && -n "${pub_v4}" && "${iface_v4}" != "${pub_v4}" ]]; then
    echo "网卡 ${NET_IFACE} IPv4: ${iface_v4} (公网出口: ${pub_v4})"
  else
    echo "网卡 ${NET_IFACE} IPv4: ${pub_v4:-${iface_v4:-未检测到}}"
  fi
  echo "网卡 ${NET_IFACE} IPv6: ${pub_v6:-未检测到}"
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
  local sock_out=""
  sock_out="$(ss -Htlpn "sport = :${CFG_PORT}" 2>/dev/null || true)"
  if [[ -n "${sock_out}" ]]; then
    echo "${sock_out}"
  else
    echo "(未检测到端口 ${CFG_PORT} 的监听套接字)"
  fi

  echo ""
  echo "--- 最近服务日志 (journalctl) ---"
  journalctl -u "${SNELL_SERVICE_NAME}" -n 6 --no-pager 2>/dev/null || echo "(无日志)"
}

# 辅助：获取并校验用于客户端导出的节点名称与服务器地址
EXPORT_NAME=""
EXPORT_SERVER=""

prompt_client_endpoint() {
  local default_name default_server="" pub_v4="" pub_v6=""
  default_name="Snell-v6-$(hostname -s 2>/dev/null || echo node)"
  default_name="${default_name//,/}"
  default_name="${default_name//=/}"

  pub_v4="$(detect_public_ipv4 || true)"
  pub_v6="$(detect_public_ipv6 || true)"

  # 根据服务端实际监听协议栈优先匹配可达的默认地址
  if (( CFG_HAS_IPV4_LISTEN == 1 )) && [[ -n "${pub_v4}" ]]; then
    default_server="${pub_v4}"
  elif (( CFG_HAS_IPV6_LISTEN == 1 )) && [[ -n "${pub_v6}" ]]; then
    default_server="${pub_v6}"
  else
    default_server="${pub_v4:-${pub_v6:-YOUR_SERVER_IP}}"
  fi

  if [[ -n "${pub_v4}" || -n "${pub_v6}" ]]; then
    info "检测到 ${NET_IFACE} 可用地址 -> IPv4: ${pub_v4:-无} | IPv6: ${pub_v6:-无}"
  fi

  while true; do
    read -r -p "节点名称 [默认 ${default_name}]: " EXPORT_NAME
    EXPORT_NAME="$(trim_spaces "${EXPORT_NAME:-${default_name}}")"
    if [[ -z "${EXPORT_NAME}" ]]; then
      err "节点名称不能为空。"
      continue
    fi
    if [[ "${EXPORT_NAME}" == *,* || "${EXPORT_NAME}" == *=* ]]; then
      err "为兼容 Surge / Mihomo 语法，节点名称不能包含英文逗号 (,) 或等号 (=)。"
      continue
    fi
    break
  done

  while true; do
    read -r -p "服务器地址（IP 或域名）[默认 ${default_server}]: " EXPORT_SERVER
    EXPORT_SERVER="$(trim_spaces "${EXPORT_SERVER:-${default_server}}")"
    # 若用户输入了带方括号的 IPv6（如 [2001:db8::1]），自动剥离方括号以兼容 Surge 与 Mihomo
    if [[ "${EXPORT_SERVER}" == \[*\] ]]; then
      EXPORT_SERVER="${EXPORT_SERVER#\[}"
      EXPORT_SERVER="${EXPORT_SERVER%\]}"
    fi
    if [[ -z "${EXPORT_SERVER}" || "${EXPORT_SERVER}" =~ [[:space:],] ]]; then
      err "服务器地址不能为空，且不能包含空白字符或逗号。"
      continue
    fi
    break
  done

  if is_valid_ipv6 "${EXPORT_SERVER}" && (( CFG_HAS_IPV6_LISTEN == 0 )); then
    warn "注意: 当前填写的服务器地址为 IPv6，但服务端 listen (${CFG_LISTEN}) 未监听 IPv6！"
  elif is_valid_ipv4 "${EXPORT_SERVER}" && (( CFG_HAS_IPV4_LISTEN == 0 )); then
    warn "注意: 当前填写的服务器地址为 IPv4，但服务端 listen (${CFG_LISTEN}) 未监听 IPv4！"
  fi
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

  prompt_client_endpoint

  local reuse_ans="" reuse_val="true"
  read -r -p "是否启用连接复用 reuse=true? [Y/n]: " reuse_ans
  if [[ "${reuse_ans}" =~ ^[Nn]$ ]]; then
    reuse_val="false"
  fi

  local tfo_ans="" tfo_part=""
  read -r -p "是否启用 TCP Fast Open (tfo=true，公网环境通常不建议开启)? [y/N]: " tfo_ans
  if [[ "${tfo_ans}" =~ ^[Yy]$ ]]; then
    tfo_part=", tfo=true"
  fi

  local surge_line
  surge_line="${EXPORT_NAME} = snell, ${EXPORT_SERVER}, ${CFG_PORT}, psk=${CFG_PSK}, version=6, mode=${CFG_MODE}, reuse=${reuse_val}${tfo_part}"

  echo ""
  ok "请将下行策略直接粘贴到 Surge 配置文件的 [Proxy] 段落下:"
  echo "------------------------------------------------------------------------"
  echo "${surge_line}"
  echo "------------------------------------------------------------------------"
  info "说明: 需使用支持 Snell v6 的 Surge 客户端；v6 已由 PSK 自动派生部署级流量特征，无需且不支持传统 obfs 参数。"
}

# YAML 双引号安全转义
yaml_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf "%s" "${s}"
}

# ============================================================
# 功能 4: 生成 Mihomo 版本的 Snell 配置
# 参考: https://wiki.metacubex.one/en/config/proxies/snell/
# ============================================================
action_export_mihomo() {
  echo ""
  printf "%b=== 4. 生成 Mihomo 版本 Snell v6 配置 ===%b\n" "${C_BOLD}" "${C_RESET}"

  if ! load_current_config; then
    warn "未检测到有效 Snell 配置文件 (${SNELL_CONF})，请先执行“1. 生成 snell 配置”。"
    return 0
  fi

  prompt_client_endpoint

  local udp_ans="" udp_val="true"
  read -r -p "是否启用 UDP 转发 (udp: true)? [Y/n]: " udp_ans
  if [[ "${udp_ans}" =~ ^[Nn]$ ]]; then
    udp_val="false"
  fi

  local reuse_ans="" reuse_val="false"
  read -r -p "是否启用连接复用 (reuse: true，Mihomo 默认为 false)? [y/N]: " reuse_ans
  if [[ "${reuse_ans}" =~ ^[Yy]$ ]]; then
    reuse_val="true"
  fi

  local userkey=""
  read -r -p "客户端标识 userkey（v6 可选 ClientID，用于服务端区分用户，留空不配置）: " userkey
  userkey="$(trim_spaces "${userkey}")"

  local y_name y_server y_psk y_userkey=""
  y_name="$(yaml_escape "${EXPORT_NAME}")"
  y_server="$(yaml_escape "${EXPORT_SERVER}")"
  y_psk="$(yaml_escape "${CFG_PSK}")"
  if [[ -n "${userkey}" ]]; then
    y_userkey="$(yaml_escape "${userkey}")"
  fi

  echo ""
  ok "方式 A - 标准多行 YAML（粘贴至 Mihomo 配置文件的 proxies: 下）:"
  echo "------------------------------------------------------------------------"
  echo "proxies:"
  echo "  - name: \"${y_name}\""
  echo "    type: snell"
  echo "    server: \"${y_server}\""
  echo "    port: ${CFG_PORT}"
  echo "    psk: \"${y_psk}\""
  if [[ -n "${y_userkey}" ]]; then
    echo "    userkey: \"${y_userkey}\""
  fi
  echo "    version: 6"
  echo "    mode: ${CFG_MODE}"
  echo "    udp: ${udp_val}"
  echo "    reuse: ${reuse_val}"
  echo "------------------------------------------------------------------------"

  local inline_userkey=""
  if [[ -n "${y_userkey}" ]]; then
    inline_userkey=", userkey: \"${y_userkey}\""
  fi
  ok "方式 B - 单行内联 YAML（可直接插入已有 proxies: 列表，免对齐多行缩进）:"
  echo "------------------------------------------------------------------------"
  echo "  - { name: \"${y_name}\", type: snell, server: \"${y_server}\", port: ${CFG_PORT}, psk: \"${y_psk}\"${inline_userkey}, version: 6, mode: ${CFG_MODE}, udp: ${udp_val}, reuse: ${reuse_val} }"
  echo "------------------------------------------------------------------------"
  info "说明: 需 Mihomo >= v1.19.34；mode 必须与服务端一致，Snell v6 下不可配置 obfs-opts 的 http/tls 模式。"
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

  local has_node=0
  if [[ -f "${SNELL_SERVICE_FILE}" || -d "${SNELL_CONF_DIR}" || -f "${SNELL_BIN}" ]] || id -u "${SNELL_USER}" >/dev/null 2>&1; then
    has_node=1
  fi

  local has_own_shortcut=0
  if [[ -f "${SHORTCUT_BIN}" ]] && grep -qF "${SCRIPT_MARKER}" "${SHORTCUT_BIN}" 2>/dev/null; then
    has_own_shortcut=1
  fi

  if (( has_node == 0 && has_own_shortcut == 0 )); then
    warn "未检测到已安装的 Snell 节点（服务、配置与二进制均不存在）。"
    return 0
  fi

  if (( has_node == 1 )); then
    echo "将执行以下节点清理操作:"
    echo "  - 停止并禁用 systemd 服务: ${SNELL_SERVICE_NAME}"
    echo "  - 删除服务单元文件: ${SNELL_SERVICE_FILE}"
    echo "  - 删除配置目录及文件: ${SNELL_CONF_DIR}"
    echo "  - 删除二进制文件: ${SNELL_BIN}"
    echo "  - 删除系统用户: ${SNELL_USER}"
    echo ""

    local confirm=""
    read -r -p "确认彻底删除当前 Snell 节点? [y/N]: " confirm
    if [[ ! "${confirm}" =~ ^[Yy]$ ]]; then
      info "已取消删除。"
      return 0
    fi

    systemctl stop "${SNELL_SERVICE_NAME}" 2>/dev/null || true
    systemctl disable "${SNELL_SERVICE_NAME}" 2>/dev/null || true

    rm -f "${SNELL_SERVICE_FILE}"
    systemctl daemon-reload
    systemctl reset-failed "${SNELL_SERVICE_NAME}" 2>/dev/null || true

    rm -rf "${SNELL_CONF_DIR}"
    rm -f "${SNELL_BIN}"

    if id -u "${SNELL_USER}" >/dev/null 2>&1; then
      userdel "${SNELL_USER}" 2>/dev/null || true
    fi

    ok "Snell 节点服务、配置与二进制已彻底删除。"

    if [[ -n "${old_port}" ]] && command -v ufw >/dev/null 2>&1; then
      local ufw_out=""
      ufw_out="$(ufw status 2>/dev/null || true)"
      if grep -q "Status: active" <<< "${ufw_out}" && grep -qE "^${old_port}/tcp([[:space:]]|$)" <<< "${ufw_out}"; then
        local del_ufw=""
        read -r -p "检测到 UFW 存在 ${old_port}/tcp 放行规则，是否一并删除? [y/N]: " del_ufw
        if [[ "${del_ufw}" =~ ^[Yy]$ ]]; then
          ufw delete allow "${old_port}/tcp" || true
          ok "已移除 UFW 规则: ${old_port}/tcp"
        fi
      fi
    fi
  else
    info "当前未检测到 Snell 服务端节点组件。"
  fi

  # 默认保留快捷命令 s 以保证随时可按 s 呼出交互界面，同时允许按需彻底卸载
  if (( has_own_shortcut == 1 )); then
    local del_short=""
    read -r -p "是否同时卸载快捷呼出命令 s (${SHORTCUT_BIN})?（保留则仍可输入 s 重新部署）[y/N]: " del_short
    if [[ "${del_short}" =~ ^[Yy]$ ]]; then
      rm -f "${SHORTCUT_BIN}"
      ok "已卸载快捷命令: ${SHORTCUT_BIN}"
    else
      info "已保留快捷命令 s，随时输入 s 即可再次呼出管理界面。"
    fi
  fi
}

# 在独立子 Shell 中启用真实 errexit 执行子功能，既避免 `func || true` 导致函数内 `set -e` 失效，又避免单次操作失败退出主菜单
run_action() {
  local rc=0
  set +e
  (
    set -euo pipefail
    TMP_DIR=""
    trap cleanup EXIT
    "$@"
  )
  rc=$?
  set -e
  if (( rc != 0 )); then
    warn "当前操作未成功完成（状态码: ${rc}），已返回主菜单。"
  fi
}

show_menu() {
  local svc_state="未安装" ver_label="v6"
  if [[ -f "${SNELL_SERVICE_FILE}" ]]; then
    svc_state="$(systemctl is-active "${SNELL_SERVICE_NAME}" 2>/dev/null || echo "inactive")"
  fi
  if ver_label="$(get_installed_snell_version)"; then
    :
  else
    ver_label="v${SNELL_FALLBACK_VERSION}"
  fi

  echo ""
  printf "%b============================================%b\n" "${C_CYAN}" "${C_RESET}"
  printf "%b   Snell %s 管理脚本 (Debian 12 / %s)%b\n" "${C_BOLD}" "${ver_label}" "${NET_IFACE}" "${C_RESET}"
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
  require_root "$@"
  check_environment
  install_shortcut

  while true; do
    show_menu
    local choice=""
    if ! read -r -p "请输入选项 [0-5]: " choice; then
      echo ""
      break
    fi

    case "${choice}" in
      1) run_action action_generate_config ;;
      2) run_action action_view_config ;;
      3) run_action action_export_surge ;;
      4) run_action action_export_mihomo ;;
      5) run_action action_delete_node ;;
      s|S) continue ;;
      0) info "已退出。"; break ;;
      *) warn "无效选项: ${choice}，请输入 0-5。" ;;
    esac
  done
}

main "$@"
