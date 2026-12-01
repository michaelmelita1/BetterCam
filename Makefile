# Two packages from one source:
#   make package              -> BetterCam64  (iPhone 6s to X, A9-A11, arm64)
#   make package VARIANT=64e  -> BetterCam64e (iPhone XS / XR and up, A12+, arm64e; needs Xcode's / the PC toolchain's arm64e compiler)
# Rootless by default. For rootful jailbreaks: add ROOTFUL=1
ifneq ($(ROOTFUL),1)
THEOS_PACKAGE_SCHEME = rootless
endif

VARIANT ?= 64
FINALPACKAGE ?= 1
TARGET = iphone:clang:latest:15.0
INSTALL_TARGET_PROCESSES = Camera Preferences mediaserverd

ifeq ($(VARIANT),64e)
BC_NAME = BetterCam64e
BC_ID = com.michaelmelita1.bettercam64e
BC_OTHER = com.michaelmelita1.bettercam64
BC_CPU = cy+cpu.arm64e
BC_DESC = iPhone 11 / newer camera features for the iPhone XS / XR and up (A12 and later)
ARCHS = arm64e
else
BC_NAME = BetterCam64
BC_ID = com.michaelmelita1.bettercam64
BC_OTHER = com.michaelmelita1.bettercam64e
BC_CPU = cy+cpu.arm64
BC_DESC = iPhone 11 Camera app and features for the iPhone 6s to X (A9 to A11)
ARCHS = arm64
endif

# Package control file and Settings pane for this variant (generated; edit templates/ instead).
_BC_SED = sed -e 's/@ID@/$(BC_ID)/g' -e 's/@NAME@/$(BC_NAME)/g' -e 's/@OTHER@/$(BC_OTHER)/g' -e 's/@CPU@/$(BC_CPU)/g' -e 's|@DESC@|$(BC_DESC)|g'
$(shell $(_BC_SED) templates/control.in > control)
# Settings pane: only BetterCam64 has a setting (the iPhone 8 / 8 Plus / X shutter fix); BetterCam64e ships none.
ifeq ($(VARIANT),64e)
$(shell rm -f layout/Library/PreferenceLoader/Preferences/BetterCam.plist)
else
$(shell mkdir -p layout/Library/PreferenceLoader/Preferences && $(_BC_SED) templates/prefs.plist.in > layout/Library/PreferenceLoader/Preferences/BetterCam.plist)
endif

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = $(BC_NAME)
$(BC_NAME)_FILES = Tweak.x
$(BC_NAME)_CFLAGS = -fobjc-arc
$(BC_NAME)_FRAMEWORKS = CoreMedia AVFoundation CoreGraphics
ifeq ($(VARIANT),64e)
# The Night mode experiment is part of every BetterCam64e build while everything is in testing.
$(BC_NAME)_CFLAGS += -DBC64E -DEXP_NIGHTMODE
endif
ifneq ($(DIAG),)
$(BC_NAME)_CFLAGS += $(foreach d,$(DIAG),-D$(d))
endif
ifneq ($(EXP),)
$(BC_NAME)_CFLAGS += $(foreach e,$(filter-out $(if $(filter 64e,$(VARIANT)),NIGHTMODE),$(EXP)),-DEXP_$(e))
endif

include $(THEOS_MAKE_PATH)/tweak.mk
