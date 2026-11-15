#define DV_ACCOUNT_POLICY_TEST 1
#include "../Sources/AccountPool.m"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static APPolicy shared = {true, false, false, 0, 0, 0};
static unsigned active = 0;
static unsigned completed = 0;

static void *worker(void *arg) {
  (void)arg;
  for (unsigned i = 0; i < 10000; i++) {
    pthread_mutex_lock(&lock);
    if (APAvailable(shared, false, 100, 2, false)) {
      shared.inflight++;
      active++;
      assert(active <= 2);
      bool released = false;
      assert(APFinish(&shared, &released, true, 200, 0, 100, 0));
      assert(!APFinish(&shared, &released, false, 401, 16, 100, 0));
      active--;
      completed++;
    }
    pthread_mutex_unlock(&lock);
  }
  return NULL;
}

int main(void) {
  APPolicy p = {true, false, false, 0, 1000, 0};
  assert(APAvailable(p, false, 100, 1, false));
  p.enabled = false; assert(!APAvailable(p, false, 100, 1, false)); p.enabled = true;
  p.needsLogin = true; assert(!APAvailable(p, false, 100, 1, false)); p.needsLogin = false;
  assert(!APAvailable(p, true, 100, 1, false));
  p.inflight = 1; assert(!APAvailable(p, false, 100, 1, false));
  assert(APAvailable(p, false, 100, 2, false));
  assert(!APAvailable(p, false, 100, 2, true));
  p.inflight = 0; p.expiresAt = 130;
  assert(!APAvailable(p, false, 100, 1, false));
  p.expiresAt = 131; assert(APAvailable(p, false, 100, 1, false));
  p.cooldownUntil = 101; assert(!APAvailable(p, false, 100, 1, false));
  p.cooldownUntil = 100; assert(APAvailable(p, false, 100, 1, false));
  p.inflight = 1;
  bool released = false;
  assert(APFinish(&p, &released, false, 429, 8, 100, 0));
  assert(p.inflight == 0 && p.cooldownUntil == 160 && p.keepAliveBlocked);
  assert(!APAvailable(p, false, 160, 1, true));
  p.expiresAt = 1000;
  assert(APAvailable(p, false, 160, 1, false));
  assert(!APFinish(&p, &released, false, 401, 16, 160, 0));
  assert(!p.needsLogin);
  released = false;
  assert(APFinish(&p, &released, false, 401, 0, 160, 0));
  assert(p.needsLogin);
  p = (APPolicy){true, false, false, 1, 0, 0}; released = false;
  assert(APFinish(&p, &released, false, 200, 16, 100, 0) && p.needsLogin);
  p = (APPolicy){true, false, false, 1, 0, 0}; released = false;
  assert(APFinish(&p, &released, false, 403, 7, 100, 0));
  assert(!p.needsLogin && p.cooldownUntil == 0 && !p.keepAliveBlocked);
  assert(APAvailable(p, false, 100, 1, false));
  assert(!APAvailable(p, true, 100, 1, false));
  released = false; APFinish(&p, &released, false, 503, 0, 100, 0);
  assert(p.cooldownUntil == 115);
  released = false; APFinish(&p, &released, false, 429, 0, 100, NAN);
  assert(p.cooldownUntil == 160);
  released = false; APFinish(&p, &released, false, 429, 0, 100, 1e9);
  assert(p.cooldownUntil == 86500);
  p = (APPolicy){true, false, false, 1, 0, 0}; released = false;
  assert(APFinish(&p, &released, false, 499, 16, 100, 0));
  assert(p.inflight == 0 && !p.needsLogin && !p.keepAliveBlocked && p.cooldownUntil == 0);
  assert(!APKeepAliveAllowed(false, true, true, false, false, 1000, 0));
  assert(!APKeepAliveAllowed(true, false, true, false, false, 1000, 0));
  assert(!APKeepAliveAllowed(true, true, false, false, false, 1000, 0));
  assert(!APKeepAliveAllowed(true, true, true, false, true, 1000, 0));
  assert(!APKeepAliveAllowed(true, true, true, false, false, 299, 0));
  assert(APKeepAliveAllowed(true, true, true, false, false, 300, 0));
  assert(APKeepAliveAllowed(true, true, false, true, false, 300, 0));
  assert(!APKeepAliveAllowed(true, true, false, true, false, 599, 300));
  assert(APKeepAliveAllowed(true, true, false, true, false, 600, 300));
  unsigned cursor = 0;
  for (unsigned i = 0; i < 30; i++) {
    size_t selected = APNextIndex(cursor, 0, 3);
    assert(selected == i % 3);
    cursor = (unsigned)(selected + 1) % 3;
  }
  assert(APNextIndex(100, 2, 3) == 0);
  assert(APNextIndex(3, 0, 0) == 0);
  pthread_t threads[8];
  for (unsigned i = 0; i < 8; i++) assert(pthread_create(&threads[i], NULL, worker, NULL) == 0);
  for (unsigned i = 0; i < 8; i++) assert(pthread_join(threads[i], NULL) == 0);
  assert(shared.inflight == 0 && active == 0 && completed == 80000);
  puts("PASS: production C policy, expiry, disabled, 401, 403/model, 429, cooldown, keepalive gates, round-robin, 80000 synchronized acquire/release operations");
  return 0;
}
