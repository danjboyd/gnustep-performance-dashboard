/* SPDX-License-Identifier: LGPL-2.1-or-later */
#import "GSPAnalysis.h"
#import "GSPCallTree.h"
#import "GSPStackTable.h"
#import "GSPSymbolicator.h"

#include <GSPerformance/gsp_format.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

NSString *
GSPFormatDuration(double seconds)
{
  if (seconds >= 60)
    return [NSString stringWithFormat: @"%d:%05.2f min", (int)(seconds / 60),
                     fmod(seconds, 60)];
  if (seconds >= 1)
    return [NSString stringWithFormat: @"%.2f s", seconds];
  if (seconds >= 0.001)
    return [NSString stringWithFormat: @"%.2f ms", seconds * 1e3];
  return [NSString stringWithFormat: @"%.2f µs", seconds * 1e6];
}

NSString *
GSPFormatCPUSampleSummary(double cpuSeconds, uint64_t weightTicks, uint64_t samples)
{
  NSString *summary = [NSString stringWithFormat: @"%@ of CPU time in %llu %@",
    GSPFormatDuration(cpuSeconds), (unsigned long long)samples,
    samples == 1 ? @"sample" : @"samples"];
  if (weightTicks <= samples)
    return summary;
  uint64_t missed = weightTicks - samples;
  return [NSString stringWithFormat: @"%@, which also count %llu missed timer %@",
    summary, (unsigned long long)missed, missed == 1 ? @"tick" : @"ticks"];
}

/* ------------------------------------------------------------------ */
/* Hangs                                                               */

@implementation GSPHang
- (double) duration
{
  return (double)(_endTime - _startTime) / 1e9;
}
- (NSString *) severityName
{
  switch (_severity)
    {
    case GSPHangMicrohang: return @"Microhang";
    case GSPHangHang: return @"Hang";
    default: return @"Severe Hang";
    }
}
@end

const NSUInteger GSPHangBreakdownTopCount = 5;

@implementation GSPHangBreakdown
- (instancetype) initWithTree: (GSPCallTree *)tree bySelf: (NSArray *)bySelf
                      byTotal: (NSArray *)byTotal common: (NSArray *)common
                       thread: (uint32_t)thread from: (double)from to: (double)to
{
  if ((self = [super init]) != nil)
    {
      _tree = tree;
      _sampleCount = tree.totalWeight;
      _bySelf = bySelf;
      _byTotal = byTotal;
      _commonCallers = common;
      _commonCallerCount = [common count];
      _thread = thread;
      _rangeFrom = from;
      _rangeTo = to;
    }
  return self;
}

- (double) shareOfWeight: (uint64_t)weight
{
  return _sampleCount ? (double)weight / (double)_sampleCount : 0.0;
}
@end

@implementation GSPHangAnalysis
{
  GSPProcess *_process;
  NSMutableArray *_hangs;
  NSMutableDictionary *_idleCache;
  BOOL _runLoop, _hasWall;
  uint32_t _mainTid;
}

static NSSet *
wait_symbols(void)
{
  static NSSet *set;
  if (set == nil)
    set = [NSSet setWithObjects: @"poll", @"ppoll", @"epoll_wait", @"epoll_pwait",
            @"epoll_pwait2", @"select", @"pselect", @"pselect6", @"syscall",
            @"WaitForMultipleObjects", @"WaitForMultipleObjectsEx",
            @"MsgWaitForMultipleObjects", @"MsgWaitForMultipleObjectsEx",
            @"GetMessageW", @"GetMessageA", @"NtWaitForMultipleObjects",
            @"NtUserMsgWaitForMultipleObjectsEx", @"ZwUserMsgWaitForMultipleObjectsEx",
            @"NtUserGetMessage", @"ZwUserGetMessage",
            @"NtUserWaitMessage", @"ZwUserWaitMessage",
            @"NtUserPeekMessage", @"ZwUserPeekMessage", nil];
  return set;
}

static NSString *
base_symbol(NSString *name)
{
  if ([name hasPrefix: @"__GI_"])
    name = [name substringFromIndex: 5];
  while ([name hasPrefix: @"_"])
    name = [name substringFromIndex: 1];
  NSRange at = [name rangeOfString: @"@"];
  if (at.location != NSNotFound)
    name = [name substringToIndex: at.location];
  return name;
}

- (BOOL) isIdleStack: (uint32_t)stack
{
  NSNumber *key = [NSNumber numberWithUnsignedInt: stack];
  NSNumber *cached = [_idleCache objectForKey: key];
  if (cached != nil)
    return [cached boolValue];

  NSUInteger n;
  const uint64_t *f = [_process.stacks framesForStack: stack count: &n];
  GSPSymbolicator *sym = _process.symbolicator;
  BOOL waiting = NO, inRunLoop = NO;

  for (NSUInteger i = 0; i < n; i++)
    {
      NSString *name = [sym symbolForFrame: f[i] index: i].name;
      if (i < 5 && [wait_symbols() containsObject: base_symbol(name)])
        waiting = YES;
      if ([name rangeOfString: @"RunLoop"].location != NSNotFound
          || [name rangeOfString: @"runMode:"].location != NSNotFound
          || [name rangeOfString: @"nextEventMatchingMask"].location != NSNotFound)
        inRunLoop = YES;
    }
  BOOL idle = waiting && inRunLoop;
  [_idleCache setObject: [NSNumber numberWithBool: idle] forKey: key];
  return idle;
}

- (instancetype) initWithProcess: (GSPProcess *)process thresholdSeconds: (double)threshold
{
  if ((self = [super init]) == nil)
    return nil;
  _process = process;
  _hangs = [NSMutableArray array];
  _idleCache = [NSMutableDictionary dictionary];
  _mainTid = process.mainThread ? process.mainThread.tid : (uint32_t)process.pid;

  const GSPSample *s = process.samples;
  NSUInteger n = process.sampleCount;
  GSPTime interval = (GSPTime)(process.wallIntervalMicroseconds
                               ? process.wallIntervalMicroseconds : 10000) * 1000;
  GSPTime gap = interval * 4;
  __block GSPTime runStart = 0, runLast = 0;
  __block NSUInteger runSamples = 0;
  __block NSMutableDictionary *runStacks = nil;

  void (^close)(void) = ^{
    if (runSamples == 0)
      return;
    GSPTime end = runLast + interval;
    double d = (double)(end - runStart) / 1e9;
    if (d >= threshold)
      {
        GSPHang *h = [GSPHang new];
        h.startTime = runStart;
        h.endTime = end;
        h.sampleCount = runSamples;
        h.severity = d >= 2.0 ? GSPHangSevere : (d >= 0.5 ? GSPHangHang : GSPHangMicrohang);
        __block NSUInteger best = 0;
        __block uint32_t bestStack = 0;
        [runStacks enumerateKeysAndObjectsUsingBlock: ^(id k, id v, BOOL *stop) {
          if ([v unsignedIntegerValue] > best)
            {
              best = [v unsignedIntegerValue];
              bestStack = [k unsignedIntValue];
            }
        }];
        h.representativeStack = bestStack;
        [_hangs addObject: h];
      }
  };

  for (NSUInteger i = 0; i < n; i++)
    {
      if (s[i].kind != GSP_SAMPLE_WALL || s[i].tid != _mainTid)
        continue;
      _hasWall = YES;
      BOOL idle = [self isIdleStack: s[i].stack];
      if (idle)
        _runLoop = YES;
      else if (!_runLoop)
        continue;   /* launch: the run loop has not waited for events yet */
      if (idle || (runSamples && s[i].time - runLast > gap))
        {
          close();
          runSamples = 0;
          if (idle)
            continue;
        }
      if (runSamples == 0)
        {
          runStart = s[i].time;
          runStacks = [NSMutableDictionary dictionary];
        }
      runLast = s[i].time;
      runSamples++;
      NSNumber *k = [NSNumber numberWithUnsignedInt: s[i].stack];
      [runStacks setObject: [NSNumber numberWithUnsignedInteger:
        [[runStacks objectForKey: k] unsignedIntegerValue] + 1] forKey: k];
    }
  close();
  if (!_runLoop)
    [_hangs removeAllObjects];
  return self;
}

- (NSDictionary *) evidenceForHang: (GSPHang *)hang
{
  NSMutableDictionary *stacks = [NSMutableDictionary dictionary];
  NSMutableIndexSet *io = [NSMutableIndexSet indexSet];
  uint64_t cpuWeight = 0, wallCount = 0;
  uint32_t tid = _process.mainThread.tid;
  for (NSUInteger i = 0; i < _process.sampleCount; i++)
    {
      const GSPSample *s = &_process.samples[i];
      if (s->tid != tid || s->time < hang.startTime || s->time > hang.endTime)
        continue;
      if (s->kind == GSP_SAMPLE_WALL)
        {
          NSNumber *key = @(s->stack);
          stacks[key] = @([stacks[key] unsignedLongLongValue] + 1);
          wallCount++;
        }
      else if (s->kind == GSP_SAMPLE_CPU || s->kind == GSP_SAMPLE_PERF)
        cpuWeight += s->weight;
    }
  for (NSUInteger i = 0; i < _process.ioEventCount; i++)
    {
      const GSPIOEvent *e = &_process.ioEvents[i];
      if (e->tid == tid && e->time <= hang.endTime
          && (e->time >= hang.startTime || e->duration >= hang.startTime - e->time))
        [io addIndex: i];
    }
  /* A recording without CPU sampling, or without file and network
     activity, has nothing to estimate from: say so instead of zero.  */
  BOOL cpuRecorded = NO;
  for (NSUInteger i = 0; i < _process.sampleCount && !cpuRecorded; i++)
    cpuRecorded = gsp_sample_is_cpu(_process.samples[i].kind);
  return @{ @"stacks": stacks, @"wallSamples": @(wallCount), @"ioIndices": io,
    @"cpuSeconds": @(cpuWeight * (_process.sampleIntervalMicroseconds ?: 1000) / 1e6),
    @"cpuRecorded": @(cpuRecorded), @"ioRecorded": @(_process.ioEventCount > 0) };
}

- (GSPCallTree *) wallTreeForHang: (GSPHang *)hang options: (NSUInteger)options
{
  NSDictionary *evidence = [self evidenceForHang: hang];
  NSDictionary *stacks = evidence[@"stacks"];
  GSPWeightedStack *input = calloc(stacks.count + 1, sizeof(*input));
  NSUInteger count = 0;
  for (NSNumber *key in stacks)
    input[count++] = (GSPWeightedStack){ key.unsignedIntValue,
      _process.mainThread.tid, [stacks[key] unsignedLongLongValue] };
  GSPCallTree *tree = [[GSPCallTree alloc] initWithProcess: _process];
  tree.options = options;
  tree.weightUnit = @"wall samples";
  [tree buildFromStacks: input count: count];
  free(input);
  return tree;
}

- (GSPCallTree *) busyTreeForHang: (GSPHang *)hang options: (NSUInteger)options
{
  NSMutableDictionary *stacks = [NSMutableDictionary dictionary];
  const GSPSample *s = _process.samples;
  for (NSUInteger i = 0; i < _process.sampleCount; i++)
    {
      if (s[i].kind != GSP_SAMPLE_WALL || s[i].tid != _mainTid
          || s[i].time < hang.startTime || s[i].time >= hang.endTime
          || [self isIdleStack: s[i].stack])
        continue;
      NSNumber *key = @(s[i].stack);
      stacks[key] = @([stacks[key] unsignedLongLongValue] + 1);
    }
  GSPWeightedStack *input = calloc(stacks.count + 1, sizeof(*input));
  NSUInteger count = 0;
  for (NSNumber *key in stacks)
    input[count++] = (GSPWeightedStack){ key.unsignedIntValue, _mainTid,
      [stacks[key] unsignedLongLongValue] };
  GSPCallTree *tree = [[GSPCallTree alloc] initWithProcess: _process];
  tree.options = options;
  tree.weightUnit = @"wall samples";
  [tree buildFromStacks: input count: count];
  free(input);
  return tree;
}

- (GSPHangBreakdown *) breakdownForHang: (GSPHang *)hang inTrace: (GSPTrace *)trace
{
  GSPCallTree *tree = [self busyTreeForHang: hang options: GSPCallTreeTopFunctions];
  uint64_t total = tree.totalWeight;
  NSArray *bySelf = [tree.root.children sortedArrayUsingComparator:
    ^NSComparisonResult(GSPCallTreeNode *a, GSPCallTreeNode *b) {
      if (a.selfWeight != b.selfWeight)
        return a.selfWeight > b.selfWeight ? NSOrderedAscending : NSOrderedDescending;
      if (a.totalWeight != b.totalWeight)
        return a.totalWeight > b.totalWeight ? NSOrderedAscending : NSOrderedDescending;
      return [a.name compare: b.name];
    }];
  NSMutableArray *byTotal = [NSMutableArray array];
  NSMutableArray *common = [NSMutableArray array];
  for (GSPCallTreeNode *nd in tree.root.children)
    {
      if (nd.totalWeight >= total)
        [common addObject: nd];
      else
        [byTotal addObject: nd];
    }
  [common sortUsingComparator: ^NSComparisonResult(GSPCallTreeNode *a, GSPCallTreeNode *b) {
    return [a.name compare: b.name];
  }];
  [byTotal sortUsingComparator: ^NSComparisonResult(GSPCallTreeNode *a, GSPCallTreeNode *b) {
    if (a.totalWeight != b.totalWeight)
      return a.totalWeight > b.totalWeight ? NSOrderedAscending : NSOrderedDescending;
    return [a.name compare: b.name];
  }];
  double interval = (_process.wallIntervalMicroseconds ?: 10000) / 1e6;
  double start = [trace relativeTime: hang.startTime];
  double end = [trace relativeTime: hang.endTime];
  return [[GSPHangBreakdown alloc] initWithTree: tree bySelf: bySelf byTotal: byTotal
    common: common thread: _mainTid
      from: floor(start * 1e6) / 1e6 to: floor((end - interval / 2) * 1e6) / 1e6];
}

- (NSArray *) hangs { return _hangs; }
- (BOOL) runLoopDetected { return _runLoop; }
- (BOOL) hasWallSamples { return _hasWall; }

- (void) busyFraction: (double *)out buckets: (NSUInteger)nb
                start: (GSPTime)start end: (GSPTime)end
{
  double *total = calloc(nb, sizeof(double));
  const GSPSample *s = _process.samples;
  NSUInteger n = _process.sampleCount;

  memset(out, 0, nb * sizeof(double));
  if (end <= start || nb == 0)
    {
      free(total);
      return;
    }
  for (NSUInteger i = 0; i < n; i++)
    {
      if (s[i].kind != GSP_SAMPLE_WALL || s[i].tid != _mainTid
          || s[i].time < start || s[i].time >= end)
        continue;
      NSUInteger b = (NSUInteger)((double)(s[i].time - start) / (double)(end - start) * nb);
      if (b >= nb)
        b = nb - 1;
      total[b] += 1;
      if (![self isIdleStack: s[i].stack])
        out[b] += 1;
    }
  for (NSUInteger b = 0; b < nb; b++)
    out[b] = total[b] > 0 ? out[b] / total[b] : 0;
  free(total);
}

@end

/* ------------------------------------------------------------------ */
/* Allocations                                                         */

@implementation GSPAllocationCategory
@end

typedef struct addr_slot
{
  uint64_t address;
  uint32_t record;
  uint32_t used;
} addr_slot;

/* Finished process event arrays are immutable. Keep only derived data until
   a caller requests the public contiguous records; raw fields stay in the
   retained process instead of being duplicated in every analysis row. */
typedef struct compact_allocation
{
  GSPTime freeTime;
  uint32_t sourceIndex;
  uint32_t category;
} compact_allocation;

static inline GSPAllocationRecord
allocation_record(const GSPAllocationRecord *records, const compact_allocation *compact,
                  const GSPAllocationEvent *events, NSUInteger index)
{
  if (records) return records[index];
  const compact_allocation *c = &compact[index];
  const GSPAllocationEvent *e = &events[c->sourceIndex];
  GSPAllocationRecord value = { e->time, c->freeTime, e->address, e->size,
                               e->stack, c->category, e->tid, 0 };
  return value;
}

@implementation GSPAllocationAnalysis
{
  GSPProcess *_process;
  GSPAllocationRecord *_records;
  compact_allocation *_compact;
  const GSPAllocationEvent *_events;
  NSUInteger _count, _cap;
  NSMutableArray *_categoryNames;
  NSMutableDictionary *_categoryIndex;
  NSMutableSet *_objectCategories;
  uint64_t _peak;
}

+ (NSString *) formatBytes: (uint64_t)bytes
{
  if (bytes < 1024)
    return [NSString stringWithFormat: @"%llu Bytes", (unsigned long long)bytes];
  if (bytes < 1024 * 1024)
    return [NSString stringWithFormat: @"%.2f KiB", bytes / 1024.0];
  if (bytes < 1024ull * 1024 * 1024)
    return [NSString stringWithFormat: @"%.2f MiB", bytes / 1048576.0];
  return [NSString stringWithFormat: @"%.2f GiB", bytes / 1073741824.0];
}

+ (NSString *) mallocCategoryNameForSize: (uint64_t)size
{
  return [NSString stringWithFormat: @"Malloc %@", [self formatBytes: size]];
}

- (uint32_t) categoryNamed: (NSString *)name object: (BOOL)isObject
{
  NSNumber *idx = [_categoryIndex objectForKey: name];
  if (idx == nil)
    {
      idx = [NSNumber numberWithUnsignedInteger: [_categoryNames count]];
      [_categoryNames addObject: name];
      [_categoryIndex setObject: idx forKey: name];
      if (isObject)
        [_objectCategories addObject: idx];
    }
  return [idx unsignedIntValue];
}

/* Open-addressing map from the address of each live block to its record.
   It holds only live blocks: a free deletes its entry (backward shift, so
   no tombstones), and the table doubles when half full.  A server's live
   set is small next to its event count, so the table stays in cache
   instead of spanning gigabytes.  */
typedef struct addr_map
{
  addr_slot *slots;
  uint64_t mask;
  uint64_t used;
} addr_map;

static inline uint64_t
addr_home(uint64_t address, uint64_t mask)
{
  return ((address * 0x9E3779B97F4A7C15ull) >> 17) & mask;
}

static addr_slot *
slot_for(const addr_map *m, uint64_t address)
{
  uint64_t i = addr_home(address, m->mask);
  while (m->slots[i].used && m->slots[i].address != address)
    i = (i + 1) & m->mask;
  return &m->slots[i];
}

/* The address map's allocator.  A test may replace it to make the map's
   allocations fail; nothing else should.  */
void *(*GSPAllocationAddressMapCalloc)(size_t count, size_t size) = calloc;

static BOOL
addr_map_grow(addr_map *m)
{
  uint64_t cap = (m->mask + 1) * 2;
  addr_slot *slots = GSPAllocationAddressMapCalloc(cap, sizeof(addr_slot));
  if (slots == NULL)
    return NO;
  for (uint64_t i = 0; i <= m->mask; i++)
    if (m->slots[i].used)
      {
        uint64_t j = addr_home(m->slots[i].address, cap - 1);
        while (slots[j].used)
          j = (j + 1) & (cap - 1);
        slots[j] = m->slots[i];
      }
  free(m->slots);
  m->slots = slots;
  m->mask = cap - 1;
  return YES;
}

/* Delete an occupied slot, moving later entries of its probe run back so
   every remaining entry stays reachable from its home slot.  */
static void
addr_map_erase(addr_map *m, addr_slot *sl)
{
  uint64_t i = (uint64_t)(sl - m->slots), j = i;
  for (;;)
    {
      m->slots[i].used = 0;
      for (;;)
        {
          j = (j + 1) & m->mask;
          if (!m->slots[j].used)
            {
              m->used--;
              return;
            }
          uint64_t k = addr_home(m->slots[j].address, m->mask);
          /* Leave j alone if its home lies cyclically in (i, j].  */
          if (i <= j ? (i < k && k <= j) : (i < k || k <= j))
            continue;
          break;
        }
      m->slots[i] = m->slots[j];
      i = j;
    }
}

/* Before -initWithProcess: raises: the records go now, whether or not the
   half-built object is ever deallocated (this file is compiled with
   -fobjc-arc-exceptions so that it is, but the free must not depend on
   it).  -dealloc stays safe on what is left.  */
- (void) dropRecords
{
  free(_records);
  _records = NULL;
  _count = 0;
  _cap = 0;
}

- (instancetype) initWithProcess: (GSPProcess *)process
{
  if ((self = [super init]) == nil)
    return nil;
  _process = process;
  _categoryNames = [NSMutableArray array];
  _categoryIndex = [NSMutableDictionary dictionary];
  _objectCategories = [NSMutableSet set];

  const GSPAllocationEvent *ev = process.allocationEvents;
  NSUInteger ne = process.allocationEventCount;
  BOOL compactable = process.finishedCleanly && ne <= UINT32_MAX;
  const GSPTagEvent *tags = process.tagEvents;
  NSUInteger nt = process.tagEventCount;
  uint64_t live = 0;
  NSUInteger ti = 0;

  _cap = 1;
  for (NSUInteger i = 0; i < ne; i++)
    if (!ev[i].isFree) _cap++;
  _records = malloc(_cap * sizeof(GSPAllocationRecord));
  addr_map map = { GSPAllocationAddressMapCalloc(4096, sizeof(addr_slot)), 4095, 0 };
  /* Out of memory, raise as -records does: an untracked block would never
     see its free, and survival, peak and growth would be silently wrong.  */
  if (_records == NULL || map.slots == NULL)
    {
      free(map.slots);
      [self dropRecords];
      [NSException raise: NSMallocException
                  format: @"Cannot allocate the allocation analysis for %lu events", (unsigned long)ne];
    }

  /* Category numbers for malloc sizes and for class name IDs, so each
     name is formatted and looked up once, not once per event (a GUI app's
     trace has millions).  Direct-mapped; a miss takes the slow path.  */
  enum { CATEGORY_CACHE = 4096 };
  struct { uint64_t key; uint32_t category; uint32_t used; }
    *bySize = calloc(CATEGORY_CACHE, sizeof(*bySize)),
    *byClass = calloc(CATEGORY_CACHE, sizeof(*byClass));
  if (bySize == NULL || byClass == NULL)
    {
      free(bySize); free(byClass); free(map.slots);
      [self dropRecords];
      [NSException raise: NSMallocException format: @"Cannot allocate the allocation analysis caches"];
    }

  for (NSUInteger i = 0; i <= ne; i++)
    {
      GSPTime now = i < ne ? ev[i].time : UINT64_MAX;
      /* Apply tags that happened before this event.  A tag follows its
         allocation but may share its timestamp (Windows counts in 100 ns
         ticks), so a tag is applied only once time has moved past it.  */
      while (ti < nt && (tags[ti].time < now || i == ne))
        {
          /* The tag names the object; libobjc2 allocates it with a
             refcount word in front, so the block may start 8 bytes
             earlier.  */
          addr_slot *sl = slot_for(&map, tags[ti].address);
          if (!sl->used)
            sl = slot_for(&map, tags[ti].address - sizeof(intptr_t));
          if (sl->used)
            {
              uint32_t id = tags[ti].className;
              uint64_t h = id & (CATEGORY_CACHE - 1);
              if (byClass[h].used && byClass[h].key == id)
                _records[sl->record].category = byClass[h].category;
              else
                {
                  NSString *cls = [process stringForID: id];
                  if (cls != nil)
                    {
                      uint32_t c = [self categoryNamed: cls object: YES];
                      _records[sl->record].category = c;
                      byClass[h].key = id;
                      byClass[h].category = c;
                      byClass[h].used = 1;
                    }
                }
            }
          ti++;
        }
      if (i == ne)
        break;

      const GSPAllocationEvent *e = &ev[i];
      uint64_t closing = e->isFree ? e->address : e->oldAddress;
      if (closing)
        {
          addr_slot *sl = slot_for(&map, closing);
          if (sl->used)
            {
              GSPAllocationRecord *r = &_records[sl->record];
              r->freeTime = e->time;
              live -= r->size;
              addr_map_erase(&map, sl);
            }
        }
      if (!e->isFree)
        {
          GSPAllocationRecord *r = &_records[_count];
          r->allocTime = e->time;
          r->freeTime = 0;
          r->address = e->address;
          r->size = e->size;
          r->stack = e->stack;
          r->tid = e->tid;
          uint64_t h = (e->size * 0x9E3779B97F4A7C15ull) >> 52;
          if (bySize[h].used && bySize[h].key == e->size)
            r->category = bySize[h].category;
          else
            {
              r->category = [self categoryNamed:
                [GSPAllocationAnalysis mallocCategoryNameForSize: e->size] object: NO];
              bySize[h].key = e->size;
              bySize[h].category = r->category;
              bySize[h].used = 1;
            }
          r->reserved = compactable ? (uint32_t)i : 0;
          addr_slot *sl = slot_for(&map, e->address);
          if (sl->used)
            {
              /* allocated again without a recorded free: close the old one */
              _records[sl->record].freeTime = e->time;
              live -= _records[sl->record].size;
            }
          else if ((map.used + 1) * 2 > map.mask + 1)
            {
              if (addr_map_grow(&map))
                sl = slot_for(&map, e->address);
              else if (map.used + 1 > map.mask)
                {
                  /* Out of memory and full: the block can't be tracked.  */
                  uint64_t tracked = map.used;
                  free(bySize); free(byClass); free(map.slots);
                  [self dropRecords];
                  [NSException raise: NSMallocException
                              format: @"Cannot grow the allocation analysis's address map past %llu live blocks",
                                      (unsigned long long)tracked];
                }
            }
          if (!sl->used)
            map.used++;
          sl->used = 1;
          sl->address = e->address;
          sl->record = (uint32_t)_count;
          _count++;
          live += e->size;
          if (live > _peak)
            _peak = live;
        }
    }
  free(bySize);
  free(byClass);
  free(map.slots);
  if (compactable && _count)
    {
      _compact = malloc(_count * sizeof(compact_allocation));
      if (_compact)
        {
          for (NSUInteger i = 0; i < _count; i++)
            _compact[i] = (compact_allocation){ _records[i].freeTime,
              _records[i].reserved, _records[i].category };
          _events = ev;
          free(_records);
          _records = NULL;
        }
      else
        for (NSUInteger i = 0; i < _count; i++) _records[i].reserved = 0;
    }
  return self;
}

- (void) dealloc
{
  free(_records);
  free(_compact);
}

- (const GSPAllocationRecord *) records
{
  if (_records == NULL && _count)
    {
      GSPAllocationRecord *expanded = malloc(_count * sizeof(GSPAllocationRecord));
      if (expanded == NULL)
        [NSException raise: NSMallocException format: @"Cannot expand allocation records"];
      for (NSUInteger i = 0; i < _count; i++)
        expanded[i] = allocation_record(NULL, _compact, _events, i);
      _records = expanded;
      _cap = _count;
      free(_compact);
      _compact = NULL;
      _events = NULL;
    }
  return _records;
}
- (NSUInteger) recordCount { return _count; }
- (NSArray *) categoryNames { return _categoryNames; }
- (uint64_t) peakLiveBytes { return _peak; }

static inline BOOL
alive_at(const GSPAllocationRecord *r, GSPTime t)
{
  return r->freeTime == 0 || r->freeTime > t;
}

- (NSArray *) categoriesFrom: (GSPTime)start to: (GSPTime)end
{
  return [self categoriesFrom: start to: end survivingAt: end];
}

- (NSArray *) categoriesFrom: (GSPTime)start to: (GSPTime)end
                survivingAt: (GSPTime)checkpoint
{
  NSUInteger nc = [_categoryNames count];
  GSPAllocationCategory *all = [GSPAllocationCategory new];
  NSMutableArray *cats = [NSMutableArray arrayWithCapacity: nc];
  GSPTime e = end ? end : UINT64_MAX;
  GSPTime observed = checkpoint ? checkpoint : UINT64_MAX;
  NSParameterAssert(start <= e && observed >= e);

  all.name = @"All Heap Allocations";
  all.index = UINT32_MAX;
  for (NSUInteger c = 0; c < nc; c++)
    {
      GSPAllocationCategory *cat = [GSPAllocationCategory new];
      cat.name = [_categoryNames objectAtIndex: c];
      cat.index = (uint32_t)c;
      cat.isObject = [_objectCategories containsObject:
        [NSNumber numberWithUnsignedInteger: c]];
      [cats addObject: cat];
    }
  for (NSUInteger i = 0; i < _count; i++)
    {
      GSPAllocationRecord value = allocation_record(_records, _compact, _events, i);
      const GSPAllocationRecord *r = &value;
      if (r->allocTime < start || r->allocTime > e)
        continue;
      GSPAllocationCategory *cat = [cats objectAtIndex: r->category];
      cat.totalCount++;
      cat.totalBytes += r->size;
      all.totalCount++;
      all.totalBytes += r->size;
      if (alive_at(r, observed))
        {
          cat.persistentCount++;
          cat.persistentBytes += r->size;
          all.persistentCount++;
          all.persistentBytes += r->size;
        }
      else
        {
          cat.transientCount++;
          cat.transientBytes += r->size;
          all.transientCount++;
          all.transientBytes += r->size;
        }
    }
  NSMutableArray *result = [NSMutableArray arrayWithObject: all];
  NSArray *sorted = [cats sortedArrayUsingComparator:
    ^NSComparisonResult(GSPAllocationCategory *a, GSPAllocationCategory *b) {
      if (a.persistentBytes != b.persistentBytes)
        return a.persistentBytes > b.persistentBytes ? NSOrderedAscending : NSOrderedDescending;
      if (a.totalBytes != b.totalBytes)
        return a.totalBytes > b.totalBytes ? NSOrderedAscending : NSOrderedDescending;
      return [a.name compare: b.name];
    }];
  for (GSPAllocationCategory *c in sorted)
    if (c.totalCount > 0)
      [result addObject: c];
  return result;
}

- (NSIndexSet *) recordsInCategory: (uint32_t)category from: (GSPTime)start
                                to: (GSPTime)end persistentOnly: (BOOL)persistent
{
  return [self recordsInCategory: category from: start to: end survivingAt: end
                 persistentOnly: persistent];
}

- (NSIndexSet *) recordsInCategory: (uint32_t)category from: (GSPTime)start
                                to: (GSPTime)end survivingAt: (GSPTime)checkpoint
                    persistentOnly: (BOOL)persistent
{
  NSMutableIndexSet *set = [NSMutableIndexSet indexSet];
  GSPTime e = end ? end : UINT64_MAX;
  GSPTime observed = checkpoint ? checkpoint : UINT64_MAX;
  NSParameterAssert(start <= e && observed >= e);
  for (NSUInteger i = 0; i < _count; i++)
    {
      GSPAllocationRecord value = allocation_record(_records, _compact, _events, i);
      const GSPAllocationRecord *r = &value;
      if (r->allocTime < start || r->allocTime > e)
        continue;
      if (category != UINT32_MAX && r->category != category)
        continue;
      if (persistent && !alive_at(r, observed))
        continue;
      [set addIndex: i];
    }
  return set;
}

- (GSPCallTree *) callTreeFrom: (GSPTime)start to: (GSPTime)end
                persistentOnly: (BOOL)persistent options: (NSUInteger)options
{
  return [self callTreeFrom: start to: end survivingAt: end
            persistentOnly: persistent options: options];
}

- (GSPCallTree *) callTreeFrom: (GSPTime)start to: (GSPTime)end
                 survivingAt: (GSPTime)checkpoint persistentOnly: (BOOL)persistent
                     options: (NSUInteger)options
{
  GSPWeightedStack *in = malloc((_count + 1) * sizeof(GSPWeightedStack));
  NSUInteger used = 0;
  GSPTime e = end ? end : UINT64_MAX;
  GSPTime observed = checkpoint ? checkpoint : UINT64_MAX;
  NSParameterAssert(start <= e && observed >= e);

  for (NSUInteger i = 0; i < _count; i++)
    {
      GSPAllocationRecord value = allocation_record(_records, _compact, _events, i);
      const GSPAllocationRecord *r = &value;
      if (r->allocTime < start || r->allocTime > e)
        continue;
      if (persistent && !alive_at(r, observed))
        continue;
      in[used].stack = r->stack;
      in[used].tid = r->tid;
      in[used].weight = r->size;
      used++;
    }
  GSPCallTree *tree = [[GSPCallTree alloc] initWithProcess: _process];
  tree.options = options;
  tree.weightUnit = @"bytes";
  [tree buildFromStacks: in count: used];
  free(in);
  return tree;
}

- (void) liveBytes: (double *)out buckets: (NSUInteger)nb
             start: (GSPTime)start end: (GSPTime)end
{
  double *delta = calloc(nb + 1, sizeof(double));
  double base = 0;

  memset(out, 0, nb * sizeof(double));
  if (end <= start || nb == 0)
    {
      free(delta);
      return;
    }
  double span = (double)(end - start);
  for (NSUInteger i = 0; i < _count; i++)
    {
      GSPAllocationRecord value = allocation_record(_records, _compact, _events, i);
      const GSPAllocationRecord *r = &value;
      double sz = (double)r->size;
      if (r->allocTime < start)
        {
          if (alive_at(r, start))
            base += sz;
        }
      else if (r->allocTime < end)
        delta[(NSUInteger)((double)(r->allocTime - start) / span * nb)] += sz;
      if (r->freeTime && r->freeTime >= start && r->freeTime < end
          && r->allocTime < r->freeTime)
        {
          if (r->allocTime >= start || alive_at(r, start))
            delta[(NSUInteger)((double)(r->freeTime - start) / span * nb)] -= sz;
        }
    }
  double running = base;
  for (NSUInteger b = 0; b < nb; b++)
    {
      running += delta[b];
      out[b] = running < 0 ? 0 : running;
    }
  free(delta);
}

@end

/* ------------------------------------------------------------------ */
/* Allocation growth                                                   */

NSString *
GSPFormatSignedBytes(int64_t bytes)
{
  uint64_t magnitude = bytes < 0 ? (uint64_t)0 - (uint64_t)bytes : (uint64_t)bytes;
  return [NSString stringWithFormat: @"%@%@", bytes < 0 ? @"-" : bytes > 0 ? @"+" : @"",
    [GSPAllocationAnalysis formatBytes: magnitude]];
}

@implementation GSPGrowthSite
{
  uint64_t _largestKept;
}
- (int64_t) netBytes { return (int64_t)_keptBytes - (int64_t)_releasedBytes; }
- (int64_t) netCount { return (int64_t)_keptCount - (int64_t)_releasedCount; }
- (void) keep: (const GSPAllocationRecord *)r
{
  _keptBytes += r->size; _keptCount++;
  if (r->size > _largestKept || _keptCount == 1)
    { _largestKept = r->size; _stack = r->stack; }
}
- (void) release: (const GSPAllocationRecord *)r
{
  _releasedBytes += r->size; _releasedCount++;
  if (_keptCount == 0)
    _stack = r->stack;
}
@end

@implementation GSPGrowthAnalysis

+ (NSArray *) cycleEndsInProcess: (GSPProcess *)process name: (NSString *)name
                         message: (NSString *)message
{
  NSMutableArray *ends = [NSMutableArray array];
  for (GSPSignpost *post in process.signposts)
    {
      if (post.isEvent || post.isOpen || ![post.name isEqual: name])
        continue;
      NSString *text = post.beginMessage.length ? post.beginMessage : post.endMessage;
      if (message && ![(text ?: @"") isEqual: message])
        continue;
      [ends addObject: [NSNumber numberWithUnsignedLongLong: post.endTime]];
    }
  [ends sortUsingSelector: @selector(compare:)];
  return ends;
}

+ (NSArray *) cycleNamesInProcess: (GSPProcess *)process
{
  NSCountedSet *names = [NSCountedSet set];
  for (GSPSignpost *post in process.signposts)
    if (!post.isEvent && !post.isOpen && post.name)
      [names addObject: post.name];
  NSMutableArray *repeated = [NSMutableArray array];
  for (NSString *name in names)
    if ([names countForObject: name] >= 2)
      [repeated addObject: name];
  [repeated sortUsingComparator: ^NSComparisonResult(NSString *a, NSString *b) {
    NSUInteger x = [names countForObject: a], y = [names countForObject: b];
    if (x != y) return x > y ? NSOrderedAscending : NSOrderedDescending;
    return [a compare: b];
  }];
  return repeated;
}

/* A call site per stack, named by its first non-system frame; stacks that
   share that name share the site.  */
static GSPGrowthSite *(^growth_site_finder(GSPProcess *process, NSMutableDictionary *byName))(uint32_t)
{
  NSMutableDictionary *byStack = [NSMutableDictionary dictionary];  /* stack -> site */
  return ^GSPGrowthSite *(uint32_t stack) {
    NSNumber *key = [NSNumber numberWithUnsignedInt: stack];
    GSPGrowthSite *site = byStack[key];
    if (site)
      return site;
    NSArray *symbols = [process.symbolicator symbolsForStack: stack];
    NSString *name = nil;
    for (GSPSymbol *symbol in symbols)
      if (!symbol.isSystem) { name = symbol.name; break; }
    if (!name)
      name = [symbols count] ? [[symbols objectAtIndex: 0] name] : @"?";
    site = byName[name];
    if (!site)
      {
        site = [GSPGrowthSite new];
        site.name = name;
        site.stack = stack;
        byName[name] = site;
      }
    byStack[key] = site;
    return site;
  };
}

static NSArray *
growth_sites_sorted(NSDictionary *byName)
{
  NSMutableArray *sites = [NSMutableArray array];
  for (GSPGrowthSite *site in [byName allValues])
    if (site.netBytes != 0 || site.netCount != 0)
      [sites addObject: site];
  [sites sortUsingComparator: ^NSComparisonResult(GSPGrowthSite *a, GSPGrowthSite *b) {
    if (a.netBytes != b.netBytes) return a.netBytes > b.netBytes ? NSOrderedAscending : NSOrderedDescending;
    return [a.name compare: b.name];
  }];
  return sites;
}

- (instancetype) initWithAllocations: (GSPAllocationAnalysis *)allocations
                             process: (GSPProcess *)process
                                from: (GSPTime)from to: (GSPTime)to
                              cycles: (NSUInteger)cycles
{
  if (!(self = [super init]))
    return nil;
  _from = from; _to = to; _cycles = cycles;
  NSMutableDictionary *byName = [NSMutableDictionary dictionary];   /* name -> site */
  GSPGrowthSite *(^siteFor)(uint32_t) = growth_site_finder(process, byName);
  const GSPAllocationRecord *records = allocations.records;
  NSUInteger count = allocations.recordCount;
  if (to > from)
    for (NSUInteger i = 0; i < count; i++)
      {
        const GSPAllocationRecord *r = &records[i];
        BOOL aliveAtTo = r->freeTime == 0 || r->freeTime > to;
        if (r->allocTime > from && r->allocTime <= to && aliveAtTo)
          {
            [siteFor(r->stack) keep: r];
            _keptBytes += r->size;
            _netCount++;
          }
        else if (r->allocTime <= from && r->freeTime > from && r->freeTime <= to)
          {
            [siteFor(r->stack) release: r];
            _releasedBytes += r->size;
            _netCount--;
          }
      }
  _netBytes = (int64_t)_keptBytes - (int64_t)_releasedBytes;
  _cycleNetBytes = _netBytes;
  _sites = growth_sites_sorted(byName);
  return self;
}

/* One thread's measured intervals, sorted by start.  They are not merged:
   with --kept-at interval a block must outlive its own interval, not a
   later one that overlaps it.  maxEnd is the latest end up to and
   including this entry, which bounds the backward search.  */
typedef struct growth_window { GSPTime start, end, maxEnd; uint64_t kept; } growth_window;

static int
compare_growth_window(const void *a, const void *b)
{
  GSPTime x = ((const growth_window *)a)->start, y = ((const growth_window *)b)->start;
  return x < y ? -1 : x > y;
}

- (instancetype) initWithAllocations: (GSPAllocationAnalysis *)allocations
                             process: (GSPProcess *)process
                      withinInterval: (NSString *)name message: (NSString *)message
                                skip: (NSUInteger)skip
                   keptAtIntervalEnd: (BOOL)keptAtIntervalEnd
{
  if (!(self = [super init]))
    return nil;
  NSArray *ends = [GSPGrowthAnalysis cycleEndsInProcess: process name: name message: message];
  if ([ends count] < skip + 2)
    {
      _sites = @[];
      return self;
    }
  GSPTime from = [ends[skip] unsignedLongLongValue], to = [[ends lastObject] unsignedLongLongValue];
  _from = from; _to = to;
  NSMutableDictionary *byThread = [NSMutableDictionary dictionary];   /* tid -> growth_window[] */
  NSMutableArray *measuredEnds = [NSMutableArray array];
  for (GSPSignpost *post in process.signposts)
    {
      if (post.isEvent || post.isOpen || ![post.name isEqual: name])
        continue;
      NSString *text = post.beginMessage.length ? post.beginMessage : post.endMessage;
      if (message && ![(text ?: @"") isEqual: message])
        continue;
      if (post.beginTime < from || post.endTime > to || post.endTime <= post.beginTime)
        continue;
      growth_window w = { post.beginTime, post.endTime, 0, 0 };
      NSMutableData *d = byThread[@(post.tid)];
      if (!d) { d = [NSMutableData data]; byThread[@(post.tid)] = d; }
      [d appendBytes: &w length: sizeof(w)];
      [measuredEnds addObject: @(post.endTime)];
    }
  _cycles = [measuredEnds count];
  for (NSMutableData *d in [byThread allValues])
    {
      growth_window *w = d.mutableBytes;
      NSUInteger n = d.length / sizeof(*w);
      qsort(w, n, sizeof(*w), compare_growth_window);
      for (NSUInteger i = 0; i < n; i++)
        w[i].maxEnd = i ? MAX(w[i - 1].maxEnd, w[i].end) : w[i].end;
    }
  /* Intervals that end in the window's last second, or its last two.  */
  NSUInteger late = 0;
  for (NSNumber *end in measuredEnds)
    if ([end unsignedLongLongValue] + 1000000000ull > to)
      late++;
  _tailIntervals = MAX(late, MIN((NSUInteger)2, _cycles));

  NSMutableDictionary *byName = [NSMutableDictionary dictionary];
  GSPGrowthSite *(^siteFor)(uint32_t) = growth_site_finder(process, byName);
  const GSPAllocationRecord *records = allocations.records;
  NSUInteger count = allocations.recordCount;
  uint64_t windowKept = 0;
  for (NSUInteger i = 0; i < count; i++)
    {
      const GSPAllocationRecord *r = &records[i];
      if (r->allocTime <= from && r->freeTime > from && r->freeTime <= to)
        {
          _releasedBytes += r->size;
          continue;
        }
      if (r->allocTime <= from || r->allocTime > to)
        continue;
      growth_window *in = NULL;
      NSMutableData *d = byThread[@(r->tid)];
      if (d)
        {
          growth_window *w = d.mutableBytes;
          NSUInteger lo = 0, hi = d.length / sizeof(*w);
          while (lo < hi)
            {
              NSUInteger mid = lo + (hi - lo) / 2;
              if (w[mid].start <= r->allocTime) lo = mid + 1; else hi = mid;
            }
          /* The latest-begun interval still open at the allocation owns it
             (the innermost, when they nest).  */
          for (NSUInteger k = lo; k > 0 && w[k - 1].maxEnd > r->allocTime; k--)
            if (r->allocTime < w[k - 1].end)
              {
                in = &w[k - 1];
                break;
              }
        }
      BOOL aliveAtTo = r->freeTime == 0 || r->freeTime > to;
      if (aliveAtTo)
        windowKept += r->size;
      if (in)
        {
          BOOL kept = keptAtIntervalEnd ? (r->freeTime == 0 || r->freeTime > in->end) : aliveAtTo;
          if (kept)
            {
              [siteFor(r->stack) keep: r];
              _keptBytes += r->size;
              _netCount++;
              in->kept += r->size;
            }
        }
      else if (aliveAtTo)
        _outsideBytes += r->size;
    }
  for (NSData *d in [byThread allValues])
    {
      const growth_window *w = d.bytes;
      for (NSUInteger k = 0; k < d.length / sizeof(*w); k++)
        if (w[k].kept)
          _keepingIntervals++;
    }
  _netBytes = (int64_t)_keptBytes;
  _cycleNetBytes = (int64_t)windowKept - (int64_t)_releasedBytes;
  _sites = growth_sites_sorted(byName);
  return self;
}

@end

/* ------------------------------------------------------------------ */
/* Leaks                                                               */

@implementation GSPKnownLeak

- (instancetype) initWithIdentifier: (NSString *)identifier summary: (NSString *)summary
                                URL: (NSString *)url functions: (NSArray *)functions
{
  if ((self = [super init]) != nil)
    {
      _identifier = [identifier copy];
      _summary = [summary copy];
      _URL = [url copy];
      _functions = [functions copy];
    }
  return self;
}

/* Reported upstream; remove an entry once the fix is in the GNUstep
   releases people run.  */
+ (NSArray *) allKnownLeaks
{
  static NSArray *all;
  if (all == nil)
    all = [NSArray arrayWithObjects:
      [[GSPKnownLeak alloc]
        initWithIdentifier: @"libs-gui#1010"
                   summary: @"libs-gui: 72 bytes per TIFF image in the JPEG check"
                       URL: @"https://github.com/gnustep/libs-gui/issues/1010"
                 functions: [NSArray arrayWithObject: @"+[NSBitmapImageRep _bitmapIsJPEG:]"]],
      /* Fixed on libs-gui master by 0664f51 (2026-07-26), after 0.32.0.  */
      [[GSPKnownLeak alloc]
        initWithIdentifier: @"libs-gui 0664f51"
                   summary: @"libs-gui 0.32.0: segmented controls leak text attributes each time a segment is drawn (fixed after 0.32.0)"
                       URL: @"https://github.com/gnustep/libs-gui/commit/0664f51d3b7a52033999a250098aceca2d43b4f7"
                 functions: [NSArray arrayWithObject: @"-[NSSegmentedCell drawSegment:inFrame:withView:]"]],
      nil];
  return all;
}

@end

@implementation GSPLeakGroup
@end

@implementation GSPLeakAnalysis
{
  GSPProcess *_process;
  NSMutableDictionary *_knownByStack;   /* stack -> GSPKnownLeak or NSNull */
}

- (instancetype) initWithProcess: (GSPProcess *)process
{
  if ((self = [super init]) != nil)
    _process = process;
  return self;
}

- (GSPLeakSnapshot *) latestSnapshot
{
  return [_process.leakSnapshots lastObject];
}

static NSString *
leak_name(GSPLeak *leak)
{
  return leak.className ? leak.className
    : [GSPAllocationAnalysis mallocCategoryNameForSize: leak.size];
}

- (GSPKnownLeak *) knownLeakForLeak: (GSPLeak *)leak
{
  NSNumber *key = [NSNumber numberWithUnsignedInt: leak.stack];
  id known;

  if (_knownByStack == nil)
    _knownByStack = [NSMutableDictionary dictionary];
  known = [_knownByStack objectForKey: key];
  if (known == nil)
    {
      NSMutableSet *names = [NSMutableSet set];
      known = [NSNull null];
      for (GSPSymbol *sym in [_process.symbolicator symbolsForStack: leak.stack])
        if (sym.name != nil)
          [names addObject: sym.name];
      for (GSPKnownLeak *k in [GSPKnownLeak allKnownLeaks])
        for (NSString *f in k.functions)
          if ([names containsObject: f])
            known = k;
      [_knownByStack setObject: known forKey: key];
    }
  return known == [NSNull null] ? nil : known;
}

- (NSUInteger) knownLeakCountInSnapshot: (GSPLeakSnapshot *)snapshot
{
  NSUInteger n = 0;
  if (snapshot == nil)
    snapshot = [self latestSnapshot];
  for (GSPLeak *leak in snapshot.leaks)
    if ([self knownLeakForLeak: leak] != nil)
      n++;
  return n;
}

- (NSArray *) groupsForSnapshot: (GSPLeakSnapshot *)snapshot
{
  NSMutableDictionary *groups = [NSMutableDictionary dictionary];
  if (snapshot == nil)
    snapshot = [self latestSnapshot];
  for (GSPLeak *leak in snapshot.leaks)
    {
      NSString *name = leak_name(leak);
      GSPKnownLeak *known = [self knownLeakForLeak: leak];
      NSString *key = known ? [NSString stringWithFormat: @"%@\n%@", name, known.identifier] : name;
      GSPLeakGroup *g;

      if (known != nil && _hidesKnownLeaks)
        continue;
      g = [groups objectForKey: key];
      if (g == nil)
        {
          g = [GSPLeakGroup new];
          g.name = name;
          g.knownLeak = known;
          g.leaks = [NSMutableArray array];
          [groups setObject: g forKey: key];
        }
      g.count++;
      g.bytes += leak.size;
      [g.leaks addObject: leak];
    }
  return [[groups allValues] sortedArrayUsingComparator:
    ^NSComparisonResult(GSPLeakGroup *a, GSPLeakGroup *b) {
      if (a.bytes != b.bytes)
        return a.bytes > b.bytes ? NSOrderedAscending : NSOrderedDescending;
      return [a.name compare: b.name];
    }];
}

- (NSArray *) newLeaksInSnapshot: (GSPLeakSnapshot *)snapshot
{
  NSArray *all = _process.leakSnapshots;
  NSUInteger idx = [all indexOfObjectIdenticalTo: snapshot];
  if (idx == NSNotFound || idx == 0)
    return snapshot.leaks;
  NSMutableSet *prev = [NSMutableSet set];
  for (GSPLeak *l in [[all objectAtIndex: idx - 1] leaks])
    [prev addObject: [NSNumber numberWithUnsignedLongLong: l.address]];
  NSMutableArray *fresh = [NSMutableArray array];
  for (GSPLeak *l in snapshot.leaks)
    if (![prev containsObject: [NSNumber numberWithUnsignedLongLong: l.address]])
      [fresh addObject: l];
  return fresh;
}

- (GSPCallTree *) callTreeForSnapshot: (GSPLeakSnapshot *)snapshot options: (NSUInteger)options
{
  if (snapshot == nil)
    snapshot = [self latestSnapshot];
  NSUInteger n = [snapshot.leaks count];
  GSPWeightedStack *in = malloc((n + 1) * sizeof(GSPWeightedStack));
  NSUInteger i = 0;
  for (GSPLeak *l in snapshot.leaks)
    {
      if (_hidesKnownLeaks && [self knownLeakForLeak: l] != nil)
        continue;
      in[i].stack = l.stack;
      in[i].tid = 0;
      in[i].weight = l.size;
      i++;
    }
  GSPCallTree *tree = [[GSPCallTree alloc] initWithProcess: _process];
  tree.options = options;
  tree.weightUnit = @"bytes";
  [tree buildFromStacks: in count: i];
  free(in);
  return tree;
}

@end

/* ------------------------------------------------------------------ */
/* Signposts                                                           */

@implementation GSPSignpostSummary
- (double) averageDuration
{
  return _count ? _totalDuration / (double)_count : 0;
}
@end

@implementation GSPSignpostAnalysis

+ (BOOL) isPointOfInterest: (GSPSignpost *)signpost
{
  return [signpost.category isEqual: @"PointsOfInterest"];
}

+ (NSArray *) summariesForSignposts: (NSArray *)signposts
{
  NSMutableDictionary *by = [NSMutableDictionary dictionary];
  for (GSPSignpost *s in signposts)
    {
      NSString *key = [NSString stringWithFormat: @"%@\t%@\t%@\t%d",
        s.subsystem, s.category, s.name, s.isEvent];
      GSPSignpostSummary *sum = [by objectForKey: key];
      if (sum == nil)
        {
          sum = [GSPSignpostSummary new];
          sum.name = s.name;
          sum.subsystem = s.subsystem;
          sum.category = s.category;
          sum.isEvent = s.isEvent;
          sum.minDuration = INFINITY;
          [by setObject: sum forKey: key];
        }
      double d = (double)s.duration / 1e9;
      sum.count++;
      sum.totalDuration += d;
      if (d < sum.minDuration)
        sum.minDuration = d;
      if (d > sum.maxDuration)
        sum.maxDuration = d;
    }
  for (GSPSignpostSummary *s in [by allValues])
    if (isinf(s.minDuration))
      s.minDuration = 0;
  return [[by allValues] sortedArrayUsingComparator:
    ^NSComparisonResult(GSPSignpostSummary *a, GSPSignpostSummary *b) {
      if (a.totalDuration != b.totalDuration)
        return a.totalDuration > b.totalDuration ? NSOrderedAscending : NSOrderedDescending;
      return [a.name compare: b.name];
    }];
}

+ (NSArray *) signposts: (NSArray *)signposts from: (GSPTime)start to: (GSPTime)end
{
  if (end == 0)
    return signposts;
  NSMutableArray *r = [NSMutableArray array];
  for (GSPSignpost *s in signposts)
    if (s.endTime >= start && s.beginTime <= end)
      [r addObject: s];
  return r;
}

@end

/* ------------------------------------------------------------------ */
/* Zombies                                                             */

@implementation GSPHistoryEvent
@end

NSArray *
GSPZombieHistory(GSPProcess *p, GSPZombieEvent *z)
{
  NSMutableArray *events = [NSMutableArray array];
  /* libobjc2 objects start 8 bytes into their malloc block */
  uint64_t block = z.address - sizeof(intptr_t);
  GSPTime lastMalloc = 0;

  for (NSUInteger i = 0; i < p.allocationEventCount; i++)
    {
      const GSPAllocationEvent *e = &p.allocationEvents[i];
      if (e->time > z.time || (e->address != block && e->address != z.address))
        continue;
      if (!e->isFree)
        {
          /* a newer allocation at the same address starts a new history */
          [events removeAllObjects];
          lastMalloc = e->time;
        }
      GSPHistoryEvent *h = [GSPHistoryEvent new];
      h.time = e->time;
      h.kind = e->isFree ? @"Free" : @"Malloc";
      h.stack = e->stack;
      [events addObject: h];
    }
  for (NSUInteger i = 0; i < p.refCountEventCount; i++)
    {
      const GSPRefCountEvent *r = &p.refCountEvents[i];
      if (r->address != z.address || r->time > z.time || r->time < lastMalloc)
        continue;
      GSPHistoryEvent *h = [GSPHistoryEvent new];
      h.time = r->time;
      h.kind = r->kind == GSP_RC_RETAIN ? @"Retain"
        : (r->kind == GSP_RC_RELEASE ? @"Release" : @"Autorelease");
      h.stack = r->stack;
      [events addObject: h];
    }
  GSPHistoryEvent *last = [GSPHistoryEvent new];
  last.time = z.time;
  last.kind = @"Zombie";
  last.stack = z.stack;
  [events addObject: last];
  [events sortUsingComparator: ^NSComparisonResult(GSPHistoryEvent *a, GSPHistoryEvent *b) {
    return a.time < b.time ? NSOrderedAscending
      : (a.time > b.time ? NSOrderedDescending : NSOrderedSame);
  }];
  return events;
}

/* ------------------------------------------------------------------ */
/* File Activity and Network                                           */

@implementation GSPIOSummary
@end

static BOOL
io_is_network(uint16_t op)
{
  return op == GSP_IO_CONNECT || op == GSP_IO_ACCEPT || op == GSP_IO_SEND
    || op == GSP_IO_RECV;
}

@implementation GSPIOAnalysis
{
  GSPProcess *_process;
  NSMutableArray *_names;        /* per event */
  uint8_t *_network;             /* per event */
  BOOL _hasFiles, _hasNet;
}

+ (NSString *) operationName: (uint16_t)op
{
  switch (op)
    {
    case GSP_IO_OPEN: return @"open";
    case GSP_IO_CLOSE: return @"close";
    case GSP_IO_READ: return @"read";
    case GSP_IO_WRITE: return @"write";
    case GSP_IO_SYNC: return @"fsync";
    case GSP_IO_CONNECT: return @"connect";
    case GSP_IO_ACCEPT: return @"accept";
    case GSP_IO_SEND: return @"send";
    case GSP_IO_RECV: return @"recv";
    default: return @"?";
    }
}

static NSString *
fd_name(int32_t fd)
{
  switch (fd)
    {
    case 0: return @"stdin";
    case 1: return @"stdout";
    case 2: return @"stderr";
    default: return [NSString stringWithFormat: @"fd %d", fd];
    }
}

- (instancetype) initWithProcess: (GSPProcess *)process
{
  if ((self = [super init]) == nil)
    return nil;
  _process = process;
  NSUInteger n = process.ioEventCount;
  const GSPIOEvent *ev = process.ioEvents;
  NSMutableDictionary *open = [NSMutableDictionary dictionary];   /* fd -> name */
  NSMutableSet *sockets = [NSMutableSet set];

  _names = [NSMutableArray arrayWithCapacity: n];
  _network = calloc(n + 1, 1);
  for (NSUInteger i = 0; i < n; i++)
    {
      const GSPIOEvent *e = &ev[i];
      NSNumber *fd = [NSNumber numberWithInt: e->fd];
      NSString *name = e->name ? [process stringForID: e->name] : nil;
      BOOL net = io_is_network(e->op);

      if (e->op == GSP_IO_OPEN || e->op == GSP_IO_CONNECT || e->op == GSP_IO_ACCEPT)
        {
          int32_t newfd = e->op == GSP_IO_ACCEPT ? (int32_t)e->result : e->fd;
          if (newfd >= 0 && e->result >= 0 && name)
            [open setObject: name forKey: [NSNumber numberWithInt: newfd]];
          if (net && newfd >= 0)
            [sockets addObject: [NSNumber numberWithInt: newfd]];
        }
      if (name == nil)
        name = [open objectForKey: fd];
      if (e->op == GSP_IO_CLOSE)
        {
          net = (e->flags & GSP_IO_SOCKET) != 0 || [sockets containsObject: fd];
          [open removeObjectForKey: fd];
          [sockets removeObject: fd];
        }
      if (name == nil)
        name = fd_name(e->fd);
      [_names addObject: name];
      _network[i] = net;
      if (net)
        _hasNet = YES;
      else
        _hasFiles = YES;
    }
  return self;
}

- (void) dealloc
{
  free(_network);
}

- (BOOL) hasFileEvents { return _hasFiles; }
- (BOOL) hasNetworkEvents { return _hasNet; }

- (NSString *) nameOfEvent: (NSUInteger)index
{
  return index < [_names count] ? [_names objectAtIndex: index] : nil;
}

- (BOOL) isNetworkEvent: (NSUInteger)index
{
  return index < [_names count] && _network[index];
}

- (NSIndexSet *) eventsForNetwork: (BOOL)network from: (GSPTime)start to: (GSPTime)end
{
  NSMutableIndexSet *set = [NSMutableIndexSet indexSet];
  const GSPIOEvent *ev = _process.ioEvents;
  for (NSUInteger i = 0; i < [_names count]; i++)
    {
      if ((BOOL)_network[i] != network)
        continue;
      if (end && (ev[i].time < start || ev[i].time > end))
        continue;
      [set addIndex: i];
    }
  return set;
}

- (NSArray *) summariesForNetwork: (BOOL)network from: (GSPTime)start to: (GSPTime)end
{
  NSMutableDictionary *by = [NSMutableDictionary dictionary];
  const GSPIOEvent *ev = _process.ioEvents;
  NSIndexSet *set = [self eventsForNetwork: network from: start to: end];

  [set enumerateIndexesUsingBlock: ^(NSUInteger i, BOOL *stop) {
    const GSPIOEvent *e = &ev[i];
    NSString *name = [_names objectAtIndex: i];
    GSPIOSummary *sum = [by objectForKey: name];
    if (sum == nil)
      {
        sum = [GSPIOSummary new];
        sum.name = name;
        sum.isNetwork = network;
        [by setObject: sum forKey: name];
      }
    sum.totalDuration += e->duration;
    if (e->result < 0)
      sum.errors++;
    switch (e->op)
      {
      case GSP_IO_OPEN: case GSP_IO_CONNECT: case GSP_IO_ACCEPT:
        sum.opens++;
        break;
      case GSP_IO_READ: case GSP_IO_RECV:
        sum.reads++;
        if (e->result > 0)
          sum.bytesRead += (uint64_t)e->result;
        break;
      case GSP_IO_WRITE: case GSP_IO_SEND:
        sum.writes++;
        if (e->result > 0)
          sum.bytesWritten += (uint64_t)e->result;
        break;
      case GSP_IO_SYNC:
        sum.syncs++;
        break;
      default:
        break;
      }
  }];
  return [[by allValues] sortedArrayUsingComparator:
    ^NSComparisonResult(GSPIOSummary *a, GSPIOSummary *b) {
      if (a.totalDuration != b.totalDuration)
        return a.totalDuration > b.totalDuration ? NSOrderedAscending : NSOrderedDescending;
      return [a.name compare: b.name];
    }];
}

- (void) bytesForNetwork: (BOOL)network read: (double *)rd written: (double *)wr
                 buckets: (NSUInteger)nb start: (GSPTime)start end: (GSPTime)end
{
  const GSPIOEvent *ev = _process.ioEvents;
  memset(rd, 0, nb * sizeof(double));
  memset(wr, 0, nb * sizeof(double));
  if (end <= start || nb == 0)
    return;
  for (NSUInteger i = 0; i < [_names count]; i++)
    {
      const GSPIOEvent *e = &ev[i];
      if ((BOOL)_network[i] != network || e->result <= 0
          || e->time < start || e->time >= end)
        continue;
      NSUInteger b = (NSUInteger)((double)(e->time - start) / (double)(end - start) * nb);
      if (b >= nb)
        b = nb - 1;
      if (e->op == GSP_IO_READ || e->op == GSP_IO_RECV)
        rd[b] += (double)e->result;
      else if (e->op == GSP_IO_WRITE || e->op == GSP_IO_SEND)
        wr[b] += (double)e->result;
    }
}

- (GSPCallTree *) callTreeForNetwork: (BOOL)network from: (GSPTime)start
                                  to: (GSPTime)end options: (NSUInteger)options
{
  const GSPIOEvent *ev = _process.ioEvents;
  NSIndexSet *set = [self eventsForNetwork: network from: start to: end];
  GSPWeightedStack *in = malloc(([set count] + 1) * sizeof(GSPWeightedStack));
  __block NSUInteger used = 0;
  [set enumerateIndexesUsingBlock: ^(NSUInteger i, BOOL *stop) {
    in[used].stack = ev[i].stack;
    in[used].tid = ev[i].tid;
    in[used].weight = ev[i].duration ? ev[i].duration : 1;
    used++;
  }];
  GSPCallTree *tree = [[GSPCallTree alloc] initWithProcess: _process];
  tree.options = options;
  tree.weightUnit = @"ns";
  [tree buildFromStacks: in count: used];
  free(in);
  return tree;
}

@end
