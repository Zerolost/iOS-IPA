import Foundation

struct TGChat: Decodable, Hashable, Sendable {
  let id: Int64
  let type: String
  let title: String?
  let username: String?
  let firstName: String?
  let isForum: Bool?
  let isDirectMessages: Bool?
  let linkedChatId: Int64?
  let hasProtectedContent: Bool?

  enum CodingKeys: String, CodingKey {
    case id, type, title, username
    case firstName = "first_name"
    case isForum = "is_forum"
    case isDirectMessages = "is_direct_messages"
    case linkedChatId = "linked_chat_id"
    case hasProtectedContent = "has_protected_content"
  }
}

struct TGUser: Decodable, Hashable, Sendable {
  let id: Int64
  let isBot: Bool?
  let firstName: String?
  let username: String?

  enum CodingKeys: String, CodingKey {
    case id
    case isBot = "is_bot"
    case firstName = "first_name"
    case username
  }
}

struct TGEntity: Decodable, Sendable {
  let type: String
  let offset: Int
  let length: Int
  let user: TGUser?
}

struct TGReplyMessage: Decodable, Sendable {
  let messageId: Int
  let from: TGUser?
  let text: String?

  enum CodingKeys: String, CodingKey {
    case messageId = "message_id"
    case from, text
  }
}

struct TGPhotoSize: Decodable, Sendable {
  let fileId: String
  let fileUniqueId: String?
  let width: Int?
  let height: Int?
  let fileSize: Int?

  enum CodingKeys: String, CodingKey {
    case fileId = "file_id"
    case fileUniqueId = "file_unique_id"
    case width, height
    case fileSize = "file_size"
  }
}

struct TGDocument: Decodable, Sendable {
  let fileId: String
  let fileName: String?
  let mimeType: String?
  let fileSize: Int?

  enum CodingKeys: String, CodingKey {
    case fileId = "file_id"
    case fileName = "file_name"
    case mimeType = "mime_type"
    case fileSize = "file_size"
  }
}

struct TGVideo: Decodable, Sendable {
  let fileId: String
  let fileName: String?
  let mimeType: String?

  enum CodingKeys: String, CodingKey {
    case fileId = "file_id"
    case fileName = "file_name"
    case mimeType = "mime_type"
  }
}

struct TGAudio: Decodable, Sendable {
  let fileId: String
  let fileName: String?
  let mimeType: String?

  enum CodingKeys: String, CodingKey {
    case fileId = "file_id"
    case fileName = "file_name"
    case mimeType = "mime_type"
  }
}

struct TGVoice: Decodable, Sendable {
  let fileId: String
  let mimeType: String?
  let duration: Int?

  enum CodingKeys: String, CodingKey {
    case fileId = "file_id"
    case mimeType = "mime_type"
    case duration
  }
}

struct TGAnimation: Decodable, Sendable {
  let fileId: String
  let fileName: String?

  enum CodingKeys: String, CodingKey {
    case fileId = "file_id"
    case fileName = "file_name"
  }
}

struct TGSticker: Decodable, Sendable {
  let fileId: String
  let emoji: String?

  enum CodingKeys: String, CodingKey {
    case fileId = "file_id"
    case emoji
  }
}

struct TGDirectMessagesTopic: Decodable, Sendable {
  let topicId: Int64

  enum CodingKeys: String, CodingKey {
    case topicId = "topic_id"
  }
}

struct TGForumTopicCreated: Decodable, Sendable {
  let name: String
  let iconColor: Int?

  enum CodingKeys: String, CodingKey {
    case name
    case iconColor = "icon_color"
  }
}

struct TGForumTopicEdited: Decodable, Sendable {
  let name: String?

  enum CodingKeys: String, CodingKey {
    case name
  }
}

struct TGOrigin: Decodable, Sendable {
  let type: String
  let chat: TGChat?
  let senderChat: TGChat?
  let messageId: Int?
  let senderUser: TGUser?
  let senderUserName: String?

  enum CodingKeys: String, CodingKey {
    case type, chat
    case senderChat = "sender_chat"
    case messageId = "message_id"
    case senderUser = "sender_user"
    case senderUserName = "sender_user_name"
  }
}

struct TGChatMemberUpdated: Decodable, Sendable {
  let chat: TGChat
  let from: TGUser
  let date: Int
  let oldStatus: String
  let newStatus: String
  let canPostMessages: Bool?
  let canManageTopics: Bool?
  let canManageDirectMessages: Bool?

  enum CodingKeys: String, CodingKey {
    case chat, from, date
    case oldMember = "old_chat_member"
    case newMember = "new_chat_member"
  }

  init(from decoder: Decoder) throws {
    let c: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
    chat = try c.decode(TGChat.self, forKey: .chat)
    from = try c.decode(TGUser.self, forKey: .from)
    date = (try? c.decode(Int.self, forKey: .date)) ?? 0
    let old: [String: JSONValue]? = try? c.decode([String: JSONValue].self, forKey: .oldMember)
    let new: [String: JSONValue]? = try? c.decode([String: JSONValue].self, forKey: .newMember)
    oldStatus = old?["status"]?.stringValue ?? ""
    newStatus = new?["status"]?.stringValue ?? ""
    canPostMessages = new?["can_post_messages"]?.boolValue
    canManageTopics = new?["can_manage_topics"]?.boolValue
    canManageDirectMessages = new?["can_manage_direct_messages"]?.boolValue
  }
}

struct TGMessage: Decodable, Sendable {
  let messageId: Int
  let date: Int
  let chat: TGChat
  let from: TGUser?
  let senderChat: TGChat?
  let messageThreadId: Int?
  let isTopicMessage: Bool?
  let isAutomaticForward: Bool?
  let directMessagesTopic: TGDirectMessagesTopic?
  let forwardOrigin: TGOrigin?
  let mediaGroupId: String?
  let text: String?
  let caption: String?
  let entities: [TGEntity]?
  let replyToMessage: TGReplyMessage?
  let photo: [TGPhotoSize]?
  let document: TGDocument?
  let video: TGVideo?
  let audio: TGAudio?
  let voice: TGVoice?
  let animation: TGAnimation?
  let sticker: TGSticker?
  let forumTopicCreated: TGForumTopicCreated?
  let forumTopicEdited: TGForumTopicEdited?
  let forumTopicClosed: Bool?
  let forumTopicReopened: Bool?
  let newChatTitle: String?
  let hasProtectedContent: Bool?

  enum CodingKeys: String, CodingKey {
    case messageId = "message_id"
    case date, chat, from
    case senderChat = "sender_chat"
    case messageThreadId = "message_thread_id"
    case isTopicMessage = "is_topic_message"
    case isAutomaticForward = "is_automatic_forward"
    case directMessagesTopic = "direct_messages_topic"
    case forwardOrigin = "forward_origin"
    case mediaGroupId = "media_group_id"
    case text, caption, photo, document, video, audio, voice, animation, sticker, entities
    case replyToMessage = "reply_to_message"
    case forumTopicCreated = "forum_topic_created"
    case forumTopicEdited = "forum_topic_edited"
    case forumTopicClosed = "forum_topic_closed"
    case forumTopicReopened = "forum_topic_reopened"
    case newChatTitle = "new_chat_title"
    case hasProtectedContent = "has_protected_content"
  }

  init(from decoder: Decoder) throws {
    let c: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
    messageId = try c.decode(Int.self, forKey: .messageId)
    date = (try? c.decode(Int.self, forKey: .date)) ?? 0
    chat = try c.decode(TGChat.self, forKey: .chat)
    from = try? c.decode(TGUser.self, forKey: .from)
    senderChat = try? c.decode(TGChat.self, forKey: .senderChat)
    messageThreadId = try? c.decode(Int.self, forKey: .messageThreadId)
    isTopicMessage = try? c.decode(Bool.self, forKey: .isTopicMessage)
    isAutomaticForward = try? c.decode(Bool.self, forKey: .isAutomaticForward)
    directMessagesTopic = try? c.decode(TGDirectMessagesTopic.self, forKey: .directMessagesTopic)
    forwardOrigin = try? c.decode(TGOrigin.self, forKey: .forwardOrigin)
    mediaGroupId = try? c.decode(String.self, forKey: .mediaGroupId)
    text = try? c.decode(String.self, forKey: .text)
    caption = try? c.decode(String.self, forKey: .caption)
    entities = try? c.decode([TGEntity].self, forKey: .entities)
    replyToMessage = try? c.decode(TGReplyMessage.self, forKey: .replyToMessage)
    photo = try? c.decode([TGPhotoSize].self, forKey: .photo)
    document = try? c.decode(TGDocument.self, forKey: .document)
    video = try? c.decode(TGVideo.self, forKey: .video)
    audio = try? c.decode(TGAudio.self, forKey: .audio)
    voice = try? c.decode(TGVoice.self, forKey: .voice)
    animation = try? c.decode(TGAnimation.self, forKey: .animation)
    sticker = try? c.decode(TGSticker.self, forKey: .sticker)
    forumTopicCreated = try? c.decode(TGForumTopicCreated.self, forKey: .forumTopicCreated)
    forumTopicEdited = try? c.decode(TGForumTopicEdited.self, forKey: .forumTopicEdited)
    forumTopicClosed = (try? c.decode([String: JSONValue].self, forKey: .forumTopicClosed)) != nil
    forumTopicReopened = (try? c.decode([String: JSONValue].self, forKey: .forumTopicReopened)) != nil
    newChatTitle = try? c.decode(String.self, forKey: .newChatTitle)
    hasProtectedContent = try? c.decode(Bool.self, forKey: .hasProtectedContent)
  }

  var contentText: String {
    text ?? caption ?? ""
  }

  var hasMedia: Bool {
    photo != nil || document != nil || video != nil || audio != nil
      || voice != nil || animation != nil || sticker != nil
  }
}

struct TGUpdate: Decodable, Sendable {
  let updateId: Int
  let message: TGMessage?
  let editedMessage: TGMessage?
  let channelPost: TGMessage?
  let editedChannelPost: TGMessage?
  let myChatMember: TGChatMemberUpdated?
  let chatMember: TGChatMemberUpdated?

  enum CodingKeys: String, CodingKey {
    case updateId = "update_id"
    case message
    case editedMessage = "edited_message"
    case channelPost = "channel_post"
    case editedChannelPost = "edited_channel_post"
    case myChatMember = "my_chat_member"
    case chatMember = "chat_member"
  }
}

struct TGError: Error, Sendable {
  let code: Int
  let descriptionText: String
  let retryAfter: Int?
  let migrateToChatId: Int64?

  var localizedDescription: String {
    "TG \(code): \(descriptionText)"
  }
}
