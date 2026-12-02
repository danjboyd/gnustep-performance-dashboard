/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPExporter.h - exporting traces to other tools.

   json       summary and tables (stable schema, for scripts and tests)
   chrome     Chrome Trace Event JSON: opens in Perfetto UI and chrome://tracing
   speedscope speedscope.app sampled profiles, one per thread
   collapsed  folded stacks for flamegraph.pl / inferno
   csv        one table (samples, allocations, signposts, signpost-rollup, hangs, leaks) */

#import <Foundation/Foundation.h>

@class GSPTrace;
@class GSPProcess;

typedef NS_OPTIONS(NSUInteger, GSPExportOptions)
{
  /* json: top functions over physical frames, without [inline] expansion.
     Two hosts agree on these whether or not one has the debug files, so
     portability checks compare them.  The other formats are always
     physical.  */
  GSPExportPhysicalFrames = 1 << 0
};

@interface GSPExporter : NSObject

+ (NSArray *) formats;
+ (NSArray *) csvTables;

+ (NSData *) exportTrace: (GSPTrace *)trace
                 process: (GSPProcess *)process
                  format: (NSString *)format
                   table: (NSString *)table      /* csv only */
                   error: (NSError **)error;
+ (NSData *) exportTrace: (GSPTrace *)trace
                 process: (GSPProcess *)process
                  format: (NSString *)format
                   table: (NSString *)table
                 options: (GSPExportOptions)options
                   error: (NSError **)error;

+ (NSDictionary *) summaryOfTrace: (GSPTrace *)trace process: (GSPProcess *)process;
+ (NSDictionary *) summaryOfTrace: (GSPTrace *)trace process: (GSPProcess *)process
                          options: (GSPExportOptions)options;

@end
