import UIKit
import WebKit

// MARK: - 反代：拦截页面请求，转发到 devin.ai 官方 API（App 内完成，不经任何外部服务器）

enum Echo {
  static let session: URLSession = {
    let c = URLSessionConfiguration.default
    c.requestCachePolicy = .reloadIgnoringLocalCacheData
    c.timeoutIntervalForRequest = 120
    c.timeoutIntervalForResource = 3600
    c.httpShouldSetCookies = true
    c.httpCookieStorage = HTTPCookieStorage.shared
    return URLSession(configuration: c)
  }()

  static var pendingDeepLink: String?
  // 直连模式：真实 https origin，devin.ai 自带的 SW/WS/BFCache 全部可用。
  // 需要自建反代（CSP 或注入）时改成 true，会走 proxy:// scheme handler。
  static let useSchemeProxy = false

  static func start() {
    WebViewProxy.shared.register()
  }
}

final class WebViewProxy: NSObject, WKURLSchemeHandler {
  static let shared = WebViewProxy()
  static let scheme = "proxy"
  static let origin = URL(string: "https://app.devin.ai")!

  private let lock = NSLock()
  private var tasks: [ObjectIdentifier: TaskBox] = [:]

  func register() {
    WKWebViewConfiguration().setURLSchemeHandler(self, forURLScheme: Self.scheme)
  }

  static func map(_ url: URL?) -> URL? {
    guard let url, url.scheme == scheme,
          var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
    comps.scheme = origin.scheme
    comps.host = origin.host
    return comps.url
  }

  static func unmap(_ url: URL?) -> URL? {
    guard let url else { return nil }
    if url.scheme == "about" || url.scheme == "data" || url.scheme == "blob" { return url }
    guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
          comps.host == origin.host else { return url }
    comps.scheme = scheme
    return comps.url
  }

  func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
    guard let target = Self.map(task.request.url) else {
      deliverError(task, URLError(.badURL)); return
    }
    var req = URLRequest(url: target)
    req.httpMethod = task.request.httpMethod
    req.httpBody = task.request.httpBody
    req.httpShouldHandleCookies = true
    for (k, v) in task.request.allHTTPHeaderFields ?? [:] {
      let lk = k.lowercased()
      if ["referer", "host", "cookie", "connection", "accept-encoding"].contains(lk) { continue }
      // Origin: proxy:// 换成真实源，服务端 CSRF 校验才认
      if lk == "origin" {
        req.setValue(Self.origin.absoluteString, forHTTPHeaderField: "Origin")
        continue
      }
      req.setValue(v, forHTTPHeaderField: k)
    }
    if task.request.value(forHTTPHeaderField: "Origin") == nil {
      req.setValue(Self.origin.absoluteString, forHTTPHeaderField: "Origin")
    }
    if let ref = task.request.value(forHTTPHeaderField: "Referer") {
      req.setValue(Self.map(URL(string: ref))?.absoluteString, forHTTPHeaderField: "Referer")
    }
    // 跨子域 cookie 共享（devin.ai 与 app.devin.ai 同站）
    if let jar = HTTPCookieStorage.shared.cookies(for: target) {
      HTTPCookie.requestHeaderFields(with: jar).forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
    }

    let key = ObjectIdentifier(task)
    let holder = TaskBox(task, target: target)
    lock.lock(); tasks[key] = holder; lock.unlock()

    let d = Echo.session.dataTask(with: req) { [weak self] data, resp, err in
      holder.feed(data: data, response: resp, error: err)
      holder.finish()
      self?.lock.lock(); self?.tasks.removeValue(forKey: key); self?.lock.unlock()
    }
    holder.data = d
    d.resume()
  }

  func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
    let key = ObjectIdentifier(task)
    lock.lock(); let box = tasks.removeValue(forKey: key); lock.unlock()
    box?.cancel()
  }

  private func deliverError(_ task: WKURLSchemeTask, _ err: Error) {
    DispatchQueue.main.async { task.didFailWithError(err) }
  }
}

// 单个请求的状态；所有 WebKit 回调强制在主线程，停止后不再回调（否则 NSException）
final class TaskBox {
  private let task: WKURLSchemeTask
  private let target: URL
  private let lock = NSLock()
  private var stopped = false
  private var done = false
  private var resp: HTTPURLResponse?
  var data: URLSessionDataTask?

  init(_ task: WKURLSchemeTask, target: URL) {
    self.task = task
    self.target = target
  }

  func cancel() {
    lock.lock(); stopped = true; lock.unlock()
    data?.cancel()
  }

  private func live(_ body: @escaping () -> Void) {
    lock.lock(); let ok = !stopped && !done; lock.unlock()
    guard ok else { return }
    DispatchQueue.main.async {
      self.lock.lock(); let still = !self.stopped && !self.done; self.lock.unlock()
      if still { body() }
    }
  }

  private func header(_ resp: HTTPURLResponse) -> HTTPURLResponse? {
    var h = resp.allHeaderFields as? [String: String] ?? [:]
    // proxy:// 下 Domain/Secure 属性失效，先把 Set-Cookie 洗一遍再进 jar
    if let raw = h.first(where: { $0.key.lowercased() == "set-cookie" })?.value {
      let fixed = TaskBox.normalizeCookie(raw)
      let cs = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": fixed], for: target)
      if !cs.isEmpty { HTTPCookieStorage.shared.setCookies(cs, for: target, mainDocumentURL: target) }
    }
    // 解压已在 URLSession 完成，这些头会让 WebView 再解一次
    for k in h.keys where ["content-encoding", "content-length", "transfer-encoding", "strict-transport-security"].contains(k.lowercased()) {
      h.removeValue(forKey: k)
    }
    // 反代后同源，跨域限制不应再拦住页面；CSP 也会误伤 proxy:// 下的内联脚本
    for k in h.keys where ["content-security-policy", "content-security-policy-report-only", "cross-origin-opener-policy", "cross-origin-embedder-policy", "x-frame-options"].contains(k.lowercased()) {
      h.removeValue(forKey: k)
    }
    for k in h.keys where ["access-control-allow-origin", "access-control-allow-credentials"].contains(k.lowercased()) {
      h.removeValue(forKey: k)
    }
    h["Access-Control-Allow-Origin"] = "*"
    if let loc = h.first(where: { $0.key.lowercased() == "location" })?.value,
       let u = WebViewProxy.unmap(URL(string: loc, relativeTo: target)) {
      for k in h.keys where k.lowercased() == "location" { h[k] = u.absoluteString }
    }
    if h["Content-Type"] == nil, let mime = resp.mimeType { h["Content-Type"] = mime }
    return HTTPURLResponse(url: target, statusCode: resp.statusCode, httpVersion: "HTTP/1.1", headerFields: h)
  }

  static func normalizeCookie(_ raw: String) -> String {
    var s = raw
    for part in ["domain", "secure", "samesite", "partitioned", "priority"] {
      s = s.replacingOccurrences(of: ";\\s*" + part + "\\b[^;]*", with: "", options: [.regularExpression, .caseInsensitive])
    }
    if s.range(of: "path=", options: .caseInsensitive) == nil { s += "; Path=/" }
    return s + "; SameSite=Lax"
  }

  func feed(data: Data?, response: URLResponse?, error: Error?) {
    if let error {
      let e = error
      lock.lock(); let dead = stopped; lock.unlock()
      if !dead { DispatchQueue.main.async { if !self.stopped { self.task.didFailWithError(e) } } }
      return
    }
    guard let r = response as? HTTPURLResponse else { return }
    if resp == nil, let h = header(r) {
      resp = h
      live { self.task.didReceive(h) }
    }
    if let data, !data.isEmpty {
      live { self.task.didReceive(data) }
    }
  }

  func finish() {
    lock.lock()
    let ok = !stopped && !done && resp != nil
    done = true
    lock.unlock()
    guard ok else { return }
    DispatchQueue.main.async { if !self.stopped { self.task.didFinish() } }
  }
}

// MARK: - 各页面注入的修补脚本

enum Inject {
  // 所有 frame：Service Worker 会绕过 scheme handler，直接禁掉；顺带修相对地址
  static let core = """
  (function(){
    try{ if(navigator.serviceWorker && navigator.serviceWorker.register){ navigator.serviceWorker.register = function(){ return Promise.reject(new Error('sw-off')); }; } }catch(e){}
    try{ if(navigator.serviceWorker && navigator.serviceWorker.getRegistrations){ navigator.serviceWorker.getRegistrations = function(){ return Promise.resolve([]); }; } }catch(e){}
    if (window.__devEcho) return; window.__devEcho = 1;
  })();
  """

  // 主文档：把页面里写死的 https://app.devin.ai 换回内部 scheme（运行时 + MutationObserver）
  static let rewrite = """
  (function(){
    if (location.protocol !== 'proxy:') return;
    var O = 'https://app.devin.ai', P = 'proxy://app.devin.ai';
    function walk(n){
      if (n.nodeType === 1) {
        for (var i = 0; i < n.attributes.length; i++) {
          var a = n.attributes[i];
          if (a.value && a.value.indexOf(O) !== -1) n.setAttribute(a.name, a.value.split(O).join(P));
        }
        if (n.tagName === 'SCRIPT' && n.textContent && n.textContent.indexOf(O) !== -1 && !n.src) {
          n.textContent = n.textContent.split(O).join(P);
        }
        for (var c = n.firstElementChild; c; c = c.nextElementSibling) walk(c);
      }
    }
    try { walk(document.documentElement); } catch(e){}
    try {
      new MutationObserver(function(ms){
        for (var i = 0; i < ms.length; i++) {
          ms[i].addedNodes.forEach(function(n){ if (n.nodeType === 1) walk(n); });
          if (ms[i].type === 'attributes') walk(ms[i].target);
        }
      }).observe(document.documentElement, {childList:true, subtree:true, attributes:true});
    } catch(e){}
  })();
  """

  static func historyFix(_ base: String) -> String {
    return """
    (function(){
      var B = "\(base)";
      if (location.href.indexOf(B) !== 0) return;
      function fix(u){
        try { return new URL(u, location.href).href.split('proxy://').join('https://'); } catch(e){ return u; }
      }
      ['pushState','replaceState'].forEach(function(k){
        var o = history[k];
        history[k] = function(s, t, u){ return o.call(this, s, t, u === undefined ? u : fix(u)); };
      });
    })();
    """
  }
}
