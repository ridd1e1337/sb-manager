#!/usr/bin/env bash
# shellcheck shell=bash
# Core-specific part of subscription.sh (which loads this file); what is shared with
# xray-manager is in subscription.sh.

# Inputs that can change a user-scoped bundle. Unrelated state changes keep
# the fingerprint, so refreshes skip rebuilding those subscriptions.
subscription_user_fingerprint() {
  local node_id=$1 user_id=$2 usage='{}' secrets=''
  [[ ! -r "$(state_user_secret_path "$node_id" "$user_id")" ]] || secrets+=$(cat "$(state_user_secret_path "$node_id" "$user_id")")
  [[ ! -r "$(state_secret_path "$node_id")" ]] || secrets+=$(cat "$(state_secret_path "$node_id")")
  {
    jq -c --arg n "$node_id" '[(.nodes[]?|select(.id==$n)),.settings,.nginx_stream,.reality_site,.openlist]' "$SBM_STATE"
    printf "%s\0%s\0%s" "$usage" "$secrets" "$SBM_VERSION"
    # Remark templates show remaining days, which change daily.
    if jq -e '(.settings.subscription_remark // "") != ""' "$SBM_STATE" >/dev/null; then date -u +%F; fi
  } | sha256sum | awk '{print $1}'
}

# Build every client format. With NODE USER the bundle contains only that
# user and carries usage for the Subscription-Userinfo header.
subscription_build_bundle() (
  local output=$1 node_id=${2:-} user_id=${3:-} stage format line active=true userinfo=null usage='{}'
  mkdir -p "$(dirname "$output")" || return 1
  stage=$(mktemp -d "$(dirname "$output")/.bundle.XXXXXX") || return 1
  trap 'rm -rf -- "$stage"' EXIT
  if [[ -n "$user_id" ]]; then
    active=$(jq -r --arg n "$node_id" --arg u "$user_id" '[.nodes[]?|select(.id==$n and .enabled)|.users[]|select(.id==$u and .enabled)]|length>0' "$SBM_STATE") || return 1
      userinfo=$(jq -c --arg n "$node_id" --arg u "$user_id" --argjson usage "$usage" '
      first(.nodes[]?|select(.id==$n)|.users[]|select(.id==$u)) as $user |
      {upload:($usage.upload_bytes // 0),download:($usage.download_bytes // 0),
       total:($user.limits.quota_bytes // 0),expire:($user.limits.expires_at // 0),
       suspended:($user.limits.suspended // null)}' "$SBM_STATE") || return 1
  fi
  if [[ "$active" != true ]]; then
    # Placeholder entry so link-based clients show why the profile is empty
    # (3x-ui expired templates); it points at an unusable address.
    if [[ -n "$user_id" ]]; then
      jq -r '"vless://00000000-0000-0000-0000-000000000000@127.0.0.1:1?encryption=none&type=tcp#"
        + ({expired:"已到期，请联系续费"}[.suspended // ""] // "账号已停用" | @uri)' <<<"$userinfo" >"$stage/links" || return 1
    else : >"$stage/links"; fi
    for format in mixed tun mihomo; do printf 'null\n' >"$stage/$format.json"; done
  elif [[ -n "$user_id" ]]; then
    # The formats are independent read-only exports; build them concurrently.
    local -a jobs=()
    { node_substore_line "$node_id" "$user_id" >"$stage/links" 2>/dev/null || : >"$stage/links"; } & jobs+=($!)
    for format in mixed tun; do
      { export_client_config "$stage/$format.json" "$format" hijack '' "$node_id" "$user_id" >/dev/null 2>&1 || printf 'null\n' >"$stage/$format.json"; } & jobs+=($!)
    done
    { export_mihomo_client_config "$stage/mihomo.json" "$node_id" "$user_id" >/dev/null 2>&1 || printf 'null\n' >"$stage/mihomo.json"; } & jobs+=($!)
    wait "${jobs[@]}" || true
    subscription_apply_remark "$stage/links" "$node_id" "$user_id" "$userinfo" || return 1
  else
    export_substore_links "$stage/links" || return 1
    # Each profile has its own compatibility boundary. Failure of one client
    # format must not roll back a valid server node or corrupt other formats.
    for format in mixed tun; do
      if ! export_client_config "$stage/$format.json" "$format" >/dev/null; then
        printf 'null\n' >"$stage/$format.json" || return 1
      fi
    done
    if ! export_mihomo_client_config "$stage/mihomo.json" >/dev/null; then printf 'null\n' >"$stage/mihomo.json" || return 1; fi
  fi
  local fingerprint=''
  [[ -z "$user_id" ]] || fingerprint=$(subscription_user_fingerprint "$node_id" "$user_id") || return 1
  jq -n --arg updated "$(now_iso)" --rawfile links "$stage/links" --argjson userinfo "$userinfo" --argjson active "$active" --arg fingerprint "$fingerprint" \
    --slurpfile mixed "$stage/mixed.json" --slurpfile tun "$stage/tun.json" --slurpfile mihomo "$stage/mihomo.json" \
    '
      {schema_version:1,updated_at:$updated,substore:$links,compatibility:[],
       profiles:{mixed:$mixed[0],tun:$tun[0],mihomo:$mihomo[0]}} |
      (if $userinfo==null then . else .userinfo=$userinfo end) |
      (if $fingerprint=="" then . else .fingerprint=$fingerprint end) |
      .errors=(.profiles|to_entries|map(select(.value==null)|{key:.key,value:(if $active then "没有兼容节点，或此格式的客户端配置无法生成。" else "该用户已停用、到期或流量用尽。" end)})|from_entries)
    ' >"$stage/bundle.json" || return 1
  chmod 0640 "$stage/bundle.json" && set_group_if_exists "$SBM_SERVICE_USER" "$stage/bundle.json" || return 1
  mv -f "$stage/bundle.json" "$output"
)

subscription_refresh_live() {
  local extra_mode=${1:-} meta mode now needed=false node_id user_id
  [[ ${SBM_DRY_RUN:-0} != 1 ]] || return 0
  SBM_USER_BUNDLE_BUILT=()
  now=$(date +%s)
  for meta in "$SBM_SUBSCRIPTIONS"/*.meta.json; do
    [[ -f "$meta" ]] || continue
    mode=$(jq -er --argjson now "$now" 'select(.live==true and (.expires_at_epoch==null or .expires_at_epoch>$now)) | .mode' "$meta") || continue
    user_id=$(jq -r '.user_id // ""' "$meta")
    if [[ -n "$user_id" ]]; then
      node_id=$(jq -r '.node_id' "$meta")
      if state_user_exists "$node_id" "$user_id"; then
        subscription_refresh_user_bundle "${meta%.meta.json}.user.json" "$node_id" "$user_id" || return 1
      else rm -f "${meta%.meta.json}.user.json"; fi
      continue
    fi
    case "$mode" in mixed|tun|mihomo) needed=true;; *) log_error '动态订阅模式无效。'; return 1;; esac
  done
  if [[ -n "$extra_mode" ]]; then
    case "$extra_mode" in mixed|tun|mihomo) needed=true;; *) return 1;; esac
  fi
  [[ "$needed" == true ]] || return 0
  subscription_build_bundle "$SBM_SUBSCRIPTIONS/live.json"
}

_subscription_create() {
  local duration=${1:-7d} mode=${2:-mixed} live=${3:-false} base=${4:-} node_id=${5:-} user_id=${6:-} seconds now expires token digest profile substore_profile meta bundle
  [[ "$mode" == mixed || "$mode" == tun || "$mode" == mihomo ]] || usage_die '客户端模式必须是 mixed、tun 或 mihomo。'
  [[ "$live" == true || "$live" == false ]] || return 1
  now=$(date +%s)
  if [[ "$duration" == never && "$live" == true ]]; then expires=null
  else seconds=$(subscription_duration_seconds "$duration") || return 1; expires=$((now + seconds)); fi
  token=$(random_password 36); digest=$(printf '%s' "$token" | sha256sum | awk '{print $1}')
  mkdir -p "$SBM_SUBSCRIPTIONS"
  profile="$SBM_SUBSCRIPTIONS/$digest.profile.json"; substore_profile="$SBM_SUBSCRIPTIONS/$digest.substore.txt"; meta="$SBM_SUBSCRIPTIONS/$digest.meta.json"; bundle="$SBM_SUBSCRIPTIONS/$digest.bundle.json"
  if ! (
    if [[ -n "$user_id" ]]; then subscription_build_bundle "$SBM_SUBSCRIPTIONS/$digest.user.json" "$node_id" "$user_id" || exit 1
    elif [[ "$live" == true ]]; then subscription_refresh_live "$mode" || exit 1
    else
      subscription_build_bundle "$bundle" || exit 1
    fi
    jq -n --arg id "${digest:0:12}" --arg mode "$mode" --argjson live "$live" --argjson created "$now" --argjson expires "$expires" \
      --arg node "$node_id" --arg user "$user_id" \
      '{schema_version:1,id:$id,mode:$mode,live:$live,created_at_epoch:$created,expires_at_epoch:$expires}
       + (if $user=="" then {} else {node_id:$node,user_id:$user} end)' >"$meta.tmp" || exit 1
    chmod 0640 "$meta.tmp" && set_group_if_exists "$SBM_SERVICE_USER" "$meta.tmp" && mv -f "$meta.tmp" "$meta" || exit 1
    subscription_reconcile 1
  ); then
    rm -f "$profile" "$substore_profile" "$bundle" "$meta" "$meta.tmp" "$SBM_SUBSCRIPTIONS/$digest.user.json"
    subscription_reconcile 1 || true
    return 1
  fi
  printf '订阅 ID：%s\n有效期至 epoch：%s\n本机 URL：http://127.0.0.1:%s/sub/%s\nSub-Store URL：http://127.0.0.1:%s/sub/%s?format=substore\n' \
    "${digest:0:12}" "$expires" "$SBM_SUBSCRIPTION_PORT" "$token" "$SBM_SUBSCRIPTION_PORT" "$token"
  printf '格式参数：?format=sing-box / ?format=mihomo / ?format=substore\n'
  [[ "$live" != true ]] || printf '更新方式：动态（节点变更后自动更新，URL 不变）\n'
  [[ -z "$base" ]] || printf '远程 Sub-Store URL：%s/sub/%s?format=substore\n' "${base%/}" "$token"
  log_warn '订阅令牌只显示一次。不要直接向公网开放该端口；请使用 SSH 转发或受认证的 TLS 代理。'
}

subscription_create_cli() {
  local duration=7d mode=mixed live=false base='' positional=0 node_id='' user_id=''
  while (($#)); do
    case "$1" in
      --live) live=true; shift;;
      --user)
        [[ $# -ge 2 && "$2" == *:* ]] || usage_die '--user 格式为 NODE_ID:USER_ID'
        node_id=${2%%:*}; user_id=${2#*:}; shift 2;;
      --base-url) [[ $# -ge 2 ]] || usage_die '--base-url 缺少地址'; base=$2; shift 2;;
      --*) usage_die '用法：sb subscription create [7d|never] [mixed|tun|mihomo] [--live] [--user NODE_ID:USER_ID] [--base-url HTTPS_URL]';;
      *)
        case "$positional" in 0) duration=$1;; 1) mode=$1;; *) usage_die '订阅参数过多。';; esac
        positional=$((positional+1)); shift;;
    esac
  done
  if [[ -n "$base" ]]; then
    [[ "$base" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]{1,5})?(/[-a-zA-Z0-9._~/]*)?$ ]] || usage_die '公网入口须为已经配置好的 HTTPS 地址，不含令牌、查询参数或片段。'
  fi
  if [[ -n "$user_id" ]]; then
    state_user_exists "$node_id" "$user_id" || usage_die "用户不存在：$node_id/$user_id"
    live=true
  fi
  subscription_create "$duration" "$mode" "$live" "$base" "$node_id" "$user_id"
}
