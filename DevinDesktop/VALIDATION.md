# 验证记录

2026-11-17，Alpine Linux / Python 3.12。

- 完整后端回归：**151 项通过**。命令：`PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -v`。
- TypeScript 严格编译通过，`frontend/app.js` 与 `app.ts` 同步。
- Devin 本机 HTTP mock：Chat / Responses / Anthropic 的 JSON 与 SSE；额度耗尽时同一请求自动换到下一个账号并成功；取消/超时/空闲超时/连接失败不进入冷却。Chat 的 `incremental` 模式在 EOS 前收到文本块，默认聚合模式仍等完整校验。
- 空转防护：连续空帧、超量帧、静默上游、重复请求和工具循环均有回归测试。
- WorkBuddy 本机 HTTP mock：JSON 透传、SSE 逐行转发、401 自动刷新并重试一次、多 token 401 轮换、缺失 token 返回 503、token 头仅限回环路由。
- 客户端 Key：创建时仅返回一次密钥、磁盘只存哈希、模型白名单、RPM 429 + Retry-After、撤销立即生效、不能访问管理接口或 WorkBuddy 路由；配置导出不包含 WorkBuddy 运行时凭据。
- 权重：3:1 权重经 400 次分配精确得到 300/100；1–100 边界校验；连续失败降低优先级，取消不计失败。
- 指标/审计：`/api/metrics`、`/metrics`、`/api/audit` 可用且不泄露凭据；管理操作有记录。
- 网页验收：登录、账号状态、只读检查、权重、恢复、WorkBuddy 卡、客户端 Key 创建与一次性密钥展示、运维指标卡均实际渲染。
- 配置迁移、账本完整性、每日统计、Fernet、部署文件语法和 README 相对链接检查通过。

这些测试使用合成凭据、临时目录和 loopback 服务，**没有访问真实 Devin/WorkBuddy 账号，也没有消耗真实额度**。WorkBuddy 的官方 UA/Origin/刷新头依据公开参考实现补齐，但仍未用真实账号验证；真实上游可能调整风控要求。Docker/systemd/launchd/Windows 启动器未逐平台实跑。

TCP 仅 FIN 无法与合法写半关闭区分；JSON 在没有 RST/写失败时继续到完成或总超时。取消连接不保证撤销远端已接受的推理。服务不自动跨账号重投已产生输出的失败请求；额度耗尽/401 的重试只发生在推理前的拒绝。
