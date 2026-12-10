#!/bin/sh
# The Antigravity CLI (agy) side of the plugin: both manifests agree on name
# and version, the agy JSON files parse, every path they reference exists,
# mcp_config.json holds no key and no header, and `agy plugin validate --json`
# reports nothing except about the Claude-only files. agy cannot be installed
# in CI from a pinned, checksummed source (it needs a signed-in install), so
# without it the validate step prints a WARNING and is skipped.
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
P=$repo/plugins/universal-market
fail() { echo "FAIL: $*" >&2; exit 1; }

for f in .claude-plugin/plugin.json .antigravity-plugin/plugin.json mcp_config.json hooks.json; do
  [ -f "$P/$f" ] || fail "$f is missing"
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$P/$f" || fail "$f is not JSON"
done

# Name and version match (tools/release.sh bumps both).
field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2"; }
for k in name version; do
  a=$(field "$P/.claude-plugin/plugin.json" $k); b=$(field "$P/.antigravity-plugin/plugin.json" $k)
  [ "$a" = "$b" ] || fail "$k differs: claude '$a', agy '$b'"
done

# Every referenced path exists: manifest skills, MCP script arguments, hook
# commands (relative to the plugin root) and the files the skills point at.
python3 - "$P" <<'PY' || fail "a referenced path is missing"
import json, os, re, sys
P = sys.argv[1]
def need(rel, what):
    path = os.path.normpath(os.path.join(P, rel))
    if not path.startswith(P + os.sep) or not os.path.exists(path):
        sys.exit(f"{what}: {rel} does not exist")
m = json.load(open(f"{P}/.antigravity-plugin/plugin.json"))
for s in m.get("skills", []):
    need(s, "manifest skills")
    for d in sorted(os.listdir(os.path.join(P, s))):
        need(f"{s}/{d}/SKILL.md", "skill")
        text = open(os.path.join(P, s, d, "SKILL.md")).read()
        if "disable-model-invocation: true" not in text:
            sys.exit(f"{s}/{d}: not disable-model-invocation")
for k, v in json.load(open(f"{P}/mcp_config.json"))["mcpServers"].items():
    if v.get("command") != "sh":
        sys.exit(f"mcp server {k}: command is not sh")
    for a in v.get("args", []):
        if a.startswith("${PLUGIN_ROOT}/"):
            need(a[len("${PLUGIN_ROOT}/"):], f"mcp server {k}")
def commands(node):
    if isinstance(node, dict):
        if "command" in node:
            yield node["command"]
        for x in node.values():
            yield from commands(x)
    elif isinstance(node, list):
        for x in node:
            yield from commands(x)
hooks = json.load(open(f"{P}/hooks.json"))
n = 0
for c in commands(hooks):
    n += 1
    for tok in c.split():
        if tok.startswith("./"):
            need(tok, "hook command")
if not n:
    sys.exit("hooks.json has no commands")
for name in ("setup", "config"):
    need(f"commands/{name}.md", "skill target")
    need(f"agy-skills/universal-market-{name}/SKILL.md", "skill")
PY

# mcp_config.json must carry no key and no header.
if grep -Eqi 'authorization|bearer|headers|mcp_sk|api[_-]?key|token' "$P/mcp_config.json"; then
  fail "mcp_config.json mentions a key or header"
fi
python3 - "$P/mcp_config.json" <<'PY' || fail "mcp_config.json has a field besides command and args"
import json, sys
for k, v in json.load(open(sys.argv[1]))["mcpServers"].items():
    extra = set(v) - {"command", "args"}
    if extra:
        sys.exit(f"{k}: {sorted(extra)}")
PY

# agy loads only the first 24000 bytes of a skill's body, so every skill must
# fit (checked here too because CI has no agy), and the files a skill links to
# must exist.
python3 - "$P" <<'PY' || fail "a skill is too long for agy or links to a missing file"
import glob, os, re, sys
for path in sorted(glob.glob(f"{sys.argv[1]}/skills/*/SKILL.md") + glob.glob(f"{sys.argv[1]}/agy-skills/*/SKILL.md")):
    text = open(path, encoding="utf-8").read()
    size = len(text.split("---\n", 2)[2].encode())
    if size > 24000:
        sys.exit(f"{path}: the body is {size} bytes; agy loads 24000")
    for link in re.findall(r"\]\(([^)#:]+)\)", text):
        if not os.path.isfile(os.path.join(os.path.dirname(path), link)):
            sys.exit(f"{path}: {link} does not exist")
PY

# agy plugin validate: only the Claude-only files may have findings.
if command -v agy >/dev/null 2>&1; then
  h=$(mktemp -d); trap 'rm -rf "$h"' EXIT
  env -i PATH="$PATH" HOME="$h" agy plugin validate --json "$P" > "$h/out.json" 2> "$h/err" || fail "agy plugin validate failed: $(head -c 300 "$h/err")"
  python3 - "$h/out.json" <<'PY' || fail "agy plugin validate reported a finding"
import json, sys
d = json.load(open(sys.argv[1]))
CLAUDE_ONLY = {".mcp.json", "commands", "hooks/hooks.json"}
bad = []
for f in d.get("findings", []):
    if f["severity"] == "note":
        continue
    if f["file"] in CLAUDE_ONLY and f["severity"] == "warning" and f["message"].startswith("never loaded"):
        continue
    bad.append(f"{f['severity']} {f['file']}: {f['message']}")
c = d.get("components", {})
if c.get("mcpServers") != 2 or c.get("hooks") != 1:
    bad.append(f"components: {c}")
if bad:
    sys.exit("\n".join(bad))
PY
else
  {
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "!! WARNING: agy is not installed: \`agy plugin validate\` was SKIPPED."
    echo "!! Run tests/agy-plugin.sh where agy is installed."
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
  } >&2
fi
echo "agy-plugin: ok"
