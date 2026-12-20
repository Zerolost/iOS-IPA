import Foundation

enum TargetKind: String, Codable, CaseIterable, Sendable {
  case chat
  case forumTopic
  case general
  case directMessages

  var label: String {
    switch self {
    case .chat: return "频道 / 群聊"
    case .forumTopic: return "话题"
    case .general: return "General 话题"
    case .directMessages: return "频道私信话题"
    }
  }
}

struct Destination: Identifiable, Codable, Hashable, Sendable {
  var id: String = UUID().uuidString
  var name: String
  var chatId: Int64
  var chatTitle: String = ""
  var kind: TargetKind = .chat
  var threadId: Int64?
  var communityId: Int64?
  var communityName: String = ""
  var aliases: [String] = []
  var keywords: [String] = []
  var enabled: Bool = true
  var note: String = ""

  var displayKind: String {
    switch kind {
    case .chat: return "频道/群聊"
    case .forumTopic: return "话题 #\(threadId ?? 0)"
    case .general: return "General"
    case .directMessages: return "私信话题 #\(threadId ?? 0)"
    }
  }

  var routeLabel: String {
    let base: String = communityName.isEmpty ? chatTitle.isEmpty ? String(chatId) : chatTitle : "\(communityName) · \(chatTitle.isEmpty ? String(chatId) : chatTitle)"
    switch kind {
    case .chat: return base
    case .forumTopic: return "\(base) / \(name) (\(threadId ?? 0))"
    case .general: return "\(base) / General"
    case .directMessages: return "\(base) / DM \(threadId ?? 0)"
    }
  }
}

struct Rule: Identifiable, Codable, Hashable, Sendable {
  var id: String = UUID().uuidString
  var name: String
  var pattern: String
  var isRegex: Bool = false
  var destinationId: String
  var priority: Int = 0
  var enabled: Bool = true
}

struct AIConfig: Codable, Hashable, Sendable {
  var enabled: Bool = false
  var baseURL: String = "https://api.openai.com/v1"
  var model: String = "gpt-4o-mini"
  var apiKey: String = ""
  var temperature: Double = 0.1
  var timeout: Int = 20
  var systemPrompt: String = "你是 Telegram 消息路由分类器。只输出 JSON：{\"destination_id\":\"...\",\"confidence\":0.0,\"reason\":\"...\"}。不要输出其它文字。"
  var minConfidence: Double = 0.55
  // 聊天测试模式：直接对话，不做路由
  var chatEnabled: Bool = true
  var chatSystemPrompt: String = ""
  var chatMaxTokens: Int = 800
  // 私聊对话是否走人格（群友腔），关闭则回退为普通助手
  var personaEnabled: Bool = true
  var personaName: String = Persona.defaultName

  enum CodingKeys: String, CodingKey {
    case enabled, baseURL, model, apiKey, temperature, timeout, systemPrompt, minConfidence
    case chatEnabled, chatSystemPrompt, chatMaxTokens, personaEnabled, personaName
  }

  init() {}

  // 自定义为空则用内置人格
  var effectiveChatPrompt: String {
    if personaEnabled {
      let custom: String = chatSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
      return custom.isEmpty ? Persona.defaultPrompt : custom
    }
    return chatSystemPrompt.isEmpty ? "你是一个简洁、直接的中文助手。回答尽量短。" : chatSystemPrompt
  }

  init(from decoder: Decoder) throws {
    let c: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
    enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
    baseURL = (try? c.decode(String.self, forKey: .baseURL)) ?? "https://api.openai.com/v1"
    model = (try? c.decode(String.self, forKey: .model)) ?? "gpt-4o-mini"
    apiKey = (try? c.decode(String.self, forKey: .apiKey)) ?? ""
    temperature = (try? c.decode(Double.self, forKey: .temperature)) ?? 0.1
    timeout = (try? c.decode(Int.self, forKey: .timeout)) ?? 20
    systemPrompt = (try? c.decode(String.self, forKey: .systemPrompt)) ?? AIConfig().systemPrompt
    minConfidence = (try? c.decode(Double.self, forKey: .minConfidence)) ?? 0.55
    chatEnabled = (try? c.decode(Bool.self, forKey: .chatEnabled)) ?? true
    chatSystemPrompt = (try? c.decode(String.self, forKey: .chatSystemPrompt)) ?? ""
    chatMaxTokens = (try? c.decode(Int.self, forKey: .chatMaxTokens)) ?? 800
    personaEnabled = (try? c.decode(Bool.self, forKey: .personaEnabled)) ?? true
    personaName = (try? c.decode(String.self, forKey: .personaName)) ?? Persona.defaultName
  }
}

// 个人账号（TDLib / MTProto）通道
struct MTProtoConfig: Codable, Hashable, Sendable {
  var enabled: Bool = false
  // my.telegram.org 申请，类型选 Other
  var apiId: String = ""
  var apiHash: String = ""
  var phone: String = ""
  // 代理
  var proxyEnabled: Bool = false
  var proxyServer: String = ""
  var proxyPort: Int = 1080
  var proxyType: String = "socks5"   // socks5 / http / mtproto
  var proxySecret: String = ""

  enum CodingKeys: String, CodingKey {
    case enabled, apiId, apiHash, phone
    case proxyEnabled, proxyServer, proxyPort, proxyType, proxySecret
  }

  init() {}

  init(from decoder: Decoder) throws {
    let c: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
    enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
    apiId = (try? c.decode(String.self, forKey: .apiId)) ?? ""
    apiHash = (try? c.decode(String.self, forKey: .apiHash)) ?? ""
    phone = (try? c.decode(String.self, forKey: .phone)) ?? ""
    proxyEnabled = (try? c.decode(Bool.self, forKey: .proxyEnabled)) ?? false
    proxyServer = (try? c.decode(String.self, forKey: .proxyServer)) ?? ""
    proxyPort = (try? c.decode(Int.self, forKey: .proxyPort)) ?? 1080
    proxyType = (try? c.decode(String.self, forKey: .proxyType)) ?? "socks5"
    proxySecret = (try? c.decode(String.self, forKey: .proxySecret)) ?? ""
  }
}

// 独家技术：动态发送闸门
struct PacingConfig: Codable, Hashable, Sendable {
  // 令牌桶：每分钟条数 / 每分钟字节
  var countPerMinute: Int = 18
  var bytesPerMinute: Int = 40 * 1024 * 1024
  // 抖动区间（秒）
  var jitterMin: Double = 0.8
  var jitterMax: Double = 2.6
  // FLOOD_WAIT 加倍退避上限（秒）
  var floodBackoffCap: Double = 3600
  // 连续失败多少条后自动降速
  var degradeAfterFailures: Int = 2
  var degradeFactor: Double = 0.5
  // 发送窗口（本地时间小时，留空=全天）
  var quietHours: [Int] = []

  enum CodingKeys: String, CodingKey {
    case countPerMinute, bytesPerMinute, jitterMin, jitterMax
    case floodBackoffCap, degradeAfterFailures, degradeFactor, quietHours
  }

  init() {}

  init(from decoder: Decoder) throws {
    let c: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
    let d: PacingConfig = PacingConfig()
    countPerMinute = (try? c.decode(Int.self, forKey: .countPerMinute)) ?? d.countPerMinute
    bytesPerMinute = (try? c.decode(Int.self, forKey: .bytesPerMinute)) ?? d.bytesPerMinute
    jitterMin = (try? c.decode(Double.self, forKey: .jitterMin)) ?? d.jitterMin
    jitterMax = (try? c.decode(Double.self, forKey: .jitterMax)) ?? d.jitterMax
    floodBackoffCap = (try? c.decode(Double.self, forKey: .floodBackoffCap)) ?? d.floodBackoffCap
    degradeAfterFailures = (try? c.decode(Int.self, forKey: .degradeAfterFailures)) ?? d.degradeAfterFailures
    degradeFactor = (try? c.decode(Double.self, forKey: .degradeFactor)) ?? d.degradeFactor
    quietHours = (try? c.decode([Int].self, forKey: .quietHours)) ?? []
  }
}

struct RouterConfig: Codable, Sendable {
  var botToken: String = ""
  var ownerIds: [Int64] = []
  var destinations: [Destination] = []
  var rules: [Rule] = []
  var ai: AIConfig = AIConfig()
  var dryRun: Bool = false
  var requireConfirm: Bool = false
  var allowSelfTrigger: Bool = false
  var lowPowerPolling: Bool = true
  var pollingTimeout: Int = 25
  var albumDebounceMs: Int = 800
  var logLimit: Int = 300
  var archive: ArchiveConfig = ArchiveConfig()
  var watchers: [Watcher] = []
  var filters: FilterConfig = FilterConfig()
  var mtproto: MTProtoConfig = MTProtoConfig()
  var pacing: PacingConfig = PacingConfig()

  static let empty: RouterConfig = RouterConfig()

  enum CodingKeys: String, CodingKey {
    case botToken, ownerIds, destinations, rules, ai, dryRun, requireConfirm
    case allowSelfTrigger, lowPowerPolling, pollingTimeout, albumDebounceMs, logLimit
    case archive, watchers, filters, mtproto, pacing
  }

  init() {}

  init(from decoder: Decoder) throws {
    let c: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
    botToken = (try? c.decode(String.self, forKey: .botToken)) ?? ""
    ownerIds = (try? c.decode([Int64].self, forKey: .ownerIds)) ?? []
    destinations = (try? c.decode([Destination].self, forKey: .destinations)) ?? []
    rules = (try? c.decode([Rule].self, forKey: .rules)) ?? []
    ai = (try? c.decode(AIConfig.self, forKey: .ai)) ?? AIConfig()
    dryRun = (try? c.decode(Bool.self, forKey: .dryRun)) ?? false
    requireConfirm = (try? c.decode(Bool.self, forKey: .requireConfirm)) ?? false
    allowSelfTrigger = (try? c.decode(Bool.self, forKey: .allowSelfTrigger)) ?? false
    lowPowerPolling = (try? c.decode(Bool.self, forKey: .lowPowerPolling)) ?? true
    pollingTimeout = (try? c.decode(Int.self, forKey: .pollingTimeout)) ?? 25
    albumDebounceMs = (try? c.decode(Int.self, forKey: .albumDebounceMs)) ?? 800
    logLimit = (try? c.decode(Int.self, forKey: .logLimit)) ?? 300
    archive = (try? c.decode(ArchiveConfig.self, forKey: .archive)) ?? ArchiveConfig()
    watchers = (try? c.decode([Watcher].self, forKey: .watchers)) ?? []
    filters = (try? c.decode(FilterConfig.self, forKey: .filters)) ?? FilterConfig()
    mtproto = (try? c.decode(MTProtoConfig.self, forKey: .mtproto)) ?? MTProtoConfig()
    pacing = (try? c.decode(PacingConfig.self, forKey: .pacing)) ?? PacingConfig()
  }
}

// 压缩包处理
struct ArchiveConfig: Codable, Hashable, Sendable {
  var enabled: Bool = true
  // 预设密码：命中即静默使用
  var presetPasswords: [String] = []
  // 是否把解压出的文件重新打包发送（避免逐条刷屏）
  var repackToZip: Bool = true
  var maxFileCount: Int = 60
  var maxTotalMB: Int = 45
  // 附件/介绍配对：同一批内的介绍文字与文件自动合并投递
  var pairIntroWithFiles: Bool = true
  var introWaitSeconds: Int = 90

  enum CodingKeys: String, CodingKey {
    case enabled, presetPasswords, repackToZip, maxFileCount, maxTotalMB, pairIntroWithFiles, introWaitSeconds
  }

  init() {}

  init(from decoder: Decoder) throws {
    let c: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
    enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
    presetPasswords = (try? c.decode([String].self, forKey: .presetPasswords)) ?? []
    repackToZip = (try? c.decode(Bool.self, forKey: .repackToZip)) ?? true
    maxFileCount = (try? c.decode(Int.self, forKey: .maxFileCount)) ?? 60
    maxTotalMB = (try? c.decode(Int.self, forKey: .maxTotalMB)) ?? 45
    pairIntroWithFiles = (try? c.decode(Bool.self, forKey: .pairIntroWithFiles)) ?? true
    introWaitSeconds = (try? c.decode(Int.self, forKey: .introWaitSeconds)) ?? 90
  }
}

// 监听频道（Bot 不必加入）
struct Watcher: Identifiable, Codable, Hashable, Sendable {
  var id: String = UUID().uuidString
  // 公开频道用 @username；私有频道需要 Bot 在频道内或转发获取
  var channel: String
  var title: String = ""
  var chatId: Int64?
  var destinationId: String
  var enabled: Bool = true
  var stripLinks: Bool = true
  var dropPromo: Bool = true
  var lastSeenMessageId: Int = 0

  enum CodingKeys: String, CodingKey {
    case id, channel, title, chatId, destinationId, enabled, stripLinks, dropPromo, lastSeenMessageId
  }

  init() {
    channel = ""
    destinationId = ""
  }

  init(from decoder: Decoder) throws {
    let c: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
    id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
    channel = (try? c.decode(String.self, forKey: .channel)) ?? ""
    title = (try? c.decode(String.self, forKey: .title)) ?? ""
    chatId = try? c.decode(Int64.self, forKey: .chatId)
    destinationId = (try? c.decode(String.self, forKey: .destinationId)) ?? ""
    enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
    stripLinks = (try? c.decode(Bool.self, forKey: .stripLinks)) ?? true
    dropPromo = (try? c.decode(Bool.self, forKey: .dropPromo)) ?? true
    lastSeenMessageId = (try? c.decode(Int.self, forKey: .lastSeenMessageId)) ?? 0
  }
}

// 内容清洗与推广过滤
struct FilterConfig: Codable, Hashable, Sendable {
  var stripLinks: Bool = true
  var stripMentions: Bool = true
  var stripHashtags: Bool = true
  var stripEmojiLinks: Bool = true
  var dropPromo: Bool = true
  var promoKeywords: [String] = [
    "加群", "进群", "加入频道", "点击关注", "关注公众号", "推广", "广告", "合作", "商务",
    "推广位", "赞助", "赞助商", "优惠", "折扣", "返利", "邀请码", "注册送", "首充",
    "telegram.me/", "t.me/joinchat", "https://t.me/+", "拼团", "秒杀", "限时特价"
  ]
  var promoLinkHosts: [String] = ["t.me", "telegram.me", "t.cn", "bit.ly", "短链"]
  // 命中推广特征的比例阈值
  var promoMinScore: Int = 1

  enum CodingKeys: String, CodingKey {
    case stripLinks, stripMentions, stripHashtags, stripEmojiLinks, dropPromo
    case promoKeywords, promoLinkHosts, promoMinScore
  }

  init() {}

  init(from decoder: Decoder) throws {
    let c: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
    let def: FilterConfig = FilterConfig()
    stripLinks = (try? c.decode(Bool.self, forKey: .stripLinks)) ?? def.stripLinks
    stripMentions = (try? c.decode(Bool.self, forKey: .stripMentions)) ?? def.stripMentions
    stripHashtags = (try? c.decode(Bool.self, forKey: .stripHashtags)) ?? def.stripHashtags
    stripEmojiLinks = (try? c.decode(Bool.self, forKey: .stripEmojiLinks)) ?? def.stripEmojiLinks
    dropPromo = (try? c.decode(Bool.self, forKey: .dropPromo)) ?? def.dropPromo
    promoKeywords = (try? c.decode([String].self, forKey: .promoKeywords)) ?? def.promoKeywords
    promoLinkHosts = (try? c.decode([String].self, forKey: .promoLinkHosts)) ?? def.promoLinkHosts
    promoMinScore = (try? c.decode(Int.self, forKey: .promoMinScore)) ?? def.promoMinScore
  }
}

// 作品档案：介绍与后续更新配对
struct WorkProfile: Identifiable, Codable, Sendable {
  var id: String = UUID().uuidString
  var title: String
  var destinationId: String
  var introMessageId: Int?
  var introChatId: Int64?
  var updatedAt: Date = Date()
  var lastVolume: String = ""
  var fileCount: Int = 0
}

struct RouteDecision: Codable, Sendable {
  var destinationId: String?
  var confidence: Double
  var reason: String
  var source: String
}

struct LogEntry: Identifiable, Codable, Sendable {
  var id: String = UUID().uuidString
  var date: Date = Date()
  var level: String = "info"
  var text: String
}

struct PendingSend: Identifiable, Codable, Sendable {
  var id: String = UUID().uuidString
  var fromChatId: Int64
  var fromMessageId: Int
  var fromMessageIds: [Int] = []
  var preview: String
  var destinationId: String
  var reason: String
  var date: Date = Date()
}
