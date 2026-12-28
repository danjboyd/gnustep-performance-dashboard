/* GSPResultHashTests.m - the canonical result text and hash used to compare
   what two builds decode a trace to (Tests/Tools/GSPResultHash.h).  */

#import <XCTest/XCTest.h>
#import <GSPerformance/GSPerformance.h>
#import "TraceBuilder.h"
#import "../Tools/GSPResultHash.h"

extern BOOL GSPTraceSortWideIndices;

static const uint64_t F_A[] = { 0x1010, 0x2010, 0x3010 };
static const uint64_t F_B[] = { 0x1020, 0x2020 };

/* A small trace with something in every table the text covers. Stack and
   string ids are swapped when swapIDs is set, without changing what they
   stand for; equal-time tags are written in the other order when
   swapTies is set; one allocation is 16 bytes larger with bigger.  */
static TraceBuilder *
fixture(BOOL swapIDs, BOOL swapTies, BOOL bigger)
{
  TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 5151];
  uint64_t t = b.start;
  uint32_t sa = swapIDs ? 2 : 1, sb = swapIDs ? 1 : 2;
  uint32_t widget = swapIDs ? 8 : 7, gadget = swapIDs ? 7 : 8;
  [b thread: 5151 name: "main" main: YES at: t];
  [b thread: 5152 name: "worker \"one\"" main: NO at: t + 10];
  [b string: widget value: "Widget"];
  [b string: gadget value: "Gadget"];
  [b string: 20 value: "load"];
  [b string: 21 value: "app"];
  if (swapIDs)
    {
      [b stack: sb frames: F_B count: 2];
      [b stack: sa frames: F_A count: 3];
    }
  else
    {
      [b stack: sa frames: F_A count: 3];
      [b stack: sb frames: F_B count: 2];
    }
  for (uint64_t k = 0; k < 40; k++)   /* two threads' interleaved runs */
    [b allocAt: t + 1000 + (k % 20) * 10 + (k / 20) address: 0x100000 + k * 64
          size: 16 + (k % 3) * 16 + (bigger && k == 7 ? 16 : 0)
         stack: (k % 2) ? sa : sb tid: 5151 + (uint32_t)(k / 20)];
  [b freeAt: t + 1500 address: 0x100000];
  /* Equal times on two addresses. (On one address the order would also
     change the class the analysis gives it, so the sorted text too.)  */
  if (swapTies)
    {
      [b tagAt: t + 1100 address: 0x100080 classString: gadget];
      [b tagAt: t + 1100 address: 0x100040 classString: widget];
    }
  else
    {
      [b tagAt: t + 1100 address: 0x100040 classString: widget];
      [b tagAt: t + 1100 address: 0x100080 classString: gadget];
    }
  for (uint64_t k = 0; k < 12; k++)
    [b sampleAt: t + 2000 + k * 100 tid: 5151 kind: GSP_SAMPLE_CPU weight: 1
         frames: (k % 2) ? F_A : F_B count: (k % 2) ? 3 : 2];
  [b ioAt: t + 2500 duration: 300 tid: 5152];
  [b stateAt: t + 3000 first: t + 2900 tid: 5152 state: 'S' polls: 3];
  [b signpostAt: t + 1000 kind: GSP_SIGNPOST_BEGIN spid: 9 name: 20 category: 21 message: "start"];
  [b signpostAt: t + 4000 kind: GSP_SIGNPOST_END spid: 9 name: 20 category: 21 message: "done"];
  [b leakSnapshot: 1 at: t + 4500 leaks: @[ @[ @0x100080, @32, @(sa), @(widget) ] ]];
  [b end: t + 5000];
  return b;
}

@interface GSPResultHashTests : XCTestCase
@end

@implementation GSPResultHashTests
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

- (GSPTrace *) read: (TraceBuilder *)b name: (NSString *)name
{
  NSString *path = [b writeBundleNamed: name instruments: nil];
  [_bundles addObject: path];
  NSError *error = nil;
  GSPTrace *t = [GSPTrace traceWithPath: path error: &error];
  XCTAssertNotNil(t, @"%@", error);
  return t;
}

static NSString *
hex(const char *s)
{
  return GSPResultSHA256Hex([NSData dataWithBytes: s length: strlen(s)]);
}

/* FIPS 180-4 vectors, and lengths around the 55/56/64-byte padding edges
   against values from an independent implementation (sha256sum).  */
- (void) testSHA256MatchesKnownVectors
{
  XCTAssertEqualObjects(hex(""), @"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
  XCTAssertEqualObjects(hex("abc"), @"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
  XCTAssertEqualObjects(hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
                        @"248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1");
  NSMutableData *million = [NSMutableData dataWithLength: 1000000];
  memset([million mutableBytes], 'a', 1000000);
  XCTAssertEqualObjects(GSPResultSHA256Hex(million),
                        @"cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0");
  NSDictionary *edges = @{
    @55: @"9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318",
    @56: @"b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a",
    @63: @"7d3e74a05d7db15bce4ad9ec0658ea98e3f06eeecf16b4c6fff2da457ddc2f34",
    @64: @"ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb" };
  for (NSNumber *n in edges)
    {
      NSMutableData *d = [NSMutableData dataWithLength: [n unsignedIntegerValue]];
      memset([d mutableBytes], 'a', [d length]);
      XCTAssertEqualObjects(GSPResultSHA256Hex(d), edges[n], @"%@ bytes", n);
    }
}

/* Every section is written with its count, fields by name, strings
   escaped and stacks as frames; the hash is the SHA-256 of the text and
   two reads of one bundle agree.  */
- (void) testTextNamesEverySectionAndIsStable
{
  TraceBuilder *b = fixture(NO, NO, NO);
  GSPTrace *t = [self read: b name: @"result-stable"];
  NSString *text = GSPResultText(t, NO);
  for (NSString *s in @[ @"gsp-result 1\n", @"\ntrace processes=1 target=5151\n",
                         @"\nprocess pid=5151 ", @"\nsection threads count=2\n",
                         @"\nsection allocations count=41\n", @"\nsection tags count=2\n",
                         @"\nsection refcounts count=0\n", @"\nsection io count=1\n",
                         @"\nsection samples count=12\n", @"\nsection thread-states count=1\n",
                         @"\nsection signposts count=1\n", @"\nsection logs count=0\n",
                         @"\nsection zombies count=0\n", @"\nsection leak-snapshots count=2\n",
                         @"\nsection allocation-analysis count=", @"\nsection blocked-by-wait count=",
                         @"name=\"worker \\\"one\\\"\"", @"frames=[0x1010,0x2010,0x3010]",
                         @"class=\"Widget\"", @"begin-message=\"start\" end-message=\"done\"" ])
    XCTAssertTrue([text rangeOfString: s].location != NSNotFound, @"%@", s);
  NSString *again = GSPResultText([GSPTrace traceWithPath: t.path error: NULL], NO);
  XCTAssertEqualObjects(again, text);
  XCTAssertEqualObjects(GSPResultHash(t, NO),
                        GSPResultSHA256Hex([text dataUsingEncoding: NSUTF8StringEncoding]));
}

/* Stack and string ids are not part of the result: swapping them gives
   the same text. Table order is: equal-time tags in the other order
   change the plain hash but not the sorted one. Content is: one size
   changes both.  */
- (void) testHashFollowsContentAndOrderNotIDs
{
  GSPTrace *base = [self read: fixture(NO, NO, NO) name: @"result-base"];
  GSPTrace *ids = [self read: fixture(YES, NO, NO) name: @"result-ids"];
  GSPTrace *ties = [self read: fixture(NO, YES, NO) name: @"result-ties"];
  GSPTrace *bigger = [self read: fixture(NO, NO, YES) name: @"result-bigger"];
  XCTAssertEqualObjects(GSPResultText(ids, NO), GSPResultText(base, NO));
  XCTAssertEqualObjects(GSPResultHash(ids, NO), GSPResultHash(base, NO));
  XCTAssertNotEqualObjects(GSPResultHash(ties, NO), GSPResultHash(base, NO));
  XCTAssertEqualObjects(GSPResultHash(ties, YES), GSPResultHash(base, YES));
  XCTAssertNotEqualObjects(GSPResultHash(bigger, NO), GSPResultHash(base, NO));
  XCTAssertNotEqualObjects(GSPResultHash(bigger, YES), GSPResultHash(base, YES));
}

/* The reader's two sort index widths decode to the same result.  */
- (void) testSortIndexWidthsGiveTheSameHash
{
  NSString *path = [fixture(NO, NO, NO) writeBundleNamed: @"result-widths" instruments: nil];
  [_bundles addObject: path];
  NSString *narrow = GSPResultHash([GSPTrace traceWithPath: path error: NULL], NO);
  GSPTrace *wide = nil;
  GSPTraceSortWideIndices = YES;
  @try { wide = [GSPTrace traceWithPath: path error: NULL]; }
  @finally { GSPTraceSortWideIndices = NO; }
  XCTAssertEqualObjects(GSPResultHash(wide, NO), narrow);
}

@end
