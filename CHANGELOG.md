# Changelog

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
