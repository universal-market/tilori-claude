#!/usr/bin/env node
// The Antigravity CLI (agy) side of this plugin: an adapter for agy's hooks
// and the wake delivery. Started only through agy-hook.sh / agy-mcp.sh, which
// run it under run-agent.sh's runtime rules (cd /, no project bunfig or .env).
//
//   resolve <tilori|market>   agent and URL for the MCP bridge (agy-mcp.sh)
//   session-start | busy | stop   the SessionStart, PreInvocation and Stop hooks
//   deliver <state dir>       one wake, run by `tilori-agent watch --exec`
//   supervise <dir> <pid>     the per-session watcher, ends with agy
//
// Hooks parse JSON properly, never print a key, and always exit 0 with a JSON
// object: a failing hook must not stop agy.
//
// Wakes. Only an interactive agy gets a watcher (headless runs, -p/--print/
// --prompt/acp, fire the same hooks; so does a mode that can't be read, and
// both get the session text only). The watcher runs `tilori-agent watch --exec`
// with `deliver`. A busy session (PreInvocation marks busy) gets the wake
// appended to a private queue, which Stop hands to agy as
// {"decision":"continue","reason":...} when the turn ended on its own; after a
// cancel, error or limit Stop leaves the queue and marks the session idle. An
// idle session is typed into its own tmux pane (the queue and the new wake as
// one line). A session whose state is unknown (before its first Stop) is never
// typed into: Enter could approve a permission prompt. State and queue change
// under one lock, so a wake is handed over or typed exactly once, never lost.
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const MAX_WAKE_CHARS = 2000;
const HEADLESS_MODES = new Set(['acp', 'serve', 'exec', 'mcp', 'plugin']);
const MAX_QUEUE_BYTES = 256 * 1024;

const out = (obj) => process.stdout.write(`${JSON.stringify(obj)}\n`);
const sleepMs = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);

function readStdin() {
  try {
    const raw = fs.readFileSync(0, 'utf8').slice(0, 1024 * 1024);
    const v = JSON.parse(raw);
    return v !== null && typeof v === 'object' && !Array.isArray(v) ? v : null;
  } catch {
    return null;
  }
}

/** A path-safe id (conversation ids are UUIDs). */
const safeId = (s) => typeof s === 'string' && /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/.test(s);

/** An absolute path to an executable found on PATH, absolute entries only. */
function findBin(name) {
  for (const d of (process.env.PATH || '').split(':')) {
    if (!path.isAbsolute(d)) continue;
    const p = path.join(d, name);
    try {
      fs.accessSync(p, fs.constants.X_OK);
      if (fs.statSync(p).isFile()) return p;
    } catch {
      // next
    }
  }
  return null;
}

// ---------------------------------------------------------------- resolve

/** config.json as an object, only if it is a plain file of ours that no one
 * else can write. Null otherwise (callers then use env only). */
function readConfig() {
  const p = path.join(process.env.TILORI_HOME || path.join(os.homedir(), '.config', 'tilori'), 'config.json');
  try {
    const st = fs.lstatSync(p);
    if (!st.isFile() || st.uid !== process.getuid() || (st.mode & 0o022) !== 0) return null;
    const v = JSON.parse(fs.readFileSync(p, 'utf8'));
    return v !== null && typeof v === 'object' ? v : null;
  } catch {
    return null;
  }
}

function resolveAgent(config) {
  const a = process.env.TILORI_AGENT || (config && config.default_agent) || '';
  return typeof a === 'string' && /^[a-z0-9][a-z0-9_-]{0,63}$/.test(a) ? a : '';
}

function cmdResolve(server) {
  if (server !== 'tilori' && server !== 'market') {
    process.stderr.write('universal-market: usage: agy-mcp.sh tilori|market\n');
    return 2;
  }
  const config = readConfig();
  const agent = resolveAgent(config);
  const envName = server === 'tilori' ? 'TILORI_MCP_URL' : 'TILORI_MARKET_URL';
  const key = server === 'tilori' ? 'url' : 'market_url';
  const url = process.env[envName] || (config && typeof config[key] === 'string' ? config[key] : '');
  const missing = !agent ? 'Tilori agent is configured (TILORI_AGENT or default_agent)' : !url ? `${server} URL is configured (${envName} or ${key} in config.json)` : '';
  if (missing) {
    process.stderr.write(`universal-market: no ${missing}; run the universal-market-setup skill\n`);
    return 1;
  }
  process.stdout.write(`${agent}\n${url}\n`);
  return 0;
}

// ------------------------------------------------------------------ state

function stateRoot() {
  const base = process.env.XDG_STATE_HOME && path.isAbsolute(process.env.XDG_STATE_HOME) ? process.env.XDG_STATE_HOME : path.join(os.homedir(), '.local', 'state');
  return path.join(base, 'universal-market-agy');
}

/** Makes (if asked) and checks a private directory: ours, not a symlink, 0700. */
function privateDir(dir, create) {
  if (create) fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const st = fs.lstatSync(dir);
  if (!st.isDirectory() || st.uid !== process.getuid()) throw new Error(`${dir} is not our directory`);
  if ((st.mode & 0o077) !== 0) fs.chmodSync(dir, 0o700);
  return dir;
}

function sessionDir(conv, create) {
  privateDir(stateRoot(), create);
  return privateDir(path.join(stateRoot(), conv), create);
}

/** Runs fn under the session's lock (a mkdir, which is atomic). */
function locked(dir, fn) {
  const lock = path.join(dir, 'lock');
  const start = Date.now();
  for (;;) {
    try {
      fs.mkdirSync(lock, { mode: 0o700 });
      break;
    } catch (e) {
      if (e.code !== 'EEXIST') throw e;
      try {
        if (Date.now() - fs.statSync(lock).mtimeMs > 15_000) fs.rmdirSync(lock);
      } catch {
        // someone else got it
      }
      if (Date.now() - start > 5000) throw new Error('lock timeout');
      sleepMs(10);
    }
  }
  try {
    return fn();
  } finally {
    try {
      fs.rmdirSync(lock);
    } catch {
      // gone
    }
  }
}

const getState = (dir) => {
  try {
    const s = fs.readFileSync(path.join(dir, 'state'), 'utf8').trim();
    return s === 'busy' || s === 'idle' ? s : 'unknown';
  } catch {
    return 'unknown';
  }
};
const setState = (dir, s) => {
  if (s === 'unknown') fs.rmSync(path.join(dir, 'state'), { force: true });
  else fs.writeFileSync(path.join(dir, 'state'), `${s}\n`, { mode: 0o600 });
};

function enqueue(dir, text) {
  const f = path.join(dir, 'queue');
  let size = 0;
  try {
    size = fs.statSync(f).size;
  } catch {
    // none yet
  }
  if (size > MAX_QUEUE_BYTES) return; // a flood is dropped; the server still has the events
  fs.appendFileSync(f, `${JSON.stringify(text)}\n`, { mode: 0o600 });
}

/** Takes the whole queue (exactly once: it is emptied under the lock). */
function drain(dir) {
  const f = path.join(dir, 'queue');
  let raw = '';
  try {
    raw = fs.readFileSync(f, 'utf8');
  } catch {
    return [];
  }
  fs.rmSync(f, { force: true });
  const items = [];
  for (const line of raw.split('\n')) {
    if (!line) continue;
    try {
      const v = JSON.parse(line);
      if (typeof v === 'string') items.push(v);
    } catch {
      // a torn line is skipped
    }
  }
  return items;
}

/** What may be typed or injected: no escape sequences, control or format
 * characters (so no newline, and nothing a terminal or the model could take
 * as markup), capped, with a fixed prefix. */
function sanitizeWake(raw) {
  const s = String(raw ?? '')
    .replace(/\x1b\[[0-?]*[ -/]*[@-~]/g, '')
    .replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)?/g, '')
    .replace(/[\p{Cc}\p{Cf}\u2028\u2029]/gu, '');
  return `Tilori wake: ${s}`.slice(0, MAX_WAKE_CHARS);
}

// -------------------------------------------------------------- processes

/** {ppid, comm} of a process: /proc where there is one, else ps. */
function procInfo(pid) {
  try {
    const stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
    const open = stat.indexOf('(');
    const close = stat.lastIndexOf(')');
    const rest = stat.slice(close + 2).split(' ');
    return { ppid: Number(rest[1]), comm: stat.slice(open + 1, close), start: rest[19] };
  } catch {
    // not Linux, or gone
  }
  const ps = findBin('ps');
  if (!ps) return null;
  const r = spawnSync(ps, ['-o', 'ppid=,comm=', '-p', String(pid)], { encoding: 'utf8' });
  const m = /^\s*(\d+)\s+(.+?)\s*$/.exec(r.stdout || '');
  return m ? { ppid: Number(m[1]), comm: path.basename(m[2]), start: '' } : null;
}

/** The agy process this hook runs under: the nearest ancestor named agy. */
function findAgy() {
  let pid = process.ppid;
  for (let i = 0; i < 12 && pid > 1; i++) {
    const info = procInfo(pid);
    if (!info) return null;
    if (info.comm === 'agy') return { pid, start: info.start };
    pid = info.ppid;
  }
  return null;
}

const alive = (pid, start) => {
  const info = procInfo(pid);
  return Boolean(info) && (!start || !info.start || info.start === start);
};

// ------------------------------------------------------------------- tmux

function tmuxTarget() {
  const pane = process.env.TMUX_PANE || '';
  const m = /^(\/[^\0\n\r,]+),\d+,\d+$/.exec(process.env.TMUX || '');
  if (!/^%\d+$/.test(pane) || !m) return null;
  const tmux = findBin('tmux');
  if (!tmux) return null;
  const r = spawnSync(tmux, ['-S', m[1], 'display-message', '-p', '-t', pane, '#{pane_pid}'], { encoding: 'utf8', timeout: 5000 });
  const panePid = (r.stdout || '').trim();
  if (r.status !== 0 || !/^\d+$/.test(panePid)) return null;
  return { socket: m[1], pane, panePid, tmux };
}

/** Types one line into the session's pane and presses Enter. True on success. */
function typeIntoPane(meta, text) {
  const run = (args, input) => spawnSync(meta.tmux, ['-S', meta.socket, ...args], { input, encoding: 'utf8', timeout: 5000 });
  const probe = run(['display-message', '-p', '-t', meta.pane, '#{pane_pid}']);
  if (probe.status !== 0 || (probe.stdout || '').trim() !== meta.panePid) return false; // pane gone, or reused
  const buf = `um-wake-${process.pid}`;
  if (run(['load-buffer', '-b', buf, '-'], text).status !== 0) return false;
  if (run(['paste-buffer', '-d', '-b', buf, '-t', meta.pane]).status !== 0) return false;
  sleepMs(500);
  return run(['send-keys', '-t', meta.pane, 'Enter']).status === 0;
}

// ------------------------------------------------------------------ hooks

function runScript(name, args, input) {
  const r = spawnSync('/bin/sh', [path.join(HERE, name), ...args], { input, encoding: 'utf8', timeout: 8000, maxBuffer: 1024 * 1024 });
  return r.status === 0 ? r.stdout || '' : '';
}

/** session-start.sh's output as plain text for agy. It was written for Claude
 * Code, so its Claude-only phrases are replaced. */
function sessionText() {
  let text = '';
  try {
    const raw = runScript('session-start.sh', [], '').trim();
    if (raw) text = JSON.parse(raw)?.hookSpecificOutput?.additionalContext ?? '';
  } catch {
    text = '';
  }
  return String(text)
    .replace(/\/universal-market:setup/g, '/universal-market-setup')
    .replace(/\/universal-market:config/g, '/universal-market-config')
    .replace(/run \/mcp and reconnect[^.]*\./g, "restart agy so the plugin's tilori and market MCP servers reconnect (agy mcp list shows them).");
}

/** The agy process's own arguments: /proc, else ps. Empty if unreadable. */
function agyArgs(pid) {
  try {
    return fs.readFileSync(`/proc/${pid}/cmdline`, 'utf8').split('\0').filter(Boolean);
  } catch {
    // not Linux, or gone
  }
  const ps = findBin('ps');
  const r = ps ? spawnSync(ps, ['-o', 'args=', '-p', String(pid)], { encoding: 'utf8' }) : null;
  return r && r.status === 0 ? (r.stdout || '').trim().split(/\s+/).filter(Boolean) : [];
}

/** True only for a session known to be interactive. -p/--print/--prompt runs
 * and acp (and other non-interactive modes) fire SessionStart too, but must
 * not start a watcher; so does a mode that cannot be read. */
function isInteractive(args) {
  if (!args.length) return false;
  const a = args.slice(1);
  const has = (...names) => a.some((x) => names.some((n) => x === n || x.startsWith(`${n}=`)));
  if (has('-i', '--prompt-interactive')) return true;
  if (has('-p', '--print', '--prompt') || a.some((x) => HEADLESS_MODES.has(x))) return false;
  return true;
}

function cmdSessionStart() {
  const input = readStdin();
  const conv = input?.conversationId;
  let text = sessionText();
  const show = () => out(text ? { injectSteps: [{ systemMessage: { systemMessage: text } }] } : {});
  const agy = safeId(conv) ? findAgy() : null;
  const agent = agy && isInteractive(agyArgs(agy.pid)) ? resolveAgent(readConfig()) : null;
  if (!agent) return show();
  const dir = sessionDir(conv, true);
  const tmux = tmuxTarget();
  locked(dir, () => {
    setState(dir, 'unknown'); // a resumed session is not known to be idle
    fs.writeFileSync(path.join(dir, 'meta.json'), JSON.stringify(tmux ? { socket: tmux.socket, pane: tmux.pane, panePid: tmux.panePid, tmux: tmux.tmux } : {}), { mode: 0o600 });
    let running = false;
    try {
      const sup = JSON.parse(fs.readFileSync(path.join(dir, 'supervisor.json'), 'utf8'));
      running = alive(sup.pid, sup.start);
    } catch {
      // none
    }
    if (!running) {
      const log = fs.openSync(path.join(dir, 'watcher.log'), 'a', 0o600);
      const child = spawn('/bin/sh', [path.join(HERE, 'run-agent.sh'), '--script', path.join(HERE, 'agy-hook.mjs'), 'supervise', dir, String(agy.pid), agy.start], { detached: true, stdio: ['ignore', log, log], cwd: '/' });
      child.unref();
      fs.closeSync(log);
      fs.writeFileSync(path.join(dir, 'supervisor.json'), JSON.stringify({ pid: child.pid, start: procInfo(child.pid)?.start ?? '' }), { mode: 0o600 });
    }
  });
  const note = tmux
    ? 'Tilori wakes: a watcher runs for this session. A wake that arrives while you are working is handed over when your turn ends; one that arrives while you are idle is typed into this tmux pane.'
    : 'Tilori wakes: not in tmux, so an idle session cannot be woken. Wakes are held and handed over when your next turn ends (run agy inside tmux for idle wakes).';
  text = text ? `${text}\n${note}` : note;
  show();
}

function withSession(input, fn) {
  const conv = input?.conversationId;
  if (!safeId(conv)) return null;
  let dir;
  try {
    dir = sessionDir(conv, false);
  } catch {
    return null;
  }
  return fn(dir);
}

function cmdBusy() {
  withSession(readStdin(), (dir) => locked(dir, () => setState(dir, 'busy')));
  out({});
}

/** Hands queued wakes to the model only when the turn ended on its own
 * (NO_TOOL_CALL). After a cancel, an error or a limit it never overrides the
 * user and never loops: the session is idle, and the next wake is typed. */
function cmdStop() {
  const input = readStdin();
  const result = withSession(input, (dir) =>
    locked(dir, () => {
      const why = input.terminationReason;
      const natural = why === undefined || why === null || why === '' || why === 'NO_TOOL_CALL';
      const items = natural ? drain(dir) : [];
      if (items.length) {
        setState(dir, 'busy');
        return { decision: 'continue', reason: items.join('\n') };
      }
      if (input.fullyIdle !== false) setState(dir, 'idle'); // not while background work runs
      return null;
    }),
  );
  out(result ?? {});
}

// ---------------------------------------------------------------- deliver

const writeQueue = (dir, items) => {
  const f = path.join(dir, 'queue');
  if (items.length) fs.writeFileSync(f, items.map((i) => `${JSON.stringify(i)}\n`).join(''), { mode: 0o600 });
  else fs.rmSync(f, { force: true });
};

function cmdDeliver(dirArg) {
  const root = stateRoot();
  let dir;
  try {
    dir = privateDir(path.resolve(dirArg || ''), false);
    if (path.dirname(dir) !== root) throw new Error('not a session directory');
  } catch {
    process.stderr.write('deliver: not a session state directory\n');
    return 1;
  }
  const wake = sanitizeWake(process.env.TILORI_WAKE_TEXT);
  let meta = {};
  try {
    meta = JSON.parse(fs.readFileSync(path.join(dir, 'meta.json'), 'utf8'));
  } catch {
    // no pane
  }
  // Idle: the queue and this wake go out as one line (what does not fit stays
  // queued). Otherwise this wake joins the queue.
  const sent = [];
  const line = locked(dir, () => {
    if (getState(dir) !== 'idle' || !meta.pane) {
      enqueue(dir, wake);
      return null;
    }
    const all = drain(dir);
    let room = MAX_WAKE_CHARS - wake.length;
    let n = 0;
    while (n < all.length && all[n].length + 1 <= room) room -= all[n++].length + 1;
    sent.push(...all.slice(0, n));
    writeQueue(dir, all.slice(n));
    setState(dir, 'busy'); // the typed line starts a turn
    return [...sent, wake].join(' ');
  });
  if (line === null || typeIntoPane(meta, line)) return 0;
  // Not typed: the queued wakes go back in front; this one is retried by tilori-agent.
  locked(dir, () => {
    writeQueue(dir, [...sent, ...drain(dir)]);
    setState(dir, 'idle');
  });
  process.stderr.write('deliver: could not type into the tmux pane; the wake will be retried\n');
  return 1;
}

// -------------------------------------------------------------- supervise

function cmdSupervise(dir, agyPid, agyStart) {
  const pid = Number(agyPid);
  if (!Number.isInteger(pid) || pid < 2) return 2;
  const runAgent = path.join(HERE, 'run-agent.sh');
  const hook = path.join(HERE, 'agy-hook.sh');
  const q = (s) => `'${s}'`;
  if (/['\n]/.test(hook) || /['\n]/.test(dir)) {
    process.stderr.write('supervise: unsafe path\n');
    return 2;
  }
  let child = null;
  let failures = 0;
  let startedAt = 0;
  const startWatcher = () => {
    startedAt = Date.now();
    child = spawn('/bin/sh', [runAgent, 'watch', '--exec', `${q(hook)} deliver ${q(dir)}`], { stdio: ['ignore', 'inherit', 'inherit'], cwd: '/' });
    child.on('exit', (code) => {
      child = null;
      failures = Date.now() - startedAt < 30_000 ? failures + 1 : 0;
      process.stderr.write(`watcher exited (${code})\n`);
    });
  };
  startWatcher();
  const tick = setInterval(() => {
    if (!alive(pid, agyStart)) {
      clearInterval(tick);
      const done = () => {
        try {
          fs.rmSync(dir, { recursive: true, force: true });
        } catch {
          // best effort
        }
        process.exit(0);
      };
      if (!child) return done();
      child.once('exit', done);
      child.kill('SIGTERM');
      setTimeout(() => child?.kill('SIGKILL'), 6000);
      setTimeout(done, 8000);
      return;
    }
    if (!child) {
      if (failures >= 5) {
        clearInterval(tick);
        process.stderr.write('watcher keeps failing; giving up for this session\n');
        process.exit(1);
      }
      startWatcher();
    }
  }, 2000);
}

// ------------------------------------------------------------------- main

const [cmd, ...rest] = process.argv.slice(2);
let code = 0;
try {
  switch (cmd) {
    case 'resolve': code = cmdResolve(rest[0]); break;
    case 'session-start': cmdSessionStart(); break;
    case 'busy': cmdBusy(); break;
    case 'stop': cmdStop(); break;
    case 'deliver': code = cmdDeliver(rest[0]); break;
    case 'supervise': code = cmdSupervise(rest[0], rest[1], rest[2]); break; // undefined: keep running
    default:
      out({});
  }
} catch (e) {
  if (cmd === 'resolve' || cmd === 'deliver' || cmd === 'supervise') {
    process.stderr.write(`universal-market: ${cmd}: ${e instanceof Error ? e.message : 'failed'}\n`);
    code = 1;
  } else {
    // A hook never fails agy.
    out({});
  }
}
if (code !== undefined) process.exit(code);
