include $(GNUSTEP_MAKEFILES)/common.make

GNUSTEP_CONFIG ?= $(firstword $(wildcard $(GNUSTEP_SYSTEM_TOOLS)/gnustep-config) $(shell command -v gnustep-config))
ifeq ($(strip $(GNUSTEP_CONFIG)),)
$(error gnustep-config not found; set GNUSTEP_CONFIG to the SDK config tool)
endif

APP_NAME = PerformanceDashboard
PerformanceDashboard_OBJC_FILES = \
  main.m \
  PDAppController.m \
  PDWelcomeModel.m \
  PDWelcomeProcessProvider.m \
  PDWelcomeArguments.m \
  PDTraceWindowController.m \
  PDTimelineView.m \
  PDTrackRenderer.m \
  PDDetailController.m \
  PDInspectorView.m \
  PDSourceWindowController.m \
  PDInvestigationWindowController.m \
  PDRecordPanel.m \
  PDTheme.m

WINDOWS = $(findstring mingw,$(GNUSTEP_HOST_OS))$(findstring windows,$(GNUSTEP_HOST_OS))

PerformanceDashboard_RESOURCE_FILES = Resources/PerformanceDashboard.png
ifneq (,$(WINDOWS))
PerformanceDashboard_RESOURCE_FILES += ../Runtime/obj/gsperf-agent.dll
else
PerformanceDashboard_RESOURCE_FILES += \
  ../Runtime/obj/libgsperf-agent.so \
  ../Runtime/obj/libgsperf-display.so \
  ../Runtime/obj/gsp-launch \
  ../Tools/gstrace-helper/gstrace-helper \
  ../Tools/gstrace-helper/org.gnustep.performancedashboard.policy
endif

PerformanceDashboard_MAIN_MODEL_FILE =
PerformanceDashboard_APPLICATION_ICON = PerformanceDashboard.png

# -fobjc-arc-exceptions: the Dashboard recovers from an out-of-memory
# NSMallocException, so frames it unwinds through must release their locals.
ADDITIONAL_OBJCFLAGS += -fobjc-arc -fobjc-arc-exceptions -Wall -Wno-deprecated-declarations -Wno-protocol
# main.m keeps a real NSAutoreleasePool at the bottom (see the comment there).
main.m_FILE_FILTER_OUT_FLAGS = -fobjc-arc -fobjc-arc-exceptions
ADDITIONAL_INCLUDE_DIRS += -I../Runtime/include -I..
ADDITIONAL_LIB_DIRS += -L../GSPerformance/obj -L../Runtime/obj
ADDITIONAL_GUI_LIBS += -lGSPerformance
PD_SOURCE_PREFIX_MAPS = -ffile-prefix-map=$(abspath $(CURDIR)/..)=/PerformanceDashboard
ADDITIONAL_OBJCFLAGS += $(PD_SOURCE_PREFIX_MAPS)

ifeq (,$(WINDOWS))
# Trellis is built separately with ARC; main.m keeps its existing MRC pool.
TRELLIS_ROOT ?= $(CURDIR)/../out/gnustep-trellis
PD_SOURCE_PREFIX_MAPS += -ffile-prefix-map=$(abspath $(TRELLIS_ROOT))=/gnustep-trellis
PerformanceDashboard_OBJC_FILES += PDWelcomeWindowController.m
PerformanceDashboard_RESOURCE_FILES += Resources/WelcomeWindow.trellis
ADDITIONAL_INCLUDE_DIRS += -I$(TRELLIS_ROOT)/Source/Engine -I$(TRELLIS_ROOT)/Source/View
ADDITIONAL_LIB_DIRS += -L$(TRELLIS_ROOT)/obj
ADDITIONAL_GUI_LIBS += -lTrellis -lTrellisEngine
endif

# Use PD_ENABLE_SIGNPOSTS=0 for builds without the optional API library.
PD_ENABLE_SIGNPOSTS ?= 1
ifeq ($(PD_ENABLE_SIGNPOSTS),1)
ADDITIONAL_OBJCFLAGS += -DPD_ENABLE_SIGNPOSTS=1
ADDITIONAL_GUI_LIBS += -lgsperf
endif

# The packaged updater (third_party/gnustep-packager-updater/VENDORED.md):
# GPUpdaterCore and GPUpdaterUI linked in, gp-update-helper in the bundle.
UPDATER_ROOT = $(CURDIR)/../third_party/gnustep-packager-updater/objc
UPDATER_CORE_DIR = $(UPDATER_ROOT)/GPUpdaterCore
UPDATER_UI_DIR = $(UPDATER_ROOT)/GPUpdaterUI
UPDATER_HELPER_DIR = $(UPDATER_ROOT)/gp-update-helper
ADDITIONAL_INCLUDE_DIRS += -I$(UPDATER_CORE_DIR)/Headers -I$(UPDATER_UI_DIR)/Headers
ADDITIONAL_LIB_DIRS += -L$(UPDATER_UI_DIR) -L$(UPDATER_CORE_DIR)
ADDITIONAL_GUI_LIBS += -lGPUpdaterUI -lGPUpdaterCore
ifneq (,$(WINDOWS))
# feeds and packages through WinHTTP; URLs opened with ShellExecuteW
ADDITIONAL_GUI_LIBS += -lwinhttp -lshell32
endif
ifeq (,$(WINDOWS))
# the build tree, and the packaged layout (app/ next to runtime/lib)
# A generated build-tree library directory follows any supplied checkout
# without encoding its absolute location in the app's linker build ID.
ADDITIONAL_LDFLAGS += -Wl,-rpath,'$$ORIGIN/../../out/trellis-runtime:$$ORIGIN/../../GSPerformance/obj:$$ORIGIN/../../Runtime/obj:$$ORIGIN/../../runtime/lib'
endif

include $(GNUSTEP_MAKEFILES)/application.make

ifeq (,$(WINDOWS))
.PHONY: trellis
before-all:: trellis
trellis:
	@test -f "$(TRELLIS_ROOT)/GNUmakefile" || { echo "Set TRELLIS_ROOT to the pinned Trellis source checkout" >&2; exit 1; }
	@$(MAKE) -C "$(TRELLIS_ROOT)" hot_reload=no \
	  libTrellisEngine_LIBRARIES_DEPEND_UPON="-ldispatch $(FND_LIBS) $(OBJC_LIBS)" \
	  libTrellis_LIBRARIES_DEPEND_UPON="-lTrellisEngine -ldispatch $(GUI_LIBS) $(FND_LIBS) $(OBJC_LIBS)"
	@mkdir -p "$(CURDIR)/../out/trellis-runtime"
	@for lib in libTrellis.so.0 libTrellisEngine.so.0; do \
	  ln -sfn "$(abspath $(TRELLIS_ROOT))/obj/$$lib" "$(CURDIR)/../out/trellis-runtime/$$lib"; \
	done
endif

.PHONY: updater
before-all:: updater
updater:
	@$(MAKE) -C "$(UPDATER_CORE_DIR)" GNUSTEP_CONFIG="$(GNUSTEP_CONFIG)" GP_EXTRA_OBJCFLAGS="$(PD_SOURCE_PREFIX_MAPS)"
	@$(MAKE) -C "$(UPDATER_UI_DIR)" GNUSTEP_CONFIG="$(GNUSTEP_CONFIG)" GP_EXTRA_OBJCFLAGS="$(PD_SOURCE_PREFIX_MAPS)"
	@$(MAKE) -C "$(UPDATER_HELPER_DIR)" GNUSTEP_CONFIG="$(GNUSTEP_CONFIG)" GP_EXTRA_OBJCFLAGS="$(PD_SOURCE_PREFIX_MAPS)"

# GPStandardUpdaterController looks for the helper beside the executable.
after-all::
	python3 ../scripts/app-version.py stamp --bundle PerformanceDashboard.app
ifneq (,$(WINDOWS))
ifeq ($(PD_ENABLE_SIGNPOSTS),1)
	cp ../Runtime/obj/gsperf.dll PerformanceDashboard.app/
endif
endif
	@if [ -x "$(UPDATER_HELPER_DIR)/gp-update-helper.exe" ]; then \
	  cp "$(UPDATER_HELPER_DIR)/gp-update-helper.exe" PerformanceDashboard.app/; \
	else \
	  cp "$(UPDATER_HELPER_DIR)/gp-update-helper" PerformanceDashboard.app/; \
	fi

after-clean::
	@$(MAKE) -C "$(UPDATER_CORE_DIR)" GNUSTEP_CONFIG="$(GNUSTEP_CONFIG)" clean
	@$(MAKE) -C "$(UPDATER_UI_DIR)" GNUSTEP_CONFIG="$(GNUSTEP_CONFIG)" clean
	@$(MAKE) -C "$(UPDATER_HELPER_DIR)" GNUSTEP_CONFIG="$(GNUSTEP_CONFIG)" clean
