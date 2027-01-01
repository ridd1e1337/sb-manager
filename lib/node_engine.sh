#!/usr/bin/env bash
# shellcheck shell=bash
# Core-specific part of node.sh (which loads this file); what is shared with
# xray-manager is in node.sh.

# ECH key pair for a node: the server keeps the keys, the client gets the
# config list. Returns {inbound:{tls:{ech}},outbound:{tls:{ech}}}.
node_ech_extension() {
  local name=$1 binary output
  validate_domain "$name" || { log_error '--ech 需要一个域名（ECH 对外公开的名称）。'; return 1; }
  binary=${SBM_SING_BOX_BIN:-sing-box}
  [[ -x "$binary" ]] || command_exists "$binary" || { log_error '生成 ECH 密钥需要已安装的 sing-box 核心：sb core update。'; return 1; }
  output=$("$binary" generate ech-keypair "$name" 2>/dev/null) || { log_error '当前 sing-box 无法生成 ECH 密钥。'; return 1; }
  jq -Rsc 'split("\n") | map(select(length>0)) as $l
    | ($l | index("-----BEGIN ECH KEYS-----")) as $k
    | if $k==null or ($l[0]!="-----BEGIN ECH CONFIGS-----") then error("unexpected ech-keypair output") else
        {inbound:{tls:{ech:{enabled:true,key:$l[$k:]}}},outbound:{tls:{ech:{enabled:true,config:$l[:$k]}}}} end' <<<"$output" \
    || { log_error '无法解析 sing-box 的 ECH 密钥输出。'; return 1; }
}

# Nodes a Cloudflare Tunnel can point at (see lib/tunnel.sh).
tunnel_node_supported() { [[ $(jq -r '.protocol' <<<"$1") == *-cf ]]; }

# Ready-made nodes for `tunnel new` (lib/tunnel.sh).
tunnel_presets_json() {
  jq -cn '[{id:"vless-ws",name:"VLESS + WebSocket"},{id:"vmess-ws",name:"VMess + WebSocket"}]'
}
tunnel_preset_args() {
  case "$1" in
    vless-ws) printf '%s\n' vless-ws-cf;;
    vmess-ws) printf '%s\n' vmess-ws-cf;;
  esac
}

node_protocol_label() {
  case "$1" in
    vmess-ws-cf) printf 'VMess-WS-CF' ;;
    vless-ws-cf) printf 'VLESS-WS-CF' ;;
    shadowsocks) printf 'Shadowsocks 2022' ;;
    anytls) printf 'AnyTLS' ;;
    hysteria2) printf 'Hysteria2' ;;
    trojan) printf 'Trojan TLS' ;;
    vmess) printf 'VMess' ;;
    hysteria) printf 'Hysteria' ;;
    direct) printf '端口转发' ;;
    tuic) printf 'TUIC' ;;
    vless) printf 'VLESS' ;;
    socks) printf 'SOCKS5' ;;
    http) printf 'HTTP Proxy' ;;
    mixed) printf 'SOCKS5 + HTTP' ;;
    naive) printf 'NaiveProxy' ;;
    shadowtls) printf 'ShadowTLS v3' ;;
    snell) printf 'Snell' ;;
    wireguard) printf 'WireGuard' ;;
    openvpn) printf 'OpenVPN' ;;
    masque) printf 'MASQUE' ;;
    ikev2) printf 'IKEv2' ;;
    sstp) printf 'SSTP' ;;
    *) printf '%s' "$1" ;;
  esac
}

singbox_port_in_use() {
  local kind=$1 port=$2 flags
  command_exists ss || return 1
  [[ "$kind" == tcp ]] && flags=-ltnp || flags=-lunp
  # Alpine's gcompat launcher reports the process name as ld-musl/ld-linux
  # in `ss -p`, even though the command is sing-box.  Accept that launcher
  # name so status and health checks do not report healthy listeners as down.
  ss -H "$flags" 2>/dev/null | awk -v p="$port" '
    $0 ~ /sing-box|ld-(musl|linux)/ {
      address = ($1 == "udp" || $1 == "tcp") ? $5 : $4
      if (address ~ (":" p "$")) found=1
    }
    END {exit !found}
  '
}

node_runtime_port_in_use() {
  local node=$1 kind=$2 state=${3:-$SBM_STATE} engine port
  engine=$(state_node_engine "$node" "$state") || return 1
  if declare -F nginx_stream_effective_node >/dev/null 2>&1; then
    node=$(nginx_stream_effective_node "$state" "$node") || return 1
  fi
  port=$(jq -r '.port' <<<"$node") || return 1
  case "$engine" in
    sing-box) singbox_port_in_use "$kind" "$port" ;;
    *) return 1 ;;
  esac
}

node_list_json() {
  local tag=${1:-} region=${2:-} excluded=''
  [[ ! -r "$SBM_EXPORTS/substore.excluded" ]] || excluded=$(<"$SBM_EXPORTS/substore.excluded")
  jq --arg tag "$tag" --arg region "$region" --arg excluded "$excluded" '
    ($excluded | split("\n") | map(select(length>0) | split("\t") | {key:.[0], value:(.[2] // "")}) | from_entries) as $ex |
    [.nodes[]
    | select($tag=="" or (.metadata.tags | index($tag)) != null)
    | select($region=="" or .metadata.region==$region)
    | .substore_sync //= "on"
    | if .substore_sync=="off" then .substore_excluded="已关闭此入站的中心 Sub-Store 同步"
      elif .enabled and ($ex[.id] // null)!=null then .substore_excluded=$ex[.id] else . end]
    | map(
        # Private keys stay on the machine: a listing shows that they exist, not what they are.
        (if (.singbox.inbound.tls.ech.key // null)!=null then .singbox.inbound.tls.ech.key=["<redacted>"] else . end)
        | (if (.singbox.inbound.tls.reality.private_key // "")!="" then .singbox.inbound.tls.reality.private_key="<redacted>" else . end)
        | (if (.singbox.inbound.tls.key // null)!=null then .singbox.inbound.tls.key=["<redacted>"] else . end))' "$SBM_STATE"
}

_node_add() {
  local type=$1; shift
  local cred_uuid='' cred_password='' cred_short_id=''
  local id='' name='' port='' domain='' address='' address_supplied=0 address_source=auto path='' method='2022-blake3-aes-256-gcm' network='tcp' mux=true enabled=true obfs='' obfs_host='' obfs_min_packet_size=512 obfs_max_packet_size=1200 disable_chrome_parrot=false bbr_profile='' brutal_debug=false masquerade='' security='tls' flow='auto' handshake_server='' handshake_port=443 congestion_control='cubic' strict_mode=true wildcard_sni='off' snell_version=5 snell_mode=default realm_id='' realm_ip_version=0 realm_port_mapping=false inbound_json='{}' outbound_json='{}'
  local substore_sync=on remark='' region='' purpose='' line='' tags='' proxy_listen='127.0.0.1' proxy_listen_supplied=0 vless_listen='::'
  local security_supplied=0 up_mbps=100 down_mbps=100 direct_target='' direct_mode=direct network_supplied=0 ech_name='' public_port=''
  local value vpn_subnet='' vpn_mtu=1420 ike_port=500 kind
  while (($#)); do
    case "$1" in
      --listen) proxy_listen=${2:?}; proxy_listen_supplied=1; shift 2;;
      --id) id=${2:?}; shift 2;; --name) name=${2:?}; shift 2;; --port) port=${2:?}; shift 2;;
      --public-port) public_port=${2:?}; node_public_port_patch '{}' "$public_port" >/dev/null || return 1; shift 2;;
      --uuid) cred_uuid=${2:?}; shift 2;; --password) cred_password=${2:?}; shift 2;; --short-id) cred_short_id=${2:?}; shift 2;;
      --domain) domain=${2:?}; shift 2;; --address) address=${2:?}; address_supplied=1; address_source=manual; shift 2;; --path) path=${2:?}; shift 2;;
      --method) method=${2:?}; shift 2;; --network) network=${2:?}; network_supplied=1; shift 2;; --no-mux) mux=false; shift;;
      --obfs) obfs=${2:?}; shift 2;; --obfs-host) obfs_host=${2:?}; shift 2;; --obfs-min-packet-size) obfs_min_packet_size=${2:?}; shift 2;; --obfs-max-packet-size) obfs_max_packet_size=${2:?}; shift 2;; --disable-chrome-parrot) disable_chrome_parrot=true; shift;; --bbr-profile) bbr_profile=${2:?}; shift 2;; --brutal-debug) brutal_debug=true; shift;; --masquerade) masquerade=${2:?}; shift 2;; --disabled) enabled=false; shift;;
      --security) security=${2:?}; security_supplied=1; shift 2;;
      --up-mbps) up_mbps=${2:?}; shift 2;; --down-mbps) down_mbps=${2:?}; shift 2;;
      --target) direct_target=${2:?}; shift 2;; --mode) direct_mode=${2:?}; shift 2;;
      --ech) ech_name=${2:?}; shift 2;;
      --subnet) vpn_subnet=${2:?}; shift 2;; --mtu) vpn_mtu=${2:?}; shift 2;;
      --flow) (($# >= 2)) || usage_die '缺少 flow 值；可显式传空字符串。'; flow=$2; shift 2;;
      --transport|--host|--service-name|--xhttp-mode|--tls-server-name|--fingerprint|--alpn|--allow-insecure|--pinned-cert-sha256|--verify-name|--packet-encoding|--vless-encryption|--vless-decryption|--transport-json|--tls-json|--sockopt-json|--fallbacks|--fallback-dest|--sniffing|--sniff-dest|--tcp-fast-open|--accept-proxy-protocol)
        usage_die "$1 不是 sing-box 节点参数；VLESS 传输与 TLS 细节请用 --sing-box-inbound-json/--sing-box-outbound-json。";;
      --handshake-server) handshake_server=${2:?}; shift 2;; --handshake-port) handshake_port=${2:?}; shift 2;;
      --congestion-control) congestion_control=${2:?}; shift 2;;
      --strict-mode) strict_mode=${2:?}; shift 2;; --wildcard-sni) wildcard_sni=${2:?}; shift 2;; --quic) network=udp; shift;;
      --snell-version) snell_version=${2:?}; shift 2;; --snell-mode) snell_mode=${2:?}; shift 2;;
      --realm-id) realm_id=${2:?}; shift 2;; --realm-ip-version) realm_ip_version=${2:?}; shift 2;; --realm-port-mapping) realm_port_mapping=true; shift;;
      --sing-box-inbound-json|--inbound-json) inbound_json=$(node_json_argument "${2:?}"); node_validate_json_object 'sing-box inbound JSON' "$inbound_json"; node_reject_redacted "$inbound_json"; shift 2;;
      --sing-box-outbound-json|--outbound-json) outbound_json=$(node_json_argument "${2:?}"); node_validate_json_object 'sing-box outbound JSON' "$outbound_json"; shift 2;;
      --substore-sync)
        substore_sync=${2-}
        [[ "$substore_sync" == on || "$substore_sync" == off ]] || die '--substore-sync 只接受 on 或 off'
        shift 2;;
      --remark) [[ $# -ge 2 ]] || die '缺少备注'; remark=$2; shift 2;; --region) [[ $# -ge 2 ]] || die '缺少地区'; region=$2; shift 2;; --purpose) [[ $# -ge 2 ]] || die '缺少用途'; purpose=$2; shift 2;; --line) [[ $# -ge 2 ]] || die '缺少线路'; line=$2; shift 2;; --tags) [[ $# -ge 2 ]] || die '缺少标签'; tags=$2; shift 2;;
      *) die "未知参数：$1";;
    esac
  done
  domain=${domain%.}; domain=${domain,,}
  if [[ "$SBM_SKIP_INIT" != 1 ]] && ! command_exists ss && declare -F dependency_require_feature >/dev/null 2>&1; then
    dependency_require_feature probe || die '节点端口探测需要 iproute2/ss；请运行 sb deps install probe。'
  fi
  if [[ "$proxy_listen_supplied" == 1 ]]; then
    case "$type" in socks|socks5|http|mixed|vless|direct|redirect|tproxy) ;; *) usage_die '--listen 目前仅用于 VLESS、端口转发与 socks/http/mixed 代理入口。';; esac
  fi
  local protocol base transport secret node_secret='' node candidate user_secret_path default_address created_at reality_secret='' snell_obfs_mode snell_obfs_host
  if [[ "$type" == vless && "$proxy_listen_supplied" == 1 ]]; then
    validate_ipv4 "$proxy_listen" || validate_ipv6 "$proxy_listen" || usage_die 'VLESS 监听地址必须是 IP。'
    vless_listen=$proxy_listen
  fi
  default_address=$(jq -r '.settings.default_server_address // ""' "$SBM_STATE")
  case "$type" in
    vless-ws-cf)
      protocol=vless-ws-cf; base=vless-cf; transport=tcp
      [[ -n "$port" ]] || port=$(node_choose_port tcp)
      [[ -n "$path" ]] || path="/$(random_hex 16)-vl"
      path=$(normalize_ws_path "$path")
      [[ -n "$name" ]] || name='VLESS WS Cloudflare'
      [[ -n "$address" ]] || address=$domain
      secret=$(jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}')
      ;;
    vmess|vmess-ws-cf)
      protocol=vmess-ws-cf; base=vmess-cf; transport=tcp
      [[ -n "$port" ]] || port=$(node_choose_port tcp)
      [[ -n "$path" ]] || path="/$(random_hex 16)-vm"
      path=$(normalize_ws_path "$path")
      [[ -n "$name" ]] || name='VMess WS Cloudflare'
      [[ -n "$address" ]] || address=$domain
      secret=$(jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}')
      ;;
    ss|shadowsocks)
      protocol=shadowsocks; base=ss; transport=tcp
      [[ -n "$port" ]] || port=8388
      [[ -n "$name" ]] || name='Shadowsocks 2022'
      [[ -n "$address" ]] || address=$default_address
      case "$method" in 2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) ;; *) die "仅支持 Shadowsocks 2022 方法。";; esac
      [[ "$network" == tcp ]] || die "首个版本仅启用推荐的 Shadowsocks TCP + multiplex 模式。"
      secret=$(jq -n --arg password "$(ss2022_key "$method")" '{password:$password}')
      ;;
    anytls)
      protocol=anytls; base=anytls; transport=tcp
      [[ -n "$port" ]] || port=443
      [[ -n "$domain" ]] || die "AnyTLS 必须指定 --domain。"
      validate_domain "$domain" || die "无效域名：$domain"
      [[ -n "$name" ]] || name='AnyTLS'
      [[ -n "$address" ]] || address=${default_address:-$domain}
      secret=$(jq -n --arg password "$(random_password 24)" '{password:$password}')
      ;;
    hy2|hysteria2)
      protocol=hysteria2; base=hy2; transport=udp
      [[ -n "$port" ]] || port=443
      [[ -n "$domain" ]] || die "Hysteria2 必须指定 --domain。"
      validate_domain "$domain" || die "无效域名：$domain"
      [[ -n "$name" ]] || name='Hysteria2'
      [[ -n "$address" ]] || address=${default_address:-$domain}
      if [[ -n "$obfs" && "$obfs" != salamander && "$obfs" != gecko ]]; then die "Hysteria2 混淆必须是 salamander 或 gecko。"; fi
      if [[ "$obfs" == gecko ]]; then
        version_ge "$(core_current_version)" 1.14.0-rc.1 || die 'Gecko 混淆需要 sing-box 1.14+ 核心。'
        [[ "$obfs_min_packet_size" =~ ^[0-9]+$ ]] && (( obfs_min_packet_size >= 64 && obfs_min_packet_size <= 1500 )) || die 'Gecko 最小包长必须是 64-1500 的整数。'
        [[ "$obfs_max_packet_size" =~ ^[0-9]+$ ]] && (( obfs_max_packet_size >= 64 && obfs_max_packet_size <= 1500 )) || die 'Gecko 最大包长必须是 64-1500 的整数。'
        (( obfs_min_packet_size <= obfs_max_packet_size )) || die 'Gecko 最小包长不能大于最大包长。'
      fi
      if [[ "$disable_chrome_parrot" == true ]]; then
        version_ge "$(core_current_version)" 1.14.0-rc.1 || die 'Chrome QUIC 指纹开关需要 sing-box 1.14+ 核心。'
      fi
      case "$bbr_profile" in ''|conservative|standard|aggressive) ;; *) die 'Hysteria2 BBR profile 必须是 conservative、standard 或 aggressive。';; esac
      if [[ -n "$bbr_profile" || "$brutal_debug" == true ]]; then
        version_ge "$(core_current_version)" 1.14.0-rc.1 || die 'Hysteria2 BBR profile/debug 需要 sing-box 1.14+ 核心。'
      fi
      case "$realm_ip_version" in 0|4|6) ;; *) die 'Realm IP 版本必须是 0、4 或 6。';; esac
      if [[ -n "$realm_id" ]]; then
        [[ "$realm_id" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]] || die "无效 Realm ID：$realm_id"
        [[ $(jq -r '.realm.enabled // false' "$SBM_STATE") == true ]] || die '请先启用全局 Hysteria Realm，再为节点指定 --realm-id。'
        version_ge "$(core_current_version)" 1.14.0-rc.1 || die 'Hysteria Realm 需要 sing-box 1.14+ 核心。'
      fi
      secret=$(jq -n --arg password "$(random_password 24)" --arg obfs_password "$([[ -n "$obfs" ]] && random_password 18 || true)" '{password:$password,obfs_password:$obfs_password}')
      ;;
    trojan)
      protocol=trojan; base=trojan; transport=tcp; port=${port:-443}; domain=${domain:?Trojan 必须指定 --domain。}; validate_domain "$domain" || die "无效域名：$domain"; name=${name:-Trojan}; address=${address:-${default_address:-$domain}}; secret=$(jq -n --arg password "$(random_password 24)" '{password:$password}')
      ;;
    vmess-std|vmess-tcp)
      # Plain VMess; `vmess` stays the Cloudflare WebSocket template.
      protocol=vmess; base=vmess; transport=tcp; (( security_supplied )) || security=none
      case "$security" in none) domain='';; tls) validate_domain "$domain" || die 'VMess TLS 需要有效的 --domain。';; *) die 'VMess security 必须是 none 或 tls。';; esac
      [[ -n "$port" ]] || port=$(node_choose_port tcp) || return 1
      name=${name:-VMess}; address=${address:-${default_address:-$domain}}; secret=$(jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}')
      ;;
    hysteria|hy1)
      protocol=hysteria; base=hy1; transport=udp; port=${port:-443}; domain=${domain:?Hysteria 必须指定 --domain。}; validate_domain "$domain" || die "无效域名：$domain"
      [[ "$up_mbps" =~ ^[1-9][0-9]{0,5}$ && "$down_mbps" =~ ^[1-9][0-9]{0,5}$ ]] || die '--up-mbps / --down-mbps 须为 1-999999 的整数。'
      case "$obfs" in ''|xplus) ;; *) die 'Hysteria 的 --obfs 只能是 xplus。';; esac
      name=${name:-Hysteria}; address=${address:-${default_address:-$domain}}; secret=$(jq -n --arg password "$(random_password 24)" '{password:$password}')
      [[ -z "$obfs" ]] || node_secret=$(jq -n --arg p "$(random_password 18)" '{obfs_password:$p}')
      ;;
    direct|redirect|tproxy)
      # Listeners without users: a port forward or a transparent-proxy entry.
      protocol=direct; base=$type; [[ "$type" == direct ]] || direct_mode=$type
      case "$direct_mode" in direct|redirect|tproxy) ;; *) die '--mode 只能是 direct、redirect 或 tproxy。';; esac
      port=${port:?必须指定 --port。}; name=${name:-$direct_mode}
      (( network_supplied )) || network=''
      case "$network" in ''|tcp|udp) ;; *) die '--network 只能是 tcp 或 udp（不指定为两者）。';; esac
      [[ "$direct_mode" != redirect ]] || network=tcp
      if [[ "$direct_mode" == direct ]]; then
        [[ "$direct_target" =~ ^(.+):([0-9]{1,5})$ ]] || die '请用 --target HOST:PORT 指定转发目标。'
        validate_address "${BASH_REMATCH[1]}" || die "无效转发目标：$direct_target"
        validate_port "${BASH_REMATCH[2]}" || die "无效转发端口：$direct_target"
      else [[ -z "$direct_target" ]] || die "--target 只用于端口转发（direct）。"; fi
      case "$network" in tcp) transport=tcp;; udp) transport=udp;; *) transport=tcp;; esac
      address=${address:-${default_address:-}}; secret='{}'
      ;;
    tuic)
      protocol=tuic; base=tuic; transport=udp; port=${port:-443}; domain=${domain:?TUIC 必须指定 --domain。}; validate_domain "$domain" || die "无效域名：$domain"; name=${name:-TUIC}; address=${address:-${default_address:-$domain}}; case "$congestion_control" in cubic|new_reno|bbr) ;; *) die 'TUIC 拥塞控制必须是 cubic、new_reno 或 bbr。';; esac; secret=$(jq -n --arg uuid "$(random_uuid)" --arg password "$(random_password 24)" '{uuid:$uuid,password:$password}')
      ;;
    vless)
      protocol=vless; base=vless; transport=tcp; port=${port:-443}
      [[ "$security" == tls || "$security" == reality ]] || die 'VLESS security 必须是 tls 或 reality（sing-box 不运行无加密 VLESS）。'
      if [[ "$security" == reality && -z "$domain" ]]; then domain=$SBM_RECOMMENDED_REALITY_SNI; fi
      validate_domain "$domain" || die 'VLESS TLS/Reality 需要有效域名。'
      name=${name:-VLESS}; address=${address:-${default_address:-$domain}}
      [[ "$flow" != auto ]] || flow=xtls-rprx-vision
      case "$flow" in ''|xtls-rprx-vision) ;; *) die 'VLESS flow 仅支持 xtls-rprx-vision 或空值。';; esac
      if [[ "$security" == reality ]]; then
        [[ -n "$handshake_server" ]] || handshake_server=$domain  # REALITY target defaults to the SNI site
        validate_domain "$handshake_server" || validate_ipv4 "$handshake_server" || validate_ipv6 "$handshake_server" || die 'Reality 握手目标必须是域名或 IP。'
        reality_target_require_not_cloudflare "$handshake_server" || exit 1
        validate_port "$handshake_port" || die '无效 Reality 握手端口。'
      fi
      secret=$(jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}') || return 1
      [[ "$security" != reality ]] || reality_secret=$(protocol_vless_generate_reality_secret) || return 1
      ;;
    naive)
      protocol=naive; base=naive; [[ "$network" == tcp || "$network" == udp ]] || die 'Naive network 必须是 tcp 或 udp。'; transport=$network; port=${port:-443}; domain=${domain:?Naive 必须指定 --domain。}; validate_domain "$domain" || die "无效域名：$domain"; name=${name:-Naive}; address=${address:-${default_address:-$domain}}; secret=$(jq -n --arg username "$(random_hex 12)" --arg password "$(random_password 24)" '{username:$username,password:$password}')
      ;;
    shadowtls)
      protocol=shadowtls; base=shadowtls; transport=tcp; port=${port:-443}; handshake_server=${handshake_server:-$SBM_RECOMMENDED_REALITY_SNI}; validate_domain "$handshake_server" || die "无效握手域名：$handshake_server"; validate_port "$handshake_port" || die "无效握手端口：$handshake_port"; case "$strict_mode" in true|false) ;; *) die 'strict-mode 必须是 true 或 false。';; esac; case "$wildcard_sni" in off|authed|all) ;; *) die 'wildcard-sni 必须是 off、authed 或 all。';; esac; name=${name:-ShadowTLS}; address=${address:-${default_address:-$handshake_server}}; domain=$handshake_server; secret=$(jq -n --arg password "$(random_password 24)" '{password:$password}')
      secret=$(jq --arg key "$(ss2022_key 2022-blake3-aes-128-gcm)" '.shadowsocks_password=$key' <<<"$secret")
      node_secret=$(jq -n --arg key "$(ss2022_key 2022-blake3-aes-128-gcm)" '{shadowsocks_server_password:$key}')
      ;;
    socks|socks5|http|mixed)
      protocol=$type; [[ "$protocol" != socks5 ]] || protocol=socks
      base=$protocol; transport=tcp; port=${port:-1080}; name=${name:-$protocol}
      case "$proxy_listen" in 127.0.0.1|::1|0.0.0.0|::) ;; *) die '代理监听仅支持 127.0.0.1、::1、0.0.0.0、::。';; esac
      secret=$(jq -n --arg username "$(random_hex 12)" --arg password "$(random_password 24)" '{username:$username,password:$password}')
      if [[ "$address_supplied" == 0 && ( "$proxy_listen" == 127.0.0.1 || "$proxy_listen" == ::1 ) ]]; then address=$proxy_listen; address_supplied=1; address_source=manual; fi
      ;;
    snell)
      [[ "$enabled" != true ]] || version_ge "$(core_current_version)" 1.14.0-rc.1 || die 'Snell 需要 sing-box 1.14.0-rc.1 或更高版本核心。'
      protocol=snell; base=snell; transport=tcp; port=${port:-6160}; name=${name:-Snell}; address=${address:-$default_address}
      case "$snell_version" in 5|6) ;; *) die 'Snell 版本必须是 5 或 6。';; esac
      case "$snell_mode" in default|unshaped|unsafe-raw) ;; *) die 'Snell v6 mode 必须是 default、unshaped 或 unsafe-raw。';; esac
      if [[ "$snell_version" == 6 ]]; then
        [[ "$enabled" != true ]] || version_ge "$(core_current_version)" 1.14.0-rc.2 || die 'Snell v6 需要 sing-box 1.14.0-rc.2 或更高版本核心。'
        case "$obfs" in ''|none) ;; *) die 'Snell v6 使用 traffic shaping mode，不支持 HTTP obfs。';; esac
        snell_obfs_mode=none; snell_obfs_host=bing.com
      else
        case "$obfs" in ''|none) snell_obfs_mode=none;; http) snell_obfs_mode=http;; *) die 'Snell v5 混淆必须是 none 或 http。';; esac
        snell_obfs_host=${obfs_host:-bing.com}; [[ "$snell_obfs_mode" != http ]] || { validate_domain "$snell_obfs_host" || die "无效 Snell HTTP 混淆 Host：$snell_obfs_host"; }
      fi
      secret=$(jq -n --arg userkey "$(random_password 24)" '{userkey:$userkey}')
      node_secret=$(jq -n --arg psk "$(random_password 24)" '{psk:$psk}')
      ;;
    wireguard|wg|openvpn|masque|ikev2|sstp)
      # VPN servers (protocols/vpn.sh).
      protocol=$type; [[ "$protocol" != wg ]] || protocol=wireguard
      base=$protocol; transport=udp; name=${name:-$(node_protocol_label "$protocol")}
      [[ "$enabled" != true ]] || protocol_vpn_require_core "$protocol"
      case "$protocol" in
        wireguard) port=${port:-$(node_choose_port udp)}
          [[ "$vpn_mtu" =~ ^[0-9]+$ ]] && (( vpn_mtu >= 1280 && vpn_mtu <= 1500 )) || die 'WireGuard MTU 须为 1280-1500。'
          node_secret=$(vpn_keypair) || return 1;;
        openvpn) port=${port:-1194}; (( network_supplied )) || network=udp
          case "$network" in tcp|udp) transport=$network;; *) die 'OpenVPN network 必须是 tcp 或 udp。';; esac
          node_secret=$(vpn_openvpn_secret) || return 1;;
        ikev2) [[ -z "$port" || "$port" == 4500 ]] || die 'IKEv2 固定使用 UDP 500 和 4500，系统自带的客户端不能改端口。'
          [[ -z "$public_port" || "$public_port" == none ]] || die 'IKEv2 固定使用 UDP 500 和 4500，不能另设公网端口。'
          port=4500;;
        *) port=${port:-443}; transport=tcp;;
      esac
      case "$protocol" in wireguard|openvpn) ;; *)
        validate_domain "$domain" || die "$(node_protocol_label "$protocol") 需要有效的 --domain。";; esac
      [[ "$protocol" != masque ]] || path=$(normalize_ws_path "${path:-/$(random_hex 12)}")
      vpn_subnet=$(vpn_subnet "$vpn_subnet") || return 1
      secret=$(vpn_user_secret "$(jq -n --arg p "$protocol" '{protocol:$p}')" "${vpn_subnet%.0/24}.2") || return 1
      ;;
    *) die "不支持的协议：$type";;
  esac
  if [[ "$address_supplied" == 0 ]]; then
    case "$protocol" in
      vless)
        if [[ "$security" != tls ]]; then address=$(node_auto_address ''); else address=$(node_auto_address "$domain"); fi
        ;;
      shadowtls) address=$(node_auto_address '') ;;
      *) address=$(node_auto_address "$domain");;
    esac
    address_source=auto
  fi
  if [[ "$protocol" == hysteria2 ]]; then
    node_secret=$(jq -n --arg obfs_password "$(jq -r '.obfs_password // ""' <<<"$secret")" '{obfs_password:$obfs_password}')
    secret=$(jq '{password}' <<<"$secret")
  fi
  if [[ "$protocol" == vless && "$security" == reality ]]; then
    node_secret=$(jq -n --arg hs "$handshake_server" --argjson hp "$handshake_port" --argjson reality "$reality_secret" '$reality + {handshake_server:$hs,handshake_port:$hp}')
  fi
  if website_mux_managed && [[ "$transport" == tcp && "$port" == 443 ]]; then
    case "$protocol" in anytls|trojan|vless|shadowtls|naive|sstp|masque) port=$(node_choose_port tcp) || return 1;; esac
  fi
  validate_port "$port" || die "无效端口：$port"
  [[ -n "$id" ]] || id=$(state_unique_id "$base")
  validate_node_id "$id" || die "节点 ID 只能包含小写字母、数字、点、下划线和连字符。"
  state_node_exists "$id" && die "节点已存在：$id"
  if [[ "$enabled" == true && -n "$transport" ]] && node_port_in_state "$transport" "$port"; then
    die "已启用节点或复用入口占用 ${port}/${transport^^}；请换端口。"
  fi
  if [[ "$enabled" == true && -n "$transport" ]] && host_port_in_use "$transport" "$port"; then
    die "系统已有程序监听 ${port}/${transport^^}；请换端口或先停用冲突服务。"
  fi
  # Protocols that listen on more than one socket.
  while read -r kind value; do
    [[ -n "$kind" && "$enabled" == true ]] || continue
    if node_port_in_state "$kind" "$value" || host_port_in_use "$kind" "$value"; then die "${value}/${kind^^} 已被占用；请先停用占用它的节点或服务。"; fi
  done < <(case "$protocol" in masque) printf 'udp %s\n' "$port";; ikev2) printf 'udp %s\n' "$ike_port";; esac)
  created_at=$(now_iso)

  case "$protocol" in
    vmess-ws-cf|vless-ws-cf)
      node=$(jq -n --arg protocol "$protocol" --arg id "$id" --arg name "$name" --argjson port "$port" --arg path "$path" --arg domain "$domain" --arg address "$address" --arg now "$created_at" --argjson enabled "$enabled" \
        '{id:$id,name:$name,protocol:$protocol,enabled:$enabled,listen:"127.0.0.1",port:$port,ws_path:$path,domain:$domain,client_address:$address,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    shadowsocks)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg network "$network" --arg method "$method" --arg address "$address" --arg address_source "$address_source" --arg now "$created_at" --argjson mux "$mux" --argjson enabled "$enabled" \
        '{id:$id,name:$name,protocol:"shadowsocks",enabled:$enabled,listen:"::",port:$port,network:$network,method:$method,multiplex:$mux,server_address:$address,server_address_source:$address_source,credential_mode:"legacy",created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    anytls)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg domain "$domain" --arg address "$address" --arg now "$created_at" --argjson enabled "$enabled" \
        '{id:$id,name:$name,protocol:"anytls",enabled:$enabled,listen:"::",port:$port,domain:$domain,server_address:$address,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    hysteria2)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg domain "$domain" --arg address "$address" --arg obfs "$obfs" --argjson obfs_min "$obfs_min_packet_size" --argjson obfs_max "$obfs_max_packet_size" --argjson disable_chrome "$disable_chrome_parrot" --arg bbr "$bbr_profile" --argjson brutal "$brutal_debug" --argjson realm_enabled "$([[ -n "$realm_id" ]] && echo true || echo false)" --arg realm_id "$realm_id" --argjson realm_ip "$realm_ip_version" --argjson realm_map "$realm_port_mapping" --arg masquerade "$masquerade" --arg now "$created_at" --argjson enabled "$enabled" \
        '{id:$id,name:$name,protocol:"hysteria2",enabled:$enabled,listen:"::",port:$port,domain:$domain,server_address:$address,obfs:(if $obfs=="" then {} elif $obfs=="gecko" then {type:$obfs,min_packet_size:$obfs_min,max_packet_size:$obfs_max} else {type:$obfs} end),disable_chrome_parrot:$disable_chrome,bbr_profile:$bbr,brutal_debug:$brutal,realm_enabled:$realm_enabled,realm_id:$realm_id,realm_ip_version:$realm_ip,realm_port_mapping:$realm_map,masquerade:$masquerade,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    vmess)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg domain "$domain" --arg address "$address" --arg security "$security" --arg now "$created_at" --argjson enabled "$enabled" \
        '{id:$id,name:$name,protocol:"vmess",enabled:$enabled,listen:"::",port:$port,security:$security,domain:$domain,server_address:$address,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    hysteria)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg domain "$domain" --arg address "$address" --argjson up "$up_mbps" --argjson down "$down_mbps" --arg obfs "$obfs" --arg now "$created_at" --argjson enabled "$enabled" \
        '{id:$id,name:$name,protocol:"hysteria",enabled:$enabled,listen:"::",port:$port,domain:$domain,server_address:$address,up_mbps:$up,down_mbps:$down,obfs:$obfs,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    direct)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg address "$address" --arg mode "$direct_mode" --arg network "$network" --arg target "$direct_target" \
        --arg listen "$([[ $proxy_listen_supplied == 1 ]] && printf '%s' "$proxy_listen" || printf '::')" --arg now "$created_at" --argjson enabled "$enabled" \
        '($target|capture("^(?<h>.+):(?<p>[0-9]+)$")? // null) as $t |
         {id:$id,name:$name,protocol:"direct",enabled:$enabled,listen:$listen,port:$port,server_address:$address,mode:$mode,network:$network,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}
         + (if $t then {target_address:$t.h,target_port:($t.p|tonumber)} else {} end)')
      ;;
    trojan)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg domain "$domain" --arg address "$address" --arg now "$created_at" --argjson enabled "$enabled" '{id:$id,name:$name,protocol:"trojan",enabled:$enabled,listen:"::",port:$port,domain:$domain,server_address:$address,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    tuic)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg domain "$domain" --arg address "$address" --arg cc "$congestion_control" --arg now "$created_at" --argjson enabled "$enabled" '{id:$id,name:$name,protocol:"tuic",enabled:$enabled,listen:"::",port:$port,domain:$domain,server_address:$address,congestion_control:$cc,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    vless)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg domain "$domain" --arg address "$address" --arg security "$security" --arg flow "$flow" --arg hs "$handshake_server" --argjson hp "$handshake_port" --arg now "$created_at" --argjson enabled "$enabled" --arg listen "$vless_listen" '{id:$id,name:$name,protocol:"vless",enabled:$enabled,listen:$listen,port:$port,domain:$domain,server_address:$address,security:$security,flow:(if $flow=="" then null else $flow end),handshake_server:(if $hs=="" then null else $hs end),handshake_port:$hp,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    naive)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg domain "$domain" --arg address "$address" --arg network "$network" --arg cc "$congestion_control" --arg now "$created_at" --argjson enabled "$enabled" '{id:$id,name:$name,protocol:"naive",enabled:$enabled,listen:"::",port:$port,domain:$domain,server_address:$address,network:$network,quic_congestion_control:$cc,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    shadowtls)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg address "$address" --arg hs "$handshake_server" --argjson hp "$handshake_port" --argjson strict "$strict_mode" --arg wildcard "$wildcard_sni" --arg now "$created_at" --argjson enabled "$enabled" '{id:$id,name:$name,protocol:"shadowtls",enabled:$enabled,listen:"::",port:$port,server_address:$address,handshake_server:$hs,handshake_port:$hp,strict_mode:$strict,wildcard_sni:$wildcard,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    socks|http|mixed)
      node=$(jq -n --arg id "$id" --arg name "$name" --arg protocol "$protocol" --arg listen "$proxy_listen" --argjson port "$port" --arg address "$address" --arg now "$created_at" --argjson enabled "$enabled" '{id:$id,name:$name,protocol:$protocol,enabled:$enabled,listen:$listen,port:$port,server_address:$address,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
    wireguard|openvpn|masque|ikev2|sstp)
      node=$(jq -n --arg id "$id" --arg name "$name" --arg protocol "$protocol" --argjson port "$port" --arg domain "$domain" --arg address "$address" \
        --arg subnet "$vpn_subnet" --argjson mtu "$vpn_mtu" --arg network "$network" --arg path "$path" --argjson ike "$ike_port" --arg now "$created_at" --argjson enabled "$enabled" \
        '{id:$id,name:$name,protocol:$protocol,enabled:$enabled,listen:"::",port:$port,server_address:$address,subnet:$subnet,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}
         + (if $protocol=="wireguard" then {mtu:$mtu} elif $protocol=="openvpn" then {network:$network} else {domain:$domain} end)
         + (if $protocol=="masque" then {path:$path} elif $protocol=="ikev2" then {ike_port:$ike} else {} end)')
      ;;
    snell)
      node=$(jq -n --arg id "$id" --arg name "$name" --argjson port "$port" --arg address "$address" --argjson snell_version "$snell_version" --arg snell_mode "$snell_mode" --arg obfs_mode "$snell_obfs_mode" --arg obfs_host "$snell_obfs_host" --arg now "$created_at" --argjson enabled "$enabled" '{id:$id,name:$name,protocol:"snell",enabled:$enabled,listen:"::",port:$port,server_address:$address,snell_version:$snell_version,snell_mode:$snell_mode,obfs_mode:$obfs_mode,obfs_host:$obfs_host,created_at:$now,users:[{id:"default",name:$name,enabled:true,created_at:$now}]}')
      ;;
  esac
  node=$(jq --arg sync "$substore_sync" --arg remark "$remark" --arg region "$region" --arg purpose "$purpose" --arg line "$line" --arg tags "$tags" '
    .traffic={configured:false,enabled:false,quota_bytes:null,quota_mode:"total",reset_day:1,upload_rate_bps:null,download_rate_bps:null}
    | .substore_sync=$sync
    | .metadata={remark:$remark,region:$region,purpose:$purpose,line:$line,tags:($tags | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length>0)) | unique)}
  ' <<<"$node")
  [[ -z "$public_port" ]] || node=$(node_public_port_patch "$node" "$public_port") || return 1
  if [[ -n "$ech_name" && "$ech_name" != none ]]; then
    case "$protocol:$security" in trojan:*|anytls:*|hysteria2:*|hysteria:*|tuic:*|vless:tls|vmess:tls) ;; *) die '--ech 只用于使用域名证书（TLS）的节点。';; esac
    local ech_ext; ech_ext=$(node_ech_extension "$ech_name") || return 1
    inbound_json=$(jq -c --argjson e "$ech_ext" '. * $e.inbound' <<<"$inbound_json"); outbound_json=$(jq -c --argjson e "$ech_ext" '. * $e.outbound' <<<"$outbound_json")
    node=$(jq --arg e "$ech_name" '.ech_name=$e' <<<"$node")
  fi
  node=$(jq --argjson inbound "$inbound_json" --argjson outbound "$outbound_json" ".singbox={inbound:\$inbound,outbound:\$outbound}" <<<"$node")
  if [[ "$protocol" == snell || "$protocol" == shadowtls ]]; then
    node=$(jq '.credential_revision=1 | if .protocol=="snell" then .credential_mode="single" else . end' <<<"$node")
  fi
  if [[ "$protocol" != *-ws-cf ]]; then
    node=$(jq --arg source "$address_source" '.server_address_source=$source' <<<"$node")
  fi
  if [[ "$enabled" == true ]]; then
    case "$protocol" in
      anytls|hysteria2|trojan|tuic|naive|hysteria|masque|ikev2|sstp) node_add_cert "$domain" || return 1;;
      vmess) [[ "$security" != tls ]] || node_add_cert "$domain" || return 1;;
      vless) [[ "$security" != tls ]] || node_add_cert "$domain" || return 1;;
    esac
  fi
  # Credentials chosen by the operator (kept from another panel, or picked in
  # the web form) replace the generated ones.
  if [[ -n "$cred_uuid" ]]; then
    [[ "$cred_uuid" =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ ]] || die '无效 UUID。'
    jq -e 'has("uuid")' <<<"$secret" >/dev/null || die "$(node_protocol_label "$protocol") 不使用 UUID。"
    secret=$(jq --arg v "${cred_uuid,,}" '.uuid=$v' <<<"$secret") || return 1
  fi
  if [[ -n "$cred_password" ]]; then
    case "$protocol" in shadowsocks|shadowtls|snell) die '这个协议的密钥有固定格式，由脚本生成，不能指定 --password。';; esac
    [[ "$cred_password" =~ ^[^[:space:]]{6,128}$ ]] || die '密码须为 6-128 位且不含空白字符。'
    jq -e 'has("password")' <<<"$secret" >/dev/null || die "$(node_protocol_label "$protocol") 不使用密码。"
    secret=$(jq --arg v "$cred_password" '.password=$v' <<<"$secret") || return 1
  fi
  if [[ -n "$cred_short_id" ]]; then
    [[ "$cred_short_id" =~ ^([0-9a-fA-F]{2}){1,8}$ ]] || die 'Reality Short ID 须为 2-16 位十六进制且位数为偶数。'
    jq -e 'has("reality_short_id")' <<<"${node_secret:-{\}}" >/dev/null 2>&1 || die '--short-id 只用于 Reality 节点。'
    node_secret=$(jq --arg v "${cred_short_id,,}" '.reality_short_id=$v' <<<"$node_secret") || return 1
  fi
  user_secret_path=$(state_user_secret_path "$id" default)
  state_write_user_secret "$id" default "$secret" || return 1
  [[ -z "$node_secret" ]] || state_write_secret "$id" "$node_secret" || return 1
  candidate=$(state_candidate)
  jq --argjson node "$node" '.nodes += [$node]' "$SBM_STATE" >"$candidate"
  if [[ ${SBM_DRY_RUN:-0} == 1 ]]; then
    # Preview: check and report, then remove every trace of the candidate.
    local preview_rc=0
    node_add_preview "$candidate" "$id" || preview_rc=$?
    rm -f "$candidate" "$user_secret_path"; [[ -z "$node_secret" ]] || rm -f "$(state_secret_path "$id")"
    rmdir "$(dirname "$user_secret_path")" 2>/dev/null || true
    return "$preview_rc"
  fi
  if ! apply_candidate_state "$candidate" "add-$id"; then rm -f "$candidate" "$user_secret_path"; return 1; fi
  rm -f "$candidate"
  log_ok "已添加节点：$id ($(node_protocol_label "$protocol"))"
  [[ "$enabled" == true ]] || log_warn "节点当前为停用状态。"
}

_node_rotate() {
  local id=$1 user_id=${2:-default} node protocol path old new candidate backup node_secret
  node=$(state_get_node "$id"); [[ -n "$node" ]] || die "节点不存在：$id"
  state_user_exists "$id" "$user_id" || die "用户不存在：$id/$user_id"
  protocol=$(jq -r '.protocol' <<<"$node"); path=$(state_user_secret_path "$id" "$user_id"); backup=$(mktemp "$SBM_RUN/secret.backup.XXXXXX"); cp -a "$path" "$backup"
  case "$protocol" in
    vmess-ws-cf|vless-ws-cf) new=$(jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}') ;;
    shadowsocks) new=$(jq -n --arg password "$(ss2022_key "$(jq -r '.method' <<<"$node")")" '{password:$password}') ;;
    anytls) new=$(jq -n --arg password "$(random_password 24)" '{password:$password}') ;;
    hysteria2)
      new=$(jq -n --arg password "$(random_password 24)" '{password:$password}') ;;
    trojan|hysteria) new=$(jq -n --arg password "$(random_password 24)" '{password:$password}') ;;
    vmess) new=$(jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}') ;;
    direct) rm -f "$backup"; die '端口转发节点没有凭据。' ;;
    tuic) new=$(jq -n --arg uuid "$(random_uuid)" --arg password "$(random_password 24)" '{uuid:$uuid,password:$password}') ;;
    vless) new=$(jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}') ;;
    socks|http|mixed|naive) new=$(jq -n --arg username "$(random_hex 12)" --arg password "$(random_password 24)" '{username:$username,password:$password}') ;;
    shadowtls|openvpn|masque|ikev2|sstp) new=$(node_user_generate_secret "$node" "$user_id") ;;
    wireguard) new=$(vpn_user_secret "$node" "$(jq -r '.address' "$path")") || { rm -f "$backup"; return 1; } ;;
    snell)
      new=$(jq -n --arg userkey "$(random_password 24)" '{userkey:$userkey}')
      if ! protocol_snell_multiuser "$node"; then
        node_secret=$(state_get_secret "$id") || return 1
        node_secret=$(jq --arg psk "$(random_password 24)" '.psk=$psk' <<<"$node_secret") || return 1
        state_write_secret "$id" "$node_secret" || return 1
      fi
      ;;
  esac
  state_write_user_secret "$id" "$user_id" "$new" || return 1
  candidate=$(state_candidate); cp "$SBM_STATE" "$candidate"
  if ! apply_candidate_state "$candidate" "rotate-$id"; then cp -a "$backup" "$path"; rm -f "$candidate" "$backup"; return 1; fi
  rm -f "$candidate" "$backup"
  log_ok "已轮换用户凭据：$id/$user_id。旧分享链接立即失效。"
}

_node_set() {
  local id=$1; shift
  local candidate tmp key value node protocol origin ech_value='' ech_set=0
  node=$(state_get_node "$id"); [[ -n "$node" ]] || die "节点不存在：$id"
  origin=$(tunnel_node_origin "$id")
  candidate=$(state_candidate); cp "$SBM_STATE" "$candidate"
  while (($#)); do
    key=$1
    case "$key" in
      --disable-chrome-parrot|--brutal-debug|--realm-port-mapping) value=true; shift;;
      --enable-chrome-parrot|--no-brutal-debug|--no-realm-port-mapping) value=false; shift;;
      --clear-realm) value=''; shift;;
      --sing-box-inbound-json|--inbound-json) value=$(node_json_argument "${2:?}"); node_validate_json_object 'sing-box inbound JSON' "$value"; node_reject_redacted "$value"; shift 2;;
      --sing-box-outbound-json|--outbound-json) value=$(node_json_argument "${2:?}"); node_validate_json_object 'sing-box outbound JSON' "$value"; shift 2;;
      *) value=${2-}; shift 2;;
    esac
    case "$key" in
      --substore-sync)
        [[ "$value" == on || "$value" == off ]] || { rm -f "$candidate"; die '--substore-sync 只接受 on 或 off'; }
        tmp=$(mktemp "$SBM_RUN/edit.XXXXXX")
        jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.substore_sync)=$v' "$candidate" >"$tmp" &&
          mv "$tmp" "$candidate" || { rm -f "$tmp" "$candidate"; return 1; };;
      --name) tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.name)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --mtu) [[ $(jq -r '.protocol' <<<"$node") == wireguard && "$value" =~ ^[0-9]+$ ]] && (( value >= 1280 && value <= 1500 )) || { rm -f "$candidate"; die '--mtu 只用于 WireGuard，须为 1280-1500。'; }
        tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.mtu)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --port|--public-port) [[ $(jq -r '.protocol' <<<"$node") != ikev2 || "$value" =~ ^(4500|none|)$ ]] || { rm -f "$candidate"; die 'IKEv2 固定使用 UDP 500 和 4500，不能改端口。'; };;&
      --port) validate_port "$value" || die "无效端口：$value"; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.port)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --public-port) node=$(jq --arg id "$id" '.nodes[]|select(.id==$id)' "$candidate") && node=$(node_public_port_patch "$node" "$value") || { rm -f "$candidate"; return 1; }
        tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$node" '(.nodes[]|select(.id==$id))=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --address) validate_address "$value" || die "无效地址"; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)) |= if (.protocol|endswith("-ws-cf")) then .client_address=$v else .server_address=$v | .server_address_source="manual" end' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --domain) validate_domain "$value" || die "无效域名：$value"; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.domain)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --path) value=$(normalize_ws_path "$value"); tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|if .protocol=="masque" then .path else .ws_path end)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --method) case "$value" in 2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) ;; *) rm -f "$candidate"; die "无效 Shadowsocks 2022 方法：$value";; esac; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.method)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --network) [[ "$value" == tcp || "$value" == udp ]] || { rm -f "$candidate"; die "network 必须是 tcp 或 udp"; }; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.network)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --obfs) [[ "$value" == salamander || "$value" == gecko || "$value" == none || "$value" == http || -z "$value" ]] || { rm -f "$candidate"; die "无效 obfs 类型"; }
        # Nodes created without obfs have no password; create one when enabling it.
        if [[ "$value" == salamander || "$value" == gecko ]] && [[ $(jq -r '.protocol' <<<"$node") == hysteria2 ]] \
          && [[ -z "$(state_get_secret "$id" 2>/dev/null | jq -r '.obfs_password // ""')" ]]; then
          state_write_secret "$id" "$( (state_get_secret "$id" 2>/dev/null || echo '{}') | jq -c --arg p "$(random_password 18)" '(. // {}) + {obfs_password:$p}')" || { rm -f "$candidate"; return 1; }
        fi
        tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)) |= if .protocol=="hysteria2" then .obfs=(if ($v=="" or $v=="none") then {} elif $v=="gecko" then (.obfs // {}) + {type:$v} else {type:$v} end) elif .protocol=="snell" then .obfs_mode=(if $v=="" then "none" else $v end) else . end' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --obfs-host) validate_domain "$value" || die "无效 obfs Host：$value"; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.obfs_host)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --obfs-min-packet-size|--obfs-max-packet-size) [[ "$value" =~ ^[0-9]+$ ]] && (( value >= 64 && value <= 1500 )) || { rm -f "$candidate"; die "Gecko 包长必须是 64-1500"; }; local packet_field=${key#--obfs-}; packet_field=${packet_field//-/_}; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg field "$packet_field" --argjson v "$value" '(.nodes[]|select(.id==$id)|.obfs[$field])=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --disable-chrome-parrot|--enable-chrome-parrot) tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.disable_chrome_parrot)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --bbr-profile) case "$value" in ''|conservative|standard|aggressive) ;; *) rm -f "$candidate"; die "无效 Hysteria2 BBR profile";; esac; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.bbr_profile)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --brutal-debug|--no-brutal-debug) tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.brutal_debug)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --masquerade) [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] || die 'masquerade 不能包含控制字符'; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.masquerade)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --security) [[ "$value" == "$(jq -r --arg id "$id" '.nodes[]|select(.id==$id)|.security' "$candidate")" ]] || { rm -f "$candidate"; die 'VLESS security 创建后不可直接切换；请新建目标类型节点。'; };;
      --flow) [[ -z "$value" || "$value" == xtls-rprx-vision ]] || { rm -f "$candidate"; die 'VLESS flow 仅支持 xtls-rprx-vision 或空值。'; }; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.flow)=(if $v=="" then null else $v end)' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --handshake-server) validate_domain "$value" || { [[ $(jq -r '.protocol' <<<"$node") == vless ]] && { validate_ipv4 "$value" || validate_ipv6 "$value"; }; } || { rm -f "$candidate"; die "无效握手目标：$value"; }; if [[ $(jq -r '.security // ""' <<<"$node") == reality ]] && ! reality_target_require_not_cloudflare "$value"; then rm -f "$candidate"; exit 1; fi; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.handshake_server)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --strict-mode) [[ "$value" == true || "$value" == false ]] || { rm -f "$candidate"; die 'strict-mode 必须是 true 或 false。'; }; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.strict_mode)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --wildcard-sni) case "$value" in off|authed|all) ;; *) rm -f "$candidate"; die 'wildcard-sni 必须是 off、authed 或 all。';; esac; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.wildcard_sni)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --snell-mode) case "$value" in default|unshaped|unsafe-raw) ;; *) rm -f "$candidate"; die 'Snell mode 必须是 default、unshaped 或 unsafe-raw。';; esac; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.snell_mode)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --handshake-port) validate_port "$value" || die "无效握手端口"; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.handshake_port)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --congestion-control) case "$value" in cubic|new_reno|bbr) ;; *) rm -f "$candidate"; die "无效拥塞控制算法";; esac; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)) |= if .protocol=="naive" then .quic_congestion_control=$v else .congestion_control=$v end' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --snell-version) [[ "$value" == 5 || "$value" == 6 ]] || { rm -f "$candidate"; die "Snell 版本必须是 5 或 6"; }; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.snell_version)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --realm-id) [[ -z "$value" || "$value" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]] || { rm -f "$candidate"; die "无效 Realm ID"; }; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)) |= (.realm_id=$v | .realm_enabled=($v!=""))' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --realm-ip-version) [[ "$value" == 0 || "$value" == 4 || "$value" == 6 ]] || { rm -f "$candidate"; die "Realm IP 版本必须是 0、4 或 6"; }; tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.realm_ip_version)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --realm-port-mapping|--no-realm-port-mapping) tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.realm_port_mapping)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --clear-realm) tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" '(.nodes[]|select(.id==$id)) |= (.realm_enabled=false | .realm_id="")' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --sing-box-inbound-json|--inbound-json)
        tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.singbox.inbound)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --sing-box-outbound-json|--outbound-json) tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --argjson v "$value" '(.nodes[]|select(.id==$id)|.singbox.outbound)=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate";;
      --remark|--region|--purpose|--line)
        local field=${key#--}
        [[ "$value" != *$'\n'* && "$value" != *$'\r'* && "$value" != *$'\t'* ]] || die "节点元数据不能包含控制字符。"
        tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg field "$field" --arg v "$value" '(.nodes[]|select(.id==$id)|.metadata[$field])=$v' "$candidate" >"$tmp"; mv "$tmp" "$candidate"
        ;;
      --tags)
        tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg v "$value" '(.nodes[]|select(.id==$id)|.metadata.tags)=($v | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length>0)) | unique)' "$candidate" >"$tmp"; mv "$tmp" "$candidate"
        ;;
      --sing-box-inbound-patch|--sing-box-outbound-patch)
        # Change a few extension settings in place: {"set":{"a.b":value},"unset":["c.d"]}.
        value=$(node_json_argument "$value"); node_validate_json_object 'sing-box extension patch' "$value"; node_reject_redacted "$value"
        tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg d "$([[ $key == *inbound* ]] && echo inbound || echo outbound)" --argjson p "$value" '
      def ext_patch($p):
        reduce (($p.unset // [])[]) as $u (.; ($u|split(".")) as $k | delpaths([$k])
          | reduce range(($k|length)-1; 0; -1) as $n (.; if getpath($k[:$n])=={} then delpaths([$k[:$n]]) else . end))
        | reduce (($p.set // {})|to_entries[]) as $e (.; setpath($e.key|split("."); $e.value));
      (.nodes[]|select(.id==$id)) |= (.singbox[$d]=((.singbox[$d] // {}) | ext_patch($p)))' "$candidate" >"$tmp" && mv "$tmp" "$candidate" || { rm -f "$tmp" "$candidate"; die '扩展补丁无效。'; };;
      --ech) ech_value=$value; ech_set=1;;
      *) rm -f "$candidate"; die "不支持的修改参数：$key";;
    esac
  done
  # ECH is applied last so an extension passed in the same command cannot undo it.
  if (( ech_set )); then
    if [[ -z "$ech_value" || "$ech_value" == none ]]; then
      tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" '(.nodes[]|select(.id==$id)) |= (del(.ech_name, .singbox.inbound.tls.ech, .singbox.outbound.tls.ech)
        | if .singbox.inbound.tls=={} then del(.singbox.inbound.tls) else . end | if .singbox.outbound.tls=={} then del(.singbox.outbound.tls) else . end)' "$candidate" >"$tmp"; mv "$tmp" "$candidate"
    elif [[ $(jq -r --arg id "$id" '.nodes[]|select(.id==$id)|.ech_name // ""' "$candidate") != "$ech_value" ]] \
      || ! jq -e --arg id "$id" '.nodes[]|select(.id==$id)|.singbox.inbound.tls.ech.enabled==true' "$candidate" >/dev/null; then
      jq -e --arg id "$id" '.nodes[]|select(.id==$id)|(.protocol|IN("trojan","anytls","hysteria2","hysteria","tuic")) or ((.protocol|IN("vless","vmess")) and .security=="tls")' "$candidate" >/dev/null \
        || { rm -f "$candidate"; die '--ech 只用于使用域名证书（TLS）的节点。'; }
      local ech_ext; ech_ext=$(node_ech_extension "$ech_value") || { rm -f "$candidate"; return 1; }
      tmp=$(mktemp "$SBM_RUN/edit.XXXXXX"); jq --arg id "$id" --arg e "$ech_value" --argjson x "$ech_ext" '(.nodes[]|select(.id==$id)) |= (.ech_name=$e
        | .singbox.inbound=((.singbox.inbound // {}) * $x.inbound) | .singbox.outbound=((.singbox.outbound // {}) * $x.outbound))' "$candidate" >"$tmp"; mv "$tmp" "$candidate"
    fi
  fi
  protocol=$(jq -r --arg id "$id" '.nodes[]|select(.id==$id)|.protocol' "$candidate")
  [[ "$protocol" == *-ws-cf || -n $(jq -r --arg id "$id" '.nodes[]|select(.id==$id)|.server_address // ""' "$candidate") ]] || log_warn "节点尚未设置客户端服务器地址。"
  if [[ ${SBM_DRY_RUN:-0} == 1 ]]; then
    config_preview_candidate "$candidate"
    rm -f "$candidate"
    return 0
  fi
  if ! apply_candidate_state "$candidate" "edit-$id"; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
  tunnel_follow_node "$id" "$origin"
}

node_set() {
  local id=$1 node; shift
  node=$(state_get_node "$id") || return 1
  if [[ $(jq -r '.protocol // ""' <<<"$node") == vless ]]; then
    local arg
    for arg in "$@"; do
      case "$arg" in --transport|--host|--service-name|--xhttp-mode|--tls-server-name|--fingerprint|--alpn|--allow-insecure|--pinned-cert-sha256|--verify-name|--packet-encoding|--vless-encryption|--vless-decryption|--transport-json|--tls-json|--sockopt-json|--fallbacks|--fallback-dest|--sniffing|--sniff-dest|--tcp-fast-open|--accept-proxy-protocol)
        usage_die "$arg 不是 sing-box 节点参数；VLESS 传输与 TLS 细节请用 --sing-box-inbound-json/--sing-box-outbound-json。";; esac
    done
  fi
  if [[ ${SBM_DRY_RUN:-0} == 1 ]]; then with_lock _node_set "$id" "$@"; else with_state_transaction node-edit _node_set "$id" "$@"; fi
}

node_user_generate_secret() {
  local node=$1 user_id=${2:-default} protocol
  protocol=$(jq -r '.protocol' <<<"$node")
  case "$protocol" in
    vmess-ws-cf|vless-ws-cf) jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}' ;;
    shadowsocks) jq -n --arg password "$(ss2022_key "$(jq -r '.method' <<<"$node")")" '{password:$password}' ;;
    anytls|hysteria2|trojan|hysteria) jq -n --arg password "$(random_password 24)" '{password:$password}' ;;
    vmess) jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}' ;;
    direct) die '端口转发节点没有用户。' ;;
    tuic) jq -n --arg uuid "$(random_uuid)" --arg password "$(random_password 24)" '{uuid:$uuid,password:$password}' ;;
    vless) jq -n --arg uuid "$(random_uuid)" '{uuid:$uuid}' ;;
    socks|http|mixed|naive) jq -n --arg username "$(random_hex 12)" --arg password "$(random_password 24)" '{username:$username,password:$password}' ;;
    shadowtls) jq -n --arg password "$(random_password 24)" --arg key "$(ss2022_key 2022-blake3-aes-128-gcm)" '{password:$password,shadowsocks_password:$key}' ;;
    snell) jq -n --arg userkey "$(random_password 24)" '{userkey:$userkey}' ;;
    wireguard|openvpn|masque|ikev2|sstp) vpn_user_secret "$node" ;;
    *) die "协议暂不支持多用户：$protocol" ;;
  esac
}

_node_user_add() {
  local node_id=$1 user_id=$2 name=${3:-$2} node protocol secret candidate node_secret
  validate_node_id "$user_id" || die "用户 ID 只能包含小写字母、数字、点、下划线和连字符。"
  node=$(state_get_node "$node_id"); [[ -n "$node" ]] || die "节点不存在：$node_id"
  state_user_exists "$node_id" "$user_id" && die "用户已存在：$node_id/$user_id"
  secret=$(node_user_generate_secret "$node" "$user_id")
  state_write_user_secret "$node_id" "$user_id" "$secret" || return 1
  candidate=$(state_candidate)
  jq --arg nid "$node_id" --arg uid "$user_id" --arg name "$name" --arg now "$(now_iso)" '
    (.nodes[] | select(.id==$nid) | .users) += [{id:$uid,name:$name,enabled:true,created_at:$now}]
  ' "$SBM_STATE" >"$candidate"
  protocol=$(jq -r '.protocol' <<<"$node")
  if [[ "$protocol" == shadowsocks && $(jq -r '.credential_mode // "legacy"' <<<"$node") == legacy ]]; then
    node_secret=$(jq -n --arg server_password "$(ss2022_key "$(jq -r '.method' <<<"$node")")" '{server_password:$server_password}')
    state_write_secret "$node_id" "$node_secret" || return 1
    jq --arg nid "$node_id" '(.nodes[] | select(.id==$nid) | .credential_mode)="multi"' "$candidate" >"$candidate.tmp"
    mv "$candidate.tmp" "$candidate"
    log_warn "Shadowsocks 节点已切换到 2022 多用户模式；原单用户分享链接需要重新导出。"
  fi
  if [[ "$protocol" == snell ]] && ! protocol_snell_multiuser "$node"; then
    jq --arg nid "$node_id" '(.nodes[] | select(.id==$nid) | .credential_mode)="multi"' "$candidate" >"$candidate.tmp" || return 1
    mv "$candidate.tmp" "$candidate" || return 1
    log_warn 'Snell 已切换到持久多用户模式；全部用户需要重新导入含 userkey 的 sing-box 配置，之后不会自动退回 PSK 单用户模式。'
  fi
  if ! apply_candidate_state "$candidate" "user-add-$node_id-$user_id"; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
  log_ok "已添加用户：$node_id/$user_id"
}

# Batch add (3x-ui "add bulk"): PREFIX-1 … PREFIX-N in one transaction, with
# an optional expiry for every new user. Per-user quotas and IP limits need
# per-user traffic counters, which official sing-box does not provide.
_node_user_batch_add() {
  local node_id=$1 prefix=$2 count=$3 start=${4:-1} node protocol secret candidate users='[]' i user_id limits='null'
  shift 4
  node=$(state_get_node "$node_id"); [[ -n "$node" ]] || die "节点不存在：$node_id"
  [[ "$count" =~ ^[1-9][0-9]{0,3}$ ]] && (( count <= 1000 )) || die '数量必须为 1-1000。'
  [[ "$start" =~ ^[0-9]{1,6}$ ]] || die '起始编号无效。'
  validate_node_id "$prefix-$start" || die '前缀只能包含小写字母、数字、点、下划线和连字符。'
  protocol=$(jq -r '.protocol' <<<"$node")
  while (($#)); do
    case "$1" in
      --days) [[ "${2:?}" =~ ^[1-9][0-9]{0,3}$ ]] || die '天数必须为 1-3650。'
        limits=$(jq -cn --argjson e "$(( $(date +%s) + $2 * 86400 ))" '{expires_at:$e,suspended:null,resume_enabled:false}'); shift 2;;
      --quota|--ip-limit|--reset-day) die "$1 需要用户级流量统计，sing-box 官方版本不提供；请使用到期时间或节点级流量控制（sb traffic set）。";;
      *) die "未知参数：$1";;
    esac
  done
  for ((i = start; i < start + count; i++)); do
    user_id="$prefix-$i"
    validate_node_id "$user_id" || die "用户 ID 过长：$user_id"
    jq -e --arg u "$user_id" 'any(.users[]; .id==$u)' <<<"$node" >/dev/null && die "用户已存在：$node_id/$user_id"
    secret=$(node_user_generate_secret "$node" "$user_id") || return 1
    state_write_user_secret "$node_id" "$user_id" "$secret" || return 1
    node=$(jq -c --arg u "$user_id" '.users += [{id:$u,name:$u,enabled:true}]' <<<"$node")
    users=$(jq -c --arg u "$user_id" --arg now "$(now_iso)" --argjson l "$limits" \
      '. + [{id:$u,name:$u,enabled:true,created_at:$now} + (if $l==null then {} else {limits:$l} end)]' <<<"$users")
  done
  candidate=$(state_candidate)
  jq --arg nid "$node_id" --argjson users "$users" '(.nodes[] | select(.id==$nid) | .users) += $users' "$SBM_STATE" >"$candidate" || { rm -f "$candidate"; return 1; }
  if [[ "$protocol" == shadowsocks && $(jq -r '.credential_mode // "legacy"' <<<"$node") == legacy ]]; then
    state_write_secret "$node_id" "$(jq -n --arg p "$(ss2022_key "$(jq -r '.method' <<<"$node")")" '{server_password:$p}')" || return 1
    jq --arg nid "$node_id" '(.nodes[] | select(.id==$nid) | .credential_mode)="multi"' "$candidate" >"$candidate.tmp" && mv "$candidate.tmp" "$candidate"
    log_warn "Shadowsocks 节点已切换到 2022 多用户模式；原单用户分享链接需要重新导出。"
  fi
  if [[ "$protocol" == snell ]]; then
    jq --arg nid "$node_id" '(.nodes[] | select(.id==$nid) | .credential_mode)="multi"' "$candidate" >"$candidate.tmp" && mv "$candidate.tmp" "$candidate"
  fi
  if ! apply_candidate_state "$candidate" "user-batch-$node_id"; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
  log_ok "已添加 $count 个用户：$node_id/$prefix-$start … $prefix-$((start + count - 1))"
}

# Remove users whose expiry passed (3x-ui "delete depleted"; sing-box has
# no per-user quota, so only expiry applies).
_node_user_purge_depleted() {
  local filter=${1:-} candidate list entry
  list=$(jq -r --arg f "$filter" '.nodes[]? | select($f=="" or .id==$f) | .id as $n | .users[] | select((.limits.suspended // "")=="expired") | "\($n)/\(.id)"' "$SBM_STATE")
  [[ -n "$list" ]] || { log_info '没有已到期的用户。'; return 0; }
  printf '将删除：\n%s\n' "$list"
  confirm '确认删除这些用户及其凭据？' || return 1
  candidate=$(state_candidate)
  jq --arg f "$filter" '.nodes |= map(if $f=="" or .id==$f then .users |= map(select((.limits.suspended // "")!="expired")) else . end)' "$SBM_STATE" >"$candidate" || { rm -f "$candidate"; return 1; }
  jq -e 'all(.nodes[]?; (.users|length)>0)' "$candidate" >/dev/null || { rm -f "$candidate"; die '删除后会有节点没有用户；请先为该节点保留或添加一个用户。'; }
  if ! apply_candidate_state "$candidate" user-purge; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
  while IFS= read -r entry; do rm -f -- "$(state_user_secret_path "${entry%%/*}" "${entry#*/}")"; done <<<"$list"
  log_ok "已删除 $(wc -l <<<"$list") 个用户。"
}

_settings_set_dns() {
  local field=$1 value=$2 candidate
  case "$field" in
    optimistic)
      case "$value" in true|false) ;; *) die 'DNS optimistic 必须是 true 或 false。';; esac
      candidate=$(state_candidate)
      jq --argjson value "$value" '.settings.dns_optimistic=$value' "$SBM_STATE" >"$candidate"
      ;;
    timeout|optimistic-timeout)
      [[ "$value" =~ ^[0-9]+(ms|s|m|h|d)$ ]] || die 'DNS 超时必须使用如 10s、3d 的格式。'
      candidate=$(state_candidate)
      if [[ "$field" == timeout ]]; then
        jq --arg value "$value" '.settings.dns_timeout=$value' "$SBM_STATE" >"$candidate"
      else
        jq --arg value "$value" '.settings.dns_optimistic_timeout=$value' "$SBM_STATE" >"$candidate"
      fi
      ;;
    *) die '未知 DNS 设置。';;
  esac
  if ! apply_candidate_state "$candidate" "settings-dns-$field"; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
}

settings_set_dns() { with_state_transaction settings-dns _settings_set_dns "$@"; }

settings_show_addresses() {
  if [[ ${1:-0} == 1 ]]; then jq '.settings | {default_server_address,default_server_address_source,public_ipv4,public_ipv6,outbound_ip_strategy,dns_optimistic,dns_optimistic_timeout,dns_timeout,public_ip_detected_at}' "$SBM_STATE"; return $?; fi
  jq -r '"默认入口：\(.settings.default_server_address // "-")\n来源：\(.settings.default_server_address_source // "-")\n公网 IPv4：\(.settings.public_ipv4 // "-")\n公网 IPv6：\(.settings.public_ipv6 // "-")\n出站 IP 策略：\(.settings.outbound_ip_strategy // "prefer_ipv4")\nDNS optimistic：\(.settings.dns_optimistic // false)（超时 \(.settings.dns_optimistic_timeout // "3d")）\nDNS 查询超时：\(.settings.dns_timeout // "10s")\n探测时间：\(.settings.public_ip_detected_at // "-")"' "$SBM_STATE"
}
