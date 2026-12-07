/* condpool - a worker pool that is idle, next to a lock that is contended.

   Four "pool-worker-N" threads wait for work on one NSCondition, as a
   server's worker pool does between requests; work never comes.  Meanwhile
   "lock-holder" takes an NSLock and holds it for 50 ms at a time, and
   "lock-contender" keeps trying to take it.  A profile should show the
   workers in a condition wait and the contender in a lock wait.

   condpool [seconds]   (default 2) */
#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

static NSCondition *queue;
static NSLock *shared;
static atomic_bool stopping;

@interface Pool : NSObject
@end

@implementation Pool
- (void) work: (id)unused
{
  [queue lock];
  while (!atomic_load(&stopping))
    [queue waitUntilDate: [NSDate dateWithTimeIntervalSinceNow: 0.5]];
  [queue unlock];
}

- (void) hold: (id)unused
{
  while (!atomic_load(&stopping))
    {
      [shared lock];
      [NSThread sleepForTimeInterval: 0.05];
      [shared unlock];
      [NSThread sleepForTimeInterval: 0.001];
    }
}

- (void) contend: (id)unused
{
  while (!atomic_load(&stopping))
    {
      [shared lock];
      [shared unlock];
    }
}
@end

int
main(int argc, char **argv)
{
  @autoreleasepool
    {
      double seconds = argc > 1 ? atof(argv[1]) : 2;
      queue = [NSCondition new];
      shared = [NSLock new];
      Pool *pool = [Pool new];
      NSMutableArray *threads = [NSMutableArray array];
      for (int k = 0; k < 4; k++)
        {
          NSThread *t = [[NSThread alloc] initWithTarget: pool selector: @selector(work:) object: nil];
          [t setName: [NSString stringWithFormat: @"pool-worker-%d", k]];
          [threads addObject: t];
        }
      NSThread *holder = [[NSThread alloc] initWithTarget: pool selector: @selector(hold:) object: nil];
      [holder setName: @"lock-holder"];
      NSThread *contender = [[NSThread alloc] initWithTarget: pool selector: @selector(contend:) object: nil];
      [contender setName: @"lock-contender"];
      [threads addObject: holder];
      [threads addObject: contender];
      for (NSThread *t in threads)
        [t start];
      [NSThread sleepForTimeInterval: seconds];
      atomic_store(&stopping, true);
      [queue lock];
      [queue broadcast];
      [queue unlock];
      for (NSThread *t in threads)
        while (![t isFinished])
          [NSThread sleepForTimeInterval: 0.01];
      printf("condpool done\n");
    }
  return 0;
}
