/* SPDX-License-Identifier: LGPL-2.1-or-later */
#import <Foundation/Foundation.h>

/* Private, serialized addr2line protocol. Results are innermost first, with
   function and location strings. Failed sessions never restart per address. */
@interface GSPSourceResolver : NSObject
- (instancetype) initWithTool: (NSString *)tool image: (NSString *)image;
- (NSArray *) framesAtOffset: (uint64_t)offset;
- (void) close;
@end
