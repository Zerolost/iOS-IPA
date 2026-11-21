# QqBridge

在 iPhone 上用真实 QQ 账号登录，从云端拉取文件/图片并发送到指定会话。基于 Lagrange.Core（NTQQ 协议）的 iOS 原生实现。

## 与 iSH 版的区别

| | iSH 版 | 本 iOS 版 |
|---|---|---|
| 运行方式 | 终端命令，App 切后台即停 | 原生 App，静音音频后台保活 |
| 依赖 | .NET SDK + libshim | 无，运行时已打进 App |
| 交互 | curl 调本地 HTTP | 图形界面 + 云端自动轮询 |

## 构建

工作流：[qqbridge.yml](../../.github/workflows/qqbridge.yml)

- runner：`macos-26`，Xcode 26
- `dotnet workload install ios`（iOS workload 仅 macOS 可用）
- `dotnet publish -p:EnableCodeSigning=false` 产出未签名 `.app`
- 打包为 `QqBridge.ipa`，附 `SHA256SUMS.txt`

产物名：`QqBridge-unsigned-ipa`。未签名 IPA 需自行签名后安装。

## 首次登录

1. 填入 QQ 号，点「扫码登录」
2. App 显示二维码，用该账号的 QQ 扫码确认
3. 成功后凭证存到 App 沙盒 `.qqbridge/{uin}.ks`，下次免扫码

## 云端自动发送

填入两个字段并点「立即同步云端」测试：

- **云端清单 URL**：返回 JSON 的地址
- **目标群号 / 好友号**

清单格式：

```json
{
  "items": [
    { "url": "https://example.com/a.png", "kind": "image" },
    { "url": "https://example.com/r.pdf", "kind": "file", "fileName": "报告.pdf" },
    { "kind": "text", "text": "今日更新完成" }
  ]
}
```

- `kind`：`image` / `file` / `text`
- 去重键：`id`，缺省用 `url`
- 轮询间隔默认 300 秒，已发送记录存 `.qqbridge/sent.json`

登录后轮询自动启动。

## 发送节流

所有发送串行执行，两条之间随机 3–7 秒间隔。图片/文件单条上限 32 MiB。

## 结构

| 文件 | 作用 |
|---|---|
| `Program.cs` | App 入口、SceneDelegate |
| `MainViewController.cs` | Liquid Glass 界面 |
| `BridgeService.cs` | 登录、发消息、keystore 持久化 |
| `CloudSync.cs` | 云端清单轮询与去重 |
| `KeepAlive.cs` | 静音音频后台保活 |
| `Info.plist` | 后台模式、ATS、Scene 配置 |

## 已知限制

- 未签名 IPA 不能直接安装
- iOS 可能随时挂起 App；后台保活依赖静音音频，被系统回收后需重开
- Lagrange 登录前会 ping 腾讯服务器选节点，iOS 无 ping 能力，已通过 `GetOptimumServer=false` 关闭
- 第三方协议登录存在账号风控风险，不承诺免封
