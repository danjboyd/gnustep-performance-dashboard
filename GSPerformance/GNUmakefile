include $(GNUSTEP_MAKEFILES)/common.make
include ../scripts/package-version.make

ADDITIONAL_OBJCFLAGS += $(PD_PRODUCT_VERSION_CPPFLAGS)

LIBRARY_NAME = libGSPerformance
VERSION = 0.1.5

libGSPerformance_OBJC_FILES = \
  GSPTrace.m \
  GSPStackTable.m \
  GSPSymbolicator.m \
  GSPSourceResolver.m \
  GSPCallTree.m \
  GSPAnalysis.m \
  GSPDisplayAnalysis.m \
  GSPSignpostRollup.m \
  GSPInstruments.m \
  GSPRecorder.m \
  GSPChildTask.m \
  GSPExporter.m \
  GSPComparison.m \
  GSPRunSet.m \
  GSPSelectorNames.m \
  GSPFileMap.m \
  GSPSyscallNames.m

libGSPerformance_HEADER_FILES = \
  GSPerformance.h \
  GSPTrace.h \
  GSPStackTable.h \
  GSPSymbolicator.h \
  GSPCallTree.h \
  GSPAnalysis.h \
  GSPInstruments.h \
  GSPRecorder.h \
  GSPExporter.h \
  GSPComparison.h \
  GSPRunSet.h \
  GSPSelectorNames.h \
  GSPSyscallNames.h

libGSPerformance_HEADER_FILES_INSTALL_DIR = GSPerformance

# -fobjc-arc-exceptions: an out-of-memory NSMallocException is caught and
# recovered from, so each frame it unwinds through must release its strong
# locals; without it ARC leaks them on every throw.
ADDITIONAL_OBJCFLAGS += -fobjc-arc -fobjc-arc-exceptions -Wall -Wno-unused-function
ADDITIONAL_INCLUDE_DIRS += -I../Runtime/include -I..
libGSPerformance_LIBRARIES_DEPEND_UPON += -lgnustep-base -lobjc
ifeq (,$(findstring mingw,$(GNUSTEP_HOST_OS))$(findstring windows,$(GNUSTEP_HOST_OS)))
libGSPerformance_LIBRARIES_DEPEND_UPON += -ldl
endif

include $(GNUSTEP_MAKEFILES)/library.make
