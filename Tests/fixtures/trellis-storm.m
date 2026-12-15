/* SPDX-License-Identifier: GPL-3.0-or-later */
/* From gnustep-cssbox's v0.1.10 Trellis retest.  Built against the pinned
   Trellis (out/gnustep-trellis), it is the precheck's storm stand-in.  */
/* 67 boxes, unchanged layout passes: each pass redraws every box on
   Trellis 4687267 (applyFrames ends with setNeedsDisplay). */
#import <AppKit/AppKit.h>
#import "TRBoxView.h"
int main(void)
{
  @autoreleasepool
    {
      [NSApplication sharedApplication];
      TRBoxView *root = [[TRBoxView alloc] initWithStyle: @"flex-direction: column; gap: 2px; padding: 4px"];
      int made = 1;
      for (int r = 0; r < 11; r++)
        {
          TRBoxView *row = [[TRBoxView alloc] initWithStyle: @"flex-direction: row; gap: 2px; height: 20px"];
          [root addSubview: row style: nil];
          made++;
          for (int c = 0; c < 5; c++)
            {
              [row addSubview: [[TRBoxView alloc] initWithStyle: @"flex-grow: 1; background-color: #ccd"] style: nil];
              made++;
            }
        }
      fprintf(stderr, "boxes %d\n", made);
      NSWindow *w = [[NSWindow alloc] initWithContentRect: NSMakeRect(0, 0, 400, 300)
                                                styleMask: NSWindowStyleMaskBorderless
                                                  backing: NSBackingStoreBuffered defer: NO];
      [w setReleasedWhenClosed: NO];
      [w setContentView: root];
      [w orderFront: nil];
      [root layoutTrellis];
      [w display];
      for (int pass = 0; pass < 20; pass++)
        {
          [root layoutTrellis];          /* nothing changed */
          [w displayIfNeeded];
          [[NSRunLoop currentRunLoop] runMode: NSDefaultRunLoopMode beforeDate: [NSDate dateWithTimeIntervalSinceNow: 0.02]];
        }
      [w close];
    }
  return 0;
}
