/* -[GSServicesManager registerAsServiceProvider] shows "Unable to register
   application with ANY name" with buttons Abort and Continue.  This program
   makes registration fail the way it fails when 100 copies of an application
   are running: "./sab hold" registers the names sab and sabCopy1..sabCopy99
   and waits; "SAB_PRESS=Abort ./sab" or "SAB_PRESS=Continue ./sab", started
   while it waits, clicks that button on the panel and reports whether the
   application keeps running.
   Expected: "Abort" ends the application, "Continue" keeps it running.  */
#import <AppKit/AppKit.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static NSString *press;

static void
collect(NSView *view, NSMutableArray *buttons, NSMutableArray *texts)
{
  NSEnumerator *e = [[view subviews] objectEnumerator];
  NSView *v;

  while ((v = [e nextObject]) != nil)
    {
      if ([v isKindOfClass: [NSButton class]])
        [buttons addObject: v];
      else if ([v isKindOfClass: [NSTextField class]])
        [texts addObject: [(NSTextField *)v stringValue]];
      collect(v, buttons, texts);
    }
}

/* Answers each modal panel by clicking, from inside its modal loop, the
   button named by SAB_PRESS (or the default button),
   so no window manager or input events are needed.  */
@interface App : NSApplication
@end

@implementation App
/* What a mouse click on the button does: send its action to its target.  */
- (void) click: (NSTimer *)timer
{
  NSButton *b = [timer userInfo];

  printf("in the modal loop: sending \"%s\"'s action\n", [[b title] UTF8String]);
  fflush(stdout);
  [NSApp sendAction: [b action] to: [b window] from: b];
  /* A real click arrives as an event, which wakes the modal loop to see
     that it was stopped; post one so this does too.  */
  [NSApp postEvent: [NSEvent otherEventWithType: NSApplicationDefined
    location: NSZeroPoint modifierFlags: 0 timestamp: 0
    windowNumber: [[b window] windowNumber] context: nil
    subtype: 0 data1: 0 data2: 0] atStart: NO];
}

- (NSInteger) runModalForWindow: (NSWindow *)panel
{
  NSMutableArray *buttons = [NSMutableArray array];
  NSMutableArray *texts = [NSMutableArray array];
  NSEnumerator *e;
  NSButton *b;
  NSButton *chosen = nil;

  collect([panel contentView], buttons, texts);
  printf("panel: %s\n", [[texts componentsJoinedByString: @" | "] UTF8String]);
  e = [buttons objectEnumerator];
  while ((b = [e nextObject]) != nil)
    {
      if ([b isHidden] || [b action] == NULL)
        continue;           /* the panel's icon */
      printf("  button \"%s\" returns %ld%s\n", [[b title] UTF8String], (long)[b tag],
        [[b keyEquivalent] isEqualToString: @"\r"] ? " (default, Return)" : "");
      if ([[b title] isEqualToString: press])
        chosen = b;
    }
  if (chosen == nil)
    {
      printf("no button \"%s\" here; clicking the default\n", [press UTF8String]);
      e = [buttons objectEnumerator];
      while ((b = [e nextObject]) != nil)
        if ([[b keyEquivalent] isEqualToString: @"\r"])
          chosen = b;
    }
  else
    printf("clicking \"%s\"\n", [[chosen title] UTF8String]);
  fflush(stdout);
  [[NSRunLoop currentRunLoop] addTimer:
    [NSTimer timerWithTimeInterval: 0.2 target: self
      selector: @selector(click:) userInfo: chosen repeats: NO]
    forMode: NSModalPanelRunLoopMode];
  {
    NSInteger code = [super runModalForWindow: panel];

    printf("the panel's modal loop returned %ld\n", (long)code);
    fflush(stdout);
    return code;
  }
}
@end

@interface Delegate : NSObject
@end

@implementation Delegate
- (void) applicationDidFinishLaunching: (NSNotification *)n
{
  printf("RESULT: the application kept running (applicationDidFinishLaunching)\n");
  fflush(stdout);
  _exit(0);
}
- (void) applicationWillTerminate: (NSNotification *)n
{
  printf("RESULT: the application is terminating\n");
  fflush(stdout);
}
@end

int
main(int argc, char **argv)
{
  NSAutoreleasePool *pool = [NSAutoreleasePool new];

  if (argc > 1 && strcmp(argv[1], "hold") == 0)
    {
      NSMutableArray *held = [NSMutableArray array];
      int i;

      for (i = 0; i < 100; i++)
        {
          NSString *name = (i == 0) ? @"sab"
            : [NSString stringWithFormat: @"sabCopy%d", i];
          NSConnection *c = [[NSConnection alloc]
            initWithReceivePort: [NSPort port] sendPort: nil];

          if ([c registerName: name] == NO)
            {
              printf("hold: could not register %s\n", [name UTF8String]);
              return 1;
            }
          [held addObject: c];
          [c release];
        }
      printf("hold: registered %lu names\n", (unsigned long)[held count]);
      fflush(stdout);
      [[NSRunLoop currentRunLoop] run];
      return 0;
    }
  /* The button comes from the environment: AppKit opens command-line
     arguments as documents.  */
  press = [[NSString alloc] initWithUTF8String:
    getenv("SAB_PRESS") != NULL ? getenv("SAB_PRESS") : "Abort"];
  printf("will press \"%s\"\n", [press UTF8String]);
  fflush(stdout);
  [App sharedApplication];
  [NSApp setDelegate: [Delegate new]];
  [NSApp run];
  printf("RESULT: -run returned\n");
  [pool release];
  return 0;
}
