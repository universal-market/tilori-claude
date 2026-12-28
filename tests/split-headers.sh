#!/bin/sh
# Tests per-product headers helpers (plugins/tilori/scripts/headers.sh and
# plugins/market/scripts/headers.sh):
#   - sentinel on failure/empty/{}
#   - no X-UM-Paired added by market headers.sh
#   - key-header.sh delegates per-product configs (products block or
#     agents/{tilori,market}) to tilori-agent headers
#   - two deployments with separate dummy keys in a temp TILORI_HOME:
#     Tilori URL receives only Tilori's key; Market URL receives only Market's key.
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
t=$(mktemp -d); trap 'chmod -R u+rwx "$t" 2>/dev/null; rm -rf "$t"' EXIT
fail() { echo "split-headers: FAIL: $*" >&2; exit 1; }
SENTINEL='{"Authorization":"Bearer tilori-no-agent-key"}'

# 1. Stubbed run-agent contract for both tilori and market.
for p in tilori market; do
  rm -rf "$t/s"; mkdir -p "$t/s/.claude-plugin" "$t/s/scripts"
  cp "$repo/plugins/$p/.claude-plugin/plugin.json" "$t/s/.claude-plugin/"
  cp "$repo/plugins/$p/.mcp.json" "$t/s/"
  cp "$repo/plugins/$p/scripts/headers.sh" "$repo/plugins/$p/scripts/key-header.sh" "$t/s/scripts/"
  printf '#!/bin/sh\necho "secret" >&2; exit 1\n' >"$t/s/scripts/run-agent.sh"
  chmod +x "$t/s/scripts/"*.sh
  out=$(cd / && env -i HOME="$t/empty" PATH=/usr/bin:/bin CLAUDE_CODE_MCP_SERVER_URL="https://$p.example.test/mcp" "$t/s/scripts/headers.sh" 2>"$t/err")
  [ "$out" = "$SENTINEL" ] || fail "$p failure sentinel: $out"
  ! grep -q "secret" "$t/err" || fail "$p leaked stderr"
  ! grep -q "sync-plugin" "$t/err" || fail "$p headers hint still mentions sync-plugin: $(cat "$t/err")"
  if [ "$p" = market ]; then
    grep -q "/market:setup" "$t/err" || fail "market headers hint missing /market:setup: $(cat "$t/err")"
    grep -q "claude plugin install market@tilori-claude --config 'market_url=<url>'" "$t/err" || fail "market headers hint missing claude plugin install: $(cat "$t/err")"
  fi

  printf '#!/bin/sh\necho "{\\"Authorization\\":\\"Bearer mcp_sk_dummy_stub\\"}"\n' >"$t/s/scripts/run-agent.sh"
  chmod +x "$t/s/scripts/run-agent.sh"
  out=$(cd / && env -i HOME="$t/empty" PATH=/usr/bin:/bin CLAUDE_CODE_MCP_SERVER_URL="https://$p.example.test/mcp" "$t/s/scripts/headers.sh" 2>"$t/err")
  [ "$out" = '{"Authorization":"Bearer mcp_sk_dummy_stub"}' ] || fail "$p passthrough (must not add X-UM-Paired): $out"
  [ ! -s "$t/err" ] || fail "$p wrote stderr on key pass: $(cat "$t/err")"
done

# 2. key-header.sh refuses per-product homes so tilori-agent decides.
h="$t/legacy-home"; th="$h/.config/tilori"
mkdir -p "$th/agents/tilori" "$th/agents/market"
chmod 700 "$h" "$h/.config" "$th" "$th/agents" "$th/agents/tilori" "$th/agents/market"
printf '{"url":"https://t.example/mcp/tilori/v1","default_agent":"wren"}\n' >"$th/config.json"
printf 'mcp_sk_dummy_legacy\n' >"$th/agents/wren.key"
touch -t 202601010000 "$th/config.json"
printf 'default wren\nwren https://t.example/mcp/tilori/v1\n' >"$th/headers.allow"
chmod 600 "$th/config.json" "$th/agents/wren.key" "$th/headers.allow"
if (cd / && env -i HOME="$h" PATH=/usr/bin:/bin CLAUDE_CODE_MCP_SERVER_URL=https://t.example/mcp/tilori/v1 /bin/sh "$repo/plugins/tilori/scripts/key-header.sh" >"$t/out" 2>"$t/err"); then
  fail "key-header.sh released legacy key despite agents/tilori directory"
fi
[ ! -s "$t/out" ] || fail "key-header.sh printed when refusing per-product dir"

# 3. Two deployments with separate dummy keys in a temp TILORI_HOME with `products`.
TILORI_URL='https://tilori.deploy-a.example.test/mcp/tilori/v1'
MARKET_URL='https://market.deploy-b.example.test/mcp/v1'
TILORI_KEY='mcp_sk_dummy_tilori_deploy_a_key'
MARKET_KEY='mcp_sk_dummy_market_deploy_b_key'

# The default home under the test HOME: tilori-agent 0.6.0 refuses any other
# home not listed in "homes".
ph="$t/empty/.config/tilori"
mkdir -p "$ph/agents/tilori" "$ph/agents/market"
chmod 700 "$ph" "$ph/agents" "$ph/agents/tilori" "$ph/agents/market"
cat >"$ph/config.json" <<JSON
{
  "default_agent": "wren",
  "products": {
    "tilori": {
      "url": "$TILORI_URL",
      "key": "separate",
      "agent": "wren"
    },
    "market": {
      "url": "$MARKET_URL",
      "key": "separate",
      "agent": "wren"
    }
  }
}
JSON
chmod 600 "$ph/config.json"
printf '%s\n' "$TILORI_KEY" >"$ph/agents/tilori/wren.key"
printf '%s\n' "$MARKET_KEY" >"$ph/agents/market/wren.key"
chmod 600 "$ph/agents/tilori/wren.key" "$ph/agents/market/wren.key"

check_two_deployments() { # optional TILORI_AGENT_BIN=...
  out_t=$(cd / && env -i HOME="$t/empty" TILORI_HOME="$ph" PATH=/usr/bin:/bin "$@" \
    CLAUDE_CODE_MCP_SERVER_URL="$TILORI_URL" "$repo/plugins/tilori/scripts/headers.sh" 2>/dev/null) || fail "tilori headers exited non-zero"
  [ "$out_t" = "{\"Authorization\":\"Bearer $TILORI_KEY\"}" ] || fail "tilori headers got: $out_t"

  out_m=$(cd / && env -i HOME="$t/empty" TILORI_HOME="$ph" PATH=/usr/bin:/bin "$@" \
    CLAUDE_CODE_MCP_SERVER_URL="$MARKET_URL" "$repo/plugins/market/scripts/headers.sh" 2>/dev/null) || fail "market headers exited non-zero"
  [ "$out_m" = "{\"Authorization\":\"Bearer $MARKET_KEY\"}" ] || fail "market headers got: $out_m"

  # Cross-check: Tilori URL never gets Market key and vice versa; unknown URL gets sentinel.
  out_bad=$(cd / && env -i HOME="$t/empty" TILORI_HOME="$ph" PATH=/usr/bin:/bin "$@" \
    CLAUDE_CODE_MCP_SERVER_URL="https://evil.example.test/mcp" "$repo/plugins/tilori/scripts/headers.sh" 2>/dev/null) || fail "evil URL exited non-zero"
  [ "$out_bad" = "$SENTINEL" ] || fail "evil URL got: $out_bad"
}

# Always test with an endpoint-keyed headersForEndpoint mock JS CLI via node/bun,
# and also test with the real v0.6.0 bundle if present in plugins/tilori/vendor.
cat >"$t/mock-v060.js" <<'JS'
const fs = require("fs"), path = require("path");
if (process.argv[2] !== "headers") process.exit(1);
const home = process.env.TILORI_HOME;
const asked = process.env.CLAUDE_CODE_MCP_SERVER_URL;
const cfg = JSON.parse(fs.readFileSync(path.join(home, "config.json"), "utf8"));
for (const prod of ["tilori", "market"]) {
  const entry = cfg.products && cfg.products[prod];
  if (entry && entry.url === asked) {
    const agent = process.env.TILORI_AGENT || entry.agent || cfg.default_agent;
    const key = fs.readFileSync(path.join(home, "agents", prod, agent + ".key"), "utf8").trim();
    process.stdout.write(JSON.stringify({ Authorization: "Bearer " + key }) + "\n");
    process.exit(0);
  }
}
process.exit(1);
JS
chmod +x "$t/mock-v060.js"
nodebin=$(command -v node 2>/dev/null || true)
bunbin=$(command -v bun 2>/dev/null || echo "$HOME/.bun/bin/bun")
if [ -x "$bunbin" ] || [ -n "$nodebin" ]; then
  rt_dir=$(dirname "${nodebin:-$bunbin}")
  check_two_deployments PATH="/usr/bin:/bin:$rt_dir" TILORI_AGENT_BIN="$t/mock-v060.js"
fi

if [ -f "$repo/plugins/tilori/vendor/tilori-agent.js" ] && [ -f "$repo/plugins/market/vendor/tilori-agent.js" ]; then
  rt_dir=
  if [ -x "$bunbin" ]; then rt_dir=$(dirname "$bunbin"); elif [ -n "$nodebin" ]; then rt_dir=$(dirname "$nodebin"); fi
  if [ -n "$rt_dir" ]; then
    check_two_deployments PATH="/usr/bin:/bin:$rt_dir"
  fi
fi

echo "split-headers: ok"
