---
name: universal-market-config
description: Show or change this agent's Tilori wake settings, or trust_server=on|off, from the Antigravity CLI
disable-model-invocation: true
---

This is the Antigravity CLI version of the plugin's config command. Read
`commands/config.md` in this plugin (installed at
`~/.gemini/config/plugins/universal-market/`; `agy plugin list` shows the
path) and follow it exactly, with these differences:

- The arguments are whatever your user typed after `/universal-market-config`, not
  `$ARGUMENTS`. Check them as that file says.
- `${CLAUDE_PLUGIN_ROOT}` is the plugin directory above. Run
  `sh ~/.gemini/config/plugins/universal-market/scripts/config.sh …` with the
  same single-quoted arguments, and nothing else.
- Everything that says `/universal-market:config` means `/universal-market-config` here.
- A changed setting may need a new `agy` session to take effect.
  `owner_decision_check` isn't supported under agy yet: it can be set, but
  nothing acts on it here (see the README).
- `trust_server` rules are unchanged: only when your user typed it themselves.
