'use strict';
// Diagnostic preload (loaded through NODE_OPTIONS=--require by fd-trace-env).
// Records the stack of each distinct "closed but not opened in unmanaged mode"
// warning, with a count, as JSONL in ~/.openclaw/debug/fd-warning-trace.jsonl.
// Per thread, it stops after 24 hours or 50 unique stacks, whichever is first.
// It never throws, prints or exits. Runs as whoever loads it (uid 1000).
function install(opts) {
  opts = opts || {};
  const fs = require('fs');
  const crypto = require('crypto');
  const wt = require('worker_threads');
  const proc = opts.proc || process;
  const now = opts.now || Date.now;
  const FILE = opts.file || (process.env.HOME || '/home/openclaw') + '/.openclaw/debug/fd-warning-trace.jsonl';
  const MAX_MS = opts.maxMs || 24 * 60 * 60 * 1000;
  const MAX_STACKS = opts.maxStacks || 50;
  const RE = /closed but not opened in unmanaged mode/;
  const start = now();
  const seen = new Map(); // frames -> {hash,count}
  let disabled = false, dirty = false, timer = null;
  const C = fs.constants;

  // Open, write, close per record: no long-lived fd that a stray close of the
  // traced code could recycle under us. O_NOFOLLOW: a symlink at FILE disables
  // the recorder rather than being written through.
  function write(obj) {
    if (disabled) return;
    let f = -1;
    try {
      f = fs.openSync(FILE, C.O_APPEND | C.O_CREAT | C.O_WRONLY | C.O_NOFOLLOW, 0o600);
      fs.writeSync(f, JSON.stringify(obj) + '\n');
    } catch (e) { off(); }
    try { if (f >= 0) fs.closeSync(f); } catch (e) {}
  }
  function flushCounts() {
    if (!dirty) return;
    dirty = false;
    // Deltas since the last flush (the first sighting is in its own record), so
    // summing every row per hash gives the total.
    const counts = {};
    for (const v of seen.values()) {
      if (v.count > v.flushed) { counts[v.hash] = v.count - v.flushed; v.flushed = v.count; }
    }
    write({ type: 'counts', pid: proc.pid, threadId: wt.threadId, counts });
  }
  function off() {
    if (disabled) return;
    disabled = true;
    try { proc.removeListener('warning', onWarning); } catch (e) {}
    try { if (timer) clearInterval(timer); timer = null; } catch (e) {}
  }
  function expired() { return now() - start > MAX_MS; }
  function onWarning(w) {
    try {
      if (disabled) return;
      if (expired()) { flushCounts(); off(); return; }
      if (!w || typeof w.message !== 'string' || !RE.test(w.message)) return;
      const stack = String(w.stack || w.message);
      // Dedupe on frames only: the first line embeds the fd number.
      const key = stack.split('\n').filter((l) => /^\s+at /.test(l)).join('\n') || stack;
      const hit = seen.get(key);
      if (hit) { hit.count++; dirty = true; return; }
      if (seen.size >= MAX_STACKS) { flushCounts(); off(); return; }
      const hash = crypto.createHash('sha1').update(key).digest('hex').slice(0, 12);
      seen.set(key, { hash, count: 1, flushed: 1 });
      write({ ts: new Date(now()).toISOString(), pid: proc.pid, threadId: wt.threadId, hash, count: 1, stack });
      if (seen.size >= MAX_STACKS) { flushCounts(); off(); }
    } catch (e) { /* never throw */ }
  }
  proc.on('warning', onWarning);
  timer = setInterval(() => {
    try { if (expired()) { flushCounts(); off(); return; } flushCounts(); } catch (e) {}
  }, opts.flushMs || 60000);
  if (timer && timer.unref) timer.unref();
  return { onWarning, flushCounts, isOff: () => disabled };
}

try {
  module.exports = { install };
  if (!globalThis.__fdWarningTraceManual) install();
} catch (e) { /* swallow */ }
