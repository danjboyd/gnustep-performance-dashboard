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

void
GSPResultSHA256Init(GSPResultSHA256 *c)
{
  static const uint32_t iv[8] = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
  memcpy(c->h, iv, sizeof iv);
  c->length = 0;
  c->used = 0;
}

void
GSPResultSHA256Update(GSPResultSHA256 *c, const void *bytes, size_t length)
{
  const uint8_t *p = bytes;
  c->length += length;
  if (c->used)
    {
      size_t take = 64 - c->used < length ? 64 - c->used : length;
      memcpy(c->block + c->used, p, take);
      c->used += take; p += take; length -= take;
      if (c->used < 64)
        return;
      sha256_block(c->h, c->block);
      c->used = 0;
    }
  for (; length >= 64; p += 64, length -= 64)
    sha256_block(c->h, p);
  memcpy(c->block, p, length);
  c->used = length;
}

void
GSPResultSHA256Final(GSPResultSHA256 *c, uint8_t digest[32])
{
  uint64_t bits = c->length * 8;
  uint8_t pad[72] = { 0x80 };
  size_t n = c->used < 56 ? 56 - c->used : 120 - c->used;
  for (int b = 0; b < 8; b++)
    pad[n + b] = (uint8_t)(bits >> (56 - 8 * b));
  GSPResultSHA256Update(c, pad, n + 8);
  for (int j = 0; j < 8; j++)
    for (int b = 0; b < 4; b++)
      digest[4 * j + b] = (uint8_t)(c->h[j] >> (24 - 8 * b));
}

static NSString *
hex32(const uint8_t d[32])
{
  char s[65];
  for (int i = 0; i < 32; i++)
    snprintf(s + 2 * i, 3, "%02x", d[i]);
  return [NSString stringWithUTF8String: s];
}

NSString *
GSPResultSHA256Hex(NSData *data)
{
  GSPResultSHA256 c;
  uint8_t d[32];
  GSPResultSHA256Init(&c);
  GSPResultSHA256Update(&c, [data bytes], [data length]);
  GSPResultSHA256Final(&c, d);
  return hex32(d);
}

/* --- the line stream ---------------------------------------------------- */

typedef void (*sink_fn)(void *context, const char *bytes, size_t length);

typedef struct
{
  BOOL sorted;
  GSPResultSHA256 total;
  sink_fn sink;
  void *context;
  uint64_t count;        /* lines in the current section */
  uint8_t sum[32];       /* sorted: big-endian sum of line digests */
} emitter;

/* Every byte of the text goes through here: into the hash and the sink.  */
static void
out(emitter *e, const char *bytes, size_t length)
{
  GSPResultSHA256Update(&e->total, bytes, length);
  if (e->sink)
    e->sink(e->context, bytes, length);
}

static void
out_line(emitter *e, NSString *line)
{
  const char *u = [line UTF8String];
  out(e, u, strlen(u));
  out(e, "\n", 1);
}

static void
begin(emitter *e)
{
  e->count = 0;
  memset(e->sum, 0, sizeof e->sum);
}

static void
line(emitter *e, NSString *text)
{
  e->count++;
  if (!e->sorted)
    {
      out_line(e, text);
      return;
    }
  const char *u = [text UTF8String];
  GSPResultSHA256 c;
  uint8_t d[32];
  GSPResultSHA256Init(&c);
  GSPResultSHA256Update(&c, u, strlen(u));
  GSPResultSHA256Final(&c, d);
  unsigned carry = 0;
  for (int i = 31; i >= 0; i--)
    {
      carry += e->sum[i] + d[i];
      e->sum[i] = (uint8_t)carry;
      carry >>= 8;
    }
}

static void
end(emitter *e, NSString *name)
{
  if (e->sorted)
    out_line(e, [NSString stringWithFormat: @"section %@ count=%llu sum=%@", name,
                   (unsigned long long)e->count, hex32(e->sum)]);
  else
    out_line(e, [NSString stringWithFormat: @"end %@ count=%llu", name, (unsigned long long)e->count]);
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

/* Each line's temporaries are released before the next, so a section of
   any length holds only one line's strings.  */
#define LINE(e, ...) do { @autoreleasepool { line((e), [NSString stringWithFormat: __VA_ARGS__]); } } while (0)

static void
process_text(emitter *e, GSPTrace *trace, GSPProcess *p)
{
  GSPStackTable *st = p.stacks;
  @autoreleasepool
    {
      out_line(e, [NSString stringWithFormat:
         @"process pid=%d ppid=%d executable=%@ start=%llu end=%llu clean=%d dropped=%llu",
         p.pid, p.ppid, q(p.executablePath), (unsigned long long)p.startTime,
         (unsigned long long)p.endTime, p.finishedCleanly ? 1 : 0, (unsigned long long)p.droppedSamples]);
    }

  begin(e);
  for (GSPThreadInfo *t in [p sortedThreads])
    LINE(e, @"thread tid=%u name=%@ main=%d start=%llu end=%llu",
         t.tid, q(t.name), t.isMain ? 1 : 0, (unsigned long long)t.startTime, (unsigned long long)t.endTime);
  end(e, @"threads");

  begin(e);
  const GSPAllocationEvent *a = p.allocationEvents;
  for (NSUInteger i = 0; i < p.allocationEventCount; i++)
    LINE(e, @"alloc time=%llu address=0x%llx size=%llu old=0x%llx tid=%u free=%d frames=%@",
         (unsigned long long)a[i].time, (unsigned long long)a[i].address,
         (unsigned long long)a[i].size, (unsigned long long)[p reallocSourceOfAllocationEvent: i], a[i].tid,
         a[i].isFree ? 1 : 0, frames(st, a[i].stack));
  end(e, @"allocations");

  begin(e);
  const GSPTagEvent *g = p.tagEvents;
  for (NSUInteger i = 0; i < p.tagEventCount; i++)
    LINE(e, @"tag time=%llu address=0x%llx class=%@",
         (unsigned long long)g[i].time, (unsigned long long)g[i].address,
         q([p stringForID: g[i].className]));
  end(e, @"tags");

  begin(e);
  const GSPRefCountEvent *r = p.refCountEvents;
  for (NSUInteger i = 0; i < p.refCountEventCount; i++)
    LINE(e, @"refcount time=%llu address=0x%llx tid=%u kind=%d count=%d frames=%@",
         (unsigned long long)r[i].time, (unsigned long long)r[i].address, r[i].tid,
         r[i].kind, r[i].refcount, frames(st, r[i].stack));
  end(e, @"refcounts");

  begin(e);
  const GSPIOEvent *io = p.ioEvents;
  for (NSUInteger i = 0; i < p.ioEventCount; i++)
    LINE(e, @"io time=%llu duration=%llu result=%lld fd=%d name=%@ tid=%u op=%u flags=%u frames=%@",
         (unsigned long long)io[i].time, (unsigned long long)io[i].duration,
         (long long)io[i].result, io[i].fd, io[i].name ? q([p stringForID: io[i].name]) : @"null",
         io[i].tid, io[i].op, io[i].flags, frames(st, io[i].stack));
  end(e, @"io");

  begin(e);
  const GSPSample *sm = p.samples;
  for (NSUInteger i = 0; i < p.sampleCount; i++)
    {
      GSPSampleMetadata md = [p metadataForSample: &sm[i]];
      LINE(e, @"sample time=%llu tid=%u kind=%u weight=%u duration=%llu flags=%u wait=%u syscall=%d frames=%@",
           (unsigned long long)sm[i].time, sm[i].tid, sm[i].kind, sm[i].weight,
           (unsigned long long)md.durationNS, md.flags, md.waitKind, md.syscallNumber,
           frames(st, sm[i].stack));
    }
  end(e, @"samples");

  begin(e);
  const GSPThreadStateEvent *ts = p.threadStates;
  for (NSUInteger i = 0; i < p.threadStateCount; i++)
    LINE(e, @"state time=%llu first=%llu tid=%u polls=%u state=%u",
         (unsigned long long)ts[i].time, (unsigned long long)ts[i].firstTime, ts[i].tid,
         ts[i].polls, ts[i].state);
  end(e, @"thread-states");

  begin(e);
  for (GSPSignpost *sp in p.signposts)
    LINE(e, @"signpost subsystem=%@ category=%@ name=%@ id=%llu tid=%u begin=%llu end=%llu event=%d open=%d begin-message=%@ end-message=%@",
         q(sp.subsystem), q(sp.category), q(sp.name), (unsigned long long)sp.signpostID, sp.tid,
         (unsigned long long)sp.beginTime, (unsigned long long)sp.endTime, sp.isEvent ? 1 : 0,
         sp.isOpen ? 1 : 0, q(sp.beginMessage), q(sp.endMessage));
  end(e, @"signposts");

  begin(e);
  for (GSPLogMessage *m in p.logMessages)
    LINE(e, @"log time=%llu tid=%u level=%d subsystem=%@ category=%@ message=%@",
         (unsigned long long)m.time, m.tid, m.level, q(m.subsystem), q(m.category), q(m.message));
  end(e, @"logs");

  begin(e);
  for (GSPZombieEvent *z in p.zombies)
    LINE(e, @"zombie time=%llu tid=%u address=0x%llx selector=%@ class=%@ frames=%@",
         (unsigned long long)z.time, z.tid, (unsigned long long)z.address, q(z.selector),
         q(z.className), frames(st, z.stack));
  end(e, @"zombies");

  begin(e);
  for (GSPLeakSnapshot *s in p.leakSnapshots)
    {
      LINE(e, @"leak-snapshot ordinal=%u time=%llu live-count=%llu live-bytes=%llu leaked-bytes=%llu leaks=%lu",
           s.ordinal, (unsigned long long)s.time, (unsigned long long)s.liveCount,
           (unsigned long long)s.liveBytes, (unsigned long long)s.leakedBytes,
           (unsigned long)[s.leaks count]);
      for (GSPLeak *k in s.leaks)
        LINE(e, @"leak ordinal=%u address=0x%llx size=%llu class=%@ frames=%@",
             s.ordinal, (unsigned long long)k.address, (unsigned long long)k.size,
             q(k.className), frames(st, k.stack));
    }
  end(e, @"leak-snapshots");

  /* Derived results.  */
  @autoreleasepool
    {
      begin(e);
      GSPAllocationAnalysis *an = [[GSPAllocationAnalysis alloc] initWithProcess: p];
      NSArray *names = an.categoryNames;
      for (NSUInteger i = 0; i < an.recordCount; i++)
        {
          const GSPAllocationRecord *rec = &an.records[i];
          LINE(e, @"allocation alloc=%llu free=%llu address=0x%llx size=%llu tid=%u category=%@ frames=%@",
               (unsigned long long)rec->allocTime, (unsigned long long)rec->freeTime,
               (unsigned long long)rec->address, (unsigned long long)rec->size, rec->tid,
               q(rec->category < [names count] ? names[rec->category] : nil), frames(st, rec->stack));
        }
      LINE(e, @"allocation-peak live-bytes=%llu", (unsigned long long)an.peakLiveBytes);
      end(e, @"allocation-analysis");
    }

  @autoreleasepool
    {
      begin(e);
      /* NSNumber tid -> wait category -> NSNumber nanoseconds.  */
      NSDictionary *blocked = GSPBlockedTimeByWait(trace, p);
      for (NSNumber *tid in [[blocked allKeys] sortedArrayUsingSelector: @selector(compare:)])
        {
          NSDictionary *row = blocked[tid];
          for (NSString *wait in [[row allKeys] sortedArrayUsingFunction: literal_order context: NULL])
            LINE(e, @"blocked tid=%u wait=%@ ns=%llu",
                 [tid unsignedIntValue], q(wait), [row[wait] unsignedLongLongValue]);
        }
      end(e, @"blocked-by-wait");
    }
}

static NSString *
emit(GSPTrace *trace, BOOL sorted, sink_fn sink, void *context)
{
  emitter e = { .sorted = sorted, .sink = sink, .context = context };
  GSPResultSHA256Init(&e.total);
  out_line(&e, sorted ? @"gsp-result 2 sorted" : @"gsp-result 2");
  out_line(&e, [NSString stringWithFormat: @"trace processes=%lu target=%d",
                  (unsigned long)[trace.processes count], trace.targetProcess.pid]);
  for (GSPProcess *p in [trace.processes sortedArrayUsingFunction: pid_order context: NULL])
    process_text(&e, trace, p);
  uint8_t d[32];
  GSPResultSHA256Final(&e.total, d);
  return hex32(d);
}

static void
file_sink(void *context, const char *bytes, size_t length)
{
  fwrite(bytes, 1, length, (FILE *)context);
}

static void
string_sink(void *context, const char *bytes, size_t length)
{
  [(__bridge NSMutableData *)context appendBytes: bytes length: length];
}

NSString *
GSPResultWrite(GSPTrace *trace, BOOL sorted, FILE *text)
{
  return emit(trace, sorted, text ? file_sink : NULL, text);
}

NSString *
GSPResultHash(GSPTrace *trace, BOOL sorted)
{
  return emit(trace, sorted, NULL, NULL);
}

NSString *
GSPResultText(GSPTrace *trace, BOOL sorted)
{
  NSMutableData *d = [NSMutableData data];
  emit(trace, sorted, string_sink, (__bridge void *)d);
  return [[NSString alloc] initWithData: d encoding: NSUTF8StringEncoding];
}

void
GSPResultDecodeOnly(GSPTrace *trace)
{
  for (GSPProcess *p in trace.processes)
    @autoreleasepool
      {
        GSPAllocationAnalysis *an = [[GSPAllocationAnalysis alloc] initWithProcess: p];
        (void)an.recordCount;
        (void)GSPBlockedTimeByWait(trace, p);
      }
}
