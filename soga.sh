#!/bin/bash

# 确保以 root 权限运行
if [ "$EUID" -ne 0 ]; then
  echo "请使用 root 或 sudo 运行此脚本"
  exit 1
fi

SOGA_DIR="/etc/soga"
CREDENTIALS_FILE="$SOGA_DIR/credentials.json"
COMPOSE_FILE=""

pause() {
  local prompt="${1:-按回车键返回菜单...}"
  read -r -p "$prompt" _
}

trim() {
  local val="$1"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  printf '%s' "$val"
}

# 检查并安装 Debian 12 所需依赖 (curl, jq, nano)
check_install_deps() {
  local missing_pkgs=()
  command -v curl &> /dev/null || missing_pkgs+=(curl ca-certificates)
  command -v jq &> /dev/null || missing_pkgs+=(jq)
  command -v nano &> /dev/null || missing_pkgs+=(nano)

  if [ ${#missing_pkgs[@]} -gt 0 ]; then
    echo "未检测到依赖 (${missing_pkgs[*]})，正在通过 apt-get 安装..."
    if ! command -v apt-get &> /dev/null; then
      echo "错误：未找到 apt-get，请手动安装 ${missing_pkgs[*]} 后重试。"
      exit 1
    fi
    if ! (apt-get update && apt-get install -y "${missing_pkgs[@]}"); then
      echo "错误：依赖 (${missing_pkgs[*]}) 安装失败。"
      exit 1
    fi
    echo "依赖安装完成。"
  fi
}

# 检查并安装 Docker 及 Docker Compose 插件
check_install_docker() {
  if ! command -v docker &> /dev/null; then
    echo "未检测到 Docker，正在安装..."
    if ! curl -sSL https://get.docker.com | bash; then
      echo "错误：Docker 安装失败。"
      exit 1
    fi
    echo "Docker 安装完成。"
  fi

  if ! docker info &> /dev/null; then
    if command -v systemctl &> /dev/null; then
      systemctl enable --now docker &> /dev/null || true
    fi
    if ! docker info &> /dev/null; then
      echo "错误：Docker 服务未运行，请启动 Docker 后重试。"
      exit 1
    fi
  fi

  if ! docker compose version &> /dev/null; then
    echo "未检测到 docker compose 插件，正在尝试安装..."
    if ! (apt-get update && apt-get install -y docker-compose-plugin); then
      echo "错误：docker compose 插件安装失败。"
      exit 1
    fi
  fi
}

# 初始化凭证文件
init_credentials_file() {
  mkdir -p "$SOGA_DIR"
  if [ ! -f "$CREDENTIALS_FILE" ]; then
    echo '[]' > "$CREDENTIALS_FILE"
    chmod 600 "$CREDENTIALS_FILE"
  elif ! jq -e 'type == "array"' "$CREDENTIALS_FILE" &> /dev/null; then
    echo "错误：凭证文件 ($CREDENTIALS_FILE) 格式损坏，请检查或手动修复。"
    return 1
  fi
  return 0
}

# 从 docker-compose.yml 读取当前 node_id
get_current_node_id() {
  awk '
    /^[[:space:]]*-[[:space:]]*node_id=/ {
      sub(/^[[:space:]]*-[[:space:]]*node_id=/, "")
      sub(/[[:space:]\r]*$/, "")
      print
      exit
    }
  ' "$1"
}

# 更新 docker-compose.yml 中的 node_id
set_node_id() {
  local file="$1"
  local new_val="$2"
  sed -i -E "s|^([[:space:]]*-[[:space:]]*)node_id=.*|\1node_id=${new_val}|" "$file"
}

# 执行依赖检查安装
check_install_deps
check_install_docker
init_credentials_file || exit 1

# 显示菜单
enable_show_menu() {
  clear
  echo "========================================="
  echo "        Soga 后端管理脚本               "
  echo "========================================="
  echo "1) 安装 Soga"
  echo "2) 管理 API 凭证"
  echo "3) 编辑指定 Soga 配置"
  echo "4) 重启指定 Soga 服务"
  echo "5) 添加指定 Soga 节点"
  echo "6) 删除指定 Soga 节点"
  echo "7) 检查已装 Soga 服务状态"
  echo "8) 更新/修改指定 Soga 版本"
  echo "9) 删除指定 Soga 服务"
  echo "10) 查看指定 Soga 的 docker-compose.yml 配置"
  echo "11) 查看指定 Soga 日志"
  echo "12) 一键删除全部"
  echo "0) 退出"
  echo "========================================="
}

# 选择服务实例对应的 compose 文件
enable_choose_compose() {
  echo ">>> 请选择一个服务实例:"
  local service_dirs=()
  if [ -d "$SOGA_DIR" ]; then
    while IFS= read -r -d $'\0' dir; do
      if [ -f "$dir/docker-compose.yml" ]; then
        service_dirs+=("$(basename "$dir")")
      fi
    done < <(find "$SOGA_DIR" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
  fi

  if [ ${#service_dirs[@]} -eq 0 ]; then
    echo "未找到任何 Soga 服务实例。"
    return 1
  fi

  local i=0
  for dir in "${service_dirs[@]}"; do
    printf "%s) %s\n" "$((i + 1))" "$dir"
    i=$((i + 1))
  done

  local choice
  read -r -p "请输入选择的编号 (输入 0 取消): " choice
  if [ "$choice" = "0" ]; then
    echo "已取消操作。"
    return 1
  fi
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#service_dirs[@]}" ]; then
    echo "无效的选择。"
    return 1
  fi

  local selected_instance="${service_dirs[$((choice - 1))]}"
  COMPOSE_FILE="$SOGA_DIR/$selected_instance/docker-compose.yml"

  if [ ! -f "$COMPOSE_FILE" ]; then
    echo "错误: 找不到 Compose 文件: $COMPOSE_FILE"
    return 1
  fi

  return 0
}

# 凭证管理
add_credential() {
  if ! init_credentials_file; then
    pause "按回车键继续..."
    return
  fi

  local name url key
  read -r -p "请输入凭证名称 (例如 user1): " name
  name=$(trim "$name")
  if [ -z "$name" ]; then
    echo "名称不能为空。"
    pause "按回车键继续..."
    return
  fi

  read -r -p "请输入 webapi_url (含 https://、以 / 结尾): " url
  url=$(trim "$url")
  if [ -z "$url" ]; then
    echo "URL 不能为空。"
    pause "按回车键继续..."
    return
  fi

  read -r -p "请输入 webapi_key: " key
  key=$(trim "$key")
  if [ -z "$key" ]; then
    echo "Key 不能为空。"
    pause "按回车键继续..."
    return
  fi

  # 检查名称是否重复
  if jq -e --arg name "$name" '.[] | select(.name == $name)' "$CREDENTIALS_FILE" > /dev/null; then
    echo "错误：该名称的凭证已存在。"
    pause "按回车键继续..."
    return
  fi

  local temp_file
  temp_file=$(mktemp)
  if jq --arg name "$name" --arg url "$url" --arg key "$key" \
    '. += [{"name": $name, "url": $url, "key": $key}]' \
    "$CREDENTIALS_FILE" > "$temp_file"; then
    chmod 600 "$temp_file"
    mv "$temp_file" "$CREDENTIALS_FILE"
    echo "凭证 '$name' 已添加。"
  else
    rm -f "$temp_file"
    echo "错误：写入凭证失败。"
  fi
  pause "按回车键继续..."
}

list_credentials() {
  echo ">>> 可用的 API 凭证:"
  if [ ! -f "$CREDENTIALS_FILE" ]; then
    echo "没有找到任何凭证。"
    return 1
  fi
  if ! jq -e 'type == "array"' "$CREDENTIALS_FILE" &> /dev/null; then
    echo "错误：凭证文件 ($CREDENTIALS_FILE) 格式损坏。"
    return 1
  fi
  if [ "$(jq 'length' "$CREDENTIALS_FILE")" -eq 0 ]; then
    echo "没有找到任何凭证。"
    return 1
  fi
  jq -r 'to_entries[] | "\(.key + 1)) \(.value.name)  (\(.value.url))"' "$CREDENTIALS_FILE"
  return 0
}

delete_credential() {
  if ! list_credentials; then
    pause "按回车键继续..."
    return
  fi

  local choice
  read -r -p "请输入要删除的凭证编号 (输入 0 取消): " choice
  if [ "$choice" = "0" ]; then
    echo "已取消操作。"
    pause "按回车键继续..."
    return
  fi
  if ! [[ "$choice" =~ ^[0-9]+$ ]]; then
    echo "无效输入。"
    pause "按回车键继续..."
    return
  fi

  local index=$((choice - 1))
  local len
  len=$(jq 'length' "$CREDENTIALS_FILE")
  if [ "$index" -lt 0 ] || [ "$index" -ge "$len" ]; then
    echo "无效的编号。"
    pause "按回车键继续..."
    return
  fi

  local temp_file
  temp_file=$(mktemp)
  if jq "del(.[$index])" "$CREDENTIALS_FILE" > "$temp_file"; then
    chmod 600 "$temp_file"
    mv "$temp_file" "$CREDENTIALS_FILE"
    echo "凭证已删除。"
  else
    rm -f "$temp_file"
    echo "错误：删除凭证失败。"
  fi
  pause "按回车键继续..."
}

manage_credentials() {
  while true; do
    clear
    echo "========================================="
    echo "          API 凭证管理"
    echo "========================================="
    echo "1) 添加凭证"
    echo "2) 列出凭证"
    echo "3) 删除凭证"
    echo "0) 返回主菜单"
    echo "========================================="
    local cred_choice
    read -r -p "请选择一个操作: " cred_choice
    case "$cred_choice" in
      1) add_credential ;;
      2) list_credentials; echo; pause "按回车键继续..." ;;
      3) delete_credential ;;
      0) break ;;
      *) echo "无效选项，请重新输入。"; pause "按回车键继续..." ;;
    esac
  done
}

# 安装 Soga
install_soga() {
  echo " >>> 安装 Soga..."

  if ! list_credentials; then
    echo "没有可用的 API 凭证，请先添加。"
    pause
    return
  fi

  local choice len
  len=$(jq 'length' "$CREDENTIALS_FILE")
  read -r -p "请选择要使用的 API 凭证编号 (输入 0 取消): " choice
  if [ "$choice" = "0" ]; then
    echo "已取消安装。"
    pause
    return
  fi
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$len" ]; then
    echo "无效的编号。"
    pause
    return
  fi

  local index=$((choice - 1))
  local credential_data
  credential_data=$(jq -c ".[$index]" "$CREDENTIALS_FILE")
  if [ "$credential_data" = "null" ] || [ -z "$credential_data" ]; then
    echo "无效的编号。"
    pause
    return
  fi

  local webapi_url webapi_key
  webapi_url=$(printf '%s' "$credential_data" | jq -r '.url')
  webapi_key=$(printf '%s' "$credential_data" | jq -r '.key')

  local instance_name server_type soga_version
  read -r -p "请输入此 Soga 实例的名称 (例如 v2ray-us，仅支持字母/数字/-/_): " instance_name
  instance_name=$(trim "$instance_name")
  if ! [[ "$instance_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
    echo "实例名称不合法，仅允许字母、数字、连字符(-)和下划线(_)，且需以字母或数字开头。"
    pause
    return
  fi

  read -r -p "请输入 server_type (如 ss/v2ray/trojan 等): " server_type
  server_type=$(trim "$server_type")
  if ! [[ "$server_type" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
    echo "server_type 不合法，仅允许字母、数字、连字符(-)和下划线(_)。"
    pause
    return
  fi

  local service_name="${instance_name}-${server_type}"

  if [ -d "$SOGA_DIR/$service_name" ]; then
    echo "错误：服务实例 '$service_name' 已存在。"
    pause
    return
  fi

  # 防止仅大小写不同导致 Docker Compose 项目名冲突
  if [ -d "$SOGA_DIR" ]; then
    local existing_dir
    while IFS= read -r -d $'\0' existing_dir; do
      if [ "${existing_dir,,}" = "${service_name,,}" ]; then
        echo "错误：存在同名(忽略大小写)实例 '$existing_dir'，请使用其他名称。"
        pause
        return
      fi
    done < <(find "$SOGA_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\0')
  fi

  if docker ps -a --format '{{.Names}}' | grep -Fxq "$service_name"; then
    echo "错误：容器名称 '$service_name' 已存在，请使用其他名称。"
    pause
    return
  fi

  read -r -p "请输入 Soga 版本 (默认为 latest): " soga_version
  soga_version=$(trim "$soga_version")
  soga_version=${soga_version:-latest}
  if ! [[ "$soga_version" =~ ^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$ ]]; then
    echo "错误：Soga 版本号格式不合法。"
    pause
    return
  fi

  echo 'node_id 将留空，请使用"添加指定 Soga 节点"功能添加。'

  # 转义 $ 防止 docker compose 将其作为环境变量插值
  local compose_webapi_url="${webapi_url//$/\$\$}"
  local compose_webapi_key="${webapi_key//$/\$\$}"

  mkdir -p "$SOGA_DIR/$service_name/data"
  COMPOSE_FILE="$SOGA_DIR/$service_name/docker-compose.yml"
  cat > "$COMPOSE_FILE" <<EOF
services:
  soga:
    image: vaxilu/soga:${soga_version}
    container_name: ${service_name}
    restart: always
    network_mode: host
    volumes:
      - /etc/soga/${service_name}/data:/etc/soga
      - /usr/share/zoneinfo/Asia/Singapore:/etc/localtime:ro
    environment:
      - TZ=Asia/Singapore
      - type=xboard
      - server_type=${server_type}
      - api=webapi
      - webapi_url=${compose_webapi_url}
      - webapi_key=${compose_webapi_key}
      - node_id=
      - forbidden_bit_torrent=false
      - log_level=debug
      - default_dns=8.8.8.8,8.8.4.4
      - dns_strategy=ipv4_only
EOF

  echo "配置文件已生成：$COMPOSE_FILE"
  echo "正在启动 Soga 服务..."
  if docker compose -f "$COMPOSE_FILE" up -d; then
    echo "安装并启动完成。"
  else
    echo "错误：Soga 服务启动失败，请检查版本号、网络或配置 ($COMPOSE_FILE)。"
  fi
  pause
}

# 编辑配置 (固定使用 nano)
edit_soga() {
  echo " >>> 请选择要编辑的服务实例"
  if ! enable_choose_compose; then pause; return; fi
  echo "正在使用 nano 编辑文件：$COMPOSE_FILE"
  nano "$COMPOSE_FILE"
  echo "正在应用配置..."
  if docker compose -f "$COMPOSE_FILE" up -d --remove-orphans; then
    echo "配置已保存并应用。"
  else
    echo "错误：应用配置失败，请检查 $COMPOSE_FILE 语法是否正确。"
  fi
  pause
}

# 重启服务
restart_soga() {
  echo " >>> 请选择要重启的服务实例"
  if ! enable_choose_compose; then pause; return; fi
  echo "正在重启服务：$COMPOSE_FILE"
  if docker compose -f "$COMPOSE_FILE" restart; then
    echo "服务已重启。"
  else
    echo "错误：服务重启失败。"
  fi
  pause
}

# 添加节点
add_node() {
  echo " >>> 添加节点到服务实例..."
  if ! enable_choose_compose; then pause; return; fi

  if ! grep -qE '^[[:space:]]*-[[:space:]]*node_id=' "$COMPOSE_FILE"; then
    echo "错误：在 $COMPOSE_FILE 中未找到 node_id= 配置项。"
    pause
    return
  fi

  local current_node_id
  current_node_id=$(get_current_node_id "$COMPOSE_FILE")
  echo "当前已配置 node_id: ${current_node_id:-"(空)"}"

  local node_id
  read -r -p "请输入要添加的 node_id (纯数字): " node_id
  node_id=$(trim "$node_id")
  if ! [[ "$node_id" =~ ^[0-9]+$ ]]; then
    echo "错误：node_id 必须为正整数。"
    pause
    return
  fi

  local new_node_id
  if [ -z "$current_node_id" ]; then
    new_node_id="$node_id"
  else
    local node_ids=()
    IFS=',' read -r -a node_ids <<< "$current_node_id"
    local existing_id
    for existing_id in "${node_ids[@]}"; do
      if [ "$existing_id" = "$node_id" ]; then
        echo "该 node_id ($node_id) 已存在。"
        pause
        return
      fi
    done
    new_node_id="${current_node_id},${node_id}"
  fi

  set_node_id "$COMPOSE_FILE" "$new_node_id"
  echo "正在重建服务以应用新配置 (node_id=$new_node_id)..."
  if docker compose -f "$COMPOSE_FILE" up -d; then
    echo "节点添加完成。"
  else
    echo "错误：节点配置已写入，但服务启动失败。"
  fi
  pause
}

# 删除节点
delete_node() {
  echo " >>> 从服务实例中删除节点..."
  if ! enable_choose_compose; then pause; return; fi

  if ! grep -qE '^[[:space:]]*-[[:space:]]*node_id=' "$COMPOSE_FILE"; then
    echo "错误：在 $COMPOSE_FILE 中未找到 node_id= 配置项。"
    pause
    return
  fi

  local current_node_id
  current_node_id=$(get_current_node_id "$COMPOSE_FILE")
  if [ -z "$current_node_id" ]; then
    echo "当前没有配置任何 node_id。"
    pause
    return
  fi

  echo "当前已配置 node_id: $current_node_id"
  local node_id
  read -r -p "请输入要删除的 node_id: " node_id
  node_id=$(trim "$node_id")
  if ! [[ "$node_id" =~ ^[0-9]+$ ]]; then
    echo "错误：node_id 必须为正整数。"
    pause
    return
  fi

  local node_ids=()
  IFS=',' read -r -a node_ids <<< "$current_node_id"
  local node_exists=0
  local new_node_ids=()
  local existing_id

  for existing_id in "${node_ids[@]}"; do
    if [ "$existing_id" = "$node_id" ]; then
      node_exists=1
    elif [ -n "$existing_id" ]; then
      new_node_ids+=("$existing_id")
    fi
  done

  if [ "$node_exists" -eq 0 ]; then
    echo "该 node_id ($node_id) 不存在。"
    pause
    return
  fi

  local new_node_id
  new_node_id=$(IFS=,; echo "${new_node_ids[*]}")
  set_node_id "$COMPOSE_FILE" "$new_node_id"

  echo "正在重建服务以应用新配置 (node_id=${new_node_id:-"(空)"})..."
  if docker compose -f "$COMPOSE_FILE" up -d; then
    echo "节点已删除。"
  else
    echo "错误：节点配置已更新，但服务启动失败。"
  fi
  pause
}

# 检查已装 Soga 服务状态
check_services() {
  echo " >>> 检查已装 Soga 服务状态..."
  local service_dirs=()
  if [ -d "$SOGA_DIR" ]; then
    while IFS= read -r -d $'\0' dir; do
      service_dirs+=("$(basename "$dir")")
    done < <(find "$SOGA_DIR" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
  fi

  if [ ${#service_dirs[@]} -eq 0 ]; then
    echo "未找到任何已安装的 Soga 服务实例。"
    pause
    return
  fi

  local idx=1
  local dir
  for dir in "${service_dirs[@]}"; do
    local compose_file="$SOGA_DIR/$dir/docker-compose.yml"
    echo "-----------------------------------------"
    if [ ! -f "$compose_file" ]; then
      echo "[$idx] $dir"
      echo "    运行状态: 缺少 docker-compose.yml"
      idx=$((idx + 1))
      continue
    fi

    local container_name image node_id status
    container_name=$(awk '/^[[:space:]]*container_name:[[:space:]]*/ {print $2; exit}' "$compose_file" | tr -d "\"'\r")
    image=$(awk '/^[[:space:]]*image:[[:space:]]*/ {print $2; exit}' "$compose_file" | tr -d "\"'\r")
    node_id=$(get_current_node_id "$compose_file")

    if [ -n "$container_name" ]; then
      status=$(docker ps -a --filter "name=^/${container_name}$" --format '{{.Status}}' | head -n 1)
    else
      status=$(docker compose -f "$compose_file" ps -a --format '{{.Status}}' 2>/dev/null | head -n 1)
    fi

    echo "[$idx] $dir"
    echo "    容器名称: ${container_name:-"(未指定)"}"
    echo "    镜像版本: ${image:-"(未知)"}"
    echo "    节点 ID : ${node_id:-"(未配置)"}"
    echo "    运行状态: ${status:-"未创建容器"}"
    echo "    配置文件: $compose_file"
    idx=$((idx + 1))
  done
  echo "-----------------------------------------"
  pause
}

# 更新/修改指定 Soga 版本
update_soga() {
  echo " >>> 更新/修改 Soga 版本..."
  if ! enable_choose_compose; then pause; return; fi

  local current_image
  current_image=$(awk '/^[[:space:]]*image:[[:space:]]*/ {print $2; exit}' "$COMPOSE_FILE" | tr -d "\"'\r")
  echo "当前镜像: ${current_image:-"(未知)"}"

  local new_version
  read -r -p "请输入新的 Soga 版本 (留空以拉取当前版本最新镜像，输入 'latest' 使用最新版): " new_version
  new_version=$(trim "$new_version")

  local backup_file=""
  if [ -n "$new_version" ]; then
    if ! [[ "$new_version" =~ ^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,127}$ ]]; then
      echo "错误：版本号格式不合法。"
      pause
      return
    fi

    local image_repo="vaxilu/soga"
    if [ -n "$current_image" ]; then
      image_repo="${current_image%:*}"
    fi

    backup_file=$(mktemp)
    cp "$COMPOSE_FILE" "$backup_file"
    sed -i "/^[[:space:]]*image:[[:space:]]*/s|image:.*|image: ${image_repo}:${new_version}|" "$COMPOSE_FILE"
    echo "目标镜像已设置为 ${image_repo}:${new_version}"
  fi

  echo "正在拉取 Soga 镜像..."
  if ! docker compose -f "$COMPOSE_FILE" pull; then
    echo "错误：拉取镜像失败，请检查网络或版本号。"
    if [ -n "$backup_file" ] && [ -f "$backup_file" ]; then
      mv "$backup_file" "$COMPOSE_FILE"
      echo "已回滚配置到原版本 (${current_image})。"
    fi
    pause
    return
  fi

  [ -n "$backup_file" ] && rm -f "$backup_file"

  echo "正在重启服务..."
  if ! docker compose -f "$COMPOSE_FILE" up -d; then
    echo "错误：重启服务失败。"
    pause
    return
  fi

  echo "Soga 更新操作完成。"
  pause
}

# 删除指定的 Soga 服务
delete_soga_instance() {
  echo " >>> 删除指定的 Soga 服务实例..."
  if ! enable_choose_compose; then pause; return; fi

  local instance_name
  instance_name=$(basename "$(dirname "$COMPOSE_FILE")")

  local confirm
  read -r -p "!!! 警告：此操作将删除 Soga 服务实例 ($instance_name) 的配置和容器，且无法恢复。是否继续？(y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "操作已取消。"
    pause
    return
  fi

  echo ">>> 正在停止并删除 Soga 服务 ($instance_name)..."
  docker compose -f "$COMPOSE_FILE" down -v --remove-orphans || echo "处理 $COMPOSE_FILE 时出错，但将继续。"

  echo ">>> 正在删除 Soga 配置目录..."
  local soga_instance_dir
  soga_instance_dir=$(dirname "$COMPOSE_FILE")
  if [ -n "$soga_instance_dir" ] && [ "$soga_instance_dir" != "$SOGA_DIR" ] && [ -d "$soga_instance_dir" ]; then
    rm -rf "$soga_instance_dir"
    echo "配置目录 $soga_instance_dir 已删除。"
  else
    echo "配置目录 $soga_instance_dir 未找到。"
  fi

  echo "Soga 服务 ($instance_name) 已成功删除。"
  pause
}

# 查看 docker-compose.yml 配置
view_soga_compose() {
  echo " >>> 请选择要查看的服务实例"
  if ! enable_choose_compose; then pause; return; fi
  echo "查看文件内容：$COMPOSE_FILE"
  echo "-----------------------------------------"
  cat "$COMPOSE_FILE"
  echo "-----------------------------------------"
  pause
}

# 查看 Soga 日志
view_soga_logs() {
  echo " >>> 查看 Soga 服务日志..."
  if ! enable_choose_compose; then pause; return; fi

  if [ -z "$(docker compose -f "$COMPOSE_FILE" ps -a -q 2>/dev/null)" ]; then
    echo "该服务实例尚未创建容器，暂无日志。"
    pause
    return
  fi

  echo "正在显示服务日志 (按 Ctrl+C 退出日志查看)..."
  trap ':' INT
  docker compose -f "$COMPOSE_FILE" logs --tail 100 -f
  trap - INT
  echo ""
  echo "日志查看已停止。"
  pause
}

# 一键删除全部
delete_all_soga() {
  local confirm
  read -r -p "!!! 警告：此操作将删除所有 Soga 配置、API 凭证和容器，且无法恢复。是否继续？(y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "操作已取消。"
    pause
    return
  fi

  echo ">>> 正在停止并删除所有 Soga 服务..."

  if [ ! -d "$SOGA_DIR" ]; then
    echo "Soga 配置目录 ($SOGA_DIR) 不存在，无需操作。"
    pause
    return
  fi

  local images_to_remove=()
  local compose_file
  while IFS= read -r -d $'\0' compose_file; do
    local img
    img=$(awk '/^[[:space:]]*image:[[:space:]]*/ {print $2; exit}' "$compose_file" | tr -d "\"'\r")
    [ -n "$img" ] && images_to_remove+=("$img")
    echo "正在处理 $compose_file..."
    docker compose -f "$compose_file" down -v --remove-orphans || echo "处理 $compose_file 时出错，但将继续。"
  done < <(find "$SOGA_DIR" -name "docker-compose.yml" -print0)

  if [ ${#images_to_remove[@]} -gt 0 ]; then
    echo ">>> 正在清理不再使用的 Soga 镜像..."
    local unique_img
    while IFS= read -r unique_img; do
      [ -n "$unique_img" ] && docker image rm "$unique_img" 2>/dev/null || true
    done < <(printf '%s\n' "${images_to_remove[@]}" | sort -u)
  fi

  echo ">>> 正在删除 Soga 配置目录..."
  rm -rf "$SOGA_DIR"

  echo "所有 Soga 服务和配置已成功删除。"
  pause
}

# 主循环
while true; do
  enable_show_menu
  read -r -p "请输入选项 [0-12]: " choice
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
    *) echo "无效选项，请重新输入。"; pause "按回车键继续..." ;;
  esac
done
