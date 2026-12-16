#!/usr/bin/env bash
# shellcheck shell=bash
# Core-specific part of nginx_stream.sh (which loads this file); what is shared with
# xray-manager is in nginx_stream.sh.

nginx_stream_supported_node() {
  local node=$1 protocol network security
  protocol=$(jq -r '.protocol' <<<"$node")
  case "$protocol" in
    anytls|trojan|shadowtls) return 0 ;;
    vless)
      security=$(jq -r '.security // ""' <<<"$node")
      [[ "$security" == tls || "$security" == reality ]]
      ;;
    naive)
      network=$(jq -r '.network // "tcp"' <<<"$node")
      [[ "$network" == tcp ]]
      ;;
    *) return 1 ;;
  esac
}

nginx_stream_node_sni() {
  local node=$1 protocol
  protocol=$(jq -r '.protocol' <<<"$node")
  case "$protocol" in
    shadowtls) jq -r '.handshake_server // ""' <<<"$node" ;;
    anytls|trojan|vless|naive) jq -r '.domain // ""' <<<"$node" ;;
    *) return 1 ;;
  esac
}

nginx_stream_validate_state() {
  local state=$1 cfg enabled listen port routes route node node_id sni expected_sni backend protocol engine
  local route_count=0
  # One read of the mux settings; \x1f keeps empty fields.
  IFS=$'\x1f' read -r enabled listen port routes < <(jq -r '.nginx_stream | [(.enabled // false), (.listen // ""), (.port // 0), ((.routes // []) | tojson)] | map(tostring) | join("\u001f")' "$state" 2>/dev/null) || return 1
  engine=$(mux_backend "$state") || return 1
  case "$engine" in sing-box|nginx|caddy|nginx-site) ;; *) log_error '无效的 TCP/SNI 复用方式。'; return 1;; esac
  if [[ "$enabled" == true && "$engine" == sing-box ]]; then
    version_ge "$(core_current_version)" 1.11.0 || { log_error '内置 TCP/SNI 分流需要 sing-box 1.11 或更高版本。'; return 1; }
  fi
  [[ "$enabled" == true || "$enabled" == false ]] || { log_error 'nginx_stream.enabled 必须是布尔值。'; return 1; }
  [[ "$listen" == '::' ]] || { log_error 'TCP/SNI 当前只支持监听 ::（双栈）。'; return 1; }
  validate_port "$port" || { log_error "TCP/SNI 公网端口无效：$port"; return 1; }
  if [[ "$enabled" == true ]] && mux_reserved_port "$state" "$port"; then
    log_error "TCP/SNI 公网端口与 API、订阅、Realm 或 Sub-Store 端口冲突：$port/TCP"; return 1
  fi
  [[ $(jq -r 'type' <<<"$routes") == array ]] || { log_error 'TCP/SNI routes 必须是数组。'; return 1; }
  declare -A seen_nodes=() seen_sni=() seen_backends=()
  while IFS= read -r route; do
    [[ -n "$route" ]] || continue
    route_count=$((route_count + 1))
    node_id=$(jq -r '.node_id // ""' <<<"$route")
    sni=$(jq -r '.sni // ""' <<<"$route")
    sni=${sni,,}
    backend=$(jq -r '.backend_port // 0' <<<"$route")
    [[ -n "$node_id" && -z ${seen_nodes[$node_id]+x} ]] || { log_error "TCP/SNI 节点路由重复或缺少 node_id：$node_id"; return 1; }
    [[ -n "$sni" ]] || { log_error 'TCP/SNI 路由缺少 SNI。'; return 1; }
    validate_domain "$sni" || { log_error "SNI 必须是完整域名：$sni"; return 1; }
    validate_port "$backend" || { log_error "TCP/SNI 后端端口无效：$backend"; return 1; }
    (( backend != port )) || { log_error "TCP/SNI 后端端口不能等于公网端口：$backend"; return 1; }
    if mux_reserved_port "$state" "$backend"; then
      log_error "TCP/SNI 后端端口与 API、订阅、Realm 或 Sub-Store 端口冲突：$backend/TCP"; return 1
    fi
    [[ -z ${seen_sni[$sni]+x} ]] || { log_error "SNI 重复：$sni"; return 1; }
    [[ -z ${seen_backends[$backend]+x} ]] || { log_error "TCP/SNI 后端端口重复：$backend"; return 1; }
    node=$(jq -c --arg id "$node_id" '.nodes[]? | select(.id==$id)' "$state")
    [[ -n "$node" ]] || { log_error "TCP/SNI 路由引用了不存在的节点：$node_id"; return 1; }
    nginx_stream_supported_node "$node" || { log_error "协议不支持 TCP/SNI 复用：$(jq -r '.protocol' <<<"$node")/$node_id"; return 1; }
    if jq -e '.singbox.outbound.tls.ech.enabled==true or .singbox.inbound.tls.ech.enabled==true' <<<"$node" >/dev/null; then
      log_error "节点 $node_id 使用 ECH，无法按可见 SNI 复用。"; return 1
    fi
    expected_sni=$(nginx_stream_node_sni "$node")
    [[ "${sni,,}" == "${expected_sni,,}" ]] || { log_error "节点 $node_id 的路由 SNI 必须与协议 server_name 一致：$expected_sni"; return 1; }
    if [[ "$enabled" == true && $(jq -r '.enabled' <<<"$node") != true ]]; then
      log_error "TCP/SNI 已启用，但节点未启用：$node_id"; return 1
    fi
    seen_nodes[$node_id]=1; seen_sni[$sni]=1; seen_backends[$backend]=1
  done < <(jq -c '.[]' <<<"$routes")
  if [[ "$enabled" == true && $route_count -eq 0 ]] && ! website_mux_managed "$state"; then
    log_error 'TCP/SNI 已启用，但没有任何 SNI 路由。'; return 1
  fi
  if [[ "$enabled" == true ]]; then
    while IFS= read -r node; do
      [[ -n "$node" ]] || continue
      [[ $(jq -r '.enabled' <<<"$node") == true ]] || continue
      node_id=$(jq -r '.id' <<<"$node"); protocol=$(jq -r '.protocol' <<<"$node")
      if [[ -z ${seen_nodes[$node_id]+x} ]]; then
        case "$protocol" in
          vmess-ws-cf|vless-ws-cf|anytls|trojan|shadowtls|vless|shadowsocks|snell)
            [[ $(jq -r '.port' <<<"$node") != "$port" ]] || { log_error "节点 $node_id 占用 TCP/SNI 公网端口 ${port}/TCP。"; return 1; }
            ;;
          naive)
            [[ $(jq -r '.network' <<<"$node") != tcp || $(jq -r '.port' <<<"$node") != "$port" ]] || { log_error "节点 $node_id 占用 TCP/SNI 公网端口 ${port}/TCP。"; return 1; }
            ;;
        esac
      fi
    done < <(jq -c '.nodes[]?' "$state")
  fi
}

_nginx_stream_enable() {
  local public_port=${1:-} backend=${2:-} candidate
  if website_mux_managed; then
    [[ -z "$public_port" || "$public_port" == 443 ]] || { log_error '网站自动接入固定使用 443。'; return 1; }
    [[ -z "$backend" || "$backend" == "$(mux_backend)" ]] || { log_error '请先 sb mux detach 再切换方式。'; return 1; }
    _website_mux_setup; return $?
  fi
  case "$backend" in ''|sing-box|nginx|caddy) ;; *) usage_die '复用方式只能是 sing-box、nginx 或 caddy。';; esac
  if [[ $(jq '.nginx_stream.routes|length' "$SBM_STATE") == 0 ]]; then
    log_error '请先添加至少一条 SNI 路由：sb mux route add NODE_ID SNI。'; return 1
  fi
  candidate=$(state_candidate)
  [[ -n "$public_port" ]] || public_port=$(jq -r '.nginx_stream.port' "$SBM_STATE")
  validate_port "$public_port" || { rm -f "$candidate"; log_error "公网端口无效：$public_port"; return 1; }
  if ! jq --argjson port "$public_port" --arg backend "$backend" '
    .nginx_stream.enabled=true | .nginx_stream.port=$port
    | if $backend=="" then . else .nginx_stream.backend=$backend end
  ' "$SBM_STATE" >"$candidate"; then rm -f "$candidate"; return 1; fi
  if ! apply_candidate_state "$candidate" nginx-enable; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
  log_ok "TCP/SNI 复用已启用：$(mux_backend_label)，公网端口 $(jq -r '.nginx_stream.port' "$SBM_STATE")/TCP。"
}

nginx_stream_status() {
  local json=${1:-0} enabled port routes backend service_state service
  enabled=$(jq -r '.nginx_stream.enabled // false' "$SBM_STATE")
  port=$(jq -r '.nginx_stream.port // 443' "$SBM_STATE")
  routes=$(jq '.nginx_stream.routes|length' "$SBM_STATE")
  backend=$(init_system 2>/dev/null || true)
  service=$(mux_service)
  if [[ "$json" == 1 ]]; then
    if [[ "$enabled" != true ]]; then service_state=off
    elif [[ "$SBM_SKIP_INIT" == 1 ]]; then service_state=test
    elif service_active "$service"; then service_state=running
    else service_state=stopped; fi
    jq --arg state "$service_state" '.nginx_stream + {service_state:$state}' "$SBM_STATE"
    return $?
  fi
  printf 'TCP/SNI 复用：%s，方式：%s，公网端口：%s/TCP，路由：%s 条\n' "$([[ "$enabled" == true ]] && echo '启用' || echo '停用')" "$(mux_backend_label)" "$port" "$routes"
  if [[ $(mux_backend) == sing-box ]]; then printf '复用现有 sing-box 核心，无需额外代理进程；仅转发已登记的 TLS SNI。\n'; fi
  if website_mux_managed; then printf '网站自动接入已启用；节点变化会自动同步网站分流，后端只监听本机。\n'
  elif [[ $(mux_backend) == caddy ]]; then printf '公网由现有 Caddy 管理；节点只监听 loopback。使用 sb mux caddy 导出分流配置，变更路由后需同步并重载 Caddy。\n'; fi
  if [[ "$enabled" == true && "$SBM_SKIP_INIT" != 1 && ("$backend" == systemd || "$backend" == openrc) ]] && service_exists "$service"; then
    service_status_text "$service" || true
  fi
}
