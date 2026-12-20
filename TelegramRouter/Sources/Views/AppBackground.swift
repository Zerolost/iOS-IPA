import SwiftUI
import UIKit

/// 全局静态背景：固定尺寸一次性渲染成位图，滚动零重绘。
/// 注意：不能用 GeometryReader 取尺寸（在 TabView.background 里会拿到 0×0，导致背景不显示）。
@available(iOS 26.0, *)
enum AppBackdrop {
  static let renderSize: CGSize = CGSize(width: 1290, height: 2796)
  private static let cache: NSCache<NSString, UIImage> = {
    let images: NSCache<NSString, UIImage> = NSCache()
    images.countLimit = 2
    return images
  }()

  static func image(mode: BackgroundMode, scheme: ColorScheme = .dark) -> UIImage {
    let night: Bool = scheme == .dark
    let key: NSString = (mode.rawValue + (night ? ".night" : ".day")) as NSString
    if let hit: UIImage = cache.object(forKey: key) { return hit }
    let image: UIImage = render(midnight: mode == .midnight, night: night)
    cache.setObject(image, forKey: key)
    return image
  }

  private static func render(midnight: Bool, night: Bool) -> UIImage {
    let size: CGSize = renderSize
    let w: CGFloat = size.width
    let h: CGFloat = size.height
    let format: UIGraphicsImageRendererFormat = UIGraphicsImageRendererFormat.preferred()
    format.scale = 1
    format.preferredRange = .standard
    format.opaque = true
    let renderer: UIGraphicsImageRenderer = UIGraphicsImageRenderer(size: size, format: format)
    return renderer.image { ctx in
      let cg: CGContext = ctx.cgContext

      let palette: [UIColor]
      if night {
        palette = midnight
          ? [rgb(4, 8, 17), rgb(10, 19, 37), rgb(5, 10, 22), rgb(11, 16, 32), rgb(3, 6, 15)]
          : [rgb(5, 27, 47), rgb(10, 65, 88), rgb(13, 24, 54), rgb(19, 33, 67), rgb(9, 15, 36)]
      } else {
        palette = midnight
          ? [rgb(218, 226, 243), rgb(200, 214, 236), rgb(239, 242, 249), rgb(219, 225, 241), rgb(232, 236, 247)]
          : [rgb(216, 242, 253), rgb(173, 222, 245), rgb(237, 246, 255), rgb(212, 232, 252), rgb(235, 235, 252)]
      }
      let space: CGColorSpace = CGColorSpaceCreateDeviceRGB()
      if let base: CGGradient = CGGradient(colorsSpace: space, colors: palette.map(\.cgColor) as CFArray,
                                           locations: [0, 0.18, 0.48, 0.82, 1]) {
        cg.drawLinearGradient(base, start: .zero, end: CGPoint(x: 0, y: h), options: [])
      }
      let tide: UIColor = midnight ? rgb(113, 151, 208) : rgb(16, 221, 192)
      let sky: UIColor = midnight ? rgb(122, 127, 211) : rgb(98, 110, 252)
      let depth: CGFloat = midnight ? 0.48 : 1
      drawGlow(cg, center: CGPoint(x: 0.03 * w, y: 0.17 * h), radius: 0.80 * w,
               color: tide.withAlphaComponent(depth * (night ? 0.42 : 0.55)))
      drawGlow(cg, center: CGPoint(x: w, y: 0.31 * h), radius: 0.92 * w,
               color: sky.withAlphaComponent(depth * 0.48))

      drawGlow(cg, center: CGPoint(x: 0.02 * w, y: 0.65 * h), radius: 0.8 * w,
               color: rgba(46, 128, 255, depth * 0.28))
      drawGlow(cg, center: CGPoint(x: 0.96 * w, y: 0.86 * h), radius: 0.74 * w,
               color: sky.withAlphaComponent(depth * 0.36))
      let crest: UIColor = night ? rgb(136, 246, 255) : .white
      drawAurora(cg, size: size, top: 0.12, slope: 0.12, bend: -0.15, color: crest.withAlphaComponent(depth * 0.54))
      drawAurora(cg, size: size, top: 0.27, slope: -0.17, bend: 0.13, color: tide.withAlphaComponent(depth * 0.48))
      if !midnight {
        drawAurora(cg, size: size, top: 0.38, slope: -0.12, bend: -0.11, color: sky.withAlphaComponent(0.42))
      }
      drawAurora(cg, size: size, top: 0.71, slope: 0.10, bend: 0.12, color: crest.withAlphaComponent(depth * 0.26))
      let whale: UIColor = night ? .white : rgb(23, 71, 139)
      drawWhale(cg, w: w, h: h, color: whale.withAlphaComponent(midnight ? 0.06 : 0.11))
      drawStars(cg, w: w, h: h)
    }
  }

  // MARK: - 绘制原语

  private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> UIColor {
    UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
  }

  private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> UIColor {
    UIColor(red: r / 255, green: g / 255, blue: b / 255, alpha: a)
  }

  private static func drawAurora(_ cg: CGContext, size: CGSize, top: CGFloat, slope: CGFloat,
                                 bend: CGFloat, color: UIColor) {
    let w: CGFloat = size.width
    let h: CGFloat = size.height
    let start: CGPoint = CGPoint(x: -0.04 * w, y: top * h)
    let end: CGPoint = CGPoint(x: 1.04 * w, y: (top + slope) * h)
    let ridge: CGMutablePath = CGMutablePath()
    ridge.move(to: start)
    ridge.addCurve(to: end, control1: CGPoint(x: 0.34 * w, y: (top + bend) * h),
                   control2: CGPoint(x: 0.64 * w, y: (top + slope - bend * 0.6) * h))
    let alpha: CGFloat = color.cgColor.alpha
    let weights: [CGFloat] = [0.12, 0.58, 0.08]
    let colors: [CGColor] = weights.map { weight in
      color.withAlphaComponent(alpha * weight).cgColor
    }
    cg.saveGState()
    cg.addPath(ridge)
    cg.setLineWidth(0.0016 * w)
    cg.setStrokeColor(color.cgColor)
    cg.strokePath()
    if let light: CGGradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 0.43, 1]) {
      ridge.addCurve(to: start, control1: CGPoint(x: 0.58 * w, y: end.y + 0.08 * h),
                     control2: CGPoint(x: 0.25 * w, y: start.y + (bend + 0.08) * h))
      ridge.closeSubpath()
      cg.addPath(ridge)
      cg.clip()
      cg.drawLinearGradient(light, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    cg.restoreGState()
  }

  private static func drawWhale(_ cg: CGContext, w: CGFloat, h: CGFloat, color: UIColor) {
    let s: CGFloat = w / 390.0
    let baseY: CGFloat = h * 0.905
    cg.saveGState()
    cg.setFillColor(color.cgColor)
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
    cache.removeAllObjects()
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
