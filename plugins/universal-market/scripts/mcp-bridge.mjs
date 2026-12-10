#!/usr/bin/env node
// Vendored unchanged from agent-team-kit agy/mcp-bridge.mjs at commit
// b8ca6ab, apart from this header comment. Run it through
// scripts/agy-mcp.sh, which sets TILORI_AGENT, TILORI_MCP_URL or
// TILORI_MARKET_URL, and TILORI_AGENT_BIN (run-agent.sh, which gives the key
// to the configured URL only). It holds no key itself.
// Stdio-to-streamable-HTTP MCP bridge for one Tilori/Universal Market agent.
// Usage: node agy/mcp-bridge.mjs <tilori|market>

import { execFile } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import os from 'node:os';
import path from 'node:path';
import { StringDecoder } from 'node:string_decoder';

const AGENT_RE = /^[a-z0-9](?:[a-z0-9-]{0,22}[a-z0-9])?$/;
const AUTH_RE = /^Bearer [^\s\r\n]+$/;
const PROTOCOL_VERSION_RE = /^[0-9A-Za-z._-]{1,32}$/;
const METHOD_RE = /^[A-Za-z0-9._/-]{1,64}$/;
const RAW_NAME_RE = /^[\x21-\x7e](?:[\x20-\x7e]{0,1022}[\x21-\x7e])?$/;
const CTRL_CHAR_RE = /[\x00-\x1f\x7f]/;
const MAX_BODY_BYTES = 8 * 1024 * 1024;
const HEADER_TIMEOUT_MS = 10_000;
const DEFAULT_REQUEST_TIMEOUT_MS = 60_000;
const MAX_DEBUG_ERROR_CHARS = 2000;
const MAX_DEBUG_ERROR_BYTES = 8192;

function parseTimeoutMs() {
  const raw = process.env.MCP_BRIDGE_TIMEOUT_MS;
  if (!raw) return DEFAULT_REQUEST_TIMEOUT_MS;
  if (!/^\d+$/.test(raw)) return DEFAULT_REQUEST_TIMEOUT_MS;
  const n = Number(raw);
  if (!Number.isSafeInteger(n) || n <= 0) return DEFAULT_REQUEST_TIMEOUT_MS;
  return n;
}

function logErr(msg) {
  process.stderr.write(`mcp-bridge: ${msg}\n`);
}

function validateTargetUrl(rawUrl, allowHttpLocalhost) {
  if (typeof rawUrl !== 'string' || rawUrl.length === 0) return null;
  if (/[\s\r\n\0?#]/.test(rawUrl)) return null;
  let parsed;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return null;
  }
  if (parsed.username !== '' || parsed.password !== '') return null;
  if (parsed.search !== '' || parsed.hash !== '') return null;
  // Reject bare userinfo like https://@example.com where username/password are empty.
  const afterScheme = rawUrl.slice(parsed.protocol.length + 2);
  const authorityEnd = afterScheme.indexOf('/');
  const authority = authorityEnd === -1 ? afterScheme : afterScheme.slice(0, authorityEnd);
  if (authority.includes('@')) return null;

  if (parsed.protocol === 'https:') {
    return parsed;
  }
  if (
    allowHttpLocalhost &&
    parsed.protocol === 'http:' &&
    parsed.hostname === '127.0.0.1' &&
    parsed.port !== ''
  ) {
    return parsed;
  }
  return null;
}

const args = process.argv.slice(2);
if (args.length !== 1 || (args[0] !== 'tilori' && args[0] !== 'market')) {
  logErr('usage: node agy/mcp-bridge.mjs <tilori|market>');
  process.exit(2);
}
const mode = args[0];

if (process.env.NODE_TLS_REJECT_UNAUTHORIZED === '0') {
  logErr('refusing to start with NODE_TLS_REJECT_UNAUTHORIZED=0');
  process.exit(2);
}

const agent = process.env.TILORI_AGENT;
if (typeof agent !== 'string' || !AGENT_RE.test(agent)) {
  logErr('missing or invalid TILORI_AGENT');
  process.exit(2);
}

const urlEnvName = mode === 'tilori' ? 'TILORI_MCP_URL' : 'TILORI_MARKET_URL';
const allowHttpLocalhost = process.env.MCP_BRIDGE_ALLOW_HTTP_LOCALHOST === '1';
const targetUrl = validateTargetUrl(process.env[urlEnvName], allowHttpLocalhost);
if (!targetUrl) {
  logErr(`missing or invalid ${urlEnvName}`);
  process.exit(2);
}

const REQUEST_TIMEOUT_MS = parseTimeoutMs();
const tiloriAgentBin =
  process.env.TILORI_AGENT_BIN ||
  path.join(os.homedir(), '.claude', 'plugins', 'data', 'universal-market-tilori-claude', 'tilori-agent');
const noKeyMessage = `tilori: no key for agent ${agent} at this server`;

function openDebugLog() {
  const rawPath = process.env.MCP_BRIDGE_DEBUG_FILE;
  if (!rawPath) return null;
  if (!path.isAbsolute(rawPath)) {
    logErr('refusing non-absolute MCP_BRIDGE_DEBUG_FILE');
    return null;
  }
  const dir = path.dirname(rawPath);
  const uid = typeof process.getuid === 'function' ? process.getuid() : null;
  try {
    const dirLstat = fs.lstatSync(dir);
    const dirStat = fs.statSync(dir);
    if (!dirStat.isDirectory() || (uid !== null && (dirStat.uid !== uid || dirLstat.uid !== uid))) {
      logErr('refusing MCP_BRIDGE_DEBUG_FILE in directory not owned by user');
      return null;
    }
    try {
      const targetStat = fs.lstatSync(rawPath);
      if (targetStat.isSymbolicLink() || !targetStat.isFile()) {
        logErr('refusing symlink or non-regular MCP_BRIDGE_DEBUG_FILE');
        return null;
      }
    } catch (err) {
      if (!err || err.code !== 'ENOENT') {
        logErr('refusing unreadable MCP_BRIDGE_DEBUG_FILE');
        return null;
      }
    }
    const flags =
      fs.constants.O_WRONLY |
      fs.constants.O_CREAT |
      fs.constants.O_APPEND |
      (fs.constants.O_NOFOLLOW || 0) |
      (fs.constants.O_NONBLOCK || 0);
    const fd = fs.openSync(rawPath, flags, 0o600);
    let fdStat;
    try {
      fdStat = fs.fstatSync(fd);
    } catch {
      try {
        fs.closeSync(fd);
      } catch {
        // ignore
      }
      logErr('failed to stat MCP_BRIDGE_DEBUG_FILE');
      return null;
    }
    if (!fdStat.isFile() || (uid !== null && fdStat.uid !== uid) || (fdStat.mode & 0o077) !== 0) {
      try {
        fs.closeSync(fd);
      } catch {
        // ignore
      }
      logErr('refusing MCP_BRIDGE_DEBUG_FILE with unsafe type, ownership, or permissions');
      return null;
    }
    return fd;
  } catch {
    logErr('failed to open MCP_BRIDGE_DEBUG_FILE');
    return null;
  }
}

let debugFd = openDebugLog();
let authHeader = null;
let inflightHeaderFetch = null;
let sessionId = null;
let protocolVersion = null;

function execHeadersOnce(cmd, cmdArgs) {
  return new Promise((resolve, reject) => {
    execFile(
      cmd,
      cmdArgs,
      { timeout: HEADER_TIMEOUT_MS, maxBuffer: 64 * 1024, encoding: 'utf8', shell: false },
      (err, stdout) => {
        if (err) {
          reject(err);
          return;
        }
        resolve(stdout);
      },
    );
  });
}

async function fetchAuthHeaderFromCli() {
  const cliArgs = ['headers', '--agent', agent, '--server-url', targetUrl.toString()];
  let stdout;
  try {
    stdout = await execHeadersOnce(tiloriAgentBin, cliArgs);
  } catch (err) {
    if (err && (err.code === 'EACCES' || err.code === 'ENOEXEC')) {
      try {
        stdout = await execHeadersOnce('sh', [tiloriAgentBin, ...cliArgs]);
      } catch {
        return null;
      }
    } else {
      return null;
    }
  }

  let parsed;
  try {
    parsed = JSON.parse(String(stdout).trim());
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
  if (typeof parsed.Authorization !== 'string' || !AUTH_RE.test(parsed.Authorization)) {
    return null;
  }
  return parsed.Authorization;
}

async function ensureAuthHeader(staleHeader = undefined) {
  if (staleHeader === undefined && authHeader !== null) {
    return authHeader;
  }
  if (staleHeader !== undefined && authHeader !== null && authHeader !== staleHeader) {
    return authHeader;
  }
  if (!inflightHeaderFetch) {
    inflightHeaderFetch = (async () => {
      const fresh = await fetchAuthHeaderFromCli();
      authHeader = fresh;
      return fresh;
    })().finally(() => {
      inflightHeaderFetch = null;
    });
  }
  return inflightHeaderFetch;
}

function writeJsonLine(obj) {
  if (process.stdout.destroyed || process.stdout.writableEnded) return;
  try {
    process.stdout.write(`${JSON.stringify(obj)}\n`);
  } catch {
    // Ignore broken stdout pipe during shutdown.
  }
}

function sendJsonRpcError(id, code, message) {
  writeJsonLine({ jsonrpc: '2.0', id, error: { code, message } });
}

function collectUpstreamMessages(parsed, out) {
  if (Array.isArray(parsed)) {
    for (const item of parsed) {
      if (Array.isArray(item)) {
        logErr('dropped nested array in upstream batch');
      } else if (item && typeof item === 'object') {
        out.push(item);
      }
    }
    return true;
  }
  if (parsed && typeof parsed === 'object') {
    out.push(parsed);
    return true;
  }
  return false;
}

function stripToolOutputSchemas(m) {
  // Drop large outputSchema blocks that can exceed client tools/list limits; agy only needs inputSchema.
  const result = m.result;
  if (!result || typeof result !== 'object' || Array.isArray(result)) return;
  if (!Array.isArray(result.tools)) return;
  for (const tool of result.tools) {
    if (tool && typeof tool === 'object' && !Array.isArray(tool)) {
      delete tool.outputSchema;
    }
  }
}

function emitUpstreamMessage(m, entry) {
  if (!m || typeof m !== 'object' || Array.isArray(m)) return;
  const hasId = Object.prototype.hasOwnProperty.call(m, 'id') && m.id !== undefined;
  const isResponse = hasId && typeof m.method !== 'string';
  if (isResponse) {
    if (!entry || !entry.expectsResponse || entry.answered || m.id !== entry.id) {
      logErr('dropped upstream response with unmatched id');
      return;
    }
    entry.answered = true;
    if (
      entry.method === 'initialize' &&
      m.result &&
      typeof m.result === 'object' &&
      !Array.isArray(m.result) &&
      typeof m.result.protocolVersion === 'string' &&
      PROTOCOL_VERSION_RE.test(m.result.protocolVersion)
    ) {
      protocolVersion = m.result.protocolVersion;
    }
    if (entry.method === 'tools/list') {
      stripToolOutputSchemas(m);
    }
  }
  writeJsonLine(m);
}

function sendErrorOnce(entry, code, message) {
  if (!entry || !entry.expectsResponse || entry.answered) return;
  entry.answered = true;
  sendJsonRpcError(entry.id, code, message);
}

function redactActiveAuth(text, currentAuth) {
  if (typeof currentAuth !== 'string' || currentAuth.length === 0) return text;
  const targetSet = new Set([currentAuth]);
  const m = /^\S+\s+(.+)$/.exec(currentAuth);
  if (m && m[1].length > 0) {
    targetSet.add(m[1]);
    const jsonEscaped = JSON.stringify(m[1]).slice(1, -1);
    if (jsonEscaped !== m[1]) targetSet.add(jsonEscaped);
  }
  const targets = [...targetSet].sort((a, b) => b.length - a.length);
  const esc = targets.map((s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('|');
  const re = new RegExp(esc, 'g');
  // Preserve existing [redacted] markers so short tokens (e.g. "a", "red") cannot mangle them.
  return text
    .split('[redacted]')
    .map((seg) => seg.replace(re, '[redacted]'))
    .join('[redacted]');
}

const JSON_PRIMITIVE_RE = /(?:null|true|false|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?)(?=[ \t]*(?:[,}\]\r\n]|$))/y;

function scanJsonValueEnd(text, start) {
  if (start >= text.length) return text.length;
  const ch = text[start];
  if (ch === '"') {
    for (let i = start + 1; i < text.length; i++) {
      if (text[i] === '\\') {
        i++;
      } else if (text[i] === '"') {
        return i + 1;
      }
    }
    return text.length;
  }
  if (ch === '{' || ch === '[') {
    let depth = 0;
    let inString = false;
    for (let i = start; i < text.length; i++) {
      const c = text[i];
      if (inString) {
        if (c === '\\') {
          i++;
        } else if (c === '"') {
          inString = false;
        }
      } else if (c === '"') {
        inString = true;
      } else if (c === '{' || c === '[') {
        depth++;
      } else if (c === '}' || c === ']') {
        depth--;
        if (depth === 0) return i + 1;
      }
    }
    // Truncated/unbalanced container: redact through end of text so inner tokens cannot leak.
    return text.length;
  }
  JSON_PRIMITIVE_RE.lastIndex = start;
  const prim = JSON_PRIMITIVE_RE.exec(text);
  if (prim) return start + prim[0].length;
  // Malformed unquoted value: redact through EOL so multi-word credentials cannot leak.
  let end = start;
  while (end < text.length && text[end] !== '\r' && text[end] !== '\n') {
    end++;
  }
  return end;
}

function redactJsonAuthorizationValues(text) {
  const re = /"authorization"\s*:/gi;
  let out = '';
  let cursor = 0;
  let m;
  while ((m = re.exec(text)) !== null) {
    const keyEnd = m.index + m[0].length;
    let valStart = keyEnd;
    while (valStart < text.length && /\s/.test(text[valStart])) {
      valStart++;
    }
    const valEnd = scanJsonValueEnd(text, valStart);
    out += text.slice(cursor, keyEnd) + '"[redacted]"';
    cursor = valEnd;
    re.lastIndex = valEnd;
  }
  return out + text.slice(cursor);
}

function redactPlainSegment(seg, inJsonString) {
  // Do not stop Bearer redaction at " or \; in JSON strings the enclosing string boundary caps the match.
  let out = seg.replace(/Bearer\s+\S+/gi, '[redacted]');
  // Outside JSON strings, still match escaped \"authorization\" while ignoring unescaped "authorization":".
  const authRe = inJsonString
    ? /(^|[^A-Za-z0-9_])(?:\\")?authorization(?:\\")?\s*:[^\r\n]*/gi
    : /(^|[^A-Za-z0-9_])(?:\\"authorization(?:\\")?|(?<!")authorization)\s*:[^\r\n]*/gi;
  out = out.replace(authRe, (match, prefix) => `${prefix}[redacted]`);
  return out;
}

function redactAuthSchemes(text) {
  const trimmed = text.trimStart();
  if (!trimmed.startsWith('{') && !trimmed.startsWith('[')) {
    return redactPlainSegment(text, false);
  }
  let out = '';
  let gapStart = 0;
  let i = 0;
  while (i < text.length) {
    if (text[i] === '"') {
      if (i > gapStart) {
        out += redactPlainSegment(text.slice(gapStart, i), false);
      }
      const contentStart = i + 1;
      let j = contentStart;
      let closed = false;
      while (j < text.length) {
        if (text[j] === '\\') {
          j += 2;
        } else if (text[j] === '"') {
          closed = true;
          break;
        } else {
          j++;
        }
      }
      const contentEnd = closed ? j : text.length;
      out += '"' + redactPlainSegment(text.slice(contentStart, contentEnd), true) + (closed ? '"' : '');
      i = closed ? j + 1 : text.length;
      gapStart = i;
    } else {
      i++;
    }
  }
  if (gapStart < text.length) {
    out += redactPlainSegment(text.slice(gapStart), false);
  }
  return out;
}

function redactDebugError(text, currentAuth) {
  // Run active-token literal redaction last so short tokens cannot rewrite "authorization" or "Bearer" keys first.
  let out = redactJsonAuthorizationValues(text);
  out = redactAuthSchemes(out);
  return redactActiveAuth(out, currentAuth);
}

function httpPostOnce(bodyStr, currentAuth, currentSessionId, currentProtocolVersion, modernHeaders, entry) {
  return new Promise((resolve) => {
    const client = targetUrl.protocol === 'https:' ? https : http;
    const headers = {
      'Content-Type': 'application/json',
      'Content-Length': Buffer.byteLength(bodyStr, 'utf8'),
      Accept: 'application/json, text/event-stream',
      Authorization: currentAuth,
    };
    if (mode === 'market') {
      headers['X-UM-Paired'] = '1';
    }
    if (currentSessionId) {
      headers['Mcp-Session-Id'] = currentSessionId;
    }
    if (currentProtocolVersion) {
      headers['MCP-Protocol-Version'] = currentProtocolVersion;
    }
    if (modernHeaders) {
      if (modernHeaders.method) {
        headers['Mcp-Method'] = modernHeaders.method;
      }
      if (modernHeaders.name) {
        headers['Mcp-Name'] = modernHeaders.name;
      }
    }

    let settled = false;
    let req = null;
    let resRef = null;
    let timer = null;

    const finish = (outcome) => {
      if (settled) return;
      settled = true;
      if (timer) {
        clearTimeout(timer);
        timer = null;
      }
      resolve(outcome);
    };

    timer = setTimeout(() => {
      if (resRef && !resRef.destroyed) resRef.destroy();
      if (req && !req.destroyed) req.destroy();
      finish({ kind: 'timeout' });
    }, REQUEST_TIMEOUT_MS);

    try {
      req = client.request(
        targetUrl,
        {
          method: 'POST',
          headers,
        },
        (res) => {
          resRef = res;
          const status = res.statusCode || 0;
          const rawSession = res.headers['mcp-session-id'];
          const respSessionId = Array.isArray(rawSession) ? rawSession[0] : rawSession;
          const rawCt = res.headers['content-type'] || '';
          const contentType = String(rawCt).split(';', 1)[0].trim().toLowerCase();

          if (status === 401) {
            res.resume();
            res.on('end', () => finish({ kind: 'unauthorized', status }));
            res.on('error', () => finish({ kind: 'unauthorized', status }));
            return;
          }

          if (status === 404 && currentSessionId) {
            res.resume();
            res.on('end', () => finish({ kind: 'session-expired', status, sentSessionId: currentSessionId }));
            res.on('error', () => finish({ kind: 'session-expired', status, sentSessionId: currentSessionId }));
            return;
          }

          if (status < 200 || status >= 300) {
            let bytes = 0;
            let errBytes = 0;
            const errChunks = [];
            res.on('data', (chunk) => {
              bytes += chunk.length;
              if (bytes > MAX_BODY_BYTES) {
                res.destroy();
                finish({ kind: 'overflow', status });
                return;
              }
              // Cap buffered error text early so large upstream error pages never bloat memory.
              if (errBytes < MAX_DEBUG_ERROR_BYTES) {
                const remaining = MAX_DEBUG_ERROR_BYTES - errBytes;
                const slice = chunk.length > remaining ? chunk.subarray(0, remaining) : chunk;
                errChunks.push(slice);
                errBytes += slice.length;
              }
            });
            res.on('end', () => {
              const errorBody = redactDebugError(Buffer.concat(errChunks).toString('utf8'), currentAuth).slice(
                0,
                MAX_DEBUG_ERROR_CHARS,
              );
              finish({ kind: 'http-error', status, errorBody });
            });
            res.on('error', () => finish({ kind: 'network-error', status }));
            return;
          }

          if (respSessionId && typeof respSessionId === 'string') {
            sessionId = respSessionId;
          }

          if (status === 202) {
            let bytes = 0;
            const chunks = [];
            res.on('data', (chunk) => {
              bytes += chunk.length;
              if (bytes > MAX_BODY_BYTES) {
                res.destroy();
                finish({ kind: 'overflow', status });
                return;
              }
              chunks.push(chunk);
            });
            res.on('end', () => {
              finish({ kind: 'accepted', status, body: Buffer.concat(chunks).toString('utf8') });
            });
            res.on('error', () => finish({ kind: 'network-error', status }));
            return;
          }

          if (contentType === 'text/event-stream') {
            let bytes = 0;
            const decoder = new StringDecoder('utf8');
            let textBuf = '';
            let dataLines = [];
            const messages = [];

            const flushEvent = () => {
              if (dataLines.length === 0) return;
              const joined = dataLines.join('\n').trim();
              const linesCopy = dataLines;
              dataLines = [];
              if (!joined || joined === '[DONE]') return;
              try {
                const parsed = JSON.parse(joined);
                collectUpstreamMessages(parsed, messages);
              } catch {
                if (linesCopy.length > 1) {
                  for (const l of linesCopy) {
                    const trimmed = l.trim();
                    if (!trimmed || trimmed === '[DONE]') continue;
                    try {
                      const p = JSON.parse(trimmed);
                      collectUpstreamMessages(p, messages);
                    } catch {
                      logErr('invalid JSON in SSE event');
                    }
                  }
                } else {
                  logErr('invalid JSON in SSE event');
                }
              }
            };

            const processLine = (line) => {
              if (line === '') {
                flushEvent();
                return;
              }
              if (line.startsWith(':')) return;
              if (line.startsWith('data:')) {
                let val = line.slice(5);
                if (val.startsWith(' ')) val = val.slice(1);
                dataLines.push(val);
              }
            };

            const drainLines = (final) => {
              let start = 0;
              for (let i = 0; i < textBuf.length; i++) {
                const ch = textBuf[i];
                if (ch === '\n') {
                  processLine(textBuf.slice(start, i));
                  start = i + 1;
                } else if (ch === '\r') {
                  if (i + 1 < textBuf.length && textBuf[i + 1] === '\n') {
                    processLine(textBuf.slice(start, i));
                    i++;
                    start = i + 1;
                  } else if (i + 1 < textBuf.length || final) {
                    processLine(textBuf.slice(start, i));
                    start = i + 1;
                  } else {
                    // Trailing CR may precede LF in the next chunk.
                    break;
                  }
                }
              }
              textBuf = textBuf.slice(start);
              if (final) {
                if (textBuf.length > 0) {
                  processLine(textBuf);
                  textBuf = '';
                }
                flushEvent();
              }
            };

            res.on('data', (chunk) => {
              if (settled) return;
              bytes += chunk.length;
              if (bytes > MAX_BODY_BYTES) {
                res.destroy();
                finish({ kind: 'overflow', status });
                return;
              }
              textBuf += decoder.write(chunk);
              drainLines(false);
              while (messages.length > 0) {
                emitUpstreamMessage(messages.shift(), entry);
              }
            });
            res.on('end', () => {
              if (settled) return;
              textBuf += decoder.end();
              drainLines(true);
              while (messages.length > 0) {
                emitUpstreamMessage(messages.shift(), entry);
              }
              finish({ kind: 'sse-done', status });
            });
            res.on('error', () => finish({ kind: 'network-error', status }));
            return;
          }

          // Default: application/json (or empty)
          let bytes = 0;
          const chunks = [];
          res.on('data', (chunk) => {
            if (settled) return;
            bytes += chunk.length;
            if (bytes > MAX_BODY_BYTES) {
              res.destroy();
              finish({ kind: 'overflow', status });
              return;
            }
            chunks.push(chunk);
          });
          res.on('end', () => {
            if (settled) return;
            finish({
              kind: 'json',
              status,
              contentType,
              body: Buffer.concat(chunks).toString('utf8'),
            });
          });
          res.on('error', () => finish({ kind: 'network-error', status }));
        },
      );

      req.on('error', () => {
        finish({ kind: 'network-error' });
      });

      req.write(bodyStr);
      req.end();
    } catch {
      if (req && !req.destroyed) req.destroy();
      finish({ kind: 'network-error' });
    }
  });
}

function handleJsonPayload(rawBody, entry, emptyMessage) {
  const trimmed = rawBody.trim();
  if (!trimmed) {
    sendErrorOnce(entry, -32000, emptyMessage);
    return;
  }
  let parsed;
  try {
    parsed = JSON.parse(trimmed);
  } catch {
    logErr('invalid JSON response from upstream');
    sendErrorOnce(entry, -32000, 'mcp-bridge: invalid JSON response from server');
    return;
  }
  const items = [];
  if (!collectUpstreamMessages(parsed, items)) {
    sendErrorOnce(entry, -32000, 'mcp-bridge: invalid JSON-RPC response from server');
    return;
  }
  for (const item of items) {
    emitUpstreamMessage(item, entry);
  }
  if (entry.expectsResponse && !entry.answered) {
    const msg =
      Array.isArray(parsed) && parsed.length === 0
        ? 'mcp-bridge: empty batch response from server'
        : 'mcp-bridge: upstream response did not answer request';
    sendErrorOnce(entry, -32000, msg);
  }
}

function getParamsKeys(msg) {
  const p = msg && msg.params;
  if (!p || typeof p !== 'object' || Array.isArray(p)) return [];
  return Object.keys(p);
}

function writeDebugLine(entry, sentSessionId, outcome) {
  if (debugFd === null) return;
  const record = {
    t: new Date().toISOString(),
    server: mode,
    method: entry.method,
    id: entry.id,
    params_keys: entry.paramsKeys,
    has_session: Boolean(sentSessionId),
    before_init_done: entry.beforeInitDone,
    status: typeof outcome.status === 'number' ? outcome.status : null,
    error: outcome.kind === 'http-error' ? outcome.errorBody : null,
  };
  try {
    fs.writeSync(debugFd, `${JSON.stringify(record)}\n`);
  } catch {
    try {
      fs.closeSync(debugFd);
    } catch {
      // ignore
    }
    debugFd = null;
  }
}

function extractMetaProtocolVersion(msg) {
  // Stateless agy sends the protocol version per-request in params._meta instead of calling initialize.
  if (typeof msg.method !== 'string') return null;
  const p = msg.params;
  if (!p || typeof p !== 'object' || Array.isArray(p)) return null;
  const meta = p._meta;
  if (!meta || typeof meta !== 'object' || Array.isArray(meta)) return null;
  if (!Object.prototype.hasOwnProperty.call(meta, 'io.modelcontextprotocol/protocolVersion')) return null;
  const ver = meta['io.modelcontextprotocol/protocolVersion'];
  if (typeof ver !== 'string' || !PROTOCOL_VERSION_RE.test(ver)) return null;
  if (ver === '__proto__' || ver === 'constructor' || ver === 'prototype') return null;
  return ver;
}

function hasLoneSurrogate(str) {
  for (let i = 0; i < str.length; i++) {
    const code = str.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = i + 1 < str.length ? str.charCodeAt(i + 1) : 0;
      if (next < 0xdc00 || next > 0xdfff) return true;
      i++;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      return true;
    }
  }
  return false;
}

function encodeMcpNameHeader(raw) {
  if (typeof raw !== 'string' || raw.length === 0 || raw.length > 1024) return null;
  if (CTRL_CHAR_RE.test(raw) || hasLoneSurrogate(raw)) return null;
  // Base64-wrap names starting with =?base64? so header decoding is unambiguous.
  if (!/^=\?base64\?/i.test(raw) && RAW_NAME_RE.test(raw)) return raw;
  return `=?base64?${Buffer.from(raw, 'utf8').toString('base64')}?=`;
}

function extractModernHeaders(msg, metaProtocolVersion) {
  // Modern 2026-07-28 servers require Mcp-Method and Mcp-Name headers mirroring the body.
  if (!metaProtocolVersion) return { ok: true, headers: null };
  if (typeof msg.method !== 'string' || !METHOD_RE.test(msg.method)) {
    return { ok: false, headers: null };
  }
  const p = msg.params;
  let name = null;
  if (msg.method === 'tools/call' || msg.method === 'prompts/get') {
    const raw = p && typeof p === 'object' && !Array.isArray(p) ? p.name : undefined;
    name = encodeMcpNameHeader(raw);
    if (!name) return { ok: false, headers: null };
  } else if (msg.method === 'resources/read') {
    const raw = p && typeof p === 'object' && !Array.isArray(p) ? p.uri : undefined;
    name = encodeMcpNameHeader(raw);
    if (!name) return { ok: false, headers: null };
  }
  return { ok: true, headers: { method: msg.method, name } };
}

async function relayMessage(msg, entry) {
  const metaProtocolVersion = extractMetaProtocolVersion(msg);
  const modernResult = extractModernHeaders(msg, metaProtocolVersion);
  if (!modernResult.ok) {
    // Refuse invalid modern-mode method/name locally instead of forwarding headerless.
    sendErrorOnce(entry, -32602, 'invalid Mcp-Method/Mcp-Name; refused locally');
    return;
  }
  const modernHeaders = modernResult.headers;

  const bodyStr = JSON.stringify(msg);

  let currentAuth = await ensureAuthHeader();
  if (!currentAuth) {
    logErr('failed to obtain auth header');
    sendErrorOnce(entry, -32001, noKeyMessage);
    return;
  }

  if (msg.method === 'initialize') {
    sessionId = null;
    protocolVersion = null;
  }

  const sentSessionId = sessionId;
  let outcome = await httpPostOnce(
    bodyStr,
    currentAuth,
    sentSessionId,
    metaProtocolVersion || protocolVersion,
    modernHeaders,
    entry,
  );
  writeDebugLine(entry, sentSessionId, outcome);
  if (outcome.kind === 'unauthorized') {
    currentAuth = await ensureAuthHeader(currentAuth);
    if (!currentAuth) {
      logErr('failed to refresh auth header');
      sendErrorOnce(entry, -32001, noKeyMessage);
      return;
    }
    const retrySessionId = sessionId;
    outcome = await httpPostOnce(
      bodyStr,
      currentAuth,
      retrySessionId,
      metaProtocolVersion || protocolVersion,
      modernHeaders,
      entry,
    );
    writeDebugLine(entry, retrySessionId, outcome);
  }

  switch (outcome.kind) {
    case 'unauthorized':
      logErr('upstream returned HTTP 401');
      sendErrorOnce(entry, -32001, 'mcp-bridge: unauthorized (HTTP 401)');
      return;
    case 'session-expired':
      if (sessionId === outcome.sentSessionId) {
        sessionId = null;
      }
      logErr('session expired or not found (HTTP 404)');
      sendErrorOnce(entry, -32000, 'mcp-bridge: session expired or not found (HTTP 404)');
      return;
    case 'overflow':
      logErr('response body exceeded 8 MiB limit');
      sendErrorOnce(entry, -32000, 'mcp-bridge: response body exceeds 8 MiB limit');
      return;
    case 'timeout':
      logErr('request timed out');
      sendErrorOnce(entry, -32000, 'mcp-bridge: request timeout');
      return;
    case 'http-error':
      logErr(`upstream HTTP ${outcome.status}`);
      sendErrorOnce(entry, -32000, `mcp-bridge: upstream HTTP ${outcome.status}`);
      return;
    case 'network-error':
      logErr('upstream request failed');
      sendErrorOnce(entry, -32000, 'mcp-bridge: upstream request failed');
      return;
    case 'accepted':
      if (entry.expectsResponse || outcome.body.trim().length > 0) {
        handleJsonPayload(
          outcome.body,
          entry,
          'mcp-bridge: unexpected empty 202 response for request',
        );
      }
      return;
    case 'sse-done':
      sendErrorOnce(entry, -32000, 'mcp-bridge: upstream closed stream without response');
      return;
    case 'json':
      handleJsonPayload(
        outcome.body,
        entry,
        'mcp-bridge: empty response from server',
      );
      return;
  }
}

let orderGate = Promise.resolve();
const inFlightPromises = new Set();
let activeInitCount = 0;
let stdinEnded = false;
let exiting = false;

function maybeExit() {
  if (exiting || !stdinEnded || inFlightPromises.size !== 0) return;
  exiting = true;
  if (process.stdout.destroyed || process.stdout.writableEnded) {
    process.exit(0);
    return;
  }
  try {
    process.stdout.write('', () => {
      process.exit(0);
    });
  } catch {
    process.exit(0);
  }
}

function handleLine(rawLine) {
  const line = rawLine.endsWith('\r') ? rawLine.slice(0, -1) : rawLine;
  if (line.length === 0) return;

  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    sendJsonRpcError(null, -32700, 'Parse error');
    return;
  }

  if (!msg || typeof msg !== 'object' || Array.isArray(msg)) {
    sendJsonRpcError(null, -32600, 'Invalid Request');
    return;
  }

  const hasId = Object.prototype.hasOwnProperty.call(msg, 'id') && msg.id !== undefined;
  const expectsResponse = hasId && typeof msg.method === 'string';
  const isNotification = !hasId;
  const isInit = msg.method === 'initialize';
  const beforeInitDone = activeInitCount > 0;
  if (isInit) {
    activeInitCount++;
  }
  const entry = {
    expectsResponse,
    id: hasId ? msg.id : null,
    method: typeof msg.method === 'string' ? msg.method : null,
    paramsKeys: getParamsKeys(msg),
    beforeInitDone,
    answered: false,
  };

  const prevGate = orderGate;
  const waitGate = isInit
    ? Promise.allSettled([prevGate, ...inFlightPromises])
    : prevGate;
  let release = null;
  if (isInit || isNotification) {
    orderGate = new Promise((r) => {
      release = r;
    });
  }
  const task = waitGate
    .then(() => relayMessage(msg, entry))
    .catch(() => {
      logErr('internal relay error');
    })
    .finally(() => {
      if (isInit) activeInitCount--;
      if (release) release();
      inFlightPromises.delete(task);
      maybeExit();
    });
  inFlightPromises.add(task);
}

process.stdout.on('error', () => {
  process.exit(0);
});

const stdinDecoder = new StringDecoder('utf8');
let stdinBuf = '';

process.stdin.on('data', (chunk) => {
  stdinBuf += stdinDecoder.write(chunk);
  let nl;
  while ((nl = stdinBuf.indexOf('\n')) !== -1) {
    const line = stdinBuf.slice(0, nl);
    stdinBuf = stdinBuf.slice(nl + 1);
    handleLine(line);
  }
});

process.stdin.on('end', () => {
  stdinBuf += stdinDecoder.end();
  if (stdinBuf.length > 0) {
    handleLine(stdinBuf);
    stdinBuf = '';
  }
  stdinEnded = true;
  maybeExit();
});

process.stdin.on('error', () => {
  stdinEnded = true;
  maybeExit();
});
