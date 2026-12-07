#!/usr/bin/env bash
# Development tool, not used on managed machines.
#
# The files named in shared-files.txt do not depend on the proxy core. They are
# written once, here, and the xray-manager checkout receives a generated copy
# in which only the product names are replaced (sb-manager -> xray-manager, the
# command sb -> xm). Never edit those copies by hand.
#
#   ./sync-shared.sh           write the copies into ../xraymanager
#   ./sync-shared.sh --check   only report copies that differ (exit 1 if any)
#
# The other checkout is ../xraymanager, or the directory in SBM_XM_CHECKOUT.
set -Eeuo pipefail

SRC=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DST=${SBM_XM_CHECKOUT:-$SRC/../xraymanager}
LIST="$SRC/shared-files.txt"
MODE=write
case "${1:-}" in
  '') ;;
  --check) MODE=check ;;
  *) echo '用法：./sync-shared.sh [--check]' >&2; exit 2 ;;
esac

# An installed copy of this tree sits beside an installed xray-manager; only
# two source checkouts may be synchronised.
[[ -e "$SRC/.git" ]] || { echo '只能在 sbmanager 的源码检出目录里运行。' >&2; exit 1; }
[[ -e "$DST/.git" && -f "$DST/xm" ]] || { echo "没有找到 xraymanager 的源码检出目录：$DST" >&2; exit 1; }
DST=$(cd -- "$DST" && pwd)

rename_product() { LC_ALL=C sed -E 's/sb-manager/xray-manager/g; s/\bsb\b/xm/g' "$1"; }

changed=0
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
while IFS= read -r file; do
  [[ -n "$file" && "$file" != \#* ]] || continue
  [[ -f "$SRC/$file" ]] || { echo "shared-files.txt 里的文件不存在：$file" >&2; exit 1; }
  rename_product "$SRC/$file" >"$tmp"
  if [[ -f "$DST/$file" ]] && cmp -s "$tmp" "$DST/$file"; then continue; fi
  changed=$((changed + 1))
  if [[ "$MODE" == check ]]; then
    echo "不一致：$file"
    continue
  fi
  if [[ -f "$DST/$file" ]]; then
    cat "$tmp" >"$DST/$file" # keeps the mode recorded in that repository
  else
    mkdir -p "$(dirname "$DST/$file")"
    cp "$tmp" "$DST/$file"
    chmod --reference="$SRC/$file" "$DST/$file"
  fi
  echo "已同步：$file"
done <"$LIST"

if [[ "$MODE" == check ]]; then
  if (( changed > 0 )); then
    echo "共 $changed 个共用文件与 xraymanager 不一致；在 sbmanager 里修改后运行 ./sync-shared.sh。" >&2
    exit 1
  fi
  echo '共用文件一致。'
elif (( changed == 0 )); then
  echo '共用文件已经一致，没有改动。'
else
  echo "已写入 $changed 个文件到 $DST；记得在那边也提升版本并提交。"
fi
