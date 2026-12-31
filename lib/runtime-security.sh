#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# systemd grants CAP_NET_BIND_SERVICE through the service unit. OpenRC has no
# equivalent ambient-capability facility, so only the OpenRC backend uses a
# file capability on the core executable. Keeping a stale file capability
# on the systemd backend can make execve fail under NoNewPrivileges/LSM rules.
# A core that needs a foreign loader on Alpine (SBM_CORE_AMBIENT=1) would lose
# a file capability on the way; its OpenRC service passes ambient ones instead.

singbox_resolved_binary() {
  local binary=${1:-$SBM_CORE_BIN} target
  target=$(readlink -f "$binary" 2>/dev/null || true)
  [[ -n "$target" ]] || target=$binary
  printf '%s\n' "$target"
}

singbox_file_capabilities() {
  local target
  target=$(singbox_resolved_binary "${1:-$SBM_CORE_BIN}")
  [[ -e "$target" ]] || return 0
  command_exists getcap || return 0
  getcap "$target" 2>/dev/null || true
}

clear_singbox_file_capabilities() {
  local target caps
  target=$(singbox_resolved_binary "${1:-$SBM_CORE_BIN}")
  [[ -e "$target" ]] || return 0
  command_exists getcap || return 0
  caps=$(getcap "$target" 2>/dev/null || true)
  [[ -n "$caps" ]] || return 0
  command_exists setcap || die "检测到 $SBM_CORE_LABEL 文件能力，但缺少 setcap，无法安全清理：$target"
  setcap -r "$target" || die "无法清除 $SBM_CORE_LABEL 文件能力：$target"
  log_info "已清除不需要的 $SBM_CORE_LABEL 文件能力：$target"
}

apply_singbox_bind_capability() {
  local target
  target=$(singbox_resolved_binary "${1:-$SBM_CORE_BIN}")
  command_exists setcap || die 'OpenRC 低权限服务需要 setcap；请安装 Alpine 的 libcap 包。'
  setcap 'cap_net_bind_service=+ep' "$target" || die "无法为 $SBM_CORE_LABEL 设置低端口能力：$target"
}

prepare_singbox_binary_for_backend() {
  local binary=${1:-$SBM_CORE_BIN} backend=${2:-} target
  target=$(singbox_resolved_binary "$binary")
  [[ -f "$target" && -x "$target" ]] || return 1
  ensure_program_permissions
  chmod 0755 "$target"
  if [[ -z "$backend" ]]; then
    backend=$(init_system 2>/dev/null || true)
    [[ -n "$backend" && "$backend" != none ]] || backend=$(effective_init_system)
  fi
  case "$backend" in
    systemd)
      clear_singbox_file_capabilities "$target"
      ;;
    openrc)
      if [[ ${SBM_CORE_AMBIENT:-0} == 1 ]]; then clear_singbox_file_capabilities "$target"
      else apply_singbox_bind_capability "$target"; fi
      ;;
    none|'')
      ;;
    *)
      die "无法为未知服务后端准备 $SBM_CORE_LABEL 核心：$backend"
      ;;
  esac
}

systemd_exec_preflight() {
  local binary=${1:-$SBM_CORE_BIN} unit log rc
  [[ ${SBM_SKIP_INIT:-0} != 1 ]] || return 2
  [[ $(init_system 2>/dev/null || true) == systemd ]] || return 2
  command_exists systemd-run || return 2
  command_exists systemctl || return 2
  systemctl show-environment >/dev/null 2>&1 || return 2

  unit="sb-manager-exec-preflight-${BASHPID:-$$}-${RANDOM}"
  ensure_runtime_dirs
  log="$SBM_RUN/${unit}.log"
  rc=0
  systemd-run \
    --quiet \
    --wait \
    --collect \
    --pipe \
    --unit="$unit" \
    --property=Type=oneshot \
    --property="User=$SBM_SERVICE_USER" \
    --property="Group=$SBM_SERVICE_USER" \
    --property=NoNewPrivileges=yes \
    --property=AmbientCapabilities=CAP_NET_BIND_SERVICE \
    --property=CapabilityBoundingSet=CAP_NET_BIND_SERVICE \
    --property=PrivateTmp=yes \
    --property=ProtectHome=yes \
    --property=ProtectSystem=strict \
    --property=ProtectKernelTunables=yes \
    --property=ProtectKernelModules=yes \
    --property=ProtectControlGroups=yes \
    --property=LockPersonality=yes \
    --property=RestrictSUIDSGID=yes \
    --property=RestrictRealtime=yes \
    --property="RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK" \
    --property="ReadOnlyPaths=$SBM_ETC $SBM_LIB" \
    "$binary" version >"$log" 2>&1 || rc=$?
  if (( rc == 0 )); then
    rm -f "$log"
    return 0
  fi
  log_error "$SBM_CORE_LABEL 未通过 systemd 沙箱执行预检（退出码 $rc）。"
  [[ -s "$log" ]] && cat "$log" >&2
  return 1
}

systemd_runtime_preflight() {
  local binary=${1:-$SBM_CORE_BIN} config=${2:-$SBM_CONFIG} unit log state i stable=0 rc=0
  [[ ${SBM_SKIP_INIT:-0} != 1 ]] || return 2
  [[ $(init_system 2>/dev/null || true) == systemd ]] || return 2
  command_exists systemd-run || return 2
  command_exists systemctl || return 2
  systemctl show-environment >/dev/null 2>&1 || return 2
  [[ -r "$config" ]] || { log_error "systemd 运行预检无法读取配置：$config"; return 1; }

  unit="sb-manager-runtime-preflight-${BASHPID:-$$}-${RANDOM}"
  ensure_runtime_dirs
  log="$SBM_RUN/${unit}.log"

  systemd-run \
    --quiet \
    --collect \
    --unit="$unit" \
    --property=Type=simple \
    --property="User=$SBM_SERVICE_USER" \
    --property="Group=$SBM_SERVICE_USER" \
    --property=NoNewPrivileges=yes \
    --property=AmbientCapabilities=CAP_NET_BIND_SERVICE \
    --property=CapabilityBoundingSet=CAP_NET_BIND_SERVICE \
    --property=PrivateTmp=yes \
    --property=ProtectHome=yes \
    --property=ProtectSystem=strict \
    --property=ProtectKernelTunables=yes \
    --property=ProtectKernelModules=yes \
    --property=ProtectControlGroups=yes \
    --property=LockPersonality=yes \
    --property=RestrictSUIDSGID=yes \
    --property=RestrictRealtime=yes \
    --property="RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK" \
    --property="ReadOnlyPaths=$SBM_ETC $SBM_LIB" \
    ${SBM_CORE_RUNTIME_DIR:+--property="RuntimeDirectory=${SBM_CORE_RUNTIME_DIR#/run/}"} \
    "$binary" run -c "$config" >/dev/null 2>"$log" || rc=$?

  if (( rc == 0 )); then
    for ((i=0; i<12; i++)); do
      sleep 0.25
      state=$(systemctl show "$unit" -p ActiveState --value 2>/dev/null || true)
      case "$state" in
        active)
          stable=$((stable + 1))
          (( stable >= 4 )) && break
          ;;
        activating) stable=0 ;;
        failed|inactive|deactivating|'') rc=1; break ;;
        *) stable=0 ;;
      esac
    done
    (( stable >= 4 )) || rc=1
  fi

  if (( rc != 0 )); then
    journalctl -u "$unit" -n 80 --no-pager -l >>"$log" 2>&1 || true
  fi
  systemctl stop "$unit" >/dev/null 2>&1 || true
  systemctl reset-failed "$unit" >/dev/null 2>&1 || true

  if (( rc == 0 )); then
    rm -f "$log"
    return 0
  fi
  log_error "$SBM_CORE_LABEL 未通过 systemd 实际启动预检。"
  [[ -s "$log" ]] && cat "$log" >&2
  return 1
}

runtime_exec_diagnostics() {
  local binary=${1:-$SBM_CORE_BIN} target caps
  target=$(singbox_resolved_binary "$binary")
  printf '%s\n' "---- $SBM_CORE_LABEL 执行诊断 ----" >&2
  printf '命令路径：%s\n真实路径：%s\n' "$binary" "$target" >&2
  ls -ld "$binary" "$target" 2>/dev/null >&2 || true
  if command_exists namei; then
    namei -l "$binary" >&2 || true
  fi
  caps=$(singbox_file_capabilities "$target")
  printf '文件能力：%s\n' "${caps:-无}" >&2
  if command_exists findmnt; then
    findmnt -T "$target" -o TARGET,SOURCE,FSTYPE,OPTIONS -n >&2 || true
  fi
  if command_exists systemctl && [[ $(init_system 2>/dev/null || true) == systemd ]]; then
    systemctl show "$SBM_SERVICE" \
      -p ActiveState -p SubState -p Result -p ExecMainCode -p ExecMainStatus \
      --no-pager >&2 2>/dev/null || true
  fi
}
