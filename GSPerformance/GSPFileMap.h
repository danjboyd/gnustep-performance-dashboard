/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPFileMap.h - map a file read-only without a NULL error pointer.

   libs-base's +dataWithContentsOfMappedFile: passes a NULL error pointer to
   the file reader, which since libs-base 7474ed7e (2025-05; in the SDK pins
   d898f703 and base-1_32_0) writes an NSError through it when the file is
   missing or cannot be opened: the process crashes instead of getting nil.
   GSPMapFile() returns nil and an error for such a file.  Outside Windows
   it maps the file itself: libs-base also reads a file of 2 GiB or more
   into memory instead of mapping it (up to and including base-1_32_0).  */

#import <Foundation/Foundation.h>

/* The file at path, memory-mapped read-only, or nil with *error set (error
   may be NULL) when it is missing, unreadable or cannot be mapped.  */
NSData *GSPMapFile(NSString *path, NSError **error);
