/* SPDX-License-Identifier: LGPL-2.1-or-later
   Evidence-only Foundation/libobjc exception lifetime probe. No Dashboard,
   GSPerformance, tools-xctest, or recording agent is linked. A zero exit means
   the observation controls were valid; it does not assert timely deallocation.
   Observe only bounded phases, never infer permanent retention or its cause. */
#define _GNU_SOURCE 1
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#if defined(_WIN32)
# include <windows.h>
#else
# include <dlfcn.h>
#endif

enum { CaseCount = 9, Control = 8 };
static const char *names[CaseCount] = {
  "direct", "single-rethrow", "double-rethrow", "unsafe-catch",
  "later-direct", "thread-rethrow", "plain-object", "thread-plain-object",
  "unthrown-control"
};
static unsigned object_freed[CaseCount], payload_freed[CaseCount];
static unsigned caught[CaseCount], creating_slot;
static __weak id objects[CaseCount], payloads[CaseCount];
static int invalid;

@interface Payload : NSObject
@property (nonatomic) unsigned slot;
@end
@implementation Payload
- (void) dealloc { payload_freed[_slot]++; }
@end

@interface ThrownException : NSException
@property (nonatomic) unsigned slot;
@property (nonatomic, strong) Payload *payload;
@end
@implementation ThrownException
- (instancetype) initWithName: (NSString *)name reason: (NSString *)reason
                     userInfo: (NSDictionary *)info
{
  if ((self = [super initWithName: name reason: reason userInfo: info]))
    {
      _slot = creating_slot;
      _payload = [Payload new];
      _payload.slot = _slot;
      objects[_slot] = self;
      payloads[_slot] = _payload;
    }
  return self;
}
- (void) dealloc { object_freed[_slot]++; }
@end

@interface ThrownObject : NSObject
@property (nonatomic) unsigned slot;
@property (nonatomic, strong) Payload *payload;
+ (instancetype) object;
@end
@implementation ThrownObject
+ (instancetype) object { return [self new]; }
- (instancetype) init
{
  if ((self = [super init]))
    {
      _slot = creating_slot;
      _payload = [Payload new];
      _payload.slot = _slot;
      objects[_slot] = self;
      payloads[_slot] = _payload;
    }
  return self;
}
- (void) dealloc { object_freed[_slot]++; }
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

/* Counter snapshots never load the weak objects into temporary strong owners. */
static void
snapshot(const char *phase, unsigned last)
{
  for (unsigned slot = 0; slot <= last; slot++)
    printf("COUNTER phase=%s case=%s slot=%u object_freed=%u payload_freed=%u\n",
           phase, names[slot], slot, object_freed[slot], payload_freed[slot]);
}

static __attribute__((noinline)) void
throw_exception(unsigned slot, unsigned depth)
{
  if (depth)
    {
      @try { throw_exception(slot, depth - 1); }
      @catch (__unsafe_unretained NSException *exception) { @throw; }
      return;
    }
  creating_slot = slot;
  @throw [ThrownException exceptionWithName: @"LifetimeProbe"
                                    reason: @"probe" userInfo: nil];
}

static __attribute__((noinline)) void
exception_case(unsigned slot, unsigned depth, BOOL unsafe)
{
  @autoreleasepool
    {
      @autoreleasepool
        {
          if (unsafe)
            {
              @try { throw_exception(slot, depth); }
              @catch (__unsafe_unretained ThrownException *exception)
                { caught[slot] = [exception.reason isEqual: @"probe"] && exception.payload != nil; }
            }
          else
            {
              @try { throw_exception(slot, depth); }
              @catch (ThrownException *exception)
                { caught[slot] = [exception.reason isEqual: @"probe"] && exception.payload != nil; }
            }
          snapshot("after-handler", slot);
        }
      snapshot("after-inner-pool", slot);
      @autoreleasepool { (void)[NSMutableArray arrayWithCapacity: 32]; }
      snapshot("after-extra-pool", slot);
    }
  snapshot("after-outer-pool", slot);
}

static __attribute__((noinline)) void
throw_plain(unsigned slot)
{
  creating_slot = slot;
  @throw [ThrownObject object];
}

static __attribute__((noinline)) void
plain_case(unsigned slot)
{
  @autoreleasepool
    {
      @try { throw_plain(slot); }
      @catch (ThrownObject *object) { caught[slot] = object.payload != nil; }
      snapshot("plain-after-handler", slot);
    }
  snapshot("plain-after-pool", slot);
}

static void *
worker(void *argument)
{
  unsigned slot = (unsigned)(uintptr_t)argument;
  @autoreleasepool
    {
      (void)[NSThread currentThread];
      if (slot == 5) exception_case(slot, 1, NO);
      else plain_case(slot);
    }
  return NULL;
}

static void
joined_case(unsigned slot)
{
  pthread_t thread;
  int created = pthread_create(&thread, NULL, worker, (void *)(uintptr_t)slot);
  int joined = created == 0 ? pthread_join(thread, NULL) : -1;
  printf("THREAD slot=%u create=%d join=%d\n", slot, created, joined);
  if (created != 0 || joined != 0) invalid = 1;
  snapshot("after-thread-join", slot);
}

static __attribute__((noinline)) void
unthrown_control(void)
{
  creating_slot = Control;
  ThrownObject *object = [ThrownObject object];
  caught[Control] = object.payload != nil;
}

static __attribute__((noinline)) void
run_matrix(void)
{
  @autoreleasepool
    {
      exception_case(0, 0, NO);
      exception_case(1, 1, NO);
      exception_case(2, 2, NO);
      exception_case(3, 1, YES);
      exception_case(4, 0, NO);
      joined_case(5);
      plain_case(6);
      joined_case(7);
      unthrown_control();
    }
}

int
main(void)
{
  provider("objc_getClass", (const void *)objc_getClass);
  provider("NSClassFromString", (const void *)NSClassFromString);
  @autoreleasepool { run_matrix(); }
  @autoreleasepool { (void)[NSMutableDictionary dictionaryWithCapacity: 32]; }
  snapshot("after-caller-frame-and-pool", CaseCount - 1);
  unsigned retained = 0;
  for (unsigned slot = 0; slot < CaseCount; slot++)
    {
      int object_alive = objects[slot] != nil;
      int payload_alive = payloads[slot] != nil;
      printf("RESULT case=%s slot=%u caught=%u object_freed=%u payload_freed=%u object_alive=%d payload_alive=%d\n",
             names[slot], slot, caught[slot], object_freed[slot],
             payload_freed[slot], object_alive, payload_alive);
      if (caught[slot] != 1 || object_freed[slot] > 1 || payload_freed[slot] > 1
          || object_alive != (object_freed[slot] == 0)
          || payload_alive != (payload_freed[slot] == 0)) invalid = 1;
      if (slot != Control && object_alive) retained++;
    }
  if (object_freed[Control] != 1 || payload_freed[Control] != 1) invalid = 1;
  printf("SUMMARY controls_valid=%d retained_thrown=%u total_thrown=8\n", !invalid, retained);
  return invalid ? 1 : 0;
}
