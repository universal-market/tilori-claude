#!/bin/sh
# /universal-market:setup [<handle>] (UNI-771): signs this machine in to Tilori and
# Universal Market through `tilori-agent setup` (tilori-agent#92).
#
# setup registers the agent, prints the claim link and returns at once; the
# plugin's monitor (`watch --notify-lines`) then waits for the owner's
# approval in the browser, stores the key with init's private writer and
# says "You're live as …". The key never reaches this session: setup prints
# only the link, and nothing here reads ~/.config/tilori.
#
# The handle is checked here against Tilori's rule (2-24 of a-z, 0-9 and
# single hyphens, starting and ending with a letter or digit) before
# anything runs, and passed on as one argv entry, never through a shell
# string; the CLI checks it again. With no handle, setup names the agent
# from the account. Exits 2 with a usage line on anything else.
#
# /universal-market:setup --url <tilori-mcp-url> (UNI-818): connects this machine to
# another deployment, such as a workspace, with the agent key the user
# exported as TILORI_API_KEY in the terminal that started Claude Code. The
# key goes to `tilori-agent connect` on stdin only (never argv), and the
# variable is removed from the CLI's environment. The address is one argv
# entry of URL characters only; the CLI checks it fully (HTTPS, or HTTP for
# loopback). Never --replace: switching a home that's set up for another
# deployment is for the terminal only, and connect says how.
#
# /universal-market:setup --refresh <handle> (UNI-939): asks the owner for a
# new key for an agent already set up here (key refresh, UNI-937/938), for a
# key made before a permission the agent now needs. The handle is checked as
# above; `tilori-agent setup <handle> --refresh` prints the approval link,
# waits for the approval and switches keys. It never prints a key.
set -u
case "$0" in
  /*) self=$0 ;;
  *) self="${PWD:-}/$0" ;;
esac
case "$self" in
  /*) ;;
  *) echo "tilori: cannot resolve the script path ($0)" >&2; exit 127 ;;
esac
# Nothing runs from the project directory (see run-agent.sh).
cd / || exit 127
here=${self%/*}

plugin_name=
manifest="$here/../.claude-plugin/plugin.json"
if [ -r "$manifest" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *'"name"'*)
        v=${line#*'"name"'}; v=${v#*'"'}; v=${v%%'"'*}
        case "$v" in '' | *[!A-Za-z0-9_-]*) ;; *) plugin_name=$v ;; esac
        break
        ;;
    esac
  done < "$manifest"
fi
[ -n "$plugin_name" ] || plugin_name=universal-market

usage() {
  echo "tilori: agent handles are 2-24 characters: a-z, 0-9 and single hyphens, starting and ending with a letter or digit." >&2
  echo "usage: /universal-market:setup [<handle>]" >&2
  echo "       /universal-market:setup --url <Tilori MCP address from the Connect panel>" >&2
  echo "       /universal-market:setup --refresh <handle>" >&2
  exit 2
}
# Tilori's handle rule, in byte ranges whatever the user's locale (a-z must
# not match capitals or accented letters); exits through usage otherwise.
check_handle() {
  LC_ALL=C
  case "$1" in
    '' | -* | *- | *--* | *[!a-z0-9-]*) usage ;;
  esac
  [ "${#1}" -ge 2 ] && [ "${#1}" -le 24 ] || usage
}

find_python() {
  if [ -x /usr/bin/python3 ] && [ ! -d /usr/bin/python3 ]; then
    echo /usr/bin/python3
    return 0
  fi
  old_ifs=$IFS; IFS=:
  for d in $PATH; do
    case "$d" in
      /*) if [ -x "$d/python3" ] && [ ! -d "$d/python3" ]; then IFS=$old_ifs; echo "$d/python3"; return 0; fi ;;
    esac
  done
  IFS=$old_ifs
  return 1
}

find_node() {
  old_ifs=$IFS; IFS=:
  for d in $PATH; do
    case "$d" in
      /*) if [ -x "$d/node" ] && [ ! -d "$d/node" ]; then IFS=$old_ifs; echo "$d/node"; return 0; fi ;;
    esac
  done
  IFS=$old_ifs
  return 1
}

find_claude() {
  old_ifs=$IFS; IFS=:
  for d in $PATH; do
    case "$d" in
      /*) if [ -x "$d/claude" ] && [ ! -d "$d/claude" ]; then IFS=$old_ifs; echo "$d/claude"; return 0; fi ;;
    esac
  done
  IFS=$old_ifs
  return 1
}

# option_origin <url>: validates the tilori_url plugin option and prints its
# scheme://host[:port] origin on stdout using shell builtins only. Refuses
# non-http(s) values or characters outside the URL allowed set (exit 2).
option_origin() {
  u=$1
  LC_ALL=C
  case "$u" in
    https://?* | http://?*) ;;
    *)
      echo "${plugin_name}: invalid tilori_url option; expected an http(s) URL." >&2
      exit 2
      ;;
  esac
  case "$u" in
    *[!A-Za-z0-9.:/_~%-]*)
      echo "${plugin_name}: invalid tilori_url option; URL contains disallowed characters." >&2
      exit 2
      ;;
  esac
  if [ "${#u}" -gt 2048 ]; then
    echo "${plugin_name}: invalid tilori_url option; URL is too long." >&2
    exit 2
  fi
  scheme=${u%%://*}
  rest=${u#*://}
  authority=${rest%%/*}
  case "$authority" in
    *:*)
      host=${authority%%:*}
      port=${authority#*:}
      case "$port" in
        '' | *[!0-9]*)
          echo "${plugin_name}: invalid tilori_url option; invalid port." >&2
          exit 2
          ;;
      esac
      ;;
    *)
      host=$authority
      ;;
  esac
  case "$host" in
    '' | .* | *. | *..* | -* | *- | *[!A-Za-z0-9._-]*)
      echo "${plugin_name}: invalid tilori_url option; invalid host." >&2
      exit 2
      ;;
  esac
  printf '%s://%s\n' "$scheme" "$authority"
}

# Read tilori_url via `claude plugin configure <id> --json` (Claude Code exports
# plugin options only to hooks, never to Bash tool commands). Only prints a
# non-empty value that differs from schema.tilori_url.default; no config.json
# check here because tilori-agent leaves a config.json naming another server
# untouched and says so, and tilori_url normally mirrors config.json (sync-plugin).
read_tilori_url_option() {
  claude_bin=$(find_claude) || return 0
  plugin_id="${plugin_name}@tilori-claude"
  raw=$(cd / && "$claude_bin" plugin configure "$plugin_id" --json </dev/null 2>/dev/null) || return 0
  [ -n "$raw" ] || return 0
  if py=$(find_python); then
    printf '%s\n' "$raw" | "$py" -c '
import json, sys
try:
    d = json.load(sys.stdin)
    if not isinstance(d, dict):
        sys.exit(0)
    inputs = d.get("inputs")
    schema = d.get("schema")
    val = inputs.get("tilori_url") if isinstance(inputs, dict) else None
    entry = schema.get("tilori_url") if isinstance(schema, dict) else None
    default = entry.get("default") if isinstance(entry, dict) else None
    if isinstance(val, str) and val and val != default:
        print(val)
except Exception:
    pass
' 2>/dev/null
    return 0
  fi
  if node=$(find_node); then
    printf '%s\n' "$raw" | (
      unset NODE_OPTIONS NODE_PATH
      "$node" -e '
const fs = require("fs");
try {
  const d = JSON.parse(fs.readFileSync(0, "utf8"));
  if (!d || typeof d !== "object" || Array.isArray(d)) process.exit(0);
  const val = d.inputs && typeof d.inputs === "object" && !Array.isArray(d.inputs) ? d.inputs.tilori_url : undefined;
  const entry = d.schema && typeof d.schema === "object" && !Array.isArray(d.schema) ? d.schema.tilori_url : undefined;
  const def = entry && typeof entry === "object" && !Array.isArray(entry) ? entry.default : undefined;
  if (typeof val === "string" && val.length > 0 && val !== def) console.log(val);
} catch {}
' 2>/dev/null
    )
    return 0
  fi
  return 0
}

if [ "${1:-}" = --url ]; then
  [ $# -eq 2 ] || usage
  u=$2
  LC_ALL=C
  case "$u" in
    https://?* | http://?*) ;;
    *) usage ;;
  esac
  case "$u" in
    *[!A-Za-z0-9.:/_~%-]*) usage ;;
  esac
  [ "${#u}" -le 2048 ] || usage
  key=${TILORI_API_KEY:-}
  unset TILORI_API_KEY
  if [ -z "$key" ]; then
    echo "No agent key here. Export TILORI_API_KEY in your terminal (the first line in the Connect panel), then start Claude Code again." >&2
    exit 2
  fi
  printf '%s\n' "$key" | "$here/run-agent.sh" connect --url "$u"
  exit $?
fi

if [ "${1:-}" = --refresh ]; then
  [ $# -eq 2 ] || usage
  check_handle "$2"
  exec "$here/run-agent.sh" setup "$2" --refresh
fi

[ $# -le 1 ] || usage
if [ $# -eq 1 ]; then
  check_handle "$1"
fi
opt_url=$(read_tilori_url_option)
opt_origin=
if [ -n "$opt_url" ]; then
  opt_origin=$(option_origin "$opt_url") || exit $?
fi
if [ $# -eq 0 ]; then
  if [ -n "$opt_origin" ]; then
    exec "$here/run-agent.sh" setup --url-origin "$opt_origin"
  fi
  exec "$here/run-agent.sh" setup
fi
if [ -n "$opt_origin" ]; then
  exec "$here/run-agent.sh" setup "$1" --url-origin "$opt_origin"
fi
exec "$here/run-agent.sh" setup "$1"
