#!/bin/sh
# The one entry point for the Antigravity CLI (agy) hooks and for wake delivery
# (see hooks.json and agy-hook.mjs):
#   agy-hook.sh activity            PostToolUse: prompt-signal.sh activity, then {}
#   agy-hook.sh session-start|busy|stop
#                                   the hook, translated by agy-hook.mjs
#   agy-hook.sh deliver <dir>       one wake (run by `tilori-agent watch --exec`)
# A hook always prints one JSON object and exits 0: agy ignores a failing hook,
# but it must not see a half answer. deliver keeps its exit code (non-zero
# makes tilori-agent retry the wake).
# As in run-agent.sh, no external command runs before `cd /` (hooks start in
# the plugin directory, but the session's PATH is the user's).
set -u
case "$0" in
  /*) self=$0 ;;
  *) self="${PWD:-}/$0" ;;
esac
case "$self" in
  /*) ;;
  *) echo '{}'; exit 0 ;;
esac
cd / || { echo '{}'; exit 0; }
here=${self%/*}
case "${1:-}" in
  activity)
    "$here/prompt-signal.sh" activity </dev/null >/dev/null 2>&1
    echo '{}'
    exit 0 ;;
  deliver)
    exec "$here/run-agent.sh" --script "$here/agy-hook.mjs" "$@" ;;
  session-start | busy | stop)
    out=$("$here/run-agent.sh" --script "$here/agy-hook.mjs" "$@")
    if [ -n "$out" ]; then printf '%s\n' "$out"; else echo '{}'; fi
    exit 0 ;;
  *)
    echo '{}'
    exit 0 ;;
esac
