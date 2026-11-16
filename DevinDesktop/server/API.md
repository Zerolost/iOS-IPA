# Desktop backend API v1

Same origin frontend + Python service, default http://127.0.0.1:8765. JSON UTF-8. No upstream request is made by opening UI or GET routes. All responses use Cache-Control: no-store. Errors: {"error":{"type":"invalid_request_error","code":"unsupported_field","message":"..."}}. Messages protocol errors also have top-level type:error.

## Local authentication

- GET /health public -> {"status":"ok","version":"0.1.0"}
- GET /api/session public -> {"authenticated":true|false}
- POST /api/login {"key":"local key"} -> {"authenticated":true}; sets HttpOnly; SameSite=Strict cookie, 12h lifetime. Browser must send exact Origin for all writes including login. No localStorage secrets. Nonbrowser clients may omit Origin with Bearer authentication.
- POST /api/logout {} -> {"authenticated":false}; expires cookie.
- Other /api reads/writes and all /v1 routes require cookie or Authorization: Bearer <local key>. /v1/messages also accepts x-api-key. Origin, when supplied, must match exact service origin. Cookie writes require Origin. Host is validated. JSON limit 2 MiB; no CORS wildcard.

### Local no-login and stateless credentials

Two settings relax only the local HTTP boundary; neither bypasses upstream authentication.

- `allow_anonymous_local=true`: requests from 127.0.0.1/::1 may call `GET /v1/models`, `POST /v1/chat/completions`, `/v1/responses`, `/v1/messages` without the local key. Every `/api/*` route still requires it. Do not combine with `--allow-network`.
- `allow_stateless_token=true`: requests from loopback may send `X-Devin-Upstream-Token: <CLI JWT>` on the three inference routes. The token is used once for that request, never persisted, never returned, never logged; usage is grouped under account_id `stateless`. The local key is not required for that request. Multiple such headers are rejected.

Both settings default false. A valid upstream CLI token is still required; there is no anonymous upstream inference and no authentication bypass.

## Desktop API

GET /api/status -> {"version":"0.1.0","mode":"direct","endpoint":"http://127.0.0.1:8765/v1","protocols":["chat","responses","messages"],"keepalive":false,"default_model":"swe-2-flash-medium","accounts":{"total":0,"enabled":0,"healthy":0},"storage":"memory|fernet","streaming":"aggregate_sse","web_sessions_created":0,"login":{"available":true,"verified_live":false,"method":"official_cli_pkce"}}

GET /api/accounts -> {"accounts":[{"id":"acc_...","label":"Account 1","status":"ready|disabled|cooldown|needs_login|blocked|quota_exhausted","enabled":true,"inflight":0,"last_checked":null,"cooldown_until":null,"last_error":null,"persistent":false,"blocked_models":[],"quota_exhausted":false,"weight":1,"last_duration_ms":null,"consecutive_failures":0}]}. No tokens, token snippets or account email unless user uses it as label.

POST /api/accounts/import {"token":"raw CLI JWT or devin-session-token$JWT","label":"Optional label"} -> 201 {"account":<safe account>}. Token is accepted only in JSON body; never echoed. Default storage is memory, encrypted persistence opt-in. Not a Web bearer token.

POST /api/accounts/:id/toggle {"enabled":true|false} -> {"account":<safe account>}. Empty body toggles enabled.

DELETE /api/accounts/:id -> {"deleted":true}.

GET /api/usage -> {"totals":{"requests":0,"succeeded":0,"failed":0,"input_tokens":null,"output_tokens":null,"cache_read_tokens":null,"cache_write_tokens":null,"prompt_tokens":null,"total_tokens":null,"unknown_usage_requests":0,"unknown_prompt_requests":0,"unknown_total_requests":0},"by_model":[],"by_account":[],"daily":[],"day_timezone":"UTC","recent":[],"quota":{"status":"unknown","remaining":null},"persistence":"disk|memory|error"}. Group rows use {"model":string,...totals} / {"account_id":string,...totals}. Daily rows use {"date":"YYYY-MM-DD",...totals}, sorted oldest first. A request belongs to its record/completion time in UTC, using the same timestamp as recent.at. Only dates with recorded requests exist; missing days are not synthetic zeroes. Keep today and the previous 365 UTC calendar days (at most 366 rows), pruning on record, load and read without changing lifetime/model/account counters.

Recent rows use {"id":string,"at":unix_seconds,"account_id":string,"model":string,"protocol":string,"status":"ok|error","duration_ms":number,"error_code":string|null,"usage":{"input_tokens":number|null,"output_tokens":number|null,"cache_read_tokens":number|null,"cache_write_tokens":number|null,"credit_cost":number|null,"prompt_tokens":number|null,"total_tokens":number|null}}. input_tokens is uncached input. For each request, prompt_tokens = input + cache_read + cache_write only if all three were observed; total_tokens additionally requires output. Counters sum each field's per-request observations independently, never sum unrelated partial component aggregates to invent a complete request. No observation means null; an explicitly reported zero is 0. Sums with incomplete requests represent observed subtotals, not complete usage. unknown_prompt_requests / unknown_total_requests count requests missing the corresponding complete aggregate. The legacy unknown_usage_requests retains its input-or-output-missing definition, which does not detect cache gaps; the frontend uses unknown_total_requests for its missing-usage count. Aggregate total_tokens may therefore differ from aggregate prompt_tokens + output_tokens.

Version 2 usage.json (600) atomically persists daily, lifetime/model/account counters and at most 100 recent safe metadata entries. Legacy files with only totals/models/accounts/recent load without losing counters; new prompt_tokens/total_tokens start null and both new unknown counters start at the legacy request count. Historical daily buckets are not reconstructed from truncated recent entries or undated cumulative sums. Complete individual recent records may still expose calculated prompt_tokens/total_tokens without affecting aggregates. New measurements accumulate thereafter; old days and missing totals are never fabricated. On write failure a completed inference remains successful and persistence:error is visible; no completed request is retried. No prompts, answers, credentials or email logged.

GET /api/settings -> {"mode":"direct","default_model":"swe-2-flash-medium","direct_base_url":"https://server.codeium.com","client_os":"linux|mac|windows|ios","timeout":120,"idle_timeout":20,"storage":"memory|fernet","keepalive":false,"keepalive_interval":300,"allow_anonymous_local":false,"allow_stateless_token":false,"streaming":"aggregate_sse"}.

PATCH /api/settings supports {"default_model":string,"timeout":5..300,"idle_timeout":5..120,"keepalive":boolean,"keepalive_interval":300..86400,"allow_anonymous_local":boolean,"allow_stateless_token":boolean,"streaming":"aggregate_sse|incremental"}. `incremental` applies only to Chat Completions: upstream text frames are forwarded as delta.content before EOS, while tool calls and final validation still complete at the end; a late failure emits event:error after any already-sent text. Responses and Anthropic Messages remain aggregate. Other fields are read-only; unsupported fields return 400. Config is local, persisted without tokens. keepalive defaults false and is functional: after at least the configured interval, perform exactly one account's read-only GetUserStatus request. No inference or web-session requests are made. 401/403/429 blocks that account from future automatic probes until a successful explicitly requested inference; account responses include keepalive_blocked. Disabled, busy and cooling-down accounts are skipped. Status includes keepalive_status:{last_probe_at:null|unix_seconds,last_error:null|string,kind:"GetUserStatus",interval_seconds:number}. Enabling or changing settings resets the next due time; it never triggers an immediate probe.

POST /api/accounts/:id/probe {} -> {"account":<safe account>}. Performs exactly one read-only GetUserStatus for that account, updates last_checked, and applies the same 401/403/429 blocking rules. Returns 409 if the account is disabled or busy.

POST /api/accounts/:id/recover {} -> {"account":<safe account>}. Clears needs_login, blocked, blocked_models, quota_exhausted, cooldown and keepalive blocking so the account can rejoin rotation. It does not test or refresh the credential; a still-invalid account will fail again on the next request.

POST /api/accounts/:id/weight {"weight":1..100} -> {"account":<safe account>}. Sets the smooth weighted round-robin weight used by new requests.

GET /api/metrics -> {"uptime_seconds":number,"requests":<ledger totals>,"accounts":{"total":number,"by_status":{status:count}},"client_keys":number,"workbuddy_configured":boolean}.

GET /api/audit -> {"entries":[{"at":unix_seconds,"action":string,"target":string,"outcome":"ok"}]}. Local in-memory ring of the last 200 administrative operations (account import/delete/toggle/recover/weight/probe, settings update, client-key create/revoke). No prompts, tokens or secrets.

GET /api/keys -> {"keys":[{"id":"ck_...","label":string,"enabled":boolean,"models":[string],"rpm":number,"created_at":number,"last_used_at":number|null}]}. Hashes are never returned.

POST /api/keys {"label":string,"models":[string] optional,"rpm":1..6000 optional} -> 201 {"key":"sk-devin-...","client":<public key>}. The full secret is returned only once; only its SHA-256 hash is stored. An empty models array means all models; "*" also means all.

DELETE /api/keys/:id -> {"deleted":true}. Revocation is immediate.

Client keys may call only GET /v1/models and the three inference POST routes. They cannot read /api, /workbuddy or other routes. Model outside the key allowlist returns 403 model_not_allowed. Over the per-minute limit returns 429 client_rate_limited with Retry-After. Admin/local keys are not rate limited by this store.

GET /workbuddy/v1/models -> OpenAI model list from WORKBUDDY_MODELS (default ["default"]).

GET /workbuddy/health -> {"configured":boolean,"base":string,"models":[string],"refresh":boolean,"tokens":number}.

POST /api/workbuddy/config {"token":string,"refresh_token":string optional,"uid":string optional,"domain":string optional,"enterprise_id":string optional,"models":[string] optional,"tokens":[string] optional} -> WorkBuddy status. Stores the credential only in process memory; never persists, returns or logs it. Requires the admin/local key.

POST /api/workbuddy/clear {} -> status with configured=false. Clears in-memory WorkBuddy credentials.

POST /workbuddy/v1/chat/completions -> OpenAI-compatible JSON or SSE passthrough to WORKBUDDY_BASE/v2/chat/completions. Token resolution: X-WorkBuddy-Token (loopback only, per request) or WORKBUDDY_TOKEN; WORKBUDDY_TOKENS accepts a comma-separated pool and rotates to the next token on 401 (refresh applies only to single-token mode). Optional WORKBUDDY_DEVICE_TOKEN is sent as X-Device-Token. If WORKBUDDY_REFRESH_TOKEN is set and upstream returns 401 for the configured token, the adapter calls /v2/plugin/auth/token/refresh once and retries; optional WORKBUDDY_UID, WORKBUDDY_DOMAIN and WORKBUDDY_ENTERPRISE_ID fill account headers. Upstream 401 -> 401 workbuddy_unauthenticated; 429 -> 429 workbuddy_rate_limited with Retry-After; missing token -> 503 workbuddy_token_missing; other upstream failure -> 502 workbuddy_upstream_error. No credential is persisted or logged. Requires a valid upstream token; no authentication bypass.


POST /api/test {"protocol":"chat|responses|messages","model":"optional model","prompt":"optional text"} -> {"ok":true,"protocol":string,"model":string,"duration_ms":number,"text":string,"tool_calls":array,"usage":object}. Executes exactly one explicitly requested upstream call, no retry to another account. Errors use normal envelope and HTTP status. UI must not auto-trigger.

## Optional CLI browser authorization

POST /api/auth/start {"label":"Optional label"} -> {"login_id":string,"authorize_url":string,"expires_at":unix_seconds,"verified_live":false}. Uses official app.devin.ai/auth/cli/continue PKCE URL; does not call native authorize endpoint requiring Web bearer. Callback is same local server /api/auth/callback and carries one-use state. Browser callback alone does not exchange credentials or add account.

GET /api/auth/pending/:login_id -> {"login_id":string,"status":"pending|code_received","expires_at":number}. Polling does not call upstream.

POST /api/auth/complete {"login_id":string,"code":"optional code if callback not received"} -> {"account":<safe account>}. Uses saved verifier and code; POST https://app.devin.ai/api/auth/cli/token. Flow is reference-implemented and mock-tested, not verified against live account. Import is an explicit fallback if official page refuses loopback redirect.

## Model protocols

GET /v1/models -> OpenAI {"object":"list","data":[{"id":"swe-2-flash-medium","object":"model","created":0,"owned_by":"devin"}]} plus configured default if different. This is local declared availability, not entitlement discovery.

POST /v1/chat/completions: text messages; assistant tool_calls and tool role history; function tools; max_tokens or max_completion_tokens (not both), temperature, top_p, tool_choice, parallel_tool_calls, stream, stream_options.include_usage. n=1 only. Unsupported fields or content types return 400.

POST /v1/responses: input string or input items message/function_call/function_call_output; instructions; function tools; max_output_tokens, temperature, top_p, tool_choice, parallel_tool_calls, stream; store:false only. previous_response_id is unsupported: provide complete history. No remote or local persisted conversation. Output includes message/output_text and function_call items.

POST /v1/messages: user/assistant text and tool_use/tool_result blocks; system; max_tokens required; temperature, top_p, tools, tool_choice (auto/any/none/tool plus disable_parallel_tool_use), stream. Unsupported thinking, vision, cache_control, stop sequences, metadata return 400.

## Configuration transfer

All three routes require the existing authenticated admin boundary. `GET /api/config/export` returns schema_version=1, product=devin-desktop, credentials_included=false and settings limited to default_model, timeout, keepalive, keepalive_interval. `POST /api/config/preview` accepts the original JSON bytes (16 KiB maximum), rejects duplicates and unsupported fields, and returns candidate, diff, preview_id, expires_in=300 without writing. `POST /api/config/apply` accepts only preview_id and confirmed:true. Tickets are session-bound, single-use, kept only in memory (maximum 32), and revalidated under the configuration lock. A changed baseline or expired/replayed ticket returns 409; unchanged settings do not write or reset keepalive. Successful changes use atomic settings persistence. No credentials, account IDs, logs, or local keys are transferred.

## Streaming lifecycle

All stream:true outputs send HTTP headers immediately after validation and emit comment heartbeats while awaiting the aggregate result. By default text/tool events begin only after upstream completion and validation; when `streaming=incremental`, Chat Completions forwards each upstream text frame as delta.content before EOS, while tool calls and final validation still complete at the end. Errors after headers use event:error and never emit [DONE] or a successful completion event. A single deadline covers connection, headers, body and EOS termination. RST or heartbeat write failures cancel/close the upstream connection; a TCP write-half-close alone is valid and does not trigger cancellation. Already accepted remote inference cannot be guaranteed undone. X-Devin-Request-Id identifies the same request in recent metadata; it is not an idempotency key. Chat sends chunks + [DONE]; Responses sends response.created, response.in_progress, item/content/text or argument delta/done events, response.completed or response.incomplete; Messages sends message_start, content_block_start/delta/stop, message_delta, message_stop. This is not low-latency token forwarding. Usage unavailable fields are null, never synthesized. OpenAI Chat prompt_tokens and Responses input_tokens equal upstream input_tokens + cache_write_tokens + cache_read_tokens only when all three are present; total_tokens additionally requires output_tokens. If any required component is missing the aggregate is null. Anthropic input_tokens remains the upstream uncached input count, with cache_creation_input_tokens and cache_read_input_tokens reported separately. Upstream usage frames are cumulative snapshots: repeated snapshots are not summed; an explicit placeholder zero cannot erase an already observed nonzero field.
