# 喜鹊路由（TelegramRouter）

喜鹊路由在 iPhone 或 iPad 上运行 Telegram Bot，将收到的消息按规则或模型分类，投递到指定频道、群聊和话题。界面使用 SwiftUI，最低系统为 iOS 26。

## 开始使用

1. 在 BotFather 创建 Bot，在应用「设置」中填写 Bot Token 和 Owner ID。Owner ID 留空时不限制使用者。
2. 将 Bot 加入目标群或频道并授予所需权限。频道发帖需要 `can_post_messages`；需要读取群内普通消息时，在 BotFather 关闭隐私模式，再将 Bot 移出群并重新添加。
3. 绑定目标，设置规则、别名或关键词。模型分类可选，需要填写 OpenAI 兼容服务的 Base URL、Model 和 API Key。
4. 启动服务，先用 `/targets` 查看目标，再用 `/test 名称` 检查投递位置。也可先开启模拟模式，确认路由结果后再发送。

路由顺序为 **本地规则 → 目标别名/关键词 → 模型分类 → 默认目标**。本地规则按优先级匹配；模型结果须指向已有目标并达到置信度要求，失败或置信度不足时继续走后续逻辑。

## 目标与绑定

| 目标或消息类型 | 处理方式 |
|---|---|
| 频道、普通群、超级群 | 使用 `chat_id` |
| Forum 群内话题 | 使用 `chat_id` 与 `message_thread_id` |
| General 话题 | 只传 `chat_id`，省略线程参数，不传 `message_thread_id: 1` |
| 频道 Direct Messages 话题 | 使用 `chat_id` 与 `direct_messages_topic_id` |
| 同一社群内多个频道或群 | 每个 chat 分别绑定，再按内容选择目标 |
| 普通转发 | 默认 `copyMessage`，失败时尝试通过 `file_id` 重新发送 |
| 相册 | 按 `media_group_id` 合并后使用 `sendMediaGroup` |

可用以下方式建立目标：

- 将目标频道或群的消息转发给 Bot，由 `forward_origin` 解析聊天 ID；隐藏来源或受保护内容不一定能解析。
- 将 Bot 设为目标管理员，通过 `my_chat_member` 更新发现聊天。
- 在目标话题内发送 `/bind 名称`。Bot 也可从 `forum_topic_created` 和收到的话题消息中发现话题。
- 在「目标」页补充名称、社群归类、目标类型和对应的 topic ID。

Bot API 没有供此功能使用的 `getForumTopics` 接口，无法直接枚举所有历史话题。`/bindall` 绑定的是已发现的话题。`message_thread_id` 与 `direct_messages_topic_id` 是两套参数，选择目标类型时不要混用。

## 常用命令

| 命令 | 用途 |
|---|---|
| `/start`、`/help` | 查看帮助 |
| `/bind 名称` | 绑定当前聊天或话题 |
| `/bindall` | 绑定本群已知话题 |
| `/learn on`、`/learn off` | 开关群内话题自动收录 |
| `/topics 名1, 名2` | 创建或对齐话题并绑定，需要相应权限 |
| `/targets`、`/test 名称` | 查看目标、测试投递 |
| `/status` | 查看运行状态 |
| `/ok` | 确认最近一条待发送消息 |
| `/chat` | 进入已启用的模型聊天测试 |
| `/watch @频道 [目标序号]`、`/unwatch @频道` | 管理公开频道监听 |
| `/update`、`/update off`、`/works` | 连载更新模式和作品档案 |

应用还包含介绍与文件配对、压缩包处理、内容清理和可选的 TDLib 个人账号通道。个人账号需在「个人账号登录与代理」中填写自己的 `api_id`、`api_hash` 并登录，可配置代理及发送节奏；它仍受 Telegram 的访问权限和限流约束。公开频道监听依赖可读取的频道页面，不能据此访问私有频道。

## 配置与数据

- `dryRun`：只显示路由结果，不实际投递。
- `requireConfirm`：发送前等待 `/ok`。
- `lowPowerPolling`：低电量模式下使用 50 秒长轮询，每批最多 30 条。
- Bot Token 和模型 API Key 存在 Keychain，导出配置时会清空这两项。个人账号、代理等其他字段不在当前导出清理范围内，分享配置前应自行检查。
- 普通配置与日志使用首次解锁后可访问的文件保护设置，便于锁屏期间运行；凭据丢失时需要重新填写或登录。

## 后台运行

应用通过 `getUpdates` 长轮询接收消息，使用静音音频、后台刷新任务和短时后台任务延长运行时间。`offset` 持久化与 `update_id` 去重用于进程恢复后的消息处理。

iOS 不保证应用长期驻留后台。来电、Siri、其他音频、内存压力、重启后未解锁或手动结束应用都可能中断服务。当前后台方案面向侧载使用，后台持续时间和消息恢复情况需在目标设备上验证。

## 构建与安装

在 macOS 安装 Xcode 26 或更新的兼容版本，以及 XcodeGen，然后在本目录执行：

```sh
brew install xcodegen
xcodegen generate --spec project.yml --project .
xcodebuild -project TelegramRouter.xcodeproj -scheme TelegramRouter \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  -derivedDataPath build/DerivedData build
```

`project.yml` 声明 SwiftZip 和 TDLibFramework 依赖，由 Xcode 解析。Bundle ID 为 `com.minis.telegramrouter`。

GitHub Actions 入口为 [telegramrouter.yml](../.github/workflows/telegramrouter.yml)，可手动运行。工作流构建应用、打包 `Payload/`，并上传 `TelegramRouter-unsigned-ipa` Artifact，包含 `TelegramRouter-unsigned.ipa` 和 `SHA256SUMS.txt`；当前工作流不创建 Release。

IPA 未签名，需使用与设备系统兼容的证书和侧载工具安装，例如 SideStore、AltStore 或 Sideloadly。安装工具本身的支持范围与应用的最低系统要求须同时满足。仓库包含逻辑冒烟测试，但构建和逻辑检查不能代替真机登录、发帖及后台测试。

## 目录

```text
Sources/App/        应用入口和后台任务注册
Sources/Models/     Telegram 模型、配置和路由数据
Sources/Services/   路由、Bot API、TDLib、文件处理、存储与保活
Sources/Views/      SwiftUI 界面
Resources/          图标、界面资源和 Info.plist
Tests/              路由与数据模型的逻辑冒烟测试
research/           Telegram、iOS 和实现参考资料
project.yml         XcodeGen 工程及依赖配置
```

第三方依赖的使用与分发应遵循 [SwiftZip](https://github.com/SwiftZip/SwiftZip) 和 [TDLibFramework](https://github.com/Swiftgram/TDLibFramework) 各自的许可证。
