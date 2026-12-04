/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPSyscallNames.h - Linux syscall names by number, per architecture.  */
#import <Foundation/Foundation.h>

/* The name of syscall `number` on `machine` (uname -m of the recording
   host: x86_64/amd64 or aarch64/arm64), or nil when unknown.  */
NSString *GSPSyscallName(NSInteger number, NSString *machine);

/* How a partial blocked leaf reports its syscall: "recvfrom, syscall 45",
   "syscall 999" when the number has no name, or, when the agent recorded no
   syscall (-1), what is known: with a leaf PC the kernel listed the thread
   as blocked outside any syscall (an in-kernel wait such as a page fault);
   without one the thread was waiting when its state was read (S or D) but
   had woken by the time its syscall file was read, a separate read, so the
   kernel gave "running" and no PC.  The sample's time is still a wait.  */
NSString *GSPPartialLeafSyscallLabel(NSInteger number, BOOL hasPC, NSString *machine);
