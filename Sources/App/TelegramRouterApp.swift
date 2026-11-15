import SwiftUI
import UIKit
import Combine

@main
struct TelegramRouterApp: App {
  @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
  @StateObject private var state: AppState = AppState()

  var body: some Scene {
    WindowGroup {
      RootView()
        .environmentObject(state.configStore)
        .environmentObject(state.logs)
        .environmentObject(state.engine)
        .environmentObject(state.account)
        .environmentObject(state.background)
        .environmentObject(state.mcp)
    }
  }
}

@MainActor
final class AppState: ObservableObject {
  let configStore: ConfigStore
  let logs: LogStore
  let engine: RouterEngine
  let account: MTProtoAccount
  let background: BackgroundStore
  let mcp: MCPService

  init() {
    let config: ConfigStore = ConfigStore()
    let log: LogStore = LogStore()
    let mtp: MTProtoAccount = MTProtoAccount()
    configStore = config
    logs = log
    account = mtp
    background = BackgroundStore.shared
    engine = RouterEngine(configStore: config, logs: log, account: mtp)
    mcp = MCPService()
    mcp.attach(engine: engine, config: config)
    mcp.startIfNeeded()
    // 冷启动即开启静音音频保活，不等视图出现
    engine.keepAlive.start()
    // 已启用个人账号则恢复会话
    if config.config.mtproto.enabled {
      mtp.start(config.config.mtproto)
    }
  }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
  func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    KeepAliveService.registerHandlersOnce()
    return true
  }

  func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {}
}
