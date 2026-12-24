/* httpish - a small multi-threaded GNUstep request server and its own load,
   standing in for an Arlen-shaped server profile.  Synthetic data only.

   Worker threads ("http-worker-N") share one listening socket on 127.0.0.1,
   accept connections and serve one request each:
     /json  CPU: build a dictionary and serialize it with NSJSONSerialization
     /db    a lock-guarded "database": a 2 ms query under one shared lock
     /file  write and read back a temporary file, one set per worker
   Load threads ("load-client-N") send requests round robin until the time
   is up, then the server stops, waits for every worker and load thread to
   finish (so a request still in flight at the stop is counted), and prints
   per-route counts and latencies.

   httpish [seconds] [workers] [clients]   (default 3 6 8)
   HTTPISH_SIGNPOSTS=1 adds one "Request" interval per request (category
   PointsOfInterest, message = route) so a profile can split by request.
   HTTPISH_DB_US sets the /db "query" time in microseconds (default 2000),
   to make one route slower for comparisons.  HTTPISH_SCRATCH_REPORT=1
   prints, for each worker that served /file, the scratch-file prefix it
   used ("scratch: http-worker-N r-N- <count>"), so a check can see that no
   two workers write the same files.  HTTPISH_GROWTH_KB=N makes every /json
   request keep N KiB in a process-wide page cache that nothing evicts, all
   from one call site (cache_list_page), the way an unpaged list route that
   memoizes its rows grows a server by a fixed amount per request.  The
   memory stays reachable, so it is growth, not a leak; the summary adds a
   "growth: <bytes> kept by <n> /json requests" line.  */
#import <Foundation/Foundation.h>
#include <os/signpost.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int listenFD;
static uint16_t port;
static atomic_bool stopping;
static atomic_int running;   /* worker and load threads not yet finished */
static NSLock *database;
static os_log_t requests;
static BOOL signposts;
static useconds_t queryMicroseconds = 2000;
static NSString *scratch;
static const char *routes[] = { "/json", "/db", "/file" };
static atomic_ullong served[3], totalNS[3];
static size_t growthBytes;              /* HTTPISH_GROWTH_KB, in bytes */
static pthread_mutex_t pageCacheLock = PTHREAD_MUTEX_INITIALIZER;
static void **pageCache;
static size_t pageCacheCount, pageCacheCapacity;
static atomic_ullong pageCacheBytes;

/* Each worker reads back only what it wrote: a file shared between workers
   can be truncated by one worker's write while another reads it.  */
enum { MAX_WORKERS = 64 };
static _Thread_local int workerIndex;
static atomic_int fileRequests[MAX_WORKERS];
static char filePrefix[MAX_WORKERS][16];   /* what read_file named, per worker */

static uint64_t
now_ns(void)
{
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

__attribute__((noinline)) static NSData *
render_json(int seed)
{
  NSMutableArray *rows = [NSMutableArray array];
  for (int i = 0; i < 200; i++)
    [rows addObject: @{ @"id": @(seed * 1000 + i), @"name": [NSString stringWithFormat: @"well-%d", i],
                        @"rate": @(i * 1.5), @"tags": @[ @"a", @"b", @(i % 7) ] }];
  return [NSJSONSerialization dataWithJSONObject: @{ @"rows": rows, @"seed": @(seed) } options: 0 error: NULL];
}

/* The growth under test: one allocation per /json request, kept for the
   life of the process.  The cache's own index array grows too, but by
   doubling, so its live bytes are a few percent of the pages'.  */
__attribute__((noinline)) static void
cache_list_page(int seed, NSData *body)
{
  char *page = malloc(growthBytes);
  if (!page)
    return;
  size_t n = [body length] < growthBytes ? [body length] : growthBytes;
  memcpy(page, [body bytes], n);
  memset(page + n, seed & 0xff, growthBytes - n);
  pthread_mutex_lock(&pageCacheLock);
  if (pageCacheCount == pageCacheCapacity)
    {
      size_t capacity = pageCacheCapacity ? pageCacheCapacity * 2 : 64;
      void **grown = realloc(pageCache, capacity * sizeof *grown);
      if (!grown)
        {
          pthread_mutex_unlock(&pageCacheLock);
          free(page);
          return;
        }
      pageCache = grown;
      pageCacheCapacity = capacity;
    }
  pageCache[pageCacheCount++] = page;
  pthread_mutex_unlock(&pageCacheLock);
  atomic_fetch_add(&pageCacheBytes, growthBytes);
}

__attribute__((noinline)) static NSData *
query_database(int seed)
{
  [database lock];
  usleep(queryMicroseconds);   /* the "query": every /db request serializes here */
  NSString *row = [NSString stringWithFormat: @"{\"seed\":%d}", seed];
  [database unlock];
  return [row dataUsingEncoding: NSUTF8StringEncoding];
}

__attribute__((noinline)) static NSData *
read_file(int seed)
{
  char prefix[16];
  snprintf(prefix, sizeof prefix, "r-%d-", workerIndex);
  NSString *path = [scratch stringByAppendingPathComponent:
    [NSString stringWithFormat: @"%s%d.txt", prefix, seed % 8]];
  memcpy(filePrefix[workerIndex], prefix, sizeof prefix);
  atomic_fetch_add(&fileRequests[workerIndex], 1);
  NSMutableData *body = [NSMutableData dataWithLength: 64 * 1024];
  memset([body mutableBytes], 'x', [body length]);
  [body writeToFile: path atomically: NO];
  return [NSData dataWithContentsOfFile: path];
}

static void
serve(int fd)
{
  char request[256];
  ssize_t n = recv(fd, request, sizeof request - 1, 0);
  if (n <= 0)
    return;
  request[n] = 0;
  int route = strstr(request, " /db") ? 1 : strstr(request, " /file") ? 2 : 0;
  int seed = atoi(strchr(request, '?') ? strchr(request, '?') + 1 : "0");
  uint64_t start = now_ns();
  os_signpost_id_t spid = OS_SIGNPOST_ID_NULL;
  if (signposts)
    {
      spid = os_signpost_id_generate(requests);
      os_signpost_interval_begin(requests, spid, "Request", "%s", routes[route]);
    }
  NSData *body;
  @autoreleasepool
    {
      body = route == 1 ? query_database(seed) : route == 2 ? read_file(seed) : render_json(seed);
      if (route == 0 && growthBytes)
        cache_list_page(seed, body);
      char header[128];
      int h = snprintf(header, sizeof header, "HTTP/1.0 200 OK\r\nContent-Length: %lu\r\n\r\n",
                       (unsigned long)[body length]);
      send(fd, header, (size_t)h, MSG_NOSIGNAL);
      send(fd, [body bytes], [body length], MSG_NOSIGNAL);
    }
  if (signposts)
    os_signpost_interval_end(requests, spid, "Request", "%s", routes[route]);
  atomic_fetch_add(&served[route], 1);
  atomic_fetch_add(&totalNS[route], now_ns() - start);
}

@interface Worker : NSObject
@end
@implementation Worker
- (void) run: (NSNumber *)index
{
  workerIndex = [index intValue];
  while (!atomic_load(&stopping))
    {
      int fd = accept(listenFD, NULL, NULL);   /* idle workers block here */
      if (fd < 0)
        continue;
      serve(fd);
      close(fd);
    }
  atomic_fetch_sub(&running, 1);
}
- (void) load: (NSNumber *)client
{
  int i = [client intValue] * 100000;
  while (!atomic_load(&stopping))
    {
      int fd = socket(AF_INET, SOCK_STREAM, 0);
      struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(port) };
      a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
      if (connect(fd, (struct sockaddr *)&a, sizeof a) == 0)
        {
          char line[64];
          int len = snprintf(line, sizeof line, "GET %s?%d HTTP/1.0\r\n\r\n", routes[i % 3], i);
          send(fd, line, (size_t)len, MSG_NOSIGNAL);
          char sink[4096];
          while (recv(fd, sink, sizeof sink, 0) > 0)
            ;
        }
      close(fd);
      i++;
    }
  atomic_fetch_sub(&running, 1);
}
@end

int
main(int argc, char **argv)
{
  @autoreleasepool
    {
      double seconds = argc > 1 ? atof(argv[1]) : 3;
      int workers = argc > 2 ? atoi(argv[2]) : 6, clients = argc > 3 ? atoi(argv[3]) : 8;
      if (workers < 1 || workers > MAX_WORKERS)
        { fprintf(stderr, "httpish: workers must be 1 to %d\n", MAX_WORKERS); return 2; }
      signposts = getenv("HTTPISH_SIGNPOSTS") && atoi(getenv("HTTPISH_SIGNPOSTS"));
      if (getenv("HTTPISH_DB_US"))
        queryMicroseconds = (useconds_t)atoi(getenv("HTTPISH_DB_US"));
      if (getenv("HTTPISH_GROWTH_KB"))
        growthBytes = (size_t)strtoul(getenv("HTTPISH_GROWTH_KB"), NULL, 10) * 1024;
      requests = os_log_create("org.gnustep.httpish", OS_LOG_CATEGORY_POINTS_OF_INTEREST);
      database = [NSLock new];
      scratch = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat: @"httpish-%d", getpid()]];
      [[NSFileManager defaultManager] createDirectoryAtPath: scratch
        withIntermediateDirectories: YES attributes: nil error: NULL];

      listenFD = socket(AF_INET, SOCK_STREAM, 0);
      int one = 1;
      setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
      struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = 0 };
      a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
      socklen_t len = sizeof a;
      if (bind(listenFD, (struct sockaddr *)&a, sizeof a) || listen(listenFD, 128)
          || getsockname(listenFD, (struct sockaddr *)&a, &len))
        { perror("httpish: listen"); return 1; }
      port = ntohs(a.sin_port);

      Worker *w = [Worker new];
      NSMutableArray *threads = [NSMutableArray array];
      for (int k = 0; k < workers; k++)
        {
          NSThread *t = [[NSThread alloc] initWithTarget: w selector: @selector(run:) object: @(k)];
          [t setName: [NSString stringWithFormat: @"http-worker-%d", k]];
          [threads addObject: t];
          atomic_fetch_add(&running, 1);
          [t start];
        }
      for (int k = 0; k < clients; k++)
        {
          NSThread *t = [[NSThread alloc] initWithTarget: w selector: @selector(load:) object: @(k)];
          [t setName: [NSString stringWithFormat: @"load-client-%d", k]];
          atomic_fetch_add(&running, 1);
          [t start];
        }
      [NSThread sleepForTimeInterval: seconds];
      atomic_store(&stopping, true);
      shutdown(listenFD, SHUT_RDWR);   /* wake workers blocked in accept */
      close(listenFD);
      /* Count only after every thread has finished: a request in flight at
         the stop ends its signpost interval before it is counted.  The wait
         is bounded so a wedged thread cannot hang the fixture.  */
      uint64_t deadline = now_ns() + 10000000000ull;
      while (atomic_load(&running) > 0 && now_ns() < deadline)
        usleep(1000);
      if (atomic_load(&running) > 0)
        fprintf(stderr, "httpish: %d threads still running after 10 s; counts may be short\n",
                atomic_load(&running));
      for (int r = 0; r < 3; r++)
        {
          unsigned long long c = atomic_load(&served[r]);
          printf("%-6s %6llu requests, mean %.2f ms\n", routes[r], c,
                 c ? atomic_load(&totalNS[r]) / 1e6 / c : 0.0);
        }
      if (growthBytes)
        printf("growth: %llu bytes kept by %llu /json requests\n",
               (unsigned long long)atomic_load(&pageCacheBytes),
               (unsigned long long)atomic_load(&served[0]));
      if (getenv("HTTPISH_SCRATCH_REPORT") && atoi(getenv("HTTPISH_SCRATCH_REPORT")))
        for (int k = 0; k < workers; k++)
          if (atomic_load(&fileRequests[k]) > 0)
            printf("scratch: http-worker-%d %s %d\n", k, filePrefix[k], atomic_load(&fileRequests[k]));
      [[NSFileManager defaultManager] removeItemAtPath: scratch error: NULL];
    }
  return 0;
}
