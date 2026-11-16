type Json = null | boolean | number | string | Json[] | { [key: string]: Json }
type Row = Record<string, unknown>
type Page = 'overview' | 'accounts' | 'usage' | 'connect' | 'deploy'
type Protocol = 'chat' | 'responses' | 'anthropic'
interface State {
  preview: boolean
  authenticated: boolean
  connected: boolean
  page: Page
  protocol: Protocol
  status: Row
  accounts: Row[]
  usage: Row
  settings: Row
  clientKeys: Row[]
  workbuddy: Row
  metrics: Row
  audit: Row[]
  models: string[]
  updated: Date | null
  pendingRemoval: string | null
}
const state: State = { preview: new URLSearchParams(location.search).get('preview') === '1', authenticated: false, connected: false, page: 'overview', protocol: 'chat', status: {}, accounts: [], usage: {}, settings: {}, clientKeys: [], workbuddy: {}, metrics: {}, audit: [], models: ['devin', 'swe-2-flash-medium'], updated: null, pendingRemoval: null }
let activeLoginID: string | null = null
let activeTest: AbortController | null = null
const names: Record<Page, string> = { overview: '运行概览', accounts: '账号轮巡', usage: '用量统计', connect: '协议与接入', deploy: '本地部署' }
const labels: Record<string, string> = { healthy: '可用', ready: '可用', active: '可用', available: '可用', cooling: '冷却中', cooldown: '冷却中', expired: '需要登录', disabled: '已停用', invalid: '凭据无效', unknown: '待检查', pending: '待验证', permission_denied: '模型无权限', busy: '繁忙', needs_login: '需要重新登录', quota_exhausted: '额度已用尽', storage_error: '存储异常', unavailable: '暂不可用' }
const el = <T extends HTMLElement = HTMLElement>(id: string): T => document.getElementById(id) as T
const object = (value: unknown): Row => value !== null && typeof value === 'object' && !Array.isArray(value) ? value as Row : {}
const array = (value: unknown): Row[] => Array.isArray(value) ? value.map(object) : []
const str = (value: unknown, fallback: string = ''): string => typeof value === 'string' ? value : fallback
const num = (value: unknown): number | null => typeof value === 'number' && Number.isFinite(value) ? value : null
const esc = (value: unknown): string => String(value ?? '').replace(/[&<>"']/g, (c: string): string => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c] || c))
const format = (value: unknown): string => num(value) === null ? '—' : new Intl.NumberFormat('zh-CN').format(value as number)
const compact = (value: unknown): string => num(value) === null ? '—' : (value as number) >= 1000000 ? `${((value as number) / 1000000).toFixed(2)}M` : (value as number) >= 10000 ? `${((value as number) / 1000).toFixed(1)}k` : format(value)
const dateValue = (value: unknown): Date | null => {
  const d: Date = typeof value === 'number' ? new Date(value < 1e12 ? value * 1000 : value) : new Date(str(value))
  return Number.isFinite(d.getTime()) ? d : null
}
const time = (value: unknown): string => dateValue(value)?.toLocaleTimeString('zh-CN', { hour: '2-digit', minute: '2-digit', second: '2-digit' }) || '—'
const remaining = (value: unknown): string => { const until = num(value); if (until === null) return ''; const seconds = Math.round(until - Date.now() / 1000); return seconds > 0 ? `${seconds} 秒后重试` : '' }
const cooldown = (value: unknown): string => { const end: number | null = num(value); if (end === null) return ''; const left: number = Math.ceil(end - Date.now() / 1000); return left > 0 ? `冷却 ${left}s` : '' }
const tag = (status: unknown): string => { const s: string = str(status, 'unknown'); return `<span class="tag ${['ready','healthy','active','available'].includes(s) ? 'green' : ['expired','invalid','permission_denied','quota_exhausted'].includes(s) ? 'red' : 'warn'}">${esc(labels[s] || s)}</span>` }
const total = (): Row => object(state.usage.totals || state.usage.total || state.usage.summary)
const endpoint = (): string => str(state.status.endpoint, `${location.origin}/v1`)
const toast = (text: string): void => { el('toast').textContent = text; el('toast').classList.remove('hidden'); window.setTimeout((): void => el('toast').classList.add('hidden'), 3200) }
async function api(path: string, method: string = 'GET', body?: Row, signal?: AbortSignal): Promise<Row> {
  if (state.preview) throw new Error('预览模式不执行账号或服务操作')
  const response: Response = await fetch(path, { method, credentials: 'same-origin', headers: body ? { 'Content-Type': 'application/json' } : {}, ...(body ? { body: JSON.stringify(body) } : {}), redirect: 'error', signal })
  const data: Row = object(await response.json().catch((): Row => ({})))
  if (response.status === 401) { state.authenticated = false; showLogin() }
  if (!response.ok) {
    const error: Row = object(data.error)
    throw new Error(str(error.message, str(data.message, `请求失败 · HTTP ${response.status}`)).slice(0, 240))
  }
  return data
}
function showLogin(): void { const dialog: HTMLDialogElement = el<HTMLDialogElement>('login-dialog'); if (!dialog.open) dialog.showModal() }
function updateHeader(): void {
  el('connection').innerHTML = `<span class="status-dot ${state.connected ? '' : 'error'}"></span>${state.preview ? '预览模式' : state.connected ? '本地服务已连接' : '服务未连接'}`
  el('account-count').textContent = String(state.accounts.length)
  el('version').textContent = str(state.status.version, '3.0')
  el('breadcrumb').textContent = names[state.page]
  el('logout').classList.toggle('hidden', !state.authenticated || state.preview)
  el('updated').textContent = state.updated ? `更新于 ${state.updated.toLocaleTimeString('zh-CN')}` : ''
  document.querySelectorAll<HTMLAnchorElement>('[data-nav]').forEach((a: HTMLAnchorElement): void => { a.classList.toggle('active', a.dataset.nav === state.page) })
}
async function refresh(renderPage: boolean = true): Promise<void> {
  if (state.preview) { state.connected = true; state.updated = new Date(); if (renderPage) render(); return }
  try {
    const results: Row[] = await Promise.all([api('/api/status'), api('/api/accounts'), api('/api/usage'), api('/api/settings'), api('/api/keys'), api('/api/metrics'), api('/api/audit')])
    state.status = results[0]; state.accounts = array(results[1].accounts); state.usage = results[2]; state.settings = results[3]; state.clientKeys = array(results[4].keys); state.workbuddy = object(results[0].workbuddy); state.metrics = results[5]; state.audit = array(results[6].entries)
    state.connected = true; state.authenticated = true; state.updated = new Date()
    const modelData: Row = await api('/v1/models').catch((): Row => ({}))
    const models: string[] = array(modelData.data).map((m: Row): string => str(m.id)).filter(Boolean)
    if (models.length) state.models = models
    if (renderPage) render(); else updateHeader()
  } catch (error: unknown) { state.connected = false; updateHeader(); if (state.authenticated) toast(error instanceof Error ? error.message : '连接失败') }
}
const heading = (title: string, subtitle: string, action: string = ''): string => `<div class="page-heading"><div><p class="eyebrow">${state.preview ? 'DESIGN PREVIEW' : 'YOUR LOCAL AI WORKSPACE'}</p><h1>${esc(title)}</h1><p class="subtitle">${esc(subtitle)}</p></div>${action}</div>`
const metric = (label: string, value: unknown, note: string, symbol: string): string => `<article class="card metric"><div class="metric-top">${esc(label)}<span class="metric-symbol">${symbol}</span></div><div class="metric-value">${esc(value)}</div><div class="metric-note">${note}</div></article>`
const title = (name: string, sub: string = '', aside: string = ''): string => `<div class="panel-title"><div><h3>${esc(name)}</h3>${sub ? `<div class="panel-sub">${esc(sub)}</div>` : ''}</div>${aside}</div>`
function recentTokens(row: Row): number | null {
  const usage: Row = object(row.usage)
  if ('total_tokens' in usage) return num(usage.total_tokens)
  if ('total_tokens' in row) return num(row.total_tokens)
  // Legacy recent records are per-request observations; group sums cannot use this fallback.
  const parts: (number | null)[] = ['input_tokens','cache_read_tokens','cache_write_tokens','output_tokens'].map((key: string): number | null => num(usage[key]))
  return parts.every((value: number | null): boolean => value !== null) ? parts.reduce<number>((sum: number, value: number | null): number => sum + (value as number), 0) : null
}
function usageMetrics(): string {
  const t: Row = total()
  return `<div class="metric-grid">${metric('已报告 Token', compact(t.total_tokens), '仅累加输入、缓存与输出均完整的请求', '▥')}${metric('请求总数', format(t.requests), `失败 <span class="positive">${format(t.failed)}</span> · 总量未知 ${format(t.unknown_total_requests)}`, '↗')}${metric('输入 Token（含缓存）', compact(t.prompt_tokens), `完整输入已报告 · 未知 ${format(t.unknown_prompt_requests)} 次`, '↓')}${metric('输出 Token', compact(t.output_tokens), '仅统计上游实际返回的用量', '↑')}</div>`
}
function accountTable(all: boolean = false): string {
  const rows: Row[] = all ? state.accounts : state.accounts.slice(0, 4)
  return `<div class="table-wrap"><table><thead><tr><th>账号</th><th>状态</th><th>并发</th><th>最近检查</th><th>${all ? '管理' : '调度'}</th></tr></thead><tbody>${rows.length ? rows.map((a: Row, i: number): string => `<tr><td><div class="account-cell"><span class="avatar">${String(i + 1).padStart(2, '0')}</span><div><div class="row-label">${esc(a.label || a.name || `账号 ${i + 1}`)}</div><div class="row-detail">${esc(str(a.id).slice(0, 18))}${str(a.last_error) ? ` · ${esc(str(a.last_error))}` : ''}${cooldown(a.cooldown_until) ? ` · ${esc(cooldown(a.cooldown_until))}` : ''}${num(a.weight) !== null && num(a.weight) !== 1 ? ` · 权重 ${format(a.weight)}` : ''}${num(a.last_duration_ms) !== null ? ` · ${format(a.last_duration_ms)} ms` : ''}${(num(a.consecutive_failures) ?? 0) > 0 ? ` · 失败 ${format(a.consecutive_failures)}` : ''}</div></div></td><td>${tag(a.enabled === false ? 'disabled' : a.status)}</td><td>${format(a.inflight ?? a.in_flight ?? 0)}</td><td>${time(a.last_checked ?? a.last_check)}</td><td>${all ? `<button class="small-action" data-action="weight" data-id="${esc(a.id)}">权重</button><button class="small-action" data-action="probe" data-id="${esc(a.id)}">只读检查</button><button class="small-action" data-action="toggle" data-id="${esc(a.id)}">${a.enabled === false ? '启用' : '暂停'}</button>${a.status === 'quota_exhausted' || a.status === 'blocked' || a.status === 'needs_login' ? `<button class="small-action" data-action="recover" data-id="${esc(a.id)}">恢复</button>` : ''}<button class="small-action danger-text" data-action="remove" data-id="${esc(a.id)}">移除</button>` : '<span class="tag">轮巡</span>'}</td></tr>`).join('') : '<tr><td class="empty" colspan="5">还没有账号。添加 CLI 账号后即可开始本地直连。</td></tr>'}</tbody></table></div>`
}
function dailyWindow(now: Date = new Date()): Row[] {
  const source: Map<string, Row> = new Map(array(state.usage.daily).map((row: Row): [string, Row] => [str(row.date), row]))
  const today: number = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate())
  // Empty calendar slots are unknown, never invented zero-usage observations.
  return Array.from({ length: 7 }, (_: unknown, index: number): Row => {
    const date: string = new Date(today - (6 - index) * 86400000).toISOString().slice(0, 10)
    return source.get(date) || { date }
  })
}
function chart(): string {
  const rows: Row[] = dailyWindow()
  if (!rows.some((row: Row): boolean => num(row.requests) !== null || num(row.prompt_tokens) !== null || num(row.output_tokens) !== null)) return '<div class="chart-empty">最近七天暂无每日记录 · UTC</div>'
  const input: (number | null)[] = rows.map((r: Row): number | null => num(r.prompt_tokens))
  const output: (number | null)[] = rows.map((r: Row): number | null => num(r.output_tokens))
  const max: number = Math.max(1, ...[...input, ...output].filter((value: number | null): value is number => value !== null)) * 1.15
  const x = (index: number): number => index * 560 / 6
  const y = (value: number): number => 165 - value / max * 153
  const details = (row: Row): string => `${str(row.date)} UTC · 输入（含缓存）${format(row.prompt_tokens)} · 输出 ${format(row.output_tokens)} · 请求 ${format(row.requests)} · 总量未知 ${format(row.unknown_total_requests)}`
  const series = (values: (number | null)[], color: string, fill: boolean): string => {
    const segments: number[][] = []
    let segment: number[] = []
    values.forEach((value: number | null, index: number): void => {
      if (value === null) { if (segment.length) segments.push(segment); segment = [] }
      else segment.push(index)
    })
    if (segment.length) segments.push(segment)
    return segments.map((indices: number[]): string => {
      const points: string = indices.map((i: number): string => `${x(i).toFixed(1)},${y(values[i] as number).toFixed(1)}`).join(' ')
      return `${fill && indices.length > 1 ? `<polygon points="${x(indices[0])},175 ${points} ${x(indices[indices.length - 1])},175" fill="url(#chart-fill)"/>` : ''}${indices.length > 1 ? `<polyline points="${points}" fill="none" stroke="${color}" stroke-width="2.5" stroke-linejoin="round" vector-effect="non-scaling-stroke"/>` : ''}${indices.map((i: number): string => `<circle cx="${x(i).toFixed(1)}" cy="${y(values[i] as number).toFixed(1)}" r="3" fill="${color}"><title>${esc(details(rows[i]))}</title></circle>`).join('')}`
    }).join('')
  }
  return `<div class="chart-wrap"><svg viewBox="0 0 560 175" preserveAspectRatio="none" role="img" aria-label="UTC 每日输入和输出 Token 趋势，未知或未记录的日期留空"><defs><linearGradient id="chart-fill" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#6b9df6" stop-opacity=".23"/><stop offset="100%" stop-color="#6b9df6" stop-opacity="0"/></linearGradient></defs>${[15,65,115,165].map((height: number): string => `<line x1="0" x2="560" y1="${height}" y2="${height}" stroke="#9fbfea" stroke-opacity=".09" stroke-dasharray="3 5"/>`).join('')}${series(input, '#7aabff', true)}${series(output, '#82d7bc', false)}</svg></div><div class="chart-labels">${rows.map((row: Row): string => `<span title="${esc(details(row))}">${esc(str(row.date).slice(-5))}</span>`).join('')}</div><div class="legend"><span><i></i>输入（含缓存）</span><span><i class="output"></i>输出</span><span>UTC · 未知留空</span></div>`
}
function overview(): string {
  const healthy: number = state.accounts.filter((a: Row): boolean => a.enabled !== false && ['healthy','ready','available','active'].includes(str(a.status))).length
  return `${heading('让模型，留在你的掌控中。', '用量清晰可见，账号自动轮巡，所有请求只走模型直连。', '<button class="primary" data-action="add-account">添加账号 <span>＋</span></button>')}${usageMetrics()}<div class="dashboard-grid"><article class="card panel">${title('Token 用量趋势', '最近七天 · UTC · 已观察值，未知留空', '<span class="tag">实际用量</span>')}${chart()}</article><article class="card panel">${title('接入与运行状态', `${healthy} 个健康账号 / ${state.accounts.length} 个账号`, '<span class="tag green">DIRECT ONLY</span>')}${[['OpenAI Chat','/v1/chat/completions','⌘'],['OpenAI Responses','/v1/responses','↗'],['Anthropic Messages','/v1/messages','◈']].map((p: string[]): string => `<a href="#connect" class="route"><span class="route-icon">${p[2]}</span><div><div class="route-name">${p[0]}</div><div class="route-url">${p[1]}</div></div><span class="tag">API</span></a>`).join('')}<div class="route"><span class="route-icon">◷</span><div><div class="route-name">低频只读保活</div><div class="route-url">不发送聊天，不创建任务</div></div><span class="tag">${state.status.keepalive === false || state.settings.keepalive_enabled === false ? '未启用' : '按服务配置'}</span></div></article></div><article class="card panel section-wide">${title('账号轮巡池', '新请求选择健康账号 · 仅推理前拒绝自动换号', '<a class="text-button" href="#accounts">管理全部 ↗</a>')}${accountTable()}</article>`
}
function accounts(): string {
  return `${heading('账号轮巡', '保存多个账号，按健康状态分配新请求。', '<button class="primary" data-action="add-account">添加账号 <span>＋</span></button>')}<div class="notice">轮巡仅选择可用账号。额度耗尽和 401 会在上游推理前自动换到下一个账号，最多 3 个；已产生输出、超时或取消的请求不会跨账号重投。模型权限拒绝只影响该账号对应模型。</div><article class="card panel">${title('本地账号池', '凭据不会返回到列表或用量记录', `<span class="tag">${state.accounts.length} 个账号</span>`)}${accountTable(true)}</article><div class="grid-2 section-wide"><article class="card panel">${title('保活策略','只读检查账号健康状态')}<p class="muted-text">保活只访问模型目录，不调用聊天接口。过期凭据会提示重新登录；保活不等于刷新已过期的授权。</p><p class="form-hint">后台任务需服务进程运行。系统服务部署可在用户登录后启动。</p></article><article class="card panel">${title('添加方式','网页登录与 CLI 凭据')}<p class="muted-text">当前使用 CLI 凭据导入。若后端支持官网 PKCE 授权，可在下方启动授权流程。</p><button class="secondary" data-action="oauth-start">打开官网授权 <span>↗</span></button><div id="oauth-flow" class="test-result"></div></article></div>`
}
function usageTable(source: unknown, key: string): string {
  const items: Row[] = Array.isArray(source) ? array(source) : Object.entries(object(source)).map(([k,v]: [string,unknown]): Row => ({ [key]: k, ...object(v) }))
  return `<div class="table-wrap"><table><thead><tr><th>${key === 'model' ? '模型' : '账号'}</th><th>请求</th><th>输入（含缓存）</th><th>输出</th><th>总量未知</th></tr></thead><tbody>${items.length ? items.map((r: Row): string => `<tr><td class="model-code">${esc(r[key] || r.id || r.label || '—')}</td><td>${format(r.requests)}</td><td>${format(r.prompt_tokens)}</td><td>${format(r.output_tokens)}</td><td>${format(r.unknown_total_requests)}</td></tr>`).join('') : '<tr><td colspan="5" class="empty">暂无已记录请求</td></tr>'}</tbody></table></div>`
}
function usage(): string {
  const recent: Row[] = array(state.usage.recent).slice(0, 20)
  return `${heading('每一次调用，都有迹可循。', '展示上游报告的 token；未返回的字段保持未知。', '<button class="secondary" data-action="export-usage">导出统计 ↓</button>')}${usageMetrics()}<div class="grid-2"><article class="card panel">${title('按模型统计')}${usageTable(state.usage.by_model, 'model')}</article><article class="card panel">${title('按账号统计')}${usageTable(state.usage.by_account, 'account_id')}</article></div><article class="card panel section-wide">${title('最近调用','不记录提示词、回复正文或凭据')}<div class="table-wrap"><table><thead><tr><th>时间</th><th>请求 ID</th><th>模型</th><th>结果</th><th>Token</th><th>耗时</th></tr></thead><tbody>${recent.length ? recent.map((r: Row): string => `<tr><td>${time(r.timestamp ?? r.time ?? r.created_at ?? r.at)}</td><td class="model-code">${str(r.id) ? `<code>${esc(r.id)}</code> <button type="button" class="small-action" data-copy="${esc(r.id)}" aria-label="复制请求 ID">复制</button>` : '—'}</td><td class="model-code">${esc(r.model)}</td><td>${tag(r.success === false || r.status === 'error' ? 'invalid' : 'healthy')}</td><td>${format(recentTokens(r))}</td><td>${num(r.elapsed_ms ?? r.duration_ms) !== null ? `${format(r.elapsed_ms ?? r.duration_ms)} ms` : num(r.elapsed) !== null ? `${(r.elapsed as number).toFixed(2)} s` : '—'}</td></tr>`).join('') : '<tr><td class="empty" colspan="6">暂无调用记录</td></tr>'}</tbody></table></div></article>`
}
function codebox(code: string): string { return `<div class="codebox"><button class="copy-button" data-copy="${esc(code)}">复制</button><pre>${esc(code)}</pre></div>` }
function sample(protocol: Protocol): string {
  const base: string = endpoint().replace(/\/v1\/?$/, '')
  const route: string = protocol === 'chat' ? '/v1/chat/completions' : protocol === 'responses' ? '/v1/responses' : '/v1/messages'
  const body: Row = protocol === 'responses' ? { model:str(state.settings.default_model, 'swe-2-flash-medium'), input:'你好', stream:false } : { model:str(state.settings.default_model, 'swe-2-flash-medium'), ...(protocol === 'anthropic' ? { max_tokens:1024 } : {}), messages:[{role:'user',content:'你好'}], stream:false }
  return `curl ${base}${route} \\\n  -H "${protocol === 'anthropic' ? 'x-api-key: $DEVIN_LOCAL_KEY' : 'Authorization: Bearer $DEVIN_LOCAL_KEY'}" \\\n  ${protocol === 'anthropic' ? '-H "anthropic-version: 2023-06-01" \\\n  ' : ''}-H "Content-Type: application/json" \\\n  -d '${JSON.stringify(body)}'`
}
function workbuddyCard(): string {
  const configured: boolean = state.workbuddy.configured === true
  const models: string[] = Array.isArray(state.workbuddy.models) ? (state.workbuddy.models as unknown[]).map((item: unknown): string => String(item)) : []
  return `<article class="card panel section-wide">${title('WorkBuddy 反代', '使用你自己的 WorkBuddy / CodeBuddy 凭据，不经过网页登录', `<span class="tag ${configured ? 'green' : 'warn'}">${configured ? '已配置' : '未配置'}</span>`)}<p class="muted-text">Base URL：<code>${esc(location.origin)}/workbuddy/v1</code>。模型：${esc(models.join('、') || 'default')}。</p><div class="field-row"><div><label for="wb-token">上游 Token</label><input id="wb-token" type="password" autocomplete="off" placeholder="WorkBuddy / CodeBuddy access token"></div><div><label for="wb-refresh">Refresh Token（可选）</label><input id="wb-refresh" type="password" autocomplete="off" placeholder="用于 401 自动刷新"></div></div><div class="field-row"><div><label for="wb-uid">UID（可选）</label><input id="wb-uid" autocomplete="off"></div><div><label for="wb-domain">Domain（可选）</label><input id="wb-domain" autocomplete="off" placeholder="www.codebuddy.cn"></div></div><div class="field-row"><div><label for="wb-models">模型列表（逗号分隔）</label><input id="wb-models" autocomplete="off" placeholder="default"></div></div><div class="field-row"><div><label for="wb-tokens">额外 Token（每行一个，可选）</label><textarea id="wb-tokens" rows="2" autocomplete="off" placeholder="第二个 access token"></textarea></div></div><div class="button-row" style="margin-top:12px"><button class="secondary" type="button" data-action="workbuddy-config">保存到当前进程</button><button class="secondary" type="button" data-action="workbuddy-clear">清除</button></div><p class="form-hint">保存只写入当前进程内存，不落盘；重启后需重新设置或使用 <code>WORKBUDDY_TOKEN</code>。凭据不会显示在页面、用量记录或日志。此适配仍要求有效上游 token，不提供鉴权绕过。</p></article>`
}
function clientKeysCard(): string {
  const rows: Row[] = state.clientKeys
  return `<article class="card panel section-wide">${title('客户端 Key', '管理 Key 与调用 Key 分离，按 Key 限速和限定模型', `<span class="tag">${rows.length} 个</span>`)}<div class="table-wrap"><table><thead><tr><th>名称</th><th>ID</th><th>RPM</th><th>模型</th><th>状态</th><th>操作</th></tr></thead><tbody>${rows.length ? rows.map((k: Row): string => `<tr><td>${esc(k.label)}</td><td class="model-code">${esc(k.id)}</td><td>${format(k.rpm)}</td><td>${esc((Array.isArray(k.models) ? k.models.map(String) : []).join('、') || '全部')}</td><td>${tag(k.enabled === false ? 'disabled' : 'ready')}</td><td><button class="small-action danger-text" data-action="revoke-key" data-id="${esc(k.id)}">撤销</button></td></tr>`).join('') : '<tr><td class="empty" colspan="6">还没有客户端 Key</td></tr>'}</tbody></table></div><div class="field-row" style="margin-top:14px"><div><label for="key-label">名称</label><input id="key-label" placeholder="例如：笔记本客户端" maxlength="80"></div><div><label for="key-rpm">每分钟请求上限</label><input id="key-rpm" type="number" min="1" max="6000" value="60"></div><div><label for="key-models">允许模型（逗号分隔，空=全部）</label><input id="key-models" placeholder="swe-2-flash-medium"></div></div><div class="button-row" style="margin-top:12px"><button class="secondary" type="button" data-action="create-key">创建客户端 Key</button></div><p class="form-hint">密钥只在创建时显示一次；服务端只保存哈希。客户端 Key 只能调用推理接口，不能读取账号、设置或用量。</p></article>`
}
function connect(): string {
  return `${heading('一个本地入口，多种协议。','兼容文本和函数工具调用；暂不支持的字段会明确报错。')}<div class="protocol-tabs">${(['chat','responses','anthropic'] as Protocol[]).map((p: Protocol): string => `<button data-protocol="${p}" class="${state.protocol === p ? 'active' : ''}">${p === 'chat' ? 'Chat Completions' : p === 'responses' ? 'Responses' : 'Anthropic'}</button>`).join('')}</div><div class="grid-2"><article class="card panel">${title('客户端接入','密钥从本地文件读取，不写入示例代码')}<label>Base URL</label>${codebox(endpoint())}<label>请求示例</label>${codebox(sample(state.protocol))}<p class="form-hint">原生 Connect 是服务端上游协议。客户端使用上述兼容接口；不提供未鉴权的原始凭据透传。</p></article><article class="card panel">${title('发送一条测试','仅点击后产生一次真实模型请求')}<form id="test-form"><div class="field-row"><div><label for="test-model">模型</label><select id="test-model">${state.models.map((m: string): string => `<option value="${esc(m)}">${esc(m)}</option>`).join('')}</select></div><div><label>协议</label><input disabled value="${state.protocol === 'chat' ? 'OpenAI Chat' : state.protocol === 'responses' ? 'OpenAI Responses' : 'Anthropic Messages'}"></div></div><label for="test-prompt">消息</label><textarea id="test-prompt" rows="3" required>请只回复 OK</textarea><button class="primary full" type="submit">发送测试 <span>↗</span></button><button class="secondary full hidden" type="button" id="test-cancel" data-action="cancel-test">取消测试</button></form><div id="test-result" class="test-result"></div></article></div><article class="card panel section-wide">${title('直连配置','更改默认模型、超时与只读保活')}<form id="settings-form"><div class="field-row"><div><label for="setting-model">默认模型 UID</label><input id="setting-model" value="${esc(state.settings.default_model || 'swe-2-flash-medium')}" required></div><div><label for="setting-timeout">总超时（秒）</label><input id="setting-timeout" type="number" min="5" max="300" value="${esc(state.settings.timeout || 120)}" required></div><div><label for="setting-idle">空闲超时（秒）</label><input id="setting-idle" type="number" min="5" max="120" value="${esc(state.settings.idle_timeout || 20)}" required></div></div><div class="field-row"><div><label for="setting-keepalive">只读健康检查</label><select id="setting-keepalive"><option value="false" ${state.settings.keepalive !== true ? 'selected' : ''}>关闭</option><option value="true" ${state.settings.keepalive === true ? 'selected' : ''}>启用</option></select></div><div><label for="setting-interval">检查间隔（秒，至少 300）</label><input id="setting-interval" type="number" min="300" max="86400" value="${esc(state.settings.keepalive_interval || 300)}"></div></div><div class="field-row"><div><label for="setting-anon">本机免登录推理</label><select id="setting-anon"><option value="false" ${state.settings.allow_anonymous_local !== true ? 'selected' : ''}>关闭</option><option value="true" ${state.settings.allow_anonymous_local === true ? 'selected' : ''}>仅回环地址允许</option></select></div><div><label for="setting-stateless">请求自带上游凭据</label><select id="setting-stateless"><option value="false" ${state.settings.allow_stateless_token !== true ? 'selected' : ''}>关闭</option><option value="true" ${state.settings.allow_stateless_token === true ? 'selected' : ''}>仅回环地址允许</option></select></div></div><div class="field-row"><div><label for="setting-streaming">流式输出</label><select id="setting-streaming"><option value="aggregate_sse" ${state.settings.streaming !== 'incremental' ? 'selected' : ''}>聚合（完整校验后发送）</option><option value="incremental" ${state.settings.streaming === 'incremental' ? 'selected' : ''}>逐块（仅 Chat，先发送文本）</option></select></div></div><p class="form-hint">免登录只放开三个推理接口，管理接口仍需本地 Key。自带凭据通过 X-Devin-Upstream-Token 传入，使用后不写盘、不进日志。不要在开启局域网访问时启用。逐块模式会先发送已生成文本，尾部错误仍以 error 事件结束。</p><div class="button-row" style="margin-top:18px"><button class="secondary" type="submit">保存配置</button></div></form></article>${workbuddyCard()}${clientKeysCard()}`
}
function opsCard(): string {
  const requests: Row = object(state.metrics.requests)
  const accounts: Row = object(state.metrics.accounts)
  const statuses: Row = object(accounts.by_status)
  const rows: Row[] = state.audit.slice(0, 10)
  return `<article class="card panel section-wide">${title('运行指标与管理审计', '只保留计数和操作元数据，不记录提示词、回复或凭据', '<span class="tag">LOCAL OPS</span>')}<div class="metric-grid">${metric('运行时长', num(state.metrics.uptime_seconds) !== null ? `${format(state.metrics.uptime_seconds)} 秒` : '—', '服务进程启动至今', '◷')}${metric('累计请求', format(requests.requests), `成功 ${format(requests.succeeded)} · 失败 ${format(requests.failed)}`, '↗')}${metric('账号状态', format(accounts.total), Object.keys(statuses).map((key: string): string => `${labels[key] || key} ${format(statuses[key])}`).join(' · ') || '—', '◫')}${metric('客户端 Key', format(state.metrics.client_keys), state.metrics.workbuddy_configured === true ? 'WorkBuddy 已配置' : 'WorkBuddy 未配置', '⌘')}</div><div class="table-wrap"><table><thead><tr><th>时间</th><th>操作</th><th>对象</th><th>结果</th></tr></thead><tbody>${rows.length ? rows.map((row: Row): string => `<tr><td>${time(row.at)}</td><td class="model-code">${esc(row.action)}</td><td class="model-code">${esc(row.target || '—')}</td><td>${tag(row.outcome === 'ok' ? 'healthy' : 'invalid')}</td></tr>`).join('') : '<tr><td class="empty" colspan="4">暂无管理操作</td></tr>'}</tbody></table></div></article>`
}
function deploy(): string {
  const entries: [string,string,string,string][] = [
    ['⌘','Python 本地运行','适合 macOS、Linux 与 Windows。使用独立虚拟环境，不修改全局 Python。','python3 -m venv .venv\n. .venv/bin/activate\npip install -r requirements.txt\n./start.sh'],
    ['▣','Docker Compose','独立容器与持久化数据卷。默认仅绑定本机回环地址。','docker compose up -d --build\ndocker compose logs -f'],
    ['◷','系统服务','使用 deploy/ 下的 systemd 或 launchd 配置，设置为登录后启动。','Linux: deploy/systemd/\nmacOS: deploy/launchd/\n具体安装命令见 README-backend.md'],
    ['⊞','Windows PowerShell','通过启动脚本建立虚拟环境并运行服务。凭据保存在本地数据目录。','.\\start.ps1']
  ]
  return `${heading('按你的方式，在本地运行。','同一套服务核心，统一的协议、账号池与用量记录。')}<div class="grid-2">${entries.map((e: [string,string,string,string]): string => `<article class="card panel deployment-card"><div class="deployment-icon">${e[0]}</div><h2>${e[1]}</h2><p>${e[2]}</p><span class="tag">LOCAL FIRST</span>${codebox(e[3])}</article>`).join('')}</div><div class="notice section-wide">部署文件随完整项目提供。网页本身不是模型服务：需要运行 Python 后端。后台保活依赖进程持续运行。</div>${opsCard()}`
}
interface TransferState {
  generation: number
  controller: AbortController | null
  ticket: string | null
  applying: boolean
  timer: number | null
}
const transfer: TransferState = { generation: 0, controller: null, ticket: null, applying: false, timer: null }
const configFields: [string, string][] = [['default_model', '默认模型'], ['timeout', '总超时（秒）'], ['idle_timeout', '空闲超时（秒）'], ['keepalive', '只读健康检查'], ['keepalive_interval', '检查间隔（秒）']]
function configTransferCard(): string {
  return `<article class="card panel section-wide">${title('无凭据配置迁移', '仅迁移默认模型、超时与保活设置', '<span class="tag">LOCAL CONFIG</span>')}<p class="muted-text">下载配置到本地，或先预览文件中的变化，再确认应用。账号、凭据、账号标识与日志不会导出；目标设备需要单独登录账号。</p><div class="button-row"><button type="button" class="secondary" data-action="config-export">导出配置 ↓</button><button type="button" class="primary" data-action="config-import">导入并预览 ↑</button></div><p class="form-hint">JSON 文件，最大 16 KiB。导入后不会立即触发健康检查。</p></article><dialog id="config-dialog" class="modal glass" aria-labelledby="config-title"><button type="button" id="config-close" class="close-button" data-action="config-cancel" aria-label="关闭配置预览">×</button><p class="eyebrow">CONFIGURATION TRANSFER</p><h2 id="config-title">预览后，再应用</h2><p class="muted-text">先选择配置文件，核对四项设置与变化。选择文件不会保存配置。</p><label for="config-file">配置 JSON 文件</label><input type="file" id="config-file" accept=".json,application/json"><p id="config-message" class="form-hint" aria-live="polite">请选择文件以生成预览。</p><div id="config-diff" class="table-wrap"></div><p id="config-keepalive" class="notice hidden"></p><p id="config-error" class="form-error" role="alert"></p><div class="button-row"><button type="button" id="config-cancel" class="secondary" data-action="config-cancel">取消</button><button type="button" id="config-apply" class="primary" data-action="config-apply" disabled>确认应用</button></div></dialog>`
}
function invalidateTransfer(): void {
  transfer.generation += 1
  transfer.controller?.abort()
  transfer.controller = null
  transfer.ticket = null
  if (transfer.timer !== null) window.clearTimeout(transfer.timer)
  transfer.timer = null
  const button: HTMLButtonElement | null = document.querySelector('#config-apply')
  if (button) button.disabled = true
}
async function configRequest(path: string, method: string = 'GET', raw?: string, signal?: AbortSignal): Promise<Row> {
  if (state.preview) throw new Error('预览模式不执行配置迁移')
  const response: Response = await fetch(path, { method, credentials: 'same-origin', redirect: 'error', signal, ...(raw === undefined ? {} : { headers: { 'Content-Type': 'application/json' }, body: raw }) })
  const data: Row = object(await response.json().catch((): Row => ({})))
  if (response.status === 401) { state.authenticated = false; invalidateTransfer(); el<HTMLDialogElement>('config-dialog')?.close(); showLogin(); throw new Error('请重新登录后再预览配置') }
  if (!response.ok) {
    if (response.status === 409) throw new Error('配置已变化或预览已过期，请重新选择文件预览')
    if (response.status === 413) throw new Error('配置文件超过 16 KiB 限制')
    if (response.status === 400) throw new Error('配置文件无效：请检查版本、字段、数值范围或模型名称；不接受凭据')
    if (response.status === 404) throw new Error('当前服务尚未接入配置迁移接口')
    throw new Error(`配置操作失败 · HTTP ${response.status}`)
  }
  return data
}
function setupTransfer(): void {
  const dialog: HTMLDialogElement = el<HTMLDialogElement>('config-dialog')
  dialog.addEventListener('cancel', (event: Event): void => { if (transfer.applying) event.preventDefault(); else invalidateTransfer() })
  dialog.addEventListener('close', (): void => {
    if (!dialog.isConnected || dialog.open) return
    invalidateTransfer()
    dialog.querySelector<HTMLInputElement>('#config-file')!.value = ''
    dialog.querySelector('#config-diff')!.replaceChildren()
  })
  el<HTMLInputElement>('config-file').addEventListener('change', (): void => { void previewConfigFile() })
}
function displayConfigPreview(data: Row): void {
  const candidate: Row = object(data.candidate)
  const diff: Row = object(data.diff)
  const table: HTMLTableElement = document.createElement('table')
  const head: HTMLTableSectionElement = table.createTHead()
  const row: HTMLTableRowElement = head.insertRow()
  for (const label of ['设置', '当前值 → 导入值']) { const cell: HTMLTableCellElement = document.createElement('th'); cell.textContent = label; row.append(cell) }
  const body: HTMLTableSectionElement = table.createTBody()
  const formatValue = (value: unknown): string => typeof value === 'boolean' ? value ? '启用' : '关闭' : String(value ?? '—')
  for (const [key, label] of configFields) {
    const tr: HTMLTableRowElement = body.insertRow()
    tr.insertCell().textContent = label
    const cell: HTMLTableCellElement = tr.insertCell()
    if (Object.hasOwn(diff, key)) {
      const change: Row = object(diff[key])
      const strong: HTMLElement = document.createElement('strong')
      strong.textContent = `${formatValue(change.before)} → ${formatValue(change.after)}`
      cell.append(strong)
    } else cell.textContent = `${formatValue(candidate[key])}（不变）`
  }
  el('config-diff').replaceChildren(table)
  const enabling: boolean = candidate.keepalive === true && object(diff.keepalive).before === false
  el('config-keepalive').classList.toggle('hidden', !enabling)
  el('config-keepalive').textContent = enabling ? `将启用只读健康检查：每 ${formatValue(candidate.keepalive_interval)} 秒检查一个可用账号；不会立即探测。请确认此变化。` : ''
}
async function previewConfigFile(): Promise<void> {
  if (transfer.applying) return
  invalidateTransfer()
  const generation: number = transfer.generation
  const file: File | undefined = el<HTMLInputElement>('config-file').files?.[0]
  el('config-diff').replaceChildren()
  el('config-keepalive').classList.add('hidden')
  el('config-error').textContent = ''
  el('config-message').textContent = file ? '正在校验文件并生成预览…' : '请选择文件以生成预览。'
  if (!file) return
  try {
    if (file.size === 0 || file.size > 16384) throw new Error('请选择非空且不超过 16 KiB 的 JSON 文件')
    const raw: string = new TextDecoder('utf-8', { fatal: true }).decode(await file.arrayBuffer())
    if (generation !== transfer.generation) return
    if (new TextEncoder().encode(raw).length > 16384) throw new Error('配置文件超过 16 KiB 限制')
    const controller: AbortController = new AbortController()
    transfer.controller = controller
    const data: Row = await configRequest('/api/config/preview', 'POST', raw, controller.signal)
    if (generation !== transfer.generation || !el<HTMLDialogElement>('config-dialog').open) return
    transfer.controller = null
    displayConfigPreview(data)
    const changed: boolean = Object.keys(object(data.diff)).length > 0
    const ticket: string = str(data.preview_id)
    if (!/^[A-Za-z0-9_-]{43}$/.test(ticket)) throw new Error('服务未返回有效预览，请重新选择文件')
    transfer.ticket = changed ? ticket : null
    el<HTMLButtonElement>('config-apply').disabled = !changed
    el('config-message').textContent = changed ? '请核对变化后确认应用。预览有效期为 5 分钟。' : '配置一致，无需应用。'
    if (changed) transfer.timer = window.setTimeout((): void => { if (generation === transfer.generation) { invalidateTransfer(); el('config-message').textContent = '预览已过期，请重新选择文件。' } }, Math.min(300, num(data.expires_in) ?? 300) * 1000)
  } catch (error: unknown) {
    if (generation !== transfer.generation) return
    invalidateTransfer()
    el<HTMLInputElement>('config-file').value = ''
    el('config-message').textContent = '未应用任何配置。请重新选择文件。'
    el('config-error').textContent = error instanceof Error ? error.message : '无法读取配置文件'
  } finally { if (generation === transfer.generation) el<HTMLInputElement>('config-file').value = '' }
}
async function applyConfigPreview(): Promise<void> {
  if (transfer.applying || !transfer.ticket) return
  const ticket: string = transfer.ticket
  const generation: number = transfer.generation
  transfer.ticket = null
  transfer.applying = true
  if (transfer.timer !== null) window.clearTimeout(transfer.timer)
  for (const id of ['config-file', 'config-close', 'config-cancel', 'config-apply']) el<HTMLInputElement>(id).disabled = true
  el('config-message').textContent = '正在应用已确认的配置…'
  el('config-error').textContent = ''
  try {
    const result: Row = await configRequest('/api/config/apply', 'POST', JSON.stringify({ preview_id: ticket, confirmed: true }))
    if (generation === transfer.generation) el<HTMLDialogElement>('config-dialog')?.close()
    await refresh()
    toast(result.changed === false ? '配置一致，无需应用' : '配置已导入并保存')
  } catch (error: unknown) {
    await refresh(false)
    if (generation !== transfer.generation) return
    el('config-message').textContent = '本次预览已失效，请重新选择文件。'
    el('config-error').textContent = error instanceof Error ? error.message : '应用失败，请重新读取设置后预览'
  } finally {
    transfer.applying = false
    if (generation === transfer.generation) for (const id of ['config-file', 'config-close', 'config-cancel']) el<HTMLInputElement>(id).disabled = false
  }
}
async function configAction(name: string): Promise<void> {
  if (name === 'config-cancel') { if (!transfer.applying) { invalidateTransfer(); el<HTMLDialogElement>('config-dialog').close() }; return }
  if (name === 'config-apply') { await applyConfigPreview(); return }
  if (state.preview) { toast('预览模式不执行配置迁移'); return }
  if (name === 'config-import') {
    if (transfer.applying) return
    invalidateTransfer()
    for (const id of ['config-file', 'config-close', 'config-cancel']) el<HTMLInputElement>(id).disabled = false
    el('config-error').textContent = ''
    el('config-message').textContent = '请选择文件以生成预览。'
    el('config-diff').replaceChildren()
    el('config-keepalive').classList.add('hidden')
    el<HTMLDialogElement>('config-dialog').showModal()
    return
  }
  try {
    const data: Row = await configRequest('/api/config/export')
    const url: string = URL.createObjectURL(new Blob([JSON.stringify(data, null, 2)], { type: 'application/json' }))
    const link: HTMLAnchorElement = document.createElement('a')
    link.href = url; link.download = 'devin-desktop-config-v1.json'; document.body.append(link); link.click(); link.remove()
    window.setTimeout((): void => URL.revokeObjectURL(url), 1000)
    toast('无凭据配置已导出')
  } catch (error: unknown) { toast(error instanceof Error ? error.message : '导出失败') }
}
function render(): void {
  invalidateTransfer()
  updateHeader()
  const content: Record<Page, () => string> = { overview, accounts, usage, connect, deploy }
  el('page').innerHTML = `<div class="page-enter">${content[state.page]()}${state.page === 'connect' ? configTransferCard() : ''}</div>`
  if (state.page === 'connect') setupTransfer()
}
function route(): void {
  const page: string = location.hash.replace('#','') || 'overview'
  state.page = Object.hasOwn(names, page) ? page as Page : 'overview'
  render()
}
async function action(button: HTMLElement): Promise<void> {
  const name: string = button.dataset.action || ''
  const id: string = button.dataset.id || ''
  if (name === 'cancel-test') { activeTest?.abort(); return }
  if (name.startsWith('config-')) { await configAction(name); return }
  if (name === 'add-account') { el<HTMLDialogElement>('account-dialog').showModal(); return }
  if (name === 'export-usage') {
    const blob: Blob = new Blob([JSON.stringify(state.usage, null, 2)], { type:'application/json' })
    const url: string = URL.createObjectURL(blob)
    const a: HTMLAnchorElement = document.createElement('a'); a.href=url; a.download='devin-usage.json'; a.click(); window.setTimeout((): void => URL.revokeObjectURL(url), 1000); return
  }
  if (name === 'remove') {
    state.pendingRemoval = id
    const account: Row = state.accounts.find((a: Row): boolean => a.id === id) || {}
    el('confirm-text').textContent = `将移除“${str(account.label, '此账号')}”的本地凭据，已有用量记录仍保留。需要使用时可再次添加。`
    el<HTMLDialogElement>('confirm-dialog').showModal(); return
  }
  try {
    if (name === 'toggle') {
      const account: Row = state.accounts.find((a: Row): boolean => a.id === id) || {}
      await api(`/api/accounts/${encodeURIComponent(id)}/toggle`, 'POST', { enabled: account.enabled === false })
      await refresh()
    }
    if (name === 'recover') {
      await api(`/api/accounts/${encodeURIComponent(id)}/recover`, 'POST', {})
      toast('已恢复该账号，将重新参与轮巡')
      await refresh()
    }
    if (name === 'probe') {
      toast('正在只读检查该账号…')
      await api(`/api/accounts/${encodeURIComponent(id)}/probe`, 'POST', {})
      toast('只读检查完成')
      await refresh()
    }
    if (name === 'workbuddy-config') {
      const token: string = el<HTMLInputElement>('wb-token').value.trim()
      if (!token) throw new Error('请输入 WorkBuddy 上游 Token')
      await api('/api/workbuddy/config', 'POST', {
        token,
        refresh_token: el<HTMLInputElement>('wb-refresh').value.trim(),
        uid: el<HTMLInputElement>('wb-uid').value.trim(),
        domain: el<HTMLInputElement>('wb-domain').value.trim(),
        models: el<HTMLInputElement>('wb-models').value.split(',').map((m: string): string => m.trim()).filter(Boolean),
        tokens: el<HTMLTextAreaElement>('wb-tokens').value.split(/[\n,]+/).map((t: string): string => t.trim()).filter(Boolean),
      })
      el<HTMLInputElement>('wb-token').value = ''
      el<HTMLInputElement>('wb-refresh').value = ''
      el<HTMLTextAreaElement>('wb-tokens').value = ''
      toast('WorkBuddy 凭据已保存到当前进程')
      await refresh()
    }
    if (name === 'workbuddy-clear') {
      await api('/api/workbuddy/clear', 'POST', {})
      toast('WorkBuddy 凭据已清除')
      await refresh()
    }
    if (name === 'create-key') {
      const label: string = el<HTMLInputElement>('key-label').value.trim()
      const rpm: number = Number(el<HTMLInputElement>('key-rpm').value)
      const models: string[] = el<HTMLInputElement>('key-models').value.split(',').map((m: string): string => m.trim()).filter(Boolean)
      const data: Row = await api('/api/keys', 'POST', { label, rpm, models })
      el('key-secret').textContent = str(data.key)
      el<HTMLDialogElement>('key-dialog').showModal()
      await refresh()
    }
    if (name === 'revoke-key') {
      if (!window.confirm('撤销后该客户端 Key 立即失效，无法恢复。继续？')) return
      await api(`/api/keys/${encodeURIComponent(id)}`, 'DELETE')
      toast('客户端 Key 已撤销')
      await refresh()
    }
    if (name === 'weight') {
      const account: Row = state.accounts.find((a: Row): boolean => a.id === id) || {}
      const input: string | null = window.prompt('调度权重 1-100（越高越常被选中）', String(num(account.weight) ?? 1))
      if (input === null) return
      const weight: number = Number(input)
      if (!Number.isInteger(weight) || weight < 1 || weight > 100) throw new Error('权重必须是 1-100 的整数')
      await api(`/api/accounts/${encodeURIComponent(id)}/weight`, 'POST', { weight })
      toast('调度权重已保存')
      await refresh()
    }
    if (name === 'oauth-start') {
      const data: Row = await api('/api/auth/start', 'POST', {})
      const url: URL = new URL(str(data.url || data.authorize_url))
      if (url.protocol !== 'https:' || url.hostname !== 'app.devin.ai') throw new Error('服务未返回可信的官网授权地址')
      activeLoginID = str(data.login_id)
      const flow: HTMLElement = el('oauth-flow')
      flow.innerHTML = `<a class="secondary" href="${esc(url.href)}" target="_blank" rel="noopener noreferrer">前往官网完成授权 ↗</a><p class="form-hint">官网回调兼容性尚未实测。完成后点击下方按钮；若官网显示登录码，可手工粘贴。</p><form id="oauth-form"><label for="oauth-code">登录码（回调已收到时留空）</label><input id="oauth-code" autocomplete="off" type="password"><button class="secondary" type="submit">完成授权</button></form>`
    }
  } catch (error: unknown) { toast(error instanceof Error ? error.message : '操作失败') }
}
document.addEventListener('click', (event: MouseEvent): void => {
  const target: Element | null = event.target instanceof Element ? event.target : null
  const close: HTMLElement | null = target?.closest<HTMLElement>('[data-close]') || null
  if (close) { el<HTMLDialogElement>(close.dataset.close || '').close(); return }
  const copy: HTMLElement | null = target?.closest<HTMLElement>('[data-copy]') || null
  if (copy) { navigator.clipboard.writeText(copy.dataset.copy || '').then((): void => toast('已复制')).catch((): void => toast('复制失败，请手动选择文本')); return }
  const protocol: HTMLElement | null = target?.closest<HTMLElement>('[data-protocol]') || null
  if (protocol) { state.protocol = protocol.dataset.protocol as Protocol; render(); return }
  const button: HTMLElement | null = target?.closest<HTMLElement>('[data-action]') || null
  if (button) void action(button)
})
document.addEventListener('submit', (event: SubmitEvent): void => {
  const form: HTMLFormElement | null = event.target instanceof HTMLFormElement ? event.target : null
  if (!form) return
  event.preventDefault()
  const submit = async (): Promise<void> => {
    const button: HTMLButtonElement | null = form.querySelector('button[type="submit"]')
    if (button) button.disabled = true
    try {
      if (form.id === 'login-form') {
        el('login-error').textContent = ''
        const input: HTMLInputElement = el<HTMLInputElement>('admin-key')
        const key: string = input.value; input.value = ''
        await api('/api/login','POST',{ key })
        state.authenticated = true; el<HTMLDialogElement>('login-dialog').close(); await refresh()
      } else if (form.id === 'account-form') {
        el('account-error').textContent = ''
        const token: HTMLTextAreaElement = el<HTMLTextAreaElement>('account-token')
        const value: string = token.value.trim(); token.value = ''
        await api('/api/accounts/import','POST',{ token:value, label:el<HTMLInputElement>('account-label').value.trim() })
        el<HTMLDialogElement>('account-dialog').close(); form.reset(); await refresh(); toast('账号已保存')
      } else if (form.id === 'confirm-form' && state.pendingRemoval) {
        await api(`/api/accounts/${encodeURIComponent(state.pendingRemoval)}`,'DELETE')
        state.pendingRemoval = null; el<HTMLDialogElement>('confirm-dialog').close(); await refresh(); toast('本地账号已移除')
      } else if (form.id === 'test-form') {
        activeTest?.abort()
        const controller: AbortController = new AbortController()
        activeTest = controller
        el('test-cancel').classList.remove('hidden')
        el('test-result').textContent = '正在等待模型回复…'
        try {
          const result: Row = await api('/api/test','POST',{ protocol:state.protocol === 'anthropic' ? 'messages' : state.protocol, model:el<HTMLSelectElement>('test-model').value, prompt:el<HTMLTextAreaElement>('test-prompt').value }, controller.signal)
          el('test-result').textContent = str(result.text || result.output_text || result.reply, JSON.stringify(result,null,2))
          await refresh(false)
        } catch (error: unknown) {
          if (controller.signal.aborted) { el('test-result').textContent = '已取消测试请求'; toast('已取消') }
          else throw error
        } finally {
          if (activeTest === controller) activeTest = null
          el('test-cancel').classList.add('hidden')
        }
      } else if (form.id === 'oauth-form' && activeLoginID) {
        const input: HTMLInputElement = el<HTMLInputElement>('oauth-code')
        const data: Row = { login_id:activeLoginID }
        if (input.value.trim()) data.code = input.value.trim()
        input.value = ''
        await api('/api/auth/complete','POST',data)
        activeLoginID = null; await refresh(); toast('账号授权已保存')
      } else if (form.id === 'settings-form') {
        const data: Row = { default_model:el<HTMLInputElement>('setting-model').value.trim(), timeout:Number(el<HTMLInputElement>('setting-timeout').value), idle_timeout:Number(el<HTMLInputElement>('setting-idle').value), keepalive:el<HTMLSelectElement>('setting-keepalive').value === 'true', keepalive_interval:Number(el<HTMLInputElement>('setting-interval').value), allow_anonymous_local:el<HTMLSelectElement>('setting-anon').value === 'true', allow_stateless_token:el<HTMLSelectElement>('setting-stateless').value === 'true', streaming:el<HTMLSelectElement>('setting-streaming').value }
        await api('/api/settings','PATCH',data); toast('配置已保存'); await refresh()
      }
    } catch (error: unknown) {
      const message: string = error instanceof Error ? error.message : '请求失败'
      if (form.id === 'login-form') el('login-error').textContent = message
      else if (form.id === 'account-form') el('account-error').textContent = message
      else if (form.id === 'test-form') el('test-result').textContent = message
      else toast(message)
    } finally { if (button) button.disabled = false }
  }
  void submit()
})
el('refresh').addEventListener('click', (): void => { void refresh() })
el('logout').addEventListener('click', (): void => { void api('/api/logout','POST',{}).then((): void => { state.authenticated=false; state.accounts=[]; state.usage={}; render(); showLogin() }).catch((e: unknown): void => toast(e instanceof Error ? e.message : '退出失败')) })
window.addEventListener('hashchange', route)
function previewData(): void {
  state.authenticated = true; state.connected = true
  state.status = { version:'3.0 · preview', mode:'standalone', endpoint:'http://127.0.0.1:8789/v1', keepalive:true }
  state.settings = { mode:'standalone', keepalive_enabled:true }
  state.accounts = [
    {id:'preview-account-01',label:'个人工作区',status:'healthy',enabled:true,inflight:1,last_checked:Date.now()-15000},
    {id:'preview-account-02',label:'开发测试',status:'healthy',enabled:true,inflight:0,last_checked:Date.now()-45000},
    {id:'preview-account-03',label:'备用账号',status:'cooling',enabled:true,inflight:0,last_checked:Date.now()-90000}
  ]
  const today: Date = new Date()
  const midnight: number = Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), today.getUTCDate())
  const daily: Row[] = [[42000,18000,20,0],[86000,26000,30,1],[65000,21000,25,1],[145000,43000,45,1],[122000,37000,40,1],[184000,51000,54,1],[342420,66140,70,2]].map(([input,output,requests,unknown]: number[], index: number): Row => ({date:new Date(midnight - (6-index)*86400000).toISOString().slice(0,10),prompt_tokens:input,output_tokens:output,total_tokens:input+output,requests,unknown_prompt_requests:unknown,unknown_total_requests:unknown}))
  state.usage = { totals:{requests:284,total_tokens:1248560,prompt_tokens:986420,output_tokens:262140,failed:3,unknown_prompt_requests:7,unknown_total_requests:7}, day_timezone:'UTC', daily, by_model:[{model:'swe-2-flash-medium',requests:221,prompt_tokens:782000,output_tokens:218000,unknown_total_requests:4},{model:'swe-2-high-lightning',requests:63,prompt_tokens:204420,output_tokens:44140,unknown_total_requests:3}], by_account:[],recent:[] }
  el('preview-banner').classList.remove('hidden')
}
async function boot(): Promise<void> {
  if (state.preview) { previewData(); route(); return }
  route()
  try {
    const session: Row = await api('/api/session')
    state.authenticated = session.authenticated === true
    if (state.authenticated) await refresh(); else showLogin()
  } catch { showLogin() }
}
void boot()
window.setInterval((): void => { if (!document.hidden && state.authenticated && !state.preview && !el<HTMLDialogElement>('account-dialog').open && state.page !== 'connect') void refresh() }, 30000)
