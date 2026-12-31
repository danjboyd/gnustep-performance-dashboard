/* SPDX-License-Identifier: LGPL-2.1-or-later */
#import "GSPExporter.h"
#import "GSPTrace.h"
#import "GSPAnalysis.h"
#import "GSPCallTree.h"
#import "GSPStackTable.h"
#import "GSPSymbolicator.h"

#include <GSPerformance/gsp_format.h>
#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static NSError *
export_error(NSString *message)
{
  return [NSError errorWithDomain: @"GSPExporterErrorDomain" code: 1
    userInfo: [NSDictionary dictionaryWithObject: message
                                          forKey: NSLocalizedDescriptionKey]];
}

static NSArray *
symbol_names(GSPProcess *p, uint32_t stack, BOOL rootFirst)
{
  NSArray *syms = [p.symbolicator symbolsForStack: stack];
  NSMutableArray *names = [NSMutableArray arrayWithCapacity: [syms count]];
  if (syms == nil)
    return [NSArray arrayWithObject: @"<Recording Overhead>"];
  for (GSPSymbol *s in rootFirst ? [[syms reverseObjectEnumerator] allObjects] : syms)
    [names addObject: s.name];
  return names;
}

static NSString *
csv_escape(NSString *s)
{
  if (s == nil)
    return @"";
  if ([s rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString: @",\"\n"]].location
      == NSNotFound)
    return s;
  return [NSString stringWithFormat: @"\"%@\"",
          [s stringByReplacingOccurrencesOfString: @"\"" withString: @"\"\""]];
}

/* Where csv and collapsed text goes: a FILE (written as produced, so memory
   stays flat) or an NSMutableData (for exportTrace:, which returns the
   bytes).  One writer serves both, so the bytes cannot differ, and nothing
   needs open_memstream, which Windows does not have. */
typedef struct
{
  FILE *file;
  __unsafe_unretained NSMutableData *data;
  BOOL failed;
  int savedErrno;
} GSPSink;

static BOOL
sink_write(GSPSink *k, const char *bytes, size_t length)
{
  if (k->failed)
    return NO;
  if (k->data != nil)
    [k->data appendBytes: bytes length: length];
  else if (length > 0 && fwrite(bytes, 1, length, k->file) != length)
    {
      k->failed = YES;
      k->savedErrno = errno;
    }
  return !k->failed;
}

static BOOL
sink_puts(GSPSink *k, const char *text)
{
  return sink_write(k, text, strlen(text));
}

static BOOL
sink_printf(GSPSink *k, const char *format, ...) __attribute__((format(printf, 2, 3)));

static BOOL
sink_printf(GSPSink *k, const char *format, ...)
{
  char stackbuf[512];
  va_list ap, again;
  va_start(ap, format);
  va_copy(again, ap);
  int n = vsnprintf(stackbuf, sizeof stackbuf, format, ap);
  va_end(ap);
  BOOL ok;
  if (n < 0)
    {
      k->failed = YES;
      k->savedErrno = errno;
      ok = NO;
    }
  else if ((size_t)n < sizeof stackbuf)
    ok = sink_write(k, stackbuf, (size_t)n);
  else
    {
      char *big = malloc((size_t)n + 1);
      if (big == NULL)
        {
          k->failed = YES;
          k->savedErrno = ENOMEM;
          ok = NO;
        }
      else
        {
          vsnprintf(big, (size_t)n + 1, format, again);
          ok = sink_write(k, big, (size_t)n);
          free(big);
        }
    }
  va_end(again);
  return ok;
}

/* Output so far reaches the file now (a no-op in memory). */
static void
sink_flush(GSPSink *k)
{
  if (k->file != NULL && !k->failed && fflush(k->file) != 0)
    {
      k->failed = YES;
      k->savedErrno = errno;
    }
}

static BOOL
sink_check(GSPSink *k, NSError **error)
{
  if (!k->failed && k->file != NULL && ferror(k->file))
    {
      k->failed = YES;
      k->savedErrno = errno;
    }
  if (!k->failed)
    return YES;
  if (error)
    *error = export_error([NSString stringWithFormat: @"write failed: %s", strerror(k->savedErrno)]);
  return NO;
}

static BOOL
put(GSPSink *k, NSString *s)
{
  return sink_puts(k, [s UTF8String]);
}

static BOOL
emit(GSPSink *k, NSString *format, ...)
{
  va_list ap;
  va_start(ap, format);
  NSString *s = [[NSString alloc] initWithFormat: format arguments: ap];
  va_end(ap);
  return put(k, s);
}

/* Per-stack text, computed once per stack id rather than once per row. */
@interface GSPStackText : NSObject
- (instancetype) initWithProcess: (GSPProcess *)p;
- (const char *) responsible: (uint32_t)stack;   /* CSV-escaped leaf name */
- (const char *) stack: (uint32_t)stack;         /* CSV-escaped "leaf <- ... <- root" */
- (NSString *) folded: (uint32_t)stack;          /* "root;...;leaf", no spaces */
@end

@implementation GSPStackText
{
  GSPProcess *_process;
  NSMutableDictionary *_responsible, *_stack, *_folded;
}
- (instancetype) initWithProcess: (GSPProcess *)p
{
  if ((self = [super init]))
    {
      _process = p;
      _responsible = [NSMutableDictionary dictionary];
      _stack = [NSMutableDictionary dictionary];
      _folded = [NSMutableDictionary dictionary];
    }
  return self;
}
- (const char *) responsible: (uint32_t)stack
{
  NSNumber *key = @(stack);
  NSData *v = _responsible[key];
  if (!v)
    {
      NSArray *names = symbol_names(_process, stack, NO);
      const char *c = [csv_escape([names count] ? [names objectAtIndex: 0] : @"") UTF8String];
      v = [NSData dataWithBytes: c length: strlen(c) + 1];
      _responsible[key] = v;
    }
  return v.bytes;
}
- (const char *) stack: (uint32_t)stack
{
  NSNumber *key = @(stack);
  NSData *v = _stack[key];
  if (!v)
    {
      const char *c = [csv_escape([symbol_names(_process, stack, NO) componentsJoinedByString: @" <- "])
                        UTF8String];
      v = [NSData dataWithBytes: c length: strlen(c) + 1];
      _stack[key] = v;
    }
  return v.bytes;
}
- (NSString *) folded: (uint32_t)stack
{
  NSNumber *key = @(stack);
  NSString *v = _folded[key];
  if (!v)
    {
      v = [[symbol_names(_process, stack, YES) componentsJoinedByString: @";"]
            stringByReplacingOccurrencesOfString: @" " withString: @"_"];
      if ([v length] == 0)
        v = @"[unknown]";
      _folded[key] = v;
    }
  return v;
}
@end

static BOOL
has_frames(GSPProcess *p, uint32_t stack)
{
  NSUInteger n = 0;
  [p.stacks framesForStack: stack count: &n];
  return n > 0;
}

/* A hang's breakdown for the JSON summary, after its existing fields: the
   same GSPHangBreakdown that gstrace report hangs prints.  */
static NSDictionary *
hang_breakdown_json(GSPTrace *trace, GSPHangAnalysis *hangs, GSPHang *hang)
{
  GSPHangBreakdown *bd = [hangs breakdownForHang: hang inTrace: trace];
  NSMutableDictionary *d = [NSMutableDictionary dictionary];
  [d setObject: [NSNumber numberWithUnsignedLongLong: bd.sampleCount] forKey: @"samples"];
  [d setObject: bd.sampleCount ? @"recorded" : @"not recorded" forKey: @"breakdown"];
  [d setObject: [NSNumber numberWithUnsignedInt: bd.thread] forKey: @"thread"];
  [d setObject: [NSDictionary dictionaryWithObjectsAndKeys:
    [NSNumber numberWithDouble: bd.rangeFrom], @"from",
    [NSNumber numberWithDouble: bd.rangeTo], @"to", nil] forKey: @"callTreeRange"];
  if (bd.sampleCount == 0)
    return d;
  NSArray *(^top)(NSArray *) = ^NSArray *(NSArray *rows) {
    NSMutableArray *out = [NSMutableArray array];
    for (GSPCallTreeNode *n in rows)
      {
        if ([out count] >= GSPHangBreakdownTopCount)
          break;
        [out addObject: [NSDictionary dictionaryWithObjectsAndKeys:
          n.name, @"symbol", n.imageName ?: @"", @"image",
          [NSNumber numberWithUnsignedLongLong: n.selfWeight], @"selfSamples",
          [NSNumber numberWithUnsignedLongLong: n.totalWeight], @"totalSamples",
          [NSNumber numberWithDouble: 100.0 * [bd shareOfWeight: n.selfWeight]], @"selfPercent",
          [NSNumber numberWithDouble: 100.0 * [bd shareOfWeight: n.totalWeight]], @"totalPercent", nil]];
      }
    return out;
  };
  [d setObject: top(bd.bySelf) forKey: @"topBySelf"];
  [d setObject: top(bd.byTotal) forKey: @"topByTotal"];
  [d setObject: [NSNumber numberWithUnsignedInteger: bd.commonCallerCount] forKey: @"commonCallers"];
  return d;
}


@implementation GSPExporter

+ (NSArray *) formats
{
  return [NSArray arrayWithObjects: @"json", @"chrome", @"speedscope",
          @"collapsed", @"csv", nil];
}

+ (NSArray *) csvTables
{
  return [NSArray arrayWithObjects: @"samples", @"allocations", @"signposts",
          @"hangs", @"leaks", @"logs", @"io", @"signpost-rollup",
          @"hang-functions", nil];
}

+ (NSDictionary *) summaryOfTrace: (GSPTrace *)trace process: (GSPProcess *)p
{
  return [self summaryOfTrace: trace process: p options: 0];
}

+ (NSDictionary *) summaryOfTrace: (GSPTrace *)trace process: (GSPProcess *)p
                          options: (GSPExportOptions)options
{
  NSMutableDictionary *d = [NSMutableDictionary dictionary];
  GSPTime s = trace.startTime;

  [d setObject: trace.templateName ?: @"" forKey: @"template"];
  [d setObject: trace.instrumentIdentifiers forKey: @"instruments"];
  [d setObject: [NSNumber numberWithDouble: trace.duration] forKey: @"duration"];
  [d setObject: [NSNumber numberWithInt: p.pid] forKey: @"pid"];
  [d setObject: p.executablePath ?: @"" forKey: @"executable"];
  [d setObject: [NSNumber numberWithUnsignedLongLong: p.startTime] forKey: @"start_ns"];
  [d setObject: [NSNumber numberWithUnsignedLongLong: p.startRealtimeTime] forKey: @"start_realtime_ns"];
  [d setObject: [NSNumber numberWithBool: p.finishedCleanly] forKey: @"finishedCleanly"];
  [d setObject: [trace qualityWarningsIncludingIncomplete: YES] forKey: @"warnings"];
  [d setObject: [NSNumber numberWithBool: p.leakScanUnavailable] forKey: @"leakScanUnavailable"];

  NSMutableArray *threads = [NSMutableArray array];
  for (GSPThreadInfo *t in [p sortedThreads])
    [threads addObject: [NSDictionary dictionaryWithObjectsAndKeys:
      [NSNumber numberWithUnsignedInt: t.tid], @"tid",
      t.name ?: @"", @"name",
      [NSNumber numberWithBool: t.isMain], @"main", nil]];
  [d setObject: threads forKey: @"threads"];

  uint64_t cpu = 0, wall = 0;
  for (NSUInteger i = 0; i < p.sampleCount; i++)
    {
      if (p.samples[i].kind == GSP_SAMPLE_WALL)
        wall++;
      else if (gsp_sample_is_cpu(p.samples[i].kind))
        cpu += p.samples[i].weight;
    }
  [d setObject: [NSNumber numberWithUnsignedLongLong: cpu] forKey: @"cpuSamples"];
  [d setObject: [NSNumber numberWithDouble:
    (double)cpu * (p.sampleIntervalMicroseconds ?: 1000) / 1e6] forKey: @"cpuSeconds"];
  [d setObject: [NSNumber numberWithUnsignedLongLong: wall] forKey: @"wallSamples"];

  if (p.blockedWallSamplesEnabled)
    {
      if (p.blockedUnwindBudgetRecorded)
        [d setObject: @(p.blockedUnwindBudget) forKey: @"blockedUnwindBudgetPerPass"];
      uint64_t full = 0, partial = 0;
      for (NSUInteger i = 0; i < p.sampleCount; i++)
        if (p.samples[i].kind == GSP_SAMPLE_BLOCKED)
          {
            GSPSampleMetadata metadata = [p metadataForSample: &p.samples[i]];
            if (metadata.flags & GSP_BLOCKED_PARTIAL) partial += metadata.durationNS;
            else full += metadata.durationNS;
          }
      [d setObject: @{@"fullDurationNS": @(full), @"partialLeafDurationNS": @(partial)}
            forKey: @"blockedWall"];
    }

  if (p.sampleCount)
    {
      GSPCallTree *tree = [GSPCallTree cpuTreeForProcess: p start: 0 end: 0
        threads: nil options: GSPCallTreeTopFunctions
          | ((options & GSPExportPhysicalFrames) ? GSPCallTreePhysicalFrames : 0)];
      NSMutableArray *top = [NSMutableArray array];
      NSArray *kids = [tree.root.children sortedArrayUsingComparator:
        ^NSComparisonResult(GSPCallTreeNode *a, GSPCallTreeNode *b) {
          if (a.selfWeight != b.selfWeight)
            return a.selfWeight > b.selfWeight ? NSOrderedAscending : NSOrderedDescending;
          return [a.name compare: b.name];
        }];
      for (GSPCallTreeNode *n in kids)
        {
          if ([top count] >= 20)
            break;
          [top addObject: [NSDictionary dictionaryWithObjectsAndKeys:
            n.name, @"symbol", n.imageName ?: @"", @"image",
            [NSNumber numberWithUnsignedLongLong: n.selfWeight], @"self",
            [NSNumber numberWithUnsignedLongLong: n.totalWeight], @"total", nil]];
        }
      [d setObject: top forKey: @"topFunctions"];

      GSPHangAnalysis *hangs = [[GSPHangAnalysis alloc] initWithProcess: p
                                                      thresholdSeconds: 0.25];
      NSMutableArray *h = [NSMutableArray array];
      for (GSPHang *hang in hangs.hangs)
        {
          NSMutableDictionary *e = [NSMutableDictionary dictionaryWithObjectsAndKeys:
            [NSNumber numberWithDouble: [trace relativeTime: hang.startTime]], @"start",
            [NSNumber numberWithDouble: hang.duration], @"duration",
            hang.severityName, @"severity", nil];
          [e addEntriesFromDictionary: hang_breakdown_json(trace, hangs, hang)];
          [h addObject: e];
        }
      [d setObject: h forKey: @"hangs"];
      [d setObject: [NSNumber numberWithBool: hangs.runLoopDetected] forKey: @"runLoopDetected"];
    }

  if (p.allocationEventCount)
    {
      GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
      NSArray *cats = [a categoriesFrom: 0 to: 0];
      NSMutableArray *c = [NSMutableArray array];
      for (GSPAllocationCategory *cat in cats)
        {
          if ([c count] >= 50)
            break;
          [c addObject: [NSDictionary dictionaryWithObjectsAndKeys:
            cat.name, @"category",
            [NSNumber numberWithUnsignedLongLong: cat.persistentCount], @"persistentCount",
            [NSNumber numberWithUnsignedLongLong: cat.persistentBytes], @"persistentBytes",
            [NSNumber numberWithUnsignedLongLong: cat.transientCount], @"transientCount",
            [NSNumber numberWithUnsignedLongLong: cat.totalCount], @"totalCount",
            [NSNumber numberWithUnsignedLongLong: cat.totalBytes], @"totalBytes", nil]];
        }
      [d setObject: c forKey: @"allocations"];
      [d setObject: [NSNumber numberWithUnsignedLongLong: a.peakLiveBytes]
            forKey: @"peakLiveBytes"];
    }

  if ([p.leakSnapshots count] && !p.leakScanUnavailable)
    {
      GSPLeakAnalysis *la = [[GSPLeakAnalysis alloc] initWithProcess: p];
      NSMutableArray *l = [NSMutableArray array];
      for (GSPLeakGroup *g in [la groupsForSnapshot: nil])
        {
          NSMutableDictionary *e = [NSMutableDictionary dictionaryWithObjectsAndKeys:
            g.name, @"category",
            [NSNumber numberWithUnsignedLongLong: g.count], @"count",
            [NSNumber numberWithUnsignedLongLong: g.bytes], @"bytes", nil];
          if (g.knownLeak != nil)
            [e setObject: g.knownLeak.identifier forKey: @"knownIssue"];
          [l addObject: e];
        }
      [d setObject: l forKey: @"leaks"];
      [d setObject: [NSNumber numberWithUnsignedInteger: [p.leakSnapshots count]]
            forKey: @"leakSnapshots"];
    }

  NSMutableArray *sp = [NSMutableArray array];
  for (GSPSignpostSummary *sum in [GSPSignpostAnalysis summariesForSignposts: p.signposts])
    [sp addObject: [NSDictionary dictionaryWithObjectsAndKeys:
      sum.name, @"name", sum.subsystem, @"subsystem", sum.category, @"category",
      [NSNumber numberWithUnsignedInteger: sum.count], @"count",
      [NSNumber numberWithBool: sum.isEvent], @"event",
      [NSNumber numberWithDouble: sum.totalDuration], @"totalDuration",
      [NSNumber numberWithDouble: sum.averageDuration], @"averageDuration", nil]];
  [d setObject: sp forKey: @"signposts"];

  NSMutableArray *z = [NSMutableArray array];
  for (GSPZombieEvent *ze in p.zombies)
    [z addObject: [NSDictionary dictionaryWithObjectsAndKeys:
      [NSString stringWithFormat: @"0x%llx", (unsigned long long)ze.address], @"address",
      ze.className ?: @"", @"class", ze.selector ?: @"", @"selector",
      [NSNumber numberWithDouble: [trace relativeTime: ze.time]], @"time", nil]];
  [d setObject: z forKey: @"zombies"];
  [d setObject: [NSNumber numberWithUnsignedInteger: [p.logMessages count]] forKey: @"logMessages"];
  if (p.ioEventCount)
    {
      GSPIOAnalysis *io = [[GSPIOAnalysis alloc] initWithProcess: p];
      for (int net = 0; net < 2; net++)
        {
          NSMutableArray *list = [NSMutableArray array];
          for (GSPIOSummary *sum in [io summariesForNetwork: net from: 0 to: 0])
            {
              if ([list count] >= 50)
                break;
              [list addObject: [NSDictionary dictionaryWithObjectsAndKeys:
                sum.name, @"name",
                [NSNumber numberWithUnsignedLongLong: sum.opens], @"opens",
                [NSNumber numberWithUnsignedLongLong: sum.bytesRead], @"bytesRead",
                [NSNumber numberWithUnsignedLongLong: sum.bytesWritten], @"bytesWritten",
                [NSNumber numberWithUnsignedLongLong: sum.errors], @"errors",
                [NSNumber numberWithDouble: sum.totalDuration / 1e9], @"seconds", nil]];
            }
          [d setObject: list forKey: net ? @"network" : @"files"];
        }
    }
  (void)s;
  return d;
}

static NSData *
json_data(id obj, NSError **error)
{
  return [NSJSONSerialization dataWithJSONObject: obj
                                         options: NSJSONWritingPrettyPrinted
                                           error: error];
}

+ (NSData *) chromeTrace: (GSPTrace *)trace process: (GSPProcess *)p error: (NSError **)error
{
  NSMutableArray *events = [NSMutableArray array];
  NSMutableDictionary *frames = [NSMutableDictionary dictionary];
  NSMutableArray *samples = [NSMutableArray array];
  GSPTime base = trace.startTime;
  NSNumber *pid = [NSNumber numberWithInt: p.pid];

#define US(t) [NSNumber numberWithDouble: (double)((t) - base) / 1000.0]

  [events addObject: [NSDictionary dictionaryWithObjectsAndKeys:
    @"process_name", @"name", @"M", @"ph", pid, @"pid",
    [NSDictionary dictionaryWithObject: [p.executablePath lastPathComponent] ?: @"process"
                                forKey: @"name"], @"args", nil]];
  for (GSPThreadInfo *t in [p sortedThreads])
    [events addObject: [NSDictionary dictionaryWithObjectsAndKeys:
      @"thread_name", @"name", @"M", @"ph", pid, @"pid",
      [NSNumber numberWithUnsignedInt: t.tid], @"tid",
      [NSDictionary dictionaryWithObject: t.displayName forKey: @"name"], @"args", nil]];

  for (GSPSignpost *s in p.signposts)
    {
      NSMutableDictionary *e = [NSMutableDictionary dictionaryWithObjectsAndKeys:
        s.name, @"name", s.category ?: @"", @"cat", pid, @"pid",
        [NSNumber numberWithUnsignedInt: s.tid], @"tid", US(s.beginTime), @"ts", nil];
      if (s.isEvent)
        {
          [e setObject: @"i" forKey: @"ph"];
          [e setObject: @"t" forKey: @"s"];
        }
      else
        {
          [e setObject: @"X" forKey: @"ph"];
          [e setObject: [NSNumber numberWithDouble: (double)s.duration / 1000.0] forKey: @"dur"];
        }
      NSMutableDictionary *args = [NSMutableDictionary dictionary];
      if (s.beginMessage)
        [args setObject: s.beginMessage forKey: @"begin"];
      if (s.endMessage)
        [args setObject: s.endMessage forKey: @"end"];
      [args setObject: s.subsystem ?: @"" forKey: @"subsystem"];
      [e setObject: args forKey: @"args"];
      [events addObject: e];
    }

  GSPHangAnalysis *hangs = [[GSPHangAnalysis alloc] initWithProcess: p thresholdSeconds: 0.25];
  GSPThreadInfo *main = p.mainThread;
  for (GSPHang *h in hangs.hangs)
    [events addObject: [NSDictionary dictionaryWithObjectsAndKeys:
      h.severityName, @"name", @"hangs", @"cat", @"X", @"ph", pid, @"pid",
      [NSNumber numberWithUnsignedInt: main ? main.tid : (uint32_t)p.pid], @"tid",
      US(h.startTime), @"ts",
      [NSNumber numberWithDouble: (double)(h.endTime - h.startTime) / 1000.0], @"dur", nil]];

  /* CPU samples: one stack frame node per (parent, symbol) */
  NSMutableDictionary *frameIDs = [NSMutableDictionary dictionary];
  NSMutableDictionary *stackLeaf = [NSMutableDictionary dictionary];
  for (NSUInteger i = 0; i < p.sampleCount; i++)
    {
      const GSPSample *s = &p.samples[i];
      if (!gsp_sample_is_cpu(s->kind))
        continue;
      NSNumber *key = [NSNumber numberWithUnsignedInt: s->stack];
      NSString *leaf = [stackLeaf objectForKey: key];
      if (leaf == nil)
        {
          NSString *parent = nil;
          for (NSString *name in symbol_names(p, s->stack, YES))
            {
              NSString *fk = [NSString stringWithFormat: @"%@|%@", parent ?: @"", name];
              NSString *fid = [frameIDs objectForKey: fk];
              if (fid == nil)
                {
                  fid = [NSString stringWithFormat: @"%lu", (unsigned long)[frameIDs count] + 1];
                  [frameIDs setObject: fid forKey: fk];
                  NSMutableDictionary *fr = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                    name, @"name", @"cpu", @"category", nil];
                  if (parent)
                    [fr setObject: parent forKey: @"parent"];
                  [frames setObject: fr forKey: fid];
                }
              parent = fid;
            }
          leaf = parent ?: @"";
          [stackLeaf setObject: leaf forKey: key];
        }
      if ([leaf length] == 0)
        continue;
      [samples addObject: [NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithUnsignedInt: s->tid], @"tid", US(s->time), @"ts",
        @"cpu", @"name", leaf, @"sf",
        [NSNumber numberWithUnsignedInt: s->weight], @"weight", nil]];
    }

  if (p.allocationEventCount)
    {
      GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
      NSUInteger nb = 200;
      double *live = calloc(nb, sizeof(double));
      GSPTime s0 = trace.startTime, e0 = trace.endTime;
      [a liveBytes: live buckets: nb start: s0 end: e0];
      for (NSUInteger b = 0; b < nb; b++)
        [events addObject: [NSDictionary dictionaryWithObjectsAndKeys:
          @"Heap", @"name", @"C", @"ph", pid, @"pid",
          US(s0 + (e0 - s0) * b / nb), @"ts",
          [NSDictionary dictionaryWithObject: [NSNumber numberWithDouble: live[b]]
                                      forKey: @"bytes"], @"args", nil]];
      free(live);
    }
#undef US

  NSDictionary *root = [NSDictionary dictionaryWithObjectsAndKeys:
    events, @"traceEvents", frames, @"stackFrames", samples, @"samples",
    @"ns", @"displayTimeUnit", nil];
  return json_data(root, error);
}

+ (NSData *) speedscope: (GSPTrace *)trace process: (GSPProcess *)p error: (NSError **)error
{
  NSMutableArray *frames = [NSMutableArray array];
  NSMutableDictionary *frameIndex = [NSMutableDictionary dictionary];
  NSMutableArray *profiles = [NSMutableArray array];
  double unit = (p.sampleIntervalMicroseconds ?: 1000) / 1000.0;  /* ms */

  for (GSPThreadInfo *t in [p sortedThreads])
    {
      NSMutableArray *ss = [NSMutableArray array];
      NSMutableArray *weights = [NSMutableArray array];
      for (NSUInteger i = 0; i < p.sampleCount; i++)
        {
          const GSPSample *s = &p.samples[i];
          if (s->tid != t.tid || !gsp_sample_is_cpu(s->kind))
            continue;
          NSMutableArray *idx = [NSMutableArray array];
          for (NSString *name in symbol_names(p, s->stack, YES))
            {
              NSNumber *fi = [frameIndex objectForKey: name];
              if (fi == nil)
                {
                  fi = [NSNumber numberWithUnsignedInteger: [frames count]];
                  [frameIndex setObject: fi forKey: name];
                  [frames addObject: [NSDictionary dictionaryWithObject: name forKey: @"name"]];
                }
              [idx addObject: fi];
            }
          [ss addObject: idx];
          [weights addObject: [NSNumber numberWithDouble: s->weight * unit]];
        }
      if ([ss count] == 0)
        continue;
      double total = 0;
      for (NSNumber *w in weights)
        total += [w doubleValue];
      [profiles addObject: [NSDictionary dictionaryWithObjectsAndKeys:
        @"sampled", @"type", t.displayName, @"name", @"milliseconds", @"unit",
        [NSNumber numberWithInt: 0], @"startValue",
        [NSNumber numberWithDouble: total], @"endValue",
        ss, @"samples", weights, @"weights", nil]];
    }
  NSDictionary *root = [NSDictionary dictionaryWithObjectsAndKeys:
    @"https://www.speedscope.app/file-format-schema.json", @"$schema",
    [NSDictionary dictionaryWithObject: frames forKey: @"frames"], @"shared",
    profiles, @"profiles",
    [p.executablePath lastPathComponent] ?: @"trace", @"name",
    @"Performance Dashboard", @"exporter", nil];
  return json_data(root, error);
}

/* Folded stacks.  samples: CPU sample weight per stack.  allocations: total
   allocated bytes per stack (every allocation in the recording, freed or
   not); this is the v0.1.11 meaning and stays the default.  weight "count"
   counts allocations instead of bytes; persistent keeps only allocations
   still alive at the end of the recording. */
+ (BOOL) writeCollapsed: (GSPProcess *)p table: (NSString *)table
                 weight: (NSString *)weight persistent: (BOOL)persistent
                 toSink: (GSPSink *)f error: (NSError **)error
{
  BOOL byCount = [weight isEqual: @"count"];
  if ((weight || persistent) && ![table isEqual: @"allocations"])
    {
      if (error)
        *error = export_error(@"--weight and --persistent apply to collapsed --table allocations");
      return NO;
    }
  if (weight && !byCount && ![weight isEqual: @"bytes"])
    {
      if (error)
        *error = export_error(@"--weight must be bytes or count");
      return NO;
    }
  GSPStackText *text = [[GSPStackText alloc] initWithProcess: p];
  NSMutableDictionary *counts = [NSMutableDictionary dictionary];
  NSMutableDictionary *byStack = [NSMutableDictionary dictionary];
  BOOL any = NO;
  if (table == nil || [table isEqual: @"samples"])
    {
      for (NSUInteger i = 0; i < p.sampleCount; i++)
        {
          const GSPSample *s = &p.samples[i];
          if (!gsp_sample_is_cpu(s->kind))
            continue;
          any = YES;
          NSNumber *key = @(s->stack);
          byStack[key] = @([byStack[key] unsignedLongLongValue] + s->weight);
        }
      if (!any)
        {
          if (error)
            *error = export_error(p.allocationEventCount
              ? @"No CPU samples in this trace; for allocation stacks use --table allocations"
              : @"No CPU samples in this trace; nothing to fold");
          return NO;
        }
    }
  else if ([table isEqual: @"allocations"])
    {
      GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
      for (NSUInteger i = 0; i < a.recordCount; i++)
        {
          const GSPAllocationRecord *r = &a.records[i];
          if (persistent && r->freeTime)   /* still alive at the end of the recording */
            continue;
          NSNumber *key = @(r->stack);
          byStack[key] = @([byStack[key] unsignedLongLongValue] + (byCount ? 1 : r->size));
        }
      for (NSNumber *key in byStack)
        if (has_frames(p, [key unsignedIntValue])) { any = YES; break; }
      if (!any)
        {
          if (error)
            *error = export_error(a.recordCount
              ? @"No allocation stacks in this trace (allocations were recorded without stacks)"
              : @"No allocations in this trace; record with --template Allocations");
          return NO;
        }
    }
  else
    {
      if (error)
        *error = export_error([NSString stringWithFormat:
          @"Unknown table \"%@\" for collapsed; choose samples or allocations", table]);
      return NO;
    }
  for (NSNumber *key in byStack)
    {
      NSString *line = [text folded: [key unsignedIntValue]];
      counts[line] = @([counts[line] unsignedLongLongValue] + [byStack[key] unsignedLongLongValue]);
    }
  for (NSString *k in [[counts allKeys] sortedArrayUsingSelector: @selector(compare:)])
    if (!sink_printf(f, "%s %llu\n", [k UTF8String], [counts[k] unsignedLongLongValue]))
      break;
  return sink_check(f, error);
}

/* CSV rows go straight to the stream as they are produced, so memory does
   not grow with the number of rows and output starts at once. */
+ (BOOL) writeCSV: (GSPTrace *)trace process: (GSPProcess *)p table: (NSString *)table
           toSink: (GSPSink *)f error: (NSError **)error
{
  GSPStackText *text = [[GSPStackText alloc] initWithProcess: p];
  GSPTime origin = [trace startTime];
#define REL(t) ((t) < origin ? -(double)(origin - (t)) / 1e9 : (double)((t) - origin) / 1e9)
  if ([table isEqual: @"samples"])
    {
      BOOL extended = p.blockedWallSamplesEnabled;
      sink_puts(f, extended ? "time,tid,kind,weight,stack,duration_ns,flags,wait_kind,syscall_nr\n"
                            : "time,tid,kind,weight,stack\n");
      for (NSUInteger i = 0; i < p.sampleCount && !f->failed; i++)
        @autoreleasepool
        {
          const GSPSample *s = &p.samples[i];
          GSPSampleMetadata metadata = [p metadataForSample: s];
          const char *kind = s->kind == GSP_SAMPLE_BLOCKED
            ? ((metadata.flags & GSP_BLOCKED_PARTIAL) ? "wall-blocked-partial" : "wall-blocked-full")
            : s->kind == GSP_SAMPLE_WALL ? "wall" : "cpu";
          sink_printf(f, "%.6f,%u,%s,%u,%s", REL(s->time), s->tid, kind, s->weight, [text stack: s->stack]);
          if (extended)
            sink_printf(f, ",%llu,%u,%u,%d", (unsigned long long)metadata.durationNS,
              metadata.flags, metadata.waitKind, metadata.syscallNumber);
          sink_write(f, "\n", 1);
        }
    }
  else if ([table isEqual: @"allocations"])
    {
      sink_puts(f, "time,free_time,address,size,category,tid,responsible\n");
      sink_flush(f);
      GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
      NSMutableArray *categories = [NSMutableArray array];
      for (NSString *name in a.categoryNames)
        [categories addObject: [NSData dataWithBytes: [csv_escape(name) UTF8String]
                                              length: strlen([csv_escape(name) UTF8String]) + 1]];
      for (NSUInteger i = 0; i < a.recordCount && !f->failed; i++)
        @autoreleasepool
        {
          const GSPAllocationRecord *r = &a.records[i];
          sink_printf(f, "%.6f,", REL(r->allocTime));
          if (r->freeTime)
            sink_printf(f, "%.6f", REL(r->freeTime));
          sink_printf(f, ",0x%llx,%llu,%s,%u,%s\n", (unsigned long long)r->address,
            (unsigned long long)r->size, (const char *)[(NSData *)categories[r->category] bytes], r->tid,
            [text responsible: r->stack]);
        }
    }
  else if ([table isEqual: @"signpost-rollup"])
    {
      put(f, @"subsystem,category,name,count,total_ns,mean_ns,p50_ns,p95_ns,max_ns,min_ns,cpu_recorded,cpu_all_ms,cpu_own_ms,allocations_recorded,allocation_count,allocation_bytes,clipped_count,unmatched_begin_count,unmatched_end_count,truncated_count,events_json\n");
      GSPSignpostRollupAnalysis *analysis = [[GSPSignpostRollupAnalysis alloc] initWithTrace: trace
        process: p start: 0 end: 0 threads: nil exclusive: NO];
      for (GSPSignpostRollup *row in analysis.rows)
        {
          NSData *json = [NSJSONSerialization dataWithJSONObject: row.eventCounts options: 0 error: NULL];
          NSString *events = [[NSString alloc] initWithData: json encoding: NSUTF8StringEncoding];
          emit(f, @"%@,%@,%@,%llu,%llu,%.3f,%llu,%llu,%llu,%llu,%d,%@,%@,%d,%@,%@,%llu,%llu,%llu,%llu,%@\n",
            csv_escape(row.subsystem), csv_escape(row.category), csv_escape(row.name),
            (unsigned long long)row.count, (unsigned long long)row.totalNS, row.meanNS,
            (unsigned long long)row.p50NS, (unsigned long long)row.p95NS,
            (unsigned long long)row.maxNS, (unsigned long long)row.minNS, analysis.cpuRecorded,
            analysis.cpuRecorded ? [NSString stringWithFormat: @"%.3f", row.cpuAllMilliseconds] : @"",
            analysis.cpuRecorded ? [NSString stringWithFormat: @"%.3f", row.cpuOwnMilliseconds] : @"", analysis.allocationsRecorded,
            analysis.allocationsRecorded ? [NSString stringWithFormat: @"%llu", (unsigned long long)row.allocationCount] : @"",
            analysis.allocationsRecorded ? [NSString stringWithFormat: @"%llu", (unsigned long long)row.allocationBytes] : @"",
            (unsigned long long)row.clippedCount, (unsigned long long)row.truncatedCount,
            (unsigned long long)row.unmatchedEndCount, (unsigned long long)row.truncatedCount, csv_escape(events ?: @"{}"));
        }
    }
  else if ([table isEqual: @"signposts"])
    {
      put(f, @"start,duration,name,subsystem,category,id,event,begin_message,end_message\n");
      for (GSPSignpost *s in p.signposts)
        emit(f, @"%.6f,%.6f,%@,%@,%@,%llu,%d,%@,%@\n",
          [trace relativeTime: s.beginTime], (double)s.duration / 1e9,
          csv_escape(s.name), csv_escape(s.subsystem), csv_escape(s.category),
          (unsigned long long)s.signpostID, s.isEvent,
          csv_escape(s.beginMessage), csv_escape(s.endMessage));
    }
  else if ([table isEqual: @"hangs"])
    {
      GSPHangAnalysis *h = [[GSPHangAnalysis alloc] initWithProcess: p thresholdSeconds: 0.25];
      /* The first four columns as before; then the hang's number (the key
         of the hang-functions table), its busy main-thread samples, whether
         a breakdown was recorded, and its call-tree thread and range.  */
      put(f, @"start,duration,severity,stack,hang,samples,breakdown,thread,range_from,range_to\n");
      NSUInteger number = 0;
      for (GSPHang *hang in h.hangs)
        {
          GSPHangBreakdown *bd = [h breakdownForHang: hang inTrace: trace];
          emit(f, @"%.6f,%.6f,%@,%@,%lu,%llu,%@,%u,%.6f,%.6f\n", [trace relativeTime: hang.startTime],
            hang.duration, hang.severityName,
            csv_escape([symbol_names(p, hang.representativeStack, NO)
                         componentsJoinedByString: @" <- "]),
            (unsigned long)++number, (unsigned long long)bd.sampleCount,
            bd.sampleCount ? @"recorded" : @"not recorded", bd.thread, bd.rangeFrom, bd.rangeTo);
        }
    }
  else if ([table isEqual: @"hang-functions"])
    {
      /* Every function of every hang's breakdown, one row each: its share of
         the hang's samples by self and by total weight, and its rank in each
         list (total_rank is empty for a caller common to every sample).  A
         hang with no recorded breakdown has no rows.  */
      GSPHangAnalysis *h = [[GSPHangAnalysis alloc] initWithProcess: p thresholdSeconds: 0.25];
      put(f, @"hang,hang_start,function,image,self_samples,self_pct,total_samples,total_pct,self_rank,total_rank\n");
      NSUInteger number = 0;
      for (GSPHang *hang in h.hangs)
        {
          number++;
          GSPHangBreakdown *bd = [h breakdownForHang: hang inTrace: trace];
          NSMapTable *totalRank = [NSMapTable strongToStrongObjectsMapTable];
          NSUInteger r = 0;
          for (GSPCallTreeNode *n in bd.byTotal)
            [totalRank setObject: [NSNumber numberWithUnsignedInteger: ++r] forKey: n];
          r = 0;
          for (GSPCallTreeNode *n in bd.bySelf)
            {
              NSNumber *tr = [totalRank objectForKey: n];
              emit(f, @"%lu,%.6f,%@,%@,%llu,%.3f,%llu,%.3f,%lu,%@\n", (unsigned long)number,
                [trace relativeTime: hang.startTime], csv_escape(n.name), csv_escape(n.imageName ?: @""),
                (unsigned long long)n.selfWeight, 100.0 * [bd shareOfWeight: n.selfWeight],
                (unsigned long long)n.totalWeight, 100.0 * [bd shareOfWeight: n.totalWeight],
                (unsigned long)++r, tr ? [tr stringValue] : @"");
            }
        }
    }
  else if ([table isEqual: @"leaks"])
    {
      put(f, @"snapshot,address,size,category,responsible\n");
      for (GSPLeakSnapshot *snap in p.leakSnapshots)
        for (GSPLeak *l in snap.leaks)
          {
            NSArray *names = symbol_names(p, l.stack, NO);
            emit(f, @"%u,0x%llx,%llu,%@,%@\n", snap.ordinal,
              (unsigned long long)l.address, (unsigned long long)l.size,
              csv_escape(l.className ?: [GSPAllocationAnalysis mallocCategoryNameForSize: l.size]),
              csv_escape([names count] ? [names objectAtIndex: 0] : @""));
          }
    }
  else if ([table isEqual: @"io"])
    {
      GSPIOAnalysis *io = [[GSPIOAnalysis alloc] initWithProcess: p];
      put(f, @"time,duration,operation,result,name,network,tid,responsible\n");
      for (NSUInteger i = 0; i < p.ioEventCount; i++)
        {
          const GSPIOEvent *e = &p.ioEvents[i];
          NSArray *names = symbol_names(p, e->stack, NO);
          emit(f, @"%.6f,%.9f,%@,%lld,%@,%d,%u,%@\n", [trace relativeTime: e->time],
            e->duration / 1e9, [GSPIOAnalysis operationName: e->op], (long long)e->result,
            csv_escape([io nameOfEvent: i]), [io isNetworkEvent: i], e->tid,
            csv_escape([names count] ? [names objectAtIndex: 0] : @""));
        }
    }
  else if ([table isEqual: @"logs"])
    {
      put(f, @"time,tid,level,subsystem,category,message\n");
      for (GSPLogMessage *m in p.logMessages)
        emit(f, @"%.6f,%u,%d,%@,%@,%@\n", [trace relativeTime: m.time],
          m.tid, m.level, csv_escape(m.subsystem), csv_escape(m.category),
          csv_escape(m.message));
    }
  else
    {
      if (error)
        *error = export_error([NSString stringWithFormat:
          @"Unknown table \"%@\"; choose one of: %@", table,
          [[self csvTables] componentsJoinedByString: @", "]]);
      return NO;
    }
#undef REL
  return sink_check(f, error);
}

+ (BOOL) writeAllocationStacks: (GSPTrace *)trace process: (GSPProcess *)process
                        weight: (NSString *)weight persistent: (BOOL)persistent
                      toStream: (FILE *)stream error: (NSError **)error
{
  GSPSink sink = { stream, nil, NO, 0 };
  return [self writeCollapsed: process ?: trace.targetProcess table: @"allocations"
                       weight: weight persistent: persistent toSink: &sink error: error];
}

+ (BOOL) writeTrace: (GSPTrace *)trace process: (GSPProcess *)process
             format: (NSString *)format table: (NSString *)table
           toStream: (FILE *)stream error: (NSError **)error
{
  return [self writeTrace: trace process: process format: format table: table
                  options: 0 toStream: stream error: error];
}

+ (BOOL) writeTrace: (GSPTrace *)trace process: (GSPProcess *)process
             format: (NSString *)format table: (NSString *)table
            options: (GSPExportOptions)options
           toStream: (FILE *)stream error: (NSError **)error
{
  if (process == nil)
    process = trace.targetProcess;
  if ([format isEqual: @"collapsed"] || [format isEqual: @"csv"])
    {
      GSPSink sink = { stream, nil, NO, 0 };
      return [self writeTables: trace process: process format: format table: table
                        toSink: &sink error: error];
    }
  NSData *d = [self exportTrace: trace process: process format: format table: table
                         options: options error: error];
  if (d == nil)
    return NO;
  if (fwrite([d bytes], 1, [d length], stream) != [d length])
    {
      if (error)
        *error = export_error([NSString stringWithFormat: @"write failed: %s", strerror(errno)]);
      return NO;
    }
  return YES;
}

/* csv and collapsed, the formats written as they are produced. */
+ (BOOL) writeTables: (GSPTrace *)trace process: (GSPProcess *)process
              format: (NSString *)format table: (NSString *)table
              toSink: (GSPSink *)sink error: (NSError **)error
{
  if ([format isEqual: @"collapsed"])
    return [self writeCollapsed: process table: table weight: nil persistent: NO
                         toSink: sink error: error];
  return [self writeCSV: trace process: process table: table ?: @"samples" toSink: sink error: error];
}

+ (NSData *) exportTrace: (GSPTrace *)trace process: (GSPProcess *)process
                  format: (NSString *)format table: (NSString *)table
                   error: (NSError **)error
{
  return [self exportTrace: trace process: process format: format table: table
                   options: 0 error: error];
}

+ (NSData *) exportTrace: (GSPTrace *)trace process: (GSPProcess *)process
                  format: (NSString *)format table: (NSString *)table
                 options: (GSPExportOptions)options error: (NSError **)error
{
  if (process == nil)
    process = trace.targetProcess;
  if ([format isEqual: @"json"])
    return json_data([self summaryOfTrace: trace process: process options: options], error);
  if ([format isEqual: @"chrome"] || [format isEqual: @"perfetto"])
    return [self chromeTrace: trace process: process error: error];
  if ([format isEqual: @"speedscope"])
    return [self speedscope: trace process: process error: error];
  if ([format isEqual: @"collapsed"] || [format isEqual: @"csv"])
    {
      NSMutableData *d = [NSMutableData data];
      GSPSink sink = { NULL, d, NO, 0 };
      if (![self writeTables: trace process: process format: format table: table
                      toSink: &sink error: error])
        return nil;
      return d;
    }
  if (error)
    *error = export_error([NSString stringWithFormat:
      @"Unknown format \"%@\"; choose one of: %@", format,
      [[self formats] componentsJoinedByString: @", "]]);
  return nil;
}

@end
