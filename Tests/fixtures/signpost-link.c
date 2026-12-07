/* signpost-link - libgsperf linked (-lgsperf) or resolved at run time
   (-DGSP_SIGNPOST_DYNAMIC=1, no link dependency).  Emits 3 "Request"
   intervals with the route as the message, a "Checkpoint" event and one
   os_log line, then prints what it resolved.  Exit 0 either way.  */

#include <os/signpost.h>
#include <stdio.h>

int
main(void)
{
  static const char *routes[] = { "/json", "/db", "/plaintext" };
  bool prepared = gsp_signpost_prepare();
  os_log_t log = os_log_create("org.gnustep.pd.linkcheck", OS_LOG_CATEGORY_POINTS_OF_INTEREST);
  for (int i = 0; i < 3; i++)
    {
      os_signpost_id_t spid = os_signpost_id_generate(log);
      os_signpost_interval_begin(log, spid, "Request", "%s", routes[i]);
      os_signpost_interval_end(log, spid, "Request");
    }
  os_signpost_event_emit(log, OS_SIGNPOST_ID_EXCLUSIVE, "Checkpoint");
  os_log(OS_LOG_DEFAULT, "signpost-link done");
  printf("signpost-link: prepared=%d recording=%d\n", prepared, gsp_is_recording());
  return 0;
}
