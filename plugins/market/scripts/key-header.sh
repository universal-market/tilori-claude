#!/bin/sh
# The no-runtime path of the MCP headersHelper: releases the agent key with
# only sh and base utilities when the home uses a single shared key and
# headers.allow, so the MCP server connects without Bun, Node or a binary.
#
# When the home uses per-product config ("products" in config.json, or
# agents/tilori or agents/market directories), this exits 1 so headers.sh
# asks tilori-agent (`headers` / headersForEndpoint) instead.
#
# No external command runs before `cd /` and the fixed PATH, so a project
# directory can't supply its own `find` or `id`.
set -u
PATH=/usr/bin:/bin
export PATH
cd / || exit 1

case "${HOME:-}" in /?*) ;; *) exit 1 ;; esac
home="$HOME/.config/tilori"
case "${TILORI_HOME:-}" in "" | "$home" | "$home/") ;; *) exit 1 ;; esac

asked=${CLAUDE_CODE_MCP_SERVER_URL:-}
case "$asked" in https://?* | http://?*) ;; *) exit 1 ;; esac
case "$asked" in *[[:space:]]*) exit 1 ;; esac

uid=$(id -u) || exit 1
case "$uid" in "" | *[!0-9]*) exit 1 ;; esac

# private <path> d|f: a directory at 0700 or a regular file at 0600, owned by
# this user, not a symlink.
private() {
  [ -L "$1" ] && return 1
  if [ "$2" = d ]; then
    [ -d "$1" ] || return 1
    mode=700
  else
    [ -f "$1" ] || return 1
    mode=600
  fi
  [ -n "$(find "$1" -prune -user "$uid" -perm "$mode" -print 2>/dev/null)" ]
}

allow="$home/headers.allow"
config="$home/config.json"
private "$home" d || exit 1
private "$home/agents" d || exit 1
private "$allow" f || exit 1
private "$config" f || exit 1
[ -z "$(find "$config" -prune -newer "$allow" -print 2>/dev/null)" ] || exit 1

# Per-product keys and configs are decided by tilori-agent headers (headersForEndpoint).
[ -e "$home/agents/tilori" ] || [ -e "$home/agents/market" ] && exit 1
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    *'"products"'*) exit 1 ;;
  esac
done <"$config"

agent=${TILORI_AGENT:-}
if [ -z "$agent" ]; then
  while IFS=' ' read -r a b rest; do
    if [ "$a" = default ] && [ -z "$rest" ]; then
      case "$b" in *:*) ;; *) agent=$b ;; esac
    fi
  done <"$allow"
fi
case "$agent" in "" | [_-]* | *[!a-z0-9_-]*) exit 1 ;; esac
[ "${#agent}" -le 64 ] || exit 1

found=
while IFS=' ' read -r a u rest; do
  if [ "$a" = "$agent" ] && [ "$u" = "$asked" ] && [ -z "$rest" ]; then found=1; fi
done <"$allow"
[ -n "$found" ] || exit 1

keyfile="$home/agents/$agent.key"
private "$keyfile" f || exit 1
key=
IFS= read -r key <"$keyfile"
case "$key" in "" | *[!A-Za-z0-9._~+/=-]*) exit 1 ;; esac
size=$(wc -c <"$keyfile") || exit 1
[ "$((size + 0))" -eq "$((${#key} + 1))" ] || exit 1

printf '{"Authorization":"Bearer %s"}\n' "$key"
