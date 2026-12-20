CC ?= cc
CFLAGS ?= -std=c11 -O2 -g -Wall -Wextra -Wpedantic
CPPFLAGS ?=
LDFLAGS ?=

# Directory layout can be overridden at build time with string macros, e.g.
#   make CPPFLAGS='-DROOT_DIR=\"/opt/fw\"'
# Only ROOT_DIR: the service and link directories are derived from it.

.PHONY: all clean test
all: supervisor

supervisor: supervisor.c
	$(CC) $(CPPFLAGS) $(CFLAGS) -o $@ $< $(LDFLAGS)

# A build with ROOT_DIR set at compile time, used only by the tests to check
# that a compile-time value beats the default and loses to the environment and
# the command line.
supervisor-ct: supervisor.c
	$(CC) $(CPPFLAGS) -DROOT_DIR='"/ct/root"' \
		$(CFLAGS) -o $@ $< $(LDFLAGS)

clean:
	rm -f supervisor supervisor-ct

# The test harness creates an isolated service tree and never requires root.
test: supervisor supervisor-ct
	./test.sh ./supervisor ./supervisor-ct
