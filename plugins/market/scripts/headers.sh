#!/bin/sh
# MCP headersHelper: prints {"Authorization":"Bearer <agent key>"} on stdout
# for Claude Code, only if CLAUDE_CODE_MCP_SERVER_URL matches this product's
# configured URL in ~/.config/tilori/config.json (picked by endpoint in
# tilori-agent headers / headersForEndpoint).
#
# On any failure (no agent, no key, a refused key or URL, no runtime) it
# prints the fixed placeholder instead of nothing so Claude Code does not
# fall back to OAuth and poison ~/.claude/mcp-needs-auth-cache.json.
# ${0%/*}, not dirname: no external command runs from the project directory.
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac

# Derive plugin name and product using shell builtins only.
plugin_name=
manifest="$here/../.claude-plugin/plugin.json"
if [ -r "$manifest" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *'"name"'*)
        if [ -z "$plugin_name" ]; then
          v=${line#*'"name"'}; v=${v#*'"'}; v=${v%%'"'*}
          case "$v" in '' | *[!A-Za-z0-9_-]*) ;; *) plugin_name=$v ;; esac
        fi
        ;;
    esac
  done < "$manifest"
fi
product=
mcpfile="$here/../.mcp.json"
if [ -r "$mcpfile" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *'"tilori"'*) product=tilori; break ;;
      *'"market"'*) product=market; break ;;
    esac
  done < "$mcpfile"
fi
case "$product" in
  tilori | market) ;;
  *)
    case "$plugin_name" in
      tilori | market) product=$plugin_name ;;
      *) product=tilori ;;
    esac
    ;;
esac
[ -n "$plugin_name" ] || plugin_name=$product

if { out=$(/bin/sh "$here/key-header.sh" 2>/dev/null) || out=$("$here/run-agent.sh" headers 2>/dev/null); } && case "$out" in *'"Authorization"'*) true ;; *) false ;; esac; then
  printf '%s\n' "$out"
else
  printf '%s\n' '{"Authorization":"Bearer tilori-no-agent-key"}'
  if [ "$product" = market ]; then
    srv=${CLAUDE_CODE_MCP_SERVER_URL:-}
    case "$srv" in https://?* | http://?*) case "$srv" in *[@?#[:cntrl:][:space:]]*) srv="the Market server" ;; esac ;; *) srv="the Market server" ;; esac
    echo "market: no key was sent to $srv, so Market will answer 401 invalid_token. Most likely this plugin's market_url differs from the one in ~/.config/tilori/config.json, the only URL the key is sent to, so nothing leaked. Fix: run /${plugin_name}:setup --url <url> in this session, or in a terminal run: echo '{\"market_url\":\"<url>\"}' | claude plugin configure ${plugin_name}@tilori-claude --values-stdin (using the market_url or products.market.url from ~/.config/tilori/config.json), then restart Claude Code. If config.json has no market_url, the session start note says what to add; if this agent isn't set up on this machine, run /${plugin_name}:setup." >&2
  else
    echo "${plugin_name}: no agent key for this session, so the Tilori MCP stays disconnected (see the plugin README, \"No agent key\")" >&2
  fi
fi
exit 0
