#!/usr/bin/env bash
set -Eeuo pipefail
umask 027

SRC_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TARGET_LIB=${SBM_LIB:-/usr/local/lib/sb-manager}
TARGET_BIN=${SBM_BIN_DIR:-/usr/local/bin}
SETUP_SYSTEMD_DIR=${SBM_SYSTEMD_DIR:-/etc/systemd/system}
SETUP_OPENRC_DIR=${SBM_OPENRC_DIR:-/etc/init.d}
SETUP_PERIODIC_DIR=${SBM_PERIODIC_DIR:-/etc/periodic}
PROGRAM_BACKUP_ROOT=${SBM_BACKUPS:-${SBM_VAR:-/var/lib/sb-manager}/backups}
NO_MENU=0
NO_START=0
CORE_VERSION=latest
KEEP_CORE=0
INSTALL_PROFILE=${SBM_INSTALL_PROFILE:-minimal}
INSTALL_CLOUDFLARED=${SBM_INSTALL_CLOUDFLARED:-0}
INIT_VPS=0
SETUP_CORE_TOUCHED=0
SETUP_MUTATED=0
SETUP_ROLLBACK_DIR=''
SETUP_CORE_TARGET=''

# Load only the small dependency policy before the source tree is copied.  It
# is loaded again from TARGET_LIB below so an upgrade uses the installed code.
# shellcheck source=lib/common.sh
source "$SRC_DIR/lib/common.sh"
# shellcheck source=lib/dependencies.sh
source "$SRC_DIR/lib/dependencies.sh"
SBM_JOURNAL_CONFIG="${SBM_JOURNAL_CONFIG:-$(dirname "$SETUP_SYSTEMD_DIR")/journald@sb-manager.conf}"

# On every way out before the end, `exit 1` and `die` included.
setup_rollback_on_exit() {
  local rc=$? restore_rc=0 path target
  trap - EXIT
  [[ "$SETUP_MUTATED" == 1 ]] || exit "$rc"
  set +e
  if [[ "$SETUP_MUTATED" == 1 && -n "$SETUP_ROLLBACK_DIR" && -d "$SETUP_ROLLBACK_DIR" ]]; then
    printf '[ROLLBACK] 安装失败，正在恢复上一版程序和服务定义…\n' >&2
    if [[ -d "$SETUP_ROLLBACK_DIR/program" ]]; then
      find "$TARGET_LIB" -mindepth 1 -maxdepth 1 ! -name cores -exec rm -rf {} + || restore_rc=1
      cp -a "$SETUP_ROLLBACK_DIR/program"/. "$TARGET_LIB"/ || restore_rc=1
      # cp also carried over the mode of the private backup directory.
      chmod 0755 "$TARGET_LIB" || restore_rc=1
    fi
    rm -f "$SETUP_SYSTEMD_DIR/sb-sing-box.service" "$SETUP_SYSTEMD_DIR/sb-openlist.service" "$SETUP_SYSTEMD_DIR/sb-cloudflared.service" "$SETUP_SYSTEMD_DIR/sb-nginx-stream.service" \
      "$SETUP_SYSTEMD_DIR/sb-core-update.service" "$SETUP_SYSTEMD_DIR/sb-core-update.timer" \
      "$SETUP_SYSTEMD_DIR/sb-manager-update.service" "$SETUP_SYSTEMD_DIR/sb-manager-update.timer" \
      "$SETUP_SYSTEMD_DIR/sb-acme-renew.service" "$SETUP_SYSTEMD_DIR/sb-acme-renew.timer" \
      "$SETUP_SYSTEMD_DIR/sb-quick-tunnel-refresh.service" "$SETUP_SYSTEMD_DIR/sb-quick-tunnel-refresh.timer" \
      "$SETUP_SYSTEMD_DIR/sb-subscription.service" "$SETUP_SYSTEMD_DIR/sb-traffic.service" \
      "$SETUP_SYSTEMD_DIR/sb-traffic-sync.service" "$SETUP_SYSTEMD_DIR/sb-traffic-sync.timer" \
      "$SETUP_SYSTEMD_DIR/sb-health-check.service" "$SETUP_SYSTEMD_DIR/sb-health-check.timer"
    rm -f "$SETUP_SYSTEMD_DIR/sb-maintenance.service" "$SETUP_SYSTEMD_DIR/sb-maintenance.timer"
    [[ -z "$(ls -A "$SETUP_ROLLBACK_DIR/systemd" 2>/dev/null)" ]] || cp -a "$SETUP_ROLLBACK_DIR/systemd"/. "$SETUP_SYSTEMD_DIR"/ || restore_rc=1
    if [[ -f "$SETUP_ROLLBACK_DIR/journal.conf" ]]; then cp -a "$SETUP_ROLLBACK_DIR/journal.conf" "$SBM_JOURNAL_CONFIG"
    else rm -f "$SBM_JOURNAL_CONFIG"; fi
    if [[ ! -f "$SETUP_ROLLBACK_DIR/systemd/sb-maintenance.timer" ]]; then
      command -v systemctl >/dev/null 2>&1 && systemctl disable --now sb-maintenance.timer >/dev/null 2>&1 || true
      rm -f "$SETUP_SYSTEMD_DIR/timers.target.wants/sb-maintenance.timer"
    fi
    if [[ ! -f "$SETUP_ROLLBACK_DIR/systemd/sb-manager-update.timer" ]]; then
      command -v systemctl >/dev/null 2>&1 && systemctl disable --now sb-manager-update.timer >/dev/null 2>&1 || true
      rm -f "$SETUP_SYSTEMD_DIR/timers.target.wants/sb-manager-update.timer"
    fi
    rm -f "$SETUP_OPENRC_DIR/sb-sing-box" "$SETUP_OPENRC_DIR/sb-openlist" "$SETUP_OPENRC_DIR/sb-cloudflared" "$SETUP_OPENRC_DIR/sb-nginx-stream" "$SETUP_OPENRC_DIR/sb-subscription" "$SETUP_OPENRC_DIR/sb-traffic"
    [[ -z "$(ls -A "$SETUP_ROLLBACK_DIR/openrc" 2>/dev/null)" ]] || cp -a "$SETUP_ROLLBACK_DIR/openrc"/. "$SETUP_OPENRC_DIR"/ || restore_rc=1
    rm -f "$SETUP_PERIODIC_DIR/15min/sb-health-check"
    if [[ -f "$SETUP_ROLLBACK_DIR/periodic/sb-health-check" ]]; then
      mkdir -p "$SETUP_PERIODIC_DIR/15min"
      cp -a "$SETUP_ROLLBACK_DIR/periodic/sb-health-check" "$SETUP_PERIODIC_DIR/15min/sb-health-check"
    fi
    rm -f "$SETUP_PERIODIC_DIR/15min/sb-manager-update"
    if [[ -f "$SETUP_ROLLBACK_DIR/periodic/sb-manager-update" ]]; then
      mkdir -p "$SETUP_PERIODIC_DIR/15min"
      cp -a "$SETUP_ROLLBACK_DIR/periodic/sb-manager-update" "$SETUP_PERIODIC_DIR/15min/"
    fi
    rm -f "$SETUP_PERIODIC_DIR/15min/sb-maintenance"
    if [[ -f "$SETUP_ROLLBACK_DIR/periodic/sb-maintenance" ]]; then
      cp -a "$SETUP_ROLLBACK_DIR/periodic/sb-maintenance" "$SETUP_PERIODIC_DIR/15min/"
    fi
    if [[ -n "$SETUP_CORE_TARGET" && -x "$SETUP_CORE_TARGET" ]]; then
      ln -sfn "$SETUP_CORE_TARGET" "$SBM_SING_BOX_BIN.new" && mv -Tf "$SBM_SING_BOX_BIN.new" "$SBM_SING_BOX_BIN" || restore_rc=1
    fi
    if [[ -f "$SETUP_ROLLBACK_DIR/runtime/state.json" ]]; then
      cp -a "$SETUP_ROLLBACK_DIR/runtime/state.json" "$SBM_STATE" || restore_rc=1
      if [[ -f "$SETUP_ROLLBACK_DIR/runtime/config.json" ]]; then cp -a "$SETUP_ROLLBACK_DIR/runtime/config.json" "$SBM_CONFIG" || restore_rc=1
      else rm -f "$SBM_CONFIG" || restore_rc=1; fi
    fi
    if declare -F runtime_services_reconcile >/dev/null 2>&1; then
      # A core that failed several times may have used up its restarts.
      service_reset_failed "$SBM_SERVICE"
      service_reload_manager && runtime_services_reconcile "$SETUP_CORE_TOUCHED" || restore_rc=1
    elif command -v systemctl >/dev/null 2>&1; then systemctl daemon-reload >/dev/null 2>&1 || restore_rc=1; fi
    if (( restore_rc == 0 )); then rm -rf -- "$SETUP_ROLLBACK_DIR"
    else
      touch "$SETUP_ROLLBACK_DIR/.recovery-pending"
      printf '[ROLLBACK] 恢复未完成，临时记录最多保留23小时：%s\n' "$SETUP_ROLLBACK_DIR" >&2
    fi
  fi
  setup_release_lock
  exit "$rc"
}

setup_acquire_lock() {
  local lock_file inherited_lock=''
  command_exists flock || return 0
  ensure_runtime_dirs
  lock_file="$SBM_RUN/setup.lock"
  # setup may have launched the interactive `sb` panel after installation.
  # That child inherits descriptor 8, so a manager update started from the
  # panel must reuse the same open file description instead of reopening the
  # lock and deadlocking against its own parent installer.
  if [[ -e /proc/$$/fd/8 ]]; then
    inherited_lock=$(readlink -f "/proc/$$/fd/8" 2>/dev/null || true)
  elif [[ -e /dev/fd/8 ]]; then
    inherited_lock=$(readlink -f /dev/fd/8 2>/dev/null || true)
  fi
  if [[ -n "$inherited_lock" && "$inherited_lock" == "$(readlink -m "$lock_file")" ]]; then
    flock -n 8 || die '已有安装或脚本更新正在进行，请稍后重试。'
    return 0
  fi
  exec 8>"$lock_file"
  flock -n 8 || die '已有安装或脚本更新正在进行，请稍后重试。'
}

setup_release_lock() {
  command_exists flock || return 0
  flock -u 8 2>/dev/null || true
  exec 8>&- 2>/dev/null || true
}

prune_runtime_payload() {
  # Documentation and release-only assets are useful in the checkout
  # but never needed by the installed CLI.  Keeping them out of /usr/local is
  # noticeable on small disks and does not touch the source tree when setup is
  # run in-place.
  rm -rf \
    "$TARGET_LIB/.git" "$TARGET_LIB/.github" \
    "$TARGET_LIB/docs" "$TARGET_LIB/sing-box-official-docs-cn" \
    "$TARGET_LIB"/sing-box-official-docs-cn-*.zip \
    "$TARGET_LIB/libexec/__pycache__"
  rm -f "$TARGET_LIB/AGENTS.md" "$TARGET_LIB/README.md" "$TARGET_LIB/CHANGELOG.md"
}

prune_setup_backups() {
  local keep=0 i path
  local -a backups=()
  [[ "$keep" =~ ^[0-9]+$ ]] || keep=0
  [[ -d "$PROGRAM_BACKUP_ROOT" ]] || return 0
  while IFS= read -r path; do [[ -n "$path" ]] && backups+=("$path"); done < <(
    find "$PROGRAM_BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name 'program-*' -printf '%T@ %p\n' 2>/dev/null | sort -nr | awk '{sub(/^[^ ]+ /, ""); print}'
  )
  for ((i=keep; i<${#backups[@]}; i++)); do
    [[ ! -f "${backups[$i]}/.recovery-pending" ]] || continue
    rm -rf -- "${backups[$i]}"
  done
}

usage() {
  cat <<'EOF_USAGE'
用法：sudo ./setup.sh [选项]
  --no-menu             安装后不打开交互面板
  --no-start            不启动/启用 systemd 或 OpenRC 服务和定时任务
  --core-version VER    安装指定 sing-box 版本（默认 latest）
  --keep-core           更新管理器脚本时保留当前 sing-box 核心
  --profile PROFILE     安装依赖档位：minimal（默认）或 full
  --full                --profile full 的快捷方式（会预装高级功能依赖）
  --with-cloudflared    同时安装可选的 Cloudflare Tunnel 客户端
  --init-vps            安装后初始化新 VPS：Caddy、UFW、Fail2ban，放行 22/80/443
  -h, --help            帮助
EOF_USAGE
}
while (($#)); do
  case "$1" in
    --no-menu) NO_MENU=1; shift ;;
    --no-start) NO_START=1; shift ;;
    --core-version) CORE_VERSION=${2:?}; shift 2 ;;
    --keep-core) KEEP_CORE=1; shift ;;
    --profile) INSTALL_PROFILE=${2:?}; shift 2 ;;
    --full) INSTALL_PROFILE=full; shift ;;
    --with-cloudflared) INSTALL_CLOUDFLARED=1; shift ;;
    --init-vps) INIT_VPS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; usage; exit 1 ;;
  esac
done

if [[ "$INIT_VPS" == 1 && "$NO_START" == 1 ]]; then
  echo '--init-vps 会启用服务和 UFW，不能与 --no-start 同时使用。' >&2
  exit 1
fi

case "$INSTALL_PROFILE" in
  minimal|full) ;;
  *) echo '安装依赖档位只能是 minimal 或 full。' >&2; exit 1 ;;
esac
case "$INSTALL_CLOUDFLARED" in
  0|1) ;;
  *) echo 'SBM_INSTALL_CLOUDFLARED 只能是 0 或 1。' >&2; exit 1 ;;
esac

[[ ${EUID:-$(id -u)} -eq 0 ]] || { echo '请使用 root/sudo 运行。' >&2; exit 1; }

install_dependencies() { dependency_install_base "$INSTALL_PROFILE"; }

create_service_account() {
  if ! group_exists "$SBM_SERVICE_USER"; then
    if command_exists groupadd; then groupadd --system "$SBM_SERVICE_USER"
    elif command_exists addgroup; then addgroup -S "$SBM_SERVICE_USER"
    else die '缺少 groupadd/addgroup，无法创建服务组。'; fi
  fi
  if ! id "$SBM_SERVICE_USER" >/dev/null 2>&1; then
    local nologin
    nologin=$(command -v nologin || true); nologin=${nologin:-/sbin/nologin}
    if command_exists useradd; then
      useradd --system --gid "$SBM_SERVICE_USER" --home-dir "$SBM_VAR" --create-home --shell "$nologin" "$SBM_SERVICE_USER"
    elif command_exists adduser; then
      adduser -S -D -h "$SBM_VAR" -s "$nologin" -G "$SBM_SERVICE_USER" "$SBM_SERVICE_USER"
    else
      die '缺少 useradd/adduser，无法创建服务用户。'
    fi
  elif [[ $(id -gn "$SBM_SERVICE_USER") != "$SBM_SERVICE_USER" ]]; then
    if command_exists usermod; then usermod --gid "$SBM_SERVICE_USER" "$SBM_SERVICE_USER"
    elif command_exists addgroup; then addgroup "$SBM_SERVICE_USER" "$SBM_SERVICE_USER"
    else die "无法把 $SBM_SERVICE_USER 加入同名服务组。"; fi
  fi
}

write_systemd_runtime() {
  mkdir -p "$SBM_SYSTEMD_DIR"
  cat >"$SBM_SYSTEMD_DIR/$SBM_SERVICE" <<EOF_UNIT
[Unit]
Description=sb-manager managed sing-box service
Documentation=https://sing-box.sagernet.org/
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
Type=simple
User=$SBM_SERVICE_USER
Group=$SBM_SERVICE_USER
ExecStart=$SBM_SING_BOX_BIN run -c $SBM_CONFIG
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
TasksMax=1024
MemoryAccounting=true
TasksAccounting=true
UMask=0027
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
LockPersonality=true
RestrictSUIDSGID=true
RestrictRealtime=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
ReadOnlyPaths=$SBM_ETC $SBM_LIB
ReadWritePaths=$SBM_VAR/dashboard -$SBM_VAR/sing-box

[Install]
WantedBy=multi-user.target
EOF_UNIT

  cat >"$SBM_SYSTEMD_DIR/sb-core-update.service" <<EOF_UNIT
[Unit]
Description=sb-manager sing-box update policy check
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SBM_BIN_DIR/sb core auto
EOF_UNIT
  # Timers go by the clock: one that counts from its last run (OnUnitActiveSec)
  # never fires again when it is restarted without a run on record.
  cat >"$SBM_SYSTEMD_DIR/sb-core-update.timer" <<'EOF_UNIT'
[Unit]
Description=Periodic sb-manager sing-box update check

[Timer]
OnCalendar=*-*-* 20:10:00 UTC
RandomizedDelaySec=90min
Persistent=true

[Install]
WantedBy=timers.target
EOF_UNIT
  cat >"$SBM_SYSTEMD_DIR/sb-acme-renew.service" <<EOF_UNIT
[Unit]
Description=sb-manager ACME renewal check
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SBM_BIN_DIR/sb cert renew --quiet
EOF_UNIT
  cat >"$SBM_SYSTEMD_DIR/sb-acme-renew.timer" <<'EOF_UNIT'
[Unit]
Description=Daily sb-manager ACME renewal check

[Timer]
OnBootSec=30min
OnCalendar=daily
RandomizedDelaySec=2h
Persistent=true

[Install]
WantedBy=timers.target
EOF_UNIT

  cat >"$SBM_SYSTEMD_DIR/$SBM_TRAFFIC_SERVICE" <<EOF_UNIT
[Unit]
Description=sb-manager traffic control lifecycle
After=network-pre.target nftables.service ufw.service firewalld.service
Before=$SBM_SERVICE

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$SBM_BIN_DIR/sb traffic reconcile
ExecStop=$SBM_BIN_DIR/sb traffic sync

[Install]
WantedBy=multi-user.target
EOF_UNIT
  cat >"$SBM_SYSTEMD_DIR/sb-traffic-sync.service" <<EOF_UNIT
[Unit]
Description=Checkpoint and maintain sb-manager traffic counters
After=$SBM_TRAFFIC_SERVICE

[Service]
Type=oneshot
ExecStart=$SBM_BIN_DIR/sb traffic tick
EOF_UNIT
  cat >"$SBM_SYSTEMD_DIR/sb-traffic-sync.timer" <<'EOF_UNIT'
[Unit]
Description=Periodic sb-manager traffic counter checkpoint

[Timer]
OnCalendar=*:0/5
RandomizedDelaySec=1min
AccuracySec=30s
Persistent=true

[Install]
WantedBy=timers.target
EOF_UNIT
  cat >"$SBM_SYSTEMD_DIR/$SBM_HEALTH_SERVICE" <<EOF_UNIT
[Unit]
Description=sb-manager periodic health check and notification
After=network-online.target $SBM_SERVICE $SBM_TRAFFIC_SERVICE
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SBM_BIN_DIR/sb health tick
EOF_UNIT
  cat >"$SBM_SYSTEMD_DIR/sb-health-check.timer" <<'EOF_UNIT'
[Unit]
Description=Periodic sb-manager health check

[Timer]
OnCalendar=*:0/15
RandomizedDelaySec=2min
Persistent=true

[Install]
WantedBy=timers.target
EOF_UNIT
  chmod 0644 "$SBM_SYSTEMD_DIR/$SBM_SERVICE" "$SBM_SYSTEMD_DIR"/sb-*.service "$SBM_SYSTEMD_DIR"/sb-*.timer
}

write_periodic_job() {
  local schedule=$1 name=$2 command=$3 path
  path="$SBM_PERIODIC_DIR/$schedule/$name"
  mkdir -p "$(dirname "$path")"
  cat >"$path" <<EOF_JOB
#!/bin/sh
exec $command >/dev/null 2>&1
EOF_JOB
  chmod 0755 "$path"
}

write_openrc_runtime() {
  mkdir -p "$SBM_OPENRC_DIR" "$SBM_LOG_DIR"
  core_openrc_service_write
  write_periodic_job daily sb-core-update "$SBM_BIN_DIR/sb core auto"
  write_periodic_job daily sb-acme-renew "$SBM_BIN_DIR/sb cert renew --quiet"
  write_periodic_job 15min sb-traffic-sync "$SBM_BIN_DIR/sb traffic tick"
  write_periodic_job 15min sb-health-check "$SBM_BIN_DIR/sb health tick"
  cat >"$SBM_OPENRC_DIR/$(service_native_name "$SBM_TRAFFIC_SERVICE")" <<EOF_OPENRC
#!/sbin/openrc-run
name="sb-manager traffic control"
description="Restore and checkpoint sb-manager nftables traffic rules"

depend() {
  need localmount
  after firewall
  before sb-sing-box
}

start() {
  ebegin "Applying sb-manager traffic controls"
  "$SBM_BIN_DIR/sb" traffic reconcile
  eend \$?
}

stop() {
  ebegin "Checkpointing sb-manager traffic counters"
  "$SBM_BIN_DIR/sb" traffic sync
  eend \$?
}
EOF_OPENRC
  chmod 0755 "$SBM_OPENRC_DIR/$(service_native_name "$SBM_TRAFFIC_SERVICE")"
  mkdir -p "$(dirname "$SBM_LOGROTATE_FILE")"
  cat >"$SBM_LOGROTATE_FILE" <<EOF_LOGROTATE
$SBM_LOG_DIR/*.log {
  daily
  rotate 0
  maxage 1
  maxsize 1M
  missingok
  notifempty
  copytruncate
  su root $SBM_SERVICE_USER
}
EOF_LOGROTATE
  chmod 0644 "$SBM_LOGROTATE_FILE"
}

scheduler_reconcile() {
  [[ "$NO_START" == 0 ]] || return 0
  case "$(init_system)" in
    systemd)
      systemctl enable --now sb-core-update.timer sb-acme-renew.timer sb-traffic-sync.timer sb-health-check.timer "$SBM_TRAFFIC_SERVICE"
      # A timer that had stopped counting only takes up the new schedule this way.
      systemctl restart sb-core-update.timer sb-traffic-sync.timer sb-health-check.timer
      ;;
    openrc)
      service_enable "$SBM_TRAFFIC_SERVICE"
      service_active "$SBM_TRAFFIC_SERVICE" || service_start "$SBM_TRAFFIC_SERVICE"
      if service_exists crond; then
        service_enable crond || true
        service_active crond || service_start crond || log_warn '无法启动 crond；自动更新和证书续期定时任务不会运行。'
      else
        if manager_auto_enabled; then log_info '稍后会为每日自动更新补齐 dcron 调度器。'
        else log_info '未安装 dcron；已保留 periodic 任务，需自动更新/续期时运行 sb deps install scheduler。'; fi
      fi
      ;;
  esac
}

printf '[1/7] 安装依赖…\n'
install_dependencies
setup_acquire_lock

printf '[2/7] 安装程序文件…\n'
mkdir -p "$TARGET_LIB" "$TARGET_BIN"
chmod 0755 "$(dirname "$TARGET_LIB")" "$TARGET_LIB" "$TARGET_BIN"
src_real=$(readlink -f "$SRC_DIR")
target_real=$(readlink -m "$TARGET_LIB")
if [[ "$src_real" != "$target_real" ]]; then
  if [[ -f "$TARGET_LIB/sb" ]]; then
    mkdir -p "$PROGRAM_BACKUP_ROOT"
    backup=$(mktemp -d "$PROGRAM_BACKUP_ROOT/program-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")
    SETUP_ROLLBACK_DIR="$backup"
    printf '%s\n' "$$" >"$backup/.operation-pid"
    mkdir -p "$backup/program" "$backup/systemd" "$backup/openrc" "$backup/periodic"
    # Copy only manager sources; duplicating core binaries would exhaust small VPS disks.
    while IFS= read -r -d '' path; do cp -a "$path" "$backup/program/"; done < <(find "$TARGET_LIB" -mindepth 1 -maxdepth 1 ! -name cores -print0)
    for path in "$SETUP_SYSTEMD_DIR"/sb-*.service "$SETUP_SYSTEMD_DIR"/sb-*.timer; do [[ ! -f "$path" ]] || cp -a "$path" "$backup/systemd/"; done
    for path in "$SETUP_OPENRC_DIR"/sb-*; do [[ ! -f "$path" ]] || cp -a "$path" "$backup/openrc/"; done
    [[ ! -f "$SETUP_PERIODIC_DIR/15min/sb-health-check" ]] || cp -a "$SETUP_PERIODIC_DIR/15min/sb-health-check" "$backup/periodic/"
    [[ ! -f "$SETUP_PERIODIC_DIR/15min/sb-manager-update" ]] || cp -a "$SETUP_PERIODIC_DIR/15min/sb-manager-update" "$backup/periodic/"
    [[ ! -f "$SETUP_PERIODIC_DIR/15min/sb-maintenance" ]] || cp -a "$SETUP_PERIODIC_DIR/15min/sb-maintenance" "$backup/periodic/"
    [[ ! -f "$SBM_JOURNAL_CONFIG" ]] || cp -a "$SBM_JOURNAL_CONFIG" "$backup/journal.conf"
    SETUP_MUTATED=1
    trap setup_rollback_on_exit EXIT
  fi
  find "$TARGET_LIB" -mindepth 1 -maxdepth 1 ! -name cores -exec rm -rf {} + 2>/dev/null || true
  cp -a "$SRC_DIR"/. "$TARGET_LIB"/
  # The commit counts as installed only when the setup has finished.
  [[ ! -f "$TARGET_LIB/INSTALL_COMMIT" ]] || mv -f "$TARGET_LIB/INSTALL_COMMIT" "$TARGET_LIB/INSTALL_COMMIT.new"
  prune_runtime_payload
else
  printf '      检测到从已安装目录执行，跳过自覆盖复制。\n'
fi
find "$TARGET_LIB/lib" "$TARGET_LIB/protocols" -type d -exec chmod 0755 {} +
[[ ! -d "$TARGET_LIB/libexec" ]] || find "$TARGET_LIB/libexec" -type d -exec chmod 0755 {} +
chmod 0755 "$TARGET_LIB" "$TARGET_LIB/sb" "$TARGET_LIB/setup.sh" "$TARGET_LIB/install.sh" "$TARGET_LIB/build-standalone.sh" "$TARGET_LIB/build-release.sh" "$TARGET_LIB/lib/"*.sh "$TARGET_LIB/protocols/"*.sh
[[ ! -f "$TARGET_LIB/libexec/subscription_server.py" ]] || chmod 0755 "$TARGET_LIB/libexec/subscription_server.py"
ln -sfn "$TARGET_LIB/sb" "$TARGET_BIN/sb"

# shellcheck source=lib/common.sh
source "$TARGET_LIB/lib/common.sh"
source "$TARGET_LIB/lib/dependencies.sh"
source "$TARGET_LIB/lib/service.sh"
source "$TARGET_LIB/lib/state.sh"
source "$TARGET_LIB/lib/manager.sh"
source "$TARGET_LIB/lib/nginx_stream.sh"
source "$TARGET_LIB/lib/mux.sh"
source "$TARGET_LIB/lib/website_mux.sh"
source "$TARGET_LIB/lib/caddy.sh"
source "$TARGET_LIB/lib/maintenance.sh"
source "$TARGET_LIB/protocols/vmess_ws_cf.sh"
source "$TARGET_LIB/protocols/vless_cf.sh"
source "$TARGET_LIB/protocols/shadowsocks.sh"
source "$TARGET_LIB/protocols/anytls.sh"
source "$TARGET_LIB/protocols/hysteria2.sh"
source "$TARGET_LIB/protocols/trojan.sh"
source "$TARGET_LIB/protocols/vmess.sh"
source "$TARGET_LIB/protocols/hysteria.sh"
source "$TARGET_LIB/protocols/direct.sh"
source "$TARGET_LIB/protocols/tuic.sh"
source "$TARGET_LIB/protocols/vpn.sh"
source "$TARGET_LIB/protocols/vless.sh"
source "$TARGET_LIB/protocols/naive.sh"
source "$TARGET_LIB/protocols/proxy.sh"
source "$TARGET_LIB/protocols/shadowtls.sh"
source "$TARGET_LIB/protocols/snell.sh"
source "$TARGET_LIB/lib/render.sh"
source "$TARGET_LIB/lib/openlist.sh"
source "$TARGET_LIB/lib/reality_site.sh"
source "$TARGET_LIB/lib/reality_origin.sh"
source "$TARGET_LIB/lib/export.sh"
source "$TARGET_LIB/lib/node.sh"
source "$TARGET_LIB/lib/traffic.sh"
source "$TARGET_LIB/lib/user_limits.sh"
source "$TARGET_LIB/lib/singbox_routing.sh"
source "$TARGET_LIB/lib/singbox_outsub.sh"
source "$TARGET_LIB/lib/tools.sh"
source "$TARGET_LIB/lib/telegram_bot.sh"
source "$TARGET_LIB/lib/traffic_groups.sh"
source "$TARGET_LIB/lib/shaping.sh"
source "$TARGET_LIB/lib/expiry.sh"
source "$TARGET_LIB/lib/notification.sh"
source "$TARGET_LIB/lib/health.sh"
source "$TARGET_LIB/lib/status.sh"
source "$TARGET_LIB/lib/config.sh"
source "$TARGET_LIB/lib/template.sh"
source "$TARGET_LIB/lib/core.sh"
source "$TARGET_LIB/lib/tunnel.sh"
source "$TARGET_LIB/lib/tunnel_routes.sh"
source "$TARGET_LIB/lib/subscription.sh"
source "$TARGET_LIB/lib/substore.sh"
source "$TARGET_LIB/lib/substore_remote.sh"
source "$TARGET_LIB/lib/guest.sh"
source "$TARGET_LIB/lib/api.sh"
source "$TARGET_LIB/lib/realm.sh"
source "$TARGET_LIB/lib/bbr.sh"
source "$TARGET_LIB/lib/hysteria2_tuning.sh"
source "$TARGET_LIB/lib/tcp_tuning.sh"
source "$TARGET_LIB/lib/network.sh"
source "$TARGET_LIB/lib/benchmark.sh"

require_init_system
BACKEND=$(init_system 2>/dev/null || true)
[[ "$BACKEND" != none && -n "$BACKEND" ]] || BACKEND=systemd

printf '[3/7] 创建低权限服务用户和数据目录…\n'
SETUP_CORE_TARGET=$(readlink -f "$SBM_SING_BOX_BIN" 2>/dev/null || true)
# Compared after the update: whatever did not change keeps running.
SETUP_CORE_SUM=$(service_inputs_sum "$SBM_SERVICE" "$SBM_CORE_BIN" || true)
SETUP_CONFIG_SUM=$(sha256sum "$SBM_CONFIG" 2>/dev/null || true)
SETUP_TUNNEL_SUM=$(tunnel_inputs_sum || true)
if [[ -z "$SETUP_ROLLBACK_DIR" && -s "$SBM_STATE" ]]; then
  mkdir -p "$PROGRAM_BACKUP_ROOT"
  SETUP_ROLLBACK_DIR=$(mktemp -d "$PROGRAM_BACKUP_ROOT/program-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")
  printf '%s\n' "$$" >"$SETUP_ROLLBACK_DIR/.operation-pid"
  mkdir -p "$SETUP_ROLLBACK_DIR/systemd" "$SETUP_ROLLBACK_DIR/openrc" "$SETUP_ROLLBACK_DIR/periodic"
  for path in "$SETUP_SYSTEMD_DIR"/sb-*.service "$SETUP_SYSTEMD_DIR"/sb-*.timer; do [[ ! -f "$path" ]] || cp -a "$path" "$SETUP_ROLLBACK_DIR/systemd/"; done
  for path in "$SETUP_OPENRC_DIR"/sb-*; do [[ ! -f "$path" ]] || cp -a "$path" "$SETUP_ROLLBACK_DIR/openrc/"; done
  for path in sb-health-check sb-manager-update sb-maintenance; do
    [[ ! -f "$SETUP_PERIODIC_DIR/15min/$path" ]] || cp -a "$SETUP_PERIODIC_DIR/15min/$path" "$SETUP_ROLLBACK_DIR/periodic/"
  done
  [[ ! -f "$SBM_JOURNAL_CONFIG" ]] || cp -a "$SBM_JOURNAL_CONFIG" "$SETUP_ROLLBACK_DIR/journal.conf"
  SETUP_MUTATED=1
  trap setup_rollback_on_exit EXIT
fi
if [[ -n "$SETUP_ROLLBACK_DIR" ]]; then
  mkdir -p "$SETUP_ROLLBACK_DIR/runtime"
  [[ ! -f "$SBM_STATE" ]] || cp -a "$SBM_STATE" "$SETUP_ROLLBACK_DIR/runtime/state.json"
  [[ ! -f "$SBM_CONFIG" ]] || cp -a "$SBM_CONFIG" "$SETUP_ROLLBACK_DIR/runtime/config.json"
fi
create_service_account
state_init 0
mkdir -p "$SBM_VAR/dashboard" "$SBM_LOG_DIR"
if [[ "$INSTALL_CLOUDFLARED" == 1 || -x "$SBM_CLOUDFLARED_BIN" || $(jq -r '.tunnel.mode // "none"' "$SBM_STATE") != none ]]; then
  mkdir -p "$SBM_VAR/cloudflared-home"
fi
chown root:"$SBM_SERVICE_USER" "$SBM_ETC" "$SBM_GENERATED_DIR" "$SBM_CERTS" 2>/dev/null || true
chown root:"$SBM_SERVICE_USER" "$SBM_VAR" 2>/dev/null || true
chown root:root "$SBM_RUN" 2>/dev/null || true
chown "$SBM_SERVICE_USER":"$SBM_SERVICE_USER" "$SBM_VAR/dashboard" 2>/dev/null || true
# Root writes in the log directory, so the services only get to read it.
chown root:"$SBM_SERVICE_USER" "$SBM_LOG_DIR" 2>/dev/null || true
rm -f "$SBM_LOG_DIR/substore-remote.log" "$SBM_VAR"/sing-box/guest-block-*.json*
# Written by a core that ran as root (OpenRC, older versions).
[[ ! -d "$SBM_VAR/sing-box" ]] || chown -hR "$SBM_SERVICE_USER":"$SBM_SERVICE_USER" "$SBM_VAR/sing-box" "$SBM_VAR/dashboard" 2>/dev/null || true
[[ ! -d "$SBM_VAR/cloudflared-home" ]] || chown "$SBM_SERVICE_USER":"$SBM_SERVICE_USER" "$SBM_VAR/cloudflared-home" 2>/dev/null || true
chmod 0750 "$SBM_ETC" "$SBM_GENERATED_DIR" "$SBM_CERTS" "$SBM_VAR" "$SBM_VAR/dashboard" "$SBM_LOG_DIR"
[[ ! -d "$SBM_VAR/cloudflared-home" ]] || chmod 0750 "$SBM_VAR/cloudflared-home"
chown root:"$SBM_SERVICE_USER" "$SBM_SECRETS" 2>/dev/null || true
chmod 0710 "$SBM_SECRETS"
chmod 0700 "$SBM_SECRETS/nodes"

printf '[4/7] 安装 sing-box 核心…\n'
current_core_version=$(core_current_version || true)
if [[ "$KEEP_CORE" == 1 ]]; then
  sb_binary=$(readlink -f "$SBM_SING_BOX_BIN" 2>/dev/null || true)
  [[ -x "$sb_binary" ]] || die '--keep-core 需要已有 sing-box 核心；请重新运行普通安装。'
else
  if [[ "$CORE_VERSION" == latest ]]; then
    CORE_VERSION=$(core_latest_version) || die '无法查询 sing-box 最新官方版本。'
    if [[ -n "$current_core_version" && "$current_core_version" != "$CORE_VERSION" ]] && version_ge "$current_core_version" "$CORE_VERSION"; then
      log_warn "解析到的目标核心 $CORE_VERSION 不高于当前 $current_core_version，保留现有核心以避免意外降级。"
      CORE_VERSION=$current_core_version
    fi
  fi
  sb_binary=$(core_download_version "$CORE_VERSION")
fi
validate_runtime_binary_path sing-box "$sb_binary"
ensure_program_permissions
prepare_singbox_binary_for_backend "$sb_binary" "$BACKEND"
if [[ "$KEEP_CORE" != 1 ]]; then
  ln -sfn "$sb_binary" "$SBM_SING_BOX_BIN.new"; mv -Tf "$SBM_SING_BOX_BIN.new" "$SBM_SING_BOX_BIN"
fi
prepare_singbox_binary_for_backend "$SBM_SING_BOX_BIN" "$BACKEND"

if [[ "$INSTALL_CLOUDFLARED" == 1 ]]; then
  printf '[5/7] 安装可选 cloudflared…\n'
  cf_binary=$(cloudflared_download_latest)
  validate_runtime_binary_path cloudflared "$cf_binary"
  ensure_program_permissions
  ln -sfn "$cf_binary" "$SBM_CLOUDFLARED_BIN.new"; mv -Tf "$SBM_CLOUDFLARED_BIN.new" "$SBM_CLOUDFLARED_BIN"
  ensure_program_permissions
elif [[ -x "$SBM_CLOUDFLARED_BIN" ]]; then
  printf '[5/7] 保留现有 cloudflared（可用 --with-cloudflared 更新）…\n'
  validate_runtime_binary_path cloudflared "$SBM_CLOUDFLARED_BIN"
else
  printf '[5/7] 跳过 cloudflared（按需执行：sb cloudflared install）…\n'
fi

printf '[6/7] 生成配置与 %s 服务…\n' "$BACKEND"
if [[ "$NO_START" == 1 ]]; then SBM_SKIP_INIT=1 state_init; else state_init; fi
render_current_config
case "$BACKEND" in
  systemd) write_systemd_runtime ;;
  openrc) write_openrc_runtime ;;
  *) die "无法生成未知服务后端：$BACKEND" ;;
esac

service_reload_manager
# Restarting the core cuts every connection. An update that leaves the program
# and the unit as they were keeps it running; a changed configuration is then
# applied below like any other change.
core_kept=0; core_changed=1; core_deferred=0
if [[ -n "$SETUP_CORE_SUM" && "$SETUP_CORE_SUM" == "$(service_inputs_sum "$SBM_SERVICE" "$SBM_CORE_BIN")" ]] && service_active "$SBM_SERVICE"; then
  core_kept=1
  if [[ "$SETUP_CONFIG_SUM" == "$(sha256sum "$SBM_CONFIG")" ]]; then
    core_changed=0
    # The running core may still be waiting for the configuration before this one.
    if [[ -e "$SBM_RESTART_PENDING" ]]; then core_deferred=1
    else log_info '核心和配置没有变化，保持运行，现有连接不断开。'; fi
  elif [[ "$NO_START" == 0 ]]; then
    core_changed=0; core_deferred=1
  fi
elif service_exists "$SBM_SERVICE"; then
  # Also ends a stale restart loop; the preflight below needs the ports.
  SETUP_CORE_TOUCHED=1
  service_stop "$SBM_SERVICE"
fi
(( core_kept )) || service_reset_failed "$SBM_SERVICE"
if ! service_user_can_execute_core; then
  log_error "$SBM_SERVICE_USER 无法执行 sing-box 核心。"
  runtime_exec_diagnostics "$SBM_SING_BOX_BIN"
  exit 1
fi
if ! service_user_can_read_config; then
  log_error "$SBM_SERVICE_USER 无法读取生成配置。"
  command -v namei >/dev/null 2>&1 && namei -l "$SBM_CONFIG" >&2 || true
  exit 1
fi
if [[ "$BACKEND" == systemd && "$NO_START" == 0 && "$core_kept" == 0 ]]; then
  preflight_rc=0
  systemd_exec_preflight "$SBM_SING_BOX_BIN" || preflight_rc=$?
  case "$preflight_rc" in
    0) ;;
    2) log_warn 'systemd-run 不可用，跳过沙箱执行预检。' ;;
    *) runtime_exec_diagnostics "$SBM_SING_BOX_BIN"; exit 1 ;;
  esac
  runtime_preflight_rc=0
  systemd_runtime_preflight "$SBM_SING_BOX_BIN" "$SBM_CONFIG" || runtime_preflight_rc=$?
  case "$runtime_preflight_rc" in
    0) ;;
    2) log_warn 'systemd-run 不可用，跳过实际启动预检。' ;;
    *) runtime_exec_diagnostics "$SBM_SING_BOX_BIN"; exit 1 ;;
  esac
fi

printf '[7/7] 启动服务…\n'
if [[ "$NO_START" == 0 ]]; then
  scheduler_reconcile
  if (( core_changed )); then SETUP_CORE_TOUCHED=1; fi
  rm -f "$SBM_RESTART_PENDING"
  if ! runtime_services_reconcile "$core_changed"; then
    runtime_exec_diagnostics "$SBM_SING_BOX_BIN"
    exit 1
  fi
  if (( core_deferred )); then
    touch "$SBM_RESTART_PENDING"
    log_info '新配置在北京时间 4-6 点或下次修改节点时生效，现在的连接不断开。'
  fi
  if ! nginx_stream_reconcile; then
    runtime_exec_diagnostics "$SBM_SING_BOX_BIN"
    exit 1
  fi
  if ! traffic_reconcile; then
    log_error '流量控制规则协调失败。'
    exit 1
  fi
  tunnel_reconcile 1 "$SETUP_TUNNEL_SUM" || true
  subscription_reconcile 1 || log_warn '订阅服务协调失败；不会影响代理数据面。'
  substore_reconcile 1 || log_warn 'Sub-Store 服务协调失败，请运行 sb substore status 检查。'
else
  tunnel_reconcile 0 || true
  subscription_reconcile 0 || true
  substore_reconcile 0 || true
fi
if [[ -x "$SBM_CLOUDFLARED_BIN" ]] && declare -F cloudflared_prune_cached_versions >/dev/null 2>&1; then
  cloudflared_prune_cached_versions
fi
if [[ "$NO_START" == 1 ]]; then manager_auto_reconcile 0; else manager_auto_reconcile 1; fi
if [[ "$NO_START" == 1 ]]; then maintenance_reconcile 0; else maintenance_reconcile 1; fi
[[ ! -f "$TARGET_LIB/INSTALL_COMMIT.new" ]] || mv -f "$TARGET_LIB/INSTALL_COMMIT.new" "$TARGET_LIB/INSTALL_COMMIT"
SETUP_MUTATED=0
trap - EXIT
core_prune_cached_versions
prune_setup_backups

printf '\n安装完成。\n'
printf '  服务管理：%s\n' "$BACKEND"
printf '  安装档位：%s\n' "$INSTALL_PROFILE"
printf '  面板命令：sb\n'
printf '  添加向导：sb quick（选择协议、准备证书并获取导入内容）\n'
if manager_auto_enabled; then
  printf '  脚本与受管 Caddy 自动更新：开启，每天约 %s（服务器本地时间）\n' "$(manager_auto_time)"
  [[ "$NO_START" != 1 ]] || printf '  使用了 --no-start，本次不启用新定时任务；已有调度状态保留，可运行 sb update auto enable 启用。\n'
else printf '  每日自动更新：保持关闭（可运行 sb update auto enable 开启）\n'; fi
printf '  状态检查：sb status\n'
printf '  数据目录：%s\n' "$SBM_ETC"
if ! state_runtime_required; then
  printf '  sing-box：暂无分配到本核心的启用节点，服务保持待命。\n'
fi
if [[ ! -x "$SBM_CLOUDFLARED_BIN" ]]; then
  printf '  cloudflared：未安装（Tunnel 功能启用前执行 sb cloudflared install）。\n'
fi
if [[ "$INIT_VPS" == 1 ]]; then
  printf '\n即将按 --init-vps 启用 UFW，放行基础端口和实际 SSH 端口。\n'
else
  printf '\n普通安装保持防火墙设置；新 VPS 可运行 sb vps init 初始化基础环境。\n'
fi

trap - EXIT
setup_release_lock
# An upgrade can change exported addresses without changing node state.
if [[ "$NO_START" != 1 ]] && jq -e '(.cf_panel // .cf_preferred // "")!="" and
    (any(.nodes[]?; .cloudflare==true) or .tunnel.mode=="managed")' "$SBM_STATE" >/dev/null; then
  substore_remote_auto_push || log_warn '优选入口更新后未能触发订阅同步。'
fi
if [[ "$INIT_VPS" == 1 ]]; then
  if ! "$SBM_BIN_DIR/sb" vps init; then
    printf 'sing-box 管理器已安装；VPS 初始化未完成，请按上方提示处理后运行 sb vps init。\n' >&2
    exit 1
  fi
fi
# `curl ... | bash` leaves stdin on the pipe; reopen the controlling terminal
# so the panel still opens after a one-line installation.
if [[ "$NO_MENU" == 0 ]]; then
  if [[ -t 0 ]]; then "$SBM_BIN_DIR/sb"
  elif [[ -t 1 ]] && { : </dev/tty; } 2>/dev/null; then "$SBM_BIN_DIR/sb" </dev/tty
  else printf '运行 sb 打开管理面板。\n'
  fi
fi
