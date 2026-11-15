import Foundation

// 独家技术：自适应发送闸门（Adaptive Send Gate）
// 与"抄 tgfile"的区别：不是固定限流，而是根据每一次发送的反馈动态收敛。
//  1. 双维度令牌桶（条数 + 字节），两桶同时放行才发
//  2. 抖动间隔：避免等间隔的机械特征
//  3. FLOOD_WAIT 精确等待 + 指数放大（同一目标连续受限时窗口翻倍）
//  4. 连续失败自动降速：退化系数按失败次数复利，成功一条后缓慢恢复
//  5. 静默时段：夜间减少发送，降低"24 小时在线搬运"特征
actor AdaptiveSendGate {
  static let shared: AdaptiveSendGate = AdaptiveSendGate()

  private var config: PacingConfig = PacingConfig()

  // 令牌桶
  private var countTokens: Double = 0
  private var byteTokens: Double = 0
  private var lastRefill: Date = Date()

  // 目标级状态
  private struct TargetState {
    var floodUntil: Date = .distantPast
    var consecutiveFloods: Int = 0
    var consecutiveFailures: Int = 0
    var sendCount: Int = 0
    var lastSentAt: Date = .distantPast
  }
  private var targets: [String: TargetState] = [:]

  // 全局退避
  private var globalBackoffUntil: Date = .distantPast
  private var speedFactor: Double = 1.0

  struct Snapshot: Sendable {
    let countTokens: Double
    let byteTokens: Double
    let speedFactor: Double
    let globalBackoffSeconds: Double
    let targets: [String: Int]
  }

  func update(_ pacing: PacingConfig) {
    config = pacing
    if countTokens == 0 && byteTokens == 0 {
      countTokens = Double(max(1, pacing.countPerMinute))
      byteTokens = Double(max(1024, pacing.bytesPerMinute))
      lastRefill = Date()
    }
  }

  // 等待到可以发送为止，返回需要等待的秒数（0 表示立即可发）
  func acquire(key: String, bytes: Int) async -> Double {
    var waited: Double = 0
    while true {
      let now: Date = Date()
      refill(now)

      var st: TargetState = targets[key] ?? TargetState()
      // 1. 目标级 flood 未解除
      if st.floodUntil > now {
        let wait: Double = st.floodUntil.timeIntervalSince(now)
        try? await Task.sleep(for: .seconds(wait))
        waited += wait
        continue
      }
      // 2. 全局退避
      if globalBackoffUntil > now {
        let wait: Double = globalBackoffUntil.timeIntervalSince(now)
        try? await Task.sleep(for: .seconds(wait))
        waited += wait
        continue
      }
      // 3. 静默时段：夜间把速率压到 1/3
      let effective: Double = effectiveFactor(now)
      let needCount: Double = 1
      let needBytes: Double = Double(bytes) / max(0.05, effective)
      if countTokens >= needCount && byteTokens >= needBytes {
        countTokens -= needCount
        byteTokens -= needBytes
        st.sendCount += 1
        st.lastSentAt = now
        targets[key] = st
        // 抖动：不等间隔，弱化机械特征
        if waited == 0 {
          let jitter: Double = randomBetween(config.jitterMin, config.jitterMax) / max(0.2, speedFactor)
          if jitter > 0.05 { try? await Task.sleep(for: .seconds(jitter)) }
        }
        return waited
      }
      // 令牌不足，算出要等多久
      let missCount: Double = max(0, needCount - countTokens)
      let missBytes: Double = max(0, needBytes - byteTokens)
      let rateCount: Double = Double(max(1, config.countPerMinute)) / 60.0
      let rateBytes: Double = Double(max(1024, config.bytesPerMinute)) / 60.0
      let waitSec: Double = max(missCount / rateCount, missBytes / rateBytes, 0.25)
      let capped: Double = min(waitSec, 5.0)
      try? await Task.sleep(for: .seconds(capped))
      waited += capped
    }
  }

  // 发送成功：恢复
  func reportSuccess(key: String) {
    var st: TargetState = targets[key] ?? TargetState()
    st.consecutiveFailures = 0
    st.consecutiveFloods = 0
    targets[key] = st
    speedFactor = min(1.0, speedFactor + 0.05)
  }

  // FLOOD_WAIT：精确等待 + 同目标连续受限时窗口指数放大
  func reportFlood(key: String, retryAfter: Int) {
    var st: TargetState = targets[key] ?? TargetState()
    st.consecutiveFloods += 1
    let multiply: Double = pow(2.0, Double(max(0, st.consecutiveFloods - 1)))
    let raw: Double = Double(max(1, retryAfter)) * multiply
    let capped: Double = min(raw, config.floodBackoffCap)
    st.floodUntil = Date().addingTimeInterval(capped)
    st.consecutiveFailures += 1
    targets[key] = st
    // 全局也降一档，避免其他目标同时撞墙
    speedFactor = max(0.2, speedFactor * 0.7)
  }

  // 其他失败：连续失败复利降速
  func reportFailure(key: String, degrade: Bool = true) {
    var st: TargetState = targets[key] ?? TargetState()
    st.consecutiveFailures += 1
    targets[key] = st
    guard degrade else { return }
    if st.consecutiveFailures >= max(1, config.degradeAfterFailures) {
      speedFactor = max(0.15, speedFactor * max(0.1, config.degradeFactor))
      // 退避一小段时间再试
      globalBackoffUntil = Date().addingTimeInterval(Double(min(60, st.consecutiveFailures * 8)))
    }
  }

  func snapshot() -> Snapshot {
    Snapshot(
      countTokens: countTokens,
      byteTokens: byteTokens,
      speedFactor: speedFactor,
      globalBackoffSeconds: max(0, globalBackoffUntil.timeIntervalSinceNow),
      targets: targets.mapValues { $0.consecutiveFailures }
    )
  }

  func reset(key: String) {
    targets[key] = nil
  }

  // MARK: - 内部

  private func refill(_ now: Date) {
    let dt: Double = max(0, now.timeIntervalSince(lastRefill))
    lastRefill = now
    let capCount: Double = Double(max(1, config.countPerMinute))
    let capBytes: Double = Double(max(1024, config.bytesPerMinute))
    countTokens = min(capCount, countTokens + dt / 60.0 * capCount)
    byteTokens = min(capBytes, byteTokens + dt / 60.0 * capBytes)
  }

  private func effectiveFactor(_ now: Date) -> Double {
    guard !config.quietHours.isEmpty else { return speedFactor }
    let hour: Int = Calendar.current.component(.hour, from: now)
    let quiet: Bool = config.quietHours.contains(hour)
    return speedFactor * (quiet ? 0.33 : 1.0)
  }

  private func randomBetween(_ a: Double, _ b: Double) -> Double {
    let lo: Double = min(a, b)
    let hi: Double = max(a, b)
    guard hi > lo else { return lo }
    return lo + Double.random(in: 0..<1) * (hi - lo)
  }
}
