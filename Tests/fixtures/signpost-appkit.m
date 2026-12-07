/* signpost-appkit - an AppKit target whose signposts come from libgsperf,
   linked or resolved at run time (-DGSP_SIGNPOST_DYNAMIC=1).  It loads its
   GNUstep backend (NSApplication, a window on the display), emits a
   "Window" interval and a "Ready" event, prints "backend <class>" and
   exits 0.  A loader that pulled in another GNUstep install would fail
   before that line ("Unable to find backend").  */

#import <AppKit/AppKit.h>
#import <GNUstepGUI/GSDisplayServer.h>
#include <os/signpost.h>
#include <stdio.h>

int
main(void)
{
  @autoreleasepool
    {
      bool prepared = gsp_signpost_prepare();
      os_log_t log = os_log_create("org.gnustep.pd.linkcheck", OS_LOG_CATEGORY_POINTS_OF_INTEREST);
      os_signpost_id_t spid = os_signpost_id_generate(log);
      os_signpost_interval_begin(log, spid, "Window", "%s", "open");
      [NSApplication sharedApplication];
      NSWindow *window = [[NSWindow alloc] initWithContentRect: NSMakeRect(0, 0, 120, 80)
        styleMask: NSTitledWindowMask backing: NSBackingStoreBuffered defer: NO];
      [window orderFront: nil];
      [[NSRunLoop currentRunLoop] runUntilDate: [NSDate dateWithTimeIntervalSinceNow: 0.2]];
      os_signpost_interval_end(log, spid, "Window");
      os_signpost_event_emit(log, OS_SIGNPOST_ID_EXCLUSIVE, "Ready");
      printf("backend %s prepared=%d recording=%d\n",
             object_getClassName(GSCurrentServer()), prepared, gsp_is_recording());
      fflush(stdout);
      [window close];
    }
  return 0;
}
