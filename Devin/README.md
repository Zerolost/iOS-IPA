# Devin · iOS Web 挂载 App

把 [devin.ai](https://app.devin.ai) 网页版装进原生 App：请求在 **设备本机的 WKWebView 内转发**，
不经过任何第三方中转服务器，不依赖电脑或其他设备。

## 反代怎么做的

`WKURLSchemeHandler` 注册自定义 scheme `proxy://`，App 内所有页面都跑在
`proxy://app.devin.ai/...` 上：

```
页面请求 proxy://app.devin.ai/x
   → WebViewProxy 映射成 https://app.devin.ai/x
   → URLSession 直连 devin.ai（Cookie 走共享 HTTPCookieStorage，等同浏览器）
   → 响应头/响应体原样回填给 WebView（去掉 content-encoding，location 再映射回 proxy://）
```

为什么不用 `WKWebView.load(https://…)` 直接加载：

| 直连的问题 | proxy:// 方案 |
|---|---|
| devin.ai 响应带 `frame-ancestors` CSP，嵌 iframe 直接被拦 | 顶层导航经 scheme handler，不受该策略约束 |
| 想注入脚本控制 Service Worker / 地址重写，但 https 页面注入时机受限 | 每个 frame 在 `atDocumentStart` 注入补丁 |
| 无法拦截、改写子资源地址 | scheme handler 即代理层，可随意改写 |

配套补丁（`Sources/Echo.swift` → `Inject`）：

- **Service Worker 禁注册**：SW 请求绕过 scheme handler 会 404，改为返回空注册表。
- **地址重写**：运行时把页面里写死的 `https://app.devin.ai` 换成 `proxy://app.devin.ai`，
  并用 `MutationObserver` 覆盖后续动态插入的节点。
- **history 修正**：`pushState/replaceState` 写入的地址改回 `https://` 形式，
  避免 `proxy:` 出现在页面路由里导致刷新失败。

## 其它

- 独立 WebView 实例 → 独立 Cookie / 存储，和你 Safari 里的登录态互不干扰。
- `KeepAlive`：静音音频会话保活，切后台不中断长任务（代价是耗电）。
- iOS 26 上使用 Liquid Glass 材质，旧系统自动降级毛玻璃。

## 构建

```sh
xcodegen generate --spec project.yml --project .
xcodebuild -project Devin.xcodeproj -scheme Devin -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO -derivedDataPath build/DerivedData build
```

或直接 push 到 `main`（改动 `Devin/**`）由 `.github/workflows/devin.yml` 出包。

- 最低系统：iOS 17.0
- Bundle ID：`app.carambola5307.spinach7929`
- 产物：`Devin/build/ipa/Devin-unsigned.ipa`
