/* TraceBuilder.h - writes synthetic trace bundles for unit tests.

   Addresses are given names through METHOD records, so tests control
   symbolication without real binaries.  */

#import <Foundation/Foundation.h>
#include <GSPerformance/gsp_format.h>

@interface TraceBuilder : NSObject

- (instancetype) initWithPID: (int)pid;

@property (nonatomic, readonly) uint64_t start;   /* stream start time (ns) */
@property (nonatomic, readonly) NSData *data;     /* the event stream so far */

- (void) image: (const char *)path base: (uint64_t)base start: (uint64_t)start end: (uint64_t)end;
- (void) image: (const char *)path base: (uint64_t)base start: (uint64_t)start end: (uint64_t)end buildID: (NSData *)identifier;
- (void) string: (uint32_t)identifier value: (const char *)value;
- (void) name: (uint64_t)address as: (NSString *)name;   /* METHOD record */
- (void) record: (uint16_t)type payload: (NSData *)payload;   /* any record, aux 0 */
- (void) thread: (uint32_t)tid name: (const char *)name main: (BOOL)isMain at: (uint64_t)t;
- (void) rename: (uint32_t)tid to: (const char *)name at: (uint64_t)t;   /* GSP_REC_THREAD_NAME */
- (void) stack: (uint32_t)identifier frames: (const uint64_t *)frames count: (unsigned)n;
- (void) sampleAt: (uint64_t)t tid: (uint32_t)tid kind: (uint32_t)kind weight: (uint16_t)w
           frames: (const uint64_t *)frames count: (unsigned)n;
- (void) sampleAt: (uint64_t)t tid: (uint32_t)tid kind: (uint32_t)kind weight: (uint16_t)w
            flags: (uint16_t)flags frames: (const uint64_t *)frames count: (unsigned)n;
- (void) allocatorFallbackStream;   /* GSP_STREAM_ALLOCATOR_FALLBACK */
- (void) leafCallerStream;          /* GSP_STREAM_LR_CALLER */
- (void) allocAt: (uint64_t)t address: (uint64_t)a size: (uint64_t)size stack: (uint32_t)stack;
- (void) allocAt: (uint64_t)t address: (uint64_t)a size: (uint64_t)size stack: (uint32_t)stack tid: (uint32_t)tid;
- (void) freeAt: (uint64_t)t address: (uint64_t)a;
/* A realloc that moved (or kept) block `from` to `a`.  */
- (void) reallocAt: (uint64_t)t address: (uint64_t)a from: (uint64_t)from
              size: (uint64_t)size stack: (uint32_t)stack tid: (uint32_t)tid;
- (void) tagAt: (uint64_t)t address: (uint64_t)a classString: (uint32_t)sid;
- (void) signpostAt: (uint64_t)t kind: (uint32_t)kind spid: (uint64_t)spid
               name: (uint32_t)nameID category: (uint32_t)catID message: (const char *)msg;
- (void) leakSnapshot: (uint32_t)ordinal at: (uint64_t)t leaks: (NSArray *)leaks; /* @[@[addr,size,stack,class]] */
- (void) ioAt: (uint64_t)time duration: (uint64_t)duration tid: (uint32_t)tid;
- (void) stateAt: (uint64_t)t first: (uint64_t)first tid: (uint32_t)tid state: (uint32_t)state polls: (uint32_t)polls;
- (void) blockedAt: (uint64_t)t tid: (uint32_t)tid payload: (gsp_blocked_payload)payload;
- (void) legacyHeader;
- (void) end: (uint64_t)t;
- (void) diagnosticAt: (uint64_t)t message: (const char *)message;
- (void) dropped: (uint64_t)count;
- (void) appendGarbage: (NSUInteger)bytes;   /* a torn final record */

/* Writes <dir>/events-<pid>.bin and an Info.plist; returns the bundle path. */
- (NSString *) writeBundleNamed: (NSString *)name instruments: (NSArray *)instruments;

@end
