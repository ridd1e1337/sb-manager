#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# The functions and settings that depend on the proxy core are kept apart, in
# a file each repository writes for itself.
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%.sh}_engine.sh"

# State outside the node list that a link may depend on (public entry, tunnel,
# default addresses). Loops export it once so each link reuses it.
share_cache_context() {
  [[ -z "${SBM_SHARE_CONTEXT:-}" ]] || { printf '%s\n' "$SBM_SHARE_CONTEXT"; return 0; }
  jq -c 'del(.nodes, .guests, .created_at, .updated_at, .health, .notifications, .manager_version)' "$SBM_STATE"
}

# Cache base ("DIR/KEY") for every client file exported for one node user. The
# key covers the node, its credentials, the shared settings and the core builds.
share_cache_key() {
  local id=$1 user_id=$2 cache node context key
  cache=$(share_cache_dir 2>/dev/null) || return 1
  [[ -r "$SBM_SECRETS/users/$id/$user_id.json" ]] || return 1
  node=$(state_get_node "$id") && context=$(share_cache_context) || return 1
  read -r key _ < <({ printf '%s\0' "files $SBM_VERSION" "$context" "$node" "$user_id"
    cat "$SBM_SECRETS/users/$id/$user_id.json" "$(state_secret_path "$id")" 2>/dev/null || true
    stat -Lc '%n:%s:%Y' "${SBM_SING_BOX_BIN:-/nonexistent}" "${SBM_XRAY_BIN:-/nonexistent}" 2>/dev/null || true; } | sha256sum)
  printf '%s/%s\n' "$cache" "$key"
}

# share_files_store BASE OUT_DIR FILE...: remember which of FILEs were produced.
share_files_store() {
  local base=$1 out=$2 f list=''
  shift 2
  ( umask 077
    for f; do
      if [[ -f "$out/$f" ]]; then cp "$out/$f" "$base.$f" || exit 1; list+="$f"$'\n'; else rm -f -- "$base.$f"; fi
    done
    printf '%s' "$list" >"$base.done.$$" && mv -f "$base.done.$$" "$base.done" ) 2>/dev/null || true
}

# share_files_restore BASE OUT_DIR: copy a remembered set back; fails when
# there is none or it is incomplete.
share_files_restore() {
  local base=$1 out=$2 f
  [[ -f "$base.done" ]] || return 1
  while IFS= read -r f; do [[ -z "$f" || -f "$base.$f" ]] || return 1; done <"$base.done"
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    cp "$base.$f" "$out/$f" && chmod 0600 "$out/$f" || return 1
  done <"$base.done"
}

# Cached front of _node_share_uri: successful links are stored content-addressed.
node_share_uri() {
  local id=$1 user_id=${2:-} cache node context key file uri
  if [[ -z "$user_id" ]] || ! cache=$(share_cache_dir 2>/dev/null) || [[ ! -r "$SBM_SECRETS/users/$id/$user_id.json" ]]; then
    _node_share_uri "$@"; return $?
  fi
  node=$(state_get_node "$id") && context=$(share_cache_context) || { _node_share_uri "$@"; return $?; }
  # A guest's link is named with the label the panel asked for (guest.sh).
  read -r key _ < <({ printf '%s\0' "uri $SBM_VERSION" "$context" "$node" "$user_id" "${SBM_LINK_LABEL:-}"
    cat "$SBM_SECRETS/users/$id/$user_id.json" "$(state_secret_path "$id")" 2>/dev/null || true; } | sha256sum)
  file="$cache/$key.link"
  if [[ -s "$file" ]]; then printf '%s\n' "$(<"$file")"; return 0; fi
  # A build that printed a warning is never cached, so the warning is shown every time.
  local err="$cache/.err.$$.$RANDOM" rc=0
  uri=$(_node_share_uri "$@" 2>"$err") || rc=$?
  if [[ -s "$err" ]]; then cat "$err" >&2
  elif (( rc == 0 )) && [[ -n "$uri" ]]; then
    (umask 077; printf '%s\n' "$uri" >"$file.$$" && mv -f "$file.$$" "$file") 2>/dev/null || true
  fi
  rm -f -- "$err"
  (( rc == 0 )) || return "$rc"
  printf '%s\n' "$uri"
}

# node_share_json ID [USER]: what `share` prints and saves, as data for the web
# panel: the link, settings to type by hand, and every client file's content.
node_share_json() {
  local id=$1 user_id=${2:-} node protocol text dir err rc=0 uri='' note='' fields='[]' files='[]' entry name label
  node=$(state_get_node "$id"); [[ -n "$node" ]] || die "节点不存在：$id"
  [[ -n "$user_id" ]] || user_id=$(jq -r 'first(.users[] | select(.enabled==true and (.id|startswith("guest-")|not)) | .id) // empty' <<<"$node")
  [[ -n "$user_id" ]] || die "节点没有启用用户：$id"
  err=$(mktemp) || return 1
  protocol=$(jq -r '.protocol' <<<"$node"); dir="$SBM_EXPORTS/nodes/$id/$user_id"
  if [[ "$protocol" == direct ]]; then text='端口转发节点没有客户端配置：连接这台机器的端口就会转到目标。'
  else text=$(node_share "$id" 0 "$user_id" 2>"$err") || rc=$?; fi
  if (( rc )); then cat "$err" >&2; rm -f -- "$err"; return "$rc"; fi
  rm -f -- "$err"
  if [[ "$protocol" != tunnel && "$protocol" != direct ]]; then
    [[ ! -r "$dir/share.txt" ]] || uri=$(<"$dir/share.txt")
    for entry in 'surge.conf|Surge' 'wireguard.conf|WireGuard' 'client.ovpn|OpenVPN' 'mihomo.yaml|mihomo / FlClash' 'client.json|sing-box' 'xray-client.json|Xray'; do
      name=${entry%%|*}; label=${entry#*|}
      [[ -s "$dir/$name" ]] || continue
      files=$(jq -c --arg name "$name" --arg title "$label" --rawfile text "$dir/$name" '. + [{name:$name,"label":$title,text:$text}]' <<<"$files") || return 1
    done
    if [[ -s "$dir/vpn.txt" ]]; then
      fields=$(jq -Rsc 'split("\n") | map(select(contains("：")) | split("：") | {"label":.[0],value:(.[1:]|join("："))})' "$dir/vpn.txt") || return 1
    elif [[ "$protocol" == openvpn ]]; then
      fields=$(state_get_user_secret "$id" "$user_id" | jq -c --arg user "$user_id" '[{"label":"用户名",value:$user},{"label":"密码",value:.password}]') || return 1
    fi
    if declare -F protocol_vpn_hint >/dev/null 2>&1; then note=$(protocol_vpn_hint "$protocol"); fi
  fi
  jq -n --argjson node "$node" --arg user "$user_id" --arg uri "$uri" --arg note "$note" --arg text "$text" --argjson fields "$fields" --argjson files "$files" '
    {id:$node.id, name:($node.name // $node.id), protocol:$node.protocol, user:$user,
     users:[$node.users[] | select(.enabled==true and (.id|startswith("guest-")|not)) | {id, name:(.name // .id)}],
     uri:$uri, note:$note, fields:$fields, files:$files,
     text:($text | gsub("\u001b\\[[0-9;]*m"; "") | gsub("^\\s+|\\s+$"; ""))}'
}

# Exported client files hold credentials: remove those of nodes and users
# that no longer exist (deleted, or dropped by a rollback).
export_prune_orphans() {
  local dir="$SBM_EXPORTS/nodes" keep path rel
  [[ -d "$dir" && ! -L "$dir" ]] || return 0
  keep=$(jq -r '.nodes[]? | .id as $n | $n, (.users[]? | "\($n)/\(.id)")' "$SBM_STATE") || return 0
  while IFS= read -r -d '' path; do
    rel=${path#"$dir"/}
    grep -Fxq -- "$rel" <<<"$keep" || rm -rf -- "$path"
  done < <(find "$dir" -mindepth 1 -maxdepth 2 -type d -print0 2>/dev/null)
}

# Link cache: a link depends only on the node, its credentials and the public
# entry settings, so unchanged links cost one hash instead of ~30 jq runs.
share_cache_dir() {
  if declare -F render_cache_dir >/dev/null 2>&1; then render_cache_dir
  elif declare -F vless_cache_dir >/dev/null 2>&1; then vless_cache_dir
  else return 1; fi
}

export_all_outbounds() {
  local arr='[]' node id user_id ob out="$SBM_EXPORTS/outbounds.json"
  while IFS= read -r node; do
    id=$(jq -r '.id' <<<"$node")
    while IFS= read -r user_id; do
      if ! ob=$(node_client_outbound "$id" "$user_id"); then
        log_warn "sing-box outbound 已排除不兼容节点：$id/$user_id。"
        continue
      fi
      arr=$(jq -c --argjson x "$ob" '. + ($x | if type=="array" then . else [.] end)' <<<"$arr")
    done < <(jq -r '.users[] | select(.enabled==true and (.id|startswith("guest-")|not)) | .id' <<<"$node")
  done < <(jq -c '.nodes[]? | select(.enabled==true)' "$SBM_STATE")
  [[ "$arr" != '[]' ]] || { log_error '没有可导出的 sing-box 节点。'; return 1; }
  printf '%s\n' "$arr" | jq . >"$out"; chmod 0600 "$out"
  log_ok "已导出客户端 outbound 数组：$out"
}

export_node_client_config() {
  local id=$1 user_id=${2:-} output=${3:-}
  [[ -n "$user_id" ]] || user_id=$(jq -r --arg id "$id" 'first(.nodes[]|select(.id==$id)|.users[]|select(.enabled and (.id|startswith("guest-")|not))|.id) // empty' "$SBM_STATE")
  [[ -n "$user_id" ]] || die '该节点没有启用用户，无法生成客户端配置。'
  [[ -n "$output" ]] || output="$SBM_EXPORTS/nodes/$id/$user_id/client.json"
  export_client_config "$output" mixed hijack '' "$id" "$user_id"
}

export_mihomo_client_config() (
  local output=${1:-$SBM_EXPORTS/mihomo-client.json} selected_node=${2:-} selected_user=${3:-}
  local node id user_id proxy proxies='[]' tmp
  mkdir -p "$(dirname "$output")" || return 1
  while IFS= read -r node; do
    id=$(jq -r '.id' <<<"$node") || return 1
    while IFS= read -r user_id; do
      if proxy=$(node_mihomo_client_outbound "$id" "$user_id"); then
        proxies=$(jq --argjson proxy "$proxy" '. + [$proxy]' <<<"$proxies") || return 1
      elif [[ -n "$selected_node" ]]; then return 1
      else log_warn "mihomo 配置已排除无法转换的节点：$id/$user_id。"; fi
    done < <(jq -r --arg user "$selected_user" '.users[]|select(if $user=="" then .enabled and (.id|startswith("guest-")|not) else .id==$user end)|.id' <<<"$node")
  done < <(jq -c --arg id "$selected_node" '.nodes[]?|select(if $id=="" then .enabled else .id==$id end)' "$SBM_STATE")
  [[ "$proxies" != '[]' ]] || { log_error '没有可导出的 mihomo 节点。'; return 1; }
  tmp=$(mktemp "$(dirname "$output")/.mihomo-client.XXXXXX") || return 1
  trap 'rm -f -- "$tmp"' EXIT
  jq -n --argjson proxies "$proxies" '{"mixed-port":2080,"allow-lan":false,mode:"rule","log-level":"warning",
    proxies:$proxies,"proxy-groups":[{name:"代理选择",type:"select",proxies:($proxies|map(.name))}],rules:["MATCH,代理选择"]}' >"$tmp" || return 1
  chmod 0600 "$tmp" && mv -f "$tmp" "$output" || return 1
  log_ok "已导出 mihomo 客户端配置：$output；JSON 可直接作为 YAML 导入。"
)
