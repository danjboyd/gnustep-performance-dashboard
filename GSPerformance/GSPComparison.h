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
@end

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
+ (BOOL) kindFromString: (NSString *)s kind: (GSPComparisonKind *)kind;
+ (BOOL) kindIsTime: (GSPComparisonKind)kind;
@end
