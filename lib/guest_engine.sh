#!/usr/bin/env bash
# shellcheck shell=bash
# Core-specific part of guest.sh (which loads this file): which nodes take a
# guest, and how a guest's traffic is counted with sing-box.
#
# Official sing-box builds have no per-user counters. Each guest therefore
# leaves through a direct outbound of its own that marks its packets
# (routing_mark), one routing rule sends everything the guest signs in with
# there, and an nftables table counts the marked packets and their replies.
# The rule comes after the routing rules of `sb route`, so those still apply
# (and what they send elsewhere is not counted); when the machine's default
# exit is not "direct" the guests follow it and are not counted at all.
#
# Setting a mark needs CAP_NET_ADMIN. The service gets it from a drop-in that
# exists only while there are guests, under OpenRC from the service script.

SBM_GUEST_TABLE="${SBM_GUEST_TABLE:-sb_manager_guest}"
SBM_GUEST_USAGE="${SBM_GUEST_USAGE:-$SBM_VAR/guest-usage.json}"
SBM_GUEST_MARK_BASE="${SBM_GUEST_MARK_BASE:-1735720960}" # 0x67750000
SBM_GUEST_DROPIN="${SBM_GUEST_DROPIN:-$SBM_SYSTEMD_DIR/$SBM_SERVICE.d/20-guest.conf}"
SBM_GUEST_SIG="${SBM_GUEST_SIG:-$SBM_RUN/guest-table.sig}"
# Where a guest is connected from: sing-box's connection list on a loopback
# port, told apart by the guest's outbound. Port and secret are made once.
SBM_GUEST_API="${SBM_GUEST_API:-$SBM_SECRETS/guest-api.json}"
# Addresses a guest may not come from: one local rule-set each. sing-box
# reloads the file by itself, so a change needs no restart.
# The service only reads the directory: root writes there.
SBM_GUEST_BLOCKS="${SBM_GUEST_BLOCKS:-$SBM_VAR/guest-blocks}"

# sing-box cannot take a user without a restart, and a restart cuts everyone
# off. The configuration therefore knows guests only by number: "guest-mN" is
# whoever holds mark N, and a few numbers are prepared in advance with
# credentials nobody has (users/NODE/guest-slot-N.json). A new guest takes a
# prepared number, a guest that is switched off or removed has its rule-set
# refuse every address: in both cases the configuration stays the same.
#   clean:  prepared, never given to anyone
#   burned: was a guest's; not used again before its credentials are replaced
# guest_engine_quiet replaces and tops up at night, with one restart.
SBM_GUEST_SLOTS="${SBM_GUEST_SLOTS:-$SBM_SECRETS/guest-slots.json}"
SBM_GUEST_SPARE="${SBM_GUEST_SPARE:-3}"

# Protocols where one more user leaves the existing credentials as they are.
SBM_GUEST_JQ_OK='
  def guest_ok:
    (.protocol|IN("anytls","hysteria2","trojan","tuic","vless","vmess","hysteria","naive","vmess-ws-cf","vless-ws-cf"))
    or (.protocol=="shadowsocks" and (.credential_mode // "legacy")=="multi");
  # Behind Cloudflare (tunnel_node_supported).
  def guest_cf: (.protocol|endswith("-cf"));
  # Shadowsocks 2022 with AES can hold several users once it has a server key.
  def guest_ready:
    if .protocol=="shadowsocks" and .enabled==true and (.credential_mode // "legacy")=="legacy"
      and ((.method // "")|startswith("2022-blake3-aes-")) then .credential_mode="multi" else . end;
'

# shellcheck disable=SC2016
SBM_GUEST_JQ_BLOCK='
  # Called with the numbered guests of guest_engine_expand.
  def on: [(.guests // [])[] | select(.enabled==true) | .id];
  def block_rules: [on[] | {auth_user:["guest-"+.],rule_set:["guest-block-"+.],action:"reject"}];
  def block_sets: [on[] | {type:"local",tag:("guest-block-"+.),format:"source",path:($dir+"/guest-block-"+.+".json")}];
'

guest_engine_slots() {
  if [[ -s "$SBM_GUEST_SLOTS" ]] && jq -ce 'select((.clean|type=="array") and (.burned|type=="array") and all((.clean+.burned)[]; type=="number"))' "$SBM_GUEST_SLOTS" 2>/dev/null; then return 0; fi
  printf '{"clean":[],"burned":[]}\n'
}

guest_engine_slots_write() {
  local tmp
  mkdir -p "$SBM_SECRETS" && tmp=$(mktemp "$SBM_SECRETS/.guest-slots.XXXXXX") || return 1
  printf '%s\n' "$1" >"$tmp" && chmod 0600 "$tmp" && mv -f "$tmp" "$SBM_GUEST_SLOTS" || { rm -f "$tmp"; return 1; }
}

# Does STATE, or a prepared number, still need what guests need?
guest_engine_wanted() {
  jq -e --argjson s "$(guest_engine_slots)" '((.guests // [])|length)>0 or ($s.clean|length)>0 or ($s.burned|length)>0' "${1:-$SBM_STATE}" >/dev/null 2>&1
}

# {prefer, avoid}: which numbers a new guest takes first, and which never.
guest_engine_marks() { guest_engine_slots | jq -c '{prefer:(.clean|sort), avoid:.burned}'; }

# STATE as it is rendered: guests by number, the prepared ones among them, and
# the same users on a node whoever holds the numbers.
guest_engine_expand() {
  jq -c --argjson s "$(guest_engine_slots)" "$SBM_GUEST_JQ_OK"'
    (.guests // []) as $guests
    | (($guests|map(.mark)) + $s.clean + $s.burned | unique) as $marks
    | if ($marks|length)==0 then . else
        .guests=[$marks[] as $m | (first($guests[]|select(.mark==$m)) // null) as $g
          | {id:"m\($m)",name:"guest-m\($m)",enabled:true,mark:$m,open:($g!=null and $g.enabled==true),blocked:($g.blocked // [])}]
        | .nodes |= map(if guest_ok and ((.substore_sync // "")!="off") and any(.users[]; .enabled==true) then . as $n
            | .users=([.users[]|select(.id|startswith("guest-")|not)]
              + [$marks[] as $m | (first($guests[]|select(.mark==$m)|"guest-"+.id) // "") as $id
                | (if $id!="" and any($n.users[]; .id==$id) then $id else "guest-slot-\($m)" end)
                | {id:., name:"guest-m\($m)", enabled:true}])
          else . end)
      end' "$1"
}

# Credentials for the prepared numbers of an expanded state that have none.
guest_engine_slots_fill() {
  local id node user secret
  # A naive user signs in with its name, which older versions took from the ID.
  while IFS=$'\t' read -r node user secret; do
    [[ -n "$secret" && -r $(state_user_secret_path "$node" "$user") ]] || continue
    [[ $(jq -r '.username' <<<"$(state_get_user_secret "$node" "$user")") != "$secret" ]] || continue
    state_write_user_secret "$node" "$user" "$(state_get_user_secret "$node" "$user" | jq -c --arg u "$secret" '.username=$u')" || return 1
  done < <(jq -r '.nodes[] | select(.enabled==true and .protocol=="naive") | .id as $n | .users[] | select((.id|startswith("guest-")) and (.name|startswith("guest-m"))) | "\($n)\t\(.id)\t\(.name)"' "$1")
  while IFS=$'\t' read -r id user node; do
    [[ -n "$node" && ! -r $(state_user_secret_path "$id" "$user") ]] || continue
    secret=$(node_user_generate_secret "$node" "$user") || return 1
    secret=$(jq -c --arg u "guest-m${user##*-}" 'if has("username") then .username=$u else . end' <<<"$secret") || return 1
    state_write_user_secret "$id" "$user" "$secret" || return 1
  done < <(jq -r '.nodes[] | select(.enabled==true) | . as $n | .users[] | select(.id|startswith("guest-slot-")) | "\($n.id)\t\(.id)\t\($n|tojson)"' "$1")
}

# A new guest takes over the prepared credentials of its number.
guest_engine_claim() {
  local node=$1 user=$2 candidate=$3 mark slot
  mark=$(jq -r --arg u "$user" 'first((.guests // [])[]|select("guest-"+.id==$u)|.mark) // empty' "$candidate")
  slot=$(state_user_secret_path "$node" "guest-slot-$mark")
  [[ -n "$mark" && -r "$slot" ]] && jq -e --argjson m "$mark" '.clean|index($m)!=null' <<<"$(guest_engine_slots)" >/dev/null || return 1
  mv -f -- "$slot" "$(state_user_secret_path "$node" "$user")"
}

# Guests that CANDIDATE no longer has: their credentials stay in the running
# configuration, under a number that refuses everyone.
guest_engine_release() {
  local candidate=$1 node user mark from slots
  while IFS=$'\t' read -r node user mark; do
    [[ -n "$mark" ]] || continue
    from=$(state_user_secret_path "$node" "$user")
    [[ ! -r "$from" ]] || mv -f -- "$from" "$(state_user_secret_path "$node" "guest-slot-$mark")" || return 1
  done < <(jq -r --slurpfile new "$candidate" '([($new[0].guests // [])[].id]) as $keep
    | ([(.guests // [])[] | select(.id|IN($keep[])|not) | {key:("guest-"+.id),value:.mark}]|from_entries) as $gone
    | .nodes[] | .id as $n | .users[] | select($gone[.id]!=null) | "\($n)\t\(.id)\t\($gone[.id])"' "$SBM_STATE")
  slots=$(jq -c --slurpfile old "$SBM_STATE" --slurpfile new "$candidate" '
    ([($new[0].guests // [])[].mark]) as $now | ([($old[0].guests // [])[].mark] - $now) as $gone
    | .burned=((.burned + $gone)|unique) | .clean -= $gone' <<<"$(guest_engine_slots)") || return 1
  # Without numbers nobody has shared this machine yet: leave it that way.
  [[ ! -e "$SBM_GUEST_SLOTS" && $(jq '(.burned|length)' <<<"$slots") == 0 ]] || guest_engine_slots_write "$slots"
}

# Replace burned numbers and prepare SBM_GUEST_SPARE clean ones. The caller
# applies the configuration afterwards, which restarts sing-box.
guest_engine_slots_refresh() {
  local candidate=$1 slots mark
  slots=$(guest_engine_slots)
  while IFS= read -r mark; do
    [[ "$mark" =~ ^[0-9]+$ ]] || continue
    find "$SBM_SECRETS/users" -mindepth 2 -maxdepth 2 -type f -name "guest-slot-$mark.json" -delete 2>/dev/null || true
  done < <(jq -r '.burned[]' <<<"$slots")
  slots=$(jq -c --argjson n "$SBM_GUEST_SPARE" --slurpfile state "$candidate" '
    ([($state[0].guests // [])[].mark]) as $used | (.clean - $used) as $clean
    | {clean:(if ($used|length)==0 then [] else
        ($clean + ([range(1;4096)|select(. as $i|($used+$clean|index($i))==null)][0:([0,$n-($clean|length)]|max)])|sort) end), burned:[]}' <<<"$slots") || return 1
  guest_engine_slots_write "$slots" || return 1
  [[ $(jq '.clean|length' <<<"$slots") != 0 ]] \
    || find "$SBM_SECRETS/users" -mindepth 2 -maxdepth 2 -type f -name 'guest-slot-*.json' -delete 2>/dev/null || true
}

guest_engine_direct() { [[ $(jq -r '((.routing // {}).default // {}).outbound // "direct"' "$1") == direct ]]; }

# Can the service mark packets? Without the privilege a marked outbound could
# not connect at all, so none is written then and the guests go uncounted.
guest_engine_can_mark() {
  if [[ $(effective_init_system 2>/dev/null || true) == systemd ]]; then [[ -s "$SBM_GUEST_DROPIN" ]]
  else grep -Eq '^command_user="root:|^capabilities=.*cap_net_admin' "$SBM_OPENRC_DIR/$(service_native_name "$SBM_SERVICE")" 2>/dev/null; fi
}

guest_engine_has_list() { "$SBM_SING_BOX_BIN" version 2>/dev/null | grep -q with_clash_api; }

guest_engine_api() {
  local port tmp
  if [[ -s "$SBM_GUEST_API" ]] && jq -e '(.port|type=="number") and (.secret|type=="string" and length>=32)' "$SBM_GUEST_API" >/dev/null 2>&1; then
    printf '%s\n' "$(<"$SBM_GUEST_API")"; return 0
  fi
  for port in $(shuf -i 20000-32000 -n 20); do ! host_port_in_use tcp "$port" || continue; break; done
  mkdir -p "$SBM_SECRETS" && tmp=$(mktemp "$SBM_SECRETS/.guest-api.XXXXXX") || return 1
  jq -nc --argjson port "$port" --arg secret "$(random_hex 24)" '{port:$port,secret:$secret}' >"$tmp" \
    && chmod 0600 "$tmp" && mv -f "$tmp" "$SBM_GUEST_API" || { rm -f "$tmp"; return 1; }
  printf '%s\n' "$(<"$SBM_GUEST_API")"
}

# One file per number: every address for one that no active guest holds, else
# what the guest refuses; the documentation address stands for "nobody".
guest_engine_write_blocks() {
  local state=$1 id body file
  install -d -m 0755 "$SBM_GUEST_BLOCKS" || return 1
  while IFS=$'\t' read -r id body; do
    [[ -n "$id" ]] || continue
    file="$SBM_GUEST_BLOCKS/guest-block-$id.json"
    [[ ! -r "$file" || "$(<"$file")" != "$body" ]] || continue
    printf '%s\n' "$body" >"$file.new" && chmod 0644 "$file.new" && mv -f "$file.new" "$file" || return 1
  done < <(jq -r '(.guests // [])[] | select(.enabled==true)
    | [.id, ({version:1,rules:[{source_ip_cidr:(if .open==false then ["0.0.0.0/0","::/0"] else ["192.0.2.1/32"] + (.blocked // []) end)}]}|tojson)] | join("\t")' "$state")
}

# STATE: as guest_engine_expand made it.
# {front, outbounds, rules, rule_set, api} added to the sing-box configuration
# for the guests; front goes before every other rule.
guest_engine_render() {
  local state=$1 api=null
  if [[ $(jq '[(.guests // [])[] | select(.enabled==true)]|length' "$state") == 0 ]]; then
    printf '{"front":[],"outbounds":[],"rules":[],"rule_set":[],"api":null}\n'; return 0
  fi
  guest_engine_write_blocks "$state" || return 1
  if guest_engine_direct "$state" && guest_engine_can_mark; then
    if guest_engine_has_list; then api=$(guest_engine_api) || return 1; fi
  else
    jq -c --arg dir "$SBM_GUEST_BLOCKS" "$SBM_GUEST_JQ_BLOCK"'{front:block_rules,outbounds:[],rules:[],rule_set:block_sets,api:null}' "$state"
    return
  fi
  jq -c --argjson base "$SBM_GUEST_MARK_BASE" --argjson api "$api" --arg dir "$SBM_GUEST_BLOCKS" "$SBM_GUEST_JQ_BLOCK"'
    [(.guests // [])[] | select(.enabled==true)] as $g
    | {front:block_rules, rule_set:block_sets, api:$api,
       outbounds:[$g[] | {type:"direct",tag:("guest:"+.id),routing_mark:($base+.mark)}],
       rules:[$g[] | {auth_user:["guest-"+.id],action:"route",outbound:("guest:"+.id)}]}' "$state"
}

# Was the running configuration written before guests had a connection list?
guest_engine_stale() {
  [[ -s "$SBM_CONFIG" && $(jq '[(.guests // [])[] | select(.enabled==true)]|length' "$SBM_STATE") != 0 ]] || return 1
  guest_engine_direct "$SBM_STATE" && guest_engine_can_mark && guest_engine_has_list || return 1
  ! jq -e '.experimental.clash_api!=null' "$SBM_CONFIG" >/dev/null 2>&1
}

# {ID: [address, …]} of the guests connected at this moment.
guest_engine_ips() {
  local api
  [[ -s "$SBM_GUEST_API" ]] && jq -e '.experimental.clash_api!=null' "$SBM_CONFIG" >/dev/null 2>&1 || { printf '{}\n'; return 0; }
  api=$(jq -r '"url = \"http://127.0.0.1:\(.port)/connections\"\nheader = \"Authorization: Bearer \(.secret)\""' "$SBM_GUEST_API") || return 1
  curl -fsS --noproxy '*' --max-time 5 -K - <<<"$api" 2>/dev/null | jq -c '
    [(.connections // [])[] | .metadata.sourceIP as $ip | (.chains // [])[] | select(startswith("guest:")) | {id:ltrimstr("guest:"), ip:$ip}]
    | group_by(.id) | map({key:.[0].id, value:(map(.ip // empty)|unique)}) | from_entries' \
    | jq -c --slurpfile state "$SBM_STATE" '([($state[0].guests // [])[]|{key:"m\(.mark)",value:.id}]|from_entries) as $by
      | with_entries(.key=($by[.key] // .key))'
}

# End the open connections of numbers that refuse everyone: the rule-set only
# stops new ones.
guest_engine_drop() {
  local port secret ids id marks
  [[ "$SBM_SKIP_INIT" != 1 && -s "$SBM_GUEST_API" ]] && jq -e '.experimental.clash_api!=null' "$SBM_CONFIG" >/dev/null 2>&1 || return 0
  marks=$(jq -c --argjson s "$(guest_engine_slots)" '[((.guests // [])[]|select(.enabled!=true)|.mark), $s.burned[]]|map("guest:m\(.)")' "$SBM_STATE") || return 1
  [[ "$marks" != '[]' ]] || return 0
  port=$(jq -r '.port' "$SBM_GUEST_API"); secret=$(jq -r '.secret' "$SBM_GUEST_API")
  sleep 1 # sing-box reads a changed rule-set within moments
  ids=$(curl -fsS --noproxy '*' --max-time 5 -K - <<<"url = \"http://127.0.0.1:$port/connections\"
header = \"Authorization: Bearer $secret\"" 2>/dev/null | jq -r --argjson m "$marks" '(.connections // [])[]|select(any((.chains // [])[]; IN($m[])))|.id') || return 0
  while IFS= read -r id; do
    [[ "$id" =~ ^[A-Za-z0-9-]+$ ]] || continue
    curl -fsS --noproxy '*' --max-time 5 -X DELETE -K - <<<"url = \"http://127.0.0.1:$port/connections/$id\"
header = \"Authorization: Bearer $secret\"" >/dev/null 2>&1 || true
  done <<<"$ids"
}

guest_engine_table_exists() { command_exists nft && nft list table inet "$SBM_GUEST_TABLE" >/dev/null 2>&1; }

guest_usage_validate() {
  jq -e 'type=="object" and .schema_version==1 and (.epoch|type=="string" and length>0) and (.guests|type=="object")
    and all(.guests[]; type=="object" and all((.upload_bytes,.download_bytes); type=="number" and floor==. and .>=0))' "$1" >/dev/null 2>&1
}

# The ledger: what each guest has moved since it was added. A new epoch tells
# the panel that the numbers started again.
guest_usage_init() {
  local tmp
  if [[ -e "$SBM_GUEST_USAGE" ]]; then
    guest_usage_validate "$SBM_GUEST_USAGE" && return 0
    log_warn "分享用户的流量账本损坏，已重新开始：$SBM_GUEST_USAGE"
  fi
  mkdir -p "$(dirname "$SBM_GUEST_USAGE")" || return 1
  tmp=$(mktemp "$(dirname "$SBM_GUEST_USAGE")/.guest-usage.XXXXXX") || return 1
  jq -n --arg epoch "$(random_hex 8)" '{schema_version:1,epoch:$epoch,guests:{}}' >"$tmp" && chmod 0600 "$tmp" && mv -f "$tmp" "$SBM_GUEST_USAGE" || { rm -f "$tmp"; return 1; }
}

# {ID: {upload_bytes, download_bytes}} as the kernel has them now.
guest_engine_counters() {
  nft -j list counters table inet "$SBM_GUEST_TABLE" 2>/dev/null | jq -c '
    [.nftables[]? | .counter? | objects | select(.name|test("^g_[a-z0-9]+_(up|down)$"))
      | (.name|capture("^g_(?<id>[a-z0-9]+)_(?<dir>up|down)$")) as $n | {id:$n.id, dir:$n.dir, bytes}]
    | group_by(.id) | map({key:.[0].id, value:{
        upload_bytes:([.[]|select(.dir=="up").bytes]|add // 0),
        download_bytes:([.[]|select(.dir=="down").bytes]|add // 0)}}) | from_entries'
}

# Copy the kernel's counters into the ledger and forget guests that are gone.
guest_traffic_checkpoint_unlocked() {
  local live='{}' tmp
  [[ -n $(jq -r '(.guests // [])[0].id // empty' "$SBM_STATE" 2>/dev/null) || -e "$SBM_GUEST_USAGE" ]] || return 0
  guest_usage_init || return 1
  if guest_engine_table_exists; then live=$(guest_engine_counters) || live='{}'; fi
  [[ -n "$live" ]] || live='{}'
  tmp=$(mktemp "$(dirname "$SBM_GUEST_USAGE")/.guest-usage.XXXXXX") || return 1
  jq --argjson live "$live" --slurpfile state "$SBM_STATE" '
    ([($state[0].guests // [])[].id]) as $ids
    | .guests = ([$ids[] as $id | {key:$id, value:{
        upload_bytes:([(.guests[$id].upload_bytes // 0), ($live[$id].upload_bytes // 0)]|max),
        download_bytes:([(.guests[$id].download_bytes // 0), ($live[$id].download_bytes // 0)]|max)}}] | from_entries)
  ' "$SBM_GUEST_USAGE" >"$tmp" && guest_usage_validate "$tmp" && chmod 0600 "$tmp" && mv -f "$tmp" "$SBM_GUEST_USAGE" || { rm -f "$tmp"; return 1; }
}

guest_engine_signature() {
  # "v2": changes with the rules below, so that tables made earlier are rebuilt.
  jq -r --argjson base "$SBM_GUEST_MARK_BASE" '[(.guests // [])[] | "\(.id):\($base+.mark)"] | sort | if length>0 then "v2 "+join(" ") else "" end' "$SBM_STATE"
}

# Make the counting table match the guests. It is rebuilt only when the set of
# guests changed (or it is missing, as after a reboot); the counters start from
# the ledger, which the caller has just brought up to date.
guest_traffic_reconcile_unlocked() {
  local sig script
  sig=$(guest_engine_signature) || return 0
  if [[ -z "$sig" ]]; then
    if guest_engine_table_exists; then nft delete table inet "$SBM_GUEST_TABLE" >/dev/null 2>&1 || true; fi
    rm -f "$SBM_GUEST_SIG" "$SBM_GUEST_USAGE"
    return 0
  fi
  command_exists nft || return 0
  if guest_engine_table_exists && [[ -r "$SBM_GUEST_SIG" && "$(<"$SBM_GUEST_SIG")" == "$sig" ]]; then return 0; fi
  [[ "$SBM_GUEST_TABLE" =~ ^[a-zA-Z_][a-zA-Z0-9_]{0,47}$ ]] || { log_warn "无效 nftables 表名：$SBM_GUEST_TABLE"; return 0; }
  guest_traffic_checkpoint_unlocked || return 0
  script=$(mktemp "$SBM_RUN/guest-rules.XXXXXX") || return 0
  {
    if guest_engine_table_exists; then printf 'delete table inet %s\n' "$SBM_GUEST_TABLE"; fi
    jq -r --arg t "$SBM_GUEST_TABLE" --argjson base "$SBM_GUEST_MARK_BASE" --slurpfile usage "$SBM_GUEST_USAGE" '
      "add table inet \($t)",
      "add chain inet \($t) output { type filter hook output priority 5; policy accept; }",
      "add chain inet \($t) input { type filter hook input priority 5; policy accept; }",
      # Routing checks where a guest wants to go once per connection; a UDP one may name other addresses later.
      "add rule inet \($t) output meta mark \($base+1)-\($base+4095) ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 168.63.129.16, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 224.0.0.0/4 } drop",
      "add rule inet \($t) output meta mark \($base+1)-\($base+4095) ip6 daddr { ::/127, fc00::/7, fe80::/10, ff00::/8 } drop",
      ((.guests // [])[] | ($base+.mark) as $m | ($usage[0].guests[.id] // {}) as $u |
        "add counter inet \($t) g_\(.id)_up { packets 0 bytes \($u.upload_bytes // 0) }",
        "add counter inet \($t) g_\(.id)_down { packets 0 bytes \($u.download_bytes // 0) }",
        "add rule inet \($t) output meta mark \($m) ct mark set meta mark counter name g_\(.id)_up",
        "add rule inet \($t) input ct mark \($m) counter name g_\(.id)_down")' "$SBM_STATE"
  } >"$script"
  # Where the kernel may not load modules by itself, the one for "ct mark" is loaded here.
  if nft -f "$script" 2>"$script.err" \
    || { command_exists modprobe && modprobe nft_ct >/dev/null 2>&1 && nft -f "$script" 2>"$script.err"; }; then
    (umask 077; printf '%s\n' "$sig" >"$SBM_GUEST_SIG")
  else
    log_warn "无法建立分享用户的流量计数：$(tr '\n' ' ' <"$script.err" | cut -c1-200)"
    rm -f "$SBM_GUEST_SIG"
  fi
  rm -f "$script" "$script.err"
  return 0
}

# What guest.sh reports: counted now when the table is there, otherwise the
# ledger as it was last written.
guest_engine_usage() {
  local stored='{"epoch":"","guests":{}}' live='{}' metered=false
  if [[ -s "$SBM_GUEST_USAGE" ]] && guest_usage_validate "$SBM_GUEST_USAGE"; then stored=$(jq -c '{epoch,guests}' "$SBM_GUEST_USAGE"); fi
  if guest_engine_table_exists; then
    live=$(guest_engine_counters) || live='{}'
    [[ -n "$live" ]] || live='{}'
    if guest_engine_direct "$SBM_STATE" && guest_engine_can_mark && [[ $(jq -r '.epoch' <<<"$stored") != '' ]]; then metered=true; fi
  fi
  # uncounted: rules that may send guests out through another exit, past the counters.
  jq -nc --argjson stored "$stored" --argjson live "$live" --argjson metered "$metered" \
    --argjson uncounted "$(jq '[(.routing.rules // [])[] | select(.outbound!="block" and .user==null)] | length' "$SBM_STATE")" '
    {epoch:$stored.epoch, metered:$metered, uncounted:$uncounted,
     guests:([($stored.guests|keys[]), ($live|keys[])] | unique | map({key:., value:{
       upload_bytes:([($stored.guests[.].upload_bytes // 0), ($live[.].upload_bytes // 0)]|max),
       download_bytes:([($stored.guests[.].download_bytes // 0), ($live[.].download_bytes // 0)]|max)}}) | from_entries)}'
}

# Before the new configuration is installed: the tools and the privilege the
# marked outbounds need.
guest_engine_prepare() {
  local candidate=$1
  [[ "$SBM_SKIP_INIT" != 1 ]] || return 0
  guest_engine_wanted "$candidate" || return 0
  # A number that was not prepared means a restart: get everything ready with it.
  if ! grep -qs '"guest:m[0-9]' "$SBM_CONFIG" || jq -e --argjson s "$(guest_engine_slots)" --slurpfile old "$SBM_STATE" '
      any((.guests // [])[].mark; IN(($old[0].guests // [])[].mark, $s.clean[])|not)' "$candidate" >/dev/null; then
    guest_engine_slots_refresh "$candidate" || return 1
  fi
  if ! command_exists nft && declare -F dependency_require_feature >/dev/null 2>&1; then
    dependency_require_feature traffic || log_warn '没有 nftables，这台机器上的分享用户不计流量。'
  fi
  if [[ $(effective_init_system 2>/dev/null || true) != systemd ]]; then
    guest_engine_can_mark || core_openrc_service_write "$candidate"
    return
  fi
  if [[ ! -s "$SBM_GUEST_DROPIN" ]]; then
    mkdir -p "$(dirname "$SBM_GUEST_DROPIN")" || return 1
    printf '# sb-manager: guests leave through marked outbounds (sb guest).\n[Service]\nAmbientCapabilities=CAP_NET_ADMIN\nCapabilityBoundingSet=CAP_NET_ADMIN\n' >"$SBM_GUEST_DROPIN" || return 1
    chmod 0644 "$SBM_GUEST_DROPIN"
    service_reload_manager || return 1
  fi
}

guest_engine_uninstall() {
  if guest_engine_table_exists; then nft delete table inet "$SBM_GUEST_TABLE" >/dev/null 2>&1 || true; fi
  rm -f "$SBM_GUEST_DROPIN" "$SBM_GUEST_SLOTS" "$SBM_GUEST_SIG" "$SBM_GUEST_USAGE" "$SBM_GUEST_API" "$SBM_GUEST_BLOCKS"/guest-block-*.json "$SBM_VAR"/sing-box/guest-block-*.json*
  rmdir "$SBM_GUEST_BLOCKS" 2>/dev/null || true
  rmdir "$(dirname "$SBM_GUEST_DROPIN")" 2>/dev/null || true
}

_guest_engine_quiet() {
  local candidate
  candidate=$(state_candidate) || return 1
  cp "$SBM_STATE" "$candidate" && guest_engine_slots_refresh "$candidate" \
    && guest_engine_prepare "$candidate" && apply_candidate_state "$candidate" guest-slots || { rm -f "$candidate"; return 1; }
  rm -f "$candidate"
  guest_engine_after || true
}

# From the 15-minute maintenance: between 04:00 and 06:00 in Beijing, when a
# restart disturbs least, replace used numbers and prepare new ones.
guest_engine_quiet() {
  quiet_hours || return 0
  guest_engine_wanted || return 0
  if [[ -e "$SBM_GUEST_SLOTS" ]] && jq -e --argjson n "$SBM_GUEST_SPARE" --argjson s "$(guest_engine_slots)" '
      ($s.burned|length)==0 and (if ((.guests // [])|length)==0 then ($s.clean|length)==0 else ($s.clean|length)>=$n end)' "$SBM_STATE" >/dev/null; then return 0; fi
  with_state_transaction guest-slots _guest_engine_quiet
}

# After the list changed: without guests the extra privilege goes away again
# (the running service keeps it until its next restart).
guest_engine_after() {
  # Numbers that were handed out are no longer waiting.
  if [[ -e "$SBM_GUEST_SLOTS" ]]; then
    guest_engine_slots_write "$(jq -c --slurpfile state "$SBM_STATE" '.clean -= [($state[0].guests // [])[].mark]' <<<"$(guest_engine_slots)")" || true
  fi
  local file id
  for file in "$SBM_GUEST_BLOCKS"/guest-block-*.json; do
    [[ -e "$file" ]] || continue
    id=${file##*/guest-block-}; id=${id%.json}
    jq -e --arg id "$id" --argjson s "$(guest_engine_slots)" 'any(((.guests // [])[].mark), $s.clean[], $s.burned[]; "m\(.)"==$id)' "$SBM_STATE" >/dev/null || rm -f "$file"
  done
  [[ "$SBM_SKIP_INIT" != 1 ]] || return 0
  guest_engine_drop || true
  if guest_engine_wanted; then return 0; fi
  if [[ -e "$SBM_GUEST_DROPIN" ]]; then
    rm -f "$SBM_GUEST_DROPIN"; rmdir "$(dirname "$SBM_GUEST_DROPIN")" 2>/dev/null || true
    service_reload_manager || true
  elif [[ $(effective_init_system 2>/dev/null || true) == openrc ]] \
    && grep -q '^capabilities=.*cap_net_admin' "$SBM_OPENRC_DIR/$(service_native_name "$SBM_SERVICE")" 2>/dev/null; then
    core_openrc_service_write || true
  fi
}
