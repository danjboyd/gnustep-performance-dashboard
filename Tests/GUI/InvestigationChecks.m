/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Runs the actual investigation controllers against a deterministic trace. */
#import <AppKit/AppKit.h>
#import <GSPerformance/GSPerformance.h>
#import "Dashboard/PDInvestigationWindowController.h"
#import "Dashboard/PDSourceWindowController.h"
#import "Tests/Unit/TraceBuilder.h"
#import "Dashboard/PDDetailController.h"
#import "Dashboard/PDTrackRenderer.h"
#import "Dashboard/PDInspectorView.h"
#include <stdlib.h>
#include <math.h>

@interface PDDetailController (Checks)
- (void) modeChanged: (id)sender;
@end

@interface PDInvestigationWindowController (Checks)
- (void) mark: (id)sender;
- (void) refresh: (id)sender;
- (void) removeMark: (id)sender;
@end

static unsigned checks;
static void check(BOOL result, NSString *name)
{
  if (!result) { NSLog(@"FAIL: %@", name); exit(1); }
  checks++; NSLog(@"ok: %@", name);
}
static void setText(id controller, NSString *key, NSString *value)
{ [[controller valueForKey: key] setStringValue: value]; }
static void capture(NSWindowController *controller, NSString *output, NSString *name)
{
  NSRect visible = (controller.window.screen ?: [NSScreen mainScreen]).visibleFrame;
  [controller.window setFrameOrigin: NSMakePoint(MAX(NSMinX(visible), MIN(60, NSMaxX(visible) - NSWidth(controller.window.frame))),
    MAX(NSMinY(visible), MIN(130, NSMaxY(visible) - NSHeight(controller.window.frame))))];
  [controller showWindow: nil];
  [controller.window makeKeyAndOrderFront: nil];
  NSDate *until = [NSDate dateWithTimeIntervalSinceNow: .4];
  while ([until timeIntervalSinceNow] > 0)
    {
      NSEvent *event = [NSApp nextEventMatchingMask: NSAnyEventMask untilDate: until
        inMode: NSDefaultRunLoopMode dequeue: YES];
      if (event) [NSApp sendEvent: event];
    }
  [NSApp updateWindows];
#if !defined(_WIN32)
  /* A failed NSTask launch raises; uncaught, it opens a modal panel.
     Without ImageMagick, the project's own capture (run from the checkout,
     as investigation-gui-checks.sh does), which also keeps 32-bit windows.  */
  NSString *own = @"Tests/screen-capture.py";
  BOOL haveImport = [[NSFileManager defaultManager] isExecutableFileAtPath: @"/usr/bin/import"];
  if (!haveImport && ![[NSFileManager defaultManager] isReadableFileAtPath: own])
    {
      check(NO, @"screenshot captured (requires /usr/bin/import from ImageMagick or Tests/screen-capture.py)");
      return;
    }
  NSTask *task = [NSTask new];
  task.launchPath = haveImport ? @"/usr/bin/import" : @"/usr/bin/python3";
  task.arguments = haveImport ? @[@"-window", @"root", [output stringByAppendingPathComponent: name]]
                              : @[own, [output stringByAppendingPathComponent: name]];
  if (!haveImport)
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
  BOOL launched = YES;
  @try { [task launch]; [task waitUntilExit]; }
  @catch (NSException *e) { launched = NO; }
  check(launched && task.terminationStatus == 0, @"screenshot captured");
#endif
}

static void checkLayout(NSWindowController *controller, NSString *output, NSString *name)
{
  NSWindow *window = controller.window;
  NSRect original = window.frame;
  check(NSContainsRect((window.screen ?: [NSScreen mainScreen]).visibleFrame, original),
    [name stringByAppendingString: @" initial window fits the available display"]);
  for (NSUInteger i = 0; i < 2; i++)
    {
      NSSize size = i ? window.minSize : NSMakeSize(1008, 650);
      [window setFrame: NSMakeRect(60, 130, size.width, size.height) display: YES];
      NSString *label = [NSString stringWithFormat: @"%@-%@", name, i ? @"minimum" : @"1008"];
      capture(controller, output, [label stringByAppendingPathExtension: @"png"]);
      NSView *content = window.contentView;
      BOOL contained = YES;
      for (NSView *view in content.subviews)
        if (!view.isHidden && !NSContainsRect(NSInsetRect(content.bounds, -1, -1), view.frame))
          { NSLog(@"Outside content: %@ %@ in %@", view, NSStringFromRect(view.frame), NSStringFromRect(content.bounds)); contained = NO; }
      check(contained, [label stringByAppendingString: @" controls remain within the content view"]);
      NSTableView *table = [controller valueForKey: @"table"];
      NSRect last = [table rectOfColumn: table.tableColumns.count - 1];
      if (NSMaxX(last) > NSWidth(table.enclosingScrollView.contentView.bounds) + 1)
        {
          NSLog(@"%@: last column %@, clip %@", label, NSStringFromRect(last),
            NSStringFromRect(table.enclosingScrollView.contentView.bounds));
          for (NSTableColumn *column in table.tableColumns)
            NSLog(@"Column %@: width %.3f, minimum %.3f, font %@",
              column.headerCell.stringValue, column.width, column.minWidth, column.headerCell.font);
        }
      check(NSMaxX(last) <= NSWidth(table.enclosingScrollView.contentView.bounds) + 1,
        [label stringByAppendingString: @" all column headings are visible without scrolling"]);
      BOOL readable = YES;
      for (NSTableColumn *column in table.tableColumns)
        {
          NSCell *header = column.headerCell;
          NSFont *font = header.font ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];
          CGFloat title = [header.stringValue sizeWithAttributes: @{NSFontAttributeName: font}].width;
          if (column.width < ceil(title) + 8) readable = NO;
        }
      check(readable, [label stringByAppendingString: @" column headings retain room for their text"]);
      NSArray *rows = [controller valueForKey: @"rows"];
      BOOL valuesFit = YES;
      if (rows.count)
        for (NSUInteger columnIndex = 1; columnIndex < table.tableColumns.count; columnIndex++)
          {
            NSTableColumn *column = table.tableColumns[columnIndex];
            NSFont *font = column.dataCell.font ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];
            NSString *value = rows[0][@"cells"][columnIndex];
            if (column.width < ceil([value sizeWithAttributes: @{NSFontAttributeName: font}].width) + 8)
              valuesFit = NO;
          }
      check(valuesFit, [label stringByAppendingString: @" numeric values remain readable"]);
      NSTableView *frames = [[controller valueForKey: @"inspector"] valueForKey: @"frames"];
      BOOL inspectorHeadings = NSMaxX([frames rectOfColumn: frames.tableColumns.count - 1])
        <= NSWidth(frames.enclosingScrollView.contentView.bounds) + 1;
      for (NSTableColumn *column in frames.tableColumns)
        {
          NSFont *font = column.headerCell.font ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];
          CGFloat title = [column.headerCell.stringValue sizeWithAttributes: @{NSFontAttributeName: font}].width;
          if (column.width < ceil(title) + 8) inspectorHeadings = NO;
        }
      check(inspectorHeadings, [label stringByAppendingString: @" inspector column headings remain readable"]);
    }
  [window setFrame: original display: YES];
}

int main(int argc, char **argv)
{
  @autoreleasepool
    {
      [NSApplication sharedApplication];
      [NSApp finishLaunching];
      NSString *output = [[NSProcessInfo processInfo] environment][@"PD_GUI_OUTPUT"] ?: NSTemporaryDirectory();
      TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4242];
      uint64_t frames[] = { 0x3010, 0x1010 };
      [b name: 0x3000 as: @"make_document"]; [b name: 0x1000 as: @"main"];
      [b thread: 4242 name: "main" main: YES at: b.start];
      [b stack: 1 frames: frames count: 2];
      [b allocAt: b.start + 10000000 address: 0x10000 size: 32 stack: 1];
      [b allocAt: b.start + 20000000 address: 0x20000 size: 64 stack: 1];
      [b freeAt: b.start + 30000000 address: 0x10000];
      [b sampleAt: b.start + 10000000 tid: 4242 kind: GSP_SAMPLE_CPU weight: 3 frames: frames count: 2];
      [b name: 0x5000 as: @"poll"]; [b name: 0x6000 as: @"-[NSRunLoop runMode:beforeDate:]"];
      uint64_t idle[] = { 0x5010, 0x6010, 0x1010 };
      [b sampleAt: b.start tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: idle count: 3];
      /* The hang's 40 samples: 14 in make_document itself, 13 each in two
         functions it calls, so its breakdown has a list by self and by total.  */
      [b name: 0x7000 as: @"-[Palette layout]"]; [b name: 0x8000 as: @"-[TableBuilder build]"];
      uint64_t palette[] = { 0x7010, 0x3010, 0x1010 }, tableBuild[] = { 0x8010, 0x3010, 0x1010 };
      for (unsigned i = 1; i <= 40; i++)
        {
          const uint64_t *f = i % 3 == 0 ? palette : (i % 3 == 2 ? tableBuild : frames);
          [b sampleAt: b.start + i * 10000000ull tid: 4242 kind: GSP_SAMPLE_WALL weight: 1
               frames: (uint64_t *)f count: f == frames ? 2 : 3];
        }
      [b sampleAt: b.start + 410000000 tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: idle count: 3];
      [b ioAt: b.start duration: 15000000 tid: 4242];
      [b end: b.start + 500000000];
      NSString *path = [b writeBundleNamed: @"investigation-gui" instruments: @[GSPInstrumentTimeProfiler, GSPInstrumentAllocations]];
      GSPTrace *trace = [GSPTrace traceWithPath: path error: NULL];
      PDInvestigationWindowController *generation = [[PDInvestigationWindowController alloc]
        initWithTrace: trace process: trace.targetProcess generations: YES start: 0 end: 0];
      setText(generation, @"name", @"Open document"); setText(generation, @"markTime", @"0.02");
      [generation mark: nil];
      check([[generation valueForKey: @"marks"] count] == 1, @"generation mark saved");
      NSTableView *table = [generation valueForKey: @"table"];
      check(table.numberOfRows == 3, @"generation category summary");
      check(table.tableColumns.count == 4, @"generation categories keep their Allocated Bytes column");
      check([[[generation valueForKey: @"rows"][0] objectForKey: @"cells"][1] isEqual: @"64 Bytes"], @"survival measured after free");
      capture(generation, output, @"generations.png");
      checkLayout(generation, output, @"generations-layout");
      [[generation valueForKey: @"mode"] selectItemAtIndex: 1]; [generation refresh: nil];
      check(table.numberOfRows == 1, @"surviving stack counts leaf allocations once");
      check(table.tableColumns.count == 3 && [table tableColumnWithIdentifier: @3] == nil,
        @"surviving stacks have no empty Allocated Bytes column");
      [table selectRowIndexes: [NSIndexSet indexSetWithIndex: 0] byExtendingSelection: NO];
      capture(generation, output, @"generation-stacks.png");
      setText(generation, @"markTime", @"0.01"); [generation mark: nil];
      check([[generation valueForKey: @"marks"] count] == 1, @"out-of-order mark refused");
      [generation close];
      generation = [[PDInvestigationWindowController alloc] initWithTrace: trace process: trace.targetProcess
        generations: YES start: 0 end: 0];
      check([[generation valueForKey: @"marks"] count] == 1, @"marks survive reopening");
      [generation removeMark: nil];
      check([[generation valueForKey: @"marks"] count] == 0, @"remove last mark persists");
      [generation close];
      PDInvestigationWindowController *comparison = [[PDInvestigationWindowController alloc]
        initWithTrace: trace process: trace.targetProcess generations: NO start: 0 end: 0];
      [comparison setValue: trace forKey: @"baseline"];
      setText(comparison, @"beforeStart", @"0"); setText(comparison, @"beforeEnd", @"0.02");
      setText(comparison, @"afterStart", @"0.03"); setText(comparison, @"afterEnd", @"0.05");
      [comparison refresh: nil];
      table = [comparison valueForKey: @"table"];
      check(table.numberOfRows == 1, @"independent comparison ranges");
      [table selectRowIndexes: [NSIndexSet indexSetWithIndex: 0] byExtendingSelection: NO];
      capture(comparison, output, @"comparison.png");
      checkLayout(comparison, output, @"comparison-layout");
      setText(comparison, @"beforeStart", @"not a number"); [comparison refresh: nil];
      check(table.numberOfRows == 0, @"invalid input clears stale results");
      [comparison close];
      NSWindow *hangWindow = [[NSWindow alloc] initWithContentRect: NSMakeRect(60, 130, 1100, 650)
        styleMask: NSTitledWindowMask | NSClosableWindowMask backing: NSBackingStoreBuffered defer: NO];
      [hangWindow setReleasedWhenClosed: NO]; [hangWindow setTitle: @"Hang Evidence"];
      NSWindowController *hangController = [[NSWindowController alloc] initWithWindow: hangWindow];
      PDInspectorView *inspector = [[PDInspectorView alloc] initWithFrame: NSMakeRect(750, 0, 350, 650)];
      PDDetailController *detail = [[PDDetailController alloc] initWithFrame: NSMakeRect(0, 0, 740, 650) inspector: inspector];
      detail.renderer = [[PDTrackRenderer alloc] initWithTrace: trace];
      [hangWindow.contentView addSubview: detail.view]; [hangWindow.contentView addSubview: inspector];
      [detail showInstrument: GSPInstrumentHangs];
      NSOutlineView *outline = [detail valueForKey: @"outline"];
      check(outline.numberOfRows == 1, @"hang evidence list");
      [outline selectRowIndexes: [NSIndexSet indexSetWithIndex: 0] byExtendingSelection: NO];
      /* Where the hang's time went: its breakdown, in the same order as
         gstrace report hangs, and the stack labelled as one sample.  */
      NSOutlineView *breakdown = [inspector valueForKey: @"breakdown"];
      check(![[inspector valueForKey: @"breakdownScroll"] isHidden], @"the selected hang shows its breakdown");
      check(breakdown.numberOfRows == 2 + 4 + 3,
        @"hang breakdown: two lists; by self every function (main with no self time last), by total the two below the common callers and a row naming those");
      check([[breakdown itemAtRow: 0] isEqual: @"By self time"]
        && [[[breakdown itemAtRow: 1] name] isEqual: @"make_document"]
        && [[[breakdown itemAtRow: 2] name] isEqual: @"-[Palette layout]"]
        && [[[breakdown itemAtRow: 4] name] isEqual: @"main"]
        && [[breakdown itemAtRow: 5] isEqual: @"By total time"]
        && [[[breakdown itemAtRow: 6] name] isEqual: @"-[Palette layout]"]
        && [[breakdown itemAtRow: 8][@"note"] isEqual: @"Not ranked: main, make_document"],
        @"hang breakdown rows in the report's order");
      NSString *selfShare = [[breakdown dataSource] outlineView: breakdown
        objectValueForTableColumn: [breakdown tableColumnWithIdentifier: @"self"] byItem: [breakdown itemAtRow: 1]];
      check([selfShare isEqual: @"35.0%"], [@"make_document's self share of the hang: " stringByAppendingString: selfShare]);
      check(NSMaxY([breakdown rectOfRow: breakdown.numberOfRows - 1])
              <= NSHeight([[[inspector valueForKey: @"breakdownScroll"] contentView] bounds]) + 1,
        @"every breakdown row is visible without scrolling");
      check(NSMaxX([breakdown rectOfColumn: 2])
              <= NSWidth([[[inspector valueForKey: @"breakdownScroll"] contentView] bounds]) + 1,
        @"the breakdown's share columns fit across the pane");
      NSTextView *detailText = [inspector valueForKey: @"text"];
      [[detailText layoutManager] ensureLayoutForTextContainer: [detailText textContainer]];
      check(NSHeight([[detailText layoutManager] usedRectForTextContainer: [detailText textContainer]])
              <= NSHeight([[[inspector valueForKey: @"textScroll"] contentView] bounds]) + 1,
        [NSString stringWithFormat: @"the hang's whole detail text fits its box, with no hidden lines (text %.0f, box %.0f)",
          NSHeight([[detailText layoutManager] usedRectForTextContainer: [detailText textContainer]]),
          NSHeight([[[inspector valueForKey: @"textScroll"] contentView] bounds])]);
      check([[detailText string] containsString: @"(main, make_document)"],
        @"the detail names the callers the by-total list does not rank");
      check([[detailText string] hasPrefix: @"Microhang lasting 400.00 ms. The table shows where its time went, as shares of its 40 main-thread samples"],
        @"the hang's detail starts with what the hang was");
      check([[[detail valueForKey: @"status"] stringValue] isEqual: @"1 hang of 250 ms or longer"], @"one hang, singular");
      NSTableView *stackTable = [inspector valueForKey: @"frames"];
      NSString *stackLabel = [[[stackTable tableColumnWithIdentifier: @"symbol"] headerCell] stringValue];
      check([stackLabel isEqual: @"One Sample (14 of 40 samples)"],
        [@"the hang's stack is labelled as one sample: " stringByAppendingString: stackLabel]);
      capture(hangController, output, @"hang-evidence.png");
      /* Dispatch the actual outline gesture. Merely changing the popup mode
         does not exercise rowDoubleClicked: or its inspection-range update. */
      NSRect rowRect = [outline rectOfRow: 0];
      NSPoint click = [outline convertPoint: NSMakePoint(NSMidX(rowRect), NSMidY(rowRect)) toView: nil];
      NSEvent *up = [NSEvent mouseEventWithType: NSLeftMouseUp location: click modifierFlags: 0
        timestamp: 2 windowNumber: hangWindow.windowNumber context: nil eventNumber: 2 clickCount: 2 pressure: 0];
      NSEvent *down = [NSEvent mouseEventWithType: NSLeftMouseDown location: click modifierFlags: 0
        timestamp: 1 windowNumber: hangWindow.windowNumber context: nil eventNumber: 1 clickCount: 2 pressure: 1];
      [NSApp postEvent: up atStart: YES];
      [NSApp sendEvent: down];
      check([[[detail valueForKey: @"mode"] titleOfSelectedItem] isEqual: @"Call Tree"],
        @"hang-row double-click enters wall call tree");
      GSPHang *hang = detail.renderer.hangAnalysis.hangs.firstObject;
      check([[detail valueForKey: @"start"] unsignedLongLongValue] == hang.startTime
        && [[detail valueForKey: @"end"] unsignedLongLongValue] == hang.endTime - 5000000,
        @"hang drill-down narrows the inspection range to the hang's own samples, as its breakdown counts them");
      check(![[inspector valueForKey: @"breakdownScroll"] isHidden] == NO,
        @"the call tree's inspector has no hang breakdown");
      check(outline.numberOfRows > 0, @"whole-hang wall stack tree");
      capture(hangController, output, @"hang-stacks.png"); [hangController close];
      NSString *source = [NSString stringWithFormat: @"%s:1", __FILE__];
      PDSourceWindowController *viewer = [[PDSourceWindowController alloc] initWithLocation: source];
      check([[[viewer valueForKey: @"source"] string] containsString: @"SPDX-License-Identifier"], @"source viewer loads actual file");
      capture(viewer, output, @"source.png"); [viewer close];
      [[NSFileManager defaultManager] removeItemAtPath: path error: NULL];
      printf("All %u investigation GUI checks passed.\n", checks);
    }
  return 0;
}
