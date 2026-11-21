# iOS-IPA

这里存放两个 iOS 应用，以及 Devin 的桌面端。各项目独立配置和运行，使用前请先阅读对应目录的说明。

| 项目 | 用途 | 运行环境 |
|---|---|---|
| [Devin](Devin/README.md) | 将 Devin Direct 接口接入本地 OpenAI Chat Completions 客户端，提供账号池和用量统计 | iOS 17+ |
| [Devin Desktop](DevinDesktop/README.md) | 本地网页管理界面和 Python 后端，支持 Chat Completions、Responses、Anthropic Messages，并提供 WorkBuddy 反代、账号池和多协议治理 | Python 3.11+ |
| [喜鹊路由](TelegramRouter/README.md) | 按规则或模型分类，将 Telegram 消息投递到频道、群和话题 | iOS 26+ |
| [QqBridge](QqBridge/README.md) | 真实 QQ 账号登录，从云端拉取文件/图片发送到指定会话 | iOS 15+ |

## 从哪里开始

- **使用 iOS 应用**：从对应 Actions 构建的 Artifacts，或已发布的 Release 下载未签名 IPA，签名后安装。未签名 IPA 不能直接安装，所用工具及证书须与设备系统兼容。
- **运行桌面端**：进入 `DevinDesktop/`，执行 `python3 -m server`，打开终端显示的本地地址。账号存储和服务部署见桌面端 README。
- **修改或构建应用**：进入项目子目录，使用其中的工程配置和命令。iOS 的构建产物与桌面端的运行目录互不通用。

## iOS 构建

两个 iOS 项目使用 XcodeGen 生成 Xcode 工程，再由 `xcodebuild` 构建未签名应用。

| 项目 | 工作流 | Actions 产物 |
|---|---|---|
| Devin | [devin.yml](.github/workflows/devin.yml) | `Devin-unsigned-ipa` |
| 喜鹊路由 | [telegramrouter.yml](.github/workflows/telegramrouter.yml) | `TelegramRouter-unsigned-ipa` |
| QqBridge | [qqbridge.yml](.github/workflows/qqbridge.yml) | `QqBridge-unsigned-ipa` |

可在 GitHub 的 **Actions → 对应工作流 → Run workflow** 手动构建。工作流使用 macOS runner，支持指定 Xcode 版本；实际选用版本和 SDK 以构建日志为准。成功后，Artifacts 中包含 IPA 和 `SHA256SUMS.txt`。是否发布 Release 以工作流及实际发布记录为准。

Xcode 构建需要 macOS、Xcode 和 XcodeGen。Devin 另提供 Linux/iSH 交叉编译脚本，需要单独准备 iOS SDK、clang 和 ld64.lld。各项目 README 提供完整命令；版本号、Bundle ID 和最低系统要求由项目配置决定。构建成功只说明生成了产物，安装、登录、后台运行等行为仍需在目标设备验证。

## 目录

```text
.github/workflows/  iOS 构建工作流
Devin/              iOS Devin：原生界面、Direct 客户端、本地 HTTP 服务
DevinDesktop/       桌面端：Python 后端、网页界面、部署脚本和测试
TelegramRouter/     喜鹊路由：SwiftUI 界面、Telegram 路由和发送服务
QqBridge/           QQ 桥接：.NET iOS 界面、真实账号登录、云端文件发送
```

新增项目时，将源码、资源、配置和使用说明放在独立目录；iOS 项目另建对应工作流，并在上表补充入口。依赖及其许可证以各项目声明为准。
