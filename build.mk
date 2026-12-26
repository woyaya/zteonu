# zteonu-fw top-level Makefile.
#
# Orchestrates module discovery, source download, cross-compilation, rootfs
# assembly, and squashfs packaging into output/osgi-<MODE>.img for ZTE ONT devices.
#
# This Makefile is self-contained: no helper shell scripts are checked into
# the repository for the build logic itself. Each module directory
# contributes a `config.mak` fragment (included below) that declares only
# the module-specific differences (source location, and optionally
# overridden phase recipes). All common scaffolding (directory creation,
# stamp tracking, dependency wiring, logging) lives here as reusable Make
# macros.
#
# IMPLEMENTATION NOTE ON "$" ESCAPING (read this before touching the
# per-module rule generation below): GNU Make's $(eval ...) function
# expands its argument TWICE - once by eval itself, once again when the
# result is parsed as makefile syntax (see the GNU Make manual, "Eval
# Function"). Nesting a SECOND $(eval ...) around a value that already
# passed through one eval (e.g. snapshotting a module's config.mak fields
# into module-prefixed variables, and later using those variables inside
# $(eval $(call MODULE_RULES,...))) compounds this, and empirically
# produces unpredictable results for "$" sequences (verified: 2 "$" are
# silently destroyed, 4 are mostly fine, but longer chains start
# reproducing shell's "$$" => PID special variable instead of plain
# folding). This is NOT a simple "double the dollar signs per eval layer"
# rule in practice once two or more evals compound.
#
# To avoid this entirely, this Makefile uses a different strategy: each
# module's config.mak fields (SRC_TYPE, SRC_URL, MOD_BUILD, etc) are
# written out to plain text files under build/.modcache/<module>/<FIELD>
# via $(file >...) IMMEDIATELY after that module's config.mak is
# `include`d (a single eval context, so config.mak authors only ever need
# the ordinary single level of "$$" => "$" escaping, exactly like any
# normal Makefile recipe line). These files are then read back with
# $(shell cat ...) or sourced directly by recipes - never through a
# second $(eval ...) - so no further "$" folding occurs after this point.
#
# User-facing targets:
#   make default            Seed .config from config_default
#   make config              Interactive Y/n per-module selection
#   make save                Copy .config back to config_default
#   make download            Fetch source archives into dl/ (no extraction)
#   make <module>            Build a single module (and its MOD_DEPENDS)
#   make                     Build the modules, assemble output/<MODE>/rootfs, produce output/osgi-<MODE>.img
#   make modules             Build all enabled modules only
#   make rootfs              modules + assemble output/rootfs (no image)
#   make image               Pack the existing output/<MODE>/rootfs into output/osgi-<MODE>.img
#   make clean               Remove build/, output/ (incl. output/rootfs; keeps dl/)
#   make distclean           clean + remove .config (keeps dl/)
#   make distclean-dl        Remove dl/ (the download cache) - explicit opt-in only
#   make lint                Run shellcheck on the authored shell scripts
#   make help                Show all targets
#
# Build modes (MODE=arm64 is the default; MODE=arm):
#   make                    Build the arm64 image into output/osgi-arm64.img
#   make MODE=arm           Build the 32-bit ARM image into output/osgi-arm.img
#   make MODE=all           Build both images (arm, arm64)
#
# Verbosity:
#   make            V=0     Quiet (default): one short line per step
#   make            V=1     Verbose: echo full recipe commands

# ---------------------------------------------------------------------------
# Verbosity control (kernel-Makefile style V=0/V=1)
# ---------------------------------------------------------------------------

V ?= 0
ifeq ($(V),1)
  Q :=
  QUIET_ECHO := :
else
  Q := @
  QUIET_ECHO := echo
endif

# ---------------------------------------------------------------------------
# Configurable toolchain / layout variables
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Build mode and toolchain
# ---------------------------------------------------------------------------
#
# MODE selects the toolchain and how the image gets its C library. The device
# runs 32-bit ARM userland (ARM EABI, glibc 2.26, loader /lib/ld-linux.so.3)
# on an aarch64 kernel.
#
#   arm   32-bit ARM, hard-float ABI, with the host's arm-linux-gnueabihf
#           gcc. The image carries its own glibc (2.35) and loader under /usr/java/lib
#           ("bundle" mode), so the device's glibc is not used. FLOAT_ABI=soft (set in
#           the environment or on the make command line) builds the soft-float variant
#           with arm-linux-gnueabi gcc, in build/arm-soft and output/osgi-arm-soft.img.
#   arm64   (default) 64-bit ARM with the host's aarch64-linux-gnu gcc. Hard float is its
#           only float ABI. Bundle mode too.
#
# Each mode builds in build/<MODE>/ and writes output/<MODE>/ and
# output/osgi-<MODE>.img.
MODE            ?= arm64
MODES           := arm arm64
ifeq ($(filter $(MODE),$(MODES)),)
  $(error MODE must be one of '$(MODES)', not '$(MODE)')
endif
# FLOAT_ABI: the float calling convention of the 32-bit ARM mode (arm). hard is the
# default. soft is for a build that must not need the armhf toolchain. Set it in the
# environment or on the command line:  FLOAT_ABI=soft make   or   make FLOAT_ABI=soft
# arm64 has one ABI, so the variable does not apply to it and is empty there.
ifeq ($(MODE),arm)
  FLOAT_ABI     ?= hard
  ifeq ($(filter $(FLOAT_ABI),hard soft),)
    $(error FLOAT_ABI must be 'hard' or 'soft', not '$(FLOAT_ABI)')
  endif
else
  override FLOAT_ABI :=
endif
# ARM_ARCH: the instruction set of the 32-bit ARM mode (arm), the -march of every
# module. armv7 is the default (gcc's armv7-a); armv6 means gcc's armv6zk. The gcc names
# are accepted too. The device is a Cortex-A53, and its kernel has no CP15 barrier
# emulation, so ARMv6 code that uses CP15 barriers stops with SIGILL.
# Set it in the environment or on the command line:  ARM_ARCH=armv6 make   or   make ARM_ARCH=armv6
# ARM_MARCH is the gcc -march that results. The modules get it as the environment
# variable ARM_MARCH (their own -march settings, e.g. zerotier, follow it).
ARM_ARCH      ?= armv7
ifeq ($(ARM_ARCH),armv7)
  ARM_MARCH   := armv7-a
else ifeq ($(ARM_ARCH),armv6)
  ARM_MARCH   := armv6zk
else
  ARM_MARCH   := $(ARM_ARCH)
endif
ifeq ($(MODE),arm)
  ifneq ($(filter armv6%,$(ARM_MARCH)),)
    $(warning ARM_ARCH=$(ARM_ARCH): the device kernel has no CP15 barrier emulation; code built for ARMv6 that uses CP15 barriers stops with SIGILL)
  endif
endif

ifeq ($(MODE),arm64)
  ARCH          ?= aarch64
  CROSS_COMPILE ?= aarch64-linux-gnu-
  LOADER        := ld-linux-aarch64.so.1
  LINK_MODE     := bundle
else
  ARCH          ?= arm
  ifeq ($(FLOAT_ABI),hard)
    CROSS_COMPILE ?= arm-linux-gnueabihf-
    LOADER        := ld-linux-armhf.so.3
  else
    CROSS_COMPILE ?= arm-linux-gnueabi-
    LOADER        := ld-linux.so.3
  endif
  LINK_MODE     := bundle
endif
# Compiler flags of the arm mode: the instruction set (ARM_ARCH), and with the hard-float
# ABI the VFP unit. The $(CC) and $(CXX_WRAP) wrappers pass them to every compile and link,
# so all modules of the image use the same instruction set and ABI. VFPv3-D16 is the VFP
# subset that every ARMv7 CPU has.
TARGET_FLAGS   :=
ifeq ($(MODE),arm)
  TARGET_FLAGS := -march=$(ARM_MARCH)
  # armv6zk compiles to Thumb-1 by default, and Thumb-1 has no hard-float ABI. ARM mode
  # (-marm) is what ZeroTier's own ARMv6 flags use too.
  ifneq ($(filter armv6%,$(ARM_MARCH)),)
    TARGET_FLAGS += -marm
  endif
  ifeq ($(FLOAT_ABI),hard)
    # ARMv6 (ARM1176) has VFPv2 only; ARMv7 has VFPv3-D16 as the common subset.
    ifneq ($(filter armv6%,$(ARM_MARCH)),)
      TARGET_FLAGS += -mfpu=vfp -mfloat-abi=hard
    else
      TARGET_FLAGS += -mfpu=vfpv3-d16 -mfloat-abi=hard
    endif
  else
    TARGET_FLAGS += -mfloat-abi=soft
  endif
endif
# Build directory and image name of a variant: the soft-float ABI and a non-default
# ARM_ARCH add a suffix. The default (hard-float, armv7-a) keeps the plain names
# (build/arm, output/osgi-arm.img).
ABI_SUFFIX      :=
ifeq ($(MODE)/$(FLOAT_ABI),arm/soft)
  ABI_SUFFIX    := -soft
endif
ifeq ($(MODE),arm)
  ifneq ($(ARM_MARCH),armv7-a)
    ABI_SUFFIX  := $(ABI_SUFFIX)-$(if $(filter armv6zk,$(ARM_MARCH)),armv6,$(ARM_MARCH))
  endif
endif

CC_CROSS        := $(CROSS_COMPILE)gcc
STRIP           := $(CROSS_COMPILE)strip
HOST_CC         ?= cc

TOP             := $(abspath $(CURDIR))
BUILD_DIR       := $(TOP)/build/$(MODE)$(ABI_SUFFIX)
MODCACHE_DIR    := $(BUILD_DIR)/.modcache
DLCACHE_DIR     := $(TOP)/dl
OUTPUT_DIR      := $(TOP)/output/$(MODE)$(ABI_SUFFIX)
ROOTFS_DIR      := $(OUTPUT_DIR)/rootfs
IMAGE_FILE      := $(TOP)/output/osgi-$(MODE)$(ABI_SUFFIX).img
CONFIG_FILE     := $(TOP)/.config
DEFAULT_CONFIG  := $(TOP)/config_default

SQUASHFS_OPTS   ?= -comp gzip -no-xattrs -all-root

# Modules compile and link with $(CC), a wrapper script that runs the cross gcc
# with LINK_FLAGS appended to every call. A module's own LDFLAGS can override
# flags written in its recipes, so the flags that make the image self-contained
# are added here:
#   - RUNPATH: programs and libraries find the image's libraries in
#     /usr/java/lib and /usr/java/usr/lib, without LD_LIBRARY_PATH. NSS modules
#     (libnss_files, libnss_dns) are searched there too, so the bundled copies
#     are used.
#   - bundle mode: the programs name the bundled loader, and -z nodefaultlib
#     keeps the loader from falling back to the device's /lib (glibc 2.26
#     cannot run glibc 2.35). See tools/bundle-libs.sh.
IMAGE_LIB_DIRS  := /usr/java/lib:/usr/java/usr/lib
LINK_FLAGS      := -Wl,--enable-new-dtags -Wl,-rpath,$(IMAGE_LIB_DIRS)
ifeq ($(LINK_MODE),bundle)
  LINK_FLAGS    += -Wl,--dynamic-linker=/usr/java/lib/$(LOADER) -Wl,-z,nodefaultlib
endif
CC              := $(BUILD_DIR)/bin/cc
CXX_WRAP        := $(BUILD_DIR)/bin/c++

# Set once tools/preflight.sh has passed for this mode.
PREFLIGHT_STAMP := $(BUILD_DIR)/.preflight

# Convenience install-path prefixes modules may reference in their
# config.mak recipes. The final squashfs mounts read-only at /usr/java
# on the device, so these are paths *inside that mount*, not host paths.
PREFIX_SHARED   := /bin
PREFIX_SBIN     := /sbin
PREFIX_LIB      := /lib
PREFIX_ETC      := /etc

export TOP MODE BUILD_DIR LINK_MODE LOADER ARCH CROSS_COMPILE CC STRIP HOST_CC
export PREFIX_SHARED PREFIX_SBIN PREFIX_LIB PREFIX_ETC

# ---------------------------------------------------------------------------
# Module discovery
# ---------------------------------------------------------------------------
#
# A module is any top-level directory containing a config.mak file. Adding
# a module requires nothing more than creating such a directory - no edits
# to this Makefile.

ALL_MODULES := $(sort $(patsubst %/config.mak,%,$(wildcard */config.mak)))

# ---------------------------------------------------------------------------
# Targets that do not require .config to exist
# ---------------------------------------------------------------------------

NO_CONFIG_TARGETS := help default config save image clean distclean distclean-dl lint deploy list-modules

NEEDS_CONFIG := $(filter-out $(NO_CONFIG_TARGETS),$(MAKECMDGOALS))
ifeq ($(MAKECMDGOALS),)
  NEEDS_CONFIG := yes
endif

ifneq ($(strip $(NEEDS_CONFIG)),)
  ifeq ($(wildcard $(CONFIG_FILE)),)
    $(error No .config found. Run 'make default' to seed from config_default, or 'make config' to configure interactively)
  endif
  include $(CONFIG_FILE)
  ENABLED_MODULES := $(foreach m,$(ALL_MODULES),$(if $(filter y,$(CONFIG_$(m))),$(m)))
endif

# ---------------------------------------------------------------------------
# Per-module config.mak loading
# ---------------------------------------------------------------------------
#
# Each module's config.mak uses plain, shared variable names (SRC_TYPE,
# SRC_URL, MOD_BUILD, etc) so authoring a module stays as simple as
# possible: write ordinary Makefile recipe text, escaping shell variables
# the usual single way ("$$VAR"), exactly as in any Makefile recipe.
#
# For each module we: clear the shared names, `include` that module's
# config.mak (one eval context - see the big note at the top of this
# file for why this matters), then IMMEDIATELY write each field's value
# out to build/.modcache/<module>/<FIELD> via $(file >...), which does
# NOT re-parse its content as makefile syntax (confirmed: content
# survives byte-for-byte). We never again touch these values through
# $(eval ...) - all downstream consumers either `cat`/`.`-source these
# files from inside a recipe, or (for the handful of fields read at
# parse time, like SRC_URL/MOD_DEPENDS) via $(shell cat ...).
#
# ANOTHER GNU MAKE QUIRK (confirmed empirically): clearing the shared
# variable names MUST be done with $(foreach v,...,$(eval $(v) :=)) -
# i.e. a SEPARATE $(eval ...) call per variable. Writing
# $(eval $(foreach v,...,$(v) :=)) instead - one $(eval) wrapping the
# whole multi-assignment text produced by $(foreach) - silently fails
# to clear anything, causing a module with no MOD_DEPENDS (etc) to
# inherit the PREVIOUS module's value from the prior loop iteration.

MODULE_CONFIG_VARS := SRC_URL SRC_REF MOD_DEPENDS MOD_CONFIGURE MOD_BUILD MOD_INSTALL

# config.env: device-level settings (see the file itself and README.md).
# The top-level file gives the defaults; a module's own config.env may
# override them, for that module only. ENV_KEYS is every key mentioned in
# ANY of these files, so a key a module introduces is also reset between
# modules. Each module's effective values are recorded as
# ENVV.<module>.<KEY> (the top-level defaults as ENVV._global.<KEY>) for
# the @KEY@ substitution done when the image is assembled.
CONFIG_ENV := $(TOP)/config.env

ifeq ($(wildcard $(CONFIG_ENV)),)
  $(error $(CONFIG_ENV) not found)
endif

ENV_KEYS := $(sort $(shell sed -n 's/^[[:space:]]*\([A-Za-z_][A-Za-z0-9_]*\)[[:space:]]*=.*/\1/p' \
              $(CONFIG_ENV) $(wildcard $(TOP)/*/config.env)))

$(foreach k,$(ENV_KEYS),$(eval $(k) :=))
include $(CONFIG_ENV)
$(foreach k,$(ENV_KEYS),$(eval ENVV._global.$(k) := $($(k))))

$(shell mkdir -p $(MODCACHE_DIR))

$(foreach m,$(ALL_MODULES),\
  $(foreach v,$(MODULE_CONFIG_VARS),$(eval $(v) :=))\
  $(foreach k,$(ENV_KEYS),$(eval $(k) := $(ENVV._global.$(k))))\
  $(if $(wildcard $(m)/config.env),$(eval include $(m)/config.env))\
  $(eval include $(m)/config.mak)\
  $(foreach k,$(ENV_KEYS),$(eval ENVV.$(m).$(k) := $($(k))))\
  $(shell mkdir -p $(MODCACHE_DIR)/$(m))\
  $(foreach v,$(MODULE_CONFIG_VARS),$(file >$(MODCACHE_DIR)/$(m)/$(v),$($(v))))\
)

# Helper to read back a module field's value at Makefile-parse time
# (used for fields consulted outside of recipes: SRC_URL for logging,
# MOD_DEPENDS for prerequisites).
# $(1) = module, $(2) = field name
modfield = $(shell cat $(MODCACHE_DIR)/$(1)/$(2) 2>/dev/null)

# ---------------------------------------------------------------------------
# Per-module build-state directories (common scaffolding, not duplicated
# in any module's config.mak)
# ---------------------------------------------------------------------------

mod_builddir   = $(BUILD_DIR)/$(1)
mod_stampdir   = $(BUILD_DIR)/$(1)/.stamps
mod_installdir = $(BUILD_DIR)/$(1)/install
mod_srcdir     = $(BUILD_DIR)/$(1)/src
mod_dldir      = $(DLCACHE_DIR)/$(1)
mod_cache      = $(MODCACHE_DIR)/$(1)

# ---------------------------------------------------------------------------
# Logging macros
# ---------------------------------------------------------------------------

# Used as a standalone recipe line (needs the leading @ to stay quiet
# in non-verbose mode): $(call step,module,message)
define step
	@$(QUIET_ECHO) "  [$(1)] $(2)"
endef

# Used INSIDE a multi-line shell command string (no leading @, since
# it is not at the start of a recipe line): $(call step_inline,module,message)
define step_inline
$(QUIET_ECHO) "  [$(1)] $(2)";
endef

# ---------------------------------------------------------------------------
# Per-module rule generator.
#
# For each module we generate:
#   - a phony target named after the module
#   - prerequisites on its MOD_DEPENDS (so Make's own graph provides
#     ordering/parallelism; a dependency naming a nonexistent module
#     produces Make's own "No rule to make target" error, satisfying the
#     "fail loudly" requirement without custom cycle/missing-module
#     detection code)
#   - a stamp-file chain: download -> extract -> configure -> build ->
#     install (download fills dl/, extract fills build/<module>/src)
#
# Every recipe line below either (a) contains no module-field values at
# all (only Make's own $(1) module-name parameter and fixed path
# variables), or (b) reads a module field's value via a plain shell
# `cat`/`.`-source of its build/.modcache/<module>/<FIELD> file INSIDE
# the recipe's shell invocation - never via a Make variable reference.
# This is what keeps this macro (routed through $(eval $(call
# MODULE_RULES,$(m)))) safe: there is nothing left in its body that both
# contains a module-field's shell-$ content AND is Make-variable text
# at the same time.
# ---------------------------------------------------------------------------

# Source acquisition is split into two steps with a hard rule about WHERE
# things live:
#
#   dl/<module>/      Only what was DOWNLOADED, never anything derived
#                     from it: the release archive as served (http), or
#                     a bare git repository (git, i.e. no work tree).
#                     Survives `make clean`, so a rebuild never touches
#                     the network.
#   build/<module>/src  The extracted source tree, where the module is
#                     configured and compiled. Always extracted fresh
#                     (the old tree is deleted first), so a build can
#                     never be polluted by a previous one, and patches
#                     in <module>/patches/ are applied exactly once.
#
# Both are plain `define`s expanded with $(call ...) inside recipes, NOT
# part of MODULE_RULES' eval'd text, so shell variables need only the
# ordinary single level of "$$" escaping. The module's fields are read
# from the modcache files by the recipes that call them.

# FETCH_SOURCE: fill dl/<module>/. $(1)=module.
# FORCE=1 re-downloads. A `file` source (a path inside this repo or on
# the host) has nothing to download.
define FETCH_SOURCE
	$(Q)mkdir -p "$(call mod_dldir,$(1))"
	$(Q)MOD_NAME="$(1)" DL="$(call mod_dldir,$(1))" FORCE="$(FORCE)" \
	SRC_URL="$$$$(cat $(call mod_cache,$(1))/SRC_URL)" \
	SRC_REF="$$$$(cat $(call mod_cache,$(1))/SRC_REF)" \
	sh -euc ' \
	  case "$$$$SRC_URL" in \
	    *.git|git://*|git@*) src_type=git ;; \
	    http://*|https://*)  src_type=http ;; \
	    *)                   src_type=file ;; \
	  esac; \
	  case "$$$$src_type" in \
	    git) \
	      repo="$$$$DL/git"; \
	      if [ "$$$$FORCE" = "1" ]; then rm -rf "$$$$repo"; fi; \
	      if [ ! -d "$$$$repo" ]; then git clone --quiet --bare "$$$$SRC_URL" "$$$$repo"; \
	      elif [ -n "$$$$SRC_REF" ] && ! git --git-dir="$$$$repo" rev-parse --verify --quiet "$$$$SRC_REF^{commit}" >/dev/null; then \
	        git --git-dir="$$$$repo" fetch --quiet --tags origin; \
	      fi; \
	      ;; \
	    http) \
	      archive="$$$$DL/$$$$(basename "$$$$SRC_URL")"; \
	      if [ -f "$$$$archive" ] && [ "$$$$FORCE" != "1" ]; then exit 0; fi; \
	      if command -v curl >/dev/null 2>&1; then curl -fsSL "$$$$SRC_URL" -o "$$$$archive.tmp"; \
	      else wget -q "$$$$SRC_URL" -O "$$$$archive.tmp"; fi; \
	      mv "$$$$archive.tmp" "$$$$archive"; \
	      ;; \
	    file) : ;; \
	  esac \
	'

endef

# EXTRACT_SOURCE: (re)create build/<module>/src from what FETCH_SOURCE
# left in dl/, then apply <module>/patches/*.patch in name order with
# `patch -p1`. $(1)=module.
define EXTRACT_SOURCE
	$(Q)MOD_NAME="$(1)" MOD_DIR="$(TOP)/$(1)" DL="$(call mod_dldir,$(1))" \
	SRC="$(call mod_srcdir,$(1))" \
	SRC_URL="$$$$(cat $(call mod_cache,$(1))/SRC_URL)" \
	SRC_REF="$$$$(cat $(call mod_cache,$(1))/SRC_REF)" \
	sh -euc ' \
	  rm -rf "$$$$SRC"; mkdir -p "$$$$SRC"; \
	  case "$$$$SRC_URL" in \
	    *.git|git://*|git@*) src_type=git ;; \
	    http://*|https://*)  src_type=http ;; \
	    *)                   src_type=file ;; \
	  esac; \
	  case "$$$$src_type" in \
	    git) \
	      git --git-dir="$$$$DL/git" archive "$$$${SRC_REF:-HEAD}" | tar -x -C "$$$$SRC"; \
	      ;; \
	    http) \
	      base=$$$$(basename "$$$$SRC_URL"); archive="$$$$DL/$$$$base"; \
	      case "$$$$base" in \
	        *.tar.gz|*.tgz)   tar -xzf "$$$$archive" -C "$$$$SRC" --strip-components=1 ;; \
	        *.tar.xz)         tar -xJf "$$$$archive" -C "$$$$SRC" --strip-components=1 ;; \
	        *.tar.bz2|*.tbz2) tar -xjf "$$$$archive" -C "$$$$SRC" --strip-components=1 ;; \
	        *.zip)            unzip -q "$$$$archive" -d "$$$$SRC" ;; \
	        *.gz)             gunzip -c "$$$$archive" > "$$$$SRC/$$$${base%.gz}"; chmod +x "$$$$SRC/$$$${base%.gz}" ;; \
	        *)                cp "$$$$archive" "$$$$SRC/" ;; \
	      esac; \
	      ;; \
	    file) \
	      case "$$$$SRC_URL" in \
	        file://*) p=$$$${SRC_URL#file://} ;; \
	        /*)       p=$$$$SRC_URL ;; \
	        *)        p=$$$$MOD_DIR/$$$$SRC_URL ;; \
	      esac; \
	      if [ ! -e "$$$$p" ]; then echo "ERROR: [$$$$MOD_NAME] SRC_URL resolved to $$$$p which does not exist" >&2; exit 1; fi; \
	      if [ -d "$$$$p" ]; then cp -a "$$$$p"/. "$$$$SRC"/; else cp -f "$$$$p" "$$$$SRC"/; fi; \
	      ;; \
	  esac; \
	  for patch in "$$$$MOD_DIR"/patches/*.patch; do \
	    [ -f "$$$$patch" ] || continue; \
	    echo "  [$$$$MOD_NAME] patch $$$${patch##*/}"; \
	    patch -p1 -s -d "$$$$SRC" < "$$$$patch"; \
	  done \
	'

endef

# The local path a `file` SRC_URL names, or nothing for http and git sources.
# A relative SRC_URL is relative to the module directory, as in EXTRACT_SOURCE.
# $(1)=module.
local_source_path = $(strip $(foreach s,$(call modfield,$(1),SRC_URL),\
  $(if $(filter http://% https://% git://% git@% %.git,$(s)),,\
    $(if $(filter file://%,$(s)),$(patsubst file://%,%,$(s)),\
      $(if $(filter /%,$(s)),$(s),$(TOP)/$(1)/$(s))))))

# Every input that changes what a module builds: its config.mak and config.env,
# its patches, and a `file` source (a directory means every file under it).
# They are prerequisites of the module's `download` stamp, so an edit reruns the
# whole chain (extract, configure, build, install). Without them the stamps
# never notice an edit: a changed supervisor.c did not reach the image until
# its stamps were removed by hand. Modules whose inputs did not change keep
# their stamps, so a rebuild is still incremental. rootfs/ is not an input here:
# it is overlaid on the image without being compiled.
# $(1)=module.
module_inputs = $(wildcard $(TOP)/$(1)/config.mak $(TOP)/$(1)/config.env \
  $(TOP)/$(1)/patches/*.patch) \
  $(foreach p,$(call local_source_path,$(1)),$(shell find $(p) -type f 2>/dev/null))

define MODULE_RULES

$(call mod_stampdir,$(1))/download: $(call module_inputs,$(1)) | $(call mod_stampdir,$(1))/.dir
	$(call step,$(1),download src=$(call modfield,$(1),SRC_URL))
	$(call FETCH_SOURCE,$(1))
	$(Q)touch $$@

$(call mod_stampdir,$(1))/extract: $(call mod_stampdir,$(1))/download
	$(call step,$(1),extract)
	$(call EXTRACT_SOURCE,$(1))
	$(Q)touch $$@

$(call mod_stampdir,$(1))/configure: $(call mod_stampdir,$(1))/extract | $(CC) $(CXX_WRAP)
	$(call step,$(1),configure)
	$(Q)MOD_NAME="$(1)" MOD_DIR="$(TOP)/$(1)" \
	MOD_SRC_DIR="$(call mod_srcdir,$(1))" \
	MOD_BUILDDIR="$(call mod_builddir,$(1))" MOD_INSTALLDIR="$(call mod_installdir,$(1))" MOD_INSTALL="$(call mod_installdir,$(1))" \
	CC="$(CC)" CXX="$(CXX_WRAP)" ARM_MARCH="$(ARM_MARCH)" STRIP="$(STRIP)" CROSS_COMPILE="$(CROSS_COMPILE)" ARCH="$(ARCH)" HOST_CC="$(HOST_CC)" \
	RECIPE_FILE="$(call mod_cache,$(1))/MOD_CONFIGURE" \
	DEFAULT_HOST="$(patsubst %-,%,$(CROSS_COMPILE))" \
	sh -euc ' \
	  cd "$$$$MOD_SRC_DIR"; \
	  if [ -s "$$$$RECIPE_FILE" ]; then \
	    . "$$$$RECIPE_FILE"; \
	  elif [ -x ./configure ]; then \
	    ./configure --host="$$$$DEFAULT_HOST" CC="$$$$CC" || true; \
	  fi \
	'
	$(Q)touch $$@

$(call mod_stampdir,$(1))/build: $(call mod_stampdir,$(1))/configure | $(CC) $(CXX_WRAP)
	$(call step,$(1),build)
	$(Q)mkdir -p $(call mod_builddir,$(1))
	$(Q)MOD_NAME="$(1)" MOD_DIR="$(TOP)/$(1)" \
	MOD_SRC_DIR="$(call mod_srcdir,$(1))" \
	MOD_BUILDDIR="$(call mod_builddir,$(1))" MOD_INSTALLDIR="$(call mod_installdir,$(1))" MOD_INSTALL="$(call mod_installdir,$(1))" \
	DL_DIR="$(DLCACHE_DIR)" TOP="$(TOP)" \
	CC="$(CC)" CXX="$(CXX_WRAP)" ARM_MARCH="$(ARM_MARCH)" STRIP="$(STRIP)" CROSS_COMPILE="$(CROSS_COMPILE)" ARCH="$(ARCH)" HOST_CC="$(HOST_CC)" \
	RECIPE_FILE="$(call mod_cache,$(1))/MOD_BUILD" \
	sh -euc ' \
	  cd "$$$$MOD_SRC_DIR"; \
	  if [ -s "$$$$RECIPE_FILE" ]; then . "$$$$RECIPE_FILE"; else make; fi \
	'
	$(Q)touch $$@

$(call mod_stampdir,$(1))/install: $(call mod_stampdir,$(1))/build | $(CC) $(CXX_WRAP)
	$(call step,$(1),install)
	$(Q)mkdir -p $(call mod_installdir,$(1))
	$(Q)MOD_NAME="$(1)" MOD_DIR="$(TOP)/$(1)" \
	MOD_SRC_DIR="$(call mod_srcdir,$(1))" \
	MOD_BUILDDIR="$(call mod_builddir,$(1))" MOD_INSTALLDIR="$(call mod_installdir,$(1))" MOD_INSTALL="$(call mod_installdir,$(1))" \
	CC="$(CC)" CXX="$(CXX_WRAP)" ARM_MARCH="$(ARM_MARCH)" STRIP="$(STRIP)" CROSS_COMPILE="$(CROSS_COMPILE)" ARCH="$(ARCH)" HOST_CC="$(HOST_CC)" \
	RECIPE_FILE="$(call mod_cache,$(1))/MOD_INSTALL" \
	sh -euc ' \
	  cd "$$$$MOD_SRC_DIR"; \
	  if [ -s "$$$$RECIPE_FILE" ]; then . "$$$$RECIPE_FILE"; else make DESTDIR="$$$$MOD_INSTALLDIR" install; fi \
	'
	$(Q)touch $$@

$(call mod_stampdir,$(1))/.dir: | $(CC) $(CXX_WRAP)
	$(Q)mkdir -p $(call mod_stampdir,$(1)) $(call mod_installdir,$(1))
	$(Q)touch $$@

.PHONY: $(1)
$(1): $(call modfield,$(1),MOD_DEPENDS) $(call mod_stampdir,$(1))/install

endef

$(foreach m,$(ALL_MODULES),$(eval $(call MODULE_RULES,$(m))))

# ---------------------------------------------------------------------------
# Top-level phony targets
# ---------------------------------------------------------------------------

.PHONY: help default config save all modules rootfs image clean distclean distclean-dl download lint list-modules deploy check-toolchain check-mksquashfs

.DEFAULT_GOAL := all

help:
	@echo "zteonu-fw build system"
	@echo
	@echo "Discovered modules: $(ALL_MODULES)"
	@echo
	@echo "Targets:"
	@echo "  make default        Copy config_default -> .config"
	@echo "  make config         Interactive Y/n per-module prompt -> .config"
	@echo "  make save           Copy .config -> config_default"
	@echo "  make download       Fetch source archives into dl/ (no extraction)"
	@echo "  make <module>       Build a single module (and its MOD_DEPENDS)"
	@echo "  make                Build modules, assemble output/<MODE>/rootfs, produce output/osgi-<MODE>.img (default goal)"
	@echo "  make modules        Build all enabled modules only"
	@echo "  make rootfs         Build modules and assemble output/rootfs (no image)"
	@echo "  make image          Pack the existing output/<MODE>/rootfs into output/osgi-<MODE>.img"
	@echo "  make clean          Remove build/, output/ (incl. output/rootfs; keeps dl/)"
	@echo "  make distclean      clean + remove .config (keeps dl/)"
	@echo "  make distclean-dl   Remove dl/ (the download cache)"
	@echo "  make lint           Run shellcheck on the authored shell scripts"
	@echo "  make list-modules   Print discovered + enabled module lists"
	@echo "  make deploy         Copy output/osgi-*.img to the device USB stick (tools/deploy.sh; not run on the device)"
	@echo
	@echo "Modes:  make MODE=arm64|arm|all   (default arm64; see 'Build mode' in build.mk)"
	@echo "        Current MODE=$(MODE): CROSS_COMPILE=$(CROSS_COMPILE) LINK_MODE=$(LINK_MODE)"
	@echo "        Image: $(IMAGE_FILE)"
	@echo "        make MODE=all builds both arm and arm64"
	@echo
	@echo "Verbosity: make V=1 <target>   (full recipe echo, default V=0 is quiet)"

list-modules:
	@echo "All modules:     $(ALL_MODULES)"
	@echo "Enabled modules: $(ENABLED_MODULES)"

default:
	$(Q)test -f $(DEFAULT_CONFIG) || { echo "ERROR: $(DEFAULT_CONFIG) not found" >&2; exit 1; }
	$(Q)cp $(DEFAULT_CONFIG) $(CONFIG_FILE)
	@echo "Seeded .config from config_default."

# Interactive configuration. Implemented inline (no helper script) using
# a POSIX shell one-liner driven entirely from Make variables.
config:
	$(Q)set -eu; \
	tmp=$$(mktemp); \
	trap 'rm -f "$$tmp"' EXIT INT TERM; \
	{ echo "# Generated by 'make config' on $$(date -Iseconds 2>/dev/null || date)"; echo; } > "$$tmp"; \
	for m in $(ALL_MODULES); do \
	  cur=n; \
	  if [ -f "$(CONFIG_FILE)" ] && grep -q "^CONFIG_$$m=y$$" "$(CONFIG_FILE)" 2>/dev/null; then cur=y; \
	  elif [ -f "$(DEFAULT_CONFIG)" ] && grep -q "^CONFIG_$$m=y$$" "$(DEFAULT_CONFIG)" 2>/dev/null; then cur=y; fi; \
	  if [ "$$cur" = "y" ]; then pr="Y/n"; else pr="y/N"; fi; \
	  printf "Enable module '%s'? [%s] " "$$m" "$$pr"; \
	  read -r ans || { echo; echo "ERROR: input closed before all modules configured" >&2; exit 1; }; \
	  case "$$ans" in \
	    y|Y|yes|YES) val=y ;; \
	    n|N|no|NO)   val=n ;; \
	    "")          val=$$cur ;; \
	    *) echo "  (unrecognized, keeping '$$cur')"; val=$$cur ;; \
	  esac; \
	  echo "CONFIG_$$m=$$val" >> "$$tmp"; \
	done; \
	mv "$$tmp" "$(CONFIG_FILE)"; \
	echo "Wrote $(CONFIG_FILE)."

save:
	$(Q)test -f $(CONFIG_FILE) || { echo "ERROR: no .config to save; run 'make default' or 'make config' first" >&2; exit 1; }
	$(Q)cp $(CONFIG_FILE) $(DEFAULT_CONFIG)
	@echo "Saved .config to config_default."

# tools/preflight.sh lists the missing host tools for MODE and the install
# command for them. A pass leaves the stamp, so the check does not run again
# until `make clean`.
$(PREFLIGHT_STAMP):
	$(Q)mkdir -p $(BUILD_DIR)
	$(Q)FLOAT_ABI=$(FLOAT_ABI) sh $(TOP)/tools/preflight.sh $(MODE)
	$(Q)touch $@

check-toolchain: $(PREFLIGHT_STAMP)

# The compiler wrapper modules use as $CC (see LINK_FLAGS above).
$(CC): $(TOP)/Makefile | $(PREFLIGHT_STAMP)
	$(Q)mkdir -p $(dir $@)
	$(Q)printf '%s\n' '#!/bin/sh' 'exec $(CC_CROSS) $(TARGET_FLAGS) "$$@" $(LINK_FLAGS)' > $@
	$(Q)chmod 0755 $@

# The C++ counterpart of $(CC) (see LINK_FLAGS above), for modules that link C++
# and must get the same RUNPATH and dynamic loader.
$(CXX_WRAP): $(TOP)/Makefile | $(PREFLIGHT_STAMP)
	$(Q)mkdir -p $(dir $@)
	$(Q)printf '%s\n' '#!/bin/sh' 'exec $(CROSS_COMPILE)g++ $(TARGET_FLAGS) "$$@" $(LINK_FLAGS)' > $@
	$(Q)chmod 0755 $@

check-mksquashfs:
	$(Q)command -v mksquashfs >/dev/null 2>&1 || { \
	  echo "ERROR: 'mksquashfs' not found. Install with: sudo apt-get install -y squashfs-tools" >&2; \
	  exit 1; \
	}

# The default goal: build the modules, assemble output/rootfs, pack the image.
# `modules` stops after the per-module builds, `rootfs` after the assembly, and
# `image` packs an existing output/rootfs without building or assembling anything.
all: check-mksquashfs rootfs
	$(call PACK_IMAGE)
rootfs: $(ROOTFS_DIR)/.assembled
modules: check-toolchain $(ENABLED_MODULES)
	@echo "All enabled modules built: $(ENABLED_MODULES)"

# Fetch source archives for all enabled modules into dl/ without
# extracting or building anything (extraction is the separate `extract`
# step, into build/<module>/src). Useful to pre-warm dl/ (e.g. before
# going offline) or to force a re-fetch via `make download FORCE=1`.
download: $(foreach m,$(ENABLED_MODULES),$(call mod_stampdir,$(m))/download)
	@echo "Downloaded sources for: $(ENABLED_MODULES)"

# ---------------------------------------------------------------------------
# rootfs assembly + image packaging
# ---------------------------------------------------------------------------
#
# Rootfs assembly is itself expressed as Make recipes (no external script):
#   1. wipe rootfs/
#   2. copy the top-level rootfs/ overlay verbatim (lowest priority -
#      a project-wide base layer, e.g. shared /etc files that are not
#      specific to any one module)
#   3. for each enabled module: copy its staged install/ tree verbatim
#      (overwrites same-named files from step 2)
#   4. for each enabled module: copy its <module>/rootfs/ overlay
#      verbatim (overwrites same-named files from steps 2-3, so a
#      module's own hand overlay always wins over its own install/
#      output and over the top-level base layer)
#   5. strip all ELF binaries and drop build-only cruft (static libs,
#      headers, man pages, pkg-config files) that have no business in
#      a device image - see PRUNE_ROOTFS below
#   5b. for every xxx.example in the rootfs: delete it if the file xxx exists,
#      otherwise leave it as it is
#   6. remove group/other write permission from everything (see below)
#   7. enforce /bin/java mode 4755, and root/.ssh mode 0700 with its files 0600
#
# Services are not generated: each is a hand-written script that the
# owning module ships as <module>/rootfs/etc/init.d/<service>. In the image
# that is etc_ro/init.d (the rename below). On the device the same scripts are
# seen at /usr/java/etc/init.d, the merged view of etc, which is what the
# supervisor reads.
#
# Step 6 matters at run time. The supervisor refuses to run a script, or to
# start at all, when the script or the directory holding it is writable by
# group or other. Files from the source tree carry the build user's umask
# (often 002, i.e. group-writable) into the image, so they are normalised
# here instead of relying on every contributor's umask.

$(ROOTFS_DIR)/.assembled: modules
	$(call step,rootfs,wipe $(ROOTFS_DIR))
	$(Q)rm -rf $(ROOTFS_DIR)
	$(Q)mkdir -p $(ROOTFS_DIR)
	$(call OVERLAY_TOP_ROOTFS)
	$(foreach m,$(ENABLED_MODULES),$(call OVERLAY_INSTALL,$(m)))
	$(foreach m,$(ENABLED_MODULES),$(call OVERLAY_ROOTFS,$(m)))
	$(call ENABLE_SERVICES)
	$(call BUNDLE_LIBS)
	$(call PRUNE_ROOTFS)
	$(Q)$(QUIET_ECHO) "  [rootfs] *.example: deleted where the matching xxx exists, else kept"
	$(Q)find $(ROOTFS_DIR) -type f -name '*.example' -exec sh -c 'for ex; do base=$${ex%.example}; if [ -f "$$base" ]; then rm -f "$$ex"; fi; done' sh {} +
	$(Q)$(QUIET_ECHO) "  [rootfs] drop group/other write permission"
	$(Q)chmod -R go-w $(ROOTFS_DIR)
	$(Q)if [ -d $(ROOTFS_DIR)/root/.ssh ]; then \
	  chmod 0700 $(ROOTFS_DIR)/root $(ROOTFS_DIR)/root/.ssh; \
	  find $(ROOTFS_DIR)/root/.ssh -type f -exec chmod 0600 {} +; \
	  chown -R root:root $(ROOTFS_DIR)/root 2>/dev/null || true; \
	  echo "  [rootfs] root/.ssh -> mode 0700, keys 0600 (owner root:root)"; \
	fi
	$(Q)if [ -f $(ROOTFS_DIR)/bin/java ]; then \
	  chmod 4755 $(ROOTFS_DIR)/bin/java; \
	  chown root:root $(ROOTFS_DIR)/bin/java 2>/dev/null || true; \
	  echo "  [rootfs] /bin/java -> mode 4755 (setuid root)"; \
	else \
	  echo "WARNING: $(ROOTFS_DIR)/bin/java not found; image will lack the setuid wrapper" >&2; \
	fi
	$(Q)$(QUIET_ECHO) "  [rootfs] etc -> etc_ro; etc is an empty mount point (rcS binds /userconfig/etc on it)"
	$(Q)test -d $(ROOTFS_DIR)/etc || { echo "ERROR: $(ROOTFS_DIR)/etc is missing" >&2; exit 1; }
	$(Q)mv $(ROOTFS_DIR)/etc $(ROOTFS_DIR)/etc_ro
	$(Q)mkdir -m 0755 $(ROOTFS_DIR)/etc
	$(Q)FLOAT_ABI=$(FLOAT_ABI) sh $(TOP)/tools/check-image.sh $(MODE) $(ROOTFS_DIR)
	$(Q)touch $@

# Replace @KEY@ with KEY's value for every config.env key, in each text
# file that was just copied from an overlay directory ($$ov, set by the
# caller). $(1) is the scope whose values apply: a module name (that
# module's effective values, including its own config.env overrides) or
# _global (the top-level defaults, for the top-level rootfs/). Only keys
# defined in a config.env are touched; any other @text@ is left alone.
# `grep -I` skips binary files, so a shipped binary is never rewritten,
# and sed -i keeps each file's mode (run/finish stay executable).
define SUBST_ENV
(cd "$$ov" && find . -type f -print) | while read -r f; do \
	  dest="$(ROOTFS_DIR)/$$f"; \
	  if grep -qI -e '@[A-Za-z_][A-Za-z0-9_]*@' "$$dest" 2>/dev/null; then \
	    sed -i $(foreach k,$(ENV_KEYS),-e 's|@$(k)@|$(ENVV.$(1).$(k))|g') "$$dest"; \
	  fi; \
	done;
endef

# Project-wide base layer. $(TOP)/rootfs/ (note: NOT $(ROOTFS_DIR), the
# generated output/rootfs/ this whole assembly process builds up) is a
# source-tree directory next to the Makefile, for content that is not
# specific to any single module (e.g. shared /etc defaults). It is
# copied first, before any module's install/ or rootfs/ overlay, so
# every module can freely override a file this layer provides.
define OVERLAY_TOP_ROOTFS
	$(Q)ov=$(TOP)/rootfs; \
	if [ -d "$$ov" ] && [ -n "$$(ls -A "$$ov" 2>/dev/null)" ]; then \
	  $(call step_inline,rootfs,overlay top-level rootfs/) \
	  cp -a "$$ov/." $(ROOTFS_DIR)/; \
	  rm -f $(ROOTFS_DIR)/.gitkeep; \
	  $(call SUBST_ENV,_global) \
	fi

endef

define OVERLAY_INSTALL
	$(Q)inst=$(call mod_installdir,$(1)); \
	if [ -d "$$inst" ] && [ -n "$$(ls -A "$$inst" 2>/dev/null)" ]; then \
	  $(call step_inline,rootfs,overlay install $(1)) \
	  cp -a "$$inst/." $(ROOTFS_DIR)/; \
	fi

endef

define OVERLAY_ROOTFS
	$(Q)ov=$(TOP)/$(1)/rootfs; \
	if [ -d "$$ov" ] && [ -n "$$(ls -A "$$ov" 2>/dev/null)" ]; then \
	  $(call step_inline,rootfs,overlay rootfs/ $(1)) \
	  cp -a "$$ov/." $(ROOTFS_DIR)/; \
	  $(call SUBST_ENV,$(1)) \
	fi

endef

# Enable the services the image ships. For each script in etc/init.d, the
# supervisor reads its `# supervisor:Start=N` and `# supervisor:Stop=N` headers
# and this creates the links that `systemctl enable` would create:
# S<NN><name> and K<NN><name>, in etc/rc.d. They are made before the rename to
# etc_ro (see .assembled), so they end up in the image's etc_ro/rc.d.
# The target is relative to the link's own directory: "../init.d/<name>" is
# init.d/<name> next to rc.d, i.e. etc_ro/init.d/<name> in the image, and
# etc/init.d/<name> in the merged view on the device (the lower layer's init.d
# shows through the overlay). `systemctl disable` on the device removes the
# entry in the writable layer, and the image's entry is hidden by a whiteout.
define ENABLE_SERVICES
	$(Q)$(QUIET_ECHO) "  [rootfs] enable the built-in services (S/K links in etc/rc.d)"
	$(Q)rcd=$(ROOTFS_DIR)/etc/rc.d; mkdir -p "$$rcd"; \
	dir=$(ROOTFS_DIR)/etc/init.d; \
	if [ -d "$$dir" ]; then \
	  for svc in "$$dir"/*; do \
	    [ -f "$$svc" ] || continue; \
	    name=$$(basename "$$svc"); \
	    start=$$(sed -n 's/^# supervisor:Start=\([0-9][0-9]*\)[[:space:]]*$$/\1/p' "$$svc" | head -n 1); \
	    stop=$$(sed -n 's/^# supervisor:Stop=\([0-9][0-9]*\)[[:space:]]*$$/\1/p' "$$svc" | head -n 1); \
	    if [ -z "$$start" ] || [ -z "$$stop" ]; then \
	      echo "ERROR: $$name has no Start or Stop header; a built-in service needs both" >&2; exit 1; \
	    fi; \
	    s=$$(awk -v n="$$start" 'BEGIN { printf "%02d", n }'); \
	    k=$$(awk -v n="$$stop" 'BEGIN { printf "%02d", n }'); \
	    ln -sfn "../init.d/$$name" "$$rcd/S$$s$$name"; \
	    ln -sfn "../init.d/$$name" "$$rcd/K$$k$$name"; \
	    echo "  [rootfs] $$name: S$$s, K$$k"; \
	  done; \
	fi

endef

# Bundle mode only: copy the C library, its loader and the NSS modules from the
# cross sysroot into the image (lib/ of the rootfs is /usr/java/lib on the
# device). Runs before PRUNE_ROOTFS, so the copied libraries are stripped too.
define BUNDLE_LIBS
	$(Q)if [ "$(LINK_MODE)" = bundle ]; then \
	  $(call step_inline,rootfs,bundle glibc and $(LOADER) from $(CROSS_COMPILE)sysroot) \
	  sh $(TOP)/tools/bundle-libs.sh "$(CROSS_COMPILE)" "$(ROOTFS_DIR)" "$(LOADER)"; \
	fi

endef

# Strip every ELF (binary or .so) and drop categories of files that are
# only useful on a build host, never on the device: static libraries
# (.a), C/C++ headers, pkg-config metadata, CMake package files, and
# man/info documentation. This runs once, after all per-module
# install/ and rootfs/ overlays have been merged, so it applies
# uniformly regardless of which upstream build system a module uses.
define PRUNE_ROOTFS
	$(Q)$(QUIET_ECHO) "  [rootfs] strip ELF files"
	$(Q)find $(ROOTFS_DIR) -type f \( -perm -u+x -o -name '*.so*' \) -print0 2>/dev/null \
	  | xargs -0 -r $(STRIP) --strip-unneeded 2>/dev/null || true
	$(Q)$(QUIET_ECHO) "  [rootfs] prune headers/static-libs/docs/pkgconfig"
	$(Q)find $(ROOTFS_DIR) -type d \( \
	        -name include -o -name man -o -name 'man[1-9]' -o \
	        -name pkgconfig -o -name cmake -o -name doc -o -name docs \
	      \) -prune -exec rm -rf {} + 2>/dev/null || true
	$(Q)find $(ROOTFS_DIR) -type f \( -name '*.a' -o -name '*.h' -o -name '*.hpp' \) \
	      -delete 2>/dev/null || true
	$(Q)find $(ROOTFS_DIR) -depth -type d -empty -delete 2>/dev/null || true

endef

# Pack output/rootfs into the image. It only looks at output/rootfs: the
# .assembled stamp inside it says that an assembly ran to completion, so a
# rootfs that was never built, or whose assembly failed, is refused.
define PACK_IMAGE
	$(Q)test -f $(ROOTFS_DIR)/.assembled || { echo "ERROR: $(ROOTFS_DIR) is not assembled; run 'make rootfs' (or plain 'make') first" >&2; exit 1; }
	$(Q)mkdir -p $(OUTPUT_DIR)
	$(Q)rm -f $(IMAGE_FILE)
	$(Q)mksquashfs $(ROOTFS_DIR) $(IMAGE_FILE) $(SQUASHFS_OPTS) $(if $(filter 0,$(V)),>/dev/null)
	$(Q)ln -sfn $(notdir $(IMAGE_FILE)) $(TOP)/output/osgi.img
	@echo "Image written to $(IMAGE_FILE) (also output/osgi.img)"
	@ls -lh $(IMAGE_FILE)
endef
image: check-mksquashfs
	$(call PACK_IMAGE)

# ---------------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------------
#
# dl/ (download cache) is intentionally NEVER removed by clean or
# distclean, so repeated builds - even a full distclean - never re-fetch
# sources from the network. Use the separate `distclean-dl` target (or
# `rm -rf dl/` by hand) if you explicitly want to wipe the download cache.

clean:
	rm -rf $(TOP)/build $(TOP)/output

distclean: clean
	rm -f $(CONFIG_FILE)

distclean-dl:
	rm -rf $(DLCACHE_DIR)

# ---------------------------------------------------------------------------
# Lint
# ---------------------------------------------------------------------------

lint:
	$(Q)command -v shellcheck >/dev/null 2>&1 || { echo "ERROR: shellcheck not installed (sudo apt-get install -y shellcheck)" >&2; exit 1; }
	$(Q)status=0; \
	for f in $$(find $(TOP) -maxdepth 6 \( -path '*/rootfs/etc/init.d/*' -o -path '*/rootfs/etc/firstboot/*' -o -path '$(TOP)/rootfs/etc/rcS' \) -type f 2>/dev/null); do \
	  echo "shellcheck $$f"; \
	  shellcheck -s sh "$$f" || status=1; \
	done; \
	exit $$status

# ---------------------------------------------------------------------------
# Deploy
# ---------------------------------------------------------------------------
#
# Copies the images built so far to the device's USB stick (tools/deploy.sh).
# The images are not run on the device.
deploy:
	$(Q)imgs='$(wildcard $(TOP)/output/osgi-*.img)'; \
	[ -n "$$imgs" ] || { echo "ERROR: no output/osgi-*.img; build first (make MODE=all)" >&2; exit 1; }; \
	sh $(TOP)/tools/deploy.sh $$imgs
