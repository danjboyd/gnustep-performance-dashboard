/* GSPSelectorNamesTests.m - compiled method names from selector references:
   the image-file resolver on synthetic ELF files, the capture-time pool and
   the reader's SELECTOR_IMAGE / SELECTOR_REF handling.  */

#import <XCTest/XCTest.h>
#import <GSPerformance/GSPerformance.h>
#import <GSPerformance/GSPSelectorNames.h>
#import "TraceBuilder.h"
#import "GSPerformance/GSPFileMap.h"

#include <GSPerformance/gsp_format.h>
#include <errno.h>
#include <fcntl.h>
#if !defined(_WIN32)
#include <sys/resource.h>
#endif
#include <sys/stat.h>
#include <unistd.h>

enum
{
  SEL_ADDR = 0x3000, RODATA_ADDR = 0x2000, BSS_ADDR = 0x5000,
  R_RELATIVE = 8, R_64 = 1
};

static void
put16(NSMutableData *d, uint16_t v) { [d appendBytes: (uint8_t[2]){ v, v >> 8 } length: 2]; }
static void
put32(NSMutableData *d, uint32_t v) { put16(d, (uint16_t)v); put16(d, (uint16_t)(v >> 16)); }
static void
put64(NSMutableData *d, uint64_t v) { put32(d, (uint32_t)v); put32(d, (uint32_t)(v >> 32)); }

static NSData *
build_id(uint8_t seed)
{
  uint8_t b[20];
  for (int i = 0; i < 20; i++)
    b[i] = (uint8_t)(seed + i);
  return [NSData dataWithBytes: b length: sizeof(b)];
}

/* A minimal ELF64 LE x86_64 file: .shstrtab, a GNU build-ID note, .rodata
   with the names at RODATA_ADDR, __objc_selectors at SEL_ADDR (one 16-byte
   entry per word in `words`), an optional .rela.dyn and .rel.dyn, and a
   .bss at BSS_ADDR.  relocations: @[@[r_offset, r_info, r_addend], ...].  */
static NSData *
elf_file(uint16_t type, NSData *identifier, NSData *rodata, NSArray *words,
         NSArray *relocations, BOOL withREL)
{
  NSMutableData *shstr = [NSMutableData dataWithBytes: "" length: 1];
  NSMutableArray *sections = [NSMutableArray array];   /* name, type, flags, addr, data, entsize, nobits size */
  void (^add)(const char *, uint32_t, uint64_t, uint64_t, NSData *, uint64_t, uint64_t) =
    ^(const char *name, uint32_t stype, uint64_t flags, uint64_t addr, NSData *data,
      uint64_t entsize, uint64_t nobits) {
      uint32_t nameOffset = (uint32_t)shstr.length;
      [shstr appendBytes: name length: strlen(name) + 1];
      [sections addObject: @[@(nameOffset), @(stype), @(flags), @(addr), data ?: [NSData data],
                             @(entsize), @(nobits)]];
    };
  NSMutableData *note = [NSMutableData data];
  put32(note, 4); put32(note, (uint32_t)identifier.length); put32(note, 3);
  [note appendBytes: "GNU" length: 4];
  [note appendData: identifier];
  while (note.length % 4) [note appendBytes: "" length: 1];
  NSMutableData *selectors = [NSMutableData data];
  for (NSNumber *word in words)
    { put64(selectors, word.unsignedLongLongValue); put64(selectors, 0); }
  NSMutableData *rela = [NSMutableData data];
  for (NSArray *r in relocations)
    {
      put64(rela, [r[0] unsignedLongLongValue]);
      put64(rela, [r[1] unsignedLongLongValue]);
      put64(rela, (uint64_t)[r[2] longLongValue]);
    }
  add(".note.gnu.build-id", 7, 2, 0x1000, note, 0, 0);
  add(".rodata", 1, 2, RODATA_ADDR, rodata, 0, 0);
  add("__objc_selectors", 1, 3, SEL_ADDR, selectors, 0, 0);
  if (relocations)
    add(".rela.dyn", 4, 2, 0, rela, 24, 0);
  if (withREL)
    add(".rel.dyn", 9, 2, 0, [NSMutableData dataWithLength: 16], 16, 0);
  add(".bss", 8, 3, BSS_ADDR, nil, 0, 0x100);
  add(".shstrtab", 3, 0, 0, nil, 0, 0);
  NSUInteger shstrndx = sections.count;   /* last, after the null section */

  NSMutableData *file = [NSMutableData dataWithLength: 64];
  NSMutableArray *offsets = [NSMutableArray array];
  for (NSUInteger i = 0; i < sections.count; i++)
    {
      NSData *data = (i == sections.count - 1) ? shstr : sections[i][4];
      while (file.length % 8) [file appendBytes: "" length: 1];
      [offsets addObject: @(file.length)];
      [file appendData: data];
    }
  while (file.length % 8) [file appendBytes: "" length: 1];
  uint64_t shoff = file.length;
  [file appendData: [NSMutableData dataWithLength: 64]];   /* null section */
  for (NSUInteger i = 0; i < sections.count; i++)
    {
      NSArray *s = sections[i];
      NSData *data = (i == sections.count - 1) ? shstr : s[4];
      uint64_t size = [s[6] unsignedLongLongValue] ?: data.length;
      put32(file, [s[0] unsignedIntValue]); put32(file, [s[1] unsignedIntValue]);
      put64(file, [s[2] unsignedLongLongValue]); put64(file, [s[3] unsignedLongLongValue]);
      put64(file, [offsets[i] unsignedLongLongValue]); put64(file, size);
      put32(file, 0); put32(file, 0); put64(file, 8); put64(file, [s[5] unsignedLongLongValue]);
    }
  uint8_t *h = file.mutableBytes;
  memcpy(h, "\177ELF\2\1\1", 7);
  h[16] = (uint8_t)type; h[18] = 62;
  h[20] = 1;
  for (int i = 0; i < 8; i++) h[40 + i] = (uint8_t)(shoff >> (8 * i));
  h[52] = 64; h[58] = 64;
  h[60] = (uint8_t)(sections.count + 1);
  h[62] = (uint8_t)shstrndx;
  return file;
}

static NSData *
rodata_names(void)
{
  /* "init" at +0, "crunch:" at +5, "fill:" at +13; the section ends at +19 */
  static const char bytes[] = "init\0crunch:\0fill:\0";
  return [NSData dataWithBytes: bytes length: sizeof(bytes) - 1];
}

static GSPSelectorImage *
image_for(NSData *identifier, uint64_t entries)
{
  GSPSelectorImage *im = [GSPSelectorImage new];
  im.handle = 1;
  im.loadBias = 0x7f0000000000ull;
  im.selectorsAddress = SEL_ADDR;
  im.selectorsBytes = entries * 16;
  im.machine = 62;
  im.buildID = identifier;
  return im;
}

static NSData *
selector_image_payload(uint64_t handle, uint64_t bias, NSData *identifier, uint64_t entries)
{
  gsp_selector_image_payload d;
  gsp_selector_span span = { 0, 0x6000, 5, 0 };
  memset(&d, 0, sizeof(d));
  d.schema = GSP_SELECTOR_SCHEMA;
  d.payload_bytes = sizeof(d) + sizeof(span);
  d.image = handle;
  d.load_generation = 1;
  d.load_bias = bias;
  d.selectors_vaddr = SEL_ADDR;
  d.selectors_bytes = entries * 16;
  d.machine = 62;
  d.build_id_length = (uint16_t)identifier.length;
  d.span_count = 1;
  memcpy(d.build_id, identifier.bytes, identifier.length);
  NSMutableData *data = [NSMutableData dataWithBytes: &d length: sizeof(d)];
  [data appendBytes: &span length: sizeof(span)];
  return data;
}

static NSData *
selector_ref_payload(uint64_t imp, uint64_t handle, uint64_t offset, uint32_t cls, char prefix)
{
  gsp_selector_ref_payload r;
  memset(&r, 0, sizeof(r));
  r.schema = GSP_SELECTOR_SCHEMA;
  r.payload_bytes = sizeof(r);
  r.imp = imp;
  r.image = handle;
  r.selector_offset = offset;
  r.class_name = cls;
  r.prefix = (uint8_t)prefix;
  return [NSData dataWithBytes: &r length: sizeof(r)];
}

@interface GSPSelectorNamesTests : XCTestCase
@end

@implementation GSPSelectorNamesTests
{
  NSMutableArray *_paths;
}

- (void) setUp { _paths = [NSMutableArray array]; }

- (void) tearDown
{
  for (NSString *p in _paths)
    [[NSFileManager defaultManager] removeItemAtPath: p error: NULL];
}

- (NSDictionary *) resolve: (NSData *)file image: (GSPSelectorImage *)im offsets: (NSArray *)offsets
                   reasons: (NSMutableDictionary **)reasonsOut ok: (BOOL *)ok
                fileReason: (GSPSelectorResolution *)fileReason
{
  NSMutableDictionary *names = [NSMutableDictionary dictionary];
  NSMutableDictionary *reasons = [NSMutableDictionary dictionary];
  *ok = GSPSelectorResolveData(file, im, offsets, names, reasons, fileReason);
  *reasonsOut = reasons;
  return names;
}

- (void) testNonPIEImageNamesFromTheEntryWord
{
  NSData *identifier = build_id(1);
  NSData *file = elf_file(2, identifier, rodata_names(),
                          @[@(RODATA_ADDR), @(RODATA_ADDR + 5), @(RODATA_ADDR + 13)], nil, NO);
  NSMutableDictionary *reasons;
  BOOL ok;
  NSDictionary *names = [self resolve: file image: image_for(identifier, 3)
                              offsets: @[@0x3000, @0x3010, @0x3020, @0x3008, @0x3030, @0x2000]
                              reasons: &reasons ok: &ok fileReason: NULL];
  XCTAssertTrue(ok);
  XCTAssertEqualObjects(names[@0x3000], @"init");
  XCTAssertEqualObjects(names[@0x3010], @"crunch:");
  XCTAssertEqualObjects(names[@0x3020], @"fill:");
  XCTAssertEqualObjects(reasons[@0x3008], @(GSPSelectorBadOffset));   /* not entry-aligned */
  XCTAssertEqualObjects(reasons[@0x3030], @(GSPSelectorBadOffset));   /* past the section */
  XCTAssertEqualObjects(reasons[@0x2000], @(GSPSelectorBadOffset));
}

- (void) testPIEImageNamesFromRelativeRelocationsOnly
{
  NSData *identifier = build_id(2);
  NSArray *relocations = @[@[@0x3000, @(R_RELATIVE), @(RODATA_ADDR)],
                           @[@0x3010, @(R_RELATIVE), @(RODATA_ADDR + 5)],
                           @[@0x3010, @(R_RELATIVE), @(RODATA_ADDR + 13)],   /* second for 0x3010 */
                           @[@0x3020, @(R_64), @(RODATA_ADDR + 13)],         /* symbolic */
                           @[@0x3040, @(R_RELATIVE), @(BSS_ADDR)],            /* NOBITS */
                           @[@0x3050, @(R_RELATIVE), @(RODATA_ADDR + 19)],    /* past .rodata */
                           @[@0x3060, @(R_RELATIVE), @(RODATA_ADDR + 4)]];   /* empty name */
  NSData *file = elf_file(3, identifier, rodata_names(), @[@0, @0, @0, @0, @0, @0, @0], relocations, NO);
  NSMutableDictionary *reasons;
  BOOL ok;
  NSDictionary *names = [self resolve: file image: image_for(identifier, 7)
                              offsets: @[@0x3000, @0x3010, @0x3020, @0x3030, @0x3040, @0x3050, @0x3060]
                              reasons: &reasons ok: &ok fileReason: NULL];
  XCTAssertTrue(ok);
  XCTAssertEqual(names.count, (NSUInteger)1);
  XCTAssertEqualObjects(names[@0x3000], @"init");
  XCTAssertEqualObjects(reasons[@0x3010], @(GSPSelectorAmbiguousRelocation));
  XCTAssertEqualObjects(reasons[@0x3020], @(GSPSelectorUnsupportedRelocation));
  XCTAssertEqualObjects(reasons[@0x3030], @(GSPSelectorMissingRelocation));
  XCTAssertEqualObjects(reasons[@0x3040], @(GSPSelectorNameNotFileBacked));
  XCTAssertEqualObjects(reasons[@0x3050], @(GSPSelectorNameNotFileBacked));
  XCTAssertEqualObjects(reasons[@0x3060], @(GSPSelectorBadName));
}

- (void) testRELOrRELRSectionsAreNotGuessedAround
{
  NSData *identifier = build_id(3);
  NSData *file = elf_file(3, identifier, rodata_names(), @[@0, @0],
                          @[@[@0x3000, @(R_RELATIVE), @(RODATA_ADDR)]], YES);
  NSMutableDictionary *reasons;
  BOOL ok;
  NSDictionary *names = [self resolve: file image: image_for(identifier, 2)
                              offsets: @[@0x3000, @0x3010] reasons: &reasons ok: &ok
                           fileReason: NULL];
  XCTAssertEqualObjects(names[@0x3000], @"init");
  XCTAssertEqualObjects(reasons[@0x3010], @(GSPSelectorUnsupportedRelocation));
}

- (void) testWholeFileRefusals
{
  NSData *identifier = build_id(4);
  NSData *file = elf_file(2, identifier, rodata_names(), @[@(RODATA_ADDR)], nil, NO);
  NSMutableDictionary *reasons;
  BOOL ok;
  GSPSelectorResolution why = GSPSelectorResolved;

  NSDictionary *names = [self resolve: file image: image_for(build_id(5), 1) offsets: @[@0x3000]
                              reasons: &reasons ok: &ok fileReason: &why];
  XCTAssertFalse(ok);
  XCTAssertEqual(why, GSPSelectorBuildIDMismatch);
  XCTAssertEqual(names.count, (NSUInteger)0);
  XCTAssertEqualObjects(reasons[@0x3000], @(GSPSelectorBuildIDMismatch));

  names = [self resolve: file image: image_for(identifier, 2) offsets: @[@0x3000]
                reasons: &reasons ok: &ok fileReason: &why];
  XCTAssertFalse(ok);
  XCTAssertEqual(why, GSPSelectorSectionMismatch);

  for (NSUInteger cut = 0; cut < file.length; cut += 37)
    {
      names = [self resolve: [file subdataWithRange: NSMakeRange(0, cut)]
                      image: image_for(identifier, 1) offsets: @[@0x3000]
                    reasons: &reasons ok: &ok fileReason: &why];
      XCTAssertFalse(ok, @"truncated at %lu", (unsigned long)cut);
      XCTAssertEqual(names.count, (NSUInteger)0);
    }

  GSPSelectorImage *arm = image_for(identifier, 1);
  arm.machine = 183;
  [self resolve: file image: arm offsets: @[@0x3000] reasons: &reasons ok: &ok fileReason: &why];
  XCTAssertFalse(ok);
  XCTAssertEqual(why, GSPSelectorUnsupportedImage);

  XCTAssertFalse(GSPSelectorResolveFile(@"/nonexistent/selector-image", image_for(identifier, 1),
                                        @[@0x3000], [NSMutableDictionary dictionary],
                                        reasons, &why));
  XCTAssertEqual(why, GSPSelectorFileUnavailable);
}

- (void) testNamePoolRoundTripAndMalformedPools
{
  GSPSelectorImage *a = image_for(build_id(6), 4), *b = image_for(build_id(7), 4);
  NSData *data = GSPSelectorNamePoolData(@[
    @{ @"image": a, @"names": @{ @0x3000: @"init", @0x3010: @"crunch:" },
       @"reasons": @{ @0x3020: @(GSPSelectorAmbiguousRelocation) } },
    @{ @"image": b, @"names": @{ @0x3000: @"fill:" }, @"reasons": @{} }]);
  XCTAssertEqual(data.length % 8, (NSUInteger)0);
  GSPSelectorNamePool *pool = [[GSPSelectorNamePool alloc] initWithData: data];
  XCTAssertFalse(pool.malformed);
  NSString *name = nil;
  GSPSelectorResolution why = GSPSelectorResolved;
  XCTAssertTrue([pool lookupBuildID: a.buildID machine: 62 offset: 0x3010 name: &name reason: &why]);
  XCTAssertEqualObjects(name, @"crunch:");
  name = nil;
  XCTAssertTrue([pool lookupBuildID: a.buildID machine: 62 offset: 0x3020 name: &name reason: &why]);
  XCTAssertNil(name);
  XCTAssertEqual(why, GSPSelectorAmbiguousRelocation);
  XCTAssertTrue([pool lookupBuildID: b.buildID machine: 62 offset: 0x3000 name: &name reason: &why]);
  XCTAssertEqualObjects(name, @"fill:");
  XCTAssertFalse([pool lookupBuildID: b.buildID machine: 183 offset: 0x3000 name: &name reason: &why]);
  XCTAssertFalse([pool lookupBuildID: a.buildID machine: 62 offset: 0x3030 name: &name reason: &why]);

  for (NSUInteger cut = 0; cut < data.length; cut++)
    {
      GSPSelectorNamePool *torn = [[GSPSelectorNamePool alloc]
        initWithData: [data subdataWithRange: NSMakeRange(0, cut)]];
      XCTAssertTrue(torn.malformed, @"cut at %lu", (unsigned long)cut);
      XCTAssertFalse([torn lookupBuildID: a.buildID machine: 62 offset: 0x3000 name: &name reason: &why]);
    }
  NSMutableData *bad = [data mutableCopy];
  ((uint8_t *)bad.mutableBytes)[8] = 2;   /* version */
  XCTAssertTrue([[GSPSelectorNamePool alloc] initWithData: bad].malformed);
}

- (NSString *) bundleFrom: (TraceBuilder *)b name: (NSString *)name
{
  NSString *path = [b writeBundleNamed: name instruments: @[@"time-profiler"]];
  [_paths addObject: path];
  return path;
}

- (void) testReaderNamesReferencesFromTheImageFileThenThePool
{
  NSData *identifier = build_id(8);
  NSString *elf = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat: @"gsp-unit-%d-selectors.so",
     [[NSProcessInfo processInfo] processIdentifier]]];
  [_paths addObject: elf];
  XCTAssertTrue([elf_file(2, identifier, rodata_names(),
                          @[@(RODATA_ADDR), @(RODATA_ADDR + 5), @(RODATA_ADDR + 13)], nil, NO)
                 writeToFile: elf atomically: NO]);
  uint64_t bias = 0x400000;

  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 4343];
  [b thread: 4343 name: "main" main: YES at: b.start];
  /* A use before its definitions: resolved once they are read.  */
  [b record: GSP_REC_SELECTOR_REF payload: selector_ref_payload(0x401000, 9, 0x3010, 1, '-')];
  /* The reader decodes image paths as UTF-8.  */
  [b image: [elf UTF8String] base: bias start: bias end: bias + 0x6000
   buildID: identifier];
  [b string: 1 value: "Worker"];
  [b record: GSP_REC_SELECTOR_IMAGE payload: selector_image_payload(9, bias, identifier, 3)];
  [b record: GSP_REC_SELECTOR_REF payload: selector_ref_payload(0x401100, 9, 0x3000, 1, '+')];
  [b record: GSP_REC_SELECTOR_REF payload: selector_ref_payload(0x401200, 9, 0x3008, 1, '-')];
  [b name: 0x401300 as: @"-[Worker fromMethodRecord]"];
  [b record: GSP_REC_SELECTOR_REF payload: selector_ref_payload(0x401300, 9, 0x3020, 1, '-')];
  /* Malformed records are rejected, not counted as references.  */
  NSMutableData *schema2 = [selector_ref_payload(0x401400, 9, 0x3020, 1, '-') mutableCopy];
  ((uint8_t *)schema2.mutableBytes)[0] = 2;
  [b record: GSP_REC_SELECTOR_REF payload: schema2];
  [b record: GSP_REC_SELECTOR_REF payload: [NSData dataWithBytes: "short" length: 5]];
  NSMutableData *spans = [selector_image_payload(10, bias, identifier, 3) mutableCopy];
  ((uint8_t *)spans.mutableBytes)[4] = 0;   /* payload_bytes */
  [b record: GSP_REC_SELECTOR_IMAGE payload: spans];
  /* A reference to an image never defined stays pending, uncounted.  */
  [b record: GSP_REC_SELECTOR_REF payload: selector_ref_payload(0x401500, 10, 0x3000, 1, '-')];
  [b end: b.start + 1000];
  NSString *bundle = [self bundleFrom: b name: @"selector-refs"];

  NSError *error = nil;
  GSPTrace *trace = [GSPTrace traceWithPath: bundle error: &error];
  XCTAssertNotNil(trace, @"%@", error);
  GSPProcess *p = trace.targetProcess;
  XCTAssertEqual(p.selectorReferenceCount, (NSUInteger)5);
  XCTAssertEqual(p.selectorNamesFromImages, (NSUInteger)3);
  XCTAssertEqual(p.selectorNamesFromPool, (NSUInteger)0);
  XCTAssertEqualObjects(p.selectorUnresolved, @{ @(GSPSelectorBadOffset): @1 });
  XCTAssertEqualObjects(p.methodNames[@0x401000], @"-[Worker crunch:]");
  XCTAssertEqualObjects(p.methodNames[@0x401100], @"+[Worker init]");
  XCTAssertNil(p.methodNames[@0x401200]);
  XCTAssertEqualObjects(p.methodNames[@0x401300], @"-[Worker fromMethodRecord]");
  XCTAssertNil(p.methodNames[@0x401400]);
  XCTAssertNil(p.methodNames[@0x401500]);

  /* --max-size counts the pool: one byte short of room, it is withheld and
     the reason names the limit; with exactly enough room it is written.  */
  NSString *pool = [bundle stringByAppendingPathComponent: @"selector-names.bin"];
  uint64_t used = GSPSelectorBundleBytes(bundle), poolBytes = 0;
  NSString *problem = nil;
  XCTAssertTrue(used > 0);
  XCTAssertEqual(GSPSelectorWriteNamePoolWithin(bundle, used + 1, &poolBytes, &problem), (NSUInteger)5);
  XCTAssertTrue(poolBytes > 1);
  XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath: pool]);
  XCTAssertTrue([problem rangeOfString: @"--max-size"].location != NSNotFound, @"%@", problem);
  XCTAssertEqual(GSPSelectorBundleBytes(bundle), used);
  problem = nil;
  XCTAssertEqual(GSPSelectorWriteNamePoolWithin(bundle, used + poolBytes - 1, NULL, &problem), (NSUInteger)5);
  XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath: pool]);
  problem = nil;
  XCTAssertEqual(GSPSelectorWriteNamePoolWithin(bundle, used + poolBytes, NULL, &problem), (NSUInteger)5);
  XCTAssertNil(problem);
  XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath: pool]);
  XCTAssertEqual(GSPSelectorBundleBytes(bundle), used + poolBytes);
  [[NSFileManager defaultManager] removeItemAtPath: pool error: NULL];

  /* The recorder's pool keeps the names once the image file is gone.  */
  XCTAssertEqual(GSPSelectorWriteNamePool(bundle, NULL), (NSUInteger)5);
  XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:
    [bundle stringByAppendingPathComponent: @"selector-names.bin"]]);
  [[NSFileManager defaultManager] removeItemAtPath: elf error: NULL];
  trace = [GSPTrace traceWithPath: bundle error: &error];
  p = trace.targetProcess;
  XCTAssertEqual(p.selectorNamesFromPool, (NSUInteger)3);
  XCTAssertEqual(p.selectorNamesFromImages, (NSUInteger)0);
  XCTAssertEqualObjects(p.selectorUnresolved, @{ @(GSPSelectorBadOffset): @1 });
  XCTAssertEqualObjects(p.methodNames[@0x401000], @"-[Worker crunch:]");

  /* Without the pool and the file, the names are withheld with the reason. */
  [[NSFileManager defaultManager] removeItemAtPath:
    [bundle stringByAppendingPathComponent: @"selector-names.bin"] error: NULL];
  trace = [GSPTrace traceWithPath: bundle error: &error];
  p = trace.targetProcess;
  XCTAssertEqual(p.selectorNamesFromPool + p.selectorNamesFromImages, (NSUInteger)0);
  XCTAssertEqualObjects(p.selectorUnresolved, @{ @(GSPSelectorFileUnavailable): @4 });
  XCTAssertNil(p.methodNames[@0x401000]);
  XCTAssertEqualObjects(p.methodNames[@0x401300], @"-[Worker fromMethodRecord]");
}

/* libs-base's mapped-file reader writes through a NULL error pointer when
   the file is missing (7474ed7e, in base-1_32_0): an image file or event
   stream that is gone must leave the references unresolved, not crash.  */
- (void) testMissingImageFileAndVanishedStreamAreUnresolvedNotFatal
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat: @"gsp-unit-%d-vanished", getpid()]];
  [fm removeItemAtPath: dir error: NULL];
  XCTAssertTrue([fm createDirectoryAtPath: dir withIntermediateDirectories: YES
                               attributes: nil error: NULL]);

  NSMutableDictionary *names = [NSMutableDictionary dictionary];
  NSMutableDictionary *reasons = [NSMutableDictionary dictionary];
  GSPSelectorResolution why = GSPSelectorResolved;
  for (NSString *path in @[[dir stringByAppendingPathComponent: @"gone.so"], dir])
    {
      [names removeAllObjects];
      [reasons removeAllObjects];
      why = GSPSelectorResolved;
      XCTAssertFalse(GSPSelectorResolveFile(path, image_for(build_id(4), 1), @[@0x3000, @0x3010],
                                            names, reasons, &why), @"%@", path);
      XCTAssertEqual(why, GSPSelectorFileUnavailable, @"%@", path);
      XCTAssertEqual(names.count, (NSUInteger)0);
      XCTAssertEqualObjects(reasons[@0x3000], @(GSPSelectorFileUnavailable));
      XCTAssertEqualObjects(reasons[@0x3010], @(GSPSelectorFileUnavailable));
    }

#if !defined(_WIN32)
  /* A stream listed in the bundle but gone when it is read (a dangling
     link), and one that cannot be read: no pool, no crash.  Not on
     Windows, where chmod 0 does not deny reads and symbolic links need a
     privilege.  */
  NSString *bundle = [dir stringByAppendingPathComponent: @"vanished.gstrace"];
  XCTAssertTrue([fm createDirectoryAtPath: bundle withIntermediateDirectories: YES
                               attributes: nil error: NULL]);
  XCTAssertTrue([fm createSymbolicLinkAtPath: [bundle stringByAppendingPathComponent: @"events-1.bin"]
                         withDestinationPath: [dir stringByAppendingPathComponent: @"no-such-stream"]
                                       error: NULL]);
  NSString *locked = [bundle stringByAppendingPathComponent: @"events-2.bin"];
  XCTAssertTrue([[NSData dataWithBytes: "GSPTRACE" length: 8] writeToFile: locked atomically: NO]);
  chmod([locked fileSystemRepresentation], 0);
  NSString *error = nil;
  XCTAssertEqual(GSPSelectorWriteNamePool(bundle, &error), (NSUInteger)0);
  XCTAssertFalse([fm fileExistsAtPath: [bundle stringByAppendingPathComponent: @"selector-names.bin"]]);
  chmod([locked fileSystemRepresentation], 0600);
#endif
  [fm removeItemAtPath: dir error: NULL];
}

#if !defined(_WIN32)
/* An event stream of 2 GiB or more is mapped, not read into memory, while
   the pool is written: libs-base up to base-1_32_0 cannot map such a file
   and reads all of it instead.  The stream is sparse: a valid header, then
   zeros, which end the scan at once.  */
- (void) testPoolScanMapsAStreamOver2GiB
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *bundle = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat: @"gsp-unit-%d-large.gstrace", getpid()]];
  [fm removeItemAtPath: bundle error: NULL];
  XCTAssertTrue([fm createDirectoryAtPath: bundle withIntermediateDirectories: YES
                               attributes: nil error: NULL]);
  NSString *stream = [bundle stringByAppendingPathComponent: @"events-1.bin"];
  uint8_t head[GSP_FILE_HEADER_V1_SIZE];
  memset(head, 0, sizeof(head));
  memcpy(head, GSP_MAGIC, 8);
  head[8] = GSP_FORMAT_VERSION;
  head[12] = GSP_FILE_HEADER_V1_SIZE & 0xff;
  head[13] = GSP_FILE_HEADER_V1_SIZE >> 8;
  int fd = open([stream fileSystemRepresentation], O_CREAT | O_WRONLY | O_TRUNC, 0600);
  XCTAssertTrue(fd >= 0);
  XCTAssertEqual(write(fd, head, sizeof(head)), (ssize_t)sizeof(head));
  BOOL sized = ftruncate(fd, (off_t)2147483648LL + 4096) == 0;
  close(fd);
  if (!sized)
    {
      [fm removeItemAtPath: bundle error: NULL];
      XCTFail(@"cannot size a sparse 2 GiB stream under %@", NSTemporaryDirectory());
      return;
    }
  struct rusage before, after;
  getrusage(RUSAGE_SELF, &before);
  NSString *error = nil;
  XCTAssertEqual(GSPSelectorWriteNamePool(bundle, &error), (NSUInteger)0);
  getrusage(RUSAGE_SELF, &after);
  /* ru_maxrss is in KiB on Linux.  Reading the stream would add 2 GiB.  */
  XCTAssertLessThan(after.ru_maxrss - before.ru_maxrss, 512L * 1024,
                    @"peak RSS grew from %ld to %ld KiB", before.ru_maxrss, after.ru_maxrss);
  [fm removeItemAtPath: bundle error: NULL];
}
#endif

#if !defined(_WIN32)
/* GSPMapFile() reports why open() failed with the matching Cocoa read error,
   and keeps the POSIX error underneath.  */
- (void) testMapFileErrorsNameTheOpenFailure
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
    [NSString stringWithFormat: @"gsp-unit-%d-maperr", getpid()]];
  [fm removeItemAtPath: dir error: NULL];
  XCTAssertTrue([fm createDirectoryAtPath: dir withIntermediateDirectories: YES
                               attributes: nil error: NULL]);
  NSString *file = [dir stringByAppendingPathComponent: @"file"];
  XCTAssertTrue([[NSData dataWithBytes: "x" length: 1] writeToFile: file atomically: NO]);
  NSError *error = nil;

  /* An existing file used as a directory: ENOTDIR.  */
  XCTAssertNil(GSPMapFile([file stringByAppendingPathComponent: @"child"], &error));
  XCTAssertEqualObjects([error domain], NSCocoaErrorDomain);
  XCTAssertEqual([error code], (NSInteger)NSFileReadNoSuchFileError);
  XCTAssertEqual([[[error userInfo] objectForKey: NSUnderlyingErrorKey] code], (NSInteger)ENOTDIR);

  /* A file without read permission: EACCES, except for root, who can read it.  */
  if (geteuid() != 0)
    {
      error = nil;
      XCTAssertEqual(chmod([file fileSystemRepresentation], 0), 0);
      XCTAssertNil(GSPMapFile(file, &error));
      XCTAssertEqualObjects([error domain], NSCocoaErrorDomain);
      XCTAssertEqual([error code], (NSInteger)NSFileReadNoPermissionError);
      XCTAssertEqualObjects([[[error userInfo] objectForKey: NSUnderlyingErrorKey] domain],
                            NSPOSIXErrorDomain);
      XCTAssertEqual([[[error userInfo] objectForKey: NSUnderlyingErrorKey] code], (NSInteger)EACCES);
      chmod([file fileSystemRepresentation], 0600);
    }
  [fm removeItemAtPath: dir error: NULL];
}
#endif

- (void) testRecordLayoutIsFixed
{
  XCTAssertEqual(sizeof(gsp_selector_ref_payload), (size_t)40);
  XCTAssertEqual(sizeof(gsp_selector_image_payload), (size_t)120);
  XCTAssertEqual(sizeof(gsp_selector_span), (size_t)24);
  XCTAssertEqual(offsetof(gsp_selector_ref_payload, selector_offset), (size_t)24);
  XCTAssertEqual(offsetof(gsp_selector_ref_payload, class_name), (size_t)32);
  XCTAssertEqual(offsetof(gsp_selector_image_payload, machine), (size_t)48);
  XCTAssertEqual(offsetof(gsp_selector_image_payload, build_id), (size_t)56);
  XCTAssertEqual((int)GSP_REC_SELECTOR_REF, 26);
  XCTAssertEqual((int)GSP_REC_SELECTOR_IMAGE, 27);
}

@end
