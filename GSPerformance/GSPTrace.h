/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPTrace.h - reading Performance Dashboard trace bundles.  */

#import <Foundation/Foundation.h>

@class GSPSymbolicator;
@class GSPStackTable;

/* Times are CLOCK_MONOTONIC nanoseconds, as recorded.  Use
   -[GSPTrace relativeTime:] for display. */
typedef uint64_t GSPTime;

typedef struct GSPSample
{
  GSPTime time;
  uint32_t tid;
  uint32_t stack;    /* index into the process stack table */
  uint16_t kind;     /* GSP_SAMPLE_* */
  uint16_t weight;   /* >= 1 */
  uint32_t reserved; /* legacy record flags, or blocked metadata index + 1 */
} GSPSample;
_Static_assert(sizeof(GSPSample) == 24, "Keep legacy/CPU samples compact");

typedef struct GSPSampleMetadata
{
  uint64_t durationNS; /* exact elapsed weight for blocked samples only */
  uint32_t flags;
  uint32_t waitKind;
  int32_t syscallNumber; /* partial attribution only; never argument values */
} GSPSampleMetadata;

/* A batch of actual proc-state observations. No interpolation across gaps. */
typedef struct GSPThreadStateEvent
{
  GSPTime time, firstTime;
  uint32_t tid, polls;
  uint32_t state; /* proc character, '?' unavailable, 'X' exited */
} GSPThreadStateEvent;

/* 32 bytes: a large trace has tens of millions of these.  A realloc's
   source address is not stored here (few events have one): isRealloc
   marks the event, and -reallocSourceOfAllocationEvent: or the
   reallocSources table gives its address.  */
typedef struct GSPAllocationEvent
{
  GSPTime time;
  uint64_t address;
  uint64_t size;
  uint32_t stack : 30;  /* stack table index, 0 = none */
  uint32_t isFree : 1;
  uint32_t isRealloc : 1;
  uint32_t tid;
} GSPAllocationEvent;

/* The source address of a realloc, for the allocation event at
   eventIndex.  A process's table is sorted by eventIndex.  */
typedef struct GSPReallocSource
{
  GSPTime time;
  uint64_t eventIndex;
  uint64_t oldAddress;
} GSPReallocSource;

typedef struct GSPTagEvent
{
  GSPTime time;
  uint64_t address;
  uint32_t className;   /* process string id */
  uint32_t reserved;
} GSPTagEvent;

typedef struct GSPRefCountEvent
{
  GSPTime time;
  uint64_t address;
  uint32_t stack;
  uint32_t tid;
  int32_t kind;         /* GSP_RC_* */
  int32_t refcount;
} GSPRefCountEvent;

typedef struct GSPIOEvent
{
  GSPTime time;          /* start */
  uint64_t duration;     /* ns */
  int64_t result;        /* bytes, new fd, 0, or -errno */
  int32_t fd;
  uint32_t name;         /* process string id (path or peer), 0 if none */
  uint32_t stack;
  uint32_t tid;
  uint16_t op;           /* GSP_IO_* */
  uint16_t reserved;
  uint32_t flags;
} GSPIOEvent;

@interface GSPThreadInfo : NSObject
@property (nonatomic) uint32_t tid;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) BOOL isMain;
@property (nonatomic) GSPTime startTime;
@property (nonatomic) GSPTime endTime;     /* 0 if still running */
@property (nonatomic, readonly) NSString *displayName;
@end

@interface GSPImage : NSObject
@property (nonatomic) uint64_t base;
@property (nonatomic) uint64_t start;
@property (nonatomic) uint64_t end;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSData *buildID; /* nil in legacy/unsupported images */
@property (nonatomic) BOOL buildIDInvalid;  /* flagged suffix malformed: refuse local symbols */
@property (nonatomic) BOOL identityAmbiguous; /* reused overlapping mapping, no lifetime attribution */
@property (nonatomic, readonly) NSString *name;
@end

@interface GSPSignpost : NSObject
@property (nonatomic, copy) NSString *subsystem;
@property (nonatomic, copy) NSString *category;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint64_t signpostID;
@property (nonatomic) uint32_t tid;
@property (nonatomic) GSPTime beginTime;
@property (nonatomic) GSPTime endTime;     /* == beginTime for events */
@property (nonatomic, copy) NSString *beginMessage;
@property (nonatomic, copy) NSString *endMessage;
@property (nonatomic) BOOL isEvent;
@property (nonatomic) BOOL isOpen;         /* begin without end */
@property (nonatomic, readonly) GSPTime duration;
@end

@interface GSPLogMessage : NSObject
@property (nonatomic) GSPTime time;
@property (nonatomic) uint32_t tid;
@property (nonatomic) int level;
@property (nonatomic, copy) NSString *subsystem;
@property (nonatomic, copy) NSString *category;
@property (nonatomic, copy) NSString *message;
@end

@interface GSPLeak : NSObject
@property (nonatomic) uint64_t address;
@property (nonatomic) uint64_t size;
@property (nonatomic) uint32_t stack;
@property (nonatomic, copy) NSString *className;   /* nil for malloc */
@end

@interface GSPLeakSnapshot : NSObject
@property (nonatomic) uint32_t ordinal;
@property (nonatomic) GSPTime time;
@property (nonatomic) uint64_t liveCount;
@property (nonatomic) uint64_t liveBytes;
@property (nonatomic) uint64_t leakedBytes;
@property (nonatomic) uint64_t scanMicroseconds;
@property (nonatomic, strong) NSMutableArray *leaks;  /* GSPLeak */
@end

@interface GSPZombieEvent : NSObject
@property (nonatomic) GSPTime time;
@property (nonatomic) uint32_t tid;
@property (nonatomic) uint64_t address;
@property (nonatomic, copy) NSString *selector;
@property (nonatomic, copy) NSString *className;   /* from allocation history */
@property (nonatomic) uint32_t stack;
@end

/* One traced process (one event stream). */
@interface GSPProcess : NSObject
@property (nonatomic, readonly, copy) NSString *streamPath;
@property (nonatomic, readonly) int pid;
@property (nonatomic, readonly) int ppid;
@property (nonatomic, readonly, copy) NSString *executablePath;
@property (nonatomic, readonly) GSPTime startTime;  /* header start_ns */
@property (nonatomic, readonly) GSPTime startRealtimeTime; /* header start_realtime_ns */
@property (nonatomic, readonly) GSPTime endTime;
@property (nonatomic, readonly) BOOL finishedCleanly;
/* YES when a read failed part way, out of memory or at a corrupt record
   after others in the same pass: the process never reports a clean
   finish, its tables, threads, images, signposts, logs, leaks, zombies
   and stacks raise GSPTracePoisonedException, and it is not read again.
   Reopen the trace for a usable model.  */
@property (nonatomic, readonly, getter=isPoisoned) BOOL poisoned;
@property (nonatomic, readonly) BOOL fromPerf;
@property (nonatomic, readonly) BOOL blockedWallSamplesEnabled;
/* CPU/wall signal samples, and those whose DWARF unwind was skipped because
   they interrupted the allocator (frame pointers only). The count is known
   only when allocatorFallbackRecorded (v0.1.10 agents). */
@property (nonatomic, readonly) BOOL allocatorFallbackRecorded;
@property (nonatomic, readonly) NSUInteger signalSampleCount;
@property (nonatomic, readonly) NSUInteger allocatorFallbackSampleCount;
/* AArch64 agents (v0.1.15) record a frameless leaf's caller from LR and flag
   the sample (GSP_FRAMES_LR_CALLER). Readers drop that frame when it lies in
   the sample's own function (a stale LR); the folded counts say how often. */
@property (nonatomic, readonly) BOOL leafCallerRecorded;
@property (nonatomic, readonly) NSUInteger leafCallerSampleCount;
@property (nonatomic, readonly) NSUInteger foldedLeafCallerStackCount;
@property (nonatomic, readonly) NSUInteger foldedLeafCallerSampleCount;
@property (nonatomic, readonly) uint32_t sampleIntervalMicroseconds;
@property (nonatomic, readonly) uint32_t wallIntervalMicroseconds;
@property (nonatomic, readonly) BOOL blockedUnwindBudgetRecorded;
@property (nonatomic, readonly) uint32_t blockedUnwindBudget;
@property (nonatomic, readonly) uint32_t threadStateIntervalMicroseconds;
@property (nonatomic, readonly) BOOL threadStatesUnavailable;
@property (nonatomic, readonly) GSPTime threadStatesDisabledTime;
@property (nonatomic, readonly, copy) NSString *threadStatesDisableReason;
@property (nonatomic, readonly) const GSPThreadStateEvent *threadStates;
@property (nonatomic, readonly) NSUInteger threadStateCount;
@property (nonatomic, readonly) uint64_t droppedSamples;
@property (nonatomic, readonly) NSArray *diagnostics; /* unique agent warnings */
@property (nonatomic, readonly) BOOL leakScanUnavailable; /* latest attempt failed */

@property (nonatomic, readonly) NSDictionary *threads;   /* NSNumber tid -> GSPThreadInfo */
@property (nonatomic, readonly) NSArray *images;         /* GSPImage, by start */
@property (nonatomic, readonly) NSArray *unmatchedSignpostEnds; /* end markers with no begin */
@property (nonatomic, readonly) NSArray *signposts;      /* GSPSignpost, by begin */
@property (nonatomic, readonly) NSArray *logMessages;
@property (nonatomic, readonly) NSArray *leakSnapshots;  /* GSPLeakSnapshot */
@property (nonatomic, readonly) NSArray *zombies;
@property (nonatomic, readonly) NSDictionary *methodNames; /* NSNumber imp -> NSString */
/* Compiled methods recorded as selector references (v0.1.18+): how many,
   how many were named from the trace's capture-time pool or from the image
   file, and the rest by GSPSelectorResolution (NSNumber -> NSNumber count). */
@property (nonatomic, readonly) NSUInteger selectorReferenceCount;
@property (nonatomic, readonly) NSUInteger selectorNamesFromPool;
@property (nonatomic, readonly) NSUInteger selectorNamesFromImages;
@property (nonatomic, readonly) NSDictionary *selectorUnresolved;
@property (nonatomic, readonly) GSPStackTable *stacks;

/* C tables, sorted by time. */
/* Side metadata stays valid when the compact sample array is sorted. */
- (GSPSampleMetadata) metadataForSample: (const GSPSample *)sample;
@property (nonatomic, readonly) const GSPSample *samples;
@property (nonatomic, readonly) NSUInteger sampleCount;
@property (nonatomic, readonly) const GSPAllocationEvent *allocationEvents;
@property (nonatomic, readonly) NSUInteger allocationEventCount;
/* One entry per allocation event with isRealloc, in event order; NULL
   when there are none.  */
@property (nonatomic, readonly) const GSPReallocSource *reallocSources;
@property (nonatomic, readonly) NSUInteger reallocSourceCount;
/* The address a realloc event moved from; 0 for any other event.  */
- (uint64_t) reallocSourceOfAllocationEvent: (NSUInteger)index;
@property (nonatomic, readonly) const GSPTagEvent *tagEvents;
@property (nonatomic, readonly) NSUInteger tagEventCount;
@property (nonatomic, readonly) const GSPRefCountEvent *refCountEvents;
@property (nonatomic, readonly) NSUInteger refCountEventCount;
@property (nonatomic, readonly) const GSPIOEvent *ioEvents;
@property (nonatomic, readonly) NSUInteger ioEventCount;

@property (nonatomic, readonly) GSPSymbolicator *symbolicator;

- (NSString *) stringForID: (uint32_t)identifier;
- (NSArray *) sortedThreads;   /* main thread first */
- (GSPThreadInfo *) mainThread;
@end

@interface GSPTrace : NSObject

+ (instancetype) traceWithPath: (NSString *)path error: (NSError **)error;

/* Re-read event streams that grew (live recording). */
- (BOOL) reload: (NSError **)error;
/* Copy a completed bundle without deleting an existing destination first.
   The source remains owned by the caller. Same-path copies are harmless. */
- (BOOL) copyToPath: (NSString *)path error: (NSError **)error;
/* The same for a bundle on disk that has not been read (or could not be):
   its files are copied as they are.  */
+ (BOOL) copyBundleAtPath: (NSString *)source toPath: (NSString *)path
                    error: (NSError **)error;
/* Include missing END records only after recording has stopped. */
- (NSArray *) qualityWarningsIncludingIncomplete: (BOOL)includeIncomplete;
/* Whether the last -reload: found new data; also YES once poisoned. */
@property (nonatomic, readonly) BOOL changedOnLastReload;
/* YES once a read of one of its processes failed part way (see
   GSPProcess's poisoned): -reload: then fails with code 6, and only a
   fresh +traceWithPath:error: gives a usable model.  */
@property (nonatomic, readonly, getter=isPoisoned) BOOL poisoned;

@property (nonatomic, readonly, copy) NSString *path;
@property (nonatomic, readonly) NSDictionary *info;      /* Info.plist */
/* The target's architecture (x86_64, aarch64, i386, ...): Info.plist's
   TargetArchitecture (from the executable's ELF header, v0.1.11+), else the
   last word of Host for older traces; nil when unknown.  Picks the syscall
   numbering for partial leaves. */
@property (nonatomic, readonly) NSString *machine;
@property (nonatomic, readonly) NSArray *processes;      /* GSPProcess */
@property (nonatomic, readonly) GSPProcess *targetProcess;
@property (nonatomic, readonly) GSPTime startTime;
@property (nonatomic, readonly) GSPTime endTime;
@property (nonatomic, readonly) NSTimeInterval duration;
@property (nonatomic, readonly) NSDate *startDate;
@property (nonatomic, readonly, copy) NSString *templateName;
@property (nonatomic, readonly) NSArray *instrumentIdentifiers;

- (double) relativeTime: (GSPTime)time;   /* seconds since startTime */
- (GSPTime) absoluteTime: (double)seconds;
- (GSPProcess *) processWithPID: (int)pid;

@end

/* GSPTraceErrorDomain codes: 1 a stream can't be read, 2 not a supported
   event stream, 3 not a trace bundle, 4 no recorded processes, 5 a corrupt
   record, 6 an earlier read failed part way (the trace is poisoned).  */
extern NSString * const GSPTraceErrorDomain;
/* Raised when a poisoned process's data is read.  */
extern NSString * const GSPTracePoisonedException;
