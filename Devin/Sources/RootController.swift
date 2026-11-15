import UIKit
import WebKit
import AVFoundation

// MARK: - 入口

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
  func application(_ application: UIApplication,
                   configurationForConnecting connectingSceneSession: UISceneSession,
                   options: UIScene.ConnectionOptions) -> UISceneConfiguration {
    let c = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
    c.delegateClass = SceneDelegate.self
    return c
  }

  func application(_ app: UIApplication, open url: URL,
                   options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    guard url.scheme?.lowercased() == "devin" else { return false }
    var path = url.path
    if let h = url.host, !h.isEmpty, h != "open" { path = "/" + h + path }
    if let q = url.query { path += "?" + q }
    DeepLink.pending = path.isEmpty ? "/" : path
    SceneDelegate.current?.openWeb(path: path)
    return true
  }
}

enum DeepLink {
  static var pending: String?
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
  static weak var current: SceneDelegate?
  var window: UIWindow?
  private var root: RootController?

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
    guard let ws = scene as? UIWindowScene else { return }
    KeepAlive.shared.start()
    if AuthStore.shared.ready { ProxyService.shared.start() }
    let vc = RootController()
    let w = UIWindow(windowScene: ws)
    w.rootViewController = vc
    w.makeKeyAndVisible()
    window = w
    root = vc
    Self.current = self
  }

  func openWeb(path: String) {
    root?.presentWeb(path: path)
  }
}

// 静音音频保活：后台维持进程和本地 HTTP 服务（代价是耗电）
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

  @objc private func onBackground() {
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
      self?.restartIfNeeded()
    }
    if let t = timer { RunLoop.main.add(t, forMode: .common) }
  }

  func restartIfNeeded() {
    if let p = player, p.isPlaying { return }
    player = nil
    play()
  }

  private func play() {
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

// MARK: - 主界面

final class RootController: UITableViewController {
  private let header = UIView()
  private let titleLabel = UILabel()
  private let stateLabel = UILabel()
  private let endpointLabel = UILabel()
  private let dot = UIView()

  private var showingKey = false
  private var statusText = ""

  init() {
    super.init(style: .insetGrouped)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Devin2API"
    tableView.backgroundColor = .systemGroupedBackground
    buildHeader()
    navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "safari"),
                                                        style: .plain, target: self, action: #selector(openBrowser))
    navigationItem.leftBarButtonItem = UIBarButtonItem(title: "复制地址", style: .plain,
                                                       target: self, action: #selector(copyEndpoint))
    NotificationCenter.default.addObserver(forName: .devinAuthChanged, object: nil, queue: .main) { [weak self] _ in
      self?.refresh()
    }
    ProxyService.shared.onChange = { [weak self] in
      DispatchQueue.main.async { self?.refresh() }
    }
    refresh()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    refresh()
  }

  private func buildHeader() {
    header.frame = CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 152)

    titleLabel.text = "Devin2API"
    titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    dot.layer.cornerRadius = 5
    dot.translatesAutoresizingMaskIntoConstraints = false
    dot.widthAnchor.constraint(equalToConstant: 10).isActive = true
    dot.heightAnchor.constraint(equalToConstant: 10).isActive = true

    stateLabel.font = .systemFont(ofSize: 15, weight: .medium)
    stateLabel.textColor = .secondaryLabel
    stateLabel.translatesAutoresizingMaskIntoConstraints = false

    endpointLabel.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
    endpointLabel.textColor = .tertiaryLabel
    endpointLabel.translatesAutoresizingMaskIntoConstraints = false

    let row = UIStackView(arrangedSubviews: [dot, stateLabel])
    row.spacing = 8
    row.alignment = .center
    row.translatesAutoresizingMaskIntoConstraints = false

    header.addSubview(titleLabel)
    header.addSubview(row)
    header.addSubview(endpointLabel)
    NSLayoutConstraint.activate([
      titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 20),
      titleLabel.topAnchor.constraint(equalTo: header.topAnchor, constant: 4),
      row.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
      row.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
      endpointLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
      endpointLabel.topAnchor.constraint(equalTo: row.bottomAnchor, constant: 6),
      endpointLabel.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor, constant: -20),
    ])
    tableView.tableHeaderView = header
  }

  private func refresh() {
    let svc = ProxyService.shared
    dot.backgroundColor = svc.running ? .systemGreen : .systemGray3
    let lane: String = AuthStore.shared.hasWeb ? "网页登录态" : (AuthStore.shared.hasKey ? "API Key" : "未认证")
    stateLabel.text = svc.running ? "运行中 · \(lane)" : "已停止 · \(lane)"
    var detail = svc.running ? svc.endpoint : "启动后可被本机客户端调用"
    if AuthStore.shared.hasWeb {
      let t = AuthStore.shared.webToken
      let o = AuthStore.shared.orgId
      let tp = String(t.prefix(6))
      let op = o.isEmpty ? "自动获取" : String(o.prefix(8))
      detail = "token \(tp)…  org \(op)"
    }
    endpointLabel.text = statusText.isEmpty ? detail : statusText
    tableView.reloadData()
  }

  // MARK: 表格

  private enum Row {
    case login, org, learn, probe, apiKey, localKey, requireKey, allowLAN, port, toggle, verify, selfTest, log
  }

  private func rows(_ section: Int) -> [Row] {
    switch section {
    case 0: return [.login, .org, .learn, .probe, .apiKey]
    case 1: return [.localKey, .requireKey, .allowLAN, .port, .toggle, .verify, .selfTest]
    case 2: return [.log]
    default: return []
    }
  }

  override func numberOfSections(in tableView: UITableView) -> Int { 3 }

  override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    switch section {
    case 0: return "Devin 上游凭据"
    case 1: return "本地服务"
    case 2: return "请求日志"
    default: return nil
    }
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    // 日志行数来自 logs，其它 section 来自 rows()；越界一律返回空单元格，绝不下标崩溃
    let row: Row
    if indexPath.section == 2 {
      row = .log
    } else {
      let rs = rows(indexPath.section)
      guard indexPath.row < rs.count else { return UITableViewCell(style: .value1, reuseIdentifier: "empty") }
      row = rs[indexPath.row]
    }
    let cell = UITableViewCell(style: .value1, reuseIdentifier: "c")
    cell.selectionStyle = .none
    cell.textLabel?.font = .preferredFont(forTextStyle: .body)
    cell.detailTextLabel?.font = .monospacedSystemFont(ofSize: 13, weight: .regular)

    switch row {
    case .login:
      cell.textLabel?.text = "登录 devin.ai"
      if AuthStore.shared.hasWeb {
        cell.detailTextLabel?.text = "已捕获 · org \(AuthStore.shared.orgId.prefix(8))"
        cell.detailTextLabel?.textColor = .systemGreen
      } else {
        cell.detailTextLabel?.text = "未登录（推荐）"
        cell.detailTextLabel?.textColor = .systemOrange
      }
      cell.accessoryType = .disclosureIndicator
      cell.selectionStyle = .default

    case .org:
      cell.textLabel?.text = "组织"
      let cur = AuthStore.shared.orgId
      let name = ProxyService.shared.orgs.first(where: { $0.id == cur })?.name
      cell.detailTextLabel?.text = name.map { "\($0) · \(cur)" } ?? (cur.isEmpty ? "未获取" : cur)
      cell.accessoryType = .disclosureIndicator
      cell.selectionStyle = .default

    case .learn:
      cell.textLabel?.text = "学习网页请求头"
      cell.detailTextLabel?.text = ProxyService.shared.learnedHeaders.isEmpty ? "未学习" : "已学习 \(ProxyService.shared.learnedHeaders.count) 项"
      cell.textLabel?.textColor = .systemBlue
      cell.selectionStyle = .default

    case .probe:
      cell.textLabel?.text = "探测请求体（解决 out_of_quota）"
      cell.detailTextLabel?.text = "当前变体 \(DevinClient.variant)"
      cell.textLabel?.textColor = .systemBlue
      cell.selectionStyle = .default

    case .apiKey:
      cell.textLabel?.text = "官方 API Key（可选）"
      cell.detailTextLabel?.text = AuthStore.shared.hasKey ? "已设置" : "未设置"
      cell.accessoryType = .disclosureIndicator
      cell.selectionStyle = .default

    case .toggle:
      cell.textLabel?.text = ProxyService.shared.running ? "停止服务" : "启动服务"
      cell.textLabel?.textColor = ProxyService.shared.running ? .systemRed : .systemBlue
      cell.selectionStyle = .default

    case .localKey:
      cell.textLabel?.text = "本地 API Key"
      let t = ProxyService.shared.localToken
      cell.detailTextLabel?.text = String(t.prefix(12)) + "…"
      cell.detailTextLabel?.textColor = .systemBlue
      cell.accessoryType = .disclosureIndicator
      cell.selectionStyle = .default

    case .requireKey:
      cell.textLabel?.text = "要求本地 Key"
      cell.detailTextLabel?.text = ProxyService.shared.requireLocalToken ? "开启" : "关闭"
      let sw = UISwitch()
      sw.isOn = ProxyService.shared.requireLocalToken
      sw.addTarget(self, action: #selector(toggleRequire(_:)), for: .valueChanged)
      cell.accessoryView = sw
      cell.selectionStyle = .none

    case .allowLAN:
      cell.textLabel?.text = "局域网访问"
      let sw = UISwitch()
      sw.isOn = ProxyService.shared.allowLAN
      sw.addTarget(self, action: #selector(toggleLAN(_:)), for: .valueChanged)
      cell.accessoryView = sw
      cell.detailTextLabel?.text = ProxyService.shared.allowLAN ? ProxyService.localIP() : "仅本机"
      cell.selectionStyle = .none

    case .port:
      cell.textLabel?.text = "端口"
      cell.detailTextLabel?.text = "\(ProxyService.shared.port)"
      cell.accessoryType = .disclosureIndicator
      cell.selectionStyle = .default

    case .verify:
      cell.textLabel?.text = "验证上游凭据"
      cell.textLabel?.textColor = .systemBlue
      cell.selectionStyle = .default

    case .selfTest:
      cell.textLabel?.text = "自检本地端点"
      cell.textLabel?.textColor = .systemBlue
      cell.selectionStyle = .default

    case .log:
      cell.textLabel?.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
      cell.textLabel?.numberOfLines = 3
      let lines = ProxyService.shared.logs
      let idx = lines.count - 1 - indexPath.row
      if idx >= 0 && idx < lines.count {
        let l = lines[idx]
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        cell.textLabel?.text = "\(f.string(from: l.time))  \(l.text)"
        cell.textLabel?.textColor = l.failed ? .systemRed : .label
      } else {
        cell.textLabel?.text = ""
      }
    }
    return cell
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    if section == 2 { return ProxyService.shared.logs.count }
    return rows(section).count
  }

  override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
    if section == 2 && ProxyService.shared.logs.isEmpty { return "暂无请求" }
    return nil
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    if indexPath.section == 2 {
      // 点日志任意行：复制全部日志，方便反馈
      let f = DateFormatter()
      f.dateFormat = "HH:mm:ss"
      let text = ProxyService.shared.logs.map { "\(f.string(from: $0.time)) \($0.text)" }.joined(separator: "\n")
      UIPasteboard.general.string = text.isEmpty ? "(空)" : text
      statusText = "日志已复制"
      refresh()
      return
    }
    let rs = rows(indexPath.section)
    guard indexPath.row < rs.count else { return }
    let row = rs[indexPath.row]
    switch row {
    case .login: openLogin()
    case .apiKey: askKey()
    case .org: pickOrg()
    case .learn:
      ProxyService.shared.absorbHeaders()
      refresh()
    case .probe:
      statusText = "探测中…（会创建几个测试 session）"
      refresh()
      Task {
        let r = await ProxyService.shared.probeBodies()
        await MainActor.run {
          self.statusText = r.replacingOccurrences(of: "\n", with: " | ")
          self.refresh()
        }
      }
    case .localKey: copyLocalKey()
    case .requireKey: break
    case .allowLAN: break
    case .port: askPort()
    case .selfTest: ProxyService.shared.selfTest()
    case .toggle:
      if ProxyService.shared.running { ProxyService.shared.stop() } else { ProxyService.shared.start() }
      refresh()
    case .verify: verify()
    case .log: break
    }
  }

  // MARK: 交互

  private func askPort() {
    let alert = UIAlertController(title: "监听端口", message: "修改后需要重启服务", preferredStyle: .alert)
    alert.addTextField { f in
      f.text = "\(ProxyService.shared.preferredPort)"
      f.keyboardType = .numberPad
    }
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(UIAlertAction(title: "保存", style: .default) { _ in
      if let t = alert.textFields?.first?.text, let v = UInt16(t), v > 1023 {
        ProxyService.shared.preferredPort = v
        ProxyService.shared.stop()
        ProxyService.shared.start()
        self.refresh()
      }
    })
    present(alert, animated: true)
  }

  @objc private func toggleLAN(_ sw: UISwitch) {
    ProxyService.shared.allowLAN = sw.isOn
    ProxyService.shared.stop()
    ProxyService.shared.start()
    refresh()
  }

  @objc private func toggleRequire(_ sw: UISwitch) {
    ProxyService.shared.requireLocalToken = sw.isOn
    refresh()
  }

  private func pickOrg() {
    guard AuthStore.shared.hasWeb else {
      statusText = "先登录 devin.ai"
      refresh()
      return
    }
    Task {
      let list = await ProxyService.shared.loadOrgs()
      await MainActor.run {
        guard !list.isEmpty else {
          self.statusText = "没取到组织列表，可能只有一个默认组织"
          self.refresh()
          return
        }
        let sheet = UIAlertController(title: "选择组织", message: "session 建在该组织下", preferredStyle: .actionSheet)
        for o in list {
          sheet.addAction(UIAlertAction(title: "\(o.name) · \(o.id)", style: .default) { _ in
            ProxyService.shared.selectOrg(o.id)
            self.refresh()
          })
        }
        sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let pop = sheet.popoverPresentationController {
          pop.sourceView = self.view
          pop.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 1, height: 1)
        }
        self.present(sheet, animated: true)
      }
    }
  }

  private func copyLocalKey() {
    let t = ProxyService.shared.localToken
    UIPasteboard.general.string = t
    statusText = "已复制本地 Key（客户端 API Key 填这个）"
    refresh()
  }

  private func openLogin() {
    let vc = LoginController()
    vc.onFinished = { [weak self] in
      self?.refresh()
      if AuthStore.shared.ready && !ProxyService.shared.running { ProxyService.shared.start() }
    }
    vc.modalPresentationStyle = .fullScreen
    present(vc, animated: true)
  }

  private func askKey() {
    let alert = UIAlertController(title: "Devin API Key",
                                  message: "apk_ 开头的官方密钥。留空则只用网页登录态",
                                  preferredStyle: .alert)
    alert.addTextField { f in
      f.placeholder = "apk_..."
      f.text = AuthStore.shared.apiKey
      f.autocapitalizationType = .none
      f.autocorrectionType = .no
      f.isSecureTextEntry = true
    }
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(UIAlertAction(title: "保存", style: .default) { _ in
      AuthStore.shared.apiKey = alert.textFields?.first?.text ?? ""
      self.refresh()
    })
    present(alert, animated: true)
  }

  private func verify() {
    statusText = "验证中…"
    refresh()
    Task {
      let r = await ProxyService.shared.verify()
      await MainActor.run {
        self.statusText = r
        ProxyService.shared.logVerify(r)
        self.refresh()
      }
    }
  }

  @objc private func copyEndpoint() {
    UIPasteboard.general.string = ProxyService.shared.endpoint
    statusText = "已复制 \(ProxyService.shared.endpoint)"
    refresh()
  }

  @objc private func openBrowser() {
    presentWeb(path: "/")
  }

  func presentWeb(path: String) {
    let vc = BrowserController(path: path)
    vc.modalPresentationStyle = .fullScreen
    present(vc, animated: true)
  }
}

// MARK: - Web 挂载

final class BrowserController: UIViewController, WKNavigationDelegate, WKUIDelegate {
  private let web: WKWebView
  private let bar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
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
    cfg.websiteDataStore = .default()
    cfg.allowsInlineMediaPlayback = true
    web = WKWebView(frame: .zero, configuration: cfg)
    super.init(nibName: nil, bundle: nil)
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
    web.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      web.topAnchor.constraint(equalTo: view.topAnchor),
      web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    bar.layer.cornerRadius = 26
    bar.layer.cornerCurve = .continuous
    bar.clipsToBounds = true
    bar.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(bar)

    progress.trackTintColor = .clear
    progress.progressTintColor = .systemBlue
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

    pill.font = .systemFont(ofSize: 12, weight: .medium)
    pill.textColor = .secondaryLabel
    pill.textAlignment = .center
    pill.text = "devin.ai"
    pill.lineBreakMode = .byTruncatingMiddle

    let row = UIStackView(arrangedSubviews: [back, forward, pill, reload, close])
    row.spacing = 2
    row.alignment = .center
    row.translatesAutoresizingMaskIntoConstraints = false
    bar.contentView.addSubview(row)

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
    if !p.hasPrefix("/") && !p.hasPrefix("http") { p = "/" + p }
    let s = p.hasPrefix("http") ? p : "https://app.devin.ai" + p
    if let u = URL(string: s) { web.load(URLRequest(url: u)) }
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
  @objc private func doClose() { dismiss(animated: true) }

  func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
               for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
    if let u = navigationAction.request.url, u.host?.hasSuffix("devin.ai") == true {
      web.load(URLRequest(url: u))
    } else if let u = navigationAction.request.url, u.scheme?.hasPrefix("http") == true {
      UIApplication.shared.open(u)
    }
    return nil
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
               decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
    guard let u = navigationAction.request.url else { return decisionHandler(.allow) }
    let s = u.scheme ?? ""
    if ["about", "blob", "data", "https", "http"].contains(s) {
      return decisionHandler(.allow)
    }
    UIApplication.shared.open(u)
    decisionHandler(.cancel)
  }
}
