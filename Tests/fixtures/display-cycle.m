/* Deterministic display storm and warm hook cost fixture (GNUstep Linux). */
#import <AppKit/AppKit.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <time.h>
#include <unistd.h>

static unsigned fast_draws, slow_draws;
static uint64_t now_ns(void)
{
  struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}
@interface PDStormView : NSView @end
@implementation PDStormView
- (BOOL) isOpaque { return YES; }
- (void) drawRect: (NSRect)rect
{
  fast_draws++;
  [[NSColor controlBackgroundColor] set]; NSRectFill(rect);
}
@end
@interface PDSlowView : NSView @end
@implementation PDSlowView
- (BOOL) isOpaque { return YES; }
- (void) drawRect: (NSRect)rect
{
  slow_draws++; usleep(5000);
  [[NSColor selectedControlColor] set]; NSRectFill(rect);
}
@end
/* This loaded override must be diagnosed, never replaced. */
@interface PDOverrideDisplayView : NSView @end
@implementation PDOverrideDisplayView
- (void) displayRectIgnoringOpacity: (NSRect)rect inContext: (NSGraphicsContext *)context
{ /* Deliberately bypass the base implementation. */ }
@end
@interface PDBenchmarkView : NSView @end
@implementation PDBenchmarkView
- (BOOL) canDraw { return NO; }
@end
@interface PDStormController : NSObject
@property (nonatomic, strong) NSArray *views;
- (void) storm: (id)sender;
@end
@implementation PDStormController
- (void) storm: (id)sender
{
  for (NSView *view in self.views)
    for (unsigned i = 0; i < 7; i++)
      if (i & 1) [view setNeedsDisplayInRect: view.bounds];
      else [view setNeedsDisplay: YES];
}
@end
@interface PDStormWindow : NSWindow
@property (nonatomic, strong) NSButton *stormButton;
@end
@implementation PDStormWindow
- (void) sendEvent: (NSEvent *)event
{
  if (event.type == NSApplicationDefined) [self.stormButton performClick: nil];
  else [super sendEvent: event];
}
@end

@interface PDThrowingView : NSView
@property (nonatomic) unsigned attempts;
@end
@implementation PDThrowingView
- (BOOL) isOpaque { return YES; }
- (void) drawRect: (NSRect)rect
{
  if (++_attempts == 1) [NSException raise: @"DisplayFixtureException" format: @"deliberate draw failure"];
  [[NSColor controlBackgroundColor] set]; NSRectFill(rect);
}
@end

static void benchmark(BOOL enabled)
{
  PDBenchmarkView *view = [[PDBenchmarkView alloc] initWithFrame: NSMakeRect(0,0,8,8)];
  const unsigned count = 20000;
  double display_ns = 0, invalidation_ns = 0;
  /* Warm caches, then small batches keep the ring from turning the test into
     a dropped-record fast path. Sleep lies outside each measured batch. */
  [view displayRectIgnoringOpacity: view.bounds inContext: nil];
  for (unsigned batch = 0; batch < 40; batch++)
    {
      uint64_t t = now_ns();
      for (unsigned i = 0; i < count / 40; i++)
        [view displayRectIgnoringOpacity: NSMakeRect(0,0,8,8) inContext: nil];
      display_ns += now_ns() - t;
      t = now_ns();
      for (unsigned i = 0; i < count / 40; i++) [view setNeedsDisplay: YES];
      invalidation_ns += now_ns() - t;
      usleep(10000);
    }
  printf("benchmark enabled=%d count=%u display_ns=%.3f invalidation_ns=%.3f\n",
    enabled, count, display_ns / count, invalidation_ns / count);
}

/* Theme-style IMP replacement after the hooks are installed (GSTheme
   -activate uses method_setImplementation on the hooked Method). */
static unsigned theme_a_calls, theme_b_calls;
static IMP theme_b_saved;
static void theme_a_send_event(id self, SEL cmd, NSEvent *event) { theme_a_calls++; }
static void theme_b_send_event(id self, SEL cmd, NSEvent *event)
{
  theme_b_calls++;
  ((void (*)(id, SEL, NSEvent *))theme_b_saved)(self, cmd, event);
}
static void run_for(double seconds)
{
  [[NSRunLoop currentRunLoop] runUntilDate: [NSDate dateWithTimeIntervalSinceNow: seconds]];
}
static void send_marker_events(unsigned count)
{
  for (unsigned i = 0; i < count; i++)
    [NSApp sendEvent: [NSEvent otherEventWithType: NSApplicationDefined location: NSZeroPoint
      modifierFlags: 0 timestamp: 0 windowNumber: 0 context: nil subtype: 7 data1: 0 data2: 0]];
}
static int theme_race(void)
{
  Method m = class_getInstanceMethod([NSApplication class], @selector(sendEvent:));
  /* A: the replacement drops the hook and never calls it. */
  method_setImplementation(m, (IMP)theme_a_send_event);
  run_for(0.2);   /* The writer reconciles at least every 20 ms. */
  send_marker_events(3);
  /* B: the replacement saved the (reinstalled) hook as its original. */
  theme_b_saved = method_getImplementation(m);
  method_setImplementation(m, (IMP)theme_b_send_event);
  run_for(0.2);
  send_marker_events(3);
  printf("theme-race a_calls=%u b_calls=%u\n", theme_a_calls, theme_b_calls);
  return theme_a_calls == 3 && theme_b_calls == 3 ? 0 : 16;
}

int main(int argc, char **argv)
{
  @autoreleasepool
    {
      [NSApplication sharedApplication];
      int (*ready)(void) = dlsym(RTLD_DEFAULT, "gsp_agent_display_ready");
      BOOL enabled = getenv("GSP_DISPLAY") && atoi(getenv("GSP_DISPLAY"));
      uint64_t deadline = now_ns() + 5000000000ull;
      while (enabled && ready && !ready() && now_ns() < deadline) usleep(10000);
      if (enabled && (!ready || !ready())) return 10;
      Method baseMethod = class_getInstanceMethod([NSView class], @selector(displayRectIgnoringOpacity:inContext:));
      Dl_info info = {0}; dladdr((void *)method_getImplementation(baseMethod), &info);
      BOOL agentIMP = info.dli_fname && strstr(info.dli_fname, "libgsperf-display");
      if (agentIMP != enabled) return 11;
      if (!enabled && dlopen("libgsperf-display.so", RTLD_NOLOAD | RTLD_NOW)) return 15;
      if (argc > 1 && !strcmp(argv[1], "benchmark")) { benchmark(enabled); return 0; }
      if (argc > 1 && !strcmp(argv[1], "--theme-race")) return theme_race();
      PDStormWindow *window = [[PDStormWindow alloc] initWithContentRect: NSMakeRect(60,60,560,360)
        styleMask: NSTitledWindowMask | NSClosableWindowMask backing: NSBackingStoreBuffered defer: NO];
      window.title = @"Display Cycle deterministic storm";
      PDStormController *controller = [PDStormController new];
      NSButton *button = [[NSButton alloc] initWithFrame: NSMakeRect(20,285,260,36)];
      button.title = @"Trigger 35 invalidations"; button.target = controller; button.action = @selector(storm:);
      window.stormButton = button; [window.contentView addSubview: button];
      window.backgroundColor = [NSColor windowBackgroundColor];
      [window makeKeyAndOrderFront: nil];
      NSDate *until = [NSDate dateWithTimeIntervalSinceNow: 0.1];
      while (until.timeIntervalSinceNow > 0)
        {
          NSEvent *pending = [NSApp nextEventMatchingMask: NSAnyEventMask untilDate: until
            inMode: NSDefaultRunLoopMode dequeue: YES];
          if (pending) [NSApp sendEvent: pending];
        }
      [window displayIfNeeded];
      NSMutableArray *views = [NSMutableArray array];
      for (unsigned i = 0; i < 5; i++)
        {
          NSView *view = i == 4 ? [[PDSlowView alloc] initWithFrame: NSMakeRect(20 + i * 100,80,80,140)]
                               : [[PDStormView alloc] initWithFrame: NSMakeRect(20 + i * 100,80,80,140)];
          [window.contentView addSubview: view]; [views addObject: view];
        }
      controller.views = views;
      [window displayIfNeeded];
      unsigned fast0 = fast_draws, slow0 = slow_draws;
      NSEvent *event = [NSEvent otherEventWithType: NSApplicationDefined location: NSZeroPoint modifierFlags: 0
        timestamp: 0 windowNumber: window.windowNumber context: nil subtype: 0 data1: 0 data2: 0];
      uint64_t t = now_ns();
      [NSApp sendEvent: event];
      [window displayIfNeeded];
      uint64_t wall = now_ns() - t;
      if (fast_draws - fast0 != 4 || slow_draws - slow0 != 1) return 12;
      printf("storm fast=4 slow=1 invalidations=35 wall_ns=%llu begin_ns=%llu end_ns=%llu\n", (unsigned long long)wall, (unsigned long long)t, (unsigned long long)(t + wall));
      [controller storm: nil]; [window displayIfNeeded];
      if (fast_draws - fast0 != 8 || slow_draws - slow0 != 2) return 13;
      /* The screenshot is evidence only; counts and timings do not depend on
         it. Check the tool first: a failed NSTask launch raises, and an
         uncaught exception opens a modal panel nothing dismisses on Xvfb. */
      if (argc > 1 && ![[NSFileManager defaultManager] isExecutableFileAtPath: @"/usr/bin/import"])
        printf("screenshot skipped: /usr/bin/import (ImageMagick) not installed\n");
      else if (argc > 1)
        {
          NSTask *shot = [NSTask new]; shot.launchPath = @"/usr/bin/import";
          shot.arguments = @[@"-window", @"root", [NSString stringWithUTF8String: argv[1]]];
          @try { [shot launch]; [shot waitUntilExit]; }
          @catch (NSException *e) { fprintf(stderr, "screenshot launch failed: %s\n", e.reason.UTF8String); return 14; }
          if (shot.terminationStatus) return 14;
        }
      NSWindow *recovery = [[NSWindow alloc] initWithContentRect: NSMakeRect(680,60,160,160)
        styleMask: NSTitledWindowMask backing: NSBackingStoreBuffered defer: NO];
      [recovery orderFront: nil];
      PDThrowingView *thrower = [[PDThrowingView alloc] initWithFrame: NSMakeRect(0,0,80,80)];
      [recovery.contentView addSubview: thrower];
      BOOL caught = NO;
      @try { [recovery displayIfNeeded]; }
      @catch (NSException *exception) { caught = [exception.name isEqual: @"DisplayFixtureException"]; }
      if (!caught) return 16;
      [thrower setNeedsDisplay: YES]; [recovery displayIfNeeded];
      if (thrower.attempts != 2) return 17;
      printf("exception recovery attempts=2\n");
      printf("totals fast=%u slow=%u\n", fast_draws, slow_draws);
    }
  return 0;
}
