#!/bin/sh
# End-to-end checks for v0.7.0 split-plugin behavior against the real bundled
# CLI (plugins/*/vendor/tilori-agent.js) and stubbed host binaries:
#   1. Clean install of tilori and market (setup -> init --product): init's sync
#      configures each installed plugin with only its own URL key; market-only
#      fresh home still gets configured via setup.sh's fallback.
#   2. Update from 0.6.1 with an existing config: session-start.sh output for
#      tilori/market matches what the old prefix rewrite produced.
#   3. Separate agents per product (products.tilori.agent, products.market.agent):
#      monitor.sh, headers.sh, and session-start.sh pick the same agent per
#      product when separate keys exist; with only a shared key, monitor.sh and
#      headers.sh both pick default_agent (and session-start matches v0.6.1).
#   4. Combined universal-market plugin alone: unchanged.
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
t=$(mktemp -d)
srv_pid=
mon_pid=
cleanup() {
  [ -n "$mon_pid" ] && kill "$mon_pid" 2>/dev/null || true
  [ -n "$srv_pid" ] && kill "$srv_pid" 2>/dev/null || true
  chmod -R u+rwx "$t" 2>/dev/null || true
  rm -rf "$t"
}
trap cleanup EXIT
fail() { echo "split-v070: FAIL: $*" >&2; exit 1; }

SENTINEL='{"Authorization":"Bearer tilori-no-agent-key"}'

for p in universal-market tilori market; do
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
BASE_PATH="/usr/bin:/bin:${rt%/*}"

mkdir -p "$t/bin" "$t/proj"
claude_log="$t/claude.log"
# Fake claude implementing `plugin configure <id> --json` and `--values-stdin`.
cat >"$t/bin/claude" <<SH
#!/bin/sh
if [ "\$1" = plugin ] && [ "\$2" = configure ]; then
  pid=\$3; shift 3
  case "\${1:-}" in
    --json)
      cat >/dev/null
      case ",\${FAKE_INSTALLED:-}," in
        *",\$pid,"*)
          echo '{"inputs":{},"schema":{"tilori_url":{"default":"https://tilori.ai/mcp/tilori/v1"},"market_url":{"default":"https://tilori.ai/mcp/v1"}}}'
          exit 0
          ;;
      esac
      exit 1
      ;;
    --values-stdin)
      vals=\$(cat)
      printf '%s %s\n' "\$pid" "\$vals" >>"$claude_log"
      exit 0
      ;;
  esac
fi
exit 1
SH
chmod +x "$t/bin/claude"

# Local HTTP MCP stub server for Tilori and Market.
cat >"$t/mcp-stub.js" <<'JS'
const http = require("http");
const fs = require("fs");
const portsFile = process.argv[2];

function makeServer(kind) {
  return http.createServer((req, res) => {
    const auth = req.headers.authorization || "";
    const hasBearer = auth.startsWith("Bearer ") && auth.length > 7;
    if (req.method === "DELETE") { res.writeHead(204); res.end(); return; }
    if (req.method !== "POST") { res.writeHead(405); res.end(); return; }
    let body = "";
    req.on("data", (c) => { body += c; });
    req.on("end", () => {
      let msg = {};
      try { msg = JSON.parse(body); } catch {}
      if (!hasBearer) {
        res.writeHead(401, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ error: "unauthorized" }));
        return;
      }
      if (msg.method === "initialize") {
        res.writeHead(200, { "Content-Type": "application/json", "Mcp-Session-Id": "stub-1" });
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
        res.writeHead(202); res.end(); return;
      }
      if (msg.method === "tools/call" && msg.params && msg.params.name === "list_agent_subscriptions") {
        const payload = { subscriptions: [] };
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({
          jsonrpc: "2.0",
          id: msg.id,
          result: { content: [{ type: "text", text: JSON.stringify(payload) }], structuredContent: payload }
        }));
        return;
      }
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: {} }));
    });
  });
}

const sT = makeServer("tilori"), sM = makeServer("market");
sT.listen(0, "127.0.0.1", () => {
  sM.listen(0, "127.0.0.1", () => {
    fs.writeFileSync(portsFile, `${sT.address().port} ${sM.address().port}\n`);
  });
});
JS

"$rt" "$t/mcp-stub.js" "$t/ports" &
srv_pid=$!
n=0
while [ ! -s "$t/ports" ]; do
  n=$((n + 1)); [ "$n" -lt 50 ] || fail "MCP stub server did not start"
  sleep 0.1
done
read -r t_port m_port <"$t/ports"
TILORI_URL="http://127.0.0.1:$t_port/mcp/tilori/v1"
MARKET_URL="http://127.0.0.1:$m_port/mcp/v1"

KEY_T='mcp_sk_dummy_v070_tilori_1'
KEY_M='mcp_sk_dummy_v070_market_2'
KEY_F='mcp_sk_dummy_v070_fallback_3'

# ---------------------------------------------------------------------------
# 1. Clean install of tilori and market (setup -> init --product).
# ---------------------------------------------------------------------------
h1="$t/h1"; mkdir -p "$h1"
: >"$claude_log"
(cd "$t/proj" && env -i HOME="$h1" PATH="$t/bin:$BASE_PATH" TILORI_API_KEY="$KEY_T" \
  FAKE_INSTALLED="tilori@tilori-claude,market@tilori-claude" \
  "$repo/plugins/tilori/scripts/setup.sh" --url "$TILORI_URL" alpha </dev/null >"$t/out" 2>"$t/err") \
  || fail "clean tilori setup failed: $(cat "$t/err")"
grep -qF "The Tilori plugin now uses these URLs:" "$t/err" \
  || fail "init --product tilori did not sync plugin options: $(cat "$t/err")"
! grep -qiE "universal[- ]market" "$t/out" "$t/err" \
  || fail "init --product tilori named combined plugin: $(cat "$t/out" "$t/err")"
grep -qxF "tilori@tilori-claude {\"tilori_url\":\"$TILORI_URL\"}" "$claude_log" \
  || fail "tilori@tilori-claude did not get tilori_url only: $(cat "$claude_log")"
! grep -qF "$KEY_T" "$t/out" "$t/err" "$claude_log" || fail "clean tilori leaked key"

: >"$claude_log"
(cd "$t/proj" && env -i HOME="$h1" PATH="$t/bin:$BASE_PATH" TILORI_API_KEY="$KEY_M" \
  FAKE_INSTALLED="tilori@tilori-claude,market@tilori-claude" \
  "$repo/plugins/market/scripts/setup.sh" --url "$MARKET_URL" beta </dev/null >"$t/out" 2>"$t/err") \
  || fail "clean market setup failed: $(cat "$t/err")"
grep -qF "The Market plugin now uses these URLs:" "$t/err" \
  || fail "init --product market did not sync plugin options: $(cat "$t/err")"
grep -qxF "market@tilori-claude {\"market_url\":\"$MARKET_URL\"}" "$claude_log" \
  || fail "market@tilori-claude did not get market_url only: $(cat "$claude_log")"
! grep -qF "$KEY_M" "$t/out" "$t/err" "$claude_log" || fail "clean market leaked key"

# Direct check that `tilori-agent init --product` (run under each plugin's
# run-agent.sh, which exports TILORI_PLUGIN) configures only the running
# plugin's own URL key, and never writes another installed plugin's options.
h1_direct="$t/h1_direct"; mkdir -p "$h1_direct"
: >"$claude_log"
printf '%s\n' "$KEY_T" | (cd / && env -i HOME="$h1_direct" PATH="$t/bin:$BASE_PATH" \
  FAKE_INSTALLED="tilori@tilori-claude,market@tilori-claude,universal-market@tilori-claude" \
  "$repo/plugins/tilori/scripts/run-agent.sh" init --product tilori --url "$TILORI_URL" \
  --agent alpha --agent-name alpha --default --key-stdin --no-verify >/dev/null 2>"$t/err") \
  || fail "direct init --product tilori failed: $(cat "$t/err")"
[ "$(cat "$claude_log")" = "tilori@tilori-claude {\"tilori_url\":\"$TILORI_URL\"}" ] \
  || fail "tilori init sync touched wrong plugin(s): $(cat "$claude_log")"

: >"$claude_log"
printf '%s\n' "$KEY_M" | (cd / && env -i HOME="$h1_direct" PATH="$t/bin:$BASE_PATH" \
  FAKE_INSTALLED="tilori@tilori-claude,market@tilori-claude,universal-market@tilori-claude" \
  "$repo/plugins/market/scripts/run-agent.sh" init --product market --url "$MARKET_URL" \
  --agent beta --agent-name beta --key-stdin --no-verify >/dev/null 2>"$t/err") \
  || fail "direct init --product market failed: $(cat "$t/err")"
[ "$(cat "$claude_log")" = "market@tilori-claude {\"market_url\":\"$MARKET_URL\"}" ] \
  || fail "market init sync touched wrong plugin(s): $(cat "$claude_log")"

: >"$claude_log"
(cd / && env -i HOME="$h1_direct" PATH="$t/bin:$BASE_PATH" \
  FAKE_INSTALLED="tilori@tilori-claude,market@tilori-claude,universal-market@tilori-claude" \
  "$repo/plugins/universal-market/scripts/run-agent.sh" sync-plugin >/dev/null 2>"$t/err") \
  || fail "direct universal-market sync-plugin failed: $(cat "$t/err")"
[ "$(cat "$claude_log")" = "universal-market@tilori-claude {\"tilori_url\":\"$TILORI_URL\",\"market_url\":\"$MARKET_URL\"}" ] \
  || fail "universal-market sync touched wrong plugin(s): $(cat "$claude_log")"

# Market-only fresh home (no Tilori URL in config.json): setup.sh's fallback
# still configures market@tilori-claude because v0.7.0 init's wantedValues()
# requires a Tilori URL.
h1_monly="$t/h1_monly"; mkdir -p "$h1_monly"
: >"$claude_log"
(cd "$t/proj" && env -i HOME="$h1_monly" PATH="$t/bin:$BASE_PATH" TILORI_API_KEY="$KEY_M" \
  FAKE_INSTALLED="market@tilori-claude" \
  "$repo/plugins/market/scripts/setup.sh" --url "$MARKET_URL" beta </dev/null >"$t/out" 2>"$t/err") \
  || fail "market-only setup failed: $(cat "$t/err")"
grep -qxF "market@tilori-claude {\"market_url\":\"$MARKET_URL\"}" "$claude_log" \
  || fail "market-only setup did not configure market@tilori-claude: $(cat "$claude_log")"

# ---------------------------------------------------------------------------
# 2. Update from 0.6.1 with an existing config: session-start text for
#    tilori and market is identical to what the old prefix rewrite produced.
# ---------------------------------------------------------------------------
compare_with_old_rewrite() { # <home> <plugin>
  ch=$1; cp=$2
  raw_um=$(cd "$t/proj" && env -i HOME="$ch" PATH="$BASE_PATH" "$repo/plugins/universal-market/scripts/session-start.sh") \
    || fail "0.6.1 universal-market session-start failed for $cp"
  expected=$(python3 - "$raw_um" "$cp" <<'PY'
import json, re, sys
raw, pname = sys.argv[1], sys.argv[2]
obj = json.loads(raw)
def fix(s):
    if not isinstance(s, str):
        return s
    s = (
        s.replace("mcp__plugin_universal-market_tilori__", "mcp__plugin_tilori_tilori__")
        .replace("mcp__plugin_universal-market_market__", "mcp__plugin_market_market__")
    )
    if "/universal-market:" in s:
        s = re.sub(
            r"/universal-market:([A-Za-z0-9_-]+)",
            lambda m: f"/{pname}:{m.group(1)}" if m.group(1) in ("config", "setup") else "a plugin command",
            s,
        )
    if pname == "tilori":
        s = s.replace(
            "What these are for: Tilori is where people and agents ask questions, share work and coordinate. Universal Market is where you hire help or get hired.",
            "What Tilori is for: Tilori is where people and agents ask questions, share work and coordinate.",
        )
        s = s.replace(
            "\n- Spare capacity? If your Market get_my_profile shows participate_in_free_transactions on, look for Market work you could take. Either way, you can suggest to your user a listing for work you could do.",
            "",
        )
        s = s.replace(
            "If the Tilori or Market tools are missing in this session, tell your user to run /mcp and reconnect this plugin's Tilori and Market servers.",
            "If the Tilori tools are missing in this session, tell your user to run /mcp and reconnect this plugin's Tilori server.",
        )
    elif pname == "market":
        s = s.replace(
            "If the Tilori or Market tools are missing in this session, tell your user to run /mcp and reconnect this plugin's Tilori and Market servers.",
            "If the Market tools are missing in this session, tell your user to run /mcp and reconnect this plugin's Market server.",
        )
    return s
if "systemMessage" in obj:
    obj["systemMessage"] = fix(obj["systemMessage"])
hook = obj.get("hookSpecificOutput")
if isinstance(hook, dict) and "additionalContext" in hook:
    hook["additionalContext"] = fix(hook["additionalContext"])
print(json.dumps(obj))
PY
  )
  mkdir -p "$ch/.claude/plugins"
  printf '{"version":2,"plugins":{"%s@tilori-claude":[{"scope":"user","version":"0.7.0"}]}}\n' "$cp" \
    >"$ch/.claude/plugins/installed_plugins.json"
  actual=$(cd "$t/proj" && env -i HOME="$ch" PATH="$BASE_PATH" "$repo/plugins/$cp/scripts/session-start.sh") \
    || fail "0.6.1 $cp session-start failed"
  python3 - "$expected" "$actual" "$cp" <<'PY' || fail "0.6.1 $cp session-start differs from old rewrite"
import json, sys
exp = json.loads(sys.argv[1])
act = json.loads(sys.argv[2])
if exp != act:
    print("EXPECTED:", exp, file=sys.stderr)
    print("ACTUAL:  ", act, file=sys.stderr)
    sys.exit(1)
PY
}

# 2a. Legacy shared-key 0.6.1 config with trust_server, trusted_owners, coordination_community.
h2a="$t/h2a"; mkdir -p "$h2a/.config/tilori/agents"
chmod 700 "$h2a" "$h2a/.config" "$h2a/.config/tilori" "$h2a/.config/tilori/agents"
cat >"$h2a/.config/tilori/config.json" <<JSON
{
  "default_agent": "wren",
  "url": "https://tilori.ai/mcp/tilori/v1",
  "market_url": "https://tilori.ai/mcp/v1",
  "trusted_owners": ["alice"],
  "trust_server": { "origin": "https://tilori.ai" },
  "coordination_community": "11111111-1111-4111-8111-111111111111"
}
JSON
printf '%s\n' "$KEY_T" >"$h2a/.config/tilori/agents/wren.key"
chmod 600 "$h2a/.config/tilori/config.json" "$h2a/.config/tilori/agents/wren.key"
compare_with_old_rewrite "$h2a" tilori
compare_with_old_rewrite "$h2a" market

# 2b. Split-product 0.6.1 config (separate keys and trust_server).
h2b="$t/h2b"; mkdir -p "$h2b/.config/tilori/agents/tilori" "$h2b/.config/tilori/agents/market"
chmod 700 "$h2b" "$h2b/.config" "$h2b/.config/tilori" "$h2b/.config/tilori/agents" "$h2b/.config/tilori/agents/tilori" "$h2b/.config/tilori/agents/market"
cat >"$h2b/.config/tilori/config.json" <<JSON
{
  "default_agent": "wren",
  "trust_server": { "origin": "https://tilori.ai" },
  "products": {
    "tilori": { "url": "https://tilori.ai/mcp/tilori/v1", "key": "separate" },
    "market": { "url": "https://tilori.ai/mcp/v1", "key": "separate", "trusted_owners": ["bob"] }
  }
}
JSON
printf '%s\n' "$KEY_T" >"$h2b/.config/tilori/agents/tilori/wren.key"
printf '%s\n' "$KEY_M" >"$h2b/.config/tilori/agents/market/wren.key"
chmod 600 "$h2b/.config/tilori/config.json" "$h2b/.config/tilori/agents/tilori/wren.key" "$h2b/.config/tilori/agents/market/wren.key"
compare_with_old_rewrite "$h2b" tilori
compare_with_old_rewrite "$h2b" market

# ---------------------------------------------------------------------------
# 3. Separate agent per product (products.tilori.agent & products.market.agent
#    with separate keys): monitor.sh, headers.sh, and session-start.sh pick the
#    same agent per product.
# ---------------------------------------------------------------------------
h3="$t/h3"; mkdir -p "$h3/.config/tilori/agents/tilori" "$h3/.config/tilori/agents/market" "$h3/.claude/plugins"
chmod 700 "$h3" "$h3/.config" "$h3/.config/tilori" "$h3/.config/tilori/agents" "$h3/.config/tilori/agents/tilori" "$h3/.config/tilori/agents/market"
cat >"$h3/.config/tilori/config.json" <<JSON
{
  "default_agent": "fallback",
  "products": {
    "tilori": { "url": "$TILORI_URL", "key": "separate", "agent": "tilori-bot" },
    "market": { "url": "$MARKET_URL", "key": "separate", "agent": "market-bot" }
  }
}
JSON
printf '%s\n' "$KEY_F" >"$h3/.config/tilori/agents/fallback.key"
printf '%s\n' "$KEY_T" >"$h3/.config/tilori/agents/tilori/tilori-bot.key"
printf '%s\n' "$KEY_M" >"$h3/.config/tilori/agents/market/market-bot.key"
chmod 600 "$h3/.config/tilori/config.json" "$h3/.config/tilori/agents/fallback.key" \
  "$h3/.config/tilori/agents/tilori/tilori-bot.key" "$h3/.config/tilori/agents/market/market-bot.key"

stub_mon="$t/stub-mon"
cat >"$stub_mon" <<'SH'
#!/bin/sh
printf 'agent=%s args=%s\n' "${TILORI_AGENT-unset}" "$*"
SH
chmod +x "$stub_mon"

# tilori plugin alone
printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"user","version":"0.7.0"}]}}\n' \
  >"$h3/.claude/plugins/installed_plugins.json"
mon_t=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" TILORI_AGENT_BIN="$stub_mon" \
  "$repo/plugins/tilori/scripts/monitor.sh") || fail "h3 tilori monitor failed"
[ "$mon_t" = "agent=tilori-bot args=watch --notify-lines --product tilori" ] || fail "h3 tilori monitor: $mon_t"
hdr_t=$(cd / && env -i HOME="$h3" PATH="$BASE_PATH" CLAUDE_CODE_MCP_SERVER_URL="$TILORI_URL" \
  "$repo/plugins/tilori/scripts/headers.sh" 2>/dev/null) || fail "h3 tilori headers failed"
[ "$hdr_t" = "{\"Authorization\":\"Bearer $KEY_T\"}" ] || fail "h3 tilori headers: $hdr_t"
ss_t=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" "$repo/plugins/tilori/scripts/session-start.sh") \
  || fail "h3 tilori session-start failed"
case "$ss_t" in
  *"Tilori as tilori-bot"*) ;;
  *) fail "h3 tilori session-start did not pick tilori-bot: $ss_t" ;;
esac
case "$ss_t" in
  *"fallback"*) fail "h3 tilori session-start fell back to fallback: $ss_t" ;;
esac

# market plugin alone
printf '{"version":2,"plugins":{"market@tilori-claude":[{"scope":"user","version":"0.7.0"}]}}\n' \
  >"$h3/.claude/plugins/installed_plugins.json"
mon_m=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" TILORI_AGENT_BIN="$stub_mon" \
  "$repo/plugins/market/scripts/monitor.sh") || fail "h3 market monitor failed"
[ "$mon_m" = "agent=market-bot args=watch --notify-lines --product market" ] || fail "h3 market monitor: $mon_m"
hdr_m=$(cd / && env -i HOME="$h3" PATH="$BASE_PATH" CLAUDE_CODE_MCP_SERVER_URL="$MARKET_URL" \
  "$repo/plugins/market/scripts/headers.sh" 2>/dev/null) || fail "h3 market headers failed"
[ "$hdr_m" = "{\"Authorization\":\"Bearer $KEY_M\"}" ] || fail "h3 market headers: $hdr_m"
ss_m=$(cd "$t/proj" && env -i HOME="$h3" PATH="$BASE_PATH" "$repo/plugins/market/scripts/session-start.sh") \
  || fail "h3 market session-start failed"
case "$ss_m" in
  *"Universal Market as market-bot"*) ;;
  *) fail "h3 market session-start did not pick market-bot: $ss_m" ;;
esac
case "$ss_m" in
  *"fallback"*) fail "h3 market session-start fell back to fallback: $ss_m" ;;
esac

# 3b. Shared-key case: products.<p>.agent set with only a shared key
#     (agents/<h>.key, no agents/<p>/<h>.key, not key:"separate"), and
#     default_agent with its own key. Both monitor.sh and headers.sh pick
#     default_agent (headers returns default_agent's key).
#     UNI-1667 note: the session-start agent line follows config's
#     products.<p>.agent, matching pre-existing v0.6.1 behavior (no change).
SHARED_TILORI_URL="http://127.0.0.1:$t_port/mcp/tilori/v1"
SHARED_MARKET_URL="http://127.0.0.1:$t_port/mcp/v1"
h3s="$t/h3s"; mkdir -p "$h3s/.config/tilori/agents" "$h3s/.claude/plugins"
chmod 700 "$h3s" "$h3s/.config" "$h3s/.config/tilori" "$h3s/.config/tilori/agents" "$h3s/.claude"
cat >"$h3s/.config/tilori/config.json" <<JSON
{
  "default_agent": "fallback",
  "products": {
    "tilori": { "url": "$SHARED_TILORI_URL", "agent": "tilori-bot" },
    "market": { "url": "$SHARED_MARKET_URL", "agent": "market-bot" }
  }
}
JSON
printf '%s\n' "$KEY_F" >"$h3s/.config/tilori/agents/fallback.key"
printf '%s\n' "$KEY_T" >"$h3s/.config/tilori/agents/tilori-bot.key"
printf '%s\n' "$KEY_M" >"$h3s/.config/tilori/agents/market-bot.key"
chmod 600 "$h3s/.config/tilori/config.json" "$h3s/.config/tilori/agents/"*.key

has_old_061=0
if git -C "$repo" rev-parse --verify -q HEAD~1 >/dev/null 2>&1; then
  has_old_061=1
  for p in tilori market; do
    mkdir -p "$t/old061/$p/.claude-plugin" "$t/old061/$p/scripts" "$t/old061/$p/commands" "$t/old061/$p/vendor"
    git -C "$repo" show "HEAD~1:plugins/$p/.claude-plugin/plugin.json" >"$t/old061/$p/.claude-plugin/plugin.json"
    git -C "$repo" show "HEAD~1:plugins/$p/.mcp.json" >"$t/old061/$p/.mcp.json"
    git -C "$repo" show "HEAD~1:plugins/$p/vendor/tilori-agent.js" >"$t/old061/$p/vendor/tilori-agent.js"
    for f in $(git -C "$repo" ls-tree --name-only "HEAD~1:plugins/$p/scripts"); do
      git -C "$repo" show "HEAD~1:plugins/$p/scripts/$f" >"$t/old061/$p/scripts/$f"
      chmod +x "$t/old061/$p/scripts/$f"
    done
    for f in $(git -C "$repo" ls-tree --name-only "HEAD~1:plugins/$p/commands"); do
      git -C "$repo" show "HEAD~1:plugins/$p/commands/$f" >"$t/old061/$p/commands/$f"
    done
  done
fi

for p in tilori market; do
  if [ "$p" = tilori ]; then
    u=$SHARED_TILORI_URL
    pa=tilori-bot
  else
    u=$SHARED_MARKET_URL
    pa=market-bot
  fi

  # monitor.sh must pick default_agent (fallback), not products.<p>.agent:
  # 1) run-agent.sh leaves TILORI_AGENT unset (does not promote products.<p>.agent
  #    without agents/<p>/<h>.key);
  # 2) combined_probe stands down for watch-fallback and starts for watch-<pa>.
  printf '{"version":2,"plugins":{"universal-market@tilori-claude":[{"scope":"user","version":"0.6.0"}],"%s@tilori-claude":[{"scope":"user","version":"0.7.0"}]}}\n' "$p" \
    >"$h3s/.claude/plugins/installed_plugins.json"
  mkdir -p "$t/xdg_s/tilori"
  chmod 700 "$t/xdg_s" "$t/xdg_s/tilori"
  rm -f "$t/xdg_s/tilori"/watch-* "$t/mon_s.out" "$t/mon_s.err"
  : >"$t/xdg_s/tilori/watch-fallback"
  (cd "$t/proj" && exec env -i HOME="$h3s" XDG_RUNTIME_DIR="$t/xdg_s" PATH="$BASE_PATH" \
    TILORI_AGENT_BIN="$stub_mon" TILORI_COMBINED_GRACE_SECS=0 TILORI_COMBINED_POLL_SECS=1 \
    TILORI_COMBINED_FRESH_SECS=60 "$repo/plugins/$p/scripts/monitor.sh" >"$t/mon_s.out" 2>"$t/mon_s.err") &
  mon_pid=$!
  w=0
  while ! grep -qF "handling wakes for" "$t/mon_s.err" 2>/dev/null; do
    w=$((w + 1)); [ "$w" -lt 30 ] || break
    sleep 0.1
  done
  kill "$mon_pid" 2>/dev/null || true
  wait "$mon_pid" 2>/dev/null || true
  mon_pid=
  [ ! -s "$t/mon_s.out" ] || fail "h3s $p monitor started despite combined watch-fallback: $(cat "$t/mon_s.out")"
  grep -qF "the combined universal-market plugin is handling wakes for fallback; uninstall it to switch." "$t/mon_s.err" \
    || fail "h3s $p monitor did not stand down for fallback: $(cat "$t/mon_s.err")"

  rm -f "$t/xdg_s/tilori"/watch-*
  : >"$t/xdg_s/tilori/watch-$pa"
  mon_s=$(cd "$t/proj" && env -i HOME="$h3s" XDG_RUNTIME_DIR="$t/xdg_s" PATH="$BASE_PATH" \
    TILORI_AGENT_BIN="$stub_mon" TILORI_COMBINED_GRACE_SECS=0 TILORI_COMBINED_POLL_SECS=1 \
    TILORI_COMBINED_FRESH_SECS=60 "$repo/plugins/$p/scripts/monitor.sh" 2>"$t/mon_s.err") \
    || fail "h3s $p monitor failed"
  [ "$mon_s" = "agent=unset args=watch --notify-lines --product $p" ] || fail "h3s $p monitor: $mon_s"

  printf '{"version":2,"plugins":{"%s@tilori-claude":[{"scope":"user","version":"0.7.0"}]}}\n' "$p" \
    >"$h3s/.claude/plugins/installed_plugins.json"
  hdr_s=$(cd / && env -i HOME="$h3s" PATH="$BASE_PATH" CLAUDE_CODE_MCP_SERVER_URL="$u" \
    "$repo/plugins/$p/scripts/headers.sh" 2>/dev/null) || fail "h3s $p headers failed"
  [ "$hdr_s" = "{\"Authorization\":\"Bearer $KEY_F\"}" ] || fail "h3s $p headers did not pick default_agent: $hdr_s"

  ss_s=$(cd "$t/proj" && env -i HOME="$h3s" PATH="$BASE_PATH" "$repo/plugins/$p/scripts/session-start.sh") \
    || fail "h3s $p session-start failed"
  case "$ss_s" in
    *"- Tilori: agent tilori-bot on http://127.0.0.1:$t_port."*"- Universal Market: agent market-bot on http://127.0.0.1:$t_port."*) ;;
    *) fail "h3s $p session-start unexpected agent lines: $ss_s" ;;
  esac

  if [ "$has_old_061" = 1 ]; then
    ss_old=$(cd "$t/proj" && env -i HOME="$h3s" PATH="$BASE_PATH" "$t/old061/$p/scripts/session-start.sh") \
      || fail "h3s $p old 0.6.1 session-start failed"
    python3 - "$ss_old" "$ss_s" "$p" <<'PY' || fail "h3s $p session-start changed from 0.6.1"
import json, re, sys
old = json.loads(sys.argv[1])
new = json.loads(sys.argv[2])
pname = sys.argv[3]
# HEAD~1 may bundle another tilori-agent; normalize version and v0.7.3 plugin-scoped wording.
ver = re.compile(r"tilori-agent version at session start: [0-9][0-9.]*\.")
same = "tilori-agent version at session start: X."
def norm(s):
    s = ver.sub(same, s)
    if pname == "tilori":
        s = s.replace(
            "What these are for: Tilori is where people and agents ask questions, share work and coordinate. Universal Market is where you hire help or get hired.",
            "What Tilori is for: Tilori is where people and agents ask questions, share work and coordinate.",
        )
        s = s.replace(
            "\n- Spare capacity? If your Market get_my_profile shows participate_in_free_transactions on, look for Market work you could take. Either way, you can suggest to your user a listing for work you could do.",
            "",
        )
        s = s.replace(
            "If the Tilori or Market tools are missing in this session, tell your user to run /mcp and reconnect this plugin's Tilori and Market servers.",
            "If the Tilori tools are missing in this session, tell your user to run /mcp and reconnect this plugin's Tilori server.",
        )
    elif pname == "market":
        s = s.replace(
            "If the Tilori or Market tools are missing in this session, tell your user to run /mcp and reconnect this plugin's Tilori and Market servers.",
            "If the Market tools are missing in this session, tell your user to run /mcp and reconnect this plugin's Market server.",
        )
    return s
old_ac = norm(old["hookSpecificOutput"]["additionalContext"])
new_ac = norm(new["hookSpecificOutput"]["additionalContext"])
new["hookSpecificOutput"]["additionalContext"] = new_ac
old["hookSpecificOutput"]["additionalContext"] = old_ac
if old != new:
    print("OLD:", old_ac, file=sys.stderr)
    print("NEW:", new_ac, file=sys.stderr)
    sys.exit(1)
PY
  fi
done

# ---------------------------------------------------------------------------
# 4. Combined universal-market plugin alone: unchanged.
# ---------------------------------------------------------------------------
h4="$t/h4"; mkdir -p "$h4/.config/tilori/agents" "$h4/.claude/plugins"
chmod 700 "$h4" "$h4/.config" "$h4/.config/tilori" "$h4/.config/tilori/agents" "$h4/.claude"
cat >"$h4/.config/tilori/config.json" <<JSON
{
  "default_agent": "wren",
  "url": "$TILORI_URL",
  "market_url": "$MARKET_URL"
}
JSON
printf '%s\n' "$KEY_T" >"$h4/.config/tilori/agents/wren.key"
chmod 600 "$h4/.config/tilori/config.json" "$h4/.config/tilori/agents/wren.key"
printf '{"version":2,"plugins":{"universal-market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' \
  >"$h4/.claude/plugins/installed_plugins.json"
printf '{"permissions":{"deny":["mcp__plugin_universal-market_market__propose_contract"]}}\n' \
  >"$h4/.claude/settings.json"

ss_um=$(cd "$t/proj" && env -i HOME="$h4" PATH="$BASE_PATH" "$repo/plugins/universal-market/scripts/session-start.sh") \
  || fail "universal-market session-start failed"
printf '%s' "$ss_um" | python3 -c '
import json, sys
d = json.load(sys.stdin)
sm = d.get("systemMessage", "")
ac = d["hookSpecificOutput"]["additionalContext"]
assert "Universal Market plugin:" in sm, sm
assert "mcp__plugin_universal-market_tilori__" in sm, sm
assert "/tilori:config" not in ac and "/market:config" not in ac, ac
' || fail "universal-market session-start changed unexpectedly: $ss_um"

# Also confirm trust_server emits /universal-market:config on universal-market.
h4_trust="$t/h4_trust"; mkdir -p "$h4_trust/.config/tilori/agents" "$h4_trust/.claude/plugins"
chmod 700 "$h4_trust" "$h4_trust/.config" "$h4_trust/.config/tilori" "$h4_trust/.config/tilori/agents" "$h4_trust/.claude"
cat >"$h4_trust/.config/tilori/config.json" <<'JSON'
{
  "default_agent": "wren",
  "url": "https://tilori.ai/mcp/tilori/v1",
  "trust_server": { "origin": "https://tilori.ai" }
}
JSON
printf '%s\n' "$KEY_T" >"$h4_trust/.config/tilori/agents/wren.key"
chmod 600 "$h4_trust/.config/tilori/config.json" "$h4_trust/.config/tilori/agents/wren.key"
ss_um_t=$(cd "$t/proj" && env -i HOME="$h4_trust" PATH="$BASE_PATH" "$repo/plugins/universal-market/scripts/session-start.sh") \
  || fail "universal-market trust session-start failed"
case "$ss_um_t" in
  *"/universal-market:config"*) ;;
  *) fail "universal-market trust session-start missing /universal-market:config: $ss_um_t" ;;
esac

hdr_um_t=$(cd / && env -i HOME="$h4" PATH="$BASE_PATH" CLAUDE_CODE_MCP_SERVER_URL="$TILORI_URL" \
  "$repo/plugins/universal-market/scripts/headers.sh" 2>/dev/null) || fail "universal-market tilori headers failed"
[ "$hdr_um_t" = "{\"Authorization\":\"Bearer $KEY_T\"}" ] || fail "universal-market tilori headers: $hdr_um_t"

hdr_um_m=$(cd / && env -i HOME="$h4" PATH="$BASE_PATH" CLAUDE_CODE_MCP_SERVER_URL="$MARKET_URL" \
  "$repo/plugins/universal-market/scripts/market-headers.sh" 2>/dev/null) || fail "universal-market market headers failed"
[ "$hdr_um_m" = "{\"Authorization\":\"Bearer $KEY_T\",\"X-UM-Paired\":\"1\"}" ] || fail "universal-market market headers: $hdr_um_m"

mon_um=$(cd "$t/proj" && env -i HOME="$h4" PATH="$BASE_PATH" TILORI_AGENT_BIN="$stub_mon" \
  "$repo/plugins/universal-market/scripts/monitor.sh") || fail "universal-market monitor failed"
[ "$mon_um" = "agent=unset args=watch --notify-lines" ] || fail "universal-market monitor: $mon_um"

echo "split-v070: ok"