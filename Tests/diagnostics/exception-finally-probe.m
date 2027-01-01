/* Standalone diagnostic illustration. Foundation only; no XCTest dependency. */
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <string.h>

static unsigned releasedStops;
@interface PDProbeStop : NSException @end
@implementation PDProbeStop
- (void) dealloc
{
  releasedStops++;
  fprintf(stderr, "PHASE stop-dealloc\n");
#if !__has_feature(objc_arc)
  [super dealloc];
#endif
}
@end

typedef void (*Action)(void);
static void __attribute__((noinline)) stop(void)
{
  NSException *exception = [PDProbeStop exceptionWithName: @"PDProbeStop" reason: @"illustration" userInfo: nil];
  [exception raise];
}
static void __attribute__((noinline)) raiseAgain(void)
{
  @try { stop(); }
  @catch (PDProbeStop *exception) { [exception raise]; }
}
static void __attribute__((noinline)) rethrow(void)
{
  @try { stop(); }
  @catch (PDProbeStop *exception) { (void)exception; @throw; }
}
static void __attribute__((noinline)) finallyAround(Action action)
{
  @try { action(); }
  @finally { fprintf(stderr, "PHASE inner-finally\n"); }
}
static void __attribute__((noinline)) directFinally(void) { finallyAround(stop); }
static void __attribute__((noinline)) nestedFinally(void) { finallyAround(directFinally); }
static void __attribute__((noinline)) raiseFinally(void) { finallyAround(raiseAgain); }
static void __attribute__((noinline)) raiseNestedFinally(void) { finallyAround(raiseFinally); }
static void __attribute__((noinline)) rethrowFinally(void) { finallyAround(rethrow); }
static void __attribute__((noinline)) rethrowNestedFinally(void) { finallyAround(rethrowFinally); }

int main(int argc, char **argv)
{
  if (argc != 2) return 2;
  const char *names[] = { "throw", "finally", "nested-finally", "raise-again", "raise-finally", "raise-nested-finally", "rethrow-finally", "rethrow-nested-finally" };
  Action actions[] = { stop, directFinally, nestedFinally, raiseAgain, raiseFinally, raiseNestedFinally, rethrowFinally, rethrowNestedFinally };
  Action selected = NULL;
  for (unsigned i = 0; i < sizeof(actions) / sizeof(actions[0]); i++)
    if (!strcmp(argv[1], names[i])) selected = actions[i];
  if (!selected) return 2;
  unsigned caught = 0, unexpected = 0;
  @autoreleasepool
    {
      @try { selected(); }
      @catch (PDProbeStop *exception)
        {
          (void)exception;
          caught++;
          fprintf(stderr, "PHASE outer-caught\n");
        }
      @catch (NSException *exception)
        {
          (void)exception;
          unexpected++;
          fprintf(stderr, "PHASE unexpected-exception\n");
        }
    }
  printf("RESULT {\"caught\":%u,\"unexpected\":%u,\"deallocations\":%u}\n", caught, unexpected, releasedStops);
  return caught == 1 && !unexpected ? 0 : 3;
}
