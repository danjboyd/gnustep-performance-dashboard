/* SPDX-License-Identifier: GPL-3.0-or-later */
#import <Foundation/Foundation.h>
#import <GSPerformance/GSPerformance.h>
#ifndef PD_BASELINE_SYMBOLICATOR
#import "GSPerformance/GSPSourceResolver.h"
#endif
#include <stdio.h>

int
main(int argc, char **argv)
{
  @autoreleasepool
    {
#ifndef PD_BASELINE_SYMBOLICATOR
      if (argc == 4 && strcmp(argv[1], "session") == 0)
        {
          GSPSourceResolver *session = [[GSPSourceResolver alloc]
            initWithTool: [NSString stringWithUTF8String: argv[2]] image: @"unused"];
          NSArray *a = [session framesAtOffset: 16], *b = [session framesAtOffset: 32];
          BOOL fail = strcmp(argv[3], "fail") == 0;
          BOOL good = fail ? !a.count && !b.count
            : a.count == 2 && b.count == 2
              && [a[0][@"function"] isEqual: @"inner"]
              && [b[1][@"location"] isEqual: @"C:/src/caller.cc:42"];
          [session close];
          return good ? 0 : 1;
        }
#endif
      if (argc != 2) return 2;
      GSPTrace *trace = [GSPTrace traceWithPath: [NSString stringWithUTF8String: argv[1]] error: NULL];
      if (!trace) return 3;
      GSPProcess *p = trace.targetProcess;
      NSUInteger resolved = 0, count = 0;
      NSDate *start = [NSDate date];
      for (NSUInteger i = 1; i < p.stacks.count; i++)
        for (NSNumber *address in [p.symbolicator addressesForStack: (uint32_t)i])
          {
            if ([p.symbolicator sourceLocationForFrame: address.unsignedLongLongValue index: 0]) resolved++;
            count++;
          }
      printf("{\"frames\":%lu,\"resolved\":%lu,\"seconds\":%.6f}\n",
        (unsigned long)count, (unsigned long)resolved, -start.timeIntervalSinceNow);
      return 0;
    }
}
