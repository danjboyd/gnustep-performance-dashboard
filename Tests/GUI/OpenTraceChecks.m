/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Exercise the actual delegate; observe the public API boundary without a
   sampler. Alerts must see a closed interval; cancelling must emit none. */
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import "Dashboard/PDAppController.h"
#import "Dashboard/PDTraceWindowController.h"
#import "Dashboard/PDInvestigationWindowController.h"
#import "Dashboard/PDDetailController.h"
#import "Dashboard/PDTrackRenderer.h"
#import "Dashboard/PDTimelineView.h"
#import "Dashboard/PDTheme.h"
#include <os/signpost.h>
#include <GSPerformance/gsp_format.h>
#include <stdarg.h>
#include <string.h>

/* The least share of the workers' sleeping samples that the hover must name
   as lock (Thread States check).  */
#ifndef PD_HOVER_MIN_LOCK_SHARE
#define PD_HOVER_MIN_LOCK_SHARE 0.10
#endif

static unsigned checks, begins, ends, alerts;
static os_signpost_id_t nextID, activeID;
static const char *lastOutcome;
static NSString *lastAlertMessage;

/* The trace reader's realloc, replaceable by tests (GSPTrace.m).  */
extern void *(*GSPTraceGrowRealloc)(void *ptr, size_t size);
static void *failGrow(void *ptr, size_t size) { return NULL; }

static void check(BOOL condition, NSString *name)
{
  if (!condition) { NSLog(@"FAIL: %@", name); exit(1); }
  checks++; NSLog(@"ok: %@", name);
}

gsp_log_t gsp_log_create(const char *subsystem, const char *category)
{
  check(strcmp(subsystem, "org.gnustep.PerformanceDashboard") == 0
    && strcmp(category, "PointsOfInterest") == 0, @"stable signpost log identity");
  return (gsp_log_t)(uintptr_t)1;
}
gsp_signpost_id_t gsp_signpost_id_generate(gsp_log_t log) { return ++nextID; }
void gsp_signpost_emit(gsp_log_t log, int kind, gsp_signpost_id_t spid,
                      const char *name, const char *format, ...)
{
  check(strcmp(name, "OpenTrace") == 0, @"OpenTrace interval name");
  if (kind == 1)
    {
      check(activeID == 0 && spid != 0, @"unique non-overlapping interval begin");
      activeID = spid; begins++;
    }
  else
    {
      check(kind == 2 && activeID == spid, @"matching interval end");
      va_list ap; va_start(ap, format); lastOutcome = va_arg(ap, const char *); va_end(ap);
      activeID = 0; ends++;
    }
}

NSInteger NSRunAlertPanel(NSString *title, NSString *message, NSString *def,
                         NSString *alt, NSString *other, ...)
{
  check(activeID == 0 && begins == ends, @"error interval ends before the alert");
  va_list ap;
  va_start(ap, other);
  lastAlertMessage = [[NSString alloc] initWithFormat: message arguments: ap];
  va_end(ap);
  alerts++; return NSOKButton;
}

static NSInteger cancelPanel(id self, SEL cmd, id directory, id file, id types)
{ return NSCancelButton; }
static id throwDuringOpen(id self, SEL cmd, id path, id completion)
{ [NSException raise: @"OpenTraceCheck" format: @"reader exception"]; return nil; }
@interface PDInvestigationWindowController (OpenTraceChecks)
- (void) refresh: (id)sender;
@end
static void throwDuringRefresh(id self, SEL cmd)
{ [NSException raise: @"OpenTraceCheck" format: @"refresh exception"]; }

static IMP originalRead;
static NSCondition *readGate;
static BOOL releasedReader, readerWasOnMain, heartbeatRan;
@interface LoadHeartbeat : NSObject
- (void) releaseReader: (id)sender;
@end
@implementation LoadHeartbeat
- (void) releaseReader: (id)sender
{
  [readGate lock];
  heartbeatRan = YES;
  releasedReader = YES;
  [readGate broadcast];
  [readGate unlock];
}
@end
static id gatedRead(id receiver, SEL selector, id path, NSError **error)
{
  [readGate lock];
  readerWasOnMain = [NSThread isMainThread];
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: 10];
  while (!releasedReader && [deadline timeIntervalSinceNow] > 0)
    [readGate waitUntilDate: deadline];
  [readGate unlock];
  return ((id (*)(id, SEL, id, NSError **))originalRead)(receiver, selector, path, error);
}

/* Live reads (v0.1.19 R1): the window's timer and recorder callbacks.  */
@interface PDTraceWindowController (LiveChecks)
- (void) tick: (NSTimer *)timer;
- (void) recorder: (GSPRecorder *)recorder didFinishWithError: (NSError *)error;
- (void) saveTraceAs: (id)sender;
- (BOOL) validateMenuItem: (NSMenuItem *)item;
@end

/* A copy of the sample whose stream holds only its header and the first
   half of its records (no END), as a live recording would. *full gets the
   whole stream, *mid the end of 50 more records.  */
static NSString *
liveCopy(NSString *sample, NSString *name, NSString **stream, NSData **full, NSUInteger *mid)
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent: name];
  [fm removeItemAtPath: dir error: NULL];
  [fm copyItemAtPath: sample toPath: dir error: NULL];
  for (NSString *f in [fm contentsOfDirectoryAtPath: dir error: NULL])
    if ([f hasPrefix: @"events-"] && [f hasSuffix: @".bin"])
      *stream = [dir stringByAppendingPathComponent: f];
  NSData *bytes = [NSData dataWithContentsOfFile: *stream];
  const uint8_t *b = [bytes bytes];
  NSUInteger length = [bytes length], off = ((const gsp_file_header *)b)->header_size;
  NSMutableArray *ends = [NSMutableArray array];
  while (off + sizeof(gsp_record) <= length)
    {
      const gsp_record *r = (const gsp_record *)(b + off);
      if (r->type == GSP_REC_END || r->size < sizeof(gsp_record) || off + r->size > length)
        break;
      off += r->size;
      [ends addObject: @(off)];
    }
  NSUInteger half = [ends count] / 2;
  check([ends count] > 200, @"the sample stream has records to split");
  *full = bytes;
  *mid = [ends[half + 50] unsignedIntegerValue];
  [[bytes subdataWithRange: NSMakeRange(0, [ends[half] unsignedIntegerValue])]
    writeToFile: *stream atomically: NO];
  return dir;
}

static NSString *saveDestination;
static NSInteger acceptSavePanel(id self, SEL cmd, id directory, id file)
{ return NSOKButton; }
static id savePanelFilename(id self, SEL cmd) { return saveDestination; }

static void waitForEnds(unsigned count)
{
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: 10];
  while (ends < count && [deadline timeIntervalSinceNow] > 0)
    [[NSRunLoop currentRunLoop] runUntilDate: [NSDate dateWithTimeIntervalSinceNow: .01]];
  check(ends == count, @"asynchronous load completes on the main run loop");
}


/* Layout at a small screen (PD_OPEN_TRACE_LAYOUT_TRACE): the trace window,
   opened as the app opens it, fits the screen, and every shown control of
   the detail pane (view and thread menus, options row, filter field) is
   drawn whole: not clipped by its ancestors and on the screen.  Returns
   NO with the offenders in *why.  */
static BOOL detailControlsFullyVisible(PDTraceWindowController *w, NSString **why)
{
  NSMutableArray *bad = [NSMutableArray array];
  NSWindow *window = w.window;
  NSRect screen = [[window screen] ?: [NSScreen mainScreen] frame];
  NSRect content = [window contentRectForFrameRect: window.frame];
  if (!NSContainsRect(screen, content))
    [bad addObject: [NSString stringWithFormat: @"window content %@ is not inside the screen %@",
      NSStringFromRect(content), NSStringFromRect(screen)]];
  PDDetailController *detail = [w valueForKey: @"_detail"];
  NSArray *names = @[ @"_mode", @"_threads", @"_separate", @"_invert", @"_hideSystem",
                      @"_flatten", @"_top", @"_hideKnown", @"_search" ];
  NSArray *required = @[ @"_mode", @"_threads", @"_separate", @"_invert", @"_hideSystem", @"_flatten", @"_top" ];
  NSUInteger shown = 0;
  for (NSString *name in names)
    {
      NSView *control = [detail valueForKey: name];
      if (control == nil || [control isHiddenOrHasHiddenAncestor])
        {
          if ([required containsObject: name])
            [bad addObject: [NSString stringWithFormat: @"%@ hidden", name]];
          continue;
        }
      shown++;
      NSRect bounds = [control bounds], visible = [control visibleRect];
      NSRect onWindow = [control convertRect: bounds toView: nil];
      NSRect onScreen = NSOffsetRect(onWindow, NSMinX(content), NSMinY(content));
      if (!NSEqualRects(NSIntegralRect(visible), NSIntegralRect(bounds)))
        [bad addObject: [NSString stringWithFormat: @"%@ clipped: %.0f x %.0f of %.0f x %.0f visible",
          name, NSWidth(visible), NSHeight(visible), NSWidth(bounds), NSHeight(bounds)]];
      else if (!NSContainsRect(screen, NSIntegralRect(onScreen)))
        [bad addObject: [NSString stringWithFormat: @"%@ off the screen at %@", name, NSStringFromRect(onScreen)]];
    }
  *why = [NSString stringWithFormat: @"screen %.0fx%.0f, window content %.0fx%.0f, %lu controls shown%@%@",
    NSWidth(screen), NSHeight(screen), NSWidth(content), NSHeight(content), (unsigned long)shown,
    bad.count ? @"; " : @"", [bad componentsJoinedByString: @"; "]];
  return bad.count == 0;
}

int main(int argc, const char **argv)
{
  @autoreleasepool
    {
      [NSApplication sharedApplication];
      PDAppController *controller = [PDAppController new];
      /* Layout mode: one check, then exit (the script runs it at 1280x800
         in both themes, on traces with few and many Thread States lanes).  */
      const char *layout = getenv("PD_OPEN_TRACE_LAYOUT_TRACE");
      if (layout && *layout)
        {
          NSError *error = nil;
          PDTraceWindowController *w = [[PDTraceWindowController alloc]
            initWithTracePath: [NSString stringWithUTF8String: layout] error: &error];
          if (w == nil) { NSLog(@"FAIL: layout trace does not open: %@", error); exit(1); }
          [w showWindow: nil];
          [[w window] display];
          [[NSRunLoop currentRunLoop] runUntilDate: [NSDate dateWithTimeIntervalSinceNow: .5]];
          [[w window] display];
          NSString *why = nil, *zoomedWhy = nil;
          BOOL ok = detailControlsFullyVisible(w, &why);
          /* And filling the screen, as a user at 1280x800 sizes it.  */
          NSRect saved = [[w window] frame];
          [[w window] setFrame: [[[w window] screen] ?: [NSScreen mainScreen] visibleFrame] display: YES];
          [[NSRunLoop currentRunLoop] runUntilDate: [NSDate dateWithTimeIntervalSinceNow: .3]];
          [[w window] display];
          BOOL zoomedOK = detailControlsFullyVisible(w, &zoomedWhy);
          [[w window] setFrame: saved display: YES];
          why = [NSString stringWithFormat: @"as opened: %@; filling the screen: %@", why, zoomedWhy];
          ok = ok && zoomedOK;
          const char *png = getenv("PD_OPEN_TRACE_LAYOUT_PNG");
          if (png && *png)
            {
              NSView *view = w.window.contentView;
              [view lockFocus];
              NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithFocusedViewRect: view.bounds];
              [view unlockFocus];
              [[rep representationUsingType: NSPNGFileType properties: @{}]
                writeToFile: [NSString stringWithUTF8String: png] atomically: YES];
            }
          printf("%s: trace window detail controls fully visible (%s)\n", ok ? "ok" : "FAIL", [why UTF8String]);
          exit(ok ? 0 : 1);
        }
      NSString *sample = [NSString stringWithUTF8String: getenv("PD_OPEN_TRACE_SAMPLE")];
      readGate = [NSCondition new];
      Method read = class_getClassMethod([GSPTrace class], @selector(traceWithPath:error:));
      originalRead = method_setImplementation(read, (IMP)gatedRead);
      LoadHeartbeat *heartbeat = [LoadHeartbeat new];
      check([controller openTraceAtPath: sample], @"actual sample reader succeeds");
      PDTraceWindowController *opening = [[controller valueForKey: @"windows"] lastObject];
      check(opening.isLoading, @"loading window and progress are available before parsing finishes");
      [NSTimer scheduledTimerWithTimeInterval: .05 target: heartbeat
                                     selector: @selector(releaseReader:) userInfo: nil repeats: NO];
      waitForEnds(1);
      method_setImplementation(read, originalRead);
      check(heartbeatRan && !readerWasOnMain && !opening.isLoading,
        @"main-loop heartbeat runs while the trace reader is blocked on its worker");
      check(begins == 1 && ends == 1 && strcmp(lastOutcome, "success") == 0,
        @"successful open emits one balanced success interval");
      check([controller openTraceAtPath: [sample stringByAppendingPathComponent: @"missing.gstrace"]],
        @"missing trace request accepted for asynchronous reading");
      waitForEnds(2);
      check(begins == 2 && ends == 2 && alerts == 1 && strcmp(lastOutcome, "error") == 0,
        @"failed open emits one balanced error interval");

      Method modal = class_getInstanceMethod([NSOpenPanel class],
        @selector(runModalForDirectory:file:types:));
      IMP original = method_setImplementation(modal, (IMP)cancelPanel);
      @try { [controller openTrace: nil]; }
      @finally { method_setImplementation(modal, original); }
      check(begins == 2 && ends == 2 && activeID == 0,
        @"cancelled file selection emits no interval");

      Method reader = class_getInstanceMethod([PDTraceWindowController class],
        @selector(initForLoadingTraceAtPath:completion:));
      original = method_setImplementation(reader, (IMP)throwDuringOpen);
      BOOL caught = NO;
      @try { [controller openTraceAtPath: sample]; }
      @catch (NSException *exception) { caught = [exception.name isEqual: @"OpenTraceCheck"]; }
      @finally { method_setImplementation(reader, original); }
      check(caught && begins == 3 && ends == 3 && activeID == 0
        && strcmp(lastOutcome, "error") == 0, @"exception unwinding closes its interval");
      readGate = [NSCondition new];
      releasedReader = NO;
      method_setImplementation(read, (IMP)gatedRead);
      __block BOOL closedCompleted = NO;
      PDTraceWindowController *closed = [[PDTraceWindowController alloc]
        initForLoadingTraceAtPath: sample completion: ^(BOOL success, NSError *error) {
          check([NSThread isMainThread] && !success && error == nil,
            @"closing during loading completes once without an error alert");
          closedCompleted = YES;
        }];
      [[closed window] close];
      [heartbeat releaseReader: nil];
      NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: 10];
      while (!closedCompleted && [deadline timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runUntilDate: [NSDate dateWithTimeIntervalSinceNow: .01]];
      method_setImplementation(read, originalRead);
      check(closedCompleted && !closed.isLoading,
        @"closed loading window does not publish the worker's completed model");
      /* A trace that runs out of memory while it is read is reported in
         the Cannot Open Trace alert; the app keeps running.  */
      {
        void *(*savedGrow)(void *, size_t) = GSPTraceGrowRealloc;
        unsigned alertsBefore = alerts;
        GSPTraceGrowRealloc = failGrow;
        check([controller openTraceAtPath: sample],
          @"out-of-memory trace request accepted for asynchronous reading");
        waitForEnds(4);
        GSPTraceGrowRealloc = savedGrow;
        check(alerts == alertsBefore + 1 && strcmp(lastOutcome, "error") == 0
          && [lastAlertMessage hasPrefix: @"Not enough memory to read the trace"],
          [NSString stringWithFormat: @"trace read out of memory: one error alert saying so (%@)",
                    lastAlertMessage]);
      }
      /* A live recording whose stream turns corrupt after more records
         arrive (v0.1.19 R1): the window stops reading it, says so once,
         detaches the poisoned model and stays up.  */
      {
        NSString *stream = nil;
        NSData *full = nil;
        NSUInteger mid = 0;
        NSString *live = liveCopy(sample, @"pd-live-corrupt.gstrace", &stream, &full, &mid);
        PDTraceWindowController *w = [[PDTraceWindowController alloc]
          initWithTracePath: live error: NULL];
        GSPTrace *before = [w valueForKey: @"_trace"];
        check(w != nil && before != nil && !before.poisoned
              && !before.targetProcess.finishedCleanly, @"live trace: its first half opens");
        NSMutableData *grown = [[full subdataWithRange: NSMakeRange(0, mid)] mutableCopy];
        struct { gsp_record r; gsp_frames_payload fp; uint64_t frame; } bad;
        memset(&bad, 0, sizeof(bad));
        bad.r.type = GSP_REC_STACK;
        bad.r.size = sizeof(bad);
        bad.r.time = before.targetProcess.endTime;
        bad.r.tid = (uint32_t)before.targetProcess.pid;
        bad.r.aux = 0x80000000u;
        bad.fp.count = 1;
        bad.frame = 0x1000;
        [grown appendBytes: &bad length: sizeof(bad)];
        [grown writeToFile: stream atomically: NO];
        unsigned alertsBefore = alerts;
        NSString *raised = nil;
        @try { [w tick: nil]; [w tick: nil]; [w tick: nil]; }
        @catch (NSException *e) { raised = [[e name] copy]; }
        check(raised == nil, [NSString stringWithFormat:
          @"live trace: a corrupt record after others raises nothing (%@)", raised]);
        PDTrackRenderer *renderer = [w valueForKey: @"_renderer"];
        check(before.poisoned && [w valueForKey: @"_trace"] == nil && renderer.trace == nil
              && renderer.process == nil && [[w valueForKey: @"_mainSplit"] isHidden],
          @"live trace: the poisoned model is detached before anything reads it");
        check(alerts == alertsBefore + 1
              && [lastAlertMessage rangeOfString: @"could not be read completely"].location != NSNotFound
              && [lastAlertMessage rangeOfString: @"is corrupt"].location != NSNotFound,
          [NSString stringWithFormat: @"live trace: reported once, saying why (%@)", lastAlertMessage]);
        check([[[w valueForKey: @"_statusLabel"] stringValue]
                rangeOfString: @"could not be read completely; reopen it"].location != NSNotFound
              && w.unreadableMessage != nil,
          [NSString stringWithFormat: @"live trace: the status bar keeps saying so (%@)",
            [[w valueForKey: @"_statusLabel"] stringValue]]);
        /* The finished recording can't be read for another reason (here
           its bundle has gone): the window says so and stays detached.  */
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *moved = [live stringByAppendingString: @".moved"];
        [fm removeItemAtPath: moved error: NULL];
        [fm moveItemAtPath: live toPath: moved error: NULL];
        raised = nil;
        @try { [w recorder: nil didFinishWithError: nil]; }
        @catch (NSException *e) { raised = [[e name] copy]; }
        NSString *status = [[w valueForKey: @"_statusLabel"] stringValue];
        check(raised == nil && [w valueForKey: @"_trace"] == nil
              && [[w valueForKey: @"_mainSplit"] isHidden] && alerts == alertsBefore + 1
              && [status hasPrefix: @"The finished recording could not be read: "]
              && [status rangeOfString: @"is not a trace bundle"].location != NSNotFound,
          [NSString stringWithFormat: @"a finished recording that can't be read for another reason is "
            @"named in the status bar, nothing reads a nil trace (%@; %@)", raised, status]);
        [fm moveItemAtPath: moved toPath: live error: NULL];
        @try { [w recorder: nil didFinishWithError: nil]; }
        @catch (NSException *e) { raised = [[e name] copy]; }
        check(raised == nil && [w valueForKey: @"_trace"] == nil && alerts == alertsBefore + 1
              && [[w valueForKey: @"_mainSplit"] isHidden],
          @"the finished recording still corrupt: stays detached, not reported again");
        /* Save keeps the raw recording without reading it back.  */
        saveDestination = [NSTemporaryDirectory() stringByAppendingPathComponent:
          @"pd-live-corrupt-saved.gstrace"];
        [fm removeItemAtPath: saveDestination error: NULL];
        Method run = class_getInstanceMethod([NSSavePanel class], @selector(runModalForDirectory:file:));
        Method name = class_getInstanceMethod([NSSavePanel class], @selector(filename));
        IMP originalRun = method_setImplementation(run, (IMP)acceptSavePanel);
        IMP originalName = method_setImplementation(name, (IMP)savePanelFilename);
        NSMenuItem *saveItem = [[NSMenuItem alloc] initWithTitle: @"Save"
          action: @selector(saveTraceAs:) keyEquivalent: @""];
        BOOL enabled = [w validateMenuItem: saveItem];
        @try { [w saveTraceAs: nil]; }
        @catch (NSException *e) { raised = [[e name] copy]; }
        @finally
          {
            method_setImplementation(run, originalRun);
            method_setImplementation(name, originalName);
          }
        NSData *savedStream = [NSData dataWithContentsOfFile:
          [saveDestination stringByAppendingPathComponent: [stream lastPathComponent]]];
        check(enabled && raised == nil && [w valueForKey: @"_trace"] == nil
              && [w.tracePath isEqual: saveDestination] && alerts == alertsBefore + 1
              && [savedStream isEqual: [NSData dataWithContentsOfFile: stream]]
              && [fm fileExistsAtPath: [saveDestination stringByAppendingPathComponent: @"Info.plist"]],
          [NSString stringWithFormat: @"Save keeps an unreadable recording as it is, without reading it (%@)",
            raised]);
        [[w window] close];
      }
      /* Out of memory on a live reload: the same, with the reason; with
         memory back, the finished recording read afresh is attached, and
         saving it reads the copy, keeping the model when that fails.  */
      {
        NSString *stream = nil;
        NSData *full = nil;
        NSUInteger mid = 0;
        NSString *live = liveCopy(sample, @"pd-live-oom.gstrace", &stream, &full, &mid);
        PDTraceWindowController *w = [[PDTraceWindowController alloc]
          initWithTracePath: live error: NULL];
        GSPTrace *before = [w valueForKey: @"_trace"];
        [full writeToFile: stream atomically: NO];
        unsigned alertsBefore = alerts;
        NSString *raised = nil;
        void *(*savedGrow)(void *, size_t) = GSPTraceGrowRealloc;
        GSPTraceGrowRealloc = failGrow;
        @try { [w tick: nil]; }
        @catch (NSException *e) { raised = [[e name] copy]; }
        @finally { GSPTraceGrowRealloc = savedGrow; }
        @try { [w tick: nil]; }
        @catch (NSException *e) { raised = [[e name] copy]; }
        check(raised == nil && before.poisoned && [w valueForKey: @"_trace"] == nil
              && [[w valueForKey: @"_mainSplit"] isHidden],
          [NSString stringWithFormat: @"live reload out of memory: no exception, model detached (%@)", raised]);
        check(alerts == alertsBefore + 1
              && [lastAlertMessage rangeOfString: @"Not enough memory to read the trace"].location != NSNotFound,
          [NSString stringWithFormat: @"live reload out of memory: reported once, saying so (%@)",
            lastAlertMessage]);
        [w recorder: nil didFinishWithError: nil];
        GSPTrace *fresh = [w valueForKey: @"_trace"];
        PDTrackRenderer *renderer = [w valueForKey: @"_renderer"];
        check(fresh != nil && fresh != before && !fresh.poisoned
              && fresh.targetProcess.finishedCleanly && renderer.trace == fresh
              && ![[w valueForKey: @"_mainSplit"] isHidden] && w.unreadableMessage == nil
              && alerts == alertsBefore + 1,
          @"with memory back, only a fresh valid model is attached when the recording finishes");

        /* Save: the copy is read afresh; out of memory keeps the model.  */
        saveDestination = [NSTemporaryDirectory() stringByAppendingPathComponent:
          @"pd-live-saved.gstrace"];
        [[NSFileManager defaultManager] removeItemAtPath: saveDestination error: NULL];
        Method run = class_getInstanceMethod([NSSavePanel class], @selector(runModalForDirectory:file:));
        Method name = class_getInstanceMethod([NSSavePanel class], @selector(filename));
        IMP originalRun = method_setImplementation(run, (IMP)acceptSavePanel);
        IMP originalName = method_setImplementation(name, (IMP)savePanelFilename);
        raised = nil;
        GSPTraceGrowRealloc = failGrow;
        @try { [w saveTraceAs: nil]; }
        @catch (NSException *e) { raised = [[e name] copy]; }
        @finally
          {
            GSPTraceGrowRealloc = savedGrow;
            method_setImplementation(run, originalRun);
            method_setImplementation(name, originalName);
          }
        check(raised == nil && [w valueForKey: @"_trace"] == fresh && !fresh.poisoned
              && [w.tracePath isEqual: saveDestination] && alerts == alertsBefore + 1
              && [[NSFileManager defaultManager] fileExistsAtPath: saveDestination],
          [NSString stringWithFormat: @"saving reads the copy; out of memory keeps the model shown (%@)",
            raised]);
        [[w window] close];
      }
      /* Investigation -refresh: catches out-of-memory exceptions and
         rethrows the rest; a rethrown one reaches the outer handler intact
         (with -fobjc-arc-exceptions, as the Dashboard is built).  */
      {
        GSPTrace *t = [GSPTrace traceWithPath: sample error: NULL];
        PDInvestigationWindowController *inv = [[PDInvestigationWindowController alloc]
          initWithTrace: t process: t.targetProcess generations: YES start: 0 end: 0];
        Method show = class_getInstanceMethod([PDInvestigationWindowController class],
          @selector(showGeneration));
        IMP originalShow = method_setImplementation(show, (IMP)throwDuringRefresh);
        NSString *reason = nil;
        @autoreleasepool
          {
            @try { [inv refresh: nil]; }
            @catch (NSException *exception)
              {
                if ([exception.name isEqual: @"OpenTraceCheck"])
                  reason = [exception.reason copy];
              }
            @finally { method_setImplementation(show, originalShow); }
          }
        check(inv != nil && [reason isEqual: @"refresh exception"],
          @"Investigation refresh rethrows an exception that is not out of memory, intact");
        [inv close];
      }
      /* Threads renamed after they started (-[NSThread setName:]) show
         under their new names in the thread menu (v0.1.11 rename records). */
      const char *renamed = getenv("PD_OPEN_TRACE_RENAMED");
      if (renamed && *renamed)
        {
          NSError *error = nil;
          PDTraceWindowController *named = [[PDTraceWindowController alloc]
            initWithTracePath: [NSString stringWithUTF8String: renamed] error: &error];
          NSPopUpButton *menu = [[named valueForKey: @"_detail"] valueForKey: @"_threads"];
          NSArray *titles = [menu itemTitles];
          /* Every worker, not just some: a rename can reach the stream
             before the thread's registration and must still win. */
          const char *expected = getenv("PD_OPEN_TRACE_RENAMED_WORKERS");
          NSUInteger workers = 0, unnamed = 0, want = expected ? (NSUInteger)atoi(expected) : 3;
          for (NSString *title in titles)
            {
              if ([title hasPrefix: @"http-worker-"]) workers++;
              if ([title hasPrefix: @"httpish "]) unnamed++;
            }
          check(named != nil && workers == want && unnamed == 0,
            [NSString stringWithFormat: @"renamed threads appear by name in the thread menu (%@)",
              [titles componentsJoinedByString: @", "]]);
          /* The call tree's filter field keeps clear of the thread menu in
             a narrow pane, shrinking first and hiding when too narrow. */
          PDDetailController *detail = [named valueForKey: @"_detail"];
          NSView *search = [detail valueForKey: @"_search"];
          CGFloat widths[] = {760, 555, 420};
          NSMutableArray *bad = [NSMutableArray array];
          for (int i = 0; i < 3; i++)
            {
              [detail.view setFrameSize: NSMakeSize(widths[i], NSHeight([detail.view frame]))];
              NSRect sf = [search frame];
              BOOL clear = NSMinX(sf) >= NSMaxX([menu frame]) + 8
                && fabs(NSMaxX(sf) - (widths[i] - 6)) < 0.5;
              BOOL ok = i == 0 ? (clear && ![search isHidden] && NSWidth(sf) == 220)
                : i == 1 ? (clear && ![search isHidden] && NSWidth(sf) < 220)
                : [search isHidden];
              if (!ok)
                [bad addObject: [NSString stringWithFormat: @"width %.0f: field x %.0f, %.0f wide, hidden %d; menu ends %.0f",
                  widths[i], NSMinX(sf), NSWidth(sf), [search isHidden], NSMaxX([menu frame])]];
            }
          check([bad count] == 0,
            [NSString stringWithFormat: @"call tree filter field clears the thread menu in a narrow pane (%@)",
              [bad count] ? [bad componentsJoinedByString: @"; "] : @"760, 555, 420 px"]);
          /* The option checkboxes wrap instead of running off the pane, and
             the table starts below the last row of them.  */
          NSArray *options = @[ [detail valueForKey: @"_separate"], [detail valueForKey: @"_invert"],
            [detail valueForKey: @"_hideSystem"], [detail valueForKey: @"_flatten"], [detail valueForKey: @"_top"] ];
          NSView *scroll = [detail valueForKey: @"_scroll"];
          [bad removeAllObjects];
          for (int i = 0; i < 3; i++)
            {
              [detail.view setFrameSize: NSMakeSize(widths[i], NSHeight([detail.view frame]))];
              CGFloat lowest = CGFLOAT_MAX;
              for (NSUInteger j = 0; j < [options count]; j++)
                {
                  NSRect f = [options[j] frame];
                  if ([options[j] isHidden] || NSMaxX(f) > widths[i] - 8 + 0.5)
                    [bad addObject: [NSString stringWithFormat: @"width %.0f: %@ hidden %d, ends %.0f",
                      widths[i], [options[j] title], [options[j] isHidden], NSMaxX(f)]];
                  for (NSUInteger k = 0; k < j; k++)
                    if (NSIntersectsRect(f, [options[k] frame]))
                      [bad addObject: [NSString stringWithFormat: @"width %.0f: %@ overlaps %@",
                        widths[i], [options[j] title], [options[k] title]]];
                  lowest = MIN(lowest, NSMinY(f));
                }
              if (NSMaxY([scroll frame]) > lowest + 0.5)
                [bad addObject: [NSString stringWithFormat: @"width %.0f: table top %.0f above options at %.0f",
                  widths[i], NSMaxY([scroll frame]), lowest]];
            }
          NSTextField *status = [detail valueForKey: @"_status"];
          check([[status stringValue] length] > 0
            && [[status toolTip] isEqual: [status stringValue]]
            && [[status cell] lineBreakMode] == NSLineBreakByTruncatingTail,
            [NSString stringWithFormat: @"detail status line ends in an ellipsis and has its full text as tooltip (%@)",
              [status stringValue]]);
          check([bad count] == 0,
            [NSString stringWithFormat: @"call tree options wrap inside a narrow pane (%@)",
              [bad count] ? [bad componentsJoinedByString: @"; "] : @"760, 555, 420 px"]);
          /* A narrow pane at the 160 px minimum height: the options can't
             all wrap, so they stop wrapping while the table keeps a
             non-negative height below them.  */
          NSSize keep = [detail.view frame].size;
          [detail.view setFrameSize: NSMakeSize(200, 160)];
          CGFloat lowestOption = CGFLOAT_MAX;
          for (NSButton *o in options)
            if (![o isHidden]) lowestOption = MIN(lowestOption, NSMinY([o frame]));
          NSRect sf = [scroll frame];
          check(NSHeight(sf) >= 0 && NSMaxY(sf) <= lowestOption + 0.5,
            [NSString stringWithFormat: @"200 x 160 detail pane: table height %.0f >= 0, top %.0f below the options at %.0f",
              NSHeight(sf), NSMaxY(sf), lowestOption]);
          [detail.view setFrameSize: keep];
          [[named window] close];
        }
      /* Thread States lane: sleeping time coloured by wait kind, a legend,
         a hover description, and a bounded redraw. */
      const char *states = getenv("PD_OPEN_TRACE_STATES");
      if (states && *states)
        {
          NSError *error = nil;
          PDTraceWindowController *w = [[PDTraceWindowController alloc]
            initWithTracePath: [NSString stringWithUTF8String: states] error: &error];
          PDTrackRenderer *renderer = [w valueForKey: @"_renderer"];
          PDTimelineView *timeline = [w valueForKey: @"_timeline"];
          NSArray *tracks = renderer.trackIdentifiers;
          NSUInteger header = [tracks indexOfObject: @"states"];
          NSInteger worker = -1, client = -1;
          for (NSUInteger i = 0; i < tracks.count; i++)
            {
              NSString *title = [renderer timeline: timeline titleOfTrack: i];
              if ([tracks[i] hasPrefix: @"states:"] && [title rangeOfString: @"http-worker-0"].location != NSNotFound) worker = (NSInteger)i;
              if ([tracks[i] hasPrefix: @"states:"] && [title rangeOfString: @"load-client-0"].location != NSNotFound) client = (NSInteger)i;
            }
          check(w != nil && header != NSNotFound && worker >= 0 && client >= 0
                && [[renderer timeline: timeline titleOfTrack: header] isEqual: @"Thread States"]
                && [[renderer timeline: timeline subtitleOfTrack: header] isEqual: @"sleeping split by wait kind"],
            @"Thread States lane with a legend row and one row per thread");
          /* Hover text names the wait kind: the workers' lock, the clients' sockets. */
          NSCountedSet *workerKinds = [NSCountedSet set], *clientKinds = [NSCountedSet set];
          for (double t = 0.05; t < timeline.duration; t += 0.003)
            {
              NSString *a = [renderer timeline: timeline describeTrack: (NSUInteger)worker atTime: t];
              NSString *b = [renderer timeline: timeline describeTrack: (NSUInteger)client atTime: t];
              if (a) [workerKinds addObject: [[a componentsSeparatedByString: @" ("] firstObject]];
              if (b) [clientKinds addObject: [[b componentsSeparatedByString: @" ("] firstObject]];
            }
          NSString *(^top)(NSCountedSet *) = ^NSString *(NSCountedSet *set) {
            NSString *best = nil;
            for (NSString *k in set) if (!best || [set countForObject: k] > [set countForObject: best]) best = k;
            return best;
          };
          /* The workers' /db requests wait on the lock, but their /file requests
             wait in openat and read, and on a slow disk those can be the larger
             part.  So the worker row is judged by the lock's share of its
             sleeping samples, not by which kind is the largest. */
          NSUInteger workerSleeping = 0, workerLock = 0;
          for (NSString *k in workerKinds)
            {
              if ([k hasPrefix: @"sleeping: "]) workerSleeping += [workerKinds countForObject: k];
              if ([k hasPrefix: @"sleeping: lock"]) workerLock += [workerKinds countForObject: k];
            }
          double lockShare = workerSleeping ? (double)workerLock / workerSleeping : 0;
          NSArray *byCount = [[workerKinds allObjects] sortedArrayUsingComparator: ^NSComparisonResult (NSString *x, NSString *y) {
            NSUInteger cx = [workerKinds countForObject: x], cy = [workerKinds countForObject: y];
            return cx > cy ? NSOrderedAscending : cx < cy ? NSOrderedDescending : [x compare: y];
          }];
          NSMutableArray *breakdown = [NSMutableArray array];
          for (NSString *k in byCount)
            [breakdown addObject: [NSString stringWithFormat: @"%@ %lu", k, (unsigned long)[workerKinds countForObject: k]]];
          check(lockShare >= PD_HOVER_MIN_LOCK_SHARE && [top(clientKinds) hasPrefix: @"sleeping: socket/poll"],
            [NSString stringWithFormat: @"hover names the wait kind (worker lock %.0f%% of %lu sleeping samples, at least %.0f%%: %@; client mostly %@)",
              100 * lockShare, (unsigned long)workerSleeping, 100 * PD_HOVER_MIN_LOCK_SHARE,
              [breakdown componentsJoinedByString: @", "], top(clientKinds)]);
          /* Pixels: the worker row shows the lock colour, the client row the socket colour. */
          [[w window] setFrame: NSMakeRect(0, 0, 1200, 880) display: YES];
          [[w window] orderFront: nil];
          [timeline zoomToFit: nil];
          [[w window] display];
          NSUInteger (^countColour)(NSInteger, NSColor *) = ^NSUInteger (NSInteger track, NSColor *want) {
            CGFloat y = [PDTimelineView rulerHeight];
            for (NSInteger i = 0; i < track; i++) y += [renderer timeline: timeline heightOfTrack: (NSUInteger)i];
            CGFloat h = [renderer timeline: timeline heightOfTrack: (NSUInteger)track];
            [timeline scrollToTrack: (NSUInteger)track];
            [[w window] display];
            y -= timeline.trackOffset;
            NSRect visible = [timeline visibleRect];
            [timeline lockFocus];
            [timeline drawRect: visible];
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithFocusedViewRect: visible];
            [timeline unlockFocus];
            if (getenv("PD_OPEN_TRACE_STATES_PNG") && track == worker)
              [[rep representationUsingType: NSPNGFileType properties: @{}]
                writeToFile: [NSString stringWithUTF8String: getenv("PD_OPEN_TRACE_STATES_PNG")] atomically: YES];
            NSColor *c = [want colorUsingColorSpaceName: NSCalibratedRGBColorSpace];
            NSUInteger hits = 0;
            NSInteger row = (NSInteger)(y - NSMinY(visible) + h / 2);
            if (row < 0 || row >= rep.pixelsHigh)
              return (NSUInteger)0;
            for (NSInteger x = (NSInteger)[PDTimelineView headerWidth]; x < rep.pixelsWide; x++)
              {
                NSColor *p = [[rep colorAtX: x y: row] colorUsingColorSpaceName: NSCalibratedRGBColorSpace];
                if (fabs(p.redComponent - c.redComponent) < 0.04 && fabs(p.greenComponent - c.greenComponent) < 0.04
                    && fabs(p.blueComponent - c.blueComponent) < 0.04)
                  hits++;
              }
            return hits;
          };
          NSUInteger lockPixels = countColour(worker, [PDTheme threadStateColor: PDStateFirstWait + [GSPWaitCategories() indexOfObject: @"lock"]]);
          NSUInteger socketPixels = countColour(client, [PDTheme threadStateColor: PDStateFirstWait + [GSPWaitCategories() indexOfObject: @"socket/poll"]]);
          check(lockPixels > 50 && socketPixels > 50,
            [NSString stringWithFormat: @"rows are coloured by wait kind (%lu lock px on a worker, %lu socket px on a client)",
              (unsigned long)lockPixels, (unsigned long)socketPixels]);
          /* Redraw cost: worst of repeated full redraws, zoomed out and in. */
          /* A frame is the visible part; also time drawing every track at once
             (all rows, as if the window were tall enough). */
          double worst = 0, worstAll = 0;
          [timeline scrollToTrack: header];   /* frames that include the lane */
          for (int zoom = 0; zoom < 4; zoom++)
            {
              if (zoom == 0) [timeline zoomToFit: nil]; else [timeline zoomIn: nil];
              for (int k = 0; k < 5; k++)
                {
                  NSDate *t0 = [NSDate date];
                  [timeline display];
                  worst = MAX(worst, -[t0 timeIntervalSinceNow]);
                  /* every track: a view tall enough to show them all */
                  NSRect saved = [timeline frame];
                  CGFloat offset = timeline.trackOffset, tall = [PDTimelineView rulerHeight] + 15;
                  for (NSUInteger i = 0; i < tracks.count; i++) tall += [renderer timeline: timeline heightOfTrack: i];
                  [timeline setFrameSize: NSMakeSize(saved.size.width, tall)];
                  timeline.trackOffset = 0;
                  t0 = [NSDate date];
                  [timeline lockFocus];
                  [timeline drawRect: [timeline bounds]];
                  [timeline unlockFocus];
                  worstAll = MAX(worstAll, -[t0 timeIntervalSinceNow]);
                  [timeline setFrame: saved];
                  timeline.trackOffset = offset;
                }
            }
          /* The lane's own share: drawing only its rows, zoomed out (most merging). */
          double lane = 0, others = 0;
          [timeline zoomToFit: nil];
          NSRect strip = NSMakeRect([PDTimelineView headerWidth], 0, NSWidth([timeline bounds]) - [PDTimelineView headerWidth], 20);
          [timeline lockFocus];
          for (NSUInteger i = 0; i < tracks.count; i++)
            {
              NSDate *t0 = [NSDate date];
              [renderer timeline: timeline drawTrack: i inRect: strip from: 0 to: timeline.duration];
              double spent = -[t0 timeIntervalSinceNow];
              if ([tracks[i] hasPrefix: @"states"]) lane += spent; else others += spent;
            }
          [timeline unlockFocus];
          printf("Thread States redraw: worst %.1f ms visible frame, %.1f ms all %lu tracks, over 20 redraws at 4 zooms (%.1f s trace);"
                 " zoomed out, the lane's %lu rows take %.1f ms and the other tracks %.1f ms\n",
                 worst * 1e3, worstAll * 1e3, (unsigned long)tracks.count, timeline.duration,
                 (unsigned long)(tracks.count - header), lane * 1e3, others * 1e3);
          worst = MAX(worst, worstAll);
          double limit = getenv("PD_OPEN_TRACE_STATES_MAX_MS") ? atof(getenv("PD_OPEN_TRACE_STATES_MAX_MS")) : 250;
          check(worst * 1e3 < limit, [NSString stringWithFormat: @"timeline redraw with the lane stays under %.0f ms (worst %.1f ms)",
                                        limit, worst * 1e3]);
          [[w window] close];
        }
      /* Run sets: choose a run, "run N of M" in the title, diff two runs.  */
      const char *runset = getenv("PD_OPEN_TRACE_RUNSET");
      if (runset && *runset)
        {
          NSError *error = nil;
          PDTraceWindowController *w = [[PDTraceWindowController alloc]
            initWithTracePath: [NSString stringWithUTF8String: runset] error: &error];
          NSPopUpButton *runs = [w valueForKey: @"_runPopup"];
          NSButton *compare = [w valueForKey: @"_compareRunsButton"];
          NSPopUpButton *caption = [w valueForKey: @"_targetPicker"];
          GSPTrace *first = [w valueForKey: @"_trace"];
          check(w != nil && ![runs isHidden] && ![compare isHidden] && runs.numberOfItems == 3
                && [runs.titleOfSelectedItem hasPrefix: @"Run 1 · "]
                && [[runs itemTitleAtIndex: 2] hasSuffix: @" (not usable)"],
            [NSString stringWithFormat: @"run picker lists the three runs, run 1 first, run 3 not usable (%@)",
              [runs.itemTitles componentsJoinedByString: @" | "]]);
          check([w.window.title hasSuffix: @" — run 1 of 3"]
                && [[caption itemTitleAtIndex: 0] hasSuffix: @"run 1 of 3 (2 usable)"],
            [NSString stringWithFormat: @"title and caption say run 1 of 3 (%@; %@)", w.window.title,
              [caption itemTitleAtIndex: 0]]);
          void (^choose)(NSPopUpButton *, NSInteger) = ^(NSPopUpButton *popup, NSInteger index) {
            [popup selectItemAtIndex: index];
            [NSApp sendAction: popup.action to: popup.target from: popup];
          };
          /* Run 2 is read when first chosen: out of memory there is
             reported, and run 1 stays on show, unharmed.  */
          {
            unsigned alertsBefore = alerts;
            NSString *raised = nil;
            void *(*savedGrow)(void *, size_t) = GSPTraceGrowRealloc;
            GSPTraceGrowRealloc = failGrow;
            @try { choose(runs, 1); }
            @catch (NSException *e) { raised = [[e name] copy]; }
            @finally { GSPTraceGrowRealloc = savedGrow; }
            check(raised == nil && [w valueForKey: @"_trace"] == first && !first.poisoned
                  && [runs.titleOfSelectedItem hasPrefix: @"Run 1 · "] && alerts == alertsBefore + 1
                  && [lastAlertMessage hasPrefix: @"Not enough memory to read the trace"],
              [NSString stringWithFormat: @"run switch out of memory: reported once, run 1 kept (%@; %@)",
                raised, lastAlertMessage]);
          }
          choose(runs, 1);
          GSPTrace *second = [w valueForKey: @"_trace"];
          PDTrackRenderer *renderer = [w valueForKey: @"_renderer"];
          check(second != first && [second.path hasSuffix: @"/runs/2.gstrace"] && renderer.trace == second
                && renderer.process == second.targetProcess && [w.window.title hasSuffix: @" — run 2 of 3"]
                && [[caption itemTitleAtIndex: 0] hasSuffix: @"run 2 of 3 (2 usable)"],
            [NSString stringWithFormat: @"choosing run 2 shows its trace, titled run 2 of 3 (%@)", w.window.title]);
          [[w window] setFrame: NSMakeRect(0, 0, 1200, 860) display: YES];
          [[w window] orderFront: nil];
          [[w window] display];
          NSView *bar = [compare superview];
          check(NSMaxX(compare.frame) <= NSMinX(runs.frame) && NSMaxX(caption.frame) <= NSMinX(compare.frame)
                && NSMaxX(runs.frame) <= NSWidth(bar.bounds) - 310,
            @"Compare Runs, the run picker and the caption do not overlap");
          check(NSWidth(compare.frame) >= [[compare cell] cellSize].width,
            [NSString stringWithFormat: @"Compare Runs fits its title (%.0f >= %.0f px)",
              NSWidth(compare.frame), [[compare cell] cellSize].width]);
          /* Diff two runs: the first other usable run is the baseline.  */
          [NSApp sendAction: compare.action to: compare.target from: compare];
          PDInvestigationWindowController *c = [w valueForKey: @"_comparisonWindow"];
          NSPopUpButton *baselines = [c valueForKey: @"_baselineRun"];
          NSArray *rows = [c valueForKey: @"_rows"];
          /* The window lists changed functions only, and cburn's fixed work
             can give two runs identical sample counts (no rows, about one
             set in seven).  So the oracle is the library's own whole-trace
             comparison of the same two runs: exactly its rows, in order,
             with samples on both sides.  */
          NSMutableArray *shown = [NSMutableArray array], *expected = [NSMutableArray array];
          for (NSDictionary *row in rows) [shown addObject: row[@"cells"][0]];
          BOOL hotChanged = NO;
          for (GSPComparisonRow *r in [GSPComparison compare: first with: second kind: GSPCompareCPU])
            {
              [expected addObject: r.name];
              if ([r.name hasPrefix: @"hot_inner "]) hotChanged = YES;
            }
          GSPComparisonRow *total = [GSPComparison totalFor: first with: second kind: GSPCompareCPU];
          check(c != nil && baselines.numberOfItems == 3 && [c valueForKey: @"_baseline"] == first
                && [baselines.titleOfSelectedItem hasPrefix: @"Baseline: Run 1 · "]
                && [c.window.title isEqual: @"Compare Run 1 → Run 2"]
                && total.before > 0 && total.after > 0 && [shown isEqual: expected]
                && (rows.count == 0 || [rows[0][@"cells"] count] == 5),
            [NSString stringWithFormat: @"Compare Runs diffs run 1 against run 2 at once (%@, %lu rows, %lu expected; "
              @"CPU %.3f s → %.3f s; status: %@)", c.window.title, (unsigned long)rows.count,
              (unsigned long)expected.count, total.before, total.after, [[c valueForKey: @"_status"] stringValue]]);
          BOOL hot = NO;
          for (NSString *name in shown)
            if ([name hasPrefix: @"hot_inner "]) hot = YES;
          check(hot == hotChanged, [NSString stringWithFormat:
            @"the run diff lists the fixture's hot function exactly when its time changed (%@)",
            hotChanged ? @"changed" : @"identical runs"]);
          choose(baselines, 2);
          GSPTrace *third = [c valueForKey: @"_baseline"];
          check([third.path hasSuffix: @"/runs/3.gstrace"] && [c.window.title isEqual: @"Compare Run 3 → Run 2"]
                && [[[c valueForKey: @"_status"] stringValue] hasPrefix: @"The baseline run is not usable"],
            [NSString stringWithFormat: @"another run can be the baseline (%@)", c.window.title]);
          const char *png = getenv("PD_OPEN_TRACE_RUNSET_PNG");
          void (^shot)(NSWindow *, NSString *) = ^(NSWindow *window, NSString *suffix) {
            if (!png) return;
            [window orderFront: nil];
            [window display];
            NSView *view = window.contentView;
            [view lockFocus];
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithFocusedViewRect: view.bounds];
            [view unlockFocus];
            [[rep representationUsingType: NSPNGFileType properties: @{}]
              writeToFile: [NSString stringWithFormat: @"%s-%@.png", png, suffix] atomically: YES];
          };
          shot(w.window, @"window");
          shot(c.window, @"compare");
          /* Back to run 1: the loaded trace is reused; the comparison of
             run 2 closes with it.  */
          choose(runs, 0);
          check([w valueForKey: @"_trace"] == first && [w valueForKey: @"_comparisonWindow"] == nil
                && [w.window.title hasSuffix: @" — run 1 of 3"],
            @"returning to run 1 reuses its trace and closes the comparison of run 2");
          choose(runs, 2);
          check([[caption itemTitleAtIndex: 0] hasSuffix: @"run 3 of 3 (not usable: the target exited with status 1)"],
            [NSString stringWithFormat: @"an unusable run can be shown and says why (%@)", [caption itemTitleAtIndex: 0]]);
          [[w window] close];
        }
      printf("All %u OpenTrace checks passed.\n", checks);
      exit(0);
    }
}
