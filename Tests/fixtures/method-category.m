/* A category whose compiled selector and list live outside the main image. */
#import <Foundation/Foundation.h>
@interface RaceTarget : NSObject
@end
@interface RaceTarget (Probe)
- (int) category_probe: (int)value;
@end
@implementation RaceTarget (Probe)
- (int) category_probe: (int)value
{
  return value + 1;
}
@end
