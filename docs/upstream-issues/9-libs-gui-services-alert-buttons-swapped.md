**Repository:** gnustep/libs-gui

**Status:** drafted 2026-12-22, not posted, and not filed for review: report
#115 (entry 7) is waiting for Daniel, entry 8 is queued behind it, and
reports are filed one at a time. Reproducer: `services_alert_buttons.m`
(next to this file; it is also inline in the body).

**Checked before drafting (2026-12-22):** libs-gui issues and pull requests,
open and closed, searched for "ANY name", "Abort Continue",
"registerAsServiceProvider" and "GSServicesManager": no report of this. The
lines are unchanged since 1999 (28711509a7); bc81c42da (2005) added the
comment "Give the user a chance to keep on going anyway" and kept the test.

**How we found it:** entry 8. With a long TMPDIR, services registration
fails at launch and this panel appears; its labels did the opposite of what
they say.

---

**Title:** "Unable to register application with ANY name": the default button is labelled Abort but keeps the application running, and Continue terminates it

### Summary

When `-[GSServicesManager registerAsServiceProvider]` cannot register the
application under its name or any of `<name>Copy1` … `<name>Copy99`, it
asks (`Source/GSServicesManager.m`, lines 1432–1445 on master b9c1b5d4e):

```objc
result = NSRunAlertPanel(appName,
  @"Unable to register application with ANY name",
  @"Abort", @"Continue", nil);
if (result == NSAlertDefaultReturn)
  {
    registered = YES;
  }
...
if (registered == NO)
  {
    [[NSApplication sharedApplication] terminate: self];
  }
```

The default button, "Abort" (`NSAlertDefaultReturn`, also chosen by Return),
sets `registered = YES`, so the application carries on. "Continue"
(`NSAlertAlternateReturn`) leaves `registered == NO`, so the application
terminates. Each button does what the other says.

### Steps to reproduce

`services_alert_buttons.m` (below) makes registration fail the way 100
running copies would: `./sab hold` registers `sab` and `sabCopy1` …
`sabCopy99`. While it runs, `./sab` starts as an application. Its
`-runModalForWindow:` prints the panel and, from inside the panel's modal
loop, sends the action of the button named by `SAB_PRESS`, as a click
would, so no window manager or input events are needed. The delegate
reports whether `-applicationDidFinishLaunching:` was reached or the
application is terminating.

```
gcc `gnustep-config --objc-flags` services_alert_buttons.m -o sab `gnustep-config --gui-libs`
./sab hold &
SAB_PRESS=Abort ./sab
SAB_PRESS=Continue ./sab
kill %1
```

Output (on an Xvfb display, with the _NET_WORKAREA warnings removed):

```
will press "Abort"
panel: sab | Unable to register application with ANY name
  button "Abort" returns 1 (default, Return)
  button "Continue" returns 0
clicking "Abort"
in the modal loop: sending "Abort"'s action
the panel's modal loop returned 1
RESULT: the application kept running (applicationDidFinishLaunching)

will press "Continue"
panel: sab | Unable to register application with ANY name
  button "Abort" returns 1 (default, Return)
  button "Continue" returns 0
clicking "Continue"
in the modal loop: sending "Continue"'s action
the panel's modal loop returned 0
RESULT: the application is terminating
```

Without `./sab hold` running, no panel appears and both runs reach
`-applicationDidFinishLaunching:`.

`services_alert_buttons.m`:

```objc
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
```

### Expected

"Abort" terminates the application and "Continue" lets it go on. Either
swap the labels (`@"Continue", @"Abort"`, so the default keeps going, as
the 2005 comment intends), or keep "Abort" as the default and test for
`NSAlertAlternateReturn`. Which button should be the default is the
maintainers' call.

### Versions

- libs-gui master b9c1b5d4e (2026-12-20) and libs-back 32f82de, on libs-base master 74ffadc62, built with GCC 14.2.0 and the GNU runtime (library combo gnu-gnu-gnu), Debian 13 x86_64, Xvfb: as above.
- Not run on a release, but `git blame` shows the label and test lines unchanged since 1999 (28711509a7).

Investigated, reproduced and written up with AI assistance (Claude).
