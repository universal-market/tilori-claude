#!/bin/sh
# The skills every Tilori plugin shares come from tilori-agent. This fetches
# them at the commit pinned in plugins/universal-market/skills/SOURCE.
#
#   sh tools/sync-skills.sh --check     # exit 1 if a shared skill was changed here
#   sh tools/sync-skills.sh <commit>    # move to that tilori-agent commit
#
# Only skills/tilori-setup is this plugin's own. Edit the others in
# tilori-agent. The pin is separate from vendor/SOURCE: skills change more often
# than the bundled CLI, and moving one must not force a new release of the other.
set -eu
cd "$(dirname "$0")/.."
skills=plugins/universal-market/skills
repo=https://github.com/universal-market/tilori-agent
case "${1:-}" in
  --check) check=--check; commit=$(sed -n 's/^commit=//p' "$skills/SOURCE") ;;
  *) check=; commit=${1:-} ;;
esac
printf '%s\n' "$commit" | grep -Eqx '[0-9a-f]{40}' || { echo "usage: sh tools/sync-skills.sh --check | <full commit sha>" >&2; exit 2; }

t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
git init -q "$t"
git -C "$t" fetch -q --depth 1 "$repo" "$commit"
git -C "$t" checkout -q FETCH_HEAD
sh "$t/scripts/sync-skills.sh" ${check:+"$check"} "$skills"
[ -n "$check" ] || printf '# Written by tools/sync-skills.sh; do not edit.\nrepo=universal-market/tilori-agent\ncommit=%s\n' "$commit" > "$skills/SOURCE"
