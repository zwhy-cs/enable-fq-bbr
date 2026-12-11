#!/usr/bin/env bash

set -o pipefail

SOGA_DIR="/etc/soga"
CREDENTIALS_FILE="$SOGA_DIR/credentials.json"
DEFAULT_IMAGE_REPO="vaxilu/soga"
COMPOSE_FILE=""
COMPOSE_CMD=()

# ---------------------------------------------------------------------------
# 基础工具函数
# ---------------------------------------------------------------------------

pause_prompt() {
  local msg="${1:-按回车键继续...}"
  read -r -p "$msg" _ || true
}

require_root() {
  if [ "$EUID" -ne 0 ]; then
    echo "错误：请使用 root 或 sudo 运行此脚本。"
    exit 1
  fi
}

check_os() {
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    if [ "${ID:-}" != "debian" ]; then
      echo "提示：当前系统为 ${PRETTY_NAME:-未知}，本脚本主要针对 Debian 12 设计，将继续尝试运行。"
    fi
  fi
}

apt_updated=0
apt_install_pkg() {
  local pkg="$1"
  if ! command -v apt-get &>/dev/null; then
    echo "错误：未找到 apt-get，无法自动安装 ${pkg}，请手动安装后重试。"
    exit 1
  fi
  if [ "$apt_updated" -eq 0 ]; then
    echo "正在更新 apt 软件源..."
    if ! DEBIAN_FRONTEND=noninteractive apt-get update -qq; then
      echo "错误：apt-get update 失败，请检查网络或软件源配置。"
      exit 1
    fi
    apt_updated=1
  fi
  echo "正在安装依赖：${pkg}..."
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg"; then
    echo "错误：安装 ${pkg} 失败。"
    exit 1
  fi
}

detect_compose_cmd() {
  if docker compose version &>/dev/null; then
    COMPOSE_CMD=(docker compose)
    return 0
  fi
  if command -v docker-compose &>/dev/null; then
    COMPOSE_CMD=(docker-compose)
    return 0
  fi
  return 1
}

compose_cmd() {
  "${COMPOSE_CMD[@]}" "$@"
}

check_dependencies() {
  # 基础依赖：curl / ca-certificates / jq
  if ! command -v curl &>/dev/null; then
    apt_install_pkg ca-certificates
    apt_install_pkg curl
  fi
  if ! command -v jq &>/dev/null; then
    apt_install_pkg jq
  fi

  # 编辑器检查（Debian 12 minimal 可能缺少 nano）
  if [ -z "${EDITOR:-}" ] && ! command -v nano &>/dev/null && ! command -v vim &>/dev/null && ! command -v vi &>/dev/null; then
    apt_install_pkg nano
  fi

  # 检查并安装 Docker
  if ! command -v docker &>/dev/null; then
    echo "未检测到 Docker，正在安装..."
    if ! curl -fsSL https://get.docker.com | sh; then
      echo "错误：Docker 安装失败，请检查网络连接。"
      exit 1
    fi
    if ! command -v docker &>/dev/null; then
      echo "错误：Docker 安装后仍未检测到 docker 命令。"
      exit 1
    fi
    echo "Docker 安装完成。"
  fi

  # 确保 Docker 服务运行
  if ! docker info &>/dev/null; then
    if command -v systemctl &>/dev/null; then
      echo "Docker 服务未运行，正在启动..."
      systemctl enable --now docker &>/dev/null || true
    fi
    if ! docker info &>/dev/null; then
      echo "错误：Docker 守护进程未运行或无法访问，请检查 systemctl status docker。"
      exit 1
    fi
  fi

  # 检查 Docker Compose
  if ! detect_compose_cmd; then
    echo "未检测到 docker compose，正在尝试安装 docker-compose-plugin..."
    apt_install_pkg docker-compose-plugin
    if ! detect_compose_cmd; then
      echo "错误：无法使用 docker compose，请手动安装 docker-compose-plugin。"
      exit 1
    fi
  fi
}

ensure_credentials_file() {
  mkdir -p "$SOGA_DIR"
  chmod 700 "$SOGA_DIR" 2>/dev/null || true
  if [ ! -f "$CREDENTIALS_FILE" ] || [ ! -s "$CREDENTIALS_FILE" ]; then
    echo '[]' > "$CREDENTIALS_FILE"
    chmod 600 "$CREDENTIALS_FILE"
    return 0
  fi
  if ! jq -e 'type == "array"' "$CREDENTIALS_FILE" &>/dev/null; then
    echo "错误：凭证文件 ${CREDENTIALS_FILE} 格式损坏（非 JSON 数组），请检查或修复后再操作。"
    return 1
  fi
  chmod 600 "$CREDENTIALS_FILE" 2>/dev/null || true
  return 0
}

# 将 key=value 格式化为 YAML 单引号字符串，并转义 Docker Compose 的 $ 符号
yaml_compose_kv() {
  local key="$1"
  local val="$2"
  local escaped="${key}=${val}"
  escaped="${escaped//$/\$\$}"
  escaped="${escaped//\'/\'\'}"
  printf "'%s'" "$escaped"
}

mask_secret() {
  local secret="$1"
  local len="${#secret}"
  if [ "$len" -le 4 ]; then
    printf '****'
  elif [ "$len" -le 8 ]; then
    printf '%s****' "${secret:0:2}"
  else
    printf '%s****%s' "${secret:0:4}" "${secret: -4}"
  fi
}

get_compose_field() {
  local file="$1"
  local field="$2"
  awk -v f="$field" '
    $0 ~ "^[[:space:]]*" f ":[[:space:]]*" {
      line = $0
      sub(/\r$/, "", line)
      sub("^[[:space:]]*" f ":[[:space:]]*", "", line)
      sub(/[[:space:]]*(#.*)?$/, "", line)
      gsub(/^["'\'']|["'\'']$/, "", line)
      print line
      exit
    }
  ' "$file"
}

get_compose_node_ids() {
  local file="$1"
  awk '
    /^[[:space:]]*-[[:space:]]*["'\'']?node_id=/ {
      line = $0
      sub(/\r$/, "", line)
      sub(/^[[:space:]]*-[[:space:]]*["'\'']?node_id=/, "", line)
      sub(/["'\'']?[[:space:]]*(#.*)?$/, "", line)
      print line
      exit
    }
  ' "$file"
}

has_compose_node_id_line() {
  local file="$1"
  grep -Eq '^[[:space:]]*-[[:space:]]*["'\'']?node_id=' "$file"
}

set_compose_node_ids() {
  local file="$1"
  local new_ids="$2"
  local tmp_file
  tmp_file=$(mktemp) || return 1
  if awk -v val="$new_ids" '
    !done && /^[[:space:]]*-[[:space:]]*["'\'']?node_id=/ {
      match($0, /^[[:space:]]*-[[:space:]]*/)
      prefix = substr($0, RSTART, RLENGTH)
      print prefix "node_id=" val
      done = 1
      next
    }
    { print }
    END { if (!done) exit 2 }
  ' "$file" > "$tmp_file"; then
    mv "$tmp_file" "$file"
    return 0
  else
    rm -f "$tmp_file"
    return 1
  fi
}

set_compose_image() {
  local file="$1"
  local new_image="$2"
  local tmp_file
  tmp_file=$(mktemp) || return 1
  if awk -v img="$new_image" '
    !done && /^[[:space:]]*image:[[:space:]]*/ {
      match($0, /^[[:space:]]*image:[[:space:]]*/)
      prefix = substr($0, RSTART, RLENGTH)
      print prefix img
      done = 1
      next
    }
    { print }
    END { if (!done) exit 2 }
  ' "$file" > "$tmp_file"; then
    mv "$tmp_file" "$file"
    return 0
  else
    rm -f "$tmp_file"
    return 1
  fi
}

get_editor() {
  if [ -n "${EDITOR:-}" ] && command -v "$EDITOR" &>/dev/null; then
    echo "$EDITOR"
  elif command -v nano &>/dev/null; then
    echo "nano"
  elif command -v vim &>/dev/null; then
    echo "vim"
  elif command -v vi &>/dev/null; then
    echo "vi"
  else
    return 1
  fi
}

# 获取已安装的实例目录名列表（仅包含存在 docker-compose.yml 的子目录，按名称排序）
list_instance_names() {
  if [ ! -d "$SOGA_DIR" ]; then
    return 0
  fi
  local dir
  while IFS= read -r -d $'\0' dir; do
    if [ -f "$dir/docker-compose.yml" ]; then
      basename "$dir"
    fi
  done < <(find "$SOGA_DIR" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
}

# 选择服务实例，成功时设置全局变量 COMPOSE_FILE
choose_compose() {
  COMPOSE_FILE=""
  local service_dirs=()
  local name
  while IFS= read -r name; do
    [ -n "$name" ] && service_dirs+=("$name")
  done < <(list_instance_names)

  if [ "${#service_dirs[@]}" -eq 0 ]; then
    echo "未找到任何 Soga 服务实例。"
    return 1
  fi

  echo ">>> 请选择一个 Soga 服务实例:"
  local i=0
  local dir compose_path node_ids
  for dir in "${service_dirs[@]}"; do
    compose_path="$SOGA_DIR/$dir/docker-compose.yml"
    node_ids=$(get_compose_node_ids "$compose_path")
    printf "  %d) %s (node_id: %s)\n" "$((i + 1))" "$dir" "${node_ids:-空}"
    i=$((i + 1))
  done
  echo "  0) 取消返回"

  local choice
  read -r -p "请输入选择的编号: " choice
  if [ "$choice" = "0" ]; then
    echo "已取消。"
    return 1
  fi
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#service_dirs[@]}" ]; then
    echo "无效的选择。"
    return 1
  fi

  local selected_instance="${service_dirs[$((choice - 1))]}"
  COMPOSE_FILE="$SOGA_DIR/$selected_instance/docker-compose.yml"

  if [ ! -f "$COMPOSE_FILE" ]; then
    echo "错误：找不到 Compose 文件: $COMPOSE_FILE"
    COMPOSE_FILE=""
    return 1
  fi

  return 0
}

# ---------------------------------------------------------------------------
# 2. 管理 API 凭证
# ---------------------------------------------------------------------------

list_credentials() {
  ensure_credentials_file || return 1
  local count
  count=$(jq 'length' "$CREDENTIALS_FILE")
  echo ">>> 可用的 API 凭证:"
  if [ "$count" -eq 0 ]; then
    echo "没有找到任何凭证。"
    return 1
  fi
  local i name url key
  for ((i = 0; i < count; i++)); do
    name=$(jq -r ".[$i].name" "$CREDENTIALS_FILE")
    url=$(jq -r ".[$i].url" "$CREDENTIALS_FILE")
    key=$(jq -r ".[$i].key" "$CREDENTIALS_FILE")
    printf "  %d) %s | %s | Key: %s\n" "$((i + 1))" "$name" "$url" "$(mask_secret "$key")"
  done
  return 0
}

add_credential() {
  ensure_credentials_file || { pause_prompt; return; }

  local name url key
  read -r -p "请输入凭证名称 (例如 panel1): " name
  if [ -z "$name" ]; then
    echo "错误：名称不能为空。"
    pause_prompt
    return
  fi

  if jq -e --arg name "$name" '.[] | select(.name == $name)' "$CREDENTIALS_FILE" &>/dev/null; then
    echo "错误：名称为 '$name' 的凭证已存在。"
    pause_prompt
    return
  fi

  read -r -p "请输入 webapi_url (例如 https://example.com/): " url
  if [ -z "$url" ]; then
    echo "错误：URL 不能为空。"
    pause_prompt
    return
  fi
  if ! [[ "$url" =~ ^https?:// ]]; then
    echo "错误：URL 必须以 http:// 或 https:// 开头。"
    pause_prompt
    return
  fi
  if [[ "$url" != */ ]]; then
    url="${url}/"
    echo "提示：已自动在 URL 末尾补全 '/' -> $url"
  fi

  read -r -p "请输入 webapi_key: " key
  if [ -z "$key" ]; then
    echo "错误：Key 不能为空。"
    pause_prompt
    return
  fi

  local tmp_file
  tmp_file=$(mktemp) || { echo "错误：无法创建临时文件。"; pause_prompt; return; }
  if jq --arg name "$name" --arg url "$url" --arg key "$key" \
    '. += [{"name": $name, "url": $url, "key": $key}]' \
    "$CREDENTIALS_FILE" > "$tmp_file"; then
    chmod 600 "$tmp_file"
    mv "$tmp_file" "$CREDENTIALS_FILE"
    echo "凭证 '$name' 已添加。"
  else
    rm -f "$tmp_file"
    echo "错误：保存凭证失败。"
  fi
  pause_prompt
}

edit_credential() {
  if ! list_credentials; then
    pause_prompt
    return
  fi

  local choice len index
  read -r -p "请输入要编辑的凭证编号 (0 取消): " choice
  if [ "$choice" = "0" ]; then return; fi
  len=$(jq 'length' "$CREDENTIALS_FILE")
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$len" ]; then
    echo "无效的编号。"
    pause_prompt
    return
  fi

  index=$((choice - 1))
  local old_name old_url old_key new_url new_key
  old_name=$(jq -r ".[$index].name" "$CREDENTIALS_FILE")
  old_url=$(jq -r ".[$index].url" "$CREDENTIALS_FILE")
  old_key=$(jq -r ".[$index].key" "$CREDENTIALS_FILE")

  echo "正在编辑凭证: $old_name (直接回车保留原值)"
  read -r -p "新的 webapi_url [$old_url]: " new_url
  new_url="${new_url:-$old_url}"
  if ! [[ "$new_url" =~ ^https?:// ]]; then
    echo "错误：URL 必须以 http:// 或 https:// 开头。"
    pause_prompt
    return
  fi
  if [[ "$new_url" != */ ]]; then
    new_url="${new_url}/"
  fi

  read -r -p "新的 webapi_key [留空保留原值]: " new_key
  new_key="${new_key:-$old_key}"

  local tmp_file
  tmp_file=$(mktemp) || { echo "错误：无法创建临时文件。"; pause_prompt; return; }
  if jq --argjson idx "$index" --arg url "$new_url" --arg key "$new_key" \
    '.[$idx].url = $url | .[$idx].key = $key' \
    "$CREDENTIALS_FILE" > "$tmp_file"; then
    chmod 600 "$tmp_file"
    mv "$tmp_file" "$CREDENTIALS_FILE"
    echo "凭证 '$old_name' 已更新（注意：已安装的实例不会自动同步，请按需编辑其配置）。"
  else
    rm -f "$tmp_file"
    echo "错误：更新凭证失败。"
  fi
  pause_prompt
}

delete_credential() {
  if ! list_credentials; then
    pause_prompt
    return
  fi

  local choice len index cred_name confirm
  read -r -p "请输入要删除的凭证编号 (0 取消): " choice
  if [ "$choice" = "0" ]; then return; fi
  len=$(jq 'length' "$CREDENTIALS_FILE")
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$len" ]; then
    echo "无效的编号。"
    pause_prompt
    return
  fi

  index=$((choice - 1))
  cred_name=$(jq -r ".[$index].name" "$CREDENTIALS_FILE")
  read -r -p "确认删除凭证 '$cred_name'？(y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "操作已取消。"
    pause_prompt
    return
  fi

  local tmp_file
  tmp_file=$(mktemp) || { echo "错误：无法创建临时文件。"; pause_prompt; return; }
  if jq "del(.[$index])" "$CREDENTIALS_FILE" > "$tmp_file"; then
    chmod 600 "$tmp_file"
    mv "$tmp_file" "$CREDENTIALS_FILE"
    echo "凭证 '$cred_name' 已删除。"
  else
    rm -f "$tmp_file"
    echo "错误：删除凭证失败。"
  fi
  pause_prompt
}

manage_credentials() {
  while true; do
    clear
    echo "========================================="
    echo "            API 凭证管理"
    echo "========================================="
    echo "1) 添加凭证"
    echo "2) 列出凭证"
    echo "3) 编辑凭证"
    echo "4) 删除凭证"
    echo "0) 返回主菜单"
    echo "========================================="
    local cred_choice
    if ! read -r -p "请选择一个操作 [0-4]: " cred_choice; then
      break
    fi
    case "$cred_choice" in
      1) add_credential ;;
      2) list_credentials; echo; pause_prompt ;;
      3) edit_credential ;;
      4) delete_credential ;;
      0) break ;;
      *) echo "无效选项，请重新输入。"; pause_prompt ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# 1. 安装 Soga
# ---------------------------------------------------------------------------

install_soga() {
  echo ">>> 安装 Soga..."

  if ! list_credentials; then
    echo "没有可用的 API 凭证，请先在菜单 2 中添加。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local choice len index
  read -r -p "请选择要使用的 API 凭证编号 (0 取消): " choice
  if [ "$choice" = "0" ]; then
    echo "已取消。"
    pause_prompt "按回车键返回菜单..."
    return
  fi
  len=$(jq 'length' "$CREDENTIALS_FILE")
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$len" ]; then
    echo "无效的编号。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  index=$((choice - 1))
  local webapi_url webapi_key
  webapi_url=$(jq -r ".[$index].url" "$CREDENTIALS_FILE")
  webapi_key=$(jq -r ".[$index].key" "$CREDENTIALS_FILE")

  local instance_name server_type panel_type soga_version service_name
  read -r -p "请输入此 Soga 实例的名称 (仅限字母/数字/._-，例如 us1): " instance_name
  if ! [[ "$instance_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
    echo "错误：实例名称无效（需以字母或数字开头，仅允许字母、数字、点、下划线、短横线）。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  read -r -p "请输入 server_type (如 ss/v2ray/trojan/vless/hysteria2): " server_type
  if ! [[ "$server_type" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
    echo "错误：server_type 无效。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  read -r -p "请输入面板类型 type (默认 xboard，如 xboard/v2board/sspanel): " panel_type
  panel_type="${panel_type:-xboard}"
  if ! [[ "$panel_type" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
    echo "错误：面板类型 type 无效。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  service_name="${instance_name}-${server_type}"

  if [ -d "$SOGA_DIR/$service_name" ]; then
    echo "错误：服务实例 '$service_name' 已存在。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  if docker ps -a --filter "name=^/${service_name}$" --format '{{.Names}}' | grep -Fx "$service_name" >/dev/null; then
    echo "错误：容器名称 '$service_name' 已存在，请使用其他名称。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  read -r -p "请输入 Soga 版本标签 (默认 latest): " soga_version
  soga_version="${soga_version:-latest}"
  if ! [[ "$soga_version" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    echo "错误：版本号格式无效。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  echo "提示：node_id 将先留空，安装完成后请使用「添加指定 Soga 的节点」功能添加。"

  mkdir -p "$SOGA_DIR/$service_name/data"
  COMPOSE_FILE="$SOGA_DIR/$service_name/docker-compose.yml"

  local localtime_mount=""
  if [ -f /usr/share/zoneinfo/Asia/Singapore ]; then
    localtime_mount="      - /usr/share/zoneinfo/Asia/Singapore:/etc/localtime:ro"
  fi

  local yaml_url yaml_key
  yaml_url=$(yaml_compose_kv "webapi_url" "$webapi_url")
  yaml_key=$(yaml_compose_kv "webapi_key" "$webapi_key")

  {
    echo "services:"
    echo "  soga:"
    echo "    image: ${DEFAULT_IMAGE_REPO}:${soga_version}"
    echo "    container_name: ${service_name}"
    echo "    restart: always"
    echo "    network_mode: host"
    echo "    volumes:"
    echo "      - ${SOGA_DIR}/${service_name}/data:/etc/soga"
    if [ -n "$localtime_mount" ]; then
      echo "$localtime_mount"
    fi
    echo "    environment:"
    echo "      - TZ=Asia/Singapore"
    echo "      - type=${panel_type}"
    echo "      - server_type=${server_type}"
    echo "      - api=webapi"
    echo "      - ${yaml_url}"
    echo "      - ${yaml_key}"
    echo "      - node_id="
    echo "      - forbidden_bit_torrent=false"
    echo "      - log_level=debug"
    echo "      - default_dns=8.8.8.8,8.8.4.4"
    echo "      - dns_strategy=ipv4_only"
  } > "$COMPOSE_FILE"
  chmod 600 "$COMPOSE_FILE"

  echo "配置文件已生成：$COMPOSE_FILE"
  echo "正在启动 Soga 服务..."
  if compose_cmd -f "$COMPOSE_FILE" up -d; then
    echo "安装并启动完成。"
  else
    echo "错误：启动 Soga 服务失败，请检查镜像版本、网络或配置文件 ($COMPOSE_FILE)。"
  fi
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 3. 编辑指定 Soga 的配置
# ---------------------------------------------------------------------------

edit_soga() {
  echo ">>> 编辑指定 Soga 的配置"
  if ! choose_compose; then
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local editor
  if ! editor=$(get_editor); then
    echo "错误：未找到可用的文本编辑器 (nano/vim/vi)，请先安装。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local backup_file
  backup_file=$(mktemp) || { echo "错误：无法创建备份文件。"; pause_prompt "按回车键返回菜单..."; return; }
  cp -p "$COMPOSE_FILE" "$backup_file"

  while true; do
    echo "使用 ${editor} 编辑文件：$COMPOSE_FILE"
    "$editor" "$COMPOSE_FILE"

    if compose_cmd -f "$COMPOSE_FILE" config -q &>/dev/null; then
      break
    fi

    echo "错误：docker-compose.yml 语法校验失败："
    compose_cmd -f "$COMPOSE_FILE" config -q || true
    local ans
    read -r -p "是否重新编辑？(Y=重新编辑 / n=恢复备份并取消): " ans
    if [[ "$ans" == "n" || "$ans" == "N" ]]; then
      mv "$backup_file" "$COMPOSE_FILE"
      echo "已恢复修改前的配置。"
      pause_prompt "按回车键返回菜单..."
      return
    fi
  done

  rm -f "$backup_file"
  echo "配置已保存，正在应用变更..."
  if compose_cmd -f "$COMPOSE_FILE" up -d; then
    echo "配置已生效。"
  else
    echo "错误：应用配置失败，请检查日志。"
  fi
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 4. 重启指定 Soga 的服务
# ---------------------------------------------------------------------------

restart_soga() {
  echo ">>> 重启指定 Soga 的服务"
  if ! choose_compose; then
    pause_prompt "按回车键返回菜单..."
    return
  fi

  echo "正在重启服务：$COMPOSE_FILE"
  if compose_cmd -f "$COMPOSE_FILE" restart; then
    echo "服务已重启。"
  else
    echo "错误：服务重启失败。"
  fi
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 5. 添加指定 Soga 的节点
# ---------------------------------------------------------------------------

add_node() {
  echo ">>> 添加指定 Soga 的节点"
  if ! choose_compose; then
    pause_prompt "按回车键返回菜单..."
    return
  fi

  if ! has_compose_node_id_line "$COMPOSE_FILE"; then
    echo "错误：在 $COMPOSE_FILE 中未找到 node_id= 配置项，请先手动编辑配置。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local current_node_id
  current_node_id=$(get_compose_node_ids "$COMPOSE_FILE")
  echo "当前已配置的 node_id: ${current_node_id:-空}"

  local input_ids
  read -r -p "请输入要添加的 node_id (支持单个或多个英文逗号分隔，例如 1 或 1,2,3): " input_ids
  input_ids="${input_ids//[[:space:]]/}"
  if [ -z "$input_ids" ]; then
    echo "错误：node_id 不能为空。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local existing_list=()
  if [ -n "$current_node_id" ]; then
    IFS=',' read -r -a existing_list <<< "$current_node_id"
  fi

  local add_list=()
  IFS=',' read -r -a add_list <<< "$input_ids"

  local id existing found added_count=0
  for id in "${add_list[@]}"; do
    if ! [[ "$id" =~ ^[0-9]+$ ]]; then
      echo "错误：无效的 node_id '$id'（必须为非负整数）。"
      pause_prompt "按回车键返回菜单..."
      return
    fi
  done

  for id in "${add_list[@]}"; do
    found=0
    for existing in "${existing_list[@]}"; do
      if [ "$existing" = "$id" ]; then
        found=1
        break
      fi
    done
    if [ "$found" -eq 1 ]; then
      echo "提示：node_id '$id' 已存在，已跳过。"
    else
      existing_list+=("$id")
      added_count=$((added_count + 1))
    fi
  done

  if [ "$added_count" -eq 0 ]; then
    echo "没有新增任何节点。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local new_node_id
  new_node_id=$(IFS=','; echo "${existing_list[*]}")
  if ! set_compose_node_ids "$COMPOSE_FILE" "$new_node_id"; then
    echo "错误：更新配置文件失败。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  echo "已更新 node_id 为: $new_node_id"
  echo "正在重启服务以应用新配置..."
  if compose_cmd -f "$COMPOSE_FILE" up -d; then
    echo "节点添加完成。"
  else
    echo "错误：配置已写入，但重启服务失败，请检查日志。"
  fi
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 6. 删除指定 Soga 的节点
# ---------------------------------------------------------------------------

delete_node() {
  echo ">>> 删除指定 Soga 的节点"
  if ! choose_compose; then
    pause_prompt "按回车键返回菜单..."
    return
  fi

  if ! has_compose_node_id_line "$COMPOSE_FILE"; then
    echo "错误：在 $COMPOSE_FILE 中未找到 node_id= 配置项。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local current_node_id
  current_node_id=$(get_compose_node_ids "$COMPOSE_FILE")
  if [ -z "$current_node_id" ]; then
    echo "当前没有配置任何 node_id。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  echo "当前已配置的 node_id: $current_node_id"
  local input_ids
  read -r -p "请输入要删除的 node_id (支持单个或多个英文逗号分隔): " input_ids
  input_ids="${input_ids//[[:space:]]/}"
  if [ -z "$input_ids" ]; then
    echo "错误：node_id 不能为空。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local del_list=()
  IFS=',' read -r -a del_list <<< "$input_ids"
  local del_id
  for del_id in "${del_list[@]}"; do
    if ! [[ "$del_id" =~ ^[0-9]+$ ]]; then
      echo "错误：无效的 node_id '$del_id'（必须为非负整数）。"
      pause_prompt "按回车键返回菜单..."
      return
    fi
  done

  local existing_list=()
  IFS=',' read -r -a existing_list <<< "$current_node_id"

  local new_node_ids=()
  local existing should_delete removed_count=0
  for existing in "${existing_list[@]}"; do
    should_delete=0
    for del_id in "${del_list[@]}"; do
      if [ "$existing" = "$del_id" ]; then
        should_delete=1
        break
      fi
    done
    if [ "$should_delete" -eq 1 ]; then
      removed_count=$((removed_count + 1))
    else
      new_node_ids+=("$existing")
    fi
  done

  if [ "$removed_count" -eq 0 ]; then
    echo "未找到要删除的 node_id。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local new_node_id
  new_node_id=$(IFS=','; echo "${new_node_ids[*]}")
  if ! set_compose_node_ids "$COMPOSE_FILE" "$new_node_id"; then
    echo "错误：更新配置文件失败。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  echo "已更新 node_id 为: ${new_node_id:-空}"
  echo "正在重启服务以应用新配置..."
  if compose_cmd -f "$COMPOSE_FILE" up -d; then
    echo "节点删除完成。"
  else
    echo "错误：配置已写入，但重启服务失败，请检查日志。"
  fi
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 7. 检查已装 Soga 的服务状态
# ---------------------------------------------------------------------------

check_services() {
  echo ">>> 检查已装 Soga 的服务状态..."
  echo ""

  local service_dirs=()
  local name
  while IFS= read -r name; do
    [ -n "$name" ] && service_dirs+=("$name")
  done < <(list_instance_names)

  if [ "${#service_dirs[@]}" -eq 0 ]; then
    echo "未找到任何已安装的 Soga 配置实例 ($SOGA_DIR)。"
  else
    printf "%-22s %-22s %-24s %-16s %s\n" "实例名称" "容器名称" "镜像" "node_id" "容器状态"
    printf "%-22s %-22s %-24s %-16s %s\n" "----------------------" "----------------------" "------------------------" "----------------" "--------------------"
    local dir compose_path cname image node_ids status
    for dir in "${service_dirs[@]}"; do
      compose_path="$SOGA_DIR/$dir/docker-compose.yml"
      cname=$(get_compose_field "$compose_path" "container_name")
      image=$(get_compose_field "$compose_path" "image")
      node_ids=$(get_compose_node_ids "$compose_path")
      if [ -n "$cname" ]; then
        status=$(docker ps -a --filter "name=^/${cname}$" --format '{{.Status}}' 2>/dev/null | head -n 1)
      else
        status=""
      fi
      printf "%-22s %-22s %-24s %-16s %s\n" \
        "$dir" \
        "${cname:--}" \
        "${image:--}" \
        "${node_ids:-空}" \
        "${status:-未创建}"
    done
  fi

  echo ""
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 8. 更新/修改指定 Soga 的版本
# ---------------------------------------------------------------------------

update_soga() {
  echo ">>> 更新/修改指定 Soga 的版本..."
  if ! choose_compose; then
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local current_image image_repo
  current_image=$(get_compose_field "$COMPOSE_FILE" "image")
  if [ -z "$current_image" ]; then
    echo "错误：无法从 $COMPOSE_FILE 中解析当前镜像。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  if [[ "${current_image##*/}" == *:* ]]; then
    image_repo="${current_image%:*}"
  else
    image_repo="$current_image"
  fi
  image_repo="${image_repo:-$DEFAULT_IMAGE_REPO}"

  echo "当前镜像: $current_image"
  local new_version
  read -r -p "请输入新的 Soga 版本标签 (留空则重新拉取当前标签最新镜像，例如 latest 或 2.12.0): " new_version

  local backup_file
  backup_file=$(mktemp) || { echo "错误：无法创建备份文件。"; pause_prompt "按回车键返回菜单..."; return; }
  cp -p "$COMPOSE_FILE" "$backup_file"

  if [ -n "$new_version" ]; then
    if ! [[ "$new_version" =~ ^[a-zA-Z0-9._-]+$ ]]; then
      rm -f "$backup_file"
      echo "错误：版本标签格式无效。"
      pause_prompt "按回车键返回菜单..."
      return
    fi
    if ! set_compose_image "$COMPOSE_FILE" "${image_repo}:${new_version}"; then
      rm -f "$backup_file"
      echo "错误：修改镜像版本失败。"
      pause_prompt "按回车键返回菜单..."
      return
    fi
    echo "目标镜像已设置为: ${image_repo}:${new_version}"
  fi

  echo "正在拉取 Soga 镜像..."
  if ! compose_cmd -f "$COMPOSE_FILE" pull; then
    echo "错误：拉取镜像失败，已自动回滚 docker-compose.yml 至修改前状态。"
    mv "$backup_file" "$COMPOSE_FILE"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  echo "正在重建并启动服务..."
  if ! compose_cmd -f "$COMPOSE_FILE" up -d; then
    echo "错误：启动服务失败，请检查日志（原配置已备份于 $backup_file）。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  rm -f "$backup_file"
  echo "Soga 更新/修改版本完成。"
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 9. 删除指定 Soga 的服务
# ---------------------------------------------------------------------------

delete_soga_instance() {
  echo ">>> 删除指定 Soga 的服务..."
  if ! choose_compose; then
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local soga_instance_dir instance_name confirm
  soga_instance_dir=$(dirname "$COMPOSE_FILE")
  instance_name=$(basename "$soga_instance_dir")

  read -r -p "!!! 警告：此操作将停止并删除服务实例 '$instance_name' 的容器与配置目录，且无法恢复。是否继续？(y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "操作已取消。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  echo "正在停止并删除容器 ($instance_name)..."
  compose_cmd -f "$COMPOSE_FILE" down --remove-orphans || echo "警告：停止容器时出现错误，将继续清理目录。"

  if [ -n "$instance_name" ] && [ "$soga_instance_dir" = "$SOGA_DIR/$instance_name" ] && [ -d "$soga_instance_dir" ]; then
    rm -rf "$soga_instance_dir"
    echo "配置目录 $soga_instance_dir 已删除。"
  fi

  echo "Soga 服务 '$instance_name' 已删除。"
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 10. 查看指定 Soga 的 docker-compose.yml 配置
# ---------------------------------------------------------------------------

view_soga_compose() {
  echo ">>> 查看指定 Soga 的 docker-compose.yml 配置"
  if ! choose_compose; then
    pause_prompt "按回车键返回菜单..."
    return
  fi

  echo "文件路径：$COMPOSE_FILE"
  echo "-----------------------------------------"
  cat "$COMPOSE_FILE"
  echo "-----------------------------------------"
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 11. 查看指定 Soga 的日志
# ---------------------------------------------------------------------------

view_soga_logs() {
  echo ">>> 查看指定 Soga 的日志..."
  if ! choose_compose; then
    pause_prompt "按回车键返回菜单..."
    return
  fi

  local instance_name
  instance_name=$(basename "$(dirname "$COMPOSE_FILE")")
  echo "正在显示实例 '$instance_name' 最近 100 行实时日志 (按 Ctrl+C 停止并返回菜单)..."

  # 捕获 SIGINT，使 Ctrl+C 仅结束日志查看而不退出主脚本
  trap 'echo ""' INT
  compose_cmd -f "$COMPOSE_FILE" logs --tail 100 -f || true
  trap - INT

  echo "日志查看已停止。"
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 12. 删除全部
# ---------------------------------------------------------------------------

delete_all_soga() {
  local confirm
  read -r -p "!!! 警告：此操作将删除所有 Soga 容器、配置目录以及 API 凭证 ($SOGA_DIR)，且无法恢复。是否继续？(y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "操作已取消。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  if [ ! -d "$SOGA_DIR" ]; then
    echo "Soga 配置目录 ($SOGA_DIR) 不存在，无需操作。"
    pause_prompt "按回车键返回菜单..."
    return
  fi

  echo ">>> 正在停止并删除所有 Soga 服务容器..."
  local compose_file
  while IFS= read -r -d $'\0' compose_file; do
    echo "正在处理 $compose_file..."
    compose_cmd -f "$compose_file" down -v --remove-orphans || echo "警告：处理 $compose_file 时出错，将继续。"
  done < <(find "$SOGA_DIR" -maxdepth 2 -name "docker-compose.yml" -print0)

  echo ">>> 正在清理未使用的 ${DEFAULT_IMAGE_REPO} 镜像..."
  local img_ids
  img_ids=$(docker images -q "$DEFAULT_IMAGE_REPO" 2>/dev/null | sort -u)
  if [ -n "$img_ids" ]; then
    # shellcheck disable=SC2086
    docker rmi $img_ids 2>/dev/null || echo "提示：部分镜像可能仍被其他容器占用，已跳过。"
  fi

  echo ">>> 正在删除 Soga 配置目录 ($SOGA_DIR)..."
  rm -rf "$SOGA_DIR"

  echo "所有 Soga 服务、配置及凭证已删除。"
  pause_prompt "按回车键返回菜单..."
}

# ---------------------------------------------------------------------------
# 主菜单与入口
# ---------------------------------------------------------------------------

show_menu() {
  clear
  echo "========================================="
  echo "          Soga 后端管理脚本"
  echo "========================================="
  echo " 1) 安装 Soga"
  echo " 2) 管理 API 凭证"
  echo " 3) 编辑指定 Soga 的配置"
  echo " 4) 重启指定 Soga 的服务"
  echo " 5) 添加指定 Soga 的节点"
  echo " 6) 删除指定 Soga 的节点"
  echo " 7) 检查已装 Soga 的服务状态"
  echo " 8) 更新/修改指定 Soga 的版本"
  echo " 9) 删除指定 Soga 的服务"
  echo "10) 查看指定 Soga 的 docker-compose.yml 配置"
  echo "11) 查看指定 Soga 的日志"
  echo "12) 删除全部"
  echo " 0) 退出"
  echo "========================================="
}

main() {
  require_root
  check_os
  check_dependencies
  ensure_credentials_file || exit 1

  while true; do
    show_menu
    local choice
    if ! read -r -p "请输入选项 [0-12]: " choice; then
      echo ""
      echo "退出脚本。"
      exit 0
    fi
    case "$choice" in
      1)  install_soga ;;
      2)  manage_credentials ;;
      3)  edit_soga ;;
      4)  restart_soga ;;
      5)  add_node ;;
      6)  delete_node ;;
      7)  check_services ;;
      8)  update_soga ;;
      9)  delete_soga_instance ;;
      10) view_soga_compose ;;
      11) view_soga_logs ;;
      12) delete_all_soga ;;
      0)  echo "退出脚本。"; exit 0 ;;
      *)  echo "无效选项，请重新输入。"; pause_prompt ;;
    esac
  done
}

# 仅在直接执行脚本时运行 main，方便 source 进行单元测试
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
