/* GSPerformanceTests - unit tests for the analysis framework, run with
   tools-xctest (`make check` in this directory).  */

#import <XCTest/XCTest.h>
#import <GSPerformance/GSPerformance.h>
#import "TraceBuilder.h"
#import "Dashboard/PDRecordingStatus.h"
#include <errno.h>
#if defined(__linux__)
#import "GSPerformance/GSPChildTask.h"
#include <fcntl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#endif

#include "GSPerformance/GSPELF.h"
#if defined(__linux__)
#include <zlib.h>
#endif
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* ELF gABI values used by this fixture. Keep these file-local: platforms
   without <elf.h> need not define constants unused by the production reader. */
enum
{
  FixtureSHTSymtab = 2,
  FixtureSHTStrtab = 3,
  FixtureSHTNote = 7,
  FixtureSHTDynsym = 11,
  FixtureSTTFunc = 2
};

/* Tiny real ELF tables exercise the reader without compiler/debug packages. */
static NSData *
symbol_elf_fixture(NSData *buildID, BOOL richer)
{
  NSMutableData *data = [NSMutableData dataWithLength: 2048];
  uint8_t *bytes = data.mutableBytes;
  Elf64_Ehdr *header = (Elf64_Ehdr *)bytes;
  memcpy(header->e_ident, "\177ELF\2\1\1", 7);
  header->e_type = 3;
  header->e_machine = 62;
  header->e_version = 1;
  header->e_ehsize = sizeof(*header);
  header->e_shoff = 1024;
  header->e_shentsize = sizeof(Elf64_Shdr);
  header->e_shnum = 4;
  Elf64_Shdr *sections = (Elf64_Shdr *)(bytes + 1024);
  uint32_t note[] = { 4, (uint32_t)buildID.length, 3 };
  memcpy(bytes + 128, note, sizeof(note));
  memcpy(bytes + 140, "GNU", 4);
  if (buildID.length)
    memcpy(bytes + 144, buildID.bytes, buildID.length);
  sections[1].sh_type = FixtureSHTNote;
  sections[1].sh_offset = 128;
  sections[1].sh_size = 16 + ((buildID.length + 3) & ~3u);
  const char names[] = "\0exported\0hidden_runtime\0another_hidden\0";
  memcpy(bytes + 256, names, sizeof(names));
  sections[2].sh_type = FixtureSHTStrtab;
  sections[2].sh_offset = 256;
  sections[2].sh_size = sizeof(names);
  sections[3].sh_type = richer ? FixtureSHTSymtab : FixtureSHTDynsym;
  sections[3].sh_offset = 512;
  sections[3].sh_size = (richer ? 3 : 1) * sizeof(Elf64_Sym);
  sections[3].sh_link = 2;
  sections[3].sh_entsize = sizeof(Elf64_Sym);
  Elf64_Sym *symbols = (Elf64_Sym *)(bytes + 512);
  for (unsigned k = 0; k < (richer ? 3u : 1u); k++)
    {
      symbols[k].st_name = k == 0 ? 1 : k == 1 ? 10 : 25;
      symbols[k].st_info = FixtureSTTFunc;
      symbols[k].st_shndx = 1;
      symbols[k].st_value = 0x1000 + k * 0x100;
      symbols[k].st_size = 0x40;
    }
  return data;
}

/* Exercise path generation at an identical instant, without changing the
   process clock or requiring a recording target. */
@interface GSPRecorder (DefaultPathTests)
+ (NSString *) defaultTracePathForExecutable: (NSString *)path
                                    template: (NSString *)templateName
                                        date: (NSDate *)date;
- (BOOL) prepareBundle: (NSError **)error;
#if defined(__linux__)
- (void) recordWaitFailure: (int)code;
- (void) writeInfo: (BOOL)final;
- (void) notifyFinished;
#endif
@end

#if defined(__linux__)
/* Hold final metadata publication open so completion ordering is observed
   deterministically, without trying to win a polling/scheduling race. */
@interface FinalMetadataGateRecorder : GSPRecorder
@property (nonatomic, strong) NSCondition *metadataGate;
@property (nonatomic) BOOL enteredFinalWrite;
@property (nonatomic) BOOL releaseFinalWrite;
@end
@implementation FinalMetadataGateRecorder
- (void) writeInfo: (BOOL)final
{
  if (final)
    {
      [_metadataGate lock];
      _enteredFinalWrite = YES;
      [_metadataGate broadcast];
      while (!_releaseFinalWrite)
        [_metadataGate wait];
      [_metadataGate unlock];
    }
  [super writeInfo: final];
}
@end

@interface RecorderCompletionObserver : NSObject <GSPRecorderDelegate>
@property (nonatomic, strong) NSError *error;
@property (nonatomic) NSUInteger completions;
@property (nonatomic, strong) GSPTrace *trace;
@property (nonatomic, copy) NSString *notice;
@property (nonatomic) BOOL traceLoadedBeforeNotice;
@end
@implementation RecorderCompletionObserver
- (void) recorder: (GSPRecorder *)recorder didFinishWithError: (NSError *)error
{
  self.error = error;
  self.completions++;
  if (error == nil)
    self.trace = [GSPTrace traceWithPath: recorder.tracePath error: NULL];
}
- (void) recorder: (GSPRecorder *)recorder didFinishWithNotice: (NSString *)notice
{
  self.traceLoadedBeforeNotice = self.trace != nil;
  self.notice = notice;
}
@end
#endif

#define MS 1000000ull

enum
{
  A_MAIN = 0x1000, A_RUN = 0x2000, A_COMPUTE = 0x3000, A_HELPER = 0x4000,
  A_POLL = 0x5000, A_RUNLOOP = 0x6000, A_RECURSE = 0x7000
};

static TraceBuilder *
named_builder(void)
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4242];
  [b name: A_MAIN as: @"main"];
  [b name: A_RUN as: @"-[Worker run]"];
  [b name: A_COMPUTE as: @"-[Worker compute]"];
  [b name: A_HELPER as: @"helper"];
  [b name: A_POLL as: @"poll"];
  [b name: A_RUNLOOP as: @"-[NSRunLoop runMode:beforeDate:]"];
  [b name: A_RECURSE as: @"recurse"];
  [b thread: 4242 name: "synthetic" main: YES at: b.start];
  return b;
}

static GSPCallTreeNode *
child(GSPCallTreeNode *n, NSString *name)
{
  for (GSPCallTreeNode *c in n.children)
    if ([c.name isEqual: name])
      return c;
  return nil;
}

/* Different PCs in one function must remain distinct in per-line trees. */
@interface LineTestSymbols : GSPSymbolicator
@end
@implementation LineTestSymbols
- (NSArray *) symbolsForStack: (uint32_t)stack
{
  GSPSymbol *symbol = [GSPSymbol new];
  symbol.name = @"work"; symbol.imagePath = @"/fixture/app";
  symbol.address = stack == 1 ? 100 : 200;
  return @[symbol];
}
- (NSString *) sourceLocationForFrame: (uint64_t)address index: (NSUInteger)index
{
  return address == 100 ? @"/fixture/work.c:10" : @"/fixture/work.c:20";
}
@end
@interface DisplayTestProcess : GSPProcess
@property (nonatomic, copy) NSArray *displayPosts;
@property (nonatomic, strong) GSPThreadInfo *displayMain;
@end
@implementation DisplayTestProcess
- (NSArray *) signposts { return _displayPosts; }
- (GSPThreadInfo *) mainThread { return _displayMain; }
@end
static GSPSignpost *display_post(NSString *category, NSString *name, uint64_t begin, uint64_t end)
{
  GSPSignpost *post = [GSPSignpost new];
  post.subsystem = @"gsperf.display"; post.category = category; post.name = name;
  post.tid = 1; post.beginTime = begin; post.endTime = end;
  post.isEvent = [category isEqual: @"invalidation"] || [category isEqual: @"diagnostic"];
  post.beginMessage = @"v1 0000000000000000,0000000000000000,4020000000000000,4020000000000000";
  return post;
}

@interface LineTestProcess : GSPProcess
@end
@implementation LineTestProcess
- (GSPSymbolicator *) symbolicator
{
  return [[LineTestSymbols alloc] initWithProcess: self];
}
@end

@interface InlineTestSymbols : LineTestSymbols
@end
@implementation InlineTestSymbols
- (NSArray *) expandedSymbolsForStack: (uint32_t)stack
{
  NSMutableArray *frames = [NSMutableArray array];
  for (NSString *name in (stack == 1 ? @[@"accessor", @"middle", @"caller"] : @[@"caller"]))
    {
      GSPSymbol *symbol = [GSPSymbol new];
      symbol.name = name; symbol.imagePath = @"/fixture/app";
      symbol.isInline = ![name isEqual: @"caller"];
      symbol.address = stack == 1 ? 100 : 200;
      symbol.sourceLocation = stack == 1 ? @"/fixture/work.c:10" : @"/fixture/work.c:20";
      [frames addObject: symbol];
    }
  return frames;
}
@end
@interface InlineTestProcess : GSPProcess
@end
@implementation InlineTestProcess
- (GSPSymbolicator *) symbolicator
{
  return [[InlineTestSymbols alloc] initWithProcess: self];
}
@end

/* A sample in inlined code, as the recording host (with debug files) and
   another host (name-only embedded snapshot) symbolicate it.  */
@interface InlineHostSymbols : GSPSymbolicator
@property (nonatomic) BOOL expandsInline;
@end
@implementation InlineHostSymbols
- (GSPSymbol *) frame: (NSString *)name inline: (BOOL)isInline
{
  GSPSymbol *symbol = [GSPSymbol new];
  symbol.name = name; symbol.imagePath = @"/fixture/gsperf.dll";
  symbol.isInline = isInline; symbol.address = 100;
  return symbol;
}
- (NSArray *) symbolsForStack: (uint32_t)stack
{
  return stack == 1 ? @[[self frame: @"gsp_signpost_emit" inline: NO], [self frame: @"main" inline: NO]]
                    : @[[self frame: @"main" inline: NO]];
}
- (NSArray *) expandedSymbolsForStack: (uint32_t)stack
{
  if (!_expandsInline || stack != 1)
    return [self symbolsForStack: stack];
  return @[[self frame: @"active" inline: YES], [self frame: @"gsp_signpost_emit" inline: NO],
           [self frame: @"main" inline: NO]];
}
@end
@interface InlineHostProcess : GSPProcess
@property (nonatomic) BOOL expandsInline;
@end
@implementation InlineHostProcess
- (GSPSymbolicator *) symbolicator
{
  InlineHostSymbols *symbols = [[InlineHostSymbols alloc] initWithProcess: self];
  symbols.expandsInline = _expandsInline;
  return symbols;
}
@end

static NSArray *
top_rows(GSPCallTree *tree)
{
  NSMutableArray *rows = [NSMutableArray array];
  for (GSPCallTreeNode *node in tree.root.children)
    [rows addObject: [NSString stringWithFormat: @"%@ %llu/%llu", node.name,
      (unsigned long long)node.selfWeight, (unsigned long long)node.totalWeight]];
  return [rows sortedArrayUsingSelector: @selector(compare:)];
}

/* Counts deallocations, to see that a raising -initWithProcess: does not
   leave its half-built object behind.  */
static unsigned dropped_analyses;
@interface CountingAllocationAnalysis : GSPAllocationAnalysis
@end
@implementation CountingAllocationAnalysis
- (void) dealloc { dropped_analyses++; }
@end

/* An exception that records when it is deallocated, for the rethrow test.  */
static int rethrow_probe_deallocated;
@interface RethrowProbe : NSException
@end
@implementation RethrowProbe
- (void) dealloc { rethrow_probe_deallocated++; }
@end

/* The pattern the Dashboard and gstrace use: catch, and rethrow what is
   not ours.  With a strong catch variable, clang 19 with libobjc2 2.3 and
   gnustep-base 1.31 (-fobjc-arc-exceptions) was seen to free the exception
   before the outer handler got it; __unsafe_unretained avoids that.  */
static void
rethrow_probe(void)
{
  @try
    {
      @throw [RethrowProbe exceptionWithName: @"RethrowProbe" reason: @"probe" userInfo: nil];
    }
  @catch (__unsafe_unretained NSException *e)
    {
      if (![[e name] isEqual: NSMallocException])
        @throw;
    }
}

@interface GSPerformanceTests : XCTestCase
@end

/* The class lookup zombies are named with in -resolve.  */
@interface GSPProcess (TagLookupForTests)
- (NSString *) classNameForAddress: (uint64_t)address before: (GSPTime)time;
@end

@implementation GSPerformanceTests
{
  NSMutableArray *_bundles;
}

- (void) setUp
{
  _bundles = [NSMutableArray array];
}

- (void) tearDown
{
  for (NSString *p in _bundles)
    [[NSFileManager defaultManager] removeItemAtPath: p error: NULL];
}

- (GSPTrace *) traceFrom: (TraceBuilder *)b name: (NSString *)name instruments: (NSArray *)ids
{
  NSString *path = [b writeBundleNamed: name instruments: ids];
  [_bundles addObject: path];
  NSError *error = nil;
  GSPTrace *t = [GSPTrace traceWithPath: path error: &error];
  XCTAssertNotNil(t, @"%@", error);
  return t;
}

- (void) testFinishedAllocationAnalysisMatchesExpandedRecords
{
  TraceBuilder *b = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10 };
  [b stack: 1 frames: frames count: 1];
  [b allocAt: b.start + MS address: 0x10000 size: 32 stack: 1];
  [b allocAt: b.start + 2 * MS address: 0x20000 size: 64 stack: 1];
  [b freeAt: b.start + 3 * MS address: 0x10000];
  [b end: b.start + 4 * MS];
  GSPTrace *t = [self traceFrom: b name: @"compact-analysis" instruments: nil];
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: t.targetProcess];
  double before[4], after[4];
  [a liveBytes: before buckets: 4 start: b.start end: b.start + 4 * MS];
  GSPAllocationCategory *summary = [[a categoriesFrom: 0 to: 0] objectAtIndex: 0];
  uint64_t weight = [a callTreeFrom: 0 to: 0 persistentOnly: NO options: 0].totalWeight;
  const GSPAllocationRecord *records = a.records;
  XCTAssertEqual(records[0].address, (uint64_t)0x10000);
  XCTAssertEqual(records[0].freeTime, b.start + 3 * MS);
  XCTAssertEqual(records[0].reserved, (uint32_t)0);
  XCTAssertEqual(records[1].address, (uint64_t)0x20000);
  XCTAssertEqual(records[1].freeTime, (uint64_t)0);
  XCTAssertTrue(a.records == records);
  [a liveBytes: after buckets: 4 start: b.start end: b.start + 4 * MS];
  for (NSUInteger i = 0; i < 4; i++) XCTAssertEqual(before[i], after[i]);
  GSPAllocationCategory *expanded = [[a categoriesFrom: 0 to: 0] objectAtIndex: 0];
  XCTAssertEqual(summary.persistentBytes, expanded.persistentBytes);
  XCTAssertEqual(summary.totalCount, expanded.totalCount);
  XCTAssertEqual(weight, [a callTreeFrom: 0 to: 0 persistentOnly: NO options: 0].totalWeight);
  XCTAssertTrue([t reload: NULL]);
  XCTAssertEqual(records[1].size, (uint64_t)64);
}

/* The allocator of the analysis's row array (GSPAnalysis.m), replaceable
   by tests: refusing_rows_malloc refuses arrays of refused_row_size-byte
   rows and counts the requests for them.  */
extern void *(*GSPAllocationRowsMalloc)(size_t count, size_t size);
static size_t refused_row_size;
static unsigned refused_row_requests;
static void *
refusing_rows_malloc(size_t count, size_t size)
{
  if (size == refused_row_size)
    {
      refused_row_requests++;
      return NULL;
    }
  return count > SIZE_MAX / size ? NULL : malloc(count * size);
}

/* One allocation history, with END (a finished trace: compact rows) and
   without it (an unfinished one: full records): frees, an allocation
   again at a live address with no free, a tag on the block and one 8
   bytes into it (the refcount word), and blocks alive at the end.  */
static TraceBuilder *
compact_equivalence_builder(BOOL finished)
{
  TraceBuilder *b = named_builder();
  uint64_t f1[] = { A_HELPER + 0x10 }, f2[] = { A_MAIN + 0x10 };
  [b stack: 1 frames: f1 count: 1];
  [b stack: 2 frames: f2 count: 1];
  [b string: 7 value: "Widget"];
  [b allocAt: b.start + 1 * MS address: 0x10000 size: 32 stack: 1];
  [b allocAt: b.start + 2 * MS address: 0x20000 size: 64 stack: 2 tid: 3];
  [b tagAt: b.start + 2 * MS + 10 address: 0x20008 classString: 7];
  [b allocAt: b.start + 3 * MS address: 0x30000 size: 48 stack: 1];
  [b tagAt: b.start + 3 * MS + 10 address: 0x30000 classString: 7];
  [b freeAt: b.start + 4 * MS address: 0x10000];
  [b allocAt: b.start + 5 * MS address: 0x30000 size: 96 stack: 2];   /* no free of the 48 */
  [b allocAt: b.start + 6 * MS address: 0x10000 size: 32 stack: 1];
  [b freeAt: b.start + 7 * MS address: 0x20000];
  if (finished)
    [b end: b.start + 8 * MS];
  return b;
}

/* A finished trace's analysis builds only its 16-byte compact rows, never
   48-byte records beside them: with every array of records refused it still
   succeeds, while an unfinished trace's analysis, which needs records,
   raises as it does out of memory. With memory, both give the same rows,
   categories and peak.  */
- (void) testCompactAllocationRowsMatchFullRecords
{
  GSPTrace *ft = [self traceFrom: compact_equivalence_builder(YES) name: @"compact-rows" instruments: nil];
  GSPTrace *ut = [self traceFrom: compact_equivalence_builder(NO) name: @"full-records" instruments: nil];
  XCTAssertTrue(ft.targetProcess.finishedCleanly);
  XCTAssertFalse(ut.targetProcess.finishedCleanly);
  void *(*saved)(size_t, size_t) = GSPAllocationRowsMalloc;
  GSPAllocationAnalysis *c = nil;
  NSString *unfinished = nil;
  unsigned finishedRequests = 0;
  GSPAllocationRowsMalloc = refusing_rows_malloc;
  refused_row_size = sizeof(GSPAllocationRecord);
  refused_row_requests = 0;
  @try
    {
      c = [[GSPAllocationAnalysis alloc] initWithProcess: ft.targetProcess];
      finishedRequests = refused_row_requests;
      @try { (void)[[GSPAllocationAnalysis alloc] initWithProcess: ut.targetProcess]; }
      @catch (NSException *e) { unfinished = [e name]; }
    }
  @finally
    {
      GSPAllocationRowsMalloc = saved;
    }
  XCTAssertNotNil(c, @"finished: analysed with no records array");
  XCTAssertEqual(finishedRequests, 0u, @"finished: no records array requested");
  XCTAssertEqual(refused_row_requests, 1u, @"unfinished: one records array requested");
  XCTAssertEqualObjects(unfinished, NSMallocException);
  GSPAllocationAnalysis *r = [[GSPAllocationAnalysis alloc] initWithProcess: ut.targetProcess];

  XCTAssertEqual(c.recordCount, (NSUInteger)5);
  XCTAssertEqual(r.recordCount, c.recordCount);
  XCTAssertEqual(c.peakLiveBytes, r.peakLiveBytes);
  XCTAssertEqualObjects(c.categoryNames, r.categoryNames);
  NSArray *cc = [c categoriesFrom: 0 to: 0], *rc = [r categoriesFrom: 0 to: 0];
  XCTAssertEqual(cc.count, rc.count);
  for (NSUInteger k = 0; k < cc.count && k < rc.count; k++)
    {
      GSPAllocationCategory *x = cc[k], *y = rc[k];
      XCTAssertEqualObjects(x.name, y.name);
      XCTAssertEqual(x.isObject, y.isObject);
      XCTAssertEqual(x.persistentBytes, y.persistentBytes);
      XCTAssertEqual(x.transientBytes, y.transientBytes);
      XCTAssertEqual(x.totalCount, y.totalCount);
    }
  XCTAssertEqual([c callTreeFrom: 0 to: 0 persistentOnly: NO options: 0].totalWeight,
                 [r callTreeFrom: 0 to: 0 persistentOnly: NO options: 0].totalWeight);

  const GSPAllocationRecord *a = c.records, *b = r.records;
  for (NSUInteger i = 0; i < c.recordCount; i++)
    XCTAssertEqual(memcmp(&a[i], &b[i], sizeof(GSPAllocationRecord)), 0, @"record %lu", (unsigned long)i);
  /* The 48-byte block closed by the allocation again at its address, and
     both tagged blocks (one through the refcount word) in Widget.  */
  XCTAssertEqual(a[2].size, (uint64_t)48);
  XCTAssertEqual(a[2].freeTime, ft.targetProcess.allocationEvents[0].time + 4 * MS);
  uint32_t widget = (uint32_t)[c.categoryNames indexOfObject: @"Widget"];
  XCTAssertEqual(a[1].category, widget);
  XCTAssertEqual(a[2].category, widget);
  XCTAssertEqual(a[4].freeTime, (uint64_t)0);
}

- (void) testStableAllocationSortKeepsEqualTimeFreeOrder
{
  TraceBuilder *b = named_builder();
  for (NSUInteger i = 0; i < 2048; i++)
    {
      uint64_t address = 0x10000 + i * 32;
      [b allocAt: b.start + 2 * MS address: address size: 32 stack: 0];
      [b freeAt: b.start + 2 * MS address: address];
    }
  [b allocAt: b.start + MS address: 0x900000 size: 64 stack: 0];
  [b end: b.start + 3 * MS];
  GSPTrace *trace = [self traceFrom: b name: @"stable-allocation-sort" instruments: nil];
  const GSPAllocationEvent *events = trace.targetProcess.allocationEvents;
  XCTAssertEqual(trace.targetProcess.allocationEventCount, (NSUInteger)4097);
  XCTAssertEqual(events[0].address, (uint64_t)0x900000);
  for (NSUInteger i = 0; i < 2048; i++)
    {
      XCTAssertFalse(events[2 * i + 1].isFree);
      XCTAssertTrue(events[2 * i + 2].isFree);
      XCTAssertEqual(events[2 * i + 1].address, events[2 * i + 2].address);
    }
  GSPAllocationAnalysis *analysis = [[GSPAllocationAnalysis alloc]
    initWithProcess: trace.targetProcess];
  GSPAllocationCategory *all = [[analysis categoriesFrom: 0 to: 0] objectAtIndex: 0];
  XCTAssertEqual(all.persistentBytes, (uint64_t)64);
  XCTAssertEqual(analysis.recordCount, (NSUInteger)2049);
}

/* Threads flush their rings one after another, so events arrive as sorted
   runs that overlap in time. The merge orders them by time and keeps file
   order on ties: run A's event comes before run C's at the same time. */
- (void) testAllocationSortMergesOverlappingRunsStably
{
  TraceBuilder *b = named_builder();
  for (uint64_t k = 0; k < 300; k++)        /* run A */
    [b allocAt: b.start + 10 * k * 1000ull address: 0x100000 + k * 64 size: 16 stack: 0];
  for (uint64_t k = 0; k < 300; k++)        /* run B, between A's events */
    [b allocAt: b.start + (10 * k + 5) * 1000ull address: 0x200000 + k * 64 size: 32 stack: 0];
  for (uint64_t k = 0; k < 300; k++)        /* run C, tied with A */
    [b allocAt: b.start + 10 * k * 1000ull address: 0x300000 + k * 64 size: 48 stack: 0];
  [b allocAt: b.start + 1 * 1000ull address: 0x400000 size: 64 stack: 0];   /* a one-event run */
  [b end: b.start + 10 * MS];
  GSPTrace *trace = [self traceFrom: b name: @"run-merge-allocation-sort" instruments: nil];
  const GSPAllocationEvent *events = trace.targetProcess.allocationEvents;
  XCTAssertEqual(trace.targetProcess.allocationEventCount, (NSUInteger)901);
  NSUInteger i = 0;
  for (uint64_t k = 0; k < 300; k++)
    {
      XCTAssertEqual(events[i++].address, 0x100000 + k * 64);
      XCTAssertEqual(events[i++].address, 0x300000 + k * 64);
      if (k == 0)
        XCTAssertEqual(events[i++].address, (uint64_t)0x400000);
      XCTAssertEqual(events[i++].address, 0x200000 + k * 64);
    }
  for (NSUInteger j = 1; j < 901; j++)
    XCTAssertTrue(events[j - 1].time <= events[j].time);
}

- (void) testAllocationAnalysisMatchesItsLiveBlocksThroughGrowthAndDeletes
{
  /* Enough live blocks to grow the address map several times, freed in a
     scrambled order so deletions shift probe runs, including across the
     end of the table, and addresses reused after their free.  */
  TraceBuilder *b = named_builder();
  enum { POOL = 30000 };
  uint64_t *addr = calloc(POOL, sizeof(uint64_t));
  NSInteger *open = calloc(POOL, sizeof(NSInteger));   /* record index or -1 */
  NSMutableArray *expectFree = [NSMutableArray array]; /* per record */
  NSMutableArray *sizes = [NSMutableArray array];
  uint64_t live = 0, peak = 0, t = b.start, seed = 12345;
  for (NSUInteger k = 0; k < POOL; k++) { addr[k] = 0x10000000ull + k * 48; open[k] = -1; }
  for (NSUInteger step = 0; step < 200000; step++)
    {
      seed = seed * 6364136223846793005ull + 1442695040888963407ull;
      NSUInteger k = (NSUInteger)((seed >> 33) % POOL);
      t += 1000;
      if (open[k] < 0)
        {
          uint64_t size = 16 + ((seed >> 20) & 255);
          [b allocAt: t address: addr[k] size: size stack: 0];
          open[k] = (NSInteger)[sizes count];
          [sizes addObject: @(size)];
          [expectFree addObject: @0];
          live += size; if (live > peak) peak = live;
        }
      else if (((seed >> 12) & 3) != 0 || step > 150000)
        {
          [b freeAt: t address: addr[k]];
          expectFree[open[k]] = @(t);
          live -= [sizes[open[k]] unsignedLongLongValue];
          open[k] = -1;
        }
    }
  [b end: t + MS];
  GSPTrace *trace = [self traceFrom: b name: @"allocation-map-deletes" instruments: nil];
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: trace.targetProcess];
  XCTAssertEqual(a.recordCount, [sizes count]);
  XCTAssertEqual(a.peakLiveBytes, peak);
  NSUInteger wrong = 0;
  for (NSUInteger r = 0; r < a.recordCount && r < [sizes count]; r++)
    if (a.records[r].freeTime != [expectFree[r] unsignedLongLongValue]
        || a.records[r].size != [sizes[r] unsignedLongLongValue])
      wrong++;
  XCTAssertEqual(wrong, (NSUInteger)0);
  free(addr);
  free(open);
}

- (void) testAllocationStacksResolveBeforeAndAfterTheirDefinitions
{
  TraceBuilder *b = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10 };
  [b stack: 1 frames: frames count: 1];
  [b allocAt: b.start + MS address: 0x10000 size: 32 stack: 1];
  [b allocAt: b.start + 2 * MS address: 0x20000 size: 64 stack: 2];
  [b stack: 2 frames: frames count: 1];
  [b end: b.start + 3 * MS];
  GSPTrace *trace = [self traceFrom: b name: @"stack-order" instruments: nil];
  const GSPAllocationEvent *events = trace.targetProcess.allocationEvents;
  XCTAssertEqual(trace.targetProcess.allocationEventCount, (NSUInteger)2);
  XCTAssertTrue(events[0].stack != 0);
  XCTAssertEqual((uint32_t)events[0].stack, (uint32_t)events[1].stack);
  GSPAllocationAnalysis *analysis = [[GSPAllocationAnalysis alloc]
    initWithProcess: trace.targetProcess];
  GSPAllocationCategory *all = [[analysis categoriesFrom: 0 to: 0] objectAtIndex: 0];
  XCTAssertEqual(all.persistentBytes, (uint64_t)96);
}

- (void) testReloadReplacesExecEpochWithoutKeepingOldDefinitions
{
  TraceBuilder *b = [self cpuBuilder];
  [b end: b.start + 50 * MS];
  GSPTrace *trace = [self traceFrom: b name: @"exec-epoch" instruments: nil];
  GSPProcess *old = trace.targetProcess;
  XCTAssertEqual(old.sampleCount, (NSUInteger)4);
  NSString *stream = old.streamPath;
  TraceBuilder *next = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10 };
  [next sampleAt: next.start + MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 7
          frames: frames count: 1];
  [next end: next.start + 2 * MS];
  NSString *path = [next writeBundleNamed: @"exec-replacement" instruments: nil];
  [_bundles addObject: path];
  NSMutableData *data = [NSMutableData dataWithContentsOfFile:
    [path stringByAppendingPathComponent: @"events-4242.bin"]];
  gsp_file_header *header = [data mutableBytes];
  header->start_ns += 1;
  strcpy(header->exe, "/usr/bin/replaced");
  XCTAssertTrue([data writeToFile: stream atomically: YES]);
  XCTAssertTrue([trace reload: NULL]);
  XCTAssertTrue(trace.changedOnLastReload);
  GSPProcess *replaced = trace.targetProcess;
  XCTAssertTrue(replaced != old);
  XCTAssertEqual(replaced.sampleCount, (NSUInteger)1);
  XCTAssertEqual(replaced.samples[0].weight, (uint16_t)7);
  XCTAssertEqualObjects(replaced.executablePath, @"/usr/bin/replaced");
  XCTAssertTrue(replaced.finishedCleanly);
  XCTAssertTrue([trace reload: NULL]);
  XCTAssertFalse(trace.changedOnLastReload);
  XCTAssertTrue(trace.targetProcess == replaced);
}

- (TraceBuilder *) cpuBuilder
{
  TraceBuilder *b = named_builder();
  uint64_t s = b.start;
  uint64_t a[] = { A_COMPUTE + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  uint64_t h[] = { A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  /* written out of time order on purpose */
  [b sampleAt: s + 30 * MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 frames: a count: 3];
  [b sampleAt: s + 10 * MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 frames: a count: 3];
  [b sampleAt: s + 40 * MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 frames: h count: 3];
  [b sampleAt: s + 20 * MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 frames: a count: 3];
  return b;
}


- (void) testGenerationSurvivalUsesIndependentCheckpoint
{
  TraceBuilder *b = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: frames count: 2];
  [b allocAt: b.start + MS address: 0x10000 size: 32 stack: 1];
  [b allocAt: b.start + 2 * MS address: 0x20000 size: 64 stack: 1];
  [b freeAt: b.start + 3 * MS address: 0x10000];
  /* Reuse must not resurrect the first allocation in its generation. */
  [b allocAt: b.start + 4 * MS address: 0x10000 size: 128 stack: 1];
  [b freeAt: b.start + 5 * MS address: 0x20000];
  [b end: b.start + 6 * MS];
  GSPTrace *t = [self traceFrom: b name: @"generations" instruments: nil];
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: t.targetProcess];
  GSPAllocationCategory *early = [a categoriesFrom: b.start to: b.start + 2 * MS][0];
  XCTAssertEqual(early.persistentBytes, (uint64_t)96);
  GSPAllocationCategory *later = [a categoriesFrom: b.start to: b.start + 2 * MS survivingAt: b.start + 4 * MS][0];
  XCTAssertEqual(later.totalBytes, (uint64_t)96);
  XCTAssertEqual(later.persistentBytes, (uint64_t)64);
  XCTAssertEqual([a recordsInCategory: UINT32_MAX from: b.start to: b.start + 2 * MS
    survivingAt: b.start + 4 * MS persistentOnly: YES].count, (NSUInteger)1);
  GSPCallTree *tree = [a callTreeFrom: b.start to: b.start + 2 * MS
    survivingAt: b.start + 4 * MS persistentOnly: YES options: 0];
  XCTAssertEqual(tree.totalWeight, (uint64_t)64);
  GSPAllocationCategory *atFree = [a categoriesFrom: b.start to: b.start + 2 * MS survivingAt: b.start + 5 * MS][0];
  XCTAssertEqual(atFree.persistentBytes, (uint64_t)0);
  GSPAllocationCategory *adjacent = [a categoriesFrom: b.start + 2 * MS + 1 to: 0 survivingAt: 0][0];
  XCTAssertEqual(adjacent.totalBytes, (uint64_t)128);
}

- (void) testComparisonIndependentRangesAndCallPaths
{
  TraceBuilder *b = [self cpuBuilder];
  [b end: b.start + 50 * MS];
  GSPTrace *t = [self traceFrom: b name: @"comparison" instruments: nil];
  NSArray *rows = [GSPComparison compare: t start: b.start end: b.start + 30 * MS
    with: t start: b.start + 31 * MS end: b.start + 50 * MS kind: GSPCompareCPU];
  XCTAssertEqual(rows.count, (NSUInteger)2);
  GSPComparisonRow *compute = rows[0];
  XCTAssertTrue([compute.name hasPrefix: @"-[Worker compute]"]);
  XCTAssertEqualWithAccuracy(compute.before, .003, .000001);
  XCTAssertEqualWithAccuracy(compute.after, 0, .000001);
  NSArray *paths = [GSPComparison compare: t start: b.start end: b.start + 30 * MS
    with: t start: b.start + 31 * MS end: b.start + 50 * MS kind: GSPCompareCPUCallPaths];
  BOOL found = NO;
  for (GSPComparisonRow *row in paths)
    if ([row.name containsString: @" → -[Worker run]"] && [row.name containsString: @" → -[Worker compute]"])
      { found = YES; XCTAssertEqualWithAccuracy(row.before, .003, .000001); }
  XCTAssertTrue(found);
  XCTAssertEqual([GSPComparison compare: t with: t kind: GSPCompareCPUCallPaths].count, (NSUInteger)0);
}

/* One run of a CPU workload: `compute` 1 ms samples in -[Worker compute]. */
- (NSArray *) cpuRuns: (NSArray *)computeSamples tag: (NSString *)tag
{
  NSMutableArray *runs = [NSMutableArray array];
  uint64_t a[] = { A_COMPUTE + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  for (NSNumber *count in computeSamples)
    {
      TraceBuilder *b = named_builder();
      int n = [count intValue];
      for (int i = 0; i < n; i++)
        [b sampleAt: b.start + (uint64_t)(i + 1) * MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 frames: a count: 3];
      [b end: b.start + (uint64_t)(n + 2) * MS];
      [runs addObject: [self traceFrom: b name: [NSString stringWithFormat: @"%@-%lu", tag,
        (unsigned long)runs.count] instruments: nil]];
    }
  return runs;
}

- (void) testRunSetMedianAndRawMAD
{
  XCTAssertEqualWithAccuracy(([GSPComparison medianOf: @[@4, @1, @100, @3, @2]]), 3, 1e-12);
  XCTAssertEqualWithAccuracy(([GSPComparison medianOf: @[@4, @1, @3, @2]]), 2.5, 1e-12);
  /* Raw MAD: |x - 3| = 2 1 0 1 97, median 1 (no 1.4826 sigma scaling). */
  XCTAssertEqualWithAccuracy(([GSPComparison medianAbsoluteDeviationOf: @[@4, @1, @100, @3, @2]]), 1, 1e-12);
  NSArray *empty = @[];
  XCTAssertTrue(isnan([GSPComparison medianOf: empty]));
  NSArray *before = [self cpuRuns: @[@10, @14, @6, @12, @8] tag: @"mad-a"];
  NSArray *after = [self cpuRuns: @[@11, @11, @11] tag: @"mad-b"];
  GSPComparisonRow *row = [GSPComparison compareRuns: before with: after kind: GSPCompareCPU][0];
  XCTAssertTrue([row.name hasPrefix: @"-[Worker compute]"]);
  XCTAssertEqual(row.beforeValues.count, (NSUInteger)5);
  XCTAssertEqualWithAccuracy(row.before, .010, 1e-9);
  XCTAssertEqualWithAccuracy(row.beforeMAD, .002, 1e-9);
  XCTAssertEqualWithAccuracy(row.after, .011, 1e-9);
  XCTAssertEqualWithAccuracy(row.afterMAD, 0, 1e-9);
  /* A CPU function row's floor counts its samples: 0.6745 sqrt(11) = 2.24
     samples, above the 2-sample MAD, so the noise is 1 / 2.24. */
  XCTAssertEqualWithAccuracy(row.noiseFloor, 0.6745 * sqrt(11) * 0.001, 1e-9);
  XCTAssertEqualWithAccuracy(row.noise, 1 / (0.6745 * sqrt(11)), 1e-9);
  GSPComparisonRow *total = [GSPComparison totalForRuns: before with: after kind: GSPCompareCPU];
  XCTAssertEqualWithAccuracy(total.noise, .5, 1e-9);   /* the total keeps the plain floor */
  XCTAssertEqualWithAccuracy(total.before, .010, 1e-9);
  XCTAssertEqualWithAccuracy(total.afterMAD, 0, 1e-9);
}

/* The gate fires only when the change is over the percentage AND outside
   noise; the noise floor keeps MAD-0 sets from firing on one quantum. */
- (void) testRunSetGateTruthTable
{
  double P = 5, k = 3;
  NSArray *ten = [self cpuRuns: @[@10, @10, @10, @10, @10] tag: @"gate-ten"];
  struct { NSArray *after; BOOL fires; const char *why; } cases[] = {
    /* identical runs, MAD 0, +1 sample quantum (+10%): floor 1 ms, 1 < 3 x 1 */
    { [self cpuRuns: @[@11, @11, @11, @11, @11] tag: @"gate-q"], NO, "one quantum on a MAD-0 set" },
    /* +100%, far outside noise */
    { [self cpuRuns: @[@20, @20, @20, @20, @20] tag: @"gate-2x"], YES, "doubled" },
    /* +40% median but spread 2 ms: 4 < 3 x 2 */
    { [self cpuRuns: @[@14, @18, @10, @16, @12] tag: @"gate-noisy"], NO, "within noise" },
    /* faster is never a regression */
    { [self cpuRuns: @[@5, @5, @5, @5, @5] tag: @"gate-fast"], NO, "faster" },
  };
  for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++)
    {
      GSPComparisonRow *total = [GSPComparison totalForRuns: ten with: cases[i].after kind: GSPCompareCPU];
      XCTAssertEqual([GSPComparison row: total regressesAbove: P noiseK: k], cases[i].fires, @"%s", cases[i].why);
    }
  /* Outside noise but under the percentage: +4 ms on 100 ms is 4%. */
  NSArray *hundred = [self cpuRuns: @[@100, @100, @100] tag: @"gate-100"];
  GSPComparisonRow *small = [GSPComparison totalForRuns: hundred
    with: [self cpuRuns: @[@104, @104, @104] tag: @"gate-104"] kind: GSPCompareCPU];
  XCTAssertEqualWithAccuracy(small.noiseFloor, .001, 1e-9);
  XCTAssertFalse([GSPComparison row: small regressesAbove: P noiseK: k]);
  XCTAssertTrue([GSPComparison row: small regressesAbove: 3 noiseK: k]);
  /* 0.5% of the median sets the floor once it exceeds one quantum. */
  NSArray *big = [self cpuRuns: @[@400, @400, @400] tag: @"gate-400"];
  GSPComparisonRow *floor = [GSPComparison totalForRuns: big with: big kind: GSPCompareCPU];
  XCTAssertEqualWithAccuracy(floor.noiseFloor, .002, 1e-9);
  /* A row whose median does not move is not listed, even if one run moved. */
  NSArray *oneRun = [self cpuRuns: @[@10, @10, @14, @10, @10] tag: @"gate-one-run"];
  XCTAssertEqual(([GSPComparison compareRuns: ten with: oneRun kind: GSPCompareCPU].count), (NSUInteger)0);
  /* Plain rows keep the old single-run behaviour: no noise test. */
  GSPComparisonRow *plain = [GSPComparison totalFor: ten[0] with: [self cpuRuns: @[@11] tag: @"gate-plain"][0]
    kind: GSPCompareCPU];
  XCTAssertFalse(plain.isRunSetRow);
  XCTAssertTrue(isnan(plain.noise));
  XCTAssertTrue([GSPComparison row: plain regressesAbove: P noiseK: k]);
  XCTAssertFalse([GSPComparison row: plain regressesAbove: NAN noiseK: k]);
}

/* A synthetic run set of CPU runs: bundle paths laid out as gstrace writes
   them, Info.plists stamped as a --repeat recording stamps them. */
- (NSString *) runSetWith: (NSArray *)computeSamples entries: (NSMutableArray *)entries
                   launch: (NSDictionary *)launch identifier: (NSString *)identifier
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSArray *traces = [self cpuRuns: computeSamples tag: @"set"];
  NSString *setPath = [traces[0] path];
  [fm createDirectoryAtPath: [setPath stringByAppendingPathComponent: @"runs"]
    withIntermediateDirectories: YES attributes: nil error: NULL];
  for (NSUInteger k = 1; k <= traces.count; k++)
    {
      NSString *dest = [GSPRunSet pathForRun: k inRunSet: setPath];
      if (k > 1)
        XCTAssertTrue([fm moveItemAtPath: [traces[k - 1] path] toPath: dest error: NULL]);
      NSString *infoPath = [dest stringByAppendingPathComponent: @"Info.plist"];
      NSMutableDictionary *info = [[NSDictionary dictionaryWithContentsOfFile: infoPath] mutableCopy];
      [info addEntriesFromDictionary: launch];
      info[@"RunSetIdentifier"] = identifier; info[@"RunSetIndex"] = @(k);
      info[@"CaptureStatus"] = @"complete";
      [info writeToFile: infoPath atomically: YES];
      [entries addObject: [@{@"Index": @(k), @"Path": k == 1 ? @"." : [NSString stringWithFormat: @"runs/%lu.gstrace", (unsigned long)k],
        @"StartDate": [NSDate date], @"WallSeconds": @0.5, @"ExitCode": @0, @"Capture": @"complete"} mutableCopy]];
    }
  return setPath;
}

- (void) testRunSetReaderChecksEveryRun
{
  NSDictionary *launch = @{@"TargetPath": @"/fixture/cburn", @"Arguments": @[@"-x"], @"Template": @"Synthetic",
    @"Instruments": @[], @"SampleIntervalMicroseconds": @1000, @"WorkingDirectory": @"",
    @"EnvironmentAdditions": @{@"A": @"1"}};
  NSMutableArray *entries = [NSMutableArray array];
  NSString *path = [self runSetWith: @[@10, @11, @12, @13] entries: entries launch: launch identifier: @"ID-1"];
  NSError *error = nil;
  XCTAssertFalse([GSPRunSet isRunSetAtPath: path]);
  XCTAssertTrue([GSPRunSet writeRunSetAtPath: path identifier: @"ID-1" launch: launch requested: 4
    warmup: 1 keepGoing: NO runs: entries error: &error], @"%@", error);
  XCTAssertTrue([GSPRunSet isRunSetAtPath: path]);
  GSPRunSet *set = [GSPRunSet runSetWithPath: path error: &error];
  XCTAssertNotNil(set, @"%@", error);
  XCTAssertEqual(set.usableRuns.count, (NSUInteger)4);
  XCTAssertEqual(set.warmupRuns, (NSUInteger)1);
  NSArray *traces = [set usableTraces: &error];
  XCTAssertEqual(traces.count, (NSUInteger)4);
  XCTAssertEqualWithAccuracy([GSPComparison totalForRuns: traces with: traces kind: GSPCompareCPU].before, .0115, 1e-9);

  /* Run 2 incomplete; run 3 launched with other arguments; run 4 from
     another set.  Only run 1 stays usable, and each says why. */
  entries[1][@"Capture"] = @"incomplete";
  NSString *info3 = [[GSPRunSet pathForRun: 3 inRunSet: path] stringByAppendingPathComponent: @"Info.plist"];
  NSMutableDictionary *i3 = [[NSDictionary dictionaryWithContentsOfFile: info3] mutableCopy];
  i3[@"Arguments"] = @[@"-y"]; [i3 writeToFile: info3 atomically: YES];
  NSString *info4 = [[GSPRunSet pathForRun: 4 inRunSet: path] stringByAppendingPathComponent: @"Info.plist"];
  NSMutableDictionary *i4 = [[NSDictionary dictionaryWithContentsOfFile: info4] mutableCopy];
  i4[@"RunSetIdentifier"] = @"ID-2"; [i4 writeToFile: info4 atomically: YES];
  XCTAssertTrue([GSPRunSet writeRunSetAtPath: path identifier: @"ID-1" launch: launch requested: 4
    warmup: 1 keepGoing: YES runs: entries error: &error]);
  set = [GSPRunSet runSetWithPath: path error: &error];
  XCTAssertEqual(set.usableRuns.count, (NSUInteger)1);
  XCTAssertTrue([[set.runs[1] problem] containsString: @"incomplete"]);
  XCTAssertTrue([[set.runs[2] problem] containsString: @"Arguments"]);
  XCTAssertTrue([[set.runs[3] problem] containsString: @"different run set"]);

  /* A non-zero exit is not usable; a path that climbs out is refused. */
  entries[1][@"Capture"] = @"complete"; entries[1][@"ExitCode"] = @3;
  entries[2][@"Path"] = @"../escape.gstrace";
  [GSPRunSet writeRunSetAtPath: path identifier: @"ID-1" launch: launch requested: 4
    warmup: 1 keepGoing: YES runs: entries error: NULL];
  set = [GSPRunSet runSetWithPath: path error: &error];
  XCTAssertTrue([[set.runs[1] problem] containsString: @"status 3"]);
  XCTAssertTrue([[set.runs[2] problem] containsString: @"outside"]);

  /* A run stopped by Ctrl-C measured only part of the workload. */
  entries[0][@"Interrupted"] = @YES;
  [GSPRunSet writeRunSetAtPath: path identifier: @"ID-1" launch: launch requested: 4
    warmup: 1 keepGoing: YES runs: entries error: NULL];
  set = [GSPRunSet runSetWithPath: path error: &error];
  XCTAssertTrue([[set.runs[0] problem] containsString: @"stopped early"]);
  XCTAssertEqual(set.usableRuns.count, (NSUInteger)0);

  /* A newer format is refused by name, not misread. */
  NSString *plistPath = [path stringByAppendingPathComponent: GSPRunSetFileName];
  NSMutableDictionary *plist = [[NSDictionary dictionaryWithContentsOfFile: plistPath] mutableCopy];
  plist[@"FormatVersion"] = @2; [plist writeToFile: plistPath atomically: YES];
  error = nil;
  XCTAssertNil([GSPRunSet runSetWithPath: path error: &error]);
  XCTAssertTrue([error.localizedDescription containsString: @"version 2"]);
}

/* A thread named after it registered (-[NSThread setName:]) keeps its
   start time and takes the later name; an empty rename is ignored. */
- (void) testThreadRenameRecordUpdatesNameOnly
{
  TraceBuilder *b = named_builder();
  [b thread: 5001 name: "httpish" main: NO at: b.start + MS];
  [b rename: 5001 to: "http-worker-0" at: b.start + 5 * MS];
  [b thread: 5002 name: "httpish" main: NO at: b.start + 2 * MS];
  [b rename: 5002 to: "" at: b.start + 6 * MS];
  [b end: b.start + 10 * MS];
  GSPTrace *t = [self traceFrom: b name: @"rename" instruments: nil];
  GSPThreadInfo *worker = nil, *other = nil;
  for (GSPThreadInfo *info in t.targetProcess.sortedThreads)
    {
      if (info.tid == 5001) worker = info;
      if (info.tid == 5002) other = info;
    }
  XCTAssertEqualObjects(worker.name, @"http-worker-0");
  XCTAssertEqual(worker.startTime, b.start + MS);
  XCTAssertEqualObjects(worker.displayName, @"http-worker-0 5001");
  XCTAssertEqualObjects(other.name, @"httpish");
}

/* The writer's rename record can reach the stream before the thread's own
   registration record, which is buffered on the thread (an NSThread pool
   named at start, renamed by the writer's refresh before the thread's
   buffer is flushed).  Names follow record time, not stream order: the
   later rename wins over the earlier registration that arrives after it,
   and a later registration (a reused tid) still replaces an older name. */
- (void) testThreadRenameBeforeRegistrationInStreamKeepsTheRename
{
  TraceBuilder *b = named_builder();
  [b rename: 5001 to: "http-worker-0" at: b.start + 7 * MS];
  [b thread: 5001 name: "httpish" main: NO at: b.start + 4 * MS];
  [b thread: 5002 name: "httpish" main: NO at: b.start + 2 * MS];
  [b rename: 5002 to: "old-name" at: b.start + 3 * MS];
  [b thread: 5002 name: "fresh" main: NO at: b.start + 8 * MS];
  [b end: b.start + 10 * MS];
  GSPTrace *t = [self traceFrom: b name: @"rename-order" instruments: nil];
  GSPThreadInfo *worker = nil, *other = nil;
  for (GSPThreadInfo *info in t.targetProcess.sortedThreads)
    {
      if (info.tid == 5001) worker = info;
      if (info.tid == 5002) other = info;
    }
  XCTAssertEqualObjects(worker.name, @"http-worker-0");
  XCTAssertEqual(worker.startTime, b.start + 4 * MS);
  XCTAssertEqualObjects(other.name, @"fresh");
}

/* Partial leaves name syscalls by the target's architecture: x86_64 and
   aarch64 number them differently; unknown numbers stay raw. */
- (void) testSyscallNamesPerArchitecture
{
  XCTAssertEqualObjects(GSPSyscallName(202, @"x86_64"), @"futex");
  XCTAssertEqualObjects(GSPSyscallName(45, @"x86_64"), @"recvfrom");
  XCTAssertEqualObjects(GSPSyscallName(98, @"aarch64"), @"futex");
  XCTAssertEqualObjects(GSPSyscallName(207, @"aarch64"), @"recvfrom");
  XCTAssertEqualObjects(GSPSyscallName(202, @"aarch64"), @"accept");
  XCTAssertNil(GSPSyscallName(202, @"i386"));
  XCTAssertNil(GSPSyscallName(-1, @"x86_64"));
  XCTAssertNil(GSPSyscallName(100000, @"x86_64"));
  XCTAssertNil(GSPSyscallName(202, nil));
  XCTAssertEqualObjects(GSPPartialLeafSyscallLabel(45, YES, @"x86_64"), @"recvfrom, syscall 45");
  XCTAssertEqualObjects(GSPPartialLeafSyscallLabel(100000, YES, @"x86_64"), @"syscall 100000");
  XCTAssertEqualObjects(GSPPartialLeafSyscallLabel(-1, YES, @"x86_64"), @"in-kernel wait outside a syscall, e.g. a page fault");
  XCTAssertEqualObjects(GSPPartialLeafSyscallLabel(-1, NO, @"x86_64"),
                        @"in-kernel wait, syscall unknown: woke before its syscall was read");
  XCTAssertEqualObjects(GSPPartialLeafSyscallLabel(-1, NO, nil),
                        @"in-kernel wait, syscall unknown: woke before its syscall was read");
  XCTAssertFalse([GSPPartialLeafSyscallLabel(-1, NO, @"x86_64") containsString: @"-1"]);
}

- (void) testComparisonClipsSignpostsAndBoundsLaterLeaks
{
  TraceBuilder *b = named_builder();
  [b string: 1 value: "Work"]; [b string: 2 value: "PointsOfInterest"];
  [b signpostAt: b.start + MS kind: GSP_SIGNPOST_BEGIN spid: 1 name: 1 category: 2 message: ""];
  [b signpostAt: b.start + 4 * MS kind: GSP_SIGNPOST_END spid: 1 name: 1 category: 2 message: ""];
  [b signpostAt: b.start + 5 * MS kind: GSP_SIGNPOST_BEGIN spid: 2 name: 1 category: 2 message: ""];
  [b leakSnapshot: 1 at: b.start + 2 * MS leaks: @[@[@0x10000, @32, @0, @0]]];
  [b leakSnapshot: 2 at: b.start + 6 * MS leaks: @[@[@0x10000, @32, @0, @0], @[@0x20000, @32, @0, @0]]];
  [b end: b.start + 7 * MS];
  GSPTrace *t = [self traceFrom: b name: @"comparison-boundaries" instruments: nil];
  NSArray *rows = [GSPComparison compare: t start: b.start end: b.start + 3 * MS
    with: t start: b.start end: b.start + 7 * MS kind: GSPCompareSignposts];
  XCTAssertEqual(rows.count, (NSUInteger)1);
  XCTAssertEqualWithAccuracy([(GSPComparisonRow *)rows[0] after], .003, .000001);
  XCTAssertEqualWithAccuracy([(GSPComparisonRow *)rows[0] before], .002, .000001);
  XCTAssertEqual([(GSPComparisonRow *)rows[0] beforeCount], (uint64_t)1);
  XCTAssertEqual([(GSPComparisonRow *)rows[0] afterCount], (uint64_t)2);
  rows = [GSPComparison compare: t start: b.start end: b.start + 3 * MS
    with: t start: b.start end: b.start + 7 * MS kind: GSPCompareLeaks];
  XCTAssertEqual(rows.count, (NSUInteger)1);
  XCTAssertEqualWithAccuracy([(GSPComparisonRow *)rows[0] before], 32, .001);
  XCTAssertEqualWithAccuracy([(GSPComparisonRow *)rows[0] after], 64, .001);
}

- (void) testHangEvidenceUsesMainThreadAndOverlappingIO
{
  TraceBuilder *b = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  [b sampleAt: b.start + 10 * MS tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: frames count: 2];
  [b sampleAt: b.start + 20 * MS tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: frames count: 2];
  [b sampleAt: b.start + 15 * MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 7 frames: frames count: 2];
  [b sampleAt: b.start + 15 * MS tid: 9999 kind: GSP_SAMPLE_CPU weight: 100 frames: frames count: 2];
  [b ioAt: b.start duration: 15 * MS tid: 4242];
  [b ioAt: b.start duration: MS tid: 4242];
  [b ioAt: b.start + 15 * MS duration: MS tid: 9999];
  [b end: b.start + 30 * MS];
  GSPTrace *t = [self traceFrom: b name: @"hang-evidence" instruments: nil];
  GSPHangAnalysis *a = [[GSPHangAnalysis alloc] initWithProcess: t.targetProcess thresholdSeconds: .25];
  GSPHang *h = [GSPHang new]; h.startTime = b.start + 10 * MS; h.endTime = b.start + 20 * MS;
  NSDictionary *e = [a evidenceForHang: h];
  XCTAssertEqual([e[@"wallSamples"] unsignedIntegerValue], (NSUInteger)2);
  XCTAssertEqualWithAccuracy([e[@"cpuSeconds"] doubleValue], .007, .000001);
  XCTAssertEqual([e[@"ioIndices"] count], (NSUInteger)1);
  XCTAssertEqual([a wallTreeForHang: h options: 0].totalWeight, (uint64_t)2);
  XCTAssertTrue([e[@"cpuRecorded"] boolValue]);
  XCTAssertTrue([e[@"ioRecorded"] boolValue]);
}

- (void) testHangEvidenceSaysWhenCPUAndIOWereNotRecorded
{
  /* Hangs alone: wall samples only, no CPU samples and no I/O events.  */
  TraceBuilder *b = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  [b sampleAt: b.start + 10 * MS tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: frames count: 2];
  [b sampleAt: b.start + 20 * MS tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: frames count: 2];
  [b end: b.start + 30 * MS];
  GSPTrace *t = [self traceFrom: b name: @"hang-evidence-unrecorded" instruments: nil];
  GSPHangAnalysis *a = [[GSPHangAnalysis alloc] initWithProcess: t.targetProcess thresholdSeconds: .25];
  GSPHang *h = [GSPHang new]; h.startTime = b.start + 10 * MS; h.endTime = b.start + 20 * MS;
  NSDictionary *e = [a evidenceForHang: h];
  XCTAssertEqual([e[@"wallSamples"] unsignedIntegerValue], (NSUInteger)2);
  XCTAssertFalse([e[@"cpuRecorded"] boolValue]);
  XCTAssertFalse([e[@"ioRecorded"] boolValue]);
}

#if !defined(_WIN32)
/* The AppImage's llvm-addr2line is found from the program's own path:
   gstrace in usr/runtime/bin and the app in usr/app/<app>.app both pick
   usr/runtime/bin/llvm-addr2line; GSP_ADDR2LINE still wins; without the
   packaged tool the host search is unchanged.  */
- (void) testPackagedAddr2lineIsPreferredByExecutablePath
{
  XCTAssertEqualObjects([GSPSymbolicator bundledAddr2lineCandidatesForExecutable: @"/a/usr/app/X.app/X"],
    (@[@"/a/usr/app/X.app/llvm-addr2line", @"/a/usr/app/runtime/bin/llvm-addr2line",
       @"/a/usr/runtime/bin/llvm-addr2line", @"/a/runtime/bin/llvm-addr2line"]));
  XCTAssertEqual([[GSPSymbolicator bundledAddr2lineCandidatesForExecutable: nil] count], (NSUInteger)0);
  XCTAssertEqual([[GSPSymbolicator bundledAddr2lineCandidatesForExecutable: @"gstrace"] count], (NSUInteger)0);

  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat: @"gsp-packaged-addr2line-%d", getpid()]];
  [fm removeItemAtPath: root error: NULL];
  NSString *bin = [root stringByAppendingPathComponent: @"usr/runtime/bin"];
  NSString *appDir = [root stringByAppendingPathComponent: @"usr/app/PerformanceDashboard.app"];
  XCTAssertTrue([fm createDirectoryAtPath: bin withIntermediateDirectories: YES attributes: nil error: NULL]);
  XCTAssertTrue([fm createDirectoryAtPath: appDir withIntermediateDirectories: YES attributes: nil error: NULL]);
  NSString *gstrace = [bin stringByAppendingPathComponent: @"gstrace-bin"];
  NSString *app = [appDir stringByAppendingPathComponent: @"PerformanceDashboard"];
  NSString *tool = [bin stringByAppendingPathComponent: @"llvm-addr2line"];
  NSString *other = [root stringByAppendingPathComponent: @"other-addr2line"];
  NSData *script = [@"#!/bin/sh\nexit 0\n" dataUsingEncoding: NSUTF8StringEncoding];
  for (NSString *path in @[gstrace, app, tool, other])
    XCTAssertTrue([fm createFileAtPath: path contents: script
                            attributes: @{ NSFilePosixPermissions: @0755 }]);

  NSString *host = [GSPSymbolicator addr2linePathForExecutable: nil environment: @{}];
  XCTAssertFalse([host hasPrefix: root]);
  XCTAssertEqualObjects([GSPSymbolicator addr2linePathForExecutable: gstrace environment: @{}], tool);
  XCTAssertEqualObjects([GSPSymbolicator addr2linePathForExecutable: app environment: @{}], tool);
  XCTAssertEqualObjects([GSPSymbolicator addr2linePathForExecutable: app
                                                        environment: @{ @"GSP_ADDR2LINE": other }], other);
  /* A packaged file that is not executable, or none at all: the host's. */
  XCTAssertTrue([fm setAttributes: @{ NSFilePosixPermissions: @0644 } ofItemAtPath: tool error: NULL]);
  XCTAssertEqualObjects([GSPSymbolicator addr2linePathForExecutable: gstrace environment: @{}], host);
  XCTAssertTrue([fm removeItemAtPath: tool error: NULL]);
  XCTAssertEqualObjects([GSPSymbolicator addr2linePathForExecutable: gstrace environment: @{}], host);
  XCTAssertEqualObjects([GSPSymbolicator addr2linePathForExecutable: app environment: @{}], host);
  [fm removeItemAtPath: root error: NULL];
}
#endif

- (void) testSourceMappingsPreserveDrivesAndDirectoryBoundaries
{
  XCTAssertEqualObjects([GSPSymbolicator executableSearchPathInEnvironment: @{ @"PATH": @"/tools" }], @"/tools");
#if defined(_WIN32)
  XCTAssertEqualObjects([GSPSymbolicator executableSearchPathInEnvironment: @{ @"Path": @"C:/tools" }], @"C:/tools");
#else
  XCTAssertNil([GSPSymbolicator executableSearchPathInEnvironment: @{ @"Path": @"/tools" }]);
#endif
  NSDictionary *maps = @{ @"C:/build": @"/local", @"C:/build/project": @"/chosen" };
  NSDictionary *info = [GSPSymbolicator sourceFileAndLine: @"C:\\build\\project\\file.m:42" mappings: maps];
  XCTAssertEqualObjects(info[@"path"], @"/chosen/file.m");
  XCTAssertEqual([info[@"line"] integerValue], (NSInteger)42);
  info = [GSPSymbolicator sourceFileAndLine: @"C:/builder/file.m:3" mappings: maps];
  XCTAssertEqualObjects(info[@"path"], @"C:/builder/file.m");
  info = [GSPSymbolicator sourceFileAndLine: @"file.m:2" mappings: @{ @".": @"/checkout" }];
  XCTAssertEqualObjects(info[@"path"], @"/checkout/file.m");
  XCTAssertNil([GSPSymbolicator sourceFileAndLine: @"??:0" mappings: maps]);
  XCTAssertNil([GSPSymbolicator sourceFileAndLine: @"file.m:-1" mappings: maps]);
  XCTAssertNil([GSPSymbolicator sourceFileAndLine: @"file.m:12junk" mappings: maps]);
  XCTAssertNil([GSPSymbolicator sourceFileAndLine: nil mappings: maps]);
  /* Line 0 is DWARF's "no source line": a known file is still named.  */
  XCTAssertNil([GSPSymbolicator sourceFileAndLine: @"/src/TRLayoutNode.m:0" mappings: maps]);
  XCTAssertEqualObjects([GSPSymbolicator sourceLabelForLocation: @"/src/TRLayoutNode.m:0"],
                        @"[/src/TRLayoutNode.m: no line number]");
  XCTAssertEqualObjects([GSPSymbolicator sourceLabelForLocation: @"C:\\src\\a.m:?"], @"[C:/src/a.m: no line number]");
  XCTAssertEqualObjects([GSPSymbolicator sourceLabelForLocation: @"/src/a.m:7"], @"/src/a.m:7");
  XCTAssertEqualObjects([GSPSymbolicator sourceLabelForLocation: @"??:0"], @"[source unavailable]");
  XCTAssertEqualObjects([GSPSymbolicator sourceLabelForLocation: @"??:?"], @"[source unavailable]");
  XCTAssertEqualObjects([GSPSymbolicator sourceLabelForLocation: @"/src/a.m:12junk"], @"[source unavailable]");
  XCTAssertEqualObjects([GSPSymbolicator sourceLabelForLocation: nil], @"[source unavailable]");
}

/* ------------------------------------------------------------------ */

- (void) testReaderSortsSamplesAndToleratesTornRecord
{
  TraceBuilder *b = [self cpuBuilder];
  [b end: b.start + 50 * MS];
  [b appendGarbage: 12];
  GSPTrace *t = [self traceFrom: b name: @"reader" instruments: nil];
  GSPProcess *p = t.targetProcess;

  XCTAssertEqual(p.pid, 4242);
  XCTAssertEqual(p.sampleCount, (NSUInteger)4);
  XCTAssertTrue(p.finishedCleanly);
  for (NSUInteger i = 1; i < p.sampleCount; i++)
    XCTAssertTrue(p.samples[i - 1].time <= p.samples[i].time);
  XCTAssertEqualObjects([p.mainThread name], @"synthetic");
  XCTAssertEqualWithAccuracy(t.duration, 0.05, 0.0001);
}

- (void) testSummaryPreservesRecordedClockOrigins
{
  TraceBuilder *b = [self cpuBuilder];
  [b end: b.start + 80 * MS];
  GSPTrace *trace = [self traceFrom: b name: @"clock-origins" instruments: nil];
  NSString *stream = trace.targetProcess.streamPath;
  NSMutableData *data = [NSMutableData dataWithContentsOfFile: stream];
  gsp_file_header *header = [data mutableBytes];
  const uint64_t realtime = 1796923722123456789ull;
  header->start_realtime_ns = realtime;
  XCTAssertTrue([data writeToFile: stream atomically: YES]);
  trace = [GSPTrace traceWithPath: trace.path error: NULL];
  GSPProcess *process = trace.targetProcess;
  XCTAssertEqual(process.startTime, b.start);
  XCTAssertEqual(process.startRealtimeTime, realtime);
  NSDictionary *summary = [GSPExporter summaryOfTrace: trace process: process];
  XCTAssertEqual([[summary objectForKey: @"start_ns"] unsignedLongLongValue], b.start);
  XCTAssertEqual([[summary objectForKey: @"start_realtime_ns"] unsignedLongLongValue], realtime);
  /* The wire value must stay an integer, including digits beyond double precision. */
  NSData *json = [GSPExporter exportTrace: trace process: process
    format: @"json" table: nil error: NULL];
  NSString *encoded = [[NSString alloc] initWithData: json encoding: NSUTF8StringEncoding];
  XCTAssertTrue([encoded rangeOfString: @"1796923722123456789"].location != NSNotFound);
}

- (void) testUnavailableScanAndRecordingWarnings
{
  TraceBuilder *b = [self cpuBuilder];
  [b dropped: 7];
  [b diagnosticAt: b.start + 50 * MS message: "Leak scan unavailable: denied."];
  [b diagnosticAt: b.start + 60 * MS message: "Leak scan unavailable: denied."];
  GSPTrace *t = [self traceFrom: b name: @"unavailable" instruments: nil];
  XCTAssertTrue(t.targetProcess.leakScanUnavailable);
  XCTAssertEqual([t.targetProcess.leakSnapshots count], (NSUInteger)0);
  XCTAssertEqual([t qualityWarningsIncludingIncomplete: NO].count, (NSUInteger)2);
  XCTAssertEqual([t qualityWarningsIncludingIncomplete: YES].count, (NSUInteger)3);
  NSDictionary *summary = [GSPExporter summaryOfTrace: t process: t.targetProcess];
  XCTAssertTrue([[summary objectForKey: @"leakScanUnavailable"] boolValue]);
  XCTAssertNil([summary objectForKey: @"leaks"]);
  /* A later successful attempt restores the result, but preserves the warning. */
  [b leakSnapshot: 2 at: b.start + 70 * MS leaks: [NSArray array]];
  [b end: b.start + 80 * MS];
  t = [self traceFrom: b name: @"recovered-scan" instruments: nil];
  XCTAssertFalse(t.targetProcess.leakScanUnavailable);
  XCTAssertEqual([t qualityWarningsIncludingIncomplete: YES].count, (NSUInteger)2);
}

- (void) testCaptureErrorOverridesSuccessfulEndWarning
{
  TraceBuilder *b = [self cpuBuilder];
  [b end: b.start + 80 * MS];
  GSPTrace *t = [self traceFrom: b name: @"sync-failure" instruments: nil];
  NSString *path = [t.path stringByAppendingPathComponent: @"Info.plist"];
  NSMutableDictionary *info = [[NSDictionary dictionaryWithContentsOfFile: path] mutableCopy];
  [info setObject: @"incomplete" forKey: @"CaptureStatus"];
  [info setObject: @"fsync failed: ENOSPC" forKey: @"CaptureError"];
  XCTAssertTrue([info writeToFile: path atomically: YES]);
  XCTAssertTrue([t reload: NULL]);
  XCTAssertTrue(t.targetProcess.finishedCleanly); /* END was written before fsync failed */
  XCTAssertTrue([[t qualityWarningsIncludingIncomplete: YES] containsObject: @"fsync failed: ENOSPC"]);
  XCTAssertEqual([t qualityWarningsIncludingIncomplete: NO].count, (NSUInteger)0);
  [info removeObjectForKey: @"CaptureStatus"];
  [info removeObjectForKey: @"CaptureError"];
  [info setObject: @0 forKey: @"MinimumFreeBytes"];
  [info setObject: @YES forKey: @"Recording"];
  XCTAssertTrue([info writeToFile: path atomically: YES]);
  XCTAssertTrue([t reload: NULL]);
  XCTAssertTrue([[t qualityWarningsIncludingIncomplete: YES] containsObject:
    @"Recorder completion was not verified: trace metadata was not finalized."]);
}

- (void) testSavingPreservesSourceAndDestination
{
  GSPTrace *source = [self traceFrom: [self cpuBuilder] name: @"save-source" instruments: nil];
  GSPTrace *dest = [self traceFrom: named_builder() name: @"save-dest" instruments: nil];
  NSFileManager *fm = [NSFileManager defaultManager];
  NSError *error = nil;
  XCTAssertTrue([source copyToPath: source.path error: &error], @"%@", error);
  XCTAssertNotNil([GSPTrace traceWithPath: source.path error: NULL]);
  NSString *alias = [source.path stringByAppendingString: @"-alias"];
  [_bundles addObject: alias];
  BOOL linked = [fm createSymbolicLinkAtPath: alias withDestinationPath: source.path error: &error];
#if defined(_WIN32)
  /* Windows runners need Developer Mode or a privilege to create symlinks.
     Keep all ordinary save-preservation checks active without that facility. */
  if (!linked)
    NSLog(@"Symlink alias subcheck unavailable on this Windows host: %@", error);
#else
  XCTAssertTrue(linked, @"%@", error);
#endif
  if (linked)
    XCTAssertTrue([source copyToPath: alias error: &error]);
  XCTAssertFalse([source copyToPath: [source.path stringByAppendingPathComponent: @"nested.gstrace"] error: &error]);
  XCTAssertTrue([source copyToPath: dest.path error: &error], @"%@", error);
  XCTAssertEqual([GSPTrace traceWithPath: dest.path error: NULL].targetProcess.sampleCount, (NSUInteger)4);
  XCTAssertEqual([GSPTrace traceWithPath: source.path error: NULL].targetProcess.sampleCount, (NSUInteger)4);
  /* Failed copying must not remove an existing destination. */
  [fm removeItemAtPath: source.path error: NULL];
  XCTAssertFalse([source copyToPath: dest.path error: &error]);
  XCTAssertEqual([GSPTrace traceWithPath: dest.path error: NULL].targetProcess.sampleCount, (NSUInteger)4);
}

- (void) testCallTreeTopDown
{
  GSPTrace *t = [self traceFrom: [self cpuBuilder] name: @"tree" instruments: nil];
  GSPCallTree *tree = [GSPCallTree cpuTreeForProcess: t.targetProcess start: 0 end: 0
                                             threads: nil options: 0];
  XCTAssertEqual(tree.totalWeight, (uint64_t)4);
  GSPCallTreeNode *main = child(tree.root, @"main");
  XCTAssertNotNil(main);
  XCTAssertEqual(main.totalWeight, (uint64_t)4);
  GSPCallTreeNode *run = child(main, @"-[Worker run]");
  XCTAssertEqual(child(run, @"-[Worker compute]").selfWeight, (uint64_t)3);
  XCTAssertEqual(child(run, @"helper").totalWeight, (uint64_t)1);
  /* heaviest first */
  XCTAssertEqualObjects([[run.children objectAtIndex: 0] name], @"-[Worker compute]");
}

- (void) testCallTreeInvertedAndTopFunctions
{
  GSPTrace *t = [self traceFrom: [self cpuBuilder] name: @"invert" instruments: nil];
  GSPCallTree *inv = [GSPCallTree cpuTreeForProcess: t.targetProcess start: 0 end: 0
                                            threads: nil options: GSPCallTreeInvert];
  GSPCallTreeNode *compute = child(inv.root, @"-[Worker compute]");
  XCTAssertEqual(compute.totalWeight, (uint64_t)3);
  XCTAssertEqual(compute.selfWeight, (uint64_t)3);
  XCTAssertNotNil(child(compute, @"-[Worker run]"));

  GSPCallTree *top = [GSPCallTree cpuTreeForProcess: t.targetProcess start: 0 end: 0
                                            threads: nil options: GSPCallTreeTopFunctions];
  XCTAssertEqual(child(top.root, @"-[Worker run]").totalWeight, (uint64_t)4);
  XCTAssertEqual(child(top.root, @"-[Worker run]").selfWeight, (uint64_t)0);
  XCTAssertEqual(child(top.root, @"helper").selfWeight, (uint64_t)1);
}

- (void) testCallTreeTimeRangeAndDataMining
{
  GSPTrace *t = [self traceFrom: [self cpuBuilder] name: @"mining" instruments: nil];
  GSPProcess *p = t.targetProcess;
  GSPTime s = t.startTime;
  GSPCallTree *range = [GSPCallTree cpuTreeForProcess: p start: s + 15 * MS end: s + 35 * MS
                                              threads: nil options: 0];
  XCTAssertEqual(range.totalWeight, (uint64_t)2);

  /* charge -[Worker compute] to its caller */
  GSPCallTree *tree = [[GSPCallTree alloc] initWithProcess: p];
  tree.chargedToCaller = [NSSet setWithObject: @"-[Worker compute]"];
  GSPWeightedStack in[4];
  for (NSUInteger i = 0; i < 4; i++)
    {
      in[i].stack = p.samples[i].stack;
      in[i].tid = p.samples[i].tid;
      in[i].weight = p.samples[i].weight;
    }
  [tree buildFromStacks: in count: 4];
  GSPCallTreeNode *run = child(child(tree.root, @"main"), @"-[Worker run]");
  XCTAssertEqual(run.selfWeight, (uint64_t)3);

  GSPCallTree *pruned = [[GSPCallTree alloc] initWithProcess: p];
  pruned.pruned = [NSSet setWithObject: @"helper"];
  [pruned buildFromStacks: in count: 4];
  XCTAssertEqual(pruned.totalWeight, (uint64_t)3);

  GSPCallTree *focus = [[GSPCallTree alloc] initWithProcess: p];
  focus.focusSymbol = @"-[Worker run]";
  [focus buildFromStacks: in count: 4];
  XCTAssertNotNil(child(focus.root, @"-[Worker run]"));
  XCTAssertNil(child(focus.root, @"main"));
}

- (void) testCallTreeFocusKeepsCalleesOrCallersForItsOrientation
{
  GSPTrace *trace = [self traceFrom: [self cpuBuilder] name: @"focused-orientations" instruments: nil];
  for (NSNumber *inverted in @[@NO, @YES])
    {
      GSPCallTree *tree = [GSPCallTree cpuTreeForProcess: trace.targetProcess start: 0 end: 0
                                              threads: nil options: inverted.boolValue ? GSPCallTreeInvert : 0];
      tree.focusSymbol = @"-[Worker run]";
      [tree rebuild];
      GSPCallTreeNode *run = child(tree.root, @"-[Worker run]");
      XCTAssertNotNil(run);
      XCTAssertEqual(tree.totalWeight, (uint64_t)4);
      XCTAssertNil(child(tree.root, @"main"));
      if (inverted.boolValue)
        {
          XCTAssertNotNil(child(run, @"main"));
          XCTAssertNil(child(run, @"-[Worker compute]"));
          XCTAssertNil(child(run, @"helper"));
        }
      else
        {
          XCTAssertNotNil(child(run, @"-[Worker compute]"));
          XCTAssertNotNil(child(run, @"helper"));
          XCTAssertNil(child(run, @"main"));
        }
      /* Focusing a leaf must not erase its callers in an inverted tree. */
      tree.focusSymbol = @"-[Worker compute]";
      [tree rebuild];
      GSPCallTreeNode *compute = child(tree.root, @"-[Worker compute]");
      XCTAssertEqual(tree.totalWeight, (uint64_t)3);
      XCTAssertNotNil(compute);
      if (inverted.boolValue)
        XCTAssertNotNil(child(child(compute, @"-[Worker run]"), @"main"));
      else
        XCTAssertEqual(compute.children.count, (NSUInteger)0);
      tree.focusSymbol = @"absent symbol";
      [tree rebuild];
      XCTAssertEqual(tree.totalWeight, (uint64_t)0);
    }
}

- (void) testRecursiveTopRetainsLeafSelfWeight
{
  TraceBuilder *builder = named_builder();
  uint64_t frames[] = { A_RECURSE + 0x10, A_RECURSE + 0x20, A_MAIN + 0x10 };
  [builder sampleAt: builder.start + MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 9 frames: frames count: 3];
  GSPTrace *trace = [self traceFrom: builder name: @"recursive-top-self" instruments: nil];
  GSPCallTree *tree = [GSPCallTree cpuTreeForProcess: trace.targetProcess start: 0 end: 0
    threads: nil options: GSPCallTreeTopFunctions];
  XCTAssertEqual(child(tree.root, @"recurse").selfWeight, (uint64_t)9);
  XCTAssertEqual(child(tree.root, @"recurse").totalWeight, (uint64_t)9);
}

- (void) testInlineChainsChargeSelfOnlyToInnermostFrame
{
  GSPCallTree *tree = [[GSPCallTree alloc] initWithProcess: [InlineTestProcess new]];
  GSPWeightedStack input[] = { { 1, 1, 3 }, { 2, 1, 7 } };
  [tree buildFromStacks: input count: 2];
  GSPCallTreeNode *caller = child(tree.root, @"caller");
  GSPCallTreeNode *middle = child(caller, @"middle [inline]");
  GSPCallTreeNode *accessor = child(middle, @"accessor [inline]");
  XCTAssertEqual(caller.totalWeight, (uint64_t)10);
  XCTAssertEqual(caller.selfWeight, (uint64_t)7);
  XCTAssertEqual(middle.selfWeight, (uint64_t)0);
  XCTAssertEqual(accessor.selfWeight, (uint64_t)3);
  XCTAssertTrue(accessor.symbol.isInline);
  tree.options = GSPCallTreeTopFunctions;
  [tree rebuild];
  XCTAssertEqual(child(tree.root, @"accessor [inline]").selfWeight, (uint64_t)3);
  XCTAssertEqual(child(tree.root, @"caller").selfWeight, (uint64_t)7);
  tree.options |= GSPCallTreeBySourceLine;
  [tree rebuild];
  uint64_t selfTotal = 0;
  for (GSPCallTreeNode *node in tree.root.children) selfTotal += node.selfWeight;
  XCTAssertEqual(selfTotal, tree.totalWeight);
}

- (void) testPhysicalFramesMatchAcrossHostsForInlinedSamples
{
  GSPWeightedStack input[] = { { 1, 1, 2 }, { 2, 1, 974 } };
  InlineHostProcess *native = [InlineHostProcess new], *portable = [InlineHostProcess new];
  native.expandsInline = YES;
  GSPCallTree *nativeTree = [[GSPCallTree alloc] initWithProcess: native];
  GSPCallTree *portableTree = [[GSPCallTree alloc] initWithProcess: portable];
  /* Control: inline-expanded top functions differ between the two hosts.  */
  nativeTree.options = portableTree.options = GSPCallTreeTopFunctions;
  [nativeTree buildFromStacks: input count: 2];
  [portableTree buildFromStacks: input count: 2];
  XCTAssertNotNil(child(nativeTree.root, @"active [inline]"));
  XCTAssertNotEqualObjects(top_rows(nativeTree), top_rows(portableTree));
  /* Physical frames agree, and the inline sample's self time stays with
     its physical function.  */
  nativeTree.options = portableTree.options = GSPCallTreeTopFunctions | GSPCallTreePhysicalFrames;
  [nativeTree rebuild];
  [portableTree rebuild];
  XCTAssertEqualObjects(top_rows(nativeTree), top_rows(portableTree));
  XCTAssertNil(child(nativeTree.root, @"active [inline]"));
  XCTAssertEqual(child(nativeTree.root, @"gsp_signpost_emit").selfWeight, (uint64_t)2);
  XCTAssertEqual(child(nativeTree.root, @"main").totalWeight, (uint64_t)976);
}

- (void) testPerLineSelfAttributionPreservesWeights
{
  GSPProcess *process = [LineTestProcess new];
  GSPWeightedStack samples[] = { { 1, 1, 3 }, { 2, 1, 7 } };
  GSPCallTree *tree = [[GSPCallTree alloc] initWithProcess: process];
  tree.options = GSPCallTreeTopFunctions | GSPCallTreeBySourceLine;
  [tree buildFromStacks: samples count: 2];
  XCTAssertEqual(tree.totalWeight, (uint64_t)10);
  XCTAssertEqual(tree.root.children.count, (NSUInteger)2);
  for (GSPCallTreeNode *node in tree.root.children)
    XCTAssertEqual(node.selfWeight, [node.symbol.sourceLocation hasSuffix: @":10"] ? (uint64_t)3 : (uint64_t)7);
  GSPWeightedStack bytes[] = { { 1, 1, 40 }, { 2, 1, 60 } };
  [tree buildFromStacks: bytes count: 2];
  XCTAssertEqual(tree.totalWeight, (uint64_t)100);
  for (GSPCallTreeNode *node in tree.root.children)
    XCTAssertEqual(node.selfWeight, [node.symbol.sourceLocation hasSuffix: @":10"] ? (uint64_t)40 : (uint64_t)60);
  tree.options = GSPCallTreeTopFunctions;
  [tree rebuild];
  XCTAssertEqual(tree.root.children.count, (NSUInteger)1);
  XCTAssertEqual(((GSPCallTreeNode *)tree.root.children[0]).selfWeight, (uint64_t)100);
}

- (void) testCallTreeGroupsRepeatedStacks
{
  /* The tree adds up the samples of each stack before walking it: counts,
     weights and the heaviest stack must be as if walked one by one.  */
  GSPTrace *t = [self traceFrom: [self cpuBuilder] name: @"groups" instruments: nil];
  GSPProcess *p = t.targetProcess;
  uint32_t a = p.samples[0].stack;   /* main > run > compute */
  uint32_t h = p.samples[3].stack;   /* main > run > helper */
  GSPWeightedStack in[] = {
    { a, 1, 1 }, { h, 1, 5 }, { a, 2, 5 }, { a, 1, 5 }, { h, 1, 2 }, { a, 1, 3 }
  };

  GSPCallTree *tree = [[GSPCallTree alloc] initWithProcess: p];
  [tree buildFromStacks: in count: 6];
  GSPCallTreeNode *run = child(child(tree.root, @"main"), @"-[Worker run]");
  GSPCallTreeNode *compute = child(run, @"-[Worker compute]");
  XCTAssertEqual(tree.totalWeight, (uint64_t)21);
  XCTAssertEqual(run.sampleCount, (uint64_t)6);
  XCTAssertEqual(compute.sampleCount, (uint64_t)4);
  XCTAssertEqual(compute.selfWeight, (uint64_t)14);
  XCTAssertEqual(child(run, @"helper").sampleCount, (uint64_t)2);
  /* the first sample of weight 5 is the helper's (index 1) */
  XCTAssertEqual(run.heaviestStack, h);
  XCTAssertEqual(run.heaviestStackWeight, (uint64_t)5);
  XCTAssertEqual(compute.heaviestStack, a);
  XCTAssertEqual(compute.heaviestStackWeight, (uint64_t)5);

  GSPCallTree *threads = [[GSPCallTree alloc] initWithProcess: p];
  threads.options = GSPCallTreeSeparateByThread;
  [threads buildFromStacks: in count: 6];
  NSUInteger samples = 0;
  for (GSPCallTreeNode *n in threads.root.children)
    {
      XCTAssertTrue(n.isThread);
      samples += n.sampleCount;
      if (n.tid == 2)
        XCTAssertEqual(n.totalWeight, (uint64_t)5);
    }
  XCTAssertEqual([threads.root.children count], (NSUInteger)2);
  XCTAssertEqual(samples, (NSUInteger)6);

  GSPCallTree *top = [[GSPCallTree alloc] initWithProcess: p];
  top.options = GSPCallTreeTopFunctions;
  [top buildFromStacks: in count: 6];
  XCTAssertEqual(child(top.root, @"-[Worker run]").sampleCount, (uint64_t)6);
  XCTAssertEqual(child(top.root, @"-[Worker run]").heaviestStack, h);
  XCTAssertEqual(child(top.root, @"-[Worker compute]").heaviestStack, a);
}

- (void) testFlattenRecursion
{
  TraceBuilder *b = named_builder();
  uint64_t r[] = { A_RECURSE + 0x10, A_RECURSE + 0x20, A_RECURSE + 0x30, A_MAIN + 0x10 };
  [b sampleAt: b.start + MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 2 frames: r count: 4];
  GSPTrace *t = [self traceFrom: b name: @"recursion" instruments: nil];
  GSPCallTree *flat = [GSPCallTree cpuTreeForProcess: t.targetProcess start: 0 end: 0
                                             threads: nil options: GSPCallTreeFlattenRecursion];
  GSPCallTreeNode *rec = child(child(flat.root, @"main"), @"recurse");
  XCTAssertEqual(rec.selfWeight, (uint64_t)2);
  XCTAssertEqual([rec.children count], (NSUInteger)0);
}

- (void) testDisplayAnalysisCorrelatesEventsAndSeparatesNestedViewWork
{
  DisplayTestProcess *process = [DisplayTestProcess new];
  process.displayMain = [GSPThreadInfo new]; process.displayMain.tid = 1;
  GSPSignpost *open = display_post(@"view-display", @"Open", 70, 100); open.isOpen = YES;
  GSPSignpost *worker = display_post(@"display-pass", @"Worker", 50, 60); worker.tid = 2;
  GSPSignpost *diagnostic = display_post(@"diagnostic", @"hooks-installed", 0, 0);
  diagnostic.beginMessage = @"v1 overrides=2";
  process.displayPosts = @[diagnostic, display_post(@"event-handling", @"Event", 1, 3),
    display_post(@"event-handling", @"Event", 2, 4), display_post(@"invalidation", @"Parent", 5, 5),
    display_post(@"display-pass", @"Window", 10, 30), display_post(@"view-display", @"Parent", 12, 28),
    display_post(@"view-display", @"Child", 15, 20), display_post(@"display-pass", @"Window", 35, 38),
    display_post(@"view-display", @"Parent", 36, 37), display_post(@"event-handling", @"Event", 40, 41), worker, open];
  GSPDisplayAnalysis *analysis = [[GSPDisplayAnalysis alloc] initWithProcess: process from: 0 to: 100 threads: nil];
  GSPDisplayAnalysis *whole = [[GSPDisplayAnalysis alloc] initWithProcess: process from: 0 to: 0 threads: nil];
  XCTAssertEqual(whole.latencies.count, analysis.latencies.count);
  XCTAssertEqualObjects(analysis.hookStatus, @"installed");
  XCTAssertEqual(analysis.latencies.count, (NSUInteger)2);
  XCTAssertEqual([analysis.latencyStatistics[@"p50_ns"] unsignedLongLongValue], (uint64_t)28);
  XCTAssertEqual([analysis.latencyStatistics[@"p95_ns"] unsignedLongLongValue], (uint64_t)29);
  XCTAssertEqual([analysis.unattributedStatistics[@"count"] unsignedLongLongValue], (uint64_t)1);
  XCTAssertEqual(analysis.eventsWithoutPaint, (NSUInteger)1);
  XCTAssertEqual(analysis.incompleteIntervals, (NSUInteger)1);
  XCTAssertEqual(analysis.overrideCount, (NSUInteger)2);
  NSDictionary *parent = analysis.viewClasses.firstObject;
  XCTAssertEqualObjects(parent[@"class"], @"Parent");
  XCTAssertEqual([parent[@"inclusive_ns"] unsignedLongLongValue], (uint64_t)17);
  XCTAssertEqual([parent[@"exclusive_ns"] unsignedLongLongValue], (uint64_t)12);
  XCTAssertEqual([parent[@"display_calls"] unsignedLongLongValue], (uint64_t)2);
  XCTAssertEqualWithAccuracy([parent[@"requested_area"] doubleValue], 128, .001);
  XCTAssertEqual([analysis.latencies[0][@"invalidations"] unsignedLongLongValue], (uint64_t)1);
  XCTAssertEqual([analysis.latencies[0][@"view_display_calls"] unsignedLongLongValue], (uint64_t)2);
  XCTAssertEqual([analysis.passes[0][@"view_display_calls"] unsignedLongLongValue], (uint64_t)2);
  /* The invalidation at 5 precedes the first pass: that pass redraws it.  */
  XCTAssertEqual([analysis.passes[0][@"invalidations"] unsignedLongLongValue], (uint64_t)1);
  XCTAssertEqual(analysis.invalidationsWithoutPass, (NSUInteger)0);
  XCTAssertTrue(analysis.eventHookObserved);
  GSPDisplayAnalysis *workerOnly = [[GSPDisplayAnalysis alloc] initWithProcess: process from: 0 to: 100 threads: [NSSet setWithObject: @2]];
  XCTAssertEqual(workerOnly.latencies.count, (NSUInteger)0);
  XCTAssertEqual(workerOnly.passes.count, (NSUInteger)1);
  GSPDisplayAnalysis *selection = [[GSPDisplayAnalysis alloc] initWithProcess: process from: 11 to: 25 threads: nil];
  XCTAssertEqual(selection.latencies.count, (NSUInteger)0);
  XCTAssertEqual(selection.passes.count, (NSUInteger)0);
  XCTAssertEqual(selection.incompleteIntervals, (NSUInteger)1);
  XCTAssertEqualObjects(selection.viewClasses[0][@"class"], @"Child");
}

/* A headless loop: layout invalidates views between passes, so each pass
   takes the invalidations since the previous pass on its thread ended.  */
- (void) testDisplayPassesTakeInvalidationsSinceThePreviousPass
{
  DisplayTestProcess *process = [DisplayTestProcess new];
  process.displayMain = [GSPThreadInfo new]; process.displayMain.tid = 1;
  GSPSignpost *workerInvalidation = display_post(@"invalidation", @"Box", 1, 1); workerInvalidation.tid = 2;
  GSPSignpost *workerPass = display_post(@"display-pass", @"Worker", 3, 4); workerPass.tid = 2;
  GSPSignpost *stray = display_post(@"invalidation", @"Box", 50, 50); stray.tid = 3;
  process.displayPosts = @[workerInvalidation, workerPass,
    display_post(@"display-pass", @"Window", 10, 20), display_post(@"view-display", @"Box", 11, 12),
    display_post(@"invalidation", @"Box", 22, 22), display_post(@"invalidation", @"Box", 24, 24),
    display_post(@"invalidation", @"Box", 26, 26),
    display_post(@"display-pass", @"Window", 30, 40), display_post(@"invalidation", @"Box", 35, 35),
    display_post(@"invalidation", @"Box", 45, 45), stray];
  GSPDisplayAnalysis *analysis = [[GSPDisplayAnalysis alloc] initWithProcess: process from: 0 to: 0 threads: nil];
  NSMutableDictionary *byBegin = [NSMutableDictionary dictionary];
  for (NSDictionary *pass in analysis.passes) byBegin[pass[@"begin_ns"]] = pass[@"invalidations"];
  XCTAssertEqualObjects(byBegin[@10], @0);   /* nothing before the first main pass */
  XCTAssertEqualObjects(byBegin[@30], @4);   /* 22, 24, 26 between, 35 during */
  XCTAssertEqualObjects(byBegin[@3], @1);    /* the worker's own thread */
  XCTAssertEqual(analysis.invalidationsWithoutPass, (NSUInteger)2);  /* 45 after the last pass; 50 on a passless thread */
  XCTAssertFalse(analysis.eventHookObserved);
  XCTAssertEqual([analysis.unattributedStatistics[@"count"] unsignedLongLongValue], (uint64_t)2);
  /* A range starting between passes counts from its start.  */
  GSPDisplayAnalysis *late = [[GSPDisplayAnalysis alloc] initWithProcess: process from: 25 to: 0 threads: nil];
  XCTAssertEqual(late.passes.count, (NSUInteger)1);
  XCTAssertEqualObjects(late.passes[0][@"invalidations"], @2);   /* 26 and 35 */
  XCTAssertEqual(late.invalidationsWithoutPass, (NSUInteger)2);
}

- (void) testSignpostRollupsIncludeNestedWorkAndExclusiveSelf
{
  TraceBuilder *b = named_builder();
  [b string: 1 value: "Style"]; [b string: 2 value: "Phases"];
  [b string: 3 value: "Layout"]; [b string: 4 value: "Draw"];
  [b string: 5 value: "Tick"]; [b string: 6 value: "Open"];
  [b string: 7 value: "Ghost"]; [b string: 8 value: "Zero"];
  uint64_t base = b.start;
  for (NSArray *span in @[@[@1,@11,@1,@1], @[@3,@8,@3,@2], @[@4,@6,@4,@3], @[@12,@16,@1,@4], @[@19,@19,@8,@5]])
    {
      [b signpostAt: base + [span[0] unsignedLongLongValue] * MS kind: GSP_SIGNPOST_BEGIN
        spid: [span[3] unsignedLongLongValue] name: [span[2] unsignedIntValue] category: 2 message: NULL];
      [b signpostAt: base + [span[1] unsignedLongLongValue] * MS kind: GSP_SIGNPOST_END
        spid: [span[3] unsignedLongLongValue] name: [span[2] unsignedIntValue] category: 2 message: NULL];
    }
  [b signpostAt: base + 5 * MS kind: GSP_SIGNPOST_EVENT spid: 0 name: 5 category: 2 message: NULL];
  [b signpostAt: base + 17 * MS kind: GSP_SIGNPOST_BEGIN spid: 6 name: 6 category: 2 message: NULL];
  [b signpostAt: base + 18 * MS kind: GSP_SIGNPOST_END spid: 99 name: 7 category: 2 message: NULL];
  uint64_t stack[] = { A_MAIN + 0x10 };
  for (NSArray *sample in @[@[@2,@4242,@2], @[@5,@4242,@3], @[@5,@5000,@7], @[@7,@4242,@5], @[@9,@5000,@11], @[@14,@4242,@17]])
    [b sampleAt: base + [sample[0] unsignedLongLongValue] * MS tid: [sample[1] unsignedIntValue]
      kind: GSP_SAMPLE_CPU weight: [sample[2] unsignedIntValue] frames: stack count: 1];
  [b sampleAt: base + 5 * MS tid: 4242 kind: GSP_SAMPLE_WALL weight: 100 frames: stack count: 1];
  uint64_t address = 0x10000;
  for (NSArray *allocation in @[@[@2,@10], @[@5,@20], @[@5,@30], @[@7,@40], @[@9,@50], @[@14,@70], @[@18,@80]])
    { [b allocAt: base + [allocation[0] unsignedLongLongValue] * MS address: address size: [allocation[1] unsignedLongLongValue] stack: 0]; address += 4096; }
  [b end: base + 20 * MS];
  GSPTrace *trace = [self traceFrom: b name: @"signpost-rollups" instruments: @[@"allocations", @"time-profiler"]];
  GSPSignpostRollupAnalysis *all = [[GSPSignpostRollupAnalysis alloc] initWithTrace: trace
    process: trace.targetProcess start: 0 end: 0 threads: nil exclusive: NO];
  GSPSignpostRollup *style = nil;
  for (GSPSignpostRollup *row in all.rows) if ([row.name isEqual: @"Style"]) style = row;
  XCTAssertNotNil(style);
  XCTAssertEqual(style.count, (uint64_t)2);
  XCTAssertEqual(style.totalNS, 14 * MS);
  XCTAssertEqual(style.p50NS, 4 * MS); XCTAssertEqual(style.p95NS, 10 * MS);
  XCTAssertEqualWithAccuracy(style.cpuAllMilliseconds, 45, .001);
  XCTAssertEqualWithAccuracy(style.cpuOwnMilliseconds, 27, .001);
  XCTAssertEqual(style.allocationCount, (uint64_t)6); XCTAssertEqual(style.allocationBytes, (uint64_t)220);
  XCTAssertEqualObjects(style.eventCounts[@"Tick"], @1);
  XCTAssertEqual(all.unmatchedEndCount, (uint64_t)1); XCTAssertEqual(all.truncatedCount, (uint64_t)1);
  XCTAssertEqual(trace.targetProcess.unmatchedSignpostEnds.count, (NSUInteger)1);
  GSPSignpostRollupAnalysis *own = [[GSPSignpostRollupAnalysis alloc] initWithTrace: trace
    process: trace.targetProcess start: 0 end: 0 threads: nil exclusive: YES];
  for (GSPSignpostRollup *row in own.rows) if ([row.name isEqual: @"Style"]) style = row;
  XCTAssertEqual(style.totalNS, 9 * MS); XCTAssertEqual(style.p95NS, 5 * MS);
  XCTAssertEqualWithAccuracy(style.cpuAllMilliseconds, 30, .001); XCTAssertEqualWithAccuracy(style.cpuOwnMilliseconds, 19, .001);
  XCTAssertEqual(style.allocationCount, (uint64_t)3); XCTAssertEqual(style.allocationBytes, (uint64_t)130);
  XCTAssertEqual(style.eventCounts.count, (NSUInteger)0);
  GSPSignpostRollupAnalysis *clipped = [[GSPSignpostRollupAnalysis alloc] initWithTrace: trace
    process: trace.targetProcess start: base + 4 * MS end: base + 10 * MS threads: nil exclusive: NO];
  XCTAssertEqual(clipped.clippedCount, (uint64_t)2);
  for (GSPSignpostRollup *row in clipped.rows) if ([row.name isEqual: @"Style"]) style = row;
  XCTAssertEqual(style.totalNS, 6 * MS); XCTAssertEqual(style.allocationBytes, (uint64_t)140);
}

- (void) testSignpostMarkersAtRecordingEndRemainVisible
{
  TraceBuilder *builder = named_builder();
  [builder string: 1 value: "OpenAtEnd"]; [builder string: 2 value: "Phases"];
  [builder string: 3 value: "ZeroAtEnd"];
  uint64_t time = builder.start + MS;
  [builder signpostAt: time kind: GSP_SIGNPOST_BEGIN spid: 1 name: 1 category: 2 message: NULL];
  [builder signpostAt: time kind: GSP_SIGNPOST_BEGIN spid: 2 name: 3 category: 2 message: NULL];
  [builder signpostAt: time kind: GSP_SIGNPOST_END spid: 2 name: 3 category: 2 message: NULL];
  [builder end: time];
  GSPTrace *trace = [self traceFrom: builder name: @"signpost-recording-edge" instruments: nil];
  GSPSignpostRollupAnalysis *analysis = [[GSPSignpostRollupAnalysis alloc] initWithTrace: trace
    process: trace.targetProcess start: 0 end: 0 threads: nil exclusive: NO];
  XCTAssertEqual(analysis.rows.count, (NSUInteger)2);
  XCTAssertEqual(analysis.truncatedCount, (uint64_t)1);
  XCTAssertEqual(analysis.unmatchedEndCount, (uint64_t)0);
  for (GSPSignpostRollup *row in analysis.rows)
    { XCTAssertEqual(row.count, (uint64_t)1); XCTAssertEqual(row.totalNS, (uint64_t)0); }
}

- (void) testSignpostRollupNearestRankTail
{
  TraceBuilder *builder = named_builder();
  [builder string: 1 value: "Frame"]; [builder string: 2 value: "Phases"];
  for (unsigned i = 0; i < 20; i++)
    {
      uint64_t start = builder.start + (i * 20 + 1) * MS;
      [builder signpostAt: start kind: GSP_SIGNPOST_BEGIN spid: i + 1 name: 1 category: 2 message: NULL];
      [builder signpostAt: start + (i == 19 ? 10 : 1) * MS kind: GSP_SIGNPOST_END spid: i + 1 name: 1 category: 2 message: NULL];
    }
  [builder end: builder.start + 500 * MS];
  GSPTrace *trace = [self traceFrom: builder name: @"signpost-tail" instruments: nil];
  GSPSignpostRollupAnalysis *analysis = [[GSPSignpostRollupAnalysis alloc] initWithTrace: trace
    process: trace.targetProcess start: 0 end: 0 threads: nil exclusive: NO];
  GSPSignpostRollup *row = analysis.rows[0];
  XCTAssertEqual(row.count, (uint64_t)20); XCTAssertEqual(row.p95NS, MS);
  XCTAssertEqual(row.maxNS, 10 * MS); XCTAssertEqual(row.totalNS, 29 * MS);
}

- (void) testSignpostRollupGroupsByMessage
{
  TraceBuilder *b = named_builder();
  [b string: 1 value: "Request"]; [b string: 2 value: "PointsOfInterest"];
  /* Routes with ids, the way a server names requests; the end carries no message. */
  const char *routes[] = { "/db/users/1", "/db/users/2", "/json", "/db/orders/9", "/json", "" };
  uint64_t durations[] = { 10, 30, 2, 20, 4, 1 };
  for (unsigned i = 0; i < 6; i++)
    {
      uint64_t start = b.start + (i * 50 + 1) * MS;
      [b signpostAt: start kind: GSP_SIGNPOST_BEGIN spid: i + 1 name: 1 category: 2 message: routes[i]];
      [b signpostAt: start + durations[i] * MS kind: GSP_SIGNPOST_END spid: i + 1 name: 1 category: 2 message: NULL];
    }
  [b end: b.start + 400 * MS];
  GSPTrace *t = [self traceFrom: b name: @"signpost-groups" instruments: nil];
  NSDictionary *(^rows)(NSString *) = ^NSDictionary *(NSString *grouping) {
    GSPSignpostRollupAnalysis *a = [[GSPSignpostRollupAnalysis alloc] initWithTrace: t
      process: t.targetProcess start: 0 end: 0 threads: nil exclusive: NO grouping: grouping];
    NSMutableDictionary *by = [NSMutableDictionary dictionary];
    for (GSPSignpostRollup *row in a.rows)
      by[row.group ?: @"<name>"] = @[@(row.count), @(row.p95NS / MS), @(row.totalNS / MS)];
    return by;
  };
  XCTAssertEqualObjects(rows(nil), (@{@"<name>": @[@6, @30, @67]}));
  XCTAssertEqualObjects(rows(@"name"), rows(nil));
  XCTAssertEqualObjects(rows(@"message"), (@{@"/db/users/1": @[@1, @10, @10], @"/db/users/2": @[@1, @30, @30],
    @"/json": @[@2, @4, @6], @"/db/orders/9": @[@1, @20, @20], @"(no message)": @[@1, @1, @1]}));
  /* The separator is searched after the first character: "/db/users/1" -> "/db". */
  XCTAssertEqualObjects(rows(@"message-prefix:/"), (@{@"/db": @[@3, @30, @60], @"/json": @[@2, @4, @6],
    @"(no message)": @[@1, @1, @1]}));
  XCTAssertEqualObjects(GSPSignpostGroupForMessage(@"message-prefix:?", @"GET /db?id=4"), @"GET /db");
  XCTAssertEqualObjects(GSPSignpostGroupForMessage(@"message-prefix:?", @"GET /json"), @"GET /json");
  XCTAssertTrue(GSPSignpostGroupingIsValid(nil) && GSPSignpostGroupingIsValid(@"message-prefix:/"));
  XCTAssertFalse(GSPSignpostGroupingIsValid(@"message-prefix:") || GSPSignpostGroupingIsValid(@"route"));

  /* diff --kind signposts keys rows the same way, so each route gates on its own. */
  TraceBuilder *slow = named_builder();
  [slow string: 1 value: "Request"]; [slow string: 2 value: "PointsOfInterest"];
  for (unsigned i = 0; i < 6; i++)
    {
      uint64_t start = slow.start + (i * 50 + 1) * MS;
      uint64_t d = durations[i] * (strncmp(routes[i], "/json", 5) ? 1 : 3);
      [slow signpostAt: start kind: GSP_SIGNPOST_BEGIN spid: i + 1 name: 1 category: 2 message: routes[i]];
      [slow signpostAt: start + d * MS kind: GSP_SIGNPOST_END spid: i + 1 name: 1 category: 2 message: NULL];
    }
  [slow end: slow.start + 400 * MS];
  GSPTrace *after = [self traceFrom: slow name: @"signpost-groups-slow" instruments: nil];
  [GSPComparison setSignpostGrouping: @"message-prefix:/"];
  NSArray *diff = [GSPComparison compare: t with: after kind: GSPCompareSignposts];
  [GSPComparison setSignpostGrouping: nil];
  XCTAssertEqual(diff.count, (NSUInteger)1);
  GSPComparisonRow *row = diff.firstObject;
  XCTAssertTrue([row.name hasSuffix: @"/ Request / /json"], @"%@", row.name);
  XCTAssertEqualWithAccuracy(row.percentChange, 200.0, 1e-9);
  /* By name only, the slower /json requests do not move the pooled p95. */
  XCTAssertEqual([GSPComparison compare: t with: after kind: GSPCompareSignposts].count, (NSUInteger)1);
  XCTAssertEqualWithAccuracy([[GSPComparison compare: t with: after kind: GSPCompareSignposts].firstObject before],
                             [[GSPComparison compare: t with: after kind: GSPCompareSignposts].firstObject after], 1e-12);
}

- (void) testAbsoluteFloorJoinsThePercentGate
{
  GSPComparisonRow *row = [GSPComparisonRow new];
  row.before = 180e-6; row.after = 230e-6;   /* +27.8%, +50 us */
  XCTAssertTrue([GSPComparison row: row regressesAbove: 20 noiseK: 3]);
  XCTAssertTrue([GSPComparison row: row regressesAbove: 20 absolute: NAN noiseK: 3]);
  XCTAssertFalse([GSPComparison row: row regressesAbove: 20 absolute: 0.5e-3 noiseK: 3]);
  XCTAssertTrue([GSPComparison row: row regressesAbove: 20 absolute: 40e-6 noiseK: 3]);
  XCTAssertFalse([GSPComparison row: row regressesAbove: 30 absolute: 40e-6 noiseK: 3]);
  row.before = 8e-3; row.after = 16e-3;      /* +100%, +8 ms */
  XCTAssertTrue([GSPComparison row: row regressesAbove: 20 absolute: 0.5e-3 noiseK: 3]);
  row.before = 0; row.after = 0.2e-3;        /* new row: the floor still applies */
  XCTAssertFalse([GSPComparison row: row regressesAbove: 20 absolute: 0.5e-3 noiseK: 3]);
  XCTAssertTrue([GSPComparison row: row regressesAbove: 20 absolute: 0.1e-3 noiseK: 3]);
}

- (void) testWaitCategoriesNeverGuess
{
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_MUTEX, -1, @"x86_64"), @"lock");
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_COND, -1, @"x86_64"), @"condition wait");
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_SEM, -1, @"x86_64"), @"condition wait");
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_ACCEPT, -1, @"x86_64"), @"idle accept");
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_RECV, -1, @"x86_64"), @"socket/poll");
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_CONNECT, -1, @"x86_64"), @"socket/poll");
  XCTAssertEqualObjects(GSPWaitCategories(), (@[@"lock", @"condition wait", @"socket/poll", @"idle accept", @"sleep", @"other"]));
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_EPOLL, -1, @"x86_64"), @"socket/poll");
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_SLEEP, -1, @"x86_64"), @"sleep");
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_READ, -1, @"x86_64"), @"other");   /* any fd */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_CHILD, -1, @"x86_64"), @"other");
  /* Partial observations: the leaf syscall, by the trace's architecture. */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, 202, @"x86_64"), @"lock");          /* futex */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, 45, @"x86_64"), @"socket/poll");    /* recvfrom */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, 230, @"x86_64"), @"sleep");         /* clock_nanosleep */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, 0, @"x86_64"), @"other");           /* read */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, 98, @"aarch64"), @"lock");          /* futex */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, 202, @"aarch64"), @"idle accept");  /* accept */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, 43, @"x86_64"), @"idle accept");    /* accept */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, 288, @"x86_64"), @"idle accept");   /* accept4 */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, 42, @"x86_64"), @"socket/poll");    /* connect */
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, -1, @"x86_64"), @"other");
  XCTAssertEqualObjects(GSPWaitCategory(GSP_WAIT_UNKNOWN, 202, nil), @"other");               /* unknown arch */
  XCTAssertEqualObjects(GSPWaitCategory(999, -1, @"x86_64"), @"other");
}

- (void) testIdleAcceptIsItsOwnWaitKindInASyntheticTrace
{
  /* A server worker parked in accept (stack walked, then a partial
     observation of accept4) next to a load client blocked in recv. */
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 50];
  uint64_t t = b.start, frames[] = { 0x1000, 0x2000 };
  [b thread: 50 name: "main" main: YES at: t];
  [b thread: 51 name: "worker" main: NO at: t];
  [b thread: 52 name: "client" main: NO at: t];
  [b stack: 1 frames: frames count: 2];
  [b stack: 2 frames: frames count: 1];   /* a partial observation's leaf */
  [b blockedAt: t + 100 tid: 51 payload: (gsp_blocked_payload){ 30000000, 1, GSP_BLOCKED_FULL, GSP_WAIT_ACCEPT, -1 }];
  [b blockedAt: t + 110 tid: 51 payload: (gsp_blocked_payload){ 10000000, 2, GSP_BLOCKED_PARTIAL, GSP_WAIT_UNKNOWN, 288 }];
  [b blockedAt: t + 120 tid: 52 payload: (gsp_blocked_payload){ 20000000, 1, GSP_BLOCKED_FULL, GSP_WAIT_RECV, -1 }];
  [b blockedAt: t + 130 tid: 52 payload: (gsp_blocked_payload){ 5000000, 2, GSP_BLOCKED_PARTIAL, GSP_WAIT_UNKNOWN, 45 }];
  [b end: t + 200];
  NSString *path = [b writeBundleNamed: @"idle-accept" instruments: @[]];
  NSString *plist = [path stringByAppendingPathComponent: @"Info.plist"];
  NSMutableDictionary *info = [NSMutableDictionary dictionaryWithContentsOfFile: plist];
  [info setObject: @"x86_64" forKey: @"TargetArchitecture"];
  [info writeToFile: plist atomically: NO];
  NSError *error = nil;
  GSPTrace *trace = [GSPTrace traceWithPath: path error: &error];
  XCTAssertNotNil(trace, @"%@", error);
  NSDictionary *byWait = GSPBlockedTimeByWait(trace, trace.targetProcess);
  NSDictionary *worker = @{ @"idle accept": @40000000ULL };
  NSDictionary *client = @{ @"socket/poll": @25000000ULL };
  XCTAssertEqualObjects(byWait[@51], worker);
  XCTAssertEqualObjects(byWait[@52], client);
  XCTAssertNil(byWait[@50]);
}

- (void) testHodgesLehmannCancelsAlternatingDrift
{
  /* abba blocks under a steady drift give differences that alternate in
     sign; their plain median is still +1 with an odd count, the
     Hodges-Lehmann estimate is 0. */
  NSArray *abba = @[@1, @-1, @1, @-1, @1];
  XCTAssertEqualWithAccuracy([GSPComparison medianOf: abba], 1.0, 1e-12);
  XCTAssertEqualWithAccuracy([GSPComparison hodgesLehmannOf: abba], 0.0, 1e-12);
  XCTAssertEqualWithAccuracy([GSPComparison hodgesLehmannOf: (@[@1, @1, @1, @1, @1])], 1.0, 1e-12);
  /* Robust to one outlier, unlike the mean. */
  XCTAssertEqualWithAccuracy([GSPComparison hodgesLehmannOf: (@[@2, @2, @2, @2, @40])], 2.0, 1e-12);
  XCTAssertEqualWithAccuracy([GSPComparison hodgesLehmannOf: (@[@3])], 3.0, 1e-12);
  GSPComparisonRow *row = [GSPComparisonRow new];
  row.before = 100; row.after = 103; row.noiseFloor = 0.5;
  row.beforeValues = @[@100, @100]; row.afterValues = @[@103, @103];
  row.pairedDifferences = @[@3, @3]; row.differenceMAD = 0.2;
  row.beforeMAD = 5; row.afterMAD = 5;   /* ignored when paired */
  XCTAssertTrue(row.isPaired);
  XCTAssertEqualWithAccuracy(row.spread, 0.5, 1e-12);
  XCTAssertEqualWithAccuracy(row.noise, 6.0, 1e-12);
  XCTAssertTrue([GSPComparison row: row regressesAbove: 2 noiseK: 3]);
}

- (void) testPairedSpreadIsMeasuredAboutTheChange
{
  /* A null bench row (same binary both sides): per-pair differences of
     -37, +1, -23, +1, +2 ms.  The Hodges-Lehmann change is -11 ms; about the
     median (+1 ms) their MAD was 1 ms, which read as noise 11.  About the
     change it is 12 ms, so the row reads as the noise it is. */
  NSArray *before = @[@0.041, @0.011, @0.026, @0.005, @0.011];
  NSArray *after = @[@0.004, @0.012, @0.003, @0.006, @0.013];
  GSPComparisonRow *row = [GSPComparison pairedRowNamed: @"GSFromUnicode" before: before
                                                  after: after quantum: 0.001 kind: GSPCompareCPU];
  XCTAssertEqualWithAccuracy(row.delta, -0.011, 1e-9);
  XCTAssertEqualWithAccuracy(row.differenceMAD, 0.012, 1e-9);
  XCTAssertLessThan(row.noise, 1.0);
  XCTAssertEqualWithAccuracy([GSPComparison medianAbsoluteDeviationOf: row.pairedDifferences], 0.001, 1e-9);
  /* A clear, consistent shift still gates: +5% in every pair of a
     540-sample row (cburn's size; the count floor stops at 3 samples). */
  GSPComparisonRow *slow = [GSPComparison pairedRowNamed: @"hot" before: @[@0.540, @0.540, @0.541, @0.539, @0.540]
    after: @[@0.567, @0.568, @0.568, @0.566, @0.567] quantum: 0.001 kind: GSPCompareCPU];
  XCTAssertEqualWithAccuracy(slow.percentChange, 5.0, 0.2);
  XCTAssertGreaterThan(slow.noise, 3.0);
  XCTAssertTrue([GSPComparison row: slow regressesAbove: 2 noiseK: 3]);
}

/* Late timer signals carry the ticks they missed, so the summary names them
   rather than claiming more CPU time than the samples could hold. */
/* A request loop that keeps 240 KiB per request from one call site: the
   growth between the ends of the first and last Request intervals is that
   site's, per cycle; transient blocks do not count, and a block from before
   the window freed inside it counts against its own site. */
- (void) testGrowthPerCycleNamesTheCallSiteThatKeepsMemory
{
  TraceBuilder *b = named_builder();
  uint64_t keep[] = { A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  uint64_t scratch[] = { A_COMPUTE + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: keep count: 3];
  [b stack: 2 frames: scratch count: 3];
  [b string: 1 value: "Request"]; [b string: 2 value: "PointsOfInterest"];
  [b allocAt: b.start + MS / 2 address: 0x900000 size: 8192 stack: 2];   /* freed in cycle 2 */
  for (uint64_t k = 0; k < 5; k++)
    {
      uint64_t t0 = b.start + 10 * k * MS;
      [b signpostAt: t0 + MS kind: GSP_SIGNPOST_BEGIN spid: k + 1 name: 1 category: 2 message: "/json"];
      [b allocAt: t0 + 2 * MS address: 0x100000 + k * 0x40000 size: 240 * 1024 stack: 1];
      [b allocAt: t0 + 3 * MS address: 0x800000 + k * 0x1000 size: 4096 stack: 2];
      [b freeAt: t0 + 4 * MS address: 0x800000 + k * 0x1000];
      if (k == 2)
        [b freeAt: t0 + 5 * MS address: 0x900000];
      [b signpostAt: t0 + 9 * MS kind: GSP_SIGNPOST_END spid: k + 1 name: 1 category: 2 message: "/json"];
    }
  /* Another route's request: no growth of its own; filtered by message. */
  [b signpostAt: b.start + 50 * MS kind: GSP_SIGNPOST_BEGIN spid: 99 name: 1 category: 2 message: "/db"];
  [b signpostAt: b.start + 51 * MS kind: GSP_SIGNPOST_END spid: 99 name: 1 category: 2 message: "/db"];
  [b end: b.start + 60 * MS];
  GSPTrace *t = [self traceFrom: b name: @"growth-per-cycle" instruments: nil];
  GSPProcess *p = t.targetProcess;
  XCTAssertEqualObjects([GSPGrowthAnalysis cycleNamesInProcess: p], @[@"Request"]);
  NSArray *ends = [GSPGrowthAnalysis cycleEndsInProcess: p name: @"Request" message: @"/json"];
  XCTAssertEqual(ends.count, (NSUInteger)5);
  XCTAssertEqual([GSPGrowthAnalysis cycleEndsInProcess: p name: @"Request" message: nil].count, (NSUInteger)6);
  XCTAssertEqual([GSPGrowthAnalysis cycleEndsInProcess: p name: @"Nope" message: nil].count, (NSUInteger)0);
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
  GSPGrowthAnalysis *g = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    from: [ends[0] unsignedLongLongValue] to: [[ends lastObject] unsignedLongLongValue] cycles: ends.count - 1];
  XCTAssertEqual(g.cycles, (NSUInteger)4);
  XCTAssertEqual(g.keptBytes, (uint64_t)4 * 240 * 1024);
  XCTAssertEqual(g.releasedBytes, (uint64_t)8192);
  XCTAssertEqual(g.netBytes, (int64_t)4 * 240 * 1024 - 8192);
  XCTAssertEqual(g.netCount, (int64_t)3);
  XCTAssertEqual(g.sites.count, (NSUInteger)2);
  GSPGrowthSite *top = g.sites.firstObject, *last = g.sites.lastObject;
  XCTAssertEqualObjects(top.name, @"helper");
  XCTAssertEqual(top.netBytes / (int64_t)g.cycles, (int64_t)240 * 1024);
  XCTAssertEqual(top.netCount, (int64_t)4);
  XCTAssertEqual(top.stack, (uint32_t)1);
  XCTAssertEqualObjects(last.name, @"-[Worker compute]");
  XCTAssertEqual(last.netBytes, (int64_t)-8192);
  XCTAssertEqual(last.releasedCount, (uint64_t)1);
  /* Skipping a warm-up interval moves the start to the end of the second. */
  GSPGrowthAnalysis *skipped = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    from: [ends[1] unsignedLongLongValue] to: [[ends lastObject] unsignedLongLongValue] cycles: ends.count - 2];
  XCTAssertEqual(skipped.netBytes, (int64_t)3 * 240 * 1024 - 8192);
  /* An empty or reversed window changes nothing. */
  XCTAssertEqual([[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    from: b.start + 30 * MS to: b.start + 30 * MS cycles: 0].sites.count, (NSUInteger)0);
  XCTAssertEqualObjects(GSPFormatSignedBytes(240 * 1024), @"+240.00 KiB");
  XCTAssertEqualObjects(GSPFormatSignedBytes(-8192), @"-8.00 KiB");
  XCTAssertEqualObjects(GSPFormatSignedBytes(0), @"0 Bytes");
}

/* growth --within: what the requests' own work keeps.  Five Request
   intervals on the main thread; the window runs from the end of the first
   to the end of the last, so four are measured.  Each request keeps 1 KiB
   (helper).  Request 2 also hands 2 KiB to a writer that frees it after the
   request ends.  Request 3 fans 4 KiB out to a worker thread.  Between
   requests, 512 bytes are kept, and a block from before the window is
   freed inside it.  */
- (void) testGrowthWithinCountsWhatTheIntervalsKeep
{
  TraceBuilder *b = named_builder();
  [b thread: 4243 name: "worker" main: NO at: b.start];
  uint64_t keep[] = { A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  uint64_t scratch[] = { A_COMPUTE + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: keep count: 3];
  [b stack: 2 frames: scratch count: 3];
  [b string: 1 value: "Request"]; [b string: 2 value: "PointsOfInterest"];
  [b allocAt: b.start + MS / 2 address: 0x900000 size: 8192 stack: 2];
  for (uint64_t k = 0; k < 5; k++)
    {
      uint64_t t0 = b.start + 10 * k * MS;
      [b signpostAt: t0 + MS kind: GSP_SIGNPOST_BEGIN spid: k + 1 name: 1 category: 2 message: "/json"];
      [b allocAt: t0 + 2 * MS address: 0x100000 + k * 0x1000 size: 1024 stack: 1];
      if (k == 2)
        [b allocAt: t0 + 3 * MS address: 0x200000 size: 2048 stack: 2];
      if (k == 3)
        [b allocAt: t0 + 3 * MS address: 0x300000 size: 4096 stack: 1 tid: 4243];
      [b signpostAt: t0 + 9 * MS kind: GSP_SIGNPOST_END spid: k + 1 name: 1 category: 2 message: "/json"];
    }
  [b freeAt: b.start + 32 * MS address: 0x200000];   /* after request 2 ends at 29 ms */
  [b allocAt: b.start + 20 * MS + MS / 2 address: 0x400000 size: 512 stack: 2];   /* between requests */
  [b freeAt: b.start + 35 * MS address: 0x900000];
  [b end: b.start + 60 * MS];
  GSPTrace *t = [self traceFrom: b name: @"growth-within" instruments: nil];
  GSPProcess *p = t.targetProcess;
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];

  /* 1, 3, 4: live at the window end, on the begin thread, inside a request. */
  GSPGrowthAnalysis *w = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    withinInterval: @"Request" message: @"/json" skip: 0 keptAtIntervalEnd: NO];
  XCTAssertEqual(w.cycles, (NSUInteger)4);
  XCTAssertEqual(w.from, b.start + 9 * MS);
  XCTAssertEqual(w.to, b.start + 49 * MS);
  XCTAssertEqual(w.keptBytes, (uint64_t)4 * 1024);
  XCTAssertEqual(w.netCount, (int64_t)4);
  XCTAssertEqual(w.sites.count, (NSUInteger)1);
  XCTAssertEqualObjects([w.sites.firstObject name], @"helper");
  XCTAssertEqual(w.keepingIntervals, (NSUInteger)4);
  /* 7: the worker's 4 KiB is the request's doing but not its thread's, so
     it counts as outside, with the 512 bytes kept between requests.  */
  XCTAssertEqual(w.outsideBytes, (uint64_t)4096 + 512);
  XCTAssertEqual(w.releasedBytes, (uint64_t)8192);
  /* Every measured interval ends in the window's last second.  */
  XCTAssertEqual(w.tailIntervals, (NSUInteger)4);

  /* 6: kept + outside - releases is the --cycle net over the same window. */
  NSArray *ends = [GSPGrowthAnalysis cycleEndsInProcess: p name: @"Request" message: @"/json"];
  GSPGrowthAnalysis *cycle = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    from: [ends[0] unsignedLongLongValue] to: [[ends lastObject] unsignedLongLongValue] cycles: ends.count - 1];
  XCTAssertEqual(cycle.netBytes, (int64_t)4 * 1024 + 4096 + 512 - 8192);
  XCTAssertEqual(w.cycleNetBytes, cycle.netBytes);
  XCTAssertEqual((int64_t)w.keptBytes + (int64_t)w.outsideBytes - (int64_t)w.releasedBytes, cycle.netBytes);

  /* 2: at its own interval's end, request 2's handed-off 2 KiB still counts. */
  GSPGrowthAnalysis *own = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    withinInterval: @"Request" message: @"/json" skip: 0 keptAtIntervalEnd: YES];
  XCTAssertEqual(own.keptBytes, (uint64_t)4 * 1024 + 2048);
  XCTAssertEqual(own.sites.count, (NSUInteger)2);

  /* 5: --skip 1 starts the window at the end of the second request. */
  GSPGrowthAnalysis *skipped = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    withinInterval: @"Request" message: @"/json" skip: 1 keptAtIntervalEnd: NO];
  XCTAssertEqual(skipped.cycles, (NSUInteger)3);
  XCTAssertEqual(skipped.keptBytes, (uint64_t)3 * 1024);
  XCTAssertEqual(skipped.tailIntervals, (NSUInteger)3);

  /* Too few intervals measure nothing.  */
  GSPGrowthAnalysis *none = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    withinInterval: @"Request" message: @"/json" skip: 4 keptAtIntervalEnd: NO];
  XCTAssertEqual(none.cycles, (NSUInteger)0);
  XCTAssertEqual(none.sites.count, (NSUInteger)0);
}

/* Overlapping intervals on one thread: A [10, 30) and B [20, 40) ms, after
   a baseline interval that ends at 5 ms.  A block allocated in A must
   outlive A, not B, and each interval that keeps a block counts once.  */
- (void) testGrowthWithinJudgesOverlappingIntervalsByTheirOwnEnds
{
  TraceBuilder *b = named_builder();
  uint64_t keep[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: keep count: 2];
  [b string: 1 value: "Request"]; [b string: 2 value: "PointsOfInterest"];
  [b signpostAt: b.start + MS kind: GSP_SIGNPOST_BEGIN spid: 1 name: 1 category: 2 message: NULL];
  [b signpostAt: b.start + 5 * MS kind: GSP_SIGNPOST_END spid: 1 name: 1 category: 2 message: NULL];
  [b signpostAt: b.start + 10 * MS kind: GSP_SIGNPOST_BEGIN spid: 2 name: 1 category: 2 message: NULL];
  [b allocAt: b.start + 15 * MS address: 0x10000 size: 64 stack: 1];    /* in A, freed after A ends */
  [b allocAt: b.start + 16 * MS address: 0x20000 size: 128 stack: 1];   /* in A, kept */
  [b signpostAt: b.start + 20 * MS kind: GSP_SIGNPOST_BEGIN spid: 3 name: 1 category: 2 message: NULL];
  [b signpostAt: b.start + 30 * MS kind: GSP_SIGNPOST_END spid: 2 name: 1 category: 2 message: NULL];
  [b freeAt: b.start + 35 * MS address: 0x10000];
  [b allocAt: b.start + 35 * MS address: 0x30000 size: 256 stack: 1];   /* in B only, kept */
  [b signpostAt: b.start + 40 * MS kind: GSP_SIGNPOST_END spid: 3 name: 1 category: 2 message: NULL];
  [b end: b.start + 50 * MS];
  GSPProcess *p = [self traceFrom: b name: @"growth-within-overlap" instruments: nil].targetProcess;
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
  GSPGrowthAnalysis *end = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    withinInterval: @"Request" message: nil skip: 0 keptAtIntervalEnd: NO];
  /* A keeps 128 B and B keeps 256 B: two intervals kept something.  */
  XCTAssertEqual(end.cycles, (NSUInteger)2);
  XCTAssertEqual(end.keptBytes, (uint64_t)128 + 256);
  XCTAssertEqual(end.keepingIntervals, (NSUInteger)2);
  GSPGrowthAnalysis *own = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    withinInterval: @"Request" message: nil skip: 0 keptAtIntervalEnd: YES];
  XCTAssertEqual(own.cycles, (NSUInteger)2);
  /* The 64 B block outlives A (ends 30) though B (ends 40) outlives it.  */
  XCTAssertEqual(own.keptBytes, (uint64_t)64 + 128 + 256);
  XCTAssertEqual(own.keepingIntervals, (NSUInteger)2);
  /* The window starts at the baseline interval's end, as in --cycle.  */
  XCTAssertEqual(end.from, b.start + 5 * MS);
}

- (void) testRethrownExceptionSurvives
{
  rethrow_probe_deallocated = 0;
  NSString *reason = nil;
  int deallocatedInHandler = -1;
  @autoreleasepool
    {
      @try
        {
          rethrow_probe();
        }
      @catch (NSException *e)
        {
          deallocatedInHandler = rethrow_probe_deallocated;
          reason = [[e reason] copy];
        }
    }
  XCTAssertEqual(deallocatedInHandler, 0, @"the outer handler got a freed exception");
  XCTAssertEqualObjects(reason, @"probe");
#if defined(_WIN32)
  /* Known Windows limit (docs/windows-plan.md): under MSYS2 clang64's SEH
     exceptions the rethrown exception is not released by the end of its
     handler (0 releases on CI). A double release must still fail.  */
  XCTAssertLessThanOrEqual(rethrow_probe_deallocated, 1, @"the exception is released at most once");
  NSLog(@"known Windows limit: the rethrown exception is not released by the end of its handler (count %d)",
        rethrow_probe_deallocated);
#else
  XCTAssertEqual(rethrow_probe_deallocated, 1, @"the exception is released once, after its handler");
#endif
}

/* The trace reader's realloc, replaceable by tests (GSPTrace.m).  */
extern void *(*GSPTraceGrowRealloc)(void *ptr, size_t size);
static size_t grow_realloc_limit;
static void *
limited_grow_realloc(void *ptr, size_t size)
{
  return size > grow_realloc_limit ? NULL : realloc(ptr, size);
}

/* Whether this process still maps a file whose path contains needle.  */
static BOOL
maps_path_containing(NSString *needle)
{
  NSString *maps = [NSString stringWithContentsOfFile: @"/proc/self/maps"
                                             encoding: NSUTF8StringEncoding error: NULL];
  return maps != nil && [maps rangeOfString: needle].location != NSNotFound;
}

/* When an event array can't grow, reading the trace raises
   NSMallocException: no NULL write, no double free, and the event stream
   is unmapped.  With memory, the same bundle reads in full.  */
- (void) testTraceReadRaisesWhenAnEventArrayCannotGrow
{
  TraceBuilder *b = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: frames count: 2];
  for (uint64_t k = 0; k < 5000; k++)
    [b allocAt: b.start + k * 1000 address: 0x100000 + k * 64 size: 32 stack: 1];
  [b end: b.start + 6 * MS];
  NSString *path = [b writeBundleNamed: @"grow-oom" instruments: nil];
  [_bundles addObject: path];
  void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
  GSPTraceGrowRealloc = limited_grow_realloc;
  NSString *first = nil, *later = nil;
  @try
    {
      grow_realloc_limit = 0;   /* the very first growth */
      @try { (void)[GSPTrace traceWithPath: path error: NULL]; }
      @catch (NSException *e) { first = [e name]; }
      /* The first allocation table (1024 events) fits; its growth fails.  */
      grow_realloc_limit = 1024 * sizeof(GSPAllocationEvent);
      @autoreleasepool
        {
          @try { (void)[GSPTrace traceWithPath: path error: NULL]; }
          @catch (NSException *e) { later = [e name]; }
        }
    }
  @finally
    {
      GSPTraceGrowRealloc = saved;
    }
  XCTAssertEqualObjects(first, NSMallocException);
  XCTAssertEqualObjects(later, NSMallocException);
  XCTAssertFalse(maps_path_containing(path), @"the event stream is still mapped");
  GSPTrace *t = [GSPTrace traceWithPath: path error: NULL];
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: t.targetProcess];
  XCTAssertEqual(a.recordCount, (NSUInteger)5000);
}

/* The stack map's capacity arithmetic (GSPTrace.m).  */
extern BOOL GSPTraceAgentStackCapacity(uint32_t cap, uint32_t agentID, size_t sizeMax,
                                       uint32_t *newCap, size_t *bytes);

/* Records the sizes the trace reader asks for, fails any above
   probe_limit without allocating, and passes the rest to realloc.  */
static size_t probe_limit, probe_largest, probe_sizes[64];
static unsigned probe_over_limit, probe_count;
static void *
probing_grow_realloc(void *ptr, size_t size)
{
  if (probe_count < 64)
    probe_sizes[probe_count++] = size;
  if (size > probe_largest)
    probe_largest = size;
  if (size > probe_limit)
    {
      probe_over_limit++;
      return NULL;
    }
  return realloc(ptr, size);
}

/* Doubling from 1024 reaches 2^31 for the largest allowed id and never
   wraps; ids of 2^31 or more are refused; a map that would not fit the
   address space (checked here for 32-bit pointers on any host) is
   refused before its size is computed in a narrower type.  */
- (void) testAgentStackCapacityIsBoundedOnEachPointerWidth
{
  const size_t size32 = 0xffffffffu, size64 = (size_t)-1;
  uint32_t cap = 7;
  size_t bytes = 7;
  struct { uint32_t cap, agentID, newCap; } fits[] = {
    { 0, 0, 1024 }, { 0, 1, 1024 }, { 0, 1023, 1024 }, { 0, 1024, 2048 },
    { 1024, 5000, 8192 }, { 8192, 8191, 8192 }, { 0, 0x1fffffffu, 0x20000000u },
  };
  for (unsigned k = 0; k < sizeof(fits) / sizeof(fits[0]); k++)
    {
      XCTAssertTrue(GSPTraceAgentStackCapacity(fits[k].cap, fits[k].agentID, size32,
                                               &cap, &bytes), @"id %u", fits[k].agentID);
      XCTAssertEqual(cap, fits[k].newCap, @"id %u", fits[k].agentID);
      XCTAssertEqual(bytes, (size_t)fits[k].newCap * 4, @"id %u", fits[k].agentID);
    }
  /* 2^30 entries are 4 GiB: too big for 32-bit pointers.  */
  cap = 7; bytes = 7;
  XCTAssertFalse(GSPTraceAgentStackCapacity(0, 0x20000000u, size32, &cap, &bytes));
  XCTAssertFalse(GSPTraceAgentStackCapacity(0, 0x7fffffffu, size32, &cap, &bytes));
  XCTAssertEqual(cap, (uint32_t)7);
  XCTAssertEqual(bytes, (size_t)7);
  if (sizeof(size_t) == 8)
    {
      XCTAssertTrue(GSPTraceAgentStackCapacity(0, 0x7fffffffu, size64, &cap, &bytes));
      XCTAssertEqual(cap, 0x80000000u);
      XCTAssertEqual(bytes, (size_t)0x80000000u * 4);
      XCTAssertTrue(GSPTraceAgentStackCapacity(0x40000000u, 0x7fffffffu, size64,
                                               &cap, &bytes));
      XCTAssertEqual(cap, 0x80000000u);
    }
  uint32_t corrupt[] = { 0x80000000u, 0x80000001u, UINT32_MAX };
  for (unsigned k = 0; k < 3; k++)
    {
      cap = 7; bytes = 7;
      XCTAssertFalse(GSPTraceAgentStackCapacity(0, corrupt[k], size64, &cap, &bytes),
                     @"id %u", corrupt[k]);
      XCTAssertFalse(GSPTraceAgentStackCapacity(0x80000000u, corrupt[k], size64,
                                                &cap, &bytes), @"id %u", corrupt[k]);
      XCTAssertEqual(cap, (uint32_t)7);
      XCTAssertEqual(bytes, (size_t)7);
    }
}

/* A stack record whose id is 2^31 or more is corrupt: opening the trace
   fails promptly with a corrupt-trace error, without asking for a huge
   stack map (doubling to hold such an id used to wrap to 0 and loop).  */
- (void) testTraceOpenRejectsCorruptAgentStackIDs
{
  uint32_t corrupt[] = { 0x80000000u, 0x80000001u, UINT32_MAX };
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
  for (unsigned k = 0; k < 3; k++)
    {
      TraceBuilder *b = named_builder();
      [b stack: 1 frames: frames count: 2];
      [b allocAt: b.start + 1000 address: 0x100000 size: 32 stack: 1];
      [b stack: corrupt[k] frames: frames count: 2];
      [b allocAt: b.start + 2000 address: 0x100040 size: 32 stack: corrupt[k]];
      [b end: b.start + 6 * MS];
      NSString *path = [b writeBundleNamed:
        [NSString stringWithFormat: @"stack-id-%u", corrupt[k]] instruments: nil];
      [_bundles addObject: path];
      NSError *error = nil;
      GSPTrace *t = nil;
      probe_limit = 64 << 20;
      probe_largest = 0;
      probe_over_limit = 0;
      GSPTraceGrowRealloc = probing_grow_realloc;
      NSDate *began = [NSDate date];
      @try { t = [GSPTrace traceWithPath: path error: &error]; }
      @finally { GSPTraceGrowRealloc = saved; }
      NSTimeInterval took = -[began timeIntervalSinceNow];
      XCTAssertNil(t, @"id %u", corrupt[k]);
      XCTAssertEqualObjects([error domain], GSPTraceErrorDomain, @"id %u", corrupt[k]);
      XCTAssertEqual([error code], (NSInteger)5, @"id %u", corrupt[k]);
      NSString *message = [error localizedDescription];
      NSString *named = [NSString stringWithFormat: @"id %u", corrupt[k]];
      XCTAssertTrue([message rangeOfString: @"is corrupt"].location != NSNotFound,
                    @"%@", message);
      XCTAssertTrue([message rangeOfString: named].location != NSNotFound, @"%@", message);
      XCTAssertEqual(probe_over_limit, 0u, @"id %u", corrupt[k]);
      XCTAssertTrue(probe_largest < (1 << 20), @"id %u asked for %lu bytes",
                    corrupt[k], (unsigned long)probe_largest);
      XCTAssertTrue(took < 5.0, @"id %u took %.1f s", corrupt[k], took);
      XCTAssertFalse(maps_path_containing(path), @"the event stream is still mapped");
    }
}

/* A corrupt stack record that arrives in a live trace fails the reload
   and changes nothing already read: the next records are not taken, the
   stack map is not touched, and the allocations keep their stacks.  */
- (void) testTraceReloadRejectsCorruptAgentStackIDWithoutChangingTheTrace
{
  TraceBuilder *b = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: frames count: 2];
  [b allocAt: b.start + 1000 address: 0x100000 size: 32 stack: 1];
  [b allocAt: b.start + 2000 address: 0x100040 size: 48 stack: 1];
  NSString *path = [b writeBundleNamed: @"stack-id-live" instruments: nil];
  [_bundles addObject: path];
  GSPTrace *t = [GSPTrace traceWithPath: path error: NULL];
  XCTAssertNotNil(t);
  GSPProcess *p = t.targetProcess;
  GSPAllocationAnalysis *before = [[GSPAllocationAnalysis alloc] initWithProcess: p];
  XCTAssertEqual(before.recordCount, (NSUInteger)2);
  NSString *stream = nil;
  for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath: path
                                                                             error: NULL])
    if ([name hasPrefix: @"events-"])
      stream = [path stringByAppendingPathComponent: name];
  XCTAssertNotNil(stream);
  /* A corrupt stack record, then a valid allocation that must not be read.  */
  struct { gsp_record r; gsp_frames_payload fp; uint64_t frame; } bad;
  memset(&bad, 0, sizeof(bad));
  bad.r.type = GSP_REC_STACK;
  bad.r.size = sizeof(bad);
  bad.r.time = b.start + 3000;
  bad.r.tid = (uint32_t)p.pid;
  bad.r.aux = 0x80000000u;
  bad.fp.count = 1;
  bad.frame = A_MAIN + 0x10;
  XCTAssertEqual(sizeof(bad) % 8, (size_t)0);
  NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath: stream];
  [h seekToEndOfFile];
  [h writeData: [NSData dataWithBytes: &bad length: sizeof(bad)]];
  [h closeFile];
  GSPTime endBefore = p.endTime;
  NSError *error = nil;
  void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
  probe_limit = 64 << 20;
  probe_largest = 0;
  probe_over_limit = 0;
  GSPTraceGrowRealloc = probing_grow_realloc;
  BOOL reloaded = YES;
  @try { reloaded = [t reload: &error]; }
  @finally { GSPTraceGrowRealloc = saved; }
  XCTAssertFalse(reloaded);
  XCTAssertEqual([error code], (NSInteger)5);
  XCTAssertEqual(probe_largest, (size_t)0, @"the reader asked for memory");
  XCTAssertEqual(p.endTime, endBefore);
  XCTAssertTrue(t.targetProcess == p);
  GSPAllocationAnalysis *after = [[GSPAllocationAnalysis alloc] initWithProcess: p];
  XCTAssertEqual(after.recordCount, (NSUInteger)2);
  XCTAssertEqual(after.records[0].size + after.records[1].size, (uint64_t)80);
  XCTAssertEqual(after.records[0].stack, before.records[0].stack);
  XCTAssertEqual(after.records[1].stack, before.records[1].stack);
  XCTAssertTrue(after.records[0].stack != 0);
}

/* The largest allowed id asks for a 2^31-entry map (checked with a probe
   that fails it rather than allocating 8 GiB): reading raises
   NSMallocException, the map already held is kept and freed once, and
   ordinary ids get maps of the size they need and keep their stacks.  */
- (void) testTraceStackMapSizesForLargestAndOrdinaryIDs
{
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
  TraceBuilder *b = named_builder();
  [b stack: 1 frames: frames count: 2];
  [b stack: 0x7fffffffu frames: frames count: 1];
  [b end: b.start + 6 * MS];
  NSString *path = [b writeBundleNamed: @"stack-id-largest" instruments: nil];
  [_bundles addObject: path];
  NSString *raised = nil;
  probe_limit = 64 << 20;
  probe_largest = 0;
  probe_over_limit = 0;
  GSPTraceGrowRealloc = probing_grow_realloc;
  @try
    {
      @autoreleasepool
        {
          @try { (void)[GSPTrace traceWithPath: path error: NULL]; }
          @catch (NSException *e) { raised = [e name]; }
        }
    }
  @finally { GSPTraceGrowRealloc = saved; }
  XCTAssertEqualObjects(raised, NSMallocException);
  if (sizeof(size_t) == 8)
    {
      XCTAssertEqual(probe_over_limit, 1u);
      XCTAssertEqual(probe_largest, (size_t)0x80000000u * 4);
    }
  else
    XCTAssertTrue(probe_largest < (1 << 20));
  XCTAssertFalse(maps_path_containing(path), @"the event stream is still mapped");

  struct { uint32_t agentID; size_t mapBytes; } ordinary[] = {
    { 1, 1024 * 4 }, { 1023, 1024 * 4 }, { 1024, 2048 * 4 }, { 5000, 8192 * 4 },
  };
  for (unsigned k = 0; k < 4; k++)
    {
      TraceBuilder *o = named_builder();
      uint64_t own[] = { A_HELPER + 0x10 + k, A_MAIN + 0x10 };
      [o stack: ordinary[k].agentID frames: own count: 2];
      [o allocAt: o.start + 1000 address: 0x100000 size: 32 stack: ordinary[k].agentID];
      [o end: o.start + 6 * MS];
      NSString *opath = [o writeBundleNamed:
        [NSString stringWithFormat: @"stack-id-%u", ordinary[k].agentID] instruments: nil];
      [_bundles addObject: opath];
      GSPTrace *t = nil;
      probe_largest = 0;
      probe_over_limit = 0;
      probe_count = 0;
      GSPTraceGrowRealloc = probing_grow_realloc;
      @try { t = [GSPTrace traceWithPath: opath error: NULL]; }
      @finally { GSPTraceGrowRealloc = saved; }
      XCTAssertNotNil(t, @"id %u", ordinary[k].agentID);
      XCTAssertEqual(probe_over_limit, 0u);
      BOOL asked = NO;
      for (unsigned j = 0; j < probe_count && j < 64; j++)
        asked |= probe_sizes[j] == ordinary[k].mapBytes;
      XCTAssertTrue(asked, @"id %u: no %lu-byte stack map", ordinary[k].agentID,
                    (unsigned long)ordinary[k].mapBytes);
      XCTAssertTrue(probe_largest < (1 << 20), @"id %u asked for %lu bytes",
                    ordinary[k].agentID, (unsigned long)probe_largest);
      GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc]
        initWithProcess: t.targetProcess];
      XCTAssertEqual(a.recordCount, (NSUInteger)1);
      XCTAssertTrue(a.records[0].stack != 0, @"id %u", ordinary[k].agentID);
    }
}

/* ------------------------------------------------------------------ */
/* A read that fails part way poisons the model (v0.1.19 R2)           */

/* The table each growth is for (GSPTrace.m).  */
extern const char *GSPTraceGrowingTable;
static const char *fail_table;   /* growth of this table fails */
static unsigned fail_table_hits;
static void *
table_failing_realloc(void *ptr, size_t size)
{
  if (fail_table != NULL && GSPTraceGrowingTable != NULL
      && strcmp(GSPTraceGrowingTable, fail_table) == 0)
    {
      fail_table_hits++;
      return NULL;
    }
  return realloc(ptr, size);
}

/* Called synchronously and never stored. Keeping the block nonescaping also
   avoids retaining its captures after an exception on the ARM test runtime. */
static NSString *
raised_name(__attribute__((noescape)) void (^block)(void))
{
  @try { block(); }
  @catch (NSException *e) { return [e name]; }
  return nil;
}

- (void) testSynchronousExceptionHelperReleasesItsCapturedObject
{
  /* A trace-independent regression for the helper used by the poisoned-reload
     checks. Both normal and exceptional returns must release their captures. */
  for (NSNumber *throwing in @[@NO, @YES])
    {
      __weak NSObject *observed = nil;
      @autoreleasepool
        {
          NSObject *owner = [NSObject new];
          observed = owner;
          NSString *raised = raised_name(^{
            (void)[owner class];
            if (throwing.boolValue)
              [NSException raise: @"HelperLifetimeProbe" format: @"probe"];
          });
          if (throwing.boolValue) XCTAssertEqualObjects(raised, @"HelperLifetimeProbe");
          else XCTAssertNil(raised);
          owner = nil;
        }
      XCTAssertNil(observed, @"The synchronous exception helper retained its capture (%@)", throwing);
    }
}

static NSString *
frames_text(GSPStackTable *stacks, uint32_t stack)
{
  NSUInteger n = 0;
  const uint64_t *f = [stacks framesForStack: stack count: &n];
  NSMutableString *s = [NSMutableString string];
  for (NSUInteger i = 0; i < n; i++)
    [s appendFormat: @"%llx,", (unsigned long long)f[i]];
  return s;
}

/* Everything a reader of the process sees, in order, stacks as frames.  */
static NSString *
canonical_process(GSPProcess *p)
{
  NSMutableString *s = [NSMutableString string];
  GSPStackTable *st = p.stacks;
  [s appendFormat: @"pid %d end %llu clean %d\n", p.pid,
     (unsigned long long)p.endTime, p.finishedCleanly];
  const GSPAllocationEvent *a = p.allocationEvents;
  for (NSUInteger i = 0; i < p.allocationEventCount; i++)
    [s appendFormat: @"A %llu %llx %llu %llx %u %d [%@]\n", (unsigned long long)a[i].time,
       (unsigned long long)a[i].address, (unsigned long long)a[i].size,
       (unsigned long long)[p reallocSourceOfAllocationEvent: i], a[i].tid, a[i].isFree,
       frames_text(st, a[i].stack)];
  const GSPTagEvent *g = p.tagEvents;
  for (NSUInteger i = 0; i < p.tagEventCount; i++)
    [s appendFormat: @"T %llu %llx %@\n", (unsigned long long)g[i].time,
       (unsigned long long)g[i].address, [p stringForID: g[i].className]];
  const GSPSample *sm = p.samples;
  for (NSUInteger i = 0; i < p.sampleCount; i++)
    {
      GSPSampleMetadata md = [p metadataForSample: &sm[i]];
      [s appendFormat: @"S %llu %u %u %u [%@] %llu %u %u %d\n",
         (unsigned long long)sm[i].time, sm[i].tid, sm[i].kind, sm[i].weight,
         frames_text(st, sm[i].stack), (unsigned long long)md.durationNS, md.flags,
         md.waitKind, md.syscallNumber];
    }
  const GSPThreadStateEvent *ts = p.threadStates;
  for (NSUInteger i = 0; i < p.threadStateCount; i++)
    [s appendFormat: @"R %llu %llu %u %u %c\n", (unsigned long long)ts[i].time,
       (unsigned long long)ts[i].firstTime, ts[i].tid, ts[i].polls, (char)ts[i].state];
  for (GSPSignpost *sp in p.signposts)
    [s appendFormat: @"P %@ %llu %llu %llu %d\n", sp.name,
       (unsigned long long)sp.signpostID, (unsigned long long)sp.beginTime,
       (unsigned long long)sp.endTime, sp.isOpen];
  for (GSPThreadInfo *t in [p sortedThreads])
    [s appendFormat: @"H %u %@\n", t.tid, t.name];
  return s;
}

/* What the analyses make of it.  */
static NSArray *
canonical_analyses(GSPTrace *t, GSPProcess *p)
{
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
  NSMutableString *s = [NSMutableString string];
  for (NSUInteger i = 0; i < a.recordCount; i++)
    [s appendFormat: @"%llu %llu %llx %llu [%@]\n",
       (unsigned long long)a.records[i].allocTime, (unsigned long long)a.records[i].freeTime,
       (unsigned long long)a.records[i].address, (unsigned long long)a.records[i].size,
       frames_text(p.stacks, a.records[i].stack)];
  return @[ s, GSPBlockedTimeByWait(t, p) ?: @{} ];
}

static const uint64_t R2_A[] = { 0x1000, 0x2000, 0x3000 };
static const uint64_t R2_B[] = { 0x1100, 0x2000, 0x3000 };
static const uint64_t R2_C[] = { 0x1200, 0x2100, 0x3000 };

/* The published part of a live stream: two stacks, 1000 allocations,
   exactly 1024 CPU samples (their table is full), tags, a signpost and
   thread states.  */
static void
r2_prefix(TraceBuilder *b, uint32_t tid)
{
  uint64_t t = b.start;
  [b string: 7 value: "Widget"];
  [b string: 8 value: "load"];
  [b string: 9 value: "app"];
  [b stack: 1 frames: R2_A count: 3];
  [b stack: 2 frames: R2_B count: 3];
  for (uint64_t k = 0; k < 1000; k++)
    [b allocAt: t + 1000 + k * 10 address: 0x100000 + k * 64 size: 16 + (k % 5) * 16
         stack: 1 + (uint32_t)(k % 2) tid: tid];
  for (uint64_t k = 0; k < 1024; k++)
    [b sampleAt: t + 2000 + k * 10 tid: tid kind: GSP_SAMPLE_CPU weight: 1
         frames: (k % 3) ? R2_A : R2_B count: 3];
  for (uint64_t k = 0; k < 10; k++)
    [b tagAt: t + 1005 + k * 10 address: 0x100000 + k * 64 classString: 7];
  [b signpostAt: t + 1000 kind: GSP_SIGNPOST_BEGIN spid: 1 name: 8 category: 9 message: ""];
  [b signpostAt: t + 9000 kind: GSP_SIGNPOST_END spid: 1 name: 8 category: 9 message: ""];
  [b stateAt: t + 3000 first: t + 2900 tid: tid state: 'R' polls: 2];
}

enum { R2_MORE_ALLOCS = 1, R2_PENDING = 2, R2_BLOCKED = 4, R2_END = 8, R2_FEW_ALLOCS = 16 };

/* What arrives after the trace was published.  */
static void
r2_rest(TraceBuilder *b, uint32_t tid, unsigned what)
{
  uint64_t t = b.start + 20 * MS;
  if (what & R2_MORE_ALLOCS)   /* past the 1024 the table holds */
    for (uint64_t k = 0; k < 100; k++)
      [b allocAt: t + k * 10 address: 0x200000 + k * 64 size: 32 stack: 2 tid: tid];
  if (what & R2_FEW_ALLOCS)
    for (uint64_t k = 0; k < 10; k++)
      [b allocAt: t + k * 10 address: 0x300000 + k * 64 size: 48 stack: 1 tid: tid];
  if (what & R2_PENDING)       /* allocations before their stack record */
    {
      for (uint64_t k = 0; k < 5; k++)
        [b allocAt: t + 2000 + k * 10 address: 0x400000 + k * 64 size: 64 stack: 9 tid: tid];
      [b stack: 9 frames: R2_C count: 3];
    }
  if (what & R2_BLOCKED)
    {
      [b blockedAt: t + 3000 tid: tid payload: (gsp_blocked_payload){ 30000000, 1,
        GSP_BLOCKED_FULL, GSP_WAIT_ACCEPT, -1 }];
      [b blockedAt: t + 3100 tid: tid payload: (gsp_blocked_payload){ 20000000, 2,
        GSP_BLOCKED_FULL, GSP_WAIT_RECV, -1 }];
    }
  [b stateAt: t + 4000 first: t + 3900 tid: tid state: 'S' polls: 3];
  if (what & R2_END)
    [b end: t + 5000];
}

/* Writes the bundle twice: a reference with every stream whole, and a
   live one whose streams hold only their published part. Returns the
   live bundle; *whole gets each stream's full bytes by file name.  */
- (NSString *) r2Bundle: (NSString *)name builders: (NSArray *)builders
                 splits: (NSArray *)splits reference: (NSString **)reference
                  whole: (NSDictionary **)whole
{
  NSMutableDictionary *full = [NSMutableDictionary dictionary];
  NSString *paths[2];
  for (int copy = 0; copy < 2; copy++)
    {
      NSString *dir = nil;
      for (NSUInteger i = 0; i < [builders count]; i++)
        {
          TraceBuilder *b = builders[i];
          if (i == 0)
            dir = [b writeBundleNamed: copy ? [name stringByAppendingString: @"-ref"] : name
                          instruments: nil];
          NSString *file = [NSString stringWithFormat: @"events-%d.bin", 4242 + (int)i];
          NSData *bytes = b.data;
          full[file] = bytes;
          NSData *written = copy ? bytes
            : [bytes subdataWithRange: NSMakeRange(0, [splits[i] unsignedIntegerValue])];
          [written writeToFile: [dir stringByAppendingPathComponent: file] atomically: NO];
        }
      paths[copy] = dir;
      [_bundles addObject: dir];
    }
  *reference = paths[1];
  *whole = full;
  return paths[0];
}

/* Opens a live trace from its published part, appends the rest, and
   reloads with growth of `table` failing. Checks the failed model is
   poisoned and not read again, that its mapping and both models are
   freed, and that a reopen with memory back matches a fresh read of the
   whole stream. `failing` is the index of the process that must fail.  */
- (void) checkPoisonedReload: (NSString *)name table: (const char *)table
                        what: (NSArray *)whats failing: (NSUInteger)failing
{
  NSMutableArray *builders = [NSMutableArray array], *splits = [NSMutableArray array];
  for (NSUInteger i = 0; i < [whats count]; i++)
    {
      uint32_t pid = 4242 + (uint32_t)i;
      TraceBuilder *b = [[TraceBuilder alloc] initWithPID: (int)pid];
      [b thread: pid name: "main" main: YES at: b.start];
      r2_prefix(b, pid);
      [splits addObject: @([b.data length])];
      r2_rest(b, pid, [whats[i] unsignedIntValue]);
      [builders addObject: b];
    }
  NSString *reference = nil;
  NSDictionary *whole = nil;
  NSString *path = [self r2Bundle: name builders: builders splits: splits
                        reference: &reference whole: &whole];

  GSPTrace *ref = [GSPTrace traceWithPath: reference error: NULL];
  XCTAssertNotNil(ref, @"%@", name);
  NSMutableArray *refProcess = [NSMutableArray array], *refAnalyses = [NSMutableArray array];
  for (NSUInteger i = 0; i < [whats count]; i++)
    {
      GSPProcess *rp = [ref processWithPID: 4242 + (int)i];
      [refProcess addObject: canonical_process(rp)];
      [refAnalyses addObject: canonical_analyses(ref, rp)];
    }

  __weak GSPTrace *weakTrace = nil;
  __weak GSPProcess *weakFailed = nil;
  @autoreleasepool
    {
      GSPTrace *t = [GSPTrace traceWithPath: path error: NULL];
      XCTAssertNotNil(t, @"%@", name);
      GSPProcess *failed = [t processWithPID: 4242 + (int)failing];
      NSMutableArray *before = [NSMutableArray array];
      for (NSUInteger i = 0; i < [whats count]; i++)
        {
          GSPProcess *q = [t processWithPID: 4242 + (int)i];
          XCTAssertEqual(q.allocationEventCount, (NSUInteger)1000, @"%@", name);
          XCTAssertEqual(q.sampleCount, (NSUInteger)1024, @"%@", name);
          XCTAssertFalse(q.finishedCleanly, @"%@", name);
          [before addObject: @(q.allocationEventCount)];
        }
      for (NSString *file in whole)
        [whole[file] writeToFile: [path stringByAppendingPathComponent: file] atomically: NO];

      void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
      fail_table = table;
      fail_table_hits = 0;
      GSPTraceGrowRealloc = table_failing_realloc;
      NSString *raised = nil;
      @try
        {
          raised = raised_name(^{ (void)[t reload: NULL]; });
        }
      @finally
        {
          GSPTraceGrowRealloc = saved;
          fail_table = NULL;
        }
      XCTAssertEqualObjects(raised, NSMallocException, @"%@", name);
      XCTAssertTrue(fail_table_hits > 0, @"%@: %s never grew", name, table);

      /* The failed model is not valid, does not claim a clean finish,
         and its changed flag says so.  */
      XCTAssertTrue(t.poisoned, @"%@", name);
      XCTAssertTrue(t.changedOnLastReload, @"%@", name);
      XCTAssertTrue(failed.poisoned, @"%@", name);
      XCTAssertFalse(failed.finishedCleanly, @"%@", name);
      XCTAssertTrue([t processWithPID: 4242 + (int)failing] == failed, @"%@", name);
      XCTAssertEqualObjects(raised_name(^{ (void)failed.allocationEvents; }),
                            GSPTracePoisonedException, @"%@", name);
      XCTAssertEqualObjects(raised_name(^{ (void)failed.sampleCount; }),
                            GSPTracePoisonedException, @"%@", name);
      XCTAssertEqualObjects(raised_name(^{ (void)failed.signposts; }),
                            GSPTracePoisonedException, @"%@", name);
      XCTAssertEqualObjects(raised_name(^{
        (void)[[GSPAllocationAnalysis alloc] initWithProcess: failed]; }),
                            GSPTracePoisonedException, @"%@", name);
      /* Processes read before the failure keep what they read, valid.  */
      for (NSUInteger i = 0; i < failing; i++)
        {
          GSPProcess *q = [t processWithPID: 4242 + (int)i];
          XCTAssertFalse(q.poisoned, @"%@", name);
          XCTAssertTrue(q.allocationEventCount > [before[i] unsignedIntegerValue],
                        @"%@: process %lu was not read on", name, (unsigned long)i);
        }

      /* Not read on from where it stopped, even with memory back.  */
      NSError *error = nil;
      XCTAssertFalse([t reload: &error], @"%@", name);
      XCTAssertEqual([error code], (NSInteger)6, @"%@", name);
      XCTAssertTrue(t.poisoned, @"%@", name);
      XCTAssertTrue(failed.poisoned, @"%@", name);
      XCTAssertFalse(failed.finishedCleanly, @"%@", name);
      XCTAssertFalse(maps_path_containing(path), @"%@: the stream is still mapped", name);
      weakTrace = t;
      weakFailed = failed;
    }
  XCTAssertNil(weakTrace, @"%@: the failed trace was not freed", name);
  XCTAssertNil(weakFailed, @"%@: the failed process was not freed", name);

  /* Reopened, a distinct model equal to a fresh read of the whole stream.  */
  GSPTrace *fresh = [GSPTrace traceWithPath: path error: NULL];
  XCTAssertNotNil(fresh, @"%@", name);
  XCTAssertFalse(fresh.poisoned, @"%@", name);
  for (NSUInteger i = 0; i < [whats count]; i++)
    {
      GSPProcess *fp = [fresh processWithPID: 4242 + (int)i];
      XCTAssertFalse(fp.poisoned, @"%@", name);
      XCTAssertEqualObjects(canonical_process(fp), refProcess[i], @"%@ process %lu",
                            name, (unsigned long)i);
      XCTAssertEqualObjects(canonical_analyses(fresh, fp), refAnalyses[i],
                            @"%@ process %lu", name, (unsigned long)i);
    }
}

/* Record handling: the allocation table can't grow past 1024.  */
- (void) testPoisonedReloadWhenAnEventTableCannotGrow
{
  [self checkPoisonedReload: @"r2-records" table: "GSPAllocationEvent"
                       what: @[ @(R2_MORE_ALLOCS) ] failing: 0];
}

/* Allocations that arrive before their stack record need pending
   references, whose table can't be made.  */
- (void) testPoisonedReloadWhenPendingReferencesCannotGrow
{
  [self checkPoisonedReload: @"r2-pending" table: "pending_ref"
                       what: @[ @(R2_PENDING | R2_FEW_ALLOCS) ] failing: 0];
}

/* Blocked records become samples with metadata while resolving: first
   the metadata table can't be made, then the full sample table can't
   grow.  */
- (void) testPoisonedReloadWhenBlockedConversionCannotGrow
{
  [self checkPoisonedReload: @"r2-metadata" table: "GSPSampleMetadata"
                       what: @[ @(R2_BLOCKED) ] failing: 0];
  [self checkPoisonedReload: @"r2-blocked-samples" table: "GSPSample"
                       what: @[ @(R2_BLOCKED) ] failing: 0];
}

/* END sets the clean flag before resolving; the allocation sort then
   can't get its scratch arrays. The process must not claim a clean
   finish, and reloading must not return success without reading.  */
- (void) testPoisonedReloadWhenSortScratchFailsAfterEnd
{
  [self checkPoisonedReload: @"r2-sort-after-end" table: "sort scratch"
                       what: @[ @(R2_FEW_ALLOCS | R2_END) ] failing: 0];
}

/* Two processes: the first reads on (its table grows), the second fails.
   The trace is poisoned as a whole; the first keeps a valid model.  */
- (void) testPoisonedReloadOfTheSecondOfTwoProcesses
{
  [self checkPoisonedReload: @"r2-two-processes" table: "pending_ref"
                       what: @[ @(R2_MORE_ALLOCS), @(R2_PENDING | R2_FEW_ALLOCS) ]
                    failing: 1];
}

/* A corrupt record after others in the same pass leaves those unresolved:
   the reload fails and poisons the process; a corrupt record first in a
   pass changes nothing and poisons nothing (see
   testTraceReloadRejectsCorruptAgentStackIDWithoutChangingTheTrace).  */
- (void) testCorruptRecordAfterOthersPoisonsTheReload
{
  TraceBuilder *b = named_builder();
  [b stack: 1 frames: R2_A count: 3];
  [b allocAt: b.start + 1000 address: 0x100000 size: 32 stack: 1];
  NSUInteger split = [b.data length];
  for (uint64_t k = 0; k < 5; k++)   /* pending: stack 3 comes later */
    [b allocAt: b.start + 2000 + k address: 0x100040 + k * 64 size: 48 stack: 3];
  [b stack: 0x80000000u frames: R2_B count: 3];
  [b stack: 3 frames: R2_C count: 3];
  NSData *full = b.data;
  NSString *path = [b writeBundleNamed: @"r2-corrupt" instruments: nil];
  [_bundles addObject: path];
  NSString *stream = [path stringByAppendingPathComponent: @"events-4242.bin"];
  [[full subdataWithRange: NSMakeRange(0, split)] writeToFile: stream atomically: NO];
  GSPTrace *t = [GSPTrace traceWithPath: path error: NULL];
  GSPProcess *p = t.targetProcess;
  XCTAssertEqual(p.allocationEventCount, (NSUInteger)1);
  [full writeToFile: stream atomically: NO];
  NSError *error = nil;
  XCTAssertFalse([t reload: &error]);
  XCTAssertEqual([error code], (NSInteger)5);
  XCTAssertTrue(p.poisoned);
  XCTAssertTrue(t.poisoned);
  XCTAssertTrue(t.changedOnLastReload);
  XCTAssertEqualObjects(raised_name(^{ (void)p.allocationEvents; }), GSPTracePoisonedException);
  error = nil;
  XCTAssertFalse([t reload: &error]);
  XCTAssertEqual([error code], (NSInteger)6);
}

/* ------------------------------------------------------------------ */
/* Finished tables are compacted (v0.1.19 M1)                          */

extern NSUInteger GSPProcessTableCapacity(GSPProcess *p, const char *table);

/* Fails every shrink of a finished table; counts zero-size requests.  */
static BOOL compact_fails;
static unsigned compact_calls, zero_size_calls;
static void *
compact_probe_realloc(void *ptr, size_t size)
{
  if (size == 0)
    zero_size_calls++;
  if (GSPTraceGrowingTable != NULL && strncmp(GSPTraceGrowingTable, "compact ", 8) == 0)
    {
      compact_calls++;
      if (compact_fails)
        return NULL;
    }
  return realloc(ptr, size);
}

/* A finished stream with spare capacity in each event table, blocked
   records and pending references that are all resolved by the end.  */
static TraceBuilder *
m1_builder(void)
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4242];
  [b thread: 4242 name: "main" main: YES at: b.start];
  r2_prefix(b, 4242);
  r2_rest(b, 4242, R2_MORE_ALLOCS | R2_PENDING | R2_BLOCKED | R2_END);
  return b;
}

static GSPTrace *
m1_read(NSString *path, BOOL failCompaction)
{
  void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
  compact_fails = failCompaction;
  compact_calls = 0;
  zero_size_calls = 0;
  GSPTraceGrowRealloc = compact_probe_realloc;
  GSPTrace *t = nil;
  @try { t = [GSPTrace traceWithPath: path error: NULL]; }
  @finally
    {
      GSPTraceGrowRealloc = saved;
      compact_fails = NO;
    }
  return t;
}

/* Each listed table of a finished process is exactly its count; the
   emptied ones (blocked records, pending references) are freed, and no
   allocation of size 0 is ever asked for.  */
- (void) testFinishedTablesAreCompactedToTheirCounts
{
  NSString *path = [m1_builder() writeBundleNamed: @"m1-compact" instruments: nil];
  [_bundles addObject: path];
  GSPTrace *t = m1_read(path, NO);
  XCTAssertNotNil(t);
  GSPProcess *p = t.targetProcess;
  XCTAssertTrue(p.finishedCleanly);
  XCTAssertTrue(compact_calls > 0);
  XCTAssertEqual(zero_size_calls, 0u);
  XCTAssertEqual(p.allocationEventCount, (NSUInteger)1105);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPAllocationEvent"), p.allocationEventCount);
  XCTAssertEqual(p.tagEventCount, (NSUInteger)10);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPTagEvent"), (NSUInteger)10);
  XCTAssertEqual(p.sampleCount, (NSUInteger)1026);   /* 1024 + 2 blocked */
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPSample"), (NSUInteger)1026);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPSampleMetadata"), (NSUInteger)2);
  XCTAssertEqual(p.threadStateCount, (NSUInteger)2);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPThreadStateEvent"), (NSUInteger)2);
  XCTAssertEqual(GSPProcessTableCapacity(p, "raw_signpost"), (NSUInteger)2);
  XCTAssertEqual(GSPProcessTableCapacity(p, "raw_blocked"), (NSUInteger)0);
  XCTAssertEqual(GSPProcessTableCapacity(p, "pending_ref"), (NSUInteger)0);
  /* Tables that never had an entry stay unallocated.  */
  XCTAssertEqual(p.refCountEventCount, (NSUInteger)0);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPRefCountEvent"), (NSUInteger)0);
  XCTAssertTrue(p.refCountEvents == NULL);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPIOEvent"), (NSUInteger)0);
  XCTAssertEqual(GSPProcessTableCapacity(p, "gsp_selector_ref_payload"), (NSUInteger)0);
}

/* The read releases each parsed window of its mapping of the events file
   (GSPTrace.m); a test may lower the window.  */
extern unsigned long long GSPTraceReleaseWindow;

/* Releasing parsed pages changes no result: with a release after every
   record, a whole read and a read in two parts (the second after the
   file grew, parsing on from where the first stopped) equal a read that
   releases nothing.  */
- (void) testReleasedParsedPagesReadBackTheSame
{
  TraceBuilder *b = m1_builder();
  NSData *full = b.data;
  NSString *path = [b writeBundleNamed: @"m2-release" instruments: nil];
  [_bundles addObject: path];
  NSString *stream = [path stringByAppendingPathComponent: @"events-4242.bin"];
  unsigned long long saved = GSPTraceReleaseWindow;
  GSPTrace *kept = nil, *released = nil, *grown = nil;
  BOOL reloaded = NO;
  @try
    {
      GSPTraceReleaseWindow = ULLONG_MAX;
      kept = [GSPTrace traceWithPath: path error: NULL];
      GSPTraceReleaseWindow = 1;
      released = [GSPTrace traceWithPath: path error: NULL];
      [[full subdataWithRange: NSMakeRange(0, [full length] / 2)] writeToFile: stream atomically: NO];
      grown = [GSPTrace traceWithPath: path error: NULL];
      [full writeToFile: stream atomically: NO];
      reloaded = [grown reload: NULL];
    }
  @finally
    {
      GSPTraceReleaseWindow = saved;
    }
  XCTAssertNotNil(kept);
  XCTAssertNotNil(released);
  XCTAssertTrue(reloaded);
  GSPProcess *k = kept.targetProcess;
  XCTAssertTrue(k.finishedCleanly);
  XCTAssertEqual(k.allocationEventCount, (NSUInteger)1105);
  for (GSPTrace *t in @[ released, grown ])
    {
      GSPProcess *p = t.targetProcess;
      XCTAssertTrue(p.finishedCleanly);
      XCTAssertEqualObjects(canonical_process(p), canonical_process(k));
      XCTAssertEqualObjects(canonical_analyses(t, p), canonical_analyses(kept, k));
    }
}

/* Realloc sources: allocation events are 32 bytes and a realloc's source
   address lives in a side table that follows the events through the sort.  The trace interleaves four threads' runs with many
   equal times, so the event sort moves events across runs; every event
   must still get exactly its own source.  Each new address encodes its
   event: 0xB0000000 + n, moved from 0xA0000000 + n when n % 3 == 0.  */
extern BOOL GSPTraceSortWideIndices;
extern uint32_t GSPAllocationStackLimit;

static TraceBuilder *
realloc_builder(unsigned from, unsigned to, BOOL header, BOOL end)
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4343];
  if (header)
    {
      for (uint32_t tid = 4343; tid < 4347; tid++)
        [b thread: tid name: tid == 4343 ? "main" : "worker" main: tid == 4343 at: b.start];
      uint64_t frames[] = { 0x401000, 0x402000 };
      [b stack: 1 frames: frames count: 2];
    }
  /* Runs of 8 events per thread, round robin: times restart for each
     thread's run, so equal times meet across runs.  */
  for (unsigned run = from; run < to; run++)
    for (uint32_t k = 0; k < 4; k++)
      for (unsigned j = 0; j < 8; j++)
        {
          unsigned n = (run * 4 + k) * 8 + j;
          uint64_t t = b.start + 100 + run * 10 + j / 3;
          if (n % 3 == 0)
            [b reallocAt: t address: 0xB0000000ull + n from: 0xA0000000ull + n
                    size: n + 1 stack: 1 tid: 4343 + k];
          else if (n % 7 == 0)
            [b freeAt: t address: 0xB0000000ull + n - 1];
          else
            [b allocAt: t address: 0xB0000000ull + n size: n + 1 stack: 1 tid: 4343 + k];
        }
  if (end)
    [b end: b.start + 100000];
  return b;
}

/* XCTAssert's macros need self.  */
static void
check_realloc_sources(XCTestCase *self, GSPProcess *p, NSUInteger expected)
{
  NSUInteger reallocs = 0;
  const GSPAllocationEvent *e = p.allocationEvents;
  const GSPReallocSource *src = p.reallocSources;
  for (NSUInteger i = 0; i < p.allocationEventCount; i++)
    {
      uint64_t n = e[i].address - 0xB0000000ull;
      BOOL isRealloc = !e[i].isFree && n % 3 == 0;
      XCTAssertEqual((BOOL)e[i].isRealloc, isRealloc, @"event %lu", (unsigned long)i);
      XCTAssertEqual([p reallocSourceOfAllocationEvent: i],
                     isRealloc ? 0xA0000000ull + n : 0, @"event %lu", (unsigned long)i);
      if (isRealloc)
        {
          XCTAssertEqual(src[reallocs].eventIndex, (uint64_t)i);
          XCTAssertEqual(src[reallocs].time, e[i].time);
          reallocs++;
        }
    }
  XCTAssertEqual(reallocs, expected);
  XCTAssertEqual(p.reallocSourceCount, expected);
  XCTAssertEqual([p reallocSourceOfAllocationEvent: p.allocationEventCount], (uint64_t)0);
}

/* a, b) Every realloc event gets its own source after the sort, through
   the table and the lookup, with narrow and wide sort indices.  */
- (void) testReallocSourcesFollowTheirEventsThroughTheSort
{
  XCTAssertEqual(sizeof(GSPAllocationEvent), (size_t)32);
  NSString *path = [realloc_builder(0, 40, YES, YES) writeBundleNamed: @"p4-reallocs"
                                                          instruments: nil];
  [_bundles addObject: path];
  NSUInteger expected = 0;
  for (unsigned n = 0; n < 40 * 32; n++)
    if (n % 3 == 0) expected++;
  for (int wide = 0; wide < 2; wide++)
    {
      GSPTraceSortWideIndices = wide;
      GSPTrace *t = nil;
      @try { t = [GSPTrace traceWithPath: path error: NULL]; }
      @finally { GSPTraceSortWideIndices = NO; }
      GSPProcess *p = t.targetProcess;
      XCTAssertTrue(p.finishedCleanly);
      XCTAssertEqual(p.allocationEventCount, (NSUInteger)(40 * 32));
      for (NSUInteger i = 1; i < p.allocationEventCount; i++)
        XCTAssertTrue(p.allocationEvents[i - 1].time <= p.allocationEvents[i].time);
      check_realloc_sources(self, p, expected);
      XCTAssertEqual(GSPProcessTableCapacity(p, "GSPReallocSource"), expected);

      /* The analysis closes a realloc's source block at the realloc.  */
      GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
      XCTAssertTrue(a.recordCount > 0);
    }
}

/* The common case: no realloc, no side table at all.  */
- (void) testNoReallocsMeansNoSideTable
{
  GSPTrace *t = m1_read([m1_builder() writeBundleNamed: @"p4-no-reallocs" instruments: nil], NO);
  GSPProcess *p = t.targetProcess;
  XCTAssertTrue(p.allocationEventCount > 0);
  XCTAssertEqual(p.reallocSourceCount, (NSUInteger)0);
  XCTAssertTrue(p.reallocSources == NULL);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPReallocSource"), (NSUInteger)0);
  for (NSUInteger i = 0; i < p.allocationEventCount; i++)
    {
      XCTAssertFalse(p.allocationEvents[i].isRealloc);
      XCTAssertEqual([p reallocSourceOfAllocationEvent: i], (uint64_t)0);
    }
}

/* The analysis closes the moved-from block at the realloc, through the
   side table: A lives from 10 to 20, then B from 20 on.  */
- (void) testReallocClosesItsSourceInTheAnalysis
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4444];
  [b thread: 4444 name: "main" main: YES at: b.start];
  [b allocAt: b.start + 10 address: 0xA000 size: 100 stack: 0];
  [b reallocAt: b.start + 20 address: 0xB000 from: 0xA000 size: 200 stack: 0 tid: 4444];
  [b end: b.start + 30];
  NSString *path = [b writeBundleNamed: @"p4-realloc-closes" instruments: nil];
  [_bundles addObject: path];
  GSPTrace *t = [GSPTrace traceWithPath: path error: NULL];
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: t.targetProcess];
  XCTAssertEqual(a.recordCount, (NSUInteger)2);
  XCTAssertEqual(a.records[0].allocTime, b.start + 10);
  XCTAssertEqual(a.records[0].freeTime, b.start + 20);
  XCTAssertEqual(a.records[1].allocTime, b.start + 20);
  XCTAssertEqual(a.peakLiveBytes, (uint64_t)200);
}

/* c) A trace read in two parts (the file grows between them), with
   reallocs on both sides of the split and equal times at the boundary,
   matches the one-part read.  */
- (void) testReallocSourcesSurviveAGrowingRead
{
  NSData *full = realloc_builder(0, 40, YES, YES).data;
  NSString *path = [realloc_builder(0, 40, YES, YES) writeBundleNamed: @"p4-reallocs-grow"
                                                              instruments: nil];
  [_bundles addObject: path];
  NSString *stream = [path stringByAppendingPathComponent: @"events-4343.bin"];
  GSPTrace *whole = [GSPTrace traceWithPath: path error: NULL];
  [[full subdataWithRange: NSMakeRange(0, [full length] / 2)] writeToFile: stream atomically: NO];
  GSPTrace *grown = [GSPTrace traceWithPath: path error: NULL];
  XCTAssertNotNil(grown);
  NSUInteger half = grown.targetProcess.reallocSourceCount;
  XCTAssertTrue(half > 0);
  check_realloc_sources(self, grown.targetProcess, half);
  [full writeToFile: stream atomically: NO];
  XCTAssertTrue([grown reload: NULL]);
  GSPProcess *g = grown.targetProcess, *w = whole.targetProcess;
  XCTAssertTrue(w.finishedCleanly);
  XCTAssertTrue(w.reallocSourceCount > half);
  check_realloc_sources(self, g, w.reallocSourceCount);
  XCTAssertEqualObjects(canonical_process(g), canonical_process(w));
  XCTAssertEqualObjects(canonical_analyses(grown, g), canonical_analyses(whole, w));
}

/* d) If a source ever failed to come back to its event through the sort,
   the process is poisoned rather than given the wrong sources.  */
extern BOOL GSPTraceSkewReallocSource;
- (void) testMismatchedReallocSourcePoisonsTheProcess
{
  NSString *path = [realloc_builder(0, 4, YES, YES) writeBundleNamed: @"p4-realloc-skew"
                                                         instruments: nil];
  [_bundles addObject: path];
  GSPTrace *t = nil;
  @try
    {
      GSPTraceSkewReallocSource = YES;
      t = [GSPTrace traceWithPath: path error: NULL];
    }
  @finally { GSPTraceSkewReallocSource = NO; }
  BOOL raised = NO;
  @try { (void)t.targetProcess.reallocSourceCount; }
  @catch (NSException *e) { raised = [[e name] isEqual: GSPTracePoisonedException]; }
  XCTAssertTrue(t == nil || raised);
}

/* The stash's one reliance on existing failure paths: if the sort's
   scratch or the matched table can't be had while sizes are stashed, the
   first read fails, or the reload poisons the process and every accessor
   raises, so no stashed index is ever read as a size.  */
- (void) testFailedSortWithStashedSizesLeavesNothingReadable
{
  NSData *full = realloc_builder(0, 40, YES, YES).data;
  NSString *path = [realloc_builder(0, 40, YES, YES) writeBundleNamed: @"p4-stash-fails"
                                                              instruments: nil];
  [_bundles addObject: path];
  NSString *stream = [path stringByAppendingPathComponent: @"events-4343.bin"];
  void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
  for (int which = 0; which < 2; which++)
    {
      const char *table = which == 0 ? "sort scratch" : "realloc sources";
      NSString *what = [NSString stringWithUTF8String: table];

      /* First read: nothing comes back that could be read.  */
      [full writeToFile: stream atomically: NO];
      __block GSPTrace *first = nil;
      NSString *raised = nil;
      fail_table = table;
      fail_table_hits = 0;
      GSPTraceGrowRealloc = table_failing_realloc;
      @try { raised = raised_name(^{ first = [GSPTrace traceWithPath: path error: NULL]; }); }
      @finally { GSPTraceGrowRealloc = saved; fail_table = NULL; }
      XCTAssertTrue(fail_table_hits > 0, @"%@", what);
      if (first != nil)
        XCTAssertTrue(first.targetProcess.poisoned, @"%@", what);
      else
        XCTAssertEqualObjects(raised, NSMallocException, @"%@", what);

      /* Reload: the process is poisoned and every accessor raises.  */
      [[full subdataWithRange: NSMakeRange(0, [full length] / 2)] writeToFile: stream atomically: NO];
      GSPTrace *t = [GSPTrace traceWithPath: path error: NULL];
      GSPProcess *p = t.targetProcess;
      XCTAssertTrue(p.reallocSourceCount > 0, @"%@", what);
      [full writeToFile: stream atomically: NO];
      fail_table = table;
      fail_table_hits = 0;
      GSPTraceGrowRealloc = table_failing_realloc;
      @try { (void)raised_name(^{ (void)[t reload: NULL]; }); }
      @finally { GSPTraceGrowRealloc = saved; fail_table = NULL; }
      XCTAssertTrue(fail_table_hits > 0, @"%@", what);
      XCTAssertTrue(p.poisoned, @"%@", what);
      XCTAssertFalse(p.finishedCleanly, @"%@", what);
      XCTAssertEqualObjects(raised_name(^{ (void)p.allocationEvents; }),
                            GSPTracePoisonedException, @"%@", what);
      XCTAssertEqualObjects(raised_name(^{ (void)p.allocationEventCount; }),
                            GSPTracePoisonedException, @"%@", what);
      XCTAssertEqualObjects(raised_name(^{ (void)p.reallocSources; }),
                            GSPTracePoisonedException, @"%@", what);
      XCTAssertEqualObjects(raised_name(^{ (void)p.reallocSourceCount; }),
                            GSPTracePoisonedException, @"%@", what);
      XCTAssertEqualObjects(raised_name(^{ (void)[p reallocSourceOfAllocationEvent: 0]; }),
                            GSPTracePoisonedException, @"%@", what);
      XCTAssertEqualObjects(raised_name(^{
        (void)[[GSPAllocationAnalysis alloc] initWithProcess: p]; }),
                            GSPTracePoisonedException, @"%@", what);
      NSError *error = nil;
      XCTAssertFalse([t reload: &error], @"%@: not read on with memory back", what);
      XCTAssertTrue(p.poisoned, @"%@", what);
    }
}

/* e) A stack index allocation events can't hold fails the read rather
   than being cut short.  */
- (void) testTooManyStacksForAllocationEventsFailsTheRead
{
  NSString *path = [realloc_builder(0, 2, YES, YES) writeBundleNamed: @"p4-stack-limit"
                                                         instruments: nil];
  [_bundles addObject: path];
  uint32_t saved = GSPAllocationStackLimit;
  GSPTrace *t = nil;
  NSError *error = nil;
  @try
    {
      GSPAllocationStackLimit = 1;   /* stack 1 is already too big */
      t = [GSPTrace traceWithPath: path error: &error];
    }
  @finally { GSPAllocationStackLimit = saved; }
  GSPProcess *p = t.targetProcess;
  BOOL raised = NO;
  @try { (void)p.allocationEventCount; }
  @catch (NSException *e) { raised = [[e name] isEqual: GSPTracePoisonedException]; }
  XCTAssertTrue(t == nil || raised, @"the read fails or the process is unusable");
  XCTAssertTrue(t != nil || [[error localizedDescription] rangeOfString: @"more stacks"].location != NSNotFound,
                @"%@", error);
}

/* A shrink that fails keeps the table where it was, with its capacity,
   and every result equals the compacted read's.  */
- (void) testFailedCompactionKeepsTablesAndResults
{
  NSString *path = [m1_builder() writeBundleNamed: @"m1-compact-fails" instruments: nil];
  [_bundles addObject: path];
  GSPTrace *compacted = m1_read(path, NO);
  GSPTrace *kept = m1_read(path, YES);
  XCTAssertNotNil(kept);
  XCTAssertTrue(compact_calls > 0);
  GSPProcess *p = kept.targetProcess, *c = compacted.targetProcess;
  XCTAssertTrue(p.finishedCleanly);
  XCTAssertFalse(p.poisoned);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPAllocationEvent"), (NSUInteger)2048);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPTagEvent"), (NSUInteger)1024);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPSample"), (NSUInteger)2048);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPSampleMetadata"), (NSUInteger)1024);
  /* Emptied tables are freed without realloc, so they cannot fail.  */
  XCTAssertEqual(GSPProcessTableCapacity(p, "raw_blocked"), (NSUInteger)0);
  XCTAssertEqual(GSPProcessTableCapacity(p, "pending_ref"), (NSUInteger)0);
  XCTAssertEqualObjects(canonical_process(p), canonical_process(c));
  XCTAssertEqualObjects(canonical_analyses(kept, p), canonical_analyses(compacted, c));
}

/* A live stream keeps its spare capacity while it can still grow, reads
   on as before, and is compacted in the pass that reads END; the result
   equals a fresh read of the whole stream.  */
- (void) testLiveStreamIsCompactedOnlyWhenItEnds
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4242];
  [b thread: 4242 name: "main" main: YES at: b.start];
  r2_prefix(b, 4242);
  NSUInteger first = [b.data length];
  r2_rest(b, 4242, R2_MORE_ALLOCS | R2_PENDING | R2_BLOCKED);
  NSUInteger second = [b.data length];
  [b end: b.start + 40 * MS];
  NSData *full = b.data;
  NSString *reference = [b writeBundleNamed: @"m1-live-ref" instruments: nil];
  [_bundles addObject: reference];
  NSString *path = [b writeBundleNamed: @"m1-live" instruments: nil];
  [_bundles addObject: path];
  NSString *stream = [path stringByAppendingPathComponent: @"events-4242.bin"];

  [[full subdataWithRange: NSMakeRange(0, first)] writeToFile: stream atomically: NO];
  GSPTrace *t = m1_read(path, NO);
  GSPProcess *p = t.targetProcess;
  XCTAssertEqual(compact_calls, 0u);
  XCTAssertEqual(p.allocationEventCount, (NSUInteger)1000);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPAllocationEvent"), (NSUInteger)1024);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPTagEvent"), (NSUInteger)1024);

  [[full subdataWithRange: NSMakeRange(0, second)] writeToFile: stream atomically: NO];
  XCTAssertTrue([t reload: NULL]);
  XCTAssertTrue(t.changedOnLastReload);
  XCTAssertFalse(p.finishedCleanly);
  XCTAssertEqual(p.allocationEventCount, (NSUInteger)1105);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPAllocationEvent"), (NSUInteger)2048);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPTagEvent"), (NSUInteger)1024);

  [full writeToFile: stream atomically: NO];
  XCTAssertTrue([t reload: NULL]);
  XCTAssertTrue(t.changedOnLastReload);
  XCTAssertTrue(p.finishedCleanly);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPAllocationEvent"), (NSUInteger)1105);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPTagEvent"), (NSUInteger)10);
  XCTAssertEqual(GSPProcessTableCapacity(p, "GSPSample"), p.sampleCount);
  /* A finished stream is not read again, so it is not compacted again.  */
  XCTAssertTrue([t reload: NULL]);
  XCTAssertFalse(t.changedOnLastReload);

  GSPTrace *fresh = [GSPTrace traceWithPath: reference error: NULL];
  XCTAssertEqualObjects(canonical_process(p), canonical_process(fresh.targetProcess));
  XCTAssertEqualObjects(canonical_analyses(t, p),
                        canonical_analyses(fresh, fresh.targetProcess));
}

/* ------------------------------------------------------------------ */
/* 32-bit sort indices (v0.1.19 M2a)                                   */

extern BOOL GSPTraceSortWideIndices;
extern size_t GSPTraceSortIndexWidth(NSUInteger count);

/* Records the first sort scratch request (the index array) and fails the
   Nth scratch request when sort_fail_at is N (1-based).  */
static size_t sort_index_bytes;
static unsigned sort_scratch_calls, sort_fail_at;
static void *
sort_probe_realloc(void *ptr, size_t size)
{
  if (GSPTraceGrowingTable != NULL && strcmp(GSPTraceGrowingTable, "sort scratch") == 0)
    {
      if (++sort_scratch_calls == 1)
        sort_index_bytes = size;
      if (sort_scratch_calls == sort_fail_at)
        return NULL;
    }
  return realloc(ptr, size);
}

/* Four-byte indices for any count below 2^32, NSUInteger from 2^32 on;
   the choice is checked at the boundary without any events.  */
- (void) testSortIndexWidthChangesAtTwoToThe32
{
  XCTAssertEqual(GSPTraceSortIndexWidth(0), sizeof(uint32_t));
  XCTAssertEqual(GSPTraceSortIndexWidth(2), sizeof(uint32_t));
  XCTAssertEqual(GSPTraceSortIndexWidth((NSUInteger)UINT32_MAX), sizeof(uint32_t));
  if (sizeof(NSUInteger) == 8)
    {
      XCTAssertEqual(GSPTraceSortIndexWidth((NSUInteger)UINT32_MAX + 1), (size_t)8);
      XCTAssertEqual(GSPTraceSortIndexWidth(NSUIntegerMax), (size_t)8);
    }
  GSPTraceSortWideIndices = YES;
  XCTAssertEqual(GSPTraceSortIndexWidth(2), sizeof(NSUInteger));
  GSPTraceSortWideIndices = NO;
}

typedef struct { uint64_t time, address; uint32_t tid; } sort_case_event;

/* The allocation order after a stable sort by time: ties keep file order. */
static NSString *
stable_order(const sort_case_event *events, NSUInteger n)
{
  NSUInteger *order = malloc(n * sizeof(NSUInteger));
  for (NSUInteger i = 0; i < n; i++)
    {
      NSUInteger j = i;
      while (j > 0 && events[order[j - 1]].time > events[i].time)
        {
          order[j] = order[j - 1];
          j--;
        }
      order[j] = i;
    }
  NSMutableString *s = [NSMutableString string];
  for (NSUInteger i = 0; i < n; i++)
    [s appendFormat: @"%llx@%llu ", (unsigned long long)events[order[i]].address,
       (unsigned long long)events[order[i]].time];
  free(order);
  return s;
}

static NSString *
read_order(GSPProcess *p)
{
  NSMutableString *s = [NSMutableString string];
  const GSPAllocationEvent *a = p.allocationEvents;
  for (NSUInteger i = 0; i < p.allocationEventCount; i++)
    [s appendFormat: @"%llx@%llu ", (unsigned long long)a[i].address,
       (unsigned long long)a[i].time];
  return s;
}

/* Narrow and wide indices sort to the same order, which is the stable
   order by time: interleaved threads' runs, equal times across and within
   runs, single-event runs, an already sorted table, two events in reverse
   and all times equal.  */
- (void) testNarrowAndWideSortIndicesGiveTheStableOrder
{
  NSMutableArray *cases = [NSMutableArray array];
  for (int c = 0; c < 4; c++)
    {
      NSMutableData *d = [NSMutableData data];
      sort_case_event e;
      uint64_t base = 1000000000ull + 1000;
      if (c == 0)   /* four threads' rings, flushed in turn; many equal times */
        for (int flush = 0; flush < 40; flush++)
          for (uint32_t tid = 0; tid < 4; tid++)
            for (int k = 0; k < 12; k++)
              {
                e = (sort_case_event){ base + (uint64_t)(flush * 12 + k) * 10 + (k % 3 == 0 ? 0 : tid),
                  0x100000 + ((uint64_t)flush * 48 + tid * 12 + k) * 64, 4242 + tid };
                [d appendBytes: &e length: sizeof(e)];
              }
      else if (c == 1)   /* descending: every event its own run */
        for (int k = 0; k < 300; k++)
          {
            e = (sort_case_event){ base + (uint64_t)(300 - k) * 7 / 2, 0x200000 + (uint64_t)k * 64, 4242 };
            [d appendBytes: &e length: sizeof(e)];
          }
      else if (c == 2)   /* already sorted: one run */
        for (int k = 0; k < 300; k++)
          {
            e = (sort_case_event){ base + (uint64_t)k, 0x300000 + (uint64_t)k * 64, 4242 };
            [d appendBytes: &e length: sizeof(e)];
          }
      else   /* two in reverse, then all equal */
        {
          e = (sort_case_event){ base + 5, 0x400000, 4242 }; [d appendBytes: &e length: sizeof(e)];
          e = (sort_case_event){ base + 1, 0x400040, 4242 }; [d appendBytes: &e length: sizeof(e)];
          for (int k = 0; k < 50; k++)
            {
              e = (sort_case_event){ base + 3, 0x400080 + (uint64_t)k * 64, 4242 + (k % 2) };
              [d appendBytes: &e length: sizeof(e)];
            }
        }
      [cases addObject: d];
    }
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
  for (NSUInteger c = 0; c < [cases count]; c++)
    {
      NSData *caseData = cases[c];
      const sort_case_event *events = [caseData bytes];
      NSUInteger n = [caseData length] / sizeof(sort_case_event);
      TraceBuilder *b = named_builder();
      [b stack: 1 frames: frames count: 2];
      for (NSUInteger i = 0; i < n; i++)
        [b allocAt: events[i].time address: events[i].address size: 16 + (i % 7) * 16
             stack: 1 tid: events[i].tid];
      [b end: b.start + 60 * MS];
      NSString *path = [b writeBundleNamed: [NSString stringWithFormat: @"sort-width-%lu",
                                             (unsigned long)c] instruments: nil];
      [_bundles addObject: path];
      NSString *expected = stable_order(events, n);
      NSString *orders[2];
      for (int wide = 0; wide < 2; wide++)
        {
          GSPTrace *t = nil;
          sort_index_bytes = 0;
          sort_scratch_calls = 0;
          sort_fail_at = 0;
          GSPTraceSortWideIndices = wide;
          GSPTraceGrowRealloc = sort_probe_realloc;
          @try { t = [GSPTrace traceWithPath: path error: NULL]; }
          @finally
            {
              GSPTraceGrowRealloc = saved;
              GSPTraceSortWideIndices = NO;
            }
          XCTAssertEqual(t.targetProcess.allocationEventCount, n, @"case %lu", (unsigned long)c);
          XCTAssertEqual(sort_index_bytes, n * (wide ? sizeof(NSUInteger) : sizeof(uint32_t)),
                         @"case %lu wide %d", (unsigned long)c, wide);
          orders[wide] = read_order(t.targetProcess);
          XCTAssertEqualObjects(orders[wide], expected, @"case %lu wide %d", (unsigned long)c, wide);
        }
      XCTAssertEqualObjects(orders[0], orders[1], @"case %lu", (unsigned long)c);
    }
}

/* Each of the sort's three scratch arrays failing raises NSMallocException
   and poisons the read, freeing what was already had (checked for double
   frees under glibc's malloc check); a fresh read then sorts as before.  */
- (void) testSortScratchFailureCleansUp
{
  TraceBuilder *b = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: frames count: 2];
  for (uint64_t k = 0; k < 200; k++)   /* two interleaved runs */
    [b allocAt: b.start + 1000 + (k % 100) * 10 + (k / 100) address: 0x100000 + k * 64
          size: 32 stack: 1];
  [b end: b.start + 6 * MS];
  NSString *path = [b writeBundleNamed: @"sort-scratch-fails" instruments: nil];
  [_bundles addObject: path];
  GSPTrace *reference = [GSPTrace traceWithPath: path error: NULL];
  void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
  for (unsigned n = 1; n <= 3; n++)
    {
      NSString *raised = nil;
      sort_scratch_calls = 0;
      sort_fail_at = n;
      GSPTraceGrowRealloc = sort_probe_realloc;
      @try
        {
          @autoreleasepool
            {
              raised = raised_name(^{ (void)[GSPTrace traceWithPath: path error: NULL]; });
            }
        }
      @finally
        {
          GSPTraceGrowRealloc = saved;
          sort_fail_at = 0;
        }
      XCTAssertEqualObjects(raised, NSMallocException, @"scratch %u", n);
      XCTAssertEqual(sort_scratch_calls, n, @"scratch %u", n);
    }
  GSPTrace *fresh = [GSPTrace traceWithPath: path error: NULL];
  XCTAssertEqualObjects(read_order(fresh.targetProcess), read_order(reference.targetProcess));
}

/* ------------------------------------------------------------------ */
/* Tag order by run merge (v0.1.19 M2b)                                */

typedef struct { uint64_t time, address; uint32_t cls; } tag_case;

static int
old_compare_tags(const void *a, const void *b)
{
  const tag_case *x = a, *y = b;
  return (x->time > y->time) - (x->time < y->time);
}

/* The tag scratch requests (sizes in order), and the Nth one failing.  */
static size_t tag_scratch_sizes[8];
static unsigned tag_scratch_calls, tag_fail_at;
static void *
tag_probe_realloc(void *ptr, size_t size)
{
  if (GSPTraceGrowingTable != NULL && strcmp(GSPTraceGrowingTable, "tag sort scratch") == 0)
    {
      if (tag_scratch_calls < 8)
        tag_scratch_sizes[tag_scratch_calls] = size;
      if (++tag_scratch_calls == tag_fail_at)
        return NULL;
    }
  return realloc(ptr, size);
}

static NSString *
tag_case_order(const tag_case *t, NSUInteger n)
{
  NSMutableString *s = [NSMutableString string];
  for (NSUInteger i = 0; i < n; i++)
    [s appendFormat: @"%llx@%llu:%u ", (unsigned long long)t[i].address,
       (unsigned long long)t[i].time, t[i].cls];
  return s;
}

static NSString *
read_tag_order(GSPProcess *p)
{
  NSMutableString *s = [NSMutableString string];
  const GSPTagEvent *t = p.tagEvents;
  for (NSUInteger i = 0; i < p.tagEventCount; i++)
    [s appendFormat: @"%llx@%llu:%u ", (unsigned long long)t[i].address,
       (unsigned long long)t[i].time, t[i].className];
  return s;
}

/* The tag cases, in file order: four threads' interleaved flushes with
   equal times across and within runs and addresses re-tagged at the same
   time; descending (every tag its own run); one sorted run; all times
   equal with repeated addresses; one tag; none.  */
static NSArray *
tag_cases(uint64_t base)
{
  NSMutableArray *cases = [NSMutableArray array];
  for (int c = 0; c < 6; c++)
    {
      NSMutableData *d = [NSMutableData data];
      tag_case e;
#define ADD_TAG(T, A, C) do { e = (tag_case){ (T), (A), (C) };   \
          [d appendBytes: &e length: sizeof(e)]; } while (0)
      if (c == 0)
        for (int flush = 0; flush < 30; flush++)
          for (uint64_t tid = 0; tid < 4; tid++)
            for (int k = 0; k < 8; k++)
              ADD_TAG(base + (uint64_t)(flush * 8 + k) * 10 + (k % 2 ? tid : 0),
                      0x100000 + (uint64_t)((flush * 8 + k) % 37) * 64,
                      100 + (uint32_t)((tid + k) % 6));
      else if (c == 1)
        for (int k = 0; k < 200; k++)
          ADD_TAG(base + (uint64_t)(200 - k) * 3, 0x200000 + (uint64_t)(k % 11) * 64,
                  100 + (uint32_t)(k % 6));
      else if (c == 2)
        for (int k = 0; k < 200; k++)
          ADD_TAG(base + (uint64_t)k / 3, 0x300000 + (uint64_t)(k % 13) * 64,
                  100 + (uint32_t)(k % 6));
      else if (c == 3)
        for (int k = 0; k < 100; k++)
          ADD_TAG(base + 7, 0x400000 + (uint64_t)(k % 5) * 64, 100 + (uint32_t)(k % 6));
      else if (c == 4)
        ADD_TAG(base + 9, 0x500000, 101);
#undef ADD_TAG
      [cases addObject: d];
    }
  return cases;
}

/* Tag order equals the old qsort path and a stable sort by time, narrow
   and wide; every class lookup (the last tag of an address at or before a
   time, which depends on the order of equal times) and the analyses
   agree; the scratch is exactly the three bounded requests, none for
   fewer than two tags.  */
- (void) testTagSortPreservesStableTimeOrderAndLegacyKeys
{
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
  TraceBuilder *probe = named_builder();
  NSArray *cases = tag_cases(probe.start + 1000);
  for (NSUInteger c = 0; c < [cases count]; c++)
    {
      NSData *caseData = cases[c];
      const tag_case *tags = [caseData bytes];
      NSUInteger n = [caseData length] / sizeof(tag_case);
      TraceBuilder *b = named_builder();
      XCTAssertEqual(b.start, probe.start);
      for (uint32_t k = 0; k < 6; k++)
        [b string: 100 + k value: [[NSString stringWithFormat: @"Class%u", k] UTF8String]];
      [b stack: 1 frames: frames count: 2];
      [b allocAt: b.start + 500 address: 0x100000 size: 32 stack: 1];
      for (NSUInteger i = 0; i < n; i++)
        [b tagAt: tags[i].time address: tags[i].address classString: tags[i].cls];
      [b end: b.start + 60 * MS];
      NSString *path = [b writeBundleNamed: [NSString stringWithFormat: @"tag-sort-%lu",
                                             (unsigned long)c] instruments: nil];
      [_bundles addObject: path];

      /* The old path: glibc's qsort with the old comparator.  */
      tag_case *old = malloc((n ? n : 1) * sizeof(tag_case));
      memcpy(old, tags, n * sizeof(tag_case));
      qsort(old, n, sizeof(tag_case), old_compare_tags);
      /* An independent stable sort by time.  */
      tag_case *stable = malloc((n ? n : 1) * sizeof(tag_case));
      for (NSUInteger i = 0; i < n; i++)
        {
          NSUInteger j = i;
          while (j > 0 && stable[j - 1].time > tags[i].time)
            {
              stable[j] = stable[j - 1];
              j--;
            }
          stable[j] = tags[i];
        }
      NSString *expected = tag_case_order(stable, n);
      /* qsort does not promise stable ties. glibc's old path preserves them,
         while the Windows CRT may reorder equal-time tags. The run merge
         promises file order on ties on every platform, independently of CRT. */
#if defined(__GLIBC__)
      XCTAssertEqualObjects(tag_case_order(old, n), expected, @"case %lu", (unsigned long)c);
#endif
      for (NSUInteger i = 0; i < n; i++)
        XCTAssertEqual(old[i].time, stable[i].time, @"legacy time key %lu", (unsigned long)i);

      NSUInteger runs = n ? 1 : 0;
      for (NSUInteger i = 1; i < n; i++)
        if (tags[i].time < tags[i - 1].time)
          runs++;
      NSArray *analyses[2];
      for (int wide = 0; wide < 2; wide++)
        {
          GSPTrace *t = nil;
          tag_scratch_calls = 0;
          tag_fail_at = 0;
          memset(tag_scratch_sizes, 0, sizeof(tag_scratch_sizes));
          GSPTraceSortWideIndices = wide;
          GSPTraceGrowRealloc = tag_probe_realloc;
          @try { t = [GSPTrace traceWithPath: path error: NULL]; }
          @finally
            {
              GSPTraceGrowRealloc = saved;
              GSPTraceSortWideIndices = NO;
            }
          GSPProcess *p = t.targetProcess;
          XCTAssertEqual(p.tagEventCount, n, @"case %lu", (unsigned long)c);
          XCTAssertEqualObjects(read_tag_order(p), expected, @"case %lu wide %d", (unsigned long)c, wide);
          size_t w = wide ? sizeof(NSUInteger) : sizeof(uint32_t);
          if (n < 2)
            XCTAssertEqual(tag_scratch_calls, 0u, @"case %lu", (unsigned long)c);
          else
            {
              XCTAssertEqual(tag_scratch_calls, 3u, @"case %lu", (unsigned long)c);
              XCTAssertEqual(tag_scratch_sizes[0], n * w, @"case %lu wide %d", (unsigned long)c, wide);
              XCTAssertEqual(tag_scratch_sizes[1], runs * 2 * w, @"case %lu wide %d", (unsigned long)c, wide);
              XCTAssertEqual(tag_scratch_sizes[2], runs * w, @"case %lu wide %d", (unsigned long)c, wide);
              size_t total = tag_scratch_sizes[0] + tag_scratch_sizes[1] + tag_scratch_sizes[2];
              XCTAssertLessThanOrEqual(total, n * 4 * w, @"case %lu", (unsigned long)c);
              if (!wide)
                XCTAssertLessThan(total, n * sizeof(GSPTagEvent), @"case %lu", (unsigned long)c);
            }
          /* Class lookups at every tag time and just before it, for each
             address, against the independent stable order.  */
          for (NSUInteger i = 0; i < n; i++)
            for (int before = 0; before < 2; before++)
              {
                uint64_t when = tags[i].time - before;
                for (NSUInteger a = 0; a < n; a += 7)
                  {
                    NSString *want = nil;
                    for (NSUInteger j = 0; j < n; j++)
                      if (stable[j].address == tags[a].address && stable[j].time <= when)
                        want = [NSString stringWithFormat: @"Class%u", stable[j].cls - 100];
                    XCTAssertEqualObjects([p classNameForAddress: tags[a].address before: when], want,
                                          @"case %lu", (unsigned long)c);
                  }
              }
          analyses[wide] = canonical_analyses(t, p);
        }
      XCTAssertEqualObjects(analyses[0], analyses[1], @"case %lu", (unsigned long)c);
      free(old);
      free(stable);
    }
}

/* Each of the tag sort's three scratch requests failing raises
   NSMallocException with no leak or double free (glibc's malloc check);
   a fresh read then gives the same tags.  */
- (void) testTagSortScratchFailureCleansUp
{
  TraceBuilder *b = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: frames count: 2];
  [b string: 100 value: "Class0"];
  [b allocAt: b.start + 500 address: 0x100000 size: 32 stack: 1];
  for (uint64_t k = 0; k < 120; k++)   /* three interleaved runs */
    [b tagAt: b.start + 1000 + (k % 40) * 10 + (k / 40) address: 0x100000 + (k % 9) * 64
        classString: 100];
  [b end: b.start + 6 * MS];
  NSString *path = [b writeBundleNamed: @"tag-sort-fails" instruments: nil];
  [_bundles addObject: path];
  GSPTrace *reference = [GSPTrace traceWithPath: path error: NULL];
  void *(*saved)(void *, size_t) = GSPTraceGrowRealloc;
  for (unsigned n = 1; n <= 3; n++)
    {
      NSString *raised = nil;
      tag_scratch_calls = 0;
      tag_fail_at = n;
      GSPTraceGrowRealloc = tag_probe_realloc;
      @try
        {
          @autoreleasepool
            {
              raised = raised_name(^{ (void)[GSPTrace traceWithPath: path error: NULL]; });
            }
        }
      @finally
        {
          GSPTraceGrowRealloc = saved;
          tag_fail_at = 0;
        }
      XCTAssertEqualObjects(raised, NSMallocException, @"scratch %u", n);
      XCTAssertEqual(tag_scratch_calls, n, @"scratch %u", n);
    }
  GSPTrace *fresh = [GSPTrace traceWithPath: path error: NULL];
  XCTAssertEqual(fresh.targetProcess.tagEventCount, (NSUInteger)120);
  XCTAssertEqualObjects(read_tag_order(fresh.targetProcess), read_tag_order(reference.targetProcess));
}

/* The address map's allocator, replaceable by tests (GSPAnalysis.m).  */
extern void *(*GSPAllocationAddressMapCalloc)(size_t count, size_t size);
static unsigned map_calloc_allowed;
static void *
limited_map_calloc(size_t count, size_t size)
{
  if (map_calloc_allowed == 0)
    return NULL;
  map_calloc_allowed--;
  return calloc(count, size);
}

/* When the address map can't get memory, the analysis raises instead of
   leaving blocks untracked: an untracked block never sees its free, so
   survival, peak and growth would be silently wrong.  */
- (void) testAllocationAnalysisRaisesWhenItsAddressMapCannotGrow
{
  TraceBuilder *b = named_builder();
  uint64_t frames[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: frames count: 2];
  for (uint64_t k = 0; k < 5000; k++)
    [b allocAt: b.start + k * 1000 address: 0x100000 + k * 64 size: 32 stack: 1];
  [b end: b.start + 6 * MS];
  GSPProcess *p = [self traceFrom: b name: @"addr-map-oom" instruments: nil].targetProcess;
  void *(*saved)(size_t, size_t) = GSPAllocationAddressMapCalloc;
  GSPAllocationAddressMapCalloc = limited_map_calloc;
  NSString *initial = nil, *grow = nil;
  @try
    {
      map_calloc_allowed = 0;   /* the first 4096-slot table */
      @try { (void)[[GSPAllocationAnalysis alloc] initWithProcess: p]; }
      @catch (NSException *e) { initial = [e name]; }
      map_calloc_allowed = 1;   /* the first table, then no growth: full at 4095 */
      @try { (void)[[GSPAllocationAnalysis alloc] initWithProcess: p]; }
      @catch (NSException *e) { grow = [e name]; }
      /* Each failed attempt is released, not leaked with its records.  */
      dropped_analyses = 0;
      for (int k = 0; k < 2; k++)
        {
          map_calloc_allowed = (unsigned)k;
          @autoreleasepool
            {
              @try { (void)[[CountingAllocationAnalysis alloc] initWithProcess: p]; }
              @catch (NSException *e) { }
            }
        }
    }
  @finally
    {
      GSPAllocationAddressMapCalloc = saved;
    }
  XCTAssertEqualObjects(initial, NSMallocException);
  XCTAssertEqualObjects(grow, NSMallocException);
  XCTAssertEqual(dropped_analyses, 2u);
  /* With memory, every block is tracked: 5000 live at the end.  */
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
  XCTAssertEqual(a.recordCount, (NSUInteger)5000);
  XCTAssertEqual(a.peakLiveBytes, (uint64_t)5000 * 32);
}

- (void) testCPUSampleSummaryGivesSpacingAndIntervals
{
  XCTAssertEqualObjects(GSPFormatCPUSampleSummary(0.131, 131, 131),
                        @"131.00 ms of CPU time in 131 samples");
  XCTAssertNil(GSPFormatCPUSampleWeighting(0.131, 131, 131));
  /* 1 ms timer, signals on a ~4 ms tick: the spacing and the intervals,
     not "missed" ticks (nothing is lost).  */
  XCTAssertEqualObjects(GSPFormatCPUSampleSummary(0.485, 485, 131),
                        @"485.00 ms of CPU time in 131 samples (one per 3.70 ms, "
                        @"weighted by the 485 timer intervals of 1.00 ms they carry)");
  XCTAssertEqualObjects(GSPFormatCPUSampleSummary(0.002, 2, 1),
                        @"2.00 ms of CPU time in 1 sample (one per 2.00 ms, "
                        @"weighted by the 2 timer intervals of 1.00 ms it carries)");
  /* gstrace's own arithmetic (ticks * interval us / 1e6) lands a hair
     under 1 ms per tick; it still reads 1.00 ms.  */
  XCTAssertEqualObjects(GSPFormatCPUSampleWeighting(2135 * 1000 / 1e6, 2135, 508),
                        @"one per 4.20 ms, weighted by the 2135 timer intervals of 1.00 ms they carry");
  /* Charged-to-caller or pruned trees can weigh less than their count. */
  XCTAssertEqualObjects(GSPFormatCPUSampleSummary(0.0, 0, 3),
                        @"0.00 µs of CPU time in 3 samples");
}

- (void) testFormatValueKeepsTheSignOfNegativeValues
{
  /* A paired After of -1.5 ms printed as "1.50 ms", the same as +1.5 ms. */
  XCTAssertEqualObjects([GSPComparison formatValue: -0.0015 kind: GSPCompareCPU], @"-1.50 ms");
  XCTAssertEqualObjects([GSPComparison formatValue: 0.0015 kind: GSPCompareCPU], @"1.50 ms");
  XCTAssertEqualObjects([GSPComparison formatValue: -2.5 kind: GSPCompareSignposts], @"-2.50 s");
  XCTAssertEqualObjects([GSPComparison formatValue: -2048 kind: GSPCompareAllocations], @"-2.00 KiB");
  /* Zero, negative zero and values that round to zero print unsigned. */
  XCTAssertEqualObjects([GSPComparison formatValue: 0 kind: GSPCompareCPU], @"0.00 µs");
  XCTAssertEqualObjects([GSPComparison formatValue: -0.0 kind: GSPCompareCPU], @"0.00 µs");
  XCTAssertEqualObjects([GSPComparison formatValue: -1e-12 kind: GSPCompareCPU], @"0.00 µs");
  XCTAssertEqualObjects([GSPComparison formatValue: 0 kind: GSPCompareAllocations], @"0 Bytes");
  XCTAssertEqualObjects([GSPComparison formatValue: -0.3 kind: GSPCompareAllocations], @"0 Bytes");
}

/* One run whose samples land in functions named by `names`, each name
   taking `counts` 1 ms samples, called from main. */
- (GSPTrace *) locatorRun: (NSArray *)names counts: (NSArray *)counts tag: (NSString *)tag
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4242];
  [b name: A_MAIN as: @"main"];
  uint64_t addresses[] = { A_HELPER, A_POLL, A_RECURSE };
  for (NSUInteger k = 0; k < names.count; k++)
    [b name: addresses[k] as: names[k]];
  [b thread: 4242 name: "synthetic" main: YES at: b.start];
  uint64_t t = b.start;
  for (NSUInteger k = 0; k < names.count; k++)
    for (int i = 0; i < [counts[k] intValue]; i++)
      {
        uint64_t frames[] = { addresses[k] + 0x10, A_MAIN + 0x10 };
        t += MS;
        [b sampleAt: t tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 frames: frames count: 2];
      }
  [b end: t + 2 * MS];
  return [self traceFrom: b name: tag instruments: nil];
}

- (void) testDiffFoldsLocatorsOfOneSymbol
{
  XCTAssertEqualObjects([GSPComparison foldedLocatorName: @"~sem_trywait+0x30"], @"~sem_trywait");
  XCTAssertEqualObjects([GSPComparison foldedLocatorName: @"~pthread_condattr_setpshared+0x2D0"],
                        @"~pthread_condattr_setpshared");
  for (NSString *kept in @[@"A::~A()", @"~+0x10", @"~sym+0x", @"~sym+0x1g", @"memcpy", @"lib.so+0x40"])
    XCTAssertEqualObjects([GSPComparison foldedLocatorName: kept], kept);

  /* Before: two locators of one unexported function (2 + 3 samples);
     after: a third offset of it (6 samples). */
  GSPTrace *before = [self locatorRun: @[@"~sem_trywait+0x30", @"~sem_trywait+0x50"]
                               counts: @[@2, @3] tag: @"locator-before"];
  GSPTrace *after = [self locatorRun: @[@"~sem_trywait+0x40"] counts: @[@6] tag: @"locator-after"];
  XCTAssertTrue([GSPComparison foldsLocators]);
  NSArray *rows = [GSPComparison compare: before with: after kind: GSPCompareCPU];
  XCTAssertEqual(rows.count, (NSUInteger)1);
  GSPComparisonRow *row = rows.firstObject;
  XCTAssertEqualObjects(row.name, @"~sem_trywait");
  XCTAssertEqualWithAccuracy(row.before, .005, 1e-9);
  XCTAssertEqualWithAccuracy(row.after, .006, 1e-9);
  BOOL foundPath = NO;
  for (GSPComparisonRow *path in [GSPComparison compare: before with: after kind: GSPCompareCPUCallPaths])
    if ([path.name isEqual: @"main → ~sem_trywait"])
      {
        foundPath = YES;
        XCTAssertEqualWithAccuracy(path.before, .005, 1e-9);
        XCTAssertEqualWithAccuracy(path.after, .006, 1e-9);
      }
  XCTAssertTrue(foundPath);

  /* --keep-locators: three rows, each gone or new. */
  [GSPComparison setFoldsLocators: NO];
  NSArray *kept = [GSPComparison compare: before with: after kind: GSPCompareCPU];
  [GSPComparison setFoldsLocators: YES];
  XCTAssertEqual(kept.count, (NSUInteger)3);
  for (GSPComparisonRow *r in kept)
    XCTAssertTrue([r.name hasPrefix: @"~sem_trywait+0x"]);
}

- (void) testCountFloorAppliesToSmallCPURowsOnly
{
  /* Run sets, 1 ms samples.  A small row: 8, 8, 8, 8, 8 samples before and
     none after.  Every MAD is 0, so the old floor of one sample read this
     as noise 8; the count floor (0.6745 sqrt(8) = 1.91 samples) reads 4.2. */
  NSArray *eight = @[@0.008, @0.008, @0.008, @0.008, @0.008], *none = @[@0, @0, @0, @0, @0];
  GSPComparisonRow *small = [GSPComparison runSetRowNamed: @"small" before: eight after: none
                                                  quantum: 0.001 kind: GSPCompareCPU];
  XCTAssertEqualWithAccuracy(small.noiseFloor, 0.6745 * sqrt(8) * 0.001, 1e-9);
  XCTAssertEqualWithAccuracy(small.noise, 8 / (0.6745 * sqrt(8)), 1e-6);
  /* Paired, the floor covers both sides' counts: 4 + 4 samples. */
  XCTAssertEqualWithAccuracy([GSPComparison countFloorForBefore: 0.004 after: 0.004 quantum: 0.001 paired: YES],
                             0.6745 * sqrt(8) * 0.001, 1e-9);
  /* A non-CPU kind keeps the plain floor. */
  GSPComparisonRow *bytes = [GSPComparison runSetRowNamed: @"bytes" before: @[@8, @8, @8] after: @[@0, @0, @0]
                                                  quantum: 1 kind: GSPCompareAllocations];
  XCTAssertEqualWithAccuracy(bytes.noiseFloor, 1.0, 1e-12);
  /* A large deterministic row: the floor stops at the cap of 3 samples, so a
     consistent +3% on a 540-sample row still gates. */
  XCTAssertEqualWithAccuracy([GSPComparison countFloorForBefore: 0.540 after: 0.556 quantum: 0.001 paired: YES],
                             GSPCountFloorCapSamples * 0.001, 1e-12);
  GSPComparisonRow *big = [GSPComparison pairedRowNamed: @"hot_inner"
    before: @[@0.540, @0.541, @0.539, @0.540, @0.542] after: @[@0.556, @0.557, @0.556, @0.555, @0.558]
    quantum: 0.001 kind: GSPCompareCPU];
  XCTAssertEqualWithAccuracy(big.noiseFloor, 0.003, 1e-12);
  XCTAssertTrue([GSPComparison row: big regressesAbove: 2 noiseK: 3]);
  /* The cost: a consistent +5% on a 100-sample row now reads 5 / 3 = 1.7
     (was 5 against a 1-sample floor).  CPU diffs gate on the total only,
     which keeps the plain floor. */
  GSPComparisonRow *mid = [GSPComparison pairedRowNamed: @"mid" before: @[@0.100, @0.100, @0.100, @0.100, @0.100]
    after: @[@0.105, @0.105, @0.105, @0.105, @0.105] quantum: 0.001 kind: GSPCompareCPU];
  XCTAssertEqualWithAccuracy(mid.noise, 5.0 / 3.0, 1e-9);
}

- (void) testSignpostMatching
{
  TraceBuilder *b = named_builder();
  uint64_t s = b.start;
  [b string: 1 value: "Load"];
  [b string: 2 value: "PointsOfInterest"];
  [b string: 3 value: "Tick"];
  [b signpostAt: s + 1 * MS kind: GSP_SIGNPOST_BEGIN spid: 7 name: 1 category: 2 message: "outer"];
  [b signpostAt: s + 2 * MS kind: GSP_SIGNPOST_BEGIN spid: 7 name: 1 category: 2 message: "inner"];
  [b signpostAt: s + 3 * MS kind: GSP_SIGNPOST_END spid: 7 name: 1 category: 2 message: NULL];
  [b signpostAt: s + 5 * MS kind: GSP_SIGNPOST_END spid: 7 name: 1 category: 2 message: "done"];
  [b signpostAt: s + 6 * MS kind: GSP_SIGNPOST_EVENT spid: 9 name: 3 category: 2 message: NULL];
  [b signpostAt: s + 7 * MS kind: GSP_SIGNPOST_BEGIN spid: 8 name: 1 category: 2 message: NULL];
  [b end: s + 10 * MS];
  GSPTrace *t = [self traceFrom: b name: @"signposts" instruments: nil];
  NSArray *sps = t.targetProcess.signposts;
  XCTAssertEqual([sps count], (NSUInteger)4);

  GSPSignpost *outer = [sps objectAtIndex: 0], *inner = [sps objectAtIndex: 1];
  XCTAssertEqualObjects(outer.beginMessage, @"outer");
  XCTAssertEqualObjects(outer.endMessage, @"done");
  XCTAssertEqual(outer.duration, (GSPTime)(4 * MS));
  XCTAssertEqual(inner.duration, (GSPTime)(1 * MS));
  XCTAssertTrue([[sps objectAtIndex: 2] isEvent]);
  XCTAssertTrue([[sps objectAtIndex: 3] isOpen]);
  XCTAssertTrue([GSPSignpostAnalysis isPointOfInterest: outer]);

  NSArray *sums = [GSPSignpostAnalysis summariesForSignposts: sps];
  GSPSignpostSummary *load = nil;
  for (GSPSignpostSummary *x in sums)
    if ([x.name isEqual: @"Load"])
      load = x;
  XCTAssertEqual(load.count, (NSUInteger)3);
}

- (void) testAllocationsTagsAndLifetimes
{
  TraceBuilder *b = named_builder();
  uint64_t s = b.start;
  uint64_t st[] = { A_COMPUTE + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: st count: 2];
  [b string: 5 value: "Widget"];
  /* an object: block at 0x10000, object pointer 8 bytes in (libobjc2) */
  [b allocAt: s + 1 * MS address: 0x10000 size: 24 stack: 1];
  [b tagAt: s + 1 * MS + 1000 address: 0x10008 classString: 5];
  /* a transient malloc */
  [b allocAt: s + 2 * MS address: 0x20000 size: 100 stack: 1];
  [b freeAt: s + 3 * MS address: 0x20000];
  /* a persistent malloc */
  [b allocAt: s + 4 * MS address: 0x30000 size: 1000 stack: 1];
  [b end: s + 10 * MS];
  GSPTrace *t = [self traceFrom: b name: @"allocs" instruments: nil];
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: t.targetProcess];

  XCTAssertEqual(a.recordCount, (NSUInteger)3);
  XCTAssertEqual(a.peakLiveBytes, (uint64_t)1024);
  NSArray *cats = [a categoriesFrom: 0 to: 0];
  GSPAllocationCategory *all = [cats objectAtIndex: 0];
  XCTAssertEqualObjects(all.name, @"All Heap Allocations");
  XCTAssertEqual(all.totalCount, (uint64_t)3);
  XCTAssertEqual(all.persistentBytes, (uint64_t)1024);
  XCTAssertEqual(all.transientCount, (uint64_t)1);
  BOOL sawWidget = NO;
  for (GSPAllocationCategory *c in cats)
    if ([c.name isEqual: @"Widget"])
      {
        sawWidget = YES;
        XCTAssertTrue(c.isObject);
        XCTAssertEqual(c.persistentCount, (uint64_t)1);
      }
  XCTAssertTrue(sawWidget);

  /* in a range ending before the free, the 100-byte block is persistent */
  GSPTime e = t.startTime + (GSPTime)(2.5 * MS);
  NSArray *early = [a categoriesFrom: 0 to: e];
  XCTAssertEqual([(GSPAllocationCategory *)[early objectAtIndex: 0] persistentBytes], (uint64_t)124);

  GSPCallTree *tree = [a callTreeFrom: 0 to: 0 persistentOnly: YES options: 0];
  XCTAssertEqual(tree.totalWeight, (uint64_t)1024);

  double live[4];
  [a liveBytes: live buckets: 4 start: t.startTime end: t.startTime + 8 * MS];
  XCTAssertEqualWithAccuracy(live[3], 1024.0, 0.5);
}

- (void) testLeakSnapshotsResolveClassAndStack
{
  TraceBuilder *b = named_builder();
  uint64_t st[] = { A_HELPER + 0x10, A_MAIN + 0x10 };
  [b stack: 3 frames: st count: 2];
  [b string: 6 value: "Leaky"];
  [b leakSnapshot: 1 at: b.start + MS leaks: [NSArray arrayWithObject:
    [NSArray arrayWithObjects: @0x40000, @24, @3, @6, nil]]];
  [b leakSnapshot: 2 at: b.start + 2 * MS leaks: [NSArray arrayWithObjects:
    [NSArray arrayWithObjects: @0x40000, @24, @3, @6, nil],
    [NSArray arrayWithObjects: @0x50000, @48, @3, @0, nil], nil]];
  [b end: b.start + 3 * MS];
  GSPTrace *t = [self traceFrom: b name: @"leaks" instruments: nil];
  GSPLeakAnalysis *la = [[GSPLeakAnalysis alloc] initWithProcess: t.targetProcess];

  XCTAssertEqual([t.targetProcess.leakSnapshots count], (NSUInteger)2);
  GSPLeakSnapshot *latest = la.latestSnapshot;
  XCTAssertEqual(latest.ordinal, (uint32_t)2);
  XCTAssertEqual(latest.leakedBytes, (uint64_t)72);
  XCTAssertEqual([[la newLeaksInSnapshot: latest] count], (NSUInteger)1);
  NSArray *groups = [la groupsForSnapshot: nil];
  XCTAssertEqualObjects([[groups objectAtIndex: 0] name], @"Malloc 48 Bytes");
  XCTAssertEqualObjects([[groups objectAtIndex: 1] name], @"Leaky");
  GSPLeak *leak = [[[groups objectAtIndex: 1] leaks] objectAtIndex: 0];
  NSArray *syms = [t.targetProcess.symbolicator symbolsForStack: leak.stack];
  XCTAssertEqualObjects([[syms objectAtIndex: 0] name], @"helper");
}

/* Two 72-byte malloc leaks, one allocated under libs-gui's JPEG check
   (libs-gui#1010) and one by the program: they are grouped apart, only
   the first is labelled, and hiding known leaks leaves the second.  */
- (void) testKnownGNUstepLeaksAreLabelledAndCanBeHidden
{
  TraceBuilder *b = named_builder();
  uint64_t jpeg = 0x8000;   /* after A_RECURSE */
  uint64_t known[] = { jpeg + 0x10, A_HELPER + 0x10, A_MAIN + 0x10 };
  uint64_t own[] = { A_HELPER + 0x20, A_MAIN + 0x10 };
  [b name: jpeg as: @"+[NSBitmapImageRep _bitmapIsJPEG:]"];
  [b stack: 3 frames: known count: 3];
  [b stack: 4 frames: own count: 2];
  [b leakSnapshot: 1 at: b.start + MS leaks: [NSArray arrayWithObjects:
    [NSArray arrayWithObjects: @0x40000, @72, @3, @0, nil],
    [NSArray arrayWithObjects: @0x50000, @72, @4, @0, nil], nil]];
  [b end: b.start + 2 * MS];
  GSPTrace *t = [self traceFrom: b name: @"knownleaks" instruments: nil];
  GSPLeakAnalysis *la = [[GSPLeakAnalysis alloc] initWithProcess: t.targetProcess];

  NSArray *groups = [la groupsForSnapshot: nil];
  XCTAssertEqual([groups count], (NSUInteger)2);
  NSUInteger labelled = 0;
  for (GSPLeakGroup *g in groups)
    {
      XCTAssertEqualObjects(g.name, @"Malloc 72 Bytes");
      XCTAssertEqual(g.count, (uint64_t)1);
      if (g.knownLeak != nil)
        {
          labelled++;
          XCTAssertEqualObjects(g.knownLeak.identifier, @"libs-gui#1010");
          XCTAssertEqual(((GSPLeak *)[g.leaks objectAtIndex: 0]).address, (uint64_t)0x40000);
        }
    }
  XCTAssertEqual(labelled, (NSUInteger)1);
  XCTAssertEqual([la knownLeakCountInSnapshot: nil], (NSUInteger)1);

  la.hidesKnownLeaks = YES;
  groups = [la groupsForSnapshot: nil];
  XCTAssertEqual([groups count], (NSUInteger)1);
  XCTAssertNil([[groups objectAtIndex: 0] knownLeak]);
  XCTAssertEqual(((GSPLeak *)[[[groups objectAtIndex: 0] leaks] objectAtIndex: 0]).address, (uint64_t)0x50000);
  GSPCallTree *tree = [la callTreeForSnapshot: nil options: 0];
  XCTAssertEqual(tree.root.totalWeight, (uint64_t)72);
}

- (void) testWin32uRunLoopWaitsAreIdle
{
  NSArray *waits = @[@"NtUserMsgWaitForMultipleObjectsEx", @"ZwUserMsgWaitForMultipleObjectsEx",
                    @"NtUserGetMessage", @"ZwUserGetMessage", @"NtUserWaitMessage",
                    @"ZwUserWaitMessage", @"NtUserPeekMessage", @"ZwUserPeekMessage"];
  for (NSString *wait in waits)
    {
      TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4242];
      [b name: A_MAIN as: @"main"];
      [b name: A_RUNLOOP as: @"-[GSRunLoopCtxtWin32 pollUntil:within:]"];
      [b name: A_POLL as: wait];
      [b name: A_COMPUTE as: @"dispatchEvent"];
      [b thread: 4242 name: "main" main: YES at: b.start];
      /* win32u is called directly; no USER32 wrapper frame survives. */
      uint64_t idle[] = { A_POLL + 0x10, A_RUNLOOP + 0x10, A_MAIN + 0x10 };
      uint64_t busy[] = { A_COMPUTE + 0x10, A_RUNLOOP + 0x10, A_MAIN + 0x10 };
      [b sampleAt: b.start + MS tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: idle count: 3];
      [b sampleAt: b.start + 2 * MS tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: busy count: 3];
      [b end: b.start + 3 * MS];
      GSPTrace *trace = [self traceFrom: b name: wait instruments: nil];
      GSPHangAnalysis *analysis = [[GSPHangAnalysis alloc] initWithProcess: trace.targetProcess
                                                                      thresholdSeconds: .25];
      XCTAssertTrue([analysis isIdleStack: trace.targetProcess.samples[0].stack]);
      XCTAssertFalse([analysis isIdleStack: trace.targetProcess.samples[1].stack]);
      XCTAssertTrue(analysis.runLoopDetected);
    }
}

- (void) testHangDetection
{
  TraceBuilder *b = named_builder();
  uint64_t s = b.start;
  uint64_t idle[] = { A_POLL + 0x10, A_RUNLOOP + 0x10, A_MAIN + 0x10 };
  uint64_t busy[] = { A_COMPUTE + 0x10, A_RUNLOOP + 0x10, A_MAIN + 0x10 };
  uint64_t t = s;
  /* launch: busy before the run loop ever waits -> not a hang */
  for (int i = 0; i < 40; i++, t += 10 * MS)
    [b sampleAt: t tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: busy count: 3];
  for (int i = 0; i < 10; i++, t += 10 * MS)
    [b sampleAt: t tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: idle count: 3];
  uint64_t hangStart = t;
  for (int i = 0; i < 60; i++, t += 10 * MS)   /* 600 ms busy */
    [b sampleAt: t tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: busy count: 3];
  for (int i = 0; i < 10; i++, t += 10 * MS)
    [b sampleAt: t tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: idle count: 3];
  for (int i = 0; i < 10; i++, t += 10 * MS)   /* 100 ms: below threshold */
    [b sampleAt: t tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: busy count: 3];
  [b sampleAt: t tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: idle count: 3];
  [b end: t];
  GSPTrace *trace = [self traceFrom: b name: @"hangs" instruments: nil];
  GSPHangAnalysis *h = [[GSPHangAnalysis alloc] initWithProcess: trace.targetProcess
                                                thresholdSeconds: 0.25];
  XCTAssertTrue(h.runLoopDetected);
  XCTAssertEqual([h.hangs count], (NSUInteger)1);
  GSPHang *hang = [h.hangs objectAtIndex: 0];
  XCTAssertEqual(hang.startTime, (GSPTime)hangStart);
  XCTAssertEqualWithAccuracy(hang.duration, 0.6, 0.011);
  XCTAssertEqual(hang.severity, GSPHangHang);
}

/* A hang's most common stack can stand for a minority of its samples:
   here 12 of 30, while one function reached through two other stacks has
   11.  The busy tree counts every main-thread sample of the hang and
   nothing else: not the run-loop wait that ends it, not another thread's
   samples, not CPU samples.  */
- (void) testHangBreakdownCountsEveryBusySample
{
  TraceBuilder *b = named_builder();
  [b thread: 77 name: "worker" main: NO at: b.start];
  uint64_t idle[] = { A_POLL + 0x10, A_RUNLOOP + 0x10, A_MAIN + 0x10 };
  uint64_t hot[] = { A_COMPUTE + 0x10, A_RUN + 0x10, A_RUNLOOP + 0x10, A_MAIN + 0x10 };
  uint64_t helperA[] = { A_HELPER + 0x10, A_RUN + 0x10, A_RUNLOOP + 0x10, A_MAIN + 0x10 };
  uint64_t helperB[] = { A_HELPER + 0x10, A_COMPUTE + 0x20, A_RUN + 0x10, A_RUNLOOP + 0x10, A_MAIN + 0x10 };
  uint64_t rec[] = { A_RECURSE + 0x10, A_RUN + 0x10, A_RUNLOOP + 0x10, A_MAIN + 0x10 };
  uint64_t t = b.start;
  for (int i = 0; i < 10; i++, t += 10 * MS)
    [b sampleAt: t tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: idle count: 3];
  uint64_t hangStart = t;
  /* 30 samples, interleaved: hot 12, helperA 6, helperB 5, rec 7.  */
  const char *order = "HAHRHBHAHRHBHAHRHBHAHRHBARBRAR";
  for (int i = 0; i < 30; i++, t += 10 * MS)
    {
      const uint64_t *f = hot;
      unsigned n = 4;
      switch (order[i])
        {
        case 'A': f = helperA; break;
        case 'B': f = helperB; n = 5; break;
        case 'R': f = rec; break;
        }
      [b sampleAt: t tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: f count: n];
    }
  [b sampleAt: hangStart + 5 * MS tid: 77 kind: GSP_SAMPLE_WALL weight: 1 frames: hot count: 4];
  [b sampleAt: hangStart + 5 * MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 9 frames: rec count: 4];
  for (int i = 0; i < 10; i++, t += 10 * MS)
    [b sampleAt: t tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: idle count: 3];
  [b end: t];
  GSPTrace *trace = [self traceFrom: b name: @"hang-breakdown" instruments: nil];
  GSPHangAnalysis *h = [[GSPHangAnalysis alloc] initWithProcess: trace.targetProcess
                                                thresholdSeconds: 0.25];
  XCTAssertEqual([h.hangs count], (NSUInteger)1);
  GSPHang *hang = [h.hangs objectAtIndex: 0];
  XCTAssertEqual(hang.startTime, (GSPTime)hangStart);
  XCTAssertEqual(hang.endTime, (GSPTime)(hangStart + 300 * MS));
  XCTAssertEqual(hang.sampleCount, (NSUInteger)30);
  XCTAssertEqual([[h evidenceForHang: hang][@"stacks"][@(hang.representativeStack)]
                   unsignedIntegerValue], (NSUInteger)12);

  GSPCallTree *tree = [h busyTreeForHang: hang options: GSPCallTreeTopFunctions];
  XCTAssertEqual(tree.totalWeight, (uint64_t)30);
  XCTAssertEqual(child(tree.root, @"-[Worker compute]").selfWeight, (uint64_t)12);
  XCTAssertEqual(child(tree.root, @"-[Worker compute]").totalWeight, (uint64_t)17);
  XCTAssertEqual(child(tree.root, @"helper").selfWeight, (uint64_t)11);
  XCTAssertEqual(child(tree.root, @"recurse").selfWeight, (uint64_t)7);
  XCTAssertEqual(child(tree.root, @"-[Worker run]").selfWeight, (uint64_t)0);
  XCTAssertEqual(child(tree.root, @"-[Worker run]").totalWeight, (uint64_t)30);
  XCTAssertNil(child(tree.root, @"poll"));
  /* The callers every sample passes through, which the report's by-total
     list leaves out: the run, the run loop and main, nothing else.  */
  NSMutableSet *common = [NSMutableSet set];
  for (GSPCallTreeNode *n in tree.root.children)
    if (n.totalWeight == tree.totalWeight)
      [common addObject: n.name];
  XCTAssertEqualObjects(common, ([NSSet setWithObjects: @"-[Worker run]",
    @"-[NSRunLoop runMode:beforeDate:]", @"main", nil]));
  /* The plain call tree of the hang also counts the wait sample at its
     end time, which is why the breakdown uses its own.  */
  XCTAssertEqual([h wallTreeForHang: hang options: 0].totalWeight, (uint64_t)31);
  XCTAssertEqual([h busyTreeForHang: hang options: 0].totalWeight, (uint64_t)30);
}

#if defined(__linux__)
- (void) checkRuntimeDebugSymbolsWithID: (NSData *)candidateID
                               imageID: (NSData *)imageID
                              expected: (BOOL)expected
                                layout: (BOOL)layout
{
  [self checkRuntimeDebugSymbolsWithID: candidateID imageID: imageID
                              expected: expected layout: layout sparseSize: 0];
}

/* sparseSize, when not 0, extends the debug file to that many bytes with a
   hole after its sections, and the test also checks that symbolizing did not
   raise the process's peak memory by anything near that size.  */
- (void) checkRuntimeDebugSymbolsWithID: (NSData *)candidateID
                               imageID: (NSData *)imageID
                              expected: (BOOL)expected
                                layout: (BOOL)layout
                            sparseSize: (off_t)sparseSize
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
  [fm createDirectoryAtPath: root withIntermediateDirectories: YES attributes: nil error: NULL];
  NSString *image = [root stringByAppendingPathComponent: @"runtime.so"];
  NSString *debug = [root stringByAppendingPathComponent: @"runtime.debug"];
  if (layout)
    {
      debug = [root stringByAppendingPathComponent: @".build-id/11/223344.debug"];
      [fm createDirectoryAtPath: debug.stringByDeletingLastPathComponent
        withIntermediateDirectories: YES attributes: nil error: NULL];
    }
  [symbol_elf_fixture(imageID, NO) writeToFile: image atomically: YES];
  [symbol_elf_fixture(candidateID, YES) writeToFile: debug atomically: YES];
  if (sparseSize > 0 && truncate(debug.fileSystemRepresentation, sparseSize) != 0)
    {
      NSLog(@"skipping: cannot extend %@ to %lld bytes (errno %d)", debug, (long long)sparseSize, errno);
      [fm removeItemAtPath: root error: NULL];
      return;
    }
  struct rusage before;
  getrusage(RUSAGE_SELF, &before);
  const char *current = getenv("GSP_DEBUG_ROOTS");
  NSString *saved = current ? [NSString stringWithUTF8String: current] : nil;
  @try
    {
      setenv("GSP_DEBUG_ROOTS", (layout ? root : debug).UTF8String, 1);
      XCTAssertEqualObjects([GSPSymbolicator buildIDForImageAtPath: image], imageID.length ? imageID : nil);
      XCTAssertEqualObjects([GSPSymbolicator matchingDebugFileForImageAtPath: image], expected ? debug : nil);
      TraceBuilder *builder = [[TraceBuilder alloc] initWithPID: 4242];
      [builder image: image.UTF8String base: 0x70000000 start: 0x70001000 end: 0x70002000];
      uint64_t frames[] = { 0x70001104 };
      [builder sampleAt: builder.start + MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 frames: frames count: 1];
      [builder end: builder.start + 2 * MS];
      GSPTrace *trace = [self traceFrom: builder name: @"debug-build-id" instruments: nil];
      GSPSymbol *symbol = [trace.targetProcess.symbolicator symbolForAddress: frames[0]];
      XCTAssertEqual(symbol.isUnknown, !expected);
      if (expected)
        XCTAssertEqualObjects(symbol.name, @"hidden_runtime");
      if (sparseSize > 0)
        {
          struct rusage after;
          getrusage(RUSAGE_SELF, &after);
          long grownKB = after.ru_maxrss - before.ru_maxrss;   /* KB on Linux */
          XCTAssertLessThan(grownKB, 512L * 1024,
                            @"symbolizing a %lld-byte debug file raised peak memory by %ld KB",
                            (long long)sparseSize, grownKB);
        }
      /* A changed root set must not reuse an adopted debug table. */
      setenv("GSP_DEBUG_ROOTS", "/nonexistent/pd-debug-root", 1);
      XCTAssertNil([GSPSymbolicator matchingDebugFileForImageAtPath: image]);
    }
  @finally
    {
      if (saved) setenv("GSP_DEBUG_ROOTS", saved.UTF8String, 1);
      else unsetenv("GSP_DEBUG_ROOTS");
      [fm removeItemAtPath: root error: NULL];
    }
}

- (void) testRecordedImageIDsPreserveLegacyAndRejectMalformedSuffix
{
  NSData *identifier = [NSData dataWithBytes: "\x11\x22\x33\x44" length: 4];
  TraceBuilder *builder = [[TraceBuilder alloc] initWithPID: 4242];
  [builder image: "/missing/legacy.so" base: 0x1000 start: 0x1100 end: 0x1200];
  [builder image: "/missing/current.so" base: 0x2000 start: 0x2100 end: 0x2200 buildID: identifier];
  [builder image: "/missing/bad.so" base: 0x3000 start: 0x3100 end: 0x3200 buildID: [NSData data]];
  [builder image: "/missing/oversized.so" base: 0x4000 start: 0x4100 end: 0x4200 buildID: [NSMutableData dataWithLength: 65]];
  [builder end: builder.start + MS];
  GSPTrace *trace = [self traceFrom: builder name: @"image-identities" instruments: nil];
  XCTAssertEqual(trace.targetProcess.images.count, (NSUInteger)4);
  XCTAssertNil([trace.targetProcess.images[0] buildID]);
  XCTAssertFalse([trace.targetProcess.images[0] buildIDInvalid]);
  XCTAssertEqualObjects([trace.targetProcess.images[1] buildID], identifier);
  XCTAssertFalse([trace.targetProcess.images[1] buildIDInvalid]);
  XCTAssertTrue([trace.targetProcess.images[2] buildIDInvalid]);
  XCTAssertTrue([trace.targetProcess.images[3] buildIDInvalid]);
}

- (void) testRecordedBuildIDOverridesChangedPathAndCanUseMatchingLocalFile
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
  [fm createDirectoryAtPath: root withIntermediateDirectories: YES attributes: nil error: NULL];
  NSString *image = [root stringByAppendingPathComponent: @"changed.so"];
  NSString *debug = [root stringByAppendingPathComponent: @"matching.debug"];
  NSData *recorded = [NSData dataWithBytes: "\x11\x22\x33\x44" length: 4];
  NSData *changed = [NSData dataWithBytes: "\x55\x66\x77\x88" length: 4];
  [symbol_elf_fixture(changed, YES) writeToFile: image atomically: YES];
  [symbol_elf_fixture(recorded, YES) writeToFile: debug atomically: YES];
  const char *current = getenv("GSP_DEBUG_ROOTS");
  NSString *saved = current ? [NSString stringWithUTF8String: current] : nil;
  @try
    {
      TraceBuilder *builder = [[TraceBuilder alloc] initWithPID: 4242];
      [builder image: image.UTF8String base: 0x70000000 start: 0x70001000 end: 0x70002000 buildID: recorded];
      [builder end: builder.start + MS];
      NSString *path = [builder writeBundleNamed: @"changed-image-id" instruments: nil];
      setenv("GSP_DEBUG_ROOTS", "/nonexistent/pd-debug-root", 1);
      GSPTrace *trace = [GSPTrace traceWithPath: path error: NULL];
      XCTAssertTrue([trace.targetProcess.symbolicator symbolForAddress: 0x70001104].isUnknown);
      setenv("GSP_DEBUG_ROOTS", debug.UTF8String, 1);
      trace = [GSPTrace traceWithPath: path error: NULL];
      XCTAssertEqualObjects([trace.targetProcess.symbolicator symbolForAddress: 0x70001104].name, @"hidden_runtime");
      [fm removeItemAtPath: image error: NULL];
      trace = [GSPTrace traceWithPath: path error: NULL];
      XCTAssertEqualObjects([trace.targetProcess.symbolicator symbolForAddress: 0x70001104].name, @"hidden_runtime");
      /* A legacy name-only snapshot cannot override a recorded ID. */
      NSString *cache = [path stringByAppendingPathComponent: @"symbols-4242.plist"];
      [@{@"70001104": @"wrong_legacy_name"} writeToFile: cache atomically: YES];
      trace = [GSPTrace traceWithPath: path error: NULL];
      XCTAssertEqualObjects([trace.targetProcess.symbolicator symbolForAddress: 0x70001104].name, @"hidden_runtime");
      NSDictionary *snapshot = [trace.targetProcess.symbolicator symbolSnapshotForAllStacks];
      NSMutableDictionary *portable = [snapshot mutableCopy];
      portable[@"Symbols"] = @{@"70001104": @"portable_matched_name"};
      [portable writeToFile: cache atomically: YES];
      setenv("GSP_DEBUG_ROOTS", "/nonexistent/pd-debug-root", 1);
      trace = [GSPTrace traceWithPath: path error: NULL];
      XCTAssertEqualObjects([trace.targetProcess.symbolicator symbolForAddress: 0x70001104].name, @"portable_matched_name");
      portable[@"Images"] = @[];
      [portable writeToFile: cache atomically: YES];
      trace = [GSPTrace traceWithPath: path error: NULL];
      XCTAssertTrue([trace.targetProcess.symbolicator symbolForAddress: 0x70001104].isUnknown);
      [fm removeItemAtPath: path error: NULL];
    }
  @finally
    {
      if (saved) setenv("GSP_DEBUG_ROOTS", saved.UTF8String, 1);
      else unsetenv("GSP_DEBUG_ROOTS");
      [fm removeItemAtPath: root error: NULL];
    }
}

static NSString *
packaged_table_fixture(NSString *dir, NSString *fileID, NSString *headerID)
{
  NSString *text = [NSString stringWithFormat:
    @"# build-id %@\n# soname libfixture.so\n# glibc-source 2.41-test\n"
    @"1100 40 hidden_fn|__GI_hidden_fn|other_alias\n1200 0 zero_mark\n1300 20 gamma_fn\n", headerID];
  NSString *path = [dir stringByAppendingPathComponent: [fileID stringByAppendingString: @".tsv"]];
  [text writeToFile: path atomically: YES encoding: NSUTF8StringEncoding error: NULL];
  return path;
}

- (void) testPackagedSymbolTableRowsAliasesZeroSizeAndBuildID
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
  NSString *other = [root stringByAppendingPathComponent: @"other"];
  [fm createDirectoryAtPath: other withIntermediateDirectories: YES attributes: nil error: NULL];
  NSData *identifier = [NSData dataWithBytes: "\xab\xcd\x01\x02" length: 4];
  NSData *mislabelled = [NSData dataWithBytes: "\xab\xcd\x01\x03" length: 4];
  packaged_table_fixture(root, @"abcd0102", @"abcd0102");
  packaged_table_fixture(root, @"abcd0103", @"abcd0102");   /* header names another build */
  NSArray *dirs = @[root];
  NSDictionary *row = [GSPSymbolicator packagedSymbolForBuildID: identifier offset: 0x1110 directories: dirs];
  XCTAssertEqualObjects(row[@"name"], @"hidden_fn");          /* the alias group's first name */
  XCTAssertEqualObjects(row[@"start"], @0x1100);
  XCTAssertEqualObjects(row[@"version"], @"2.41-test");
  XCTAssertEqualObjects([GSPSymbolicator packagedSymbolForBuildID: identifier offset: 0x1100 directories: dirs][@"name"],
                        @"hidden_fn");
  XCTAssertNil([GSPSymbolicator packagedSymbolForBuildID: identifier offset: 0x1140 directories: dirs]);  /* past the end */
  XCTAssertNil([GSPSymbolicator packagedSymbolForBuildID: identifier offset: 0x10ff directories: dirs]);
  XCTAssertEqualObjects([GSPSymbolicator packagedSymbolForBuildID: identifier offset: 0x1200 directories: dirs][@"name"],
                        @"zero_mark");
  XCTAssertNil([GSPSymbolicator packagedSymbolForBuildID: identifier offset: 0x1201 directories: dirs]);  /* zero size: exact only */
  XCTAssertEqualObjects([GSPSymbolicator packagedSymbolForBuildID: identifier offset: 0x131f directories: dirs][@"name"],
                        @"gamma_fn");
  XCTAssertNil([GSPSymbolicator packagedSymbolForBuildID: mislabelled offset: 0x1110 directories: dirs]);
  XCTAssertNil([GSPSymbolicator packagedSymbolForBuildID: [NSData dataWithBytes: "\x99" length: 1]
                                                  offset: 0x1110 directories: dirs]);
  /* The first directory with the build's table wins. */
  NSArray *both = @[other, root];
  XCTAssertEqualObjects([GSPSymbolicator packagedSymbolForBuildID: identifier offset: 0x1110
                                                      directories: both][@"name"], @"hidden_fn");
  [fm removeItemAtPath: root error: NULL];
}

- (void) testPackagedSymbolTableDirectoriesWalkUpFromTheExecutable
{
  NSArray *dirs = [GSPSymbolicator packagedSymbolTableDirectoriesForExecutable: @"/opt/pd/usr/runtime/bin/gstrace-bin"
                                                                   environment: @{}];
  /* The AppImage's table is in usr/runtime/share: gstrace (usr/runtime/bin)
     reaches it first, the app (usr/app/X.app) through the runtime/ sibling
     of its second ancestor.  */
  XCTAssertEqualObjects(dirs, (@[@"/opt/pd/usr/runtime/share/gsperformance/libc-symbols",
                                 @"/opt/pd/usr/runtime/runtime/share/gsperformance/libc-symbols",
                                 @"/opt/pd/usr/share/gsperformance/libc-symbols",
                                 @"/opt/pd/share/gsperformance/libc-symbols",
                                 @"/opt/pd/runtime/share/gsperformance/libc-symbols"]));
  dirs = [GSPSymbolicator packagedSymbolTableDirectoriesForExecutable:
           @"/opt/pd/usr/app/PerformanceDashboard.app/PerformanceDashboard" environment: @{}];
  XCTAssertEqualObjects(dirs, (@[@"/opt/pd/usr/app/share/gsperformance/libc-symbols",
                                 @"/opt/pd/usr/app/runtime/share/gsperformance/libc-symbols",
                                 @"/opt/pd/usr/share/gsperformance/libc-symbols",
                                 @"/opt/pd/usr/runtime/share/gsperformance/libc-symbols",
                                 @"/opt/pd/share/gsperformance/libc-symbols",
                                 @"/opt/pd/runtime/share/gsperformance/libc-symbols"]));
  XCTAssertEqualObjects([GSPSymbolicator packagedSymbolTableDirectoriesForExecutable: @"/opt/pd/usr/runtime/bin/gstrace-bin"
                          environment: @{@"GSP_LIBC_SYMBOLS": @"/srv/tables"}], @[@"/srv/tables"]);
  XCTAssertEqualObjects([GSPSymbolicator packagedSymbolTableDirectoriesForExecutable: @"/opt/pd/usr/runtime/bin/gstrace-bin"
                          environment: @{@"GSP_LIBC_SYMBOLS": @"relative/tables"}], @[]);
  XCTAssertEqualObjects([GSPSymbolicator packagedSymbolTableDirectoriesForExecutable: @"gstrace" environment: @{}], @[]);
}

- (void) testPackagedTableNamesALocatorFrameOnlyForItsBuild
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
  NSString *tables = [root stringByAppendingPathComponent: @"tables"];
  [fm createDirectoryAtPath: tables withIntermediateDirectories: YES attributes: nil error: NULL];
  NSString *image = [root stringByAppendingPathComponent: @"libfixture.so"];
  NSData *identifier = [NSData dataWithBytes: "\x5a\x5b\x5c\x5d" length: 4];
  [symbol_elf_fixture(identifier, NO) writeToFile: image atomically: YES];   /* .dynsym only: "exported" */
  const char *current = getenv("GSP_LIBC_SYMBOLS");
  NSString *saved = current ? [NSString stringWithUTF8String: current] : nil;
  const char *roots = getenv("GSP_DEBUG_ROOTS");
  NSString *savedRoots = roots ? [NSString stringWithUTF8String: roots] : nil;
  @try
    {
      TraceBuilder *builder = [[TraceBuilder alloc] initWithPID: 4242];
      [builder image: image.UTF8String base: 0x70000000 start: 0x70001000 end: 0x70002000 buildID: identifier];
      [builder end: builder.start + MS];
      NSString *path = [builder writeBundleNamed: @"packaged-table" instruments: nil];
      setenv("GSP_DEBUG_ROOTS", "/nonexistent/pd-debug-root", 1);
      setenv("GSP_LIBC_SYMBOLS", tables.UTF8String, 1);
      /* No table for this build: the locator. */
      GSPTrace *trace = [GSPTrace traceWithPath: path error: NULL];
      GSPSymbol *symbol = [trace.targetProcess.symbolicator symbolForAddress: 0x70001104];
      XCTAssertEqualObjects(symbol.name, @"~exported+0x104");
      XCTAssertTrue(symbol.isUnknown);
      XCTAssertNil(symbol.tableVersion);
      /* A table for another build, even under this build's file name, changes nothing. */
      packaged_table_fixture(tables, @"5a5b5c5d", @"5a5b5c5e");
      trace = [GSPTrace traceWithPath: path error: NULL];
      XCTAssertEqualObjects([trace.targetProcess.symbolicator symbolForAddress: 0x70001104].name, @"~exported+0x104");
      [fm removeItemAtPath: [tables stringByAppendingPathComponent: @"5a5b5c5d.tsv"] error: NULL];
      NSString *moved = [root stringByAppendingPathComponent: @"walk"];
      [fm createDirectoryAtPath: moved withIntermediateDirectories: YES attributes: nil error: NULL];
      packaged_table_fixture(moved, @"5a5b5c5d", @"5a5b5c5d");
      setenv("GSP_LIBC_SYMBOLS", moved.UTF8String, 1);
      trace = [GSPTrace traceWithPath: path error: NULL];
      symbol = [trace.targetProcess.symbolicator symbolForAddress: 0x70001104];
      XCTAssertEqualObjects(symbol.name, @"hidden_fn");           /* a plain name, no "~" */
      XCTAssertFalse(symbol.isUnknown);
      XCTAssertEqual(symbol.start, (uint64_t)0x70001100);
      XCTAssertEqualObjects(symbol.tableVersion, @"2.41-test");
      /* Past the row's end, the locator again. */
      symbol = [trace.targetProcess.symbolicator symbolForAddress: 0x70001150];
      XCTAssertEqualObjects(symbol.name, @"~exported+0x150");
      XCTAssertTrue(symbol.isUnknown);
      /* An exported function keeps its .dynsym name. */
      XCTAssertEqualObjects([trace.targetProcess.symbolicator symbolForAddress: 0x70001010].name, @"exported");
      /* An embedded snapshot's locator name gives way to the table; a real
         embedded name does not. */
      NSMutableDictionary *portable = [[trace.targetProcess.symbolicator symbolSnapshotForAllStacks] mutableCopy];
      portable[@"Symbols"] = @{@"70001104": @"~exported+0x104", @"70001108": @"saved_name"};
      [portable writeToFile: [path stringByAppendingPathComponent: @"symbols-4242.plist"] atomically: YES];
      trace = [GSPTrace traceWithPath: path error: NULL];
      symbol = [trace.targetProcess.symbolicator symbolForAddress: 0x70001104];
      XCTAssertEqualObjects(symbol.name, @"hidden_fn");
      XCTAssertEqualObjects(symbol.tableVersion, @"2.41-test");
      XCTAssertEqualObjects([trace.targetProcess.symbolicator symbolForAddress: 0x70001108].name, @"saved_name");
      [fm removeItemAtPath: path error: NULL];
    }
  @finally
    {
      if (saved) setenv("GSP_LIBC_SYMBOLS", saved.UTF8String, 1);
      else unsetenv("GSP_LIBC_SYMBOLS");
      if (savedRoots) setenv("GSP_DEBUG_ROOTS", savedRoots.UTF8String, 1);
      else unsetenv("GSP_DEBUG_ROOTS");
      [fm removeItemAtPath: root error: NULL];
    }
}

/* One exported function, several unwind entries: glibc's clone gives its
   child entry FDEs of its own, so the bottom frame of every thread clone
   starts lies in an FDE that begins inside the export.  The symbol's size
   names those frames; past its end the locator stays.  */
- (void) testSizedExportNamesFramesInItsLaterFDEs
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
  NSString *tables = [root stringByAppendingPathComponent: @"tables"];
  [fm createDirectoryAtPath: tables withIntermediateDirectories: YES attributes: nil error: NULL];
  NSString *path = [root stringByAppendingPathComponent: @"libclonelike.so"];
  NSData *identifier = [NSData dataWithBytes: "\x6a\x6b\x6c\x6d" length: 4];
  NSMutableData *image = [symbol_elf_fixture(identifier, NO) mutableCopy];   /* "exported" at 0x1000 */
  uint8_t *bytes = image.mutableBytes;
  ((Elf64_Sym *)(bytes + 512))->st_size = 0x5b;                            /* clone's size: to 0x105b */
  Elf64_Ehdr *header = (Elf64_Ehdr *)bytes;
  header->e_shnum = 6; header->e_shstrndx = 4;
  Elf64_Shdr *sections = (Elf64_Shdr *)(bytes + 1024);
  const char names[] = "\0.eh_frame_hdr\0.shstrtab\0";
  memcpy(bytes + 768, names, sizeof(names));
  sections[4].sh_type = FixtureSHTStrtab; sections[4].sh_offset = 768;
  sections[4].sh_size = sizeof(names);
  /* .eh_frame_hdr: version 1, pcrel|sdata4 frame pointer, udata4 count,
     datarel|sdata4 table of (function start, FDE) relative to sh_addr.  */
  const uint64_t hdrAddr = 0x2000;
  const uint64_t starts[] = { 0x1000, 0x103a, 0x104a, 0x1080 };   /* clone's layout, then a hidden function */
  uint8_t *hdr = bytes + 832;
  hdr[0] = 1; hdr[1] = 0x1b; hdr[2] = 0x03; hdr[3] = 0x3b;
  uint32_t fdes = 4;
  memcpy(hdr + 8, &fdes, 4);
  for (unsigned k = 0; k < fdes; k++)
    {
      int32_t rel = (int32_t)((int64_t)starts[k] - (int64_t)hdrAddr);
      memcpy(hdr + 12 + 8 * k, &rel, 4);
    }
  sections[5].sh_type = SHT_PROGBITS; sections[5].sh_name = 1;
  sections[5].sh_addr = hdrAddr; sections[5].sh_offset = 832;
  sections[5].sh_size = 12 + 8 * fdes;
  [image writeToFile: path atomically: YES];
  const char *current = getenv("GSP_LIBC_SYMBOLS");
  NSString *saved = current ? [NSString stringWithUTF8String: current] : nil;
  const char *roots = getenv("GSP_DEBUG_ROOTS");
  NSString *savedRoots = roots ? [NSString stringWithUTF8String: roots] : nil;
  @try
    {
      setenv("GSP_DEBUG_ROOTS", "/nonexistent/pd-debug-root", 1);
      setenv("GSP_LIBC_SYMBOLS", tables.UTF8String, 1);   /* no table for this build */
      TraceBuilder *builder = [[TraceBuilder alloc] initWithPID: 4242];
      [builder image: path.UTF8String base: 0x70000000 start: 0x70001000 end: 0x70002000 buildID: identifier];
      [builder end: builder.start + MS];
      NSString *bundle = [builder writeBundleNamed: @"multi-fde-export" instruments: nil];
      GSPTrace *trace = [GSPTrace traceWithPath: bundle error: NULL];
      GSPSymbolicator *symbols = trace.targetProcess.symbolicator;
      GSPSymbol *symbol = [symbols symbolForAddress: 0x70001010];          /* the first FDE */
      XCTAssertEqualObjects(symbol.name, @"exported");
      symbol = [symbols symbolForAddress: 0x70001040];                     /* the second: clone's child entry */
      XCTAssertEqualObjects(symbol.name, @"exported");
      XCTAssertFalse(symbol.isUnknown);
      XCTAssertEqual(symbol.start, (uint64_t)0x70001000);
      XCTAssertEqualObjects([symbols symbolForAddress: 0x7000105a].name, @"exported");   /* last byte */
      /* Past the export's size, in the same FDE or the next: the locator. */
      symbol = [symbols symbolForAddress: 0x7000105b];
      XCTAssertEqualObjects(symbol.name, @"~exported+0x4a");
      XCTAssertTrue(symbol.isUnknown);
      symbol = [symbols symbolForAddress: 0x70001090];
      XCTAssertEqualObjects(symbol.name, @"~exported+0x80");
      XCTAssertTrue(symbol.isUnknown);
      [fm removeItemAtPath: bundle error: NULL];
    }
  @finally
    {
      if (saved) setenv("GSP_LIBC_SYMBOLS", saved.UTF8String, 1);
      else unsetenv("GSP_LIBC_SYMBOLS");
      if (savedRoots) setenv("GSP_DEBUG_ROOTS", savedRoots.UTF8String, 1);
      else unsetenv("GSP_DEBUG_ROOTS");
      [fm removeItemAtPath: root error: NULL];
    }
}

- (void) testReusedMappingWithDifferentRecordedIdentityStaysUnknown
{
  TraceBuilder *builder = [[TraceBuilder alloc] initWithPID: 4242];
  NSData *one = [NSData dataWithBytes: "1111" length: 4];
  NSData *two = [NSData dataWithBytes: "2222" length: 4];
  [builder image: "/missing/one.so" base: 0x70000000 start: 0x70001000 end: 0x70002000 buildID: one];
  [builder image: "/missing/two.so" base: 0x70000000 start: 0x70001000 end: 0x70002000 buildID: two];
  [builder name: 0x70001100 as: @"cannot_assign_to_one_lifetime"];
  [builder end: builder.start + MS];
  GSPTrace *trace = [self traceFrom: builder name: @"reused-image-id" instruments: nil];
  XCTAssertTrue([trace.targetProcess.images[0] identityAmbiguous]);
  XCTAssertTrue([trace.targetProcess.images[1] identityAmbiguous]);
  XCTAssertTrue([trace.targetProcess.symbolicator symbolForAddress: 0x70001104].isUnknown);
}

- (void) testBuildIDVerificationCacheInvalidatesReplacedFiles
{
  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
  NSData *one = [NSData dataWithBytes: "1111" length: 4];
  NSData *two = [NSData dataWithBytes: "2222" length: 4];
  [symbol_elf_fixture(one, YES) writeToFile: path atomically: YES];
  NSData *first = [GSPSymbolicator buildIDForImageAtPath: path];
  XCTAssertTrue(first == [GSPSymbolicator buildIDForImageAtPath: path]);
  [symbol_elf_fixture(two, YES) writeToFile: path atomically: YES];
  XCTAssertEqualObjects([GSPSymbolicator buildIDForImageAtPath: path], two);
  [[NSFileManager defaultManager] removeItemAtPath: path error: NULL];
  XCTAssertNil([GSPSymbolicator buildIDForImageAtPath: path]);
}

- (void) testFiveHundredNonoverlappingImagesKeepMatchedSymbols
{
  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
  NSData *identifier = [NSData dataWithBytes: "1111" length: 4];
  [symbol_elf_fixture(identifier, YES) writeToFile: path atomically: YES];
  @try
    {
      TraceBuilder *builder = [[TraceBuilder alloc] initWithPID: 4242];
      for (NSUInteger i = 0; i < 500; i++)
        [builder image: path.UTF8String base: i * 0x10000
                 start: i * 0x10000 + 0x1000 end: i * 0x10000 + 0x2000 buildID: identifier];
      [builder end: builder.start + MS];
      GSPTrace *trace = [self traceFrom: builder name: @"plugin-image-inventory" instruments: nil];
      XCTAssertEqual(trace.targetProcess.images.count, (NSUInteger)500);
      for (NSUInteger i = 0; i < 500; i++)
        {
          XCTAssertFalse([trace.targetProcess.images[i] identityAmbiguous]);
          XCTAssertEqualObjects([trace.targetProcess.symbolicator symbolForAddress: i * 0x10000 + 0x1104].name,
                                @"hidden_runtime");
        }
    }
  @finally { [[NSFileManager defaultManager] removeItemAtPath: path error: NULL]; }
}

- (void) testLargeImageInventoryBoundsAmbiguityWork
{
  TraceBuilder *builder = [[TraceBuilder alloc] initWithPID: 4242];
  for (NSUInteger i = 0; i < 8192; i++)
    [builder image: "/missing/image.so" base: 0x1000 * i
             start: 0x1000 * i end: 0x1000 * i + 0x800];
  [builder end: builder.start + MS];
  GSPTrace *trace = [self traceFrom: builder name: @"large-image-inventory" instruments: nil];
  XCTAssertEqual(trace.targetProcess.images.count, (NSUInteger)8192);
  for (GSPImage *image in trace.targetProcess.images)
    XCTAssertTrue(image.identityAmbiguous);
}

- (void) testDebuglinkWithoutBuildIDRequiresMatchingCRC
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
  [fm createDirectoryAtPath: root withIntermediateDirectories: YES attributes: nil error: NULL];
  NSString *path = [root stringByAppendingPathComponent: @"image.so"];
  NSString *debug = [root stringByAppendingPathComponent: @"image.debug"];
  NSData *debugData = symbol_elf_fixture([NSData data], YES);
  [debugData writeToFile: debug atomically: YES];
  NSMutableData *image = [symbol_elf_fixture([NSData data], NO) mutableCopy];
  uint8_t *bytes = image.mutableBytes;
  Elf64_Ehdr *header = (Elf64_Ehdr *)bytes;
  header->e_shnum = 6; header->e_shstrndx = 4;
  Elf64_Shdr *sections = (Elf64_Shdr *)(bytes + 1024);
  const char names[] = "\0.gnu_debuglink\0.shstrtab\0";
  memcpy(bytes + 768, names, sizeof(names));
  sections[4].sh_type = FixtureSHTStrtab; sections[4].sh_offset = 768;
  sections[4].sh_size = sizeof(names);
  sections[5].sh_type = SHT_PROGBITS; sections[5].sh_name = 1;
  sections[5].sh_offset = 832; sections[5].sh_size = 16;
  memcpy(bytes + 832, "image.debug", 12);
  uint32_t crc = (uint32_t)crc32(0, debugData.bytes, (uInt)debugData.length);
  memcpy(bytes + 844, &crc, 4);
  @try
    {
      [image writeToFile: path atomically: YES];
      XCTAssertNil([GSPSymbolicator buildIDForImageAtPath: path]);
      XCTAssertEqualObjects([GSPSymbolicator matchingDebugFileForImageAtPath: path], debug);
      /* Same name and richer symbols are insufficient after one byte changes. */
      crc ^= 1; memcpy(bytes + 844, &crc, 4);
      [image writeToFile: path atomically: YES];
      XCTAssertNil([GSPSymbolicator matchingDebugFileForImageAtPath: path]);
    }
  @finally { [fm removeItemAtPath: root error: NULL]; }
}

- (void) testRuntimeDebugSymbolsMatchBuildIDInExplicitFile
{
  NSData *identifier = [NSData dataWithBytes: "\x11\x22\x33\x44" length: 4];
  [self checkRuntimeDebugSymbolsWithID: identifier imageID: identifier expected: YES layout: NO];
}

- (void) testRuntimeDebugSymbolsMatchBuildIDDirectory
{
  NSData *identifier = [NSData dataWithBytes: "\x11\x22\x33\x44" length: 4];
  [self checkRuntimeDebugSymbolsWithID: identifier imageID: identifier expected: YES layout: YES];
}

- (void) testRuntimeDebugSymbolsRejectDifferentBuildID
{
  NSData *identifier = [NSData dataWithBytes: "\x11\x22\x33\x44" length: 4];
  NSData *other = [NSData dataWithBytes: "\x55\x66\x77\x88" length: 4];
  [self checkRuntimeDebugSymbolsWithID: other imageID: identifier expected: NO layout: YES];
}

- (void) testRuntimeDebugSymbolsRejectMissingBuildID
{
  NSData *identifier = [NSData dataWithBytes: "\x11\x22\x33\x44" length: 4];
  [self checkRuntimeDebugSymbolsWithID: [NSData data] imageID: identifier expected: NO layout: NO];
  [self checkRuntimeDebugSymbolsWithID: identifier imageID: [NSData data] expected: NO layout: NO];
}

/* A separate debug file of 2 GiB or more is mapped, not read: libs-base reads
   such a file whole into memory, and with its 9750aec7 (after base-1_32_0) it
   raises instead.  The file is sparse, so it costs no disk.  */
- (void) testRuntimeDebugSymbolsMapDebugFileOver2GiB
{
  if (sizeof(NSUInteger) < 8)
    return;
  NSData *identifier = [NSData dataWithBytes: "\x11\x22\x33\x44" length: 4];
  [self checkRuntimeDebugSymbolsWithID: identifier imageID: identifier expected: YES layout: YES
                            sparseSize: (off_t)2200000000LL];
}
#endif

- (void) testBuildIDVerificationUsesNativeUnicodePath
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
  NSString *path = [directory stringByAppendingPathComponent: @"symbols-é-測試.so"];
  NSData *identifier = [NSData dataWithBytes: "1234" length: 4];
  XCTAssertTrue([fm createDirectoryAtPath: directory withIntermediateDirectories: YES attributes: nil error: NULL]);
  @try
    {
      XCTAssertTrue([symbol_elf_fixture(identifier, YES) writeToFile: path atomically: YES]);
      XCTAssertEqualObjects([GSPSymbolicator buildIDForImageAtPath: path], identifier);
      XCTAssertNil([GSPSymbolicator buildIDForImageAtPath: directory]);
      XCTAssertTrue([fm removeItemAtPath: path error: NULL]);
      XCTAssertNil([GSPSymbolicator buildIDForImageAtPath: path]);
    }
  @finally
    {
      [fm removeItemAtPath: directory error: NULL];
    }
}

- (void) testSymbolNames
{
  XCTAssertEqualObjects([GSPSymbolicator prettyObjCName: @"_i_Foo__doWork_with_"],
                        @"-[Foo doWork:with:]");
  XCTAssertEqualObjects([GSPSymbolicator prettyObjCName: @"_c_Foo_Cat_bar"],
                        @"+[Foo(Cat) bar]");
  XCTAssertNil([GSPSymbolicator prettyObjCName: @"main"]);
  XCTAssertEqualObjects([GSPSymbolicator demangle: @"_ZN3foo3barEv"], @"foo::bar()");
  XCTAssertTrue([GSPSymbolicator isSystemLibraryPath: @"/usr/lib/x86_64-linux-gnu/libc.so.6"]);
  XCTAssertTrue([GSPSymbolicator isSystemLibraryPath:
    @"/usr/GNUstep/System/Library/Libraries/libgnustep-base.so.1.31"]);
  XCTAssertFalse([GSPSymbolicator isSystemLibraryPath: @"/home/me/MyApp.app/MyApp"]);
}

- (void) testEmbeddedSymbolsPreserveUnknownFrames
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4242];
  uint64_t frames[] = { 0x140000010ull, 0x140000020ull, 0 };
  [b sampleAt: b.start + MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 1
       frames: frames count: 3];
  [b end: b.start + 2 * MS];
  GSPTrace *t = [self traceFrom: b name: @"embed-unknown" instruments: nil];
  GSPSymbolicator *symbols = t.targetProcess.symbolicator;
  XCTAssertTrue([symbols symbolForFrame: frames[0] index: 0].isUnknown);
  NSDictionary *table = [symbols symbolTableForAllStacks];
  XCTAssertEqualObjects([table objectForKey: @"140000010"], @"0x140000010");
  XCTAssertEqualObjects([table objectForKey: @"14000001f"], @"0x14000001f");
  XCTAssertEqualObjects([table objectForKey: @"0"], @"0x0");
  XCTAssertNil([table objectForKey: @"ffffffffffffffff"]);
  XCTAssertEqualObjects([symbols symbolSnapshotForAllStacks], table);
  NSString *file = [t.path stringByAppendingPathComponent: @"symbols-4242.plist"];
  XCTAssertTrue([table writeToFile: file atomically: YES]);
  GSPTrace *reopened = [GSPTrace traceWithPath: t.path error: NULL];
  for (NSUInteger i = 0; i < 3; i++)
    {
      XCTAssertEqualObjects([symbols symbolForFrame: frames[i] index: i].name,
        [reopened.targetProcess.symbolicator symbolForFrame: frames[i] index: i].name);
      XCTAssertTrue([reopened.targetProcess.symbolicator symbolForFrame: frames[i] index: i].isUnknown);
    }
}

- (void) testResolutionSummaryCountsReferencedStacksAndCPUWeights
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4242];
  [b image: "/missing/libpartial.so" base: 0x1000000 start: 0x1000100 end: 0x1001000];
  uint64_t sampled[] = { 0x1000100, 0x1000201, 0 };
  uint64_t allocated[] = { 0x1000200, 0x1000301 };
  uint64_t unused[] = { 0xdeadbeef };
  [b sampleAt: b.start+MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 3 frames: sampled count: 3];
  [b sampleAt: b.start+2*MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 2 frames: sampled count: 3];
  [b sampleAt: b.start+3*MS tid: 4242 kind: GSP_SAMPLE_WALL weight: 99 frames: sampled count: 3];
  [b stack: 42 frames: allocated count: 2];
  [b allocAt: b.start+4*MS address: 0x1234 size: 16 stack: 42];
  [b stack: 43 frames: unused count: 1];
  [b end: b.start+5*MS];
  GSPTrace *trace = [self traceFrom: b name: @"coverage" instruments: nil];
  NSDictionary *names = @{ @"1000100": @"resolved_function", @"1000200": @"libpartial.so+0x200",
                           @"1000300": @"real_function+0x300", @"0": @"0x0" };
  [names writeToFile: [trace.path stringByAppendingPathComponent: @"symbols-4242.plist"] atomically: YES];
  trace = [GSPTrace traceWithPath: trace.path error: NULL];
  NSDictionary *coverage = [trace.targetProcess.symbolicator resolutionSummary];
  XCTAssertEqual([[coverage objectForKey: @"stacks"] unsignedIntegerValue], (NSUInteger)2);
  XCTAssertEqual([[coverage objectForKey: @"frames"] unsignedLongLongValue], (uint64_t)5);
  XCTAssertEqual([[coverage objectForKey: @"unresolved"] unsignedLongLongValue], (uint64_t)3);
  XCTAssertEqual([[coverage objectForKey: @"cpuFrames"] unsignedLongLongValue], (uint64_t)15);
  XCTAssertEqual([[coverage objectForKey: @"cpuUnresolved"] unsignedLongLongValue], (uint64_t)10);
  XCTAssertEqual([[coverage objectForKey: @"cpuSampleWeight"] unsignedLongLongValue], (uint64_t)5);
  NSArray *addresses = [trace.targetProcess.symbolicator addressesForStack: trace.targetProcess.samples[0].stack];
  XCTAssertEqual([[addresses lastObject] unsignedLongLongValue], (uint64_t)0);
  NSArray *modules = [coverage objectForKey: @"modules"];
  XCTAssertEqual([modules count], (NSUInteger)2);
  for (NSDictionary *row in modules)
    if ([[row objectForKey: @"path"] isEqual: @"/missing/libpartial.so"])
      {
        XCTAssertEqual([[row objectForKey: @"frames"] unsignedIntegerValue], (NSUInteger)4);
        XCTAssertEqual([[row objectForKey: @"unresolved"] unsignedIntegerValue], (NSUInteger)2);
      }
}

- (void) testResolutionSummaryAllocationsAndAgentFiltering
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4242];
  [b image: "/missing/libgsperf-agent.so" base: 0x2000000 start: 0x2000100 end: 0x2001000];
  uint64_t frames[] = { 0x2000100, 0x3000201 };
  [b stack: 10 frames: frames count: 2];
  [b allocAt: b.start+MS address: 0x1234 size: 8 stack: 10];
  [b end: b.start+2*MS];
  GSPTrace *trace = [self traceFrom: b name: @"coverage-alloc" instruments: nil];
  NSDictionary *coverage = [trace.targetProcess.symbolicator resolutionSummary];
  XCTAssertEqual([[coverage objectForKey: @"frames"] unsignedIntegerValue], (NSUInteger)1);
  XCTAssertEqual([[coverage objectForKey: @"unresolved"] unsignedIntegerValue], (NSUInteger)1);
  XCTAssertEqual([[coverage objectForKey: @"cpuFrames"] unsignedIntegerValue], (NSUInteger)0);
  XCTAssertEqual([[coverage objectForKey: @"cpuSampleWeight"] unsignedIntegerValue], (NSUInteger)0);
}

- (void) testExporters
{
  TraceBuilder *b = [self cpuBuilder];
  [b end: b.start + 50 * MS];
  GSPTrace *t = [self traceFrom: b name: @"export" instruments: nil];
  NSError *error = nil;
  for (NSString *fmt in [NSArray arrayWithObjects: @"json", @"chrome", @"speedscope", nil])
    {
      NSData *d = [GSPExporter exportTrace: t process: nil format: fmt table: nil error: &error];
      XCTAssertNotNil(d, @"%@: %@", fmt, error);
      id obj = [NSJSONSerialization JSONObjectWithData: d options: 0 error: &error];
      XCTAssertNotNil(obj, @"%@ is not valid JSON: %@", fmt, error);
    }
  NSString *folded = [[NSString alloc] initWithData:
    [GSPExporter exportTrace: t process: nil format: @"collapsed" table: nil error: NULL]
                                           encoding: NSUTF8StringEncoding];
  XCTAssertTrue([folded rangeOfString: @"main;-[Worker_run];-[Worker_compute] 3"].location
                != NSNotFound, @"%@", folded);
  NSString *csv = [[NSString alloc] initWithData:
    [GSPExporter exportTrace: t process: nil format: @"csv" table: @"samples" error: NULL]
                                        encoding: NSUTF8StringEncoding];
  XCTAssertTrue([csv hasPrefix: @"time,tid,kind,weight,stack\n"]);
  XCTAssertNil([GSPExporter exportTrace: t process: nil format: @"bogus" table: nil error: &error]);
}

- (void) testAllocationExportsFoldAndStream
{
  TraceBuilder *b = named_builder();
  uint64_t one[] = { A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  uint64_t two[] = { A_COMPUTE + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  [b stack: 1 frames: one count: 3];
  [b stack: 2 frames: two count: 3];
  [b allocAt: b.start + MS address: 0x10000 size: 32 stack: 1];
  [b allocAt: b.start + 2 * MS address: 0x20000 size: 64 stack: 1];
  [b allocAt: b.start + 3 * MS address: 0x30000 size: 128 stack: 2];
  [b freeAt: b.start + 4 * MS address: 0x10000];
  [b end: b.start + 5 * MS];
  GSPTrace *t = [self traceFrom: b name: @"alloc-export" instruments: nil];
  NSError *error = nil;
  /* Total allocated bytes per stack, freed or not; root first. */
  NSString *folded = [[NSString alloc] initWithData:
    [GSPExporter exportTrace: t process: nil format: @"collapsed" table: @"allocations" error: &error]
                                           encoding: NSUTF8StringEncoding];
  XCTAssertEqualObjects(folded, @"main;-[Worker_run];-[Worker_compute] 128\nmain;-[Worker_run];helper 96\n",
                        @"%@", error);
  /* No CPU samples: an error, not an empty export. */
  error = nil;
  XCTAssertNil([GSPExporter exportTrace: t process: nil format: @"collapsed" table: nil error: &error]);
  XCTAssertTrue([[error localizedDescription] rangeOfString: @"--table allocations"].location != NSNotFound,
                @"%@", error);
  XCTAssertNil([GSPExporter exportTrace: t process: nil format: @"collapsed" table: @"leaks" error: NULL]);
  /* The streaming writer and the NSData API produce the same CSV. */
  NSData *csv = [GSPExporter exportTrace: t process: nil format: @"csv" table: @"allocations" error: NULL];
  NSString *text = [[NSString alloc] initWithData: csv encoding: NSUTF8StringEncoding];
  NSArray *rows = [[text stringByTrimmingCharactersInSet: [NSCharacterSet newlineCharacterSet]]
                    componentsSeparatedByString: @"\n"];
  XCTAssertEqual([rows count], (NSUInteger)4, @"%@", text);
  XCTAssertEqualObjects([rows objectAtIndex: 0], @"time,free_time,address,size,category,tid,responsible");
  XCTAssertTrue([[rows objectAtIndex: 1] hasPrefix: @"0.001000,0.004000,0x10000,32,"], @"%@", text);
  XCTAssertTrue([[rows objectAtIndex: 2] hasPrefix: @"0.002000,,0x20000,64,"], @"%@", text);
  XCTAssertTrue([[rows objectAtIndex: 3] hasSuffix: @",-[Worker compute]"], @"%@", text);
  /* A real file, as gstrace export --output writes (open_memstream is not
     on Windows). */
  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat: @"gsp-export-stream-%d.csv", [[NSProcessInfo processInfo] processIdentifier]]];
  FILE *f = fopen([path UTF8String], "wb");
  XCTAssertTrue(f != NULL, @"%@", path);
  if (f != NULL)
    {
      XCTAssertTrue([GSPExporter writeTrace: t process: nil format: @"csv" table: @"allocations"
                                   toStream: f error: NULL]);
      XCTAssertEqual(fclose(f), 0);
      XCTAssertEqualObjects([NSData dataWithContentsOfFile: path], csv);
      [[NSFileManager defaultManager] removeItemAtPath: path error: NULL];
    }
#if defined(__linux__)
  /* A failed write is an error naming the cause, for csv and collapsed. */
  for (NSString *format in @[@"csv", @"collapsed"])
    {
      FILE *full = fopen("/dev/full", "wb");
      XCTAssertTrue(full != NULL);
      if (full == NULL)
        continue;
      setvbuf(full, NULL, _IONBF, 0);
      error = nil;
      XCTAssertFalse([GSPExporter writeTrace: t process: nil format: format table: @"allocations"
                                    toStream: full error: &error], @"%@", format);
      XCTAssertTrue([[error localizedDescription] hasPrefix: @"write failed: "], @"%@", error);
      fclose(full);
    }
#endif
  /* --weight count and --persistent (still alive at the end). */
  NSString *(^stacks)(NSString *, BOOL) = ^NSString *(NSString *weight, BOOL persistent) {
    FILE *out = fopen([path UTF8String], "wb");
    if (out == NULL)
      return @"cannot open the temporary file";
    BOOL ok = [GSPExporter writeAllocationStacks: t process: nil weight: weight persistent: persistent
                                        toStream: out error: NULL];
    fclose(out);
    NSString *result = ok ? [NSString stringWithContentsOfFile: path encoding: NSUTF8StringEncoding error: NULL] : nil;
    [[NSFileManager defaultManager] removeItemAtPath: path error: NULL];
    return result;
  };
  XCTAssertEqualObjects(stacks(@"count", NO), @"main;-[Worker_run];-[Worker_compute] 1\nmain;-[Worker_run];helper 2\n");
  XCTAssertEqualObjects(stacks(nil, YES), @"main;-[Worker_run];-[Worker_compute] 128\nmain;-[Worker_run];helper 64\n");
  XCTAssertEqualObjects(stacks(@"count", YES), @"main;-[Worker_run];-[Worker_compute] 1\nmain;-[Worker_run];helper 1\n");
  XCTAssertEqualObjects(stacks(@"bytes", NO), folded);
  XCTAssertNil(stacks(@"live", NO));
  /* An allocations trace recorded without stacks cannot be folded. */
  TraceBuilder *bare = named_builder();
  [bare allocAt: bare.start + MS address: 0x10000 size: 32 stack: 0];
  [bare end: bare.start + 2 * MS];
  GSPTrace *nostacks = [self traceFrom: bare name: @"alloc-nostacks" instruments: nil];
  error = nil;
  XCTAssertNil([GSPExporter exportTrace: nostacks process: nil format: @"collapsed" table: @"allocations"
                                 error: &error]);
  XCTAssertTrue([[error localizedDescription] rangeOfString: @"without stacks"].location != NSNotFound,
                @"%@", error);
}

- (void) testTemplatesAndEnvironment
{
  XCTAssertEqualObjects([[GSPTemplate templateNamed: @"time-profiler"] name], @"Time Profiler");
  XCTAssertNil([GSPTemplate templateNamed: @"nope"]);
  NSDictionary *env = GSPAgentEnvironmentForInstruments(
    [[GSPTemplate templateNamed: @"Leaks"] instrumentIdentifiers], 0, 5);
  XCTAssertEqualObjects([env objectForKey: @"GSP_LEAKS"], @"1");
  XCTAssertEqualObjects([env objectForKey: @"GSP_ALLOCATIONS"], @"1");
  XCTAssertEqualObjects([env objectForKey: @"GSP_LEAK_INTERVAL"], @"5");
  XCTAssertEqualObjects([env objectForKey: @"GSP_CPU_SAMPLING"], @"0");
  env = GSPAgentEnvironmentForInstruments([NSArray arrayWithObject: GSPInstrumentZombies], 0, 0);
  XCTAssertEqualObjects([env objectForKey: @"NSZombieEnabled"], @"YES");
}

#if !defined(_WIN32)
- (void) testHelperStagingIsPrivate
{
  NSError *error = nil;
  NSString *dir = [GSPRecorder stageHelperForInstall: &error];
  XCTAssertNotNil(dir, @"%@", error);
  if (dir == nil)
    return;
  NSFileManager *fm = [NSFileManager defaultManager];
  NSDictionary *a = [fm attributesOfItemAtPath: dir error: NULL];
  XCTAssertEqual([a filePosixPermissions] & 077, (NSUInteger)0);
  NSDictionary *h = [fm attributesOfItemAtPath:
    [dir stringByAppendingPathComponent: @"gstrace-helper"] error: NULL];
  XCTAssertEqual([h filePosixPermissions], (NSUInteger)0755);
  XCTAssertTrue([fm fileExistsAtPath:
    [dir stringByAppendingPathComponent: @"org.gnustep.performancedashboard.policy"]]);
  /* two stagings never share a directory */
  NSString *again = [GSPRecorder stageHelperForInstall: NULL];
  XCTAssertFalse([again isEqual: dir]);
  [fm removeItemAtPath: dir error: NULL];
  [fm removeItemAtPath: again error: NULL];
}
#endif

- (void) testPackagedRecorderRestoresCallerConfig
{
  NSMutableDictionary *in = [NSMutableDictionary dictionaryWithObjectsAndKeys:
    @"/tmp/image", @"APPDIR",
    @"/tmp/image/usr/runtime/etc/GNUstep/GNUstep.conf", @"GNUSTEP_CONFIG_FILE",
    @"1", @"PD_TARGET_GNUSTEP_CONFIG_FILE_SET",
    @"/tmp/private caller/GNUstep.conf", @"PD_TARGET_GNUSTEP_CONFIG_FILE", nil];
  NSDictionary *out = [GSPRecorder targetEnvironmentFrom: in additions: [NSDictionary dictionary]];
  XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"],
    @"/tmp/private caller/GNUstep.conf");
  XCTAssertNil([out objectForKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE"]);
  XCTAssertNil([out objectForKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE_SET"]);
  [in setObject: @"" forKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE"];
  out = [GSPRecorder targetEnvironmentFrom: in additions: [NSDictionary dictionary]];
  XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"");
  [in setObject: @"0" forKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE_SET"];
  [in removeObjectForKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE"];
  out = [GSPRecorder targetEnvironmentFrom: in additions: [NSDictionary dictionary]];
  XCTAssertNil([out objectForKey: @"GNUSTEP_CONFIG_FILE"]);
  out = [GSPRecorder targetEnvironmentFrom: in additions:
    [NSDictionary dictionaryWithObject: @"/tmp/explicit.conf" forKey: @"GNUSTEP_CONFIG_FILE"]];
  XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"/tmp/explicit.conf");
}

- (void) testDefaultTracePathsAtSameInstantAreDistinct
{
  NSDate *date = [NSDate dateWithTimeIntervalSince1970: 1700000000];
  NSString *first = [GSPRecorder defaultTracePathForExecutable: @"/tmp/target"
                                                   template: @"Time Profiler" date: date];
  NSString *second = [GSPRecorder defaultTracePathForExecutable: @"/tmp/target"
                                                    template: @"Time Profiler" date: date];
  XCTAssertNotEqualObjects(first, second);
  XCTAssertEqualObjects([first stringByDeletingLastPathComponent],
    [[NSFileManager defaultManager] currentDirectoryPath]);
  for (NSString *path in @[first, second])
    {
      XCTAssertTrue([[path lastPathComponent] hasPrefix: @"target Time Profiler "]);
      XCTAssertEqualObjects([path pathExtension], @"gstrace");
      XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath: path]);
    }
}

#if defined(__linux__)
#if defined(__linux__)
- (void) testCLILaunchDefaultsToDirectWaitStatus
{
  GSPRecordingOptions *options = [GSPRecordingOptions new];
  XCTAssertFalse(options.useTaskLauncher);
  options.outputPath = [[NSTemporaryDirectory() stringByAppendingPathComponent:
    [[NSProcessInfo processInfo] globallyUniqueString]] stringByAppendingPathExtension: @"gstrace"];
  [_bundles addObject: options.outputPath];
  GSPRecorder *recorder = [[GSPRecorder alloc] initWithOptions: options];
  XCTAssertTrue([recorder prepareBundle: NULL]);
  [recorder writeInfo: YES];
  NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
    [options.outputPath stringByAppendingPathComponent: @"Info.plist"]];
  /* Kernel core flag is retained verbatim by the direct wait-status API and
     metadata; unlike NSTask's normalized result it is not synthesized. */
  int coreStatus = SIGSEGV | 0x80;
  [recorder setValue: @(coreStatus) forKey: @"exitStatus"];
  [recorder writeInfo: YES];
  info = [NSDictionary dictionaryWithContentsOfFile:
    [options.outputPath stringByAppendingPathComponent: @"Info.plist"]];
  XCTAssertEqual(recorder.exitStatus, coreStatus);
  XCTAssertTrue(WCOREDUMP(recorder.exitStatus));
  XCTAssertEqualObjects([info objectForKey: @"ExitStatus"], @(coreStatus));
  XCTAssertEqualObjects([info objectForKey: @"ExitStatusSource"], @"waitpid");
  XCTAssertEqualObjects([info objectForKey: @"ExitStatusCoreDumpKnown"], @YES);
  XCTAssertNil([info objectForKey: @"TargetSession"]);
  options.useTaskLauncher = YES;
  [recorder writeInfo: YES];
  info = [NSDictionary dictionaryWithContentsOfFile:
    [options.outputPath stringByAppendingPathComponent: @"Info.plist"]];
  XCTAssertEqualObjects([info objectForKey: @"ExitStatusSource"], @"NSTask");
  XCTAssertEqualObjects([info objectForKey: @"ExitStatusCoreDumpKnown"], @NO);
  XCTAssertEqualObjects([info objectForKey: @"TargetSession"], @"independent");
}

/* The child waits for a parent-owned pipe barrier. Drain an unrelated task
   first, then let Foundation collect our registered child before polling it. */
- (void) testTaskRecorderMakesBareTargetAbsoluteBeforeLaunch
{
  GSPRecordingOptions *options = [GSPRecordingOptions new];
  options.useTaskLauncher = YES;
  options.executablePath = @"pd-bare-target";
  options.workingDirectory = @"/bin";
  options.outputPath = [[NSTemporaryDirectory() stringByAppendingPathComponent:
    [[NSProcessInfo processInfo] globallyUniqueString]] stringByAppendingPathExtension: @"gstrace"];
  [_bundles addObject: options.outputPath];
  GSPRecorder *recorder = [[GSPRecorder alloc] initWithOptions: options];
  XCTAssertTrue([recorder prepareBundle: NULL]);
  XCTAssertEqualObjects(options.executablePath,
    [[[NSFileManager defaultManager] currentDirectoryPath]
      stringByAppendingPathComponent: @"pd-bare-target"]);
  XCTAssertTrue([options.executablePath isAbsolutePath]);
  XCTAssertEqualObjects(options.workingDirectory, @"/bin");
}

- (void) testRegisteredChildKeepsStatusAfterRunLoopReaps
{
  NSString *helper = [[GSPRecorder agentLibraryPath] stringByDeletingLastPathComponent];
  helper = [helper stringByAppendingPathComponent: @"gsp-launch"];
  int input[2], writer[2];
  XCTAssertEqual(pipe(input), 0);
  fcntl(input[0], F_SETFD, FD_CLOEXEC);
  fcntl(input[1], F_SETFD, FD_CLOEXEC);
  XCTAssertEqual(socketpair(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0, writer), 0);
  int null = open("/dev/null", O_RDWR | O_CLOEXEC);
  int fds[4] = {input[0], null, null, writer[1]};
  GSPChildTask *child = [GSPChildTask new];
  NSError *error = nil;
  BOOL launched = [child launchHelper: helper executable: @"/bin/sh"
    arguments: @[@"-c", @"read answer; exit 3"] environment: @{} workingDirectory: nil
    descriptors: fds error: &error];
  close(input[0]); close(writer[1]); close(null);
  XCTAssertTrue(launched, @"%@", error);
  if (launched)
    {
      NSTask *unrelated = [NSTask new];
      [unrelated setLaunchPath: @"/bin/true"];
      [unrelated launch];
      [unrelated waitUntilExit];
      XCTAssertEqual([unrelated terminationStatus], 0);
      XCTAssertEqual(write(input[1], "release\n", 8), 8);
      NSString *proc = [NSString stringWithFormat: @"/proc/%d", child.pid];
      NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: 3];
      while ([[NSFileManager defaultManager] fileExistsAtPath: proc]
             && [deadline timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode
          beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.01]];
      XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath: proc],
                     @"Foundation must collect the child before the adapter reads it");
      int status = -1;
      BOOL collected = [child pollStatus: &status];
      XCTAssertTrue(collected);
      XCTAssertEqual(status, 3 << 8);
      int unused;
      errno = 0;
      XCTAssertEqual(waitpid(child.pid, &unused, WNOHANG), -1);
      XCTAssertEqual(errno, ECHILD);
      if (!collected) kill(child.pid, SIGKILL);
    }
  close(input[1]); close(writer[0]);
}

/* Exercise the actual recorder/agent transport, not just normalized NSTask
   status. This is headless; AppKit/package qualification is a separate gate. */
- (void) testTaskRecorderReceivesAgentCompletionWithActiveNSTask
{
  GSPRecordingOptions *options = [GSPRecordingOptions new];
  options.executablePath = @"/bin/sleep";
  options.arguments = @[@"0.15"];
  options.instrumentIdentifiers = @[@"time-profiler"];
  options.captureOutput = YES;
  options.useTaskLauncher = YES;
  options.automaticMinimumFreeSpace = NO;
  options.outputPath = [[NSTemporaryDirectory() stringByAppendingPathComponent:
    [[NSProcessInfo processInfo] globallyUniqueString]] stringByAppendingPathExtension: @"gstrace"];
  [_bundles addObject: options.outputPath];
  GSPRecorder *recorder = [[GSPRecorder alloc] initWithOptions: options];
  NSError *error = nil;
  BOOL launched = [recorder start: &error];
  XCTAssertTrue(launched, @"%@", error);
  if (!launched) return;
  NSTask *unrelated = [NSTask new];
  [unrelated setLaunchPath: @"/bin/true"];
  [unrelated launch];
  [unrelated waitUntilExit];
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: 5];
  while (recorder.isRecording && [deadline timeIntervalSinceNow] > 0)
    [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode
      beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.01]];
  if (recorder.isRecording)
    {
      kill(recorder.pid, SIGKILL);
      [recorder waitUntilFinished];
    }
  XCTAssertFalse(recorder.isRecording);
  XCTAssertEqual(recorder.exitStatus, 0);
  XCTAssertNil(recorder.recordingError);
  NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
    [options.outputPath stringByAppendingPathComponent: @"Info.plist"]];
  XCTAssertEqualObjects([info objectForKey: @"CaptureStatus"], @"complete");
  XCTAssertEqualObjects([info objectForKey: @"ExitStatusSource"], @"NSTask");
  XCTAssertNil([info objectForKey: @"WaitPIDErrno"]);
}

- (void) testRecordingRemainsActiveUntilFinalMetadataIsPublished
{
  GSPRecordingOptions *options = [GSPRecordingOptions new];
  options.executablePath = @"/bin/sleep";
  options.arguments = @[@"0.01"];
  options.instrumentIdentifiers = @[@"time-profiler"];
  options.captureOutput = YES;
  options.automaticMinimumFreeSpace = NO;
  options.outputPath = [[NSTemporaryDirectory() stringByAppendingPathComponent:
    [[NSProcessInfo processInfo] globallyUniqueString]] stringByAppendingPathExtension: @"gstrace"];
  [_bundles addObject: options.outputPath];
  FinalMetadataGateRecorder *recorder = [[FinalMetadataGateRecorder alloc] initWithOptions: options];
  recorder.metadataGate = [NSCondition new];
  NSError *error = nil;
  BOOL launched = [recorder start: &error];
  XCTAssertTrue(launched, @"%@", error);
  if (!launched) return;
  [recorder.metadataGate lock];
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: 5];
  while (!recorder.enteredFinalWrite && [recorder.metadataGate waitUntilDate: deadline]) {}
  BOOL entered = recorder.enteredFinalWrite;
  BOOL activeDuringWrite = recorder.isRecording;
  recorder.releaseFinalWrite = YES;
  [recorder.metadataGate broadcast];
  [recorder.metadataGate unlock];
  [recorder waitUntilFinished];
  XCTAssertTrue(entered, @"final metadata writer must reach the controlled gate");
  XCTAssertTrue(activeDuringWrite, @"recording must remain true until final Info.plist is written");
  XCTAssertFalse(recorder.isRecording);
  NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
    [options.outputPath stringByAppendingPathComponent: @"Info.plist"]];
  XCTAssertEqualObjects([info objectForKey: @"CaptureStatus"], @"complete");
  XCTAssertEqualObjects([info objectForKey: @"ExitStatusSource"], @"waitpid");
}

- (void) testChildExecFailureIsNotTargetExit125
{
  NSString *helper = [[[GSPRecorder agentLibraryPath] stringByDeletingLastPathComponent]
    stringByAppendingPathComponent: @"gsp-launch"];
  int writer[2];
  XCTAssertEqual(socketpair(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0, writer), 0);
  int null = open("/dev/null", O_RDWR | O_CLOEXEC);
  int fds[4] = {null, null, null, writer[1]};
  NSError *error = nil;
  GSPChildTask *missingHelper = [GSPChildTask new];
  XCTAssertFalse([missingHelper launchHelper: @"/no/such/pd-helper" executable: @"/bin/true"
    arguments: @[] environment: @{} workingDirectory: nil descriptors: fds error: &error]);
  XCTAssertNotNil(error);
  GSPChildTask *bare = [GSPChildTask new];
  XCTAssertFalse([bare launchHelper: helper executable: @"true" arguments: @[]
    environment: @{ @"PATH": @"/bin" } workingDirectory: @"/bin" descriptors: fds error: &error]);
  XCTAssertEqual([error code], EINVAL);
  GSPChildTask *bad = [GSPChildTask new];
  XCTAssertFalse([bad launchHelper: helper executable: @"/no/such/pd-target"
    arguments: @[] environment: @{} workingDirectory: nil descriptors: fds error: &error]);
  XCTAssertEqual([error code], ENOENT);
  GSPChildTask *good = [GSPChildTask new];
  XCTAssertTrue(([good launchHelper: helper executable: @"/bin/sh"
    arguments: @[@"-c", @"exit 125"] environment: @{} workingDirectory: nil
    descriptors: fds error: &error]));
  int status = -1;
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: 3];
  while (![good pollStatus: &status] && [deadline timeIntervalSinceNow] > 0)
    [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode
      beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.01]];
  XCTAssertEqual(status, 125 << 8);
  close(null); close(writer[0]); close(writer[1]);
}
#endif

- (void) testWaitFailureKeepsErrnoAndUnavailableStatus
{
  for (NSNumber *code in @[@ECHILD, @EINVAL])
    {
      GSPRecordingOptions *options = [GSPRecordingOptions new];
      options.executablePath = @"/bin/true";
      options.outputPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat: @"pd-wait-error-%@.gstrace", [[NSUUID UUID] UUIDString]]];
      [_bundles addObject: options.outputPath];
      GSPRecorder *recorder = [[GSPRecorder alloc] initWithOptions: options];
      XCTAssertTrue([recorder prepareBundle: NULL]);
      [recorder recordWaitFailure: [code intValue]];
      errno = EIO; /* Metadata must use the saved error, not a later errno. */
      [recorder writeInfo: YES];
      NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
        [recorder.tracePath stringByAppendingPathComponent: @"Info.plist"]];
      XCTAssertEqualObjects([info objectForKey: @"WaitPIDErrno"], code);
      XCTAssertEqualObjects([info objectForKey: @"WaitPIDErrorName"],
        [code intValue] == ECHILD ? @"ECHILD" : @"EINVAL");
      XCTAssertTrue([[info objectForKey: @"WaitPIDError"] length] > 0);
      XCTAssertEqual([[info objectForKey: @"ExitStatus"] intValue], -1);
      XCTAssertEqualObjects([info objectForKey: @"StopReason"], @"unknown");
      XCTAssertEqual(recorder.exitStatus, -1);
    }
}

- (void) testUnavailableExitStatusDeliversTraceBeforeNonfatalNotice
{
  GSPRecordingOptions *options = [GSPRecordingOptions new];
  options.executablePath = @"/bin/true";
  options.outputPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat: @"pd-exit-warning-%@.gstrace", [[NSUUID UUID] UUIDString]]];
  [_bundles addObject: options.outputPath];
  GSPRecorder *recorder = [[GSPRecorder alloc] initWithOptions: options];
  XCTAssertTrue([recorder prepareBundle: NULL]);
  TraceBuilder *builder = named_builder();
  [builder end: builder.start + MS];
  NSString *source = [builder writeBundleNamed: @"exit-warning-stream" instruments: nil];
  [_bundles addObject: source];
  NSFileManager *fm = [NSFileManager defaultManager];
  XCTAssertTrue([fm copyItemAtPath: [source stringByAppendingPathComponent: @"events-4242.bin"]
                          toPath: [recorder.tracePath stringByAppendingPathComponent: @"events-4242.bin"] error: NULL]);
  RecorderCompletionObserver *observer = [RecorderCompletionObserver new];
  recorder.delegate = observer;
  [recorder recordWaitFailure: ECHILD];
  [recorder writeInfo: YES];
  [recorder notifyFinished];
  XCTAssertEqual(observer.completions, (NSUInteger)1);
  XCTAssertNil(observer.error);
  XCTAssertNotNil(observer.trace);
  XCTAssertTrue(observer.traceLoadedBeforeNotice);
  XCTAssertEqualObjects(observer.notice, @"The target's exit status couldn't be read.");
  XCTAssertEqual(recorder.exitStatus, -1);
}

- (void) testUnavailableExitStatusUsesPersistedNonmodalSummary
{
  NSString *summary = @"Warning: incomplete recording · not saved";
  XCTAssertEqualObjects(PDRecordingStatusSummary(nil, summary), summary);
  XCTAssertEqualObjects(PDRecordingStatusSummary(@{}, summary), summary);
  XCTAssertEqualObjects(PDRecordingStatusSummary(@{@"ExitStatus": @"unknown"}, summary), summary);
  for (NSNumber *status in @[@0, @15, @768, @9])
    XCTAssertEqualObjects(PDRecordingStatusSummary(@{@"ExitStatus": status}, summary), summary);

  NSDictionary *info = @{@"ExitStatus": @-1, @"WaitPIDErrno": @ECHILD,
                         @"CaptureStatus": @"complete"};
  NSString *notice = PDRecordingStatusSummary(info, summary);
  XCTAssertTrue([notice hasPrefix: @"Exit status unavailable · "]);
  XCTAssertTrue([notice hasSuffix: summary]); /* Preserve other diagnostics. */
  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat: @"pd-status-%@.plist", [[NSUUID UUID] UUIDString]]];
  @try
    {
      XCTAssertTrue([info writeToFile: path atomically: YES]);
      NSDictionary *reopened = [NSDictionary dictionaryWithContentsOfFile: path];
      XCTAssertEqualObjects(PDRecordingStatusSummary(reopened, summary), notice);
      XCTAssertEqualObjects([reopened objectForKey: @"WaitPIDErrno"], @ECHILD);
      XCTAssertEqualObjects([reopened objectForKey: @"CaptureStatus"], @"complete");
    }
  @finally
    {
      [[NSFileManager defaultManager] removeItemAtPath: path error: NULL];
    }
}

- (void) testExitStatusSummaryDistinguishesAttachWindowsAndLegacyLinux
{
  NSString *summary = @"Recorded trace";
  NSDictionary *attached = @{@"ExitStatus": @-1, @"Attached": @YES,
                            @"Host": @"fixture Linux 6.12 x86_64"};
  XCTAssertEqualObjects(PDRecordingStatusSummary(attached, summary), summary);
  /* Signed representation of Windows access-violation NTSTATUS 0xC0000005. */
  XCTAssertEqualObjects(PDRecordingStatusSummary(
    @{@"ExitStatus": @(-1073741819), @"Attached": @NO}, summary), summary);
  XCTAssertEqualObjects(PDRecordingStatusSummary(
    @{@"ExitStatus": @-1, @"Attached": @NO, @"Host": @"fixture Windows x86_64"},
    summary), summary);
  XCTAssertEqualObjects(PDRecordingStatusSummary(
    @{@"ExitStatus": @-1, @"Attached": @NO}, summary), summary);
  XCTAssertEqualObjects(PDRecordingStatusSummary(
    @{@"ExitStatus": @0, @"WaitPIDErrno": @ECHILD}, summary),
    @"Exit status unavailable · Recorded trace");
  XCTAssertEqualObjects(PDRecordingStatusSummary(
    @{@"ExitStatus": @-1, @"Attached": @NO,
      @"Host": @"fixture Linux 6.12 x86_64"}, summary),
    @"Exit status unavailable · Recorded trace");
}
#endif

- (void) testExistingExplicitRecordingPathIsPreserved
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat: @"pd-explicit-%@.gstrace", [[NSUUID UUID] UUIDString]]];
  XCTAssertTrue([fm createDirectoryAtPath: path withIntermediateDirectories: NO
                              attributes: nil error: NULL]);
  NSString *sentinel = [path stringByAppendingPathComponent: @"preserve.txt"];
  @try
    {
      XCTAssertTrue([@"preserve" writeToFile: sentinel atomically: YES
                                   encoding: NSUTF8StringEncoding error: NULL]);
      GSPRecordingOptions *options = [GSPRecordingOptions new];
      options.executablePath = @"/bin/true";
      options.outputPath = path;
      GSPRecorder *recorder = [[GSPRecorder alloc] initWithOptions: options];
      NSError *error = nil;
      XCTAssertFalse([recorder prepareBundle: &error]);
      XCTAssertNotNil(error);
      XCTAssertTrue([[error localizedDescription] rangeOfString: @"already exists"].location != NSNotFound);
      XCTAssertEqualObjects([NSString stringWithContentsOfFile: sentinel
        encoding: NSUTF8StringEncoding error: NULL], @"preserve");
      XCTAssertEqualObjects(recorder.tracePath, path);
    }
  @finally
    {
      [fm removeItemAtPath: path error: NULL];
    }
}

- (void) testPackagerHostConfigPrecedesWrapperFallback
{
  NSMutableDictionary *in = [NSMutableDictionary dictionaryWithObjectsAndKeys:
    @"/tmp/image", @"APPDIR",
    @"/tmp/image/runtime.conf", @"GNUSTEP_CONFIG_FILE",
    @"1", @"PD_TARGET_GNUSTEP_CONFIG_FILE_SET",
    @"/tmp/wrapper.conf", @"PD_TARGET_GNUSTEP_CONFIG_FILE",
    @"PATH GNUSTEP_CONFIG_FILE", @"GP_HOST_VARS",
    @"", @"GP_HOST_UNSET",
    @"/tmp/first-caller.conf", @"GP_HOST_GNUSTEP_CONFIG_FILE",
    @"/tmp/caller", @"GP_HOST_PWD", nil];
  NSDictionary *empty = [NSDictionary dictionary];
  NSDictionary *out = [GSPRecorder targetEnvironmentFrom: in additions: empty];
  XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"/tmp/first-caller.conf");
  for (NSString *key in out)
    XCTAssertFalse([key hasPrefix: @"GP_HOST_"]);
  XCTAssertNil([out objectForKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE"]);
  [in setObject: @"GNUSTEP_CONFIG_FILE" forKey: @"GP_HOST_UNSET"];
  [in setObject: @"" forKey: @"GP_HOST_GNUSTEP_CONFIG_FILE"];
  out = [GSPRecorder targetEnvironmentFrom: in additions: empty];
  XCTAssertNil([out objectForKey: @"GNUSTEP_CONFIG_FILE"]);
  [in setObject: @"" forKey: @"GP_HOST_UNSET"];
  out = [GSPRecorder targetEnvironmentFrom: in additions: empty];
  XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"");
  out = [GSPRecorder targetEnvironmentFrom: in additions:
    [NSDictionary dictionaryWithObject: @"/tmp/explicit.conf" forKey: @"GNUSTEP_CONFIG_FILE"]];
  XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"/tmp/explicit.conf");
  [in removeObjectForKey: @"GP_HOST_VARS"];
  out = [GSPRecorder targetEnvironmentFrom: in additions: empty];
  XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"/tmp/wrapper.conf");
}

- (void) testAppRunRestoresMountedAndDirectCallerEnvironment
{
  for (NSNumber *mounted in [NSArray arrayWithObjects: @NO, @YES, nil])
    {
      NSMutableDictionary *in = [NSMutableDictionary dictionaryWithObjectsAndKeys:
        @"PATH\tLD_LIBRARY_PATH GNUSTEP_CONFIG_FILE FONTCONFIG_FILE GSTheme\n", @"GP_HOST_VARS",
        @"  FONTCONFIG_FILE\tGSTheme\n", @"GP_HOST_UNSET",
        @"/usr/local/bin:/usr/bin", @"GP_HOST_PATH",
        @"/caller/lib", @"GP_HOST_LD_LIBRARY_PATH",
        @"/caller/GNUstep.conf", @"GP_HOST_GNUSTEP_CONFIG_FILE",
        @"stale font value", @"GP_HOST_FONTCONFIG_FILE",
        @"", @"GP_HOST_GSTheme",
        @"/caller", @"GP_HOST_PWD",
        @"/image/bin:/usr/bin", @"PATH",
        @"/image/lib", @"LD_LIBRARY_PATH",
        @"/image/runtime.conf", @"GNUSTEP_CONFIG_FILE",
        @"/image/fonts.conf", @"FONTCONFIG_FILE",
        @"Adwaita", @"GSTheme",
        @"1", @"PD_TARGET_GNUSTEP_CONFIG_FILE_SET",
        @"/wrapper.conf", @"PD_TARGET_GNUSTEP_CONFIG_FILE",
        @"/image.AppImage", @"APPIMAGE", @"/image.AppImage", @"ARGV0",
        @"/old", @"OWD", @":4", @"DISPLAY", nil];
      if ([mounted boolValue])
        [in setObject: @"/image" forKey: @"APPDIR"];
      NSDictionary *out = [GSPRecorder targetEnvironmentFrom: in additions: @{}];
      XCTAssertEqualObjects([out objectForKey: @"PATH"], @"/usr/local/bin:/usr/bin");
      XCTAssertEqualObjects([out objectForKey: @"LD_LIBRARY_PATH"], @"/caller/lib");
      XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"/caller/GNUstep.conf");
      XCTAssertEqualObjects([out objectForKey: @"DISPLAY"], @":4");
      XCTAssertNil([out objectForKey: @"FONTCONFIG_FILE"]);
      XCTAssertNil([out objectForKey: @"GSTheme"]);
      for (NSString *key in out)
        {
          XCTAssertFalse([key hasPrefix: @"GP_HOST_"]);
          XCTAssertFalse([key hasPrefix: @"PD_TARGET_"]);
        }
      for (NSString *key in @[@"APPDIR", @"APPIMAGE", @"ARGV0", @"OWD"])
        XCTAssertNil([out objectForKey: key]);
      [in setObject: @"" forKey: @"GP_HOST_GNUSTEP_CONFIG_FILE"];
      out = [GSPRecorder targetEnvironmentFrom: in additions: @{}];
      XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"");
      [in setObject: @"GNUSTEP_CONFIG_FILE" forKey: @"GP_HOST_UNSET"];
      out = [GSPRecorder targetEnvironmentFrom: in additions: @{}];
      XCTAssertNil([out objectForKey: @"GNUSTEP_CONFIG_FILE"]);
      out = [GSPRecorder targetEnvironmentFrom: in additions:
        @{@"GNUSTEP_CONFIG_FILE": @"/explicit.conf"}];
      XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"/explicit.conf");
      [in setObject: @"" forKey: @"GP_HOST_UNSET"];
      [in removeObjectForKey: @"GP_HOST_GNUSTEP_CONFIG_FILE"];
      out = [GSPRecorder targetEnvironmentFrom: in additions: @{}];
      XCTAssertNil([out objectForKey: @"GNUSTEP_CONFIG_FILE"]);
    }
}

- (void) testDirectAppRunLeavesNoBundledEnvironmentPaths
{
  NSDictionary *in = @{
    @"GP_HOST_VARS": @"PATH LD_LIBRARY_PATH GNUSTEP_CONFIG_FILE FONTCONFIG_FILE FONTCONFIG_PATH GNUSTEP_PATHPREFIX_LIST GSTheme",
    @"GP_HOST_UNSET": @"FONTCONFIG_FILE FONTCONFIG_PATH GNUSTEP_PATHPREFIX_LIST GSTheme",
    @"GP_HOST_PATH": @"/usr/local/bin:/usr/bin",
    @"GP_HOST_LD_LIBRARY_PATH": @"",
    @"GP_HOST_GNUSTEP_CONFIG_FILE": @"/caller.conf",
    @"GP_HOST_PWD": @"/caller",
    @"PATH": @"/image/gp-bin:/image/usr/runtime/bin:/usr/bin",
    @"LD_LIBRARY_PATH": @"/image/usr/runtime/lib",
    @"GNUSTEP_CONFIG_FILE": @"/image/usr/runtime/etc/GNUstep/GNUstep.conf",
    @"FONTCONFIG_FILE": @"/image/usr/runtime/etc/fonts/fonts.conf",
    @"FONTCONFIG_PATH": @"/image/usr/runtime/etc/fonts",
    @"GNUSTEP_PATHPREFIX_LIST": @"/image/usr/runtime",
    @"GSTheme": @"Adwaita",
    @"DISPLAY": @":4"
  };
  NSDictionary *out = [GSPRecorder targetEnvironmentFrom: in additions: @{}];
  XCTAssertEqualObjects([out objectForKey: @"PATH"], @"/usr/local/bin:/usr/bin");
  XCTAssertEqualObjects([out objectForKey: @"LD_LIBRARY_PATH"], @"");
  XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"/caller.conf");
  XCTAssertNil([out objectForKey: @"GNUSTEP_PATHPREFIX_LIST"]);
  XCTAssertNil([out objectForKey: @"FONTCONFIG_FILE"]);
  XCTAssertNil([out objectForKey: @"FONTCONFIG_PATH"]);
  XCTAssertNil([out objectForKey: @"GSTheme"]);
  XCTAssertEqualObjects([out objectForKey: @"DISPLAY"], @":4");
  for (NSString *key in out)
    {
      XCTAssertFalse([key hasPrefix: @"GP_HOST_"]);
      for (NSString *part in [[out objectForKey: key] componentsSeparatedByString: @":"])
        XCTAssertFalse([part isEqual: @"/image"] || [part hasPrefix: @"/image/"]);
    }
}

- (void) testNativeRecorderEnvironmentAndWrapperFallback
{
  NSMutableDictionary *in = [NSMutableDictionary dictionaryWithObjectsAndKeys:
    @"/native.conf", @"GNUSTEP_CONFIG_FILE", @"/native/bin:/usr/bin", @"PATH",
    @"/native/lib", @"LD_LIBRARY_PATH", @"native", @"OTHER", nil];
  NSDictionary *out = [GSPRecorder targetEnvironmentFrom: in additions: @{}];
  XCTAssertEqualObjects(out, in);
  [in setObject: @"1" forKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE_SET"];
  [in setObject: @"/wrapper.conf" forKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE"];
  out = [GSPRecorder targetEnvironmentFrom: in additions: @{}];
  XCTAssertEqualObjects([out objectForKey: @"GNUSTEP_CONFIG_FILE"], @"/wrapper.conf");
  XCTAssertNil([out objectForKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE_SET"]);
  XCTAssertNil([out objectForKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE"]);
  [in setObject: @"0" forKey: @"PD_TARGET_GNUSTEP_CONFIG_FILE_SET"];
  out = [GSPRecorder targetEnvironmentFrom: in additions: @{}];
  XCTAssertNil([out objectForKey: @"GNUSTEP_CONFIG_FILE"]);
}

- (void) testAppImageEnvironmentIsScrubbed
{
  NSDictionary *in = [NSDictionary dictionaryWithObjectsAndKeys:
    @"/tmp/.mount_X", @"APPDIR", @"/tmp/x.AppImage", @"APPIMAGE",
    @"/tmp/.mount_X/usr/lib:/usr/local/lib", @"LD_LIBRARY_PATH",
    @"/tmp/.mount_X/GNUstep", @"GNUSTEP_SYSTEM_ROOT",
    @"/usr/bin:/tmp/.mount_X/usr/bin", @"PATH",
    @":4", @"DISPLAY", @"https://example.invalid/feed", @"TEST_URL",
    @":/tmp/.mount_X/lib:/usr/lib:", @"TEST_PATH",
    @"stale", @"GSP_OUTPUT", @"kept", @"HOME", nil];
  NSDictionary *out = [GSPRecorder targetEnvironmentFrom: in
    additions: [NSDictionary dictionaryWithObject: @"/t.gstrace" forKey: @"GSP_OUTPUT"]];
  XCTAssertEqualObjects([out objectForKey: @"LD_LIBRARY_PATH"], @"/usr/local/lib");
  XCTAssertEqualObjects([out objectForKey: @"PATH"], @"/usr/bin");
  XCTAssertEqualObjects([out objectForKey: @"DISPLAY"], @":4");
  XCTAssertEqualObjects([out objectForKey: @"TEST_URL"], @"https://example.invalid/feed");
  XCTAssertEqualObjects([out objectForKey: @"TEST_PATH"], @":/usr/lib:");
  XCTAssertNil([out objectForKey: @"GNUSTEP_SYSTEM_ROOT"]);
  XCTAssertNil([out objectForKey: @"APPDIR"]);
  XCTAssertNil([out objectForKey: @"APPIMAGE"]);
  XCTAssertEqualObjects([out objectForKey: @"GSP_OUTPUT"], @"/t.gstrace");
  XCTAssertEqualObjects([out objectForKey: @"HOME"], @"kept");
}

/* AArch64 samples whose frame 1 came from LR (GSP_FRAMES_LR_CALLER) drop it
   only when it symbolizes to frame 0's own function (a stale LR); the raw
   stack stays in the table and the sample keeps its flag. */
static TraceBuilder *
leaf_caller_builder(int pid)
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: pid];
  [b leafCallerStream];
  [b image: "/synthetic/app" base: 0 start: 0x800 end: 0x8000];
  [b name: A_MAIN as: @"main"];
  [b name: A_RUN as: @"-[Worker run]"];
  [b name: A_COMPUTE as: @"-[Worker compute]"];
  [b name: A_HELPER as: @"helper"];
  [b thread: (uint32_t)pid name: "main" main: YES at: b.start];
  return b;
}

/* st_value of a local function in an ELF file's .symtab, or 0. */
static uint64_t
elf_symbol_value(NSString *path, const char *want)
{
  NSData *d = [NSData dataWithContentsOfFile: path];
  const unsigned char *bytes = [d bytes];
  NSUInteger size = [d length];
  if (size < sizeof(Elf64_Ehdr) || memcmp(bytes, ELFMAG, SELFMAG) != 0)
    return 0;
  const Elf64_Ehdr *eh = (const Elf64_Ehdr *)bytes;
  if (eh->e_shoff + (uint64_t)eh->e_shnum * sizeof(Elf64_Shdr) > size)
    return 0;
  const Elf64_Shdr *sh = (const Elf64_Shdr *)(bytes + eh->e_shoff);
  for (unsigned i = 0; i < eh->e_shnum; i++)
    {
      if (sh[i].sh_type != SHT_SYMTAB || sh[i].sh_link >= eh->e_shnum)
        continue;
      const Elf64_Shdr *str = &sh[sh[i].sh_link];
      if (sh[i].sh_offset + sh[i].sh_size > size || str->sh_offset + str->sh_size > size)
        return 0;
      const Elf64_Sym *sym = (const Elf64_Sym *)(bytes + sh[i].sh_offset);
      for (uint64_t k = 0; k < sh[i].sh_size / sizeof(Elf64_Sym); k++)
        if (sym[k].st_name < str->sh_size && sym[k].st_value
            && strcmp((const char *)bytes + str->sh_offset + sym[k].st_name, want) == 0)
          return sym[k].st_value;
    }
  return 0;
}

/* A sample taken while the agent's own libunwind call runs: the agent puts
   an address inside gsp_unwind_here at frame 1 (libunwind has no frame
   records, so nothing else of the agent appears).  It is the agent's own
   work, so from v0.1.19 readers show it as recording overhead (before, they
   charged the allocating function), and a libunwind leaf without it must
   stay as it was.  Uses the real agent library and the address the agent
   stores (function + 1), so the caller lookup at address - 1 is proved to
   land on an agent symbol.  */
- (void) testAgentUnwindWorkFrameFoldsLibunwindIntoRecordingOverhead
{
#if defined(__linux__)
  NSString *agent = [GSPRecorder agentLibraryPath];
  uint64_t here = elf_symbol_value(agent, "gsp_unwind_here");
  XCTAssertNotEqual(here, (uint64_t)0, @"no gsp_unwind_here symbol in %@", agent);
  if (here == 0)
    return;
  const uint64_t agentBase = 0x7f0000000000ULL, unwind = 0x9000000;
  TraceBuilder *b = named_builder();
  [b image: "/missing/libunwind.so.8" base: unwind start: unwind end: unwind + 0x10000];
  [b image: [agent fileSystemRepresentation] base: agentBase start: agentBase
       end: agentBase + 0x1000000];
  const uint64_t marked[] = { unwind + 0x40, agentBase + here + 1,
                              A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  const uint64_t plain[] = { unwind + 0x40, A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  [b sampleAt: b.start + MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 frames: marked count: 5];
  [b sampleAt: b.start + 2 * MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 frames: plain count: 4];
  [b end: b.start + 3 * MS];
  GSPTrace *t = [self traceFrom: b name: @"agent-unwind-frame" instruments: nil];
  GSPProcess *p = t.targetProcess;
  GSPSymbolicator *sym = p.symbolicator;
  XCTAssertEqual(p.sampleCount, (NSUInteger)2);

  GSPSymbol *work = [sym symbolForFrame: agentBase + here + 1 index: 1];
  XCTAssertEqualObjects(work.name, @"gsp_unwind_here");
  XCTAssertTrue([work.imageName hasPrefix: @"libgsperf-agent"], @"%@", work.imageName);

  XCTAssertNil([sym symbolsForStack: p.samples[0].stack], @"agent work must be recording overhead");

  NSArray *kept = [sym symbolsForStack: p.samples[1].stack];
  XCTAssertEqual([kept count], (NSUInteger)4, @"%@", kept);
  XCTAssertEqualObjects([[kept firstObject] imageName], @"libunwind.so.8");
  XCTAssertEqualObjects([[kept objectAtIndex: 1] name], @"helper");
#endif
}

/* v0.1.19: a sample inside an interposer's real call has the gsp_real_call
   marker at frame 1 and the interposer's caller at frame 2; readers keep the
   frames above the marker (libc's malloc or write) and charge the caller.
   Any other run of agent frames near the leaf is the agent's own work and is
   recording overhead: the gsp_agent_work marker, the agent's own functions,
   and, for an agent that marks its real calls, an unmarked interposer frame
   (its inlined bookkeeping).  Agent frames deeper in the stack (interposer
   trampolines inside a real call path) stay transparent, and blocked-wait
   samples, captured inside the interposer, keep the earlier rule.  Real agent
   library, real symbol addresses.  */
- (void) testRealCallMarkerKeepsTheCallerAndAgentWorkIsOverhead
{
#if defined(__linux__)
  NSString *agent = [GSPRecorder agentLibraryPath];
  const char *names[] = { "gsp_real_call", "gsp_agent_work", "gsp_unwind_here", "malloc", "write",
                          "record_alloc", "objc_retain" };
  uint64_t at[7];
  for (int i = 0; i < 7; i++)
    {
      at[i] = elf_symbol_value(agent, names[i]);
      XCTAssertNotEqual(at[i], (uint64_t)0, @"no %s symbol in %@", names[i], agent);
      if (at[i] == 0)
        return;
    }
  const uint64_t agentBase = 0x7f0000000000ULL, libc = 0x9000000;
  const uint64_t real = agentBase + at[0] + 1, work = agentBase + at[1] + 1,
    unwindHere = agentBase + at[2] + 1, mallocI = agentBase + at[3] + 0x10,
    writeI = agentBase + at[4] + 0x10, record = agentBase + at[5] + 0x10,
    retainI = agentBase + at[6] + 0x10;
  TraceBuilder *b = named_builder();
  [b image: "/missing/libc.so.6" base: libc start: libc end: libc + 0x10000];
  [b image: [agent fileSystemRepresentation] base: agentBase start: agentBase
       end: agentBase + 0x1000000];
  const uint64_t inMalloc[] = { libc + 0x40, real, A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  const uint64_t inWrite[] = { libc + 0x80, real, writeI, A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  const uint64_t bookkeeping[] = { libc + 0x40, work, A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  const uint64_t unwinding[] = { libc + 0x40, unwindHere, record, mallocI, A_HELPER + 0x10, A_MAIN + 0x10 };
  const uint64_t agentLeaf[] = { record, mallocI, A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  const uint64_t unmarked[] = { libc + 0x40, mallocI, A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x10 };
  const uint64_t deep[] = { A_COMPUTE + 0x10, A_HELPER + 0x10, A_RUN + 0x10, A_MAIN + 0x20, 0x810,
                            0x820, retainI, A_MAIN + 0x10 };
  const uint64_t *stacks[] = { inMalloc, inWrite, bookkeeping, unwinding, agentLeaf, unmarked, deep };
  const NSUInteger counts[] = { 5, 6, 5, 6, 5, 5, 8 };
  for (int i = 0; i < 7; i++)
    [b sampleAt: b.start + (uint64_t)(i + 1) * MS tid: 4242 kind: GSP_SAMPLE_CPU weight: 1
         frames: stacks[i] count: counts[i]];
  /* A wall sample of a thread blocked in write: captured inside the
     interposer, without a marker.  */
  const uint64_t blocked[] = { libc + 0x90, writeI, A_HELPER + 0x10, A_MAIN + 0x10 };
  [b sampleAt: b.start + 8 * MS tid: 4242 kind: GSP_SAMPLE_WALL weight: 1 frames: blocked count: 4];
  [b end: b.start + 9 * MS];
  GSPTrace *t = [self traceFrom: b name: @"real-call-marker" instruments: nil];
  GSPProcess *p = t.targetProcess;
  GSPSymbolicator *sym = p.symbolicator;
  XCTAssertEqual(p.sampleCount, (NSUInteger)8);
  XCTAssertEqualObjects([sym symbolForFrame: real index: 1].name, @"gsp_real_call");
  XCTAssertEqualObjects([sym symbolForFrame: work index: 1].name, @"gsp_agent_work");

  /* Real calls: libc's frame stays as the leaf, then the caller.  */
  for (int i = 0; i < 2; i++)
    {
      NSArray *kept = [sym symbolsForStack: p.samples[i].stack];
      XCTAssertEqual([kept count], (NSUInteger)4, @"sample %d: %@", i, kept);
      XCTAssertEqualObjects([[kept firstObject] imageName], @"libc.so.6", @"sample %d", i);
      XCTAssertEqualObjects([[kept objectAtIndex: 1] name], @"helper", @"sample %d", i);
      XCTAssertEqualObjects([[kept lastObject] name], @"main", @"sample %d", i);
    }
  /* The agent's own work: recording overhead.  */
  for (int i = 2; i < 6; i++)
    XCTAssertNil([sym symbolsForStack: p.samples[i].stack], @"sample %d must be recording overhead", i);
  /* A deep interposer frame (beyond the leaf run) leaves the sample alone.  */
  NSArray *deepSyms = [sym symbolsForStack: p.samples[6].stack];
  XCTAssertNotNil(deepSyms, @"a deep interposer frame must not make the sample overhead");
  XCTAssertGreaterThanOrEqual([deepSyms count], (NSUInteger)7, @"%@", deepSyms);
  XCTAssertEqualObjects([[deepSyms firstObject] name], @"-[Worker compute]");
  /* The blocked wait keeps the earlier rule: charged to the caller.  */
  NSArray *wait = [sym symbolsForStack: p.samples[7].stack];
  XCTAssertEqual([wait count], (NSUInteger)2, @"%@", wait);
  XCTAssertEqualObjects([[wait firstObject] name], @"helper");
#endif
}

- (void) testLeafCallerFoldDropsOnlyASameFunctionLRFrame
{
  const uint64_t stale[] = { A_COMPUTE + 0x10, A_COMPUTE + 0x40, A_RUN + 0x10, A_MAIN + 0x10 };
  const uint64_t caller[] = { A_COMPUTE + 0x10, A_HELPER + 0x20, A_RUN + 0x10, A_MAIN + 0x10 };
  const uint64_t unknown[] = { A_COMPUTE + 0x10, 0x840, A_RUN + 0x10, A_MAIN + 0x10 };
  /* Below every named address: no symbol for either frame. */
  const uint64_t unnamed[] = { 0x810, 0x840, A_RUN + 0x10, A_MAIN + 0x10 };
  TraceBuilder *b = leaf_caller_builder(61);
  uint64_t s = b.start;
  [b sampleAt: s + 1 tid: 61 kind: GSP_SAMPLE_CPU weight: 1 flags: GSP_FRAMES_LR_CALLER frames: stale count: 4];
  [b sampleAt: s + 2 tid: 61 kind: GSP_SAMPLE_CPU weight: 1 frames: stale count: 4];
  [b sampleAt: s + 3 tid: 61 kind: GSP_SAMPLE_CPU weight: 1 flags: GSP_FRAMES_LR_CALLER frames: caller count: 4];
  [b sampleAt: s + 4 tid: 61 kind: GSP_SAMPLE_CPU weight: 1 flags: GSP_FRAMES_LR_CALLER frames: unknown count: 4];
  [b sampleAt: s + 5 tid: 61 kind: GSP_SAMPLE_CPU weight: 1 flags: GSP_FRAMES_LR_CALLER frames: unnamed count: 4];
  [b sampleAt: s + 6 tid: 61 kind: GSP_SAMPLE_WALL weight: 1 flags: GSP_FRAMES_LR_CALLER frames: stale count: 4];
  [b end: s + 7];
  GSPTrace *t = [self traceFrom: b name: @"lr-fold" instruments: nil];
  GSPProcess *p = t.targetProcess;
  XCTAssertTrue(p.leafCallerRecorded);
  XCTAssertEqual(p.leafCallerSampleCount, (NSUInteger)5);
  const GSPSample *samples = p.samples;
  NSUInteger expected[] = { 3, 4, 4, 4, 4, 3 };
  uint64_t leaf[] = { A_COMPUTE + 0x10, A_COMPUTE + 0x10, A_COMPUTE + 0x10, A_COMPUTE + 0x10, 0x810, A_COMPUTE + 0x10 };
  XCTAssertEqual(p.sampleCount, (NSUInteger)6);
  for (NSUInteger i = 0; i < p.sampleCount && i < 6; i++)
    {
      NSUInteger n = 0;
      const uint64_t *f = [p.stacks framesForStack: samples[i].stack count: &n];
      XCTAssertEqual(n, expected[i], @"sample %lu", (unsigned long)i);
      XCTAssertEqual(f[0], leaf[i], @"sample %lu", (unsigned long)i);
      if (n == 3)
        XCTAssertEqual(f[1], (uint64_t)(A_RUN + 0x10), @"sample %lu", (unsigned long)i);
    }
  XCTAssertTrue(samples[0].reserved & GSP_FRAMES_LR_CALLER, @"the folded sample keeps its flag");
  XCTAssertNotEqual(samples[0].stack, samples[1].stack);
  XCTAssertEqual(samples[0].stack, samples[5].stack, @"one decision per distinct flagged stack");
  XCTAssertEqual(p.foldedLeafCallerStackCount, (NSUInteger)1);
  XCTAssertEqual(p.foldedLeafCallerSampleCount, (NSUInteger)2);
  /* Idempotent: a second access neither refolds nor counts again. */
  uint32_t first = p.samples[0].stack;
  XCTAssertEqual(p.samples[0].stack, first);
  XCTAssertEqual(p.foldedLeafCallerSampleCount, (NSUInteger)2);
}

- (void) testLeafCallerFoldDropsExactlyFrameOneFromAFullStack
{
  /* 256 frames, the parsed maximum: the fold removes frame 1 only. */
  uint64_t frames[256];
  frames[0] = A_COMPUTE + 0x10;
  frames[1] = A_COMPUTE + 0x40;
  for (unsigned i = 2; i < 256; i++)
    frames[i] = A_RUN + 0x10 + i;
  TraceBuilder *b = leaf_caller_builder(63);
  [b sampleAt: b.start + 1 tid: 63 kind: GSP_SAMPLE_CPU weight: 1 flags: GSP_FRAMES_LR_CALLER
       frames: frames count: 256];
  [b end: b.start + 2];
  GSPProcess *p = [self traceFrom: b name: @"lr-fold-full" instruments: nil].targetProcess;
  NSUInteger n = 0;
  const uint64_t *f = [p.stacks framesForStack: p.samples[0].stack count: &n];
  XCTAssertEqual(n, (NSUInteger)255);
  XCTAssertEqual(f[0], frames[0]);
  for (NSUInteger i = 1; i < n; i++)
    XCTAssertEqual(f[i], frames[i + 1], @"frame %lu", (unsigned long)i);
  XCTAssertEqual(p.foldedLeafCallerSampleCount, (NSUInteger)1);
}

- (void) testLeafCallerFoldReachesCollapsedExport
{
  const uint64_t stale[] = { A_COMPUTE + 0x10, A_COMPUTE + 0x40, A_RUN + 0x10, A_MAIN + 0x10 };
  const uint64_t caller[] = { A_COMPUTE + 0x10, A_HELPER + 0x20, A_RUN + 0x10, A_MAIN + 0x10 };
  TraceBuilder *b = leaf_caller_builder(62);
  [b sampleAt: b.start + 1 tid: 62 kind: GSP_SAMPLE_CPU weight: 1 flags: GSP_FRAMES_LR_CALLER frames: stale count: 4];
  [b sampleAt: b.start + 2 tid: 62 kind: GSP_SAMPLE_CPU weight: 1 flags: GSP_FRAMES_LR_CALLER frames: caller count: 4];
  [b end: b.start + 3];
  GSPTrace *t = [self traceFrom: b name: @"lr-fold-collapsed" instruments: nil];
  /* Export first, before anything else touches the process. */
  NSString *folded = [[NSString alloc] initWithData:
    [GSPExporter exportTrace: t process: nil format: @"collapsed" table: nil error: NULL]
                                           encoding: NSUTF8StringEncoding];
  XCTAssertTrue([folded rangeOfString: @"main;-[Worker_run];-[Worker_compute] 1"].location != NSNotFound, @"%@", folded);
  XCTAssertTrue([folded rangeOfString: @"main;-[Worker_run];helper;-[Worker_compute] 1"].location != NSNotFound, @"%@", folded);
  XCTAssertTrue([folded rangeOfString: @"-[Worker_compute];-[Worker_compute]"].location == NSNotFound, @"%@", folded);
}

- (void) testLeafCallerFlagIsIgnoredWithoutTheStreamCapability
{
  /* x86_64 agents never set the capability or the flag. A flagged sample in a
     stream without the capability is neither counted nor folded, and the
     flag is not kept: it rewrites stacks, so it needs the declaration. */
  const uint64_t stale[] = { A_COMPUTE + 0x10, A_COMPUTE + 0x40, A_RUN + 0x10, A_MAIN + 0x10 };
  TraceBuilder *b = named_builder();
  [b image: "/synthetic/app" base: 0 start: 0x800 end: 0x8000];
  [b sampleAt: b.start + 1 tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 flags: GSP_FRAMES_LR_CALLER
       frames: stale count: 4];
  [b sampleAt: b.start + 2 tid: 4242 kind: GSP_SAMPLE_CPU weight: 1 frames: stale count: 4];
  [b end: b.start + 3];
  GSPProcess *p = [self traceFrom: b name: @"lr-none" instruments: nil].targetProcess;
  XCTAssertFalse(p.leafCallerRecorded);
  XCTAssertEqual(p.leafCallerSampleCount, (NSUInteger)0);
  for (NSUInteger i = 0; i < 2; i++)
    {
      NSUInteger n = 0;
      [p.stacks framesForStack: p.samples[i].stack count: &n];
      XCTAssertEqual(n, (NSUInteger)4, @"sample %lu", (unsigned long)i);
      XCTAssertFalse(p.samples[i].reserved & GSP_FRAMES_LR_CALLER);
    }
  XCTAssertEqual(p.foldedLeafCallerStackCount, (NSUInteger)0);
}

- (void) testAllocatorFallbackSamplesAreCountedOnlyWhenRecorded
{
  const uint64_t frames[] = { 0x1000, 0x2000 };
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 51];
  [b allocatorFallbackStream];
  [b thread: 51 name: "main" main: YES at: b.start];
  [b sampleAt: b.start + 1 tid: 51 kind: GSP_SAMPLE_CPU weight: 1 frames: frames count: 2];
  [b sampleAt: b.start + 2 tid: 51 kind: GSP_SAMPLE_CPU weight: 1
        flags: GSP_FRAMES_FP_FALLBACK frames: frames count: 2];
  [b sampleAt: b.start + 3 tid: 51 kind: GSP_SAMPLE_WALL weight: 1
        flags: GSP_FRAMES_TRUNCATED frames: frames count: 2];
  [b end: b.start + 4];
  NSError *error = nil;
  GSPTrace *trace = [GSPTrace traceWithPath: [b writeBundleNamed: @"fallback-flags" instruments: @[]]
                                      error: &error];
  XCTAssertNotNil(trace, @"%@", error);
  XCTAssertTrue(trace.targetProcess.allocatorFallbackRecorded);
  XCTAssertEqual(trace.targetProcess.allocatorFallbackSampleCount, (NSUInteger)1);
  XCTAssertEqual(trace.targetProcess.signalSampleCount, (NSUInteger)3);

  TraceBuilder *none = [[TraceBuilder alloc] initWithPID: 52];
  [none allocatorFallbackStream];
  [none thread: 52 name: "main" main: YES at: none.start];
  [none sampleAt: none.start + 1 tid: 52 kind: GSP_SAMPLE_CPU weight: 1 frames: frames count: 2];
  [none sampleAt: none.start + 2 tid: 52 kind: GSP_SAMPLE_CPU weight: 1 frames: frames count: 2];
  [none end: none.start + 3];
  trace = [GSPTrace traceWithPath: [none writeBundleNamed: @"fallback-zero" instruments: @[]]
                            error: &error];
  XCTAssertNotNil(trace, @"%@", error);
  XCTAssertTrue(trace.targetProcess.allocatorFallbackRecorded);
  XCTAssertEqual(trace.targetProcess.allocatorFallbackSampleCount, (NSUInteger)0);
  XCTAssertEqual(trace.targetProcess.signalSampleCount, (NSUInteger)2);

  TraceBuilder *old = [[TraceBuilder alloc] initWithPID: 53];
  [old thread: 53 name: "main" main: YES at: old.start];
  [old sampleAt: old.start + 1 tid: 53 kind: GSP_SAMPLE_CPU weight: 1 frames: frames count: 2];
  [old end: old.start + 2];
  trace = [GSPTrace traceWithPath: [old writeBundleNamed: @"fallback-unrecorded" instruments: @[]]
                            error: &error];
  XCTAssertNotNil(trace, @"%@", error);
  XCTAssertFalse(trace.targetProcess.allocatorFallbackRecorded);
}

- (void) testThreadStatesKeepPollCountsAndLegacyHeader
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 42];
  uint64_t t = b.start;
  [b thread: 42 name: "worker" main: YES at: t];
  /* Deliberately out of file order, plus a malformed backwards batch. */
  [b stateAt: t + 100 first: t + 90 tid: 42 state: 'S' polls: 7];
  [b stateAt: t + 20 first: t + 10 tid: 42 state: 'R' polls: 2];
  [b stateAt: t + 110 first: t + 120 tid: 42 state: 'D' polls: 99];
  [b stateAt: t + 130 first: t + 130 tid: 42 state: 'X' polls: 0];
  [b end: t + 140];
  NSError *error = nil;
  NSString *path = [b writeBundleNamed: @"thread-states" instruments: @[]];
  GSPTrace *trace = [GSPTrace traceWithPath: path error: &error];
  XCTAssertNotNil(trace, @"%@", error);
  GSPProcess *process = trace.targetProcess;
  XCTAssertEqual(process.threadStateIntervalMicroseconds, (uint32_t)10000);
  XCTAssertEqual(process.threadStateCount, (NSUInteger)3);
  XCTAssertEqual(process.threadStates[0].state, (uint32_t)'R');
  XCTAssertEqual(process.threadStates[1].polls, (uint32_t)7);
  XCTAssertEqual(process.threadStates[2].polls, (uint32_t)0);

  TraceBuilder *legacy = [[TraceBuilder alloc] initWithPID: 43];
  [legacy legacyHeader];
  [legacy thread: 43 name: "old" main: YES at: legacy.start];
  [legacy end: legacy.start + 10];
  path = [legacy writeBundleNamed: @"legacy-thread-states" instruments: @[]];
  trace = [GSPTrace traceWithPath: path error: &error];
  XCTAssertNotNil(trace, @"%@", error);
  XCTAssertEqual(trace.targetProcess.threadStateIntervalMicroseconds, (uint32_t)0);
  XCTAssertEqual(trace.targetProcess.threadStateCount, (NSUInteger)0);
}

- (void) testBlockedSamplesResolveCachedIDsKeepExactWeightsAndExcludeCPU
{
  XCTAssertEqual(sizeof(GSPSample), (size_t)24);
  XCTAssertEqual((GSP_BLOCKED_FULL | GSP_BLOCKED_PARTIAL)
    & (GSP_FRAMES_TRUNCATED | GSP_FRAMES_KERNEL_SPLIT), 0);
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 42];
  uint64_t t = b.start, frames[] = { 0x1000, 0x2000 };
  [b thread: 42 name: "worker" main: YES at: t];
  /* Stack definitions deliberately follow records referencing them. */
  [b blockedAt: t + 100 tid: 42 payload: (gsp_blocked_payload){ 12345678, 1, GSP_BLOCKED_FULL | GSP_FRAMES_TRUNCATED, GSP_WAIT_POLL, -1 }];
  [b blockedAt: t + 110 tid: 42 payload: (gsp_blocked_payload){ 9876543, 2, GSP_BLOCKED_PARTIAL, GSP_WAIT_UNKNOWN, 7 }];
  [b blockedAt: t + 120 tid: 42 payload: (gsp_blocked_payload){ 40000001, 1, GSP_BLOCKED_FULL, GSP_WAIT_POLL, -1 }];
  [b blockedAt: t + 130 tid: 42 payload: (gsp_blocked_payload){ 100, 1, GSP_BLOCKED_PARTIAL, GSP_WAIT_UNKNOWN, 7 }];
  [b stack: 1 frames: frames count: 2];
  [b stack: 2 frames: frames count: 1];
  [b sampleAt: t + 10 tid: 42 kind: GSP_SAMPLE_CPU weight: 3 frames: frames count: 2];
  [b sampleAt: t + 20 tid: 42 kind: GSP_SAMPLE_WALL weight: 4 frames: frames count: 2];
  [b end: t + 200];
  NSError *error = nil;
  NSString *path = [b writeBundleNamed: @"blocked-samples" instruments: @[]];
  GSPTrace *trace = [GSPTrace traceWithPath: path error: &error];
  XCTAssertNotNil(trace, @"%@", error);
  GSPProcess *process = trace.targetProcess;
  XCTAssertTrue(process.blockedWallSamplesEnabled);
  XCTAssertEqual(process.sampleCount, (NSUInteger)4);
  XCTAssertEqual(process.samples[2].kind, (uint16_t)GSP_SAMPLE_BLOCKED);
  XCTAssertEqual([process metadataForSample: &process.samples[2]].durationNS, (uint64_t)12345678);
  XCTAssertEqual([process metadataForSample: &process.samples[2]].flags, (uint32_t)(GSP_BLOCKED_FULL | GSP_FRAMES_TRUNCATED));
  XCTAssertEqual([process metadataForSample: &process.samples[3]].syscallNumber, (int32_t)7);
  GSPCallTree *tree = [GSPCallTree cpuTreeForProcess: process start: 0 end: 0 threads: nil options: 0];
  XCTAssertEqual(tree.totalWeight, (uint64_t)3);
  NSDictionary *summary = [GSPExporter summaryOfTrace: trace process: process];
  XCTAssertEqual([[summary objectForKey: @"cpuSamples"] unsignedLongLongValue], (uint64_t)3);
  XCTAssertEqual([[[summary objectForKey: @"blockedWall"] objectForKey: @"fullDurationNS"] unsignedLongLongValue], (uint64_t)12345678);
  NSData *csv = [GSPExporter exportTrace: trace process: process format: @"csv" table: @"samples" error: &error];
  NSString *text = [[NSString alloc] initWithData: csv encoding: NSUTF8StringEncoding];
  XCTAssertNotEqual([text rangeOfString: @"wall-blocked-partial"].location, NSNotFound);
  XCTAssertNotEqual([text rangeOfString: @"duration_ns"].location, NSNotFound);
}

@end
