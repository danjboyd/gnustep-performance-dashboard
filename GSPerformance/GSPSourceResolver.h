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
/* Tests only: shorten the default 30 s first / 3 s later query budgets. */
+ (void) setDefaultFirstTimeout: (NSTimeInterval)first laterTimeout: (NSTimeInterval)later;
@end

/* Per-image serialization, one respawn, then bounded one-shot queries. When
   a one-shot query also fails the image is unavailable: later queries return
   nil at once and start no process. A new resolver (reload, or a changed
   image or debug file) starts fresh. */
@interface GSPImageSourceResolver : NSObject
- (instancetype) initWithTool: (NSString *)tool image: (NSString *)image;
- (NSArray *) framesAtOffset: (uint64_t)offset;
@property (atomic, readonly) BOOL unavailable;
@end
