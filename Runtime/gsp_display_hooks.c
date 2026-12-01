/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Opt-in GNUstep display instrumentation. No Objective-C/GNUstep linkage.
   These are view DISPLAY intervals, not isolated drawRect measurements:
   the base caller includes focus setup, drawing and descendant traversal. */
#include "gsp_display_api.h"
#include <GSPerformance/gsp_format.h>
#include <stdatomic.h>
#define GSP_TLS __thread
#define GSP_EXPORT __attribute__((visibility("default")))
static gsp_display_api api;
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

typedef void *object;
typedef void *selector;
typedef void *method;
typedef void (*implementation)(void);
typedef struct { double x, y, width, height; } display_rect;

static object (*get_class)(const char *);
static object (*object_class)(object);
static const char *(*class_name)(object);
static method (*get_method)(object, selector);
static implementation (*get_imp)(method);
static implementation (*set_imp)(method, implementation);
static selector (*register_selector)(const char *);
static int (*class_list)(object *, int);
static method *(*method_list)(object, unsigned *);
static selector (*method_name)(method);
static int (*selector_equal)(selector, selector);
static object (*superclass)(object);
static void (*view_display)(object, selector, display_rect, object);
static void (*window_display)(object, selector);
static void (*invalidate_flag)(object, selector, unsigned char);
static void (*invalidate_rect)(object, selector, display_rect);
static void (*send_event)(object, selector, object);
static unsigned long (*event_type)(object, selector);
static selector type_selector;
static uint32_t subsystem, categories[5];
static atomic_int ready;
static atomic_uint_fast64_t sequence;
static GSP_TLS unsigned invalidation_depth;
static GSP_TLS unsigned pass_depth;
/* Thread-local cache avoids interning (and its lock) on warm view paths. */
static GSP_TLS struct { object cls; uint32_t name; } class_cache[64];

static uint32_t
name_for(object receiver)
{
  object cls = object_class(receiver);
  unsigned slot = ((uintptr_t)cls >> 4) & 63;
  if (class_cache[slot].cls != cls)
    {
      class_cache[slot].name = api.intern(class_name(cls));
      class_cache[slot].cls = cls;
    }
  return class_cache[slot].name;
}

static void
emit(int kind, uint64_t ident, unsigned category, uint32_t name,
     const char *message, size_t length)
{
  if (!atomic_load_explicit(&ready, memory_order_acquire)) return;
  api.emit(kind, ident, subsystem, categories[category], name, message, length);
}

/* Four IEEE754 binary64 bit patterns, fixed width hex, locale independent.
   No floating formatting or heap allocation on hot paths. */
static void
rect_message(display_rect rect, char message[71])
{
  static const char hex[] = "0123456789abcdef";
  uint64_t words[4];
  memcpy(words, &rect, sizeof(words));
  memcpy(message, "v1 ", 3);
  unsigned p = 3;
  for (unsigned i = 0; i < 4; i++)
    {
      for (int bit = 60; bit >= 0; bit -= 4)
        message[p++] = hex[(words[i] >> bit) & 15];
      if (i != 3) message[p++] = ',';
    }
  message[p] = 0;
}

typedef struct display_scope { uint64_t ident; unsigned category; uint32_t name; } display_scope;
static void
end_scope(display_scope *scope)
{
  emit(GSP_SIGNPOST_END, scope->ident, scope->category, scope->name, "", 0);
}
static void
depth_leave(unsigned **depth)
{
  --**depth;
}

static void
hook_view(object self, selector cmd, display_rect rect, object context)
{
  uint64_t ident = atomic_fetch_add_explicit(&sequence, 1, memory_order_relaxed) + 1;
  uint32_t name = name_for(self);
  char message[71];
  rect_message(rect, message);
  emit(GSP_SIGNPOST_BEGIN, ident, 0, name, message, 70);
  display_scope scope __attribute__((cleanup(end_scope))) = { ident, 0, name };
  view_display(self, cmd, rect, context);
}

static void
hook_window(object self, selector cmd)
{
  /* Nested superclass forwarding is part of the outer pass. */
  unsigned *depth __attribute__((cleanup(depth_leave))) = &pass_depth;
  if (pass_depth++) { window_display(self, cmd); return; }
  uint64_t ident = atomic_fetch_add_explicit(&sequence, 1, memory_order_relaxed) + 1;
  uint32_t name = name_for(self);
  emit(GSP_SIGNPOST_BEGIN, ident, 1, name, "", 0);
  display_scope scope __attribute__((cleanup(end_scope))) = { ident, 1, name };
  window_display(self, cmd);
}

static void
hook_flag(object self, selector cmd, unsigned char flag)
{
  unsigned *depth __attribute__((cleanup(depth_leave))) = &invalidation_depth;
  if (!invalidation_depth++ && flag)
    emit(GSP_SIGNPOST_EVENT, 0, 2, name_for(self), "", 0);
  invalidate_flag(self, cmd, flag);

}
static void
hook_rect(object self, selector cmd, display_rect rect)
{
  unsigned *depth __attribute__((cleanup(depth_leave))) = &invalidation_depth;
  if (!invalidation_depth++)
    emit(GSP_SIGNPOST_EVENT, 0, 2, name_for(self), "", 0);
  invalidate_rect(self, cmd, rect);

}
static void
hook_event(object self, selector cmd, object event)
{
  uint64_t ident = atomic_fetch_add_explicit(&sequence, 1, memory_order_relaxed) + 1;
  char message[32];
  unsigned long type = event ? event_type(event, type_selector) : 0;
  int length = snprintf(message, sizeof(message), "v1 type=%lu", type);
  uint32_t name = name_for(self);
  emit(GSP_SIGNPOST_BEGIN, ident, 3, name, message, length);
  display_scope scope __attribute__((cleanup(end_scope))) = { ident, 3, name };
  send_event(self, cmd, event);
}

/* Called only by the writer after dynamic class registration. */
GSP_EXPORT int
gsp_display_install(const gsp_display_api *callbacks)
{
  if (atomic_load(&ready)) return 1;
  api = *callbacks;
#define RESOLVE(variable, symbol) variable = dlsym(RTLD_DEFAULT, symbol); if (!variable) return 0
  RESOLVE(get_class, "objc_getClass");
  RESOLVE(object_class, "object_getClass");
  RESOLVE(class_name, "class_getName");
  RESOLVE(get_method, "class_getInstanceMethod");
  RESOLVE(get_imp, "method_getImplementation");
  RESOLVE(set_imp, "method_setImplementation");
  RESOLVE(register_selector, "sel_registerName");
  RESOLVE(class_list, "objc_getClassList");
  RESOLVE(method_list, "class_copyMethodList");
  RESOLVE(method_name, "method_getName");
  RESOLVE(selector_equal, "sel_isEqual");
  RESOLVE(superclass, "class_getSuperclass");
#undef RESOLVE
  object view = get_class("NSView"), window = get_class("NSWindow");
  object application = get_class("NSApplication"), event = get_class("NSEvent");
  if (!view || !window || !application || !event) return 0;
  const char *names[] = { "displayRectIgnoringOpacity:inContext:",
    "displayIfNeeded", "setNeedsDisplay:", "setNeedsDisplayInRect:", "sendEvent:" };
  object classes[] = { view, window, view, view, application };
  method methods[5];
  for (unsigned i = 0; i < 5; i++)
    { methods[i] = get_method(classes[i], register_selector(names[i])); if (!methods[i]) return 0; }
  type_selector = register_selector("type");
  method type_method = get_method(event, type_selector);
  if (!type_method) return 0;
  event_type = (void *)get_imp(type_method);
  view_display = (void *)get_imp(methods[0]);
  window_display = (void *)get_imp(methods[1]);
  invalidate_flag = (void *)get_imp(methods[2]);
  invalidate_rect = (void *)get_imp(methods[3]);
  send_event = (void *)get_imp(methods[4]);
  subsystem = api.intern("gsperf.display");
  const char *category_names[] = { "view-display", "display-pass", "invalidation", "event-handling", "diagnostic" };
  for (unsigned i = 0; i < 5; i++) categories[i] = api.intern(category_names[i]);
  /* Count direct overrides once. No subclass methods are modified. */
  unsigned overrides = 0;
  int count = class_list(NULL, 0);
  /* Exact capacity also avoids exhausting old libobjc2 enumerators, which
     free their iterator at end before objc_getClassList frees it again.
     As in the method dumper, newly registered classes wait for a later scan. */
  object *loaded = calloc((size_t)count, sizeof(object));
  if (loaded)
    {
      int actual = class_list(loaded, count);
      if (actual > count) actual = count;
      selector display_selector = register_selector(names[0]);
      for (int i = 0; i < actual; i++)
        {
          if (loaded[i] == view) continue;
          object parent = superclass(loaded[i]);
          while (parent && parent != view) parent = superclass(parent);
          if (parent != view) continue;
          unsigned n = 0;
          method *list = method_list(loaded[i], &n);
          for (unsigned j = 0; j < n; j++)
            if (selector_equal(method_name(list[j]), display_selector)) overrides++;
          free(list);
        }
      free(loaded);
    }
  set_imp(methods[0], (implementation)hook_view);
  set_imp(methods[1], (implementation)hook_window);
  set_imp(methods[2], (implementation)hook_flag);
  set_imp(methods[3], (implementation)hook_rect);
  set_imp(methods[4], (implementation)hook_event);
  char message[96];
  int length = snprintf(message, sizeof(message), "v1 overrides=%u", overrides);
  (void)length;
  api.diagnostic(subsystem, categories[4], api.intern("hooks-installed"), message);
  atomic_store_explicit(&ready, 1, memory_order_release);
  return 1;
}
