import Foundation

final class MCPServiceLifecycle {
  private let lock: NSRecursiveLock = NSRecursiveLock()
  private var generation: UInt64 = 0
  private var fallbackWork: DispatchWorkItem?

  func beginStart() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    generation &+= 1
    fallbackWork?.cancel()
    fallbackWork = nil
    return generation
  }

  func stop() {
    lock.lock()
    defer { lock.unlock() }
    generation &+= 1
    fallbackWork?.cancel()
    fallbackWork = nil
  }

  func beginFallback(for expectedGeneration: UInt64) -> UInt64? {
    lock.lock()
    defer { lock.unlock() }
    guard generation == expectedGeneration else { return nil }
    generation &+= 1
    fallbackWork?.cancel()
    fallbackWork = nil
    return generation
  }

  @discardableResult
  func runIfCurrent(_ expectedGeneration: UInt64, cancelFallback: Bool = false, _ action: () -> Void) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard generation == expectedGeneration else { return false }
    if cancelFallback {
      fallbackWork?.cancel()
      fallbackWork = nil
    }
    action()
    return true
  }

  @discardableResult
  func scheduleFallback(for expectedGeneration: UInt64, after delay: TimeInterval = 3, queue: DispatchQueue = .main, action: @escaping () -> Void) -> DispatchWorkItem? {
    lock.lock()
    guard generation == expectedGeneration else {
      lock.unlock()
      return nil
    }
    fallbackWork?.cancel()
    let work: DispatchWorkItem = DispatchWorkItem { [weak self] in
      guard let self else { return }
      _ = self.runIfCurrent(expectedGeneration, action)
    }
    fallbackWork = work
    lock.unlock()
    queue.asyncAfter(deadline: .now() + delay, execute: work)
    return work
  }
}
