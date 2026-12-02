/* SPDX-License-Identifier: GPL-3.0-or-later */
#import <AppKit/AppKit.h>
#import <GSPerformance/GSPerformance.h>
@interface PDInvestigationWindowController : NSWindowController
- (instancetype) initWithTrace: (GSPTrace *)trace process: (GSPProcess *)process
                   generations: (BOOL)generations start: (GSPTime)start end: (GSPTime)end;
/* Comparison only: offer other runs of the current trace's run set as the
   baseline.  `titles` name them, `loader` reads the run at a title's index,
   `current` names the run being compared; `selected` (a title index, or
   NSNotFound for none) becomes the baseline straight away.  */
- (void) offerBaselineRuns: (NSArray *)titles current: (NSString *)current
                  selected: (NSUInteger)selected
                    loader: (GSPTrace *(^)(NSUInteger index, NSError **error))loader;
@end
