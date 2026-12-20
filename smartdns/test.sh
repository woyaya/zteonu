#!/bin/sh
# Tests for rootfs/etc/init.d/smartdns, run by the real supervisor.
#
#   ./test.sh [SUPERVISOR_BIN]      (default: ../supervisor/supervisor, build it first)
#
# smartdns and iptables are replaced by fakes in a temporary tree: the fake smartdns just
# runs (and logs its pid), the fake iptables keeps its rules in a file. Nothing on the host
# is touched, and root is not needed.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
BIN=${1:-$HERE/../supervisor/supervisor}
BIN=$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")
[ -x "$BIN" ] || {
    echo "no supervisor at $BIN (make -C supervisor)" >&2
    exit 1
}

unset ROOT_DIR

T=$(mktemp -d "${TMPDIR:-/tmp}/smartdns-test.XXXXXX")
ROOT=$T/root
STATE=$T/state
FAKE=$T/fake # rules, call log and switches of the fakes
SOCK=$STATE/control.sock
PORT=8053
SPID=

cleanup() {
    if [ -n "$SPID" ]; then
        kill -TERM "$SPID" 2>/dev/null || true
        wait "$SPID" 2>/dev/null || true
    fi
    # anything the fake smartdns left behind
    for p in $(cat "$FAKE"/pids 2>/dev/null || true); do
        kill -KILL "$p" 2>/dev/null || true
    done
    rm -rf "$T"
}
trap cleanup EXIT INT TERM

fail() {
    echo "FAIL: $*" >&2
    echo "--- supervisor log" >&2
    cat "$T/supervisor.log" >&2 2>/dev/null || true
    echo "--- iptables.rules" >&2
    cat "$FAKE/iptables.rules" >&2 2>/dev/null || true
    echo "--- calls" >&2
    cat "$FAKE/calls" >&2 2>/dev/null || true
    exit 1
}

mkdir -p "$ROOT/etc/init.d" "$ROOT/usr/bin" "$ROOT/etc/smartdns" \
    "$STATE" "$FAKE" "$T/bin"
cp "$HERE/rootfs/etc/init.d/smartdns" "$ROOT/etc/init.d/smartdns"
chmod 755 "$ROOT/etc/init.d/smartdns"
mkdir -p "$ROOT/lib" && cp "$HERE/../rootfs/lib/common.sh" "$ROOT/lib/common.sh"
: >"$ROOT/etc/smartdns/smartdns.conf"

set_conf() { # IFACE [PROTOS]
    printf 'REDIRECT_IFACE=%s\nREDIRECT_PORT=%s\nREDIRECT_PROTOS="%s"\n' "$1" "$PORT" "${2:-udp}" \
        >"$ROOT/etc/smartdns/redirect.conf"
}
set_conf lo

# Fake iptables/ip6tables: only what the script uses, `-t nat -I|-D PREROUTING ...`.
# Switch file NAME.fail holds N: -I fails once N rules are installed (0: always).
cat >"$T/bin/iptables" <<EOF
#!/bin/sh
d=$FAKE
name=\$(basename "\$0")
echo "\$name \$*" >> "\$d/calls"
[ "\$1" = -t ] && [ "\$2" = nat ] || { echo "unexpected: \$*" >&2; exit 2; }
op=\$3
shift 3
rule="\$*"
f=\$d/\$name.rules
touch "\$f"
case "\$op" in
-S)
    sed 's/^/-A /' "\$f"
    exit 0
    ;;
-C)
    grep -qxF -- "\$rule" "\$f"
    exit \$?
    ;;
-A|-I)
    if [ -f "\$d/\$name.fail" ]; then
        n=\$(cat "\$d/\$name.fail")
        [ "\$(grep -c . "\$f")" -ge "\$n" ] && exit 1
    fi
    printf '%s\n' "\$rule" >> "\$f"
    ;;
-D)
    : > "\$f.new"
    found=0
    while IFS= read -r line; do
        if [ "\$found" = 0 ] && [ "\$line" = "\$rule" ]; then found=1; else printf '%s\n' "\$line" >> "\$f.new"; fi
    done < "\$f"
    mv "\$f.new" "\$f"
    [ "\$found" = 1 ] || exit 1
    ;;
*) echo "unexpected op: \$op" >&2; exit 2 ;;
esac
exit 0
EOF
chmod 755 "$T/bin/iptables"
ln "$T/bin/iptables" "$T/bin/ip6tables"

# Fake smartdns. Switch files in $FAKE: crash (exit 1 at once), life (seconds after which it
# exits 0). It logs its pid, which is the pid of the start script: it is exec'd.
cat >"$ROOT/usr/bin/smartdns" <<EOF
#!/bin/sh
d=$FAKE
echo \$\$ >> "\$d/pids"
[ -f "\$d/crash" ] && exit 1
trap 'exit 0' TERM INT
if [ -f "\$d/life" ]; then
    sleep "\$(cat "\$d/life")"
    exit 0
fi
while :; do sleep 0.1; done
EOF
chmod 755 "$ROOT/usr/bin/smartdns"

wait_until() { # SECONDS COMMAND...
    n=$(($1 * 20))
    shift
    while [ "$n" -gt 0 ]; do
        "$@" && return 0
        sleep .05
        n=$((n - 1))
    done
    return 1
}

# The rule as _ipt_rule stores it (the fake keeps everything after the operation and the table).
UDP="UsrRouting -m devwl --dev-type 0 -p udp --dport 53 -j REDIRECT --to-ports $PORT"

rules() { cat "$FAKE/$1.rules" 2>/dev/null || true; }
have_rules() { [ "$(rules "$1")" = "$2" ]; }
no_rules() { [ -z "$(rules "$1")" ]; }
nstarts() { [ -f "$FAKE/pids" ] && wc -l <"$FAKE/pids" || echo 0; }
started() { [ "$(nstarts)" -ge "$1" ]; }
last_pid() { tail -n 1 "$FAKE/pids"; }
state_is() { ctl status smartdns && echo "$CTL_OUT" | grep -q "state=$1"; }
installed() { # a rule was added at least once since reset_fake
    grep -Eq ' -(A|I) ' "$FAKE/calls" 2>/dev/null
}
reset_fake() {
    # rules, switches and the call log, not the pid list
    find "$FAKE" -type f ! -name pids -delete
}

SYSTEMCTL=$T/systemctl
ln "$BIN" "$SYSTEMCTL" 2>/dev/null || cp "$BIN" "$SYSTEMCTL"
ctl() {
    CTL_RC=0
    CTL_OUT=$("$SYSTEMCTL" --socket "$SOCK" "$@" 2>&1) || CTL_RC=$?
    return "$CTL_RC"
}
ctl_ok() {
    ctl "$@" || fail "systemctl $*: rc=$CTL_RC $CTL_OUT"
}

PATH="$T/bin:$ROOT/usr/bin:$PATH" "$BIN" --root "$ROOT" --state "$STATE" --socket "$SOCK" \
    2>"$T/supervisor.log" &
SPID=$!
wait_until 5 test -S "$SOCK" || fail "no control socket"
ctl_ok enable smartdns

# ---------------------------------------------------------------------------
# 1. start installs the redirect and becomes smartdns; leftovers are not duplicated.
# ---------------------------------------------------------------------------
printf '%s\n' "$UDP" >"$FAKE/iptables.rules" # left by a supervisor that was killed: start must not add a second one
ctl_ok start smartdns
wait_until 5 started 1 || fail "1: smartdns did not start"
have_rules iptables "$UDP" || fail "1: want one UDP redirect: $(rules iptables)"
have_rules ip6tables "$UDP" || fail "1: want an IPv6 redirect: $(rules ip6tables)"
state_is running || fail "1: $CTL_OUT"
# the start process is smartdns itself (exec), not a shell around it
PARENT=$(sed 's/.*) //' "/proc/$(last_pid)/stat" | cut -d' ' -f2)
[ "$PARENT" = "$SPID" ] || fail "1: smartdns is not a child of the supervisor (parent $PARENT): a shell stayed around it"
echo "ok 1: redirect installed before smartdns runs, leftovers replaced"

# ---------------------------------------------------------------------------
# 2. smartdns killed: the redirect is removed with it and installed again by the respawn.
# ---------------------------------------------------------------------------
OLD=$(last_pid)
kill -KILL "$OLD"
wait_until 5 started 2 || fail "2: no respawn"
[ "$(last_pid)" != "$OLD" ] || fail "2: same pid"
wait_until 5 have_rules iptables "$UDP" || fail "2: want one UDP redirect again: $(rules iptables)"
wait_until 5 have_rules ip6tables "$UDP" || fail "2: want an IPv6 redirect again: $(rules ip6tables)"
echo "ok 2: kill -9, rules follow the process"

# ---------------------------------------------------------------------------
# 3. reload re-installs rules the vendor firewall flushed, without duplicating them.
# ---------------------------------------------------------------------------
: >"$FAKE/iptables.rules"
: >"$FAKE/ip6tables.rules"
ctl_ok reload smartdns
have_rules iptables "$UDP" || fail "3: reload did not restore: $(rules iptables)"
ctl_ok reload smartdns
have_rules iptables "$UDP" || fail "3: second reload duplicated: $(rules iptables)"
have_rules ip6tables "$UDP" || fail "3: ip6tables after reload: $(rules ip6tables)"
echo "ok 3: reload is idempotent"

# ---------------------------------------------------------------------------
# 4. stop: no process, no rules.
# ---------------------------------------------------------------------------
PID=$(last_pid)
ctl_ok stop smartdns
state_is stopped || fail "4: not stopped: $CTL_OUT"
no_rules iptables || fail "4: rules left after stop: $(rules iptables)"
no_rules ip6tables || fail "4: ip6tables rules left after stop"
! kill -0 "$PID" 2>/dev/null || fail "4: smartdns still running"
echo "ok 4: stop removes everything"

# ---------------------------------------------------------------------------
# 5. Only UDP is redirected: smartdns.conf binds UDP only, so the rules file holds exactly
#    the UDP rule, no TCP rule.
# ---------------------------------------------------------------------------
reset_fake
ctl_ok start smartdns
wait_until 5 have_rules iptables "$UDP" || fail "5: exactly the UDP rule expected: $(rules iptables)"
ctl_ok stop smartdns
no_rules iptables || fail "5: rules left after stop"
echo "ok 5: UDP only"

# ---------------------------------------------------------------------------
# 6. IPv4 cannot be installed: smartdns does not run, nothing is left behind.
# ---------------------------------------------------------------------------
reset_fake
echo 0 >"$FAKE/iptables.fail" # every -A of iptables fails
BEFORE=$(nstarts)
ctl_ok start smartdns
wait_until 30 state_is rate-limited || fail "6: not rate limited: $CTL_OUT"
[ "$(nstarts)" = "$BEFORE" ] || fail "6: smartdns ran without its redirect"
no_rules iptables || fail "6: partial iptables rules left: $(rules iptables)"
no_rules ip6tables || fail "6: ip6tables rules left"
echo "ok 6: IPv4 failure ends start, cleanup removes the partial rules"

# ---------------------------------------------------------------------------
# 7. IPv6 cannot be installed: smartdns runs with the IPv4 redirect only.
# ---------------------------------------------------------------------------
reset_fake
echo 0 >"$FAKE/ip6tables.fail" # every -A of ip6tables fails
BEFORE=$(nstarts)
ctl_ok start smartdns
wait_until 5 have_rules iptables "$UDP" || fail "7: IPv4 redirect expected: $(rules iptables)"
sleep 1 # a start that failed would be respawned and cleaned up by now
have_rules iptables "$UDP" || fail "7: IPv4 redirect lost: $(rules iptables)"
state_is running || fail "7: smartdns should run: $CTL_OUT"
[ "$(nstarts)" = $((BEFORE + 1)) ] || fail "7: smartdns was restarted: $(nstarts) starts, expected $((BEFORE + 1))"
no_rules ip6tables || fail "7: ip6tables rules left: $(rules ip6tables)"
ctl_ok stop smartdns
echo "ok 7: IPv6 is optional"

# ---------------------------------------------------------------------------
# 8. No such interface: start fails, smartdns does not run.
# ---------------------------------------------------------------------------
reset_fake
set_conf nonexistent0
BEFORE=$(nstarts)
ctl_ok start smartdns
wait_until 30 state_is rate-limited || fail "8: not rate limited: $CTL_OUT"
[ "$(nstarts)" = "$BEFORE" ] || fail "8: smartdns ran without its redirect"
! installed || fail "8: a rule was installed for a missing interface"
set_conf lo
echo "ok 8: no interface, no smartdns"

# ---------------------------------------------------------------------------
# 9. smartdns that dies again and again: rate limited, no redirect left.
# ---------------------------------------------------------------------------
reset_fake
echo 0.5 >"$FAKE/life"
ctl_ok start smartdns
wait_until 30 state_is rate-limited || fail "9: not rate limited: $CTL_OUT"
installed || fail "9: the instances never got a redirect (test is vacuous)"
no_rules iptables || fail "9: redirect left behind a rate limited smartdns: $(rules iptables)"
no_rules ip6tables || fail "9: ip6tables rules left behind a rate limited smartdns"
echo "ok 9: crash loop ends without a redirect"

# ---------------------------------------------------------------------------
# 10. smartdns that cannot start at all: no redirect left either.
# ---------------------------------------------------------------------------
reset_fake
: >"$FAKE/crash"
ctl_ok start smartdns
wait_until 30 state_is rate-limited || fail "10: not rate limited: $CTL_OUT"
installed || fail "10: the instances never got a redirect (test is vacuous)"
no_rules iptables || fail "10: rules: $(rules iptables)"
no_rules ip6tables || fail "10: ip6tables rules: $(rules ip6tables)"
echo "ok 10: failing start leaves nothing"

# ---------------------------------------------------------------------------
# 11. Supervisor shutdown takes the rules away too.
# ---------------------------------------------------------------------------
reset_fake
ctl_ok start smartdns
wait_until 5 have_rules iptables "$UDP" || fail "11: no redirect: $(rules iptables)"
kill -TERM "$SPID"
wait "$SPID" || true
SPID=
no_rules iptables || fail "11: rules left after the supervisor exited: $(rules iptables)"
no_rules ip6tables || fail "11: ip6tables rules left"
echo "ok 11: supervisor shutdown"

printf '%s\n' 'smartdns init script tests: PASS'
