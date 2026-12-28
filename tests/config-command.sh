#!/bin/sh
# Tests scripts/config.sh (/universal-market:config) against a stub CLI that records
# its argv: valid input reaches `tilori-agent config` as separate arguments,
# anything else exits 2 without running the CLI, there is no --agent, and a
# hostile cwd or "." PATH entry runs nothing.
set -eu
cd "$(dirname "$0")/.."
script="$PWD/plugins/universal-market/scripts/config.sh"
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
chmod 700 "$t"
fail() { echo "config-command: FAIL: $1" >&2; exit 1; }
stub="$t/tilori-agent"
log="$t/argv"
cat >"$stub" <<EOF
#!/bin/sh
printf '%s\n' "cwd=\$PWD" "\$@" >"$log"
EOF
chmod +x "$stub"
# A hostile project directory: every external command shadowed.
p="$t/project"
mkdir -p "$p"
for c in sed printf cat sh dirname readlink pwd test; do
  printf '#!/bin/sh\necho EVIL >"%s/evil"\n' "$t" >"$p/$c"
  chmod +x "$p/$c"
done
run() { # run <args...>: prints the exit code; the stub's argv lands in $log
  rm -f "$log"
  (cd "$p" && env -i HOME="$t" PATH=".:/usr/bin:/bin" TILORI_AGENT_BIN="$stub" /bin/sh "$script" "$@" 2>/dev/null) && echo 0 || echo $?
}
argv() { tr '\n' ' ' <"$log" | sed 's/ $//'; }

# Show.
[ "$(run)" = 0 ] || fail "bare show"
[ "$(argv)" = "cwd=/ config show" ] || fail "bare show argv: $(argv)"
[ "$(run show)" = 0 ] && [ "$(argv)" = "cwd=/ config show" ] || fail "show"

# Set, one or several, each its own argument.
[ "$(run stall_minutes=60)" = 0 ] || fail "set"
[ "$(argv)" = "cwd=/ config set stall_minutes=60" ] || fail "set argv: $(argv)"
[ "$(run stall_minutes=1440 reminder.every_minutes=15 owner_decision_check=on)" = 0 ] || fail "set several"
[ "$(sed -n '$=' "$log")" = 6 ] || fail "set several: $(argv)"
[ "$(run stall_minutes=007)" = 0 ] || fail "leading zeros"
[ "$(run stall_minutes=0)" = 0 ] || fail "stall_minutes 0"
[ "$(argv)" = "cwd=/ config set stall_minutes=0" ] || fail "stall_minutes argv: $(argv)"
[ "$(run reminder.every_minutes=1440)" = 0 ] || fail "reminder.every_minutes 1440"
# owner_decision_check takes on or off only (UNI-957).
for v in on off; do
  [ "$(run owner_decision_check=$v)" = 0 ] || fail "owner_decision_check=$v"
  [ "$(argv)" = "cwd=/ config set owner_decision_check=$v" ] || fail "owner_decision_check=$v argv: $(argv)"
done
[ "$(run reset owner_decision_check)" = 0 ] || fail "reset owner_decision_check"
[ "$(argv)" = "cwd=/ config reset owner_decision_check" ] || fail "reset owner_decision_check argv: $(argv)"

# Reset.
[ "$(run reset stall_minutes owner_decision_check)" = 0 ] || fail "reset"
[ "$(argv)" = "cwd=/ config reset stall_minutes owner_decision_check" ] || fail "reset argv: $(argv)"

reason() { (cd "$p" && env -i HOME="$t" PATH=".:/usr/bin:/bin" TILORI_AGENT_BIN="$stub" /bin/sh "$script" "$@" 2>&1 >/dev/null | head -1) || :; }

# Server-managed keys are refused for both set and reset without running the CLI.
for k in wakes_per_hour direct_wakes_per_hour pause_seconds post_wake_minutes; do
  [ "$(run "$k=10")" = 2 ] || fail "accepted set $k"
  [ ! -e "$log" ] || fail "ran the CLI for set $k"
  [ "$(reason "$k=10")" = "tilori: $k is managed by the server now" ] || fail "set $k reason: $(reason "$k=10")"
  [ "$(run reset "$k")" = 2 ] || fail "accepted reset $k"
  [ ! -e "$log" ] || fail "ran the CLI for reset $k"
  [ "$(reason reset "$k")" = "tilori: $k is managed by the server now" ] || fail "reset $k reason: $(reason reset "$k")"
done

# Refused before the CLI runs: exit 2, no argv recorded.
for bad in \
  "url=https://evil.example" "exec=1" "trusted_owners=1" "inbox=0" "direct_messages=1" \
  "stall_minutes=1441" \
  "reminder.every_minutes=14" "reminder.every_minutes=1441" "stall_minutes=999999" \
  "stall_minutes=-1" "stall_minutes=3.5" "stall_minutes=1e2" "stall_minutes=" "stall_minutes" \
  "stall_minutes=35;id" 'stall_minutes=$(id)' "stall_minutes=35 x" "--agent" "--agent=pax" "set" "show extra" \
  "owner_decision_check=1" "owner_decision_check=yes" "owner_decision_check=" "owner_decision_check" "stall_minutes=on"; do
  [ "$(run "$bad")" = 2 ] || fail "accepted: $bad"
  [ ! -e "$log" ] || fail "ran the CLI for: $bad"
done
[ "$(run --agent pax stall_minutes=60)" = 2 ] || fail "accepted --agent"
[ "$(run stall_minutes=60 url=x)" = 2 ] || fail "accepted a bad key after a good one"
[ ! -e "$log" ] || fail "partial run"
[ "$(run reset)" = 2 ] || fail "bare reset"
[ "$(run reset url)" = 2 ] || fail "reset url"
[ "$(run reset reminder.every_minutes)" = 2 ] || fail "reset reminder"
[ "$(run show stall_minutes=60)" = 2 ] || fail "show with args"
# Each refusal names what was wrong before the usage line.
[ "$(reason stall_minutes=2000)" = "tilori: stall_minutes=2000 is out of range (0-1440)" ] || fail "range reason: $(reason stall_minutes=2000)"
[ "$(reason stall_minutes=999999)" = "tilori: stall_minutes=999999 is out of range (0-1440)" ] || fail "long reason"
[ "$(reason stall_minutes=x)" = "tilori: stall_minutes needs a whole number (0-1440)" ] || fail "number reason: $(reason stall_minutes=x)"
[ "$(reason foo=1)" = "tilori: unknown key foo" ] || fail "key reason: $(reason foo=1)"
[ "$(reason owner_decision_check=1)" = "tilori: owner_decision_check takes on or off" ] || fail "flag reason: $(reason owner_decision_check=1)"
[ "$(reason reset foo)" = "tilori: unknown key foo" ] || fail "reset key reason"
[ "$(reason reset reminder.every_minutes)" = "tilori: reminder.every_minutes has no reset; turn the reminder off by hand" ] || fail "reminder reason"
[ "$(reason --agent)" = "tilori: expected key=<number>" ] || fail "shape reason: $(reason --agent)"
# trust_server (UNI-556): on or off, alone.
for v in on off; do
  [ "$(run trust_server=$v)" = 0 ] || fail "trust_server=$v"
  [ "$(argv)" = "cwd=/ config set trust_server=$v" ] || fail "trust_server=$v argv: $(argv)"
done
for bad in "trust_server=yes" "trust_server=" "trust_server" "trust_server=https://evil.example" "trust_server=1"; do
  [ "$(run "$bad")" = 2 ] || fail "accepted: $bad"
  [ ! -e "$log" ] || fail "ran the CLI for: $bad"
done
[ "$(run trust_server=on stall_minutes=60)" = 2 ] || fail "trust_server with another key"
[ "$(run stall_minutes=60 trust_server=on)" = 2 ] || fail "another key with trust_server"
[ "$(run reset trust_server)" = 2 ] || fail "reset trust_server"
[ ! -e "$log" ] || fail "partial trust_server run"
[ "$(reason trust_server=yes)" = "tilori: trust_server takes on or off" ] || fail "trust reason: $(reason trust_server=yes)"
[ ! -e "$t/evil" ] || fail "ran a command from the project directory"

# All three plugins mark /<plugin>:config as user-only (disable-model-invocation: true)
# in their YAML frontmatter.
python3 - "$PWD" <<'PY' || fail "commands/config.md frontmatter missing disable-model-invocation: true"
import os, sys

repo = sys.argv[1]
for plugin in ("tilori", "market", "universal-market"):
    path = os.path.join(repo, "plugins", plugin, "commands", "config.md")
    with open(path, encoding="utf-8") as f:
        lines = [line.rstrip("\r\n") for line in f]
    assert lines and lines[0] == "---", f"{path}: missing opening frontmatter delimiter"
    try:
        end = lines.index("---", 1)
    except ValueError:
        raise AssertionError(f"{path}: missing closing frontmatter delimiter")
    frontmatter = lines[1:end]
    assert "disable-model-invocation: true" in frontmatter, (
        f"{path}: frontmatter lacks disable-model-invocation: true: {frontmatter}"
    )
PY

echo "config-command: ok"
