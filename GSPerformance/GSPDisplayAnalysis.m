/* SPDX-License-Identifier: LGPL-2.1-or-later */
#import "GSPAnalysis.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>

static const uint64_t DisplayGapMinimumNS = 50000000;
static const uint64_t DisplayGapActivityDenominator = 10;

static double
offset_ms(GSPTime time, GSPTime origin)
{
  return time >= origin ? (double)(time - origin) / 1e6 : -(double)(origin - time) / 1e6;
}

static void
event_details(NSMutableDictionary *row, NSString *message)
{
  row[@"event_label"] = @"unknown";
  if (![message hasPrefix: @"v1 type="]) return;
  const char *text = message.UTF8String + 8;
  if (*text < '0' || *text > '9') return;
  char *end;
  errno = 0;
  uint64_t type = strtoull(text, &end, 10);
  if (errno == ERANGE || (*end && *end != ' ')) return;
  NSString *name = [GSPDisplayAnalysis nameForEventType: type];
  row[@"event_type"] = @(type);
  if (name) row[@"event_name"] = name;
  row[@"event_label"] = name ? [NSString stringWithFormat: @"%@(%llu)", name, (unsigned long long)type]
    : [NSString stringWithFormat: @"type %llu", (unsigned long long)type];
}

typedef struct display_point
{
  uint64_t time, views, invalidations;
  double area;
} display_point;

static NSDictionary *
statistics(NSArray *rows)
{
  NSArray *values = [[rows valueForKey: @"duration_ns"] sortedArrayUsingSelector: @selector(compare:)];
  NSUInteger n = values.count;
  return @{ @"count": @(n), @"p50_ns": n ? values[(n - 1) / 2] : @0,
    @"p95_ns": n ? values[(n / 100) * 95 + ((n % 100) * 95 + 99) / 100 - 1] : @0,
    @"max_ns": n ? values[n - 1] : @0 };
}

static double
rect_area(NSString *message)
{
  if (![message hasPrefix: @"v1 "] || message.length != 70) return 0;
  const char *text = message.UTF8String;
  double values[4];
  for (unsigned i = 0; i < 4; i++)
    {
      char word[17]; memcpy(word, text + 3 + i * 17, 16); word[16] = 0;
      char *end; uint64_t bits = strtoull(word, &end, 16);
      if (*end) return 0;
      memcpy(&values[i], &bits, sizeof(bits));
    }
  double area = values[2] * values[3];
  return values[2] > 0 && values[3] > 0 && isfinite(area) ? area : 0;
}

static NSUInteger
lower_point(NSData *data, uint64_t time)
{
  const display_point *p = data.bytes;
  NSUInteger lo = 0, hi = data.length / sizeof(*p);
  while (lo < hi)
    { NSUInteger mid = lo + (hi - lo) / 2; if (p[mid].time < time) lo = mid + 1; else hi = mid; }
  return lo;
}
static display_point
prefix(NSData *data, uint64_t time)
{
  NSUInteger i = lower_point(data, time);
  return i ? ((const display_point *)data.bytes)[i - 1] : (display_point){0};
}
static void
add_metrics(NSMutableDictionary *row, NSData *data, uint64_t start, uint64_t end)
{
  display_point a = prefix(data, start), b = prefix(data, end);
  row[@"view_display_calls"] = @(b.views - a.views);
  row[@"invalidations"] = @(b.invalidations - a.invalidations);
  row[@"requested_area"] = @(MAX(0, b.area - a.area));
}

@implementation GSPDisplayAnalysis
+ (NSString *) nameForEventType: (uint64_t)type
{
  /* Checked against AppKit/NSEvent.h by the unit suite. Keep gaps unknown. */
  static const char *names[] = {
    NULL, "LeftMouseDown", "LeftMouseUp", "RightMouseDown", "RightMouseUp",
    "MouseMoved", "LeftMouseDragged", "RightMouseDragged", "MouseEntered", "MouseExited",
    "KeyDown", "KeyUp", "FlagsChanged", "AppKitDefined", "SystemDefined", "ApplicationDefined",
    "Periodic", "CursorUpdate", "Rotate", "BeginGesture", "EndGesture", NULL,
    "ScrollWheel", "TabletPoint", "TabletProximity", "OtherMouseDown", "OtherMouseUp",
    "OtherMouseDragged", NULL, "Gesture", "Magnify", "Swipe", "SmartMagnify", "QuickLook",
    "Pressure", NULL, NULL, "DirectTouch", "ChangeMode"
  };
  return type < sizeof(names) / sizeof(*names) && names[type]
    ? [NSString stringWithUTF8String: names[type]] : nil;
}

- (instancetype) initWithProcess: (GSPProcess *)process from: (GSPTime)start
                             to: (GSPTime)end threads: (NSSet *)threads
{
  if (!(self = [super init])) return nil;
  if (!end) end = UINT64_MAX;
  _hookStatus = @"not observed (disabled, startup not reached, or no GNUstep GUI classes)";
  NSMutableArray *events = [NSMutableArray array], *passes = [NSMutableArray array];
  NSMutableDictionary *classes = [NSMutableDictionary dictionary], *points = [NSMutableDictionary dictionary];
  NSMutableDictionary *stacks = [NSMutableDictionary dictionary];
  NSMutableDictionary *passThreads = [NSMutableDictionary dictionary];
  uint32_t mainTID = process.mainThread.tid;
  for (GSPSignpost *post in process.signposts)
    {
      @autoreleasepool
        {
          if (![post.subsystem isEqual: @"gsperf.display"]) continue;
          if ([post.category isEqual: @"diagnostic"])
            {
              if ([post.name isEqual: @"hooks-installed"] && [post.beginMessage hasPrefix: @"v1 overrides="])
                {
                  _overrideCount = [[post.beginMessage substringFromIndex: 13] integerValue];
                  _hookStatus = @"installed";
                }
              else if ([post.name isEqual: @"hooks-unavailable"])
                _hookStatus = [@"unavailable: " stringByAppendingString: post.beginMessage ?: @"unknown failure"];
              continue;
            }
          if ([post.category isEqual: @"event-handling"] && post.tid == mainTID)
            _eventHookObserved = YES;
          NSNumber *tid = @(post.tid);
          if (threads && ![threads containsObject: tid]) continue;
          if (post.beginTime < start || post.beginTime >= end) continue;
          if (!post.isEvent && (post.isOpen || post.endTime > end)) { _incompleteIntervals++; continue; }
          BOOL view = [post.category isEqual: @"view-display"];
          BOOL invalidation = [post.category isEqual: @"invalidation"] && post.isEvent;
          if (view || invalidation)
            {
              NSMutableDictionary *row = classes[post.name ?: @"?"];
              if (!row)
                {
                  row = [@{ @"class": post.name ?: @"?", @"display_calls": @0, @"inclusive_ns": @0,
                    @"exclusive_ns": @0, @"requested_area": @0, @"invalidations": @0 } mutableCopy];
                  classes[post.name ?: @"?"] = row;
                }
              if (view)
                {
                  row[@"display_calls"] = @([row[@"display_calls"] unsignedLongLongValue] + 1);
                  row[@"inclusive_ns"] = @([row[@"inclusive_ns"] unsignedLongLongValue] + post.duration);
                  row[@"exclusive_ns"] = @([row[@"exclusive_ns"] unsignedLongLongValue] + post.duration);
                  row[@"requested_area"] = @([row[@"requested_area"] doubleValue] + rect_area(post.beginMessage));
                  NSMutableArray *stack = stacks[tid];
                  if (!stack) { stack = [NSMutableArray array]; stacks[tid] = stack; }
                  while (stack.count && [(GSPSignpost *)[stack.lastObject objectForKey: @"post"] endTime] <= post.beginTime)
                    [stack removeLastObject];
                  if (stack.count)
                    {
                      NSDictionary *parent = stack.lastObject;
                      GSPSignpost *parentPost = parent[@"post"];
                      if (post.endTime <= parentPost.endTime)
                        {
                          NSMutableDictionary *parentRow = parent[@"row"];
                          uint64_t value = [parentRow[@"exclusive_ns"] unsignedLongLongValue];
                          parentRow[@"exclusive_ns"] = @(value >= post.duration ? value - post.duration : 0);
                        }
                    }
                  [stack addObject: @{ @"post": post, @"row": row }];
                }
              else row[@"invalidations"] = @([row[@"invalidations"] unsignedLongLongValue] + 1);
              NSMutableData *data = points[tid];
              if (!data) { data = [NSMutableData data]; points[tid] = data; }
              display_point point = data.length ? ((const display_point *)data.bytes)[data.length / sizeof(point) - 1] : (display_point){0};
              point.time = post.beginTime;
              point.views += view; point.invalidations += invalidation;
              point.area += view ? rect_area(post.beginMessage) : 0;
              [data appendBytes: &point length: sizeof(point)];
            }
          else if ([post.category isEqual: @"display-pass"] && !post.isEvent)
            {
              NSMutableDictionary *row = [@{ @"begin_ns": @(post.beginTime), @"end_ns": @(post.endTime),
                @"duration_ns": @(post.duration), @"tid": tid, @"attributed": @NO } mutableCopy];
              row[@"offset_ms"] = @(offset_ms(post.beginTime, process.startTime));
              [passes addObject: row];
              NSMutableArray *list = passThreads[tid];
              if (!list) { list = [NSMutableArray array]; passThreads[tid] = list; }
              [list addObject: row];
            }
          else if ([post.category isEqual: @"event-handling"] && post.tid == mainTID && !post.isEvent)
            [events addObject: post];
        }
    }
  for (NSMutableDictionary *row in passes)
    add_metrics(row, points[row[@"tid"]], [row[@"begin_ns"] unsignedLongLongValue], [row[@"end_ns"] unsignedLongLongValue]);
  /* Invalidations go to the next pass on their thread: each pass takes
     those from the previous pass's end through its own end.  */
  NSComparator byBegin = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"begin_ns"] compare: b[@"begin_ns"]]; };
  uint64_t attributed = 0, total = 0;
  for (NSNumber *tid in points)
    {
      NSData *data = points[tid];
      total += ((const display_point *)data.bytes)[data.length / sizeof(display_point) - 1].invalidations;
      uint64_t previous = start;
      for (NSMutableDictionary *row in [passThreads[tid] sortedArrayUsingComparator: byBegin])
        {
          uint64_t passEnd = [row[@"end_ns"] unsignedLongLongValue];
          uint64_t count = prefix(data, passEnd).invalidations - prefix(data, previous).invalidations;
          row[@"invalidations"] = @(count);
          attributed += count;
          previous = passEnd;
        }
    }
  _invalidationsWithoutPass = (NSUInteger)(total - attributed);
  NSMutableArray *latencies = [NSMutableArray array];
  NSArray *mainPasses = passThreads[@(mainTID)];
  for (GSPSignpost *event in events)
    {
      NSUInteger lo = 0, hi = mainPasses.count;
      while (lo < hi)
        { NSUInteger mid = lo + (hi - lo) / 2;
          if ([mainPasses[mid][@"begin_ns"] unsignedLongLongValue] < event.endTime) lo = mid + 1; else hi = mid; }
      if (lo == mainPasses.count) { _eventsWithoutPaint++; continue; }
      NSMutableDictionary *pass = mainPasses[lo];
      uint64_t endTime = [pass[@"end_ns"] unsignedLongLongValue];
      NSMutableDictionary *row = [@{ @"begin_ns": @(event.beginTime), @"end_ns": @(endTime),
        @"duration_ns": @(endTime - event.beginTime), @"event_ns": @(event.duration),
        @"display_ns": pass[@"duration_ns"], @"event": event.beginMessage ?: @"?" } mutableCopy];
      uint64_t duration = endTime - event.beginTime, gap = duration;
      gap = event.duration >= gap ? 0 : gap - event.duration;
      uint64_t paint = [pass[@"duration_ns"] unsignedLongLongValue];
      gap = paint >= gap ? 0 : gap - paint;
      row[@"gap_ns"] = @(gap);
      /* activity * 10 < duration, without overflow or rounding at 10%. */
      row[@"mostly_gap"] = @(duration > 0 && gap >= DisplayGapMinimumNS
        && duration - gap <= (duration - 1) / DisplayGapActivityDenominator);
      row[@"offset_ms"] = @(offset_ms(event.beginTime, process.startTime));
      event_details(row, event.beginMessage);
      add_metrics(row, points[@(mainTID)], event.beginTime, endTime);
      pass[@"attributed"] = @YES;
      [latencies addObject: row];
    }
  NSMutableArray *unattributed = [NSMutableArray array];
  for (NSDictionary *pass in passes)
    if (![pass[@"attributed"] boolValue] && [pass[@"tid"] unsignedIntValue] == mainTID) [unattributed addObject: pass];
  _latencyStatistics = statistics(latencies);
  _unattributedStatistics = statistics(unattributed);
  NSComparator worst = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"duration_ns"] compare: a[@"duration_ns"]]; };
  _latencies = [latencies sortedArrayUsingComparator: worst];
  _passes = [passes sortedArrayUsingComparator: worst];
  _viewClasses = [classes.allValues sortedArrayUsingComparator: ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
    NSComparisonResult result = [b[@"exclusive_ns"] compare: a[@"exclusive_ns"]];
    return result == NSOrderedSame ? [a[@"class"] compare: b[@"class"]] : result;
  }];
  return self;
}
@end
