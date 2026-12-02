/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPRunSet.h - repeated recordings of one command (`record --repeat N`).

   A run set is an ordinary trace bundle (run 1) that also holds
   RunSet.plist and runs/<n>.gstrace for runs 2..N:

     name.gstrace/            run 1; readers before v0.1.11 see only this
       Info.plist, events-*.bin
       RunSet.plist           format version, launch, one entry per run
       runs/2.gstrace/ ...

   RunSet.plist keys: RunSetKind, FormatVersion (1), Identifier,
   RecorderVersion, Launch {TargetPath, Arguments, WorkingDirectory,
   EnvironmentAdditions, Template, Instruments, SampleIntervalMicroseconds,
   TimeLimitSeconds}, RequestedRuns, WarmupRuns, KeepGoing, and Runs, an
   array of {Index, Path (relative to the bundle; "." for run 1),
   StartDate, WallSeconds, ExitCode, Capture ("complete"|"incomplete"),
   Interrupted (stopped by Ctrl-C/SIGTERM; never usable)}.

   `gstrace bench` records two run sets interleaved and adds, still format
   version 1 (older readers ignore unknown keys): Bench = {Identifier, Order
   (abba|alternate|random), Seed, Role (before|after), Pairs}, the same
   Identifier in both sets; and per run Sequence (1-based position in the
   combined A/B order) and Pair (1-based block of two that produced it).  */

#import <Foundation/Foundation.h>

@class GSPTrace;

extern NSString * const GSPRunSetKind;   /* org.gnustep.performance-dashboard.run-set */
extern NSString * const GSPRunSetFileName;  /* RunSet.plist */

@interface GSPRunSetRun : NSObject
@property (nonatomic, readonly) NSUInteger index;          /* 1-based */
@property (nonatomic, readonly, copy) NSString *path;      /* absolute bundle path */
@property (nonatomic, readonly, strong) NSDate *startDate;
@property (nonatomic, readonly) double wallSeconds;
@property (nonatomic, readonly) int exitCode;
@property (nonatomic, readonly) BOOL captureComplete;
/* gstrace bench only (0 otherwise): position in the combined order, and
   the pair (block of two) this run belongs to. */
@property (nonatomic, readonly) NSUInteger sequence, pair;
/* Usable means: exit 0, capture complete, not interrupted, the bundle
   exists and its Info.plist matches the set's launch.  Otherwise `problem` says why. */
@property (nonatomic, readonly) BOOL usable;
@property (nonatomic, readonly, copy) NSString *problem;
@end

@interface GSPRunSet : NSObject
/* YES when path is a bundle with a RunSet.plist (any format version). */
+ (BOOL) isRunSetAtPath: (NSString *)path;
+ (instancetype) runSetWithPath: (NSString *)path error: (NSError **)error;

@property (nonatomic, readonly, copy) NSString *path;
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly, copy) NSDictionary *launch;
@property (nonatomic, readonly) NSUInteger requestedRuns, warmupRuns;
@property (nonatomic, readonly, copy) NSArray *runs;         /* GSPRunSetRun, by index */
@property (nonatomic, readonly, copy) NSArray *usableRuns;
/* The Bench dictionary of an interleaved set (nil for record --repeat). */
@property (nonatomic, readonly, copy) NSDictionary *bench;

/* Loaded on first use and kept. */
- (GSPTrace *) traceForRun: (GSPRunSetRun *)run error: (NSError **)error;
/* Every usable run's trace, in run order; nil (with error) if one fails to load. */
- (NSArray *) usableTraces: (NSError **)error;

/* Writes RunSet.plist into an existing run-1 bundle (atomically; called
   again after every run so an interrupted set stays readable).  `runs`
   holds the per-run dictionaries described above. */
+ (BOOL) writeRunSetAtPath: (NSString *)path identifier: (NSString *)identifier
                    launch: (NSDictionary *)launch requested: (NSUInteger)requested
                    warmup: (NSUInteger)warmup keepGoing: (BOOL)keepGoing
                      runs: (NSArray *)runs error: (NSError **)error;
/* The same, with a Bench dictionary (nil: none). */
+ (BOOL) writeRunSetAtPath: (NSString *)path identifier: (NSString *)identifier
                    launch: (NSDictionary *)launch requested: (NSUInteger)requested
                    warmup: (NSUInteger)warmup keepGoing: (BOOL)keepGoing
                      runs: (NSArray *)runs bench: (NSDictionary *)bench error: (NSError **)error;
/* The bundle path a run is recorded to (run 1 is the set itself). */
+ (NSString *) pathForRun: (NSUInteger)index inRunSet: (NSString *)path;
@end
