/* NSMessagePort under a TMPDIR long enough that the socket path passes
   sun_path (108 bytes).  Expected: two distinct ports, or nil and a clear
   error for a path that does not fit.  Run it with TMPDIR set to an
   existing directory of mode 0700.  */
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <string.h>

int
main(int argc, char **argv)
{
  NSAutoreleasePool *pool = [NSAutoreleasePool new];
  printf("NSTemporaryDirectory() = %s (%zu bytes)\n",
    [NSTemporaryDirectory() fileSystemRepresentation],
    strlen([NSTemporaryDirectory() fileSystemRepresentation]));
  NSMessagePort *first = [NSMessagePort new];
  NSMessagePort *second = [NSMessagePort new];
  printf("first:  %s\n", first == nil ? "nil" : [[first description] UTF8String]);
  printf("second: %s\n", second == nil ? "nil" : [[second description] UTF8String]);
  [pool release];
  return 0;
}
