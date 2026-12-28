/* A canonical text of what a trace decodes to, and its SHA-256, for
   comparing builds (v0.1.19 M0). Test-side only: neither the text nor the
   hash is a file format or a promise.

   The text names every field and writes integers in decimal (addresses
   in hex), strings resolved and escaped, and stack ids replaced by their
   frame addresses, so it doesn't depend on struct layout, padding,
   pointer width, table capacity or the order stacks were interned.

   It is produced and hashed one line at a time: memory stays bounded by
   what the reader and the analyses already hold, whatever the event
   count. Each section is its lines followed by "end <name> count=N".
   Tables are written in table order, so the plain hash is also an exact
   event and tag order check.

   The sorted variant is order-independent: in place of a section's lines
   it writes "section <name> count=N sum=<hex>", where sum is the sum,
   modulo 2^256, of the SHA-256 of each line (UTF-8, without its newline)
   read as a big-endian integer. Equal sorted hashes with different plain
   hashes mean the same lines in a different order.  */
#import <Foundation/Foundation.h>
#include <stdio.h>

@class GSPTrace;

typedef struct
{
  uint32_t h[8];
  uint64_t length;
  uint8_t block[64];
  size_t used;
} GSPResultSHA256;

void GSPResultSHA256Init(GSPResultSHA256 *c);
void GSPResultSHA256Update(GSPResultSHA256 *c, const void *bytes, size_t length);
void GSPResultSHA256Final(GSPResultSHA256 *c, uint8_t digest[32]);
NSString *GSPResultSHA256Hex(NSData *data);

/* Streams the text to text (when not NULL) and returns the hex SHA-256
   of exactly the bytes it produced.  */
NSString *GSPResultWrite(GSPTrace *trace, BOOL sorted, FILE *text);
NSString *GSPResultHash(GSPTrace *trace, BOOL sorted);
/* For tests on small traces: the whole text in memory.  */
NSString *GSPResultText(GSPTrace *trace, BOOL sorted);
/* Everything GSPResultWrite computes from the trace (the analyses), with
   no text: the baseline for measuring the hash's own memory.  */
void GSPResultDecodeOnly(GSPTrace *trace);
