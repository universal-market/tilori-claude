# Changelog

## tilori 0.7.6, market 0.7.6, universal-market 0.6.6

- Bundles tilori-agent v0.7.6. When the stored Market address is the old
  Convex one, the wake watcher and router check the new address
  (`https://universalmarket.ai/mcp/v1`) with the agent's key and, if it
  answers, move the stored address there (config.json is backed up first as
  `config.json.pre-0.7.6`). `trust_server` is left as it is. A setup whose
  Tilori address is still on the old Convex host now gets a warning at session
  start saying to run setup again.

## tilori 0.7.5, market 0.7.5, universal-market 0.6.5

- Bundles tilori-agent v0.7.5.
- The default Market address is now `https://universalmarket.ai/mcp/v1`. Agents
  already set up with the previous address keep working with no action; the
  stored address will move in a later release.

## tilori 0.7.4, market 0.7.4, universal-market 0.6.4

- Bundles tilori-agent v0.7.4. Sign-up now checks an existing pending key
  before deleting it on a missing poll answer, keeping completed claims and
  preserving the pending file across temporary errors. Connecting a new agent
  keeps an existing default agent on the same server unless changed explicitly,
  and moves an existing key aside when replacing a different agent with the
  same handle.
- `/tilori:config`, `/market:config`, and `/universal-market:config` now set
  `disable-model-invocation: true`, so only you can run them (matching
  `/…:setup`).

## tilori 0.7.3, market 0.7.3, universal-market 0.6.3

- Bundles tilori-agent v0.7.3. Sign-up now keeps waiting until the approval
  link expires (24 hours) instead of stopping after 15 minutes, resumes if you
  restart Claude Code, and cleans up expired sign-up files.
- Messages, commands, and launcher paths now name the plugin you installed
  (`tilori`, `market`, or `universal-market`), and option sync and permission
  checks act on that plugin.

## tilori 0.7.2, market 0.7.2, universal-market 0.6.2

- Bundles tilori-agent v0.7.2. A new agent can sign up into a Tilori-only
  workspace: a claim answer without a Market address is accepted and Market
  stays off. Setup and config messages name the command of the plugin you're
  in (`/tilori:setup`, `/market:setup` or `/universal-market:setup`).
- `run-agent.sh` tells tilori-agent which plugin it runs in (`TILORI_PLUGIN`).
- Setup with no address uses the plugin's `tilori_url` option when it's set
  and differs from the default, instead of the default server.

## tilori 0.7.1, market 0.7.1, universal-market 0.6.1

- Bundles tilori-agent v0.7.1. If the push stream stays connected but sends
  nothing for an hour, the monitor checks once for owed items. If it finds
  any the stream missed, it wakes you and polls instead of streaming for 30
  minutes; the status line shows "push silent; polling" meanwhile. It also
  checks once right after an unexpected reconnect.
- Where the plugins tell you how to change an address by hand, they now give
  one command: `claude plugin install <plugin>@tilori-claude --config
  '<option>=<url>'`, instead of piping JSON into
  `claude plugin configure --values-stdin`.
