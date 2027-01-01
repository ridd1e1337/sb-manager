#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

SBM_TUNNEL_TOKEN_FILE="${SBM_TUNNEL_TOKEN_FILE:-$SBM_SECRETS/cloudflared.token}"
SBM_TUNNEL_PENDING="${SBM_TUNNEL_PENDING:-$SBM_VAR/tunnel-pending.json}"
SBM_QUICK_REFRESH_SERVICE="${SBM_QUICK_REFRESH_SERVICE:-sb-quick-tunnel-refresh.service}"
SBM_QUICK_REFRESH_TIMER="${SBM_QUICK_REFRESH_TIMER:-sb-quick-tunnel-refresh.timer}"
SBM_QUICK_REFRESH_PERIODIC="${SBM_QUICK_REFRESH_PERIODIC:-$SBM_PERIODIC_DIR/15min/sb-quick-tunnel-refresh}"

write_quick_refresh_schedule() {
  case "$(effective_init_system)" in
    systemd)
      mkdir -p "$SBM_SYSTEMD_DIR"
      cat >"$SBM_SYSTEMD_DIR/$SBM_QUICK_REFRESH_SERVICE" <<EOF_UNIT
[Unit]
Description=Refresh sb-manager Quick Tunnel hostname
After=$SBM_TUNNEL_SERVICE

[Service]
Type=oneshot
ExecStart=$SBM_BIN_DIR/sb tunnel refresh-auto
EOF_UNIT
      cat >"$SBM_SYSTEMD_DIR/$SBM_QUICK_REFRESH_TIMER" <<EOF_UNIT
[Unit]
Description=Periodically refresh sb-manager Quick Tunnel hostname

[Timer]
OnBootSec=1min
OnUnitActiveSec=5min
RandomizedDelaySec=30s
Persistent=true

[Install]
WantedBy=timers.target
EOF_UNIT
      chmod 0644 "$SBM_SYSTEMD_DIR/$SBM_QUICK_REFRESH_SERVICE" "$SBM_SYSTEMD_DIR/$SBM_QUICK_REFRESH_TIMER"
      ;;
    openrc)
      mkdir -p "$(dirname "$SBM_QUICK_REFRESH_PERIODIC")"
      cat >"$SBM_QUICK_REFRESH_PERIODIC" <<EOF_JOB
#!/bin/sh
exec $SBM_BIN_DIR/sb tunnel refresh-auto >/dev/null 2>&1
EOF_JOB
      chmod 0755 "$SBM_QUICK_REFRESH_PERIODIC"
      ;;
  esac
}

quick_refresh_disable() {
  case "$(effective_init_system)" in
    systemd)
      if [[ "$SBM_SKIP_INIT" != 1 ]]; then systemctl disable --now "$SBM_QUICK_REFRESH_TIMER" >/dev/null 2>&1 || true; fi
      rm -f "$SBM_SYSTEMD_DIR/$SBM_QUICK_REFRESH_SERVICE" "$SBM_SYSTEMD_DIR/$SBM_QUICK_REFRESH_TIMER"
      ;;
    openrc) rm -f "$SBM_QUICK_REFRESH_PERIODIC" ;;
  esac
}

require_vmess_node() {
  local id=$1 node
  node=$(state_get_node "$id"); [[ -n "$node" ]] || die "节点不存在：$id"
  tunnel_node_supported "$node" || die "节点 $id 不能走 Cloudflare Tunnel：只支持经 Cloudflare 的节点。"
  printf '%s\n' "$node"
}

# What cloudflared is told about the node on PORT: plain HTTP, or HTTPS with
# HTTP/2 when the core says the node needs it (tunnel_node_origin_h2, defined
# per core: streamed uploads only pass over HTTP/2).
tunnel_origin_h2() {
  local node
  declare -F tunnel_node_origin_h2 >/dev/null 2>&1 || return 1
  node=$(jq -c --argjson p "$1" 'first(.nodes[]? | select(.port==$p)) // empty' "$SBM_STATE") || return 1
  [[ -n "$node" ]] && tunnel_node_origin_h2 "$node"
}
tunnel_origin_url() { if tunnel_origin_h2 "$1"; then printf 'https://127.0.0.1:%s\n' "$1"; else printf 'http://127.0.0.1:%s\n' "$1"; fi; }
tunnel_origin_quick_args() { if tunnel_origin_h2 "$1"; then printf -- '--url https://127.0.0.1:%s --no-tls-verify --http2-origin\n' "$1"; else printf -- '--url http://127.0.0.1:%s\n' "$1"; fi; }

# Nodes a tunnel can point at (tunnel_node_supported is defined per core).
tunnel_nodes_json() {
  local node out='[]'
  while IFS= read -r node; do
    tunnel_node_supported "$node" || continue
    out=$(jq -c --argjson n "$node" '. + [$n|{id,name,protocol,enabled}]' <<<"$out")
  done < <(jq -c '.nodes[]?' "$SBM_STATE")
  printf '%s\n' "$out"
}

write_tunnel_unit() {
  local mode=$1 node_id=$2 node port unit token_path backend dependency start_post
  cloudflared_require
  node=$(require_vmess_node "$node_id") || return 1
  port=$(jq -r '.port' <<<"$node")
  backend=$(effective_init_system)
  mkdir -p "$SBM_VAR/cloudflared-home" "$SBM_LOG_DIR"
  case "$backend" in
    systemd)
      unit="$SBM_SYSTEMD_DIR/$SBM_TUNNEL_SERVICE"
      mkdir -p "$SBM_SYSTEMD_DIR"
      if [[ "$mode" == fixed ]]; then
        token_path=$SBM_TUNNEL_TOKEN_FILE
        cat >"$unit" <<EOF_UNIT
[Unit]
Description=sb-manager Cloudflare Tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$SBM_SERVICE_USER
Group=$SBM_SERVICE_USER
Environment=HOME=$SBM_VAR/cloudflared-home
ExecStart=$SBM_CLOUDFLARED_BIN tunnel --no-autoupdate --edge-ip-version auto --protocol http2 run --token-file $token_path
Restart=on-failure
RestartSec=5s
TasksMax=512
MemoryAccounting=true
TasksAccounting=true
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadOnlyPaths=$SBM_ETC
ReadWritePaths=$SBM_VAR/cloudflared-home

[Install]
WantedBy=multi-user.target
EOF_UNIT
      else
        cat >"$unit" <<EOF_UNIT
[Unit]
Description=sb-manager Cloudflare Quick Tunnel
After=network-online.target $SBM_SERVICE
Wants=network-online.target
Requires=$SBM_SERVICE

[Service]
Type=simple
User=$SBM_SERVICE_USER
Group=$SBM_SERVICE_USER
Environment=HOME=$SBM_VAR/cloudflared-home
ExecStart=$SBM_CLOUDFLARED_BIN tunnel --no-autoupdate --edge-ip-version auto --protocol http2 $(tunnel_origin_quick_args "$port")
Restart=on-failure
RestartSec=5s
TasksMax=512
MemoryAccounting=true
TasksAccounting=true
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadOnlyPaths=$SBM_ETC
ReadWritePaths=$SBM_VAR/cloudflared-home

[Install]
WantedBy=multi-user.target
EOF_UNIT
      fi
      chmod 0644 "$unit"
      ;;
    openrc)
      unit="$SBM_OPENRC_DIR/$(service_native_name "$SBM_TUNNEL_SERVICE")"
      mkdir -p "$SBM_OPENRC_DIR"
      dependency='after firewall'
      start_post=''
      if [[ "$mode" == fixed ]]; then
        write_openrc_supervised_service \
          "$unit" 'sb-manager Cloudflare Tunnel' 'sb-manager Cloudflare fixed Tunnel' \
          "$SBM_CLOUDFLARED_BIN" "tunnel --no-autoupdate --edge-ip-version auto --protocol http2 run --token-file $SBM_TUNNEL_TOKEN_FILE" \
          "$SBM_SERVICE_USER" "$SBM_TUNNEL_LOG" "$SBM_TUNNEL_ERROR_LOG" "$dependency" '' "$SBM_VAR/cloudflared-home"
      else
        dependency="need $(service_native_name "$SBM_SERVICE")"
        start_post=$(cat <<EOF_POST

start_post() {
  (
    sleep 4
    "$SBM_BIN_DIR/sb" tunnel refresh-auto >/dev/null 2>&1 || true
  ) &
}
EOF_POST
)
        write_openrc_supervised_service \
          "$unit" 'sb-manager Cloudflare Quick Tunnel' 'sb-manager Cloudflare Quick Tunnel' \
          "$SBM_CLOUDFLARED_BIN" "tunnel --no-autoupdate --edge-ip-version auto --protocol http2 $(tunnel_origin_quick_args "$port")" \
          "$SBM_SERVICE_USER" "$SBM_TUNNEL_LOG" "$SBM_TUNNEL_ERROR_LOG" "$dependency" "$start_post" "$SBM_VAR/cloudflared-home"
      fi
      ;;
    *) die "未知服务后端：$backend" ;;
  esac
}

_tunnel_update_state() {
  local mode=$1 id=$2 domain=${3:-} address=${4:-} candidate
  candidate=$(state_candidate)
  # A node with .cloudflare (xm: VLESS behind Cloudflare) keeps the hostname
  # in its ordinary domain / server_address fields.
  jq --arg mode "$mode" --arg id "$id" --arg domain "$domain" --arg address "$address" '
    .tunnel.mode=$mode | .tunnel.node_id=$id | del(.tunnel.auto) |
    .tunnel.domain=(if $domain=="" then null else $domain end) |
    .tunnel.client_address=(if $address=="" then null else $address end) |
    (.nodes[]|select(.id==$id)) |= (
      if (.protocol|endswith("-cf")) then .domain=$domain | .client_address=(if $address=="" then $domain else $address end)
      else .domain=$domain | .server_address=(if $address=="" then $domain else $address end) | .server_address_source="manual" end)
  ' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" "tunnel-$mode"; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
}

tunnel_extract_domain() {
  local output=''
  case "$(init_system 2>/dev/null || true)" in
    systemd)
      local -a journal_args=()
      mapfile -t journal_args < <(maintenance_journal_args)
      output=$(journalctl "${journal_args[@]}" -u "$SBM_TUNNEL_SERVICE" --since '-24 hours' --no-pager 2>/dev/null || true)
      ;;
    openrc)
      output=$(cat "$SBM_TUNNEL_LOG" "$SBM_TUNNEL_ERROR_LOG" 2>/dev/null || true)
      ;;
    *) return 1 ;;
  esac
  grep -Eo 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' <<<"$output" | tail -n1 | sed 's#https://##'
}

tunnel_start_enabled() {
  service_reload_manager
  service_enable "$SBM_TUNNEL_SERVICE" || true
  service_restart "$SBM_TUNNEL_SERVICE"
  service_wait_active "$SBM_TUNNEL_SERVICE" 30 2 || { service_failure_report "$SBM_TUNNEL_SERVICE"; return 1; }
}

tunnel_token_write() {
  local tmp
  tmp=$(mktemp "$SBM_SECRETS/.cloudflared-token.XXXXXX") || return 1
  if ! { printf '%s\n' "$1" >"$tmp" && chmod 0640 "$tmp" && set_group_if_exists "$SBM_SERVICE_USER" "$tmp" && mv "$tmp" "$SBM_TUNNEL_TOKEN_FILE"; }; then
    rm -f "$tmp"; return 1
  fi
}

_tunnel_setup_fixed() {
  local id=$1 domain=$2 token=${3:-} address=${4:-} node port
  cloudflared_require
  node=$(require_vmess_node "$id") || return 1; port=$(jq -r '.port' <<<"$node")
  validate_domain "$domain" || die "无效 Tunnel 域名：$domain"
  [[ -n "$token" ]] || prompt_secret token 'Cloudflare Tunnel Token'
  [[ -n "$token" ]] || die 'Tunnel Token 不能为空。'
  [[ -n "$address" ]] || address=$domain
  tunnel_token_write "$token" || return 1
  quick_refresh_disable
  _tunnel_update_state fixed "$id" "$domain" "$address" || return 1
  write_tunnel_unit fixed "$id" || return 1
  if [[ "$SBM_SKIP_INIT" != 1 ]]; then tunnel_start_enabled || die 'cloudflared 未能启动。'; fi
  log_ok '固定 Tunnel 服务已启动。'
  printf '\n请在 Cloudflare Tunnel 控制台配置 Published application：\n'
  printf '  Hostname    : %s\n' "$domain"
  printf '  Service URL : %s\n' "$(tunnel_origin_url "$port")"
  if tunnel_origin_h2 "$port"; then printf '  并在该应用的 TLS 设置里打开 No TLS Verify 和 HTTP2 connection。\n'; fi
}
tunnel_setup_fixed() { tunnel_replace tunnel-fixed _tunnel_setup_fixed "$@"; }

# The tunnel and the CNAME that "tunnel auto" made are recorded in
# .tunnel.auto and removed again when the tunnel is replaced or stopped.
tunnel_auto_saved() {
  jq -c '(.tunnel.domain // "") as $domain | .tunnel.auto // empty | . + {domain:$domain}' "$SBM_STATE" 2>/dev/null || true
}

# tunnel_replace REASON FUNCTION …: what Cloudflare still has of the old tunnel
# goes only after the change is complete. When it fails, what it had already
# made there is taken back, so the old tunnel works as before.
tunnel_replace() {
  local old rc=0
  tunnel_auto_abandon
  old=$(tunnel_auto_saved)
  with_state_transaction "$@" || rc=$?
  if (( rc == 0 )); then rm -f "$SBM_TUNNEL_PENDING"; tunnel_auto_cleanup "$old"
  else tunnel_auto_abandon; fi
  return "$rc"
}

# Takes back a tunnel whose setup did not finish, also one cut off by a crash.
tunnel_auto_abandon() {
  local pending account zone tunnel_id domain record target
  [[ -s "$SBM_TUNNEL_PENDING" ]] || return 0
  pending=$(cat "$SBM_TUNNEL_PENDING"); rm -f "$SBM_TUNNEL_PENDING"
  IFS=$'\t' read -r account zone tunnel_id domain record target < <(jq -r '[.account,.zone,.tunnel_id,.domain,(.record // "-"),(.target // "-")]|@tsv' <<<"$pending") || return 0
  [[ "$tunnel_id" != "$(jq -r '.tunnel.auto.tunnel_id // ""' "$SBM_STATE")" ]] || return 0
  ( cert_load_cloudflare_env || exit 1
    rc=0
    if [[ "$record" != - ]]; then _tunnel_auto_cname PUT "zones/$zone/dns_records/$record" "$domain" "$target" || rc=1; fi
    _tunnel_auto_remote_delete "$account" "$zone" "$tunnel_id" "$domain" && (( rc == 0 )) ) ||
    log_warn "没能完全撤销 Cloudflare 上的新隧道 $tunnel_id；请在控制台检查它和 $domain 的 DNS 记录。"
}

# Failures only warn: the local change must not depend on Cloudflare.
tunnel_auto_cleanup() {
  local auto=$1 account zone tunnel_id domain
  [[ -n "$auto" ]] || return 0
  IFS=$'\t' read -r account zone tunnel_id domain < <(jq -r '[.account,.zone,.tunnel_id,.domain]|@tsv' <<<"$auto")
  [[ "$tunnel_id" != "$(jq -r '.tunnel.auto.tunnel_id // ""' "$SBM_STATE")" ]] || return 0
  [[ "$account" =~ ^[a-fA-F0-9]{32}$ && "$zone" =~ ^[a-fA-F0-9]{32}$ && "$tunnel_id" =~ ^[a-fA-F0-9-]{36}$ ]] || return 0
  [[ -s "$SBM_CF_DNS_ENV" ]] || { log_warn "没有 Cloudflare API Token，隧道 $tunnel_id 和它的 DNS 记录请在 Cloudflare 控制台删除。"; return 0; }
  ( cert_load_cloudflare_env && _tunnel_auto_remote_delete "$account" "$zone" "$tunnel_id" "$domain" ) ||
    log_warn "未能删除 Cloudflare 上的隧道 $tunnel_id，请在控制台手动删除。"
}

_tunnel_auto_remote_delete() {
  local account=$1 zone=$2 tunnel_id=$3 domain=$4 id rc=0
  if [[ -n "$domain" ]]; then
    while IFS= read -r id; do
      [[ "$id" =~ ^[a-fA-F0-9]{32}$ ]] || continue
      if cloudflare_dns_api DELETE "zones/$zone/dns_records/$id" >/dev/null 2>&1; then log_info "已删除 DNS：$domain CNAME"; else rc=1; fi
    done < <(cloudflare_dns_records "$zone" "$domain" 2>/dev/null | jq -r --arg target "$tunnel_id.cfargotunnel.com" \
      '.[] | select(.type=="CNAME" and .content==$target and ((.comment // "")|startswith("sb-manager:"))) | .id')
  fi
  # A tunnel with live connections cannot be deleted.
  cloudflare_dns_api DELETE "accounts/$account/cfd_tunnel/$tunnel_id/connections" >/dev/null 2>&1 || true
  if cloudflare_dns_api DELETE "accounts/$account/cfd_tunnel/$tunnel_id" >/dev/null 2>&1; then log_info "已删除 Cloudflare 隧道：$tunnel_id"; else rc=1; fi
  return "$rc"
}

# One command instead of the Zero Trust console: create the tunnel, route the
# hostname to this node and add the proxied CNAME with the saved API token.
_tunnel_setup_auto() {
  local id=$1 domain=$2 address=${3:-} node port zone account response tunnel_id token records record payload candidate
  # One-step setup: fetch cloudflared when this machine has none yet.
  [[ -x "$SBM_CLOUDFLARED_BIN" ]] || { log_info '正在安装 cloudflared…'; _cloudflared_install || die 'cloudflared 安装失败。'; }
  cloudflared_require
  node=$(require_vmess_node "$id") || return 1; port=$(jq -r '.port' <<<"$node")
  validate_domain "$domain" || die "无效 Tunnel 域名：$domain"
  [[ -n "$address" ]] || address=$domain
  [[ -s "$SBM_CF_DNS_ENV" ]] || die '先保存 Cloudflare API Token：sb cert setup-cloudflare（权限：区域 DNS 编辑 + 账户 Cloudflare Tunnel 编辑）。'
  cert_load_cloudflare_env
  zone=$(cloudflare_dns_zone "$domain") || die "无法在 Cloudflare 找到 $domain 所在的区域。"
  response=$(cloudflare_dns_api GET "zones/$zone") || die '无法读取 Cloudflare 区域信息。'
  account=$(jq -r '.result.account.id // ""' <<<"$response")
  [[ "$account" =~ ^[a-fA-F0-9]{32}$ ]] || die '无法确定 Cloudflare 账户。'
  records=$(cloudflare_dns_records "$zone" "$domain") || die "无法读取 $domain 的 DNS 记录。"
  # Only a CNAME left by an earlier run on this machine may be replaced.
  jq -e --arg old "$(jq -r '.tunnel.auto.tunnel_id // "-"' "$SBM_STATE").cfargotunnel.com" \
    'all(.[]; .type=="CNAME" and .content==$old and ((.comment // "")|startswith("sb-manager:")))' <<<"$records" >/dev/null ||
    die "$domain 已有 DNS 记录；请换一个子域名，或先在 Cloudflare 删除原记录。"
  # Kept until the new tunnel is complete; the record then just points elsewhere.
  record=$(jq -r '.[0].id // ""' <<<"$records")
  payload=$(jq -cn --arg name "sb-manager-$(hostname 2>/dev/null || echo host)-$id-$(random_hex 4)" '{name:$name,config_src:"cloudflare"}')
  response=$(cloudflare_dns_api POST "accounts/$account/cfd_tunnel" "$payload" 2>/dev/null) ||
    die '创建隧道失败。API Token 需要再加一项权限：账户 → Cloudflare Tunnel → 编辑。'
  tunnel_id=$(jq -r '.result.id // ""' <<<"$response"); token=$(jq -r '.result.token // ""' <<<"$response")
  [[ "$tunnel_id" =~ ^[a-fA-F0-9-]{36}$ ]] || die 'Cloudflare 没有返回隧道 ID。'
  (umask 077; jq -cn --arg account "$account" --arg zone "$zone" --arg tunnel "$tunnel_id" --arg domain "$domain" --arg record "$record" \
    --arg target "$(jq -r '.[0].content // ""' <<<"$records")" \
    '{account:$account,zone:$zone,tunnel_id:$tunnel,domain:$domain} + (if $record=="" then {} else {record:$record,target:$target} end)' >"$SBM_TUNNEL_PENDING") || return 1
  _tunnel_auto_finish "$account" "$zone" "$tunnel_id" "$domain" "$port" "$token" "$record" || die '隧道配置未完成，正在撤销。'
  quick_refresh_disable
  _tunnel_update_state fixed "$id" "$domain" "$address" || return 1
  candidate=$(state_candidate)
  jq --arg account "$account" --arg zone "$zone" --arg tunnel "$tunnel_id" \
    '.tunnel.auto={account:$account,zone:$zone,tunnel_id:$tunnel}' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" tunnel-auto; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
  write_tunnel_unit fixed "$id" || return 1
  if [[ "$SBM_SKIP_INIT" != 1 ]] && ! tunnel_start_enabled; then die 'cloudflared 未能启动，正在撤销。'; fi
  log_ok "隧道已就绪：$domain → 本机节点 $id（DNS 生效通常在一分钟内）。"
}
tunnel_setup_auto() { tunnel_replace tunnel-auto _tunnel_setup_auto "$@"; }

# From nothing to a working node in one step: a preset node plus its tunnel.
# The presets belong to the core (tunnel_presets_json / tunnel_preset_args).
tunnel_new() {
  local preset=${1:-} domain=${2:-} name='' address='' id current
  local -a args=()
  (( $# >= 2 )) || usage_die '用法：sb tunnel new <PRESET> <DOMAIN> [--name NAME] [--address CLIENT_ADDRESS]'
  shift 2
  while (( $# )); do
    case "$1" in
      --name) name=${2:?缺少名称}; shift 2;;
      --address) address=${2:?缺少地址}; shift 2;;
      *) usage_die "未知参数：$1";;
    esac
  done
  mapfile -t args < <(tunnel_preset_args "$preset")
  (( ${#args[@]} )) || usage_die "未知预设：$preset。可用：$(tunnel_presets_json | jq -r 'map(.id)|join("、")')"
  domain=${domain%.}; domain=${domain,,}
  validate_domain "$domain" || die "无效 Tunnel 域名：$domain"
  [[ -s "$SBM_CF_DNS_ENV" ]] || die '先保存 Cloudflare API Token：sb cert setup-cloudflare（权限：区域 DNS 编辑 + 账户 Cloudflare Tunnel 编辑）。'
  current=$(jq -r 'if (.tunnel.mode // "none")=="none" then "" else (.tunnel.node_id // .tunnel.mode) end' "$SBM_STATE")
  [[ -z "$current" ]] || die "这台机器的隧道正在给 $current 用，一条隧道只带一个节点；先执行 sb tunnel stop 再新建。"
  id="cf-$(random_hex 3)"
  [[ -z "$name" ]] || args+=(--name "$name")
  node_add "${args[@]}" --id "$id"
  # The tunnel step exits on failure; keep that inside a subshell so the
  # node added a moment ago can be taken back.
  if ! ( tunnel_setup_auto "$id" "$domain" "$address" ); then
    ( node_delete "$id" ) >/dev/null 2>&1 || log_warn "节点 $id 未能自动撤销，请手动删除。"
    die '隧道没有建成，刚添加的节点已撤销。'
  fi
  node_share "$id" 0 || true
}

# Tells Cloudflare where the tunnel's hostname goes on this machine.
_tunnel_auto_route() {
  local account=$1 tunnel_id=$2 domain=$3 port=$4 payload
  payload=$(jq -cn --arg host "$domain" --arg service "$(tunnel_origin_url "$port")" --argjson h2 "$(tunnel_origin_h2 "$port" && echo true || echo false)" \
    '{config:{ingress:[({hostname:$host,service:$service} + (if $h2 then {originRequest:{noTLSVerify:true,http2Origin:true}} else {} end)),{service:"http_status:404"}]}}') || return 1
  cloudflare_dns_api PUT "accounts/$account/cfd_tunnel/$tunnel_id/configurations" "$payload" >/dev/null
}

# Where the tunnel reaches node ID now; empty when no tunnel points at it.
# For a managed tunnel, whose routes name ports and not nodes: "route PORT".
# An edit asks before and hands the answer to tunnel_follow_node afterwards.
tunnel_node_origin() {
  local port
  port=$(jq -r --arg id "$1" 'select((.tunnel.mode // "none")=="fixed" or .tunnel.mode=="quick") | select(.tunnel.node_id==$id)
    | .nodes[] | select(.id==$id) | .port' "$SBM_STATE") || return 0
  if [[ -n "$port" ]]; then tunnel_origin_url "$port"; return 0; fi
  port=$(jq -r --arg id "$1" 'select(.tunnel.mode=="managed") | (.nodes[] | select(.id==$id) | .port|tostring) as $port
    | select(any(.tunnel.routes[]?; .service|endswith(":"+$port))) | $port' "$SBM_STATE") || return 0
  [[ -z "$port" ]] || ! ( require_vmess_node "$1" ) >/dev/null 2>&1 || printf 'route %s\n' "$port"
}

_tunnel_routes_follow() {
  local id=$1 old=$2 port candidate
  port=$(jq -r --arg id "$id" '.nodes[]|select(.id==$id)|.port' "$SBM_STATE")
  [[ "$port" != "$old" ]] || return 0
  candidate=$(state_candidate) || return 1
  jq --arg old ":$old" --arg port ":$port" '(.tunnel.routes[] | select(.service|endswith($old)) | .service) |= (.[:-($old|length)] + $port)' "$SBM_STATE" >"$candidate" || { rm -f "$candidate"; return 1; }
  if ! tunnel_routes_validate "$candidate" || ! apply_candidate_state "$candidate" tunnel-route-follow; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
  tunnel_reconcile 1 || return 1
  log_ok "隧道路由已跟上：本机端口 $old → $port"
}

# tunnel_follow_node ID BEFORE: after an edit of the node its tunnel leads to
# the new port and way of speaking (HTTP, or HTTPS with HTTP/2). Runs inside
# the edit's transaction: when Cloudflare cannot be told, the edit is undone.
tunnel_follow_node() {
  local id=$1 before=$2 now mode domain account zone tunnel_id old i
  [[ -n "$before" ]] || return 0
  if [[ "$before" == 'route '* ]]; then _tunnel_routes_follow "$id" "${before#route }"; return $?; fi
  now=$(tunnel_node_origin "$id")
  [[ -n "$now" && "$now" != "$before" ]] || return 0
  IFS=$'\t' read -r mode domain account zone tunnel_id < <(jq -r '.tunnel | [.mode, (.domain // "-"), (.auto.account // "-"), (.auto.zone // "-"), (.auto.tunnel_id // "-")] | @tsv' "$SBM_STATE")
  if [[ "$mode" == quick ]]; then
    write_tunnel_unit quick "$id" || return 1
    [[ "$SBM_SKIP_INIT" != 1 ]] || return 0
    tunnel_start_enabled || { log_error 'Quick Tunnel 未能按新设置启动，节点修改已撤回。'; return 1; }
    old=$domain
    for ((i=0; i<30; i++)); do
      domain=$(tunnel_extract_domain || true)
      [[ -z "$domain" || "$domain" == "$old" ]] || break
      sleep 1
    done
    if [[ -n "$domain" && "$domain" != "$old" ]]; then
      _tunnel_update_state quick "$id" "$domain" "$domain" || return 1
      log_ok "临时隧道已跟上，新域名：$domain"
    else log_warn '临时隧道的新域名还没有出现，稍后会自动更新。'; fi
    return 0
  fi
  if [[ ! "$account" =~ ^[a-fA-F0-9]{32}$ || ! "$tunnel_id" =~ ^[a-fA-F0-9-]{36}$ ]]; then
    log_warn "隧道 $domain 是手工建的：请在 Cloudflare 把 Service URL 改为 $now$([[ "$now" != https:* ]] || printf '，并打开 No TLS Verify 和 HTTP2 connection')，否则节点连不上。"
    return 0
  fi
  [[ -s "$SBM_CF_DNS_ENV" ]] || { log_error "节点的隧道需要一起更新，但没有保存 Cloudflare API Token；节点修改已撤回。先执行 sb cert setup-cloudflare。"; return 1; }
  cert_load_cloudflare_env
  _tunnel_auto_route "$account" "$tunnel_id" "$domain" "$(jq -r --arg id "$id" '.nodes[]|select(.id==$id)|.port' "$SBM_STATE")" ||
    { log_error 'Cloudflare 隧道更新失败，节点修改已撤回。API Token 需要权限：账户 → Cloudflare Tunnel → 编辑。'; return 1; }
  log_ok "隧道已跟上：$domain → $now"
}

# _tunnel_auto_cname METHOD ENDPOINT DOMAIN TARGET
_tunnel_auto_cname() {
  local payload
  payload=$(jq -cn --arg name "$3" --arg content "$4" \
    '{type:"CNAME",name:$name,content:$content,ttl:1,proxied:true,comment:"sb-manager:tunnel"}') || return 1
  cloudflare_dns_api "$1" "$2" "$payload" >/dev/null
}

# RECORD is the CNAME of the tunnel being replaced; without one it is created.
_tunnel_auto_finish() {
  local account=$1 zone=$2 tunnel_id=$3 domain=$4 port=$5 token=$6 record=${7:-} response
  if [[ -z "$token" ]]; then
    response=$(cloudflare_dns_api GET "accounts/$account/cfd_tunnel/$tunnel_id/token") || return 1
    token=$(jq -r '.result // "" | strings' <<<"$response")
  fi
  [[ "$token" =~ ^[A-Za-z0-9_=+/-]{20,}$ ]] || { log_error 'Cloudflare 没有返回隧道令牌。'; return 1; }
  _tunnel_auto_route "$account" "$tunnel_id" "$domain" "$port" || return 1
  if [[ -n "$record" ]]; then _tunnel_auto_cname PUT "zones/$zone/dns_records/$record" "$domain" "$tunnel_id.cfargotunnel.com" || return 1
  else _tunnel_auto_cname POST "zones/$zone/dns_records" "$domain" "$tunnel_id.cfargotunnel.com" || return 1; fi
  tunnel_token_write "$token"
}

_tunnel_setup_quick() {
  local id=$1 domain='' i
  # One-step setup: fetch cloudflared when this machine has none yet.
  [[ -x "$SBM_CLOUDFLARED_BIN" ]] || { log_info '正在安装 cloudflared…'; _cloudflared_install || die 'cloudflared 安装失败。'; }
  cloudflared_require
  require_vmess_node "$id" >/dev/null || return 1
  _tunnel_update_state quick "$id" '' '' || return 1
  write_tunnel_unit quick "$id" || return 1
  write_quick_refresh_schedule
  if [[ "$SBM_SKIP_INIT" != 1 ]]; then
    tunnel_start_enabled || die 'Quick Tunnel 未能启动。'
    if [[ $(init_system) == systemd ]]; then
      systemctl enable "$SBM_QUICK_REFRESH_TIMER" >/dev/null
      systemctl restart "$SBM_QUICK_REFRESH_TIMER"
    fi
    for ((i=0; i<30; i++)); do
      domain=$(tunnel_extract_domain || true)
      [[ -n "$domain" ]] && break
      sleep 1
    done
    if [[ -n "$domain" ]]; then
      _tunnel_update_state quick "$id" "$domain" "$domain" || return 1
      log_ok "Quick Tunnel：$domain"
    else
      log_warn '尚未从日志中取得 trycloudflare.com 域名；运行 sb tunnel refresh。'
    fi
  fi
}
tunnel_setup_quick() { tunnel_replace tunnel-quick _tunnel_setup_quick "$@"; }

_tunnel_refresh_quick() {
  local mode id domain
  mode=$(jq -r '.tunnel.mode' "$SBM_STATE"); [[ "$mode" == quick ]] || die '当前不是 Quick Tunnel。'
  id=$(jq -r '.tunnel.node_id' "$SBM_STATE")
  domain=$(tunnel_extract_domain || true)
  [[ -n "$domain" ]] || die 'cloudflared 日志中未找到 Quick Tunnel 域名。'
  _tunnel_update_state quick "$id" "$domain" "$domain" || return 1
  log_ok "已刷新 Quick Tunnel 域名：$domain"
}
tunnel_refresh_quick() { with_state_transaction tunnel-refresh _tunnel_refresh_quick; }

_tunnel_refresh_auto() {
  [[ $(jq -r '.tunnel.mode' "$SBM_STATE") == quick ]] || return 0
  local id domain current
  id=$(jq -r '.tunnel.node_id // ""' "$SBM_STATE"); [[ -n "$id" ]] || return 0
  domain=$(tunnel_extract_domain || true)
  [[ -n "$domain" ]] || { log_warn 'Quick Tunnel 域名尚未出现在日志中。'; return 0; }
  current=$(jq -r '.tunnel.domain // ""' "$SBM_STATE")
  [[ "$current" == "$domain" ]] || _tunnel_update_state quick "$id" "$domain" "$domain"
}
tunnel_refresh_auto() { with_lock _tunnel_refresh_auto; }

_tunnel_stop() {
  local candidate
  if [[ "$SBM_SKIP_INIT" != 1 ]]; then
    service_disable "$SBM_TUNNEL_SERVICE"
    service_stop "$SBM_TUNNEL_SERVICE"
    if [[ $(init_system) == systemd ]]; then systemctl disable --now "$SBM_QUICK_REFRESH_TIMER" >/dev/null 2>&1 || true; fi
  fi
  rm -f \
    "$SBM_SYSTEMD_DIR/$SBM_TUNNEL_SERVICE" \
    "$SBM_SYSTEMD_DIR/$SBM_QUICK_REFRESH_SERVICE" \
    "$SBM_SYSTEMD_DIR/$SBM_QUICK_REFRESH_TIMER" \
    "$SBM_OPENRC_DIR/$(service_native_name "$SBM_TUNNEL_SERVICE")" \
    "$SBM_QUICK_REFRESH_PERIODIC"
  service_reload_manager || true
  candidate=$(state_candidate)
  jq '
    . as $root |
    if .tunnel.mode=="quick" and .tunnel.node_id!=null then
      (.tunnel.node_id) as $id |
      (.nodes[]|select(.id==$id)) |= (.domain="" | if (.protocol|endswith("-cf")) then .client_address="" else .server_address="" end)
    else . end |
    .tunnel={mode:"none",node_id:null,domain:null,client_address:null,protocol:"http2"}
  ' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" tunnel-stop; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
  log_ok 'Cloudflare Tunnel 已停止；节点本身仍保留。'
}
tunnel_stop() { tunnel_replace tunnel-stop _tunnel_stop; }

_tunnel_set_token() {
  local token=${1:-}
  [[ $(jq -r '.tunnel.mode' "$SBM_STATE") == fixed ]] || die '当前不是固定 Tunnel。'
  [[ -n "$token" ]] || prompt_secret token '新的 Cloudflare Tunnel Token'
  [[ -n "$token" ]] || die 'Token 不能为空。'
  tunnel_token_write "$token" || return 1
  if [[ "$SBM_SKIP_INIT" != 1 ]] && service_exists "$SBM_TUNNEL_SERVICE"; then
    tunnel_start_enabled || { log_error 'cloudflared 用新 Token 启动失败，已换回原来的。'; return 1; }
  fi
  log_ok 'Tunnel Token 已更换。'
}
tunnel_set_token() { with_state_transaction tunnel-token _tunnel_set_token "$@"; }

# The tunnel as it runs now: what it was started from, and which process it is.
tunnel_running_mark() {
  [[ "$SBM_SKIP_INIT" != 1 && $(jq -r '.tunnel.mode // "none"' "$SBM_STATE") != none ]] || return 0
  service_active "$SBM_TUNNEL_SERVICE" || return 0
  local instance
  instance=$(service_instance "$SBM_TUNNEL_SERVICE") && [[ -n "$instance" ]] || return 0
  printf '%s|%s\n' "$instance" "$(tunnel_inputs_sum)"
}

# MARK is the tunnel_running_mark from before the failed operation: a tunnel
# that operation did not restart keeps its connections.
tunnel_reconcile_after_rollback() {
  local mark=${1:-} mode running=''
  [[ "$SBM_SKIP_INIT" == 1 ]] && return 0
  mode=$(jq -r '.tunnel.mode // "none"' "$SBM_STATE")
  if [[ "$mode" == none ]]; then
    if [[ "$SBM_SKIP_INIT" != 1 ]]; then
      service_disable "$SBM_TUNNEL_SERVICE"
      service_stop "$SBM_TUNNEL_SERVICE"
    fi
    quick_refresh_disable
    rm -f "$SBM_SYSTEMD_DIR/$SBM_TUNNEL_SERVICE" "$SBM_OPENRC_DIR/$(service_native_name "$SBM_TUNNEL_SERVICE")"
    service_reload_manager || true
  else
    [[ -z "$mark" || "${mark%%|*}" != "$(service_instance "$SBM_TUNNEL_SERVICE")" ]] || running=${mark##*|}
    tunnel_reconcile 1 "$running"
  fi
}

tunnel_inputs_sum() {
  service_inputs_sum "$SBM_TUNNEL_SERVICE" "$SBM_CLOUDFLARED_BIN" "$SBM_TUNNEL_TOKEN_FILE" "$SBM_TUNNEL_INGRESS" "$SBM_TUNNEL_CREDENTIALS"
}

# RUNNING is the tunnel_inputs_sum of the running tunnel; when nothing changed
# since, it is left alone.
tunnel_reconcile() {
  local start=${1:-1} running=${2:-} mode id
  mode=$(jq -r '.tunnel.mode // "none"' "$SBM_STATE")
  id=$(jq -r '.tunnel.node_id // ""' "$SBM_STATE")
  case "$mode" in
    none) return 0 ;;
    managed) quick_refresh_disable; write_managed_tunnel_unit || return 1 ;;
    fixed)
      [[ -x "$SBM_CLOUDFLARED_BIN" ]] || { log_warn 'Cloudflare Tunnel 已配置，但 cloudflared 尚未安装；运行 sb cloudflared install。'; return 1; }
      [[ -n "$id" ]] || { log_warn '固定 Tunnel 状态缺少节点 ID。'; return 1; }
      [[ -s "$SBM_TUNNEL_TOKEN_FILE" ]] || { log_warn '固定 Tunnel Token 文件缺失，未启动 Tunnel。'; return 1; }
      quick_refresh_disable
      write_tunnel_unit fixed "$id"
      ;;
    quick)
      [[ -x "$SBM_CLOUDFLARED_BIN" ]] || { log_warn 'Quick Tunnel 已配置，但 cloudflared 尚未安装；运行 sb cloudflared install。'; return 1; }
      [[ -n "$id" ]] || { log_warn 'Quick Tunnel 状态缺少节点 ID。'; return 1; }
      write_tunnel_unit quick "$id"
      write_quick_refresh_schedule
      ;;
    *) log_warn "未知 Tunnel 模式：$mode"; return 1 ;;
  esac
  [[ "$SBM_SKIP_INIT" == 1 ]] && return 0
  service_reload_manager
  if [[ "$start" == 1 ]]; then
    if [[ -z "$running" || "$running" != "$(tunnel_inputs_sum)" ]] || ! service_active "$SBM_TUNNEL_SERVICE"; then tunnel_start_enabled; fi
    if [[ "$mode" == quick && $(init_system) == systemd ]]; then
      systemctl enable "$SBM_QUICK_REFRESH_TIMER" >/dev/null
      systemctl restart "$SBM_QUICK_REFRESH_TIMER"
    fi
  fi
}

tunnel_status() {
  local json=${1:-0}
  if [[ "$json" == 1 ]]; then
    local state='off'
    if [[ $(jq -r '.tunnel.mode' "$SBM_STATE") != none ]]; then
      if [[ "$SBM_SKIP_INIT" == 1 ]]; then state=unmanaged; elif service_active "$SBM_TUNNEL_SERVICE"; then state=running; else state=stopped; fi
    fi
    jq --arg state "$state" '.tunnel + {preferred:(.cf_panel // .cf_preferred // "关闭"),service_state:$state}' "$SBM_STATE"
    return $?
  fi
  printf '模式：%s\n节点：%s\n域名：%s\n客户端地址：%s\n' \
    "$(jq -r '.tunnel.mode' "$SBM_STATE")" "$(jq -r '.tunnel.node_id // "-"' "$SBM_STATE")" \
    "$(jq -r '.tunnel.domain // "-"' "$SBM_STATE")" "$(jq -r '.tunnel.client_address // "-"' "$SBM_STATE")"
  if [[ "$SBM_SKIP_INIT" != 1 ]] && service_exists "$SBM_TUNNEL_SERVICE"; then service_status_text "$SBM_TUNNEL_SERVICE" || true; fi
}

# Resolve only at export time. Explicit client addresses always win.
tunnel_client_address() {
  local domain=$1 address=$2 preferred=''
  if [[ -n "$domain" && ( -z "$address" || "$address" == "$domain" ) ]]; then
    preferred=$(jq -r '.cf_panel // .cf_preferred // ""' "$SBM_STATE") || return 1
    address=${preferred:-$domain}
  fi
  printf '%s' "$address"
}

_tunnel_preferred() (
  local address=$1 candidate key=cf_preferred
  if [[ ${2:-} == --panel ]]; then key=cf_panel; fi
  if [[ "$address" == off ]]; then address=''
  elif ! validate_ipv4 "$address" && ! validate_domain "$address"; then
    die '请填写优选域名、IPv4 或 off。'
  fi
  # Client-only metadata. Commit on the state filesystem without restarting services.
  candidate=$(mktemp "$SBM_STATE.cf.XXXXXX") || return 1
  trap 'rm -f -- "$candidate"' EXIT
  jq --arg k "$key" --arg a "$address" 'if $a=="" then del(.[$k]) else .[$k]=$a end' "$SBM_STATE" >"$candidate" &&
    state_validate "$candidate" && state_update_timestamp "$candidate" &&
    chmod 600 "$candidate" && mv -f "$candidate" "$SBM_STATE"
)
tunnel_preferred() { with_state_transaction tunnel-preferred _tunnel_preferred "$@"; }

# Apply the public endpoint only to the final client copy, after transport
# overrides and native profile validation. Never cache it as an origin.
tunnel_export_outbound() {
  local node=$1 outbound=$2
  jq -c --slurpfile state "$SBM_STATE" --argjson n "$node" '
    $state[0] as $s | ($s.cf_panel // $s.cf_preferred // "") as $ip |
    if $ip=="" or ($n.protocol|IN("vless","vmess")|not) or $n.security=="reality" then .
    else
      (.streamSettings!=null) as $xr |
      (.streamSettings.network // .transport.type // "") as $net |
      (.streamSettings[$net+"Settings"] // .transport // {}) as $tr |
      (($tr.host // $tr.headers.Host // "") | if type=="array" then .[0] else . end) as $host |
      (if ($n.domain // "")!="" then $n.domain elif ($host // "")!="" then $host else $n.server_address end) as $d |
      ($tr.path // "/" | tostring | split("?")[0] // "/") as $path |
      ($n.server_address // "") as $addr |
      (.settings.vnext[0].address // .settings.address // .server // "") as $effective |
      ($s.tunnel // {}) as $t |
      def bound:
        if $t.mode=="managed" then
          # cloudflared uses the first matching ingress rule.
          (first($t.routes[]? | select(.hostname==$d) |
            select(.path=="" or (.path as $re | $path | test($re)))) // {}) as $r |
          (if $n.security=="tls" then "https" else "http" end) as $scheme |
          any(("127.0.0.1","localhost","[::1]"); $r.service==($scheme+"://"+.+":"+($n.port|tostring)))
        else ($t.mode|IN("fixed","quick")) and $t.node_id==$n.id and $t.domain==$d end;
      if ($n.cloudflare==true and ($n.domain // "")=="") or ($net|IN("ws","httpupgrade","xhttp")|not) or ($d // "")=="" or
         ($host!="" and $host!=$d) or
         ($addr!="" and $addr!=$d and $n.server_address_source!="auto") or
         ($effective!="" and $effective!=$d and $effective!=$addr) or
         (.tls.reality.enabled==true or .streamSettings.security=="reality") then .
      elif $n.cloudflare!=true and ((try bound catch false)|not) then .
      elif $xr then
        (if .settings.vnext!=null then .settings.vnext[0] else .settings end) as $endpoint |
        if $endpoint.address==null then . else
          (if .settings.vnext!=null then .settings.vnext[0] |= (.address=$ip | .port=443)
           else .settings |= (.address=$ip | .port=443) end) |
          if $n.cloudflare==true then . else
            .streamSettings.security="tls" |
            .streamSettings.tlsSettings.serverName=$d |
            .streamSettings[$net+"Settings"].host=$d |
            if $net=="xhttp" and (.streamSettings.xhttpSettings.mode // "auto")=="auto"
            then .streamSettings.xhttpSettings.mode="packet-up" else . end
          end
        end
      else
        .server=$ip | .server_port=443 | .tls.enabled=true | .tls.server_name=$d |
        if $net=="ws" then .transport.headers.Host=$d else .transport.host=$d end
      end
    end' <<<"$outbound"
}
