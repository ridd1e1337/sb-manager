#!/usr/bin/env bash
# shellcheck shell=bash

# VPN servers: WireGuard, OpenVPN, MASQUE, IKEv2 and SSTP. sing-box runs them
# as `endpoints` with its own user-space network stack, so no TUN device,
# kernel module or forwarding rule is needed on the host. Every node owns a
# private 10.x.y.0/24; the server is .1. Users sign in with their user ID.
SBM_JQ_VPN_TYPES='["wireguard","openvpn-server","masque-server","ikev2-server","sstp-server"]'

protocol_is_vpn() { [[ "$1" =~ ^(wireguard|openvpn|masque|ikev2|sstp)$ ]]; }

# Oldest core that has the endpoint; empty when every supported core does.
protocol_vpn_min_core() {
  case "$1" in openvpn) printf '1.14.0\n';; masque) printf '1.15.0-alpha.7\n';; ikev2) printf '1.15.0-beta.1\n';; sstp) printf '1.15.0-beta.2\n';; esac
}

protocol_vpn_require_core() {
  local min; min=$(protocol_vpn_min_core "$1")
  [[ -z "$min" ]] || version_ge "$(core_current_version)" "$min" && return 0
  if [[ "$1" == openvpn ]]; then die "OpenVPN 需要 sing-box $min 或更高版本核心；请先运行 sb core update。"; fi
  die "$(node_protocol_label "$1") 需要 sing-box $min 或更高版本核心；正式版发布前请先运行 sb core channel preview，再运行 sb core update。"
}

vpn_keypair() {
  local out private public
  out=$("$SBM_SING_BOX_BIN" generate wg-keypair 2>/dev/null) || { log_error '无法生成 WireGuard 密钥：sing-box 核心不可用。'; return 1; }
  private=$(awk '/^PrivateKey:/ {print $2}' <<<"$out"); public=$(awk '/^PublicKey:/ {print $2}' <<<"$out")
  [[ "$private" =~ ^[A-Za-z0-9+/]{43}=$ && "$public" =~ ^[A-Za-z0-9+/]{43}=$ ]] || { log_error '无法生成 WireGuard 密钥。'; return 1; }
  jq -n --arg private "$private" --arg public "$public" '{private_key:$private,public_key:$public}'
}

# A free 10.x.y.0/24, or the given one when no other node uses it.
vpn_subnet() {
  local subnet=${1:-} try
  if [[ -n "$subnet" ]]; then
    [[ "$subnet" =~ ^10\.([0-9]{1,3})\.([0-9]{1,3})\.0/24$ ]] && (( BASH_REMATCH[1] <= 255 && BASH_REMATCH[2] <= 255 )) || die '子网须为 10.x.y.0/24。'
    ! jq -e --arg s "$subnet" 'any(.nodes[]?; .subnet==$s)' "$SBM_STATE" >/dev/null || die "子网已被其他节点使用：$subnet"
    printf '%s\n' "$subnet"; return 0
  fi
  for ((try = 0; try < 100; try++)); do
    subnet="10.$((RANDOM % 100 + 100)).$((RANDOM % 254 + 1)).0/24"
    jq -e --arg s "$subnet" 'any(.nodes[]?; .subnet==$s)' "$SBM_STATE" >/dev/null || { printf '%s\n' "$subnet"; return 0; }
  done
  die '找不到空闲的 VPN 子网，请用 --subnet 指定。'
}

# WireGuard has fixed addresses: the next free host in the node subnet.
vpn_next_address() {
  local node=$1 id prefix used=' 1 ' host user_id file
  id=$(jq -r '.id' <<<"$node"); prefix=$(jq -r '.subnet|sub("\\.0/24$";"")' <<<"$node")
  while IFS= read -r user_id; do
    file=$(state_user_secret_path "$id" "$user_id")
    [[ ! -r "$file" ]] || used+="$(jq -r '(.address // "")|split(".")|last // ""' "$file") "
  done < <(jq -r '.users[]?.id' <<<"$node")
  for ((host = 2; host < 255; host++)); do [[ "$used" == *" $host "* ]] || { printf '%s.%s\n' "$prefix" "$host"; return 0; }; done
  log_error 'WireGuard 子网地址已用尽。'; return 1
}

vpn_user_secret() {
  local node=$1 address=${2:-} keys
  if [[ $(jq -r '.protocol' <<<"$node") != wireguard ]]; then jq -n --arg p "$(random_password 24)" '{password:$p}'; return; fi
  [[ -n "$address" ]] || address=$(vpn_next_address "$node") || return 1
  keys=$(vpn_keypair) || return 1
  jq --arg psk "$(openssl rand -base64 32)" --arg address "$address" '. + {pre_shared_key:$psk,address:$address}' <<<"$keys"
}

# OpenVPN identifies the server by its own certificate, which is part of every
# client file, so no domain is needed.
vpn_openvpn_secret() {
  local dir rc=0
  dir=$(mktemp -d "$SBM_RUN/openvpn.XXXXXX") || return 1
  printf '%s\n' '[req]' 'distinguished_name=dn' 'x509_extensions=ext' 'prompt=no' '[dn]' "CN=server-$(random_hex 6)" '[ext]' \
    'basicConstraints=critical,CA:TRUE' 'subjectKeyIdentifier=hash' 'keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign' \
    'extendedKeyUsage=serverAuth' >"$dir/req.cnf"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 7300 -config "$dir/req.cnf" \
    -keyout "$dir/key.pem" -out "$dir/cert.pem" >/dev/null 2>&1 &&
  jq -n --rawfile cert "$dir/cert.pem" --rawfile key "$dir/key.pem" --arg hex "$(random_hex 256)" '
    {certificate:($cert|rtrimstr("\n")),key:($key|rtrimstr("\n")),
     tls_crypt:("-----BEGIN OpenVPN Static key V1-----\n" + ([range(0;512;32) as $i|$hex[$i:$i+32]]|join("\n")) + "\n-----END OpenVPN Static key V1-----")}' || rc=1
  rm -f "$dir/key.pem" "$dir/cert.pem" "$dir/req.cnf"; rmdir "$dir"
  (( rc == 0 )) || log_error '无法生成 OpenVPN 服务器证书。'
  return "$rc"
}

protocol_vpn_render() {
  local node=$1 credentials=$2 node_secret=${3:-'{}'}
  jq -n --argjson n "$node" --argjson c "$credentials" --argjson s "$node_secret" --arg certs "$SBM_CERTS" '
    def lines: split("\n");
    ($n.subnet|sub("\\.0/24$";".1/24")) as $address
    | [$c[]|{username:.id,password}] as $users
    | "\($certs)/\($n.domain // "")" as $dir
    | {certificate_path:"\($dir)/fullchain.pem",key_path:"\($dir)/key.pem"} as $cert
    | {tag:"in-\($n.id)",listen:($n.listen // "::"),listen_port:$n.port,address:[$address]} as $base
    | if $n.protocol=="wireguard" then
        ($base|del(.listen)) + {type:"wireguard",mtu:($n.mtu // 1420),private_key:$s.private_key,
          peers:[$c[]|{public_key,pre_shared_key,allowed_ips:["\(.address)/32"]}]}
      elif $n.protocol=="openvpn" then
        $base + {type:"openvpn-server",network:($n.network // "udp"),users:$users,
          tls:{certificate:($s.certificate|lines),key:($s.key|lines),verify_client_certificate:"none",control_wrap:{type:"tls_crypt",key:($s.tls_crypt|lines)}},
          push:{redirect_gateway:true,dns:["1.1.1.1"]}}
      elif $n.protocol=="masque" then
        $base + {type:"masque-server",path:$n.path,users:$users,tls:({enabled:true,server_name:$n.domain} + $cert)}
      elif $n.protocol=="ikev2" then
        $base + {type:"ikev2-server",listen_port:$n.ike_port,nat_traversal_port:$n.port,local_id:$n.domain,users:$users,dns:["1.1.1.1"]} + $cert
      else
        $base + {type:"sstp-server",users:$users,dns:["1.1.1.1"],tls:({enabled:true,server_name:$n.domain} + $cert)}
      end'
}

protocol_vpn_client() {
  local node=$1 secret=$2 node_secret=${3:-'{}'}
  jq -n --argjson n "$node" --argjson u "$secret" --argjson s "$node_secret" '
    def lines: split("\n");
    {server:$n.server_address,server_port:$n.port,username:$u.id,password:$u.password} as $base
    | {enabled:true,server_name:$n.domain} as $tls
    | if $n.protocol=="wireguard" then
        {type:"wireguard",address:["\($u.address)/32"],mtu:($n.mtu // 1420),private_key:$u.private_key,
         peers:[{address:$n.server_address,port:$n.port,public_key:$s.public_key,pre_shared_key:$u.pre_shared_key,
           allowed_ips:["0.0.0.0/0","::/0"],persistent_keepalive_interval:25}]}
      elif $n.protocol=="openvpn" then
        {type:"openvpn-client",servers:[{server:$n.server_address,server_port:$n.port,network:($n.network // "udp")}],username:$u.id,password:$u.password,
         tls:{certificate:($s.certificate|lines),remote_certificate_tls:"server",control_wrap:{type:"tls_crypt",key:($s.tls_crypt|lines)}}}
      elif $n.protocol=="masque" then $base + {type:"masque-client",path:$n.path,tls:$tls}
      elif $n.protocol=="ikev2" then $base + {type:"ikev2-client",server_port:$n.ike_port,nat_traversal_port:$n.port,remote_id:$n.domain}
      else $base + {type:"sstp-client",tls:$tls} end'
}

protocol_vpn_mihomo() {
  local node=$1 secret=$2 node_secret=$3 name=$4
  jq -nc --argjson n "$node" --argjson u "$secret" --argjson s "$node_secret" --arg name "$name" '
    {name:$name,type:"wireguard",server:$n.server_address,port:$n.port,ip:$u.address,"private-key":$u.private_key,
     "public-key":$s.public_key,"pre-shared-key":$u.pre_shared_key,"allowed-ips":["0.0.0.0/0","::/0"],mtu:($n.mtu // 1420),
     "persistent-keepalive":25,udp:true}'
}

# The file or the settings the usual client of each protocol asks for.
protocol_vpn_profile() {
  local node=$1 secret=$2 node_secret=${3:-'{}'}
  jq -nr --argjson n "$node" --argjson u "$secret" --argjson s "$node_secret" '
    (if ($n.server_address|contains(":")) then "[\($n.server_address)]" else $n.server_address end) as $host
    | if $n.protocol=="wireguard" then
        "[Interface]\nPrivateKey = \($u.private_key)\nAddress = \($u.address)/32\nMTU = \($n.mtu // 1420)\nDNS = 1.1.1.1\n\n[Peer]\nPublicKey = \($s.public_key)\nPresharedKey = \($u.pre_shared_key)\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = \($host):\($n.port)\nPersistentKeepalive = 25"
      elif $n.protocol=="openvpn" then
        "client\ndev tun\nproto \($n.network // "udp")\nremote \($n.server_address) \($n.port)\nresolv-retry infinite\nnobind\npersist-key\npersist-tun\nremote-cert-tls server\nsetenv CLIENT_CERT 0\nverb 3\n<ca>\n\($s.certificate)\n</ca>\n<tls-crypt>\n\($s.tls_crypt)\n</tls-crypt>\nauth-user-pass"
      elif $n.protocol=="ikev2" then
        "类型：IKEv2（用户名和密码认证）\n服务器：\($n.server_address)\n远程 ID：\($n.domain)\n用户名：\($u.id)\n密码：\($u.password)"
      elif $n.protocol=="sstp" then
        "类型：SSTP（安全套接字隧道协议）\n服务器：\($n.domain)\(if $n.port==443 then "" else ":\($n.port)" end)\n用户名：\($u.id)\n密码：\($u.password)"
      else
        "类型：MASQUE（CONNECT-IP）\n服务器：\($n.server_address):\($n.port)\n域名（SNI）：\($n.domain)\n路径：\($n.path)\n用户名：\($u.id)\n密码：\($u.password)"
      end'
}

protocol_vpn_file() {
  case "$1" in wireguard) printf 'wireguard.conf\n';; openvpn) printf 'client.ovpn\n';; *) printf 'vpn.txt\n';; esac
}

protocol_vpn_hint() {
  case "$1" in
    wireguard) printf '导入 WireGuard 应用即可。每个用户只能同时在一台设备上使用，多台设备请各加一个用户。\n';;
    openvpn) printf '导入 OpenVPN 应用，再填写上面的用户名和密码。\n';;
    ikev2) printf 'iPhone、Mac、Windows、Android 在系统的 VPN 设置里直接添加，不用装应用。服务器和云厂商防火墙要放行 UDP 500 和 4500。\n';;
    sstp) printf 'Windows 在系统的 VPN 设置里直接添加，不用装应用。\n';;
    masque) printf '目前只有 sing-box 1.15 及以上的客户端支持，请使用下面的配置文件。\n';;
  esac
}
