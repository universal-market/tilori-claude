#!/usr/bin/env bash
# Protocol and key-safety tests for scripts/mcp-bridge.mjs, moved with it from
# agent-team-kit (tests/agy-lead-test.sh at b8ca6ab). Each runs the bridge against
# a fake server on 127.0.0.1 with a stub tilori-agent and fake keys; no real
# network and no real ~/.config/tilori. tests/agy-mcp.sh covers the launcher.
#   bash tests/agy-bridge.sh        BRIDGE=<path> tests another copy
set -u

unset TMUX TMUX_PANE TILORI_INTERNAL_KEY TILORI_AGENT TILORI_MCP_URL TILORI_MARKET_URL \
      TILORI_AGENT_BIN MCP_BRIDGE_ALLOW_HTTP_LOCALHOST \
      MCP_BRIDGE_TIMEOUT_MS MCP_BRIDGE_DEBUG_FILE NODE_TLS_REJECT_UNAUTHORIZED TILORI_HOME

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
BRIDGE=${BRIDGE:-$REPO_ROOT/plugins/universal-market/scripts/mcp-bridge.mjs}

T=$(mktemp -d) || { echo "failed to create temp dir" >&2; exit 2; }
trap 'rm -rf "$T"' EXIT

PASS=0
FAIL=0
SECRETS_LOG="$T/all-bridge-output.log"
: > "$SECRETS_LOG"

pass() {
  PASS=$((PASS + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s -- %s\n' "$1" "$2" >&2
}

assert_eq() {
  local name=$1 expected=$2 actual=$3
  if [ "$expected" = "$actual" ]; then
    return 0
  fi
  fail "$name" "expected '$expected', got '$actual'"
  return 1
}

# 1. Invalid CLI mode / args -> exit 2
test_invalid_mode() {
  local name="bridge invalid mode"
  local rc=0 err=""
  err=$(TILORI_AGENT=keel TILORI_MCP_URL=https://tilori.example/mcp TILORI_MARKET_URL=https://market.example/mcp node "$BRIDGE" foo </dev/null 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -ne 2 ]; then fail "$name" "expected exit 2 for 'foo', got $rc"; return; fi
  case "$err" in "mcp-bridge: usage:"*) ;; *) fail "$name" "expected usage error, got: $err"; return ;; esac

  rc=0
  TILORI_AGENT=keel TILORI_MCP_URL=https://tilori.example/mcp TILORI_MARKET_URL=https://market.example/mcp node "$BRIDGE" </dev/null >/dev/null 2>&1 || rc=$?
  if [ "$rc" -ne 2 ]; then fail "$name" "expected exit 2 for no args, got $rc"; return; fi
  pass "$name"
}

# 2. Missing or invalid TILORI_AGENT -> exit 2
test_invalid_agent() {
  local name="bridge missing or invalid TILORI_AGENT"
  local bad rc err
  # Missing
  rc=0
  err=$(TILORI_MCP_URL=https://tilori.example/mcp node "$BRIDGE" tilori </dev/null 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -ne 2 ]; then fail "$name" "missing agent gave exit $rc"; return; fi
  case "$err" in mcp-bridge:*) ;; *) fail "$name" "stderr missing prefix: $err"; return ;; esac

  for bad in "" "Lead" "-lead" "lead-" "lead.1" "lead_1" "aaaaaaaaaaaaaaaaaaaaaaaaa"; do
    rc=0
    TILORI_AGENT="$bad" TILORI_MCP_URL=https://tilori.example/mcp node "$BRIDGE" tilori </dev/null >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 2 ]; then fail "$name" "bad agent '$bad' gave exit $rc"; return; fi
  done
  pass "$name"
}

# 3. Bad URLs refused -> exit 2
test_bad_url() {
  local name="bridge refuses bad URLs"
  local bad rc err
  # Missing URL (tilori and market)
  rc=0
  err=$(TILORI_AGENT=keel node "$BRIDGE" tilori </dev/null 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -ne 2 ]; then fail "$name" "missing TILORI_MCP_URL gave exit $rc"; return; fi
  assert_eq "$name (missing TILORI_MCP_URL)" "mcp-bridge: missing or invalid TILORI_MCP_URL" "$err" || return

  rc=0
  err=$(TILORI_AGENT=keel node "$BRIDGE" market </dev/null 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -ne 2 ]; then fail "$name" "missing TILORI_MARKET_URL gave exit $rc"; return; fi
  assert_eq "$name (missing TILORI_MARKET_URL)" "mcp-bridge: missing or invalid TILORI_MARKET_URL" "$err" || return

  for bad in \
    "http://tilori.example/mcp" \
    "http://127.0.0.1:8080/mcp" \
    "https://user:pass@tilori.example/mcp" \
    "https://@tilori.example/mcp" \
    "https://tilori.example/mcp?a=1" \
    "https://tilori.example/mcp?" \
    "https://tilori.example/mcp#frag" \
    "ftp://tilori.example/mcp" \
    "not-a-url"
  do
    rc=0
    TILORI_AGENT=keel TILORI_MCP_URL="$bad" node "$BRIDGE" tilori </dev/null >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 2 ]; then fail "$name" "bad URL '$bad' gave exit $rc"; return; fi
  done
  pass "$name"
}

# 3b. Refuses to start when NODE_TLS_REJECT_UNAUTHORIZED=0
test_tls_refusal() {
  local name="bridge refuses NODE_TLS_REJECT_UNAUTHORIZED=0"
  local rc=0 err=""
  err=$(NODE_TLS_REJECT_UNAUTHORIZED=0 TILORI_AGENT=keel TILORI_MCP_URL=https://tilori.example/mcp \
    node "$BRIDGE" tilori </dev/null 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -ne 2 ]; then fail "$name" "expected exit 2, got $rc"; return; fi
  assert_eq "$name" "mcp-bridge: refusing to start with NODE_TLS_REJECT_UNAUTHORIZED=0" "$err" || return
  pass "$name"
}

# Create a reusable fake MCP HTTP server script for bridge tests
FAKE_SERVER_JS="$T/fake-mcp-server.mjs"
cat > "$FAKE_SERVER_JS" <<'EOF'
import http from 'node:http';
import fs from 'node:fs';

const mode = process.argv[2];
const portFile = process.argv[3];
const logFile = process.argv[4];
let reqCount = 0;

function appendLog(obj) {
  fs.appendFileSync(logFile, JSON.stringify(obj) + '\n');
}

const server = http.createServer((req, res) => {
  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('end', () => {
    const bodyText = Buffer.concat(chunks).toString('utf8');
    let msg = {};
    try { msg = JSON.parse(bodyText); } catch {}
    reqCount++;
    const arrivedNs = process.hrtime.bigint().toString();
    appendLog({
      n: reqCount,
      url: req.url || '/',
      arrivedNs,
      method: msg.method || null,
      id: Object.prototype.hasOwnProperty.call(msg, 'id') ? msg.id : null,
      auth: req.headers['authorization'] || null,
      accept: req.headers['accept'] || null,
      session: req.headers['mcp-session-id'] || null,
      paired: req.headers['x-um-paired'] || null,
      protocolVersion: req.headers['mcp-protocol-version'] || null,
      hasProtocolVersionHeader: Object.prototype.hasOwnProperty.call(req.headers, 'mcp-protocol-version'),
      mcpMethod: req.headers['mcp-method'] ?? null,
      hasMcpMethodHeader: Object.prototype.hasOwnProperty.call(req.headers, 'mcp-method'),
      mcpName: req.headers['mcp-name'] ?? null,
      hasMcpNameHeader: Object.prototype.hasOwnProperty.call(req.headers, 'mcp-name'),
    });

    if (mode === 'roundtrip') {
      if (req.headers['authorization'] !== 'Bearer FAKE_SECRET_KEY_12345') {
        res.writeHead(401, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: 'unauthorized' }));
        return;
      }
      if (msg.method === 'initialize') {
        res.writeHead(200, {
          'Content-Type': 'application/json',
          'Mcp-Session-Id': 'sess-abc-1',
        });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: '2025-03-26' } }));
        return;
      }
      if (msg.method === 'notifications/initialized') {
        setTimeout(() => {
          fs.writeFileSync(logFile + '.notif_done', process.hrtime.bigint().toString());
          res.writeHead(202);
          res.end();
        }, 50);
        return;
      }
      if (msg.method === 'tools/list') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { tools: [{ name: 'ping' }] } }));
        return;
      }
      if (msg.method === 'tools/call') {
        res.writeHead(200, { 'Content-Type': 'text/event-stream' });
        res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', method: 'notifications/progress', params: { step: 1 } }) + '\n\n');
        res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: true } }) + '\n\n');
        res.end();
        return;
      }
      if (msg.method === 'slow') {
        setTimeout(() => {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { slow: true } }));
        }, 800);
        return;
      }
      if (msg.method === 'fast') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { fast: true } }));
        return;
      }
    }

    if (mode === 'large250k') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { pad: 'x'.repeat(256 * 1024) } }));
      return;
    }

    if (mode === 'dup_client_id') {
      if (msg.method === 'dup_returns_two') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify([
          { jsonrpc: '2.0', id: msg.id, result: { from: 'first' } },
          { jsonrpc: '2.0', id: msg.id, result: { from: 'second' } },
        ]));
        return;
      }
      if (msg.method === 'slow_error') {
        setTimeout(() => {
          res.writeHead(500, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: 'boom' }));
        }, 80);
        return;
      }
      if (msg.method === 'wrong_id_fast') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: 2, result: { stolen: true } }));
        return;
      }
      if (msg.method === 'right_id_slow') {
        setTimeout(() => {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { own: true } }));
        }, 80);
        return;
      }
    }

    if (mode === 'nested_array') {
      if (msg.method === 'json_mixed') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify([
          [{ jsonrpc: '2.0', id: msg.id, result: { secret: 'NESTED_JSON_LEAK' } }],
          { jsonrpc: '2.0', id: msg.id, result: { ok: 'json_after_nested' } },
        ]));
        return;
      }
      if (msg.method === 'json_only_nested') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify([
          [{ jsonrpc: '2.0', id: msg.id, result: { secret: 'NESTED_JSON_ONLY_LEAK' } }],
        ]));
        return;
      }
      if (msg.method === 'sse_nested') {
        res.writeHead(200, { 'Content-Type': 'text/event-stream' });
        res.write('data: ' + JSON.stringify([[{ jsonrpc: '2.0', id: msg.id, result: { secret: 'NESTED_SSE_LEAK' } }]]) + '\n\n');
        res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: 'sse_after_nested' } }) + '\n\n');
        res.end();
        return;
      }
      if (msg.method === 'sse_multiline_nested') {
        res.writeHead(200, { 'Content-Type': 'text/event-stream' });
        res.write('data: {not_json\ndata: ' + JSON.stringify([[{ jsonrpc: '2.0', id: msg.id, result: { secret: 'NESTED_SSE_ML_LEAK' } }]]) + '\n\n');
        res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: 'sse_ml_ok' } }) + '\n\n');
        res.end();
        return;
      }
    }

    if (mode === 'init_serialize') {
      if (msg.method === 'slow_stale_session') {
        setTimeout(() => {
          fs.writeFileSync(logFile + '.slow_done', process.hrtime.bigint().toString());
          res.writeHead(200, { 'Content-Type': 'application/json', 'Mcp-Session-Id': 'sess-stale' });
          res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { slow: true } }));
        }, 120);
        return;
      }
      if (msg.method === 'initialize') {
        res.writeHead(200, { 'Content-Type': 'application/json', 'Mcp-Session-Id': 'sess-fresh' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { init: true } }));
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { sid: req.headers['mcp-session-id'] || null } }));
      return;
    }

    if (mode === 'non2xx_session') {
      if (msg.method === 'err500') {
        res.writeHead(500, { 'Content-Type': 'application/json', 'Mcp-Session-Id': 'sess-from-500' });
        res.end(JSON.stringify({ error: 'server error' }));
        return;
      }
      if (msg.method === 'err302') {
        res.writeHead(302, { Location: 'http://127.0.0.1:1/x', 'Mcp-Session-Id': 'sess-from-302' });
        res.end();
        return;
      }
      if (msg.method === 'initialize') {
        res.writeHead(200, { 'Content-Type': 'application/json', 'Mcp-Session-Id': 'sess-valid' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { init: true } }));
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { sid: req.headers['mcp-session-id'] || null } }));
      return;
    }

    if (mode === 'accepted_202') {
      res.writeHead(202);
      res.end();
      return;
    }

    if (mode === 'initstale') {
      const sid = reqCount === 1 ? 'sess-first' : 'sess-second';
      res.writeHead(200, { 'Content-Type': 'application/json', 'Mcp-Session-Id': sid });
      res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { sid } }));
      return;
    }

    if (mode === 'dup_sse_timeout') {
      res.writeHead(200, { 'Content-Type': 'text/event-stream' });
      res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: true } }) + '\n\n');
      setTimeout(() => {
        if (!res.destroyed) res.end();
      }, 20000);
      return;
    }

    if (mode === 'dup_sse_overflow') {
      res.writeHead(200, { 'Content-Type': 'text/event-stream' });
      res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: true } }) + '\n\n');
      const pad = ': ' + 'x'.repeat(1024 * 1024) + '\n\n';
      for (let i = 0; i < 9; i++) {
        if (res.destroyed) break;
        res.write(pad);
      }
      if (!res.destroyed) res.end();
      return;
    }

    if (mode === 'dup_sse_drop') {
      res.writeHead(200, { 'Content-Type': 'text/event-stream' });
      res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: true } }) + '\n\n');
      setTimeout(() => {
        req.socket.destroy();
      }, 30);
      return;
    }

    // Over-limit bodies (> 8 MiB) on each response path, for test_body_limit_paths.
    if (mode === 'big_error' || mode === 'big_202' || mode === 'big_sse_first') {
      const answer = JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: true } });
      res.on('error', () => {});
      let pad = Buffer.alloc(1024 * 1024, 'a');
      if (mode === 'big_error') {
        res.writeHead(500, { 'Content-Type': 'text/plain' });
      } else if (mode === 'big_202') {
        // A valid answer followed by whitespace: only the 8 MiB limit stops it being accepted.
        res.writeHead(202, { 'Content-Type': 'application/json' });
        res.write(answer);
        pad = Buffer.alloc(1024 * 1024, ' ');
      } else {
        // 9 MiB of SSE comments before the answer, so the limit trips before any answer.
        res.writeHead(200, { 'Content-Type': 'text/event-stream' });
        pad = Buffer.from(': ' + 'x'.repeat(1024 * 1024) + '\n\n');
      }
      for (let i = 0; i < 9; i++) {
        if (res.destroyed) break;
        res.write(pad);
      }
      if (mode === 'big_sse_first' && !res.destroyed) res.write('data: ' + answer + '\n\n');
      if (!res.destroyed) res.end();
      return;
    }

    if (mode === 'unmatched_id') {
      if (msg.method === 'sse_unmatched_then_ok') {
        res.writeHead(200, { 'Content-Type': 'text/event-stream' });
        res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', id: 999, result: { secret: 'LEAK_BODY_TEXT' } }) + '\n\n');
        res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: true } }) + '\n\n');
        res.end();
        return;
      }
      if (msg.method === 'json_unmatched_only') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: 998, result: { secret: 'LEAK_BODY_TEXT' } }));
        return;
      }
      if (msg.method === 'dup_in_batch') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify([
          { jsonrpc: '2.0', id: msg.id, result: { first: true } },
          { jsonrpc: '2.0', id: msg.id, result: { second: true } },
        ]));
        return;
      }
    }

    if (mode === 'redirect') {
      if (req.url === '/redirected') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { redirected: true } }));
        return;
      }
      const addr = server.address();
      res.writeHead(302, { Location: `http://127.0.0.1:${addr.port}/redirected` });
      res.end();
      return;
    }

    if (mode === 'emptybatch') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end('[]');
      return;
    }

    if (mode === 'session404') {
      if (msg.method === 'initialize') {
        const sid = reqCount === 1 ? 'sess-old' : 'sess-new';
        res.writeHead(200, { 'Content-Type': 'application/json', 'Mcp-Session-Id': sid });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { sid } }));
        return;
      }
      if (req.headers['mcp-session-id'] === 'sess-old') {
        res.writeHead(404, { 'Content-Type': 'application/json', 'Mcp-Session-Id': 'sess-ignore-me' });
        res.end(JSON.stringify({ error: 'session not found' }));
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: true, sid: req.headers['mcp-session-id'] || null } }));
      return;
    }

    if (mode === '401once') {
      if (req.headers['authorization'] === 'Bearer KEY_OLD') {
        res.writeHead(401, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: 'expired' }));
        return;
      }
      if (req.headers['authorization'] === 'Bearer KEY_NEW') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { refreshed: true } }));
        return;
      }
      res.writeHead(401);
      res.end();
      return;
    }

    if (mode === '401always') {
      res.writeHead(401);
      res.end();
      return;
    }

    if (mode === 'oversize') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.write('{"jsonrpc":"2.0","id":' + JSON.stringify(msg.id) + ',"result":{"pad":"');
      const chunk = Buffer.alloc(1024 * 1024, 'a');
      for (let i = 0; i < 8; i++) res.write(chunk);
      res.write(Buffer.alloc(2048, 'b'));
      res.end('"}}');
      return;
    }

    if (mode === 'timeout') {
      setTimeout(() => {
        if (!res.destroyed) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { late: true } }));
        }
      }, 2000);
      return;
    }

    if (mode === 'debug_proto') {
      if (msg.method === 'initialize') {
        const p = msg.params || {};
        const delayMs = p.delayMs || 0;
        const sendProto = p.omitProto ? false : true;
        setTimeout(() => {
          res.writeHead(200, {
            'Content-Type': 'application/json',
            'Mcp-Session-Id': 'sess-debug-secret-id',
          });
          const result = sendProto ? { protocolVersion: p.proto || '2025-03-26' } : { capabilities: {} };
          res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result }));
        }, delayMs);
        return;
      }
      if (msg.method === 'tools/list') {
        const p = msg.params || {};
        if (p.echoCase === 'nested_auth') {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({
            authorization: { meta: { k: 'v} ] "still" \\"in_str} "' }, token: 'SEKRIT_NESTED_AUTH_TOK' },
            detail: 'z'.repeat(2500),
          }));
          return;
        }
        if (p.echoCase === 'trunc_container') {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end('{"authorization":{"meta":{"k":"v"},"token":"SEKRIT_TRUNC_TOK"');
          return;
        }
        if (p.echoCase === 'unquoted_multi') {
          res.writeHead(400, { 'Content-Type': 'text/plain' });
          res.end('"authorization": Basic c2Vrcml0LW11bHRp\nkeep=after_multi\n');
          return;
        }
        if (p.echoCase === 'unquoted_multi_json') {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end('{"authorization": Basic c2Vrcml0LW11bHRp2,"other":"ok"}');
          return;
        }
        if (p.echoCase === 'escaped_auth_plain') {
          res.writeHead(400, { 'Content-Type': 'text/plain' });
          res.end('upstream failed: \\"authorization\\": Basic c2Vrcml0LWVzY2FwZWQ=\nkeep=after_esc\n');
          return;
        }
        if (p.echoCase === 'short_token_order') {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end('{"authorization":"OTHER_SECRET_VAL","msg":"Bearer OTHER_BEARER_TOK","detail":"' + 'z'.repeat(2500) + '"}');
          return;
        }
        if (p.echoCase === 'active_json_escaped') {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({
            error: 'rejected act"tok\\esc_99 upstream',
          }));
          return;
        }
        if (p.echoCase === 'basic_scheme') {
          res.writeHead(400, { 'Content-Type': 'text/plain' });
          res.end(
            'upstream rejected\nAuthorization: Basic c2Vrcml0LWJhc2lj\n' +
            'authorization: custom-scheme SEKRIT_CUSTOM_LINE\nkeep=after_line\n' +
            'z'.repeat(2500)
          );
          return;
        }
        if (p.echoCase === 'active_literal') {
          res.writeHead(400, { 'Content-Type': 'text/plain' });
          res.end('token rejected: ACTIVE+LIT(1)[x].*$?SEKRIT near=ACTIVE+LIT(1)[x]e*$?SEKRIT in upstream\n' + 'z'.repeat(2500));
          return;
        }
        if (p.echoCase === 'bearer_quote_backslash_plain') {
          res.writeHead(400, { 'Content-Type': 'text/plain' });
          res.end('fail Bearer qtok"en\\tail_secret after_tok ' + 'z'.repeat(2500));
          return;
        }
        if (p.echoCase === 'bearer_quote_backslash_json') {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({
            error: 'fail Bearer jqtok"en\\jtail_secret',
            detail: 'z'.repeat(2500),
          }));
          return;
        }
        if (p.echoBearer) {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({
            error: 'bad_market_request Bearer sekrit-token',
            headers: { authorization: 'sekrit-auth-val' },
            detail: 'z'.repeat(2500),
          }));
          return;
        }
        res.writeHead(400, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: 'bad_market_request', detail: 'z'.repeat(2500) }));
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: true } }));
      return;
    }

    if (mode === 'stateless_proto') {
      if (msg.method === 'initialize') {
        const p = msg.params || {};
        if (p.rpcError) {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, error: { code: -32600, message: 'bad init' } }));
          return;
        }
        if (p.sseError) {
          res.writeHead(200, { 'Content-Type': 'text/event-stream' });
          res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', id: msg.id, error: { code: -32600, message: 'bad init sse' } }) + '\n\n');
          res.end();
          return;
        }
        if (p.sse) {
          const result = p.omitProto ? { capabilities: {} } : { protocolVersion: p.proto || '2025-03-26' };
          res.writeHead(200, { 'Content-Type': 'text/event-stream' });
          res.write('data: ' + JSON.stringify({ jsonrpc: '2.0', id: msg.id, result }) + '\n\n');
          res.end();
          return;
        }
        const result = p.omitProto ? { capabilities: {} } : { protocolVersion: p.proto || '2025-03-26' };
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result }));
        return;
      }
      if (!Object.prototype.hasOwnProperty.call(msg, 'id')) {
        res.writeHead(202);
        res.end();
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { method: msg.method, ok: true } }));
      return;
    }

    if (mode === 'tools_schema') {
      const p = msg.params || {};
      if (msg.method === 'tools/list') {
        if (p.mode === 'null_result') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: null }));
          return;
        }
        if (p.mode === 'malformed') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({
            jsonrpc: '2.0',
            id: msg.id,
            result: { weird: 'no-tools-array', nextCursor: 'c0' },
          }));
          return;
        }
        if (p.cursor === 'page2') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({
            jsonrpc: '2.0',
            id: msg.id,
            result: {
              tools: [
                {
                  name: 'page2_tool',
                  description: 'Page 2 tool',
                  inputSchema: { type: 'object', properties: { limit: { type: 'number' } } },
                  outputSchema: { type: 'object', properties: { result: { type: 'string' } } },
                  annotations: { readOnlyHint: true },
                },
              ],
            },
          }));
          return;
        }
        const bigSchema = {
          type: 'object',
          properties: {
            events: { type: 'array', description: 'x'.repeat(160 * 1024) },
          },
        };
        const payload = {
          jsonrpc: '2.0',
          id: msg.id,
          result: {
            tools: [
              {
                name: 'poll_events',
                description: 'Poll events',
                inputSchema: { type: 'object', properties: { since: { type: 'string' } }, required: ['since'] },
                outputSchema: bigSchema,
                annotations: { readOnlyHint: true },
              },
              {
                name: 'list_events',
                description: 'List events',
                inputSchema: { type: 'object', properties: { limit: { type: 'integer' } } },
                outputSchema: { type: 'object', properties: { pad: { type: 'string', description: 'y'.repeat(64 * 1024) } } },
                annotations: { idempotentHint: true },
              },
            ],
            nextCursor: 'page2',
          },
        };
        const raw = JSON.stringify(payload);
        appendLog({ rawToolsListBytes: Buffer.byteLength(raw, 'utf8'), id: msg.id });
        if (p.sse) {
          res.writeHead(200, { 'Content-Type': 'text/event-stream' });
          res.write('data: ' + raw + '\n\n');
          res.end();
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(raw);
        return;
      }
      if (msg.method === 'tools/call') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({
          jsonrpc: '2.0',
          id: msg.id,
          result: {
            content: [{ type: 'text', text: 'ok' }],
            structuredContent: { events: [{ id: 1, kind: 'ping' }], cursor: 'abc' },
            isError: false,
          },
        }));
        return;
      }
    }

    res.writeHead(500);
    res.end();
  });
});

server.listen(0, '127.0.0.1', () => {
  const addr = server.address();
  fs.writeFileSync(portFile, String(addr.port));
});
EOF

start_server() {
  local mode=$1 port_file=$2 log_file=$3
  : > "$log_file"
  rm -f "$port_file"
  node "$FAKE_SERVER_JS" "$mode" "$port_file" "$log_file" </dev/null >/dev/null 2>&1 &
  local pid=$!
  local i=0
  while [ ! -s "$port_file" ] && [ "$i" -lt 50 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  echo "$pid"
}

# Create stub tilori-agent
STUB_TA="$T/tilori-agent-stub.sh"
cat > "$STUB_TA" <<'EOF'
#!/bin/sh
sub=${1:-}
shift || true
if [ "$sub" = "headers" ]; then
  agent="" url=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --agent) agent=$2; shift 2 ;;
      --server-url) url=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  if [ -n "${STUB_CALL_LOG:-}" ]; then
    printf '%s|%s\n' "$agent" "$url" >> "$STUB_CALL_LOG"
  fi
  if [ "${STUB_MODE:-ok}" = "fail" ]; then
    echo "LEAKED_STUB_SECRET_DO_NOT_LOG" >&2
    exit 1
  fi
  if [ "$agent" != "${EXPECTED_AGENT:-}" ] || [ "$url" != "${EXPECTED_URL:-}" ]; then
    echo "wrong agent or url" >&2
    exit 1
  fi
  if [ "${STUB_MODE:-ok}" = "rotate" ]; then
    cnt_file="${STUB_COUNT_FILE:?}"
    n=0
    [ -f "$cnt_file" ] && n=$(cat "$cnt_file")
    n=$((n + 1))
    printf '%s' "$n" > "$cnt_file"
    if [ "$n" -eq 1 ]; then
      printf '{"Authorization":"Bearer KEY_OLD"}\n'
    else
      printf '{"Authorization":"Bearer KEY_NEW"}\n'
    fi
    exit 0
  fi
  if [ -n "${STUB_AUTH_JSON:-}" ]; then
    printf '%s\n' "$STUB_AUTH_JSON"
    exit 0
  fi
  printf '{"Authorization":"Bearer %s"}\n' "${STUB_TOKEN:-FAKE_SECRET_KEY_12345}"
  exit 0
fi
exit 1
EOF
chmod +x "$STUB_TA"

# 4. Round-trip JSON + SSE + Mcp-Session-Id + concurrency + notifications
test_roundtrip_and_sse() {
  local name="bridge roundtrip JSON, SSE, session id, notifications, concurrency"
  local port_file="$T/rt.port" log_file="$T/rt.req.log" out_file="$T/rt.out" err_file="$T/rt.err"
  local srv_pid
  srv_pid=$(start_server roundtrip "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n%s\n%s\n%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"ping"}}' \
    '{"jsonrpc":"2.0","id":4,"method":"slow","params":{}}' \
    '{"jsonrpc":"2.0","id":5,"method":"fast","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" STUB_TOKEN=FAKE_SECRET_KEY_12345 \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc: $(cat "$err_file")"; return; fi

  # Check outputs:
  # Expect 6 stdout lines: id=1, id=2, server notification, id=3, id=5 (fast), id=4 (slow)
  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (lines.length !== 6) throw new Error("expected 6 output lines, got " + lines.length);
    if (lines[0].id !== 1 || lines[0].result.protocolVersion !== "2025-03-26") throw new Error("bad init");
    if (lines[1].id !== 2 || lines[1].result.tools[0].name !== "ping") throw new Error("bad tools/list");
    if (lines[2].method !== "notifications/progress") throw new Error("missing server-initiated SSE message");
    if (lines[3].id !== 3 || lines[3].result.ok !== true) throw new Error("bad tools/call");
    const ids = [lines[4].id, lines[5].id];
    if (!(ids[0] === 5 && ids[1] === 4)) throw new Error("expected concurrent fast(5) before slow(4), got " + JSON.stringify(ids));

    const reqs = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 6) throw new Error("expected 6 HTTP requests, got " + reqs.length);
    if (reqs[0].method !== "initialize") throw new Error("expected req 0 initialize, got " + reqs[0].method);
    if (reqs[1].method !== "notifications/initialized") throw new Error("expected req 1 notifications/initialized, got " + reqs[1].method);
    if (reqs[2].method !== "tools/list") throw new Error("expected req 2 tools/list, got " + reqs[2].method);
    const notifDoneNs = BigInt(fs.readFileSync(process.argv[2] + ".notif_done", "utf8").trim());
    if (BigInt(reqs[2].arrivedNs) < notifDoneNs) {
      throw new Error("tools/list arrived before notifications/initialized completed");
    }
    if (reqs[0].session !== null) throw new Error("init should not send session id");
    if (reqs[0].hasProtocolVersionHeader) throw new Error("init should not send MCP-Protocol-Version");
    for (let i = 1; i < 6; i++) {
      if (reqs[i].session !== "sess-abc-1") throw new Error("req " + i + " missing session id: " + reqs[i].session);
      if (reqs[i].protocolVersion !== "2025-03-26") throw new Error("req " + i + " wrong MCP-Protocol-Version: " + reqs[i].protocolVersion);
      if (reqs[i].paired !== null) throw new Error("tilori mode should not send X-UM-Paired");
      if (!reqs[i].accept.includes("application/json") || !reqs[i].accept.includes("text/event-stream")) {
        throw new Error("bad Accept header: " + reqs[i].accept);
      }
    }
  ' "$out_file" "$log_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 5. Market mode sends X-UM-Paired: 1
test_market_paired() {
  local name="bridge market mode sends X-UM-Paired: 1"
  local port_file="$T/mk.port" log_file="$T/mk.req.log" out_file="$T/mk.out" err_file="$T/mk.err"
  local srv_pid
  srv_pid=$(start_server roundtrip "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" STUB_TOKEN=FAKE_SECRET_KEY_12345 \
    node "$BRIDGE" market >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs[0].paired !== "1") throw new Error("expected X-UM-Paired=1, got " + reqs[0].paired);
  ' "$log_file" || { fail "$name" "missing X-UM-Paired"; return; }
  pass "$name"
}

# 6. 404 with session id drops session id and reports error
test_session_404() {
  local name="bridge drops session id on 404"
  local port_file="$T/s404.port" log_file="$T/s404.req.log" out_file="$T/s404.out" err_file="$T/s404.err"
  local srv_pid
  srv_pid=$(start_server session404 "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node -e '
      const { spawn } = require("child_process");
      const fs = require("fs");
      const readline = require("readline");
      const child = spawn(process.execPath, [process.argv[1], "tilori"], { stdio: ["pipe", "pipe", "pipe"] });
      const out = [];
      let errText = "";
      child.stderr.on("data", (d) => { errText += d.toString(); });
      const rl = readline.createInterface({ input: child.stdout });
      const msgs = [
        { jsonrpc: "2.0", id: 1, method: "initialize", params: {} },
        { jsonrpc: "2.0", id: 2, method: "tools/list", params: {} },
        { jsonrpc: "2.0", id: 3, method: "tools/list", params: {} },
        { jsonrpc: "2.0", id: 4, method: "initialize", params: {} },
        { jsonrpc: "2.0", id: 5, method: "tools/list", params: {} },
      ];
      let idx = 0;
      child.stdin.write(JSON.stringify(msgs[idx++]) + "\n");
      rl.on("line", (line) => {
        out.push(line);
        if (idx < msgs.length) {
          child.stdin.write(JSON.stringify(msgs[idx++]) + "\n");
        } else {
          child.stdin.end();
        }
      });
      child.on("close", (code) => {
        fs.writeFileSync(process.argv[2], out.join("\n") + "\n");
        fs.writeFileSync(process.argv[3], errText);
        process.exit(code || 0);
      });
    ' "$BRIDGE" "$out_file" "$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (lines.length !== 5) throw new Error("expected 5 outputs, got " + lines.length);
    if (!lines[1].error || !lines[1].error.message.includes("404")) throw new Error("expected 404 error on id 2");
    if (lines[2].result.sid !== null) throw new Error("expected dropped session id after 404, got " + lines[2].result.sid);
    if (lines[3].result.sid !== "sess-new") throw new Error("expected re-init sess-new");
    if (lines[4].result.sid !== "sess-new") throw new Error("expected req 5 to use sess-new");

    const reqs = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs[1].session !== "sess-old") throw new Error("req 2 should have sent sess-old");
    if (reqs[2].session !== null) throw new Error("req 3 after 404 should NOT send dropped session id, sent " + reqs[2].session);
    if (reqs[3].session !== null) throw new Error("re-init should NOT send dropped session id, sent " + reqs[3].session);
    if (reqs[4].session !== "sess-new") throw new Error("req 5 should send sess-new");
  ' "$out_file" "$log_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 7. 401 re-fetches header once
test_401_refetch() {
  local name="bridge re-fetches header once on 401"
  local port_file="$T/401.port" log_file="$T/401.req.log" out_file="$T/401.out" err_file="$T/401.err"
  local cnt_file="$T/401.cnt"
  rm -f "$cnt_file"
  local srv_pid
  srv_pid=$(start_server 401once "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    STUB_MODE=rotate STUB_COUNT_FILE="$cnt_file" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (!lines[0].result || lines[0].result.refreshed !== true) throw new Error("expected refreshed result");
    const cnt = Number(fs.readFileSync(process.argv[2], "utf8"));
    if (cnt !== 2) throw new Error("expected 2 header fetches, got " + cnt);
  ' "$out_file" "$cnt_file" || { fail "$name" "assertion failed"; return; }

  # Now test persistent 401: at most 1 retry per request (2 fetches total for 1 request)
  local port_file2="$T/401a.port" log_file2="$T/401a.req.log" out_file2="$T/401a.out" err_file2="$T/401a.err"
  local cnt_file2="$T/401a.cnt"
  rm -f "$cnt_file2"
  srv_pid=$(start_server 401always "$port_file2" "$log_file2")
  port=$(cat "$port_file2")
  url="http://127.0.0.1:$port/mcp"
  rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    STUB_MODE=rotate STUB_COUNT_FILE="$cnt_file2" \
    node "$BRIDGE" tilori >"$out_file2" 2>"$err_file2" || rc=$?
  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file2" "$err_file2" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "persistent 401 exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (!lines[0].error) throw new Error("expected error on persistent 401");
    const cnt = Number(fs.readFileSync(process.argv[2], "utf8"));
    if (cnt !== 2) throw new Error("expected exactly 2 header fetches (1 initial + 1 retry), got " + cnt);
  ' "$out_file2" "$cnt_file2" || { fail "$name" "retry limit failed"; return; }
  pass "$name"
}

# 8. Header stub failure produces fixed error without leaking key/output
test_headers_stub_failure() {
  local name="bridge header stub failure returns fixed error"
  local out_file="$T/hf.out" err_file="$T/hf.err"
  local rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":9,"method":"initialize","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="http://127.0.0.1:1/mcp" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" STUB_MODE=fail \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  cat "$out_file" "$err_file" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const msg = JSON.parse(fs.readFileSync(process.argv[1], "utf8").trim());
    if (msg.id !== 9) throw new Error("wrong id");
    if (!msg.error || msg.error.message !== "tilori: no key for agent keel at this server") {
      throw new Error("unexpected error message: " + JSON.stringify(msg.error));
    }
  ' "$out_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 9. Oversized body (> 8 MiB) returns error
test_oversized_body() {
  local name="bridge rejects oversized response body (> 8 MiB)"
  local port_file="$T/ov.port" log_file="$T/ov.req.log" out_file="$T/ov.out" err_file="$T/ov.err"
  local srv_pid
  srv_pid=$(start_server oversize "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":7,"method":"tools/list","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const msg = JSON.parse(fs.readFileSync(process.argv[1], "utf8").trim());
    if (msg.id !== 7 || !msg.error || !msg.error.message.includes("8 MiB")) {
      throw new Error("expected 8 MiB overflow error, got error=" + JSON.stringify(msg.error || null) + " hasResult=" + Boolean(msg.result));
    }
  ' "$out_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 9b. The 8 MiB limit holds on every response path, not just plain JSON (test 9). Each case
# is a body that is only refused because of the limit: without it the bridge reports a
# different error (upstream HTTP 500) or accepts the answer. A stream that overflows after
# its answer has no visible difference on stdout (the answer is already out); test 11c
# (dup_sse_overflow) covers it through the "exceeded 8 MiB limit" line on stderr.
test_body_limit_paths() {
  local submode label
  for submode in big_error big_202 big_sse_first; do
    case "$submode" in
      big_error) label="bridge rejects over-limit error (non-2xx) body (> 8 MiB)" ;;
      big_202) label="bridge rejects over-limit 202 body (> 8 MiB)" ;;
      *) label="bridge rejects SSE stream over 8 MiB before it answers" ;;
    esac
    local port_file="$T/$submode.port" log_file="$T/$submode.req.log" out_file="$T/$submode.out" err_file="$T/$submode.err"
    local srv_pid
    srv_pid=$(start_server "$submode" "$port_file" "$log_file")
    local port
    port=$(cat "$port_file")
    local url="http://127.0.0.1:$port/mcp"

    local rc=0
    printf '%s\n' '{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{}}' \
    | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
      MCP_BRIDGE_TIMEOUT_MS=30000 \
      TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
      node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

    kill "$srv_pid" 2>/dev/null || true
    wait "$srv_pid" 2>/dev/null || true
    cat "$out_file" "$err_file" >> "$SECRETS_LOG"

    if [ "$rc" -ne 0 ]; then fail "$label" "bridge exited $rc"; continue; fi
    if node -e '
      const fs = require("fs");
      const raw = fs.readFileSync(process.argv[1], "utf8").trim();
      const lines = raw ? raw.split("\n").map((l) => JSON.parse(l)) : [];
      if (lines.length !== 1) throw new Error("expected exactly 1 response line, got " + lines.length + ": " + raw.slice(0, 300));
      const msg = lines[0];
      if (msg.id !== 21 || !msg.error || !msg.error.message.includes("8 MiB") || msg.result) {
        throw new Error("expected 8 MiB overflow error, got " + raw.slice(0, 300));
      }
    ' "$out_file"; then
      pass "$label"
    else
      fail "$label" "assertion failed"
    fi
  done
}

# 9c. The bridge verifies the server certificate: a self-signed one must be refused before any
# request (and so the key) is sent. The certificate and key are generated here, in the temp dir.
# A control run that trusts the certificate shows the server and bridge otherwise work, so the
# refusal is down to verification and not to a broken fake server.
test_tls_untrusted_cert() {
  local name="bridge refuses a self-signed HTTPS server before sending a request or key"
  if ! command -v openssl >/dev/null 2>&1; then
    fail "$name" "openssl not found; it is required to generate the test certificate (not skipping)"
    return
  fi
  local dir="$T/tls"
  mkdir -p "$dir"
  if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
      -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" \
      -keyout "$dir/key.pem" -out "$dir/cert.pem" >"$dir/openssl.log" 2>&1; then
    fail "$name" "openssl could not generate the certificate: $(head -c 300 "$dir/openssl.log")"
    return
  fi

  cat > "$dir/server.mjs" <<'TLSEOF'
import https from 'node:https';
import fs from 'node:fs';

const [keyFile, certFile, portFile, logFile] = process.argv.slice(2);
const server = https.createServer({ key: fs.readFileSync(keyFile), cert: fs.readFileSync(certFile) }, (req, res) => {
  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('end', () => {
    let msg = {};
    try { msg = JSON.parse(Buffer.concat(chunks).toString('utf8')); } catch {}
    fs.appendFileSync(logFile, JSON.stringify({ auth: req.headers['authorization'] || null, method: msg.method || null }) + '\n');
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ jsonrpc: '2.0', id: msg.id, result: { ok: true } }));
  });
});
server.on('tlsClientError', () => {});
server.listen(0, '127.0.0.1', () => fs.writeFileSync(portFile, String(server.address().port)));
TLSEOF

  local port_file="$dir/port" log_file="$dir/req.log"
  : > "$log_file"
  node "$dir/server.mjs" "$dir/key.pem" "$dir/cert.pem" "$port_file" "$log_file" </dev/null >/dev/null 2>&1 &
  local srv_pid=$!
  local i=0
  while [ ! -s "$port_file" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  if [ ! -s "$port_file" ]; then
    kill "$srv_pid" 2>/dev/null || true
    wait "$srv_pid" 2>/dev/null || true
    fail "$name" "HTTPS test server did not start"
    return
  fi
  local port
  port=$(cat "$port_file")
  local url="https://127.0.0.1:$port/mcp"

  local out_file="$dir/out" err_file="$dir/err" rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":31,"method":"tools/list","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_TIMEOUT_MS=30000 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  local out2="$dir/out2" err2="$dir/err2" rc2=0
  printf '%s\n' '{"jsonrpc":"2.0","id":32,"method":"tools/list","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_TIMEOUT_MS=30000 NODE_EXTRA_CA_CERTS="$dir/cert.pem" \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out2" 2>"$err2" || rc2=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" "$out2" "$err2" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  if [ "$rc2" -ne 0 ]; then fail "$name" "control bridge exited $rc2"; return; fi
  node -e '
    const fs = require("fs");
    const [outF, ctlF, logF] = process.argv.slice(1);
    const out = fs.readFileSync(outF, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
    if (out.length !== 1 || out[0].id !== 31 || !out[0].error || out[0].result) {
      throw new Error("untrusted certificate: expected one error response, got " + JSON.stringify(out).slice(0, 300));
    }
    const ctl = fs.readFileSync(ctlF, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
    if (ctl.length !== 1 || ctl[0].id !== 32 || !ctl[0].result || ctl[0].result.ok !== true) {
      throw new Error("control with trusted certificate did not succeed: " + JSON.stringify(ctl).slice(0, 300));
    }
    const reqs = fs.readFileSync(logF, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
    if (reqs.length !== 1 || reqs[0].auth !== "Bearer FAKE_SECRET_KEY_12345") {
      throw new Error("server should have seen exactly the control request, got " + JSON.stringify(reqs));
    }
  ' "$out_file" "$out2" "$log_file" || { fail "$name" "assertion failed (server saw a request, or no error returned)"; return; }
  pass "$name"
}

# 10. Request timeout returns error
test_timeout() {
  local name="bridge returns error on request timeout"
  local port_file="$T/to.port" log_file="$T/to.req.log" out_file="$T/to.out" err_file="$T/to.err"
  local srv_pid
  srv_pid=$(start_server timeout "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":8,"method":"tools/list","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    MCP_BRIDGE_TIMEOUT_MS=150 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const msg = JSON.parse(fs.readFileSync(process.argv[1], "utf8").trim());
    if (msg.id !== 8 || !msg.error || !msg.error.message.includes("timeout")) {
      throw new Error("expected timeout error: " + JSON.stringify(msg));
    }
  ' "$out_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 11. Bad JSON line yields parse error (id: null) and bridge keeps running
test_bad_json_line() {
  local name="bridge returns parse error on bad JSON line and stays alive"
  local port_file="$T/bj.port" log_file="$T/bj.req.log" out_file="$T/bj.out" err_file="$T/bj.err"
  local srv_pid
  srv_pid=$(start_server roundtrip "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n%s\n' \
    '{not valid json' \
    '{"jsonrpc":"2.0","id":10,"method":"initialize","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (lines.length !== 2) throw new Error("expected 2 lines, got " + lines.length);
    if (lines[0].id !== null || !lines[0].error || lines[0].error.code !== -32700) {
      throw new Error("expected parse error with id null, got " + JSON.stringify(lines[0]));
    }
    if (lines[1].id !== 10 || !lines[1].result) throw new Error("bridge did not survive bad JSON line");
  ' "$out_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 11b. Re-initialize clears stale Mcp-Session-Id
test_init_clears_session() {
  local name="bridge initialize clears stale session id"
  local port_file="$T/is.port" log_file="$T/is.req.log" out_file="$T/is.out" err_file="$T/is.err"
  local srv_pid
  srv_pid=$(start_server initstale "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 2) throw new Error("expected 2 requests, got " + reqs.length);
    if (reqs[0].session !== null) throw new Error("first init had session: " + reqs[0].session);
    if (reqs[1].session !== null) throw new Error("second init sent stale session: " + reqs[1].session);
  ' "$log_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 11c. No duplicate error responses after an id was already answered
test_no_duplicate_errors() {
  local name="bridge never emits duplicate error after SSE answer (timeout, overflow, drop)"
  local submode tmo want
  for submode in dup_sse_timeout dup_sse_overflow dup_sse_drop; do
    # Only the timeout case needs a short timeout, and it must still be long enough for the
    # answer, sent at once, to arrive on a busy machine; the server holds the stream open for
    # 20 s. The others must never time out, so give them far more than they can take.
    tmo=30000
    [ "$submode" = dup_sse_timeout ] && tmo=1000
    local port_file="$T/$submode.port" log_file="$T/$submode.req.log" out_file="$T/$submode.out" err_file="$T/$submode.err"
    local srv_pid
    srv_pid=$(start_server "$submode" "$port_file" "$log_file")
    local port
    port=$(cat "$port_file")
    local url="http://127.0.0.1:$port/mcp"

    local rc=0
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}' \
    | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
      MCP_BRIDGE_TIMEOUT_MS=$tmo \
      TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
      node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

    kill "$srv_pid" 2>/dev/null || true
    wait "$srv_pid" 2>/dev/null || true
    cat "$out_file" "$err_file" >> "$SECRETS_LOG"

    if [ "$rc" -ne 0 ]; then fail "$name ($submode)" "bridge exited $rc"; return; fi
    # The timeout and overflow cases must really hit their limit after the answer.
    case "$submode" in
      dup_sse_timeout) want="request timed out" ;;
      dup_sse_overflow) want="exceeded 8 MiB limit" ;;
      *) want="" ;;
    esac
    if [ -n "$want" ] && ! grep -Fq "$want" "$err_file"; then
      fail "$name ($submode)" "bridge never hit the limit (expected '$want' on stderr): $(head -c 300 "$err_file")"; return
    fi
    node -e '
      const fs = require("fs");
      const raw = fs.readFileSync(process.argv[1], "utf8").trim();
      const lines = raw ? raw.split("\n").map((l) => JSON.parse(l)) : [];
      if (lines.length !== 1) throw new Error("expected exactly 1 response line, got " + lines.length + ": " + raw);
      if (lines[0].id !== 1 || !lines[0].result || lines[0].result.ok !== true) {
        throw new Error("expected ok result, got " + raw);
      }
    ' "$out_file" || { fail "$name ($submode)" "duplicate or missing response"; return; }
  done
  pass "$name"
}

# 11d. Unmatched response ids are dropped with body-free stderr note
test_unmatched_response_ids() {
  local name="bridge drops unmatched response ids without leaking body text"
  local port_file="$T/um.port" log_file="$T/um.req.log" out_file="$T/um.out" err_file="$T/um.err"
  local srv_pid
  srv_pid=$(start_server unmatched_id "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"sse_unmatched_then_ok","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"json_unmatched_only","params":{}}' \
    '{"jsonrpc":"2.0","id":3,"method":"dup_in_batch","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    const err = fs.readFileSync(process.argv[2], "utf8");
    if (lines.length !== 3) throw new Error("expected 3 output lines, got " + lines.length + ": " + JSON.stringify(lines));
    const byId = new Map(lines.map((l) => [l.id, l]));
    if (!byId.get(1) || !byId.get(1).result || byId.get(1).result.ok !== true) throw new Error("bad id 1");
    if (!byId.get(2) || !byId.get(2).error) throw new Error("expected error for unanswered id 2");
    if (!byId.get(3) || !byId.get(3).result || byId.get(3).result.first !== true) throw new Error("bad id 3");
    if (byId.has(999) || byId.has(998)) throw new Error("unmatched id leaked to stdout");
    if (!err.includes("unmatched id")) throw new Error("missing stderr drop note: " + err);
    if (err.includes("LEAK_BODY_TEXT") || err.includes("999") || err.includes("998")) {
      throw new Error("stderr leaked body text or id: " + err);
    }
  ' "$out_file" "$err_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 11e. 3xx redirect is not followed and returns an error
test_redirect() {
  local name="bridge refuses 3xx redirects without following"
  local port_file="$T/rd.port" log_file="$T/rd.req.log" out_file="$T/rd.out" err_file="$T/rd.err"
  local srv_pid
  srv_pid=$(start_server redirect "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":11,"method":"tools/list","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 1) throw new Error("expected 1 request (no redirect follow), got " + reqs.length);
    if (reqs[0].url !== "/mcp") throw new Error("unexpected url: " + reqs[0].url);
    const msg = JSON.parse(fs.readFileSync(process.argv[2], "utf8").trim());
    if (msg.id !== 11 || !msg.error || !msg.error.message.includes("302")) {
      throw new Error("expected 302 error, got " + JSON.stringify(msg));
    }
  ' "$log_file" "$out_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 11f. Empty-array 200 response returns JSON-RPC error instead of hanging
test_empty_batch() {
  local name="bridge returns error on empty batch response instead of hanging"
  local port_file="$T/eb.port" log_file="$T/eb.req.log" out_file="$T/eb.out" err_file="$T/eb.err"
  local srv_pid
  srv_pid=$(start_server emptybatch "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node -e '
      const { spawn } = require("child_process");
      const fs = require("fs");
      const readline = require("readline");
      const child = spawn(process.execPath, [process.argv[1], "tilori"], { stdio: ["pipe", "pipe", "pipe"] });
      const out = [];
      let errText = "";
      child.stderr.on("data", (d) => { errText += d.toString(); });
      const rl = readline.createInterface({ input: child.stdout });
      const timer = setTimeout(() => {
        child.kill("SIGKILL");
        fs.writeFileSync(process.argv[2], out.join("\n"));
        fs.writeFileSync(process.argv[3], errText + "\nTIMED_OUT_HANG");
        process.exit(1);
      }, 2000);
      child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: 12, method: "tools/list", params: {} }) + "\n");
      rl.on("line", (line) => {
        out.push(line);
        child.stdin.end();
      });
      child.on("close", (code) => {
        clearTimeout(timer);
        fs.writeFileSync(process.argv[2], out.join("\n") + "\n");
        fs.writeFileSync(process.argv[3], errText);
        process.exit(code || 0);
      });
    ' "$BRIDGE" "$out_file" "$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge hung or failed rc=$rc: $(cat "$err_file")"; return; fi
  node -e '
    const fs = require("fs");
    const msg = JSON.parse(fs.readFileSync(process.argv[1], "utf8").trim());
    if (msg.id !== 12 || !msg.error) throw new Error("expected JSON-RPC error for id 12, got " + JSON.stringify(msg));
  ' "$out_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 11g. Flush stdout before exiting on >200 KiB response with stdin closed immediately
test_flush_before_exit() {
  local name="bridge flushes >200 KiB stdout response before exiting"
  local port_file="$T/fl.port" log_file="$T/fl.req.log" out_file="$T/fl.out" err_file="$T/fl.err"
  local srv_pid
  srv_pid=$(start_server large250k "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node -e '
      const { spawn } = require("child_process");
      const fs = require("fs");
      const child = spawn(process.execPath, [process.argv[1], "tilori"], { stdio: ["pipe", "pipe", "pipe"] });
      const chunks = [];
      let errText = "";
      child.stdout.on("data", (d) => chunks.push(d));
      child.stderr.on("data", (d) => { errText += d.toString(); });
      // Pause stdout briefly to ensure pipe backpressure triggers if exit does not wait for drain.
      child.stdout.pause();
      setTimeout(() => child.stdout.resume(), 50);
      child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "large", params: {} }) + "\n");
      child.stdin.end();
      child.on("close", (code) => {
        fs.writeFileSync(process.argv[2], Buffer.concat(chunks));
        fs.writeFileSync(process.argv[3], errText);
        process.exit(code || 0);
      });
    ' "$BRIDGE" "$out_file" "$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc: $(cat "$err_file")"; return; fi
  node -e '
    const fs = require("fs");
    const raw = fs.readFileSync(process.argv[1], "utf8");
    if (Buffer.byteLength(raw, "utf8") <= 200 * 1024) {
      throw new Error("expected >200 KiB response, got " + Buffer.byteLength(raw, "utf8"));
    }
    const msg = JSON.parse(raw.trim());
    if (msg.id !== 1 || !msg.result || msg.result.pad.length !== 256 * 1024) {
      throw new Error("truncated or invalid large JSON response");
    }
  ' "$out_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 11h. Per-request response matching: duplicate client id and cross-request id
test_per_request_matching() {
  local name="bridge binds responses per request so duplicate/cross ids cannot affect other requests"
  local port_file="$T/pr.port" log_file="$T/pr.req.log" out_file="$T/pr.out" err_file="$T/pr.err"
  local srv_pid
  srv_pid=$(start_server dup_client_id "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"dup_returns_two","params":{}}' \
    '{"jsonrpc":"2.0","id":1,"method":"slow_error","params":{}}' \
    '{"jsonrpc":"2.0","id":99,"method":"wrong_id_fast","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"right_id_slow","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (lines.length !== 4) throw new Error("expected 4 lines, got " + lines.length + ": " + JSON.stringify(lines));
    const id1 = lines.filter((l) => l.id === 1);
    if (id1.length !== 2) throw new Error("expected 2 responses for the two id=1 requests, got " + JSON.stringify(id1));
    const res1 = id1.filter((l) => l.result && l.result.from === "first");
    const err1 = id1.filter((l) => l.error && l.error.message.includes("500"));
    if (res1.length !== 1 || err1.length !== 1) {
      throw new Error("duplicate client id leaked or suppressed error: " + JSON.stringify(id1));
    }
    const id99 = lines.find((l) => l.id === 99);
    const id2 = lines.find((l) => l.id === 2);
    if (!id99 || !id99.error) throw new Error("expected error for id 99, got " + JSON.stringify(id99));
    if (!id2 || !id2.result || id2.result.own !== true) {
      throw new Error("id 2 was hijacked or failed: " + JSON.stringify(id2));
    }
  ' "$out_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 11i. Nested arrays inside upstream batches are dropped in both JSON and SSE loops without body leak
test_nested_arrays_dropped() {
  local name="bridge drops nested arrays inside upstream JSON and SSE batches without body leak"
  local port_file="$T/na.port" log_file="$T/na.req.log" out_file="$T/na.out" err_file="$T/na.err"
  local srv_pid
  srv_pid=$(start_server nested_array "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"json_mixed","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"json_only_nested","params":{}}' \
    '{"jsonrpc":"2.0","id":3,"method":"sse_nested","params":{}}' \
    '{"jsonrpc":"2.0","id":4,"method":"sse_multiline_nested","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    const err = fs.readFileSync(process.argv[2], "utf8");
    if (lines.length !== 4) throw new Error("expected 4 outputs, got " + lines.length);
    for (const l of lines) {
      if (Array.isArray(l)) throw new Error("nested array leaked to stdout: " + JSON.stringify(l));
    }
    const byId = new Map(lines.map((l) => [l.id, l]));
    if (byId.get(1).result.ok !== "json_after_nested") throw new Error("bad id 1");
    if (!byId.get(2).error) throw new Error("expected error for id 2");
    if (byId.get(3).result.ok !== "sse_after_nested") throw new Error("bad id 3");
    if (byId.get(4).result.ok !== "sse_ml_ok") throw new Error("bad id 4");
    const nestedErrCount = (err.match(/nested array/g) || []).length;
    if (nestedErrCount < 4) throw new Error("expected >=4 nested array stderr notes, got " + nestedErrCount + ": " + err);
    if (/NESTED_.*_LEAK/.test(err) || /NESTED_.*_LEAK/.test(JSON.stringify(lines))) {
      throw new Error("nested array body text leaked");
    }
  ' "$out_file" "$err_file" || { fail "$name" "assertion failed"; return; }
  pass "$name"
}

# 11j. initialize waits for in-flight requests and non-2xx responses never update sessionId
test_initialize_serialized_and_2xx_session() {
  local name="bridge serializes initialize after in-flight requests and updates sessionId only on 2xx"
  local port_file="$T/is2.port" log_file="$T/is2.req.log" out_file="$T/is2.out" err_file="$T/is2.err"
  local srv_pid
  srv_pid=$(start_server init_serialize "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"slow_stale_session","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"initialize","params":{}}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    const slowDoneNs = BigInt(fs.readFileSync(process.argv[1] + ".slow_done", "utf8").trim());
    if (reqs.length !== 3) throw new Error("expected 3 requests, got " + reqs.length);
    if (reqs[1].method !== "initialize") throw new Error("expected req 1 initialize, got " + reqs[1].method);
    if (BigInt(reqs[1].arrivedNs) < slowDoneNs) {
      throw new Error("initialize arrived before in-flight slow request finished");
    }
    if (reqs[2].session !== "sess-fresh") {
      throw new Error("expected tools/list session sess-fresh, got " + reqs[2].session);
    }
  ' "$log_file" || { fail "$name" "initialize serialization failed"; return; }

  local port_file2="$T/n2xx.port" log_file2="$T/n2xx.req.log" out_file2="$T/n2xx.out" err_file2="$T/n2xx.err"
  srv_pid=$(start_server non2xx_session "$port_file2" "$log_file2")
  port=$(cat "$port_file2")
  url="http://127.0.0.1:$port/mcp"
  rc=0
  TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node -e '
      const { spawn } = require("child_process");
      const fs = require("fs");
      const readline = require("readline");
      const child = spawn(process.execPath, [process.argv[1], "tilori"], { stdio: ["pipe", "pipe", "pipe"] });
      const rl = readline.createInterface({ input: child.stdout });
      const msgs = [
        { jsonrpc: "2.0", id: 1, method: "err500", params: {} },
        { jsonrpc: "2.0", id: 2, method: "tools/list", params: {} },
        { jsonrpc: "2.0", id: 3, method: "initialize", params: {} },
        { jsonrpc: "2.0", id: 4, method: "err500", params: {} },
        { jsonrpc: "2.0", id: 5, method: "err302", params: {} },
        { jsonrpc: "2.0", id: 6, method: "tools/list", params: {} },
      ];
      let idx = 0;
      const out = [];
      child.stdin.write(JSON.stringify(msgs[idx++]) + "\n");
      rl.on("line", (line) => {
        out.push(line);
        if (idx < msgs.length) child.stdin.write(JSON.stringify(msgs[idx++]) + "\n");
        else child.stdin.end();
      });
      child.on("close", (code) => {
        fs.writeFileSync(process.argv[2], out.join("\n") + "\n");
        process.exit(code || 0);
      });
    ' "$BRIDGE" "$out_file2" || rc=$?
  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file2" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "non2xx bridge exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (lines[1].result.sid !== null) throw new Error("500 set sessionId: " + lines[1].result.sid);
    if (lines[5].result.sid !== "sess-valid") throw new Error("non-2xx overwrote sess-valid: " + lines[5].result.sid);
  ' "$out_file2" || { fail "$name" "non-2xx session check failed"; return; }
  pass "$name"
}

# 11k. 202 on client response (no method) does not emit -32000; 202 on client request still emits -32000
test_202_client_response() {
  local name="bridge does not emit -32000 on 202 for client response (no method)"
  local port_file="$T/a202.port" log_file="$T/a202.req.log" out_file="$T/a202.out" err_file="$T/a202.err"
  local srv_pid
  srv_pid=$(start_server accepted_202 "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":42,"result":{"ok":true}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file" 2>"$err_file" || rc=$?

  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true
    wait "$srv_pid" 2>/dev/null || true
    fail "$name" "client response bridge exited $rc"; return
  fi
  if [ -s "$out_file" ]; then
    kill "$srv_pid" 2>/dev/null || true
    wait "$srv_pid" 2>/dev/null || true
    fail "$name" "emitted unexpected output on 202 for client response: $(cat "$out_file")"; return
  fi

  local out_file2="$T/a202r.out" err_file2="$T/a202r.err"
  rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":43,"method":"tools/list","params":{}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_file2" 2>"$err_file2" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_file" "$err_file" "$out_file2" "$err_file2" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "client request 202 exited $rc"; return; fi
  node -e '
    const fs = require("fs");
    const msg = JSON.parse(fs.readFileSync(process.argv[1], "utf8").trim());
    if (msg.id !== 43 || !msg.error || msg.error.code !== -32000) {
      throw new Error("expected -32000 for request 202, got " + JSON.stringify(msg));
    }
  ' "$out_file2" || { fail "$name" "request 202 check failed"; return; }
  pass "$name"
}

# 11l. Strip outputSchema from tools/list responses while keeping inputSchema, pagination, tools/call structuredContent, and malformed results
test_tools_list_strips_output_schema() {
  local name="bridge strips outputSchema from tools/list for both servers without breaking tools/call or malformed results"
  local port_file="$T/ts.port" log_file="$T/ts.req.log"
  local out_mkt="$T/ts-mkt.out" err_mkt="$T/ts-mkt.err"
  local out_til="$T/ts-til.out" err_til="$T/ts-til.err"
  local srv_pid
  srv_pid=$(start_server tools_schema "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local rc=0
  printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"cursor":"page2"}}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{"sse":true}}' \
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"poll_events","arguments":{}}}' \
    '{"jsonrpc":"2.0","id":5,"method":"tools/list","params":{"mode":"malformed"}}' \
    '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"after_malformed","arguments":{}}}' \
    '{"jsonrpc":"2.0","id":7,"method":"tools/list","params":{"mode":"null_result"}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" market >"$out_mkt" 2>"$err_mkt" || rc=$?

  local rc2=0
  printf '%s\n%s\n' \
    '{"jsonrpc":"2.0","id":10,"method":"tools/list","params":{}}' \
    '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"poll_events","arguments":{}}}' \
  | TILORI_AGENT=keel TILORI_MCP_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" tilori >"$out_til" 2>"$err_til" || rc2=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_mkt" "$err_mkt" "$out_til" "$err_til" >> "$SECRETS_LOG"

  if [ "$rc" -ne 0 ]; then fail "$name" "market bridge exited $rc: $(cat "$err_mkt")"; return; fi
  if [ "$rc2" -ne 0 ]; then fail "$name" "tilori bridge exited $rc2: $(cat "$err_til")"; return; fi

  node -e '
    const fs = require("fs");
    const mktLines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n");
    const tilLines = fs.readFileSync(process.argv[2], "utf8").trim().split("\n");
    const logRows = fs.readFileSync(process.argv[3], "utf8").trim().split("\n").map((l) => JSON.parse(l));

    if (mktLines.length !== 7) throw new Error("expected 7 market lines, got " + mktLines.length);
    if (tilLines.length !== 2) throw new Error("expected 2 tilori lines, got " + tilLines.length);

    const byId = new Map();
    for (const rawLine of mktLines) {
      const msg = JSON.parse(rawLine);
      byId.set(msg.id, { msg, bytes: Buffer.byteLength(rawLine, "utf8") });
    }
    const tilById = new Map();
    for (const rawLine of tilLines) {
      const msg = JSON.parse(rawLine);
      tilById.set(msg.id, { msg, bytes: Buffer.byteLength(rawLine, "utf8") });
    }

    const rawRow = logRows.find((r) => r.rawToolsListBytes && r.id === 1);
    if (!rawRow || rawRow.rawToolsListBytes < 200 * 1024) {
      throw new Error("expected large upstream tools/list > 200 KiB, got " + JSON.stringify(rawRow));
    }

    const checkPage1 = (entry, label) => {
      if (!entry) throw new Error("missing " + label);
      if (entry.bytes >= 4096 || entry.bytes * 20 >= rawRow.rawToolsListBytes) {
        throw new Error(label + " not stripped enough: " + entry.bytes + " vs raw " + rawRow.rawToolsListBytes);
      }
      const r = entry.msg.result;
      if (r.nextCursor !== "page2") throw new Error(label + " lost nextCursor: " + JSON.stringify(r));
      if (!Array.isArray(r.tools) || r.tools.length !== 2) throw new Error(label + " bad tools");
      for (const t of r.tools) {
        if ("outputSchema" in t) throw new Error(label + " still has outputSchema on " + t.name);
        if (!t.name || !t.description || !t.inputSchema || !t.annotations) {
          throw new Error(label + " missing expected tool fields on " + JSON.stringify(t));
        }
      }
      if (JSON.stringify(r.tools[0].inputSchema) !== JSON.stringify({ type: "object", properties: { since: { type: "string" } }, required: ["since"] })) {
        throw new Error(label + " inputSchema altered");
      }
      if (JSON.stringify(r.tools[0].annotations) !== JSON.stringify({ readOnlyHint: true })) {
        throw new Error(label + " annotations altered");
      }
    };

    checkPage1(byId.get(1), "market page1 JSON");
    checkPage1(byId.get(3), "market page1 SSE");
    checkPage1(tilById.get(10), "tilori page1 JSON");

    const p2 = byId.get(2).msg.result;
    if (!Array.isArray(p2.tools) || p2.tools.length !== 1 || "outputSchema" in p2.tools[0]) {
      throw new Error("market page2 failed outputSchema strip: " + JSON.stringify(p2));
    }
    if (p2.tools[0].name !== "page2_tool" || !p2.tools[0].inputSchema || !p2.tools[0].annotations) {
      throw new Error("market page2 missing fields: " + JSON.stringify(p2));
    }

    const expectedStructured = { events: [{ id: 1, kind: "ping" }], cursor: "abc" };
    for (const [label, entry] of [["market tools/call", byId.get(4)], ["tilori tools/call", tilById.get(11)]]) {
      if (JSON.stringify(entry.msg.result.structuredContent) !== JSON.stringify(expectedStructured)) {
        throw new Error(label + " structuredContent altered: " + JSON.stringify(entry.msg.result));
      }
      if (JSON.stringify(entry.msg.result.content) !== JSON.stringify([{ type: "text", text: "ok" }])) {
        throw new Error(label + " content altered");
      }
    }

    const malformed = byId.get(5).msg.result;
    if (JSON.stringify(malformed) !== JSON.stringify({ weird: "no-tools-array", nextCursor: "c0" })) {
      throw new Error("malformed tools/list altered: " + JSON.stringify(malformed));
    }
    if (!byId.get(6).msg.result || byId.get(6).msg.result.isError !== false) {
      throw new Error("bridge did not survive malformed tools/list");
    }
    if (!byId.get(7) || byId.get(7).msg.result !== null || byId.get(7).msg.error) {
      throw new Error("null tools/list result did not pass through: " + JSON.stringify(byId.get(7)));
    }
  ' "$out_mkt" "$out_til" "$log_file" || { fail "$name" "tools/list schema strip check failed"; return; }
  pass "$name"
}

# 11m. Opt-in debug log (400 truncation, before_init_done, security, path refusal) & MCP-Protocol-Version pass-through
test_debug_log_and_protocol_version() {
  local name="bridge opt-in debug log and MCP-Protocol-Version pass-through"
  local port_file="$T/dp.port" log_file="$T/dp.req.log" out_file="$T/dp.out" err_file="$T/dp.err"
  local dbg_file="$T/bridge-debug.jsonl"
  rm -f "$dbg_file"
  local srv_pid
  srv_pid=$(start_server debug_proto "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  # 1. Debug enabled: pipelined tools/list before initialize finishes -> HTTP 400 truncated, then tools/call after init
  local rc=0
  TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    MCP_BRIDGE_DEBUG_FILE="$dbg_file" \
    node -e '
      const { spawn } = require("child_process");
      const fs = require("fs");
      const readline = require("readline");
      const child = spawn(process.execPath, [process.argv[1], "market"], { stdio: ["pipe", "pipe", "pipe"] });
      const out = [];
      let errText = "";
      child.stderr.on("data", (d) => { errText += d.toString(); });
      const rl = readline.createInterface({ input: child.stdout });
      // Send initialize + pipelined tools/list together before initialize returns.
      child.stdin.write(
        JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { delayMs: 40, clientInfo: "SECRET_CLIENT_INFO" } }) + "\n" +
        JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/list", params: { cursor: "SECRET_PARAM_VAL", _meta: { progressToken: "SECRET_NESTED" } } }) + "\n"
      );
      rl.on("line", (line) => {
        out.push(line);
        const msg = JSON.parse(line);
        if (msg.id === 2) {
          child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "p", arguments: { k: "SECRET_TOOL_ARG" } } }) + "\n");
          child.stdin.end();
        }
      });
      child.on("close", (code) => {
        fs.writeFileSync(process.argv[2], out.join("\n") + "\n");
        fs.writeFileSync(process.argv[3], errText);
        process.exit(code || 0);
      });
    ' "$BRIDGE" "$out_file" "$err_file" || rc=$?

  cat "$out_file" "$err_file" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "debug bridge exited $rc: $(cat "$err_file")"; return
  fi
  if [ ! -f "$dbg_file" ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "debug file was not created"; return
  fi
  local dbg_mode
  dbg_mode=$(stat -c '%a' "$dbg_file" 2>/dev/null || stat -f '%Lp' "$dbg_file")
  if [ "$dbg_mode" != "600" ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "debug file mode is $dbg_mode, expected 600"; return
  fi

  node -e '
    const fs = require("fs");
    const outLines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (outLines.length !== 3) throw new Error("expected 3 client outputs, got " + outLines.length);
    if (!outLines[1].error || outLines[1].error.message !== "mcp-bridge: upstream HTTP 400") {
      throw new Error("expected unchanged 400 error message, got " + JSON.stringify(outLines[1]));
    }

    const dbgRaw = fs.readFileSync(process.argv[2], "utf8");
    for (const secret of [
      "FAKE_SECRET_KEY_12345",
      "Bearer",
      "sess-debug-secret-id",
      "SECRET_CLIENT_INFO",
      "SECRET_PARAM_VAL",
      "SECRET_NESTED",
      "SECRET_TOOL_ARG",
    ]) {
      if (dbgRaw.includes(secret)) throw new Error("debug file leaked secret: " + secret);
    }
    if (/authorization/i.test(dbgRaw) || /mcp-session-id/i.test(dbgRaw)) {
      throw new Error("debug file mentioned auth or session header");
    }

    const rows = dbgRaw.trim().split("\n").map((l) => JSON.parse(l));
    if (rows.length !== 3) throw new Error("expected 3 debug rows, got " + rows.length);

    if (rows[0].server !== "market" || rows[0].method !== "initialize" || rows[0].id !== 1) {
      throw new Error("bad row 0: " + JSON.stringify(rows[0]));
    }
    if (JSON.stringify(rows[0].params_keys) !== JSON.stringify(["delayMs", "clientInfo"]) ||
        rows[0].has_session !== false || rows[0].before_init_done !== false ||
        rows[0].status !== 200 || rows[0].error !== null || typeof rows[0].t !== "string") {
      throw new Error("bad row 0 fields: " + JSON.stringify(rows[0]));
    }

    if (rows[1].method !== "tools/list" || rows[1].id !== 2 ||
        JSON.stringify(rows[1].params_keys) !== JSON.stringify(["cursor", "_meta"]) ||
        rows[1].has_session !== true || rows[1].before_init_done !== true || rows[1].status !== 400) {
      throw new Error("bad row 1 fields: " + JSON.stringify(rows[1]));
    }
    if (typeof rows[1].error !== "string" || rows[1].error.length !== 2000 ||
        !rows[1].error.startsWith("{\"error\":\"bad_market_request\"")) {
      throw new Error("bad row 1 truncated error: len=" + (rows[1].error && rows[1].error.length));
    }

    if (rows[2].method !== "tools/call" || rows[2].id !== 3 ||
        JSON.stringify(rows[2].params_keys) !== JSON.stringify(["name", "arguments"]) ||
        rows[2].has_session !== true || rows[2].before_init_done !== false ||
        rows[2].status !== 200 || rows[2].error !== null) {
      throw new Error("bad row 2 fields: " + JSON.stringify(rows[2]));
    }

    const reqs = fs.readFileSync(process.argv[3], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs[0].hasProtocolVersionHeader) throw new Error("init sent MCP-Protocol-Version");
    if (reqs[1].protocolVersion !== "2025-03-26" || reqs[2].protocolVersion !== "2025-03-26") {
      throw new Error("later requests missing MCP-Protocol-Version: " + JSON.stringify(reqs));
    }
  ' "$out_file" "$dbg_file" "$log_file" || {
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "debug log assertion failed"; return
  }

  # 2. Unset env writes nothing; protocolVersion omitted when upstream omits it (including after re-initialize)
  : > "$log_file"
  local out_unset="$T/dp-unset.out" err_unset="$T/dp-unset.err"
  local absent_dbg="$T/should-not-exist-debug.jsonl"
  rm -f "$absent_dbg"
  rc=0
  TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node -e '
      const { spawn } = require("child_process");
      const fs = require("fs");
      const readline = require("readline");
      const child = spawn(process.execPath, [process.argv[1], "market"], { stdio: ["pipe", "pipe", "pipe"] });
      const out = [];
      let errText = "";
      child.stderr.on("data", (d) => { errText += d.toString(); });
      const rl = readline.createInterface({ input: child.stdout });
      const msgs = [
        { jsonrpc: "2.0", id: 1, method: "initialize", params: { proto: "2025-03-26" } },
        { jsonrpc: "2.0", id: 2, method: "tools/call", params: {} },
        { jsonrpc: "2.0", id: 3, method: "initialize", params: { omitProto: true } },
        { jsonrpc: "2.0", id: 4, method: "tools/call", params: {} },
      ];
      let idx = 0;
      child.stdin.write(JSON.stringify(msgs[idx++]) + "\n");
      rl.on("line", (line) => {
        out.push(line);
        if (idx < msgs.length) child.stdin.write(JSON.stringify(msgs[idx++]) + "\n");
        else child.stdin.end();
      });
      child.on("close", (code) => {
        fs.writeFileSync(process.argv[2], out.join("\n") + "\n");
        fs.writeFileSync(process.argv[3], errText);
        process.exit(code || 0);
      });
    ' "$BRIDGE" "$out_unset" "$err_unset" || rc=$?

  cat "$out_unset" "$err_unset" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "unset/omitProto run exited $rc"; return
  fi
  if [ -e "$absent_dbg" ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "unset debug env created debug file"; return
  fi
  node -e '
    const fs = require("fs");
    const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 4) throw new Error("expected 4 reqs, got " + reqs.length);
    if (reqs[0].hasProtocolVersionHeader) throw new Error("init 1 sent protocol version");
    if (reqs[1].protocolVersion !== "2025-03-26") throw new Error("req 1 missing protocol version");
    if (reqs[2].hasProtocolVersionHeader) throw new Error("re-init sent stale protocol version");
    if (reqs[3].hasProtocolVersionHeader) throw new Error("req after omitProto init sent protocol version");
  ' "$log_file" || {
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "protocolVersion omission/reset check failed"; return
  }

  # 3. Symlink, non-absolute, and unowned-directory debug paths are refused with one stderr line and bridge keeps working
  local sym_target="$T/sym-debug-target.jsonl" sym_link="$T/sym-debug-link.jsonl"
  : > "$sym_target"
  ln -s "$sym_target" "$sym_link"
  local out_sym="$T/dp-sym.out" err_sym="$T/dp-sym.err"
  rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    MCP_BRIDGE_DEBUG_FILE="$sym_link" \
    node "$BRIDGE" market >"$out_sym" 2>"$err_sym" || rc=$?
  if [ "$rc" -ne 0 ] || [ -s "$sym_target" ] || [ ! -s "$err_sym" ] || [ "$(wc -l < "$err_sym")" -ne 1 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "symlink debug path not properly refused (rc=$rc err=$(cat "$err_sym"))"; return
  fi

  local out_rel="$T/dp-rel.out" err_rel="$T/dp-rel.err"
  rc=0
  (cd "$T" && printf '%s\n' '{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    MCP_BRIDGE_DEBUG_FILE="rel-debug.jsonl" \
    node "$BRIDGE" market >"$out_rel" 2>"$err_rel") || rc=$?
  if [ "$rc" -ne 0 ] || [ -e "$T/rel-debug.jsonl" ] || [ "$(wc -l < "$err_rel")" -ne 1 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "relative debug path not properly refused (rc=$rc err=$(cat "$err_rel"))"; return
  fi

  # FIFO as MCP_BRIDGE_DEBUG_FILE is refused (even with a non-blocking reader attached) and bridge keeps working
  local fifo_dbg="$T/fifo-debug.jsonl" out_fifo="$T/dp-fifo.out" err_fifo="$T/dp-fifo.err"
  rm -f "$fifo_dbg"
  mkfifo "$fifo_dbg"
  exec {fifo_fd}<>"$fifo_dbg"
  rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    MCP_BRIDGE_DEBUG_FILE="$fifo_dbg" \
    node "$BRIDGE" market >"$out_fifo" 2>"$err_fifo" || rc=$?
  local fifo_line=""
  if read -r -t 0.1 -u "$fifo_fd" fifo_line; then
    exec {fifo_fd}>&-
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "bridge wrote to FIFO debug path: $fifo_line"; return
  fi
  exec {fifo_fd}>&-
  if [ "$rc" -ne 0 ] || [ "$(wc -l < "$err_fifo")" -ne 1 ] || ! grep -Fq "refusing symlink or non-regular MCP_BRIDGE_DEBUG_FILE" "$err_fifo"; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "FIFO debug path not properly refused (rc=$rc err=$(cat "$err_fifo"))"; return
  fi
  node -e '
    const fs = require("fs");
    const row = JSON.parse(fs.readFileSync(process.argv[1], "utf8").trim());
    if (row.id !== 13 || !row.result || row.result.ok !== true) {
      throw new Error("bridge did not answer after refusing FIFO debug path: " + JSON.stringify(row));
    }
  ' "$out_fifo" || {
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "bridge output check failed after FIFO refusal"; return
  }

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  pass "$name"
}

# 11n. Per-request MCP-Protocol-Version from _meta, allowlist, error/SSE initialize, debug redaction, permissions, write-failure
test_per_request_protocol_version_and_debug_hardening() {
  local name="bridge per-request _meta protocolVersion, allowlist, error/SSE init, debug redaction/perms/write-fail"
  local port_file="$T/sp.port" log_file="$T/sp.req.log" out_file="$T/sp.out" err_file="$T/sp.err"
  local srv_pid
  srv_pid=$(start_server stateless_proto "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  # 1(a)-(c): server/discover -> tools/list with _meta (no init), no _meta, and hostile/invalid _meta values
  : > "$log_file"
  local rc=0
  local long33="123456789012345678901234567890123"
  node -e '
    const long33 = process.argv[1];
    const msgs = [
      { jsonrpc: "2.0", id: 1, method: "server/discover", params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } } },
      { jsonrpc: "2.0", id: 2, method: "tools/list", params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } } },
      { jsonrpc: "2.0", id: 3, method: "tools/call", params: {} },
      { jsonrpc: "2.0", id: 4, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026\u0007" } } },
      { jsonrpc: "2.0", id: 5, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": long33 } } },
      { jsonrpc: "2.0", id: 6, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28\r\nX-Injected: 1" } } },
      { jsonrpc: "2.0", id: 7, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28\u0000" } } },
      { jsonrpc: "2.0", id: 8, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": null } } },
      { jsonrpc: "2.0", id: 9, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": ["2026-07-28"] } } },
      { jsonrpc: "2.0", id: 10, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": { v: "2026-07-28" } } } },
      { jsonrpc: "2.0", id: 11, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": "__proto__" } } },
    ];
    const lines = msgs.map((m) => JSON.stringify(m));
    lines.push("{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\",\"params\":{\"_meta\":{\"__proto__\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}}}");
    process.stdout.write(lines.join("\n") + "\n");
  ' "$long33" \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" market >"$out_file" 2>"$err_file" || rc=$?

  cat "$out_file" "$err_file" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "stateless _meta sequence exited $rc: $(cat "$err_file")"; return
  fi
  node -e '
    const fs = require("fs");
    const outs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (outs.length !== 12) throw new Error("expected 12 responses, got " + outs.length);
    for (const o of outs) {
      if (!o.result || o.result.ok !== true) throw new Error("expected ok response for id " + o.id + ": " + JSON.stringify(o));
    }
    const reqs = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 12) throw new Error("expected 12 requests, got " + reqs.length);
    if (reqs[0].protocolVersion !== "2026-07-28") throw new Error("server/discover missing header: " + JSON.stringify(reqs[0]));
    if (reqs[1].protocolVersion !== "2026-07-28") throw new Error("tools/list missing header: " + JSON.stringify(reqs[1]));
    for (let i = 2; i < 12; i++) {
      if (reqs[i].hasProtocolVersionHeader) throw new Error("req " + i + " unexpectedly sent MCP-Protocol-Version: " + JSON.stringify(reqs[i]));
      if (reqs[i].hasMcpMethodHeader || reqs[i].hasMcpNameHeader) throw new Error("req " + i + " unexpectedly sent modern headers: " + JSON.stringify(reqs[i]));
    }
  ' "$out_file" "$log_file" || {
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "per-request _meta check failed"; return
  }

  # Real Object.prototype pollution test: _meta lacks own property, must NOT send MCP-Protocol-Version
  : > "$log_file"
  local proto_preload="$T/proto-preload.cjs" out_pp="$T/sp-pp.out" err_pp="$T/sp-pp.err"
  cat > "$proto_preload" <<'EOF'
Object.prototype['io.modelcontextprotocol/protocolVersion'] = '2026-07-28';
EOF
  rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{}}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node -r "$proto_preload" "$BRIDGE" market >"$out_pp" 2>"$err_pp" || rc=$?
  cat "$out_pp" "$err_pp" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "prototype pollution _meta check exited $rc: $(cat "$err_pp")"; return
  fi
  node -e '
    const fs = require("fs");
    const outs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (outs.length !== 1 || !outs[0].result || outs[0].result.ok !== true) {
      throw new Error("expected ok response under Object.prototype pollution: " + JSON.stringify(outs));
    }
    const reqs = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 1 || reqs[0].hasProtocolVersionHeader || reqs[0].hasMcpMethodHeader || reqs[0].hasMcpNameHeader) {
      throw new Error("polluted Object.prototype leaked MCP-Protocol-Version header: " + JSON.stringify(reqs));
    }
  ' "$out_pp" "$log_file" || {
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "Object.prototype pollution _meta check failed"; return
  }

  # Hostile _meta protocolVersion values fall back to the initialize value when present
  : > "$log_file"
  local out_fb="$T/sp-fb.out" err_fb="$T/sp-fb.err"
  rc=0
  TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node -e '
      const { spawn } = require("child_process");
      const fs = require("fs");
      const readline = require("readline");
      const child = spawn(process.execPath, [process.argv[1], "market"], { stdio: ["pipe", "pipe", "pipe"] });
      const out = [];
      let errText = "";
      child.stderr.on("data", (d) => { errText += d.toString(); });
      const rl = readline.createInterface({ input: child.stdout });
      const msgs = [
        JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { proto: "2025-03-26" } }),
        JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28\r\nX-Injected: 1" } } }),
        JSON.stringify({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28\u0000" } } }),
        JSON.stringify({ jsonrpc: "2.0", id: 4, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": null } } }),
        JSON.stringify({ jsonrpc: "2.0", id: 5, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": ["2026-07-28"] } } }),
        JSON.stringify({ jsonrpc: "2.0", id: 6, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": { v: "2026-07-28" } } } }),
        JSON.stringify({ jsonrpc: "2.0", id: 7, method: "tools/call", params: { _meta: { "io.modelcontextprotocol/protocolVersion": "__proto__" } } }),
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"_meta\":{\"__proto__\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}}}",
      ];
      let idx = 0;
      child.stdin.write(msgs[idx++] + "\n");
      rl.on("line", (line) => {
        out.push(line);
        if (idx < msgs.length) child.stdin.write(msgs[idx++] + "\n");
        else child.stdin.end();
      });
      child.on("close", (code) => {
        fs.writeFileSync(process.argv[2], out.join("\n") + "\n");
        fs.writeFileSync(process.argv[3], errText);
        process.exit(code || 0);
      });
    ' "$BRIDGE" "$out_fb" "$err_fb" || rc=$?
  cat "$out_fb" "$err_fb" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "hostile _meta fallback exited $rc: $(cat "$err_fb")"; return
  fi
  node -e '
    const fs = require("fs");
    const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 8) throw new Error("expected 8 reqs, got " + reqs.length);
    for (let i = 1; i < 8; i++) {
      if (reqs[i].protocolVersion !== "2025-03-26") {
        throw new Error("req " + i + " did not fall back to initialize protocolVersion: " + JSON.stringify(reqs[i]));
      }
      if (reqs[i].hasMcpMethodHeader || reqs[i].hasMcpNameHeader) {
        throw new Error("req " + i + " unexpectedly sent modern headers: " + JSON.stringify(reqs[i]));
      }
    }
  ' "$log_file" || {
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "hostile _meta fallback check failed"; return
  }

  # 1(d) & 2(d): init with 2025\x07, init returning JSON-RPC error (JSON & SSE), init SSE without proto, init SSE with proto
  : > "$log_file"
  local out_init="$T/sp-init.out" err_init="$T/sp-init.err"
  rc=0
  TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node -e '
      const { spawn } = require("child_process");
      const fs = require("fs");
      const readline = require("readline");
      const child = spawn(process.execPath, [process.argv[1], "market"], { stdio: ["pipe", "pipe", "pipe"] });
      const out = [];
      let errText = "";
      child.stderr.on("data", (d) => { errText += d.toString(); });
      const rl = readline.createInterface({ input: child.stdout });
      const timer = setTimeout(() => {
        child.kill("SIGKILL");
        fs.writeFileSync(process.argv[2], out.join("\n"));
        fs.writeFileSync(process.argv[3], errText + "\nTIMED_OUT");
        process.exit(1);
      }, 2000);
      const msgs = [
        { jsonrpc: "2.0", id: 1, method: "initialize", params: { proto: "2025\u0007" } },
        { jsonrpc: "2.0", id: 2, method: "tools/call", params: {} },
        { jsonrpc: "2.0", id: 3, method: "initialize", params: { rpcError: true } },
        { jsonrpc: "2.0", id: 4, method: "tools/call", params: {} },
        { jsonrpc: "2.0", id: 5, method: "initialize", params: { sseError: true } },
        { jsonrpc: "2.0", id: 6, method: "tools/call", params: {} },
        { jsonrpc: "2.0", id: 7, method: "initialize", params: { sse: true, omitProto: true } },
        { jsonrpc: "2.0", id: 8, method: "tools/call", params: {} },
        { jsonrpc: "2.0", id: 9, method: "initialize", params: { sse: true, proto: "2025-03-26" } },
        { jsonrpc: "2.0", id: 10, method: "tools/call", params: {} },
      ];
      let idx = 0;
      child.stdin.write(JSON.stringify(msgs[idx++]) + "\n");
      rl.on("line", (line) => {
        out.push(line);
        if (idx < msgs.length) child.stdin.write(JSON.stringify(msgs[idx++]) + "\n");
        else child.stdin.end();
      });
      child.on("close", (code) => {
        clearTimeout(timer);
        fs.writeFileSync(process.argv[2], out.join("\n") + "\n");
        fs.writeFileSync(process.argv[3], errText);
        process.exit(code || 0);
      });
    ' "$BRIDGE" "$out_init" "$err_init" || rc=$?

  cat "$out_init" "$err_init" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "init edge-cases hung or exited $rc: $(cat "$err_init")"; return
  fi
  node -e '
    const fs = require("fs");
    const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 10) throw new Error("expected 10 reqs, got " + reqs.length);
    for (const idx of [1, 3, 5, 7]) {
      if (reqs[idx].hasProtocolVersionHeader) {
        throw new Error("req " + idx + " unexpectedly sent header: " + JSON.stringify(reqs[idx]));
      }
    }
    if (reqs[9].protocolVersion !== "2025-03-26") {
      throw new Error("req 9 after valid SSE init missing protocolVersion: " + JSON.stringify(reqs[9]));
    }
  ' "$log_file" || {
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "init allowlist / error / SSE check failed"; return
  }

  # 2(d) Debug write failure (fd closed under bridge) disables debugFd and does not affect client
  : > "$log_file"
  local wf_dbg="$T/wf-debug.jsonl" out_wf="$T/wf.out" err_wf="$T/wf.err" wf_calls="$T/wf.calls"
  : > "$wf_dbg"
  : > "$wf_calls"
  chmod 600 "$wf_dbg"
  printf '%s\n%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}' '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{}}' > "$T/in_wf"
  rc=0
  TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    MCP_BRIDGE_DEBUG_FILE="$wf_dbg" WF_CALL_LOG="$wf_calls" \
    node --input-type=module -e '
      import fs from "node:fs";
      import { pathToFileURL } from "node:url";
      const logFd = fs.openSync(process.env.WF_CALL_LOG, "a");
      const origWriteSync = fs.writeSync.bind(fs);
      let tripped = false;
      fs.writeSync = (fd, ...rest) => {
        if (typeof fd === "number" && fd > 2 && fd !== logFd) {
          origWriteSync(logFd, "call\n");
          if (!tripped) {
            tripped = true;
            try { fs.closeSync(fd); } catch {}
          }
        }
        return origWriteSync(fd, ...rest);
      };
      await import(pathToFileURL(process.argv[1]).href);
    ' "$BRIDGE" "market" < "$T/in_wf" >"$out_wf" 2>"$err_wf" || rc=$?
  cat "$out_wf" "$err_wf" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "debug-write failure bridge exited $rc: $(cat "$err_wf")"; return
  fi
  if [ -s "$err_wf" ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "debug-write failure wrote unexpected stderr: $(cat "$err_wf")"; return
  fi
  if [ -s "$wf_dbg" ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "debug file unexpectedly non-empty after closed fd"; return
  fi
  if [ "$(wc -l < "$wf_calls")" -ne 1 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "expected exactly 1 debug writeSync attempt before disabling debugFd, got $(wc -l < "$wf_calls")"; return
  fi
  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (lines.length !== 2 || !lines[0].result?.ok || !lines[1].result?.ok) {
      throw new Error("expected 2 ok responses despite debug write failure: " + JSON.stringify(lines));
    }
  ' "$out_wf" || {
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "debug write failure leaked to client"; return
  }

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true

  # 2(a) & 2(b): Redact Bearer and authorization value before 2000-char cap; refuse 0644; append 0600
  local d_port_file="$T/dp2.port" d_log_file="$T/dp2.req.log"
  srv_pid=$(start_server debug_proto "$d_port_file" "$d_log_file")
  port=$(cat "$d_port_file")
  url="http://127.0.0.1:$port/mcp"

  local dbg_644="$T/pre-644.jsonl" out_644="$T/dp644.out" err_644="$T/dp644.err"
  printf 'keep-644\n' > "$dbg_644"
  chmod 644 "$dbg_644"
  rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    MCP_BRIDGE_DEBUG_FILE="$dbg_644" \
    node "$BRIDGE" market >"$out_644" 2>"$err_644" || rc=$?
  local mode_644
  mode_644=$(stat -c '%a' "$dbg_644" 2>/dev/null || stat -f '%Lp' "$dbg_644")
  if [ "$rc" -ne 0 ] || [ "$mode_644" != "644" ] || [ "$(cat "$dbg_644")" != "keep-644" ] || [ "$(wc -l < "$err_644")" -ne 1 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "0644 debug file not properly refused (rc=$rc mode=$mode_644 err=$(cat "$err_644"))"; return
  fi

  local dbg_600="$T/pre-600.jsonl" out_600="$T/dp600.out" err_600="$T/dp600.err"
  printf '{"prior":true}\n' > "$dbg_600"
  chmod 600 "$dbg_600"
  rc=0
  printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"echoBearer":true}}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/list","params":{"echoCase":"nested_auth"}}' \
    '{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{"echoCase":"basic_scheme"}}' \
    '{"jsonrpc":"2.0","id":5,"method":"tools/list","params":{"echoCase":"bearer_quote_backslash_plain"}}' \
    '{"jsonrpc":"2.0","id":6,"method":"tools/list","params":{"echoCase":"bearer_quote_backslash_json"}}' \
    '{"jsonrpc":"2.0","id":7,"method":"tools/list","params":{"echoCase":"trunc_container"}}' \
    '{"jsonrpc":"2.0","id":8,"method":"tools/list","params":{"echoCase":"unquoted_multi"}}' \
    '{"jsonrpc":"2.0","id":9,"method":"tools/list","params":{"echoCase":"unquoted_multi_json"}}' \
    '{"jsonrpc":"2.0","id":10,"method":"tools/list","params":{"echoCase":"escaped_auth_plain"}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    MCP_BRIDGE_DEBUG_FILE="$dbg_600" \
    node "$BRIDGE" market >"$out_600" 2>"$err_600" || rc=$?
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "0600 append bridge exited $rc"; return
  fi

  local dbg_lit="$T/lit-600.jsonl" out_lit="$T/dplit.out" err_lit="$T/dplit.err"
  rm -f "$dbg_lit"
  rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":11,"method":"tools/list","params":{"echoCase":"active_literal"}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" STUB_TOKEN='ACTIVE+LIT(1)[x].*$?SEKRIT' \
    MCP_BRIDGE_DEBUG_FILE="$dbg_lit" \
    node "$BRIDGE" market >"$out_lit" 2>"$err_lit" || rc=$?
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "active-literal redaction bridge exited $rc"; return
  fi

  local dbg_short_a="$T/short-a-600.jsonl" out_short_a="$T/dpshorta.out" err_short_a="$T/dpshorta.err"
  rm -f "$dbg_short_a"
  rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":12,"method":"tools/list","params":{"echoCase":"short_token_order"}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" STUB_TOKEN='a' \
    MCP_BRIDGE_DEBUG_FILE="$dbg_short_a" \
    node "$BRIDGE" market >"$out_short_a" 2>"$err_short_a" || rc=$?
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "short-token (a) redaction bridge exited $rc"; return
  fi

  local dbg_short_ear="$T/short-ear-600.jsonl" out_short_ear="$T/dpshortear.out" err_short_ear="$T/dpshortear.err"
  rm -f "$dbg_short_ear"
  rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":13,"method":"tools/list","params":{"echoCase":"short_token_order"}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" STUB_TOKEN='ear' \
    MCP_BRIDGE_DEBUG_FILE="$dbg_short_ear" \
    node "$BRIDGE" market >"$out_short_ear" 2>"$err_short_ear" || rc=$?
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "$name" "short-token (ear) redaction bridge exited $rc"; return
  fi

  local dbg_jesc="$T/jesc-600.jsonl" out_jesc="$T/dpjesc.out" err_jesc="$T/dpjesc.err"
  rm -f "$dbg_jesc"
  local auth_json_esc
  auth_json_esc=$(node -e 'process.stdout.write(JSON.stringify({ Authorization: "Bearer act\"tok\\esc_99" }))')
  rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":14,"method":"tools/list","params":{"echoCase":"active_json_escaped"}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" STUB_AUTH_JSON="$auth_json_esc" \
    MCP_BRIDGE_DEBUG_FILE="$dbg_jesc" \
    node "$BRIDGE" market >"$out_jesc" 2>"$err_jesc" || rc=$?
  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$out_600" "$err_600" "$out_lit" "$err_lit" "$out_short_a" "$err_short_a" "$out_short_ear" "$err_short_ear" "$out_jesc" "$err_jesc" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then fail "$name" "active json-escaped redaction bridge exited $rc"; return; fi

  node -e '
    const fs = require("fs");
    const lines = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (lines.length !== 10 || lines[0].prior !== true) {
      throw new Error("expected prior row + 9 appended rows in 0600 file, got " + lines.length);
    }
    const errBody = lines[1].error;
    if (typeof errBody !== "string" || errBody.length !== 2000) {
      throw new Error("expected 2000-char redacted error body, got len=" + (errBody && errBody.length));
    }
    if (errBody.includes("sekrit-token") || errBody.includes("sekrit-auth-val")) {
      throw new Error("secret leaked into debug file: " + errBody.slice(0, 200));
    }
    if (!errBody.includes("[redacted]")) {
      throw new Error("missing [redacted] marker in debug error: " + errBody.slice(0, 200));
    }

    const nestedErr = lines[2].error;
    if (nestedErr.length !== 2000 || nestedErr.includes("SEKRIT_NESTED_AUTH_TOK") || !nestedErr.startsWith("{\"authorization\":\"[redacted]\",\"detail\":\"")) {
      throw new Error("nested authorization not properly redacted: " + nestedErr.slice(0, 120));
    }

    const basicErr = lines[3].error;
    for (const leaked of ["c2Vrcml0LWJhc2lj", "SEKRIT_CUSTOM_LINE", "custom-scheme"]) {
      if (basicErr.includes(leaked)) throw new Error("Basic/custom auth leaked: " + leaked);
    }
    if (!basicErr.includes("[redacted]\n[redacted]\nkeep=after_line")) {
      throw new Error("unexpected Basic/EOL redaction shape: " + JSON.stringify(basicErr.slice(0, 140)));
    }

    const qbPlain = lines[4].error;
    if (qbPlain.includes("qtok") || qbPlain.includes("tail_secret") || !qbPlain.startsWith("fail [redacted] after_tok ")) {
      throw new Error("Bearer quote/backslash plain redaction failed: " + qbPlain.slice(0, 120));
    }

    const qbJson = lines[5].error;
    if (qbJson.length !== 2000 || qbJson.includes("jqtok") || qbJson.includes("jtail_secret") || !qbJson.startsWith("{\"error\":\"fail [redacted]\",\"detail\":\"")) {
      throw new Error("Bearer quote/backslash JSON redaction failed: " + qbJson.slice(0, 120));
    }

    const truncErr = lines[6].error;
    if (truncErr.includes("SEKRIT_TRUNC_TOK") || truncErr !== "{\"authorization\":\"[redacted]\"") {
      throw new Error("truncated container redaction failed: " + JSON.stringify(truncErr));
    }

    const unqMulti = lines[7].error;
    if (unqMulti.includes("c2Vrcml0LW11bHRp") || unqMulti !== "\"authorization\":\"[redacted]\"\nkeep=after_multi\n") {
      throw new Error("unquoted multi-word plain redaction failed: " + JSON.stringify(unqMulti));
    }

    const unqMultiJson = lines[8].error;
    if (unqMultiJson.includes("c2Vrcml0LW11bHRp2") || unqMultiJson !== "{\"authorization\":\"[redacted]\"") {
      throw new Error("unquoted multi-word JSON redaction failed: " + JSON.stringify(unqMultiJson));
    }

    const escPlain = lines[9].error;
    if (escPlain.includes("c2Vrcml0LWVzY2FwZWQ=") || escPlain !== "upstream failed: [redacted]\nkeep=after_esc\n") {
      throw new Error("escaped auth plain redaction failed: " + JSON.stringify(escPlain));
    }

    const litLines = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (
      litLines.length !== 1 ||
      litLines[0].error.includes("ACTIVE+LIT(1)[x].*$?SEKRIT") ||
      !litLines[0].error.startsWith("token rejected: [redacted] near=ACTIVE+LIT(1)[x]e*$?SEKRIT in upstream")
    ) {
      throw new Error("active-token regex-escape literal redaction failed: " + JSON.stringify(litLines));
    }

    const shortALines = fs.readFileSync(process.argv[3], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (shortALines.length !== 1) throw new Error("expected 1 short-token (a) debug line: " + JSON.stringify(shortALines));
    const shortAErr = shortALines[0].error;
    if (
      shortAErr.includes("OTHER_SECRET_VAL") ||
      shortAErr.includes("OTHER_BEARER_TOK") ||
      !shortAErr.includes("\"[redacted]\",\"msg\":\"[redacted]\"")
    ) {
      throw new Error("short active token (a) ordering/marker preservation failed: " + shortAErr.slice(0, 140));
    }

    const shortEarLines = fs.readFileSync(process.argv[4], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (shortEarLines.length !== 1) throw new Error("expected 1 short-token (ear) debug line: " + JSON.stringify(shortEarLines));
    const shortEarErr = shortEarLines[0].error;
    if (
      shortEarErr.includes("OTHER_SECRET_VAL") ||
      shortEarErr.includes("OTHER_BEARER_TOK") ||
      !shortEarErr.startsWith("{\"authorization\":\"[redacted]\",\"msg\":\"[redacted]\",\"detail\":\"")
    ) {
      throw new Error("short active token (ear) ordering/marker preservation failed: " + shortEarErr.slice(0, 140));
    }

    const jescLines = fs.readFileSync(process.argv[5], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (
      jescLines.length !== 1 ||
      jescLines[0].error.replace(/\[redacted\]/g, "").includes("act") ||
      jescLines[0].error.includes("esc_99") ||
      jescLines[0].error !== "{\"error\":\"rejected [redacted] upstream\"}"
    ) {
      throw new Error("active jsonEscaped redaction failed: " + JSON.stringify(jescLines));
    }
  ' "$dbg_600" "$dbg_lit" "$dbg_short_a" "$dbg_short_ear" "$dbg_jesc" || { fail "$name" "0600 append / redaction hardening checks failed"; return; }

  pass "$name"
}

# 11o. Unowned-directory debug path is refused without writing outside temp dir; skips cleanly as root
test_debug_log_unowned_dir() {
  local name="bridge refuses debug file in unowned directory"
  local my_uid
  my_uid=$(id -u)
  if [ "$my_uid" -eq 0 ]; then
    printf 'SKIP: %s (running as root)\n' "$name"
    return
  fi

  local unowned_dir="" cand cand_uid
  for cand in / /etc /usr /var; do
    if [ -d "$cand" ]; then
      cand_uid=$(stat -c '%u' "$cand" 2>/dev/null || stat -f '%u' "$cand" 2>/dev/null || echo "$my_uid")
      if [ "$cand_uid" != "$my_uid" ]; then
        unowned_dir="$cand"
        break
      fi
    fi
  done
  if [ -z "$unowned_dir" ]; then
    printf 'SKIP: %s (no unowned directory found)\n' "$name"
    return
  fi

  local port_file="$T/ud.port" log_file="$T/ud.req.log" out_file="$T/ud.out" err_file="$T/ud.err"
  local srv_pid
  srv_pid=$(start_server stateless_proto "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local unowned_dbg="${unowned_dir%/}/agy-bridge-unowned-$$.jsonl"
  local rc=0
  printf '%s\n' '{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{}}' \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    MCP_BRIDGE_DEBUG_FILE="$unowned_dbg" \
    node "$BRIDGE" market >"$out_file" 2>"$err_file" || rc=$?

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true

  if [ "$rc" -ne 0 ] || [ -e "$unowned_dbg" ] || [ "$(wc -l < "$err_file")" -ne 1 ]; then
    fail "$name" "unowned dir debug path not properly refused (rc=$rc err=$(cat "$err_file"))"; return
  fi
  if ! grep -Fq "directory not owned by user" "$err_file"; then
    fail "$name" "unexpected stderr for unowned dir: $(cat "$err_file")"; return
  fi
  node -e '
    const fs = require("fs");
    const row = JSON.parse(fs.readFileSync(process.argv[1], "utf8").trim());
    if (row.id !== 12 || !row.result || row.result.ok !== true) {
      throw new Error("bridge did not answer after refusing unowned debug dir: " + JSON.stringify(row));
    }
  ' "$out_file" || { fail "$name" "bridge output check failed after unowned dir refusal"; return; }

  # Writable owned dir whose lstat uid differs from process uid (simulating an unowned symlink to an owned dir)
  # must still be refused before openSync creates the file (catches missing dirLstat.uid check even in writable dirs).
  local owned_dir="$T/owned-dbg-dir" out_ls="$T/ud-ls.out" err_ls="$T/ud-ls.err"
  local ls_dbg="$owned_dir/should-not-create.jsonl"
  mkdir -p "$owned_dir"
  chmod 700 "$owned_dir"
  rm -f "$ls_dbg"
  srv_pid=$(start_server stateless_proto "$port_file" "$log_file")
  port=$(cat "$port_file")
  url="http://127.0.0.1:$port/mcp"
  printf '%s\n' '{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{}}' > "$T/in_ls"
  rc=0
  TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    MCP_BRIDGE_DEBUG_FILE="$ls_dbg" TARGET_DBG_DIR="$owned_dir" \
    node --input-type=module -e '
      import fs from "node:fs";
      import { pathToFileURL } from "node:url";
      const origLstatSync = fs.lstatSync.bind(fs);
      const targetDir = process.env.TARGET_DBG_DIR;
      const otherUid = typeof process.getuid === "function" ? process.getuid() + 1 : 99999;
      fs.lstatSync = (p, ...rest) => {
        const st = origLstatSync(p, ...rest);
        if (p === targetDir) {
          return Object.assign(Object.create(Object.getPrototypeOf(st)), st, { uid: otherUid });
        }
        return st;
      };
      await import(pathToFileURL(process.argv[1]).href);
    ' "$BRIDGE" "market" < "$T/in_ls" >"$out_ls" 2>"$err_ls" || rc=$?
  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  if [ "$rc" -ne 0 ] || [ -e "$ls_dbg" ] || [ "$(wc -l < "$err_ls")" -ne 1 ] || ! grep -Fq "directory not owned by user" "$err_ls"; then
    fail "$name" "unowned dir lstat mismatch not refused in writable dir (rc=$rc exists=$(test -e "$ls_dbg" && echo yes || echo no) err=$(cat "$err_ls"))"; return
  fi
  node -e '
    const fs = require("fs");
    const row = JSON.parse(fs.readFileSync(process.argv[1], "utf8").trim());
    if (row.id !== 14 || !row.result || row.result.ok !== true) {
      throw new Error("bridge did not answer after lstat refusal: " + JSON.stringify(row));
    }
  ' "$out_ls" || { fail "$name" "bridge output check failed after lstat refusal"; return; }
  pass "$name"
}

# 11p. Modern 2026-07-28 Mcp-Method and Mcp-Name headers and legacy omission
test_modern_mcp_headers() {
  local port_file="$T/mh.port" log_file="$T/mh.req.log" out_file="$T/mh.out" err_file="$T/mh.err"
  local srv_pid
  srv_pid=$(start_server stateless_proto "$port_file" "$log_file")
  local port
  port=$(cat "$port_file")
  local url="http://127.0.0.1:$port/mcp"

  local meta='{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}'
  local non_ascii="tool-café-日本語"
  local lead_space=" spaced-tool"
  local b64_prefixed="=?base64?Zm9v?="
  local long_ok
  long_ok=$(node -e 'process.stdout.write("n".repeat(1024))')
  local long_non_ascii_ok
  long_non_ascii_ok=$(node -e 'process.stdout.write("é".repeat(1024))')
  local long_name
  long_name=$(node -e 'process.stdout.write("n".repeat(1025))')
  local long_non_ascii_bad
  long_non_ascii_bad=$(node -e 'process.stdout.write("é".repeat(1025))')
  local long_method="m1234567890123456789012345678901234567890123456789012345678901234"

  local rc=0
  node -e '
    const [metaJson, nonAscii, leadSpace, b64Prefixed, longOk, longNonAsciiOk, longName, longNonAsciiBad, longMethod] = process.argv.slice(1);
    const meta = JSON.parse(metaJson);
    const msgs = [
      { jsonrpc: "2.0", id: 1, method: "server/discover", params: { _meta: meta } },
      { jsonrpc: "2.0", id: 2, method: "tools/list", params: { _meta: meta } },
      { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "echo_tool", _meta: meta } },
      { jsonrpc: "2.0", id: 4, method: "resources/read", params: { uri: "res://items/42?v=1", _meta: meta } },
      { jsonrpc: "2.0", id: 5, method: "prompts/get", params: { name: "daily_brief", _meta: meta } },
      { jsonrpc: "2.0", id: 6, method: "tools/call", params: { name: nonAscii, _meta: meta } },
      { jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: leadSpace, _meta: meta } },
      { jsonrpc: "2.0", id: 8, method: "tools/call", params: { name: longName, _meta: meta } },
      { jsonrpc: "2.0", id: 9, method: "tools/call", params: { name: "bad\u0007name", _meta: meta } },
      { jsonrpc: "2.0", id: 10, method: "tools/call", params: { name: "bad\nname", _meta: meta } },
      { jsonrpc: "2.0", id: 11, method: "tools/call", params: { name: "bad\u007fname", _meta: meta } },
      { jsonrpc: "2.0", id: 12, method: "tools/call", params: { _meta: meta } },
      { jsonrpc: "2.0", id: 13, method: "tools/call", params: { name: 123, _meta: meta } },
      { jsonrpc: "2.0", id: 14, method: "bad method", params: { _meta: meta } },
      { jsonrpc: "2.0", id: 15, method: "bad$method", params: { _meta: meta } },
      { jsonrpc: "2.0", id: 16, method: longMethod, params: { _meta: meta } },
      { jsonrpc: "2.0", id: 17, method: "tools/call", params: { name: longOk, _meta: meta } },
      { jsonrpc: "2.0", id: 18, method: "tools/call", params: { name: longNonAsciiOk, _meta: meta } },
      { jsonrpc: "2.0", id: 19, method: "tools/call", params: { name: b64Prefixed, _meta: meta } },
      { jsonrpc: "2.0", id: 20, method: "tools/call", params: { name: "ok\uD83D\uDE00emoji", _meta: meta } },
      { jsonrpc: "2.0", id: 21, method: "tools/call", params: { name: longNonAsciiBad, _meta: meta } },
      { jsonrpc: "2.0", id: 22, method: "tools/call", params: { name: "", _meta: meta } },
      { jsonrpc: "2.0", id: 23, method: "prompts/get", params: { name: "", _meta: meta } },
      { jsonrpc: "2.0", id: 24, method: "resources/read", params: { uri: "", _meta: meta } },
      { jsonrpc: "2.0", id: 25, method: "resources/read", params: { _meta: meta } },
      { jsonrpc: "2.0", id: 26, method: "tools/call", params: { name: "bad\uD800name", _meta: meta } },
      { jsonrpc: "2.0", id: 27, method: "tools/call", params: { name: "bad\uDC00name", _meta: meta } },
      { jsonrpc: "2.0", method: "tools/call", params: { name: "", _meta: meta } },
    ];
    process.stdout.write(msgs.map((m) => JSON.stringify(m)).join("\n") + "\n");
  ' "$meta" "$non_ascii" "$lead_space" "$b64_prefixed" "$long_ok" "$long_non_ascii_ok" "$long_name" "$long_non_ascii_bad" "$long_method" \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node "$BRIDGE" market >"$out_file" 2>"$err_file" || rc=$?

  cat "$out_file" "$err_file" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "bridge modern Mcp-Method/Mcp-Name batch" "exited $rc: $(cat "$err_file")"; return
  fi

  local check_modern
  check_modern() {
    local tname="$1" js_expr="$2"
    if node -e '
      const fs = require("fs");
      const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
      const outs = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map((l) => JSON.parse(l));
      const [nonAscii, leadSpace, b64Prefixed, longOk, longNonAsciiOk] = process.argv.slice(3, 8);
      const decodeB64 = (hdr) => {
        const m = /^=\?base64\?([A-Za-z0-9+/=]+)\?=$/.exec(hdr || "");
        if (!m) throw new Error("expected =?base64?...?= header, got " + JSON.stringify(hdr));
        return Buffer.from(m[1], "base64").toString("utf8");
      };
      const reqById = new Map(reqs.map((r) => [r.id, r]));
      const outById = new Map(outs.map((o) => [o.id, o]));
      '"$js_expr"'
    ' "$log_file" "$out_file" "$non_ascii" "$lead_space" "$b64_prefixed" "$long_ok" "$long_non_ascii_ok"; then
      pass "$tname"
    else
      fail "$tname" "assertion failed"
    fi
  }

  check_modern "modern Mcp-Method on server/discover and tools/list" '
    if (reqs.length !== 11) throw new Error("expected 11 forwarded reqs, got " + reqs.length);
    if (reqById.get(1).protocolVersion !== "2026-07-28" || reqById.get(1).mcpMethod !== "server/discover") throw new Error("server/discover: " + JSON.stringify(reqById.get(1)));
    if (reqById.get(2).protocolVersion !== "2026-07-28" || reqById.get(2).mcpMethod !== "tools/list") throw new Error("tools/list: " + JSON.stringify(reqById.get(2)));
  '
  check_modern "modern Mcp-Name raw for tools/call params.name" '
    if (reqById.get(3).mcpMethod !== "tools/call" || reqById.get(3).mcpName !== "echo_tool") throw new Error(JSON.stringify(reqById.get(3)));
    if (reqById.get(17).mcpName !== longOk) throw new Error("1024-char ASCII name mismatch");
  '
  check_modern "modern Mcp-Name raw for resources/read params.uri" '
    if (reqById.get(4).mcpMethod !== "resources/read" || reqById.get(4).mcpName !== "res://items/42?v=1") throw new Error(JSON.stringify(reqById.get(4)));
  '
  check_modern "modern Mcp-Name raw for prompts/get params.name" '
    if (reqById.get(5).mcpMethod !== "prompts/get" || reqById.get(5).mcpName !== "daily_brief") throw new Error(JSON.stringify(reqById.get(5)));
  '
  check_modern "modern Mcp-Name base64 for non-ASCII, edge-space, emoji, and =?base64?-prefixed names" '
    if (decodeB64(reqById.get(6).mcpName) !== nonAscii) throw new Error("non-ASCII mismatch: " + reqById.get(6).mcpName);
    if (decodeB64(reqById.get(7).mcpName) !== leadSpace) throw new Error("leading-space mismatch: " + reqById.get(7).mcpName);
    if (decodeB64(reqById.get(18).mcpName) !== longNonAsciiOk) throw new Error("1024-char non-ASCII mismatch");
    if (reqById.get(19).mcpName === b64Prefixed || decodeB64(reqById.get(19).mcpName) !== b64Prefixed) {
      throw new Error("=?base64?-prefixed raw name was not base64-wrapped: " + reqById.get(19).mcpName);
    }
    if (decodeB64(reqById.get(20).mcpName) !== "ok\uD83D\uDE00emoji") throw new Error("valid surrogate pair mismatch");
  '
  check_modern "modern Mcp-Name omitted on tools/list and server/discover" '
    if (reqById.get(1).hasMcpNameHeader || reqById.get(2).hasMcpNameHeader) throw new Error("unexpected Mcp-Name on discover/list");
  '
  check_modern "modern mode refuses invalid Mcp-Method/Mcp-Name locally without upstream call" '
    const refusedIds = [8, 9, 10, 11, 12, 13, 14, 15, 16, 21, 22, 23, 24, 25, 26, 27];
    if (reqs.length !== 11) throw new Error("expected only 11 upstream requests, got " + reqs.length);
    if (outs.length !== 27) throw new Error("expected 27 client outputs (no response for notification), got " + outs.length);
    for (const id of refusedIds) {
      if (reqById.has(id)) throw new Error("refused id " + id + " reached upstream: " + JSON.stringify(reqById.get(id)));
      const resp = outById.get(id);
      if (!resp || resp.id !== id || !resp.error || resp.error.code !== -32602 ||
          resp.error.message !== "invalid Mcp-Method/Mcp-Name; refused locally") {
        throw new Error("bad local refusal response for id " + id + ": " + JSON.stringify(resp));
      }
    }
  '

  # Valid request after locally refused notification releases orderGate without hanging
  : > "$log_file"
  local ord_out="$T/mh-ord.out" ord_err="$T/mh-ord.err"
  rc=0
  TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node -e '
      const { spawn } = require("child_process");
      const fs = require("fs");
      const meta = JSON.parse(process.argv[4]);
      const child = spawn(process.execPath, [process.argv[1], "market"], { stdio: ["pipe", "pipe", "pipe"] });
      let outText = "";
      let errText = "";
      child.stdout.on("data", (d) => { outText += d.toString(); });
      child.stderr.on("data", (d) => { errText += d.toString(); });
      const timer = setTimeout(() => {
        child.kill("SIGKILL");
        fs.writeFileSync(process.argv[2], outText);
        fs.writeFileSync(process.argv[3], errText + "\nTIMED_OUT");
        process.exit(1);
      }, 2000);
      child.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "tools/call", params: { name: "", _meta: meta } }) + "\n");
      child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: 99, method: "tools/call", params: { name: "after_refused_notif", _meta: meta } }) + "\n");
      child.stdin.end();
      child.on("close", (code) => {
        clearTimeout(timer);
        fs.writeFileSync(process.argv[2], outText);
        fs.writeFileSync(process.argv[3], errText);
        process.exit(code || 0);
      });
    ' "$BRIDGE" "$ord_out" "$ord_err" "$meta" || rc=$?
  cat "$ord_out" "$ord_err" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "modern valid request after refused notification" "hung or exited $rc: $(cat "$ord_err")"; return
  elif node -e '
    const fs = require("fs");
    const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    const outs = fs.readFileSync(process.argv[2], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 1 || reqs[0].id !== 99 || reqs[0].mcpName !== "after_refused_notif") {
      throw new Error("unexpected upstream requests: " + JSON.stringify(reqs));
    }
    if (outs.length !== 1 || outs[0].id !== 99 || !outs[0].result || outs[0].result.ok !== true) {
      throw new Error("unexpected stdout responses: " + JSON.stringify(outs));
    }
  ' "$log_file" "$ord_out"; then
    pass "modern valid request after refused notification"
  else
    fail "modern valid request after refused notification" "assertion failed"
  fi

  # Legacy initialize flow (no _meta protocolVersion) sends neither Mcp-Method nor Mcp-Name
  : > "$log_file"
  local leg_out="$T/mh-leg.out" leg_err="$T/mh-leg.err"
  rc=0
  TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" \
    node -e '
      const { spawn } = require("child_process");
      const fs = require("fs");
      const readline = require("readline");
      const child = spawn(process.execPath, [process.argv[1], "market"], { stdio: ["pipe", "pipe", "pipe"] });
      const out = [];
      let errText = "";
      child.stderr.on("data", (d) => { errText += d.toString(); });
      const rl = readline.createInterface({ input: child.stdout });
      const msgs = [
        { jsonrpc: "2.0", id: 1, method: "initialize", params: { proto: "2026-07-28" } },
        { jsonrpc: "2.0", id: 2, method: "tools/list", params: {} },
        { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "echo_tool" } },
        { jsonrpc: "2.0", id: 4, method: "resources/read", params: { uri: "res://items/42" } },
        { jsonrpc: "2.0", id: 5, method: "prompts/get", params: { name: "daily_brief" } },
      ];
      let idx = 0;
      child.stdin.write(JSON.stringify(msgs[idx++]) + "\n");
      rl.on("line", (line) => {
        out.push(line);
        if (idx < msgs.length) child.stdin.write(JSON.stringify(msgs[idx++]) + "\n");
        else child.stdin.end();
      });
      child.on("close", (code) => {
        fs.writeFileSync(process.argv[2], out.join("\n") + "\n");
        fs.writeFileSync(process.argv[3], errText);
        process.exit(code || 0);
      });
    ' "$BRIDGE" "$leg_out" "$leg_err" || rc=$?

  cat "$leg_out" "$leg_err" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    kill "$srv_pid" 2>/dev/null || true; wait "$srv_pid" 2>/dev/null || true
    fail "legacy initialize flow sends neither Mcp-Method nor Mcp-Name" "exited $rc: $(cat "$leg_err")"; return
  fi
  if node -e '
    const fs = require("fs");
    const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 5) throw new Error("expected 5 reqs, got " + reqs.length);
    for (let i = 0; i < reqs.length; i++) {
      if (reqs[i].hasMcpMethodHeader || reqs[i].hasMcpNameHeader) {
        throw new Error("legacy req " + i + " unexpectedly sent modern header: " + JSON.stringify(reqs[i]));
      }
      if (i > 0 && reqs[i].protocolVersion !== "2026-07-28") {
        throw new Error("legacy req " + i + " missing session protocolVersion: " + JSON.stringify(reqs[i]));
      }
    }
  ' "$log_file"; then
    pass "legacy initialize flow sends neither Mcp-Method nor Mcp-Name"
  else
    fail "legacy initialize flow sends neither Mcp-Method nor Mcp-Name" "assertion failed"
  fi

  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true

  # Verify 401 retry preserves Mcp-Method and Mcp-Name
  local r_port_file="$T/mhr.port" r_log_file="$T/mhr.req.log" r_out="$T/mhr.out" r_err="$T/mhr.err" r_cnt="$T/mhr.cnt"
  rm -f "$r_cnt"
  srv_pid=$(start_server 401once "$r_port_file" "$r_log_file")
  port=$(cat "$r_port_file")
  url="http://127.0.0.1:$port/mcp"
  rc=0
  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"retry_tool\",\"_meta\":$meta}}" \
  | TILORI_AGENT=keel TILORI_MARKET_URL="$url" MCP_BRIDGE_ALLOW_HTTP_LOCALHOST=1 \
    TILORI_AGENT_BIN="$STUB_TA" EXPECTED_AGENT=keel EXPECTED_URL="$url" STUB_MODE=rotate STUB_COUNT_FILE="$r_cnt" \
    node "$BRIDGE" market >"$r_out" 2>"$r_err" || rc=$?
  kill "$srv_pid" 2>/dev/null || true
  wait "$srv_pid" 2>/dev/null || true
  cat "$r_out" "$r_err" >> "$SECRETS_LOG"
  if [ "$rc" -ne 0 ]; then
    fail "modern Mcp-Method/Mcp-Name preserved on 401 retry" "exited $rc: $(cat "$r_err")"; return
  fi
  if node -e '
    const fs = require("fs");
    const reqs = fs.readFileSync(process.argv[1], "utf8").trim().split("\n").map((l) => JSON.parse(l));
    if (reqs.length !== 2) throw new Error("expected 2 reqs (initial + retry), got " + reqs.length);
    for (const r of reqs) {
      if (r.mcpMethod !== "tools/call" || r.mcpName !== "retry_tool" || r.protocolVersion !== "2026-07-28") {
        throw new Error("missing modern headers: " + JSON.stringify(r));
      }
    }
  ' "$r_log_file"; then
    pass "modern Mcp-Method/Mcp-Name preserved on 401 retry"
  else
    fail "modern Mcp-Method/Mcp-Name preserved on 401 retry" "assertion failed"
  fi
}

# 12. No secret key ever appears in bridge stdout or stderr
test_no_secrets_leaked() {
  local name="bridge never prints keys or stub output to stdout/stderr"
  local pat
  for pat in "FAKE_SECRET_KEY_12345" "KEY_OLD" "KEY_NEW" 'ACTIVE+LIT(1)[x].*$?SEKRIT' 'act"tok\esc_99' "LEAKED_STUB_SECRET_DO_NOT_LOG" "Authorization"; do
    if grep -Fq "$pat" "$SECRETS_LOG"; then
      fail "$name" "found forbidden string '$pat' in bridge output"
      return
    fi
  done
  pass "$name"
}

test_invalid_mode
test_invalid_agent
test_bad_url
test_tls_refusal
test_roundtrip_and_sse
test_market_paired
test_session_404
test_401_refetch
test_headers_stub_failure
test_oversized_body
test_body_limit_paths
test_tls_untrusted_cert
test_timeout
test_bad_json_line
test_init_clears_session
test_no_duplicate_errors
test_unmatched_response_ids
test_redirect
test_empty_batch
test_flush_before_exit
test_per_request_matching
test_nested_arrays_dropped
test_initialize_serialized_and_2xx_session
test_202_client_response
test_tools_list_strips_output_schema
test_debug_log_and_protocol_version
test_per_request_protocol_version_and_debug_hardening
test_debug_log_unowned_dir
test_modern_mcp_headers
test_no_secrets_leaked

printf '\nagy-bridge: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
