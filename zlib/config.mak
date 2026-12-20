# zlib -- compression library.
#
# Upstream: https://zlib.net/
#
# Required by openssh-server (compression support) and available to
# any other module that links against it. zlib's `./configure` is a
# hand-rolled script (not autoconf) that detects the compiler from the
# CC environment variable rather than accepting --host=; cross builds
# work by simply pointing CC/AR/RANLIB at the cross toolchain and
# telling it not to try running any test binaries.
#
# NOTE: MOD_INSTALLDIR / this module's rootfs/ overlay both represent
# the root of the final image, which the device mounts at /usr/java.
# So --prefix= here is written WITHOUT a /usr/java prefix.

ZLIB_VER = 1.3.1

SRC_URL = https://github.com/madler/zlib/releases/download/v$(ZLIB_VER)/zlib-$(ZLIB_VER).tar.gz

MOD_CONFIGURE = \
    cd "$$MOD_SRC_DIR" && \
    CC="$$CC" AR="$${CROSS_COMPILE}ar" RANLIB="$${CROSS_COMPILE}ranlib" \
    ./configure --prefix=/usr

MOD_BUILD = \
    make -C "$$MOD_SRC_DIR" -j"$$(nproc)" \
        CC="$$CC" AR="$${CROSS_COMPILE}ar" RANLIB="$${CROSS_COMPILE}ranlib"

# The final image uses standard /usr/lib paths, rather than a
# module-specific /usr/zlib directory.
MOD_INSTALL = \
    make -C "$$MOD_SRC_DIR" DESTDIR="$$MOD_INSTALLDIR" install
