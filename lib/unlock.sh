#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# Which AI and streaming services answer this machine's own IPv4 address.
# Each check prints: state region note. state: yes | part | no | fail (no answer, or one that is not understood).

_unlock_get() {
  curl -4 -sL --proto '=https' --max-time 15 --max-filesize 8000000 --compressed -H 'Accept-Language: en' \
    -A 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36' "$@" 2>/dev/null
}
_unlock_pick() { grep -oE "$1" | head -n 1 | grep -oE '[A-Z]{2,3}"$' | tr -d '"'; }

_unlock_openai() {
  local web app region
  web=$(_unlock_get https://api.openai.com/compliance/cookie_requirements) || true
  app=$(_unlock_get https://ios.chat.openai.com/) || true
  region=$(_unlock_get https://chatgpt.com/cdn-cgi/trace | sed -n 's/^loc=//p') || true
  [[ -n "$web" ]] || { printf 'fail - -'; return; }
  if [[ "$web" == *unsupported_country* ]]; then printf 'no %s -' "${region:--}"
  elif [[ "$app" == *VPN* || "$app" == *unsupported_country* ]]; then printf 'part %s 仅网页' "${region:--}"
  else printf 'yes %s -' "${region:--}"; fi
}
_unlock_claude() {
  local url
  url=$(_unlock_get -o /dev/null -w '%{url_effective}' https://claude.ai/) || true
  case "$url" in *unavailable-in-region*) printf 'no - -';; https://claude.ai/*) printf 'yes - -';; *) printf 'fail - -';; esac
}
_unlock_gemini() {
  local region
  region=$(_unlock_get https://gemini.google.com/app | _unlock_pick ',2,1,200,"[A-Z]{3}"') || true
  case "$region" in
    '') printf 'fail - -';;
    HKG|CHN|MAC|RUS|BLR|IRN|PRK|CUB|SYR) printf 'no %s -' "$region";;
    *) printf 'yes %s -' "$region";;
  esac
}
_unlock_netflix() {
  # Two licensed titles; a machine that only gets Netflix's own productions sees "Oh no!" for both.
  local a b region
  a=$(_unlock_get https://www.netflix.com/title/81280792) || true
  b=$(_unlock_get https://www.netflix.com/title/70143836) || true
  region=$(grep -oE '"requestCountry":\{[^}]*"id":"[A-Z]{2}"' <<<"$a" | head -n 1 | grep -oE '[A-Z]{2}"$' | tr -d '"') || true
  if [[ -z "$a" || -z "$b" ]]; then printf 'fail - -'
  elif [[ -z "$region" ]]; then printf 'no - -'
  elif [[ "$a" == *'Oh no!'* && "$b" == *'Oh no!'* ]]; then printf 'part %s 仅自制剧' "$region"
  else printf 'yes %s -' "$region"; fi
}
_unlock_youtube() {
  local page region
  page=$(_unlock_get https://www.youtube.com/premium) || true
  region=$(_unlock_pick '"INNERTUBE_CONTEXT_GL":"[A-Z]{2}"' <<<"$page") || true
  if [[ -z "$page" ]]; then printf 'fail - -'
  elif [[ "$page" == *www.google.cn* ]]; then printf 'no CN -'
  elif grep -qi 'Premium is not available in your country' <<<"$page"; then printf 'no %s -' "${region:--}"
  elif grep -qi 'ad-free' <<<"$page"; then printf 'yes %s -' "${region:--}"
  else printf 'fail - -'; fi
}
_unlock_tiktok() {
  local url
  url=$(_unlock_get -o /dev/null -w '%{url_effective}' https://www.tiktok.com/explore) || true
  case "$url" in https://www.tiktok.com/explore*) printf 'yes - -';; https://www.tiktok.com/*) printf 'no - -';; *) printf 'fail - -';; esac
}

unlock_cli() {
  local json=0 id dir state region note rows='[]'
  local -a ids=(openai claude gemini netflix youtube tiktok)
  local -A label=([openai]=ChatGPT [claude]=Claude [gemini]=Gemini [netflix]=Netflix [youtube]='YouTube Premium' [tiktok]=TikTok)
  while (($#)); do
    case "$1" in --json) json=1; shift;; *) usage_die '用法：sb unlock [--json]';; esac
  done
  require_command curl; require_command jq
  dir=$(mktemp -d) || return 1
  [[ $json == 1 ]] || log_info '正在检测这台机器能用哪些服务，约 10-30 秒…'
  for id in "${ids[@]}"; do ("_unlock_$id" >"$dir/$id" 2>/dev/null || true) & done
  wait
  for id in "${ids[@]}"; do
    state=fail region=- note=-
    read -r state region note <"$dir/$id" || true
    rows=$(jq -c --arg id "$id" --arg title "${label[$id]}" --arg s "${state:-fail}" --arg r "${region:--}" --arg n "${note:--}" \
      '. + [{id:$id,name:$title,state:$s,region:(if $r=="-" then "" else $r end),note:(if $n=="-" then "" else $n end)}]' <<<"$rows")
  done
  rm -rf -- "$dir"
  if [[ $json == 1 ]]; then jq -c --arg at "$(now_iso)" '{checked_at:$at,services:.}' <<<"$rows"; return 0; fi
  jq -r '.[]|"  \(.name)：\({yes:"可用",part:"部分可用",no:"不可用",fail:"没测出来"}[.state])"
    + (if .region!="" then "（\(.region)）" else "" end) + (if .note!="" then " \(.note)" else "" end)' <<<"$rows"
}
