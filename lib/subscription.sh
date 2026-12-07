#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# The functions and settings that depend on the proxy core are kept apart, in
# a file each repository writes for itself.
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%.sh}_engine.sh"

subscription_duration_seconds() {
  local value=$1 number unit
  [[ "$value" =~ ^([1-9][0-9]{0,4})([hd])$ ]] || die '有效期格式应为 24h 或 7d（最多五位数字）。'
  number=${BASH_REMATCH[1]}; unit=${BASH_REMATCH[2]}
  [[ "$unit" == h ]] && printf '%s\n' "$((number * 3600))" || printf '%s\n' "$((number * 86400))"
}

# Several tokens may serve the same user; build once per refresh and copy.
declare -gA SBM_USER_BUNDLE_BUILT=()

subscription_refresh_user_bundle() {
  local bundle=$1 node_id=$2 user_id=$3 key="$2:$3" source
  source=${SBM_USER_BUNDLE_BUILT[$key]:-}
  if [[ -n "$source" && -s "$source" && "$source" != "$bundle" ]]; then
    cp -p "$source" "$bundle.tmp" && mv -f "$bundle.tmp" "$bundle" || { rm -f "$bundle.tmp"; return 1; }
    return 0
  fi
  subscription_user_bundle_current "$bundle" "$node_id" "$user_id" || subscription_build_bundle "$bundle" "$node_id" "$user_id" || return 1
  SBM_USER_BUNDLE_BUILT[$key]=$bundle
}

subscription_user_bundle_current() {
  local bundle=$1 fingerprint
  [[ -s "$bundle" ]] || return 1
  fingerprint=$(subscription_user_fingerprint "$2" "$3") || return 1
  jq -e --arg f "$fingerprint" '.fingerprint==$f' "$bundle" >/dev/null 2>&1
}

# Usage changes without a state change; refresh only user-scoped bundles.
subscription_refresh_user_bundles() {
  local meta node_id user_id now
  SBM_USER_BUNDLE_BUILT=()
  [[ -d "$SBM_SUBSCRIPTIONS" ]] || return 0
  now=$(date +%s)
  for meta in "$SBM_SUBSCRIPTIONS"/*.meta.json; do
    [[ -f "$meta" ]] || continue
    user_id=$(jq -r --argjson now "$now" 'select(.expires_at_epoch==null or .expires_at_epoch>$now) | .user_id // ""' "$meta") || continue
    [[ -n "$user_id" ]] || continue
    node_id=$(jq -r '.node_id' "$meta")
    state_user_exists "$node_id" "$user_id" || continue
    subscription_refresh_user_bundle "${meta%.meta.json}.user.json" "$node_id" "$user_id" || log_warn "用户订阅刷新失败：$node_id/$user_id"
  done
}

subscription_write_service() {
  local python unit backend
  if ! command_exists python3 && ! command_exists python && declare -F dependency_require_feature >/dev/null 2>&1; then
    dependency_require_feature subscription || die '订阅服务需要 python3；请运行 sb deps install subscription。'
  fi
  python=$(command -v python3 || command -v python || true)
  [[ -n "$python" ]] || die '订阅服务需要 python3。'
  backend=$(effective_init_system)
  mkdir -p "$SBM_SUBSCRIPTIONS"
  chown root:"$SBM_SERVICE_USER" "$SBM_SUBSCRIPTIONS" 2>/dev/null || true
  chmod 0750 "$SBM_SUBSCRIPTIONS"
  case "$backend" in
    systemd)
      unit="$SBM_SYSTEMD_DIR/$SBM_SUBSCRIPTION_SERVICE"
      mkdir -p "$SBM_SYSTEMD_DIR"
      cat >"$unit" <<EOF_UNIT
[Unit]
Description=sb-manager loopback subscription service
After=network.target

[Service]
Type=simple
User=$SBM_SERVICE_USER
Group=$SBM_SERVICE_USER
ExecStart=$python $SBM_LIB/libexec/subscription_server.py --root $SBM_SUBSCRIPTIONS --listen 127.0.0.1 --port $SBM_SUBSCRIPTION_PORT
Restart=on-failure
RestartSec=3s
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
ReadOnlyPaths=$SBM_SUBSCRIPTIONS $SBM_LIB
TasksMax=128
MemoryMax=128M
UMask=0027

[Install]
WantedBy=multi-user.target
EOF_UNIT
      chmod 0644 "$unit"
      ;;
    openrc)
      write_openrc_supervised_service "$SBM_OPENRC_DIR/$(service_native_name "$SBM_SUBSCRIPTION_SERVICE")" \
        'sb-manager subscription' 'sb-manager loopback subscription service' "$python" \
        "$SBM_LIB/libexec/subscription_server.py --root $SBM_SUBSCRIPTIONS --listen 127.0.0.1 --port $SBM_SUBSCRIPTION_PORT" \
        "$SBM_SERVICE_USER" "$SBM_LOG_DIR/subscription.log" "$SBM_LOG_DIR/subscription.err.log" 'after firewall'
      ;;
  esac
}

subscription_reconcile() {
  local start=${1:-1} backend
  if ! find "$SBM_SUBSCRIPTIONS" -maxdepth 1 -type f -name '*.meta.json' -print -quit 2>/dev/null | pipe_has .; then
    if [[ "$SBM_SKIP_INIT" != 1 ]] && service_exists "$SBM_SUBSCRIPTION_SERVICE"; then
      backend=$(effective_init_system)
      service_disable "$SBM_SUBSCRIPTION_SERVICE" || true
      service_stop "$SBM_SUBSCRIPTION_SERVICE" || true
      case "$backend" in
        systemd) rm -f "$SBM_SYSTEMD_DIR/$SBM_SUBSCRIPTION_SERVICE" ;;
        openrc) rm -f "$SBM_OPENRC_DIR/$(service_native_name "$SBM_SUBSCRIPTION_SERVICE")" ;;
      esac
      service_reload_manager || true
    fi
    return 0
  fi
  subscription_write_service
  [[ "$SBM_SKIP_INIT" == 1 || "$start" != 1 ]] && return 0
  service_reload_manager
  service_enable "$SBM_SUBSCRIPTION_SERVICE"
  service_restart "$SBM_SUBSCRIPTION_SERVICE"
  service_wait_active "$SBM_SUBSCRIPTION_SERVICE" 20 || return 1
}

subscription_create() {
  [[ ${SBM_DRY_RUN:-0} == 0 ]] || usage_die '订阅创建不接受 --dry-run。'
  with_lock _subscription_create "$@"
}

subscription_list() {
  local json=${1:-0} meta now id mode expires status
  now=$(date +%s)
  if [[ "$json" == 1 ]]; then
    for meta in "$SBM_SUBSCRIPTIONS"/*.meta.json; do
      [[ -f "$meta" ]] || continue
      id=$(jq -r '.id' "$meta"); mode=$(jq -r '.mode' "$meta"); expires=$(jq -r '.expires_at_epoch' "$meta")
      status=$(subscription_meta_status "$meta" "$now")
      jq --arg status "$status" '{id,mode,live:(.live // false),expires_at_epoch,status:$status} + (if .user_id then {user:(.node_id+":"+.user_id)} else {} end)' "$meta"
    done | jq -s .
    return $?
  fi
  printf '%-14s %-8s %-14s %s\n' ID MODE EXPIRES_EPOCH STATUS
  for meta in "$SBM_SUBSCRIPTIONS"/*.meta.json; do
    [[ -f "$meta" ]] || continue
    id=$(jq -r '.id' "$meta"); mode=$(jq -r '.mode' "$meta"); expires=$(jq -r '.expires_at_epoch' "$meta")
    status=$(subscription_meta_status "$meta" "$now")
    [[ "$expires" != null ]] || expires='never'
    printf '%-14s %-8s %-14s %s (%s)\n' "$id" "$mode" "$expires" "$status" "$(jq -r 'if .live then "live" else "snapshot" end' "$meta")"
  done
}

subscription_meta_status() {
  jq -r --argjson now "$2" '
    if .live==true and .expires_at_epoch==null then "active"
    elif (.expires_at_epoch|type)=="number" then
      if .expires_at_epoch>$now then "active" else "expired" end
    else "invalid" end' "$1"
}

_subscription_revoke() {
  local token=$1 digest meta match=''
  if [[ "$token" =~ ^[a-f0-9]{12}$ ]]; then
    for meta in "$SBM_SUBSCRIPTIONS"/*.meta.json; do
      [[ -f "$meta" ]] || continue
      if [[ $(jq -r '.id' "$meta") == "$token" ]]; then
        [[ -z "$match" ]] || usage_die '订阅 ID 不唯一，请使用完整令牌。'
        match=${meta##*/}; match=${match%.meta.json}
      fi
    done
    [[ -n "$match" ]] || usage_die '订阅 ID 不存在。'
    digest=$match
  else digest=$(printf '%s' "$token" | sha256sum | awk '{print $1}'); fi
  [[ -f "$SBM_SUBSCRIPTIONS/$digest.meta.json" ]] || die '订阅令牌不存在。'
  rm -f "$SBM_SUBSCRIPTIONS/$digest.meta.json" "$SBM_SUBSCRIPTIONS/$digest.profile.json" "$SBM_SUBSCRIPTIONS/$digest.substore.txt" "$SBM_SUBSCRIPTIONS/$digest.bundle.json" "$SBM_SUBSCRIPTIONS/$digest.user.json"
  log_ok "订阅已撤销：${digest:0:12}"
}

subscription_revoke() {
  [[ ${SBM_DRY_RUN:-0} == 0 ]] || usage_die '订阅撤销不接受 --dry-run。'
  with_lock _subscription_revoke "$@"
}

subscription_status() {
  subscription_list "${1:-0}"
  [[ ${1:-0} == 1 ]] && return 0
  if [[ "$SBM_SKIP_INIT" != 1 ]] && service_exists "$SBM_SUBSCRIPTION_SERVICE"; then service_status_text "$SBM_SUBSCRIPTION_SERVICE" || true; fi
}

# Optional remark template for user subscriptions (3x-ui remarkTemplate).
# Variables: {name} {node} {user} {used} {total} {remaining} {days} {expire}.
# Applied to the #fragment of share links; vmess:// keeps its embedded name.
subscription_apply_remark() {
  local file=$1 node_id=$2 user_id=$3 userinfo=$4 template name remark tmp
  template=$(jq -r '.settings.subscription_remark // ""' "$SBM_STATE")
  [[ -n "$template" && -s "$file" ]] || return 0
  name=$(jq -r --arg n "$node_id" '.nodes[]|select(.id==$n)|.name' "$SBM_STATE")
  remark=$(jq -rn --arg t "$template" --arg name "$name" --arg node "$node_id" --arg user "$user_id" --argjson i "$userinfo" --argjson now "$(date +%s)" '
    def size: if . <= 0 then "0" else (. / 1073741824 * 100 | round / 100 | tostring) + "G" end;
    ($i.upload + $i.download) as $used |
    {name:$name, node:$node, user:$user, used:($used|size),
     total:(if $i.total > 0 then ($i.total|size) else "不限" end),
     remaining:(if $i.total > 0 then (([$i.total - $used, 0]|max)|size) else "不限" end),
     days:(if $i.expire > 0 then ((($i.expire - $now) / 86400 | ceil | [., 0] | max)|tostring) else "∞" end),
     expire:(if $i.expire > 0 then ($i.expire|strftime("%Y-%m-%d")) else "永久" end)} as $v |
    reduce ($v|to_entries[]) as $e ($t; gsub("\\{" + $e.key + "\\}"; $e.value)) | @uri')
  tmp=$(mktemp "$file.XXXXXX") || return 1
  awk -v r="$remark" '/^vmess:\/\// {print; next} { sub(/#.*$/, ""); print $0 "#" r }' "$file" >"$tmp" && mv -f "$tmp" "$file"
}

subscription_remark_cli() {
  local action=${1:-show} template candidate
  case "$action" in
    show) jq -r '.settings.subscription_remark // "（未设置）"' "$SBM_STATE";;
    set|clear)
      require_root
      if [[ "$action" == set ]]; then
        template=${2:?用法：sb subscription remark set '{name} | 剩余 {remaining} | {days} 天'}
        (( ${#template} <= 120 )) && [[ "$template" != *$'\n'* ]] || die '模板须为一行且不超过 120 个字符。'
      else template=''; fi
      _subscription_remark_set() {
        candidate=$(state_candidate) || return 1
        jq --arg t "$1" 'if $t=="" then .settings|=del(.subscription_remark) else .settings.subscription_remark=$t end' "$SBM_STATE" >"$candidate" || { rm -f "$candidate"; return 1; }
        apply_candidate_state "$candidate" subscription-remark || { rm -f "$candidate"; return 1; }
        rm -f "$candidate"
        if declare -F subscription_refresh_user_bundles >/dev/null 2>&1; then subscription_refresh_user_bundles || true; fi
      }
      with_state_transaction subscription-remark _subscription_remark_set "$template" || return 1
      log_ok "订阅备注模板：${template:-已清除}";;
    *) usage_die "用法：sb subscription remark show|set TEMPLATE|clear（变量 {name} {node} {user} {used} {total} {remaining} {days} {expire}）";;
  esac
}
