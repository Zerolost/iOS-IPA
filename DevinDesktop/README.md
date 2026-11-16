# Devin Desktop

Devin Desktop 是一个运行在本机的 Python 后端和网页界面。后端使用 Python 标准库提供 HTTP 服务，通过 Devin Direct Connect 发送请求，不调用官网网页 session，也不使用 ACP。项目包含一个可选的 `cryptography` 依赖，用于跨重启加密保存账号凭据。

默认服务地址为 `http://127.0.0.1:8765`，网页和 API 由同一服务提供。后端面向单个本机用户，默认只监听 loopback。

## 支持的接口

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/health` | 公共健康检查 |
| GET | `/v1/models` | 本地声明的模型列表 |
| POST | `/v1/chat/completions` | OpenAI Chat Completions |
| POST | `/v1/responses` | OpenAI Responses |
| POST | `/v1/messages` | Anthropic Messages |
| GET | `/workbuddy/v1/models` | WorkBuddy 模型列表 |
| POST | `/workbuddy/v1/chat/completions` | WorkBuddy OpenAI 兼容反代（JSON/SSE） |
| GET | `/api/status` | 服务、账号和保活状态 |
| GET/PATCH | `/api/settings` | 本地模型、超时、流式和保活配置 |
| GET/POST/DELETE | `/api/accounts...` | 账号导入、启停、权重、恢复和删除 |
| GET/POST/DELETE | `/api/keys...` | 客户端 Key 创建、列出和撤销 |
| GET | `/api/usage` | 本地用量统计 |
| GET | `/api/metrics`、`/metrics` | JSON 与 Prometheus 运行指标 |
| GET | `/api/audit` | 最近管理操作审计 |

除 `/health` 和登录状态等公共路由外，管理接口和模型接口都需要本地 key 或已认证的管理 cookie。详细请求字段、错误格式和 SSE 事件见 [`server/API.md`](server/API.md)。

三种模型协议均支持 JSON 和 `stream: true`。默认使用聚合 SSE：流式请求会先发送响应头并持续心跳；上游响应结束、EOS 和工具参数校验通过后，再发送聚合事件，不是逐 token 转发。Chat 使用 `[DONE]`，Responses 和 Anthropic Messages 使用各自的事件序列。已经发出响应头后的错误只返回 `error` 事件，不发送成功终止标记。

需要更低的首字延迟时，可把设置改为 `streaming: "incremental"`。该模式只作用于 Chat Completions：上游文本帧到达即发送 `delta.content`，工具调用仍在结束时聚合发送；如果尾部校验失败，客户端会先收到已生成文本，再收到 `error` 事件。Responses 与 Anthropic Messages 始终使用聚合输出。

生成请求使用统一的总超时。客户端连接复位或心跳写入失败时会关闭上游连接；合法 TCP 写半关闭仍可接收响应。远端已经收到的推理不能保证撤销，服务不会自动重投。响应头 `X-Devin-Request-Id` 可用于在最近调用记录中定位请求。

支持文本历史、函数工具和工具结果历史。Responses 不保存服务端会话，`store:true` 与 `previous_response_id` 不支持；客户端应在每次请求中提供完整历史。图片、音频、thinking、任意 `response_format`、metadata、stop sequences 和 `strict:true` 等当前未实现参数会返回 400，接口不会静默忽略。后端不执行客户端工具。

## 运行

直接使用 Python 运行：

```sh
python3 -m server
```

也可以使用启动脚本：

```sh
sh start.sh
```

请使用 Python 3.11 或更新版本。直接运行只使用标准库。首次启动会创建数据目录（默认 `~/.devin-desktop`）和 `local.key`，终端只打印 key 文件路径。用本机编辑器读取该文件，打开 `http://127.0.0.1:8765` 并在登录框输入 key。请使用终端显示的地址，默认配置下不要将 `127.0.0.1` 改为 `localhost`。

接入模型客户端时，Base URL 填 `http://127.0.0.1:8765/v1`，API Key 填同一个本地 key，默认模型为 `swe-2-flash-medium`。`/v1/messages` 也接受 `x-api-key`。本地 key 与 Devin 账号 token 是两种不同凭据。

默认 `--storage memory` 只在内存保存 CLI token，服务停止后需要重新导入或授权；设置和用量仍写入本地。要跨重启加密保存账号，先创建虚拟环境并安装可选依赖：

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
.venv/bin/python -m server --storage fernet
```

`start.sh --venv` 只创建或使用 `.venv`，不会自动安装依赖。也可安装本地包：

```sh
.venv/bin/python -m pip install -e '.[encrypted]'
.venv/bin/devin-desktop --storage fernet
```

Fernet 模式在数据目录保存 `accounts.enc` 和 `vault.key`，两者均应保持 600。它只解决凭据文件被单独复制后的直接读取问题；能够读取整个数据目录的本机用户仍可获得密钥。加密依赖缺失、密钥丢失或密文损坏时服务会拒绝启动，不会退回明文存储。

常用启动参数：

```text
--host 127.0.0.1       监听地址，默认 loopback
--port 8765            端口
--data-dir PATH        数据目录
--storage memory|fernet 账号存储方式
--client-os linux|mac|windows|ios  Direct 元数据中的客户端系统
--upstream-base URL    Direct 上游地址，默认 https://server.codeium.com
```

非 loopback 监听必须同时指定 `--allow-network` 和 `--public-origin`。不要直接把服务暴露到公网；使用非默认 Origin 时，访问 URL、Host 和启动参数必须保持一致。项目没有公网 TLS 终结、多租户隔离或 CORS 通配配置。

## 账号授权

网页中的官方 CLI 授权入口使用 PKCE：后端生成 verifier、challenge 和一次性 state，打开 `app.devin.ai/auth/cli/continue`，本地回调只接收 code，完成步骤时才向官方 token 接口交换凭据。也可以在 UI 中显式提交回调 code。

该授权入口和 loopback 回调只经过本地 mock 测试，当前没有对真实 Devin 账号完成 live 验证；打开授权页不代表登录成功。若官方页面不接受 loopback 回调，可以导入原始 CLI JWT，或带 `devin-session-token$` 前缀的 token。token 只通过已认证的 JSON body 接收，不会出现在日志、UI 响应或用量记录中。

每个新请求按模型选择一个启用、健康且空闲的账号。账号最多同时持有一个推理 lease；401 会标记为需要登录，模型级 403 会阻止该模型，账号级权限错误会阻止账号，429 按 `Retry-After` 冷却。一次推理失败后不会换另一个账号重试。

## 配置迁移与请求诊断

「协议与接入」页可导出或导入配置。文件只包含默认模型、超时、保活开关及间隔，不包含账号、凭据、本地 Key 或日志。选择文件后先显示当前值与导入值；点击确认才应用。预览有效期为 5 分钟，设置在此期间发生变化时需要重新预览，重复提交不会再次应用。导入开启保活后仍等待完整间隔，不会立即访问上游。

每次生成请求的响应头包含 `X-Devin-Request-Id`，可在最近调用中查到对应记录。诊断只保存模型、协议、耗时、状态、用量等元数据，不保存输入、回答、工具参数或凭据；请求编号不用于去重或重试。

## 免登录与直连

有三种不打开网页界面的用法，它们都需要一个有效的 CLI token；token 仍由官网登录或已有导入获得。上游推理接口会校验签名，本项目不提供、也无法通过修改协议绕过鉴权。

1. **本机免登录推理**：设置 `allow_anonymous_local: true` 后，仅 `127.0.0.1` / `::1` 来源可以不带本地 Key 调用三个推理接口。账号、设置、用量、恢复等管理接口仍要求本地 Key。启用后不要同时开放 `--allow-network`，否则同网段设备也能使用你的账号额度。
2. **逐请求自带凭据**：设置 `allow_stateless_token: true` 后，可用请求头 `X-Devin-Upstream-Token` 传入 CLI token。该 token 只用于当次请求，不写盘、不进日志、不出现在账号列表；未配置账号也能调用，用量记在 `stateless` 下。仍只允许回环来源。
3. **直连 CLI**：不启动本地服务，直接请求上游：

```sh
export DEVIN_CLI_TOKEN='…'
python3 scripts/direct_cli.py '你好' --model swe-2-flash-medium --usage
```

CLI 与桌面服务共用已验证的 Direct 协议、超时和错误处理；它不会创建网页 Agent 任务。

## WorkBuddy 反代

同一服务提供 WorkBuddy（CodeBuddy）适配，入口为 `http://127.0.0.1:8765/workbuddy/v1`，OpenAI 兼容，支持 `/models` 与 `/chat/completions`（JSON 和 SSE）。

在启动服务前设置 `WORKBUDDY_TOKEN`；也可用 `WORKBUDDY_BASE` 覆盖上游地址、`WORKBUDDY_MODELS` 声明模型列表、`WORKBUDDY_DEVICE_TOKEN` 传入设备头。需要多个 access token 时用 `WORKBUDDY_TOKENS`（逗号分隔），遇到 401 会轮换到下一个 token；`WORKBUDDY_REFRESH_TOKEN` 只对单 token 模式生效。可用 `WORKBUDDY_UID`、`WORKBUDDY_DOMAIN`、`WORKBUDDY_ENTERPRISE_ID` 补齐账号头，`WORKBUDDY_ORIGIN`、`WORKBUDDY_CLIENT_VERSION`、`WORKBUDDY_UA` 覆盖默认的 CodeBuddy 来源与客户端指纹。也可以直接在“协议与接入”页粘贴 token 保存到当前进程；“额外 Token”每行一个，用于 401 轮换。该值只在内存中，重启后失效，不会写入设置文件。回环请求还可以逐次传入 `X-WorkBuddy-Token`，该值只用于当次请求，不写盘、不返回、不进日志。适配器只做协议转换与转发，仍要求有效的上游凭据，不提供鉴权绕过。

```sh
export WORKBUDDY_TOKEN='…'
export WORKBUDDY_MODELS='default'
python3 -m server
```

```sh
curl http://127.0.0.1:8765/workbuddy/v1/chat/completions \
  -H "Authorization: Bearer $DEVIN_LOCAL_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"default","messages":[{"role":"user","content":"你好"}]}'
```

不启动本地服务时，也可以直接使用 CLI：

```sh
export WORKBUDDY_TOKEN='…'
python3 scripts/workbuddy_cli.py '你好' --stream
```

上游 401 会返回 401 `workbuddy_unauthenticated`，429 返回 `workbuddy_rate_limited` 并带 `Retry-After`，其余上游失败返回 502。请求体上限 2 MiB，响应/流都有空闲超时。WorkBuddy 请求会记入本地用量，`account_id` 为 `workbuddy`；非流式响应带 usage 时按输入/输出/缓存读取记录，缺失字段保持未知。

## 调度权重与客户端 Key

账号支持 1–100 的调度权重，使用平滑加权轮询；权重越高，被新请求选中的比例越大。连续失败会临时降低该账号的优先级（最多降到 1/6），成功一次即恢复；客户端取消不计为失败。可在账号页点“权重”修改，或调用 `POST /api/accounts/<id>/weight`。

客户端 Key 与本地管理 Key 分离：管理 Key 读写账号、设置和用量；客户端 Key 只能调用推理接口，并按 Key 限定模型与每分钟请求数。创建时只显示一次完整密钥，服务端仅保存 SHA-256 哈希。入口在“协议与接入”页，或使用 `/api/keys`。

`/api/metrics` 返回运行时长、请求计数、账号状态分布和 Key 数量；`/api/audit` 返回最近 200 条管理操作（账号导入/删除/启停/恢复/权重/只读检查、设置修改、客户端 Key 创建/撤销），只含操作元数据，不含提示词或凭据。部署页会展示这两组信息。

## 只读保活与用量

保活默认关闭。开启后等待完整间隔（300 到 86400 秒），每轮只对一个空闲健康账号执行只读 `GetUserStatus`，不推理、不生成 token、不创建网页 session。401、403 或 429 会阻止该账号的后续自动探测；用户主动发起并成功完成一次推理后才可恢复。重启后重新等待完整间隔。

用量取自上游响应中实际解析到的 protobuf 字段：输入、输出、缓存读写 token，以及外层 credit cost。字段缺失就保持 `null`，不按字符数估算 token，也不把 credit 换算成金额；账号额度状态保持 `unknown`。统计文件原子写入并保留最近 100 条不含 prompt、回答和 token 的安全元数据。持久化失败会在 API 返回 `persistence:error`，不会把已完成请求当成可重试请求。

## 部署

### Docker Compose

```sh
docker compose up -d --build
docker compose logs desktop
```

容器默认使用 Fernet 存储，数据写入 named volume，宿主端口只发布到 `127.0.0.1:8765`。首次登录时，可将 key 复制到本机，用编辑器读取后删除这个副本：

```sh
umask 077
docker compose cp desktop:/data/local.key ./desktop.local.key
chmod 600 ./desktop.local.key
```

不要提交 `desktop.local.key`。`docker compose down` 停止服务但保留数据卷。自定义端口使用 `DEVIN_PORT=8877 docker compose up -d --build`，之后访问新端口。

### Linux systemd 用户服务

提供的 systemd 模板使用固定路径 `~/devin-desktop`，安装脚本会检查这个路径。使用仓库中的 `DevinDesktop/` 时，先将该项目目录复制到此位置，或按实际路径另行调整服务配置：

```sh
cd ~/devin-desktop
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
sh deploy/install-systemd.sh
systemctl --user status devin-desktop.service
```

脚本安装的是当前用户服务，不创建系统用户。停止服务：

```sh
systemctl --user disable --now devin-desktop.service
```

### macOS launchd

项目可以放在任意目录。安装依赖后生成实际路径的 plist，再加载它：

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
python3 deploy/render_launchd.py
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.devin.desktop.plist"
launchctl kickstart "gui/$(id -u)/local.devin.desktop"
```

日志在 `~/.devin-desktop/service.log` 和 `service-error.log`，不会记录请求头、prompt、token 或回答。停止服务：

```sh
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.devin.desktop.plist"
```

### Windows PowerShell

```powershell
py -3 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
powershell -NoProfile -ExecutionPolicy Bypass -File .\start.ps1 -Venv -Encrypted
```

默认数据目录是 `%LOCALAPPDATA%\DevinDesktop`，脚本会收紧该目录的 ACL。可用 `-Port 8877` 修改端口；省略 `-Encrypted` 时使用内存账号存储。

本地测试在 Alpine / Python 3.12 上通过。Docker Compose、systemd、launchd 和 Windows PowerShell 配置尚未在对应平台实跑。

## 测试

```sh
python3 -m compileall -q server tests deploy
python3 -m unittest discover -s tests -v
```

测试使用内存数据、临时目录和本机 HTTP mock，不访问真实账号。覆盖三种协议的 JSON、工具历史和 SSE，Direct Connect wire、权限、EOS、账号轮巡、不重试、Host/Origin 校验、PKCE code exchange、只读保活、Fernet 恢复和用量持久化。当前测试清单见 [`tests/RESULTS.txt`](tests/RESULTS.txt)。

## 体验优化来源

以下能力参考了 magpie、workbuddy2api 与 zcode2api 的公开实现思路，均为本项目独立实现，没有合并其源码：

- **magpie**：平滑加权轮询、无凭据配置导出、健康/冷却状态分离。
- **workbuddy2api**：客户端 Key 哈希存储与 RPM 限速、管理面与调用面分离、管理审计与指标、额度耗尽换号。
- **zcode2api**：请求 ID、有界最近调用记录、协议/模型/耗时/错误码诊断。

## 目录

```text
server/                 Python 后端、协议转换、Direct 客户端、状态和鉴权
server/workbuddy.py     WorkBuddy 反代与凭据刷新
frontend/               同源网页界面
server/API.md           API 字段与协议契约
tests/                  单元测试和结果清单
deploy/                 systemd、launchd 及安装/渲染脚本
scripts/                直连 CLI 与本地构建/测试脚本
CHANGELOG.md            本轮功能与边界说明
VALIDATION.md           本地验证记录
start.sh                Unix 启动脚本
start.ps1               Windows 启动脚本
Dockerfile              容器镜像定义
docker-compose.yml      Compose 部署配置
pyproject.toml          包元数据和命令入口
requirements.txt        Fernet 加密模式依赖
```
