#!/bin/bash
# Debian 12 · Soga 多实例管理
[ "$EUID" -eq 0 ] || { echo "请使用 root 或 sudo 运行此脚本。"; exit 1; }
set -o pipefail
umask 077
unset COMPOSE_PROJECT_NAME
SOGA_DIR="/etc/soga"
CREDENTIALS_FILE="$SOGA_DIR/credentials.json"

pause() { read -r -p "按回车键返回主菜单..." _ || true; }
fail() { echo "$1" >&2; pause; return 1; }

# 所有输入框都可用 0 或 EOF 取消。
ask() {
  local input
  if [[ $3 == secret ]]; then
    IFS= read -rs -p "$2" input || return 1
    echo
  else
    read -r -p "$2" input || return 1
  fi
  [[ $input != 0 ]] || return 1
  printf -v "$1" '%s' "$input"
}

confirm() {
  local answer
  ask answer "$1 确认请输入 y，0 返回主菜单 [y/N]：" && [[ $answer == [yY] ]]
}

choose_index() {
  local number
  echo "0) 返回主菜单"
  ask number "请选择$1编号 [0-$2]：" || return 1
  if ! [[ $number =~ ^[1-9][0-9]*$ ]] || ! [ "$number" -le "$2" ] 2>/dev/null; then
    fail "编号无效。"; return 1
  fi
  INDEX=$((number - 1))
}

install_packages() {
  echo "正在安装 $* ..."
  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"
}

ensure_docker() {
  if ! command -v docker >/dev/null; then
    command -v curl >/dev/null || install_packages curl || return 1
    echo "正在安装 Docker ..."
    curl -sSL https://get.docker.com | bash || return 1
  fi
  if ! docker compose version >/dev/null 2>&1; then
    install_packages docker-compose-plugin || return 1
    docker compose version >/dev/null || return 1
  fi
  if ! docker info >/dev/null 2>&1; then
    systemctl enable --now docker && docker info >/dev/null
  fi
}

# API 凭证仅在安装时复制到实例，修改凭证库不会改动已有实例。
ensure_credentials() {
  command -v jq >/dev/null || install_packages jq || return 1
  mkdir -p "$SOGA_DIR" || return 1
  if [[ ! -e $CREDENTIALS_FILE ]]; then
    printf '[]\n' > "$CREDENTIALS_FILE" || return 1
  fi
  chmod 600 "$CREDENTIALS_FILE" &&
    jq -es 'length == 1 and (.[0] | type == "array" and all(.[];
      (.name, .url, .key) | type == "string" and length > 0))' "$CREDENTIALS_FILE" >/dev/null
}

list_credentials() {
  jq -r 'to_entries[] | "\(.key+1)) \(.value.name)  [\(.value.url)]"' "$CREDENTIALS_FILE"
}

choose_credential() {
  local count
  count=$(jq 'length' "$CREDENTIALS_FILE") || return 1
  (( count )) || { fail "暂无 API 凭证，请先在菜单 2 添加。"; return 1; }
  list_credentials
  choose_index "凭证" "$count"
}

save_credentials() {
  local tmp
  tmp=$(mktemp "$SOGA_DIR/.credentials.XXXXXX") || return 1
  if jq -e --arg action "$1" --argjson i "$2" --arg n "$3" --arg u "$4" \
    --rawfile k <(printf '%s' "$5") 'if $action == "delete" then del(.[$i])
    else .[$i] = {name:$n, url:$u, key:$k} end' "$CREDENTIALS_FILE" > "$tmp" &&
    mv -f -- "$tmp" "$CREDENTIALS_FILE"; then
    echo "凭证已保存。"
  else
    rm -f -- "$tmp"
    fail "保存凭证失败。"
  fi
}

manage_credentials() {
  ensure_credentials || { fail "无法读写凭证库，请检查 jq 和 $CREDENTIALS_FILE。"; return; }
  local op name url key index
  while true; do
    echo "API 凭证管理（仅影响后续安装，任意步骤输入 0 返回主菜单）"
    echo "1) 添加凭证    2) 列出凭证    3) 删除凭证    4) 修改凭证    0) 返回主菜单"
    ask op "请选择操作 [0-4]：" || return
    case $op in
      1|4)
        if [[ $op == 4 ]]; then
          choose_credential || return
          index=$INDEX
          echo "重新填写该凭证的名称、地址和密钥。"
        else
          index=$(jq 'length' "$CREDENTIALS_FILE")
        fi
        ask name "凭证名称：" || return
        [[ -n $name ]] || { fail "名称不能为空。"; return; }
        if jq -e --arg n "$name" --argjson i "$index" 'del(.[$i]) | any(.[]; .name == $n)' "$CREDENTIALS_FILE" >/dev/null; then
          fail "凭证名称已存在。"; return
        fi
        ask url "webapi_url（含 http:// 或 https://）：" || return
        [[ $url =~ ^https?://[^/[:space:]]+(/[^[:space:]]*)?$ ]] || { fail "URL 格式无效。"; return; }
        ask key "webapi_key（输入不显示）：" secret || return
        [[ -n $key ]] || { fail "密钥不能为空。"; return; }
        save_credentials set "$index" "$name" "$url" "$key" || return
        key="" ;;
      2) list_credentials
         jq -e 'length > 0' "$CREDENTIALS_FILE" >/dev/null || echo "暂无 API 凭证。" ;;
      3) choose_credential || return
         confirm "将删除第 $((INDEX+1)) 项凭证。" || return
         save_credentials delete "$INDEX" || return ;;
      *) echo "无效选项。" ;;
    esac
    read -r -p "按回车继续管理，输入 0 返回主菜单：" op || return
    [[ $op != 0 ]] || return
  done
}

list_instances() {
  local -n list=$1
  local file dir services failed=0 LC_ALL=C
  list=()
  for file in "$SOGA_DIR"/*/docker-compose.yml; do
    dir=${file%/*}
    [[ -f $file && ! -L $file && ! -L $dir ]] || continue
    [[ ${dir##*/} =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || continue
    services=$(docker compose -f "$file" config --services) || { failed=1; continue; }
    grep -Fxq soga <<< "$services" && list+=("${dir##*/}")
  done
  return "$failed"
}

choose_instance() {
  local instances i
  list_instances instances
  (( ${#instances[@]} )) || { fail "未找到 Soga 服务实例。"; return 1; }
  for i in "${!instances[@]}"; do
    printf '%d) %s\n' "$((i+1))" "${instances[i]}"
  done
  choose_index "实例" "${#instances[@]}" || return 1
  INSTANCE=${instances[INDEX]}
  COMPOSE_FILE="$SOGA_DIR/$INSTANCE/docker-compose.yml"
}

compose() { docker compose -f "$COMPOSE_FILE" "$@"; }

# 只处理唯一的目标字段，原样保留其他行、引号及行尾注释。
field() {
  awk -v key="$2" -v write="$(( $# == 3 ))" -v value="$3" '
    BEGIN {
      re = "^[ \t]*" key ":[ \t]*[\"\047]?"
      if (key == "node_id") re = "^[ \t]*(-[ \t]*[\"\047]?node_id=|node_id:[ \t]*[\"\047]?)"
    }
    match($0, re) {
      count++
      prefix = substr($0, 1, RLENGTH)
      rest = substr($0, RLENGTH+1)
      match(rest, /["\047]?[ \t]*(#.*)?$/)
      old = substr(rest, 1, RSTART-1)
      suffix = substr(rest, RSTART)
      if (write) {
        if (prefix ~ /node_id:[ \t]*$/) value = "\"" value "\""
        $0 = prefix value suffix
      }
    }
    write { print }
    END { if (count != 1) exit 1; if (!write) print old }
  ' "$1"
}

valid_tag() { [[ $1 =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ ]]; }

# 按输入顺序去重并计算增删后的列表。只接受正整数。
merge_nodes() {
  local op=$1 current=$2 raw=$3 id ids inputs result=() skipped=() IFS=$' \t'
  local -A seen=() selected=()
  raw=${raw//，/,}
  read -ra inputs <<< "${raw//,/ }"
  (( ${#inputs[@]} )) || { fail "节点编号不能为空。"; return 1; }
  for id in "${inputs[@]}"; do
    if [[ $id =~ ^[1-9][0-9]*$ ]]; then
      selected[$id]=1
    else
      skipped+=("$id")
    fi
  done
  read -ra ids <<< "${current//,/ }"
  for id in "${ids[@]}"; do
    [[ $id =~ ^[1-9][0-9]*$ ]] || { fail "现有 node_id 格式异常，请先编辑配置。"; return 1; }
    [[ -z ${seen[$id]} ]] || continue
    seen[$id]=1
    [[ $op == del && ${selected[$id]} ]] || result+=("$id")
  done
  for id in "${inputs[@]}"; do
    [[ $id =~ ^[1-9][0-9]*$ ]] || continue
    if [[ $op == add && ! ${seen[$id]} ]]; then
      seen[$id]=1
      result+=("$id")
    elif [[ $op == add || ! ${seen[$id]} ]]; then
      skipped+=("$id")
    fi
  done
  (( ${#skipped[@]} == 0 )) || echo "已忽略无效、重复或不匹配的编号：${skipped[*]}"
  IFS=,
  NODES=${result[*]}
  [[ $NODES != "${current//[[:space:]]/}" ]] || { fail "节点未变化。"; return 1; }
}

install_soga() {
  local name stype svc dir ver raw env existing containers
  echo "安装 Soga（XBoard，任意步骤输入 0 返回主菜单）"
  ensure_credentials || { fail "无法读取凭证库，请检查 jq 和 $CREDENTIALS_FILE。"; return; }
  choose_credential || return
  ask name "实例名称（字母、数字、下划线或连字符）：" || return
  [[ $name =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] || { fail "实例名称无效。"; return; }
  ask stype "server_type（如 ss、v2ray、trojan）：" || return
  [[ $stype =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] || { fail "server_type 无效。"; return; }
  svc="$name-$stype"
  dir="$SOGA_DIR/$svc"
  for existing in "$SOGA_DIR"/*; do
    [[ ${existing,,} != "${dir,,}" ]] || { fail "实例已存在，请更换名称。"; return; }
  done
  ask ver "镜像版本（回车默认 latest）：" || return
  ver=${ver:-latest}
  valid_tag "$ver" || { fail "版本号无效。"; return; }
  ask raw "节点 ID（多个用逗号或空格分隔，留空则稍后添加）：" || return
  NODES=""
  [[ -z $raw ]] || merge_nodes add "" "$raw" || return

  # JSON 字符串也是 YAML 双引号标量。双写 $ 可避免 Compose 展开密钥。
  env=$(jq -er --argjson i "$INDEX" '.[$i] | ("webapi_url="+.url, "webapi_key="+.key)
    | gsub("\\$"; "$$") | "      - " + tojson' "$CREDENTIALS_FILE") || { fail "凭证读取失败。"; return; }
  ensure_docker || { fail "Docker 或 Compose 不可用。"; return; }
  containers=$(docker ps -a --format '{{.Names}}') || { fail "无法查询容器。"; return; }
  if grep -Fxq -- "$svc" <<< "$containers"; then
    fail "容器 $svc 已存在，请更换实例名称。"; return
  fi

  mkdir -- "$dir" || { fail "无法创建实例目录。"; return; }
  mkdir -- "$dir/data" || { rmdir -- "$dir"; fail "无法创建数据目录。"; return; }
  COMPOSE_FILE="$dir/docker-compose.yml"
  if ! cat > "$COMPOSE_FILE" <<EOF || ! compose config -q || ! compose pull; then
name: soga-${svc,,}
services:
  soga:
    image: vaxilu/soga:$ver
    container_name: $svc
    restart: always
    network_mode: host
    volumes:
      - ./data:/etc/soga
      - /usr/share/zoneinfo/Asia/Singapore:/etc/localtime:ro
    environment:
      - TZ=Asia/Singapore
      - type=xboard
      - server_type=$stype
      - api=webapi
$env
      - node_id=$NODES
      - forbidden_bit_torrent=false
      - log_level=debug
      - default_dns=8.8.8.8,8.8.4.4
      - dns_strategy=ipv4_only
EOF
    rm -f -- "$COMPOSE_FILE"
    rmdir -- "$dir/data" "$dir"
    fail "生成配置或拉取镜像失败，请检查以上错误。"; return
  fi
  if [[ -z $NODES ]]; then
    echo "已安装 $svc。请用菜单 5 添加节点后启动。"
  elif compose up -d; then
    echo "已启动 $svc，节点：$NODES"
  else
    echo "启动失败，已保留 $COMPOSE_FILE，请检查配置和日志。"
  fi
  pause
}

# 在同一目录校验候选文件，拉取成功后才替换原文件。应用失败时恢复原配置。
apply_change() (
  local op=$1 tmp nodes action=(up -d)
  tmp=$(mktemp "${COMPOSE_FILE%/*}/.compose.XXXXXX.yml") || return 1
  trap 'rm -f -- "$tmp"' EXIT
  case $op in
    edit)
      cp -- "$COMPOSE_FILE" "$tmp" || return 1
      nano "$tmp" || return 1
      if cmp -s "$tmp" "$COMPOSE_FILE"; then echo "配置未修改。"; return 0; fi ;;
    node_id|image) field "$COMPOSE_FILE" "$op" "$2" > "$tmp" || return 1 ;;
  esac
  docker compose -f "$tmp" config -q soga || return 1
  nodes=$(field "$tmp" node_id) || { echo "需要唯一的 node_id 配置。"; return 1; }
  if [[ $op == image ]]; then
    docker compose -f "$tmp" pull || return 1
  fi
  ln -- "$COMPOSE_FILE" "$tmp.bak" || return 1
  if ! mv -f -- "$tmp" "$COMPOSE_FILE"; then rm -f -- "$tmp.bak"; return 1; fi
  [[ -n $nodes ]] || action=(down)
  if ! compose "${action[@]}"; then
    if mv -f -- "$tmp.bak" "$COMPOSE_FILE"; then
      echo "已恢复原配置文件。"
    else
      echo "请手动恢复备份：$tmp.bak"
    fi
    return 1
  fi
  rm -f -- "$tmp.bak"
  if [[ -z $nodes ]]; then echo "未配置节点，实例已停用。"; else echo "配置已应用。"; fi
)

change_nodes() {
  local op=$1 current raw
  current=$(field "$COMPOSE_FILE" node_id) || { fail "请先编辑配置，确保有唯一的 node_id。"; return; }
  echo "[$INSTANCE] 已有节点：${current:-(无)}"
  if [[ $op == del ]]; then
    [[ -n $current ]] || { fail "当前没有可删除的节点。"; return; }
    echo "删除全部节点会停用该实例，配置和数据将保留。"
  fi
  ask raw "要$2的节点 ID（多个用逗号或空格分隔，0 返回主菜单）：" || return
  merge_nodes "$op" "$current" "$raw" || return
  if apply_change node_id "$NODES"; then
    echo "[$INSTANCE] 当前节点：${NODES:-(无)}"
  else
    echo "节点变更失败，请检查配置和服务状态。"
  fi
  pause
}

update_soga() {
  local cur repo ver
  cur=$(field "$COMPOSE_FILE" image) || { fail "找不到唯一的镜像配置。"; return; }
  echo "当前镜像：$cur"
  ask ver "目标版本（回车更新当前标签，0 返回主菜单）：" || return
  if [[ -n $ver ]]; then
    valid_tag "$ver" || { fail "版本号无效。"; return; }
    repo=${cur%@*}
    [[ ${repo##*/} != *:* ]] || repo=${repo%:*}
    cur="$repo:$ver"
  fi
  if apply_change image "$cur"; then echo "镜像已更新：$cur"; else echo "更新失败，请检查版本和服务状态。"; fi
  pause
}

check_services() {
  local instances name COMPOSE_FILE image nodes status
  list_instances instances
  (( ${#instances[@]} )) || { fail "未找到 Soga 服务实例。"; return; }
  echo "实例名称               镜像版本                   容器状态                   节点 ID"
  for name in "${instances[@]}"; do
    COMPOSE_FILE="$SOGA_DIR/$name/docker-compose.yml"
    image=$(field "$COMPOSE_FILE" image)
    nodes=$(field "$COMPOSE_FILE" node_id) || nodes="未知"
    status=$(compose ps -a --format '{{.Status}}' soga) || status="查询失败"
    printf '%-22s %-26s %-26s %s\n' "$name" "${image:-未知}" "${status:-未创建容器}" "${nodes:-(无)}"
  done
  pause
}

remove_instance() {
  local dir="$SOGA_DIR/$1"
  local COMPOSE_FILE="$dir/docker-compose.yml"
  compose config -q soga || { echo "无法确认 $1 的 soga 服务，已取消删除。"; return 1; }
  compose down -v || { echo "停止 $1 失败，已保留实例目录。"; return 1; }
  rm -rf -- "$dir" || return 1
  echo "已删除实例 $1。"
}

delete_all() {
  local instances name images img used failed=0
  echo "将删除本脚本管理的所有 Soga 实例、数据、API 凭证及未使用的 vaxilu/soga 镜像。"
  confirm "操作不可恢复。" || return
  list_instances instances || { fail "无法读取部分实例配置，已取消清理。"; return; }
  for name in "${instances[@]}"; do
    remove_instance "$name" || failed=1
  done
  (( failed == 0 )) || { fail "部分实例清理失败，已保留凭证和镜像。"; return; }

  rm -f -- "$CREDENTIALS_FILE" || failed=1
  if [[ -d $SOGA_DIR ]] && ! rmdir -- "$SOGA_DIR" 2>/dev/null; then
    echo "$SOGA_DIR 中还有其他文件，已保留。"
  fi
  if command -v docker >/dev/null; then
    images=$(docker images --format '{{.Repository}}:{{.Tag}}' vaxilu/soga) || failed=1
    while IFS= read -r img; do
      [[ $img == vaxilu/soga:* && $img != *'<none>' ]] || continue
      used=$(docker ps -aq --filter "ancestor=$img") || { failed=1; continue; }
      if [[ -n $used ]]; then echo "保留其他容器使用的镜像 $img。"; continue; fi
      docker rmi "$img" || failed=1
    done <<< "$images"
  fi
  if (( failed )); then echo "清理未全部完成，请检查以上错误。"; else echo "Soga 清理完成。"; fi
  pause
}

manage_instance() {
  local containers interrupted
  choose_instance || return
  if [[ $1 == 4 || $1 == 11 ]]; then
    containers=$(compose ps -aq) || { fail "无法查询实例容器。"; return; }
  fi
  case $1 in
    3) command -v nano >/dev/null || install_packages nano || { fail "无法安装 nano。"; return; }
       apply_change edit || echo "编辑或应用失败，请检查配置和服务状态。" ;;
    4) if [[ -z $(field "$COMPOSE_FILE" node_id) ]]; then
         echo "请先配置节点。"
       elif [[ -z $containers ]]; then
         compose up -d || echo "创建容器失败。"
       elif compose restart; then echo "服务已重启。"; else echo "重启失败。"; fi ;;
    5) change_nodes add 添加; return ;;
    6) change_nodes del 删除; return ;;
    8) update_soga; return ;;
    9) confirm "将永久删除 $INSTANCE 的容器、配置和数据。" || return
       remove_instance "$INSTANCE" ;;
    10) echo "文件：$COMPOSE_FILE"; cat -- "$COMPOSE_FILE" ;;
    11) [[ -n $containers ]] || { fail "该实例尚未创建容器，暂无日志。"; return; }
        echo "正在查看 $INSTANCE 日志，按 Ctrl+C 返回主菜单。"
        trap 'interrupted=1' INT
        compose logs --tail 100 -f
        trap - INT
        [[ -z $interrupted ]] || return ;;
  esac
  pause
}

while true; do
  [[ ! -t 1 || -z $TERM ]] || clear
  cat <<'EOF'
=========== Soga 管理 ===========
1)  安装 Soga
2)  管理 API 凭证
3)  编辑指定 Soga 的配置
4)  重启指定 Soga 的服务
5)  添加指定 Soga 的节点
6)  删除指定 Soga 的节点
7)  检查已装 Soga 的服务状态
8)  更新或修改指定 Soga 的版本
9)  删除指定 Soga 的服务
10) 查看指定 Soga 的 docker-compose.yml
11) 查看指定 Soga 的日志
12) 彻底删除全部 Soga
0)  退出
=================================
EOF
  read -r -p "请输入选项 [0-12]：" choice || exit 0
  case $choice in
    0) exit 0 ;;
    1) install_soga ;;
    2) manage_credentials ;;
    3|4|5|6|8|9|10|11) manage_instance "$choice" ;;
    7) check_services ;;
    12) delete_all ;;
    *) fail "无效选项。" ;;
  esac
done
