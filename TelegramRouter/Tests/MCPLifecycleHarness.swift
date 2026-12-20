import Foundation

@main
struct MCPLifecycleHarness {
  static func main() {
    var passed: Int = 0
    var failed: Int = 0
    func check(_ condition: Bool, _ name: String) {
      if condition {
        passed += 1
      } else {
        failed += 1
        print("FAIL: \(name)")
      }
    }

    let lifecycle: MCPServiceLifecycle = MCPServiceLifecycle()
    var fallbackRuns: [String] = []
    let stoppedGeneration: UInt64 = lifecycle.beginStart()
    let stoppedWork: DispatchWorkItem? = lifecycle.scheduleFallback(for: stoppedGeneration) {
      fallbackRuns.append("stopped")
    }
    lifecycle.stop()
    check(stoppedWork?.isCancelled == true, "stop cancels pending three-second fallback")
    let staleAfterStop: Bool = lifecycle.runIfCurrent(stoppedGeneration) {
      fallbackRuns.append("stopped")
    }
    check(!staleAfterStop && fallbackRuns.isEmpty, "fallback delivered after stop is ignored")

    let oldGeneration: UInt64 = lifecycle.beginStart()
    let oldWork: DispatchWorkItem? = lifecycle.scheduleFallback(for: oldGeneration) {
      fallbackRuns.append("old loopback")
    }
    lifecycle.stop()
    let newGeneration: UInt64 = lifecycle.beginStart()
    var activeListener: String = "new all-interface listener"
    let newWork: DispatchWorkItem? = lifecycle.scheduleFallback(for: newGeneration) {
      activeListener = "new loopback listener"
    }
    let staleReady: Bool = lifecycle.runIfCurrent(oldGeneration, cancelFallback: true) {
      activeListener = "old listener"
    }
    let staleFallback: Bool = lifecycle.runIfCurrent(oldGeneration) {
      activeListener = "old loopback listener"
    }
    check(oldWork?.isCancelled == true, "rapid restart cancels prior queued fallback")
    check(!staleReady && !staleFallback && activeListener == "new all-interface listener" && newWork?.isCancelled == false, "old callbacks cannot cancel or replace new listener")
    let fallbackGeneration: UInt64? = lifecycle.beginFallback(for: newGeneration)
    check(fallbackGeneration != nil && fallbackGeneration != newGeneration && newWork?.isCancelled == true, "fallback listener receives a fresh generation")
    let lateInitialReady: Bool = lifecycle.runIfCurrent(newGeneration, cancelFallback: true) {
      activeListener = "old listener"
    }
    check(!lateInitialReady && activeListener == "new all-interface listener", "late initial listener state is ignored")
    let currentFallback: Bool = fallbackGeneration.map { generation in
      lifecycle.runIfCurrent(generation) {
        activeListener = "new loopback listener"
      }
    } ?? false
    check(currentFallback && activeListener == "new loopback listener", "current lifecycle fallback remains available")

    if failed > 0 {
      print("MCPLifecycleHarness: \(passed) passed, \(failed) failed")
      exit(1)
    }
    print("MCPLifecycleHarness: \(passed) checks passed; no network requests")
  }
}
