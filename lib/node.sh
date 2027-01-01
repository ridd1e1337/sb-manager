#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# The functions and settings that depend on the proxy core are kept apart, in
# a file each repository writes for itself.
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%.sh}_engine.sh"

# Listings mask private keys; refuse an extension that carries a mask back in.
node_reject_redacted() {
  if grep -qE '<redacted>|\*{20,}' <<<"$1"; then die '这段设置里有被遮蔽的密钥（来自节点列表），不能写回；请只提交要修改的项。'; fi
}

node_port_in_state() {
  local kind=$1 port=$2 state=${3:-$SBM_STATE}
  jq -e --arg kind "$kind" --argjson port "$port" "$SBM_JQ_NODE_KINDS"'
    ($kind=="tcp" and ((.nginx_stream.enabled==true and .nginx_stream.port==$port) or any(.nginx_stream.routes[]?; .backend_port==$port)))
    or any(.nodes[]? | select(.enabled==true); (.port==$port and (kinds | index($kind)) != null) or ($kind=="udp" and .ike_port==$port))' "$state" >/dev/null
}

node_auto_address() {
  local domain=${1:-} ipv4
  if [[ -n "$domain" ]]; then
    printf '%s\n' "$domain"
    return 0
  fi
  ipv4=$(jq -r '.settings.public_ipv4 // ""' "$SBM_STATE")
  if [[ -z "$ipv4" ]]; then
    _settings_detect_public_ip >/dev/null
    ipv4=$(jq -r '.settings.public_ipv4 // ""' "$SBM_STATE")
  fi
  [[ -n "$ipv4" ]] || die '未探测到公网 IPv4；请使用 --address 手动指定客户端连接地址。'
  printf '%s\n' "$ipv4"
}

node_choose_port() {
  local kind=$1 i port
  for ((i=0; i<200; i++)); do
    port=$((20000 + RANDOM % 35000))
    if ! node_port_in_state "$kind" "$port" && ! host_port_in_use "$kind" "$port"; then printf '%s\n' "$port"; return 0; fi
  done
  die "无法自动选择空闲端口。"
}

host_port_in_use() {
  local kind=$1 port=$2
  command_exists ss || return 1
  if [[ "$kind" == tcp ]]; then
    ss -H -ltn 2>/dev/null | awk '{print $4}' | pipe_has -E "(^|\]|:)$port$|:$port$"
  else
    ss -H -lun 2>/dev/null | awk '{print $5 " " $4}' | pipe_has -E "(^|\]|:)$port$|:$port$"
  fi
}

# Machine-readable description of `node add`: protocols, their flags and
# input kinds. A web panel renders its forms from this, so a new flag only
# needs an entry in schemas/node-form.json next to the code that parses it.
node_schema() {
  jq --arg version "$SBM_VERSION" '. + {manager_version:$version}' "$SBM_LIB/schemas/node-form.json"
}

node_list() {
  local json=${1:-0} tag=${2:-} region=${3:-} id p enabled port endpoint metadata name
  if [[ "$json" == "1" ]]; then node_list_json "$tag" "$region"; return $?; fi
  printf '%-18s %-18s %-8s %-10s %-20s %-14s %s\n' 'ID' '协议' '状态' '端口' '域名/地址' '地区/标签' '名称'
  printf '%-18s %-18s %-8s %-10s %-20s %-14s %s\n' '------------------' '------------------' '--------' '----------' '--------------------' '--------------' '----'
  # One jq pass for the whole table: per-node jq calls dominated latency.
  while IFS=$'\t' read -r id p enabled port endpoint metadata name; do
    printf '%-18s %-18s %-8s %-10s %-20s %-14s %s\n' "$id" "$(node_protocol_label "$p")" "$enabled" "$port" "$endpoint" "$metadata" "$name"
  done < <(node_list_json "$tag" "$region" | jq -r --slurpfile state "$SBM_STATE" '
    ($state[0]) as $s | ($s.nginx_stream.port // 443) as $pub |
    (if ($s.nginx_stream.enabled // false) then ($s.nginx_stream.routes // []) else [] end) as $routes |
    .[] | . as $n | ([$routes[] | select(.node_id==$n.id)] | first) as $r |
    [.id, .protocol, (if .enabled then "启用" else "停用" end),
     (if $r then "\($pub)→\($r.backend_port)" else (.port|tostring) end),
     (.domain // .server_address // "-" | if .=="" then "-" else . end),
     (([.metadata.region] + (.metadata.tags // []) | map(select(. != null and length>0)) | join(",")) | if .=="" then "-" else . end),
     .name] | @tsv')
}

node_show() {
  local id=$1 json=${2:-0} node
  node=$(state_get_node "$id")
  [[ -n "$node" ]] || die "节点不存在：$id"
  if [[ "$json" == 1 ]]; then
    jq . <<<"$node"
    return $?
  fi
  printf '%s\n' "$node" | jq .
  printf '元数据：备注=%s；地区=%s；用途=%s；线路=%s；标签=%s\n' \
    "$(jq -r '.metadata.remark // "-"' <<<"$node")" "$(jq -r '.metadata.region // "-"' <<<"$node")" \
    "$(jq -r '.metadata.purpose // "-"' <<<"$node")" "$(jq -r '.metadata.line // "-"' <<<"$node")" \
    "$(jq -r 'if (.metadata.tags|length)>0 then (.metadata.tags|join(",")) else "-" end' <<<"$node")"
  if declare -F nginx_stream_route_for_node >/dev/null 2>&1; then
    local route
    route=$(nginx_stream_route_for_node "$SBM_STATE" "$id")
    [[ -z "$route" ]] || printf 'TCP/SNI 复用（%s）：%s\n' "$(mux_backend_label)" "$(jq -c . <<<"$route")"
  fi
  printf '用户：%s 个，启用 %s 个\n' "$(jq '.users|length' <<<"$node")" "$(jq '[.users[]|select(.enabled)]|length' <<<"$node")"
}

node_json_argument() {
  local value=${1:?}
  if [[ "$value" == @* ]]; then
    [[ -r "${value#@}" ]] || die "JSON 文件不可读：${value#@}"
    cat -- "${value#@}"
  else
    printf '%s\n' "$value"
  fi
}

node_validate_json_object() {
  local label=$1 value=$2
  jq -e 'type == "object" and ((.by_tag // {}) | type == "object") and all(.by_tag[]?; type == "object")' <<<"$value" >/dev/null 2>&1 || die "$label 必须是 JSON 对象，by_tag 的每项也必须是对象；支持直接传 JSON 或 @FILE。"
}

node_add() {
  # --dry-run validates the node and reports client compatibility without saving anything.
  if [[ ${SBM_DRY_RUN:-0} == 1 ]]; then NODE_ADD_CERT_MISSING=''; with_lock _node_add "$@"; return $?; fi
  with_state_transaction node-add _node_add "$@"
}

# Asked before the transaction: a mistyped ID needs no rollback.
node_require() { state_node_exists "$1" || { log_error "节点不存在：$1"; return 1; }; }

_node_set_enabled() {
  local id=$1 value=$2 candidate
  state_node_exists "$id" || die "节点不存在：$id"
  if [[ "$value" == true && "$SBM_SKIP_INIT" != 1 ]] && ! command_exists ss && declare -F dependency_require_feature >/dev/null 2>&1; then
    dependency_require_feature probe || die '节点端口探测需要 iproute2/ss；请运行 sb deps install probe。'
  fi
  if [[ "$value" == true ]] && jq -e --arg id "$id" --argjson now "$(date +%s)" '.nodes[]|select(.id==$id)|.expiry.at!=null and .expiry.at<=$now' "$SBM_STATE" >/dev/null; then die '节点已到期，请先续期或清除到期策略。'; fi
  candidate=$(state_candidate)
  jq --arg id "$id" --argjson value "$value" '(.nodes[] | select(.id==$id)) |= (.enabled=$value | if $value==false and .expiry.suspended==true then .expiry.resume_enabled=false else . end)' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" "${value}-$(printf '%s' "$id")"; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
}

node_enable() { node_require "$1" && with_state_transaction node-enable _node_set_enabled "$1" true; }

node_disable() { node_require "$1" && with_state_transaction node-disable _node_set_enabled "$1" false; }

_node_delete() {
  local id=$1 candidate
  state_node_exists "$id" || die "节点不存在：$id"
  local had_tunnel=0
  [[ $(jq -r '.tunnel.node_id // ""' "$SBM_STATE") != "$id" ]] || had_tunnel=1
  candidate=$(state_candidate)
  jq --arg id "$id" '.nodes |= map(select(.id!=$id))
    | .nginx_stream.routes |= map(select(.node_id!=$id))
    | if .nginx_stream.enabled == true and (.nginx_stream.routes|length)==0 then .nginx_stream.enabled=false else . end
    | if .tunnel.node_id==$id then .tunnel={mode:"none",node_id:null,domain:null,client_address:null,protocol:"http2"} else . end' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" "delete-$id"; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate" "$(state_secret_path "$id")"
  rm -rf -- "$(state_user_secret_dir "$id")"
  rm -rf -- "$SBM_EXPORTS/nodes/$id"
  # The tunnel pointed at this node only; do not leave cloudflared running.
  [[ "$had_tunnel" != 1 ]] || tunnel_reconcile_after_rollback || true
  log_ok "已删除节点：$id"
}

node_delete() {
  node_require "$1" || return 1
  if [[ $(jq -r '.tunnel.node_id // ""' "$SBM_STATE") == "$1" ]]; then tunnel_replace node-delete _node_delete "$1"
  else with_state_transaction node-delete _node_delete "$1"; fi
}

node_rotate() { node_require "$1" && with_state_transaction node-rotate _node_rotate "$@"; }

# public_port is the port written into share links and subscriptions when
# clients reach the node through a redirect on this host (for example
# nftables 443 → the node's port); "none" or the node's own port clears it.
node_public_port_patch() {
  local node=$1 value=$2
  case "$value" in
    ''|none) jq 'del(.public_port)' <<<"$node";;
    *) validate_port "$value" || { log_error "无效对外端口：$value"; return 1; }
       jq --argjson p "$((10#$value))" 'if $p==.port then del(.public_port) else .public_port=$p end' <<<"$node";;
  esac
}

node_user_list() {
  local node_id=$1 json=${2:-0} node guests
  node=$(state_get_node "$node_id"); [[ -n "$node" ]] || die "节点不存在：$node_id"
  # Guests (guest.sh) are managed from the panel's 分享 page and listed by `guest list`.
  if [[ "$json" == 1 ]]; then jq '[.users[] | select(.id|startswith("guest-")|not)]' <<<"$node"; return $?; fi
  printf '%-18s %-8s %s\n' 'USER_ID' '状态' '名称'
  jq -r '.users[] | select(.id|startswith("guest-")|not) | [.id,(if .enabled then "启用" else "停用" end),.name] | @tsv' <<<"$node" |
    while IFS=$'\t' read -r id enabled name; do printf '%-18s %-8s %s\n' "$id" "$enabled" "$name"; done
  guests=$(jq '[.users[] | select(.id|startswith("guest-"))] | length' <<<"$node")
  [[ "$guests" == 0 ]] || printf '另有 %s 个分享用户，在网页面板的「分享」页管理。\n' "$guests"
}

node_user_add() { with_state_transaction user-add _node_user_add "$@"; }

node_user_batch_add() { with_state_transaction user-batch _node_user_batch_add "$@"; }

node_user_purge_depleted() { with_state_transaction user-purge _node_user_purge_depleted "$@"; }

_node_user_set_enabled() {
  local node_id=$1 user_id=$2 value=$3 candidate
  state_user_exists "$node_id" "$user_id" || die "用户不存在：$node_id/$user_id"
  candidate=$(state_candidate)
  jq --arg nid "$node_id" --arg uid "$user_id" --argjson value "$value" '
    (.nodes[] | select(.id==$nid) | .users[] | select(.id==$uid)) |=
      (.enabled=$value | if .limits!=null then .limits.suspended=null | .limits.suspended_until=null | .limits.resume_enabled=false else . end)
  ' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" "user-$value-$node_id-$user_id"; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
}

node_user_enable() { with_state_transaction user-enable _node_user_set_enabled "$1" "$2" true; }

node_user_disable() { with_state_transaction user-disable _node_user_set_enabled "$1" "$2" false; }

_node_user_delete() {
  local node_id=$1 user_id=$2 candidate
  state_user_exists "$node_id" "$user_id" || die "用户不存在：$node_id/$user_id"
  candidate=$(state_candidate)
  jq --arg nid "$node_id" --arg uid "$user_id" '
    (.nodes[] | select(.id==$nid) | .users) |= map(select(.id!=$uid))
  ' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" "user-delete-$node_id-$user_id"; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate" "$(state_user_secret_path "$node_id" "$user_id")"
  rm -rf -- "$SBM_EXPORTS/nodes/$node_id/$user_id"
  if declare -F user_usage_update_unlocked >/dev/null 2>&1 && [[ -s "$SBM_USER_USAGE" ]]; then
    user_usage_update_unlocked 'del(.users[$key])' --arg key "$node_id:$user_id" || log_warn '用户流量账本清理失败。'
  fi
  log_ok "已删除用户：$node_id/$user_id"
}

node_user_delete() { with_state_transaction user-delete _node_user_delete "$@"; }

_settings_set_default_address() {
  local address=$1 candidate
  if [[ "$address" == auto ]]; then _settings_detect_public_ip; return $?; fi
  validate_address "$address" || die "无效地址：$address"
  candidate=$(state_candidate)
  jq --arg a "$address" '.settings.default_server_address=$a | .settings.default_server_address_source="manual"' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" settings-address; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
}

settings_set_default_address() { with_state_transaction settings-address _settings_set_default_address "$@"; }

_settings_set_log_level() {
  local level=$1 candidate
  case "$level" in trace|debug|info|warn|error|fatal|panic) ;; *) die "无效日志级别：$level" ;; esac
  candidate=$(state_candidate)
  jq --arg v "$level" '.settings.log_level=$v' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" log-level; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
}

settings_set_log_level() { with_state_transaction settings-log-level _settings_set_log_level "$@"; }

_settings_set_outbound_ip_strategy() {
  local strategy=$1 candidate
  case "$strategy" in prefer_ipv4|prefer_ipv6|ipv4_only) ;; *) die '出站 IP 策略必须是 prefer_ipv4、prefer_ipv6 或 ipv4_only。';; esac
  candidate=$(state_candidate)
  jq --arg strategy "$strategy" '.settings.outbound_ip_strategy=$strategy' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" outbound-ip-strategy; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
}

settings_set_outbound_ip_strategy() { with_state_transaction settings-outbound-ip _settings_set_outbound_ip_strategy "$@"; }

_settings_detect_public_ip() {
  local ipv4='' ipv6='' chosen candidate
  ipv4=$(detect_public_ipv4 || true); ipv6=$(detect_public_ipv6 || true); chosen=${ipv4:-$ipv6}
  [[ -n "$chosen" ]] || die '无法从多个独立 HTTPS 服务探测公网 IP。'
  candidate=$(state_candidate)
  jq --arg ipv4 "$ipv4" --arg ipv6 "$ipv6" --arg chosen "$chosen" --arg now "$(now_iso)" '
    .settings.public_ipv4=$ipv4 | .settings.public_ipv6=$ipv6 |
    .settings.public_ip_detected_at=$now | .settings.default_server_address=$chosen |
    .settings.default_server_address_source="auto" |
    .nodes |= map(if (.server_address_source // "") == "auto" then .server_address=$chosen else . end)
  ' "$SBM_STATE" >"$candidate"
  if ! apply_candidate_state "$candidate" settings-detect-ip; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
  log_ok "公网入口探测完成：IPv4=${ipv4:--} IPv6=${ipv6:--}"
}
