import SwiftUI
import Combine
import UIKit

@available(iOS 26.0, *)
struct RootView: View {
  @EnvironmentObject private var config: ConfigStore
  @EnvironmentObject private var engine: RouterEngine
  @Environment(\.scenePhase) private var scenePhase
  @State private var tab: Page = .dashboard

  enum Page: Hashable {
    case dashboard, targets, rules, mcp, settings
  }

  var body: some View {
    TabView(selection: $tab) {
      Tab("运行", systemImage: "paperplane.fill", value: .dashboard) {
        DashboardView()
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
    // 键盘不再挤压整页布局：背景与内容都不会位移
    .ignoresSafeArea(.keyboard, edges: .bottom)
    .background { AppBackground() }
    .onChange(of: tab) { _, _ in Haptics.tap() }
    .onChange(of: scenePhase) { _, phase in
      engine.keepAlive.handleScenePhase(phase)
      if phase == .active { engine.keepAlive.start() }
    }
  }
}

@available(iOS 26.0, *)
struct DashboardView: View {
  @EnvironmentObject private var config: ConfigStore
  @EnvironmentObject private var engine: RouterEngine

  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVStack(spacing: 16) {
          GlassCard {
            HStack(alignment: .top) {
              VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                  Image("Logo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                  Text("喜鹊路由").font(.largeTitle.bold())
                }
                Text("内容识别 · 精准投递 · 锁屏保活").font(.subheadline).foregroundStyle(.secondary)
              }
              Spacer()
              StatusPill(title: engine.isRunning ? "运行中" : "已停止", color: engine.isRunning ? .green : .orange)
            }
            Divider()
            HStack(spacing: 12) {
              Button(engine.isRunning ? "停止引擎" : "启动引擎") {
                if engine.isRunning { Haptics.warning(); engine.stop() }
                else { Haptics.success(); engine.start() }
              }
              .buttonStyle(.glassProminent)
              Button("测试连接") {
                Haptics.tap()
                Task {
                  do {
                    let me = try await engine.api.getMe(token: config.config.botToken)
                    Haptics.success()
                    engine.logs.add("连接成功: \(me)", level: "ok")
                  } catch {
                    Haptics.error()
                    engine.logs.add("连接失败: \(error.localizedDescription)", level: "error")
                  }
                }
              }
              .buttonStyle(.glass)
            }
          }

          ListRowCard {
            SectionHeader(title: "运行状态", systemImage: "waveform.path.ecg")
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
              GridRow {
                metric("已处理", "\(engine.processedCount)")
                metric("目标", "\(config.config.destinations.filter(\.enabled).count)")
              }
              GridRow {
                metric("规则", "\(config.config.rules.filter(\.enabled).count)")
                metric("待确认", "\(engine.pending.count)")
              }
            }
            HStack(spacing: 8) {
              StatusPill(title: engine.keepAlive.lowPowerMode ? "低电量模式" : "正常供电", color: engine.keepAlive.lowPowerMode ? .orange : .blue)
              StatusPill(title: engine.keepAlive.isActive ? "保活中" : "未保活", color: engine.keepAlive.isActive ? .green : .gray)
            }
            if !engine.lastError.isEmpty {
              Text(engine.lastError).font(.caption).foregroundStyle(.red)
            }
            NavigationLink("查看路由日志") { LogsView() }
              .font(.caption)
          }

          ListRowCard {
            SectionHeader(title: "使用步骤", systemImage: "1.circle")
            VStack(alignment: .leading, spacing: 8) {
              step("1", "在设置里填 Bot Token（@BotFather 获取）")
              step("2", "把目标频道/群聊里任意一条消息转发给 Bot → 自动绑定 chat_id")
              step("3", "多话题群：把 Bot 设为管理员，在话题里发 /bind 名称")
              step("4", "社群里每个频道/群聊重复第 2 步，AI 会按内容选目标")
              step("5", "直接给 Bot 发内容，自动识别并精准投递")
            }
            Text("Bot 必须是频道管理员且拥有 can_post_messages；话题群建议同时给 can_manage_topics。")
              .font(.caption)
              .foregroundStyle(.secondary)
          }

          if !engine.pending.isEmpty {
            GlassCard {
              SectionHeader(title: "待确认", systemImage: "checkmark.circle")
              ForEach(engine.pending.prefix(5)) { p in
                VStack(alignment: .leading, spacing: 3) {
                  Text(p.preview).font(.subheadline)
                  Text(p.reason).font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
              }
            }
          }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 20)
      }
      .scrollContentBackground(.hidden)
      .softScrollEdges()
      .background(alignment: .top) { AppBackground() }
      .navigationTitle("运行")
    }
  }

  private func metric(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(title).font(.caption).foregroundStyle(.secondary)
      Text(value).font(.title2.bold().monospacedDigit())
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func step(_ n: String, _ text: String) -> some View {
    HStack(alignment: .top, spacing: 10) {
      Text(n).font(.caption.bold().monospacedDigit())
        .frame(width: 24, height: 24)
        .background {
          Circle().fill(Color(red: 0.36, green: 0.60, blue: 1.0).opacity(0.22))
        }
      Text(text).font(.subheadline)
    }
  }
}
