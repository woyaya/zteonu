#!/bin/sh
# check-image.sh MODE ROOTFS
#
# Checks the rootfs of one build mode before it is packed into an image. Every
# ELF file in ROOTFS (programs and shared libraries) is checked:
#
#   - class and machine: ELF32 ARM for arm, ELF64 AArch64 for arm64
#   - float ABI: hard-float for arm (FLOAT_ABI=hard, the default), soft-float for
#     arm with FLOAT_ABI=soft. arm64 has one ABI and is not checked.
#   - a program's interpreter is the loader of this mode: /usr/java/lib/<loader>
#   - every DT_NEEDED library is provided by the image.
#   - an ELF file that needs a library the image provides has a RUNPATH or RPATH.
#     Without one the loader searches the device's /lib, which holds glibc 2.26.
#     libc.so.6 and the loader are exempt: they are loaded before anything else.
#   - the programs have -z nodefaultlib (FLAGS_1 NODELIB), so the loader never
#     falls back to the device's libraries.
#
# Every failure is listed. The script exits 1 if there is any.
set -u

MODE=${1:?usage: check-image.sh MODE ROOTFS}
ROOTFS=${2:?usage: check-image.sh MODE ROOTFS}

# FLOAT_WORD: the text readelf prints for the float ABI an ELF file must have.
# Empty for arm64, which has one ABI.
case "$MODE" in
arm)
	CLASS=ELF32; MACHINE=ARM
	# FLOAT_ABI comes from the Makefile; hard is its default.
	if [ "${FLOAT_ABI:-hard}" = soft ]; then
		LOADER=ld-linux.so.3; FLOAT_WORD="soft-float ABI"
	else
		LOADER=ld-linux-armhf.so.3; FLOAT_WORD="hard-float ABI"
	fi
	;;
arm64)  CLASS=ELF64; MACHINE=AArch64; LOADER=ld-linux-aarch64.so.1; FLOAT_WORD= ;;
*) echo "check-image: unknown MODE '$MODE' (arm or arm64)" >&2; exit 2 ;;
esac

EXPECT_INTERP=/usr/java/lib/$LOADER

errors=0
bad() {
	echo "check-image ($MODE): $*" >&2
	errors=$((errors + 1))
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
list="$tmp/elf"

# Every ELF file in the image.
find "$ROOTFS" -type f \( -perm -u+x -o -name '*.so*' \) -print | while IFS= read -r f; do
	readelf -h "$f" >/dev/null 2>&1 && echo "$f"
done > "$list"

if [ ! -s "$list" ]; then
	bad "no ELF files found under $ROOTFS"
	exit 1
fi

# True when the image provides a file called $1 (anywhere in the rootfs).
image_has() {
	[ -n "$(find "$ROOTFS" \( -type f -o -type l \) -name "$1" -print -quit)" ]
}

count=0
while IFS= read -r f; do
	count=$((count + 1))
	rel=${f#"$ROOTFS"}
	class=$(readelf -h "$f" | sed -n 's/^ *Class: *//p')
	machine=$(readelf -h "$f" | sed -n 's/^ *Machine: *//p')
	[ "$class" = "$CLASS" ] || bad "$rel: class is $class, want $CLASS"
	[ "$machine" = "$MACHINE" ] || bad "$rel: machine is $machine, want $MACHINE"
	if [ -n "$FLOAT_WORD" ]; then
		readelf -h "$f" | grep -q "$FLOAT_WORD" ||
			bad "$rel: float ABI is $(readelf -h "$f" | sed -n 's/.*Flags: *//p'), want $FLOAT_WORD"
	fi
	# Programs are linked by the Makefile's $(CC) wrapper. The bundled C library
	# under lib/ comes from the sysroot unchanged: it is not checked here.
	interp=$(readelf -l "$f" | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p')
	case "$f" in
	"$ROOTFS"/lib/*) interp= ;;
	esac
	if [ -n "$interp" ]; then
		[ "$interp" = "$EXPECT_INTERP" ] || bad "$rel: interpreter is $interp, want $EXPECT_INTERP"
		readelf -d "$f" | grep -q 'NODEFLIB' || bad "$rel: no -z nodefaultlib (FLAGS_1 NODEFLIB)"
	fi
	has_runpath=no
	readelf -d "$f" | grep -qE '\((RUNPATH|RPATH)\)' && has_runpath=yes
	readelf -d "$f" | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p' | while IFS= read -r so; do
		[ -n "$so" ] || continue
		if image_has "$so"; then
			case "$so" in
			libc.so.6|"$LOADER") ;;
			*)
				if [ "$has_runpath" = no ]; then
					echo "check-image ($MODE): $rel needs $so, which the image provides, but has no RUNPATH" >&2
					echo fail >> "$tmp/fails"
				fi
				;;
			esac
		else
			echo "check-image ($MODE): $rel needs $so, which is not in the image" >&2
			echo fail >> "$tmp/fails"
		fi
	done
done < "$list"

[ -f "$ROOTFS/lib/libc.so.6" ] || bad "$ROOTFS/lib/libc.so.6 is missing"
[ -f "$ROOTFS/lib/$LOADER" ] || bad "$ROOTFS/lib/$LOADER is missing"

# The image's /etc content is in etc_ro. etc is the empty mount point that rcS
# is mounted over (overlay, or a bind of /userconfig/etc), and rcS must be runnable.
[ -x "$ROOTFS/etc_ro/rcS" ] || bad "etc_ro/rcS is missing or not executable"
[ -d "$ROOTFS/etc_ro/init.d" ] || bad "etc_ro/init.d is missing"
if [ -d "$ROOTFS/etc" ]; then
	[ -z "$(ls -A "$ROOTFS/etc")" ] || bad "etc is not empty; it must be only the mount point"
else
	bad "etc (the mount point for /userconfig/etc) is missing"
fi
[ -d "$ROOTFS/etc_ro/rc.d" ] || bad "etc_ro/rc.d is missing"
# Every service script ships enabled: an S and a K link in etc_ro/rc.d, with the
# relative target ../init.d/<name> (resolved from etc_ro/rc.d).
for svc in "$ROOTFS"/etc_ro/init.d/*; do
	[ -f "$svc" ] || continue
	name=$(basename "$svc")
	for ph in S K; do
		set -- "$ROOTFS"/etc_ro/rc.d/$ph[0-9][0-9]$name
		if [ ! -L "$1" ]; then
			bad "etc_ro/init.d/$name has no $ph link in etc_ro/rc.d (S<NN> or K<NN>)"
			continue
		fi
		if [ "$(readlink "$1")" != "../init.d/$name" ]; then
			bad "$(basename "$1") does not point at ../init.d/$name"
		fi
	done
done
if [ -f "$tmp/fails" ]; then
	errors=$((errors + $(wc -l < "$tmp/fails")))
fi
if [ "$errors" -ne 0 ]; then
	echo "check-image ($MODE): $errors problem(s) in $count ELF files" >&2
	exit 1
fi
echo "check-image ($MODE): $count ELF files ok (${CLASS} ${MACHINE}${FLOAT_WORD:+, $FLOAT_WORD}, loader $EXPECT_INTERP, bundle)"
exit 0
