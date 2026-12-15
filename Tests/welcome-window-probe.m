/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Real AppKit/controller checks; run only through the private headless harness.
   The delegate is a spy: no attach or target launch is performed here. */
#import <AppKit/AppKit.h>
#import "Dashboard/PDWelcomeWindowController.h"
#import "Dashboard/PDAppController.h"
#import "TRBoxView.h"
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <unistd.h>
#include <signal.h>

static unsigned checks, failures;
#define CHECK(condition, label) do { checks++; if (!(condition)) { \
  failures++; fprintf(stderr, "FAIL %s\n", label); fflush(NULL); } } while (0)

static void finish(void)
{
  printf("Welcome controller: %u checks, %u failures\n", checks, failures);
  fflush(NULL);
  _Exit(failures ? 1 : 0); /* AppKit has process-global caches. */
}
/* Safety and construction prerequisites cannot be skipped: later checks may
   write defaults or dereference their results. All behavioral checks collect. */
#define REQUIRE(condition, label) do { BOOL ok = (condition); CHECK(ok, label); \
  if (!ok) finish(); } while (0)

static NSView *viewWithAction(NSView *root, SEL action)
{
  if ([root isKindOfClass: [NSControl class]])
    {
      SEL candidate = [(NSControl *)root action];
      if (candidate && [NSStringFromSelector(candidate) isEqual: NSStringFromSelector(action)])
        return root;
    }
  for (NSView *child in [root subviews])
    {
      NSView *found = viewWithAction(child, action);
      if (found) return found;
    }
  return nil;
}

static NSString *privateDisplay(void)
{
  return [[[NSProcessInfo processInfo] environment] objectForKey: @"PD_PRIVATE_X_DISPLAY"] ?: @":151";
}

static void probeTimeout(int signalNumber)
{
  static const char message[] = "welcome probe timed out after 90 seconds\n";
  (void)signalNumber;
  write(STDERR_FILENO, message, sizeof(message) - 1);
  _Exit(124);
}

static BOOL captureScreen(NSString *path)
{
  if (![[NSFileManager defaultManager] isExecutableFileAtPath: @"/usr/bin/import"])
    { fprintf(stderr, "welcome screenshot requires /usr/bin/import (ImageMagick)\n"); return NO; }
  NSTask *capture = [NSTask new];
  capture.launchPath = @"/usr/bin/import";
  capture.arguments = @[@"-display", privateDisplay(), @"-window", @"root", path];
  @try { [capture launch]; }
  @catch (NSException *exception)
    { fprintf(stderr, "screenshot launch failed: %s\n", exception.reason.UTF8String); return NO; }
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: 10];
  while (capture.isRunning && deadline.timeIntervalSinceNow > 0) usleep(10000);
  if (capture.isRunning)
    {
      fprintf(stderr, "screenshot capture timed out after 10 seconds\n");
      kill(capture.processIdentifier, SIGKILL);
      return NO;
    }
  return capture.terminationStatus == 0;
}

static void checkFooter(PDWelcomeWindowController *window)
{
  NSTextField *summary = window.summary;
  NSFont *font = [summary font] ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];
  NSRect frame = [window.root convertRect: [summary bounds] fromView: summary];
  CGFloat textWidth = [[summary stringValue] sizeWithAttributes: @{NSFontAttributeName: font}].width;
  BOOL hidden = [summary isHiddenOrHasHiddenAncestor];
  printf("Footer: window=%.1f text=%.1f available=%.1f height=%.1f font=%s size=%.1f hidden=%d wraps=%d lineBreak=%ld\n",
    NSWidth([window.root bounds]), textWidth, NSWidth([summary bounds]), NSHeight([summary bounds]),
    [[font fontName] UTF8String], [font pointSize], hidden, [[summary cell] wraps],
    (long)[[summary cell] lineBreakMode]);
  CHECK(![[summary cell] wraps] && [[summary cell] lineBreakMode] == NSLineBreakByTruncatingTail,
    "footer hint truncates on one line for any font");
  CHECK([[summary toolTip] isEqual: [summary stringValue]], "footer tooltip preserves complete hint");
  if (!hidden)
    {
      CHECK(NSWidth(frame) > 0 && NSContainsRect(NSInsetRect([window.root bounds], -1, -1), frame),
        "footer hint stays inside the window");
      CHECK(NSHeight(frame) >= ceil([font ascender] - [font descender]), "footer hint has full font height");
      NSView *cancel = viewWithAction(window.root, @selector(cancel:));
      CHECK(cancel != nil, "footer Cancel action is present");
      NSArray *controls = @[window.showAtLaunch, window.recordButton, cancel ?: window.recordButton];
      for (NSView *control in controls)
        CHECK(!NSIntersectsRect(frame, [window.root convertRect: [control bounds] fromView: control]),
          "footer hint does not overlap an action or launch preference");
    }
}

@interface PDWelcomeWindowController (ToolTipProbe)
- (NSString *) tableView: (NSTableView *)tableView toolTipForCell: (NSCell *)cell
                   rect: (NSRect *)rect tableColumn: (NSTableColumn *)column
                    row: (NSInteger)row mouseLocation: (NSPoint)location;
@end

@interface WelcomeProbeProvider : NSObject <PDWelcomeTargetProvider>
@property (nonatomic, copy) NSArray *snapshot;
@property (nonatomic, strong) NSMutableDictionary *identities;
@end
@implementation WelcomeProbeProvider
- (NSArray *) runningProcesses { return _snapshot; }
- (NSString *) currentIdentityForPID: (int)pid { return [_identities objectForKey: @(pid)]; }
- (NSString *) attachProblemForProcess: (PDWelcomeProcess *)p { return nil; }
- (NSString *) executableForPath: (NSString *)path { return path; }
- (NSString *) launchProblemForExecutable: (NSString *)path { return nil; }
- (NSString *) templateProblemForTemplate: (GSPTemplate *)t mode: (PDWelcomeTargetMode)mode
{
  if (mode == PDWelcomeAttach && ![t.name isEqual: @"System Time Profiler"])
    return @"Not available when attaching on Linux";
  if (mode == PDWelcomeLaunch && [t.name isEqual: @"System Time Profiler"])
    return @"System Time Profiler requires attaching to a running process.";
  return nil;
}
@end

@interface WelcomeProbeDelegate : NSObject
@property (nonatomic, strong) GSPRecordingOptions *recorded;
@end
@implementation WelcomeProbeDelegate
- (NSSet *) activeRecordingPIDs { return [NSSet setWithObject: @43]; }
- (void) startRecordingWithOptions: (GSPRecordingOptions *)options { self.recorded = options; }
- (BOOL) openTraceAtPath: (NSString *)path { return YES; }
- (void) openTrace: (id)sender {}
@end

static PDWelcomeProcess *target(int pid, NSString *name, PDGNUstepIdentity identity)
{
  PDWelcomeProcess *p = [PDWelcomeProcess new];
  p.pid = pid; p.name = name; p.identity = [NSString stringWithFormat: @"start-%d", pid];
  p.executablePath = [@"/apps" stringByAppendingPathComponent: name];
  p.GNUstepIdentity = identity;
  return p;
}
static NSInteger rowForPID(NSTableView *table, int pid)
{
  NSTableColumn *column = [table tableColumnWithIdentifier: @"pid"];
  for (NSInteger i = 0; i < [table numberOfRows]; i++)
    if ([[[table dataSource] tableView: table objectValueForTableColumn: column row: i] intValue] == pid)
      return i;
  return -1;
}
int main(int argc, const char **argv)
{
  @autoreleasepool
    {
      signal(SIGALRM, probeTimeout); alarm(90);
      REQUIRE([[NSFileManager defaultManager] isExecutableFileAtPath: @"/usr/bin/import"], "ImageMagick /usr/bin/import required");
      REQUIRE(argc == 3, "theme and screenshot arguments");
      NSDictionary *env = [[NSProcessInfo processInfo] environment];
      NSString *display = privateDisplay();
      NSInteger displayNumber = display.length > 1 ? [[display substringFromIndex: 1] integerValue] : 0;
      NSString *canonicalDisplay = [NSString stringWithFormat: @":%ld", (long)displayNumber];
      REQUIRE([display isEqual: canonicalDisplay]
        && displayNumber > 0 && displayNumber != 120 && displayNumber != 152, "valid non-reserved private display required");
      REQUIRE([[env objectForKey: @"DISPLAY"] isEqual: privateDisplay()], "configured private display required");
      REQUIRE([[env objectForKey: @"GNUSTEP_HOME"] length] > 0, "private GNUstep home");
      NSString *home = [NSHomeDirectory() stringByResolvingSymlinksInPath];
      NSString *homePrefix = [home stringByAppendingString: @"/"];
      NSString *defaultsRoot = [GSDefaultsRootForUser(NSUserName()) stringByResolvingSymlinksInPath];
      REQUIRE([defaultsRoot hasPrefix: homePrefix], "resolved defaults database stays inside private home");
      /* CI reuses its ephemeral home for both themes. Reset this probe's own
         domain so the first theme's persisted recents cannot seed the next. */
      NSUserDefaults *persistent = [NSUserDefaults standardUserDefaults];
      NSString *domainName = [[NSProcessInfo processInfo] processName];
      [persistent removePersistentDomainForName: domainName];
      [[NSUserDefaults standardUserDefaults] setObject: [NSString stringWithUTF8String: argv[1]] forKey: @"GSTheme"];
      [NSApplication sharedApplication];
      WelcomeProbeProvider *provider = [WelcomeProbeProvider new];
      PDWelcomeProcess *ready = target(41, @"Gorm", PDGNUstepYes);
      PDWelcomeProcess *owned = target(42, @"Other user", PDGNUstepYes);
      owned.unavailableReason = @"Owned by another user";
      PDWelcomeProcess *unknown = target(45, @"Unreadable", PDGNUstepUnknown);
      unknown.unavailableReason = @"Profiling helper not installed";
      provider.snapshot = @[ready, owned, target(43, @"Busy", PDGNUstepYes), target(44, @"Plain C", PDGNUstepNo), unknown];
      provider.identities = [NSMutableDictionary dictionary];
      for (PDWelcomeProcess *p in provider.snapshot)
        [provider.identities setObject: p.identity forKey: @(p.pid)];
      NSMutableDictionary *defaults = [NSMutableDictionary dictionary];
      PDWelcomeHistory *history = [[PDWelcomeHistory alloc] initWithDefaults: defaults fileExists: ^BOOL(NSString *path) { return YES; }];
      PDWelcomeModel *model = [[PDWelcomeModel alloc] initWithProvider: provider history: history];
      WelcomeProbeDelegate *spy = [WelcomeProbeDelegate new];
      [[NSUserDefaults standardUserDefaults] setObject: @"Leaks" forKey: @"PDLastTemplate"];
      PDWelcomeWindowController *window = [[PDWelcomeWindowController alloc] initWithModel: model appController: (PDAppController *)spy];
      REQUIRE(window != nil, "TRLoader binds real owner/outlets");
      [window showForMode: PDWelcomeLaunch];
      CHECK([window valueForKey: @"refreshTimer"] == nil, "launch mode has no process timer");
      CHECK([[window.moreTemplates itemAtIndex: 0] isEnabled], "More placeholder keeps the popup looking enabled");
      NSMenuItem *systemItem = nil, *zombiesItem = nil;
      for (NSMenuItem *item in [window.moreTemplates itemArray])
        {
          if ([[item representedObject] isEqual: @"System Time Profiler"]) systemItem = item;
          if ([[item representedObject] isEqual: @"Zombies"]) zombiesItem = item;
        }
      CHECK([[systemItem title] rangeOfString: @"requires attaching"].location != NSNotFound,
        "disabled More template explains its reason in the title");
      CHECK([window.leaksTemplate state] == NSOnState, "last valid launch template restored");
      CHECK(![window.recordButton isEnabled], "Record disabled without a target");
      CHECK([window.cpuTemplate target] == window && [window.cpuTemplate action] == @selector(chooseTemplate:), "Trellis target/action binding");
      [window.targetPath setStringValue: @"/bin/sleep"];
      [window.argumentsField setStringValue: @"\"one two\" --value"];
      [window.environmentField setStringValue: @"WELCOME_TEST=\"one two\" EMPTY=\"\""];
      [window.directoryField setStringValue: @"/tmp"];
      [window.durationField setStringValue: @"1.5"];
      [window.intervalField setStringValue: @"2000"];
      [window chooseTemplate: window.allocationTemplate];
      [window fieldsChanged: nil];
      CHECK([window.recordButton isEnabled], "valid launch target enables Record");
      [window record: nil];
      CHECK(spy.recorded != nil && [spy.recorded.templateName isEqual: @"Allocations"], "Record emits chosen template");
      CHECK(([spy.recorded.arguments isEqual: @[@"one two", @"--value"]]), "existing argument splitting preserved");
      CHECK([[spy.recorded.environment objectForKey: @"EMPTY"] isEqual: @""], "empty environment preserved");
      CHECK([[spy.recorded.environment objectForKey: @"WELCOME_TEST"] isEqual: @"one two"], "quoted environment preserved");
      CHECK(spy.recorded.timeLimit == 1.5 && spy.recorded.sampleIntervalMicroseconds == 2000, "advanced timing options");
      CHECK(![[window window] isVisible], "Record dismisses welcome window");
      [window chooseAttach: window.attachMode];
      CHECK(![zombiesItem isEnabled] && [[zombiesItem title] rangeOfString: @"Not available when attaching on Linux"].location != NSNotFound,
        "attach More list shows disabled reasons");
      CHECK([window valueForKey: @"refreshTimer"] != nil, "attach mode refreshes processes");
      NSTableView *table = (NSTableView *)[window.processScroll documentView];
      REQUIRE([table isKindOfClass: [NSTableView class]], "native process table");
      CHECK([table numberOfRows] == 3, "GNUstep filter shows confirmed identities only");
      CHECK(![window.allocationTemplate isEnabled], "unsupported attach template disabled");
      CHECK([[[window.moreTemplates selectedItem] title] isEqual: @"System Time Profiler"], "attach shows actual System template");
      CHECK(![window tableView: table shouldSelectRow: rowForPID(table, 42)], "other-user target disabled");
      CHECK(![window tableView: table shouldSelectRow: rowForPID(table, 43)], "own recorded target disabled");
      [table selectRowIndexes: [NSIndexSet indexSetWithIndex: (NSUInteger)rowForPID(table, 41)] byExtendingSelection: NO];
      [window tableViewSelectionDidChange: nil];
      CHECK([window.recordButton isEnabled], "ready attach target enables Record");
      spy.recorded = nil;
      [provider.identities setObject: @"reused-pid" forKey: @41];
      [window record: nil];
      CHECK(spy.recorded == nil && ![window.recordButton isEnabled], "PID reuse blocked at Record");
      CHECK([[window.summary stringValue] rangeOfString: @"exited or changed"].location != NSNotFound, "PID reuse reason visible");
      [window.search setStringValue: @"41"];
      [window filtersChanged: nil];
      CHECK([table numberOfRows] == 1, "PID search");
      [window.search setStringValue: @"gorm"];
      [window filtersChanged: nil];
      CHECK([table numberOfRows] == 1, "case-insensitive name search");
      [window.search setStringValue: @""];
      [window.processFilter selectItemAtIndex: 1];
      [window filtersChanged: nil];
      CHECK([table numberOfRows] == 5, "All processes includes non-GNUstep and unknown identities");
      NSTableColumn *pidColumn = [table tableColumnWithIdentifier: @"pid"];
      NSFont *pidFont = [[pidColumn dataCell] font] ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];
      CGFloat pidWidth = [@"4194304" sizeWithAttributes: @{NSFontAttributeName: pidFont}].width;
      CHECK([pidColumn width] >= pidWidth + 16, "PID column fits seven digits in the active theme");
      NSString *unknownStatus = [window tableView: table objectValueForTableColumn:
        [table tableColumnWithIdentifier: @"status"] row: rowForPID(table, 45)];
      CHECK([unknownStatus hasPrefix: @"Profiling helper not installed; "]
        && [unknownStatus rangeOfString: @"GNUstep: unknown (memory map not readable)"].location != NSNotFound,
        "All processes labels unreadable memory maps explicitly");
      CHECK([[window tableView: table toolTipForCell: [pidColumn dataCell] rect: NULL
        tableColumn: pidColumn row: rowForPID(table, 45) mouseLocation: NSZeroPoint] isEqual: unknownStatus],
        "every row cell exposes the complete status tooltip");
      NSArray *savedSnapshot = provider.snapshot;
      provider.snapshot = @[target(45, @"Unreadable", PDGNUstepUnknown)];
      [window.processFilter selectItemAtIndex: 0];
      [window filtersChanged: nil];
      CHECK([table numberOfRows] == 0 && [[window.summary stringValue] rangeOfString:
        @"No GNUstep apps. Show all processes."].location != NSNotFound,
        "unreadable-only snapshot offers the All processes hint");
      NSFont *summaryFont = [window.summary font] ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];
      NSArray *fonts = @[summaryFont, [NSFont systemFontOfSize: 24],
        [NSFont fontWithName: @"DejaVuSansMono" size: 18] ?: [NSFont userFixedPitchFontOfSize: 18]];
      for (NSFont *font in fonts)
        for (NSNumber *width in @[@960, @720, @700, @640, @500])
          {
            [[window window] setContentSize: NSMakeSize([width doubleValue], 680)];
            [window.summary setFont: font];
            [(TRBoxView *)[window.summary superview] invalidateSubview: window.summary];
            [window.root layoutTrellis];
            checkFooter(window);
            if ([font pointSize] == 24 && [width intValue] == 700)
              {
                [[window window] displayIfNeeded];
                NSString *path = [[NSString stringWithUTF8String: argv[2]] stringByDeletingPathExtension];
                CHECK(captureScreen([path stringByAppendingString: @"-footer.png"]),
                  "large-font footer screenshot retained");
              }
          }
      [window.summary setFont: summaryFont];
      [(TRBoxView *)[window.summary superview] invalidateSubview: window.summary];
      [[window window] setContentSize: NSMakeSize(960, 680)];
      provider.snapshot = savedSnapshot;
      [window filtersChanged: nil];
      [window chooseLaunch: window.launchMode];
      CHECK([window valueForKey: @"refreshTimer"] == nil, "leaving attach stops process timer");
      CHECK([window.cpuTemplate state] == NSOnState, "launch radio restores a supported template");
      [window.showAdvanced setState: NSOnState];
      [window advancedChanged: nil];
      [[window window] setContentSize: NSMakeSize(500, 500)];
      [window.root layoutTrellis];
      NSRect recordFrame = [window.root convertRect: [window.recordButton bounds] fromView: window.recordButton];
      CHECK(NSContainsRect([window.root bounds], recordFrame), "footer remains inside narrow advanced window");
      NSScrollView *scroller = [window.advancedPane enclosingScrollView];
      CHECK(scroller != nil && [scroller hasVerticalScroller], "advanced options scroll");
      [window.intervalField scrollRectToVisible: [window.intervalField bounds]];
      CHECK(NSHeight([window.intervalField visibleRect]) > 0, "last advanced control reachable by scrolling");
      [window.showAtLaunch setState: NSOffState];
      [window launchPreferenceChanged: nil];
      CHECK(!history.showAtLaunch, "launch preference off");
      [window.showAtLaunch setState: NSOnState];
      [window launchPreferenceChanged: nil];
      CHECK(history.showAtLaunch, "launch preference on");
      GSPRecordingOptions *recent = [GSPRecordingOptions new];
      recent.executablePath = @"/apps/Gorm"; recent.templateName = @"System Time Profiler"; recent.attachPID = 41;
      [history noteTarget: recent mode: PDWelcomeAttach];
      [window showForMode: PDWelcomeLaunch];
      [window recentTarget: [[window.recentTargetsBox subviews] objectAtIndex: 0]];
      CHECK(model.mode == PDWelcomeAttach && [window valueForKey: @"refreshTimer"] != nil,
        "recent attach target starts process refresh");
      recent.executablePath = @"/bin/sleep"; recent.templateName = @"Time Profiler"; recent.attachPID = 0;
      [history noteTarget: recent mode: PDWelcomeLaunch];
      [window showForMode: PDWelcomeAttach];
      [window recentTarget: [[window.recentTargetsBox subviews] objectAtIndex: 0]];
      CHECK(model.mode == PDWelcomeLaunch && [window valueForKey: @"refreshTimer"] == nil,
        "recent launch target stops process refresh");
      [[window window] setContentSize: NSMakeSize(900, 680)];
      [window.root layoutTrellis];
      [[NSRunLoop currentRunLoop] runUntilDate: [NSDate dateWithTimeIntervalSinceNow: 0.15]];
      CHECK(captureScreen([NSString stringWithUTF8String: argv[2]]), "private display screenshot retained");
      [window cancel: nil];
      /* Exercise the product history with real persistent defaults too. The
         controller cases above use a dictionary to keep their state explicit. */
      PDWelcomeHistory *diskHistory = [[PDWelcomeHistory alloc] initWithDefaults: persistent
        fileExists: ^BOOL(NSString *path) { return YES; }];
      [diskHistory noteTarget: recent mode: PDWelcomeLaunch];
      [diskHistory noteTrace: @"/tmp/welcome-home-probe.gstrace"];
      NSString *token = [[NSUUID UUID] UUIDString];
      [persistent setObject: token forKey: @"PDWelcomeHomeProbe"];
      CHECK([persistent synchronize], "private defaults synchronize");
      NSString *domain = [domainName stringByAppendingPathExtension: @"plist"];
      NSString *database = [[defaultsRoot stringByAppendingPathComponent: domain] stringByResolvingSymlinksInPath];
      CHECK([database hasPrefix: homePrefix], "persisted defaults file stays inside private home");
      NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile: database];
      CHECK([[saved objectForKey: @"PDWelcomeHomeProbe"] isEqual: token], "defaults marker persisted in private home");
      CHECK([[[[saved objectForKey: @"PDRecentRecordingTargets"] firstObject] objectForKey: @"path"]
        isEqual: recent.executablePath], "recent target persisted in private home");
      CHECK([[[saved objectForKey: @"PDRecentTraces"] firstObject] isEqual: @"/tmp/welcome-home-probe.gstrace"],
        "recent trace persisted in private home");
      if ([[env objectForKey: @"PD_WELCOME_PROBE_FORCE_FAILURES"] isEqual: @"1"])
        {
          CHECK(NO, "aggregate failure self-test one");
          CHECK(NO, "aggregate failure self-test two");
        }
      finish();
    }
}
