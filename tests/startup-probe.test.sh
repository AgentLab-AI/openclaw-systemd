#!/bin/sh
# openclaw-probe-startup against stubbed curl, systemctl, setpriv and
# journalctl. Each case's result is its exit code.
#
#   sh tests/startup-probe.test.sh                    # from a checkout
#   PROBE=/usr/local/bin/openclaw-probe-startup sh /tests/startup-probe.test.sh   # in the image
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
probe=${PROBE:-$root/rootfs/usr/local/bin/openclaw-probe-startup}
t=$(mktemp -d /tmp/startup-probe.XXXXXX)
trap 'rm -rf "$t"' EXIT
sb=$t/bin; home=$t/oc
mkdir -p "$sb" "$home"
die() { echo "FAIL: $*"; exit 1; }

cat > "$sb/curl" <<'EOS'
#!/bin/sh
[ "${STUB_HEALTHZ:-0}" = 1 ]
EOS
# setpriv stub: logs every call's flags to $t/setpriv.log. The stall marker's
# privilege drop (--clear-groups) is delegated to the REAL setpriv when the test
# runs as root (CI), so the write really happens as uid 1000; as an ordinary
# user it just runs the command. Every other call only drops the flags.
sp_log=$t/setpriv.log
: > "$sp_log"
cat > "$sb/setpriv" <<EOS
#!/bin/sh
echo "\$*" >> "$sp_log"
case " \$* " in
  *" --clear-groups "*) [ "\$(id -u)" != 0 ] || exec /usr/bin/setpriv "\$@" ;;
esac
while [ "\$1" != -- ]; do shift; done; shift; exec "\$@"
EOS
if [ "$(id -u)" = 0 ]; then chmod 755 "$t" "$sb"; fi
# STUB_STATE, STUB_ENTER and STUB_EXIT are the unit's ActiveState and the ages
# in seconds of ActiveEnterTimestamp / InactiveExitTimestamp.
cat > "$sb/systemctl" <<'EOS'
#!/bin/sh
case "$*" in
  *"show --timestamp=unix -p ActiveState -p ActiveEnterTimestamp -p InactiveExitTimestamp openclaw-gateway.service")
    [ -n "${STUB_NOBUS:-}" ] && exit 1
    now=$(date +%s)
    echo "ActiveState=$STUB_STATE"
    echo "ActiveEnterTimestamp=@$((now - ${STUB_ENTER:-0}))"
    echo "InactiveExitTimestamp=@$((now - ${STUB_EXIT:-0}))" ;;
  *) echo "unexpected systemctl $*" >&2; exit 2 ;;
esac
EOS
# One line of output when the unit wrote in the last 10 minutes, else nothing.
cat > "$sb/journalctl" <<'EOS'
#!/bin/sh
case "$*" in
  *"_SYSTEMD_USER_UNIT=openclaw-gateway.service"*"--since -10min"*) ;;
  *) echo "unexpected journalctl $*" >&2; exit 2 ;;
esac
[ "${STUB_JOURNAL:-0}" = 1 ] && echo "SQLite integrity check still running"
exit 0
EOS
chmod +x "$sb"/*

# want <exit> <label> [VAR=value ...]
want() {
  w=$1; label=$2; shift 2
  rc=0; out=$(env PATH=$sb:$PATH "$@" sh "$probe" "$home") || rc=$?
  [ "$rc" = "$w" ] || die "$label: exit $rc, want $w: $out"
}

echo "== /healthz answering passes whatever the unit says"
want 0 healthz STUB_HEALTHZ=1 STUB_STATE=failed
want 0 healthz-no-bus STUB_HEALTHZ=1 STUB_NOBUS=1 STUB_STATE=x

echo "== maintenance marker passes only while fresh"
touch "$home/MAINTENANCE"
want 0 marker STUB_STATE=inactive
touch -d '5 hours ago' "$home/MAINTENANCE"
want 1 stale-marker STUB_STATE=inactive
rm "$home/MAINTENANCE"
mkdir "$home/MAINTENANCE"
want 1 marker-is-a-directory STUB_STATE=inactive
rmdir "$home/MAINTENANCE"

echo "== progressing start passes"
# activating (Doctor or early start): measured from InactiveExitTimestamp
want 0 activating-logging STUB_STATE=activating STUB_EXIT=1800 STUB_ENTER=0 STUB_JOURNAL=1
# active but not healthy yet (the slow integrity scans): from ActiveEnterTimestamp
want 0 active-logging STUB_STATE=active STUB_ENTER=3000 STUB_EXIT=3500 STUB_JOURNAL=1
# just started: cannot have been silent for 10 minutes yet
want 0 fresh-start-silent STUB_STATE=activating STUB_EXIT=30 STUB_JOURNAL=0
want 0 fresh-active-silent STUB_STATE=active STUB_ENTER=599 STUB_JOURNAL=0

echo "== a start with no progress fails"
want 1 silent-activating STUB_STATE=activating STUB_EXIT=700 STUB_JOURNAL=0
want 1 silent-active STUB_STATE=active STUB_ENTER=1500 STUB_JOURNAL=0

echo "== 60 minutes in total is the line, even while logging"
want 0 just-under STUB_STATE=active STUB_ENTER=3599 STUB_JOURNAL=1
want 1 at-limit STUB_STATE=active STUB_ENTER=3600 STUB_JOURNAL=1
want 1 over-limit-activating STUB_STATE=activating STUB_EXIT=4000 STUB_JOURNAL=1

echo "== a gateway that is not starting fails"
for s in inactive failed deactivating reloading; do
  want 1 "state-$s" STUB_STATE=$s STUB_ENTER=10 STUB_EXIT=10 STUB_JOURNAL=1
done
want 1 no-user-manager STUB_NOBUS=1 STUB_STATE=active

echo "== a stall decision writes the stall marker; nothing else does"
sd=$home/state/openclaw-systemd
mkdir -p "$sd"
# the state dir is uid 1000's, as on the PVC (only matters when run as root)
if [ "$(id -u)" = 0 ]; then chmod 755 "$home" "$home/state"; chown 1000:1000 "$sd"; fi
echo inv-S > "$sd/start-invocation"
chmod 644 "$sd/start-invocation"
marked() { [ -f "$sd/stall-marker" ] && [ "$(cat "$sd/stall-marker")" = "$1" ] && [ ! -e "$sd/stall-marker.tmp" ]; }
# 10 minutes of silence
rm -f "$sd/stall-marker"
want 1 stall-silent STUB_STATE=active STUB_ENTER=1500 STUB_JOURNAL=0
marked inv-S || die "silent stall did not write the marker"
# over 60 minutes in total, even while logging
rm -f "$sd/stall-marker"
want 1 stall-limit STUB_STATE=activating STUB_EXIT=4000 STUB_JOURNAL=1
marked inv-S || die "60 minute stall did not write the marker"
# not a stall: every other exit, passing or failing
rm -f "$sd/stall-marker"
want 0 ok-healthz STUB_HEALTHZ=1 STUB_STATE=failed
want 0 ok-progressing STUB_STATE=active STUB_ENTER=1500 STUB_JOURNAL=1
want 0 ok-fresh STUB_STATE=activating STUB_EXIT=30 STUB_JOURNAL=0
for s in inactive failed deactivating reloading; do
  want 1 "nostall-$s" STUB_STATE=$s STUB_ENTER=1500 STUB_EXIT=1500 STUB_JOURNAL=0
done
want 1 nostall-no-bus STUB_NOBUS=1 STUB_STATE=active
touch -d '5 hours ago' "$home/MAINTENANCE"
want 1 nostall-stale-maintenance STUB_STATE=inactive
rm -f "$home/MAINTENANCE"
[ ! -e "$sd/stall-marker" ] || die "a non-stall probe result wrote the stall marker"

echo "== the marker is written as uid 1000 with no capabilities and no groups"
: > "$sp_log"
rm -f "$sd/stall-marker"
want 1 stall-identity STUB_STATE=active STUB_ENTER=1500 STUB_JOURNAL=0
marked inv-S || die "identity case did not write the marker"
grep -qxF -e '--reuid=1000 --regid=1000 --clear-groups --inh-caps=-all --bounding-set=-all -- sh -c' "$sp_log" \
  || grep -q -e '^--reuid=1000 --regid=1000 --clear-groups --inh-caps=-all --bounding-set=-all -- sh -c ' "$sp_log" \
  || die "marker write did not go through the uid 1000 no-capability setpriv: $(cat "$sp_log")"
if [ "$(id -u)" = 0 ]; then
  [ "$(stat -c %u "$sd/stall-marker")" = 1000 ] || die "marker is not owned by uid 1000"
fi
rm -f "$sd/stall-marker"

echo "== a planted symlink never lets the probe write through it"
secret=$t/rootfile
echo ORIGINAL > "$secret"
for plant in stall-marker.tmp stall-marker; do
  rm -f "$sd/stall-marker" "$sd/stall-marker.tmp"
  ln -s "$secret" "$sd/$plant"
  want 1 "stall-planted-$plant" STUB_STATE=active STUB_ENTER=1500 STUB_JOURNAL=0
  [ "$(cat "$secret")" = ORIGINAL ] || die "planted $plant: the link target was modified"
  [ -f "$sd/stall-marker" ] && [ ! -L "$sd/stall-marker" ] && [ "$(cat "$sd/stall-marker")" = inv-S ] \
    || die "planted $plant: marker is not a regular file holding the ID"
done
rm -f "$sd/stall-marker" "$sd/stall-marker.tmp"
# a planted start-invocation must not let the probe copy a file it cannot read
# as uid 1000 into the (uid 1000 readable) marker. Only meaningful as root.
if [ "$(id -u)" = 0 ]; then
  echo SECRET > "$secret"; chmod 600 "$secret"
  rm -f "$sd/start-invocation"; ln -s "$secret" "$sd/start-invocation"
  want 1 stall-planted-invocation STUB_STATE=active STUB_ENTER=1500 STUB_JOURNAL=0
  [ ! -e "$sd/stall-marker" ] || die "root read a planted start-invocation into the marker"
  rm -f "$sd/start-invocation"; echo inv-S > "$sd/start-invocation"; chmod 644 "$sd/start-invocation"
fi
ls "$sd" | grep -q '^\.stall-marker' && die "temp files left behind" || true
ls -A "$sd" | grep -q '^\.stall-marker\.' && die "temp files left behind"
rm -f "$secret"

# best effort: no recorded start, or an unwritable state dir, never changes the result
rm -f "$sd/start-invocation"
want 1 stall-no-invocation STUB_STATE=active STUB_ENTER=1500 STUB_JOURNAL=0
[ ! -e "$sd/stall-marker" ] || die "marker written without a known start"
echo inv-S > "$sd/start-invocation"
chmod 555 "$sd"
want 1 stall-unwritable STUB_STATE=active STUB_ENTER=1500 STUB_JOURNAL=0
chmod 755 "$sd"
[ ! -e "$sd/stall-marker" ] && [ ! -e "$sd/stall-marker.tmp" ] || { [ "$(id -u)" = 0 ] || die "marker written into an unwritable dir"; }
rm -f "$sd/stall-marker" "$sd/stall-marker.tmp"
rm -rf "$sd"

echo "== unusable timestamps fail instead of passing"
printf '%s\n' '#!/bin/sh' 'echo ActiveState=active' 'echo ActiveEnterTimestamp=' > "$sb/systemctl"
want 1 empty-timestamp STUB_JOURNAL=1
printf '%s\n' '#!/bin/sh' 'echo ActiveState=active' 'echo "ActiveEnterTimestamp=Sat 2020-01-01 00:00:00 UTC"' > "$sb/systemctl"
want 1 formatted-old-timestamp STUB_JOURNAL=1

echo "== the probe never hangs on a stuck systemctl or journalctl (under 15s)"
printf '%s\n' '#!/bin/sh' 'exec sleep 60' > "$sb/systemctl"
s=$(date +%s)
want 1 hung-systemctl
[ $(( $(date +%s) - s )) -lt 15 ] || die "hung systemctl held the probe for over 15s"

printf '%s\n' '#!/bin/sh' 'echo ActiveState=active' "echo ActiveEnterTimestamp=@\$(( \$(date +%s) - 1000 ))" > "$sb/systemctl"
printf '%s\n' '#!/bin/sh' 'exec sleep 60' > "$sb/journalctl"
s=$(date +%s)
# A timed-out journal query is not evidence of silence: pass, within the limit.
want 0 hung-journalctl
[ $(( $(date +%s) - s )) -lt 15 ] || die "hung journalctl held the probe for over 15s"

# ...but the 60 minute limit still applies to it.
printf '%s\n' '#!/bin/sh' 'echo ActiveState=active' "echo ActiveEnterTimestamp=@\$(( \$(date +%s) - 4000 ))" > "$sb/systemctl"
want 1 hung-journalctl-over-limit

echo "startup probe tests passed"
