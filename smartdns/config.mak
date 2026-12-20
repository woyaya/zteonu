# smartdns -- a DNS forwarder/filter.
#
# Upstream: https://github.com/pymumu/smartdns

SMARTDNS_VER = Release46

# The tagged release archive, not a git clone: dl/ only ever holds
# downloaded archives, and this is built from build/smartdns/src.
SRC_URL  = https://github.com/pymumu/smartdns/archive/refs/tags/$(SMARTDNS_VER).tar.gz

MOD_DEPENDS = openssl

MOD_CONFIGURE =

# smartdns' Makefile honours CROSS_COMPILE and CC. $(SMARTDNS_VER) is a
# Make variable (single $, baked in at parse time); $$MOD_SRC_DIR etc.
# are shell variables (written as "$$VAR" here, resolved by the shell
# at build time).
#
# NO_GIT_VER=1: smartdns's Makefile otherwise runs `git describe` to
# stamp a commit id. The source tree lives under this repository's
# build/ directory, so git would happily report THIS repository's
# commit instead; VER (the release tag) is the correct version.
#
# OpenSSL headers/libs come from the openssl module's own staged
# install/ tree (built before this module, via MOD_DEPENDS above).
# $$BUILD_DIR (build/<MODE>) is exported by the top-level Makefile, so any
# module can reference a dependency's install path as $$BUILD_DIR/<module>/install.
# (That install tree mirrors the final rootfs root, i.e. no /usr/java
# prefix - see the note in openssl/config.mak.)
MOD_BUILD = \
    openssl_install="$$BUILD_DIR/openssl/install/usr"; \
    make -C "$$MOD_SRC_DIR" \
        CC="$$CC" \
        CROSS_COMPILE="$$CROSS_COMPILE" \
        VER="$(SMARTDNS_VER)" \
        NO_GIT_VER=1 \
        CFLAGS="-I$$openssl_install/include" \
        LDFLAGS="-L$$openssl_install/lib64 -L$$openssl_install/lib -Wl,-rpath,'\$$\$$ORIGIN/../lib64' -Wl,-rpath,'\$$\$$ORIGIN/../lib'"

# Install the resulting binary into /usr/smartdns/bin/.
MOD_INSTALL = \
    install -d "$$MOD_INSTALLDIR/usr/bin"; \
    install -m 0755 "$$MOD_SRC_DIR/src/smartdns" "$$MOD_INSTALLDIR/usr/bin/smartdns"

# The service script (etc/init.d/smartdns) and the default smartdns.conf
# are hand-maintained files under this module's rootfs/ overlay.
