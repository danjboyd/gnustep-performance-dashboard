/* Throwaway diagnostic fixture: never an integration test or a product fix. */
#import <XCTest/XCTest.h>
#include <stdio.h>
#include <stdlib.h>

@interface PDExitProbeTests : XCTestCase @end
@implementation PDExitProbeTests
- (void) testOutcome
{
  const char *value = getenv("PD_EXIT_PROBE_FAILURES");
  unsigned count = value ? (unsigned)strtoul(value, NULL, 10) : 0;
  fprintf(stderr, "PD_PROBE fixture failures=%u\n", count);
  for (unsigned i = 0; i < count; i++)
    XCTFail(@"intentional exit probe %u", i);
  fprintf(stderr, "PD_PROBE fixture loop completed\n");
  fflush(stderr);
}
@end
