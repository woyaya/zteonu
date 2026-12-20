#!/bin/sh
# check-image.sh MODE ROOTFS
#
# Checks the rootfs of one build mode before it is packed into an image. Every
# ELF file in ROOTFS (programs and shared libraries) is checked:
#
#   - class and machine: ELF32 ARM for arm and docker, ELF64 AArch64 for arm64
#   - a program's interpreter is the loader of this mode: /usr/java/lib/<loader>
#     in bundle mode (arm, arm64), /lib/ld-linux.so.3 in device mode (docker)
#   - every DT_NEEDED library is provided by the image. In device mode a library
#     the device has (DEVICE_SONAMES) is also accepted.
#   - an ELF file that needs a library the image provides has a RUNPATH or RPATH.
#     Without one the loader searches the device's /lib, which holds glibc 2.26.
#     libc.so.6 and the loader are exempt: they are loaded before anything else.
#   - bundle mode: the programs have -z nodefaultlib (FLAGS_1 NODELIB), so the
#     loader never falls back to the device's libraries.
#   - device mode: the newest GLIBC_x.y version the image needs is 2.26 or older.
#
# Every failure is listed. The script exits 1 if there is any.
set -u

MODE=${1:?usage: check-image.sh MODE ROOTFS}
ROOTFS=${2:?usage: check-image.sh MODE ROOTFS}

DEVICE_SONAMES="libc.so.6 libm.so.6 libpthread.so.0 libdl.so.2 libresolv.so.2 libutil.so.1 libcrypt.so.1 libgcc_s.so.1 libatomic.so.1 libz.so.1 ld-linux.so.3"
DEVICE_GLIBC_MAX=2.26

case "$MODE" in
arm)  CLASS=ELF32; MACHINE=ARM;     LOADER=ld-linux.so.3;         LINK=bundle ;;
arm64)  CLASS=ELF64; MACHINE=AArch64; LOADER=ld-linux-aarch64.so.1; LINK=bundle ;;
docker) CLASS=ELF32; MACHINE=ARM;     LOADER=ld-linux.so.3;         LINK=device ;;
*) echo "check-image: unknown MODE '$MODE' (arm, arm64 or docker)" >&2; exit 2 ;;
esac

if [ "$LINK" = bundle ]; then
	EXPECT_INTERP=/usr/java/lib/$LOADER
else
	EXPECT_INTERP=/lib/$LOADER
fi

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

	# Programs are linked by the Makefile's $(CC) wrapper. The bundled C library
	# under lib/ comes from the sysroot unchanged: it is not checked here.
	interp=$(readelf -l "$f" | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p')
	case "$f" in
	"$ROOTFS"/lib/*) interp= ;;
	esac
	if [ -n "$interp" ]; then
		[ "$interp" = "$EXPECT_INTERP" ] || bad "$rel: interpreter is $interp, want $EXPECT_INTERP"
		if [ "$LINK" = bundle ]; then
			readelf -d "$f" | grep -q 'NODEFLIB' || bad "$rel: no -z nodefaultlib (FLAGS_1 NODEFLIB)"
		fi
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
		elif [ "$LINK" = device ] && echo " $DEVICE_SONAMES " | grep -q " $so "; then
			:
		else
			echo "check-image ($MODE): $rel needs $so, which is not in the image" >&2
			echo fail >> "$tmp/fails"
		fi
	done

	if [ "$LINK" = device ]; then
		ver=$(readelf -W -V "$f" 2>/dev/null | sed -n 's/.*Name: \(GLIBC_[0-9][0-9.]*\).*/\1/p' | sort -uV | tail -1)
		if [ -n "$ver" ]; then
			# Newest of the needed version and the device's glibc must be the device's.
			v=${ver#GLIBC_}
			if [ "$(printf '%s\n%s\n' "$v" "$DEVICE_GLIBC_MAX" | sort -V | tail -1)" != "$DEVICE_GLIBC_MAX" ]; then
				bad "$rel needs $ver; the device's glibc is $DEVICE_GLIBC_MAX"
			fi
		fi
	fi

done < "$list"

if [ "$LINK" = bundle ]; then
	[ -f "$ROOTFS/lib/libc.so.6" ] || bad "bundle mode, but $ROOTFS/lib/libc.so.6 is missing"
	[ -f "$ROOTFS/lib/$LOADER" ] || bad "bundle mode, but $ROOTFS/lib/$LOADER is missing"
fi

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
echo "check-image ($MODE): $count ELF files ok ($CLASS $MACHINE, loader $EXPECT_INTERP, $LINK)"
exit 0
