#define _GNU_SOURCE
#include "gsp_objc_selectors.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>

static void *map_test(size_t size)
{
  void *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  return p == MAP_FAILED ? NULL : p;
}
static void unmap_test(void *p, size_t size) { munmap(p, size); }

int main(void)
{
  char path[] = "/tmp/pd-selector-section-XXXXXX";
  int fd = mkstemp(path);
  assert(fd >= 0);
  uint64_t address = 0, length = 0;
  assert(selector_section(path, &address, &length, map_test, unmap_test) == GSP_SELECTOR_UNAVAILABLE);
  unsigned char bytes[1024] = { 0 };
  Elf64_Ehdr *h = (void *)bytes;
  memcpy(h->e_ident, ELFMAG, SELFMAG);
  h->e_ident[EI_CLASS] = ELFCLASS64;
  h->e_ident[EI_DATA] = ELFDATA2LSB;
  h->e_ident[EI_VERSION] = EV_CURRENT;
  h->e_version = EV_CURRENT; h->e_type = ET_DYN;
  h->e_ehsize = sizeof(*h); h->e_shentsize = sizeof(Elf64_Shdr);
  h->e_shoff = 128; h->e_shnum = 3; h->e_shstrndx = 1;
  Elf64_Shdr *sections = (void *)(bytes + 128);
  sections[1].sh_type = SHT_STRTAB; sections[1].sh_offset = 512; sections[1].sh_size = 18;
  memcpy(bytes + 512, "\0__objc_selectors\0", 18);
  sections[2].sh_name = 1; sections[2].sh_type = SHT_PROGBITS;
  sections[2].sh_flags = SHF_ALLOC; sections[2].sh_addr = 0x5000;
  sections[2].sh_offset = 768; sections[2].sh_size = 32;
  assert(pwrite(fd, bytes, sizeof(bytes), 0) == sizeof(bytes));
  assert(selector_section(path, &address, &length, map_test, unmap_test) == GSP_SELECTOR_FOUND);
  assert(address == 0x5000 && length == 32);
  h->e_shoff = UINT64_MAX - 16;
  assert(pwrite(fd, bytes, sizeof(bytes), 0) == sizeof(bytes));
  assert(selector_section(path, &address, &length, map_test, unmap_test) == GSP_SELECTOR_UNAVAILABLE);
  h->e_shoff = 128; sections[2].sh_name = 999;
  assert(pwrite(fd, bytes, sizeof(bytes), 0) == sizeof(bytes));
  assert(selector_section(path, &address, &length, map_test, unmap_test) == GSP_SELECTOR_UNAVAILABLE);
  sections[2].sh_name = 1; sections[2].sh_size = UINT64_MAX;
  assert(pwrite(fd, bytes, sizeof(bytes), 0) == sizeof(bytes));
  assert(selector_section(path, &address, &length, map_test, unmap_test) == GSP_SELECTOR_UNAVAILABLE);
  assert(ftruncate(fd, 16) == 0);
  assert(selector_section(path, &address, &length, map_test, unmap_test) == GSP_SELECTOR_UNAVAILABLE);
  close(fd); unlink(path);
  puts("PASS selector metadata: valid table, empty/truncated ELF, oversized offsets, invalid names and overflowing sections");
  return 0;
}
