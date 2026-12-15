/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Bounded ELF metadata reader used only by the Objective-C writer pass.
   No section contents or runtime selector table are read here. */
#ifndef GSP_OBJC_SELECTORS_H
#define GSP_OBJC_SELECTORS_H
#include <elf.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>

enum gsp_selector_table_status
{
  GSP_SELECTOR_UNAVAILABLE,
  GSP_SELECTOR_ABSENT,
  GSP_SELECTOR_FOUND
};

static bool
selector_file_read(int fd, void *buffer, size_t bytes, uint64_t offset,
                   uint64_t file_size)
{
  if (offset > file_size || bytes > file_size - offset
      || offset > INT64_MAX || bytes > INT64_MAX - offset)
    return false;
  size_t done = 0;
  while (done < bytes)
    {
      ssize_t n = pread(fd, (char *)buffer + done, bytes - done,
                        (off_t)(offset + done));
      if (n < 0 && errno == EINTR)
        continue;
      if (n <= 0)
        return false;
      done += (size_t)n;
    }
  return true;
}

/* Returns a virtual address, before the image's load bias is added.
   The caller also checks the resulting span against its loaded segments. */
static enum gsp_selector_table_status
selector_section(const char *path, uint64_t *address, uint64_t *length,
                 void *(*map_memory)(size_t), void (*unmap_memory)(void *, size_t))
{
  enum gsp_selector_table_status result = GSP_SELECTOR_UNAVAILABLE;
  Elf64_Shdr *sections = NULL;
  char *strings = NULL;
  size_t section_bytes = 0, string_bytes = 0;
  int fd = -1;
  struct stat st;
  Elf64_Ehdr h;
  if (strstr(path, "(deleted)") != NULL)
    return result;
  fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0 || fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0)
    goto out;
  uint64_t size = (uint64_t)st.st_size;
  if (!selector_file_read(fd, &h, sizeof(h), 0, size)
      || memcmp(h.e_ident, ELFMAG, SELFMAG) != 0
      || h.e_ident[EI_CLASS] != ELFCLASS64 || h.e_ident[EI_DATA] != ELFDATA2LSB
      || h.e_ident[EI_VERSION] != EV_CURRENT || h.e_version != EV_CURRENT
      || (h.e_type != ET_DYN && h.e_type != ET_EXEC)
      || h.e_ehsize != sizeof(h) || h.e_shentsize != sizeof(Elf64_Shdr)
      || h.e_shnum == 0 || h.e_shstrndx == SHN_UNDEF
      || h.e_shstrndx >= h.e_shnum)
    goto out;
  section_bytes = (size_t)h.e_shnum * sizeof(*sections);
  if (h.e_shoff > size || section_bytes > size - h.e_shoff)
    goto out;
  sections = map_memory(section_bytes);
  if (sections == NULL
      || !selector_file_read(fd, sections, section_bytes, h.e_shoff, size))
    goto out;
  const Elf64_Shdr *names = &sections[h.e_shstrndx];
  if (names->sh_type != SHT_STRTAB || names->sh_size == 0
      || names->sh_size > 1024 * 1024 || names->sh_offset > size
      || names->sh_size > size - names->sh_offset)
    goto out;
  string_bytes = (size_t)names->sh_size;
  strings = map_memory(string_bytes);
  if (strings == NULL
      || !selector_file_read(fd, strings, string_bytes, names->sh_offset, size))
    goto out;
  result = GSP_SELECTOR_ABSENT;
  for (unsigned i = 0; i < h.e_shnum; i++)
    {
      const Elf64_Shdr *s = &sections[i];
      if (s->sh_name >= string_bytes
          || memchr(strings + s->sh_name, 0, string_bytes - s->sh_name) == NULL)
        { result = GSP_SELECTOR_UNAVAILABLE; goto out; }
      if (strcmp(strings + s->sh_name, "__objc_selectors") != 0)
        continue;
      if (result == GSP_SELECTOR_FOUND || s->sh_type != SHT_PROGBITS
          || !(s->sh_flags & SHF_ALLOC) || s->sh_size == 0
          || s->sh_size % 16 != 0 || s->sh_addr > UINT64_MAX - s->sh_size
          || s->sh_offset > size || s->sh_size > size - s->sh_offset)
        { result = GSP_SELECTOR_UNAVAILABLE; goto out; }
      *address = s->sh_addr;
      *length = s->sh_size;
      result = GSP_SELECTOR_FOUND;
    }
out:
  if (strings) unmap_memory(strings, string_bytes);
  if (sections) unmap_memory(sections, section_bytes);
  if (fd >= 0) close(fd);
  return result;
}
#endif
