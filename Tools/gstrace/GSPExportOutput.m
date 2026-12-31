/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Internal CLI writer/cleanup boundary, linked by the CLI and its tests. */
#import "GSPExportOutput.h"
#import <GSPerformance/GSPerformance.h>
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(_WIN32)
#  include <fcntl.h>
#  include <io.h>
#  include <windows.h>
#endif

static void
err(NSString *message)
{
  fprintf(stderr, "gstrace: %s\n", [message UTF8String]);
}

/* export --output writes a partial file beside the destination and moves
   it into place at the end, so an interrupted or failed export never leaves
   a partial file at the final path.  Paths are native: GNUstep's are UTF-16
   on Windows, so the wide calls are used there. */
#if defined(_WIN32)
typedef wchar_t export_char;
#  define export_unlink _wunlink
#else
typedef char export_char;
#  define export_unlink unlink
#endif

/* Removed by the signal handler if an export to --output is interrupted. */
static export_char *volatile export_partial_path;

static void
export_interrupted(int sig)
{
  if (export_partial_path)
    export_unlink(export_partial_path);
  signal(sig, SIG_DFL);
  raise(sig);
}

#if !defined(_WIN32)
static mode_t
current_umask(void)
{
  mode_t mask = umask(022);
  umask(mask);
  return mask;
}
#endif

/* Creates the partial file for output and sets *path to its native path
   (the caller frees it).  NULL with errno set on failure. */
static FILE *
open_export_partial(NSString *output, export_char **path)
{
  NSString *dir = [output stringByDeletingLastPathComponent];
  NSString *stem = [([dir length] ? dir : @".") stringByAppendingPathComponent:
    [NSString stringWithFormat: @".%@.partial-", [output lastPathComponent]]];
#if defined(_WIN32)
  /* No mkstemp: try names until one is new, created exclusively. */
  int pid = [[NSProcessInfo processInfo] processIdentifier];
  for (unsigned attempt = 0; attempt < 100; attempt++)
    {
      NSString *name = [stem stringByAppendingFormat: @"%d-%u", pid, attempt];
      const wchar_t *native = (const wchar_t *)[name fileSystemRepresentation];
      size_t bytes = (wcslen(native) + 1) * sizeof(wchar_t);
      wchar_t *p = malloc(bytes);
      if (p == NULL)
        return NULL;
      memcpy(p, native, bytes);
      int fd = _wopen(p, _O_WRONLY | _O_CREAT | _O_EXCL | _O_BINARY, _S_IREAD | _S_IWRITE);
      if (fd < 0)
        {
          int e = errno;
          free(p);
          if (e == EEXIST)
            continue;
          errno = e;
          return NULL;
        }
      FILE *f = _fdopen(fd, "wb");
      if (f == NULL)
        {
          int e = errno;
          _close(fd);
          _wunlink(p);
          free(p);
          errno = e;
          return NULL;
        }
      *path = p;
      return f;
    }
  errno = EEXIST;
  return NULL;
#else
  char *p = strdup([[stem stringByAppendingString: @"XXXXXX"] fileSystemRepresentation]);
  int fd = p ? mkstemp(p) : -1;
  FILE *f = fd >= 0 ? fdopen(fd, "w") : NULL;
  if (f == NULL)
    {
      int e = errno;
      if (fd >= 0) { close(fd); unlink(p); }
      free(p);
      errno = e;
      return NULL;
    }
  /* mkstemp creates it 0600; an export is an ordinary file. */
  fchmod(fd, 0644 & ~current_umask());
  *path = p;
  return f;
#endif
}

/* Moves the partial file over output.  nil on success, else the cause. */
static NSString *
commit_export_partial(export_char *path, NSString *output)
{
#if defined(_WIN32)
  /* rename does not replace an existing file on Windows. */
  if (MoveFileExW(path, (const wchar_t *)[output fileSystemRepresentation],
                  MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
    return nil;
  return [NSString stringWithFormat: @"Windows error %lu", (unsigned long)GetLastError()];
#else
  if (rename(path, [output fileSystemRepresentation]) == 0)
    return nil;
  return [NSString stringWithUTF8String: strerror(errno)];
#endif
}

void
GSPInstallExportSignalHandlers(void)
{
  signal(SIGINT, export_interrupted);
  signal(SIGTERM, export_interrupted);
#if defined(SIGHUP)
  signal(SIGHUP, export_interrupted);
#endif
}

int
GSPWriteExportOutput(GSPTrace *t, GSPProcess *p, NSString *format, NSString *table,
                    NSString *weight, BOOL persistent, GSPExportOptions options,
                    NSString *output, FILE *standardOutput)
{
  BOOL (^write)(FILE *, NSError **) = ^BOOL (FILE *stream, NSError **e) {
    if (weight || persistent)
      return [GSPExporter writeAllocationStacks: t process: p weight: weight persistent: persistent
                                       toStream: stream error: e];
    return [GSPExporter writeTrace: t process: p format: format table: table
                           options: options toStream: stream error: e];
  };
  NSError *error = nil;
  if (output == nil || [output isEqual: @"-"])
    {
      BOOL ok = write(standardOutput, &error);
      if (fflush(standardOutput) != 0 && ok)
        {
          ok = NO;
          error = [NSError errorWithDomain: @"gstrace" code: 1 userInfo:
            @{NSLocalizedDescriptionKey: [NSString stringWithFormat: @"cannot write output: %s", strerror(errno)]}];
        }
      if (!ok)
        {
          err([error localizedDescription]);
          return 1;
        }
      return 0;
    }
  export_char *path = NULL;
  FILE *f = open_export_partial(output, &path);
  if (f == NULL)
    {
      err([NSString stringWithFormat: @"cannot write %@: %s", output, strerror(errno)]);
      return 1;
    }
  export_partial_path = path;
  BOOL ok = NO, closed = NO, committed = NO;
  @try
    {
      ok = write(f, &error);
      int closeFailed = fclose(f);
      int closeErrno = errno;
      closed = YES;
      if (closeFailed != 0 && ok)
        {
          ok = NO;
          error = [NSError errorWithDomain: @"gstrace" code: 1 userInfo:
            @{NSLocalizedDescriptionKey: [NSString stringWithFormat: @"cannot write %@: %s", output, strerror(closeErrno)]}];
        }
      if (ok)
        {
          NSString *moveFailure = commit_export_partial(path, output);
          if (moveFailure == nil)
            committed = YES;
          else
            {
              ok = NO;
              error = [NSError errorWithDomain: @"gstrace" code: 1 userInfo:
                @{NSLocalizedDescriptionKey: [NSString stringWithFormat: @"cannot write %@: %@", output, moveFailure]}];
            }
        }
    }
  @finally
    {
      /* Runs on every way out, including an exception (out of memory in an
         analysis, or while building an error), which then goes on to main.
         No Objective-C allocation here: it may be what just failed.  */
      if (!closed)
        fclose(f);
      export_partial_path = NULL;
      if (!committed)
        export_unlink(path);
      free(path);
    }
  if (!ok)
    {
      err([error localizedDescription]);
      return 1;
    }
  return 0;
}
