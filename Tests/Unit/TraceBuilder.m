#import "TraceBuilder.h"

@implementation TraceBuilder
{
  NSMutableData *_data;
  int _pid;
  uint64_t _start;
}

- (instancetype) initWithPID: (int)pid
{
  if ((self = [super init]) != nil)
    {
      gsp_file_header h;
      _pid = pid;
      _start = 1000000000ull;
      memset(&h, 0, sizeof(h));
      memcpy(h.magic, GSP_MAGIC, 8);
      h.version = GSP_FORMAT_VERSION;
      h.header_size = sizeof(h);
      h.pid = (uint32_t)pid;
      h.start_ns = _start;
      h.pointer_size = 8;
      h.flags = GSP_STREAM_FROM_AGENT;
      h.sample_interval_us = 1000;
      h.wall_interval_us = 10000;
      strcpy(h.exe, "/usr/bin/synthetic");
      _data = [NSMutableData dataWithBytes: &h length: sizeof(h)];
    }
  return self;
}

- (void) stateAt: (uint64_t)t first: (uint64_t)first tid: (uint32_t)tid state: (uint32_t)state polls: (uint32_t)polls
{
  ((gsp_file_header *)[_data mutableBytes])->thread_state_interval_us = 10000;
  gsp_thread_state_payload payload = { first, polls, 0 };
  [self record: GSP_REC_THREAD_STATE aux: state time: t tid: tid
             a: &payload alen: sizeof(payload) b: NULL blen: 0];
}

- (void) blockedAt: (uint64_t)t tid: (uint32_t)tid payload: (gsp_blocked_payload)payload
{
  ((gsp_file_header *)[_data mutableBytes])->flags |= GSP_STREAM_BLOCKED_STACKS;
  [self record: GSP_REC_BLOCKED_SAMPLE aux: 0 time: t tid: tid
             a: &payload alen: sizeof(payload) b: NULL blen: 0];
}

- (void) legacyHeader
{
  gsp_file_header *header = [_data mutableBytes];
  header->header_size = GSP_FILE_HEADER_V1_SIZE;
  [_data replaceBytesInRange: NSMakeRange(GSP_FILE_HEADER_V1_SIZE,
    sizeof(*header) - GSP_FILE_HEADER_V1_SIZE) withBytes: NULL length: 0];
}

- (uint64_t) start { return _start; }
- (NSData *) data { return [_data copy]; }

- (void) diagnosticAt: (uint64_t)t message: (const char *)message
{
  [self record: GSP_REC_DIAGNOSTIC aux: GSP_DIAGNOSTIC_LEAK_SCAN_UNAVAILABLE
          time: t tid: 0 a: message alen: strlen(message) + 1 b: NULL blen: 0];
}

- (void) ioAt: (uint64_t)time duration: (uint64_t)duration tid: (uint32_t)tid
{
  gsp_io_payload payload = { 128, duration, 3, 0, 0, 0 };
  [self record: GSP_REC_IO aux: GSP_IO_READ time: time tid: tid
             a: &payload alen: sizeof(payload) b: NULL blen: 0];
}

- (void) dropped: (uint64_t)count
{
  [self record: GSP_REC_DROPPED aux: GSP_REC_SAMPLE time: _start tid: 0
             a: &count alen: sizeof(count) b: NULL blen: 0];
}

- (void) record: (uint16_t)type flags: (uint16_t)flags aux: (uint32_t)aux time: (uint64_t)t
            tid: (uint32_t)tid a: (const void *)a alen: (size_t)alen b: (const void *)b
           blen: (size_t)blen
{
  static const uint8_t zeros[8];
  size_t raw = sizeof(gsp_record) + alen + blen;
  size_t total = GSP_RECORD_ALIGN(raw);
  gsp_record h = { type, flags, (uint32_t)total, t, tid, aux };
  [_data appendBytes: &h length: sizeof(h)];
  if (alen)
    [_data appendBytes: a length: alen];
  if (blen)
    [_data appendBytes: b length: blen];
  [_data appendBytes: zeros length: total - raw];
}

- (void) record: (uint16_t)type aux: (uint32_t)aux time: (uint64_t)t tid: (uint32_t)tid
              a: (const void *)a alen: (size_t)alen b: (const void *)b blen: (size_t)blen
{
  [self record: type flags: 0 aux: aux time: t tid: tid a: a alen: alen b: b blen: blen];
}

- (void) image: (const char *)path base: (uint64_t)base start: (uint64_t)start end: (uint64_t)end
{
  gsp_image_payload image = { base, start, end };
  [self record: GSP_REC_IMAGE aux: 0 time: _start tid: (uint32_t)_pid
             a: &image alen: sizeof(image) b: path blen: strlen(path) + 1];
}

- (void) image: (const char *)path base: (uint64_t)base start: (uint64_t)start end: (uint64_t)end buildID: (NSData *)identifier
{
  gsp_image_payload image = { base, start, end };
  NSMutableData *tail = [NSMutableData dataWithBytes: path length: strlen(path) + 1];
  gsp_image_build_id id = { GSP_IMAGE_BUILD_ID_MAGIC, 1, (uint16_t)identifier.length };
  [tail appendBytes: &id length: sizeof(id)];
  [tail appendData: identifier];
  [self record: GSP_REC_IMAGE aux: GSP_IMAGE_BUILD_ID_AUX time: _start tid: (uint32_t)_pid
             a: &image alen: sizeof(image) b: tail.bytes blen: tail.length];
}

- (void) string: (uint32_t)identifier value: (const char *)value
{
  [self record: GSP_REC_STRING aux: identifier time: _start tid: (uint32_t)_pid
             a: value alen: strlen(value) + 1 b: NULL blen: 0];
}

- (void) record: (uint16_t)type payload: (NSData *)payload
{
  [self record: type aux: 0 time: _start tid: (uint32_t)_pid
             a: payload.bytes alen: payload.length b: NULL blen: 0];
}

- (void) name: (uint64_t)address as: (NSString *)name
{
  gsp_method_payload p = { address };
  const char *c = [name UTF8String];
  [self record: GSP_REC_METHOD aux: 0 time: _start tid: 0
             a: &p alen: sizeof(p) b: c blen: strlen(c) + 1];
}

- (void) thread: (uint32_t)tid name: (const char *)name main: (BOOL)isMain at: (uint64_t)t
{
  [self record: GSP_REC_THREAD aux: isMain ? GSP_THREAD_MAIN : 0 time: t tid: tid
             a: name alen: strlen(name) + 1 b: NULL blen: 0];
}

- (void) rename: (uint32_t)tid to: (const char *)name at: (uint64_t)t
{
  [self record: GSP_REC_THREAD_NAME aux: 0 time: t tid: tid
             a: name alen: strlen(name) + 1 b: NULL blen: 0];
}

- (void) stack: (uint32_t)identifier frames: (const uint64_t *)frames count: (unsigned)n
{
  gsp_frames_payload fp = { n, 0, 0 };
  [self record: GSP_REC_STACK aux: identifier time: _start tid: (uint32_t)_pid
             a: &fp alen: sizeof(fp) b: frames blen: n * 8];
}

- (void) sampleAt: (uint64_t)t tid: (uint32_t)tid kind: (uint32_t)kind weight: (uint16_t)w
           frames: (const uint64_t *)frames count: (unsigned)n
{
  [self sampleAt: t tid: tid kind: kind weight: w flags: 0 frames: frames count: n];
}

- (void) sampleAt: (uint64_t)t tid: (uint32_t)tid kind: (uint32_t)kind weight: (uint16_t)w
            flags: (uint16_t)flags frames: (const uint64_t *)frames count: (unsigned)n
{
  gsp_frames_payload fp = { n, 0, w };
  [self record: GSP_REC_SAMPLE flags: flags aux: kind time: t tid: tid
             a: &fp alen: sizeof(fp) b: frames blen: n * 8];
}

- (void) allocatorFallbackStream
{
  ((gsp_file_header *)[_data mutableBytes])->flags |= GSP_STREAM_ALLOCATOR_FALLBACK;
}

- (void) leafCallerStream
{
  ((gsp_file_header *)[_data mutableBytes])->flags |= GSP_STREAM_LR_CALLER;
}

- (void) allocAt: (uint64_t)t address: (uint64_t)a size: (uint64_t)size stack: (uint32_t)stack
{
  [self allocAt: t address: a size: size stack: stack tid: (uint32_t)_pid];
}

- (void) allocAt: (uint64_t)t address: (uint64_t)a size: (uint64_t)size stack: (uint32_t)stack tid: (uint32_t)tid
{
  gsp_alloc_payload p = { a, size, stack, 0, 0 };
  [self record: GSP_REC_ALLOC aux: 0 time: t tid: tid
             a: &p alen: sizeof(p) b: NULL blen: 0];
}

- (void) freeAt: (uint64_t)t address: (uint64_t)a
{
  gsp_free_payload p = { a, 0, 0 };
  [self record: GSP_REC_FREE aux: 0 time: t tid: (uint32_t)_pid
             a: &p alen: sizeof(p) b: NULL blen: 0];
}

- (void) tagAt: (uint64_t)t address: (uint64_t)a classString: (uint32_t)sid
{
  gsp_tag_payload p = { a, sid, 0 };
  [self record: GSP_REC_OBJC_TAG aux: 0 time: t tid: (uint32_t)_pid
             a: &p alen: sizeof(p) b: NULL blen: 0];
}

- (void) signpostAt: (uint64_t)t kind: (uint32_t)kind spid: (uint64_t)spid
               name: (uint32_t)nameID category: (uint32_t)catID message: (const char *)msg
{
  [self signpostAt: t kind: kind spid: spid subsystem: 0 name: nameID category: catID message: msg];
}

- (void) signpostAt: (uint64_t)t kind: (uint32_t)kind spid: (uint64_t)spid
          subsystem: (uint32_t)subsystemID name: (uint32_t)nameID
           category: (uint32_t)catID message: (const char *)msg
{
  gsp_signpost_payload p = { spid, subsystemID, catID, nameID, msg ? (uint32_t)strlen(msg) : 0 };
  [self record: GSP_REC_SIGNPOST aux: kind time: t tid: (uint32_t)_pid
             a: &p alen: sizeof(p) b: msg ? msg : "" blen: msg ? strlen(msg) + 1 : 1];
}

- (void) leakSnapshot: (uint32_t)ordinal at: (uint64_t)t leaks: (NSArray *)leaks
{
  gsp_leak_summary_payload begin = { 100, 4096, 0 };
  uint64_t bytes = 0;
  [self record: GSP_REC_LEAK_BEGIN aux: ordinal time: t tid: 0
             a: &begin alen: sizeof(begin) b: NULL blen: 0];
  for (NSArray *l in leaks)
    {
      gsp_leak_payload p;
      memset(&p, 0, sizeof(p));
      p.address = [[l objectAtIndex: 0] unsignedLongLongValue];
      p.size = [[l objectAtIndex: 1] unsignedLongLongValue];
      p.stack = [[l objectAtIndex: 2] unsignedIntValue];
      p.class_name = [[l objectAtIndex: 3] unsignedIntValue];
      p.snapshot = ordinal;
      bytes += p.size;
      [self record: GSP_REC_LEAK aux: ordinal time: t tid: 0
                 a: &p alen: sizeof(p) b: NULL blen: 0];
    }
  gsp_leak_summary_payload end = { [leaks count], bytes, 1234 };
  [self record: GSP_REC_LEAK_END aux: ordinal time: t tid: 0
             a: &end alen: sizeof(end) b: NULL blen: 0];
}

- (void) end: (uint64_t)t
{
  [self record: GSP_REC_END aux: 0 time: t tid: (uint32_t)_pid a: NULL alen: 0 b: NULL blen: 0];
}

- (void) appendGarbage: (NSUInteger)bytes
{
  gsp_record h = { GSP_REC_SAMPLE, 0, 4096, _start, (uint32_t)_pid, 1 };
  [_data appendBytes: &h length: MIN(bytes, sizeof(h))];
}

- (NSString *) writeBundleNamed: (NSString *)name instruments: (NSArray *)instruments
{
  NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat: @"gsp-unit-%d-%@.gstrace",
     [[NSProcessInfo processInfo] processIdentifier], name]];
  NSFileManager *fm = [NSFileManager defaultManager];
  [fm removeItemAtPath: dir error: NULL];
  [fm createDirectoryAtPath: dir withIntermediateDirectories: YES attributes: nil error: NULL];
  [_data writeToFile: [dir stringByAppendingPathComponent:
    [NSString stringWithFormat: @"events-%d.bin", _pid]] atomically: NO];
  NSDictionary *info = [NSDictionary dictionaryWithObjectsAndKeys:
    @"Synthetic", @"Template", instruments ?: [NSArray array], @"Instruments",
    [NSNumber numberWithInt: _pid], @"TargetPID", nil];
  [info writeToFile: [dir stringByAppendingPathComponent: @"Info.plist"] atomically: NO];
  return dir;
}

@end
