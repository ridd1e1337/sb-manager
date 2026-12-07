#!/usr/bin/env bash
# shellcheck shell=bash
# Core-specific part of manager.sh (which loads this file); what is shared with
# xray-manager is in manager.sh.

manager_auto_run() (
  require_root
  require_command jq
  [[ ${SBM_DRY_RUN:-0} != 1 ]] || usage_die '自动更新执行不支持 --dry-run；可使用 sb update --check。'
  local scheduled=${1:-0} day started slot hour minute last='' rc=0
  manager_auto_enabled || { [[ "$scheduled" == 1 ]] || log_info '自动更新已关闭；立即手动更新可运行 sb update。'; exit 0; }
  manager_update_lock || { log_info '已有脚本更新正在运行，本次跳过。'; exit 0; }
  manager_auto_enabled || exit 0
  day=$(date +%F)
  if [[ "$scheduled" == 1 ]]; then
    slot=$(jq -er '.settings.manager_update_minute | select(type=="number" and floor==. and .>=0 and .<180)' "$SBM_STATE") || exit 1
    hour=$(date +%H); minute=$(date +%M)
    (( 10#$hour * 60 + 10#$minute >= 180 + slot )) || exit 0
    [[ ! -f "$SBM_VAR/updates/manager.json" ]] || last=$(jq -r '.day // ""' "$SBM_VAR/updates/manager.json") || exit 1
    [[ "$last" != "$day" ]] || exit 0
  fi
  mkdir -p "$SBM_VAR/updates" || exit 1
  chmod 0700 "$SBM_VAR/updates" || exit 1
  started=$(now_iso)
  # Persist the attempt before downloading: a failure or interruption is not
  # retried every 15 minutes. An operator can explicitly run it again.
  manager_auto_record "$day" "$started" started null || exit 1
  if [[ -f "$SBM_VAR/updates/manager.log" ]]; then
    mv -f "$SBM_VAR/updates/manager.log" "$SBM_VAR/updates/manager.previous.log" || exit 1
  fi
  umask 077
  printf '%s 自动更新管理脚本与受管 Caddy\n' "$started" >"$SBM_VAR/updates/manager.log" || exit 1
  log_info "正在更新脚本与受管 Caddy，详情：$SBM_VAR/updates/manager.log"
  if _manager_update_components 1 >>"$SBM_VAR/updates/manager.log" 2>&1; then
    manager_auto_record "$day" "$started" success 0 || exit 1
    log_ok "脚本与受管 Caddy 更新完成，管理器版本：$(cat "$SBM_LIB/VERSION")。"
  else
    rc=$?
    manager_auto_record "$day" "$started" failed "$rc" || exit 1
    log_error "自动更新未全部完成，详情：$SBM_VAR/updates/manager.log"
  fi
  # Outbound subscriptions refresh daily; a failure keeps the previous set.
  if jq -e '(.routing.subscriptions // [])|length>0' "$SBM_STATE" >/dev/null 2>&1; then
    "$SBM_BIN_DIR/sb" outbound sub refresh >>"$SBM_VAR/updates/manager.log" 2>&1 || log_warn '出站订阅刷新失败，继续使用原节点。'
  fi
  exit "$rc"
)
