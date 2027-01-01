/* SPDX-License-Identifier: LGPL-2.1-or-later */
#import "GSPAnalysis.h"
#import "GSPSyscallNames.h"
#include <GSPerformance/gsp_format.h>
#include <stdlib.h>

static int
compare_u64(const void *a, const void *b)
{
  uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
  return x < y ? -1 : x > y;
}

/* Nearest rank: ceil(n * percentile / 100) - 1, with no floating rounding. */
static uint64_t
percentile(NSMutableData *data, unsigned percent)
{
  NSUInteger n = data.length / sizeof(uint64_t);
  if (!n) return 0;
  qsort(data.mutableBytes, n, sizeof(uint64_t), compare_u64);
  NSUInteger rank = (n / 100) * percent + ((n % 100) * percent + 99) / 100;
  return ((const uint64_t *)data.bytes)[rank ? rank - 1 : 0];
}

@interface GSPSignpostRollup ()
- (void) addDuration: (uint64_t)duration;
- (void) finish;
@end
@implementation GSPSignpostRollup
{
  NSMutableData *_durations;
}
- (NSArray *) identity
{
  NSArray *base = @[_subsystem ?: @"", _category ?: @"", _name ?: @""];
  return _group ? [base arrayByAddingObject: _group] : base;
}
- (double) meanNS { return _count ? _totalNS / (double)_count : 0; }
- (void) addDuration: (uint64_t)duration
{
  if (!_durations) _durations = [NSMutableData data];
  [_durations appendBytes: &duration length: sizeof(duration)];
  if (!_count || duration < _minNS) _minNS = duration;
  if (duration > _maxNS) _maxNS = duration;
  _count++; _totalNS += duration;
}
- (void) finish
{
  _p50NS = percentile(_durations, 50);
  _p95NS = percentile(_durations, 95);
  _durations = nil;
}
@end

typedef struct rollup_point { uint64_t time, value; } rollup_point;
typedef struct rollup_window { uint64_t start, end; } rollup_window;
static void
add_point(NSMutableData *data, uint64_t time, uint64_t value)
{
  rollup_point point = { time, value };
  [data appendBytes: &point length: sizeof(point)];
}
static int
compare_points(const void *a, const void *b)
{
  uint64_t x = ((const rollup_point *)a)->time, y = ((const rollup_point *)b)->time;
  return x < y ? -1 : x > y;
}

/* Prefix sums make each interval query logarithmic in sample/allocation
   count, rather than rescanning an allocation trace for every interval. */
@interface GSPRollupSeries : NSObject
- (instancetype) initWithPoints: (NSMutableData *)data;
- (uint64_t) sumFrom: (uint64_t)start to: (uint64_t)end;
@end
@implementation GSPRollupSeries
{
  NSMutableData *_times, *_prefix;
  NSUInteger _count;
}
- (instancetype) initWithPoints: (NSMutableData *)data
{
  if ((self = [super init]))
    {
      _count = data.length / sizeof(rollup_point);
      rollup_point *points = data.mutableBytes;
      BOOL sorted = YES;
      for (NSUInteger i = 1; i < _count; i++)
        if (points[i].time < points[i - 1].time) { sorted = NO; break; }
      if (!sorted) qsort(points, _count, sizeof(*points), compare_points);
      _times = [NSMutableData dataWithLength: _count * sizeof(uint64_t)];
      _prefix = [NSMutableData dataWithLength: (_count + 1) * sizeof(uint64_t)];
      uint64_t *times = _times.mutableBytes, *prefix = _prefix.mutableBytes;
      for (NSUInteger i = 0; i < _count; i++)
        { times[i] = points[i].time; prefix[i + 1] = prefix[i] + points[i].value; }
    }
  return self;
}
- (NSUInteger) lowerBound: (uint64_t)time
{
  const uint64_t *times = _times.bytes;
  NSUInteger lo = 0, hi = _count;
  while (lo < hi)
    {
      NSUInteger mid = lo + (hi - lo) / 2;
      if (times[mid] < time) lo = mid + 1; else hi = mid;
    }
  return lo;
}
- (uint64_t) sumFrom: (uint64_t)start to: (uint64_t)end
{
  if (end <= start) return 0;
  const uint64_t *prefix = _prefix.bytes;
  return prefix[[self lowerBound: end]] - prefix[[self lowerBound: start]];
}
@end

static NSUInteger
signpost_lower_bound(NSArray *posts, uint64_t time)
{
  NSUInteger lo = 0, hi = posts.count;
  while (lo < hi)
    {
      NSUInteger mid = lo + (hi - lo) / 2;
      if ([(GSPSignpost *)posts[mid] beginTime] < time) lo = mid + 1; else hi = mid;
    }
  return lo;
}

static BOOL
in_windows(uint64_t time, NSData *data)
{
  const rollup_window *windows = data.bytes;
  NSUInteger lo = 0, hi = data.length / sizeof(*windows);
  while (lo < hi)
    {
      NSUInteger mid = lo + (hi - lo) / 2;
      if (windows[mid].end <= time) lo = mid + 1; else hi = mid;
    }
  return lo < data.length / sizeof(*windows) && windows[lo].start <= time;
}

NSArray *
GSPWaitCategories(void)
{
  return @[@"lock", @"condition wait", @"socket/poll", @"idle accept", @"sleep", @"other"];
}

NSDictionary *
GSPBlockedTimeByWait(GSPTrace *trace, GSPProcess *process)
{
  NSMutableDictionary *byThread = [NSMutableDictionary dictionary];
  for (NSUInteger i = 0; i < process.sampleCount; i++)
    {
      const GSPSample *sample = &process.samples[i];
      if (sample->kind != GSP_SAMPLE_BLOCKED)
        continue;
      GSPSampleMetadata metadata = [process metadataForSample: sample];
      NSString *category = GSPWaitCategory(metadata.waitKind, metadata.syscallNumber, trace.machine);
      NSMutableDictionary *row = byThread[@(sample->tid)];
      if (!row) { row = [NSMutableDictionary dictionary]; byThread[@(sample->tid)] = row; }
      row[category] = @([row[category] unsignedLongLongValue] + metadata.durationNS);
    }
  return byThread;
}

NSString *
GSPWaitCategory(uint32_t waitKind, int32_t syscallNumber, NSString *machine)
{
  switch (waitKind)
    {
    case GSP_WAIT_MUTEX:
      return @"lock";   /* mutual exclusion: someone else holds it */
    case GSP_WAIT_COND: case GSP_WAIT_SEM:
      return @"condition wait";   /* waiting for a signal: work, a state, a slot */
    case GSP_WAIT_POLL: case GSP_WAIT_SELECT: case GSP_WAIT_EPOLL:
    case GSP_WAIT_RECV: case GSP_WAIT_CONNECT:
      return @"socket/poll";
    case GSP_WAIT_ACCEPT:
      return @"idle accept";   /* waiting for a connection, not serving one */
    case GSP_WAIT_SLEEP:
      return @"sleep";
    case GSP_WAIT_UNKNOWN:
      break;
    default:
      return @"other";   /* read/write on any fd, child waits */
    }
  NSString *name = syscallNumber >= 0 ? GSPSyscallName(syscallNumber, machine) : nil;
  if (!name)
    return @"other";
  /* Without the interposed frame a futex wait could be a mutex or a
     condition variable; it stays "lock" (documented as including them). */
  if ([name isEqual: @"futex"] || [name isEqual: @"futex_waitv"])
    return @"lock";
  if ([name isEqual: @"accept"] || [name isEqual: @"accept4"])
    return @"idle accept";
  if ([@[@"poll", @"ppoll", @"select", @"pselect6", @"epoll_wait", @"epoll_pwait", @"epoll_pwait2",
         @"recvfrom", @"recvmsg", @"recvmmsg", @"connect"] containsObject: name])
    return @"socket/poll";
  if ([name isEqual: @"nanosleep"] || [name isEqual: @"clock_nanosleep"])
    return @"sleep";
  return @"other";
}

BOOL
GSPSignpostGroupingIsValid(NSString *grouping)
{
  return grouping == nil || [grouping isEqual: @"name"] || [grouping isEqual: @"message"]
    || ([grouping hasPrefix: @"message-prefix:"] && grouping.length > [@"message-prefix:" length]);
}

NSString *
GSPSignpostGroupForMessage(NSString *grouping, NSString *message)
{
  if (grouping == nil || [grouping isEqual: @"name"])
    return nil;
  if (message.length == 0)
    return @"(no message)";
  if ([grouping hasPrefix: @"message-prefix:"])
    {
      NSString *separator = [grouping substringFromIndex: [@"message-prefix:" length]];
      /* Search after the first character, so "/db/users/3" with "/" is "/db". */
      NSRange r = [message rangeOfString: separator options: 0
                                   range: NSMakeRange(1, message.length - 1)];
      if (r.location != NSNotFound)
        return [message substringToIndex: r.location];
    }
  return message;
}

static GSPSignpostRollup *
row_for(NSMutableDictionary *by, GSPSignpost *post, NSString *grouping)
{
  NSString *group = GSPSignpostGroupForMessage(grouping,
    post.beginMessage.length ? post.beginMessage : post.endMessage);
  NSArray *key = @[post.subsystem ?: @"", post.category ?: @"", post.name ?: @"", group ?: [NSNull null]];
  GSPSignpostRollup *row = by[key];
  if (!row)
    {
      row = [GSPSignpostRollup new];
      row.subsystem = key[0]; row.category = key[1]; row.name = key[2]; row.group = group;
      row.eventCounts = @{};
      by[key] = row;
    }
  return row;
}

@implementation GSPSignpostRollupAnalysis
{
  NSArray *_rows;
  BOOL _allocationsRecorded, _cpuRecorded;
  NSString *_grouping;
  uint64_t _clippedCount, _truncatedCount, _unmatchedEndCount, _overallP95NS;
}
- (NSArray *) rows { return _rows; }
- (BOOL) allocationsRecorded { return _allocationsRecorded; }
- (BOOL) cpuRecorded { return _cpuRecorded; }
- (uint64_t) clippedCount { return _clippedCount; }
- (uint64_t) truncatedCount { return _truncatedCount; }
- (uint64_t) unmatchedEndCount { return _unmatchedEndCount; }
- (uint64_t) overallP95NS { return _overallP95NS; }
- (NSString *) grouping { return _grouping; }

- (instancetype) initWithTrace: (GSPTrace *)trace process: (GSPProcess *)process
                         start: (GSPTime)start end: (GSPTime)end
                       threads: (NSSet *)threads exclusive: (BOOL)exclusive
{
  return [self initWithTrace: trace process: process start: start end: end
                     threads: threads exclusive: exclusive grouping: nil];
}

- (instancetype) initWithTrace: (GSPTrace *)trace process: (GSPProcess *)process
                         start: (GSPTime)start end: (GSPTime)end
                       threads: (NSSet *)threads exclusive: (BOOL)exclusive
                      grouping: (NSString *)grouping
{
  if ((self = [super init]) == nil) return nil;
  NSParameterAssert(GSPSignpostGroupingIsValid(grouping));
  _grouping = [grouping isEqual: @"name"] ? nil : [grouping copy];
  GSPTime lower = start ?: process.startTime;
  GSPTime upper = end ?: process.endTime;
  NSParameterAssert(lower <= upper);
  NSArray *instruments = trace.instrumentIdentifiers;
  _allocationsRecorded = process.allocationEventCount > 0 || [instruments containsObject: @"allocations"]
    || [instruments containsObject: @"leaks"];
  _cpuRecorded = process.fromPerf || [instruments containsObject: @"time-profiler"]
    || [instruments containsObject: @"system-profiler"];
  GSPRollupSeries *allCPU, *allocCounts, *allocBytes;
  NSMutableDictionary *threadCPU = [NSMutableDictionary dictionary];
  @autoreleasepool
    {
      NSMutableData *cpu = [NSMutableData data], *counts = [NSMutableData data], *bytes = [NSMutableData data];
      for (NSUInteger i = 0; i < process.sampleCount; i++)
        {
          const GSPSample *sample = &process.samples[i];
          if (!gsp_sample_is_cpu(sample->kind)) continue;
          _cpuRecorded = YES;
          add_point(cpu, sample->time, sample->weight);
          NSMutableData *own = threadCPU[@(sample->tid)];
          if (!own) { own = [NSMutableData data]; threadCPU[@(sample->tid)] = own; }
          add_point(own, sample->time, sample->weight);
        }
      allCPU = [[GSPRollupSeries alloc] initWithPoints: cpu];
      for (NSNumber *tid in [threadCPU allKeys])
        threadCPU[tid] = [[GSPRollupSeries alloc] initWithPoints: threadCPU[tid]];
      const GSPAllocationEvent *allocs = process.allocationEvents;
      NSUInteger allocCount = process.allocationEventCount;
      for (NSUInteger i = 0; i < allocCount; i++)
        {
          const GSPAllocationEvent *allocation = &allocs[i];
          if (allocation->isFree) continue;
          add_point(counts, allocation->time, 1);
          add_point(bytes, allocation->time, allocation->size);
        }
      allocCounts = [[GSPRollupSeries alloc] initWithPoints: counts];
      allocBytes = [[GSPRollupSeries alloc] initWithPoints: bytes];
    }
  NSMutableDictionary *intervalsByThread = [NSMutableDictionary dictionary];
  NSMutableArray *events = [NSMutableArray array];
  for (GSPSignpost *post in process.signposts)
    {
      if (post.isEvent) { [events addObject: post]; continue; }
      NSMutableArray *intervals = intervalsByThread[@(post.tid)];
      if (!intervals) { intervals = [NSMutableArray array]; intervalsByThread[@(post.tid)] = intervals; }
      [intervals addObject: post];
    }
  NSMutableDictionary *by = [NSMutableDictionary dictionary];
  NSMutableData *allDurations = [NSMutableData data];
  double milliseconds = (process.sampleIntervalMicroseconds ?: 1000) / 1000.0;
  for (NSArray *intervals in [intervalsByThread allValues])
    for (GSPSignpost *post in intervals)
      @autoreleasepool
      {
        if (threads && ![threads containsObject: @(post.tid)]) continue;
        if (post.endTime < lower || post.beginTime > upper
            || (post.beginTime == upper && (end || post.endTime > post.beginTime))
            || (post.endTime == lower && post.beginTime < post.endTime)) continue;
        uint64_t begin = MAX(lower, post.beginTime), finish = MIN(upper, post.endTime);
        if (finish < begin) continue;
        GSPSignpostRollup *row = row_for(by, post, _grouping);
        if (post.beginTime < lower || post.endTime > upper) { row.clippedCount++; _clippedCount++; }
        if (post.isOpen) { row.truncatedCount++; _truncatedCount++; }
        NSMutableData *cuts = [NSMutableData data];
        if (exclusive && finish > begin)
          for (NSUInteger j = signpost_lower_bound(intervals, post.beginTime); j < intervals.count; j++)
            {
              GSPSignpost *child = intervals[j];
              if (child.beginTime >= post.endTime) break;
              if (child == post || child.endTime > post.endTime
                  || (child.beginTime == post.beginTime && child.endTime == post.endTime)) continue;
              uint64_t a = MAX(begin, child.beginTime), b = MIN(finish, child.endTime);
              if (b <= a) continue;
              NSUInteger n = cuts.length / sizeof(rollup_window);
              rollup_window *windows = cuts.mutableBytes;
              if (n && a <= windows[n - 1].end) windows[n - 1].end = MAX(windows[n - 1].end, b);
              else { rollup_window window = { a, b }; [cuts appendBytes: &window length: sizeof(window)]; }
            }
        uint64_t duration = finish - begin;
        uint64_t cpuAll = [allCPU sumFrom: begin to: finish];
        GSPRollupSeries *ownCPU = threadCPU[@(post.tid)];
        uint64_t cpuOwn = [ownCPU sumFrom: begin to: finish];
        uint64_t allocations = [allocCounts sumFrom: begin to: finish], allocated = [allocBytes sumFrom: begin to: finish];
        const rollup_window *windows = cuts.bytes;
        for (NSUInteger j = 0; j < cuts.length / sizeof(*windows); j++)
          {
            uint64_t a = windows[j].start, b = windows[j].end;
            duration -= b - a;
            cpuAll -= [allCPU sumFrom: a to: b]; cpuOwn -= [ownCPU sumFrom: a to: b];
            allocations -= [allocCounts sumFrom: a to: b]; allocated -= [allocBytes sumFrom: a to: b];
          }
        [row addDuration: duration];
        [allDurations appendBytes: &duration length: sizeof(duration)];
        row.cpuAllMilliseconds += cpuAll * milliseconds; row.cpuOwnMilliseconds += cpuOwn * milliseconds;
        row.allocationCount += allocations; row.allocationBytes += allocated;
        NSMutableDictionary *eventCounts = [row.eventCounts mutableCopy];
        for (NSUInteger j = signpost_lower_bound(events, begin); j < events.count; j++)
          {
            GSPSignpost *event = events[j];
            if (event.beginTime >= finish) break;
            if (!in_windows(event.beginTime, cuts))
              eventCounts[event.name ?: @""] = @([eventCounts[event.name ?: @""] unsignedLongLongValue] + 1);
          }
        row.eventCounts = eventCounts;
      }
  for (GSPSignpost *post in process.unmatchedSignpostEnds)
    if ((!threads || [threads containsObject: @(post.tid)]) && post.beginTime >= lower
        && (end ? post.beginTime < upper : post.beginTime <= upper))
      { row_for(by, post, _grouping).unmatchedEndCount++; _unmatchedEndCount++; }
  for (GSPSignpostRollup *row in by.allValues) [row finish];
  _overallP95NS = percentile(allDurations, 95);
  _rows = by.allValues;
  _rows = [self rowsSortedBy: @"total"];
  return self;
}
- (NSArray *) rowsSortedBy: (NSString *)sort
{
  return [_rows sortedArrayUsingComparator: ^NSComparisonResult(GSPSignpostRollup *a, GSPSignpostRollup *b) {
    uint64_t x = [sort isEqual: @"p95"] ? a.p95NS : [sort isEqual: @"max"] ? a.maxNS : [sort isEqual: @"count"] ? a.count : a.totalNS;
    uint64_t y = [sort isEqual: @"p95"] ? b.p95NS : [sort isEqual: @"max"] ? b.maxNS : [sort isEqual: @"count"] ? b.count : b.totalNS;
    if (x != y) return x > y ? NSOrderedAscending : NSOrderedDescending;
    return [a.identity.description compare: b.identity.description];
  }];
}
@end
