import SwiftUI
import UIKit
import Combine
import PhotosUI

// 背景模式
enum BackgroundMode: String, Codable, CaseIterable, Identifiable {
  case aurora      // 深海极光（默认）
  case midnight    // 极夜（更暗更纯）
  case solid       // 纯色
  case photo       // 自定义图片

  var id: String { rawValue }
  var label: String {
    switch self {
    case .aurora: return "深海极光"
    case .midnight: return "极夜"
    case .solid: return "纯色"
    case .photo: return "自定义图片"
    }
  }
}

@MainActor
final class BackgroundStore: ObservableObject {
  static let shared: BackgroundStore = BackgroundStore()
  @Published var mode: BackgroundMode = .aurora {
    didSet { saveMeta() }
  }
  @Published var solidHex: String = "#0B1220" {
    didSet { saveMeta() }
  }
  @Published private(set) var photo: UIImage?

  private let dir: URL
  private let metaURL: URL
  private let photoURL: URL

  init() {
    let base: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    dir = base
    metaURL = base.appendingPathComponent("bg-meta.json")
    photoURL = base.appendingPathComponent("bg-photo.jpg")
    load()
  }

  private func load() {
    if let data: Data = try? Data(contentsOf: metaURL),
       let meta: [String: String] = try? JSONDecoder().decode([String: String].self, from: data) {
      if let m: String = meta["mode"], let v: BackgroundMode = BackgroundMode(rawValue: m) { mode = v }
      if let hex: String = meta["solid"] { solidHex = hex }
    }
    if let data: Data = try? Data(contentsOf: photoURL) {
      photo = UIImage(data: data)
    }
  }

  private func saveMeta() {
    let meta: [String: String] = ["mode": mode.rawValue, "solid": solidHex]
    if let data: Data = try? JSONEncoder().encode(meta) {
      try? data.write(to: metaURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
  }

  func setPhoto(_ data: Data) {
    guard let img: UIImage = UIImage(data: data) else { return }
    // 缩到 1600 长边，控制内存
    let resized: UIImage = img.resized(maxSide: 1600)
    guard let jpeg: Data = resized.jpegData(compressionQuality: 0.9) else { return }
    try? jpeg.write(to: photoURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    photo = UIImage(data: jpeg)
    mode = .photo
  }

  func clearPhoto() {
    try? FileManager.default.removeItem(at: photoURL)
    photo = nil
    if mode == .photo { mode = .aurora }
  }
}

extension UIImage {
  func resized(maxSide: CGFloat) -> UIImage {
    let longest: CGFloat = max(size.width, size.height)
    guard longest > maxSide else { return self }
    let scale: CGFloat = maxSide / longest
    let target: CGSize = CGSize(width: size.width * scale, height: size.height * scale)
    let format: UIGraphicsImageRendererFormat = UIGraphicsImageRendererFormat.preferred()
    format.scale = 1
    return UIGraphicsImageRenderer(size: target, format: format).image { _ in
      draw(in: CGRect(origin: .zero, size: target))
    }
  }
}
