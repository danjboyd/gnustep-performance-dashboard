/* SPDX-License-Identifier: GPL-3.0-or-later */
/* A 32-bit (ARGB) top-level window filled with opaque red, for the screen
   capture check: a root capture does not contain its pixels.  */
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <stdio.h>
#include <unistd.h>

int main(void)
{
  Display *d = XOpenDisplay(NULL);
  if (!d) { fprintf(stderr, "no display\n"); return 1; }
  XVisualInfo vi;
  if (!XMatchVisualInfo(d, DefaultScreen(d), 32, TrueColor, &vi)) { fprintf(stderr, "no 32-bit visual\n"); return 2; }
  XSetWindowAttributes a = { 0 };
  a.colormap = XCreateColormap(d, DefaultRootWindow(d), vi.visual, AllocNone);
  a.background_pixel = 0xffff0000;   /* opaque red */
  a.border_pixel = 0;
  Window w = XCreateWindow(d, DefaultRootWindow(d), 100, 80, 200, 120, 0, 32, InputOutput, vi.visual,
                           CWColormap | CWBackPixel | CWBorderPixel, &a);
  XStoreName(d, w, "argb-window");
  XMapWindow(d, w);
  XSync(d, False);
  for (;;) { XClearWindow(d, w); XSync(d, False); sleep(1); }
}
