#!/usr/bin/env bash
# shellcheck shell=bash
# Core-specific part of ui.sh (which loads this file); what is shared with
# xray-manager is in ui.sh.

# Worker return codes: back, session exit, uninstalled, reload, cancel, redraw,
# and return to the main menu (200–206).
# A fresh Bash process preserves errexit; wrapping functions in `if` or `||`
# would disable it inside the backend and could let failed actions continue.
ui_worker_allowed() {
  case "$1" in
    ui_issue_certificate|ui_routing_menu|ui_node_finish_menu|node_share|ui_add_node|ui_vless_add|ui_user_menu|ui_manage_nodes|ui_share_export_menu|ui_cert_menu|ui_tunnel_menu|ui_update_menu|ui_manager_auto_menu|ui_api_menu|ui_realm_menu|ui_uninstall_menu|ui_nginx_stream_menu|ui_settings_menu|ui_tcp_tuning_menu|ui_firewall_menu|ui_vps_menu|ui_site443_menu|ui_vps_upkeep_menu|ui_vps_init_menu|ui_vps_network_menu|ui_caddy_menu|ui_openlist_menu|ui_reality_menu|ui_maintenance_menu|ui_substore_guide|ui_notification_health_menu|ui_traffic_menu|ui_network_benchmark_menu|ui_traffic_group_menu|ui_shaping_menu|ui_tunnel_routes_menu|ui_substore_menu|ui_config_menu|ui_dns_menu|ui_bbr_menu|ui_hy2_buffer_menu|ui_outbound_menu|ui_substore_sources_menu|ui_subscription_menu|status_summary|show_logs) return 0;;
    *) return 1;;
  esac
}

ui_header() {
  local service_state enabled tunnel_state mux_state traffic_count notify_state health_state
  ui_clear
  # The core version only changes through update/rollback, which reset this.
  [[ -n "${SBM_UI_CORE_VERSION:-}" ]] || SBM_UI_CORE_VERSION=$(core_current_version 2>/dev/null || echo -)
  IFS=$'\t' read -r enabled tunnel_state mux_state traffic_count notify_state health_state < <(jq -r '[
    ([.nodes[]? | select(.enabled)] | length),
    (.tunnel.mode | if .=="none" then "未启用" elif .=="quick" then "临时域名" elif .=="fixed" then "固定域名" else "多域名路由" end),
    (if .nginx_stream.enabled then ((.nginx_stream.port|tostring) + "/TCP") else "未启用" end),
    ([.nodes[]? | select(.traffic.enabled==true)] | length),
    (if .notifications.enabled then .notifications.provider else "未启用" end),
    (if .health.enabled then "已启用" else "未启用" end)] | @tsv' "$SBM_STATE")
  if [[ "$SBM_SKIP_INIT" == 1 ]]; then service_state='不接管服务'
  elif ! state_runtime_required; then service_state='待机'
  elif service_active "$SBM_SERVICE"; then service_state='运行中'
  else service_state='未运行'; fi
  printf '%s╭──────────────────── sb-manager ────────────────────╮%s\n' "$C_CYAN" "$C_RESET"
  printf '  版本 %-18s sing-box %-16s\n' "$SBM_VERSION" "$SBM_UI_CORE_VERSION"
  printf '  sing-box 服务 %-9s 启用节点 %-16s\n' "$service_state" "$enabled"
  printf '  服务管理 %-14s CF Tunnel %-18s\n' "$(init_system_label)" "$tunnel_state"
  printf '  TCP 端口共用 %-10s 流量控制 %s 个节点\n' "$mux_state" "$traffic_count"
  printf '  通知 %-18s 健康检查 %-16s\n' "$notify_state" "$health_state"
  printf '%s╰─────────────────────────────────────────────────────╯%s\n\n' "$C_CYAN" "$C_RESET"
}

# VLESS on sing-box: TCP with TLS or Reality and the Vision flow. Other
# transports are set through the sing-box extension JSON for both sides.
ui_vless_add() {
  local name security_choice security domain address port listen handshake_server handshake_port flow advanced inbound outbound choice
  local -a args=()
  printf '1. 推荐：VLESS + REALITY + Vision（只需选端口，其余自动）\n2. 自定义安全层与参数\n0. 返回\n'
  ui_menu_choice choice '添加方式（回车=推荐）' 2 1 || return 1
  case "$choice" in
    1)
      # Public IP is detected automatically; ask only when detection fails.
      address=$(node_auto_address '' 2>/dev/null) || ui_prompt_server_address address '' || return 1
      ui_prompt_port port tcp '监听端口' 443 8443 9443 10443 || return 1
      ui_add_node_and_deliver vless --name 'VLESS Reality' --address "$address" --port "$port" --security reality
      return $?;;
    2) ;;
    *) return 1;;
  esac
  prompt_value name '节点名称' VLESS || return 1
  prompt_value listen '监听地址 :: / 0.0.0.0 / 127.0.0.1 / ::1' '::' || return 1
  printf '1. Reality（无需域名，推荐）\n2. TLS（需要域名证书）\n0. 返回\n'
  ui_menu_choice security_choice '选择安全层（回车=Reality）' 2 1 || return 1
  case "$security_choice" in
    1)
      security=reality
      domain=$SBM_RECOMMENDED_REALITY_SNI; handshake_server=$SBM_RECOMMENDED_REALITY_SNI; handshake_port=443
      if ! ui_use_recommended; then
        prompt_value domain 'Reality SNI' "$domain" || return 1
        prompt_value handshake_server 'Reality 握手目标域名或 IP' "$domain" || return 1
        prompt_value handshake_port 'Reality 握手端口' 443 || return 1
        # Advisory only: warn when a custom target fails the REALITY check.
        if [[ "$handshake_port" == 443 && "$handshake_server" != "$SBM_RECOMMENDED_REALITY_SNI" ]] && validate_domain "$handshake_server"; then
          tools_reality_check "$handshake_server" || log_warn '该目标不满足 REALITY 推荐条件，客户端可能无法连接；建议换一个网站（如 www.apple.com）。'
        fi
      fi
      args+=(--domain "$domain" --handshake-server "$handshake_server" --handshake-port "$handshake_port")
      ui_prompt_server_address address "$(ui_client_address_default '')" || return 1;;
    2)
      security=tls
      ui_select_certificate_domain domain || { ui_cancel; return 1; }
      args+=(--domain "$domain")
      ui_prompt_server_address address "$(ui_client_address_default "$domain")" || return 1;;
    *) return 1;;
  esac
  ui_prompt_port port tcp 'TCP 端口' 443 8443 9443 10443 || return 1
  flow=xtls-rprx-vision
  printf 'Flow 默认 xtls-rprx-vision；使用 WebSocket/gRPC 等传输时输入 - 关闭。\n'
  ui_prompt_optional flow 'Flow' "$flow" || return 1
  [[ "$flow" != - ]] || flow=''
  prompt_value advanced '填写 sing-box 扩展 JSON（如 transport）？y/N' N || return 1
  if [[ "$advanced" =~ ^[Yy]$ ]]; then
    printf '入站与客户端出站分别填写，可使用 @文件路径；例如 {"transport":{"type":"ws","path":"/ws"}}。\n'
    prompt_value inbound 'sing-box 入站扩展 JSON' '{}' || return 1
    prompt_value outbound 'sing-box 客户端出站扩展 JSON' "$inbound" || return 1
    args+=(--sing-box-inbound-json "$inbound" --sing-box-outbound-json "$outbound")
  fi
  [[ "$listen" == '::' ]] || args+=(--listen "$listen")
  ui_add_node_and_deliver vless --name "$name" --address "$address" --port "$port" --security "$security" --flow "$flow" "${args[@]}"
}

ui_user_menu() {
  local id=$1 choice user_id name value protocol
  local -a args=()
  protocol=$(state_get_node "$id" | jq -r '.protocol') || return 1
  user_stats "$id" || return 1
  printf '\n1. 添加用户\n2. 启用用户\n3. 停用用户\n4. 删除用户\n5. 轮换用户凭据\n6. 设置到期时间\n'
  printf '7. 清除到期时间\n8. 生成该用户的动态订阅（含到期信息）\n'
  printf '9. 批量添加用户\n10. 删除已到期的用户\n11. 导出用户（迁移到同协议节点）\n12. 导入用户\n0. 返回\n'
  ui_menu_choice choice '用户操作' 12 || return 0
  [[ "$choice" != 0 ]] || return 0
  case "$choice" in
    9)
      local count prefix days
      prompt_value count '数量（1-1000）' 10 || return 1
      prompt_value prefix '用户 ID 前缀' user || return 1
      args=(); ui_prompt_optional days '有效天数（留空永久）' '' || return 1; [[ -z "$days" ]] || args+=(--days "$days")
      node_user_batch_add "$id" "$prefix" "$count" 1 "${args[@]}"; return $?;;
    10) node_user_purge_depleted "$id"; return $?;;
    12) prompt_value value '用户导出文件路径' "$SBM_EXPORTS/user.json" || return 1; user_import "$id" "$value"; return $?;;
  esac
  if [[ "$choice" != 1 ]]; then
    prompt_value user_id '用户 ID' "$(state_get_node "$id" | jq -r '.users[0].id')" || return 1
  fi
  case "$choice" in
    1)
      prompt_value user_id '新用户 ID（小写字母、数字、._-）' '' || return 1
      prompt_value name '显示名称' "$user_id" || return 1
      node_user_add "$id" "$user_id" "$name";;
    11) prompt_value value '导出到文件' "$SBM_EXPORTS/$id-$user_id.json" || return 1; user_export "$id" "$user_id" "$value";;
    2) node_user_enable "$id" "$user_id";;
    3) node_user_disable "$id" "$user_id";;
    4) confirm "确认删除用户 $id/$user_id？" N && node_user_delete "$id" "$user_id";;
    5) node_rotate "$id" "$user_id";;
    6)
      prompt_value value '有效天数（从当前到期日或今天起算），none 取消到期' 30 || return 1
      if [[ "$value" == none ]]; then args=(--no-expiry); else args=(--days "$value"); fi
      user_limit_cli "$id" "$user_id" "${args[@]}";;
    7) user_limit_cli "$id" "$user_id" --no-expiry;;
    8)
      printf '1. sing-box 本机代理\n2. sing-box 虚拟网卡\n3. mihomo\n'
      ui_menu_choice value '订阅格式' 3 || return 0
      case "$value" in 1) value=mixed;; 2) value=tun;; 3) value=mihomo;; *) return 0;; esac
      subscription_create_cli never "$value" --live --user "$id:$user_id";;
  esac
}

ui_vpn_add() {
  local choice protocol name domain='' address port network=udp
  local -a args=()
  printf '%s\n' '1. WireGuard（各系统都有官方应用）' '2. OpenVPN（各系统都有官方应用）' '3. IKEv2（手机和电脑系统自带，需 1.15 核心）' \
    '4. SSTP（Windows 自带，需 1.15 核心）' '5. MASQUE（仅 sing-box 客户端，需 1.15 核心）' '0. 返回'
  ui_menu_choice choice '选择 VPN 类型' 5
  case "$choice" in 1) protocol=wireguard;; 2) protocol=openvpn;; 3) protocol=ikev2;; 4) protocol=sstp;; 5) protocol=masque;; *) return 0;; esac
  prompt_value name '节点名称' "$(node_protocol_label "$protocol")" || return 1
  case "$protocol" in ikev2|sstp|masque) ui_select_certificate_domain domain || { ui_cancel; return $?; }; args+=(--domain "$domain");; esac
  prompt_value address '客户端连接地址' "$(ui_client_address_default "$domain")" || return 1
  case "$protocol" in
    wireguard) ui_prompt_port port udp 'UDP 端口' 51820 51821 443 8443 || return 1;;
    openvpn)
      if ! ui_use_recommended; then prompt_value network '传输（udp/tcp）' udp || return 1; fi
      args+=(--network "$network"); ui_prompt_port port "$network" '端口' 1194 443 8443 9443 || return 1;;
    ikev2) port=4500; printf 'IKEv2 固定使用 UDP 500 和 4500。\n';;
    *) ui_prompt_port port tcp 'TCP 端口' 443 8443 9443 10443 || return 1;;
  esac
  ui_add_node_and_deliver "$protocol" --name "$name" --address "$address" --port "$port" "${args[@]}"
}

ui_add_node() {
  [[ ${SBM_DRY_RUN:-0} != 1 ]] || usage_die '添加节点不支持 --dry-run；请退出预览模式后再操作。'
  local choice domain address port name id obfs method security security_choice snell_obfs_choice snell_obfs_host snell_version_choice snell_mode_choice
  local hy2_obfs_choice hy2_min_packet_size hy2_max_packet_size hy2_disable_chrome hy2_bbr_profile hy2_brutal_debug hy2_realm_choice hy2_realm_id hy2_realm_ip hy2_realm_mapping
  local handshake_server handshake_port congestion_control network strict_mode wildcard_sni
  printf '%s\n' \
    '1. VMess + WebSocket + Cloudflare Tunnel' \
    '2. Shadowsocks 2022' \
    '3. AnyTLS' \
    '4. Hysteria2' \
    '5. Trojan TLS' \
    '6. TUIC' \
    '7. VLESS' \
    '8. NaiveProxy' \
    '9. ShadowTLS v3' \
    '10. Snell v5/v6' \
    '11. SOCKS5 / HTTP / mixed 认证代理' \
    '12. VLESS + WebSocket + Cloudflare Tunnel' \
    '13. VPN 服务器（WireGuard / OpenVPN / IKEv2 / SSTP / MASQUE）' \
    '0. 返回'
  ui_menu_choice choice '选择协议' 13
  case "$choice" in
    13) ui_vpn_add;;
    12)
      prompt_value name '节点名称' 'VLESS WS Cloudflare'; prompt_value domain '固定 Tunnel 域名（Quick Tunnel 可留空）' ''; prompt_value address '客户端连接地址' "$(ui_client_address_default "$domain")"
      local args=(vless-ws-cf --name "$name")
      [[ -n "$domain" ]] && args+=(--domain "$domain")
      [[ -n "$address" ]] && args+=(--address "$address")
      ui_add_node_and_deliver "${args[@]}"
      ;;
    1)
      prompt_value name '节点名称' 'VMess WS Cloudflare'; prompt_value domain '固定 Tunnel 域名（Quick Tunnel 可留空）' ''; prompt_value address '客户端连接地址' "$(ui_client_address_default "$domain")"
      local args=(vmess --name "$name")
      [[ -n "$domain" ]] && args+=(--domain "$domain")
      [[ -n "$address" ]] && args+=(--address "$address")
      ui_add_node_and_deliver "${args[@]}"
      ;;
    2)
      prompt_value name '节点名称' 'Shadowsocks 2022'; prompt_value address '客户端连接地址（域名或 IP）' "$(ui_client_address_default '')"; ui_prompt_port port tcp 'TCP 端口' 8388 8389 8390 8443
      if ui_use_recommended; then method=2
      else printf '1. 2022-blake3-aes-128-gcm\n2. 2022-blake3-aes-256-gcm\n3. 2022-blake3-chacha20-poly1305\n'; ui_menu_choice method '选择方法（回车=推荐）' 3 2; fi
      case "$method" in 1) method=2022-blake3-aes-128-gcm;; 2) method=2022-blake3-aes-256-gcm;; 3) method=2022-blake3-chacha20-poly1305;; *) log_error '选择无效'; return $?;; esac
      ui_add_node_and_deliver ss --name "$name" --address "$address" --port "$port" --method "$method"
      ;;
    3)
      prompt_value name '节点名称' 'AnyTLS'; ui_select_certificate_domain domain || { ui_cancel; return $?; }; prompt_value address '客户端连接地址' "$(ui_client_address_default "$domain")"; ui_prompt_port port tcp 'TCP 端口' 443 8443 9443 10443
      ui_add_node_and_deliver anytls --name "$name" --domain "$domain" --address "$address" --port "$port"
      ;;
    4)
      prompt_value name '节点名称' 'Hysteria2'; ui_select_certificate_domain domain || { ui_cancel; return $?; }; prompt_value address '客户端连接地址' "$(ui_client_address_default "$domain")"; ui_prompt_port port udp 'UDP 端口' 443 8443 9443 10443
      local -a hy2_args=(hy2 --name "$name" --domain "$domain" --address "$address" --port "$port")
      if ! ui_use_recommended; then
        printf '1. 不启用混淆\n2. Salamander\n3. Gecko\n'; ui_menu_choice hy2_obfs_choice '选择 Hysteria2 混淆（回车=推荐）' 3 1
        case "$hy2_obfs_choice" in
          1) ;;
          2) hy2_args+=(--obfs salamander) ;;
          3)
            prompt_value hy2_min_packet_size 'Gecko 最小包长' '512'; prompt_value hy2_max_packet_size 'Gecko 最大包长' '1200'
            hy2_args+=(--obfs gecko --obfs-min-packet-size "$hy2_min_packet_size" --obfs-max-packet-size "$hy2_max_packet_size") ;;
          *) log_error '选择无效'; return $? ;;
        esac
        prompt_value hy2_disable_chrome '关闭 Chrome QUIC 指纹伪装？(y/N)' 'N'
        [[ "$hy2_disable_chrome" =~ ^[Yy]$ ]] && hy2_args+=(--disable-chrome-parrot)
        printf '1. standard\n2. conservative\n3. aggressive\n4. 不显式设置\n'; ui_menu_choice hy2_bbr_profile 'BBR profile（回车=推荐）' 4 4
        case "$hy2_bbr_profile" in
          1) hy2_args+=(--bbr-profile standard) ;;
          2) hy2_args+=(--bbr-profile conservative) ;;
          3) hy2_args+=(--bbr-profile aggressive) ;;
          4) ;;
          *) log_error '选择无效'; return $? ;;
        esac
        prompt_value hy2_brutal_debug '启用 Hysteria Brutal 调试日志？(y/N)' 'N'
        [[ "$hy2_brutal_debug" =~ ^[Yy]$ ]] && hy2_args+=(--brutal-debug)
      fi
      if [[ $(jq -r '.realm.enabled // false' "$SBM_STATE") == true ]]; then
        prompt_value hy2_realm_choice '启用 Hysteria Realm NAT 穿透？(y/N)' 'N'
        if [[ "$hy2_realm_choice" =~ ^[Yy]$ ]]; then
          prompt_value hy2_realm_id 'Realm slot ID' ''
          prompt_value hy2_realm_ip 'Realm IP 版本（0/4/6）' '0'
          prompt_value hy2_realm_mapping '启用 UPnP/NAT-PMP 端口映射？(y/N)' 'N'
          hy2_args+=(--realm-id "$hy2_realm_id" --realm-ip-version "$hy2_realm_ip")
          [[ "$hy2_realm_mapping" =~ ^[Yy]$ ]] && hy2_args+=(--realm-port-mapping)
        fi
      fi
      ui_add_node_and_deliver "${hy2_args[@]}"
      ;;
    5)
      prompt_value name '节点名称' 'Trojan'; ui_select_certificate_domain domain || { ui_cancel; return $?; }
      prompt_value address '客户端连接地址' "$(ui_client_address_default "$domain")"; ui_prompt_port port tcp 'TCP 端口' 443 8443 9443 10443
      ui_add_node_and_deliver trojan --name "$name" --domain "$domain" --address "$address" --port "$port"
      ;;
    6)
      prompt_value name '节点名称' 'TUIC'; ui_select_certificate_domain domain || { ui_cancel; return $?; }
      prompt_value address '客户端连接地址' "$(ui_client_address_default "$domain")"; ui_prompt_port port udp 'UDP 端口' 443 8443 9443 10443
      if ui_use_recommended; then congestion_control=1
      else printf '1. cubic\n2. new_reno\n3. bbr\n'; ui_menu_choice congestion_control '拥塞控制（回车=推荐）' 3 1; fi
      case "$congestion_control" in 1) congestion_control=cubic;; 2) congestion_control=new_reno;; 3) congestion_control=bbr;; *) log_error '选择无效'; return $?;; esac
      ui_add_node_and_deliver tuic --name "$name" --domain "$domain" --address "$address" --port "$port" --congestion-control "$congestion_control"
      ;;
    7) ui_vless_add;;
    8)
      prompt_value name '节点名称' 'NaiveProxy'; ui_select_certificate_domain domain || { ui_cancel; return $?; }
      prompt_value address '客户端连接地址' "$(ui_client_address_default "$domain")"
      if ui_use_recommended; then security_choice=1
      else printf '1. HTTPS/TCP\n2. QUIC/UDP\n'; ui_menu_choice security_choice '选择传输（回车=推荐）' 2 1; fi
      case "$security_choice" in 1) network=tcp;; 2) network=udp;; *) log_error '选择无效'; return $?;; esac
      ui_prompt_port port "$network" '端口' 443 8443 9443 10443
      ui_add_node_and_deliver naive --name "$name" --domain "$domain" --address "$address" --port "$port" --network "$network"
      ;;
    9)
      prompt_value name '节点名称' 'ShadowTLS'; prompt_value handshake_server '握手目标域名' "$SBM_RECOMMENDED_REALITY_SNI"; prompt_value handshake_port '握手目标端口' '443'
      printf '节点包含 Shadowsocks 2022 加密内层；客户端须导入完整 sing-box 配置，或支持 shadow-tls 插件的分享链接。\n'
      prompt_value address '客户端连接地址' "$(ui_client_address_default '')"; ui_prompt_port port tcp 'TCP 端口' 443 8443 9443 10443
      strict_mode=true; wildcard_sni=off
      if ! ui_use_recommended; then prompt_value strict_mode '严格模式（true/false）' 'true'; prompt_value wildcard_sni '通配 SNI（off/authed/all）' 'off'; fi
      ui_add_node_and_deliver shadowtls --name "$name" --address "$address" --port "$port" --handshake-server "$handshake_server" --handshake-port "$handshake_port" --strict-mode "$strict_mode" --wildcard-sni "$wildcard_sni"
      ;;
    10)
      prompt_value name '节点名称' 'Snell'; prompt_value address '客户端连接地址（域名或 IP）' "$(ui_client_address_default '')"; ui_prompt_port port tcp 'TCP 端口' 6160 443 8443 9443 10443
      if ui_use_recommended; then
        ui_add_node_and_deliver snell --name "$name" --address "$address" --port "$port" --snell-version 5 --obfs none
        return $?
      fi
      printf '1. Snell v5\n2. Snell v6\n'; ui_menu_choice snell_version_choice '选择 Snell 版本（回车=推荐）' 2 1
      case "$snell_version_choice" in
        1)
          printf '1. 不启用 HTTP 混淆\n2. HTTP 混淆\n'; ui_menu_choice snell_obfs_choice '选择混淆（回车=推荐）' 2 1
          case "$snell_obfs_choice" in
            1) obfs=none; ui_add_node_and_deliver snell --name "$name" --address "$address" --port "$port" --snell-version 5 --obfs none ;;
            2) prompt_value snell_obfs_host 'HTTP 混淆 Host' 'bing.com'; ui_add_node_and_deliver snell --name "$name" --address "$address" --port "$port" --snell-version 5 --obfs http --obfs-host "$snell_obfs_host" ;;
            *) log_error '选择无效';;
          esac
          ;;
        2)
          printf '1. default\n2. unshaped\n3. unsafe-raw\n'; ui_menu_choice snell_mode_choice 'Snell v6 traffic shaping mode（回车=推荐）' 3 1
          case "$snell_mode_choice" in 1) snell_mode_choice=default;; 2) snell_mode_choice=unshaped;; 3) snell_mode_choice=unsafe-raw;; *) log_error '选择无效'; return $?;; esac
          ui_add_node_and_deliver snell --name "$name" --address "$address" --port "$port" --snell-version 6 --snell-mode "$snell_mode_choice"
          ;;
        *) log_error '选择无效';;
      esac
      ;;
    11)
      local proxy_type proxy_listen
      prompt_value proxy_type '代理类型（socks/http/mixed）' 'mixed'
      prompt_value proxy_listen '监听地址（127.0.0.1/::1/0.0.0.0/::）' '127.0.0.1'
      prompt_value address '客户端连接地址' "$(ui_proxy_address_default "$proxy_listen")"
      ui_prompt_port port tcp '监听端口' 1080 1081 8080 8081
      prompt_value name '节点名称' '认证代理'
      ui_add_node_and_deliver "$proxy_type" --listen "$proxy_listen" --address "$address" --port "$port" --name "$name"
      ;;
    0) return $?;; *) log_error '选择无效';;
  esac
}

ui_manage_nodes() {
  local id=${1:-} action value remark region purpose line tags node max_action=12
  if [[ -z "$id" ]]; then
    ui_select_node id || { ui_page_back; return $?; }
    if [[ ${SBM_UI_WORKER:-0} == 1 ]]; then ui_open_submenu ui_manage_nodes "$id"; return $?; fi
  fi
  state_node_exists "$id" || { ui_page_back; return $?; }
  node=$(state_get_node "$id")
  node_show "$id"
  printf '\n1. 显示导入内容\n2. 启用节点\n3. 停用节点\n4. 修改端口\n5. 修改客户端地址\n6. 修改名称\n7. 修改备注、地区与标签\n8. 轮换凭据\n9. 删除节点\n10. 设置/延长节点有效期\n11. 清除节点到期策略\n'
  printf '12. 用户与到期时间\n'; max_action=12
  printf '0. 返回\n'
  ui_menu_choice action '选择操作' "$max_action"
  case "$action" in
    1) node_share "$id" 1;; 2) node_enable "$id";; 3) node_disable "$id";;
    4) prompt_value value '新端口' "$(jq -r '.port' <<<"$node")"; node_set "$id" --port "$value";;
    5) prompt_value value '新地址' "$(jq -r '.client_address // .server_address // ""' <<<"$node")"; node_set "$id" --address "$value";;
    6) prompt_value value '新名称' "$(jq -r '.name' <<<"$node")"; node_set "$id" --name "$value";;
    7)
      remark=$(jq -r '.metadata.remark' <<<"$(state_get_node "$id")"); region=$(jq -r '.metadata.region' <<<"$(state_get_node "$id")")
      purpose=$(jq -r '.metadata.purpose' <<<"$(state_get_node "$id")"); line=$(jq -r '.metadata.line' <<<"$(state_get_node "$id")")
      tags=$(jq -r '.metadata.tags|join(",")' <<<"$(state_get_node "$id")")
      ui_prompt_optional remark '备注' "$remark"; ui_prompt_optional region '地区' "$region"; ui_prompt_optional purpose '用途' "$purpose"
      ui_prompt_optional line '线路/运营商' "$line"; ui_prompt_optional tags '标签（逗号分隔）' "$tags"
      node_set "$id" --remark "$remark" --region "$region" --purpose "$purpose" --line "$line" --tags "$tags"
      ;;
    8) confirm '轮换后旧链接会立即失效，继续？' N && node_rotate "$id";;
    9) confirm "确认删除 $id？" N && node_delete "$id";;
    10) prompt_value value '续期天数（从当前到期日或今天起算）' '30'; node_expiry_cli "$id" --days "$value";;
    11) node_expiry_cli "$id" --clear;;
    12) ui_open_submenu ui_user_menu "$id";;
  esac
}

ui_update_menu() {
  local c p v path
  printf '1. 检查 sing-box 更新\n2. 更新 sing-box 最新版\n3. 指定 sing-box 版本\n4. 设置 sing-box 核心自动更新策略\n5. 安装/更新 cloudflared\n6. 更新 acme.sh\n7. 导出 sing-box 1.14 JSON Schema\n8. 查看核心 build tags 与能力\n9. 检查脚本与 Caddy 更新\n10. 更新脚本与 Caddy\n11. 每日自动更新\n0. 返回\n'
  ui_menu_choice c '选择操作' 11
  case "$c" in
    1) core_check_update || true;; 2) core_update latest;; 3) prompt_value v '版本号，如 1.14.0-rc.1' ''; core_update "$v";;
    4) printf 'manual / notify / patch / stable\n'; prompt_value p '策略' "$(jq -r '.settings.core_update_policy' "$SBM_STATE")"; core_set_policy "$p";; 5) cloudflared_update;; 6) acme_update;;
    7) prompt_value path 'Schema 输出文件' "$SBM_EXPORTS/sing-box-schema.json"; core_schema "$path";;
    8) core_capabilities;;
    9) manager_update --check;;
    10) manager_update; if [[ ${SBM_UI_WORKER:-0} == 1 ]]; then exit 203; else exec "$SBM_BIN_DIR/sb"; fi;;
    11) ui_open_submenu ui_manager_auto_menu;;
  esac
}

ui_api_menu() {
  local c port dashboard path command
  printf 'sing-box API 是本机控制接口，Dashboard 是网页仪表盘；一般使用节点无需开启。\n'
  printf '仅监听本机，远程访问通过 SSH 转发；API 令牌具有控制权限。\n'
  api_status
  printf '\n1. 启用 API\n2. 启用 API + Dashboard\n3. 停用 API/Dashboard\n4. 显示 API 令牌\n5. 查看 API 服务状态\n6. 查看 API outbounds\n7. 导出 sing-box JSON Schema\n0. 返回\n'
  ui_menu_choice c '选择操作' 7
  case "$c" in
    1|2)
      port=$(jq -r '.api.port // 9090' "$SBM_STATE")
      prompt_value port 'API loopback 端口' "$port"
      if [[ "$c" == 2 ]]; then api_enable "$port" true; else api_enable "$port" false; fi
      ;;
    3) confirm '确认停用 API/Dashboard？' N && api_disable;;
    4) api_show_token;;
    5) api_cli status;;
    6) api_cli outbounds;;
    7) path="$SBM_EXPORTS/sing-box-schema.json"; prompt_value path 'Schema 输出文件' "$path"; core_schema "$path";;
  esac
}

ui_realm_menu() {
  local c port url listen domain max token
  printf 'Hysteria Realm 为 Hysteria2 提供 UDP 打洞协调；普通公网 VPS 直连节点通常无需开启。\n'
  realm_status
  printf '\n1. 启用/配置 Hysteria Realm\n2. 停用 Hysteria Realm\n3. 显示 Realm token\n4. 查看 Realm 配置 JSON\n0. 返回\n'
  ui_menu_choice c '选择操作' 4
  case "$c" in
    1)
      port=$(jq -r '.realm.port // 9443' "$SBM_STATE"); url=$(jq -r '.realm.public_url // ""' "$SBM_STATE"); listen=$(jq -r '.realm.listen // "::"' "$SBM_STATE"); domain=$(jq -r '.realm.tls_domain // ""' "$SBM_STATE"); max=$(jq -r '.realm.max_realms // 0' "$SBM_STATE")
      prompt_value port 'Realm 监听端口' "$port"; prompt_value url 'Realm 公网 URL（http/https）' "$url"; prompt_value listen '监听地址' "$listen"; prompt_value domain 'TLS 域名（留空为明文 HTTP）' "$domain"; prompt_value max '每个用户最大 Realm 数（0 不限）' "$max"
      realm_enable "$port" "$url" "$listen" "$domain" "$max"
      ;;
    2) confirm '确认停用 Hysteria Realm？' N && realm_disable;;
    3) realm_show_token;;
    4) realm_status 1;;
  esac
}

ui_nginx_stream_menu() {
  local c id sni backend port node engine_choice
  nginx_stream_status
  printf '多个 TCP/TLS 节点按域名（SNI）共用一个公网端口；不同节点需使用不同域名。\n'
  printf '443 已有 Nginx/Caddy 网站：选择 8 自动接入；没有网站：选择 1 配置节点共用端口。\n'
  printf 'UDP/QUIC 不使用这套 TCP 分流；网站的 HTTP/3 也可能占用 UDP/443。\n'
  printf '\n1. 一键配置多个节点并启用 TCP/443 复用\n2. 添加单条 SNI 路由\n3. 删除 SNI 路由\n4. 启用 TCP 端口复用\n5. 停用复用，恢复独立端口\n6. 查看路由\n7. 切换复用方式\n8. 一键接入现有 Nginx/Caddy 网站并自动同步\n9. 恢复接入前的网站配置\n0. 返回\n'
  ui_menu_choice c '选择操作' 9
  case "$c" in
    1) ui_mux_auto_menu;;
    2)
      ui_select_node id || { ui_cancel; return $?; }
      node=$(state_get_node "$id")
      sni=$(nginx_stream_node_sni "$node" 2>/dev/null || true)
      prompt_value sni 'SNI 域名（必须与客户端 server_name 一致）' "$sni"
      prompt_value backend '后端端口（留空自动分配）' ''
      nginx_stream_route_add "$id" "$sni" "$backend"
      ;;
    3)
      prompt_value id '节点 ID' ''
      nginx_stream_route_remove "$id"
      ;;
    4)
      port=$(jq -r '.nginx_stream.port // 443' "$SBM_STATE")
      prompt_value port '公网端口' "$port"
      nginx_stream_enable "$port"
      ;;
    5) nginx_stream_disable;;
    6) nginx_stream_route_list;;
    8) website_mux_setup;;
    9) website_mux_detach;;
    7)
      printf '1. sing-box 内置\n2. Nginx Stream\n3. 现有 Caddy L4\n0. 返回\n'
      ui_menu_choice engine_choice '选择复用方式' 3
      case "$engine_choice" in 1) mux_set_backend sing-box;; 2) mux_set_backend nginx;; 3) mux_set_backend caddy;; esac;;
  esac
}

ui_settings_menu() {
  local c v
  printf '设置 sing-box 的地址、日志和 DNS。服务器防火墙、网站与网络调优在主菜单 12。\n'
  printf '1. 默认客户端连接地址\n2. 日志详细程度\n3. 出站 IPv4/IPv6 优先级\n4. 配置校验与修改差异\n5. DNS 缓存与查询超时\n6. 服务器换了 IP：更新公网地址、DNS 记录和分享链接\n0. 返回\n'
  ui_menu_choice c '选择设置' 6
  case "$c" in
    6) public_ip_refresh;;
    1) prompt_value v '域名或 IP' "$(jq -r '.settings.default_server_address // ""' "$SBM_STATE")"; settings_set_default_address "$v";;
    2) prompt_value v '日志级别 (trace/debug/info/warn/error/fatal/panic)' "$(jq -r '.settings.log_level' "$SBM_STATE")"; settings_set_log_level "$v";;
    3) ui_open_submenu ui_outbound_menu;;
    4) ui_open_submenu ui_config_menu;;
    5) ui_open_submenu ui_dns_menu;;
  esac
}

ui_dns_menu() {
  local c value
  printf '乐观 DNS 缓存会先复用过期结果并后台刷新，可减少等待；需要 sing-box 1.14+。\n'
  printf '1. 查看 DNS 缓存与超时设置\n2. 开启乐观 DNS 缓存\n3. 关闭乐观 DNS 缓存\n4. 设置过期结果可复用时长\n5. 设置 DNS 查询超时\n0. 返回\n'
  ui_menu_choice c '选择操作' 5
  case "$c" in
    1) settings_show_addresses 1 | jq '{dns_optimistic,dns_optimistic_timeout,dns_timeout}';;
    2) settings_set_dns optimistic true;; 3) settings_set_dns optimistic false;;
    4) prompt_value value '缓存窗口（如 3d）' "$(jq -r '.settings.dns_optimistic_timeout // "3d"' "$SBM_STATE")"; settings_set_dns optimistic-timeout "$value";;
    5) prompt_value value 'DNS 超时（如 10s）' "$(jq -r '.settings.dns_timeout // "10s"' "$SBM_STATE")"; settings_set_dns timeout "$value";;
  esac
}

ui_reality_menu() {
  local choice domain server_choice server target
  if reality_origin_enabled; then reality_origin_status; else reality_site_status; fi
  printf '\n1. 一键建站与基础防护\n2. 接入网站与 Reality\n3. 恢复网站直接使用 443\n4. 与本机已有 Caddy/Nginx 网站共用 443（网站不动）\n0. 返回\n'
  ui_menu_choice choice '选择 Reality 操作' 4
  case "$choice" in
    4)
      reality_origin_scan_cli || return 1
      prompt_value domain '伪装域名（直连本机的网站，或新的灰云子域名）' '' || return 1
      prompt_value target '新子域名被探测时跳转到的网址（可留空）' '' || true
      reality_origin_setup "$domain" '' "$target";;
    1|2)
      prompt_value domain '网站域名' '' || return 1
      printf '1. Nginx\n2. Caddy\n0. 返回\n'
      ui_menu_choice server_choice '选择网站程序' 2
      case "$server_choice" in 1) server=nginx;; 2) server=caddy;; *) return $?;; esac
      if [[ "$choice" == 1 ]]; then
        printf '安装并启用 UFW、Fail2ban，放行 SSH、80、443，保留已有规则。\n'
        reality_site_setup "$domain" "$server" '' true
      else reality_site_setup "$domain" "$server" '' false; fi;;
    3) if reality_origin_enabled; then confirm '移除 443 重定向和网站回落入口，并停用对应 Reality 节点？' N && reality_origin_detach; return; fi
      confirm '恢复网站直接使用 443，并停用对应 Reality 节点？' N && reality_site_detach;;
  esac
}

ui_substore_guide() {
  cat <<'EOF_GUIDE'
Sub-Store 是订阅整理工具：把本机、其他 VPS 或已有订阅里的节点合并成一份，
再按 Surge、mihomo/Clash 或 sing-box 等客户端格式导出。还可以在网页里改名、
筛选和分组。它不会创建代理线路，也不会让客户端支持原本不支持的协议。
只想用一个节点时，直接用主菜单 4 的分享内容即可；管理多份订阅时再用这里。

第一次使用（菜单 11 可自动完成前两步）：
  1. 安装并启用 Sub-Store。它默认只监听本机，通常使用 3001 端口。
  2. 接入本机节点。会创建 sb-manager 来源，并加入 sb-manager-all 组合。
  3. 选择“打开网页”，在自己的电脑上建立 SSH 转发，再打开浏览器地址。
     服务器只需要现有 SSH 端口，无需为 3001 开放 UFW。
  4. 在网页中打开 sb-manager-all 组合，选择你的客户端格式并导出/复制内容，
     然后导入客户端。Snell 单用户选择 Surge；多用户 Snell 请在主菜单 4 按用户导出。
  5. 要合并其他 VPS，选择“其他服务器来源”，填入那台服务器的动态订阅地址。
     来源机不必安装 Sub-Store，只需提供中心机可访问的订阅 URL。

“来源”是一份输入订阅；“组合”把多份来源放在一起；“动态订阅”在客户端刷新
时获取最新节点。节点修改不会主动推送到客户端，仍需刷新订阅。
SSH 转发只在连接保持期间可用。手机长期刷新订阅时，需要已有的 HTTPS 或
CF Tunnel 入口；localhost 地址不能直接当作公网订阅使用。
访问地址和订阅 URL 含凭据，请妥善保存，分享前不要泄露后端访问路径。
EOF_GUIDE
}

ui_subscription_menu() {
  local c base duration id items
  printf '1. 生成动态订阅地址\n2. 查看有效期与状态\n3. 撤销订阅地址\n4. 用户订阅节点名模板（当前：%s）\n0. 返回\n' "$(subscription_remark_cli show)"
  printf '提示：订阅地址不带 ?format 时会按客户端自动选择格式（Clash/mihomo、sing-box、v2rayN/Shadowrocket）。\n'
  ui_menu_choice c '选择操作' 4
  case "$c" in
    4)
      printf '变量：{name} 节点名 {user} 用户 {days} 剩余天数 {expire} 到期日\n'
      ui_prompt_optional items '模板（留空清除）' '{name} | 剩 {days}天' || return 1
      if [[ -n "$items" ]]; then subscription_remark_cli set "$items"; else subscription_remark_cli clear; fi
      return $?;;
    1)
      base=$(jq -r --arg service "http://127.0.0.1:$SBM_SUBSCRIPTION_PORT" 'first(.tunnel.routes[]?|select(.service==$service and .path=="")|"https://"+.hostname) // ""' "$SBM_STATE")
      printf '公网入口需已通过 HTTPS/Tunnel 转发到本机订阅服务；SSH 转发可留空。\n'
      ui_prompt_optional base '已有 HTTPS 订阅入口（如 https://sub.example.com）' "$base"
      prompt_value duration '有效期（如 30d；never 持续有效，直至撤销）' 'never'
      local -a args=("$duration" mixed --live)
      [[ -z "$base" ]] || args+=(--base-url "$base")
      subscription_create_cli "${args[@]}";;
    2) subscription_list;;
    3)
      items=$(subscription_list 1 | jq '[.[]|{id,label:(.id+"（"+.status+", "+(if .live then "动态" else "快照" end)+"）")}]')
      ui_select_json id '订阅地址' "$items" || { ui_cancel; return $?; }
      confirm "确认撤销订阅 $id？使用此地址的客户端将无法再拉取。" N && subscription_revoke "$id";;
  esac
}

ui_routing_menu() {
  local choice tag value via strategy
  local -a args=()
  singbox_routing_show
  printf '\n1. 添加原生出站（sing-box outbound JSON）\n2. 添加 WARP（自动注册）\n3. 导入已有 WARP/WireGuard 参数\n4. 删除出站\n'
  printf '5. 设置出站分组（urltest 自动选最快 / selector）\n6. 删除分组\n7. 添加分流规则\n8. 删除分流规则\n9. 设置默认出口\n'
  printf '10. 路由测试（某个域名/IP 会走哪个出口）\n11. 出站连通性测试\n12. 出站订阅（导入远程节点列表）\n13. DNS 服务器\n14. 路由域名策略\n15. 工具：生成密钥、REALITY 目标检查、证书哈希\n0. 返回\n'
  ui_menu_choice choice '路由操作' 15 || return 0
  case "$choice" in
    1)
      prompt_value tag '出站标签' '' || return 1
      prompt_value value 'sing-box outbound JSON 或 @文件路径' '' || return 1
      ui_prompt_optional via '链式：经由哪个出站（留空直连）' '' || return 1
      singbox_routing_cli outbound add "$tag" --json "$value" ${via:+--via "$via"};;
    2) singbox_warp_cli --register;;
    3)
      prompt_secret value 'WireGuard 私钥' || return 1
      args=(--private-key "$value")
      prompt_value value 'IPv4 地址（如 172.16.0.2）' '172.16.0.2' || return 1; args+=(--address-v4 "$value")
      ui_prompt_optional value 'IPv6 地址' '' || return 1; [[ -z "$value" ]] || args+=(--address-v6 "$value")
      ui_prompt_optional value 'reserved（如 1,2,3）' '' || return 1; [[ -z "$value" ]] || args+=(--reserved "$value")
      singbox_warp_cli "${args[@]}";;
    4) prompt_value tag '出站标签' '' || return 1; singbox_routing_cli outbound remove "$tag";;
    5)
      prompt_value tag '分组标签' pool || return 1
      prompt_value value '成员出站（逗号分隔，可含 direct）' '' || return 1
      prompt_value strategy '类型 urltest/selector' urltest || return 1
      singbox_routing_cli balancer set "$tag" --outbounds "$value" --type "$strategy";;
    6) prompt_value tag '分组标签' '' || return 1; singbox_routing_cli balancer remove "$tag";;
    7)
      printf '匹配条件可组合：节点、用户、域名（domain:/full:/keyword:/regexp:/geosite:）、IP（CIDR、geoip:cn、geoip:private）、端口。\n'
      printf 'geosite:/geoip: 使用 SagerNet 远程 rule-set，由 sing-box 自动下载并缓存。\n'
      ui_prompt_optional value '节点 ID' '' || return 1; [[ -z "$value" ]] || args+=(--node "$value")
      ui_prompt_optional value '用户 NODE_ID:USER_ID' '' || return 1; [[ -z "$value" ]] || args+=(--user "$value")
      ui_prompt_optional value '域名' '' || return 1; [[ -z "$value" ]] || args+=(--domain "$value")
      ui_prompt_optional value 'IP' '' || return 1; [[ -z "$value" ]] || args+=(--ip "$value")
      ui_prompt_optional value '端口（如 443 或 1000-2000）' '' || return 1; [[ -z "$value" ]] || args+=(--port "$value")
      prompt_value value '出口：出站标签、分组标签或 block' direct || return 1
      singbox_routing_cli route add "${args[@]}" --to "$value";;
    8) prompt_value value '规则序号' '' || return 1; singbox_routing_cli route remove "$value";;
    9) prompt_value value '默认出口 direct/出站/分组' direct || return 1; singbox_routing_cli route default "$value";;
    10) prompt_value value '域名或 IP[:端口]' www.google.com || return 1; singbox_route_test "$value" || true;;
    11) singbox_outbound_test || true;;
    12)
      singbox_outsub_cli list
      printf '\n1. 添加订阅\n2. 立即刷新全部\n3. 删除订阅\n0. 返回\n'
      ui_menu_choice value '出站订阅' 3 || return 0
      case "$value" in
        1)
          prompt_value tag '订阅名称（同时作为分组名与标签前缀）' sub || return 1
          prompt_value via '订阅地址 https://…' '' || return 1
          prompt_value strategy '分组类型 urltest/selector/none' urltest || return 1
          singbox_outsub_cli add "$tag" "$via" --type "$strategy" && printf '把分流规则的出口设为 %s 即可使用这些节点。\n' "$tag";;
        2) singbox_outsub_cli refresh;;
        3) prompt_value tag '订阅名称' '' || return 1; singbox_outsub_cli remove "$tag";;
      esac;;
    13)
      singbox_dns_cli show
      ui_prompt_optional value 'DNS 服务器（逗号分隔，留空恢复系统 DNS）' '1.1.1.1,https://dns.google/dns-query' || return 1
      if [[ -n "$value" ]]; then singbox_dns_cli set "$value"; else singbox_dns_cli clear; fi;;
    14)
      printf 'AsIs：只按域名匹配（默认）；IPIfNonMatch：先解析域名，再按 IP 规则匹配。\n'
      prompt_value value '域名策略' IPIfNonMatch || return 1; singbox_route_strategy "$value";;
    15)
      printf '1. UUID\n2. REALITY 密钥对\n3. WireGuard 密钥对\n4. ECH 配置\n5. REALITY 目标网站检查\n6. 证书 SHA-256（文件或 域名[:端口]）\n0. 返回\n'
      ui_menu_choice value '选择工具' 6 || return 0
      case "$value" in
        1) tools_cli uuid;; 2) tools_cli reality-keypair;; 3) tools_cli wg-keypair;;
        4) prompt_value tag 'ECH 服务器名称' '' || return 1; tools_cli ech "$tag";;
        5) prompt_value tag '目标域名' "$SBM_RECOMMENDED_REALITY_SNI" || return 1; tools_cli reality-check "$tag" || true;;
        6) prompt_value tag '证书文件或 域名[:端口]' '' || return 1; tools_cli cert-hash "$tag";;
      esac;;
  esac
}

ui_main_options() {
  cat <<'EOF_MENU'
 1. 运行状态
 2. 添加代理节点
 3. 管理节点
 4. 节点分享与导出
 5. TLS 域名证书
 6. CF Tunnel
 7. 更新管理器与核心
 8. sing-box API 与网页仪表盘
 9. Hysteria Realm
10. 运行日志
11. 核心通用设置
12. VPS 与网站运维
13. 节点流量与限速
14. 通知与健康监控
15. 卸载管理器
16. Sub-Store 订阅管理
17. 出站、WARP 与分流
 0. 退出面板
EOF_MENU
}

ui_main() {
  [[ -t 0 ]] || { sb_help; return $?; }
  local choice page
  local -a page_args=()
  SBM_UI_RESULT=0
  while true; do
    ui_header
    printf 'Enter 返回；输入 r 留在当前页。\n'
    printf '填写时 Enter 保留当前值；q 取消；主菜单 0 / q 退出。\n'
    if [[ $(jq '.nodes|length' "$SBM_STATE") == 0 ]]; then
      printf '还没有节点：输入 2 添加节点（新手选 VLESS 后直接回车即可）。\n'
    fi
    ui_main_options
    # Stay at the root on empty input without reopening a page or redrawing
    # the entire menu for every buffered Enter key.
    while true; do
      prompt_value choice '选功能' '' || return 0
      [[ -z "$choice" ]] || break
    done
    page=''
    page_args=()
    SBM_UI_RESULT=0
    case "$choice" in
      1) page=status_summary;;
      2) page=ui_add_node;; 3) page=ui_manage_nodes;; 4) page=ui_share_export_menu;;
      5) page=ui_cert_menu;; 6) page=ui_tunnel_menu;;
      7) page=ui_update_menu;; 8) page=ui_api_menu;; 9) page=ui_realm_menu;;
      10) page=show_logs; page_args=(all 100);;
      11) page=ui_settings_menu;; 12) page=ui_vps_menu;; 13) page=ui_traffic_menu;;
      14) page=ui_notification_health_menu;;
      15) page=ui_uninstall_menu;; 16) page=ui_substore_menu;;
      17) page=ui_routing_menu;;
      0|q) return 0;; *) log_error '选择无效'; continue;;
    esac
    ui_menu_loop "$page" "${page_args[@]}"
    [[ "$choice" != 8 ]] || SBM_UI_CORE_VERSION=''  # core may have changed
    case "$SBM_UI_RESULT" in
      201|202) return 0;;
      203) ui_reload;;
    esac
  done
}
