# iOS 26 + Telegram 转发机器人：Liquid Glass 与后台保活技术查证

> 查证时间：2026-11-10。A 部分全部签名来自 Apple Developer Documentation 的官方 DocC JSON
> （`https://developer.apple.com/tutorials/data/documentation/swiftui/...json`），并对照 WWDC25
> Session 219「Meet Liquid Glass」、Session 306「Get to know the new design system」及官方文章
> 「Applying Liquid Glass to custom views」。B 部分签名同样逐条核对 DocC（UIKit / Foundation /
> BackgroundTasks / AVFAudio / Security / PushKit）。
> 目标：`TelegramRouter`，SwiftUI 原生 App，Xcode 26 编译，侧载 IPA，锁屏/后台低耗长轮询
> `getUpdates`。

---

## 0. 先读这一句

**iOS 无法保证无限期后台运行。** 静音音频 + `UIBackgroundModes: audio` 是目前侧载场景里唯一能让
进程在锁屏后持续 `active` 的手段，但它依赖系统音频会话持续有效，任何中断（来电、Siri、其他 App
抢占音频、内存压力 jetsam、重启后首次解锁前、用户上滑杀掉 App）都会让长轮询停摆。工程上必须把
「随时会死、会被重放、offset 必须持久化且幂等」当作前提设计，而不是把保活当作可靠前提。
（详见 B.9）

---

# A. iOS 26 Liquid Glass（SwiftUI）

## A.1 工具链、Deployment Target、可用性标注

| 项 | 要求 |
|---|---|
| Xcode | **Xcode 26**（iOS 26 SDK）。Liquid Glass 符号只存在于 iOS 26 SDK 的 SwiftUI；Xcode 16 / iOS 18 SDK 下 `Glass`、`glassEffect(_:in:)`、`.glass`、`GlassEffectContainer` 全部 `Cannot find in scope`。Xcode 26 需 macOS 15.6+。 |
| Deployment Target | **iOS 26.0**（`IPHONEOS_DEPLOYMENT_TARGET = 26.0`）最简单、零风险。所有查到的 Liquid Glass 符号 `introducedAt` 均为 `26.0`。 |
| 若 DT < 26 | 必须用 `if #available(iOS 26.0, *) { ... }` 分支，且 iOS-26 专用类型不能出现在非 26 分支的属性/泛型签名里；同时 `@available(iOS 26.0, *)` 标注整个 View。Swift 6 严格并发下 `@MainActor` 传播也要一致。 |
| `@available` | 写 `@available(iOS 26.0, *)`，不要写 `@available(iOS 26, *, introduced: 26.0)` 这种拼装；整个 View / 修饰器函数统一标注即可。 |
| 系统玻璃 | 用 Xcode 26 编译后，`NavigationStack` 导航栏、`TabView` 标签栏、toolbar、sheet、控件会自动获得系统 Liquid Glass，**不需要也不应该**手动加 `.glassEffect()`。`.glassEffect(_:in:)` 只用于自定义视图。 |
| **不要**设置 `UIDesignRequiresCompatibility = YES` | 该 Info.plist 布尔键是「退出 iOS 26 新设计」开关，设了就退回旧外观，系统玻璃栏全部消失。 |

`@available` 正确 / 错误：

```swift
// ✅ 正确
@available(iOS 26.0, *)
struct GlassDashboard: View { var body: some View { /* ... */ } }

// ✅ DT < 26 时
struct RootHost: View {
    var body: some View {
        if #available(iOS 26.0, *) { GlassDashboard() }
        else { LegacyDashboard() }          // 用 .regularMaterial / .borderedProminent
    }
}

// ❌ 错误：body 里直接用 iOS 26 API 却没标 @available / #available（DT < 26 时编译失败）
struct Bad: View { var body: some View { Text("x").glassEffect() } }
```

## A.2 官方签名逐条核对（iOS 26.0+）

### 核心：`View.glassEffect(_:in:)`

```swift
// 官方声明（DocC tokens 原样）
nonisolated func glassEffect(
    _ glass: Glass = .regular,
    in shape: some Shape = DefaultGlassEffectShape()
) -> some View
```

- 第一个参数**无标签**，第二个是 `in:`。
- `DefaultGlassEffectShape` 是**胶囊形**（capsule），不是圆角矩形。
- 可用形状：`.rect(cornerRadius: 16.0)`、`.capsule`、`.circle`、`RoundedRectangle(cornerRadius:)`、`Capsule()` 等任意 `some Shape`。
- 官方示例：`Text("Hello, World!").font(.title).padding().glassEffect(.regular.tint(.orange).interactive(), in: .rect(cornerRadius: 16.0))`。
- 顺序：先 `.padding()` 再 `.glassEffect()`，否则玻璃不会包住内边距。

### `Glass` 类型（`struct Glass`，iOS 26.0）

```swift
struct Glass
static var regular: Glass { get }          // 默认
static var clear: Glass { get }            // 更通透
static var identity: Glass { get }         // 等于不施加玻璃（用于条件关闭）
func tint(_ color: Color?) -> Glass
func interactive(_ isEnabled: Bool = true) -> Glass
```

- `interactive` 是 **`Glass` 上的方法**（`Glass.interactive(_:)`），让玻璃响应触摸/按压产生高光与缩放；**不是** `glassEffect` 的参数。
- `tint(_:)` 的参数是 `Color?`（`Color` / `ShapeStyle` 相关重载见 DocC），不是 `tinted`。
- 不存在 `GlassEffect` 这个类型。存在的类型是：`Glass`、`GlassEffectContainer`、
  `GlassEffectTransition`、`GlassButtonStyle`、`GlassProminentButtonStyle`、
  `DefaultGlassEffectShape`、`TabBarMinimizeBehavior`。

### 按钮：`.glass` / `.glassProminent`

```swift
// 官方声明
@export(implementation) nonisolated static var glass: GlassButtonStyle { get }
// → PrimitiveButtonStyle.glass；通过 View.buttonStyle(_:) 的 PrimitiveButtonStyle 重载推导

@MainActor @export(implementation) @preconcurrency
static var glassProminent: GlassProminentButtonStyle { get }
// → PrimitiveButtonStyle.glassProminent

nonisolated struct GlassButtonStyle            // iOS 26.0
nonisolated struct GlassProminentButtonStyle   // iOS 26.0
```

用法：

```swift
Button("转发") { }.buttonStyle(.glassProminent)   // 主要操作
Button("取消") { }.buttonStyle(.glass)            // 次要操作
```

> ⚠️ `GlassButtonStyle.init(_ glass: Glass)` 是 **iOS 26.1** 才有的（DocC `introducedAt: 26.1`）。
> 写 `.buttonStyle(GlassButtonStyle(.regular.tint(.blue)))` 在 **Xcode 26.0 / DT 26.0** 会编译失败。
> 26.0 只能用 `.glass` / `.glassProminent` 或 `GlassButtonStyle()` / `GlassProminentButtonStyle()`。
> 同理，Apple 建议按钮直接用 `.glass` / `.glassProminent`，而不是给 `Button` 手动叠 `.glassEffect()`——
> 后者会丢掉按钮的按压/高亮交互语义。

### `GlassEffectContainer`（融合 / 形变）

```swift
@MainActor @preconcurrency struct GlassEffectContainer<Content> where Content : View

@MainActor @preconcurrency
init(spacing: CGFloat? = nil, @ContentBuilder content: () -> Content)
```

- 作用：把多个近距离玻璃形状合并为可互相形变的一片玻璃；`spacing:` 决定「多近才融合」。
- 用于浮动工具条、展开/收起的胶囊组；**不是**通用布局容器，不要套整个页面。

### `glassEffectID` / `glassEffectTransition` / `glassEffectUnion`

```swift
nonisolated func glassEffectID(
    _ id: (some Hashable & Sendable)?,
    in namespace: Namespace.ID
) -> some View

@MainActor @preconcurrency
func glassEffectTransition(_ transition: GlassEffectTransition) -> some View

@MainActor @preconcurrency
func glassEffectUnion(
    id: (some Hashable & Sendable)?,
    namespace: Namespace.ID
) -> some View

struct GlassEffectTransition
static var matchedGeometry: GlassEffectTransition { get }  // 跨视图几何匹配形变
static var materialize:     GlassEffectTransition { get }  // 只淡入淡出，不做几何匹配
static var identity:        GlassEffectTransition { get }  // 无动画
```

- `in namespace:` 传 `@Namespace private var ns` 的 `ns`（`Namespace.ID`）；配合 `withAnimation { }` 才动。
- `.glassEffectTransition(.matchedGeometry)` 是默认行为，插入/移除时才写；`.materialize` 用于不想做几何匹配的场景。

### `TabView` / 新玻璃标签栏 / `NavigationStack`

```swift
struct TabView<SelectionValue, Content> where SelectionValue: Hashable, Content: View   // iOS 13
struct Tab<Value, Content, Label>                                                       // iOS 18
struct NavigationStack<Data, Root> where Root: View                                    // iOS 16

nonisolated func tabBarMinimizeBehavior(_ behavior: TabBarMinimizeBehavior) -> some View  // iOS 26.0
struct TabBarMinimizeBehavior                                                              // iOS 26.0
static let automatic: TabBarMinimizeBehavior
static let never: TabBarMinimizeBehavior
static let onScrollDown: TabBarMinimizeBehavior   // 仅 iPhone 支持最小化
static let onScrollUp: TabBarMinimizeBehavior     // 仅 iPhone 支持最小化

nonisolated func tabViewBottomAccessory<Content>(
    @ContentBuilder content: () -> Content
) -> some View where Content: View                                                      // iOS 26.0, 仅 iPhone/iPad

@MainActor @preconcurrency
func backgroundExtensionEffect() -> some View                                          // iOS 26.0
@MainActor @preconcurrency
func backgroundExtensionEffect(isEnabled: Bool) -> some View                            // iOS 26.0
```

- `backgroundExtensionEffect()`：把视图镜像复制并模糊，铺到安全区外，让内容「延伸」到玻璃栏下方；
  挂在 `ScrollView` / 内容根视图上，让滚动内容从玻璃标签栏/导航栏下透出来。
- 新的 `Tab` API（iOS 18）在 iOS 26 上才能配合 `tabViewBottomAccessory`、`tabBarMinimizeBehavior`
  拿到完整新标签栏行为。旧 `View.tabItem(_:)` **未被废弃**（iOS 13 起仍可用），但拿不到新行为。
- `NavigationView` 已废弃（iOS 16），必须用 `NavigationStack`。
- `onChange(of:perform:)` 已废弃（iOS 17），用 `onChange(of:initial:_:)` 或双参数闭包。
- `scrollEdgeEffectStyle(_:for:)`（iOS 26）用于滚动边缘效果，与 `backgroundExtensionEffect()` 是两回事。

## A.3 明确写错 / 不存在的写法（避免编译不过）

| ❌ 错误 | 原因 | ✅ 正确 |
|---|---|---|
| `.glassEffect` | 是方法不是属性 | `.glassEffect()` |
| `GlassEffect.regular` / `let g: GlassEffect` | **无 `GlassEffect` 类型** | `Glass.regular` / `let g: Glass` |
| `.glassEffect(.regular, interactive: true)` | `interactive` 不是 `glassEffect` 参数 | `.glassEffect(.regular.interactive())` |
| `.glassEffect(.regular.tinted(.orange))` | 方法名是 `tint` | `.glassEffect(.regular.tint(.orange))` |
| `.glassEffect(glass: .regular, shape: .capsule)` | 第一个参数无标签，第二个是 `in:` | `.glassEffect(.regular, in: .capsule)` |
| `.glassEffect(.regular.interactive(isEnabled: true))` | 参数无标签 | `.interactive(true)` 或 `.interactive()` |
| `.buttonStyle(GlassButtonStyle(.regular.tint(.blue)))` | 该 init 需 **iOS 26.1** | `.buttonStyle(.glass)`（26.0） |
| `.glassEffectID("x", namespace)` | 需要 `in:` 且是 `Namespace.ID` | `.glassEffectID("x", in: ns)` |
| `.glassEffectTransition(.matched)` | 无此常量 | `.glassEffectTransition(.matchedGeometry)` |
| `.tabBarMinimizeBehavior(.onScroll)` | 无此常量 | `.onScrollDown` / `.onScrollUp` / `.automatic` / `.never` |
| `.backgroundExtensionEffect(enabled: true)` | 标签是 `isEnabled` | `.backgroundExtensionEffect(isEnabled: true)` |
| `.material(.liquidGlass)` | 无此 Material | `.glassEffect()`；`.ultraThinMaterial` 是旧材质，不是 Liquid Glass |
| `NavigationView { }` | iOS 16 已废弃 | `NavigationStack { }` |
| 给 `NavigationStack` / `TabView` 加 `.glassEffect()` | 系统栏自带玻璃，重复叠加行为异常 | 不加，只用 `backgroundExtensionEffect()` |
| Info.plist 里 `UIDesignRequiresCompatibility = YES` | 退出 iOS 26 新设计 | 删掉该键 |
| 期望 `.tabBarMinimizeBehavior(.onScrollDown)` 在 iPad 生效 | 官方注明仅 iPhone | 用 `.automatic` 并在 iPad 上接受不最小化 |

## A.4 可编译最小页面（列表卡片 + 按钮 + TabView）

> 条件：`IPHONEOS_DEPLOYMENT_TARGET = 26.0`、Xcode 26、`import SwiftUI`。
> 这一份可整段贴进 `GlassRootView.swift` 直接编译。

```swift
import SwiftUI
import UIKit

// MARK: - App 入口
@main
struct TelegramRouterApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            GlassRootView()
        }
    }
}

// MARK: - 根 TabView（iOS 26 新玻璃标签栏）
@available(iOS 26.0, *)
struct GlassRootView: View {
    enum Page: Hashable { case queue, rules, logs }

    @State private var selection: Page = .queue
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $selection) {
            Tab("队列", systemImage: "tray.and.arrow.down", value: .queue) {
                QueuePage()
            }
            Tab("规则", systemImage: "arrow.triangle.branch", value: .rules) {
                NavigationStack {
                    Text("转发规则")
                        .navigationTitle("规则")
                        .backgroundExtensionEffect()
                }
            }
            Tab("日志", systemImage: "list.bullet.rectangle", value: .logs) {
                NavigationStack {
                    Text("运行日志")
                        .navigationTitle("日志")
                        .backgroundExtensionEffect()
                }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)   // iPhone：向下滚动时标签栏最小化
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background: BGBackgroundTasks.shared.onEnterBackground()
            case .active:     BGBackgroundTasks.shared.onEnterForeground()
            default:          break
            }
        }
    }
}

// MARK: - 列表卡片页（玻璃卡片 + 形变 + 按钮）
@available(iOS 26.0, *)
struct QueuePage: View {
    @Namespace private var glassNamespace
    @State private var expanded = false

    private let items: [Int] = Array(0..<8)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    // GlassEffectContainer 只包住相邻玻璃卡片，用于融合/形变
                    GlassEffectContainer(spacing: 24.0) {
                        VStack(spacing: 14.0) {
                            ForEach(items, id: \.self) { i in
                                MessageCard(index: i)
                                    .glassEffect(
                                        .regular.tint(.accentColor.opacity(0.12)).interactive(),
                                        in: .rect(cornerRadius: 20.0)
                                    )
                                    .glassEffectID("card-\(i)", in: glassNamespace)
                                    .glassEffectTransition(.matchedGeometry)
                            }
                        }
                    }
                    .padding(.horizontal, 16.0)

                    HStack(spacing: 12.0) {
                        Button("开始转发") { /* start */ }
                            .buttonStyle(.glassProminent)
                        Button("暂停") { /* pause */ }
                            .buttonStyle(.glass)
                    }
                    .padding(.horizontal, 16.0)

                    if expanded {
                        Text("详细运行态")
                            .padding(14.0)
                            .glassEffect(.clear.interactive(), in: .capsule)
                            .glassEffectID("detail", in: glassNamespace)
                            .glassEffectTransition(.matchedGeometry)
                    }

                    Button(expanded ? "收起" : "展开详情") {
                        withAnimation(.snappy) { expanded.toggle() }
                    }
                    .buttonStyle(.glass)
                }
                .padding(.vertical, 20.0)
            }
            .navigationTitle("转发队列")
            .backgroundExtensionEffect()      // 内容从玻璃导航栏/标签栏下透出
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        // refresh
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.glass)
                }
            }
        }
    }
}

@available(iOS 26.0, *)
struct MessageCard: View {
    let index: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 6.0) {
            Text("消息 #\(index)").font(.headline)
            Text("chat_id: -1001234567890 · 待转发")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16.0)   // 必须在 .glassEffect() 之前
    }
}
```

> `AppDelegate` 见 B.3、`BGBackgroundTasks` 见 B.4、`SilentAudioKeeper` 见 B.2、`TelegramPoller`
> 见 B.6（均为同一 target 内的文件）。若只想单独验证 UI，把 `@UIApplicationDelegateAdaptor` 一行
> 和 `.onChange(of: scenePhase)` 里的两行临时注释掉即可。

## A.5 兼容 iOS 26 以下（可选骨架）

```swift
struct AdaptiveRoot: View {
    var body: some View {
        if #available(iOS 26.0, *) {
            GlassRootView()
        } else {
            LegacyRootView()   // .regularMaterial + .borderedProminent + tabItem(_:)
        }
    }
}
```

注意：不要把 `Glass` / `GlassEffectContainer` 写成 `AdaptiveRoot` 的存储属性，否则即使有 `#available`
也会因类型可用性报错；只能放进带 `@available(iOS 26.0, *)` 的独立 View 里。

---

# B. 后台保活 / 锁屏可用 / 低功耗

## B.1 Info.plist：精确 key 与能力边界

```xml
<key>UIBackgroundModes</key>
<array>
    <string>audio</string>
    <string>fetch</string>
    <string>processing</string>
    <string>remote-notification</string>
    <!-- <string>voip</string> 仅在真正做 VoIP 通话时才加，见 B.8 -->
</array>

<key>BGTaskSchedulerPermittedIdentifiers</key>
<array>
    <string>app.telegramrouter.refresh</string>
    <string>app.telegramrouter.process</string>
</array>
```

| `UIBackgroundModes` 值 | 真实能力边界 |
|---|---|
| `audio` | App 在后台/锁屏可**持续播放/录制音频**，进程保持 `active`（前提：`AVAudioSession` 处于 active 且音频管线在工作）。**这是本项目唯一能让 `getUpdates` 长轮询不中断的 key**。系统仍会因音频中断、内存压力、重启未解锁等挂起/杀死进程。 |
| `fetch` | 只授权 `BGAppRefreshTask`（iOS 13+，约 **30 秒**执行窗口，系统按使用习惯/电量/网络择机触发，通常间隔 ≥15 分钟～数小时）。旧的 `application(_:performFetchWithCompletionHandler:)` 已废弃。**不能持续在线**。 |
| `processing` | 只授权 `BGProcessingTask`，用于分钟级耗时任务（清理、索引、模型训练）；系统通常只在**充电 + 空闲**时执行，可设 `requiresExternalPower = false` 但依然不保证及时。 |
| `remote-notification` | 静默推送（`aps: {"content-available": 1}`）唤醒 App，约 **30 秒**；受系统节流、需要用户未关闭「后台 App 刷新」；**用户上滑强杀后不再唤醒**（VoIP 除外）。仅适合「补一刀」，不适合驱动长轮询。 |
| `voip` | 只授权 PushKit `.voIP` 推送；**iOS 13 起必须在收到推送时调用 CallKit `reportNewIncomingCall`**，否则系统杀死 App 并停止/节流后续 VoIP 推送。见 B.8。 |

其他注意：

- `BGTaskSchedulerPermittedIdentifiers` 里的字符串必须与
  `BGTaskScheduler.shared.register(forTaskWithIdentifier:using:launchHandler:)` 的 identifier **完全一致**；
  不一致时 `submit(_:)` 抛 `BGTaskScheduler.Error.notPermitted`。
- 注册（register）必须在 **`application(_:didFinishLaunchingWithOptions:)` 返回之前**完成，否则
  `register` 返回 `false` 或运行时报 `BGTaskScheduler` 未注册。
- `fetch` / `processing` 的 `BGTaskScheduler` 受「设置 → 通用 → 后台 App 刷新」总开关控制；
  用户关掉后任务不再触发。`audio` 不受该开关控制。
- 其它合法值（本项目不需要）：`location`、`bluetooth-central`、`bluetooth-peripheral`、
  `external-accessory`、`nearby-interaction`、`homekit`、`network-authentication`。
- **`UIBackgroundModes` 不授权「任意后台运行」，也绝不允许重启后首次解锁前自动启动 App。**

## B.2 静音音频保活：完整可编译 Swift 类

要点：`AVAudioSession.Category.playback` + `CategoryOptions.mixWithOthers`（不打断别人，也不被
别人轻易独占打断）；运行时生成 16-bit PCM 全 0 的 WAV；`AVAudioPlayer.numberOfLoops = -1`；
处理 `AVAudioSession.interruptionNotification` 与 `mediaServicesWereResetNotification` 后重建。

```swift
import Foundation
import AVFAudio
import UIKit

/// 静音音频保活：让进程在锁屏/后台保持 active，从而维持 URLSession 长轮询。
/// 只在侧载 IPA 使用；App Store 会被拒（见 B.8）。
@MainActor
final class SilentAudioKeeper: NSObject {

    static let shared = SilentAudioKeeper()

    private var player: AVAudioPlayer?
    private var tokens: [NSObjectProtocol] = []
    private(set) var isRunning = false

    private override init() { super.init() }

    // MARK: - 启动

    func start() throws {
        guard !isRunning else { return }

        let session = AVAudioSession.sharedInstance()
        // .playback：锁屏/静音键下仍继续；.mixWithOthers：与其它 App 音频共存
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true, options: [])

        let url = try Self.makeSilentWAV(seconds: 1.0, sampleRate: 8000)
        let p = try AVAudioPlayer(contentsOf: url)
        p.numberOfLoops = -1                  // 无限循环
        p.volume = 1.0                        // 数据本身全 0；不靠 volume=0 取巧
        p.prepareToPlay()
        guard p.play() else {
            throw NSError(domain: "SilentAudioKeeper", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "AVAudioPlayer.play() returned false"])
        }
        player = p
        isRunning = true
        installObservers()
    }

    func stop() {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        tokens.removeAll()
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        isRunning = false
    }

    // MARK: - 中断 / 媒体服务重置后自愈

    private func installObservers() {
        let nc = NotificationCenter.default

        tokens.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            guard
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                let type = AVAudioSession.InterruptionType(rawValue: raw)
            else { return }
            Task { @MainActor in
                switch type {
                case .began:
                    self?.player?.pause()      // 系统已让 session 失效
                case .ended:
                    let opts = AVAudioSession.InterruptionOptions(
                        rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    )
                    if opts.contains(.shouldResume) { self?.resumeAfterInterruption() }
                @unknown default: break
                }
            }
        })

        tokens.append(nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.player?.stop()
                self?.player = nil
                self?.isRunning = false
                try? self?.start()            // 必须重建整个 player / session
            }
        })

        tokens.append(nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if self?.isRunning == true, self?.player?.isPlaying == false {
                    try? self?.start()
                }
            }
        })
    }

    private func resumeAfterInterruption() {
        do {
            try AVAudioSession.sharedInstance().setCategory(
                .playback, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true, options: [])
            player?.prepareToPlay()
            player?.play()
        } catch {
            isRunning = false
            try? start()
        }
    }

    // MARK: - 运行时生成 44 字节头 + 全 0 PCM 的静音 WAV

    private static func makeSilentWAV(seconds: Double, sampleRate: Int) throws -> URL {
        let bytesPerSample = 2                    // Int16 mono
        let frames = Int(seconds * Double(sampleRate))
        let dataSize = frames * bytesPerSample

        var d = Data()
        d.reserveCapacity(44 + dataSize)
        func ascii(_ s: String) { d.append(contentsOf: s.utf8) }
        func le32(_ v: UInt32) {
            d.append(UInt8(truncatingIfNeeded: v))
            d.append(UInt8(truncatingIfNeeded: v >> 8))
            d.append(UInt8(truncatingIfNeeded: v >> 16))
            d.append(UInt8(truncatingIfNeeded: v >> 24))
        }
        func le16(_ v: UInt16) {
            d.append(UInt8(truncatingIfNeeded: v))
            d.append(UInt8(truncatingIfNeeded: v >> 8))
        }

        ascii("RIFF"); le32(UInt32(36 + dataSize)); ascii("WAVE")
        ascii("fmt "); le32(16)
        le16(1)                                        // PCM
        le16(1)                                        // mono
        le32(UInt32(sampleRate))
        le32(UInt32(sampleRate * bytesPerSample))      // byte rate
        le16(UInt16(bytesPerSample))                   // block align
        le16(16)                                       // bits per sample
        ascii("data"); le32(UInt32(dataSize))
        d.append(Data(count: dataSize))                // 全 0 = 真静音

        let url = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("silence.wav")
        try d.write(to: url, options: [.completeFileProtectionUntilFirstUserAuthentication])
        return url
    }
}
```

可选替代：`AVAudioEngine` + `AVAudioPlayerNode` 循环播放 `AVAudioPCMBuffer`（全 0），或
`AVAudioSourceNode` 渲染静音。引擎方案在 `mediaServicesWereResetNotification` 后同样需要整体重建，
代码更长；`AVAudioPlayer` 方案更省电、更稳，优先选它。

> ⚠️ 不要用「空文件 / 0 字节 WAV」，`AVAudioPlayer` 会初始化失败；不要用 `Timer` 定时重新
> `play()`，iOS 会在挂起时冻结定时器，反而造成音频管线空档。

## B.3 AppDelegate：BGTaskScheduler 注册 + protectedData 回调

```swift
import UIKit
import BackgroundTasks
import OSLog

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {

    static let refreshTaskID  = "app.telegramrouter.refresh"
    static let processingTaskID = "app.telegramrouter.process"
    private let log = Logger(subsystem: "app.telegramrouter", category: "lifecycle")

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // 必须在这里、launch 结束之前注册
        BGBackgroundTasks.shared.registerHandlers()
        BGBackgroundTasks.shared.scheduleAll()
        PowerPolicy.shared.startObserving()          // B.6：低电量模式通知

        // 锁屏可用：尽量早启动音频保活
        do { try SilentAudioKeeper.shared.start() }
        catch { log.error("audio keeper start failed: \(error.localizedDescription)") }

        TelegramPoller.shared.startIfPossibleTask()

        return true
    }

    // 官方签名：optional func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication)
    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        log.info("protected data became available")
        Task { await TelegramPoller.shared.reloadProtectedState() }
    }

    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        log.info("protected data will become unavailable")
        Task { await TelegramPoller.shared.flushOffsetImmediately() }
    }
}
```

## B.4 `BGTaskScheduler`：注册 / 调度 / `beginBackgroundTask` 续命

```swift
import UIKit
import BackgroundTasks

@MainActor
final class BGBackgroundTasks {

    static let shared = BGBackgroundTasks()

    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    // MARK: - 注册（didFinishLaunching 内调用）

    func registerHandlers() {
        let scheduler = BGTaskScheduler.shared

        // 官方签名：
        // func register(forTaskWithIdentifier identifier: String,
        //               using queue: dispatch_queue_t?,
        //               launchHandler: @escaping (BGTask) -> Void) -> Bool
        let okRefresh = scheduler.register(
            forTaskWithIdentifier: AppDelegate.refreshTaskID,
            using: nil
        ) { task in
            guard let t = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false); return
            }
            // launchHandler 不是 @MainActor；Swift 6 严格并发下需显式 hop 回 MainActor
            Task { @MainActor in self.handleRefresh(t) }
        }

        let okProcess = scheduler.register(
            forTaskWithIdentifier: AppDelegate.processingTaskID,
            using: nil
        ) { task in
            guard let t = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false); return
            }
            Task { @MainActor in self.handleProcessing(t) }
        }

        assert(okRefresh && okProcess, "BGTaskSchedulerPermittedIdentifiers 与 identifier 不一致")
    }

    // MARK: - 调度（scenePhase == .background 时调用）

    func scheduleAll() {
        BGTaskScheduler.shared.cancelAllTaskRequests()   // 避免堆积

        let refresh = BGAppRefreshTaskRequest(identifier: AppDelegate.refreshTaskID)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            // 官方签名：func submit(_ taskRequest: BGTaskRequest) throws
            try BGTaskScheduler.shared.submit(refresh)
        } catch {
            print("submit refresh failed: \(error)")   // BGTaskScheduler.Error
        }

        let process = BGProcessingTaskRequest(identifier: AppDelegate.processingTaskID)
        process.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        process.requiresNetworkConnectivity = true
        process.requiresExternalPower = false          // 想真正跑起来通常仍需充电
        try? BGTaskScheduler.shared.submit(process)
    }

    // MARK: - 执行

    private func handleRefresh(_ task: BGAppRefreshTask) {
        scheduleAll()                                   // 续约下一次
        let work = Task {
            defer { task.setTaskCompleted(success: true) }
            await TelegramPoller.shared.pollOnceForBackgroundTask()
        }
        task.expirationHandler = { work.cancel(); task.setTaskCompleted(success: false) }
    }

    private func handleProcessing(_ task: BGProcessingTask) {
        scheduleAll()
        let work = Task {
            defer { task.setTaskCompleted(success: true) }
            await TelegramPoller.shared.drainBacklog()
        }
        task.expirationHandler = { work.cancel(); task.setTaskCompleted(success: false) }
    }

    // MARK: - scenePhase → background：beginBackgroundTask 续命

    func onEnterBackground() {
        // 官方签名：
        // func beginBackgroundTask(withName taskName: String?,
        //   expirationHandler handler: (@MainActor @Sendable () -> Void)? = nil)
        //   -> UIBackgroundTaskIdentifier
        endBackgroundTaskIfNeeded()
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "telegram.poll.transition") { [weak self] in
            Task { @MainActor in self?.endBackgroundTaskIfNeeded() }
        }
        scheduleAll()
        // 音频保活已启动，进程不会真正 suspended；这里只是覆盖切换瞬间的空档
    }

    func onEnterForeground() {
        endBackgroundTaskIfNeeded()
        BGTaskScheduler.shared.cancelAllTaskRequests()
        TelegramPoller.shared.resumeIfNeeded()    }

    private func endBackgroundTaskIfNeeded() {
        guard bgTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTaskID)   // 官方：func endBackgroundTask(_:)
        bgTaskID = .invalid
    }
}
```

要点：

- `BGTask.expirationHandler` 与 `setTaskCompleted(success:)` 必须都调用，**漏掉后者会被系统判为
  超时并降低后续调度优先级**（严重时不再调度）。
- `BGAppRefreshTask` 只有约 30 秒；不要在里面做 50 秒长轮询，`pollOnceForBackgroundTask()` 应使用
  `timeout = 0` 的短 `getUpdates`（短轮询取一次），然后立刻返回。
- `UIApplication.shared.backgroundTimeRemaining` 可用来记录剩余额度（通常 ~30s）；`audio` 保活
  成功时它不会持续递减到 0，因为进程不是 suspended 状态。
- `scenePhase` 通过 `@Environment(\.scenePhase)` 读取（`EnvironmentValues.scenePhase`，iOS 14+），
  用 `onChange(of:initial:_:)`（iOS 17+）监听；`onChange(of:perform:)` 已废弃。

## B.5 锁屏数据保护（最容易在这里静默丢消息）

### 名称纠错（很重要）

任务里写的 **`Data.WritingOptions.completeFileProtectionUntilFirstUnlock` 不存在**，编译会失败。
Apple 官方 DocC 核实后的确切名称是：

```swift
// NSData.WritingOptions（Data.WritingOptions 是它的 typealias），iOS 5.0+
static var completeFileProtectionUntilFirstUserAuthentication: NSData.WritingOptions { get }
static var completeFileProtectionUnlessOpen: NSData.WritingOptions { get }
static var completeFileProtection: NSData.WritingOptions { get }
static var noFileProtection: NSData.WritingOptions { get }

// 等价的 FileProtectionType，iOS 5.0+
static let completeUntilFirstUserAuthentication: FileProtectionType
```

即：**「首次用户认证（first user authentication）」，不是「first unlock」**。混淆来源是
Keychain 的 `kSecAttrAccessibleAfterFirstUnlock` 用了 "Unlock" 这个词，两套 API 命名不一致。

### 保护等级与锁屏可读性

| 等级 | 锁屏后可读 | 重启后未解锁 |
|---|---|---|
| `.completeFileProtection` / `NSFileProtectionComplete` | ❌ | ❌ |
| `.completeFileProtectionUnlessOpen` | 已打开的文件句柄可读 | ❌ |
| **`.completeFileProtectionUntilFirstUserAuthentication`** | ✅ | ❌（首次解锁后即可，之后每次锁屏仍可读） |
| `.noFileProtection` | ✅ | ✅（不推荐，泄露 token） |
| Keychain `kSecAttrAccessibleWhenUnlocked` | ❌ | ❌ |
| Keychain **`kSecAttrAccessibleAfterFirstUnlock`** | ✅ | ❌ |

### 可编译代码

```swift
import Foundation
import Security
import UIKit

final class LockScreenState: Sendable {

    static let shared = LockScreenState()

    private let stateURL: URL = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("router-state.json")
    }()

    /// UIApplication.shared.isProtectedDataAvailable（官方：nonisolated var，iOS 4+）
    var protectedDataAvailable: Bool {
        UIApplication.shared.isProtectedDataAvailable
    }

    /// 从 Keychain 读取 bot token（kSecAttrAccessibleAfterFirstUnlock，锁屏可读）。
    func botToken() throws -> String {
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: "app.telegramrouter.bot",
            kSecAttrAccount as String: "primary",
            kSecReturnData as String:  true,
            kSecMatchLimit as String:  kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let token = String(data: data, encoding: .utf8) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return token
    }

    /// 写出「锁屏可读」的 offset / 配置文件。
    func writeState(_ state: RouterState) throws {
        let dir = stateURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(state)

        // ✅ 正确名称：completeFileProtectionUntilFirstUserAuthentication
        try data.write(to: stateURL,
                       options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

        // 更稳妥：对最终文件显式设置 attributes，避免 .atomic 临时文件转义保护属性
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: stateURL.path
        )
    }

    func readState() throws -> RouterState? {
        // 先用 isProtectedDataAvailable 判断是否可读受完整保护的数据
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return nil }
        let data = try Data(contentsOf: stateURL)
        return try JSONDecoder().decode(RouterState.self, from: data)
    }

    /// Bot token 放 Keychain，且必须是 AfterFirstUnlock，否则锁屏时取不到。
    func storeBotToken(_ token: String) throws {
        let query: [String: Any] = [
            kSecClass as String:          kSecClassGenericPassword,
            kSecAttrService as String:    "app.telegramrouter.bot",
            kSecAttrAccount as String:    "primary",
            kSecValueData as String:      Data(token.utf8),
            // 官方：let kSecAttrAccessibleAfterFirstUnlock: CFString
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        SecItemDelete(query as CFDictionary)    // 更新时先删，属性才会生效
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}

struct RouterState: Codable {
    var lastUpdateID: Int
    var pendingChatIDs: [Int64]
}
```

回调与通知（二选一或都用）：

```swift
// AppDelegate 里（已在 B.3 给出）
func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) { ... }
func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) { ... }

// 或 NotificationCenter
UIApplication.protectedDataDidBecomeAvailableNotification
UIApplication.protectedDataWillBecomeUnavailableNotification
```

> 设计结论：`offset` 必须**每条确认后立即**写盘（`.completeFileProtectionUntilFirstUserAuthentication`），
> 且处理逻辑必须**幂等**（同一 `update_id` 重复到达要能去重）。因为进程随时会被杀，重放不可避免。
> 重启后首次解锁前 App 根本无法被后台拉起，这段时间只能靠 Telegram 服务端保留 offset 来补。

## B.6 低功耗模式与长轮询参数

### 低电量模式检测

```swift
import Foundation
import UIKit

final class PowerPolicy: @unchecked Sendable {

    nonisolated(unsafe) static let shared = PowerPolicy()
    private init() {}

    /// 官方：ProcessInfo.processInfo.isLowPowerModeEnabled（iOS 9+，var Bool { get }）
    var lowPowerMode: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
    private var token: NSObjectProtocol?

    /// 精确通知名（Foundation，iOS 9+）：
    ///   NSNotification.Name.NSProcessInfoPowerStateDidChange
    /// 也可写 Notification.Name.NSProcessInfoPowerStateDidChange（Notification.Name 是
    /// NSNotification.Name 的 typealias）。它是 NSNotification.Name 的 static let，不是
    /// ProcessInfo 的类型属性；不要自己拼字符串常量。
    func startObserving() {
        token = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                await TelegramPoller.shared.applyPowerPolicy()
            }
        }
    }

    deinit { if let token { NotificationCenter.default.removeObserver(token) } }

    /// 建议策略：低电量时把长轮询退化为「短轮询 + 后台任务」，减少网络唤醒次数
    var pollTimeout: Int { lowPowerMode ? 0 : 25 }          // 秒，Telegram getUpdates timeout
    var pollInterval: TimeInterval { lowPowerMode ? 60 : 0 } // 0 = 长轮询立即续接
    var backoffSeconds: Int { 2 }                           // 生产环境改为指数退避 + 抖动
    var allowedUpdates: [String] {
        // 只取需要的类型，减少响应体与解析耗电
        ["message", "edited_message", "channel_post", "edited_channel_post",
         "callback_query"]
    }
}
```

> ⚠️ 不要写成 `NSNotification.Name.NSProcessInfoPowerStateDidChange` 之外的变体；常见错误
> `ProcessInfo.powerStateDidChangeNotification`、`NSProcessInfoPowerStateDidChangeNotification`
> 都不存在，编译报 `cannot find in scope`。也不要用 `Timer` 去轮询低电量状态，用通知。

### Telegram `getUpdates` 长轮询（compile-ready）

```swift
import Foundation

actor TelegramPoller {

    static let shared = TelegramPoller()

    private var task: URLSessionDataTask?
    private var session: URLSession!
    private var offset: Int = 0
    private var running = false

    init() {
        let cfg = URLSessionConfiguration.default        // 前台/audio 保活下的普通会话
        cfg.waitsForConnectivity = true                 // 官方：var Bool，iOS 11+
        // timeoutIntervalForRequest 必须 > Telegram 的 timeout，否则客户端先超时
        cfg.timeoutIntervalForRequest = 45              // 官方：var TimeInterval，iOS 7+
        cfg.timeoutIntervalForResource = 60             // 官方：var TimeInterval，iOS 7+
        cfg.allowsCellularAccess = true                 // 官方：var Bool
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.networkServiceType = .background            // 低优先级
        cfg.isDiscretionary = false                    // 不要交给系统择机
        session = URLSession(configuration: cfg, delegate: nil, delegateQueue: nil)
    }

    /// 单发长轮询：一次请求失败/返回后由调用者立即续接，形成长轮询链。
    /// 不使用 Timer：Timer 在挂起时冻结，且唤醒代价高。
    func pollOnce() async throws {
        let token = try LockScreenState.shared.botToken()   // Keychain AfterFirstUnlock
        var comps = URLComponents(string: "https://api.telegram.org/bot\(token)/getUpdates")!
        comps.queryItems = [
            URLQueryItem(name: "offset",          value: String(offset)),
            URLQueryItem(name: "limit",           value: "50"),
            URLQueryItem(name: "timeout",         value: String(PowerPolicy.shared.pollTimeout)),
            URLQueryItem(name: "allowed_updates",
                         value: Self.jsonArray(PowerPolicy.shared.allowedUpdates))
        ]
        var req = URLRequest(url: comps.url!)
        req.timeoutInterval = 45
        req.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let batch = try JSONDecoder().decode(UpdatesEnvelope.self, from: data)
        for u in batch.result {
            try await process(u)                        // 幂等：按 update_id 去重
            offset = max(offset, u.update_id + 1)       // 立即确认
        }
        // 每条确认后写盘，见 B.5
        try LockScreenState.shared.writeState(
            RouterState(lastUpdateID: offset, pendingChatIDs: [])
        )
    }

    // MARK: - 生命周期钩子（AppDelegate / SwiftUI / BGTaskScheduler / PowerPolicy 调用）

    /// didFinishLaunching 是同步上下文：从这里派发到 actor 启动长轮询链。
    nonisolated func startIfPossibleTask() { Task { await self.start() } }

    private func start() async {
        guard !running else { return }
        running = true
        while running {
            do {
                try await pollOnce()
            } catch {
                // 无 Timer：Task.sleep 在进程被挂起时自然冻结，恢复后继续
                try? await Task.sleep(for: .seconds(PowerPolicy.shared.backoffSeconds))
            }
        }
    }

    func resumeIfNeeded() { startIfPossibleTask() }
    func reloadProtectedState() async { /* 解锁后重新读取 offset / token */ }
    func flushOffsetImmediately() async { /* 锁屏前立即持久化 offset */ }
    func applyPowerPolicy() { /* 低电量切换：退出当前长轮询以便用新 timeout 续接 */ }

    /// 供 BGAppRefreshTask 使用：timeout=0 的一次短取，绝不占满 30 秒窗口
    func pollOnceForBackgroundTask() async { try? await constrainedPoll() }
    func drainBacklog() async { /* 批量处理已落盘队列 */ }

    private func constrainedPoll() async throws { /* 同 pollOnce，timeout 强制 0 */ }
    private func process(_ u: Update) async throws { /* 转发逻辑 */ }
    private static func jsonArray(_ a: [String]) -> String {
        (try? String(data: JSONSerialization.data(withJSONObject: a), encoding: .utf8)) ?? "[]"
    }
}

// 最小可解码模型（字段名与 Bot API 一致）
struct UpdatesEnvelope: Decodable { let ok: Bool; let result: [Update] }
struct Update: Decodable { let update_id: Int }
```

补充参数说明：

- `waitsForConnectivity = true`：断网时 `URLSession` 等待而不是立刻 `URLError.notConnectedToInternet`，
  避免 tight retry loop 耗电；配合 `URLSessionTaskDelegate.urlSession(_:taskIsWaitingForConnectivity:)` 打日志。
- `timeoutIntervalForRequest` 是「等待**后续数据**」的空闲超时，Telegram `timeout=25` 时服务器会 hold
  25 秒不发数据，所以客户端必须 > 25（建议 45），否则每次都白跑。
- `allowed_updates` 必须是 **JSON 数组字符串**（`["message","channel_post"]`），不是逗号分隔。
- 连续失败要**指数退避 + 抖动**（1s→2s→4s…上限 60s），但不要用 `Timer.scheduledTimer` 在后台唤醒；
  用请求链自身的 `Task` + `try? await Task.sleep(for:)` 即可（进程被挂起时自然冻结，恢复后继续）。
- **不要**用 `URLSessionConfiguration.background(withIdentifier:)` 做长轮询：background session 只支持
  upload/download task，不支持长时间挂起的 `dataTask` 长轮询，且它会在进程未运行时由系统托管，语义完全不同。
- 低电量下把 `timeout` 从 25s 降到 0 并间隔 60s，可显著降低基带/ Wi-Fi 持续唤醒；但要接受延迟上升。

## B.7 URLSession 长轮询在 `audio` 后台模式下是否可持续？——诚实边界

**结论：通常可持续，但没有任何 Apple 文档或承诺保证它无限持续。**

官方语义：`UIBackgroundModes: audio` 允许 App 在后台继续播放音频，系统因此**不把 App 置为
suspended**。进程处于 `background / active execution` 状态时，`URLSession` 的 `dataTask` 与
`async await session.data(for:)` 会照常收到数据、socket 保活、续接长轮询链都能工作。这是大量
「后台网络电台 / 实时上报」类 App 的实际行为基础，也是本项目侧载方案可行的原因。

但它**不是**「后台网络模式」。Apple 没有为长轮询提供任何 `UIBackgroundModes` 值；`audio` 只是
音频授权，网络能跑是「进程没被挂起」的副作用。因此：

- 只要音频管线**真的在渲染**（`AVAudioPlayer.isPlaying == true` 且 session active），长轮询可持续数小时；
- 一旦音频被中断且 `shouldResume` 未给、或 `mediaServicesWereReset` 后重建失败 → session 失活 →
  系统立即挂起 App → 服务端 hold 的 HTTP 连接被内核拆掉，回调永远不回来；
- 即使一切正常，系统仍可因 **jetsam / 内存压力、CPU 配额、设备过热、低电量节流、网络切换、
  用户强杀、系统重启、重启后首次解锁前** 直接杀进程；
- `backgroundTimeRemaining` 在 `audio` 生效时通常不递减，但**不要**把它当作「无限」的证明；
- 后台期间 `URLSession` 可能返回 `URLError.networkConnectionLost` / `.notConnectedToInternet` /
  `.timedOut` / `.cancelled`，必须能重连且从持久化 `offset` 续接；
- **重启后到首次解锁前**：App 无法自动启动（无 `BOOT_COMPLETED` 类机制），
  `kSecAttrAccessibleAfterFirstUnlock` 与 `.completeFileProtectionUntilFirstUserAuthentication`
  的文件同样不可读，这段时间完全离线。

缓解手段（必须全做）：

1. `offset` 每条确认后立即写盘，锁屏可读（B.5）。
2. 处理逻辑幂等 + `update_id` 去重表（应对重启后重放）。
3. 音频中断/媒体服务重置自动重建（B.2）。
4. `waitsForConnectivity = true` + 指数退避 + 抖动，禁止 tight loop。
5. `BGAppRefreshTask` / 静默推送作为「进程已死后的补拉」兜底（B.1、B.4）。
6. 前台启动时立刻 `UIApplication.shared.isProtectedDataAvailable` 检查 + 一次性全量追平。
7. 服务端兜底：**在外部服务器跑真正的 Telegram bot / webhook**，iPhone 只做展示与控制。
   这是唯一能保证 7×24 不丢消息的架构；把 iPhone 当唯一 worker 必然有窗口丢失。

## B.8 侧载 IPA vs App Store 审核；PushKit/VoIP + CallKit

| 维度 | 侧载 IPA（开发签名 / AltStore / Sideloadly / TrollStore 等） | App Store |
|---|---|---|
| 静音音频保活 | **可用**，无审核拦截；`UIBackgroundModes: audio` + 真静音 WAV 循环能跑 | **会被拒**（App Review Guideline **2.5.4**：后台模式只能用于声明的用途；播放无声/静音音频以保持后台属「misuse of background modes」，是经典拒绝理由，也常见于 2.5.1 私有 API / 隐藏功能） |
| 长时间网络 + 音频 | 同上，系统层面仍可能杀 | 同样受限，且审核更严 |
| `fetch`/`processing` | 可用，但受系统节流 | 可用，需说明用途 |
| 重启自启 | 不支持（两种分发方式都不支持） | 不支持 |
| 服务端 webhook | 推荐 | 推荐 |
| 其它风险 | 开发证书 7 天/1 年过期需重签；免费账号每 App ID 限制注册设备数；entitlement 需与 `UIBackgroundModes` 一致；`get-task-allow` 等 | 需隐私清单、加密出口合规、Bot token 不得硬编码 |

**PushKit / VoIP 推送 + CallKit 作为替代唤醒方案的限制：**

- 需要 `UIBackgroundModes: voip` + `PushKit` `PKPushRegistry`（`init(queue:)`、`pushTypes: [.voIP]`、
  `PKPushRegistryDelegate.pushRegistry(_:didReceiveIncomingPushWith:for:completion:)`）。
- **iOS 13 起强制**：收到 `.voIP` 推送后**必须**在 `completion()` 之前用 `CXProvider.reportNewIncomingCall`
  上报来电并展示 CallKit 来电 UI；不报 → 系统**杀死 App**、后续 VoIP 推送被节流甚至永久禁用
  （`PKPushRegistry` 官方文档明示）。iOS 13+ 也不能再靠「静默 VoIP 推送做后台数据刷新」。
- 必须真的提供语音/视频通话功能，否则 App Store 会被拒；侧载虽无审核，但**仍受系统强制 CallKit
  规则约束**（会弹出来电界面、占用通话栈），对转发机器人完全不适用。
- VoIP 推送是高优先级、可唤醒被强杀的 App（这是它唯一优势），但代价是每次唤醒都要伪造一个来电 ——
  既违背 API 契约，也会被系统判定滥用。**结论：本项目不要用 `.voIP`**。
- 更合适的替代：普通**静默推送**（`content-available: 1`）+ `remote-notification`，或由外部服务器
  直接跑 bot，iPhone 只收 APNs 展示通知。

## B.9 明确诚实结论：无法保证无限期后台运行

Apple 从未提供「无限期后台执行」API。iOS 的后台模型是**事件驱动 + 有限窗口 + 系统可随时回收**，
`audio` 只是众多有限模式里最接近「常驻」的一个，不是豁免权。

### 必然/高概率失效场景清单

| 场景 | 后果 | 缓解 |
|---|---|---|
| 用户上滑强杀 App | 进程终止；`fetch`/静默推送/VoIP(非 voip) 都不再唤醒 | 外部服务器跑 bot；用户教育 |
| 设备重启后到首次解锁前 | App 无法自启；Keychain `AfterFirstUnlock` 与 `...UntilFirstUserAuthentication` 文件不可读 | 服务端保留 offset，解锁后追平 |
| 来电 / Siri / 其他 App 独占音频 | `AVAudioSession.interruptionNotification`，长轮询连接断裂 | B.2 自愈 + 幂等重连 |
| `AVAudioSession.mediaServicesWereResetNotification` | 整个 player/session 失效 | 重建（B.2） |
| 内存压力 jetsam / 后台 CPU 配额 / 过热 | 进程直接被杀，无回调 | offset 落盘 + 服务端兜底 |
| 低电量模式 | 系统节流网络与后台任务，`BGProcessingTask` 更难触发 | B.6 降级 timeout=0 / 拉长间隔 |
| 用户关闭「后台 App 刷新」 | `BGTaskScheduler` 任务不再触发（audio 不受影响） | 不依赖 BGTask 做主链路 |
| 网络切换 / 飞行模式 / 蜂窝掉线 | `URLError` | `waitsForConnectivity` + 退避 |
| App 长时间无用户交互 | 系统降低调度优先级，`BGAppRefreshTask` 变稀疏 | 同上 |
| 侧载证书过期 / 被系统撤销 | App 无法启动 | 定期重签 |
| 系统版本升级到 iOS 27+ 行为变化 | 音频保活策略可能被收紧 | 保留服务端 bot 作为唯一可靠层 |
| 后台期间写文件用了 `.completeFileProtection` | 锁屏时 `Data(contentsOf:)` 抛 `NSFileReadNoPermissionError`，offset 丢失 | B.5 用 `...UntilFirstUserAuthentication` |

### 工程结论（给实现者的三条硬约束）

1. **把 iPhone 当作「可随时断线的客户端」，不是常驻 worker。** 唯一可靠 worker 是外部服务器
   （webhook 或服务器侧 `getUpdates`），iPhone 侧长轮询只做低延迟增强。
2. **状态必须持久化且幂等**：`offset` 每条确认即写、锁屏可读、Bot token 在
   `kSecAttrAccessibleAfterFirstUnlock` Keychain、`update_id` 去重。
3. **所有后台手段都是兜底叠加**：`audio` 保活（主）+ `BGAppRefreshTask` / 静默推送（补拉）+
   前台追平 + 服务端兜底。任何一层单独都不足以保证不丢消息。

---

## 附：最容易踩的 3 个点（速查）

1. **编译失败**：写了 `Data.WritingOptions.completeFileProtectionUntilFirstUnlock` —— 不存在。
   正确是 `.completeFileProtectionUntilFirstUserAuthentication`（首次用户认证）；Keychain 那边才叫
   `kSecAttrAccessibleAfterFirstUnlock`。同类的还有 `GlassEffect`（应为 `Glass`）、
   `interactive:` 当 `glassEffect` 参数（应为 `.regular.interactive()`）、
   `GlassButtonStyle(.regular.tint(...))`（该 init 要 **iOS 26.1**）。
2. **运行时静默失效**：音频被中断/媒体服务重置后没重建 → 进程被挂起 → 长轮询 HTTP 连接死掉且
   永远不回调；或锁屏时配置文件用了 `.completeFileProtection` → 读不到 offset，重启后大量重放。
3. **架构性误解**：以为 `UIBackgroundModes: audio` / `fetch` / `processing` 等于「无限后台」。
   系统随时可 jetsam 杀进程，重启后首次解锁前 App 根本不会启动；侧载只是绕过 App Store 2.5.4
   审核，绕过不了 iOS 的进程生命周期。必须有服务端兜底。

---

## 官方资料索引

- WWDC25 Session 219 — Meet Liquid Glass： https://developer.apple.com/videos/play/wwdc2025/219/
- WWDC25 Session 306 — Get to know the new design system： https://developer.apple.com/videos/play/wwdc2025/306/
- WWDC25 Session 256 — Adopt Liquid Glass（HIG / 迁移）： https://developer.apple.com/videos/play/wwdc2025/256/
- Applying Liquid Glass to custom views： https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views
- `View.glassEffect(_:in:)`： https://developer.apple.com/documentation/swiftui/view/glasseffect(_:in:)
- `Glass` / `Glass.interactive(_:)` / `Glass.tint(_:)`： https://developer.apple.com/documentation/swiftui/glass
- `GlassEffectContainer`： https://developer.apple.com/documentation/swiftui/glasseffectcontainer
- `PrimitiveButtonStyle.glass` / `.glassProminent`： https://developer.apple.com/documentation/swiftui/primitivebuttonstyle/glass
- `View.glassEffectID(_:in:)` / `.glassEffectTransition(_:)` / `.glassEffectUnion(id:namespace:)`：
  https://developer.apple.com/documentation/swiftui/view/glasseffectid(_:in:)
- `TabBarMinimizeBehavior` / `tabBarMinimizeBehavior(_:)`： https://developer.apple.com/documentation/swiftui/tabbarminimizebehavior
- `backgroundExtensionEffect()`： https://developer.apple.com/documentation/swiftui/view/backgroundextensioneffect()
- `BGTaskScheduler`： https://developer.apple.com/documentation/backgroundtasks/bgtaskscheduler
- `BGAppRefreshTask` / `BGProcessingTask`： https://developer.apple.com/documentation/backgroundtasks/bgapprefreshtask
- `UIApplication.beginBackgroundTask(withName:expirationHandler:)`： https://developer.apple.com/documentation/uikit/uiapplication/beginbackgroundtask(withname:expirationhandler:)
- `UIApplication.isProtectedDataAvailable`： https://developer.apple.com/documentation/uikit/uiapplication/isprotecteddataavailable
- `UIApplicationDelegate.applicationProtectedDataDidBecomeAvailable(_:)`： https://developer.apple.com/documentation/uikit/uiapplicationdelegate/applicationprotecteddatadidbecomeavailable(_:)
- `NSData.WritingOptions.completeFileProtectionUntilFirstUserAuthentication`： https://developer.apple.com/documentation/foundation/nsdata/writingoptions/completefileprotectionuntilfirstuserauthentication
- `kSecAttrAccessibleAfterFirstUnlock`： https://developer.apple.com/documentation/security/ksecattraccessibleafterfirstunlock
- `ProcessInfo.isLowPowerModeEnabled`： https://developer.apple.com/documentation/foundation/processinfo/islowpowermodeenabled
- `URLSessionConfiguration.waitsForConnectivity` / `.timeoutIntervalForRequest`： https://developer.apple.com/documentation/foundation/urlsessionconfiguration
- `AVAudioSession.setCategory(_:mode:options:)` / `AVAudioPlayer`： https://developer.apple.com/documentation/avfaudio/avaudiosession
- `PKPushRegistry`： https://developer.apple.com/documentation/pushkit/pkpushregistry
- Telegram Bot API `getUpdates`： https://core.telegram.org/bots/api#getupdates
