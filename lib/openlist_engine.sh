#!/usr/bin/env bash
# shellcheck shell=bash
# Core-specific part of openlist.sh (which loads this file); what is shared with
# xray-manager is in openlist.sh.

openlist_forget_site() (
  local domain=$1 candidate
  candidate=$(state_candidate) || return 1
  trap 'rm -f -- "$candidate"' EXIT
  jq --arg domain "$domain" '.openlist.sites |= map(select(.domain!=$domain))' "$SBM_STATE" >"$candidate" || return 1
  state_validate "$candidate" && state_update_timestamp "$candidate" || return 1
  safe_install_file "$candidate" "$SBM_STATE" 0600
)
