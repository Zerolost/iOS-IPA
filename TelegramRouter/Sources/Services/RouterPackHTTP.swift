import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#else
import Musl
#endif
#if canImport(Network)
import Network
import Security
#endif

enum RouterPackNetworkError: LocalizedError {
  case denied(String)
  case malformed(String)

  var errorDescription: String? {
    switch self {
    case .denied(let reason), .malformed(let reason): return reason
    }
  }
}

enum RouterPackNetworkPolicy {
  static func checkedURL(_ url: URL, approvedHosts: Set<String>) throws -> (host: String, port: UInt16) {
    guard let parts: URLComponents = URLComponents(url: url, resolvingAgainstBaseURL: false),
          parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
          parts.fragment == nil, let raw: String = parts.host, !raw.isEmpty,
          !url.absoluteString.contains("\\"), !raw.contains("%"), !raw.hasSuffix(".") else {
      throw RouterPackNetworkError.denied("来源必须是无凭据的 HTTPS URL")
    }
    let host: String = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    guard approvedHosts.map({ $0.lowercased() }).contains(host),
          !host.contains(":"), host.utf8.count <= 253,
          host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
              && label.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || $0 == 45 })
          }), host.contains("."), !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
          host != "localhost", let port: UInt16 = UInt16(exactly: parts.port ?? 443), port > 0 else {
      throw RouterPackNetworkError.denied("来源主机未批准或格式不安全")
    }
    if host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
      guard isPublicAddress(host) else { throw RouterPackNetworkError.denied("不允许内网或特殊用途来源地址") }
      let components: [Substring] = host.split(separator: ".")
      guard components.count == 4, components.allSatisfy({ $0 == "0" || !$0.hasPrefix("0") }) else {
        throw RouterPackNetworkError.denied("不允许非标准 IP 格式")
      }
    }
    return (host, port)
  }

  static func isPublicAddress(_ value: String) -> Bool {
    var v4: in_addr = in_addr()
    if inet_pton(AF_INET, value, &v4) == 1 {
      let n: UInt32 = UInt32(bigEndian: v4.s_addr)
      let a: UInt32 = n >> 24
      let b: UInt32 = (n >> 16) & 255
      let c: UInt32 = (n >> 8) & 255
      if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
      if a == 100 && (64...127).contains(b) { return false }
      if a == 169 && b == 254 || a == 172 && (16...31).contains(b) { return false }
      if a == 192 && (b == 168 || b == 0 && (c == 0 || c == 2) || b == 88 && c == 99) { return false }
      if a == 198 && (b == 18 || b == 19 || b == 51 && c == 100) { return false }
      if a == 203 && b == 0 && c == 113 { return false }
      return true
    }
    var v6: in6_addr = in6_addr()
    guard inet_pton(AF_INET6, value, &v6) == 1 else { return false }
    let bytes: [UInt8] = withUnsafeBytes(of: &v6) { Array($0) }
    guard bytes[0] & 0xe0 == 0x20 else { return false }
    if bytes[0] == 0x20 && bytes[1] == 0x02 { return false }
    if bytes[0] == 0x20 && bytes[1] == 0x01 {
      if bytes[2] <= 1 || bytes[2] == 0x0d && bytes[3] == 0xb8 { return false }
    }
    return true
  }

  static func resolve(_ host: String, port: UInt16) async throws -> [String] {
    try await Task.detached(priority: .utility) {
      var hints: addrinfo = addrinfo()
      hints.ai_family = AF_UNSPEC
      var result: UnsafeMutablePointer<addrinfo>?
      guard getaddrinfo(host, String(port), &hints, &result) == 0, let first: UnsafeMutablePointer<addrinfo> = result else {
        throw RouterPackNetworkError.denied("来源 DNS 解析失败")
      }
      defer { freeaddrinfo(first) }
      var addresses: [String] = []
      var cursor: UnsafeMutablePointer<addrinfo>? = first
      while let entry: UnsafeMutablePointer<addrinfo> = cursor {
        defer { cursor = entry.pointee.ai_next }
        guard entry.pointee.ai_family == AF_INET || entry.pointee.ai_family == AF_INET6 else { continue }
        var buffer: [CChar] = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(entry.pointee.ai_addr, entry.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
        let address: String = String(cString: buffer)
        guard isPublicAddress(address) else { throw RouterPackNetworkError.denied("DNS 返回内网、回环或特殊用途地址，已拒绝来源") }
        if !addresses.contains(address) { addresses.append(address) }
      }
      guard !addresses.isEmpty else { throw RouterPackNetworkError.denied("DNS 没有可用的公网地址") }
      return addresses
    }.value
  }
}

struct RouterPackHTTPResponse {
  let status: Int
  let headers: [String: String]
  let body: Data

  static func decode(_ data: Data, limit: Int) throws -> RouterPackHTTPResponse {
    let delimiter: Data = Data([13, 10, 13, 10])
    guard let boundary: Range<Data.Index> = data.range(of: delimiter), boundary.lowerBound <= 65536,
          let header: String = String(data: data[..<boundary.lowerBound], encoding: .utf8) else {
      throw RouterPackNetworkError.malformed("HTTP 响应头无效")
    }
    let lines: [String] = header.components(separatedBy: "\r\n")
    let statusParts: [Substring] = (lines.first ?? "").split(separator: " ")
    guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/1."), let status: Int = Int(statusParts[1]) else {
      throw RouterPackNetworkError.malformed("HTTP 状态行无效")
    }
    var headers: [String: String] = [:]
    for line: String in lines.dropFirst() {
      guard let colon: String.Index = line.firstIndex(of: ":") else { throw RouterPackNetworkError.malformed("HTTP 字段无效") }
      let name: String = line[..<colon].lowercased()
      guard headers[name] == nil || !["content-length", "transfer-encoding", "location"].contains(name) else {
        throw RouterPackNetworkError.malformed("HTTP 关键字段重复")
      }
      headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    guard headers["content-encoding"] == nil || headers["content-encoding"]?.lowercased() == "identity" else {
      throw RouterPackNetworkError.malformed("来源未遵守 identity 编码要求")
    }
    let raw: Data = Data(data[boundary.upperBound...])
    let body: Data
    if let transfer: String = headers["transfer-encoding"] {
      guard transfer.lowercased() == "chunked", headers["content-length"] == nil else {
        throw RouterPackNetworkError.malformed("HTTP 分块传输字段冲突")
      }
      var rest: Data = raw
      var decoded: Data = Data()
      while true {
        guard let end: Range<Data.Index> = rest.range(of: Data([13, 10])),
              let sizeLine: String = String(data: rest[..<end.lowerBound], encoding: .ascii),
              let size: Int = Int(sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init) ?? "", radix: 16), size >= 0 else {
          throw RouterPackNetworkError.malformed("HTTP 分块长度无效")
        }
        rest = Data(rest[end.upperBound...])
        if size == 0 {
          guard rest.starts(with: [13, 10]) || rest.range(of: delimiter) != nil else { throw RouterPackNetworkError.malformed("HTTP 分块未结束") }
          break
        }
        guard size <= limit - decoded.count, rest.count >= size + 2, rest[size] == 13, rest[size + 1] == 10 else {
          throw RouterPackNetworkError.malformed("HTTP 分块不完整或超过大小限制")
        }
        decoded.append(rest.prefix(size))
        rest = Data(rest.dropFirst(size + 2))
      }
      body = decoded
    } else {
      guard let length: Int = headers["content-length"].flatMap(Int.init), length >= 0, length == raw.count else {
        if headers["content-length"] != nil { throw RouterPackNetworkError.malformed("HTTP 响应长度不一致") }
        guard raw.count <= limit else { throw RouterPackNetworkError.malformed("来源超过大小限制") }
        return RouterPackHTTPResponse(status: status, headers: headers, body: raw)
      }
      body = raw
    }
    guard body.count <= limit else { throw RouterPackNetworkError.malformed("来源超过大小限制") }
    return RouterPackHTTPResponse(status: status, headers: headers, body: body)
  }
}

#if canImport(Network)
private final class RouterPackPinnedRequest: @unchecked Sendable {
  private let lock: NSLock = NSLock()
  private var continuation: CheckedContinuation<Data, Error>?
  private var connection: NWConnection?
  private var finished: Bool = false
  private var cancelled: Bool = false
  private var received: Data = Data()
  private let queue: DispatchQueue = DispatchQueue(label: "com.minis.routerpack.https")

  func run(url: URL, address: String, host: String, port: UInt16, limit: Int) async throws -> Data {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
        lock.lock()
        self.continuation = continuation
        let shouldCancel: Bool = cancelled
        lock.unlock()
        if shouldCancel { finish(.failure(CancellationError())); return }
        let tls: NWProtocolTLS.Options = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, completion in
          let certificateTrust: SecTrust = sec_trust_copy_ref(trust).takeRetainedValue()
          SecTrustSetPolicies(certificateTrust, SecPolicyCreateSSL(true, host as CFString))
          completion(SecTrustEvaluateWithError(certificateTrust, nil))
        }, queue)
        let params: NWParameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let connection: NWConnection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!, using: params)
        lock.lock()
        self.connection = connection
        let stopped: Bool = finished || cancelled
        lock.unlock()
        if stopped { connection.cancel(); finish(.failure(CancellationError())); return }
        let parts: URLComponents = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let path: String = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        let target: String = path + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
        let authority: String = port == 443 ? host : "\(host):\(port)"
        let request: Data = Data("GET \(target) HTTP/1.1\r\nHost: \(authority)\r\nAccept: application/json, text/html;q=0.9, */*;q=0.1\r\nAccept-Encoding: identity\r\nUser-Agent: TelegramRouter-RouterPack/1\r\nConnection: close\r\n\r\n".utf8)
        connection.stateUpdateHandler = { [weak self] state in
          guard let self else { return }
          switch state {
          case .ready:
            connection.send(content: request, completion: .contentProcessed { [weak self] error in
              if let error { self?.finish(.failure(error)) } else { self?.receive(connection, limit: limit) }
            })
          case .failed(let error): self.finish(.failure(error))
          case .cancelled: self.finish(.failure(CancellationError()))
          default: break
          }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 25) { [weak self] in
          self?.finish(.failure(RouterPackNetworkError.denied("来源请求超时")))
        }
      }
    } onCancel: {
      self.lock.lock()
      self.cancelled = true
      self.lock.unlock()
      self.finish(.failure(CancellationError()))
    }
  }

  private func receive(_ connection: NWConnection, limit: Int) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
      guard let self else { return }
      if let data { self.received.append(data) }
      if self.received.count > limit + 262144 {
        self.finish(.failure(RouterPackNetworkError.denied("来源响应超过大小限制")))
      } else if let error {
        self.finish(.failure(error))
      } else if complete {
        self.finish(.success(self.received))
      } else {
        self.receive(connection, limit: limit)
      }
    }
  }

  private func finish(_ result: Result<Data, Error>) {
    lock.lock()
    guard !finished, let continuation: CheckedContinuation<Data, Error> = continuation else { lock.unlock(); return }
    finished = true
    self.continuation = nil
    let active: NWConnection? = connection
    connection = nil
    lock.unlock()
    active?.stateUpdateHandler = nil
    active?.cancel()
    continuation.resume(with: result)
  }
}
#endif

enum RouterPackHTTP {
  static func fetch(_ original: URL, approvedHosts: Set<String>, limit: Int = 4 * 1024 * 1024) async throws -> Data {
    var url: URL = original
    for _: Int in 0..<5 {
      try Task.checkCancellation()
      let source: (host: String, port: UInt16) = try RouterPackNetworkPolicy.checkedURL(url, approvedHosts: approvedHosts)
      let addresses: [String] = try await RouterPackNetworkPolicy.resolve(source.host, port: source.port)
      #if canImport(Network)
      let data: Data = try await RouterPackPinnedRequest().run(url: url, address: addresses[0], host: source.host, port: source.port, limit: limit)
      let response: RouterPackHTTPResponse = try RouterPackHTTPResponse.decode(data, limit: limit)
      if [301, 302, 303, 307, 308].contains(response.status) {
        guard let location: String = response.headers["location"], let next: URL = URL(string: location, relativeTo: url)?.absoluteURL else {
          throw RouterPackNetworkError.malformed("来源重定向无效")
        }
        _ = try RouterPackNetworkPolicy.checkedURL(next, approvedHosts: approvedHosts)
        url = next
        continue
      }
      guard response.status == 200 else { throw RouterPackNetworkError.denied("来源 HTTP \(response.status)") }
      return response.body
      #else
      _ = addresses
      throw RouterPackNetworkError.denied("此运行平台未提供经 TLS 主机名校验的固定地址传输")
      #endif
    }
    throw RouterPackNetworkError.denied("来源重定向次数超过限制")
  }
}
