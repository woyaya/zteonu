# supervisor -- the service manager that wrapper (/bin/java) hands over to.
#
# One binary, two names. sbin/supervisor is the daemon; sbin/systemctl is a
# hard link to the very same file, and acts as the control client when it
# is started under that name (see the systemctl mode in supervisor.c).
#
# Source lives in-tree alongside this config.mak; SRC_URL is a bare
# relative path, which the build system resolves against this directory
# ($MOD_DIR) and treats as source type `file`. The module also has its own
# Makefile and tests for working on the program on the build host
# (`make -C supervisor test`); the top-level build does not use them.
#
# $ ESCAPING: this file is `include`d by the top-level Makefile, so write
# shell variables meant to survive to build time as "$$VAR".
SRC_URL  = supervisor.c
# No external configure step.
MOD_CONFIGURE =
# Plain dynamically linked ELF, like every other module. The directory
# layout (ROOT_DIR) is left at the built-in default, /usr/java;
# see the directory section in supervisor/README.md.
MOD_BUILD = \
    cp "$$MOD_DIR/supervisor.c" "$$MOD_BUILDDIR/supervisor.c" && \
    "$$CC" -std=c11 -O2 -Wall -Wextra -Wpedantic \
        -o "$$MOD_BUILDDIR/supervisor" "$$MOD_BUILDDIR/supervisor.c" && \
    "$$STRIP" "$$MOD_BUILDDIR/supervisor"
# `ln -f` makes a hard link, not a symlink: both names are the same inode.
# cp -a (rootfs assembly), strip and mksquashfs all keep the link; if one
# of them ever stopped doing so the image would merely hold two identical
# copies, which still works because the mode is chosen by argv[0].
MOD_INSTALL = \
    install -d "$$MOD_INSTALLDIR/sbin" && \
    install -m 0755 "$$MOD_BUILDDIR/supervisor" "$$MOD_INSTALLDIR/sbin/supervisor" && \
    ln -f "$$MOD_INSTALLDIR/sbin/supervisor" "$$MOD_INSTALLDIR/sbin/systemctl"
