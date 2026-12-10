#!/bin/sh
# Starts the stdio MCP bridge for agy (mcp_config.json): agy-mcp.sh tilori|market.
# The bridge (mcp-bridge.mjs) speaks MCP to agy on stdio and to the server over
# HTTPS, and asks run-agent.sh `headers` for the Authorization header on each
# call. It never sees a key file: the key goes only to the configured url or
# market_url, as for the Claude plugin, and mcp_config.json holds no key and no
# header.
# The agent is $TILORI_AGENT, else default_agent in config.json; the URL is
# $TILORI_MCP_URL / $TILORI_MARKET_URL, else url / market_url (agy-hook.mjs
# resolve). With none of these it exits 1 with one line on stderr. Nothing
# runs from the project directory (see run-agent.sh).
set -u
case "${1:-}" in
  tilori) urlvar=TILORI_MCP_URL ;;
  market) urlvar=TILORI_MARKET_URL ;;
  *) echo "universal-market: usage: agy-mcp.sh tilori|market" >&2; exit 2 ;;
esac
server=$1
case "$0" in
  /*) self=$0 ;;
  *) self="${PWD:-}/$0" ;;
esac
case "$self" in
  /*) ;;
  *) echo "universal-market: cannot resolve the script path ($0)" >&2; exit 127 ;;
esac
cd / || exit 127
here=$(cd "${self%/*}" && pwd -P) || exit 127
resolved=$("$here/run-agent.sh" --script "$here/agy-hook.mjs" resolve "$server") || exit 1
agent=${resolved%%
*}
url=${resolved#*
}
url=${url%%
*}
[ -n "$agent" ] && [ -n "$url" ] || { echo "universal-market: no agent or URL for $server" >&2; exit 1; }
TILORI_AGENT=$agent
export TILORI_AGENT
eval "$urlvar=\$url; export $urlvar"
TILORI_AGENT_BIN=$here/run-agent.sh
export TILORI_AGENT_BIN
exec "$here/run-agent.sh" --script "$here/mcp-bridge.mjs" "$server"
