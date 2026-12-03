/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPSyscallNames.h - Linux syscall names by number, per architecture.  */
#import <Foundation/Foundation.h>

/* The name of syscall `number` on `machine` (uname -m of the recording
   host: x86_64/amd64 or aarch64/arm64), or nil when unknown.  */
NSString *GSPSyscallName(NSInteger number, NSString *machine);

/* How a partial blocked leaf reports its syscall: "recvfrom, syscall 45",
   "syscall 999" when the number has no name, or, when the agent recorded no
   syscall (-1), why: with a leaf PC the kernel listed the thread as blocked
   outside any syscall (an in-kernel wait such as a page fault); without one
   the thread had woken by the time its syscall file was read, so there was
   no PC to record.  */
NSString *GSPPartialLeafSyscallLabel(NSInteger number, BOOL hasPC, NSString *machine);
