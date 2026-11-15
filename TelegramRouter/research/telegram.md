# Telegram Bot API 精准路由规范（Swift/SwiftUI 转发机器人实现手册）

> 核对基准：**core.telegram.org/bots/api — Bot API 10.4（2026-11-09 更新页）**，并对照官方实现 `tdlib/telegram-bot-api/telegram-bot-api/Client.cpp`（master）验证行为细节。
> 标注约定：`[官方]` = 文档明文；`[源码]` = 由官方 Bot API server 实现推断（文档未明说）；`[经验]` = 社区普遍观测，未经官方文档保证。
> 时间基准：本文撰写时的官方版本为 10.4。**Community / Direct Messages / 私聊话题都是 2026 年内才加入的特性，Swift SDK 的类型需按 10.4 定义**（很多老客户端库完全缺这些字段）。

---

## 0. 结论速查（TL;DR）

| 目标 | chat_id | 线程参数 | 备注 |
|---|---|---|---|
| 频道 (channel) | `-100xxxxxxxxxx` 或 `@username` | 不支持 `message_thread_id` | 需 bot 为管理员 + `can_post_messages` |
| 普通群 (group) | 负数 id（超组已迁移后为 `-100…`） | 不用 | 旧式 group 会 `migrate_to_chat_id` |
| 超级群 (supergroup, 非 forum) | `-100xxxxxxxxxx` | 不用 | |
| Forum 超级群的话题 | `-100xxxxxxxxxx` | `message_thread_id = topic_id` | **General 话题不能传 1** |
| 频道 Direct Messages 线程 | DM 聊天的 chat_id（≠ 频道 id） | `direct_messages_topic_id`（不是 message_thread_id） | 10.x 新特性 |
| 频道绑定的讨论组 | 讨论组 `-100xxxxxxxxxx` | 可选 topic | 收到的是 `is_automatic_forward` 消息 |
| 用户私聊 / 私聊话题 | `userId` | 私聊话题用 `message_thread_id` | 需 @BotFather 打开私聊话题 |

- **避免 "Forwarded from"**：用 `copyMessage`（或 `copyMessages` / `sendXxx` 重发 file_id），**不要用 `forwardMessage`**。
- `copyMessage` 返回 `MessageId`（只有 `message_id`），不返回完整 Message → 无法直接拿到 `message_thread_id` 等字段，需要自行推算或再 `getChat`。
- Bot API **没有** `getForumTopics` 之类的方法；topic 只能"被动发现 + 主动创建"。
- 群内 bot 默认 **Privacy Mode**，只能看到命令/回复；**成为管理员则无视隐私模式收到全部消息**，也才会收到全部服务消息。`/setprivacy` 改动需**移除并重新添加 bot** 才生效。

---

## 1. 发送：精确投递到各类目标

### 1.1 通用请求约定
- 端点：`https://api.telegram.org/bot<token>/<method>`，`GET`/`POST`，四种参数形式：query string、`application/x-www-form-urlencoded`、`application/json`、`multipart/form-data`（上传文件只能用后者）。全部 UTF-8，方法名大小写不敏感。`[官方]`
- 响应统一信封：
```json
{ "ok": true,  "result": { } }
{ "ok": false, "error_code": 400, "description": "Bad Request: message thread not found",
  "parameters": { "retry_after": 12 } }
```
`ResponseParameters.retry_after`（秒，flood control）、`ResponseParameters.migrate_to_chat_id`（群升级为超群后的新 id）。`[官方]`
- Swift 建议：所有参数用 `Encodable` struct + 自定义 `CodingKeys`，`Optional` 字段为 `nil` 时**必须编码时省略**（`JSONEncoder` 默认会省略 `nil`，但 `if case .some` 包装的自定义 Encodable 注意别输出 `null`，否则服务端会报 `Bad Request: can't parse ... field`）。

### 1.2 `chat_id` 的取值规则
| 类型 | 合法值 | id 形态 |
|---|---|---|
| 私聊 | `Integer` 用户 id | 正数 |
| 群 / 超级群 / 频道 | `Integer` 或 `"@username"` | 超级群/频道 `-100` 前缀（13 位）；旧式群为负的短 id |
| 频道 DM 聊天 | `Integer`（DM 聊天自身的 id） | 超群形态 `-100…`，但 **`is_direct_messages: true`** |
`[官方]` "Integer or String — Unique identifier for the target chat or username of the target bot, supergroup, or channel in the format @username"。注意官方措辞里 `@username` 只对 **bot / supergroup / channel** 合法；私聊不能用 username（要用 userId）。

> `[经验]` `-100…` 的数值 id 与 `@username` 都能用，但**只有 id 是稳定的**：username 可被改，且频道被举报/限流时 username 形式更易失败。生产上**一律持久化数值 id**，`@username` 仅用于首次解析（`getChat`）。

### 1.3 各方法的关键字段

#### `sendMessage`
| 字段 | 类型 | 说明 |
|---|---|---|
| `chat_id` | Integer \| String | 除"回调 query 的 ephemeral 回复"外必填 |
| `message_thread_id` | Integer | **forum 超级群 / 开启话题模式的 bot 私聊**，值为 topic_id |
| `direct_messages_topic_id` | Integer | 发往 **DM 聊天**的某话题时**必填** |
| `text` | String | 1–4096 字符（实体解析后） |
| `parse_mode` | String | `MarkdownV2` / `HTML` / `Markdown`(legacy) |
| `entities` | Array\<MessageEntity\> | 与 `parse_mode` 二选一（同传以 entities 为准更安全） |
| `link_preview_options` | LinkPreviewOptions | 替代旧 `disable_web_page_preview` / `link_preview_*` |
| `disable_notification` | Boolean | 静默发送 |
| `protect_content` | Boolean | 禁止转发/保存 |
| `reply_parameters` | ReplyParameters | 替代旧 `reply_to_message_id` + `allow_sending_without_reply` |
| `reply_markup` | Inline/ReplyKeyboard/Remove/ForceReply | |
| `business_connection_id` | String | 以 business 账号身份发送 |
| `message_effect_id` | String | 仅私聊 |
| `allow_paid_broadcast` | Boolean | 付费突破广播限额（0.1 Stars/条） |

#### `copyMessage`（**去 "Forwarded from" 的关键**）
| 字段 | 类型 | 说明 |
|---|---|---|
| `chat_id` | Integer \| String | **必填** |
| `message_thread_id` | Integer | 目标话题 |
| `direct_messages_topic_id` | Integer | 目标 DM 话题 |
| `from_chat_id` | Integer \| String | **必填**，源会话 |
| `message_id` | Integer | **必填**，源消息 id |
| `caption` / `parse_mode` / `caption_entities` | | 覆盖原 caption（0–1024） |
| `remove_caption` | Boolean | 不带 caption 复制 |
| `show_caption_above_media` | Boolean | 仅在新 caption 时生效 |
| `disable_notification` / `protect_content` / `allow_paid_broadcast` / `message_effect_id` | | 同 sendMessage |
| `video_start_timestamp` | Integer | 视频起播秒 |

`[官方]` 返回 **`MessageId`**（`{"message_id": 123}`），不是 Message。
**不能 copy 的**：service messages、paid media、giveaway、giveaway winners、invoice、widget messages；quiz poll 只有在 bot 知道 `correct_option_ids` 时可 copy。**`[官方]` copy 出来的消息没有指向原消息的链接，"Forwarded from" 头完全消失**——但 **`protect_content`/`has_protected_content` 的源消息仍可通过 copy 转发吗？** `[官方]` 文档未把 protected content 列在"不能 copy"清单里（`forwardMessage` 明确列了），`[源码]` 中 copy 走的是 `forwardMessages(copy=true)`，对 `has_protected_content` 的聊天会被服务端拒绝。**结论：源聊天开启"保护内容"时 copy 会失败（400），必须改用 `sendXxx` + 重新上传/复用 file_id。**

> **替代方案（保证成功 + 可控 caption）**：拿源消息的 `photo[-1].file_id` / `document.file_id` / `video.file_id`，用 `sendPhoto` / `sendDocument` / `sendVideo` / `sendMediaGroup` **重新发送**。file_id 在**同一 bot** 的多个目标间通用（TTL 约 24h 以上，长期有效但可能失效，需能重新下载上传兜底）。`[官方]` file_id 与 bot 绑定，换 bot 必须重传。

#### `sendPhoto` / `sendDocument` / `sendMediaGroup`
- `sendPhoto`：`photo`（`InputFile` \| `file_id` \| HTTP URL）；限制 **≤10 MB**、宽高和 ≤10000、宽高比 ≤20；`caption` 0–1024；`has_spoiler`；`parse_mode`/`caption_entities`。
- `sendDocument`：`document`；**≤50 MB**（云 Bot API 上限，可被官方调整）；`disable_content_type_detection`；`thumbnail`（JPEG <200 kB，宽高 ≤320，必须新上传，可用 `attach://<name>`）。
- `sendMediaGroup`：`media` = Array of `InputMediaAudio|Document|LivePhoto|Photo|Video`，**必须 2–10 项**；**返回 `Array<Message>`**；**没有顶层 `parse_mode`/`caption`**——caption 与 `parse_mode` 写在**每个 `InputMediaPhoto` 项内**；支持 `message_thread_id` / `direct_messages_topic_id` / `disable_notification` / `protect_content` / `reply_parameters`；**没有 `reply_markup`**（相册不能带按钮），需要按钮就另发一条。
- 相册在**接收侧**表现为多条 Message，共享同一 `media_group_id`——需要去抖聚合（见 §5.4）。

#### 统一字段速查表
| 方法 | chat_id | message_thread_id | direct_messages_topic_id | parse_mode | protect_content | disable_notification | caption | 返回 |
|---|---|---|---|---|---|---|---|---|
| sendMessage | ✔(可省) | ✔ | ✔ | ✔(text) | ✔ | ✔ | ✘ | Message |
| copyMessage | ✔ | ✔ | ✔ | ✔(caption) | ✔ | ✔ | ✔ | **MessageId** |
| forwardMessage | ✔ | ✔ | ✔ | ✘ | ✔ | ✔ | ✘ | Message |
| sendPhoto | ✔(可省) | ✔ | ✔ | ✔(caption) | ✔ | ✔ | ✔ | Message |
| sendDocument | ✔(可省) | ✔ | ✔ | ✔(caption) | ✔ | ✔ | ✔ | Message |
| sendMediaGroup | ✔ | ✔ | ✔ | ✔(每项 caption) | ✔ | ✔ | ✔(每项) | **[Message]** |
| editMessageText | ✔ | ✘ | ✘ | ✔ | ✘ | ✘ | ✘ | Message \| True |

### 1.4 `message_thread_id` 精确语义（**最容易错的地方**）

```
message_thread_id : Integer
  官方原文（发送侧）："Unique identifier for the target message thread (topic) of a forum;
                     for forum supergroups and private chats of bots with forum topic mode enabled only"
  官方原文（Message 侧）："Unique identifier of a message thread or forum topic to which the message
                     belongs; for supergroups and private chats only"
```
因此 Swift 侧建模：
```swift
enum MessageTarget {
    case chat(Int64)                                    // 普通群/频道/私聊
    case forumTopic(chat: Int64, threadId: Int)         // forum 超群话题（含私聊话题）
    case directMessagesTopic(chat: Int64, topicId: Int64) // 频道 DM 线程
}
```

- **Forum 超群**：`is_forum == true`（`Chat`/`ChatFullInfo` 字段）。`message_thread_id` = `ForumTopic.message_thread_id` = 该话题的 `topic_id`。**取值是正整数**。
- **General 话题**：`[源码]` `GENERAL_FORUM_TOPIC_ID = 1`，且 `check_message_topic()` 对 forum 超群 + `message_thread_id == 1` **直接 `fail_query(400, "Bad Request: message thread not found")`**。
  → **发到 General 话题必须完全省略 `message_thread_id`**（`nil`，不是 0、不是 1）。Swift 里 `Int?` 为 `nil` 且不编码该键。
  → 反过来，**General 话题里收到的消息 `message_thread_id` 字段会被省略**（`[源码]` 只有当 `get_forum_topic_id(topic_id) != 0` 才输出该字段，General 的 forum topic id 映射为 0）。**判定 General 要用 `is_topic_message == true && message_thread_id == nil`**，不能靠 `== 1`。
- **非 forum 的普通群/频道**：`message_thread_id` 对它们**无意义**；`[源码]` 在 `can_be_forum == false` 时静默忽略（当作 0），不会报错——**所以 bug 会静默产生"消息跑到主群而不是话题"**，发送后应校验返回 Message 的 `message_thread_id`。
- **私聊话题（Bot 10.x）**：bot 在 @BotFather 里打开私聊话题模式后，`Chat.type == "private"` 也能传 `message_thread_id`；`createForumTopic` 也能对私聊调用，生成的 link 形如 `https://t.me/<bot_username>/<message_thread_id>`（仅该用户可打开）。`[官方]`

### 1.5 Channel 的 **Direct Messages** 线程（10.x 新特性，**与 forum topic 完全不同**）

| 维度 | Forum 超级群话题 | 频道 Direct Messages 线程 |
|---|---|---|
| 容器 | `Chat.type == "supergroup"`, `is_forum == true` | 一个**独立的 DM 聊天**：`Chat.type == "supergroup"`, **`is_direct_messages == true`**；`ChatFullInfo.parent_chat` 指向原频道 |
| 发送参数 | `message_thread_id` | **`direct_messages_topic_id`**（"required if the message is sent to a direct messages chat"） |
| 接收侧 | `Message.message_thread_id` | `Message.direct_messages_topic` → `DirectMessagesTopic { topic_id, user }` |
| id 位宽 | `Int32`（topic id 小而稳定，1 = General） | **`Int64`**（可能 > 32 bit） |
| 语义 | 群内公共话题 | **一个用户 ↔ 频道员工的一条私密会话**（topic_id 对应用户） |
| 额外能力 | create/edit/close/delete topic | `approveSuggestedPost` / `declineSuggestedPost`，`SuggestedPostInfo/Parameters`，`can_manage_direct_messages` 权限 |
| 方法 | `message_thread_id` 在所有 send* 上有效 | `direct_messages_topic_id` 在 sendMessage/copyMessage/forwardMessage/sendPhoto/sendMediaGroup/… 上有效，**`editMessageText` 不接受** |

`[源码]` 关键词：`check_message_topic()` 中若 `supergroup_info->is_direct_messages` 则**优先**走 `messageTopicDirectMessages(direct_messages_topic_id)`；`get_forum_topic_id(messageTopicDirectMessages)` **返回 0**（证明 `message_thread_id` 在 DM 聊天里无意义）。
**Swift 建模铁律**：`direct_messages_topic_id` 用 `Int64`，`message_thread_id` 用 `Int32`/`Int`；两者互斥，不要塞进同一个 "threadId" 字段。

### 1.6 频道绑定的讨论组（linked discussion group）

- 频道 `ChatFullInfo.linked_chat_id` = 讨论组 id；讨论组 `ChatFullInfo.linked_chat_id` = 频道 id。`[官方]` 双向可查。
- 频道发帖后，讨论组里会出现一条 **`is_automatic_forward == true`** 的镜像消息；其 `sender_chat` 是频道。`[官方]`(`Message.is_automatic_forward`, `sender_chat` 描述里明确写 "a linked channel for messages automatically forwarded to the channel's discussion group")
- 想"在原帖下回复"：把 `copyMessage/sendMessage` 的 `chat_id` = 讨论组 id，`reply_parameters.message_id` = 那条自动转发消息的 `message_id`（**是讨论组的 id，不是频道的 message_id**）。
- 讨论组与频道若 id 相同语义要区分：`chat_id` 用哪个就发到哪，**没有自动同步**。
- `[经验]` 讨论组常常也是 forum：此时还要叠加 `message_thread_id`。

### 1.7 发送权限硬性要求
- **频道**：bot 必须是频道**管理员**且拥有 `can_post_messages`。`[官方]`（`ChatMemberAdministrator.can_post_messages`: "for channels only"）
- **超级群/群**：默认可发；若 `permissions` 限制或 `slow_mode_delay`，需豁免（管理员）。
- **Forum 话题操作**：`can_manage_topics`（建/改名/关/开）；`deleteForumTopic` 需 `can_delete_messages`；`unpinAllForumTopicMessages` 需 `can_pin_messages`。
- **DM 频道**：`can_post_messages` 或 `can_manage_direct_messages`。`[官方]`（features 页）
- 发送前最好 `getChatMember(chat_id, bot.user.id)` 校验，链性检查 `status == "administrator" && (can_post_messages ?? true) && !is_anonymous`（匿名管理员发的消息 `from` 为空）。

---

## 2. 发现 / 绑定目标 chat_id

### 2.1 `getUpdates` 中用户"转发一条消息给 bot"的结构（**核心绑定手段**）
Bot API 7.0 起 `forward_from` / `forward_from_chat` / `forward_from_message_id` 已被 **`forward_origin`（MessageOrigin）** 取代；旧字段**不再返回**。Swift 里必须解 `forward_origin`：

```json
{
  "update_id": 418291023,
  "message": {
    "message_id": 7712,
    "from": { "id": 123456789, "is_bot": false, "first_name": "Alice", "username": "alice" },
    "chat": { "id": 123456789, "first_name": "Alice", "type": "private" },
    "date": 1783000000,
    "forward_origin": {
      "type": "channel",
      "date": 1782990000,
      "chat": {
        "id": -1001234567890,
        "title": "My News",
        "username": "mynews",
        "type": "channel"
      },
      "message_id": 4021,
      "author_signature": "Editor"
    }
  }
}
```
四种 `MessageOrigin`（**`type` 字段是判别器**）：

| type | 关键字段 | 场景 |
|---|---|---|
| `user` | `sender_user` | 普通用户转发 |
| `hidden_user` | `sender_user_name` | 用户隐藏了转发来源（隐私设置）→ **拿不到 id，绑定失败** |
| `chat` | `sender_chat`, `author_signature?` | 从群/匿名管理员转发 |
| `channel` | `chat`, `message_id`, `author_signature?` | **从频道转发 → 这就是绑定频道的方法** |

Swift 解码要点：
```swift
struct MessageOriginChannel: Decodable {
    let type: String          // "channel"
    let date: Int
    let chat: Chat
    let messageId: Int
    let authorSignature: String?
    enum CodingKeys: String, CodingKey { case type, date, chat, authorSignature = "author_signature", messageId = "message_id" }
}
```
**注意**：`forward_origin == nil` 但 `is_automatic_forward == true` 时，是频道帖子的讨论组镜像（见 §1.6），可用 `sender_chat.id` 当频道 id。

> 实操建议给用户的话术："请把目标频道/群里**任意一条消息转发给本 bot**（不要用'复制链接'），或直接把本 bot 加进目标群/频道设为管理员"。

### 2.2 `getChat` / `getChatAdministrators` / `getChatMember`
```json
POST /bot<token>/getChat  { "chat_id": "@mynews" }   // 或 -1001234567890
```
返回 `ChatFullInfo`（**不是 `Chat`**，多很多字段）。Swift 应把 `ChatFullInfo` 定义成 `Chat` 的字段超集，或直接全部解到同一 struct。
关键字段：`id, type, title, username, is_forum, is_direct_messages, linked_chat_id, parent_chat, pinned_message, permissions, has_protected_content, slow_mode_delay, invite_link, community`。
- `getChatAdministrators`（10.x 新增 `return_bots`）→ 确认 bot 自己在列且 `can_post_messages/can_manage_topics` 满足。
- `getChatMember(chat_id, user_id)` → `ChatMemberAdministrator` / `ChatMemberMember` / `ChatMemberRestricted` …

### 2.3 `my_chat_member` / `chat_member`（自动绑定 + 权限变更侦听）
`ChatMemberUpdated`：`{ chat, from, date, old_chat_member, new_chat_member, invite_link?, via_join_request?, via_chat_folder_invite_link? }`

```json
{
  "update_id": 418291030,
  "my_chat_member": {
    "chat": { "id": -1001234567890, "title": "My News", "type": "channel" },
    "from": { "id": 123456789, "is_bot": false, "first_name": "Alice" },
    "date": 1783000500,
    "old_chat_member": { "status": "left", "user": { "id": 987654321, "is_bot": true, "first_name": "MyRouterBot" } },
    "new_chat_member": {
      "status": "administrator",
      "user": { "id": 987654321, "is_bot": true, "first_name": "MyRouterBot" },
      "can_be_edited": false, "is_anonymous": false, "can_manage_chat": true,
      "can_delete_messages": true, "can_manage_video_chats": false, "can_restrict_members": false,
      "can_promote_members": false, "can_change_info": false, "can_invite_users": true,
      "can_post_messages": true, "can_edit_messages": false, "can_pin_messages": false,
      "can_manage_topics": true, "can_manage_direct_messages": false,
      "can_manage_tags": false, "can_send_welcome_messages": false
    }
  }
}
```
- `my_chat_member`：**bot 自身**成员状态变化（含 `left`/`kicked` → 应把该目标标记为失效）。私聊里只在"被拉黑/解除拉黑"时收到。`[官方]`
- `chat_member`：其他成员变化，**必须 bot 是管理员且 `allowed_updates` 显式包含 `"chat_member"`**（默认订阅不含它！）。`[官方]`
- 两者都是**自动绑定**的理想入口：用户"添加 bot → 设为管理员"即可拿到 `chat.id`，无需转发消息。

### 2.4 `chat_join_request` 与群升级
- `chat_join_request`：需 `can_invite_users`。`[官方]`
- **旧式群 → 超级群迁移**：任何发送请求可能返回 `400` 且 `parameters.migrate_to_chat_id` 存在 → **自动改存新 id 并重试**。同时接收侧会出现 `Message.migrate_to_chat_id` / `migrate_from_chat_id` 服务消息。`[官方]` 这是老群必踩的坑，Swift 里应写一个 `migrateAndRetry` 拦截器。

### 2.5 绑定数据模型建议
```swift
struct RouteTarget: Codable, Identifiable {
    enum Kind: String, Codable { case channel, group, supergroup, forumTopic, directMessagesTopic, discussionGroup }
    let id: UUID
    var kind: Kind
    var chatId: Int64          // -100… / 用户 id / DM 聊天 id
    var threadId: Int32?       // forum topic_id；nil = General
    var dmTopicId: Int64?      // DM 线程
    var title: String          // 展示用快照
    var username: String?
    var botIsAdmin: Bool
    var canPost: Bool
    var boundAt: Date
    var verifiedAt: Date       // 上次 getChat 成功时间
}
```
规则：`chatId` 唯一键；`(chatId, threadId)` 与 `(chatId, dmTopicId)` 分别做二级唯一键。

---

## 3. **关键难点**：forum topic_id 的发现

### 3.1 事实：Bot API 没有枚举话题的接口
全量方法列表（Bot API 10.4）里**只有**：
`createForumTopic`、`editForumTopic`、`closeForumTopic`、`reopenForumTopic`、`deleteForumTopic`、`unpinAllForumTopicMessages`、
`editGeneralForumTopic`、`closeGeneralForumTopic`、`reopenGeneralForumTopic`、`hideGeneralForumTopic`、`unhideGeneralForumTopic`、`unpinAllGeneralForumTopicMessages`、`getForumTopicIconStickers`。
**没有 `getForumTopics` / `getForumTopic`（后者存在但只在 TDLib 里）**。`[官方]` 全量 API 页确认。

因此 topic_id 只有 4 条获取路径：

#### 路径 A：`createForumTopic` 的返回值（唯一"确定"路径）
```http
POST /bot<token>/createForumTopic
{ "chat_id": -1001234567890, "name": "Tech News", "icon_color": 7322096, "icon_custom_emoji_id": "5368324170671202286" }
```
```json
{ "ok": true, "result": {
    "message_thread_id": 47,
    "name": "Tech News",
    "icon_color": 7322096,
    "icon_custom_emoji_id": "5368324170671202286"
} }
```
- `message_thread_id` **就是**之后发送要用的 `message_thread_id`。`[官方]` `ForumTopic` 定义。
- `icon_color` 只能取：`7322096 (0x6FB9F0)`, `16766590 (0xFFD67E)`, `13338331 (0xCB86DB)`, `9367192 (0x8EEE98)`, `16749490 (0xFF93B2)`, `16478047 (0xFB6F5F)`。
- 权限：超群需管理员 + `can_manage_topics`。`[官方]`
- **适用范围**：超群 + bot 私聊。**普通群和频道不能建话题**。
- **建议的"受控路由"架构**：让 bot 自己用 `createForumTopic` 建话题并**立刻落库**（`name → topic_id` 映射），以后只往自己建的话题发。这样 topic_id 永不失联。局限：会污染群，且群里已有的**人工话题无法自动发现**。

#### 路径 B：服务消息 `forum_topic_created` / `_edited` / `_closed` / `_reopened`（被动发现）
`Message` 上的服务字段：
| `Message` 字段 | 对象 | 内容 |
|---|---|---|
| `forum_topic_created` | `ForumTopicCreated { name, icon_color, icon_custom_emoji_id?, is_name_implicit? }` | 新话题 |
| `forum_topic_edited` | `ForumTopicEdited { name?, icon_custom_emoji_id? }` | 只含**被改的**字段；`name` 缺失表示没改名 |
| `forum_topic_closed` | `ForumTopicClosed {}` | 空对象 |
| `forum_topic_reopened` | `ForumTopicReopened {}` | 空对象 |
| `general_forum_topic_hidden` | `GeneralForumTopicHidden {}` | General 被隐藏 |
| `general_forum_topic_unhidden` | `GeneralForumTopicUnhidden {}` | General 被显示 |

**关键：这些服务消息本身不带 topic id 字段，只有 `Message.message_thread_id`**：
```json
{
  "update_id": 418291100,
  "message": {
    "message_id": 9001,
    "from": { "id": 123456789, "is_bot": false, "first_name": "Alice" },
    "chat": { "id": -1001234567890, "title": "Dev Forum", "type": "supergroup", "is_forum": true },
    "date": 1783010000,
    "message_thread_id": 47,
    "is_topic_message": true,
    "forum_topic_created": { "name": "Tech News", "icon_color": 7322096 }
  }
}
```
→ **topic_id = `message.message_thread_id`，name = `message.forum_topic_created.name`**。这是唯一"不建话题也能拿到 id"的官方途径。
注意限制：
1. **只能捕获"创建/改名/开关/隐藏"事件**，历史话题、未变更过的话题**永远抓不到**。
2. 创建话题者必须是能被 bot 看到的事件——`[经验]`/`[源码]` 服务消息属于"所有服务消息"，privacy mode 下 **bot 也能收到服务消息**（`[官方]` features 页："All bots will also receive, regardless of privacy mode: All service messages."），因此**理论上非管理员的 bot 也能收到 `forum_topic_created`**。但是：`[经验]` 普通（非管理员）bot 是否能收到**别人**在群里创建的 topic 服务消息，实测不稳定，取决于群设置与 bot 是否能看到该话题；**生产上必须把 bot 设为管理员（管理员无视隐私模式、收全部消息）**，这也顺带解决了 `chat_member`、`message_reaction` 等要求 manage 权限的更新。
3. **General 的相关服务消息**（`general_forum_topic_hidden/unhidden`）`message_thread_id` 也会缺失（General 映射为 0）→ 需要特殊处理为"General 自身"。

#### 路径 C：用户手动提供（可靠、零猜测）
界面里让用户：
- 让用户**在目标话题里 @bot 发一条命令**（如 `/bind`）→ 收到 update 后取 `message_thread_id` + `is_topic_message` + `forum_topic_created` 不可得时，用 `message.message_thread_id` **就是**话题 id。**这是最可靠的路径**，因为群里任何话题内消息都带 `message_thread_id`。
- 或让用户从话题里 `复制链接`：`https://t.me/c/1234567890/47` 形式 → 段 1 = 频道内部 id（前加 `-100`），段 2 = **消息 id**（不是 topic id！）；话题链接形如 `https://t.me/c/<internal_id>/<topic_id>` **仅当**该消息是话题的首条消息时才等于 topic id。`[经验]` 解析要谨慎，优先用路径 B/C 的消息内 `message_thread_id`。

> **最可靠通用方案（推荐实现）**：bot 在群里作为管理员监听所有消息，任意一条带 `is_topic_message == true` 的消息的 `message_thread_id` 就是 topic id；配合 `createForumTopic` + `forum_topic_created` + 「用户在话题内发 /bind」三重来源，并做**名称缓存 + 定期校验**（用 `editForumTopic` 试探？不可取，会改名。改为：发送后校验返回 Message 的 `message_thread_id`）。

#### 路径 D：General 话题（无 id，特殊处理）
- 反向规则同 §1.4：发到 General **省略 `message_thread_id`**。
- 判定接收消息来自 General：`is_topic_message == true && message_thread_id == nil`。
- General 的专属管理方法（**不接受 `message_thread_id`**）：`editGeneralForumTopic(chat_id, name)`、`closeGeneralForumTopic`、`reopenGeneralForumTopic`、`hideGeneralForumTopic`、`unhideGeneralForumTopic`、`unpinAllGeneralForumTopicMessages`。`[官方]`
- `[源码]` `GENERAL_FORUM_TOPIC_ID = 1`，API 层显式拒绝 `message_thread_id == 1`（`"Bad Request: message thread not found"`）。
- **`reply_to_message` 在 General 的行为**：General 里回复仍是普通回复（`reply_to_message` 填充，`message_thread_id` 依然缺失）；即"回复不构成话题"。

### 3.2 `is_topic_message` 的精确含义
`[官方]` "True, if the message is sent to a topic in a forum supergroup **or a private chat with the bot**"。
→ **它不仅表示 forum**，还包含"bot 私聊话题"。判定必须组合条件：
```swift
func classify(_ m: Message, chat: Chat) -> ThreadKind {
    if let t = m.messageThreadId, chat.isForum == true { return .forumTopic(t) }
    if let t = m.messageThreadId, chat.type == "private" { return .privateChatTopic(t) }
    if m.isTopicMessage == true, m.messageThreadId == nil { return .general }   // forum General
    if let dm = m.directMessagesTopic { return .directMessages(dm.topicId) }
    return .none
}
```

### 3.3 隐私模式 / `/setprivacy` 影响矩阵
| 场景 | Privacy Mode **ON**（默认，普通成员） | Privacy Mode **OFF** | **管理员** |
|---|---|---|---|
| 私聊所有消息 | ✔ | ✔ | ✔ |
| 群内 `/cmd@thisbot` | ✔ | ✔ | ✔ |
| 群内普通消息 | ✘ | ✔ | ✔ |
| 回复 bot 的消息 | ✔ | ✔ | ✔ |
| 群里所有服务消息（含 `forum_topic_created`） | ✔ `[官方]` | ✔ | ✔ |
| `chat_member` 更新 | ✘（需管理员） | ✘（需管理员） | ✔（且须 allowed_updates 含它） |
| `message_reaction` | ✘ | ✘ | ✔（须显式订阅） |
| 频道里的消息 | ✔（"All messages from channels where they are a member"） | ✔ | ✔ |

- **改动隐私模式后必须把 bot 移出群并重新添加**才生效。`[官方]`原话："It can be disabled so that the bot receives all messages like an ordinary user (**the bot will need to be re-added to the group for this change to take effect**)."
- **成为管理员是正解**：`[官方]` "Privacy mode is enabled by default for all bots, **except bots that were added to a group as admins (bot admins always receive all messages)**."
- 结论：**要做 topic 发现和二级路由，bot 必须是目标群管理员**（推荐权限：`can_manage_topics` + `can_post_messages` +（可选）`can_delete_messages`）。

---

## 4. "社群 / Community" 在 Telegram 里的真实形态

官方 10.2 引入的 **Communities**（`Community { id, name }`，`ChatFullInfo.community`，服务消息 `community_chat_added` / `community_chat_joined` / `community_chat_removed`）是"**多个超群、频道、bot 围绕一个共同主题的合集**"，`[官方]` features 页："Communities feature connects several groups, channels and bots around a shared topic or audience." **注意：Bot API 目前只提供"成员关系与通知"，没有"枚举 community 下所有 chat"的方法。**

实际会遇到的 3 种结构：

| 形态 | 结构 | Bot API 可观测字段 | 路由层级 |
|---|---|---|---|
| **A. 频道 + 讨论组**（最传统） | channel ↔ supergroup 双向 `linked_chat_id` | `ChatFullInfo.linked_chat_id`, `Message.is_automatic_forward`, `sender_chat` | L1=channel / L2=discussion group |
| **B. Forum 超群多话题** | 一个 supergroup，`is_forum=true`，N 个 topic | `message_thread_id`, `is_topic_message`, `forum_topic_created` | L1=chat / L2=topic |
| **C. Community 合集** | 多个 chat + bot 归属同一 `Community.id` | `ChatFullInfo.community.id`, `community_chat_added/removed` 服务消息 | L1=community / L2=chat / L3=topic |
| **D. 频道 DM 线程**（新） | 频道 ↔ DM 聊天（`is_direct_messages`），`parent_chat` | `ChatFullInfo.parent_chat`, `is_direct_messages`, `Message.direct_messages_topic` | L1=channel / L2=用户线程 |

**二级/三级路由实现（Swift 数据建模）**
```swift
struct RouteKey: Hashable, Codable {
    var communityId: Int64?   // L0（可选，来自 ChatFullInfo.community.id）
    var chatId: Int64         // L1
    var threadKind: ThreadKind // L2
    var threadValue: Int64?    // forum topic_id / dm topic_id
}
enum ThreadKind: String, Codable { case none, general, forumTopic, directMessages, privateTopic }
```
路由表 `[RouteKey: [Rule]]`，规则优先级从具体到宽泛：
`(chat, forumTopic, t) > (chat, directMessages, t) > (chat, none) > (community, *) > (global default)`。
**Community 层无法枚举**，只能靠：① 用户逐个添加（`my_chat_member` 自动入表）；② `community_chat_added` 服务消息被动补充；③ 给用户一个"把同一 community 的其它 chat 也依次把 bot 加为管理员"的引导流程。

---

## 5. 接收侧

### 5.1 `getUpdates` 长轮询参数（官方原文要点）
| 参数 | 类型 | 规则 |
|---|---|---|
| `offset` | Integer | **必须 = 已收到的最高 `update_id` + 1**。传更高值即"确认"之前所有更新。**负值**：从队列尾部取 `-offset` 条，并**忘记**之前所有更新 |
| `limit` | Integer | 1–100，默认 100 |
| `timeout` | Integer | 长轮询秒数，默认 0（短轮询，仅测试用）。建议 25–50，**HTTP 客户端 read timeout 必须 > timeout** |
| `allowed_updates` | Array\<String\> | 只要这些类型。**空数组 = 除 `chat_member`/`message_reaction`/`message_reaction_count` 外全部**（默认）。不传则沿用上次设置。**对调用之前产生的更新无效** |

要点 `[官方]`：
1. 设置了 webhook 时 `getUpdates` **不可用**（先 `deleteWebhook`）。
2. "**In order to avoid getting duplicate updates, recalculate offset after each server response.**"
3. 更新最多保留 **24 小时**。
4. `update_id` 一般递增；**若至少一周无更新，下一个 id 会随机选择**而非顺序递增 → **不能假设严格 +1，也不能用 `<` 比较判断新旧**，要用 `Set<Int>` 去重 + "当前 offset" 状态机。

### 5.2 Swift 长轮询实现骨架
```swift
struct TGUpdate: Decodable {
    let updateId: Int
    let message: Message?
    let editedMessage: Message?
    let channelPost: Message?
    let editedChannelPost: Message?
    let myChatMember: ChatMemberUpdated?
    let chatMember: ChatMemberUpdated?
    let callbackQuery: CallbackQuery?
    enum CodingKeys: String, CodingKey {
        case updateId = "update_id", message, editedMessage = "edited_message",
             channelPost = "channel_post", editedChannelPost = "edited_channel_post",
             myChatMember = "my_chat_member", chatMember = "chat_member", callbackQuery = "callback_query"
    }
}

actor UpdatePoller {
    private var offset: Int?                 // 持久化：UserDefaults / Keychain / SwiftData
    private var seen = Set<Int>()            // 最近 N 个 update_id，防重复
    private let allowed = ["message","edited_message","channel_post","my_chat_member","chat_member","callback_query"]

    func run() async {
        var backoff = 1.0
        while !Task.isCancelled {
            do {
                let req = GetUpdates(offset: offset, limit: 100, timeout: 30, allowedUpdates: allowed)
                let updates: [TGUpdate] = try await api.call("getUpdates", req, readTimeout: 45)
                backoff = 1.0
                for u in updates.sorted(by: { $0.updateId < $1.updateId }) {
                    guard !seen.contains(u.updateId) else { continue }
                    seen.insert(u.updateId)
                    await handle(u)              // 幂等处理，先落库再确认
                    offset = u.updateId + 1      // 关键：每次响应后重算
                    persist(offset)
                }
                if updates.isEmpty { try? await Task.sleep(for: .milliseconds(300)) } // 空轮询小睡
            } catch let e as TGError where e.errorCode == 429 {
                try? await Task.sleep(for: .seconds(Double(e.retryAfter ?? 5)))   // 读 parameters.retry_after
            } catch is CancellationError { break }
            catch {
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, 60)     // 指数退避，封顶 60s
            }
        }
    }
}
```
**offset 持久化**：`offset` 是"已确认水位"，只要在 `handle(u)` **完全成功（含本地持久化）之后**才推进；崩溃重放靠 `seen`/业务幂等键（`update_id` 或以 `(chat_id, message_id)` 去重）。iOS 后台会被挂起，`getUpdates` 在 App 回前台时要用"负 offset"或"不带 offset"的**一次性同步**追上（`offset: -1` 只取最后一条不可靠；正确做法是**不带 offset 拉全部积压**，因为队列最多 24h/100 条一批）。

### 5.3 私聊 update 结构示例（字段名精确）

**文本**
```json
{ "update_id": 5, "message": {
  "message_id": 101, "from": {"id":123456789,"is_bot":false,"first_name":"Alice","username":"alice","language_code":"zh-hans"},
  "chat": {"id":123456789,"first_name":"Alice","type":"private"},
  "date": 1783000000, "text": "hello",
  "entities": [{"type":"bold","offset":0,"length":5}],
  "link_preview_options": {"is_disabled": true} } }
```
**图片（photo 是尺寸数组，用最后一项 = 最大）**
```json
{ "update_id": 6, "message": {
  "message_id": 102, "from": {"id":123456789,"is_bot":false,"first_name":"Alice"},
  "chat": {"id":123456789,"first_name":"Alice","type":"private"}, "date": 1783000010,
  "photo": [
    {"file_id":"AgACAgIAAxk...","file_unique_id":"AQAD...","width":90,"height":90,"file_size":1234},
    {"file_id":"AgACAgIAAxk...big","file_unique_id":"AQAD...big","width":1280,"height":720,"file_size":82110}],
  "caption": "看这个", "caption_entities": [] } }
```
**文档**
```json
{ "message": {
  "message_id": 103, "chat": {"id":123456789,"type":"private"}, "date":1783000020,
  "document": {"file_name":"report.pdf","mime_type":"application/pdf",
               "file_id":"BQACAgIAAxk...","file_unique_id":"AgAD...","file_size":54321,
               "thumbnail":{"file_id":"...","width":320,"height":320,"file_size":8000}} } }
```
**语音**
```json
{ "message": { "message_id":104, "chat":{"id":123456789,"type":"private"}, "date":1783000030,
  "voice": {"duration":7,"mime_type":"audio/ogg","file_id":"AwACAgIAAxk...","file_unique_id":"AgAD...","file_size":12000} } }
```
**相册（多条，共享 `media_group_id`）**
```json
{ "update_id": 7, "message": { "message_id":105, "media_group_id":"12345678901234567",
  "photo":[{"file_id":"...","width":1280,"height":720,"file_size":80000}], "caption":"第一张" } }
{ "update_id": 8, "message": { "message_id":106, "media_group_id":"12345678901234567",
  "photo":[{"file_id":"...","width":1280,"height":720,"file_size":81000}] } }
```
→ 聚合：以 `media_group_id` 为键，**等待 600–1000 ms 无新成员**再合并成一次 `sendMediaGroup`；注意 `caption` 只在其中一条上。

**字段名全集（Swift CodingKeys 对照）**：`message_id, message_thread_id, direct_messages_topic, from, sender_chat, date, chat, forward_origin, is_topic_message, is_automatic_forward, reply_to_message, external_reply, media_group_id, text, entities, caption, caption_entities, photo, document, video, audio, voice, video_note, animation, sticker, poll, location, contact, venue, dice, new_chat_members, left_chat_member, forum_topic_created, forum_topic_edited, forum_topic_closed, forum_topic_reopened, general_forum_topic_hidden, general_forum_topic_unhidden, migrate_to_chat_id, migrate_from_chat_id, pinned_message, has_protected_content, edit_date`。
`sendXxx` 侧的 snake_case → Swift camelCase，建议用 `.convertFromSnakeCase` **关闭**并手写 CodingKeys（因为存在 `message_thread_id` vs `messageThreadId` 之外的冲突项，且需要精确控制 Optional 缺失语义）。

### 5.4 Bot 在群里"只收到命令/回复"（隐私模式）
见 §3.3。要点补充：
- 群内命令应为 `/cmd@<bot_username>`（若群里有多个 bot，「General commands (e.g. /start) if the bot was the last bot to send a message」也可被收到）。
- 回复 bot 的消息（隐式或显式）一定收到。
- **服务消息永远收到**（不受隐私模式影响）→ topic 发现可依赖。
- 想收全部消息：① 设为管理员（推荐）；② `/setprivacy` → Disable → **移除并重新添加 bot**。

### 5.5 频率限制与 429
`[官方]` FAQ（Bots FAQ "Broadcasting to Users"）：
| 范围 | 限制 |
|---|---|
| 单个 chat（私聊） | **≤1 条/秒**，可容忍短突发，之后开始 429 |
| **群组** | **≤20 条/分钟** |
| 批量广播 | **≈30 条/秒**（免费）；付费广播可到 **1000 条/秒**（`allow_paid_broadcast`，0.1 Stars/条，需余额 ≥100,000 Stars 且月活 ≥100,000） |
| 其他 | 同一 chat 1 分钟内最多改群标题等管理操作 10 次（`[经验]`，官方未在本页列出）；`sendMediaGroup` 计为 1 次请求但产生多条消息 |

**429 处理**：
```json
{ "ok": false, "error_code": 429, "description": "Too Many Requests: retry after 12",
  "parameters": { "retry_after": 12 } }
```
→ **必须读 `parameters.retry_after`（秒）**并等待，**不要**用固定值。Swift 建议每个 chat 一个串行发送队列 + token bucket（私聊 1/s、群 20/min），全局并发 ≤ 20。
其他常见错误码：`400 Bad Request: message thread not found`（topic 被删 / General 传了 1）、`400 Bad Request: chat not found`（id 错/bot 不在）、`403 Forbidden: bot is not a member of the channel chat`、`403 Forbidden: bot was blocked by the user`（应把该用户标为不可投递）、`400 Bad Request: not enough rights to send ... to the chat`。

---

## 6. Bot API **做不到**的事 与替代方案

| 做不到 | 原因 | 替代方案 |
|---|---|---|
| **枚举 forum 的 topic 列表** | 无 `getForumTopics` 方法 | ① `createForumTopic` 自己建并落库；② 监听 `forum_topic_created/edited/closed/reopened` 服务消息取 `message.message_thread_id`；③ 用户在话题内 `/bind` 把 `message_thread_id` 上报；④ **TDLib/MTProto**（`messages.getForumTopics`、`getForumTopicsById`）需要 user 账号，不能用 bot token |
| 一次性拿到所有 community 成员的 chat | `Community` 只有 `id/name`，无枚举方法 | 逐个 `my_chat_member` 绑定；`community_chat_added` 服务消息被动补录 |
| 在频道发起"话题" | 频道没有 forum | 用 **讨论组**（`linked_chat_id`）承载"话题"；或在 DM 聊天用 `direct_messages_topic_id` |
| 接收频道里的全部消息 | bot 在频道只是"成员"时只收频道帖子（`channel_post`），且**只有当 bot 是管理员时才可靠收到** | 设管理员；或用 `linked_chat_id` 在讨论组收 `is_automatic_forward` 镜像 |
| 拿"某 topic 的最新消息" | 无历史读取接口 | 只能被动收 `message`；本地建索引 |
| 用 `forwardMessage` 去掉 "Forwarded from" | 设计如此 | `copyMessage`（单条）/ `copyMessages`（批量，返回 `MessageId[]`）/ `sendXxx` 用 file_id 重发 |
| 复制 service message / paid media / invoice / widget | `copyMessage` 明确不支持 | 自己渲染成文本再 `sendMessage` |
| 下载 >20 MB 文件 | 云 Bot API `getFile` 上限 20 MB | 自建 **Local Bot API Server**（`telegram-bot-api`，可无限制下载、上传到 2000 MB、支持 `file://` 路径）或用 `file_id` 直接转发不下载 |
| 上传 >50 MB | `sendDocument` 上限 50 MB | Local Bot API Server（2000 MB） |
| 收到群内全部消息而 bot 非管理员且想保持隐私模式 | 隐私模式设计 | `/setprivacy` Disable + **重新添加 bot** |
| 通过 bot 主动"加入"群/频道 | 无此方法 | 用户手动添加；用 `getChatMember` 检测 |
| **静默 / 无痕迹观测**话题变化 | — | 只能依赖 §3 路径；话题被**删除**时没有服务消息（`[经验]` 无 `forum_topic_deleted` 更新），只能在发送失败 `400 message thread not found` 时清理 |

**何时必须上 TDLib/MTProto**：需要 topic 列表、频道历史、群成员列表、阅读状态、完整 Community 树、>50 MB 上传、>20 MB 下载。TDLib 需要 **用户账号（api_id/api_hash + 登录）** 或 bot token（TDLib 支持 bot 登录，但 `getForumTopics` 对 bot 账号的可见性有限，`[经验]` bot 登录 TDLib 后可取 `getForumTopics`，但需 bot 是管理员）。
**混合架构建议**：Bot API 负责收发（Swift 直连 HTTPS 最简单，无需服务端）；TDLib 作为可选"发现服务"跑在同机/服务器，提供 topic 列表回填；或纯 Bot API + 用户手动绑定（本 iOS 项目的推荐路线）。

---

## 7. 实现检查清单（Swift/SwiftUI）

- [ ] `message_thread_id: Int?`、`direct_messages_topic_id: Int64?`、`direct_messages_topic.topic_id: Int64` **三者类型不混用**
- [ ] 发 General 话题：**省略字段**，不要传 1 / 0
- [ ] 判定 General：`isTopicMessage == true && messageThreadId == nil`
- [ ] 判定 forum：优先 `chat.isForum == true`（`Chat` 上就有），其次 `getChat`
- [ ] 判定 DM 聊天：`chat.isDirectMessages == true`，且 `directMessagesTopic != nil`
- [ ] `copyMessage` 解 `MessageId`（不是 `Message`）；需要 `message_id` 时必须单独定义返回类型
- [ ] `sendMediaGroup` 解 `[Message]`，caption/parse_mode 写在每个 media 项；相册按 `media_group_id` 去抖聚合
- [ ] 429：读 `parameters.retry_after`；每 chat 令牌桶（私聊 1/s、群 20/min）
- [ ] `migrate_to_chat_id` → 自动改存并重试
- [ ] `getUpdates`：`offset` 持久化、`Set<Int>` 去重、`timeout=30` 且 HTTP read timeout > 35、空响应小睡、指数退避封顶 60s
- [ ] `allowed_updates` 显式列出（含 `"my_chat_member"`；要 `chat_member` 必须显式加，且 bot 需管理员）
- [ ] bot 在目标群/频道为管理员（`can_post_messages` / `can_manage_topics`），发送前 `getChatMember` 校验
- [ ] 目标绑定：`forward_origin.type == "channel"` 取 `chat.id` + `message_id`；`hidden_user` 时提示用户失败
- [ ] 绑定表存 `-100…` 数值 id（username 仅首次解析用）
- [ ] `removeWebhook`（`deleteWebhook`）后再长轮询；确认 `getWebhookInfo.url` 为空
- [ ] 24 小时窗口：App 冷启动时要能追上积压（不带 offset 首拉一次）

---

## 8. 参考
- Bot API 全量参考（10.4）：https://core.telegram.org/bots/api
- Bot 特性（隐私模式 / 私聊话题 / Communities / 频道 DM）：https://core.telegram.org/bots/features
- Bots FAQ（频率限制、付费广播）：https://core.telegram.org/bots/faq
- 官方 Bot API server 源码（行为校验）：https://github.com/tdlib/telegram-bot-api — `telegram-bot-api/Client.cpp`（`check_message_topic`、`GENERAL_FORUM_TOPIC_ID = 1`、`get_forum_topic_id`）
- 讨论组/频道关联：https://core.telegram.org/api/discussion
- Forum 话题（MTProto 层，仅供 TDLib 方案参考）：https://core.telegram.org/api/forum
