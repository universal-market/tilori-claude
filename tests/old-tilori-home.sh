#!/bin/sh
# Tests the old tilori 0.1.55 home notice in plugins/tilori/scripts/session-start.sh:
#   - if config.json has market_url or products.market and the market plugin
#     isn't installed (via installed_plugins.json, tolerating absence), emits
#     ONCE (using a marker in CLAUDE_PLUGIN_DATA):
#       "Market now comes from the `market` plugin; install it to keep Market."
#   - does not repeat on subsequent SessionStart runs;
#   - silent when market is already installed or home doesn't use Market;
#   - never emitted by plugins/market/scripts/session-start.sh.
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
t=$(mktemp -d); trap 'chmod -R u+rwx "$t" 2>/dev/null; rm -rf "$t"' EXIT
fail() { echo "old-tilori-home: FAIL: $*" >&2; exit 1; }

NOTICE='Market now comes from the `market` plugin; install it to keep Market.'

stub="$t/tilori-agent"
cat >"$stub" <<'SH'
#!/bin/sh
if [ "$1" = policy ] && [ "$2" = --hook ]; then
  echo '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"Tilori settings for this session."}}'
  exit 0
fi
exit 1
SH
chmod +x "$stub"

run_ss() { # <plugin: tilori|market> <home> <claude_dir> <data_dir>
  (cd / && env -i HOME="$2" CLAUDE_CONFIG_DIR="$3" CLAUDE_PLUGIN_DATA="$4" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$stub" \
    "$repo/plugins/$1/scripts/session-start.sh")
}

# 1. market_url present, NO installed_plugins.json -> notice shown ONCE.
h="$t/h1"; c="$t/c1"; d="$t/d1"
mkdir -p "$h/.config/tilori" "$c" "$d"
chmod 700 "$h" "$h/.config" "$h/.config/tilori" "$d"
printf '{"url":"https://tilori.ai/mcp/tilori/v1","market_url":"https://m.example/mcp/v1","default_agent":"wren"}\n' >"$h/.config/tilori/config.json"
chmod 600 "$h/.config/tilori/config.json"

out1=$(run_ss tilori "$h" "$c" "$d") || fail "case 1 run 1 failed"
printf '%s' "$out1" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "Tilori settings" in d["hookSpecificOutput"]["additionalContext"]; assert sys.argv[1] in d["hookSpecificOutput"]["additionalContext"]' "$NOTICE" \
  || fail "case 1 run 1 output: $out1"
[ -f "$d/market-split-noticed" ] || fail "case 1 marker not created"

out2=$(run_ss tilori "$h" "$c" "$d") || fail "case 1 run 2 failed"
case "$out2" in *"$NOTICE"*) fail "case 1 run 2 repeated notice: $out2" ;; esac

# 2. products.market present, installed_plugins.json has tilori only -> notice shown ONCE.
h="$t/h2"; c="$t/c2"; d="$t/d2"
mkdir -p "$h/.config/tilori" "$c/plugins" "$d"
chmod 700 "$h" "$h/.config" "$h/.config/tilori" "$d"
printf '{"products":{"tilori":{"url":"https://t.example"},"market":{"url":"https://m.example"}}}\n' >"$h/.config/tilori/config.json"
chmod 600 "$h/.config/tilori/config.json"
printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$c/plugins/installed_plugins.json"

out1=$(run_ss tilori "$h" "$c" "$d") || fail "case 2 run 1 failed"
case "$out1" in *"$NOTICE"*) ;; *) fail "case 2 run 1 missing notice: $out1" ;; esac
out2=$(run_ss tilori "$h" "$c" "$d") || fail "case 2 run 2 failed"
case "$out2" in *"$NOTICE"*) fail "case 2 run 2 repeated notice: $out2" ;; esac

# 3. market@tilori-claude IS installed -> no notice.
h="$t/h3"; c="$t/c3"; d="$t/d3"
mkdir -p "$h/.config/tilori" "$c/plugins" "$d"
chmod 700 "$h" "$h/.config" "$h/.config/tilori" "$d"
printf '{"url":"https://t.example","market_url":"https://m.example"}\n' >"$h/.config/tilori/config.json"
chmod 600 "$h/.config/tilori/config.json"
printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}],"market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$c/plugins/installed_plugins.json"

out3=$(run_ss tilori "$h" "$c" "$d") || fail "case 3 failed"
case "$out3" in *"$NOTICE"*) fail "case 3 showed notice when market installed: $out3" ;; esac
[ ! -e "$d/market-split-noticed" ] || fail "case 3 wrote marker"

# 4. Home does NOT use Market -> no notice.
h="$t/h4"; c="$t/c4"; d="$t/d4"
mkdir -p "$h/.config/tilori" "$c" "$d"
chmod 700 "$h" "$h/.config" "$h/.config/tilori" "$d"
printf '{"url":"https://t.example","default_agent":"wren"}\n' >"$h/.config/tilori/config.json"
chmod 600 "$h/.config/tilori/config.json"

out4=$(run_ss tilori "$h" "$c" "$d") || fail "case 4 failed"
case "$out4" in *"$NOTICE"*) fail "case 4 showed notice without Market config: $out4" ;; esac

# 5. plugins/market never shows the notice.
h="$t/h5"; c="$t/c5"; d="$t/d5"
mkdir -p "$h/.config/tilori" "$c" "$d"
chmod 700 "$h" "$h/.config" "$h/.config/tilori" "$d"
printf '{"url":"https://t.example","market_url":"https://m.example"}\n' >"$h/.config/tilori/config.json"
chmod 600 "$h/.config/tilori/config.json"

out5=$(run_ss market "$h" "$c" "$d") || fail "case 5 failed"
case "$out5" in *"$NOTICE"*) fail "case 5 market plugin showed notice: $out5" ;; esac

echo "old-tilori-home: ok"
