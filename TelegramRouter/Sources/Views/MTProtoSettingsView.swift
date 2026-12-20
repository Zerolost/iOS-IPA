import SwiftUI
import Combine
import UIKit

// 个人账号（MTProto）设置与登录
@available(iOS 26.0, *)
struct MTProtoSettingsView: View {
  @EnvironmentObject private var config: ConfigStore
  @EnvironmentObject private var account: MTProtoAccount
  @State private var edits: FieldEdits = FieldEdits()
  @State private var phone: String = ""
  @State private var code: String = ""
  @State private var password: String = ""

  var body: some View {
    ScrollView {
      LazyVStack(spacing: 16) {
        GlassCard {
          SectionHeader(title: "个人账号通道", systemImage: "person.crop.circle.badge.checkmark")
          Text("用你自己的 Telegram 账号发送，突破 Bot API 的 20MB 下载 / 50MB 上传、频道权限与话题限制。")
            .font(.caption).foregroundStyle(.secondary)
          Toggle("启用个人账号", isOn: $config.config.mtproto.enabled)
            .onChange(of: config.config.mtproto.enabled) { _, on in
              Haptics.tap()
              edits.flush()
              if on { account.start(config.config.mtproto) } else { account.stop() }
            }
          RouterFlow {
            StatusPill(title: statusText, color: statusColor)
            if !account.connection.isEmpty { StatusPill(title: account.connection, color: .blue) }
          }
          if !account.me.isEmpty {
            Text("账号：\(account.me)").font(.caption)
          }
          if !account.lastError.isEmpty {
            Text(account.lastError).font(.footnote).foregroundStyle(.red).routerFeedback(account.lastError)
          }
        }

        ListRowCard {
          SectionHeader(title: "API 凭据", systemImage: "key.horizontal")
          Text("到 my.telegram.org 申请：App title 随意，**Platform 选 Other**（不要选 iOS / Web / Bot）。")
            .font(.caption2).foregroundStyle(.orange)
          LabeledField(title: "api_id", text: $config.config.mtproto.apiId, placeholder: "12345678", keyboard: .numberPad, edits: edits)
          LabeledField(title: "api_hash", text: $config.config.mtproto.apiHash, placeholder: "32 位十六进制", secure: true, edits: edits)
          Text("凭据保存在 Keychain；数据库用随机密钥加密。")
            .font(.caption2).foregroundStyle(.secondary)
        }

        ListRowCard {
          SectionHeader(title: "登录", systemImage: "phone.badge.checkmark")
          LabeledField(title: "手机号（带国家码）", text: $phone, placeholder: "+8613800000000", keyboard: .phonePad)
          Button("发送验证码 / 登录") {
            edits.flush()
            Haptics.tap()
            config.saveNow()
            account.start(config.config.mtproto)
            account.login(phone: phone)
          }
          .buttonStyle(.glassProminent)

          if account.stage == .waitCode {
            LabeledField(title: "验证码", text: $code, placeholder: "12345", keyboard: .numberPad)
            Button("提交验证码") {
              Haptics.success()
              account.submitCode(code)
            }.buttonStyle(.glassProminent)
          }
          if account.stage == .waitPassword {
            LabeledField(title: "两步验证密码", text: $password, secure: true)
            Button("提交密码") {
              Haptics.success()
              account.submitPassword(password)
            }.buttonStyle(.glassProminent)
          }
          if account.isReady {
            Button("退出登录") {
              Haptics.warning()
              account.logout()
            }.buttonStyle(.glass)
          }
          if !account.codeHint.isEmpty {
            Text(account.codeHint).font(.caption).foregroundStyle(.secondary).routerFeedback(account.codeHint)
          }
        }

        ListRowCard {
          SectionHeader(title: "代理（重要）", systemImage: "network.badge.shield.half.filled")
          Text("同一 IP 大量转发最容易触发风控。建议给账号配代理。")
            .font(.caption2).foregroundStyle(.secondary)
          Toggle("启用代理", isOn: $config.config.mtproto.proxyEnabled)
          Picker("类型", selection: $config.config.mtproto.proxyType) {
            Text("SOCKS5").tag("socks5")
            Text("HTTP").tag("http")
            Text("MTProto").tag("mtproto")
          }
          .pickerStyle(.segmented)
          LabeledField(title: "服务器", text: $config.config.mtproto.proxyServer, placeholder: "127.0.0.1", edits: edits)
          LabeledField(title: "端口", text: Binding(
            get: { String(config.config.mtproto.proxyPort) },
            set: { config.config.mtproto.proxyPort = Int($0.filter(\.isNumber)) ?? config.config.mtproto.proxyPort }
          ), keyboard: .numberPad, edits: edits)
          if config.config.mtproto.proxyType == "mtproto" {
            LabeledField(title: "Secret", text: $config.config.mtproto.proxySecret, secure: true, edits: edits)
          }
          Button("保存并重连") {
            edits.flush()
            Haptics.success()
            config.saveNow()
            account.stop()
            account.start(config.config.mtproto)
          }.buttonStyle(.glassProminent)
        }
      }
      .padding(16)
    }
    .routerBackdrop()
    .scrollDismissesKeyboard(.interactively)
    .navigationTitle("个人账号")
    .navigationBarTitleDisplayMode(.inline)
    .navigationSubtitle(statusText)
  }

  private var statusText: String {
    switch account.stage {
    case .ready: return "已登录"
    case .waitPhone: return "等待手机号"
    case .waitCode: return "等待验证码"
    case .waitPassword: return "等待两步密码"
    case .closed: return "已退出"
    case .error: return "异常"
    default: return "未登录"
    }
  }

  private var statusColor: Color {
    switch account.stage {
    case .ready: return .green
    case .waitCode, .waitPassword: return .orange
    case .error: return .red
    default: return .gray
    }
  }
}

// 独家技术：自适应发送闸门监控
@available(iOS 26.0, *)
struct PacingSettingsView: View {
  @EnvironmentObject private var config: ConfigStore
  @State private var snap: AdaptiveSendGate.Snapshot?
  @ScaledMetric(relativeTo: .body) private var hourWidth: CGFloat = 44

  var body: some View {
    ScrollView {
      VStack(spacing: 16) {
        ListRowCard {
          SectionHeader(title: "自适应发送闸门", systemImage: "speedometer")
          Text("不是固定限流：每发一条都会根据结果动态收敛。受限自动加倍等待，连续失败自动降速，成功缓慢恢复。")
            .font(.caption).foregroundStyle(.secondary)
          if let s = snap {
            RouterFlow {
              StatusPill(title: "速率 \(Int(s.speedFactor * 100))%", color: s.speedFactor > 0.7 ? .green : (s.speedFactor > 0.4 ? .orange : .red))
              StatusPill(title: String(format: "条数 %.1f", s.countTokens), color: .blue)
              StatusPill(title: String(format: "字节 %.0fMB", s.byteTokens / 1024 / 1024), color: .blue)
            }
            if s.globalBackoffSeconds > 0 {
              Text(String(format: "全局退避中 %.0fs", s.globalBackoffSeconds)).font(.caption).foregroundStyle(.orange)
            }
          }
        }

        ListRowCard {
          SectionHeader(title: "配额", systemImage: "gauge.with.dots.needle.33percent")
          Stepper("每分钟条数 \(config.config.pacing.countPerMinute)", value: $config.config.pacing.countPerMinute, in: 1...60)
            .routerFeedback(config.config.pacing.countPerMinute, numeric: true)
          Stepper("每分钟字节 \(config.config.pacing.bytesPerMinute / 1024 / 1024)MB",
                  value: Binding(
                    get: { config.config.pacing.bytesPerMinute / 1024 / 1024 },
                    set: { config.config.pacing.bytesPerMinute = $0 * 1024 * 1024 }),
                  in: 1...500)
            .routerFeedback(config.config.pacing.bytesPerMinute, numeric: true)
          VStack(alignment: .leading, spacing: 5) {
            Text("抖动 \(String(format: "%.1f-%.1fs", config.config.pacing.jitterMin, config.config.pacing.jitterMax))").font(.caption)
              .routerFeedback(config.config.pacing.jitterMax, numeric: true)
            Slider(value: $config.config.pacing.jitterMax, in: 0...10, step: 0.2)
              .accessibilityLabel("最大抖动")
          }
          Stepper("失败降速阈值 \(config.config.pacing.degradeAfterFailures)", value: $config.config.pacing.degradeAfterFailures, in: 1...10)
            .routerFeedback(config.config.pacing.degradeAfterFailures, numeric: true)
          VStack(alignment: .leading, spacing: 5) {
            Text("降速系数 \(String(format: "%.2f", config.config.pacing.degradeFactor))").font(.caption)
              .routerFeedback(config.config.pacing.degradeFactor, numeric: true)
            Slider(value: $config.config.pacing.degradeFactor, in: 0.1...1, step: 0.05)
              .accessibilityLabel("降速系数")
          }
          Stepper("FLOOD 退避上限 \(Int(config.config.pacing.floodBackoffCap / 60)) 分钟",
                  value: Binding(
                    get: { Int(config.config.pacing.floodBackoffCap / 60) },
                    set: { config.config.pacing.floodBackoffCap = Double($0 * 60) }),
                  in: 5...180, step: 5)
            .routerFeedback(config.config.pacing.floodBackoffCap, numeric: true)
          Button("应用设置", action: apply)
            .buttonStyle(.glassProminent).controlSize(.large)
        }

        ListRowCard {
          SectionHeader(title: "静默时段", systemImage: "moon.zzz")
          Text("选中小时会把发送速率压到 1/3，减少 24 小时在线搬运的特征。")
            .font(.caption2).foregroundStyle(.secondary)
          LazyVGrid(columns: [GridItem(.adaptive(minimum: max(44, hourWidth)), spacing: 8)], spacing: 8) {
            ForEach(0..<24, id: \.self) { h in
              let on: Bool = config.config.pacing.quietHours.contains(h)
              Button {
                Haptics.tap()
                if on {
                  config.config.pacing.quietHours.removeAll { $0 == h }
                } else {
                  config.config.pacing.quietHours.append(h)
                }
              } label: {
                Text("\(h)").font(.body.monospacedDigit().weight(on ? .bold : .regular))
                  .frame(maxWidth: .infinity, minHeight: 44)
                  .background((on ? Color.indigo : Color.primary).opacity(on ? 0.28 : 0.05), in: .rect(cornerRadius: 10))
                  .overlay {
                    if on { RoundedRectangle(cornerRadius: 10).strokeBorder(.indigo, lineWidth: 1.5) }
                  }
                  .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .accessibilityLabel("\(h) 点")
              .accessibilityAddTraits(on ? .isSelected : [])
              .routerFeedback(on)
            }
          }
        }
      }
      .padding(16)
    }
    .routerBackdrop()
    .navigationTitle("发送节奏")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("应用设置", systemImage: "checkmark", action: apply)
      }
    }
    .task {
      while !Task.isCancelled {
        snap = await AdaptiveSendGate.shared.snapshot()
        try? await Task.sleep(for: .seconds(3))
      }
    }
  }

  private func apply() {
    Haptics.success()
    config.saveNow()
    Task { await AdaptiveSendGate.shared.update(config.config.pacing) }
  }
}
