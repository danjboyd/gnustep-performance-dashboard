/* SPDX-License-Identifier: LGPL-2.1-or-later */
#import "GSPSymbolicator.h"
#import "GSPTrace.h"
#import "GSPStackTable.h"
#import "GSPSourceResolver.h"
#import "GSPFileMap.h"

#include "GSPELF.h"
#include "Runtime/gsp_build_id.h"
#include <sys/stat.h>
#include <GSPerformance/gsp_format.h>
#if defined(_WIN32)
#  include <windows.h>
#else
#  include <dlfcn.h>
#  include <limits.h>
#  include <unistd.h>
#endif
#include <stdlib.h>
#include <stdatomic.h>
#include <string.h>

/* ------------------------------------------------------------------ */
/* ELF symbol tables                                                   */

typedef struct elf_sym
{
  uint64_t start;
  uint64_t size;
  uint32_t name;    /* offset into the names blob */
  uint32_t pad;
} elf_sym;

@interface GSPELFFile : NSObject
{
@public
  elf_sym *syms;
  NSUInteger count;
  NSMutableData *names;
  BOOL hasSymtab;
  NSData *buildID;
  NSString *debugLink;
  uint32_t debugLinkCRC;
  BOOL hasDebugLinkCRC;
  NSString *symbolPath;
  uint64_t *funcStarts;      /* from .eh_frame_hdr, sorted */
  NSUInteger funcCount;
  BOOL isPE;
  uint64_t imageBase;        /* PE: preferred load address */
}
- (BOOL) functionStart: (uint64_t)vaddr into: (uint64_t *)start;
+ (GSPELFFile *) fileAtPath: (NSString *)path;
+ (GSPELFFile *) fileAtPath: (NSString *)path expectedBuildID: (NSData *)expected;
- (const elf_sym *) symbolFor: (uint64_t)vaddr;
- (const elf_sym *) precedingExportedSymbol: (uint64_t)vaddr;
- (NSString *) nameOf: (const elf_sym *)s;
- (BOOL) hasSymbolNamed: (const char *)want;
@end

static int
compare_elf_syms(const void *a, const void *b)
{
  const elf_sym *x = a, *y = b;
  if (x->start != y->start)
    return x->start < y->start ? -1 : 1;
  /* prefer sized symbols at the same address */
  return (x->size < y->size) - (x->size > y->size);
}

@implementation GSPELFFile

- (void) dealloc
{
  free(syms);
  free(funcStarts);
}

static NSMutableDictionary *elfCache;

static int
cmp_u64(const void *a, const void *b)
{
  uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
  return (x > y) - (x < y);
}

/* .eh_frame_hdr's binary search table lists the start of every function
   with unwind info, stripped or not.  Only the common encoding
   (DW_EH_PE_datarel | DW_EH_PE_sdata4) is handled.  */
- (void) loadFunctionStarts: (const uint8_t *)b length: (NSUInteger)len
                   sections: (const Elf64_Shdr *)sh count: (int)shnum
                   shstrtab: (const Elf64_Shdr *)shstr
{
  for (int i = 0; i < shnum && shstr; i++)
    {
      if (shstr->sh_offset + sh[i].sh_name >= len
          || strcmp((const char *)b + shstr->sh_offset + sh[i].sh_name, ".eh_frame_hdr") != 0
          || sh[i].sh_offset + sh[i].sh_size > len || sh[i].sh_size < 12)
        continue;
      const uint8_t *h = b + sh[i].sh_offset;
      uint8_t version = h[0], ptrEnc = h[1], countEnc = h[2], tableEnc = h[3];
      if (version != 1 || countEnc != 0x03 || tableEnc != 0x3b)
        return;
      size_t pos = 4;
      if ((ptrEnc & 0x0f) == 0x0b || (ptrEnc & 0x0f) == 0x03)
        pos += 4;
      else if ((ptrEnc & 0x0f) == 0x0c || (ptrEnc & 0x0f) == 0x04)
        pos += 8;
      else
        return;
      if (pos + 4 > sh[i].sh_size)
        return;
      uint32_t fdeCount;
      memcpy(&fdeCount, h + pos, 4);
      pos += 4;
      if (pos + (size_t)fdeCount * 8 > sh[i].sh_size)
        return;
      funcStarts = malloc((fdeCount + 1) * sizeof(uint64_t));
      for (uint32_t k = 0; k < fdeCount; k++)
        {
          int32_t rel;
          memcpy(&rel, h + pos + (size_t)k * 8, 4);
          funcStarts[funcCount++] = (uint64_t)((int64_t)sh[i].sh_addr + rel);
        }
      qsort(funcStarts, funcCount, sizeof(uint64_t), cmp_u64);
      return;
    }
}

- (BOOL) functionStart: (uint64_t)vaddr into: (uint64_t *)start
{
  if (funcCount == 0 || vaddr < funcStarts[0])
    return NO;
  NSUInteger lo = 0, hi = funcCount;
  while (hi - lo > 1)
    {
      NSUInteger mid = (lo + hi) / 2;
      if (funcStarts[mid] <= vaddr)
        lo = mid;
      else
        hi = mid;
    }
  *start = funcStarts[lo];
  return YES;
}

static uint16_t rd16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }
static uint32_t rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }

- (void) addSymbol: (const char *)name length: (size_t)nlen start: (uint64_t)start
          capacity: (NSUInteger *)cap
{
  if (count == *cap)
    {
      *cap = *cap ? *cap * 2 : 1024;
      syms = realloc(syms, *cap * sizeof(elf_sym));
    }
  syms[count].start = start;
  syms[count].size = 0;
  syms[count].name = (uint32_t)[names length];
  syms[count].pad = 0;
  [names appendBytes: name length: nlen];
  [names appendBytes: "" length: 1];
  count++;
}

/* PE/COFF images (Windows): function names from the COFF symbol table
   (MinGW keeps it unless stripped) and the export table; function bounds
   from .pdata.  Addresses are RVAs, matching (address - module base).  */
- (BOOL) loadPE: (const uint8_t *)b length: (NSUInteger)len
{
  NSUInteger cap = 0;
  if (len < 0x40)
    return NO;
  uint32_t pe = rd32(b + 0x3c);
  if (pe + 24 > len || memcmp(b + pe, "PE\0\0", 4) != 0)
    return NO;
  const uint8_t *fh = b + pe + 4;
  uint16_t nsections = rd16(fh + 2);
  uint32_t symtab = rd32(fh + 8), nsyms = rd32(fh + 12);
  uint16_t optsize = rd16(fh + 16);
  const uint8_t *opt = fh + 20;
  if (opt + optsize > b + len || rd16(opt) != 0x20b)   /* PE32+ only */
    return NO;
  isPE = YES;
  imageBase = (uint64_t)rd32(opt + 24) | ((uint64_t)rd32(opt + 28) << 32);
  uint32_t ndirs = rd32(opt + 108);
  const uint8_t *dirs = opt + 112;
  const uint8_t *sec = opt + optsize;
  if (sec + nsections * 40 > b + len)
    return NO;
  names = [NSMutableData data];

  /* RVA -> file offset */
  uint32_t (^offset)(uint32_t) = ^uint32_t(uint32_t rva) {
    for (uint16_t i = 0; i < nsections; i++)
      {
        const uint8_t *s = sec + i * 40;
        uint32_t va = rd32(s + 12), vsize = rd32(s + 8), raw = rd32(s + 20), rsize = rd32(s + 16);
        if (rva >= va && rva < va + (vsize ? vsize : rsize))
          return raw + (rva - va);
      }
    return 0;
  };

  /* COFF symbol table */
  if (symtab && nsyms && symtab + (uint64_t)nsyms * 18 <= len)
    {
      const uint8_t *strtab = b + symtab + nsyms * 18;
      uint32_t strsize = (strtab + 4 <= b + len) ? rd32(strtab) : 0;
      for (uint32_t i = 0; i < nsyms; i++)
        {
          const uint8_t *e = b + symtab + i * 18;
          int16_t secnum = (int16_t)rd16(e + 12);
          uint16_t type = rd16(e + 14);
          uint8_t naux = e[17];
          if (secnum > 0 && secnum <= nsections && (type & 0x30) == 0x20)
            {
              const char *nm;
              size_t nl;
              char shortname[9];
              if (rd32(e) == 0)
                {
                  uint32_t o = rd32(e + 4);
                  if (o >= strsize || strtab + o >= b + len)
                    goto next;
                  nm = (const char *)strtab + o;
                  nl = strnlen(nm, (size_t)(b + len - (const uint8_t *)nm));
                }
              else
                {
                  memcpy(shortname, e, 8);
                  shortname[8] = 0;
                  nm = shortname;
                  nl = strlen(shortname);
                }
              uint32_t va = rd32(sec + (secnum - 1) * 40 + 12);
              [self addSymbol: nm length: nl start: va + rd32(e + 8) capacity: &cap];
            }
        next:
          i += naux;
        }
      if (count > 0)
        hasSymtab = YES;
    }

  /* exports */
  if (ndirs > 0)
    {
      uint32_t erva = rd32(dirs), esize = rd32(dirs + 4);
      uint32_t eoff = erva ? offset(erva) : 0;
      if (eoff && esize && eoff + 40 <= len)
        {
          uint32_t nnames = rd32(b + eoff + 24);
          uint32_t funcs = offset(rd32(b + eoff + 28));
          uint32_t namesp = offset(rd32(b + eoff + 32));
          uint32_t ords = offset(rd32(b + eoff + 36));
          for (uint32_t i = 0; funcs && namesp && ords && i < nnames; i++)
            {
              if (namesp + i * 4 + 4 > len || ords + i * 2 + 2 > len)
                break;
              uint32_t noff = offset(rd32(b + namesp + i * 4));
              uint16_t ord = rd16(b + ords + i * 2);
              if (noff == 0 || noff >= len || funcs + ord * 4 + 4 > len)
                continue;
              uint32_t frva = rd32(b + funcs + ord * 4);
              if (frva >= erva && frva < erva + esize)
                continue;   /* forwarder */
              const char *nm = (const char *)b + noff;
              [self addSymbol: nm length: strnlen(nm, len - noff) start: frva capacity: &cap];
            }
        }
    }

  /* .pdata: function starts */
  if (ndirs > 3)
    {
      uint32_t prva = rd32(dirs + 24), psize = rd32(dirs + 28);
      uint32_t poff = prva ? offset(prva) : 0;
      if (poff && psize && poff + psize <= len)
        {
          NSUInteger n = psize / 12;
          funcStarts = malloc((n + 1) * sizeof(uint64_t));
          for (NSUInteger i = 0; i < n; i++)
            funcStarts[funcCount++] = rd32(b + poff + i * 12);
          qsort(funcStarts, funcCount, sizeof(uint64_t), cmp_u64);
        }
    }
  if (count > 1)
    qsort(syms, count, sizeof(elf_sym), compare_elf_syms);
  return YES;
}

- (BOOL) loadData: (NSData *)data
{
  const uint8_t *b = [data bytes];
  NSUInteger len = [data length];
  if (len >= 2 && b[0] == 'M' && b[1] == 'Z')
    return [self loadPE: b length: len];
  const Elf64_Ehdr *eh = (const Elf64_Ehdr *)b;
  const Elf64_Shdr *sh;
  NSUInteger cap = 0;

  if (len < sizeof(Elf64_Ehdr) || memcmp(eh->e_ident, ELFMAG, SELFMAG) != 0
      || eh->e_ident[EI_CLASS] != ELFCLASS64 || eh->e_shoff == 0
      || eh->e_shoff + (uint64_t)eh->e_shnum * sizeof(Elf64_Shdr) > len)
    return NO;
  sh = (const Elf64_Shdr *)(b + eh->e_shoff);
  names = [NSMutableData data];

  /* build-id and debuglink */
  const Elf64_Shdr *shstr = eh->e_shstrndx < eh->e_shnum ? &sh[eh->e_shstrndx] : NULL;
  for (int i = 0; i < eh->e_shnum; i++)
    {
      if (sh[i].sh_offset > len || sh[i].sh_size > len - sh[i].sh_offset)
        continue;
      if (sh[i].sh_type == SHT_NOTE)
        {
          uint8_t identifier[GSP_IMAGE_BUILD_ID_MAX];
          size_t size = gsp_note_build_id(b + sh[i].sh_offset, (size_t)sh[i].sh_size,
            sh[i].sh_addralign == 8 ? 8 : 4, identifier, sizeof(identifier));
          if (size)
            buildID = [NSData dataWithBytes: identifier length: size];
        }
      if (shstr && sh[i].sh_type == SHT_PROGBITS
          && shstr->sh_offset <= len && shstr->sh_size <= len - shstr->sh_offset
          && sh[i].sh_name < shstr->sh_size)
        {
          const char *section = (const char *)b + shstr->sh_offset + sh[i].sh_name;
          size_t remaining = (size_t)(shstr->sh_size - sh[i].sh_name);
          if (memchr(section, 0, remaining) && strcmp(section, ".gnu_debuglink") == 0)
            {
              const char *link = (const char *)b + sh[i].sh_offset;
              const char *end = memchr(link, 0, (size_t)sh[i].sh_size);
              if (end)
                {
                  uint64_t crcOffset = ((uint64_t)(end - link) + 4) & ~UINT64_C(3);
                  if (crcOffset <= sh[i].sh_size && sh[i].sh_size - crcOffset >= 4)
                    {
                      debugLink = [[NSString alloc] initWithBytes: link length: end - link
                                                       encoding: NSUTF8StringEncoding];
                      memcpy(&debugLinkCRC, (const uint8_t *)link + crcOffset, 4);
                      hasDebugLinkCRC = debugLink != nil;
                    }
                }
            }
        }
    }

  for (int pass = 0; pass < 2; pass++)
    {
      uint32_t want = pass == 0 ? SHT_SYMTAB : SHT_DYNSYM;
      for (int i = 0; i < eh->e_shnum; i++)
        {
          if (sh[i].sh_type != want || sh[i].sh_link >= eh->e_shnum)
            continue;
          const Elf64_Shdr *strsh = &sh[sh[i].sh_link];
          if (sh[i].sh_offset + sh[i].sh_size > len
              || strsh->sh_offset + strsh->sh_size > len)
            continue;
          const Elf64_Sym *s = (const Elf64_Sym *)(b + sh[i].sh_offset);
          NSUInteger n = sh[i].sh_size / sizeof(Elf64_Sym);
          const char *strtab = (const char *)b + strsh->sh_offset;
          for (NSUInteger k = 0; k < n; k++)
            {
              int type = ELF64_ST_TYPE(s[k].st_info);
              if ((type != STT_FUNC && type != STT_GNU_IFUNC)
                  || s[k].st_shndx == SHN_UNDEF || s[k].st_value == 0
                  || s[k].st_name >= strsh->sh_size)
                continue;
              if (count == cap)
                {
                  cap = cap ? cap * 2 : 1024;
                  syms = realloc(syms, cap * sizeof(elf_sym));
                }
              const char *nm = strtab + s[k].st_name;
              syms[count].start = s[k].st_value;
              syms[count].size = s[k].st_size;
              syms[count].name = (uint32_t)[names length];
              syms[count].pad = 0;
              [names appendBytes: nm length: strlen(nm) + 1];
              count++;
            }
          if (want == SHT_SYMTAB && count > 0)
            hasSymtab = YES;
        }
      if (hasSymtab)
        break;   /* .symtab is a superset of .dynsym */
    }
  if (count > 1)
    qsort(syms, count, sizeof(elf_sym), compare_elf_syms);
  [self loadFunctionStarts: b length: len sections: sh count: eh->e_shnum shstrtab: shstr];
  return YES;
}

static NSString *
hex_string(NSData *d)
{
  NSMutableString *s = [NSMutableString string];
  const uint8_t *b = [d bytes];
  for (NSUInteger i = 0; i < [d length]; i++)
    [s appendFormat: @"%02x", b[i]];
  return s;
}

/* Only explicit local roots; no network lookup or basename-based identity. */
static NSArray *
debug_roots(void)
{
  const char *value = getenv("GSP_DEBUG_ROOTS");
  NSString *configured = value ? [NSString stringWithUTF8String: value] : @"";
  @synchronized ([GSPELFFile class])
    {
      static NSString *previous;
      static NSArray *cached;
      if (cached && [previous isEqual: configured])
        return cached;
      NSMutableArray *roots = [NSMutableArray arrayWithObject: @"/usr/lib/debug"];
#if defined(_WIN32)
      NSString *separator = @";";
#else
      NSString *separator = @":";
#endif
      for (NSString *root in [configured componentsSeparatedByString: separator])
        if ([root isAbsolutePath] && ![roots containsObject: root])
          [roots addObject: root];
      previous = [configured copy];
      cached = [roots copy];
      return cached;
    }
}

static uint32_t
debuglink_crc(NSData *data)
{
  uint32_t crc = UINT32_MAX;
  const uint8_t *bytes = data.bytes;
  for (NSUInteger i = 0; i < data.length; i++)
    {
      crc ^= bytes[i];
      for (unsigned bit = 0; bit < 8; bit++)
        crc = (crc >> 1) ^ ((crc & 1) ? UINT32_C(0xedb88320) : 0);
    }
  return ~crc;
}

/* Filesystem identity invalidates cached verification on replacement/change. */
static NSArray *
file_stamp(NSString *path)
{
#if defined(_WIN32)
  /* GNUstep native paths are UTF-16 here; the narrow CRT stat loses Unicode. */
  struct _stat64 st;
  if (_wstat64((const wchar_t *)path.fileSystemRepresentation, &st) != 0
      || !S_ISREG(st.st_mode))
#else
  struct stat st;
  if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode))
#endif
    return nil;
  /* Windows CRT times have second resolution, st_ino may be zero, and
     st_ctime is creation time. Its fallback stamp uses device/size/times;
     Linux/macOS retain inode and subsecond modification/change identity. */
  long modifiedNS = 0, changedNS = 0;
#if defined(__linux__)
  modifiedNS = st.st_mtim.tv_nsec; changedNS = st.st_ctim.tv_nsec;
#elif defined(__APPLE__)
  modifiedNS = st.st_mtimespec.tv_nsec; changedNS = st.st_ctimespec.tv_nsec;
#endif
  return @[ @(st.st_dev), @(st.st_ino), @(st.st_size), @(st.st_mtime),
            @(modifiedNS), @(st.st_ctime), @(changedNS) ];
}

- (void) loadDebugFileFor: (NSString *)path roots: (NSArray *)roots
{
  if ([buildID length] == 0 && !hasDebugLinkCRC)
    return;   /* A filename alone is insufficient; CRC restores no-ID debuglink. */
  NSMutableArray *candidates = [NSMutableArray array];
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *hex = hex_string(buildID);
  for (NSString *root in roots)
    {
      BOOL isDir = NO;
      if (![fm fileExistsAtPath: root isDirectory: &isDir])
        continue;
      if (!isDir)
        [candidates addObject: root];
      else if ([hex length] > 2)
        {
          NSString *relative = [NSString stringWithFormat: @"%@/%@",
            [hex substringToIndex: 2], [hex substringFromIndex: 2]];
          for (NSString *directory in @[ root, [root stringByAppendingPathComponent: @".build-id"] ])
            {
              NSString *file = [directory stringByAppendingPathComponent: relative];
              [candidates addObject: [file stringByAppendingString: @".debug"]];
              [candidates addObject: file];
            }
        }
    }
  if ([debugLink length] && [[debugLink lastPathComponent] isEqual: debugLink])
    {
      NSString *dir = [path stringByDeletingLastPathComponent];
      [candidates addObject: [dir stringByAppendingPathComponent: debugLink]];
      [candidates addObject: [[dir stringByAppendingPathComponent: @".debug"]
                               stringByAppendingPathComponent: debugLink]];
      [candidates addObject: [[@"/usr/lib/debug" stringByAppendingPathComponent: dir]
                               stringByAppendingPathComponent: debugLink]];
    }
  for (NSString *c in candidates)
    {
      if (![fm fileExistsAtPath: c] || [c isEqual: path])
        continue;
      GSPELFFile *dbg = [GSPELFFile new];
      /* Mapped, as the image itself is: libs-base reads a file of 2 GiB or
         more whole into memory (and raises on it with its 9750aec7, after
         base-1_32_0).  The parse copies what it keeps out of the map.  */
      NSData *data = GSPMapFile(c, NULL);
      if (data != nil && [dbg loadData: data] && !dbg->isPE
          && ([buildID length] ? [dbg->buildID isEqual: buildID]
                                : (hasDebugLinkCRC && debuglink_crc(data) == debugLinkCRC))
          && dbg->count > count)
        {
          free(syms);
          syms = dbg->syms;
          dbg->syms = NULL;
          count = dbg->count;
          names = dbg->names;
          hasSymtab = dbg->hasSymtab;
          if (!funcCount && dbg->funcCount)
            {
              funcStarts = dbg->funcStarts;
              funcCount = dbg->funcCount;
              dbg->funcStarts = NULL;
            }
          symbolPath = c;
          return;
        }
    }
}

+ (GSPELFFile *) fileAtPath: (NSString *)path
{
  return [self fileAtPath: path expectedBuildID: nil];
}

+ (GSPELFFile *) fileAtPath: (NSString *)path expectedBuildID: (NSData *)expected
{
  @synchronized (self)
    {
      if (elfCache == nil)
        elfCache = [NSMutableDictionary dictionary];
      NSArray *roots = debug_roots();
      NSArray *cacheKey = @[ path, roots, expected ?: [NSData data], file_stamp(path) ?: @[] ];
      id cached = [elfCache objectForKey: cacheKey];
      if (cached)
        return [cached isKindOfClass: [GSPELFFile class]] ? cached : nil;
      NSData *data = nil;
      BOOL isDir = NO;
      if ([path isAbsolutePath]
          && [[NSFileManager defaultManager] fileExistsAtPath: path isDirectory: &isDir]
          && !isDir)
        data = GSPMapFile(path, NULL);
      GSPELFFile *file = [GSPELFFile new];
      BOOL parsed = data && [file loadData: data];
      if ([expected length] && (!parsed || file->isPE || ![file->buildID isEqual: expected]))
        {
          /* Never retain functions/bounds from the wrong on-disk image.
             A matching explicitly supplied file may replace a missing image. */
          file = [GSPELFFile new];
          file->buildID = expected;
          [file loadDebugFileFor: path roots: roots];
          parsed = file->symbolPath != nil;
        }
      else if (parsed)
        {
          file->symbolPath = path;
          if (!file->hasSymtab)
            [file loadDebugFileFor: path roots: roots];
        }
      [elfCache setObject: parsed ? (id)file : (id)[NSNull null] forKey: cacheKey];
      return parsed ? file : nil;
    }
}

- (const elf_sym *) symbolFor: (uint64_t)vaddr
{
  NSUInteger lo = 0, hi = count;
  if (count == 0 || vaddr < syms[0].start)
    return NULL;
  while (hi - lo > 1)
    {
      NSUInteger mid = (lo + hi) / 2;
      if (syms[mid].start <= vaddr)
        lo = mid;
      else
        hi = mid;
    }
  /* walk back over zero-sized or non-covering symbols at the same start */
  const elf_sym *s = &syms[lo];
  if (s->size != 0 && vaddr >= s->start + s->size)
    {
      /* maybe an enclosing earlier symbol covers it */
      for (NSUInteger k = lo; k > 0 && lo - k < 8; k--)
        {
          const elf_sym *e = &syms[k - 1];
          if (e->size && vaddr < e->start + e->size)
            return e;
        }
      return NULL;
    }
  return s;
}

/* For an image with only .dynsym (no .symtab, no debug file): the nearest
   exported function starting at or before vaddr, within 256 KiB.  Only a
   locator for an unexported function; callers mark the name with "~". */
- (const elf_sym *) precedingExportedSymbol: (uint64_t)vaddr
{
  if (hasSymtab || isPE || count == 0 || vaddr < syms[0].start)
    return NULL;
  NSUInteger lo = 0, hi = count;
  while (hi - lo > 1)
    {
      NSUInteger mid = (lo + hi) / 2;
      if (syms[mid].start <= vaddr)
        lo = mid;
      else
        hi = mid;
    }
  return vaddr - syms[lo].start < 256 * 1024 ? &syms[lo] : NULL;
}

- (NSString *) nameOf: (const elf_sym *)s
{
  return [NSString stringWithUTF8String: (const char *)[names bytes] + s->name];
}

- (BOOL) hasSymbolNamed: (const char *)want
{
  const char *blob = [names bytes];
  NSUInteger size = [names length];
  for (NSUInteger i = 0; i < count; i++)
    if (syms[i].name < size && strcmp(blob + syms[i].name, want) == 0)
      return YES;
  return NO;
}

@end

/* ------------------------------------------------------------------ */

@implementation GSPSymbol

- (NSString *) imageName
{
  return [_imagePath lastPathComponent];
}

- (NSString *) displayName
{
  return _isInline ? [_name stringByAppendingString: @" [inline]"] : _name;
}

- (NSString *) key
{
  return [NSString stringWithFormat: @"%@\t%@%@%@", _name, _imagePath ?: @"",
    _isInline ? @"\tinline" : @"",
    _groupsBySourceLine && _sourceLocation ? [@"\t" stringByAppendingString: _sourceLocation] : @""];
}

@end

NSString * const GSPSymbolicatorSourceLocationsDidChangeNotification = @"GSPSymbolicatorSourceLocationsDidChange";
static atomic_bool asynchronousMainSourceLookup;
static void (^sourceUnavailableHandler)(NSString *);

/* A packaged table of one image's unexported functions (see
   packaging/linux/build-libc-symbols.py): rows sorted by offset.  */
@interface GSPPackagedSymbolTable : NSObject
{
@public
  uint64_t *starts, *sizes;
  NSUInteger count;
  NSArray *names;
  NSString *version;
}
@end

@implementation GSPPackagedSymbolTable
- (void) dealloc
{
  free(starts);
  free(sizes);
}

+ (GSPPackagedSymbolTable *) tableAtPath: (NSString *)path buildID: (NSString *)hex
{
  NSString *text = [NSString stringWithContentsOfFile: path encoding: NSUTF8StringEncoding error: NULL];
  if (text == nil)
    return nil;
  NSArray *lines = [text componentsSeparatedByString: @"\n"];
  GSPPackagedSymbolTable *table = [self new];
  table->starts = calloc([lines count] + 1, sizeof(uint64_t));
  table->sizes = calloc([lines count] + 1, sizeof(uint64_t));
  if (table->starts == NULL || table->sizes == NULL)
    return nil;
  NSMutableArray *names = [NSMutableArray array];
  BOOL identified = NO;
  for (NSString *line in lines)
    {
      if ([line hasPrefix: @"# "])
        {
          NSArray *field = [[line substringFromIndex: 2] componentsSeparatedByString: @" "];
          if ([field count] < 2)
            continue;
          if ([field[0] isEqual: @"build-id"])
            identified = [field[1] isEqual: hex];
          else if ([field[0] isEqual: @"glibc-source"])
            table->version = field[1];
          continue;
        }
      const char *row = [line UTF8String];
      char *end = NULL;
      if (*row == 0)
        continue;
      uint64_t start = strtoull(row, &end, 16);
      if (end == row || *end != ' ')
        return nil;
      row = end + 1;
      uint64_t size = strtoull(row, &end, 16);
      if (end == row || *end != ' ' || end[1] == 0
          || (table->count > 0 && start < table->starts[table->count - 1]))
        return nil;
      NSString *aliases = [NSString stringWithUTF8String: end + 1];
      table->starts[table->count] = start;
      table->sizes[table->count] = size;
      table->count++;
      [names addObject: [aliases componentsSeparatedByString: @"|"][0]];
    }
  if (!identified || table->count == 0)
    return nil;
  table->names = names;
  return table;
}

- (NSDictionary *) symbolAt: (uint64_t)offset
{
  if (count == 0 || offset < starts[0])
    return nil;
  NSUInteger lo = 0, hi = count;
  while (hi - lo > 1)
    {
      NSUInteger mid = (lo + hi) / 2;
      if (starts[mid] <= offset)
        lo = mid;
      else
        hi = mid;
    }
  /* A zero-size row names only its own start; when the last row at or
     below the offset is one, the sized row before it may still hold it.  */
  if (sizes[lo] == 0 && offset != starts[lo] && lo > 0)
    lo--;
  if (sizes[lo] ? offset - starts[lo] >= sizes[lo] : offset != starts[lo])
    return nil;
  return @{ @"name": names[lo], @"start": @(starts[lo]), @"version": version ?: @"" };
}
@end

static NSMutableDictionary *packagedTables;

@implementation GSPSymbolicator
{
  __weak GSPProcess *_process;
  NSMutableDictionary *_cache;     /* NSNumber -> GSPSymbol */
  NSMutableDictionary *_lines;
  NSMutableDictionary *_sourceSessions;
  NSMutableDictionary *_sourceImages; /* verified image/debug-file stamps */
  NSMutableSet *_sourcePending;
  /* Negative entries: key -> offsets that failed; keys already reported as
     unavailable. Keys carry the image and debug stamps, so a changed file
     starts fresh; reload clears both. */
  NSMutableDictionary *_sourceFailures;
  NSMutableSet *_sourceUnavailableReported;
  NSOperationQueue *_sourceQueue;
  NSUInteger _sourceGeneration;
  BOOL _sourceNotificationPending;
  uint64_t *_imps;
  NSUInteger _impCount;
  NSArray *_impNames;
  NSDictionary *_embedded;         /* NSString hex -> name */
  NSArray *_embeddedImages;        /* v2 snapshot image identities */
  NSMutableDictionary *_stackSymbols;   /* NSNumber stack -> NSArray or NSNull */
  NSMutableDictionary *_stackAddresses;
  NSMutableIndexSet *_cpuOnlyStacks;    /* stacks only CPU samples use */
  NSUInteger _cpuOnlyStacksSamples;     /* sample count they were built from */
  NSUInteger _methodCountSeen;
}

static char *(*cxa_demangle)(const char *, char *, size_t *, int *);

+ (void) initialize
{
#if defined(_WIN32)
  const char *runtimes[] = { "libc++.dll", "libstdc++-6.dll", NULL };
  for (int i = 0; runtimes[i] && cxa_demangle == NULL; i++)
    {
      HMODULE h = LoadLibraryA(runtimes[i]);
      if (h)
        cxa_demangle = (char *(*)(const char *, char *, size_t *, int *))
          GetProcAddress(h, "__cxa_demangle");
    }
#else
  cxa_demangle = dlsym(RTLD_DEFAULT, "__cxa_demangle");
  if (cxa_demangle == NULL)
    {
      void *h = dlopen("libstdc++.so.6", RTLD_NOW | RTLD_LOCAL);
      if (h)
        cxa_demangle = dlsym(h, "__cxa_demangle");
    }
#endif
}

+ (NSData *) buildIDForImageAtPath: (NSString *)path
{
  @synchronized (self)
    {
      static NSMutableDictionary *verified;
      NSArray *stamp = file_stamp(path);
      if (!stamp) return nil;
      if (!verified) verified = [NSMutableDictionary dictionary];
      NSDictionary *cached = verified[path];
      if ([cached[@"stamp"] isEqual: stamp])
        return cached[@"id"] == [NSNull null] ? nil : cached[@"id"];
      GSPELFFile *file = [GSPELFFile new];
      NSData *data = GSPMapFile(path, NULL);
      NSData *identifier = data && [file loadData: data] && !file->isPE ? file->buildID : nil;
      /* Do not cache a read raced by replacement or modification. */
      if (![stamp isEqual: file_stamp(path)]) return nil;
      if (verified.count >= 256) [verified removeAllObjects];
      verified[path] = @{ @"stamp": stamp, @"id": identifier ?: (id)[NSNull null] };
      return identifier;
    }
}

+ (NSString *) matchingDebugFileForImageAtPath: (NSString *)path
{
  GSPELFFile *file = [GSPELFFile fileAtPath: path];
  return file && ![file->symbolPath isEqual: path] ? file->symbolPath : nil;
}

- (instancetype) initWithProcess: (GSPProcess *)process
{
  if ((self = [super init]) != nil)
    {
      _process = process;
      _cache = [NSMutableDictionary dictionary];
      _lines = [NSMutableDictionary dictionary];
      _sourceSessions = [NSMutableDictionary dictionary];
      _sourceImages = [NSMutableDictionary dictionary];
      _sourcePending = [NSMutableSet set];
      _sourceFailures = [NSMutableDictionary dictionary];
      _sourceUnavailableReported = [NSMutableSet set];
      _sourceQueue = [NSOperationQueue new];
      _sourceQueue.maxConcurrentOperationCount = 2;
      /* A process without a stream (a synthetic one) has no embedded
         symbols; asking for a nil path makes libs-base 1.31 log
         "Open ((null)) attempt failed".  */
      NSString *dir = [process.streamPath stringByDeletingLastPathComponent];
      NSString *embedded = [dir stringByAppendingPathComponent:
        [NSString stringWithFormat: @"symbols-%d.plist", process.pid]];
      NSDictionary *saved = embedded
        ? [NSDictionary dictionaryWithContentsOfFile: embedded] : nil;
      if ([saved[@"FormatVersion"] isEqual: @2]
          && [saved[@"Symbols"] isKindOfClass: [NSDictionary class]]
          && [saved[@"Images"] isKindOfClass: [NSArray class]])
        { _embedded = saved[@"Symbols"]; _embeddedImages = saved[@"Images"]; }
      else
        _embedded = saved;
    }
  return self;
}

- (void) dealloc
{
  free(_imps);
}

- (void) invalidate
{
  NSDictionary *oldSessions;
  @synchronized (self)
    {
      [_lines removeAllObjects];
      _sourceGeneration++;
      [_sourcePending removeAllObjects];
      [_sourceFailures removeAllObjects];
      [_sourceUnavailableReported removeAllObjects];
      [_sourceImages removeAllObjects];
      /* Running operations retain their own managers. Never wait for their
         I/O while holding this map lock (or from GUI invalidation). */
      [_sourceQueue cancelAllOperations];
      oldSessions = _sourceSessions;
      _sourceSessions = [NSMutableDictionary dictionary];
      [_cache removeAllObjects];
      [_stackSymbols removeAllObjects];
      [_stackAddresses removeAllObjects];
      _cpuOnlyStacks = nil;
      free(_imps);
      _imps = NULL;
      _impCount = 0;
      _impNames = nil;
    }
  [_sourceQueue addOperationWithBlock: ^{ (void)oldSessions.count; }];
}

- (void) buildMethodIndex
{
  NSDictionary *methods = _process.methodNames;
  NSArray *keys = [[methods allKeys] sortedArrayUsingSelector: @selector(compare:)];
  NSMutableArray *names = [NSMutableArray arrayWithCapacity: [keys count]];

  free(_imps);
  _impCount = [keys count];
  _imps = malloc((_impCount + 1) * sizeof(uint64_t));
  for (NSUInteger i = 0; i < _impCount; i++)
    {
      NSNumber *k = [keys objectAtIndex: i];
      _imps[i] = [k unsignedLongLongValue];
      [names addObject: [methods objectForKey: k]];
    }
  _impNames = names;
  _methodCountSeen = [methods count];
}

- (GSPImage *) imageFor: (uint64_t)address
{
  NSArray *images = _process.images;
  NSUInteger lo = 0, hi = [images count];
  while (lo < hi)
    {
      NSUInteger mid = (lo + hi) / 2;
      GSPImage *im = [images objectAtIndex: mid];
      if (address < im.start)
        hi = mid;
      else if (address >= im.end)
        lo = mid + 1;
      else
        return im;
    }
  return nil;
}

+ (NSDictionary *) sourceFileAndLine: (NSString *)location mappings: (NSDictionary *)mappings
{
  NSRange colon = [location rangeOfString: @":" options: NSBackwardsSearch];
  if (!location.length || colon.location == NSNotFound) return nil;
  NSString *number = [location substringFromIndex: colon.location + 1];
  NSScanner *scanner = [NSScanner scannerWithString: number];
  long long line = 0;
  if (![scanner scanLongLong: &line] || !scanner.isAtEnd || line <= 0) return nil;
  NSString *recorded = [[location substringToIndex: colon.location]
    stringByReplacingOccurrencesOfString: @"\\" withString: @"/"];
  if (!recorded.length || [recorded isEqual: @"??"]) return nil;
  NSString *path = recorded;
  if ([recorded rangeOfString: @"/"].location == NSNotFound
      && [mappings[@"."] isKindOfClass: [NSString class]])
    path = [mappings[@"."] stringByAppendingPathComponent: recorded];
  NSUInteger best = 0;
  for (NSString *key in mappings)
    {
      NSString *prefix = [key stringByReplacingOccurrencesOfString: @"\\" withString: @"/"];
      if (![prefix hasSuffix: @"/"]) prefix = [prefix stringByAppendingString: @"/"];
      if ([recorded hasPrefix: prefix] && prefix.length > best
          && [mappings[key] isKindOfClass: [NSString class]])
        {
          best = prefix.length;
          path = [mappings[key] stringByAppendingPathComponent: [recorded substringFromIndex: best]];
        }
    }
  return @{ @"recordedPath": recorded, @"path": path, @"line": @(line) };
}

+ (NSString *) sourceLabelForLocation: (NSString *)location
{
  NSDictionary *parsed = [self sourceFileAndLine: location mappings: nil];
  if (parsed) return [NSString stringWithFormat: @"%@:%@", parsed[@"path"], parsed[@"line"]];
  NSRange colon = [location rangeOfString: @":" options: NSBackwardsSearch];
  if (location.length && colon.location != NSNotFound)
    {
      NSString *file = [[location substringToIndex: colon.location]
        stringByReplacingOccurrencesOfString: @"\\" withString: @"/"];
      NSString *line = [location substringFromIndex: colon.location + 1];
      if (file.length && ![file isEqual: @"??"] && ([line isEqual: @"0"] || [line isEqual: @"?"]))
        return [NSString stringWithFormat: @"[%@: no line number]", file];
    }
  return @"[source unavailable]";
}

+ (BOOL) isSystemLibraryPath: (NSString *)path
{
  static NSArray *prefixes;
  if (prefixes == nil)
    prefixes = [NSArray arrayWithObjects: @"/lib/", @"/lib64/", @"/usr/lib/",
                 @"/usr/lib64/", @"/usr/libexec/", @"/usr/GNUstep/",
                 @"/usr/local/lib/", @"/usr/local/GNUstep/", @"linux-vdso",
                 @"[vdso]", @"/clang64/", @"/mingw64/", nil];
  if ([path length] == 0)
    return NO;
  for (NSString *p in prefixes)
    if ([path hasPrefix: p])
      return YES;
  /* Windows: the system directory and MSYS2's runtime DLLs */
  NSString *lower = [path lowercaseString];
  if ([lower hasPrefix: @"c:/windows/"] || [lower rangeOfString: @"/clang64/bin/"].location != NSNotFound
      || [lower rangeOfString: @"/mingw64/bin/"].location != NSNotFound
      || [lower rangeOfString: @"/ucrt64/bin/"].location != NSNotFound)
    return YES;
  NSString *name = [path lastPathComponent];
  return [name hasPrefix: @"libgnustep-"] || [name hasPrefix: @"libobjc"]
    || [name hasPrefix: @"libgsperf"];
}

+ (NSString *) prettyObjCName: (NSString *)elfName
{
  /* gnustep-2 ABI: _i_Class_Category_sel_with_ / _c_Class__sel */
  BOOL instance = [elfName hasPrefix: @"_i_"];
  if (!instance && ![elfName hasPrefix: @"_c_"])
    return nil;
  NSString *rest = [elfName substringFromIndex: 3];
  NSRange r1 = [rest rangeOfString: @"_"];
  if (r1.location == NSNotFound || r1.location == 0)
    return nil;
  NSString *cls = [rest substringToIndex: r1.location];
  NSString *after = [rest substringFromIndex: NSMaxRange(r1)];
  NSRange r2 = [after rangeOfString: @"_"];
  if (r2.location == NSNotFound)
    return nil;
  NSString *cat = [after substringToIndex: r2.location];
  NSString *sel = [[after substringFromIndex: NSMaxRange(r2)]
                    stringByReplacingOccurrencesOfString: @"_" withString: @":"];
  if ([sel length] == 0)
    return nil;
  if ([cat length])
    cls = [NSString stringWithFormat: @"%@(%@)", cls, cat];
  return [NSString stringWithFormat: @"%c[%@ %@]", instance ? '-' : '+', cls, sel];
}

+ (NSString *) demangle: (NSString *)name
{
  if ([name hasPrefix: @"_Z"] && cxa_demangle != NULL)
    {
      int status = 0;
      char *out = cxa_demangle([name UTF8String], NULL, NULL, &status);
      if (out != NULL && status == 0)
        {
          NSString *s = [NSString stringWithUTF8String: out];
          free(out);
          return s;
        }
      free(out);
    }
  NSString *objc = [self prettyObjCName: name];
  return objc ? objc : name;
}

static NSDictionary *
image_identity(GSPImage *image)
{
  return @{ @"Path": image.path ?: @"", @"Base": @(image.base),
    @"Start": @(image.start), @"End": @(image.end),
    @"BuildID": image.buildID ?: [NSData data],
    @"Invalid": @(image.buildIDInvalid), @"Ambiguous": @(image.identityAmbiguous) };
}

/* Legacy embedded snapshots store display names, including reserved raw
 * address/image+offset labels, without a separate unknown-state flag. Match
 * that full format against this address/image, never a generic +0x suffix. */
static BOOL
embeddedFallback(NSString *name, uint64_t address, GSPImage *image)
{
  if ([name isEqual: [NSString stringWithFormat: @"0x%llx",
                      (unsigned long long)address]])
    return YES;
  /* "~export+0xN": located by the nearest export, still unresolved.  No
     demangled name starts with "~" (destructors read "A::~A()"). */
  NSRange plus = [name rangeOfString: @"+0x" options: NSBackwardsSearch];
  if ([name hasPrefix: @"~"] && plus.location != NSNotFound && plus.location > 1
      && NSMaxRange(plus) < [name length]
      && [[name substringFromIndex: NSMaxRange(plus)] rangeOfCharacterFromSet:
           [[NSCharacterSet characterSetWithCharactersInString: @"0123456789abcdefABCDEF"] invertedSet]].location
         == NSNotFound)
    return YES;
  if (image == nil || address < image.base)
    return NO;
  NSString *prefix = [image.name stringByAppendingString: @"+0x"];
  if (![name hasPrefix: prefix])
    return NO;
  NSString *tail = [name substringFromIndex: [prefix length]];
  if ([tail length] == 0 || [tail rangeOfCharacterFromSet:
      [[NSCharacterSet characterSetWithCharactersInString: @"0123456789abcdefABCDEF"] invertedSet]].location != NSNotFound)
    return NO;
  unsigned long long offset = 0;
  NSScanner *scan = [NSScanner scannerWithString: tail];
  return [scan scanHexLongLong: &offset] && [scan isAtEnd]
    && offset <= address - image.base
    && (offset == address - image.base ||
        (image.start >= image.base && offset >= image.start - image.base));
}


+ (NSArray *) packagedSymbolTableDirectoriesForExecutable: (NSString *)executable
                                              environment: (NSDictionary *)environment
{
  NSString *chosen = environment[@"GSP_LIBC_SYMBOLS"];
  if ([chosen length])
    return [chosen isAbsolutePath] ? @[chosen] : @[];
  NSMutableArray *directories = [NSMutableArray array];
  NSString *dir = [executable stringByDeletingLastPathComponent];
  if (![dir isAbsolutePath])
    return directories;
  for (int up = 0; up < 3 && [dir length] > 1; up++)
    {
      dir = [dir stringByDeletingLastPathComponent];
      /* The AppImage stages the table under usr/runtime/share (usr/share is
         the packager's): gstrace in usr/runtime/bin reaches it as
         <ancestor>/share, the app in usr/app as <ancestor>/runtime/share.  */
      for (NSString *sub in @[@"share/gsperformance/libc-symbols",
                              @"runtime/share/gsperformance/libc-symbols"])
        {
          NSString *candidate = [dir stringByAppendingPathComponent: sub];
          if (![directories containsObject: candidate])
            [directories addObject: candidate];
        }
    }
  return directories;
}

+ (NSDictionary *) packagedSymbolForBuildID: (NSData *)buildID offset: (uint64_t)offset
                                directories: (NSArray *)directories
{
  if ([buildID length] == 0 || [directories count] == 0)
    return nil;
  NSString *hex = hex_string(buildID);
  NSString *key = [[directories componentsJoinedByString: @"\n"] stringByAppendingFormat: @"\n%@", hex];
  id table;
  @synchronized (self)
    {
      if (packagedTables == nil)
        packagedTables = [NSMutableDictionary new];
      table = packagedTables[key];
      if (table == nil)
        {
          for (NSString *dir in directories)
            if ((table = [GSPPackagedSymbolTable tableAtPath:
                          [dir stringByAppendingPathComponent: [hex stringByAppendingString: @".tsv"]]
                                                      buildID: hex]) != nil)
              break;
          packagedTables[key] = table ?: [NSNull null];
        }
    }
  return [table isKindOfClass: [GSPPackagedSymbolTable class]] ? [table symbolAt: offset] : nil;
}

+ (NSArray *) packagedSymbolTableDirectories
{
  static NSArray *directories;
  static NSString *chosen;
  static BOOL looked;
  const char *value = getenv("GSP_LIBC_SYMBOLS");
  NSString *current = value ? [NSString stringWithUTF8String: value] : nil;
  @synchronized (self)
    {
      if (!looked || !(current == chosen || [current isEqual: chosen]))
        {
          looked = YES;
          chosen = current;
          NSString *executable = nil;
#if !defined(_WIN32)
          char buffer[PATH_MAX];
          ssize_t length = readlink("/proc/self/exe", buffer, sizeof buffer - 1);
          if (length > 0)
            executable = [[NSFileManager defaultManager]
                           stringWithFileSystemRepresentation: buffer length: (NSUInteger)length];
#endif
          directories = [self packagedSymbolTableDirectoriesForExecutable: executable
                                  environment: current ? @{ @"GSP_LIBC_SYMBOLS": current } : @{}];
        }
      return directories;
    }
}

/* Name `sym` from the packaged table of its image, if it has one with a row
   holding the address.  */
static BOOL
packagedName(GSPSymbol *sym, GSPImage *image, uint64_t address)
{
  if (image == nil || address < image.base || image.buildIDInvalid || image.identityAmbiguous)
    return NO;
  NSDictionary *row = [GSPSymbolicator packagedSymbolForBuildID: image.buildID offset: address - image.base
                                                   directories: [GSPSymbolicator packagedSymbolTableDirectories]];
  if (row == nil)
    return NO;
  sym.name = row[@"name"];
  sym.start = [row[@"start"] unsignedLongLongValue] + image.base;
  sym.tableVersion = [row[@"version"] length] ? row[@"version"] : @"unknown";
  sym.isUnknown = NO;
  return YES;
}

- (GSPSymbol *) symbolForAddress: (uint64_t)address
{
  NSNumber *key = [NSNumber numberWithUnsignedLongLong: address];
  GSPSymbol *sym = [_cache objectForKey: key];
  if (sym != nil)
    return sym;

  sym = [GSPSymbol new];
  sym.address = address;
  GSPImage *image = [self imageFor: address];
  sym.imagePath = image.path;
  sym.isSystem = image ? [GSPSymbolicator isSystemLibraryPath: image.path] : NO;

  NSString *name = nil;
  uint64_t start = 0;

  BOOL unsafeImage = image.buildIDInvalid || image.identityAmbiguous;
  if (_embedded != nil && !unsafeImage
      && (image == nil || (_embeddedImages ? [_embeddedImages containsObject: image_identity(image)]
          : ![image.buildID length])))
    {
      id saved = [_embedded objectForKey: [NSString stringWithFormat: @"%llx",
                                          (unsigned long long)address]];
      if ([saved isKindOfClass: [NSString class]])
        {
          name = saved;
          sym.isUnknown = embeddedFallback(name, address, image);
          if (sym.isUnknown && packagedName(sym, image, address))
            {
              name = sym.name;
              start = sym.start;
            }
        }
    }

  if (name == nil && !unsafeImage)
    {
      const elf_sym *es = NULL;
      GSPELFFile *elf = nil;
      uint64_t fstart = 0;
      BOOL haveFunc = NO;
      if (image != nil)
        {
          elf = [GSPELFFile fileAtPath: image.path expectedBuildID: image.buildID];
          es = [elf symbolFor: address - image.base];
          if (es)
            start = es->start + image.base;
          haveFunc = [elf functionStart: address - image.base into: &fstart];
        }
      if (_impNames == nil || [_process.methodNames count] != _methodCountSeen)
        [self buildMethodIndex];
      NSUInteger impIndex = NSNotFound;
      if (_impCount > 0 && address >= _imps[0])
        {
          NSUInteger lo = 0, hi = _impCount;
          while (hi - lo > 1)
            {
              NSUInteger mid = (lo + hi) / 2;
              if (_imps[mid] <= address)
                lo = mid;
              else
                hi = mid;
            }
          impIndex = lo;
        }
      if (haveFunc)
        {
          /* Exact function boundaries: a method or symbol name applies
             only if it starts this function.  */
          uint64_t fabs_ = fstart + image.base;
          if (impIndex != NSNotFound && _imps[impIndex] == fabs_)
            {
              name = [_impNames objectAtIndex: impIndex];
              start = fabs_;
            }
          /* A sized symbol that covers the address names it even when an
             unwind entry starts inside that symbol: hand-written assembly
             can give one function several FDEs (glibc's clone has one for
             the child's entry, the bottom frame of every thread it starts).  */
          else if (es != NULL && (es->start + image.base == fabs_
                                  || (es->size && address - image.base >= es->start
                                      && address - image.base < es->start + es->size)))
            name = [GSPSymbolicator demangle: [elf nameOf: es]];
          else if (es != NULL && es->size == 0 && es->start + image.base >= fabs_)
            name = [GSPSymbolicator demangle: [elf nameOf: es]];
          else if (packagedName(sym, image, address))
            {
              name = sym.name;
              start = sym.start;
            }
          else
            {
              const elf_sym *nearest = [elf precedingExportedSymbol: fstart];
              name = nearest
                ? [NSString stringWithFormat: @"~%@+0x%llx", [GSPSymbolicator demangle: [elf nameOf: nearest]],
                     (unsigned long long)(fstart - nearest->start)]
                : [NSString stringWithFormat: @"%@+0x%llx", image.name, (unsigned long long)fstart];
              start = fabs_;
              sym.isUnknown = YES;   /* "~": located by the nearest export, not named */
            }
        }
      else
        {
          if (impIndex != NSNotFound)
            {
              uint64_t imp = _imps[impIndex];
              BOOL sameImage = image == nil || (imp >= image.start && imp < image.end);
              if (sameImage && address - imp < (1u << 20)
                  && (es == NULL || imp >= start))
                {
                  name = [_impNames objectAtIndex: impIndex];
                  start = imp;
                }
            }
          if (name == nil && es != NULL)
            name = [GSPSymbolicator demangle: [elf nameOf: es]];
          if (name == nil && packagedName(sym, image, address))
            {
              name = sym.name;
              start = sym.start;
            }
          const elf_sym *nearest = name == nil && image != nil ? [elf precedingExportedSymbol: address - image.base] : NULL;
          if (nearest)
            {
              name = [NSString stringWithFormat: @"~%@+0x%llx", [GSPSymbolicator demangle: [elf nameOf: nearest]],
                (unsigned long long)(address - image.base - nearest->start)];
              sym.isUnknown = YES;
            }
        }
    }

  if (name == nil)
    {
      sym.isUnknown = YES;
      if (image != nil)
        name = [NSString stringWithFormat: @"%@+0x%llx", image.name,
                         (unsigned long long)(address - image.base)];
      else
        name = [NSString stringWithFormat: @"0x%llx", (unsigned long long)address];
    }
  sym.name = name;
  sym.start = start;
  if ([name hasSuffix: @" [kernel]"])
    {
      sym.isSystem = YES;
      sym.imagePath = @"[kernel]";
    }
  [_cache setObject: sym forKey: key];
  return sym;
}

static BOOL
is_agent(GSPSymbol *s)
{
  return [[s imageName] hasPrefix: @"libgsperf-agent"];
}

/* Whether the agent image holding `address` writes the gsp_real_call
   marker (v0.1.19 and later).  The file must still be the recorded build
   (same build ID); otherwise the answer is no.  Cached per path and build.  */
- (BOOL) agentMarksRealCalls: (uint64_t)address
{
  static NSMutableDictionary *marks;
  GSPImage *image = [self imageFor: address];
  if (image.path == nil)
    return NO;
  NSString *path = image.path;
  NSString *cacheKey = [NSString stringWithFormat: @"%@\n%@", path, image.buildID ?: [NSData data]];
  NSNumber *known;
  @synchronized ([GSPELFFile class])
    {
      if (marks == nil)
        marks = [NSMutableDictionary new];
      known = [marks objectForKey: cacheKey];
    }
  if (known == nil)
    {
      GSPELFFile *elf = [GSPELFFile fileAtPath: path expectedBuildID: image.buildID];
      known = [NSNumber numberWithBool: elf != nil && [elf hasSymbolNamed: "gsp_real_call"]];
      @synchronized ([GSPELFFile class])
        {
          [marks setObject: known forKey: cacheKey];
        }
    }
  return [known boolValue];
}

/* Whether only CPU samples use `stack`.  A blocked or wall sample is
   captured inside the wait interposer itself, without a marker, and keeps
   the earlier rule (charged to the caller), so the v0.1.19 overhead rule
   applies only to stacks that no other sample shares.  Rebuilt when the
   sample count changes.  */
- (BOOL) stackIsCPUOnly: (uint32_t)stack
{
  GSPProcess *process = _process;
  NSUInteger count = process.sampleCount;
  if (_cpuOnlyStacks == nil || _cpuOnlyStacksSamples != count)
    {
      const GSPSample *samples = process.samples;
      NSMutableIndexSet *cpu = [NSMutableIndexSet indexSet];
      NSMutableIndexSet *other = [NSMutableIndexSet indexSet];
      for (NSUInteger i = 0; i < count; i++)
        [gsp_sample_is_cpu(samples[i].kind) ? cpu : other addIndex: samples[i].stack];
      [cpu removeIndexes: other];
      _cpuOnlyStacks = cpu;
      _cpuOnlyStacksSamples = count;
    }
  return [_cpuOnlyStacks containsIndex: stack];
}

- (void) computeStack: (uint32_t)stack
{
  NSNumber *key = [NSNumber numberWithUnsignedInt: stack];
  NSUInteger n;
  const uint64_t *f = [_process.stacks framesForStack: stack count: &n];
  NSMutableArray *syms = [NSMutableArray arrayWithCapacity: n];
  NSMutableArray *addrs = [NSMutableArray arrayWithCapacity: n];
  NSUInteger i = 0;
  BOOL sawAgent = NO;
  uint32_t attribution = [_process.stacks attributionForStack: stack];

  if (_stackSymbols == nil)
    {
      _stackSymbols = [NSMutableDictionary dictionary];
      _stackAddresses = [NSMutableDictionary dictionary];
    }
  if (attribution == GSP_FRAMES_RECORDING_OVERHEAD)
    {
      [_stackSymbols setObject: [NSNull null] forKey: key];
      [_stackAddresses setObject: [NSNull null] forKey: key];
      return;
    }
  /* Leading run: a sample taken while the agent was working starts with a
     few libunwind/libc frames and then the agent itself.  Agent frames any
     deeper are interposers (objc_alloc_init...) inside real call paths.
     From v0.1.19 (docs/trace-format.md):
     - a run whose leaf-most frame is the gsp_real_call marker is a sample
       inside an interposer's real call (libc's malloc or read, the ObjC
       runtime...): the frames above the run are kept and the sample is
       charged to the interposer's caller, as when no agent was there;
     - any other run in a CPU sample is the agent's own work: recording
       overhead.  */
  NSUInteger first = NSNotFound, lead = 0;
  BOOL keepLeaf = NO;
  for (NSUInteger k = 0; k < n && k < 6; k++)
    if (is_agent([self symbolForFrame: f[k] index: k]))
      {
        first = k;
        lead = k + 1;
        sawAgent = YES;
        while (lead < n && is_agent([self symbolForFrame: f[lead] index: lead]))
          lead++;
        break;
      }
  /* Legacy streams need the agent's symbol names; when its file cannot be read
     (another machine, a cleared runtime directory) or it predates the
     markers, the earlier rule stays: the run is dropped and the sample is
     charged to the caller.  That never hides a real call as overhead.  The
     same holds for stacks that are not CPU samples' alone (blocked waits,
     event stacks).  */
  GSPSymbol *leafAgent = sawAgent ? [self symbolForFrame: f[first] index: first] : nil;
  if (sawAgent && [self stackIsCPUOnly: stack]
      && (attribution == GSP_FRAMES_REAL_CALL
          || (!_process.sampleAttributionRecorded && [self agentMarksRealCalls: f[first]])))
    {
      if (attribution == GSP_FRAMES_REAL_CALL || [leafAgent.name isEqualToString: @"gsp_real_call"])
        keepLeaf = YES;
      else if (!_process.sampleAttributionRecorded)
        {
          /* That agent never leaves a real call unmarked, so a run of
             interposer frames alone is its bookkeeping, inlined into the
             interposer: overhead, like the rest of its work.  */
          [_stackSymbols setObject: [NSNull null] forKey: key];
          [_stackAddresses setObject: [NSNull null] forKey: key];
          return;
        }
    }
  for (i = 0; keepLeaf && i < first; i++)
    {
      [syms addObject: [self symbolForFrame: f[i] index: i]];
      [addrs addObject: [NSNumber numberWithUnsignedLongLong: i > 0 && f[i] > 0 ? f[i] - 1 : f[i]]];
    }
  for (i = sawAgent ? lead : 0; i < n; i++)
    {
      GSPSymbol *s = [self symbolForFrame: f[i] index: i];
      if (is_agent(s))
        continue;   /* interposer trampoline */
      [syms addObject: s];
      /* return addresses point after the call; report the call itself */
      [addrs addObject: [NSNumber numberWithUnsignedLongLong: i > 0 && f[i] > 0 ? f[i] - 1 : f[i]]];
    }
  if (sawAgent && [syms count] == 0)
    {
      [_stackSymbols setObject: [NSNull null] forKey: key];
      [_stackAddresses setObject: [NSNull null] forKey: key];
      return;
    }
  [_stackSymbols setObject: syms forKey: key];
  [_stackAddresses setObject: addrs forKey: key];
}

- (NSArray *) symbolsForStack: (uint32_t)stack
{
  NSNumber *key = [NSNumber numberWithUnsignedInt: stack];
  id v = [_stackSymbols objectForKey: key];
  if (v == nil)
    {
      [self computeStack: stack];
      v = [_stackSymbols objectForKey: key];
    }
  return v == [NSNull null] ? nil : v;
}

- (NSArray *) expandedSymbolsForStack: (uint32_t)stack
{
  NSArray *physical = [self symbolsForStack: stack];
  if (!physical) return nil;
  NSMutableArray *expanded = [NSMutableArray array];
  for (GSPSymbol *symbol in physical)
    {
      NSArray *chain = [self sourceFramesForFrame: symbol.address index: 0];
      if (chain.count <= 1)
        { [expanded addObject: symbol]; continue; }
      BOOL valid = YES;
      for (NSDictionary *frame in chain)
        if (![frame[@"function"] length] || [frame[@"function"] isEqual: @"??"])
          { valid = NO; break; }
      if (!valid) { [expanded addObject: symbol]; continue; }
      for (NSUInteger i = 0; i < chain.count; i++)
        {
          GSPSymbol *frame = [GSPSymbol new];
          frame.isInline = i + 1 < chain.count;
          frame.name = frame.isInline ? chain[i][@"function"] : symbol.name;
          frame.imagePath = symbol.imagePath;
          frame.isSystem = symbol.isSystem;
          frame.isUnknown = frame.isInline ? NO : symbol.isUnknown;
          frame.address = symbol.address;
          frame.start = symbol.start;
          /* Each frame of the chain carries its own location or the reason
             it has none; leaving it nil would let callers fall back to the
             innermost frame's line, which belongs to a different function.  */
          frame.sourceLocation = [GSPSymbolicator sourceLabelForLocation: chain[i][@"location"]];
          [expanded addObject: frame];
        }
    }
  return expanded;
}

- (NSArray *) addressesForStack: (uint32_t)stack
{
  NSNumber *key = [NSNumber numberWithUnsignedInt: stack];
  id v = [_stackAddresses objectForKey: key];
  if (v == nil)
    {
      [self computeStack: stack];
      v = [_stackAddresses objectForKey: key];
    }
  return v == [NSNull null] ? nil : v;
}

- (GSPSymbol *) symbolForFrame: (uint64_t)address index: (NSUInteger)index
{
  if (index > 0 && address > 0)
    address -= 1;
  return [self symbolForAddress: address];
}

/* On Linux the packaged llvm-addr2line, else the host's, else binutils
   addr2line; GSP_ADDR2LINE (an absolute path) chooses one.  On Windows
   llvm-addr2line (MSYS2's clang ships it) or binutils' addr2line from PATH.  */
+ (NSString *) executableSearchPathInEnvironment: (NSDictionary *)environment
{
  NSString *path = environment[@"PATH"];
  if (path) return path;
#if defined(_WIN32)
  for (NSString *key in environment)
    if ([key caseInsensitiveCompare: @"PATH"] == NSOrderedSame)
      return environment[key];
#endif
  return nil;
}

/* A relocatable package (the AppImage) ships llvm-addr2line in runtime/bin:
   next to gstrace, and three directories above the app's executable
   (app/PerformanceDashboard.app/PerformanceDashboard).  Found from the
   program's own path, so nothing is exported into the environment that
   profiled targets inherit.  */
+ (NSArray *) bundledAddr2lineCandidatesForExecutable: (NSString *)executable
{
  NSMutableArray *candidates = [NSMutableArray array];
  NSString *dir = [executable stringByDeletingLastPathComponent];
  if (![dir isAbsolutePath])
    return candidates;
  [candidates addObject: [dir stringByAppendingPathComponent: @"llvm-addr2line"]];
  for (int up = 0; up < 3 && [dir length] > 1; up++)
    {
      dir = [dir stringByDeletingLastPathComponent];
      [candidates addObject: [dir stringByAppendingPathComponent: @"runtime/bin/llvm-addr2line"]];
    }
  return candidates;
}

+ (NSString *) addr2linePathForExecutable: (NSString *)executable
                              environment: (NSDictionary *)environment
{
  NSFileManager *fm = [NSFileManager defaultManager];
#if defined(_WIN32)
  NSArray *dirs = [[self executableSearchPathInEnvironment: environment]
                    componentsSeparatedByString: @";"];
  for (NSString *name in [NSArray arrayWithObjects: @"llvm-addr2line.exe",
                           @"addr2line.exe", nil])
    for (NSString *dir in dirs)
      {
        NSString *c = [dir stringByAppendingPathComponent: name];
        if ([fm isExecutableFileAtPath: c])
          return c;
      }
  return nil;
#else
  /* GSP_ADDR2LINE (an absolute path) overrides everything. */
  NSString *chosen = environment[@"GSP_ADDR2LINE"];
  if ([chosen isAbsolutePath])
    return [fm isExecutableFileAtPath: chosen] ? chosen : nil;
  /* Then the packaged tool, then the host's.  llvm-addr2line first:
     binutils addr2line (2.44 and earlier) drops an inlined subroutine
     whose ranges are a DWARF 5 range list (clang's default) and gives its
     line to the caller, so a header inline takes its caller's name.  */
  NSMutableArray *candidates = [NSMutableArray arrayWithArray:
    [self bundledAddr2lineCandidatesForExecutable: executable]];
  [candidates addObject: @"/usr/bin/llvm-addr2line"];
  /* Versioned installs, newest first: [version, path] pairs. */
  NSMutableArray *versioned = [NSMutableArray array];
  for (NSString *name in [fm contentsOfDirectoryAtPath: @"/usr/bin" error: NULL])
    if ([name hasPrefix: @"llvm-addr2line-"])
      [versioned addObject: @[[name substringFromIndex: 15],
        [@"/usr/bin" stringByAppendingPathComponent: name]]];
  for (NSString *name in [fm contentsOfDirectoryAtPath: @"/usr/lib" error: NULL])
    if ([name hasPrefix: @"llvm-"])
      [versioned addObject: @[[name substringFromIndex: 5],
        [NSString stringWithFormat: @"/usr/lib/%@/bin/llvm-addr2line", name]]];
  [versioned sortUsingComparator: ^NSComparisonResult(NSArray *a, NSArray *b) {
    return [b[0] compare: a[0] options: NSNumericSearch];
  }];
  for (NSArray *pair in versioned)
    [candidates addObject: pair[1]];
  [candidates addObject: @"/usr/bin/addr2line"];
  for (NSString *c in candidates)
    if ([fm isExecutableFileAtPath: c])
      return c;
  return nil;
#endif
}

+ (NSString *) addr2linePath
{
  static NSString *path;
  static BOOL looked;
  @synchronized (self)
    {
      if (!looked)
        {
          looked = YES;
          NSString *executable = nil;
#if !defined(_WIN32)
          char buffer[PATH_MAX];
          ssize_t length = readlink("/proc/self/exe", buffer, sizeof buffer - 1);
          if (length > 0)
            executable = [[NSFileManager defaultManager]
                           stringWithFileSystemRepresentation: buffer length: (NSUInteger)length];
#endif
          path = [self addr2linePathForExecutable: executable
                                      environment: [[NSProcessInfo processInfo] environment]];
        }
    }
  return path;
}

+ (void) setResolvesSourcesAsynchronouslyOnMainThread: (BOOL)enabled
{
  atomic_store(&asynchronousMainSourceLookup, enabled);
}

+ (void) setSourceUnavailableHandler: (void (^)(NSString *))handler
{
  @synchronized (self) { sourceUnavailableHandler = [handler copy]; }
}

/* Caller holds the map lock. Known failures never start a process. */
- (BOOL) sourceKnownUnavailable: (NSArray *)key offset: (NSNumber *)offset
{
  GSPImageSourceResolver *session = _sourceSessions[key];
  return (session && session.unavailable) || [_sourceFailures[key] containsObject: offset];
}

- (void) scheduleSourceNotification
{
  if (_sourceNotificationPending) return;
  _sourceNotificationPending = YES;
  [self performSelector: @selector(announceSourceLocations) withObject: nil afterDelay: 0.05];
}

- (void) announceSourceLocations
{
  _sourceNotificationPending = NO;
  [[NSNotificationCenter defaultCenter] postNotificationName:
    GSPSymbolicatorSourceLocationsDidChangeNotification object: self];
}

/* This helper never reads the live process. File verification, ELF parsing,
   process startup and protocol I/O all run outside the symbolicator map lock. */
- (NSArray *) resolveSourceImage: (GSPImage *)image address: (uint64_t)address generation: (NSUInteger)generation
{
  id identity = image_identity(image);
  NSString *tool = [[self class] addr2linePath];
  if (!tool || image.buildIDInvalid || image.identityAmbiguous) return nil;
  NSDictionary *known;
  @synchronized (self)
    {
      if (generation != _sourceGeneration) return nil;
      known = _sourceImages[identity];
    }
  NSArray *imageStamp = file_stamp(image.path);
  NSArray *debugStamp = known ? file_stamp(known[@"path"]) : nil;
  if (!known || ![known[@"imageStamp"] isEqual: imageStamp]
      || ![known[@"debugStamp"] isEqual: debugStamp])
    {
      GSPELFFile *file = [GSPELFFile fileAtPath: image.path expectedBuildID: image.buildID];
      if (!file || !imageStamp) return nil;
      debugStamp = file_stamp(file->symbolPath);
      if (!debugStamp || (!file->isPE && file->buildID.length
          && ![[[self class] buildIDForImageAtPath: file->symbolPath] isEqual: file->buildID])) return nil;
      if (![imageStamp isEqual: file_stamp(image.path)]
          || ![debugStamp isEqual: file_stamp(file->symbolPath)]) return nil;
      known = @{ @"path": file->symbolPath, @"imageStamp": imageStamp,
        @"debugStamp": debugStamp, @"preferredBase": @(file->isPE ? file->imageBase : 0) };
    }
  NSArray *key = @[identity, known[@"path"], known[@"imageStamp"], known[@"debugStamp"]];
  NSNumber *offset = @(address - image.base + [known[@"preferredBase"] unsignedLongLongValue]);
  GSPImageSourceResolver *session;
  @synchronized (self)
    {
      if (generation != _sourceGeneration) return nil;
      _sourceImages[identity] = known;
      NSMutableDictionary *cache = _lines[key];
      if (cache[offset]) return cache[offset];
      if ([self sourceKnownUnavailable: key offset: offset]) return nil;
      if (!cache) { cache = [NSMutableDictionary dictionary]; _lines[key] = cache; }
      session = _sourceSessions[key];
      if (!session)
        {
          session = [[GSPImageSourceResolver alloc] initWithTool: tool image: known[@"path"]];
          _sourceSessions[key] = session;
        }
    }
  NSArray *frames = [session framesAtOffset: offset.unsignedLongLongValue];
  BOOL fresh = [known[@"imageStamp"] isEqual: file_stamp(image.path)]
    && [known[@"debugStamp"] isEqual: file_stamp(known[@"path"])];
  BOOL report = NO;
  @synchronized (self)
    {
      if (generation != _sourceGeneration || !fresh) return nil;
      if (frames) _lines[key][offset] = frames;
      else
        {
          /* A timeout or failed answer is not retried for this address; an
             unknown ("??") answer is a valid frame array cached above. */
          NSMutableSet *failed = _sourceFailures[key];
          if (!failed) { failed = [NSMutableSet set]; _sourceFailures[key] = failed; }
          [failed addObject: offset];
          if (session.unavailable && ![_sourceUnavailableReported containsObject: key])
            {
              [_sourceUnavailableReported addObject: key];
              report = YES;
            }
        }
    }
  if (report)
    {
      void (^handler)(NSString *);
      @synchronized ([GSPSymbolicator class]) { handler = sourceUnavailableHandler; }
      if (handler) handler(image.path);
    }
  return frames;
}

- (NSArray *) sourceFramesForFrame: (uint64_t)address index: (NSUInteger)index
{
  if (index > 0 && address > 0) address--;
  GSPImage *snapshot;
  NSDictionary *known;
  NSUInteger generation;
  @synchronized (self)
    {
      GSPImage *image = [self imageFor: address];
      if (!image || image.buildIDInvalid || image.identityAmbiguous) return @[];
      /* Capture immutable query metadata on the owning thread. A worker must
         not traverse image arrays while a live process reloads them. */
      snapshot = [GSPImage new];
      snapshot.path = image.path; snapshot.base = image.base;
      snapshot.start = image.start; snapshot.end = image.end;
      snapshot.buildID = image.buildID;
      known = _sourceImages[image_identity(snapshot)];
      generation = _sourceGeneration;
    }
  if (!atomic_load(&asynchronousMainSourceLookup) || ![NSThread isMainThread])
    return [self resolveSourceImage: snapshot address: address generation: generation] ?: @[];

  id identity = image_identity(snapshot);
  /* The main-thread hit path does only stamp checks and dictionary lookups.
     Cold verification/ELF work is scheduled with the subprocess query. */
  BOOL current = known && [known[@"imageStamp"] isEqual: file_stamp(snapshot.path)]
    && [known[@"debugStamp"] isEqual: file_stamp(known[@"path"])];
  @synchronized (self)
    {
      if (generation != _sourceGeneration) return @[];
      if (current)
        {
          NSArray *key = @[identity, known[@"path"], known[@"imageStamp"], known[@"debugStamp"]];
          NSNumber *offset = @(address - snapshot.base + [known[@"preferredBase"] unsignedLongLongValue]);
          if (_lines[key][offset]) return _lines[key][offset];
          /* Refreshes never re-request a failed address or image. */
          if ([self sourceKnownUnavailable: key offset: offset]) return @[];
        }
      NSArray *token = @[identity, @(address)];
      if ([_sourcePending containsObject: token]) return @[];
      [_sourcePending addObject: token];
      __weak GSPSymbolicator *weakSelf = self;
      [_sourceQueue addOperationWithBlock: ^{
        @autoreleasepool
          {
            GSPSymbolicator *owner = weakSelf;
            if (!owner) return;
            @synchronized (owner) { if (generation != owner->_sourceGeneration) return; }
            NSArray *frames = [owner resolveSourceImage: snapshot address: address generation: generation];
            @synchronized (owner)
              {
                if (generation != owner->_sourceGeneration) return;
                [owner->_sourcePending removeObject: token];
              }
            /* Failures leave the physical display intact, without creating an
               automatic retry loop. A later user request is allowed to retry. */
            if (frames) [owner performSelectorOnMainThread: @selector(scheduleSourceNotification)
              withObject: nil waitUntilDone: NO];
          }
      }];
    }
  return @[];
}

- (NSString *) sourceLocationForFrame: (uint64_t)address index: (NSUInteger)index
{
  NSDictionary *frame = [[self sourceFramesForFrame: address index: index] firstObject];
  NSString *location = frame[@"location"];
  NSDictionary *parsed = [GSPSymbolicator sourceFileAndLine: location mappings: nil];
  return parsed ? [NSString stringWithFormat: @"%@:%@", parsed[@"path"], parsed[@"line"]] : nil;
}

- (NSString *) sourceLocationOrLabelForFrame: (uint64_t)address index: (NSUInteger)index
{
  NSString *location = [self sourceLocationForFrame: address index: index];
  if (location) return location;
  /* Cached by the lookup above: only the label is new.  */
  NSDictionary *frame = [[self sourceFramesForFrame: address index: index] firstObject];
  return [GSPSymbolicator sourceLabelForLocation: frame[@"location"]];
}

- (NSDictionary *) resolutionSummary
{
  NSMutableIndexSet *referenced = [NSMutableIndexSet indexSet];
  NSUInteger available = [_process.stacks count];
  void (^reference)(uint32_t) = ^(uint32_t stack) {
    if (stack > 0 && stack < available)
      [referenced addIndex: stack];
  };
  const GSPSample *samples = _process.samples;
  for (NSUInteger i = 0; i < _process.sampleCount; i++)
    reference(samples[i].stack);
  const GSPAllocationEvent *allocs = _process.allocationEvents;
  for (NSUInteger i = 0; i < _process.allocationEventCount; i++)
    reference(allocs[i].stack);
  const GSPRefCountEvent *refs = _process.refCountEvents;
  for (NSUInteger i = 0; i < _process.refCountEventCount; i++)
    reference(refs[i].stack);
  const GSPIOEvent *io = _process.ioEvents;
  for (NSUInteger i = 0; i < _process.ioEventCount; i++)
    reference(io[i].stack);
  for (GSPLeakSnapshot *snapshot in _process.leakSnapshots)
    for (GSPLeak *leak in snapshot.leaks)
      reference(leak.stack);
  for (GSPZombieEvent *zombie in _process.zombies)
    reference(zombie.stack);

  uint64_t frames = 0, unknown = 0, tableNamed = 0;
  NSMutableDictionary *modules = [NSMutableDictionary dictionary];
  NSMutableDictionary *stackCounts = [NSMutableDictionary dictionary];
  for (NSUInteger sid = [referenced firstIndex]; sid != NSNotFound;
       sid = [referenced indexGreaterThanIndex: sid])
    {
      @autoreleasepool
        {
          NSArray *symbols = [self symbolsForStack: (uint32_t)sid];
          uint64_t unnamed = 0;
          for (GSPSymbol *symbol in symbols)
            {
              NSString *path = symbol.imagePath ?: @"[unknown image]";
              NSMutableDictionary *row = [modules objectForKey: path];
              if (row == nil)
                {
                  row = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                    path, @"path", @0, @"frames", @0, @"unresolved", nil];
                  [modules setObject: row forKey: path];
                }
              [row setObject: @([[row objectForKey: @"frames"] unsignedLongLongValue] + 1)
                      forKey: @"frames"];
              if (symbol.tableVersion != nil)
                {
                  tableNamed++;
                  row[@"tableNamed"] = @([row[@"tableNamed"] unsignedLongLongValue] + 1);
                  row[@"tableVersion"] = symbol.tableVersion;
                }
              if (symbol.isUnknown)
                {
                  unnamed++;
                  [row setObject: @([[row objectForKey: @"unresolved"] unsignedLongLongValue] + 1)
                          forKey: @"unresolved"];
                }
            }
          frames += [symbols count]; unknown += unnamed;
          [stackCounts setObject: @[@([symbols count]), @(unnamed)] forKey: @(sid)];
        }
    }
  uint64_t cpuFrames = 0, cpuUnknown = 0, cpuWeight = 0;
  for (NSUInteger i = 0; i < _process.sampleCount; i++)
    if (gsp_sample_is_cpu(samples[i].kind))
      {
        NSArray *counts = [stackCounts objectForKey: @(samples[i].stack)];
        uint64_t weight = samples[i].weight ?: 1;
        cpuWeight += weight;
        cpuFrames += [[counts objectAtIndex: 0] unsignedLongLongValue] * weight;
        cpuUnknown += [[counts objectAtIndex: 1] unsignedLongLongValue] * weight;
      }
  NSMutableArray *rows = [NSMutableArray array];
  for (NSString *path in [[modules allKeys] sortedArrayUsingSelector: @selector(compare:)])
    {
      NSMutableDictionary *row = [modules objectForKey: path];
      NSMutableSet *identifiers = [NSMutableSet set];
      BOOL invalid = NO, ambiguous = NO;
      for (GSPImage *image in _process.images)
        if ([image.path isEqual: path])
          {
            if ([image.buildID length]) [identifiers addObject: hex_string(image.buildID)];
            invalid |= image.buildIDInvalid;
            ambiguous |= image.identityAmbiguous;
          }
      if ([identifiers count] == 1 && !invalid && !ambiguous)
        row[@"buildID"] = [identifiers anyObject];
      row[@"identityStatus"] = invalid ? @"invalid" : ambiguous || identifiers.count > 1 ? @"ambiguous"
        : identifiers.count ? @"recorded" : @"legacy/missing";
      [rows addObject: row];
    }
  return @{ @"frames": @(frames), @"unresolved": @(unknown), @"tableNamed": @(tableNamed),
            @"stacks": @([referenced count]), @"modules": rows,
            @"cpuFrames": @(cpuFrames), @"cpuUnresolved": @(cpuUnknown),
            @"cpuSampleWeight": @(cpuWeight) };
}

- (NSDictionary *) symbolSnapshotForAllStacks
{
  NSMutableArray *images = [NSMutableArray array];
  BOOL needsIdentity = NO;
  for (GSPImage *image in _process.images)
    {
      [images addObject: image_identity(image)];
      needsIdentity |= image.buildID.length > 0 || image.buildIDInvalid || image.identityAmbiguous;
    }
  if (!needsIdentity)
    return [self symbolTableForAllStacks];
  return @{ @"FormatVersion": @2, @"Images": images, @"Symbols": [self symbolTableForAllStacks] };
}

- (NSDictionary *) symbolTableForAllStacks
{
  NSMutableDictionary *table = [NSMutableDictionary dictionary];
  GSPStackTable *stacks = _process.stacks;
  for (uint32_t i = 1; i < [stacks count]; i++)
    {
      NSUInteger n;
      const uint64_t *f = [stacks framesForStack: i count: &n];
      for (NSUInteger k = 0; k < n; k++)
        {
          uint64_t a = k > 0 && f[k] > 0 ? f[k] - 1 : f[k];
          NSString *hex = [NSString stringWithFormat: @"%llx", (unsigned long long)a];
          if ([table objectForKey: hex] != nil)
            continue;
          GSPSymbol *s = [self symbolForAddress: a];
          /* Preserve fallback labels too. A stripped image may still supply
             function boundaries here; another host without that exact image
             would otherwise group the same frames under different offsets
             (or resolve them against an unrelated local library). Keep the
             flat maps for ID-less traces, and identity-bound v2 snapshots
             when the trace records module IDs. */
          [table setObject: s.name forKey: hex];
        }
    }
  return table;
}

@end
