import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { EventEmitter } from 'node:events';
import { createRequire } from 'node:module';
import { spawnSync } from 'node:child_process';

const lib = path.join(import.meta.dirname, '../rootfs/usr/local/libexec/openclaw-systemd');
const PRELOAD = path.join(lib, 'fd-warning-trace.cjs');
const PRUNE = path.join(lib, 'prune-service-env.mjs');
const MSG = 'File descriptor 9 closed but not opened in unmanaged mode';
const DAY = 24 * 60 * 60 * 1000;

function tmp(fn) {
  const d = fs.mkdtempSync(path.join(os.tmpdir(), 'fd-trace-test-'));
  try { return fn(d); } finally { fs.rmSync(d, { recursive: true, force: true }); }
}
const rows = f => fs.readFileSync(f, 'utf8').trim().split('\n').filter(Boolean).map(l => JSON.parse(l));

// Manual mode: load the module without auto-installing so a fake process and
// clock can be injected.
function load() {
  globalThis.__fdWarningTraceManual = true;
  const require = createRequire(import.meta.url);
  delete require.cache[PRELOAD];
  return require(PRELOAD);
}
function fakeProc() { const p = new EventEmitter(); p.pid = 4242; return p; }
function warn(proc, frames, fd = 9) {
  const w = new Error(`File descriptor ${fd} closed but not opened in unmanaged mode`);
  w.name = 'Warning';
  w.stack = `Warning: File descriptor ${fd} closed but not opened in unmanaged mode\n` + frames.map(f => `    at ${f}`).join('\n');
  proc.emit('warning', w);
}

// A worker closes an fd it did not open: the real Node warning, with the JS
// caller in the stack, reaches the recorder inside the worker thread.
const WORKER = `
const { Worker, isMainThread, workerData } = require('worker_threads');
const fs = require('fs');
if (isMainThread) {
  const fd = fs.openSync(__filename, 'r');
  new Worker(__filename, { workerData: fd }).on('exit', () => setTimeout(() => process.exit(0), 50));
} else {
  function theJsCaller() { fs.closeSync(workerData); }
  theJsCaller();
}`;
function runNode(home, extraEnv = {}) {
  const sdir = fs.mkdtempSync(path.join(os.tmpdir(), 'fd-trace-script-'));
  const script = path.join(sdir, 'w.cjs');
  fs.writeFileSync(script, WORKER);
  return spawnSync(process.execPath, ['--require', PRELOAD, script], {
    env: { PATH: process.env.PATH, HOME: home, ...extraEnv }, encoding: 'utf8',
  });
}

test('records a real worker fd warning with the JS caller, mode 0600', () => tmp(home => {
  fs.mkdirSync(path.join(home, '.openclaw/debug'), { recursive: true });
  const r = runNode(home);
  assert.equal(r.status, 0);
  const f = path.join(home, '.openclaw/debug/fd-warning-trace.jsonl');
  const [rec] = rows(f).filter(x => x.hash);
  assert.match(rec.stack, /theJsCaller/);
  assert.ok(rec.threadId > 0, 'recorded from the worker thread');
  assert.equal(fs.statSync(f).mode & 0o7777, 0o600);
  // The recorder adds nothing to the console.
  assert.equal(r.stdout, '');
  assert.equal((r.stderr.match(/closed but not opened/g) || []).length, 1);
}));

test('dedupes on frames (fd number ignored) and flushes count deltas', () => tmp(dir => {
  const file = path.join(dir, 'o.jsonl'); const proc = fakeProc();
  const rec = load().install({ proc, file, now: () => 1000 });
  warn(proc, ['a (x.js:1:1)', 'b (x.js:2:2)'], 7);
  warn(proc, ['a (x.js:1:1)', 'b (x.js:2:2)'], 8);
  warn(proc, ['a (x.js:1:1)', 'b (x.js:2:2)'], 9);
  warn(proc, ['c (y.js:1:1)']);
  rec.flushCounts(); rec.flushCounts();
  const r = rows(file);
  assert.equal(r.filter(x => x.hash).length, 2);
  const counts = r.filter(x => x.type === 'counts');
  assert.equal(counts.length, 1, 'nothing new to flush the second time');
  assert.deepEqual(Object.values(counts[0].counts), [2]);
}));

test('stops after 50 unique stacks and detaches', () => tmp(dir => {
  const file = path.join(dir, 'o.jsonl'); const proc = fakeProc();
  const rec = load().install({ proc, file, now: () => 1000 });
  for (let i = 0; i < 80; i++) warn(proc, [`f${i} (x.js:${i}:1)`]);
  assert.equal(rows(file).filter(x => x.hash).length, 50);
  assert.equal(rec.isOff(), true);
  assert.equal(proc.listenerCount('warning'), 0);
}));

test('auto-offs after 24h (injected clock)', () => tmp(dir => {
  const file = path.join(dir, 'o.jsonl'); const proc = fakeProc();
  let t = 1_000_000;
  const rec = load().install({ proc, file, now: () => t });
  warn(proc, ['a (x.js:1:1)']);
  t += DAY - 1; warn(proc, ['b (x.js:2:2)']);
  assert.equal(rec.isOff(), false);
  t += 2; warn(proc, ['c (x.js:3:3)']);
  assert.equal(rec.isOff(), true);
  assert.equal(proc.listenerCount('warning'), 0);
  assert.equal(rows(file).filter(x => x.hash).length, 2);
}));

test('unwritable location: silent, exit 0, no file', () => tmp(home => {
  const r = runNode(path.join(home, 'missing-home'));
  assert.equal(r.status, 0);
  assert.equal(r.stdout, '');
  assert.doesNotMatch(r.stderr, /ENOENT|fd-warning-trace|EACCES/);
}));

test('unwritable debug dir: silent, exit 0', { skip: process.getuid() === 0 }, () => tmp(home => {
  const dbg = path.join(home, '.openclaw/debug'); fs.mkdirSync(dbg, { recursive: true }); fs.chmodSync(dbg, 0o500);
  const r = runNode(home);
  assert.equal(r.status, 0);
  assert.equal(r.stdout, '');
  assert.doesNotMatch(r.stderr, /EACCES|fd-warning-trace/);
  fs.chmodSync(dbg, 0o700);
}));

test('symlinked output is not written through; exit 0, silent', () => tmp(home => {
  const dbg = path.join(home, '.openclaw/debug'); fs.mkdirSync(dbg, { recursive: true });
  const target = path.join(home, 'victim'); fs.writeFileSync(target, 'keep');
  fs.symlinkSync(target, path.join(dbg, 'fd-warning-trace.jsonl'));
  const r = runNode(home);
  assert.equal(r.status, 0);
  assert.equal(fs.readFileSync(target, 'utf8'), 'keep');
  assert.doesNotMatch(r.stderr, /ELOOP|fd-warning-trace/);
  assert.equal(r.stdout, '');
}));

test('prune-service-env strips NODE_OPTIONS, keeps other keys, never touches the switch', () => tmp(home => {
  const dbg = path.join(home, '.openclaw/debug'); fs.mkdirSync(dbg, { recursive: true });
  const on = path.join(dbg, 'fd-warning-trace.on'); fs.writeFileSync(on, '');
  const env = path.join(home, '.openclaw/gateway.systemd.env');
  fs.writeFileSync(env, 'NODE_OPTIONS=--old\nKEEP=1\n');
  const r = spawnSync(process.execPath, [PRUNE, env], { env: { ...process.env, NODE_OPTIONS: '' }, encoding: 'utf8' });
  assert.equal(r.status, 0);
  assert.equal(fs.readFileSync(env, 'utf8'), 'KEEP=1\n');
  assert.ok(fs.existsSync(on));
}));

test('jq one-liner from the README sorts by total count', { skip: spawnSync('jq', ['--version']).status !== 0 }, () => tmp(dir => {
  const file = path.join(dir, 'o.jsonl'); const proc = fakeProc();
  const rec = load().install({ proc, file, now: () => 1000 });
  warn(proc, ['rare (x.js:1:1)']);
  for (let i = 0; i < 4; i++) warn(proc, ['common (x.js:2:2)']);
  rec.flushCounts(); warn(proc, ['common (x.js:2:2)']); rec.flushCounts();
  const readme = fs.readFileSync(path.join(import.meta.dirname, '../README.md'), 'utf8');
  const jq = /^jq -s '(.+)' ~\/\.openclaw\/debug\/fd-warning-trace\.jsonl$/m.exec(readme)[1];
  const out = JSON.parse(spawnSync('jq', ['-s', jq, file], { encoding: 'utf8' }).stdout);
  assert.deepEqual(out.map(x => x.count), [5, 1]);
  assert.match(out[0].stack, /common/);
}));
