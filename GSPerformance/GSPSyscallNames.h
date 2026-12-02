/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPSyscallNames.h - Linux syscall names by number, per architecture.  */
#import <Foundation/Foundation.h>

/* The name of syscall `number` on `machine` (uname -m of the recording
   host: x86_64/amd64 or aarch64/arm64), or nil when unknown.  */
NSString *GSPSyscallName(NSInteger number, NSString *machine);
