import Foundation

@main
struct RouterPackNetworkHarness {
  static func main() throws {
    var passed: Int = 0
    func check(_ condition: Bool, _ name: String) {
      precondition(condition, name)
      passed += 1
    }
    let denied: [String] = ["0.0.0.0", "10.1.2.3", "127.0.0.1", "169.254.1.1", "100.64.0.1", "172.16.0.1", "172.31.255.255", "192.168.1.1", "192.0.0.1", "192.0.2.1", "198.18.0.1", "198.51.100.2", "203.0.113.1", "224.0.0.1", "255.255.255.255", "::1", "::ffff:127.0.0.1", "fe80::1", "fc00::1", "2001:db8::1", "2002:7f00:1::1"]
    for address: String in denied { check(!RouterPackNetworkPolicy.isPublicAddress(address), address) }
    for address: String in ["1.1.1.1", "8.8.8.8", "93.184.216.34", "2606:4700:4700::1111"] {
      check(RouterPackNetworkPolicy.isPublicAddress(address), address)
    }
    let approved: Set<String> = ["xiaopeng66.github.io"]
    let good: (host: String, port: UInt16) = try RouterPackNetworkPolicy.checkedURL(URL(string: "https://xiaopeng66.github.io/ai-welfare-daily/")!, approvedHosts: approved)
    check(good.host == "xiaopeng66.github.io" && good.port == 443, "approved HTTPS")
    for value: String in ["http://xiaopeng66.github.io/", "https://xiaopeng66.github.io.evil.test/", "https://user:secret@xiaopeng66.github.io/", "https://xiaopeng66.github.io./", "https://127.0.0.1/", "https://xiaopeng66.github.io:0/", "https://xiaopeng66.github.io/#fragment"] {
      do {
        _ = try RouterPackNetworkPolicy.checkedURL(URL(string: value)!, approvedHosts: approved)
        preconditionFailure("allowed \(value)")
      } catch { passed += 1 }
    }
    let response: RouterPackHTTPResponse = try RouterPackHTTPResponse.decode(Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8), limit: 100)
    check(response.status == 200 && String(decoding: response.body, as: UTF8.self) == "hello", "content length")
    let chunked: RouterPackHTTPResponse = try RouterPackHTTPResponse.decode(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhe\r\n3\r\nllo\r\n0\r\n\r\n".utf8), limit: 100)
    check(chunked.body == Data("hello".utf8), "chunked")
    for raw: String in ["HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhi", "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nh\r\n0\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\nx"] {
      do { _ = try RouterPackHTTPResponse.decode(Data(raw.utf8), limit: 100); preconditionFailure("malformed accepted") }
      catch { passed += 1 }
    }
    do { _ = try RouterPackHTTPResponse.decode(Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8), limit: 4); preconditionFailure("limit") }
    catch { passed += 1 }
    print("RouterPackNetworkHarness \(passed) checks passed; no network requests")
  }
}
