/* SPDX-License-Identifier: GPL-3.0-or-later */
/* gstrace - command-line recording and analysis (an xctrace equivalent).  */

#import <Foundation/Foundation.h>
#import <GSPerformance/GSPSelectorNames.h>
#import <GSPerformance/GSPerformance.h>

#include <GSPerformance/gsp_format.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#if defined(__linux__)
#  include <sys/wait.h>
#  include <GSPerformance/gsp_capture.h>
#endif
#if defined(_WIN32)
#  include <fcntl.h>
#  include <io.h>
#  include <windows.h>
#endif

#ifndef PD_PRODUCT_VERSION
#error "The build must supply the effective package version."
#endif
#define GSTRACE_VERSION PD_PRODUCT_VERSION

static volatile sig_atomic_t interrupted;

static void
on_interrupt(int sig)
{
  (void)sig;
  interrupted = 1;
}

static void
out(NSString *s)
{
  fputs([s UTF8String], stdout);
}

static void
err(NSString *s)
{
  fprintf(stderr, "gstrace: %s\n", [s UTF8String]);
}

static void
usage(void)
{
  out(@"usage: gstrace <command> [options]\n"
      @"\n"
      @"Recording\n"
      @"  record [options] --launch <executable> [arguments...]\n"
      @"  record [options] --attach <pid>\n"
      @"  bench [options] -- <before command...> --vs <after command...>\n"
      @"    records both commands interleaved into <output>/before.gstrace and after.gstrace\n"
      @"    and diffs them pair by pair (exit 0 pass, 1 regression, 3 too few usable pairs)\n"
      @"    --pairs <n> (default 5)  --warmup <k> warm-up pairs (default 1)  --output <dir>\n"
      @"    --order abba|alternate|random [--seed s] (default abba)  --keep-going  --force\n"
      @"    --kind <kind> --fail-above <p> [--fail-above-abs <v>] [--noise-k <k>] [--group-by <g>]\n"
      @"    record options: --template --instrument --time-limit --env --cwd --sample-interval ...\n"
      @"    --thread-states          record Linux thread states (10 ms polls)\n"
      @"    --wall-threads blocked   opt-in blocked caller stacks/partial leaves (Linux launch)\n"
      @"    --template <name>        template (default \"Time Profiler\"; see `list templates`)\n"
      @"    --instrument <id>        add an instrument (repeatable); with --template, it\n"
      @"                            records the template's instruments too, and without\n"
      @"                            it, only the instruments named\n"
      @"    --output <path>          trace bundle to create (.gstrace)\n"
      @"    --time-limit <duration>  stop after e.g. 10s, 500ms, 2m\n"
#if defined(__linux__)
      @"    --max-size <bytes|K|M|G> graceful size threshold (default: none)\n"
      @"                            Allocations (also in Leaks and Zombies) can write\n"
      @"                            about 150 MB/s on a busy server; set --max-size\n"
      @"    --min-free <bytes|K|M|G> free-space floor; 0 disables it\n"
      @"                            default: max(1 GiB, 5% capacity); units 1024\n"
#endif
      @"    --sample-interval <dur>  Time Profiler interval (default 1ms)\n"
      @"    --leak-interval <secs>   seconds between leak checks (default 10)\n"
      @"    --repeat <n>             record the command n times (1-50) into one run set:\n"
      @"                            run 1 is the bundle, runs 2..n go in <bundle>/runs/\n"
      @"    --warmup <k>             discarded runs before --repeat (default 1)\n"
      @"    --keep-going             with --repeat, carry on after a failed run\n"
      @"    --force                  replace an existing marked gstrace bundle\n"
      @"                            (bundles recorded before v0.1.10 have no marker;\n"
      @"                            remove those by hand)\n"
      @"    --inherit-stderr         give the target gstrace's stderr (a TTY stays a TTY);\n"
      @"                            the start-failure stderr tail is then unavailable\n"
      @"    --follow-children        also record processes the target launches\n"
      @"    --env <NAME=VALUE>       set an environment variable in the target\n"
      @"    --cwd <directory>        working directory for the target\n"
      @"    --frequency <hz>         sampling frequency when attaching (default 1000)\n"
      @"\n"
      @"Analysis\n"
      @"  info <trace>                 (a run set lists its runs; reports show run 1, --run n another)\n"
      @"  report <trace> <calltree|top|hangs|allocations|growth|leaks|signposts|display|logs|zombies|threads|files|network>\n"
      @"    --run <n>  --pid <pid>  --thread <main|tid|name|all>  --kind <cpu|wall|wall-blocked|wall-running>\n"
      @"      Thread names: exact raw/displayed name, then unique raw-name prefix (case-insensitive).\n"
      @"    --range <start-end seconds>\n"
      @"    --invert  --separate-threads  --hide-system  --flatten-recursion\n"
      @"    --charge-to-caller <symbol>  --prune <symbol>  --focus <symbol>\n"
      @"    --depth <n>  --min-percent <p>  --limit <n>  --by-stack  --persistent  --lines  --by-line  --events\n    --rollup [--exclusive] [--sort total|p95|max|count] (signposts)\n"
      @"    --group-by name|message|message-prefix:<sep>   signposts --rollup rows per interval message\n"
      @"    --weight bytes|count [--persistent]   calltree/top over allocation stacks instead of samples\n"
      @"    --within <interval name> [--message <m>]   calltree/top: only time inside those intervals, same thread\n"
      @"    growth --cycle <interval name> [--message <m>] [--skip <n>]   net live bytes per call site from the\n"
      @"         end of interval n+1 (default 1) to the end of the last, and per cycle; or growth --range a-b\n"
      @"    growth --within <interval name> [--message <m>] [--skip <n>] [--kept-at end|interval]\n"
      @"         the same window as --cycle, (end of interval n+1, end of the last]; a block counts if it was\n"
      @"         allocated on an interval's begin thread with begin <= time < end and is live at the window end\n"
      @"         (or, with --kept-at interval, at the end of the latest-begun interval holding it)\n"
      @"    --symbol-summary   show unresolved display frames by module\n"
      @"    --hide-known   leave out leaks GNUstep is known to have (leaks report)\n"
      @"  export <trace> --format <json|chrome|speedscope|collapsed|csv> [--table <name>]\n"
      @"         [--output <file>] [--pid <pid>] [--physical-frames]\n"
      @"         csv tables: samples (default), allocations, signposts, signpost-rollup, hangs, leaks, logs, io\n"
      @"         collapsed tables: samples (CPU weight, default), allocations (total allocated bytes per stack)\n"
      @"         --physical-frames: json top functions without [inline] frames\n"
      @"         collapsed --table allocations [--weight bytes|count] [--persistent]   (still alive at the end)\n"
      @"  symbolicate <trace> [--embed] [address...]\n"
      @"  diff <before> <after> [--kind cpu|allocations|leaks|signposts|files|network]\n"
      @"       [--limit n] [--fail-above percent]   compare two traces (exit 1 above the limit)\n"
      @"       [--group-by name|message|message-prefix:<sep>]   signposts: rows per interval message\n"
      @"       [--keep-locators]   cpu: keep ~export+0xN rows apart (default: one ~export row)\n"
      @"       [--fail-above-abs <value><unit>]   also require the change to exceed this (0.5ms, 64KiB)\n"
      @"       [--noise-k k] [--run n]   run sets: medians, gate also needs |change| > k x noise\n"
      @"                            (default k 3; exit 3 with fewer than 3 usable runs a side)\n"
      @"\n"
      @"Other\n"
      @"  env [--library-path]         compiler and loader settings for libgsperf (signposts)\n"
      @"  list <templates|instruments>\n"
      @"  install-helper               install the privileged sampling helper (asks for a password)\n"
      @"  uninstall-helper             remove it again\n"
      @"  version\n");
}

static BOOL
parse_duration(NSString *s, double *seconds)
{
  double scale = 1;
  NSString *num = s;
  if ([s hasSuffix: @"ms"])
    {
      scale = 1e-3;
      num = [s substringToIndex: [s length] - 2];
    }
  else if ([s hasSuffix: @"us"])
    {
      scale = 1e-6;
      num = [s substringToIndex: [s length] - 2];
    }
  else if ([s hasSuffix: @"s"])
    num = [s substringToIndex: [s length] - 1];
  else if ([s hasSuffix: @"m"])
    {
      scale = 60;
      num = [s substringToIndex: [s length] - 1];
    }
  else if ([s hasSuffix: @"h"])
    {
      scale = 3600;
      num = [s substringToIndex: [s length] - 1];
    }
  NSScanner *sc = [NSScanner scannerWithString: num];
  double v;
  if (![sc scanDouble: &v] || ![sc isAtEnd] || v < 0)
    return NO;
  *seconds = v * scale;
  return YES;
}

/* ------------------------------------------------------------------ */
/* record                                                              */

@interface RecordWaiter : NSObject <GSPRecorderDelegate>
@property (nonatomic) BOOL finished;
@property (nonatomic, strong) NSError *error;
@end

@implementation RecordWaiter
- (void) recorder: (GSPRecorder *)recorder didFinishWithError: (NSError *)error
{
  self.error = error;
  self.finished = YES;
}
@end

#if defined(__linux__)
static int
launch_exit_code(GSPRecorder *recorder)
{
  int status = recorder.exitStatus;
  NSString *reason = recorder.stopReason;

  if ([reason isEqual: @"escalated-kill"])
    {
      err(@"target did not exit within 3 s of SIGTERM; killed");
      return 128 + SIGKILL;
    }
  if (status >= 0 && WIFEXITED(status))
    {
      int code = WEXITSTATUS(status);
      if (code != 0)
        err([NSString stringWithFormat: @"target exited with status %d", code]);
      return code;
    }
  if (status >= 0 && WIFSIGNALED(status))
    {
      int sig = WTERMSIG(status);
      if (sig == SIGTERM && [reason isEqual: @"requested-terminate"])
        return 0;
      err([NSString stringWithFormat: @"target terminated by signal %d", sig]);
      return 128 + sig;
    }
  err(@"target exit status is unavailable");
  return 1;
}
#endif

typedef struct record_result
{
  int code;            /* what `record` would exit with for this run */
  BOOL complete;       /* capture complete and no recorder error */
  BOOL interrupted;    /* Ctrl-C/SIGTERM stopped it */
  BOOL started;        /* the recorder started (and so created its bundle) */
  NSDate *startDate;
  double wallSeconds;
  NSString *path;
} record_result;

static BOOL
opts_attached(GSPRecorder *rec)
{
  return rec.options.attachPID != 0;
}

static int
finish_run(record_result *result, GSPRecorder *rec, RecordWaiter *waiter, int code)
{
  result->code = code;
  result->wallSeconds = -[result->startDate timeIntervalSinceNow];
  result->path = rec.tracePath;
  result->complete = waiter.finished && waiter.error == nil && rec.recordingError == nil
    && (opts_attached(rec) || rec.hasRecordedProcess);
  result->interrupted = interrupted != 0;
  return code;
}

/* One recording with the options as given; prints the usual progress. */
static int
record_once(GSPRecordingOptions *opts, NSString *templateName, record_result *result)
{
  result->code = 1; result->complete = NO; result->interrupted = NO; result->started = NO;
  result->startDate = [NSDate date]; result->wallSeconds = 0; result->path = nil;
  GSPRecorder *rec = [[GSPRecorder alloc] initWithOptions: opts];
  RecordWaiter *waiter = [RecordWaiter new];
  rec.delegate = waiter;

  signal(SIGINT, on_interrupt);
  signal(SIGTERM, on_interrupt);
  NSError *error = nil;
  if (![rec start: &error])
    {
      err([error localizedDescription]);
      NSString *description = [error localizedDescription];
      if ([description rangeOfString: @"does not exist"].location != NSNotFound
          || [description rangeOfString: @"No such file"].location != NSNotFound)
        err(@"Likely cause: executable or working directory not found (ENOENT).");
      else if ([description rangeOfString: @"Permission denied"].location != NSNotFound
               || [description rangeOfString: @"not executable"].location != NSNotFound)
        err(@"Likely cause: permission error (EACCES); check executable and destination access.");
      return finish_run(result, rec, waiter, 1);
    }
  result->started = YES;
  fprintf(stderr, "Recording %s with %s (pid %d) into %s\n",
          [[opts.executablePath lastPathComponent] UTF8String],
          [templateName UTF8String], rec.pid, [rec.tracePath UTF8String]);
  if (opts.timeLimit > 0)
    fprintf(stderr, "Time limit %.1fs. Press Ctrl-C to stop early.\n", opts.timeLimit);

  BOOL stopSent = NO;
#if defined(__linux__)
  if (!opts.attachPID)
    fprintf(stderr, "Storage: size threshold %s; free-space floor %llu bytes. "
                    "Graceful stop may overshoot; --min-free 0 disables the floor.\n",
      opts.maximumTraceBytes ? [[NSString stringWithFormat: @"%llu bytes",
        (unsigned long long)opts.maximumTraceBytes] UTF8String] : "none",
      (unsigned long long)rec.effectiveMinimumFreeBytes);
#endif
  while (!waiter.finished)
    {
      [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode
                               beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.1]];
      if (interrupted && !stopSent)
        {
          stopSent = YES;
          fprintf(stderr, "Stopping...\n");
          [rec stop];
        }
    }
#if defined(__linux__)
  if (!opts.attachPID)
    fprintf(stderr, "Recording stopped: %s; capture %s.\n",
      [rec.stopTrigger UTF8String], rec.recordingError ? "incomplete" : "complete");
#endif
#if defined(__linux__)
  if (!opts.attachPID && !rec.hasRecordedProcess)
    {
      if (rec.exitStatus >= 0 && WIFEXITED(rec.exitStatus) && !WEXITSTATUS(rec.exitStatus))
        err(@"target exited with status 0 without recording a process");
      NSString *tail = rec.stderrTail;
      if ([tail rangeOfString: @"error while loading shared libraries"].location != NSNotFound)
        err(@"Likely cause: a required shared library could not be loaded before the recording agent started.");
      else if (rec.exitStatus >= 0 && WIFEXITED(rec.exitStatus) && WEXITSTATUS(rec.exitStatus) == 127)
        err(@"Likely cause: executable/loader startup failure (exit 127); check shared libraries and the command path.");
      if (tail.length)
        fprintf(stderr, "Target stderr tail (last 20 lines, at most 16 KiB; not saved in trace):\n%s\n", tail.UTF8String);
      else fprintf(stderr, "Target stderr tail: empty.\n");
    }
#endif
  if (waiter.error)
    {
      err([waiter.error localizedDescription]);
#if defined(__linux__)
      if (!opts.attachPID)
        {
          int code = launch_exit_code(rec);
          if (code != 0)
            return finish_run(result, rec, waiter, code);
        }
#endif
      return finish_run(result, rec, waiter, 1);
    }
  fprintf(stderr, "Trace saved to %s\n", [rec.tracePath UTF8String]);
#if defined(__linux__)
  if (!opts.attachPID)
    return finish_run(result, rec, waiter, launch_exit_code(rec));
#endif
  return finish_run(result, rec, waiter, 0);
}

static NSDictionary *
run_entry(NSUInteger index, NSString *relative, record_result *r)
{
  return @{@"Index": @(index), @"Path": relative, @"StartDate": r->startDate,
           @"WallSeconds": @(r->wallSeconds), @"ExitCode": @(r->code),
           @"Capture": r->complete ? @"complete" : @"incomplete",
           @"Interrupted": @(r->interrupted)};
}

/* record --repeat: K warm-up recordings (discarded), then N runs into one
   run set.  Every run gets the same options object, so the same executable,
   arguments, environment additions, working directory and instruments. */
static int
record_run_set(GSPRecordingOptions *opts, NSString *templateName, NSUInteger repeat,
               NSUInteger warmup, BOOL keepGoing)
{
  NSFileManager *fm = [NSFileManager defaultManager];
  /* Pin the paths now; a relative target would otherwise resolve per run. */
  if (![opts.executablePath isAbsolutePath])
    opts.executablePath = [[[fm currentDirectoryPath]
      stringByAppendingPathComponent: opts.executablePath] stringByStandardizingPath];
  NSString *setPath = opts.outputPath ?: [GSPRecorder defaultTracePathForExecutable: opts.executablePath
                                                                          template: templateName];
  if (![[setPath pathExtension] isEqual: @"gstrace"])
    setPath = [setPath stringByAppendingPathExtension: @"gstrace"];
  if (![setPath isAbsolutePath])
    setPath = [[fm currentDirectoryPath] stringByAppendingPathComponent: setPath];
  BOOL force = opts.overwriteExistingTrace;
  NSString *identifier = [[NSUUID UUID] UUIDString];
  NSDictionary *launch = @{
    @"TargetPath": opts.executablePath, @"Arguments": opts.arguments ?: @[],
    @"WorkingDirectory": opts.workingDirectory ?: @"", @"EnvironmentAdditions": opts.environment ?: @{},
    @"Template": templateName, @"Instruments": opts.instrumentIdentifiers ?: @[],
    @"SampleIntervalMicroseconds": @(opts.sampleIntervalMicroseconds ?: 1000),
    @"TimeLimitSeconds": @(opts.timeLimit)};

  for (NSUInteger w = 1; w <= warmup && !interrupted; w++)
    {
      NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat: @"gstrace-warmup-%@-%lu.gstrace", identifier, (unsigned long)w]];
      fprintf(stderr, "Warm-up %lu of %lu (discarded)\n", (unsigned long)w, (unsigned long)warmup);
      opts.outputPath = dir; opts.overwriteExistingTrace = NO;
      opts.runSetIdentifier = nil; opts.runSetIndex = 0;
      record_result r;
      int code = record_once(opts, templateName, &r);
      [fm removeItemAtPath: dir error: NULL];
      if (code != 0 || !r.complete)
        {
          err([NSString stringWithFormat: @"warm-up %lu failed; no runs recorded", (unsigned long)w]);
          return code ? code : 1;
        }
    }
  if (interrupted)
    return 130;

  NSMutableArray *entries = [NSMutableArray array];
  int firstFailure = 0;
  NSUInteger usable = 0;
  for (NSUInteger k = 1; k <= repeat && !interrupted; k++)
    {
      NSString *path = [GSPRunSet pathForRun: k inRunSet: setPath];
      if (k == 2 && ![fm createDirectoryAtPath: [setPath stringByAppendingPathComponent: @"runs"]
                     withIntermediateDirectories: YES attributes: nil error: NULL])
        {
          err(@"cannot create the run set's runs directory");
          return 1;
        }
      fprintf(stderr, "Run %lu of %lu\n", (unsigned long)k, (unsigned long)repeat);
      opts.outputPath = path;
      opts.overwriteExistingTrace = k == 1 && force;
      opts.runSetIdentifier = identifier; opts.runSetIndex = k;
      record_result r;
      int code = record_once(opts, templateName, &r);
      if (!r.started)
        {
          if (k == 1)
            return code ? code : 1;   /* no bundle of ours to hold the set */
          if (!firstFailure) firstFailure = code ? code : 1;
          if (!keepGoing) break;
          continue;
        }
      NSString *relative = k == 1 ? @"." : [@"runs" stringByAppendingPathComponent: [path lastPathComponent]];
      [entries addObject: run_entry(k, relative, &r)];
      NSError *error = nil;
      if (![GSPRunSet writeRunSetAtPath: setPath identifier: identifier launch: launch
                              requested: repeat warmup: warmup keepGoing: keepGoing
                                   runs: entries error: &error])
        {
          err([NSString stringWithFormat: @"cannot write %@: %@", GSPRunSetFileName,
               [error localizedDescription]]);
          return 1;
        }
      if (r.interrupted)
        break;                  /* stopped by the user: not a failed run */
      if (code == 0 && r.complete)
        usable++;
      else
        {
          if (!firstFailure) firstFailure = code ? code : 1;
          if (!keepGoing && !r.interrupted)
            {
              err([NSString stringWithFormat: @"run %lu failed; stopping the set (--keep-going records the rest)",
                   (unsigned long)k]);
              break;
            }
        }
    }
  fprintf(stderr, "Run set saved to %s: %lu of %lu requested runs usable%s\n",
          [setPath UTF8String], (unsigned long)usable, (unsigned long)repeat,
          interrupted ? " (interrupted)" : "");
  if (interrupted && !firstFailure)
    return 130;
  return firstFailure;
}

/* Parses record's options into *optsOut and *templateOut; returns -1 when
   they are valid, else the exit status (after printing the error). */
static int
parse_record_args(NSArray *args, GSPRecordingOptions **optsOut, NSString **templateOut,
                  NSInteger *repeatOut, NSInteger *warmupOut, BOOL *keepGoingOut)
{
  GSPRecordingOptions *opts = [GSPRecordingOptions new];
  NSMutableArray *instruments = [NSMutableArray array];
  BOOL inheritStderr = NO;
  NSMutableDictionary *env = [NSMutableDictionary dictionary];
  NSString *templateName = @"Time Profiler";
  BOOL explicitTemplate = NO;
  NSUInteger i = 0, n = [args count];
  NSInteger repeat = 0, warmup = -1;   /* 0: plain recording; -1: default warm-up */
  BOOL keepGoing = NO;

  while (i < n)
    {
      NSString *a = [args objectAtIndex: i++];
      NSString *v = i < n ? [args objectAtIndex: i] : nil;
#define NEED_VALUE() if (v == nil) { err([NSString stringWithFormat: @"%@ needs a value", a]); return 2; } i++
      if ([a isEqual: @"--template"]) { NEED_VALUE(); templateName = v; explicitTemplate = YES; }
      else if ([a isEqual: @"--wall-threads"])
        {
          NEED_VALUE();
#if defined(__linux__)
          if (![v isEqual: @"blocked"]) { err(@"--wall-threads accepts blocked"); return 2; }
          [env setObject: @"blocked" forKey: @"GSP_WALL_THREADS"];
#else
          err(@"--wall-threads requires Linux"); return 2;
#endif
        }
      else if ([a isEqual: @"--thread-states"])
        {
#if defined(__linux__)
          [env setObject: @"1" forKey: @"GSP_THREAD_STATES"];
#else
          err(@"--thread-states requires Linux"); return 2;
#endif
        }
      else if ([a isEqual: @"--instrument"]) { NEED_VALUE(); [instruments addObject: v]; }
      else if ([a isEqual: @"--force"]) opts.overwriteExistingTrace = YES;
      else if ([a isEqual: @"--repeat"] || [a isEqual: @"--warmup"])
        {
          NEED_VALUE();
          NSScanner *sc = [NSScanner scannerWithString: v];
          NSInteger k;
          BOOL isRepeat = [a isEqual: @"--repeat"];
          if (![sc scanInteger: &k] || ![sc isAtEnd] || k < (isRepeat ? 1 : 0) || k > 50)
            {
              err([NSString stringWithFormat: @"bad %@: give %@ to 50", a, isRepeat ? @"1" : @"0"]);
              return 2;
            }
          if (isRepeat) repeat = k; else warmup = k;
        }
      else if ([a isEqual: @"--keep-going"]) keepGoing = YES;
      else if ([a isEqual: @"--inherit-stderr"]) inheritStderr = YES;
      else if ([a isEqual: @"--output"] || [a isEqual: @"-o"]) { NEED_VALUE(); opts.outputPath = v; }
      else if ([a isEqual: @"--time-limit"])
        {
          double d;
          NEED_VALUE();
          if (!parse_duration(v, &d)) { err(@"bad --time-limit"); return 2; }
          opts.timeLimit = d;
        }
#if defined(__linux__)
      else if ([a isEqual: @"--max-size"] || [a isEqual: @"--min-free"])
        {
          uint64_t size;
          NEED_VALUE();
          if (!gsp_parse_byte_size([v UTF8String], &size))
            { err([NSString stringWithFormat: @"bad %@: use bytes or uppercase K/M/G (1024-based)", a]); return 2; }
          if ([a isEqual: @"--max-size"]) opts.maximumTraceBytes = size;
          else
            {
              opts.automaticMinimumFreeSpace = NO;
              opts.minimumFreeBytes = size;
            }
        }
#endif
      else if ([a isEqual: @"--sample-interval"])
        {
          double d;
          NEED_VALUE();
          if (!parse_duration(v, &d) || d <= 0) { err(@"bad --sample-interval"); return 2; }
          opts.sampleIntervalMicroseconds = (unsigned)(d * 1e6);
        }
      else if ([a isEqual: @"--leak-interval"]) { NEED_VALUE(); opts.leakIntervalSeconds = (unsigned)[v intValue]; }
      else if ([a isEqual: @"--follow-children"]) opts.followChildren = YES;
      else if ([a isEqual: @"--env"])
        {
          NEED_VALUE();
          NSRange eq = [v rangeOfString: @"="];
          if (eq.location == NSNotFound) { err(@"--env needs NAME=VALUE"); return 2; }
          [env setObject: [v substringFromIndex: eq.location + 1]
                  forKey: [v substringToIndex: eq.location]];
        }
      else if ([a isEqual: @"--cwd"]) { NEED_VALUE(); opts.workingDirectory = v; }
      else if ([a isEqual: @"--frequency"]) { NEED_VALUE(); opts.perfFrequency = (unsigned)[v intValue]; }
      else if ([a isEqual: @"--attach"]) { NEED_VALUE(); opts.attachPID = [v intValue]; }
      else if ([a isEqual: @"--launch"] || [a isEqual: @"--"])
        {
          if (i >= n) { err(@"--launch needs an executable"); return 2; }
          opts.executablePath = [args objectAtIndex: i++];
          opts.arguments = [args subarrayWithRange: NSMakeRange(i, n - i)];
          i = n;
        }
      else
        {
          err([NSString stringWithFormat: @"unknown option %@", a]);
          return 2;
        }
#undef NEED_VALUE
    }

  if ((warmup >= 0 || keepGoing) && !repeat)
    { err(@"--warmup and --keep-going need --repeat"); return 2; }
  if (repeat && opts.attachPID)
    {
      err(@"--repeat needs --launch: every run must start the same command afresh, "
          @"and an attached process is already running, so it can be recorded only once");
      return 2;
    }
  if (opts.attachPID && [env objectForKey: @"GSP_WALL_THREADS"])
    { err(@"--wall-threads blocked requires launch recording"); return 2; }
  if (opts.attachPID)
    {
#if defined(_WIN32)
      /* Windows attaches by injecting the agent: every template works, and
         the recorder finds the executable.  */
#else
      templateName = @"System Time Profiler";
      explicitTemplate = NO;   /* attach records with the system profiler only */
      if ([instruments count] == 0)
        [instruments addObject: GSPInstrumentSystemProfiler];
      opts.executablePath = [[NSFileManager defaultManager]
        pathContentOfSymbolicLinkAtPath: [NSString stringWithFormat: @"/proc/%d/exe",
                                          opts.attachPID]];
#endif
    }
  else if (opts.executablePath == nil)
    {
      err(@"nothing to record: give --launch <executable> or --attach <pid>");
      return 2;
    }
  else if ([opts.executablePath rangeOfString: @"/"].location == NSNotFound)
    {
      /* resolve through PATH like a shell */
      for (NSString *dir in [[[[NSProcessInfo processInfo] environment]
                               objectForKey: @"PATH"] componentsSeparatedByString: @":"])
        {
          NSString *c = [dir stringByAppendingPathComponent: opts.executablePath];
          if ([[NSFileManager defaultManager] isExecutableFileAtPath: c])
            {
              opts.executablePath = c;
              break;
            }
        }
    }

  if ([instruments count] > 0 && !explicitTemplate && !opts.attachPID)
    templateName = @"Custom";
  /* --template with --instrument records the template's instruments and
     the extra ones; --instrument alone records only the ones named.  */
  if ([instruments count] == 0 || explicitTemplate)
    {
      GSPTemplate *t = [GSPTemplate templateNamed: templateName];
      if (t == nil)
        {
          err([NSString stringWithFormat: @"unknown template \"%@\" (see `gstrace list templates`)",
                        templateName]);
          return 2;
        }
      templateName = t.name;
      NSMutableArray *merged = [NSMutableArray arrayWithArray: t.instrumentIdentifiers];
      for (NSString *ident in instruments)
        if (![merged containsObject: ident])
          [merged addObject: ident];
      [instruments setArray: merged];
    }
  for (NSString *ident in instruments)
    if ([GSPInstrument instrumentWithIdentifier: ident] == nil)
      {
        err([NSString stringWithFormat: @"unknown instrument \"%@\" (see `gstrace list instruments`)",
                      ident]);
        return 2;
      }
  opts.templateName = templateName;
  opts.instrumentIdentifiers = instruments;
  opts.environment = env;
#if defined(__linux__)
  opts.captureStderrDiagnostics = !opts.attachPID && !inheritStderr;
#else
  (void)inheritStderr;
#endif

  *optsOut = opts; *templateOut = templateName;
  *repeatOut = repeat; *warmupOut = warmup; *keepGoingOut = keepGoing;
  return -1;
}

static int
cmd_record(NSArray *args)
{
  GSPRecordingOptions *opts = nil;
  NSString *templateName = nil;
  NSInteger repeat = 0, warmup = -1;
  BOOL keepGoing = NO;
  int status = parse_record_args(args, &opts, &templateName, &repeat, &warmup, &keepGoing);
  if (status >= 0)
    return status;
  if (repeat)
    return record_run_set(opts, templateName, (NSUInteger)repeat,
                          warmup < 0 ? 1 : (NSUInteger)warmup, keepGoing);
  record_result result;
  return record_once(opts, templateName, &result);
}

/* ------------------------------------------------------------------ */
/* analysis helpers                                                    */

typedef struct report_opts
{
  int pid;
  NSMutableSet *threads;
  NSMutableArray *threadSelectors;
  NSString *sampleKind, *rollupSort, *groupBy, *weight, *within, *withinMessage, *cycle, *keptAt;
  NSUInteger skip;
  BOOL haveSkip;
  double rangeStart, rangeEnd;
  BOOL haveRange;
  GSPCallTreeOptions treeOptions;
  NSMutableSet *charge, *prune;
  NSString *focus;
  NSUInteger depth;
  double minPercent;
  NSUInteger limit;
  BOOL byStack, byLine, persistent, lines, events, hideKnown, symbolSummary, rollup, exclusive;
} report_opts;

static GSPTrace *
open_plain_trace(NSString *path)
{
  NSError *error = nil;
  GSPTrace *t = [GSPTrace traceWithPath: path error: &error];
  if (t == nil)
    err([error localizedDescription]);
  return t;
}

static BOOL
parse_run_index(NSString *v, NSUInteger *index)
{
  NSScanner *sc = [NSScanner scannerWithString: v ?: @""];
  NSInteger k;
  if (![sc scanInteger: &k] || ![sc isAtEnd] || k < 1)
    {
      err(@"--run needs a run number (1 or more)");
      return NO;
    }
  *index = (NSUInteger)k;
  return YES;
}

/* Opens one run.  index 0 means "the bundle itself": run 1 of a run set,
   said on stderr so stdout formats stay clean. */
static GSPTrace *
open_trace_run(NSString *path, NSUInteger index)
{
  if (![GSPRunSet isRunSetAtPath: path])
    {
      if (index > 1)
        {
          err([NSString stringWithFormat: @"%@ is a single recording, not a run set; --run %lu does not exist",
               path, (unsigned long)index]);
          return nil;
        }
      return open_plain_trace(path);
    }
  NSError *error = nil;
  GSPRunSet *set = [GSPRunSet runSetWithPath: path error: &error];
  if (set == nil)
    {
      if (index > 1)
        { err([error localizedDescription]); return nil; }
      err([NSString stringWithFormat: @"%@; reading run 1 only", [error localizedDescription]]);
      return open_plain_trace(path);
    }
  NSUInteger k = index ? index : 1;
  GSPRunSetRun *run = nil;
  for (GSPRunSetRun *candidate in set.runs)
    if (candidate.index == k) run = candidate;
  if (run == nil)
    {
      err([NSString stringWithFormat: @"run set %@ has no run %lu (it has %lu)", path,
           (unsigned long)k, (unsigned long)set.runs.count]);
      return nil;
    }
  fprintf(stderr, "Run set: showing run %lu of %lu%s\n", (unsigned long)k, (unsigned long)set.runs.count,
          index ? "" : " (--run picks another)");
  if (!run.usable)
    err([NSString stringWithFormat: @"run %lu is not usable: %@", (unsigned long)k, run.problem]);
  GSPTrace *t = [set traceForRun: run error: &error];
  if (t == nil)
    err([error localizedDescription]);
  return t;
}

static GSPTrace *
open_trace(NSString *path)
{
  return open_trace_run(path, 0);
}

static GSPProcess *
pick_process(GSPTrace *t, int pid)
{
  if (pid == 0)
    return t.targetProcess;
  GSPProcess *p = [t processWithPID: pid];
  if (p == nil)
    err([NSString stringWithFormat: @"no process %d in this trace", pid]);
  return p;
}

static void
range_for(GSPTrace *t, report_opts *o, GSPTime *start, GSPTime *end)
{
  if (o->haveRange)
    {
      *start = [t absoluteTime: o->rangeStart];
      *end = [t absoluteTime: o->rangeEnd];
    }
  else
    {
      *start = 0;
      *end = 0;
    }
}

static NSString *
stack_text(GSPProcess *p, uint32_t stack, NSString *indent, BOOL lines)
{
  NSMutableString *s = [NSMutableString string];
  NSArray *syms = [p.symbolicator expandedSymbolsForStack: stack];
  for (NSUInteger i = 0; i < [syms count]; i++)
    {
      GSPSymbol *sym = [syms objectAtIndex: i];
      NSString *loc = sym.sourceLocation;
      if (!loc && lines)
        loc = [p.symbolicator sourceLocationOrLabelForFrame: sym.address index: 0];
      [s appendFormat: @"%@%@  (%@)%@\n", indent, sym.displayName, sym.imageName ?: @"?",
        loc ? [NSString stringWithFormat: @"  %@", loc] : @""];
    }
  if ([syms count] == 0)
    [s appendFormat: @"%@%@\n", indent, syms ? @"<no stack>" : @"<recording overhead>"];
  return s;
}

static NSString *(^ms_formatter(GSPProcess *p))(uint64_t)
{
  double interval = (p.sampleIntervalMicroseconds ? p.sampleIntervalMicroseconds : 1000) / 1e6;
  return ^NSString *(uint64_t w) {
    return GSPFormatDuration(w * interval);
  };
}

static NSString *(^byte_formatter(void))(uint64_t)
{
  return ^NSString *(uint64_t w) {
    return [GSPAllocationAnalysis formatBytes: w];
  };
}

static GSPCallTree *
configured(GSPCallTree *tree, report_opts *o)
{
  tree.showsSourceLines = o->lines;
  tree.chargedToCaller = o->charge;
  tree.pruned = o->prune;
  tree.focusSymbol = o->focus;
  return tree;
}

/* ------------------------------------------------------------------ */

static void
report_symbols(GSPProcess *process)
{
  NSDictionary *summary = [process.symbolicator resolutionSummary];
  uint64_t frames = [[summary objectForKey: @"frames"] unsignedLongLongValue];
  if (frames == 0)
    {
      out(@"  Symbols: no frames in referenced stacks.\n");
      return;
    }
  out([NSString stringWithFormat:
    @"  Symbols: %llu of %llu frames unresolved across %lu distinct referenced stacks (whole process)\n",
    [[summary objectForKey: @"unresolved"] unsignedLongLongValue],
    (unsigned long long)frames, (unsigned long)[[summary objectForKey: @"stacks"] unsignedIntegerValue]]);
  NSArray *modules = [summary objectForKey: @"modules"];
  NSMutableDictionary *basenameCounts = [NSMutableDictionary dictionary];
  for (NSDictionary *row in modules)
    {
      NSString *name = [[row objectForKey: @"path"] lastPathComponent];
      [basenameCounts setObject: @([[basenameCounts objectForKey: name] unsignedIntegerValue] + 1) forKey: name];
    }
  for (NSDictionary *row in modules)
    if ([[row objectForKey: @"unresolved"] unsignedLongLongValue] > 0)
      {
        NSString *path = [row objectForKey: @"path"];
        NSString *name = [path lastPathComponent];
        if ([[basenameCounts objectForKey: name] unsignedIntegerValue] > 1) name = path;
        out([NSString stringWithFormat: @"    %@: %llu of %llu unresolved%@\n", name,
          [[row objectForKey: @"unresolved"] unsignedLongLongValue],
          [[row objectForKey: @"frames"] unsignedLongLongValue],
          row[@"buildID"] ? [NSString stringWithFormat: @" [build-id %@]", row[@"buildID"]]
            : [NSString stringWithFormat: @" [identity %@]", row[@"identityStatus"]]]);
      }
  /* Frames a packaged table of unexported functions named (counted as
     resolved above), by module and the source version it was built from.  */
  for (NSDictionary *row in modules)
    if ([row[@"tableNamed"] unsignedLongLongValue] > 0)
      out([NSString stringWithFormat: @"    %@: %llu of %llu named from the packaged table (glibc %@)\n",
        [row[@"path"] lastPathComponent], [row[@"tableNamed"] unsignedLongLongValue],
        [row[@"frames"] unsignedLongLongValue], row[@"tableVersion"]]);
  uint64_t cpuFrames = [[summary objectForKey: @"cpuFrames"] unsignedLongLongValue];
  if (cpuFrames > 0)
    out([NSString stringWithFormat: @"  CPU-sample-weighted frames: %llu of %llu unresolved (weight %llu; wall samples excluded)\n",
      [[summary objectForKey: @"cpuUnresolved"] unsignedLongLongValue],
      (unsigned long long)cpuFrames,
      [[summary objectForKey: @"cpuSampleWeight"] unsignedLongLongValue]]);
}

static NSString *
wait_split(NSDictionary *row, BOOL percent)
{
  uint64_t total = 0;
  for (NSString *c in GSPWaitCategories()) total += [row[c] unsignedLongLongValue];
  NSMutableArray *parts = [NSMutableArray array];
  for (NSString *c in GSPWaitCategories())
    {
      uint64_t v = [row[c] unsignedLongLongValue];
      [parts addObject: percent
        ? [NSString stringWithFormat: @"%@ %.1f%%", c, total ? 100.0 * v / total : 0.0]
        : [NSString stringWithFormat: @"%@ %@", c, GSPFormatDuration(v / 1e9)]];
    }
  return [parts componentsJoinedByString: @", "];
}

static int
cmd_info(NSArray *args)
{
  if ([args count] < 1)
    {
      err(@"info needs a trace");
      return 2;
    }
  GSPTrace *t = open_trace([args objectAtIndex: 0]);
  if (t == nil)
    return 1;
  GSPRunSet *set = [GSPRunSet isRunSetAtPath: [args objectAtIndex: 0]]
    ? [GSPRunSet runSetWithPath: [args objectAtIndex: 0] error: NULL] : nil;
  if (set)
    {
      out([NSString stringWithFormat: @"Run set:     %lu of %lu runs usable (%lu requested, %lu warm-up)\n",
           (unsigned long)set.usableRuns.count, (unsigned long)set.runs.count,
           (unsigned long)set.requestedRuns, (unsigned long)set.warmupRuns]);
      for (GSPRunSetRun *run in set.runs)
        out([NSString stringWithFormat: @"  run %-3lu   %@  %.2fs  exit %d%@\n", (unsigned long)run.index,
             run.startDate ?: @"-", run.wallSeconds, run.exitCode,
             run.usable ? @"" : [@"  not usable: " stringByAppendingString: run.problem]]);
      out(@"Details below are for run 1.\n");
    }
  out([NSString stringWithFormat: @"Trace:       %@\n", t.path]);
  out([NSString stringWithFormat: @"Template:    %@\n", t.templateName ?: @"-"]);
  out([NSString stringWithFormat: @"Instruments: %@\n",
       [t.instrumentIdentifiers componentsJoinedByString: @", "]]);
  out([NSString stringWithFormat: @"Started:     %@\n", t.startDate ?: @"-"]);
  out([NSString stringWithFormat: @"Duration:    %@\n", GSPFormatDuration(t.duration)]);
  id host = [t.info objectForKey: @"Host"];
  if (host)
    out([NSString stringWithFormat: @"Host:        %@\n", host]);
  if (t.machine)
    out([NSString stringWithFormat: @"Architecture: %@%@\n", t.machine,
         [t.info objectForKey: @"TargetArchitecture"] ? @"" : @" (from Host; recorded before v0.1.11)"]);
  id exitStatus = [t.info objectForKey: @"ExitStatus"];
  if (exitStatus)
    out([NSString stringWithFormat: @"Exit status: %@\n", exitStatus]);
  id stopReason = [t.info objectForKey: @"StopReason"];
  if (stopReason)
    out([NSString stringWithFormat: @"Stop reason: %@\n", stopReason]);
  for (NSString *key in @[@"StopTrigger", @"CaptureStatus", @"CaptureError",
                          @"MaximumTraceBytes", @"TimeLimitSeconds", @"MinimumFreeBytes",
                          @"ObservedTraceBytes", @"ObservedAvailableBytes"])
    if ([t.info objectForKey: key])
      out([NSString stringWithFormat: @"%@: %@\n", key, [t.info objectForKey: key]]);
  if ([t.info objectForKey: @"MinimumFreeBytes"] && [[t.info objectForKey: @"Recording"] boolValue])
    out(@"CaptureStatus: unverified (trace metadata was not finalized)\n");
  for (GSPProcess *p in t.processes)
    {
      uint64_t cpu = 0, cpuSamples = 0, wall = 0;
      for (NSUInteger i = 0; i < p.sampleCount; i++)
        if (p.samples[i].kind == GSP_SAMPLE_WALL)
          wall += p.samples[i].weight;
        else if (gsp_sample_is_cpu(p.samples[i].kind))
          {
            cpu += p.samples[i].weight;
            cpuSamples++;
          }
      out([NSString stringWithFormat: @"\nProcess %d%@: %@\n", p.pid,
           p == t.targetProcess ? @" (target)" : @"", p.executablePath]);
      out([NSString stringWithFormat: @"  start_ns: %llu\n  start_realtime_ns: %llu\n",
           (unsigned long long)p.startTime, (unsigned long long)p.startRealtimeTime]);
      out([NSString stringWithFormat: @"  finished cleanly: %@\n", p.finishedCleanly ? @"yes" : @"no"]);
      for (NSString *message in p.diagnostics)
        out([NSString stringWithFormat: @"  Warning: %@\n", message]);
      if (p.allocatorFallbackRecorded)
        out([NSString stringWithFormat:
               @"  allocator frame-pointer fallbacks: %lu of %lu signal samples\n",
             (unsigned long)p.allocatorFallbackSampleCount,
             (unsigned long)p.signalSampleCount]);
      if (p.leafCallerRecorded || p.leafCallerSampleCount)
        out([NSString stringWithFormat:
               @"  leaf callers from LR: %lu samples; folded as same-function: %lu stacks, %lu samples\n",
             (unsigned long)p.leafCallerSampleCount,
             (unsigned long)p.foldedLeafCallerStackCount,
             (unsigned long)p.foldedLeafCallerSampleCount]);
      out([NSString stringWithFormat: @"  threads: %lu  images: %lu  stacks: %lu\n",
           (unsigned long)[p.threads count], (unsigned long)[p.images count],
           (unsigned long)[p.stacks count]]);
      if (p.threadStatesUnavailable)
        out([NSString stringWithFormat: @"  thread states: unavailable; disabled at %.3fs: %@\n",
          (p.threadStatesDisabledTime - p.startTime) / 1e9, p.threadStatesDisableReason]);
      else if (!p.threadStateIntervalMicroseconds && !p.threadStateCount)
        out(@"  thread states: not recorded\n");
      if (p.threadStateCount || (p.threadStateIntervalMicroseconds && !p.threadStatesUnavailable))
        {
          out([NSString stringWithFormat:
            @"  thread states: %u us nominal polls; share of polls (not elapsed time)%@\n",
            p.threadStateIntervalMicroseconds,
            p.blockedWallSamplesEnabled ? @"; S/D split by wait kind as a share of blocked time"
                                        : @"; S/D by wait kind needs --wall-threads blocked"]);
          NSDictionary *waits = p.blockedWallSamplesEnabled ? GSPBlockedTimeByWait(t, p) : nil;
          for (GSPThreadInfo *thread in [p sortedThreads])
            {
              uint64_t counts[128] = { 0 }, total = 0;
              for (NSUInteger j = 0; j < p.threadStateCount; j++)
                {
                  const GSPThreadStateEvent *s = &p.threadStates[j];
                  if (s->tid == thread.tid && s->state < 128)
                    { counts[s->state] += s->polls; total += s->polls; }
                }
              out([NSString stringWithFormat:
                @"    %u %@: %llu polls; R (running or runnable) %.1f%%; S %.1f%%; D %.1f%%; other/unknown %.1f%%\n",
                thread.tid, thread.displayName, (unsigned long long)total,
                total ? 100.0 * counts['R'] / total : 0,
                total ? 100.0 * counts['S'] / total : 0,
                total ? 100.0 * counts['D'] / total : 0,
                total ? 100.0 * (total - counts['R'] - counts['S'] - counts['D']) / total : 0]);
              if (waits && waits[@(thread.tid)])
                out([NSString stringWithFormat: @"      S/D by wait: %@\n", wait_split(waits[@(thread.tid)], YES)]);
            }
        }
      NSUInteger recordedIDs = 0, invalidIDs = 0;
      for (GSPImage *image in p.images)
        {
          if ([image.buildID length]) recordedIDs++;
          if (image.buildIDInvalid || image.identityAmbiguous) invalidIDs++;
        }
      out([NSString stringWithFormat: @"  image build IDs: %lu of %lu recorded; %lu invalid/ambiguous\n",
        (unsigned long)recordedIDs, (unsigned long)p.images.count, (unsigned long)invalidIDs]);
      if (p.blockedWallSamplesEnabled)
        {
          out(p.blockedUnwindBudgetRecorded
            ? [NSString stringWithFormat: @"  blocked unwind budget: %u new walks/pass\n", p.blockedUnwindBudget]
            : @"  blocked unwind budget: not recorded\n");
          uint64_t full = 0, partial = 0;
          for (NSUInteger j = 0; j < p.sampleCount; j++)
            if (p.samples[j].kind == GSP_SAMPLE_BLOCKED)
              {
                GSPSampleMetadata metadata = [p metadataForSample: &p.samples[j]];
                if (metadata.flags & GSP_BLOCKED_PARTIAL) partial += metadata.durationNS;
                else full += metadata.durationNS;
              }
          out([NSString stringWithFormat: @"  blocked wall: %@ full stacks; %@ partial leaves (caller stacks unavailable)\n",
            GSPFormatDuration(full / 1e9), GSPFormatDuration(partial / 1e9)]);
        }
      /* A CPU sample's weight also counts the timer ticks that expired
         before it was taken, so the CPU time can exceed one interval per
         sample; name those ticks rather than calling them samples. */
      out([NSString stringWithFormat: @"  CPU samples: %llu (%@ CPU%@)  wall samples: %llu  dropped: %llu\n",
           (unsigned long long)cpuSamples,
           GSPFormatDuration(cpu * (p.sampleIntervalMicroseconds ?: 1000) / 1e6),
           cpu > cpuSamples
             ? [NSString stringWithFormat: @", which also counts %llu missed timer %@",
                (unsigned long long)(cpu - cpuSamples), cpu - cpuSamples == 1 ? @"tick" : @"ticks"]
             : @"",
           (unsigned long long)wall, (unsigned long long)p.droppedSamples]);
      out([NSString stringWithFormat: @"  allocation events: %lu  class tags: %lu  refcount events: %lu\n",
           (unsigned long)p.allocationEventCount, (unsigned long)p.tagEventCount,
           (unsigned long)p.refCountEventCount]);
      out([NSString stringWithFormat: @"  signposts: %lu  log messages: %lu  leak checks: %lu  zombies: %lu  ObjC methods: %lu\n",
           (unsigned long)[p.signposts count], (unsigned long)[p.logMessages count],
           (unsigned long)[p.leakSnapshots count], (unsigned long)[p.zombies count],
           (unsigned long)[p.methodNames count]]);
      if (p.selectorReferenceCount)
        {
          NSUInteger unresolved = 0;
          NSMutableArray *why = [NSMutableArray array];
          for (NSNumber *reason in [[p.selectorUnresolved allKeys] sortedArrayUsingSelector: @selector(compare:)])
            {
              NSUInteger n = [[p.selectorUnresolved objectForKey: reason] unsignedIntegerValue];
              unresolved += n;
              [why addObject: [NSString stringWithFormat: @"%@ %lu",
                GSPSelectorResolutionText((GSPSelectorResolution)[reason intValue]), (unsigned long)n]];
            }
          out([NSString stringWithFormat:
            @"  compiled method names: %lu selector references; %lu named from the trace's name pool, %lu from image files, %lu unresolved%@\n",
            (unsigned long)p.selectorReferenceCount, (unsigned long)p.selectorNamesFromPool,
            (unsigned long)p.selectorNamesFromImages, (unsigned long)unresolved,
            [why count] ? [NSString stringWithFormat: @" (%@)", [why componentsJoinedByString: @", "]] : @""]);
          if ([[t.info objectForKey: @"SelectorNamePool"] isEqual: @"withheld"])
            out(@"  compiled method names: the recorder withheld the trace's name pool to stay within --max-size\n");
        }
      out(@"  per-thread sample weights (timer overruns included):\n");
      for (GSPThreadInfo *thread in [p sortedThreads])
        {
          uint64_t tcpu = 0, twall = 0;
          for (NSUInteger i = 0; i < p.sampleCount; i++)
            if (p.samples[i].tid == thread.tid)
              {
                if (p.samples[i].kind == GSP_SAMPLE_WALL) twall += p.samples[i].weight;
                else if (p.samples[i].kind == GSP_SAMPLE_CPU || p.samples[i].kind == GSP_SAMPLE_PERF)
                  tcpu += p.samples[i].weight;
              }
          out([NSString stringWithFormat:
            @"    %u %@: cpu %llu; wall %llu; blocked detail: see wall-blocked report when enabled\n",
            thread.tid, thread.displayName, (unsigned long long)tcpu, (unsigned long long)twall]);
        }
      report_symbols(p);
    }
  return 0;
}

/* --within: per thread, the union of the [begin, end) windows of the named
   intervals (with the given message, if any), sorted and merged.  An
   interval belongs to its begin thread; an open one runs to the end of the
   recording. */
typedef struct within_window { GSPTime start, end; } within_window;

static int
compare_within(const void *a, const void *b)
{
  GSPTime x = ((const within_window *)a)->start, y = ((const within_window *)b)->start;
  return x < y ? -1 : x > y;
}

static NSDictionary *
within_windows(GSPProcess *p, report_opts *o, NSUInteger *count, GSPTime *total)
{
  NSMutableDictionary *byThread = [NSMutableDictionary dictionary];
  *count = 0; *total = 0;
  for (GSPSignpost *post in p.signposts)
    {
      if (post.isEvent || ![post.name isEqual: o->within])
        continue;
      NSString *message = post.beginMessage.length ? post.beginMessage : post.endMessage;
      if (o->withinMessage && ![(message ?: @"") isEqual: o->withinMessage])
        continue;
      within_window w = { post.beginTime, post.isOpen ? p.endTime : post.endTime };
      if (w.end <= w.start)
        continue;
      NSMutableData *d = byThread[@(post.tid)];
      if (!d) { d = [NSMutableData data]; byThread[@(post.tid)] = d; }
      [d appendBytes: &w length: sizeof(w)];
      (*count)++; *total += w.end - w.start;
    }
  for (NSMutableData *d in byThread.allValues)
    {
      within_window *w = d.mutableBytes;
      NSUInteger n = d.length / sizeof(*w), m = 0;
      qsort(w, n, sizeof(*w), compare_within);
      for (NSUInteger i = 0; i < n; i++)
        if (m && w[i].start <= w[m - 1].end) w[m - 1].end = MAX(w[m - 1].end, w[i].end);
        else w[m++] = w[i];
      [d setLength: m * sizeof(*w)];
    }
  return byThread;
}

static BOOL
is_within(NSDictionary *windows, uint32_t tid, GSPTime time)
{
  NSData *d = windows[@(tid)];
  const within_window *w = d.bytes;
  NSUInteger lo = 0, hi = d.length / sizeof(*w);
  while (lo < hi)
    {
      NSUInteger mid = lo + (hi - lo) / 2;
      if (w[mid].start <= time) lo = mid + 1; else hi = mid;
    }
  return lo > 0 && time < w[lo - 1].end;
}

static int
report_calltree(GSPTrace *t, GSPProcess *p, report_opts *o, BOOL top)
{
  GSPTime s, e;
  range_for(t, o, &s, &e);
  GSPCallTreeOptions opts = o->treeOptions | (top ? GSPCallTreeTopFunctions : 0);
  GSPCallTree *tree = configured([[GSPCallTree alloc] initWithProcess: p], o);
  NSMutableData *in = [NSMutableData data];

  BOOL wall = [o->sampleKind isEqual: @"wall"];
  BOOL blocked = [o->sampleKind isEqual: @"wall-blocked"];
  BOOL running = [o->sampleKind isEqual: @"wall-running"];
  NSMutableDictionary *partial = [NSMutableDictionary dictionary];
  NSMutableDictionary *partialByThread = [NSMutableDictionary dictionary];
  double interval = wall ? (p.wallIntervalMicroseconds ?: 10000)
                         : (p.sampleIntervalMicroseconds ?: 1000);
  BOOL allocations = o->weight != nil, byCount = [o->weight isEqual: @"count"];
  NSDictionary *within = nil;
  NSUInteger withinCount = 0;
  GSPTime withinTotal = 0;
  if (o->within)
    {
      within = within_windows(p, o, &withinCount, &withinTotal);
      out([NSString stringWithFormat: @"Within %@ intervals%@: %lu on %lu thread(s), %@ in all (samples by time, on the interval's own thread)\n",
           o->within, o->withinMessage ? [NSString stringWithFormat: @" with message \"%@\"", o->withinMessage] : @"",
           (unsigned long)withinCount, (unsigned long)within.count, GSPFormatDuration(withinTotal / 1e9)]);
      if (!withinCount)
        {
          out(@"No matching intervals (check the interval name, --message, and that Points of Interest were recorded).\n");
          return 0;
        }
    }
  NSString *(^formatWeight)(uint64_t) = allocations
    ? (byCount ? ^NSString *(uint64_t weight) { return [NSString stringWithFormat: @"%llu", (unsigned long long)weight]; }
               : byte_formatter())
    : ^NSString *(uint64_t weight) {
        return GSPFormatDuration(blocked ? weight / 1e9 : weight * interval / 1e6);
      };
  tree.options = opts;
  if (allocations)
    {
      /* Allocation stacks: allocations made in the range; --persistent keeps
         those still alive at its end. */
      GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
      for (NSUInteger i = 0; i < a.recordCount; i++)
        {
          const GSPAllocationRecord *r = &a.records[i];
          if (e && (r->allocTime < s || r->allocTime > e))
            continue;
          if (o->threads && ![o->threads containsObject: [NSNumber numberWithUnsignedInt: r->tid]])
            continue;
          if (within && !is_within(within, r->tid, r->allocTime))
            continue;
          if (o->persistent && r->freeTime && (!e || r->freeTime <= e))
            continue;
          GSPWeightedStack w = { r->stack, r->tid, byCount ? 1 : r->size };
          [in appendBytes: &w length: sizeof(w)];
        }
    }
  for (NSUInteger i = 0; !allocations && i < p.sampleCount; i++)
    {
      const GSPSample *sm = &p.samples[i];
      GSPSampleMetadata metadata = [p metadataForSample: sm];
      if ((wall ? sm->kind != GSP_SAMPLE_WALL : blocked ? sm->kind != GSP_SAMPLE_BLOCKED : !gsp_sample_is_cpu(sm->kind))
          || (e && (sm->time < s || sm->time > e)))
        continue;
      if (o->threads && ![o->threads containsObject: [NSNumber numberWithUnsignedInt: sm->tid]])
        continue;
      if (within && !is_within(within, sm->tid, sm->time))
        continue;
      if (blocked && (metadata.flags & GSP_BLOCKED_PARTIAL))
        {
          NSString *key = [NSString stringWithFormat: @"%u/%d", sm->stack, metadata.syscallNumber];
          NSArray *previous = [partial objectForKey: key];
          [partial setObject: @[@(sm->stack), @(metadata.syscallNumber),
            @([[previous lastObject] unsignedLongLongValue] + metadata.durationNS)] forKey: key];
          NSNumber *tid = @(sm->tid);
          partialByThread[tid] = @([partialByThread[tid] unsignedLongLongValue] + metadata.durationNS);
          continue;
        }
      GSPWeightedStack w = { sm->stack, sm->tid, blocked ? metadata.durationNS : sm->weight };
      [in appendBytes: &w length: sizeof(w)];
    }
  if ([partial count])
    {
      out(@"Partial blocked leaves (single PC; caller stacks unavailable):\n");
      NSArray *rows = [[partial allValues] sortedArrayUsingComparator: ^NSComparisonResult(NSArray *a, NSArray *b) {
        return [[b lastObject] compare: [a lastObject]];
      }];
      NSUInteger shown = 0;
      for (NSArray *row in rows)
        {
          if (shown++ >= (o->limit ?: 10)) break;
          NSArray *symbols = [p.symbolicator symbolsForStack: [[row objectAtIndex: 0] unsignedIntValue]];
          NSString *name = [symbols count] ? [(GSPSymbol *)[symbols objectAtIndex: 0] name] : @"[PC unavailable]";
          NSString *call = GSPPartialLeafSyscallLabel([[row objectAtIndex: 1] integerValue],
                                                      [[row objectAtIndex: 0] unsignedIntValue] != 0, t.machine);
          out([NSString stringWithFormat: @"  %@  [partial leaf] %@ (%@)\n",
            GSPFormatDuration([[row lastObject] unsignedLongLongValue] / 1e9), name, call]);
        }
      out(@"Partial blocked time by thread (no caller stack, still that thread's):\n");
      NSArray *threads = [[partialByThread allKeys] sortedArrayUsingComparator: ^NSComparisonResult(NSNumber *a, NSNumber *b) {
        return [partialByThread[b] compare: partialByThread[a]];
      }];
      shown = 0;
      for (NSNumber *tid in threads)
        {
          if (shown++ >= (o->limit ?: 10)) { out(@"  ...\n"); break; }
          GSPThreadInfo *info = p.threads[tid];
          out([NSString stringWithFormat: @"  %@  %@\n",
            GSPFormatDuration([partialByThread[tid] unsignedLongLongValue] / 1e9),
            info.displayName ?: [NSString stringWithFormat: @"thread %@", tid]]);
        }
      out(@"Call-tree filters below apply to full stacks.\n\n");
    }
  [tree buildFromStacks: [in bytes] count: [in length] / sizeof(GSPWeightedStack)];
  if (tree.totalWeight == 0)
    {
      out(allocations ? (p.allocationEventCount ? @"No allocations match (range, thread or --persistent).\n"
                                                : @"No allocations recorded (use the Allocations or Leaks template).\n")
          : blocked ? @"No full blocked stacks recorded.\n" : wall ? @"No wall samples recorded.\n"
               : @"No CPU samples (record with the Time Profiler template).\n");
      return 0;
    }
  if (allocations)
    out([NSString stringWithFormat: @"Allocations: %@ %@%@, process %d\n\n", formatWeight(tree.totalWeight),
         byCount ? @"allocations" : @"allocated", o->persistent ? @" still alive at the end (persistent)" : @"",
         p.pid]);
  else if (!blocked && !running && !wall)
    out([NSString stringWithFormat: @"Time Profiler: %@, process %d\n\n",
         GSPFormatCPUSampleSummary(tree.totalWeight * interval / 1e6, tree.totalWeight,
                                   tree.root.sampleCount),
         p.pid]);
  else
  out([NSString stringWithFormat: @"%@: %@ of %@, process %d\n\n",
       blocked ? @"Full blocked caller stacks" : running ? @"Wall running (CPU ticks)" : wall ? @"Wall samples" : @"Time Profiler", formatWeight(tree.totalWeight),
       blocked ? @"observed blocked time" : running ? @"running time (recorded CPU interval)" : wall ? @"sampled thread wall time" : @"CPU time", p.pid]);
  if (top)
    {
      NSArray *kids = [tree.root.children sortedArrayUsingComparator:
        ^NSComparisonResult(GSPCallTreeNode *a, GSPCallTreeNode *b) {
          if (a.selfWeight != b.selfWeight)
            return a.selfWeight > b.selfWeight ? NSOrderedAscending : NSOrderedDescending;
          return [a.name compare: b.name];
        }];
      NSUInteger limit = o->limit ? o->limit : 25;
      out([NSString stringWithFormat: @"%10@ %7@ %10@  %@\n", @"Self", @"", @"Total", @"Symbol"]);
      for (GSPCallTreeNode *nd in kids)
        {
          if (limit-- == 0)
            break;
          NSString *location = nd.symbol.sourceLocation;
          if (!location && o->lines)
            location = [p.symbolicator sourceLocationOrLabelForFrame: nd.symbol.address index: 0];
          out([NSString stringWithFormat: @"%10@ %6.1f%% %10@  %@  (%@)%@\n",
               formatWeight(nd.selfWeight), 100.0 * nd.selfWeight / tree.totalWeight,
               formatWeight(nd.totalWeight), nd.name, nd.imageName ?: @"?",
               location ? [NSString stringWithFormat: @"  %@%@", location,
                 nd.symbol.sourceLocation ? @"" : @" [representative]"] : @""]);
        }
      return 0;
    }
  out([tree textWithMaxDepth: o->depth minPercent: o->minPercent
             weightFormatter: formatWeight]);
  return 0;
}

/* An argument for a command line the user can paste: quoted only when it
   holds anything but plain path characters.  */
static NSString *
paste_arg(NSString *s)
{
  NSCharacterSet *plain = [NSCharacterSet characterSetWithCharactersInString:
    @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./+-:,@%="];
  if ([s length] > 0 && [s rangeOfCharacterFromSet: [plain invertedSet]].location == NSNotFound)
    return s;
  return [NSString stringWithFormat: @"'%@'",
    [s stringByReplacingOccurrencesOfString: @"'" withString: @"'\\''"]];
}

static int
report_hangs(GSPTrace *t, GSPProcess *p, report_opts *o, NSString *path, NSUInteger runIndex)
{
  GSPHangAnalysis *h = [[GSPHangAnalysis alloc] initWithProcess: p thresholdSeconds: 0.25];
  if (!h.hasWallSamples)
    {
      out(@"No main-thread samples (record with the Time Profiler or Hangs template).\n");
      return 0;
    }
  if (!h.runLoopDetected)
    {
      out(@"The main thread never waited in a run loop, so hangs cannot be measured\n"
          @"(normal for command-line tools).\n");
      return 0;
    }
  out([NSString stringWithFormat: @"%lu hang(s) of 250 ms or longer\n\n",
       (unsigned long)[h.hangs count]]);
  double interval = (p.wallIntervalMicroseconds ?: 10000) / 1e6;
  uint32_t mainTid = p.mainThread ? p.mainThread.tid : (uint32_t)p.pid;
  NSUInteger limit = o->limit ? o->limit : 5;
  for (GSPHang *hang in h.hangs)
    {
      out([NSString stringWithFormat: @"%@ at %.3fs, %@\n", hang.severityName,
           [t relativeTime: hang.startTime], GSPFormatDuration(hang.duration)]);
      /* Where the hang's time went: every main-thread sample inside it, not
         one stack, which can stand for a small part of a hang.  */
      GSPCallTree *tree = [h busyTreeForHang: hang options: GSPCallTreeTopFunctions];
      uint64_t total = tree.totalWeight;
      out([NSString stringWithFormat: @"  %llu main-thread sample(s) in the hang; share of the hang by function:\n",
           (unsigned long long)total]);
      void (^table)(NSString *, NSArray *, NSString *) = ^(NSString *title, NSArray *rows, NSString *none) {
        out([NSString stringWithFormat: @"  Top functions %@:\n", title]);
        if ([rows count] == 0)
          {
            out([NSString stringWithFormat: @"    (%@)\n", none]);
            return;
          }
        out([NSString stringWithFormat: @"    %10@ %6@ %10@ %6@  %@\n", @"Self", @"", @"Total", @"", @"Symbol"]);
        NSUInteger shown = 0;
        for (GSPCallTreeNode *nd in rows)
          {
            if (shown++ >= limit)
              break;
            out([NSString stringWithFormat: @"    %10@ %5.1f%% %10@ %5.1f%%  %@  (%@)\n",
                 GSPFormatDuration(nd.selfWeight * interval), total ? 100.0 * nd.selfWeight / total : 0.0,
                 GSPFormatDuration(nd.totalWeight * interval), total ? 100.0 * nd.totalWeight / total : 0.0,
                 nd.name, nd.imageName ?: @"?"]);
          }
        if ([rows count] > limit)
          out([NSString stringWithFormat: @"    ... %lu more (--limit n shows more)\n",
               (unsigned long)([rows count] - limit)]);
      };
      NSArray *bySelf = [tree.root.children sortedArrayUsingComparator:
        ^NSComparisonResult(GSPCallTreeNode *a, GSPCallTreeNode *b) {
          if (a.selfWeight != b.selfWeight)
            return a.selfWeight > b.selfWeight ? NSOrderedAscending : NSOrderedDescending;
          if (a.totalWeight != b.totalWeight)
            return a.totalWeight > b.totalWeight ? NSOrderedAscending : NSOrderedDescending;
          return [a.name compare: b.name];
        }];
      table(@"by self", bySelf, @"no samples");
      /* A cause can be a caller with little self time (a layout pass whose
         time is in many small leaves): rank by total too, leaving out the
         callers every sample of the hang passes through (main, the run
         loop), which say nothing about this hang.  */
      NSMutableArray *byTotal = [NSMutableArray array];
      NSUInteger common = 0;
      for (GSPCallTreeNode *nd in tree.root.children)
        {
          if (nd.totalWeight >= total)
            common++;
          else
            [byTotal addObject: nd];
        }
      [byTotal sortUsingComparator: ^NSComparisonResult(GSPCallTreeNode *a, GSPCallTreeNode *b) {
        if (a.totalWeight != b.totalWeight)
          return a.totalWeight > b.totalWeight ? NSOrderedAscending : NSOrderedDescending;
        return [a.name compare: b.name];
      }];
      table([NSString stringWithFormat: @"by total (%lu caller(s) common to every sample left out)",
             (unsigned long)common], byTotal, @"none: every function is in every sample");
      /* The same samples as a call tree: from the hang's first sample to
         half a sample period after its last, so the run-loop wait that
         ended it stays out.  */
      double from = floor([t relativeTime: hang.startTime] * 1e6) / 1e6;
      double to = floor(([t relativeTime: hang.endTime] - interval / 2) * 1e6) / 1e6;
      NSMutableString *cmd = [NSMutableString stringWithFormat: @"gstrace report %@ calltree", paste_arg(path)];
      if (runIndex)
        [cmd appendFormat: @" --run %lu", (unsigned long)runIndex];
      if ([t.processes count] > 1)
        [cmd appendFormat: @" --pid %d", p.pid];
      [cmd appendFormat: @" --kind wall --thread %u --range %.6f-%.6f", mainTid, from, to];
      out([NSString stringWithFormat: @"  Call tree of the hang: %@\n", cmd]);
      NSNumber *repCount = [h evidenceForHang: hang][@"stacks"][@(hang.representativeStack)];
      out([NSString stringWithFormat: @"  Most common single stack (%llu of %llu samples):\n",
           [repCount unsignedLongLongValue], (unsigned long long)total]);
      out(stack_text(p, hang.representativeStack, @"    ", o->lines));
      out(@"\n");
    }
  return 0;
}

/* growth: the change in live heap bytes per call site between two
   moments.  With --cycle, the moments are interval ends: a request loop
   that keeps memory shows the same call site growing by the same amount
   every cycle, leak or not. */
/* growth --within: what the intervals' own work keeps, over --cycle's
   window; see GSPGrowthAnalysis.  */
static int
report_growth_within(GSPTrace *t, GSPProcess *p, report_opts *o)
{
  BOOL ownEnd = [o->keptAt isEqual: @"interval"];
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
  GSPGrowthAnalysis *g = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
    withinInterval: o->within message: o->withinMessage skip: o->skip keptAtIntervalEnd: ownEnd];
  NSString *what = o->withinMessage
    ? [NSString stringWithFormat: @"\"%@\" intervals with message \"%@\"", o->within, o->withinMessage]
    : [NSString stringWithFormat: @"\"%@\" intervals", o->within];
  if (g.cycles == 0)
    {
      NSUInteger closed = [[GSPGrowthAnalysis cycleEndsInProcess: p name: o->within
                                                         message: o->withinMessage] count];
      out([NSString stringWithFormat: @"%lu closed %@; growth within needs at least %lu%@.\n",
           (unsigned long)closed, what, (unsigned long)(o->skip + 2),
           o->skip ? [NSString stringWithFormat: @" (%lu skipped, then two)", (unsigned long)o->skip] : @""]);
      NSArray *names = [GSPGrowthAnalysis cycleNamesInProcess: p];
      if ([names count])
        out([NSString stringWithFormat: @"Repeated intervals in this trace: %@\n",
             [names componentsJoinedByString: @", "]]);
      return 1;
    }
  out([NSString stringWithFormat: @"Kept within %lu %@ from %.4fs to %.4fs, live at %@\n",
       (unsigned long)g.cycles, what, [t relativeTime: g.from], [t relativeTime: g.to],
       ownEnd ? @"the end of each interval" : @"the end of the window"]);
  out([NSString stringWithFormat: @"Kept: %@ in %lld blocks; %@ per interval; %lu of %lu intervals kept something\n",
       [GSPAllocationAnalysis formatBytes: g.keptBytes], (long long)g.netCount,
       [GSPAllocationAnalysis formatBytes: g.keptBytes / g.cycles],
       (unsigned long)g.keepingIntervals, (unsigned long)g.cycles]);
  if (ownEnd)
    out(@"Blocks freed after their interval ends still count (handed off, not necessarily kept).\n");
  else
    {
      out([NSString stringWithFormat: @"%lu of %lu intervals end in the window's last second or are its last two;"
           @" what they handed off may not be freed yet, so they may be over-counted.\n",
           (unsigned long)g.tailIntervals, (unsigned long)g.cycles]);
      out([NSString stringWithFormat: @"Outside intervals: %@; releases of earlier blocks: %@; --cycle net: %@\n",
           GSPFormatSignedBytes((int64_t)g.outsideBytes), GSPFormatSignedBytes(-(int64_t)g.releasedBytes),
           GSPFormatSignedBytes(g.cycleNetBytes)]);
    }
  out(@"Only each interval's begin thread counts; work it hands to other threads is outside.\n\n");
  if (![g.sites count])
    {
      out(@"No call site kept memory within the intervals.\n");
      return 0;
    }
  out([NSString stringWithFormat: @"%12@ %12@ %10@  %@\n", @"Kept", @"Per interval", @"Blocks", @"Call site"]);
  NSUInteger limit = o->limit ? o->limit : 25;
  for (GSPGrowthSite *site in g.sites)
    {
      if (limit-- == 0) { out(@"  ...\n"); break; }
      out([NSString stringWithFormat: @"%12@ %12@ %10lld  %@\n",
           [GSPAllocationAnalysis formatBytes: site.keptBytes],
           [GSPAllocationAnalysis formatBytes: site.keptBytes / g.cycles],
           (long long)site.keptCount, site.name]);
    }
  return 0;
}

static int
report_growth(GSPTrace *t, GSPProcess *p, report_opts *o)
{
  if (p.allocationEventCount == 0)
    {
      out(@"No allocations recorded (use the Allocations or Leaks template).\n");
      return 0;
    }
  if (o->within)
    return report_growth_within(t, p, o);
  GSPTime from, to;
  NSUInteger cycles = 0;
  NSString *heading;
  if (o->cycle)
    {
      NSArray *ends = [GSPGrowthAnalysis cycleEndsInProcess: p name: o->cycle message: o->withinMessage];
      NSString *what = o->withinMessage
        ? [NSString stringWithFormat: @"\"%@\" intervals with message \"%@\"", o->cycle, o->withinMessage]
        : [NSString stringWithFormat: @"\"%@\" intervals", o->cycle];
      if ([ends count] < o->skip + 2)
        {
          out([NSString stringWithFormat: @"%lu closed %@; growth per cycle needs at least %lu%@.\n",
               (unsigned long)[ends count], what, (unsigned long)(o->skip + 2),
               o->skip ? [NSString stringWithFormat: @" (%lu skipped, then two)", (unsigned long)o->skip] : @""]);
          NSArray *names = [GSPGrowthAnalysis cycleNamesInProcess: p];
          if ([names count])
            out([NSString stringWithFormat: @"Repeated intervals in this trace: %@\n",
                 [names componentsJoinedByString: @", "]]);
          return 1;
        }
      from = [ends[o->skip] unsignedLongLongValue];
      to = [[ends lastObject] unsignedLongLongValue];
      cycles = [ends count] - o->skip - 1;
      heading = [NSString stringWithFormat: @"Growth over %lu cycles of %@: from the end of interval %lu (%.4fs) to the end of interval %lu (%.4fs)\n",
                 (unsigned long)cycles, what, (unsigned long)(o->skip + 1), [t relativeTime: from],
                 (unsigned long)[ends count], [t relativeTime: to]];
    }
  else
    {
      range_for(t, o, &from, &to);
      heading = [NSString stringWithFormat: @"Growth from %.4fs to %.4fs\n",
                 [t relativeTime: from], [t relativeTime: to]];
    }
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
  GSPGrowthAnalysis *g = [[GSPGrowthAnalysis alloc] initWithAllocations: a process: p
                                                                  from: from to: to cycles: cycles];
  out(heading);
  out([NSString stringWithFormat: @"Net live heap: %@ (%+lld blocks): %@ kept, %@ released\n",
       GSPFormatSignedBytes(g.netBytes), (long long)g.netCount,
       [GSPAllocationAnalysis formatBytes: g.keptBytes], [GSPAllocationAnalysis formatBytes: g.releasedBytes]]);
  if (cycles)
    out([NSString stringWithFormat: @"Per cycle: %@\n", GSPFormatSignedBytes(g.netBytes / (int64_t)cycles)]);
  out(@"\n");
  if (![g.sites count])
    {
      out(@"No call site's live bytes changed.\n");
      return 0;
    }
  out([NSString stringWithFormat: @"%12@ %12@ %10@  %@\n", @"Net", cycles ? @"Per cycle" : @"", @"Blocks", @"Call site"]);
  NSUInteger limit = o->limit ? o->limit : 25;
  for (GSPGrowthSite *site in g.sites)
    {
      if (limit-- == 0) { out(@"  ...\n"); break; }
      out([NSString stringWithFormat: @"%12@ %12@ %+10lld  %@\n", GSPFormatSignedBytes(site.netBytes),
           cycles ? GSPFormatSignedBytes(site.netBytes / (int64_t)cycles) : @"",
           (long long)site.netCount, site.name]);
    }
  return 0;
}

static int
report_allocations(GSPTrace *t, GSPProcess *p, report_opts *o)
{
  if (p.allocationEventCount == 0)
    {
      out(@"No allocations recorded (use the Allocations or Leaks template).\n");
      return 0;
    }
  GSPTime s, e;
  range_for(t, o, &s, &e);
  GSPAllocationAnalysis *a = [[GSPAllocationAnalysis alloc] initWithProcess: p];
  if (o->byStack)
    {
      GSPCallTree *tree = [a callTreeFrom: s to: e persistentOnly: o->persistent
                                  options: o->treeOptions];
      configured(tree, o);
      [tree rebuild];
      out([NSString stringWithFormat: @"%@ allocated by call stack%@\n\n",
           [GSPAllocationAnalysis formatBytes: tree.totalWeight],
           o->persistent ? @" (persistent only)" : @""]);
      out([tree textWithMaxDepth: o->depth minPercent: o->minPercent
                 weightFormatter: byte_formatter()]);
      return 0;
    }
  NSArray *cats = [a categoriesFrom: s to: e];
  NSUInteger limit = o->limit ? o->limit : 40;
  out([NSString stringWithFormat: @"Peak live heap: %@\n\n",
       [GSPAllocationAnalysis formatBytes: a.peakLiveBytes]]);
  out([NSString stringWithFormat: @"%-40@ %14@ %10@ %10@ %14@ %10@\n", @"Category",
       @"Persistent", @"# Persist", @"# Transnt", @"Total Bytes", @"# Total"]);
  for (GSPAllocationCategory *c in cats)
    {
      if (limit-- == 0)
        break;
      NSString *name = [c.name length] > 40 ? [[c.name substringToIndex: 37]
                                               stringByAppendingString: @"..."] : c.name;
      out([NSString stringWithFormat: @"%-40@ %14@ %10llu %10llu %14@ %10llu\n", name,
           [GSPAllocationAnalysis formatBytes: c.persistentBytes],
           (unsigned long long)c.persistentCount, (unsigned long long)c.transientCount,
           [GSPAllocationAnalysis formatBytes: c.totalBytes],
           (unsigned long long)c.totalCount]);
    }
  return 0;
}

static int
report_leaks(GSPTrace *t, GSPProcess *p, report_opts *o)
{
  if (p.leakScanUnavailable)
    {
      err(@"Leak scan unavailable: the latest attempt failed; no reliable leak result.");
      return 2;
    }
  GSPLeakAnalysis *la = [[GSPLeakAnalysis alloc] initWithProcess: p];
  GSPLeakSnapshot *snap = la.latestSnapshot;
  if (snap == nil)
    {
      out(@"No leak checks recorded (use the Leaks template).\n");
      return 0;
    }
  out([NSString stringWithFormat: @"%lu leak check(s); latest at %.3fs scanned %llu blocks (%@) in %@\n",
       (unsigned long)[p.leakSnapshots count], [t relativeTime: snap.time],
       (unsigned long long)snap.liveCount, [GSPAllocationAnalysis formatBytes: snap.liveBytes],
       GSPFormatDuration(snap.scanMicroseconds / 1e6)]);
  out([NSString stringWithFormat: @"%lu leaked block(s), %@\n",
       (unsigned long)[snap.leaks count], [GSPAllocationAnalysis formatBytes: snap.leakedBytes]]);
  NSUInteger known = [la knownLeakCountInSnapshot: snap];
  if (known > 0)
    out([NSString stringWithFormat: @"%lu of them are known GNUstep leaks%@\n",
         (unsigned long)known, o->hideKnown ? @", left out" : @" (--hide-known leaves them out)"]);
  out(@"\n");
  la.hidesKnownLeaks = o->hideKnown;
  if (o->byStack)
    {
      GSPCallTree *tree = configured([la callTreeForSnapshot: snap options: o->treeOptions], o);
      [tree rebuild];
      out([tree textWithMaxDepth: o->depth minPercent: o->minPercent
                 weightFormatter: byte_formatter()]);
      return 0;
    }
  NSUInteger limit = o->limit ? o->limit : 20;
  for (GSPLeakGroup *g in [la groupsForSnapshot: snap])
    {
      if (limit-- == 0)
        break;
      out([NSString stringWithFormat: @"%-40@ %6llu  %@%@\n", g.name,
           (unsigned long long)g.count, [GSPAllocationAnalysis formatBytes: g.bytes],
           g.knownLeak ? [NSString stringWithFormat: @"  [known: %@]", g.knownLeak.identifier] : @""]);
      if (g.knownLeak != nil)
        out([NSString stringWithFormat: @"      Known GNUstep leak: %@ (%@)\n",
             g.knownLeak.summary, g.knownLeak.URL]);
      GSPLeak *first = [g.leaks objectAtIndex: 0];
      out(stack_text(p, first.stack, @"      ", o->lines));
    }
  return 0;
}

static int
report_signpost_rollup(GSPTrace *trace, GSPProcess *process, report_opts *options)
{
  GSPTime start, end;
  range_for(trace, options, &start, &end);
  GSPSignpostRollupAnalysis *analysis = [[GSPSignpostRollupAnalysis alloc] initWithTrace: trace
    process: process start: start end: end threads: options->threads exclusive: options->exclusive
    grouping: options->groupBy];
  out([NSString stringWithFormat: @"Signpost interval rollup (%@; nearest-rank percentiles; begin-thread selection%@)\n",
    options->exclusive ? @"exclusive" : @"inclusive",
    analysis.grouping ? [NSString stringWithFormat: @"; grouped by %@", analysis.grouping] : @""]);
  out([NSString stringWithFormat: @"Clipped intervals: %llu; unmatched begins: %llu; unmatched ends: %llu; truncated intervals: %llu.\n",
    (unsigned long long)analysis.clippedCount, (unsigned long long)analysis.truncatedCount,
    (unsigned long long)analysis.unmatchedEndCount, (unsigned long long)analysis.truncatedCount]);
  out(@"CPU is weighted sampled ms; all-thread CPU/allocations/events are time-window correlations.\n");
  out([NSString stringWithFormat: @"Count       Total        Mean         P50         P95         Max         Min  CPU all(ms) CPU own(ms)    Alloc count   Alloc bytes  Subsystem / Category / Name%@\n",
    analysis.grouping ? @" / Message" : @""]);
  NSUInteger limit = options->limit ?: NSUIntegerMax;
  for (GSPSignpostRollup *row in [analysis rowsSortedBy: options->rollupSort ?: @"total"])
    {
      if (!limit--) break;
      out([NSString stringWithFormat: @"%5llu %11@ %11@ %11@ %11@ %11@ %11@ %12@ %11@ %14@ %13@  %@ / %@ / %@%@\n",
        (unsigned long long)row.count, GSPFormatDuration(row.totalNS / 1e9), GSPFormatDuration(row.meanNS / 1e9),
        GSPFormatDuration(row.p50NS / 1e9), GSPFormatDuration(row.p95NS / 1e9), GSPFormatDuration(row.maxNS / 1e9), GSPFormatDuration(row.minNS / 1e9),
        analysis.cpuRecorded ? [NSString stringWithFormat: @"%.3f", row.cpuAllMilliseconds] : @"n/a",
        analysis.cpuRecorded ? [NSString stringWithFormat: @"%.3f", row.cpuOwnMilliseconds] : @"n/a",
        analysis.allocationsRecorded ? [NSString stringWithFormat: @"%llu", (unsigned long long)row.allocationCount] : @"n/a",
        analysis.allocationsRecorded ? [NSString stringWithFormat: @"%llu", (unsigned long long)row.allocationBytes] : @"n/a",
        row.subsystem, row.category, row.name,
        row.group ? [@" / " stringByAppendingString: row.group] : @""]);
      NSMutableArray *events = [NSMutableArray array];
      for (NSString *name in [row.eventCounts.allKeys sortedArrayUsingSelector: @selector(compare:)])
        [events addObject: [NSString stringWithFormat: @"%@=%@", name, row.eventCounts[name]]];
      out([NSString stringWithFormat: @"      clipped=%llu truncated=%llu unmatched_end=%llu events={%@}\n",
        (unsigned long long)row.clippedCount, (unsigned long long)row.truncatedCount,
        (unsigned long long)row.unmatchedEndCount, [events componentsJoinedByString: @", "]]);
    }
  return 0;
}

static int
report_signposts(GSPTrace *t, GSPProcess *p, report_opts *o)
{
  if (o->rollup) return report_signpost_rollup(t, p, o);
  NSUInteger open = 0;
  for (GSPSignpost *post in p.signposts) if (post.isOpen) open++;
  if (open || p.unmatchedSignpostEnds.count)
    out([NSString stringWithFormat: @"Unmatched begins/truncated intervals: %lu; unmatched ends: %lu (whole process).\n",
      (unsigned long)open, (unsigned long)p.unmatchedSignpostEnds.count]);
  GSPTime s, e;
  range_for(t, o, &s, &e);
  NSArray *sps = [GSPSignpostAnalysis signposts: p.signposts from: s to: e];
  if ([sps count] == 0)
    {
      out(@"No signposts recorded.\n");
      return 0;
    }
  out([NSString stringWithFormat: @"%-30@ %-24@ %6@ %12@ %12@ %12@\n", @"Name", @"Category",
       @"Count", @"Total", @"Average", @"Max"]);
  for (GSPSignpostSummary *sum in [GSPSignpostAnalysis summariesForSignposts: sps])
    out([NSString stringWithFormat: @"%-30@ %-24@ %6lu %12@ %12@ %12@\n", sum.name,
         sum.category, (unsigned long)sum.count,
         sum.isEvent ? @"event" : GSPFormatDuration(sum.totalDuration),
         sum.isEvent ? @"" : GSPFormatDuration(sum.averageDuration),
         sum.isEvent ? @"" : GSPFormatDuration(sum.maxDuration)]);
  if (o->limit)
    {
      out(@"\n");
      NSUInteger limit = o->limit;
      for (GSPSignpost *sp in sps)
        {
          if (limit-- == 0)
            break;
          out([NSString stringWithFormat: @"%10.4fs %@ %@%@%@\n", [t relativeTime: sp.beginTime],
               sp.isEvent ? @"event   " : GSPFormatDuration((double)sp.duration / 1e9),
               sp.name, sp.beginMessage ? [@" " stringByAppendingString: sp.beginMessage] : @"",
               sp.endMessage ? [@" -> " stringByAppendingString: sp.endMessage] : @""]);
        }
    }
  return 0;
}

static int
report_display(GSPTrace *trace, GSPProcess *process, report_opts *options)
{
  GSPTime start, end;
  range_for(trace, options, &start, &end);
  GSPDisplayAnalysis *analysis = [[GSPDisplayAnalysis alloc] initWithProcess: process
    from: start to: end threads: options->threads];
  out(@"Display Cycle: event-to-paint = sendEvent begin through the first subsequent main-thread display pass end.\n");
  out(@"View display calls include focus/draw/subview traversal; exclusive time subtracts nested view intervals. Requested area may overlap and precedes clipping.\n");
  out(@"Only complete intervals fully inside the selection are included; events without a subsequent completed pass are excluded from percentiles.\n");
  for (NSArray *entry in @[@[@"event_to_paint", analysis.latencyStatistics],
                            @[@"unattributed_display_passes", analysis.unattributedStatistics]])
    {
      NSDictionary *stats = entry[1];
      out([NSString stringWithFormat: @"%@ count=%@ p50_ns=%@ p95_ns=%@ max_ns=%@\n",
        entry[0], stats[@"count"], stats[@"p50_ns"], stats[@"p95_ns"], stats[@"max_ns"]]);
    }
  out([NSString stringWithFormat: @"events_without_paint=%lu incomplete_intervals=%lu loaded_view_display_overrides=%lu\n",
    (unsigned long)analysis.eventsWithoutPaint, (unsigned long)analysis.incompleteIntervals, (unsigned long)analysis.overrideCount]);
  out([NSString stringWithFormat: @"hook_status=%@\n", analysis.hookStatus]);
  out([NSString stringWithFormat: @"invalidations_without_pass=%lu (after the last pass on their thread, or on a thread with no pass)\n",
    (unsigned long)analysis.invalidationsWithoutPass]);
  if (!analysis.eventHookObserved)
    out(@"unattributed: no event-dispatch hook in this run (no main-thread sendEvent: recorded, as in a headless display loop), so every main-thread pass is unattributed and event_to_paint is empty\n");
  out(@"\nWorst event-to-paint latencies (ns; view display calls are a draw-work proxy):\n");
  out(@"gap: the main thread wasn't handling this event or painting for most of this interval (waiting, or other work); activity <10% and gap >=50 ms.\n");
  NSUInteger limit = options->limit ?: NSUIntegerMax;
  NSUInteger gapRows = 0;
  for (NSDictionary *row in analysis.latencies)
    {
      if (!limit--) break;
      BOOL gap = [row[@"mostly_gap"] boolValue];
      gapRows += gap;
      NSString *event = row[@"event_name"] ? [row[@"event"] stringByAppendingFormat: @" name=%@", row[@"event_name"]] : row[@"event"];
      out([NSString stringWithFormat: @"latency begin_ns=%@ duration_ns=%@ event_ns=%@ display_ns=%@ view_display_calls=%@ invalidations=%@ requested_area=%@ event={%@} gap_ns=%@ mostly_gap=%u offset_ms=%.3f\n",
        row[@"begin_ns"], row[@"duration_ns"], row[@"event_ns"], row[@"display_ns"], row[@"view_display_calls"], row[@"invalidations"], row[@"requested_area"], event,
        row[@"gap_ns"], gap ? 1u : 0u, [row[@"offset_ms"] doubleValue]]);
      out([NSString stringWithFormat: @"  event=%@%@\n", row[@"event_label"], gap ? @" gap" : @""]);
    }
  out([NSString stringWithFormat: @"%lu of the worst rows are mostly gap\n", (unsigned long)gapRows]);
  out(@"\nView classes (all selected threads, ordered by exclusive display time):\n");
  limit = options->limit ?: NSUIntegerMax;
  for (NSDictionary *row in analysis.viewClasses)
    {
      if (!limit--) break;
      out([NSString stringWithFormat: @"view class=%@ display_calls=%@ inclusive_ns=%@ exclusive_ns=%@ requested_area=%@ invalidations=%@\n",
        row[@"class"], row[@"display_calls"], row[@"inclusive_ns"], row[@"exclusive_ns"], row[@"requested_area"], row[@"invalidations"]]);
    }
  out(@"\nDisplay passes / redraw work (ns; unattributed means no preceding completed event handler;\n"
      @"invalidations are those on the pass's thread since the previous pass ended, which this pass redraws):\n");
  limit = options->limit ?: NSUIntegerMax;
  for (NSDictionary *row in analysis.passes)
    {
      if (!limit--) break;
      out([NSString stringWithFormat: @"pass begin_ns=%@ duration_ns=%@ tid=%@ attributed=%@ view_display_calls=%@ invalidations=%@ requested_area=%@ offset_ms=%.3f\n",
        row[@"begin_ns"], row[@"duration_ns"], row[@"tid"], row[@"attributed"], row[@"view_display_calls"], row[@"invalidations"], row[@"requested_area"], [row[@"offset_ms"] doubleValue]]);
    }
  return 0;
}

static int
report_logs(GSPTrace *t, GSPProcess *p, report_opts *o)
{
  NSUInteger limit = o->limit ? o->limit : NSUIntegerMax;
  if ([p.logMessages count] == 0)
    out(@"No os_log messages recorded.\n");
  for (GSPLogMessage *m in p.logMessages)
    {
      if (limit-- == 0)
        break;
      out([NSString stringWithFormat: @"%10.4fs [%@:%@] %@\n", [t relativeTime: m.time],
           m.subsystem, m.category, m.message]);
    }
  return 0;
}

static int
report_zombies(GSPTrace *t, GSPProcess *p, report_opts *o)
{
  if ([p.zombies count] == 0)
    {
      out(@"No messages to deallocated objects were recorded.\n");
      return 0;
    }
  for (GSPZombieEvent *z in p.zombies)
    {
      out([NSString stringWithFormat:
           @"%.4fs: -%@ sent to deallocated %@ at 0x%llx\n",
           [t relativeTime: z.time], z.selector ?: @"?", z.className ?: @"object",
           (unsigned long long)z.address]);
      out(stack_text(p, z.stack, @"    ", o->lines));
      out(@"  History:\n");
      for (GSPHistoryEvent *h in GSPZombieHistory(p, z))
        {
          NSString *who = @"";
          for (GSPSymbol *sym in [p.symbolicator symbolsForStack: h.stack])
            if (!sym.isSystem)
              {
                who = sym.name;
                break;
              }
          out([NSString stringWithFormat: @"    %.4fs %-11@ %@\n", [t relativeTime: h.time],
               h.kind, who]);
        }
    }
  return 0;
}

static int
report_io(GSPTrace *t, GSPProcess *p, report_opts *o, BOOL network, BOOL events)
{
  GSPTime s, e;
  range_for(t, o, &s, &e);
  GSPIOAnalysis *io = [[GSPIOAnalysis alloc] initWithProcess: p];
  if (!(network ? io.hasNetworkEvents : io.hasFileEvents))
    {
      out(network ? @"No network activity recorded (use the Network template).\n"
                  : @"No file activity recorded (use the File Activity template).\n");
      return 0;
    }
  if (o->byStack)
    {
      GSPCallTree *tree = configured([io callTreeForNetwork: network from: s to: e
                                                    options: o->treeOptions], o);
      [tree rebuild];
      out([tree textWithMaxDepth: o->depth minPercent: o->minPercent
                 weightFormatter: ^NSString *(uint64_t w) { return GSPFormatDuration(w / 1e9); }]);
      return 0;
    }
  if (events)
    {
      NSUInteger limit = o->limit ? o->limit : 50;
      const GSPIOEvent *ev = p.ioEvents;
      out([NSString stringWithFormat: @"%10@ %-8@ %10@ %12@  %@\n", @"Time", @"Op",
           @"Duration", @"Result", network ? @"Peer" : @"File"]);
      [[io eventsForNetwork: network from: s to: e] enumerateIndexesUsingBlock:
        ^(NSUInteger i, BOOL *stop) {
          static NSUInteger shown;
          if (shown++ >= limit)
            {
              *stop = YES;
              return;
            }
          out([NSString stringWithFormat: @"%9.4fs %-8@ %10@ %12lld  %@\n",
               [t relativeTime: ev[i].time], [GSPIOAnalysis operationName: ev[i].op],
               GSPFormatDuration(ev[i].duration / 1e9), (long long)ev[i].result,
               [io nameOfEvent: i]]);
        }];
      return 0;
    }
  NSUInteger limit = o->limit ? o->limit : 30;
  out([NSString stringWithFormat: @"%-44@ %6@ %8@ %12@ %8@ %12@ %6@ %10@\n",
       network ? @"Peer" : @"File", network ? @"Conn" : @"Opens",
       network ? @"Recvs" : @"Reads", network ? @"Received" : @"Bytes Read",
       network ? @"Sends" : @"Writes", network ? @"Sent" : @"Written",
       @"Errors", @"Time"]);
  for (GSPIOSummary *sum in [io summariesForNetwork: network from: s to: e])
    {
      if (limit-- == 0)
        break;
      NSString *name = [sum.name length] > 44
        ? [@"…" stringByAppendingString: [sum.name substringFromIndex: [sum.name length] - 43]]
        : sum.name;
      out([NSString stringWithFormat: @"%-44@ %6llu %8llu %12@ %8llu %12@ %6llu %10@\n", name,
           (unsigned long long)sum.opens, (unsigned long long)sum.reads,
           [GSPAllocationAnalysis formatBytes: sum.bytesRead],
           (unsigned long long)sum.writes, [GSPAllocationAnalysis formatBytes: sum.bytesWritten],
           (unsigned long long)sum.errors, GSPFormatDuration(sum.totalDuration / 1e9)]);
    }
  return 0;
}

static int
report_threads(GSPTrace *t, GSPProcess *p)
{
  NSMutableDictionary *cpu = [NSMutableDictionary dictionary];
  NSMutableDictionary *full = [NSMutableDictionary dictionary], *partial = [NSMutableDictionary dictionary];
  BOOL blocked = p.blockedWallSamplesEnabled;
  for (NSUInteger i = 0; i < p.sampleCount; i++)
    {
      const GSPSample *sm = &p.samples[i];
      NSNumber *k = [NSNumber numberWithUnsignedInt: sm->tid];
      if (gsp_sample_is_cpu(sm->kind))
        [cpu setObject: [NSNumber numberWithUnsignedLongLong:
          [[cpu objectForKey: k] unsignedLongLongValue] + sm->weight] forKey: k];
      else if (sm->kind == GSP_SAMPLE_BLOCKED)
        {
          /* Blocked time always belongs to its thread, with or without a stack. */
          GSPSampleMetadata metadata = [p metadataForSample: sm];
          NSMutableDictionary *into = (metadata.flags & GSP_BLOCKED_PARTIAL) ? partial : full;
          into[k] = @([into[k] unsignedLongLongValue] + metadata.durationNS);
        }
    }
  NSDictionary *waits = blocked ? GSPBlockedTimeByWait(t, p) : nil;
  for (GSPThreadInfo *th in [p sortedThreads])
    {
      NSNumber *k = [NSNumber numberWithUnsignedInt: th.tid];
      out([NSString stringWithFormat: @"%-28@ CPU %10@%@%@  started %.3fs%@\n", th.displayName,
           ms_formatter(p)([[cpu objectForKey: k] unsignedLongLongValue]),
           blocked ? [NSString stringWithFormat: @"  blocked %10@ (with stack %10@, no stack %10@)",
             GSPFormatDuration(([full[k] unsignedLongLongValue] + [partial[k] unsignedLongLongValue]) / 1e9),
             GSPFormatDuration([full[k] unsignedLongLongValue] / 1e9),
             GSPFormatDuration([partial[k] unsignedLongLongValue] / 1e9)] : @"",
           blocked ? [NSString stringWithFormat: @"  by wait: %@", wait_split(waits[k], NO)] : @"",
           [t relativeTime: th.startTime],
           th.endTime ? [NSString stringWithFormat: @"  ended %.3fs", [t relativeTime: th.endTime]] : @""]);
    }
  return 0;
}

/* Resolve against recorded thread metadata, never the numeric conversion of
   a name. Exact names take precedence over case-insensitive prefixes. */
static GSPThreadInfo *
report_thread(NSString *selector, GSPProcess *process)
{
  NSArray *threads = [process sortedThreads];
  NSMutableArray *matches = [NSMutableArray array];
  if ([selector isEqual: @"main"])
    {
      for (GSPThreadInfo *thread in threads)
        if (thread.isMain)
          [matches addObject: thread];
    }
  else if ([selector length] > 0 && [selector rangeOfCharacterFromSet:
             [[NSCharacterSet characterSetWithCharactersInString: @"0123456789"] invertedSet]].location == NSNotFound)
    {
      errno = 0;
      unsigned long long tid = strtoull([selector UTF8String], NULL, 10);
      if (errno != ERANGE && tid <= UINT32_MAX)
        for (GSPThreadInfo *thread in threads)
          if (thread.tid == tid)
            [matches addObject: thread];
    }
  else
    {
      for (GSPThreadInfo *thread in threads)
        if ([selector isEqual: thread.name] || [selector isEqual: thread.displayName])
          [matches addObject: thread];
      if ([matches count] == 0 && [selector length] > 0)
        for (GSPThreadInfo *thread in threads)
          if ([thread.name length] > 0 && [thread.name rangeOfString: selector
                options: NSCaseInsensitiveSearch | NSAnchoredSearch].location == 0)
            [matches addObject: thread];
    }
  if ([matches count] == 1)
    return [matches objectAtIndex: 0];
  NSMutableString *message = [NSMutableString stringWithFormat:
    [matches count] > 1 ? @"ambiguous thread selector '%@'" : @"no thread matches '%@'", selector];
  [message appendString: @"\nAvailable threads:"];
  for (GSPThreadInfo *thread in threads)
    [message appendFormat: @"\n  %u  %@", thread.tid, thread.displayName];
  err(message);
  return nil;
}

static int
cmd_report(NSArray *args)
{
  if ([args count] < 2)
    {
      err(@"report needs a trace and a report name");
      return 2;
    }
  NSString *path = [args objectAtIndex: 0];
  NSString *kind = [args objectAtIndex: 1];
  report_opts o = { 0 };
  NSUInteger runIndex = 0;
  o.charge = [NSMutableSet set];
  o.prune = [NSMutableSet set];
  o.sampleKind = @"cpu";
  o.threadSelectors = [NSMutableArray array];

  for (NSUInteger i = 2; i < [args count]; i++)
    {
      NSString *a = [args objectAtIndex: i];
      NSString *v = i + 1 < [args count] ? [args objectAtIndex: i + 1] : nil;
      BOOL takes = YES;
      if ([a isEqual: @"--run"]) { if (!parse_run_index(v, &runIndex)) return 2; }
      else if ([a isEqual: @"--invert"]) { o.treeOptions |= GSPCallTreeInvert; takes = NO; }
      else if ([a isEqual: @"--separate-threads"]) { o.treeOptions |= GSPCallTreeSeparateByThread; takes = NO; }
      else if ([a isEqual: @"--hide-system"]) { o.treeOptions |= GSPCallTreeHideSystemLibraries; takes = NO; }
      else if ([a isEqual: @"--flatten-recursion"]) { o.treeOptions |= GSPCallTreeFlattenRecursion; takes = NO; }
      else if ([a isEqual: @"--symbol-summary"]) { o.symbolSummary = YES; takes = NO; }
      else if ([a isEqual: @"--by-stack"]) { o.byStack = YES; takes = NO; }
      else if ([a isEqual: @"--by-line"]) { o.byLine = YES; takes = NO; }
      else if ([a isEqual: @"--persistent"]) { o.persistent = YES; takes = NO; }
      else if ([a isEqual: @"--hide-known"]) { o.hideKnown = YES; takes = NO; }
      else if ([a isEqual: @"--lines"]) { o.lines = YES; takes = NO; }
      else if ([a isEqual: @"--events"]) { o.events = YES; takes = NO; }
      else if ([a isEqual: @"--rollup"]) { o.rollup = YES; takes = NO; }
      else if ([a isEqual: @"--exclusive"]) { o.exclusive = YES; takes = NO; }
      else if (v == nil)
        {
          err([NSString stringWithFormat: @"%@ needs a value (or is unknown)", a]);
          return 2;
        }
      else if ([a isEqual: @"--sort"]) o.rollupSort = v;
      else if ([a isEqual: @"--group-by"]) o.groupBy = v;
      else if ([a isEqual: @"--weight"]) o.weight = v;
      else if ([a isEqual: @"--within"]) o.within = v;
      else if ([a isEqual: @"--message"]) o.withinMessage = v;
      else if ([a isEqual: @"--cycle"]) o.cycle = v;
      else if ([a isEqual: @"--kept-at"])
        {
          if (![@[@"end", @"interval"] containsObject: v])
            { err(@"--kept-at must be end or interval"); return 2; }
          o.keptAt = v;
        }
      else if ([a isEqual: @"--skip"])
        {
          NSScanner *sc = [NSScanner scannerWithString: v];
          NSInteger k;
          if (![sc scanInteger: &k] || ![sc isAtEnd] || k < 0)
            { err(@"--skip is a count of intervals, 0 or more"); return 2; }
          o.skip = (NSUInteger)k; o.haveSkip = YES;
        }
      else if ([a isEqual: @"--pid"]) o.pid = [v intValue];
      else if ([a isEqual: @"--thread"])
        {
          [o.threadSelectors addObject: v];
        }
      else if ([a isEqual: @"--kind"])
        {
          if (![@[@"cpu", @"wall", @"wall-blocked", @"wall-running"] containsObject: v])
            { err(@"--kind must be cpu, wall, wall-blocked or wall-running"); return 2; }
          o.sampleKind = v;
        }
      else if ([a isEqual: @"--range"])
        {
          NSArray *parts = [v componentsSeparatedByString: @"-"];
          if ([parts count] != 2) { err(@"--range is start-end in seconds"); return 2; }
          o.rangeStart = [[parts objectAtIndex: 0] doubleValue];
          o.rangeEnd = [[parts objectAtIndex: 1] doubleValue];
          o.haveRange = YES;
        }
      else if ([a isEqual: @"--depth"]) o.depth = (NSUInteger)[v intValue];
      else if ([a isEqual: @"--min-percent"]) o.minPercent = [v doubleValue];
      else if ([a isEqual: @"--limit"]) o.limit = (NSUInteger)[v intValue];
      else if ([a isEqual: @"--charge-to-caller"]) [o.charge addObject: v];
      else if ([a isEqual: @"--prune"]) [o.prune addObject: v];
      else if ([a isEqual: @"--focus"]) o.focus = v;
      else
        {
          err([NSString stringWithFormat: @"unknown option %@", a]);
          return 2;
        }
      if (takes)
        i++;
    }

  if ((o.rollup && ![kind isEqual: @"signposts"])
      || ((o.exclusive || o.rollupSort || o.groupBy) && !o.rollup))
    { err(@"--rollup, --exclusive, --sort and --group-by require signposts --rollup"); return 2; }
  if (o.groupBy && !GSPSignpostGroupingIsValid(o.groupBy))
    { err(@"--group-by must be name, message or message-prefix:<separator>"); return 2; }
  if (o.weight && ![@[@"bytes", @"count"] containsObject: o.weight])
    { err(@"--weight must be bytes or count"); return 2; }
  if (o.weight && !([kind isEqual: @"calltree"] || [kind isEqual: @"top"]))
    { err(@"--weight applies to calltree and top (allocation stacks)"); return 2; }
  if (o.weight && ![o.sampleKind isEqual: @"cpu"])
    { err(@"--weight weights allocation stacks; it cannot be combined with --kind"); return 2; }
  if (o.within && !([kind isEqual: @"calltree"] || [kind isEqual: @"top"] || [kind isEqual: @"growth"]))
    { err(@"--within applies to calltree, top and growth"); return 2; }
  if ((o.cycle || o.haveSkip || o.keptAt) && ![kind isEqual: @"growth"])
    { err(@"--cycle, --skip and --kept-at apply to the growth report"); return 2; }
  if (o.haveSkip && !o.cycle && !o.within)
    { err(@"--skip needs --cycle or --within <interval name>"); return 2; }
  if (o.keptAt && !o.within)
    { err(@"--kept-at needs growth --within <interval name>"); return 2; }
  if ([kind isEqual: @"growth"] && (!!o.cycle + !!o.within + !!o.haveRange) != 1)
    { err(@"growth needs one of --cycle <interval name>, --within <interval name> or --range <start-end seconds>"); return 2; }
  if (o.withinMessage && !o.within && !o.cycle)
    { err(@"--message needs --within or --cycle <interval name>"); return 2; }
  if (o.persistent && ([kind isEqual: @"calltree"] || [kind isEqual: @"top"]) && !o.weight)
    { err(@"--persistent with calltree or top needs --weight bytes|count"); return 2; }
  if (o.rollupSort && ![@[@"total", @"p95", @"max", @"count"] containsObject: o.rollupSort])
    { err(@"--sort must be total, p95, max or count"); return 2; }
  if ((o.rollup || [kind isEqual: @"display"]) && o.haveRange && (!isfinite(o.rangeStart) || !isfinite(o.rangeEnd)
      || o.rangeStart < 0 || o.rangeEnd < o.rangeStart))
    { err(@"--range must have finite, nonnegative, increasing endpoints"); return 2; }
  if (o.byLine)
    {
      if (![kind isEqual: @"top"] && ![kind isEqual: @"allocations"])
        { err(@"--by-line applies to top and allocations reports"); return 2; }
      o.lines = YES;
      o.treeOptions |= GSPCallTreeBySourceLine | GSPCallTreeTopFunctions;
      if ([kind isEqual: @"allocations"]) o.byStack = YES;
    }
  if (o.lines && ![@[@"top", @"calltree", @"hangs", @"zombies", @"leaks"] containsObject: kind]
      && !([@[@"allocations", @"files", @"network"] containsObject: kind] && o.byStack))
    { err(@"--lines requires a stack report (use --by-stack for allocations/files/network)"); return 2; }
  /* Only a report that asked for source lines says where they are missing,
     once per image, on stderr.  Symbolication may consult line tables for
     names too (PE images on Windows), and those notes must not reach a
     report that never asked for lines, nor stdout. */
  if (o.lines)
    [GSPSymbolicator setSourceUnavailableHandler: ^(NSString *imagePath) {
      fprintf(stderr, "source lines unavailable for %s\n", [imagePath UTF8String]);
    }];
  GSPTrace *t = open_trace_run(path, runIndex);
  if (t == nil)
    return 1;
  GSPProcess *p = pick_process(t, o.pid);
  if (p == nil)
    return 1;
  if (![o.sampleKind isEqual: @"cpu"]
      && ![kind isEqual: @"top"] && ![kind isEqual: @"calltree"])
    { err(@"--kind applies to top and calltree reports"); return 2; }
  if (([o.sampleKind isEqual: @"wall-blocked"] || [o.sampleKind isEqual: @"wall-running"])
      && !p.blockedWallSamplesEnabled)
    {
      err(@"this trace has no blocked/running flags; record with --wall-threads blocked");
      return 1;
    }
  if ([o.threadSelectors containsObject: @"all"] && o.threadSelectors.count > 1)
    { err(@"--thread all cannot be combined with another thread selector"); return 2; }
  for (NSString *selector in o.threadSelectors)
    {
      if ([selector isEqual: @"all"]) break;
      if (!o.threads) o.threads = [NSMutableSet set];
      GSPThreadInfo *thread = report_thread(selector, p);
      if (thread == nil)
        return 2;
      [o.threads addObject: [NSNumber numberWithUnsignedInt: thread.tid]];
    }
  if (o.symbolSummary) report_symbols(p);
  if ([kind isEqual: @"calltree"])
    return report_calltree(t, p, &o, NO);
  if ([kind isEqual: @"top"])
    return report_calltree(t, p, &o, YES);
  if ([kind isEqual: @"hangs"])
    return report_hangs(t, p, &o, path, runIndex);
  if ([kind isEqual: @"allocations"])
    return report_allocations(t, p, &o);
  if ([kind isEqual: @"growth"])
    return report_growth(t, p, &o);
  if ([kind isEqual: @"leaks"])
    return report_leaks(t, p, &o);
  if ([kind isEqual: @"signposts"])
    return report_signposts(t, p, &o);
  if ([kind isEqual: @"display"])
    return report_display(t, p, &o);
  if ([kind isEqual: @"logs"])
    return report_logs(t, p, &o);
  if ([kind isEqual: @"zombies"])
    return report_zombies(t, p, &o);
  if ([kind isEqual: @"threads"])
    return report_threads(t, p);
  if ([kind isEqual: @"files"])
    return report_io(t, p, &o, NO, o.events);
  if ([kind isEqual: @"network"])
    return report_io(t, p, &o, YES, o.events);
  err([NSString stringWithFormat: @"unknown report \"%@\"", kind]);
  return 2;
}

/* export --output writes a partial file beside the destination and moves
   it into place at the end, so an interrupted or failed export never leaves
   a partial file at the final path.  Paths are native: GNUstep's are UTF-16
   on Windows, so the wide calls are used there. */
#if defined(_WIN32)
typedef wchar_t export_char;
#  define export_unlink _wunlink
#else
typedef char export_char;
#  define export_unlink unlink
#endif

/* Removed by the signal handler if an export to --output is interrupted. */
static export_char *volatile export_partial_path;

static void
export_interrupted(int sig)
{
  if (export_partial_path)
    export_unlink(export_partial_path);
  signal(sig, SIG_DFL);
  raise(sig);
}

#if !defined(_WIN32)
static mode_t
current_umask(void)
{
  mode_t mask = umask(022);
  umask(mask);
  return mask;
}
#endif

/* Creates the partial file for output and sets *path to its native path
   (the caller frees it).  NULL with errno set on failure. */
static FILE *
open_export_partial(NSString *output, export_char **path)
{
  NSString *dir = [output stringByDeletingLastPathComponent];
  NSString *stem = [([dir length] ? dir : @".") stringByAppendingPathComponent:
    [NSString stringWithFormat: @".%@.partial-", [output lastPathComponent]]];
#if defined(_WIN32)
  /* No mkstemp: try names until one is new, created exclusively. */
  int pid = [[NSProcessInfo processInfo] processIdentifier];
  for (unsigned attempt = 0; attempt < 100; attempt++)
    {
      NSString *name = [stem stringByAppendingFormat: @"%d-%u", pid, attempt];
      const wchar_t *native = (const wchar_t *)[name fileSystemRepresentation];
      size_t bytes = (wcslen(native) + 1) * sizeof(wchar_t);
      wchar_t *p = malloc(bytes);
      if (p == NULL)
        return NULL;
      memcpy(p, native, bytes);
      int fd = _wopen(p, _O_WRONLY | _O_CREAT | _O_EXCL | _O_BINARY, _S_IREAD | _S_IWRITE);
      if (fd < 0)
        {
          int e = errno;
          free(p);
          if (e == EEXIST)
            continue;
          errno = e;
          return NULL;
        }
      FILE *f = _fdopen(fd, "wb");
      if (f == NULL)
        {
          int e = errno;
          _close(fd);
          _wunlink(p);
          free(p);
          errno = e;
          return NULL;
        }
      *path = p;
      return f;
    }
  errno = EEXIST;
  return NULL;
#else
  char *p = strdup([[stem stringByAppendingString: @"XXXXXX"] fileSystemRepresentation]);
  int fd = p ? mkstemp(p) : -1;
  FILE *f = fd >= 0 ? fdopen(fd, "w") : NULL;
  if (f == NULL)
    {
      int e = errno;
      if (fd >= 0) { close(fd); unlink(p); }
      free(p);
      errno = e;
      return NULL;
    }
  /* mkstemp creates it 0600; an export is an ordinary file. */
  fchmod(fd, 0644 & ~current_umask());
  *path = p;
  return f;
#endif
}

/* Moves the partial file over output.  nil on success, else the cause. */
static NSString *
commit_export_partial(export_char *path, NSString *output)
{
#if defined(_WIN32)
  /* rename does not replace an existing file on Windows. */
  if (MoveFileExW(path, (const wchar_t *)[output fileSystemRepresentation],
                  MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
    return nil;
  return [NSString stringWithFormat: @"Windows error %lu", (unsigned long)GetLastError()];
#else
  if (rename(path, [output fileSystemRepresentation]) == 0)
    return nil;
  return [NSString stringWithUTF8String: strerror(errno)];
#endif
}

static int
cmd_export(NSArray *args)
{
  signal(SIGINT, export_interrupted);
  signal(SIGTERM, export_interrupted);
#if defined(SIGHUP)
  signal(SIGHUP, export_interrupted);
#endif
  NSString *format = nil, *table = nil, *output = nil, *weight = nil;
  BOOL persistent = NO;
  GSPExportOptions options = 0;
  int pid = 0;

  if ([args count] < 1)
    {
      err(@"export needs a trace");
      return 2;
    }
  for (NSUInteger i = 1; i < [args count]; i += 2)
    {
      NSString *a = [args objectAtIndex: i];
      if ([a isEqual: @"--physical-frames"])
        {
          options |= GSPExportPhysicalFrames;
          i--;
          continue;
        }
      NSString *v = i + 1 < [args count] ? [args objectAtIndex: i + 1] : nil;
      if ([a isEqual: @"--persistent"])
        {
          persistent = YES;
          i--;   /* a flag: takes no value */
          continue;
        }
      if (v == nil)
        {
          err([NSString stringWithFormat: @"%@ needs a value", a]);
          return 2;
        }
      if ([a isEqual: @"--format"]) format = v;
      else if ([a isEqual: @"--table"]) table = v;
      else if ([a isEqual: @"--weight"]) weight = v;
      else if ([a isEqual: @"--output"] || [a isEqual: @"-o"]) output = v;
      else if ([a isEqual: @"--pid"]) pid = [v intValue];
      else
        {
          err([NSString stringWithFormat: @"unknown option %@", a]);
          return 2;
        }
    }
  if (format == nil)
    {
      err(@"export needs --format");
      return 2;
    }
  if (![[GSPExporter formats] containsObject: format])
    {
      err([NSString stringWithFormat: @"unknown format %@; choose one of: %@", format,
           [[GSPExporter formats] componentsJoinedByString: @", "]]);
      return 2;
    }
  if (table != nil && !([format isEqual: @"csv"] || [format isEqual: @"collapsed"]))
    {
      err(@"--table applies to --format csv and collapsed only");
      return 2;
    }
  if (table != nil && [format isEqual: @"collapsed"]
      && !([table isEqual: @"samples"] || [table isEqual: @"allocations"]))
    {
      err(@"collapsed --table must be samples or allocations");
      return 2;
    }
  if (table != nil && [format isEqual: @"csv"] && ![[GSPExporter csvTables] containsObject: table])
    {
      err([NSString stringWithFormat: @"unknown table %@; choose one of: %@", table,
           [[GSPExporter csvTables] componentsJoinedByString: @", "]]);
      return 2;
    }
  if ((weight || persistent) && !([format isEqual: @"collapsed"] && [table isEqual: @"allocations"]))
    {
      err(@"--weight and --persistent apply to --format collapsed --table allocations");
      return 2;
    }
  if (weight && ![@[@"bytes", @"count"] containsObject: weight])
    {
      err(@"--weight must be bytes or count");
      return 2;
    }
  GSPTrace *t = open_trace([args objectAtIndex: 0]);
  if (t == nil)
    return 1;
  GSPProcess *p = pick_process(t, pid);
  if (p == nil)
    return 1;
  BOOL (^write)(FILE *, NSError **) = ^BOOL (FILE *stream, NSError **e) {
    if (weight || persistent)
      return [GSPExporter writeAllocationStacks: t process: p weight: weight persistent: persistent
                                       toStream: stream error: e];
    return [GSPExporter writeTrace: t process: p format: format table: table
                           options: options toStream: stream error: e];
  };
  NSError *error = nil;
  if (output == nil || [output isEqual: @"-"])
    {
      BOOL ok = write(stdout, &error);
      if (fflush(stdout) != 0 && ok)
        {
          ok = NO;
          error = [NSError errorWithDomain: @"gstrace" code: 1 userInfo:
            @{NSLocalizedDescriptionKey: [NSString stringWithFormat: @"cannot write output: %s", strerror(errno)]}];
        }
      if (!ok)
        {
          err([error localizedDescription]);
          return 1;
        }
      return 0;
    }
  export_char *path = NULL;
  FILE *f = open_export_partial(output, &path);
  if (f == NULL)
    {
      err([NSString stringWithFormat: @"cannot write %@: %s", output, strerror(errno)]);
      return 1;
    }
  export_partial_path = path;
  BOOL ok = NO, closed = NO, committed = NO;
  @try
    {
      ok = write(f, &error);
      int closeFailed = fclose(f);
      int closeErrno = errno;
      closed = YES;
      if (closeFailed != 0 && ok)
        {
          ok = NO;
          error = [NSError errorWithDomain: @"gstrace" code: 1 userInfo:
            @{NSLocalizedDescriptionKey: [NSString stringWithFormat: @"cannot write %@: %s", output, strerror(closeErrno)]}];
        }
      if (ok)
        {
          NSString *moveFailure = commit_export_partial(path, output);
          if (moveFailure == nil)
            committed = YES;
          else
            {
              ok = NO;
              error = [NSError errorWithDomain: @"gstrace" code: 1 userInfo:
                @{NSLocalizedDescriptionKey: [NSString stringWithFormat: @"cannot write %@: %@", output, moveFailure]}];
            }
        }
    }
  @finally
    {
      /* Runs on every way out, including an exception (out of memory in an
         analysis, or while building an error), which then goes on to main.
         No Objective-C allocation here: it may be what just failed.  */
      if (!closed)
        fclose(f);
      export_partial_path = NULL;
      if (!committed)
        export_unlink(path);
      free(path);
    }
  if (!ok)
    {
      err([error localizedDescription]);
      return 1;
    }
  return 0;
}

static int
cmd_symbolicate(NSArray *args)
{
  if ([args count] < 1)
    {
      err(@"symbolicate needs a trace");
      return 2;
    }
  GSPTrace *t = open_trace([args objectAtIndex: 0]);
  if (t == nil)
    return 1;
  BOOL embed = NO;
  NSMutableArray *addrs = [NSMutableArray array];
  for (NSUInteger i = 1; i < [args count]; i++)
    {
      NSString *a = [args objectAtIndex: i];
      if ([a isEqual: @"--embed"])
        embed = YES;
      else
        [addrs addObject: a];
    }
  if (embed)
    {
      for (GSPProcess *p in t.processes)
        {
          NSDictionary *table = [p.symbolicator symbolSnapshotForAllStacks];
          NSString *file = [t.path stringByAppendingPathComponent:
            [NSString stringWithFormat: @"symbols-%d.plist", p.pid]];
          [table writeToFile: file atomically: YES];
          out([NSString stringWithFormat: @"%@: %lu symbols\n", [file lastPathComponent],
               (unsigned long)[(table[@"Symbols"] ?: table) count]]);
        }
    }
  GSPProcess *p = t.targetProcess;
  for (NSString *a in addrs)
    {
      unsigned long long v = strtoull([a UTF8String], NULL, 0);
      GSPSymbol *s = [p.symbolicator symbolForAddress: v];
      NSString *loc = [p.symbolicator sourceLocationForFrame: v index: 0];
      out([NSString stringWithFormat: @"%@  %@  (%@)%@\n", a, s.name, s.imageName ?: @"?",
           loc ? [@"  " stringByAppendingString: loc] : @""]);
    }
  return 0;
}

/* One side of a diff: every usable run of a run set (whole-set mode), or
   one trace.  *isSet says which. */
static NSArray *
diff_side(NSString *path, NSUInteger runIndex, NSString *label, BOOL *isSet)
{
  *isSet = NO;
  if (runIndex == 0 && [GSPRunSet isRunSetAtPath: path])
    {
      NSError *error = nil;
      GSPRunSet *set = [GSPRunSet runSetWithPath: path error: &error];
      if (set == nil)
        {
          err([NSString stringWithFormat: @"%@; comparing run 1 only", [error localizedDescription]]);
          GSPTrace *t = open_plain_trace(path);
          return t ? @[t] : nil;
        }
      *isSet = YES;
      fprintf(stderr, "%s: run set, %lu of %lu runs usable\n", label.UTF8String,
              (unsigned long)set.usableRuns.count, (unsigned long)set.runs.count);
      for (GSPRunSetRun *run in set.runs)
        if (!run.usable)
          fprintf(stderr, "  run %lu left out: %s\n", (unsigned long)run.index, run.problem.UTF8String);
      NSArray *traces = [set usableTraces: &error];
      if (traces == nil)
        err([error localizedDescription]);
      return traces;
    }
  GSPTrace *t = open_trace_run(path, runIndex);
  return t ? @[t] : nil;
}

/* Signed: a paired After can be below zero (see format_run_row). */
static NSString *
format_value(GSPComparisonKind kind, double v)
{
  return [GSPComparison formatValue: v kind: kind];
}

static NSString *
format_run_row(GSPComparisonKind kind, GSPComparisonRow *r)
{
  NSString *pct = isnan(r.percentChange) ? (r.after != 0 ? @"new" : @"-")
    : [NSString stringWithFormat: @"%.1f%%", r.percentChange];
  /* A paired After is Before + the change, which outlying pairs can pull to
     zero or below for a row that every after run has: name the after
     median too, so "-100%" is not read as the row having gone. */
  NSString *name = r.name;
  double afterMedian = r.isPaired ? [GSPComparison medianOf: r.afterValues] : NAN;
  if (r.isPaired && r.before > 0 && r.after <= 0 && afterMedian > 0)
    name = [NSString stringWithFormat: @"%@ (after median %@)", r.name,
            [format_value(kind, afterMedian) stringByTrimmingCharactersInSet:
              [NSCharacterSet whitespaceCharacterSet]]];
  return [NSString stringWithFormat: @"%11@ %10@ %11@ %10@ %@%11@ %8@ %6.1f  %@\n",
    format_value(kind, r.before), format_value(kind, r.beforeMAD),
    format_value(kind, r.after), format_value(kind, r.isPaired ? r.differenceMAD : r.afterMAD),
    r.delta < 0 ? @"-" : @"+", format_value(kind, fabs(r.delta)), pct, r.noise, name];
}

/* gstrace bench sets: YES when both paths are run sets from one bench (the
   same Bench Identifier, roles before and after).  Fills the traces of the
   pairs whose two runs are both usable, in pair order, and the number of
   pairs left out. */
static BOOL
bench_pairs(NSString *beforePath, NSString *afterPath, NSArray **beforeOut, NSArray **afterOut,
            NSUInteger *dropped, NSString **why)
{
  *dropped = 0;
  GSPRunSet *a = [GSPRunSet isRunSetAtPath: beforePath] ? [GSPRunSet runSetWithPath: beforePath error: NULL] : nil;
  GSPRunSet *b = [GSPRunSet isRunSetAtPath: afterPath] ? [GSPRunSet runSetWithPath: afterPath error: NULL] : nil;
  if (!a.bench || !b.bench)
    { *why = @"--paired needs two run sets recorded by one gstrace bench"; return NO; }
  if (![a.bench[@"Identifier"] isEqual: b.bench[@"Identifier"]])
    { *why = @"--paired: the two sets come from different gstrace bench runs (Bench identifiers differ)"; return NO; }
  if (![a.bench[@"Role"] isEqual: @"before"] || ![b.bench[@"Role"] isEqual: @"after"])
    { *why = @"--paired: give the bench's before set first and its after set second"; return NO; }
  NSMutableDictionary *byPair = [NSMutableDictionary dictionary];
  for (GSPRunSetRun *run in b.runs)
    if (run.pair) byPair[@(run.pair)] = run;
  NSMutableArray *x = [NSMutableArray array], *y = [NSMutableArray array];
  for (GSPRunSetRun *run in a.runs)
    {
      GSPRunSetRun *other = run.pair ? byPair[@(run.pair)] : nil;
      if (!other) { (*dropped)++; continue; }
      if (!run.usable || !other.usable)
        {
          fprintf(stderr, "  pair %lu left out: %s run %s\n", (unsigned long)run.pair,
                  run.usable ? "after" : "before", (run.usable ? other.problem : run.problem).UTF8String);
          (*dropped)++;
          continue;
        }
      NSError *error = nil;
      GSPTrace *t = [a traceForRun: run error: &error], *u = t ? [b traceForRun: other error: &error] : nil;
      if (!t || !u) { *why = [error localizedDescription]; return NO; }
      [x addObject: t]; [y addObject: u];
    }
  *beforeOut = x; *afterOut = y;
  return YES;
}

/* Exit: 0 pass, 1 gated regression or load failure, 3 too few usable runs. */
/* --fail-above-abs: a number with a unit, in seconds for time kinds or
   bytes for byte kinds.  NAN and *ok = NO on a malformed or mismatched value. */
static double
parse_absolute(NSString *text, BOOL time, BOOL *ok)
{
  *ok = NO;
  const char *c = [text UTF8String];
  char *rest = NULL;
  double v = strtod(c, &rest);
  if (rest == c || !isfinite(v) || v < 0)
    return NAN;
  NSString *unit = [[NSString stringWithUTF8String: rest]
    stringByTrimmingCharactersInSet: [NSCharacterSet whitespaceCharacterSet]];
  NSDictionary *units = time
    ? @{@"ns": @1e-9, @"us": @1e-6, @"\u00b5s": @1e-6, @"ms": @1e-3, @"s": @1.0}
    : @{@"B": @1.0, @"KB": @1024.0, @"KiB": @1024.0, @"MB": @1048576.0, @"MiB": @1048576.0,
        @"GB": @1073741824.0, @"GiB": @1073741824.0};
  NSNumber *scale = units[unit];
  if (!scale)
    return NAN;
  *ok = YES;
  return v * [scale doubleValue];
}

static int
diff_run_sets(NSArray *before, NSArray *after, GSPComparisonKind kind, NSUInteger limit,
              double threshold, double absolute, double noiseK, BOOL paired)
{
  BOOL gating = !isnan(threshold);
  if (paired && (before.count == 0 || (gating && before.count < 3)))
    {
      err([NSString stringWithFormat: @"too few usable pairs to %@: %lu%@",
           gating ? @"gate on noise" : @"compare", (unsigned long)before.count,
           gating ? @" (the noise test needs at least 3 pairs whose two runs are usable)" : @""]);
      return 3;
    }
  if (!paired && (before.count == 0 || after.count == 0 || (gating && (before.count < 3 || after.count < 3))))
    {
      err([NSString stringWithFormat: @"too few usable runs to %@: before has %lu, after has %lu%@",
           gating ? @"gate on noise" : @"compare", (unsigned long)before.count, (unsigned long)after.count,
           gating ? @" (the noise test needs at least 3 on each side; a plain bundle counts as 1)" : @""]);
      return 3;
    }
  if (kind == GSPCompareLeaks)
    for (GSPTrace *t in [before arrayByAddingObjectsFromArray: after])
      if (t.targetProcess.leakScanUnavailable || ![t.targetProcess.leakSnapshots count])
        {
          err(@"Cannot compare leaks: every run needs a successful latest leak scan.");
          return 2;
        }
  if (paired)
    out([NSString stringWithFormat: @"Paired comparison (gstrace bench): %lu pairs of interleaved runs.\n"
         @"Change = Hodges-Lehmann estimate of the per-pair differences (after - before); After = Before median + change.\n"
         @"The second +-MAD is the raw MAD of the differences about the change; noise = |change| / max(that MAD, floor),\n"
         @"floor = max(one sample quantum, 0.5%% of the before median; CPU rows, not the total: 0.6745 sqrt(samples), at most 3 samples).\n"
         @"Drift shared within a pair cancels.\n",
         (unsigned long)before.count]);
  else
  out([NSString stringWithFormat: @"Run-set comparison: medians of %lu before and %lu after runs.\n"
       @"+-MAD is the raw median absolute deviation (3 x raw MAD is about 2 sigma for normal noise);\n"
       @"noise = |change| / max(MAD before, MAD after, floor), floor = max(one sample quantum, 0.5%% of the before median;\n"
       @"CPU rows, not the total: 0.6745 sqrt(samples), at most 3 samples).\n"
       @"Sets recorded sequentially; between-set drift is not modelled, so keep --fail-above at or above it.\n",
       (unsigned long)before.count, (unsigned long)after.count]);
  if (gating)
    out([NSString stringWithFormat: @"Gate: %@ more than %.1f%%%@ AND noise above %.1f.\n",
         kind == GSPCompareSignposts ? @"any interval p95 grew" : @"the total grew", threshold,
         isnan(absolute) ? @"" : [NSString stringWithFormat: @" AND by more than %@",
           [GSPComparison kindIsTime: kind] ? GSPFormatDuration(absolute)
                                            : [GSPAllocationAnalysis formatBytes: (uint64_t)absolute]],
         noiseK]);
  out([NSString stringWithFormat: @"%11@ %10@ %11@ %10@ %12@ %8@ %6@  %@\n",
       @"Before med", @"+-MAD", paired ? @"After" : @"After med", paired ? @"+-MAD(d)" : @"+-MAD",
       @"Change", @"%", @"noise", @"Name"]);
  BOOL failed = NO;
  GSPComparisonRow *total = nil;
  if (kind != GSPCompareSignposts)
    {
      total = paired ? [GSPComparison totalForPairs: before with: after kind: kind]
                     : [GSPComparison totalForRuns: before with: after kind: kind];
      total.name = @"(total)";
      out(format_run_row(kind, total));
      failed = [GSPComparison row: total regressesAbove: threshold absolute: absolute noiseK: noiseK];
    }
  NSUInteger shown = 0;
  NSMutableArray *failing = [NSMutableArray array];
  for (GSPComparisonRow *r in paired ? [GSPComparison comparePairs: before with: after kind: kind]
                                      : [GSPComparison compareRuns: before with: after kind: kind])
    {
      if (kind == GSPCompareSignposts
          && [GSPComparison row: r regressesAbove: threshold absolute: absolute noiseK: noiseK])
        {
          failed = YES;
          [failing addObject: [NSString stringWithFormat: @"%@ (%+.1f%%, noise %.1f)", r.name, r.percentChange, r.noise]];
        }
      if (shown++ < limit)   /* the signpost gate still examines every row */
        out(format_run_row(kind, r));
    }
  if (failed)
    {
      if (total)
        err([NSString stringWithFormat: @"total median grew by %.1f%% (more than %.1f%%) and is %.1f x the noise (more than %.1f)",
             total.percentChange, threshold, total.noise, noiseK]);
      else
        err([NSString stringWithFormat: @"a signpost p95 median grew by more than %.1f%%%@ and more than %.1f x the noise: %@",
             threshold, isnan(absolute) ? @"" : [NSString stringWithFormat: @", by more than %@,", GSPFormatDuration(absolute)],
             noiseK, [failing componentsJoinedByString: @"; "]]);
      return 1;
    }
  return 0;
}

static int
cmd_diff(NSArray *args)
{
  NSString *kindName = @"cpu";
  NSUInteger limit = 25;
  double threshold = NAN, noiseK = 3, absolute = NAN;
  NSUInteger runIndex = 0;
  NSString *groupBy = nil, *absoluteText = nil;
  BOOL wantPaired = NO, wantUnpaired = NO, keepLocators = NO;
  NSMutableArray *paths = [NSMutableArray array];

  for (NSUInteger i = 0; i < [args count]; i++)
    {
      NSString *a = [args objectAtIndex: i];
      NSString *v = i + 1 < [args count] ? [args objectAtIndex: i + 1] : nil;
      if ([a isEqual: @"--kind"] && v) { kindName = v; i++; }
      else if ([a isEqual: @"--group-by"] && v) { groupBy = v; i++; }
      else if ([a isEqual: @"--fail-above-abs"] && v) { absoluteText = v; i++; }
      else if ([a isEqual: @"--paired"]) wantPaired = YES;
      else if ([a isEqual: @"--unpaired"]) wantUnpaired = YES;
      else if ([a isEqual: @"--keep-locators"]) keepLocators = YES;
      else if ([a isEqual: @"--limit"] && v) { limit = (NSUInteger)[v intValue]; i++; }
      else if ([a isEqual: @"--fail-above"] && v) { threshold = [v doubleValue]; i++; }
      else if ([a isEqual: @"--noise-k"] && v)
        {
          noiseK = [v doubleValue]; i++;
          if (!(noiseK > 0) || !isfinite(noiseK)) { err(@"--noise-k needs a positive number"); return 2; }
        }
      else if ([a isEqual: @"--run"]) { if (!parse_run_index(v, &runIndex)) return 2; i++; }
      else if ([a hasPrefix: @"--"])
        {
          err([NSString stringWithFormat: @"unknown option %@", a]);
          return 2;
        }
      else
        [paths addObject: a];
    }
  GSPComparisonKind kind;
  if ([paths count] != 2 || ![GSPComparison kindFromString: kindName kind: &kind])
    {
      err(@"diff <before.gstrace> <after.gstrace> [--kind cpu|allocations|leaks|signposts|files|network] [--limit n] [--fail-above percent [--fail-above-abs 0.5ms|64KiB]] [--noise-k k] [--run n] [--group-by name|message|message-prefix:<sep>] [--paired|--unpaired] [--keep-locators]");
      return 2;
    }
  if (keepLocators && kind != GSPCompareCPU && kind != GSPCompareCPUCallPaths)
    { err(@"--keep-locators applies to diff --kind cpu"); return 2; }
  [GSPComparison setFoldsLocators: !keepLocators];
  if (groupBy && kind != GSPCompareSignposts)
    { err(@"--group-by applies to diff --kind signposts"); return 2; }
  if (groupBy && !GSPSignpostGroupingIsValid(groupBy))
    { err(@"--group-by must be name, message or message-prefix:<separator>"); return 2; }
  [GSPComparison setSignpostGrouping: groupBy];
  if (absoluteText)
    {
      BOOL ok, time = [GSPComparison kindIsTime: kind];
      if (isnan(threshold))
        { err(@"--fail-above-abs needs --fail-above: a row fails only above both"); return 2; }
      absolute = parse_absolute(absoluteText, time, &ok);
      if (!ok)
        {
          err(time ? @"--fail-above-abs needs a time for this kind, such as 0.5ms (ns, us, ms, s)"
                   : @"--fail-above-abs needs a size for this kind, such as 64KiB (B, KiB, MiB, GiB)");
          return 2;
        }
    }
  if (wantPaired && wantUnpaired)
    { err(@"--paired and --unpaired are exclusive"); return 2; }
  if ((wantPaired || wantUnpaired) && runIndex)
    { err(@"--paired and --unpaired compare whole sets; drop --run"); return 2; }
  /* Two sets from one gstrace bench are compared pair by pair unless
     --unpaired; --paired on anything else is an error, never a fallback. */
  NSArray *pairedBefore = nil, *pairedAfter = nil;
  NSUInteger droppedPairs = 0;
  NSString *why = nil;
  BOOL benchSets = !wantUnpaired && !runIndex
    && bench_pairs(paths[0], paths[1], &pairedBefore, &pairedAfter, &droppedPairs, &why);
  if (wantPaired && !benchSets)
    { err(why ?: @"--paired needs two run sets recorded by one gstrace bench"); return 2; }
  if (benchSets)
    {
      fprintf(stderr, "Paired: %lu usable pairs%s\n", (unsigned long)pairedBefore.count,
              droppedPairs ? [[NSString stringWithFormat: @", %lu left out", (unsigned long)droppedPairs] UTF8String] : "");
      return diff_run_sets(pairedBefore, pairedAfter, kind, limit, threshold, absolute, noiseK, YES);
    }
  BOOL beforeIsSet = NO, afterIsSet = NO;
  NSArray *beforeRuns = diff_side(paths[0], runIndex, @"Before", &beforeIsSet);
  NSArray *afterRuns = diff_side(paths[1], runIndex, @"After", &afterIsSet);
  if (beforeRuns == nil || afterRuns == nil)
    return 1;
  if (beforeIsSet || afterIsSet)
    return diff_run_sets(beforeRuns, afterRuns, kind, limit, threshold, absolute, noiseK, NO);
  GSPTrace *before = beforeRuns[0];
  GSPTrace *after = afterRuns[0];
  if (kind == GSPCompareLeaks
      && (before.targetProcess.leakScanUnavailable || after.targetProcess.leakScanUnavailable
          || ![before.targetProcess.leakSnapshots count] || ![after.targetProcess.leakSnapshots count]))
    {
      err(@"Cannot compare leaks: both traces need a successful latest leak scan.");
      return 2;
    }
  if (kind == GSPCompareSignposts)
    {
      out([GSPComparison signpostGrouping]
        ? [NSString stringWithFormat: @"Signpost comparison: per-name and %@ p95 (nearest rank); --fail-above gates each row.\n",
            [GSPComparison signpostGrouping]]
        : @"Signpost comparison: per-name p95 (nearest rank); --fail-above gates any interval name.\n");
      for (GSPTrace *trace in @[before, after])
        {
          NSUInteger open = 0;
          for (GSPSignpost *post in trace.targetProcess.signposts) if (post.isOpen) open++;
          out([NSString stringWithFormat: @"%@: unmatched begins/truncated=%lu unmatched ends=%lu\n",
            trace == before ? @"Before" : @"After", (unsigned long)open,
            (unsigned long)trace.targetProcess.unmatchedSignpostEnds.count]);
        }
      out(@" Before p95    After p95   Change(%) Before count After count Before total  After total  Name\n");
      BOOL failed = NO;
      NSUInteger shown = 0;
      NSMutableArray *failing = [NSMutableArray array];
      for (GSPComparisonRow *row in [GSPComparison compare: before with: after kind: kind])
        {
          BOOL regression = [GSPComparison row: row regressesAbove: threshold absolute: absolute noiseK: 0];
          if (regression)
            {
              failed = YES;
              [failing addObject: [NSString stringWithFormat: @"%@ (%@)", row.name,
                row.before == 0 ? @"new" : [NSString stringWithFormat: @"%+.1f%%", row.percentChange]]];
            }
          if (shown++ >= limit) continue; /* The gate still examines every row. */
          out([NSString stringWithFormat: @"%11@ %11@ %11@ %12llu %11llu %12@ %12@  %@\n",
            GSPFormatDuration(row.before), GSPFormatDuration(row.after),
            row.before == 0 ? @"new" : [NSString stringWithFormat: @"%.1f%%", row.percentChange],
            (unsigned long long)row.beforeCount, (unsigned long long)row.afterCount,
            GSPFormatDuration(row.beforeTotal), GSPFormatDuration(row.afterTotal), row.name]);
        }
      if (failed) err([NSString stringWithFormat: @"a signpost p95 regression exceeds %.1f%%%@ (new nonzero intervals also fail): %@",
        threshold, isnan(absolute) ? @"" : [NSString stringWithFormat: @" and %@", GSPFormatDuration(absolute)],
        [failing componentsJoinedByString: @"; "]]);
      return failed ? 1 : 0;
    }
  BOOL time = [GSPComparison kindIsTime: kind];
  NSString *(^fmt)(double) = ^NSString *(double v) {
    if (time)
      return GSPFormatDuration(fabs(v));
    return [GSPAllocationAnalysis formatBytes: (uint64_t)fabs(v)];
  };
  GSPComparisonRow *total = [GSPComparison totalFor: before with: after kind: kind];
  out([NSString stringWithFormat: @"%12@ %12@ %13@ %8@  %@\n", @"Before", @"After", @"Change", @"%", @"Name"]);
  out([NSString stringWithFormat: @"%12@ %12@ %@%12@ %7.1f%%  %@\n", fmt(total.before), fmt(total.after),
       total.delta < 0 ? @"-" : @"+", fmt(total.delta),
       isnan(total.percentChange) ? 0.0 : total.percentChange, @"(total)"]);
  for (GSPComparisonRow *r in [GSPComparison compare: before with: after kind: kind])
    {
      if (limit-- == 0)
        break;
      NSString *pct = isnan(r.percentChange) ? @"    new"
        : [NSString stringWithFormat: @"%7.1f%%", r.percentChange];
      out([NSString stringWithFormat: @"%12@ %12@ %@%12@ %@  %@\n", fmt(r.before), fmt(r.after),
           r.delta < 0 ? @"-" : @"+", fmt(r.delta), pct, r.name]);
    }
  if (!isnan(threshold) && !isnan(total.percentChange) && total.percentChange > threshold
      && (isnan(absolute) || total.after - total.before > absolute))
    {
      err([NSString stringWithFormat: @"total grew by %.1f%%, more than %.1f%%%@",
           total.percentChange, threshold,
           isnan(absolute) ? @"" : [NSString stringWithFormat: @", and by %@ (more than %@)", fmt(total.delta), fmt(absolute)]]);
      return 1;
    }
  return 0;
}

/* gstrace bench [options] -- <before...> --vs <after...>
   Records the two commands interleaved (abba by default) into
   <output>/before.gstrace and <output>/after.gstrace, two ordinary run sets
   that share a Bench identifier, then diffs them pair by pair. */
static NSDictionary *
launch_description(GSPRecordingOptions *opts, NSString *templateName)
{
  return @{@"TargetPath": opts.executablePath, @"Arguments": opts.arguments ?: @[],
           @"WorkingDirectory": opts.workingDirectory ?: @"", @"EnvironmentAdditions": opts.environment ?: @{},
           @"Template": templateName, @"Instruments": opts.instrumentIdentifiers ?: @[],
           @"SampleIntervalMicroseconds": @(opts.sampleIntervalMicroseconds ?: 1000),
           @"TimeLimitSeconds": @(opts.timeLimit)};
}

static uint64_t
bench_random(uint64_t *state)
{
  uint64_t x = *state ?: 0x9E3779B97F4A7C15ull;
  x ^= x << 13; x ^= x >> 7; x ^= x << 17;
  return *state = x;
}

/* The roles of pair p (1-based) in order: "before" first or "after" first. */
static NSArray *
bench_block(NSString *order, NSUInteger p, uint64_t *state)
{
  BOOL afterFirst = [order isEqual: @"abba"] ? (p % 2 == 0)
    : [order isEqual: @"random"] ? (bench_random(state) >> 33) & 1 : NO;
  return afterFirst ? @[@"after", @"before"] : @[@"before", @"after"];
}

static int
cmd_bench(NSArray *args)
{
  NSString *usage = @"bench [options] -- <before command...> --vs <after command...>";
  NSUInteger sep = [args indexOfObject: @"--"];
  if (sep == NSNotFound)
    { err([NSString stringWithFormat: @"%@ (missing --)", usage]); return 2; }
  NSArray *options = [args subarrayWithRange: NSMakeRange(0, sep)];
  NSArray *commands = [args subarrayWithRange: NSMakeRange(sep + 1, args.count - sep - 1)];
  NSUInteger vs = [commands indexOfObject: @"--vs"];
  if (vs == NSNotFound)
    { err([NSString stringWithFormat: @"%@ (missing --vs)", usage]); return 2; }
  NSArray *beforeCommand = [commands subarrayWithRange: NSMakeRange(0, vs)];
  NSArray *afterCommand = [commands subarrayWithRange: NSMakeRange(vs + 1, commands.count - vs - 1)];
  if (beforeCommand.count == 0 || afterCommand.count == 0)
    { err([NSString stringWithFormat: @"%@ (the %@ command is empty)", usage,
           beforeCommand.count ? @"after" : @"before"]); return 2; }

  NSInteger pairs = 5, warmup = 1;
  NSString *order = @"abba", *output = nil, *kindName = @"cpu", *groupBy = nil, *absoluteText = nil;
  NSString *threshold = nil, *noiseK = nil;
  BOOL haveSeed = NO, keepGoing = NO, force = NO;
  unsigned long long seed = 0;
  NSMutableArray *record = [NSMutableArray array];
  NSSet *recordWithValue = [NSSet setWithObjects: @"--template", @"--instrument", @"--time-limit", @"--env",
    @"--cwd", @"--sample-interval", @"--wall-threads", @"--min-free", @"--max-size", @"--leak-interval", nil];
  NSSet *recordFlags = [NSSet setWithObjects: @"--thread-states", @"--inherit-stderr", @"--follow-children", nil];
  for (NSUInteger i = 0; i < options.count; i++)
    {
      NSString *a = options[i], *v = i + 1 < options.count ? options[i + 1] : nil;
      BOOL takes = YES;
      if ([a isEqual: @"--keep-going"]) { keepGoing = YES; takes = NO; }
      else if ([a isEqual: @"--force"]) { force = YES; takes = NO; }
      else if ([recordFlags containsObject: a]) { [record addObject: a]; takes = NO; }
      else if (v == nil)
        { err([NSString stringWithFormat: @"%@ needs a value (or is unknown)", a]); return 2; }
      else if ([a isEqual: @"--pairs"] || [a isEqual: @"--warmup"])
        {
          NSScanner *sc = [NSScanner scannerWithString: v];
          NSInteger k;
          BOOL isPairs = [a isEqual: @"--pairs"];
          if (![sc scanInteger: &k] || ![sc isAtEnd] || k < (isPairs ? 1 : 0) || k > 50)
            { err([NSString stringWithFormat: @"bad %@: give %@ to 50", a, isPairs ? @"1" : @"0"]); return 2; }
          if (isPairs) pairs = k; else warmup = k;
        }
      else if ([a isEqual: @"--order"])
        {
          if (![@[@"abba", @"alternate", @"random"] containsObject: v])
            { err(@"--order must be abba, alternate or random"); return 2; }
          order = v;
        }
      else if ([a isEqual: @"--seed"])
        {
          char *end = NULL;
          errno = 0;
          seed = strtoull([v UTF8String], &end, 10);
          if (!v.length || *end || errno || [v hasPrefix: @"-"]) { err(@"bad --seed: give a whole number"); return 2; }
          haveSeed = YES;
        }
      else if ([a isEqual: @"--output"] || [a isEqual: @"-o"]) output = v;
      else if ([a isEqual: @"--kind"]) kindName = v;
      else if ([a isEqual: @"--group-by"]) groupBy = v;
      else if ([a isEqual: @"--fail-above"]) threshold = v;
      else if ([a isEqual: @"--fail-above-abs"]) absoluteText = v;
      else if ([a isEqual: @"--noise-k"]) noiseK = v;
      else if ([recordWithValue containsObject: a]) [record addObjectsFromArray: @[a, v]];
      else if ([@[@"--repeat", @"--attach", @"--launch"] containsObject: a])
        { err([NSString stringWithFormat: @"%@ does not apply to bench (it launches both commands itself)", a]); return 2; }
      else
        { err([NSString stringWithFormat: @"unknown option %@", a]); return 2; }
      if (takes) i++;
    }
  if (haveSeed && ![order isEqual: @"random"])
    { err(@"--seed applies to --order random"); return 2; }
  GSPComparisonKind kind;
  if (![GSPComparison kindFromString: kindName kind: &kind])
    { err(@"--kind must be cpu, allocations, leaks, signposts, files or network"); return 2; }

  GSPRecordingOptions *opts[2];
  NSString *templates[2];
  NSArray *roles = @[@"before", @"after"];
  for (int r = 0; r < 2; r++)
    {
      NSInteger repeat = 0, ignored = -1;
      BOOL kg = NO;
      GSPRecordingOptions *parsed = nil;
      NSString *parsedTemplate = nil;
      NSArray *launch = [@[@"--launch"] arrayByAddingObjectsFromArray: r ? afterCommand : beforeCommand];
      int status = parse_record_args([record arrayByAddingObjectsFromArray: launch], &parsed, &parsedTemplate,
                                     &repeat, &ignored, &kg);
      if (status >= 0)
        return status;
      opts[r] = parsed; templates[r] = parsedTemplate;
      if (![opts[r].executablePath isAbsolutePath])
        opts[r].executablePath = [[[[NSFileManager defaultManager] currentDirectoryPath]
          stringByAppendingPathComponent: opts[r].executablePath] stringByStandardizingPath];
    }
  if (![[NSFileManager defaultManager] isExecutableFileAtPath: opts[0].executablePath]
      || ![[NSFileManager defaultManager] isExecutableFileAtPath: opts[1].executablePath])
    {
      err([NSString stringWithFormat: @"%@ is not an executable",
           [[NSFileManager defaultManager] isExecutableFileAtPath: opts[0].executablePath]
             ? opts[1].executablePath : opts[0].executablePath]);
      return 2;
    }
  if ([order isEqual: @"random"] && !haveSeed)
    seed = (unsigned long long)[[NSDate date] timeIntervalSince1970] * 1000003ull ^ (unsigned long long)getpid();

  NSFileManager *fm = [NSFileManager defaultManager];
  if (output == nil)
    {
      NSDateFormatter *f = [NSDateFormatter new];
      [f setDateFormat: @"yyyyMMdd-HHmmss"];
      output = [@"bench-" stringByAppendingString: [f stringFromDate: [NSDate date]]];
    }
  if (![output isAbsolutePath])
    output = [[fm currentDirectoryPath] stringByAppendingPathComponent: output];
  NSString *setPath[2] = { [output stringByAppendingPathComponent: @"before.gstrace"],
                           [output stringByAppendingPathComponent: @"after.gstrace"] };
  if ([fm fileExistsAtPath: setPath[0]] || [fm fileExistsAtPath: setPath[1]])
    {
      if (!force)
        { err([NSString stringWithFormat: @"%@ already holds a bench; use another --output or --force", output]); return 1; }
      for (int r = 0; r < 2; r++)
        if ([fm fileExistsAtPath: setPath[r]] && ![GSPRunSet isRunSetAtPath: setPath[r]])
          { err([NSString stringWithFormat: @"refusing to replace %@: it is not a run set", setPath[r]]); return 1; }
      for (int r = 0; r < 2; r++)
        [fm removeItemAtPath: setPath[r] error: NULL];
    }
  if (![fm createDirectoryAtPath: output withIntermediateDirectories: YES attributes: nil error: NULL])
    { err([NSString stringWithFormat: @"cannot create %@", output]); return 1; }

  NSString *benchID = [[NSUUID UUID] UUIDString];
  NSString *setID[2] = { [[NSUUID UUID] UUIDString], [[NSUUID UUID] UUIDString] };
  NSDictionary *launch[2] = { launch_description(opts[0], templates[0]), launch_description(opts[1], templates[1]) };
  uint64_t state = seed;
  fprintf(stderr, "Bench %s: %ld pairs, order %s%s, %ld warm-up pair(s)\n", output.UTF8String, (long)pairs,
          order.UTF8String, [order isEqual: @"random"] ? [[NSString stringWithFormat: @" (seed %llu)", seed] UTF8String] : "",
          (long)warmup);
  for (NSInteger w = 1; w <= warmup && !interrupted; w++)
    for (NSString *role in bench_block(order, (NSUInteger)w, &state))
      {
        int r = (int)[roles indexOfObject: role];
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:
          [NSString stringWithFormat: @"gstrace-bench-warmup-%@-%ld-%@.gstrace", benchID, (long)w, role]];
        fprintf(stderr, "Warm-up %ld of %ld: %s (discarded)\n", (long)w, (long)warmup, role.UTF8String);
        opts[r].outputPath = dir; opts[r].overwriteExistingTrace = NO;
        opts[r].runSetIdentifier = nil; opts[r].runSetIndex = 0;
        record_result res;
        int code = record_once(opts[r], templates[r], &res);
        [fm removeItemAtPath: dir error: NULL];
        if (code != 0 || !res.complete)
          {
            err([NSString stringWithFormat: @"warm-up %ld (%@) failed; nothing recorded", (long)w, role]);
            return code ? code : 1;
          }
      }
  if (interrupted)
    return 130;
  /* The measured pairs continue the order after the warm-up pairs, so abba
     stays balanced across the whole sequence. */
  NSMutableArray *entries[2] = { [NSMutableArray array], [NSMutableArray array] };
  NSUInteger next[2] = { 1, 1 }, usable[2] = { 0, 0 }, sequence = 0;
  int firstFailure = 0;
  BOOL stop = NO;
  for (NSInteger p = 1; p <= pairs && !stop && !interrupted; p++)
    for (NSString *role in bench_block(order, (NSUInteger)(p + warmup), &state))
      {
        if (stop || interrupted)
          break;
        int r = (int)[roles indexOfObject: role];
        NSUInteger k = next[r]++;
        sequence++;
        NSString *path = [GSPRunSet pathForRun: k inRunSet: setPath[r]];
        if (k == 2)
          [fm createDirectoryAtPath: [setPath[r] stringByAppendingPathComponent: @"runs"]
                withIntermediateDirectories: YES attributes: nil error: NULL];
        fprintf(stderr, "Pair %ld of %ld: %s (run %lu of that set)\n", (long)p, (long)pairs, role.UTF8String,
                (unsigned long)k);
        opts[r].outputPath = path; opts[r].overwriteExistingTrace = NO;
        opts[r].runSetIdentifier = setID[r]; opts[r].runSetIndex = k;
        record_result res;
        int code = record_once(opts[r], templates[r], &res);
        if (!res.started)
          {
            if (!firstFailure) firstFailure = code ? code : 1;
            if (k == 1)
              {
                err([NSString stringWithFormat: @"the %@ command could not start; nothing to compare", role]);
                return code ? code : 1;
              }
            if (!keepGoing) stop = YES;
            continue;
          }
        NSMutableDictionary *entry = [run_entry(k, k == 1 ? @"." : [@"runs" stringByAppendingPathComponent:
          [path lastPathComponent]], &res) mutableCopy];
        entry[@"Sequence"] = @(sequence);
        entry[@"Pair"] = @(p);
        [entries[r] addObject: entry];
        NSDictionary *bench = @{@"Identifier": benchID, @"Order": order, @"Seed": @(seed), @"Role": role,
                                @"Pairs": @(pairs)};
        NSError *error = nil;
        if (![GSPRunSet writeRunSetAtPath: setPath[r] identifier: setID[r] launch: launch[r]
                                requested: (NSUInteger)pairs warmup: (NSUInteger)warmup keepGoing: keepGoing
                                     runs: entries[r] bench: bench error: &error])
          {
            err([NSString stringWithFormat: @"cannot write %@: %@", GSPRunSetFileName, [error localizedDescription]]);
            return 1;
          }
        if (res.interrupted)
          { stop = YES; continue; }
        if (code == 0 && res.complete)
          usable[r]++;
        else
          {
            if (!firstFailure) firstFailure = code ? code : 1;
            if (!keepGoing)
              {
                err([NSString stringWithFormat: @"pair %ld: the %@ run failed; stopping (--keep-going records the rest)",
                     (long)p, role]);
                stop = YES;
              }
          }
      }
  fprintf(stderr, "Bench saved to %s: before %lu, after %lu usable runs of %ld pairs%s\n", output.UTF8String,
          (unsigned long)usable[0], (unsigned long)usable[1], (long)pairs, interrupted ? " (interrupted)" : "");
  if (interrupted)
    return 130;
  if (firstFailure && !keepGoing)
    return firstFailure;
  NSMutableArray *diff = [@[setPath[0], setPath[1], @"--kind", kindName] mutableCopy];
  if (threshold) [diff addObjectsFromArray: @[@"--fail-above", threshold]];
  if (absoluteText) [diff addObjectsFromArray: @[@"--fail-above-abs", absoluteText]];
  if (noiseK) [diff addObjectsFromArray: @[@"--noise-k", noiseK]];
  if (groupBy) [diff addObjectsFromArray: @[@"--group-by", groupBy]];
  [diff addObject: @"--paired"];
  int status = cmd_diff(diff);
  return status ? status : firstFailure;
}

static int
cmd_list(NSArray *args)
{
  NSString *what = [args count] ? [args objectAtIndex: 0] : @"templates";
  if ([what hasPrefix: @"template"])
    {
      for (GSPTemplate *t in [GSPTemplate allTemplates])
        out([NSString stringWithFormat: @"%-22@ %@\n%-22@ instruments: %@\n", t.name, t.summary,
             @"", [t.instrumentIdentifiers count]
               ? [t.instrumentIdentifiers componentsJoinedByString: @", "] : @"(none)"]);
      return 0;
    }
  if ([what hasPrefix: @"instrument"])
    {
      for (GSPInstrument *i in [GSPInstrument allInstruments])
        out([NSString stringWithFormat: @"%-22@ %-22@ %@%@\n", i.identifier, i.name, i.summary,
             i.requiresPrivilegedHelper ? @" [helper]" : @""]);
      return 0;
    }
  err(@"list templates|instruments");
  return 2;
}

static int
cmd_uninstall_helper(void)
{
  NSError *error = nil;
  NSString *staging = [GSPRecorder stageHelperForInstall: &error];
  if (staging == nil)
    {
      err([error localizedDescription]);
      return 1;
    }
  out(@"Removing the profiling helper (you will be asked for an administrator password)\n");
  NSTask *task = [NSTask launchedTaskWithLaunchPath: @"/usr/bin/pkexec"
    arguments: [NSArray arrayWithObjects:
      [staging stringByAppendingPathComponent: @"gstrace-helper"], @"uninstall", nil]];
  [task waitUntilExit];
  [[NSFileManager defaultManager] removeItemAtPath: staging error: NULL];
  return [task terminationStatus];
}

static int
cmd_install_helper(NSArray *args)
{
  /* Find the helper and policy next to this tool (build tree or install),
     copy them somewhere root can read, then run the helper's installer
     through pkexec.  */
  NSFileManager *fm = [NSFileManager defaultManager];
  NSError *error = nil;
  NSString *staging = [GSPRecorder stageHelperForInstall: &error];
  if (staging == nil)
    {
      err([error localizedDescription]);
      return 1;
    }
  out([NSString stringWithFormat: @"Installing %@ (you will be asked for an administrator password)\n",
       [GSPRecorder helperInstallLocation]]);
  NSTask *task = [NSTask launchedTaskWithLaunchPath: @"/usr/bin/pkexec"
    arguments: [NSArray arrayWithObjects:
      [staging stringByAppendingPathComponent: @"gstrace-helper"], @"install",
      @"--source", staging, nil]];
  [task waitUntilExit];
  [fm removeItemAtPath: staging error: NULL];
  (void)args;
  return [task terminationStatus];
}

#if defined(__linux__)
/* gstrace env: where the libgsperf headers and library are, found from
   gstrace's own path: <ancestor>/libgsperf or <ancestor>/runtime/libgsperf
   (the AppImage's usr/runtime/libgsperf, which holds libgsperf and nothing
   else), or a build tree's Runtime/obj and Runtime/include. */
static BOOL
find_libgsperf(NSString **libDir, NSString **includeDir)
{
  NSFileManager *fm = [NSFileManager defaultManager];
  char buffer[PATH_MAX];
  ssize_t length = readlink("/proc/self/exe", buffer, sizeof buffer - 1);
  if (length <= 0)
    return NO;
  NSString *dir = [[fm stringWithFileSystemRepresentation: buffer length: (NSUInteger)length]
                    stringByDeletingLastPathComponent];
  for (int up = 0; up < 3 && [dir length] > 1; up++)
    {
      dir = [dir stringByDeletingLastPathComponent];
      NSArray *layouts = @[
        @[[dir stringByAppendingPathComponent: @"libgsperf/lib"], [dir stringByAppendingPathComponent: @"libgsperf/include"]],
        @[[dir stringByAppendingPathComponent: @"runtime/libgsperf/lib"],
          [dir stringByAppendingPathComponent: @"runtime/libgsperf/include"]],
        @[[dir stringByAppendingPathComponent: @"Runtime/obj"], [dir stringByAppendingPathComponent: @"Runtime/include"]]];
      for (NSArray *layout in layouts)
        if ([fm fileExistsAtPath: [layout[0] stringByAppendingPathComponent: @"libgsperf.so.0"]]
            && [fm fileExistsAtPath: [layout[1] stringByAppendingPathComponent: @"os/signpost.h"]])
          {
            *libDir = layout[0];
            *includeDir = layout[1];
            return YES;
          }
    }
  return NO;
}

static NSString *
shell_quote(NSString *s)
{
  return [NSString stringWithFormat: @"'%@'",
    [s stringByReplacingOccurrencesOfString: @"'" withString: @"'\\''"]];
}

#endif /* __linux__ */

static int
cmd_env(NSArray *args)
{
#if !defined(__linux__)
  (void)args;
  err(@"gstrace env is not available on this platform");
  return 2;
#else
  BOOL libraryPathOnly = NO;
  for (NSString *a in args)
    if ([a isEqual: @"--library-path"])
      libraryPathOnly = YES;
    else
      {
        err(@"env [--library-path]");
        return 2;
      }
  NSString *lib = nil, *include = nil;
  if (!find_libgsperf(&lib, &include))
    {
      err(@"no libgsperf beside this gstrace (expected runtime/libgsperf in the AppImage, "
          @"or Runtime/obj in a build tree)");
      return 1;
    }
  const char *appimage = getenv("APPIMAGE");
  if (appimage != NULL && *appimage != '\0')
    err([NSString stringWithFormat: @"note: %@ is inside the running AppImage's mount, which changes "
         @"on every run; for a lasting setup, extract it with --appimage-extract", lib]);
  if (libraryPathOnly)
    {
      out([lib stringByAppendingString: @"\n"]);
      return 0;
    }
  out([NSString stringWithFormat:
    @"# libgsperf (gstrace " GSTRACE_VERSION @"). eval \"$(gstrace env)\", then either\n"
    @"#   link:    cc $GSPERF_CFLAGS app.c $GSPERF_LIBS, and run with $GSPERF_LIBRARY_PATH on\n"
    @"#            LD_LIBRARY_PATH (under gstrace: --env LD_LIBRARY_PATH=$GSPERF_LIBRARY_PATH);\n"
    @"#   or no link dependency (Linux): cc $GSPERF_DYNAMIC_CFLAGS app.c, which finds\n"
    @"#            libgsperf beside the recording agent when gstrace records it.\n"
    @"GSPERF_CFLAGS=%@\n"
    @"GSPERF_LIBS=%@\n"
    @"GSPERF_LIBRARY_PATH=%@\n"
    @"GSPERF_DYNAMIC_CFLAGS=%@\n"
    @"export GSPERF_CFLAGS GSPERF_LIBS GSPERF_LIBRARY_PATH GSPERF_DYNAMIC_CFLAGS\n",
    shell_quote([@"-I" stringByAppendingString: include]),
    shell_quote([NSString stringWithFormat: @"-L%@ -lgsperf", lib]),
    shell_quote(lib),
    shell_quote([NSString stringWithFormat: @"-I%@ -DGSP_SIGNPOST_DYNAMIC=1", include])]);
  return 0;
#endif
}

int
main(int argc, const char **argv)
{
  @autoreleasepool
    {
      NSArray *all = [[NSProcessInfo processInfo] arguments];
      NSArray *args = [all count] > 2
        ? [all subarrayWithRange: NSMakeRange(2, [all count] - 2)] : [NSArray array];
      NSString *cmd = [all count] > 1 ? [all objectAtIndex: 1] : nil;

      (void)argc;
      (void)argv;
      if (cmd == nil || [cmd isEqual: @"help"] || [cmd isEqual: @"--help"] || [cmd isEqual: @"-h"])
        {
          usage();
          return cmd == nil ? 2 : 0;
        }
      if ([cmd isEqual: @"version"] || [cmd isEqual: @"--version"])
        {
          out(@"gstrace " GSTRACE_VERSION "\n");
          return 0;
        }
      if ([cmd isEqual: @"record"])
        return cmd_record(args);
      /* Reading a trace or running an analysis raises NSMallocException
         when it runs out of memory.  */
      if ([cmd isEqual: @"info"] || [cmd isEqual: @"report"] || [cmd isEqual: @"export"]
          || [cmd isEqual: @"diff"] || [cmd isEqual: @"bench"]
          || [cmd isEqual: @"symbolicate"])
        {
          @try
            {
              if ([cmd isEqual: @"info"]) return cmd_info(args);
              if ([cmd isEqual: @"symbolicate"]) return cmd_symbolicate(args);
              if ([cmd isEqual: @"report"]) return cmd_report(args);
              if ([cmd isEqual: @"export"]) return cmd_export(args);
              if ([cmd isEqual: @"diff"]) return cmd_diff(args);
              return cmd_bench(args);
            }
          /* __unsafe_unretained works around an observed failure, not an ARC rule:
             with clang 19, libobjc2 2.3 and gnustep-base 1.31, a strong catch
             variable that is rethrown frees an NSObject-derived exception before
             the next handler gets it (GSPerformanceTests
             testRethrownExceptionSurvives).  */
          @catch (__unsafe_unretained NSException *e)
            {
              if (![[e name] isEqual: NSMallocException])
                @throw;
              err([NSString stringWithFormat: @"out of memory: %@", [e reason]]);
              return 1;
            }
        }
      if ([cmd isEqual: @"list"])
        return cmd_list(args);
      if ([cmd isEqual: @"env"])
        return cmd_env(args);
      if ([cmd isEqual: @"install-helper"])
        return cmd_install_helper(args);
      if ([cmd isEqual: @"uninstall-helper"])
        return cmd_uninstall_helper();
      err([NSString stringWithFormat: @"unknown command \"%@\"", cmd]);
      usage();
      return 2;
    }
}
