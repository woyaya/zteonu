# wrapper -- project-authored setuid-root ELF deployed as /bin/java.
#
# Source lives in-tree alongside this config.mak; SRC_URL is a bare
# relative path, which the build system infers as source type `file`
# and resolves against this directory ($MOD_DIR). The top-level
# Makefile copies the resolved source into a per-module scratch area
# ($MOD_BUILDDIR) and runs the recipes below inside it.
#
# $ ESCAPING: this file is `include`d by the top-level Makefile (one
# normal Make expansion pass, exactly like any Makefile recipe). Write
# shell variables meant to survive to build time as "$$VAR" (the usual
# single Make-recipe escaping) - e.g. $$MOD_DIR below. A single
# $(VAR) is still a normal, one-shot Make variable reference (e.g. for
# version numbers baked into a download URL at parse time).
SRC_URL  = wrapper.c

# Build-time defaults (see the top of wrapper.c). ROOT_DIR is inferred from
# /proc/self/exe and falls back to WRAPPER_ROOT_DIR. CONFIG_DIR is taken from the
# command line or the environment (root callers only), then from
# WRAPPER_CONFIG_DIR. The environment the wrapper passes on is set by the program.
WRAPPER_ROOT_DIR   = /usr/java
WRAPPER_CONFIG_DIR = /userconfig

# No external configure step.
MOD_CONFIGURE =
# Cross-compile a plain ELF with warnings on. We deliberately do NOT
# use -static here (see FR8 in requirements.md: dynamic linking by
# default; the module's own binaries ship alongside the device-shared
# libc). CFLAGS/LDFLAGS can be overridden from the environment.
MOD_BUILD = \
    cp "$$MOD_DIR/wrapper.c" "$$MOD_BUILDDIR/wrapper.c" && \
    "$$CC" -O2 -Wall -Wextra -Wno-unused-parameter \
        -DROOT_DIR='"$(WRAPPER_ROOT_DIR)"' -DCONFIG_DIR='"$(WRAPPER_CONFIG_DIR)"' \
        -o "$$MOD_BUILDDIR/java" "$$MOD_BUILDDIR/wrapper.c" && \
    "$$STRIP" "$$MOD_BUILDDIR/java"
# Install the resulting binary as /bin/java inside the staged install
# tree. Mode 4755 (setuid root) and ownership root:root are enforced
# centrally at image-assembly time (the rootfs/.assembled rule in the
# top-level Makefile), because chown to root cannot be performed by a
# non-root build host; mksquashfs's -all-root handles ownership in the
# final image regardless.
MOD_INSTALL = \
    install -d "$$MOD_INSTALLDIR/bin" && \
    install -m 0755 "$$MOD_BUILDDIR/java" "$$MOD_INSTALLDIR/bin/java"
# The wrapper is NOT itself a long-running service: it is osgid's entry
# point, and it execs /usr/java/sbin/supervisor. Its own compilation does
# not need the supervisor to exist, but the dependency is declared so the
# build order places supervisor first and its files are in the install
# tree before rootfs assembly.
MOD_DEPENDS = supervisor
