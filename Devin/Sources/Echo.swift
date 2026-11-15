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

  static func start() {
    WebViewProxy.shared.register()
  }
}

final class WebViewProxy: NSObject, WKURLSchemeHandler {
  static let shared = WebViewProxy()
  static let scheme = "proxy"
  static let origin = URL(string: "https://app.devin.ai")!

  private let lock = NSLock()
  private var tasks: [ObjectIdentifier: URLSessionDataTask] = [:]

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
      task.didFailWithError(URLError(.badURL)); return
    }
    var req = URLRequest(url: target)
    req.httpMethod = task.request.httpMethod
    req.httpBody = task.request.httpBody
    req.httpShouldHandleCookies = true
    for (k, v) in task.request.allHTTPHeaderFields ?? [:] {
      let lk = k.lowercased()
      if ["origin", "referer", "host", "cookie", "connection", "accept-encoding"].contains(lk) { continue }
      req.setValue(v, forHTTPHeaderField: k)
    }
    if let ref = task.request.value(forHTTPHeaderField: "Referer") {
      req.setValue(Self.map(URL(string: ref))?.absoluteString, forHTTPHeaderField: "Referer")
    }
    // 跨子域 cookie 共享（devin.ai 与 app.devin.ai 同站）
    if let jar = HTTPCookieStorage.shared.cookies(for: target) {
      HTTPCookie.requestHeaderFields(with: jar).forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
    }
    let key = ObjectIdentifier(task)
    let d = Echo.session.dataTask(with: req) { [weak self] data, resp, err in
      self?.lock.lock(); self?.tasks.removeValue(forKey: key); self?.lock.unlock()
      DispatchQueue.main.async {
        if let err { task.didFailWithError(err); return }
        guard let resp = resp as? HTTPURLResponse else {
          task.didFailWithError(URLError(.badServerResponse)); return
        }
        var headers = resp.allHeaderFields as? [String: String] ?? [:]
        let setCookies = HTTPCookie.cookies(withResponseHeaderFields: headers, for: target)
        if !setCookies.isEmpty { HTTPCookieStorage.shared.setCookies(setCookies, for: target, mainDocumentURL: target) }
        headers.removeValue(forKey: "Content-Encoding")
        headers.removeValue(forKey: "Content-Length")
        if let enc = headers.first(where: { $0.key.lowercased() == "content-encoding" })?.key { headers.removeValue(forKey: enc) }
        if let loc = headers.first(where: { $0.key.lowercased() == "location" })?.value,
           let u = Self.unmap(URL(string: loc, relativeTo: target)) {
          for k in headers.keys where k.lowercased() == "location" { headers[k] = u.absoluteString }
        }
        if let mime = resp.mimeType, headers["Content-Type"] == nil { headers["Content-Type"] = mime }
        if let new = HTTPURLResponse(url: target, statusCode: resp.statusCode, httpVersion: "HTTP/1.1", headerFields: headers) {
          task.didReceive(new)
        }
        if let data { task.didReceive(data) }
        task.didFinish()
      }
    }
    lock.lock(); tasks[key] = d; lock.unlock()
    d.resume()
  }

  func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
    let key = ObjectIdentifier(task)
    lock.lock(); let d = tasks.removeValue(forKey: key); lock.unlock()
    d?.cancel()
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
