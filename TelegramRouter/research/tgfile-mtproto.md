# tgfile 调研与「iOS 原生 App 用个人 Telegram 账号发送」可行性评估

> 调研日期：2026-11（数据以调研时快照为准）
> 目标：判断能否在 iOS 原生 SwiftUI App 中用**个人 Telegram 账号（MTProto 用户账号）**作为发送/监听工具，替代 Bot API。
> 所有结论均附证据来源（仓库 / 官方文档 / TL Schema / 实测二进制）。

---

## 0. 结论先行（TL;DR）

| 问题 | 结论 |
|---|---|
| **能不能用个人账号发？** | **能。** 业界标准做法是 **TDLib**（官方 C++ 库）+ Swift 薄封装。有现成可直接 SPM 引入的预编译 xcframework（Swiftgram/TDLibFramework），无需自己编译。tgfile 本身就是这么做的（二进制中确认）。可行性 **高**，但需承担封号/会话失效风险。 |
| **不加入频道能不能监听？** | **公开频道（有 @username）：能**，且**不需要加入**——但必须用 **MTProto 用户账号**（或纯 HTTP 抓 `t.me/s/<name>` 网页），**Bot API 做不到**。<br>**私有频道（仅 invite hash / 无 username）：不能**——必须先用 `messages.importChatInvite` **真的加入**，否则 `channels.getMessages` / `getChannels` / `getFullChannel` 全部返回 `406 CHANNEL_PRIVATE` 或 `400 CHANNEL_INVALID`。 |
| **是否值得为本项目引入 TDLib？** | **值得，但不要自己编译。** 用预编译 xcframework：接入成本 ≈ 半天，产物体积 +60～90 MB（对内部/私有分发可接受）。自编译仅在需要裁剪体积或改 TDLib 源码时才做。 |
| **tgfile 能否作为依赖/参考代码？** | **不能。仓库只有 README，无源码，闭源，仅发布 IPA。** 只能作为「这个技术路线确实可行」的存在性证明。 |

---

## 1. 项目分析：zhosix/tgfile 到底是什么

### 1.1 仓库层面事实

| 项目 | 结果 |
|---|---|
| 仓库地址 | https://github.com/zhosix/tgfile |
| 默认分支 | `main` |
| 提交历史 | **仅 1 个 commit**：`18b8553 Expand sponsorship QR codes by default`（2026-10-04） |
| 文件列表（`git ls-tree -r HEAD`） | **只有 `README.md`** —— 没有任何代码 |
| GitHub 语言统计 | **无**（`languages` 为空） |
| Star / Fork | 8 star（调研时） |
| Release | `v1.0.1`、`v1.0.2`，附件为 **`TGFile-1.0.2.ipa`**（44.7 MB） |
| 许可证 | 无 |
| 性质 | **闭源商业 App 的「README-as-landing-page」仓库**，用 GitHub Releases 做 IPA 分发 |

> 结论：**这个仓库不是可复用的代码库**，无法 `git clone` 后集成。它是一个已经做出来的 iOS App 的发布页。

### 1.2 语言与技术栈（通过对 IPA 二进制逆向确认）

我下载并解包了 `TGFile-1.0.2.ipa`，检查 `Payload/TGFile.app/`：

* 主二进制 `TGFile`：**Mach-O 64-bit ARM64**（`0xcffaedfe`），36.7 MB → **原生 Swift/ObjC iOS App**（README 声明需 iOS 17+）
* 内嵌 Framework：
  * **`TDLibFramework.framework`** ← **决定性证据**
  * `VLCKit.framework`（媒体播放）
  * `Lottie.framework`（动画）
* `.bundle`：`SDWebImage`、`ZIPFoundation`、`PrismCore`（自研模块）
* 主二进制字符串中的构建路径：
  * `/Users/runner/work/**TDLibFramework**/TDLibFramework/td/td/telegram/MessageQueryManager.cpp`
  * `/Users/runner/work/TDLibFramework/TDLibFramework/td/td/mtproto/{AuthData,ConnectionManager,DhHandshake,Handshake,KDF,Ping,...}.cpp`
  * `/Users/runner/work/TDLibFramework/TDLibFramework/td/example/ios/Python-Apple-support/install/iOS/**iphoneos.arm64/openssl-3.1.5**/lib/...`
* `ThirdPartyNotices.txt` 明确列出：
  * **`TDLib · Boost Software License 1.0`**，源码固定提交 `tdlib/td@0efabf93`
  * **`TDLibFramework · MIT`**，来自 `github.com/**Swiftgram/TDLibFramework**`（作者 Sergey Akentev @Kylmakalle）

> 三个关键判定：
> 1. **用 MTProto，不是 Bot API**（TDLib 内部就是 MTProto + 自己的 AuthData/DH 握手）。
> 2. **确实用 TDLib，且用的是 Swiftgram 的预编译 xcframework**（CI 路径 `/Users/runner/work/` = GitHub Actions 的 macOS runner；OpenSSL 3.1.5 由 `example/ios/build-openssl.sh` 产出）。
> 3. **README 里「多账户与机器人」= 同一个 TDLib 客户端同时支持 user 登录和 bot 登录**——说明它主打的「保存/转发受限内容」「文件转媒体」「自定义缩略图」这套能力全部建立在**个人账号**之上（Bot API 根本无法转发受保护内容，见 §3）。

### 1.3 对 tgfile 的综合评价

* ✅ **存在性证明**：一个 iOS 17+ 的纯原生 App，用 TDLib + Swiftgram 预编译 xcframework 就能实现完整的多账号 Telegram 客户端。我们复刻这条路线**没有技术障碍**。
* ❌ **不可复用**：无源码、无 license、无 API、无 SDK。**不要试图 fork 或链接它**。
* ⚠️ 其商业模式是闭源 + 捐赠，我们只借鉴其**技术选型结论**，不复用任何资产。

---

## 2. 核心问题：iOS App 内用个人账号发消息的可行方案

### 2.1 三条技术路线

#### 路线 A：TDLib（官方 C++）+ Swift 封装 —— **首选**

TDLib（`tdlib/td`）是 Telegram 官方维护的跨平台客户端库，内部实现完整 MTProto（含 DH 密钥交换、auth key 持久化、连接池、多 DC 迁移、Updates 差分同步/PTS、重试与重连、文件上传下载）。

* **两种集成形态**
  1. **`libtdjson`（C JSON 接口）**：最稳，语言无关，用 `td_create_client_id` / `td_send` / `td_receive` / `td_execute`，回调线程里吐 JSON 字符串。Swift 侧就是 `JSONSerialization` 打包解包。**推荐新手用这个。**
  2. **`TDLibKit`（Swiftgram/TDLibKit）**：Swift 原生强类型封装（169 star，2 天前还有提交，维护活跃），`Swift Concurrency` 接口，内部仍跑 tdjson。**长期维护性更好。**
* **接口范式**：`@type` 字段的 JSON 对象；认证走 `authorizationState*` 状态机（见 §2.2）。
* **数据落盘**：TDLib 自带本地数据库（SQLite），`database_directory` + `files_directory` 指到 `Application Support` 即可。

#### 路线 B：纯 Swift 自己实现 MTProto —— **不推荐（工程陷阱）**

* `telegram-mtproto` 的**成熟 Swift 端实现并不存在**。GitHub 上搜到的多为半成品/已归档（`AppTelegram/telegram-mtproto`、`mxhold/MtProto`、`Kitlib/MTProtoKit` 均 404）。
* **MTProtoKit**（ObjC）是 Telegram-iOS 早期的自研实现，已被官方**废弃**——Telegram-iOS 现在也走 TDLib。它只做传输层（握手、加密、connection），**不含** schema、不含 updates 差分、不含文件传输、不含 DC 迁移，写完等于自己重做一个 TDLib。
* **Telegram-iOS（TelegramMessenger/Telegram-iOS，9.4k star，仍活跃）** 是 MPL-2.0 的完整 Swift 客户端，但它是**巨型工程**（数百个 Bazel 模块、自研 `TelegramCore`/`Postbox`/`SyncCore`，构建体系是 Buck/Bazel 而非 SPM/Xcode），**不可能抽取成库塞进一个 SwiftUI App**。
* **维护成本对比**：MTProto 层每次 Telegram 服务端 schema 升级（`layer` 每几周 +1）、每次 new DC / 新 transport 出现，自己实现都要跟。TDLib 由 Telegram 官方跟。
* **纯 Swift 唯一合理用途**：只做**只读、极简**场景（例如仅 `t.me/s/` 网页抓取，见 §4.3），那连 MTProto 都不需要。

#### 路线 C：本地中继（App 外跑一个 TDLib 守护进程）

* 在 Mac/树莓派/VPS 上跑 `tdjson` 或 Python `telethon`/`pyrogram`，App 通过你自己的 HTTPS/WebSocket 网关调用。
* 优点：App 体积 0 增长、不暴露 `api_id/api_hash` 到客户端、session 不落在手机上（被查水表风险低）、可多设备共用。
* 缺点：需要一台常开的机器 + 公网入口（网络成本、稳定性、暴露面）。对「iOS 单机自用」这个前提是**过度设计**，但对多用户/生产环境是**最优解**。

### 2.2 手机号登录 / 2FA / session 存储 / 并发 / 重连

TDLib 的认证是**显式状态机**（`updateAuthorizationState`），按顺序驱动：

```
authorizationStateWaitTdlibParameters
  → tdlibParametersSet{database_directory, files_directory, api_id, api_hash, system_language_code, device_model, system_version, use_message_database, use_secret_chats, enable_storage_optimizer}
  → authorizationStateWaitEncryptionKey (可传空 key 表示不加密本地库)
  → authorizationStateWaitPhoneNumber        ← 手机号（或 waitOtherDeviceConfirmation 扫码）
  → authorizationStateWaitCode                ← 短信/App 内验证码 → checkAuthenticationCode
  → authorizationStateWaitPassword            ← 2FA 两步密码 → checkAuthenticationPassword
  → authorizationStateReady                   ← 登录完成
```

要点与坑：

| 主题 | 结论 / 建议 |
|---|---|
| **phone number** | 必须带国际区号，`+8613800138000` 格式。用户若开了「不允许他人在通讯录外找到我」，仍可用手机号登录（登录不受此限制）。 |
| **验证码** | 可能不下发短信而是**发到已登录的 Telegram 客户端**（`updateAuthorizationState` 里 `codeInfo.next_type` 会告诉你）。UI 必须提示「去看你手机上的 Telegram」。 |
| **2FA 密码** | `authorizationStateWaitPassword` 里的 `password_hint` 用于提示；`has_recovery_email_address` 判断能否走找回。**不要缓存明文密码**，用 iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`)。 |
| **session 存储** | **TDLib 自己管**：`database_directory` 下 `td.binlog`/SQLite 存 auth key + 消息缓存。App 只需保证该目录在 `Application Support`（**不要**放 `Documents`，会被 iCloud 备份泄露 + 占空间；`Caches` 会被系统清理导致掉线重登）。如果自己实现 MTProto，就必须存 `auth_key (256B)` + `server_salt` + `dc_id`——务必 Keychain + `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`。 |
| **多账号** | TDLib 支持**多 client**：每个账号一个 `client_id` + 一个独立 `database_directory`。会话切换即切换 client，互不干扰。 |
| **并发** | `td_receive` 是**阻塞**调用，必须在**独立线程**跑 runloop（不要放主线程）；`td_send` 线程安全可多线程调。TDLib 内部是 actor 模型，天然串行化，**不要**自己加锁包它。 |
| **重连** | TDLib 自动处理（`updateConnectionState` → `connectionStateReady/WaitingForNetwork/Connecting/Updating`）。UI 只需订阅状态；断网后不必手动重登。**App 被后台挂起**（iOS 给 ~30s 后冻结）时 TDLib 会暂停同步，回到前台自动追赶 —— 想「实时」必须靠 `BGAppRefreshTask`/推送（TDLib 支持 `addProxy`/`registerDevice` 的 push token 体系，但 iOS 上没有 Telegram 官方推送网关给你用，所以**只能前台实时 + 后台靠 `BGAppRefreshTask` 尽力而为**）。这是自建 TDLib 客户端相对官方客户端的最大短板。 |
| **api_id / api_hash** | 必须去 https://my.telegram.org 申请（个人项目免费，但一个号只能申请有限数量）。**无法规避**，也不能用别人的（会被封）。详见 §5。 |
| **FLOOD_WAIT** | 所有 `messages.*` 方法都有速率限制，收到 `420 FLOOD_WAIT_X` 必须**精确等 X 秒**再重试，否则升级为 `FLOOD_PREMIUM_WAIT`（数小时）。发送循环必须做全局节流（建议 ≥3s/条 + 随机抖动 + 队列）。 |

### 2.3 TDLib 交叉编译到 iOS arm64：可行性与体积

| 项目 | 实测/官方数据 |
|---|---|
| 官方支持 | ✅ `td/example/ios/` 是官方维护的 iOS 构建示例，产出 `libtdjson.xcframework`（device arm64 + simulator arm64/x86_64） |
| 依赖 | **OpenSSL 3.x**（脚本用 beeware/Python-Apple-support 编；`libcrypto.a` + `libssl.a`）、zlib（系统 `libz.tbd`）、libc++（系统 `libc++.tbd`）、`gperf`/`cmake`/`coreutils`（host 工具）。**无需 Boost**（TDLib 用自带 `tdutils`）。 |
| 构建次数 | `build.sh` 默认对 `macOS iOS watchOS tvOS visionOS` ×（simulator 0/1）= **约 16 次完整编译**，这是耗时主因。 |
| 单平台产物 | `libtdjson.dylib`（device arm64，strip 后约 **12～20 MB**）；**全平台 xcframework = 330 MB**（Swiftgram 实际发布包 `TDLibFramework.zip` **357.8 MB**） |
| App 内实际增量 | 只带 iOS(device+sim) 两片，App Store 切片后 **+60～90 MB**；去掉 sim 片可再省 ~40% |
| **现成预编译** | ✅ **`Swiftgram/TDLibFramework`**：SPM binaryTarget，`TDLib 1.8.69`，iOS 12+/macOS 10.15+/watchOS/tvOS/visionOS，MIT，维护活跃。**接入 = 加一行 SPM 依赖**（首次下载 ~300MB）。⚠️ SwiftPM 会把 binaryTarget 缓存进 `~/Library/Caches/org.swift.swiftpm`，**只要不把 .zip 提交进 git 就不会撑仓库**。 |
| **GitHub Actions 能否编出** | ✅ **能**。Swiftgram 自己的 `ci.yml` 就在 `macos-15` + `Xcode_16.4.app` 上跑完整矩阵，且成功。用 `macos-26`（Xcode 26）也应当能编，但需注意 iOS SDK 版本兼容（见 §3.3 风险）。 |

**结论：编译完全可行（官方 + 第三方 CI 双重证明），但「自己编」的唯一正当理由是裁剪体积或打补丁。**

---

## 3. 方案对比表

### 3.1 发送/监听 技术方案对比

| 维度 | **Bot API** | **TDLib（用户账号）** | **纯 Swift MTProto 自研** | **本地中继（VPS 跑 TDLib）** | **HTTP 抓 `t.me/s/`** |
|---|---|---|---|---|---|
| 身份 | Bot | **真人账号** | 真人账号 | 真人账号 | 匿名（无账号） |
| 实现成本 | ★☆☆☆☆ 极低（HTTP POST） | ★★★☆☆ 中（xcframework + 状态机） | ★★★★★ 极高 | ★★★★☆ 高（要服务器+网关） | ★☆☆☆☆ 极低 |
| App 体积 | ~0 | **+60~90 MB** | +2~5 MB | ~0 | ~0 |
| 需 api_id/hash | ❌ 仅 bot token | ✅ 必须 | ✅ 必须 | ✅（放服务器，最安全） | ❌ 不需要 |
| 封号风险 | 低（Bot 也会被封） | **中～高**（见 §5） | 中～高 | 中～高 | **无** |
| 发到任意会话 | ❌ 只能发到「和 bot 有过交互」的 chat | ✅ 任意 peer | ✅ | ✅ | ❌ 只读 |
| 转发来源限制 | ❌ **受保护内容不可转发** | ✅ 无限制 | ✅ | ✅ | — |
| 读频道历史 | ❌ 极受限（见 §4.1） | ✅ 公频免加入 | ✅ | ✅ | ⚠️ 公频最近 ~20 条 |
| 关键词搜索 | ❌ 无 | ✅ 全库/单 chat 搜索 | ✅（要自己实现） | ✅ | ❌ |
| 后台实时 | ✅ webhook（需公网） | ⚠️ 前台实时，后台受限 | 同左 | ✅ 24/7 | 轮询 |
| 推荐度 | 仅纯通知场景 | **✅ 首选** | ❌ | 多用户/生产环境 | ✅ 只读兜底 |

### 3.2 用户账号 vs Bot API 能力差异（逐条核实）

| 能力 | Bot API | 用户账号（MTProto） | 证据 |
|---|---|---|---|
| 转发受保护内容（`noforwards` 频道） | **禁止** | 允许（`channels.getMessages` 拿到 message 后自行重发/下载） | Bot API `forwardMessage`：「Service messages and messages with **protected content** can't be forwarded」 |
| 发送到任意 chat | 只能发到「用户先 `/start` 过 bot」或 bot 是成员的 chat | **任意** peer（受对方隐私设置/封禁限制） | Bot API 设计约束 |
| 读公开频道历史 | `getChat` 只能拿元信息（`ChatFullInfo`），**无消息历史接口** | ✅ `contacts.resolveUsername` → `InputChannel` → `channels.getMessages`/`messages.getHistory`，**免加入** | §4.2 |
| 读私有频道 | **不可能**（除非 bot 被拉进频道/当管理员，但频道不能加 bot 为普通成员——频道只有订阅者和管理员，bot 必须是管理员） | ✅ 加入后即可（`messages.importChatInvite`） | §4.3 |
| 获取频道成员列表 | 仅 `getChatMemberCount`；`getChatMember` 仅对**本 bot**保证可用 | ✅ `channels.getParticipants`（受管理员隐私设置限制） | Bot API `getChatMember`：「only guaranteed to work for other users if the bot is an **administrator**」 |
| 搜索 | ❌ | ✅ `messages.search`（全局 + 单 chat + filter） | TL Schema `messages.search#29ee847a` |
| 媒体/文件上传 | 50MB～2GB（视方式） | 2GB（普通）/4GB（Premium） | 官方限制表 |
| 头像/简介/在线状态 | 有限 | 完整 | — |
| 账号可持续性 | bot token 长期有效 | **可能被强制下线/封禁** | §5 |

### 3.3 TDLib 落地方式对比

| 方式 | 时间成本 | 可维护性 | 适用 |
|---|---|---|---|
| **A. SPM 引 `Swiftgram/TDLibFramework` + `tdjson` JSON 接口** | **半天** | ★★★★★（升级 version tag 即可） | **本项目首选** |
| **B. SPM 引 `Swiftgram/TDLibFramework` + `Swiftgram/TDLibKit`** | **1～2 天** | ★★★★★（强类型，但绑 TDLibKit 的更新节奏） | 想要 Swift 原生 API 时 |
| C. 自己 fork `TDLibFramework` 改 CI 只编 iOS | 1 天 + 每次 TDLib 升级重跑 | ★★★☆☆ | 要裁剪体积（省 sim 片/去 visionOS） |
| D. 从 `tdlib/td` 官方脚本自编 | **4～8 小时首次**，且要在 macOS 机器/CI 上 | ★★☆☆☆ | 要打 TDLib 源码补丁 |
| E. 纯 Swift 自研 MTProto | **数月** | ★☆☆☆☆ | 不要做 |

---

## 4. 特别回答：「不加入频道但监听指定频道」

### 4.1 Bot API 能否做到？—— **不能（对私有频道），公开频道只能拿元信息**

确切依据：

1. **`getChat` 只返回 `ChatFullInfo`**（标题、描述、成员数、置顶消息等元信息），**Bot API 根本没有「拉取频道消息历史」的方法**。唯一的读取通道是 `getUpdates`/webhook —— 而那只在 **bot 是该频道成员/管理员** 时才会推送 `channel_post`。
2. **频道（broadcast channel）不能有普通成员之外的「观察者」**，bot 要收更新**必须是频道管理员**（Telegram 频道只有「订阅者」和「管理员」两种角色，bot 加进去必须以管理员身份，且 `channel_post` 更新需要 bot 在频道中）。
3. **公开频道（`@username`）也不是「能读消息」**：`getChat` 拿到元信息 ≠ 拿到帖子列表。想读内容只有两条路：
   * 让 bot 成为频道**管理员**（否则 webhook 不推）；
   * 抓 `t.me/s/<username>` 公开网页（不是 Bot API）。
4. **私有频道（仅 invite link，无 username）**：Bot API **完全无解**。没有任何方法接受 invite hash 并让 bot 以「读者」身份取内容。bot 也无法通过 invite link 自动入群/入频道（`acceptChatJoinRequest` 只能审批别人）。

> **明确答案：Bot API 做不到「不加入频道而监听」。** 能做到的最多是：**公开频道**的元信息（`getChat`），或**让 bot 成为频道管理员**（此时已不是「不加入」），或**网页抓 `t.me/s/`**（受限于公开频道 + 最近约 20 条 + 无私有频道）。

### 4.2 MTProto 用户账号能否做到？—— **公开频道能（免加入），私有频道不能（必须真的加入）**

这是本项目最关键的技术结论，逐条给出官方错误码证据。

#### ✅ 情况一：**公开频道，有 `@username`** —— **不需要加入，能读**

最少权限 / 最少步骤（4 步，全部只读）：

```
1. contacts.resolveUsername#725afbbc  username:"durov"
   → contacts.resolvedPeer { peer: PeerChannel{channel_id}, chats: [channel{ id, access_hash, username, ... }] }
     ★ 这一步就拿到了 access_hash
2. channels.getMessages#ad8c9a23
     channel: inputChannel{ channel_id, access_hash }   id: [InputMessageID{...}]
   → messages.ChannelMessages { messages: [...] }
```

* **`access_hash` 从哪来**：`contacts.resolveUsername`（或 `channels.getChannels` 对已知 id）返回的 `channel#7ad15240` 构造器里带 `access_hash:flags.13?long`。**这就是「必须先用 `resolveUsername` 换 access_hash」的原因**——所有 `InputChannel` 都是 `inputChannel#f35aec28 channel_id:long access_hash:long`，没有 hash 无法构造。
* **能拿多少**：`messages.getHistory` 分页拉全量历史（公开频道 + 免加入**是可以的**，只要 `channels.getMessages` 不报 `CHANNEL_PRIVATE`）；`messages.search` 关键词搜索。
* **媒介下载**：拿到 `message.media` 的 `file` 后走 TDLib 的 `downloadFile`（TDLib 会自己挑 DC 直连）。

#### ❌ 情况二：**私有频道（invite hash，无 username）** —— **必须真的加入，无偷看途径**

官方错误码（`core.telegram.org/method/*`）：

| 方法 | 未加入时的错误 | 说明 |
|---|---|---|
| `channels.getMessages` | **`406 CHANNEL_PRIVATE`** — *"You haven't joined this channel/supergroup."* | 未加入无法读消息 |
| `channels.getChannels` | **`400 CHANNEL_INVALID`** | 未加入拿不到 channel 信息 |
| `channels.getFullChannel` | **`406 CHANNEL_PRIVATE`** | 同上 |
| `messages.checkChatInvite` | 只返回 `chatInvite`（标题、简介、成员数、部分成员头像）**或** `chatInvitePeek`（`chat:Chat expires:int`，**仅限开启预览的群/频道，且过期即失效**）| **不含消息内容** |

**结论**：私有频道**唯一**路径是：

```
messages.checkChatInvite#3eadb1bb  hash:<invite_hash>   → 确认有效（可选）
messages.importChatInvite#de91436e hash:<invite_hash>   → 真的成为成员
   （若频道开了 join request → 返回 INVITE_REQUEST_SENT，需管理员批准）
之后才能 channels.getMessages / getFullChannel / 接收 updateChannelTooLong 等实时更新
```

**所需最少权限**：一个**未被封禁、未被频道 ban** 的 Telegram 用户账号 + **有效 invite link**（若开了审批，还需要管理员批准）。没有「只读观察者」角色。

#### ⚠️ 情况三：**不加入、且只有 `@username` 之外什么都没有的「半私有」频道**

若频道开了「**公开预览**」，`t.me/s/<username>` 网页仍有内容，但：
* MTProto 侧：`resolveUsername` 能拿 `channel`（含 `access_hash`），但 `channels.getMessages` 大概率 `CHANNEL_PRIVATE`；
* 网页侧：`t.me/s/<name>` 返回 200（我实测 `t.me/s/telegram` 返回 127 KB HTML，含 `tgme_widget_message_text` 节点），可解析最近约 20 条，**但不能拿全量、不能搜索、不能拿文件**。

#### 📌 推荐实现（针对用户诉求）

对「监听指定频道」做**分级策略**：

```
if 频道有 @username:
    resolveUsername → access_hash → channels.getMessages/getHistory（免加入，只读）
    # 若报 CHANNEL_PRIVATE → 降级到 t.me/s/ 抓取
else if 有 invite link:
    必须 importChatInvite 真加入（明确告知用户：会出现在成员列表里）
    # 加入后可用 updateChannelTooLong + getChannelDifference 做准实时
else:
    无解
```

> **一句话结论**：**「不加入就能监听」只在「公开频道（有 @username）」且「用 MTProto 用户账号」时成立。私有频道必须真加入；Bot API 两者都做不到。**

---

## 5. 风险清单

| # | 风险 | 等级 | 说明 | 缓解 |
|---|---|---|---|---|
| R1 | **账号被封禁 / 被要求验证** | 🔴 高 | 自建客户端 + 自动化发送 = Telegram 反滥用模型的重点对象。触发点：短时间大量 `messages.sendMessage`、向大量陌生 peer 群发、新号刚注册就发、无正常「人类使用」痕迹 | 单号限速（≥3s/条、日上限 50～200 条）、复用已有老号、加随机抖动、避免群发陌生人、**永远保留官方 App 同时在线** |
| R2 | **`FLOOD_WAIT` / `FLOOD_PREMIUM_WAIT`** | 🟠 中 | 429/420 错误，严重时冻结数小时～数天 | 严格串行队列 + 指数退避 + 尊重 `retry_after` |
| R3 | **需要自备 `api_id`/`api_hash`** | 🟠 中 | 必须 https://my.telegram.org 申请，**无法用别人的**（官方按 api_id 归因，滥用会连带封 api_id + 账号）。个人可申请多个但有限 | 申请自己的；**绝不硬编码进客户端二进制**（见 R4） |
| R4 | **`api_hash` 泄露** | 🟠 中 | 若打包进 App，任何人 `strings` 就能抠出，然后拿你的 api_id 去干坏事 → **你的 api_id 被封，你的 App 所有用户一起完蛋** | 最小化：若单机自用可接受打包；若分发，必须走**服务端签发**或让用户填自己的；至少做字符串混淆 + 不放 git |
| R5 | **会话失效** | 🟡 中 | 用户改了密码、在「设备」里踢掉设备、Telegram 检测到异常、`AUTH_KEY_UNREGISTERED` / `SESSION_REVOKED` / `USER_DEACTIVATED_BAN` | 状态机监听 `authorizationStateLoggingOut`/`Closed`，引导重新登录；本地不清 DB |
| R6 | **iOS 后台限制** | 🟠 中 | App 挂起后 TDLib 停止同步，「实时监听」在后台不成立 | 明确产品预期：**前台实时**；后台用 `BGAppRefreshTask`（不保证频率）或让用户在 Mac 上跑中继 |
| R7 | **本地 session 泄露** | 🟠 中 | `td.binlog` 若无加密，拿到设备备份即等于拿到账号 | `database_directory` 放 `Application Support` + 排除 iCloud 备份（`URLResourceValues.isExcludedFromBackup`）；开 `use_message_database=false` 降风险；或在 `authorizationStateWaitEncryptionKey` 传真实 key（**但 key 又要存 Keychain，收益有限**） |
| R8 | **App Store 审核** | 🔴 高 | 自带 Telegram 客户端 + 用他人品牌/协议，极可能被 4.1/5.2.5 拒；且 API_ID 滥用条款风险 | **不走 App Store**：TestFlight 内测 / Ad Hoc / 企业内部分发 / 自签 |
| R9 | **Telegram ToS** | 🟠 中 | 自动化账号操作在 ToS 灰区；抓取 `t.me/s/` 虽公开但批量抓可能被 IP 限流 | 低频、加缓存、遵守 robots 语义 |
| R10 | **体积/构建** | 🟡 低 | +60~90 MB；SPM 首次拉 358 MB | 可接受；CI 用 cache |
| R11 | **TDLib 版本漂移** | 🟡 低 | Telegram 服务端 schema 每月升级；TDLib 旧版本会在某天报 `Update the app` | 用 Swiftgram 定期 tag（其发布很勤），CI 定期重建 |
| R12 | **依赖预编译二进制 = 供应链** | 🟡 低 | 相信 Swiftgram 的 xcframework | 用自己的 CI 从 `tdlib/td` 官方提交重建一次做校验（§6 步骤），之后可信任 |

---

## 6. TDLib for iOS 在 GitHub Actions 上的落地步骤

### 6.1 方案 α：**不编译**（推荐，30 分钟）

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/Swiftgram/TDLibFramework", from: "1.8.69")
]
// 或同时要强类型 Swift API：
// .package(url: "https://github.com/Swiftgram/TDLibKit", from: "1.x")
```

```xml
<!-- Info.plist: 必须在后台保活/网络时声明 -->
<!-- 无需特殊权限；但若要后台刷新需 BGTaskSchedulerPermittedIdentifiers -->
```

最小调用骨架（tdjson）：

```swift
import TDLibFramework

let clientId = td_create_client_id()
td_send(clientId, #"{"@type":"getAuthorizationState"}"#)

// 独立线程收事件（关键：不要放主线程）
Thread.detachNewThread {
    while true {
        if let p = td_receive(1.0), let s = String(cString: p) {
            handle(json: s)          // 分派到 MainActor 更新 UI
        }
    }
}

// 登录参数
send(["@type": "setTdlibParameters",
      "database_directory": appSupport.appendingPathComponent("td/\(accountId)").path,
      "files_directory": appSupport.appendingPathComponent("files/\(accountId)").path,
      "use_message_database": true,
      "use_secret_chats": false,
      "api_id": API_ID, "api_hash": API_HASH,
      "system_language_code": "zh-hans",
      "device_model": "iPhone", "system_version": "iOS",
      "application_version": "1.0"])
```

**体积**：`TDLibFramework.zip` 357.8 MB（全平台）→ 实际 App 只链 iOS 两片，**+60～90 MB**。

### 6.2 方案 β：**自己在 GitHub Actions 编译 xcframework**（需要时才做）

参考 `Swiftgram/TDLibFramework` 的三段式流水线（已在 `macos-15` + `Xcode_16.4` 上验证可用；`macos-26` 需把 `DEVELOPER_DIR` 指向 `/Applications/Xcode_26*.app/Contents/Developer`）：

```yaml
name: build-tdlib-ios
on: workflow_dispatch
env:
  DEVELOPER_DIR: /Applications/Xcode_26.0.app/Contents/Developer
  TD_COMMIT: <tdlib/td 的固定 commit>

jobs:
  openssl:
    runs-on: macos-26            # arm64 runner
    steps:
      - uses: actions/checkout@v4
        with: { submodules: recursive }
      - run: brew install gperf coreutils cmake
      - name: Cache OpenSSL
        uses: actions/cache@v4
        with: { path: td/example/ios/third_party/openssl/iOS, key: ossl-ios-${{ env.TD_COMMIT }} }
      - run: cd td/example/ios && ./build-openssl.sh iOS
        # 产出 third_party/openssl/iOS/{lib/libcrypto.a,lib/libssl.a,include/}（OpenSSL 3.1.5，arm64 iphoneos + sim）

  tdlib:
    needs: openssl
    runs-on: macos-26
    steps:
      - uses: actions/checkout@v4
        with: { submodules: recursive }
      - run: brew install gperf coreutils ccache cmake
      - uses: actions/cache@v4          # ← 强烈必加，否则每次全量 5~8h
        with: { path: ~/Library/Caches/ccache, key: cc-${{ env.TD_COMMIT }} }
      - uses: actions/download-artifact@v4   # 或从前一个 job 的 cache 恢复 openssl
      - name: Pregenerate TL sources（非 macOS 平台必须先做这一步）
        run: |
          cd td && mkdir -p native-build && cd native-build
          cmake -DTD_GENERATE_SOURCE_FILES=ON .. && cmake --build .
      - name: Build only iOS (device + simulator)
        run: |
          cd td/example/ios
          sed -i '' 's/^platforms=.*/platforms="iOS"/' build.sh   # 只编 iOS，省掉 16 次里的 12 次
          ./build.sh
      - uses: actions/upload-artifact@v4
        with: { name: libtdjson.xcframework, path: td/example/ios/tdjson/libtdjson.xcframework }
```

**耗时估计**（arm64 macOS runner，`make -j3`，ccache 冷启动）：

| 阶段 | 冷 | 有 ccache 热 |
|---|---|---|
| `brew install` gperf/cmake/coreutils | ~3 min | ~1 min |
| **build-openssl.sh（iOS）** | **20～45 min** | cache 命中 → 0 |
| `TD_GENERATE_SOURCE_FILES` 预生成 | 15～30 min | 0 |
| **TDLib iOS（device arm64 + sim arm64）** | **2.5～5 h** | **20～40 min** |
| `xcodebuild -create-xcframework` + 打包 | ~5 min | ~5 min |
| **合计（只 iOS）** | **≈3～6 小时** | **≈30～60 分钟** |
| 官方 `build.sh` 全平台（16 次编译） | **≈10～14 小时**（会超 GH 单 job 6h 上限，**必拆 job + cache**） | ≈1.5～2 h |

> ⚠️ GitHub Actions 免费额度：public repo 无限，private repo **2000 min/月**。一次冷编译 3～6 h = 180～360 min，**private repo 编两次就快用完**。这也是「直接用 Swiftgram 预编译」的主要理由。

**必踩的坑**：
1. `build.sh` 用 `grealpath`（来自 `coreutils`）——**必须** `brew install coreutils`，否则 `command not found`。
2. `Python-Apple-support` 目录**不能含空格**（官方 README 明确警告）——GH runner 的 workspace 路径安全。
3. 非 macOS 平台必须先 `-DTD_GENERATE_SOURCE_FILES=ON`，否则 `td_api.cpp` 缺失。
4. `xcode-select` 若指向 CLT 而非 Xcode，tvOS/visionOS 会报 `SDK "appletvsimulator" cannot be located`；显式设 `DEVELOPER_DIR` 即可。
5. `macos-26` 的 Xcode 26 可能把 `IPHONEOS_DEPLOYMENT_TARGET` 最低值提高，需同步 TDLib 的 `CMake/iOS.cmake`；**若只是自用，强烈建议先用方案 α 跳过这一切**。

### 6.3 方案 γ：**带脱敏的最小验证脚本**（验证账号能发 + 公开频道能读）

```python
# 用 tdjson C 库验证「个人账号能发」「公开频道免加入能读」
# 注意：api_id/api_hash/phone 从环境变量读取，脚本里绝不硬编码
import ctypes, json, os, time
td = ctypes.CDLL("libtdjson.dylib")
td.td_create_client_id.restype = ctypes.c_int
td.td_send.argtypes = [ctypes.c_int, ctypes.c_char_p]
td.td_receive.restype = ctypes.c_char_p
td.td_receive.argtypes = [ctypes.c_double]
CID = td.td_create_client_id()
def send(o): td.td_send(CID, json.dumps(o).encode())
def recv(t=1.0):
    s = td.td_receive(t)
    return json.loads(s.decode()) if s else None

while True:
    ev = recv()
    if not ev: continue
    t = ev.get("@type"); st = ev.get("authorization_state", {}).get("@type")
    if t == "updateAuthorizationState":
        if st == "authorizationStateWaitTdlibParameters":
            send({"@type":"setTdlibParameters","database_directory":"./td","files_directory":"./files",
                  "use_message_database":True,"use_secret_chats":False,
                  "api_id":int(os.environ["TG_API_ID"]),"api_hash":os.environ["TG_API_HASH"],
                  "system_language_code":"zh-hans","device_model":"dev","system_version":"1","application_version":"1"})
        elif st == "authorizationStateWaitPhoneNumber":
            send({"@type":"setAuthenticationPhoneNumber","phone_number":os.environ["TG_PHONE"]})
        elif st == "authorizationStateWaitCode":
            send({"@type":"checkAuthenticationCode","code":input("SMS code: ")})
        elif st == "authorizationStateWaitPassword":
            import getpass; send({"@type":"checkAuthenticationPassword",
                                  "password":getpass.getpass("2FA: ")})
        elif st == "authorizationStateReady":
            # ① 公开频道：免加入读（resolveUsername 拿 access_hash）
            send({"@type":"searchPublicChat","username":"telegram"})
            # → 得到 chat.id 后 getChatHistory
            break

# 更直接：TDLib 高层 API 本身就等价于 resolveUsername + getMessages
send({"@type":"searchPublicChat","username":"telegram"})
send({"@type":"getChatHistory","chat_id":<上一步返回的 id>,"from_message_id":0,"offset":0,"limit":20})
send({"@type":"sendMessage","chat_id":<目标>,"input_message_content":{"@type":"inputMessageText","text":{"@type":"formattedText","text":"hello"}}})
```

> 用 TDLib 的好处：**`searchPublicChat` 内部就是 `contacts.resolveUsername`，`getChatHistory` 内部就是 `messages.getHistory`**，你不需要手写 `access_hash` 逻辑——这正是「用 TDLib 而不是自研 MTProto」的最大收益。

---

## 7. 明确建议

### 7.1 决策

| 场景 | 建议 |
|---|---|
| **你的诉求（iOS App 用个人账号发 + 监听指定频道）** | ✅ **做**，走 **TDLib + Swiftgram 预编译 xcframework（方案 α）**。技术上完全可行，tgfile 已验证这条路。**不要**自研 MTProto。 |
| **是否要自己编 TDLib？** | ❌ **不要**（除非要裁剪体积或改 TDLib 源码）。358 MB 一次下载 vs 3～6 小时 CI 编译 + private repo 额度，前者完胜。 |
| **渠道** | ❌ **不走 App Store**（R8）。TestFlight / Ad Hoc / 自签 / 企业内部分发。 |
| **架构折中（强烈建议）** | **双通道**：<br>① **Bot API 做「发通知/发消息」的主通道**（稳定、不受封号影响、零体积）；<br>② **TDLib 用户账号做「读受限频道 / 转发受限内容 / 搜索」的旁路**（只读为主，写操作低频）。<br>理由：让「发送」这个高频动作留在 Bot 上（即使炸也只炸 bot），把「读取」这个 Bot 做不到的部分交给用户账号（低频、低风控暴露面）。这比「全靠用户账号」安全一个数量级。 |
| **若连 TDLib 都不想引入** | 三层降级：<br>1. **Bot API + 让 bot 当频道管理员**（公开频道能收 `channel_post`，但私有频道仍需手动拉人）；<br>2. **HTTP 抓 `t.me/s/<username>`**（零依赖、只读、仅公开频道、最近 ~20 条；实测可用）；<br>3. **用户在 Mac/VPS 自跑 TDLib 中继**，App 只当瘦客户端（工作量最大但最安全、可 24/7）。 |

### 7.2 推荐落地顺序

1. **Day 1**：SPM 引入 `Swiftgram/TDLibFramework`，跑通 `tdjson` 心跳（`getOption "version"`）。
2. **Day 1**：跑通手机号 → 验证码 → 2FA → `authorizationStateReady`（方案 γ 脚本）。
3. **Day 2**：`searchPublicChat` + `getChatHistory` 验证「公开频道免加入可读」；对私有频道验证 `importChatInvite`。
4. **Day 3**：发送队列 + 全局限速 + `FLOOD_WAIT` 退避 + Keychain 存 2FA 密码。
5. **Day 4**：多账号（多 client_id + 多 database_directory）+ 会话失效重登流程。
6. 之后：CI 只做增量 TDLib 版本校验（可选）。

### 7.3 一句话总结

> **能用个人账号发（TDLib，需自备 api_id/hash，风险是封号 + 会话失效，务必非 App Store 分发）。「不加入频道监听」只在公开频道（有 @username）且用 MTProto 用户账号时成立；私有频道必须真的 join；Bot API 对两者都无能为力（最多让 bot 当频道管理员，那就已经算加入了）。**

---

## 附录：证据索引

| 结论 | 证据 |
|---|---|
| tgfile 无源码 | `git ls-tree -r HEAD` 仅 `README.md`；`git log` 仅 1 commit `18b8553` |
| tgfile 用 TDLib | IPA 内 `Frameworks/TDLibFramework.framework`；`ThirdPartyNotices.txt` 列 `TDLib · Boost Software License 1.0` + `TDLibFramework · MIT`（Swiftgram, @Kylmakalle）；主二进制含 `td/td/mtproto/*.cpp` 路径 |
| tgfile 用预编译 + GH Actions | 二进制路径 `/Users/runner/work/TDLibFramework/...`；OpenSSL 3.1.5 `iphoneos.arm64` |
| TDLib iOS 官方支持 | `tdlib/td@master:example/ios/README.md`（`./build-openssl.sh` + `./build.sh`，约 16 次编译，产出 `libtdjson.xcframework`） |
| 预编译可用 | `Swiftgram/TDLibFramework` release `1.8.69-ad2c1516`，`TDLibFramework.zip` = **357.8 MB**；`ci.yml` 在 `macos-15`/`Xcode_16.4` 跑全矩阵成功 |
| `InputChannel` 必须带 access_hash | `telegram_api.tl`: `inputChannel#f35aec28 channel_id:long access_hash:long`；`channel#7ad15240 ... access_hash:flags.13?long` |
| 未加入私有频道读不到 | `core.telegram.org/method/channels.getMessages` → `406 CHANNEL_PRIVATE: You haven't joined this channel/supergroup`；`channels.getChannels` → `400 CHANNEL_INVALID`；`channels.getFullChannel` → `406 CHANNEL_PRIVATE` |
| 私有频道唯一入口 | `messages.importChatInvite#de91436e`（`invites.md`）；`messages.checkChatInvite` 只返回元信息 / `chatInvitePeek`（`expires`） |
| 公开频道免加入可读 | `contacts.resolveUsername#725afbbc` → `contacts.resolvedPeer`（含 `chats` 即带 access_hash 的 `channel`）→ `channels.getMessages`/`messages.getHistory` |
| Bot API 无法转发受保护内容 | `core.telegram.org/bots/api` → `forwardMessage`: "Service messages and messages with **protected content** can't be forwarded" |
| Bot API 无频道历史接口 | `bots/api` 索引中**无** `getChatHistory` 类方法；`getChat` 仅返回 `ChatFullInfo` |
| Bot API 成员信息受限 | `getChatMember`: "only guaranteed to work for other users if the bot is an administrator in the chat" |
| `t.me/s/` 网页可用 | 实测 `GET https://t.me/s/telegram` → `200`，127,697 bytes，含 `tgme_widget_message_text` 节点 |
| 纯 Swift MTProto 不可取 | `TelegramMessenger/Telegram-iOS`（9.4k★，Swift）为 Bazel 巨型工程不可抽库；`AppTelegram/telegram-mtproto`、`mxhold/MtProto`、`Kitlib/MTProtoKit` 均 404；MTProtoKit 已被官方弃用（Telegram-iOS 现用 TDLib） |
