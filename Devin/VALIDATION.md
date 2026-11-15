# Devin 3.0 build13 验证记录

2026-11-15，本地 clang + iOS 27.1 SDK 完成 arm64、iOS 17 最低部署版本的严格编译与链接。11 个 Objective-C 模块的对象指纹与当前源码、头文件及构建参数一致。

- IPA 未签名，Bundle ID `com.zerolost.devinapp`。
- IPA SHA-256：`c4b35e99aefd96613819d7c9a0ce6b8eb3afa0224336aed14c0a42fa10c8b5c8`。
- `python3 scripts/test_core.py` 通过：生产账号策略、用量帧与溢出、Connect 帧检查，以及 35 项工具分片和结束条件测试。
- 独立用量测试曾覆盖 44 项场景；最终版本另修正 Objective-C 响应投影，缺失的输入、输出或缓存分项不会投影为完整总量，已重新严格构建。`usage_fields` 标出上游实际提供的字段。
- 服务只走 Direct，不创建网页 Agent session，不因失败改用其他账号重投。

2.9 已有用户真机基础回复成功记录；这不代表 3.0 新增功能已经真机验收。3.0 的多账号独立网页登录、Keychain 恢复、统计界面、后台音频与 NSURLSession 仍需安装后验证。桌面本机 mock 也不能替代这些测试。
