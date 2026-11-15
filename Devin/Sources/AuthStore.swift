import UIKit
import WebKit

// 网页登录态：在 WKWebView 里 hook fetch/XHR，旁路抓 Authorization 与 x-cog-org-id。
// 不依赖内部实现细节，只读取页面自己发出的请求头。

final class AuthStore {
  static let shared = AuthStore()
  private let kToken = "devin.webToken"
  private let kOrg = "devin.orgId"
  private let kApiKey = "devin.apiKey"

  var webToken: String {
    get { UserDefaults.standard.string(forKey: kToken) ?? "" }
    set {
      UserDefaults.standard.set(newValue, forKey: kToken)
      DispatchQueue.main.async { NotificationCenter.default.post(name: .devinAuthChanged, object: nil) }
    }
  }

  var orgId: String {
    get { UserDefaults.standard.string(forKey: kOrg) ?? "" }
    set { UserDefaults.standard.set(newValue, forKey: kOrg) }
  }

  var apiKey: String {
    get { UserDefaults.standard.string(forKey: kApiKey) ?? "" }
    set {
      UserDefaults.standard.set(newValue, forKey: kApiKey)
      DispatchQueue.main.async { NotificationCenter.default.post(name: .devinAuthChanged, object: nil) }
    }
  }

  // 网页登录态优先；没有才用官方 key
  var hasWeb: Bool { !webToken.isEmpty }
  var hasKey: Bool { !apiKey.isEmpty }
  var ready: Bool { hasWeb || hasKey }

  func clearWeb() {
    webToken = ""
    orgId = ""
  }
}

extension Notification.Name {
  static let devinAuthChanged = Notification.Name("devin.authChanged")
}

final class AuthBridge: NSObject, WKScriptMessageHandler {
  static let name = "devinAuth"
  static let traceName = "devinTrace"

  func userContentController(_ userContentController: WKUserContentController,
                             didReceive message: WKScriptMessage) {
    guard let d = message.body as? [String: Any] else { return }
    if message.name == AuthBridge.traceName {
      ProxyService.shared.recordTrace(d)
      return
    }
    var token = (d["token"] as? String) ?? ""
    let org = (d["org"] as? String) ?? ""
    guard !token.isEmpty, !org.isEmpty else { return }
    if token.lowercased().hasPrefix("bearer ") { token = String(token.dropFirst(7)) }
    // Token 会轮换，只在新值时写入
    if token != AuthStore.shared.webToken || org != AuthStore.shared.orgId {
      AuthStore.shared.orgId = org
      AuthStore.shared.webToken = token
    }
  }

  // 抓网页自己发出的 api.devin.ai 请求，用于比对原生请求缺什么
  static let traceScript = """
  (function(){
    if (window.__devinTraceHook) return;
    window.__devinTraceHook = 1;
    function post(o) {
      try { window.webkit.messageHandlers.devinTrace.postMessage(o); } catch(e) {}
    }
    function flat(hd) {
      var h = {};
      try {
        if (!hd) return h;
        if (typeof hd.forEach === 'function' && !Array.isArray(hd)) hd.forEach(function(v,k){ h[String(k).toLowerCase()] = String(v); });
        else if (Array.isArray(hd)) hd.forEach(function(p){ h[String(p[0]).toLowerCase()] = String(p[1]); });
        else Object.keys(hd).forEach(function(k){ h[String(k).toLowerCase()] = String(hd[k]); });
      } catch(e) {}
      return h;
    }
    var of = window.fetch;
    if (!of) return;
    window.fetch = function(input, init) {
      var info = {url:'', method:'GET', headers:{}, body:''};
      try {
        if (typeof input === 'string') info.url = input;
        else if (input && input.url) { info.url = input.url; info.method = input.method || 'GET'; }
        if (init && init.method) info.method = init.method;
        var h = flat(init && init.headers);
        if (input && input.headers && input.headers.get) {
          ['authorization','x-cog-org-id','x-cog-client','x-cog-webapp-version','x-cog-webapp-commit','x-cog-page-load-id','x-cog-client-page','content-type','origin','referer','user-agent'].forEach(function(k){
            try { var v = input.headers.get(k); if (v) h[k] = v; } catch(e){}
          });
        }
        info.headers = h;
        if (init && typeof init.body === 'string') info.body = init.body.slice(0, 600);
        else if (input && typeof input.clone === 'function' && (info.method || '').toUpperCase() === 'POST') {
          try { input.clone().text().then(function(t){ info.body = String(t).slice(0, 600); }); } catch(e){}
        }
      } catch(e) {}
      var pr = of.apply(this, arguments);
      try {
        if (info.url.indexOf('api.devin.ai') !== -1) {
          pr.then(function(resp) {
            try {
              resp.clone().text().then(function(t) {
                post({req: info, status: resp.status, resp: String(t).slice(0, 900)});
              }).catch(function(){ post({req: info, status: resp.status, resp: ''}); });
            } catch(e) {}
          }).catch(function(){});
        }
      } catch(e) {}
      return pr;
    };
  })();
  """

  static let captureScript = """
  (function(){
    if (window.__devinAuthHook) return;
    window.__devinAuthHook = 1;
    var last = '';
    function report(h) {
      try {
        var t = h['authorization'], o = h['x-cog-org-id'];
        if (!t || !o) return;
        var key = t + '|' + o;
        if (key === last) return;
        last = key;
        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.devinAuth) {
          window.webkit.messageHandlers.devinAuth.postMessage({token: t, org: o});
        }
      } catch(e) {}
    }
    function flatten(hd) {
      var h = {};
      try {
        if (!hd) return h;
        if (typeof hd.forEach === 'function' && !Array.isArray(hd)) {
          hd.forEach(function(v,k){ h[String(k).toLowerCase()] = v; });
        } else if (Array.isArray(hd)) {
          hd.forEach(function(p){ h[String(p[0]).toLowerCase()] = p[1]; });
        } else {
          Object.keys(hd).forEach(function(k){ h[String(k).toLowerCase()] = hd[k]; });
        }
      } catch(e) {}
      return h;
    }
    var of = window.fetch;
    if (of) {
      window.fetch = function(input, init) {
        try {
          var h = flatten(init && init.headers);
          // Request 对象的 headers 不是可枚举字段，改用 headers.get
          if (!h['authorization'] && input && input.headers && input.headers.get) {
            var a = input.headers.get('authorization');
            var c = input.headers.get('x-cog-org-id');
            if (a) h['authorization'] = a;
            if (c) h['x-cog-org-id'] = c;
          }
          report(h);
        } catch(e) {}
        return of.apply(this, arguments);
      };
    }
    var oo = XMLHttpRequest.prototype.open;
    var osh = XMLHttpRequest.prototype.setRequestHeader;
    var osend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function(){ this.__dh = {}; return oo.apply(this, arguments); };
    XMLHttpRequest.prototype.setRequestHeader = function(k,v){
      try { if (this.__dh) this.__dh[String(k).toLowerCase()] = v; } catch(e) {}
      return osh.apply(this, arguments);
    };
    XMLHttpRequest.prototype.send = function(){
      try { report(this.__dh || {}); } catch(e) {}
      return osend.apply(this, arguments);
    };
  })();
  """
}

// 登录页：打开 devin.ai，用户正常登录，请求头被自动捕获

final class LoginController: UIViewController, WKNavigationDelegate {
  private let web: WKWebView
  private let bar = UIView()
  private let status = UILabel()
  private let doneBtn = UIButton(type: .system)
  private let bridge = AuthBridge()
  var onFinished: (() -> Void)?

  init() {
    let cfg = WKWebViewConfiguration()
    cfg.websiteDataStore = .default()
    let uc = WKUserContentController()
    uc.add(bridge, name: AuthBridge.name)
    uc.add(bridge, name: AuthBridge.traceName)
    uc.addUserScript(WKUserScript(source: AuthBridge.captureScript,
                                 injectionTime: .atDocumentStart, forMainFrameOnly: false))
    uc.addUserScript(WKUserScript(source: AuthBridge.traceScript,
                                 injectionTime: .atDocumentStart, forMainFrameOnly: false))
    cfg.userContentController = uc
    web = WKWebView(frame: .zero, configuration: cfg)
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    web.navigationDelegate = self
    view.addSubview(web)
    web.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      web.topAnchor.constraint(equalTo: view.topAnchor),
      web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    bar.backgroundColor = .secondarySystemBackground
    bar.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(bar)

    status.font = .systemFont(ofSize: 13, weight: .medium)
    status.textColor = .secondaryLabel
    status.text = "登录后请点开任意一个会话（触发一次接口请求），凭据才会被捕获"
    status.numberOfLines = 2
    status.translatesAutoresizingMaskIntoConstraints = false
    bar.addSubview(status)

    doneBtn.setTitle("完成", for: .normal)
    doneBtn.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
    doneBtn.addTarget(self, action: #selector(finish), for: .touchUpInside)
    doneBtn.translatesAutoresizingMaskIntoConstraints = false
    bar.addSubview(doneBtn)

    NSLayoutConstraint.activate([
      bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
      bar.heightAnchor.constraint(equalToConstant: 64),
      status.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 16),
      status.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
      status.trailingAnchor.constraint(equalTo: doneBtn.leadingAnchor, constant: -12),
      doneBtn.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),
      doneBtn.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
    ])

    NotificationCenter.default.addObserver(self, selector: #selector(authChanged),
                                           name: .devinAuthChanged, object: nil)
    web.load(URLRequest(url: URL(string: "https://app.devin.ai/")!))
  }

  @objc private func authChanged() {
    DispatchQueue.main.async {
      if AuthStore.shared.hasWeb {
        self.status.text = "已捕获登录凭据 · org \(AuthStore.shared.orgId.prefix(8))"
        self.status.textColor = .systemGreen
      }
    }
  }

  @objc private func finish() {
    dismiss(animated: true) { self.onFinished?() }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    authChanged()
  }
}
