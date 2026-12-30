/* +[NSData dataWithContentsOfMappedFile:] and the other readers that pass a
   NULL error pointer, on a file that does not exist.  Expected: nil.
   Run with an argument 1, 2 or 3 to choose the call; each call is run in
   its own process because the failure is a crash.  */
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>

int
main(int argc, char **argv)
{
  NSAutoreleasePool *pool = [NSAutoreleasePool new];
  NSString *path = @"/tmp/mapped_null_error-no-such-file";
  int which = argc > 1 ? atoi(argv[1]) : 1;
  NSData *data = nil;
  NSData *other = nil;

  [[NSFileManager defaultManager] removeFileAtPath: path handler: nil];
  if (which == 1)
    {
      printf("+dataWithContentsOfMappedFile: ...\n");
      fflush(stdout);
      data = [NSData dataWithContentsOfMappedFile: path];
    }
  else if (which == 2)
    {
      printf("-initWithContentsOfMappedFile: ...\n");
      fflush(stdout);
      other = [NSData alloc];
      data = [other initWithContentsOfMappedFile: path];
      [data autorelease];
    }
  else
    {
      printf("-initWithContentsOfFile:options:NSDataReadingMappedAlways error:NULL ...\n");
      fflush(stdout);
      other = [NSData alloc];
      data = [other initWithContentsOfFile: path
                                   options: NSDataReadingMappedAlways
                                     error: NULL];
      [data autorelease];
    }
  printf("returned %s\n", data == nil ? "nil" : "data");
  [pool release];
  return 0;
}
