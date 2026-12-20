# openssh-server -- OpenSSH SSH daemon.
#
# Upstream portable release tarballs from openssh.com.

OPENSSH_VER = 9.8p1

SRC_URL  = https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-$(OPENSSH_VER).tar.gz

# OpenSSH's ./configure is heavy; we pass minimal cross-compile flags.
# The resulting binaries use dynamic linking by default (consistent
# with the project's FR8).
#
# NOTE: MOD_INSTALLDIR / this module's rootfs/ overlay both represent
# the root of the final image, which the device mounts at /usr/java.
# So --prefix/--sysconfdir here are written WITHOUT a /usr/java prefix
# (only paths consulted at device boot time after the mount is
# active, e.g. in a run script, need that prefix).
#
# zlib and openssl are both required by OpenSSH's configure (zlib for
# compression, openssl for crypto); both are provided by sibling
# modules and referenced here via their staged install/ trees ($$TOP
# is exported by the top-level Makefile).
MOD_DEPENDS = zlib openssl

# $(ROOT_PREFIX) comes from config.env (this module's own config.env,
# if it has one, overrides the top-level one).
#
# - --sysconfdir: where ssh/sshd look for their system-wide config by
#   default: $(ROOT_PREFIX)/etc/ssh, the merged writable etc (see rcS).
#
# This build does NOT patch OpenSSH's notion of root's home directory
# (uid 0's pw_dir stays whatever /etc/passwd says, typically /root,
# read-only on the device). That is fine for this project's scope:
# only inbound sshd/scp is used, never ssh/scp as a client acting as
# root. The one thing that would otherwise need root's home - looking
# up AuthorizedKeysFile - is instead pointed at an explicit absolute
# path in sshd_config (see openssh-server/rootfs/etc/ssh/sshd_config),
# which sshd resolves without ever consulting pw_dir.
# PATH of a login session on the device. sshd sets it itself, and a
# remote `scp -O` (legacy protocol) runs its `scp -t` through that PATH, so
# the image's bin directories must be in it. This value is read on the device,
# after the image is mounted, so the /usr/java prefix is written out literally
# (see the install-path convention in README.md). The system directories come
# first, as in the wrapper's PATH.
SSH_SESSION_PATH = /usr/sbin:/usr/bin:/sbin:/bin:/usr/java/bin:/usr/java/sbin:/usr/java/usr/bin:/usr/java/usr/sbin

# --disable-lastlog: the device has no /var/log/lastlog. Without this option sshd
# logs "lastlog_openseek: Couldn't stat /var/log/lastlog" on every login. Only the
# lastlog record is turned off; utmp and wtmp are unchanged.
MOD_CONFIGURE = \
    zlib_install="$$BUILD_DIR/zlib/install/usr"; \
    openssl_install="$$BUILD_DIR/openssl/install/usr"; \
    cd "$$MOD_SRC_DIR" && \
    ./configure \
        --host="$$(echo $$CROSS_COMPILE | sed 's/-$$//')" \
        --prefix=/usr \
        --sysconfdir=$(ROOT_PREFIX)/etc/ssh \
        --disable-strip \
        --without-pam \
        --without-selinux \
        --without-kerberos5 \
        --without-rpath \
        --disable-lastlog \
        --with-default-path=$(SSH_SESSION_PATH) \
        --with-superuser-path=$(SSH_SESSION_PATH) \
        --with-zlib="$$zlib_install" \
        --with-ssl-dir="$$openssl_install" \
        CC="$$CC" \
        LDFLAGS="-Wl,-rpath,'\$$\$$ORIGIN/../lib' -Wl,-rpath,'\$$\$$ORIGIN/../lib' -Wl,-rpath,'\$$\$$ORIGIN/../lib'"

MOD_BUILD = \
    make -C "$$MOD_SRC_DIR" -j"$$(nproc)"

# install-nokeys stages ssh_config, sshd_config and moduli under the
# compiled-in sysconfdir. That is $(ROOT_PREFIX)/etc/ssh: a path in the
# device's writable etc, which is not part of this read-only image, so
# staging it would only add a useless $(ROOT_PREFIX) tree under the install
# directory. Our sshd_config ships from rootfs/etc/ssh instead and is passed
# with -f. (sshd just logs that moduli is missing and uses a built-in
# group.)
#
# root's authorized_keys. The image has to carry one, or key login would be
# impossible until somebody logs in with a password and installs a key.
# sshd reads $(ROOT_PREFIX)/etc/root/.ssh/authorized_keys on the device, in the
# writable etc; the firstboot script 10-sshd seeds it from the image's root/.ssh
# when there is no authorized_keys yet.
#
# The step below makes sure the source tree has root/.ssh/authorized_keys in
# the top-level rootfs/, which every build overlays into the image:
#   - if an authorized_keys is already there (top-level rootfs/ or this
#     module's rootfs/), it is left alone. Put your own key there to use it;
#   - otherwise an ed25519 key pair is created if it does not exist yet, and
#     the public half is written to $TOP/rootfs/root/.ssh/authorized_keys.
#     The PRIVATE key stays in the project directory,
#     openssh-server/root_id_ed25519 (no .pub is kept: the public key is
#     derived from it with ssh-keygen -y). It is not in build/
#     (which `make clean` wipes), and later builds reuse it. It is git-ignored:
#     do not commit it. The public key is not secret and can be committed.
# Needs ssh-keygen on the BUILD host (openssh-client). The file modes are
# fixed when the rootfs is assembled (top-level Makefile).
MOD_INSTALL = \
    make -C "$$MOD_SRC_DIR" DESTDIR="$$MOD_INSTALLDIR" install-nokeys && \
    rm -rf "$$MOD_INSTALLDIR$(ROOT_PREFIX)" && \
    rm -f "$$MOD_INSTALLDIR/root/.ssh/authorized_keys" && \
    found=""; \
    for root in "$$TOP/rootfs" "$$MOD_DIR/rootfs"; do \
        if [ -f "$$root/root/.ssh/authorized_keys" ]; then found="$$root/root/.ssh/authorized_keys"; fi; \
    done; \
    if [ -n "$$found" ]; then \
        echo "  [openssh-server] root authorized_keys already provided: $$found"; \
    else \
        key="$$MOD_DIR/root_id_ed25519"; \
        command -v ssh-keygen >/dev/null 2>&1 || { \
            echo "ERROR: ssh-keygen not found; it is needed on the build host to create root's key (sudo apt-get install -y openssh-client)" >&2; \
            exit 1; \
        }; \
        if [ ! -f "$$key" ]; then \
            ssh-keygen -q -t ed25519 -N "" -C "zteonu-fw root" -f "$$key" && \
            rm -f "$$key.pub" && \
            echo "  [openssh-server] created root's private key $$key (keep it private, it is git-ignored)"; \
        fi; \
        install -d -m 0700 "$$TOP/rootfs/root/.ssh" && \
        ssh-keygen -y -f "$$key" > "$$TOP/rootfs/root/.ssh/authorized_keys" && \
        chmod 0600 "$$TOP/rootfs/root/.ssh/authorized_keys" && \
        echo "  [openssh-server] root authorized_keys written to $$TOP/rootfs/root/.ssh/authorized_keys"; \
    fi
# This module installs standard /usr/bin, /usr/sbin, /usr/lib and
# /usr/libexec paths; it does not create an extra /usr/openssh tree.
