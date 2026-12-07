#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# shellcheck shell=bash

# The functions and settings that depend on the proxy core are kept apart, in
# a file each repository writes for itself.
# shellcheck source=/dev/null
source "${BASH_SOURCE[0]%.sh}_engine.sh"

# Return the user-supplied sing-box extension for a node.  The extension is
# intentionally kept as JSON so new sing-box fields can be used before the
# manager has a dedicated flag for them.
singbox_node_override() {
  local node=$1 direction=$2
  jq -c --arg direction "$direction" '
    if ((.singbox // {}) | type) == "object"
       and ((.singbox[$direction] // {}) | type) == "object"
    then (.singbox[$direction] // {})
    else {}
    end
  ' <<<"$node"
}

# Apply an extension to a generated sing-box object.  ShadowTLS and other
# compound protocols render an array; by default the extension targets the
# primary object.  An optional `by_tag` map targets individual array members,
# which makes nested protocols fully extensible as well.
singbox_apply_override() {
  local rendered=$1 override=$2
  jq --argjson override "$override" '
    def safe_extension:
      del(.type, .tag, .listen, .listen_port, .server, .server_port,
          .users, .password, .uuid, .psk);
    if ($override | type) != "object" or ($override | length) == 0 then .
    elif type == "array" then
      . as $items
      | ($override.by_tag // {}) as $by_tag
      | ($override | del(.by_tag) | safe_extension) as $default
      | [ range(0; ($items | length)) as $i
          | $items[$i] as $item
          | if (($by_tag | type) == "object" and (($by_tag[$item.tag // ""] // null) | type == "object"))
            then $item * ($by_tag[$item.tag] | safe_extension)
            elif $i == 0 then $item * $default
            else $item
            end
        ]
    else . * ($override | del(.by_tag) | safe_extension)
    end
  ' <<<"$rendered"
}

apply_candidate_state() (
  local candidate=$1 reason=${2:-change} tmp_config
  website_mux_sync_routes "$candidate" || return 1
  tmp_config=$(mktemp "$SBM_RUN/config.candidate.XXXXXX") || return 1
  trap 'rm -f -- "$tmp_config"' EXIT
  runtime_render_candidates "$candidate" "$tmp_config" || return 1
  state_install_candidate "$candidate" "$tmp_config" "$reason" || return 1
  log_ok '配置已应用。'
)

render_current_config() (
  local tmp backup retain=0 restored=1
  tmp=$(mktemp "$SBM_RUN/config.current.XXXXXX") || return 1
  backup=$(mktemp -d "$SBM_BACKUPS/config-current.XXXXXX") || { rm -f "$tmp"; return 1; }
  trap 'rm -f -- "$tmp"; (( retain )) || rm -rf -- "$backup"' EXIT
  printf '%s\n' "$$" >"$backup/.operation-pid" || return 1
  runtime_render_candidates "$SBM_STATE" "$tmp" || return 1
  [[ ! -f "$SBM_CONFIG" ]] || cp -a "$SBM_CONFIG" "$backup/config" || return 1
  if ! { safe_install_file "$tmp" "$SBM_CONFIG" 0640 && set_group_if_exists "$SBM_SERVICE_USER" "$SBM_CONFIG"; }; then
    if [[ -f "$backup/config" ]]; then cp -a "$backup/config" "$SBM_CONFIG" || restored=0
    else rm -f "$SBM_CONFIG" || restored=0; fi
    if (( ! restored )); then
      retain=1; touch "$backup/.recovery-pending"
      log_error "配置恢复未完成，临时记录最多保留 23 小时：$backup"
    fi
    return 1
  fi
)
