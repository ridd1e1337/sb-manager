#!/usr/bin/env bash
# shellcheck shell=bash
# Core-specific part of reality_origin.sh (which loads this file); what is shared with
# xray-manager is in reality_origin.sh.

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
