/**
 * dsh-guard-panel — host half.
 *
 * The panel is a thin, honest window onto the guard CLI: it never reads the backup
 * directory itself and never owns the restore logic. Everything goes through
 * `dsh-guard backup … --json`, so permissions, paths and the restore path live in
 * exactly one place (the outside tool that survives a dead harness).
 *
 * Two things worth knowing about this half:
 *  - the CLI is spawned with an argv array, never a shell string: `id` comes from
 *    the query string, so a shell would turn it into an injection.
 *  - an `id` that starts with `-` is refused, otherwise it would be read as a flag.
 */
import { execFile } from 'node:child_process'
import { existsSync, statSync } from 'node:fs'
import { homedir } from 'node:os'
import { delimiter, join } from 'node:path'

export const name = 'dsh-guard-panel'

/** Only the HTTP surface is ours; no tools, no prompt, no model. */
export const inject = ['webServer']

const PREFIX = '/dsh-guard'
const KNOWN_ROUTES = new Set(['/snapshots', '/create', '/delete', '/verify', '/restore', '/config', '/reveal'])
/** 每个路由允许的方法；config 既读又写。 */
const METHODS = { '/snapshots': ['GET'], '/config': ['GET', 'POST'], '/reveal': ['POST'] }
const DEFAULT_TIMEOUT_MS = 30000
const MAX_OUTPUT_BYTES = 32 * 1024 * 1024

/** Test knob: the 30 s budget cannot be waited out inside a unit test. */
function timeoutMs() {
  const raw = process.env.DSH_GUARD_PANEL_TIMEOUT_MS
  const parsed = raw === undefined ? Number.NaN : Number.parseInt(raw, 10)
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : DEFAULT_TIMEOUT_MS
}

/** A file we are allowed to execute (on win32 the mode bits mean nothing). */
function executableAt(path) {
  try {
    if (!existsSync(path)) return false
    const info = statSync(path)
    if (!info.isFile()) return false
    if (process.platform === 'win32') return true
    return (info.mode & 0o111) !== 0
  } catch {
    return false
  }
}

/**
 * Where the CLI is, following the documented order: DSH_GUARD_BIN, then
 * ~/.local/bin/dsh-guard, then the first `dsh-guard` on PATH. Returns null when
 * there is none — the caller turns that into 503, not into an exception.
 */
export function resolveBin() {
  const override = (process.env.DSH_GUARD_BIN ?? '').trim()
  if (override.length > 0) return executableAt(override) ? override : null

  const local = join(homedir(), '.local', 'bin', 'dsh-guard')
  if (executableAt(local)) return local

  const path = process.env.PATH ?? ''
  for (const dir of path.split(delimiter)) {
    if (dir.trim().length === 0) continue
    const candidate = join(dir, 'dsh-guard')
    if (executableAt(candidate)) return candidate
  }
  return null
}

/**
 * Run the CLI once. Never rejects: spawn failures, timeouts and non-zero exits all
 * come back as data, because every one of them is a normal thing a panel shows.
 */
function runCli(bin, args) {
  return new Promise((resolve) => {
    execFile(bin, args, { timeout: timeoutMs(), maxBuffer: MAX_OUTPUT_BYTES, windowsHide: true }, (error, stdout, stderr) => {
      const out = String(stdout ?? '')
      const err = String(stderr ?? '')
      if (error === null || error === undefined) {
        resolve({ code: 0, stdout: out, stderr: err, message: '' })
        return
      }
      resolve({
        code: typeof error.code === 'number' ? error.code : null,
        timedOut: error.killed === true || error.signal === 'SIGTERM' || error.code === 'ETIMEDOUT',
        missing: error.code === 'ENOENT' || error.code === 'EACCES',
        stdout: out,
        stderr: err,
        message: String(error.message ?? error)
      })
    })
  })
}

/** JSON on stdout only; human chatter is allowed on stderr and stays out of the way. */
function parseJson(text) {
  const trimmed = text.trim()
  if (trimmed.length === 0) return { parsed: null, error: 'CLI 没有输出 JSON' }
  try {
    return { parsed: JSON.parse(trimmed), error: '' }
  } catch {
    return { parsed: null, error: 'CLI 输出不是 JSON' }
  }
}

/** `list` may answer with an array or wrap it under one of the usual keys. */
function snapshotsOf(parsed) {
  if (Array.isArray(parsed)) return parsed
  if (parsed !== null && typeof parsed === 'object') {
    for (const key of ['snapshots', 'list', 'items', 'backups']) {
      if (Array.isArray(parsed[key])) return parsed[key]
    }
  }
  return []
}

function sendJson(res, status, body) {
  let text
  try {
    text = JSON.stringify(body)
  } catch {
    text = JSON.stringify({ ok: false, error: '响应无法序列化' })
    status = 500
  }
  try {
    res.writeHead(status, {
      'content-type': 'application/json; charset=utf-8',
      'cache-control': 'no-store'
    })
    res.end(text)
  } catch {
    /* 客户端已经断开：没有谁需要这条响应 */
  }
}

/** Reject ids that are empty or that would be parsed as a flag by the CLI. */
function readId(url) {
  const id = (url.searchParams.get('id') ?? '').trim()
  if (id.length === 0) return { id: '', error: 'id is required' }
  if (id.startsWith('-')) return { id: '', error: 'id 不能以 - 开头' }
  if (id.length > 256) return { id: '', error: 'id 太长' }
  return { id, error: '' }
}

/**
 * Classify one CLI run into either an HTTP answer or the parsed JSON.
 *  - missing CLI  → 503
 *  - timeout      → 504
 *  - unparseable  → 500 (a broken CLI must not take the panel down with it)
 *  - ok:false     → 500 with the CLI's own message
 *  - 0            → parsed JSON
 *  - 2 / 3        → 400 / 404 (usage / not found), still with the CLI's own error
 *  - anything else→ 500
 */
function classifyCli(run) {
  if (run.missing) return { answer: [503, { ok: false, error: 'dsh-guard 未安装' }] }
  if (run.timedOut) return { answer: [504, { ok: false, error: 'dsh-guard 超时（' + String(timeoutMs()) + ' ms）' }] }

  const { parsed, error } = parseJson(run.stdout)
  if (parsed === null) {
    const detail = run.stderr.trim().length > 0 ? run.stderr.trim().slice(0, 500) : run.message.slice(0, 500)
    return { answer: [500, { ok: false, error, detail, exitCode: run.code }] }
  }
  if (run.code === 0) {
    if (parsed !== null && typeof parsed === 'object' && parsed.ok === false) {
      return { answer: [500, { ok: false, error: String(parsed.error ?? 'CLI 报告失败'), result: parsed }] }
    }
    return { parsed }
  }

  const message = parsed !== null && typeof parsed === 'object' && typeof parsed.error === 'string'
    ? parsed.error
    : run.stderr.trim().slice(0, 500) || 'CLI 退出码 ' + String(run.code)
  return { answer: [run.code === 2 ? 400 : run.code === 3 ? 404 : 500, { ok: false, error: message, result: parsed, exitCode: run.code }] }
}

function sendAnswer(res, outcome) {
  const [status, body] = outcome.answer
  return sendJson(res, status, body)
}

/** Everything except `list`, whose success shape is `snapshots` rather than `result`. */
function replyFromCli(res, run) {
  const outcome = classifyCli(run)
  if (outcome.answer !== undefined) return sendAnswer(res, outcome)
  return sendJson(res, 200, { ok: true, result: outcome.parsed })
}

/** POST /create?reason=… — reason is a free-text label, default `manual`. */
async function createSnapshot(res, url, bin) {
  const raw = (url.searchParams.get('reason') ?? '').trim()
  const reason = raw.length === 0 ? 'manual' : raw.slice(0, 64)
  const run = await runCli(bin, ['backup', 'create', '--reason', reason, '--json'])
  return replyFromCli(res, run)
}

async function listSnapshots(res, bin) {
  const outcome = classifyCli(await runCli(bin, ['backup', 'list', '--json']))
  if (outcome.answer !== undefined) return sendAnswer(res, outcome)
  return sendJson(res, 200, { ok: true, snapshots: snapshotsOf(outcome.parsed) })
}

/**
 * POST /restore?id=…&dryRun=1        → `backup restore <id> --dry-run --json`
 * POST /restore?id=…&yes=1           → `backup restore <id> --yes --json`
 * Neither flag → 400. Restore writes to disk, so it must never happen because a
 * request was well-formed: the caller has to name the mode it wants.
 */
async function restoreSnapshot(res, url, bin) {
  const { id, error } = readId(url)
  if (error.length > 0) return sendJson(res, 400, { ok: false, error })

  const dryRun = url.searchParams.get('dryRun') === '1'
  const yes = url.searchParams.get('yes') === '1'
  if (!dryRun && !yes) {
    return sendJson(res, 400, { ok: false, error: '恢复需要 &dryRun=1（预览）或 &yes=1（执行），两者都没有就不动' })
  }
  if (dryRun && yes) {
    return sendJson(res, 400, { ok: false, error: 'dryRun 与 yes 不能同时给' })
  }
  const run = await runCli(bin, ['backup', 'restore', id, dryRun ? '--dry-run' : '--yes', '--json'])
  return replyFromCli(res, run)
}

async function deleteSnapshot(res, url, bin) {
  const { id, error } = readId(url)
  if (error.length > 0) return sendJson(res, 400, { ok: false, error })
  const run = await runCli(bin, ['backup', 'delete', id, '--json'])
  return replyFromCli(res, run)
}

async function verifySnapshot(res, url, bin) {
  const { id, error } = readId(url)
  if (error.length > 0) return sendJson(res, 400, { ok: false, error })
  const run = await runCli(bin, ['backup', 'verify', id, '--json'])
  return replyFromCli(res, run)
}

/** GET /config — 备份存在哪、要不要把登录凭据放进快照。 */
async function readConfig(res, bin) {
  const run = await runCli(bin, ['backup', 'config', '--json'])
  const outcome = classifyCli(run)
  if (outcome.answer !== undefined) return sendAnswer(res, outcome)
  return sendJson(res, 200, { ok: true, config: outcome.parsed })
}

/** POST /config?backupRoot=…&includeSecrets=0|1 */
async function writeConfig(res, url, bin) {
  const args = ['backup', 'config', '--json']
  const root = url.searchParams.get('backupRoot')
  if (root !== null && root.trim().length > 0) {
    if (root.length > 4096) return sendJson(res, 400, { ok: false, error: '路径太长' })
    args.push('--root', root.trim())
  }
  const secrets = url.searchParams.get('includeSecrets')
  if (secrets !== null) {
    if (secrets !== '0' && secrets !== '1') return sendJson(res, 400, { ok: false, error: 'includeSecrets 只能是 0 或 1' })
    args.push('--secrets', secrets)
  }
  if (args.length === 2) return sendJson(res, 400, { ok: false, error: '没有要改的东西' })
  const run = await runCli(bin, args)
  const outcome = classifyCli(run)
  if (outcome.answer !== undefined) return sendAnswer(res, outcome)
  return sendJson(res, 200, { ok: true, config: outcome.parsed })
}

/** POST /reveal[?id=] — 在文件管理器里打开备份根目录或某一张。 */
async function revealFolder(res, url, bin) {
  const raw = (url.searchParams.get('id') ?? '').trim()
  if (raw.length > 256) return sendJson(res, 400, { ok: false, error: 'id 太长' })
  if (raw.startsWith('-') || raw.includes('/') || raw.includes('\\') || raw === '.' || raw === '..') {
    return sendJson(res, 400, { ok: false, error: 'id 不合法' })
  }
  const run = await runCli(bin, raw.length === 0 ? ['backup', 'reveal'] : ['backup', 'reveal', raw])
  const outcome = classifyCli(run)
  if (outcome.answer !== undefined) return sendAnswer(res, outcome)
  return sendJson(res, 200, { ok: true, opened: outcome.parsed && outcome.parsed.opened ? outcome.parsed.opened : '' })
}

/** The whole HTTP surface. Exported so the test can drive it without a harness. */
export async function handle(req, res) {
  let url
  try {
    url = new URL(String(req.url ?? '/'), 'http://local')
  } catch {
    return sendJson(res, 400, { ok: false, error: 'bad request url' })
  }

  const path = url.pathname
  const route = path === PREFIX ? '/' : path.startsWith(PREFIX + '/') ? path.slice(PREFIX.length) : ''
  if (!KNOWN_ROUTES.has(route)) return sendJson(res, 404, { ok: false, error: 'not found' })

  const method = String(req.method ?? 'GET').toUpperCase()
  const allowed = METHODS[route] ?? ['POST']
  if (!allowed.includes(method)) {
    try { res.setHeader('allow', allowed.join(', ')) } catch { /* 响应对象不完整也无所谓 */ }
    return sendJson(res, 405, { ok: false, error: method + ' 不支持，应该用 ' + allowed.join(' 或 ') })
  }

  // Availability is decided here, once, so every route answers the same way.
  const bin = resolveBin()
  if (bin === null) return sendJson(res, 503, { ok: false, error: 'dsh-guard 未安装' })

  try {
    switch (route) {
      case '/snapshots': return await listSnapshots(res, bin)
      case '/create': return await createSnapshot(res, url, bin)
      case '/delete': return await deleteSnapshot(res, url, bin)
      case '/verify': return await verifySnapshot(res, url, bin)
      case '/restore': return await restoreSnapshot(res, url, bin)
      case '/config': return method === 'GET' ? await readConfig(res, bin) : await writeConfig(res, url, bin)
      case '/reveal': return await revealFolder(res, url, bin)
      default: return sendJson(res, 404, { ok: false, error: 'not found' })
    }
  } catch (error) {
    // execFile itself never throws here; this is the last net for anything else.
    return sendJson(res, 500, { ok: false, error: String(error?.message ?? error) })
  }
}

export function apply(ctx) {
  const register = () => ctx.webServer.register({ kind: 'prefix', path: PREFIX, handler: handle })
  // `effect` is what the harness uses to tear the route down again; a plain ctx
  // (tests, older hosts) still gets the route.
  if (typeof ctx.effect === 'function') {
    ctx.effect(register, 'dsh-guard-panel.routes')
    return
  }
  register()
}
