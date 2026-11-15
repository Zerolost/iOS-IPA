# Devin for iOS

Devin 是一个 iOS 本地模型接口应用。原生界面管理登录、账号池和用量，HTTP 服务将 Devin 的 Direct Connect 请求转换成 OpenAI Chat Completions 格式，供本机或局域网客户端使用。

推理只走 Direct，不创建网页 Agent session，也不会在失败后转用网页任务。网页登录用于取得授权凭据，不参与聊天请求转发。

## 开始使用

1. 签名安装 IPA，打开应用，选择「登录 devin.ai」并完成登录。
2. 应用通过 CLI PKCE 流程交换直连凭据。若尚未就绪，可选择「自动启用直连」重试；成功保存后会出现在「账号轮巡与保活」中。
3. 启动本地服务，复制界面中的服务地址和「本地 API Key」。
4. 在支持 OpenAI Chat Completions 的客户端中填写：

```text
Base URL  http://127.0.0.1:8788/v1
API Key   应用中的本地 API Key
Model     devin
```

`devin` 映射到 `swe-2-flash-medium`，其他模型可通过 `/v1/models` 查询。模型列表是本地支持的映射，能否调用仍取决于上游账号权限。

默认只监听本机，端口为 `8788`。端口被占用时可能换用其他端口，请以界面显示为准。需要其他设备访问时再开启「局域网访问」，并保留「要求本地 Key」。局域网接口使用 HTTP，应仅在可信网络中使用。

## 接口与请求

| 方法 | 路径 | 用途 | 鉴权 |
|---|---|---|---|
| GET | `/health` | 服务和 Direct 凭据状态 | 不要求 Key |
| GET | `/v1/models` | 本地模型列表 | 不要求 Key |
| POST | `/v1/chat/completions` | 文本、函数工具调用及工具历史 | 默认要求本地 Key |
| GET | `/usage`、`/v1/usage` | 用量统计 | 始终要求本地 Key |
| GET | `/v1/accounts` | 不含凭据的账号状态 | 始终要求本地 Key |

需要鉴权的请求发送 `Authorization: Bearer <本地 API Key>`。本地 Key 用于访问应用服务，与 Devin 账号凭据不同。关闭聊天接口的 Key 校验不会关闭管理接口的鉴权。

聊天请求支持文本历史、`assistant.tool_calls` 和 `role: tool` 的结果。工具由客户端执行，后续请求须带回完整历史及对应的 `tool_call_id`。支持函数工具、工具选择与并行约束，以及 `temperature`、`top_p`、`max_tokens` 或 `max_completion_tokens`；两个 token 上限参数不能同时填写。

`stream: true` 使用聚合 SSE：等待上游完整响应并校验后，再发送文本和工具调用，最后以 `[DONE]` 结束。等待期间发送 SSE 心跳，不是逐 token 转发；上游错误通过 SSE 错误数据返回。可用 `stream_options.include_usage` 请求末尾的用量数据。客户端需要为完整上游请求留出足够超时。

当前 iOS 版本提供 Chat Completions；Responses 和 Anthropic Messages 请使用 [桌面端](../DevinDesktop/README.md)。图片、音频和网页 Agent 操作不在此接口的支持范围内。

## 账号、用量与保活

CLI 凭据保存在设备 Keychain 中。账号池支持重命名、暂停、恢复检查和移除；新请求轮巡选择可用账号，跳过忙碌、冷却或需要重新登录的账号。一次请求失败后不会换号重投。

用量只采用上游返回的 token 字段。缺失字段保留为 `unknown` 或 `null`，不按字符数估算，也不推算余额。统计按账号、模型和日期保存在本地，不记录 prompt、回答或账号 token；存储异常会在统计页显示。

账号保活是间隔至少 5 分钟的只读检查，不触发推理、不创建网页任务。账号被拒绝或限流后停止自动检查，需要处理账号状态后再恢复。此检查不保证凭据永久有效。

应用使用静音音频维持后台运行。来电、音频中断、系统回收或手动结束应用都可能使本地服务停止；账号保活也受进程能否运行影响。后台连续运行时间须在实际设备上确认。

## 构建

最低系统为 iOS 17，Bundle ID 为 `com.zerolost.devinapp`。在 macOS 安装 Xcode 和 XcodeGen 后，于本目录执行：

```sh
xcodegen generate --spec project.yml --project .
xcodebuild -project Devin.xcodeproj -scheme Devin \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  -derivedDataPath build/DerivedData build
```

也可手动运行 [Devin 构建工作流](../.github/workflows/devin.yml)。成功后下载 `Devin-unsigned-ipa` Artifact，其中包含未签名 IPA 和校验文件；签名后才能安装。推送源码不会自动启动此工作流。

已有 iOS SDK 和交叉编译工具链的 Linux 环境也可以本地构建：

```sh
python3 scripts/build_local.py --jobs 1
```

此路径需要 Python、PyYAML、clang、ld64.lld，以及 `~/.ios-sdk/iPhoneOS27.1.sdk`；也可以在 `project.yaml` 中指定 `sdk` 路径。产物保存在 `build-local/`。`project.yaml` 用于本地交叉编译，`project.yml` 用于 XcodeGen，两者的版本、资源和 Bundle ID 应保持一致。

核心回归测试不需要 iOS SDK，只需 Python 和 clang：

```sh
python3 scripts/test_core.py
```

测试直接编译生产代码中的 C 解析和调度逻辑，覆盖工具片段、用量快照、溢出、冷却和租约释放。它不替代 Keychain、网页登录、后台音频和 iOS 网络运行时测试。3.0 build13 已通过本地 arm64 严格构建，新增账号与统计界面仍待真机验收。

## 目录

```text
Sources/App.m                  应用入口和设置界面
Sources/DashboardController.m  账号与用量页面
Sources/Service.m              本地接口、请求校验和响应转换
Sources/Net.m                  HTTP 服务
Sources/DirectClient.m         Direct Connect 传输和协议解析
Sources/CredentialBroker.m     CLI PKCE 授权
Sources/AccountPool.m          Keychain 账号池与只读保活
Sources/UsageStore.m           本地用量统计
Resources/                     图标与登录辅助资源
project.yml                    XcodeGen 配置
```
