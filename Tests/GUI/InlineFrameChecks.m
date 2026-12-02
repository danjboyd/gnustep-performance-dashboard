/* SPDX-License-Identifier: GPL-3.0-or-later */
#import <AppKit/AppKit.h>
#import <GSPerformance/GSPerformance.h>
#import "Dashboard/PDInspectorView.h"
#import "Dashboard/PDDetailController.h"
#import "Dashboard/PDTrackRenderer.h"

int main(int argc, char **argv)
{
  @autoreleasepool
    {
      if (argc < 3) return 2;
      [NSApplication sharedApplication];
      [GSPSymbolicator setResolvesSourcesAsynchronouslyOnMainThread: YES];
      GSPTrace *trace = [GSPTrace traceWithPath: [NSString stringWithUTF8String: argv[1]] error: NULL];
      GSPProcess *process = trace.targetProcess;
      if (!process.sampleCount) return 3;
      NSWindow *window = [[NSWindow alloc] initWithContentRect: NSMakeRect(30, 80, 900, 500)
        styleMask: NSTitledWindowMask | NSClosableWindowMask backing: NSBackingStoreBuffered defer: NO];
      [window setReleasedWhenClosed: NO];
      window.title = @"Inline Allocation Stack";
      PDInspectorView *inspector = [[PDInspectorView alloc] initWithFrame: [(NSView *)window.contentView bounds]];
      [window.contentView addSubview: inspector];
      [inspector showTitle: @"Allocation stack" text: @"Synthetic frames preserve each inline call site's source location."
        stack: process.samples[0].stack process: process];
      NSButton *lines = [inspector valueForKey: @"sourceLines"];
      lines.state = NSOnState;
      [lines performClick: nil]; [lines performClick: nil];
      NSTableView *table = [inspector valueForKey: @"frames"];
      NSDate *ready = [NSDate dateWithTimeIntervalSinceNow: 8];
      while (table.numberOfRows != 3 && ready.timeIntervalSinceNow > 0)
        [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode
          beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.01]];
      if (table.numberOfRows != 3) return 4;
      NSArray *names = @[@"forced_inline_accessor [inline]", @"inline_middle [inline]", @"real_caller"];
      NSArray *locations = @[@":302", @":401", @":501"];
      for (NSUInteger row = 0; row < names.count; row++)
        {
          id name = [table.dataSource tableView: table objectValueForTableColumn: [table tableColumnWithIdentifier: @"symbol"] row: row];
          id source = [table.dataSource tableView: table objectValueForTableColumn: [table tableColumnWithIdentifier: @"source"] row: row];
          if (![name isEqual: names[row]] || ![source hasSuffix: locations[row]]) return 5;
        }
      [window makeKeyAndOrderFront: nil];
      NSDate *until = [NSDate dateWithTimeIntervalSinceNow: 0.3];
      while (until.timeIntervalSinceNow > 0)
        {
          NSEvent *event = [NSApp nextEventMatchingMask: NSAnyEventMask untilDate: until
            inMode: NSDefaultRunLoopMode dequeue: YES];
          if (event) [NSApp sendEvent: event];
        }
      [NSApp updateWindows];
      /* A failed NSTask launch raises; uncaught, it opens a modal panel. */
      if (![[NSFileManager defaultManager] isExecutableFileAtPath: @"/usr/bin/import"])
        { fprintf(stderr, "inline GUI screenshot requires /usr/bin/import (ImageMagick)\n"); return 6; }
      NSTask *shot = [NSTask new];
      shot.launchPath = @"/usr/bin/import";
      shot.arguments = @[@"-window", @"root", [NSString stringWithUTF8String: argv[2]]];
      @try { [shot launch]; [shot waitUntilExit]; }
      @catch (NSException *e) { return 6; }
      if (shot.terminationStatus) return 6;
      GSPTrace *freshTrace = [GSPTrace traceWithPath: [NSString stringWithUTF8String: argv[1]] error: NULL];
      PDDetailController *detail = [[PDDetailController alloc] initWithFrame: NSMakeRect(0, 0, 760, 500) inspector: inspector];
      detail.renderer = [[PDTrackRenderer alloc] initWithTrace: freshTrace];
      [detail showInstrument: GSPInstrumentTimeProfiler];
      NSOutlineView *outline = [detail valueForKey: @"outline"];
      NSDate *treeReady = [NSDate dateWithTimeIntervalSinceNow: 8];
      BOOL foundInline = NO;
      while (!foundInline && treeReady.timeIntervalSinceNow > 0)
        {
          [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode
            beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.01]];
          for (NSInteger row = 0; row < outline.numberOfRows; row++)
            {
              GSPCallTreeNode *node = [outline itemAtRow: row];
              if ([node.name isEqual: @"forced_inline_accessor [inline]"])
                foundInline = node.selfWeight == 3;
            }
        }
      if (!foundInline) return 7;
      [window close];
      puts("PASS: three inspector frames, inline labels, distinct call-site source locations and screenshot.");
    }
  return 0;
}
