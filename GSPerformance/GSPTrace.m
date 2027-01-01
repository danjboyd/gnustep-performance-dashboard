/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPTrace.m - parsing event streams into per-process tables.

   Parsing is incremental: each process remembers how far into its stream
   it has read, so a trace that is still being recorded can be reloaded
   cheaply.  Records may reference definitions (strings, stacks) that are
   written later, so references are resolved after every parse pass.  */

#import "GSPTrace.h"
#import "GSPStackTable.h"
#import "GSPSymbolicator.h"
#import "GSPSelectorNames.h"

#include <GSPerformance/gsp_format.h>
#include <stdlib.h>
#include <string.h>
#if !defined(_WIN32)
#  include <fcntl.h>
#  include <sys/mman.h>
#  include <sys/stat.h>
#  include <unistd.h>
#endif

/* Bytes parsed between releases of a read's mapping (below; Windows
   reads through NSData and releases nothing).  A test may lower it (1
   releases after every record) to check that released pages read back
   the same.  256 MiB keeps the file pages resident during a read below
   the tables' own size; warm and cold opens measured within 1% of not
   releasing (64 MiB cost warm opens about 4%).  */
unsigned long long GSPTraceReleaseWindow = 256ull << 20;

#if !defined(_WIN32)
/* A read maps the whole events file and parses it front to back.  Each
   window already parsed is released from the process (MADV_DONTNEED on
   the read-only shared file mapping: the pages leave the process's
   resident set, the page cache keeps them, and touching one again reads
   it back from the file), so a large trace's file pages don't stay
   resident next to its tables until the read ends.  This is resident-set
   (RSS, VmHWM) accounting: the pages are clean file cache either way.
   madvise failing changes nothing but the accounting, so it is ignored.  */
static void
gsp_release_parsed(const uint8_t *base, unsigned long long *released,
                   unsigned long long parsed)
{
  static unsigned long long page;
  if (page == 0)
    {
      long size = sysconf(_SC_PAGESIZE);
      page = size > 0 ? (unsigned long long)size : 4096;
    }
  unsigned long long end = parsed & ~(page - 1);
  if (end > *released)
    {
      (void)madvise((void *)(base + *released), end - *released, MADV_DONTNEED);
      *released = end;
    }
}
#endif

NSString * const GSPTraceErrorDomain = @"GSPTraceErrorDomain";

/* The time of the record that set the current name.  A thread's
   registration record is buffered on the thread and can reach the stream
   after the writer's rename record for it, so names are ordered by record
   time, not stream order: the latest wins.  */
@interface GSPThreadInfo ()
@property (nonatomic) GSPTime nameTime;
@end

@implementation GSPThreadInfo
- (NSString *) displayName
{
  NSString *n = [_name length] ? _name : @"Thread";
  if (_isMain)
    return [NSString stringWithFormat: @"Main Thread %u", _tid];
  return [NSString stringWithFormat: @"%@ %u", n, _tid];
}
@end

@implementation GSPImage
- (NSString *) name
{
  return [_path lastPathComponent];
}
@end

@implementation GSPSignpost
- (GSPTime) duration
{
  return _endTime > _beginTime ? _endTime - _beginTime : 0;
}
@end

@interface GSPLogMessage ()
@property (nonatomic) uint32_t subsystemID;
@property (nonatomic) uint32_t categoryID;
@end

@implementation GSPLogMessage
@end

@implementation GSPLeak
@end

@implementation GSPLeakSnapshot
@end

@implementation GSPZombieEvent
@end

/* Raw signpost record kept until intervals are matched. */
typedef struct raw_signpost
{
  uint64_t ordinal; /* stable stream order for equal timestamps */
  GSPTime time;
  uint64_t spid;
  uint32_t tid;
  uint32_t kind;
  uint32_t subsystem, category, name;
  uint32_t messageIndex;   /* into _messages, or UINT32_MAX */
} raw_signpost;

typedef struct raw_blocked
{
  GSPTime time;
  uint32_t tid;
  gsp_blocked_payload payload;
} raw_blocked;

typedef struct pending_ref
{
  uint64_t index;    /* event index */
  uint32_t agentStack;
  uint32_t table;    /* 0 alloc, 1 refcount, 2 zombie, 3 leak */
} pending_ref;

/* The trace reader's realloc, replaceable so a test can make it fail.
   GSPTraceGrowingTable names the table each call is for (the element type
   of an event table, "stack map" or "sort scratch"), so a test can fail
   one table's growth. It is only for tests: a plain global written on
   every growth, not thread-safe, and meaningless when traces are read on
   several threads at once.  */
void *(*GSPTraceGrowRealloc)(void *ptr, size_t size) = realloc;
const char *GSPTraceGrowingTable;

NSString * const GSPTracePoisonedException = @"GSPTracePoisonedException";

/* Grows an event array by doubling.  If realloc fails, the array and its
   capacity are left as they were (it is still freed once, in -dealloc)
   and NSMallocException is raised, as the analyses do.  */
static void
gsp_grow(void **ptr, NSUInteger *cap, size_t elementSize, const char *what)
{
  NSUInteger newCap = *cap ? *cap * 2 : 1024;
  GSPTraceGrowingTable = what;
  void *grown = newCap > SIZE_MAX / elementSize
    ? NULL : GSPTraceGrowRealloc(*ptr, newCap * elementSize);
  if (grown == NULL)
    [NSException raise: NSMallocException
                format: @"Not enough memory to read the trace (%s table of %lu entries)",
                        what, (unsigned long)newCap];
  *ptr = grown;
  *cap = newCap;
}

/* The largest agent stack id the reader accepts.  The runtimes number
   stacks from 1 upward, so an id of 2^31 or more can only come from a
   corrupt record; doubling the stack map's capacity to hold it would
   wrap to 0 and never stop.  */
#define GSP_AGENT_STACK_ID_MAX 0x7fffffffu

/* The capacity the stack map needs to hold agentID, grown by doubling
   from cap (0 or a power of two from 1024), and its size in bytes.
   Returns NO, setting neither, when agentID is above
   GSP_AGENT_STACK_ID_MAX or the map would be larger than sizeMax bytes.
   sizeMax is SIZE_MAX except in tests, which check other pointer
   widths with it.  */
BOOL
GSPTraceAgentStackCapacity(uint32_t cap, uint32_t agentID, size_t sizeMax,
                           uint32_t *newCap, size_t *bytes)
{
  uint32_t ncap = cap ? cap : 1024;

  if (agentID > GSP_AGENT_STACK_ID_MAX)
    return NO;
  while (ncap <= agentID)   /* ends by 2^31, above every allowed id */
    ncap *= 2;
  if (ncap > sizeMax / sizeof(uint32_t))
    return NO;
  *newCap = ncap;
  *bytes = (size_t)ncap * sizeof(uint32_t);
  return YES;
}

/* Why a whole record is corrupt, or nil: checked before the record is
   handled, so a corrupt record changes nothing.  */
static NSString *
record_corruption(const gsp_record *r, size_t plen)
{
  if (r->type == GSP_REC_STACK && plen >= sizeof(gsp_frames_payload)
      && r->aux > GSP_AGENT_STACK_ID_MAX)
    return [NSString stringWithFormat:
      @"a stack record has id %u, above the largest allowed (%u)",
      r->aux, GSP_AGENT_STACK_ID_MAX];
  return nil;
}

#define GROW(ptr, count, cap, type)                                   \
  do {                                                                \
    if ((count) == (cap))                                             \
      {                                                               \
        void *grow_ptr_ = (ptr);                                      \
        NSUInteger grow_cap_ = (cap);                                 \
        gsp_grow(&grow_ptr_, &grow_cap_, sizeof(type), #type);        \
        (ptr) = (type *)grow_ptr_;                                    \
        (cap) = grow_cap_;                                            \
      }                                                               \
  } while (0)

/* Shrinks a finished table to its count. An empty table is freed and set
   to NULL with capacity 0 (never realloc(ptr, 0), which may return either
   NULL or a pointer to free). The shrink is optional: if realloc fails,
   the table keeps its pointer and capacity, and its contents are valid.  */
static void
gsp_compact(void **ptr, NSUInteger *cap, NSUInteger count, size_t elementSize,
            const char *what)
{
  if (*cap == count)
    return;
  if (count == 0)
    {
      free(*ptr);
      *ptr = NULL;
      *cap = 0;
      return;
    }
  GSPTraceGrowingTable = what;
  void *smaller = GSPTraceGrowRealloc(*ptr, count * elementSize);   /* count < cap */
  if (smaller != NULL)
    {
      *ptr = smaller;
      *cap = count;
    }
}

#define COMPACT(ptr, count, cap, type)                                \
  do {                                                                \
    void *compact_ptr_ = (ptr);                                       \
    NSUInteger compact_cap_ = (cap);                                  \
    gsp_compact(&compact_ptr_, &compact_cap_, (count), sizeof(type),  \
                "compact " #type);                                    \
    (ptr) = (type *)compact_ptr_;                                     \
    (cap) = compact_cap_;                                             \
  } while (0)

@interface GSPProcess ()
- (instancetype) initWithPath: (NSString *)path;
- (GSPProcess *) parseMore: (NSError **)error;
@end

/* Event tables (allocations, tags) are sorted by time with a stable merge
   of the sorted runs they already contain. Each thread's ring flushes in
   time order, so a table is a few thousand sorted runs (3957 in a
   38-million-event server trace): one pass with a heap of run heads
   produces the sorted order as indices into the table, and the events
   are then permuted into that order in place, following each cycle once.
   On equal times the earlier run wins, which keeps the table's order: the
   same order as the stable merge sort glibc's qsort used for tags.

   The index type is 4 bytes when the event count is below 2^32 and
   NSUInteger from there on (no new count limit); the index array, the
   run heads and ends and the heap all use it. Scratch is then
   count * width + runCount * 3 * width bytes, in three requests named
   after the table (at most 16 bytes per event, with every event its own
   run, against 24 bytes per tag for qsort's copy). GSPTraceSortWideIndices
   makes tests take the wide path for any count, so both can be compared
   on small traces.  */
BOOL GSPTraceSortWideIndices;

size_t
GSPTraceSortIndexWidth(NSUInteger count)
{
  return GSPTraceSortWideIndices || (uint64_t)count > UINT32_MAX
    ? sizeof(NSUInteger) : sizeof(uint32_t);
}

#define GSP_DEFINE_RUN_SORT(NAME, EVENT, INDEX)                               \
/* Earlier time first; on a tie, the run that comes first in the table. */   \
static inline BOOL                                                            \
NAME##_before(const INDEX *next, const EVENT *events, INDEX a, INDEX b)       \
{                                                                             \
  GSPTime x = events[next[a]].time, y = events[next[b]].time;                 \
  return x != y ? x < y : a < b;                                              \
}                                                                             \
                                                                              \
static void                                                                   \
NAME##_sift(INDEX *heap, NSUInteger count, NSUInteger at,                     \
            const INDEX *next, const EVENT *events)                           \
{                                                                             \
  INDEX item = heap[at];                                                      \
  for (;;)                                                                    \
    {                                                                         \
      NSUInteger child = 2 * at + 1;                                          \
      if (child >= count)                                                     \
        break;                                                                \
      if (child + 1 < count                                                   \
          && NAME##_before(next, events, heap[child + 1], heap[child]))       \
        child++;                                                              \
      if (!NAME##_before(next, events, heap[child], item))                    \
        break;                                                                \
      heap[at] = heap[child];                                                 \
      at = child;                                                             \
    }                                                                         \
  heap[at] = item;                                                            \
}                                                                             \
                                                                              \
/* Raises NSMallocException, having freed its scratch, if a request       \
   fails; the table is unchanged then.  */                                    \
static void                                                                   \
NAME(EVENT *events, NSUInteger count, const char *table, NSString *what)      \
{                                                                             \
  if (count < 2)                                                              \
    return;                                                                   \
  GSPTraceGrowingTable = table;                                               \
  INDEX *src = GSPTraceGrowRealloc(NULL, count * sizeof(INDEX));              \
  NSUInteger runCount = 1;                                                    \
  for (NSUInteger i = 1; i < count; i++)                                      \
    if (events[i].time < events[i - 1].time)                                  \
      runCount++;                                                             \
  INDEX *next = src                                                           \
    ? GSPTraceGrowRealloc(NULL, runCount * 2 * sizeof(INDEX)) : NULL;         \
  INDEX *heap = next                                                          \
    ? GSPTraceGrowRealloc(NULL, runCount * sizeof(INDEX)) : NULL;             \
  if (src == NULL || next == NULL || heap == NULL)                            \
    {                                                                         \
      free(src);                                                              \
      free(next);                                                             \
      free(heap);                                                             \
      [NSException raise: NSMallocException                                   \
                  format: @"Cannot sort %@", what];                           \
    }                                                                         \
  INDEX *end = next + runCount;                                               \
  NSUInteger r = 0;                                                           \
  next[0] = 0;                                                                \
  for (NSUInteger i = 1; i < count; i++)                                      \
    if (events[i].time < events[i - 1].time)                                  \
      {                                                                       \
        end[r] = (INDEX)i;                                                    \
        next[++r] = (INDEX)i;                                                 \
      }                                                                       \
  end[r] = (INDEX)count;                                                      \
  for (NSUInteger k = 0; k < runCount; k++)                                   \
    heap[k] = (INDEX)k;                                                       \
  for (NSUInteger k = runCount / 2; k-- > 0; )                                \
    NAME##_sift(heap, runCount, k, next, events);                             \
  NSUInteger live = runCount;                                                 \
  for (NSUInteger out = 0; out < count; out++)                                \
    {                                                                         \
      INDEX top = heap[0];                                                    \
      src[out] = next[top]++;                                                 \
      if (next[top] == end[top])                                              \
        heap[0] = heap[--live];                                               \
      if (live)                                                               \
        NAME##_sift(heap, live, 0, next, events);                             \
    }                                                                         \
  free(next);                                                                 \
  free(heap);                                                                 \
  for (NSUInteger i = 0; i < count; i++)                                      \
    {                                                                         \
      if (src[i] == i) continue;                                              \
      EVENT saved = events[i];                                                \
      NSUInteger at = i;                                                      \
      while (src[at] != i)                                                    \
        {                                                                     \
          NSUInteger from = src[at];                                          \
          events[at] = events[from];                                          \
          src[at] = (INDEX)at;                                                \
          at = from;                                                          \
        }                                                                     \
      events[at] = saved;                                                     \
      src[at] = (INDEX)at;                                                    \
    }                                                                         \
  free(src);                                                                  \
}

GSP_DEFINE_RUN_SORT(alloc_sort_narrow, GSPAllocationEvent, uint32_t)
GSP_DEFINE_RUN_SORT(alloc_sort_wide, GSPAllocationEvent, NSUInteger)

_Static_assert(sizeof(GSPAllocationEvent) == 32,
               "GSPAllocationEvent is 32 bytes");

/* Allocation events keep a stack index in 30 bits.  A trace whose stack
   table reaches it fails to read rather than truncating an index; tests
   lower it.  2^30 stacks need over 32 GB of stack table.  */
uint32_t GSPAllocationStackLimit = 1u << 30;

/* For tests: make the match fail, as a source that went astray would.  */
BOOL GSPTraceSkewReallocSource;
GSP_DEFINE_RUN_SORT(tag_sort_narrow, GSPTagEvent, uint32_t)
GSP_DEFINE_RUN_SORT(tag_sort_wide, GSPTagEvent, NSUInteger)

@implementation GSPProcess
{
  NSString *_streamPath;
  unsigned long long _offset;
  BOOL _haveHeader;

  NSMutableDictionary *_threads;
  NSMutableArray *_images;
  NSUInteger _imageIdentityComparisons;
  BOOL _imageIdentityOverflow;
  NSMutableDictionary *_strings;   /* NSNumber -> NSString */
  NSMutableDictionary *_methods;
  NSMutableArray *_signposts;
  NSMutableArray *_unmatchedSignpostEnds;
  NSMutableArray *_logs;
  NSMutableArray *_snapshots;
  NSMutableArray *_zombies;
  NSMutableArray *_messages;
  GSPStackTable *_stacks;
  GSPSymbolicator *_symbolicator;

  uint32_t *_agentStacks;          /* agent stack id -> local index */
  uint32_t _agentStackCap;

  GSPThreadStateEvent *_threadStates;
  NSUInteger _threadStateCount, _threadStateCap;
  uint32_t _stateInterval;
  raw_blocked *_blocked;
  NSUInteger _blockedCount, _blockedCap;
  BOOL _blockedEnabled, _blockedBudgetRecorded;
  uint32_t _blockedBudget;
  GSPSampleMetadata *_sampleMetadata;
  NSUInteger _metadataCount, _metadataCap;
  GSPSample *_samples;
  NSUInteger _sampleCount, _sampleCap;
  GSPAllocationEvent *_allocs;
  NSUInteger _allocCount, _allocCap;
  GSPReallocSource *_reallocs;
  NSUInteger _reallocCount, _reallocCap;
  BOOL _allocStackOverflow;
  GSPTagEvent *_tags;
  NSUInteger _tagCount, _tagCap;
  GSPRefCountEvent *_refs;
  NSUInteger _refCount, _refCap;
  GSPIOEvent *_io;
  NSUInteger _ioCount, _ioCap;
  raw_signpost *_rawSignposts;
  NSUInteger _rawCount, _rawCap;
  pending_ref *_pending;
  NSUInteger _pendingCount, _pendingCap;
  NSMutableArray *_pendingLeaks;   /* GSPLeak with agent stack in .stack */
  NSMutableArray *_pendingZombies;

  int _pid, _ppid;
  NSString *_exe;
  GSPTime _start, _end, _startRealtime;
  BOOL _clean, _fromPerf, _allocatorFallbackRecorded;
  NSUInteger _signalSampleCount, _allocatorFallbackSampleCount;
  /* AArch64 LR leaf callers (GSP_FRAMES_LR_CALLER): samples flagged, and the
     fold that drops a stale LR frame. _lrRaw holds each folded sample's
     original stack (UINT32_MAX = untouched), indexed like _samples, which
     only resolve reorders: resolve restores the raw stacks first. */
  BOOL _lrCallerRecorded, _lrFoldReady, _lrFolding;
  NSUInteger _lrCallerSampleCount, _lrFoldedStackCount, _lrFoldedSampleCount;
  uint32_t *_lrRaw;
  NSUInteger _lrRawCount;
  uint32_t _interval, _wallInterval;
  uint64_t _dropped;
  NSMutableArray *_diagnostics;
  /* While parseMore: parses its own mapping of the events file: the
     mapping, and how far from its start it has been released.  NULL for
     any other bytes (the NSData path), which must never be released.  */
  const uint8_t *_releaseBase;
  unsigned long long _released;
  /* Compiled methods recorded as selector references (v0.1.18+).  */
  NSMutableDictionary *_selectorImages;   /* NSNumber handle -> GSPSelectorImage */
  gsp_selector_ref_payload *_selectorRefs;
  NSUInteger _selectorRefCount, _selectorRefCap;
  NSUInteger _selectorReferences, _selectorNamesFromPool, _selectorNamesFromImages;
  NSUInteger _selectorBadRecords;
  NSMutableDictionary *_selectorUnresolved;   /* NSNumber reason -> NSNumber count */
  NSMutableDictionary *_selectorFileCache;    /* NSNumber handle -> @[names, reasons] */
  GSPSelectorNamePool *_selectorPool;
  BOOL _selectorPoolLoaded;
  BOOL _leakScanUnavailable, _threadStatesUnavailable;
  GSPTime _threadStatesDisabledTime;
  NSString *_threadStatesDisableReason;
  BOOL _samplesSorted;
  BOOL _poisoned;   /* a read failed part way: see -poison */
@public
  BOOL _changed;
}

- (instancetype) initWithPath: (NSString *)path
{
  if ((self = [super init]) != nil)
    {
      _streamPath = [path copy];
      _threads = [NSMutableDictionary dictionary];
      _images = [NSMutableArray array];
      _strings = [NSMutableDictionary dictionary];
      _methods = [NSMutableDictionary dictionary];
      _signposts = [NSMutableArray array];
      _unmatchedSignpostEnds = [NSMutableArray array];
      _logs = [NSMutableArray array];
      _snapshots = [NSMutableArray array];
      _diagnostics = [NSMutableArray array];
      _zombies = [NSMutableArray array];
      _messages = [NSMutableArray array];
      _pendingLeaks = [NSMutableArray array];
      _pendingZombies = [NSMutableArray array];
      _selectorImages = [NSMutableDictionary dictionary];
      _selectorUnresolved = [NSMutableDictionary dictionary];
      _selectorFileCache = [NSMutableDictionary dictionary];
      _stacks = [GSPStackTable new];
    }
  return self;
}

- (void) dealloc
{
  free(_selectorRefs);
  free(_agentStacks);
  free(_samples);
  free(_lrRaw);
  free(_sampleMetadata);
  free(_blocked);
  free(_threadStates);
  free(_allocs);
  free(_reallocs);
  free(_tags);
  free(_refs);
  free(_io);
  free(_rawSignposts);
  free(_pending);
}

- (NSString *) streamPath { return _streamPath; }
- (int) pid { return _pid; }
- (int) ppid { return _ppid; }
- (NSString *) executablePath { return _exe; }
- (GSPTime) startTime { return _start; }
- (GSPTime) startRealtimeTime { return _startRealtime; }
- (GSPTime) endTime { return _end; }
- (BOOL) finishedCleanly { return _clean && !_poisoned; }
- (BOOL) isPoisoned { return _poisoned; }

/* A read that fails part way (out of memory, or a corrupt record after
   others in the same pass were taken) leaves tables half extended and
   references unresolved. The process is poisoned: it never reports a
   clean finish, its tables raise GSPTracePoisonedException instead of
   being read, and it is not read further. Only reopening the trace gives
   a usable model again.  */
- (void) poison
{
  _poisoned = YES;
  _clean = NO;
  _changed = YES;
}

- (void) checkUsable
{
  if (_poisoned)
    [NSException raise: GSPTracePoisonedException
                format: @"%@ could not be read completely; reopen the trace", _streamPath];
}
- (BOOL) fromPerf { return _fromPerf; }
- (BOOL) blockedWallSamplesEnabled { return _blockedEnabled; }
- (BOOL) allocatorFallbackRecorded { return _allocatorFallbackRecorded; }
- (BOOL) leafCallerRecorded { return _lrCallerRecorded; }
- (NSUInteger) leafCallerSampleCount { return _lrCallerSampleCount; }
- (NSUInteger) foldedLeafCallerStackCount { [self foldLeafCallers]; return _lrFoldedStackCount; }
- (NSUInteger) foldedLeafCallerSampleCount { [self foldLeafCallers]; return _lrFoldedSampleCount; }
- (NSUInteger) signalSampleCount { return _signalSampleCount; }
- (NSUInteger) allocatorFallbackSampleCount { return _allocatorFallbackSampleCount; }
- (uint32_t) sampleIntervalMicroseconds { return _interval; }
- (GSPTime) threadStatesDisabledTime { return _threadStatesDisabledTime; }
- (NSString *) threadStatesDisableReason { return _threadStatesDisableReason; }
- (BOOL) threadStatesUnavailable { return _threadStatesUnavailable; }
- (uint32_t) threadStateIntervalMicroseconds { return _stateInterval; }
- (const GSPThreadStateEvent *) threadStates { [self checkUsable]; return _threadStates; }
- (NSUInteger) threadStateCount { [self checkUsable]; return _threadStateCount; }
- (uint32_t) wallIntervalMicroseconds { return _wallInterval; }
- (BOOL) blockedUnwindBudgetRecorded { return _blockedBudgetRecorded; }
- (uint32_t) blockedUnwindBudget { return _blockedBudget; }
- (uint64_t) droppedSamples { return _dropped; }
- (NSArray *) diagnostics { return [_diagnostics copy]; }
- (BOOL) leakScanUnavailable { return _leakScanUnavailable; }
- (NSDictionary *) threads { [self checkUsable]; return _threads; }
- (NSArray *) images { [self checkUsable]; return _images; }
- (NSArray *) signposts { [self checkUsable]; return _signposts; }
- (NSArray *) unmatchedSignpostEnds { return _unmatchedSignpostEnds; }
- (NSArray *) logMessages { [self checkUsable]; return _logs; }
- (NSArray *) leakSnapshots { [self checkUsable]; return _snapshots; }
- (NSArray *) zombies { [self checkUsable]; return _zombies; }
- (NSDictionary *) methodNames { return _methods; }
- (NSUInteger) selectorReferenceCount { return _selectorReferences; }
- (NSUInteger) selectorNamesFromPool { return _selectorNamesFromPool; }
- (NSUInteger) selectorNamesFromImages { return _selectorNamesFromImages; }
- (NSDictionary *) selectorUnresolved { return _selectorUnresolved; }
- (GSPStackTable *) stacks { [self checkUsable]; return _stacks; }
- (const GSPSample *) samples { [self checkUsable]; [self foldLeafCallers]; return _samples; }

/* Same image and symbol start, both known: frame 0 as an exact PC, frame 1
   as a return address. Anything unresolved keeps both frames. */
static BOOL
same_known_function(GSPSymbol *a, GSPSymbol *b)
{
  return a != nil && b != nil && !a.isUnknown && !b.isUnknown
    && a.start != 0 && a.start == b.start
    && a.imagePath != nil && [a.imagePath isEqualToString: b.imagePath];
}

/* An AArch64 sample whose frame 1 came from LR (GSP_FRAMES_LR_CALLER) keeps
   it only when it lies outside frame 0's function: a function that has made
   a call since its prologue leaves LR pointing into itself. Lazy and
   idempotent; runs before any consumer reads sample stacks (the samples and
   symbolicator accessors), decides once per distinct flagged stack, and is
   redone after resolve, whose new symbolicator may resolve more frames. The
   raw flagged stacks stay in the table; the sample keeps its flag. */
- (void) foldLeafCallers
{
  if (_lrFoldReady || _lrFolding)
    return;
  _lrFoldReady = YES;
  if (_lrCallerSampleCount == 0)
    return;
  _lrFolding = YES;
  if (_symbolicator == nil)
    _symbolicator = [[GSPSymbolicator alloc] initWithProcess: self];
  GSPSymbolicator *sym = _symbolicator;
  NSMutableDictionary *decided = [NSMutableDictionary dictionary];
  NSMutableSet *folded = [NSMutableSet set];
  free(_lrRaw);
  _lrRaw = NULL;
  _lrRawCount = 0;
  _lrFoldedSampleCount = 0;
  for (NSUInteger i = 0; i < _sampleCount; i++)
    {
      GSPSample *s = &_samples[i];
      if (s->kind == GSP_SAMPLE_BLOCKED || !(s->reserved & GSP_FRAMES_LR_CALLER))
        continue;
      NSNumber *key = [NSNumber numberWithUnsignedInt: s->stack];
      NSNumber *result = [decided objectForKey: key];
      if (result == nil)
        {
          NSUInteger n = 0;
          const uint64_t *f = [_stacks framesForStack: s->stack count: &n];
          uint32_t to = s->stack;
          /* Drop exactly frame 1, never truncate: parsed stacks hold at
             most 256 frames, but a longer one is left unfolded. */
          if (f != NULL && n >= 2 && n <= 256
              && same_known_function([sym symbolForFrame: f[0] index: 0],
                                     [sym symbolForFrame: f[1] index: 1]))
            {
              uint64_t copy[256];
              NSUInteger m = 0;
              for (NSUInteger j = 0; j < n; j++)
                if (j != 1)
                  copy[m++] = f[j];
              to = [_stacks internFrames: copy count: m];
            }
          result = [NSNumber numberWithUnsignedInt: to];
          [decided setObject: result forKey: key];
        }
      uint32_t to = [result unsignedIntValue];
      if (to == s->stack)
        continue;
      if (_lrRaw == NULL)
        {
          _lrRaw = malloc(_sampleCount * sizeof(uint32_t));
          if (_lrRaw == NULL)
            break;
          memset(_lrRaw, 0xff, _sampleCount * sizeof(uint32_t));
          _lrRawCount = _sampleCount;
        }
      [folded addObject: key];
      _lrRaw[i] = s->stack;
      s->stack = to;
      _lrFoldedSampleCount++;
    }
  _lrFoldedStackCount = [folded count];
  _lrFolding = NO;
}

- (void) restoreLeafCallers
{
  for (NSUInteger i = 0; i < _lrRawCount && i < _sampleCount; i++)
    if (_lrRaw[i] != UINT32_MAX)
      _samples[i].stack = _lrRaw[i];
  free(_lrRaw);
  _lrRaw = NULL;
  _lrRawCount = 0;
  _lrFoldedStackCount = _lrFoldedSampleCount = 0;
  _lrFoldReady = NO;
}
- (GSPSampleMetadata) metadataForSample: (const GSPSample *)sample
{
  if (sample->kind == GSP_SAMPLE_BLOCKED)
    return sample->reserved && sample->reserved <= _metadataCount
      ? _sampleMetadata[sample->reserved - 1] : (GSPSampleMetadata){ .syscallNumber = -1 };
  return (GSPSampleMetadata){ .flags = sample->reserved, .syscallNumber = -1 };
}
- (NSUInteger) sampleCount { [self checkUsable]; return _sampleCount; }
- (const GSPAllocationEvent *) allocationEvents { [self checkUsable]; return _allocs; }
- (NSUInteger) allocationEventCount { [self checkUsable]; return _allocCount; }
- (const GSPReallocSource *) reallocSources { [self checkUsable]; return _reallocs; }
- (NSUInteger) reallocSourceCount { [self checkUsable]; return _reallocCount; }

- (uint64_t) reallocSourceOfAllocationEvent: (NSUInteger)index
{
  [self checkUsable];
  if (index >= _allocCount || !_allocs[index].isRealloc)
    return 0;
  NSUInteger lo = 0, hi = _reallocCount;
  while (lo < hi)
    {
      NSUInteger mid = lo + (hi - lo) / 2;
      if (_reallocs[mid].eventIndex < index)
        lo = mid + 1;
      else
        hi = mid;
    }
  return lo < _reallocCount && _reallocs[lo].eventIndex == index
    ? _reallocs[lo].oldAddress : 0;
}
- (const GSPTagEvent *) tagEvents { [self checkUsable]; return _tags; }
- (NSUInteger) tagEventCount { [self checkUsable]; return _tagCount; }
- (const GSPRefCountEvent *) refCountEvents { [self checkUsable]; return _refs; }
- (NSUInteger) refCountEventCount { [self checkUsable]; return _refCount; }
- (const GSPIOEvent *) ioEvents { [self checkUsable]; return _io; }
- (NSUInteger) ioEventCount { [self checkUsable]; return _ioCount; }

- (GSPSymbolicator *) symbolicator
{
  if (_symbolicator == nil)
    _symbolicator = [[GSPSymbolicator alloc] initWithProcess: self];
  [self foldLeafCallers];
  return _symbolicator;
}

- (NSString *) stringForID: (uint32_t)identifier
{
  if (identifier == 0)
    return nil;
  return [_strings objectForKey: [NSNumber numberWithUnsignedInt: identifier]];
}

- (NSArray *) sortedThreads
{
  return [[_threads allValues] sortedArrayUsingComparator:
    ^NSComparisonResult(GSPThreadInfo *a, GSPThreadInfo *b) {
      if (a.isMain != b.isMain)
        return a.isMain ? NSOrderedAscending : NSOrderedDescending;
      if (a.tid < b.tid)
        return NSOrderedAscending;
      return a.tid > b.tid ? NSOrderedDescending : NSOrderedSame;
    }];
}

- (GSPThreadInfo *) mainThread
{
  for (GSPThreadInfo *t in [_threads allValues])
    if (t.isMain)
      return t;
  return [_threads objectForKey: [NSNumber numberWithUnsignedInt: (uint32_t)_pid]];
}

- (GSPThreadInfo *) threadFor: (uint32_t)tid time: (GSPTime)time
{
  NSNumber *key = [NSNumber numberWithUnsignedInt: tid];
  GSPThreadInfo *t = [_threads objectForKey: key];
  if (t == nil)
    {
      t = [GSPThreadInfo new];
      t.tid = tid;
      t.name = @"";
      t.isMain = (tid == (uint32_t)_pid);
      t.startTime = time;
      [_threads setObject: t forKey: key];
    }
  return t;
}

- (void) mapAgentStack: (uint32_t)agentID toLocal: (uint32_t)local
{
  if (agentID >= _agentStackCap)
    {
      uint32_t ncap = 0;
      size_t bytes = 0;
      uint32_t *grown = NULL;
      /* agentID was checked against GSP_AGENT_STACK_ID_MAX before the
         record was handled; a map too big for the address space is
         reported like any other allocation that fails.  */
      if (GSPTraceAgentStackCapacity(_agentStackCap, agentID, SIZE_MAX,
                                     &ncap, &bytes))
        {
          GSPTraceGrowingTable = "stack map";
          grown = GSPTraceGrowRealloc(_agentStacks, bytes);
        }
      if (grown == NULL)
        [NSException raise: NSMallocException
                    format: @"Not enough memory to read the trace (stack map for id %u)",
                            agentID];
      _agentStacks = grown;
      memset(_agentStacks + _agentStackCap, 0,
             (ncap - _agentStackCap) * sizeof(uint32_t));
      _agentStackCap = ncap;
    }
  _agentStacks[agentID] = local;
}

/* A function, not a method: the parse calls it once per allocation,
   reference-count and I/O event.  The process is unretained: its callers
   are its own methods, and a strong parameter would retain and release
   it on every event.  */
static inline uint32_t
local_stack(__unsafe_unretained GSPProcess *process, uint32_t agentID)
{
  if (agentID == 0 || agentID >= process->_agentStackCap)
    return 0;
  return process->_agentStacks[agentID];
}

- (void) addPending: (uint64_t)index stack: (uint32_t)agentID table: (uint32_t)table
{
  GROW(_pending, _pendingCount, _pendingCap, pending_ref);
  _pending[_pendingCount].index = index;
  _pending[_pendingCount].agentStack = agentID;
  _pending[_pendingCount].table = table;
  _pendingCount++;
}

static NSString *
payload_string(const uint8_t *p, size_t max)
{
  size_t len = strnlen((const char *)p, max);
  NSString *s = [[NSString alloc] initWithBytes: p length: len
                                       encoding: NSUTF8StringEncoding];
  if (s == nil)
    s = [[NSString alloc] initWithBytes: p length: len
                               encoding: NSISOLatin1StringEncoding];
  return s ? s : @"";
}

- (void) handleRecord: (const gsp_record *)r payload: (const uint8_t *)p
               length: (size_t)plen
{
  if (r->time > _end)
    _end = r->time;

  switch (r->type)
    {
    case GSP_REC_STRING:
      [_strings setObject: payload_string(p, plen)
                   forKey: [NSNumber numberWithUnsignedInt: r->aux]];
      break;

    case GSP_REC_BLOCKED_SAMPLE:
      if (_blockedEnabled && plen >= sizeof(gsp_blocked_payload))
        {
          gsp_blocked_payload payload;
          memcpy(&payload, p, sizeof(payload));
          if (!payload.duration_ns || payload.duration_ns > 40000000
              || (payload.flags != GSP_BLOCKED_FULL
                  && payload.flags != (GSP_BLOCKED_FULL | GSP_FRAMES_TRUNCATED)
                  && payload.flags != GSP_BLOCKED_PARTIAL)
              || payload.wait_kind > GSP_WAIT_CHILD || payload.syscall_nr < -1
              || ((payload.flags & GSP_BLOCKED_FULL) && !payload.stack))
            break;
          GROW(_blocked, _blockedCount, _blockedCap, raw_blocked);
          _blocked[_blockedCount++] = (raw_blocked){ r->time, r->tid, payload };
          [self threadFor: r->tid time: r->time];
        }
      break;

    case GSP_REC_THREAD_STATE:
      if (plen >= sizeof(gsp_thread_state_payload))
        {
          gsp_thread_state_payload state;
          memcpy(&state, p, sizeof(state));
          if (state.first_ns > r->time || state.reserved != 0
              || r->aux > 127 || (r->aux == GSP_STATE_EXITED && state.polls))
            break;
          GROW(_threadStates, _threadStateCount, _threadStateCap, GSPThreadStateEvent);
          _threadStates[_threadStateCount++] = (GSPThreadStateEvent){
            r->time, state.first_ns, r->tid, state.polls, r->aux };
          [self threadFor: r->tid time: state.first_ns];
        }
      break;

    case GSP_REC_THREAD:
      {
        GSPThreadInfo *t = [self threadFor: r->tid time: r->time];
        if (r->time >= t.nameTime)
          {
            t.name = payload_string(p, plen);
            t.nameTime = r->time;
          }
        t.isMain = (r->aux & GSP_THREAD_MAIN) != 0;
        t.startTime = r->time;
      }
      break;

    case GSP_REC_THREAD_END:
      [self threadFor: r->tid time: r->time].endTime = r->time;
      break;

    case GSP_REC_THREAD_NAME:
      {
        /* A rename after registration (v0.1.11+); older readers skip it. */
        NSString *name = payload_string(p, plen);
        GSPThreadInfo *t = [self threadFor: r->tid time: r->time];
        if ([name length] && r->time >= t.nameTime)
          {
            t.name = name;
            t.nameTime = r->time;
          }
      }
      break;

    case GSP_REC_IMAGE:
      if (plen >= sizeof(gsp_image_payload))
        {
          const gsp_image_payload *ip = (const gsp_image_payload *)p;
          GSPImage *im = [GSPImage new];
          im.base = ip->base;
          im.start = ip->start;
          im.end = ip->end;
          im.path = payload_string(p + sizeof(*ip), plen - sizeof(*ip));
          if (r->aux & GSP_IMAGE_BUILD_ID_AUX)
            {
              size_t pathBytes = strnlen((const char *)p + sizeof(*ip), plen - sizeof(*ip));
              size_t offset = sizeof(*ip) + pathBytes + 1;
              im.buildIDInvalid = YES;
              if (offset <= plen && sizeof(gsp_image_build_id) <= plen - offset)
                {
                  gsp_image_build_id id;
                  memcpy(&id, p + offset, sizeof(id));
                  if (id.magic == GSP_IMAGE_BUILD_ID_MAGIC && id.version == 1
                      && id.length > 0 && id.length <= GSP_IMAGE_BUILD_ID_MAX
                      && id.length <= plen - offset - sizeof(id))
                    {
                      im.buildID = [NSData dataWithBytes: p + offset + sizeof(id) length: id.length];
                      im.buildIDInvalid = NO;
                    }
                }
            }
          /* Bound work across the entire stream. Once the budget is spent,
             conservatively refuse all image attribution, including old images. */
          if (!_imageIdentityOverflow)
            for (GSPImage *old in _images)
              {
                if (_imageIdentityComparisons++ >= (NSUInteger)4096 * 4096 / 2)
                  {
                    _imageIdentityOverflow = YES;
                    for (GSPImage *known in _images)
                      known.identityAmbiguous = YES;
                    break;
                  }
                if (im.start < old.end && old.start < im.end
                    && (im.buildIDInvalid || old.buildIDInvalid
                        || im.base != old.base || ![im.path isEqual: old.path]
                        || ![(im.buildID ?: [NSData data]) isEqual: (old.buildID ?: [NSData data])]))
                  { im.identityAmbiguous = YES; old.identityAmbiguous = YES; }
              }
          if (_imageIdentityOverflow)
            im.identityAmbiguous = YES;
          [_images addObject: im];
        }
      break;

    case GSP_REC_STACK:
    case GSP_REC_SAMPLE:
      if (plen >= sizeof(gsp_frames_payload))
        {
          const gsp_frames_payload *fp = (const gsp_frames_payload *)p;
          NSUInteger n = fp->count;
          if (sizeof(*fp) + n * 8 > plen)
            n = (plen - sizeof(*fp)) / 8;
          uint64_t frames[256];
          if (n > 256)
            n = 256;
          memcpy(frames, p + sizeof(*fp), n * 8);
          uint32_t local = [_stacks internFrames: frames count: n];
          if (r->type == GSP_REC_STACK)
            [self mapAgentStack: r->aux toLocal: local];
          else
            {
              GROW(_samples, _sampleCount, _sampleCap, GSPSample);
              GSPSample *s = &_samples[_sampleCount++];
              s->time = r->time;
              s->tid = r->tid;
              s->stack = local;
              s->kind = (uint16_t)r->aux;
              s->weight = fp->weight ? fp->weight : 1;
              /* The one gate for LR leaf callers: flag 8 counts, and the
                 reader folds it, only in a stream that declares it. */
              uint32_t flags = r->flags;
              if (!_lrCallerRecorded)
                flags &= ~(uint32_t)GSP_FRAMES_LR_CALLER;
              s->reserved = flags;
              _signalSampleCount++;
              if (r->flags & GSP_FRAMES_FP_FALLBACK)
                _allocatorFallbackSampleCount++;
              if (flags & GSP_FRAMES_LR_CALLER)
                {
                  _lrCallerSampleCount++;
                  _lrFoldReady = NO;
                }
              [self threadFor: r->tid time: r->time];
              _samplesSorted = NO;
            }
        }
      break;

    case GSP_REC_ALLOC:
    case GSP_REC_FREE:
      {
        GROW(_allocs, _allocCount, _allocCap, GSPAllocationEvent);
        GSPAllocationEvent *e = &_allocs[_allocCount];
        memset(e, 0, sizeof(*e));
        e->time = r->time;
        e->tid = r->tid;
        if (r->type == GSP_REC_ALLOC && plen >= sizeof(gsp_alloc_payload))
          {
            const gsp_alloc_payload *ap = (const gsp_alloc_payload *)p;
            e->address = ap->address;
            e->size = ap->size;
            uint32_t local = local_stack(self, ap->stack);
            if (local >= GSPAllocationStackLimit)
              {
                _allocStackOverflow = YES;
                local = 0;
              }
            e->stack = local;
            if (ap->old_address != 0)
              {
                e->isRealloc = 1;
                GROW(_reallocs, _reallocCount, _reallocCap, GSPReallocSource);
                _reallocs[_reallocCount++] = (GSPReallocSource){
                  .time = r->time, .eventIndex = _allocCount,
                  .oldAddress = ap->old_address };
              }
            if (ap->stack && e->stack == 0)
              [self addPending: _allocCount stack: ap->stack table: 0];
          }
        else if (r->type == GSP_REC_FREE && plen >= sizeof(gsp_free_payload))
          {
            e->address = ((const gsp_free_payload *)p)->address;
            e->isFree = 1;
          }
        else
          break;
        _allocCount++;
      }
      break;

    case GSP_REC_OBJC_TAG:
      if (plen >= sizeof(gsp_tag_payload))
        {
          const gsp_tag_payload *tp = (const gsp_tag_payload *)p;
          GROW(_tags, _tagCount, _tagCap, GSPTagEvent);
          _tags[_tagCount].time = r->time;
          _tags[_tagCount].address = tp->address;
          _tags[_tagCount].className = tp->class_name;
          _tags[_tagCount].reserved = 0;
          _tagCount++;
        }
      break;

    case GSP_REC_REFCOUNT:
      if (plen >= sizeof(gsp_refcount_payload))
        {
          const gsp_refcount_payload *rp = (const gsp_refcount_payload *)p;
          GROW(_refs, _refCount, _refCap, GSPRefCountEvent);
          GSPRefCountEvent *e = &_refs[_refCount];
          e->time = r->time;
          e->address = rp->address;
          e->stack = 0;
          e->tid = r->tid;
          e->kind = (int32_t)r->aux;
          e->refcount = rp->refcount;
          if (rp->stack)
            [self addPending: _refCount stack: rp->stack table: 1];
          _refCount++;
        }
      break;

    case GSP_REC_IO:
      if (plen >= sizeof(gsp_io_payload))
        {
          const gsp_io_payload *ip = (const gsp_io_payload *)p;
          GROW(_io, _ioCount, _ioCap, GSPIOEvent);
          GSPIOEvent *e = &_io[_ioCount];
          memset(e, 0, sizeof(*e));
          e->time = r->time;
          e->duration = ip->duration;
          e->result = ip->result;
          e->fd = ip->fd;
          e->name = ip->name;
          e->tid = r->tid;
          e->op = (uint16_t)r->aux;
          e->flags = ip->flags;
          if (ip->stack)
            [self addPending: _ioCount stack: ip->stack table: 2];
          _ioCount++;
          if (r->time + ip->duration > _end)
            _end = r->time + ip->duration;
        }
      break;

    case GSP_REC_SIGNPOST:
    case GSP_REC_LOG:
      if (plen >= sizeof(gsp_signpost_payload))
        {
          const gsp_signpost_payload *sp = (const gsp_signpost_payload *)p;
          size_t mlen = sp->message_length;
          if (sizeof(*sp) + mlen > plen)
            mlen = plen - sizeof(*sp);
          NSString *msg = mlen ? payload_string(p + sizeof(*sp), mlen) : @"";
          if (r->type == GSP_REC_LOG)
            {
              GSPLogMessage *m = [GSPLogMessage new];
              m.time = r->time;
              m.tid = r->tid;
              m.level = (int)r->aux;
              m.subsystemID = sp->subsystem;
              m.categoryID = sp->category;
              m.message = msg;
              [_logs addObject: m];
            }
          else
            {
              GROW(_rawSignposts, _rawCount, _rawCap, raw_signpost);
              raw_signpost *rs = &_rawSignposts[_rawCount++];
              rs->ordinal = _rawCount;
              rs->time = r->time;
              rs->spid = sp->signpost_id;
              rs->tid = r->tid;
              rs->kind = r->aux;
              rs->subsystem = sp->subsystem;
              rs->category = sp->category;
              rs->name = sp->name;
              if (mlen)
                {
                  rs->messageIndex = (uint32_t)[_messages count];
                  [_messages addObject: msg];
                }
              else
                rs->messageIndex = UINT32_MAX;
            }
        }
      break;

    case GSP_REC_LEAK_BEGIN:
      if (plen >= sizeof(gsp_leak_summary_payload))
        {
          const gsp_leak_summary_payload *lp = (const gsp_leak_summary_payload *)p;
          GSPLeakSnapshot *s = [self snapshot: r->aux];
          s.time = r->time;
          s.liveCount = lp->count;
          s.liveBytes = lp->bytes;
        }
      break;

    case GSP_REC_LEAK:
      if (plen >= sizeof(gsp_leak_payload))
        {
          const gsp_leak_payload *lp = (const gsp_leak_payload *)p;
          GSPLeak *leak = [GSPLeak new];
          leak.address = lp->address;
          leak.size = lp->size;
          leak.stack = lp->stack;   /* agent id until resolved */
          leak.className = lp->class_name
            ? [NSString stringWithFormat: @"#%u", lp->class_name] : nil;
          [[self snapshot: lp->snapshot].leaks addObject: leak];
          [_pendingLeaks addObject: leak];
        }
      break;

    case GSP_REC_LEAK_END:
      if (plen >= sizeof(gsp_leak_summary_payload))
        {
          _leakScanUnavailable = NO;
          const gsp_leak_summary_payload *lp = (const gsp_leak_summary_payload *)p;
          GSPLeakSnapshot *s = [self snapshot: r->aux];
          s.leakedBytes = lp->bytes;
          s.scanMicroseconds = lp->duration_us;
        }
      break;

    case GSP_REC_METHOD:
      if (plen > sizeof(gsp_method_payload))
        {
          const gsp_method_payload *mp = (const gsp_method_payload *)p;
          NSNumber *key = [NSNumber numberWithUnsignedLongLong: mp->imp];
          if ([_methods objectForKey: key] == nil)
            [_methods setObject: payload_string(p + sizeof(*mp), plen - sizeof(*mp))
                         forKey: key];
        }
      break;

    case GSP_REC_SELECTOR_IMAGE:
      {
        gsp_selector_image_payload d;
        if (plen < sizeof(d))
          { _selectorBadRecords++; break; }
        memcpy(&d, p, sizeof(d));
        if (d.schema != GSP_SELECTOR_SCHEMA || d.payload_bytes > plen
            || d.span_count == 0 || d.span_count > GSP_SELECTOR_SPANS_MAX
            || d.payload_bytes != sizeof(d) + d.span_count * sizeof(gsp_selector_span)
            || d.build_id_length == 0 || d.build_id_length > sizeof(d.build_id)
            || d.image == 0 || d.selectors_bytes == 0 || d.selectors_bytes % 16)
          { _selectorBadRecords++; break; }
        GSPSelectorImage *im = [GSPSelectorImage new];
        im.handle = d.image;
        im.loadBias = d.load_bias;
        im.selectorsAddress = d.selectors_vaddr;
        im.selectorsBytes = d.selectors_bytes;
        im.machine = d.machine;
        im.buildID = [NSData dataWithBytes: d.build_id length: d.build_id_length];
        NSNumber *key = [NSNumber numberWithUnsignedLongLong: d.image];
        if ([_selectorImages objectForKey: key] == nil)
          [_selectorImages setObject: im forKey: key];
      }
      break;

    case GSP_REC_SELECTOR_REF:
      {
        gsp_selector_ref_payload ref;
        if (plen < sizeof(ref))
          { _selectorBadRecords++; break; }
        memcpy(&ref, p, sizeof(ref));
        if (ref.schema != GSP_SELECTOR_SCHEMA || ref.payload_bytes != sizeof(ref)
            || (ref.prefix != '-' && ref.prefix != '+') || ref.image == 0
            || ref.reserved[0] || ref.reserved[1] || ref.reserved[2])
          { _selectorBadRecords++; break; }
        GROW(_selectorRefs, _selectorRefCount, _selectorRefCap, gsp_selector_ref_payload);
        _selectorRefs[_selectorRefCount++] = ref;
        _selectorReferences++;
      }
      break;

    case GSP_REC_ZOMBIE:
      if (plen >= sizeof(gsp_zombie_payload))
        {
          const gsp_zombie_payload *zp = (const gsp_zombie_payload *)p;
          GSPZombieEvent *z = [GSPZombieEvent new];
          z.time = r->time;
          z.tid = r->tid;
          z.address = zp->address;
          z.selector = [NSString stringWithFormat: @"#%u", zp->selector];
          z.stack = zp->stack;
          [_zombies addObject: z];
          [_pendingZombies addObject: z];
        }
      break;

    case GSP_REC_DROPPED:
      if (plen >= 8)
        {
          uint64_t d;
          memcpy(&d, p, 8);
          _dropped += d;
        }
      break;

    case GSP_REC_END:
      _clean = YES;
      break;

    case GSP_REC_DIAGNOSTIC:
      if (r->aux == GSP_DIAGNOSTIC_THREAD_STATES_UNAVAILABLE)
        {
          _threadStatesUnavailable = YES;
          _threadStatesDisabledTime = r->time;
          _threadStatesDisableReason = payload_string(p, plen);
        }
      if (r->aux == GSP_DIAGNOSTIC_LEAK_SCAN_UNAVAILABLE)
        _leakScanUnavailable = YES;
      {
        NSString *message = payload_string(p, plen);
        if ([message length] && ![_diagnostics containsObject: message])
          [_diagnostics addObject: message];
      }
      break;

    default:
      break;
    }
}

- (GSPLeakSnapshot *) snapshot: (uint32_t)ordinal
{
  for (GSPLeakSnapshot *s in _snapshots)
    if (s.ordinal == ordinal)
      return s;
  GSPLeakSnapshot *s = [GSPLeakSnapshot new];
  s.ordinal = ordinal;
  s.leaks = [NSMutableArray array];
  [_snapshots addObject: s];
  return s;
}

static int
compare_states(const void *a, const void *b)
{
  const GSPThreadStateEvent *x = a, *y = b;
  if (x->time != y->time) return x->time < y->time ? -1 : 1;
  return (x->tid > y->tid) - (x->tid < y->tid);
}

static int
compare_samples(const void *a, const void *b)
{
  const GSPSample *x = a, *y = b;
  if (x->time != y->time)
    return x->time < y->time ? -1 : 1;
  return (x->tid > y->tid) - (x->tid < y->tid);
}

static int
compare_io(const void *a, const void *b)
{
  const GSPIOEvent *x = a, *y = b;
  return (x->time > y->time) - (x->time < y->time);
}

static int
compare_refs(const void *a, const void *b)
{
  const GSPRefCountEvent *x = a, *y = b;
  return (x->time > y->time) - (x->time < y->time);
}

- (NSString *) classNameForAddress: (uint64_t)address before: (GSPTime)time
{
  NSString *name = nil;
  for (NSUInteger i = 0; i < _tagCount; i++)
    if (_tags[i].address == address && _tags[i].time <= time)
      name = [self stringForID: _tags[i].className];
  return name;
}

/* Compiled method names from selector references: the bundle's capture-time
   pool first, then the image file when it is still there with the same
   build ID.  A reference whose image or class string has not been read yet
   waits for the next pass; anything else that cannot be named is counted by
   reason, never guessed.  */
- (void) resolveSelectorReferences
{
  if (_selectorRefCount == 0)
    return;
  if (!_selectorPoolLoaded)
    {
      _selectorPool = [GSPSelectorNamePool poolForBundle:
        [_streamPath stringByDeletingLastPathComponent]];
      _selectorPoolLoaded = YES;
    }
  NSUInteger keep = 0;
  for (NSUInteger i = 0; i < _selectorRefCount; i++)
    {
      gsp_selector_ref_payload ref = _selectorRefs[i];
      GSPSelectorImage *im = [_selectorImages objectForKey:
        [NSNumber numberWithUnsignedLongLong: ref.image]];
      NSString *className = ref.class_name ? [self stringForID: ref.class_name] : @"?";
      if (im == nil || className == nil)
        {
          _selectorRefs[keep++] = ref;   /* definitions may follow uses */
          continue;
        }
      NSString *name = nil;
      GSPSelectorResolution why = GSPSelectorResolved;
      BOOL fromPool = [_selectorPool lookupBuildID: im.buildID machine: im.machine
                                            offset: ref.selector_offset
                                              name: &name reason: &why];
      if (!fromPool)
        {
          NSNumber *offset = [NSNumber numberWithUnsignedLongLong: ref.selector_offset];
          NSArray *cached = [self selectorFileResults: im
                                      offsetsFrom: i
                                         covering: offset];
          name = [[cached objectAtIndex: 0] objectForKey: offset];
          NSNumber *reason = [[cached objectAtIndex: 1] objectForKey: offset];
          why = name ? GSPSelectorResolved
            : (reason ? (GSPSelectorResolution)[reason intValue] : GSPSelectorBadOffset);
        }
      if (name)
        {
          NSNumber *key = [NSNumber numberWithUnsignedLongLong: ref.imp];
          if ([_methods objectForKey: key] == nil)
            [_methods setObject: [NSString stringWithFormat: @"%c[%@ %@]",
                                   ref.prefix, className, name]
                         forKey: key];
          if (fromPool) _selectorNamesFromPool++;
          else _selectorNamesFromImages++;
        }
      else
        {
          NSNumber *reason = [NSNumber numberWithInt: why];
          [_selectorUnresolved setObject:
            [NSNumber numberWithUnsignedInteger:
              [[_selectorUnresolved objectForKey: reason] unsignedIntegerValue] + 1]
                                  forKey: reason];
        }
    }
  _selectorRefCount = keep;
}

/* The image file's answers for this image, read once for every pending
   offset of it and again only for offsets it has not seen.  */
- (NSArray *) selectorFileResults: (GSPSelectorImage *)im
                      offsetsFrom: (NSUInteger)first
                         covering: (NSNumber *)offset
{
  NSNumber *handle = [NSNumber numberWithUnsignedLongLong: im.handle];
  NSArray *cached = [_selectorFileCache objectForKey: handle];
  if (cached && ([[cached objectAtIndex: 0] objectForKey: offset]
                 || [[cached objectAtIndex: 1] objectForKey: offset]))
    return cached;
  NSMutableDictionary *names = cached ? [cached objectAtIndex: 0] : [NSMutableDictionary dictionary];
  NSMutableDictionary *reasons = cached ? [cached objectAtIndex: 1] : [NSMutableDictionary dictionary];
  NSMutableArray *offsets = [NSMutableArray array];
  for (NSUInteger j = first; j < _selectorRefCount; j++)
    {
      NSNumber *o = [NSNumber numberWithUnsignedLongLong: _selectorRefs[j].selector_offset];
      if (_selectorRefs[j].image == im.handle && ![names objectForKey: o]
          && ![reasons objectForKey: o])
        [offsets addObject: o];
    }
  NSString *path = nil;
  for (GSPImage *image in _images)
    if (image.base == im.loadBias && [image.buildID isEqual: im.buildID])
      path = image.path;
  if (path == nil)
    {
      /* The image record may still be on its way: answer, don't cache.  */
      NSMutableDictionary *missing = [NSMutableDictionary dictionary];
      for (NSNumber *o in offsets)
        [missing setObject: [NSNumber numberWithInt: GSPSelectorNoImageRecord] forKey: o];
      return [NSArray arrayWithObjects: names, missing, nil];
    }
  GSPSelectorResolveFile(path, im, offsets, names, reasons, NULL);
  cached = [NSArray arrayWithObjects: names, reasons, nil];
  [_selectorFileCache setObject: cached forKey: handle];
  return cached;
}

/* A realloc source follows its event through the event sort: before it,
   each realloc event's size is swapped with its source's index (the size
   waits in the source's time); after it, each realloc event, in sorted
   order, takes its size back and its source moves to the event's rank
   among the reallocs, with the event's index.  Every eventIndex is the
   event's current position, so a later sort starts the same way.  */
- (void) stashReallocSources
{
  /* Stash invariant: from here until -matchReallocSources gives them
     back, every isRealloc event's size is its source's index, and its real
     size is in that source's time.  No event is read meanwhile except by
     the sort and the match; if either fails, the process is poisoned (or
     the first read fails), so a stashed index is never read as a size.  */
  for (NSUInteger k = 0; k < _reallocCount; k++)
    {
      GSPAllocationEvent *e = &_allocs[_reallocs[k].eventIndex];
      _reallocs[k].time = e->size;
      e->size = k;
    }
}

- (void) matchReallocSources
{
  if (_reallocCount == 0)
    return;
  GSPTraceGrowingTable = "realloc sources";
  GSPReallocSource *sorted = GSPTraceGrowRealloc(NULL, _reallocCount * sizeof(GSPReallocSource));
  if (sorted == NULL)
    {
      /* The sizes stay stashed, but a poisoned process is never read.  */
      [self poison];
      return;
    }
  NSUInteger rank = 0;
  BOOL bad = NO;
  for (NSUInteger i = 0; i < _allocCount; i++)
    if (_allocs[i].isRealloc)
      {
        /* The restore (see the stash invariant in -stashReallocSources):
           the event's size holds its source's index; give the event its
           size back and the source the event's time and position.  A
           missing, repeated or out-of-range index poisons the process.  */
        uint64_t k = _allocs[i].size;
        if (k >= _reallocCount || rank >= _reallocCount)
          { bad = YES; break; }
        _allocs[i].size = _reallocs[k].time;
        sorted[rank++] = (GSPReallocSource){ .time = _allocs[i].time,
          .eventIndex = i, .oldAddress = _reallocs[k].oldAddress };
      }
  if (GSPTraceSkewReallocSource && rank > 0)
    bad = YES;
  free(_reallocs);
  _reallocs = sorted;
  _reallocCap = _reallocCount;
  if (bad || rank != _reallocCount)
    [self poison];
}

- (void) resolve
{
  NSUInteger keep = 0;

  /* Samples are about to be extended and re-sorted: put back raw LR stacks
     while _lrRaw still matches their order; the next access folds again. */
  [self restoreLeafCallers];

  /* Blocked records reference cached agent stack IDs. Defer unresolved
     definitions without keeping indices into the sample array (which sorts). */
  NSUInteger blockedKeep = 0;
  for (NSUInteger i = 0; i < _blockedCount; i++)
    {
      raw_blocked *raw = &_blocked[i];
      uint32_t local = local_stack(self, raw->payload.stack);
      if (raw->payload.stack && !local)
        { _blocked[blockedKeep++] = *raw; continue; }
      NSUInteger frames = 0;
      [_stacks framesForStack: local count: &frames];
      if (raw->payload.flags == GSP_BLOCKED_PARTIAL && frames > 1) continue;
      if (_metadataCount >= UINT32_MAX) continue;
      GROW(_sampleMetadata, _metadataCount, _metadataCap, GSPSampleMetadata);
      _sampleMetadata[_metadataCount++] = (GSPSampleMetadata){
        .flags = raw->payload.flags, .durationNS = raw->payload.duration_ns,
        .waitKind = raw->payload.wait_kind, .syscallNumber = raw->payload.syscall_nr };
      GROW(_samples, _sampleCount, _sampleCap, GSPSample);
      _samples[_sampleCount++] = (GSPSample){ .time = raw->time, .tid = raw->tid,
        .stack = local, .kind = GSP_SAMPLE_BLOCKED, .weight = 1,
        .reserved = (uint32_t)_metadataCount };
      _samplesSorted = NO;
    }
  _blockedCount = blockedKeep;
  /* stack references */
  for (NSUInteger i = 0; i < _pendingCount; i++)
    {
      pending_ref *pr = &_pending[i];
      uint32_t local = local_stack(self, pr->agentStack);
      if (local == 0)
        {
          _pending[keep++] = *pr;
          continue;
        }
      if (pr->table == 0 && pr->index < _allocCount)
        {
          if (local >= GSPAllocationStackLimit)
            _allocStackOverflow = YES;
          else
            _allocs[pr->index].stack = local;
        }
      else if (pr->table == 1 && pr->index < _refCount)
        _refs[pr->index].stack = local;
      else if (pr->table == 2 && pr->index < _ioCount)
        _io[pr->index].stack = local;
    }
  _pendingCount = keep;
  if (_pendingCount == 0)
    {
      free(_pending);
      _pending = NULL;
      _pendingCap = 0;
    }

  /* Allocation events are in ring order per thread; sort by time while
     keeping each thread's order (see GSP_DEFINE_RUN_SORT). A second full
     event array would cost 32 bytes per event; the index array costs 4
     (8 on 64-bit from 2^32 events on).  */
  if (_allocCount > 1)
    {
      /* Pending indices point into the unsorted array; resolve first,
         unresolved references (rare) are dropped.  */
      _pendingCount = 0;
      /* If the sort raises (its scratch), the stashed sizes stay: the
         read fails, or a reload poisons the process, so they are never
         read.  */
      [self stashReallocSources];
      if (GSPTraceSortIndexWidth(_allocCount) == sizeof(uint32_t))
        alloc_sort_narrow(_allocs, _allocCount, "sort scratch", @"allocation events");
      else
        alloc_sort_wide(_allocs, _allocCount, "sort scratch", @"allocation events");
    }
  else
    [self stashReallocSources];
  [self matchReallocSources];
  /* Tags too come in per-thread runs; qsort's merge sort copied the whole
     table (24 bytes a tag).  */
  if (GSPTraceSortIndexWidth(_tagCount) == sizeof(uint32_t))
    tag_sort_narrow(_tags, _tagCount, "tag sort scratch", @"tag events");
  else
    tag_sort_wide(_tags, _tagCount, "tag sort scratch", @"tag events");
  if (_refCount > 1)
    qsort(_refs, _refCount, sizeof(GSPRefCountEvent), compare_refs);
  if (_ioCount > 1)
    qsort(_io, _ioCount, sizeof(GSPIOEvent), compare_io);

  if (!_samplesSorted && _sampleCount > 1)
    qsort(_samples, _sampleCount, sizeof(GSPSample), compare_samples);
  _samplesSorted = YES;
  if (_threadStateCount > 1)
    qsort(_threadStates, _threadStateCount, sizeof(GSPThreadStateEvent), compare_states);

  /* leaks */
  NSMutableArray *stillPending = [NSMutableArray array];
  for (GSPLeak *leak in _pendingLeaks)
    {
      uint32_t local = local_stack(self, leak.stack);
      if (leak.stack != 0 && local == 0)
        {
          [stillPending addObject: leak];
          continue;
        }
      leak.stack = local;
      if ([leak.className hasPrefix: @"#"])
        leak.className = [self stringForID:
          (uint32_t)[[leak.className substringFromIndex: 1] intValue]];
    }
  _pendingLeaks = stillPending;
  [_snapshots sortUsingComparator: ^NSComparisonResult(GSPLeakSnapshot *a,
                                                       GSPLeakSnapshot *b) {
    return a.ordinal < b.ordinal ? NSOrderedAscending
      : (a.ordinal > b.ordinal ? NSOrderedDescending : NSOrderedSame);
  }];

  [self resolveSelectorReferences];

  /* zombies */
  stillPending = [NSMutableArray array];
  for (GSPZombieEvent *z in _pendingZombies)
    {
      uint32_t local = local_stack(self, z.stack);
      if (z.stack != 0 && local == 0)
        {
          [stillPending addObject: z];
          continue;
        }
      z.stack = local;
      if ([z.selector hasPrefix: @"#"])
        z.selector = [self stringForID:
          (uint32_t)[[z.selector substringFromIndex: 1] intValue]];
      z.className = [self classNameForAddress: z.address before: z.time];
    }
  _pendingZombies = stillPending;

  /* logs */
  for (GSPLogMessage *m in _logs)
    {
      if (m.subsystem == nil)
        m.subsystem = [self stringForID: m.subsystemID] ?: @"";
      if (m.category == nil)
        m.category = [self stringForID: m.categoryID] ?: @"";
    }
  [_logs sortUsingComparator: ^NSComparisonResult(GSPLogMessage *a, GSPLogMessage *b) {
    return a.time < b.time ? NSOrderedAscending
      : (a.time > b.time ? NSOrderedDescending : NSOrderedSame);
  }];

  [self matchSignposts];
  [_images sortUsingComparator: ^NSComparisonResult(GSPImage *a, GSPImage *b) {
    return a.start < b.start ? NSOrderedAscending
      : (a.start > b.start ? NSOrderedDescending : NSOrderedSame);
  }];
  [_symbolicator invalidate];
  _lrFoldReady = NO;
  if (_clean)
    [self compactFinishedTables];
}

/* A stream that has read END does not grow again: drop the spare capacity
   that doubling left, once, in the pass that read END (resolve runs again
   only when a pass takes records, and a finished stream takes none).
   Consumers already re-read tables after a reload that changed them.
   Compacted: the allocation, tag, reference-count, I/O, sample, sample
   metadata and thread-state tables, raw signposts, and what is left of
   the pending stack references, blocked records and selector references
   (usually nothing, so freed). Not compacted: the agent stack map
   (indexed by id), the leaf-caller copy (already count-sized) and the
   stack table's own storage.  */
- (void) compactFinishedTables
{
  COMPACT(_allocs, _allocCount, _allocCap, GSPAllocationEvent);
  COMPACT(_reallocs, _reallocCount, _reallocCap, GSPReallocSource);
  COMPACT(_tags, _tagCount, _tagCap, GSPTagEvent);
  COMPACT(_refs, _refCount, _refCap, GSPRefCountEvent);
  COMPACT(_io, _ioCount, _ioCap, GSPIOEvent);
  COMPACT(_samples, _sampleCount, _sampleCap, GSPSample);
  COMPACT(_sampleMetadata, _metadataCount, _metadataCap, GSPSampleMetadata);
  COMPACT(_threadStates, _threadStateCount, _threadStateCap, GSPThreadStateEvent);
  COMPACT(_rawSignposts, _rawCount, _rawCap, raw_signpost);
  COMPACT(_pending, _pendingCount, _pendingCap, pending_ref);
  COMPACT(_blocked, _blockedCount, _blockedCap, raw_blocked);
  COMPACT(_selectorRefs, _selectorRefCount, _selectorRefCap, gsp_selector_ref_payload);
}

/* For tests: a table's capacity in elements, by the name of its type.  */
NSUInteger
GSPProcessTableCapacity(GSPProcess *p, const char *table)
{
  struct { const char *name; NSUInteger cap; } caps[] = {
    { "GSPAllocationEvent", p->_allocCap }, { "GSPTagEvent", p->_tagCap },
    { "GSPReallocSource", p->_reallocCap },
    { "GSPRefCountEvent", p->_refCap }, { "GSPIOEvent", p->_ioCap },
    { "GSPSample", p->_sampleCap }, { "GSPSampleMetadata", p->_metadataCap },
    { "GSPThreadStateEvent", p->_threadStateCap }, { "raw_signpost", p->_rawCap },
    { "pending_ref", p->_pendingCap }, { "raw_blocked", p->_blockedCap },
    { "gsp_selector_ref_payload", p->_selectorRefCap },
  };
  for (unsigned i = 0; i < sizeof(caps) / sizeof(caps[0]); i++)
    if (strcmp(caps[i].name, table) == 0)
      return caps[i].cap;
  return NSNotFound;
}

static int
compare_raw_signposts(const void *a, const void *b)
{
  const raw_signpost *x = a, *y = b;
  if (x->time != y->time)
    return x->time < y->time ? -1 : 1;
  /* Preserve file order: a zero-duration begin/end pair must still match. */
  return x->ordinal < y->ordinal ? -1 : x->ordinal > y->ordinal;
}

- (void) matchSignposts
{
  NSMutableDictionary *open = [NSMutableDictionary dictionary];
  NSMutableArray *result = [NSMutableArray array];
  [_unmatchedSignpostEnds removeAllObjects];

  if (_rawCount > 1)
    qsort(_rawSignposts, _rawCount, sizeof(raw_signpost), compare_raw_signposts);
  for (NSUInteger i = 0; i < _rawCount; i++)
    {
      raw_signpost *r = &_rawSignposts[i];
      NSString *msg = r->messageIndex == UINT32_MAX ? nil
        : [_messages objectAtIndex: r->messageIndex];
      NSString *key = [NSString stringWithFormat: @"%u/%u/%u/%llu",
        r->subsystem, r->category, r->name, (unsigned long long)r->spid];

      if (r->kind == GSP_SIGNPOST_EVENT)
        {
          GSPSignpost *s = [self signpostFrom: r];
          s.isEvent = YES;
          s.endTime = r->time;
          s.beginMessage = msg;
          [result addObject: s];
        }
      else if (r->kind == GSP_SIGNPOST_BEGIN)
        {
          GSPSignpost *s = [self signpostFrom: r];
          s.beginMessage = msg;
          s.isOpen = YES;
          s.endTime = _end;
          NSMutableArray *stack = [open objectForKey: key];
          if (stack == nil)
            {
              stack = [NSMutableArray array];
              [open setObject: stack forKey: key];
            }
          [stack addObject: s];
          [result addObject: s];
        }
      else
        {
          NSMutableArray *stack = [open objectForKey: key];
          GSPSignpost *s = [stack lastObject];
          if (s == nil)
            {
              GSPSignpost *unmatched = [self signpostFrom: r];
              unmatched.endTime = r->time;
              unmatched.endMessage = msg;
              [_unmatchedSignpostEnds addObject: unmatched];
              continue;
            }
          [stack removeLastObject];
          s.endTime = r->time;
          s.endMessage = msg;
          s.isOpen = NO;
        }
    }
  [_signposts setArray: result];
}

- (GSPSignpost *) signpostFrom: (raw_signpost *)r
{
  GSPSignpost *s = [GSPSignpost new];
  s.subsystem = [self stringForID: r->subsystem] ?: @"";
  s.category = [self stringForID: r->category] ?: @"";
  s.name = [self stringForID: r->name] ?: @"";
  s.signpostID = r->spid;
  s.tid = r->tid;
  s.beginTime = r->time;
  return s;
}

- (GSPProcess *) parseMore: (NSError **)error
{
  const uint8_t *bytes = NULL;
  NSUInteger length = 0;
  BOOL ok = NO;

  /* Reading on from where a failed read stopped would build on half
     extended tables; and once END was seen it would report success
     without reading at all.  */
  if (_poisoned)
    {
      if (error)
        *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 6
          userInfo: [NSDictionary dictionaryWithObject:
            [NSString stringWithFormat: @"%@ could not be read completely; reopen the trace",
                      _streamPath]
                                                forKey: NSLocalizedDescriptionKey]];
      return nil;
    }
#if defined(_WIN32)
  NSData *data = [NSData dataWithContentsOfMappedFile: _streamPath];

  if (data != nil)
    {
      bytes = [data bytes];
      length = [data length];
      ok = YES;
    }
#else
  /* Mapped here rather than with NSData: libs-base can't map a file of
     2 GiB or more and reads it all into memory instead.  */
  void *map = NULL;
  int fd = open([_streamPath fileSystemRepresentation], O_RDONLY);
  struct stat st;

  if (fd >= 0 && fstat(fd, &st) == 0)
    {
      length = (NSUInteger)st.st_size;
      if (length == 0)
        ok = YES;
      else
        {
          map = mmap(NULL, length, PROT_READ, MAP_SHARED, fd, 0);
          if (map != MAP_FAILED)
            {
              bytes = map;
              ok = YES;
              /* Read once, front to back; a hint, so a failure is ignored.  */
              (void)madvise(map, length, MADV_SEQUENTIAL);
            }
          else
            map = NULL;
        }
    }
  if (fd >= 0)
    close(fd);
#endif

  if (!ok)
    {
      if (error)
        *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 1
          userInfo: [NSDictionary dictionaryWithObject:
            [NSString stringWithFormat: @"Cannot read %@", _streamPath]
                                                forKey: NSLocalizedDescriptionKey]];
      return nil;
    }
  GSPProcess *process = self;
  /* Parsing, or the replacement process for a new epoch, raises
     NSMallocException when it runs out of memory; the mapping is
     released either way.  */
  @try
    {
      if (_haveHeader && length >= GSP_FILE_HEADER_V1_SIZE)
        {
          const gsp_file_header *header = (const gsp_file_header *)bytes;
          if (memcmp(header->magic, GSP_MAGIC, 8) == 0
              && header->version == GSP_FORMAT_VERSION
              && (header->start_ns != _start || header->pid != (uint32_t)_pid))
            process = [[GSPProcess alloc] initWithPath: _streamPath];
        }
#if !defined(_WIN32)
      process->_releaseBase = map;
#endif
      ok = [process parseBytes: bytes length: length error: error];
    }
  @catch (NSException *e)
    {
      /* A replacement for a new epoch is poisoned and dropped; this
         process was not changed by it.  */
      [process poison];
      @throw e;
    }
  @finally
    {
#if !defined(_WIN32)
      process->_releaseBase = NULL;
      if (map != NULL)
        munmap(map, length);
#endif
    }
  return ok ? process : nil;
}

- (BOOL) parseBytes: (const uint8_t *)bytes length: (NSUInteger)length
              error: (NSError **)error
{
  if (!_haveHeader)
    {
      const gsp_file_header *h = (const gsp_file_header *)bytes;
      if (length < GSP_FILE_HEADER_V1_SIZE || h->header_size < GSP_FILE_HEADER_V1_SIZE
          || h->header_size > length || memcmp(h->magic, GSP_MAGIC, 8) != 0
          || h->version != GSP_FORMAT_VERSION)
        {
          if (error)
            *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 2
              userInfo: [NSDictionary dictionaryWithObject:
                [NSString stringWithFormat: @"%@ is not a supported event stream",
                          _streamPath]
                                                    forKey: NSLocalizedDescriptionKey]];
          return NO;
        }
      _pid = (int)h->pid;
      _ppid = (int)h->ppid;
      _start = h->start_ns;
      _startRealtime = h->start_realtime_ns;
      _end = h->start_ns;
      _interval = h->sample_interval_us;
      _wallInterval = h->wall_interval_us;
      _stateInterval = h->header_size >= sizeof(gsp_file_header)
        ? h->thread_state_interval_us : 0;
      _fromPerf = (h->flags & GSP_STREAM_FROM_PERF) != 0;
      _allocatorFallbackRecorded = (h->flags & GSP_STREAM_ALLOCATOR_FALLBACK) != 0;
      _lrCallerRecorded = (h->flags & GSP_STREAM_LR_CALLER) != 0;
      _blockedEnabled = (h->flags & GSP_STREAM_BLOCKED_STACKS) != 0;
      _blockedBudgetRecorded = _blockedEnabled && h->header_size >= sizeof(gsp_file_header)
        && (h->flags & GSP_STREAM_BLOCKED_BUDGET) != 0;
      _blockedBudget = _blockedBudgetRecorded ? h->blocked_unwind_budget : 0;
      _exe = payload_string((const uint8_t *)h->exe, sizeof(h->exe));
      _offset = h->header_size;
      _haveHeader = YES;
    }

  /* END seals an epoch. This also keeps finished-event pointers held by
     compact analyses stable. A different header creates a fresh process in
     parseMore:, including when the previous epoch was already finished. */
  if (_clean) return YES;
  unsigned long long before = _offset;
#if !defined(_WIN32)
  _released = 0;
#endif
  /* One record is one call: look the method up once, not per record.  */
  SEL handleSel = @selector(handleRecord:payload:length:);
  void (*handle)(__unsafe_unretained id, SEL, const gsp_record *,
                 const uint8_t *, size_t)
    = (void (*)(__unsafe_unretained id, SEL, const gsp_record *,
                const uint8_t *, size_t))
      [self methodForSelector: handleSel];
  while (_offset + sizeof(gsp_record) <= length)
    {
      const gsp_record *r = (const gsp_record *)(bytes + _offset);
      if (r->size < sizeof(gsp_record) || (r->size & 7) != 0)
        break;   /* corrupt: stop here */
      if (_offset + r->size > length)
        break;   /* record still being written */
      NSString *corruption = record_corruption(r, r->size - sizeof(gsp_record));
      if (corruption != nil)
        {
          if (error)
            *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 5
              userInfo: [NSDictionary dictionaryWithObject:
                [NSString stringWithFormat: @"%@ is corrupt: %@",
                          _streamPath, corruption]
                                                    forKey: NSLocalizedDescriptionKey]];
          /* Records already taken in this pass are not resolved.  */
          if (_offset != before)
            [self poison];
          return NO;
        }
      handle(self, handleSel, r, (const uint8_t *)(r + 1),
             r->size - sizeof(gsp_record));
      _offset += r->size;
#if !defined(_WIN32)
      if (_releaseBase != NULL && _offset - _released >= GSPTraceReleaseWindow)
        gsp_release_parsed(_releaseBase, &_released, _offset);
#endif
    }
  if (_offset != before)
    {
      [self resolve];
      _changed = YES;
    }
  if (_allocStackOverflow)
    {
      if (error)
        *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 5
          userInfo: [NSDictionary dictionaryWithObject:
            [NSString stringWithFormat:
              @"%@ has more stacks than allocation events can refer to (%u)",
              _streamPath, GSPAllocationStackLimit]
                                                forKey: NSLocalizedDescriptionKey]];
      [self poison];
      return NO;
    }
  return YES;
}

@end

@implementation GSPTrace
{
  BOOL _changed;
  BOOL _poisoned;
  NSString *_path;
  NSDictionary *_info;
  NSMutableArray *_processes;
}

+ (instancetype) traceWithPath: (NSString *)path error: (NSError **)error
{
  GSPTrace *t = [self new];
  t->_path = [path copy];
  t->_processes = [NSMutableArray array];
  if (![t reload: error])
    return nil;
  return t;
}

- (BOOL) reload: (NSError **)error
{
  NSFileManager *fm = [NSFileManager defaultManager];
  BOOL isDir = NO;
  NSUInteger processCount = [_processes count];

  if (_poisoned)
    {
      if (error)
        *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 6
          userInfo: [NSDictionary dictionaryWithObject:
            [NSString stringWithFormat: @"%@ could not be read completely; reopen the trace",
                      _path]
                                                forKey: NSLocalizedDescriptionKey]];
      return NO;
    }

  for (GSPProcess *p in _processes)
    p->_changed = NO;

  if (![fm fileExistsAtPath: _path isDirectory: &isDir] || !isDir)
    {
      if (error)
        *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 3
          userInfo: [NSDictionary dictionaryWithObject:
            [NSString stringWithFormat: @"%@ is not a trace bundle", _path]
                                                forKey: NSLocalizedDescriptionKey]];
      return NO;
    }
  NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
    [_path stringByAppendingPathComponent: @"Info.plist"]];
  _info = info ? info : [NSDictionary dictionary];

  NSArray *names = [[fm contentsOfDirectoryAtPath: _path error: NULL]
    sortedArrayUsingSelector: @selector(compare:)];
  for (NSString *name in names)
    {
      if (![name hasPrefix: @"events-"] || ![name hasSuffix: @".bin"])
        continue;
      NSString *full = [_path stringByAppendingPathComponent: name];
      GSPProcess *proc = nil;
      for (GSPProcess *p in _processes)
        if ([[p streamPath] isEqual: full])
          proc = p;
      BOOL isNew = proc == nil;
      if (isNew)
        proc = [[GSPProcess alloc] initWithPath: full];
      GSPProcess *parsed = nil;
      /* A process whose read fails part way poisons the trace: it is not
         read again, and changedOnLastReload stays YES.  */
      @try
        {
          parsed = [proc parseMore: error];
        }
      @catch (NSException *e)
        {
          _poisoned = YES;
          _changed = YES;
          @throw e;
        }
      if (parsed == nil)
        {
          if (proc.poisoned)
            {
              _poisoned = YES;
              _changed = YES;
            }
          return NO;
        }
      if (isNew)
        [_processes addObject: parsed];
      else if (parsed != proc)
        {
          [_processes replaceObjectAtIndex: [_processes indexOfObjectIdenticalTo: proc]
                                withObject: parsed];
          parsed->_changed = YES;
        }
    }
  _changed = [_processes count] != processCount;
  for (GSPProcess *p in _processes)
    _changed |= p->_changed;
  if ([_processes count] == 0)
    {
      if (error)
        *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 4
          userInfo: [NSDictionary dictionaryWithObject:
            [NSString stringWithFormat: @"%@ contains no recorded processes", _path]
                                                forKey: NSLocalizedDescriptionKey]];
      return NO;
    }
  return YES;
}

- (NSString *) path { return _path; }
- (BOOL) changedOnLastReload { return _changed || _poisoned; }
- (BOOL) isPoisoned { return _poisoned; }
- (NSDictionary *) info { return _info; }
- (NSString *) machine
{
  id arch = [_info objectForKey: @"TargetArchitecture"];   /* v0.1.11+ */
  if ([arch isKindOfClass: [NSString class]] && [arch length])
    return arch;
  /* Older traces: the recording host's uname -m, the last word of Host.
     Right for the native targets those recorders supported. */
  id host = [_info objectForKey: @"Host"];
  if (![host isKindOfClass: [NSString class]])
    return nil;
  NSString *last = [[host componentsSeparatedByString: @" "] lastObject];
  return [last length] ? last : nil;
}
- (NSArray *) processes { return _processes; }

- (GSPProcess *) processWithPID: (int)pid
{
  for (GSPProcess *p in _processes)
    if (p.pid == pid)
      return p;
  return nil;
}

- (GSPProcess *) targetProcess
{
  id pid = [_info objectForKey: @"TargetPID"];
  GSPProcess *p = pid ? [self processWithPID: [pid intValue]] : nil;
  if (p != nil)
    return p;
  GSPProcess *best = nil;
  for (GSPProcess *q in _processes)
    if (best == nil || q.startTime < best.startTime)
      best = q;
  return best;
}

- (GSPTime) startTime
{
  GSPTime t = UINT64_MAX;
  for (GSPProcess *p in _processes)
    if (p.startTime < t)
      t = p.startTime;
  return t == UINT64_MAX ? 0 : t;
}

- (GSPTime) endTime
{
  GSPTime t = 0;
  for (GSPProcess *p in _processes)
    if (p.endTime > t)
      t = p.endTime;
  return t;
}

- (NSTimeInterval) duration
{
  GSPTime s = [self startTime], e = [self endTime];
  return e > s ? (double)(e - s) / 1e9 : 0;
}

- (NSDate *) startDate
{
  id d = [_info objectForKey: @"StartDate"];
  if ([d isKindOfClass: [NSDate class]])
    return d;
  return nil;
}

- (NSString *) templateName
{
  return [_info objectForKey: @"Template"];
}

- (NSArray *) instrumentIdentifiers
{
  NSArray *a = [_info objectForKey: @"Instruments"];
  return a ? a : [NSArray array];
}

- (NSArray *) qualityWarningsIncludingIncomplete: (BOOL)includeIncomplete
{
  NSMutableArray *warnings = [NSMutableArray array];
  if (includeIncomplete && [[_info objectForKey: @"CaptureStatus"] isEqual: @"incomplete"])
    [warnings addObject: [_info objectForKey: @"CaptureError"] ?: @"Recording incomplete."];
  else if (includeIncomplete && [_info objectForKey: @"MinimumFreeBytes"]
           && [[_info objectForKey: @"Recording"] boolValue])
    [warnings addObject: @"Recorder completion was not verified: trace metadata was not finalized."];
  for (GSPProcess *p in self.processes)
    {
      if (includeIncomplete && !p.finishedCleanly)
        [warnings addObject: [NSString stringWithFormat:
          @"Process %d: recording incomplete.", p.pid]];
      if (p.droppedSamples)
        [warnings addObject: [NSString stringWithFormat:
          @"Process %d: %llu samples dropped.", p.pid,
          (unsigned long long)p.droppedSamples]];
      for (NSString *message in p.diagnostics)
        [warnings addObject: [NSString stringWithFormat: @"Process %d: %@", p.pid, message]];
    }
  return warnings;
}

- (BOOL) copyToPath: (NSString *)path error: (NSError **)error
{
  return [GSPTrace copyBundleAtPath: self.path toPath: path error: error];
}

+ (BOOL) copyBundleAtPath: (NSString *)sourcePath toPath: (NSString *)path
                    error: (NSError **)error
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *source = [[sourcePath stringByStandardizingPath] stringByResolvingSymlinksInPath];
  NSString *dest = [[path stringByStandardizingPath] stringByResolvingSymlinksInPath];
  if ([source isEqual: dest])
    return YES;
  /* Never recursively copy into ourselves, or replace an ancestor. */
  if (![dest isAbsolutePath]
      || [dest hasPrefix: [source stringByAppendingString: @"/"]]
      || [source hasPrefix: [dest stringByAppendingString: @"/"]])
    {
      if (error)
        *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 3 userInfo:
          [NSDictionary dictionaryWithObject: @"Choose a destination outside the source trace."
                                      forKey: NSLocalizedDescriptionKey]];
      return NO;
    }
  NSString *parent = [dest stringByDeletingLastPathComponent];
  NSString *token = [[NSProcessInfo processInfo] globallyUniqueString];
  NSString *stage = [parent stringByAppendingPathComponent:
    [@".gstrace-save-" stringByAppendingString: token]];
  NSString *backup = [stage stringByAppendingString: @"-previous"];
  if (![fm copyItemAtPath: source toPath: stage error: error])
    {
      [fm removeItemAtPath: stage error: NULL];
      return NO;
    }
  BOOL replaced = [fm fileExistsAtPath: dest];
  if (replaced && ![fm moveItemAtPath: dest toPath: backup error: error])
    {
      [fm removeItemAtPath: stage error: NULL];
      return NO;
    }
  if (![fm moveItemAtPath: stage toPath: dest error: error])
    {
      if (replaced && ![fm moveItemAtPath: backup toPath: dest error: NULL] && error)
        *error = [NSError errorWithDomain: GSPTraceErrorDomain code: 4 userInfo:
          [NSDictionary dictionaryWithObject: [NSString stringWithFormat:
            @"Cannot finish saving. The previous trace is preserved at %@.", backup]
                                      forKey: NSLocalizedDescriptionKey]];
      [fm removeItemAtPath: stage error: NULL];
      return NO;
    }
  if (replaced)
    [fm removeItemAtPath: backup error: NULL];
  return YES;
}

- (double) relativeTime: (GSPTime)time
{
  GSPTime s = [self startTime];
  if (time < s)
    return -(double)(s - time) / 1e9;
  return (double)(time - s) / 1e9;
}

- (GSPTime) absoluteTime: (double)seconds
{
  double t = (double)[self startTime] + seconds * 1e9;
  return t < 0 ? 0 : (GSPTime)t;
}

@end
