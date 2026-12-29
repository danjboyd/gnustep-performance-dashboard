# Runtime/GNUmakefile - builds the C runtime libraries.
#
#   libgsperf-agent.so  recording agent, injected with LD_PRELOAD
#   libgsperf.so        signpost / os_log API linked by applications
#
# Both are plain C and depend only on libc (libunwind is loaded with dlopen
# when present).  They deliberately do not use gnustep-make: the agent is
# injected into arbitrary processes and must not link GNUstep or libobjc.

CC ?= cc
OBJDIR = obj
PREFIX ?= $(shell gnustep-config --variable=GNUSTEP_LOCAL_LIBRARIES 2>/dev/null || echo /usr/local/lib)
HEADER_PREFIX ?= $(shell gnustep-config --variable=GNUSTEP_LOCAL_HEADERS 2>/dev/null || echo /usr/local/include)

CFLAGS ?= -O2 -g
ALL_CFLAGS = $(CFLAGS) -std=gnu11 -fPIC -fvisibility=hidden \
  -fno-omit-frame-pointer -fexceptions -Wall -Wextra -Wno-unused-parameter \
  -D_GNU_SOURCE -Iinclude

AGENT_SRCS = gsp_runtime.c gsp_unwind.c gsp_sampler.c gsp_alloc.c \
  gsp_objc.c gsp_display.c gsp_leaks.c gsp_signpost_agent.c gsp_io.c gsp_blocked.c gsp_remote_unwind.c
AGENT_OBJS = $(AGENT_SRCS:%.c=$(OBJDIR)/%.o)
API_OBJS = $(OBJDIR)/gsp_signpost_api.o

# `make -C Runtime` with no target builds everything (all is defined below,
# per platform); without this the first rule, $(OBJDIR), was the default.
.DEFAULT_GOAL := all

UNAME := $(shell uname -s 2>/dev/null)
WINDOWS := $(findstring MINGW,$(UNAME))$(findstring MSYS,$(UNAME))

$(OBJDIR):
	mkdir -p $(OBJDIR)

ifneq (,$(WINDOWS))
ifeq ($(origin CC),default)
CC = clang
endif
# Windows: gsperf-agent.dll (injected by the recorder) and gsperf.dll with
# its import library for applications that emit signposts.
all: $(OBJDIR)/gsperf-agent.dll $(OBJDIR)/gsperf.dll

WIN_AGENT_SRCS = win/gsp_agent_win.c win/gsp_heap_win.c win/gsp_leaks_win.c win/gsp_io_win.c

$(OBJDIR)/gsperf-agent.dll: $(WIN_AGENT_SRCS) win/gsp_agent_win.h \
                            include/GSPerformance/gsp_format.h | $(OBJDIR)
	$(CC) $(CFLAGS) -std=gnu11 -fms-extensions -Wall -Wno-unused-parameter -Iinclude -shared \
	  -o $@ $(WIN_AGENT_SRCS) -lwinmm -ladvapi32

$(OBJDIR)/gsperf.dll: gsp_signpost_api.c include/GSPerformance/gsp_signpost.h | $(OBJDIR)
	$(CC) $(CFLAGS) -std=gnu11 -Wall -Iinclude -DGSP_BUILDING_API -shared \
	  -o $@ gsp_signpost_api.c -Wl,--out-implib,$(OBJDIR)/libgsperf.dll.a -lpthread

install: all
	install -d $(DESTDIR)$(PREFIX) $(DESTDIR)$(HEADER_PREFIX)/GSPerformance \
	  $(DESTDIR)$(HEADER_PREFIX)/os
	install -m 755 $(OBJDIR)/gsperf-agent.dll $(OBJDIR)/gsperf.dll $(DESTDIR)$(PREFIX)/
	install -m 644 $(OBJDIR)/libgsperf.dll.a $(DESTDIR)$(PREFIX)/
	install -m 644 include/GSPerformance/*.h $(DESTDIR)$(HEADER_PREFIX)/GSPerformance/
	install -m 644 include/os/*.h $(DESTDIR)$(HEADER_PREFIX)/os/
else
all: $(OBJDIR)/libgsperf-agent.so $(OBJDIR)/libgsperf-display.so $(OBJDIR)/libgsperf.so $(OBJDIR)/gsp-launch

$(OBJDIR)/gsp-launch: gsp_launch.c gsp_launch_protocol.h | $(OBJDIR)
	$(CC) $(ALL_CFLAGS) -o $@ gsp_launch.c

$(OBJDIR)/%.o: %.c gsp_internal.h gsp_arch.h gsp_thread_states.h include/GSPerformance/gsp_format.h \
               include/GSPerformance/gsp_signpost.h gsp_writer_io.h gsp_blocked.h gsp_remote_unwind.h \
               include/GSPerformance/gsp_capture.h | $(OBJDIR)
	$(CC) $(ALL_CFLAGS) -c $< -o $@

$(OBJDIR)/gsp_sampler.o: gsp_build_id.h
$(OBJDIR)/gsp_objc.o: gsp_objc_selectors.h gsp_objc_ranges.h gsp_build_id.h

$(OBJDIR)/gsp_display.o $(OBJDIR)/gsp_display_hooks.o: gsp_display_api.h

$(OBJDIR)/gsp_display_hooks.o: ALL_CFLAGS += -fexceptions

$(OBJDIR)/libgsperf-display.so: $(OBJDIR)/gsp_display_hooks.o
	$(CC) -shared -o $@ $< -Wl,-soname,libgsperf-display.so -ldl

AGENT_LDFLAGS = -Wl,-z,nodelete -ldl -lpthread -lrt

$(OBJDIR)/libgsperf-agent.so: $(AGENT_OBJS)
	$(CC) -shared -o $@ $(AGENT_OBJS) -Wl,-soname,libgsperf-agent.so $(AGENT_LDFLAGS)

# Tests/leaf-caller-checks.py rebuilds the agent with a test-only define and
# reads these, so its control agent is built exactly like this one.
print-agent-flags:
	@echo 'CC=$(CC)'
	@echo 'CFLAGS=$(ALL_CFLAGS)'
	@echo 'LDFLAGS=$(AGENT_LDFLAGS)'

$(OBJDIR)/libgsperf.so.0: $(API_OBJS)
	$(CC) -shared -o $@ $(API_OBJS) -Wl,-soname,libgsperf.so.0 -ldl -lpthread

$(OBJDIR)/libgsperf.so: $(OBJDIR)/libgsperf.so.0
	ln -sf libgsperf.so.0 $@

install: all
	install -d $(DESTDIR)$(PREFIX) $(DESTDIR)$(HEADER_PREFIX)/GSPerformance \
	  $(DESTDIR)$(HEADER_PREFIX)/os
	install -m 755 $(OBJDIR)/libgsperf-agent.so $(OBJDIR)/libgsperf-display.so $(OBJDIR)/gsp-launch $(DESTDIR)$(PREFIX)/
	install -m 755 $(OBJDIR)/libgsperf.so.0 $(DESTDIR)$(PREFIX)/
	ln -sf libgsperf.so.0 $(DESTDIR)$(PREFIX)/libgsperf.so
	install -m 644 include/GSPerformance/*.h \
	  $(DESTDIR)$(HEADER_PREFIX)/GSPerformance/
	install -m 644 include/os/*.h $(DESTDIR)$(HEADER_PREFIX)/os/

endif

clean:
	rm -rf $(OBJDIR)

.PHONY: all install clean print-agent-flags
