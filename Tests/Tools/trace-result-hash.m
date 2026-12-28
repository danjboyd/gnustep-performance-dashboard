/* trace-result-hash [--sorted] [--text] BUNDLE.gstrace

   Prints the SHA-256 of the canonical result text of a trace (see
   GSPResultHash.h), or with --text the text itself. A test tool for
   comparing what two builds decode the same trace to; not installed.  */
#import <Foundation/Foundation.h>
#import <GSPerformance/GSPerformance.h>
#import "GSPResultHash.h"

int
main(int argc, char **argv)
{
  @autoreleasepool
    {
      BOOL sorted = NO, text = NO;
      NSString *path = nil;
      for (int i = 1; i < argc; i++)
        {
          if (strcmp(argv[i], "--sorted") == 0)
            sorted = YES;
          else if (strcmp(argv[i], "--text") == 0)
            text = YES;
          else if (path == nil && argv[i][0] != '-')
            path = [NSString stringWithUTF8String: argv[i]];
          else
            path = nil, argc = 0;
        }
      if (path == nil)
        {
          fprintf(stderr, "usage: trace-result-hash [--sorted] [--text] BUNDLE.gstrace\n");
          return 2;
        }
      NSError *error = nil;
      GSPTrace *trace = [GSPTrace traceWithPath: path error: &error];
      if (trace == nil)
        {
          fprintf(stderr, "trace-result-hash: %s\n", [[error localizedDescription] UTF8String]);
          return 1;
        }
      NSString *out = text ? GSPResultText(trace, sorted) : GSPResultHash(trace, sorted);
      fputs([out UTF8String], stdout);
      if (!text)
        fputs("\n", stdout);
      return 0;
    }
}
