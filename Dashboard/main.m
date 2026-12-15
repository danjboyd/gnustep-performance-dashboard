/* SPDX-License-Identifier: GPL-3.0-or-later */
#import <AppKit/AppKit.h>
#import "PDAppController.h"
#import <GSPerformance/GSPerformance.h>
#import "PDWelcomeArguments.h"
#import "GPUpdater.h"

/* Built without ARC (GNUmakefile) so that the outermost pool is an
   NSAutoreleasePool. With @autoreleasepool it is only libobjc2's, and
   libs-base's pool list then breaks: under the default theme and Sombre,
   ending a modal panel that holds a table, opened from a button or a menu
   item (the template chooser), sent -[NSAutoreleasePool emptyPool] into
   endless recursion.  */
int
main(int argc, const char **argv)
{
  @autoreleasepool
    {
      if (!GPUpdaterCaptureLaunchArguments(argc, argv))
        {
          fprintf(stderr, "Performance Dashboard: launch arguments could not be captured; update relaunch will use no arguments.\n");
        }
    }
  PDPrepareWelcomeProcessArguments(argc, argv);
  NSAutoreleasePool *pool = [NSAutoreleasePool new];
  PDAppController *controller;

  [GSPSymbolicator setResolvesSourcesAsynchronouslyOnMainThread: YES];
  [NSApplication sharedApplication];
  controller = [PDAppController new];
  [NSApp setDelegate: controller];
  [NSApp run];
  [controller release];
  [pool release];
  return 0;
}
