# iOS-IPA · 云端编译 iOS 应用集合

本仓库只做一件事：**在 GitHub Actions 上编译 iOS 应用，产出未签名 IPA 并归档**。
每个子目录是一个独立 App 工程，互不影响；根目录只放总说明与各 App 的构建工作流。

## 使用

1. 进入对应子目录，看该 App 的 `README.md`。
2. 下载 Release 里的 `*-unsigned.ipa`（或 Actions → 最近一次 run → Artifacts）。
3. 用自己的证书/描述文件签名后安装（工具不限：Sideloadly、ESign、Scriptable / whatever）。本仓库不出签名包。

## 子项目

| 目录 | App | 工作流 | 说明 |
|---|---|---|---|
| [`TelegramRouter/`](TelegramRouter/) | 喜鹊路由 | `.github/workflows/telegramrouter.yml` | Telegram 精准转发机器人：内容识别后投递到频道/群/社群/话题 |
| [`Devin/`](Devin/) | Devin | `.github/workflows/devin.yml` | devin.ai 网页版反代 Web 挂载 App，请求在本机 WKWebView 内转发 |

## 目录约定

```
.github/workflows/<app>.yml   每个 App 一条构建流水线（push 触发，限定 paths）
<App>/project.yml             XcodeGen 工程描述
<App>/Sources/                Swift / ObjC 源码
<App>/Resources/              资源（如有）
<App>/README.md               App 说明
```

## 构建约定

- Runner：`macos-26`；Xcode 默认 26.6（`workflow_dispatch` 可指定）。
- 工程由 **XcodeGen** 从 `project.yml` 生成，仓库不放 `.xcodeproj`。
- 统一关闭签名：`CODE_SIGNING_ALLOWED=NO`，产物 `Payload/` 打包成 `*-unsigned.ipa`。
- 每个工作流只检出自己的子目录（sparse checkout），子目录互不阻塞。
- push 到 `main` 且改动命中该子目录时自动出包，并发布为 Release（tag 形如 `devin-build-xxxxxxx`）。

## 新增一个 App

1. 建 `<NewApp>/`，放 `project.yml` + `Sources/`。
2. 复制一份现有工作流到 `.github/workflows/newapp.yml`，改 `SCHEME` / `PROJECT_NAME` / `SUBDIR` / `paths`。
3. push，等 Actions 出包。
