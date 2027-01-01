#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# The functions and settings that depend on the proxy core are kept apart, in
# a file each repository writes for itself.
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%.sh}_engine.sh"

SBM_LOCK_WAIT="${SBM_LOCK_WAIT:-300}"

if [[ -t 1 && "${NO_COLOR:-}" == "" ]]; then
  C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'
else
  C_RESET=''; C_BOLD=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_CYAN=''
fi

log_info() { [[ ${SBM_QUIET:-0} == 1 ]] || printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*" >&2; }

log_ok() { [[ ${SBM_QUIET:-0} == 1 ]] || printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }

log_warn() { [[ ${SBM_QUIET:-0} == 1 ]] || printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }

log_error() { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }

die() { log_error "$*"; exit 1; }

usage_die() {
  log_error "$*"
  if [[ -n ${SBM_HELP_CONTEXT:-} ]]; then printf '查看完整用法：sb help %s\n' "$SBM_HELP_CONTEXT" >&2; fi
  exit 2
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

require_command() { command_exists "$1" || die "缺少命令：$1"; }

# grep -q at the end of a pipe stops reading at the first match; a producer
# that is still writing then dies of SIGPIPE and pipefail turns the match into
# a failure (or aborts under set -e). This reads the whole input instead.
pipe_has() { grep "$@" >/dev/null; }

require_root() { [[ ${EUID:-$(id -u)} -eq 0 ]] || die "此操作需要 root 权限，请使用 sudo。"; }

ensure_runtime_dirs() {
  mkdir -p "$SBM_RUN" "$SBM_CACHE" "$SBM_BACKUPS" "$SBM_EXPORTS"
}

# One operation at a time. Whoever waits gives up after SBM_LOCK_WAIT seconds:
# a certificate renewal can hold the lock for a long time.
lock_acquire() {
  local seconds=$1 until told=0
  flock -n 9 && return 0
  until=$((SECONDS + seconds))
  while (( SECONDS < until )); do
    if (( ! told && SECONDS + seconds > until + 3 )); then log_info '另一个操作正在进行，等它完成…'; told=1; fi
    sleep 0.5
    flock -n 9 && return 0
  done
  return 1
}

# For reading: waits a moment for a running operation, then reads without the lock.
with_read_lock() {
  local fn=$1 rc=0; shift
  ensure_runtime_dirs
  exec 9>>"$SBM_LOCK"
  lock_acquire 2 || { exec 9>&-; "$fn" "$@"; return $?; }
  "$fn" "$@" || rc=$?
  flock -u 9 || true
  exec 9>&-
  return "$rc"
}

with_lock() {
  local fn=$1; shift
  ensure_runtime_dirs
  exec 9>"$SBM_LOCK"
  if ! lock_acquire "$SBM_LOCK_WAIT"; then
    exec 9>&-
    log_error "另一个操作（例如证书续签）超过 $SBM_LOCK_WAIT 秒还没有完成，本次没有执行，请稍后重试。"
    return 75
  fi
  # Operations that died mid-way can leave scratch files; with the lock held
  # nothing is writing them, and the age guard spares unlocked readers.
  find "$SBM_RUN" -maxdepth 1 -mmin +10 \( -name 'state.candidate.*' -o -name 'user-limits-before.*' -o -name 'xray-test.*' -o -name 'cert-before.*' -o -name '*.tmp.*' \) \
    -exec rm -rf {} + 2>/dev/null || true
  find "$SBM_ETC" "$SBM_SECRETS" -maxdepth 1 -mmin +10 -name '.*.??????' -type f -exec rm -f {} + 2>/dev/null || true
  local rc=0
  "$fn" "$@" || rc=$?
  flock -u 9 || true
  exec 9>&-
  return "$rc"
}

now_iso() { date -u +'%Y-%m-%dT%H:%M:%SZ'; }

now_stamp() { date -u +'%Y%m%dT%H%M%SZ'; }

random_hex() {
  local bytes=${1:-16}
  openssl rand -hex "$bytes"
}

random_password() {
  local bytes=${1:-24}
  openssl rand -base64 "$bytes" | tr -d '\n' | tr '/+' '_-'
}

validate_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 1 <= 10#$1 && 10#$1 <= 65535 ))
}

validate_node_id() { [[ "$1" =~ ^[a-z0-9][a-z0-9._-]{0,47}$ ]]; }

validate_domain() {
  local d=${1%.}
  [[ ${#d} -le 253 && "$d" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

validate_address() {
  local a=$1
  [[ -n "$a" && "$a" != *[[:space:]]* ]]
}

validate_ipv4() {
  local ip=$1 a b c d extra octet
  IFS=. read -r a b c d extra <<<"$ip"
  [[ -z ${extra:-} && -n ${a:-} && -n ${b:-} && -n ${c:-} && -n ${d:-} ]] || return 1
  for octet in "$a" "$b" "$c" "$d"; do
    [[ "$octet" =~ ^[0-9]{1,3}$ ]] && ((10#$octet <= 255)) || return 1
  done
}

validate_ipv6() {
  local ip=$1
  [[ "$ip" == *:* && "$ip" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
  if command_exists python3; then
    python3 -c 'import ipaddress,sys; ipaddress.IPv6Address(sys.argv[1])' "$ip" >/dev/null 2>&1
  else
    [[ "$ip" =~ ^([0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}$ ]]
  fi
}

detect_public_ipv4() {
  local value=${SBM_PUBLIC_IPV4:-} url
  validate_ipv4 "$value" && { printf '%s\n' "$value"; return $?; }
  for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.co/ip; do
    value=$(curl -4 --fail --silent --show-error --location --connect-timeout 3 --max-time 6 "$url" 2>/dev/null | tr -d '\r[:space:]' || true)
    validate_ipv4 "$value" && { printf '%s\n' "$value"; return $?; }
  done
  return 1
}

detect_public_ipv6() {
  local value=${SBM_PUBLIC_IPV6:-} url
  [[ ${SBM_DISABLE_IPV6_DETECTION:-0} != 1 ]] || return 1
  validate_ipv6 "$value" && { printf '%s\n' "$value"; return $?; }
  for url in https://api64.ipify.org https://ipv6.icanhazip.com https://ifconfig.co/ip; do
    value=$(curl -6 --fail --silent --show-error --location --connect-timeout 3 --max-time 6 "$url" 2>/dev/null | tr -d '\r[:space:]' || true)
    validate_ipv6 "$value" && { printf '%s\n' "$value"; return $?; }
  done
  return 1
}

normalize_ws_path() {
  local p=$1
  [[ "$p" == /* ]] || p="/$p"
  printf '%s\n' "$p"
}

urlencode() { jq -rn --arg v "$1" '$v|@uri'; }

base64_nowrap() { base64 | tr -d '\n'; }

base64url_nowrap() { base64 | tr -d '\n=' | tr '+/' '-_'; }

format_hostport() {
  local host=$1 port=$2
  if [[ "$host" == *:* && "$host" != "["*"]" ]]; then printf '[%s]:%s' "$host" "$port"; else printf '%s:%s' "$host" "$port"; fi
}

validate_runtime_binary_path() {
  local label=$1 path=$2
  [[ -n "$path" ]] || die "$label 安装结果为空。"
  [[ "$path" != *$'\n'* && "$path" == /* ]] || die "$label 安装结果不是单一绝对路径：$(printf %q "$path")"
  [[ -x "$path" ]] || die "$label 可执行文件不存在或不可执行：$path"
}

service_user_can_execute_core() {
  local target_uid
  id "$SBM_SERVICE_USER" >/dev/null 2>&1 || return 1
  target_uid=$(id -u "$SBM_SERVICE_USER")
  if [[ ${EUID:-$(id -u)} == "$target_uid" ]]; then
    "$SBM_CORE_BIN" version >/dev/null 2>&1
  elif command_exists runuser; then
    runuser -u "$SBM_SERVICE_USER" -- "$SBM_CORE_BIN" version >/dev/null 2>&1
  else
    su -s /bin/sh -c "'$SBM_CORE_BIN' version >/dev/null 2>&1" "$SBM_SERVICE_USER"
  fi
}

service_user_can_read_config() {
  local target_uid
  id "$SBM_SERVICE_USER" >/dev/null 2>&1 || return 1
  target_uid=$(id -u "$SBM_SERVICE_USER")
  if [[ ${EUID:-$(id -u)} == "$target_uid" ]]; then
    [[ -r "$SBM_CONFIG" ]]
  elif command_exists runuser; then
    runuser -u "$SBM_SERVICE_USER" -- test -r "$SBM_CONFIG"
  else
    su -s /bin/sh -c "test -r '$SBM_CONFIG'" "$SBM_SERVICE_USER"
  fi
}

safe_install_file() {
  local src=$1 dst=$2 mode=${3:-0644}
  mkdir -p "$(dirname "$dst")"
  local tmp="${dst}.tmp.$$"
  must_install -m "$mode" "$src" "$tmp" || { rm -f "$tmp"; return 1; }
  must_mv -f "$tmp" "$dst" || { rm -f "$tmp"; return 1; }
}

# Critical filesystem operations must propagate failures explicitly.  Many
# callers intentionally invoke mutating functions from conditional contexts
# (for rollback), which disables Bash errexit inside those functions.
must_install() {
  install "$@" || { log_error "文件安装失败：$*"; return 1; }
}

must_mv() {
  mv "$@" || { log_error "文件替换失败：$*"; return 1; }
}

group_exists() {
  local group=$1
  if command_exists getent; then getent group "$group" >/dev/null 2>&1; else grep -qE "^${group}:" /etc/group 2>/dev/null; fi
}

account_entry() {
  local user=$1
  if command_exists getent; then getent passwd "$user" 2>/dev/null; else grep -E "^${user}:" /etc/passwd 2>/dev/null; fi
}

host_resolves() {
  local host=$1
  if command_exists getent; then getent ahosts "$host" >/dev/null 2>&1 || getent hosts "$host" >/dev/null 2>&1
  elif command_exists nslookup; then nslookup "$host" >/dev/null 2>&1
  else return 1; fi
}

portable_date_epoch() {
  local value=$1
  if date -d "$value" +%s >/dev/null 2>&1; then date -d "$value" +%s
  elif command_exists gdate && gdate -d "$value" +%s >/dev/null 2>&1; then gdate -d "$value" +%s
  else return 1; fi
}

x509_days_remaining() {
  local cert=$1 end epoch now
  end=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | cut -d= -f2-) || return 1
  epoch=$(portable_date_epoch "$end") || return 1
  now=$(date +%s)
  printf '%s\n' "$(( (epoch-now)/86400 ))"
}

set_group_if_exists() {
  local group=$1 path=$2
  if group_exists "$group"; then chgrp "$group" "$path" 2>/dev/null || true; fi
}

version_sort_key() {
  local version=${1#v}
  # sort -V places 1.14.0 before 1.14.0-rc.4.  Append a high prerelease
  # marker to final versions so comparisons follow semver (final > rc/beta).
  if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s-zzzz\n' "$version"
  else
    printf '%s\n' "$version"
  fi
}

version_lt() {
  local first second first_key second_key
  first=$1; second=$2
  first_key=$(version_sort_key "$first")
  second_key=$(version_sort_key "$second")
  [[ "$first_key" != "$second_key" ]] || return 1
  [[ "$(printf '%s\n%s\n' "$first_key" "$second_key" | sort -V | sed -n '1p')" == "$first_key" ]]
}

version_ge() { ! version_lt "$1" "$2"; }

confirm() {
  local prompt=$1 default=${2:-N} reply
  [[ ${SBM_ASSUME_YES:-0} != 1 ]] || return 0
  if [[ ! -t 0 ]]; then [[ "$default" =~ ^[Yy]$ ]]; return $?; fi
  if [[ "$default" =~ ^[Yy]$ ]]; then
    read -r -p "$prompt [Y/n] " reply || { prompt_input_closed; return 1; }; reply=${reply:-Y}
  else
    read -r -p "$prompt [y/N] " reply || { prompt_input_closed; return 1; }; reply=${reply:-N}
  fi
  if [[ ${SBM_UI_WORKER:-0} == 1 && ! "$reply" =~ ^[Yy]$ ]]; then printf '已取消。\n'; exit 204; fi
  [[ "$reply" =~ ^[Yy]$ ]]
}

prompt_input_closed() {
  [[ ${SBM_UI_WORKER:-0} != 1 ]] || exit 201
  return 1
}

prompt_value() {
  local __var=$1 prompt=$2 default=${3:-} input_value
  if [[ -n "$default" ]]; then
    read -r -p "$prompt [$default]: " input_value || { prompt_input_closed; return 1; }
    input_value=${input_value:-$default}
  else
    read -r -p "$prompt: " input_value || { prompt_input_closed; return 1; }
  fi
  if [[ ${SBM_UI_WORKER:-0} == 1 && "$input_value" == q ]]; then printf '已取消。\n'; exit 204; fi
  printf -v "$__var" '%s' "$input_value"
}

prompt_secret() {
  local __var=$1 prompt=$2 value
  read -r -s -p "$prompt: " value || { printf '\n'; prompt_input_closed; return 1; }; printf '\n'
  printf -v "$__var" '%s' "$value"
}

# Host security probes for read-only status/health pages. `ufw status` and
# `fail2ban-client` take ~0.1 s each and were run several times per page; one
# probe is exported so subshells reuse it. Mutating commands never use this.
host_probe_init() {
  [[ -z "${SBM_PROBE_DONE:-}" ]] || return 0
  local f2b_file='' f2b_pid=''
  # Otherwise looked up again for every service that is asked about.
  if declare -F init_system_detect >/dev/null 2>&1; then : "${SBM_INIT_SYSTEM_RESOLVED:=$(init_system_detect 2>/dev/null || true)}"; fi
  # fail2ban-client runs in the background while ufw is queried.
  if command_exists fail2ban-client && f2b_file=$(mktemp "$SBM_RUN/.probe.XXXXXX" 2>/dev/null); then
    { fail2ban-client status sshd >"$f2b_file" 2>/dev/null || printf '__inactive__' >"$f2b_file"; } & f2b_pid=$!
  fi
  if command_exists ufw; then
    if ufw status 2>/dev/null | pipe_has -i '^status: active'; then SBM_PROBE_UFW=active; else SBM_PROBE_UFW=inactive; fi
  else SBM_PROBE_UFW=not_installed; fi
  if [[ -n "$f2b_pid" ]]; then wait "$f2b_pid" 2>/dev/null || true; SBM_PROBE_F2B=$(<"$f2b_file"); rm -f -- "$f2b_file"
  elif command_exists fail2ban-client; then SBM_PROBE_F2B=$(fail2ban-client status sshd 2>/dev/null) || SBM_PROBE_F2B=__inactive__
  else SBM_PROBE_F2B=__missing__; fi
  [[ -n "$SBM_PROBE_F2B" ]] || SBM_PROBE_F2B=__inactive__
  SBM_PROBE_DONE=1
  export SBM_PROBE_UFW SBM_PROBE_F2B SBM_PROBE_DONE
  # Resource metrics are read by status and health in separate subshells.
  if declare -F _health_resource_metrics_json >/dev/null 2>&1; then
    SBM_PROBE_METRICS=$(_health_resource_metrics_json 2>/dev/null) || SBM_PROBE_METRICS=''
    export SBM_PROBE_METRICS
  fi
}

host_ufw_state() { host_probe_init; printf '%s\n' "$SBM_PROBE_UFW"; }

host_f2b_state() { host_probe_init; case "$SBM_PROBE_F2B" in __missing__) echo not_installed;; __inactive__) echo inactive;; *) echo active;; esac; }

host_f2b_banned() { host_probe_init; case "$SBM_PROBE_F2B" in __*) echo 0;; *) awk -F: '/Currently banned/ {gsub(/ /,"",$2); print $2; exit}' <<<"$SBM_PROBE_F2B";; esac; }

# Prints schemas/panel.json with the sections it shares with the other manager
# (schemas/panel-shared.json, referred to as {"shared": KEY}) filled in.
panel_schema() {
  jq --arg version "$SBM_VERSION" --slurpfile shared "$SBM_LIB/schemas/panel-shared.json" '
    $shared[0] as $s
    | (if .node_actions=="shared" then .node_actions=$s.node_actions else . end)
    | .pages |= map(.sections |= map(
        if (.shared? // null)!=null then ($s.sections[.shared] // error("unknown shared section: \(.shared)")) else . end))
    | . + {manager_version:$version,fixes:($s.fixes // {})}' "$SBM_LIB/schemas/panel.json"
}
