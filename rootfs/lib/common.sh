#!/bin/sh
# Shared definitions for the boot script (etc_ro/rcS in the image) and the
# service scripts, which source this file as $ROOT_DIR/lib/common.sh.
#
# Sourcing it only defines variables and functions. Nothing runs and nothing
# exits here. ERR does exit, so call it only where exiting is wanted.

ROOT_DIR=${ROOT_DIR:-/usr/java}

# User chains. rcS creates them and hooks them into the built-in chains.
IPT_CHAIN_USR_INPUT="UsrInput"
IPT_CHAIN_USR_FORWARD="UsrForward"
IPT_CHAIN_USR_ROUTING="UsrRouting"

# Interface match options of the vendor iptables module. Unquoted on purpose:
# each must split into several arguments.
IPT_DEV_LAN="-m devwl --dev-type 0"
IPT_DEV_WAN="-m devwl --dev-type 1"

[ -z "$EXEC" ] && EXEC=`basename $0 2>/dev/null`

# Messages go to stdout (LOG) or stderr (WRN, ERR), so that the supervisor's
# and the wrapper's logs keep warnings and errors apart from progress.
RED(){ echo -e "\033[31m\033[01m$1\033[0m" >&2;}
#GREEN(){ echo -e "\033[32m\033[01m$1\033[0m";}
YELLOW(){ echo -e "\033[33m\033[01m$1\033[0m" >&2;}
WHITE(){ echo -e "\033[37m\033[01m$1\033[0m";}
#BLUE(){ echo -e "\033[36m\033[01m$1\033[0m";}

LOG(){
	WHITE "${EXEC}: $*"
	return 0
}
WRN(){
	YELLOW "${EXEC}: $*"
	return 0
}

# Print an error to stderr and exit the calling shell with status 1.
ERR(){
	RED "${EXEC}: $*"
	exit 1
}

# have_cmd NAME: true when NAME is an executable in a PATH directory. This is not
# `command -v`: the device's shell has no `command` builtin, so `command -v` failed
# for every tool, and the iptables calls below were skipped without an error.
have_cmd() {
	local d IFS=:
	for d in $PATH; do
		[ -n "$d" ] && [ -x "$d/$1" ] && return 0
	done
	return 1
}

# _ipt_rule DEV ACT CHAIN PROTO PORT TARGET [TARGET_OPTIONS...]
#   DEV     lan | wan
#   ACT     add | del. add does nothing when the same rule is already there.
#   CHAIN   INPUT | FORWARD | PREROUTING. The user chain for it is used.
#   PROTO   tcp | udp
#   PORT    destination port
#   TARGET  ACCEPT, DROP, REDIRECT, ... (passed to -j)
#   TARGET_OPTIONS  arguments of the target, e.g. --to-ports 8053
# The rule is applied to iptables and ip6tables. Returns 0 when the IPv4 rule
# is in place. A missing or failing iptables is an error. IPv6 is optional: a
# missing or failing ip6tables is silent and does not make the result non-zero.
_ipt_rule(){
	local dev=$1 act=$2 chain=$3 proto=$4 port=$5 target=$6
	local table ucore op dev_opt cmd rc=0 desc

	shift 6
	desc="dev=$dev act=$act chain=$chain proto=$proto port=$port target=$target $*"
	[ -z "$port" ] && {
		ERR "Invalid iptable params: $desc"
		return 1
	}
	[ -z "$target" ] && {
		ERR "Invalid iptable target: $desc"
		return 1
	}
	case "$chain" in
		INPUT)
			table=filter
			ucore=$IPT_CHAIN_USR_INPUT
		;;
		FORWARD)
			table=filter
			ucore=$IPT_CHAIN_USR_FORWARD
		;;
		PREROUTING)
			table=nat
			ucore=$IPT_CHAIN_USR_ROUTING
		;;
		*)
			ERR "Invalid iptable chain($chain): $desc"
			return 1
		;;
	esac
	case "$act" in
		add) op=-A ;;
		del) op=-D ;;
		*)
			ERR "Invalid iptable action($act): $desc"
			return 1
		;;
	esac
	case "$dev" in
		lan) dev_opt=$IPT_DEV_LAN ;;
		wan) dev_opt=$IPT_DEV_WAN ;;
		*)
			ERR "Invalid device($dev): $desc"
			return 1
		;;
	esac
	case "$proto" in
		tcp|udp) ;;
		*)
			ERR "Invalid protocol($proto): $desc"
			return 1
		;;
	esac

	for cmd in iptables ip6tables; do
		if ! have_cmd "$cmd"; then
			# Without the IPv4 tool no rule can be made: that is a failure, not a skip.
			if [ "$cmd" = iptables ]; then
				WRN "iptables is not on PATH ($PATH): $desc"
				rc=1
			fi
			continue
		fi
		if [ "$act" = add ] &&
		   "$cmd" -t "$table" -C "$ucore" $dev_opt -p "$proto" --dport "$port" -j "$target" "$@" >/dev/null 2>&1; then
			continue
		fi
		if [ "$cmd" = iptables ]; then
			"$cmd" -t "$table" "$op" "$ucore" $dev_opt -p "$proto" --dport "$port" -j "$target" "$@" || rc=1
		else
			# IPv6 is optional, and most kernels have no ip6table_nat. A failure here is
			# expected on every run (add, and del of a rule never added), so it is not reported.
			# The vendor ip6tables also prints its own " ip6 redir PORT " line on stdout, even
			# for -C, so both streams are dropped for IPv6.
			"$cmd" -t "$table" "$op" "$ucore" $dev_opt -p "$proto" --dport "$port" -j "$target" "$@" >/dev/null 2>&1
		fi
	done
	return $rc
}

# ipt_rule_prerouting lan|wan add|del tcp|udp PORT TARGET [TARGET_OPTIONS...]
# Applies TARGET to PORT in the user PREROUTING chain of the nat table, e.g.
#   ipt_rule_prerouting lan add udp 53 REDIRECT --to-ports 8053
ipt_rule_prerouting(){
	local dev=$1 act=$2 proto=$3 port=$4 target=$5
	[ $# -lt 5 ] && {
		ERR "Invalid iptable params: $*"
		return 1
	}
	shift 5
	_ipt_rule "$dev" "$act" PREROUTING "$proto" "$port" "$target" "$@"
}

# ipt_rule_input lan|wan add|del tcp|udp PORT
# Lets PORT in from the LAN (ACCEPT) and drops it from the WAN (DROP) in the
# user INPUT chain. Use del with the same arguments to remove the rules again.
ipt_rule_input(){
	local target
	case "$1" in
		lan) target=ACCEPT ;;
		wan) target=DROP ;;
		*)
			ERR "Invalid device($1): $*"
			return 1
		;;
	esac
	_ipt_rule "$1" "$2" INPUT "$3" "$4" "$target"
}
