#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# The functions and settings that depend on the proxy core are kept apart, in
# a file each repository writes for itself.
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%.sh}_engine.sh"

# A restart of the core cuts every connection. One that can wait (an update
# that only changed how the configuration is written) waits until the small
# hours in Beijing, or for the next change that needs a restart anyway.
SBM_RESTART_PENDING="${SBM_RESTART_PENDING:-$SBM_VAR/core-restart-pending}"

quiet_hours() { case "$(date -u +%H)" in 20|21) return 0;; esac; return 1; }

core_restart_quiet() {
  [[ -e "$SBM_RESTART_PENDING" ]] && quiet_hours || return 0
  with_lock runtime_services_reconcile 1
}

state_init_dirs() {
  mkdir -p "$SBM_ETC" "$SBM_GENERATED_DIR" "$SBM_SECRETS/nodes" "$SBM_SECRETS/users" "$SBM_CERTS" "$SBM_VAR" "$SBM_BACKUPS" "$SBM_EXPORTS" "$SBM_CACHE" "$SBM_RUN"
  chmod 0750 "$SBM_ETC" "$SBM_GENERATED_DIR" "$SBM_CERTS" 2>/dev/null || true
  chmod 0700 "$SBM_SECRETS/nodes" "$SBM_SECRETS/users" 2>/dev/null || true
  if group_exists "$SBM_SERVICE_USER"; then
    chown root:"$SBM_SERVICE_USER" "$SBM_SECRETS" 2>/dev/null || true
    chmod 0710 "$SBM_SECRETS" 2>/dev/null || true
  else
    chmod 0700 "$SBM_SECRETS" 2>/dev/null || true
  fi
  chmod 0750 "$SBM_VAR" "$SBM_BACKUPS" "$SBM_EXPORTS" "$SBM_CACHE" 2>/dev/null || true
}

# Migration, validation and the credential check depend only on the state
# content and the manager version: nothing to do when both match the last
# successful init (one sha256 instead of ~0.5 s of jq on every command).
state_ready() {
  local ready="$SBM_RUN/.state-ready" key
  [[ -s "$SBM_STATE" && -r "$ready" ]] || return 1
  key="$SBM_VERSION $(sha256sum "$SBM_STATE" 2>/dev/null | awk '{print $1}')"
  [[ "$(<"$ready")" == "$key" ]] || return 1
  SBM_STATE_VALIDATED="${SBM_STATE_VALIDATED:- } ${key#* } "
}

_state_init() {
  local upgrade_protocols=${1:-1}
  state_init_dirs
  if [[ ! -s "$SBM_STATE" ]]; then
    local tmp
    tmp=$(mktemp "$SBM_ETC/.state.XXXXXX")
    state_default_json >"$tmp"
    chmod 0600 "$tmp"
    mv "$tmp" "$SBM_STATE"
  fi
  local __ready="$SBM_RUN/.state-ready" __key
  ! state_ready || return 0
  state_migrate
  state_validate "$SBM_STATE" || return 1
  if [[ "$upgrade_protocols" == 1 && -x "$SBM_CORE_BIN" ]] && state_protocol_credentials_need_upgrade "$SBM_STATE"; then
    # state_init already holds the manager lock. Reuse the transactional
    # runner directly so no nested flock can deadlock this migration.
    _state_transaction_run protocol-credentials _state_upgrade_protocol_credentials || return 1
  fi
  # Only a full init (credential upgrade allowed) may mark the state ready.
  [[ "$upgrade_protocols" == 1 ]] || return 0
  __key="$SBM_VERSION $(sha256sum "$SBM_STATE" 2>/dev/null | awk '{print $1}')"
  (umask 077; printf '%s\n' "$__key" >"$__ready.$$" && mv -f "$__ready.$$" "$__ready") 2>/dev/null || rm -f "$__ready.$$" 2>/dev/null || true
}

# Commands that only read must not wait for a running operation.
state_init() {
  ! state_ready || return 0
  with_lock _state_init "$@"
}

state_protocol_credentials_need_upgrade() {
  jq -e 'any(.nodes[]?; (.protocol|IN("snell","shadowtls")) and (.credential_revision // 0)==0)' "$1" >/dev/null
}

# Called only inside a state transaction; secrets and live subscriptions are
# included in its rollback snapshot. Never regenerate keys for revision 1.
state_prepare_protocol_credentials() {
  local candidate=$1 node id protocol secret user_id mode tmp
  while IFS= read -r node; do
    id=$(jq -r '.id' <<<"$node"); protocol=$(jq -r '.protocol' <<<"$node")
    if [[ "$protocol" == shadowtls ]]; then
      secret=$(jq -n --arg key "$(ss2022_key 2022-blake3-aes-128-gcm)" '{shadowsocks_server_password:$key}') || return 1
      state_write_secret "$id" "$secret" || return 1
      while IFS= read -r user_id; do
        secret=$(state_get_user_secret "$id" "$user_id") || return 1
        secret=$(jq --arg key "$(ss2022_key 2022-blake3-aes-128-gcm)" '.shadowsocks_password=$key' <<<"$secret") || return 1
        state_write_user_secret "$id" "$user_id" "$secret" || return 1
      done < <(jq -r '.users[].id' <<<"$node")
      log_warn "ShadowTLS 节点 $id 已补齐 Shadowsocks 2022 内层；请重新导入分享链接或刷新订阅。"
    else
      secret=$(state_get_secret "$id") || return 1
      # A legacy single-user node may have deleted former users, so the old
      # PSK cannot be assumed private even when the current user count is one.
      secret=$(jq --arg psk "$(random_password 24)" '.psk=$psk' <<<"$secret") || return 1
      state_write_secret "$id" "$secret" || return 1
      log_warn "Snell 节点 $id 已更换旧 PSK 并固定认证模式；全部用户需要重新导入配置。"
    fi
    mode=$(jq -r '.credential_mode // (if (.users|length)>1 then "multi" else "single" end)' <<<"$node")
    tmp=$(mktemp "$SBM_RUN/credential-state.XXXXXX") || return 1
    if ! jq --arg id "$id" --arg mode "$mode" '(.nodes[]|select(.id==$id)) |=
      (.credential_revision=1 | if .protocol=="snell" then .credential_mode=$mode else . end)' "$candidate" >"$tmp"; then
      rm -f "$tmp"; return 1
    fi
    chmod 0600 "$tmp" && must_mv "$tmp" "$candidate" || { rm -f "$tmp"; return 1; }
  done < <(jq -c '.nodes[]? | select((.protocol|IN("snell","shadowtls")) and (.credential_revision // 0)==0)' "$candidate")
}

_state_upgrade_protocol_credentials() {
  local candidate
  candidate=$(state_candidate) || return 1
  cp "$SBM_STATE" "$candidate" || { rm -f "$candidate"; return 1; }
  if ! state_prepare_protocol_credentials "$candidate" || ! apply_candidate_state "$candidate" protocol-credentials; then
    rm -f "$candidate"; return 1
  fi
  rm -f "$candidate"
}

state_migrate() {
  local version backup
  version=$(jq -r '.schema_version // empty' "$SBM_STATE" 2>/dev/null || true)
  case "$version" in
    2) state_normalize_v2; return 0 ;;
    1)
      backup=$(snapshot_create schema-v1)
      if ! state_migrate_v1_to_v2; then
        snapshot_restore "$backup" || true
        die "状态 schema v1 → v2 迁移失败；已尝试恢复快照：$backup"
      fi
      rm -rf -- "$backup" || return 1
      log_ok '状态已从 schema v1 迁移到 v2。'
      ;;
    '') die "状态文件缺少 schema_version，无法自动迁移：$SBM_STATE" ;;
    *) die "不支持的状态版本 $version；当前管理器仅支持 schema_version 1/2。" ;;
  esac
}

state_normalize_v2() { state_normalize_v2_file "$SBM_STATE"; }

# Run one validator in the background; results are checked in order later.
_state_validate_spawn() {
  declare -F "$1" >/dev/null 2>&1 || return 0
  ( "$1" "$__sv_f" ) >/dev/null 2>&1 & __sv_pids+=($!); __sv_names+=("$1"); __sv_msgs+=("$2")
}

state_validate() {
  local f=$1 __sv_f=$1
  # One full validation per state content per process: an operation checks the
  # same candidate several times (init, install, render).
  local __sv_key
  __sv_key=$(sha256sum "$f" 2>/dev/null | awk '{print $1}') || __sv_key=''
  if [[ -n "$__sv_key" && "${SBM_STATE_VALIDATED:-}" == *" $__sv_key "* ]]; then return 0; fi
  # The validators are independent jq programs; run them concurrently and
  # report the first failure in the original order with its own message.
  local -a __sv_pids=() __sv_names=() __sv_msgs=() __sv_rc=()
  local __sv_i
  _state_validate_spawn shaping_validate_state '整形设置无效。'
  _state_validate_spawn substore_validate_state 'Sub-Store 状态无效。'
  _state_validate_spawn tunnel_routes_validate 'Tunnel 路由状态无效。'
  _state_validate_spawn traffic_groups_validate '共享配额状态无效。'
  _state_validate_spawn node_expiry_validate_state '到期策略状态无效。'
  _state_validate_spawn user_limits_validate_state '用户限额状态无效。'
  _state_validate_spawn xray_routing_validate_state 'Xray 路由状态无效。'
  _state_validate_spawn telegram_bot_validate_state 'Telegram 机器人状态无效。'
  _state_validate_spawn guest_validate_state '分享用户状态无效。'
  _state_validate_spawn state_validate_schema "状态文件结构无效或字段不符合 schema v2：$f"
  _state_validate_spawn reality_site_validate_state ''
  _state_validate_spawn reality_origin_validate_state ''
  for __sv_i in "${!__sv_pids[@]}"; do
    if wait "${__sv_pids[$__sv_i]}"; then __sv_rc[$__sv_i]=0; else __sv_rc[$__sv_i]=1; fi
  done
  for __sv_i in "${!__sv_pids[@]}"; do
    (( __sv_rc[$__sv_i] == 0 )) && continue
    # Re-run in the foreground so the validator prints its detailed message.
    "${__sv_names[$__sv_i]}" "$f" || true
    [[ -n "${__sv_msgs[$__sv_i]}" ]] && die "${__sv_msgs[$__sv_i]}"
    return 1
  done
  [[ -z "$__sv_key" ]] || SBM_STATE_VALIDATED="${SBM_STATE_VALIDATED:- } $__sv_key "
}

state_candidate() {
  mktemp "$SBM_RUN/state.candidate.XXXXXX"
}

state_node_exists() { jq -e --arg id "$1" '.nodes[]? | select(.id==$id)' "$SBM_STATE" >/dev/null; }

state_get_node() { jq -c --arg id "$1" '.nodes[]? | select(.id==$id)' "$SBM_STATE"; }

state_list_nodes() { jq -c '.nodes[]?' "$SBM_STATE"; }

# A node whose users are all suspended by limits stays enabled but is not served.
state_enabled_nodes() { jq -c '.nodes[]? | select(.enabled==true and any(.users[]?; .enabled==true))' "$1"; }

state_enabled_count() {
  local state=${1:-$SBM_STATE}
  jq '[.nodes[]? | select(.enabled==true)] | length' "$state"
}

state_secret_path() { printf '%s/nodes/%s.json\n' "$SBM_SECRETS" "$1"; }

state_get_secret() {
  local id=$1 path
  path=$(state_secret_path "$id")
  [[ -r "$path" ]] || die "节点密钥文件不存在：$path"
  jq -c . "$path"
}

state_user_secret_dir() { printf '%s/users/%s\n' "$SBM_SECRETS" "$1"; }

state_user_secret_path() { printf '%s/users/%s/%s.json\n' "$SBM_SECRETS" "$1" "$2"; }

state_get_user_secret() {
  local node_id=$1 user_id=$2 path
  path=$(state_user_secret_path "$node_id" "$user_id")
  [[ -r "$path" ]] || die "用户密钥文件不存在：$path"
  jq -c . "$path"
}

state_write_user_secret() {
  local node_id=$1 user_id=$2 json=$3 dir path tmp
  dir=$(state_user_secret_dir "$node_id"); path=$(state_user_secret_path "$node_id" "$user_id")
  mkdir -p "$dir"; chmod 0700 "$dir"
  tmp=$(mktemp "$dir/.${user_id}.XXXXXX")
  if ! printf '%s\n' "$json" | jq . >"$tmp"; then rm -f "$tmp"; return 1; fi
  chmod 0600 "$tmp" || { rm -f "$tmp"; return 1; }
  must_mv -f "$tmp" "$path" || { rm -f "$tmp"; return 1; }
}

state_get_user() { jq -c --arg nid "$1" --arg uid "$2" '.nodes[]? | select(.id==$nid) | .users[]? | select(.id==$uid)' "$SBM_STATE"; }

state_user_exists() { [[ -n $(state_get_user "$1" "$2") ]]; }

state_write_secret() {
  local id=$1 json=$2 path tmp
  path=$(state_secret_path "$id")
  tmp=$(mktemp "$SBM_SECRETS/nodes/.${id}.XXXXXX")
  if ! printf '%s\n' "$json" | jq . >"$tmp"; then rm -f "$tmp"; return 1; fi
  chmod 0600 "$tmp" || { rm -f "$tmp"; return 1; }
  must_mv "$tmp" "$path" || { rm -f "$tmp"; return 1; }
}

state_unique_id() {
  local base=$1 i=1 candidate
  candidate=$base
  while state_node_exists "$candidate"; do ((i++)); candidate="${base}-${i}"; done
  printf '%s\n' "$candidate"
}

state_update_timestamp() {
  local file=$1 tmp
  tmp=$(mktemp "$SBM_RUN/state.ts.XXXXXX")
  if ! jq --arg now "$(now_iso)" --arg v "$SBM_VERSION" '.updated_at=$now | .manager_version=$v' "$file" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  chmod 0600 "$tmp" || { rm -f "$tmp"; return 1; }
  must_mv "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}

snapshot_create() (
  local reason=${1:-manual} stamp dir complete=0
  stamp=$(now_stamp) || return 1
  mkdir -p "$SBM_BACKUPS/snapshots" || return 1
  dir=$(mktemp -d "$SBM_BACKUPS/snapshots/${stamp}-${reason//[^a-zA-Z0-9._-]/_}.XXXXXX") || return 1
  trap '(( complete )) || rm -rf -- "$dir"' EXIT
  chmod 0700 "$dir" || return 1
  if [[ "$SBM_SKIP_INIT" != "1" ]] && declare -F traffic_checkpoint_unlocked >/dev/null 2>&1 \
    && jq -e '.schema_version==2 and all(.nodes[]?; (.traffic.reset_day // 0) >= 1)' "$SBM_STATE" >/dev/null 2>&1; then
    traffic_checkpoint_unlocked || log_warn '创建临时快照前无法同步流量用量。'
  fi
  [[ ! -f "$SBM_STATE" ]] || cp -a "$SBM_STATE" "$dir/state.json" || return 1
  [[ ! -f "$SBM_CONFIG" ]] || cp -a "$SBM_CONFIG" "$dir/config.json" || return 1
  touch "$dir/dual-core-snapshot" || return 1
  printf '%s\n' "$$" >"$dir/.operation-pid" || return 1
  [[ ! -d "$SBM_SECRETS" ]] || cp -a "$SBM_SECRETS" "$dir/secrets" || return 1
  [[ ! -d "$SBM_CERTS" ]] || cp -a "$SBM_CERTS" "$dir/certs" || return 1
  [[ ! -d "$SBM_SUBSCRIPTIONS" ]] || cp -a "$SBM_SUBSCRIPTIONS" "$dir/subscriptions" || return 1
  [[ ! -f "$SBM_TRAFFIC_USAGE" ]] || cp -a "$SBM_TRAFFIC_USAGE" "$dir/traffic-usage.json" || return 1
  if [[ "$reason" == *restore* ]] && declare -F substore_backup_payload >/dev/null 2>&1; then
    substore_backup_payload "$dir/substore" || return 1
    touch "$dir/substore-restore-scope" || return 1
  fi
  complete=1
  printf '%s\n' "$dir"
)

snapshot_restore_payload() {
  local snapshot=$1 path tmp
  [[ -d "$snapshot" ]] || return 1
  if [[ -d "$snapshot/secrets" ]]; then
    tmp="$SBM_SECRETS.rollback.$$"
    rm -rf -- "$tmp" || return 1 || return 1 || return 1 || return 1
    cp -a "$snapshot/secrets" "$tmp" || return 1
    rm -rf -- "$SBM_SECRETS" || return 1 || return 1
    mv -f -- "$tmp" "$SBM_SECRETS" || return 1 || return 1
  elif [[ -d "$snapshot/node-secrets" ]]; then
    tmp="$SBM_SECRETS.rollback.$$"
    rm -rf -- "$tmp" || return 1 || return 1 || return 1 || return 1
    mkdir -p "$tmp" || return 1
    cp -a "$snapshot/node-secrets" "$tmp/nodes" || return 1
    rm -rf -- "$SBM_SECRETS" || return 1 || return 1
    mv -f -- "$tmp" "$SBM_SECRETS" || return 1 || return 1
  fi
  if [[ -d "$snapshot/certs" ]]; then
    tmp="$SBM_CERTS.rollback.$$"
    rm -rf -- "$tmp" || return 1 || return 1 || return 1 || return 1
    cp -a "$snapshot/certs" "$tmp" || return 1
    rm -rf -- "$SBM_CERTS" || return 1
    mv -f -- "$tmp" "$SBM_CERTS" || return 1
  fi
  if [[ -d "$snapshot/subscriptions" ]]; then
    tmp="$SBM_SUBSCRIPTIONS.rollback.$$"
    rm -rf -- "$tmp" || return 1 || return 1 || return 1 || return 1
    cp -a "$snapshot/subscriptions" "$tmp" || return 1
    rm -rf -- "$SBM_SUBSCRIPTIONS" || return 1
    mv -f -- "$tmp" "$SBM_SUBSCRIPTIONS" || return 1
  fi
  if [[ -f "$snapshot/traffic-usage.json" ]]; then
    install -m 0600 "$snapshot/traffic-usage.json" "$SBM_TRAFFIC_USAGE" || return 1
  else
    rm -f "$SBM_TRAFFIC_USAGE" || return 1
  fi
  if [[ -f "$snapshot/substore-restore-scope" ]]; then
    if [[ "$SBM_SKIP_INIT" != 1 ]] && service_exists "$SBM_SUBSTORE_SERVICE"; then service_stop "$SBM_SUBSTORE_SERVICE" || return 1; fi
    rm -rf "$SBM_SUBSTORE_DIR/app" "$SBM_SUBSTORE_DIR/data"
    if [[ -d "$snapshot/substore" ]]; then mkdir -p "$SBM_SUBSTORE_DIR" && cp -a "$snapshot/substore/app" "$snapshot/substore/data" "$SBM_SUBSTORE_DIR/" || return 1; fi
  fi
  state_init_dirs || return 1
  return 0
}

snapshot_restore() {
  local snapshot=$1 changed=1
  [[ -d "$snapshot" ]] || return 1
  [[ ! -f "$snapshot/config.json" || ! -f "$SBM_CONFIG" ]] || ! cmp -s "$snapshot/config.json" "$SBM_CONFIG" || changed=0
  [[ ! -f "$snapshot/force-core-restart" ]] || changed=1
  if [[ ! -f "$snapshot/caddy-package/package.json" && -f "$snapshot/state.json" && -f "$SBM_STATE" ]] \
    && [[ $(jq -Sc '.caddy // null' "$snapshot/state.json") != "$(jq -Sc '.caddy // null' "$SBM_STATE")" ]]; then
    log_error '快照对应的 Caddy 程序版本与当前不同，请先使用 sb caddy rollback 对齐版本。'; return 1
  fi
  if [[ "$SBM_SKIP_INIT" != "1" ]] && declare -F nginx_stream_reconcile >/dev/null 2>&1 && service_exists "$SBM_NGINX_STREAM_SERVICE"; then
    # Stops the shared port only when it moves or goes away.
    if [[ -f "$snapshot/state.json" ]]; then nginx_stream_prepare_transition "$snapshot/state.json" || true; fi
  fi
  [[ ! -f "$snapshot/state.json" ]] || cp -a "$snapshot/state.json" "$SBM_STATE" || return 1
  if [[ -f "$snapshot/config.json" ]]; then cp -a "$snapshot/config.json" "$SBM_CONFIG" || return 1
  elif [[ -f "$snapshot/dual-core-snapshot" ]]; then rm -f "$SBM_CONFIG" || return 1; fi
  snapshot_restore_payload "$snapshot" || return 1
  if declare -F caddy_package_restore >/dev/null 2>&1; then
    caddy_package_restore "$snapshot" || { log_error 'Caddy 包管理恢复未完成，保留快照供恢复。'; return 1; }
  fi
  if declare -F website_mux_rollback >/dev/null 2>&1; then
    website_mux_rollback "$snapshot" || { log_error '网站配置恢复失败，请检查本次快照中的 website-files。'; return 1; }
  fi
  if declare -F caddy_restart_restored >/dev/null 2>&1; then caddy_restart_restored "$snapshot" || return 1; fi
  if [[ -f "$SBM_STATE" ]]; then
    state_migrate || return 1
    state_validate "$SBM_STATE"
  fi
  if [[ "$SBM_SKIP_INIT" != "1" ]]; then runtime_services_reconcile "$changed" || return 1; fi
  if [[ "$SBM_SKIP_INIT" != "1" ]] && declare -F traffic_reconcile_unlocked >/dev/null 2>&1; then
    traffic_reconcile_unlocked 0 || return 1
  fi
  if declare -F nginx_stream_reconcile >/dev/null 2>&1; then
    nginx_stream_reconcile || return 1
  fi
  if declare -F subscription_reconcile >/dev/null 2>&1; then
    subscription_reconcile 1 || return 1
  fi
  if [[ -f "$snapshot/substore-restore-scope" ]] && declare -F substore_reconcile >/dev/null 2>&1; then substore_reconcile 1 || return 1; fi
  if declare -F manager_auto_reconcile >/dev/null 2>&1; then manager_auto_reconcile || return 1; fi
}

_state_transaction_run() {
  local reason=$1 fn=$2 backup rc=0 tunnel=''
  shift 2
  backup=$(snapshot_create "pre-$reason") || return 1
  if declare -F tunnel_running_mark >/dev/null 2>&1; then tunnel=$(tunnel_running_mark || true); fi
  if (
    export SBM_OPERATION_SNAPSHOT="$backup"
    "$fn" "$@" || exit "$?"
    if declare -F subscription_refresh_live >/dev/null 2>&1; then subscription_refresh_live || exit 1; fi
  ); then
    rm -rf -- "$backup" || return 1
    snapshot_prune
    # Keep the central Sub-Store source in step with this server's nodes.
    if declare -F substore_remote_auto_push >/dev/null 2>&1; then substore_remote_auto_push; fi
    return 0
  else
    rc=$?
  fi
  log_error "操作 $reason 失败，正在恢复完整状态。"
  local restored=1
  if [[ -s "$backup/cloudflare-dns.json" ]] && declare -F cloudflare_dns_rollback >/dev/null 2>&1; then
    cloudflare_dns_rollback "$backup" || { restored=0; log_error 'Cloudflare DNS 清理失败；本地状态仍会回滚，请核对上方记录日志。'; }
  fi
  snapshot_restore "$backup" || restored=0
  if declare -F tunnel_reconcile_after_rollback >/dev/null 2>&1; then
    tunnel_reconcile_after_rollback "$tunnel" || restored=0
  fi
  if (( restored )); then rm -rf -- "$backup"
  else
    touch "$backup/.recovery-pending"
    log_error "自动恢复未完成，临时恢复记录最多保留 23 小时：$backup"
  fi
  return "$rc"
}

with_state_transaction() {
  local reason=$1 fn=$2
  shift 2
  with_lock _state_transaction_run "$reason" "$fn" "$@"
}

snapshot_prune() {
  local directory pid
  [[ -d "$SBM_BACKUPS/snapshots" ]] || return 0
  while IFS= read -r -d '' directory; do
    [[ "$directory" != "${SBM_OPERATION_SNAPSHOT:-}" ]] || continue
    [[ ! -f "$directory/.recovery-pending" ]] || continue
    pid=$(cat "$directory/.operation-pid" 2>/dev/null || true)
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then continue; fi
    rm -rf -- "$directory" || return 1
  done < <(find "$SBM_BACKUPS/snapshots" -mindepth 1 -maxdepth 1 -type d -print0)
}

state_install_candidate() {
  local candidate=$1 config=$2 reason=${3:-change} backup own_snapshot=0 rc=0
  state_validate "$candidate" && state_update_timestamp "$candidate" || return 1
  backup=${SBM_OPERATION_SNAPSHOT:-}
  if [[ -z "$backup" || ! -d "$backup" ]]; then
    backup=$(snapshot_create "$reason") || return 1
    own_snapshot=1
  fi
  if _state_install_candidate_files "$candidate" "$config" "$backup"; then
    if (( own_snapshot )); then rm -rf -- "$backup" || return 1; fi
    snapshot_prune
    return 0
  else rc=$?; fi
  log_error '运行时变更未完成，正在恢复本次状态与核心配置。'
  if snapshot_restore "$backup"; then
    if (( own_snapshot )); then rm -rf -- "$backup"; fi
  else
    touch "$backup/.recovery-pending"
    log_error "自动恢复未完成，临时恢复记录最多保留 23 小时：$backup"
  fi
  return "$rc"
}

_state_install_candidate_files() {
  local candidate=$1 config=$2 backup=$3
  local state_tmp config_tmp changed=1
  state_tmp="${SBM_STATE}.new.$$"; config_tmp="${SBM_CONFIG}.new.$$"
  [[ ! -f "$SBM_CONFIG" ]] || ! cmp -s "$config" "$SBM_CONFIG" || changed=0
  if declare -F website_mux_prepare >/dev/null 2>&1; then website_mux_prepare "$candidate" "$backup" || return 1; fi
  if declare -F nginx_stream_prepare_transition >/dev/null 2>&1; then nginx_stream_prepare_transition "$candidate" || return 1; fi
  if [[ "$SBM_SKIP_INIT" != "1" ]] && declare -F traffic_checkpoint_unlocked >/dev/null 2>&1; then
    traffic_checkpoint_unlocked || return 1
  fi
  if ! { must_install -m 0600 "$candidate" "$state_tmp" && must_install -m 0640 "$config" "$config_tmp" \
    && set_group_if_exists "$SBM_SERVICE_USER" "$config_tmp"; }; then
    rm -f "$state_tmp" "$config_tmp"; return 1
  fi
  if ! { must_mv -f "$state_tmp" "$SBM_STATE" && must_mv -f "$config_tmp" "$SBM_CONFIG"; }; then
    rm -f "$state_tmp" "$config_tmp"; return 1
  fi
  runtime_services_reconcile "$changed" || return 1
  if [[ "$SBM_SKIP_INIT" != "1" ]] && declare -F traffic_reconcile_unlocked >/dev/null 2>&1; then
    traffic_reconcile_unlocked 0 || return 1
  fi
  if declare -F nginx_stream_reconcile >/dev/null 2>&1; then nginx_stream_reconcile || return 1; fi
  if declare -F website_mux_reconcile >/dev/null 2>&1; then website_mux_reconcile || return 1; fi
}
