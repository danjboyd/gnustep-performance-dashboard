/* SPDX-License-Identifier: GPL-3.0-or-later */
#import <Foundation/Foundation.h>
#import <GSPerformance/GSPerformance.h>
#ifndef PD_BASELINE_SYMBOLICATOR
#import "GSPerformance/GSPSourceResolver.h"
#endif
#include <stdio.h>
#include <string.h>

#ifndef PD_BASELINE_SYMBOLICATOR
static NSString *lookupTool;
static NSUInteger verificationCalls;
@interface TestSourceSymbolicator : GSPSymbolicator
@end
@implementation TestSourceSymbolicator
+ (NSString *) addr2linePath { return lookupTool; }
+ (NSData *) buildIDForImageAtPath: (NSString *)path
{
  verificationCalls++;
  return [super buildIDForImageAtPath: path];
}
@end
#endif

int
main(int argc, char **argv)
{
  @autoreleasepool
    {
#ifndef PD_BASELINE_SYMBOLICATOR
      if (argc == 4 && strcmp(argv[1], "caller") == 0)
        {
          GSPTrace *trace = [GSPTrace traceWithPath: [NSString stringWithUTF8String: argv[2]] error: NULL];
          if (!trace) return 30;
          GSPProcess *process = trace.targetProcess;
          NSArray *symbols = [process.symbolicator expandedSymbolsForStack: 1];
          GSPSymbol *caller = symbols.lastObject;
          NSArray *addresses = [process.symbolicator addressesForStack: 1];
          if (caller.address != [addresses.lastObject unsignedLongLongValue]) return 31;
          NSString *location = caller.sourceLocation ?: [process.symbolicator sourceLocationForFrame: caller.address index: 0];
          if (![location hasSuffix: [NSString stringWithUTF8String: argv[3]]]) return 32;
          puts("caller symbol and inspector address resolve to call-site line");
          return 0;
        }
      if (argc == 4 && (strcmp(argv[1], "session") == 0 || strcmp(argv[1], "image-session") == 0))
        {
          NSString *tool = [NSString stringWithUTF8String: argv[2]];
          id session;
          if (strcmp(argv[1], "image-session") == 0)
            session = [[GSPImageSourceResolver alloc] initWithTool: tool image: @"unused"];
          else if (strcmp(argv[3], "stall") == 0)
            session = [[GSPSourceResolver alloc] initWithTool: tool image: @"unused" firstTimeout: 0.2 laterTimeout: 0.2];
          else session = [[GSPSourceResolver alloc] initWithTool: tool image: @"unused"];
          NSArray *a = [session framesAtOffset: 16], *b = [session framesAtOffset: 32];
          BOOL fail = strcmp(argv[3], "fail") == 0 || strcmp(argv[3], "stall") == 0;
          if (strcmp(argv[3], "later") == 0) return a.count == 2 && b == nil ? 0 : 10;
          BOOL good = fail ? !a.count && !b.count
            : a.count == 2 && b.count == 2
              && [a[0][@"function"] isEqual: @"inner"]
              && [b[1][@"location"] isEqual: @"C:/src/caller.cc:42"];
          if ([session respondsToSelector: @selector(close)]) [session close];
          return good ? 0 : 1;
        }
      if (argc == 4 && (strcmp(argv[1], "cache-session") == 0 || strcmp(argv[1], "async-session") == 0 || strcmp(argv[1], "async-invalidate") == 0))
        {
          lookupTool = [NSString stringWithUTF8String: argv[2]];
          GSPTrace *trace = [GSPTrace traceWithPath: [NSString stringWithUTF8String: argv[3]] error: NULL];
          GSPProcess *process = trace.targetProcess;
          uint64_t pc = process.samples[0].stack ?
            [[process.symbolicator addressesForStack: process.samples[0].stack][0] unsignedLongLongValue] : 0;
          TestSourceSymbolicator *symbolicator = [[TestSourceSymbolicator alloc] initWithProcess: process];
          if (!pc) return 11;
          if (strcmp(argv[1], "cache-session") == 0)
            {
              if ([symbolicator sourceLocationForFrame: pc index: 0]) return 12;
              if (![symbolicator sourceLocationForFrame: pc index: 0]) return 13;
              if (![symbolicator sourceLocationForFrame: pc index: 0]) return 14;
              if (verificationCalls != 1) return 15;
            }
          else
            {
              [GSPSymbolicator setResolvesSourcesAsynchronouslyOnMainThread: YES];
              NSDate *start = [NSDate date];
              if ([symbolicator sourceLocationForFrame: pc index: 0]) return 16;
              if (-start.timeIntervalSinceNow > 0.2) return 17;
              BOOL invalidate = strcmp(argv[1], "async-invalidate") == 0;
              if (invalidate)
                {
                  NSString *marker = [lookupTool stringByReplacingOccurrencesOfString: @"image-tool-" withString: @"image-launches-"];
                  marker = [marker stringByAppendingString: @".ready"];
                  NSDate *armed = [NSDate dateWithTimeIntervalSinceNow: 5];
                  while (![[NSFileManager defaultManager] fileExistsAtPath: marker] && armed.timeIntervalSinceNow > 0)
                    [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.01]];
                  if (![[NSFileManager defaultManager] fileExistsAtPath: marker]) return 19;
                  NSDate *before = [NSDate date];
                  [symbolicator invalidate];
                  if (-before.timeIntervalSinceNow > 0.2) return 20;
                  NSDate *oldFinished = [NSDate dateWithTimeIntervalSinceNow: 3.6];
                  while (oldFinished.timeIntervalSinceNow > 0)
                    [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.01]];
                  /* The stale worker must not have populated the new cache. */
                  if ([symbolicator sourceLocationForFrame: pc index: 0]) return 21;
                }
              NSUInteger ticks = 0;
              NSString *location = nil;
              NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow: 8];
              while (!location && deadline.timeIntervalSinceNow > 0)
                {
                  [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode
                    beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.01]];
                  ticks++;
                  location = [symbolicator sourceLocationForFrame: pc index: 0];
                }
              [GSPSymbolicator setResolvesSourcesAsynchronouslyOnMainThread: NO];
              if (!location || ticks < 100 || verificationCalls != (invalidate ? 2 : 1)) return 18;
              printf("PASS async main-thread cache miss: %lu run-loop turns during slow DWARF load.\n", (unsigned long)ticks);
            }
          return 0;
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
