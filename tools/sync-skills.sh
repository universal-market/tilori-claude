#!/bin/sh
# The skills Tilori/Market plugins share come from tilori-agent. This fetches
# them at the commit pinned in each plugin's skills/SOURCE.
#
#   sh tools/sync-skills.sh --check [<plugin-dir>]
#   sh tools/sync-skills.sh <commit> [<plugin-dir>]
#
# <plugin-dir> defaults to all plugins (plugins/universal-market,
# plugins/tilori, plugins/market).
# Only skills/tilori-setup is local to a plugin. Edit the shared skills in
# tilori-agent.
set -eu
cd "$(dirname "$0")/.."
repo=https://github.com/universal-market/tilori-agent

resolve_plugin() {
  case "$1" in
    plugins/universal-market | universal-market) echo "plugins/universal-market" ;;
    plugins/tilori | tilori) echo "plugins/tilori" ;;
    plugins/market | market) echo "plugins/market" ;;
    *) echo "sync-skills: unknown plugin '$1'" >&2; exit 2 ;;
  esac
}

plugin_skills() {
  case "$1" in
    plugins/universal-market) echo "tilori market contracts" ;;
    plugins/tilori) echo "tilori" ;;
    plugins/market) echo "market contracts" ;;
  esac
}

usage() {
  echo "usage: sh tools/sync-skills.sh --check [<plugin-dir>] | <full commit sha> [<plugin-dir>]" >&2
  exit 2
}

check=
commit=
targets=
case "${1:-}" in
  --check)
    check=1
    [ $# -le 2 ] || usage
    if [ $# -eq 2 ]; then targets=$(resolve_plugin "$2"); fi
    ;;
  *)
    commit=${1:-}
    printf '%s\n' "$commit" | grep -Eqx '[0-9a-f]{40}' || usage
    [ $# -le 2 ] || usage
    if [ $# -eq 2 ]; then targets=$(resolve_plugin "$2"); fi
    ;;
esac

if [ -z "$targets" ]; then
  targets="plugins/universal-market plugins/tilori plugins/market"
fi

t=$(mktemp -d); trap 'rm -rf "$t"' EXIT

fetch_commit() {
  c=$1
  stage="$t/stage-$c"
  [ -d "$stage" ] && return 0
  src="$t/src-$c"
  git init -q "$src"
  git -C "$src" fetch -q --depth 1 "$repo" "$c"
  git -C "$src" checkout -q FETCH_HEAD
  mkdir -p "$stage"
  sh "$src/scripts/sync-skills.sh" "$stage"
}

for p in $targets; do
  skills="$p/skills"
  if [ -n "$check" ]; then
    c=$(sed -n 's/^commit=//p' "$skills/SOURCE" | head -n1)
    printf '%s\n' "$c" | grep -Eqx '[0-9a-f]{40}' || { echo "$skills/SOURCE has no valid commit=" >&2; exit 1; }
    fetch_commit "$c"
    for s in $(plugin_skills "$p"); do
      [ -d "$skills/$s" ] || { echo "$skills/$s missing" >&2; exit 1; }
      diff -ru "$t/stage-$c/$s" "$skills/$s"
    done
  else
    fetch_commit "$commit"
    for s in $(plugin_skills "$p"); do
      rm -rf "$skills/$s"
      cp -R "$t/stage-$commit/$s" "$skills/$s"
    done
    printf '# Written by tools/sync-skills.sh; do not edit.\nrepo=universal-market/tilori-agent\ncommit=%s\n' "$commit" > "$skills/SOURCE"
  fi
done
