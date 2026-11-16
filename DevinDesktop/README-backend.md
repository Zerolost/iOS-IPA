# Devin Desktop 本地后端

Python 3.11+ 标准库 HTTP 服务。默认地址 `http://127.0.0.1:8765`，同源提供项目的 `frontend/`。无需 Node 后端。只有账号跨重启加密保存需要可选的 `cryptography`。默认模型 `swe-2-flash-medium`。

实现 `/health`、`/v1/models`、`/v1/chat/completions`、`/v1/responses`、`/v1/messages` 和完整的桌面管理 API。精确前端契约见 `server/API.md`。

所有推理使用 `GetChatMessage` Direct Connect。不会调用 `/sessions` 或 ACP，不创建官网网页 session。请求里的随机 trajectory/cascade 标识只用于 Direct RPC metadata，不能被解释为创建网页 session。没有自动测试推理、自动重投、自动续费或商用计费功能。

## Python 直接运行

在项目根目录执行：

```sh
python3 -m server
```

或：

```sh
sh start.sh
```

首次启动创建 `~/.devin-desktop/`（700）及 `local.key`（600）。终端只显示服务地址、key 文件路径与存储模式，不打印 key 内容。使用本机文本编辑器读取该文件，在桌面网页登录框输入。这个 key 是本地管理及 API key，不是 Devin 账号 token；不要放入 URL 或前端 localStorage。

默认 `--storage memory` 仅在内存保留 CLI token，停止程序后需要重新授权或导入。用量与不含秘密的设置会持久化。不要用一个数据目录同时运行多个实例。

绑定非 loopback 必须同时明确指定 `--allow-network --public-origin`。默认拒绝 `0.0.0.0`。Host 必须与启动时 URL 完全一致，因此默认应访问 `127.0.0.1`，而不是临时换成 `localhost`。

## venv 和加密持久化

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
.venv/bin/python -m server --storage fernet
```

`sh start.sh --venv` 会创建/使用 venv，但不隐式安装依赖。需要加密模式时先安装 `requirements.txt`。源码目录内也可执行 `.venv/bin/python -m pip install -e '.[encrypted]'` 后运行 `devin-desktop --storage fernet`。普通 wheel 只包含后端；要提供桌面网页，请保留源码目录的 `frontend/` 并从源码目录启动。

Fernet 模式把 token 存到本地 `accounts.enc`，密钥为同目录的 `vault.key`，二者均为 600。它防止密文被单独拷走时直接读取 token，但不能抵御读取整个用户数据目录的本机攻击者。密钥不发送给 UI。没有默认启用的 OS Keychain；当前可选安全持久化实现为 Fernet。加密包缺失、密钥丢失或密文损坏时拒绝启动，不回退到明文存储。Windows 的 ACL 限制由 `start.ps1` 设置；直接运行 Python 的用户需自行保证数据目录仅当前账户可读。

## Docker Compose

```sh
docker compose up -d --build
docker compose logs desktop
```

访问 `http://127.0.0.1:8765`。容器以 UID 10001 运行，文件系统只读，数据写入独立 named volume。容器内部明确监听 `0.0.0.0` 以便端口转发，宿主机端口仅发布到 `127.0.0.1`。默认 Fernet 加密持久化。要把 local key 交给本机编辑器，可在项目目录运行：

```sh
umask 077
docker compose cp desktop:/data/local.key ./desktop.local.key
chmod 600 ./desktop.local.key
```

不要提交 `desktop.local.key`。使用后删除此额外副本；容器内原件会保留。停止但保留账号和用量：

```sh
docker compose down
```

自定义端口示例：`DEVIN_PORT=8877 docker compose up -d --build`，网页 Origin 与 Host 会一起调整。不要在已有容器运行时切换端口后又用旧 URL 访问。

## Linux systemd 用户服务

模板使用固定项目路径 `~/devin-desktop`，不是空占位配置。先将项目放到该目录：

```sh
cd ~/devin-desktop
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
sh deploy/install-systemd.sh
systemctl --user status devin-desktop.service
```

脚本仅安装到当前用户的 `~/.config/systemd/user/`，不创建系统用户。停止：`systemctl --user disable --now devin-desktop.service`。默认随用户登录运行；如需退出登录后继续运行，系统管理员应按自己的策略配置 user lingering。

## macOS launchd

项目可以位于任意本机目录。生成器用 plistlib 写入实际路径，路径带空格也可使用：

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
python3 deploy/render_launchd.py
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.devin.desktop.plist"
launchctl kickstart "gui/$(id -u)/local.devin.desktop"
```

日志为 `~/.devin-desktop/service.log` 和 `service-error.log`，不记录请求头、prompt、token 或回答。停止：

```sh
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.devin.desktop.plist"
```

## Windows PowerShell

安装 Python 3.10+，在项目目录执行：

```powershell
py -3 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
powershell -NoProfile -ExecutionPolicy Bypass -File .\start.ps1 -Venv -Encrypted
```

数据默认在 `%LOCALAPPDATA%\DevinDesktop`，脚本通过 icacls 去掉继承并授予当前账户独占完全控制。不想持久化 token 可省略 `-Encrypted`。自定义端口用 `-Port 8877`。这次执行的 ExecutionPolicy 参数仅用于该进程，不更改系统策略。

## 账号授权与导入

优先使用 UI 的官网 CLI 授权入口。后端生成 PKCE verifier/challenge 与独立 state，打开 `https://app.devin.ai/auth/cli/continue`。本地回调只收取 code，不会自行交换 token 或自动添加账号；返回 UI 后显式完成。若官网提供 code，可在 UI 手动提交 code，后端使用保存的 verifier 发送到 `https://app.devin.ai/api/auth/cli/token`。

此授权入口和 loopback 回调只做了本地 mock 测试，未访问真实账号，不保证官网接受任意桌面 callback。API 明确返回 `verified_live:false`，不能把打开授权页面当成登录成功。没有调用需要 Web bearer 的原生 `/api/auth/cli/authorize`，不会读取浏览器 cookies 或系统凭据。若官网流程拒绝 loopback，可显式选择 CLI raw JWT 导入作为 fallback；服务不要求用户去浏览器开发者工具寻找 token。

导入接受原始三段 CLI JWT 或 `devin-session-token$` 前缀，自动归一化为该前缀；token 只通过已认证 JSON body 接收，不写到日志、UI 响应或用量记录。

## 协议与工具语义

支持 Chat Completions 的 text/tool_calls/tool history，Responses 的 input text、function_call、function_call_output 完整历史，以及 Anthropic 的 text、tool_use、tool_result。只支持函数工具，不执行客户端工具。

`max_tokens` / `max_completion_tokens` / `max_output_tokens`、`temperature`、`top_p`、tool choice 和 parallel constraints 都映射到实际 protobuf 字段。Responses 当前无 server-side history；客户端应传入完整历史，`store:true` 与 `previous_response_id` 返回 400。图片、音频、任意 response_format、thinking、metadata、stop sequences、strict:true 等未实现参数返回明确 400，不能静默丢弃。更多支持范围见 API 契约。

`stream:true` 为聚合 SSE：先发响应头与注释心跳，等待上游响应完成、EOS 和工具参数校验通过后发送内容事件。不是实时逐 token 转发。Chat 使用 `[DONE]`；Responses 使用 named events 与递增 sequence_number；Messages 使用 message/content block 生命周期事件。响应头发出后的错误仅发送 error 事件，不发送成功结束标记。统一 deadline 覆盖连接、响应头、内容和 EOS 结束；RST 或心跳写失败关闭上游，合法写半关闭仍允许完成。取消不保证远端已接受的推理撤销，不会自动重投。`X-Devin-Request-Id` 与最近请求记录的 id 对应。

Direct 使用 `chisel / 3000.2.17 / trueOS`，可用 `--client-os ios` 明确覆写。默认主机为 `https://server.codeium.com`；TLS 证书正常校验、不跟随重定向、不继承环境代理、不带浏览器 cookie。`--upstream-base http://127.0.0.1:PORT` 仅用于本机 mock。Content-Type、Connect flags、大小上限、protobuf 截断、EOS、工具选择违约与权限错误都会校验。上游原始 error message 不回显，避免其中包含凭据。

## 账号轮巡、冷却与循环防护

新请求按模型选择一个启用、健康且空闲的账号。额度耗尽（`quota_exhausted`）和登录失效（401）会在同一请求内自动切换到下一个账号，最多尝试 3 个；这两类拒绝发生在上游推理之前，不会产生重复计费。临时限流（429）按 `Retry-After` 冷却；模型权限拒绝只阻止该账号的对应模型。

取消、总超时、空闲超时、连接失败不会让账号进入冷却，只记录最近错误，账号仍保持可用。真实上游长时间无数据时，`idle_timeout`（默认 20 秒，5..120）会中断请求。连续 2000 个空帧或超过 20 万帧返回 `upstream_stalled`；同一请求体 10 秒内超过 6 次返回 429 `possible_request_loop`；连续三轮相同工具调用返回 502 `upstream_tool_loop`；请求历史超过 200 轮返回 400 `conversation_too_long`。这些防护都不惩罚账号。

额度耗尽的账号不会自动恢复；充值或换号后可在账号页点“恢复”，或调用 `POST /api/accounts/<id>/recover`。只读检查可点“只读检查”或调用 `POST /api/accounts/<id>/probe`。

## 账号轮巡、只读 keepalive 与用量

每次新请求按 model 选择一个已启用、未冷却、该模型未被阻止的账号，每账号最多一个在途 lease。额度耗尽（quota_exhausted）和 401 会在上游推理前拒绝时自动换到下一个账号，最多 3 个；一旦已经产生输出或属于超时/取消/连接失败，本次请求结束，不会跨账号重投。401 进入 needs_login；推理 403 只写入 blocked_models，其他模型仍可用；GetUserStatus 等账号级探测 403 阻止整个账号。429 遵循上游 Retry-After（秒数或 HTTP 日期），缺失时冷却 60 秒；其他上游失败冷却 15 秒，499、504 与连接失败不惩罚健康状态。重复 release 幂等，不会清空后续请求的在途状态。这些状态和禁用设置在 Fernet 模式下持久化。账号去重目前按完整 token，不按上游身份合并。

keepalive 默认关闭。UI 可 PATCH `/api/settings` 为 `{"keepalive":true,"keepalive_interval":300}`，周期必须为 300..86400 秒。启用后等待完整周期，每轮仅对一个空闲健康账号调用只读 `GetUserStatus`；不生成 token、不创建网页 session、不触发推理。401/403/429 后阻止该账号的后续自动探测；一次用户明确发起并成功完成的推理可解除阻止。关闭时停止后续调度，已发出的只读调用可能仍完成。重启后会重新等待完整周期，没有补发探测。

用量读取 `GetChatMessageResponse.usage` 的实际 protobuf 字段：input_tokens=2、output_tokens=3、cache_write_tokens=4、cache_read_tokens=5；credit_cost 来自外层 field 14。OpenAI Chat 的 prompt_tokens 和 Responses 的 input_tokens 为 input + cache_write + cache_read，三项完整才计算；total_tokens 还需 output，任何必要项未知则为 null。Anthropic 的 input_tokens 保留上游未缓存 input，缓存创建与读取分别返回。上游 usage 按累计快照更新，不叠加重复帧；占位零不覆盖已有非零读数，首次明确上报零则保留零。未知为 null，不估算 token、不把 credit 换算为钱、不杜撰额度。`/api/usage` 的 quota 保持 unknown；只读健康探测不会把未解析 plan 字段当成额度。

`usage.json`（600，version 2）原子保存累计计数、按模型/账号汇总、UTC 每日统计及最近 100 次安全元数据，跨重启保留。`/api/usage` 返回 `day_timezone:"UTC"` 和按日期升序的 `daily:[{date:"YYYY-MM-DD",...计数}]`，按请求记录/完成时刻分日，保留当天与此前 365 个 UTC 日历日；记录、读取和重启时均清理过期日桶，累计计数不清理。只创建发生过请求的日期，不填造历史零值。旧文件保留原有累计/分组/最近记录，不用最近 100 条的截断样本补历史每日数据。

Ledger 的 `input_tokens` 始终为未缓存输入；`prompt_tokens` 在单次请求的 input/cache_read/cache_write 全部明确时计算，`total_tokens` 还要求 output 明确，再分别累计完整观测值。部分请求缺字段时仅表示已观察的小计，不能把不同请求的分项总数凑成完整总量；未观察过为 null，明确上报零为 0。`unknown_prompt_requests` / `unknown_total_requests` 分别报告缺少完整输入/总量的请求数；旧 `unknown_usage_requests` 仍只表示 input 或 output 缺失，以保持兼容。旧账本的新增总量从 null 开始，两项新缺失计数从原请求总数开始，之后只累加新观测。前端总量卡、分组和最近记录包含缓存且保持未知；最近七天趋势按 UTC 日历展示，未知与未记录日期断线留空，鼠标提示可查看数值。输出的独立观测覆盖率可能不同于输入，因此累计 total_tokens 不一定等于累计 prompt_tokens + output_tokens。

用量文件不保存 prompt、回答、凭据或 email。写盘失败不会让已成功推理被误判成可重试请求，API 会显示 `persistence:error`。账号删除不删除历史计数，只保留不可逆随机 account_id。

## 本地安全边界

所有写和敏感读都需要 local key 或本地 admin cookie；只有 health、session 状态、静态页、带一次性 state 的 OAuth callback 为例外。cookie 是 HttpOnly + SameSite=Strict；HTTPS public origin 时附 Secure。浏览器写请求必须携带严格同源 Origin，所有提供的 Origin 均严格匹配。Host 检查阻止 DNS rebinding；不启用 CORS wildcard。

请求体最多 2 MiB，拒绝重复 JSON key、NaN/Infinity、压缩/分块请求体与不支持字段。静态服务限制在 frontend 目录，拒绝路径越界。最多 32 个 HTTP 工作线程，单请求有限超时，Connect 每帧最多 16 MiB、整个上游流最多 32 MiB。此服务面向本地可信用户，不提供公网 TLS 终结或多租户隔离。

## 测试

```sh
python3 -m compileall -q server tests deploy
python3 -m unittest discover -s tests -v
```

测试只使用内存数据、临时目录和本机 HTTP mock，不访问真实账号。包括三协议请求/结果/SSE、真实 Connect wire、权限和 EOS、tool history、采样参数、账号轮巡与额度换号、client key 限速、超时/取消不冷却、cookie/Origin/Host、body limit、PKCE code exchange、只读探测、Fernet 恢复和用量持久化。

在此 Alpine / Python 3.12 环境实跑；Docker daemon、systemd、launchd 与 Windows PowerShell 未在此环境运行。部署文件提供可执行内容，不能将静态校验描述为跨平台实测。最终测试清单在 `tests/RESULTS.txt`。
