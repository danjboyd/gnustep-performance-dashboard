/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPFileMap.m - see GSPFileMap.h.  */

#import "GSPFileMap.h"

#if !defined(_WIN32)
#include <errno.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

/* The file is mapped here rather than with NSData: libs-base sets the length
   of a file of 2 GiB or more to 0 before it maps it (up to and including
   base-1_32_0), so the map fails and the whole file is read into memory
   instead.  An event stream can pass 2 GiB.  GSPTrace maps streams the same
   way.  */
@interface GSPMappedFileData : NSData
{
  void *_map;
  NSUInteger _length;
}
- (instancetype) initWithMap: (void *)map length: (NSUInteger)length;
@end

@implementation GSPMappedFileData
/* libs-base's -[NSData init] calls this designated initializer, which a
   subclass must override.  */
- (instancetype) initWithBytesNoCopy: (void *)bytes
                              length: (NSUInteger)length
                        freeWhenDone: (BOOL)shouldFree
{
  _map = NULL;
  _length = 0;
  return self;
}

- (instancetype) initWithMap: (void *)map length: (NSUInteger)length
{
  if ((self = [super init]) != nil)
    {
      _map = map;
      _length = length;
    }
  return self;
}

- (const void *) bytes
{
  return _map;
}

- (NSUInteger) length
{
  return _length;
}

- (void) dealloc
{
  if (_map != NULL)
    munmap(_map, _length);
}
@end

static NSError *
map_error(NSString *path, NSInteger code, int posix)
{
  NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject: path
                                                                 forKey: NSFilePathErrorKey];
  if (posix != 0)
    [info setObject: [NSError errorWithDomain: NSPOSIXErrorDomain code: posix userInfo: nil]
             forKey: NSUnderlyingErrorKey];
  return [NSError errorWithDomain: NSCocoaErrorDomain code: code userInfo: info];
}

/* The Cocoa read error for an open() that failed with errno.  */
static NSInteger
open_error_code(int posix)
{
  switch (posix)
    {
    case ENOENT:
    case ENOTDIR:
      return NSFileReadNoSuchFileError;
    case EACCES:
    case EPERM:
      return NSFileReadNoPermissionError;
    case ENAMETOOLONG:
      return NSFileReadInvalidFileNameError;
    default:
      return NSFileReadUnknownError;
    }
}
#else
/* libs-base 1.32 declares -initWithContentsOfFile:options:error:; with
   NSDataReadingMappedAlways it maps the file as +dataWithContentsOfMappedFile:
   does (NSDataReadingMappedIfSafe would read it all into memory), and it
   reports a failure through the error pointer it is given.  */
#if defined(GNUSTEP_BASE_MAJOR_VERSION) && defined(GNUSTEP_BASE_MINOR_VERSION) \
  && (GNUSTEP_BASE_MAJOR_VERSION > 1 \
      || (GNUSTEP_BASE_MAJOR_VERSION == 1 && GNUSTEP_BASE_MINOR_VERSION >= 32))
#define GSP_HAVE_DATA_READING_OPTIONS 1
#endif
#endif

NSData *
GSPMapFile(NSString *path, NSError **error)
{
  NSError *failure = nil;
  NSData *data = nil;

  if ([path length] == 0)
    {
      failure = [NSError errorWithDomain: NSCocoaErrorDomain
                                    code: NSFileReadInvalidFileNameError
                                userInfo: nil];
    }
  else
    {
#if !defined(_WIN32)
      int fd = open([path fileSystemRepresentation], O_RDONLY | O_CLOEXEC);
      struct stat st;

      if (fd < 0)
        {
          int posix = errno;
          failure = map_error(path, open_error_code(posix), posix);
        }
      else if (fstat(fd, &st) != 0)
        failure = map_error(path, NSFileReadUnknownError, errno);
      else if (!S_ISREG(st.st_mode))
        failure = map_error(path, NSFileReadUnknownError, 0);
      else if (st.st_size == 0)
        data = [NSData data];
      else if ((uint64_t)st.st_size > (uint64_t)NSUIntegerMax)
        failure = map_error(path, NSFileReadTooLargeError, 0);
      else
        {
          NSUInteger length = (NSUInteger)st.st_size;
          void *map = mmap(NULL, length, PROT_READ, MAP_PRIVATE, fd, 0);
          if (map == MAP_FAILED)
            failure = map_error(path, NSFileReadUnknownError, errno);
          else
            data = [[GSPMappedFileData alloc] initWithMap: map length: length];
        }
      if (fd >= 0)
        close(fd);
#elif defined(GSP_HAVE_DATA_READING_OPTIONS)
      data = [[NSData alloc] initWithContentsOfFile: path
                                            options: NSDataReadingMappedAlways
                                              error: &failure];
#else
      /* Older headers (MSYS2's 1.31.1) have no options:error: reader; check
         first, as the mapped reader itself may write through NULL.  A file
         removed between the check and the map is still a window here.  */
      NSFileManager *fm = [NSFileManager defaultManager];
      BOOL directory = NO;
      if ([fm fileExistsAtPath: path isDirectory: &directory] && !directory
          && [fm isReadableFileAtPath: path])
        data = [NSData dataWithContentsOfMappedFile: path];
#endif
      if (data == nil && failure == nil)
        failure = [NSError errorWithDomain: NSCocoaErrorDomain
                                      code: NSFileReadNoSuchFileError
                                  userInfo: [NSDictionary dictionaryWithObject: path
                                                                        forKey: NSFilePathErrorKey]];
    }
  if (data == nil && error)
    *error = failure;
  return data;
}
