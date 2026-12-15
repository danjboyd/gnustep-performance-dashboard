/* SPDX-License-Identifier: GPL-3.0-or-later */
#import "PDInspectorView.h"
#import "PDTheme.h"
#import "PDSourceWindowController.h"
#include <math.h>

@interface PDInspectorView () <NSTableViewDataSource, NSTableViewDelegate>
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
}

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
    [self showTitle: [_title.stringValue copy] text: [_text.string copy] stack: _stack process: _process];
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

- (void) resizeSubviewsWithOldSize: (NSSize)size
{
  [super resizeSubviewsWithOldSize: size];
  [self layoutStackColumns];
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
  [_title setStringValue: @"Extended Detail"];
  [_text setString: @""];
  [_symbols removeAllObjects];
  [_addresses removeAllObjects];
  [_lines removeAllObjects];
  [_frames reloadData];
}

- (void) showTitle: (NSString *)title text: (NSString *)text stack: (uint32_t)stack
           process: (GSPProcess *)process
{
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
