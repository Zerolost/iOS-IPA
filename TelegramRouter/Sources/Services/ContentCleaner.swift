import Foundation

// 内容清洗：去链接/提及/话题/富文本，识别推广，抽取文件名与卷章
enum ContentCleaner {

  struct CleanResult: Sendable {
    var text: String
    var removedLinks: Int
    var promoScore: Int
    var isPromo: Bool
    var reason: String
  }

  // 移除 URL、t.me 链接、@提及、#话题，可选整行删除纯推广行
  static func clean(_ input: String, filter: FilterConfig) -> CleanResult {
    var text: String = input
    var removed: Int = 0

    if filter.stripLinks {
      let patterns: [String] = [
        #"https?://\S+"#,
        #"(?i)\b(?:t\.me|telegram\.me|telegram\.dog)/\S*"#,
        #"(?i)\bwww\.\S+"#,
        #"<\s*a[^>]*>.*?<\s*/\s*a\s*>"#,
        #"[【\[［(（]\s*链接\s*[:：].*?[】\]］)）]"#
      ]
      for p in patterns {
        guard let re: NSRegularExpression = try? NSRegularExpression(pattern: p, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { continue }
        let hits: Int = re.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        if hits > 0 {
          removed += hits
          text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }
      }
    }
    if filter.stripMentions {
      if let re: NSRegularExpression = try? NSRegularExpression(pattern: #"(?<![\w])@[A-Za-z0-9_]{3,}"#) {
        let hits: Int = re.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        if hits > 0 {
          removed += hits
          text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }
      }
    }
    if filter.stripHashtags {
      if let re: NSRegularExpression = try? NSRegularExpression(pattern: #"(?<![\w])#[^\s#]{1,30}"#) {
        let hits: Int = re.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
        if hits > 0 {
          removed += hits
          text = re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }
      }
    }

    // 逐行清理：去掉推广行与清洗后为空的行
    let lines: [String] = text.components(separatedBy: .newlines)
    var kept: [String] = []
    var promoHits: Int = 0
    for line in lines {
      let trimmed: String = line.trimmingCharacters(in: .whitespaces)
      if trimmed.isEmpty { continue }
      if filter.dropPromo, isPromoLine(trimmed, filter: filter) {
        promoHits += 1
        continue
      }
      kept.append(trimmed)
    }
    text = kept.joined(separator: "\n")
    text = text.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
    text = text.trimmingCharacters(in: .whitespacesAndNewlines)

    let promo: Bool = filter.dropPromo && promoHits >= max(1, filter.promoMinScore)
    return CleanResult(
      text: text,
      removedLinks: removed,
      promoScore: promoHits,
      isPromo: promo,
      reason: promo ? "命中推广特征 \(promoHits) 处" : ""
    )
  }

  static func isPromoLine(_ line: String, filter: FilterConfig) -> Bool {
    let lower: String = line.lowercased()
    for kw: String in filter.promoKeywords where !kw.isEmpty {
      if lower.contains(kw.lowercased()) { return true }
    }
    // 纯链接/纯联系方式行
    let stripped: String = line.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
    if stripped.trimmingCharacters(in: .whitespaces).isEmpty && line.count > 8 { return true }
    return false
  }

  // 从文件名推断作品名与卷/章
  struct FileInfo: Sendable {
    var fileName: String
    var workTitle: String
    var volume: String
    var extensionName: String
  }

  static func parseFileName(_ name: String) -> FileInfo {
    let ext: String = (name as NSString).pathExtension.lowercased()
    var base: String = (name as NSString).deletingPathExtension
    base = base.replacingOccurrences(of: "_", with: " ")
    base = base.replacingOccurrences(of: ".", with: " ")
    base = base.replacingOccurrences(of: "【", with: " ")
    base = base.replacingOccurrences(of: "】", with: " ")

    // 卷 / 章 / 话
    let volPatterns: [String] = [
      #"[第]?\s*(\d{1,4})\s*[卷冊册]"#,
      #"[第]?\s*(\d{1,4})\s*[章回话話]"#,
      #"(?i)\bvol(?:ume)?\.?\s*(\d{1,4})"#,
      #"(?i)\bv\s?(\d{1,4})\b"#,
      #"[\(（\[]\s*(\d{1,4})\s*[\)）\]]"#
    ]
    var volume: String = ""
    var titlePart: String = base
    for p: String in volPatterns {
      guard let re: NSRegularExpression = try? NSRegularExpression(pattern: p),
            let m: NSTextCheckingResult = re.firstMatch(in: base, range: NSRange(base.startIndex..., in: base)),
            m.numberOfRanges > 1,
            let r: Range = Range(m.range(at: 0), in: base) else { continue }
      let matched: String = String(base[r])
      let digits: String = (1..<m.numberOfRanges).compactMap { i in
        Range(m.range(at: i), in: base).map { String(base[$0]) }
      }.first ?? ""
      if !digits.isEmpty {
        let isChapter: Bool = matched.contains("章") || matched.contains("回") || matched.contains("话") || matched.contains("話")
        volume = isChapter ? "第\(digits)章" : "第\(digits)卷"
        titlePart = base.replacingCharacters(in: r, with: " ")
        break
      }
    }
    titlePart = titlePart
      .replacingOccurrences(of: #"[\(（\[].*?[\)）\]]"#, with: " ", options: .regularExpression)
      .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
      .replacingOccurrences(of: #"(?i)\b(epub|txt|azw3|mobi|pdf|zip|rar|7z|cbz)\b"#, with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespaces)

    return FileInfo(fileName: name, workTitle: titlePart.isEmpty ? base : titlePart, volume: volume, extensionName: ext)
  }

  static func isArchive(_ name: String) -> Bool {
    let ext: String = (name as NSString).pathExtension.lowercased()
    return ["zip", "cbz", "rar", "7z", "tar", "gz", "tgz"].contains(ext)
  }

  static func isEbook(_ name: String) -> Bool {
    let ext: String = (name as NSString).pathExtension.lowercased()
    return ["epub", "txt", "azw3", "mobi", "pdf", "cbz", "djvu", "fb2", "doc", "docx"].contains(ext)
  }
}
