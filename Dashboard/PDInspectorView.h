/* SPDX-License-Identifier: GPL-3.0-or-later */
/* PDInspectorView.h - the "Extended Detail" pane: a title, free text, for a
   hang its breakdown by function, and a stack trace (symbol, library,
   optional source line).  */

#import <AppKit/AppKit.h>
#import <GSPerformance/GSPerformance.h>

@interface PDInspectorView : NSView

- (void) showTitle: (NSString *)title
              text: (NSString *)text
             stack: (uint32_t)stack
           process: (GSPProcess *)process;
/* A hang's detail: the text, then where its time went (its breakdown, from
   GSPHangAnalysis: the top functions by self and by total time), then the
   one stack shown, labelled with stackLabel as one sample rather than the
   cause.  */
- (void) showTitle: (NSString *)title
              text: (NSString *)text
         breakdown: (GSPHangBreakdown *)breakdown
        stackLabel: (NSString *)stackLabel
             stack: (uint32_t)stack
           process: (GSPProcess *)process;
- (void) clear;
- (CGFloat) minimumWidth;

@end
