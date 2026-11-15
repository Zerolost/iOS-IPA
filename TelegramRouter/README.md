# 喜鹊路由 · Telegram 精准转发机器人（iOS）

SwiftUI / iOS 26 Liquid Glass / 未签名 IPA。把发给 Bot 的内容按内容识别，精准投递到指定频道、群聊、社群内的多个聊天，以及话题群聊/频道里的对应话题。

## 能力

| 目标 | 实现字段 |
|---|---|
| 频道 / 普通群 / 超级群 | `chat_id`（数值 id，`-100…`） |
| Forum 话题群聊的某个话题 | `chat_id` + `message_thread_id` |
| General 话题 | `chat_id`，**完全省略**线程参数（传 1 会被 Bot API 拒绝） |
| 频道 Direct Messages 话题 | `chat_id` + `direct_messages_topic_id` |
| 社群内多个频道/群聊 | 每个 chat 独立绑定，AI/规则按内容选目标 |
| 避免 "Forwarded from" | 默认用 `copyMessage`，失败时回退 `sendXxx(file_id)` |
| 相册 | 按 `media_group_id` 去抖合并后 `sendMediaGroup` |

识别顺序：**本地规则 → 别名/关键词 → OpenAI 兼容 AI 分类 → 默认目标**。AI 可选，失败或低置信度不会乱投。

## 绑定方式

1. 把目标频道/群聊里**任意一条消息转发给 Bot** → 从 `forward_origin` 自动解析 `chat_id`。
2. 把 Bot 加进目标群/频道并设为管理员 → `my_chat_member` 自动入表（**推荐**，频道发帖必需 `can_post_messages`）。
3. 话题群：在对应话题里发 `/bind 名称` → 记录 `message_thread_id`；Bot 作为管理员时也会从 `forum_topic_created` 服务消息和任意话题内消息自动发现 topic id。
4. 社群：其中每个频道/群聊重复 1/2，界面里填「聊天标题 / 社群名」做二级归类。
5. 频道 DM 话题 / General 可在「目标」页手动选择类型与 thread id。

> Bot API 没有 `getForumTopics`，历史话题无法枚举；必须靠上述绑定/发现。`direct_messages_topic_id` 与 `message_thread_id` 是两套不同参数，代码中已分开建模。

## Bot 命令

`/start` `/help` `/bind 名称` `/targets` `/test 名称` `/status` `/ok`

`/ok` 用于「发送前确认」模式；`/test` 可直接验证某目标是否精准命中。

## 配置

- 「设置」页填 Bot Token、Owner ID、AI Base URL / Model / API Key。
- 凭据只写 Keychain（`kSecAttrAccessibleAfterFirstUnlock`），导出配置自动剔除密钥。
- `dryRun` 模拟投递、`requireConfirm` 人工确认、`lowPowerPolling` 低电量时把长轮询拉到 50s / 30 条每批。
- 配置文件与日志使用 `completeFileProtectionUntilFirstUserAuthentication`，锁屏后可读。

## 后台保活（诚实说明）

`UIBackgroundModes: audio` + 运行时生成的静音 WAV 循环播放，使锁屏后进程保持 active，从而维持 `getUpdates` 长轮询；另有 `BGAppRefreshTask` / `BGProcessingTask` 补刀与 `beginBackgroundTask` 覆盖切换瞬间。

**iOS 无法保证无限期后台运行。** 来电/Siri/其他 App 抢占音频、内存压力、重启后首次解锁前、用户上滑杀掉 App 都会中断。实现里 `offset` 持久化 + `update_id` 去重 + 幂等处理，就是为随时被杀后重放设计的。此静音音频方案仅适合侧载，App Store 审核会拒绝。

## 构建

`.github/workflows/build-ipa.yml` 在 `macos-26` runner（Xcode 26 / iOS 26 SDK）上：

```
xcodegen generate → xcodebuild -sdk iphoneos CODE_SIGNING_ALLOWED=NO → Payload/ → zip → upload-artifact
```

产物 `TelegramRouter-unsigned-ipa`（Actions → 本次 run → Artifacts），用于 TrollStore / SideStore / AltStore / Sideloadly 安装。不创建 Release。

本地（macOS + Xcode 26）：

```bash
brew install xcodegen && xcodegen generate
xcodebuild -project TelegramRouter.xcodeproj -scheme TelegramRouter \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO -derivedDataPath build/DerivedData build
```

## 目录

```
Sources/App/        App 入口、AppDelegate、BGTask 注册
Sources/Models/     Bot API 模型、配置与路由数据结构
Sources/Services/   TelegramAPI、路由引擎、AI 分类、保活、配置存储
Sources/Views/      iOS 26 Liquid Glass 界面
Resources/Info.plist
project.yml         XcodeGen
.github/workflows/build-ipa.yml
research/           Telegram Bot API / iOS 26 / 工作流技术查证文档
```
