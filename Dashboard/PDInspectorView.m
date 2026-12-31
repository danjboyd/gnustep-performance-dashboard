/* SPDX-License-Identifier: GPL-3.0-or-later */
#import "PDInspectorView.h"
#import "PDTheme.h"
#import "PDSourceWindowController.h"
#include <math.h>

@interface PDInspectorView () <NSTableViewDataSource, NSTableViewDelegate,
                                NSOutlineViewDataSource, NSOutlineViewDelegate>
@end

@implementation PDInspectorView
{
  PDSourceWindowController *_sourceWindow;
  NSTextField *_title;
  NSTextView *_text;
  NSScrollView *_textScroll;
  NSTableView *_frames;
  NSScrollView *_framesScroll;
  NSButton *_sourceLines;
  GSPProcess *_process;
  uint32_t _stack;
  NSMutableArray *_symbols;     /* GSPSymbol */
  NSMutableArray *_addresses;   /* NSNumber */
  NSMutableArray *_lines;       /* NSString or NSNull */
  NSOutlineView *_breakdown;    /* a hang's top functions, by self and by total */
  NSScrollView *_breakdownScroll;
  GSPHangBreakdown *_hangBreakdown;
  NSArray *_groups;             /* NSString group titles */
  NSArray *_groupRows;          /* NSArray of GSPCallTreeNode per group */
}

/* The breakdown pane's starting height; it follows its rows (see
   breakdownHeight).  */
static const CGFloat PDBreakdownHeight = 196;
static const CGFloat PDShareColumnWidth = 64;

- (instancetype) initWithFrame: (NSRect)frame
{
  if ((self = [super initWithFrame: frame]) != nil)
    {
      [[NSNotificationCenter defaultCenter] addObserver: self selector: @selector(sourceLocationsChanged:)
        name: GSPSymbolicatorSourceLocationsDidChangeNotification object: nil];
      CGFloat w = frame.size.width, h = frame.size.height;

      _title = [[NSTextField alloc] initWithFrame: NSMakeRect(6, h - 26, w - 12, 20)];
      [_title setEditable: NO];
      [_title setSelectable: YES];
      [_title setBezeled: NO];
      [_title setDrawsBackground: NO];
      [_title setFont: [PDTheme boldLabelFont]];
      [_title setStringValue: @"Extended Detail"];
      [_title setAutoresizingMask: NSViewWidthSizable | NSViewMinYMargin];
      [self addSubview: _title];

      _textScroll = [[NSScrollView alloc] initWithFrame: NSMakeRect(4, h - 120, w - 8, 92)];
      [_textScroll setHasVerticalScroller: YES];
      [_textScroll setBorderType: NSBezelBorder];
      [_textScroll setAutoresizingMask: NSViewWidthSizable | NSViewMinYMargin];
      _text = [[NSTextView alloc] initWithFrame: [[_textScroll contentView] bounds]];
      [_text setEditable: NO];
      [_text setSelectable: YES];
      [_text setFont: [PDTheme smallFont]];
      [_text setAutoresizingMask: NSViewWidthSizable];
      [_textScroll setDocumentView: _text];
      [self addSubview: _textScroll];

      _sourceLines = [[NSButton alloc] initWithFrame: NSMakeRect(4, h - 146, w - 8, 20)];
      [_sourceLines setButtonType: NSSwitchButton];
      [_sourceLines setTitle: @"Source lines (double-click a frame to open)"];
      [_sourceLines setFont: [PDTheme smallFont]];
      [_sourceLines setTarget: self];
      [_sourceLines setAction: @selector(toggleLines:)];
      [_sourceLines setAutoresizingMask: NSViewWidthSizable | NSViewMinYMargin];
      [self addSubview: _sourceLines];

      _framesScroll = [[NSScrollView alloc] initWithFrame: NSMakeRect(4, 4, w - 8, h - 154)];
      [_framesScroll setHasVerticalScroller: YES];
      [_framesScroll setHasHorizontalScroller: YES];
      [_framesScroll setBorderType: NSBezelBorder];
      [_framesScroll setAutoresizingMask: NSViewWidthSizable | NSViewHeightSizable];
      _frames = [[NSTableView alloc] initWithFrame: [[_framesScroll contentView] bounds]];
      NSTableColumn *sym = [[NSTableColumn alloc] initWithIdentifier: @"symbol"];
      [[sym headerCell] setStringValue: @"Stack Trace"];
      [sym setWidth: 250];
      [sym setEditable: NO];
      [_frames addTableColumn: sym];
      NSTableColumn *lib = [[NSTableColumn alloc] initWithIdentifier: @"library"];
      [[lib headerCell] setStringValue: @"Library"];
      [lib setWidth: 150];
      [lib setEditable: NO];
      [_frames addTableColumn: lib];
      NSTableColumn *src = [[NSTableColumn alloc] initWithIdentifier: @"source"];
      [[src headerCell] setStringValue: @"Source"];
      [src setWidth: 140];
      [src setEditable: NO];
      [_frames addTableColumn: src];
      [_frames setDataSource: self];
      [_frames setDelegate: self];
      [_frames setTarget: self];
      [_frames setDoubleAction: @selector(openSource:)];
      [_frames setUsesAlternatingRowBackgroundColors: YES];
      [_frames setColumnAutoresizingStyle: NSTableViewNoColumnAutoresizing];
      [_framesScroll setDocumentView: _frames];
      [self addSubview: _framesScroll];

      _breakdownScroll = [[NSScrollView alloc] initWithFrame: NSMakeRect(4, 0, w - 8, PDBreakdownHeight)];
      [_breakdownScroll setHasVerticalScroller: YES];
      [_breakdownScroll setBorderType: NSBezelBorder];
      [_breakdownScroll setAutoresizingMask: NSViewWidthSizable | NSViewMinYMargin];
      _breakdown = [[NSOutlineView alloc] initWithFrame: [[_breakdownScroll contentView] bounds]];
      NSArray *columns = @[@[@"function", @"Where the Time Went"], @[@"self", @"Self %"], @[@"total", @"Total %"]];
      for (NSArray *c in columns)
        {
          NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier: c[0]];
          [[column headerCell] setStringValue: c[1]];
          [column setWidth: [c[0] isEqual: @"function"] ? 200 : PDShareColumnWidth];
          [column setEditable: NO];
          [_breakdown addTableColumn: column];
          if ([c[0] isEqual: @"function"])
            [_breakdown setOutlineTableColumn: column];
        }
      /* Compact rows in the small font: both lists stay in view, with room
         left for the stack, in tall-row themes too.  */
      [_breakdown setRowHeight: MAX(18, ceil([[PDTheme smallFont] defaultLineHeightForFont]) + 6)];
      [_breakdown setDataSource: self];
      [_breakdown setDelegate: self];
      [_breakdown setUsesAlternatingRowBackgroundColors: YES];
      [_breakdownScroll setDocumentView: _breakdown];
      [_breakdownScroll setHidden: YES];
      [self addSubview: _breakdownScroll];

      _symbols = [NSMutableArray array];
      _addresses = [NSMutableArray array];
      _lines = [NSMutableArray array];
      [self layoutStackColumns];
    }
  return self;
}

- (void) dealloc
{
  [[NSNotificationCenter defaultCenter] removeObserver: self];
}

- (void) sourceLocationsChanged: (NSNotification *)notification
{
  if (_stack && notification.object == _process.symbolicator)
    {
      GSPHangBreakdown *breakdown = _hangBreakdown;
      NSString *label = [[[_frames tableColumnWithIdentifier: @"symbol"] headerCell] stringValue];
      [self showTitle: [_title.stringValue copy] text: [_text.string copy] stack: _stack process: _process];
      if (breakdown != nil)
        [self setBreakdown: breakdown stackLabel: label];
    }
}

- (void) layoutStackColumns
{
  if (!_frames) return;
  CGFloat minimum = _frames.intercellSpacing.width * _frames.tableColumns.count;
  for (NSTableColumn *column in _frames.tableColumns)
    {
      NSFont *font = column.headerCell.font ?: [NSFont systemFontOfSize: [NSFont systemFontSize]];
      [column setMinWidth: ceil([column.headerCell.stringValue
        sizeWithAttributes: @{NSFontAttributeName: font}].width) + 16];
      minimum += column.minWidth;
    }
  CGFloat width = MAX(minimum, floor(NSWidth(_framesScroll.contentView.bounds)));
  for (NSTableColumn *column in _frames.tableColumns)
    [column setWidth: column.minWidth + (width - minimum)
      * ([column.identifier isEqual: @"symbol"] ? .6 : .2)];
  [_frames setFrameSize: NSMakeSize(width, NSHeight(_frames.frame))];
}

/* Every row of the breakdown and its header, in the theme's row height, but
   at most half of the pane, so the stack keeps room.  */
- (CGFloat) breakdownHeight
{
  NSInteger rows = [_breakdown numberOfRows];
  CGFloat row = [_breakdown rowHeight] + _breakdown.intercellSpacing.height;
  CGFloat header = NSHeight([[_breakdown headerView] frame]);
  CGFloat wanted = ceil(rows * row + header + 6);
  return MAX(row * 2 + header, MIN(wanted, floor(NSHeight(self.bounds) / 2)));
}

/* With a hang's breakdown, it goes below the text and the stack moves down
   to make room; otherwise the pane is as before.  */
- (void) layoutBreakdown
{
  CGFloat w = NSWidth(self.bounds), h = NSHeight(self.bounds);
  BOOL shown = _hangBreakdown != nil;
  /* A hang's text can be longer than the box, and some themes show no
     scroller until it is touched: the box grows to fit it, up to 40%
     of the pane.  */
  CGFloat textHeight = 92;
  if (shown)
    {
      [[_text layoutManager] ensureLayoutForTextContainer: [_text textContainer]];
      CGFloat used = NSHeight([[_text layoutManager] usedRectForTextContainer: [_text textContainer]]);
      textHeight = MAX(92, MIN(ceil(used + 2 * [_text textContainerInset].height + 8), floor(h * 0.4)));
    }
  CGFloat grow = textHeight - 92;
  [_textScroll setFrame: NSMakeRect(4, h - 28 - textHeight, w - 8, textHeight)];
  CGFloat height = shown ? [self breakdownHeight] : 0;
  CGFloat extra = shown ? height + 4 + grow : 0;
  [_breakdownScroll setHidden: !shown];
  [_breakdownScroll setFrame: NSMakeRect(4, h - 124 - grow - height, w - 8, MAX(height, 1))];
  [_sourceLines setFrame: NSMakeRect(4, h - 146 - extra, w - 8, 20)];
  [_framesScroll setFrame: NSMakeRect(4, 4, w - 8, MAX(40, h - 154 - extra))];
  if (shown)
    {
      /* Room for the vertical scroller and the cell insets, whichever theme.  */
      CGFloat rest = NSWidth(_breakdownScroll.contentView.bounds) - 2 * PDShareColumnWidth
        - 3 * _breakdown.intercellSpacing.width - 12;
      [[_breakdown tableColumnWithIdentifier: @"function"] setWidth: MAX(120, rest)];
    }
  [self layoutStackColumns];
}

- (void) resizeSubviewsWithOldSize: (NSSize)size
{
  [super resizeSubviewsWithOldSize: size];
  [self layoutBreakdown];
}

- (CGFloat) minimumWidth
{
  CGFloat width = _frames.intercellSpacing.width * _frames.tableColumns.count;
  for (NSTableColumn *column in _frames.tableColumns) width += column.minWidth;
  return ceil(width + NSWidth(self.bounds) - NSWidth(_framesScroll.contentView.bounds));
}

- (void) clear
{
  _stack = 0;
  [self setBreakdown: nil stackLabel: nil];
  [_title setStringValue: @"Extended Detail"];
  [_text setString: @""];
  [_symbols removeAllObjects];
  [_addresses removeAllObjects];
  [_lines removeAllObjects];
  [_frames reloadData];
}

- (void) setBreakdown: (GSPHangBreakdown *)breakdown stackLabel: (NSString *)label
{
  _hangBreakdown = breakdown;
  if (breakdown == nil)
    {
      _groups = nil;
      _groupRows = nil;
    }
  else if (breakdown.sampleCount == 0)
    {
      _groups = @[@"Not recorded"];
      _groupRows = @[@[]];
    }
  else
    {
      NSArray *(^top)(NSArray *) = ^NSArray *(NSArray *rows) {
        return [rows count] > GSPHangBreakdownTopCount
          ? [rows subarrayWithRange: NSMakeRange(0, GSPHangBreakdownTopCount)] : rows;
      };
      _groups = @[@"By self time", @"By total time"];
      NSMutableArray *byTotal = [top(breakdown.byTotal) mutableCopy];
      /* As gstrace report hangs says: the callers in every sample are left
         out of this list, so name them rather than drop them silently.  */
      if (breakdown.commonCallerCount)
        [byTotal addObject: @{@"note": [NSString stringWithFormat: @"Not ranked: %@",
          [[breakdown.commonCallers valueForKey: @"name"] componentsJoinedByString: @", "]]}];
      _groupRows = @[top(breakdown.bySelf), byTotal];
    }
  [[[_frames tableColumnWithIdentifier: @"symbol"] headerCell]
    setStringValue: label ?: @"Stack Trace"];
  [[_frames headerView] setNeedsDisplay: YES];
  [_breakdown reloadData];
  for (id group in _groups)
    [_breakdown expandItem: group];
  [self layoutBreakdown];
}

- (void) showTitle: (NSString *)title text: (NSString *)text breakdown: (GSPHangBreakdown *)breakdown
        stackLabel: (NSString *)stackLabel stack: (uint32_t)stack process: (GSPProcess *)process
{
  [self showTitle: title text: text stack: stack process: process];
  [self setBreakdown: breakdown stackLabel: stackLabel];
}

- (void) showTitle: (NSString *)title text: (NSString *)text stack: (uint32_t)stack
           process: (GSPProcess *)process
{
  if (_hangBreakdown != nil)
    [self setBreakdown: nil stackLabel: nil];
  _process = process;
  _stack = stack;
  [_title setStringValue: title ?: @"Extended Detail"];
  [_text setString: text ?: @""];
  [_symbols removeAllObjects];
  [_addresses removeAllObjects];
  [_lines removeAllObjects];
  if (stack != 0 && process != nil)
    {
      NSArray *syms = [process.symbolicator expandedSymbolsForStack: stack];
      for (NSUInteger i = 0; i < [syms count]; i++)
        {
          GSPSymbol *symbol = [syms objectAtIndex: i];
          [_symbols addObject: symbol];
          [_addresses addObject: @(symbol.address)];
          [_lines addObject: [NSNull null]];
        }
      if (PDIsOn(_sourceLines))
        [self loadLines];
    }
  [_frames reloadData];
}

- (void) loadLines
{
  for (NSUInteger i = 0; i < [_addresses count]; i++)
    {
      GSPSymbol *symbol = _symbols[i];
      NSString *loc = symbol.sourceLocation ?: [_process.symbolicator sourceLocationForFrame:
        [[_addresses objectAtIndex: i] unsignedLongLongValue] index: 0];
      [_lines replaceObjectAtIndex: i withObject: loc ? (id)loc : (id)[NSNull null]];
    }
}

- (void) openSource: (id)sender
{
  NSInteger row = [_frames clickedRow];
  if (row < 0 || row >= (NSInteger)_addresses.count) return;
  GSPSymbol *symbol = _symbols[row];
  NSString *location = symbol.sourceLocation ?: [_process.symbolicator sourceLocationForFrame:
    [_addresses[row] unsignedLongLongValue] index: 0];
  if (![GSPSymbolicator sourceFileAndLine: location mappings: @{}])
    {
      NSRunAlertPanel(@"Source location unavailable", @"This frame needs matching debug information and addr2line (or llvm-addr2line). Native PDB source lookup is not supported.", @"OK", nil, nil);
      return;
    }
  [_sourceWindow close];
  _sourceWindow = [[PDSourceWindowController alloc] initWithLocation: location];
  [_sourceWindow showWindow: self];
}

- (void) toggleLines: (id)sender
{
  if (PDIsOn(_sourceLines))
    [self loadLines];
  [_frames reloadData];
}

- (NSInteger) outlineView: (NSOutlineView *)ov numberOfChildrenOfItem: (id)item
{
  if (item == nil)
    return (NSInteger)[_groups count];
  NSUInteger g = [_groups indexOfObjectIdenticalTo: item];
  return g == NSNotFound ? 0 : (NSInteger)[_groupRows[g] count];
}

- (id) outlineView: (NSOutlineView *)ov child: (NSInteger)index ofItem: (id)item
{
  if (item == nil)
    return _groups[(NSUInteger)index];
  return _groupRows[[_groups indexOfObjectIdenticalTo: item]][(NSUInteger)index];
}

- (BOOL) outlineView: (NSOutlineView *)ov isItemExpandable: (id)item
{
  return [item isKindOfClass: [NSString class]];
}

- (id) outlineView: (NSOutlineView *)ov objectValueForTableColumn: (NSTableColumn *)col
            byItem: (id)item
{
  NSString *ident = [col identifier];
  if ([item isKindOfClass: [NSString class]])
    return [ident isEqual: @"function"] ? item : @"";
  if ([item isKindOfClass: [NSDictionary class]])
    return [ident isEqual: @"function"] ? item[@"note"] : @"";
  GSPCallTreeNode *n = item;
  if ([ident isEqual: @"self"])
    return [NSString stringWithFormat: @"%.1f%%", 100.0 * [_hangBreakdown shareOfWeight: n.selfWeight]];
  if ([ident isEqual: @"total"])
    return [NSString stringWithFormat: @"%.1f%%", 100.0 * [_hangBreakdown shareOfWeight: n.totalWeight]];
  return n.name;
}

- (void) outlineView: (NSOutlineView *)ov willDisplayCell: (id)cell
      forTableColumn: (NSTableColumn *)col item: (id)item
{
  BOOL group = [item isKindOfClass: [NSString class]];
  BOOL note = [item isKindOfClass: [NSDictionary class]];
  if ([cell respondsToSelector: @selector(setFont:)])
    [cell setFont: group ? [PDTheme boldLabelFont] : [PDTheme smallFont]];
  if ([cell respondsToSelector: @selector(setTextColor:)])
    [cell setTextColor: (note || (!group && [(GSPCallTreeNode *)item symbol].isSystem))
      ? [PDTheme secondaryTextColor] : [PDTheme textColor]];
  if ([cell respondsToSelector: @selector(setAlignment:)])
    [cell setAlignment: [[col identifier] isEqual: @"function"] ? NSLeftTextAlignment : NSRightTextAlignment];
}

- (NSInteger) numberOfRowsInTableView: (NSTableView *)tv
{
  return (NSInteger)[_symbols count];
}

- (id) tableView: (NSTableView *)tv objectValueForTableColumn: (NSTableColumn *)col
             row: (NSInteger)row
{
  GSPSymbol *s = [_symbols objectAtIndex: (NSUInteger)row];
  id line = [_lines objectAtIndex: (NSUInteger)row];
  NSString *ident = [col identifier];
  if ([ident isEqual: @"library"])
    return s.imageName ?: @"";
  if ([ident isEqual: @"source"])
    return line == [NSNull null] ? @"" : [line lastPathComponent];
  return s.displayName;
}

- (void) tableView: (NSTableView *)tv willDisplayCell: (id)cell
    forTableColumn: (NSTableColumn *)col row: (NSInteger)row
{
  GSPSymbol *s = [_symbols objectAtIndex: (NSUInteger)row];
  if ([cell respondsToSelector: @selector(setTextColor:)])
    [cell setTextColor: s.isSystem ? [PDTheme secondaryTextColor] : [PDTheme textColor]];
  if ([cell respondsToSelector: @selector(setFont:)])
    [cell setFont: [PDTheme smallFont]];

}

@end
