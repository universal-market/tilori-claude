#!/bin/sh
# SessionStart hook: gives the session its Tilori/Market settings via
# `tilori-agent policy --hook --plugin <name>`, refreshes the stable launcher in
# $CLAUDE_PLUGIN_DATA, and (for the Tilori plugin) warns once if an existing
# home still uses Market without the `market` plugin installed.
set -u
tilori_project_cwd=${PWD:-}
# ${0%/*}, not dirname: no external command runs from the project directory.
case "$0" in
  /*) self=$0 ;;
  *) self="${PWD:-}/$0" ;;
esac
case "$self" in
  /*) here=$(cd "${self%/*}" && pwd -P) || here=${self%/*} ;;
  *) case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac ;;
esac
"$here/write-launcher.sh" >/dev/null 2>&1 || :
. "$here/installed.sh"

# Derive plugin name using shell builtins only.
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
[ -n "$plugin_name" ] || plugin_name=tilori

# Only one plugin injects SessionStart policy per session:
#   market skips when tilori or universal-market is installed;
#   tilori skips when universal-market is installed.
case "$plugin_name" in
  market)
    plugins_installed universal-market tilori && exit 0
    ;;
  tilori)
    plugins_installed universal-market && exit 0
    ;;
esac

# Old tilori 0.1.55 home check: only in the `tilori` plugin.
# Checks read-only if the home uses Market (`market_url` or `products.market`)
# and `market` is not in Claude Code's installed_plugins.json, and emits a
# one-time notice using a marker in $CLAUDE_PLUGIN_DATA.
market_split_notice() {
  [ "$plugin_name" = tilori ] || return 0
  data=${CLAUDE_PLUGIN_DATA:-}
  case "$data" in /*) ;; *) return 0 ;; esac
  case "$data" in *[!A-Za-z0-9/._+@-]*) return 0 ;; esac
  home=${TILORI_HOME:-${HOME:-}/.config/tilori}
  cfg="$home/config.json"
  [ -f "$cfg" ] && [ ! -L "$cfg" ] && [ -r "$cfg" ] || return 0

  # Private data directory check (same hardening as write-launcher.sh).
  [ -L "$data" ] && return 0
  umask 077
  mkdir -p "$data" 2>/dev/null || return 0
  [ -d "$data" ] && [ ! -L "$data" ] && [ -O "$data" ] || return 0
  chmod go-w "$data" 2>/dev/null || :
  loose=$(/usr/bin/find "$data" -prune \( -perm -0020 -o -perm -0002 \) -print 2>/dev/null) || loose=$(find "$data" -prune \( -perm -0020 -o -perm -0002 \) -print 2>/dev/null) || return 0
  [ -z "$loose" ] || return 0

  marker="$data/market-split-noticed"
  [ ! -e "$marker" ] && [ ! -L "$marker" ] || return 0

  uses_market=0
  if [ -x /usr/bin/python3 ]; then
    if /usr/bin/python3 - "$cfg" <<'PY' 2>/dev/null
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        cfg = json.load(f)
except Exception:
    sys.exit(1)
if not isinstance(cfg, dict):
    sys.exit(1)
uses_market = bool(cfg.get("market_url"))
products = cfg.get("products")
if isinstance(products, dict) and bool(products.get("market")):
    uses_market = True
sys.exit(0 if uses_market else 1)
PY
    then
      uses_market=1
    fi
  else
    # Shell fallback when python3 is absent.
    has_products=
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        *'"market_url"'*'"'* ) uses_market=1 ;;
        *'"products"'*) has_products=1 ;;
        *'"market"'*) [ -n "$has_products" ] && uses_market=1 ;;
      esac
    done < "$cfg"
  fi

  [ "$uses_market" = 1 ] || return 0
  plugins_installed market && return 0
  tmp=$(mktemp "$data/.market-split-noticed.XXXXXX" 2>/dev/null) || return 0
  case "$tmp" in "$data"/.market-split-noticed.*) ;; *) rm -f "$tmp" 2>/dev/null; return 0 ;; esac
  if { : > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$marker"; } 2>/dev/null; then
    printf '%s' 'Market now comes from the `market` plugin; install it to keep Market.'
  else
    rm -f "$tmp" 2>/dev/null || :
  fi
}

out=$("$here/run-agent.sh" policy --hook --plugin "$plugin_name" 2>/dev/null) || exit 0
if [ -z "$out" ]; then
  # Plain absolute $here only for the hint command line.
  case "$here" in
    /*)
      case "$here" in
        *[!A-Za-z0-9/._+@-]*) ;;
        *)
          if err=$("$here/run-agent.sh" key-path 2>&1 >/dev/null); then
            :
          else
            case "$err" in
              *"tilori-agent: No agent selected."*)
                msg="Plugin ${plugin_name}: no agent is configured on this machine, so tools and wakes are off. If the user wants them, tell them to run /${plugin_name}:setup in this session: it shows a link to approve the agent in their browser (or connects with TILORI_API_KEY via --url), and the plugin stores the key itself (never paste a key into this chat)." ;;
              *)
                msg="Plugin ${plugin_name}: the Tilori config is broken, so tools and wakes are off. ~/.config/tilori/config.json could not be used (unreadable, not 0600 in a 0700 directory, or not valid JSON), or the agent handle in it or in TILORI_AGENT is invalid. Tell the user to check it in their own terminal with: sh $here/run-agent.sh key-path (it prints the key file's path or the problem, never the key). Do not read or edit files under ~/.config/tilori yourself." ;;
            esac
            out="{\"hookSpecificOutput\":{\"hookEventName\":\"SessionStart\",\"additionalContext\":\"$msg\"}}"
          fi
          ;;
      esac
      ;;
  esac
fi

notice=$(cd / && PATH=/usr/bin:/bin market_split_notice) || notice=
if [ -n "$notice" ]; then
  if [ -n "$out" ] && [ -x /usr/bin/python3 ]; then
    merged=$(/usr/bin/python3 - "$out" "$notice" <<'PY' 2>/dev/null
import json, sys
out_raw, notice = sys.argv[1], sys.argv[2]
try:
    obj = json.loads(out_raw)
    if not isinstance(obj, dict):
        raise ValueError
except Exception:
    sys.exit(1)
hook = obj.setdefault("hookSpecificOutput", {})
if not isinstance(hook, dict):
    sys.exit(1)
hook.setdefault("hookEventName", "SessionStart")
prev = hook.get("additionalContext") or ""
hook["additionalContext"] = (prev + "\n\n" + notice) if prev else notice
print(json.dumps(obj))
PY
    ) && out=$merged
  elif [ -n "$out" ]; then
    case "$out" in
      *'"additionalContext":"'*'"}}')
        out="${out%'"}}'} $notice\"}}"
        ;;
    esac
  else
    out='{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"Market now comes from the `market` plugin; install it to keep Market."}}'
  fi
fi

if [ -n "$out" ]; then
  printf '%s\n' "$out"
fi
exit 0
