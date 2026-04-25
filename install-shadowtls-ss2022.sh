#!/usr/bin/env bash
set -euo pipefail

# ShadowTLS v3 + Shadowsocks 2022 installer/manager based on sing-box
# Supports Debian/Ubuntu/Alpine. QR is optional: if qrencode cannot be installed, the script still works.

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'
CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="${CONFIG_DIR}/config.json"
DATA_FILE="${CONFIG_DIR}/stss-nodes.tsv"
SHARE_DIR="${CONFIG_DIR}/shadowtls-ss2022"
CLIENT_DIR="${SHARE_DIR}/clients"
LINKS_FILE="${SHARE_DIR}/links.txt"
BIN="/usr/local/bin/sing-box"
SERVICE_NAME="sing-box"
DEFAULT_METHOD="2022-blake3-aes-128-gcm"

say() { echo -e "${GREEN}$*${NC}"; }
warn() { echo -e "${YELLOW}$*${NC}"; }
err() { echo -e "${RED}$*${NC}" >&2; }
info() { echo -e "${CYAN}$*${NC}"; }

need_root() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    err "请使用 root 运行：sudo bash $0"
    exit 1
  fi
}

has_cmd() { command -v "$1" >/dev/null 2>&1; }

os_id() {
  if [ -f /etc/os-release ]; then
    . /etc/os-release
    echo "${ID:-unknown}"
  else
    echo unknown
  fi
}

install_deps() {
  info "安装/检查依赖：curl tar gzip openssl jq ca-certificates，二维码 qrencode 可选..."
  local id; id="$(os_id)"
  case "$id" in
    alpine)
      apk update >/dev/null
      apk add --no-cache bash curl tar gzip openssl jq ca-certificates iproute2 >/dev/null
      apk add --no-cache qrencode >/dev/null 2>&1 || warn "qrencode 安装失败，后续仍会输出链接和客户端配置。"
      update-ca-certificates >/dev/null 2>&1 || true
      ;;
    debian|ubuntu)
      apt-get update -y >/dev/null
      DEBIAN_FRONTEND=noninteractive apt-get install -y curl tar gzip openssl jq ca-certificates iproute2 >/dev/null
      DEBIAN_FRONTEND=noninteractive apt-get install -y qrencode >/dev/null 2>&1 || warn "qrencode 安装失败，后续仍会输出链接和客户端配置。"
      update-ca-certificates >/dev/null 2>&1 || true
      ;;
    centos|rhel|rocky|almalinux|fedora)
      if has_cmd dnf; then
        dnf install -y curl tar gzip openssl jq ca-certificates iproute >/dev/null
        dnf install -y qrencode >/dev/null 2>&1 || warn "qrencode 安装失败，后续仍会输出链接和客户端配置。"
      else
        yum install -y curl tar gzip openssl jq ca-certificates iproute >/dev/null
        yum install -y qrencode >/dev/null 2>&1 || warn "qrencode 安装失败，后续仍会输出链接和客户端配置。"
      fi
      ;;
    *)
      warn "未识别系统：${id}，尝试继续。请确保已安装 curl/tar/gzip/openssl/jq。"
      ;;
  esac
  mkdir -p "$CONFIG_DIR" "$SHARE_DIR" "$CLIENT_DIR" /var/lib/sing-box
}

arch_name() {
  case "$(uname -m)" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l|armv7*) echo "armv7" ;;
    armv6l|armv6*) echo "armv6" ;;
    i386|i686) echo "386" ;;
    *) err "不支持的架构：$(uname -m)"; exit 1 ;;
  esac
}

install_singbox() {
  if has_cmd sing-box || [ -x "$BIN" ]; then
    local ver
    ver="$($BIN version 2>/dev/null | head -n1 || sing-box version 2>/dev/null | head -n1 || true)"
    say "已检测到 sing-box：${ver:-installed}"
    return 0
  fi

  info "下载并安装 sing-box 最新稳定版..."
  local arch latest version api url tmp
  arch="$(arch_name)"
  api="$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest)"
  latest="$(echo "$api" | jq -r '.tag_name')"
  if [ -z "$latest" ] || [ "$latest" = "null" ]; then
    err "无法获取 sing-box 最新版本。"
    exit 1
  fi
  version="${latest#v}"
  url="$(echo "$api" | jq -r --arg arch "$arch" '.assets[] | select(.name | test("^sing-box-.*-linux-" + $arch + "\\.tar\\.gz$")) | .browser_download_url' | head -n1)"
  if [ -z "$url" ] || [ "$url" = "null" ]; then
    err "未找到适合架构 linux-${arch} 的 sing-box 安装包。"
    exit 1
  fi

  tmp="$(mktemp -d)"
  curl -fL "$url" -o "$tmp/sing-box.tar.gz"
  tar -xzf "$tmp/sing-box.tar.gz" -C "$tmp"
  local found
  found="$(find "$tmp" -type f -name sing-box | head -n1)"
  if [ -z "$found" ]; then
    err "安装包中未找到 sing-box 二进制。"
    rm -rf "$tmp"
    exit 1
  fi
  install -m 0755 "$found" "$BIN"
  rm -rf "$tmp"
  say "sing-box 安装完成：$($BIN version | head -n1)"
}

setup_service() {
  if has_cmd systemctl && [ -d /run/systemd/system ]; then
    cat > /etc/systemd/system/${SERVICE_NAME}.service <<EOF_SERVICE
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN} run -c ${CONFIG_FILE} -D /var/lib/sing-box
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5s
LimitNOFILE=infinity

[Install]
WantedBy=multi-user.target
EOF_SERVICE
    systemctl daemon-reload
    systemctl enable ${SERVICE_NAME} >/dev/null 2>&1 || true
  elif has_cmd rc-service; then
    cat > /etc/init.d/${SERVICE_NAME} <<EOF_OPENRC
#!/sbin/openrc-run
name="sing-box"
description="sing-box service"
command="${BIN}"
command_args="run -c ${CONFIG_FILE} -D /var/lib/sing-box"
command_background="yes"
pidfile="/run/sing-box.pid"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.log"

depend() {
    need net
    after firewall
}
EOF_OPENRC
    chmod +x /etc/init.d/${SERVICE_NAME}
    rc-update add ${SERVICE_NAME} default >/dev/null 2>&1 || true
  else
    warn "未检测到 systemd/openrc，已生成配置，但不会自动创建系统服务。"
  fi
}

restart_service() {
  if has_cmd systemctl && [ -d /run/systemd/system ]; then
    systemctl restart ${SERVICE_NAME}
    systemctl --no-pager --full status ${SERVICE_NAME} || true
  elif has_cmd rc-service; then
    rc-service ${SERVICE_NAME} restart || rc-service ${SERVICE_NAME} start
    rc-service ${SERVICE_NAME} status || true
  else
    warn "请手动运行：${BIN} run -c ${CONFIG_FILE}"
  fi
}

stop_service() {
  if has_cmd systemctl && [ -d /run/systemd/system ]; then
    systemctl stop ${SERVICE_NAME} >/dev/null 2>&1 || true
  elif has_cmd rc-service; then
    rc-service ${SERVICE_NAME} stop >/dev/null 2>&1 || true
  fi
}

public_ip() {
  local ip=""
  ip="$(curl -4 -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  [ -n "$ip" ] || ip="$(curl -4 -fsS --max-time 5 https://ip.sb 2>/dev/null || true)"
  [ -n "$ip" ] || ip="$(curl -6 -fsS --max-time 5 https://api64.ipify.org 2>/dev/null || true)"
  echo "$ip"
}

read_default() {
  local prompt="$1" default="$2" var
  if [ -n "$default" ]; then
    read -r -p "$prompt [$default]: " var || true
    echo "${var:-$default}"
  else
    read -r -p "$prompt: " var || true
    echo "$var"
  fi
}

valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

random_port() {
  local p
  while true; do
    p="$(shuf -i 20000-65000 -n 1 2>/dev/null || awk 'BEGIN{srand();print int(20000+rand()*45000)}')"
    if ! ss -lntup 2>/dev/null | grep -qE ":${p}[[:space:]]"; then
      echo "$p"
      return
    fi
  done
}

rand_ss2022() { openssl rand -base64 16 | tr -d '\n'; }
rand_stls() { openssl rand -base64 24 | tr -d '\n'; }

safe_tag() {
  echo "$1" | tr '[:space:]' '-' | tr -cd 'A-Za-z0-9._-'
}

json_quote() { jq -Rn --arg v "$1" '$v'; }

listen_addr() {
  if [ -s /proc/net/if_inet6 ]; then
    echo "::"
  else
    echo "0.0.0.0"
  fi
}

ensure_data_header() {
  mkdir -p "$CONFIG_DIR"
  touch "$DATA_FILE"
  chmod 600 "$DATA_FILE"
}

add_node_interactive() {
  local server_default="$1" sni_default="$2" idx="$3"
  local name port sni server backend ss_pass st_pass method
  name="$(read_default "请输入第 ${idx} 个节点名称" "stss-${idx}")"
  while [ -z "$name" ]; do name="$(read_default "节点名称不能为空，请重新输入" "stss-${idx}")"; done
  local default_port=$((443 + idx - 1))
  port="$(read_default "请输入 ${name} 的外部监听端口" "$default_port")"
  while ! valid_port "$port"; do port="$(read_default "端口无效，请输入 1-65535" "$default_port")"; done
  sni="$(read_default "请输入 ${name} 的 ShadowTLS 伪装/握手域名 SNI" "$sni_default")"
  server="$(read_default "请输入客户端连接地址，域名或公网 IP" "$server_default")"
  backend="$(random_port)"
  ss_pass="$(rand_ss2022)"
  st_pass="$(rand_stls)"
  method="$DEFAULT_METHOD"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$server" "$port" "$sni" "$st_pass" "$ss_pass" "$backend" "$method" >> "$DATA_FILE"
}

generate_server_config() {
  ensure_data_header
  if [ ! -s "$DATA_FILE" ]; then
    err "没有节点数据，请先安装或新增节点。"
    return 1
  fi

  local inbounds='[]' la
  la="$(listen_addr)"
  while IFS=$'\t' read -r name server port sni st_pass ss_pass backend method; do
    [ -z "${name:-}" ] && continue
    local tag safe st_json ss_json
    safe="$(safe_tag "$name")"
    tag="${safe:-node}"
    st_json="$(jq -n \
      --arg tag "st-${tag}" \
      --arg listen "$la" \
      --argjson port "$port" \
      --arg detour "ss-${tag}" \
      --arg uname "$name" \
      --arg upass "$st_pass" \
      --arg hs "$sni" \
      '{type:"shadowtls",tag:$tag,listen:$listen,listen_port:$port,detour:$detour,version:3,users:[{name:$uname,password:$upass}],handshake:{server:$hs,server_port:443},strict_mode:true}')"
    ss_json="$(jq -n \
      --arg tag "ss-${tag}" \
      --argjson backend "$backend" \
      --arg method "$method" \
      --arg pass "$ss_pass" \
      '{type:"shadowsocks",tag:$tag,listen:"127.0.0.1",listen_port:$backend,method:$method,password:$pass,network:"tcp",multiplex:{enabled:true,padding:true}}')"
    inbounds="$(jq -n --argjson arr "$inbounds" --argjson st "$st_json" --argjson ss "$ss_json" '$arr + [$st,$ss]')"
  done < "$DATA_FILE"

  jq -n --argjson inbounds "$inbounds" '{
    log: {level: "info", timestamp: true},
    inbounds: $inbounds,
    outbounds: [{type: "direct", tag: "direct"}],
    route: {rules: [{protocol: "dns", action: "hijack-dns"}]}
  }' > "$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE"

  if ! "$BIN" check -c "$CONFIG_FILE" >/tmp/sing-box-check.log 2>&1; then
    err "sing-box 配置校验失败："
    cat /tmp/sing-box-check.log >&2
    return 1
  fi
  say "服务端配置已生成：${CONFIG_FILE}"
}

b64_urlsafe() {
  printf '%s' "$1" | base64 | tr -d '\n' | tr '+/' '-_' | tr -d '='
}

b64_std() {
  printf '%s' "$1" | base64 | tr -d '\n'
}

urlencode() {
  jq -nr --arg v "$1" '$v|@uri'
}

host_for_uri() {
  case "$1" in
    *:*) echo "[$1]" ;;
    *) echo "$1" ;;
  esac
}

make_client_json() {
  local name="$1" server="$2" port="$3" sni="$4" st_pass="$5" ss_pass="$6" method="$7" out="$8"
  jq -n \
    --arg method "$method" \
    --arg ss_pass "$ss_pass" \
    --arg server "$server" \
    --argjson port "$port" \
    --arg st_pass "$st_pass" \
    --arg sni "$sni" \
    '{
      log: {level: "info", timestamp: true},
      inbounds: [{type: "mixed", tag: "mixed-in", listen: "127.0.0.1", listen_port: 2080}],
      outbounds: [
        {type: "shadowsocks", tag: "proxy", detour: "st-out", method: $method, password: $ss_pass, multiplex: {enabled: true, protocol: "h2mux", max_connections: 1, min_streams: 4, padding: true}},
        {type: "shadowtls", tag: "st-out", server: $server, server_port: $port, version: 3, password: $st_pass, tls: {enabled: true, server_name: $sni, utls: {enabled: true, fingerprint: "chrome"}}},
        {type: "direct", tag: "direct"}
      ],
      route: {final: "proxy", auto_detect_interface: true}
    }' > "$out"
}

make_shadowrocket_uri() {
  local name="$1" server="$2" port="$3" sni="$4" st_pass="$5" ss_pass="$6" backend="$7" method="$8"
  local userinfo st_json st_b64 tag h
  userinfo="$(b64_urlsafe "${method}:${ss_pass}")"
  st_json="$(jq -nc --arg v "3" --arg p "$st_pass" --arg h "$sni" --argjson po "$port" --arg a "$server" '{version:$v,password:$p,host:$h,port:$po,address:$a}')"
  st_b64="$(b64_std "$st_json")"
  tag="$(urlencode "$name")"
  h="$(host_for_uri "$server")"
  # This format is commonly used by Shadowrocket-like clients; compatibility depends on client version.
  echo "ss://${userinfo}@${h}:${backend}?shadow-tls=$(urlencode "$st_b64")#${tag}"
}

generate_outputs() {
  ensure_data_header
  mkdir -p "$CLIENT_DIR"
  : > "$LINKS_FILE"
  info "生成客户端配置、分享链接和二维码..."

  while IFS=$'\t' read -r name server port sni st_pass ss_pass backend method; do
    [ -z "${name:-}" ] && continue
    local safe uri client_json mihomo_yaml png
    safe="$(safe_tag "$name")"; [ -n "$safe" ] || safe="node"
    uri="$(make_shadowrocket_uri "$name" "$server" "$port" "$sni" "$st_pass" "$ss_pass" "$backend" "$method")"
    client_json="${CLIENT_DIR}/${safe}-sing-box-client.json"
    mihomo_yaml="${CLIENT_DIR}/${safe}-mihomo.yaml"
    png="${CLIENT_DIR}/${safe}-shadowrocket.png"
    make_client_json "$name" "$server" "$port" "$sni" "$st_pass" "$ss_pass" "$method" "$client_json"
    cat > "$mihomo_yaml" <<EOF_YAML
proxies:
  - name: "${name}"
    type: ss
    server: ${server}
    port: ${port}
    cipher: ${method}
    password: "${ss_pass}"
    plugin: shadow-tls
    plugin-opts:
      host: "${sni}"
      password: "${st_pass}"
      version: 3
    udp: false
EOF_YAML

    {
      echo "================ ${name} ================"
      echo "连接地址: ${server}"
      echo "外部端口: ${port}"
      echo "SNI/握手域名: ${sni}"
      echo "Shadowsocks Method: ${method}"
      echo "Shadowsocks Password: ${ss_pass}"
      echo "ShadowTLS Password: ${st_pass}"
      echo "Sing-box 客户端配置: ${client_json}"
      echo "Mihomo YAML: ${mihomo_yaml}"
      echo "Surge 单行: ${name} = ss, ${server}, ${port}, encrypt-method=${method}, password=${ss_pass}, shadow-tls-password=${st_pass}, shadow-tls-sni=${sni}, shadow-tls-version=3, udp-relay=false"
      echo "Shadowrocket/兼容客户端实验链接: ${uri}"
      echo
    } >> "$LINKS_FILE"

    if has_cmd qrencode; then
      qrencode -o "$png" -s 6 "$uri" >/dev/null 2>&1 || true
    fi
  done < "$DATA_FILE"
  chmod -R go-rwx "$SHARE_DIR" >/dev/null 2>&1 || true
  say "节点信息已保存：${LINKS_FILE}"
}

show_nodes() {
  if [ ! -s "$DATA_FILE" ]; then
    warn "当前没有节点。"
    return 0
  fi
  generate_outputs >/dev/null 2>&1 || true
  cat "$LINKS_FILE"

  if has_cmd qrencode; then
    while IFS=$'\t' read -r name server port sni st_pass ss_pass backend method; do
      [ -z "${name:-}" ] && continue
      local uri
      uri="$(make_shadowrocket_uri "$name" "$server" "$port" "$sni" "$st_pass" "$ss_pass" "$backend" "$method")"
      echo
      info "${name} 二维码："
      qrencode -t ANSIUTF8 "$uri" || true
    done < "$DATA_FILE"
  else
    warn "未安装 qrencode，无法在终端显示二维码。可以复制上面的链接，或查看 ${CLIENT_DIR} 下的客户端配置。"
  fi
}

open_firewall_ports() {
  if [ ! -s "$DATA_FILE" ]; then return 0; fi
  while IFS=$'\t' read -r name server port sni st_pass ss_pass backend method; do
    [ -z "${port:-}" ] && continue
    if has_cmd ufw && ufw status 2>/dev/null | grep -qi active; then
      ufw allow "${port}/tcp" >/dev/null 2>&1 || true
    fi
    if has_cmd firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
      firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 || true
      firewall-cmd --reload >/dev/null 2>&1 || true
    fi
  done < "$DATA_FILE"
}

install_or_rebuild() {
  install_deps
  install_singbox
  setup_service

  local detected server sni count i
  detected="$(public_ip)"
  server="$(read_default "请输入客户端连接地址，域名或公网 IP" "$detected")"
  while [ -z "$server" ]; do server="$(read_default "连接地址不能为空，请重新输入" "$detected")"; done
  sni="$(read_default "请输入默认 ShadowTLS 伪装/握手域名 SNI" "gateway.icloud.com")"
  count="$(read_default "请输入要创建的节点数量" "1")"
  while ! [[ "$count" =~ ^[0-9]+$ ]] || [ "$count" -lt 1 ]; do
    count="$(read_default "数量无效，请输入大于 0 的整数" "1")"
  done

  if [ -s "$DATA_FILE" ]; then
    warn "检测到已有节点数据：${DATA_FILE}"
    local confirm
    confirm="$(read_default "是否覆盖重建？输入 yes 覆盖，其它则取消" "no")"
    [ "$confirm" = "yes" ] || { warn "已取消覆盖。"; return 0; }
  fi

  : > "$DATA_FILE"
  chmod 600 "$DATA_FILE"
  for i in $(seq 1 "$count"); do
    add_node_interactive "$server" "$sni" "$i"
  done

  generate_server_config
  generate_outputs
  open_firewall_ports
  restart_service
  show_nodes
}

append_node() {
  install_deps
  install_singbox
  setup_service
  ensure_data_header
  local detected server sni idx
  detected="$(public_ip)"
  if [ -s "$DATA_FILE" ]; then
    server="$(awk -F '\t' 'NF>=2{print $2; exit}' "$DATA_FILE")"
    sni="$(awk -F '\t' 'NF>=4{print $4; exit}' "$DATA_FILE")"
  else
    server="$detected"; sni="gateway.icloud.com"
  fi
  idx=$(( $(wc -l < "$DATA_FILE" 2>/dev/null || echo 0) + 1 ))
  add_node_interactive "$server" "$sni" "$idx"
  generate_server_config
  generate_outputs
  open_firewall_ports
  restart_service
  show_nodes
}

uninstall_all() {
  warn "这会停止 sing-box 并删除 ${CONFIG_DIR} 下由本脚本生成的配置。"
  local confirm
  confirm="$(read_default "确认卸载？输入 yes 继续" "no")"
  [ "$confirm" = "yes" ] || { warn "已取消。"; return 0; }
  stop_service
  if has_cmd systemctl && [ -d /run/systemd/system ]; then
    systemctl disable ${SERVICE_NAME} >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/${SERVICE_NAME}.service
    systemctl daemon-reload || true
  elif has_cmd rc-update; then
    rc-update del ${SERVICE_NAME} default >/dev/null 2>&1 || true
    rm -f /etc/init.d/${SERVICE_NAME}
  fi
  rm -rf "$CONFIG_DIR"
  say "已卸载配置和服务。sing-box 二进制保留在 ${BIN}，如需删除：rm -f ${BIN}"
}

status_info() {
  echo
  info "sing-box 版本："
  if [ -x "$BIN" ]; then "$BIN" version | head -n1; else echo "未安装"; fi
  echo
  info "服务状态："
  if has_cmd systemctl && [ -d /run/systemd/system ]; then
    systemctl --no-pager status ${SERVICE_NAME} || true
  elif has_cmd rc-service; then
    rc-service ${SERVICE_NAME} status || true
  else
    echo "未检测到 systemd/openrc"
  fi
}

menu() {
  while true; do
    echo
    echo -e "${BLUE}====== ShadowTLS v3 + Shadowsocks 2022 管理脚本 ======${NC}"
    echo "1) 安装/重建节点"
    echo "2) 新增一个节点"
    echo "3) 查看节点信息/二维码"
    echo "4) 重启服务"
    echo "5) 查看服务状态"
    echo "6) 卸载"
    echo "0) 退出"
    read -r -p "请选择 [0-6]: " choice || true
    case "${choice:-}" in
      1) install_or_rebuild ;;
      2) append_node ;;
      3) show_nodes ;;
      4) generate_server_config && restart_service ;;
      5) status_info ;;
      6) uninstall_all ;;
      0) exit 0 ;;
      *) warn "无效选择。" ;;
    esac
  done
}

need_root
menu
