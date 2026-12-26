// Removes, from OpenClaw's persisted service env file, every key that
// Kubernetes also supplies in this process's environment, so the Kubernetes
// value (refreshed each boot) wins. Other keys are kept. The file is only
// rewritten if every non-blank, non-comment line is a single-line KEY=value;
// anything else (for example a quoted multi-line value) is left untouched.
import { existsSync, lstatSync, readFileSync, writeFileSync, rmSync, chmodSync } from "node:fs";

const file = process.argv[2];
if (!file || !existsSync(file)) process.exit(0);
// The file is on the state volume, where uid 1000 can plant a symlink. The
// entrypoint runs this as uid 1000 (so a link can only reach files that uid
// already owns); refuse a link anyway, as a second layer.
if (!lstatSync(file).isFile()) {
  console.log(`openclaw-systemd: ${file} is not a regular file; left unchanged`);
  process.exit(0);
}

const text = readFileSync(file, "utf8");
const lines = text.split("\n");
const assignment = /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/;

const simple = lines.every((l) => {
  if (l.trim() === "" || l.trimStart().startsWith("#")) return true;
  const m = assignment.exec(l);
  if (!m) return false;
  const v = m[2];
  // A value opening a quote it does not close continues on the next line.
  for (const q of ['"', "'"]) {
    if (v.startsWith(q) && (v.length < 2 || !v.endsWith(q))) return false;
  }
  return !v.endsWith("\\");
});
if (!simple) {
  // Not safe to rewrite. Still name any Kubernetes-owned keys it contains,
  // since those now shadow the Kubernetes value (e.g. a rotated Secret).
  const shadowing = lines
    .map((l) => assignment.exec(l)?.[1])
    .filter((k) => k && Object.hasOwn(process.env, k));
  console.log(`openclaw-systemd: ${file} is not plain KEY=value lines; left unchanged`);
  if (shadowing.length > 0) {
    console.log(`openclaw-systemd: WARNING: it overrides Kubernetes-supplied ${shadowing.join(" ")}; remove those lines by hand`);
  }
  process.exit(0);
}

const kept = [];
const dropped = [];
for (const l of lines) {
  const m = assignment.exec(l);
  if (m && Object.hasOwn(process.env, m[1])) dropped.push(m[1]);
  else kept.push(l);
}
if (dropped.length === 0) process.exit(0);

if (kept.some((l) => assignment.test(l))) {
  writeFileSync(file, kept.join("\n"));
  // writeFileSync's mode only applies on create; enforce it on rewrite too.
  chmodSync(file, 0o600);
} else {
  rmSync(file);
}
console.log(`openclaw-systemd: dropped Kubernetes-owned keys from ${file}: ${dropped.join(" ")}`);
