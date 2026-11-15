import Foundation

// 鲸鲸的多气泡拆分协议：模型输出的每一行 = 一条 Telegram 消息
enum PersonaBubbles {
  static let maxBubbles: Int = 4
  static let maxLineChars: Int = 36
  static let fallback: String = "嗯……"

  static func split(_ raw: String) -> [String] {
    // 1. 统一换行
    var text: String = raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)

    // 2. 去掉代码块（人格不写代码块；真需要代码时保留为单行）
    text = text.replacingOccurrences(of: "```[a-zA-Z]*", with: "")

    // 3. 按行切
    var lines: [String] = text.components(separatedBy: "\n")

    // 4. 逐行清洗
    lines = lines.compactMap { line -> String? in
      var s: String = line.trimmingCharacters(in: .whitespaces)
      guard !s.isEmpty else { return nil }
      // 去行首编号 1. 1) 1、
      s = s.replacingOccurrences(of: #"^\d{1,2}\s*[\.\)、:：]\s*"#, with: "", options: .regularExpression)
      // 去行首符号（不含 *，避免吃掉 **加粗** 的开头）
      s = s.replacingOccurrences(of: #"^[\-•>·]+\s*"#, with: "", options: .regularExpression)
      // 去「鲸鲸：」前缀
      s = s.replacingOccurrences(of: #"^(鲸鲸|小鲸鱼|Bot|bot)\s*[:：]\s*"#, with: "", options: .regularExpression)
      // 去 Markdown 强调
      s = s.replacingOccurrences(of: #"\*\*(.+?)\*\*"#, with: "$1", options: .regularExpression)
      s = s.replacingOccurrences(of: #"__(.+?)__"#, with: "$1", options: .regularExpression)
      s = s.replacingOccurrences(of: #"(?<!\*)\*(?!\*)(.+?)(?<!\*)\*(?!\*)"#, with: "$1", options: .regularExpression)
      s = s.replacingOccurrences(of: #"`(.+?)`"#, with: "$1", options: .regularExpression)
      s = s.replacingOccurrences(of: #"^#{1,6}\s*"#, with: "", options: .regularExpression)
      s = s.replacingOccurrences(of: #"^>\s?"#, with: "", options: .regularExpression)
      s = s.trimmingCharacters(in: .whitespaces)
      guard !s.isEmpty else { return nil }
      // 纯括号动作/内心戏整行丢弃
      if s.hasPrefix("（") && s.hasSuffix("）") { return nil }
      if s.hasPrefix("(") && s.hasSuffix(")") { return nil }
      return s
    }

    // 5. 单行过长时按标点再切
    var expanded: [String] = []
    for line in lines {
      if line.count <= maxLineChars {
        expanded.append(line)
        continue
      }
      expanded.append(contentsOf: hardSplit(line))
    }

    // 6. 上限 4 条
    if expanded.count > maxBubbles {
      expanded = Array(expanded.prefix(maxBubbles))
    }
    return expanded.isEmpty ? [fallback] : expanded
  }

  // 按 。！？… 切成较短的片段，尽量贴近 30 字
  static func hardSplit(_ line: String) -> [String] {
    var parts: [String] = []
    var buffer: String = ""
    for ch in line {
      buffer.append(ch)
      if "。！？…!?".contains(ch) {
        let t: String = buffer.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { parts.append(t) }
        buffer = ""
      }
    }
    let tail: String = buffer.trimmingCharacters(in: .whitespaces)
    if !tail.isEmpty { parts.append(tail) }
    if parts.isEmpty || (parts.count == 1 && parts[0].count > 30) {
      // 没有标点可切：按 26 字硬断，避免出现超长单条
      var chunks: [String] = []
      var cur: String = ""
      for ch in line {
        cur.append(ch)
        if cur.count >= 26 {
          chunks.append(cur)
          cur = ""
        }
      }
      if !cur.isEmpty { chunks.append(cur) }
      parts = chunks
    }

    // 合并过短片段，避免「喵。」单独一条
    var merged: [String] = []
    for p in parts {
      if let last = merged.last, last.count + p.count <= 28 {
        merged[merged.count - 1] = last + p
      } else {
        merged.append(p)
      }
    }
    return merged
  }
}
