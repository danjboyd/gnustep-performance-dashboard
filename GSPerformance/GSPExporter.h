/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPExporter.h - exporting traces to other tools.

   json       summary and tables (stable schema, for scripts and tests)
   chrome     Chrome Trace Event JSON: opens in Perfetto UI and chrome://tracing
   speedscope speedscope.app sampled profiles, one per thread
   collapsed  folded stacks for flamegraph.pl / inferno; table samples (CPU
              sample weight, the default) or allocations (total allocated bytes
              per stack: every allocation in the recording, freed or not)
   csv        one table (samples, allocations, signposts, signpost-rollup, hangs,
              hang-functions, leaks, logs, io) */

#import <Foundation/Foundation.h>
#include <stdio.h>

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
                   table: (NSString *)table      /* csv and collapsed */
                   error: (NSError **)error;
+ (NSData *) exportTrace: (GSPTrace *)trace
                 process: (GSPProcess *)process
                  format: (NSString *)format
                   table: (NSString *)table
                 options: (GSPExportOptions)options
                   error: (NSError **)error;

/* The same, written to a stream as it is produced (csv and collapsed do not
   hold the whole export in memory).  NO on failure, with *error set. */
+ (BOOL) writeTrace: (GSPTrace *)trace
            process: (GSPProcess *)process
             format: (NSString *)format
              table: (NSString *)table
           toStream: (FILE *)stream
              error: (NSError **)error;
+ (BOOL) writeTrace: (GSPTrace *)trace
            process: (GSPProcess *)process
             format: (NSString *)format
              table: (NSString *)table
            options: (GSPExportOptions)options
           toStream: (FILE *)stream
              error: (NSError **)error;

/* Collapsed allocation stacks with a chosen weight: "bytes" (default) or
   "count"; persistent keeps allocations still alive at the end. */
+ (BOOL) writeAllocationStacks: (GSPTrace *)trace
                       process: (GSPProcess *)process
                        weight: (NSString *)weight
                    persistent: (BOOL)persistent
                      toStream: (FILE *)stream
                         error: (NSError **)error;

+ (NSDictionary *) summaryOfTrace: (GSPTrace *)trace process: (GSPProcess *)process;
+ (NSDictionary *) summaryOfTrace: (GSPTrace *)trace process: (GSPProcess *)process
                          options: (GSPExportOptions)options;

@end
