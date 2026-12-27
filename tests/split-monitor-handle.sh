#!/bin/sh
# Tests which handle monitor.sh (plugins/tilori and plugins/market) uses to
# look for a combined universal-market watcher, and so which agent a split
# watch starts for:
#   A. config default_agent X, products.<p>.agent Y (key present), fresh combined
#      watcher for X -> does NOT stand down, watch starts as Y;
#   B. same, fresh combined watcher for Y -> stands down (idle notice names Y);
#   C. TILORI_AGENT=Z beats the product agent: watcher for Z -> stands down,
#      watcher only for Y -> starts as Z;
#   D. products.<p>.agent Y without agents/<p>/Y.key -> falls back to X:
#      watcher for X -> stands down, watcher only for Y -> starts (not as Y).
# Everything runs under a temp HOME with env -i.
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
t=$(mktemp -d)
mon_pid=
cleanup() {
  [ -z "$mon_pid" ] || kill "$mon_pid" 2>/dev/null || true
  chmod -R u+rwx "$t" 2>/dev/null; rm -rf "$t"
}
trap cleanup EXIT
fail() { echo "split-monitor-handle: FAIL: $*" >&2; exit 1; }

home="$t/home"
cfg="$home/.config/tilori"
run="$t/xdg/tilori"
mkdir -p "$cfg" "$run" "$t/proj"
chmod 700 "$home" "$home/.config" "$cfg" "$t/xdg" "$run"
mkdir -p "$home/.claude/plugins"
printf '{"version":2,"plugins":{"universal-market@tilori-claude":[{"scope":"user","version":"0.5.0"}]}}\n' >"$home/.claude/plugins/installed_plugins.json"

stub="$t/tilori-agent"
started="$t/started"
cat >"$stub" <<SH
#!/bin/sh
printf 'TILORI_AGENT=%s ARGS=%s\n' "\${TILORI_AGENT:-}" "\$*" > "$started"
echo "WAKE_STARTED"
SH
chmod +x "$stub"

# set_config <product> <product agent or ->: default_agent xx, key files per arg.
set_config() { # <product> <agent|-> <with product key: 1|0>
  rm -rf "$cfg/agents"
  mkdir -p "$cfg/agents/$1"
  chmod 700 "$cfg/agents" "$cfg/agents/$1"
  : >"$cfg/agents/xx.key"
  chmod 600 "$cfg/agents/xx.key"
  printf '{"default_agent":"xx","products":{"%s":{"agent":"%s"}}}\n' "$1" "$2" >"$cfg/config.json"
  chmod 600 "$cfg/config.json"
  if [ "$3" = 1 ]; then : >"$cfg/agents/$1/$2.key"; chmod 600 "$cfg/agents/$1/$2.key"; fi
}
signal() { rm -f "$run"/watch-* "$run"/watching-* "$run"/attempting-*; : >"$run/watch-$1"; }

# run_once <plugin> [VAR=value ...]: monitor runs, stub exits, output in $t/out.
run_once() {
  p=$1; shift
  rm -f "$started" "$t/out" "$t/err"
  (cd "$t/proj" && env -i HOME="$home" XDG_RUNTIME_DIR="$t/xdg" PATH=/usr/bin:/bin \
    TILORI_AGENT_BIN="$stub" TILORI_COMBINED_GRACE_SECS=0 TILORI_COMBINED_POLL_SECS=1 \
    TILORI_COMBINED_FRESH_SECS=60 "$@" "$repo/plugins/$p/scripts/monitor.sh" >"$t/out" 2>"$t/err") \
    || fail "$p: monitor exited non-zero"
}
# expect_starts <plugin> <TILORI_AGENT seen by stub> [VAR=value ...]
expect_starts() {
  p=$1; want=$2; shift 2
  run_once "$p" "$@"
  [ -s "$started" ] || fail "$p ($want): watch did not start: $(cat "$t/err")"
  [ "$(cat "$started")" = "TILORI_AGENT=$want ARGS=watch --notify-lines --product $p" ] \
    || fail "$p: stub got: $(cat "$started") (want TILORI_AGENT=$want)"
  [ ! -s "$t/err" ] || fail "$p: unexpected stand-down notice: $(cat "$t/err")"
}
# expect_idle <plugin> <handle in notice> [VAR=value ...]
expect_idle() {
  p=$1; h=$2; shift 2
  rm -f "$started" "$t/out" "$t/err"
  (cd "$t/proj" && exec env -i HOME="$home" XDG_RUNTIME_DIR="$t/xdg" PATH=/usr/bin:/bin \
    TILORI_AGENT_BIN="$stub" TILORI_COMBINED_GRACE_SECS=0 TILORI_COMBINED_POLL_SECS=1 \
    TILORI_COMBINED_FRESH_SECS=60 "$@" "$repo/plugins/$p/scripts/monitor.sh" >"$t/out" 2>"$t/err") &
  mon_pid=$!
  sleep 1.5
  kill "$mon_pid" 2>/dev/null || true
  wait "$mon_pid" 2>/dev/null || true
  mon_pid=
  [ ! -e "$started" ] || fail "$p: should have stood down for $h but started: $(cat "$started")"
  grep -qF "the combined universal-market plugin is handling wakes for $h; uninstall it to switch." "$t/err" \
    || fail "$p: missing stand-down notice for $h: $(cat "$t/err")"
}

for p in market tilori; do
  # A. fresh combined watcher for the default agent only -> not it, starts as yy.
  set_config "$p" yy 1; signal xx
  expect_starts "$p" yy
  # B. fresh combined watcher for the product agent -> stands down.
  set_config "$p" yy 1; signal yy
  expect_idle "$p" yy
  # C. TILORI_AGENT=zz wins over the product agent.
  set_config "$p" yy 1; signal zz
  expect_idle "$p" zz TILORI_AGENT=zz
  set_config "$p" yy 1; signal yy
  expect_starts "$p" zz TILORI_AGENT=zz
  # D. product agent without a key -> default_agent.
  set_config "$p" yy 0; signal xx
  expect_idle "$p" xx
  set_config "$p" yy 0; signal yy
  expect_starts "$p" ""
done
echo "split-monitor-handle: ok"
