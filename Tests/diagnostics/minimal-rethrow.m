/* Foundation-only illustration: no XCTest, custom exception or allocation hook. */
#define _GNU_SOURCE 1
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <dlfcn.h>
#endif
static void __attribute__((noinline)) raiseStop(void)
{ [NSException raise: @"Probe" format: @"stop"]; }
static void __attribute__((noinline)) bareRethrow(void)
{
  @try { raiseStop(); }
  @catch (NSException *e) { @throw; }
}
static void __attribute__((noinline)) objectRethrow(void)
{
  @try { bareRethrow(); }
  @catch (NSException *e) { @throw e; }
}
int main(int argc, char **argv)
{
#ifdef _WIN32
  HMODULE module;
  char path[MAX_PATH];
  if (!GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                         GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                         (LPCSTR)(void *)&objc_getClass, &module)
      || !GetModuleFileNameA(module, path, sizeof(path))) return 4;
  fprintf(stderr, "RUNTIME %s\n", path);
#else
  Dl_info info;
  if (!dladdr((void *)&objc_getClass, &info)) return 4;
  fprintf(stderr, "RUNTIME %s\n", info.dli_fname);
#endif
  fflush(stderr);
  if (argc != 2) return 2;
  @autoreleasepool
    {
      @try
        {
          if (!strcmp(argv[1], "control")) raiseStop();
          else if (!strcmp(argv[1], "bare")) bareRethrow();
          else if (!strcmp(argv[1], "bare-object")) objectRethrow();
          else return 2;
        }
      @catch (NSException *e)
        { return [[e name] isEqual: @"Probe"] ? 0 : 3; }
    }
  return 3;
}
