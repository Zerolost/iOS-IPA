import SwiftUI
import UIKit

@available(iOS 26.0, *)
struct AppBackground: View {
  @EnvironmentObject private var bg: BackgroundStore
  @Environment(\.colorScheme) private var scheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Color(uiColor: .systemBackground)
      .overlay {
        if bg.mode == .solid {
          Color(hex: bg.solidHex)
        } else {
          Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .contentTransition(.opacity)
        }
      }
      .clipped()
      .overlay {
        if bg.mode == .solid || (bg.mode == .photo && bg.photo != nil) {
          let edge: Color = veil(edge: true)
          let center: Color = veil(edge: false)
          LinearGradient(stops: [
            .init(color: edge, location: 0), .init(color: center, location: 0.22),
            .init(color: center, location: 0.8), .init(color: edge, location: 1)
          ], startPoint: .top, endPoint: .bottom)
        } else if contrast == .increased || reduceTransparency {
          Color(uiColor: .systemBackground).opacity(0.28)
        }
      }
      .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: bg.mode)
      .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: bg.photo.map(ObjectIdentifier.init))
      .ignoresSafeArea()
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }

  private var image: UIImage {
    if bg.mode == .photo, let photo: UIImage = bg.photo { return photo }
    return AppBackdrop.image(mode: bg.mode == .midnight ? .midnight : .aurora, scheme: scheme)
  }

  private func veil(edge: Bool) -> Color {
    let dark: Bool = scheme == .dark
    let reinforced: Bool = contrast == .increased || reduceTransparency
    let tint: Color = dark ? Color(red: 0.02, green: 0.04, blue: 0.10) : Color(red: 0.95, green: 0.97, blue: 1)
    let opacity: Double = edge ? (dark ? 0.72 : 0.82) : (bg.mode == .solid ? 0 : 0.12)
    return tint.opacity(min(1, opacity + (reinforced ? 0.18 : 0)))
  }
}

@available(iOS 26.0, *)
extension View {
  func routerBackdrop() -> some View {
    self
      .scrollContentBackground(.hidden)
      .softScrollEdges()
      .background { AppBackground() }
  }

  /// iOS 26 官方 ScrollEdgeEffectStyle.soft，由系统绘制
  func softScrollEdges() -> some View {
    self.scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
  }
}

extension Color {
  init(hex: String) {
    let cleaned: String = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    var value: UInt64 = 0
    Scanner(string: cleaned).scanHexInt64(&value)
    let r: Double = Double((value >> 16) & 0xFF) / 255
    let g: Double = Double((value >> 8) & 0xFF) / 255
    let b: Double = Double(value & 0xFF) / 255
    self.init(red: r, green: g, blue: b)
  }
}
