#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# Seconds until an unconfirmed `firewall ufw --only` is taken back.
SBM_FIREWALL_UNDO_SECONDS="${SBM_FIREWALL_UNDO_SECONDS:-180}"
# Both managers use the same chain and the same block: there is one firewall.
SBM_DOCKER_CHAIN=MANAGED-DOCKER
SBM_DOCKER_BEGIN='# BEGIN managed docker ports'
SBM_DOCKER_END='# END managed docker ports'

firewall_snapshot_dir() { printf '%s/firewall\n' "$SBM_VAR"; }

firewall_detect_ssh_ports() {
  local value port
  if [[ -n ${SBM_SSH_PORTS:-} ]]; then
    tr ', ' '\n\n' <<<"$SBM_SSH_PORTS"
  else
    if [[ -n ${SSH_CONNECTION:-} ]]; then
      awk '{print $4}' <<<"$SSH_CONNECTION"
    fi
    if command_exists sshd; then
      sshd -T 2>/dev/null | awk '$1=="port" {print $2}' || true
    fi
    if command_exists ss; then
      ss -H -ltnp 2>/dev/null | awk '/sshd/ {
        address=$4
        sub(/^.*:/, "", address)
        if (address ~ /^[0-9]+$/) print address
      }' || true
    fi
  fi | while IFS= read -r value; do
    port=${value//[[:space:]]/}
    validate_port "$port" && printf '%s\n' "$port"
  done | sort -nu
}

firewall_ssh_ports_or_default() {
  local ports
  ports=$(firewall_detect_ssh_ports)
  if [[ -z "$ports" ]]; then
    log_warn '未能探测到 sshd 监听端口，将安全回退到 22/TCP。'
    printf '22\n'
  else
    printf '%s\n' "$ports"
  fi
}

firewall_ssh_ports_csv() { firewall_ssh_ports_or_default | paste -sd, -; }

firewall_snapshot_iptables() {
  local dir=$1 stamp=$2 tool
  mkdir -p "$dir"
  chmod 0700 "$dir" 2>/dev/null || true
  for tool in iptables ip6tables; do
    if command_exists "${tool}-save"; then
      "${tool}-save" >"$dir/${stamp}-${tool}.rules" 2>/dev/null || true
      chmod 0600 "$dir/${stamp}-${tool}.rules" 2>/dev/null || true
    fi
  done
}

firewall_list_protocol_ports() {
  local json=${1:-0} node id protocol name enabled port kind route public_port
  if [[ "$json" == 1 ]]; then
    firewall_collect_protocol_ports | sort -u | awk -F '\t' '{printf "{\"port\":%s,\"transport\":\"%s\"}\n",$1,$2}' | jq -s .
    return $?
  fi
  printf '%-18s %-18s %-8s %-6s %-8s %s\n' 'ID' '协议' '状态' '协议' '端口' '客户端地址'
  printf '%-18s %-18s %-8s %-6s %-8s %s\n' '------------------' '------------------' '--------' '------' '--------' '------------'
  while IFS= read -r node; do
    [[ -n "$node" ]] || continue
    id=$(jq -r '.id' <<<"$node")
    protocol=$(jq -r '.protocol' <<<"$node")
    name=$(node_protocol_label "$protocol")
    enabled=$(jq -r 'if .enabled then "启用" else "停用" end' <<<"$node")
    port=$(jq -r '.port' <<<"$node")
    if [[ "$enabled" == 启用 ]] && declare -F nginx_stream_route_for_node >/dev/null 2>&1 && nginx_stream_state_enabled "$SBM_STATE"; then
      route=$(nginx_stream_route_for_node "$SBM_STATE" "$id")
      if [[ -n "$route" ]]; then port=$(jq -r '.nginx_stream.port' "$SBM_STATE"); fi
    fi
    while IFS= read -r kind; do
      printf '%-18s %-18s %-8s %-6s %-8s %s\n' "$id" "$name" "$enabled" "${kind^^}" "$port" "$(jq -r '(.domain // .server_address // .client_address // "-")' <<<"$node")"
    done < <(node_transport_kinds "$node")
    if declare -F node_extra_ports >/dev/null; then
      while read -r port kind; do
        [[ -z "$port" ]] || printf '%-18s %-18s %-8s %-6s %-8s %s\n' "$id" "$name" "$enabled" "${kind^^}" "$port" "$(jq -r '(.domain // .server_address // "-")' <<<"$node")"
      done < <(node_extra_ports "$node")
    fi
  done < <(state_list_nodes)
}

firewall_collect_protocol_ports() {
  local node id port kind route
  while IFS= read -r node; do
    [[ -n "$node" && $(jq -r '.enabled' <<<"$node") == true ]] || continue
    id=$(jq -r '.id' <<<"$node")
    port=$(jq -r '.port' <<<"$node")
    if declare -F nginx_stream_route_for_node >/dev/null 2>&1 && nginx_stream_state_enabled "$SBM_STATE"; then
      route=$(nginx_stream_route_for_node "$SBM_STATE" "$id")
      [[ -z "$route" ]] || port=$(jq -r '.nginx_stream.port' "$SBM_STATE")
    fi
    while IFS= read -r kind; do printf '%s\t%s\n' "$port" "$kind"; done < <(node_transport_kinds "$node")
    if declare -F node_extra_ports >/dev/null; then node_extra_ports "$node"; fi
  done < <(state_list_nodes)
}

firewall_ufw_allow_protocol_ports() {
  local assume_yes=${1:-0} port kind count=0
  command_exists ufw || die '未安装 UFW；请使用发行版包管理器安装（Alpine：apk add ufw）。'
  if [[ "$assume_yes" != 1 ]]; then
    confirm '将为所有启用协议端口执行 UFW allow，继续？' N || return 0
  fi
  while IFS=$'\t' read -r port kind; do
    [[ -n "$port" && -n "$kind" ]] || continue
    ufw allow "${port}/${kind}" >/dev/null
    log_ok "UFW 已允许 ${port}/${kind^^}"
    count=$((count + 1))
  done < <(firewall_collect_protocol_ports | sort -u)
  (( count > 0 )) || log_warn '没有启用中的协议端口可加入 UFW。'
}

firewall_package_install() {
  local package=$1
  if [[ -n ${SBM_FIREWALL_PACKAGE_INSTALLER:-} ]]; then
    "$SBM_FIREWALL_PACKAGE_INSTALLER" "$package"
  elif command_exists apk; then
    apk add --no-cache "$package"
  elif command_exists apt-get; then
    DEBIAN_FRONTEND=noninteractive apt-get update -y
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$package"
  elif command_exists dnf; then
    dnf install -y "$package"
  elif command_exists yum; then
    yum install -y "$package"
  elif command_exists pacman; then
    pacman -Sy --noconfirm --needed "$package"
  elif command_exists zypper; then
    zypper --non-interactive install "$package"
  else
    die '未找到支持的包管理器（apk、apt-get、dnf、yum、pacman 或 zypper）。'
  fi
}

firewall_snapshot_fail2ban() {
  local dir=$1 stamp=$2
  [[ -f "$SBM_FAIL2BAN_CONFIG" ]] || return 0
  mkdir -p "$dir"
  cp -a "$SBM_FAIL2BAN_CONFIG" "$dir/${stamp}-fail2ban-sshd.local"
  chmod 0600 "$dir/${stamp}-fail2ban-sshd.local" 2>/dev/null || true
}

firewall_snapshot_ufw() {
  local dir=$1 stamp=$2
  command_exists ufw || return 0
  mkdir -p "$dir"
  ufw status numbered >"$dir/${stamp}-ufw.status" 2>/dev/null || true
  chmod 0600 "$dir/${stamp}-ufw.status" 2>/dev/null || true
}

firewall_fail2ban_log_config() {
  local backend=${1:-auto}
  if [[ "$backend" == systemd ]]; then
    local unit=ssh.service
    if command_exists systemctl && ! systemctl cat ssh.service >/dev/null 2>&1 && systemctl cat sshd.service >/dev/null 2>&1; then unit=sshd.service; fi
    printf '%s\n' 'backend = systemd' "journalmatch = _SYSTEMD_UNIT=$unit"
  elif [[ -f /var/log/auth.log ]]; then
    printf '%s\n' 'backend = auto' 'logpath = /var/log/auth.log'
  elif [[ -f /var/log/secure ]]; then
    printf '%s\n' 'backend = auto' 'logpath = /var/log/secure'
  else
    printf '%s\n' 'backend = auto' 'logpath = /var/log/messages'
  fi
}

firewall_setup_fail2ban() {
  local assume_yes=${1:-0} backend tmp stamp dir service_state ssh_ports
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die '安装和配置 Fail2ban 需要 root 权限。'
  if [[ "$assume_yes" != 1 ]]; then
    confirm '将安装并启用 Fail2ban，仅保护 SSH：3 分钟内失败 5 次后永久封禁 IP，继续？' N || return 0
  fi
  if ! command_exists fail2ban-client; then
    log_info '正在安装 Fail2ban…'
    firewall_package_install fail2ban
  fi
  command_exists fail2ban-client || die 'Fail2ban 安装后仍未找到 fail2ban-client。'
  stamp=$(now_stamp); dir=$(firewall_snapshot_dir)
  firewall_snapshot_iptables "$dir" "$stamp"
  firewall_snapshot_fail2ban "$dir" "$stamp"
  backend=auto
  if [[ "$(effective_init_system 2>/dev/null || true)" == systemd && -x $(command -v journalctl 2>/dev/null || true) ]]; then backend=systemd; fi
  mkdir -p "$(dirname "$SBM_FAIL2BAN_CONFIG")"
  ssh_ports=$(firewall_ssh_ports_csv)
  tmp=$(mktemp "$(dirname "$SBM_FAIL2BAN_CONFIG")/.sb-manager-sshd.XXXXXX")
  {
    printf '%s\n' '[sshd]' 'enabled = true' "port = $ssh_ports" 'filter = sshd'
    firewall_fail2ban_log_config "$backend"
    local banaction=iptables-multiport
    [[ -f /etc/fail2ban/action.d/nftables-multiport.conf ]] && banaction=nftables-multiport
    printf '%s\n' 'findtime = 180' 'maxretry = 5' 'bantime = -1' "banaction = $banaction" 'action = %(action_)s'
  } >"$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$SBM_FAIL2BAN_CONFIG"
  if command_exists fail2ban-client; then
    fail2ban-client -t >/dev/null 2>"$SBM_RUN/fail2ban-check.log" || {
      log_error 'Fail2ban 配置检查失败：'
      sed -n '1,80p' "$SBM_RUN/fail2ban-check.log" >&2 || true
      return 1
    }
  fi
  if [[ "$SBM_SKIP_INIT" != 1 ]]; then
    service_enable "$SBM_FAIL2BAN_SERVICE" || true
    if service_active "$SBM_FAIL2BAN_SERVICE"; then
      service_restart "$SBM_FAIL2BAN_SERVICE"
    else
      service_start "$SBM_FAIL2BAN_SERVICE"
    fi
  fi
  service_state='未启动（未接管服务管理器）'
  [[ "$SBM_SKIP_INIT" != 1 ]] && service_state=$(service_status_text "$SBM_FAIL2BAN_SERVICE" 2>/dev/null || printf '已请求启动')
  log_ok "Fail2ban 已配置：SSH ${ssh_ports//,/、}/TCP，3 分钟内失败 5 次永久封禁（$SBM_FAIL2BAN_CONFIG）"
  printf '服务状态：%s\n' "$service_state"
}

# Ports other programs on this host accept connections on, from any address
# but loopback: "port<TAB>tcp|udp<TAB>program". The core opens a UDP socket on
# a random port per relayed flow; those are not services and are left out.
firewall_listening_ports() {
  local low=32768 high=60999
  [[ ! -r /proc/sys/net/ipv4/ip_local_port_range ]] || read -r low high </proc/sys/net/ipv4/ip_local_port_range
  if command_exists ss; then ss -H -ltunp 2>/dev/null
  elif command_exists netstat; then netstat -ltunp 2>/dev/null | awk '$1 ~ /^(tcp|udp)/ {print substr($1,1,3), "-", $2, $3, $4, $5, $NF}'
  else return 1; fi | awk -v low="$low" -v high="$high" '
    {
      kind=$1; address=$5; port=address; sub(/^.*:/, "", port); sub(/:[^:]*$/, "", address)
      sub(/%.*$/, "", address); gsub(/[][]/, "", address)
      if ((kind != "tcp" && kind != "udp") || port !~ /^[0-9]+$/) next
      if (address ~ /^127\./ || address == "::1" || address ~ /^::ffff:127\./) next
      if (kind == "udp" && (port == 68 || port == 546 || port == 5353)) next
      program=$0
      if (program ~ /users:\(\("/) { sub(/^.*users:\(\("/, "", program); sub(/".*$/, "", program) }
      else if ($NF ~ /^[0-9]+\//) { program=$NF; sub(/^[0-9]+\//, "", program) }
      else program="-"
      if (kind == "udp" && port+0 >= low+0 && port+0 <= high+0 && program ~ /^(sing-box|xray)$/) next
      if (!seen[port, kind]++) printf "%s\t%s\t%s\n", port, kind, program
    }' | sort -n
}

# ---- Choosing the open ports (`firewall ports --all`, `firewall ufw --only`) ----
#
# A port is written PORT/tcp, PORT/udp or FIRST:LAST/PROTO.

# Ports Docker publishes to the outside: "port<TAB>proto<TAB>container". They
# are forwarded, so the INPUT rules of UFW never see them.
firewall_docker_ports() {
  command_exists docker || return 0
  timeout 15 docker ps --format '{{.Names}}|{{.Ports}}' 2>/dev/null | awk -F'|' '
    { n=split($2, item, /, */)
      for (i=1; i<=n; i++) {
        if (item[i] !~ /->/) continue
        from=item[i]; sub(/->.*/, "", from); proto=item[i]; sub(/^.*\//, "", proto)
        host=from; sub(/:[^:]*$/, "", host); port=from; sub(/^.*:/, "", port)
        if (host ~ /^127\./ || host == "[::1]" || host == "::1") continue
        if (proto != "tcp" && proto != "udp") continue
        last=port; sub(/^.*-/, "", last); sub(/-.*$/, "", port)
        if (port !~ /^[0-9]+$/ || last !~ /^[0-9]+$/) continue
        for (k=port+0; k<=last+0; k++) if (!seen[k, proto]++) printf "%d\t%s\t%s\n", k, proto, $1
      } }' || true
}

# Ports of the other manager's nodes on this machine; each knows only its own
# state. Fails when that manager is installed but does not answer.
firewall_sibling_ports() {
  local cli="$SBM_BIN_DIR/${SBM_SIBLING_CLI:-}"
  [[ -n ${SBM_SIBLING_CLI:-} && -x "$cli" ]] && grep -qs SBM_LIB "$cli" || return 0
  timeout 20 "$cli" firewall ports --json 2>/dev/null |
    jq -nr 'input | if type=="array" then .[] | select((.port|type)=="number" and (.transport=="tcp" or .transport=="udp")) | "\(.port)\t\(.transport)" else error("no list") end' 2>/dev/null
}

# UFW rules that open plain ports to everyone, as ufw prints them ("allow 22/tcp"); the rest.
firewall_ufw_plain_rules() {
  command_exists ufw || return 0
  LC_ALL=C ufw show added 2>/dev/null | sed -nE "s/^ufw ((allow|limit) [0-9][0-9,:]*(\/(tcp|udp))?)( comment .*)?$/\1/p" || true
}
firewall_ufw_other_rules() {
  command_exists ufw || return 0
  LC_ALL=C ufw show added 2>/dev/null | sed -n 's/^ufw //p' | grep -Ev "^(allow|limit) [0-9][0-9,:]*(/(tcp|udp))?( comment .*)?$" || true
}
# "allow 80,443" → 80/tcp 80/udp 443/tcp 443/udp, one per line.
firewall_rule_ports() {
  awk '{ spec=$2; kinds="tcp udp"; if (spec ~ /\//) { kinds=spec; sub(/^.*\//, "", kinds); sub(/\/.*$/, "", spec) }
    n=split(spec, port, ","); m=split(kinds, kind, " ")
    for (i=1; i<=n; i++) for (j=1; j<=m; j++) print port[i] "/" kind[j] }' | sort -u
}

firewall_ssh_keys() {
  local found
  found=$({ firewall_detect_ssh_ports; firewall_listening_ports 2>/dev/null | awk -F'\t' '$2=="tcp" && $3 ~ /^(sshd|dropbear)/ {print $1}'; } | sort -nu)
  [[ -n "$found" ]] || found=$(firewall_ssh_ports_or_default)
  sed 's#$#/tcp#' <<<"$found"
}
firewall_node_keys() {
  { firewall_collect_protocol_ports; firewall_sibling_ports; } | awk -F'\t' 'NF>=2 {print $1 "/" $2}' | sort -u
}

# Do these rules (iptables -S of one chain) let a new outside connection to
# PORT through? Judged from the text, so rules for single addresses are skipped.
firewall_rules_pass() {
  awk -v port="$1" -v kind="$2" '
    function covers(list,  n, part, i, edge) {
      n=split(list, part, ",")
      for (i=1; i<=n; i++) {
        if (part[i] == port) return 1
        if (split(part[i], edge, ":") == 2 && port+0 >= edge[1]+0 && port+0 <= edge[2]+0) return 1
      }
      return 0
    }
    / -s | -d / { next }
    {
      target=""; ports=""; proto=""; state=""
      for (i=1; i<NF; i++) {
        if ($i == "-j") target=$(i+1)
        else if ($i ~ /^--(ctorigdstport|dport|dports)$/) ports=$(i+1)
        else if ($i == "-p") proto=$(i+1)
        else if ($i == "--ctstate") state=$(i+1)
      }
      if (proto != "" && proto != kind) next
      if (ports != "" && !covers(ports)) next
      if (state ~ /ESTABLISHED|INVALID/ && state !~ /NEW/) next
      if (target == "DROP" || target == "REJECT") { closed=1; exit }
      if (target == "RETURN" || target == "ACCEPT") exit
    }
    END { exit closed }'
}

# Is a published Docker port open? Our own chain, then other people's rules.
firewall_docker_port_open() {
  firewall_rules_pass "$1" "$2" < <(iptables -S "$SBM_DOCKER_CHAIN" 2>/dev/null) &&
    firewall_rules_pass "$1" "$2" < <(iptables -S DOCKER-USER 2>/dev/null)
}

# {active, ports:[{port, transport, program, purpose, fixed, docker, allowed}], rules:[…]}
# purpose: ssh, web, node or other; everything but "other" always stays open.
# rules: UFW rules with conditions of their own, which are never touched.
firewall_ports_json() {
  local listening docker ssh nodes rules other active=false port kind name open=''
  listening=$(firewall_listening_ports) || die '无法读取本机正在监听的端口（缺少 ss 或 netstat）。'
  docker=$(firewall_docker_ports); ssh=$(firewall_ssh_keys); nodes=$(firewall_node_keys || true)
  rules=$(firewall_ufw_plain_rules | firewall_rule_ports); other=$(firewall_ufw_other_rules)
  if LC_ALL=C ufw status 2>/dev/null | pipe_has -i '^status: active'; then active=true; fi
  while IFS=$'\t' read -r port kind name; do
    [[ -n "$port" ]] || continue
    if firewall_docker_port_open "$port" "$kind"; then open+="$port/$kind"$'\n'; fi
  done <<<"$docker"
  jq -n --arg listening "$listening" --arg docker "$docker" --arg ssh "$ssh" --arg nodes "$nodes" --arg rules "$rules" \
    --arg other "$other" --arg open "$open" --argjson active "$active" '
    def lines: split("\n") | map(select(length>0));
    def rows: lines | map(split("\t") | {key:"\(.[0])/\(.[1])", value:(.[2] // "")});
    def inside($list): . as $k | ($k|split("/")) as [$p, $proto]
      | any($list[]; . == $k or ((split("/")) as [$r, $q] | $q == $proto and ($r|contains(":")) and ($p|contains(":")|not)
          and (($r|split(":")|map(tonumber)) as [$a, $b] | ($p|tonumber) >= $a and ($p|tonumber) <= $b)));
    ($listening|rows|from_entries) as $l | ($docker|rows|from_entries) as $d
    | ($ssh|lines) as $ssh | ($nodes|lines) as $nodes | ($rules|lines) as $rules | ($open|lines) as $open
    | ["80/tcp","443/tcp","443/udp"] as $web
    | {active:$active, rules:($other|lines),
       ports:([($l|keys[]), ($d|keys[]), $ssh[], $nodes[], $web[], $rules[]] | unique
         | map(. as $k | (split("/")) as [$p, $proto] | ($d|has($k)) as $dk
           | (if IN($k; $ssh[]) then "ssh" elif IN($k; $web[]) then "web" elif IN($k; $nodes[]) then "node" else "other" end) as $use
           | {port:$p, transport:$proto, program:(if $dk then $d[$k] else ($l[$k] // "") end), purpose:$use, fixed:($use!="other"),
              docker:$dk, allowed:(if $dk then IN($k; $open[]) else ($active|not) or inside($rules) end)})
         | sort_by((.purpose|{ssh:0,web:1,node:2,other:3}[.]), (.port|split(":")[0]|tonumber), .transport))}'
}

firewall_ports_show() {
  local json=${1:-0} data
  data=$(firewall_ports_json) || return 1
  if [[ "$json" == 1 ]]; then printf '%s\n' "$data"; return 0; fi
  jq -r '(if .active then "UFW 已启用。" else "UFW 未启用：下面的端口都能从外面访问。" end),
    (.ports[] | "  \(if .allowed then "开放" else "关闭" end)  \(.port)/\(.transport)  \({ssh:"SSH",web:"网站",node:"节点",other:"其他"}[.purpose])\(if .docker then "（Docker）" else "" end)  \(.program)"),
    (if (.rules|length)>0 then "另有带条件的 UFW 规则（不会改动）：", (.rules[]|"  "+.) else empty end)' <<<"$data"
}

# What is left of an earlier UFW: chains exist but INPUT does not jump to them.
# ufw then believes it is running and only sets the policy to DROP, which
# cuts the machine off.
firewall_ufw_clear_leftovers() {
  local tool prefix rules line chain
  local -a words
  for tool in iptables ip6tables; do
    command_exists "$tool" || continue
    prefix=ufw; [[ $tool == iptables ]] || prefix=ufw6
    rules=$("$tool" -S 2>/dev/null) || continue
    grep -q "^-N $prefix-" <<<"$rules" || continue
    ! grep -Eq "^-A INPUT -j $prefix-before-input$" <<<"$rules" || continue
    log_info "清理 $tool 里没有生效的旧 UFW 规则链。"
    while IFS= read -r line; do
      read -r -a words <<<"${line#-A }"
      "$tool" -D "${words[@]}" || return 1
    done < <(grep -E "^-A (INPUT|OUTPUT|FORWARD) .*-j $prefix-" <<<"$rules" || true)
    while IFS= read -r chain; do "$tool" -F "$chain" || return 1; done < <(sed -n "s/^-N \($prefix-.*\)/\1/p" <<<"$rules")
    while IFS= read -r chain; do "$tool" -X "$chain" || return 1; done < <(sed -n "s/^-N \($prefix-.*\)/\1/p" <<<"$rules")
  done
}

# Active, and INPUT really goes through UFW's rules.
firewall_ufw_hooked() {
  LC_ALL=C ufw status 2>/dev/null | pipe_has -i '^status: active' || return 1
  iptables -C INPUT -j ufw-before-input 2>/dev/null || return 1
  if grep -qsi '^IPV6=yes' /etc/default/ufw && [[ -s /proc/net/if_inet6 ]] && ip6tables -S INPUT >/dev/null 2>&1; then
    ip6tables -C INPUT -j ufw6-before-input 2>/dev/null || return 1
  fi
}

# Turns UFW on, or applies changed files when it is on already.
firewall_ufw_start() {
  firewall_ufw_clear_leftovers || { log_error '旧的 UFW 规则链清理失败。'; return 1; }
  if LC_ALL=C ufw status 2>/dev/null | pipe_has -i '^status: active'; then ufw reload >/dev/null || return 1
  else ufw --force enable >/dev/null || return 1; fi
  service_enable ufw.service >/dev/null 2>&1 || true
  firewall_ufw_hooked || { log_error 'UFW 没有真正生效：INPUT 链没有接上它的规则。'; return 1; }
}

firewall_external_interfaces() {
  { ip -o route show default; ip -o -6 route show default; } 2>/dev/null |
    awk '{for (i=1; i<NF; i++) if ($i == "dev" && $(i+1) != "lo") print $(i+1)}' | grep -E '^[A-Za-z0-9._@-]{1,15}$' | sort -u || true
}

# Writes our part of /etc/ufw/after.init, which UFW runs whenever it starts or
# stops: ports published by Docker that are not in the list (stdin) are
# closed to the outside. Everything else in that file, and rules others put
# into DOCKER-USER, stay as they are.
firewall_write_docker_rules() {
  local want file=/etc/ufw/after.init tmp interfaces interface key bridge docker
  want=$(cat)
  interfaces=$(firewall_external_interfaces)
  docker=$(firewall_docker_ports | awk -F'\t' '{print $1 "/" $2}')
  [[ -n "$interfaces" ]] || { log_error '找不到连接外网的网卡，无法限制 Docker 端口。'; return 1; }
  tmp=$(mktemp /etc/ufw/.after.init.XXXXXX) || return 1
  {
    printf '#!/bin/sh\n%s\n' "$SBM_DOCKER_BEGIN"
    cat <<EOF_INIT
managed_docker_ports() {
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
  for t in iptables ip6tables; do
    command -v \$t >/dev/null 2>&1 || continue
    while \$t -w 5 -D DOCKER-USER -j $SBM_DOCKER_CHAIN 2>/dev/null; do :; done
    \$t -w 5 -F $SBM_DOCKER_CHAIN 2>/dev/null; \$t -w 5 -X $SBM_DOCKER_CHAIN 2>/dev/null
    [ "\$1" = start ] || continue
    \$t -w 5 -N DOCKER-USER 2>/dev/null
    \$t -w 5 -N $SBM_DOCKER_CHAIN 2>/dev/null || continue
    \$t -w 5 -A $SBM_DOCKER_CHAIN -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
EOF_INIT
    while IFS= read -r key; do
      [[ -z "$key" ]] || printf '    $t -w 5 -A %s -p %s -m conntrack --ctorigdstport %s -j RETURN\n' "$SBM_DOCKER_CHAIN" "${key#*/}" "${key%/*}"
    done <<<"$want"
    while IFS= read -r interface; do
      # Published now and not chosen, whatever network the container is on …
      while IFS= read -r key; do
        [[ -n "$key" ]] && ! grep -Fxq -- "$key" <<<"$want" || continue
        printf '    $t -w 5 -A %s -i %s -p %s -m conntrack --ctstate DNAT --ctorigdstport %s -j DROP\n' "$SBM_DOCKER_CHAIN" "$interface" "${key#*/}" "${key%/*}"
      done <<<"$docker"
      # … and whatever is published later.
      for bridge in docker0 br-+ docker_gwbridge; do
        printf '    $t -w 5 -A %s -i %s -o %s -m conntrack --ctstate DNAT -j DROP\n' "$SBM_DOCKER_CHAIN" "$interface" "$bridge"
      done
    done <<<"$interfaces"
    cat <<EOF_INIT
    \$t -w 5 -I DOCKER-USER 1 -j $SBM_DOCKER_CHAIN
  done
  return 0
}
managed_docker_ports "\$1"
$SBM_DOCKER_END
EOF_INIT
    [[ ! -f "$file" ]] || sed -e "/^$SBM_DOCKER_BEGIN\$/,/^$SBM_DOCKER_END\$/d" -e '1{/^#!/d;}' "$file"
  } >"$tmp" || { rm -f "$tmp"; return 1; }
  sh -n "$tmp" || { rm -f "$tmp"; log_error 'Docker 端口规则生成失败。'; return 1; }
  chmod 0750 "$tmp" && mv -f "$tmp" "$file"
}

firewall_pending_dir() { printf '%s/pending\n' "$(firewall_snapshot_dir)"; }

# Keeps what is needed to put UFW back, and arranges that to happen by itself
# unless `firewall confirm` comes first.
firewall_undo_prepare() {
  local dir stamp tool command
  dir=$(firewall_pending_dir); stamp="$(date +%s)-$$"
  rm -rf -- "$dir" && mkdir -p "$dir" && chmod 0700 "$dir" || return 1
  cp -a /etc/ufw "$dir/ufw" && cp -a /etc/default/ufw "$dir/default-ufw" || return 1
  if LC_ALL=C ufw status 2>/dev/null | pipe_has -i '^status: active'; then touch "$dir/active"; fi
  for tool in iptables ip6tables; do
    "$tool" -S 2>/dev/null | sed -n "s/^-P \([A-Z]*\) \([A-Z]*\)$/$tool \1 \2/p" >>"$dir/policies" || true
  done
  cat /proc/sys/kernel/random/boot_id >"$dir/boot" 2>/dev/null || true
  printf '%s\n' "$stamp" >"$dir/stamp" || return 1
  command="$SBM_BIN_DIR/sb"
  [[ -x "$command" ]] || { log_error "找不到 $command，无法安排自动撤销。"; return 1; }
  if [[ $(effective_init_system 2>/dev/null || true) == systemd ]] && systemd-run --quiet --unit "sb-manager-firewall-undo-$stamp" \
    --timer-property=AccuracySec=1s --on-active="$SBM_FIREWALL_UNDO_SECONDS" "$command" firewall undo "$stamp" >/dev/null 2>&1; then return 0; fi
  command_exists setsid || { log_error '无法安排自动撤销（缺少 setsid）。'; return 1; }
  # shellcheck disable=SC2016
  setsid sh -c 'sleep "$1"; exec "$2" firewall undo "$3"' sh "$SBM_FIREWALL_UNDO_SECONDS" "$command" "$stamp" </dev/null >/dev/null 2>&1 &
}

# The timer does not survive a reboot. Maintenance, which runs after every
# start and every 15 minutes, undoes what was neither confirmed nor undone.
firewall_undo_overdue() {
  local dir stamp boot
  dir=$(firewall_pending_dir); stamp=$(cat "$dir/stamp" 2>/dev/null || true)
  [[ "$stamp" =~ ^[0-9]+-[0-9]+$ && -s "$dir/boot" ]] || return 0
  boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)
  if [[ "$boot" == "$(<"$dir/boot")" ]] && (( $(date +%s) < ${stamp%-*} + SBM_FIREWALL_UNDO_SECONDS + 60 )); then return 0; fi
  log_warn '防火墙改动一直没有确认，现在撤销。'
  firewall_undo "$stamp"
}

firewall_undo() {
  local want=${1:-} dir stamp tool chain policy rc=0
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die '撤销防火墙改动需要 root 权限。'
  dir=$(firewall_pending_dir); stamp=$(cat "$dir/stamp" 2>/dev/null || true)
  if [[ -z "$stamp" || ( -n "$want" && "$want" != "$stamp" ) ]]; then
    [[ -n "$want" ]] || log_info '没有等待确认的防火墙改动。'
    return 0
  fi
  ufw --force disable >/dev/null 2>&1 || rc=1
  [[ -e "$dir/ufw/after.init" ]] || rm -f /etc/ufw/after.init
  cp -a "$dir/ufw/." /etc/ufw/ && cp -a "$dir/default-ufw" /etc/default/ufw || rc=1
  if [[ -f "$dir/active" ]]; then ufw --force enable >/dev/null 2>&1 || rc=1
  else
    while read -r tool chain policy; do "$tool" -P "$chain" "$policy" 2>/dev/null || true; done <"$dir/policies"
  fi
  rm -rf -- "$dir"
  (( rc == 0 )) || { log_error '防火墙没有完全恢复，请检查 ufw status。'; return 1; }
  log_ok '防火墙已恢复到改动之前的样子。'
}

firewall_confirm() {
  local dir stamp
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die '确认防火墙改动需要 root 权限。'
  dir=$(firewall_pending_dir); stamp=$(cat "$dir/stamp" 2>/dev/null || true)
  [[ -n "$stamp" ]] || { log_error '没有等待确认的防火墙改动；可能已经自动撤销。'; return 1; }
  firewall_ufw_hooked || { log_error 'UFW 没有生效，不能确认；改动会自动撤销。'; return 1; }
  rm -rf -- "$dir"
  if command_exists systemctl; then systemctl stop "sb-manager-firewall-undo-$stamp.timer" >/dev/null 2>&1 || true; fi
  log_ok '防火墙改动已确认。'
}

# firewall_only ASSUME_YES DRY_RUN LIST: what is open afterwards is SSH, 80,
# 443, the nodes of both managers and LIST ("8080/tcp,5000:5100/udp", or none).
firewall_only() {
  local assume_yes=$1 dry_run=$2 list=$3 want nodes key port rule dir docker closed=''
  local -a ports=()
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die '配置 UFW 需要 root 权限。'
  [[ "$list" == none ]] && list=''
  IFS=, read -r -a ports <<<"$list"
  for key in "${ports[@]}"; do
    [[ "$key" =~ ^[0-9]{1,5}(:[0-9]{1,5})?/(tcp|udp)$ ]] || usage_die "端口写法无效：$key（例：8080/tcp 或 5000:5100/udp）"
    port=${key%/*}
    validate_port "${port%:*}" && validate_port "${port#*:}" && (( ${port%:*} <= ${port#*:} )) || usage_die "端口无效：$key"
  done
  if [[ -f "$(firewall_pending_dir)/stamp" ]]; then
    die '上一次防火墙改动还在等待确认：执行 sb firewall confirm 保留，或 sb firewall undo 撤销。'
  fi
  if service_active firewalld.service 2>/dev/null; then die 'firewalld 正在运行，不能同时启用 UFW。'; fi
  nodes=$(firewall_node_keys) || die "读不到本机另一个脚本（${SBM_SIBLING_CLI:-}）的节点端口，继续会把它们关掉；没有改动防火墙。"
  want=$({ firewall_ssh_keys; printf '%s\n' 80/tcp 443/tcp 443/udp "$nodes"; printf '%s\n' "${ports[@]}"; } | sed '/^$/d' | sort -u -t/ -k1,1n -k2,2)
  docker=$(firewall_docker_ports)
  printf '将只开放：%s\n' "$(paste -sd' ' <<<"$want")"
  while IFS= read -r rule; do
    [[ -n "$rule" ]] || continue
    grep -Fxq -- "${rule#* }" <<<"$want" || closed+="  删除规则：$rule"$'\n'
  done < <(firewall_ufw_plain_rules | sort -u)
  printf '%s' "$closed"
  while IFS=$'\t' read -r port key rule; do
    [[ -z "$port" ]] || grep -Fxq -- "$port/$key" <<<"$want" || printf '  关闭 Docker 端口：%s/%s（%s）\n' "$port" "$key" "$rule"
  done <<<"$docker"
  rule=$(firewall_ufw_other_rules)
  [[ -z "$rule" ]] || printf '带条件的 UFW 规则不改动：\n%s\n' "$(sed 's/^/  /' <<<"$rule")"
  if [[ "$dry_run" == 1 ]]; then return 0; fi
  if [[ "$assume_yes" != 1 ]]; then confirm '按上面的列表设置防火墙？' N || return 0; fi
  if ! command_exists ufw; then log_info '正在安装 UFW…'; firewall_package_install ufw; fi
  command_exists ufw || die 'UFW 安装后仍未找到 ufw。'
  dir=$(firewall_snapshot_dir)
  firewall_snapshot_iptables "$dir" "$(now_stamp)"
  firewall_undo_prepare || { rm -rf -- "$(firewall_pending_dir)"; die '没有改动防火墙。'; }
  if ! firewall_only_apply "$want" "$docker"; then
    log_error '防火墙设置失败，正在恢复。'
    firewall_undo || true
    return 1
  fi
  log_ok "防火墙已生效。$((SBM_FIREWALL_UNDO_SECONDS / 60)) 分钟内没有确认会自动撤销：新开一个 SSH 窗口能登录后，执行 sb firewall confirm。"
}

firewall_only_apply() {
  local want=$1 docker=$2 rules rule key
  rules=$(firewall_ufw_plain_rules | sort -u)
  # Open first, close afterwards: an active UFW applies each line at once.
  while IFS= read -r key; do
    grep -Fxq -- "limit $key" <<<"$rules" || ufw allow "$key" >/dev/null || return 1
  done <<<"$want"
  while IFS= read -r rule; do
    [[ -n "$rule" ]] && ! grep -Fxq -- "${rule#* }" <<<"$want" || continue
    ufw --force delete "${rule%% *}" "${rule#* }" >/dev/null || return 1
  done <<<"$rules"
  ufw default deny incoming >/dev/null || return 1
  if [[ -n "$docker" ]] || command_exists docker; then firewall_write_docker_rules <<<"$want" || return 1; fi
  firewall_ufw_start
}

# firewall_setup_ufw ASSUME_YES DRY_RUN LISTENING: with LISTENING=1 every port
# already in use is allowed first, so enabling UFW interrupts nothing.
firewall_setup_ufw() {
  local assume_yes=${1:-0} dry_run=${2:-0} listening=${3:-0} port kind program count=0 stamp dir ssh_ports protocol_ports listening_ports=''
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die '安装和配置 UFW 需要 root 权限。'
  ssh_ports=$(firewall_ssh_ports_or_default)
  protocol_ports=$(firewall_collect_protocol_ports | sort -u)
  if [[ "$listening" == 1 ]]; then
    listening_ports=$(firewall_listening_ports) || die '无法读取本机正在监听的端口（缺少 ss 或 netstat），没有改动防火墙。'
    [[ -n "$listening_ports" ]] || die '没有读到任何对外监听的端口，结果不可信，没有改动防火墙。'
  fi
  printf 'UFW 变更预览：\n'
  printf '  SSH 探测端口：%s/TCP\n' "$(paste -sd',' <<<"$ssh_ports")"
  printf '  基础 Web 端口：80/TCP、443/TCP\n'
  printf '  兼容放行端口：22/TCP\n'
  if [[ -n "$protocol_ports" ]]; then
    while IFS=$'\t' read -r port kind; do printf '  协议端口：%s/%s\n' "$port" "${kind^^}"; done <<<"$protocol_ports"
  else
    printf '  协议端口：无\n'
  fi
  if [[ -n "$listening_ports" ]]; then
    while IFS=$'\t' read -r port kind program; do printf '  正在使用：%s/%s（%s）\n' "$port" "${kind^^}" "$program"; done <<<"$listening_ports"
  fi
  printf '  当前规则将保存到：%s/\n' "$(firewall_snapshot_dir)"
  if [[ "$dry_run" == 1 ]]; then
    command_exists ufw || printf '  UFW 尚未安装，正式执行时会安装。\n'
    return 0
  fi
  if [[ "$assume_yes" != 1 ]]; then
    confirm '确认按上述预览安装并启用 UFW？' N || return 0
  fi
  if ! command_exists ufw; then
    log_info '正在安装 UFW…'
    firewall_package_install ufw
  fi
  command_exists ufw || die 'UFW 安装后仍未找到 ufw。'
  stamp=$(now_stamp); dir=$(firewall_snapshot_dir)
  firewall_snapshot_iptables "$dir" "$stamp"
  firewall_snapshot_ufw "$dir" "$stamp"
  while IFS= read -r port; do
    [[ -n "$port" ]] || continue
    ufw allow "$port/tcp" >/dev/null
    log_ok "UFW 已允许 ${port}/TCP"
  done < <(printf '%s\n' 22 80 443 "$ssh_ports" | sort -nu)
  while IFS=$'\t' read -r port kind; do
    [[ -n "$port" && -n "$kind" ]] || continue
    ufw allow "${port}/${kind}" >/dev/null
    count=$((count + 1))
  done <<<"$protocol_ports"
  if [[ -n "$listening_ports" ]]; then
    while IFS=$'\t' read -r port kind program; do
      ufw allow "${port}/${kind}" >/dev/null
      log_ok "UFW 已允许 ${port}/${kind^^}（${program}）"
    done <<<"$listening_ports"
  fi
  if ! firewall_ufw_hooked; then
    if ! firewall_ufw_start; then ufw --force disable >/dev/null 2>&1 || true; log_error '已停用 UFW，避免把这台机器关在外面。'; return 1; fi
    log_ok 'UFW 已启用。'
  else
    log_info 'UFW 已处于启用状态。'
  fi
  log_ok "UFW 已放行 SSH 实际监听端口、22/TCP、80/TCP、443/TCP；协议端口额外放行 ${count} 条。撤销：ufw disable"
  log_warn '请确认云安全组也已放行 SSH 实际监听端口和所需协议端口。'
}

firewall_status() {
  local json=${1:-0} ufw_state fail2ban_state ufw_enabled=false fail2ban_enabled=false
  if command_exists ufw; then
    ufw_state=$(ufw status 2>/dev/null | sed -n '1p' || true)
    [[ "$ufw_state" =~ :[[:space:]]*active$ ]] && ufw_enabled=true
    [[ "$json" == 1 ]] || printf 'UFW       : %s\n' "${ufw_state:-已安装}"
  else
    [[ "$json" == 1 ]] || printf 'UFW       : 未安装\n'
  fi
  if command_exists fail2ban-client; then
    fail2ban_state=$(fail2ban-client status sshd 2>/dev/null | sed -n '1p' || true)
    fail2ban_enabled=$(fail2ban-client status sshd >/dev/null 2>&1 && echo true || echo false)
    [[ "$json" == 1 ]] || printf 'Fail2ban  : %s\n配置文件  : %s\n' "${fail2ban_state:-已安装}" "$SBM_FAIL2BAN_CONFIG"
  else
    [[ "$json" == 1 ]] || printf 'Fail2ban  : 未安装\n'
  fi
  if [[ "$json" == 1 ]]; then
    jq -n --argjson ufw_installed "$(command_exists ufw && echo true || echo false)" --argjson ufw_active "$ufw_enabled" \
      --argjson fail2ban_installed "$(command_exists fail2ban-client && echo true || echo false)" --argjson fail2ban_active "$fail2ban_enabled" \
      --arg config "$SBM_FAIL2BAN_CONFIG" '{ufw:{installed:$ufw_installed,active:$ufw_active},fail2ban:{installed:$fail2ban_installed,active:$fail2ban_active,config:$config}}'
  fi
}

firewall_is_blanket_deny() {
  local target='' token skip=0
  for token in "$@"; do
    if (( skip == 1 )); then skip=0; continue; fi
    case "$token" in
      -j) continue;;
      DROP|REJECT) target=$token;;
      --reject-with) skip=1;;
      --reject-with=*) continue;;
      *) return 1;;
    esac
  done
  [[ "$target" == DROP || "$target" == REJECT ]]
}

firewall_clear_iptables_input_deny() {
  local assume_yes=${1:-0} stamp dir tool line policy spec changed=0
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die '清理 iptables 规则需要 root 权限。'
  if [[ "$assume_yes" != 1 ]]; then
    confirm '将备份并移除 INPUT 链的全局 DROP/REJECT，必要时把策略改为 ACCEPT，继续？' N || return 0
  fi
  command_exists iptables || die '未找到 iptables。'
  stamp=$(now_stamp); dir=$(firewall_snapshot_dir); firewall_snapshot_iptables "$dir" "$stamp"
  printf 'iptables 规则备份：%s/%s-{iptables,ip6tables}.rules\n' "$dir" "$stamp"
  for tool in iptables ip6tables; do
    command_exists "$tool" || continue
    mapfile -t lines < <("$tool" -S INPUT 2>/dev/null || true)
    for line in "${lines[@]}"; do
      [[ "$line" == -A\ INPUT\ * ]] || continue
      read -r -a spec <<<"${line#-A INPUT }"
      firewall_is_blanket_deny "${spec[@]}" || continue
      "$tool" -D INPUT "${spec[@]}" || true
      log_ok "已移除 ${tool} INPUT 全局 ${spec[*]}"
      changed=1
    done
    policy=$("$tool" -S INPUT 2>/dev/null | awk '$1=="-P" && $2=="INPUT" && !seen {print $3; seen=1}')
    if [[ "$policy" == DROP || "$policy" == REJECT ]]; then
      "$tool" -P INPUT ACCEPT
      log_ok "已将 ${tool} INPUT 默认策略改为 ACCEPT（原策略：$policy）"
      changed=1
    fi
  done
  (( changed == 1 )) || log_warn '未发现 INPUT 链的全局 DROP/REJECT；规则未改变。'
}
