/* SPDX-License-Identifier: LGPL-2.1-or-later */
#import "GSPSourceResolver.h"
#include <string.h>
#if defined(_WIN32)
#include <windows.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>
#endif

static double
resolver_clock(void)
{
#if defined(_WIN32)
  return GetTickCount64() / 1000.0;
#else
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec / 1e9;
#endif
}

@implementation GSPSourceResolver
{
  NSTask *_task;
  NSFileHandle *_input, *_output;
  NSMutableData *_buffer;
  BOOL _failed;
}

- (instancetype) initWithTool: (NSString *)tool image: (NSString *)image
{
  if ((self = [super init]))
    {
      _buffer = [NSMutableData data];
      NSPipe *input = [NSPipe pipe], *output = [NSPipe pipe];
      _task = [NSTask new];
      _task.launchPath = tool;
      /* Address markers delimit the variable-length inline chains. */
      _task.arguments = @[@"-a", @"-i", @"-f", @"-C", @"-e", image];
      _task.standardInput = input;
      _task.standardOutput = output;
      _task.standardError = [NSFileHandle fileHandleWithNullDevice];
      _input = input.fileHandleForWriting;
      _output = output.fileHandleForReading;
      @try
        {
          [_task launch];
#if !defined(_WIN32)
          int fd = _input.fileDescriptor;
          int flags = fcntl(fd, F_GETFL);
          if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0)
            [self close];
#endif
        }
      @catch (NSException *e) { [self close]; }
    }
  return self;
}

- (void) dealloc { [self close]; }

- (void) close
{
  _failed = YES;
  @try { [_input closeFile]; } @catch (NSException *e) { }
  @try { [_output closeFile]; } @catch (NSException *e) { }
  _input = nil;
  _output = nil;
  @try
    {
      if ([_task isRunning]) [_task terminate];
      double deadline = resolver_clock() + 0.2;
      while ([_task isRunning] && resolver_clock() < deadline)
        [NSThread sleepForTimeInterval: 0.005];
#if !defined(_WIN32)
      if ([_task isRunning]) kill([_task processIdentifier], SIGKILL);
#endif
      if (_task && ![_task isRunning]) [_task waitUntilExit];
    }
  @catch (NSException *e) { }
  _task = nil;
}

- (BOOL) writeRequest: (NSData *)request
{
#if defined(_WIN32)
  DWORD written = 0;
  return WriteFile([_input nativeHandle], request.bytes, (DWORD)request.length, &written, NULL)
    && written == request.length;
#else
  /* A tool that exits must not send SIGPIPE to the application. Preserve
     an already pending signal and restore this thread's original mask. */
  sigset_t blocked, original, pending;
  sigemptyset(&blocked);
  sigaddset(&blocked, SIGPIPE);
  if (pthread_sigmask(SIG_BLOCK, &blocked, &original) != 0) return NO;
  sigpending(&pending);
  ssize_t n;
  do n = write(_input.fileDescriptor, request.bytes, request.length);
  while (n < 0 && errno == EINTR);
  if (n < 0 && errno == EPIPE && !sigismember(&pending, SIGPIPE))
    {
      struct timespec zero = { 0, 0 };
      sigtimedwait(&blocked, NULL, &zero);
    }
  pthread_sigmask(SIG_SETMASK, &original, NULL);
  return n == (ssize_t)request.length;
#endif
}

- (NSString *) readLineBefore: (double)deadline
{
  for (;;)
    {
      const char *bytes = _buffer.bytes;
      const char *newline = memchr(bytes, '\n', _buffer.length);
      if (newline)
        {
          NSUInteger n = newline - bytes;
          if (n && bytes[n - 1] == '\r') n--;
          NSString *line = [[NSString alloc] initWithBytes: bytes length: n encoding: NSUTF8StringEncoding];
          [_buffer replaceBytesInRange: NSMakeRange(0, newline - bytes + 1) withBytes: NULL length: 0];
          return line;
        }
      if (_buffer.length >= (1u << 20) || resolver_clock() >= deadline) return nil;
      char chunk[4096];
      NSInteger n = 0;
#if defined(_WIN32)
      DWORD available = 0, received = 0;
      HANDLE handle = [_output nativeHandle];
      if (!PeekNamedPipe(handle, NULL, 0, NULL, &available, NULL)) return nil;
      if (!available) { [NSThread sleepForTimeInterval: 0.005]; continue; }
      if (!ReadFile(handle, chunk, MIN(available, sizeof(chunk)), &received, NULL)) return nil;
      n = received;
#else
      struct pollfd fd = { _output.fileDescriptor, POLLIN, 0 };
      int ready = poll(&fd, 1, MAX(1, MIN(100, (int)((deadline - resolver_clock()) * 1000))));
      if (ready < 0 && errno == EINTR) continue;
      if (ready < 0) return nil;
      if (!ready) continue;
      n = read(fd.fd, chunk, sizeof(chunk));
      if (n < 0 && errno == EINTR) continue;
#endif
      if (n <= 0) return nil;
      [_buffer appendBytes: chunk length: (NSUInteger)n];
    }
}

- (NSArray *) framesAtOffset: (uint64_t)offset
{
  @synchronized (self)
    {
      if (_failed || offset == UINT64_MAX) return @[];
      NSString *request = [NSString stringWithFormat: @"0x%llx\n0xffffffffffffffff\n", (unsigned long long)offset];
      if (![self writeRequest: [request dataUsingEncoding: NSUTF8StringEncoding]])
        { [self close]; return @[]; }
      double deadline = resolver_clock() + 3;
      NSString *marker = [self readLineBefore: deadline];
      unsigned long long address = 0;
      NSScanner *scanner = [NSScanner scannerWithString: marker ?: @""];
      if (![scanner scanHexLongLong: &address] || !scanner.isAtEnd || address != offset)
        { [self close]; return @[]; }
      NSMutableArray *frames = [NSMutableArray array];
      for (NSUInteger i = 0; i < 128; i++)
        {
          NSString *function = [self readLineBefore: deadline];
          if ([function isEqual: @"0xffffffffffffffff"])
            {
              NSString *unknownFunction = [self readLineBefore: deadline];
              NSString *unknownLine = [self readLineBefore: deadline];
              if (![unknownFunction isEqual: @"??"] || ![unknownLine hasPrefix: @"??:"])
                { [self close]; return @[]; }
              return frames;
            }
          NSString *location = function ? [self readLineBefore: deadline] : nil;
          if (!location) break;
          NSRange discriminator = [location rangeOfString: @" (discriminator"];
          if (discriminator.location != NSNotFound)
            location = [location substringToIndex: discriminator.location];
          [frames addObject: @{ @"function": function, @"location": location }];
        }
      [self close];
      return @[];
    }
}
@end
