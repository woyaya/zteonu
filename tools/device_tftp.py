#!/usr/bin/env python3
"""Copy staged files from the TFTP server onto the device's USB stick.

usage: device_tftp.py TFTP_IP USB_DIR NAME:STAGE:MD5:SIZE [NAME:STAGE:MD5:SIZE ...]

For each entry the device runs busybox tftp to fetch STAGE from TFTP_IP into
USB_DIR/NAME, then checks the md5 of the copy against MD5. Nothing is run from
the stick. Existing files are not replaced unless DEPLOY_OVERWRITE=1.

Settings (environment):
  DEVICE_TELNET     host:port of the device's telnet service (default 127.0.0.1:8023)
  DEVICE_USER       login name (default root)
  DEVICE_PASSWORD   login password; asked for on the terminal when unset
  DEPLOY_OVERWRITE  1 to replace files of the same name on the stick

The password is read from the environment or the terminal and is never written
to disk.
"""

import getpass
import os
import re
import select
import socket
import sys
import time

IAC, DONT, DO, WONT, WILL, SB, SE = 255, 254, 253, 252, 251, 250, 240


class Device:
    def __init__(self, host, port, timeout=10):
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.buf = ""
        self.last_output = ""
        self.marks = 0

    def close(self):
        self.sock.close()

    def _reply(self, cmd, opt):
        # Refuse every option the device offers, accept none.
        answer = WONT if cmd == DO else DONT
        self.sock.sendall(bytes([IAC, answer, opt]))

    def _recv(self, wait):
        """Read whatever arrives within `wait` seconds, minus telnet commands."""
        ready, _, _ = select.select([self.sock], [], [], wait)
        if not ready:
            return False
        data = self.sock.recv(65536)
        if not data:
            raise ConnectionError("device closed the telnet connection")
        out = bytearray()
        i = 0
        while i < len(data):
            b = data[i]
            if b == IAC and i + 1 < len(data):
                cmd = data[i + 1]
                if cmd in (DO, DONT, WILL, WONT) and i + 2 < len(data):
                    if cmd in (DO, WILL):
                        self._reply(cmd, data[i + 2])
                    i += 3
                    continue
                if cmd == SB:
                    end = data.find(bytes([IAC, SE]), i)
                    i = len(data) if end < 0 else end + 2
                    continue
                if cmd == IAC:
                    out.append(IAC)
                i += 2
                continue
            out.append(b)
            i += 1
        self.buf += out.decode("latin1").replace("\r", "")
        return True

    def expect(self, pattern, timeout):
        """Wait until `pattern` matches the text received so far; return the match."""
        regex = re.compile(pattern)
        deadline = time.time() + timeout
        while True:
            m = regex.search(self.buf)
            if m:
                self.last_output = self.buf[:m.start()]
                self.buf = self.buf[m.end():]
                return m
            left = deadline - time.time()
            if left <= 0:
                tail = self.buf[-200:]
                raise TimeoutError(f"no match for {pattern!r}; last output: {tail!r}")
            self._recv(min(left, 0.5))

    def send(self, text):
        self.sock.sendall(text.encode("latin1") + b"\r\n")

    def login(self, user, password):
        self.buf = ""
        m = None
        end = time.time() + 6
        while time.time() < end and m is None:
            self._recv(0.5)
            m = re.search(r"(?i)login:|[#$] $", self.buf)
        if m and m.group(0).lower() == "login:":
            self.buf = ""
            self.send(user)
            self.expect(r"(?i)password:", 8)
            self.send(password)
            self.expect(r"[#$] ", 10)
        self.buf = ""
        self.send("")
        self.expect(r"[#$] ", 5)
        self.buf = ""

    def run(self, command, timeout=120):
        """Run a shell command on the device; return (rc, output text)."""
        self.marks += 1
        mark = self.marks
        # The echoed command line contains "@@""END" (with quotes), so only the
        # real output, which has "@@END<n>:<rc>@@", matches the pattern.
        self.send(f'{command}; echo "@@""END{mark}:$?@@"')
        m = self.expect(rf"@@END{mark}:(\d+)@@", timeout)
        return int(m.group(1)), self.last_output


def main(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    tftp_ip, usb_dir = argv[1], argv[2].rstrip("/")
    entries = []
    for arg in argv[3:]:
        parts = arg.split(":")
        if len(parts) != 4:
            print(f"device_tftp: bad entry {arg!r} (want NAME:STAGE:MD5:SIZE)", file=sys.stderr)
            return 2
        entries.append(tuple(parts))

    host, _, port = os.environ.get("DEVICE_TELNET", "127.0.0.1:8023").partition(":")
    user = os.environ.get("DEVICE_USER", "root")
    password = os.environ.get("DEVICE_PASSWORD")
    if password is None:
        password = getpass.getpass(f"device password for {user}: ")
    overwrite = os.environ.get("DEPLOY_OVERWRITE") == "1"

    dev = Device(host, int(port or 23))
    try:
        dev.login(user, password)
        rc, out = dev.run(f"grep -q ' {usb_dir} ' /proc/mounts")
        if rc != 0:
            print(f"device_tftp: {usb_dir} is not mounted on the device", file=sys.stderr)
            return 1

        rc, out = dev.run(f"df -k {usb_dir}")
        free_kb = None
        for line in out.splitlines():
            cols = line.split()
            if cols and cols[0].startswith("/dev/") and len(cols) >= 4 and cols[3].isdigit():
                free_kb = int(cols[3])
        if free_kb is None:
            print("device_tftp: could not read free space:\n" + out, file=sys.stderr)
            return 1
        need_kb = sum((int(size) + 1023) // 1024 for _, _, _, size in entries)
        print(f"device: {usb_dir} has {free_kb} KB free, the images need {need_kb} KB")
        if need_kb > free_kb:
            print("device_tftp: not enough free space on the stick", file=sys.stderr)
            return 1

        failures = 0
        for name, stage, md5, size in entries:
            dest = f"{usb_dir}/{name}"
            rc, _ = dev.run(f"[ -e {dest} ]")
            if rc == 0 and not overwrite:
                print(f"device_tftp: {dest} already exists; set DEPLOY_OVERWRITE=1 to replace it",
                      file=sys.stderr)
                failures += 1
                continue

            print(f"device: tftp {stage} -> {dest}")
            rc, out = dev.run(f"tftp -g -r {stage} -l {dest} {tftp_ip}", timeout=600)
            if rc != 0:
                print(f"device_tftp: tftp failed for {name} (rc {rc}):\n{out}", file=sys.stderr)
                dev.run(f"rm -f {dest}")
                failures += 1
                continue

            dev.run("sync")
            rc, out = dev.run(f"md5sum {dest}", timeout=300)
            found = re.search(r"([0-9a-f]{32})\s+" + re.escape(dest), out)
            if rc != 0 or not found:
                print(f"device_tftp: md5sum of {dest} failed:\n{out}", file=sys.stderr)
                failures += 1
                continue
            if found.group(1) != md5:
                print(f"device_tftp: md5 mismatch for {dest}: device {found.group(1)}, "
                      f"host {md5}. Removing the copy.", file=sys.stderr)
                dev.run(f"rm -f {dest}")
                failures += 1
                continue
            print(f"device: {dest} ok (md5 {md5}, {size} bytes)")

        return 1 if failures else 0
    finally:
        dev.close()


if __name__ == "__main__":
    sys.exit(main(sys.argv))
