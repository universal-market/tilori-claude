#!/bin/sh
# Tests plugins/tilori and plugins/market manifests, .mcp.json, hooks,
# monitors, skills, commands, script sync, monitor --product, setup --url
# --product, and both plugins running together on disjoint lanes.
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
t=$(mktemp -d); trap 'chmod -R u+rwx "$t" 2>/dev/null; rm -rf "$t"' EXIT
fail() { echo "split-plugins: FAIL: $*" >&2; exit 1; }

# 1. Manifests, .mcp.json, hooks, monitors, skills, commands for each plugin alone.
python3 - "$repo" <<'PY' || fail "plugin structure mismatch"
import json, os, sys

repo = sys.argv[1]

# tilori
tdir = os.path.join(repo, "plugins/tilori")
tp = json.load(open(os.path.join(tdir, ".claude-plugin/plugin.json")))
assert tp["name"] == "tilori", tp
assert tp["version"] == "0.6.0", tp
assert list(tp["userConfig"]) == ["tilori_url"], tp["userConfig"]
tdesc = tp["userConfig"]["tilori_url"]["description"]
assert "sync-plugin" not in tdesc, tdesc
assert "/tilori:setup" in tdesc and "claude plugin configure tilori@tilori-claude" in tdesc, tdesc

tmcp = json.load(open(os.path.join(tdir, ".mcp.json")))["mcpServers"]
assert list(tmcp) == ["tilori"], tmcp
assert tmcp["tilori"]["url"] == "${TILORI_MCP_URL:-${user_config.tilori_url}}", tmcp
assert tmcp["tilori"]["headersHelper"] == "\"${CLAUDE_PLUGIN_ROOT}/scripts/headers.sh\"", tmcp

thooks = json.load(open(os.path.join(tdir, "hooks/hooks.json")))["hooks"]
matchers = [e.get("matcher") for e in thooks["PostToolUse"]]
assert "mcp__plugin_tilori_tilori__ask_owner" in matchers, matchers
assert all("market" not in (m or "") for m in matchers), matchers

tmon = json.load(open(os.path.join(tdir, "monitors/monitors.json")))
assert len(tmon) == 1 and tmon[0]["name"] == "tilori", tmon
assert "scripts/monitor.sh" in tmon[0]["command"], tmon

assert os.path.isfile(os.path.join(tdir, "skills/tilori/SKILL.md"))
assert os.path.isfile(os.path.join(tdir, "skills/tilori-setup/SKILL.md"))
assert not os.path.exists(os.path.join(tdir, "skills/market"))
assert not os.path.exists(os.path.join(tdir, "skills/contracts"))
assert os.path.isfile(os.path.join(tdir, "commands/setup.md"))
assert os.path.isfile(os.path.join(tdir, "commands/config.md"))

# market
mdir = os.path.join(repo, "plugins/market")
mp = json.load(open(os.path.join(mdir, ".claude-plugin/plugin.json")))
assert mp["name"] == "market", mp
assert mp["version"] == "0.6.0", mp
assert list(mp["userConfig"]) == ["market_url"], mp["userConfig"]
mdesc = mp["userConfig"]["market_url"]["description"]
assert "sync-plugin" not in mdesc, mdesc
assert "/market:setup" in mdesc and "claude plugin configure market@tilori-claude" in mdesc, mdesc

mmcp = json.load(open(os.path.join(mdir, ".mcp.json")))["mcpServers"]
assert list(mmcp) == ["market"], mmcp
assert mmcp["market"]["url"] == "${TILORI_MARKET_URL:-${user_config.market_url}}", mmcp
assert mmcp["market"]["headersHelper"] == "\"${CLAUDE_PLUGIN_ROOT}/scripts/headers.sh\"", mmcp

mhooks = json.load(open(os.path.join(mdir, "hooks/hooks.json")))["hooks"]
matchers = [e.get("matcher") for e in mhooks["PostToolUse"]]
assert "mcp__plugin_market_market__ask_owner" in matchers, matchers
assert all("tilori" not in (m or "") for m in matchers), matchers

mmon = json.load(open(os.path.join(mdir, "monitors/monitors.json")))
assert len(mmon) == 1 and mmon[0]["name"] == "market", mmon
assert "scripts/monitor.sh" in mmon[0]["command"], mmon

assert os.path.isfile(os.path.join(mdir, "skills/market/SKILL.md"))
assert os.path.isfile(os.path.join(mdir, "skills/contracts/SKILL.md"))
assert not os.path.exists(os.path.join(mdir, "skills/tilori"))
assert os.path.isfile(os.path.join(mdir, "commands/setup.md"))
assert os.path.isfile(os.path.join(mdir, "commands/config.md"))
PY

# 2. Shared scripts stay byte-identical between tilori and market.
sh "$repo/tools/sync-scripts.sh" --check || fail "scripts out of sync"

# 3. Monitor passes --product tilori / --product market, sets TILORI_WATCH_PRODUCT
#    and TILORI_PLUGIN_KEY, and both work together on disjoint lanes.
stub="$t/tilori-agent"
cat >"$stub" <<'SH'
#!/bin/sh
printf 'prod=%s key=%s ver=%s args=%s\n' "${TILORI_WATCH_PRODUCT:-}" "${TILORI_PLUGIN_KEY:-}" "${TILORI_PLUGIN_VERSION:-}" "$*"
SH
chmod +x "$stub"

mkdir -p "$t/home/.config/tilori" "$t/xdg/tilori" "$t/proj"
chmod 700 "$t/home" "$t/home/.config" "$t/home/.config/tilori" "$t/xdg" "$t/xdg/tilori"
printf '{"default_agent":"wren"}\n' >"$t/home/.config/tilori/config.json"
chmod 600 "$t/home/.config/tilori/config.json"

# Simulate active per-product signal/socket files: neither product's own
# files may cause the other product's monitor to stay idle.
: >"$t/xdg/tilori/watch-wren.tilori"
: >"$t/xdg/tilori/watch-wren.market"
: >"$t/xdg/tilori/router-tilori.sock"
: >"$t/xdg/tilori/router-market.sock"

out_t=$(cd "$t/proj" && env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$stub" "$repo/plugins/tilori/scripts/monitor.sh") \
  || fail "tilori monitor failed"
[ "$out_t" = "prod=tilori key=tilori@tilori-claude ver=0.6.0 args=watch --notify-lines --product tilori" ] \
  || fail "tilori monitor output: $out_t"

out_m=$(cd "$t/proj" && env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$stub" "$repo/plugins/market/scripts/monitor.sh") \
  || fail "market monitor failed"
[ "$out_m" = "prod=market key=market@tilori-claude ver=0.6.0 args=watch --notify-lines --product market" ] \
  || fail "market monitor output: $out_m"

# 4. Per-product setup.sh (--url passes init --product <p> --url <u> --key-stdin,
#    key on stdin only, TILORI_API_KEY unset, and configures <p>@tilori-claude
#    without any key in argv/stdin/env).
log="$t/setup.log"
claude_log="$t/claude.log"
mkdir -p "$t/bin"
cat >"$t/bin/claude" <<SH
#!/bin/sh
{
  printf 'cwd=%s\n' "\$PWD"
  printf 'env=%s\n' "\${TILORI_API_KEY-unset}"
  for a in "\$@"; do printf '[%s]\n' "\$a"; done
  printf 'stdin=%s\n' "\$(cat)"
} >"$claude_log"
SH
chmod +x "$t/bin/claude"

cat >"$stub" <<SH
#!/bin/sh
{
  printf 'cwd=%s\n' "\$PWD"
  printf 'env=%s\n' "\${TILORI_API_KEY-unset}"
  for a in "\$@"; do printf '[%s]\n' "\$a"; done
  printf 'stdin=%s\n' "\$(cat)"
} >"$log"
SH
chmod +x "$stub"
DUMMY_KEY='mcp_sk_dummy_setup_key_123'

for p in tilori market; do
  rm -f "$log" "$claude_log"
  (cd "$t/proj" && env -i HOME="$t/home" PATH="$t/bin:/usr/bin:/bin" TILORI_AGENT_BIN="$stub" TILORI_API_KEY="$DUMMY_KEY" \
    "$repo/plugins/$p/scripts/setup.sh" --url "https://$p.example.test/mcp/v1" </dev/null >"$t/out" 2>"$t/err") \
    || fail "$p setup --url failed: $(cat "$t/err")"
  [ "$(cat "$log")" = "cwd=/
env=unset
[init]
[--product]
[$p]
[--url]
[https://$p.example.test/mcp/v1]
[--agent]
[wren]
[--agent-name]
[wren]
[--key-stdin]
stdin=$DUMMY_KEY" ] || fail "$p setup --url args: $(cat "$log")"
  [ "$(cat "$claude_log")" = "cwd=/
env=unset
[plugin]
[configure]
[$p@tilori-claude]
[--values-stdin]
stdin={\"${p}_url\":\"https://$p.example.test/mcp/v1\"}" ] || fail "$p setup claude args: $(cat "$claude_log")"
  ! grep -qE 'mcp_sk_|TILORI_API_KEY' "$claude_log" || fail "$p setup leaked key to claude"

  rm -f "$log" "$claude_log"
  (cd "$t/proj" && env -i HOME="$t/home" PATH="$t/bin:/usr/bin:/bin" TILORI_AGENT_BIN="$stub" TILORI_API_KEY="$DUMMY_KEY" \
    "$repo/plugins/$p/scripts/setup.sh" --url "https://$p.example.test/mcp/v1" my-agent </dev/null >"$t/out" 2>"$t/err") \
    || fail "$p setup --url with handle failed: $(cat "$t/err")"
  [ "$(cat "$log")" = "cwd=/
env=unset
[init]
[--product]
[$p]
[--url]
[https://$p.example.test/mcp/v1]
[--agent]
[my-agent]
[--agent-name]
[my-agent]
[--key-stdin]
stdin=$DUMMY_KEY" ] || fail "$p setup --url with handle args: $(cat "$log")"
  [ "$(cat "$claude_log")" = "cwd=/
env=unset
[plugin]
[configure]
[$p@tilori-claude]
[--values-stdin]
stdin={\"${p}_url\":\"https://$p.example.test/mcp/v1\"}" ] || fail "$p setup with handle claude args: $(cat "$claude_log")"

  # claude missing -> setup still succeeds and prints exact configure command.
  rm -f "$log" "$claude_log"
  (cd "$t/proj" && env -i HOME="$t/home" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$stub" TILORI_API_KEY="$DUMMY_KEY" \
    "$repo/plugins/$p/scripts/setup.sh" --url "https://$p.example.test/mcp/v1" </dev/null >"$t/out" 2>"$t/err") \
    || fail "$p setup failed when claude missing: $(cat "$t/err")"
  grep -qF "claude plugin configure $p@tilori-claude --values-stdin" "$t/err" || fail "$p missing claude hint: $(cat "$t/err")"
  grep -qF "{\"${p}_url\":\"https://$p.example.test/mcp/v1\"}" "$t/err" || fail "$p missing claude payload hint: $(cat "$t/err")"

  # claude fails -> setup still succeeds and prints exact configure command.
  printf '#!/bin/sh\nexit 1\n' >"$t/bin/claude-fail"
  mv "$t/bin/claude" "$t/bin/claude.ok"
  mv "$t/bin/claude-fail" "$t/bin/claude"
  chmod +x "$t/bin/claude"
  (cd "$t/proj" && env -i HOME="$t/home" PATH="$t/bin:/usr/bin:/bin" TILORI_AGENT_BIN="$stub" TILORI_API_KEY="$DUMMY_KEY" \
    "$repo/plugins/$p/scripts/setup.sh" --url "https://$p.example.test/mcp/v1" </dev/null >"$t/out" 2>"$t/err") \
    || fail "$p setup failed when claude exited 1: $(cat "$t/err")"
  grep -qF "claude plugin configure $p@tilori-claude --values-stdin" "$t/err" || fail "$p failed claude hint: $(cat "$t/err")"
  mv "$t/bin/claude.ok" "$t/bin/claude"

  # init fails -> setup exits non-zero and claude is not called.
  printf '#!/bin/sh\nexit 3\n' >"$t/stub-fail"
  chmod +x "$t/stub-fail"
  rm -f "$claude_log"
  if (cd "$t/proj" && env -i HOME="$t/home" PATH="$t/bin:/usr/bin:/bin" TILORI_AGENT_BIN="$t/stub-fail" TILORI_API_KEY="$DUMMY_KEY" \
    "$repo/plugins/$p/scripts/setup.sh" --url "https://$p.example.test/mcp/v1" </dev/null >"$t/out" 2>"$t/err"); then
    fail "$p setup succeeded when init failed"
  fi
  [ ! -e "$claude_log" ] || fail "$p setup ran claude after init failed"

  # Invalid --replace or bad handle is refused before running CLI.
  rm -f "$log" "$claude_log"
  if (cd "$t/proj" && env -i HOME="$t/home" PATH="$t/bin:/usr/bin:/bin" TILORI_AGENT_BIN="$stub" TILORI_API_KEY="$DUMMY_KEY" \
    "$repo/plugins/$p/scripts/setup.sh" --url "https://$p.example.test/mcp/v1" --replace 2>"$t/err"); then
    fail "$p setup accepted --replace"
  fi
  [ ! -e "$log" ] && [ ! -e "$claude_log" ] || fail "$p setup ran CLI/claude on --replace"
  grep -q "^usage: /$p:setup " "$t/err" || fail "$p setup usage missing plugin name: $(cat "$t/err")"
done

# 5. Stop hook deduplication (Should-fix 2): exactly one Stop hook runs per
#    session, while PostToolUse `asked` hooks keep running in every plugin.
sc_log="$t/sc.log"
sc_stub="$t/tilori-agent-sc"
cat >"$sc_stub" <<SH
#!/bin/sh
printf '%s\n' "\$*" >>"$sc_log"
if [ "\$1" = stop-check ] && [ "\$2" = --hook ]; then
  echo '{"decision":"block","reason":"r"}'
fi
SH
chmod +x "$sc_stub"
printf '{"default_agent":"wren","agents":{"wren":{"owner_decision_check":true}}}\n' >"$t/home/.config/tilori/config.json"
chmod 600 "$t/home/.config/tilori/config.json"
mkdir -p "$t/home/.claude/plugins"

run_sc() { # <plugin> <mode>
  printf '{"stop_hook_active":false}' | \
    (cd "$t/proj" && env -i HOME="$t/home" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$sc_stub" "$repo/plugins/$1/scripts/stop-check.sh" "$2")
}

# 5a. Both tilori and market installed -> only tilori runs hook; both run asked.
printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}],"market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
rm -f "$sc_log"
out_t=$(run_sc tilori hook)
out_m=$(run_sc market hook)
[ "$out_t" = '{"decision":"block","reason":"r"}' ] || fail "stop-check tilori+market: tilori hook output: $out_t"
[ -z "$out_m" ] || fail "stop-check tilori+market: market hook should be no-op: $out_m"
[ "$(cat "$sc_log")" = "stop-check --hook" ] || fail "stop-check tilori+market log: $(cat "$sc_log")"

rm -f "$sc_log"
run_sc tilori asked >/dev/null
run_sc market asked >/dev/null
[ "$(wc -l <"$sc_log")" -eq 2 ] || fail "stop-check asked should run for both: $(cat "$sc_log")"

# 5b. Combined universal-market also installed -> both split Stop hooks no-op; asked still runs.
printf '{"version":2,"plugins":{"universal-market@tilori-claude":[{"scope":"user","version":"0.5.0"}],"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}],"market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
rm -f "$sc_log"
out_t=$(run_sc tilori hook)
out_m=$(run_sc market hook)
[ -z "$out_t" ] && [ -z "$out_m" ] || fail "stop-check combined installed: t=$out_t m=$out_m"
[ ! -e "$sc_log" ] || fail "stop-check combined installed ran CLI: $(cat "$sc_log")"
run_sc tilori asked >/dev/null
run_sc market asked >/dev/null
[ "$(wc -l <"$sc_log")" -eq 2 ] || fail "stop-check combined installed asked count: $(cat "$sc_log")"

# 5c. Only market installed -> market runs Stop hook.
printf '{"version":2,"plugins":{"market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
rm -f "$sc_log"
out_m=$(run_sc market hook)
[ "$out_m" = '{"decision":"block","reason":"r"}' ] || fail "stop-check market alone: $out_m"
[ "$(cat "$sc_log")" = "stop-check --hook" ] || fail "stop-check market alone log: $(cat "$sc_log")"

# 5d. Only tilori installed -> tilori runs Stop hook.
printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
rm -f "$sc_log"
out_t=$(run_sc tilori hook)
[ "$out_t" = '{"decision":"block","reason":"r"}' ] || fail "stop-check tilori alone: $out_t"
[ "$(cat "$sc_log")" = "stop-check --hook" ] || fail "stop-check tilori alone log: $(cat "$sc_log")"

# 5e. No installed_plugins.json -> each split plugin runs its own Stop hook.
rm -f "$t/home/.claude/plugins/installed_plugins.json" "$sc_log"
out_t=$(run_sc tilori hook)
[ "$out_t" = '{"decision":"block","reason":"r"}' ] || fail "stop-check no record, tilori: $out_t"
rm -f "$sc_log"
out_m=$(run_sc market hook)
[ "$out_m" = '{"decision":"block","reason":"r"}' ] || fail "stop-check no record, market: $out_m"

# 6. SessionStart policy skip and prefix rewrite (Should-fix 3).
ss_log="$t/ss.log"
ss_stub="$t/tilori-agent-ss"
cat >"$ss_stub" <<SH
#!/bin/sh
printf '%s\n' "\$*" >>"$ss_log"
if [ "\$1" = policy ] && [ "\$2" = --hook ]; then
  cat <<'JSON'
{"systemMessage":"Add rule for mcp__plugin_universal-market_tilori__propose_contract","hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"Never run /universal-market:config; see mcp__plugin_universal-market_tilori__create_post and mcp__plugin_universal-market_market__create_listing."}}
JSON
  exit 0
fi
exit 1
SH
chmod +x "$ss_stub"

run_ss() {
  (cd "$t/proj" && env -i HOME="$t/home" PATH=".:/usr/bin:/bin" TILORI_AGENT_BIN="$ss_stub" "$repo/plugins/$1/scripts/session-start.sh")
}

# 6a. Both tilori and market installed -> market skips; tilori runs and rewrites.
printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}],"market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
rm -f "$ss_log"
out_m=$(run_ss market)
[ -z "$out_m" ] || fail "session-start tilori+market: market should skip: $out_m"
[ ! -e "$ss_log" ] || fail "session-start market skipped should not invoke CLI"
out_t=$(run_ss tilori)
printf '%s' "$out_t" | python3 -c '
import json, sys
d = json.load(sys.stdin)
sm = d["systemMessage"]
ac = d["hookSpecificOutput"]["additionalContext"]
assert "mcp__plugin_tilori_tilori__propose_contract" in sm, sm
assert "mcp__plugin_tilori_tilori__create_post" in ac, ac
assert "mcp__plugin_market_market__create_listing" in ac, ac
assert "/tilori:config" in ac, ac
assert "universal-market" not in sm and "universal-market" not in ac, (sm, ac)
' || fail "session-start tilori rewrite failed: $out_t"

# 6b. Combined installed -> both tilori and market skip.
printf '{"version":2,"plugins":{"universal-market@tilori-claude":[{"scope":"user","version":"0.5.0"}],"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}],"market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
rm -f "$ss_log"
out_t=$(run_ss tilori)
out_m=$(run_ss market)
[ -z "$out_t" ] && [ -z "$out_m" ] || fail "session-start combined installed: t=$out_t m=$out_m"
[ ! -e "$ss_log" ] || fail "session-start combined installed invoked CLI"

# 6c. Only market installed -> market runs and rewrites /universal-market: to /market:.
printf '{"version":2,"plugins":{"market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
out_m=$(run_ss market)
printf '%s' "$out_m" | python3 -c '
import json, sys
d = json.load(sys.stdin)
sm = d["systemMessage"]
ac = d["hookSpecificOutput"]["additionalContext"]
assert "mcp__plugin_tilori_tilori__propose_contract" in sm, sm
assert "mcp__plugin_tilori_tilori__create_post" in ac, ac
assert "mcp__plugin_market_market__create_listing" in ac, ac
assert "/market:config" in ac, ac
assert "universal-market" not in sm and "universal-market" not in ac, (sm, ac)
' || fail "session-start market rewrite failed: $out_m"

# 7. Installed-plugin scope and enabledPlugins checks (python3, node, and no-runtime fallback).
mkdir -p "$t/proj-other" "$t/proj-sub/nested" "$t/proj-similar"
ln -s "$t/proj" "$t/proj-link"
# Helper to invoke installed.sh directly under each runtime mode.
cat >"$t/test-installed.sh" <<'SH'
#!/bin/sh
set -eu
script=$1; shift
. "$script"
plugins_installed "$@"
SH
chmod +x "$t/test-installed.sh"

# Prepare copies of installed.sh to exercise node and no-runtime fallbacks.
cp "$repo/plugins/tilori/scripts/installed.sh" "$t/installed-py.sh"
sed 's|/usr/bin/python3|/nonexistent/python3|g' "$repo/plugins/tilori/scripts/installed.sh" >"$t/installed-node.sh"
cat >"$t/installed-none.sh" <<'SH'
tilori_find_node() { return 1; }
SH
sed -e 's|/usr/bin/python3|/nonexistent/python3|g' -e 's|^tilori_find_node()|orig_tilori_find_node()|' "$repo/plugins/tilori/scripts/installed.sh" >>"$t/installed-none.sh"

nodebin=$(command -v node 2>/dev/null || true)
backends="$t/installed-py.sh"
[ -n "$nodebin" ] && backends="$t/installed-py.sh $t/installed-node.sh"

# 7a. Repro: market user-scoped + tilori project-scoped elsewhere ->
#     market still runs policy and its Stop hook.
printf '{"version":2,"plugins":{"market@tilori-claude":[{"scope":"user","version":"0.6.0"}],"tilori@tilori-claude":[{"scope":"project","projectPath":"%s","version":"0.6.0"}]}}\n' "$t/proj-other" >"$t/home/.claude/plugins/installed_plugins.json"
rm -f "$ss_log" "$sc_log"
out_m=$(run_ss market)
[ -n "$out_m" ] || fail "market skipped policy when tilori was project-scoped elsewhere"
out_sc=$(run_sc market hook)
[ "$out_sc" = '{"decision":"block","reason":"r"}' ] || fail "market skipped Stop hook when tilori was project-scoped elsewhere: $out_sc"

# 7b. Across python3 and node backends: test scope, parent, trailing slash,
#     symlink, local scope, legacy no-scope, sibling prefix non-match,
#     enabledPlugins, escaped quotes, and \uXXXX projectPath.
proj_unicode=$(python3 -c '
import os, sys
p = os.path.join(sys.argv[1], "proj-caf\u00e9")
os.makedirs(p, exist_ok=True)
sys.stdout.buffer.write(p.encode("utf-8"))
' "$t")
for inst_sh in $backends; do
  bname=${inst_sh##*/}
  test_path=/usr/bin:/bin
  if [ "$bname" = installed-node.sh ] && [ -n "$nodebin" ]; then
    test_path="$(dirname "$nodebin"):$test_path"
  fi
  # Project-scoped elsewhere -> does NOT count; sibling prefix (/proj vs /proj-similar) -> does NOT count.
  printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"project","projectPath":"%s","version":"0.6.0"}]}}\n' "$t/proj" >"$t/home/.claude/plugins/installed_plugins.json"
  if (cd "$t/proj-other" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori); then
    fail "$bname: project-scoped to $t/proj counted in $t/proj-other"
  fi
  if (cd "$t/proj-similar" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori); then
    fail "$bname: project-scoped to $t/proj counted in sibling $t/proj-similar"
  fi

  # Project-scoped to THIS project (cwd, trailing slash, symlink, CLAUDE_PROJECT_DIR) -> counts.
  (cd "$t/proj" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori) || fail "$bname: project scope failed for cwd"
  (cd "$t/proj-link" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori) || fail "$bname: project scope failed for symlink cwd"
  (cd "$t/proj-other" && env -i HOME="$t/home" PATH="$test_path" CLAUDE_PROJECT_DIR="$t/proj/" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori) || fail "$bname: project scope failed for CLAUDE_PROJECT_DIR with trailing slash"

  # Parent directory of current project -> counts.
  printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"project","projectPath":"%s/","version":"0.6.0"}]}}\n' "$t/proj-sub" >"$t/home/.claude/plugins/installed_plugins.json"
  (cd "$t/proj-sub/nested" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori) || fail "$bname: parent projectPath did not count"

  # Local scope for this project -> counts; elsewhere -> does not count.
  printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"local","projectPath":"%s","version":"0.6.0"}]}}\n' "$t/proj" >"$t/home/.claude/plugins/installed_plugins.json"
  (cd "$t/proj" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori) || fail "$bname: local scope for this project did not count"
  if (cd "$t/proj-other" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori); then
    fail "$bname: local scope for $t/proj counted in $t/proj-other"
  fi

  # Legacy entry without scope field -> counts as user.
  printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"version":"0.5.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
  (cd "$t/proj-other" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori) || fail "$bname: legacy no-scope entry did not count"

  # Disabled plugin in ~/.claude/settings.json -> does NOT count.
  printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
  printf '{"enabledPlugins":{"tilori@tilori-claude":false}}\n' >"$t/home/.claude/settings.json"
  if (cd "$t/proj" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori); then
    fail "$bname: disabled in user settings.json still counted"
  fi

  # Re-enabled in project .claude/settings.local.json (later file wins) -> counts.
  mkdir -p "$t/proj/.claude"
  printf '{"enabledPlugins":{"tilori@tilori-claude":true}}\n' >"$t/proj/.claude/settings.local.json"
  (cd "$t/proj" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori) || fail "$bname: settings.local.json re-enable did not win"

  # Disabled in project .claude/settings.json when user settings absent -> does NOT count.
  rm -f "$t/home/.claude/settings.json" "$t/proj/.claude/settings.local.json"
  printf '{"enabledPlugins":{"tilori@tilori-claude":false}}\n' >"$t/proj/.claude/settings.json"
  if (cd "$t/proj" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori); then
    fail "$bname: disabled in project settings.json still counted"
  fi

  # Bad JSON in settings.local.json is tolerated (prior settings remain in effect).
  printf '{not valid json\n' >"$t/proj/.claude/settings.local.json"
  if (cd "$t/proj" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori); then
    fail "$bname: bad JSON in settings.local.json cleared project disable"
  fi
  rm -rf "$t/proj/.claude" "$t/home/.claude/settings.json"

  # Escaped quote in settings.json before enabledPlugins -> disabled plugin still does NOT count.
  printf '{"version":2,"plugins":{"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
  printf '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"echo \\"}\\""}]}]},"enabledPlugins":{"tilori@tilori-claude":false}}\n' >"$t/home/.claude/settings.json"
  if (cd "$t/proj" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori); then
    fail "$bname: escaped quote before enabledPlugins in settings.json bypassed disable"
  fi
  rm -f "$t/home/.claude/settings.json"

  # Escaped quote in installed_plugins.json key -> does not break lookup of following keys.
  printf '{"version":2,"plugins":{"other\\"}\\"":[{"scope":"user","version":"0.6.0"}],"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
  (cd "$t/proj" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori) || fail "$bname: escaped quote in installed_plugins.json key broke lookup"

  # Non-ASCII projectPath written with \uXXXX escapes matches the project dir.
  python3 - "$t/home/.claude/plugins/installed_plugins.json" "$proj_unicode" <<'PY'
import json, sys
out_path, proj_u = sys.argv[1], sys.argv[2]
data = {"version": 2, "plugins": {"tilori@tilori-claude": [{"scope": "project", "projectPath": proj_u, "version": "0.6.0"}]}}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=True)
PY
  grep -q '\\u00e9' "$t/home/.claude/plugins/installed_plugins.json" || fail "$bname: test setup did not write \\u00e9 escape"
  (cd "$proj_unicode" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori) || fail "$bname: \\uXXXX projectPath did not match project dir"
  if (cd "$t/proj-other" && env -i HOME="$t/home" PATH="$test_path" /bin/sh "$t/test-installed.sh" "$inst_sh" tilori); then
    fail "$bname: \\uXXXX projectPath matched unrelated dir"
  fi
done

# 7c. Disabled tilori in settings.json: market runs policy and Stop hook.
printf '{"version":2,"plugins":{"market@tilori-claude":[{"scope":"user","version":"0.6.0"}],"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
printf '{"enabledPlugins":{"tilori@tilori-claude":false}}\n' >"$t/home/.claude/settings.json"
out_m=$(run_ss market)
[ -n "$out_m" ] || fail "market skipped policy when tilori was disabled"
out_sc=$(run_sc market hook)
[ "$out_sc" = '{"decision":"block","reason":"r"}' ] || fail "market skipped Stop hook when tilori was disabled: $out_sc"
rm -f "$t/home/.claude/settings.json"

# 7d. With python3 and node hidden, plugins_installed answers "not installed" for
#     everything, and callers (session-start, stop-check, monitor) still run.
printf '{"version":2,"plugins":{"universal-market@tilori-claude":[{"scope":"user","version":"0.5.0"}],"tilori@tilori-claude":[{"scope":"user","version":"0.6.0"}],"market@tilori-claude":[{"scope":"user","version":"0.6.0"}]}}\n' >"$t/home/.claude/plugins/installed_plugins.json"
for target in tilori market universal-market; do
  if (cd "$t/proj" && env -i HOME="$t/home" PATH=/usr/bin:/bin /bin/sh "$t/test-installed.sh" "$t/installed-none.sh" "$target"); then
    fail "installed-none: reported $target installed when python3 and node were hidden"
  fi
done

for p in tilori market; do
  nort="$t/no-rt-$p"
  mkdir -p "$nort/.claude-plugin" "$nort/commands" "$nort/scripts"
  cp "$repo/plugins/$p/.claude-plugin/plugin.json" "$nort/.claude-plugin/"
  cp "$repo/plugins/$p/.mcp.json" "$nort/"
  cp "$repo/plugins/$p/commands/"*.md "$nort/commands/"
  cp "$repo/plugins/$p/scripts/"*.sh "$nort/scripts/"
  for sf in "$nort/scripts/"*.sh; do
    sed 's|/usr/bin/python3|/nonexistent/python3|g' "$sf" >"$sf.tmp" && mv "$sf.tmp" "$sf"
  done
  cp "$t/installed-none.sh" "$nort/scripts/installed.sh"
  chmod +x "$nort/scripts/"*.sh

  rm -f "$ss_log" "$sc_log"
  out_ss_nort=$(cd "$t/proj" && env -i HOME="$t/home" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$ss_stub" "$nort/scripts/session-start.sh")
  [ -n "$out_ss_nort" ] || fail "no-rt $p session-start skipped policy"
  out_sc_nort=$(printf '{"stop_hook_active":false}' | (cd "$t/proj" && env -i HOME="$t/home" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$sc_stub" "$nort/scripts/stop-check.sh" hook))
  [ "$out_sc_nort" = '{"decision":"block","reason":"r"}' ] || fail "no-rt $p stop-check skipped Stop hook: $out_sc_nort"

  mon_stub="$t/tilori-agent-mon-nort"
  cat >"$mon_stub" <<'SH'
#!/bin/sh
printf 'args=%s\n' "$*"
SH
  chmod +x "$mon_stub"
  out_mon_nort=$(cd "$t/proj" && env -i HOME="$t/home" XDG_RUNTIME_DIR="$t/xdg" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$mon_stub" "$nort/scripts/monitor.sh") \
    || fail "no-rt $p monitor failed"
  [ "$out_mon_nort" = "args=watch --notify-lines --product $p" ] || fail "no-rt $p monitor output: $out_mon_nort"
done

# 8. Command rewrite: never names a command the plugin lacks; unknown commands
#    become a neutral phrase (including prefix collisions like :configure),
#    tested for both python3 and sed fallback, plus real vendored policy --hook.
cat >"$stub" <<'SH'
#!/bin/sh
if [ "$1" = policy ] && [ "$2" = --hook ]; then
  cat <<'JSON'
{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"Run /universal-market:config or /universal-market:setup; never /universal-market:configure or /universal-market:nonexistent or /universal-market:."}}
JSON
  exit 0
fi
exit 1
SH
chmod +x "$stub"
rm -f "$t/home/.claude/plugins/installed_plugins.json"

for p in tilori market; do
  out=$(cd "$t/proj" && env -i HOME="$t/home" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$stub" "$repo/plugins/$p/scripts/session-start.sh")
  printf '%s' "$out" | python3 -c '
import json, os, re, sys
p, repo = sys.argv[1], sys.argv[2]
d = json.load(sys.stdin)
ac = d["hookSpecificOutput"]["additionalContext"]
assert f"/{p}:config" in ac and f"/{p}:setup" in ac, ac
assert f"/{p}:configure" not in ac and f"/{p}:nonexistent" not in ac, ac
assert "universal-market" not in ac, ac
cmds_dir = os.path.join(repo, "plugins", p, "commands")
for m in re.finditer(r"/(tilori|market):([A-Za-z0-9_-]+)", ac):
    assert os.path.isfile(os.path.join(repo, "plugins", m.group(1), "commands", m.group(2) + ".md")), m.group(0)
' "$p" "$repo" || fail "command rewrite (python3) failed for $p: $out"
done

# Exercise the sed fallback path (without /usr/bin/python3).
mkdir -p "$t/sedplug/tilori/.claude-plugin" "$t/sedplug/tilori/commands" "$t/sedplug/tilori/scripts"
cp "$repo/plugins/tilori/.claude-plugin/plugin.json" "$t/sedplug/tilori/.claude-plugin/"
cp "$repo/plugins/tilori/commands/"*.md "$t/sedplug/tilori/commands/"
cp "$repo/plugins/tilori/scripts/"*.sh "$t/sedplug/tilori/scripts/"
sed 's|/usr/bin/python3|/nonexistent/python3|g' "$repo/plugins/tilori/scripts/session-start.sh" >"$t/sedplug/tilori/scripts/session-start.sh"
chmod +x "$t/sedplug/tilori/scripts/"*.sh
out_sed=$(cd "$t/proj" && env -i HOME="$t/home" PATH=/usr/bin:/bin TILORI_AGENT_BIN="$stub" "$t/sedplug/tilori/scripts/session-start.sh")
printf '%s' "$out_sed" | python3 -c '
import json, os, re, sys
repo = sys.argv[1]
d = json.load(sys.stdin)
ac = d["hookSpecificOutput"]["additionalContext"]
assert "/tilori:config" in ac and "/tilori:setup" in ac, ac
assert "/tilori:configure" not in ac and "/tilori:nonexistent" not in ac, ac
assert "universal-market" not in ac, ac
for m in re.finditer(r"/(tilori|market):([A-Za-z0-9_-]+)", ac):
    assert os.path.isfile(os.path.join(repo, "plugins", m.group(1), "commands", m.group(2) + ".md")), m.group(0)
' "$repo" || fail "command rewrite (sed fallback) failed: $out_sed"

# Real vendored policy --hook output via run-agent.sh with a temp HOME.
real_home="$t/real-home"
mkdir -p "$real_home/.config/tilori" "$real_home/.claude"
chmod 700 "$real_home" "$real_home/.config" "$real_home/.config/tilori" "$real_home/.claude"
cat >"$real_home/.config/tilori/config.json" <<'JSON'
{
  "default_agent": "wren",
  "url": "https://tilori.ai/mcp/tilori/v1",
  "trust_server": { "origin": "https://tilori.ai" }
}
JSON
chmod 600 "$real_home/.config/tilori/config.json"
printf '{"permissions":{"deny":["mcp__plugin_universal-market_market__propose_contract"]}}\n' >"$real_home/.claude/settings.json"

bunbin=$(command -v bun 2>/dev/null || echo "$HOME/.bun/bin/bun")
if [ -x "$bunbin" ] || [ -n "$nodebin" ]; then
  rt_dir=$(dirname "${nodebin:-$bunbin}")
  for p in tilori market; do
    # Confirm raw vendored policy --hook runs and triggers /universal-market:config.
    raw_pol=$(cd / && env -i HOME="$real_home" PATH="$rt_dir:/usr/bin:/bin" "$repo/plugins/$p/scripts/run-agent.sh" policy --hook) \
      || fail "real vendored run-agent policy --hook failed for $p"
    case "$raw_pol" in *"/universal-market:config"*) ;; *) fail "real vendored policy --hook did not emit /universal-market:config: $raw_pol" ;; esac

    out_real=$(cd "$t/proj" && env -i HOME="$real_home" PATH="$rt_dir:/usr/bin:/bin" "$repo/plugins/$p/scripts/session-start.sh") \
      || fail "real vendored session-start failed for $p"
    printf '%s' "$out_real" | python3 -c '
import json, os, re, sys
p, repo = sys.argv[1], sys.argv[2]
d = json.load(sys.stdin)
texts = [d.get("systemMessage", ""), (d.get("hookSpecificOutput") or {}).get("additionalContext", "")]
combined = "\n".join(t for t in texts if isinstance(t, str))
assert f"/{p}:config" in combined, combined
assert "/universal-market:" not in combined, combined
for m in re.finditer(r"/(tilori|market):([A-Za-z0-9_-]+)", combined):
    cmd_file = os.path.join(repo, "plugins", m.group(1), "commands", m.group(2) + ".md")
    assert os.path.isfile(cmd_file), f"missing command file {cmd_file} for {m.group(0)}"
' "$p" "$repo" || fail "real vendored policy check failed for $p: $out_real"
  done
fi

# 9. Marketplace lists universal-market, tilori, and market cleanly.
python3 - "$repo" <<'PY' || fail "marketplace.json mismatch"
import json, os, sys
repo = sys.argv[1]
mkt = json.load(open(os.path.join(repo, ".claude-plugin/marketplace.json")))
names = [p["name"] for p in mkt["plugins"]]
assert names == ["universal-market", "tilori", "market"], names
for p in mkt["plugins"]:
    assert p["source"] == f"./plugins/{p['name']}", p
    assert os.path.isdir(os.path.join(repo, p["source"].lstrip("./"))), p
    assert isinstance(p.get("description"), str) and p["description"], p
PY

echo "split-plugins: ok"
