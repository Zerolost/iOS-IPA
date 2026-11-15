#define DIRECTCLIENT_TOOL_TEST
#define DIRECTCLIENT_WIRE_TEST
#define main dc_wire_main
#include "../Sources/DirectClient.m"
#undef main

DCToolTracker *dc_create(void) {
  DCToolTracker *tracker = calloc(1,sizeof(*tracker));
  if (tracker) tracker->active = -1;
  return tracker;
}
void dc_destroy(DCToolTracker *tracker) { DCToolClear(tracker); free(tracker); }
int dc_feed(DCToolTracker *tracker, const uint8_t *bytes, size_t length, DCObjectValidator object) {
  DCToolDelta delta;
  return DCToolDecode(bytes,length,&delta) && DCToolFeed(tracker,&delta,object);
}
int dc_validate(DCToolTracker *tracker, DCObjectValidator object) { return DCToolValidate(tracker,object); }
size_t dc_count(DCToolTracker *tracker) { return tracker->count; }
const char *dc_id(DCToolTracker *tracker, size_t index) { return tracker->calls[index].id; }
const char *dc_name(DCToolTracker *tracker, size_t index) { return tracker->calls[index].name; }
const uint8_t *dc_args(DCToolTracker *tracker, size_t index) { return tracker->calls[index].arguments; }
size_t dc_length(DCToolTracker *tracker, size_t index) { return tracker->calls[index].length; }
