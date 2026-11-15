import Foundation

// 频道监听：Bot 不在频道内也能抓取公开频道最近消息（t.me/s/ 网页预览）
actor ChannelWatcher {
  struct Post: Sendable {
    let messageId: Int
    let text: String
    let date: Date?
    let hasMedia: Bool
  }

  // 公开频道：https://t.me/s/<name> 是官方网页预览，无需 bot 进频道
  func fetchPosts(channel: String, limit: Int = 20) async -> [Post] {
    let name: String = channel
      .replacingOccurrences(of: "@", with: "")
      .replacingOccurrences(of: "https://t.me/", with: "")
      .replacingOccurrences(of: "t.me/", with: "")
      .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    guard !name.isEmpty, let url: URL = URL(string: "https://t.me/s/\(name)") else { return [] }

    var req: URLRequest = URLRequest(url: url)
    req.timeoutInterval = 20
    req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
    guard let (data, response) = try? await URLSession.shared.data(for: req),
          (response as? HTTPURLResponse)?.statusCode == 200,
          let html: String = String(data: data, encoding: .utf8) else { return [] }

    return Array(parse(html: html).suffix(limit))
  }

  // 从 t.me/s/ 页面提取 post id、文字、时间
  func parse(html: String) -> [Post] {
    var posts: [Post] = []
    let blocks: [String] = splitBlocks(html)
    for block: String in blocks {
      guard let id: Int = firstInt(block, pattern: #"data-post="[^/]+/(\d+)""#) else { continue }
      let text: String = extractText(block)
      let hasMedia: Bool = block.contains("tgme_widget_message_photo_wrap")
        || block.contains("tgme_widget_message_video")
        || block.contains("tgme_widget_message_document")
      let date: Date? = firstString(block, pattern: #"<time[^>]*datetime="([^"]+)""#).flatMap { ISO8601DateFormatter().date(from: $0) }
      if text.isEmpty && !hasMedia { continue }
      posts.append(Post(messageId: id, text: text, date: date, hasMedia: hasMedia))
    }
    return posts.sorted { $0.messageId < $1.messageId }
  }

  private func splitBlocks(_ html: String) -> [String] {
    let marker: String = "tgme_widget_message_wrap"
    var out: [String] = []
    var search: Range<String.Index> = html.startIndex..<html.endIndex
    while let r: Range<String.Index> = html.range(of: marker, range: search) {
      let start: String.Index = r.lowerBound
      let end: String.Index = html.index(start, offsetBy: 6000, limitedBy: html.endIndex) ?? html.endIndex
      out.append(String(html[start..<end]))
      search = end..<html.endIndex
    }
    return out
  }

  // 只取 tgme_widget_message_text 内的纯文本，并把 <br> 转成换行
  private func extractText(_ block: String) -> String {
    guard let s: Range<String.Index> = block.range(of: "tgme_widget_message_text"),
          let gt: Range<String.Index> = block.range(of: ">", range: s.upperBound..<block.endIndex),
          let close: Range<String.Index> = block.range(of: #"<div class="tgme_widget_message_footer"#, range: gt.upperBound..<block.endIndex) else {
      return ""
    }
    var text: String = String(block[gt.upperBound..<close.lowerBound])
    text = text.replacingOccurrences(of: "<br/>", with: "\n")
    text = text.replacingOccurrences(of: "<br>", with: "\n")
    text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    text = text.replacingOccurrences(of: "&amp;", with: "&")
    text = text.replacingOccurrences(of: "&lt;", with: "<")
    text = text.replacingOccurrences(of: "&gt;", with: ">")
    text = text.replacingOccurrences(of: "&quot;", with: "\"")
    text = text.replacingOccurrences(of: "&#39;", with: "'")
    text = text.replacingOccurrences(of: "&nbsp;", with: " ")
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func firstInt(_ s: String, pattern: String) -> Int? {
    firstString(s, pattern: pattern).flatMap { Int($0) }
  }

  private func firstString(_ s: String, pattern: String) -> String? {
    guard let re: NSRegularExpression = try? NSRegularExpression(pattern: pattern),
          let m: NSTextCheckingResult = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
          m.numberOfRanges > 1,
          let r: Range = Range(m.range(at: 1), in: s) else { return nil }
    return String(s[r])
  }
}
