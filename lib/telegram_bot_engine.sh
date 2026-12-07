#!/usr/bin/env bash
# shellcheck shell=bash
# Core-specific part of telegram_bot.sh (which loads this file); what is shared with
# xray-manager is in telegram_bot.sh.

telegram_bot_help() {
  cat <<'EOF'
sb-manager 机器人命令：
/status 服务器与服务状态
/nodes 节点列表
/users [节点] 用户状态与到期时间
/enable 节点 用户 · /disable 节点 用户
/renew 节点 用户 天数
/sub 节点 用户 [mixed|tun|mihomo] 生成该用户动态订阅
已绑定 Telegram 的用户私聊机器人可用：/me 状态与到期 · /link 分享链接
EOF
}

# Map a command line to an argv for sb; prints NUL-separated argv.
telegram_bot_argv() {
  local text=$1 cmd arg id='^[a-z0-9][a-z0-9._-]{0,47}$'
  local -a w=()
  read -r -a w <<<"${text//$'\r'/}"
  ((${#w[@]} > 0)) || return 1
  cmd=${w[0]%%@*}
  for arg in "${w[@]:1}"; do [[ "$arg" =~ ^[A-Za-z0-9._:-]{1,64}$ ]] || return 1; done
  case "$cmd:${#w[@]}" in
    /status:1) printf '%s\0' status;;
    /nodes:1) printf '%s\0' node list;;
    /users:1) printf '%s\0' user stats;;
    /users:2) [[ ${w[1]} =~ $id ]] || return 1; printf '%s\0' user stats "${w[1]}";;
    /enable:3|/disable:3)
      [[ ${w[1]} =~ $id && ${w[2]} =~ $id ]] || return 1
      printf '%s\0' user "${cmd#/}" "${w[1]}" "${w[2]}";;
    /renew:4)
      [[ ${w[1]} =~ $id && ${w[2]} =~ $id && ${w[3]} =~ ^[1-9][0-9]{0,3}$ ]] || return 1
      printf '%s\0' user limit "${w[1]}" "${w[2]}" --days "${w[3]}";;
    /sub:3|/sub:4)
      [[ ${w[1]} =~ $id && ${w[2]} =~ $id ]] || return 1
      local mode=${w[3]:-mixed}
      case "$mode" in mixed|tun|mihomo) ;; *) return 1;; esac
      printf '%s\0' subscription create never "$mode" --live --user "${w[1]}:${w[2]}";;
    *) return 1;;
  esac
}

# Self-service for users bound with `sb user tg NODE USER TG_ID`: only in a
# private chat, only /me and /link, only for the sender's own users.
telegram_bot_user_handle() {
  local token=$1 chat=$2 from=$3 text=$4 rows reply='' key uri
  rows=$(jq -c --argjson f "$from" '[.nodes[]? | .id as $n | .users[] | select(.tg_id==$f) | {node:$n,user:.id}]' "$SBM_STATE")
  [[ "$rows" != '[]' ]] || return 1
  case "${text%%[ @]*}" in
    /start|/help) telegram_bot_reply "$token" "$chat" '可用命令：/me 状态与到期 · /link 分享链接'; return 0;;
    /me)
      reply=$(user_stats_json | jq -r --argjson mine "$rows" '
        .[] | . as $u | select(any($mine[]; .node==$u.node and .user==$u.user)) |
        "\(.node)/\(.user)：\(if .limits.suspended!=null then "已到期暂停" elif .enabled then "正常" else "已停用" end)\n"
        + "到期：\(if .limits.expires_at then (.limits.expires_at|todateiso8601) else "永久" end)"')
      telegram_bot_reply "$token" "$chat" "${reply:-暂无数据}"; return 0;;
    /link)
      while IFS= read -r key; do
        uri=$(node_share_uri "${key%%/*}" "${key#*/}" 2>/dev/null) && reply+="$key"$'\n'"$uri"$'\n\n'
      done < <(jq -r '.[] | "\(.node)/\(.user)"' <<<"$rows")
      telegram_bot_reply "$token" "$chat" "${reply:-没有可用的分享链接。}"; return 0;;
  esac
  telegram_bot_reply "$token" "$chat" '可用命令：/me 状态与到期 · /link 分享链接'
}
