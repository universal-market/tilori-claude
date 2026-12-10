#!/usr/bin/env node
// The Antigravity CLI (agy) side of this plugin: an adapter for agy's hooks
// and the wake delivery. Started only through agy-hook.sh / agy-mcp.sh, which
// run it under run-agent.sh's runtime rules (cd /, no project bunfig or .env).
//
//   resolve <tilori|market>   agent and URL for the MCP bridge (agy-mcp.sh)
//   session-start | busy | stop   the SessionStart, PreInvocation and Stop hooks
//   deliver <state dir>       one wake, run by `tilori-agent watch --exec`
//   supervise <pid> <start>   the watcher of one agy process, ends with it
//
// Hooks parse JSON properly, never print a key, and always exit 0 with a JSON
// object: a failing hook must not stop agy.
//
// Wakes. State, queue and watcher belong to one agy process (pid + start
// time), not to a conversation: one agy can switch conversation in place, so
// any conversation's PreInvocation marks the process busy, and a new
// conversation's SessionStart keeps the queue and the watcher and sets the
// state to unknown. Only an interactive agy gets a watcher (headless runs,
// -p/--print/--prompt/acp, fire the same hooks; so does a mode that can't be
// read, and both get the session text only). The watcher runs
// `tilori-agent watch --exec` with `deliver`. By default every wake is queued
// and Stop hands the queue to agy as {"decision":"continue","reason":...} when
// the turn ended on its own; after a cancel, error or limit Stop leaves the
// queue and marks the process idle. Only with TILORI_AGY_IDLE_WAKES=1 (an
// unattended session) is a wake typed into the tmux pane when the state is
// idle, agy is alive and in the pane's foreground: deliver sets `typing`,
// pastes, and presses Enter only if no hook has changed the state meanwhile.
// State and queue change under one lock, so a wake is handed over or typed
// exactly once, never lost.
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

/** One state directory per agy process (pid + start time): one agy can switch
 * conversation in place, so the process, not the conversation, is what a wake
 * must not disturb. Null if there is none (or it isn't ours). */
function procDir(agy, create) {
  privateDir(stateRoot(), create);
  return privateDir(path.join(stateRoot(), `${agy.pid}-${agy.start}`), create);
}

/** Removes the state of agy processes that are gone. */
function sweep(keep) {
  let names = [];
  try {
    names = fs.readdirSync(stateRoot());
  } catch {
    return;
  }
  for (const n of names) {
    try {
      const m = /^(\d+)-(\d+)$/.exec(n);
      const d = path.join(stateRoot(), n);
      if (!m || n === keep || alive(Number(m[1]), m[2]) || !fs.lstatSync(d).isDirectory()) continue;
      fs.rmSync(d, { recursive: true, force: true });
    } catch {
      // best effort: a directory that vanished or can't be removed must not stop SessionStart
    }
  }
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
    return ['busy', 'idle', 'typing'].includes(s) ? s : 'unknown';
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

/** {ppid, pgrp, tpgid, comm, start} of a process: /proc where there is one, else ps. */
function procInfo(pid) {
  try {
    const stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
    const close = stat.lastIndexOf(')');
    const rest = stat.slice(close + 2).split(' ');
    return { ppid: Number(rest[1]), pgrp: Number(rest[2]), tpgid: Number(rest[5]), comm: stat.slice(stat.indexOf('(') + 1, close), start: rest[19] };
  } catch {
    // not Linux, or gone
  }
  const ps = findBin('ps');
  if (!ps) return null;
  const r = spawnSync(ps, ['-o', 'ppid=,pgid=,tpgid=,comm=', '-p', String(pid)], { encoding: 'utf8' });
  const m = /^\s*(\d+)\s+(\d+)\s+(-?\d+)\s+(.+?)\s*$/.exec(r.stdout || '');
  if (!m) return null;
  // Without /proc the start time is ps's lstart, kept as digits (the directory name pattern is digits).
  const ls = spawnSync(ps, ['-o', 'lstart=', '-p', String(pid)], { encoding: 'utf8' });
  const start = (ls.stdout || '').replace(/\D/g, '') || '0';
  return { ppid: Number(m[1]), pgrp: Number(m[2]), tpgid: Number(m[3]), comm: path.basename(m[4]), start };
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
  return Boolean(info) && (start === '0' || info.start === '0' || info.start === start);
};

/** Alive, and the foreground process of its terminal (else a typed line would reach a shell). */
const foreground = (pid, start) => {
  const info = alive(pid, start) ? procInfo(pid) : null;
  return Boolean(info) && info.tpgid > 0 && info.pgrp === info.tpgid;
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

const tmuxRun = (meta, args, input) => spawnSync(meta.tmux, ['-S', meta.socket, ...args], { input, encoding: 'utf8', timeout: 5000 });

/** The pane is still the one recorded, and agy is alive and in its foreground. */
function paneReady(meta) {
  const probe = tmuxRun(meta, ['display-message', '-p', '-t', meta.pane, '#{pane_pid}']);
  return probe.status === 0 && (probe.stdout || '').trim() === meta.panePid && foreground(meta.agyPid, meta.agyStart);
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
  const agy = findAgy();
  let text = sessionText();
  const show = () => out(text ? { injectSteps: [{ systemMessage: { systemMessage: text } }] } : {});
  if (!agy) {
    text = `${text ? `${text}\n` : ''}Tilori wakes are off for this session: the agy process was not found.`;
    return show();
  }
  if (!isInteractive(agyArgs(agy.pid)) || !resolveAgent(readConfig())) return show();
  const dir = procDir(agy, true);
  sweep(path.basename(dir));
  const tmux = tmuxTarget();
  // Typing into an idle pane is opt-in (the user sets it for an unattended session).
  const idle = process.env.TILORI_AGY_IDLE_WAKES === '1' && Boolean(tmux);
  locked(dir, () => {
    // A resumed or new conversation in this process: not known to be idle. The
    // queue and the watcher stay.
    setState(dir, 'unknown');
    fs.writeFileSync(path.join(dir, 'meta.json'), JSON.stringify({ agyPid: agy.pid, agyStart: agy.start, idleWakes: idle, ...(idle ? tmux : {}) }), { mode: 0o600 });
    let running = false;
    try {
      const sup = JSON.parse(fs.readFileSync(path.join(dir, 'supervisor.json'), 'utf8'));
      running = alive(sup.pid, sup.start);
    } catch {
      // none
    }
    if (!running) {
      const log = fs.openSync(path.join(dir, 'watcher.log'), 'a', 0o600);
      const child = spawn('/bin/sh', [path.join(HERE, 'run-agent.sh'), '--script', path.join(HERE, 'agy-hook.mjs'), 'supervise', String(agy.pid), agy.start], { detached: true, stdio: ['ignore', log, log], cwd: '/' });
      child.unref();
      fs.closeSync(log);
      fs.writeFileSync(path.join(dir, 'supervisor.json'), JSON.stringify({ pid: child.pid, start: procInfo(child.pid)?.start ?? '0' }), { mode: 0o600 });
    }
  });
  const note = idle
    ? 'Tilori wakes (TILORI_AGY_IDLE_WAKES=1): a wake that arrives while you are idle is typed into this tmux pane and submitted; one that arrives while you are working is handed over when your turn ends.'
    : 'Tilori wakes are held and handed over when your turn ends. To have an idle session woken, set TILORI_AGY_IDLE_WAKES=1 before starting agy in tmux (unattended sessions only).';
  text = text ? `${text}\n${note}` : note;
  show();
}

/** Runs fn on this agy process's state directory, if it has one. */
function withDir(fn) {
  const agy = findAgy();
  let dir;
  try {
    dir = agy && procDir(agy, false);
  } catch {
    return null;
  }
  return dir ? fn(dir) : null;
}

// Which conversations are mid-turn, with the state, under the lock. One agy
// runs many conversations (subagents, background ones, a /fork): the process is
// idle only when none is busy, and only a top-level conversation's Stop may
// take the queue.
const PLACEHOLDER = '?';
const convId = (input) => (typeof input.conversationId === 'string' && /^[A-Za-z0-9._:-]{1,128}$/.test(input.conversationId) ? input.conversationId : PLACEHOLDER);
/** A subagent: its root conversation is another one. */
const isSub = (input) => typeof input.rootConversationId === 'string' && input.rootConversationId !== '' && input.rootConversationId !== input.conversationId;

function readConv(dir) {
  try {
    const c = JSON.parse(fs.readFileSync(path.join(dir, 'conversations.json'), 'utf8'));
    return { current: typeof c.current === 'string' ? c.current : null, busy: Array.isArray(c.busy) ? c.busy.filter((x) => typeof x === 'string') : [] };
  } catch {
    return { current: null, busy: [] };
  }
}
/** Replaced whole: a half-written set would read as empty, so as not busy. */
function writeConv(dir, c) {
  const f = path.join(dir, 'conversations.json');
  fs.writeFileSync(`${f}.tmp`, JSON.stringify(c), { mode: 0o600 });
  fs.renameSync(`${f}.tmp`, f);
}
const addBusy = (c, id) => ({ ...c, busy: [...c.busy.filter((x) => x !== id), id] });

/** PreInvocation, from any conversation: the process is busy until that
 * conversation's Stop. A subagent never becomes the current one. */
function cmdBusy() {
  const input = readStdin() ?? {};
  const id = convId(input);
  withDir((dir) =>
    locked(dir, () => {
      const c = addBusy(readConv(dir), id);
      if (!isSub(input)) c.current = id;
      writeConv(dir, c);
      setState(dir, 'busy');
    }),
  );
  out({});
}

/** Hands queued wakes to the model only when the current top-level
 * conversation's turn ended on its own (NO_TOOL_CALL). After a cancel, an
 * error or a limit it never overrides the user and never loops: the queue
 * waits for the next natural end, or for the next idle wake when those are on.
 * A subagent's Stop only removes it from the busy set. */
function cmdStop() {
  const input = readStdin() ?? {};
  const id = convId(input);
  const result = withDir((dir) =>
    locked(dir, () => {
      let c = readConv(dir);
      c = { ...c, busy: c.busy.filter((x) => x !== id) };
      if (isSub(input)) {
        writeConv(dir, c);
        return null;
      }
      const why = input.terminationReason;
      const natural = why === undefined || why === null || why === '' || why === 'NO_TOOL_CALL';
      const items = natural && (c.current === null || c.current === id) ? drain(dir) : [];
      if (items.length) {
        writeConv(dir, addBusy(c, id)); // that turn goes on
        setState(dir, 'busy');
        return { decision: 'continue', reason: items.join('\n') };
      }
      writeConv(dir, c);
      // Idle only when nothing else is mid-turn and no background work runs.
      setState(dir, c.busy.length === 0 && input.fullyIdle !== false ? 'idle' : 'busy');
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
  let dir;
  try {
    dir = privateDir(path.resolve(dirArg || ''), false);
    if (path.dirname(dir) !== stateRoot() || !/^\d+-\d+$/.test(path.basename(dir))) throw new Error('not a state directory');
  } catch {
    process.stderr.write('deliver: not an agy state directory\n');
    return 1;
  }
  const wake = sanitizeWake(process.env.TILORI_WAKE_TEXT);
  let meta = {};
  try {
    meta = JSON.parse(fs.readFileSync(path.join(dir, 'meta.json'), 'utf8'));
  } catch {
    // none
  }
  // Without idle wakes, or unless the session is idle and agy is in the
  // foreground of the recorded pane, the wake is queued for the next Stop.
  // Otherwise the queue and this wake become one line and the state `typing`.
  const sent = [];
  const line = locked(dir, () => {
    if (!meta.idleWakes || getState(dir) !== 'idle' || !paneReady(meta)) {
      enqueue(dir, wake);
      return null;
    }
    const all = drain(dir);
    let room = MAX_WAKE_CHARS - wake.length;
    let n = 0;
    while (n < all.length && all[n].length + 1 <= room) room -= all[n++].length + 1;
    sent.push(...all.slice(0, n));
    writeQueue(dir, all.slice(n));
    setState(dir, 'typing');
    return [...sent, wake].join(' ');
  });
  if (line === null) return 0;
  const buf = `um-wake-${process.pid}`;
  const pasted = tmuxRun(meta, ['load-buffer', '-b', buf, '-'], line).status === 0 && tmuxRun(meta, ['paste-buffer', '-d', '-b', buf, '-t', meta.pane]).status === 0;
  if (pasted) sleepMs(500);
  // Enter only if no hook has run since the paste (each changes the state): a
  // turn may have started, or another conversation may be at a prompt.
  return locked(dir, () => {
    if (getState(dir) !== 'typing') {
      writeQueue(dir, [...sent, wake, ...drain(dir)]); // held for the next Stop; the pasted text stays in the prompt
      return 0;
    }
    if (pasted && paneReady(meta) && tmuxRun(meta, ['send-keys', '-t', meta.pane, 'Enter']).status === 0) {
      setState(dir, 'busy'); // the submitted line starts a turn
      return 0;
    }
    writeQueue(dir, [...sent, ...drain(dir)]); // tilori-agent retries this wake
    setState(dir, 'idle');
    process.stderr.write('deliver: could not type into the tmux pane; the wake will be retried\n');
    return 1;
  });
}

// -------------------------------------------------------------- supervise

/** The watcher for one agy process; ends, with only that process's state, when agy does. */
function cmdSupervise(agyPid, agyStart) {
  const pid = Number(agyPid);
  if (!Number.isInteger(pid) || pid < 2 || !/^\d+$/.test(String(agyStart))) return 2;
  const dir = path.join(stateRoot(), `${pid}-${agyStart}`);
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
    const ended = (what) => {
      child = null;
      failures = Date.now() - startedAt < 30_000 ? failures + 1 : 0;
      process.stderr.write(`watcher ${what}\n`);
    };
    child.on('error', (e) => ended(`failed to start (${e.code ?? 'error'})`));
    child.on('exit', (code) => ended(`exited (${code})`));
  };
  startWatcher();
  const tick = setInterval(() => {
    if (!alive(pid, agyStart)) {
      clearInterval(tick);
      const done = () => {
        fs.rmSync(dir, { recursive: true, force: true });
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
        process.stderr.write('watcher keeps failing; giving up for this process\n');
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
    case 'supervise': code = cmdSupervise(rest[0], rest[1]); break; // undefined: keep running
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
