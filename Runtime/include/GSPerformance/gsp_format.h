/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* gsp_format.h - on-disk layout of Performance Dashboard event streams.

   A trace is a directory bundle (Foo.gstrace/) holding an Info.plist written
   by the recorder and one event stream per traced process
   (events-<pid>.bin).  A stream is a gsp_file_header followed by records.
   Every record starts with a gsp_record header; `size` is the total record
   length including the header, always a multiple of 8.

   Records are not globally time ordered: each thread writes into its own
   buffers, which are flushed independently.  Readers must make two passes
   (definitions such as strings and stacks may appear after their uses) and
   sort by time where order matters.

   Stack frames: frames[0] is the interrupted PC (for samples) or the first
   caller outside the agent (for allocation stacks); every later frame is a
   return address.  Symbolicate return addresses as (address - 1).

   This header is shared by the C runtime, the privileged helper and the
   Objective-C reader.  It must stay plain C.  */

#ifndef GSP_FORMAT_H
#define GSP_FORMAT_H

#include <stdint.h>

#define GSP_MAGIC "GSPTRACE"
#define GSP_FORMAT_VERSION 1

typedef struct gsp_file_header
{
  char magic[8];              /* "GSPTRACE" */
  uint32_t version;           /* GSP_FORMAT_VERSION */
  uint32_t header_size;       /* sizeof(gsp_file_header) */
  uint32_t pid;
  uint32_t ppid;
  uint64_t start_ns;          /* CLOCK_MONOTONIC at stream start */
  uint64_t start_realtime_ns; /* CLOCK_REALTIME at the same moment */
  uint32_t pointer_size;
  uint32_t flags;             /* GSP_STREAM_* */
  uint32_t sample_interval_us;
  uint32_t wall_interval_us;
  char exe[256];              /* resolved executable path */
  /* Optional v1 header suffix. Absent in original 312-byte headers. */
  uint32_t thread_state_interval_us; /* 0 = not recorded; nominal poll cadence */
  uint32_t blocked_unwind_budget; /* new walks/pass when BLOCKED_BUDGET is set */
} gsp_file_header;

#define GSP_FILE_HEADER_V1_SIZE 312u

enum
{
  GSP_STREAM_FROM_AGENT = 1 << 0,   /* in-process agent */
  GSP_STREAM_FROM_PERF = 1 << 1,    /* privileged perf_event helper */
  GSP_STREAM_KERNEL_FRAMES = 1 << 2, /* samples may contain kernel frames */
  GSP_STREAM_BLOCKED_STACKS = 1 << 3, /* blocked wall samples, including partial leaves */
  GSP_STREAM_BLOCKED_BUDGET = 1 << 4, /* header budget is recorded, including zero */
  GSP_STREAM_ALLOCATOR_FALLBACK = 1 << 5, /* SAMPLE records may set GSP_FRAMES_FP_FALLBACK */
  GSP_STREAM_LR_CALLER = 1 << 6, /* SAMPLE records may set GSP_FRAMES_LR_CALLER */
  GSP_STREAM_SAMPLE_ATTRIBUTION = 1 << 7 /* authoritative CPU sample attribution */
};

typedef struct gsp_record
{
  uint16_t type;
  uint16_t flags;
  uint32_t size;
  uint64_t time;  /* CLOCK_MONOTONIC nanoseconds */
  uint32_t tid;
  uint32_t aux;   /* type specific, see below */
} gsp_record;

enum gsp_record_type
{
  GSP_REC_PAD = 0,
  GSP_REC_STRING = 1,       /* aux = string id; payload = NUL-terminated UTF-8 */
  GSP_REC_THREAD = 2,       /* aux = GSP_THREAD_*; payload = name (may be empty) */
  GSP_REC_THREAD_END = 3,
  GSP_REC_IMAGE = 4,        /* gsp_image_payload + path */
  GSP_REC_SAMPLE = 5,       /* aux = GSP_SAMPLE_*; gsp_frames_payload */
  GSP_REC_STACK = 6,        /* aux = stack id; gsp_frames_payload */
  GSP_REC_ALLOC = 7,        /* gsp_alloc_payload */
  GSP_REC_FREE = 8,         /* gsp_free_payload */
  GSP_REC_OBJC_TAG = 9,     /* gsp_tag_payload: block at addr is an instance */
  GSP_REC_REFCOUNT = 10,    /* aux = GSP_RC_*; gsp_refcount_payload */
  GSP_REC_SIGNPOST = 11,    /* aux = GSP_SIGNPOST_*; gsp_signpost_payload */
  GSP_REC_LEAK_BEGIN = 12,  /* gsp_leak_summary_payload (live blocks) */
  GSP_REC_LEAK = 13,        /* gsp_leak_payload */
  GSP_REC_LEAK_END = 14,    /* gsp_leak_summary_payload (leaked blocks) */
  GSP_REC_METHOD = 15,      /* gsp_method_payload + "-[Class selector]" */
  GSP_REC_ZOMBIE = 16,      /* gsp_zombie_payload */
  GSP_REC_DROPPED = 17,     /* aux = record type dropped; payload u64 count */
  GSP_REC_END = 18,         /* stream finished cleanly */
  GSP_REC_LOG = 19,         /* aux = level; gsp_signpost_payload (name unused) */
  GSP_REC_MARK = 20,        /* aux = GSP_MARK_*; payload = optional text */
  GSP_REC_IO = 21,          /* aux = GSP_IO_*; gsp_io_payload (time = start) */
  GSP_REC_DIAGNOSTIC = 22,  /* aux = GSP_DIAGNOSTIC_*; NUL-terminated text */
  GSP_REC_THREAD_STATE = 23, /* aux = proc state character, or GSP_STATE_* */
  GSP_REC_BLOCKED_SAMPLE = 24, /* gsp_blocked_payload; stack ID, elapsed ns */
  GSP_REC_THREAD_NAME = 25, /* tid renamed; payload = new name (NUL-terminated).
                               Readers before v0.1.11 skip it and keep the
                               name from the thread's GSP_REC_THREAD. */
  GSP_REC_SELECTOR_REF = 26,   /* gsp_selector_ref_payload (v0.1.18+) */
  GSP_REC_SELECTOR_IMAGE = 27, /* gsp_selector_image_payload + spans (v0.1.18+) */
  GSP_REC_TYPE_COUNT
};

enum
{
  GSP_DIAGNOSTIC_LEAK_SCAN_UNAVAILABLE = 1,
  GSP_DIAGNOSTIC_UNWIND_LIMITED = 2,
  GSP_DIAGNOSTIC_THREAD_STATES_UNAVAILABLE = 3,
  GSP_DIAGNOSTIC_BLOCKED_STACKS_UNAVAILABLE = 4,
  GSP_DIAGNOSTIC_BLOCKED_BUDGET = 5,
  GSP_DIAGNOSTIC_SANITIZER_RUNTIME = 6, /* allocation instruments disabled */
  GSP_DIAGNOSTIC_METHOD_DUMP_PARTIAL = 7 /* method tables skipped while changing */
};

/* State observations are batches of actual polls, never elapsed-time weights.
   time = last poll, first_ns = first poll in this batch. Change records are
   immediate; unchanged polls are flushed at least once a second and at stop.
   Missing proc data is '?' (included in the denominator); exited is 'X',
   with zero polls. R means running OR runnable, not measured CPU time. */
enum { GSP_STATE_UNKNOWN = '?', GSP_STATE_EXITED = 'X' };
typedef struct gsp_thread_state_payload
{
  uint64_t first_ns;
  uint32_t polls;
  uint32_t reserved;
} gsp_thread_state_payload;

enum { GSP_THREAD_MAIN = 1, GSP_THREAD_INTERNAL = 2 };

enum
{
  GSP_SAMPLE_CPU = 1,   /* thread CPU-time timer: thread was running */
  GSP_SAMPLE_WALL = 2,  /* wall-clock timer: thread state unknown */
  GSP_SAMPLE_PERF = 3,  /* perf_event cpu-clock sample */
  GSP_SAMPLE_BLOCKED = 4 /* writer observed S/D; separate from main wall/Hangs */
};

static inline int
gsp_sample_is_cpu(unsigned kind)
{
  return kind == GSP_SAMPLE_CPU || kind == GSP_SAMPLE_PERF;
}

/* This record does not change old sample semantics or header size. Unknown
   v1 record types remain skippable by old readers. */
enum { GSP_BLOCKED_FULL = 1 << 8, GSP_BLOCKED_PARTIAL = 1 << 9 };
enum
{
  GSP_WAIT_UNKNOWN, GSP_WAIT_POLL, GSP_WAIT_SELECT, GSP_WAIT_EPOLL,
  GSP_WAIT_SLEEP, GSP_WAIT_COND, GSP_WAIT_MUTEX, GSP_WAIT_SEM,
  GSP_WAIT_READ, GSP_WAIT_RECV, GSP_WAIT_ACCEPT, GSP_WAIT_CONNECT, GSP_WAIT_CHILD
};
typedef struct gsp_blocked_payload
{
  uint64_t duration_ns; /* actual per-thread interval, capped at 40ms */
  uint32_t stack;       /* agent stack ID; partial stacks contain at most one PC */
  uint32_t flags;       /* FULL xor PARTIAL; FULL may also carry GSP_FRAMES_TRUNCATED */
  uint32_t wait_kind;   /* GSP_WAIT_* */
  int32_t syscall_nr;   /* partial leaf only, -1 if unavailable; no arguments */
} gsp_blocked_payload;

/* FP_FALLBACK (v0.1.10): a signal sample that interrupted the allocator, so
   DWARF unwinding was skipped for the frame-pointer walk. Streams that can
   set it carry GSP_STREAM_ALLOCATOR_FALLBACK.
   LR_CALLER (v0.1.15): an AArch64 frame-pointer sample whose frame 1 is the
   interrupted function's link register, not a frame-record return slot.
   Readers drop that frame when it lies in frame 0's own function. Streams
   that can set it carry GSP_STREAM_LR_CALLER. */
enum
{
  GSP_FRAMES_TRUNCATED = 1,
  GSP_FRAMES_KERNEL_SPLIT = 2,
  GSP_FRAMES_FP_FALLBACK = 4,
  GSP_FRAMES_LR_CALLER = 8,
  /* v0.1.20: CPU SAMPLE records only, gated by SAMPLE_ATTRIBUTION.
     Mutually exclusive. These classify the sample, not an address or a
     shared event stack. The original frames remain in the stream. */
  GSP_FRAMES_RECORDING_OVERHEAD = 16,
  GSP_FRAMES_REAL_CALL = 32
};

enum { GSP_RC_RETAIN = 1, GSP_RC_RELEASE = 2, GSP_RC_AUTORELEASE = 3 };

enum
{
  GSP_SIGNPOST_EVENT = 0,
  GSP_SIGNPOST_BEGIN = 1,
  GSP_SIGNPOST_END = 2
};

enum { GSP_MARK_START = 1, GSP_MARK_STOP_REQUESTED = 2, GSP_MARK_USER = 3 };

/* File and network operations (File Activity and Network instruments). */
enum
{
  GSP_IO_OPEN = 1,      /* fd = result; name = path */
  GSP_IO_CLOSE = 2,
  GSP_IO_READ = 3,      /* read, pread, readv, fread */
  GSP_IO_WRITE = 4,     /* write, pwrite, writev, fwrite */
  GSP_IO_SYNC = 5,      /* fsync, fdatasync */
  GSP_IO_CONNECT = 6,   /* name = peer address */
  GSP_IO_ACCEPT = 7,    /* fd = new socket; name = peer address */
  GSP_IO_SEND = 8,      /* send, sendto, sendmsg */
  GSP_IO_RECV = 9       /* recv, recvfrom, recvmsg */
};

typedef struct gsp_io_payload
{
  int64_t result;      /* bytes, new fd, 0, or -errno */
  uint64_t duration;   /* ns */
  int32_t fd;
  uint32_t name;       /* string id: path or peer, 0 if none */
  uint32_t stack;
  uint32_t flags;      /* open flags; GSP_IO_SOCKET on socket closes */
} gsp_io_payload;

#define GSP_IO_SOCKET 0x80000000u

typedef struct gsp_image_payload
{
  uint64_t base;   /* load bias: runtime address = base + ELF vaddr */
  uint64_t start;  /* lowest mapped executable address */
  uint64_t end;    /* highest mapped executable address (exclusive) */
  /* Followed by NUL-terminated path. When aux has GSP_IMAGE_BUILD_ID_AUX,
     the bytes immediately after the path NUL contain gsp_image_build_id
     and length raw GNU build-ID bytes. Old readers ignore the suffix. */
} gsp_image_payload;

#define GSP_IMAGE_BUILD_ID_AUX UINT32_C(0x80000000)
#define GSP_IMAGE_BUILD_ID_MAGIC UINT32_C(0x44495347) /* GSID, little endian */
#define GSP_IMAGE_BUILD_ID_MAX 64

typedef struct gsp_image_build_id
{
  uint32_t magic;
  uint16_t version;   /* 1 */
  uint16_t length;    /* 1..GSP_IMAGE_BUILD_ID_MAX, excludes header */
} gsp_image_build_id;

typedef struct gsp_frames_payload
{
  uint32_t count;
  uint16_t kernel_count; /* leading frames that are kernel addresses */
  uint16_t weight;       /* samples represented (timer overruns + 1); 0 = 1 */
  /* followed by count uint64_t frames */
} gsp_frames_payload;

typedef struct gsp_alloc_payload
{
  uint64_t address;
  uint64_t size;
  uint32_t stack;     /* stack id, 0 = unknown */
  uint32_t category;  /* string id of class name, 0 = plain malloc */
  uint64_t old_address; /* realloc: previous block, otherwise 0 */
} gsp_alloc_payload;

typedef struct gsp_free_payload
{
  uint64_t address;
  uint32_t stack;
  uint32_t reserved;
} gsp_free_payload;

typedef struct gsp_tag_payload
{
  uint64_t address;
  uint32_t class_name; /* string id */
  uint32_t stack;
} gsp_tag_payload;

typedef struct gsp_refcount_payload
{
  uint64_t address;
  uint32_t stack;
  int32_t refcount;    /* retain count after the operation, -1 unknown */
} gsp_refcount_payload;

typedef struct gsp_signpost_payload
{
  uint64_t signpost_id;
  uint32_t subsystem;  /* string ids */
  uint32_t category;
  uint32_t name;
  uint32_t message_length;
  /* followed by message bytes and a NUL */
} gsp_signpost_payload;

typedef struct gsp_leak_summary_payload
{
  uint64_t count;
  uint64_t bytes;
  uint64_t duration_us;
} gsp_leak_summary_payload;

typedef struct gsp_leak_payload
{
  uint64_t address;
  uint64_t size;
  uint32_t stack;
  uint32_t class_name;
  uint32_t snapshot;  /* snapshot ordinal within the stream */
  uint32_t reserved;
} gsp_leak_payload;

typedef struct gsp_method_payload
{
  uint64_t imp;
  /* followed by NUL-terminated "-[Class selector]" */
} gsp_method_payload;

typedef struct gsp_zombie_payload
{
  uint64_t address;
  uint32_t class_name;
  uint32_t selector;
  uint32_t stack;
  uint32_t reserved;
} gsp_zombie_payload;

/* Compiled method names without the runtime's selector table (v0.1.18+).

   A SELECTOR_REF names one compiled method by where its selector entry
   lives, not by its name: the IMP, the image (a SELECTOR_IMAGE handle in the
   same stream) and the entry's image-relative virtual address in that
   image's __objc_selectors section.  The recorder resolves the name from
   the image file on disk, after checking its build ID, and keeps the names
   it found in the trace (selector-names.bin) so a moved trace keeps them.
   GSP_REC_METHOD keeps its bytes and meaning; old readers skip both new
   types as unknown records, so they show these methods as addresses.

   All fields are little endian, as the rest of the stream.  The records'
   own schema and size fields come first, so a reader refuses a payload of
   an unknown schema or a truncated one without guessing.

   gsp_selector_ref_payload, 40 bytes:
     0  u16 schema (1)      2  u16 flags (0)       4  u32 payload_bytes (40)
     8  u64 imp            16  u64 image (handle)  24  u64 selector_offset
    32  u32 class_name (STRING id, 0 = unknown)    36  u8 prefix ('-' or '+')
    37  u8 reserved[3] (0)

   gsp_selector_image_payload, 120 bytes, then span_count spans of 24 bytes;
   payload_bytes = 120 + 24 * span_count:
     0  u16 schema (1)      2  u16 flags (0)       4  u32 payload_bytes
     8  u64 image (handle, unique in the stream, never 0)
    16  u64 load_generation (the loader's add count when indexed)
    24  u64 load_bias      32  u64 selectors_vaddr 40  u64 selectors_bytes
    48  u16 machine (ELF e_machine)                50  u16 build_id_length (1..64)
    52  u32 span_count (1..16)                     56  u8 build_id[64], zero padded
   gsp_selector_span, 24 bytes:
     0  u64 vaddr           8  u64 memory_bytes   16  u32 flags (PF_*)  20  u32 reserved (0)

   An image without a build ID gets no SELECTOR_IMAGE, and its methods no
   SELECTOR_REF: their names are withheld, as before, with a diagnostic.  */
#define GSP_SELECTOR_SCHEMA 1
#define GSP_SELECTOR_SPANS_MAX 16

typedef struct gsp_selector_ref_payload
{
  uint16_t schema;
  uint16_t flags;
  uint32_t payload_bytes;
  uint64_t imp;
  uint64_t image;
  uint64_t selector_offset;
  uint32_t class_name;
  uint8_t prefix;
  uint8_t reserved[3];
} gsp_selector_ref_payload;

typedef struct gsp_selector_span
{
  uint64_t vaddr;
  uint64_t memory_bytes;
  uint32_t flags;
  uint32_t reserved;
} gsp_selector_span;

typedef struct gsp_selector_image_payload
{
  uint16_t schema;
  uint16_t flags;
  uint32_t payload_bytes;
  uint64_t image;
  uint64_t load_generation;
  uint64_t load_bias;
  uint64_t selectors_vaddr;
  uint64_t selectors_bytes;
  uint16_t machine;
  uint16_t build_id_length;
  uint32_t span_count;
  uint8_t build_id[64];
  /* followed by span_count gsp_selector_span */
} gsp_selector_image_payload;

#if defined(__cplusplus)
#  define GSP_FORMAT_STATIC_ASSERT static_assert
#else
#  define GSP_FORMAT_STATIC_ASSERT _Static_assert
#endif
GSP_FORMAT_STATIC_ASSERT(sizeof(gsp_selector_ref_payload) == 40, "selector ref layout");
GSP_FORMAT_STATIC_ASSERT(sizeof(gsp_selector_span) == 24, "selector span layout");
GSP_FORMAT_STATIC_ASSERT(sizeof(gsp_selector_image_payload) == 120, "selector image layout");

#define GSP_RECORD_ALIGN(n) (((n) + 7u) & ~7u)

#endif
