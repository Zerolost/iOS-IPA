# tgfile（TGFile 1.0.2）逆向分析报告

> 目标：`com.zhosix.tgfile`，IPA 44.7MB，主二进制 37.9MB arm64。
> 方法：Mach-O 头解析 + `strings`（13 万行）+ `llvm-objdump` 反汇编（764 万行）+ Swift 反射段（`__swift5_reflstr` / `__swift5_fieldmd`）提取字段名。
> 所有结论标注证据；「推测」表示字符串无法直接证实。

## 0. 结论摘要

**它不靠"黑科技"防封，靠的是：用 TDLib 正规客户端 + 自己控制发送节奏 + 转发时抹掉来源。**

四个支柱（按重要性）：
1. **完整 TDLib 客户端**（Swiftgram 版），不是 Bot API，也不是裸 MTProto —— 行为与官方客户端一致，本身就不易触发特征检测
2. **上传闸门 `UploadLimits`**：字节数 + 条数双限流（字段名 `byteLimit` / `countLimit` 直接来自反射段）
3. **`send_copy` + `drop_author` + `drop_media_captions`**：转发时去掉原作者，避免"搬运号"判定
4. **代理支持**（MTProto / SOCKS5 / HTTP），ip 维度隔离

---

## 1. 二进制状态

| 项 | 值 | 说明 |
|---|---|---|
| `LC_ENCRYPTION_INFO_64.cryptid` | **0** | **未 FairPlay 加密**，可直接静态分析 |
| `__TEXT` 大小 | 30.5MB | 主体逻辑全部在此 |
| 符号表 | 已 strip | 仅剩 7 个 Swift 协议符号（`TelegramTransportP` 等） |
| 残留信息 | **完整** | 字符串 + Swift 反射段 + demangle 元数据 |

> **关键结论**：App Store 包 `cryptid=1` 解不出代码；这个是 `0`，说明作者自己用 Xcode 导出（`/Users/runner/work/...` 是 GitHub Actions 构建路径），这也是能逆向成功的前提。

## 2. 技术栈（证据齐全）

| 组件 | 证据 |
|---|---|
| TDLib（Swiftgram 构建） | dis 行 967004 附近 + 字符串 `https://github.com/Swiftgram/TDLibFramework`、`td/td/mtproto/*.cpp` 路径 |
| TDLib 内嵌调用（非子进程） | `setTdlibParameters`、`com.zhosix.tgfile.tdlib.receive`、`updateAuthorizationState` |
| ZIPFoundation | `$s13ZIPFoundation` 符号 + 源文件名 `ZIPFoundation` |
| Lottie | `Frameworks/Lottie.framework` 2.0MB |
| VLCKit | `Frameworks/VLCKit.framework` 39.7MB（视频播放） |
| SwiftUI | 全 Swift，84 个 .swift 源文件名残留 |

> 注：`SLOWtdlib-server-tmp` 是误导项，那是 SQLite 临时文件名，不是 tdlib-server 进程。

## 3. 登录与会话

**调用链**（TDLib 标准）：
```
authorizationStateWaitTdlibParameters → setTdlibParameters(api_id, api_hash, database_directory, database_encryption_key, use_*)
authorizationStateWaitPhoneNumber → setAuthenticationPhoneNumber
authorizationStateWaitCode → checkAuthenticationCode
authorizationStateWaitPassword(二步验证) → checkAuthenticationPassword
authorizationStateReady
```
证据：`s.txt` 32950–33070 行完整出现上述所有状态与参数名。

**它专门处理的登录风控错误**（`0x100348ca4` 处的 Swift 字典构造，错误码→中文文案）：
`PHONE_NUMBER_INVALID` · `PHONE_NUMBER_BANNED` · **`PHONE_NUMBER_FLOOD`** · **`PHONE_PASSWORD_FLOOD`** · `PHONE_CODE_INVALID` · `PHONE_CODE_EXPIRED` · **`API_ID_PUBLISHED_FLOOD`** · `UPDATE_APP_TO_LOGIN` · `VERIFICATION_FAILED`

**解读**：
- `PHONE_NUMBER_FLOOD` / `PHONE_PASSWORD_FLOOD` 被单独列出 → 它对"登录频率"做了用户可见的区分提示（不是简单报错）
- `API_ID_PUBLISHED_FLOOD` → 说明 **api_id 是公开/共享的**（作者内置的），这是它最大的隐患：共享 api_id 一旦被 Telegram 标记，所有用户一起受限
- 会话持久化：`database_directory` + `database_encryption_key` + `use_message_database` 等开关齐全，本地 SQLite 存 session

## 4. 发送路径

**转发不重新上传，直接服务端 copy**：
```
inputMessageForwarded
messageCopyOptions{ send_copy: true, drop_author: true, drop_media_captions: true }
```
证据：`send_copy`（dis 1340376）、`drop_author`（dis 5295345）、`drop_media_captions`（dis 5295382）

**这三点组合的意义**：
- `send_copy: true` —— 复制而非转发，「Forwarded from」头消失
- `drop_author: true` —— 连原作者签名都不带
- `drop_media_captions: true` —— 丢弃原 capiton（避免带上对方频道的推广语）

→ 目标群里看到的就是**一条全新的原创消息**，这是最有效的"看起来不像搬运"的手段，也顺带解决了你之前要的"去掉链接富文本"问题的一半。

**上传走 file_id 复用**：`inputMessagePhoto` / `inputMessageVideo` / `inputMessageAnimation`（s.txt 33040 附近），不重复下载上传，省流量也少一次请求。

## 5. 防封措施逐条

| # | 措施 | 证据 | 等级 |
|---|---|---|---|
| 1 | **关 TDLib 日志** | `{"@type":"setLogVerbosityLevel","new_verbosity_level":0}`（s.txt 32969） | 确认 |
| 2 | **上传双限流** `byteLimit` + `countLimit` | Swift 反射段字段名（refl+0x2199 / 0x21a3）；类型 `UploadLimits`（s.txt 16493） | 确认存在 |
| 3 | **速率状态机** `rateLimited` | refl 段字段名（0x1702）+ 属性 `_uploadLimits` / `uploadLimitsTask` | 确认存在 |
| 4 | **FLOOD_WAIT 处理** | `FLOOD_WAIT_` 解析（s.txt 46435）+ TDLib 自带 `retry_after` / `updateSpeedLimitNotification` / `cooldown_until_date` | 确认 |
| 5 | **抹来源转发** | `send_copy` / `drop_author` / `drop_media_captions` | 确认 |
| 6 | **代理支持** | `proxyTypeMtproto` / `MTProto Secret`（s.txt 33052）、`proxyTypeSocks5` / `proxyTypeHttp`、源文件 `ProxySettingsView.swift` | 确认 |
| 7 | **登录频控提示** | `PHONE_NUMBER_FLOOD` / `PHONE_PASSWORD_FLOOD` 独立分支 | 确认 |
| 8 | 批量转发降并发 | `maxConcurrentDownloads` / `maxConcurrentCount` 属性存在（OBJC 层） | 推测（属下载侧） |

**未发现**：随机 jitter 延迟、人类化打字模拟、`setTyping` 伪装。它**没有**做"拟人"那一套——说明在 TDLib 正常客户端行为下，作者认为没必要。

## 6. 频道监听（不需要加入）

```
searchPublicChat(username)  → 拿 chat + access_hash
getChatSparseMessagePositions / getChatMessagePosition  → 稀疏索引定位
getMessageLinkInfo / inputMessageForwarded  → 取内容
```
证据：s.txt 33000–33060（`SparseMediaIndex.swift`、`searchPublicChat`、`getChatSparseMessagePositions`）

**这是 MTProto 相对 Bot API 的核心优势**：`searchPublicChat` 一个请求就能拿到公开频道 access_hash，之后无需加入即可读消息；Bot API 完全做不到。

## 7. 如果我们要接入 TDLib，照抄清单（按优先级）

1. **必须**：`setLogVerbosityLevel = 0`，别让日志和额外请求暴露模式
2. **必须**：自己写发送闸门（`byteLimit` + `countLimit`，比如每 60s 最多 N 条 / M 字节），不要裸调 `sendMessage`
3. **必须**：遇到 `FLOOD_WAIT_X` 严格按 `retry_after` 等待，且**加倍指数退避**，绝不能重试风暴
4. **必须**：用 `send_copy` + `drop_author` 而不是普通 forward
5. **强烈建议**：内置代理配置项（MTProto proxy 对风控 IP 最有效）
6. **建议**：自己的 api_id（去 my.telegram.org 申请），**不要用共享 api_id**——tgfile 的 `API_ID_PUBLISHED_FLOOD` 就是前车之鉴
7. **建议**：登录失败（`PHONE_NUMBER_FLOOD`）时冷却 24h 再试，不要反复触发验证码

## 8. 对我们的实际结论

**tgfile 能做到的，TDLib 都能做到；它没有隐藏技巧，全在工程细节。**

但代价是硬的：
- TDLib xcframework 让 App 从 1.4MB 涨到 60–90MB
- 需要手机号 + 验证码 + 二步密码登录，会话随时可能失效
- 需要自备 api_id（个人账号才能申请）
- 封号风险由你的账号承担

如果只为了「监听私有频道 + 突破 20MB 限制」，值得；如果只是常规转发，现在的 Bot API 方案更稳。
