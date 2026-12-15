/* SPDX-License-Identifier: LGPL-2.1-or-later */
#import "GSPComparison.h"
#import "GSPTrace.h"
#import "GSPCallTree.h"
#import "GSPAnalysis.h"

#include <math.h>

@implementation GSPComparisonRow
- (double) delta
{
  return _after - _before;
}
- (double) percentChange
{
  return _before != 0 ? 100.0 * (_after - _before) / _before : NAN;
}
- (BOOL) isRunSetRow
{
  return _beforeValues != nil && _afterValues != nil;
}
- (BOOL) isPaired
{
  return _pairedDifferences != nil;
}
- (double) spread
{
  if (_pairedDifferences)
    return fmax(_differenceMAD, _noiseFloor);
  return fmax(fmax(_beforeMAD, _afterMAD), _noiseFloor);
}
- (double) noise
{
  if (![self isRunSetRow])
    return NAN;
  double s = [self spread];
  return s > 0 ? fabs([self delta]) / s : (self.delta == 0 ? 0 : INFINITY);
}
@end

/* How signpost rows are keyed for GSPCompareSignposts (see
   GSPSignpostRollupAnalysis); nil groups by name. */
static NSString *signpost_grouping;

/* Whether CPU rows fold "~export+0xN" locator names to "~export". */
static BOOL fold_locators = YES;

@implementation GSPComparison

+ (void) setFoldsLocators: (BOOL)fold
{
  fold_locators = fold;
}

+ (BOOL) foldsLocators
{
  return fold_locators;
}

+ (NSString *) foldedLocatorName: (NSString *)name
{
  /* The symbolicator's "~export+0xN" (an unexported function located from
     the nearest export; no demangled name starts with "~").  N is the
     function's offset, or the address's when function boundaries are
     unknown, so one function can read as several rows and a side can
     have offsets the other lacks.  The folded row is every unnamed
     function after that export. */
  if (![name hasPrefix: @"~"])
    return name;
  NSRange plus = [name rangeOfString: @"+0x" options: NSBackwardsSearch];
  if (plus.location == NSNotFound || plus.location < 2 || NSMaxRange(plus) >= [name length])
    return name;
  NSString *tail = [name substringFromIndex: NSMaxRange(plus)];
  if ([tail rangeOfCharacterFromSet: [[NSCharacterSet characterSetWithCharactersInString:
        @"0123456789abcdefABCDEF"] invertedSet]].location != NSNotFound)
    return name;
  return [name substringToIndex: plus.location];
}

static NSString *
row_symbol(GSPCallTreeNode *node)
{
  NSString *name = fold_locators ? [GSPComparison foldedLocatorName: node.name] : node.name;
  return node.imageName.length ? [NSString stringWithFormat: @"%@ [%@]", name, node.imageName] : name;
}

+ (void) setSignpostGrouping: (NSString *)grouping
{
  NSParameterAssert(GSPSignpostGroupingIsValid(grouping));
  signpost_grouping = [grouping isEqual: @"name"] ? nil : [grouping copy];
}

+ (NSString *) signpostGrouping
{
  return signpost_grouping;
}

+ (BOOL) kindFromString: (NSString *)s kind: (GSPComparisonKind *)kind
{
  NSDictionary *map = [NSDictionary dictionaryWithObjectsAndKeys:
    [NSNumber numberWithInteger: GSPCompareCPU], @"cpu",
    [NSNumber numberWithInteger: GSPCompareCPU], @"top",
    [NSNumber numberWithInteger: GSPCompareAllocations], @"allocations",
    [NSNumber numberWithInteger: GSPCompareLeaks], @"leaks",
    [NSNumber numberWithInteger: GSPCompareSignposts], @"signposts",
    [NSNumber numberWithInteger: GSPCompareFiles], @"files",
    [NSNumber numberWithInteger: GSPCompareNetwork], @"network", nil];
  NSNumber *k = [map objectForKey: [s lowercaseString]];
  if (k == nil)
    return NO;
  *kind = (GSPComparisonKind)[k integerValue];
  return YES;
}

+ (BOOL) kindIsTime: (GSPComparisonKind)kind
{
  return kind == GSPCompareCPU || kind == GSPCompareCPUCallPaths || kind == GSPCompareSignposts;
}

+ (NSString *) formatValue: (double)value kind: (GSPComparisonKind)kind
{
  NSString *magnitude = [self kindIsTime: kind] ? GSPFormatDuration(fabs(value))
    : [GSPAllocationAnalysis formatBytes: (uint64_t)llround(fabs(value))];
  /* No sign for a value that prints as zero: "-0.00 µs" or "-0 B" would
     read as a change where there is none. */
  BOOL printsZero = [self kindIsTime: kind] ? fabs(value) < 0.005e-6 : llround(fabs(value)) == 0;
  return (value < 0 && !printsZero) ? [@"-" stringByAppendingString: magnitude] : magnitude;
}

+ (NSDictionary *) valuesFor: (GSPTrace *)trace kind: (GSPComparisonKind)kind
{
  return [self valuesFor: trace start: 0 end: 0 kind: kind];
}

static void
collect_paths(GSPCallTreeNode *node, NSString *prefix, double interval, NSMutableDictionary *values)
{
  for (GSPCallTreeNode *child in node.children)
    {
      NSString *name = [NSString stringWithFormat: @"%@%@%@", prefix,
        prefix.length ? @" → " : @"", row_symbol(child)];
      /* Folded locators can make two sibling paths one: add them. */
      values[name] = @([values[name] doubleValue] + child.totalWeight * interval);
      collect_paths(child, name, interval, values);
    }
}

+ (NSDictionary *) valuesFor: (GSPTrace *)trace start: (GSPTime)start end: (GSPTime)end
                        kind: (GSPComparisonKind)kind
{
  NSMutableDictionary *v = [NSMutableDictionary dictionary];
  GSPProcess *p = trace.targetProcess;

  switch (kind)
    {
    case GSPCompareCPU:
    case GSPCompareCPUCallPaths:
      {
        double interval = (p.sampleIntervalMicroseconds ?: 1000) / 1e6;
        GSPCallTree *tree = [GSPCallTree cpuTreeForProcess: p start: start end: end threads: nil
          options: kind == GSPCompareCPU ? GSPCallTreeTopFunctions : 0];
        if (kind == GSPCompareCPUCallPaths)
          collect_paths(tree.root, @"", interval, v);
        else
          for (GSPCallTreeNode *n in tree.root.children)
            if (n.selfWeight)
              {
                NSString *key = row_symbol(n);
                v[key] = @([v[key] doubleValue] + n.selfWeight * interval);
              }
        break;
      }
    case GSPCompareAllocations:
      {
        GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
        for (GSPAllocationCategory *c in [a categoriesFrom: start to: end])
          if (c.index != UINT32_MAX)
            [v setObject: [NSNumber numberWithDouble: (double)c.totalBytes] forKey: c.name];
        break;
      }
    case GSPCompareLeaks:
      {
        GSPLeakAnalysis *la = [[GSPLeakAnalysis alloc] initWithProcess: p];
        GSPLeakSnapshot *snapshot = nil;
        for (GSPLeakSnapshot *candidate in p.leakSnapshots)
          if ((!end || candidate.time <= end) && (!snapshot || candidate.time > snapshot.time))
            snapshot = candidate;
        if (!snapshot) break;
        for (GSPLeakGroup *g in [la groupsForSnapshot: snapshot])
          [v setObject: [NSNumber numberWithDouble: (double)g.bytes] forKey: g.name];
        break;
      }
    case GSPCompareSignposts:
      {
        GSPSignpostRollupAnalysis *analysis = [[GSPSignpostRollupAnalysis alloc]
          initWithTrace: trace process: p start: start end: end threads: nil exclusive: NO grouping: signpost_grouping];
        for (GSPSignpostRollup *row in analysis.rows)
          v[[row.identity componentsJoinedByString: @" / "]] = @(row.p95NS / 1e9);
        break;
      }
    case GSPCompareFiles:
    case GSPCompareNetwork:
      {
        GSPIOAnalysis *io = [[GSPIOAnalysis alloc] initWithProcess: p];
        for (GSPIOSummary *s in [io summariesForNetwork: kind == GSPCompareNetwork from: start to: end])
          [v setObject: [NSNumber numberWithDouble: (double)(s.bytesRead + s.bytesWritten)]
                forKey: s.name];
        break;
      }
    }
  return v;
}

+ (NSArray *) compare: (GSPTrace *)before with: (GSPTrace *)after
                 kind: (GSPComparisonKind)kind
{
  return [self compare: before start: 0 end: 0 with: after start: 0 end: 0 kind: kind];
}

+ (NSArray *) compare: (GSPTrace *)before start: (GSPTime)beforeStart end: (GSPTime)beforeEnd
                 with: (GSPTrace *)after start: (GSPTime)afterStart end: (GSPTime)afterEnd
                 kind: (GSPComparisonKind)kind
{
  NSParameterAssert((!beforeEnd || beforeStart <= beforeEnd) && (!afterEnd || afterStart <= afterEnd));
  if (kind == GSPCompareSignposts)
    {
      GSPSignpostRollupAnalysis *left = [[GSPSignpostRollupAnalysis alloc] initWithTrace: before
        process: before.targetProcess start: beforeStart end: beforeEnd threads: nil exclusive: NO grouping: signpost_grouping];
      GSPSignpostRollupAnalysis *right = [[GSPSignpostRollupAnalysis alloc] initWithTrace: after
        process: after.targetProcess start: afterStart end: afterEnd threads: nil exclusive: NO grouping: signpost_grouping];
      NSMutableDictionary *a = [NSMutableDictionary dictionary], *b = [NSMutableDictionary dictionary];
      for (GSPSignpostRollup *row in left.rows) a[row.identity] = row;
      for (GSPSignpostRollup *row in right.rows) b[row.identity] = row;
      NSMutableSet *keys = [NSMutableSet setWithArray: a.allKeys]; [keys addObjectsFromArray: b.allKeys];
      NSMutableArray *rows = [NSMutableArray array];
      for (NSArray *key in keys)
        {
          GSPSignpostRollup *x = a[key], *y = b[key];
          GSPComparisonRow *row = [GSPComparisonRow new];
          row.name = [key componentsJoinedByString: @" / "];
          row.before = x.p95NS / 1e9; row.after = y.p95NS / 1e9;
          row.beforeCount = x.count; row.afterCount = y.count;
          row.beforeTotal = x.totalNS / 1e9; row.afterTotal = y.totalNS / 1e9;
          if (row.before != row.after || row.beforeCount != row.afterCount || row.beforeTotal != row.afterTotal)
            [rows addObject: row];
        }
      return [rows sortedArrayUsingComparator: ^NSComparisonResult(GSPComparisonRow *x, GSPComparisonRow *y) {
        if (fabs(x.delta) != fabs(y.delta)) return fabs(x.delta) > fabs(y.delta) ? NSOrderedAscending : NSOrderedDescending;
        return [x.name compare: y.name];
      }];
    }
  NSDictionary *a = [self valuesFor: before start: beforeStart end: beforeEnd kind: kind];
  NSDictionary *b = [self valuesFor: after start: afterStart end: afterEnd kind: kind];
  NSMutableSet *names = [NSMutableSet setWithArray: [a allKeys]];
  NSMutableArray *rows = [NSMutableArray array];

  [names addObjectsFromArray: [b allKeys]];
  for (NSString *name in names)
    {
      GSPComparisonRow *r = [GSPComparisonRow new];
      r.name = name;
      r.before = [[a objectForKey: name] doubleValue];
      r.after = [[b objectForKey: name] doubleValue];
      if (r.before != r.after)
        [rows addObject: r];
    }
  [rows sortUsingComparator: ^NSComparisonResult(GSPComparisonRow *x, GSPComparisonRow *y) {
    double dx = fabs(x.delta), dy = fabs(y.delta);
    if (dx != dy)
      return dx > dy ? NSOrderedAscending : NSOrderedDescending;
    return [x.name compare: y.name];
  }];
  return rows;
}

+ (double) medianOf: (NSArray *)values
{
  NSUInteger n = values.count;
  if (n == 0)
    return NAN;
  NSArray *sorted = [values sortedArrayUsingSelector: @selector(compare:)];
  double mid = [sorted[n / 2] doubleValue];
  return n % 2 ? mid : (mid + [sorted[n / 2 - 1] doubleValue]) / 2;
}

+ (double) medianAbsoluteDeviationOf: (NSArray *)values
{
  double m = [self medianOf: values];
  if (isnan(m))
    return NAN;
  NSMutableArray *dev = [NSMutableArray arrayWithCapacity: values.count];
  for (NSNumber *v in values)
    [dev addObject: @(fabs([v doubleValue] - m))];
  return [self medianOf: dev];
}

+ (double) quantumForTrace: (GSPTrace *)trace kind: (GSPComparisonKind)kind
{
  switch (kind)
    {
    case GSPCompareCPU:
    case GSPCompareCPUCallPaths:
      return (trace.targetProcess.sampleIntervalMicroseconds ?: 1000) / 1e6;
    case GSPCompareSignposts:
      return 1e-6;
    default:
      return 1;
    }
}

/* Per-run values for every row name; signposts also keep counts and totals. */
+ (NSDictionary *) runValuesFor: (GSPTrace *)trace kind: (GSPComparisonKind)kind
                         counts: (NSMutableDictionary *)counts totals: (NSMutableDictionary *)totals
{
  if (kind != GSPCompareSignposts)
    return [self valuesFor: trace kind: kind];
  NSMutableDictionary *v = [NSMutableDictionary dictionary];
  GSPSignpostRollupAnalysis *analysis = [[GSPSignpostRollupAnalysis alloc] initWithTrace: trace
    process: trace.targetProcess start: 0 end: 0 threads: nil exclusive: NO grouping: signpost_grouping];
  for (GSPSignpostRollup *row in analysis.rows)
    {
      NSString *name = [row.identity componentsJoinedByString: @" / "];
      v[name] = @(row.p95NS / 1e9);
      counts[name] = @(row.count);
      totals[name] = @(row.totalNS / 1e9);
    }
  return v;
}

static NSArray *
column(NSArray *runs, NSString *name)
{
  NSMutableArray *out = [NSMutableArray arrayWithCapacity: runs.count];
  for (NSDictionary *run in runs)
    [out addObject: run[name] ?: @0];   /* a row missing from a run is zero there */
  return out;
}

/* A CPU row's value is its sample count times the sampling interval, and a
   small row (code hit now and then) varies from run to run about like a
   Poisson count.  With a few runs its MAD is often 0, and the floor of one
   quantum then reads sampling luck as noise 4-8 (rows of 4-8 samples
   between two identical run sets in gnustep-cssbox's Trellis baseline).
   The count-aware floor is about the MAD of such a count, 0.6745 sqrt(n)
   samples.

   It is capped because a large row of deterministic work does not vary like
   a Poisson count: a 540-sample cburn row has a real MAD of 2-10 samples,
   and in the v0.1.14 study's prototype, where the floor also applied to the
   total, an uncapped floor (about 22 samples paired) hid real +3% and +5%
   slowdowns (noise 0.7-1.4, exit 0).  The cap of 3 samples is a judgement,
   not a fitted value.  With it, on a null httpish CPU bench, rows reading
   as a regression (above 2% and noise 3) fell from 4 to 2, and rows at noise
   3 or more from 8 to 6.  The cost is sensitivity on mid-sized rows: a
   consistent +5% on a 100-sample row reads 1.7 instead of 5.  The (total)
   row, which is what a CPU diff gates on, keeps the plain floor. */
const double GSPCountFloorCapSamples = 3.0;

static double
count_floor(double before, double after, double quantum, BOOL paired)
{
  if (!(quantum > 0))
    return 0;
  double nb = fmax(before, 0) / quantum, na = fmax(after, 0) / quantum;
  double samples = 0.6745 * sqrt(paired ? nb + na : fmax(nb, na));
  return fmin(samples, GSPCountFloorCapSamples) * quantum;
}

static BOOL
counts_samples(GSPComparisonKind kind)
{
  return kind == GSPCompareCPU || kind == GSPCompareCPUCallPaths;
}

/* countAware: a function row of a CPU kind.  The (total) row keeps the plain
   floor, so the gate on the total is unchanged; the count floor only stops
   small rows from reading sampling luck as noise. */
static void
fill_run_row(GSPComparisonRow *row, NSArray *before, NSArray *after, double quantum,
             BOOL countAware)
{
  row.beforeValues = before; row.afterValues = after;
  row.before = [GSPComparison medianOf: before];
  row.after = [GSPComparison medianOf: after];
  row.beforeMAD = [GSPComparison medianAbsoluteDeviationOf: before];
  row.afterMAD = [GSPComparison medianAbsoluteDeviationOf: after];
  row.noiseFloor = fmax(quantum, 0.005 * fabs(row.before));
  if (countAware)
    row.noiseFloor = fmax(row.noiseFloor, count_floor(row.before, row.after, quantum, NO));
}

static void
fill_pair_row(GSPComparisonRow *row, NSArray *before, NSArray *after, double quantum,
              BOOL countAware)
{
  NSMutableArray *d = [NSMutableArray arrayWithCapacity: before.count];
  for (NSUInteger i = 0; i < before.count && i < after.count; i++)
    [d addObject: @([after[i] doubleValue] - [before[i] doubleValue])];
  row.beforeValues = before; row.afterValues = after;
  row.pairedDifferences = d;
  double change = [GSPComparison hodgesLehmannOf: d];
  row.before = [GSPComparison medianOf: before];
  row.after = row.before + change;
  row.beforeMAD = [GSPComparison medianAbsoluteDeviationOf: before];
  row.afterMAD = [GSPComparison medianAbsoluteDeviationOf: after];
  /* Spread about the change itself.  About the median instead, two outlying
     pairs pull the change while three pairs near zero keep the MAD tiny:
     differences of -37, +1, -23, +1, +2 ms gave a change of -11 ms with a
     MAD of 1 ms, noise 11, for a row with no real change. */
  row.differenceMAD = [GSPComparison medianAbsoluteDeviationOf: d about: change];
  row.noiseFloor = fmax(quantum, 0.005 * fabs(row.before));
  if (countAware)
    row.noiseFloor = fmax(row.noiseFloor,
                          count_floor(row.before, [GSPComparison medianOf: after], quantum, YES));
}

+ (double) medianAbsoluteDeviationOf: (NSArray *)values about: (double)center
{
  NSMutableArray *dev = [NSMutableArray arrayWithCapacity: values.count];
  for (NSNumber *v in values)
    [dev addObject: @(fabs([v doubleValue] - center))];
  return [self medianOf: dev];
}

+ (GSPComparisonRow *) pairedRowNamed: (NSString *)name before: (NSArray *)before
                                after: (NSArray *)after quantum: (double)quantum
                                 kind: (GSPComparisonKind)kind
{
  GSPComparisonRow *row = [GSPComparisonRow new];
  row.name = name;
  fill_pair_row(row, before, after, quantum, counts_samples(kind));
  return row;
}

+ (GSPComparisonRow *) runSetRowNamed: (NSString *)name before: (NSArray *)before
                                after: (NSArray *)after quantum: (double)quantum
                                 kind: (GSPComparisonKind)kind
{
  GSPComparisonRow *row = [GSPComparisonRow new];
  row.name = name;
  fill_run_row(row, before, after, quantum, counts_samples(kind));
  return row;
}

+ (double) countFloorForBefore: (double)before after: (double)after
                       quantum: (double)quantum paired: (BOOL)paired
{
  return count_floor(before, after, quantum, paired);
}

+ (double) hodgesLehmannOf: (NSArray *)values
{
  NSMutableArray *walsh = [NSMutableArray array];
  for (NSUInteger i = 0; i < values.count; i++)
    for (NSUInteger j = i; j < values.count; j++)
      [walsh addObject: @(([values[i] doubleValue] + [values[j] doubleValue]) / 2)];
  return [self medianOf: walsh];
}

+ (NSArray *) comparePairs: (NSArray *)beforeRuns with: (NSArray *)afterRuns
                      kind: (GSPComparisonKind)kind
{
  NSParameterAssert(beforeRuns.count && beforeRuns.count == afterRuns.count);
  return [self compareRuns: beforeRuns with: afterRuns kind: kind paired: YES];
}

+ (NSArray *) compareRuns: (NSArray *)beforeRuns with: (NSArray *)afterRuns
                     kind: (GSPComparisonKind)kind
{
  return [self compareRuns: beforeRuns with: afterRuns kind: kind paired: NO];
}

+ (NSArray *) compareRuns: (NSArray *)beforeRuns with: (NSArray *)afterRuns
                     kind: (GSPComparisonKind)kind paired: (BOOL)paired
{
  NSParameterAssert(beforeRuns.count && afterRuns.count);
  NSMutableArray *a = [NSMutableArray array], *b = [NSMutableArray array];
  NSMutableArray *ac = [NSMutableArray array], *bc = [NSMutableArray array];
  NSMutableArray *at = [NSMutableArray array], *bt = [NSMutableArray array];
  NSMutableSet *names = [NSMutableSet set];
  for (GSPTrace *t in beforeRuns)
    {
      NSMutableDictionary *c = [NSMutableDictionary dictionary], *tot = [NSMutableDictionary dictionary];
      NSDictionary *v = [self runValuesFor: t kind: kind counts: c totals: tot];
      [a addObject: v]; [ac addObject: c]; [at addObject: tot];
      [names addObjectsFromArray: v.allKeys];
    }
  for (GSPTrace *t in afterRuns)
    {
      NSMutableDictionary *c = [NSMutableDictionary dictionary], *tot = [NSMutableDictionary dictionary];
      NSDictionary *v = [self runValuesFor: t kind: kind counts: c totals: tot];
      [b addObject: v]; [bc addObject: c]; [bt addObject: tot];
      [names addObjectsFromArray: v.allKeys];
    }
  double quantum = [self quantumForTrace: beforeRuns[0] kind: kind];
  NSMutableArray *rows = [NSMutableArray array];
  for (NSString *name in names)
    {
      GSPComparisonRow *row = [GSPComparisonRow new];
      row.name = name;
      if (paired)
        fill_pair_row(row, column(a, name), column(b, name), quantum, counts_samples(kind));
      else
        fill_run_row(row, column(a, name), column(b, name), quantum, counts_samples(kind));
      if (kind == GSPCompareSignposts)
        {
          row.beforeCount = (uint64_t)llround([self medianOf: column(ac, name)]);
          row.afterCount = (uint64_t)llround([self medianOf: column(bc, name)]);
          row.beforeTotal = [self medianOf: column(at, name)];
          row.afterTotal = [self medianOf: column(bt, name)];
        }
      /* Rows compare medians: one run differing does not make a row. */
      if (row.before != row.after
          || row.beforeCount != row.afterCount || row.beforeTotal != row.afterTotal)
        [rows addObject: row];
    }
  [rows sortUsingComparator: ^NSComparisonResult(GSPComparisonRow *x, GSPComparisonRow *y) {
    double dx = fabs(x.delta), dy = fabs(y.delta);
    if (dx != dy)
      return dx > dy ? NSOrderedAscending : NSOrderedDescending;
    return [x.name compare: y.name];
  }];
  return rows;
}

+ (GSPComparisonRow *) totalForPairs: (NSArray *)beforeRuns with: (NSArray *)afterRuns
                                kind: (GSPComparisonKind)kind
{
  NSParameterAssert(beforeRuns.count && beforeRuns.count == afterRuns.count);
  NSMutableArray *a = [NSMutableArray array], *b = [NSMutableArray array];
  GSPComparisonRow *row = nil;
  for (NSUInteger i = 0; i < beforeRuns.count; i++)
    {
      GSPComparisonRow *r = [self totalFor: beforeRuns[i] with: afterRuns[i] kind: kind];
      row = row ?: r;
      [a addObject: @(r.before)]; [b addObject: @(r.after)];
    }
  GSPComparisonRow *total = [GSPComparisonRow new];
  total.name = row.name;
  fill_pair_row(total, a, b, [self quantumForTrace: beforeRuns[0] kind: kind], NO);
  return total;
}

+ (GSPComparisonRow *) totalForRuns: (NSArray *)beforeRuns with: (NSArray *)afterRuns
                               kind: (GSPComparisonKind)kind
{
  NSParameterAssert(beforeRuns.count && afterRuns.count);
  NSMutableArray *a = [NSMutableArray array], *b = [NSMutableArray array];
  NSUInteger n = MAX(beforeRuns.count, afterRuns.count);
  GSPComparisonRow *row = nil;
  for (NSUInteger i = 0; i < n; i++)
    {
      GSPTrace *x = i < beforeRuns.count ? beforeRuns[i] : nil;
      GSPTrace *y = i < afterRuns.count ? afterRuns[i] : nil;
      GSPComparisonRow *r = [self totalFor: x ?: y with: y ?: x kind: kind];
      row = row ?: r;
      if (x) [a addObject: @(r.before)];
      if (y) [b addObject: @(r.after)];
    }
  GSPComparisonRow *total = [GSPComparisonRow new];
  total.name = row.name;
  fill_run_row(total, a, b, [self quantumForTrace: beforeRuns[0] kind: kind], NO);
  return total;
}

+ (BOOL) row: (GSPComparisonRow *)row regressesAbove: (double)percent noiseK: (double)noiseK
{
  return [self row: row regressesAbove: percent absolute: NAN noiseK: noiseK];
}

+ (BOOL) row: (GSPComparisonRow *)row regressesAbove: (double)percent absolute: (double)absolute
      noiseK: (double)noiseK
{
  if (isnan(percent) || !(row.after > row.before))
    return NO;
  if (!isnan(absolute) && !(row.after - row.before > absolute))
    return NO;
  if (row.before != 0 && !(row.percentChange > percent))
    return NO;
  if ([row isRunSetRow] && !(fabs(row.delta) > noiseK * [row spread]))
    return NO;
  return YES;
}

+ (GSPComparisonRow *) totalFor: (GSPTrace *)before with: (GSPTrace *)after
                           kind: (GSPComparisonKind)kind
{
  if (kind == GSPCompareSignposts)
    {
      GSPSignpostRollupAnalysis *a = [[GSPSignpostRollupAnalysis alloc] initWithTrace: before
        process: before.targetProcess start: 0 end: 0 threads: nil exclusive: NO grouping: signpost_grouping];
      GSPSignpostRollupAnalysis *b = [[GSPSignpostRollupAnalysis alloc] initWithTrace: after
        process: after.targetProcess start: 0 end: 0 threads: nil exclusive: NO grouping: signpost_grouping];
      GSPComparisonRow *row = [GSPComparisonRow new];
      row.name = @"All intervals (pooled p95)";
      row.before = a.overallP95NS / 1e9; row.after = b.overallP95NS / 1e9;
      return row;
    }
  GSPComparisonRow *r = [GSPComparisonRow new];
  r.name = @"Total";
  if (kind == GSPCompareCPUCallPaths) kind = GSPCompareCPU;
  for (NSNumber *n in [[self valuesFor: before kind: kind] allValues])
    r.before += [n doubleValue];
  for (NSNumber *n in [[self valuesFor: after kind: kind] allValues])
    r.after += [n doubleValue];
  return r;
}

@end
