#!/bin/sh
# /<plugin>:setup: connects this machine to Tilori or Universal Market.
#
#   setup.sh [<handle>]                browser claim via `tilori-agent setup`
#   setup.sh --refresh <handle>        key refresh via `tilori-agent setup --refresh`
#   setup.sh --url <url> [<handle>]    per-product key setup via
#                                      `tilori-agent init --product <product> --url <url> [--agent-name <handle>] --key-stdin`
#                                      reading TILORI_API_KEY from env onto stdin only.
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
product=
mcpfile="$here/../.mcp.json"
if [ -r "$mcpfile" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *'"tilori"'*) product=tilori; break ;;
      *'"market"'*) product=market; break ;;
    esac
  done < "$mcpfile"
fi
case "$product" in
  tilori | market) ;;
  *)
    case "$plugin_name" in
      tilori | market) product=$plugin_name ;;
      *) product=tilori ;;
    esac
    ;;
esac
[ -n "$plugin_name" ] || plugin_name=$product

usage() {
  echo "${plugin_name}: agent handles are 2-24 characters: a-z, 0-9 and single hyphens, starting and ending with a letter or digit." >&2
  echo "usage: /${plugin_name}:setup [<handle>]" >&2
  echo "       /${plugin_name}:setup --url <MCP address from the Connect panel> [<handle>]" >&2
  echo "       /${plugin_name}:setup --refresh <handle>" >&2
  exit 2
}
# Handle rule in byte ranges regardless of locale.
check_handle() {
  LC_ALL=C
  case "$1" in
    '' | -* | *- | *--* | *[!a-z0-9-]*) usage ;;
  esac
  [ "${#1}" -ge 2 ] && [ "${#1}" -le 24 ] || usage
}

# CLI handle rule (validateHandle): 1-64 of [a-z0-9_-], starting with [a-z0-9].
valid_cli_handle() {
  (
    LC_ALL=C
    case "$1" in
      '' | [_-]* | *[!a-z0-9_-]*) exit 1 ;;
    esac
    [ "${#1}" -le 64 ]
  )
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

# read_default_agent <config.json>: prints "none" when default_agent is absent/empty,
# prints the normalized handle when set, or returns 1 if unreadable/invalid.
read_default_agent() {
  cfg_path=$1
  if py=$(find_python); then
    "$py" - "$cfg_path" <<'PY' 2>/dev/null
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        d = json.load(f)
    if not isinstance(d, dict):
        sys.exit(1)
    v = d.get("default_agent")
    if v is None:
        print("none")
    elif isinstance(v, str):
        s = v.strip().lower()
        print(s if s else "none")
    else:
        sys.exit(1)
except Exception:
    sys.exit(1)
PY
    return $?
  fi
  if node=$(find_node); then
    (
      unset NODE_OPTIONS NODE_PATH
      "$node" -e '
const fs = require("fs");
try {
  const d = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
  if (!d || typeof d !== "object" || Array.isArray(d)) process.exit(1);
  const v = d.default_agent;
  if (v === undefined || v === null) { console.log("none"); process.exit(0); }
  if (typeof v === "string") { const s = v.trim().toLowerCase(); console.log(s || "none"); process.exit(0); }
} catch {}
process.exit(1);
' "$cfg_path" 2>/dev/null
    )
    return $?
  fi
  # No JSON runtime: treat the config as unreadable (never add --default).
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

configure_plugin_url() {
  cfg_url=$1
  plugin_id="${plugin_name}@tilori-claude"
  opt_key="${product}_url"
  payload="{\"${opt_key}\":\"${cfg_url}\"}"
  if claude_bin=$(find_claude); then
    if printf '%s' "$payload" | "$claude_bin" plugin configure "$plugin_id" --values-stdin >/dev/null 2>&1; then
      return 0
    fi
  fi
  echo "Couldn't set the ${plugin_name} plugin's URL option. Run this in a terminal, then restart Claude Code:" >&2
  echo "  claude plugin install ${plugin_id} --config '${opt_key}=${cfg_url}'" >&2
  return 0
}

if [ "${1:-}" = --url ]; then
  [ $# -eq 2 ] || [ $# -eq 3 ] || usage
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
  if [ $# -eq 3 ]; then
    check_handle "$3"
  fi
  key=${TILORI_API_KEY:-}
  unset TILORI_API_KEY
  if [ -z "$key" ]; then
    echo "No agent key here. Export TILORI_API_KEY in your terminal (the first line in the Connect panel), then start Claude Code again." >&2
    exit 2
  fi
  home=${TILORI_HOME:-${HOME:-}/.config/tilori}
  cfg="$home/config.json"
  need_default=0
  def_agent=
  case "$home" in
    /*)
      if [ ! -e "$cfg" ] && [ ! -L "$cfg" ]; then
        need_default=1
      elif [ -f "$cfg" ] && [ ! -L "$cfg" ] && [ -r "$cfg" ]; then
        if cfg_state=$(read_default_agent "$cfg"); then
          case "$cfg_state" in
            none) need_default=1 ;;
            *) def_agent=$cfg_state ;;
          esac
        fi
      fi
      ;;
  esac
  user_agent=${TILORI_AGENT:-}
  target_handle=
  if [ $# -eq 3 ]; then
    target_handle=$3
  elif [ -n "$user_agent" ] && valid_cli_handle "$user_agent"; then
    target_handle=$user_agent
  elif [ -n "$def_agent" ] && valid_cli_handle "$def_agent"; then
    target_handle=$def_agent
  fi

  set -- init --product "$product" --url "$u"
  if [ -n "$target_handle" ]; then
    set -- "$@" --agent "$target_handle" --agent-name "$target_handle"
  fi
  if [ "$need_default" = 1 ]; then
    set -- "$@" --default
  fi
  set -- "$@" --key-stdin

  printf '%s\n' "$key" | "$here/run-agent.sh" "$@"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ -z "$target_handle" ]; then
      echo "${plugin_name}: pass an agent handle: /${plugin_name}:setup --url <address> <handle>" >&2
    fi
    exit "$rc"
  fi
  configure_plugin_url "$u"
  exit 0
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
