#!/bin/bash
# Boots the image with systemd as PID 1 under Docker, shaped like the
# Kubernetes pod: only the documented capabilities (not --privileged), a
# private cgroup namespace, tmpfs /run, and a PERSISTENT home volume. Covers
# first boot, the native gateway lifecycle, a clean halt, and a second boot
# that reuses the installed unit and prunes a stale persisted key.
# Usage: tests/boot-test.sh <image>
set -Eeuo pipefail
img=$1
vol=openclaw-systemd-ci-home
docker rm -f boot >/dev/null 2>&1 || true
docker volume rm -f "$vol" >/dev/null 2>&1 || true
docker volume create "$vol" >/dev/null
docker run --rm -v "$vol:/home/openclaw" --entrypoint chown "$img" 1000:1000 /home/openclaw

# Plant a fake ~/.local/bin/openclaw on the volume before boot, the way the
# deployed pod's init container would. Exiting 99 makes it obvious if
# anything (root's bare `openclaw`, in particular) ever actually runs it
# instead of being shadowed by the entrypoint.
docker run --rm -v "$vol:/home/openclaw" --entrypoint sh "$img" -c '
  mkdir -p /home/openclaw/.local/bin
  cat > /home/openclaw/.local/bin/openclaw <<"EOF"
#!/bin/sh
exit 99
EOF
  chmod +x /home/openclaw/.local/bin/openclaw
  chown -R 1000:1000 /home/openclaw
'

# AppArmor is disabled only because Docker's default profile forbids the
# cgroup remount; Kubernetes on the target cluster runs without AppArmor.
docker run -d --name boot \
  --cap-drop ALL \
  --cap-add SYS_ADMIN --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --cap-add KILL --cap-add SETGID --cap-add SETPCAP --cap-add SETUID \
  --security-opt no-new-privileges --security-opt apparmor=unconfined \
  --cgroupns=private \
  --tmpfs /run --tmpfs /run/lock \
  -v "$vol:/home/openclaw" \
  -e HOME=/home/openclaw -e OPENCLAW_HOME=/home/openclaw \
  -e OPENCLAW_GATEWAY_TOKEN=ci-dummy-token \
  -e OPENCLAW_SYSTEMD_HEAP_MIB=8192 \
  -e OPENCLAW_DISABLE_BONJOUR=1 \
  "$img" >/dev/null
trap 'echo "boot-test: FAILED at line $LINENO: $BASH_COMMAND" >&2' ERR
# The repair trail can scroll out of the last 80 lines (Doctor is verbose),
# so print it separately.
trap 'docker logs boot 2>&1 | tail -80; echo "--- repair/bootstrap trail"; docker logs boot 2>&1 | grep -E "repair: |bootstrap: " || true' EXIT

# First boot now runs Doctor before the gateway starts (never repaired), so
# allow for that on top of gateway startup.
wait_ready() {
  for _ in $(seq 1 120); do
    docker exec boot openclaw-probe-ready 2>/dev/null && return 0
    sleep 3
  done
  echo "gateway never became ready"; return 1
}

# Count distinct log lines matching a pattern. The journal persists in the
# container's filesystem across `docker stop`/`start`, and k8s-log replays it,
# so a restarted test container prints the earlier boot's lines again;
# journal lines carry a timestamp and PID, so duplicates are exact repeats.
count_log() {
  docker logs boot 2>&1 | grep -F -- "$1" | sort -u | wc -l | tr -d ' '
}
doctor_runs() { count_log 'repair: running doctor --fix'; }

# mark-healthy clears the marker asynchronously after /healthz answers.
wait_pending_cleared() {
  for _ in $(seq 1 30); do
    docker exec boot test ! -e /home/openclaw/.openclaw/state/openclaw-systemd/start-pending && return 0
    sleep 1
  done
  echo "start-pending was never cleared after the gateway became healthy"; return 1
}

# The repair's maintenance marker is removed by mark-healthy once /readyz
# answers, and never left behind for the next start.
wait_marker_cleared() {
  for _ in $(seq 1 60); do
    docker exec boot test ! -e /home/openclaw/.openclaw/MAINTENANCE && return 0
    sleep 1
  done
  echo "the maintenance marker was never removed after the gateway became ready"; return 1
}

halt() {
  local start code logs
  start=$(date +%s)
  docker stop -t 60 boot >/dev/null
  code=$(docker inspect -f '{{.State.ExitCode}}' boot)
  echo "stopped in $(( $(date +%s) - start ))s with exit code $code"
  test "$code" = 0
  logs=$(docker logs boot 2>&1)
  grep -q 'shutdown\] completed cleanly' <<<"$logs"
}

echo "== first boot"
wait_ready
docker exec boot openclaw-probe-live

echo "== first boot ran Doctor once (never repaired) and recorded the version"
logs=$(docker logs boot 2>&1)
grep -q 'repair: running doctor --fix (upgrade <never repaired> -> ' <<<"$logs"
grep -q 'repair: doctor exited 0 ' <<<"$logs"
test "$(doctor_runs)" = 1
docker exec boot sh -ec '
  st=/home/openclaw/.openclaw/state/openclaw-systemd
  test "$(cat $st/repaired-version)" = "$(node -p "require(\"/app/package.json\").version")"
  test "$(stat -c %U $st/repaired-version)" = node
'
wait_pending_cleared
wait_marker_cleared
docker exec boot test ! -e /home/openclaw/.openclaw/state/openclaw-systemd/repair-in-progress
status=$(docker exec boot oc gateway status)
printf '%s\n' "$status"
if grep -q "Service config issue" <<<"$status"; then
  echo "gateway status reports a service config issue"; exit 1
fi
docker exec boot sh -ec '
  u=/home/openclaw/.config/systemd/user/openclaw-gateway.service
  grep -q -- "--max-old-space-size=[0-9]" "$u"
  test "$(stat -c %U:%a /home/openclaw/.config/systemd/user)" = node:700
  # PID 1 must hold exactly the 7 runtime caps (no SYS_ADMIN).
  test "$(awk "/^CapEff:/ {print \$2}" /proc/1/status)" = 00000000000001eb
  # The unit `openclaw gateway install` wrote must run the built gateway
  # entrypoint directly, never the openclaw wrapper or oc.
  execstart=$(grep "^ExecStart=" "$u")
  echo "$execstart" | grep -q "/app/dist/index.js"
  ! echo "$execstart" | grep -q "openclaw-real\|/usr/local/bin/openclaw\b\|/usr/local/bin/oc\b"
'
# Hosted runners have less RAM than 4x the requested heap, so the pin cannot
# apply here; the entrypoint must say so rather than fail silently.
logs=$(docker logs boot 2>&1)
grep -q "WARNING: OPENCLAW_SYSTEMD_HEAP_MIB=8192 needs 4x" <<<"$logs"

echo "== oc works from a systemd job (empty environment), not just exec"
# env -i guarantees nothing from this exec session leaks in: the test only
# passes if oc reloads the boot env file itself.
out=$(docker exec boot systemd-run --quiet --wait --pipe --collect \
  env -i PATH=/usr/local/bin:/usr/bin:/bin oc gateway status 2>&1)
grep -q "^Runtime: running" <<<"$out" || { printf '%s\n' "$out"; echo "oc failed inside a systemd job"; exit 1; }

check_root_openclaw_shadow() {
  # Same PATH order the deployed pod uses (~/.local/bin first). The entrypoint
  # must have bind-mounted our shim over the fake, exit-99 file planted before
  # boot; if it did not, this either fails outright or exits 99.
  docker exec boot mountpoint -q /home/openclaw/.local/bin/openclaw
  local out
  out=$(docker exec boot systemd-run --quiet --wait --pipe --collect \
    env -i PATH=/home/openclaw/.local/bin:/usr/local/bin:/usr/bin:/bin openclaw gateway status 2>&1)
  grep -q "^Runtime: running" <<<"$out" || { printf '%s\n' "$out"; echo "bare openclaw failed or ran the shadowed PVC file as root"; exit 1; }
}

echo "== bare openclaw works as root, even with the PVC ~/.local/bin shadow"
check_root_openclaw_shadow

echo "== uid 1000 runs the real CLI directly, no handoff through oc"
# Break oc first: if uid 1000's bare `openclaw` still works, it proves the
# wrapper's non-root branch never called oc.
docker exec boot chmod 000 /usr/local/bin/oc
out=$(docker exec boot setpriv --reuid=1000 --regid=1000 --init-groups openclaw --version 2>&1) && rc=0 || rc=$?
docker exec boot chmod 0755 /usr/local/bin/oc
{ test "$rc" = 0 && [ -n "$out" ]; } || { printf '%s\n' "$out"; echo "uid 1000 openclaw --version failed"; exit 1; }

echo "== probes do not open PAM sessions (log noise)"
# Read the journal inside the container around one probe run, flushing it
# before taking the cursor and before reading, so late lines from earlier
# steps cannot land in the window and the probe's own lines cannot be missed.
docker exec boot sh -ec '
  journalctl --sync
  c=$(journalctl -n 1 --show-cursor -q -o cat | sed -n "s/^-- cursor: //p"); test -n "$c"
  openclaw-probe-live >/dev/null
  journalctl --sync
  n=$(journalctl --after-cursor="$c" -o cat | grep -c "pam_unix(runuser" || true)
  test "$n" = 0 || { echo "probe opened $n PAM session lines"; exit 1; }
'

echo "== native stop/start, container stays up"
docker exec boot oc gateway stop --force
docker exec boot openclaw-probe-live
if docker exec boot openclaw-probe-ready; then echo "gateway still answering after stop"; exit 1; fi
docker exec boot oc gateway start
wait_ready
# Same version, healthy last start: the restart must not run Doctor again.
test "$(doctor_runs)" = 1
wait_pending_cleared

as_node() {
  docker exec boot setpriv --reuid=1000 --regid=1000 --init-groups -- env \
    XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus "$@"
}
# A runtime drop-in (under /run, so nothing lands on the volume) that tests
# can add to and remove from the gateway unit. 20- sorts after the image's 10-
# drop-in, so its ExecStop runs after mark-stop-requested.
tdir=/run/user/1000/systemd/user/openclaw-gateway.service.d
test_dropin() {
  docker exec -i boot sh -ec "mkdir -p $tdir && cat > $tdir/20-test.conf"
  as_node systemctl --user daemon-reload
}
clear_test_dropin() {
  docker exec boot rm -rf "$tdir"
  as_node systemctl --user daemon-reload
}
wait_state() { # wait_state <is-active state> ; waits for the gateway unit
  for _ in $(seq 1 60); do
    [ "$(as_node systemctl --user is-active openclaw-gateway.service || true)" = "$1" ] && return 0
    sleep 1
  done
  echo "gateway never became $1"; return 1
}
recover_gateway() {
  clear_test_dropin
  as_node systemctl --user reset-failed openclaw-gateway.service
  docker exec boot sh -c 'rm -f /home/openclaw/.openclaw/state/openclaw-systemd/start-pending'
  docker exec boot oc gateway start
  wait_ready
  wait_pending_cleared
  docker exec boot openclaw-probe-live
}

echo "== a requested stop that exits non-zero keeps the container live"
# The real gateway sometimes exits 1 while stopping, which leaves the unit
# `failed`. Force that: after the image's ExecStop has recorded the request,
# the test's ExecStop kills the main process with SIGKILL.
test_dropin <<'EOF'
[Service]
ExecStop=/bin/sh -c 'kill -KILL $MAINPID'
EOF
# The CLI may report the unclean exit; the state checks below are the assertion.
docker exec boot oc gateway stop --force || true
wait_state failed
test "$(as_node systemctl --user show -p Result --value openclaw-gateway.service)" != success
docker exec boot openclaw-probe-live
# The marker names the invocation that was stopped.
test "$(docker exec boot cat /home/openclaw/.openclaw/state/openclaw-systemd/stop-requested)" = \
  "$(as_node systemctl --user show -p InvocationID --value openclaw-gateway.service)"
# Starting again ends the window, and the gateway is healthy again.
recover_gateway

echo "== a crash after an earlier requested stop is not excused by the old marker"
# The marker from the stop above is still on disk; this is a fresh invocation.
docker exec boot test -f /home/openclaw/.openclaw/state/openclaw-systemd/stop-requested
test_dropin <<'EOF'
[Service]
Restart=no
EOF
as_node systemctl --user kill --kill-whom=main --signal=KILL openclaw-gateway.service
wait_state failed
if docker exec boot openclaw-probe-live; then echo "probe passed for a crashed gateway"; exit 1; fi
recover_gateway

echo "== a restart rejected by the start limit fails the probe"
# The stop half of the restart runs ExecStop and records the running
# invocation; the start half is then refused (start-limit-hit) before a new
# invocation exists, so the unit is failed with the old InvocationID and a
# marker that still matches it. The gateway is down: the probe must fail.
test_dropin <<'EOF'
[Unit]
StartLimitIntervalSec=300
StartLimitBurst=1
EOF
as_node systemctl --user reset-failed openclaw-gateway.service
# One successful start fills the budget.
as_node systemctl --user restart openclaw-gateway.service
wait_state active
inv=$(as_node systemctl --user show -p InvocationID --value openclaw-gateway.service)
as_node systemctl --user restart openclaw-gateway.service || true
wait_state failed
test "$(as_node systemctl --user show -p Result --value openclaw-gateway.service)" = start-limit-hit
# Precondition that makes this the dangerous case: marker still matches.
test "$(docker exec boot cat /home/openclaw/.openclaw/state/openclaw-systemd/stop-requested)" = "$inv"
test "$(as_node systemctl --user show -p InvocationID --value openclaw-gateway.service)" = "$inv"
if docker exec boot openclaw-probe-live; then echo "probe passed for a restart refused by the start limit"; exit 1; fi
recover_gateway

echo "== a failed start (hook failing) fails the probe"
# ExecStop does not run for a start that never succeeded, so no marker is
# written; the unit gives up after two quick retries.
test_dropin <<'EOF'
[Unit]
StartLimitIntervalSec=60
StartLimitBurst=2
[Service]
Restart=on-failure
RestartSec=1
# Empty first, to drop the image's repair hook: this test is about the limit,
# not about Doctor.
ExecStartPre=
ExecStartPre=/bin/false
EOF
as_node systemctl --user restart openclaw-gateway.service || true
wait_state failed
echo "gateway result: $(as_node systemctl --user show -p Result --value openclaw-gateway.service) (informational)"
if docker exec boot openclaw-probe-live; then echo "probe passed for a gateway past its start limit"; exit 1; fi
recover_gateway

echo "== plant a stale Kubernetes-owned key plus an operator key, then halt"
docker exec boot sh -ec '
  f=/home/openclaw/.openclaw/gateway.systemd.env
  printf "OPENCLAW_GATEWAY_TOKEN=stale\nCI_OPERATOR_KEY=kept\n" > "$f"
  chown 1000:1000 "$f"; chmod 644 "$f"
'
halt

echo "== bind mount never wrote through to the PVC file"
# The shadow only shadows the path inside the container's mount namespace;
# the fake, exit-99 file the earlier check ran against must still be exactly
# what was planted before first boot, unowned by the mount and untouched by
# either boot.
docker run --rm -v "$vol:/home/openclaw" --entrypoint sh "$img" -c '
  test "$(cat /home/openclaw/.local/bin/openclaw)" = "#!/bin/sh
exit 99"
  test "$(stat -c %U:%a /home/openclaw/.local/bin/openclaw)" = node:755
'

echo "== simulate a start that never became healthy"
docker run --rm -v "$vol:/home/openclaw" --entrypoint sh "$img" -c '
  d=/home/openclaw/.openclaw/state/openclaw-systemd
  echo 0 > $d/start-pending
  # The halt above stopped the gateway on request, which the next start would
  # (rightly) treat as interrupted. A failed start is one no stop was recorded
  # for: point the start record at an invocation that never was stopped.
  echo 00000000000000000000000000000000 > $d/start-invocation
  chown 1000:1000 $d/start-pending $d/start-invocation
'

echo "== second boot (unit already on the volume, fresh /run)"
docker start boot >/dev/null
wait_ready
logs=$(docker logs boot 2>&1)
grep -q "bootstrap: gateway unit already installed" <<<"$logs"
# The planted marker means the last start never got healthy: repair once.
grep -q 'repair: running doctor --fix (previous start never became healthy (repair 1 of 2))' <<<"$logs"
test "$(doctor_runs)" = 2
wait_pending_cleared
docker exec boot sh -ec '
  f=/home/openclaw/.openclaw/gateway.systemd.env
  test "$(cat "$f")" = "CI_OPERATOR_KEY=kept"
  test "$(stat -c %U:%a "$f")" = node:600
'
docker exec boot openclaw-probe-live

# The fd-warning recorder is on by default: the first start seeded the switch,
# fd-trace-env wrote the runtime env file, and the gateway process (uid 1000
# reads its own /proc entry) has --require <image preload> in NODE_OPTIONS.
gateway_nodeopts() {
  local pid
  pid=$(as_node systemctl --user show -p MainPID --value openclaw-gateway.service)
  test "$pid" -gt 0
  as_node sh -c 'tr "\0" "\n" < /proc/$1/environ' _ "$pid" | grep '^NODE_OPTIONS=' || true
}
fd_pre=/usr/local/libexec/openclaw-systemd/fd-warning-trace.cjs

echo "== the gateway environment carries the fd-warning recorder (on by default)"
docker exec boot test -f /home/openclaw/.openclaw/debug/fd-warning-trace.on
docker exec boot test -f "$fd_pre"
logs=$(docker logs boot 2>&1)
grep -q "fd-trace: recorder on (NODE_OPTIONS gets --require $fd_pre)" <<<"$logs"
got=$(gateway_nodeopts); echo "gateway env: $got"
test "$got" = "NODE_OPTIONS=--require $fd_pre"

echo "== a fail-closed repair holds the gateway down but keeps the container live"
# Doctor is simulated as failing through the user manager's environment (which
# every unit it starts inherits), and a repair is forced. The gateway must
# refuse to start, systemd's automatic restarts must not re-run Doctor, and
# once the unit gives up the liveness probe must still pass so Kubernetes does
# not restart-loop the container.
as_node systemctl --user set-environment OPENCLAW_SYSTEMD_TEST_SIMULATE=fail
docker exec boot sh -ec '
  st=/home/openclaw/.openclaw/state/openclaw-systemd
  touch $st/force-repair; chown 1000:1000 $st/force-repair
'
as_node systemctl --user restart openclaw-gateway.service || true
held=
for _ in $(seq 1 60); do
  out=$(docker exec boot openclaw-probe-live 2>&1) && grep -q 'held stopped by a failed repair' <<<"$out" && { held=1; break; }
  sleep 3
done
test -n "$held" || { printf '%s\n' "$out"; echo "probe never reported the repair-blocked gateway as live"; exit 1; }
test "$(as_node systemctl --user is-failed openclaw-gateway.service)" = failed
if docker exec boot openclaw-probe-ready; then echo "gateway answering despite a failed repair"; exit 1; fi
docker exec boot test -f /home/openclaw/.openclaw/state/openclaw-systemd/repair-blocked
docker exec boot test ! -e /home/openclaw/.openclaw/MAINTENANCE
docker exec boot test ! -e /home/openclaw/.openclaw/state/openclaw-systemd/repair-in-progress
test "$(count_log 'repair: running doctor --fix (forced')" = 1
# A further start (as after a pod restart) fails fast on the block: Doctor
# does not run again, and the container is still live.
as_node systemctl --user reset-failed openclaw-gateway.service
as_node systemctl --user start openclaw-gateway.service && { echo "blocked gateway started"; exit 1; }
logs=$(docker logs boot 2>&1)
grep -q 'repair: .*not retrying automatically' <<<"$logs"
test "$(count_log 'repair: running doctor --fix (forced')" = 1
docker exec boot openclaw-probe-live

echo "== retry after fixing the cause: newer force-repair, then start"
as_node systemctl --user unset-environment OPENCLAW_SYSTEMD_TEST_SIMULATE
# As root, with a hostile PATH that puts a writable directory first (as a
# kubectl exec's PATH does with ~/.local/bin): none of the planted commands may
# run, because repair-retry pins PATH before any lookup.
docker exec boot sh -ec '
  rm -rf /tmp/evil; mkdir /tmp/evil; chown 1000:1000 /tmp/evil
  for c in getent setpriv env systemctl openclaw cut dirname id sed head cat touch rm mkdir flock date; do
    printf "#!/bin/sh\ntouch /tmp/evil/ran\nexit 99\n" > /tmp/evil/$c; chmod 755 /tmp/evil/$c
  done
'
docker exec -e PATH=/tmp/evil:/usr/local/bin:/usr/bin:/bin boot /usr/local/libexec/openclaw-systemd/repair-retry
docker exec boot test ! -e /tmp/evil/ran
# Run as root, it must leave nothing root-owned in the state directory.
docker exec boot sh -ec '
  st=/home/openclaw/.openclaw/state/openclaw-systemd
  test -z "$(find $st ! -user node)"
  test "$(stat -c %U $st/maintenance.lock)" = node
'
wait_ready
docker exec boot sh -ec '
  st=/home/openclaw/.openclaw/state/openclaw-systemd
  test ! -e $st/repair-blocked; test ! -e $st/force-repair
'
test "$(count_log 'repair: running doctor --fix (forced')" = 2
wait_pending_cleared
wait_marker_cleared
docker exec boot openclaw-probe-live

echo "== switch removed: the gateway restarts without the recorder, and it stays off"
as_node rm -f /home/openclaw/.openclaw/debug/fd-warning-trace.on
docker exec boot oc gateway stop --force
docker exec boot oc gateway start
wait_ready
got=$(gateway_nodeopts); echo "gateway env: ${got:-<no NODE_OPTIONS>}"
case "$got" in '' | NODE_OPTIONS=) ;; *) echo "recorder still in NODE_OPTIONS"; exit 1 ;; esac
docker exec boot test ! -e /home/openclaw/.openclaw/debug/fd-warning-trace.on

echo "== bind mount re-applies on a fresh /run after restart"
check_root_openclaw_shadow
halt
docker rm -f boot >/dev/null
docker volume rm -f "$vol" >/dev/null
trap - EXIT
echo "boot test passed"
