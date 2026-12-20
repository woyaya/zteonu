# zteonu-fw entry point. The build rules are in build.mk.
#
#   make                 MODE=arm (default): 32-bit image, glibc bundled
#   make MODE=arm        the same (arm32 is accepted as a name for it)
#   make MODE=arm64      64-bit image, glibc bundled
#   make MODE=docker     32-bit image built in the build container (device glibc)
#   make MODE=all        all three images, one after another
#
# Output: output/osgi-<MODE>.img. `make help` lists the other targets.

TOP := $(abspath $(CURDIR))

MODE ?= arm
ifeq ($(MODE),arm32)
  override MODE := arm
endif
ifeq ($(filter $(MODE),arm arm64 docker all),)
  $(error MODE must be one of 'arm arm64 docker all' (arm32 also means arm), not '$(MODE)')
endif

# The modes that `all` builds, in order.
BUILD_MODES := arm arm64 docker

# Goals that do not depend on the mode: run once, not per mode.
MODE_INDEPENDENT := help clean distclean distclean-dl deploy list-modules lint default config save

# docker mode must run inside the build container (it needs a glibc of 2.26 or
# older). On the host, every goal is passed to the container, except the ones
# that only touch files on the host. Inside the container, IN_CONTAINER=1 and the
# normal rules in build.mk run.
DOCKER_HOST := $(if $(filter docker,$(MODE)),$(if $(filter 1,$(IN_CONTAINER)),,1))

ifeq ($(MODE),all)
  ALL_GOALS := $(or $(MAKECMDGOALS),all)
  .PHONY: $(ALL_GOALS)
  .DEFAULT_GOAL := all
  $(ALL_GOALS):
	$(if $(filter $@,$(MODE_INDEPENDENT)),$(MAKE) --no-print-directory MODE=arm $@,set -e; for m in $(BUILD_MODES); do $(MAKE) --no-print-directory MODE=$$m $@; done)

else ifeq ($(DOCKER_HOST),1)
  .DEFAULT_GOAL := all
  $(MODE_INDEPENDENT):
	$(MAKE) --no-print-directory -f $(TOP)/build.mk MODE=docker $@

  # Every other goal: run it in the build container.
  %:
	sh $(TOP)/tools/preflight.sh docker launch
	@docker image inspect zteonu-build >/dev/null 2>&1 || docker build -t zteonu-build $(TOP)/docker
	docker run --rm --user $$(id -u):$$(id -g) -e HOME=/tmp -v $(TOP):/work -w /work zteonu-build make MODE=docker IN_CONTAINER=1 $@

else
  include $(TOP)/build.mk
endif
