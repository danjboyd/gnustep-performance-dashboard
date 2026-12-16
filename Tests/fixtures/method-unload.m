/* A class whose structures, method lists and selector names live only in
   this library, for method-race's unload mode, which dlcloses it while the
   agent's method dump is reading it.  */
#import <Foundation/Foundation.h>
@interface UnloadTarget : NSObject
- (int) unload_probe_first: (int)value;
- (int) unload_probe_second: (int)value;
@end
@implementation UnloadTarget
- (int) unload_probe_first: (int)value { return value + 1; }
- (int) unload_probe_second: (int)value { return value + 2; }
@end
