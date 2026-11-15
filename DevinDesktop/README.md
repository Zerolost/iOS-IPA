# Devin Desktop

Devin Desktop 是一个运行在本机的 Python 后台服务和网页操作界面。后台直接使用 Python 自带的基础组件提供网页服务。项目包含一个可选的 `cryptography` 加密扩展，用于在关闭重启程序后依然加密保存你的账号密码。

默认访问地址为 `http://127.0.0.1:8765`，网页界面和外部接口由同一个程序提供。本程序专为单台电脑的个人用户设计，默认仅允许本机内部访问。

## 支持的接口

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/health` | 公开运行状态检查 |
| GET | `/v1/models` | 本地可用的 AI 模型列表 |
| POST | `/v1/chat/completions` | OpenAI 聊天对话接口 |
| POST | `/v1/responses` | OpenAI 新版响应接口 |
| POST | `/v1/messages` | Anthropic (Claude) 对话接口 |
| GET | `/api/status` | 服务、账号和自动保活状态 |
| GET/PATCH | `/api/settings` | 本地模型、超时和保活设置 |
| GET/POST/DELETE | `/api/accounts...` | 账号导入、启用/停用和删除 |
| GET | `/api/usage` | 本地使用量统计 |

除了 `/health` 和登录状态等公开页面外，其他管理接口和 AI 接口都需要验证本地密码（`local.key`）或已登录的网页状态。详细的请求参数、错误提示格式和流式输出说明见 [`server/API.md`](server/API.md)。

三种 AI 接口均支持一次性返回 JSON 和 `stream`。Chat 接口使用 `[DONE]` 作为结束标记，Responses 和 Anthropic Messages 接口则使用各自的结束信号。如果开始传输内容后中途出错，程序只会发送错误提示，不会发送正常结束标记。

返回信息中的编号 `X-Devin-Request-Id` 可用于在「最近调用记录」中快速查找对应请求。

支持纯文本聊天记录、函数工具调用以及工具返回结果。Responses 接口不会在服务端保存聊天上下文，不支持 `store:true` 与 `previous_response_id` 参数。图片、音频、深度思考（thinking）、自定义输出格式（`response_format`）、附加元数据（metadata）、停止词（stop sequences）和严格模式（`strict:true`）等目前尚未支持的参数会直接报错 (返回 400），接口不会自动忽略它们。后台本身也不会替客户端执行工具代码。

## 运行

直接使用 Python 运行：

```sh
python3 -m server
```

也可以使用启动脚本：

```sh
sh start.sh
```

请使用 Python 3.11 或更新版本。首次启动会自动创建数据文件夹（默认在 `~/.devin-desktop`）和 `local.key`（本地密码文件），启动窗口只会显示这个文件的存放位置。用电脑自带的文本编辑器打开该文件复制密码，接着在浏览器打开 [http://127.0.0.1:8765](http://127.0.0.1:8765) 并在登录框里输入该密码。请直接使用窗口里显示的地址，默认设置下不要将 127.0.0.1 改为 localhost。

接入 Agent 客户端时，Base URL 填 `http://127.0.0.1:8765/v1`，API Key 填同一个本地密钥 (`local.key`)，默认模型为 `swe-2-flash-medium`。（针对 `/v1/messages` 接口，也同样支持通过 `x-api-key` 验证该密码）。本地密码与你的 Devin 账号密码是两种完全不同的凭证。

默认模式下，登录状态只临时保存在运行内存中，程序关闭后需要重新导入或授权登录；不过你的个人设置和使用记录仍会保存在本地。如果想要在关闭重启程序后依然加密保存账号登录状态，需要先创建一个独立的虚拟环境并安装额外的扩展组件：

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
.venv/bin/python -m server --storage fernet
```

`start.sh --venv` 只负责创建或使用 `.venv` 虚拟环境，不会自动安装扩展依赖。也可将其作为本地安装包运行：

```sh
.venv/bin/python -m pip install -e '.[encrypted]'
.venv/bin/devin-desktop --storage fernet
```

加密保存（Fernet）模式会在数据文件夹里生成 `accounts.enc`（加密账号文件）和 `vault.key`（解密密钥），这两个文件均请设为仅自己可读写的权限。如果缺少加密组件、密钥丢失或加密文件损坏，程序会直接拒绝启动，绝不会退回到不加密的明文保存方式。

常用启动参数：

```text
--host 127.0.0.1       监听地址，默认仅限本机访问
--port 8765            访问端口号
--data-dir PATH        指定数据保存文件夹
--storage memory|fernet 账号保存方式（仅内存 / 加密存本地）
--client-os linux|mac|windows|ios  上报给上游的系统类型
--upstream-base URL    上游服务器地址，默认 https://server.codeium.com
```

如果需要允许局域网或其他设备访问，必须同时加上 `--allow-network` 和 `--public-origin` 参数。切记勿把服务暴露到公网；使用自定义访问域名时，浏览器网址、请求头 Host 和启动参数必须保持一致。本项目没有自带公网加密证书（TLS）、多用户隔离或跨域放行配置。

## 账号授权

网页里的官方授权入口采用安全验证流程（PKCE）：后台会生成一组临时校验码，自动打开 `app.devin.ai/auth/cli/continue` 页面，本地接收窗口只获取临时授权码（code），在最后一步才去官方接口换取正式登录凭证。你也可以在网页界面上手动粘贴提交这个授权码。

目前该授权入口和本地接收流程仅在本地模拟环境中测试过，尚未用真实 Devin 账号做过实际联网验证；能打开授权网页并不代表一定能登录成功。如果官方网页不支持本地自动跳转，你可以直接手动导入原始登录令牌（JWT），或带有 `devin-session-token$` 前缀的凭证。所有登录凭证只通过已登录的加密接口传输，绝不会出现在运行日志、网页返回信息或用量记录中。

每次发起新对话时，系统会根据所选模型自动挑选一个已启用、状态正常且空闲的账号。每个账号同一时间最多只处理一个对话任务；如果遇到 401 错误会被标记为需要重新登录，遇到某个模型的 403 错误会禁用该模型，遇到账号级权限错误会停用整个账号，遇到 429 频率限制则会按提示的 `Retry-After` 时间暂停冷却。单次对话失败后，系统不会自动切换其他账号重试。

## 配置迁移与请求诊断

「协议与接入」页面支持导出或导入配置文件。导出的文件只包含默认模型、超时时间、自动保活开关及间隔时间，绝对不包含账号、登录凭证、本地密码或运行日志。选择文件后会先对比显示当前设置与即将导入的设置，点击确认才会生效。预览界面有效期为 5 分钟，如果在此期间修改了设置需要重新预览，重复点击确认也不会重复导入。导入并开启自动保活后，依然会等待一个完整的间隔周期，不会立刻连接上游服务器。

每次生成回复的返回信息中都包含请求编号 `X-Devin-Request-Id`，可在「最近调用」中查到对应的请求记录。诊断记录只保存所选模型、接口协议、耗时、状态和消耗量等基础信息，绝不保存你的提问内容、AI 回答、工具参数或账号密码；该请求编号也不用于防重复或自动重试。

## 只读保活与用量

账号自动保活默认关闭。开启后，程序会等待设定的完整间隔时间（300 到 86400 秒），每轮只挑一个空闲且正常的账号执行一次只读状态查询（`GetUserStatus`），不会进行 AI 对话、不会刷新令牌，也不会创建网页会话。如果查询遇到 401、403 或 429 错误，就会暂停该账号后续的自动保活；直到你手动发起并成功完成一次对话后才会恢复。重启软件后需要重新等待一个完整间隔。

用量统计直接读取上游服务器返回的原始数据：包括输入、输出、缓存读写的字数（token），以及外层消耗的积分（credit cost）。如果上游没有返回某项数据就显示为 `null`（空），程序不会按字数去估算，也不会把积分换算成具体金额；账号剩余额度状态保持显示为 `unknown`（未知）。统计文件采用防损坏的原子写入方式保存，最多保留最近 100 条不含提问、回答和令牌的安全记录。如果数据保存失败，接口会返回 `persistence:error` 提示，但不会把已经完成的对话当成失败请求去重试。

## 部署

### Docker Compose

```sh
docker compose up -d --build
docker compose logs desktop
```

容器默认开启加密保存（Fernet）模式，数据保存在独立的数据卷（named volume）中，端口映射到 `127.0.0.1:8765`。首次登录时，可将密码文件复制到本机，用记事本或文本编辑器打开查看后，请删除这个副本：

```sh
umask 077
docker compose cp desktop:/data/local.key ./desktop.local.key
chmod 600 ./desktop.local.key
```

请不要将 `desktop.local.key` 上传到代码仓库。执行 `docker compose down` 会停止服务，但之前保存的账号数据仍会保留。如需修改访问端口，请使用 `DEVIN_PORT=8877 docker compose up -d --build` 命令，启动后即可通过新端口访问。

### Linux systemd 用户服务

项目提供的后台服务模板固定使用 `~/devin-desktop` 路径，安装脚本会自动检查这个位置。如果使用仓库里的 `DevinDesktop/` 文件夹，请先将其复制到该路径下，或者根据实际存放位置手动修改服务配置文件：

```sh
cd ~/devin-desktop
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
sh deploy/install-systemd.sh
systemctl --user status devin-desktop.service
```

停止服务：

```sh
systemctl --user disable --now devin-desktop.service
```

### macOS launchd

项目文件夹可以放在电脑任意位置。安装好扩展依赖后，运行脚本生成对应路径的配置文件并加载启动：

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
python3 deploy/render_launchd.py
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.devin.desktop.plist"
launchctl kickstart "gui/$(id -u)/local.devin.desktop"
```

运行日志保存在 `~/.devin-desktop/service.log` 和 `service-error.log` 中，里面不会记录请求头、提问内容、登录令牌或 AI 回答。如要停止后台服务：

```sh
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.devin.desktop.plist"
```

### Windows PowerShell

```powershell
py -3 -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
powershell -NoProfile -ExecutionPolicy Bypass -File .\start.ps1 -Venv -Encrypted
```

默认数据文件夹位于 `%LOCALAPPDATA%\DevinDesktop`。可以加上 `-Port 8877` 参数修改端口；如果去掉 `-Encrypted` 参数，账号则只临时保存在运行内存中。

## 测试

```sh
python3 -m compileall -q server tests deploy
python3 -m unittest discover -s tests -v
```

当前的测试结果清单见 [`tests/RESULTS.txt`](tests/RESULTS.txt)。

## 目录

```text
server/                 Python 后台核心、接口转换、上游连接、状态管理与密码验证
frontend/               同源网页操作界面
server/API.md           接口参数与通讯协议详细说明
tests/                  单元测试和结果清单
deploy/                 Linux/macOS 后台自启动配置及安装脚本
start.sh                Mac/Linux 一键启动脚本
start.ps1               Windows 一键启动脚本
Dockerfile              容器镜像定义
docker-compose.yml      Compose 部署配置
pyproject.toml          Python 安装包信息与命令入口
requirements.txt        加密保存模式所需的额外依赖列表
```