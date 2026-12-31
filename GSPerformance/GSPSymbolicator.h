/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* GSPSymbolicator.h - turning addresses into function names.

   Sources, best first:
   1. a symbols-<pid>.plist cache stored in the trace bundle (written by
      `gstrace symbolicate`, so traces can be read on other machines);
   2. the Objective-C method table the agent dumps at the end of a
      recording (GNUstep's libraries are normally stripped);
   3. ELF .symtab/.dynsym of the image, or of its separate debug file found
      by matching build ID under /usr/lib/debug or explicit local
      GSP_DEBUG_ROOTS. Old traces do not record module IDs; this checks
      local image/debug identity, not historical recording identity;
   4. a packaged table of a library's unexported functions,
      <build-id>.tsv (usr/runtime/share/gsperformance/libc-symbols in the
      AppImage),
      for a frame the .dynsym would only locate ("~export+0xN");
   5. that locator.  */

#import <Foundation/Foundation.h>

@class GSPProcess;
FOUNDATION_EXPORT NSString * const GSPSymbolicatorSourceLocationsDidChangeNotification;
FOUNDATION_EXPORT NSString * const GSPSymbolicatorSourceLocationsDidChangeNotification;

@interface GSPSymbol : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *imagePath;
@property (nonatomic) uint64_t address;     /* the frame address */
@property (nonatomic) uint64_t start;       /* function start, 0 if unknown */
@property (nonatomic) BOOL isSystem;        /* in a system library */
@property (nonatomic) BOOL isInline;
@property (nonatomic) BOOL groupsBySourceLine;
@property (nonatomic, readonly) NSString *displayName;
@property (nonatomic, copy) NSString *sourceLocation; /* exact location for synthetic/line-grouped frames */
@property (nonatomic) BOOL isUnknown;       /* no symbol found */
/* Named by a packaged symbol table: the version of the source it was built
   from (the table's glibc-source), else nil.  */
@property (nonatomic, copy) NSString *tableVersion;
@property (nonatomic, readonly) NSString *imageName;
@property (nonatomic, readonly) NSString *key;  /* name + image, for merging */
@end

@interface GSPSymbolicator : NSObject

/* GUI clients enable nonblocking main-thread misses and observe the above
   coalesced notification. CLI/background callers retain synchronous lookup. */
+ (void) setResolvesSourcesAsynchronouslyOnMainThread: (BOOL)enabled;
/* Called at most once per image (until a reload or a changed image/debug
   file) when its source lines become unavailable, on the resolving thread. */
+ (void) setSourceUnavailableHandler: (void (^)(NSString *imagePath))handler;

/* Directories searched for packaged symbol tables: GSP_LIBC_SYMBOLS (an
   absolute directory) alone when set, else share/gsperformance/libc-symbols
   and runtime/share/gsperformance/libc-symbols under each of the first three
   ancestors of the executable's directory.  */
+ (NSArray *) packagedSymbolTableDirectoriesForExecutable: (NSString *)executable
                                              environment: (NSDictionary *)environment;
/* The table row holding `offset` in the image with this build ID, from the
   first of `directories` that has <build-id>.tsv with that build-id in its
   header: @{name, start, version}, or nil.  A zero-size row holds only its
   own start.  */
+ (NSDictionary *) packagedSymbolForBuildID: (NSData *)buildID offset: (uint64_t)offset
                                directories: (NSArray *)directories;

- (instancetype) initWithProcess: (GSPProcess *)process;
/* `index` is the frame's position in its stack: return addresses (index
   > 0) are looked up at address - 1.  */
- (GSPSymbol *) symbolForFrame: (uint64_t)address index: (NSUInteger)index;
- (GSPSymbol *) symbolForAddress: (uint64_t)address;

/* The symbols of a stack, leaf first, as views should show them: the
   recording agent's own frames are removed (a leading run is the agent at
   work; frames further down are its transparent interposers).  Returns an
   empty array for an empty stack and nil when only agent frames remain
   (time spent recording).  Cached. */
- (NSArray *) symbolsForStack: (uint32_t)stack;
/* Analysis view, leaf first: expand debug-info inline chains without changing
   physical trace stacks. Synthetic frames retain the adjusted physical PC. */
- (NSArray *) expandedSymbolsForStack: (uint32_t)stack;
/* Like -symbolsForStack: but the frame addresses (NSNumber), aligned with
   it and already adjusted to point at the call (use index 0 with them). */
- (NSArray *) addressesForStack: (uint32_t)stack;

/* Counts display-frame entries across distinct stacks referenced by recorded
   samples/allocations/refcounts/I/O/leaks/zombies. Repeated PCs in different
   stacks count again; unused definitions and transparent agent frames do not.
   Also returns separately labelled CPU-sample-weighted totals (no wall weight).
   Keys: frames, unresolved, stacks, modules (path/frames/unresolved),
   with symbolHint on unresolved module rows (guidance, not a diagnosis),
   cpuFrames, cpuUnresolved, cpuSampleWeight. This resolves symbols lazily. */
- (NSDictionary *) resolutionSummary;

/* "file.m:42", innermost inline location, or nil. Persistent per-image
   addr2line sessions; cached by image identity, local file stamp and offset.
   index > 0 adjusts a raw caller return PC by -1. Stack symbols and
   addressesForStack already carry adjusted PCs: use index:0 for those,
   including synthetic inline frames. */
- (NSString *) sourceLocationForFrame: (uint64_t)address index: (NSUInteger)index;
/* For text output: the location above, or a label saying why there is
   none (see +sourceLabelForLocation:).  Never nil. */
- (NSString *) sourceLocationOrLabelForFrame: (uint64_t)address index: (NSUInteger)index;

/* Forget caches after the process' images or methods changed. */
- (void) invalidate;

/* Address -> display name for every frame of every stack, including fallback
   address labels, for embedding a portable snapshot in the trace bundle. */
- (NSDictionary *) symbolTableForAllStacks;
/* Identity-bound v2 snapshot, or a legacy flat map for ID-less traces. */
- (NSDictionary *) symbolSnapshotForAllStacks;

/* Parse the final :line component, preserving Windows drive colons.
   Returns nil for unavailable/malformed locations. Directory mappings are
   applied by longest whole-directory prefix, with slash normalization. */
+ (NSDictionary *) sourceFileAndLine: (NSString *)location mappings: (NSDictionary *)mappings;
/* Display text for an addr2line location: "file.m:42" when it has a line;
   "[file.m: no line number]" when the debug info names the file but gives
   line 0 (DWARF's "no source line", common in optimized code the compiler
   merged or generated) or "?"; otherwise "[source unavailable]". */
+ (NSString *) sourceLabelForLocation: (NSString *)location;

+ (BOOL) isSystemLibraryPath: (NSString *)path;
+ (NSString *) executableSearchPathInEnvironment: (NSDictionary *)environment;
/* Local ELF diagnostics. ID mismatches refuse; ID-less debuglink uses CRC32. */
+ (NSData *) buildIDForImageAtPath: (NSString *)path;
+ (NSString *) matchingDebugFileForImageAtPath: (NSString *)path;

+ (NSString *) addr2linePath;   /* nil when no addr2line is installed */
/* The search behind addr2linePath, for this program's executable path
   (/proc/self/exe on Linux) and environment.  On Linux: GSP_ADDR2LINE
   when absolute; else the llvm-addr2line a relocatable package ships
   (bundledAddr2lineCandidatesForExecutable:), then the host's
   llvm-addr2line, newest version first, then binutils addr2line.  */
+ (NSString *) addr2linePathForExecutable: (NSString *)executable
                              environment: (NSDictionary *)environment;
+ (NSArray *) bundledAddr2lineCandidatesForExecutable: (NSString *)executable;
+ (NSString *) prettyObjCName: (NSString *)elfName;
+ (NSString *) demangle: (NSString *)name;

@end
