# zteonu-fw entry point. The build rules are in build.mk.
#
#   make                 MODE=arm64 (default): 64-bit image, glibc bundled, hard float
#   make MODE=arm        32-bit ARM image (arm32 is accepted as a name for it)
#   make MODE=arm64      the same as the default
#   make MODE=all        both images, one after another
#
# Output: output/osgi-<MODE>.img. `make help` lists the other targets.

TOP := $(abspath $(CURDIR))

MODE ?= arm64
ifeq ($(MODE),arm32)
  override MODE := arm
endif
ifeq ($(filter $(MODE),arm arm64 all),)
  $(error MODE must be one of 'arm arm64 all' (arm32 also means arm), not '$(MODE)')
endif

# The modes that `all` builds, in order.
BUILD_MODES := arm arm64

# Goals that do not depend on the mode: run once, not per mode.
MODE_INDEPENDENT := help clean distclean distclean-dl deploy list-modules lint default config save

ifeq ($(MODE),all)
  ALL_GOALS := $(or $(MAKECMDGOALS),all)
  .PHONY: $(ALL_GOALS)
  .DEFAULT_GOAL := all
  $(ALL_GOALS):
	$(if $(filter $@,$(MODE_INDEPENDENT)),$(MAKE) --no-print-directory MODE=arm $@,set -e; for m in $(BUILD_MODES); do $(MAKE) --no-print-directory MODE=$$m $@; done)

else
  include $(TOP)/build.mk
endif
