#!/bin/sh
# Keeps plugins/tilori/scripts and plugins/market/scripts identical.
#
#   sh tools/sync-scripts.sh --check          # exit 1 if they differ
#   sh tools/sync-scripts.sh [tilori|market]  # copy from one plugin to the other (default: tilori)
set -eu
cd "$(dirname "$0")/.."

A=plugins/tilori/scripts
B=plugins/market/scripts

case "${1:-tilori}" in
  --check)
    [ $# -eq 1 ] || { echo "usage: sh tools/sync-scripts.sh --check | [tilori|market]" >&2; exit 2; }
    [ -d "$A" ] && [ -d "$B" ] || { echo "sync-scripts: missing $A or $B" >&2; exit 1; }
    list_a=$(cd "$A" && printf '%s\n' * | LC_ALL=C sort)
    list_b=$(cd "$B" && printf '%s\n' * | LC_ALL=C sort)
    if [ "$list_a" != "$list_b" ]; then
      echo "sync-scripts: script file lists differ between $A and $B" >&2
      exit 1
    fi
    for f in "$A"/*; do
      name=${f##*/}
      [ -f "$f" ] && [ -f "$B/$name" ] || { echo "sync-scripts: $name is not a regular file in both" >&2; exit 1; }
      cmp -s "$f" "$B/$name" || { echo "sync-scripts: $A/$name differs from $B/$name" >&2; exit 1; }
      if [ -x "$f" ] && [ ! -x "$B/$name" ] || [ ! -x "$f" ] && [ -x "$B/$name" ]; then
        echo "sync-scripts: executable bit differs on $name" >&2
        exit 1
      fi
    done
    ;;
  tilori | market)
    [ $# -le 1 ] || { echo "usage: sh tools/sync-scripts.sh --check | [tilori|market]" >&2; exit 2; }
    src_name=${1:-tilori}
    if [ "$src_name" = tilori ]; then dst_name=market; else dst_name=tilori; fi
    src="plugins/$src_name/scripts"
    dst="plugins/$dst_name/scripts"
    mkdir -p "$dst"
    for f in "$dst"/*.sh; do
      [ -e "$f" ] || continue
      name=${f##*/}
      [ -e "$src/$name" ] || rm -f "$f"
    done
    for f in "$src"/*.sh; do
      [ -f "$f" ] || continue
      cp -p "$f" "$dst/${f##*/}"
    done
    echo "sync-scripts: copied $src/*.sh -> $dst/"
    ;;
  *)
    echo "usage: sh tools/sync-scripts.sh --check | [tilori|market]" >&2
    exit 2
    ;;
esac
