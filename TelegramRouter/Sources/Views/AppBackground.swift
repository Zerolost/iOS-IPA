import SwiftUI
import UIKit

/// 全局静态背景：固定尺寸一次性渲染成位图，滚动零重绘。
/// 注意：不能用 GeometryReader 取尺寸（在 TabView.background 里会拿到 0×0，导致背景不显示）。
@available(iOS 26.0, *)
enum AppBackdrop {
  static let renderSize: CGSize = CGSize(width: 1290, height: 2796)
  private static var cache: [String: UIImage] = [:]
  private static let lock: NSLock = NSLock()

  static func image(mode: BackgroundMode) -> UIImage {
    let key: String = mode.rawValue
    lock.lock()
    defer { lock.unlock() }
    if let hit = cache[key] { return hit }
    let img: UIImage = render(mode: mode)
    cache[key] = img
    return img
  }

  private static func render(mode: BackgroundMode) -> UIImage {
    let size: CGSize = renderSize
    let w: CGFloat = size.width
    let h: CGFloat = size.height
    let renderer: UIGraphicsImageRenderer = UIGraphicsImageRenderer(
      size: size, format: UIGraphicsImageRendererFormat.preferred())
    return renderer.image { ctx in
      let cg: CGContext = ctx.cgContext

      // 底色
      let base: [CGColor] = mode == .midnight
        ? [rgb(2, 3, 8).cgColor, rgb(6, 10, 20).cgColor, rgb(2, 3, 7).cgColor]
        : [rgb(6, 12, 28).cgColor, rgb(12, 26, 52).cgColor, rgb(4, 9, 22).cgColor]
      if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: base as CFArray, locations: [0, 0.42, 1]) {
        cg.drawLinearGradient(g, start: CGPoint(x: w * 0.15, y: 0), end: CGPoint(x: w * 0.85, y: h), options: [])
      }

      // 极光：只在顶部 0~26%，强度足够肉眼可见
      drawAurora(cg, w: w, h: h,
                 start: CGPoint(x: -0.15 * w, y: 0.10 * h),
                 control: CGPoint(x: 0.45 * w, y: 0.01 * h),
                 end: CGPoint(x: 1.15 * w, y: 0.19 * h),
                 color: rgba(40, 220, 200, 0.85), width: 105)
      drawAurora(cg, w: w, h: h,
                 start: CGPoint(x: -0.10 * w, y: 0.21 * h),
                 control: CGPoint(x: 0.55 * w, y: 0.09 * h),
                 end: CGPoint(x: 1.10 * w, y: 0.30 * h),
                 color: rgba(58, 140, 255, 0.70), width: 140)
      if mode == .aurora {
        drawAurora(cg, w: w, h: h,
                   start: CGPoint(x: -0.05 * w, y: 0.36 * h),
                   control: CGPoint(x: 0.62 * w, y: 0.28 * h),
                   end: CGPoint(x: 1.05 * w, y: 0.44 * h),
                   color: rgba(150, 90, 245, 0.40), width: 165)
      }

      // 侧向光晕，给玻璃卡片折射色彩
      drawGlow(cg, center: CGPoint(x: 0.04 * w, y: 0.60 * h), radius: 0.80 * w,
               color: rgba(46, 128, 255, 0.30))
      drawGlow(cg, center: CGPoint(x: 0.98 * w, y: 0.88 * h), radius: 0.72 * w,
               color: rgba(140, 77, 235, 0.26))

      // 鲸鱼剪影
      drawWhale(cg, w: w, h: h, alpha: mode == .midnight ? 0.05 : 0.085)

      // 星点
      drawStars(cg, w: w, h: h)

      // 中部压暗：保证白字与卡片可读（但不至于黑成一片）
      let scrim: [CGColor] = [
        UIColor.black.withAlphaComponent(0).cgColor,
        UIColor.black.withAlphaComponent(0.34).cgColor,
        UIColor.black.withAlphaComponent(0.34).cgColor,
        UIColor.black.withAlphaComponent(0.10).cgColor,
        UIColor.black.withAlphaComponent(0).cgColor
      ]
      if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: scrim as CFArray, locations: [0, 0.16, 0.44, 0.68, 0.82]) {
        cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: h), options: [])
      }

      // 上下暗角
      let vignette: [CGColor] = [
        UIColor.black.withAlphaComponent(0.38).cgColor,
        UIColor.clear.cgColor,
        UIColor.clear.cgColor,
        UIColor.black.withAlphaComponent(0.34).cgColor
      ]
      if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: vignette as CFArray, locations: [0, 0.14, 0.82, 1]) {
        cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: h), options: [])
      }
    }
  }

  // MARK: - 绘制原语

  private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UIColor {
    UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
  }

  private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> UIColor {
    UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: a)
  }

  private static func drawAurora(_ cg: CGContext, w: CGFloat, h: CGFloat,
                                 start: CGPoint, control: CGPoint, end: CGPoint,
                                 color: UIColor, width: CGFloat) {
    let layers: [(CGFloat, CGFloat)] = [(3.2, 0.22), (2.0, 0.42), (1.2, 0.70), (0.6, 1.0)]
    for (mul, alpha) in layers {
      cg.saveGState()
      cg.setLineCap(.round)
      cg.setStrokeColor(color.withAlphaComponent(color.cgColor.alpha * alpha).cgColor)
      cg.setLineWidth(width * mul)
      cg.setBlendMode(.plusLighter)
      let path: CGMutablePath = CGMutablePath()
      path.move(to: start)
      path.addQuadCurve(to: end, control: control)
      cg.addPath(path)
      cg.strokePath()
      cg.restoreGState()
    }
  }

  private static func drawWhale(_ cg: CGContext, w: CGFloat, h: CGFloat, alpha: CGFloat) {
    let s: CGFloat = w / 390.0
    let baseY: CGFloat = h * 0.905
    cg.saveGState()
    cg.setFillColor(UIColor.white.withAlphaComponent(alpha).cgColor)
    let body: CGMutablePath = CGMutablePath()
    body.move(to: CGPoint(x: 40 * s, y: baseY))
    body.addCurve(to: CGPoint(x: 250 * s, y: baseY - 46 * s),
                  control1: CGPoint(x: 90 * s, y: baseY - 58 * s),
                  control2: CGPoint(x: 190 * s, y: baseY - 62 * s))
    body.addCurve(to: CGPoint(x: 300 * s, y: baseY - 12 * s),
                  control1: CGPoint(x: 285 * s, y: baseY - 40 * s),
                  control2: CGPoint(x: 305 * s, y: baseY - 26 * s))
    body.addCurve(to: CGPoint(x: 250 * s, y: baseY + 22 * s),
                  control1: CGPoint(x: 296 * s, y: baseY + 6 * s),
                  control2: CGPoint(x: 280 * s, y: baseY + 18 * s))
    body.addCurve(to: CGPoint(x: 40 * s, y: baseY),
                  control1: CGPoint(x: 180 * s, y: baseY + 40 * s),
                  control2: CGPoint(x: 90 * s, y: baseY + 26 * s))
    cg.addPath(body)
    cg.fillPath()
    let tail: CGMutablePath = CGMutablePath()
    tail.move(to: CGPoint(x: 44 * s, y: baseY))
    tail.addLine(to: CGPoint(x: -6 * s, y: baseY - 40 * s))
    tail.addQuadCurve(to: CGPoint(x: 16 * s, y: baseY + 2 * s), control: CGPoint(x: 2 * s, y: baseY - 12 * s))
    tail.addLine(to: CGPoint(x: -8 * s, y: baseY + 40 * s))
    tail.closeSubpath()
    cg.addPath(tail)
    cg.fillPath()
    cg.restoreGState()
  }

  private static func drawStars(_ cg: CGContext, w: CGFloat, h: CGFloat) {
    var rng: SeededRandom = SeededRandom(seed: 20261111)
    cg.saveGState()
    cg.setBlendMode(.plusLighter)
    for _ in 0..<170 {
      let x: CGFloat = CGFloat(rng.next()) * w
      let y: CGFloat = CGFloat(rng.next()) * h * 0.74
      let r: CGFloat = 0.8 + CGFloat(rng.next()) * 1.8
      let a: CGFloat = 0.06 + CGFloat(rng.next()) * 0.30
      cg.setFillColor(UIColor.white.withAlphaComponent(a).cgColor)
      cg.fillEllipse(in: CGRect(x: x, y: y, width: r * 2, height: r * 2))
    }
    cg.restoreGState()
  }

  private static func drawGlow(_ cg: CGContext, center: CGPoint, radius: CGFloat, color: UIColor) {
    let comps: [CGFloat] = color.cgColor.components ?? [1, 1, 1, 0]
    var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 0
    if comps.count >= 4 { r = comps[0]; g = comps[1]; b = comps[2]; a = comps[3] }
    let colors: [CGColor] = [
      UIColor(red: r, green: g, blue: b, alpha: a).cgColor,
      UIColor(red: r, green: g, blue: b, alpha: a * 0.38).cgColor,
      UIColor(red: r, green: g, blue: b, alpha: 0).cgColor
    ]
    if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 0.42, 1]) {
      cg.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }
  }

  static func invalidate() {
    lock.lock(); cache.removeAll(); lock.unlock()
  }
}

private struct SeededRandom {
  private var state: UInt64
  init(seed: UInt64) { state = seed &* 6364136223846793005 &+ 1442695040888963407 }
  mutating func next() -> Double {
    state = state &* 6364136223846793005 &+ 1442695040888963407
    return Double((state >> 33) & 0xFFFFFF) / Double(0xFFFFFF)
  }
}

// MARK: - 背景视图

@available(iOS 26.0, *)
struct AppBackground: View {
  @EnvironmentObject private var bg: BackgroundStore

  var body: some View {
    Group {
      switch bg.mode {
      case .photo:
        if let img: UIImage = bg.photo {
          Image(uiImage: img)
            .resizable()
            .aspectRatio(contentMode: .fill)
        } else {
          Image(uiImage: AppBackdrop.image(mode: .aurora))
            .resizable()
            .aspectRatio(contentMode: .fill)
        }
      case .solid:
        Color(hex: bg.solidHex)
      case .midnight:
        Image(uiImage: AppBackdrop.image(mode: .midnight))
          .resizable()
          .aspectRatio(contentMode: .fill)
      case .aurora:
        Image(uiImage: AppBackdrop.image(mode: .aurora))
          .resizable()
          .aspectRatio(contentMode: .fill)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .clipped()
    .ignoresSafeArea()
    .allowsHitTesting(false)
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

@available(iOS 26.0, *)
extension View {
  /// 页面透出背景（背景作为页面自身背景，确保不被 TabView 的不透明层盖住）
  func routerBackdrop() -> some View {
    self
      .scrollContentBackground(.hidden)
      .background { AppBackground() }
  }
}
