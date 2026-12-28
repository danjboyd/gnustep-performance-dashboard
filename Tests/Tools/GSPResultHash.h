/* A canonical text of what a trace decodes to, and its SHA-256, for
   comparing builds (v0.1.19 M0). Test-side only: neither the text nor the
   hash is a file format or a promise.

   The text names every field and writes integers in decimal (addresses
   in hex), strings resolved and escaped, and stack ids replaced by their
   frame addresses, so it doesn't depend on struct layout, padding,
   pointer width, table capacity or the order stacks were interned.
   Tables are written in table order, so the hash is also an exact event
   and tag order check. With sorted, the lines of each section are sorted
   bytewise first: equal sorted hashes with different plain hashes mean
   the same content in a different order.  */
#import <Foundation/Foundation.h>

@class GSPTrace;

NSString *GSPResultText(GSPTrace *trace, BOOL sorted);
NSString *GSPResultSHA256Hex(NSData *data);
NSString *GSPResultHash(GSPTrace *trace, BOOL sorted);
