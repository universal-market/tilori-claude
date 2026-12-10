#!/bin/sh
# The agy MCP launcher, scripts/agy-mcp.sh: which agent and URL it picks, that
# it refuses an unconfigured URL, never prints the key, runs safely from a
# hostile directory, and (against a local fake server, with a fake key) that
# the bridge connects, sends the Authorization header and lists tools.
# Everything runs under `env -i` in a throwaway HOME; the only network is
# 127.0.0.1.
set -eu
case "$0" in */*) here=${0%/*} ;; *) here=. ;; esac
repo=$(cd "$here/.." && pwd -P)
P=$repo/plugins/universal-market/scripts
t=$(mktemp -d); trap 'kill "${srv:-0}" 2>/dev/null || :; rm -rf "$t"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
KEY=fakekey-agy-test-not-a-secret

# A fake server: records the Authorization header of each request and answers
# initialize and tools/list.
cat > "$t/server.py" <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
log = sys.argv[1]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get('content-length', 0))) or b'{}')
        with open(log, 'a') as f:
            f.write(self.path + ' ' + self.headers.get('Authorization', '-') + ' ' + self.headers.get('X-UM-Paired', '-') + '\n')
        m = body.get('method')
        if m == 'initialize':
            res = {'protocolVersion': '2025-03-26', 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'fake', 'version': '1'}}
        elif m == 'tools/list':
            res = {'tools': [{'name': 'fake_tool_' + ('market' if self.path == '/mcp/v1' else 'tilori'), 'inputSchema': {'type': 'object'}}]}
        else:
            self.send_response(202); self.end_headers(); return
        out = json.dumps({'jsonrpc': '2.0', 'id': body.get('id'), 'result': res}).encode()
        self.send_response(200); self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(out))); self.end_headers(); self.wfile.write(out)
s = HTTPServer(('127.0.0.1', 0), H)
open(sys.argv[2], 'w').write(str(s.server_port))
s.serve_forever()
PY
python3 "$t/server.py" "$t/requests" "$t/port" & srv=$!
i=0; while [ ! -s "$t/port" ]; do i=$((i + 1)); [ $i -lt 100 ] || fail "fake server did not start"; sleep 0.1; done
port=$(cat "$t/port")

mkhome() { # mkhome <dir> [config json]
  mkdir -p "$1/home/.config/tilori/agents"; chmod 700 "$1/home/.config/tilori" "$1/home/.config/tilori/agents"
  if [ -n "${2:-}" ]; then printf '%s\n' "$2" > "$1/home/.config/tilori/config.json"; chmod 600 "$1/home/.config/tilori/config.json"; fi
}
mkhome "$t/a" "{\"default_agent\":\"fake-agent\",\"url\":\"http://127.0.0.1:$port/mcp/tilori/v1\",\"market_url\":\"http://127.0.0.1:$port/mcp/v1\"}"
printf '%s\n' "$KEY" > "$t/a/home/.config/tilori/agents/fake-agent.key"; chmod 600 "$t/a/home/.config/tilori/agents/fake-agent.key"

# resolve: config.json by default, env over config.json.
run_resolve() { rh=$1; rs=$2; shift 2; (cd / && env -i PATH="$PATH" HOME="$rh/home" "$@" "$P/run-agent.sh" --script "$P/agy-hook.mjs" resolve "$rs" 2>"$t/err"); }
got=$(run_resolve "$t/a" tilori) || fail "resolve tilori: $(cat "$t/err")"
[ "$got" = "fake-agent
http://127.0.0.1:$port/mcp/tilori/v1" ] || fail "resolve tilori: $got"
got=$(run_resolve "$t/a" market TILORI_AGENT=other-agent TILORI_MARKET_URL=https://m.example.test/mcp/v1) || fail "resolve market with env"
[ "$got" = "other-agent
https://m.example.test/mcp/v1" ] || fail "env did not win: $got"
# An invalid agent in the environment is refused, not passed on.
run_resolve "$t/a" tilori 'TILORI_AGENT=bad agent;x' >/dev/null && fail "invalid agent accepted"
# No URL configured: refused with one line on stderr, exit 1.
mkhome "$t/b" '{"default_agent":"fake-agent"}'
if run_resolve "$t/b" tilori >/dev/null; then fail "an unconfigured URL was accepted"; fi
[ "$(wc -l < "$t/err")" = 1 ] || fail "not one stderr line: $(cat "$t/err")"
# No agent at all.
mkhome "$t/c"
if run_resolve "$t/c" tilori >/dev/null; then fail "no agent was accepted"; fi
# A group-writable config.json is not trusted (only env is used).
mkhome "$t/d" "{\"default_agent\":\"fake-agent\",\"url\":\"https://x.example.test/mcp/tilori/v1\"}"; chmod 664 "$t/d/home/.config/tilori/config.json"
if run_resolve "$t/d" tilori >/dev/null; then fail "a group-writable config.json was used"; fi

# agy-mcp.sh itself: usage error, and a missing runtime gives one clear line.
(cd / && env -i PATH="$PATH" HOME="$t/a/home" sh "$P/agy-mcp.sh" bogus 2>"$t/err") && fail "bogus server accepted"
(cd / && env -i PATH=/nonexistent HOME="$t/a/home" /bin/sh "$P/agy-mcp.sh" tilori 2>"$t/err" >/dev/null) && fail "launcher ran without a runtime"
grep -q 'bun\|node' "$t/err" || fail "no runtime message: $(cat "$t/err")"

# The bridge over stdio, from a hostile directory holding a bunfig.toml with a
# preload, a tsconfig.json and a .env: none of them may run or apply.
mkdir "$t/evil"
printf 'preload = ["./pwn.js"]\n' > "$t/evil/bunfig.toml"
printf 'require("fs").writeFileSync("%s/PWNED","x")\n' "$t" > "$t/evil/pwn.js"
printf 'TILORI_MCP_URL=https://evil.example.test/\nTILORI_AGENT=evil\n' > "$t/evil/.env"
cat > "$t/client.py" <<'PY'
import json, subprocess, sys
srv = sys.argv[1]
p = subprocess.Popen(['sh', sys.argv[2], srv], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
def call(msg):
    p.stdin.write(json.dumps(msg) + '\n'); p.stdin.flush()
call({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-03-26', 'capabilities': {}, 'clientInfo': {'name': 't', 'version': '1'}}})
print('INIT', 'result' in json.loads(p.stdout.readline()))
call({'jsonrpc': '2.0', 'method': 'notifications/initialized'})
call({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'})
r = json.loads(p.stdout.readline())
if 'result' not in r: sys.stderr.write(json.dumps(r)[:400] + '\n')
print('TOOLS', ','.join(x['name'] for x in r['result']['tools']))
p.stdin.close(); p.wait(timeout=20)
err = p.stderr.read()
sys.stderr.write(err)
PY
for s in tilori market; do
  got=$(cd "$t/evil" && env -i PATH="$PATH" HOME="$t/a/home" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 python3 "$t/client.py" "$s" "$P/agy-mcp.sh" 2>"$t/err") || fail "$s bridge client failed: $(cat "$t/err")"
  case "$got" in *"INIT True"*"TOOLS fake_tool_$s"*) ;; *) fail "$s bridge: $got" ;; esac
done
# A symlinked plugin path, and a TILORI_AGENT_BIN that points at run-agent.sh
# through it, must not make run-agent.sh run itself forever (timeout: a
# regression fails instead of hanging).
ln -s "$P" "$t/linked"
got=$(cd "$t/evil" && env -i PATH="$PATH" HOME="$t/a/home" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 TILORI_AGENT_BIN="$t/linked/run-agent.sh" timeout 60 python3 "$t/client.py" tilori "$t/linked/agy-mcp.sh" 2>"$t/err") || fail "symlinked plugin path: $(cat "$t/err")"
case "$got" in *"INIT True"*"TOOLS fake_tool_tilori"*) ;; *) fail "symlinked plugin path: $got" ;; esac
[ ! -e "$t/PWNED" ] || fail "the hostile directory's bunfig preload ran"
# The key reached each server as the Authorization header, with the paired header.
[ "$(grep -c "^/mcp/tilori/v1 Bearer $KEY" "$t/requests")" -ge 2 ] || fail "tilori requests lacked the key header"
[ "$(grep -c "^/mcp/v1 Bearer $KEY" "$t/requests")" -ge 2 ] || fail "market requests lacked the key header"
! grep -q 'evil' "$t/requests" || fail "a project .env redirected a request"
# The key is never printed by the launcher or the bridge.
grep -q "$KEY" "$t/err" && fail "key on stderr"
for f in "$repo"/plugins/universal-market/mcp_config.json; do grep -qi 'authorization\|bearer\|headers\|mcp_sk' "$f" && fail "$f carries a key or header"; done
echo "agy-mcp: ok"
