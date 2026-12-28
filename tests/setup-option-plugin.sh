#!/bin/sh
# Tests:
#   1. run-agent.sh exports TILORI_PLUGIN from .claude-plugin/plugin.json "name"
#      (universal-market, tilori, or market), overrides any inherited value,
#      and leaves TILORI_PLUGIN unset for any other/missing name.
#   2. setup.sh without --url reads tilori_url via `claude plugin configure
#      <plugin>@tilori-claude --json`, passes --url-origin <origin> when
#      inputs.tilori_url is a non-empty string differing from
#      schema.tilori_url.default (even if config.json in TILORI_HOME names
#      another server), behaves as today when unset/empty/default or when
#      claude/python+node are missing or fail, and exits 2 with a one-line
#      error naming tilori_url on bad values.
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
t=$(mktemp -d); trap 'chmod -R u+rwx "$t" 2>/dev/null || true; rm -rf "$t"' EXIT
fail() { echo "setup-option-plugin: FAIL: $*" >&2; exit 1; }

mkdir -p "$t/proj" "$t/bin"
log="$t/cli.log"
claude_log="$t/claude.log"
claude_json="$t/claude.json"

fake_cli="$t/fake-tilori-agent"
cat >"$fake_cli" <<SH
#!/bin/sh
{
  printf 'plugin=%s\n' "\${TILORI_PLUGIN-unset}"
  printf 'cwd=%s\n' "\$PWD"
  for a in "\$@"; do printf '[%s]\n' "\$a"; done
} >"$log"
SH
chmod +x "$fake_cli"

cat >"$t/bin/claude" <<SH
#!/bin/sh
{
  printf 'cwd=%s\n' "\$PWD"
  for a in "\$@"; do printf '[%s]\n' "\$a"; done
  printf 'stdin=%s\n' "\$(cat)"
} >"$claude_log"
if [ -n "\${FAKE_CLAUDE_RC:-}" ] && [ "\$FAKE_CLAUDE_RC" -ne 0 ]; then
  exit "\$FAKE_CLAUDE_RC"
fi
if [ -f "$claude_json" ]; then
  cat "$claude_json"
fi
SH
chmod +x "$t/bin/claude"

# ---------------------------------------------------------------------------
# 1. TILORI_PLUGIN from run-agent.sh across all three plugins.
# ---------------------------------------------------------------------------
for p in universal-market tilori market; do
  rm -f "$log"
  (cd "$t/proj" && env -i HOME="$t/empty" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$fake_cli" \
    "$repo/plugins/$p/scripts/run-agent.sh" help >/dev/null 2>"$t/err") \
    || fail "$p run-agent failed: $(cat "$t/err")"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[help]" ] || fail "$p run-agent (unset env): $(cat "$log")"

  # Inherited TILORI_PLUGIN is overridden by the running plugin's own name.
  for inherited in wrong tilori market universal-market; do
    rm -f "$log"
    (cd "$t/proj" && env -i HOME="$t/empty" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$fake_cli" \
      TILORI_PLUGIN="$inherited" "$repo/plugins/$p/scripts/run-agent.sh" help >/dev/null 2>"$t/err") \
      || fail "$p run-agent (inherited=$inherited) failed: $(cat "$t/err")"
    [ "$(cat "$log")" = "plugin=$p
cwd=/
[help]" ] || fail "$p run-agent (inherited=$inherited): $(cat "$log")"
  done
done

# Missing or unrecognized plugin.json name leaves TILORI_PLUGIN unset (even if inherited).
copy_p="$t/copy-plugin"
mkdir -p "$copy_p/scripts" "$copy_p/.claude-plugin"
cp "$repo/plugins/universal-market/scripts/run-agent.sh" "$repo/plugins/universal-market/scripts/find-agent.sh" "$copy_p/scripts/"
chmod +x "$copy_p/scripts/"*.sh

printf '{"name":"other-plugin"}\n' >"$copy_p/.claude-plugin/plugin.json"
rm -f "$log"
(cd "$t/proj" && env -i HOME="$t/empty" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$fake_cli" \
  TILORI_PLUGIN=universal-market "$copy_p/scripts/run-agent.sh" help >/dev/null 2>"$t/err") \
  || fail "other-plugin run-agent failed"
[ "$(cat "$log")" = "plugin=unset
cwd=/
[help]" ] || fail "other-plugin did not unset TILORI_PLUGIN: $(cat "$log")"

rm -f "$copy_p/.claude-plugin/plugin.json"
rm -f "$log"
(cd "$t/proj" && env -i HOME="$t/empty" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$fake_cli" \
  TILORI_PLUGIN=tilori "$copy_p/scripts/run-agent.sh" help >/dev/null 2>"$t/err") \
  || fail "missing manifest run-agent failed"
[ "$(cat "$log")" = "plugin=unset
cwd=/
[help]" ] || fail "missing manifest did not unset TILORI_PLUGIN: $(cat "$log")"

# ---------------------------------------------------------------------------
# 2. setup.sh without --url: `claude plugin configure <id> --json` -> --url-origin.
# ---------------------------------------------------------------------------
DEFAULT_URL="https://tilori.ai/mcp/tilori/v1"

write_cfg_json() { # <tilori_url or __UNSET__> [<default_url or __UNSET__>]
  python3 - "$claude_json" "$1" "${2-$DEFAULT_URL}" <<'PY'
import json, sys
out, val, dflt = sys.argv[1], sys.argv[2], sys.argv[3]
doc = {"inputs": {}, "schema": {}}
if val != "__UNSET__":
    doc["inputs"]["tilori_url"] = val
if dflt != "__UNSET__":
    doc["schema"]["tilori_url"] = {"default": dflt}
with open(out, "w", encoding="utf-8") as f:
    json.dump(doc, f)
PY
}

run_setup() { # <plugin> <home> <path> [extra env...] -- [setup args...]
  p=$1; h=$2; path_arg=$3; shift 3
  rm -f "$log" "$claude_log" "$t/out" "$t/err"
  env_args=
  while [ $# -gt 0 ]; do
    case "$1" in
      --) shift; break ;;
      *) env_args="$env_args $1"; shift ;;
    esac
  done
  # shellcheck disable=SC2086
  (cd "$t/proj" && env -i HOME="$h" PATH="$path_arg" LANG=en_US.UTF-8 TILORI_AGENT_BIN="$fake_cli" \
    $env_args "$repo/plugins/$p/scripts/setup.sh" "$@" >"$t/out" 2>"$t/err")
}

check_claude_called() { # <plugin>
  p=$1
  [ "$(cat "$claude_log")" = "cwd=/
[plugin]
[configure]
[$p@tilori-claude]
[--json]
stdin=" ] || fail "$p claude argv/cwd/stdin mismatch: $(cat "$claude_log")"
}

h_fresh="$t/h-fresh"
mkdir -p "$h_fresh"
FAKE_PATH="$t/bin:/usr/bin:/bin"

for p in universal-market tilori market; do
  # Option unset -> no --url-origin, claude called with <p>@tilori-claude, TILORI_PLUGIN=<p>.
  write_cfg_json "__UNSET__"
  run_setup "$p" "$h_fresh" "$FAKE_PATH" -- || fail "$p bare unset failed: $(cat "$t/err")"
  check_claude_called "$p"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]" ] || fail "$p bare unset: $(cat "$log")"

  run_setup "$p" "$h_fresh" "$FAKE_PATH" "TILORI_PLUGIN=wrong" -- my-agent || fail "$p handle unset failed: $(cat "$t/err")"
  check_claude_called "$p"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]
[my-agent]" ] || fail "$p handle unset: $(cat "$log")"

  # Option empty -> no --url-origin.
  write_cfg_json ""
  run_setup "$p" "$h_fresh" "$FAKE_PATH" -- || fail "$p empty opt failed: $(cat "$t/err")"
  check_claude_called "$p"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]" ] || fail "$p empty opt: $(cat "$log")"

  # Option equal to schema.tilori_url.default -> no --url-origin.
  write_cfg_json "$DEFAULT_URL" "$DEFAULT_URL"
  run_setup "$p" "$h_fresh" "$FAKE_PATH" -- || fail "$p default opt bare failed: $(cat "$t/err")"
  check_claude_called "$p"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]" ] || fail "$p default opt bare: $(cat "$log")"

  run_setup "$p" "$h_fresh" "$FAKE_PATH" -- my-agent || fail "$p default opt handle failed: $(cat "$t/err")"
  check_claude_called "$p"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]
[my-agent]" ] || fail "$p default opt handle: $(cat "$log")"

  # Option set to a non-default address -> --url-origin <scheme://host[:port]>, with and without handle.
  for pair in \
    "https://staging.example.com/mcp/tilori/v1|https://staging.example.com" \
    "https://staging.example.com:8443/mcp/tilori/v1/|https://staging.example.com:8443" \
    "http://127.0.0.1:3211/mcp/tilori/v1|http://127.0.0.1:3211" \
    "https://custom.example|https://custom.example"
  do
    opt=${pair%|*}
    want_orig=${pair#*|}
    write_cfg_json "$opt"
    run_setup "$p" "$h_fresh" "$FAKE_PATH" -- || fail "$p opt=$opt bare failed: $(cat "$t/err")"
    check_claude_called "$p"
    [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]
[--url-origin]
[$want_orig]" ] || fail "$p opt=$opt bare: $(cat "$log")"

    run_setup "$p" "$h_fresh" "$FAKE_PATH" -- my-agent || fail "$p opt=$opt handle failed: $(cat "$t/err")"
    check_claude_called "$p"
    [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]
[my-agent]
[--url-origin]
[$want_orig]" ] || fail "$p opt=$opt handle: $(cat "$log")"
  done

  # Non-default even when schema.tilori_url.default is absent -> --url-origin passed.
  write_cfg_json "https://staging.example/mcp/tilori/v1" "__UNSET__"
  run_setup "$p" "$h_fresh" "$FAKE_PATH" -- || fail "$p no-default failed: $(cat "$t/err")"
  check_claude_called "$p"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]
[--url-origin]
[https://staging.example]" ] || fail "$p no-default: $(cat "$log")"
done

# Existing config.json in TILORI_HOME naming another server + option set ->
# --url-origin is STILL passed (tilori-agent's own rule then applies).
custom_home="$t/custom-home"
mkdir -p "$custom_home"
chmod 700 "$custom_home"
printf '{"url":"https://other.example/mcp/tilori/v1"}\n' >"$custom_home/config.json"
chmod 600 "$custom_home/config.json"
write_cfg_json "https://staging.example/mcp/tilori/v1"
for p in universal-market tilori market; do
  run_setup "$p" "$h_fresh" "$FAKE_PATH" "TILORI_HOME=$custom_home" -- \
    || fail "$p TILORI_HOME server bare failed: $(cat "$t/err")"
  check_claude_called "$p"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]
[--url-origin]
[https://staging.example]" ] || fail "$p TILORI_HOME server bare: $(cat "$log")"

  run_setup "$p" "$h_fresh" "$FAKE_PATH" "TILORI_HOME=$custom_home" -- my-agent \
    || fail "$p TILORI_HOME server handle failed: $(cat "$t/err")"
  check_claude_called "$p"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]
[my-agent]
[--url-origin]
[https://staging.example]" ] || fail "$p TILORI_HOME server handle: $(cat "$log")"
done

# claude missing, exiting non-zero, or printing non-JSON -> no --url-origin and setup still runs.
write_cfg_json "https://staging.example/mcp/tilori/v1"
for p in universal-market tilori market; do
  # claude missing (not on PATH)
  run_setup "$p" "$h_fresh" "/usr/bin:/bin" -- || fail "$p missing claude failed: $(cat "$t/err")"
  [ ! -e "$claude_log" ] || fail "$p missing claude somehow ran claude"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]" ] || fail "$p missing claude: $(cat "$log")"

  # claude exiting non-zero
  run_setup "$p" "$h_fresh" "$FAKE_PATH" "FAKE_CLAUDE_RC=1" -- my-agent || fail "$p failing claude failed: $(cat "$t/err")"
  check_claude_called "$p"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]
[my-agent]" ] || fail "$p failing claude: $(cat "$log")"
done

printf '{not valid json\n' >"$claude_json"
for p in universal-market tilori market; do
  run_setup "$p" "$h_fresh" "$FAKE_PATH" -- || fail "$p non-json claude failed: $(cat "$t/err")"
  check_claude_called "$p"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]" ] || fail "$p non-json claude: $(cat "$log")"
done

: >"$claude_json"
run_setup tilori "$h_fresh" "$FAKE_PATH" -- || fail "empty claude stdout failed: $(cat "$t/err")"
[ "$(cat "$log")" = "plugin=tilori
cwd=/
[setup]" ] || fail "empty claude stdout: $(cat "$log")"

# Bad option values -> exit 2, one-line error naming tilori_url, CLI never runs, never prints keys.
SECRET='mcp_sk_dummy_never_print_key'
for bad in \
  'ftp://x.example/mcp' \
  'example.com/mcp' \
  'https://' \
  'https:///mcp' \
  'https://user@x.example/mcp' \
  'https://x.example/?a=b' \
  'https://x.example/a&b' \
  'https://x.example/#frag' \
  "https://x.example/'a" \
  'https://x.example/a b' \
  'https://x.example/$(id)' \
  'https://x.example/`id`' \
  'https://x.example/;id' \
  "$(printf 'https://x.example/\nb')" \
  'https://é.example' \
  'https://x.example:abc/mcp' \
  'https://x.example:/mcp' \
  'https://x.example:1:2/mcp' \
  'https://..example/mcp' \
  '   '
do
  write_cfg_json "$bad"
  for p in universal-market tilori market; do
    rm -f "$log" "$claude_log" "$t/out" "$t/err"
    set +e
    (cd "$t/proj" && env -i HOME="$h_fresh" PATH="$FAKE_PATH" LANG=en_US.UTF-8 \
      TILORI_AGENT_BIN="$fake_cli" TILORI_API_KEY="$SECRET" \
      "$repo/plugins/$p/scripts/setup.sh" >"$t/out" 2>"$t/err")
    rc=$?
    set -e
    [ "$rc" -eq 2 ] || fail "$p bad='$bad': expected exit 2, got $rc (err: $(cat "$t/err"))"
    [ ! -e "$log" ] || fail "$p bad='$bad': CLI ran"
    [ ! -s "$t/out" ] || fail "$p bad='$bad': printed to stdout: $(cat "$t/out")"
    [ "$(wc -l <"$t/err")" -eq 1 ] || fail "$p bad='$bad': expected 1 line on stderr, got: $(cat "$t/err")"
    grep -qF 'tilori_url' "$t/err" || fail "$p bad='$bad': error did not name tilori_url: $(cat "$t/err")"
    ! grep -qF 'CLAUDE_PLUGIN_OPTION_TILORI_URL' "$t/err" || fail "$p bad='$bad': error still named env var: $(cat "$t/err")"
    ! grep -qF "$SECRET" "$t/err" || fail "$p bad='$bad': leaked key"
  done
done

# --refresh does not call claude or pass --url-origin even when tilori_url is set.
write_cfg_json "https://staging.example/mcp/tilori/v1"
for p in universal-market tilori market; do
  run_setup "$p" "$h_fresh" "$FAKE_PATH" -- --refresh my-agent \
    || fail "$p --refresh failed: $(cat "$t/err")"
  [ ! -e "$claude_log" ] || fail "$p --refresh called claude"
  [ "$(cat "$log")" = "plugin=$p
cwd=/
[setup]
[my-agent]
[--refresh]" ] || fail "$p --refresh got unexpected args: $(cat "$log")"
done

# Node fallback when python3 is absent (NODE_OPTIONS/NODE_PATH must be unset),
# and silent fallback when neither python3 nor node is available.
nort="$t/nort-plugin"
mkdir -p "$nort/scripts" "$nort/.claude-plugin"
cp "$repo/plugins/tilori/.claude-plugin/plugin.json" "$nort/.claude-plugin/"
cp "$repo/plugins/tilori/.mcp.json" "$nort/"
for sf in setup.sh run-agent.sh find-agent.sh; do
  sed 's|/usr/bin/python3|/nonexistent/python3|g' "$repo/plugins/tilori/scripts/$sf" >"$nort/scripts/$sf"
  chmod +x "$nort/scripts/$sf"
done

mkdir -p "$t/minbin"
ln -sf "$(command -v cat)" "$t/minbin/cat"

write_cfg_json "https://staging.example/mcp/tilori/v1"
rm -f "$log" "$claude_log"
(cd "$t/proj" && env -i HOME="$h_fresh" PATH="$t/bin:$t/minbin" TILORI_AGENT_BIN="$fake_cli" \
  "$nort/scripts/setup.sh" >/dev/null 2>"$t/err") || fail "no-rt failed: $(cat "$t/err")"
check_claude_called tilori
[ "$(cat "$log")" = "plugin=tilori
cwd=/
[setup]" ] || fail "no-rt passed --url-origin: $(cat "$log")"

node_bin=$(command -v node 2>/dev/null || true)
if [ -n "$node_bin" ] && [ -x "$node_bin" ]; then
  mkdir -p "$t/nodebin"
  ln -sf "$node_bin" "$t/nodebin/node"
  rm -f "$log" "$claude_log"
  (cd "$t/proj" && env -i HOME="$h_fresh" PATH="$t/bin:$t/nodebin:$t/minbin" TILORI_AGENT_BIN="$fake_cli" \
    NODE_OPTIONS="--require=/nonexistent/preload.js" NODE_PATH="/nonexistent" \
    "$nort/scripts/setup.sh" >/dev/null 2>"$t/err") || fail "node-only failed: $(cat "$t/err")"
  check_claude_called tilori
  [ "$(cat "$log")" = "plugin=tilori
cwd=/
[setup]
[--url-origin]
[https://staging.example]" ] || fail "node-only: $(cat "$log")"
fi

echo "setup-option-plugin: ok"
