# openssl -- TLS/crypto library.
#
# Upstream: https://www.openssl.org/
#
# Provides libcrypto/libssl + headers for other modules (smartdns,
# openssh-server) that need TLS support. Built as a shared library and
# installed under /usr/openssl so dependents can find both the headers
# (for compiling) and the .so files (for the final rootfs).
#
# NOTE: MOD_INSTALLDIR / the module's rootfs/ overlay both represent
# the root of the final image, which the device mounts at /usr/java.
# So install paths here are written WITHOUT a /usr/java prefix (e.g.
# --prefix=/usr, not /usr/java/usr/openssl). Only paths
# consulted at device boot time, after the mount is active (e.g. in a
# run script), need the /usr/java prefix.
#
# OpenSSL's own `Configure` script (Perl, not autoconf) understands
# cross targets by name (e.g. "linux-armv4") rather than --host=.

OPENSSL_VER = 3.3.2

SRC_URL = https://github.com/openssl/openssl/releases/download/openssl-$(OPENSSL_VER)/openssl-$(OPENSSL_VER).tar.gz

# CC is the module compiler wrapper (see LINK_FLAGS in the Makefile), so the
# libraries get the image RUNPATH. Configure takes CC as a complete path and
# prepends CROSS_COMPILE (read from the environment) to it, so Configure runs
# with CROSS_COMPILE empty. AR and RANLIB carry the cross prefix instead.
MOD_CONFIGURE = \
    cd "$$MOD_SRC_DIR" && \
    case "$$ARCH" in aarch64) target=linux-aarch64 ;; *) target=linux-armv4 ;; esac && \
    env CROSS_COMPILE= CC="$$CC" AR="$${CROSS_COMPILE}ar" RANLIB="$${CROSS_COMPILE}ranlib" \
    ./Configure "$$target" \
        --prefix=/usr \
        --openssldir=$(ROOT_PREFIX)/etc/ssl \
        shared no-tests no-docs

MOD_BUILD = \
    make -C "$$MOD_SRC_DIR" build_libs; \
    make -C "$$MOD_SRC_DIR" apps/openssl

# The final image uses standard /usr/bin and /usr/lib paths, rather
# than a module-specific /usr/openssl directory.

# Only install libs/headers/binary - skip docs/man pages, which this
# build system has no use for and which pull in extra host tooling.
MOD_INSTALL = \
    make -C "$$MOD_SRC_DIR" DESTDIR="$$MOD_INSTALLDIR" \
        install_dev install_runtime install_runtime_libs install_engines
