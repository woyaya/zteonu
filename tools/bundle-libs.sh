#!/bin/sh
# bundle-libs.sh CROSS_PREFIX ROOTFS LOADER
#
# Bundle mode (arm, arm64): copy the C library the image needs from the cross
# sysroot into ROOTFS/lib. ROOTFS/lib is /usr/java/lib on the device, where the
# programs look for their loader and libraries (see LINK_FLAGS in the Makefile).
#
# Copied, from the sysroot of ${CROSS_PREFIX}gcc:
#   - LOADER, the dynamic loader that every program in the image names.
#   - every library an ELF file in the image needs (DT_NEEDED), and the libraries
#     those need, transitively. A library the image already ships (one of the
#     modules' own libraries) is left alone; its own needs are checked anyway.
#   - libnss_files.so.2 and libnss_dns.so.2. glibc loads these with dlopen when
#     /etc/nsswitch.conf names them. They are searched in the RUNPATH of the
#     program, so the bundled copies win over the device's 2.26 copies.
#
# A library the image needs that the sysroot does not have is an error, not a
# silent fallback to the device's copy.
set -eu

CROSS=${1:?usage: bundle-libs.sh CROSS_PREFIX ROOTFS LOADER}
ROOTFS=${2:?usage: bundle-libs.sh CROSS_PREFIX ROOTFS LOADER}
LOADER=${3:?usage: bundle-libs.sh CROSS_PREFIX ROOTFS LOADER}

LIBDIR="$ROOTFS/lib"
SYSLIB=$(dirname "$(readlink -f "$(${CROSS}gcc -print-file-name=libc.so.6)")")
if [ ! -f "$SYSLIB/libc.so.6" ] || [ ! -f "$SYSLIB/$LOADER" ]; then
	echo "bundle-libs: $SYSLIB has no libc.so.6 or $LOADER (sysroot of ${CROSS}gcc)" >&2
	exit 1
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
seen="$tmp/seen"
: > "$seen"

# DT_NEEDED sonames of one ELF file.
needed_of() {
	readelf -d "$1" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p'
}

mkdir -p "$LIBDIR"
cp -L "$SYSLIB/$LOADER" "$LIBDIR/$LOADER"
echo "$LOADER" >> "$seen"
echo "  [rootfs] bundle $LOADER"

# Round 0: the needs of every ELF file in the image, plus the NSS modules.
want="$tmp/want"
find "$ROOTFS" -type f \( -perm -u+x -o -name '*.so*' \) -print | while IFS= read -r f; do
	readelf -h "$f" >/dev/null 2>&1 || continue
	needed_of "$f"
done > "$want"
printf '%s\n' libnss_files.so.2 libnss_dns.so.2 >> "$want"

round=0
while [ -s "$want" ]; do
	round=$((round + 1))
	if [ "$round" -gt 20 ]; then
		echo "bundle-libs: dependency chain deeper than 20 rounds" >&2
		exit 1
	fi
	next="$tmp/next"
	: > "$next"
	sort -u "$want" > "$tmp/cur"
	while IFS= read -r name; do
		[ -n "$name" ] || continue
		if grep -qxF -- "$name" "$seen"; then
			continue
		fi
		echo "$name" >> "$seen"
		# Shipped by the image already (a module's library, or a copy made earlier).
		if [ -n "$(find "$ROOTFS" -name "$name" -print -quit)" ]; then
			continue
		fi
		if [ ! -f "$SYSLIB/$name" ]; then
			echo "bundle-libs: $name is needed by the image but is in neither $SYSLIB nor the image" >&2
			exit 1
		fi
		cp -L "$SYSLIB/$name" "$LIBDIR/$name"
		echo "  [rootfs] bundle $name"
		needed_of "$LIBDIR/$name" >> "$next"
	done < "$tmp/cur"
	mv "$next" "$want"
done
