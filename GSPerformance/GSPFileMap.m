/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPFileMap.m - see GSPFileMap.h.  */

#import "GSPFileMap.h"

/* libs-base 1.32 declares -initWithContentsOfFile:options:error:; with
   NSDataReadingMappedAlways it maps the file as +dataWithContentsOfMappedFile:
   does (NSDataReadingMappedIfSafe would read it all into memory), and it
   reports a failure through the error pointer it is given.  */
#if defined(GNUSTEP_BASE_MAJOR_VERSION) && defined(GNUSTEP_BASE_MINOR_VERSION) \
  && (GNUSTEP_BASE_MAJOR_VERSION > 1 \
      || (GNUSTEP_BASE_MAJOR_VERSION == 1 && GNUSTEP_BASE_MINOR_VERSION >= 32))
#define GSP_HAVE_DATA_READING_OPTIONS 1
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
#if defined(GSP_HAVE_DATA_READING_OPTIONS)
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
