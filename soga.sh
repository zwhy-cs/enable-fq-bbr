#!/bin/bash

# 确保以 root 权限运行
if [ "$EUID" -ne 0 ]; then
  echo "请使用 root 或 sudo 运行此脚本"
  exit 1
fi

SOGA_DIR="${SOGA_DIR:-/etc/soga}"
CREDENTIALS_FILE="$SOGA_DIR/credentials.json"
COMPOSE_FILE=""
SELECTED_INSTANCE=""
APT_UPDATED=0

# ---------- 通用工具函数 ----------

pause() {
  read -r -p "按回车键继续..." _
}

pause_return() {
  read -r -p "按回车键返回菜单..." _
}

trim() {
  local val="$1"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  printf '%s' "$val"
}

mask_secret() {
  local secret="$1"
  local len=${#secret}
  if [ "$len" -le 8 ]; then
    printf '****'
  else
    printf '%s****%s' "${secret:0:4}" "${secret: -4}"
  fi
}

escape_compose_dollars() {
  local val="$1"
  printf '%s' "${val//\$/\$\$}"
}

pad_utf8() {
  local text="$1" target="$2"
  local chars bytes width pad
  chars=$(LC_ALL=C.UTF-8; printf '%d' "${#text}")
  bytes=$(LC_ALL=C; printf '%d' "${#text}")
  width=$(( (bytes + chars) / 2 ))
  pad=$(( target - width ))
  [ "$pad" -lt 1 ] && pad=1
  printf '%s%*s' "$text" "$pad" ""
}

apt_install_pkgs() {
  if ! command -v apt-get &> /dev/null; then
    echo "错误：当前系统不支持 apt-get，请在 Debian 12 上运行或手动安装依赖: $*"
    exit 1
  fi
  if [ "$APT_UPDATED" -eq 0 ]; then
    apt-get update -qq || {
      echo "错误：apt-get update 失败，请检查网络或软件源配置。"
      exit 1
    }
    APT_UPDATED=1
  fi
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" || {
    echo "错误：安装软件包失败: $*"
    exit 1
  }
}

# 检查并安装 Docker、Docker Compose 与 jq (适配 Debian 12)
check_dependencies() {
  if ! command -v jq &> /dev/null; then
    echo "未检测到 jq，正在安装..."
    apt_install_pkgs jq
    echo "jq 安装完成"
  fi

  if ! command -v docker &> /dev/null; then
    echo "未检测到 docker，正在安装..."
    if ! command -v curl &> /dev/null; then
      apt_install_pkgs curl ca-certificates
    fi
    if ! curl -fsSL https://get.docker.com | bash; then
      echo "错误：Docker 安装失败，请检查网络连接。"
      exit 1
    fi
    if command -v systemctl &> /dev/null && [ -d /run/systemd/system ]; then
      systemctl enable --now docker &> /dev/null || true
    fi
    echo "docker 安装完成"
  fi

  if ! docker info &> /dev/null; then
    if command -v systemctl &> /dev/null && [ -d /run/systemd/system ]; then
      echo "检测到 Docker 服务未运行，正在尝试启动..."
      systemctl start docker &> /dev/null || true
    fi
    if ! docker info &> /dev/null; then
      echo "错误：无法连接到 Docker 守护进程，请检查 Docker 服务状态 (systemctl status docker)。"
      exit 1
    fi
  fi

  if ! docker compose version &> /dev/null; then
    echo "未检测到 docker compose 插件，正在尝试安装..."
    apt_install_pkgs docker-compose-plugin
    if ! docker compose version &> /dev/null; then
      echo "错误：docker compose 不可用，请手动安装 docker-compose-plugin。"
      exit 1
    fi
  fi
}

# 初始化并校验凭证文件
init_credentials_file() {
  mkdir -p "$SOGA_DIR"
  if [ ! -f "$CREDENTIALS_FILE" ] || [ ! -s "$CREDENTIALS_FILE" ]; then
    printf '[]\n' > "$CREDENTIALS_FILE"
    chmod 600 "$CREDENTIALS_FILE"
    return 0
  fi

  if ! jq -e 'type == "array"' "$CREDENTIALS_FILE" > /dev/null 2>&1; then
    echo "错误：凭证文件 $CREDENTIALS_FILE 格式损坏，请检查或修复后再操作。"
    return 1
  fi
  chmod 600 "$CREDENTIALS_FILE"
  return 0
}

# 从 docker-compose.yml 读取顶层/服务字段 (如 image, container_name)
get_compose_field() {
  local file="$1"
  local field="$2"
  awk -v key="$field" '
    { sub(/\r$/, "") }
    $0 ~ "^[[:space:]]*" key ":[[:space:]]*" {
      sub("^[[:space:]]*" key ":[[:space:]]*", "")
      sub(/[[:space:]]+#.*$/, "")
      sub(/[[:space:]]+$/, "")
      if ((substr($0, 1, 1) == "\"" && substr($0, length($0), 1) == "\"") ||
          (substr($0, 1, 1) == "\047" && substr($0, length($0), 1) == "\047")) {
        $0 = substr($0, 2, length($0) - 2)
      }
      print
      exit
    }
  ' "$file"
}

# 检查 docker-compose.yml 中是否存在指定环境变量键
has_compose_env_key() {
  local file="$1"
  local env_key="$2"
  awk -v key="$env_key" '
    { sub(/\r$/, "") }
    $0 ~ "^[[:space:]]*-[[:space:]]*[\"\047]?" key "=" {
      found = 1
      exit
    }
    END { exit(found ? 0 : 1) }
  ' "$file"
}

# 从 docker-compose.yml 读取指定环境变量值
get_compose_env_value() {
  local file="$1"
  local env_key="$2"
  awk -v key="$env_key" '
    { sub(/\r$/, "") }
    $0 ~ "^[[:space:]]*-[[:space:]]*[\"\047]?" key "=" {
      sub("^[[:space:]]*-[[:space:]]*", "")
      q = ""
      first = substr($0, 1, 1)
      if (first == "\"" || first == "\047") {
        q = first
        $0 = substr($0, 2)
      }
      sub("^" key "=", "")
      if (q != "") {
        sub(q "[[:space:]]*(#.*)?$", "")
      } else {
        sub(/[[:space:]]+#.*$/, "")
        sub(/[[:space:]]+$/, "")
      }
      print
      exit
    }
  ' "$file"
}

# 安全更新 docker-compose.yml 中的指定环境变量值
set_compose_env_value() {
  local file="$1"
  local env_key="$2"
  local new_val="$3"
  local temp_file
  temp_file=$(mktemp)

  if ! NEW_VAL="$new_val" awk -v key="$env_key" '
    { sub(/\r$/, "") }
    !done && $0 ~ "^[[:space:]]*-[[:space:]]*[\"\047]?" key "=" {
      match($0, /^[[:space:]]*-[[:space:]]*/)
      prefix = substr($0, RSTART, RLENGTH)
      print prefix key "=" ENVIRON["NEW_VAL"]
      done = 1
      next
    }
    { print }
    END { if (!done) exit 2 }
  ' "$file" > "$temp_file"; then
    rm -f "$temp_file"
    return 1
  fi

  mv "$temp_file" "$file"
  return 0
}

# 安全更新 docker-compose.yml 中的 image 字段
set_compose_image() {
  local file="$1"
  local new_image="$2"
  local temp_file
  temp_file=$(mktemp)

  if ! NEW_IMG="$new_image" awk '
    { sub(/\r$/, "") }
    !done && $0 ~ "^[[:space:]]*image:[[:space:]]*" {
      match($0, /^[[:space:]]*image:[[:space:]]*/)
      prefix = substr($0, RSTART, RLENGTH)
      print prefix ENVIRON["NEW_IMG"]
      done = 1
      next
    }
    { print }
    END { if (!done) exit 2 }
  ' "$file" > "$temp_file"; then
    rm -f "$temp_file"
    return 1
  fi

  mv "$temp_file" "$file"
  return 0
}

# 收集所有已安装的 Soga 实例目录名 (已排序)
collect_service_dirs() {
  SERVICE_DIRS=()
  if [ ! -d "$SOGA_DIR" ]; then
    return 0
  fi

  local dir_path
  while IFS= read -r -d $'\0' dir_path; do
    if [ -f "$dir_path/docker-compose.yml" ]; then
      SERVICE_DIRS+=("$(basename "$dir_path")")
    fi
  done < <(find "$SOGA_DIR" -mindepth 1 -maxdepth 1 -type d -print0 | LC_ALL=C sort -z)
}

# 选择服务实例对应的 compose 文件
# 返回值: 0=已选择, 1=错误/无实例, 2=用户取消
choose_compose() {
  COMPOSE_FILE=""
  SELECTED_INSTANCE=""
  collect_service_dirs

  if [ ${#SERVICE_DIRS[@]} -eq 0 ]; then
    echo "未找到任何 Soga 服务实例。"
    return 1
  fi

  echo ">>> 请选择一个服务实例:"
  local i=0
  local dir
  for dir in "${SERVICE_DIRS[@]}"; do
    i=$((i + 1))
    printf "%d) %s\n" "$i" "$dir"
  done
  echo "0) 取消并返回"

  local choice
  read -r -p "请输入选择的编号: " choice
  if [ "$choice" = "0" ] || [ -z "$choice" ]; then
    return 2
  fi
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#SERVICE_DIRS[@]}" ]; then
    echo "无效的选择。"
    return 1
  fi

  SELECTED_INSTANCE="${SERVICE_DIRS[$((choice - 1))]}"
  COMPOSE_FILE="$SOGA_DIR/$SELECTED_INSTANCE/docker-compose.yml"

  if [ ! -f "$COMPOSE_FILE" ]; then
    echo "错误：找不到 Compose 文件: $COMPOSE_FILE"
    return 1
  fi

  return 0
}

# 校验并规范化 URL
validate_and_normalize_url() {
  local raw_url
  raw_url=$(trim "$1")
  if [ -z "$raw_url" ]; then
    return 1
  fi
  if ! [[ "$raw_url" =~ ^https?://[^[:space:]]+$ ]]; then
    return 1
  fi
  if [[ "$raw_url" != */ ]]; then
    raw_url="${raw_url}/"
  fi
  printf '%s' "$raw_url"
  return 0
}

# 校验单个 node_id 格式
is_valid_node_id() {
  [[ "$1" =~ ^[a-zA-Z0-9_.:-]+$ ]]
}

# ---------- 2. API 凭证管理 ----------

list_credentials() {
  if ! init_credentials_file; then
    return 1
  fi

  local len
  len=$(jq 'length' "$CREDENTIALS_FILE")
  if [ "$len" -eq 0 ]; then
    echo "没有找到任何 API 凭证。"
    return 1
  fi

  echo ">>> 可用的 API 凭证:"
  local i=0
  local name url key masked
  while [ "$i" -lt "$len" ]; do
    name=$(jq -r ".[$i].name" "$CREDENTIALS_FILE")
    url=$(jq -r ".[$i].url" "$CREDENTIALS_FILE")
    key=$(jq -r ".[$i].key" "$CREDENTIALS_FILE")
    masked=$(mask_secret "$key")
    printf "%d) %s  |  %s  |  Key: %s\n" "$((i + 1))" "$name" "$url" "$masked"
    i=$((i + 1))
  done
  return 0
}

add_credential() {
  if ! init_credentials_file; then
    pause
    return
  fi

  local name url key normalized_url
  read -r -p "请输入凭证名称 (例如 user1): " name
  name=$(trim "$name")
  if [ -z "$name" ]; then
    echo "错误：名称不能为空。"
    pause
    return
  fi

  if jq -e --arg name "$name" 'any(.[]; .name == $name)' "$CREDENTIALS_FILE" > /dev/null; then
    echo "错误：名称为 '$name' 的凭证已存在。"
    pause
    return
  fi

  read -r -p "请输入 webapi_url (含 http:// 或 https://): " url
  if ! normalized_url=$(validate_and_normalize_url "$url"); then
    echo "错误：URL 格式无效，必须以 http:// 或 https:// 开头且不含空格。"
    pause
    return
  fi
  if [ "$normalized_url" != "$(trim "$url")" ]; then
    echo "提示：已自动补全末尾斜杠 -> $normalized_url"
  fi

  read -r -p "请输入 webapi_key: " key
  key=$(trim "$key")
  if [ -z "$key" ]; then
    echo "错误：Key 不能为空。"
    pause
    return
  fi

  local temp_file
  temp_file=$(mktemp)
  if jq --arg name "$name" --arg url "$normalized_url" --arg key "$key" \
    '. += [{"name": $name, "url": $url, "key": $key}]' \
    "$CREDENTIALS_FILE" > "$temp_file"; then
    chmod 600 "$temp_file"
    mv "$temp_file" "$CREDENTIALS_FILE"
    echo "凭证 '$name' 已添加。"
  else
    rm -f "$temp_file"
    echo "错误：保存凭证失败。"
  fi
  pause
}

edit_credential() {
  if ! list_credentials; then
    pause
    return
  fi
  echo "0) 取消并返回"

  local choice len index
  read -r -p "请输入要编辑的凭证编号: " choice
  if [ "$choice" = "0" ] || [ -z "$choice" ]; then
    return
  fi
  len=$(jq 'length' "$CREDENTIALS_FILE")
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$len" ]; then
    echo "错误：无效的编号。"
    pause
    return
  fi

  index=$((choice - 1))
  local old_name old_url old_key
  old_name=$(jq -r ".[$index].name" "$CREDENTIALS_FILE")
  old_url=$(jq -r ".[$index].url" "$CREDENTIALS_FILE")
  old_key=$(jq -r ".[$index].key" "$CREDENTIALS_FILE")

  echo "直接按回车可保留原值。"
  local new_name new_url new_key normalized_url

  read -r -p "新凭证名称 [当前: $old_name]: " new_name
  new_name=$(trim "$new_name")
  if [ -z "$new_name" ]; then
    new_name="$old_name"
  elif [ "$new_name" != "$old_name" ]; then
    if jq -e --arg name "$new_name" 'any(.[]; .name == $name)' "$CREDENTIALS_FILE" > /dev/null; then
      echo "错误：名称为 '$new_name' 的凭证已存在。"
      pause
      return
    fi
  fi

  read -r -p "新 webapi_url [当前: $old_url]: " new_url
  new_url=$(trim "$new_url")
  if [ -z "$new_url" ]; then
    normalized_url="$old_url"
  else
    if ! normalized_url=$(validate_and_normalize_url "$new_url"); then
      echo "错误：URL 格式无效，必须以 http:// 或 https:// 开头且不含空格。"
      pause
      return
    fi
    if [ "$normalized_url" != "$new_url" ]; then
      echo "提示：已自动补全末尾斜杠 -> $normalized_url"
    fi
  fi

  read -r -p "新 webapi_key [当前: $(mask_secret "$old_key")]: " new_key
  new_key=$(trim "$new_key")
  if [ -z "$new_key" ]; then
    new_key="$old_key"
  fi

  local temp_file
  temp_file=$(mktemp)
  if jq --argjson idx "$index" --arg name "$new_name" --arg url "$normalized_url" --arg key "$new_key" \
    '.[$idx] = {"name": $name, "url": $url, "key": $key}' \
    "$CREDENTIALS_FILE" > "$temp_file"; then
    chmod 600 "$temp_file"
    mv "$temp_file" "$CREDENTIALS_FILE"
    echo "凭证 '$new_name' 已更新。"
  else
    rm -f "$temp_file"
    echo "错误：更新凭证失败。"
  fi
  pause
}

delete_credential() {
  if ! list_credentials; then
    pause
    return
  fi
  echo "0) 取消并返回"

  local choice len index cred_name confirm
  read -r -p "请输入要删除的凭证编号: " choice
  if [ "$choice" = "0" ] || [ -z "$choice" ]; then
    return
  fi
  len=$(jq 'length' "$CREDENTIALS_FILE")
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$len" ]; then
    echo "错误：无效的编号。"
    pause
    return
  fi

  index=$((choice - 1))
  cred_name=$(jq -r ".[$index].name" "$CREDENTIALS_FILE")
  read -r -p "确认删除凭证 '$cred_name'？(y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "操作已取消。"
    pause
    return
  fi

  local temp_file
  temp_file=$(mktemp)
  if jq "del(.[$index])" "$CREDENTIALS_FILE" > "$temp_file"; then
    chmod 600 "$temp_file"
    mv "$temp_file" "$CREDENTIALS_FILE"
    echo "凭证 '$cred_name' 已删除。"
  else
    rm -f "$temp_file"
    echo "错误：删除凭证失败。"
  fi
  pause
}

manage_credentials() {
  local cred_choice
  while true; do
    clear
    echo "========================================="
    echo "            API 凭证管理"
    echo "========================================="
    echo "1) 添加凭证"
    echo "2) 查看凭证列表"
    echo "3) 编辑凭证"
    echo "4) 删除凭证"
    echo "0) 返回主菜单"
    echo "========================================="
    read -r -p "请选择一个操作 [0-4]: " cred_choice || break
    case "$cred_choice" in
      1) add_credential ;;
      2) list_credentials; echo; pause ;;
      3) edit_credential ;;
      4) delete_credential ;;
      0) break ;;
      *) echo "无效选项，请重新输入。"; pause ;;
    esac
  done
}

# ---------- 1. 安装 Soga ----------

install_soga() {
  echo ">>> 安装 Soga..."

  if ! list_credentials; then
    echo "请先通过 '管理 API 凭证' 添加至少一个凭证。"
    pause_return
    return
  fi
  echo "0) 取消并返回"

  local choice len index
  read -r -p "请选择要使用的 API 凭证编号: " choice
  if [ "$choice" = "0" ] || [ -z "$choice" ]; then
    return
  fi

  len=$(jq 'length' "$CREDENTIALS_FILE")
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$len" ]; then
    echo "错误：无效的编号。"
    pause_return
    return
  fi

  index=$((choice - 1))
  local webapi_url webapi_key
  webapi_url=$(jq -r ".[$index].url" "$CREDENTIALS_FILE")
  webapi_key=$(jq -r ".[$index].key" "$CREDENTIALS_FILE")

  local instance_name server_type service_name soga_version init_node_input
  read -r -p "请输入此 Soga 实例名称 (例如 us01，仅允许字母/数字/._-): " instance_name
  instance_name=$(trim "$instance_name")
  if [ -z "$instance_name" ] || ! [[ "$instance_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
    echo "错误：实例名称无效，必须以字母或数字开头，仅允许包含字母、数字、点、下划线和连字符。"
    pause_return
    return
  fi

  read -r -p "请输入 server_type (如 ss/v2ray/trojan/vless/hysteria/tuic): " server_type
  server_type=$(trim "$server_type")
  if [ -z "$server_type" ] || ! [[ "$server_type" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    echo "错误：server_type 无效，仅允许包含字母、数字、下划线和连字符。"
    pause_return
    return
  fi

  service_name="${instance_name}-${server_type}"

  if [ -d "$SOGA_DIR/$service_name" ]; then
    echo "错误：服务实例 '$service_name' 已存在。"
    pause_return
    return
  fi

  if docker ps -a --format '{{.Names}}' | grep -Fxq "$service_name"; then
    echo "错误：Docker 容器名称 '$service_name' 已存在，请使用其他名称。"
    pause_return
    return
  fi

  read -r -p "请输入 Soga 版本 (默认为 latest): " soga_version
  soga_version=$(trim "$soga_version")
  soga_version=${soga_version:-latest}
  if ! [[ "$soga_version" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    echo "错误：版本号格式无效。"
    pause_return
    return
  fi

  read -r -p "请输入初始 node_id (多个用逗号分隔，留空可稍后通过\"添加节点\"添加): " init_node_input
  init_node_input=$(trim "$init_node_input")
  local init_node_id=""
  if [ -n "$init_node_input" ]; then
    local raw_ids=() valid_ids=() item id_trimmed exists existing
    IFS=',' read -r -a raw_ids <<< "$init_node_input"
    for item in "${raw_ids[@]}"; do
      id_trimmed=$(trim "$item")
      [ -z "$id_trimmed" ] && continue
      if ! is_valid_node_id "$id_trimmed"; then
        echo "错误：无效的 node_id '$id_trimmed'。"
        pause_return
        return
      fi
      exists=0
      for existing in "${valid_ids[@]}"; do
        if [ "$existing" = "$id_trimmed" ]; then
          exists=1
          break
        fi
      done
      if [ "$exists" -eq 0 ]; then
        valid_ids+=("$id_trimmed")
      fi
    done
    init_node_id=$(IFS=,; echo "${valid_ids[*]}")
  else
    echo '提示：node_id 将留空，请稍后使用 "添加指定 Soga 节点" 功能添加。'
  fi

  local tz_volume=""
  if [ -f /usr/share/zoneinfo/Asia/Singapore ]; then
    tz_volume="      - /usr/share/zoneinfo/Asia/Singapore:/etc/localtime:ro"
  elif [ -f /etc/localtime ]; then
    tz_volume="      - /etc/localtime:/etc/localtime:ro"
  fi

  local escaped_url escaped_key
  escaped_url=$(escape_compose_dollars "$webapi_url")
  escaped_key=$(escape_compose_dollars "$webapi_key")

  mkdir -p "$SOGA_DIR/$service_name/data"
  COMPOSE_FILE="$SOGA_DIR/$service_name/docker-compose.yml"
  {
    cat <<EOF
services:
  soga:
    image: vaxilu/soga:${soga_version}
    container_name: ${service_name}
    restart: always
    network_mode: host
    volumes:
      - ${SOGA_DIR}/${service_name}/data:/etc/soga
EOF
    if [ -n "$tz_volume" ]; then
      printf '%s\n' "$tz_volume"
    fi
    cat <<EOF
    environment:
      - TZ=Asia/Singapore
      - type=xboard
      - server_type=${server_type}
      - api=webapi
      - webapi_url=${escaped_url}
      - webapi_key=${escaped_key}
      - node_id=${init_node_id}
      - forbidden_bit_torrent=false
      - log_level=debug
      - default_dns=8.8.8.8,8.8.4.4
      - dns_strategy=ipv4_only
EOF
  } > "$COMPOSE_FILE"

  echo "配置文件已生成：$COMPOSE_FILE"
  echo "正在启动 Soga 服务..."
  if docker compose -f "$COMPOSE_FILE" up -d; then
    echo "安装并启动完成。"
  else
    echo "错误：启动 Soga 服务失败，请检查镜像版本号或网络连接。"
    echo "配置文件已保留在 $COMPOSE_FILE，可修改后重试或通过菜单删除该实例。"
  fi
  pause_return
}

# ---------- 3. 编辑指定 Soga 配置 ----------

choose_editor() {
  if [ -n "${EDITOR:-}" ] && command -v "$EDITOR" &> /dev/null; then
    printf '%s' "$EDITOR"
    return 0
  fi
  local candidate
  for candidate in nano vim vi; do
    if command -v "$candidate" &> /dev/null; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  echo "未找到文本编辑器，正在安装 nano..." >&2
  apt_install_pkgs nano
  printf 'nano'
}

edit_soga() {
  echo ">>> 请选择要编辑的服务实例"
  local rc=0
  choose_compose || rc=$?
  if [ "$rc" -eq 2 ]; then return; fi
  if [ "$rc" -ne 0 ]; then pause_return; return; fi

  local editor backup_file
  editor=$(choose_editor)
  backup_file=$(mktemp)
  cp "$COMPOSE_FILE" "$backup_file"

  echo "使用 $editor 编辑文件：$COMPOSE_FILE"
  "$editor" "$COMPOSE_FILE"

  if cmp -s "$backup_file" "$COMPOSE_FILE"; then
    rm -f "$backup_file"
    echo "配置未修改，无需重启服务。"
    pause_return
    return
  fi

  if ! docker compose -f "$COMPOSE_FILE" config -q; then
    echo "错误：修改后的 docker-compose.yml 存在语法错误！"
    local restore_choice
    read -r -p "是否恢复修改前的配置？(Y/n): " restore_choice
    if [[ "$restore_choice" != "n" && "$restore_choice" != "N" ]]; then
      mv "$backup_file" "$COMPOSE_FILE"
      echo "已恢复修改前的配置。"
    else
      rm -f "$backup_file"
      echo "已保留当前修改，未应用到容器。"
    fi
    pause_return
    return
  fi

  rm -f "$backup_file"
  echo "配置已保存，正在重新应用服务..."
  if docker compose -f "$COMPOSE_FILE" up -d; then
    echo "新配置已生效。"
  else
    echo "错误：应用新配置失败，请检查配置或查看日志。"
  fi
  pause_return
}

# ---------- 4. 重启指定 Soga 服务 ----------

restart_soga() {
  echo ">>> 请选择要重启的服务实例"
  local rc=0
  choose_compose || rc=$?
  if [ "$rc" -eq 2 ]; then return; fi
  if [ "$rc" -ne 0 ]; then pause_return; return; fi

  echo "正在重启服务 ($SELECTED_INSTANCE)..."
  local cid
  cid=$(docker compose -f "$COMPOSE_FILE" ps -q 2>/dev/null)
  if [ -z "$cid" ]; then
    echo "未检测到已有容器，正在启动服务..."
    if docker compose -f "$COMPOSE_FILE" up -d; then
      echo "服务已启动。"
    else
      echo "错误：服务启动失败。"
    fi
  else
    if docker compose -f "$COMPOSE_FILE" restart; then
      echo "服务已重启。"
    else
      echo "错误：服务重启失败。"
    fi
  fi
  pause_return
}

# ---------- 5. 添加指定 Soga 节点 ----------

add_node() {
  echo ">>> 添加节点到指定 Soga 服务实例..."
  local rc=0
  choose_compose || rc=$?
  if [ "$rc" -eq 2 ]; then return; fi
  if [ "$rc" -ne 0 ]; then pause_return; return; fi

  if ! has_compose_env_key "$COMPOSE_FILE" "node_id"; then
    echo "错误：$COMPOSE_FILE 中未找到 node_id= 配置项，请先编辑配置。"
    pause_return
    return
  fi

  local current_node_id
  current_node_id=$(get_compose_env_value "$COMPOSE_FILE" "node_id")
  echo "实例 '$SELECTED_INSTANCE' 当前 node_id: ${current_node_id:-"(空)"}"

  local input_ids
  read -r -p "请输入要添加的 node_id (支持单个或多个逗号分隔，留空取消): " input_ids
  input_ids=$(trim "$input_ids")
  if [ -z "$input_ids" ]; then
    echo "操作已取消。"
    pause_return
    return
  fi

  local node_ids=()
  if [ -n "$current_node_id" ]; then
    IFS=',' read -r -a node_ids <<< "$current_node_id"
  fi

  local raw_add=() added_ids=() skipped_ids=() item id_trimmed exists existing
  IFS=',' read -r -a raw_add <<< "$input_ids"
  for item in "${raw_add[@]}"; do
    id_trimmed=$(trim "$item")
    [ -z "$id_trimmed" ] && continue
    if ! is_valid_node_id "$id_trimmed"; then
      echo "错误：无效的 node_id '$id_trimmed'。"
      pause_return
      return
    fi

    exists=0
    for existing in "${node_ids[@]}"; do
      if [ "$existing" = "$id_trimmed" ]; then
        exists=1
        break
      fi
    done

    if [ "$exists" -eq 1 ]; then
      skipped_ids+=("$id_trimmed")
    else
      node_ids+=("$id_trimmed")
      added_ids+=("$id_trimmed")
    fi
  done

  if [ ${#skipped_ids[@]} -gt 0 ]; then
    echo "以下 node_id 已存在，已跳过: $(IFS=,; echo "${skipped_ids[*]}")"
  fi

  if [ ${#added_ids[@]} -eq 0 ]; then
    echo "没有需要新增的节点。"
    pause_return
    return
  fi

  local new_node_id
  new_node_id=$(IFS=,; echo "${node_ids[*]}")
  if ! set_compose_env_value "$COMPOSE_FILE" "node_id" "$new_node_id"; then
    echo "错误：更新 $COMPOSE_FILE 失败。"
    pause_return
    return
  fi

  echo "已添加节点: $(IFS=,; echo "${added_ids[*]}")"
  echo "更新后 node_id: $new_node_id"
  echo "正在应用新配置..."
  if docker compose -f "$COMPOSE_FILE" up -d; then
    echo "节点添加完成。"
  else
    echo "错误：配置已写入，但重建/启动服务失败，请查看日志。"
  fi
  pause_return
}

# ---------- 6. 删除指定 Soga 节点 ----------

delete_node() {
  echo ">>> 从指定 Soga 服务实例删除节点..."
  local rc=0
  choose_compose || rc=$?
  if [ "$rc" -eq 2 ]; then return; fi
  if [ "$rc" -ne 0 ]; then pause_return; return; fi

  if ! has_compose_env_key "$COMPOSE_FILE" "node_id"; then
    echo "错误：$COMPOSE_FILE 中未找到 node_id= 配置项。"
    pause_return
    return
  fi

  local current_node_id
  current_node_id=$(get_compose_env_value "$COMPOSE_FILE" "node_id")
  if [ -z "$current_node_id" ]; then
    echo "实例 '$SELECTED_INSTANCE' 当前没有配置任何 node_id。"
    pause_return
    return
  fi

  echo "实例 '$SELECTED_INSTANCE' 当前 node_id: $current_node_id"
  local input_ids
  read -r -p "请输入要删除的 node_id (支持单个或多个逗号分隔，留空取消): " input_ids
  input_ids=$(trim "$input_ids")
  if [ -z "$input_ids" ]; then
    echo "操作已取消。"
    pause_return
    return
  fi

  local node_ids=() raw_del=() to_delete=() item id_trimmed
  IFS=',' read -r -a node_ids <<< "$current_node_id"
  IFS=',' read -r -a raw_del <<< "$input_ids"

  for item in "${raw_del[@]}"; do
    id_trimmed=$(trim "$item")
    [ -z "$id_trimmed" ] && continue
    to_delete+=("$id_trimmed")
  done

  if [ ${#to_delete[@]} -eq 0 ]; then
    echo "错误：未提供有效的 node_id。"
    pause_return
    return
  fi

  local new_node_ids=() removed_ids=() not_found_ids=()
  local del_id found existing

  for del_id in "${to_delete[@]}"; do
    found=0
    for existing in "${node_ids[@]}"; do
      if [ "$existing" = "$del_id" ]; then
        found=1
        break
      fi
    done
    if [ "$found" -eq 1 ]; then
      removed_ids+=("$del_id")
    else
      not_found_ids+=("$del_id")
    fi
  done

  if [ ${#not_found_ids[@]} -gt 0 ]; then
    echo "以下 node_id 不存在: $(IFS=,; echo "${not_found_ids[*]}")"
  fi

  if [ ${#removed_ids[@]} -eq 0 ]; then
    echo "没有匹配到可删除的节点。"
    pause_return
    return
  fi

  local should_remove
  for existing in "${node_ids[@]}"; do
    should_remove=0
    for del_id in "${removed_ids[@]}"; do
      if [ "$existing" = "$del_id" ]; then
        should_remove=1
        break
      fi
    done
    if [ "$should_remove" -eq 0 ]; then
      new_node_ids+=("$existing")
    fi
  done

  local new_node_id
  new_node_id=$(IFS=,; echo "${new_node_ids[*]}")
  if ! set_compose_env_value "$COMPOSE_FILE" "node_id" "$new_node_id"; then
    echo "错误：更新 $COMPOSE_FILE 失败。"
    pause_return
    return
  fi

  echo "已删除节点: $(IFS=,; echo "${removed_ids[*]}")"
  echo "更新后 node_id: ${new_node_id:-"(空)"}"
  echo "正在应用新配置..."
  if docker compose -f "$COMPOSE_FILE" up -d; then
    echo "节点删除完成。"
  else
    echo "错误：配置已写入，但重建/启动服务失败，请查看日志。"
  fi
  pause_return
}

# ---------- 7. 检查已装 Soga 服务状态 ----------

check_services() {
  echo ">>> 检查已安装 Soga 服务状态..."
  collect_service_dirs

  local managed_containers=()
  if [ ${#SERVICE_DIRS[@]} -eq 0 ]; then
    echo "未找到任何已配置的 Soga 实例 ($SOGA_DIR)。"
  else
    echo ""
    printf '%s%s%s%s%s%s\n' \
      "$(pad_utf8 "实例名称" 22)" \
      "$(pad_utf8 "容器状态" 14)" \
      "$(pad_utf8 "镜像版本" 26)" \
      "$(pad_utf8 "协议类型" 12)" \
      "$(pad_utf8 "节点ID" 18)" \
      "运行详情"
    echo "------------------------------------------------------------------------------------------------------------"

    local dir compose_path cname cname_regex image stype nids cstate cstatus
    for dir in "${SERVICE_DIRS[@]}"; do
      compose_path="$SOGA_DIR/$dir/docker-compose.yml"
      cname=$(get_compose_field "$compose_path" "container_name")
      image=$(get_compose_field "$compose_path" "image")
      stype=$(get_compose_env_value "$compose_path" "server_type")
      nids=$(get_compose_env_value "$compose_path" "node_id")

      [ -n "$cname" ] && managed_containers+=("$cname")

      if [ -n "$cname" ]; then
        cname_regex="${cname//./\\.}"
        cstate=$(docker ps -a --filter "name=^/${cname_regex}$" --format '{{.State}}' 2>/dev/null | head -n 1)
        cstatus=$(docker ps -a --filter "name=^/${cname_regex}$" --format '{{.Status}}' 2>/dev/null | head -n 1)
      else
        cstate=""
        cstatus=""
      fi

      printf '%s%s%s%s%s%s\n' \
        "$(pad_utf8 "$dir" 22)" \
        "$(pad_utf8 "${cstate:-未创建}" 14)" \
        "$(pad_utf8 "${image:-未知}" 26)" \
        "$(pad_utf8 "${stype:-未知}" 12)" \
        "$(pad_utf8 "${nids:-(空)}" 18)" \
        "${cstatus:--}"
    done
  fi

  # 检查是否存在未被本脚本管理的 soga 相关容器
  local extra_lines=() line cname_extra cimage_extra cstatus_extra is_managed mc
  while IFS=$'\t' read -r cname_extra cimage_extra cstatus_extra; do
    [ -z "$cname_extra" ] && continue
    if [[ "$cname_extra" != *soga* && "$cimage_extra" != *soga* ]]; then
      continue
    fi
    is_managed=0
    for mc in "${managed_containers[@]}"; do
      if [ "$mc" = "$cname_extra" ]; then
        is_managed=1
        break
      fi
    done
    if [ "$is_managed" -eq 0 ]; then
      extra_lines+=("$cname_extra | $cimage_extra | $cstatus_extra")
    fi
  done < <(docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' 2>/dev/null)

  if [ ${#extra_lines[@]} -gt 0 ]; then
    echo ""
    echo "检测到其他未由 $SOGA_DIR 管理的 Soga 容器："
    for line in "${extra_lines[@]}"; do
      echo " - $line"
    done
  fi

  echo ""
  pause_return
}

# ---------- 8. 更新/修改指定 Soga 版本 ----------

update_soga() {
  echo ">>> 更新/修改指定 Soga 版本..."
  local rc=0
  choose_compose || rc=$?
  if [ "$rc" -eq 2 ]; then return; fi
  if [ "$rc" -ne 0 ]; then pause_return; return; fi

  local current_image image_repo current_tag
  current_image=$(get_compose_field "$COMPOSE_FILE" "image")
  if [ -z "$current_image" ]; then
    echo "错误：无法从 $COMPOSE_FILE 读取当前镜像配置。"
    pause_return
    return
  fi

  if [[ "$current_image" == *:* ]]; then
    image_repo="${current_image%:*}"
    current_tag="${current_image##*:}"
  else
    image_repo="$current_image"
    current_tag="latest"
  fi

  echo "当前镜像: $current_image"
  local new_version target_tag target_image
  read -r -p "请输入新的 Soga 版本 (留空拉取 '$current_tag' 最新镜像, 输入 'latest' 使用最新版, 输入 0 取消): " new_version
  new_version=$(trim "$new_version")
  if [ "$new_version" = "0" ]; then
    echo "操作已取消。"
    pause_return
    return
  fi

  if [ -z "$new_version" ]; then
    target_tag="$current_tag"
  else
    if ! [[ "$new_version" =~ ^[a-zA-Z0-9._-]+$ ]]; then
      echo "错误：版本号格式无效。"
      pause_return
      return
    fi
    target_tag="$new_version"
  fi

  target_image="${image_repo}:${target_tag}"
  echo "正在拉取镜像: $target_image ..."
  if ! docker pull "$target_image"; then
    echo "错误：拉取镜像 '$target_image' 失败，请检查网络或版本号。原配置未做任何修改。"
    pause_return
    return
  fi

  if [ "$target_image" != "$current_image" ]; then
    if ! set_compose_image "$COMPOSE_FILE" "$target_image"; then
      echo "错误：更新 $COMPOSE_FILE 中的镜像配置失败。"
      pause_return
      return
    fi
    echo "配置中的镜像已更新为: $target_image"
  fi

  echo "正在重建并启动服务..."
  if ! docker compose -f "$COMPOSE_FILE" up -d; then
    echo "错误：重启服务失败。"
    pause_return
    return
  fi

  echo "Soga 更新操作完成 ($target_image)。"
  pause_return
}

# ---------- 9. 删除指定 Soga 服务 ----------

delete_soga_instance() {
  echo ">>> 删除指定的 Soga 服务实例..."
  local rc=0
  choose_compose || rc=$?
  if [ "$rc" -eq 2 ]; then return; fi
  if [ "$rc" -ne 0 ]; then pause_return; return; fi

  local instance_name container_name soga_instance_dir confirm
  instance_name="$SELECTED_INSTANCE"
  soga_instance_dir="$SOGA_DIR/$instance_name"
  container_name=$(get_compose_field "$COMPOSE_FILE" "container_name")

  read -r -p "!!! 警告：此操作将删除 Soga 实例 '$instance_name' 的配置和容器，且无法恢复。是否继续？(y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "操作已取消。"
    pause_return
    return
  fi

  echo ">>> 正在停止并删除 Soga 服务 ($instance_name)..."
  docker compose -f "$COMPOSE_FILE" down --remove-orphans || echo "警告：docker compose down 执行出错，将继续清理。"

  if [ -n "$container_name" ] && docker ps -a --format '{{.Names}}' | grep -Fxq "$container_name"; then
    docker rm -f "$container_name" || echo "警告：强制删除容器 '$container_name' 失败。"
  fi

  echo ">>> 正在删除 Soga 配置目录..."
  if [ -n "$instance_name" ] && [ -d "$soga_instance_dir" ] && [ "$soga_instance_dir" != "/" ] && [ "$soga_instance_dir" != "$SOGA_DIR" ]; then
    rm -rf "$soga_instance_dir"
    echo "配置目录 $soga_instance_dir 已删除。"
  else
    echo "配置目录 $soga_instance_dir 未找到或路径异常，已跳过。"
  fi

  echo "Soga 服务 ($instance_name) 已删除。"
  pause_return
}

# ---------- 10. 查看指定 Soga 的 docker-compose.yml 配置 ----------

view_soga_compose() {
  echo ">>> 请选择要查看配置的服务实例"
  local rc=0
  choose_compose || rc=$?
  if [ "$rc" -eq 2 ]; then return; fi
  if [ "$rc" -ne 0 ]; then pause_return; return; fi

  echo "查看文件内容：$COMPOSE_FILE"
  echo "-----------------------------------------"
  cat "$COMPOSE_FILE"
  echo "-----------------------------------------"
  pause_return
}

# ---------- 11. 查看指定 Soga 的日志 ----------

view_soga_logs() {
  echo ">>> 查看指定 Soga 服务日志..."
  local rc=0
  choose_compose || rc=$?
  if [ "$rc" -eq 2 ]; then return; fi
  if [ "$rc" -ne 0 ]; then pause_return; return; fi

  local container_name
  container_name=$(get_compose_field "$COMPOSE_FILE" "container_name")
  if [ -z "$container_name" ]; then
    echo "错误：在 $COMPOSE_FILE 中找不到 container_name。"
    pause_return
    return
  fi

  if ! docker ps -a --format '{{.Names}}' | grep -Fxq "$container_name"; then
    echo "错误：容器 '$container_name' 不存在，请先启动该服务。"
    pause_return
    return
  fi

  echo "正在显示容器 '$container_name' 的日志 (按 Ctrl+C 停止并返回菜单)..."
  trap 'true' INT
  docker logs --tail 100 -f "$container_name"
  trap - INT
  echo ""
  echo "日志查看已停止。"
  pause_return
}

# ---------- 12. 删除全部 ----------

delete_all_soga() {
  local confirm
  read -r -p "!!! 警告：此操作将删除所有 Soga 容器、配置及 API 凭证，且无法恢复。是否继续？(y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "操作已取消。"
    pause_return
    return
  fi

  if [ ! -d "$SOGA_DIR" ]; then
    echo "Soga 配置目录 ($SOGA_DIR) 不存在，无需操作。"
    pause_return
    return
  fi

  echo ">>> 正在停止并删除所有 Soga 服务..."
  local compose_files=() images=() compose_file img cname seen existing_img

  while IFS= read -r -d $'\0' compose_file; do
    compose_files+=("$compose_file")
  done < <(find "$SOGA_DIR" -name "docker-compose.yml" -print0)

  for compose_file in "${compose_files[@]}"; do
    img=$(get_compose_field "$compose_file" "image")
    cname=$(get_compose_field "$compose_file" "container_name")
    if [ -n "$img" ]; then
      seen=0
      for existing_img in "${images[@]}"; do
        if [ "$existing_img" = "$img" ]; then
          seen=1
          break
        fi
      done
      [ "$seen" -eq 0 ] && images+=("$img")
    fi

    echo "正在停止并移除: $compose_file"
    docker compose -f "$compose_file" down -v --remove-orphans || echo "警告：处理 $compose_file 时出错，将继续。"
    if [ -n "$cname" ] && docker ps -a --format '{{.Names}}' | grep -Fxq "$cname"; then
      docker rm -f "$cname" || true
    fi
  done

  if [ ${#images[@]} -gt 0 ]; then
    echo ">>> 正在尝试清理相关 Soga 镜像..."
    for img in "${images[@]}"; do
      docker rmi "$img" 2>/dev/null || echo "提示：镜像 $img 未删除（可能不存在或正被其他容器使用）。"
    done
  fi

  echo ">>> 正在删除 Soga 配置目录 ($SOGA_DIR)..."
  if [ -n "$SOGA_DIR" ] && [ "$SOGA_DIR" != "/" ]; then
    rm -rf "$SOGA_DIR"
  fi

  echo "所有 Soga 服务和配置已删除。"
  pause_return
}

# ---------- 主菜单 ----------

show_menu() {
  clear
  echo "========================================="
  echo "          Soga 后端管理脚本              "
  echo "========================================="
  echo " 1) 安装 Soga"
  echo " 2) 管理 API 凭证"
  echo " 3) 编辑指定 Soga 配置"
  echo " 4) 重启指定 Soga 服务"
  echo " 5) 添加指定 Soga 节点"
  echo " 6) 删除指定 Soga 节点"
  echo " 7) 检查已装 Soga 服务状态"
  echo " 8) 更新/修改指定 Soga 版本"
  echo " 9) 删除指定 Soga 服务"
  echo "10) 查看指定 Soga 的 docker-compose.yml 配置"
  echo "11) 查看指定 Soga 的日志"
  echo "12) 删除全部"
  echo " 0) 退出"
  echo "========================================="
}

main() {
  check_dependencies
  init_credentials_file || exit 1

  local choice
  while true; do
    show_menu
    read -r -p "请输入选项 [0-12]: " choice || { echo ""; echo "退出脚本。"; exit 0; }
    case "$choice" in
      1) install_soga ;;
      2) manage_credentials ;;
      3) edit_soga ;;
      4) restart_soga ;;
      5) add_node ;;
      6) delete_node ;;
      7) check_services ;;
      8) update_soga ;;
      9) delete_soga_instance ;;
      10) view_soga_compose ;;
      11) view_soga_logs ;;
      12) delete_all_soga ;;
      0) echo "退出脚本。"; exit 0 ;;
      *) echo "无效选项，请重新输入。"; pause ;;
    esac
  done
}

main "$@"
