/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPSelectorNames.m - compiled selector names from image files; see the
   header.  Plain byte reads with checked arithmetic: traces recorded on
   Linux are opened on any platform, so no <elf.h>.  */

#import "GSPSelectorNames.h"
#include <GSPerformance/gsp_format.h>
#include <string.h>

/* ELF64 little-endian field offsets used here.  */
enum
{
  ELF_EHDR_BYTES = 64, ELF_SHDR_BYTES = 64, ELF_RELA_BYTES = 24,
  ELF_TYPE_EXEC = 2, ELF_TYPE_DYN = 3,
  ELF_SHT_NOBITS = 8, ELF_SHT_NOTE = 7, ELF_SHT_RELA = 4, ELF_SHT_REL = 9,
  ELF_SHT_RELR = 19, ELF_SHF_ALLOC = 2,
  ELF_NT_GNU_BUILD_ID = 3,
  EM_X86_64_VALUE = 62, EM_AARCH64_VALUE = 183,
  R_X86_64_RELATIVE_VALUE = 8, R_AARCH64_RELATIVE_VALUE = 1027,
  SELECTOR_ENTRY_BYTES = 16, SELECTOR_NAME_MAX = 768
};

NSString *
GSPSelectorResolutionText(GSPSelectorResolution reason)
{
  switch (reason)
    {
    case GSPSelectorResolved: return @"resolved";
    case GSPSelectorFileUnavailable: return @"image file unavailable";
    case GSPSelectorBuildIDMismatch: return @"image file has a different build ID";
    case GSPSelectorUnsupportedImage: return @"unsupported image file";
    case GSPSelectorSectionMismatch: return @"selector section differs from the recording";
    case GSPSelectorBadOffset: return @"not a selector entry";
    case GSPSelectorUnsupportedRelocation: return @"unsupported relocation";
    case GSPSelectorMissingRelocation: return @"no relocation for the entry";
    case GSPSelectorAmbiguousRelocation: return @"more than one relocation for the entry";
    case GSPSelectorNameNotFileBacked: return @"name not in the image file";
    case GSPSelectorBadName: return @"malformed name";
    case GSPSelectorNoImageRecord: return @"no image record";
    case GSPSelectorBadRecord: return @"malformed selector record";
    default: return @"unknown";
    }
}

@implementation GSPSelectorImage
@end

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t rd32(const uint8_t *p) { return (uint32_t)rd16(p) | (uint32_t)rd16(p + 2) << 16; }
static uint64_t rd64(const uint8_t *p) { return (uint64_t)rd32(p) | (uint64_t)rd32(p + 4) << 32; }

/* [offset, offset + count) lies inside a buffer of `size` bytes.  */
static BOOL
in_bounds(uint64_t offset, uint64_t count, uint64_t size)
{
  return offset <= size && count <= size - offset;
}

typedef struct
{
  uint32_t name, type;
  uint64_t flags, addr, offset, size, entsize;
} section;

static GSPSelectorResolution
resolve_bytes(NSData *file, GSPSelectorImage *image, NSArray *offsets,
              NSMutableDictionary *names, NSMutableDictionary *reasons)
{
  const uint8_t *b = [file bytes];
  uint64_t size = [file length];

#define REFUSE(r) return (r)
  if (size < ELF_EHDR_BYTES || memcmp(b, "\177ELF", 4) != 0
      || b[4] != 2 /* ELFCLASS64 */ || b[5] != 1 /* little endian */ || b[6] != 1)
    REFUSE(GSPSelectorUnsupportedImage);
  uint16_t type = rd16(b + 16), machine = rd16(b + 18);
  if ((type != ELF_TYPE_EXEC && type != ELF_TYPE_DYN)
      || (machine != EM_X86_64_VALUE && machine != EM_AARCH64_VALUE)
      || machine != image.machine)
    REFUSE(GSPSelectorUnsupportedImage);
  uint64_t shoff = rd64(b + 40);
  uint16_t shentsize = rd16(b + 58), shnum = rd16(b + 60), shstrndx = rd16(b + 62);
  if (shentsize != ELF_SHDR_BYTES || shnum == 0 || shstrndx >= shnum
      || !in_bounds(shoff, (uint64_t)shnum * ELF_SHDR_BYTES, size))
    REFUSE(GSPSelectorUnsupportedImage);

  section *sections = calloc(shnum, sizeof(section));
  if (sections == NULL)
    REFUSE(GSPSelectorUnsupportedImage);
  for (unsigned i = 0; i < shnum; i++)
    {
      const uint8_t *s = b + shoff + (uint64_t)i * ELF_SHDR_BYTES;
      sections[i] = (section){ rd32(s), rd32(s + 4), rd64(s + 8), rd64(s + 16),
                               rd64(s + 24), rd64(s + 32), rd64(s + 56) };
      if (sections[i].type != ELF_SHT_NOBITS
          && !in_bounds(sections[i].offset, sections[i].size, size))
        { free(sections); REFUSE(GSPSelectorUnsupportedImage); }
    }

  /* Exactly one GNU build ID, equal to the recorded one.  */
  NSData *fileID = nil;
  int ids = 0;
  for (unsigned i = 0; i < shnum; i++)
    {
      if (sections[i].type != ELF_SHT_NOTE)
        continue;
      uint64_t off = sections[i].offset, end = off + sections[i].size;
      while (off < end)
        {
          if (end - off < 12)
            { free(sections); REFUSE(GSPSelectorUnsupportedImage); }
          uint32_t namesz = rd32(b + off), descsz = rd32(b + off + 4), ntype = rd32(b + off + 8);
          uint64_t nameRound = ((uint64_t)namesz + 3) & ~(uint64_t)3;
          uint64_t descRound = ((uint64_t)descsz + 3) & ~(uint64_t)3;
          off += 12;
          if (nameRound > end - off || descRound > end - off - nameRound)
            { free(sections); REFUSE(GSPSelectorUnsupportedImage); }
          if (ntype == ELF_NT_GNU_BUILD_ID && namesz == 4 && memcmp(b + off, "GNU", 4) == 0)
            {
              ids++;
              fileID = [NSData dataWithBytes: b + off + nameRound length: descsz];
            }
          off += nameRound + descRound;
        }
    }
  if (ids != 1 || ![fileID isEqual: image.buildID])
    { free(sections); REFUSE(GSPSelectorBuildIDMismatch); }

  /* The selector section must be the one the agent mapped.  */
  const section *names_section = &sections[shstrndx];
  section selectors = { 0 };
  BOOL found = NO, packed = NO;
  for (unsigned i = 0; i < shnum; i++)
    {
      if (sections[i].type == ELF_SHT_REL || sections[i].type == ELF_SHT_RELR)
        packed = YES;
      static const char wanted[] = "__objc_selectors";
      if (names_section->type == ELF_SHT_NOBITS
          || !in_bounds(sections[i].name, sizeof(wanted), names_section->size)
          || memcmp(b + names_section->offset + sections[i].name, wanted, sizeof(wanted)) != 0)
        continue;
      if (found)
        { free(sections); REFUSE(GSPSelectorSectionMismatch); }
      selectors = sections[i];
      found = YES;
    }
  if (!found || selectors.type == ELF_SHT_NOBITS || selectors.size % SELECTOR_ENTRY_BYTES
      || selectors.addr != image.selectorsAddress || selectors.size != image.selectorsBytes)
    { free(sections); REFUSE(GSPSelectorSectionMismatch); }

  /* Relocations whose target is a selector entry's name word.  */
  NSMutableDictionary *relocations = [NSMutableDictionary dictionary];
  NSMutableSet *ambiguous = [NSMutableSet set];
  for (unsigned i = 0; i < shnum; i++)
    {
      if (sections[i].type != ELF_SHT_RELA)
        continue;
      if (sections[i].entsize != ELF_RELA_BYTES || sections[i].size % ELF_RELA_BYTES)
        { free(sections); REFUSE(GSPSelectorUnsupportedImage); }
      for (uint64_t r = 0; r < sections[i].size; r += ELF_RELA_BYTES)
        {
          const uint8_t *e = b + sections[i].offset + r;
          uint64_t target = rd64(e);
          if (target < selectors.addr || target - selectors.addr >= selectors.size)
            continue;
          NSNumber *key = [NSNumber numberWithUnsignedLongLong: target];
          if ([relocations objectForKey: key])
            [ambiguous addObject: key];
          [relocations setObject: [NSArray arrayWithObjects:
                                    [NSNumber numberWithUnsignedLongLong: rd64(e + 8)],
                                    [NSNumber numberWithLongLong: (int64_t)rd64(e + 16)], nil]
                          forKey: key];
        }
    }
  uint32_t relative = machine == EM_X86_64_VALUE ? R_X86_64_RELATIVE_VALUE : R_AARCH64_RELATIVE_VALUE;

  for (NSNumber *offsetNumber in offsets)
    {
      uint64_t offset = [offsetNumber unsignedLongLongValue];
      GSPSelectorResolution why = GSPSelectorResolved;
      uint64_t nameAddress = 0;
      if (offset < selectors.addr || offset - selectors.addr >= selectors.size
          || (offset - selectors.addr) % SELECTOR_ENTRY_BYTES)
        why = GSPSelectorBadOffset;
      else if ([ambiguous containsObject: offsetNumber])
        why = GSPSelectorAmbiguousRelocation;
      else
        {
          NSArray *rela = [relocations objectForKey: offsetNumber];
          if (rela)
            {
              uint64_t info = [[rela objectAtIndex: 0] unsignedLongLongValue];
              int64_t addend = [[rela objectAtIndex: 1] longLongValue];
              if ((info & 0xffffffffu) != relative || (info >> 32) != 0 || addend < 0)
                why = GSPSelectorUnsupportedRelocation;
              else
                nameAddress = (uint64_t)addend;
            }
          else if (packed)
            why = GSPSelectorUnsupportedRelocation;  /* REL/RELR could apply */
          else if (type == ELF_TYPE_EXEC)
            nameAddress = rd64(b + selectors.offset + (offset - selectors.addr));
          else
            why = GSPSelectorMissingRelocation;
        }
      if (why == GSPSelectorResolved)
        {
          const section *home = NULL;
          int homes = 0;
          for (unsigned i = 0; i < shnum; i++)
            if (sections[i].type != ELF_SHT_NOBITS && (sections[i].flags & ELF_SHF_ALLOC)
                && sections[i].addr <= nameAddress
                && nameAddress - sections[i].addr < sections[i].size)
              { home = &sections[i]; homes++; }
          if (homes != 1)
            why = GSPSelectorNameNotFileBacked;
          else
            {
              uint64_t start = home->offset + (nameAddress - home->addr);
              uint64_t limit = home->size - (nameAddress - home->addr);
              if (limit > SELECTOR_NAME_MAX)
                limit = SELECTOR_NAME_MAX;
              const uint8_t *nul = memchr(b + start, 0, (size_t)limit);
              NSString *name = nul && nul != b + start
                ? [[NSString alloc] initWithBytes: b + start length: (NSUInteger)(nul - (b + start))
                                         encoding: NSUTF8StringEncoding]
                : nil;
              if (name == nil)
                why = GSPSelectorBadName;
              else
                [names setObject: name forKey: offsetNumber];
            }
        }
      if (why != GSPSelectorResolved)
        [reasons setObject: [NSNumber numberWithInt: why] forKey: offsetNumber];
    }
  free(sections);
  return GSPSelectorResolved;
#undef REFUSE
}

BOOL
GSPSelectorResolveData(NSData *file, GSPSelectorImage *image, NSArray *offsets,
                       NSMutableDictionary *names, NSMutableDictionary *reasons,
                       GSPSelectorResolution *fileReason)
{
  GSPSelectorResolution refuse = resolve_bytes(file, image, offsets, names, reasons);
  if (refuse == GSPSelectorResolved)
    return YES;
  if (fileReason)
    *fileReason = refuse;
  for (NSNumber *offset in offsets)
    [reasons setObject: [NSNumber numberWithInt: refuse] forKey: offset];
  return NO;
}

BOOL
GSPSelectorResolveFile(NSString *path, GSPSelectorImage *image, NSArray *offsets,
                       NSMutableDictionary *names, NSMutableDictionary *reasons,
                       GSPSelectorResolution *fileReason)
{
  NSData *data = path ? [NSData dataWithContentsOfMappedFile: path] : nil;
  if (data == nil)
    {
      if (fileReason)
        *fileReason = GSPSelectorFileUnavailable;
      for (NSNumber *offset in offsets)
        [reasons setObject: [NSNumber numberWithInt: GSPSelectorFileUnavailable] forKey: offset];
      return NO;
    }
  return GSPSelectorResolveData(data, image, offsets, names, reasons, fileReason);
}

/* selector-names.bin, little endian:
     header 16 bytes: "GSPSELN\0", u32 version (1), u32 image_count
     per image 80 bytes: u16 machine, u16 build_id_length (1..64),
       u32 entry_count, u32 pool_bytes (multiple of 8), u32 reserved (0),
       u8 build_id[64] zero padded
     then entry_count entries of 16 bytes, by offset: u64 offset,
       u32 pool_offset (resolved) or reason (unresolved), u32 name_length
       (0 = unresolved)
     then pool_bytes of NUL-terminated names.  */
static const char pool_magic[8] = "GSPSELN";

@implementation GSPSelectorNamePool
{
  NSMutableDictionary *_images;   /* "machine:buildIDhex" -> NSDictionary offset -> NSString|NSNumber */
  BOOL _malformed;
}

+ (NSString *) fileName { return @"selector-names.bin"; }

+ (instancetype) poolForBundle: (NSString *)bundle
{
  NSData *data = [NSData dataWithContentsOfFile:
    [bundle stringByAppendingPathComponent: [self fileName]]];
  return data ? [[self alloc] initWithData: data] : nil;
}

static NSString *
image_key(NSData *buildID, uint16_t machine)
{
  NSMutableString *key = [NSMutableString stringWithFormat: @"%u:", machine];
  const uint8_t *p = [buildID bytes];
  for (NSUInteger i = 0; i < [buildID length]; i++)
    [key appendFormat: @"%02x", p[i]];
  return key;
}

- (instancetype) initWithData: (NSData *)data
{
  if ((self = [super init]) == nil)
    return nil;
  _images = [NSMutableDictionary dictionary];
  const uint8_t *b = [data bytes];
  uint64_t size = [data length], at = 16;
  if (size < 16 || memcmp(b, pool_magic, 8) != 0 || rd32(b + 8) != 1)
    { _malformed = YES; return self; }
  uint32_t count = rd32(b + 12);
  NSMutableDictionary *images = [NSMutableDictionary dictionary];
  for (uint32_t i = 0; i < count; i++)
    {
      if (!in_bounds(at, 80, size))
        { _malformed = YES; return self; }
      uint16_t machine = rd16(b + at), idLength = rd16(b + at + 2);
      uint32_t entries = rd32(b + at + 4), poolBytes = rd32(b + at + 8);
      if (idLength == 0 || idLength > 64 || rd32(b + at + 12) != 0 || poolBytes % 8)
        { _malformed = YES; return self; }
      NSData *buildID = [NSData dataWithBytes: b + at + 16 length: idLength];
      at += 80;
      uint64_t entryBytes = (uint64_t)entries * 16;
      if (!in_bounds(at, entryBytes, size) || !in_bounds(at + entryBytes, poolBytes, size))
        { _malformed = YES; return self; }
      const uint8_t *pool = b + at + entryBytes;
      NSMutableDictionary *map = [NSMutableDictionary dictionaryWithCapacity: entries];
      for (uint32_t e = 0; e < entries; e++)
        {
          const uint8_t *entry = b + at + (uint64_t)e * 16;
          uint64_t offset = rd64(entry);
          uint32_t where = rd32(entry + 8), length = rd32(entry + 12);
          id value;
          if (length == 0)
            {
              if (where == 0 || where >= GSPSelectorReasonCount)
                { _malformed = YES; return self; }
              value = [NSNumber numberWithUnsignedInt: where];
            }
          else
            {
              if (!in_bounds(where, (uint64_t)length + 1, poolBytes) || pool[where + length] != 0
                  || memchr(pool + where, 0, length) != NULL)
                { _malformed = YES; return self; }
              value = [[NSString alloc] initWithBytes: pool + where length: length
                                             encoding: NSUTF8StringEncoding];
              if (value == nil)
                { _malformed = YES; return self; }
            }
          [map setObject: value forKey: [NSNumber numberWithUnsignedLongLong: offset]];
        }
      [images setObject: map forKey: image_key(buildID, machine)];
      at += entryBytes + poolBytes;
    }
  if (at != size)
    { _malformed = YES; return self; }
  _images = images;
  return self;
}

- (BOOL) malformed { return _malformed; }

- (BOOL) lookupBuildID: (NSData *)buildID machine: (uint16_t)machine
                offset: (uint64_t)offset name: (NSString **)name
                reason: (GSPSelectorResolution *)reason
{
  id value = [[_images objectForKey: image_key(buildID, machine)]
               objectForKey: [NSNumber numberWithUnsignedLongLong: offset]];
  if (value == nil)
    return NO;
  if ([value isKindOfClass: [NSString class]])
    { if (name) *name = value; }
  else if (reason)
    *reason = (GSPSelectorResolution)[value unsignedIntValue];
  return YES;
}
@end

static void
append32(NSMutableData *d, uint32_t v)
{
  uint8_t b[4] = { v, v >> 8, v >> 16, v >> 24 };
  [d appendBytes: b length: 4];
}

static void
append64(NSMutableData *d, uint64_t v)
{
  append32(d, (uint32_t)v);
  append32(d, (uint32_t)(v >> 32));
}

NSData *
GSPSelectorNamePoolData(NSArray *entries)
{
  NSMutableData *d = [NSMutableData data];
  [d appendBytes: pool_magic length: 8];
  append32(d, 1);
  append32(d, (uint32_t)[entries count]);
  for (NSDictionary *entry in entries)
    {
      GSPSelectorImage *image = [entry objectForKey: @"image"];
      NSDictionary *names = [entry objectForKey: @"names"];
      NSDictionary *reasons = [entry objectForKey: @"reasons"];
      NSMutableSet *all = [NSMutableSet setWithArray: [names allKeys]];
      [all addObjectsFromArray: [reasons allKeys]];
      NSArray *offsets = [[all allObjects] sortedArrayUsingSelector: @selector(compare:)];
      NSMutableData *pool = [NSMutableData data];
      NSMutableData *table = [NSMutableData data];
      for (NSNumber *offset in offsets)
        {
          NSString *name = [names objectForKey: offset];
          const char *utf8 = [name UTF8String];
          append64(table, [offset unsignedLongLongValue]);
          if (name && utf8 && utf8[0])
            {
              append32(table, (uint32_t)[pool length]);
              append32(table, (uint32_t)strlen(utf8));
              [pool appendBytes: utf8 length: strlen(utf8) + 1];
            }
          else
            {
              uint32_t why = [[reasons objectForKey: offset] unsignedIntValue];
              append32(table, why ? why : GSPSelectorBadName);
              append32(table, 0);
            }
        }
      while ([pool length] % 8)
        [pool appendBytes: "" length: 1];
      uint8_t head[80] = { 0 };
      NSData *buildID = image.buildID;
      NSUInteger idLength = [buildID length] > 64 ? 64 : [buildID length];
      head[0] = image.machine; head[1] = image.machine >> 8;
      head[2] = (uint8_t)idLength;
      uint32_t count = (uint32_t)[offsets count], poolBytes = (uint32_t)[pool length];
      memcpy(head + 4, (uint8_t[4]){ count, count >> 8, count >> 16, count >> 24 }, 4);
      memcpy(head + 8, (uint8_t[4]){ poolBytes, poolBytes >> 8, poolBytes >> 16, poolBytes >> 24 }, 4);
      memcpy(head + 16, [buildID bytes], idLength);
      [d appendBytes: head length: sizeof(head)];
      [d appendData: table];
      [d appendData: pool];
    }
  return d;
}

/* Scan one event stream for the records the pool needs.  */
static void
scan_stream(NSString *path, NSMutableDictionary *images, NSMutableDictionary *offsets,
            NSMutableArray *paths, NSUInteger *references)
{
  NSData *data = [NSData dataWithContentsOfMappedFile: path];
  const uint8_t *b = [data bytes];
  uint64_t size = [data length];
  if (size < GSP_FILE_HEADER_V1_SIZE || memcmp(b, GSP_MAGIC, 8) != 0
      || rd32(b + 8) != GSP_FORMAT_VERSION)
    return;
  uint64_t at = rd32(b + 12);
  NSMutableDictionary *local = [NSMutableDictionary dictionary];   /* handle -> image */
  NSMutableArray *refs = [NSMutableArray array];   /* @[handle, offset]; uses may precede definitions */
  while (in_bounds(at, sizeof(gsp_record), size))
    {
      uint16_t type = rd16(b + at);
      uint32_t recordSize = rd32(b + at + 4);
      if (recordSize < sizeof(gsp_record) || recordSize % 8 || !in_bounds(at, recordSize, size))
        break;
      const uint8_t *p = b + at + sizeof(gsp_record);
      uint64_t plen = recordSize - sizeof(gsp_record);
      uint32_t aux = rd32(b + at + 20);
      if (type == GSP_REC_SELECTOR_IMAGE && plen >= sizeof(gsp_selector_image_payload)
          && rd16(p) == GSP_SELECTOR_SCHEMA && rd32(p + 4) <= plen
          && rd16(p + 50) >= 1 && rd16(p + 50) <= 64)
        {
          GSPSelectorImage *im = [GSPSelectorImage new];
          im.handle = rd64(p + 8);
          im.loadBias = rd64(p + 24);
          im.selectorsAddress = rd64(p + 32);
          im.selectorsBytes = rd64(p + 40);
          im.machine = rd16(p + 48);
          im.buildID = [NSData dataWithBytes: p + 56 length: rd16(p + 50)];
          [local setObject: im forKey: [NSNumber numberWithUnsignedLongLong: im.handle]];
        }
      else if (type == GSP_REC_SELECTOR_REF && plen >= sizeof(gsp_selector_ref_payload)
               && rd16(p) == GSP_SELECTOR_SCHEMA && rd32(p + 4) == sizeof(gsp_selector_ref_payload))
        {
          (*references)++;
          [refs addObject: [NSArray arrayWithObjects:
            [NSNumber numberWithUnsignedLongLong: rd64(p + 16)],
            [NSNumber numberWithUnsignedLongLong: rd64(p + 24)], nil]];
        }
      else if (type == GSP_REC_IMAGE && plen > sizeof(gsp_image_payload)
               && (aux & GSP_IMAGE_BUILD_ID_AUX))
        {
          size_t pathBytes = strnlen((const char *)p + sizeof(gsp_image_payload),
                                     (size_t)(plen - sizeof(gsp_image_payload)));
          uint64_t idAt = sizeof(gsp_image_payload) + pathBytes + 1;
          if (in_bounds(idAt, sizeof(gsp_image_build_id), plen))
            {
              gsp_image_build_id id;
              memcpy(&id, p + idAt, sizeof(id));
              if (id.magic == GSP_IMAGE_BUILD_ID_MAGIC && id.version == 1 && id.length > 0
                  && id.length <= GSP_IMAGE_BUILD_ID_MAX
                  && in_bounds(idAt + sizeof(id), id.length, plen))
                {
                  NSString *imagePath = [[NSString alloc]
                    initWithBytes: p + sizeof(gsp_image_payload) length: pathBytes
                         encoding: NSUTF8StringEncoding];
                  if (imagePath)
                    [paths addObject: [NSArray arrayWithObjects: imagePath,
                      [NSNumber numberWithUnsignedLongLong: rd64(p)],
                      [NSData dataWithBytes: p + idAt + sizeof(id) length: id.length], nil]];
                }
            }
        }
      at += recordSize;
    }
  for (NSArray *ref in refs)
    {
      GSPSelectorImage *im = [local objectForKey: [ref objectAtIndex: 0]];
      if (im == nil)
        continue;
      NSString *key = image_key(im.buildID, im.machine);
      if (![images objectForKey: key])
        [images setObject: im forKey: key];
      NSMutableSet *set = [offsets objectForKey: key];
      if (set == nil)
        [offsets setObject: (set = [NSMutableSet set]) forKey: key];
      [set addObject: [ref objectAtIndex: 1]];
    }
}

uint64_t
GSPSelectorBundleBytes(NSString *bundle)
{
  uint64_t total = 0;
  NSFileManager *fm = [NSFileManager defaultManager];
  for (NSString *name in [fm enumeratorAtPath: bundle])
    {
      /* attributesOfItemAtPath: does not follow a final symbolic link.  */
      NSDictionary *attributes = [fm attributesOfItemAtPath:
        [bundle stringByAppendingPathComponent: name] error: NULL];
      if ([[attributes fileType] isEqual: NSFileTypeRegular])
        total += [attributes fileSize];
    }
  return total;
}

NSUInteger
GSPSelectorWriteNamePool(NSString *bundle, NSString **error)
{
  return GSPSelectorWriteNamePoolWithin(bundle, 0, NULL, error);
}

NSUInteger
GSPSelectorWriteNamePoolWithin(NSString *bundle, uint64_t maximumBundleBytes,
                               uint64_t *poolBytes, NSString **error)
{
  NSFileManager *fm = [NSFileManager defaultManager];
  NSMutableDictionary *images = [NSMutableDictionary dictionary];
  NSMutableDictionary *offsets = [NSMutableDictionary dictionary];
  NSMutableArray *paths = [NSMutableArray array];
  NSUInteger references = 0;
  for (NSString *name in [fm contentsOfDirectoryAtPath: bundle error: NULL])
    if ([name hasPrefix: @"events-"] && [name hasSuffix: @".bin"])
      scan_stream([bundle stringByAppendingPathComponent: name], images, offsets, paths,
                  &references);
  if (references == 0)
    return 0;
  NSMutableArray *entries = [NSMutableArray array];
  for (NSString *key in [[images allKeys] sortedArrayUsingSelector: @selector(compare:)])
    {
      GSPSelectorImage *image = [images objectForKey: key];
      NSString *path = nil;
      for (NSArray *candidate in paths)
        if ([[candidate objectAtIndex: 1] unsignedLongLongValue] == image.loadBias
            && [[candidate objectAtIndex: 2] isEqual: image.buildID])
          path = [candidate objectAtIndex: 0];
      NSMutableDictionary *names = [NSMutableDictionary dictionary];
      NSMutableDictionary *reasons = [NSMutableDictionary dictionary];
      NSArray *wanted = [[offsets objectForKey: key] allObjects];
      if (path == nil)
        for (NSNumber *offset in wanted)
          [reasons setObject: [NSNumber numberWithInt: GSPSelectorNoImageRecord] forKey: offset];
      else
        GSPSelectorResolveFile(path, image, wanted, names, reasons, NULL);
      [entries addObject: [NSDictionary dictionaryWithObjectsAndKeys:
        image, @"image", names, @"names", reasons, @"reasons", nil]];
    }
  NSData *data = GSPSelectorNamePoolData(entries);
  if (poolBytes)
    *poolBytes = [data length];
  if (maximumBundleBytes)
    {
      uint64_t used = GSPSelectorBundleBytes(bundle);
      if (used + [data length] > maximumBundleBytes)
        {
          if (error)
            *error = [NSString stringWithFormat:
              @"the name pool (%llu bytes) was not written: with it the trace would pass its "
              @"--max-size of %llu bytes (%llu already written)",
              (unsigned long long)[data length], (unsigned long long)maximumBundleBytes,
              (unsigned long long)used];
          return references;
        }
    }
  NSString *target = [bundle stringByAppendingPathComponent: [GSPSelectorNamePool fileName]];
  if (![data writeToFile: target atomically: YES] && error)
    *error = [NSString stringWithFormat: @"could not write %@", [GSPSelectorNamePool fileName]];
  return references;
}
