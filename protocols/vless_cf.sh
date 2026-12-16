#!/usr/bin/env bash
# shellcheck shell=bash

# VLESS over WebSocket behind Cloudflare (Tunnel or CDN): the inbound listens
# on loopback without TLS, Cloudflare terminates TLS on 443 for the client.

protocol_vless_cf_render() {
  local node=$1 credentials=$2
  jq -n \
    --arg tag "in-$(jq -r '.id' <<<"$node")" \
    --arg listen "$(jq -r '.listen // "127.0.0.1"' <<<"$node")" \
    --argjson port "$(jq -r '.port' <<<"$node")" \
    --argjson users "$(jq '[.[] | {name,uuid}]' <<<"$credentials")" \
    --arg path "$(jq -r '.ws_path' <<<"$node")" \
    '{type:"vless",tag:$tag,listen:$listen,listen_port:$port,users:$users,transport:{type:"ws",path:$path}}'
}

protocol_vless_cf_share() {
  local node=$1 secret=$2 domain address
  domain=$(jq -r '.domain // ""' <<<"$node")
  address=$(jq -r '.client_address // ""' <<<"$node")
  address=$(tunnel_client_address "$domain" "$address") || return 1
  [[ -n "$domain" && -n "$address" ]] || { log_warn "节点 $(jq -r '.id' <<<"$node") 尚未配置 Tunnel 域名/客户端地址。"; return 1; }
  printf 'vless://%s@%s?encryption=none&security=tls&sni=%s&fp=chrome&alpn=http%%2F1.1&type=ws&host=%s&path=%s#%s\n' \
    "$(jq -r '.uuid' <<<"$secret")" "$(format_hostport "$address" 443)" "$(urlencode "$domain")" "$(urlencode "$domain")" \
    "$(urlencode "$(jq -r '.ws_path' <<<"$node")")" "$(urlencode "$(jq -r '.name' <<<"$node")")"
}

protocol_vless_cf_client_outbound() {
  local node=$1 secret=$2 domain address
  domain=$(jq -r '.domain // ""' <<<"$node")
  address=$(jq -r '.client_address // ""' <<<"$node")
  address=$(tunnel_client_address "$domain" "$address") || return 1
  jq -n \
    --arg tag "proxy-$(jq -r '.id' <<<"$node")" \
    --arg server "$address" --arg uuid "$(jq -r '.uuid' <<<"$secret")" \
    --arg host "$domain" --arg path "$(jq -r '.ws_path' <<<"$node")" \
    '{
      type:"vless", tag:$tag, server:$server, server_port:443, uuid:$uuid,
      tls:{enabled:true, server_name:$host, utls:{enabled:true, fingerprint:"chrome"}},
      transport:{type:"ws", path:$path, headers:{Host:$host}}
    }'
}
