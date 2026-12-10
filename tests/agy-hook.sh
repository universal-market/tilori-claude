#!/bin/sh
# scripts/agy-hook.sh, the adapter between agy's hooks and the plugin's
# scripts, and wake delivery: the translation per hook event (malformed input
# gives exit 0 and {}), the busy/idle state, wakes held while busy and handed
# over by the Stop hook exactly once (and only after a turn that ended on its
# own), a wake typed into a private tmux pane only when the session is known
# to be idle (with the queue, as one line), that control characters never
# reach the pane, and that a headless agy gets no watcher. Every command runs under `env -i` with a throwaway HOME;
# tmux is a private server (-L), killed by name at the end; no watcher is
# started with a real agent (the one session-start test uses a fake key and a
# loopback URL nobody listens on).
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
P=$repo/plugins/universal-market/scripts
t=$(mktemp -d)
sock=uni1360-$$
cleanup() {
  env -u TMUX -u TMUX_PANE tmux -L "$sock" kill-server 2>/dev/null || :
  [ -z "${socket:-}" ] || rm -f "$socket"
  [ -z "${agypid:-}" ] || kill "$agypid" 2>/dev/null || :
  rm -rf "$t"
}
trap cleanup EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
H=$t/home; mkdir -p "$H/.config/tilori"; chmod 700 "$H/.config/tilori"
export_env() { :; }
hook() { # hook <stdin> <event> [args]  (prints stdout)
  in=$1; shift
  printf '%s' "$in" | (cd / && env -i PATH="$PATH" HOME="$H" XDG_STATE_HOME="$t/state" "$@")
}
H1() { in=$1; ev=$2; shift 2; hook "$in" sh "$P/agy-hook.sh" "$ev" "$@"; }
S=$t/state/universal-market-agy
CID=11111111-2222-3333-4444-555555555555

# Malformed stdin: exit 0 and {} for every event.
for ev in session-start busy stop activity bogus; do
  for in in '' 'not json' '[1,2]' '{"conversationId":"../../x"}' '{"conversationId":5}'; do
    got=$(H1 "$in" "$ev") || fail "$ev with '$in' exited non-zero"
    case "$ev" in
      session-start) case "$got" in '{}'|'{"injectSteps"'*) ;; *) fail "session-start with '$in': $got" ;; esac ;;
      *) [ "$got" = '{}' ] || fail "$ev with '$in': $got" ;;
    esac
  done
done
[ ! -e "$t/state" ] || [ -z "$(ls "$t/state/universal-market-agy" 2>/dev/null)" ] || fail "a malformed id made a state dir"

# session-start with no agy above it (or no agent): the text only, no state dir.
got=$(H1 "{\"conversationId\":\"$CID\"}" session-start) || fail "session-start"
[ ! -e "$S/$CID" ] || fail "session-start made a state dir without an interactive agy"
mkdir -p "$S" "$S/$CID"; chmod 700 "$S" "$S/$CID"

# busy: sets the state, and does nothing for an unknown session.
got=$(H1 "{\"conversationId\":\"$CID\"}" busy); [ "$got" = '{}' ] || fail "busy: $got"
[ "$(cat "$S/$CID/state")" = busy ] || fail "busy did not set busy"
got=$(H1 '{"conversationId":"99999999-0000-0000-0000-000000000000"}' busy)
[ ! -e "$S/99999999-0000-0000-0000-000000000000" ] || fail "busy made a state dir"

# deliver while busy and while unknown: queued, nothing typed (no pane at all).
wake() { # wake <dir> <text>
  printf '' | (cd / && env -i PATH="$PATH" HOME="$H" XDG_STATE_HOME="$t/state" TILORI_WAKE_TEXT="$2" sh "$P/agy-hook.sh" deliver "$1")
}
wake "$S/$CID" "first wake" || fail "deliver (busy)"
rm -f "$S/$CID/state"
wake "$S/$CID" "second wake" || fail "deliver (unknown)"
[ "$(wc -l < "$S/$CID/queue")" = 2 ] || fail "wakes were not both queued"
[ "$(stat -c %a "$S/$CID/queue")" = 600 ] || fail "queue is not 0600"
# A directory that is not a session's state directory is refused.
mkdir -m 700 "$t/other"
if wake "$t/other" x 2>/dev/null; then fail "deliver accepted a foreign directory"; fi

# Stop: hands over the queue once, as a continue; the next stop is idle.
got=$(H1 "{\"conversationId\":\"$CID\",\"fullyIdle\":true}" stop)
python3 - "$got" <<'PY' || fail "stop did not hand over both wakes: $got"
import json, sys
d = json.loads(sys.argv[1])
assert d["decision"] == "continue", d
assert "first wake" in d["reason"] and "second wake" in d["reason"], d
PY
[ "$(cat "$S/$CID/state")" = busy ] || fail "state after a hand-over is not busy"
[ ! -s "$S/$CID/queue" ] || fail "queue not drained"
got=$(H1 "{\"conversationId\":\"$CID\",\"fullyIdle\":true}" stop); [ "$got" = '{}' ] || fail "second stop: $got"
[ "$(cat "$S/$CID/state")" = idle ] || fail "stop did not mark idle"
# Background work still running: not idle.
H1 "{\"conversationId\":\"$CID\"}" busy >/dev/null
got=$(H1 "{\"conversationId\":\"$CID\",\"fullyIdle\":false}" stop); [ "$got" = '{}' ] || fail "stop (not fully idle): $got"
[ "$(cat "$S/$CID/state")" = busy ] || fail "marked idle while work is running"

# Stop after a cancel, an error or a limit: never hands over, leaves the queue, is idle, {}.
for why in USER_CANCELED ERROR MAX_TOKENS MAX_STEPS SOMETHING_NEW; do
  rm -f "$S/$CID/queue"; H1 "{\"conversationId\":\"$CID\"}" busy >/dev/null
  wake "$S/$CID" "keep-$why"
  got=$(H1 "{\"conversationId\":\"$CID\",\"terminationReason\":\"$why\"}" stop); [ "$got" = '{}' ] || fail "stop after $why: $got"
  [ "$(wc -l < "$S/$CID/queue")" = 1 ] || fail "$why: the queue was touched"
  [ "$(cat "$S/$CID/state")" = idle ] || fail "$why: not marked idle"
done
H1 "{\"conversationId\":\"$CID\"}" busy >/dev/null
got=$(H1 "{\"conversationId\":\"$CID\",\"terminationReason\":\"USER_CANCELED\",\"fullyIdle\":false}" stop); [ "$got" = '{}' ] || fail "stop (canceled, work running): $got"
[ "$(cat "$S/$CID/state")" = busy ] || fail "canceled with background work: marked idle"
# NO_TOOL_CALL, an empty reason or none: the queue is handed over.
for why in '"terminationReason":"NO_TOOL_CALL"' '"terminationReason":""' '"x":1'; do
  rm -f "$S/$CID/queue"; wake "$S/$CID" "give-up"
  got=$(H1 "{\"conversationId\":\"$CID\",$why}" stop)
  case "$got" in *'"decision":"continue"'*give-up*) ;; *) fail "stop with $why: $got" ;; esac
done
rm -f "$S/$CID/queue"

# Race: wakes arriving while Stop runs are each handed over exactly once.
H1 "{\"conversationId\":\"$CID\"}" busy >/dev/null
rm -f "$S/$CID/queue"
: > "$t/seen"
i=0
while [ $i -lt 12 ]; do
  i=$((i + 1))
  ( wake "$S/$CID" "race-$i" ) &
  if [ $((i % 3)) = 0 ]; then
    got=$(H1 "{\"conversationId\":\"$CID\",\"fullyIdle\":true}" stop)
    printf '%s\n' "$got" >> "$t/seen"
    H1 "{\"conversationId\":\"$CID\"}" busy >/dev/null
  fi
done
wait
got=$(H1 "{\"conversationId\":\"$CID\",\"fullyIdle\":true}" stop); printf '%s\n' "$got" >> "$t/seen"
i=0
while [ $i -lt 12 ]; do
  i=$((i + 1))
  n=$(grep -o "race-$i\\b" "$t/seen" | wc -l)
  [ "$n" = 1 ] || fail "race-$i handed over $n times"
done

# Typing into a pane (private tmux server).
if ! command -v tmux >/dev/null 2>&1; then
  echo "WARNING: tmux is not installed: the typing tests were SKIPPED" >&2
else
  tm() { env -u TMUX -u TMUX_PANE tmux -L "$sock" "$@"; }
  tm -f /dev/null new-session -d -s t -x 200 -y 20 "cat >> $t/typed" || fail "private tmux server did not start"
  socket=$(tm display-message -p '#{socket_path}'); panepid=$(tm display-message -p '#{pane_pid}'); tmuxbin=$(command -v tmux)
  setmeta() { printf '{"socket":"%s","pane":"%%0","panePid":"%s","tmux":"%s"}\n' "$socket" "$1" "$tmuxbin" > "$S/$CID/meta.json"; }
  setmeta "$panepid"
  : > "$t/typed"
  # Busy and unknown: not typed.
  echo busy > "$S/$CID/state"; rm -f "$S/$CID/queue"
  wake "$S/$CID" "while busy" || fail "deliver busy with a pane"
  rm -f "$S/$CID/state"
  wake "$S/$CID" "while unknown" || fail "deliver unknown with a pane"
  sleep 1
  [ ! -s "$t/typed" ] || fail "typed into the pane while busy/unknown: $(cat "$t/typed")"
  [ "$(wc -l < "$S/$CID/queue")" = 2 ] || fail "busy/unknown wakes not queued"
  # Idle: typed once, state becomes busy; control characters are gone.
  rm -f "$S/$CID/queue"; echo idle > "$S/$CID/state"
  esc=$(printf '\033'); nl=$(printf '\n'); bel=$(printf '\007')
  wake "$S/$CID" "hello ${esc}[31mred${esc}[0m${nl}rm -rf x${bel}${esc}]0;title${bel}!" || fail "deliver idle"
  i=0; while [ ! -s "$t/typed" ] && [ $i -lt 30 ]; do i=$((i + 1)); sleep 0.2; done
  [ "$(cat "$t/typed")" = "Tilori wake: hello redrm -rf x!" ] || fail "typed text: $(cat -v "$t/typed")"
  [ "$(wc -l < "$t/typed")" = 1 ] || fail "typed more than one line"
  [ "$(cat "$S/$CID/state")" = busy ] || fail "state after typing is not busy"
  [ ! -s "$S/$CID/queue" ] || fail "a typed wake was also queued"
  # The pane is no longer the one we recorded: not typed, retried, still idle.
  : > "$t/typed"; echo idle > "$S/$CID/state"; setmeta 1
  if wake "$S/$CID" "stale pane" 2>/dev/null; then fail "deliver succeeded against a reused pane"; fi
  [ "$(cat "$S/$CID/state")" = idle ] || fail "state after a failed typing is not idle"
  sleep 0.5; [ ! -s "$t/typed" ] || fail "typed into a pane that was not ours"
  typed() { i=0; while [ ! -s "$t/typed" ] && [ $i -lt 30 ]; do i=$((i + 1)); sleep 0.2; done; sleep 0.3; }
  # Idle with a queue: the queue and the new wake are one line, in order.
  setmeta "$panepid"; : > "$t/typed"; rm -f "$S/$CID/queue"; echo busy > "$S/$CID/state"
  wake "$S/$CID" "q1"; wake "$S/$CID" "q2"
  echo idle > "$S/$CID/state"; wake "$S/$CID" "now"; typed
  [ "$(cat "$t/typed")" = "Tilori wake: q1 Tilori wake: q2 Tilori wake: now" ] || fail "combined line: $(cat -v "$t/typed")"
  [ ! -e "$S/$CID/queue" ] || fail "the combined wakes stayed queued"
  [ "$(cat "$S/$CID/state")" = busy ] || fail "state after a combined line is not busy"
  # What does not fit in one capped line stays queued; the new wake always goes.
  : > "$t/typed"; big=$(python3 -c 'print("x"*1500)'); echo busy > "$S/$CID/state"
  wake "$S/$CID" "$big"; wake "$S/$CID" "$big"
  echo idle > "$S/$CID/state"; wake "$S/$CID" "short"; typed
  [ "$(wc -l < "$t/typed")" = 1 ] || fail "capped wakes were not one line"
  [ "$(wc -c < "$t/typed")" -le 2001 ] || fail "typed line is over the cap: $(wc -c < "$t/typed")"
  case "$(cat "$t/typed")" in *"Tilori wake: short") ;; *) fail "the new wake was not typed last" ;; esac
  [ "$(wc -l < "$S/$CID/queue")" = 1 ] || fail "the wake that did not fit was not kept queued"
  # Typing fails: the queued wakes are back in front, the current wake is not queued.
  rm -f "$S/$CID/queue"; : > "$t/typed"; echo busy > "$S/$CID/state"
  wake "$S/$CID" "old"; echo idle > "$S/$CID/state"; setmeta 1
  if wake "$S/$CID" "cur" 2>/dev/null; then fail "deliver succeeded against a reused pane (queue)"; fi
  [ "$(cat "$S/$CID/queue")" = '"Tilori wake: old"' ] || fail "queue after a failed typing: $(cat "$S/$CID/queue")"
  [ "$(cat "$S/$CID/state")" = idle ] || fail "state after a failed combined typing is not idle"
  setmeta "$panepid"; wake "$S/$CID" "retry"; typed
  [ "$(cat "$t/typed")" = "Tilori wake: old Tilori wake: retry" ] || fail "after the retry: $(cat -v "$t/typed")"
fi

# session-start under a process named agy, with a fake agent and a loopback URL
# nobody listens on: one supervisor per session (a second start does not add
# one), a note that says whether wakes can reach an idle session, and the
# watcher ends with its agy.
mkdir -p "$t/bin"; ln -s /bin/sh "$t/bin/agy"
printf '{"default_agent":"fake-agent","url":"http://127.0.0.1:1/mcp/tilori/v1","market_url":"http://127.0.0.1:1/mcp/v1"}\n' > "$H/.config/tilori/config.json"; chmod 600 "$H/.config/tilori/config.json"
mkdir -m 700 "$H/.config/tilori/agents"; echo fakekey-not-a-secret > "$H/.config/tilori/agents/fake-agent.key"; chmod 600 "$H/.config/tilori/agents/fake-agent.key"
# Headless and unreadable modes: the session text, but no state dir, no
# watcher, no note. fake <cid> <args to agy>: one session-start under agy.
fake() {
  c=$1; shift
  printf '{"conversationId":"%s"}' "$c" > "$t/in-$c.json"
  env -i PATH="$PATH" HOME="$H" XDG_STATE_HOME="$t/state" "$t/bin/agy" -c "sh '$P/agy-hook.sh' session-start < '$t/in-$c.json' > '$t/out-$c'" agy "$@"
}
n=0
for args in '-p hello' '--print' '--prompt hi' '--prompt=hi' 'acp' '-p'; do
  n=$((n + 1)); c=bbbbbbbb-0000-0000-0000-00000000000$n
  # shellcheck disable=SC2086
  fake "$c" $args
  [ ! -e "$S/$c" ] || fail "agy $args: made a state dir"
  grep -q 'Tilori wakes' "$t/out-$c" && fail "agy $args: got a wake note"
  grep -q 'injectSteps' "$t/out-$c" || fail "agy $args: no session text: $(cat "$t/out-$c")"
done
# -i / --prompt-interactive count as interactive; so does no argument.
for args in '-i hello' '--prompt-interactive hi' ''; do
  n=$((n + 1)); c=cccccccc-0000-0000-0000-00000000000$n
  # shellcheck disable=SC2086
  fake "$c" $args
  [ -s "$S/$c/supervisor.json" ] || fail "agy $args: no watcher"
  grep -q 'Tilori wakes' "$t/out-$c" || fail "agy $args: no wake note"
  sup=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$S/$c/supervisor.json")
  i=0; while [ -e "$S/$c" ] && [ $i -lt 150 ]; do i=$((i + 1)); sleep 0.2; done
  kill -0 "$sup" 2>/dev/null && { kill "$sup" 2>/dev/null || :; fail "agy $args: the supervisor outlived agy"; }
done
CID2=aaaaaaaa-2222-3333-4444-555555555555
printf '{"conversationId":"%s"}' "$CID2" > "$t/in.json"
env -i PATH="$PATH" HOME="$H" XDG_STATE_HOME="$t/state" "$t/bin/agy" -c "
  sh '$P/agy-hook.sh' session-start < '$t/in.json' > '$t/ss1'
  sh '$P/agy-hook.sh' session-start < '$t/in.json' > '$t/ss2'
  sleep 3" &
agypid=$!
i=0; while [ ! -s "$t/ss2" ] && [ $i -lt 100 ]; do i=$((i + 1)); sleep 0.1; done
grep -q 'not in tmux' "$t/ss1" || fail "no 'not in tmux' note: $(cat "$t/ss1")"
[ -s "$S/$CID2/supervisor.json" ] || fail "no supervisor recorded"
sup=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$S/$CID2/supervisor.json")
kill -0 "$sup" 2>/dev/null || fail "supervisor is not running"
[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$S/$CID2/supervisor.json")" = "$sup" ] || fail "a second start replaced the supervisor"
wait "$agypid" 2>/dev/null || :; agypid=
i=0; while kill -0 "$sup" 2>/dev/null && [ $i -lt 150 ]; do i=$((i + 1)); sleep 0.2; done
kill -0 "$sup" 2>/dev/null && { kill "$sup" 2>/dev/null || :; fail "the supervisor outlived its agy session"; }
[ ! -e "$S/$CID2" ] || fail "the supervisor left its state dir"
echo "agy-hook: ok"
