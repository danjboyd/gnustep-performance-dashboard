/* SPDX-License-Identifier: GPL-3.0-or-later */
#import "PDInvestigationWindowController.h"
#import "PDInspectorView.h"
#import "PDTheme.h"
#include <math.h>

@interface PDInvestigationWindowController () <NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate>
@end

@implementation PDInvestigationWindowController
{
  GSPTrace *_trace, *_baseline;
  GSPProcess *_process;
  BOOL _generations;
  NSTableView *_table;
  NSTextField *_status, *_name, *_markTime, *_observation;
  NSTextField *_beforeStart, *_beforeEnd, *_afterStart, *_afterEnd;
  NSPopUpButton *_choice, *_mode, *_cycle, *_beforeSignpost, *_afterSignpost, *_baselineRun;
  GSPTrace *(^_runLoader)(NSUInteger, NSError **);
  NSString *_currentRun;
  PDInspectorView *_inspector;
  NSMutableArray *_marks, *_rows;
  NSString *_marksPath;
}

static NSTextField *
field(NSView *view, NSString *value, NSRect rect, BOOL editable)
{
  NSTextField *f = [[NSTextField alloc] initWithFrame: rect];
  [f setStringValue: value]; [f setEditable: editable]; [f setSelectable: YES];
  if (!editable) { [f setBezeled: NO]; [f setDrawsBackground: NO]; }
  [f setFont: [PDTheme smallFont]];
  [f setAutoresizingMask: NSViewMinYMargin]; [view addSubview: f];
  return f;
}

static NSButton *
button(NSView *view, NSString *title, NSRect rect, id target, SEL action)
{
  NSButton *b = [[NSButton alloc] initWithFrame: rect];
  [b setTitle: title]; [b setBezelStyle: NSRoundedBezelStyle];
  [b setTarget: target]; [b setAction: action];
  [b setAutoresizingMask: NSViewMinYMargin]; [view addSubview: b];
  return b;
}

- (NSPopUpButton *) popup: (NSView *)view frame: (NSRect)frame titles: (NSArray *)titles
                   action: (SEL)action
{
  NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame: frame pullsDown: NO];
  [p addItemsWithTitles: titles]; [p setTarget: self]; [p setAction: action];
  [p setAutoresizingMask: NSViewMinYMargin]; [view addSubview: p];
  return p;
}

- (instancetype) initWithTrace: (GSPTrace *)trace process: (GSPProcess *)process
                   generations: (BOOL)generations start: (GSPTime)start end: (GSPTime)end
{
  NSWindow *w = [[NSWindow alloc] initWithContentRect: NSMakeRect(70, 70, 1100, 650)
    styleMask: NSTitledWindowMask | NSClosableWindowMask | NSResizableWindowMask
    backing: NSBackingStoreBuffered defer: NO];
  if ((self = [super initWithWindow: w]))
    {
      [[NSNotificationCenter defaultCenter] addObserver: self selector: @selector(sourceLocationsChanged:)
        name: GSPSymbolicatorSourceLocationsDidChangeNotification object: nil];
      _trace = trace; _process = process; _generations = generations;
      _rows = [NSMutableArray array]; _marks = [NSMutableArray array];
      [w setReleasedWhenClosed: NO]; [w setMinSize: NSMakeSize(1000, 500)];
      [w setDelegate: self];
      [w setTitle: generations ? @"Allocation Generations" : @"Compare Recordings"];
      NSView *v = w.contentView;
      CGFloat width = NSWidth(v.bounds), height = NSHeight(v.bounds);
      if (generations)
        {
          _marksPath = [trace.path stringByAppendingPathComponent:
            [NSString stringWithFormat: @"generations-%d.plist", process.pid]];
          NSArray *saved = [NSArray arrayWithContentsOfFile: _marksPath];
          uint64_t last = 0;
          for (id mark in saved)
            if ([mark isKindOfClass: [NSDictionary class]] && [mark[@"name"] isKindOfClass: [NSString class]]
                && [mark[@"time"] isKindOfClass: [NSNumber class]])
              {
                uint64_t time = [mark[@"time"] unsignedLongLongValue];
                if (time > last && time >= process.startTime && time <= process.endTime)
                  { [_marks addObject: mark]; last = time; }
              }
          field(v, @"Generation name", NSMakeRect(10, height - 30, 140, 20), NO);
          _name = field(v, @"Generation", NSMakeRect(150, height - 32, 180, 24), YES);
          field(v, @"End (seconds)", NSMakeRect(340, height - 30, 110, 20), NO);
          _markTime = field(v, [NSString stringWithFormat: @"%.9f", [trace relativeTime: end ?: process.endTime]],
            NSMakeRect(450, height - 32, 130, 24), YES);
          button(v, @"Mark Generation", NSMakeRect(590, height - 35, 160, 28), self, @selector(mark:));
          button(v, @"Mark Now", NSMakeRect(760, height - 35, 130, 28), self, @selector(markNow:));
          _choice = [self popup: v frame: NSMakeRect(10, height - 70, 470, 26) titles: @[] action: @selector(refresh:)];
          _mode = [self popup: v frame: NSMakeRect(490, height - 70, 250, 26)
            titles: @[@"Categories", @"Surviving Stacks", @"Surviving Allocations", @"Growth per Cycle"]
            action: @selector(refresh:)];
          /* Growth per Cycle: net live bytes per call site from the end of
             the first interval of a repeated signpost to the end of its
             last, so a request loop that keeps memory names its call site. */
          _cycle = [self popup: v frame: NSMakeRect(750, height - 70, 240, 26) titles: @[] action: @selector(refresh:)];
          [_cycle setToolTip: @"The repeated signpost interval whose ends mark the cycles (Growth per Cycle)"];
          [self fillCycles];
          field(v, @"Observe survival at (seconds)", NSMakeRect(10, height - 106, 210, 20), NO);
          _observation = field(v, [NSString stringWithFormat: @"%.9f", [trace relativeTime: process.endTime]],
            NSMakeRect(225, height - 108, 130, 24), YES);
          button(v, @"Refresh", NSMakeRect(370, height - 110, 110, 28), self, @selector(refresh:));
          button(v, @"Remove Last Mark", NSMakeRect(490, height - 110, 170, 28), self, @selector(removeMark:));
          [self rebuildGenerations];
        }
      else
        {
          button(v, @"Choose Baseline…", NSMakeRect(10, height - 38, 180, 30), self, @selector(chooseBaseline:));
          _choice = [self popup: v frame: NSMakeRect(200, height - 35, 240, 26)
            titles: @[@"CPU Self Time", @"Allocated Bytes", @"Leaked Bytes", @"Signpost Duration", @"File Bytes", @"Network Bytes", @"CPU Call Paths"] action: @selector(refresh:)];
          button(v, @"Compare", NSMakeRect(450, height - 38, 110, 30), self, @selector(refresh:));
          field(v, @"Baseline range (seconds)", NSMakeRect(10, height - 68, 180, 20), NO);
          _beforeStart = field(v, @"0", NSMakeRect(200, height - 70, 100, 24), YES);
          _beforeEnd = field(v, @"0", NSMakeRect(310, height - 70, 100, 24), YES);
          _beforeSignpost = [self popup: v frame: NSMakeRect(420, height - 70, 320, 26)
            titles: @[@"Choose a baseline first"] action: @selector(selectSignpost:)];
          field(v, @"Current range (seconds)", NSMakeRect(10, height - 104, 180, 20), NO);
          _afterStart = field(v, [NSString stringWithFormat: @"%.9f", start ? [trace relativeTime: start] : 0],
            NSMakeRect(200, height - 106, 100, 24), YES);
          _afterEnd = field(v, [NSString stringWithFormat: @"%.9f", end ? [trace relativeTime: end] : trace.duration],
            NSMakeRect(310, height - 106, 100, 24), YES);
          _afterSignpost = [self popup: v frame: NSMakeRect(420, height - 106, 320, 26)
            titles: @[] action: @selector(selectSignpost:)];
          [self fillSignposts: _afterSignpost trace: trace];
          NSTextField *explanation = field(v, @"Target processes only. Values are absolute; unequal workload lengths are not normalized.", NSMakeRect(10, height - 138, width - 20, 20), NO);
          [explanation setAutoresizingMask: NSViewWidthSizable | NSViewMinYMargin];
        }
      NSScrollView *scroll = [[NSScrollView alloc] initWithFrame: NSMakeRect(10, 40, width - 380, height - 184)];
      [scroll setAutoresizingMask: NSViewWidthSizable | NSViewHeightSizable];
      [scroll setHasVerticalScroller: YES]; [scroll setHasHorizontalScroller: YES];
      [scroll setBorderType: NSBezelBorder];
      _table = [[NSTableView alloc] initWithFrame: scroll.contentView.bounds];
      [_table setDataSource: self]; [_table setDelegate: self];
      [_table setUsesAlternatingRowBackgroundColors: YES];
      [_table setColumnAutoresizingStyle: NSTableViewNoColumnAutoresizing];
      [scroll setDocumentView: _table]; [v addSubview: scroll];
      _inspector = [[PDInspectorView alloc] initWithFrame: NSMakeRect(width - 360, 40, 350, height - 184)];
      [_inspector setAutoresizingMask: NSViewMinXMargin | NSViewHeightSizable]; [v addSubview: _inspector];
      _status = field(v, @"", NSMakeRect(10, 7, width - 20, 26), NO);
      [_status setAutoresizingMask: NSViewWidthSizable | NSViewMaxYMargin];
      [w setInitialFirstResponder: _generations ? (NSView *)_name : (NSView *)_beforeStart];
      [self refresh: nil];
      NSScreen *screen = w.screen ?: [NSScreen mainScreen];
      if (screen)
        {
          NSRect frame = w.frame, available = screen.visibleFrame;
          if (NSWidth(frame) > NSWidth(available))
            frame.size.width = MAX(w.minSize.width, NSWidth(available) - 16);
          if (NSHeight(frame) > NSHeight(available))
            frame.size.height = MAX(w.minSize.height, NSHeight(available) - 16);
          [w setFrame: [w constrainFrameRect: frame toScreen: screen] display: NO];
        }
    }
  return self;
}

- (BOOL) readTime: (NSTextField *)field trace: (GSPTrace *)trace result: (GSPTime *)time
{
  NSScanner *scanner = [NSScanner scannerWithString: field.stringValue];
  double value = 0;
  if (![scanner scanDouble: &value] || !scanner.isAtEnd || !isfinite(value)
      || value < 0 || value > trace.duration + 1e-9)
    { [_status setStringValue: @"Enter a finite time within the recording, in seconds."]; return NO; }
  /* Round the relative offset before adding the integer clock origin;
     adding the origin as a double can lose nanoseconds at range boundaries. */
  *time = value >= trace.duration ? trace.endTime
    : trace.startTime + (GSPTime)roundl((long double)value * 1e9L);
  return YES;
}

- (void) rebuildGenerations
{
  [_choice removeAllItems];
  for (NSDictionary *mark in _marks)
    [_choice addItemWithTitle: [NSString stringWithFormat: @"%@ — through %.6f s", mark[@"name"],
      [_trace relativeTime: [mark[@"time"] unsignedLongLongValue]]]];
  [_choice addItemWithTitle: @"After last mark (through end of recording)"];
  [_choice selectItemAtIndex: _marks.count];
}

- (void) mark: (id)sender
{
  GSPTime time;
  if (![self readTime: _markTime trace: _trace result: &time]) return;
  GSPTime previous = _marks.count ? [[_marks lastObject][@"time"] unsignedLongLongValue] : _process.startTime - 1;
  if (time <= previous || time > _process.endTime || !_name.stringValue.length)
    { [_status setStringValue: @"Marks must increase, fall within this process recording, and have a name."]; return; }
  [_marks addObject: @{ @"name": _name.stringValue, @"time": @(time) }];
  if (![_marks writeToFile: _marksPath atomically: YES])
    { [_marks removeLastObject]; [_status setStringValue: @"Cannot save generation marks to this trace. Save a writable copy first."]; return; }
  [self rebuildGenerations]; [_choice selectItemAtIndex: _marks.count - 1];
  [self refresh: nil];
}

- (void) markNow: (id)sender
{
  /* The owning trace window reloads the live process. Do not consume its
     changedOnLastReload flag here. Use the latest received event time. */
  NSString *time = [NSString stringWithFormat: @"%.9f", [_trace relativeTime: _process.endTime]];
  [_markTime setStringValue: time]; [_observation setStringValue: time];
  [self mark: sender];
}

- (void) removeMark: (id)sender
{
  if (!_marks.count) return;
  id last = _marks.lastObject;
  [_marks removeLastObject];
  if (![_marks writeToFile: _marksPath atomically: YES])
    { [_marks addObject: last]; [_status setStringValue: @"Cannot save generation marks."]; return; }
  [self rebuildGenerations]; [self refresh: nil];
}

- (void) columns: (NSArray *)names
{
  for (NSTableColumn *column in [_table.tableColumns copy]) [_table removeTableColumn: column];
  for (NSUInteger i = 0; i < names.count; i++)
    {
      NSTableColumn *c = [[NSTableColumn alloc] initWithIdentifier: @(i)];
      [c.headerCell setStringValue: names[i]]; [c setEditable: NO];
      NSFont *font = c.headerCell.font ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];
      CGFloat title = [names[i] sizeWithAttributes: @{NSFontAttributeName: font}].width;
      CGFloat minimum = ceil(title) + 16;
      if (i)
        {
          NSString *sample = [self showsGrowth] ? (i == 2 ? @"+123456789" : @"+123.45 GiB")
            : _generations ? (i == 2 ? @"123456789" : @"123.45 GiB")
            : (i == 4 ? @"+1000.0%" : ([GSPComparison kindIsTime: _choice.indexOfSelectedItem]
              ? @"-0.000000 s" : @"-123456789 B"));
          NSFont *dataFont = c.dataCell.font ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];
          minimum = MAX(minimum, ceil([sample sizeWithAttributes: @{NSFontAttributeName: dataFont}].width) + 16);
        }
      [c setMinWidth: minimum];
      [_table addTableColumn: c];
    }
  [self layoutColumns];
}

- (void) layoutColumns
{
  NSArray *columns = _table.tableColumns;
  if (!columns.count) return;
  NSScrollView *scroll = _table.enclosingScrollView;
  NSView *content = self.window.contentView;
  CGFloat contentWidth = NSWidth(content.bounds);
  CGFloat spacing = _table.intercellSpacing.width * columns.count;
  CGFloat minimum = spacing;
  for (NSTableColumn *column in columns) minimum += column.minWidth;
  NSRect inspectorFrame = _inspector.frame;
  CGFloat preferredInspector = MIN(350, MAX(300, floor(contentWidth * .30)));
  /* Font metrics can make the table's readable minimum wider than its
     usual share. Give it space from the inspector, retaining the inspector's
     own headings and accounting for the table's borders and scroller. */
  CGFloat scrollTrim = NSWidth(scroll.frame) - NSWidth(scroll.contentView.bounds);
  CGFloat availableInspector = contentWidth - 30 - minimum - scrollTrim;
  inspectorFrame.size.width = MAX([_inspector minimumWidth], MIN(preferredInspector, availableInspector));
  inspectorFrame.origin.x = contentWidth - 10 - inspectorFrame.size.width;
  [_inspector setFrame: inspectorFrame];
  NSRect tableFrame = scroll.frame;
  tableFrame.size.width = inspectorFrame.origin.x - 20;
  [scroll setFrame: tableFrame];
  CGFloat width = MAX(minimum, floor(NSWidth(scroll.contentView.bounds)));
  CGFloat extra = width - minimum;
  for (NSUInteger i = 0; i < columns.count; i++)
    {
      NSTableColumn *column = columns[i];
      /* Keep each heading readable before giving the name column most of
         the remaining space. A small window must not squeeze the last
         numeric column to zero. */
      CGFloat share = columns.count == 1 ? 1 : (i == 0 ? .55 : .45 / (columns.count - 1));
      [column setWidth: column.minWidth + extra * share];
    }
  [_table setFrameSize: NSMakeSize(width, NSHeight(_table.frame))];
}

- (void) windowDidResize: (NSNotification *)notification
{
  [self layoutColumns];
}

- (void) dealloc
{
  [[NSNotificationCenter defaultCenter] removeObserver: self];
}

- (void) sourceLocationsChanged: (NSNotification *)notification
{
  if (!self.window.isVisible || (notification.object != _process.symbolicator
      && notification.object != _baseline.targetProcess.symbolicator)) return;
  NSInteger row = _table.selectedRow;
  [self refresh: nil];
  if (row >= 0 && row < _table.numberOfRows)
    [_table selectRowIndexes: [NSIndexSet indexSetWithIndex: row] byExtendingSelection: NO];
}

- (void) refresh: (id)sender
{
  [_rows removeAllObjects]; [_inspector clear]; [_table reloadData];
  /* An analysis that runs out of memory raises; say so here instead of
     taking the app down.  */
  @try
    {
      if (_generations) [self showGeneration]; else [self compare];
    }
  /* __unsafe_unretained works around an observed failure, not an ARC rule:
     with clang 19, libobjc2 2.3 and gnustep-base 1.31, a strong catch
     variable that is rethrown frees an NSObject-derived exception before
     the next handler gets it (GSPerformanceTests
     testRethrownExceptionSurvives).  */
  @catch (__unsafe_unretained NSException *e)
    {
      if (![[e name] isEqual: NSMallocException])
        @throw;
      [_rows removeAllObjects];
      [_status setStringValue: [NSString stringWithFormat: @"Out of memory: %@", [e reason]]];
    }
  [_table reloadData];
}

- (BOOL) showsGrowth
{
  return _generations && _mode.indexOfSelectedItem == 3;
}

/* Repeated intervals, by name and then by name and message, most frequent
   first; at most 40 choices. */
- (void) fillCycles
{
  [_cycle removeAllItems];
  NSCountedSet *byMessage = [NSCountedSet set];
  NSCountedSet *byName = [NSCountedSet set];
  for (GSPSignpost *post in _process.signposts)
    {
      if (post.isEvent || post.isOpen || !post.name) continue;
      [byName addObject: post.name];
      NSString *message = post.beginMessage.length ? post.beginMessage : post.endMessage;
      if (message.length) [byMessage addObject: @[post.name, message]];
    }
  for (NSString *name in [GSPGrowthAnalysis cycleNamesInProcess: _process])
    {
      if (_cycle.numberOfItems >= 40) break;
      [_cycle addItemWithTitle: [NSString stringWithFormat: @"Cycle: %@ (%lu)", name,
        (unsigned long)[byName countForObject: name]]];
      [_cycle.lastItem setRepresentedObject: @[name]];
      NSMutableArray *messages = [NSMutableArray array];
      for (NSArray *key in byMessage)
        if ([key[0] isEqual: name] && [byMessage countForObject: key] >= 2
            && [byMessage countForObject: key] < [byName countForObject: name])
          [messages addObject: key];
      [messages sortUsingComparator: ^NSComparisonResult(NSArray *a, NSArray *b) {
        NSUInteger x = [byMessage countForObject: a], y = [byMessage countForObject: b];
        if (x != y) return x > y ? NSOrderedAscending : NSOrderedDescending;
        return [a[1] compare: b[1]];
      }];
      for (NSArray *key in messages)
        {
          if (_cycle.numberOfItems >= 40) break;
          [_cycle addItemWithTitle: [NSString stringWithFormat: @"Cycle: %@ — %@ (%lu)", name, key[1],
            (unsigned long)[byMessage countForObject: key]]];
          [_cycle.lastItem setRepresentedObject: key];
        }
    }
  if (!_cycle.numberOfItems)
    [_cycle addItemWithTitle: @"No repeated signpost intervals"];
}

- (void) showGrowth
{
  [self columns: @[@"Call Site", @"Net Bytes", @"Net Count", @"Per Cycle"]];
  NSArray *key = _cycle.selectedItem.representedObject;
  if (!key)
    {
      [_status setStringValue: @"Growth per Cycle needs a signpost interval that repeats, such as one per request (record with Points of Interest)."];
      return;
    }
  NSString *name = key[0], *message = key.count > 1 ? key[1] : nil;
  NSArray *ends = [GSPGrowthAnalysis cycleEndsInProcess: _process name: name message: message];
  if (ends.count < 2)
    { [_status setStringValue: @"Growth per Cycle needs at least two closed intervals."]; return; }
  GSPTime from = [ends[0] unsignedLongLongValue], to = [ends.lastObject unsignedLongLongValue];
  GSPAllocationAnalysis *analysis = [[GSPAllocationAnalysis alloc] initWithProcess: _process];
  GSPGrowthAnalysis *growth = [[GSPGrowthAnalysis alloc] initWithAllocations: analysis process: _process
    from: from to: to cycles: ends.count - 1];
  int64_t cycles = (int64_t)growth.cycles;
  for (GSPGrowthSite *site in growth.sites)
    [_rows addObject: @{ @"cells": @[site.name, GSPFormatSignedBytes(site.netBytes),
        [NSString stringWithFormat: @"%+lld", (long long)site.netCount],
        GSPFormatSignedBytes(site.netBytes / cycles)],
      @"stack": @(site.stack),
      @"detail": [NSString stringWithFormat: @"%@\nKept: %@ in %llu blocks allocated after %.6f s and alive at %.6f s.\nReleased: %@ in %llu older blocks freed in that time.\nPer cycle: %@ over %lld cycles.\nGrowth is memory still allocated, not necessarily leaked. It counts every thread's allocations between the interval ends, not only those inside the intervals. The stack shown is the site's largest kept block.",
        site.name, [GSPAllocationAnalysis formatBytes: site.keptBytes], (unsigned long long)site.keptCount,
        [_trace relativeTime: from], [_trace relativeTime: to],
        [GSPAllocationAnalysis formatBytes: site.releasedBytes], (unsigned long long)site.releasedCount,
        GSPFormatSignedBytes(site.netBytes / cycles), (long long)cycles] }];
  [_status setStringValue: [NSString stringWithFormat: @"%lld cycles of %@%@, %.6f–%.6f s: net %@, %@ per cycle (%@ kept, %@ released).",
    (long long)cycles, name, message ? [NSString stringWithFormat: @" — %@", message] : @"",
    [_trace relativeTime: from], [_trace relativeTime: to], GSPFormatSignedBytes(growth.netBytes),
    GSPFormatSignedBytes(growth.netBytes / cycles), [GSPAllocationAnalysis formatBytes: growth.keptBytes],
    [GSPAllocationAnalysis formatBytes: growth.releasedBytes]]];
}

- (void) showGeneration
{
  BOOL growth = [self showsGrowth];
  [_choice setEnabled: !growth]; [_observation setEnabled: !growth]; [_cycle setEnabled: growth];
  if (growth) { [self showGrowth]; return; }
  /* Only Categories has an allocated total; the stack and allocation
     lists would show an empty column.  */
  NSArray *columns = @[@"Category / Stack / Address", @"Surviving Bytes", @"Surviving Count"];
  [self columns: _mode.indexOfSelectedItem == 0 ? [columns arrayByAddingObject: @"Allocated Bytes"] : columns];
  NSUInteger index = _choice.indexOfSelectedItem;
  GSPTime start = index ? [_marks[index - 1][@"time"] unsignedLongLongValue] + 1 : _process.startTime;
  GSPTime end = index < _marks.count ? [_marks[index][@"time"] unsignedLongLongValue] : _process.endTime;
  GSPTime observed;
  if (![self readTime: _observation trace: _trace result: &observed]) return;
  if (observed < end) { [_status setStringValue: @"Survival checkpoint must be at or after the generation end."]; return; }
  if (start > end) { [_status setStringValue: @"There are no allocations after the last mark."]; return; }
  GSPAllocationAnalysis *analysis = [[GSPAllocationAnalysis alloc] initWithProcess: _process];
  if (_mode.indexOfSelectedItem == 0)
    for (GSPAllocationCategory *c in [analysis categoriesFrom: start to: end survivingAt: observed])
      [_rows addObject: @{ @"cells": @[c.name, [GSPAllocationAnalysis formatBytes: c.persistentBytes],
        @(c.persistentCount).stringValue, [GSPAllocationAnalysis formatBytes: c.totalBytes]],
        @"detail": @"Surviving means still allocated at the observation checkpoint. It does not mean leaked. Select Surviving Stacks or Surviving Allocations to inspect allocation sites." }];
  else if (_mode.indexOfSelectedItem == 1)
    {
      GSPCallTree *tree = [analysis callTreeFrom: start to: end survivingAt: observed
        persistentOnly: YES options: GSPCallTreeInvert];
      for (GSPCallTreeNode *node in tree.root.children)
        [_rows addObject: @{ @"cells": @[node.name, [GSPAllocationAnalysis formatBytes: node.totalWeight],
          @(node.sampleCount).stringValue], @"stack": @(node.heaviestStack),
          @"detail": @"Surviving allocations grouped by leaf function. The inspector shows a representative allocation stack." }];
    }
  else
    {
      NSIndexSet *records = [analysis recordsInCategory: UINT32_MAX from: start to: end
        survivingAt: observed persistentOnly: YES];
      [records enumerateIndexesUsingBlock: ^(NSUInteger i, BOOL *stop) {
        if (_rows.count >= 50000) { *stop = YES; return; }
        const GSPAllocationRecord *r = &analysis.records[i];
        [_rows addObject: @{ @"cells": @[[NSString stringWithFormat: @"0x%llx %@", (unsigned long long)r->address, analysis.categoryNames[r->category]],
          [GSPAllocationAnalysis formatBytes: r->size], @"1"], @"stack": @(r->stack),
          @"detail": [NSString stringWithFormat: @"Allocated at %.6f s. Alive at %.6f s. %@",
            [_trace relativeTime: r->allocTime], [_trace relativeTime: observed],
            r->freeTime ? [NSString stringWithFormat: @"Freed at %.6f s.", [_trace relativeTime: r->freeTime]] : @"Not freed in this recording."] }];
      }];
    }
  [_status setStringValue: [NSString stringWithFormat: @"Created %.6f–%.6f s; observed %.6f s. %@",
    [_trace relativeTime: start], [_trace relativeTime: end], [_trace relativeTime: observed],
    _rows.count >= 50000 ? @"First 50,000 allocations shown." : @"Marks are saved in the trace bundle."]];
}

- (void) fillSignposts: (NSPopUpButton *)popup trace: (GSPTrace *)trace
{
  [popup removeAllItems]; [popup addItemWithTitle: @"Manual range / choose signpost"];
  for (GSPSignpost *s in trace.targetProcess.signposts)
    if (!s.isEvent && !s.isOpen)
      {
        [popup addItemWithTitle: [NSString stringWithFormat: @"%@ / %@ / %@ at %.6f s", s.subsystem, s.category, s.name, [trace relativeTime: s.beginTime]]];
        [popup.lastItem setRepresentedObject: s];
      }
}

- (void) selectSignpost: (NSPopUpButton *)sender
{
  GSPSignpost *s = sender.selectedItem.representedObject;
  if (!s) return;
  BOOL before = sender == _beforeSignpost;
  GSPTrace *trace = before ? _baseline : _trace;
  [(before ? _beforeStart : _afterStart) setStringValue: [NSString stringWithFormat: @"%.9f", [trace relativeTime: s.beginTime]]];
  [(before ? _beforeEnd : _afterEnd) setStringValue: [NSString stringWithFormat: @"%.9f", [trace relativeTime: s.endTime]]];
  [self refresh: nil];
}

- (void) chooseBaseline: (id)sender
{
  NSOpenPanel *panel = [NSOpenPanel openPanel];
  [panel setTitle: @"Choose baseline trace"]; [panel setCanChooseDirectories: YES]; [panel setCanChooseFiles: NO];
  if ([panel runModal] != NSOKButton) return;
  NSError *error = nil;
  GSPTrace *baseline = [GSPTrace traceWithPath: panel.URL.path error: &error];
  if (!baseline) { [_status setStringValue: error.localizedDescription]; return; }
  [_baselineRun selectItemAtIndex: 0];
  [self useBaseline: baseline title: [NSString stringWithFormat: @"Compare %@ → %@",
    baseline.path.lastPathComponent, _trace.path.lastPathComponent]];
}

- (void) useBaseline: (GSPTrace *)baseline title: (NSString *)title
{
  _baseline = baseline;
  [_beforeStart setStringValue: @"0"];
  [_beforeEnd setStringValue: [NSString stringWithFormat: @"%.9f", baseline.duration]];
  [self fillSignposts: _beforeSignpost trace: baseline];
  [self.window setTitle: title];
  [self refresh: nil];
}

- (void) offerBaselineRuns: (NSArray *)titles current: (NSString *)current
                  selected: (NSUInteger)selected
                    loader: (GSPTrace *(^)(NSUInteger, NSError **))loader
{
  if (_generations || titles.count == 0) return;
  _runLoader = [loader copy];
  _currentRun = [current copy];
  NSView *v = self.window.contentView;
  _baselineRun = [self popup: v frame: NSMakeRect(570, NSHeight(v.bounds) - 35, 320, 26)
    titles: @[@"Baseline: another run of this set…"] action: @selector(chooseBaselineRun:)];
  [_baselineRun setToolTip: [NSString stringWithFormat: @"Compare another run of this run set with %@", current]];
  for (NSUInteger i = 0; i < titles.count; i++)
    {
      [_baselineRun addItemWithTitle: [NSString stringWithFormat: @"Baseline: %@", titles[i]]];
      [_baselineRun.lastItem setTag: (NSInteger)i];
    }
  if (selected < titles.count)
    {
      [_baselineRun selectItemAtIndex: (NSInteger)selected + 1];
      [self chooseBaselineRun: _baselineRun];
    }
}

- (void) chooseBaselineRun: (NSPopUpButton *)sender
{
  if (sender.indexOfSelectedItem < 1 || !_runLoader) return;
  NSError *error = nil;
  GSPTrace *baseline = _runLoader((NSUInteger)sender.selectedItem.tag, &error);
  if (!baseline)
    {
      [sender selectItemAtIndex: 0];
      [_status setStringValue: error.localizedDescription ?: @"Cannot read that run."];
      return;
    }
  NSString *name = [[sender.titleOfSelectedItem substringFromIndex: [@"Baseline: " length]]
    componentsSeparatedByString: @" · "].firstObject;
  [self useBaseline: baseline title: [NSString stringWithFormat: @"Compare %@ → %@", name,
    [_currentRun componentsSeparatedByString: @" · "].firstObject]];
  if ([sender.titleOfSelectedItem hasSuffix: @" (not usable)"])
    [_status setStringValue: [@"The baseline run is not usable (see its tooltip in the trace window); treat these deltas with care. "
      stringByAppendingString: _status.stringValue]];
}

- (void) compare
{
  [self columns: @[@"Function / Category / Call Path", @"Before", @"After", @"Delta", @"Change"]];
  if (!_baseline) { [_status setStringValue: @"Choose a baseline recording. Current values come from this trace’s target process."]; return; }
  GSPTime bs, be, as, ae;
  if (![self readTime: _beforeStart trace: _baseline result: &bs]
      || ![self readTime: _beforeEnd trace: _baseline result: &be]
      || ![self readTime: _afterStart trace: _trace result: &as]
      || ![self readTime: _afterEnd trace: _trace result: &ae]) return;
  if (bs > be || as > ae) { [_status setStringValue: @"Range start must not exceed range end."]; return; }
  GSPComparisonKind kind = (GSPComparisonKind)_choice.indexOfSelectedItem;
  if (kind == GSPCompareLeaks && (_baseline.targetProcess.leakScanUnavailable || _trace.targetProcess.leakScanUnavailable))
    { [_status setStringValue: @"Leak comparison unavailable: a recording reports failed memory reads."]; return; }
  NSArray *required = @[GSPInstrumentTimeProfiler, GSPInstrumentAllocations, GSPInstrumentLeaks,
    GSPInstrumentPointsOfInterest, GSPInstrumentFileActivity, GSPInstrumentNetwork, GSPInstrumentTimeProfiler];
  NSString *instrument = required[kind];
  for (GSPTrace *trace in @[_baseline, _trace])
    if (![trace.instrumentIdentifiers containsObject: instrument]
        && !([instrument isEqual: GSPInstrumentTimeProfiler] && [trace.instrumentIdentifiers containsObject: GSPInstrumentSystemProfiler]))
      { [_status setStringValue: @"Both recordings must include the selected instrument; missing data is not zero."]; return; }
  if (kind == GSPCompareLeaks)
    {
      for (NSUInteger i = 0; i < 2; i++)
        {
          GSPProcess *process = i ? _trace.targetProcess : _baseline.targetProcess;
          GSPTime limit = i ? ae : be;
          BOOL available = NO;
          for (GSPLeakSnapshot *snapshot in process.leakSnapshots)
            if (snapshot.time <= limit) available = YES;
          if (!available)
            { [_status setStringValue: @"No leak snapshot exists at or before one of the selected range ends."]; return; }
        }
    }
  BOOL seconds = [GSPComparison kindIsTime: kind];
  for (GSPComparisonRow *r in [GSPComparison compare: _baseline start: bs end: be with: _trace start: as end: ae kind: kind])
    {
      NSString *(^value)(double) = ^NSString *(double x) {
        return [NSString stringWithFormat: seconds ? @"%.6f s" : @"%.0f B", x];
      };
      [_rows addObject: @{ @"cells": @[r.name, value(r.before), value(r.after), value(r.delta),
        isnan(r.percentChange) ? @"New" : [NSString stringWithFormat: @"%+.1f%%", r.percentChange]],
        @"detail": [NSString stringWithFormat: @"%@\nBefore: %@\nAfter: %@\nDelta: %@\n%@", r.name, value(r.before), value(r.after), value(r.delta),
          kind == GSPCompareCPUCallPaths ? @"Call path values are inclusive; do not sum parent and child rows." : @"Absolute values; match equivalent workloads before interpreting changes."] }];
    }
  NSArray *warnings = [[_baseline qualityWarningsIncludingIncomplete: YES]
    arrayByAddingObjectsFromArray: [_trace qualityWarningsIncludingIncomplete: YES]];
  [_status setStringValue: warnings.count ? [NSString stringWithFormat: @"Recording quality: %@", [warnings componentsJoinedByString: @"; "]]
    : [NSString stringWithFormat: @"%lu changed rows. %@", (unsigned long)_rows.count,
      kind == GSPCompareLeaks ? @"Leaks use the latest snapshot at or before each range end." : @"Positive deltas mean growth; sampling differences may be noise."]];
}

- (NSInteger) numberOfRowsInTableView: (NSTableView *)table { return _rows.count; }
- (id) tableView: (NSTableView *)table objectValueForTableColumn: (NSTableColumn *)column row: (NSInteger)row
{ return _rows[row][@"cells"][[column.identifier unsignedIntegerValue]]; }
- (void) tableViewSelectionDidChange: (NSNotification *)note
{
  NSInteger row = _table.selectedRow;
  if (row < 0 || row >= (NSInteger)_rows.count) { [_inspector clear]; return; }
  NSDictionary *r = _rows[row];
  [_inspector showTitle: @"Extended Detail" text: r[@"detail"] stack: [r[@"stack"] unsignedIntValue] process: _process];
}
@end
