import Foundation
import AVFoundation
import BackgroundTasks
import UIKit
import SwiftUI
import Combine

// 静音音频后台保活：侧载可用，App Store 审核不通过
@MainActor
final class KeepAliveService: ObservableObject {
  nonisolated static let refreshTaskId: String = "com.minis.telegramrouter.refresh"
  nonisolated static let processingTaskId: String = "com.minis.telegramrouter.processing"

  @Published private(set) var isActive: Bool = false
  @Published private(set) var lowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
  @Published private(set) var protectedDataAvailable: Bool = UIApplication.shared.isProtectedDataAvailable

  private var player: AVAudioPlayer?
  private var bgTask: UIBackgroundTaskIdentifier = .invalid
  private var observers: [NSObjectProtocol] = []
  private let silenceURL: URL = FileManager.default.temporaryDirectory.appendingPathComponent("tr-silence.wav")

  init() {
    observeSystem()
  }

  // 必须在 didFinishLaunching 返回前调用；BGTaskScheduler.register 是 nonisolated
  nonisolated static func registerHandlersOnce() {
    _ = registration
    scheduleAll()
  }

  private nonisolated static let registration: Bool = {
    let scheduler: BGTaskScheduler = .shared
    scheduler.register(forTaskWithIdentifier: refreshTaskId, using: nil) { task in
      KeepAliveService.scheduleFromHandler()
      task.setTaskCompleted(success: true)
    }
    scheduler.register(forTaskWithIdentifier: processingTaskId, using: nil) { task in
      KeepAliveService.scheduleFromHandler()
      task.setTaskCompleted(success: true)
    }
    return true
  }()

  nonisolated static func scheduleAll() {
    BGTaskScheduler.shared.cancelAllTaskRequests()
    submitRequests()
  }

  private nonisolated static func scheduleFromHandler() {
    submitRequests()
  }

  private nonisolated static func submitRequests() {
    let refresh: BGAppRefreshTaskRequest = BGAppRefreshTaskRequest(identifier: refreshTaskId)
    refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
    let processing: BGProcessingTaskRequest = BGProcessingTaskRequest(identifier: processingTaskId)
    processing.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
    processing.requiresNetworkConnectivity = true
    processing.requiresExternalPower = false
    try? BGTaskScheduler.shared.submit(refresh)
    try? BGTaskScheduler.shared.submit(processing)
  }

  func start() {
    guard !isActive else { return }
    do {
      try prepareSilenceFile()
      let session: AVAudioSession = .sharedInstance()
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true, options: [])
      let p: AVAudioPlayer = try AVAudioPlayer(contentsOf: silenceURL)
      p.numberOfLoops = -1
      p.volume = 1.0
      p.prepareToPlay()
      guard p.play() else { throw NSError(domain: "KeepAlive", code: 1) }
      player = p
      isActive = true
      bgTask = UIApplication.shared.beginBackgroundTask(withName: "tg.keepalive") { [weak self] in
        Task { @MainActor in self?.endBackground() }
      }
    } catch {
      isActive = false
    }
    Self.scheduleAll()
  }

  func stop() {
    player?.stop()
    player = nil
    try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    isActive = false
    endBackground()
  }

  func onEnterBackground() {
    if isActive, player?.isPlaying == false { player?.play() }
    Self.scheduleAll()
  }

  func onEnterForeground() {
    BGTaskScheduler.shared.cancelAllTaskRequests()
  }

  /// scenePhase 变化时由 App 入口调用
  func handleScenePhase(_ phase: ScenePhase) {
    switch phase {
    case .background: onEnterBackground()
    case .active: onEnterForeground()
    default: break
    }
  }

  private func endBackground() {
    guard bgTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(bgTask)
    bgTask = .invalid
  }

  // 44 字节 WAV 头 + 2 秒 8kHz 单声道静音 PCM
  private func prepareSilenceFile() throws {
    if FileManager.default.fileExists(atPath: silenceURL.path) { return }
    let sampleRate: UInt32 = 8000
    let dataSize: UInt32 = sampleRate * 2 * 2
    var d: Data = Data()
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
    d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataSize)
    d.append(contentsOf: Array("WAVE".utf8))
    d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
    u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
    d.append(contentsOf: Array("data".utf8)); u32(dataSize)
    d.append(Data(count: Int(dataSize)))
    try d.write(to: silenceURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  private func observeSystem() {
    let nc: NotificationCenter = .default
    // ObjC 常量 NSProcessInfoPowerStateDidChangeNotification 的裸值最稳
    observers.append(nc.addObserver(forName: NSNotification.Name("NSProcessInfoPowerStateDidChangeNotification"), object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled }
    })
    observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
      guard let raw: UInt = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue,
            let type: AVAudioSession.InterruptionType = .init(rawValue: raw),
            type == .ended else { return }
      Task { @MainActor in
        try? AVAudioSession.sharedInstance().setActive(true)
        self?.player?.play()
      }
    })
    observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in
        self?.player?.stop()
        self?.player = nil
        self?.isActive = false
        self?.start()
      }
    })
    observers.append(nc.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.protectedDataAvailable = true }
    })
    observers.append(nc.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.protectedDataAvailable = false }
    })
  }
}
