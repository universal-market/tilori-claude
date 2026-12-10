#!/bin/sh
# scripts/agy-hook.sh, the adapter between agy's hooks and the plugin's
# scripts, and wake delivery. State, queue and watcher belong to one agy
# process (not a conversation); wakes are held and handed over by Stop exactly
# once and only after a turn that ended on its own; typing into a tmux pane is
# off unless TILORI_AGY_IDLE_WAKES=1 and then needs an idle state, agy in the
# pane's foreground, and an unchanged state between paste and Enter; a headless
# agy gets no watcher. The hooks find their agy by ancestry, so a fake `agy`
# (a symlink to /bin/sh) runs a loop that executes the test's commands.
# Every command runs under `env -i` with a throwaway HOME; tmux is a private
# server (-L), killed by name at the end; no watcher runs with a real agent (a
# fake key and a loopback URL nobody listens on).
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
P=$repo/plugins/universal-market/scripts
t=$(mktemp -d)
sock=uni1360-$$
S=$t/state/universal-market-agy
S2=$t/state2/universal-market-agy
fail() { echo "FAIL: $*" >&2; exit 1; }
tm() { env -u TMUX -u TMUX_PANE tmux -L "$sock" "$@"; }
supervisors() { cat "$t"/state*/universal-market-agy/*/supervisor.json 2>/dev/null | python3 -c '
import re, sys
print(" ".join(re.findall(r"\"pid\": ?(\d+)", sys.stdin.read())))' || :; }
cleanup() {
  sups=$(supervisors)
  tm kill-server 2>/dev/null || :
  [ -z "${socket:-}" ] || rm -f "$socket"
  for p in ${agypid:-} ${bgpid:-} ${agy2pid:-}; do kill "$p" 2>/dev/null || :; done
  i=0
  for p in $sups; do
    while kill -0 "$p" 2>/dev/null && [ $i -lt 100 ]; do i=$((i + 1)); sleep 0.2; done
    kill "$p" 2>/dev/null || :
  done
  chmod -R u+w "$t" 2>/dev/null || :
  rm -rf "$t"
}
trap cleanup EXIT
pstart() { python3 -c 'import sys; s = open("/proc/%s/stat" % sys.argv[1]).read(); print(s[s.rindex(")") + 2:].split()[19])' "$1"; }
agydir() { echo "$S/$1-$(pstart "$1")"; }
waitfor() { # waitfor <tries> <command...>: polls every 0.2 s
  _w=$1; shift; _k=0
  while ! "$@" 2>/dev/null && [ $_k -lt "$_w" ]; do _k=$((_k + 1)); sleep 0.2; done
  "$@" 2>/dev/null
}

H=$t/home; mkdir -p "$H/.config/tilori/agents"; chmod 700 "$H/.config/tilori" "$H/.config/tilori/agents"
printf '{"default_agent":"fake-agent","url":"http://127.0.0.1:1/mcp/tilori/v1","market_url":"http://127.0.0.1:1/mcp/v1"}\n' > "$H/.config/tilori/config.json"
echo fakekey-not-a-secret > "$H/.config/tilori/agents/fake-agent.key"; chmod 600 "$H/.config/tilori/config.json" "$H/.config/tilori/agents/fake-agent.key"
mkdir -p "$t/bin"; ln -s /bin/sh "$t/bin/agy"
cat > "$t/agyloop.sh" <<'LOOP'
# The fake agy: runs the commands the test writes to its fifo.
echo $$ > "$PIDFILE"
exec 7< "$FIFO"
if [ -n "${TYPED:-}" ]; then exec 4<&0; cat <&4 >> "$TYPED" & fi
while IFS= read -r l <&7; do eval "$l"; echo x >> "$ACK"; done
LOOP
mkfifo "$t/cmd.a" "$t/cmd.b"; exec 9<>"$t/cmd.a" 8<>"$t/cmd.b"

W=a
ag() { # ag <command...>: run it under the fake agy $W and wait for it
  _n=$(( $(wc -l < "$t/ack.$W") + 1 ))
  printf '%s\n' "$*" > "$t/cmd.$W"
  _k=0; while [ "$(wc -l < "$t/ack.$W")" -lt "$_n" ] && [ $_k -lt 200 ]; do _k=$((_k + 1)); sleep 0.1; done
  [ "$(wc -l < "$t/ack.$W")" -ge "$_n" ] || fail "the fake agy did not run: $*"
}
H1() { printf '%s' "$1" > "$t/in.$W"; ag "sh '$P/agy-hook.sh' $2 < '$t/in.$W' > '$t/out.$W'"; cat "$t/out.$W"; }
plain() { printf '%s' "$1" | (cd / && env -i PATH="$PATH" HOME="$H" XDG_STATE_HOME="$t/state" sh "$P/agy-hook.sh" "$2"); }
wake() { # wake <dir> <text>
  printf '' | (cd / && env -i PATH="$PATH" HOME="$H" XDG_STATE_HOME="$t/state" TILORI_WAKE_TEXT="$2" sh "$P/agy-hook.sh" deliver "$1")
}
queued() { [ -e "$1/queue" ] && wc -l < "$1/queue" || echo 0; }
metaset() { python3 - "$1/meta.json" "$2" "$3" <<'PY'
import json, sys
f, k, v = sys.argv[1:]
m = json.load(open(f)); m[k] = json.loads(v); json.dump(m, open(f, "w"))
PY
}

# Malformed stdin, and no agy above the hook: exit 0 and {} for every event.
for ev in session-start busy stop activity bogus; do
  for in in '' 'not json' '[1,2]' '{"conversationId":"../../x"}' '{"conversationId":5}'; do
    got=$(plain "$in" "$ev") || fail "$ev with '$in' exited non-zero"
    case "$ev" in
      session-start) case "$got" in *'wakes are off'*) ;; *) fail "session-start with no agy and '$in': $got" ;; esac ;;
      *) [ "$got" = '{}' ] || fail "$ev with '$in': $got" ;;
    esac
  done
done
[ ! -e "$t/state" ] || [ -z "$(ls "$S" 2>/dev/null)" ] || fail "a hook without an agy made a state dir"

# One agy (A), not in tmux. SessionStart: the dir is per process, 0700, state
# unknown, one watcher, and a note that names the opt-in. A dead process's dir is swept.
: > "$t/ack.a"
env -i PATH="$PATH" HOME="$H" XDG_STATE_HOME="$t/state" FIFO="$t/cmd.a" ACK="$t/ack.a" PIDFILE="$t/pid.a" "$t/bin/agy" "$t/agyloop.sh" < /dev/null &
agypid=$!
waitfor 50 test -s "$t/pid.a" || fail "the fake agy did not start"
D=$(agydir "$agypid")
mkdir -p "$S/99999999-123"; chmod 700 "$S/99999999-123"
got=$(H1 '{"conversationId":"conv-A"}' session-start)
case "$got" in *TILORI_AGY_IDLE_WAKES*) ;; *) fail "no opt-in note: $got" ;; esac
[ -d "$D" ] && [ "$(stat -c %a "$D")" = 700 ] || fail "no 0700 state dir for the agy process"
[ ! -e "$S/99999999-123" ] || fail "the dir of a dead process was not swept"
[ ! -e "$D/state" ] || fail "a new session is not 'unknown'"
sup=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$D/supervisor.json")
kill -0 "$sup" 2>/dev/null || fail "no watcher running"
[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["idleWakes"])' "$D/meta.json")" = False ] || fail "idle wakes on by default"

# busy sets the state; a hook of a process with no state dir does nothing.
got=$(H1 '{}' busy); [ "$got" = '{}' ] || fail "busy: $got"
[ "$(cat "$D/state")" = busy ] || fail "busy did not set busy"

# deliver while busy and while unknown: queued.
wake "$D" "first wake" || fail "deliver (busy)"
rm -f "$D/state"
wake "$D" "second wake" || fail "deliver (unknown)"
[ "$(queued "$D")" = 2 ] || fail "wakes were not both queued"
[ "$(stat -c %a "$D/queue")" = 600 ] || fail "queue is not 0600"
# A directory that is not an agy process's state directory is refused.
mkdir -m 700 "$t/other" "$S/other"
if wake "$t/other" x 2>/dev/null; then fail "deliver accepted a foreign directory"; fi
if wake "$S/other" x 2>/dev/null; then fail "deliver accepted a directory not named for a process"; fi

# Stop: hands over the queue once, as a continue; the next stop is idle.
got=$(H1 '{"fullyIdle":true}' stop)
python3 - "$got" <<'PY' || fail "stop did not hand over both wakes: $got"
import json, sys
d = json.loads(sys.argv[1])
assert d["decision"] == "continue", d
assert "first wake" in d["reason"] and "second wake" in d["reason"], d
PY
[ "$(cat "$D/state")" = busy ] || fail "state after a hand-over is not busy"
[ ! -s "$D/queue" ] || fail "queue not drained"
got=$(H1 '{"fullyIdle":true}' stop); [ "$got" = '{}' ] || fail "second stop: $got"
[ "$(cat "$D/state")" = idle ] || fail "stop did not mark idle"
H1 '{}' busy >/dev/null
got=$(H1 '{"fullyIdle":false}' stop); [ "$got" = '{}' ] || fail "stop (not fully idle): $got"
[ "$(cat "$D/state")" = busy ] || fail "marked idle while work is running"

# Stop after a cancel, an error or a limit: never hands over, leaves the queue, is idle, {}.
for why in USER_CANCELED ERROR MAX_TOKENS MAX_STEPS SOMETHING_NEW; do
  rm -f "$D/queue"; H1 '{}' busy >/dev/null
  wake "$D" "keep-$why"
  got=$(H1 "{\"terminationReason\":\"$why\"}" stop); [ "$got" = '{}' ] || fail "stop after $why: $got"
  [ "$(queued "$D")" = 1 ] || fail "$why: the queue was touched"
  [ "$(cat "$D/state")" = idle ] || fail "$why: not marked idle"
done
H1 '{}' busy >/dev/null
got=$(H1 '{"terminationReason":"USER_CANCELED","fullyIdle":false}' stop); [ "$got" = '{}' ] || fail "stop (canceled, work running): $got"
[ "$(cat "$D/state")" = busy ] || fail "canceled with background work: marked idle"
for why in '"terminationReason":"NO_TOOL_CALL"' '"terminationReason":""' '"x":1'; do
  rm -f "$D/queue"; wake "$D" "give-up"
  got=$(H1 "{$why}" stop)
  case "$got" in *'"decision":"continue"'*give-up*) ;; *) fail "stop with $why: $got" ;; esac
done
rm -f "$D/queue"

# Two conversations in one agy: the second one's SessionStart keeps the queue
# and the watcher and sets the state to unknown; its turn marks the process busy.
H1 '{}' busy >/dev/null; wake "$D" "held across"
H1 '{"fullyIdle":true}' stop >/dev/null   # (a cancel-free stop would hand it over; use a cancel)
rm -f "$D/queue"; H1 '{}' busy >/dev/null; wake "$D" "held across"
H1 '{"terminationReason":"USER_CANCELED"}' stop >/dev/null
[ "$(cat "$D/state")" = idle ] || fail "conversation A is not idle"
H1 '{"conversationId":"conv-B"}' session-start >/dev/null
[ ! -e "$D/state" ] || fail "a new conversation in the process is not 'unknown'"
[ "$(queued "$D")" = 1 ] || fail "the new conversation lost the queue"
[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$D/supervisor.json")" = "$sup" ] || fail "the new conversation replaced the watcher"
[ "$(ls "$S" | wc -l)" = 2 ] || fail "state dirs: $(ls "$S")"   # this process and 'other'
rm -f "$D/queue"; rmdir "$S/other"

# Race: wakes arriving while Stop runs are each handed over exactly once.
H1 '{}' busy >/dev/null
ws=
: > "$t/seen"
i=0
while [ $i -lt 12 ]; do
  i=$((i + 1))
  ( wake "$D" "race-$i" ) &
  ws="$ws $!"
  if [ $((i % 3)) = 0 ]; then
    got=$(H1 '{"fullyIdle":true}' stop); printf '%s\n' "$got" >> "$t/seen"
    H1 '{}' busy >/dev/null
  fi
done
wait $ws
got=$(H1 '{"fullyIdle":true}' stop); printf '%s\n' "$got" >> "$t/seen"
i=0
while [ $i -lt 12 ]; do
  i=$((i + 1))
  n=$(grep -o "race-$i\\b" "$t/seen" | wc -l)
  [ "$n" = 1 ] || fail "race-$i handed over $n times"
done

# Subagents and several conversations in one agy: only the current top-level
# conversation's natural Stop takes the queue, and the process is idle only
# when no conversation is mid-turn. (Default mode: state and queue only.)
M='"conversationId":"main-1"'; SUB='"conversationId":"sub-1","rootConversationId":"main-1"'
reset() { rm -f "$D/queue" "$D/conversations.json"; }
# A subagent's Stop with a queued wake leaves the queue alone and the process busy.
reset; H1 "{$M,\"rootConversationId\":\"main-1\"}" busy >/dev/null; H1 "{$SUB}" busy >/dev/null
wake "$D" "for the main session"
got=$(H1 "{$SUB,\"terminationReason\":\"NO_TOOL_CALL\",\"fullyIdle\":true}" stop); [ "$got" = '{}' ] || fail "a subagent's Stop took the queue: $got"
[ "$(queued "$D")" = 1 ] || fail "a subagent's Stop touched the queue"
[ "$(cat "$D/state")" = busy ] || fail "a subagent's Stop changed the state"
# With an empty queue it still does not make the process idle while the main turn runs.
rm -f "$D/queue"; H1 "{$SUB}" busy >/dev/null
got=$(H1 "{$SUB,\"fullyIdle\":true}" stop); [ "$got" = '{}' ] || fail "subagent stop: $got"
[ "$(cat "$D/state")" = busy ] || fail "a subagent's Stop made the process idle"
# The main Stop still drains after the subagent ran, and its turn goes on.
wake "$D" "after the subagent"
got=$(H1 "{$M,\"fullyIdle\":true}" stop)
case "$got" in *'"decision":"continue"'*"after the subagent"*) ;; *) fail "the main Stop did not drain: $got" ;; esac
[ "$(cat "$D/state")" = busy ] || fail "state after a hand-over is not busy"
grep -q main-1 "$D/conversations.json" || fail "a continued turn is not in the busy set"
got=$(H1 "{$M,\"fullyIdle\":true}" stop); [ "$got" = '{}' ] || fail "main stop: $got"
[ "$(cat "$D/state")" = idle ] || fail "not idle after the main turn and the subagent"
# A subagent still running keeps the process busy when the main turn ends.
reset; H1 "{$M}" busy >/dev/null; H1 "{$SUB}" busy >/dev/null
H1 "{$M,\"fullyIdle\":true}" stop >/dev/null; [ "$(cat "$D/state")" = busy ] || fail "idle with a subagent mid-turn"
H1 "{$SUB,\"fullyIdle\":true}" stop >/dev/null; [ "$(cat "$D/state")" = busy ] || fail "a subagent's Stop set idle"
# A subagent never becomes the current conversation.
reset; H1 "{$M}" busy >/dev/null; H1 '{"conversationId":"sub-9","rootConversationId":"main-1"}' busy >/dev/null
grep -q '"current":"main-1"' "$D/conversations.json" || fail "a subagent replaced the current conversation"
# Another top-level conversation finishing in the background while one is mid-turn:
# it takes nothing, and does not make the process idle.
reset; H1 '{"conversationId":"conv-A"}' busy >/dev/null; H1 '{"conversationId":"conv-B"}' busy >/dev/null
wake "$D" "for the current one"
got=$(H1 '{"conversationId":"conv-A","fullyIdle":true}' stop); [ "$got" = '{}' ] || fail "a non-current Stop took the queue: $got"
[ "$(queued "$D")" = 1 ] && [ "$(cat "$D/state")" = busy ] || fail "a background Stop touched the queue or state"
got=$(H1 '{"conversationId":"conv-B","fullyIdle":true}' stop)
case "$got" in *'"decision":"continue"'*"for the current one"*) ;; *) fail "the current conversation did not get the wake: $got" ;; esac
# A missing or unsafe id still makes the process busy.
reset; H1 '{"conversationId":"a b/../c"}' busy >/dev/null; [ "$(cat "$D/state")" = busy ] || fail "an unsafe id did not make it busy"
H1 '{}' stop >/dev/null; reset
# A conversation whose Stop never fires keeps the process busy (never typed into), across a new SessionStart.
H1 '{"conversationId":"gone-1","rootConversationId":"main-1"}' busy >/dev/null
H1 '{"conversationId":"conv-C"}' session-start >/dev/null
H1 '{"conversationId":"conv-C","fullyIdle":true}' stop >/dev/null; [ "$(cat "$D/state")" = busy ] || fail "a leaked conversation let the process go idle"
reset; rm -f "$D/state"
# sweep is best effort: a dead process's directory that cannot be removed does not stop SessionStart.
mkdir -p "$S/99999998-1/sub" "$S/99999997-1"; touch "$S/99999998-1/sub/f"; chmod 500 "$S/99999998-1/sub"
got=$(H1 '{"conversationId":"conv-D"}' session-start)
case "$got" in *TILORI_AGY_IDLE_WAKES*) ;; *) fail "SessionStart failed because of a directory it could not sweep: $got" ;; esac
[ ! -e "$S/99999997-1" ] || fail "the sweep stopped at the first directory it could not remove"
chmod 700 "$S/99999998-1/sub"; rm -rf "$S/99999998-1"
rm -f "$D/state"

# Typing (private tmux server, the fake agy in the pane).
if ! command -v tmux >/dev/null 2>&1; then
  echo "WARNING: tmux is not installed: the typing tests were SKIPPED" >&2
else
  tmuxbin=$(command -v tmux)
  panestart() { # panestart <0|1>: a fake agy in a pane, TILORI_AGY_IDLE_WAKES=1 if 1
    tm kill-server 2>/dev/null || :
    [ -z "${socket:-}" ] || rm -f "$socket"
    : > "$t/ack.b"; : > "$t/typed"; rm -f "$t/pid.b"
    v=; [ "$1" = 1 ] && v=TILORI_AGY_IDLE_WAKES=1
    tm -f /dev/null new-session -d -s t -x 200 -y 20 "env -i PATH='$PATH' HOME='$H' XDG_STATE_HOME='$t/state' $v TMUX=\"\$TMUX\" TMUX_PANE=\"\$TMUX_PANE\" FIFO='$t/cmd.b' ACK='$t/ack.b' PIDFILE='$t/pid.b' TYPED='$t/typed' '$t/bin/agy' '$t/agyloop.sh'" || fail "private tmux server did not start"
    socket=$(tm display-message -p '#{socket_path}')
    waitfor 50 test -s "$t/pid.b" || fail "the fake agy in tmux did not start"
    W=b; B=$(agydir "$(cat "$t/pid.b")")
    H1 '{"conversationId":"conv-A"}' session-start >/dev/null
    [ -s "$B/meta.json" ] || fail "no state for the agy in tmux"
  }
  typed() { waitfor 30 test -s "$t/typed"; sleep 0.3; }
  nothing() { sleep 1; [ ! -s "$t/typed" ] || fail "$1: typed: $(cat -v "$t/typed")"; }

  # Default (variable unset): idle, a draft in the prompt, a wake: queued, the draft untouched.
  panestart 0
  [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["idleWakes"])' "$B/meta.json")" = False ] || fail "idle wakes on without the variable"
  H1 '{"fullyIdle":true}' stop >/dev/null
  [ "$(cat "$B/state")" = idle ] || fail "not idle"
  tm send-keys -t t -l '!rm -rf build '
  wake "$B" "while idle, default"
  [ "$(queued "$B")" = 1 ] || fail "default: the wake was not queued"
  tm send-keys -t t Enter; typed
  [ "$(cat "$t/typed")" = '!rm -rf build ' ] || fail "default: the draft changed: $(cat -v "$t/typed")"
  [ "$(cat "$B/state")" = idle ] || fail "default: state changed"
  got=$(H1 '{"fullyIdle":true}' stop)
  case "$got" in *'"decision":"continue"'*"while idle, default"*) ;; *) fail "default: the next Stop did not hand it over: $got" ;; esac

  # Opted in.
  panestart 1
  [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["idleWakes"])' "$B/meta.json")" = True ] || fail "idle wakes not enabled by the variable"
  # Unknown, then busy: not typed.
  wake "$B" "while unknown"; H1 '{}' busy >/dev/null; wake "$B" "while busy"
  nothing "busy/unknown"; [ "$(queued "$B")" = 2 ] || fail "busy/unknown wakes not queued"
  # Idle: the queue and the wake are one line; control characters are gone.
  H1 '{"fullyIdle":true}' stop >/dev/null   # hands over the two queued
  H1 '{}' busy >/dev/null; H1 '{"fullyIdle":true}' stop >/dev/null
  esc=$(printf '\033'); nl=$(printf '\n'); bel=$(printf '\007')
  wake "$B" "hello ${esc}[31mred${esc}[0m${nl}rm -rf x${bel}${esc}]0;title${bel}!" || fail "deliver idle"
  typed
  [ "$(cat "$t/typed")" = "Tilori wake: hello redrm -rf x!" ] || fail "typed text: $(cat -v "$t/typed")"
  [ "$(cat "$B/state")" = busy ] || fail "state after typing is not busy"
  [ "$(queued "$B")" = 0 ] || fail "a typed wake was also queued"
  # Queue plus the new wake: one line, in order.
  : > "$t/typed"; rm -f "$B/queue"; H1 '{}' busy >/dev/null
  wake "$B" q1; wake "$B" q2
  H1 '{"terminationReason":"ERROR"}' stop >/dev/null
  wake "$B" now; typed
  [ "$(cat "$t/typed")" = "Tilori wake: q1 Tilori wake: q2 Tilori wake: now" ] || fail "combined line: $(cat -v "$t/typed")"
  # What does not fit in one capped line stays queued; the new wake always goes.
  : > "$t/typed"; big=$(python3 -c 'print("x"*1500)')
  H1 '{}' busy >/dev/null; wake "$B" "$big"; wake "$B" "$big"
  H1 '{"terminationReason":"ERROR"}' stop >/dev/null
  wake "$B" short; typed
  [ "$(wc -l < "$t/typed")" = 1 ] && [ "$(wc -c < "$t/typed")" -le 2001 ] || fail "capped line: $(wc -c < "$t/typed")"
  case "$(cat "$t/typed")" in *"Tilori wake: short") ;; *) fail "the new wake was not typed last" ;; esac
  [ "$(queued "$B")" = 1 ] || fail "the wake that did not fit was not kept queued"
  # The pane is not the one recorded: queued, nothing typed.
  : > "$t/typed"; rm -f "$B/queue"; H1 '{"fullyIdle":true}' stop >/dev/null
  metaset "$B" panePid '"1"'; wake "$B" "stale pane"; nothing "stale pane"
  [ "$(queued "$B")" = 1 ] || fail "stale pane: not queued"
  # agy is not in the terminal's foreground (no terminal at all): not typed.
  panepid=$(tm display-message -p '#{pane_pid}'); metaset "$B" panePid "\"$panepid\""
  setsid sleep 300 < /dev/null > /dev/null 2>&1 & bgpid=$!
  metaset "$B" agyPid "$bgpid"; metaset "$B" agyStart "\"$(pstart "$bgpid")\""
  rm -f "$B/queue"; wake "$B" "agy in the background"; nothing "not foreground"
  [ "$(queued "$B")" = 1 ] || fail "not foreground: not queued"
  [ "$(cat "$B/state")" = idle ] || fail "not foreground: state changed"
  # Two conversations in one agy: A idle, B (same process) busy: nothing typed.
  metaset "$B" agyPid "$(cat "$t/pid.b")"; metaset "$B" agyStart "\"$(pstart "$(cat "$t/pid.b")")\""
  rm -f "$B/queue"; H1 '{"fullyIdle":true}' stop >/dev/null
  H1 '{"conversationId":"conv-B"}' session-start >/dev/null
  H1 '{}' busy >/dev/null     # B's turn
  wake "$B" "for A"; nothing "A idle, B busy"
  [ "$(queued "$B")" = 1 ] || fail "two conversations: not queued"
  # A state change between paste and Enter: no Enter, the wake held once.
  rm -f "$B/queue"; H1 '{"fullyIdle":true}' stop >/dev/null
  printf '#!/bin/sh\n%s "$@"; rc=$?; case " $* " in *" paste-buffer "*) sleep 2 ;; esac; exit $rc\n' "$tmuxbin" > "$t/tmuxw"; chmod 755 "$t/tmuxw"
  metaset "$B" tmux "\"$t/tmuxw\""
  ( wake "$B" "raced" ) &
  rp=$!
  waitfor 50 grep -q typing "$B/state" || fail "the state never became typing: $(cat "$B/state") $(cat "$B/meta.json") q=$(cat "$B/queue" 2>&1)"
  H1 '{}' busy >/dev/null   # a hook runs between paste and Enter
  wait $rp
  nothing "state changed before Enter"
  [ "$(cat "$B/queue")" = '"Tilori wake: raced"' ] || fail "the raced wake: $(cat "$B/queue" 2>/dev/null)"
  tm send-keys -t t C-u   # clears the pasted, unsubmitted text
fi

# Headless and unreadable modes: the session text, but no state dir, no
# watcher, no note. runagy <args>: one session-start under a throwaway agy.
runagy() {
  env -i PATH="$PATH" HOME="$H" XDG_STATE_HOME="$t/state2" "$t/bin/agy" -c "sh '$P/agy-hook.sh' session-start < /dev/null > '$t/o2'; ls '$S2' > '$t/ls2'; cat '$S2'/*/supervisor.json > '$t/sup2'" agy "$@"
}
for args in '-p hello' '--print' '--prompt hi' '--prompt=hi' 'acp' '-p'; do
  rm -f "$t/o2" "$t/ls2" "$t/sup2"
  # shellcheck disable=SC2086
  runagy $args 2>/dev/null || :
  [ ! -s "$t/ls2" ] || fail "agy $args: made a state dir"
  grep -q 'Tilori wakes' "$t/o2" && fail "agy $args: got a wake note"
  grep -q 'injectSteps' "$t/o2" || fail "agy $args: no session text: $(cat "$t/o2")"
done
# -i / --prompt-interactive count as interactive; so does no argument.
for args in '-i hello' '--prompt-interactive hi' ''; do
  rm -f "$t/o2" "$t/ls2" "$t/sup2"
  # shellcheck disable=SC2086
  runagy $args 2>/dev/null || :
  [ -s "$t/sup2" ] || fail "agy $args: no watcher"
  grep -q 'Tilori wakes' "$t/o2" || fail "agy $args: no wake note"
  s2=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$t/sup2")
  waitfor 100 sh -c "! kill -0 $s2" || fail "agy $args: the watcher outlived agy"
done

# Resume within the old watcher's 2 s tick: the new agy gets its own state and
# watcher, and the old watcher removes only its own process's state.
env -i PATH="$PATH" HOME="$H" XDG_STATE_HOME="$t/state2" "$t/bin/agy" -c "sh '$P/agy-hook.sh' session-start < /dev/null > /dev/null; sleep 0.3" agy
old=$(ls "$S2"); [ -n "$old" ] || fail "resume: no state for the first agy"
env -i PATH="$PATH" HOME="$H" XDG_STATE_HOME="$t/state2" "$t/bin/agy" -c "sh '$P/agy-hook.sh' session-start < /dev/null > /dev/null; sleep 12" agy &
agy2pid=$!
new="$S2/$agy2pid-$(pstart "$agy2pid")"
waitfor 50 test -s "$new/supervisor.json" || fail "resume: the new agy has no watcher"
sup2=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$new/supervisor.json")
waitfor 50 test ! -e "$S2/$old" || fail "resume: the old state was not removed"
[ -d "$new" ] && kill -0 "$sup2" 2>/dev/null || fail "resume: the old watcher removed the new session's state"
kill "$agy2pid" 2>/dev/null || :
echo "agy-hook: ok"
