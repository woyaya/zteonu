#!/bin/sh
# preflight.sh MODE [launch|build]
#
# Checks that the tools a build needs are installed, and prints the command to
# install whatever is missing. Exits 1 when something is missing, so a build
# does not start halfway through.
#
#   MODE    arm | arm64 | docker   (see the MODE comment in the Makefile)
#   launch  what the docker mode needs on the host (docker)
#   build   what a make run needs (the default). For the docker mode this runs
#           inside docker/, where the arm toolchain is Debian stretch's.
set -u

MODE=${1:-arm}
WHERE=${2:-build}
missing=0
apt_pkgs=""

note() { echo "  missing: $1"; missing=1; }
want_pkg() { apt_pkgs="$apt_pkgs $1"; }

need_cmd() { # COMMAND PACKAGE
	if ! command -v "$1" >/dev/null 2>&1; then
		note "$1 (package $2)"
		want_pkg "$2"
	fi
}

check_common() {
	need_cmd make make
	need_cmd perl perl
	need_cmd patch patch
	need_cmd xz xz-utils
	need_cmd wget wget
	need_cmd tar tar
	need_cmd md5sum coreutils
	need_cmd ssh-keygen openssh-client
	need_cmd mksquashfs squashfs-tools
	need_cmd readelf binutils
	need_cmd strings binutils
}

# The cross toolchain: the compiler must link a program, and the C library and
# the loader it links against must be there (the bundle modes copy them).
check_cross() { # CROSS_PREFIX LOADER_NAME
	cross="$1"
	loader="$2"
	triple=$(echo "$cross" | sed 's/-$//')
	if ! command -v "${cross}gcc" >/dev/null 2>&1; then
		note "${cross}gcc"
		case "$cross" in
		arm-linux-gnueabi-)
			want_pkg "gcc-arm-linux-gnueabi binutils-arm-linux-gnueabi libc6-armel-cross libc6-dev-armel-cross linux-libc-dev-armel-cross libgcc-s1-armel-cross libatomic1-armel-cross libgcc-11-dev-armel-cross" ;;
		aarch64-linux-gnu-)
			want_pkg "gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu libc6-arm64-cross libc6-dev-arm64-cross linux-libc-dev-arm64-cross libgcc-s1-arm64-cross libatomic1-arm64-cross libgcc-11-dev-arm64-cross" ;;
		esac
		return
	fi
	if ! command -v "${cross}strip" >/dev/null 2>&1; then
		note "${cross}strip (binutils)"
		want_pkg "binutils-$triple"
	fi
	lib=$(readlink -f "$(${cross}gcc -print-file-name=libc.so.6)")
	libdir=$(dirname "$lib")
	if [ ! -f "$libdir/libc.so.6" ] || [ ! -f "$libdir/$loader" ]; then
		note "C library and loader ($loader) of ${cross}gcc, in $libdir"
		case "$cross" in
		arm-linux-gnueabi-) want_pkg "libc6-armel-cross" ;;
		aarch64-linux-gnu-) want_pkg "libc6-arm64-cross" ;;
		esac
	fi
	# A program must link through this sysroot: headers, crt files and libc.
	tmp=$(mktemp -d)
	printf 'int main(void){return 0;}\n' > "$tmp/t.c"
	if ! ${cross}gcc -o "$tmp/t" "$tmp/t.c" >/dev/null 2>&1; then
		note "${cross}gcc cannot link a test program (headers or libc of the sysroot)"
	fi
	rm -rf "$tmp"
}

# The docker mode uses the device's own glibc, which is 2.26: the libc of the
# build sysroot must not be newer than that.
check_glibc_max() { # LIBC_PATH MAX_VERSION
	ver=$(strings "$1" 2>/dev/null | sed -n 's/.*GNU C Library .*release version \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -1)
	if [ -z "$ver" ]; then
		echo "  cannot read the glibc version of $1"
		missing=1
		return
	fi
	newest=$(printf '%s\n%s\n' "$ver" "$2" | sort -V | tail -1)
	if [ "$newest" != "$2" ]; then
		echo "  the glibc of this sysroot is $ver; the docker mode needs $2 or older (the device's glibc)."
		echo "  build the docker mode in the build container: make MODE=docker"
		missing=1
	fi
}

check_docker_launch() {
	need_cmd docker docker.io
	if command -v docker >/dev/null 2>&1; then
		if ! docker info >/dev/null 2>&1; then
			note "a docker daemon this user can reach (is the user in the docker group? log in again after adding it)"
		elif ! docker image inspect zteonu-build >/dev/null 2>&1; then
			echo "  note: the build image zteonu-build does not exist yet; make MODE=docker builds it from docker/ (about 5 minutes)."
		fi
	fi
}

case "$MODE" in
arm|arm64|docker) ;;
*) echo "preflight: unknown MODE '$MODE' (use arm, arm64 or docker)" >&2; exit 2 ;;
esac

if [ "$WHERE" = launch ]; then
	# What the docker mode needs on the host before it starts a build. The
	# other modes build on the host, and the build run checks them in full.
	[ "$MODE" = docker ] && check_docker_launch
else
	check_common
	case "$MODE" in
	arm) check_cross arm-linux-gnueabi- ld-linux.so.3 ;;
	arm64) check_cross aarch64-linux-gnu- ld-linux-aarch64.so.1 ;;
	docker)
		check_cross arm-linux-gnueabi- ld-linux.so.3
		if [ "$missing" = 0 ]; then
			check_glibc_max "$(readlink -f "$(arm-linux-gnueabi-gcc -print-file-name=libc.so.6)")" 2.26
		fi
		;;
	esac
fi

if [ "$missing" != 0 ]; then
	echo
	echo "preflight ($MODE, $WHERE): something needed is missing."
	if [ -n "$apt_pkgs" ]; then
		pkgs=$(echo $apt_pkgs | tr ' ' '\n' | awk '!seen[$0]++' | tr '\n' ' ')
		echo "install the packages (Debian/Ubuntu):"
		echo "  sudo apt-get install -y $pkgs"
	fi
	exit 1
fi
echo "preflight ($MODE, $WHERE): all required tools are present."
exit 0
