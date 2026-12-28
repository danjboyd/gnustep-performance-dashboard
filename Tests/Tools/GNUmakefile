# Test tools, built on demand (make -C Tests/Tools), not by the top-level
# build and not installed.
include $(GNUSTEP_MAKEFILES)/common.make

TOOL_NAME = trace-result-hash
trace-result-hash_OBJC_FILES = trace-result-hash.m GSPResultHash.m

ADDITIONAL_OBJCFLAGS += -fobjc-arc -Wall
ADDITIONAL_INCLUDE_DIRS += -I../../Runtime/include -I../..
ADDITIONAL_LIB_DIRS += -L../../GSPerformance/obj
ADDITIONAL_TOOL_LIBS += -lGSPerformance
ifeq (,$(findstring mingw,$(GNUSTEP_HOST_OS))$(findstring windows,$(GNUSTEP_HOST_OS)))
ADDITIONAL_LDFLAGS += -Wl,-rpath,'$$ORIGIN/../../../GSPerformance/obj'
endif

include $(GNUSTEP_MAKEFILES)/tool.make
