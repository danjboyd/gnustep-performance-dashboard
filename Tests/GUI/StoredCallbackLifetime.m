/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Report-only lifecycle probes of the real stored callback owners. */
#import <AppKit/AppKit.h>
#import "Dashboard/PDTraceWindowController.h"
#import "Dashboard/PDInvestigationWindowController.h"
#import "Dashboard/PDWelcomeModel.h"
#include <stdio.h>

enum { LoadCompletion, BaselineLoader, HistoryExists, LifecycleCount };
static const char *names[] = { "load-completion", "baseline-loader", "history-file-exists" };
static unsigned calls[LifecycleCount], freed[LifecycleCount];
static __weak id observed[LifecycleCount];
static BOOL load_done, load_success, load_error;
static __weak PDWelcomeHistory *observed_history;

@interface StoredCapture : NSObject
@property (nonatomic) unsigned slot;
- (void) touch;
@end
@implementation StoredCapture
- (void) touch { calls[_slot]++; }
- (void) dealloc { freed[_slot]++; }
@end

static __attribute__((noinline)) BOOL
load_completion_case(void)
{
  BOOL valid = NO;
  @autoreleasepool
    {
      StoredCapture *capture = [StoredCapture new]; capture.slot = LoadCompletion;
      observed[LoadCompletion] = capture;
      NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent: [NSUUID UUID].UUIDString];
      PDTraceWindowController *controller = [[PDTraceWindowController alloc]
        initForLoadingTraceAtPath: path completion: ^(BOOL success, NSError *error) {
          [capture touch]; load_done = YES; load_success = success; load_error = error != nil;
        }];
      capture = nil;
      BOOL aliveWhileStored = observed[LoadCompletion] != nil;
      NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: 10];
      while (!load_done && deadline.timeIntervalSinceNow > 0)
        @autoreleasepool
          {
            [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode
              beforeDate: [NSDate dateWithTimeIntervalSinceNow: .01]];
          }
      BOOL slotReleased = [controller valueForKey: @"loadCompletion"] == nil;
      valid = aliveWhileStored && load_done && !load_success && load_error
        && calls[LoadCompletion] == 1 && !controller.isLoading && slotReleased;
      [controller.window close];
      controller = nil;
      printf("BOUNDARY case=load-completion alive_while_stored=%d completed=%d success=%d error=%d slot_released=%d\n",
        aliveWhileStored, load_done, load_success, load_error, slotReleased);
    }
  return valid;
}

static __attribute__((noinline)) BOOL
baseline_loader_case(void)
{
  BOOL valid = NO;
  @autoreleasepool
    {
      StoredCapture *capture = [StoredCapture new]; capture.slot = BaselineLoader;
      observed[BaselineLoader] = capture;
      NSWindow *window = [[NSWindow alloc] initWithContentRect: NSMakeRect(0, 0, 960, 300)
        styleMask: NSTitledWindowMask backing: NSBackingStoreBuffered defer: NO];
      [window setReleasedWhenClosed: NO];
      PDInvestigationWindowController *controller = [[PDInvestigationWindowController alloc] initWithWindow: window];
      [controller offerBaselineRuns: @[@"Other"] current: @"Current" selected: 0
        loader: ^GSPTrace *(NSUInteger index, NSError **error) {
          (void)index; [capture touch]; if (error) *error = nil;
          return nil;
        }];
      capture = nil;
      BOOL aliveWhileStored = observed[BaselineLoader] != nil;
      /* Public replacement releases the real _runLoader slot. It stays an
         escaping callback; the test does not alter its declared contract. */
      [controller offerBaselineRuns: @[@"Other"] current: @"Current" selected: NSNotFound loader: nil];
      BOOL slotReleased = [controller valueForKey: @"runLoader"] == nil;
      valid = aliveWhileStored && calls[BaselineLoader] == 1 && slotReleased;
      [window close]; controller = nil; window = nil;
      printf("BOUNDARY case=baseline-loader alive_while_stored=%d replaced=1 slot_released=%d\n", aliveWhileStored, slotReleased);
    }
  return valid;
}

static __attribute__((noinline)) BOOL
history_exists_case(void)
{
  BOOL valid = NO;
  @autoreleasepool
    {
      StoredCapture *capture = [StoredCapture new]; capture.slot = HistoryExists;
      observed[HistoryExists] = capture;
      NSMutableDictionary *defaults = [@{@"PDRecentTraces": @[@"/synthetic.trace"]} mutableCopy];
      PDWelcomeHistory *history = [[PDWelcomeHistory alloc] initWithDefaults: defaults
        fileExists: ^BOOL(NSString *path) { (void)path; [capture touch]; return YES; }];
      observed_history = history;
      capture = nil;
      BOOL aliveWhileStored = observed[HistoryExists] != nil;
      NSArray *traces = history.recentTraces;
      valid = aliveWhileStored && traces.count == 1 && calls[HistoryExists] == 1;
      history = nil;
      printf("BOUNDARY case=history-file-exists alive_while_stored=%d history_released=1\n", aliveWhileStored);
    }
  return valid;
}

int
main(void)
{
  @autoreleasepool
    {
      [NSApplication sharedApplication];
      BOOL valid[LifecycleCount];
      @autoreleasepool { valid[LoadCompletion] = load_completion_case(); }
      @autoreleasepool { valid[BaselineLoader] = baseline_loader_case(); }
      @autoreleasepool { valid[HistoryExists] = history_exists_case(); }
      BOOL historyOwnerAlive = observed_history != nil;
      valid[HistoryExists] &= !historyOwnerAlive;
      printf("BOUNDARY case=history-file-exists owner_alive_after_frame_and_pool=%d\n", historyOwnerAlive);
      BOOL all = YES;
      /* Observation follows the noinline fixture's return and caller pool
         drain, so literal temporaries cannot remain in that caller frame. */
      for (unsigned slot = 0; slot < LifecycleCount; slot++)
        {
          unsigned count = freed[slot]; BOOL alive = observed[slot] != nil;
          BOOL passed = valid[slot] && calls[slot] == 1 && count == 1 && !alive;
          printf("LIFECYCLE case=%s valid_boundary=%d calls=%u deallocated=%u alive_after_frame_and_pool=%d result=%s\n",
            names[slot], valid[slot], calls[slot], count, alive, passed ? "PASS" : "FAIL");
          all &= passed;
        }
      return all ? 0 : 1;
    }
}
