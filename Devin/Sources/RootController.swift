import UIKit
import WebKit
import AVFoundation

// iOS 26 Liquid Glass 工具：SDK 缺少 UIGlassEffect 时降级为毛玻璃

enum Glass {
  static func view(corner: CGFloat = 22) -> UIVisualEffectView {
    let v = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    v.layer.cornerRadius = corner
    v.layer.cornerCurve = .continuous
    v.clipsToBounds = true
    return v
  }
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
  func application(_ application: UIApplication,
                   configurationForConnecting connectingSceneSession: UISceneSession,
                   options: UIScene.ConnectionOptions) -> UISceneConfiguration {
    let c = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
    c.delegateClass = SceneDelegate.self
    return c
  }

  // devin://sessions 之类的深链 → 首页弹出对应页面
  func application(_ app: UIApplication, open url: URL,
                   options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    if url.scheme?.lowercased() == "devin" {
      var path: String = url.path
      if let h = url.host, !h.isEmpty, h != "open" { path = "/" + h + path }
      if let q = url.query { path += "?" + q }
      Echo.pendingDeepLink = path.isEmpty ? "/" : path
      SceneDelegate.current?.reopenHome()
      return true
    }
    return false
  }
}

// MARK: - 窗口

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  static weak var current: SceneDelegate?
  var window: UIWindow?
  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
    guard let ws = scene as? UIWindowScene else { return }
    Echo.start()
    KeepAlive.shared.start()
    let w = UIWindow(windowScene: ws)
    w.rootViewController = RootController()
    w.makeKeyAndVisible()
    window = w
    Self.current = self
  }

  // 收到深链时先收起浏览器，回到首页触发跳转
  func reopenHome() {
    guard let root = window?.rootViewController else { return }
    if root.presentedViewController != nil {
      root.dismiss(animated: false) { root.viewDidAppear(false) }
    } else {
      root.viewDidAppear(false)
    }
  }
}

// 静音音频保活：后台保持进程与 WKWebView 的 JS 计时器存活（代价是耗电）
final class KeepAlive {
  static let shared = KeepAlive()
  private var player: AVAudioPlayer?
  private var timer: Timer?

  func start() {
    NotificationCenter.default.addObserver(self, selector: #selector(onActive),
                                           name: UIApplication.didBecomeActiveNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(onBackground),
                                           name: UIApplication.didEnterBackgroundNotification, object: nil)
    play()
  }

  @objc private func onActive() {
    timer?.invalidate(); timer = nil
    restartIfNeeded()
  }

  // 进入后台后每 30 秒自检一次，播放器被系统掐掉就重新拉起
  @objc private func onBackground() {
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
      self?.restartIfNeeded()
    }
    RunLoop.main.add(timer!, forMode: .common)
  }

  func restartIfNeeded() {
    if let p = player, p.isPlaying { return }
    player = nil
    play()
  }

  private func play() {
    // 1 秒 8 kHz 单声道静音 WAV
    let header = Data([0x52,0x49,0x46,0x46,0x24,0x00,0x00,0x00,0x57,0x41,0x56,0x45,0x66,0x6d,0x74,0x20,
                       0x10,0x00,0x00,0x00,0x01,0x00,0x01,0x00,0x40,0x1f,0x00,0x00,0x80,0x3e,0x00,0x00,
                       0x02,0x00,0x10,0x00,0x64,0x61,0x74,0x61])
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
      let p = try AVAudioPlayer(data: header + Data(count: 16000))
      p.numberOfLoops = -1
      p.volume = 0
      p.prepareToPlay()
      p.play()
      player = p
    } catch {
      player = nil
    }
  }
}

// MARK: - 首页

final class RootController: UIViewController {
  private let hero = UILabel()
  private let card = Glass.view()
  private let field = UITextField()
  private let openBtn = UIButton(type: .system)
  private let gradient = CAGradientLayer()

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground

    gradient.colors = [UIColor.systemIndigo.withAlphaComponent(0.30).cgColor,
                       UIColor.systemTeal.withAlphaComponent(0.14).cgColor,
                       UIColor.clear.cgColor]
    gradient.startPoint = CGPoint(x: 0.1, y: 0)
    gradient.endPoint = CGPoint(x: 0.9, y: 1)
    view.layer.addSublayer(gradient)

    hero.text = "Devin"
    hero.font = .systemFont(ofSize: 46, weight: .bold)
    hero.textAlignment = .center
    hero.textColor = .label

    let sub = UILabel()
    sub.text = "本机反向代理 Web 挂载 · 独立 Cookie 会话"
    sub.font = .preferredFont(forTextStyle: .footnote)
    sub.textColor = .secondaryLabel
    sub.textAlignment = .center
    sub.numberOfLines = 0

    field.placeholder = "路径，例如 /org/acme"
    field.borderStyle = .none
    field.autocapitalizationType = .none
    field.autocorrectionType = .no
    field.keyboardType = .URL
    field.returnKeyType = .go
    field.clearButtonMode = .whileEditing
    field.font = .systemFont(ofSize: 17)
    field.textColor = .label
    field.addTarget(self, action: #selector(submit), for: .editingDidEndOnExit)

    openBtn.setTitle(" 打开", for: .normal)
    openBtn.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
    openBtn.setImage(UIImage(systemName: "arrow.up.right"), for: .normal)
    openBtn.tintColor = .white
    openBtn.backgroundColor = .systemIndigo
    openBtn.layer.cornerRadius = 18
    openBtn.layer.cornerCurve = .continuous
    openBtn.contentEdgeInsets = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 16)
    openBtn.addTarget(self, action: #selector(submit), for: .touchUpInside)
    openBtn.setContentHuggingPriority(.required, for: .horizontal)

    let row = UIStackView(arrangedSubviews: [field, openBtn])
    row.spacing = 10
    row.alignment = .center
    card.contentView.addSubview(row)
    row.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor, constant: 18),
      row.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor, constant: -10),
      row.topAnchor.constraint(equalTo: card.contentView.topAnchor, constant: 10),
      row.bottomAnchor.constraint(equalTo: card.contentView.bottomAnchor, constant: -10),
      field.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
    ])

    let quick = UIStackView()
    quick.axis = .horizontal
    quick.spacing = 8
    quick.distribution = .fillEqually
    for (title, path) in [("应用", "/"), ("会话", "/sessions"), ("设置", "/settings"), ("文档", "/docs")] {
      let b = UIButton(type: .system)
      b.setTitle(title, for: .normal)
      b.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
      b.backgroundColor = .secondarySystemBackground
      b.layer.cornerRadius = 14
      b.layer.cornerCurve = .continuous
      b.tag = quick.subviews.count
      quickPaths.append(path)
      b.addTarget(self, action: #selector(quickTap(_:)), for: .touchUpInside)
      b.heightAnchor.constraint(equalToConstant: 42).isActive = true
      quick.addArrangedSubview(b)
    }

    let stack = UIStackView(arrangedSubviews: [hero, sub, card, quick])
    stack.axis = .vertical
    stack.spacing = 18
    stack.setCustomSpacing(6, after: hero)
    stack.setCustomSpacing(30, after: sub)
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
      stack.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -30),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // devin://org/acme?x=1 → 直接打开对应路径
    if let pending = Echo.pendingDeepLink {
      Echo.pendingDeepLink = nil
      guard presentedViewController == nil else { return }
      let vc = BrowserController(path: pending)
      vc.modalPresentationStyle = .fullScreen
      present(vc, animated: true)
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    gradient.frame = view.bounds
    CATransaction.commit()
  }

  private var quickPaths: [String] = []

  @objc private func quickTap(_ sender: UIButton) {
    let i = sender.tag
    field.text = (i >= 0 && i < quickPaths.count) ? quickPaths[i] : "/"
    submit()
  }

  @objc private func submit() {
    let path = field.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let vc = BrowserController(path: path)
    vc.modalPresentationStyle = .fullScreen
    present(vc, animated: true)
  }
}

extension UIView {
  func pin(_ other: UIView) {
    translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      leadingAnchor.constraint(equalTo: other.leadingAnchor),
      trailingAnchor.constraint(equalTo: other.trailingAnchor),
      topAnchor.constraint(equalTo: other.topAnchor),
      bottomAnchor.constraint(equalTo: other.bottomAnchor),
    ])
  }
}

// MARK: - 浏览器

final class BrowserController: UIViewController, WKNavigationDelegate, WKUIDelegate {
  private let web: WKWebView
  private let bar = Glass.view(corner: 26)
  private let back = UIButton(type: .system)
  private let forward = UIButton(type: .system)
  private let reload = UIButton(type: .system)
  private let close = UIButton(type: .system)
  private let progress = UIProgressView(progressViewStyle: .bar)
  private let pill = UILabel()
  private var obs: [NSKeyValueObservation] = []
  private let startPath: String

  init(path: String) {
    startPath = path
    let cfg = WKWebViewConfiguration()
    cfg.setURLSchemeHandler(WebViewProxy.shared, forURLScheme: WebViewProxy.scheme)
    cfg.websiteDataStore = .default()
    let core = Inject.core
    cfg.userContentController.addUserScript(
      WKUserScript(source: core, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    let main = core + Inject.rewrite
    cfg.userContentController.addUserScript(
      WKUserScript(source: main, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    cfg.userContentController.addUserScript(
      WKUserScript(source: main, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    web = WKWebView(frame: .zero, configuration: cfg)
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .fullScreen
  }

  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    web.navigationDelegate = self
    web.uiDelegate = self
    web.allowsBackForwardNavigationGestures = true
    if #available(iOS 16.4, *) { web.isInspectable = true }
    view.addSubview(web)
    web.pin(view)

    progress.trackTintColor = .clear
    progress.progressTintColor = .systemIndigo
    progress.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(progress)

    let btns: [(UIButton, String, Selector)] = [
      (back, "chevron.left", #selector(goBack)),
      (forward, "chevron.right", #selector(goForward)),
      (reload, "arrow.clockwise", #selector(doReload)),
      (close, "xmark", #selector(doClose)),
    ]
    for (b, name, act) in btns {
      b.setImage(UIImage(systemName: name,
                         withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
                 for: .normal)
      b.tintColor = .label
      b.addTarget(self, action: act, for: .touchUpInside)
      b.widthAnchor.constraint(equalToConstant: 42).isActive = true
      b.heightAnchor.constraint(equalToConstant: 42).isActive = true
    }
    reload.accessibilityIdentifier = "reloadBtn"
    let hold = UILongPressGestureRecognizer(target: self, action: #selector(hardReload))
    hold.minimumPressDuration = 0.6
    hold.cancelsTouchesInView = true
    reload.addGestureRecognizer(hold)

    pill.font = .systemFont(ofSize: 12, weight: .medium)
    pill.textColor = .secondaryLabel
    pill.textAlignment = .center
    pill.text = "devin.ai"
    pill.lineBreakMode = .byTruncatingMiddle
    pill.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let row = UIStackView(arrangedSubviews: [back, forward, pill, reload, close])
    row.spacing = 2
    row.alignment = .center
    bar.contentView.addSubview(row)
    row.translatesAutoresizingMaskIntoConstraints = false

    view.addSubview(bar)
    bar.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor, constant: 12),
      row.trailingAnchor.constraint(equalTo: bar.contentView.trailingAnchor, constant: -12),
      row.centerYAnchor.constraint(equalTo: bar.contentView.centerYAnchor, constant: 1),
      bar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
      bar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
      bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
      bar.heightAnchor.constraint(equalToConstant: 56),
      progress.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
      progress.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
      progress.topAnchor.constraint(equalTo: bar.topAnchor),
      progress.heightAnchor.constraint(equalToConstant: 2),
    ])
    web.scrollView.contentInset.bottom = 76
    web.scrollView.verticalScrollIndicatorInsets.bottom = 76

    obs.append(web.observe(\.estimatedProgress) { [weak self] w, _ in
      guard let self else { return }
      self.progress.setProgress(Float(w.estimatedProgress), animated: true)
      self.progress.isHidden = w.estimatedProgress >= 1
    })
    obs.append(web.observe(\.canGoBack) { [weak self] w, _ in self?.back.isEnabled = w.canGoBack })
    obs.append(web.observe(\.canGoForward) { [weak self] w, _ in self?.forward.isEnabled = w.canGoForward })
    obs.append(web.observe(\.url) { [weak self] w, _ in self?.updatePill(w.url) })
    back.isEnabled = false
    forward.isEnabled = false

    load(startPath)
  }

  private func load(_ path: String) {
    var p = path.trimmingCharacters(in: .whitespaces)
    if !p.hasPrefix("/") { p = "/" + p }
    if Echo.useSchemeProxy, let u = WebViewProxy.unmap(URL(string: "https://app.devin.ai" + p)) {
      web.load(URLRequest(url: u))
    } else if let u = URL(string: "https://app.devin.ai" + p) {
      web.load(URLRequest(url: u))
    }
  }

  private func updatePill(_ url: URL?) {
    guard let url else { return }
    let host = url.host ?? "devin.ai"
    let path = url.path.isEmpty ? "/" : url.path
    pill.text = (host == "app.devin.ai" ? "" : host) + path
  }

  @objc private func goBack() { web.goBack() }
  @objc private func goForward() { web.goForward() }
  @objc private func doReload() { web.reload() }

  // 长按刷新：清缓存重载（站点更新后页面不生效时用）
  @objc private func hardReload(_ g: UILongPressGestureRecognizer) {
    guard g.state == .began else { return }
    let store = WKWebsiteDataStore.default()
    store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                     modifiedSince: .distantPast) { [weak self] in
      DispatchQueue.main.async { self?.web.reload() }
    }
  }
  @objc private func doClose() { dismiss(animated: true) }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
               for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if let u = navigationAction.request.url,
       let m = WebViewProxy.unmap(u), m.host?.hasSuffix("devin.ai") == true {
      web.load(URLRequest(url: m))
    } else if let u = navigationAction.request.url, u.scheme?.hasPrefix("http") == true {
      UIApplication.shared.open(u)
    }
    return nil
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    guard let u = navigationAction.request.url else { return decisionHandler(.allow) }
    let s = u.scheme ?? ""
    if s == WebViewProxy.scheme || s == "about" || s == "blob" || s == "data" {
      return decisionHandler(.allow)
    }
    if s.hasPrefix("http") {
      if let m = WebViewProxy.unmap(u) {
        if navigationAction.targetFrame == nil {
          web.load(URLRequest(url: m))
          return decisionHandler(.cancel)
        }
        return decisionHandler(.allow)
      }
    }
    UIApplication.shared.open(u)
    decisionHandler(.cancel)
  }
}
