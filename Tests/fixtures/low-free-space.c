/* SPDX-License-Identifier: GPL-3.0-or-later */
/* LD_PRELOAD for gstrace in the stderr capture checks: fstatvfs reports
   1% of the filesystem free, below gstrace's default 5% recording floor,
   without filling the filesystem.  Capacity is reported as it is.  The
   launched target inherits the preload too; that is harmless, as the
   stderr flood target never asks for free space.  */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stddef.h>
#include <sys/statvfs.h>

static void
low(struct statvfs *fs)
{
  fs->f_bavail = fs->f_blocks / 100;
  fs->f_bfree = fs->f_bavail;
}

int
fstatvfs(int fd, struct statvfs *fs)
{
  static int (*real)(int, struct statvfs *);
  if (real == NULL)
    real = (int (*)(int, struct statvfs *))dlsym(RTLD_NEXT, "fstatvfs");
  int r = real(fd, fs);
  if (r == 0)
    low(fs);
  return r;
}

int
statvfs(const char *path, struct statvfs *fs)
{
  static int (*real)(const char *, struct statvfs *);
  if (real == NULL)
    real = (int (*)(const char *, struct statvfs *))dlsym(RTLD_NEXT, "statvfs");
  int r = real(path, fs);
  if (r == 0)
    low(fs);
  return r;
}
