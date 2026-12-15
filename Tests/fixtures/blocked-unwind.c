/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Standalone remote-AS metadata fault/lifetime regression. */
#include "gsp_remote_unwind.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <poll.h>
#include <dlfcn.h>
#include <link.h>
#include <sys/mman.h>
#include <string.h>

extern _Atomic(void (*)(uintptr_t)) gsp_remote_read_hook;
extern void gsp_remote_test_flush(void);
extern unsigned gsp_remote_test_finds(void);
extern unsigned gsp_remote_test_failure;
static uintptr_t protect_page, lo, hi;
static size_t page_size;
static int protected, pipefd[2], unmap_expression;
static uintptr_t expression_page;
static int (*expression_frame)(int (*)(void));
static atomic_int ready;
static ucontext_t ctx;
static volatile int sink;

static void
fault_hook(uintptr_t p)
{
  if (p >= protect_page && p - protect_page < page_size)
    {
      gsp_remote_read_hook = NULL;
      if (unmap_expression)
        { if (munmap((void *)protect_page, page_size)) abort(); }
      else if (mprotect((void *)protect_page, page_size, PROT_NONE)) abort();
      protected = 1;
    }
}

static int
main_header(struct dl_phdr_info *image, size_t size, void *unused)
{
  (void)size; (void)unused;
  if (image->dlpi_name && image->dlpi_name[0]) return 0;
  for (unsigned j = 0; j < image->dlpi_phnum; j++)
    if (image->dlpi_phdr[j].p_type == PT_GNU_EH_FRAME)
      protect_page = (image->dlpi_addr + image->dlpi_phdr[j].p_vaddr) & ~(page_size - 1);
  return 1;
}

static int
expression_header(struct dl_phdr_info *image, size_t size, void *unused)
{
  (void)size; (void)unused;
  if (!image->dlpi_name || !strstr(image->dlpi_name, "expression.so")) return 0;
  for (unsigned j = 0; j < image->dlpi_phnum; j++)
    if (image->dlpi_phdr[j].p_type == PT_GNU_EH_FRAME)
      {
        uintptr_t header = image->dlpi_addr + image->dlpi_phdr[j].p_vaddr;
        int32_t relative; memcpy(&relative, (void *)(header + 4), sizeof(relative));
        expression_page = (header + 4 + relative) & ~(page_size - 1);
      }
  return 1;
}

__attribute__((noinline)) int
frame9(void)
{
  gsp_remote_capture(&ctx);
  atomic_store(&ready, 1);
  struct pollfd p = { pipefd[0], POLLIN, 0 };
  return poll(&p, 1, 5000);
}

#define FRAME(N, NEXT) \
  __attribute__((noinline)) int frame##N(void) \
  { int result = frame##NEXT(); sink = result; return result; }
FRAME(8, 9) FRAME(7, 8) FRAME(6, 7) FRAME(5, 6) FRAME(4, 5)
FRAME(3, 4) FRAME(2, 3) FRAME(1, 2) FRAME(0, 1)

static void *
worker(void *unused)
{
  (void)unused;
  pthread_attr_t attr;
  void *p; size_t size;
  if (pthread_getattr_np(pthread_self(), &attr)
      || pthread_attr_getstack(&attr, &p, &size)) abort();
  pthread_attr_destroy(&attr);
  lo = (uintptr_t)p; hi = lo + size;
  expression_frame(frame0);
  return NULL;
}

int
main(int argc, char **argv)
{
  if (argc != 3) return 2;
  void *expression_library = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
  if (!expression_library) abort();
  expression_frame = dlsym(expression_library, "pd_expression_frame");
  if (!expression_frame) abort();
  const char *fault = getenv("PD_TEST_REMOTE_INIT_FAULT");
  if (fault) gsp_remote_test_failure = (unsigned)atoi(fault);
  int error = gsp_remote_init();
  if (error) { printf("init errno=%d reason=%s\n", error, gsp_remote_init_reason()); return 2; }
  uint64_t epoch = gsp_remote_images();
  if (pipe(pipefd)) abort();
  pthread_t thread;
  if (pthread_create(&thread, NULL, worker, NULL)) abort();
  while (!atomic_load(&ready)) usleep(1000);
  usleep(10000);
  const int map[17] = { REG_RAX, REG_RDX, REG_RCX, REG_RBX, REG_RSI, REG_RDI,
    REG_RBP, REG_RSP, REG_R8, REG_R9, REG_R10, REG_R11, REG_R12, REG_R13,
    REG_R14, REG_R15, REG_RIP };
  uint64_t regs[17], frames[64];
  for (int i = 0; i < 17; i++)
    regs[i] = i == 10 || i == 11 ? 0 : ctx.uc_mcontext.gregs[map[i]];
  unsigned count = gsp_remote_walk(regs, lo, hi, epoch, frames, 64), seen = 0;
  printf("epoch=%lu frames=%u\n", epoch, count);
  for (unsigned i = 0; i < count; i++)
    {
      Dl_info info = { 0 }; int frame;
      dladdr((void *)frames[i], &info);
      printf("%s\n", info.dli_sname ? info.dli_sname : "?");
      if (info.dli_sname && sscanf(info.dli_sname, "frame%d", &frame) == 1
          && frame >= 0 && frame < 10)
        seen |= 1u << frame;
    }
  int failures = seen != 1023;
  page_size = (size_t)sysconf(_SC_PAGESIZE);
  dl_iterate_phdr(main_header, NULL);
  if (!protect_page) abort();
  /* Exercise actual metadata reads even when prior CFI rules were cached. */
  gsp_remote_test_flush();
  gsp_remote_read_hook = fault_hook;
  unsigned fault_count = gsp_remote_walk(regs, lo, hi, epoch, frames, 64);
  gsp_remote_read_hook = NULL;
  if (protected && mprotect((void *)protect_page, page_size, PROT_READ)) abort();
  failures += !protected || fault_count != 0;
  printf("metadata_fault_contained=%d discarded=%d\n", protected, fault_count == 0);
  unsigned recovery = gsp_remote_walk(regs, lo, hi, epoch, frames, 64);
  failures += recovery != count;
  /* This walk uses cached rules, including a DW_CFA expression location.
     Unmap its page exactly when that cached expression is evaluated. */
  dl_iterate_phdr(expression_header, NULL);
  if (!expression_page) abort();
  void *saved_page = malloc(page_size);
  memcpy(saved_page, (void *)expression_page, page_size);
  protect_page = expression_page; protected = 0; unmap_expression = 1;
  unsigned find_before = gsp_remote_test_finds();
  gsp_remote_read_hook = fault_hook;
  unsigned stale_expression = gsp_remote_walk(regs, lo, hi, epoch, frames, 64);
  gsp_remote_read_hook = NULL;
  unsigned find_after = gsp_remote_test_finds();
  void *restored = mmap((void *)expression_page, page_size, PROT_READ | PROT_WRITE,
                        MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED_NOREPLACE, -1, 0);
  if (restored != (void *)expression_page) abort();
  memcpy(restored, saved_page, page_size); free(saved_page);
  if (mprotect(restored, page_size, PROT_READ)) abort();
  failures += !protected || stale_expression != 0 || find_after != find_before;
  printf("cached_expression_unmapped=%d discarded=%d metadata_lookups=%u\n",
         protected, stale_expression == 0, find_after - find_before);
  failures += gsp_remote_walk(regs, lo, hi, epoch, frames, 64) != count;
  void *loaded = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  if (!loaded) abort();
  unsigned stale = gsp_remote_walk(regs, lo, hi, epoch, frames, 64);
  uint64_t next = gsp_remote_images();
  failures += stale != 0 || next == epoch
    || gsp_remote_walk(regs, lo, hi, next, frames, 64) != count;
  dlclose(loaded);
  failures += gsp_remote_walk(regs, lo, hi, next, frames, 64) != 0;
  epoch = gsp_remote_images();
  failures += gsp_remote_walk(regs, lo, lo, epoch, frames, 64) != 0;
  uint64_t saved = regs[7]; regs[7] = 1;
  failures += gsp_remote_walk(regs, lo, hi, epoch, frames, 64) != 0;
  regs[7] = saved;
  if (write(pipefd[1], "x", 1) != 1) abort();
  pthread_join(thread, NULL);
  dlclose(expression_library);
  printf("ten_frames=%d metadata_recovery=%d loader_epoch_invalidation=%d failures=%d\n",
         seen == 1023, recovery == count, stale == 0, failures);
  return failures ? 1 : 0;
}
