import SwiftUI
import UIKit

@available(iOS 26.0, *)
struct RouterFlow: Layout {
  var spacing: CGFloat = 8

  func makeCache(subviews: Subviews) -> [CGSize] {
    subviews.map { $0.sizeThatFits(.unspecified) }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
    arrange(width: proposal.width, origin: nil, subviews: subviews, ideal: cache)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
    _ = arrange(width: bounds.width, origin: bounds.origin, subviews: subviews, ideal: cache)
  }

  private func arrange(width: CGFloat?, origin: CGPoint?, subviews: Subviews, ideal: [CGSize]) -> CGSize {
    let limit: CGFloat = max(0, width ?? .infinity)
    var x: CGFloat = 0
    var y: CGFloat = 0
    var height: CGFloat = 0
    var used: CGFloat = 0
    for (index, view) in subviews.enumerated() {
      var size: CGSize = ideal[index]
      if size.width > limit {
        size = view.sizeThatFits(ProposedViewSize(width: limit, height: nil))
      }
      if x > 0 && x + size.width > limit {
        x = 0
        y += height + spacing
        height = 0
      }
      if let origin {
        view.place(at: CGPoint(x: origin.x + x, y: origin.y + y), anchor: .topLeading, proposal: ProposedViewSize(size))
      }
      used = max(used, x + size.width)
      x += size.width + spacing
      height = max(height, size.height)
    }
    return CGSize(width: used, height: y + height)
  }
}

@available(iOS 26.0, *)
struct GlassCard<Content: View>: View {
  @Environment(\.accessibilityReduceTransparency) private var opaque
  @Environment(\.colorSchemeContrast) private var contrast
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
    .padding(16)
    .background {
      RoundedRectangle(cornerRadius: 24, style: .continuous)
        .fill(Color(uiColor: .secondarySystemGroupedBackground).opacity(opaque || contrast == .increased ? 1 : 0.66))
    }
    // 承载底框保持静止：不加 .interactive()，长按不产生弹性/高光
    .glassEffect(opaque ? .identity : .regular.tint(.cyan.opacity(0.06)), in: .rect(cornerRadius: 24))
  }
}

@available(iOS 26.0, *)
private struct RouterFeedback<Value: Equatable>: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let value: Value
  let numeric: Bool

  func body(content: Content) -> some View {
    content
      .contentTransition(numeric && !reduceMotion ? .numericText() : .opacity)
      .animation(reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.24), value: value)
  }
}

@available(iOS 26.0, *)
extension View {
  func routerFeedback<Value: Equatable>(_ value: Value, numeric: Bool = false) -> some View {
    modifier(RouterFeedback(value: value, numeric: numeric))
  }
}

@available(iOS 26.0, *)
struct RouterLink<Destination: View>: View {
  @Namespace private var source
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let title: String
  var systemImage: String? = nil
  var iconOnly: Bool = false
  var detail: String? = nil
  @ViewBuilder let destination: () -> Destination

  var body: some View {
    NavigationLink {
      if reduceMotion {
        destination()
      } else {
        destination().navigationTransition(.zoom(sourceID: title, in: source))
      }
    } label: {
      Group {
        if iconOnly, let systemImage {
          Label(title, systemImage: systemImage).labelStyle(.iconOnly)
        } else {
          HStack(spacing: 12) {
            if let systemImage {
              Image(systemName: systemImage)
                .font(.body.weight(.medium))
                .foregroundStyle(.tint)
                .frame(minWidth: 30, minHeight: 30)
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
              Text(title).font(.body.weight(.medium)).foregroundStyle(Color.primary)
              if let detail, !detail.isEmpty {
                Text(detail).font(.footnote).foregroundStyle(Color.secondary)
              }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(Color.secondary).accessibilityHidden(true)
          }
          .padding(.vertical, 6)
          .frame(minHeight: 48)
          .contentShape(Rectangle())
        }
      }
      .matchedTransitionSource(id: title, in: source)
    }
  }
}

@available(iOS 26.0, *)
struct RouterEditorActions: ToolbarContent {
  @Environment(\.dismiss) private var dismiss
  var confirmation: String = "保存"
  var available: Bool = true
  let save: () -> Void

  var body: some ToolbarContent {
    ToolbarItem(placement: .cancellationAction) {
      Button("取消", role: .cancel) { Haptics.tap(); dismiss() }
    }
    ToolbarItem(placement: .confirmationAction) {
      Button(confirmation, action: save)
        .buttonStyle(.glassProminent)
        .disabled(!available)
        .routerFeedback(confirmation)
        .routerFeedback(available)
    }
  }
}

@available(iOS 26.0, *)
struct RouterDelete: View {
  let title: String
  let action: () -> Void
  @State private var confirming: Bool = false

  var body: some View {
    Button(role: .destructive) { confirming = true } label: {
      Label("删除", systemImage: "trash").labelStyle(.iconOnly)
    }
    .accessibilityLabel(title)
    .buttonStyle(.glass)
    .confirmationDialog(title, isPresented: $confirming, titleVisibility: .visible) {
      Button("删除", role: .destructive, action: action)
      Button("取消", role: .cancel) {}
    }
  }
}

@available(iOS 26.0, *)
struct StatusPill: View {
  let title: String
  let color: Color

  var body: some View {
    Text(title)
      .font(.caption.weight(.semibold))
      .padding(.horizontal, 10)
      .padding(.vertical, 6)
      .background {
        Capsule(style: .continuous).fill(color.opacity(0.18))
      }
      .overlay {
        Capsule(style: .continuous).strokeBorder(color.opacity(0.28), lineWidth: 0.7)
      }
      .routerFeedback(title)
  }
}

@available(iOS 26.0, *)
struct KeepAliveStatus: View {
  @ObservedObject var service: KeepAliveService
  var detailed: Bool = false

  var body: some View {
    RouterFlow {
      if detailed {
        StatusPill(title: service.isActive ? "音频保活中" : "未保活", color: service.isActive ? .green : .gray)
        StatusPill(title: service.protectedDataAvailable ? "数据可读" : "锁定", color: service.protectedDataAvailable ? .blue : .orange)
        StatusPill(title: service.lowPowerMode ? "低电量" : "正常供电", color: service.lowPowerMode ? .orange : .green)
      } else {
        StatusPill(title: service.lowPowerMode ? "低电量模式" : "正常供电", color: service.lowPowerMode ? .orange : .blue)
        StatusPill(title: service.isActive ? "保活中" : "未保活", color: service.isActive ? .green : .gray)
      }
    }
  }
}

@available(iOS 26.0, *)
struct SectionHeader: View {
  let title: String
  let systemImage: String

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: systemImage)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.tint)
        .frame(minWidth: 30, minHeight: 30)
        .padding(2)
        .background(Color.accentColor.opacity(0.12), in: .rect(cornerRadius: 10))
        .accessibilityHidden(true)
      Text(title).font(.headline.weight(.semibold))
    }
    .accessibilityAddTraits(.isHeader)
    .textCase(nil)
  }
}

@available(iOS 26.0, *)
private struct RouterSurface: ViewModifier {
  @Environment(\.accessibilityReduceTransparency) private var opaque
  @Environment(\.colorSchemeContrast) private var contrast
  let radius: CGFloat

  func body(content: Content) -> some View {
    let strong: Bool = contrast == .increased
    let outline: RoundedRectangle = RoundedRectangle(cornerRadius: radius, style: .continuous)
    content
      .background {
        outline.fill(Color(uiColor: .secondarySystemGroupedBackground).opacity(opaque || strong ? 1 : 0.88))
      }
      .overlay {
        outline.strokeBorder(Color.primary.opacity(strong ? 0.35 : 0.09), lineWidth: strong ? 1 : 0.7)
          .allowsHitTesting(false)
      }
  }
}

@available(iOS 26.0, *)
extension View {
  func routerSurface(radius: CGFloat = 20) -> some View {
    modifier(RouterSurface(radius: radius))
  }

  func routerPageInsets() -> some View {
    self
      .frame(maxWidth: 720, alignment: .leading)
      .padding(16)
      .frame(maxWidth: .infinity)
  }

  func routerInput(focused: Bool = false) -> some View {
    modifier(RouterInputSurface(focused: focused))
  }
}

@available(iOS 26.0, *)
private struct RouterInputSurface: ViewModifier {
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceTransparency) private var opaque
  let focused: Bool

  func body(content: Content) -> some View {
    let strong: Bool = contrast == .increased || opaque
    let shape: RoundedRectangle = RoundedRectangle(cornerRadius: 13, style: .continuous)
    let outline: Color = focused ? .accentColor : Color.primary.opacity(strong ? 0.4 : 0.12)
    content
      .background {
        shape.fill(strong ? Color(uiColor: .systemBackground) : Color.primary.opacity(0.055))
      }
      .overlay {
        shape.strokeBorder(outline, lineWidth: focused ? 1.5 : 1).allowsHitTesting(false)
      }
  }
}

@available(iOS 26.0, *)
struct RouterEmpty: View {
  let title: String
  let systemImage: String
  let detail: String

  var body: some View {
    ContentUnavailableView {
      Label(title, systemImage: systemImage)
    } description: {
      Text(detail)
    }
    .frame(maxWidth: .infinity)
    .routerSurface()
    .transition(.opacity)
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
    .padding(16)
    .routerSurface()
  }
}

@MainActor
final class FieldEdits {
  private var field: String?
  private var pending: (() -> Void)?
  private var writer: Task<Void, Never>?

  func stage(_ title: String, target: Binding<String>, value: String) {
    if field != title { flush() }
    writer?.cancel()
    field = title
    pending = {
      if target.wrappedValue != value { target.wrappedValue = value }
    }
    writer = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(320))
      guard !Task.isCancelled else { return }
      self?.flush()
    }
  }

  func flush(_ title: String? = nil) {
    guard title == nil || title == field else { return }
    writer?.cancel()
    writer = nil
    let commit: (() -> Void)? = pending
    pending = nil
    field = nil
    commit?()
  }
}

@available(iOS 26.0, *)
struct LabeledField: View {
  let title: String
  @Binding var text: String
  var placeholder: String = ""
  var secure: Bool = false
  var keyboard: UIKeyboardType = .default

  var edits: FieldEdits? = nil
  @State private var local: String = ""
  @FocusState private var focused: Bool

  private var input: Binding<String> {
    guard let edits else { return $text }
    return Binding(get: { local }, set: { value in
      local = value
      edits.stage(title, target: $text, value: value)
    })
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
      Group {
        if secure {
          SecureField(placeholder, text: input)
        } else {
          TextField(placeholder, text: input)
        }
      }
      .accessibilityLabel(title)
      .focused($focused)
      .keyboardType(keyboard)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .padding(12)
      .frame(minHeight: 44)
      .routerInput(focused: focused)
      .onSubmit { edits?.flush(title) }
      .onChange(of: focused) { _, active in
        if !active { edits?.flush(title) }
      }
      .onDisappear { edits?.flush(title) }
      .onAppear { if edits != nil { local = text } }
      .onChange(of: text) { _, value in
        if edits != nil, !focused, value != local { local = value }
      }
    }
  }
}
