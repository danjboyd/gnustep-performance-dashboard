/* trace-result-hash [--sorted] [--text | --decode-only] BUNDLE.gstrace

   Prints the SHA-256 of the canonical result text of a trace (see
   GSPResultHash.h). --text writes the text itself to stdout as it is
   produced, then the hash on stderr. --decode-only reads the trace and
   runs the same analyses without producing any text, as the baseline for
   measuring the hash's own memory. A test tool for comparing what two
   builds decode the same trace to; not installed.  */
#import <Foundation/Foundation.h>
#import <GSPerformance/GSPerformance.h>
#import "GSPResultHash.h"

int
main(int argc, char **argv)
{
  @autoreleasepool
    {
      BOOL sorted = NO, text = NO, decodeOnly = NO, bad = NO;
      NSString *path = nil;
      for (int i = 1; i < argc; i++)
        {
          if (strcmp(argv[i], "--sorted") == 0)
            sorted = YES;
          else if (strcmp(argv[i], "--text") == 0)
            text = YES;
          else if (strcmp(argv[i], "--decode-only") == 0)
            decodeOnly = YES;
          else if (path == nil && argv[i][0] != '-')
            path = [NSString stringWithUTF8String: argv[i]];
          else
            bad = YES;
        }
      if (path == nil || bad || (text && decodeOnly))
        {
          fprintf(stderr, "usage: trace-result-hash [--sorted] [--text | --decode-only] BUNDLE.gstrace\n");
          return 2;
        }
      NSError *error = nil;
      GSPTrace *trace = [GSPTrace traceWithPath: path error: &error];
      if (trace == nil)
        {
          fprintf(stderr, "trace-result-hash: %s\n", [[error localizedDescription] UTF8String]);
          return 1;
        }
      if (decodeOnly)
        {
          GSPResultDecodeOnly(trace);
          return 0;
        }
      NSString *hash = GSPResultWrite(trace, sorted, text ? stdout : NULL);
      if (fflush(stdout) != 0)
        return 1;
      fprintf(text ? stderr : stdout, "%s\n", [hash UTF8String]);
      return 0;
    }
}
