import SwiftUI
import Combine
import UIKit

@available(iOS 26.0, *)
struct RootView: View {
  @EnvironmentObject private var engine: RouterEngine
  @Environment(\.scenePhase) private var scenePhase

  enum Page: Hashable {
    case dashboard, targets, rules, mcp, settings
  }

  var body: some View {
    RouterTabs()
      .onChange(of: scenePhase) { _, phase in
        engine.keepAlive.handleScenePhase(phase)
        if phase == .active { engine.keepAlive.start() }
      }
  }
}

@available(iOS 26.0, *)
private struct RouterTabs: View {
  typealias Page = RootView.Page
  @State private var tab: Page = .dashboard

  var body: some View {
    TabView(selection: $tab) {
      Tab("运行", systemImage: "paperplane.fill", value: .dashboard) {
        DashboardView { tab = .settings }
      }
      Tab("目标", systemImage: "target", value: .targets) {
        TargetsView()
      }
      Tab("规则", systemImage: "arrow.triangle.branch", value: .rules) {
        RulesView()
      }
      Tab("MCP", systemImage: "server.rack", value: .mcp) {
        MCPView()
      }
      Tab("设置", systemImage: "gearshape.fill", value: .settings) {
        SettingsView()
      }
    }
    .tabBarMinimizeBehavior(.never)
    .onChange(of: tab) { _, _ in Haptics.tap() }
  }
}

@available(iOS 26.0, *)
struct DashboardView: View {
  let showSettings: () -> Void

  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVStack(spacing: 16) {
          VStack(alignment: .leading, spacing: 0) {
            DashboardControl(showSettings: showSettings)
            Divider().padding(.horizontal, 18)
            DashboardActivity()
          }
          .routerSurface(radius: 28)
          DashboardPending()
          DashboardLogPreview()
          DashboardGuide()
        }
        .routerPageInsets()
      }
      .routerBackdrop()
      .navigationTitle("运行")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          RouterLink(title: "查看路由日志", systemImage: "list.bullet.rectangle", iconOnly: true) { LogsView() }
        }
      }
    }
  }
}

@available(iOS 26.0, *)
private struct DashboardControl: View {
  @EnvironmentObject private var config: ConfigStore
  @EnvironmentObject private var engine: RouterEngine
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var testing: Bool = false
  let showSettings: () -> Void

  private var hasToken: Bool {
    !config.config.botToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var body: some View {
    let running: Bool = engine.isRunning
    let ready: Bool = hasToken
    let hue: Color = running ? .teal : .indigo
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 14) {
        Image("Logo")
          .resizable().scaledToFit().frame(width: 54, height: 54)
          .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 3) {
          Text("喜鹊路由").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
          HStack(spacing: 8) {
            Text(running ? "运行中" : "已停止").font(.title.bold())
            Image(systemName: running ? "waveform.path.ecg" : "stop.circle")
              .font(.title3.weight(.semibold)).foregroundStyle(hue).accessibilityHidden(true)
          }
          .routerFeedback(running)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
      }
      if config.config.dryRun {
        Label("自动投递仅模拟，/test 和 /ok 仍可实际发送", systemImage: "testtube.2")
          .font(.footnote.weight(.semibold))
      }
      if !ready {
        Button {
          withAnimation(reduceMotion ? nil : .snappy(duration: 0.26)) { showSettings() }
        } label: {
          HStack {
            Label("前往设置填写 Bot Token", systemImage: "key.fill")
            Spacer(minLength: 4)
            Image(systemName: "chevron.forward").accessibilityHidden(true)
          }
          .multilineTextAlignment(.leading)
          .font(.subheadline.weight(.semibold))
          .padding(.horizontal, 12)
          .frame(minHeight: 48)
          .background(Color.accentColor.opacity(0.11), in: .rect(cornerRadius: 14))
          .contentShape(Rectangle())
        }
      }
      GlassEffectContainer(spacing: 8) {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 12) { actions(running: running, ready: ready) }
          VStack(spacing: 12) { actions(running: running, ready: ready) }
        }
        .controlSize(.large)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      }
      if !engine.lastError.isEmpty {
        Label(engine.lastError, systemImage: "exclamationmark.triangle.fill")
          .font(.footnote).foregroundStyle(.red).textSelection(.enabled)
          .routerFeedback(engine.lastError)
      }
    }
    .padding(18)
    .background {
      LinearGradient(colors: [hue.opacity(0.15), hue.opacity(0)], startPoint: .topLeading, endPoint: .bottomTrailing)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }
  }

  @ViewBuilder
  private func actions(running: Bool, ready: Bool) -> some View {
    Button {
      if engine.isRunning { Haptics.warning(); engine.stop() }
      else {
        engine.start()
        if engine.isRunning { Haptics.success() } else { Haptics.error() }
      }
    } label: {
      Label(running ? "停止引擎" : "启动引擎", systemImage: running ? "stop.fill" : "play.fill")
        .frame(maxWidth: .infinity)
    }
    .buttonStyle(.glassProminent)
    .disabled(!running && !ready)
    .routerFeedback(running)
    Button(action: testConnection) {
      HStack(spacing: 6) {
        if testing { ProgressView().controlSize(.small).transition(.opacity) }
        Text(testing ? "测试中…" : "测试连接")
      }
      .frame(maxWidth: .infinity)
    }
    .buttonStyle(.glass)
    .disabled(!ready || testing)
    .routerFeedback(testing)
  }

  private func testConnection() {
    guard !testing, hasToken else { return }
    testing = true
    Haptics.tap()
    let token: String = config.config.botToken
    Task {
      defer { testing = false }
      do {
        let me = try await engine.api.getMe(token: token)
        guard config.config.botToken == token else { return }
        Haptics.success()
        engine.logs.add("连接成功: \(me)", level: "ok")
      } catch {
        guard config.config.botToken == token else { return }
        Haptics.error()
        engine.logs.add("连接失败: \(error.localizedDescription)", level: "error")
      }
    }
  }
}

@available(iOS 26.0, *)
private struct DashboardActivity: View {
  @EnvironmentObject private var engine: RouterEngine
  @Environment(\.dynamicTypeSize) private var typeSize

  var body: some View {
    let columns: Int = typeSize.isAccessibilitySize ? 1 : 2
    VStack(alignment: .leading, spacing: 14) {
      RouterFlow {
        Text("运行概览").font(.headline).accessibilityAddTraits(.isHeader)
        if let date: Date = engine.lastUpdate {
          Text("上次更新 \(date, style: .time)").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
        }
      }
      LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: columns), spacing: 14) {
        DashboardMetric(title: "已处理", count: engine.processedCount, symbol: "checkmark.circle", tint: .blue)
        DashboardMetric(title: "待确认", count: engine.pending.count, symbol: "clock", tint: .orange)
      }
      DashboardCoverage(columns: columns)
      KeepAliveStatus(service: engine.keepAlive)
    }
    .padding(18)
  }
}

@available(iOS 26.0, *)
private struct DashboardCoverage: View {
  @EnvironmentObject private var config: ConfigStore
  let columns: Int

  var body: some View {
    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: columns), spacing: 14) {
      DashboardMetric(title: "启用目标", count: config.config.destinations.lazy.filter(\.enabled).count, symbol: "target", tint: .teal)
      DashboardMetric(title: "启用规则", count: config.config.rules.lazy.filter(\.enabled).count, symbol: "arrow.triangle.branch", tint: .indigo)
    }
  }
}

@available(iOS 26.0, *)
private struct DashboardMetric: View {
  let title: String
  let count: Int
  let symbol: String
  let tint: Color

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 8) { caption; Spacer(minLength: 0); value }
      VStack(alignment: .leading, spacing: 4) { caption; value }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }

  private var caption: some View {
    HStack(spacing: 6) {
      Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
      Text(title).foregroundStyle(.secondary)
    }
    .font(.footnote.weight(.medium))
  }

  private var value: some View {
    Text(String(count)).font(.title2.bold().monospacedDigit())
      .routerFeedback(count, numeric: true)
  }
}

@available(iOS 26.0, *)
private struct DashboardPending: View {
  @EnvironmentObject private var engine: RouterEngine

  var body: some View {
    if !engine.pending.isEmpty {
      ListRowCard {
        SectionHeader(title: "待确认", systemImage: "checkmark.circle")
        ForEach(engine.pending.prefix(5)) { item in
          VStack(alignment: .leading, spacing: 4) {
            Text(item.preview).font(.subheadline)
            Text(item.reason).font(.caption).foregroundStyle(.secondary)
          }
          .accessibilityElement(children: .combine)
          .padding(.vertical, 4)
        }
      }
    }
  }
}

@available(iOS 26.0, *)
private struct DashboardLogPreview: View {
  @EnvironmentObject private var logs: LogStore

  var body: some View {
    ListRowCard(spacing: 6) {
      RouterLink(title: "运行日志", systemImage: "list.bullet.rectangle") { LogsView() }
      if let entry: LogEntry = logs.entries.first {
        Divider()
        RouterLogLine(entry: entry, preview: true)
          .privacySensitive()
      } else {
        Text("暂无日志，连接测试与路由事件会显示在这里。")
          .font(.footnote).foregroundStyle(.secondary)
      }
    }
  }
}

@available(iOS 26.0, *)
private struct DashboardGuide: View {
  var body: some View {
    ListRowCard(spacing: 8) {
      DisclosureGroup {
        VStack(alignment: .leading, spacing: 10) {
          step("1", "在设置里填 Bot Token（@BotFather 获取）")
          step("2", "把目标频道/群聊里任意一条消息转发给 Bot → 自动绑定 chat_id")
          step("3", "多话题群：把 Bot 设为管理员，在话题里发 /bind 名称")
          step("4", "社群里每个频道/群聊重复第 2 步，AI 会按内容选目标")
          step("5", "直接给 Bot 发内容，自动识别并精准投递")
          Text("Bot 必须是频道管理员且拥有 can_post_messages；话题群建议同时给 can_manage_topics。")
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, 10)
      } label: {
        SectionHeader(title: "使用步骤", systemImage: "list.number")
          .frame(minHeight: 44)
      }
    }
  }

  private func step(_ n: String, _ text: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Text(n).font(.caption.bold().monospacedDigit())
        .padding(4)
        .frame(minWidth: 24, minHeight: 24)
        .background {
          Circle().fill(Color(red: 0.36, green: 0.60, blue: 1.0).opacity(0.22))
        }
      Text(text).font(.subheadline)
    }
  }
}
