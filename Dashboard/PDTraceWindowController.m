/* SPDX-License-Identifier: GPL-3.0-or-later */
#import "PDTraceWindowController.h"
#import "PDTimelineView.h"
#import "PDTrackRenderer.h"
#import "PDDetailController.h"
#import "PDInspectorView.h"
#import "PDTheme.h"
#import "PDAppController.h"
#import "PDRecordPanel.h"
#import "PDInvestigationWindowController.h"
#import "PDRecordingStatus.h"

@interface PDTraceWindowController () <PDTimelineDelegate, PDDetailControllerDelegate,
                                       GSPRecorderDelegate, NSWindowDelegate,
                                       NSSplitViewDelegate>
@end

@implementation PDTraceWindowController
{
  PDInvestigationWindowController *_generationsWindow, *_comparisonWindow;
  NSString *_tracePath;
  /* A run set (record --repeat, bench): the run on show, chosen with
     _runPopup; run traces load on first use and are kept.  */
  GSPRunSet *_runSet;
  BOOL _runSetUnreadable;
  NSUInteger _runIndex;
  NSMutableDictionary *_runTraces;
  NSPopUpButton *_runPopup;
  NSButton *_compareRunsButton;
  GSPTrace *_trace;
  GSPRecorder *_recorder;
  GSPRecordingOptions *_options;
  BOOL _temporary;
  BOOL _loading, _closed;
  NSProgressIndicator *_loadProgress;
  void (^_loadCompletion)(BOOL, NSError *);

  PDTrackRenderer *_renderer;
  PDTimelineView *_timeline;
  PDDetailController *_detail;
  PDInspectorView *_inspector;
  NSSplitView *_mainSplit;
  NSUInteger _sizedForTracks;

  NSButton *_recordButton;
  NSButton *_leaksButton;
  NSPopUpButton *_targetPicker;
  NSTextField *_statusLabel;
  NSPopUpButton *_processPopup;
  NSTimer *_timer;
  NSUInteger _ticks;
  NSDate *_recordStart;
  /* Set when the live trace could not be read (corrupt, or out of memory):
     live reads stop until the recording finishes and is read afresh.  */
  NSString *_unreadableMessage;
}

- (NSString *) tracePath { return _tracePath; }
- (NSString *) unreadableMessage { return _unreadableMessage; }
- (BOOL) isRecording { return _recorder.isRecording; }
- (int) recordingTargetPID { return _recorder.isRecording ? _recorder.pid : 0; }
- (BOOL) isTemporary { return _temporary; }
- (BOOL) isLoading { return _loading; }

/* ------------------------------------------------------------------ */
/* construction                                                        */

/* Reads a trace on the main thread. Running out of memory while reading
   is reported as an error (code 5, like the background loader), not
   raised into the run loop.  */
static GSPTrace *
PDReadTrace(NSString *path, NSError **error)
{
  @try
    {
      return [GSPTrace traceWithPath: path error: error];
    }
  @catch (NSException *exception)
    {
      if (![exception.name isEqual: NSMallocException])
        @throw exception;
      if (error)
        *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 5
          userInfo: @{NSLocalizedDescriptionKey:
            exception.reason ?: @"Not enough memory to read the trace"}];
      return nil;
    }
}

/* Whether a failed read means the trace can't be read at all (corrupt or
   out of memory), as opposed to a recording that has not written enough
   yet.  */
static BOOL
PDTraceUnreadable(NSError *error)
{
  return [error.domain isEqual: GSPTraceErrorDomain]
    && (error.code == 5 || error.code == 6);
}

static NSTextField *
label(NSRect frame, NSFont *font)
{
  NSTextField *t = [[NSTextField alloc] initWithFrame: frame];
  [t setEditable: NO];
  [t setSelectable: NO];
  [t setBezeled: NO];
  [t setDrawsBackground: NO];
  [t setFont: font];
  return t;
}

static NSButton *
push_button(NSString *title, NSRect frame, id target, SEL action)
{
  NSButton *b = [[NSButton alloc] initWithFrame: frame];
  [b setButtonType: NSMomentaryPushInButton];
  [b setBezelStyle: NSRoundedBezelStyle];
  [b setTitle: title];
  [b setTarget: target];
  [b setAction: action];
  return b;
}

- (void) buildWindow
{
  NSRect screen = [[NSScreen mainScreen] visibleFrame];
  NSRect frame = NSMakeRect(screen.origin.x + 60, screen.origin.y + 40,
                            MIN(1280, screen.size.width - 120),
                            MIN(860, screen.size.height - 80));
  NSWindow *w = [[NSWindow alloc] initWithContentRect: frame
    styleMask: NSTitledWindowMask | NSClosableWindowMask | NSMiniaturizableWindowMask
               | NSResizableWindowMask
      backing: NSBackingStoreBuffered defer: NO];
  [w setMinSize: NSMakeSize(800, 520)];
  [w setReleasedWhenClosed: NO];
  [w setDelegate: self];
  [self setWindow: w];

  NSView *content = [w contentView];
  NSRect b = [content bounds];
  CGFloat barH = 40;

  /* control bar */
  NSView *bar = [[NSView alloc] initWithFrame: NSMakeRect(0, b.size.height - barH, b.size.width, barH)];
  [bar setAutoresizingMask: NSViewWidthSizable | NSViewMinYMargin];
  _recordButton = push_button(@"Record", NSMakeRect(8, 6, 96, 28), self, @selector(toggleRecording:));
  [bar addSubview: _recordButton];
  _targetPicker = [[NSPopUpButton alloc] initWithFrame: NSMakeRect(112, 18, 420, 20) pullsDown: YES];
  [_targetPicker addItemWithTitle: @"Target…"];
  [_targetPicker addItemWithTitle: @"Launch an App…"];
  [_targetPicker addItemWithTitle: @"Attach to a Running App…"];
  [_targetPicker setTarget: self];
  [_targetPicker setAction: @selector(chooseRecordingTarget:)];
  [bar addSubview: _targetPicker];
  _statusLabel = label(NSMakeRect(112, 2, 420, 16), [PDTheme smallFont]);
  [_statusLabel setTextColor: [PDTheme secondaryTextColor]];
  [bar addSubview: _statusLabel];
  _leaksButton = push_button(@"Check for Leaks", NSMakeRect(540, 6, 130, 28), self,
                             @selector(checkForLeaksNow:));
  [_leaksButton setHidden: YES];
  [bar addSubview: _leaksButton];

  _processPopup = [[NSPopUpButton alloc] initWithFrame: NSMakeRect(b.size.width - 520, 8, 200, 24)
                                             pullsDown: NO];
  [_processPopup setAutoresizingMask: NSViewMinXMargin];
  [_processPopup setTarget: self];
  [_processPopup setAction: @selector(processChanged:)];
  [_processPopup setHidden: YES];
  [bar addSubview: _processPopup];

  _runPopup = [[NSPopUpButton alloc] initWithFrame: NSMakeRect(b.size.width - 520, 8, 200, 24)
                                         pullsDown: NO];
  [_runPopup setAutoresizingMask: NSViewMinXMargin];
  [_runPopup setTarget: self];
  [_runPopup setAction: @selector(runChanged:)];
  [_runPopup setToolTip: @"Run of the run set shown in this window"];
  [_runPopup setHidden: YES];
  [bar addSubview: _runPopup];
  _compareRunsButton = push_button(@"Compare Runs…", NSMakeRect(b.size.width - 640, 6, 120, 28),
                                   self, @selector(compareRecording:));
  [_compareRunsButton setAutoresizingMask: NSViewMinXMargin];
  /* Wide enough for the title in any theme's button font.  */
  [_compareRunsButton setFrameSize: NSMakeSize(MAX(120, ceil([[_compareRunsButton cell] cellSize].width) + 8), 28)];
  [_compareRunsButton setHidden: YES];
  [bar addSubview: _compareRunsButton];

  CGFloat x = b.size.width - 310;
  NSArray *zooms = [NSArray arrayWithObjects:
    [NSArray arrayWithObjects: @"Zoom Out", NSStringFromSelector(@selector(zoomOut:)), nil],
    [NSArray arrayWithObjects: @"Zoom In", NSStringFromSelector(@selector(zoomIn:)), nil],
    [NSArray arrayWithObjects: @"Fit", NSStringFromSelector(@selector(zoomToFit:)), nil], nil];
  for (NSArray *z in zooms)
    {
      NSButton *btn = push_button([z objectAtIndex: 0], NSMakeRect(x, 6, 96, 28), nil,
                                  NSSelectorFromString([z objectAtIndex: 1]));
      [btn setAutoresizingMask: NSViewMinXMargin];
      [bar addSubview: btn];
      [btn setTag: 99];
      x += 100;
    }
  [content addSubview: bar];

  /* main split: timeline above, details below */
  NSSplitView *main = [[NSSplitView alloc] initWithFrame:
    NSMakeRect(0, 0, b.size.width, b.size.height - barH)];
  [main setVertical: NO];
  [main setAutoresizingMask: NSViewWidthSizable | NSViewHeightSizable];

  _timeline = [[PDTimelineView alloc] initWithFrame: NSMakeRect(0, 0, b.size.width, 330)];
  [_timeline setAutoresizingMask: NSViewWidthSizable | NSViewHeightSizable];
  _timeline.delegate = self;

  NSSplitView *lower = [[NSSplitView alloc] initWithFrame:
    NSMakeRect(0, 0, b.size.width, b.size.height - barH - 340)];
  [lower setVertical: YES];
  [lower setAutoresizingMask: NSViewWidthSizable | NSViewHeightSizable];
  CGFloat inspectorW = 340;
  NSRect lowerB = [lower bounds];
  _inspector = [[PDInspectorView alloc] initWithFrame:
    NSMakeRect(0, 0, inspectorW, lowerB.size.height)];
  [_inspector setAutoresizingMask: NSViewHeightSizable | NSViewMinXMargin];
  _detail = [[PDDetailController alloc] initWithFrame:
    NSMakeRect(0, 0, lowerB.size.width - inspectorW - 8, lowerB.size.height) inspector: _inspector];
  _detail.delegate = self;
  [lower addSubview: _detail.view];
  [lower addSubview: _inspector];
  [lower adjustSubviews];

  [main addSubview: _timeline];
  [main addSubview: lower];
  [main adjustSubviews];
  [content addSubview: main];
  _mainSplit = main;
  [main setDelegate: self];

  /* zoom buttons target the timeline */
  for (NSView *v in [bar subviews])
    if ([v isKindOfClass: [NSButton class]] && [(NSButton *)v tag] == 99)
      [(NSButton *)v setTarget: _timeline];
}

- (instancetype) initWithTracePath: (NSString *)path error: (NSError **)error
{
  GSPTrace *trace = PDReadTrace(path, error);
  if (trace == nil)
    return nil;
  if ((self = [super initWithWindow: nil]) != nil)
    {
      _tracePath = [path copy];
      [self buildWindow];
      [self attachTrace: trace];
      [self loadRunSet];
      [self updateLabels];
    }
  return self;
}

- (instancetype) initForLoadingTraceAtPath: (NSString *)path
                              completion: (void (^)(BOOL, NSError *))completion
{
  if ((self = [super initWithWindow: nil]) != nil)
    {
      _tracePath = [path copy];
      _loading = YES;
      _loadCompletion = [completion copy];
      [self buildWindow];
      [[self window] setTitle: @"Opening Trace…"];
      [[_targetPicker itemAtIndex: 0] setTitle: [path lastPathComponent]];
      [_statusLabel setStringValue: @"Reading trace and preparing analyses…"];
      [_recordButton setEnabled: NO];
      [_mainSplit setHidden: YES];
      NSRect bounds = [[[self window] contentView] bounds];
      _loadProgress = [[NSProgressIndicator alloc] initWithFrame:
        NSMakeRect((bounds.size.width - 320) / 2, (bounds.size.height - 16) / 2,
                   320, 16)];
      [_loadProgress setAutoresizingMask: NSViewMinXMargin | NSViewMaxXMargin
                                         | NSViewMinYMargin | NSViewMaxYMargin];
      [_loadProgress setIndeterminate: YES];
      [_loadProgress setStyle: NSProgressIndicatorBarStyle];
      [[[self window] contentView] addSubview: _loadProgress];
      [_loadProgress startAnimation: self];
      [NSThread detachNewThreadSelector: @selector(loadTraceInBackground:)
                              toTarget: self withObject: _tracePath];
    }
  return self;
}

- (void) loadTraceInBackground: (NSString *)path
{
  NSDictionary *completed = nil;
  @autoreleasepool
    {
      NSMutableDictionary *result = [NSMutableDictionary dictionary];
      NSError *error = nil;
      @try
        {
          GSPTrace *trace = [GSPTrace traceWithPath: path error: &error];
          if (trace)
            {
              PDTrackRenderer *renderer = [[PDTrackRenderer alloc] initWithTrace: trace];
              [renderer prepareAnalyses];
              [result setObject: trace forKey: @"trace"];
              [result setObject: renderer forKey: @"renderer"];
            }
        }
      @catch (NSException *exception)
        {
          error = [NSError errorWithDomain: GSPTraceErrorDomain code: 5
            userInfo: @{NSLocalizedDescriptionKey: exception.reason ?: @"Cannot read trace"}];
        }
      if (error) [result setObject: error forKey: @"error"];
      completed = [result copy];
    }
  /* Temporary Foundation objects are drained before publishing the model. */
  [self performSelectorOnMainThread: @selector(didLoadTrace:)
                         withObject: completed waitUntilDone: NO];
}

- (void) didLoadTrace: (NSDictionary *)result
{
  _loading = NO;
  [_loadProgress stopAnimation: self];
  [_loadProgress removeFromSuperview];
  _loadProgress = nil;
  GSPTrace *trace = [result objectForKey: @"trace"];
  NSError *error = [result objectForKey: @"error"];
  BOOL success = !_closed && trace != nil && error == nil;
  if (success)
    {
      _renderer = [result objectForKey: @"renderer"];
      _timeline.dataSource = _renderer;
      _detail.renderer = _renderer;
      [_detail showInstrument: [_renderer instrumentForTrack: 0]];
      [self attachTrace: trace];
      [self loadRunSet];
      [self updateLabels];
      [_mainSplit setHidden: NO];
      [_recordButton setEnabled: YES];
    }
  void (^completion)(BOOL, NSError *) = _loadCompletion;
  _loadCompletion = nil;
  if (completion) completion(success, _closed ? nil : error);
  if (!success && !_closed) [[self window] close];
}

- (instancetype) initWithRecordingOptions: (GSPRecordingOptions *)options
{
  if ((self = [super initWithWindow: nil]) != nil)
    {
      _options = options;
      [self buildWindow];
      [self updateLabels];
    }
  return self;
}

/* ------------------------------------------------------------------ */

- (void) attachTrace: (GSPTrace *)trace
{
  _trace = trace;
  if (_renderer == nil)
    {
      _renderer = [[PDTrackRenderer alloc] initWithTrace: trace];
      _timeline.dataSource = _renderer;
      _detail.renderer = _renderer;
      [_detail showInstrument: [_renderer instrumentForTrack: 0]];
    }
  else if (_renderer.trace != trace)
    {
      _renderer.trace = trace;
      [_renderer invalidate];
    }
  [self rebuildProcessPopup];
  [self fitTimelineToTracks];
  _timeline.duration = trace.duration;
  [_timeline reloadData];
  [_leaksButton setHidden: !([trace.instrumentIdentifiers containsObject: GSPInstrumentLeaks]
                             && _recorder.isRecording)];
}

/* The detail pane keeps room for its view popups, its options row, the column
   header and a few rows: dragging the divider down used to squeeze it until
   those controls were clipped (Adwaita) or hidden (Sombre).  Tracks below the
   timeline's height are reached with the wheel over the track names.  */
static const CGFloat PDDetailPaneMinHeight = 160;

- (CGFloat) splitView: (NSSplitView *)splitView
constrainMaxCoordinate: (CGFloat)proposedMax
          ofSubviewAt: (NSInteger)index
{
  if (splitView != _mainSplit)
    return proposedMax;
  /* The split is flipped: the coordinate is the timeline's height.  */
  CGFloat limit = NSMaxY([splitView bounds]) - [splitView dividerThickness]
    - PDDetailPaneMinHeight;
  return MIN(proposedMax, MAX(limit, 0));
}

/* Give the timeline just the height its tracks need (once per track count). */
- (void) fitTimelineToTracks
{
  NSUInteger n = [_renderer.trackIdentifiers count];
  if (n == 0 || n == _sizedForTracks)
    return;
  _sizedForTracks = n;
  CGFloat want = [PDTimelineView rulerHeight] + 15 + 6;
  for (NSUInteger i = 0; i < n; i++)
    want += [_renderer timeline: _timeline heightOfTrack: i];
  CGFloat total = [_mainSplit bounds].size.height;
  want = MAX(150, MIN(want, total * 0.6));
  [_mainSplit setPosition: want ofDividerAtIndex: 0];
}

- (void) rebuildProcessPopup
{
  NSArray *procs = _trace.processes;
  [_processPopup setHidden: [procs count] < 2];
  [self layoutBar];
  if ([procs count] < 2)
    return;
  NSInteger selected = _renderer.process.pid;
  [_processPopup removeAllItems];
  for (GSPProcess *p in procs)
    {
      [_processPopup addItemWithTitle: [NSString stringWithFormat: @"%@ (%d)",
        [p.executablePath lastPathComponent], p.pid]];
      [[_processPopup lastItem] setTag: p.pid];
    }
  [_processPopup selectItemAtIndex: MAX(0, [_processPopup indexOfItemWithTag: selected])];
}

- (void) processChanged: (id)sender
{
  GSPProcess *p = [_trace processWithPID: (int)[[_processPopup selectedItem] tag]];
  if (p == nil)
    return;
  _renderer.process = p;
  [_timeline reloadData];
  NSString *ident = [_renderer instrumentForTrack: _timeline.selectedTrack];
  if ([ident hasPrefix: @"states"] || [ident hasPrefix: @"thread:"])
    ident = [_renderer instrumentForTrack: 0];   /* sub-rows have no detail view of their own */
  [_detail showInstrument: ident];
}

- (NSString *) targetName
{
  NSString *path = _options ? _options.executablePath : [_trace.info objectForKey: @"TargetPath"];
  if (path == nil)
    path = _trace.targetProcess.executablePath;
  return [path lastPathComponent] ?: @"Untitled";
}

- (NSString *) templateName
{
  return (_options ? _options.templateName : _trace.templateName) ?: @"Trace";
}

/* ------------------------------------------------------------------ */
/* run sets                                                            */

static NSString *
run_title(GSPRunSetRun *run)
{
  NSString *title = [NSString stringWithFormat: @"Run %lu · %@", (unsigned long)run.index,
    GSPFormatDuration(run.wallSeconds)];
  return run.usable ? title : [title stringByAppendingString: @" (not usable)"];
}

/* An opened run set shows run 1 first; the run popup chooses another.  */
- (void) loadRunSet
{
  if (_runSet || _recorder || !_tracePath || ![GSPRunSet isRunSetAtPath: _tracePath])
    return;
  NSError *error = nil;
  _runSet = [GSPRunSet runSetWithPath: _tracePath error: &error];
  if (_runSet == nil || [_runSet.runs count] == 0)
    {
      _runSet = nil;
      _runSetUnreadable = YES;
      return;
    }
  _runIndex = 1;
  _runTraces = [NSMutableDictionary dictionary];
  if (_trace)
    [_runTraces setObject: _trace forKey: @1];
  [_runPopup removeAllItems];
  for (GSPRunSetRun *run in _runSet.runs)
    {
      [_runPopup addItemWithTitle: run_title(run)];
      [[_runPopup lastItem] setTag: (NSInteger)run.index];
      if (!run.usable)
        [[_runPopup lastItem] setToolTip: [NSString stringWithFormat: @"Not usable: %@", run.problem]];
    }
  [_runPopup selectItemAtIndex: MAX(0, [_runPopup indexOfItemWithTag: 1])];
  [_runPopup setHidden: NO];
  [_compareRunsButton setHidden: [_runSet.runs count] < 2];
  [self layoutBar];
}

- (GSPRunSetRun *) runAtIndex: (NSUInteger)index
{
  for (GSPRunSetRun *run in _runSet.runs)
    if (run.index == index)
      return run;
  return nil;
}

- (void) forgetRunSet
{
  _runSet = nil;
  _runSetUnreadable = NO;
  _runTraces = nil;
  _runIndex = 0;
  [_runPopup setHidden: YES];
  [_compareRunsButton setHidden: YES];
  [self layoutBar];
}

/* The trace of one run of the set, loaded on first use.  */
- (GSPTrace *) traceForRunIndex: (NSUInteger)index error: (NSError **)error
{
  GSPTrace *trace = [_runTraces objectForKey: @(index)];
  if (trace)
    return trace;
  GSPRunSetRun *run = [self runAtIndex: index];
  if (run == nil)
    {
      if (error)
        *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 2 userInfo:
          @{NSLocalizedDescriptionKey: [NSString stringWithFormat: @"This run set has no run %lu.",
            (unsigned long)index]}];
      return nil;
    }
  trace = PDReadTrace(run.path, error);
  if (trace)
    [_runTraces setObject: trace forKey: @(index)];
  return trace;
}

/* Show another run of the set in this window.  */
- (BOOL) showRun: (NSUInteger)index error: (NSError **)error
{
  if (_runSet == nil || _recorder.isRecording)
    return NO;
  if (index == _runIndex)
    return YES;
  GSPTrace *trace = [self traceForRunIndex: index error: error];
  if (trace == nil)
    return NO;
  /* Their windows describe the run that was on show.  */
  [_generationsWindow close];
  _generationsWindow = nil;
  [_comparisonWindow close];
  _comparisonWindow = nil;
  _runIndex = index;
  [_runPopup selectItemAtIndex: MAX(0, [_runPopup indexOfItemWithTag: (NSInteger)index])];
  [_timeline clearSelection];
  [self attachTrace: trace];
  [_timeline zoomToFit: nil];
  [_detail reload];
  [self updateLabels];
  return YES;
}

- (void) runChanged: (id)sender
{
  NSUInteger index = (NSUInteger)[[_runPopup selectedItem] tag];
  NSError *error = nil;
  if (![self showRun: index error: &error])
    {
      [_runPopup selectItemAtIndex: MAX(0, [_runPopup indexOfItemWithTag: (NSInteger)_runIndex])];
      if (error)
        NSRunAlertPanel(@"Cannot Open Run", @"%@", @"OK", nil, nil, [error localizedDescription]);
    }
}

/* "run 2 of 5 (4 usable)"; nil when this is not a run set.  */
- (NSString *) runSetLabel
{
  if (_runSetUnreadable)
    return @"run 1 of a run set this version cannot read";
  if (_runSet == nil)
    return nil;
  GSPRunSetRun *run = [self runAtIndex: _runIndex];
  NSString *usable = run.usable
    ? [NSString stringWithFormat: @"%lu usable", (unsigned long)_runSet.usableRuns.count]
    : [NSString stringWithFormat: @"not usable: %@", run.problem ?: @"unknown"];
  return [NSString stringWithFormat: @"run %lu of %lu (%@)", (unsigned long)_runIndex,
    (unsigned long)_runSet.runs.count, usable];
}

- (void) updateLabels
{
  NSString *title = [NSString stringWithFormat: @"%@ — %@", [self targetName], [self templateName]];
  NSString *runSet = [self runSetLabel];
  if (runSet)
    title = [NSString stringWithFormat: @"%@ — %@", title,
      [[runSet componentsSeparatedByString: @" ("] firstObject]];
  [[self window] setTitle: _recorder.isRecording
    ? [title stringByAppendingString: @" (Recording)"] : title];
  NSString *caption = [NSString stringWithFormat: @"%@  ·  %@", [self targetName], [self templateName]];
  if (runSet)
    caption = [NSString stringWithFormat: @"%@  ·  %@", caption, runSet];
  [[_targetPicker itemAtIndex: 0] setTitle: caption];
  [_targetPicker setToolTip: caption];
  [self resizeTargetPicker];
  if (_recorder.isRecording)
    {
      double t = -[_recordStart timeIntervalSinceNow];
      [_statusLabel setStringValue: [NSString stringWithFormat: @"Recording  %@  (pid %d)",
        [PDTimelineView formatTime: t], _recorder.pid]];
      [_recordButton setTitle: @"Stop"];
    }
  else
    {
      [_recordButton setTitle: @"Record"];
      if (_trace)
        [_statusLabel setStringValue: [NSString stringWithFormat: @"%@  ·  %@%@",
          GSPFormatDuration(_trace.duration),
          _trace.startDate ? [_trace.startDate descriptionWithCalendarFormat:
                               @"%Y-%m-%d %H:%M:%S" timeZone: nil locale: nil] : @"",
          _temporary ? @"  ·  not saved" : @""]];
      else
        [_statusLabel setStringValue: @"Press Record to start."];
    }
  NSArray *warnings = [_trace qualityWarningsIncludingIncomplete: !_recorder.isRecording];
  [_statusLabel setToolTip: [warnings componentsJoinedByString: @"\n"]];
  if ([warnings count])
    {
      NSString *summary = @"recording diagnostics";
      for (GSPProcess *p in _trace.processes)
        {
          if (p.droppedSamples)
            summary = @"dropped samples";
          if (!_recorder.isRecording && !p.finishedCleanly)
            summary = @"incomplete recording";
          if (p.leakScanUnavailable)
            {
              summary = @"leak scan unavailable";
              break;
            }
        }
      [_statusLabel setStringValue: [NSString stringWithFormat: @"%@Warning: %@%@",
        _recorder.isRecording ? @"Recording · " : @"", summary,
        _temporary ? @" · not saved" : @""]];
    }
#if defined(__linux__)
  if (!_recorder.isRecording)
    {
      NSString *trigger = _recorder.stopTrigger ?: [_trace.info objectForKey: @"StopTrigger"];
      if (trigger)
        [_statusLabel setStringValue: [[_statusLabel stringValue] stringByAppendingFormat:
          @" · stopped: %@%@", trigger, _recorder.recordingError ? @" · incomplete" : @""]];
      NSMutableArray *details = [warnings mutableCopy] ?: [NSMutableArray array];
      NSString *summary = [_statusLabel stringValue];
      NSString *statusSummary = PDRecordingStatusSummary(_trace.info, summary);
      if (![statusSummary isEqualToString: summary])
        {
          [_statusLabel setStringValue: statusSummary];
          [details insertObject: statusSummary atIndex: 0];
        }
      if (_recorder.recordingError) [details addObject: [_recorder.recordingError localizedDescription]];
      for (NSString *key in @[@"StopTrigger", @"StopReason", @"CaptureStatus", @"MaximumTraceBytes",
                              @"MinimumFreeBytes", @"ObservedTraceBytes", @"ObservedAvailableBytes",
                              @"WaitPIDErrno", @"WaitPIDErrorName", @"WaitPIDError", @"ExitStatusSource",
                              @"ExitStatusCoreDumpKnown", @"TargetSession"])
        if ([_trace.info objectForKey: key])
          [details addObject: [NSString stringWithFormat: @"%@: %@", key, [_trace.info objectForKey: key]]];
      [_statusLabel setToolTip: [details componentsJoinedByString: @"\n"]];
    }
#endif
  if (_unreadableMessage)
    {
      [_statusLabel setStringValue: _recorder.isRecording
        ? [NSString stringWithFormat: @"%@  ·  %@", [_statusLabel stringValue], _unreadableMessage]
        : _unreadableMessage];
      [_statusLabel setToolTip: _unreadableMessage];
    }
}

/* ------------------------------------------------------------------ */
/* recording                                                           */

- (void) toggleRecording: (id)sender
{
  if (_recorder.isRecording)
    [self stopRecording: sender];
  else
    [self startRecording: sender];
}

- (NSString *) temporaryTracePath
{
  NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent: @"Performance Dashboard"];
  [[NSFileManager defaultManager] createDirectoryAtPath: dir withIntermediateDirectories: YES
                                             attributes: nil error: NULL];
  NSString *name = [[GSPRecorder defaultTracePathForExecutable: [self targetName]
                                                   template: [self templateName]] lastPathComponent];
  return [dir stringByAppendingPathComponent: name];
}

/* Right to left from the zoom buttons: process, run and Compare Runs, the
   visible ones side by side; the target picker takes what is left.  */
- (void) layoutBar
{
  CGFloat x = [[_targetPicker superview] bounds].size.width - 310;
  for (NSView *view in @[_processPopup, _runPopup, _compareRunsButton])
    if (![view isHidden])
      {
        NSRect frame = [view frame];
        x -= frame.size.width + 10;
        frame.origin.x = x;
        [view setFrame: frame];
      }
  [self resizeTargetPicker];
}

- (void) resizeTargetPicker
{
  if (_targetPicker == nil)
    return;
  CGFloat edge = [[_targetPicker superview] bounds].size.width - 310;
  for (NSView *view in @[_processPopup, _runPopup, _compareRunsButton, _leaksButton])
    if (![view isHidden])
      edge = MIN(edge, [view frame].origin.x);
  CGFloat width = MAX(100, edge - [_targetPicker frame].origin.x - 8);
  [_targetPicker setFrameSize: NSMakeSize(width, 20)];
  [_statusLabel setFrameSize: NSMakeSize(width, 16)];
}
- (void) windowDidResize: (NSNotification *)notification { [self resizeTargetPicker]; }
- (void) chooseRecordingTarget: (id)sender
{
  NSInteger choice = [_targetPicker indexOfSelectedItem];
#if defined(__linux__)
  if (choice == 1 || choice == 2)
    [(PDAppController *)[NSApp delegate] showWelcomeForMode:
      choice == 1 ? PDWelcomeLaunch : PDWelcomeAttach];
#else
  /* Other platforms retain their existing compact panels. The opened-trace
     Record action below also retains its existing panel path. */
  GSPRecordingOptions *options = choice == 1 ? [PDRecordPanel runPanelWithTemplate: nil]
    : (choice == 2 ? [PDAttachPanel runPanel] : nil);
  if (options)
    [(PDAppController *)[NSApp delegate] startRecordingWithOptions: options];
#endif
}

- (void) startRecording: (id)sender
{
  if (_options == nil)
    {
      /* An opened trace: show the template chooser (or the process list
         for an attached trace) set up like this trace, and record into a
         new window so this one stays as it is.  */
      NSDictionary *info = _trace.info;
      GSPRecordingOptions *o;
      if ([[info objectForKey: @"Attached"] boolValue])
        o = [PDAttachPanel runPanel];
      else
        {
          GSPRecordingOptions *initial = [GSPRecordingOptions new];
          initial.templateName = _trace.templateName;
          initial.executablePath = [info objectForKey: @"TargetPath"];
          initial.arguments = [info objectForKey: @"Arguments"];
          o = [PDRecordPanel runPanelWithOptions: initial];
        }
      if (o != nil)
        [(PDAppController *)[NSApp delegate] startRecordingWithOptions: o];
      return;
    }
  _options.outputPath = [self temporaryTracePath];
  _options.captureOutput = YES;
#if defined(__linux__)
  _options.useTaskLauncher = YES;
#endif
  _recorder = [[GSPRecorder alloc] initWithOptions: _options];
  _recorder.delegate = self;
  NSError *error = nil;
  if (![_recorder start: &error])
    {
      NSRunAlertPanel(@"Cannot Start Recording", @"%@", @"OK", nil, nil,
                      [error localizedDescription]);
      _recorder = nil;
      return;
    }
  _tracePath = _recorder.tracePath;
  _temporary = YES;
  _trace = nil;
  _recordStart = [NSDate date];
  _timeline.following = YES;
  _ticks = 0;
  _timer = [NSTimer scheduledTimerWithTimeInterval: 0.5 target: self
                                          selector: @selector(tick:) userInfo: nil repeats: YES];
  [self updateLabels];
}

- (void) tick: (NSTimer *)t
{
  _ticks++;
  [self updateLabels];
  if (_tracePath == nil || _unreadableMessage != nil)
    return;
  NSError *error = nil;
  if (_trace == nil)
    {
      GSPTrace *trace = PDReadTrace(_tracePath, &error);
      if (trace)
        [self attachTrace: trace];
      else if (PDTraceUnreadable(error))
        [self stopLiveReads: error];
      return;
    }
  BOOL reloaded = NO;
  @try
    {
      reloaded = [_trace reload: &error];
    }
  @catch (NSException *exception)
    {
      if (![exception.name isEqual: NSMallocException])
        @throw exception;
      error = [NSError errorWithDomain: GSPTraceErrorDomain code: 5
        userInfo: @{NSLocalizedDescriptionKey:
          exception.reason ?: @"Not enough memory to read the trace"}];
    }
  /* A poisoned model is detached before anything reads it; a corrupt
     record that changed nothing leaves the last model on show.  */
  if (_trace.poisoned || (!reloaded && PDTraceUnreadable(error)))
    {
      [self stopLiveReads: error];
      return;
    }
  if (_trace.changedOnLastReload)
    {
      _renderer.trace = _trace;  /* exec may replace the selected process epoch */
      [_renderer invalidate];
      [self fitTimelineToTracks];
      if (_ticks % 4 == 0)
        [_detail reload];
    }
  _timeline.duration = MAX(_trace.duration, -[_recordStart timeIntervalSinceNow]);
  [_timeline reloadData];
}

/* The live trace can't be read on: stop reading it, report it once, and
   detach a poisoned model (with the windows that show it) so that nothing
   reads it. The finished recording is read afresh when it stops.  */
- (void) stopLiveReads: (NSError *)error
{
  if (_unreadableMessage != nil)
    return;
  BOOL detach = _trace == nil || _trace.poisoned;
  _unreadableMessage = detach
    ? @"The trace could not be read completely; reopen it."
    : @"The trace could not be read further; showing what was read.";
  if (detach)
    {
      [_generationsWindow close];
      _generationsWindow = nil;
      [_comparisonWindow close];
      _comparisonWindow = nil;
      /* A run set's cache never keeps a model nothing may read.  */
      if (_trace != nil)
        for (id key in [_runTraces allKeysForObject: _trace])
          [_runTraces removeObjectForKey: key];
      _trace = nil;
      _renderer.trace = nil;
      [_renderer invalidate];
      [_mainSplit setHidden: YES];
    }
  [self updateLabels];
  NSRunAlertPanel(@"Cannot Read Trace", @"%@\n\n%@", @"OK", nil, nil,
                  _unreadableMessage, [error localizedDescription] ?: @"");
}

/* A fresh read replaces whatever the live view had.  */
- (void) attachFreshTrace: (GSPTrace *)trace
{
  _unreadableMessage = nil;
  [_mainSplit setHidden: NO];
  [self attachTrace: trace];
}

- (void) stopRecording: (id)sender
{
  [_recorder stop];
  [_statusLabel setStringValue: @"Stopping…"];
  [_recordButton setEnabled: NO];
}

- (void) finishRecording
{
  if (_recorder.isRecording)
    {
      [_recorder stop];
      [_recorder waitUntilFinished];
    }
}

- (void) recorder: (GSPRecorder *)recorder didFinishWithError: (NSError *)error
{
  [_timer invalidate];
  _timer = nil;
  [_recordButton setEnabled: YES];
  _timeline.following = NO;
  if (error)
    {
#if defined(__linux__)
      GSPTrace *partial = PDReadTrace(_tracePath, NULL);
      if (partial) [self attachFreshTrace: partial];
#endif
      NSString *output = [NSString stringWithContentsOfFile:
        [_tracePath stringByAppendingPathComponent: @"output.txt"]];
      NSRunAlertPanel(@"Recording Failed", @"%@%@", @"OK", nil, nil,
                      [error localizedDescription],
                      [output length] ? [@"\n\nTarget output:\n" stringByAppendingString:
                        [output length] > 600 ? [output substringToIndex: 600] : output] : @"");
      [self updateLabels];
      return;
    }
  NSError *readError = nil;
  GSPTrace *trace = PDReadTrace(_tracePath, &readError);
  if (trace)
    [self attachFreshTrace: trace];
  else if (PDTraceUnreadable(readError))
    {
      [self stopLiveReads: readError];   /* reports it unless already reported */
      [self updateLabels];
      return;
    }
  else if (_trace == nil)
    {
      /* Nothing to show: the view was detached, and the finished
         recording can't be read for another reason.  */
      if (_unreadableMessage != nil || readError != nil)
        _unreadableMessage = [NSString stringWithFormat:
          @"The finished recording could not be read: %@",
          [readError localizedDescription] ?: @"unknown error"];
      [_leaksButton setHidden: YES];
      [self updateLabels];
      return;
    }
  [_timeline zoomToFit: nil];
  [_detail reload];
  [_leaksButton setHidden: YES];
  [self updateLabels];
}

- (void) checkForLeaksNow: (id)sender
{
  [_recorder requestLeakCheck];
}

/* ------------------------------------------------------------------ */
/* saving and exporting                                                */

- (void) saveTraceAs: (id)sender
{
  if (_tracePath == nil || _recorder.isRecording)
    return;
  NSSavePanel *panel = [NSSavePanel savePanel];
  [panel setTitle: @"Save Trace"];
  [panel setRequiredFileType: @"gstrace"];
  if ([panel runModalForDirectory: NSHomeDirectory()
                             file: [_tracePath lastPathComponent]] != NSOKButton)
    return;
  NSString *dest = [panel filename];
  if (![[dest pathExtension] isEqual: @"gstrace"])
    dest = [dest stringByAppendingPathExtension: @"gstrace"];
  NSFileManager *fm = [NSFileManager defaultManager];
  NSError *error = nil;
  /* With no model attached (the recording could not be read), the files
     are copied as they are, so the raw recording can still be kept.  */
  BOOL copied = _trace != nil ? [_trace copyToPath: dest error: &error]
    : [GSPTrace copyBundleAtPath: _tracePath toPath: dest error: &error];
  if (!copied)
    {
      NSRunAlertPanel(@"Cannot Save Trace", @"%@", @"OK", nil, nil, [error localizedDescription]);
      return;
    }
  if (_temporary && ![[_tracePath stringByResolvingSymlinksInPath]
                       isEqual: [dest stringByResolvingSymlinksInPath]])
    [fm removeItemAtPath: _tracePath error: NULL];
  _tracePath = dest;
  _temporary = NO;
  if (_trace == nil)
    {
      /* Not read back: it could not be read before.  */
      [self updateLabels];
      [[NSUserDefaults standardUserDefaults] setObject: dest forKey: @"PDLastSavedTrace"];
      return;
    }
  GSPTrace *saved = PDReadTrace(dest, NULL);
  if (saved)
    [self attachFreshTrace: saved];
  else
    [self attachTrace: _trace];
  /* The copy is the run that was on show: a run set again only for run 1.  */
  [self forgetRunSet];
  [self loadRunSet];
  [self updateLabels];
  [[NSUserDefaults standardUserDefaults] setObject: dest forKey: @"PDLastSavedTrace"];
}

- (void) exportTrace: (id)sender
{
  if (_trace == nil)
    return;
  NSArray *formats = [GSPExporter formats];
  NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame: NSMakeRect(0, 0, 260, 26)
                                                    pullsDown: NO];
  [popup addItemsWithTitles: [NSArray arrayWithObjects:
    @"JSON summary (.json)", @"Chrome / Perfetto trace (.json)",
    @"speedscope profile (.speedscope.json)", @"Folded stacks for flame graphs (.folded)",
    @"CSV: samples", @"CSV: allocations", @"CSV: signposts", @"CSV: hangs",
    @"CSV: leaks", @"CSV: os_log", @"CSV: file and network operations", nil]];
  NSSavePanel *panel = [NSSavePanel savePanel];
  [panel setTitle: @"Export Trace"];
  [panel setAccessoryView: popup];
  if ([panel runModalForDirectory: NSHomeDirectory()
                             file: [[[_tracePath lastPathComponent] stringByDeletingPathExtension]
                                     stringByAppendingPathExtension: @"json"]] != NSOKButton)
    return;
  NSInteger idx = [popup indexOfSelectedItem];
  NSString *format, *table = nil;
  if (idx < 4)
    format = [formats objectAtIndex: (NSUInteger)idx];
  else
    {
      format = @"csv";
      table = [[GSPExporter csvTables] objectAtIndex: (NSUInteger)(idx - 4)];
    }
  NSError *error = nil;
  NSData *d = nil;
  @try
    {
      d = [GSPExporter exportTrace: _trace process: _renderer.process format: format
                             table: table error: &error];
    }
  /* __unsafe_unretained works around an observed failure, not an ARC rule:
     with clang 19, libobjc2 2.3 and gnustep-base 1.31, a strong catch
     variable that is rethrown frees an NSObject-derived exception before
     the next handler gets it (GSPerformanceTests
     testRethrownExceptionSurvives).  */
  @catch (__unsafe_unretained NSException *e)
    {
      /* An analysis ran out of memory: report it as a failed export.  */
      if (![[e name] isEqual: NSMallocException])
        @throw;
      error = [NSError errorWithDomain: NSPOSIXErrorDomain code: ENOMEM
        userInfo: @{NSLocalizedDescriptionKey: [NSString stringWithFormat: @"Out of memory: %@", [e reason]]}];
    }
  if (d == nil || ![d writeToFile: [panel filename] atomically: YES])
    NSRunAlertPanel(@"Export Failed", @"%@", @"OK", nil, nil,
                    error ? [error localizedDescription] : @"Cannot write the file.");
}

/* ------------------------------------------------------------------ */
/* timeline / detail coordination                                      */

- (void) showGenerations: (id)sender
{
  if (!_trace || ![_trace.instrumentIdentifiers containsObject: GSPInstrumentAllocations]) return;
  [_generationsWindow close];
  _generationsWindow = [[PDInvestigationWindowController alloc] initWithTrace: _trace
    process: _renderer.process generations: YES
    start: _timeline.hasSelection ? [_trace absoluteTime: _timeline.selectionStart] : 0
    end: _timeline.hasSelection ? [_trace absoluteTime: _timeline.selectionEnd] : 0];
  [_generationsWindow showWindow: self];
}

- (void) compareRecording: (id)sender
{
  if (!_trace || self.isRecording) return;
  [_comparisonWindow close];
  _comparisonWindow = [[PDInvestigationWindowController alloc] initWithTrace: _trace
    process: _trace.targetProcess generations: NO
    start: _timeline.hasSelection ? [_trace absoluteTime: _timeline.selectionStart] : 0
    end: _timeline.hasSelection ? [_trace absoluteTime: _timeline.selectionEnd] : 0];
  if ([_runSet.runs count] > 1)
    {
      /* Every other run of the set, as a baseline; the first usable one
         is compared straight away.  */
      NSMutableArray *titles = [NSMutableArray array], *indexes = [NSMutableArray array];
      NSUInteger selected = NSNotFound;
      for (GSPRunSetRun *run in _runSet.runs)
        if (run.index != _runIndex)
          {
            if (selected == NSNotFound && run.usable)
              selected = titles.count;
            [titles addObject: run_title(run)];
            [indexes addObject: @(run.index)];
          }
      __weak PDTraceWindowController *owner = self;
      [_comparisonWindow offerBaselineRuns: titles current: run_title([self runAtIndex: _runIndex])
        selected: selected loader: ^GSPTrace *(NSUInteger i, NSError **error) {
          return [owner traceForRunIndex: [indexes[i] unsignedIntegerValue] error: error];
        }];
    }
  [_comparisonWindow showWindow: self];
}

- (void) timelineSelectionDidChange: (PDTimelineView *)view
{
  if (view.hasSelection)
    [_detail setRangeStart: [_trace absoluteTime: view.selectionStart]
                       end: [_trace absoluteTime: view.selectionEnd]];
  else
    [_detail setRangeStart: 0 end: 0];
}

- (void) timeline: (PDTimelineView *)view didSelectTrack: (NSUInteger)track
{
  uint32_t tid = [_renderer threadForTrack: track];
  NSString *ident = [_renderer instrumentForTrack: track];
  if ([ident hasPrefix: @"states"])
    return;   /* Thread States has no detail view of its own; keep the current one. */
  if (tid)
    {
      NSString *tp = [_renderer.trackIdentifiers containsObject: GSPInstrumentTimeProfiler]
        ? GSPInstrumentTimeProfiler : GSPInstrumentSystemProfiler;
      if (![tp isEqual: _detail.instrument])
        [_detail showInstrument: tp];
      [_detail showThread: tid];
      return;
    }
  if (ident && ![ident isEqual: _detail.instrument])
    [_detail showInstrument: ident];
  else if ([ident isEqual: GSPInstrumentTimeProfiler] || [ident isEqual: GSPInstrumentSystemProfiler])
    [_detail showThread: 0];
}

- (void) detailController: (PDDetailController *)dc
       showTimeRangeStart: (GSPTime)start end: (GSPTime)end
{
  /* Show where the item is without filtering the detail list itself. */
  double s = [_trace relativeTime: start], e = [_trace relativeTime: end];
  if (e - s < 0.0005)
    {
      s -= 0.00025;
      e += 0.00025;
    }
  id saved = _timeline.delegate;
  _timeline.delegate = nil;
  [_timeline setSelectionFrom: s to: e];
  _timeline.delegate = saved;
  if (s < _timeline.visibleStart || e > _timeline.visibleStart + _timeline.visibleDuration)
    _timeline.visibleStart = MAX(0, (s + e) / 2 - _timeline.visibleDuration / 2);
}

/* View menu actions arrive through the window delegate; the timeline
   does the work whether or not it is first responder.  */
- (void) zoomIn: (id)sender { [_timeline zoomIn: sender]; }
- (void) zoomOut: (id)sender { [_timeline zoomOut: sender]; }
- (void) zoomToFit: (id)sender { [_timeline zoomToFit: sender]; }
- (void) zoomToSelection: (id)sender { [_timeline zoomToSelection: sender]; }
- (void) clearSelection { [_timeline clearSelection]; }

- (BOOL) validateMenuItem: (NSMenuItem *)item
{
  if (item.action == @selector(showGenerations:))
    return _trace && [_trace.instrumentIdentifiers containsObject: GSPInstrumentAllocations];
  if (item.action == @selector(compareRecording:)) return _trace && !self.isRecording;
  SEL a = [item action];
  if (a == @selector(startRecording:))
    return !_loading && !_recorder.isRecording;
  if (a == @selector(stopRecording:))
    return _recorder.isRecording;
  if (a == @selector(checkForLeaksNow:))
    return _recorder.isRecording && [_options.instrumentIdentifiers containsObject: GSPInstrumentLeaks];
  if (a == @selector(saveTraceAs:))
    return (_trace != nil || (_unreadableMessage != nil && _tracePath != nil))
      && !_recorder.isRecording;
  if (a == @selector(exportTrace:))
    return _trace != nil && !_recorder.isRecording;
  return YES;
}

- (BOOL) windowShouldClose: (id)sender
{
  if (_recorder.isRecording)
    {
      NSInteger r = NSRunAlertPanel(@"Stop Recording?",
        @"Closing the window stops the recording and ends the target.",
        @"Stop and Close", @"Cancel", nil);
      if (r != NSAlertDefaultReturn)
        return NO;
      [_recorder stop];
      [_recorder waitUntilFinished];
    }
  if (_temporary && (_trace != nil || _unreadableMessage != nil))
    {
      NSInteger r = NSRunAlertPanel(@"Save Trace?",
        @"This recording has not been saved. It stays in the temporary folder until the system cleans it up.",
        @"Save…", @"Close", nil);
      if (r == NSAlertDefaultReturn)
        {
          [self saveTraceAs: nil];
          return !_temporary;
        }
    }
  return YES;
}

- (void) windowWillClose: (NSNotification *)note
{
  _closed = YES;
  [_generationsWindow close];
  [_comparisonWindow close];
  [_timer invalidate];
  _timer = nil;
  [[NSNotificationCenter defaultCenter] postNotificationName: @"PDTraceWindowClosed"
                                                      object: self];
}

@end
