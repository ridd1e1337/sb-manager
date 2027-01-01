#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# Guests: someone the admin shares this machine with from the web panel's
# 「分享」 page. A guest is one extra user, "guest-ID", on every node that goes
# into the subscription, with credentials of its own, so its traffic can be
# counted and it can be switched off without touching anyone else.
#
# The panel owns the list: `guest apply` reads the whole wanted list and makes
# the machine match it (add, switch on/off, remove) in one transaction, and
# `guest list --json` reports each guest's counters and links. Nothing here is
# meant to be typed by hand; a guest user changed with `user …` is put back by
# the next apply.
#
# What depends on the proxy core (which protocols take a guest, how traffic is
# counted) is in the file each repository writes for itself.
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%.sh}_engine.sh"

SBM_GUEST_MAX=200

guest_validate_state() {
  jq -e '
    ((.guests // []) | type=="array" and length<=200
      and all(.[]; type=="object"
        and (.id|type=="string" and test("^[a-z0-9]{1,16}$"))
        and (.name|type=="string" and length>0 and length<=64)
        and (.enabled|type=="boolean")
        and ((.blocked // [])|type=="array" and length<=40 and all(.[]; type=="string" and test("^[0-9a-f.:]{3,39}/[0-9]{1,3}$")))
        and ((.only // "cf")=="cf")
        and (.mark|type=="number" and floor==. and .>=1 and .<=4095))
      and ((map(.id)|unique|length)==length) and ((map(.mark)|unique|length)==length))
  ' "$1" >/dev/null
}

# The wanted list as the panel sends it: [{id, name, enabled, blocked?, only?}].
# blocked: networks (CIDR) this guest may not connect from. only "cf": the
# guest exists on the nodes behind Cloudflare and nowhere else. The panel
# sends it once it has seen summary.cf_nodes in the status.
guest_read_want() {
  local raw
  raw=$(cat) || return 1
  jq -ce --argjson max "$SBM_GUEST_MAX" '
    if type=="array" and length<=$max
      and all(.[]; type=="object"
        and (.id|type=="string" and test("^[a-z0-9]{1,16}$"))
        and ((.name // .id)|type=="string" and length>0 and length<=64 and (explode|all(.[]; .>=32 and .!=127)))
        and (.enabled|type=="boolean")
        and ((.blocked // [])|type=="array" and length<=40 and all(.[]; type=="string" and test("^[0-9a-f.:]{3,39}/[0-9]{1,3}$")))
        and ((.only // "cf")=="cf"))
      and ((map(.id)|unique|length)==length)
    then map({id, name:(.name // .id), enabled} + (if ((.blocked // [])|length)>0 then {blocked:(.blocked|unique)} else {} end)
      + (if .only=="cf" then {only} else {} end))
    else error("bad list") end' <<<"$raw" 2>/dev/null \
    || { log_error '名单格式无效：需要 [{"id":"小写字母数字","name":"…","enabled":true}]。'; return 1; }
}

# The state as it should be for the wanted list. A guest keeps its mark (the
# number its traffic is counted under) for as long as it exists, and users
# keep their order, so that asking twice changes nothing.
guest_plan() {
  local state=$1 want=$2 marks='{"prefer":[],"avoid":[]}'
  if declare -F guest_engine_marks >/dev/null 2>&1; then marks=$(guest_engine_marks) || return 1; fi
  jq --argjson want "$want" --argjson m "$marks" --arg now "$(now_iso)" "$SBM_GUEST_JQ_OK"'
    ((.guests // []) | map({key:.id, value:.mark}) | from_entries) as $marks
    | (reduce $want[] as $g ({used:[$want[] | $marks[.id] | select(.!=null)], out:[]};
        if $marks[$g.id] != null then .out += [$g + {mark:$marks[$g.id]}]
        else (.used) as $used | (first(($m.prefer[], range(1; 4096)) | select(. as $i | ($used+$m.avoid|index($i))==null))) as $n
          | .used += [$n] | .out += [$g + {mark:$n}] end) | .out) as $guests
    | ($guests | map({key:("guest-"+.id), value:.}) | from_entries) as $by
    | (if ($guests|length)==0 then del(.guests) else .guests=$guests end)
    | .nodes |= map((if any($guests[]; .only!="cf") and (.substore_sync // "")!="off" then guest_ready else . end) | . as $n
        | (guest_ok and ((.substore_sync // "")!="off")) as $ok
        | (if guest_cf then $guests else [$guests[] | select(.only!="cf")] end) as $here
        | .users = ([.users[] | if (.id|startswith("guest-")|not) then .
              elif $ok and $by[.id]!=null and (($by[.id].only!="cf") or ($n|guest_cf)) then .name=.id | .enabled=$by[.id].enabled | del(.limits)
              else empty end]
            + (if $ok then [$here[] | ("guest-"+.id) as $u | select(any($n.users[]; .id==$u)|not)
                | {id:$u, name:$u, enabled, created_at:$now}] else [] end)))
  ' "$state"
}

# Guest users of a state: "NODE<TAB>USER" per line.
guest_users() { jq -r '.nodes[]? | .id as $n | .users[] | select(.id|startswith("guest-")) | "\($n)\t\(.id)"' "$1"; }

guest_plan_differs() {
  local candidate=$1 node_id user_id
  [[ $(jq -Sc 'del(.updated_at)' "$candidate") == "$(jq -Sc 'del(.updated_at)' "$SBM_STATE")" ]] || return 0
  while IFS=$'\t' read -r node_id user_id; do
    [[ -r $(state_user_secret_path "$node_id" "$user_id") ]] || return 0
  done < <(guest_users "$candidate")
  return 1
}

_guest_apply() {
  local want=$1 candidate node_id user_id method node secret keep path rel
  candidate=$(state_candidate) || return 1
  guest_plan "$SBM_STATE" "$want" >"$candidate" || { rm -f "$candidate"; return 1; }
  # A Shadowsocks node that takes its first guest: everyone keeps a key of
  # their own, and the server key in front of it changes the admin's link too.
  while IFS=$'\t' read -r node_id method; do
    [[ -n "$node_id" ]] || continue
    secret=$(jq -n --arg p "$(ss2022_key "$method")" '{server_password:$p}') || { rm -f "$candidate"; return 1; }
    state_write_secret "$node_id" "$secret" || { rm -f "$candidate"; return 1; }
    log_warn "Shadowsocks 节点 $node_id 已切换到多用户模式，原来的链接需要重新导入。"
  done < <(jq -r --slurpfile was "$SBM_STATE" '([$was[0].nodes[] | select((.credential_mode // "legacy")=="legacy") | .id]) as $legacy
    | .nodes[] | select(.protocol=="shadowsocks" and .credential_mode=="multi" and (.id|IN($legacy[]))) | "\(.id)\t\(.method)"' "$candidate")
  if declare -F guest_engine_release >/dev/null 2>&1; then guest_engine_release "$candidate" || { rm -f "$candidate"; return 1; }; fi
  while IFS=$'\t' read -r node_id user_id; do
    [[ ! -r $(state_user_secret_path "$node_id" "$user_id") ]] || continue
    if declare -F guest_engine_claim >/dev/null 2>&1 && guest_engine_claim "$node_id" "$user_id" "$candidate"; then continue; fi
    node=$(state_get_node "$node_id")
    secret=$(node_user_generate_secret "$node" "$user_id") || { rm -f "$candidate"; return 1; }
    # Protocols that sign in with a user name are told apart by it.
    secret=$(jq -c --arg u "$user_id" 'if has("username") then .username=$u else . end' <<<"$secret") || { rm -f "$candidate"; return 1; }
    state_write_user_secret "$node_id" "$user_id" "$secret" || { rm -f "$candidate"; return 1; }
  done < <(guest_users "$candidate")
  if declare -F guest_engine_prepare >/dev/null 2>&1; then guest_engine_prepare "$candidate" || { rm -f "$candidate"; return 1; }; fi
  if ! apply_candidate_state "$candidate" guest; then rm -f "$candidate"; return 1; fi
  rm -f "$candidate"
  # Credentials and exported files of guests that are gone.
  keep=$(guest_users "$SBM_STATE" | tr '\t' '/')
  while IFS= read -r -d '' path; do
    rel=${path#"$SBM_SECRETS/users/"}; rel=${rel%.json}
    grep -Fxq -- "$rel" <<<"$keep" || { rm -f -- "$path"; rm -rf -- "$SBM_EXPORTS/nodes/$rel"; }
  done < <(find "$SBM_SECRETS/users" -mindepth 2 -maxdepth 2 -type f -name 'guest-*.json' ! -name 'guest-slot-*' -print0 2>/dev/null)
  if declare -F guest_engine_after >/dev/null 2>&1; then guest_engine_after || true; fi
}

guest_apply() {
  local want candidate rc=0
  require_root
  want=$(guest_read_want) || return 1
  # Asked every minute by the panel: when the machine already matches, say so
  # without taking the lock or restarting anything.
  candidate=$(mktemp "$SBM_RUN/guest-plan.XXXXXX") || return 1
  guest_plan "$SBM_STATE" "$want" >"$candidate" || { rm -f "$candidate"; return 1; }
  if ! guest_plan_differs "$candidate" && ! { declare -F guest_engine_stale >/dev/null 2>&1 && guest_engine_stale; }; then rc=1; fi
  rm -f "$candidate"
  if (( rc )); then
    [[ ${SBM_QUIET:-0} == 1 ]] || printf '分享用户没有变化。\n'
    return 0
  fi
  with_state_transaction guest _guest_apply "$want"
}

# Links of every guest, {ID: [link, …]}, each named LABEL + the node's name.
# Building a link costs a few jq runs, so the whole answer is kept until a
# node, a credential or the label changes.
guest_links_json() {
  local label=$1 cache key file gid node_id uri lines out
  cache=$(share_cache_dir 2>/dev/null) || cache=''
  if [[ -n "$cache" ]]; then
    key=$({ jq -c 'del(.created_at, .updated_at, .health, .notifications, .api, .realm, .routing, .manager_version, .certificates)' "$SBM_STATE"
      find "$SBM_SECRETS/users" "$SBM_SECRETS/nodes" -type f -printf '%P %T@ %s\n' 2>/dev/null | LC_ALL=C sort
      printf '%s\0%s' "$SBM_VERSION" "$label"; } | sha256sum | awk '{print $1}')
    file="$cache/guest-links.$key.json"
    if [[ -s "$file" ]]; then printf '%s\n' "$(<"$file")"; return 0; fi
  fi
  lines=$(mktemp "$SBM_RUN/guest-links.XXXXXX") || return 1
  local -x SBM_SHARE_CONTEXT SBM_LINK_LABEL=$label
  SBM_SHARE_CONTEXT=$(share_cache_context) || { rm -f "$lines"; return 1; }
  while IFS=$'\t' read -r node_id gid; do
    [[ -n "$node_id" ]] || continue
    uri=$(node_share_uri "$node_id" "guest-$gid" 2>/dev/null) || continue
    while IFS= read -r uri; do
      if [[ "$uri" == *://* ]]; then printf '%s\t%s\n' "$gid" "$uri" >>"$lines"; fi
    done <<<"$uri"
  done < <(jq -r '.nodes[]? | select(.enabled==true) | .id as $n | .users[]
      | select(.enabled==true and (.id|startswith("guest-"))) | "\($n)\t\(.id|ltrimstr("guest-"))"' "$SBM_STATE")
  out=$(jq -Rnc '[inputs | select(length>0) | split("\t")] | group_by(.[0]) | map({key:.[0][0], value:map(.[1])}) | from_entries' "$lines") || { rm -f "$lines"; return 1; }
  rm -f "$lines"
  if [[ -n "$cache" ]]; then
    find "$cache" -maxdepth 1 -name 'guest-links.*' -delete 2>/dev/null || true
    (umask 077; printf '%s\n' "$out" >"$file.$$" && mv -f "$file.$$" "$file") 2>/dev/null || rm -f "$file.$$"
  fi
  printf '%s\n' "$out"
}

# {epoch, metered, uncounted, blocks, guests:[{id,name,enabled,nodes,upload_bytes,download_bytes,links,ips}]}.
# ips: where the guest is connected from right now; blocks: "blocked" in the list is understood;
# uncounted: how many routing rules may carry guest traffic that is not in the byte counts.
# The byte counts only grow for as long as epoch stays the same.
guest_list_json() {
  local label=${1:-} usage links ips
  usage=$(guest_engine_usage) || usage='{"epoch":"","metered":false,"guests":{}}'
  links=$(guest_links_json "$label") || links='{}'
  ips=$(guest_engine_ips) || ips='{}'
  jq --argjson usage "$usage" --argjson links "$links" --argjson ips "${ips:-"{}"}" '
    . as $root | {epoch:($usage.epoch // ""), metered:($usage.metered // false), uncounted:($usage.uncounted // 0), blocks:true,
     guests:[(.guests // [])[] | . as $g | {id, name, enabled,
       nodes:([$root.nodes[]? | select(.enabled==true and any(.users[]; .id=="guest-"+$g.id))] | length),
       upload_bytes:($usage.guests[$g.id].upload_bytes // 0),
       download_bytes:($usage.guests[$g.id].download_bytes // 0),
       links:($links[$g.id] // []),
       ips:([($ips[$g.id] // [])[] | sub("^::ffff:";"") | select(test("^127\\.|^::1$|^$")|not)] | unique | .[:50])}]}' "$SBM_STATE"
}

guest_list() {
  local json=$1 label=$2 rows
  require_root
  rows=$(guest_list_json "$label") || return 1
  if [[ "$json" == 1 ]]; then printf '%s\n' "$rows"; return 0; fi
  if [[ $(jq '.guests|length' <<<"$rows") == 0 ]]; then printf '这台机器没有分享用户（在网页面板的「分享」页添加）。\n'; return 0; fi
  [[ $(jq -r '.metered' <<<"$rows") == true ]] || log_warn '这台机器现在不能按人统计流量。'
  [[ $(jq -r '.uncounted' <<<"$rows") == 0 ]] || log_warn '有分流规则把流量送往别的出口，分享用户走这些规则的流量不计入用量。'
  printf '%-18s %-6s %-5s %-12s %-12s %s\n' ID 状态 节点 上行 下行 名称
  jq -r '.guests[] | [.id,(if .enabled then "启用" else "停用" end),(.nodes|tostring),(.upload_bytes|tostring),(.download_bytes|tostring),.name] | @tsv' <<<"$rows" |
    while IFS=$'\t' read -r id status nodes up down name; do
      printf '%-18s %-6s %-5s %-12s %-12s %s\n' "$id" "$status" "$nodes" "$(traffic_format_bytes "$up")" "$(traffic_format_bytes "$down")" "$name"
    done
}

guest_cli() {
  local action=${1:-list} json=0 label=''
  shift || true
  case "$action" in
    apply) (($# == 0)) || usage_die '用法：sb guest apply < 名单.json'; guest_apply ;;
    list)
      while (($#)); do
        case "$1" in
          --json) json=1; shift ;;
          --label) label=${2-}; (($# >= 2)) || usage_die '用法：sb guest list [--json] [--label 前缀]'; shift 2 ;;
          *) usage_die '用法：sb guest list [--json] [--label 前缀]' ;;
        esac
      done
      [[ "$label" != *$'\n'* && ${#label} -le 96 ]] || die '前缀无效。'
      guest_list "$json" "$label" ;;
    *) usage_die '用法：sb guest apply|list' ;;
  esac
}
