/* selector-boundary-late - a compiled class loaded with dlopen after the
   recorder's first method dump, so a later dump names its method through
   sel_getName.  */
#import <Foundation/Foundation.h>

@interface SelectorBoundaryLate : NSObject
- (int) selectorBoundaryLateMethod;
@end

@implementation SelectorBoundaryLate
- (int) selectorBoundaryLateMethod
{
  return 42;
}
@end
