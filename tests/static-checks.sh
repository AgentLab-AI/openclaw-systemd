#!/bin/sh
# Runs inside the image (entrypoint bypassed). Checks the baked-in layout and
# the env-file writer's quoting and exclusions.
set -eu
getent passwd node | grep -q ':/home/openclaw:'
test -f /var/lib/systemd/linger/node
test "$(readlink /etc/systemd/system/systemd-initctl.socket)" = /dev/null
test -x /usr/local/sbin/openclaw-systemd-entrypoint
test -L /etc/systemd/system/multi-user.target.wants/openclaw-bootstrap.service

nl='
'
env -i PATH=/usr/bin:/bin HOME=/root OPENCLAW_HOME=/x KUBERNETES_PORT=1 \
  QUOTED='a"b$c\d`e' MULTI="line1${nl}line2" \
  /usr/local/bin/node /usr/local/libexec/openclaw-systemd/write-env-file.mjs /tmp/e
grep -qx 'PATH="/usr/bin:/bin"' /tmp/e
grep -qxF 'QUOTED="a\"b\$c\\d\`e"' /tmp/e
! grep -q '^HOME=' /tmp/e
! grep -q '^OPENCLAW_HOME=' /tmp/e
! grep -q '^KUBERNETES_' /tmp/e
test "$(stat -c %a /tmp/e)" = 600

# prune: Kubernetes-owned keys dropped, others kept, unusual files untouched.
printf 'OWNED=old\nKEEP=1\n' > /tmp/s
OWNED=new /usr/local/bin/node /usr/local/libexec/openclaw-systemd/prune-service-env.mjs /tmp/s
test "$(cat /tmp/s)" = "KEEP=1"
printf 'OWNED=old\nKEEP=1\n' > /tmp/w && chmod 644 /tmp/w
OWNED=new /usr/local/bin/node /usr/local/libexec/openclaw-systemd/prune-service-env.mjs /tmp/w
test "$(stat -c %a /tmp/w)" = 600
printf 'OWNED="multi\nline"\n' > /tmp/m
OWNED=new /usr/local/bin/node /usr/local/libexec/openclaw-systemd/prune-service-env.mjs /tmp/m
grep -q multi /tmp/m
OWNED=new /usr/local/bin/node /usr/local/libexec/openclaw-systemd/prune-service-env.mjs /tmp/m | grep -q "WARNING: it overrides Kubernetes-supplied OWNED"
printf 'OWNED=old\n' > /tmp/o
OWNED=new /usr/local/bin/node /usr/local/libexec/openclaw-systemd/prune-service-env.mjs /tmp/o
test ! -e /tmp/o

# The env file must round-trip exactly when sourced by POSIX sh, which is how
# `oc` loads it.
env -i PATH=/usr/bin:/bin QUOTED='a"b$c\d`e' MULTI="line1${nl}line2" SPACED='x  y' \
  /usr/local/bin/node /usr/local/libexec/openclaw-systemd/write-env-file.mjs /tmp/rt
env -i /bin/sh -ec '
  set -a; . /tmp/rt; set +a
  nl="
"
  test "$QUOTED" = '"'"'a"b$c\d`e'"'"'
  test "$MULTI" = "line1${nl}line2"
  test "$SPACED" = "x  y"
'
grep -q '^  \. /run/openclaw/gateway.env$' /usr/local/bin/oc
! grep -q runuser /usr/local/bin/openclaw-probe-live
grep -q '^unset LD_PRELOAD' /usr/local/bin/oc

# openclaw wrapper: not a symlink (that's what it replaced), hands root to
# `oc`, and runs the image CLI directly for anyone else via a stable
# libexec symlink that still resolves to /app/openclaw.mjs.
test ! -L /usr/local/bin/openclaw
test -x /usr/local/bin/openclaw
grep -q 'exec /usr/local/bin/oc "$@"' /usr/local/bin/openclaw
grep -q 'exec /usr/local/libexec/openclaw-systemd/openclaw-real "$@"' /usr/local/bin/openclaw
test "$(readlink /usr/local/libexec/openclaw-systemd/openclaw-real)" = /app/openclaw.mjs

# The PVC shadow shim mirrors the same uid check, so bind-mounting it over
# ~/.local/bin/openclaw does not change non-root behavior.
test -x /usr/local/libexec/openclaw-systemd/local-bin-openclaw-shadow
grep -q 'exec /usr/local/bin/oc "$@"' /usr/local/libexec/openclaw-systemd/local-bin-openclaw-shadow
grep -q 'exec node /app/openclaw.mjs "$@"' /usr/local/libexec/openclaw-systemd/local-bin-openclaw-shadow

# Doctor-on-upgrade: the drop-in is wired up, and repair-if-needed's decision
# table holds. Doctor itself is simulated here; boot-test.sh runs it for real.
r=/usr/local/libexec/openclaw-systemd/repair-if-needed
d=/etc/systemd/user/service.d/10-openclaw-gateway-repair.conf
test -x "$r"
test -x /usr/local/libexec/openclaw-systemd/mark-healthy
test -x /usr/local/bin/openclaw-probe-startup
# Must live in the top-level service.d: OpenClaw seals its unit
# (SERVICE_DEFINITION_SEALED [foreign-owner]) if a unit-specific drop-in is
# owned by another account.
test ! -e /etc/systemd/user/openclaw-gateway.service.d
grep -qx "ExecStartPre=$r %n" "$d"
grep -q '^ExecStartPost=-.*mark-healthy %n &' "$d"
grep -qx 'TimeoutStartSec=200min' "$d"
! grep -q 'EXTEND_TIMEOUT_USEC\|NotifyAccess' "$d"
test -f /usr/local/libexec/openclaw-systemd/maintenance.sh
# The marker lock needs util-linux's flock.
command -v flock >/dev/null
# Test hooks (all OPENCLAW_SYSTEMD_TEST_*) must not propagate from the pod
# environment into the user manager.
env -i PATH=/usr/bin:/bin OPENCLAW_SYSTEMD_TEST_SIMULATE=ok OPENCLAW_SYSTEMD_TEST_KILL_AT=after-guard \
  OPENCLAW_SYSTEMD_TEST_HOLD_FILE=/x OPENCLAW_SYSTEMD_TEST_TICK=1 KEEP=1 \
  /usr/local/bin/node /usr/local/libexec/openclaw-systemd/write-env-file.mjs /tmp/hk
! grep -q 'OPENCLAW_SYSTEMD_TEST_' /tmp/hk
grep -qx 'KEEP="1"' /tmp/hk
grep -q 'OPENCLAW_SYSTEMD_TEST_' /usr/local/libexec/openclaw-systemd/write-env-file.mjs
! grep -q 'OPENCLAW_SYSTEMD_ACCOUNT_HOME\|OPENCLAW_SYSTEMD_TEST_' /usr/local/libexec/openclaw-systemd/repair-retry
# repair-retry decides root-ness with the absolute id and pins PATH for root first.
grep -q '"\$(/usr/bin/id -u)" = 0' /usr/local/libexec/openclaw-systemd/repair-retry
grep -qxF '  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' /usr/local/libexec/openclaw-systemd/repair-retry
# repair-retry as root re-executes as uid 1000 for state/lock work (no root-owned lock).
grep -q '"\$0" --state-only' /usr/local/libexec/openclaw-systemd/repair-retry
! grep -q chown /usr/local/libexec/openclaw-systemd/repair-retry
test -x /usr/local/libexec/openclaw-systemd/repair-retry
grep -q 'OPENCLAW_SERVICE_REPAIR_POLICY=external' "$r"
grep -q 'state/openclaw-systemd}' /usr/local/bin/openclaw-probe-live
grep -q '$state/repair-blocked' /usr/local/bin/openclaw-probe-live
# ...and honors it only for the current image version.
grep -q 'require("/app/package.json").version' /usr/local/bin/openclaw-probe-live
grep -q 'openclaw.mjs doctor --fix --non-interactive' "$r"

v=$(/usr/local/bin/node -p 'require("/app/package.json").version')
st=/tmp/rh/.openclaw/state/openclaw-systemd
rr() { HOME=/tmp/rh OPENCLAW_SYSTEMD_TEST_SIMULATE=$1 "$r" openclaw-gateway.service; }
fresh() { rm -rf /tmp/rh; mkdir -p "$st"; }

# The drop-in applies to every user service: anything but the gateway is a
# silent no-op, even with a repair forced and a failing Doctor.
fresh; touch "$st/force-repair"
out=$(HOME=/tmp/rh OPENCLAW_SYSTEMD_TEST_SIMULATE=fail "$r" dbus.service)
test -z "$out"
out=$(HOME=/tmp/rh OPENCLAW_SYSTEMD_TEST_SIMULATE=fail "$r")
test -z "$out"
test -e "$st/force-repair"
test ! -e "$st/repaired-version"
test ! -e "$st/start-pending"
out=$(HOME=/tmp/rh /usr/local/libexec/openclaw-systemd/mark-healthy dbus.service)
test -z "$out"

# Never repaired: upgrade repair, stamp written, failed-start detection armed.
fresh
out=$(rr ok)
echo "$out" | grep -qF "upgrade <never repaired> -> $v"
test "$(cat "$st/repaired-version")" = "$v"
test "$(cat "$st/start-pending")" = 0

# Current and last start healthy: Doctor does not run (a simulated failure
# would otherwise exit non-zero), no output, detection re-armed.
rm "$st/start-pending"
out=$(rr fail)
test -z "$out"
test "$(cat "$st/start-pending")" = 0

# Upgrade repair failure fails closed, leaves the old stamp, and blocks.
fresh; echo 2026.1.1 > "$st/repaired-version"
if rr fail >/dev/null; then echo "failed upgrade repair must fail closed"; exit 1; fi
test "$(cat "$st/repaired-version")" = 2026.1.1
grep -q "^$v doctor exited 1 (upgrade 2026.1.1 -> $v)" "$st/repair-blocked"

# While blocked for this version, starts fail fast without running Doctor,
# even if Doctor would now succeed: no automatic retry loop.
if out=$(rr ok); then echo "blocked repair must keep failing"; exit 1; fi
echo "$out" | grep -q 'not retrying automatically'
! echo "$out" | grep -q 'running doctor'
test "$(cat "$st/repaired-version")" = 2026.1.1

# An older force-repair does not lift the block; a newer one retries, and
# success clears both the block and the request.
touch -d '2000-01-01' "$st/force-repair"
if rr ok >/dev/null; then echo "a stale force-repair must not lift the block"; exit 1; fi
touch "$st/force-repair"; touch -d '2000-01-02' "$st/repair-blocked"
out=$(rr ok); echo "$out" | grep -q 'running doctor --fix (forced'
test ! -e "$st/repair-blocked"; test ! -e "$st/force-repair"
test "$(cat "$st/repaired-version")" = "$v"

# A block recorded for a different version (a newer image) is not honored.
fresh; echo 2026.1.1 > "$st/repaired-version"; echo "2026.1.1 old failure" > "$st/repair-blocked"
out=$(rr ok); echo "$out" | grep -q "upgrade 2026.1.1 -> $v"
test ! -e "$st/repair-blocked"

# Upgrade repair success resets the failed-start budget.
fresh; echo 2026.1.1 > "$st/repaired-version"; echo 2 > "$st/start-pending"
rr ok >/dev/null
test "$(cat "$st/start-pending")" = 0

# Doctor succeeding is not enough: if the stamp cannot be written, an upgrade
# repair still fails closed (and would otherwise rerun every start).
fresh; mkdir "$st/repaired-version.tmp"
if rr ok >/dev/null; then echo "unwritable stamp must fail closed"; exit 1; fi
test -e "$st/repair-blocked"
rmdir "$st/repaired-version.tmp"

# Forced repair fails closed. The request is consumed into the in-progress
# record before Doctor runs, so a killed repair cannot re-trigger itself; the
# retry (repair-retry) arms a new one.
fresh; echo "$v" > "$st/repaired-version"; touch "$st/force-repair"
if rr fail >/dev/null; then echo "failed forced repair must fail closed"; exit 1; fi
test ! -e "$st/force-repair"
test ! -e "$st/repair-in-progress"
test -e "$st/repair-blocked"

# Failed start: repairs, fails open, counts attempts, stops at the cap.
fresh; echo "$v" > "$st/repaired-version"; echo 0 > "$st/start-pending"
out=$(rr fail); echo "$out" | grep -q 'never became healthy (repair 1 of 2)'
test "$(cat "$st/start-pending")" = 1
out=$(rr fail); echo "$out" | grep -q 'repair 2 of 2'
test "$(cat "$st/start-pending")" = 2
out=$(rr fail); echo "$out" | grep -q 'starting without repair'
! echo "$out" | grep -q 'running doctor'
test "$(cat "$st/start-pending")" = 2

# A successful failed-start repair keeps its attempt count.
fresh; echo "$v" > "$st/repaired-version"; echo 1 > "$st/start-pending"
rr ok >/dev/null
test "$(cat "$st/start-pending")" = 2
rm -rf /tmp/rh

# Requested stop vs crash. `openclaw gateway stop` is a maintenance window, so
# the liveness probe must keep passing when that stop ended `failed` (the
# gateway can exit non-zero while shutting down); a crash that exhausted the
# restart limit must still fail it. Only the ExecStop hook, which systemd runs
# for a stop request and never for a crash, records the request, keyed to the
# unit's InvocationID so a marker from an earlier run cannot mask a later crash.
m=/usr/local/libexec/openclaw-systemd/mark-stop-requested
test -x "$m"
grep -qx "ExecStop=-$m %n" "$d"
# Scoping guards: no unit-wide exit-status rewrite, no probe loosening.
if grep -rq 'SuccessExitStatus' /etc/systemd/user/service.d; then
  echo "SuccessExitStatus must not be set in the shared drop-in"; exit 1
fi
mst=/tmp/sr/.openclaw/state/openclaw-systemd
rm -rf /tmp/sr; mkdir -p /tmp/sr
out=$(HOME=/tmp/sr INVOCATION_ID=aaaa "$m" dbus.service); test -z "$out"
test ! -e "$mst/stop-requested"
out=$(HOME=/tmp/sr env -u INVOCATION_ID "$m" openclaw-gateway.service); test -z "$out"
test ! -e "$mst/stop-requested"
HOME=/tmp/sr INVOCATION_ID=0123456789abcdef0123456789abcdef "$m" openclaw-gateway.service
test "$(cat "$mst/stop-requested")" = 0123456789abcdef0123456789abcdef
HOME=/tmp/sr INVOCATION_ID=fedcba9876543210fedcba9876543210 "$m" openclaw-gateway.service
test "$(cat "$mst/stop-requested")" = fedcba9876543210fedcba9876543210
test "$(ls "$mst")" = stop-requested
rm -rf /tmp/sr

# The probe against a stubbed systemctl. Result of each case is its exit code.
sb=/tmp/probe-stub
probe=${PROBE_LIVE:-/usr/local/bin/openclaw-probe-live}
pst=/tmp/probe-state
rm -rf "$sb" "$pst"; mkdir -p "$sb" "$pst"
cat > "$sb/setpriv" <<'EOF'
#!/bin/sh
while [ "$1" != -- ]; do shift; done; shift; exec "$@"
EOF
cat > "$sb/systemctl" <<'EOF'
#!/bin/sh
case "$*" in
  is-system-running) echo running ;;
  "is-active user@1000.service") echo active ;;
  "--user is-failed openclaw-gateway.service") echo "$STUB_STATE"; [ "$STUB_STATE" = failed ] ;;
  "--user show -p InvocationID --value openclaw-gateway.service") echo "$STUB_INV" ;;
  "--user show -p Result --value openclaw-gateway.service") echo "${STUB_RESULT:-exit-code}" ;;
  "--user show --timestamp=unix -p ActiveState -p ActiveEnterTimestamp -p InactiveExitTimestamp openclaw-gateway.service")
    now=$(date +%s)
    echo "ActiveState=$STUB_STATE"
    echo "ActiveEnterTimestamp=@$((now - ${STUB_AGE:-0}))"
    echo "InactiveExitTimestamp=@$((now - ${STUB_AGE:-0}))" ;;
  *) echo "unexpected systemctl $*" >&2; exit 2 ;;
esac
EOF
# For the start-progress check the probe hands to openclaw-probe-startup.
printf '#!/bin/sh\nexit 22\n' > "$sb/curl"
printf '#!/bin/sh\n[ "${STUB_LOG:-0}" = 1 ] && echo "gateway output"\nexit 0\n' > "$sb/journalctl"
chmod +x "$sb/setpriv" "$sb/systemctl" "$sb/curl" "$sb/journalctl"
rm -f "$pst/stop-requested" "$pst/repair-blocked"
pl() { PATH=$sb:$PATH STUB_STATE=$1 STUB_INV=${2:-} STUB_RESULT=${3:-exit-code} sh "$probe" "$pst"; }
want() { # want <exit> <state> [invocation] [Result]
  rc=0; out=$(pl "$2" "${3:-}" "${4:-exit-code}") || rc=$?
  test "$rc" = "$1" || { echo "probe($2 ${3:-} ${4:-}): exit $rc, want $1: $out"; exit 1; }
}
inv1=11111111111111111111111111111111
inv2=22222222222222222222222222222222
want 0 active "$inv1"
want 0 inactive "$inv1"
# A crash past the restart limit, nothing ever requested: restart the pod.
want 1 failed "$inv1"
# Auto-restart after a crash with restarts left: unchanged from before.
want 0 activating "$inv1"
# Requested stop whose exit was non-zero: unit is failed, marker matches.
echo "$inv1" > "$pst/stop-requested"
want 0 failed "$inv1"
# Requested stop (exit 0 -> inactive; exit 1 -> failed) then start, then a
# crash past the limit: the marker names the earlier invocation, so it fails.
want 1 failed "$inv2"
# Marker present while the unit is running or retrying: no effect.
want 0 active "$inv1"
want 0 activating "$inv2"
# No usable invocation ID never matches a marker.
want 1 failed ""
printf '\n' > "$pst/stop-requested"
want 1 failed ""
# A garbled marker does not match.
echo "x$inv1" > "$pst/stop-requested"
want 1 failed "$inv1"
# A restart whose start the start limit rejected: the stop recorded this
# invocation and the unit is failed, but no new invocation was allocated, so the
# ID still matches. The gateway is down; Result tells it apart from a stop.
echo "$inv1" > "$pst/stop-requested"
want 1 failed "$inv1" start-limit-hit
# Stop-path failures (non-zero exit, signal, stop timeout) keep the window.
want 0 failed "$inv1" exit-code
want 0 failed "$inv1" signal
want 0 failed "$inv1" core-dump
want 0 failed "$inv1" timeout
# Any other Result (failed dependency, resources, protocol) is not a stop.
want 1 failed "$inv1" dependency
want 1 failed "$inv1" resources
want 1 failed "$inv1" protocol
# A start that has not become healthy (start-pending) must keep progressing:
# the startup probe passes a progressing start at once and then stops running.
pp() { # pp <exit> <age> <logging 0|1> <state>
  rc=0; out=$(PATH=$sb:$PATH STUB_STATE=${4:-activating} STUB_AGE=$2 STUB_LOG=$3 sh "$probe" "$pst") || rc=$?
  test "$rc" = "$1" || { echo "probe(start-pending $2s log=$3 ${4:-activating}): exit $rc, want $1: $out"; exit 1; }
}
rm -f "$pst/stop-requested"
pp 0 1000 0
echo 0 > "$pst/start-pending"
pp 0 1000 1
pp 0 100 0
pp 1 1000 0
pp 1 4000 1
pp 0 1000 1 active
pp 1 1000 0 active
# A deliberately stopped gateway is not a slow start, even with the marker.
pp 0 4000 0 inactive
# A settled gateway (start-pending cleared) is not checked for progress.
rm -f "$pst/start-pending"
pp 0 4000 0

# End to end: a stalled start leaves a marker naming that start (read from
# start-invocation) before openclaw-probe-live fails; a healthy-looking start
# and an ordinary failure leave none.
# probe-live derives the home as <state>/../.., so use the real layout here.
plh=/tmp/pl-home; pls=$plh/state/openclaw-systemd
rm -rf "$plh"; mkdir -p "$pls"
pq() { # pq <exit> <age> <logging 0|1>
  rc=0; out=$(PATH=$sb:$PATH STUB_STATE=activating STUB_AGE=$2 STUB_LOG=$3 sh "$probe" "$pls") || rc=$?
  test "$rc" = "$1" || { echo "probe(stall $2s log=$3): exit $rc, want $1: $out"; exit 1; }
}
echo 0 > "$pls/start-pending"; echo "$inv2" > "$pls/start-invocation"
pq 0 1000 1
test ! -e "$pls/stall-marker"
pq 1 1000 0
test "$(cat "$pls/stall-marker")" = "$inv2"
rm -f "$pls/stall-marker"
pq 1 4000 1
test "$(cat "$pls/stall-marker")" = "$inv2"
rm -f "$pls/stall-marker" "$pls/start-pending" "$pls/start-invocation"
echo "$inv1" > "$pst/stop-requested"
want 1 failed "$inv1" dependency
test ! -e "$pst/stall-marker" && test ! -e "$pls/stall-marker"
rm -rf "$plh"
# The marker and its consumers ship in the image, and clearing is wired.
grep -q 'stall-marker' /usr/local/bin/openclaw-probe-startup
grep -q 'stall-marker' /usr/local/libexec/openclaw-systemd/repair-if-needed
grep -q 'stall-marker' /usr/local/libexec/openclaw-systemd/mark-healthy
# The state directory comes from the argument only: a same-named environment
# variable must not redirect the probe to a directory holding a marker.
alt=/tmp/probe-alt; rm -rf "$alt"; mkdir -p "$alt"; echo "$inv1" > "$alt/stop-requested"
rm -f "$pst/stop-requested"
rc=0; OPENCLAW_SYSTEMD_STATE=$alt PATH=$sb:$PATH STUB_STATE=failed STUB_INV=$inv1 STUB_RESULT=exit-code sh "$probe" "$pst" >/dev/null || rc=$?
test "$rc" = 1
rm -rf "$alt"
rm -rf "$sb" "$pst"

# Root writers on the PVC drop to uid/gid 1000 with no capabilities (kritika P0,
# home-ops #2087). Every PVC path root touches goes through exactly these flags.
F='--reuid=1000 --regid=1000 --clear-groups --inh-caps=-all --bounding-set=-all'
grep -qF "setpriv $F -- sh -c" /usr/local/bin/openclaw-probe-startup
grep -qF 'mktemp "$d/.stall-marker.XXXXXX"' /usr/local/bin/openclaw-probe-startup
grep -qF 'mv -T -f "$t" "$d/stall-marker"' /usr/local/bin/openclaw-probe-startup
! grep -qF '> "$2.tmp"' /usr/local/bin/openclaw-probe-startup
grep -qF "setpriv $F -- \"\$@\"" /usr/local/bin/openclaw-probe-live
grep -qF "setpriv $F -- \"\$@\"" /usr/local/sbin/openclaw-systemd-entrypoint
grep -qF "setpriv $F --" /usr/local/libexec/openclaw-systemd/bootstrap
! grep -q 'install -d -o node' /usr/local/sbin/openclaw-systemd-entrypoint /usr/local/libexec/openclaw-systemd/bootstrap
! grep -q 'chownSync(file' /usr/local/libexec/openclaw-systemd/prune-service-env.mjs
grep -q 'as_node node .*prune-service-env.mjs' /usr/local/sbin/openclaw-systemd-entrypoint
# The real util-linux setpriv accepts the flags (as uid 1000 it can only fail at
# setgroups, not at flag parsing: that is the same failure the stub hides).
out=$(setpriv $F -- id -u 2>&1 || true)
case "$out" in *"unrecognized"*|*"invalid"*|*"unknown"*) echo "setpriv rejects the flags: $out"; exit 1 ;; esac
# As root (the CI container's default user is not, so this is best effort): the
# dropped process really runs as 1000 with empty capability sets.
if [ "$(id -u)" = 0 ]; then
  out=$(setpriv $F -- sh -c 'echo "$(id -u):$(id -g):$(id -G)"; grep -E "^Cap(Inh|Prm|Eff|Bnd):" /proc/self/status | tr -d "\n\t "')
  echo "$out" | grep -qx '1000:1000:1000' || echo "$out" | head -1 | grep -qx '1000:1000:1000'
  echo "$out" | grep -q 'CapInh:0000000000000000CapPrm:0000000000000000CapEff:0000000000000000CapBnd:0000000000000000'
fi

# fd-warning recorder: the preload ships in the image, the drop-in is in the
# top-level service.d, and fd-trace-env turns the switch file into NODE_OPTIONS.
g=/usr/local/libexec/openclaw-systemd/fd-trace-env
pre=/usr/local/libexec/openclaw-systemd/fd-warning-trace.cjs
fd=/etc/systemd/user/service.d/20-openclaw-gateway-fd-trace.conf
test -x "$g"; test -f "$pre"
/usr/local/bin/node --check "$pre"
grep -qx "ExecStartPre=-$g --clear %n %t/%n.nodeopts.env" "$fd"
grep -qx "ExecStartPre=-$g %n %t/%n.nodeopts.env" "$fd"
grep -qx 'EnvironmentFile=-%t/%n.nodeopts.env' "$fd"
test ! -e /etc/systemd/user/openclaw-gateway.service.d
fh=/tmp/fh; fo=/tmp/fh.env; fdbg=$fh/.openclaw/debug
ft() { HOME=$fh NODE_OPTIONS="${1:-}" "$g" openclaw-gateway.service "$fo"; }
rm -rf $fh $fo; mkdir -p $fdbg; touch $fdbg/.fd-warning-trace.seeded
# Switch absent: no file, even if a stale one is there.
echo stale > $fo; ft >/dev/null; test ! -e $fo
# Switch present: existing value kept, preload appended, idempotent.
touch $fdbg/fd-warning-trace.on
ft >/dev/null; test "$(cat $fo)" = "NODE_OPTIONS=\"--require $pre\""
ft "--max-old-space-size=8 --require $pre" >/dev/null
test "$(cat $fo)" = "NODE_OPTIONS=\"--max-old-space-size=8 --require $pre\""
# --clear removes it; other units are untouched.
HOME=$fh "$g" --clear openclaw-gateway.service "$fo"; test ! -e $fo
HOME=$fh "$g" dbus.service "$fo"; test ! -e $fo
# Preload missing: nothing is written (node must never be pointed at it).
FD_TRACE_PRELOAD=/nonexistent HOME=$fh "$g" openclaw-gateway.service "$fo" >/dev/null; test ! -e $fo
# First start seeds the switch once; a deleted switch stays deleted.
rm -rf $fh; ft >/dev/null; test -f $fdbg/fd-warning-trace.on; test -f $fo
rm $fdbg/fd-warning-trace.on; ft >/dev/null; test ! -e $fdbg/fd-warning-trace.on; test ! -e $fo
rm -rf $fh $fo

systemd --version | head -1
echo "static checks passed"
