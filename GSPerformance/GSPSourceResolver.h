/* SPDX-License-Identifier: LGPL-2.1-or-later */
#import <Foundation/Foundation.h>

/* Private protocol. Nil means failure; an unknown DWARF answer is a valid
   frame array. Persistent sessions get one long first query for lazy DWARF. */
@interface GSPSourceResolver : NSObject
- (instancetype) initWithTool: (NSString *)tool image: (NSString *)image;
- (instancetype) initWithTool: (NSString *)tool image: (NSString *)image
                firstTimeout: (NSTimeInterval)first laterTimeout: (NSTimeInterval)later;
- (NSArray *) framesAtOffset: (uint64_t)offset;
- (void) close;
@end

/* Per-image serialization, one respawn, then bounded one-shot queries. */
@interface GSPImageSourceResolver : NSObject
- (instancetype) initWithTool: (NSString *)tool image: (NSString *)image;
- (NSArray *) framesAtOffset: (uint64_t)offset;
@end
