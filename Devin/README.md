# Devin2API · iOS 本地反向代理

把 [Devin](https://devin.ai) 包成 **OpenAI 兼容 API**，全部跑在 iPhone 本机：
App 内起一个 HTTP 服务器监听 `127.0.0.1`，任何本机客户端（Cherry Studio、ChatBox、脚本、其他 App）
都能把 Devin 当成一个模型来调用。附带 Web 挂载页，可直接登录 devin.ai 网页版。

## 端点

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/health` | 存活与配置摘要 |
| GET | `/v1/models` | 返回 `devin` |
| POST | `/v1/chat/completions` | 主入口，支持 `stream: true` |
| GET | `/v1/sessions/{id}` | 透传上游 session 详情（调试） |

```
Base URL : http://127.0.0.1:8788/v1
API Key  : 任意（本机不校验）或你在 App 里设的本地 token
Model    : devin
```

## 映射方式

Devin 是异步 agent（建任务 → 后台执行 → 出结果），不是同步 chat，所以：

```
chat/completions(messages)
  → 拼成单条 prompt
  → POST https://api.devin.ai/v1/sessions   创建 session
  → 每 2.5s GET /v1/sessions/{id} 轮询
  → 终态（finished / blocked / expired / stopped / error）取最后一条 devin 消息
  → 包成 chat.completion 返回
```

`stream: true` 时把轮询过程中新增的文本按 SSE delta 推出去，客户端立刻能看到进度，
不用等整个任务跑完。超时默认 900 秒，可在 App 内调整。

不带 `stream` 的请求会阻塞到任务结束——客户端侧的超时要设得比 Devin 任务时间长。

## 认证

App 里填 Devin 官方 API Key（`apk_` 开头，在 app.devin.ai → Settings → API 里生成）。
密钥只存在本机 `UserDefaults`，不出设备；上游请求由 App 直接发往 `api.devin.ai`。

可选的「本地 token」用于限制本机其他 App 调用，留空则不校验。

## 后台保活

`UIBackgroundModes: audio` + 静音音频循环，保证切到后台后 HTTP 服务仍在。
代价是耗电；系统长时间挂起后仍可能回收，回来重开 App 即可。

## 构建

```sh
xcodegen generate --spec project.yml --project .
xcodebuild -project Devin.xcodeproj -scheme Devin -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO -derivedDataPath build/DerivedData build
```

或 push 到 `main`（改动 `Devin/**`）由 `.github/workflows/devin.yml` 出包。

- Bundle ID：`com.zerolost.devinapp`
- 最低系统：iOS 17.0
- 产物：`Devin/build/ipa/Devin-unsigned.ipa`

## 已知边界

- Devin 的 session 是**一次性任务**：每次 completion 新建 session，不复用上下文。
  想多轮连续对话，把历史消息一起塞进 `messages`（会被拼成一段 prompt）。
- 官方 API 有配额与并发限制，并发请求会各自建 session，注意账号额度。
- 状态为 `blocked`（需要用户介入，如登录第三方站点）时，本 App 只能返回已有文本，
  真正的接管要打开 Web 挂载页手动处理。
