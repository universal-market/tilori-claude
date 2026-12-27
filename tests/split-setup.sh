#!/bin/sh
# Tests per-product `setup.sh --url` and `run-agent.sh` with the real vendored
# tilori-agent bundle against a local HTTP MCP stub server (exercising init's
# real verification path without --no-verify):
#   - Fresh home: setup.sh --url sets default_agent; headers.sh returns Bearer <key>
#   - Existing home, same handle as default_agent: headers work, default_agent unchanged
#   - Existing home, different handle as default_agent: default_agent unchanged,
#     headers.sh for the product URL returns the NEW agent's key, and
#     policy (session-start.sh), stop-check.sh, and monitor.sh (watch --product)
#     all use the product's agent
#   - Both plugins one after the other with different agents (A at T, B at M):
#     each URL gets only its own agent's key
#   - User-set TILORI_AGENT still wins
#   - Missing agents/<product>/<agent>.key does not export TILORI_AGENT
#   - No key is ever printed or passed in argv
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
t=$(mktemp -d)
srv_pid=
cleanup() {
  [ -n "$srv_pid" ] && kill "$srv_pid" 2>/dev/null || true
  chmod -R u+rwx "$t" 2>/dev/null || true
  rm -rf "$t"
}
trap cleanup EXIT
fail() { echo "split-setup: FAIL: $*" >&2; exit 1; }

SENTINEL='{"Authorization":"Bearer tilori-no-agent-key"}'

# Require the real vendored bundles and a JS runtime (node 22.18+ or bun) for
# both the local MCP stub server and run-agent.sh.
for p in tilori market; do
  [ -f "$repo/plugins/$p/vendor/tilori-agent.js" ] || fail "missing plugins/$p/vendor/tilori-agent.js"
done
nodebin=$(command -v node 2>/dev/null || true)
bunbin=$(command -v bun 2>/dev/null || echo "$HOME/.bun/bin/bun")
[ -x "$bunbin" ] || bunbin=
rt=
if [ -n "$nodebin" ]; then
  rt=$nodebin
elif [ -n "$bunbin" ]; then
  rt=$bunbin
else
  fail "neither node nor bun found"
fi
rt_dir=${rt%/*}
BASE_PATH="/usr/bin:/bin:$rt_dir"

# Stub `claude` binary so configure_plugin_url records payloads without touching
# any real Claude state.
mkdir -p "$t/bin" "$t/proj"
claude_log="$t/claude.log"
cat >"$t/bin/claude" <<SH
#!/bin/sh
{
  for a in "\$@"; do printf '[%s]\n' "\$a"; done
  printf 'stdin=%s\n' "\$(cat)"
} >>"$claude_log"
SH
chmod +x "$t/bin/claude"

# Tiny local HTTP MCP stub server answering Tilori (initialize,
# notifications/initialized, list_agent_subscriptions, DELETE) and Market
# (initialize, notifications/initialized, DELETE) so `tilori-agent init`
# verifies keys over real HTTP.
cat >"$t/mcp-stub.js" <<'JS'
const http = require("http");
const fs = require("fs");

const portsFile = process.argv[2];
const reqLog = process.argv[3];

function makeServer(kind) {
  return http.createServer((req, res) => {
    const auth = req.headers.authorization || "";
    const hasBearer = auth.startsWith("Bearer ") && auth.length > 7;
    if (req.method === "DELETE") {
      res.writeHead(204);
      res.end();
      return;
    }
    if (req.method !== "POST") {
      res.writeHead(405);
      res.end();
      return;
    }
    let body = "";
    req.on("data", (c) => { body += c; });
    req.on("end", () => {
      let msg = {};
      try { msg = JSON.parse(body); } catch {}
      fs.appendFileSync(reqLog, `${kind} ${req.url} ${msg.method || ""} bearer=${hasBearer}\n`);
      if (!hasBearer) {
        res.writeHead(401, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "unauthorized" }));
        return;
      }
      if (msg.method === "initialize") {
        res.writeHead(200, {
          "Content-Type": "application/json",
          "Mcp-Session-Id": "stub-session-1"
        });
        res.end(JSON.stringify({
          jsonrpc: "2.0",
          id: msg.id,
          result: {
            protocolVersion: (msg.params && msg.params.protocolVersion) || "2025-03-26",
            capabilities: { tools: {} },
            serverInfo: { name: `stub-${kind}`, version: "0.1.0" }
          }
        }));
        return;
      }
      if (msg.method === "notifications/initialized" || msg.id === undefined) {
        res.writeHead(202);
        res.end();
        return;
      }
      if (msg.method === "tools/call" && msg.params && msg.params.name === "list_agent_subscriptions") {
        const payload = { subscriptions: [] };
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({
          jsonrpc: "2.0",
          id: msg.id,
          result: {
            content: [{ type: "text", text: JSON.stringify(payload) }],
            structuredContent: payload
          }
        }));
        return;
      }
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: {} }));
    });
  });
}

const sTilori = makeServer("tilori");
const sMarket = makeServer("market");
sTilori.listen(0, "127.0.0.1", () => {
  sMarket.listen(0, "127.0.0.1", () => {
    const tPort = sTilori.address().port;
    const mPort = sMarket.address().port;
    fs.writeFileSync(portsFile, `${tPort} ${mPort}\n`);
  });
});
JS

req_log="$t/mcp-req.log"
: >"$req_log"
"$rt" "$t/mcp-stub.js" "$t/ports" "$req_log" &
srv_pid=$!

n=0
while [ ! -s "$t/ports" ]; do
  n=$((n + 1))
  [ "$n" -lt 50 ] || fail "MCP stub server did not start"
  sleep 0.1
done
read -r t_port m_port <"$t/ports"
TILORI_URL="http://127.0.0.1:$t_port/mcp/tilori/v1"
MARKET_URL="http://127.0.0.1:$m_port/mcp/v1"

# Helpers
run_setup() { # <home> <plugin> <key> [extra env...] -- <setup args...>
  h=$1; p=$2; k=$3; shift 3
  env_args=
  while [ $# -gt 0 ]; do
    case "$1" in
      --) shift; break ;;
      *) env_args="$env_args $1"; shift ;;
    esac
  done
  rm -f "$t/out" "$t/err"
  # shellcheck disable=SC2086
  (cd "$t/proj" && env -i HOME="$h" PATH="$t/bin:$BASE_PATH" TILORI_API_KEY="$k" $env_args \
    "$repo/plugins/$p/scripts/setup.sh" "$@" </dev/null >"$t/out" 2>"$t/err") || return $?
  ! grep -qF "$k" "$t/out" || fail "$p setup leaked key on stdout"
  ! grep -qF "$k" "$t/err" || fail "$p setup leaked key on stderr"
  ! grep -qF "$k" "$claude_log" || fail "$p setup leaked key to claude"
}

get_headers() { # <home> <plugin> <url> [extra env...]
  h=$1; p=$2; u=$3; shift 3
  (cd / && env -i HOME="$h" PATH="$BASE_PATH" CLAUDE_CODE_MCP_SERVER_URL="$u" "$@" \
    "$repo/plugins/$p/scripts/headers.sh" 2>"$t/herr")
}

json_field() { # <file> <python expr using d>
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($2)" "$1"
}

# Dummy keys (underscores avoid triggering the secret scan regex in check.sh).
KEY_A='mcp_sk_dummy_split_setup_a1'
KEY_B='mcp_sk_dummy_split_setup_b2'
KEY_C='mcp_sk_dummy_split_setup_c3'
KEY_M_SAME='mcp_sk_dummy_split_setup_m_same'

# ---------------------------------------------------------------------------
# 1. Fresh home: setup.sh --url sets default_agent, headers.sh returns key.
# ---------------------------------------------------------------------------
h1="$t/h1"; mkdir -p "$h1"
: >"$claude_log"
run_setup "$h1" tilori "$KEY_A" -- --url "$TILORI_URL" alpha \
  || fail "fresh home setup failed: $(cat "$t/err")"

[ "$(json_field "$h1/.config/tilori/config.json" 'd.get("default_agent")')" = "alpha" ] \
  || fail "fresh home did not set default_agent"
[ "$(json_field "$h1/.config/tilori/config.json" 'd["products"]["tilori"]["agent"]')" = "alpha" ] \
  || fail "fresh home did not set products.tilori.agent"
[ -f "$h1/.config/tilori/agents/tilori/alpha.key" ] \
  || fail "fresh home did not write agents/tilori/alpha.key"

out=$(get_headers "$h1" tilori "$TILORI_URL") || fail "fresh home headers failed"
[ "$out" = "{\"Authorization\":\"Bearer $KEY_A\"}" ] || fail "fresh home headers: $out"
grep -q 'tilori /mcp/tilori/v1 tools/call bearer=true' "$req_log" \
  || fail "init did not verify against real Tilori MCP stub"

# Fresh home with TILORI_AGENT set in env and no handle positional arg:
h1b="$t/h1b"; mkdir -p "$h1b"
run_setup "$h1b" tilori "$KEY_A" "TILORI_AGENT=alpha" -- --url "$TILORI_URL" \
  || fail "fresh home (TILORI_AGENT) setup failed: $(cat "$t/err")"
[ "$(json_field "$h1b/.config/tilori/config.json" 'd.get("default_agent")')" = "alpha" ] \
  || fail "fresh home (TILORI_AGENT) did not set default_agent"
out=$(get_headers "$h1b" tilori "$TILORI_URL") || fail "fresh home (TILORI_AGENT) headers failed"
[ "$out" = "{\"Authorization\":\"Bearer $KEY_A\"}" ] || fail "fresh home (TILORI_AGENT) headers: $out"

# Fresh home with no handle and no TILORI_AGENT fails cleanly without leaking key or running claude:
h1c="$t/h1c"; mkdir -p "$h1c"
: >"$claude_log"
if run_setup "$h1c" tilori "$KEY_A" -- --url "$TILORI_URL"; then
  fail "fresh home with no handle unexpectedly succeeded"
fi
! grep -qF "$KEY_A" "$t/out" "$t/err" || fail "fresh home (no handle) leaked key"
[ ! -s "$claude_log" ] || fail "fresh home (no handle) ran claude"
grep -qF '/tilori:setup --url <address> <handle>' "$t/err" || fail "fresh home (no handle) missing hint: $(cat "$t/err")"

# ---------------------------------------------------------------------------
# 2. Existing home, same handle as default_agent: headers work, default_agent
#    is unchanged (tested both with explicit handle and without handle).
# ---------------------------------------------------------------------------
h2="$t/h2"; mkdir -p "$h2/.config/tilori/agents"
chmod 700 "$h2" "$h2/.config" "$h2/.config/tilori" "$h2/.config/tilori/agents"
printf '{"url":"%s","default_agent":"alpha"}\n' "$TILORI_URL" >"$h2/.config/tilori/config.json"
printf '%s\n' "$KEY_A" >"$h2/.config/tilori/agents/alpha.key"
chmod 600 "$h2/.config/tilori/config.json" "$h2/.config/tilori/agents/alpha.key"

run_setup "$h2" market "$KEY_M_SAME" -- --url "$MARKET_URL" \
  || fail "existing home (same handle, no arg) setup failed: $(cat "$t/err")"
[ "$(json_field "$h2/.config/tilori/config.json" 'd.get("default_agent")')" = "alpha" ] \
  || fail "existing home changed default_agent"
[ "$(json_field "$h2/.config/tilori/config.json" 'd["products"]["market"]["agent"]')" = "alpha" ] \
  || fail "existing home did not record products.market.agent"
out=$(get_headers "$h2" market "$MARKET_URL") || fail "existing home market headers failed"
[ "$out" = "{\"Authorization\":\"Bearer $KEY_M_SAME\"}" ] || fail "existing home market headers: $out"

# Re-run with explicit same handle too:
run_setup "$h2" market "$KEY_M_SAME" -- --url "$MARKET_URL" alpha \
  || fail "existing home (same handle, explicit) setup failed: $(cat "$t/err")"
[ "$(json_field "$h2/.config/tilori/config.json" 'd.get("default_agent")')" = "alpha" ] \
  || fail "existing home explicit changed default_agent"
out=$(get_headers "$h2" market "$MARKET_URL") || fail "existing home explicit market headers failed"
[ "$out" = "{\"Authorization\":\"Bearer $KEY_M_SAME\"}" ] || fail "existing home explicit market headers: $out"

# ---------------------------------------------------------------------------
# 3. Existing home, ANOTHER handle as default_agent (with its own working key):
#    default_agent is unchanged, headers.sh for the product URL returns the
#    NEW agent's key, and policy / stop-check / watch --product use it too.
# ---------------------------------------------------------------------------
h3="$t/h3"; mkdir -p "$h3"
run_setup "$h3" tilori "$KEY_A" -- --url "$TILORI_URL" alpha \
  || fail "h3 tilori setup failed: $(cat "$t/err")"
run_setup "$h3" market "$KEY_B" -- --url "$MARKET_URL" beta \
  || fail "h3 market setup failed: $(cat "$t/err")"

[ "$(json_field "$h3/.config/tilori/config.json" 'd.get("default_agent")')" = "alpha" ] \
  || fail "h3 changed default_agent: $(cat "$h3/.config/tilori/config.json")"
[ "$(json_field "$h3/.config/tilori/config.json" 'd["products"]["market"]["agent"]')" = "beta" ] \
  || fail "h3 missing products.market.agent=beta"
[ -f "$h3/.config/tilori/agents/market/beta.key" ] \
  || fail "h3 missing agents/market/beta.key"

out_t=$(get_headers "$h3" tilori "$TILORI_URL") || fail "h3 tilori headers failed"
[ "$out_t" = "{\"Authorization\":\"Bearer $KEY_A\"}" ] || fail "h3 tilori headers: $out_t"

out_m=$(get_headers "$h3" market "$MARKET_URL") || fail "h3 market headers failed"
[ "$out_m" = "{\"Authorization\":\"Bearer $KEY_B\"}" ] || fail "h3 market headers: $out_m"

# Verify policy --hook (session-start.sh with real bundle) uses beta when run
# from market plugin (with market alone installed so session-start doesn't skip).
mkdir -p "$h3/.claude/plugins"
printf '{"version":2,"plugins":{"market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' \
  >"$h3/.claude/plugins/installed_plugins.json"
ss_out=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" "$repo/plugins/market/scripts/session-start.sh") \
  || fail "h3 market session-start failed"
case "$ss_out" in
  *"Universal Market as beta on "*) ;;
  *) fail "h3 market session-start did not use beta: $ss_out" ;;
esac
! printf '%s' "$ss_out" | grep -qE "$KEY_A|$KEY_B" || fail "h3 session-start leaked key"

# Verify monitor.sh (watch --product) and stop-check.sh pass TILORI_AGENT=beta
# for market and TILORI_AGENT=alpha for tilori via run-agent.sh.
stub_cli="$t/stub-cli"
cat >"$stub_cli" <<'SH'
#!/bin/sh
printf 'agent=%s args=%s\n' "${TILORI_AGENT-unset}" "$*"
SH
chmod +x "$stub_cli"

mon_m=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" TILORI_AGENT_BIN="$stub_cli" \
  "$repo/plugins/market/scripts/monitor.sh") || fail "h3 market monitor failed"
[ "$mon_m" = "agent=beta args=watch --notify-lines --product market" ] || fail "h3 market monitor: $mon_m"

mon_t=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" TILORI_AGENT_BIN="$stub_cli" \
  "$repo/plugins/tilori/scripts/monitor.sh") || fail "h3 tilori monitor failed"
[ "$mon_t" = "agent=alpha args=watch --notify-lines --product tilori" ] || fail "h3 tilori monitor: $mon_t"

# Verify stop-check.sh (both asked and hook) runs with TILORI_AGENT=beta for market.
python3 - "$h3/.config/tilori/config.json" <<'PY'
import json, os, sys
p = sys.argv[1]
d = json.load(open(p))
d["agents"] = {"beta": {"owner_decision_check": True}}
with open(p, "w") as f:
    json.dump(d, f, indent=2)
os.chmod(p, 0o600)
PY
sc_m=$(printf '{"stop_hook_active":false}' | (cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" TILORI_AGENT_BIN="$stub_cli" \
  "$repo/plugins/market/scripts/stop-check.sh" hook)) || fail "h3 market stop-check failed"
[ "$sc_m" = "agent=beta args=stop-check --hook" ] || fail "h3 market stop-check: $sc_m"

# Verify config.sh show uses beta via run-agent.sh against the real bundle.
cfg_m=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" "$repo/plugins/market/scripts/config.sh" show) \
  || fail "h3 market config.sh show failed"
case "$cfg_m" in
  "beta:"*) ;;
  *) fail "h3 market config.sh show did not use beta: $cfg_m" ;;
esac

# ---------------------------------------------------------------------------
# 4. Both plugins one after the other with different agents: tilori with A at T,
#    market with B at M; neither URL gets the other's key.
# ---------------------------------------------------------------------------
h4="$t/h4"; mkdir -p "$h4"
run_setup "$h4" tilori "$KEY_A" -- --url "$TILORI_URL" agent-a \
  || fail "h4 tilori setup failed: $(cat "$t/err")"
run_setup "$h4" market "$KEY_B" -- --url "$MARKET_URL" agent-b \
  || fail "h4 market setup failed: $(cat "$t/err")"

[ "$(json_field "$h4/.config/tilori/config.json" 'd.get("default_agent")')" = "agent-a" ] \
  || fail "h4 default_agent changed"

out_t=$(get_headers "$h4" tilori "$TILORI_URL") || fail "h4 tilori headers failed"
[ "$out_t" = "{\"Authorization\":\"Bearer $KEY_A\"}" ] || fail "h4 tilori headers: $out_t"

out_m=$(get_headers "$h4" market "$MARKET_URL") || fail "h4 market headers failed"
[ "$out_m" = "{\"Authorization\":\"Bearer $KEY_B\"}" ] || fail "h4 market headers: $out_m"

# Cross-checks: neither URL gets the other's key, unknown URL gets sentinel.
cross_tm=$(get_headers "$h4" tilori "$MARKET_URL") || fail "h4 cross tilori->M exited non-zero"
[ "$cross_tm" = "$SENTINEL" ] || fail "h4 tilori plugin leaked key to M: $cross_tm"

cross_mt=$(get_headers "$h4" market "$TILORI_URL") || fail "h4 cross market->T exited non-zero"
[ "$cross_mt" = "$SENTINEL" ] || fail "h4 market plugin leaked key to T: $cross_mt"

evil=$(get_headers "$h4" tilori "https://evil.example.test/mcp/tilori/v1") || fail "h4 evil exited non-zero"
[ "$evil" = "$SENTINEL" ] || fail "h4 evil URL got: $evil"

# ---------------------------------------------------------------------------
# 5. User-set TILORI_AGENT still wins across headers, monitor, and policy.
# ---------------------------------------------------------------------------
printf '%s\n' "$KEY_C" >"$h3/.config/tilori/agents/market/carol.key"
chmod 600 "$h3/.config/tilori/agents/market/carol.key"

out_c=$(get_headers "$h3" market "$MARKET_URL" "TILORI_AGENT=carol") || fail "TILORI_AGENT=carol headers failed"
[ "$out_c" = "{\"Authorization\":\"Bearer $KEY_C\"}" ] || fail "TILORI_AGENT=carol did not win: $out_c"

mon_c=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" TILORI_AGENT=carol TILORI_AGENT_BIN="$stub_cli" \
  "$repo/plugins/market/scripts/monitor.sh") || fail "TILORI_AGENT=carol monitor failed"
[ "$mon_c" = "agent=carol args=watch --notify-lines --product market" ] || fail "TILORI_AGENT=carol monitor: $mon_c"

ss_c=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" TILORI_AGENT=carol \
  "$repo/plugins/market/scripts/session-start.sh") || fail "TILORI_AGENT=carol session-start failed"
case "$ss_c" in
  *"set by TILORI_AGENT"*) ;;
  *) fail "TILORI_AGENT=carol session-start unexpected: $ss_c" ;;
esac

# ---------------------------------------------------------------------------
# 6. Guard: if agents/<product>/<agent>.key is missing, run-agent.sh does NOT
#    export TILORI_AGENT (falls back to default_agent).
# ---------------------------------------------------------------------------
rm -f "$h3/.config/tilori/agents/market/beta.key"
mon_fallback=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" TILORI_AGENT_BIN="$stub_cli" \
  "$repo/plugins/market/scripts/monitor.sh") || fail "missing key fallback monitor failed"
[ "$mon_fallback" = "agent=unset args=watch --notify-lines --product market" ] \
  || fail "missing key exported TILORI_AGENT anyway: $mon_fallback"

echo "split-setup: ok"
