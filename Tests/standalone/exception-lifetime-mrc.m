/* SPDX-License-Identifier: LGPL-2.1-or-later
   Local illustration, not code proposed for libobjc2. No Foundation or ARC.
   Manual owners are balanced explicitly; counters never retain observations.
   A zero exit means valid controls, not timely exception deallocation. */
#define _GNU_SOURCE 1
#ifndef __has_feature
# define __has_feature(x) 0
#endif
#include <objc/runtime.h>
#include <objc/objc-arc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#if defined(_WIN32)
# include <windows.h>
#else
# include <dlfcn.h>
#endif

enum { CaseCount = 9, Control = 8 };
static unsigned object_freed[CaseCount], payload_freed[CaseCount];
static unsigned caught[CaseCount];
static int invalid;
static const char *names[CaseCount] = {
  "direct-owned", "single-rethrow", "double-rethrow", "id-catch",
  "autoreleased-factory", "thread-rethrow", "later-owned",
  "thread-autoreleased", "unthrown-control"
};

/* The public runtime's own Test root uses this retain/release/dealloc
   contract. This small independent root has no Foundation behavior. */
#if !defined(__clang__)
/* GCC has no equivalent of Clang's root-class annotation. This class is
   intentionally the root; keep all other policy-check diagnostics enabled. */
# pragma GCC diagnostic push
# pragma GCC diagnostic ignored "-Wobjc-root-class"
#endif
#if defined(__clang__)
__attribute__((objc_root_class))
#endif
@interface ProbeRoot
{
  Class isa;
}
+ (id) alloc;
- (id) init;
- (id) retain;
- (void) release;
- (id) autorelease;
- (void) dealloc;
- (void) _ARCCompliantRetainRelease;
@end
@implementation ProbeRoot
+ (id) alloc { return class_createInstance(self, 0); }
- (id) init { return self; }
- (id) retain { return objc_retain(self); }
- (void) release { objc_release(self); }
- (id) autorelease { return objc_autorelease(self); }
- (void) dealloc { object_dispose(self); }
- (void) _ARCCompliantRetainRelease {}
@end
#if !defined(__clang__)
# pragma GCC diagnostic pop
#endif

@interface ProbePayload : ProbeRoot
{
  unsigned _slot;
}
- (id) initWithSlot: (unsigned)slot;
@end
@implementation ProbePayload
- (id) initWithSlot: (unsigned)slot
{
  self = [super init];
  if (self) _slot = slot;
  return self;
}
- (void) dealloc { payload_freed[_slot]++; [super dealloc]; }
@end

@interface ProbeObject : ProbeRoot
{
  unsigned _slot;
  ProbePayload *_payload;
}
+ (id) objectWithSlot: (unsigned)slot;
- (id) initWithSlot: (unsigned)slot;
- (int) validForSlot: (unsigned)slot;
@end
@implementation ProbeObject
+ (id) objectWithSlot: (unsigned)slot
{
  return [[[self alloc] initWithSlot: slot] autorelease];
}
- (id) initWithSlot: (unsigned)slot
{
  self = [super init];
  if (self)
    {
      _slot = slot;
      _payload = [[ProbePayload alloc] initWithSlot: slot];
    }
  return self;
}
- (int) validForSlot: (unsigned)slot { return _slot == slot && _payload != nil; }
- (void) dealloc
{
  object_freed[_slot]++;
  [_payload release];
  [super dealloc];
}
@end

static void
provider(const char *symbol, const void *address)
{
#if defined(_WIN32)
  HMODULE module = NULL;
  char path[32768];
  if (GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS
                        | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                        (LPCSTR)address, &module)
      && GetModuleFileNameA(module, path, sizeof(path)))
    printf("PROVIDER symbol=%s path=%s\n", symbol, path);
#else
  Dl_info info;
  if (dladdr(address, &info) && info.dli_fname)
    printf("PROVIDER symbol=%s path=%s\n", symbol, info.dli_fname);
#endif
  else
    {
      printf("PROVIDER symbol=%s path=UNKNOWN\n", symbol);
      invalid = 1;
    }
}

static void
snapshot(const char *phase, unsigned last)
{
  unsigned slot;
  for (slot = 0; slot <= last; slot++)
    printf("COUNTER phase=%s case=%s slot=%u object_freed=%u payload_freed=%u\n",
           phase, names[slot], slot, object_freed[slot], payload_freed[slot]);
}

static __attribute__((noinline)) void
throw_owned(ProbeObject *object, unsigned depth)
{
  if (depth)
    {
      @try { throw_owned(object, depth - 1); }
      @catch (id exception) { (void)exception; @throw; }
      return;
    }
  @throw object;
}

static __attribute__((noinline)) void
run_case(unsigned slot, unsigned depth, int factory, int generic)
{
  void *outer = objc_autoreleasePoolPush();
  void *inner = objc_autoreleasePoolPush();
  ProbeObject *object = factory ? [ProbeObject objectWithSlot: slot]
                               : [[ProbeObject alloc] initWithSlot: slot];
  if (generic)
    {
      @try { throw_owned(object, depth); }
      @catch (id exception) { caught[slot] = [(ProbeObject *)exception validForSlot: slot]; }
    }
  else
    {
      @try { throw_owned(object, depth); }
      @catch (ProbeObject *exception) { caught[slot] = [exception validForSlot: slot]; }
    }
  snapshot("after-handler-before-owner-release", slot);
  /* An owned case gives back its one explicit allocation owner. A factory
     case instead gives it back when the inner pool drains. Never both. */
  if (!factory) [object release];
  object = nil;
  snapshot("after-owner-release", slot);
  objc_autoreleasePoolPop(inner);
  snapshot("after-inner-pool", slot);
  objc_autoreleasePoolPop(outer);
  snapshot("after-outer-pool", slot);
}

static void *
worker(void *argument)
{
  unsigned slot = (unsigned)(uintptr_t)argument;
  void *pool = objc_autoreleasePoolPush();
  run_case(slot, slot == 5 ? 1 : 0, slot == 7, 0);
  objc_autoreleasePoolPop(pool);
  return NULL;
}

static void
joined_case(unsigned slot)
{
  pthread_t thread;
  int created = pthread_create(&thread, NULL, worker, (void *)(uintptr_t)slot);
  int joined = created == 0 ? pthread_join(thread, NULL) : -1;
  printf("THREAD slot=%u create=%d join=%d\n", slot, created, joined);
  if (created || joined) invalid = 1;
  snapshot("after-thread-join", slot);
}

static __attribute__((noinline)) void
run_matrix(void)
{
  ProbeObject *control;
  run_case(0, 0, 0, 0);
  run_case(1, 1, 0, 0);
  run_case(2, 2, 0, 0);
  run_case(3, 0, 0, 1);
  run_case(4, 0, 1, 0);
  joined_case(5);
  run_case(6, 0, 0, 0);
  joined_case(7);
  control = [[ProbeObject alloc] initWithSlot: Control];
  caught[Control] = [control validForSlot: Control];
  [control release];
}

int
main(void)
{
  void *pool;
  unsigned slot, retained = 0;
  provider("objc_getClass", (const void *)objc_getClass);
  provider("objc_retain", (const void *)objc_retain);
  pool = objc_autoreleasePoolPush();
  run_matrix();
  objc_autoreleasePoolPop(pool);
  snapshot("after-caller-frame-and-pool", CaseCount - 1);
  for (slot = 0; slot < CaseCount; slot++)
    {
      printf("RESULT case=%s slot=%u caught=%u object_freed=%u payload_freed=%u\n",
             names[slot], slot, caught[slot], object_freed[slot], payload_freed[slot]);
      if (caught[slot] != 1 || object_freed[slot] > 1 || payload_freed[slot] > 1
          || object_freed[slot] != payload_freed[slot]) invalid = 1;
      if (slot != Control && object_freed[slot] == 0) retained++;
    }
  if (object_freed[Control] != 1 || payload_freed[Control] != 1) invalid = 1;
  printf("SUMMARY controls_valid=%d retained_thrown=%u total_thrown=8\n", !invalid, retained);
  return invalid ? 1 : 0;
}
