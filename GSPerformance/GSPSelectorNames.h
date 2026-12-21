/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPSelectorNames.h - names for compiled methods recorded as selector
   references (GSP_REC_SELECTOR_REF, v0.1.17+).

   The agent names a compiled method by its selector entry's image-relative
   address; the name itself is read here, from the image file, after its
   build ID, machine and selector section match what the agent saw.  The
   recorder does this once at the end of a recording, while the images are
   still on disk, and keeps what it found in the trace bundle
   (selector-names.bin), so a moved trace keeps its names.  Readers use that
   pool first and the image file only when the pool has no entry.

   Nothing here guesses: an unsupported relocation, a name outside the
   file, a different build ID or a missing file leaves the method
   unresolved with a reason.  */

#import <Foundation/Foundation.h>

typedef enum
{
  GSPSelectorResolved = 0,
  GSPSelectorFileUnavailable = 1,
  GSPSelectorBuildIDMismatch = 2,
  GSPSelectorUnsupportedImage = 3,
  GSPSelectorSectionMismatch = 4,
  GSPSelectorBadOffset = 5,
  GSPSelectorUnsupportedRelocation = 6,
  GSPSelectorMissingRelocation = 7,
  GSPSelectorAmbiguousRelocation = 8,
  GSPSelectorNameNotFileBacked = 9,
  GSPSelectorBadName = 10,
  GSPSelectorNoImageRecord = 11,
  GSPSelectorBadRecord = 12,
  GSPSelectorReasonCount
} GSPSelectorResolution;

NSString *GSPSelectorResolutionText(GSPSelectorResolution reason);

/* One image as the agent described it (a SELECTOR_IMAGE record).  */
@interface GSPSelectorImage : NSObject
@property (nonatomic) uint64_t handle;
@property (nonatomic) uint64_t loadBias;
@property (nonatomic) uint64_t selectorsAddress;   /* image-relative */
@property (nonatomic) uint64_t selectorsBytes;
@property (nonatomic) uint16_t machine;
@property (nonatomic, copy) NSData *buildID;
@end

/* Resolve image-relative selector-entry addresses from an ELF file.  Fills
   names (NSNumber offset -> NSString) and reasons (NSNumber offset ->
   NSNumber GSPSelectorResolution) and returns NO only when the whole file
   was refused, with *fileReason set.  */
BOOL GSPSelectorResolveFile(NSString *path, GSPSelectorImage *image,
                            NSArray *offsets, NSMutableDictionary *names,
                            NSMutableDictionary *reasons,
                            GSPSelectorResolution *fileReason);

/* The same, over bytes already in memory (unit tests).  */
BOOL GSPSelectorResolveData(NSData *file, GSPSelectorImage *image,
                            NSArray *offsets, NSMutableDictionary *names,
                            NSMutableDictionary *reasons,
                            GSPSelectorResolution *fileReason);

/* The bundle's capture-time name pool.  */
@interface GSPSelectorNamePool : NSObject
+ (NSString *) fileName;    /* selector-names.bin */
/* nil when the file is absent; a malformed file gives an empty pool.  */
+ (instancetype) poolForBundle: (NSString *)bundle;
- (instancetype) initWithData: (NSData *)data;
@property (nonatomic, readonly) BOOL malformed;
/* YES with *name (resolved) or *reason (resolved at capture as unresolved);
   NO when the pool has no entry for this image and offset.  */
- (BOOL) lookupBuildID: (NSData *)buildID machine: (uint16_t)machine
                offset: (uint64_t)offset name: (NSString **)name
                reason: (GSPSelectorResolution *)reason;
@end

/* Recorder, once at the end of a recording: scan the bundle's event
   streams, resolve every referenced selector from its image file and write
   selector-names.bin.  Returns the number of references found (0 writes
   nothing).  Errors writing the pool are reported, never fatal.  */
NSUInteger GSPSelectorWriteNamePool(NSString *bundle, NSString **error);

/* The same, inside a size budget: with maximumBundleBytes > 0 the pool is
   written only if the bundle's regular files plus the pool stay within it
   (gstrace record --max-size); otherwise it is withheld, *error says why,
   and readers name the references from the image files as without a pool.
   *poolBytes (optional) receives the pool's size, written or not.  */
NSUInteger GSPSelectorWriteNamePoolWithin(NSString *bundle, uint64_t maximumBundleBytes,
                                          uint64_t *poolBytes, NSString **error);

/* Bytes in the bundle's regular files, as the recorder counts them for
   --max-size (directories recursed, links not followed).  */
uint64_t GSPSelectorBundleBytes(NSString *bundle);

/* The pool's bytes for the given images (tests and the recorder).
   entries: NSArray of NSDictionary { @"image": GSPSelectorImage,
   @"names": NSDictionary, @"reasons": NSDictionary }.  */
NSData *GSPSelectorNamePoolData(NSArray *entries);
