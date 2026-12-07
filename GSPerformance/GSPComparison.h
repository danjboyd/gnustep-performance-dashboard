/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPComparison.h - comparing two traces (before/after a change).  */

#import <Foundation/Foundation.h>
#import "GSPTrace.h"

@class GSPTrace;

@interface GSPComparisonRow : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint64_t beforeCount, afterCount; /* signpost intervals */
@property (nonatomic) double beforeTotal, afterTotal; /* signpost total seconds */
@property (nonatomic) double before;
@property (nonatomic) double after;
@property (nonatomic, readonly) double delta;          /* after - before */
@property (nonatomic, readonly) double percentChange;  /* NAN when before == 0 */
/* Run-set rows only (nil for plain bundles): one value per usable run, in run
   order; before/after then hold the medians.  The spread is the raw median
   absolute deviation, not scaled to sigma: 3 x raw MAD is about 2 sigma for
   normally distributed noise. */
@property (nonatomic, copy) NSArray *beforeValues, *afterValues;
@property (nonatomic) double beforeMAD, afterMAD;
/* Smallest spread the noise test trusts: max(one sampling quantum for the
   kind, 0.5% of the before median).  Identical runs have MAD 0, and without
   this floor any one-quantum change would look infinitely significant. */
@property (nonatomic) double noiseFloor;
/* Paired rows (gstrace bench): after[i] - before[i] per pair.  before is
   then the median of the before values, after = before + the Hodges-Lehmann
   estimate of the differences (the median of all pairwise averages, which
   cancels the alternating +-drift of abba blocks), and the spread is the raw
   MAD of the differences about that estimate (the centre the change is
   measured from) instead of the two sides' MADs. */
@property (nonatomic, copy) NSArray *pairedDifferences;
@property (nonatomic) double differenceMAD;
@property (nonatomic, readonly) BOOL isPaired;
@property (nonatomic, readonly) double spread;  /* max(beforeMAD, afterMAD, noiseFloor); paired: max(differenceMAD, noiseFloor) */
@property (nonatomic, readonly) double noise;   /* |delta| / spread; NAN for plain bundles */
@property (nonatomic, readonly) BOOL isRunSetRow;
@end

/* The count-aware floor's cap, in samples (see countFloorForBefore:...). */
extern const double GSPCountFloorCapSamples;

typedef NS_ENUM(NSInteger, GSPComparisonKind)
{
  GSPCompareCPU,          /* self CPU seconds per function */
  GSPCompareAllocations,  /* total bytes per allocation category */
  GSPCompareLeaks,        /* leaked bytes per category (latest check) */
  GSPCompareSignposts,    /* p95 interval duration per subsystem/category/name */
  GSPCompareFiles,        /* bytes read + written per file */
  GSPCompareNetwork,      /* bytes sent + received per peer */
  GSPCompareCPUCallPaths  /* inclusive CPU seconds per full call path */
};

@interface GSPComparison : NSObject
/* Rows sorted by absolute delta, largest first.  Values are seconds or
   bytes depending on the kind. */
+ (NSArray *) compare: (GSPTrace *)before with: (GSPTrace *)after
                 kind: (GSPComparisonKind)kind;
/* Independent absolute ranges in each trace; (0, 0) means whole trace.
   Signpost durations are clipped to each selected range and include truncated open intervals.
   Leaks use the last snapshot at or before the range end. */
+ (NSArray *) compare: (GSPTrace *)before start: (GSPTime)beforeStart end: (GSPTime)beforeEnd
                 with: (GSPTrace *)after start: (GSPTime)afterStart end: (GSPTime)afterEnd
                 kind: (GSPComparisonKind)kind;
/* Whole-trace totals; signposts return pooled interval p95 (not a sum of p95s). */
+ (GSPComparisonRow *) totalFor: (GSPTrace *)before with: (GSPTrace *)after
                           kind: (GSPComparisonKind)kind;
/* Run sets: arrays of GSPTrace, one per usable run (a plain bundle is an
   array of one).  Rows carry per-run values, medians and MADs; sorted like
   the plain comparison, by absolute change in the medians. */
+ (NSArray *) compareRuns: (NSArray *)beforeRuns with: (NSArray *)afterRuns
                     kind: (GSPComparisonKind)kind;
+ (GSPComparisonRow *) totalForRuns: (NSArray *)beforeRuns with: (NSArray *)afterRuns
                               kind: (GSPComparisonKind)kind;
/* One sampling quantum in the kind's unit: the sample interval for CPU time,
   1 us for signpost durations, 1 byte otherwise. */
+ (double) quantumForTrace: (GSPTrace *)trace kind: (GSPComparisonKind)kind;
+ (double) medianOf: (NSArray *)values;
/* Median of the n(n+1)/2 Walsh averages (x_i + x_j) / 2, i <= j. */
+ (double) hodgesLehmannOf: (NSArray *)values;
/* gstrace bench: beforeRuns[i] and afterRuns[i] form pair i (same count). */
+ (NSArray *) comparePairs: (NSArray *)beforeRuns with: (NSArray *)afterRuns
                      kind: (GSPComparisonKind)kind;
+ (GSPComparisonRow *) totalForPairs: (NSArray *)beforeRuns with: (NSArray *)afterRuns
                                kind: (GSPComparisonKind)kind;
+ (double) medianAbsoluteDeviationOf: (NSArray *)values;
/* The median of |value - center|. */
+ (double) medianAbsoluteDeviationOf: (NSArray *)values about: (double)center;
/* One function row built from per-run values, as comparePairs (paired) and
   compareRuns (run sets) build each row; quantum as from
   quantumForTrace:kind:.  CPU function rows get the count-aware floor; the
   (total) row does not. */
+ (GSPComparisonRow *) pairedRowNamed: (NSString *)name before: (NSArray *)before
                                after: (NSArray *)after quantum: (double)quantum
                                 kind: (GSPComparisonKind)kind;
+ (GSPComparisonRow *) runSetRowNamed: (NSString *)name before: (NSArray *)before
                                after: (NSArray *)after quantum: (double)quantum
                                 kind: (GSPComparisonKind)kind;
/* The sampling floor of a CPU row whose before and after medians are given
   in seconds of quantum-second samples: about the MAD of a Poisson count,
   0.6745 sqrt(n) samples (n = the larger side, or both sides' sum for a
   paired difference), at most GSPCountFloorCapSamples samples. */
+ (double) countFloorForBefore: (double)before after: (double)after
                       quantum: (double)quantum paired: (BOOL)paired;
/* The regression gate.  A row regresses when it grew by more than percent
   (a row new in after counts as over); for run-set rows it must also be
   outside noise: |delta| > noiseK x spread.  Plain rows ignore noiseK. */
+ (BOOL) row: (GSPComparisonRow *)row regressesAbove: (double)percent noiseK: (double)noiseK;
/* The same, also requiring the change (after - before, in the row's unit:
   seconds or bytes) to exceed `absolute`; NAN disables that floor.  All
   gates must pass: percent, absolute floor, and (run sets) the noise test. */
+ (BOOL) row: (GSPComparisonRow *)row regressesAbove: (double)percent absolute: (double)absolute
      noiseK: (double)noiseK;
+ (BOOL) kindFromString: (NSString *)s kind: (GSPComparisonKind *)kind;
/* Row keys for GSPCompareSignposts: nil or "name" (default), "message", or
   "message-prefix:<sep>", as for GSPSignpostRollupAnalysis. */
+ (void) setSignpostGrouping: (NSString *)grouping;
+ (NSString *) signpostGrouping;
+ (BOOL) kindIsTime: (GSPComparisonKind)kind;
/* CPU and call-path rows fold locator names, "~export+0xN" (an unexported
   function the symbolicator located from the nearest export), to
   "~export": one row per export on each side, holding every unnamed
   function located from it.  On by default; gstrace diff --keep-locators turns
   it off.  foldedLocatorName: returns other names unchanged. */
+ (void) setFoldsLocators: (BOOL)fold;
+ (BOOL) foldsLocators;
+ (NSString *) foldedLocatorName: (NSString *)name;
/* One value of a row in its kind's unit (a duration for time kinds, bytes
   otherwise), with a leading "-" when it is below zero: a paired After or a
   change can be negative.  Zero, and values that round to zero, print
   unsigned. */
+ (NSString *) formatValue: (double)value kind: (GSPComparisonKind)kind;
@end
