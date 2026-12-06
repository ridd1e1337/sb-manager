#!/usr/bin/env bash
# shellcheck shell=bash

# REALITY on TCP/443 next to the websites the host already serves.
#
# The web server keeps TCP/443. nftables redirects TCP/443 from addresses
# outside Cloudflare to the REALITY node's own port, so Cloudflare keeps
# reaching the websites directly. Authenticated clients are proxied; every
# other connection is passed (with PROXY protocol, so sites see the real
# client; with sing-box without it) to a loopback-only extra listener added to
# the SAME web server:
#   - websites that are not behind Cloudflare answer there as usual;
#   - the camouflage domain answers there (new grey subdomain or such a site);
#   - websites behind Cloudflare only get a meaningless self-signed certificate,
#     so a probe can never tie this IP to them.
# No second web server is installed. Direct connections to the node port and to
# the fallback listener are dropped. Mode "attach"; the earlier alpha.57 shape
# (separate loopback Caddy, Cloudflare-only hosts) is still understood so it
# can be detached.

SBM_REALITY_ORIGIN_DIR="${SBM_REALITY_ORIGIN_DIR:-$SBM_VAR/reality-origin}"
SBM_REALITY_ORIGIN_ETC="${SBM_REALITY_ORIGIN_ETC:-$SBM_ETC/reality-origin}"
SBM_REALITY_ORIGIN_TOOL="${SBM_REALITY_ORIGIN_TOOL:-sb}"
SBM_REALITY_ORIGIN_TABLE="${SBM_REALITY_ORIGIN_TABLE:-${SBM_REALITY_ORIGIN_TOOL}_reality_origin}"
SBM_REALITY_ORIGIN_CADDY_SERVICE="${SBM_REALITY_ORIGIN_CADDY_SERVICE:-${SBM_REALITY_ORIGIN_TOOL}-reality-caddy.service}"
SBM_REALITY_ORIGIN_REDIRECT_SERVICE="${SBM_REALITY_ORIGIN_REDIRECT_SERVICE:-${SBM_REALITY_ORIGIN_TOOL}-reality-redirect.service}"
SBM_REALITY_ORIGIN_DNS_MARK="${SBM_REALITY_ORIGIN_DNS_MARK:-sb-manager:}"
SBM_REALITY_ORIGIN_RANGES_URL="${SBM_REALITY_ORIGIN_RANGES_URL:-https://www.cloudflare.com}"
# PROXY protocol version sent to the fallback listener. sing-box cannot send
# one to the REALITY handshake target, so websites see 127.0.0.1 as the
# client of connections that came through the node (xm sends version 2).
SBM_REALITY_ORIGIN_XVER="${SBM_REALITY_ORIGIN_XVER:-0}"

reality_origin_enabled() { jq -e '.reality_origin.enabled==true' "${1:-$SBM_STATE}" >/dev/null 2>&1; }
reality_origin_attach_mode() { jq -e '.reality_origin.mode=="attach"' "${1:-$SBM_STATE}" >/dev/null 2>&1; }

reality_origin_validate_state() {
  local state=$1
  jq -e --argjson xver "$SBM_REALITY_ORIGIN_XVER" '
    def port: type=="number" and floor==. and .>=1024 and .<=65535;
    if .reality_origin==null then true else
      .reality_origin as $r | (($r.mode // "") == "attach") as $attach |
      ($r.enabled==true and ($r.domain|type=="string" and length>0) and ($r.node_id|type=="string" and length>0) and
       ($r.handshake_port|port) and
       (if $attach then
          (($r.server=="caddy" or $r.server=="nginx") and ($r.config|type=="string" and startswith("/")) and
           ($r.camouflage=="new" or $r.camouflage=="site") and
           ($r.direct|type=="array" and all(.[]; type=="string")))
        else ($r.http_port|port) end) and
       ($r.interfaces|type=="array" and length>0 and all(.[]; type=="string" and test("^[A-Za-z0-9_.@:-]{1,15}$"))) and
       (($r.redirect // "")|type=="string") and (($r.ufw // false)|type=="boolean") and
       .reality_site==null and (.nginx_stream.enabled!=true) and
       ([.nodes[] | select(.id==$r.node_id and .enabled==true and .protocol=="vless" and
         .security=="reality" and .flow=="xtls-rprx-vision" and .port!=443 and .port>=1024 and .public_port==443 and
         .domain==$r.domain and .handshake_server=="127.0.0.1" and .handshake_port==$r.handshake_port and
         ((.reality_xver // 0)==(if $attach then $xver else 0 end)) and
         ((.xray.inbound // {})|length)==0 and ((.xray.outbound // {})|length)==0 and
         ((.singbox.inbound // {})|length)==0 and ((.singbox.outbound // {})|length)==0)]|length)==1 and
       all(.nodes[]; .port!=$r.handshake_port and .port!=($r.http_port // -1))) end
  ' "$state" >/dev/null || {
    log_error "Reality（与本机网站共用 443）必须由启用的 VLESS Vision Reality 节点维持；请先 $SBM_REALITY_ORIGIN_TOOL reality detach 再停用、删除或修改该节点。"; return 1;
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
# True when a REALITY handshake target resolves into Cloudflare. Unrecognised
# connections are relayed to the target, so such a node would let anyone use
# this server as a free path into Cloudflare. Loopback targets (the website
# sharing mode) are never Cloudflare. When the ranges or python3 are
# unavailable the check is skipped with a warning instead of blocking.
reality_target_is_cloudflare() {
  local host=$1 ranges="$SBM_REALITY_ORIGIN_DIR/ranges" work='' addresses rc
  case "${host,,}" in 127.*|::1|localhost|'') return 1;; esac
  command_exists python3 || { log_warn '缺少 python3，未检查握手目标是否在 Cloudflare。'; return 1; }
  addresses=$(getent ahosts "$host" 2>/dev/null | awk '{print $1}' | sort -u)
  [[ -n "$addresses" ]] || return 1
  if [[ ! -s "$ranges/ipv4.txt" || ! -s "$ranges/ipv6.txt" ]]; then
    work=$(mktemp -d "$SBM_RUN/cf-ranges.XXXXXX") || return 1
    ranges="$work"
    reality_origin_fetch_ranges "$ranges" >/dev/null 2>&1 || { rm -rf "$work"; log_warn '无法下载 Cloudflare 地址段，未检查握手目标。'; return 1; }
  fi
  python3 -I -c '
import ipaddress, sys
nets = [ipaddress.ip_network(l.strip()) for f in sys.argv[1:3] for l in open(f) if l.strip()]
hit = any(any(ipaddress.ip_address(a) in n for n in nets) for a in sys.argv[3].split())
sys.exit(0 if hit else 1)' "$ranges/ipv4.txt" "$ranges/ipv6.txt" "$addresses"
  rc=$?
  [[ -z "$work" ]] || rm -rf "$work"
  return "$rc"
}

reality_target_require_not_cloudflare() {
  ! reality_target_is_cloudflare "$1" || {
    log_error "Reality 握手目标 $1 在 Cloudflare 上：别人能借这台服务器白用 Cloudflare、刷你的流量。请换一个不套 Cloudflare 的网站，或用「Reality 偷自己」。"
    return 1
  }
}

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


# PORT: the node; FALLBACK: the web server's REALITY listener (0 = none).
reality_origin_render_nft() {
  local port=$1 interfaces=$2 dir=$3 fallback=${4:-0} table=$SBM_REALITY_ORIGIN_TABLE v4 v6 ifset drop=''
  v4=$(paste -sd, "$dir/ipv4.txt") && v6=$(paste -sd, "$dir/ipv6.txt") || return 1
  [[ -n "$v4" && -n "$v6" ]] || { log_error 'Cloudflare 地址段缓存缺失。'; return 1; }
  ifset=$(jq -r 'map("\"" + . + "\"") | join(", ")' <<<"$interfaces") || return 1
  # The fallback listener binds every address; only sing-box on loopback may use it.
  (( fallback == 0 )) || drop="		tcp dport $fallback iifname != \"lo\" counter drop"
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
$drop
	}
}
EOF_NFT
}
# The boot unit loads this file with nft directly (no manager lock needed).
reality_origin_rules_file() { printf '%s/redirect.nft\n' "$SBM_REALITY_ORIGIN_ETC"; }

# Render the redirect from state and the cached ranges, then load it.
reality_origin_apply_from() {
  local state=$1 nft port interfaces rules file fallback=0
  reality_origin_enabled "$state" || return 0
  ! reality_origin_attach_mode "$state" || fallback=$(jq -r '.reality_origin.handshake_port' "$state") || return 1
  nft=$(reality_origin_nft) || { log_error '缺少 nft。'; return 1; }
  port=$(reality_origin_node_port "$state") || return 1
  interfaces=$(jq -c '.reality_origin.interfaces' "$state") || return 1
  file=$(reality_origin_rules_file)
  mkdir -p "$SBM_REALITY_ORIGIN_ETC" && chmod 0755 "$SBM_REALITY_ORIGIN_ETC" || return 1
  rules=$(mktemp "$file.XXXXXX") || return 1
  if ! reality_origin_render_nft "$port" "$interfaces" "$SBM_REALITY_ORIGIN_DIR/ranges" "$fallback" >"$rules" \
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


# Only the boot-time redirect is a unit of ours; the web server is the host's.
reality_origin_write_services() {
  local backend nft
  backend=$(init_system) || return 1
  nft=$(reality_origin_nft) || return 1
  case "$backend" in
    systemd)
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
      chmod 0644 "$SBM_SYSTEMD_DIR/$SBM_REALITY_ORIGIN_REDIRECT_SERVICE" || return 1
      service_reload_manager || return 1;;
    openrc)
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
  local -a extra=()
  # The fallback listener expects a PROXY header when one is sent (xm; Nginx then requires it).
  [[ ${4:-} != proxy ]] || extra=(--haproxy-protocol)
  for ((attempt=0; attempt<tries; attempt++)); do
    code=$(curl --disable --noproxy '*' "${extra[@]}" --resolve "$domain:$port:127.0.0.1" --tlsv1.3 \
      -sS -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 4 "https://$domain:$port/" 2>/dev/null || true)
    [[ "$code" =~ ^[1-5][0-9][0-9]$ ]] && return 0
    sleep 2
  done
  return 1
}

# Whether the websites already on 443 resolve to Cloudflare. Prints
# "cloudflare", "direct" or "unknown".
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


# ---------------------------------------------------------------------------
# The host's web server

reality_origin_py() {
  SBM_REALITY_TAG="${SBM_REALITY_ORIGIN_DNS_MARK%:}" python3 "$SBM_LIB/libexec/reality_attach.py" "$@"
}
reality_origin_journal() { printf '%s/journal\n' "$SBM_REALITY_ORIGIN_DIR"; }
# Kept next to the site config so the web server's own user can read it.
reality_origin_webdir() { printf '%s/%s-reality\n' "$(dirname "$1")" "$SBM_REALITY_ORIGIN_TOOL"; }

# "caddy" or "nginx": the program holding TCP/443.
reality_origin_web_server() {
  local owners
  owners=$(ss -H -ltnp 'sport = :443' 2>/dev/null) || return 1
  if grep -q '"caddy"' <<<"$owners"; then echo caddy
  elif grep -q '"nginx"' <<<"$owners"; then echo nginx
  else return 1; fi
}

reality_origin_caddy_binary() { command -v caddy 2>/dev/null; }
reality_origin_fallback_proxy() { (( SBM_REALITY_ORIGIN_XVER == 0 )) || echo proxy; }
reality_origin_server() { jq -r '.reality_origin.server // "caddy"' "${1:-$SBM_STATE}"; }
reality_origin_binary() { command -v "$1" 2>/dev/null || { log_error "找不到 $1 命令。"; return 1; }; }

reality_origin_own_addresses() {
  { ip -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}'
    detect_public_ipv4 2>/dev/null || true; detect_public_ipv6 2>/dev/null || true; } | sort -u | paste -sd, -
}

# JSON list of {file, names:[{name, kind}]}; kind is cloudflare, local
# (resolves to this server), elsewhere or unresolved.
reality_origin_scan_sites() {
  local config=$1 ranges=$2 server=${3:-caddy}
  reality_origin_py scan "$server" "$config" "$(reality_origin_own_addresses)" "$ranges/ipv4.txt" "$ranges/ipv6.txt"
}

# Sites resolving here keep working through the fallback; every other name
# only gets the placeholder certificate there.
reality_origin_lists() {
  jq -c --arg d "$2" '[.[].names[]] as $n | ([$n[]|select(.kind=="local")|.name]|unique) as $direct |
    {direct:$direct, deny:(([$n[]|.name]|unique) - $direct - [$d])}' <<<"$1"
}

# A meaningless self-signed certificate for names that must not show their
# real one on the fallback listener; the key protects nothing.
reality_origin_placeholder() {
  local dir=$1
  command_exists openssl || dependency_install_packages openssl || return 1
  mkdir -p "$dir" && chmod 0755 "$dir" || return 1
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 36500 -subj /CN=localhost \
    -keyout "$dir/placeholder.key" -out "$dir/placeholder.crt" >/dev/null 2>&1 || { log_error '无法生成占位证书。'; return 1; }
  chmod 0644 "$dir/placeholder.key" "$dir/placeholder.crt"
}

reality_origin_web_reload() {
  local server=${1:-caddy}
  openlist_web_reload "$server" || { log_error "$server 重新加载失败：$(service_logs "$server.service" 30 2>/dev/null | grep -iE 'error|emerg' | tail -n 1)"; return 1; }
}
reality_origin_caddy_reload() { reality_origin_web_reload caddy; }

# Web server edits, one helper for both servers. Prints nothing on success.
reality_origin_web_apply() {
  local server=$1 binary=$2 config=$3 fallback=$4 webdir=$5 camouflage=$6 redirect=$7 direct=$8 deny=$9 domain=${10} realip=0 proxy=0
  if [[ "$server" == caddy ]]; then
    reality_origin_py apply caddy "$config" "$fallback" "$webdir" "$(reality_origin_journal)" \
      "$([[ "$camouflage" == new ]] && printf '%s' "$domain")" "$redirect" "$direct" "$deny" "$binary"
  else
    (( SBM_REALITY_ORIGIN_XVER == 0 )) || proxy=1
    "$binary" -V 2>&1 | grep -q -- '--with-http_realip_module' && realip=1
    reality_origin_py apply nginx "$config" "$fallback" "$webdir" "$(reality_origin_journal)" \
      "$([[ "$camouflage" == new ]] && printf '%s' "$domain")" "$redirect" "$direct" "$binary" "$proxy" "$realip" \
      "$SBM_CERTS/$domain/fullchain.pem" "$SBM_CERTS/$domain/key.pem"
  fi
}

# Renewed camouflage certificate on Nginx (Caddy renews its own).
reality_origin_cert_reload() {
  reality_origin_attach_mode || return 0
  [[ $(reality_origin_server) == nginx && $(jq -r '.reality_origin.camouflage' "$SBM_STATE") == new ]] || return 0
  [[ $(jq -r '.reality_origin.domain' "$SBM_STATE") == "$1" ]] || return 0
  service_active nginx.service || return 0
  reality_origin_web_reload nginx
}

reality_origin_kind_label() {
  case "$1" in
    cloudflare) echo 'Cloudflare';; local) echo '直连本机';; elsewhere) echo '指向其他服务器';; *) echo '未解析';;
  esac
}

# Rescan the sites and keep the placeholder list complete, so a website added
# to Caddy later never shows its certificate on the fallback listener.
reality_origin_refresh_deny() {
  local r config binary scan lists deny current
  r=$(jq -c '.reality_origin' "$SBM_STATE") || return 1
  config=$(jq -r '.config' <<<"$r")
  scan=$(reality_origin_scan_sites "$config" "$SBM_REALITY_ORIGIN_DIR/ranges" "$(jq -r '.server' <<<"$r")") || return 1
  printf '%s\n' "$scan" >"$SBM_REALITY_ORIGIN_DIR/scan.json" || return 1
  # Nginx rejects every name without its own server on the fallback port.
  [[ $(jq -r '.server' <<<"$r") == caddy ]] || return 0
  binary=$(reality_origin_caddy_binary) || return 1
  lists=$(reality_origin_lists "$scan" "$(jq -r '.domain' <<<"$r")") || return 1
  # Sites newly resolving here are not attached until resync; keep them denied.
  deny=$(jq -c --argjson direct "$(jq -c '.direct' <<<"$r")" '(.deny + .direct - $direct)|unique' <<<"$lists") || return 1
  current=$(jq -c '(.deny // [])|unique' "$(reality_origin_journal)/edits.json" 2>/dev/null || echo '[]')
  [[ "$deny" != "$current" ]] || return 0
  reality_origin_py own "$(reality_origin_journal)" "$deny" "$binary" >/dev/null || return 1
  reality_origin_caddy_reload
}

reality_origin_scan_cli() {
  require_root
  local json=${1:-} server config context ranges work='' scan
  server=$(reality_origin_web_server) || {
    if [[ "$json" == --json ]]; then printf '[]\n'; else echo 'TCP/443 上没有 Caddy 或 Nginx 网站。'; fi; return 0;
  }
  context=$(openlist_proxy_context "$server") || return 1
  config=$(sed -n 2p <<<"$context")
  ranges="$SBM_REALITY_ORIGIN_DIR/ranges"
  if [[ ! -s "$ranges/ipv4.txt" ]]; then
    work=$(mktemp -d "$SBM_RUN/reality-scan.XXXXXX") || return 1
    ranges="$work/ranges"
    reality_origin_fetch_ranges "$ranges" || { rm -rf "$work"; return 1; }
  fi
  scan=$(reality_origin_scan_sites "$config" "$ranges" "$server") || { [[ -z "$work" ]] || rm -rf "$work"; return 1; }
  [[ -z "$work" ]] || rm -rf "$work"
  if [[ "$json" == --json ]]; then reality_origin_choices "$scan"; return; fi
  jq -r '.[].names[] | [.name, .kind] | @tsv' <<<"$scan" | while IFS=$'\t' read -r name kind; do
    printf '%-40s %s\n' "$name" "$(reality_origin_kind_label "$kind")"
  done
  printf '\n直连本机的网站与 Reality 共用 443 后照常访问；套 Cloudflare 的网站不受影响。\n'
  printf '伪装域名可用一个直连本机的网站，或一个新的灰云子域名。\n'
}

# The camouflage choices offered in the panel's attach form, best first:
# websites that reach this host directly, then a new grey subdomain under each
# Cloudflare zone the DNS token can edit (its record and certificate are
# created by attach). [{value, label}]
SBM_REALITY_ORIGIN_SUBDOMAIN="${SBM_REALITY_ORIGIN_SUBDOMAIN:-static}"
reality_origin_choices() {
  local scan=$1 names name zone zones='' candidate response
  local -a out=()
  names=$(jq -r '[.[].names[].name] | unique | .[]' <<<"$scan") || return 1
  while IFS=$'\t' read -r name; do
    [[ -n "$name" ]] && out+=("$(jq -cn --arg n "$name" '{value:$n,label:($n+"（本机直连的网站，推荐）")}')")
  done < <(jq -r '[.[].names[] | select(.kind=="local") | .name] | unique | .[]' <<<"$scan")
  if [[ -s "$SBM_CF_DNS_ENV" ]] && cert_load_cloudflare_env && [[ -n ${CF_Token:-} ]]; then
    while IFS= read -r name; do
      [[ -n "$name" ]] || continue
      zone=''
      while read -r candidate; do [[ -n "$candidate" && ( "$name" == "$candidate" || "$name" == *".$candidate" ) ]] && zone=$candidate && break; done <<<"$zones"
      [[ -z "$zone" ]] || continue
      candidate=$name
      while [[ "$candidate" == *.* ]]; do
        response=$(cloudflare_dns_api GET "zones?name=$candidate&status=active&per_page=5" 2>/dev/null) || break
        if jq -e --arg n "$candidate" 'any(.result[]; .name==$n)' <<<"$response" >/dev/null; then zone=$candidate; break; fi
        candidate=${candidate#*.}
      done
      [[ -z "$zone" ]] || zones+="$zone"$'\n'
    done <<<"$names"
    while IFS= read -r zone; do
      [[ -n "$zone" ]] || continue
      candidate="$SBM_REALITY_ORIGIN_SUBDOMAIN.$zone"
      grep -Fxq "$candidate" <<<"$names" && continue
      out+=("$(jq -cn --arg n "$candidate" '{value:$n,label:($n+"（新建子域名，自动添加解析和证书）")}')")
    done <<<"$zones"
  fi
  if ((${#out[@]})); then printf '%s\n' "${out[@]}" | jq -cs .; else printf '[]\n'; fi
}

# ---------------------------------------------------------------------------
# Setup

reality_origin_candidate() {
  local id=$1 domain=$2 port=$3 fallback=$4 interfaces=$5 redirect=$6 ufw=$7 extra=$8 candidate=$9 node secret existing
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
  node=$(jq --arg domain "$domain" --argjson port "$port" --argjson hs "$fallback" --argjson xver "$SBM_REALITY_ORIGIN_XVER" '
    .enabled=true | .listen="::" | .port=$port | .public_port=443 | .security="reality" | .flow="xtls-rprx-vision"
    | .domain=$domain | .server_address=(if (.server_address // "")=="" then $domain else .server_address end)
    | .handshake_server="127.0.0.1" | .handshake_port=$hs | .reality_xver=$xver | del(.reality_server_names)
  ' <<<"$node") || return 1
  jq --argjson node "$node" --arg domain "$domain" --argjson hs "$fallback" \
    --argjson interfaces "$interfaces" --arg redirect "$redirect" --argjson ufw "$ufw" --argjson extra "$extra" '
    .nodes=(.nodes|map(select(.id!=$node.id)))+[$node]
    | .reality_origin=({enabled:true,node_id:$node.id,domain:$domain,handshake_port:$hs,
        interfaces:$interfaces,redirect:$redirect,ufw:$ufw} + $extra)
  ' "$SBM_STATE" >"$candidate" || return 1
  state_normalize_v2_file "$candidate"
}

_reality_origin_setup() (
  set -Eeuo pipefail
  local domain=$1 requested=$2 redirect=$3 server context binary config version id port fallback interfaces
  local candidate snapshot work foreign scan lists direct deny camouflage kind webdir journal nft node existing_port
  local complete=false redirect_loaded=false ufw_added=false services_written=false web_applied=false recovered=true ufw=false
  local tool=$SBM_REALITY_ORIGIN_TOOL
  require_init_system
  [[ ${SBM_DRY_RUN:-0} != 1 ]] || { log_error '不接受 --dry-run。'; return 1; }
  reality_origin_enabled && { log_error "已启用 Reality 与网站共用 443；先查看 $tool reality status 或 $tool reality detach。"; return 1; }
  jq -e '.reality_site.enabled==true' "$SBM_STATE" >/dev/null && { log_error '已有普通 Reality 网站入口，两种方式不能同时使用。'; return 1; }
  nginx_stream_state_enabled "$SBM_STATE" && { log_error '请先解除已有 TCP/SNI 分流。'; return 1; }
  server=$(reality_origin_web_server) || {
    log_error "TCP/443 上没有 Caddy 或 Nginx 网站。本机没有网站时请用：$tool reality setup 域名"; return 1;
  }
  command_exists python3 || { log_error '需要 python3。'; return 1; }
  context=$(openlist_proxy_context "$server") || return 1
  binary=$(sed -n 1p <<<"$context"); config=$(sed -n 2p <<<"$context")
  if [[ "$server" == caddy ]]; then
    version=$(caddy_version "$binary") || return 1
    if ! printf '2.7.0\n%s\n' "$version" | sort -V -C; then
      log_error "Caddy $version 太旧：回落入口需要 Caddy 2.7 以上（PROXY 协议）。请先升级到官方最新版。"; return 1
    fi
  else
    version=$("$binary" -v 2>&1 | sed -n 's#.*nginx/\([0-9.]*\).*#\1#p')
    if [[ -z "$version" ]] || ! printf '1.19.4\n%s\n' "$version" | sort -V -C; then
      log_error "Nginx ${version:-版本未知} 太旧：回落入口需要 1.19.4 以上（ssl_reject_handshake）。"; return 1
    fi
  fi
  if ! nft=$(reality_origin_nft); then
    dependency_install_packages nftables || return 1
    nft=$(reality_origin_nft) || { log_error '安装 nftables 后仍找不到 nft。'; return 1; }
  fi
  if foreign=$(reality_origin_foreign_redirect); then
    log_error "nftables 表 $(paste -sd, <<<"$foreign") 已在重定向 443；请先移除它（例如手工搭的偷自己规则）再继续。"; return 1
  fi
  interfaces=$(reality_origin_default_interfaces) || return 1
  [[ "$interfaces" != '[]' ]] || { log_error '找不到带默认路由的网卡。'; return 1; }
  webdir=$(reality_origin_webdir "$config"); journal=$(reality_origin_journal)
  [[ ! -e "$webdir" ]] || { log_error "$webdir 已存在（上次未清理？），请检查后删除再试。"; return 1; }

  work=$(mktemp -d "$SBM_RUN/reality-origin.XXXXXX") || return 1
  chmod 0700 "$work" || return 1
  reality_origin_fetch_ranges "$work/ranges" || return 1
  scan=$(reality_origin_scan_sites "$config" "$work/ranges" "$server") || { log_error "无法读取 $server 网站配置。"; return 1; }
  kind=$(jq -r --arg d "$domain" 'first(.[].names[]|select(.name==$d)|.kind) // "new"' <<<"$scan")
  case "$kind" in
    new) camouflage=new;;
    local) camouflage=site
      [[ -z "$redirect" ]] || { log_warn "$domain 是本机已有的网站，伪装时直接展示它，--redirect 不生效。"; redirect=''; };;
    cloudflare) log_error "$domain 套了 Cloudflare，不能当伪装域名；请用一个灰云子域名或直连本机的网站。"; return 1;;
    *) log_error "$domain 已在 $server 配置里，但没有解析到本机，不能当伪装域名。"; return 1;;
  esac
  lists=$(reality_origin_lists "$scan" "$domain") || return 1
  direct=$(jq -c '.direct' <<<"$lists"); deny=$(jq -c '.deny' <<<"$lists")

  id=$(reality_origin_choose_node "$requested" "$domain") || return 1
  node=$(state_get_node "$id") || return 1
  existing_port=0
  [[ -z "$node" ]] || existing_port=$(jq -r '.port // 0' <<<"$node")
  if (( existing_port >= 1024 && existing_port != 443 )); then port=$existing_port
  else port=$(reality_origin_free_port) || return 1; fi
  fallback=$(reality_origin_free_port "$port") || return 1

  snapshot=$(snapshot_create reality-origin-setup) || return 1
  printf '%s\n' "$$" >"$work/.operation-pid" || return 1
  export SBM_OPERATION_SNAPSHOT="$snapshot"
  trap 'rc=$?; trap - EXIT; if [[ "$complete" != true ]]; then
    if [[ "$services_written" == true ]]; then reality_origin_remove_services; fi
    if [[ "$redirect_loaded" == true ]]; then reality_origin_remove_table || recovered=false; fi
    if [[ "$ufw_added" == true ]]; then ufw delete allow "$port/tcp" >/dev/null 2>&1 || recovered=false; fi
    if [[ "$web_applied" == true ]]; then
      reality_origin_py rollback "$journal" >/dev/null || recovered=false
      reality_origin_web_reload "$server" || recovered=false
    fi
    rm -rf -- "$webdir"
    snapshot_restore "$snapshot" || recovered=false
    if [[ -s "$snapshot/cloudflare-dns.json" ]]; then cloudflare_dns_rollback "$snapshot" || recovered=false; fi
    rm -rf -- "$SBM_REALITY_ORIGIN_ETC" "$SBM_REALITY_ORIGIN_DIR"
    if [[ "$recovered" != true ]]; then touch "$snapshot/.recovery-pending"; log_error "自动恢复未完成，快照保留：$snapshot"; fi
  fi
  if [[ "$complete" == true || "$recovered" == true ]]; then rm -rf -- "$work" "$snapshot"; fi
  exit "$rc"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP

  # A new camouflage domain must point straight at this server (grey cloud).
  if [[ "$camouflage" == new ]]; then
    if [[ -s "$SBM_CF_DNS_ENV" ]]; then
      reality_site_prepare_dns "$domain" || return 1
    else
      local public4 resolved
      public4=$(detect_public_ipv4 || true)
      resolved=$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd, -)
      if [[ -z "$resolved" || ( -n "$public4" && ",$resolved," != *",$public4,"* ) ]]; then
        log_error "$domain 没有解析到本机${public4:+（$public4）}。请添加灰云（仅 DNS）A 记录，或先配置 $tool cert setup-cloudflare 让脚本自动添加。"; return 1
      fi
    fi
  fi
  # Nginx cannot obtain certificates; a new camouflage domain needs one first.
  if [[ "$server" == nginx && "$camouflage" == new ]] && ! cert_usable "$domain"; then
    [[ -s "$SBM_CF_DNS_ENV" ]] || {
      log_error "Nginx 下新子域名需要证书：先配置 $tool cert setup-cloudflare，或用直连本机的已有网站做伪装域名。"; return 1;
    }
    _state_transaction_run reality-certificate _cert_prepare_node_domain "$domain" || return 1
  fi

  mkdir -p "$SBM_REALITY_ORIGIN_DIR" && chmod 0755 "$SBM_REALITY_ORIGIN_DIR" || return 1
  rm -rf "$SBM_REALITY_ORIGIN_DIR/ranges" "$journal"
  mv "$work/ranges" "$SBM_REALITY_ORIGIN_DIR/ranges" || return 1
  printf '%s\n' "$scan" >"$SBM_REALITY_ORIGIN_DIR/scan.json" || return 1
  [[ "$server" != caddy ]] || reality_origin_placeholder "$webdir" || return 1
  web_applied=true
  reality_origin_web_apply "$server" "$binary" "$config" "$fallback" "$webdir" "$camouflage" "$redirect" "$direct" "$deny" "$domain" \
    >/dev/null 2>"$work/apply.err" || { log_error "无法修改 $server 配置：$(tail -n 1 "$work/apply.err")"; return 1; }
  reality_origin_web_reload "$server" || return 1
  if reality_origin_ufw_active; then ufw=true; fi

  candidate="$work/state.json"
  reality_origin_candidate "$id" "$domain" "$port" "$fallback" "$interfaces" "$redirect" "$ufw" \
    "$(jq -nc --arg server "$server" --arg config "$config" --arg c "$camouflage" --argjson direct "$direct" \
      '{mode:"attach",server:$server,config:$config,camouflage:$c,direct:$direct}')" "$candidate" || return 1
  apply_candidate_state "$candidate" reality-origin || return 1

  services_written=true
  reality_origin_write_services || return 1
  redirect_loaded=true
  reality_origin_apply_from "$SBM_STATE" || return 1
  if [[ "$ufw" == true ]] && ! reality_origin_ufw_has "$port"; then
    ufw_added=true
    ufw allow "$port/tcp" comment "$tool reality: 443 redirect" >/dev/null || return 1
  fi
  service_enable "$SBM_REALITY_ORIGIN_REDIRECT_SERVICE" && service_start "$SBM_REALITY_ORIGIN_REDIRECT_SERVICE" || return 1
  [[ "$camouflage" != new || "$server" != caddy ]] || log_info "等待 $domain 的证书（由本机 Caddy 申请）…"
  reality_origin_tls_ready "$domain" "$fallback" 90 "$(reality_origin_fallback_proxy)" || {
    log_error "伪装域名 $domain 在回落入口上没有有效证书。检查：域名是否灰云并解析到本机、云厂商安全组是否放行 80/443。"; return 1;
  }
  # Unauthenticated TLS through the node must reach the same site.
  reality_origin_tls_ready "$domain" "$port" 10 || { log_error 'Reality 节点没有把未认证连接交给网站。'; return 1; }
  subscription_refresh_live || return 1
  complete=true
  log_ok "Reality 已与本机网站共用 443：节点 $id（本机端口 $port，对外 443），伪装域名 $domain"
  log_info "Cloudflare 来源的 443 照常进网站；其他来源进 Reality，未认证的连接交给 $server（127.0.0.1:$fallback）。"
  [[ "$direct" == '[]' ]] || log_info "直连本机的网站照常访问（经回落入口；sing-box 不传访客 IP，网站日志里这部分访客显示为 127.0.0.1）：$(jq -r 'join("、")' <<<"$direct")"
  [[ "$deny" == '[]' ]] || log_info "其他网站在回落入口不出示证书，直连探测看不出它们在本机：$(jq -r 'join("、")' <<<"$deny")"
  log_info "节点分享：$tool share $id"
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

# ---------------------------------------------------------------------------
# Detach, resync, maintenance

_reality_origin_detach() (
  set -Eeuo pipefail
  local info candidate port ufw snapshot complete=false attach=false binary server
  info=$(jq -c '.reality_origin // empty' "$SBM_STATE") || return 1
  [[ -n "$info" ]] || { log_info '未启用 Reality 与网站共用 443。'; return 0; }
  reality_origin_attach_mode && attach=true
  port=$(reality_origin_node_port) || return 1
  ufw=$(jq -r '.ufw // false' <<<"$info")
  # Undo the web server edits first; nothing else changes if that is refused.
  if [[ "$attach" == true ]]; then
    server=$(reality_origin_server); binary=$(reality_origin_binary "$server") || return 1
    reality_origin_py detach "$server" "$(reality_origin_journal)" "$binary" >/dev/null || return 1
    reality_origin_web_reload "$server" || log_warn "请手动重新加载 $server。"
  fi
  snapshot=$(snapshot_create reality-origin-detach) || return 1
  export SBM_OPERATION_SNAPSHOT="$snapshot"
  trap 'rc=$?; trap - EXIT; if [[ "$complete" != true ]]; then snapshot_restore "$snapshot" || log_error "恢复未完成，快照保留：$snapshot"; else rm -rf -- "$snapshot"; fi; exit "$rc"' EXIT
  candidate=$(mktemp "$SBM_RUN/reality-origin-detach.XXXXXX") || return 1
  jq '.reality_origin.node_id as $id | (.nodes[]|select(.id==$id)) |= (.enabled=false | del(.reality_xver)) | del(.reality_origin)' "$SBM_STATE" >"$candidate" || return 1
  apply_candidate_state "$candidate" reality-origin-detach || { rm -f "$candidate"; return 1; }
  rm -f "$candidate"
  complete=true
  reality_origin_remove_services
  reality_origin_remove_table || log_warn "请手动删除 nftables 表 $SBM_REALITY_ORIGIN_TABLE。"
  if [[ "$ufw" == true ]] && command_exists ufw && reality_origin_ufw_has "$port"; then
    ufw delete allow "$port/tcp" >/dev/null || log_warn "请手动删除 UFW 规则 $port/tcp。"
  fi
  # DNS records this manager created for the camouflage domain (marked).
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
  log_ok '已解除：443 重定向、网站回落入口和防火墙放行已移除，网站不受影响；原 Reality 节点已停用，凭据保留。'
)

reality_origin_detach() {
  require_root
  with_lock _reality_origin_detach
}

# Attach websites added to (or removed from) Caddy since setup.
_reality_origin_resync() (
  set -Eeuo pipefail
  local r config binary fallback domain camouflage redirect journal webdir scan lists direct deny old candidate server
  reality_origin_attach_mode || { log_error "没有启用 Reality 与网站共用 443（回落入口方式）。"; return 1; }
  r=$(jq -c '.reality_origin' "$SBM_STATE")
  config=$(jq -r '.config' <<<"$r"); fallback=$(jq -r '.handshake_port' <<<"$r"); domain=$(jq -r '.domain' <<<"$r")
  camouflage=$(jq -r '.camouflage' <<<"$r"); redirect=$(jq -r '.redirect // ""' <<<"$r"); old=$(jq -c '.direct' <<<"$r")
  server=$(reality_origin_server); binary=$(reality_origin_binary "$server") || return 1
  journal=$(reality_origin_journal); webdir=$(reality_origin_webdir "$config")
  reality_origin_fetch_ranges "$SBM_REALITY_ORIGIN_DIR/ranges" || log_warn '本次未能更新 Cloudflare 地址段，继续使用旧列表。'
  scan=$(reality_origin_scan_sites "$config" "$SBM_REALITY_ORIGIN_DIR/ranges" "$server") || return 1
  printf '%s\n' "$scan" >"$SBM_REALITY_ORIGIN_DIR/scan.json"
  lists=$(reality_origin_lists "$scan" "$domain") || return 1
  direct=$(jq -c '.direct' <<<"$lists"); deny=$(jq -c '.deny' <<<"$lists")
  if [[ "$direct" == "$old" ]]; then
    reality_origin_refresh_deny || return 1
    log_ok '网站列表没有变化需要接入。'; return 0
  fi
  reality_origin_py detach "$server" "$journal" "$binary" >/dev/null || return 1
  rm -rf "$journal"
  [[ "$server" != caddy ]] || reality_origin_placeholder "$webdir" || return 1
  if ! reality_origin_web_apply "$server" "$binary" "$config" "$fallback" "$webdir" "$camouflage" "$redirect" "$direct" "$deny" "$domain" >/dev/null; then
    log_warn '新的网站列表无法接入，恢复原来的接入。'
    rm -rf "$journal"; [[ "$server" != caddy ]] || reality_origin_placeholder "$webdir" || true
    reality_origin_web_apply "$server" "$binary" "$config" "$fallback" "$webdir" "$camouflage" "$redirect" "$old" "$deny" "$domain" >/dev/null || {
      log_error "无法恢复回落入口，Reality 未认证连接暂时没有去处；请运行 $SBM_REALITY_ORIGIN_TOOL reality detach 后重新接入。"; return 1;
    }
    reality_origin_web_reload "$server"; return 1
  fi
  reality_origin_web_reload "$server" || return 1
  candidate=$(mktemp "$SBM_RUN/reality-origin-resync.XXXXXX") || return 1
  jq --argjson direct "$direct" '.reality_origin.direct=$direct' "$SBM_STATE" >"$candidate" || { rm -f "$candidate"; return 1; }
  apply_candidate_state "$candidate" reality-origin-resync || { rm -f "$candidate"; return 1; }
  rm -f "$candidate"
  log_ok "已重新接入：直连网站 $(jq -r 'if length==0 then "无" else join("、") end' <<<"$direct")"
)
reality_origin_resync() { require_root; with_lock _reality_origin_resync; }

# Maintenance: refresh the Cloudflare ranges and the site scan about daily and
# restore a redirect table that disappeared (firewall reloads flush tables).
_reality_origin_maintain() {
  local stamp="$SBM_REALITY_ORIGIN_DIR/ranges/ipv4.txt" scan="$SBM_REALITY_ORIGIN_DIR/scan.json" before after
  reality_origin_enabled || return 0
  if [[ ! -s "$stamp" ]] || [[ -n $(find "$stamp" -mmin +1200 2>/dev/null) ]]; then
    before=$(cat "$SBM_REALITY_ORIGIN_DIR/ranges/"ipv{4,6}.txt 2>/dev/null | sha256sum)
    if reality_origin_fetch_ranges "$SBM_REALITY_ORIGIN_DIR/ranges"; then
      after=$(cat "$SBM_REALITY_ORIGIN_DIR/ranges/"ipv{4,6}.txt | sha256sum)
      [[ "$before" == "$after" ]] || reality_origin_apply_from "$SBM_STATE" || true
    else log_warn '本次未能更新 Cloudflare 地址段，继续使用旧列表。'; fi
  fi
  if reality_origin_attach_mode && { [[ ! -s "$scan" ]] || [[ -n $(find "$scan" -mmin +1200 2>/dev/null) ]]; }; then
    reality_origin_refresh_deny || log_warn '本次未能重新检查本机网站。'
  fi
  reality_origin_table_loaded || reality_origin_apply_from "$SBM_STATE"
}
reality_origin_maintain() { with_lock _reality_origin_maintain; }

# "severity<TAB>code<TAB>message" lines for health and status.
reality_origin_problems() {
  local port domain cert days fallback missing server
  reality_origin_enabled || return 0
  port=$(reality_origin_node_port); domain=$(jq -r '.reality_origin.domain' "$SBM_STATE")
  reality_origin_table_loaded || printf 'error\treality_origin_redirect\t443 重定向规则（nftables 表 %s）没有加载，客户端连不上。\n' "$SBM_REALITY_ORIGIN_TABLE"
  if reality_origin_ufw_active && ! reality_origin_ufw_has "$port"; then
    printf 'error\treality_origin_ufw\tUFW 没有放行 %s/tcp，443 重定向过来的连接会被拦截（客户端连不上）。\n' "$port"
  fi
  if reality_origin_attach_mode; then
    fallback=$(jq -r '.reality_origin.handshake_port' "$SBM_STATE"); server=$(reality_origin_server)
    if ! service_active "$server.service"; then printf 'error\treality_origin_web\t%s 没有运行，网站和 Reality 伪装都不可用。\n' "$server"
    elif ! reality_origin_tls_ready "$domain" "$fallback" 2 "$(reality_origin_fallback_proxy)"; then
      printf 'error\treality_origin_cert\t伪装域名 %s 在 %s 回落入口（127.0.0.1:%s）上没有有效证书。\n' "$domain" "$server" "$fallback"
    fi
    missing=$(jq -r --argjson direct "$(jq -c '.reality_origin.direct' "$SBM_STATE")" --arg d "$domain" \
      '[.[].names[]|select(.kind=="local")|.name]|unique - $direct - [$d] | join("、")' "$SBM_REALITY_ORIGIN_DIR/scan.json" 2>/dev/null || true)
    [[ -z "$missing" ]] || printf 'warning\treality_origin_sites\t新网站 %s 直连本机但没有接入回落入口，直连访客打不开；运行 %s reality resync。\n' "$missing" "$SBM_REALITY_ORIGIN_TOOL"
  else
    service_active "$SBM_REALITY_ORIGIN_CADDY_SERVICE" || printf 'error\treality_origin_caddy\tReality 伪装站（%s）没有运行。\n' "$SBM_REALITY_ORIGIN_CADDY_SERVICE"
    cert=$(reality_origin_cert_file "$domain")
    if [[ -z "$cert" ]]; then printf 'error\treality_origin_cert\t伪装站 %s 没有证书。\n' "$domain"
    elif days=$(x509_days_remaining "$cert" 2>/dev/null) && (( days < 10 )); then
      printf 'warning\treality_origin_cert\t伪装站证书 %s 剩余 %s 天（应由 Caddy 自动续期）。\n' "$domain" "$days"
    fi
    printf 'warning\treality_origin_legacy\t这是旧版独立伪装站方式；运行 %s reality detach 后用 %s reality attach 重新接入。\n' "$SBM_REALITY_ORIGIN_TOOL" "$SBM_REALITY_ORIGIN_TOOL"
  fi
  if [[ -n $(find "$SBM_REALITY_ORIGIN_DIR/ranges/ipv4.txt" -mmin +4320 2>/dev/null) ]]; then
    printf 'warning\treality_origin_ranges\tCloudflare 地址段超过 3 天没有更新。\n'
  fi
}

reality_origin_status() {
  local r port problems line deny
  reality_origin_enabled || { echo 'Reality 与网站共用 443（按来源分流）：未启用'; return 0; }
  r=$(jq -c '.reality_origin' "$SBM_STATE"); port=$(reality_origin_node_port)
  if reality_origin_attach_mode; then
    deny=$(jq -c '.deny // []' "$(reality_origin_journal)/edits.json" 2>/dev/null || echo '[]')
    jq -r --argjson port "$port" --argjson deny "$deny" '"方式：与本机网站共用 443（\(.server) 回落入口）",
      "伪装域名：\(.domain)\(if .camouflage=="site" then "（本机已有网站）" elif (.redirect // "")!="" then "（跳转到 \(.redirect)）" else "（返回 404）" end)",
      "节点：\(.node_id)（本机端口 \($port)，对外 443）",
      "443 入口：Cloudflare 来源 → 网站；其他来源（\(.interfaces|join("、"))）→ Reality → 未认证交给 \(.server) 127.0.0.1:\(.handshake_port)",
      "直连网站（照常访问）：\(if (.direct|length)==0 then "无" else .direct|join("、") end)",
      (if .server=="caddy" then "只给占位证书：\(if ($deny|length)==0 then "无" else $deny|join("、") end)" else "其他网站：回落入口拒绝握手，不出示证书" end)' <<<"$r"
  else
    jq -r --argjson port "$port" '"方式：网站在 Cloudflare 后（旧版独立伪装站）",
      "伪装域名：\(.domain)\(if (.redirect // "")!="" then "（跳转到 \(.redirect)）" else "" end)",
      "节点：\(.node_id)（本机端口 \($port)，对外 443）",
      "443 入口：Cloudflare 来源 → 网站；其他来源（\(.interfaces|join("、"))）→ Reality",
      "伪装站：127.0.0.1:\(.handshake_port)"' <<<"$r"
  fi
  problems=$(reality_origin_problems)
  if [[ -z "$problems" ]]; then echo '检查：重定向规则、防火墙放行、伪装域名证书均正常'
  else while IFS=$'\t' read -r _ _ line; do printf '问题：%s\n' "$line"; done <<<"$problems"; fi
}
