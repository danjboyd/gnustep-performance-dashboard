/* See GSPResultHash.h.  */
#import "GSPResultHash.h"
#import <GSPerformance/GSPerformance.h>

/* --- SHA-256 (FIPS 180-4), small and self-contained ------------------ */

static const uint32_t K[64] = {
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
};

#define ROR(x, n) (((x) >> (n)) | ((x) << (32 - (n))))

static void
sha256_block(uint32_t h[8], const uint8_t *p)
{
  uint32_t w[64];
  for (int i = 0; i < 16; i++)
    w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16
      | (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
  for (int i = 16; i < 64; i++)
    {
      uint32_t s0 = ROR(w[i - 15], 7) ^ ROR(w[i - 15], 18) ^ (w[i - 15] >> 3);
      uint32_t s1 = ROR(w[i - 2], 17) ^ ROR(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
  uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], k = h[7];
  for (int i = 0; i < 64; i++)
    {
      uint32_t t1 = k + (ROR(e, 6) ^ ROR(e, 11) ^ ROR(e, 25)) + ((e & f) ^ (~e & g)) + K[i] + w[i];
      uint32_t t2 = (ROR(a, 2) ^ ROR(a, 13) ^ ROR(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
      k = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    }
  h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += k;
}

NSString *
GSPResultSHA256Hex(NSData *data)
{
  uint32_t h[8] = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
  const uint8_t *p = [data bytes];
  uint64_t n = [data length], i = 0;
  for (; n - i >= 64; i += 64)
    sha256_block(h, p + i);
  uint8_t tail[128] = { 0 };
  uint64_t rest = n - i;
  memcpy(tail, p + i, rest);
  tail[rest] = 0x80;
  uint64_t len = rest < 56 ? 64 : 128, bits = n * 8;
  for (int b = 0; b < 8; b++)
    tail[len - 1 - b] = (uint8_t)(bits >> (8 * b));
  sha256_block(h, tail);
  if (len == 128)
    sha256_block(h, tail + 64);
  NSMutableString *s = [NSMutableString stringWithCapacity: 64];
  for (int j = 0; j < 8; j++)
    [s appendFormat: @"%08x", h[j]];
  return s;
}

/* --- canonical text --------------------------------------------------- */

/* JSON string escaping; nil is written as null.  */
static NSString *
q(NSString *s)
{
  if (s == nil)
    return @"null";
  NSMutableString *o = [NSMutableString stringWithString: @"\""];
  NSUInteger n = [s length];
  for (NSUInteger i = 0; i < n; i++)
    {
      unichar c = [s characterAtIndex: i];
      if (c == '"' || c == '\\')
        [o appendFormat: @"\\%C", c];
      else if (c < 0x20)
        [o appendFormat: @"\\u%04x", c];
      else
        [o appendFormat: @"%C", c];
    }
  [o appendString: @"\""];
  return o;
}

static NSString *
frames(GSPStackTable *stacks, uint32_t stack)
{
  NSUInteger n = 0;
  const uint64_t *f = stack ? [stacks framesForStack: stack count: &n] : NULL;
  NSMutableString *s = [NSMutableString stringWithString: @"["];
  for (NSUInteger i = 0; i < n; i++)
    [s appendFormat: i ? @",0x%llx" : @"0x%llx", (unsigned long long)f[i]];
  [s appendString: @"]"];
  return s;
}

static NSInteger
literal_order(id a, id b, void *context)
{
  return [(NSString *)a compare: b options: NSLiteralSearch];
}

static NSInteger
pid_order(id a, id b, void *context)
{
  int x = [(GSPProcess *)a pid], y = [(GSPProcess *)b pid];
  return x < y ? NSOrderedAscending : x > y ? NSOrderedDescending : NSOrderedSame;
}

static void
section(NSMutableString *out, NSString *name, NSMutableArray *lines, BOOL sorted)
{
  if (sorted)
    [lines sortUsingFunction: literal_order context: NULL];
  [out appendFormat: @"section %@ count=%lu\n", name, (unsigned long)[lines count]];
  for (NSString *line in lines)
    {
      [out appendString: line];
      [out appendString: @"\n"];
    }
}

static void
process_text(NSMutableString *out, GSPTrace *trace, GSPProcess *p, BOOL sorted)
{
  GSPStackTable *st = p.stacks;
  [out appendFormat: @"process pid=%d ppid=%d executable=%@ start=%llu end=%llu clean=%d dropped=%llu\n",
     p.pid, p.ppid, q(p.executablePath), (unsigned long long)p.startTime,
     (unsigned long long)p.endTime, p.finishedCleanly ? 1 : 0, (unsigned long long)p.droppedSamples];
  NSMutableArray *l = [NSMutableArray array];

  for (GSPThreadInfo *t in [p sortedThreads])
    [l addObject: [NSString stringWithFormat: @"thread tid=%u name=%@ main=%d start=%llu end=%llu",
       t.tid, q(t.name), t.isMain ? 1 : 0, (unsigned long long)t.startTime, (unsigned long long)t.endTime]];
  section(out, @"threads", l, sorted);

  l = [NSMutableArray array];
  const GSPAllocationEvent *a = p.allocationEvents;
  for (NSUInteger i = 0; i < p.allocationEventCount; i++)
    [l addObject: [NSString stringWithFormat:
       @"alloc time=%llu address=0x%llx size=%llu old=0x%llx tid=%u free=%d frames=%@",
       (unsigned long long)a[i].time, (unsigned long long)a[i].address,
       (unsigned long long)a[i].size, (unsigned long long)a[i].oldAddress, a[i].tid,
       a[i].isFree ? 1 : 0, frames(st, a[i].stack)]];
  section(out, @"allocations", l, sorted);

  l = [NSMutableArray array];
  const GSPTagEvent *g = p.tagEvents;
  for (NSUInteger i = 0; i < p.tagEventCount; i++)
    [l addObject: [NSString stringWithFormat: @"tag time=%llu address=0x%llx class=%@",
       (unsigned long long)g[i].time, (unsigned long long)g[i].address,
       q([p stringForID: g[i].className])]];
  section(out, @"tags", l, sorted);

  l = [NSMutableArray array];
  const GSPRefCountEvent *r = p.refCountEvents;
  for (NSUInteger i = 0; i < p.refCountEventCount; i++)
    [l addObject: [NSString stringWithFormat:
       @"refcount time=%llu address=0x%llx tid=%u kind=%d count=%d frames=%@",
       (unsigned long long)r[i].time, (unsigned long long)r[i].address, r[i].tid,
       r[i].kind, r[i].refcount, frames(st, r[i].stack)]];
  section(out, @"refcounts", l, sorted);

  l = [NSMutableArray array];
  const GSPIOEvent *io = p.ioEvents;
  for (NSUInteger i = 0; i < p.ioEventCount; i++)
    [l addObject: [NSString stringWithFormat:
       @"io time=%llu duration=%llu result=%lld fd=%d name=%@ tid=%u op=%u flags=%u frames=%@",
       (unsigned long long)io[i].time, (unsigned long long)io[i].duration,
       (long long)io[i].result, io[i].fd, io[i].name ? q([p stringForID: io[i].name]) : @"null",
       io[i].tid, io[i].op, io[i].flags, frames(st, io[i].stack)]];
  section(out, @"io", l, sorted);

  l = [NSMutableArray array];
  const GSPSample *sm = p.samples;
  for (NSUInteger i = 0; i < p.sampleCount; i++)
    {
      GSPSampleMetadata md = [p metadataForSample: &sm[i]];
      [l addObject: [NSString stringWithFormat:
         @"sample time=%llu tid=%u kind=%u weight=%u duration=%llu flags=%u wait=%u syscall=%d frames=%@",
         (unsigned long long)sm[i].time, sm[i].tid, sm[i].kind, sm[i].weight,
         (unsigned long long)md.durationNS, md.flags, md.waitKind, md.syscallNumber,
         frames(st, sm[i].stack)]];
    }
  section(out, @"samples", l, sorted);

  l = [NSMutableArray array];
  const GSPThreadStateEvent *ts = p.threadStates;
  for (NSUInteger i = 0; i < p.threadStateCount; i++)
    [l addObject: [NSString stringWithFormat: @"state time=%llu first=%llu tid=%u polls=%u state=%u",
       (unsigned long long)ts[i].time, (unsigned long long)ts[i].firstTime, ts[i].tid,
       ts[i].polls, ts[i].state]];
  section(out, @"thread-states", l, sorted);

  l = [NSMutableArray array];
  for (GSPSignpost *sp in p.signposts)
    [l addObject: [NSString stringWithFormat:
       @"signpost subsystem=%@ category=%@ name=%@ id=%llu tid=%u begin=%llu end=%llu event=%d open=%d begin-message=%@ end-message=%@",
       q(sp.subsystem), q(sp.category), q(sp.name), (unsigned long long)sp.signpostID, sp.tid,
       (unsigned long long)sp.beginTime, (unsigned long long)sp.endTime, sp.isEvent ? 1 : 0,
       sp.isOpen ? 1 : 0, q(sp.beginMessage), q(sp.endMessage)]];
  section(out, @"signposts", l, sorted);

  l = [NSMutableArray array];
  for (GSPLogMessage *m in p.logMessages)
    [l addObject: [NSString stringWithFormat: @"log time=%llu tid=%u level=%d subsystem=%@ category=%@ message=%@",
       (unsigned long long)m.time, m.tid, m.level, q(m.subsystem), q(m.category), q(m.message)]];
  section(out, @"logs", l, sorted);

  l = [NSMutableArray array];
  for (GSPZombieEvent *z in p.zombies)
    [l addObject: [NSString stringWithFormat: @"zombie time=%llu tid=%u address=0x%llx selector=%@ class=%@ frames=%@",
       (unsigned long long)z.time, z.tid, (unsigned long long)z.address, q(z.selector),
       q(z.className), frames(st, z.stack)]];
  section(out, @"zombies", l, sorted);

  l = [NSMutableArray array];
  for (GSPLeakSnapshot *s in p.leakSnapshots)
    {
      [l addObject: [NSString stringWithFormat:
         @"leak-snapshot ordinal=%u time=%llu live-count=%llu live-bytes=%llu leaked-bytes=%llu leaks=%lu",
         s.ordinal, (unsigned long long)s.time, (unsigned long long)s.liveCount,
         (unsigned long long)s.liveBytes, (unsigned long long)s.leakedBytes,
         (unsigned long)[s.leaks count]]];
      for (GSPLeak *k in s.leaks)
        [l addObject: [NSString stringWithFormat: @"leak ordinal=%u address=0x%llx size=%llu class=%@ frames=%@",
           s.ordinal, (unsigned long long)k.address, (unsigned long long)k.size,
           q(k.className), frames(st, k.stack)]];
    }
  section(out, @"leak-snapshots", l, sorted);

  /* Derived results.  */
  l = [NSMutableArray array];
  GSPAllocationAnalysis *an = [[GSPAllocationAnalysis alloc] initWithProcess: p];
  NSArray *names = an.categoryNames;
  for (NSUInteger i = 0; i < an.recordCount; i++)
    {
      const GSPAllocationRecord *rec = &an.records[i];
      [l addObject: [NSString stringWithFormat:
         @"allocation alloc=%llu free=%llu address=0x%llx size=%llu tid=%u category=%@ frames=%@",
         (unsigned long long)rec->allocTime, (unsigned long long)rec->freeTime,
         (unsigned long long)rec->address, (unsigned long long)rec->size, rec->tid,
         q(rec->category < [names count] ? names[rec->category] : nil), frames(st, rec->stack)]];
    }
  [l addObject: [NSString stringWithFormat: @"allocation-peak live-bytes=%llu",
     (unsigned long long)an.peakLiveBytes]];
  section(out, @"allocation-analysis", l, sorted);

  l = [NSMutableArray array];
  NSDictionary *blocked = GSPBlockedTimeByWait(trace, p);
  /* NSNumber tid -> wait category -> NSNumber nanoseconds.  */
  for (NSNumber *tid in [[blocked allKeys] sortedArrayUsingSelector: @selector(compare:)])
    {
      NSDictionary *row = blocked[tid];
      for (NSString *wait in [[row allKeys] sortedArrayUsingFunction: literal_order context: NULL])
        [l addObject: [NSString stringWithFormat: @"blocked tid=%u wait=%@ ns=%llu",
           [tid unsignedIntValue], q(wait), [row[wait] unsignedLongLongValue]]];
    }
  section(out, @"blocked-by-wait", l, sorted);
}

NSString *
GSPResultText(GSPTrace *trace, BOOL sorted)
{
  NSMutableString *out = [NSMutableString stringWithString: @"gsp-result 1\n"];
  [out appendFormat: @"trace processes=%lu target=%d\n", (unsigned long)[trace.processes count],
     trace.targetProcess.pid];
  NSArray *processes = [trace.processes sortedArrayUsingFunction: pid_order context: NULL];
  for (GSPProcess *p in processes)
    process_text(out, trace, p, sorted);
  return out;
}

NSString *
GSPResultHash(GSPTrace *trace, BOOL sorted)
{
  return GSPResultSHA256Hex([GSPResultText(trace, sorted) dataUsingEncoding: NSUTF8StringEncoding]);
}
