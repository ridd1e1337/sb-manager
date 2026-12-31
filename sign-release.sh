#!/usr/bin/env bash
# Shared with xraymanager: edit this file in the sbmanager repository only, then run ./sync-shared.sh.
# Development tool. Signs what machines download (see verify_release in
# install.sh, which refuses anything else):
#
#   ./sign-release.sh          before each commit, after `git add`: write RELEASE.sha256 and RELEASE.sig from the index
#   ./sign-release.sh --check  after the commit, before the push: HEAD as GitHub will serve it passes
#
# The private key stays outside every repository; without it no machine
# accepts an update again.
set -Eeuo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
KEY=${SBM_RELEASE_KEY:-/root/.config/manager-release/signing-key.pem}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/tree"
if [[ ${1:-} == --check ]]; then
  git archive HEAD | tar -xf - -C "$TMP/tree"
  # The check machines do, from the same install.sh.
  sed -n "/^RELEASE_PUBLIC_KEY=/,/^}/p" "$TMP/tree/install.sh" >"$TMP/verify.sh"
  # shellcheck source=/dev/null
  source "$TMP/verify.sh"
  verify_release "$TMP/tree"
  echo "签名有效：$(cat "$TMP/tree/VERSION")"
  exit 0
fi
(($# == 0)) || { echo '用法：./sign-release.sh [--check]' >&2; exit 2; }
[[ -r "$KEY" ]] || { echo "没有签名私钥：$KEY" >&2; exit 1; }
git diff --quiet || { echo '有未暂存的修改，请先 git add。' >&2; exit 1; }
git archive "$(git write-tree)" | tar -xf - -C "$TMP/tree"
rm -f "$TMP/tree/RELEASE.sha256" "$TMP/tree/RELEASE.sig"
{
  printf '# sb-manager %s\n' "$(tr -d '[:space:]' <VERSION)"
  (cd "$TMP/tree" && find . -type f | sed 's|^\./||' | LC_ALL=C sort | tr '\n' '\0' | xargs -0 sha256sum)
} >RELEASE.sha256
openssl dgst -sha256 -sign "$KEY" -out RELEASE.sig RELEASE.sha256
git add RELEASE.sha256 RELEASE.sig
echo "已签名：$(cat VERSION)，$(($(wc -l <RELEASE.sha256) - 1)) 个文件"
