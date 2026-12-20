#!/bin/sh
# deploy.sh IMAGE...
#
# Copies images to the device's USB stick. The images are not run on the device.
#
#   1. each image is copied to the TFTP server (its root is DEPLOY_TFTP_DIR),
#      under a zteonu-stage- name
#   2. tools/device_tftp.py logs in to the device, runs busybox tftp to fetch
#      each image into DEVICE_USB_DIR under the image's own name, and checks
#      the md5 of the copy
#   3. the staged copies are removed from the TFTP server, also when a step fails
#
# Settings (environment, all optional):
#   DEPLOY_SSH_HOST   ssh host of the TFTP server (default Oect)
#   DEPLOY_TFTP_DIR   the TFTP server's root (default /srv/tftp)
#   DEPLOY_TFTP_IP    the TFTP server's address as the device sees it (default 192.168.1.8)
#   DEVICE_TELNET     host:port of the device's telnet (default 127.0.0.1:8023)
#   DEVICE_USB_DIR    the stick's mount point on the device (default /mnt/usb2_1)
#   DEVICE_PASSWORD   the device's root password; asked for when unset
#   DEPLOY_OVERWRITE  1 to replace files of the same name on the stick
set -eu

if [ $# -lt 1 ]; then
	echo "usage: deploy.sh IMAGE..." >&2
	exit 2
fi

HOST=${DEPLOY_SSH_HOST:-Oect}
TFTP_DIR=${DEPLOY_TFTP_DIR:-/srv/tftp}
TFTP_IP=${DEPLOY_TFTP_IP:-192.168.1.8}
USB_DIR=${DEVICE_USB_DIR:-/mnt/usb2_1}
TOP=$(cd "$(dirname "$0")/.." && pwd)

for f in "$@"; do
	[ -f "$f" ] || { echo "deploy.sh: $f does not exist" >&2; exit 1; }
done

staged=""
cleanup() {
	[ -n "$staged" ] || return 0
	# shellcheck disable=SC2086
	ssh "$HOST" "rm -f $staged" || echo "deploy.sh: could not remove staged files on $HOST: $staged" >&2
}
trap cleanup EXIT INT TERM

entries=""
for f in "$@"; do
	name=$(basename "$f")
	stage="zteonu-stage-$name"
	md5=$(md5sum "$f" | cut -d' ' -f1)
	size=$(wc -c < "$f" | tr -d ' ')
	echo "deploy: staging $name ($size bytes) on $HOST"
	scp -q "$f" "$HOST:$TFTP_DIR/$stage"
	staged="$staged $TFTP_DIR/$stage"
	entries="$entries $name:$stage:$md5:$size"
done

# shellcheck disable=SC2086
python3 "$TOP/tools/device_tftp.py" "$TFTP_IP" "$USB_DIR" $entries
echo "deploy: done. The images are on $USB_DIR and were not run."
