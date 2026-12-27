#!/bin/sh
# Plugin monitor: every stdout line becomes a notification that wakes the
# session, so only tilori-agent's fixed wake lines go to stdout. Diagnostics
# go to stderr.
#
# Runs `tilori-agent watch --notify-lines --product <product>` (and sets
# TILORI_WATCH_PRODUCT=<product>). If a live combined universal-market watcher
# is running for the same agent (fresh watch-<handle> / watching-<handle> /
# attempting-<handle> signal file, or live router.sock with a fresh signal),
# stays idle and says once on stderr:
#   the combined universal-market plugin is handling wakes for <handle>; uninstall it to switch.
# Polls liveness periodically and hands over automatically (without a restart)
# once the combined watcher stops. Stale signal files left by a crash do not
# keep it idle.
#
# ${0%/*}, not dirname: no external command runs from the project directory.
set -u
tilori_project_cwd=${PWD:-}
case "$0" in
  /*) self=$0 ;;
  *) self="${PWD:-}/$0" ;;
esac
case "$self" in
  /*) ;;
  *) echo "tilori: cannot resolve the script path ($0)" >&2; exit 127 ;;
esac
orig_path=$PATH
PATH=/usr/bin:/bin
export PATH
cd / || exit 127
here=$(cd "${self%/*}" && pwd -P) || exit 127
. "$here/installed.sh"

# Derive plugin name, version, and product using shell builtins only.
plugin_name=
plugin_version=
manifest="$here/../.claude-plugin/plugin.json"
if [ -r "$manifest" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *'"name"'*)
        if [ -z "$plugin_name" ]; then
          v=${line#*'"name"'}; v=${v#*'"'}; v=${v%%'"'*}
          case "$v" in '' | *[!A-Za-z0-9_-]*) ;; *) plugin_name=$v ;; esac
        fi
        ;;
      *'"version"'*)
        if [ -z "$plugin_version" ]; then
          v=${line#*'"version"'}; v=${v#*'"'}; v=${v%%'"'*}
          case "$v" in '' | *[!0-9.]*) ;; *) plugin_version=$v ;; esac
        fi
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
      *) product= ;;
    esac
    ;;
esac

case "$plugin_version" in
  *[!0-9.]* | '') unset TILORI_PLUGIN_VERSION TILORI_PLUGIN_MANIFEST TILORI_PLUGIN_KEY ;;
  *)
    if [ -n "$plugin_name" ]; then
      TILORI_PLUGIN_VERSION=$plugin_version
      TILORI_PLUGIN_MANIFEST="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/plugins/installed_plugins.json"
      TILORI_PLUGIN_KEY="${plugin_name}@tilori-claude"
      export TILORI_PLUGIN_VERSION TILORI_PLUGIN_MANIFEST TILORI_PLUGIN_KEY
    else
      unset TILORI_PLUGIN_VERSION TILORI_PLUGIN_MANIFEST TILORI_PLUGIN_KEY
    fi
    ;;
esac

if [ -n "$product" ]; then
  TILORI_WATCH_PRODUCT=$product
  export TILORI_WATCH_PRODUCT
else
  unset TILORI_WATCH_PRODUCT
fi

# Resolve handle ($TILORI_AGENT else products.<product>.agent when key exists,
# else default_agent in config.json).
home=${TILORI_HOME:-${HOME:-}/.config/tilori}
handle=${TILORI_AGENT:-}
if [ -z "$handle" ] && [ -n "$product" ] && [ -f "$home/config.json" ] && [ ! -L "$home/config.json" ] && [ -r "$home/config.json" ] && [ -d "$home/agents/$product" ] && [ ! -L "$home/agents/$product" ]; then
  prod_agent=
  has_products=
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *'"products"'*) has_products=1; break ;;
    esac
  done < "$home/config.json"
  if [ -n "$has_products" ]; then
    if [ -x /usr/bin/python3 ]; then
      prod_agent=$(/usr/bin/python3 - "$home/config.json" "$product" <<'PY' 2>/dev/null
import json, re, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        d = json.load(f)
    a = d.get("products", {}).get(sys.argv[2], {}).get("agent")
    if isinstance(a, str):
        a = a.strip().lower()
        if re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", a):
            print(a)
except Exception:
    pass
PY
      ) || prod_agent=
    elif nodebin=$(tilori_find_node); then
      prod_agent=$(env -u NODE_OPTIONS -u NODE_PATH "$nodebin" -e '
const fs = require("fs");
try {
  const d = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
  const a = d && typeof d === "object" && d.products && d.products[process.argv[2]] && d.products[process.argv[2]].agent;
  if (typeof a === "string") {
    const h = a.trim().toLowerCase();
    if (/^[a-z0-9][a-z0-9_-]{0,63}$/.test(h)) process.stdout.write(h + "\n");
  }
} catch {}
' "$home/config.json" "$product" 2>/dev/null) || prod_agent=
    fi
  fi
  if [ -n "$prod_agent" ] && [ -f "$home/agents/$product/$prod_agent.key" ] && [ ! -L "$home/agents/$product/$prod_agent.key" ]; then
    handle=$prod_agent
  fi
fi
if [ -z "$handle" ] && [ -r "$home/config.json" ] && [ ! -L "$home/config.json" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *'"default_agent"'*)
        rest=${line#*'"default_agent"'}
        rest=${rest#*:}
        while :; do
          case "$rest" in
            ' '* | '	'*) rest=${rest#?} ;;
            *) break ;;
          esac
        done
        case "$rest" in
          '"'*) handle=${rest#'"'}; handle=${handle%%'"'*} ;;
          *) handle= ;;
        esac
        break ;;
    esac
  done < "$home/config.json"
fi
case "$handle" in
  '' | [_-]* | *[!a-z0-9_-]*) handle= ;;
esac
[ "${#handle}" -le 64 ] || handle=

# Resolve run directory (same precedence as prompt-signal.sh / tilori-agent socketPath).
realdir() { (CDPATH= cd -P -- "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"; }
if [ -n "${TILORI_SOCKET:-}" ]; then
  rundir=${TILORI_SOCKET%/*}
elif [ -n "${TILORI_HOME:-}" ] && [ "$(realdir "$TILORI_HOME")" != "$(realdir "${HOME:-}/.config/tilori")" ]; then
  rundir=$TILORI_HOME/run
elif [ -n "${XDG_RUNTIME_DIR:-}" ]; then
  rundir=$XDG_RUNTIME_DIR/tilori
else
  rundir=$home/run
fi
case "$rundir" in
  /*) ;;
  *) rundir= ;;
esac

fresh_secs=${TILORI_COMBINED_FRESH_SECS:-120}
case "$fresh_secs" in '' | *[!0-9]*) fresh_secs=120 ;; esac
poll_secs=${TILORI_COMBINED_POLL_SECS:-10}
case "$poll_secs" in '' | *[!0-9]* | 0) poll_secs=10 ;; esac
grace_secs=${TILORI_COMBINED_GRACE_SECS:-20}
case "$grace_secs" in '' | *[!0-9]*) grace_secs=20 ;; esac
grace_poll_secs=${TILORI_COMBINED_GRACE_POLL_SECS:-2}
case "$grace_poll_secs" in '' | *[!0-9]* | 0) grace_poll_secs=2 ;; esac

# Read-only check whether universal-market is installed for this session.
# Absent or unreadable file means not installed (e.g. a standalone router
# without the combined plugin never keeps split plugins idle).
combined_installed() { plugins_installed universal-market; }

# combined_probe: prints "<state> <best_sig_mtime>" where state is one of:
#   live_sock   router.sock accepts connections and a combined signal is fresh
#   live_direct no router.sock, and a combined signal is fresh
#   dead_sock   router.sock exists and refuses connections (or failed), signal fresh
#   none        no fresh combined signal (or combined plugin not installed)
combined_probe() {
  PATH=/usr/bin:/bin
  combined_installed || { echo "none 0"; return; }
  [ -n "$handle" ] && [ -n "$rundir" ] || { echo "none 0"; return; }
  [ -d "$rundir" ] && [ ! -L "$rundir" ] && [ -O "$rundir" ] || { echo "none 0"; return; }
  [ -x /bin/ls ] || { echo "none 0"; return; }
  set -f
  set -- $(/bin/ls -ld "$rundir" 2>/dev/null)
  set +f
  case "${1:-}" in
    drwx------*) ;;
    *) echo "none 0"; return ;;
  esac

  if [ -x /usr/bin/python3 ]; then
    /usr/bin/python3 - "$rundir" "$handle" "$fresh_secs" <<'PY' 2>/dev/null || echo "none 0"
import os, socket, stat, sys, time
d, handle, fresh = sys.argv[1], sys.argv[2], int(sys.argv[3])
uid = os.getuid()
now = time.time()
sock_path = os.path.join(d, "router.sock")
sock_state = "absent"
try:
    st = os.lstat(sock_path)
    if stat.S_ISSOCK(st.st_mode) and st.st_uid == uid:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(1.0)
        try:
            s.connect(sock_path)
            sock_state = "live"
        except OSError:
            sock_state = "dead"
        finally:
            s.close()
except FileNotFoundError:
    sock_state = "absent"
except OSError:
    sock_state = "absent"

best = None
for prefix in ("watch-", "watching-", "attempting-"):
    p = os.path.join(d, prefix + handle)
    try:
        st = os.lstat(p)
        if stat.S_ISREG(st.st_mode) and st.st_uid == uid:
            if best is None or st.st_mtime > best:
                best = st.st_mtime
    except OSError:
        pass

if best is None or (now - best) > fresh:
    print("none 0")
elif sock_state == "live":
    print("live_sock %.3f" % best)
elif sock_state == "dead":
    print("dead_sock %.3f" % best)
else:
    print("live_direct %.3f" % best)
PY
    return
  fi

  if nodebin=$(tilori_find_node); then
    env -u NODE_OPTIONS -u NODE_PATH "$nodebin" -e '
const fs = require("fs"), net = require("net"), path = require("path");
const [d, handle, freshStr] = process.argv.slice(1);
const freshMs = Number(freshStr) * 1000;
const uid = typeof process.getuid === "function" ? process.getuid() : null;
const now = Date.now();
let best = null;
for (const pfx of ["watch-", "watching-", "attempting-"]) {
  try {
    const st = fs.lstatSync(path.join(d, pfx + handle));
    if (st.isFile() && (uid === null || st.uid === uid)) {
      if (best === null || st.mtimeMs > best) best = st.mtimeMs;
    }
  } catch {}
}
if (best === null || (now - best) > freshMs) { console.log("none 0"); process.exit(0); }
const sp = path.join(d, "router.sock");
let sst = null;
try { sst = fs.lstatSync(sp); } catch {}
if (!sst || !sst.isSocket() || (uid !== null && sst.uid !== uid)) {
  console.log("live_direct " + best); process.exit(0);
}
const c = net.createConnection(sp);
const t = setTimeout(() => { c.destroy(); console.log("dead_sock " + best); process.exit(0); }, 1000);
c.once("connect", () => { clearTimeout(t); c.destroy(); console.log("live_sock " + best); process.exit(0); });
c.once("error", () => { clearTimeout(t); console.log("dead_sock " + best); process.exit(0); });
' "$rundir" "$handle" "$fresh_secs" 2>/dev/null || echo "none 0"
    return
  fi

  # Last-resort pure POSIX shell fallback (no socket probe, mtime via find/touch).
  now=$(date +%s 2>/dev/null) || { echo "none 0"; return; }
  cutoff=$((now - fresh_secs))
  ts=$(date -d "@$cutoff" +%Y%m%d%H%M.%S 2>/dev/null || date -r "$cutoff" +%Y%m%d%H%M.%S 2>/dev/null) || { echo "none 0"; return; }
  ref=$(mktemp /tmp/.tilori-fresh.XXXXXX 2>/dev/null) || { echo "none 0"; return; }
  touch -t "$ts" "$ref" 2>/dev/null || { rm -f "$ref"; echo "none 0"; return; }
  live=
  for pfx in watch- watching- attempting-; do
    f="$rundir/$pfx$handle"
    if [ -f "$f" ] && [ ! -L "$f" ] && [ -O "$f" ] && [ "$f" -nt "$ref" ]; then
      live=1
      break
    fi
  done
  rm -f "$ref"
  if [ -n "$live" ]; then echo "live_direct 1"; else echo "none 0"; fi
}

child_pid=
tick_pid=
sleep_pid=

parent_alive() {
  if [ -n "${PPID:-}" ] && [ "$PPID" -gt 1 ]; then
    kill -0 "$PPID" 2>/dev/null || return 1
  fi
  return 0
}

stop_child() {
  if [ -n "${tick_pid:-}" ]; then
    kill "$tick_pid" 2>/dev/null || :
    wait "$tick_pid" 2>/dev/null || :
    tick_pid=
  fi
  if [ -n "${sleep_pid:-}" ]; then
    kill "$sleep_pid" 2>/dev/null || :
    wait "$sleep_pid" 2>/dev/null || :
    sleep_pid=
  fi
  if [ -n "${child_pid:-}" ]; then
    if kill -0 "$child_pid" 2>/dev/null; then
      kill -TERM "$child_pid" 2>/dev/null || :
      w=0
      while [ "$w" -lt 10 ]; do
        kill -0 "$child_pid" 2>/dev/null || break
        sleep 0.2 2>/dev/null || sleep 1
        w=$((w + 1))
      done
      if kill -0 "$child_pid" 2>/dev/null; then
        kill -KILL "$child_pid" 2>/dev/null || :
      fi
    fi
    wait "$child_pid" 2>/dev/null || :
    child_pid=
  fi
}

sleep_interruptible() {
  sleep "$1" >/dev/null 2>&1 &
  sleep_pid=$!
  wait "$sleep_pid" 2>/dev/null || :
  sleep_pid=
}

on_signal() {
  sig_rc=$1
  trap '' TERM INT HUP
  stop_child
  exit "$sig_rc"
}

trap 'on_signal 143' TERM
trap 'on_signal 130' INT
trap 'on_signal 129' HUP

said=0
saw_live_sock=0
dead_sig=
did_grace=0

while :; do
  grace_left=0
  if [ "$did_grace" = 0 ] && [ "$grace_secs" -gt 0 ] && [ -n "$handle" ] && [ -n "$rundir" ] && combined_installed; then
    grace_left=$grace_secs
  fi
  did_grace=1

  while :; do
    parent_alive || exit 0
    res=$(combined_probe)
    state=${res%% *}
    sig=${res#* }
    case "$state" in
      live_sock)
        saw_live_sock=1
        dead_sig=
        grace_left=0
        ;;
      live_direct)
        dead_sig=
        grace_left=0
        ;;
      dead_sock)
        if [ "$saw_live_sock" = 1 ]; then
          if [ -z "$dead_sig" ]; then
            dead_sig=$sig
          elif [ "$sig" = "$dead_sig" ]; then
            # Router died and no direct watcher refreshed the signal; take over.
            break
          else
            dead_sig=$sig
          fi
        else
          # Crash leftover dead router.sock before any live socket was seen.
          # During cold-start grace, wait in case combined is starting; after
          # grace, do not stay idle.
          if [ "$grace_left" -le 0 ]; then
            break
          fi
        fi
        ;;
      *)
        if [ "$grace_left" -le 0 ]; then
          break
        fi
        ;;
    esac

    if [ "$state" = live_sock ] || [ "$state" = live_direct ] || { [ "$state" = dead_sock ] && [ "$saw_live_sock" = 1 ]; }; then
      if [ "$said" = 0 ]; then
        said=1
        echo "${plugin_name:-tilori}: the combined universal-market plugin is handling wakes for ${handle}; uninstall it to switch." >&2
      fi
      sleep_interruptible "$poll_secs"
    else
      step=$grace_poll_secs
      if [ "$step" -gt "$grace_left" ]; then
        step=$grace_left
      fi
      grace_left=$((grace_left - step))
      sleep_interruptible "$step"
      combined_installed || break
    fi
    parent_alive || exit 0
  done

  parent_alive || exit 0

  (
    PATH=$orig_path
    export PATH
    if [ -n "$product" ]; then
      exec "$here/run-agent.sh" watch --notify-lines --product "$product"
    else
      exec "$here/run-agent.sh" watch --notify-lines
    fi
  ) &
  child_pid=$!

  got_tick=0
  trap 'got_tick=1' USR1
  while :; do
    if ! parent_alive; then
      trap '' USR1
      stop_child
      exit 0
    fi
    got_tick=0
    ( sleep "$poll_secs" && kill -USR1 "$$" 2>/dev/null || : ) >/dev/null 2>&1 &
    tick_pid=$!
    wait "$child_pid" 2>/dev/null
    child_rc=$?
    tick_fired=$got_tick
    kill "$tick_pid" 2>/dev/null || :
    wait "$tick_pid" 2>/dev/null || :
    tick_pid=
    if [ "$tick_fired" = 0 ]; then
      trap '' USR1
      child_pid=
      exit "$child_rc"
    fi
    if ! kill -0 "$child_pid" 2>/dev/null; then
      wait "$child_pid" 2>/dev/null
      rc2=$?
      [ "$rc2" -ne 127 ] && child_rc=$rc2
      trap '' USR1
      child_pid=
      exit "$child_rc"
    fi
    res=$(combined_probe)
    state=${res%% *}
    if [ "$state" = live_sock ] || [ "$state" = live_direct ]; then
      trap '' USR1
      stop_child
      saw_live_sock=0
      [ "$state" = live_sock ] && saw_live_sock=1
      dead_sig=
      if [ "$said" = 0 ]; then
        said=1
        echo "${plugin_name:-tilori}: the combined universal-market plugin is handling wakes for ${handle}; uninstall it to switch." >&2
      fi
      break
    fi
  done
  trap '' USR1
done
