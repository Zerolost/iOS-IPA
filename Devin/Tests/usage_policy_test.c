#define DIRECTCLIENT_WIRE_TEST
#define DIRECTCLIENT_USAGE_TEST
#define main dc_wire_main
#include "../Sources/DirectClient.m"
#undef main
#define USAGESTORE_CORE_TEST
#include "../Sources/UsageStore.m"
#include <assert.h>
#include <stdio.h>

int main(void) {
  DCUsage usage = {0};
  const uint8_t full[] = {0x3a,8,0x10,11,0x18,13,0x20,17,0x28,19};
  uint64_t prompt = 0, total = 0;
  assert(DCUsageResponse(full,sizeof(full),&usage));
  assert(usage.present == 15 && DCUsageTotals(&usage,&prompt,&total));
  assert(prompt == 47 && total == 60);
  assert(DCUsageResponse(full,sizeof(full),&usage));
  assert(DCUsageTotals(&usage,&prompt,&total) && total == 60);
  const uint8_t zero[] = {0x3a,2,0x10,0};
  assert(DCUsageResponse(zero,sizeof(zero),&usage));
  assert(usage.tokens[0] == 11);
  DCUsage fresh = {0};
  assert(DCUsageResponse(zero,sizeof(zero),&fresh));
  assert(fresh.present == 1 && fresh.tokens[0] == 0);
  const uint8_t repeated[] = {0x3a,2,0x10,2,0x3a,2,0x10,0,0x3a,2,0x18,3};
  fresh = (DCUsage){0};
  assert(DCUsageResponse(repeated,sizeof(repeated),&fresh));
  assert(fresh.present == 3 && fresh.tokens[0] == 0 && fresh.tokens[1] == 3);
  const uint8_t malformed[] = {0x3a,2,0x10,0x80};
  assert(!DCUsageResponse(malformed,sizeof(malformed),&usage));
  assert(usage.tokens[0] == 11);
  const uint8_t unknown[] = {0x18,33};
  fresh = (DCUsage){0};
  assert(DCUsageResponse(unknown,sizeof(unknown),&fresh));
  assert(!fresh.present);
  fresh.tokens[0] = INT64_MAX;
  fresh.tokens[3] = 1;
  assert(!DCUsageTotals(&fresh,&prompt,&total));
  USCounter counter = {0};
  uint64_t tokens[6] = {47,13,60,19,17,0};
  USApply(&counter,tokens,31,0,1,0.125);
  USApply(&counter,tokens,31,2,0,0.250);
  assert(counter.requests == 2 && counter.successes == 1 && counter.failures == 1);
  assert(counter.duration == 375 && counter.tokens[0][2] == 60);
  assert(counter.observations[0][5] == 0 && counter.sources[2] == 1);
  USApply(&counter,tokens,31,1,1,0);
  assert(counter.tokens[1][2] == 60 && counter.tokens[0][2] == 60);
  assert(USAdd(INT64_MAX,1) == INT64_MAX);
  assert(USDuration(NAN) == 0 && USDuration(INFINITY) == 0);
  puts("PASS: production usage snapshots, zero/unknown, merge, overflow and counter separation");
  return 0;
}
