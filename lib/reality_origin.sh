#!/usr/bin/env bash
# shellcheck shell=bash

# REALITY next to websites that sit behind Cloudflare ("--cloudflare-origin").
# The websites keep TCP/443. TCP/443 from addresses outside Cloudflare is
# redirected by nftables to the REALITY node's own port; authenticated clients
# are proxied and everything else (probes, ACME) reaches a separate loopback
# Caddy that only holds the REALITY domain, so no website certificate is ever
# shown to a direct visitor. Direct connections to the node port are dropped.

SBM_REALITY_ORIGIN_DIR="${SBM_REALITY_ORIGIN_DIR:-$SBM_VAR/reality-origin}"
SBM_REALITY_ORIGIN_ETC="${SBM_REALITY_ORIGIN_ETC:-$SBM_ETC/reality-origin}"
SBM_REALITY_ORIGIN_TOOL="${SBM_REALITY_ORIGIN_TOOL:-sb}"
SBM_REALITY_ORIGIN_TABLE="${SBM_REALITY_ORIGIN_TABLE:-${SBM_REALITY_ORIGIN_TOOL}_reality_origin}"
SBM_REALITY_ORIGIN_CADDY_SERVICE="${SBM_REALITY_ORIGIN_CADDY_SERVICE:-${SBM_REALITY_ORIGIN_TOOL}-reality-caddy.service}"
SBM_REALITY_ORIGIN_REDIRECT_SERVICE="${SBM_REALITY_ORIGIN_REDIRECT_SERVICE:-${SBM_REALITY_ORIGIN_TOOL}-reality-redirect.service}"
SBM_REALITY_ORIGIN_DNS_MARK="${SBM_REALITY_ORIGIN_DNS_MARK:-sb-manager:}"
SBM_REALITY_ORIGIN_RANGES_URL="${SBM_REALITY_ORIGIN_RANGES_URL:-https://www.cloudflare.com}"

reality_origin_enabled() { jq -e '.reality_origin.enabled==true' "${1:-$SBM_STATE}" >/dev/null 2>&1; }

reality_origin_validate_state() {
  local state=$1
  jq -e '
    if .reality_origin==null then true else
      .reality_origin as $r |
      ($r.enabled==true and ($r.domain|type=="string" and length>0) and ($r.node_id|type=="string" and length>0) and
       ($r.handshake_port|type=="number" and floor==. and .>=1024 and .<=65535) and
       ($r.http_port|type=="number" and floor==. and .>=1024 and .<=65535) and
       ($r.interfaces|type=="array" and length>0 and all(.[]; type=="string" and test("^[A-Za-z0-9_.@:-]{1,15}$"))) and
       (($r.redirect // "")|type=="string") and (($r.ufw // false)|type=="boolean") and
       .reality_site==null and (.nginx_stream.enabled!=true) and
       ([.nodes[] | select(.id==$r.node_id and .enabled==true and .protocol=="vless" and
         .security=="reality" and .flow=="xtls-rprx-vision" and .port!=443 and .port>=1024 and .public_port==443 and
         .domain==$r.domain and .handshake_server=="127.0.0.1" and .handshake_port==$r.handshake_port and
         ((.xray.inbound // {})|length)==0 and ((.xray.outbound // {})|length)==0 and
         ((.singbox.inbound // {})|length)==0 and ((.singbox.outbound // {})|length)==0)]|length)==1 and
       all(.nodes[]; .port!=$r.handshake_port and .port!=$r.http_port)) end
  ' "$state" >/dev/null || {
    log_error "Reality（网站在 Cloudflare 后）入口必须由启用的 VLESS Vision Reality 节点维持；请先 $SBM_REALITY_ORIGIN_TOOL reality detach 再停用、删除或修改该节点。"; return 1;
  }
}

reality_origin_node_port() { jq -r '.reality_origin.node_id as $id | .nodes[]|select(.id==$id)|.port' "${1:-$SBM_STATE}"; }

reality_origin_nft() { command -v nft 2>/dev/null || { [[ -x /usr/sbin/nft ]] && echo /usr/sbin/nft; }; }

# Interfaces carrying a default route: only traffic arriving there is redirected,
# so containers and local clients reaching 443 keep talking to the websites.
reality_origin_default_interfaces() {
  { ip route show default 2>/dev/null; ip -6 route show default 2>/dev/null; } |
    awk '{for (i=1; i<NF; i++) if ($i=="dev") print $(i+1)}' | sort -u | jq -R . | jq -sc 'map(select(length>0))'
}

reality_origin_free_port() {
  local port attempt avoid=${1:-0}
  for ((attempt=0; attempt<200; attempt++)); do
    port=$((20000 + RANDOM % 40000))
    [[ "$port" != "$avoid" ]] || continue
    host_port_in_use tcp "$port" && continue
    host_port_in_use udp "$port" && continue
    node_port_in_state tcp "$port" && continue
    jq -e --argjson p "$port" 'any(.nodes[]?; .port==$p)' "$SBM_STATE" >/dev/null && continue
    mux_reserved_port "$SBM_STATE" "$port" && continue
    printf '%s\n' "$port"; return 0
  done
  log_error '没有可用的本机端口。'; return 1
}

# Download Cloudflare's published ranges into DIR (ipv4.txt, ipv6.txt).
reality_origin_fetch_ranges() {
  local dir=$1 family body count tmp
  mkdir -p "$dir" || return 1
  for family in 4 6; do
    body=$(curl --disable --noproxy '*' -fsS --proto '=https' --connect-timeout 10 --max-time 30 \
      "$SBM_REALITY_ORIGIN_RANGES_URL/ips-v$family" 2>/dev/null | tr -d '\r') || {
      log_error "无法下载 Cloudflare IPv$family 地址段。"; return 1;
    }
    if [[ "$family" == 4 ]]; then
      body=$(grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$' <<<"$body" || true); count=5
    else
      body=$(grep -E '^[0-9a-fA-F:]+::?[0-9a-fA-F:]*/[0-9]{1,3}$' <<<"$body" || true); count=3
    fi
    (( $(grep -c . <<<"$body") >= count )) || { log_error "Cloudflare IPv$family 地址段内容异常，未使用。"; return 1; }
    tmp=$(mktemp "$dir/.ipv$family.XXXXXX") || return 1
    printf '%s\n' "$body" >"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$dir/ipv$family.txt" || { rm -f "$tmp"; return 1; }
  done
}

reality_origin_render_nft() {
  local port=$1 interfaces=$2 dir=$3 table=$SBM_REALITY_ORIGIN_TABLE v4 v6 ifset
  v4=$(paste -sd, "$dir/ipv4.txt") && v6=$(paste -sd, "$dir/ipv6.txt") || return 1
  [[ -n "$v4" && -n "$v6" ]] || { log_error 'Cloudflare 地址段缓存缺失。'; return 1; }
  ifset=$(jq -r 'map("\"" + . + "\"") | join(", ")' <<<"$interfaces") || return 1
  cat <<EOF_NFT
table inet $table
delete table inet $table
table inet $table {
	set cloudflare_v4 { type ipv4_addr; flags interval; elements = { $v4 } }
	set cloudflare_v6 { type ipv6_addr; flags interval; elements = { $v6 } }
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		iifname { $ifset } tcp dport 443 ip saddr != @cloudflare_v4 counter redirect to :$port
		iifname { $ifset } tcp dport 443 ip6 saddr != @cloudflare_v6 counter redirect to :$port
	}
	chain input {
		type filter hook input priority filter - 20; policy accept;
		tcp dport $port ct status dnat accept
		tcp dport $port iifname != "lo" counter drop
	}
}
EOF_NFT
}

# The boot unit loads this file with nft directly (no manager lock needed).
reality_origin_rules_file() { printf '%s/redirect.nft\n' "$SBM_REALITY_ORIGIN_ETC"; }

# Render the redirect from state and the cached ranges, then load it.
reality_origin_apply_from() {
  local state=$1 nft port interfaces rules file
  reality_origin_enabled "$state" || return 0
  nft=$(reality_origin_nft) || { log_error '缺少 nft。'; return 1; }
  port=$(reality_origin_node_port "$state") || return 1
  interfaces=$(jq -c '.reality_origin.interfaces' "$state") || return 1
  file=$(reality_origin_rules_file)
  mkdir -p "$SBM_REALITY_ORIGIN_ETC" && chmod 0755 "$SBM_REALITY_ORIGIN_ETC" || return 1
  rules=$(mktemp "$file.XXXXXX") || return 1
  if ! reality_origin_render_nft "$port" "$interfaces" "$SBM_REALITY_ORIGIN_DIR/ranges" >"$rules" \
    || ! "$nft" -c -f "$rules" || ! chmod 0644 "$rules" || ! mv -f "$rules" "$file" || ! "$nft" -f "$file"; then
    rm -f "$rules"; log_error '无法加载 443 重定向规则。'; return 1
  fi
}

reality_origin_remove_table() {
  local nft
  nft=$(reality_origin_nft) || return 0
  "$nft" list table inet "$SBM_REALITY_ORIGIN_TABLE" >/dev/null 2>&1 || return 0
  "$nft" delete table inet "$SBM_REALITY_ORIGIN_TABLE"
}

reality_origin_table_loaded() {
  local nft
  nft=$(reality_origin_nft) || return 1
  "$nft" list table inet "$SBM_REALITY_ORIGIN_TABLE" >/dev/null 2>&1
}

# Another tool redirecting 443 (for example a hand-made setup) would compete.
reality_origin_foreign_redirect() {
  local nft
  nft=$(reality_origin_nft) || return 1
  "$nft" -a list ruleset 2>/dev/null | awk -v own="$SBM_REALITY_ORIGIN_TABLE" '
    /^table / {table=$3} /dport 443/ && /(redirect|dnat)/ && table!=own {print table; found=1} END {exit !found}' | sort -u
}

reality_origin_ufw_active() { command_exists ufw && ufw status 2>/dev/null | grep -qi '^status: active'; }

reality_origin_ufw_has() {
  ufw status 2>/dev/null | grep -Eq "^$1/tcp[[:space:]]+ALLOW[[:space:]]+Anywhere"
}

# The manager's service user (same as sing-box) can reach its own directories.
reality_origin_caddy_user() {
  if id "$SBM_SERVICE_USER" >/dev/null 2>&1; then echo "$SBM_SERVICE_USER"; else echo root; fi
}

reality_origin_write_caddyfile() {
  local domain=$1 https_port=$2 http_port=$3 redirect=$4 path tmp body
  path="$SBM_REALITY_ORIGIN_ETC/Caddyfile"
  mkdir -p "$SBM_REALITY_ORIGIN_ETC" && chmod 0755 "$SBM_REALITY_ORIGIN_ETC" || return 1
  if [[ -n "$redirect" ]]; then body="	redir $redirect{uri} 308"
  else body='	respond "Not Found" 404'; fi
  tmp=$(mktemp "$path.XXXXXX") || return 1
  cat >"$tmp" <<EOF_CADDY
# Managed by $SBM_REALITY_ORIGIN_TOOL (reality --cloudflare-origin). Loopback only; reached
# through the REALITY node. It knows only $domain, so probes never see the
# certificates of the websites on this server.
{
	admin off
	default_bind 127.0.0.1
	http_port $http_port
	https_port $https_port
	auto_https disable_redirects
	default_sni $domain
	storage file_system $SBM_REALITY_ORIGIN_DIR/caddy
	servers {
		protocols h1 h2
	}
}

$domain {
	tls {
		issuer acme {
			disable_http_challenge
		}
	}
$body
}
EOF_CADDY
  chmod 0644 "$tmp" && mv -f "$tmp" "$path" || { rm -f "$tmp"; return 1; }
}

reality_origin_write_services() {
  local caddy=$1 user backend nft
  user=$(reality_origin_caddy_user); backend=$(init_system) || return 1
  nft=$(reality_origin_nft) || return 1
  mkdir -p "$SBM_REALITY_ORIGIN_DIR/caddy" || return 1
  chown -R "$user:" "$SBM_REALITY_ORIGIN_DIR/caddy" 2>/dev/null || chown -R "$user" "$SBM_REALITY_ORIGIN_DIR/caddy" || return 1
  chmod 0750 "$SBM_REALITY_ORIGIN_DIR/caddy" || return 1
  case "$backend" in
    systemd)
      cat >"$SBM_SYSTEMD_DIR/$SBM_REALITY_ORIGIN_CADDY_SERVICE" <<EOF_UNIT || return 1
[Unit]
Description=Caddy for the REALITY target ($SBM_REALITY_ORIGIN_TOOL reality, websites behind Cloudflare)
After=network-online.target
Wants=network-online.target

[Service]
User=$user
Environment=XDG_DATA_HOME=$SBM_REALITY_ORIGIN_DIR/caddy XDG_CONFIG_HOME=$SBM_REALITY_ORIGIN_DIR/caddy HOME=$SBM_REALITY_ORIGIN_DIR/caddy
ExecStart=$caddy run --config $SBM_REALITY_ORIGIN_ETC/Caddyfile --adapter caddyfile
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=$SBM_REALITY_ORIGIN_DIR/caddy

[Install]
WantedBy=multi-user.target
EOF_UNIT
      cat >"$SBM_SYSTEMD_DIR/$SBM_REALITY_ORIGIN_REDIRECT_SERVICE" <<EOF_UNIT || return 1
[Unit]
Description=Redirect non-Cloudflare TCP/443 to the REALITY node ($SBM_REALITY_ORIGIN_TOOL reality)
After=network-online.target ufw.service nftables.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$nft -f $(reality_origin_rules_file)
ExecStop=-$nft delete table inet $SBM_REALITY_ORIGIN_TABLE

[Install]
WantedBy=multi-user.target
EOF_UNIT
      chmod 0644 "$SBM_SYSTEMD_DIR/$SBM_REALITY_ORIGIN_CADDY_SERVICE" "$SBM_SYSTEMD_DIR/$SBM_REALITY_ORIGIN_REDIRECT_SERVICE" || return 1
      service_reload_manager || return 1;;
    openrc)
      write_openrc_supervised_service "$SBM_OPENRC_DIR/${SBM_REALITY_ORIGIN_CADDY_SERVICE%.service}" \
        "${SBM_REALITY_ORIGIN_CADDY_SERVICE%.service}" 'Caddy for the REALITY target' "$caddy" \
        "run --config $SBM_REALITY_ORIGIN_ETC/Caddyfile --adapter caddyfile" "$user" \
        "$SBM_LOG_DIR/reality-caddy.log" "$SBM_LOG_DIR/reality-caddy.err.log" '' '' "$SBM_REALITY_ORIGIN_DIR/caddy" \
        "export XDG_DATA_HOME=$SBM_REALITY_ORIGIN_DIR/caddy XDG_CONFIG_HOME=$SBM_REALITY_ORIGIN_DIR/caddy" || return 1
      cat >"$SBM_OPENRC_DIR/${SBM_REALITY_ORIGIN_REDIRECT_SERVICE%.service}" <<EOF_OPENRC || return 1
#!/sbin/openrc-run
description="Redirect non-Cloudflare TCP/443 to the REALITY node"
depend() {
  need net
  after firewall ufw nftables
}
start() {
  ebegin "Loading REALITY 443 redirect"
  $nft -f $(reality_origin_rules_file)
  eend \$?
}
stop() {
  ebegin "Removing REALITY 443 redirect"
  $nft delete table inet $SBM_REALITY_ORIGIN_TABLE 2>/dev/null
  eend 0
}
EOF_OPENRC
      chmod 0755 "$SBM_OPENRC_DIR/${SBM_REALITY_ORIGIN_REDIRECT_SERVICE%.service}" || return 1;;
    *) log_error '需要 systemd 或 OpenRC。'; return 1;;
  esac
}

reality_origin_remove_services() {
  local unit
  for unit in "$SBM_REALITY_ORIGIN_CADDY_SERVICE" "$SBM_REALITY_ORIGIN_REDIRECT_SERVICE"; do
    if service_exists "$unit"; then
      service_disable "$unit" >/dev/null 2>&1 || true
      service_stop "$unit" >/dev/null 2>&1 || true
    fi
    rm -f "$SBM_SYSTEMD_DIR/$unit" "$SBM_OPENRC_DIR/${unit%.service}"
  done
  [[ "$(init_system 2>/dev/null)" != systemd ]] || service_reload_manager || true
}

reality_origin_cert_file() {
  local domain=$1
  find "$SBM_REALITY_ORIGIN_DIR/caddy" -type f -name "$domain.crt" 2>/dev/null | head -n 1
}

# A valid certificate for DOMAIN answered on 127.0.0.1:PORT.
reality_origin_tls_ready() {
  local domain=$1 port=$2 tries=${3:-90} attempt code
  for ((attempt=0; attempt<tries; attempt++)); do
    code=$(curl --disable --noproxy '*' --resolve "$domain:$port:127.0.0.1" --tlsv1.3 \
      -sS -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 4 "https://$domain:$port/" 2>/dev/null || true)
    [[ "$code" =~ ^[1-5][0-9][0-9]$ ]] && return 0
    sleep 2
  done
  return 1
}

# Whether the websites already on 443 resolve to Cloudflare. Prints
# "cloudflare", "direct" or "unknown".
reality_origin_sites_behind_cloudflare() {
  local server domains ips
  declare -F reality_site_local_domains >/dev/null 2>&1 || { echo unknown; return 0; }
  domains=$(for server in nginx caddy; do reality_site_local_domains "$server"; done | jq -sc 'add // [] | unique') || domains='[]'
  [[ "$domains" != '[]' ]] && command_exists python3 || { echo unknown; return 0; }
  ips=$(jq -r '.[]' <<<"$domains" | while IFS= read -r server; do getent ahostsv4 "$server" 2>/dev/null | awk '{print $1}' | sort -u | head -n 2; done)
  [[ -n "$ips" ]] || { echo unknown; return 0; }
  # shellcheck disable=SC2086
  python3 -c '
import ipaddress, sys
nets = [ipaddress.ip_network(l.strip()) for l in open(sys.argv[1]) if l.strip()]
ips = [ipaddress.ip_address(a) for a in sys.argv[2:]]
print("cloudflare" if any(any(ip in n for n in nets) for ip in ips) else "direct")
' "$SBM_REALITY_ORIGIN_DIR/ranges.new/ipv4.txt" $ips
}

reality_origin_choose_node() {
  local requested=$1 domain=$2 node
  if [[ -n "$requested" ]]; then
    validate_node_id "$requested" || return 1
    node=$(state_get_node "$requested") || return 1
    [[ -n "$node" && $(jq -r '.protocol' <<<"$node") == vless ]] || { log_error '--node 必须指定已有 VLESS 节点。'; return 1; }
    printf '%s\n' "$requested"; return 0
  fi
  node=$(jq -r --arg d "$domain" 'first(.nodes[]|select(.protocol=="vless" and .security=="reality" and .domain==$d and (.public_port // 0)==443)|.id) // empty' "$SBM_STATE") || return 1
  if [[ -n "$node" ]]; then printf '%s\n' "$node"; else state_unique_id vless-reality; fi
}

reality_origin_candidate() {
  local id=$1 domain=$2 port=$3 hs_port=$4 http_port=$5 interfaces=$6 redirect=$7 ufw=$8 candidate=$9 node secret existing
  existing=$(state_get_node "$id") || return 1
  if [[ -n "$existing" ]]; then
    if ! jq -e 'all([.xray.inbound,.xray.outbound,.singbox.inbound,.singbox.outbound][]; (. // {}|length)==0)' <<<"$existing" >/dev/null; then
      log_error '所选节点含自定义入站或出站参数，请使用普通 VLESS 节点或新建入口。'; return 1
    fi
    node=$existing
  else
    node=$(jq -n --arg id "$id" --arg name "$domain" --arg at "$(now_iso)" '
      {id:$id,name:$name,protocol:"vless",created_at:$at,users:[{id:"default",name:$name,enabled:true,created_at:$at}],
       singbox:{inbound:{},outbound:{}}}') || return 1
    secret=$(jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}') || return 1
    state_write_user_secret "$id" default "$secret" || return 1
  fi
  if [[ ! -s "$(state_secret_path "$id")" ]] || ! jq -e '.reality_private_key and .reality_public_key and .reality_short_id' "$(state_secret_path "$id")" >/dev/null; then
    secret=$(protocol_vless_generate_reality_secret) || return 1
    state_write_secret "$id" "$secret" || return 1
  fi
  node=$(jq --arg domain "$domain" --argjson port "$port" --argjson hs "$hs_port" '
    .enabled=true | .listen="::" | .port=$port | .public_port=443 | .security="reality" | .flow="xtls-rprx-vision"
    | .domain=$domain | .server_address=(if (.server_address // "")=="" then $domain else .server_address end)
    | .handshake_server="127.0.0.1" | .handshake_port=$hs | del(.reality_server_names)
  ' <<<"$node") || return 1
  jq --argjson node "$node" --arg domain "$domain" --argjson hs "$hs_port" --argjson http "$http_port" \
    --argjson interfaces "$interfaces" --arg redirect "$redirect" --argjson ufw "$ufw" '
    .nodes=(.nodes|map(select(.id!=$node.id)))+[$node]
    | .reality_origin={enabled:true,node_id:$node.id,domain:$domain,handshake_port:$hs,http_port:$http,
        interfaces:$interfaces,redirect:$redirect,ufw:$ufw}
  ' "$SBM_STATE" >"$candidate" || return 1
  state_normalize_v2_file "$candidate"
}

_reality_origin_setup() (
  set -Eeuo pipefail
  local domain=$1 requested=$2 redirect=$3 id port hs_port http_port interfaces caddy candidate snapshot work foreign sites
  local complete=false redirect_loaded=false ufw_added=false services_written=false caddy_installed=false recovered=true
  local node existing_port ufw=false nft
  require_init_system
  [[ ${SBM_DRY_RUN:-0} != 1 ]] || { log_error '不接受 --dry-run。'; return 1; }
  reality_origin_enabled && { log_error "已启用 Reality（网站在 Cloudflare 后）；先查看 $SBM_REALITY_ORIGIN_TOOL reality status 或 $SBM_REALITY_ORIGIN_TOOL reality detach。"; return 1; }
  jq -e '.reality_site.enabled==true' "$SBM_STATE" >/dev/null && { log_error '已有普通 Reality 网站入口，两种方式不能同时使用。'; return 1; }
  nginx_stream_state_enabled "$SBM_STATE" && { log_error '请先解除已有 TCP/SNI 分流。'; return 1; }
  ss -H -ltn 'sport = :443' 2>/dev/null | grep -q . || {
    log_error "TCP/443 上没有网站在运行。网站没有套 Cloudflare 时请用普通方式：$SBM_REALITY_ORIGIN_TOOL reality setup 域名"; return 1;
  }
  if ! nft=$(reality_origin_nft); then
    dependency_install_packages nftables || return 1
    nft=$(reality_origin_nft) || { log_error '安装 nftables 后仍找不到 nft。'; return 1; }
  fi
  if foreign=$(reality_origin_foreign_redirect); then
    log_error "nftables 表 $(paste -sd, <<<"$foreign") 已在重定向 443；请先移除它（例如手工搭的偷自己规则）再继续。"; return 1
  fi
  interfaces=$(reality_origin_default_interfaces) || return 1
  [[ "$interfaces" != '[]' ]] || { log_error '找不到带默认路由的网卡。'; return 1; }

  work=$(mktemp -d "$SBM_RUN/reality-origin.XXXXXX") || return 1
  chmod 0700 "$work" || return 1
  reality_origin_fetch_ranges "$SBM_REALITY_ORIGIN_DIR/ranges.new" || return 1
  sites=$(reality_origin_sites_behind_cloudflare)
  case "$sites" in
    direct) log_error "本机 443 上的网站没有解析到 Cloudflare；这种情况请用普通方式：$SBM_REALITY_ORIGIN_TOOL reality setup 域名"; rm -rf "$work"; return 1;;
    unknown) log_warn '无法确认本机网站是否都经 Cloudflare 访问；直接访问本机 443 的访客会看到 Reality 伪装站。';;
  esac

  id=$(reality_origin_choose_node "$requested" "$domain") || return 1
  node=$(state_get_node "$id") || return 1
  existing_port=0
  [[ -z "$node" ]] || existing_port=$(jq -r '.port // 0' <<<"$node")
  if (( existing_port >= 1024 && existing_port != 443 )); then port=$existing_port
  else port=$(reality_origin_free_port) || return 1; fi
  hs_port=$(reality_origin_free_port "$port") || return 1
  http_port=$(reality_origin_free_port "$hs_port") || return 1
  [[ "$http_port" != "$port" ]] || http_port=$(reality_origin_free_port "$hs_port") || return 1

  snapshot=$(snapshot_create reality-origin-setup) || return 1
  printf '%s\n' "$$" >"$work/.operation-pid" || return 1
  export SBM_OPERATION_SNAPSHOT="$snapshot"
  trap 'rc=$?; trap - EXIT; if [[ "$complete" != true ]]; then
    if [[ "$services_written" == true ]]; then reality_origin_remove_services; fi
    if [[ "$redirect_loaded" == true ]]; then reality_origin_remove_table || recovered=false; fi
    if [[ "$ufw_added" == true ]]; then ufw delete allow "$port/tcp" >/dev/null 2>&1 || recovered=false; fi
    snapshot_restore "$snapshot" || recovered=false
    if [[ -s "$snapshot/cloudflare-dns.json" ]]; then cloudflare_dns_rollback "$snapshot" || recovered=false; fi
    rm -rf -- "$SBM_REALITY_ORIGIN_ETC" "$SBM_REALITY_ORIGIN_DIR"
    if [[ "$recovered" != true ]]; then touch "$snapshot/.recovery-pending"; log_error "自动恢复未完成，快照保留：$snapshot"; fi
  fi
  if [[ "$complete" == true || "$recovered" == true ]]; then rm -rf -- "$work" "$snapshot"; fi
  exit "$rc"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP

  # The REALITY domain must point straight at this server (grey cloud).
  if [[ -s "$SBM_CF_DNS_ENV" ]]; then
    reality_site_prepare_dns "$domain" || return 1
  else
    local public4 resolved
    public4=$(detect_public_ipv4 || true)
    resolved=$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd, -)
    if [[ -z "$resolved" || ( -n "$public4" && ",$resolved," != *",$public4,"* ) ]]; then
      log_error "$domain 没有解析到本机${public4:+（$public4）}。请在 Cloudflare 添加灰云（仅 DNS）A 记录，或先配置 $SBM_REALITY_ORIGIN_TOOL cert setup-cloudflare 让脚本自动添加。"; return 1
    fi
  fi

  if ! command_exists caddy; then
    dependency_install_packages caddy || return 1
    caddy_installed=true
  fi
  caddy=$(command -v caddy) || return 1
  # A freshly installed distribution Caddy must not take over port 80/443.
  if [[ "$caddy_installed" == true ]] && ! ss -H -ltnp 'sport = :443' | grep -q '"caddy"'; then
    service_disable caddy.service >/dev/null 2>&1 || true
    service_stop caddy.service >/dev/null 2>&1 || true
  fi

  mkdir -p "$SBM_REALITY_ORIGIN_DIR" || return 1
  chmod 0755 "$SBM_REALITY_ORIGIN_DIR" || return 1
  rm -rf "$SBM_REALITY_ORIGIN_DIR/ranges"
  mv "$SBM_REALITY_ORIGIN_DIR/ranges.new" "$SBM_REALITY_ORIGIN_DIR/ranges" || return 1
  reality_origin_write_caddyfile "$domain" "$hs_port" "$http_port" "$redirect" || return 1
  "$caddy" validate --config "$SBM_REALITY_ORIGIN_ETC/Caddyfile" --adapter caddyfile >"$work/caddy-validate.log" 2>&1 || {
    log_error "Caddy 配置检查失败：$(tail -n 3 "$work/caddy-validate.log")"; return 1;
  }
  if reality_origin_ufw_active; then ufw=true; fi

  candidate="$work/state.json"
  reality_origin_candidate "$id" "$domain" "$port" "$hs_port" "$http_port" "$interfaces" "$redirect" "$ufw" "$candidate" || return 1
  apply_candidate_state "$candidate" reality-origin || return 1

  services_written=true
  reality_origin_write_services "$caddy" || return 1
  redirect_loaded=true
  reality_origin_apply_from "$SBM_STATE" || return 1
  if [[ "$ufw" == true ]] && ! reality_origin_ufw_has "$port"; then
    ufw_added=true
    ufw allow "$port/tcp" comment "$SBM_REALITY_ORIGIN_TOOL reality: 443 redirect" >/dev/null || return 1
  fi
  service_enable "$SBM_REALITY_ORIGIN_REDIRECT_SERVICE" && service_start "$SBM_REALITY_ORIGIN_REDIRECT_SERVICE" || return 1
  service_enable "$SBM_REALITY_ORIGIN_CADDY_SERVICE" && service_start "$SBM_REALITY_ORIGIN_CADDY_SERVICE" || return 1
  service_wait_active "$SBM_REALITY_ORIGIN_CADDY_SERVICE" 20 2 || {
    log_error "伪装站 Caddy 没有启动：$(service_logs "$SBM_REALITY_ORIGIN_CADDY_SERVICE" 50 2>/dev/null | grep -iE 'error|fail' | grep -v 'systemd\[' | tail -n 1)"; return 1;
  }
  log_info "等待 $domain 的证书（Let's Encrypt TLS-ALPN，经 443 → Reality 节点 → 本机伪装站）…"
  reality_origin_tls_ready "$domain" "$hs_port" 90 || {
    log_error "伪装站证书没有签下来。检查：$domain 是否为灰云并解析到本机、云厂商安全组是否放行 443。"; return 1;
  }
  # Unauthenticated TLS through the node must reach the same site.
  reality_origin_tls_ready "$domain" "$port" 10 || { log_error 'Reality 节点没有把未认证连接交给伪装站。'; return 1; }
  subscription_refresh_live || return 1
  complete=true
  log_ok "Reality 已与 Cloudflare 后的网站共用 443：节点 $id（本机端口 $port，对外 443），伪装域名 $domain"
  log_info "Cloudflare 来源的 443 照常进网站；其他来源进 Reality。节点分享：$SBM_REALITY_ORIGIN_TOOL share $id"
  [[ "$ufw" != true ]] || log_info "UFW 已放行 $port/tcp（只接受 443 重定向过来的连接，直连仍被丢弃）；以后整理防火墙时请保留。"
)

reality_origin_setup() {
  require_root
  local domain=${1:?缺少域名} id=${2:-} redirect=${3:-}
  domain=${domain,,}; domain=${domain%.}
  validate_domain "$domain" || usage_die '无效的域名。'
  if [[ -n "$redirect" ]]; then
    redirect=${redirect%/}
    [[ "$redirect" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]] || usage_die '--redirect 需要形如 https://www.example.com 的网址。'
  fi
  with_lock _reality_origin_setup "$domain" "$id" "$redirect"
}

_reality_origin_detach() (
  set -Eeuo pipefail
  local info candidate port ufw snapshot complete=false
  info=$(jq -c '.reality_origin // empty' "$SBM_STATE") || return 1
  [[ -n "$info" ]] || { log_info '未启用 Reality（网站在 Cloudflare 后）。'; return 0; }
  port=$(reality_origin_node_port) || return 1
  ufw=$(jq -r '.ufw // false' <<<"$info")
  snapshot=$(snapshot_create reality-origin-detach) || return 1
  export SBM_OPERATION_SNAPSHOT="$snapshot"
  trap 'rc=$?; trap - EXIT; if [[ "$complete" != true ]]; then snapshot_restore "$snapshot" || log_error "恢复未完成，快照保留：$snapshot"; else rm -rf -- "$snapshot"; fi; exit "$rc"' EXIT
  candidate=$(mktemp "$SBM_RUN/reality-origin-detach.XXXXXX") || return 1
  jq '.reality_origin.node_id as $id | (.nodes[]|select(.id==$id)).enabled=false | del(.reality_origin)' "$SBM_STATE" >"$candidate" || return 1
  apply_candidate_state "$candidate" reality-origin-detach || { rm -f "$candidate"; return 1; }
  rm -f "$candidate"
  complete=true
  reality_origin_remove_services
  reality_origin_remove_table || log_warn "请手动删除 nftables 表 $SBM_REALITY_ORIGIN_TABLE。"
  if [[ "$ufw" == true ]] && command_exists ufw && reality_origin_ufw_has "$port"; then
    ufw delete allow "$port/tcp" >/dev/null || log_warn "请手动删除 UFW 规则 $port/tcp。"
  fi
  # DNS records this manager created for the REALITY domain.
  if [[ -s "$SBM_CF_DNS_ENV" ]] && cert_load_cloudflare_env; then
    local zone records domain
    domain=$(jq -r '.domain' <<<"$info")
    if zone=$(cloudflare_dns_zone "$domain" 2>/dev/null) && records=$(cloudflare_dns_records "$zone" "$domain" 2>/dev/null); then
      cloudflare_dns_delete_owned "$(jq -r --arg zone "$zone" --arg mark "$SBM_REALITY_ORIGIN_DNS_MARK" '
        .[] | select((.type=="A" or .type=="AAAA") and ((.comment // "")|startswith($mark))) | [$zone,.id,.name,.type,.content] | @tsv' <<<"$records")"
    fi
  fi
  rm -rf -- "$SBM_REALITY_ORIGIN_ETC" "$SBM_REALITY_ORIGIN_DIR"
  subscription_refresh_live || true
  log_ok '已解除：443 重定向、伪装站和防火墙放行已移除，网站不受影响；原 Reality 节点已停用，凭据保留。'
)

reality_origin_detach() {
  require_root
  with_lock _reality_origin_detach
}

# Maintenance: refresh the Cloudflare ranges about daily and restore a
# redirect table that disappeared (firewall reloads flush foreign tables).
_reality_origin_maintain() {
  local stamp="$SBM_REALITY_ORIGIN_DIR/ranges/ipv4.txt" before after
  reality_origin_enabled || return 0
  if [[ ! -s "$stamp" ]] || [[ -n $(find "$stamp" -mmin +1200 2>/dev/null) ]]; then
    before=$(cat "$SBM_REALITY_ORIGIN_DIR/ranges/"ipv{4,6}.txt 2>/dev/null | sha256sum)
    if reality_origin_fetch_ranges "$SBM_REALITY_ORIGIN_DIR/ranges"; then
      after=$(cat "$SBM_REALITY_ORIGIN_DIR/ranges/"ipv{4,6}.txt | sha256sum)
      [[ "$before" == "$after" ]] || { reality_origin_apply_from "$SBM_STATE"; return; }
    else log_warn '本次未能更新 Cloudflare 地址段，继续使用旧列表。'; fi
  fi
  reality_origin_table_loaded || reality_origin_apply_from "$SBM_STATE"
}
reality_origin_maintain() { with_lock _reality_origin_maintain; }

# "severity<TAB>code<TAB>message" lines for health and status.
reality_origin_problems() {
  local port domain cert days
  reality_origin_enabled || return 0
  port=$(reality_origin_node_port); domain=$(jq -r '.reality_origin.domain' "$SBM_STATE")
  reality_origin_table_loaded || printf 'error\treality_origin_redirect\t443 重定向规则（nftables 表 %s）没有加载，客户端连不上。\n' "$SBM_REALITY_ORIGIN_TABLE"
  if reality_origin_ufw_active && ! reality_origin_ufw_has "$port"; then
    printf 'error\treality_origin_ufw\tUFW 没有放行 %s/tcp，443 重定向过来的连接会被拦截（客户端连不上）。\n' "$port"
  fi
  service_active "$SBM_REALITY_ORIGIN_CADDY_SERVICE" || printf 'error\treality_origin_caddy\tReality 伪装站（%s）没有运行。\n' "$SBM_REALITY_ORIGIN_CADDY_SERVICE"
  cert=$(reality_origin_cert_file "$domain")
  if [[ -z "$cert" ]]; then printf 'error\treality_origin_cert\t伪装站 %s 没有证书。\n' "$domain"
  elif days=$(x509_days_remaining "$cert" 2>/dev/null) && (( days < 10 )); then
    printf 'warning\treality_origin_cert\t伪装站证书 %s 剩余 %s 天（应由 Caddy 自动续期）。\n' "$domain" "$days"
  fi
  if [[ -n $(find "$SBM_REALITY_ORIGIN_DIR/ranges/ipv4.txt" -mmin +4320 2>/dev/null) ]]; then
    printf 'warning\treality_origin_ranges\tCloudflare 地址段超过 3 天没有更新。\n'
  fi
}

reality_origin_status() {
  local r port problems line
  reality_origin_enabled || { echo 'Reality（网站在 Cloudflare 后）：未启用'; return 0; }
  r=$(jq -c '.reality_origin' "$SBM_STATE"); port=$(reality_origin_node_port)
  jq -r --argjson port "$port" '"方式：网站在 Cloudflare 后（按来源分流）",
    "伪装域名：\(.domain)\(if (.redirect // "")!="" then "（跳转到 \(.redirect)）" else "" end)",
    "节点：\(.node_id)（本机端口 \($port)，对外 443）",
    "443 入口：Cloudflare 来源 → 网站；其他来源（\(.interfaces|join("、"))）→ Reality",
    "伪装站：127.0.0.1:\(.handshake_port)"' <<<"$r"
  problems=$(reality_origin_problems)
  if [[ -z "$problems" ]]; then echo '检查：重定向规则、防火墙放行、伪装站与证书均正常'
  else while IFS=$'\t' read -r _ _ line; do printf '问题：%s\n' "$line"; done <<<"$problems"; fi
}
