#!/bin/sh
# Tests for the standalone supervisor.
#
#   ./test.sh BIN [CT_BIN]
#
# BIN is the normal build. CT_BIN is optional: a build whose directories are
# all overridden at compile time (see the Makefile), used to test the
# "compile-time definition" step of the setting priority.
set -eu

BIN=${1:-./supervisor}
CT_BIN=${2:-}

# The host environment must not leak into the layout tests.
unset ROOT_DIR

T=$(mktemp -d "${TMPDIR:-/tmp}/supervisor-test.XXXXXX")
ROOT=$T/root
SERVER=$ROOT/etc/init.d
BOOT=$ROOT/etc/rc.d
RCS=$ROOT/etc_ro/rcS # run by the wrapper, never by the supervisor
STATE=$T/state
SOCK=$STATE/control.sock
SPID=
FPID=
EFPID=

cleanup() {
    for p in "$SPID" "$FPID" "$EFPID"; do
        if [ -n "$p" ]; then
            kill -TERM "$p" 2>/dev/null || true
            wait "$p" 2>/dev/null || true
        fi
    done
    chmod -R u+rwx "$T" 2>/dev/null || true
    rm -rf "$T"
}
trap cleanup EXIT INT TERM

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Directory settings: default < compile-time < environment < command line
# ---------------------------------------------------------------------------

# Print the resolved layout of one invocation. The supervisor logs it first
# and then exits at once, because a state directory below /dev/null cannot be
# created. That way the host's real /usr/java and /userconfig are never touched.
layout() {
    "$@" --state /dev/null/state 2>&1 >/dev/null |
        sed -n 's/^.* action=config pid=0 pgid=0 \(root=.*\) state=.*$/\1/p'
}

expect_layout() {
    want=$1
    shift
    got=$(layout "$@")
    [ "$got" = "$want" ] || fail "layout: want [$want] got [$got] for: $*"
}

expect_rejected() {
    pattern=$1
    shift
    if "$@" --state /dev/null/state >/dev/null 2>"$T/err"; then
        fail "accepted: $*"
    fi
    grep -q "$pattern" "$T/err" || fail "no '$pattern' in: $(cat "$T/err")"
}

# 1. built-in defaults
expect_layout "root=/usr/java boot=/usr/java/etc/rc.d server=/usr/java/etc/init.d" \
    "$BIN"

# 2. the environment overrides the default; boot and server follow root
expect_layout "root=/e/r boot=/e/r/etc/rc.d server=/e/r/etc/init.d" \
    env ROOT_DIR=/e/r "$BIN"

# 3. the command line overrides the environment
expect_layout "root=/c/r boot=/c/r/etc/rc.d server=/c/r/etc/init.d" \
    env ROOT_DIR=/e/r "$BIN" --root /c/r

# 4. an empty environment variable counts as unset
expect_layout "root=/usr/java boot=/usr/java/etc/rc.d server=/usr/java/etc/init.d" \
    env ROOT_DIR= "$BIN"

# 5. invalid values
expect_rejected "absolute" "$BIN" --root relative/dir
expect_rejected "absolute" env ROOT_DIR=relative "$BIN"
expect_rejected "unknown option" "$BIN" --nope
# The directory options of the older layout are gone: they are unknown now.
expect_rejected "unknown option" "$BIN" --config /e/c
expect_rejected "unknown option" "$BIN" --boot /e/b
expect_rejected "unknown option" "$BIN" --server /e/s
# --root is the last argument, so it has no value
if "$BIN" --state /dev/null/state --root >/dev/null 2>"$T/err"; then
    fail "--root without a value was accepted"
fi
grep -q 'requires a value' "$T/err" || fail "no 'requires a value' in: $(cat "$T/err")"

# 6. compile-time definition
if [ -n "$CT_BIN" ]; then
    expect_layout "root=/ct/root boot=/ct/root/etc/rc.d server=/ct/root/etc/init.d" \
        "$CT_BIN"
    # the environment and the command line still win over it
    expect_layout "root=/e/r boot=/e/r/etc/rc.d server=/e/r/etc/init.d" \
        env ROOT_DIR=/e/r "$CT_BIN"
    expect_layout "root=/c/r boot=/c/r/etc/rc.d server=/c/r/etc/init.d" \
        env ROOT_DIR=/e/r "$CT_BIN" --root /c/r
    # an empty environment variable does not hide the compile-time value
    expect_layout "root=/ct/root boot=/ct/root/etc/rc.d server=/ct/root/etc/init.d" \
        env ROOT_DIR= "$CT_BIN"
fi

# `supervisor help` (also -h and --help) prints the usage and exits at once: it neither
# starts the daemon nor touches the file system.
for word in help -h --help; do
    HELP_OUT=$("$BIN" --state "$T/never/state" "$word" 2>&1) || fail "supervisor $word exited $?"
    echo "$HELP_OUT" | grep -q '^Usage: ' || fail "supervisor $word printed no usage: $HELP_OUT"
    echo "$HELP_OUT" | grep -q -- '--root' || fail "supervisor $word does not list the options"
done
[ ! -e "$T/never" ] || fail "supervisor help created its state directory"

# ---------------------------------------------------------------------------
# Service fixtures
# ---------------------------------------------------------------------------

mkdir -p "$SERVER" "$BOOT" "$STATE"

make_service() {
    name=$1
    body=$2
    printf '%s\n' "$body" >"$SERVER/$name"
    chmod 755 "$SERVER/$name"
}

enable_link() {
    name=$1
    order=$2
    ln -s "$SERVER/$name" "$BOOT/S$order$name"
    ln -s "$SERVER/$name" "$BOOT/K$order$name"
}

request() {
    python3 - "$SOCK" "$@" <<'PY'
import socket, sys
sock, rid, cmd = sys.argv[1:4]
arg = sys.argv[4] if len(sys.argv) > 4 else None
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(8)
s.connect(sock)
s.sendall((rid + ' ' + cmd + (' ' + arg if arg else '') + '\n').encode())
print(s.recv(4096).decode().strip())
PY
}

wait_for_socket() {
    for i in $(seq 1 80); do
        [ -S "$SOCK" ] && return 0
        sleep .05
    done
    fail "control socket $SOCK did not appear"
}

# The control client is the same binary started under another name.
SYSTEMCTL=$T/systemctl
ln "$BIN" "$SYSTEMCTL" 2>/dev/null || cp "$BIN" "$SYSTEMCTL"

# Run systemctl against the current $SOCK; sets CTL_RC and CTL_OUT (stdout + stderr).
ctl() {
    CTL_RC=0
    CTL_OUT=$("$SYSTEMCTL" --socket "$SOCK" "$@" 2>&1) || CTL_RC=$?
}

# $ROOT_DIR/etc_ro/rcS belongs to the wrapper. If the supervisor ever ran it again, this
# would leave a trace.
mkdir -p "$(dirname "$RCS")"
printf '%s\n' '#!/bin/sh
printf "rcS ran\n" >> "$SUPERVISOR_STATE_DIR/../actions.log"
exit 0' >"$RCS"
chmod 755 "$RCS"

make_service beta '#!/bin/sh
# supervisor:Type=oneshot
# supervisor:Mode=serial
# supervisor:Start=10
# supervisor:Stop=10
printf "beta:$1\\n" >> "$SUPERVISOR_STATE_DIR/../actions.log"
if [ "$1" = initial ]; then printf "beta-initial-pid:[%s][%s]\\n" "$SUPERVISOR_PID" "$SUPERVISOR_PGID" >> "$SUPERVISOR_STATE_DIR/../actions.log"; printf "beta-env:[%s]\\n" "$ROOT_DIR" >> "$SUPERVISOR_STATE_DIR/../actions.log"; printf "beta-path:%s\\n" "$PATH" >> "$SUPERVISOR_STATE_DIR/../actions.log"; fi
exit 0'

make_service alpha '#!/bin/sh
# supervisor:Type=oneshot
# supervisor:Mode=serial
# supervisor:Start=20
# supervisor:Stop=20
if [ "$1" = cleanup ]; then printf "alpha-cleanup-pid:%s:%s\\n" "$SUPERVISOR_PID" "$SUPERVISOR_PGID" >> "$SUPERVISOR_STATE_DIR/../actions.log"; fi
printf "alpha:$1\\n" >> "$SUPERVISOR_STATE_DIR/../actions.log"
exit 0'

make_service resp '#!/bin/sh
# supervisor:Type=respawn
# supervisor:Mode=parallel
# supervisor:Start=30
# supervisor:Stop=30
# supervisor:StartLimitIntervalSec=1
# supervisor:StartLimitBurst=3
# supervisor:RestartSec=0
printf "resp:$1\\n" >> "$SUPERVISOR_STATE_DIR/../actions.log"
if [ "$1" = start ]; then n=0; [ -f "$SUPERVISOR_STATE_DIR/count" ] && n=$(cat "$SUPERVISOR_STATE_DIR/count"); n=$((n+1)); echo "$n" > "$SUPERVISOR_STATE_DIR/count"; exit 1; fi
exit 0'

make_service daemon '#!/bin/sh
# supervisor:Type=respawn
# supervisor:Mode=parallel
# supervisor:Start=40
# supervisor:Stop=40
# supervisor:StartLimitIntervalSec=30
# supervisor:StartLimitBurst=5
printf "daemon:$1\\n" >> "$SUPERVISOR_STATE_DIR/../actions.log"
case "$1" in
  start) trap "exit 0" TERM INT; while :; do sleep .05; done ;;
  stop) kill -TERM "$SUPERVISOR_PID" 2>/dev/null || true; exit 0 ;;
  *) exit 0 ;;
esac'

make_service async '#!/bin/sh
# supervisor:Type=oneshot
# supervisor:Mode=parallel
# supervisor:Start=45
# supervisor:Stop=45
printf "async:start\\n" >> "$SUPERVISOR_STATE_DIR/../actions.log"
[ "$1" = start ] && sleep 1 && printf "async:done\\n" >> "$SUPERVISOR_STATE_DIR/../actions.log"
exit 0'

make_service after_async '#!/bin/sh
# supervisor:Type=oneshot
# supervisor:Mode=serial
# supervisor:Start=46
# supervisor:Stop=46
printf "after_async:$1\\n" >> "$SUPERVISOR_STATE_DIR/../actions.log"
exit 0'

make_service timeout '#!/bin/sh
# supervisor:Type=oneshot
# supervisor:Mode=parallel
# supervisor:Start=50
# supervisor:Stop=50
# supervisor:StartTimeoutSec=1
# supervisor:TerminateTimeoutSec=2
printf "timeout:$1\\n" >> "$SUPERVISOR_STATE_DIR/../actions.log"
if [ "$1" = start ]; then trap '\''sleep 1; exit 0'\'' TERM; sleep 10; fi
exit 0'

make_service bad '#!/bin/sh
# supervisor:Type=oneshot
# supervisor:Start=60
# supervisor:Stop=60
# supervisor:StartLimitBurst=0
exit 0'

make_service duplicate '#!/bin/sh
# supervisor:Type=oneshot
# supervisor:Type=respawn
# supervisor:Start=70
# supervisor:Stop=70
exit 0'

# Deliberately invalid ordinary file: it must never be executed.
make_service no_shebang 'exit 0'

enable_link beta 10
enable_link alpha 20
enable_link resp 30
enable_link daemon 40
enable_link async 45
enable_link after_async 46
enable_link timeout 50
enable_link bad 60
enable_link duplicate 70
enable_link no_shebang 80

# --root only: boot and server are derived from it.
PATH="$PATH:/test/marker" "$BIN" --root "$ROOT" --state "$STATE" \
    --socket "$SOCK" 2>"$T/supervisor.log" &
SPID=$!
wait_for_socket

h=$(request 1 help)
echo "$h" | grep -q ' 0 ' || fail "help: $h"
e=$(request 2 status bad)
echo "$e" | grep -q 'config-error' || fail "bad: $e"
d=$(request 3 status duplicate)
echo "$d" | grep -q 'config-error' || fail "duplicate: $d"

# The S links are started in order, and the supervisor leaves rcS alone.
first=$(head -n 12 "$STATE/actions.log" 2>/dev/null || true)
! grep -q "^rcS ran" "$STATE/actions.log" || fail "the supervisor ran rcS"
# Every action, and so every process a service starts, gets ROOT_DIR as this
# supervisor resolved them, and the PATH the supervisor itself was started with.
printf '%s\n' "$first" | grep -qxF "beta-env:[$ROOT]" || fail "ROOT_DIR not passed on: $first"
printf '%s\n' "$first" | grep -qxF "beta-path:$PATH:/test/marker" || fail "PATH not passed on: $first"
# An action with no start process behind it sees empty (not "0") PID and PGID.
printf '%s\n' "$first" | grep -q '^beta-initial-pid:\[\]\[\]$' || fail "initial PID/PGID not empty: $first"
printf '%s\n' "$first" | grep -q '^beta:initial$'
printf '%s\n' "$first" | grep -q '^beta:start$'
printf '%s\n' "$first" | grep -q '^alpha:initial$'
printf '%s\n' "$first" | grep -q '^alpha:start$'
grep -Eq '^alpha-cleanup-pid:[1-9][0-9]*:[1-9][0-9]*$' "$STATE/actions.log"

# Parallel oneshot start is pending while the next serial service runs.
for i in $(seq 1 40); do
    [ "$(grep -c '^async:done$' "$STATE/actions.log" 2>/dev/null || true)" -ge 1 ] && break
    sleep .05
done
async_done=$(grep -n '^async:done$' "$STATE/actions.log" | head -n 1 | cut -d: -f1)
after_start=$(grep -n '^after_async:initial$' "$STATE/actions.log" | head -n 1 | cut -d: -f1)
[ -n "$async_done" ] && [ -n "$after_start" ] && [ "$after_start" -lt "$async_done" ]

# The failing respawn is rate limited, and timeout is stopped without a pipe deadlock.
for i in $(seq 1 100); do
    r=$(request 4 status resp)
    echo "$r" | grep -q 'rate-limited' && break
    sleep .05
done
echo "$r" | grep -q 'rate-limited'
for i in $(seq 1 100); do
    t=$(request 5 status timeout)
    echo "$t" | grep -q 'start-failed' && break
    sleep .05
done
echo "$t" | grep -q 'start-failed'

# Running respawn service can be stopped and started with the documented ABI.
s=$(request 6 stop daemon)
echo "$s" | grep -q ' 0 '
s=$(request 7 start daemon)
echo "$s" | grep -q ' 0 '
s=$(request 8 status daemon)
echo "$s" | grep -q 'running'

# systemctl: same requests through the control client, result code as exit status.
ctl status daemon
[ "$CTL_RC" = 0 ] || fail "systemctl status: rc=$CTL_RC $CTL_OUT"
echo "$CTL_OUT" | grep -q 'state=running' || fail "systemctl status output: $CTL_OUT"
ctl stop daemon
[ "$CTL_RC" = 0 ] || fail "systemctl stop: rc=$CTL_RC $CTL_OUT"
ctl status daemon
echo "$CTL_OUT" | grep -q 'state=stopped' || fail "daemon not stopped: $CTL_OUT"
ctl start daemon
[ "$CTL_RC" = 0 ] || fail "systemctl start: rc=$CTL_RC $CTL_OUT"
ctl status daemon
echo "$CTL_OUT" | grep -q 'state=running' || fail "daemon not running again: $CTL_OUT"
ctl status no-such-service
[ "$CTL_RC" = 1 ] || fail "unknown service should exit 1, got $CTL_RC: $CTL_OUT"
echo "$CTL_OUT" | grep -q 'service not found' || fail "unknown service message: $CTL_OUT"
ctl no-such-command daemon
[ "$CTL_RC" = 1 ] || fail "unknown command should exit 1, got $CTL_RC: $CTL_OUT"
ctl help
[ "$CTL_RC" = 0 ] || fail "systemctl help: rc=$CTL_RC $CTL_OUT"
ctl status
[ "$CTL_RC" = 1 ] || fail "status without a service should exit 1, got $CTL_RC: $CTL_OUT"
ctl status 'a b'
[ "$CTL_RC" = 1 ] || fail "name with a space should be rejected, got $CTL_RC: $CTL_OUT"
echo "$CTL_OUT" | grep -q 'invalid' || fail "invalid name message: $CTL_OUT"
CTL_RC=0
"$SYSTEMCTL" --help >"$T/ctl.out" 2>&1 || CTL_RC=$?
[ "$CTL_RC" = 0 ] && grep -q '^Usage: systemctl' "$T/ctl.out" || fail "systemctl --help"
CTL_RC=0
CTL_OUT=$("$SYSTEMCTL" --socket "$T/no-such.sock" status daemon 2>&1) || CTL_RC=$?
[ "$CTL_RC" = 6 ] || fail "unreachable supervisor should exit 6, got $CTL_RC: $CTL_OUT"
echo "$CTL_OUT" | grep -q 'cannot reach' || fail "unreachable message: $CTL_OUT"

# Only the owner may open the socket (root ignores modes). A refused connect is "denied" (7).
[ "$(stat -c %a "$SOCK")" = 600 ] || fail "control socket mode is $(stat -c %a "$SOCK"), want 600"
chmod 000 "$SOCK"
ctl status daemon
CLOSED_RC=$CTL_RC
CLOSED_OUT=$CTL_OUT
# help is for anybody: answered by the client itself, so a closed socket does not matter
ctl help
HELP_RC=$CTL_RC
HELP_OUT=$CTL_OUT
ctl help start
HELP_TOPIC_RC=$CTL_RC
HELP_TOPIC_OUT=$CTL_OUT
ctl help nosuchtopic
HELP_BAD_RC=$CTL_RC
chmod 600 "$SOCK"
if [ "$(id -u)" != 0 ]; then
    [ "$CLOSED_RC" = 7 ] || fail "closed socket should exit 7, got $CLOSED_RC: $CLOSED_OUT"
    echo "$CLOSED_OUT" | grep -q 'cannot reach' || fail "closed socket message: $CLOSED_OUT"
    [ "$HELP_RC" = 0 ] || fail "help should work on a closed socket, got $HELP_RC: $HELP_OUT"
    echo "$HELP_OUT" | grep -q '^Usage: systemctl' || fail "help text: $HELP_OUT"
    [ "$HELP_TOPIC_RC" = 0 ] || fail "help COMMAND on a closed socket: $HELP_TOPIC_RC"
    echo "$HELP_TOPIC_OUT" | grep -q 'start SERVICE' || fail "help COMMAND text: $HELP_TOPIC_OUT"
    [ "$HELP_BAD_RC" = 1 ] || fail "help on an unknown topic should exit 1, got $HELP_BAD_RC"
fi
# ... and it needs no supervisor at all
CTL_RC=0
CTL_OUT=$("$SYSTEMCTL" --socket "$T/no-supervisor-here.sock" help 2>&1) || CTL_RC=$?
[ "$CTL_RC" = 0 ] && echo "$CTL_OUT" | grep -q '^Usage: systemctl' || fail "help without a supervisor: $CTL_RC $CTL_OUT"
ctl status daemon
[ "$CTL_RC" = 0 ] || fail "socket not usable again after chmod: rc=$CTL_RC $CTL_OUT"

# Leave the startup-only invalid fixtures disabled before testing a clean reload.
rm -f "$BOOT/S60bad" "$BOOT/K60bad" "$BOOT/S70duplicate" "$BOOT/K70duplicate" \
    "$BOOT/S80no_shebang" "$BOOT/K80no_shebang"
r=$(request 9 reload-config)
echo "$r" | grep -q ' 0 running ' || fail "reload-config: $r"

# An entry that names no service script is logged and ignored; daemon is not affected.
ln -s /nonexistent/daemon "$BOOT/S99nosuch"
ln -s daemon "$BOOT/K99nosuch"
r=$(request 91 reload-config)
echo "$r" | grep -q ' 0 running ' || fail "unknown entry made the reload fail: $r"
s=$(request 92 status daemon)
echo "$s" | grep -q 'running' || fail "unknown entry changed daemon: $s"
rm -f "$BOOT/S99nosuch" "$BOOT/K99nosuch"

# A bad metadata reload is rejected atomically and does not disturb the running instance.
make_service daemon '#!/bin/sh
# supervisor:Type=respawn
# supervisor:Mode=parallel
# supervisor:Start=40
# supervisor:Stop=40
# supervisor:Unknown=bad
exit 0'
r=$(request 10 reload-config)
echo "$r" | grep -q ' 2 degraded ' || fail "bad reload: $r"
s=$(request 11 status daemon)
echo "$s" | grep -q 'running'
make_service daemon '#!/bin/sh
# supervisor:Type=respawn
# supervisor:Mode=parallel
# supervisor:Start=40
# supervisor:Stop=40
# supervisor:StartLimitIntervalSec=30
# supervisor:StartLimitBurst=5
printf "daemon:$1\\n" >> "$SUPERVISOR_STATE_DIR/../actions.log"
case "$1" in
  start) trap "exit 0" TERM INT; while :; do sleep .05; done ;;
  stop) kill -TERM "$SUPERVISOR_PID" 2>/dev/null || true; exit 0 ;;
  *) exit 0 ;;
esac'
r=$(request 12 reload-config)
echo "$r" | grep -q ' 0 running ' || fail "good reload: $r"

# Force the second temporary link creation to fail; no half-enable S link may remain.
request 13 disable daemon >/dev/null
mkdir "$BOOT/.supervisor.K.$SPID"
r=$(request 14 enable daemon)
echo "$r" | grep -q ' 3 ' || fail "enable should fail: $r"
[ ! -e "$BOOT/S40daemon" ] || fail "half-enabled S link left behind"
rmdir "$BOOT/.supervisor.K.$SPID"
r=$(request 15 enable daemon)
echo "$r" | grep -q ' 0 ' || fail "enable: $r"
[ -L "$BOOT/S40daemon" ] && [ -L "$BOOT/K40daemon" ]

# enable leaves SERVER_DIR alone and creates the relative links ../init.d/daemon.
[ "$(readlink "$BOOT/S40daemon")" = "../init.d/daemon" ] || fail "S link target"
[ "$(readlink "$BOOT/K40daemon")" = "../init.d/daemon" ] || fail "K link target"
[ ! -e "$SERVER/S40daemon" ] && [ ! -e "$SERVER/K40daemon" ] || fail "links created in SERVER_DIR"

# Enable/disable changes only links and does not implicitly stop a service.
x=$(request 16 disable daemon)
echo "$x" | grep -q ' 0 '
[ ! -e "$BOOT/S40daemon" ] && [ ! -e "$BOOT/K40daemon" ]
x=$(request 17 enable daemon)
echo "$x" | grep -q ' 0 ' || fail "enable again: $x"
[ -L "$BOOT/S40daemon" ] && [ -L "$BOOT/K40daemon" ]

# SIGHUP is handled by the event loop rather than terminating the daemon.
kill -HUP "$SPID"
sleep .1
if ! kill -0 "$SPID" 2>/dev/null; then
    cat "$T/supervisor.log" >&2
    fail "SIGHUP killed the supervisor"
fi
kill -TERM "$SPID"
wait "$SPID"
SPID=

# cleanup and uninitial ran for a completed oneshot during shutdown.
grep -q '^alpha:cleanup$' "$STATE/actions.log"
grep -q '^alpha:uninitial$' "$STATE/actions.log"

# ---------------------------------------------------------------------------
# First boot: BOOT_DIR does not exist yet and enable has to create it.
# ---------------------------------------------------------------------------

FB=$T/firstboot
mkdir -p "$FB/root/etc/init.d" "$FB/state"
printf '%s\n' '#!/bin/sh
# supervisor:Type=oneshot
# supervisor:Start=10
# supervisor:Stop=90
[ "$1" = start ] && printf "%s" "$PATH" > "$SUPERVISOR_STATE_DIR/../path"
exit 0' >"$FB/root/etc/init.d/svc"
chmod 755 "$FB/root/etc/init.d/svc"

SOCK=$FB/state/control.sock
# No PATH of its own: the actions then get the standard one.
env -u PATH "$BIN" --root "$FB/root" --state "$FB/state" --socket "$SOCK" \
    2>"$FB/log" &
FPID=$!
wait_for_socket

[ ! -e "$FB/root/etc/rc.d" ] || fail "BOOT_DIR should not exist yet"
s=$(request 1 status svc)
echo "$s" | grep -q 'disabled' || fail "svc before enable: $s"
x=$(request 2 enable svc)
echo "$x" | grep -q ' 0 ' || fail "first-boot enable: $x"
[ "$(readlink "$FB/root/etc/rc.d/S10svc")" = "../init.d/svc" ] || fail "S10svc"
[ "$(readlink "$FB/root/etc/rc.d/K90svc")" = "../init.d/svc" ] || fail "K90svc"
s=$(request 3 status svc)
echo "$s" | grep -q 'stopped' || fail "svc after enable: $s"
ctl start svc
[ "$CTL_RC" = 0 ] || fail "start svc: rc=$CTL_RC $CTL_OUT"
for i in $(seq 1 50); do
    [ -f "$FB/state/path" ] && break
    sleep .1
done
[ "$(cat "$FB/state/path" 2>/dev/null)" = "/usr/sbin:/usr/bin:/sbin:/bin" ] ||
    fail "default PATH for actions: $(cat "$FB/state/path" 2>/dev/null)"
kill -TERM "$FPID"
wait "$FPID"
FPID=

# ---------------------------------------------------------------------------
# Who may give orders: root and the user running the supervisor, nobody else.
# ---------------------------------------------------------------------------

# Only a different uid can be a stranger, and an unprivileged test cannot become one. So the
# supervisor is made to believe its own euid is 4242 (a tiny LD_PRELOAD library, used here
# only); the real credential check then sees the very same user as someone else.
printf '#include <unistd.h>\nuid_t geteuid(void) { return 4242; }\n' >"$T/fake_euid.c"
if cc -shared -fPIC -o "$T/fake_euid.so" "$T/fake_euid.c" 2>/dev/null; then
    PC=$T/peer
    mkdir -p "$PC/root/etc/init.d" "$PC/state"
    SOCK=$PC/state/control.sock
    LD_PRELOAD="$T/fake_euid.so" ASAN_OPTIONS=verify_asan_link_order=0 \
        "$BIN" --root "$PC/root" --state "$PC/state" --socket "$SOCK" \
        2>"$PC/log" &
    FPID=$!
    wait_for_socket
    # The socket file is ours and mode 600, so the connect succeeds; the supervisor refuses.
    ctl status nothing
    [ "$CTL_RC" = 7 ] || fail "a stranger should be denied (7), got $CTL_RC: $CTL_OUT"
    echo "$CTL_OUT" | grep -q 'permission denied' || fail "denied message: $CTL_OUT"
    # Raw requests: the supervisor refuses a stranger every request, help included. (The
    # systemctl client answers help itself and never asks, so a stranger still gets help.)
    for req in "71 help" "72 help start" "73 reload-config" "74 stop nothing"; do
        n=${req%% *}
        r=$(request $req)
        echo "$r" | grep -q "^$n 7 " || fail "request '$req' should be refused to a stranger: $r"
    done
    kill -TERM "$FPID"
    wait "$FPID"
    FPID=
else
    echo "note: cannot build the LD_PRELOAD helper; skipped the peer credential test"
fi

# ---------------------------------------------------------------------------
# No permission to keep its own state: the supervisor stops its services and exits.
# ---------------------------------------------------------------------------

if [ "$(id -u)" != 0 ]; then
    PM=$T/noperm
    mkdir -p "$PM/root/etc/init.d" "$PM/state"
    printf '%s\n' '#!/bin/sh
# supervisor:Type=oneshot
# supervisor:Start=10
# supervisor:Stop=10
exit 0' >"$PM/root/etc/init.d/late"
    chmod 755 "$PM/root/etc/init.d/late"
    SOCK=$PM/state/control.sock
    "$BIN" --root "$PM/root" --state "$PM/state" --socket "$SOCK" \
        2>"$PM/log" &
    FPID=$!
    wait_for_socket
    ctl enable late
    [ "$CTL_RC" = 0 ] || fail "enable late: rc=$CTL_RC $CTL_OUT"
    chmod 555 "$PM/state"
    ctl start late # its state directory can no longer be created
    [ "$CTL_RC" = 3 ] || fail "start without permission should fail (3), got $CTL_RC: $CTL_OUT"
    for i in $(seq 1 50); do
        kill -0 "$FPID" 2>/dev/null || break
        sleep .1
    done
    ! kill -0 "$FPID" 2>/dev/null || fail "the supervisor kept running without permission"
    RC=0
    wait "$FPID" || RC=$?
    FPID=
    [ "$RC" = 1 ] || fail "exit status should be 1, got $RC"
    grep -q 'cannot use' "$PM/log" || fail "no explanation in the log: $(cat "$PM/log")"
    chmod 755 "$PM/state"
fi

# And at startup: a state directory it may not create is a plain failure, not a hang.
if [ "$(id -u)" != 0 ]; then
    mkdir -p "$T/ro"
    chmod 555 "$T/ro"
    if "$BIN" --root "$ROOT" --state "$T/ro/state" --socket "$T/ro/s" \
        >/dev/null 2>"$T/err"; then
        fail "started with a state directory it cannot create"
    fi
    grep -q 'cannot create' "$T/err" || fail "startup error not explained: $(cat "$T/err")"
fi

# ---------------------------------------------------------------------------
# A respawn that cannot be started undoes `initial`.
# ---------------------------------------------------------------------------

# Whatever `initial` set up (a firewall rule, say) must not outlive the service. Normally that
# is `uninitial`'s job, but a respawn that never gets a process leaves nobody to call it. Two
# ways to get there: posix_spawn() fails for the respawn (made to happen by a small LD_PRELOAD
# library, used here only), and the service is disabled while it waits to be respawned.
cat >"$T/spawn_fail.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* While the file named by SPAWN_FAIL_FLAG exists, the "start" action cannot be spawned. */
int posix_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *fa,
                const posix_spawnattr_t *at, char *const argv[], char *const envp[])
{
    static int (*real)(pid_t *, const char *, const posix_spawn_file_actions_t *,
                       const posix_spawnattr_t *, char *const[], char *const[]);
    const char *flag = getenv("SPAWN_FAIL_FLAG");
    if (flag && argv && argv[0] && argv[1] && !strcmp(argv[1], "start") && !access(flag, F_OK)) {
        return EAGAIN;
    }
    if (!real) {
        *(void **)&real = dlsym(RTLD_NEXT, "posix_spawn");
    }
    return real(pid, path, fa, at, argv, envp);
}
EOF
if cc -shared -fPIC -o "$T/spawn_fail.so" "$T/spawn_fail.c" -ldl 2>/dev/null; then
    RF=$T/respawnfail
    mkdir -p "$RF/root/etc/init.d" "$RF/state"
    for svc in rf rd; do
        # start fails at once; RestartSec leaves a window before the respawn
        printf '%s\n' '#!/bin/sh
# supervisor:Type=respawn
# supervisor:Start=10
# supervisor:Stop=10
# supervisor:RestartSec=2
printf "%s:%s\n" "'$svc'" "$1" >> "$SUPERVISOR_STATE_DIR/../actions.log"
[ "$1" = start ] && exit 1
exit 0' >"$RF/root/etc/init.d/$svc"
        chmod 755 "$RF/root/etc/init.d/$svc"
    done
    SOCK=$RF/state/control.sock
    SPAWN_FAIL_FLAG="$RF/fail" LD_PRELOAD="$T/spawn_fail.so" ASAN_OPTIONS=verify_asan_link_order=0 \
        "$BIN" --root "$RF/root" --state "$RF/state" --socket "$SOCK" \
        2>"$RF/log" &
    FPID=$!
    wait_for_socket
    for svc in rf rd; do
        ctl enable $svc
        [ "$CTL_RC" = 0 ] || fail "enable $svc: rc=$CTL_RC $CTL_OUT"
        ctl start $svc
        [ "$CTL_RC" = 0 ] || fail "start $svc: rc=$CTL_RC $CTL_OUT"
    done
    for i in $(seq 1 100); do
        [ -f "$RF/state/actions.log" ] && grep -q '^rf:start$' "$RF/state/actions.log" &&
            grep -q '^rd:start$' "$RF/state/actions.log" && break
        sleep .05
    done
    grep -q '^rf:initial$' "$RF/state/actions.log" || fail "rf: no initial: $(cat "$RF/state/actions.log")"
    # both are now waiting for their respawn
    : >"$RF/fail"
    ctl disable rd
    [ "$CTL_RC" = 0 ] || fail "disable rd: rc=$CTL_RC $CTL_OUT"
    for i in $(seq 1 100); do
        grep -q '^rf:uninitial$' "$RF/state/actions.log" &&
            grep -q '^rd:uninitial$' "$RF/state/actions.log" && break
        sleep .1
    done
    grep -q '^rf:uninitial$' "$RF/state/actions.log" ||
        fail "respawn spawn failure did not undo initial: $(cat "$RF/state/actions.log")"
    grep -q '^rd:uninitial$' "$RF/state/actions.log" ||
        fail "disable during respawn wait did not undo initial: $(cat "$RF/state/actions.log")"
    # undone exactly once, never started again, and the reason for the failure stays visible
    for svc in rf rd; do
        [ "$(grep -c "^$svc:uninitial\$" "$RF/state/actions.log")" = 1 ] || fail "$svc: uninitial count"
        [ "$(grep -c "^$svc:start\$" "$RF/state/actions.log")" = 1 ] || fail "$svc: started again"
    done
    sleep .3
    ctl status rf
    echo "$CTL_OUT" | grep -q 'state=start-failed' || fail "rf state: $CTL_OUT"
    ctl status rd
    echo "$CTL_OUT" | grep -q 'state=disabled' || fail "rd state: $CTL_OUT"
    # the failed service can be started again once spawning works: initial runs again
    rm -f "$RF/fail"
    ctl enable rf
    ctl start rf
    [ "$CTL_RC" = 0 ] || fail "restart rf: rc=$CTL_RC $CTL_OUT"
    [ "$(grep -c '^rf:initial$' "$RF/state/actions.log")" = 2 ] || fail "rf: initial did not run again"
    kill -TERM "$FPID"
    wait "$FPID"
    FPID=
else
    echo "note: cannot build the LD_PRELOAD helper; skipped the respawn failure test"
fi

# ---------------------------------------------------------------------------
# An entry of any kind enables a service: absolute symlink, relative symlink, hard
# link, plain file. disable removes them all.
# ---------------------------------------------------------------------------
EF=$T/entries
mkdir -p "$EF/root/etc/init.d" "$EF/root/etc/rc.d" "$EF/state"
for name in abs rel hard plain; do
    printf '%s\n' '#!/bin/sh
# supervisor:Type=oneshot
# supervisor:Start=10
# supervisor:Stop=90
exit 0' >"$EF/root/etc/init.d/$name"
    chmod 755 "$EF/root/etc/init.d/$name"
done
ln -s "$EF/root/etc/init.d/abs" "$EF/root/etc/rc.d/S10abs"
ln -s "$EF/root/etc/init.d/abs" "$EF/root/etc/rc.d/K90abs"
ln -s ../init.d/rel "$EF/root/etc/rc.d/S10rel"
ln -s ../init.d/rel "$EF/root/etc/rc.d/K90rel"
ln "$EF/root/etc/init.d/hard" "$EF/root/etc/rc.d/S10hard"
ln "$EF/root/etc/init.d/hard" "$EF/root/etc/rc.d/K90hard"
printf 'entry\n' >"$EF/root/etc/rc.d/S10plain"
printf 'entry\n' >"$EF/root/etc/rc.d/K90plain"

SOCK=$EF/state/control.sock
"$BIN" --root "$EF/root" --state "$EF/state" --socket "$SOCK" 2>"$EF/log" &
EFPID=$!
wait_for_socket
for name in abs rel hard plain; do
    s=$(request 1 status "$name")
    echo "$s" | grep -q 'state=completed' || fail "$name entry not recognised: $s"
done
for name in abs rel hard plain; do
    x=$(request 2 disable "$name")
    echo "$x" | grep -q ' 0 ' || fail "disable $name: $x"
    s=$(request 3 status "$name")
    echo "$s" | grep -q 'state=disabled' || fail "$name still enabled after disable: $s"
done
kill -TERM "$EFPID"
wait "$EFPID" 2>/dev/null || true
EFPID=

printf '%s\n' 'supervisor tests: PASS'
