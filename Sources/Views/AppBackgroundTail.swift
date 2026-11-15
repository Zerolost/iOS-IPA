import SwiftUI
import UIKit
import Combine

@available(iOS 26.0, *)
struct AppBackground: View {
  @EnvironmentObject private var bg: BackgroundStore

  var body: some View {
    let screen: CGSize = UIScreen.main.bounds.size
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
    .frame(width: screen.width, height: screen.height)
    .fixedSize(horizontal: true, vertical: true)
    .clipped()
    .ignoresSafeArea(.all)
    .ignoresSafeArea(.keyboard)
    .allowsHitTesting(false)
  }
}

@available(iOS 26.0, *)
extension View {
  func routerBackdrop() -> some View {
    self
      .scrollContentBackground(.hidden)
      .background(alignment: .top) {
        AppBackground()
          .ignoresSafeArea(.keyboard, edges: .bottom)
          .allowsHitTesting(false)
      }
  }

  /// iOS 26 官方 ScrollEdgeEffectStyle.soft，由系统绘制
  func softScrollEdges() -> some View {
    self.scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
  }
}

/// 把背景装进独立 UIWindow，SwiftUI 布局（含键盘）完全碰不到它
@available(iOS 26.0, *)
struct BackdropInstaller: UIViewRepresentable {
  func makeUIView(context: Context) -> UIView {
    let v: UIView = UIView(frame: .zero)
    v.isUserInteractionEnabled = false
    v.backgroundColor = .clear
    DispatchQueue.main.async {
      guard let scene: UIWindowScene = v.window?.windowScene else { return }
      Task { @MainActor in BackdropWindow.install(in: scene) }
    }
    return v
  }

  func updateUIView(_ uiView: UIView, context: Context) {
    DispatchQueue.main.async {
      guard let scene: UIWindowScene = uiView.window?.windowScene else { return }
      Task { @MainActor in BackdropWindow.install(in: scene) }
    }
  }
}

/// 背景画在独立 UIWindow 的原生 UIImageView：不参与 SwiftUI 布局，键盘/滚动都不影响
@available(iOS 26.0, *)
@MainActor
enum BackdropWindow {
  private static var backdrop: UIWindow?
  private static var imageView: UIImageView?
  private static var bag: Set<AnyCancellable> = []

  static func install(in scene: UIWindowScene) {
    guard backdrop == nil else { return }
    let window: UIWindow = UIWindow(windowScene: scene)
    window.windowLevel = UIWindow.Level(rawValue: -1)
    window.isUserInteractionEnabled = false
    window.frame = scene.screen.bounds
    window.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    window.backgroundColor = .black

    let view: UIImageView = UIImageView(frame: window.bounds)
    view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.contentMode = .scaleAspectFill
    view.clipsToBounds = true
    view.isUserInteractionEnabled = false
    window.addSubview(view)
    window.isHidden = false
    window.isOpaque = true

    // 主窗口透明，背景才透得出来
    for other in scene.windows where other !== window {
      other.backgroundColor = .clear
      other.rootViewController?.view.backgroundColor = .clear
      other.rootViewController?.view.isOpaque = false
    }

    backdrop = window
    imageView = view
    refresh()

    // 模式 / 纯色变化时只换图，不重建窗口
    BackgroundStore.shared.objectWillChange
      .receive(on: DispatchQueue.main)
      .sink { _ in
        Task { @MainActor in BackdropWindow.refresh() }
      }
      .store(in: &bag)
  }

  static func refresh() {
    let store: BackgroundStore = BackgroundStore.shared
    guard let view: UIImageView = imageView else { return }
    switch store.mode {
    case .photo:
      view.backgroundColor = .black
      view.image = store.photo ?? AppBackdrop.image(mode: .aurora)
    case .solid:
      view.image = nil
      view.backgroundColor = UIColor(hexString: store.solidHex)
    case .midnight:
      view.backgroundColor = .black
      view.image = AppBackdrop.image(mode: .midnight)
    case .aurora:
      view.backgroundColor = .black
      view.image = AppBackdrop.image(mode: .aurora)
    }
  }
}

private extension UIColor {
  convenience init(hexString: String) {
    let cleaned: String = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    var value: UInt64 = 0
    Scanner(string: cleaned).scanHexInt64(&value)
    self.init(red: CGFloat((value >> 16) & 0xFF) / 255,
              green: CGFloat((value >> 8) & 0xFF) / 255,
              blue: CGFloat(value & 0xFF) / 255,
              alpha: 1)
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
