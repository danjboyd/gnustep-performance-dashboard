/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPStackTable.h - deduplicated call stacks of one process.

   Index 0 is the empty stack.  Frames are stored leaf first: frame 0 is the
   sampled PC (or allocation call site) and later frames are return
   addresses.  */

#import <Foundation/Foundation.h>

@interface GSPStackTable : NSObject

- (uint32_t) internFrames: (const uint64_t *)frames count: (NSUInteger)count;
/* CPU sample attribution is part of stack identity. Identical event/wall
   frames must never acquire a CPU sample's overhead classification. */
- (uint32_t) internFrames: (const uint64_t *)frames count: (NSUInteger)count
             attribution: (uint32_t)attribution;
- (uint32_t) attributionForStack: (uint32_t)index;
- (const uint64_t *) framesForStack: (uint32_t)index count: (NSUInteger *)count;
- (NSUInteger) count;

/* Every distinct address used by any stack (for symbolication caches). */
- (NSSet *) allAddresses;

@end
