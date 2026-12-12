#!/bin/bash

# 确保以 root 权限运行
if [ "$EUID" -ne 0 ]; then
  echo "请使用 root 或 sudo 运行此脚本"
  exit 1
fi

# 检查并安装基础依赖 (Debian 12: curl, jq, nano)
check_install_deps() {
  local missing_pkgs=()
  command -v curl >/dev/null 2>&1 || missing_pkgs+=(curl)
  command -v jq >/dev/null 2>&1 || missing_pkgs+=(jq)
  command -v nano >/dev/null 2>&1 || missing_pkgs+=(nano)

  if [ ${#missing_pkgs[@]} -gt 0 ]; then
    echo "未检测到依赖: ${missing_pkgs[*]}，正在安装..."
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update >/dev/null && apt-get install -y "${missing_pkgs[@]}"
    else
      echo "错误：当前系统不支持 apt-get，请手动安装: ${missing_pkgs[*]}"
      exit 1
    fi
    for pkg in "${missing_pkgs[@]}"; do
      if ! command -v "$pkg" >/dev/null 2>&1; then
        echo "错误：$pkg 安装失败，请手动安装后重试。"
        exit 1
      fi
    done
    echo "依赖安装完成: ${missing_pkgs[*]}"
  fi
}

# 检查并安装 docker
check_install_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "未检测到 docker，正在安装..."
    if ! curl -sSL https://get.docker.com | bash; then
      echo "错误：docker 安装失败，请检查网络连接后重试。"
      exit 1
    fi
    echo "docker 安装完成"
  else
    echo "docker 已安装"
  fi

  if ! docker info >/dev/null 2>&1; then
    if command -v systemctl >/dev/null 2>&1; then
      systemctl enable --now docker >/dev/null 2>&1 || true
    fi
    if ! docker info >/dev/null 2>&1; then
      echo "警告：Docker 服务当前未运行，请检查 docker 服务状态。"
    fi
  fi
}

# 执行依赖检查安装
check_install_deps
check_install_docker

SOGA_DIR="/etc/soga"
CREDENTIALS_FILE="$SOGA_DIR/credentials.json"
COMPOSE_FILE=""

# 初始化凭证文件
init_credentials_file() {
  mkdir -p "$SOGA_DIR"
  if [ ! -f "$CREDENTIALS_FILE" ]; then
    echo '[]' > "$CREDENTIALS_FILE"
  fi
}
init_credentials_file

# 通用暂停函数
pause_return_menu() {
  read -r -p "按回车键返回主菜单..." _
}

# 获取已安装的服务实例列表（按名称排序，仅包含存在 docker-compose.yml 的目录）
get_service_instances() {
  local instances=()
  if [ -d "$SOGA_DIR" ]; then
    while IFS= read -r dir; do
      if [ -f "$SOGA_DIR/$dir/docker-compose.yml" ]; then
        instances+=("$dir")
      fi
    done < <(find "$SOGA_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort)
  fi
  if [ ${#instances[@]} -gt 0 ]; then
    printf '%s\n' "${instances[@]}"
  fi
}

# 读取 compose 文件中的 node_id 值
get_current_node_ids() {
  local compose_file="$1"
  awk -F'node_id=' '/^[[:space:]]*-[[:space:]]*["'\'']?node_id=/ {
    val=$2
    sub(/["'\''][[:space:]]*$/, "", val)
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
    print val
    exit
  }' "$compose_file"
}

# 更新 compose 文件中的 node_id 值
set_node_ids() {
  local compose_file="$1"
  local new_value="$2"
  sed -i -E "s|^([[:space:]]*-[[:space:]]*)([\"']?)node_id=.*|\1\2node_id=${new_value}\2|" "$compose_file"
}

# 检查 compose 文件中是否存在 node_id 配置项
has_node_id_entry() {
  local compose_file="$1"
  grep -qE '^[[:space:]]*-[[:space:]]*["'\'']?node_id=' "$compose_file"
}

# 读取 compose 文件中的 container_name
get_container_name() {
  local compose_file="$1"
  awk '/^[[:space:]]*container_name:[[:space:]]*/ {
    val=$2
    gsub(/^["'\'']|["'\'']$/, "", val)
    print val
    exit
  }' "$compose_file"
}

# 读取 compose 文件中的 image
get_compose_image() {
  local compose_file="$1"
  awk '/^[[:space:]]*image:[[:space:]]*/ {
    val=$2
    gsub(/^["'\'']|["'\'']$/, "", val)
    print val
    exit
  }' "$compose_file"
}

# 显示某个实例的已有节点
display_instance_nodes() {
  local compose_file="$1"
  local current_node_id
  current_node_id=$(get_current_node_ids "$compose_file")
  local instance_name
  instance_name=$(basename "$(dirname "$compose_file")")

  echo "-----------------------------------------"
  echo "服务实例 [$instance_name] 当前已有节点:"
  if [ -z "$current_node_id" ]; then
    echo "  (无)"
  else
    local node_ids=()
    IFS=',' read -r -a node_ids <<< "$current_node_id"
    local i=1
    for nid in "${node_ids[@]}"; do
      [ -z "$nid" ] && continue
      echo "  $i) $nid"
      i=$((i + 1))
    done
  fi
  echo "-----------------------------------------"
}

# 显示主菜单
enable_show_menu() {
  clear
  echo "========================================="
  echo "        Soga 后端管理脚本               "
  echo "========================================="
  echo "1)  安装 Soga"
  echo "2)  管理 API 凭证"
  echo "3)  编辑指定 Soga 的配置"
  echo "4)  重启指定 Soga 的服务"
  echo "5)  添加指定 Soga 的节点"
  echo "6)  删除指定 Soga 的节点"
  echo "7)  检查已装 Soga 的服务状态"
  echo "8)  更新/修改指定 Soga 的版本"
  echo "9)  删除指定 Soga 的服务"
  echo "10) 查看指定 Soga 的 docker-compose.yml 配置"
  echo "11) 查看指定 Soga 的日志"
  echo "12) 删除全部"
  echo "0)  退出"
  echo "========================================="
}

# 选择服务实例对应的 compose 文件
# 返回码: 0=已选择, 1=错误/无实例, 2=用户选择返回主菜单
enable_choose_compose() {
  echo ">>> 请选择一个服务实例:"
  local service_dirs=()
  while IFS= read -r line; do
    [ -n "$line" ] && service_dirs+=("$line")
  done < <(get_service_instances)

  if [ ${#service_dirs[@]} -eq 0 ]; then
    echo "未找到任何 Soga 服务实例。"
    return 1
  fi

  local i=0
  for dir in "${service_dirs[@]}"; do
    printf "%d) %s\n" "$((i + 1))" "$dir"
    i=$((i + 1))
  done
  echo "0) 返回主菜单"

  local choice
  read -r -p "请输入选择的编号 [0-${#service_dirs[@]}]: " choice
  if [ "$choice" = "0" ]; then
    return 2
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

# 辅助调用 choose_compose，统一处理返回主菜单与错误提示
select_instance_or_return() {
  enable_choose_compose
  local rc=$?
  if [ "$rc" -eq 2 ]; then
    return 1
  elif [ "$rc" -ne 0 ]; then
    pause_return_menu
    return 1
  fi
  return 0
}

# ========================
# 2. API 凭证管理
# ========================
add_credential() {
  init_credentials_file
  echo ">>> 添加 API 凭证 (输入 0 返回上一级)"
  local name url key

  read -r -p "请输入凭证名称 (例如 user1，输入 0 返回): " name
  if [ "$name" = "0" ]; then return; fi
  if [ -z "$name" ]; then
    echo "名称不能为空。"
    read -r -p "按回车键继续..." _
    return
  fi

  # 检查名称是否重复
  if jq -e --arg name "$name" '.[] | select(.name == $name)' "$CREDENTIALS_FILE" >/dev/null; then
    echo "错误：该名称的凭证已存在。"
    read -r -p "按回车键继续..." _
    return
  fi

  read -r -p "请输入 webapi_url (含 https://、以 / 结尾，输入 0 返回): " url
  if [ "$url" = "0" ]; then return; fi
  if [ -z "$url" ]; then
    echo "URL 不能为空。"
    read -r -p "按回车键继续..." _
    return
  fi

  read -r -p "请输入 webapi_key (输入 0 返回): " key
  if [ "$key" = "0" ]; then return; fi
  if [ -z "$key" ]; then
    echo "Key 不能为空。"
    read -r -p "按回车键继续..." _
    return
  fi

  local temp_file
  temp_file=$(mktemp)
  if jq --arg name "$name" --arg url "$url" --arg key "$key" \
    '. += [{"name": $name, "url": $url, "key": $key}]' \
    "$CREDENTIALS_FILE" > "$temp_file"; then
    mv "$temp_file" "$CREDENTIALS_FILE"
    echo "凭证 '$name' 已添加。"
  else
    rm -f "$temp_file"
    echo "错误：保存凭证失败。"
  fi
  read -r -p "按回车键继续..." _
}

list_credentials() {
  init_credentials_file
  echo ">>> 可用的 API 凭证:"
  local len
  len=$(jq 'length' "$CREDENTIALS_FILE")
  if [ "$len" -eq 0 ]; then
    echo "没有找到任何凭证。"
    return 1
  fi
  jq -r 'to_entries[] | "\(.key + 1)) \(.value.name)  [\(.value.url)]"' "$CREDENTIALS_FILE"
  return 0
}

delete_credential() {
  init_credentials_file
  if ! list_credentials; then
    read -r -p "按回车键继续..." _
    return
  fi
  echo "0) 返回上一级"

  local len choice
  len=$(jq 'length' "$CREDENTIALS_FILE")
  read -r -p "请输入要删除的凭证编号 [0-$len]: " choice
  if [ "$choice" = "0" ]; then return; fi
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$len" ]; then
    echo "无效的编号。"
    read -r -p "按回车键继续..." _
    return
  fi

  local index=$((choice - 1))
  local temp_file
  temp_file=$(mktemp)
  if jq "del(.[$index])" "$CREDENTIALS_FILE" > "$temp_file"; then
    mv "$temp_file" "$CREDENTIALS_FILE"
    echo "凭证已删除。"
  else
    rm -f "$temp_file"
    echo "错误：删除凭证失败。"
  fi
  read -r -p "按回车键继续..." _
}

manage_credentials() {
  init_credentials_file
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
    read -r -p "请选择一个操作 [0-3]: " cred_choice
    case "$cred_choice" in
      1) add_credential ;;
      2) list_credentials; echo; read -r -p "按回车键继续..." _ ;;
      3) delete_credential ;;
      0) break ;;
      *) echo "无效选项，请重新输入。"; read -r -p "按回车键继续..." _ ;;
    esac
  done
}

# ========================
# 1. 安装 Soga
# ========================
install_soga() {
  init_credentials_file
  echo ">>> 安装 Soga (任意输入步骤输入 0 可返回主菜单)..."

  if ! list_credentials; then
    echo "没有可用的 API 凭证，请先通过「管理 API 凭证」添加。"
    pause_return_menu
    return
  fi
  echo "0) 返回主菜单"

  local len choice
  len=$(jq 'length' "$CREDENTIALS_FILE")
  read -r -p "请选择要使用的 API 凭证编号 [0-$len]: " choice
  if [ "$choice" = "0" ]; then return; fi
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "$len" ]; then
    echo "无效的编号。"
    pause_return_menu
    return
  fi

  local index=$((choice - 1))
  local webapi_url webapi_key
  webapi_url=$(jq -r ".[$index].url" "$CREDENTIALS_FILE")
  webapi_key=$(jq -r ".[$index].key" "$CREDENTIALS_FILE")

  local instance_name server_type soga_version
  read -r -p "请输入此 Soga 实例的名称 (例如 v2ray-us，仅支持字母/数字/下划线/连字符，输入 0 返回主菜单): " instance_name
  if [ "$instance_name" = "0" ]; then return; fi
  if [ -z "$instance_name" ] || ! [[ "$instance_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
    echo "实例名称不合法（不能为空，且仅支持字母、数字、下划线、点、连字符）。"
    pause_return_menu
    return
  fi

  read -r -p "请输入 server_type (如 ss/v2ray/trojan 等，输入 0 返回主菜单): " server_type
  if [ "$server_type" = "0" ]; then return; fi
  if [ -z "$server_type" ] || ! [[ "$server_type" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
    echo "server_type 不合法。"
    pause_return_menu
    return
  fi

  local service_name="${instance_name}-${server_type}"

  if [ -d "$SOGA_DIR/$service_name" ]; then
    echo "错误：服务实例 '$service_name' 已存在。"
    pause_return_menu
    return
  fi

  if docker ps -a --format '{{.Names}}' | grep -Fxq "$service_name"; then
    echo "错误：容器名称 '$service_name' 已存在，请使用其他名称。"
    pause_return_menu
    return
  fi

  read -r -p "请输入 Soga 版本 (直接回车默认为 latest，输入 0 返回主菜单): " soga_version
  if [ "$soga_version" = "0" ]; then return; fi
  soga_version=${soga_version:-latest}
  if ! [[ "$soga_version" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
    echo "版本号格式不合法。"
    pause_return_menu
    return
  fi

  echo "node_id 将留空，安装后请使用「添加指定 Soga 的节点」功能添加。"

  mkdir -p "$SOGA_DIR/$service_name/data"
  COMPOSE_FILE="$SOGA_DIR/$service_name/docker-compose.yml"
  cat > "$COMPOSE_FILE" <<EOF
services:
  soga:
    image: vaxilu/soga:${soga_version}
    container_name: $service_name
    restart: always
    network_mode: host
    volumes:
      - /etc/soga/$service_name/data:/etc/soga
      - /usr/share/zoneinfo/Asia/Singapore:/etc/localtime:ro
    environment:
      - TZ=Asia/Singapore
      - type=xboard
      - server_type=$server_type
      - api=webapi
      - webapi_url=$webapi_url
      - webapi_key=$webapi_key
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
    echo "错误：启动 Soga 服务失败，请检查配置或日志。"
  fi
  pause_return_menu
}

# ========================
# 3. 编辑指定 Soga 的配置
# ========================
edit_soga() {
  echo ">>> 编辑指定 Soga 的配置"
  if ! select_instance_or_return; then return; fi

  echo "正在使用 nano 编辑文件：$COMPOSE_FILE"
  nano "$COMPOSE_FILE"
  echo "配置已保存，正在应用配置..."
  if docker compose -f "$COMPOSE_FILE" up -d; then
    echo "配置已生效。"
  else
    echo "错误：应用配置失败，请检查 docker-compose.yml 语法。"
  fi
  pause_return_menu
}

# ========================
# 4. 重启指定 Soga 的服务
# ========================
restart_soga() {
  echo ">>> 重启指定 Soga 的服务"
  if ! select_instance_or_return; then return; fi

  echo "正在重启服务：$COMPOSE_FILE"
  if docker compose -f "$COMPOSE_FILE" restart; then
    echo "服务已重启。"
  else
    echo "错误：重启服务失败。"
  fi
  pause_return_menu
}

# ========================
# 5. 添加指定 Soga 的节点（列出已有节点，支持一次添加多个）
# ========================
add_node() {
  echo ">>> 添加指定 Soga 的节点"
  if ! select_instance_or_return; then return; fi

  if ! has_node_id_entry "$COMPOSE_FILE"; then
    echo "错误：$COMPOSE_FILE 中未找到 node_id= 配置项，请先编辑配置。"
    pause_return_menu
    return
  fi

  display_instance_nodes "$COMPOSE_FILE"

  local raw_input
  read -r -p "请输入要添加的 node_id (支持一次添加多个，用逗号或空格分隔，如 1,2,3；输入 0 返回主菜单): " raw_input
  if [ "$raw_input" = "0" ]; then return; fi
  if [ -z "${raw_input//[,[:space:]]/}" ]; then
    echo "node_id 不能为空。"
    pause_return_menu
    return
  fi

  # 将逗号替换为空格以便拆分为数组
  local normalized_input="${raw_input//,/ }"
  local input_ids=()
  read -r -a input_ids <<< "$normalized_input"

  # 读取已有节点
  local current_node_id
  current_node_id=$(get_current_node_ids "$COMPOSE_FILE")
  local existing_ids=()
  if [ -n "$current_node_id" ]; then
    IFS=',' read -r -a existing_ids <<< "$current_node_id"
  fi

  local added_ids=()
  local skipped_existing=()
  local skipped_invalid=()

  for nid in "${input_ids[@]}"; do
    [ -z "$nid" ] && continue
    if ! [[ "$nid" =~ ^[1-9][0-9]*$ ]]; then
      skipped_invalid+=("$nid")
      continue
    fi

    local exists=0
    for eid in "${existing_ids[@]}"; do
      if [ "$eid" = "$nid" ]; then
        exists=1
        break
      fi
    done

    if [ "$exists" -eq 1 ]; then
      skipped_existing+=("$nid")
    else
      existing_ids+=("$nid")
      added_ids+=("$nid")
    fi
  done

  if [ ${#skipped_invalid[@]} -gt 0 ]; then
    echo "以下无效的 node_id 已忽略（需为正整数）: ${skipped_invalid[*]}"
  fi
  if [ ${#skipped_existing[@]} -gt 0 ]; then
    echo "以下 node_id 已存在（或重复输入），已跳过: ${skipped_existing[*]}"
  fi

  if [ ${#added_ids[@]} -eq 0 ]; then
    echo "没有新增任何节点，未修改配置。"
    pause_return_menu
    return
  fi

  local new_node_id
  new_node_id=$(IFS=,; echo "${existing_ids[*]}")
  set_node_ids "$COMPOSE_FILE" "$new_node_id"

  echo "已添加节点: ${added_ids[*]}"
  echo "正在重启服务以应用新配置..."
  if docker compose -f "$COMPOSE_FILE" up -d; then
    echo "节点添加完成。"
    display_instance_nodes "$COMPOSE_FILE"
  else
    echo "错误：应用配置失败。"
  fi
  pause_return_menu
}

# ========================
# 6. 删除指定 Soga 的节点（列出已有节点，支持一次删除多个）
# ========================
delete_node() {
  echo ">>> 删除指定 Soga 的节点"
  if ! select_instance_or_return; then return; fi

  display_instance_nodes "$COMPOSE_FILE"

  local current_node_id
  current_node_id=$(get_current_node_ids "$COMPOSE_FILE")
  if [ -z "$current_node_id" ]; then
    echo "当前没有配置任何 node_id。"
    pause_return_menu
    return
  fi

  local raw_input
  read -r -p "请输入要删除的 node_id (支持一次删除多个，用逗号或空格分隔，如 1,2,3；输入 0 返回主菜单): " raw_input
  if [ "$raw_input" = "0" ]; then return; fi
  if [ -z "${raw_input//[,[:space:]]/}" ]; then
    echo "node_id 不能为空。"
    pause_return_menu
    return
  fi

  local normalized_input="${raw_input//,/ }"
  local target_ids=()
  read -r -a target_ids <<< "$normalized_input"

  local existing_ids=()
  IFS=',' read -r -a existing_ids <<< "$current_node_id"

  local removed_ids=()
  local not_found_ids=()
  local new_node_ids=()

  # 检查输入中哪些存在、哪些不存在（去重）
  local unique_targets=()
  for tid in "${target_ids[@]}"; do
    [ -z "$tid" ] && continue
    local seen=0
    for u in "${unique_targets[@]}"; do
      if [ "$u" = "$tid" ]; then seen=1; break; fi
    done
    [ "$seen" -eq 1 ] && continue
    unique_targets+=("$tid")

    local found=0
    for eid in "${existing_ids[@]}"; do
      if [ "$eid" = "$tid" ]; then
        found=1
        break
      fi
    done
    if [ "$found" -eq 1 ]; then
      removed_ids+=("$tid")
    else
      not_found_ids+=("$tid")
    fi
  done

  if [ ${#not_found_ids[@]} -gt 0 ]; then
    echo "以下 node_id 不存在，已忽略: ${not_found_ids[*]}"
  fi

  if [ ${#removed_ids[@]} -eq 0 ]; then
    echo "没有匹配到可删除的节点，未修改配置。"
    pause_return_menu
    return
  fi

  # 构建删除后的节点列表
  for eid in "${existing_ids[@]}"; do
    [ -z "$eid" ] && continue
    local should_remove=0
    for rid in "${removed_ids[@]}"; do
      if [ "$eid" = "$rid" ]; then
        should_remove=1
        break
      fi
    done
    if [ "$should_remove" -eq 0 ]; then
      new_node_ids+=("$eid")
    fi
  done

  local new_node_id
  new_node_id=$(IFS=,; echo "${new_node_ids[*]}")
  set_node_ids "$COMPOSE_FILE" "$new_node_id"

  echo "已删除节点: ${removed_ids[*]}"
  echo "正在重启服务以应用新配置..."
  if docker compose -f "$COMPOSE_FILE" up -d; then
    echo "节点删除完成。"
    display_instance_nodes "$COMPOSE_FILE"
  else
    echo "错误：应用配置失败。"
  fi
  pause_return_menu
}

# ========================
# 7. 检查已装 Soga 的服务状态
# ========================
check_services() {
  echo ">>> 检查已装 Soga 的服务状态..."
  local service_dirs=()
  while IFS= read -r line; do
    [ -n "$line" ] && service_dirs+=("$line")
  done < <(get_service_instances)

  if [ ${#service_dirs[@]} -eq 0 ]; then
    echo "未找到任何已安装的 Soga 服务实例。"
    pause_return_menu
    return
  fi

  echo "--------------------------------------------------------------------------------"
  printf "%-22s %-24s %-22s %s\n" "实例名称" "镜像版本" "容器状态" "节点(node_id)"
  echo "--------------------------------------------------------------------------------"
  for dir in "${service_dirs[@]}"; do
    local cfile="$SOGA_DIR/$dir/docker-compose.yml"
    local cname image status nodes
    cname=$(get_container_name "$cfile")
    image=$(get_compose_image "$cfile")
    nodes=$(get_current_node_ids "$cfile")
    [ -z "$nodes" ] && nodes="(空)"

    if [ -n "$cname" ]; then
      status=$(docker ps -a --filter "name=^/${cname}$" --format '{{.Status}}')
      [ -z "$status" ] && status="未创建容器"
    else
      status="未知容器名"
    fi

    printf "%-22s %-24s %-22s %s\n" "$dir" "${image:-未知}" "$status" "$nodes"
  done
  echo "--------------------------------------------------------------------------------"
  pause_return_menu
}

# ========================
# 8. 更新/修改指定 Soga 的版本
# ========================
update_soga() {
  echo ">>> 更新/修改指定 Soga 的版本"
  if ! select_instance_or_return; then return; fi

  local current_image
  current_image=$(get_compose_image "$COMPOSE_FILE")
  echo "当前镜像: $current_image"
  local new_version
  read -r -p "请输入新的 Soga 版本 (直接回车拉取当前版本最新镜像，输入 'latest' 使用最新版，输入 0 返回主菜单): " new_version
  if [ "$new_version" = "0" ]; then return; fi

  local changed=0
  if [ -n "$new_version" ]; then
    if ! [[ "$new_version" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
      echo "错误：版本号格式不合法。"
      pause_return_menu
      return
    fi
    sed -i -E "/^[[:space:]]*image:[[:space:]]*/s|image:.*|image: vaxilu/soga:${new_version}|" "$COMPOSE_FILE"
    changed=1
    echo "目标镜像已设置为 vaxilu/soga:${new_version}"
  fi

  echo "正在拉取 Soga 镜像..."
  if ! docker compose -f "$COMPOSE_FILE" pull; then
    echo "错误：拉取镜像失败，请检查网络或版本号。"
    if [ "$changed" -eq 1 ] && [ -n "$current_image" ]; then
      sed -i -E "/^[[:space:]]*image:[[:space:]]*/s|image:.*|image: ${current_image}|" "$COMPOSE_FILE"
      echo "已自动回滚镜像配置为: $current_image"
    fi
    pause_return_menu
    return
  fi

  echo "正在重启服务..."
  if ! docker compose -f "$COMPOSE_FILE" up -d; then
    echo "错误：重启服务失败。"
    pause_return_menu
    return
  fi

  echo "Soga 更新操作完成。"
  pause_return_menu
}

# ========================
# 9. 删除指定 Soga 的服务
# ========================
delete_soga_instance() {
  echo ">>> 删除指定 Soga 的服务"
  if ! select_instance_or_return; then return; fi

  local instance_name
  instance_name=$(basename "$(dirname "$COMPOSE_FILE")")

  local confirm
  read -r -p "!!! 警告：此操作将删除 Soga 服务实例 ($instance_name) 的配置和容器，且无法恢复。确认删除请输入 y，输入 0 或 N 返回主菜单 (y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "操作已取消。"
    pause_return_menu
    return
  fi

  echo ">>> 正在停止并删除 Soga 服务 ($instance_name)..."
  docker compose -f "$COMPOSE_FILE" down --remove-orphans || echo "处理 $COMPOSE_FILE 时出错，但将继续。"

  echo ">>> 正在删除 Soga 配置目录..."
  local soga_instance_dir
  soga_instance_dir=$(dirname "$COMPOSE_FILE")
  if [ -d "$soga_instance_dir" ]; then
    rm -rf "$soga_instance_dir"
    echo "配置目录 $soga_instance_dir 已删除。"
  else
    echo "配置目录 $soga_instance_dir 未找到。"
  fi

  echo "Soga 服务 ($instance_name) 已成功删除。"
  pause_return_menu
}

# ========================
# 10. 查看指定 Soga 的 docker-compose.yml 配置
# ========================
view_soga_compose() {
  echo ">>> 查看指定 Soga 的 docker-compose.yml 配置"
  if ! select_instance_or_return; then return; fi

  echo "查看文件内容：$COMPOSE_FILE"
  echo "-----------------------------------------"
  cat "$COMPOSE_FILE"
  echo "-----------------------------------------"
  pause_return_menu
}

# ========================
# 11. 查看指定 Soga 的日志
# ========================
view_soga_logs() {
  echo ">>> 查看指定 Soga 的日志"
  if ! select_instance_or_return; then return; fi

  local container_name
  container_name=$(get_container_name "$COMPOSE_FILE")

  if [ -z "$container_name" ]; then
    echo "在 $COMPOSE_FILE 中找不到容器名称。"
    pause_return_menu
    return
  fi

  if ! docker ps -a --format '{{.Names}}' | grep -Fxq "$container_name"; then
    echo "容器 '$container_name' 尚未创建或不存在。"
    pause_return_menu
    return
  fi

  echo "正在显示容器 '$container_name' 的日志 (按 Ctrl+C 停止并返回主菜单)..."
  # 捕获父 Shell 的 SIGINT（不使用空字符串，确保子进程 docker logs 能正常收到 Ctrl+C）
  local old_int_trap
  old_int_trap=$(trap -p INT)
  trap ':' INT
  docker logs --tail 100 -f "$container_name" || true
  if [ -n "$old_int_trap" ]; then
    eval "$old_int_trap"
  else
    trap - INT
  fi
  echo ""
  echo "日志查看已停止。"
  pause_return_menu
}

# ========================
# 12. 删除全部
# ========================
delete_all_soga() {
  echo ">>> 删除全部 Soga 服务和配置"
  local confirm
  read -r -p "!!! 警告：此操作将删除所有 Soga 配置、凭证和容器，且无法恢复。确认删除请输入 y，输入 0 或 N 返回主菜单 (y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "操作已取消。"
    pause_return_menu
    return
  fi

  echo ">>> 正在停止并删除所有 Soga 服务..."

  if [ ! -d "$SOGA_DIR" ]; then
    echo "Soga 配置目录 ($SOGA_DIR) 不存在，无需操作。"
    pause_return_menu
    return
  fi

  find "$SOGA_DIR" -name "docker-compose.yml" -print0 | while IFS= read -r -d $'\0' compose_file; do
    echo "正在处理 $compose_file..."
    docker compose -f "$compose_file" down --rmi all -v --remove-orphans || echo "处理 $compose_file 时出错，但将继续。"
  done

  echo ">>> 正在删除 Soga 配置目录..."
  rm -rf "$SOGA_DIR"

  echo "所有 Soga 服务和配置已成功删除。"
  pause_return_menu
}

# 主循环
while true; do
  enable_show_menu
  read -r -p "请输入选项 [0-12]: " choice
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
    *)  echo "无效选项，请重新输入。"; read -r -p "按回车键继续..." _ ;;
  esac
done
