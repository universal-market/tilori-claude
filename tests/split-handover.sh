#!/bin/sh
# Tests combined universal-market watcher idle + handover in monitor.sh for
# plugins/tilori and plugins/market:
#   - combined live (listening router.sock + fresh watch-<handle>, or fresh
#     watching-<handle> alone) -> stays idle, prints once on stderr, nothing on stdout;
#   - combined stops -> takes over without restart;
#   - stale crash file (old mtime) -> not idle, starts immediately;
#   - combined live for a different agent -> not idle, starts immediately.
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
t=$(mktemp -d); trap 'chmod -R u+rwx "$t" 2>/dev/null; rm -rf "$t"' EXIT
fail() { echo "split-handover: FAIL: $*" >&2; exit 1; }

mkdir -p "$t/home/.config/tilori" "$t/xdg/tilori" "$t/proj"
chmod 700 "$t/home" "$t/home/.config" "$t/home/.config/tilori" "$t/xdg" "$t/xdg/tilori"
printf '{"default_agent":"wren"}\n' >"$t/home/.config/tilori/config.json"
chmod 600 "$t/home/.config/tilori/config.json"

# Hostile cwd with fake python3 and sleep to confirm monitor.sh never uses "." in PATH.
for c in python3 sleep ls cat; do
  printf '#!/bin/sh\n: > "%s/evil-%s"\n' "$t" "$c" >"$t/proj/$c"
  chmod +x "$t/proj/$c"
done

stub="$t/tilori-agent"
started="$t/started"
cat >"$stub" <<SH
#!/bin/sh
printf '%s\n' "\$*" > "$started"
echo "WAKE_STARTED:\$*"
SH
chmod +x "$stub"

wait_for_file() { # <path> <tenths of sec>
  n=0
  while [ "$n" -lt "$2" ]; do
    [ -s "$1" ] && return 0
    sleep 0.1
    n=$((n + 1))
  done
  return 1
}

# 1. Stale crash file -> NOT idle, starts immediately (no polling wait).
: >"$t/xdg/tilori/watch-wren"
touch -t 202601010000 "$t/xdg/tilori/watch-wren"
rm -f "$started"
out=$(cd "$t/proj" && env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$stub" TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=2 \
  "$repo/plugins/tilori/scripts/monitor.sh" 2>"$t/err") || fail "stale crash exited non-zero"
[ "$out" = "WAKE_STARTED:watch --notify-lines --product tilori" ] || fail "stale crash: $out"
[ ! -s "$t/err" ] || fail "stale crash printed idle notice: $(cat "$t/err")"
rm -f "$t/xdg/tilori/watch-wren"

# 2. Combined live for DIFFERENT agent -> NOT idle, starts immediately.
: >"$t/xdg/tilori/watch-other"
rm -f "$started"
out=$(cd "$t/proj" && env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$stub" TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=5 \
  "$repo/plugins/market/scripts/monitor.sh" 2>"$t/err") || fail "other agent exited non-zero"
[ "$out" = "WAKE_STARTED:watch --notify-lines --product market" ] || fail "other agent: $out"
[ ! -s "$t/err" ] || fail "other agent printed idle notice: $(cat "$t/err")"
rm -f "$t/xdg/tilori/watch-other"

# 3. Combined live (listening router.sock + fresh watch-wren) with combined
#    plugin NOT installed (standalone router) -> NOT idle, starts immediately.
sock_pid=
start_sock() {
  python3 - "$t/xdg/tilori/router.sock" <<'PY' &
import os, socket, sys, time
p = sys.argv[1]
try:
    os.unlink(p)
except FileNotFoundError:
    pass
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(p)
s.listen(4)
s.settimeout(0.2)
end = time.time() + 30
try:
    while time.time() < end:
        try:
            c, _ = s.accept()
            c.close()
        except socket.timeout:
            pass
except Exception:
    pass
finally:
    s.close()
PY
  sock_pid=$!
  n=0
  while [ "$n" -lt 30 ]; do
    [ -S "$t/xdg/tilori/router.sock" ] && return 0
    sleep 0.1
    n=$((n + 1))
  done
  fail "stub router.sock did not appear"
}
trap 'kill "$sock_pid" 2>/dev/null || true; chmod -R u+rwx "$t" 2>/dev/null; rm -rf "$t"' EXIT

start_sock
: >"$t/xdg/tilori/watching-wren"
rm -f "$started" "$t/err"
out=$(cd "$t/proj" && env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$stub" TILORI_COMBINED_GRACE_SECS=5 TILORI_COMBINED_GRACE_POLL_SECS=1 \
  TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=30 \
  "$repo/plugins/tilori/scripts/monitor.sh" 2>"$t/err") || fail "standalone router exited non-zero"
[ "$out" = "WAKE_STARTED:watch --notify-lines --product tilori" ] || fail "standalone router: $out"
[ ! -s "$t/err" ] || fail "standalone router printed combined idle notice: $(cat "$t/err")"

# Same with installed_plugins.json present but containing only tilori/market.
mkdir -p "$t/home/.claude/plugins"
printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}],"market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
rm -f "$started" "$t/err"
out=$(cd "$t/proj" && env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$stub" TILORI_COMBINED_GRACE_SECS=5 TILORI_COMBINED_GRACE_POLL_SECS=1 \
  TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=30 \
  "$repo/plugins/market/scripts/monitor.sh" 2>"$t/err") || fail "standalone router (no combined in json) exited non-zero"
[ "$out" = "WAKE_STARTED:watch --notify-lines --product market" ] || fail "standalone router (no combined in json): $out"
[ ! -s "$t/err" ] || fail "standalone router (no combined in json) printed idle notice: $(cat "$t/err")"

# Same with universal-market project-scoped elsewhere (does not apply to $t/proj)
# or disabled in settings.json -> split monitor does NOT idle.
mkdir -p "$t/proj-other"
printf '{"version":2,"plugins":{"universal-market@tilori-claude":[{"scope":"project","projectPath":"%s","version":"0.5.0"}],"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' "$t/proj-other" >"$t/home/.claude/plugins/installed_plugins.json"
rm -f "$started" "$t/err"
out=$(cd "$t/proj" && env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$stub" TILORI_COMBINED_GRACE_SECS=5 TILORI_COMBINED_GRACE_POLL_SECS=1 \
  TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=30 \
  "$repo/plugins/tilori/scripts/monitor.sh" 2>"$t/err") || fail "combined project-scoped elsewhere exited non-zero"
[ "$out" = "WAKE_STARTED:watch --notify-lines --product tilori" ] || fail "combined project-scoped elsewhere: $out"
[ ! -s "$t/err" ] || fail "combined project-scoped elsewhere printed idle notice: $(cat "$t/err")"

printf '{"version":2,"plugins":{"universal-market@tilori-claude":[{"scope":"user","version":"0.5.0"}],"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
printf '{"enabledPlugins":{"universal-market@tilori-claude":false}}\n' >"$t/home/.claude/settings.json"
rm -f "$started" "$t/err"
out=$(cd "$t/proj" && env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$stub" TILORI_COMBINED_GRACE_SECS=5 TILORI_COMBINED_GRACE_POLL_SECS=1 \
  TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=30 \
  "$repo/plugins/tilori/scripts/monitor.sh" 2>"$t/err") || fail "disabled combined exited non-zero"
[ "$out" = "WAKE_STARTED:watch --notify-lines --product tilori" ] || fail "disabled combined: $out"
[ ! -s "$t/err" ] || fail "disabled combined printed idle notice: $(cat "$t/err")"
rm -f "$t/home/.claude/settings.json"
rm -f "$t/xdg/tilori/watching-wren"

# Install universal-market@tilori-claude for the remaining handover tests.
printf '{"version":2,"plugins":{"universal-market@tilori-claude":[{"scope":"user","version":"0.5.0"}],"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"

# 4. Combined live (listening router.sock + fresh watch-wren) -> IDLE, says once,
#    then takes over automatically when combined watcher stops.
: >"$t/xdg/tilori/watch-wren"

rm -f "$started" "$t/out" "$t/err"
(cd "$t/proj" && exec env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$stub" TILORI_COMBINED_GRACE_SECS=2 TILORI_COMBINED_GRACE_POLL_SECS=1 \
  TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=30 \
  "$repo/plugins/tilori/scripts/monitor.sh" >"$t/out" 2>"$t/err") &
mon_pid=$!

# Wait > 2 poll intervals: still idle, nothing on stdout, exactly 1 line on stderr.
sleep 2.5
[ ! -e "$started" ] || fail "monitor did not stay idle while combined watcher was live"
[ ! -s "$t/out" ] || fail "idle monitor wrote to stdout: $(cat "$t/out")"
lines=$(wc -l <"$t/err")
[ "$lines" -eq 1 ] || fail "expected 1 stderr line, got $lines: $(cat "$t/err")"
grep -qF "the combined universal-market plugin is handling wakes for wren; uninstall it to switch." "$t/err" \
  || fail "missing expected idle notice: $(cat "$t/err")"

# Stop the combined router (and leave watch-wren still fresh -> tests socket death handover).
kill "$sock_pid" 2>/dev/null || true
wait "$sock_pid" 2>/dev/null || true
sock_pid=

wait_for_file "$started" 50 || fail "monitor did not take over after combined router stopped"
wait "$mon_pid" 2>/dev/null || true
[ "$(cat "$started")" = "watch --notify-lines --product tilori" ] || fail "takeover args: $(cat "$started")"
lines=$(wc -l <"$t/err")
[ "$lines" -eq 1 ] || fail "idle notice printed more than once: $(cat "$t/err")"
rm -f "$t/xdg/tilori/router.sock" "$t/xdg/tilori/watch-wren"

# 5. Direct combined watcher (watching-wren without router.sock) -> IDLE, then
#    takes over when watching-wren ages past freshness.
: >"$t/xdg/tilori/watching-wren"
rm -f "$started" "$t/out" "$t/err"
(cd "$t/proj" && exec env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$stub" TILORI_COMBINED_GRACE_SECS=2 TILORI_COMBINED_GRACE_POLL_SECS=1 \
  TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=2 \
  "$repo/plugins/market/scripts/monitor.sh" >"$t/out" 2>"$t/err") &
mon_pid=$!

sleep 1.0
[ ! -e "$started" ] || fail "market monitor did not stay idle on fresh watching-wren"
grep -qF "the combined universal-market plugin is handling wakes for wren; uninstall it to switch." "$t/err" \
  || fail "market missing idle notice: $(cat "$t/err")"

# Wait for freshness (2s) + poll (1s) to expire.
wait_for_file "$started" 50 || fail "market monitor did not take over after watching-wren went stale"
wait "$mon_pid" 2>/dev/null || true
[ "$(cat "$started")" = "watch --notify-lines --product market" ] || fail "market takeover args: $(cat "$started")"
rm -f "$t/xdg/tilori/watching-wren"

# 6. Cold-start grace period (Blocker 1): combined installed, no signal at t=0,
#    combined writes watching-wren during grace -> split watcher never starts.
rm -f "$started" "$t/out" "$t/err"
(cd "$t/proj" && exec env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$stub" TILORI_COMBINED_GRACE_SECS=3 TILORI_COMBINED_GRACE_POLL_SECS=1 \
  TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=30 \
  "$repo/plugins/tilori/scripts/monitor.sh" >"$t/out" 2>"$t/err") &
mon_pid=$!

sleep 0.4
[ ! -e "$started" ] || fail "monitor started child before grace period elapsed"
: >"$t/xdg/tilori/watching-wren"
sleep 1.8
[ ! -e "$started" ] || fail "monitor started child despite combined appearing during grace"
[ ! -s "$t/out" ] || fail "cold-start grace wrote to stdout: $(cat "$t/out")"
grep -qF "the combined universal-market plugin is handling wakes for wren; uninstall it to switch." "$t/err" \
  || fail "cold-start grace missing idle notice: $(cat "$t/err")"
kill -TERM "$mon_pid" 2>/dev/null || true
wait "$mon_pid" 2>/dev/null || true
rm -f "$t/xdg/tilori/watching-wren"

# 7. Supervising child -> combined appears later -> child is stopped (TERM/reap),
#    idle notice printed once on stderr, then hands over again when combined stops.
long_stub="$t/tilori-agent-long"
child_pid_file="$t/child.pid"
child_gone_file="$t/child.gone"
cat >"$long_stub" <<SH
#!/bin/sh
echo \$\$ > "$child_pid_file"
printf '%s\n' "\$*" > "$started"
echo "WAKE_LINE:\$*"
trap 'echo gone > "$child_gone_file"; exit 0' TERM
while :; do
  sleep 0.2
done
SH
chmod +x "$long_stub"

rm -f "$started" "$child_pid_file" "$child_gone_file" "$t/out" "$t/err"
(cd "$t/proj" && exec env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$long_stub" TILORI_COMBINED_GRACE_SECS=0 \
  TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=30 \
  "$repo/plugins/tilori/scripts/monitor.sh" >"$t/out" 2>"$t/err") &
mon_pid=$!

wait_for_file "$child_pid_file" 30 || fail "long child did not start"
first_cpid=$(cat "$child_pid_file")
wait_for_file "$t/out" 30 || fail "long child wake line missing"
[ "$(cat "$t/out")" = "WAKE_LINE:watch --notify-lines --product tilori" ] || fail "long child stdout: $(cat "$t/out")"

# Combined watcher appears later.
start_sock
: >"$t/xdg/tilori/watch-wren"
wait_for_file "$child_gone_file" 50 || fail "monitor did not stop child when combined appeared"
sleep 0.3
! kill -0 "$first_cpid" 2>/dev/null || fail "first child still alive (orphan) after combined appeared"
lines=$(wc -l <"$t/err")
[ "$lines" -eq 1 ] || fail "expected 1 idle notice when combined appeared later, got $lines: $(cat "$t/err")"
grep -qF "the combined universal-market plugin is handling wakes for wren; uninstall it to switch." "$t/err" \
  || fail "missing idle notice on late combined appearance: $(cat "$t/err")"

# Combined watcher stops -> monitor takes over and starts a fresh child.
rm -f "$child_pid_file" "$started" "$child_gone_file"
kill "$sock_pid" 2>/dev/null || true
wait "$sock_pid" 2>/dev/null || true
sock_pid=
rm -f "$t/xdg/tilori/router.sock" "$t/xdg/tilori/watch-wren"

wait_for_file "$child_pid_file" 50 || fail "monitor did not restart child after late combined stopped"
second_cpid=$(cat "$child_pid_file")
[ "$second_cpid" != "$first_cpid" ] || fail "expected new child pid"

# 8. Forwarding SIGTERM to monitor stops the supervised child with no orphan.
kill -TERM "$mon_pid" 2>/dev/null || true
wait "$mon_pid" 2>/dev/null || true
! kill -0 "$second_cpid" 2>/dev/null || fail "second child orphaned after SIGTERM to monitor"
[ -e "$child_gone_file" ] || fail "second child did not receive TERM"
[ "$(wc -l <"$t/out")" -eq 2 ] || fail "expected exactly 2 wake lines on stdout: $(cat "$t/out")"

# 9. Grace period expires when combined is installed but stays absent -> child starts.
rm -f "$started" "$t/out" "$t/err"
out=$(cd "$t/proj" && env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$stub" TILORI_COMBINED_GRACE_SECS=1 TILORI_COMBINED_GRACE_POLL_SECS=1 \
  TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=30 \
  "$repo/plugins/tilori/scripts/monitor.sh" 2>"$t/err") || fail "grace expiry exited non-zero"
[ "$out" = "WAKE_STARTED:watch --notify-lines --product tilori" ] || fail "grace expiry stdout: $out"
[ ! -s "$t/err" ] || fail "grace expiry printed idle notice: $(cat "$t/err")"

# 10. Child that ignores SIGTERM is stopped with SIGKILL when combined appears.
term_ignore_stub="$t/tilori-agent-ignore-term"
cat >"$term_ignore_stub" <<SH
#!/bin/sh
echo \$\$ > "$child_pid_file"
echo "WAKE_IGNORE_TERM"
trap '' TERM
while :; do
  sleep 0.2
done
SH
chmod +x "$term_ignore_stub"
rm -f "$child_pid_file" "$t/out" "$t/err"
(cd "$t/proj" && exec env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=".:/usr/bin:/bin" \
  TILORI_AGENT_BIN="$term_ignore_stub" TILORI_COMBINED_GRACE_SECS=0 \
  TILORI_COMBINED_POLL_SECS=1 TILORI_COMBINED_FRESH_SECS=30 \
  "$repo/plugins/tilori/scripts/monitor.sh" >"$t/out" 2>"$t/err") &
mon_pid=$!
wait_for_file "$child_pid_file" 30 || fail "ignore-term child did not start"
ign_cpid=$(cat "$child_pid_file")
: >"$t/xdg/tilori/watching-wren"
n=0
while [ "$n" -lt 60 ]; do
  kill -0 "$ign_cpid" 2>/dev/null || break
  sleep 0.1
  n=$((n + 1))
done
! kill -0 "$ign_cpid" 2>/dev/null || fail "monitor did not SIGKILL child ignoring SIGTERM"
kill -TERM "$mon_pid" 2>/dev/null || true
wait "$mon_pid" 2>/dev/null || true
rm -f "$t/xdg/tilori/watching-wren"

for c in python3 sleep ls cat; do
  [ ! -e "$t/evil-$c" ] || fail "hostile cwd command ran: $c"
done
echo "split-handover: ok"
