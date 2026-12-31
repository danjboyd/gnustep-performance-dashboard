include $(GNUSTEP_MAKEFILES)/common.make
include ../../scripts/package-version.make

ADDITIONAL_OBJCFLAGS += $(PD_PRODUCT_VERSION_CPPFLAGS)

TOOL_NAME = gstrace
gstrace_OBJC_FILES = main.m GSPExportOutput.m

# -fobjc-arc-exceptions: main catches an out-of-memory NSMallocException.
ADDITIONAL_OBJCFLAGS += -fobjc-arc -fobjc-arc-exceptions -Wall
ADDITIONAL_INCLUDE_DIRS += -I../../Runtime/include -I../..
ADDITIONAL_LIB_DIRS += -L../../GSPerformance/obj
ADDITIONAL_TOOL_LIBS += -lGSPerformance
ifeq (,$(findstring mingw,$(GNUSTEP_HOST_OS))$(findstring windows,$(GNUSTEP_HOST_OS)))
ADDITIONAL_LDFLAGS += -Wl,-rpath,'$$ORIGIN/../../../GSPerformance/obj'
endif

include $(GNUSTEP_MAKEFILES)/tool.make
