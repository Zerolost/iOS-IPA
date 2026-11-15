import SwiftUI
import UIKit

@available(iOS 26.0, *)
struct GlassCard<Content: View>: View {
  let spacing: CGFloat
  let content: Content

  init(spacing: CGFloat = 14, @ViewBuilder content: () -> Content) {
    self.spacing = spacing
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: spacing) {
      content
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(18)
    // 承载底框保持静止：不加 .interactive()，长按不产生弹性/高光
    .glassEffect(.regular.tint(Color(red: 0.36, green: 0.60, blue: 1.0).opacity(0.06)), in: .rect(cornerRadius: 22))
  }
}

@available(iOS 26.0, *)
struct StatusPill: View {
  let title: String
  let color: Color

  var body: some View {
    Text(title)
      .font(.caption.weight(.semibold))
      .padding(.horizontal, 12)
      .padding(.vertical, 7)
      .background {
        Capsule(style: .continuous).fill(color.opacity(0.18))
      }
      .overlay {
        Capsule(style: .continuous).strokeBorder(color.opacity(0.28), lineWidth: 0.7)
      }
  }
}

@available(iOS 26.0, *)
struct SectionHeader: View {
  let title: String
  let systemImage: String

  var body: some View {
    Label(title, systemImage: systemImage)
      .font(.headline)
      .foregroundStyle(.secondary)
      .textCase(nil)
  }
}

/// 列表行专用轻量卡片：不用实时玻璃，滚动时不产生模糊采样开销
@available(iOS 26.0, *)
struct ListRowCard<Content: View>: View {
  let spacing: CGFloat
  let content: Content

  init(spacing: CGFloat = 10, @ViewBuilder content: () -> Content) {
    self.spacing = spacing
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: spacing) {
      content
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(15)
    .background {
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .fill(Color.white.opacity(0.045))
    }
    .overlay {
      RoundedRectangle(cornerRadius: 18, style: .continuous)
        .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.8)
    }
  }
}

@available(iOS 26.0, *)
struct LabeledField: View {
  let title: String
  @Binding var text: String
  var placeholder: String = ""
  var secure: Bool = false
  var keyboard: UIKeyboardType = .default

  // 本地缓冲：打字时只更新本地，防抖后才回写 config，
  // 避免每敲一个字就触发整个 SettingsView（含 10+ 玻璃卡片）重绘。
  @State private var local: String = ""
  @State private var debounceTask: Task<Void, Never>?
  @FocusState private var focused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
      Group {
        if secure {
          SecureField(placeholder, text: $local)
        } else {
          TextField(placeholder, text: $local)
        }
      }
      .focused($focused)
      .keyboardType(keyboard)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .padding(12)
      .glassEffect(.regular, in: .rect(cornerRadius: 12))
      .onChange(of: local) { _, value in
        guard focused else { return }
        debounceTask?.cancel()
        debounceTask = Task {
          try? await Task.sleep(for: .milliseconds(320))
          guard !Task.isCancelled else { return }
          if text != value { text = value }
        }
      }
      .onChange(of: focused) { _, isFocused in
        if !isFocused, text != local { text = local }
      }
      .onAppear { local = text }
      .onChange(of: text) { _, value in
        if !focused, value != local { local = value }
      }
    }
  }
}
