/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPAnalysis.h - Hangs, Allocations, Leaks, Points of Interest.  */

#import <Foundation/Foundation.h>
#import "GSPTrace.h"

@class GSPCallTree;
@class GSPHangBreakdown;

/* ------------------------------------------------------------------ */
/* Hangs                                                               */

typedef NS_ENUM(NSInteger, GSPHangSeverity)
{
  GSPHangMicrohang = 0,    /* 250 ms - 500 ms: brief unresponsiveness */
  GSPHangHang = 1,         /* 500 ms - 2 s */
  GSPHangSevere = 2        /* >= 2 s */
};

@interface GSPHang : NSObject
@property (nonatomic) GSPTime startTime;
@property (nonatomic) GSPTime endTime;
@property (nonatomic) GSPHangSeverity severity;
@property (nonatomic) NSUInteger sampleCount;
@property (nonatomic) uint32_t representativeStack;  /* most frequent stack */
@property (nonatomic, readonly) double duration;      /* seconds */
@property (nonatomic, readonly) NSString *severityName;
@end

@interface GSPHangAnalysis : NSObject
- (instancetype) initWithProcess: (GSPProcess *)process thresholdSeconds: (double)threshold;
@property (nonatomic, readonly) NSArray *hangs;          /* GSPHang */
/* NO when no main-thread wall samples show a run loop waiting for events
   (command-line tools, or wall sampling was off): hangs are not
   meaningful then.  */
@property (nonatomic, readonly) BOOL runLoopDetected;
@property (nonatomic, readonly) BOOL hasWallSamples;
/* Main-thread busy fraction (0..1) per bucket, for the track graph. */
- (void) busyFraction: (double *)out buckets: (NSUInteger)n
                start: (GSPTime)start end: (GSPTime)end;
- (BOOL) isIdleStack: (uint32_t)stack;
/* Evidence only: wall sample counts by stack, estimated main-thread CPU
   seconds, and indices of main-thread I/O overlapping the interval.
   cpuRecorded and ioRecorded are NO when the recording has no CPU samples
   or no I/O events at all, so a zero there means "not recorded".
   Wall samples are not scheduler states or proof of lock ownership. */
- (NSDictionary *) evidenceForHang: (GSPHang *)hang;
- (GSPCallTree *) wallTreeForHang: (GSPHang *)hang options: (NSUInteger)options;
/* The hang's own main-thread wall samples, from its start to before its
   end, leaving out samples waiting in the run loop: the hang's sampleCount
   samples, weighted 1 each.  With GSPCallTreeTopFunctions the root's
   children are functions, self weight where a sample's leaf is the
   function and total weight where it is anywhere in the stack, so each
   function's share of the hang is its weight over the tree's total.  */
- (GSPCallTree *) busyTreeForHang: (GSPHang *)hang options: (NSUInteger)options;
/* Where a hang's time went, from busyTreeForHang: with
   GSPCallTreeTopFunctions: one computation for every place that shows it
   (gstrace report hangs, the exports and the Hangs view).  */
- (GSPHangBreakdown *) breakdownForHang: (GSPHang *)hang inTrace: (GSPTrace *)trace;
@end

/* How many functions each ranking shows by default: gstrace report hangs
   (without --limit), the JSON export and the Hangs view.  */
extern const NSUInteger GSPHangBreakdownTopCount;

@interface GSPHangBreakdown : NSObject
/* The hang's busy main-thread samples.  0 means the breakdown was not
   recorded (no such samples), never that every function had 0%.  */
@property (nonatomic, readonly) uint64_t sampleCount;
@property (nonatomic, readonly) GSPCallTree *tree;
/* GSPCallTreeNode functions by self weight (then total, then name).  */
@property (nonatomic, readonly) NSArray *bySelf;
/* By total weight (then name), leaving out the callers that every sample
   passes through (main, the run loop): they say nothing about this hang.  */
@property (nonatomic, readonly) NSArray *byTotal;
@property (nonatomic, readonly) NSUInteger commonCallerCount;
/* Those callers, by name.  */
@property (nonatomic, readonly) NSArray *commonCallers;
/* The main thread, and the hang's samples as a call-tree range in seconds
   from the trace start: from its first sample to half a sample period
   before its end, so the run-loop wait that ended it stays out.  The
   values gstrace report calltree --kind wall --thread --range takes.  */
@property (nonatomic, readonly) uint32_t thread;
@property (nonatomic, readonly) double rangeFrom;
@property (nonatomic, readonly) double rangeTo;
/* A node's self or total weight as a share (0..1) of the hang's samples.  */
- (double) shareOfWeight: (uint64_t)weight;
@end

/* ------------------------------------------------------------------ */
/* Allocations                                                         */

typedef struct GSPAllocationRecord
{
  GSPTime allocTime;
  GSPTime freeTime;      /* 0 = still alive at end of recording */
  uint64_t address;
  uint64_t size;
  uint32_t stack;
  uint32_t category;     /* index into categoryNames */
  uint32_t tid;
  uint32_t reserved;
} GSPAllocationRecord;

@interface GSPAllocationCategory : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint32_t index;
@property (nonatomic) BOOL isObject;           /* tagged Objective-C instance */
@property (nonatomic) uint64_t persistentCount, persistentBytes;
@property (nonatomic) uint64_t transientCount, transientBytes;
@property (nonatomic) uint64_t totalCount, totalBytes;
@end

@interface GSPAllocationAnalysis : NSObject

- (instancetype) initWithProcess: (GSPProcess *)process;

@property (nonatomic, readonly) const GSPAllocationRecord *records;
@property (nonatomic, readonly) NSUInteger recordCount;
@property (nonatomic, readonly) NSArray *categoryNames;   /* NSString */
@property (nonatomic, readonly) uint64_t peakLiveBytes;

/* Allocations created in [start, end]; persistent = still alive at end.
   end == 0 means the end of the recording.  First element is the
   "All Heap Allocations" summary.  Sorted by persistent bytes. */
- (NSArray *) categoriesFrom: (GSPTime)start to: (GSPTime)end;

/* Indices into `records` for one category (UINT32_MAX = all), created in
   the range; persistentOnly keeps those alive at `end`. */
- (NSIndexSet *) recordsInCategory: (uint32_t)category from: (GSPTime)start
                                to: (GSPTime)end persistentOnly: (BOOL)persistent;

- (GSPCallTree *) callTreeFrom: (GSPTime)start to: (GSPTime)end
                persistentOnly: (BOOL)persistent options: (NSUInteger)options;

/* Generation window is [start, end], independently observed at checkpoint.
   Zero checkpoint means the end of the recording. checkpoint must be >= end.
   For adjacent generations use previous end + 1 as the next start. */
- (NSArray *) categoriesFrom: (GSPTime)start to: (GSPTime)end
                survivingAt: (GSPTime)checkpoint;
- (NSIndexSet *) recordsInCategory: (uint32_t)category from: (GSPTime)start
                                to: (GSPTime)end survivingAt: (GSPTime)checkpoint
                    persistentOnly: (BOOL)persistent;
- (GSPCallTree *) callTreeFrom: (GSPTime)start to: (GSPTime)end
                 survivingAt: (GSPTime)checkpoint persistentOnly: (BOOL)persistent
                     options: (NSUInteger)options;

/* Live heap bytes at the end of each bucket. */
- (void) liveBytes: (double *)out buckets: (NSUInteger)n
             start: (GSPTime)start end: (GSPTime)end;

+ (NSString *) mallocCategoryNameForSize: (uint64_t)size;
+ (NSString *) formatBytes: (uint64_t)bytes;

@end

/* ------------------------------------------------------------------ */
/* Allocation growth                                                   */

/* One call site's share of the live heap's change between two moments:
   blocks it allocated after `from` that are still alive at `to` (kept),
   less blocks it allocated at or before `from` that were freed by `to`
   (released).  The call site is the responsible frame: the first frame
   outside system libraries, or the leaf when every frame is a system one. */
@interface GSPGrowthSite : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint32_t stack;   /* the stack of its largest kept block */
@property (nonatomic) uint64_t keptBytes, keptCount, releasedBytes, releasedCount;
@property (nonatomic, readonly) int64_t netBytes, netCount;
@end

/* Net live-heap growth per call site between two moments, and per cycle
   when the moments are the ends of a repeated signpost interval (a request,
   a frame, a job).  The window runs from the end of one interval to the end
   of a later one; each interval that ends after the first, up to and
   including the last, is one cycle. */
@interface GSPGrowthAnalysis : NSObject
- (instancetype) initWithAllocations: (GSPAllocationAnalysis *)allocations
                             process: (GSPProcess *)process
                                from: (GSPTime)from to: (GSPTime)to
                              cycles: (NSUInteger)cycles;
/* The sorted end times of the process's closed intervals named `name`
   (with `message` as their begin or end message, when given).  */
+ (NSArray *) cycleEndsInProcess: (GSPProcess *)process name: (NSString *)name
                         message: (NSString *)message;
/* The interval names that occur at least twice, closed, most frequent first. */
+ (NSArray *) cycleNamesInProcess: (GSPProcess *)process;
/* Growth kept by the work inside the intervals.  The window is the one
   -cycleEndsInProcess: gives --cycle: from the end of interval skip+1 to
   the end of the last.  A measured interval is a closed one named `name`
   (with `message`, when given) that begins at or after the window start.
   The window is (from, to], as in --cycle: a block allocated exactly at
   the window start belongs to the baseline, even if an interval begins
   there.  Inside it, a block counts when it was allocated on a measured
   interval's begin thread with begin <= allocTime < end, and is still
   live at the window end, or with keptAtIntervalEnd, at the end of its own
   interval: the latest-begun one still open at the allocation, when
   intervals overlap.  keepingIntervals counts each interval once.  Blocks that the
   intervals' work allocates on other threads count as outside.  Frees of
   blocks allocated before the window are not the intervals' growth; they
   go in releasedBytes, so keptBytes + outsideBytes - releasedBytes equals
   the --cycle net (window-end mode).  `cycles` is the number of measured
   intervals; it is 0 when there are fewer than skip + 2 closed intervals. */
- (instancetype) initWithAllocations: (GSPAllocationAnalysis *)allocations
                             process: (GSPProcess *)process
                      withinInterval: (NSString *)name message: (NSString *)message
                                skip: (NSUInteger)skip
                   keptAtIntervalEnd: (BOOL)keptAtIntervalEnd;
/* --within only: the bytes kept in the window outside the measured
   intervals (other threads included), how many intervals kept anything,
   and how many ended in the window's last second or are its last two,
   whichever is more: they may be over-counted, since a block they hand off
   may not have been freed yet.  cycleNetBytes is the --cycle net.  */
@property (nonatomic, readonly) uint64_t outsideBytes;
@property (nonatomic, readonly) NSUInteger keepingIntervals, tailIntervals;
@property (nonatomic, readonly) int64_t cycleNetBytes;
@property (nonatomic, readonly) GSPTime from, to;
@property (nonatomic, readonly) NSUInteger cycles;
@property (nonatomic, readonly) NSArray *sites;   /* netBytes descending */
@property (nonatomic, readonly) int64_t netBytes, netCount;
@property (nonatomic, readonly) uint64_t keptBytes, releasedBytes;
@end

/* "+240.00 KiB" or "-1.50 MiB" */
NSString *GSPFormatSignedBytes(int64_t bytes);

/* ------------------------------------------------------------------ */
/* Leaks                                                               */

/* A leak in a GNUstep library that has been reported upstream: not the
   recorded program's fault.  Recognised by a function in the leak's
   allocation stack.  */
@interface GSPKnownLeak : NSObject
@property (nonatomic, readonly, copy) NSString *identifier;  /* "libs-gui#1010" */
@property (nonatomic, readonly, copy) NSString *summary;
@property (nonatomic, readonly, copy) NSString *URL;
@property (nonatomic, readonly, copy) NSArray *functions;    /* any one of them */
+ (NSArray *) allKnownLeaks;
@end

@interface GSPLeakGroup : NSObject
@property (nonatomic, copy) NSString *name;   /* class or "Malloc N Bytes" */
@property (nonatomic) uint64_t count;
@property (nonatomic) uint64_t bytes;
@property (nonatomic, strong) NSMutableArray *leaks;
@property (nonatomic, strong) GSPKnownLeak *knownLeak;  /* nil unless all are known */
@end

@interface GSPLeakAnalysis : NSObject
- (instancetype) initWithProcess: (GSPProcess *)process;
@property (nonatomic, readonly) GSPLeakSnapshot *latestSnapshot;
/* Leave known GNUstep leaks out of the groups and the call tree.  */
@property (nonatomic) BOOL hidesKnownLeaks;
/* Groups for a snapshot (nil = latest), sorted by bytes.  Known leaks are
   grouped apart from the program's own leaks of the same class.  */
- (NSArray *) groupsForSnapshot: (GSPLeakSnapshot *)snapshot;
/* Leaks in `snapshot` that were not leaked in the previous snapshot. */
- (NSArray *) newLeaksInSnapshot: (GSPLeakSnapshot *)snapshot;
- (GSPCallTree *) callTreeForSnapshot: (GSPLeakSnapshot *)snapshot options: (NSUInteger)options;
/* The known GNUstep leak `leak` is, or nil.  */
- (GSPKnownLeak *) knownLeakForLeak: (GSPLeak *)leak;
/* How many leaks in `snapshot` (nil = latest) are known GNUstep leaks.  */
- (NSUInteger) knownLeakCountInSnapshot: (GSPLeakSnapshot *)snapshot;
@end

/* ------------------------------------------------------------------ */
/* Points of Interest / signposts                                      */

@interface GSPSignpostSummary : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *subsystem;
@property (nonatomic, copy) NSString *category;
@property (nonatomic) NSUInteger count;
@property (nonatomic) double totalDuration, minDuration, maxDuration;
@property (nonatomic, readonly) double averageDuration;
@property (nonatomic) BOOL isEvent;
@end

/* Durations stay in integer ns; p50/p95 use nearest-rank percentiles.
   CPU values are weighted sampled ms, not scheduled elapsed time. */
@interface GSPSignpostRollup : NSObject
@property (nonatomic, copy) NSString *subsystem, *category, *name;
/* With message grouping: the interval's message (or its prefix); nil when
   rows are grouped by name only.  Part of identity when set. */
@property (nonatomic, copy) NSString *group;
@property (nonatomic) uint64_t count, totalNS, minNS, maxNS, p50NS, p95NS;
@property (nonatomic, readonly) double meanNS;
@property (nonatomic) uint64_t clippedCount, truncatedCount, unmatchedEndCount;
@property (nonatomic) double cpuAllMilliseconds, cpuOwnMilliseconds;
@property (nonatomic) uint64_t allocationCount, allocationBytes;
@property (nonatomic, copy) NSDictionary *eventCounts;
@property (nonatomic, readonly) NSArray *identity;
@end

/* How rollup rows are keyed, after subsystem, category and name:
     nil or "name"               name only (the default)
     "message"                   also the interval's begin message (end
                                 message when the begin has none)
     "message-prefix:<sep>"      also the message up to the first <sep>
                                 after its first character ("/db/users/3"
                                 with "/" is "/db"; the whole message when
                                 there is no <sep>)
   An interval without a message is grouped as "(no message)". */
/* What a blocked thread was waiting for, from a blocked observation: the
   interposed wait's kind when its stack was walked (FULL), else the syscall
   at the leaf (PARTIAL).  One of GSPWaitCategories(): "lock" (mutexes,
   and futex waits seen without a stack, which may also be conditions),
   "condition wait" (condition variables and semaphores: waiting for a
   signal, which may be idle or starved), "socket/poll" (recv, connect, poll,
   select, epoll), "idle accept" (accept/accept4: a server thread waiting
   for its next connection, not serving one), "sleep" (nanosleep), or
   "other", which includes read/write on any file descriptor and anything
   unknown; never a guess. */
NSArray *GSPWaitCategories(void);
NSString *GSPWaitCategory(uint32_t waitKind, int32_t syscallNumber, NSString *machine);
/* Blocked time in nanoseconds per thread and wait category: tid (NSNumber)
   -> category -> NSNumber, from the process's blocked samples. */
NSDictionary *GSPBlockedTimeByWait(GSPTrace *trace, GSPProcess *process);

BOOL GSPSignpostGroupingIsValid(NSString *grouping);
NSString *GSPSignpostGroupForMessage(NSString *grouping, NSString *message);

@interface GSPSignpostRollupAnalysis : NSObject
- (instancetype) initWithTrace: (GSPTrace *)trace process: (GSPProcess *)process
                         start: (GSPTime)start end: (GSPTime)end
                       threads: (NSSet *)threads exclusive: (BOOL)exclusive;
- (instancetype) initWithTrace: (GSPTrace *)trace process: (GSPProcess *)process
                         start: (GSPTime)start end: (GSPTime)end
                       threads: (NSSet *)threads exclusive: (BOOL)exclusive
                      grouping: (NSString *)grouping;
@property (nonatomic, readonly) NSString *grouping;   /* nil = by name */
@property (nonatomic, readonly) NSArray *rows; /* default total descending */
@property (nonatomic, readonly) BOOL allocationsRecorded, cpuRecorded;
@property (nonatomic, readonly) uint64_t clippedCount, truncatedCount, unmatchedEndCount;
@property (nonatomic, readonly) uint64_t overallP95NS;
- (NSArray *) rowsSortedBy: (NSString *)sort; /* total, count, p95, max */
@end

@interface GSPSignpostAnalysis : NSObject
+ (NSArray *) summariesForSignposts: (NSArray *)signposts;  /* GSPSignpostSummary */
+ (NSArray *) signposts: (NSArray *)signposts from: (GSPTime)start to: (GSPTime)end;
+ (BOOL) isPointOfInterest: (GSPSignpost *)signpost;
@end

/* ------------------------------------------------------------------ */
/* File Activity and Network                                           */

@interface GSPIOSummary : NSObject
@property (nonatomic, copy) NSString *name;        /* path, peer, or "fd N" */
@property (nonatomic) BOOL isNetwork;
@property (nonatomic) uint64_t opens;              /* open/connect/accept */
@property (nonatomic) uint64_t reads, bytesRead;   /* read or recv */
@property (nonatomic) uint64_t writes, bytesWritten; /* write or send */
@property (nonatomic) uint64_t syncs;
@property (nonatomic) uint64_t errors;
@property (nonatomic) uint64_t totalDuration;      /* ns */
@end

@interface GSPIOAnalysis : NSObject
- (instancetype) initWithProcess: (GSPProcess *)process;
/* For each event (same order as process.ioEvents): the resolved name. */
- (NSString *) nameOfEvent: (NSUInteger)index;
- (BOOL) isNetworkEvent: (NSUInteger)index;
/* Summaries per file (network NO) or per peer (YES), sorted by total
   duration, for events starting in [start, end] (0, 0 = all). */
- (NSArray *) summariesForNetwork: (BOOL)network from: (GSPTime)start to: (GSPTime)end;
- (NSIndexSet *) eventsForNetwork: (BOOL)network from: (GSPTime)start to: (GSPTime)end;
/* Bytes read/received and written/sent per bucket. */
- (void) bytesForNetwork: (BOOL)network read: (double *)rd written: (double *)wr
                 buckets: (NSUInteger)n start: (GSPTime)start end: (GSPTime)end;
/* Call tree weighted by time spent in the calls (ns). */
- (GSPCallTree *) callTreeForNetwork: (BOOL)network from: (GSPTime)start
                                  to: (GSPTime)end options: (NSUInteger)options;
@property (nonatomic, readonly) BOOL hasFileEvents;
@property (nonatomic, readonly) BOOL hasNetworkEvents;
+ (NSString *) operationName: (uint16_t)op;
@end

/* ------------------------------------------------------------------ */
/* Zombies                                                             */

@interface GSPHistoryEvent : NSObject
@property (nonatomic) GSPTime time;
@property (nonatomic, copy) NSString *kind;   /* Malloc, Retain, Release, Autorelease, Free, Zombie */
@property (nonatomic) uint32_t stack;
@end

/* Malloc/retain/release/free history of the object a zombie event names,
   up to and including the zombie message, oldest first. */
NSArray *GSPZombieHistory(GSPProcess *process, GSPZombieEvent *zombie);

/* Formatting helpers shared by the CLI and the app. */
NSString *GSPFormatDuration(double seconds);

/* A CPU call tree's summary: its CPU time and how many samples it holds.
   A timer signal that arrives late carries the ticks it missed as extra
   weight, so a busy thread's samples can weigh several ticks each; when
   weightTicks exceeds samples the summary says how many ticks were missed,
   so that "485 ms in 131 samples" at 1 ms per tick does not read as a
   contradiction.  */
NSString *GSPFormatCPUSampleSummary(double cpuSeconds, uint64_t weightTicks,
                                    uint64_t samples);

/* GNUstep base display-method measurements, not isolated drawRect timing.
   Only complete intervals fully inside [start,end) are summarized. Latencies
   pair each main-thread event with its next pass starting after event handling.
   Dictionary rows contain exact nanoseconds and requested rectangle area. */
/* Zero end selects the whole process. Only complete intervals fully in
   [start,end) contribute; diagnostics describe the whole process. Arrays
   contain dictionaries with raw ns, call counts and requested rect area. */
@interface GSPDisplayAnalysis : NSObject
@property (nonatomic, readonly) NSArray *latencies;
@property (nonatomic, readonly) NSArray *passes;
@property (nonatomic, readonly) NSArray *viewClasses;
@property (nonatomic, readonly) NSDictionary *latencyStatistics;
@property (nonatomic, readonly) NSDictionary *unattributedStatistics;
@property (nonatomic, readonly) NSUInteger eventsWithoutPaint;
@property (nonatomic, readonly) NSUInteger incompleteIntervals;
@property (nonatomic, readonly) NSUInteger overrideCount;
@property (nonatomic, readonly) NSString *hookStatus;
/* A pass's "invalidations" are those on its thread since the previous pass
   on that thread ended (or the range start), through its own end: views are
   invalidated during layout between passes, and the next pass redraws them.
   Invalidations after a thread's last pass, or on a thread with no pass,
   are counted here instead.  */
@property (nonatomic, readonly) NSUInteger invalidationsWithoutPass;
/* Whether the process recorded any main-thread event handling (sendEvent:)
   at all; without it, every main-thread pass is unattributed by design. */
@property (nonatomic, readonly) BOOL eventHookObserved;
- (instancetype) initWithProcess: (GSPProcess *)process from: (GSPTime)start
                             to: (GSPTime)end threads: (NSSet *)threads;
@end
