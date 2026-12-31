/* Standalone normal-return block capture lifetime diagnostic.
   No Performance Dashboard headers, models, fixtures or libraries.
   Clang invocation: clang $(gnustep-config --objc-flags) -fobjc-arc
     -fobjc-arc-exceptions -fblocks block-capture-lifetime.m
     $(gnustep-config --base-libs) -ldl -o block-capture-lifetime
   GCC cannot be counted as executing this probe unless its required language
   features are available. The compatibility branch says UNSUPPORTED, not PASS. */
#define _GNU_SOURCE 1
#include <stdio.h>
#ifndef __has_feature
# define __has_feature(feature) 0
#endif

#if __has_feature(objc_arc) && __has_feature(blocks) && __has_feature(objc_arc_weak)
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <dlfcn.h>

extern void *_Block_copy(const void *block);
extern void _Block_release(const void *block);

enum { CopyRelease, EscapingNoCopy, Nonescaping, CaseCount = 6 };
static const char *case_names[] = { "explicit-copy-release", "escaping-no-copy", "noescape",
  "frame-exit-copy-release", "frame-exit-escaping-no-copy", "frame-exit-noescape" };
static unsigned freed[CaseCount], invoked[CaseCount];
static __weak id observed[CaseCount];

@interface CaptureOwner : NSObject
@property (nonatomic) unsigned slot;
- (void) touch;
@end
@implementation CaptureOwner
- (void) touch { invoked[_slot]++; }
- (void) dealloc { freed[_slot]++; }
@end

@interface SynchronousConsumer : NSObject
- (void) consumeCopy: (void (^)(void))callback;
- (void) consumeEscaping: (void (^)(void))callback;
- (void) consumeNonescaping: (__attribute__((noescape)) void (^)(void))callback;
@end
@implementation SynchronousConsumer
- (void) consumeCopy: (void (^)(void))callback
{
  /* These are real, balanced BlocksRuntime calls. No strong block local or
     ARC bridge-transfer introduces a second implicit copy/ownership change. */
  void *copy = _Block_copy((__bridge const void *)callback);
  if (copy == NULL)
    return;
  printf("CALL case=explicit-copy-release input=%p copy=%p\n", (__bridge void *)callback, copy);
  ((__bridge void (^)(void))copy)();
  _Block_release(copy);
}
- (void) consumeEscaping: (void (^)(void))callback
{
  printf("CALL case=escaping-no-copy input=%p\n", (__bridge void *)callback);
  callback();
}
- (void) consumeNonescaping: (__attribute__((noescape)) void (^)(void))callback
{
  printf("CALL case=noescape input=%p\n", (__bridge void *)callback);
  callback();
}
@end

static void
provider(const char *name, const void *address)
{
  Dl_info info;
  if (dladdr(address, &info) && info.dli_fname)
    printf("PROVIDER symbol=%s path=%s\n", name, info.dli_fname);
  else
    printf("PROVIDER symbol=%s path=UNKNOWN\n", name);
}

static __attribute__((noinline)) int
run_case(unsigned slot)
{
  @autoreleasepool
    {
      CaptureOwner *owner = [CaptureOwner new];
      owner.slot = slot;
      observed[slot] = owner;
      SynchronousConsumer *consumer = [SynchronousConsumer new];
      @autoreleasepool
        {
          switch (slot % 3)
            {
            case CopyRelease:
              {
                [consumer consumeCopy: ^{ [owner touch]; }];
                break;
              }
            case EscapingNoCopy:
              {
                [consumer consumeEscaping: ^{ [owner touch]; }];
                break;
              }
            case Nonescaping:
              {
                [consumer consumeNonescaping: ^{ [owner touch]; }];
                break;
              }
            }
        }
      /* Normal return only. The owner has no other explicit strong holder.
         A second pool drains after these locals are cleared. */
      consumer = nil;
      owner = nil;
    }
  /* Slots3..5 deliberately return before inspecting the weak reference.
     Their caller observes only after this literal-creating frame has exited. */
  if (slot >= 3)
    return invoked[slot] == 1;
  unsigned count = freed[slot];
  BOOL alive = observed[slot] != nil;
  printf("RESULT case=%s invoked=%u deallocated=%u alive_after_pools=%d\n",
    case_names[slot], invoked[slot], count, alive);
  /* Escaping variants are observations, not lifetime pass assertions.
     Invocation and the noescape control must be valid to interpret them. */
  return invoked[slot] == 1 && count <= 1 && (slot != Nonescaping || (!alive && count == 1));
}

int
main(void)
{
  printf("COMPILER clang=%s arch=%s pointer_bytes=%zu\n", __clang_version__,
#if defined(__aarch64__)
    "aarch64",
#elif defined(__x86_64__)
    "x86_64",
#else
    "other",
#endif
    sizeof(void *));
  provider("objc_getClass", (const void *)&objc_getClass);
  provider("_Block_copy", (const void *)&_Block_copy);
  provider("_Block_release", (const void *)&_Block_release);
  int valid = 1;
  for (unsigned slot = 0; slot < 3; slot++)
    valid &= run_case(slot);
  for (unsigned slot = 3; slot < CaseCount; slot++)
    {
      @autoreleasepool { valid &= run_case(slot); }
      unsigned count = freed[slot];
      BOOL alive = observed[slot] != nil;
      printf("RESULT case=%s invoked=%u deallocated=%u alive_after_frame_and_pool=%d\n",
        case_names[slot], invoked[slot], count, alive);
      valid &= invoked[slot] == 1 && count <= 1 && (slot % 3 != Nonescaping || (!alive && count == 1));
    }
  printf("DIAGNOSTIC valid_controls=%d escaping_lifetime_pass_assertions=0\n", valid);
  return valid ? 0 : 1;
}
#else
int
main(void)
{
  printf("UNSUPPORTED compiler_gcc=%d.%d blocks=%d arc=%d weak=%d probe_executed=0\n",
#ifdef __GNUC__
    __GNUC__, __GNUC_MINOR__,
#else
    0, 0,
#endif
    __has_feature(blocks), __has_feature(objc_arc), __has_feature(objc_arc_weak));
  return 77;
}
#endif
