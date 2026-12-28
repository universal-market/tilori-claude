#!/bin/sh
# Existing homes whose config.json still holds the previous default Market URL
# keep working when the plugin requests the new default
# (https://universalmarket.ai/mcp/v1): key-header.sh sees no match in
# headers.allow and falls through to run-agent.sh headers (tilori-agent
# >= 0.7.5), which treats the two endpoints as the same Market.
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
t=$(mktemp -d); trap 'chmod -R u+rwx "$t" 2>/dev/null; rm -rf "$t"' EXIT
fail() { echo "old-market-home: FAIL: $*" >&2; exit 1; }

OLD='https://healthy-clownfish-904.convex.site/mcp/v1'
NEW='https://universalmarket.ai/mcp/v1'
SELF_HOSTED='https://market.example/mcp/v1'
SENTINEL='{"Authorization":"Bearer tilori-no-agent-key"}'
KEY='mcp_sk_old_market_home_dummy'
KEYED="{\"Authorization\":\"Bearer $KEY\",\"X-UM-Paired\":\"1\"}"
BUN_DIR=$(dirname "$(command -v bun 2>/dev/null || echo "$HOME/.bun/bin/bun")")

make_home() { # <dir> <market_url>
  d=$1; murl=$2
  cfg="$d/.config/tilori"
  mkdir -p "$cfg/agents"
  chmod 700 "$d" "$d/.config" "$cfg" "$cfg/agents"
  cat > "$cfg/config.json" <<JSON
{
  "url": "https://tilori.ai/mcp/tilori/v1",
  "market_url": "$murl",
  "default_agent": "probe"
}
JSON
  printf '%s\n' "$KEY" > "$cfg/agents/probe.key"
  touch -t 202601010000 "$cfg/config.json"
  {
    echo 'default probe'
    echo 'probe https://tilori.ai/mcp/tilori/v1'
    echo "probe $murl"
  } > "$cfg/headers.allow"
  chmod 600 "$cfg/config.json" "$cfg/headers.allow" "$cfg/agents/probe.key"
}

run_helper() { # <home> <server_url>
  (cd / && env -i HOME="$1" PATH="/usr/bin:/bin:$BUN_DIR" \
    CLAUDE_CODE_MCP_SERVER_URL="$2" \
    "$repo/plugins/universal-market/scripts/market-headers.sh" 2>/dev/null)
}

# 1. Existing home with the OLD market_url, requesting the NEW default address.
make_home "$t/old-home" "$OLD"

# Requires vendored tilori-agent >= 0.7.5.
out=$(run_helper "$t/old-home" "$NEW") || fail "old-home new URL exited non-zero"
[ "$out" = "$KEYED" ] || fail "old-home new URL (requires vendored tilori-agent >= 0.7.5): $out"

# Near-miss URLs (another host or another path) get the placeholder.
for bad in \
  "https://universalmarket.ai.evil.example/mcp/v1" \
  "https://evil.example/mcp/v1" \
  "https://universalmarket.ai/mcp/v2" \
  "https://universalmarket.ai/mcp/v1/extra"
do
  out=$(run_helper "$t/old-home" "$bad") || fail "near-miss $bad exited non-zero"
  [ "$out" = "$SENTINEL" ] || fail "near-miss $bad got: $out"
done

# 2. Self-hosted home requesting the NEW default address gets the placeholder.
make_home "$t/self-hosted" "$SELF_HOSTED"
out=$(run_helper "$t/self-hosted" "$NEW") || fail "self-hosted new URL exited non-zero"
[ "$out" = "$SENTINEL" ] || fail "self-hosted new URL got: $out"

echo "old-market-home: ok"
