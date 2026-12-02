/* SPDX-License-Identifier: LGPL-2.1-or-later */
#import "GSPRunSet.h"
#import "GSPTrace.h"

NSString * const GSPRunSetKind = @"org.gnustep.performance-dashboard.run-set";
NSString * const GSPRunSetFileName = @"RunSet.plist";
static NSString * const GSPRunSetErrorDomain = @"GSPRunSetErrorDomain";

static NSError *
run_set_error(NSString *message)
{
  return [NSError errorWithDomain: GSPRunSetErrorDomain code: 1
                         userInfo: @{NSLocalizedDescriptionKey: message}];
}

@interface GSPRunSetRun ()
@property (nonatomic) NSUInteger index;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) NSDate *startDate;
@property (nonatomic) double wallSeconds;
@property (nonatomic) int exitCode;
@property (nonatomic) BOOL captureComplete;
@property (nonatomic) NSUInteger sequence, pair;
@property (nonatomic) BOOL usable;
@property (nonatomic, copy) NSString *problem;
@property (nonatomic, strong) GSPTrace *trace;
@end

@implementation GSPRunSetRun
@end

/* Info.plist key -> Launch key that every run must match. */
static NSDictionary *
launch_checks(void)
{
  return @{@"TargetPath": @"TargetPath", @"Arguments": @"Arguments",
           @"Template": @"Template", @"Instruments": @"Instruments",
           @"SampleIntervalMicroseconds": @"SampleIntervalMicroseconds",
           @"WorkingDirectory": @"WorkingDirectory",
           @"EnvironmentAdditions": @"EnvironmentAdditions"};
}

@implementation GSPRunSet
{
  NSString *_path, *_identifier;
  NSDictionary *_launch, *_bench;
  NSUInteger _requestedRuns, _warmupRuns;
  NSArray *_runs;
}

@synthesize path = _path, identifier = _identifier, launch = _launch,
  requestedRuns = _requestedRuns, warmupRuns = _warmupRuns, runs = _runs, bench = _bench;

+ (BOOL) isRunSetAtPath: (NSString *)path
{
  BOOL dir = NO;
  return [[NSFileManager defaultManager] fileExistsAtPath:
    [path stringByAppendingPathComponent: GSPRunSetFileName] isDirectory: &dir] && !dir;
}

+ (NSString *) pathForRun: (NSUInteger)index inRunSet: (NSString *)path
{
  if (index <= 1)
    return path;
  return [[path stringByAppendingPathComponent: @"runs"] stringByAppendingPathComponent:
    [NSString stringWithFormat: @"%lu.gstrace", (unsigned long)index]];
}

+ (instancetype) runSetWithPath: (NSString *)path error: (NSError **)error
{
  NSString *file = [path stringByAppendingPathComponent: GSPRunSetFileName];
  NSData *data = [NSData dataWithContentsOfFile: file];
  NSDictionary *plist = data ? [NSPropertyListSerialization propertyListWithData: data
    options: NSPropertyListImmutable format: NULL error: NULL] : nil;
  if (![plist isKindOfClass: [NSDictionary class]] || ![plist[@"RunSetKind"] isEqual: GSPRunSetKind])
    {
      if (error) *error = run_set_error([NSString stringWithFormat: @"%@ is not a run-set description", file]);
      return nil;
    }
  if (![plist[@"FormatVersion"] isKindOfClass: [NSNumber class]] || [plist[@"FormatVersion"] intValue] != 1)
    {
      if (error) *error = run_set_error([NSString stringWithFormat:
        @"%@ has run-set format version %@; this gstrace reads version 1", file, plist[@"FormatVersion"]]);
      return nil;
    }
  NSArray *entries = plist[@"Runs"];
  NSDictionary *launch = plist[@"Launch"];
  if (![entries isKindOfClass: [NSArray class]] || ![launch isKindOfClass: [NSDictionary class]]
      || ![plist[@"Identifier"] isKindOfClass: [NSString class]])
    {
      if (error) *error = run_set_error([NSString stringWithFormat: @"%@ is missing Runs, Launch or Identifier", file]);
      return nil;
    }

  GSPRunSet *set = [self new];
  set->_path = [path copy];
  set->_identifier = [plist[@"Identifier"] copy];
  set->_launch = [launch copy];
  set->_requestedRuns = [plist[@"RequestedRuns"] unsignedIntegerValue];
  set->_warmupRuns = [plist[@"WarmupRuns"] unsignedIntegerValue];
  set->_bench = [plist[@"Bench"] isKindOfClass: [NSDictionary class]] ? [plist[@"Bench"] copy] : nil;

  NSMutableArray *runs = [NSMutableArray array];
  NSFileManager *fm = [NSFileManager defaultManager];
  for (NSDictionary *e in entries)
    {
      if (![e isKindOfClass: [NSDictionary class]])
        continue;
      GSPRunSetRun *run = [GSPRunSetRun new];
      run.index = [e[@"Index"] unsignedIntegerValue];
      NSString *rel = [e[@"Path"] isKindOfClass: [NSString class]] ? e[@"Path"] : nil;
      /* Run bundles live inside the set; refuse anything that climbs out. */
      if (rel == nil || [rel isAbsolutePath] || [[rel pathComponents] containsObject: @".."])
        { run.path = nil; run.problem = @"its path is outside the run set"; }
      else
        run.path = [rel isEqual: @"."] ? path : [path stringByAppendingPathComponent: rel];
      run.startDate = [e[@"StartDate"] isKindOfClass: [NSDate class]] ? e[@"StartDate"] : nil;
      run.wallSeconds = [e[@"WallSeconds"] doubleValue];
      run.exitCode = e[@"ExitCode"] ? [e[@"ExitCode"] intValue] : -1;
      run.captureComplete = [e[@"Capture"] isEqual: @"complete"];
      run.sequence = [e[@"Sequence"] isKindOfClass: [NSNumber class]] ? [e[@"Sequence"] unsignedIntegerValue] : 0;
      run.pair = [e[@"Pair"] isKindOfClass: [NSNumber class]] ? [e[@"Pair"] unsignedIntegerValue] : 0;
      if (!run.problem)
        {
          NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
            [run.path stringByAppendingPathComponent: @"Info.plist"]];
          if (![fm fileExistsAtPath: run.path] || info == nil)
            run.problem = @"its bundle is missing";
          else if (run.exitCode != 0)
            run.problem = [NSString stringWithFormat: @"the target exited with status %d", run.exitCode];
          else if (!run.captureComplete || (info[@"CaptureStatus"] && ![info[@"CaptureStatus"] isEqual: @"complete"]))
            run.problem = @"its capture is incomplete";
          else if ([e[@"Interrupted"] boolValue])
            run.problem = @"it was stopped early (Ctrl-C or SIGTERM)";
          else if (![info[@"RunSetIdentifier"] isEqual: set->_identifier]
                   || [info[@"RunSetIndex"] unsignedIntegerValue] != run.index)
            run.problem = @"it belongs to a different run set";
          else
            {
              NSDictionary *checks = launch_checks();
              for (NSString *key in [[checks allKeys] sortedArrayUsingSelector: @selector(compare:)])
                {
                  id want = launch[checks[key]], got = info[key];
                  if ((want || got) && ![want isEqual: got])
                    {
                      run.problem = [NSString stringWithFormat: @"its %@ differs from the set's launch", key];
                      break;
                    }
                }
            }
        }
      run.usable = run.problem == nil;
      [runs addObject: run];
    }
  [runs sortUsingComparator: ^NSComparisonResult(GSPRunSetRun *a, GSPRunSetRun *b) {
    return a.index < b.index ? NSOrderedAscending : a.index > b.index ? NSOrderedDescending : NSOrderedSame;
  }];
  set->_runs = [runs copy];
  return set;
}

- (NSArray *) usableRuns
{
  return [_runs filteredArrayUsingPredicate: [NSPredicate predicateWithFormat: @"usable == YES"]];
}

- (GSPTrace *) traceForRun: (GSPRunSetRun *)run error: (NSError **)error
{
  if (run.trace == nil)
    run.trace = [GSPTrace traceWithPath: run.path error: error];
  return run.trace;
}

- (NSArray *) usableTraces: (NSError **)error
{
  NSMutableArray *traces = [NSMutableArray array];
  for (GSPRunSetRun *run in [self usableRuns])
    {
      GSPTrace *t = [self traceForRun: run error: error];
      if (t == nil)
        return nil;
      [traces addObject: t];
    }
  return traces;
}

+ (BOOL) writeRunSetAtPath: (NSString *)path identifier: (NSString *)identifier
                    launch: (NSDictionary *)launch requested: (NSUInteger)requested
                    warmup: (NSUInteger)warmup keepGoing: (BOOL)keepGoing
                      runs: (NSArray *)runs error: (NSError **)error
{
  return [self writeRunSetAtPath: path identifier: identifier launch: launch requested: requested
                          warmup: warmup keepGoing: keepGoing runs: runs bench: nil error: error];
}

+ (BOOL) writeRunSetAtPath: (NSString *)path identifier: (NSString *)identifier
                    launch: (NSDictionary *)launch requested: (NSUInteger)requested
                    warmup: (NSUInteger)warmup keepGoing: (BOOL)keepGoing
                      runs: (NSArray *)runs bench: (NSDictionary *)bench error: (NSError **)error
{
  NSMutableDictionary *plist = [@{
    @"RunSetKind": GSPRunSetKind, @"FormatVersion": @1, @"Identifier": identifier,
    @"RecorderVersion": [NSString stringWithUTF8String: PD_PRODUCT_VERSION],
    @"Launch": launch ?: @{}, @"RequestedRuns": @(requested), @"WarmupRuns": @(warmup),
    @"KeepGoing": @(keepGoing), @"Runs": runs ?: @[]} mutableCopy];
  if (bench)
    plist[@"Bench"] = bench;
  NSData *data = [NSPropertyListSerialization dataWithPropertyList: plist
    format: NSPropertyListXMLFormat_v1_0 options: 0 error: error];
  return data && [data writeToFile: [path stringByAppendingPathComponent: GSPRunSetFileName]
                           options: NSDataWritingAtomic error: error];
}

@end
