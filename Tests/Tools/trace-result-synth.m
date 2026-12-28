/* trace-result-synth EVENTS DIR

   Writes a synthetic trace bundle of about EVENTS events (allocations,
   frees, tags and samples on two threads, several stacks and classes)
   into DIR, and prints its path. For measuring trace-result-hash's
   memory at two sizes (Tests/Tools/result-hash-rss.py).  */
#import <Foundation/Foundation.h>
#import "TraceBuilder.h"

int
main(int argc, char **argv)
{
  @autoreleasepool
    {
      if (argc != 3)
        {
          fprintf(stderr, "usage: trace-result-synth EVENTS DIR\n");
          return 2;
        }
      unsigned long long events = strtoull(argv[1], NULL, 10);
      setenv("TMPDIR", argv[2], 1);
      TraceBuilder *b = [[TraceBuilder alloc] initWithPID: 6161];
      uint64_t t = b.start;
      [b thread: 6161 name: "main" main: YES at: t];
      [b thread: 6162 name: "worker" main: NO at: t];
      static const char *classes[] = { "Widget", "Gadget", "NSString", "NSArray" };
      for (uint32_t c = 0; c < 4; c++)
        [b string: 10 + c value: classes[c]];
      for (uint32_t s = 1; s <= 16; s++)
        {
          uint64_t f[4] = { 0x1000 * s + 0x10, 0x20000 + s, 0x30000 + s * 3, 0x400000 };
          [b stack: s frames: f count: 1 + s % 4];
        }
      /* Per 8 events: 4 allocations, 2 frees, 1 tag, 1 sample.  */
      uint64_t blocks = events / 8;
      for (uint64_t k = 0; k < blocks; k++)
        @autoreleasepool
          {
            uint64_t base = 0x10000000 + k * 0x400, at = t + 1000 + k * 100;
            for (uint32_t j = 0; j < 4; j++)
              [b allocAt: at + j address: base + j * 0x40 size: 16 + (k + j) % 7 * 16
                   stack: 1 + (uint32_t)((k + j) % 16) tid: 6161 + j % 2];
            [b freeAt: at + 10 address: base];
            if (k)
              [b freeAt: at + 11 address: base - 0x400 + 0x40];
            [b tagAt: at + 12 address: base + 0x80 classString: 10 + (uint32_t)(k % 4)];
            uint64_t f[3] = { 0x1010 + k % 5, 0x2020, 0x3030 };
            [b sampleAt: at + 50 tid: 6161 kind: GSP_SAMPLE_CPU weight: 1 frames: f count: 3];
          }
      [b end: t + 2000 + blocks * 100];
      NSString *path = [b writeBundleNamed: [NSString stringWithFormat: @"synth-%llu", events]
                               instruments: nil];
      printf("%s\n", [path UTF8String]);
      return 0;
    }
}
