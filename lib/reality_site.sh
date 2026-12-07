#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# The functions and settings that depend on the proxy core are kept apart, in
# a file each repository writes for itself.
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%.sh}_engine.sh"

SBM_REALITY_SITE_DIR="${SBM_REALITY_SITE_DIR:-$SBM_VAR/reality-site}"

reality_site_install_web() {
  local server=$1 distro backend unit="$1.service"
  distro=$(dependency_distro); backend=$(init_system)
  local -a packages=()
  case "$distro:$backend" in debian:systemd|alpine:openrc) ;; *) log_error '一键建站支持 Debian/Ubuntu systemd 与 Alpine OpenRC。'; return 1;; esac
  command_exists "$server" || packages+=("$server")
  if [[ "$backend" == openrc ]] && ! service_exists "$unit"; then packages+=("$server-openrc"); fi
  dependency_install_packages "${packages[@]}" || return 1
  if [[ "$server" == caddy && ! -e /etc/caddy/Caddyfile ]]; then
    mkdir -p /etc/caddy || return 1
    printf ':80 {\n  respond "No website configured." 200\n}\n' >/etc/caddy/Caddyfile || return 1
    chmod 0644 /etc/caddy/Caddyfile || return 1
  fi
  service_enable "$unit" && service_start "$unit" && service_wait_active "$unit" 20 2
}

reality_site_prepare_dns() {
  local domain=$1 zone
  cert_load_cloudflare_env || return 1
  zone=$(cloudflare_dns_zone "$domain") || return 1
  cloudflare_dns_prepare "$domain" "$zone"
}

reality_site_backend_port() {
  local port attempt
  for ((attempt=0; attempt<100; attempt++)); do
    port=$((20000 + RANDOM % 40000))
    host_port_in_use tcp "$port" && continue
    node_port_in_state tcp "$port" && continue
    mux_reserved_port "$SBM_STATE" "$port" && continue
    printf '%s\n' "$port"; return 0
  done
  log_error '没有可用的网站本机后端端口。'; return 1
}

reality_site_backend_ready() {
  local domain=$1 port=$2 response attempt
  for ((attempt=0; attempt<30; attempt++)); do
    response=$(curl --noproxy '*' --resolve "$domain:$port:127.0.0.1" --tlsv1.3 --tls-max 1.3 \
      -fsS --connect-timeout 1 --max-time 2 "https://$domain:$port/ping" 2>/dev/null || true)
    [[ "$response" == pong ]] && return 0
    sleep 1
  done
  log_error 'OpenList 本机 TLS 1.3 网站尚未就绪；请核对域名解析、证书和 HTTP80 可达性。'; return 1
}

reality_site_security() {
  local backup=$1 distro port_list unit
  local -a packages=()
  distro=$(dependency_distro)
  port_list=$(vps_ssh_ports) || return 1
  vps_service_snapshot "$backup" || return 1
  if command_exists fail2ban-client && fail2ban-client status sshd >/dev/null 2>&1; then
    touch "$backup/fail2ban-sshd-was-active" || return 1
  fi
  touch "$backup/fail2ban-service-touched" || return 1
  command_exists ufw || packages+=(ufw)
  command_exists fail2ban-client || packages+=(fail2ban)
  if [[ "$distro" == alpine ]]; then
    for unit in ufw fail2ban; do service_exists "$unit.service" || packages+=("$unit-openrc"); done
  elif [[ "$distro" == debian ]]; then packages+=(python3-systemd); fi
  dependency_install_packages "${packages[@]}" || return 1
  vps_init_ufw "$backup" "$port_list" && vps_init_fail2ban "$backup" "$port_list"
}

reality_site_setup() {
  require_root
  local domain=${1:?缺少域名} server=${2:-nginx} id=${3:-} security=${4:-false}
  domain=${domain,,}; domain=${domain%.}
  validate_domain "$domain" || usage_die '无效的网站域名。'
  case "$server" in nginx|caddy) ;; *) usage_die '网站程序只能是 nginx 或 caddy。';; esac
  with_lock _reality_site_setup "$domain" "$server" "$id" "$security"
}

reality_site_detach() {
  require_root
  [[ ${SBM_DRY_RUN:-0} != 1 ]] || usage_die 'Reality 移除不接受 --dry-run。'
  with_lock _reality_site_detach
}

# For the panel: which Reality-with-website shape is in use, and which web
# server (Caddy/Nginx) holds TCP/443; the one-click site is offered only when
# neither is in use. Reads `ss` and the state only, so it stays fast.
reality_site_status_json() {
  local web
  web=$(reality_origin_web_server 2>/dev/null) || web=''
  jq -c --arg web "$web" '
    (if .reality_origin.mode=="attach" then "attach" elif .reality_origin!=null then "legacy"
     elif .reality_site.enabled==true then "site" else "none" end) as $mode |
    {mode:$mode, in_use:($mode!="none"), web_server:(if $web=="" then null else $web end),
     offer_setup:($mode=="none" and $web==""),
     domain:(.reality_origin.domain // .reality_site.domain // null),
     node_id:(.reality_origin.node_id // .reality_site.node_id // null),
     server:(.reality_origin.server // .reality_site.server // null)}' "$SBM_STATE"
}
