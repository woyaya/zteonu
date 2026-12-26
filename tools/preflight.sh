#!/bin/sh
# preflight.sh MODE
#
# Checks that the tools a build needs are installed, and prints the command to
# install whatever is missing. Exits 1 when something is missing, so a build
# does not start halfway through.
#
#   MODE    arm | arm64   (see the MODE comment in build.mk)
#   FLOAT_ABI (environment, from the Makefile): hard (default) or soft, for arm
set -u

MODE=${1:-arm}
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
		arm-linux-gnueabihf-)
			want_pkg "gcc-arm-linux-gnueabihf binutils-arm-linux-gnueabihf libc6-armhf-cross libc6-dev-armhf-cross linux-libc-dev-armhf-cross libgcc-s1-armhf-cross libatomic1-armhf-cross libgcc-11-dev-armhf-cross" ;;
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
		arm-linux-gnueabihf-) want_pkg "libc6-armhf-cross" ;;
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

check_common
case "$MODE" in
arm)
	# FLOAT_ABI is set by the Makefile (hard unless the user asked for soft).
	if [ "${FLOAT_ABI:-hard}" = soft ]; then
		check_cross arm-linux-gnueabi- ld-linux.so.3
	else
		check_cross arm-linux-gnueabihf- ld-linux-armhf.so.3
	fi
	;;
arm64) check_cross aarch64-linux-gnu- ld-linux-aarch64.so.1 ;;
*) echo "preflight: unknown MODE '$MODE' (use arm or arm64)" >&2; exit 2 ;;
esac

if [ "$missing" != 0 ]; then
	echo
	echo "preflight ($MODE): something needed is missing."
	if [ -n "$apt_pkgs" ]; then
		pkgs=$(echo $apt_pkgs | tr ' ' '\n' | awk '!seen[$0]++' | tr '\n' ' ')
		echo "install the packages (Debian/Ubuntu):"
		echo "  sudo apt-get install -y $pkgs"
	fi
	exit 1
fi
echo "preflight ($MODE): all required tools are present."
exit 0
