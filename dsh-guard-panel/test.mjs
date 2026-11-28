#!/usr/bin/env node
/**
 * dsh-guard-panel 的测试。零依赖，`node test.mjs` 就行。
 *
 * 两半分别验：
 *  - index.js：用假 ctx 装上路由，再用一个 stub CLI（临时目录里的 sh 脚本）验证
 *    "面板只通过 CLI 说话"这件事本身——参数怎么传、失败怎么映射成状态码。
 *  - client.js：`node --check` 过语法，再用极简 React 桩渲染一次，确认它不抛错；
 *    把 fetch 打桩成拒绝 / 503，确认它走的是提示而不是崩溃，且没有未处理的 rejection。
 *
 * 全部在 mkdtemp 里跑，不碰 ~/.dsh、不联网。
 */
import { spawnSync } from 'node:child_process'
import { chmodSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const HERE = fileURLToPath(new URL('.', import.meta.url))
const CLIENT = join(HERE, 'client.js')
const INDEX = join(HERE, 'index.js')

const results = []
function check(name, condition, detail) {
  results.push({ ok: condition === true, name, detail: detail === undefined ? '' : String(detail) })
}

// ── 沙箱：stub CLI + 参数日志 ────────────────────────────────────────────────
const box = mkdtempSync(join(tmpdir(), 'dsh-guard-panel-test-'))
const stub = join(box, 'dsh-guard')
const stubLog = join(box, 'args.log')
const stubOut = join(box, 'stdout.json')

writeFileSync(stub, [
  '#!/bin/sh',
  '# stub CLI：参数写进日志，stdout 从文件 cat，行为由环境变量摆布。',
  'if [ -n "$STUB_LOG" ]; then',
  '  : > "$STUB_LOG"',
  '  for one in "$@"; do printf "%s\\n" "$one" >> "$STUB_LOG"; done',
  'fi',
  'if [ -n "$STUB_SLEEP" ]; then sleep "$STUB_SLEEP"; fi',
  'if [ -n "$STUB_OUT" ] && [ -f "$STUB_OUT" ]; then cat "$STUB_OUT"; fi',
  'exit "${STUB_EXIT:-0}"',
  ''
].join('\n'))
chmodSync(stub, 0o755)

const ENV_KEYS = ['DSH_GUARD_BIN', 'STUB_LOG', 'STUB_OUT', 'STUB_EXIT', 'STUB_SLEEP', 'DSH_GUARD_PANEL_TIMEOUT_MS']
const savedEnv = {}
for (const key of ENV_KEYS) savedEnv[key] = process.env[key]

function configure(options) {
  const opts = options ?? {}
  process.env.DSH_GUARD_BIN = 'DSH_GUARD_BIN' in opts ? opts.DSH_GUARD_BIN : stub
  process.env.STUB_LOG = stubLog
  process.env.STUB_OUT = stubOut
  if ('exit' in opts) process.env.STUB_EXIT = String(opts.exit)
  else delete process.env.STUB_EXIT
  if ('sleep' in opts) process.env.STUB_SLEEP = String(opts.sleep)
  else delete process.env.STUB_SLEEP
  if ('timeoutMs' in opts) process.env.DSH_GUARD_PANEL_TIMEOUT_MS = String(opts.timeoutMs)
  else delete process.env.DSH_GUARD_PANEL_TIMEOUT_MS
  writeFileSync(stubOut, (opts.stdout ?? '{"ok":true}') + '\n')
  writeFileSync(stubLog, '')
}

// ── 假 ctx / 假 req-res ──────────────────────────────────────────────────────
function fakeCtx() {
  const captured = { routes: [] }
  const ctx = {
    tools: { listTools: () => [], register: () => () => {} },
    systemPrompt: { context: () => () => {} },
    webServer: {
      register(route) {
        captured.routes.push(route)
        return () => {}
      }
    },
    effect(fn) { return fn() }
  }
  return { ctx, captured }
}

function fakeRes() {
  const res = { status: 0, headers: {}, text: '' }
  res.setHeader = (key, value) => { res.headers[String(key).toLowerCase()] = value }
  res.writeHead = (status, headers) => {
    res.status = status
    for (const [key, value] of Object.entries(headers ?? {})) res.headers[String(key).toLowerCase()] = value
    return res
  }
  res.end = (text) => { res.text = String(text ?? '') }
  return res
}

async function call(route, method, url) {
  const res = fakeRes()
  await route.handler({ method, url, headers: { host: 'local' } }, res)
  let body = null
  try { body = JSON.parse(res.text) } catch { body = null }
  return { status: res.status, headers: res.headers, text: res.text, body }
}

function cliArgs() {
  if (!existsSync(stubLog)) return []
  return readFileSync(stubLog, 'utf8').split('\n').filter((line) => line.length > 0)
}

function same(list, expected) {
  return list.length === expected.length && list.every((one, index) => one === expected[index])
}

// ── 服务端 ───────────────────────────────────────────────────────────────────
const plugin = await import(pathToFileURL(INDEX).href)
const { ctx, captured } = fakeCtx()
plugin.apply(ctx)
const route = captured.routes[0]

check('index.js 导出 name', plugin.name === 'dsh-guard-panel', plugin.name)
check('index.js 导出 inject', Array.isArray(plugin.inject) && plugin.inject.includes('webServer'), JSON.stringify(plugin.inject))
check('index.js 导出 apply', typeof plugin.apply === 'function')
check('注册了前缀路由 /dsh-guard', route !== undefined && route.kind === 'prefix' && route.path === '/dsh-guard', route === undefined ? 'no route' : route.kind + ' ' + route.path)
check('路由有 handler', typeof route?.handler === 'function')

if (route === undefined) {
  console.error('没有注册路由，后续用例无法进行')
  process.exit(1)
}

{
  configure({ stdout: JSON.stringify({ ok: true, snapshots: [{ id: '20261128-221500-manual', createdAt: '2026-11-28T22:15:00+08:00', reason: 'manual', bytes: 102160552, files: 731, status: 'ok', containsSecrets: true }] }) })
  const answer = await call(route, 'GET', '/dsh-guard/snapshots')
  check('GET snapshots → 200', answer.status === 200, answer.status)
  check('GET snapshots 的 content-type', String(answer.headers['content-type'] ?? '').includes('application/json; charset=utf-8'), answer.headers['content-type'])
  check('GET snapshots → ok + 数组', answer.body?.ok === true && Array.isArray(answer.body.snapshots) && answer.body.snapshots.length === 1, answer.text.slice(0, 120))
  check('GET snapshots 转发 list --json', same(cliArgs(), ['backup', 'list', '--json']), JSON.stringify(cliArgs()))
}
{
  configure({ stdout: JSON.stringify([{ id: 'a' }, { id: 'b' }]) })
  const answer = await call(route, 'GET', '/dsh-guard/snapshots')
  check('list 直接回数组也包成 snapshots', answer.status === 200 && answer.body?.snapshots?.length === 2, answer.text.slice(0, 120))
}
{
  configure({ stdout: JSON.stringify({ ok: true, id: '20261128-223000-manual' }) })
  const answer = await call(route, 'POST', '/dsh-guard/create')
  check('POST create 默认 reason=manual → 200', answer.status === 200 && answer.body?.ok === true, answer.text.slice(0, 120))
  check('create 默认参数正确', same(cliArgs(), ['backup', 'create', '--reason', 'manual', '--json']), JSON.stringify(cliArgs()))
}
{
  configure({ stdout: JSON.stringify({ ok: true, id: 'x' }) })
  await call(route, 'POST', '/dsh-guard/create?reason=pre-upgrade')
  check('create 转发 reason', same(cliArgs(), ['backup', 'create', '--reason', 'pre-upgrade', '--json']), JSON.stringify(cliArgs()))
}
{
  configure({ stdout: JSON.stringify({ ok: true }) })
  const answer = await call(route, 'POST', '/dsh-guard/delete?id=20261128-221500-manual')
  check('POST delete → 200', answer.status === 200 && answer.body?.ok === true, answer.text.slice(0, 120))
  check('delete 参数正确', same(cliArgs(), ['backup', 'delete', '20261128-221500-manual', '--json']), JSON.stringify(cliArgs()))
}
{
  configure({ stdout: JSON.stringify({ ok: true, status: 'ok' }) })
  const answer = await call(route, 'POST', '/dsh-guard/verify?id=20261128-221500-manual')
  check('POST verify → 200', answer.status === 200, answer.status)
  check('verify 参数正确', same(cliArgs(), ['backup', 'verify', '20261128-221500-manual', '--json']), JSON.stringify(cliArgs()))
}
{
  configure({ stdout: JSON.stringify({ ok: true, files: 3 }) })
  const answer = await call(route, 'POST', '/dsh-guard/restore?id=20261128-221500-manual')
  check('restore 不带 dryRun/yes → 400', answer.status === 400 && answer.body?.ok === false, answer.text.slice(0, 160))
  check('restore 被拒时没调 CLI', cliArgs().length === 0, JSON.stringify(cliArgs()))
}
{
  configure({ stdout: JSON.stringify({ ok: true, dryRun: true, files: 3, diff: ['a', 'b', 'c'] }) })
  const answer = await call(route, 'POST', '/dsh-guard/restore?id=20261128-221500-manual&dryRun=1')
  check('restore dryRun → 200', answer.status === 200 && answer.body?.ok === true, answer.text.slice(0, 120))
  check('restore dryRun 参数正确', same(cliArgs(), ['backup', 'restore', '20261128-221500-manual', '--dry-run', '--json']), JSON.stringify(cliArgs()))
}
{
  configure({ stdout: JSON.stringify({ ok: true }) })
  const answer = await call(route, 'POST', '/dsh-guard/restore?id=20261128-221500-manual&yes=1')
  check('restore yes → 200', answer.status === 200, answer.status)
  check('restore yes 参数正确', same(cliArgs(), ['backup', 'restore', '20261128-221500-manual', '--yes', '--json']), JSON.stringify(cliArgs()))
}
{
  configure({ stdout: '{"ok":true}' })
  const answer = await call(route, 'POST', '/dsh-guard/restore?id=20261128-221500-manual&yes=1&dryRun=1')
  check('restore 同时给 dryRun 与 yes → 400', answer.status === 400, answer.text.slice(0, 120))
}
{
  configure({ stdout: '{"ok":true}' })
  const answer = await call(route, 'POST', '/dsh-guard/restore?id=-rf')
  check('id 以 - 开头 → 400', answer.status === 400, answer.text.slice(0, 120))
  check('坏 id 不调 CLI', cliArgs().length === 0, JSON.stringify(cliArgs()))
}
{
  configure({ stdout: '{"ok":true}' })
  const answer = await call(route, 'POST', '/dsh-guard/delete')
  check('缺 id → 400', answer.status === 400, answer.text.slice(0, 120))
}
{
  configure({ DSH_GUARD_BIN: join(box, 'no-such-dsh-guard') })
  const answer = await call(route, 'GET', '/dsh-guard/snapshots')
  check('CLI 不存在 → 503', answer.status === 503, answer.status)
  check('503 的 body', answer.body?.error === 'dsh-guard 未安装', answer.text.slice(0, 160))
}
{
  configure({ DSH_GUARD_BIN: join(box, 'no-such-dsh-guard') })
  const answer = await call(route, 'POST', '/dsh-guard/create')
  check('CLI 不存在时 create 也 503', answer.status === 503, answer.status)
}
{
  configure({ stdout: 'not json at all', exit: 0 })
  const answer = await call(route, 'GET', '/dsh-guard/snapshots')
  check('CLI 输出非 JSON → 500（不是崩）', answer.status === 500 && answer.body?.ok === false, answer.text.slice(0, 160))
}
{
  configure({ stdout: '{"ok":false,"error":"boom"}', exit: 1 })
  const answer = await call(route, 'POST', '/dsh-guard/verify?id=abc')
  check('CLI 退出码 1 → 500 且带 CLI 的 error', answer.status === 500 && answer.body?.error === 'boom', answer.text.slice(0, 160))
}
{
  configure({ stdout: '{"ok":false,"error":"no such snapshot"}', exit: 3 })
  const answer = await call(route, 'POST', '/dsh-guard/delete?id=abc')
  check('CLI 退出码 3 → 404', answer.status === 404, answer.status)
}
{
  configure({ stdout: '{"ok":true}', sleep: 2, timeoutMs: 300 })
  const answer = await call(route, 'GET', '/dsh-guard/snapshots')
  check('CLI 超时 → 504', answer.status === 504, answer.status + ' ' + answer.text.slice(0, 120))
}
{
  configure({ stdout: '{"ok":true}' })
  const answer = await call(route, 'GET', '/dsh-guard/delete')
  check('方法不匹配 → 405', answer.status === 405, answer.status)
}
{
  configure({ stdout: '{"ok":true}' })
  const answer = await call(route, 'POST', '/dsh-guard/nope')
  check('未知子路由 → 404', answer.status === 404, answer.status)
}

// ── 客户端 ───────────────────────────────────────────────────────────────────
{
  const checked = spawnSync(process.execPath, ['--check', CLIENT], { encoding: 'utf8' })
  check('node --check client.js', checked.status === 0, (checked.stderr ?? '').trim().slice(0, 300))
}
{
  const checked = spawnSync(process.execPath, ['--check', INDEX], { encoding: 'utf8' })
  check('node --check index.js', checked.status === 0, (checked.stderr ?? '').trim().slice(0, 300))
}

// 极简 React 桩：createElement 返回普通对象，hook 只记录 setter 收到什么。
function makeReact() {
  const state = []
  const effects = []
  class Component {
    constructor(props) { this.props = props ?? {}; this.state = {} }
    setState(next) {
      const value = typeof next === 'function' ? next(this.state) : next
      this.state = { ...(this.state ?? {}), ...(value ?? {}) }
    }
  }
  const React = {
    Component,
    Fragment: 'Fragment',
    createElement(type, props, ...children) {
      const merged = { ...(props ?? {}) }
      if (children.length === 1) merged.children = children[0]
      else if (children.length > 1) merged.children = children
      return { type, props: merged }
    },
    useState(initial) {
      const index = state.length
      state.push({ initial, calls: [] })
      return [typeof initial === 'function' ? initial() : initial, (value) => { state[index].calls.push(value) }]
    },
    useEffect(fn) { effects.push(fn) }
  }
  return { React, state, effects }
}

let loadSeq = 0
/**
 * 加载一次 client.js。options.localeModule 冒充宿主
 * `@deepseek-ai/dsh-client-locale`（传 null = 模块不存在）。
 */
async function loadClient(react, options = {}) {
  loadSeq += 1
  const loaded = []
  const localeModule = options.localeModule ?? null
  globalThis.window = globalThis.window ?? {}
  globalThis.window.__ModuleLoader__ = { load(entry) { loaded.push(entry) } }
  await import(pathToFileURL(CLIENT).href + '?v=' + String(loadSeq))
  const entry = loaded[0]
  if (entry === undefined) throw new Error('client.js 没有调用 __ModuleLoader__.load')
  const exported = entry.factory(function requireModule(id) {
    if (id === 'react') return react
    if (id === '@deepseek-ai/dsh-client-locale' && localeModule !== null) return localeModule
    throw new Error('unexpected require: ' + id)
  })
  return { entry, exported }
}

function textOf(node, sink) {
  const out = sink ?? []
  if (node === null || node === undefined) return out
  if (typeof node === 'string') { out.push(node); return out }
  if (typeof node === 'number') { out.push(String(node)); return out }
  if (Array.isArray(node)) { for (const one of node) textOf(one, out); return out }
  if (typeof node === 'object' && 'props' in node) {
    // 函数组件（ErrorBox 之类）在这里被真的调用一次，才能看到它画了什么。
    if (typeof node.type === 'function') {
      try { textOf(node.type(node.props), out) } catch { /* 组件自己抛错不是这个桩的事 */ }
      return out
    }
    textOf(node.props?.children, out)
  }
  return out
}

/** 在渲染树里找第一个「可点击且文字里带 needle」的宿主元素。 */
function findClickable(node, needle) {
  const found = []
  const walk = (n) => {
    if (n === null || typeof n !== 'object') return
    if (Array.isArray(n)) { for (const one of n) walk(one); return }
    if (!('props' in n)) return
    if (typeof n.type === 'function') { try { walk(n.type(n.props)) } catch { /* 跳过 */ } return }
    if (typeof n.props.onClick === 'function' && textOf(n).join(' ').includes(needle)) found.push(n)
    walk(n.props?.children)
  }
  walk(node)
  return found[0]
}

/** 找到所有满足条件的宿主元素。 */
function findAll(node, predicate) {
  const found = []
  const walk = (n) => {
    if (n === null || typeof n !== 'object') return
    if (Array.isArray(n)) { for (const one of n) walk(one); return }
    if (!('props' in n)) return
    if (typeof n.type === 'function') { try { walk(n.type(n.props)) } catch { /* 跳过 */ } return }
    if (predicate(n)) found.push(n)
    walk(n.props?.children)
  }
  walk(node)
  return found
}

/** 按按钮文字精确找按钮。 */
function findButton(node, label) {
  const found = []
  const walk = (n) => {
    if (n === null || typeof n !== 'object') return
    if (Array.isArray(n)) { for (const one of n) walk(one); return }
    if (!('props' in n)) return
    if (typeof n.type === 'function') { try { walk(n.type(n.props)) } catch { /* 跳过 */ } return }
    if (n.type === 'button' && textOf(n).join(' ').trim() === label) found.push(n)
    walk(n.props?.children)
  }
  walk(node)
  return found[0]
}

/** 会真的把 setState 落地的 React 桩：用来点按钮看状态走不走。 */
function makeLiveReact() {
  const slots = []
  const mounted = new Set()
  const pending = []
  let hook = 0
  const React = {
    Component: class { constructor(props) { this.props = props ?? {}; this.state = {} } },
    Fragment: 'Fragment',
    createElement(type, props, ...children) {
      const merged = { ...(props ?? {}) }
      if (children.length === 1) merged.children = children[0]
      else if (children.length > 1) merged.children = children
      return { type, props: merged }
    },
    useState(initial) {
      const index = hook++
      if (!(index in slots)) slots[index] = typeof initial === 'function' ? initial() : initial
      return [slots[index], (value) => { slots[index] = typeof value === 'function' ? value(slots[index]) : value }]
    },
    useEffect(fn) {
      const index = hook++
      if (mounted.has(index)) return
      mounted.add(index)
      pending.push(fn)
    }
  }
  return { React, begin() { hook = 0; return pending.splice(0) } }
}

const realFetch = globalThis.fetch
const tick = () => new Promise((resolve) => setTimeout(resolve, 30))

// ── 浏览器语言桩：面板语言由 navigator.language 决定 ─────────────────────────
const navigatorDescriptor = Object.getOwnPropertyDescriptor(globalThis, 'navigator')
function setBrowserLocale(language, extra) {
  const fake = { language, languages: [language] }
  for (const [key, value] of Object.entries(extra ?? {})) fake[key] = value
  Object.defineProperty(globalThis, 'navigator', { value: fake, configurable: true, writable: true })
  return fake
}
function resetBrowserLocale() {
  if (navigatorDescriptor === undefined) delete globalThis.navigator
  else Object.defineProperty(globalThis, 'navigator', navigatorDescriptor)
}

setBrowserLocale('zh-CN')

// A. factory + 首次渲染
let mod = null
{
  const { React, state, effects } = makeReact()
  try {
    const loadedOut = await loadClient(React)
    mod = loadedOut.exported
    check('bundle id = dsh-guard-panel', loadedOut.entry.id === 'dsh-guard-panel', loadedOut.entry.id)
    check('bundle 有 factory', typeof loadedOut.entry.factory === 'function')
    check('factory 导出 apply', typeof mod.apply === 'function')
    check('factory 导出组件', typeof mod.SnapshotsPanel === 'function')
    check('分节标题 = guard · 备份', mod.TITLE === 'guard · 备份', mod.TITLE)
  } catch (error) {
    check('client.js 可加载', false, String(error?.message ?? error))
  }

  let tree = null
  try {
    tree = mod.SnapshotsPanel({})
    check('组件渲染不抛错', true)
  } catch (error) {
    check('组件渲染不抛错', false, String(error?.stack ?? error).slice(0, 400))
  }
  const text = textOf(tree).join(' ')
  check('渲染出标题', text.includes('guard · 备份'), text.slice(0, 160))
  check('渲染出「现在备份」', text.includes('现在备份'), text.slice(0, 200))
  check('首次渲染注册了一个 effect', effects.length === 1, effects.length)

  // B. fetch 直接拒绝：不能抛、不能留未处理的 rejection
  const rejections = []
  const onRejection = (reason) => { rejections.push(reason) }
  process.on('unhandledRejection', onRejection)
  try {
    globalThis.fetch = () => Promise.reject(new Error('offline'))
    for (const effect of effects) {
      try { effect() } catch (error) { check('useEffect 同步不抛错', false, String(error?.message ?? error)) }
    }
    await tick()
    check('fetch 拒绝时无未处理 rejection', rejections.length === 0, String(rejections[0]?.message ?? ''))
    const notes = state.flatMap((one) => one.calls).filter((call) => call !== null && typeof call === 'object' && String(call.text ?? '').includes('读不到快照'))
    check('失败被写成面板提示', notes.length === 1, JSON.stringify(notes))
    check('失败没有把 loading 卡死', state.some((one) => one.calls.includes(false)), JSON.stringify(state.map((one) => one.calls.length)))
  } catch (error) {
    check('fetch 异常路径没崩', false, String(error?.stack ?? error).slice(0, 300))
  }
  process.off('unhandledRejection', onRejection)
}

// C. 503 → 走「未安装」分支
{
  const { React, state, effects } = makeReact()
  const loadedOut = await loadClient(React)
  globalThis.fetch = () => Promise.resolve({ status: 503, json: () => Promise.resolve({ ok: false, error: 'dsh-guard 未安装' }) })
  try {
    const tree = loadedOut.exported.SnapshotsPanel({})
    check('503 时渲染不抛错', tree !== null && typeof tree === 'object')
    for (const effect of effects) { try { effect() } catch (error) { check('503 的 effect 不抛错', false, String(error?.message ?? error)) } }
    await tick()
    // useState 顺序：0 snapshots / 1 loading / 2 cliMissing / 3 cliState / 4 note …
    check('503 被识别为 cliMissing', state[2]?.calls.includes(true) === true, JSON.stringify(state[2]?.calls))
  } catch (error) {
    check('503 路径没崩', false, String(error?.stack ?? error).slice(0, 300))
  }
}
globalThis.fetch = realFetch

// F. 有数据时走一遍真实交互：选中 → dry-run → 预览改动数 → 确认执行
{
  const live = makeLiveReact()
  const loadedOut = await loadClient(live.React)
  const requests = []
  // guard-backup.sh 真实的 dry-run 形状：items + added/changed/deleted。
  // 注意 changed 只是「改动」这一类，总数是三者之和（3），不是 changed（1）、更不是 files。
  const dryRunBodies = [
    { ok: true, result: { ok: true, dryRun: true, id: '20261128-221500-manual', items: [{ item: 'diary', added: 0, changed: 1, deleted: 1 }, { item: 'skills', added: 1, changed: 0, deleted: 0 }], added: 1, changed: 1, deleted: 1 } },
    // 第二种写法（契约只说「只报 diff」）：diff:{added,updated,deleted}
    { ok: true, result: { ok: true, id: '20261128-221500-manual', diff: { added: 2, updated: 5, deleted: 1 }, files: 731 } }
  ]
  let dryRunIndex = 0
  globalThis.fetch = async (url, options) => {
    const text = String(url)
    requests.push(String(options?.method ?? 'GET') + ' ' + text)
    if (text.includes('/dsh-guard/config')) {
      return { status: 200, json: async () => ({ ok: true, config: { backupRoot: '/home/u/.dsh/guard/backups', includeSecrets: true, configFile: '/home/u/.dsh/guard/config.json', configExists: true } }) }
    }
    if (text.includes('/dsh-guard/reveal')) {
      return { status: 200, json: async () => ({ ok: true, opened: '/home/u/.dsh/guard/backups' }) }
    }
    if (text.includes('dryRun=1')) return { status: 200, json: async () => dryRunBodies[Math.min(dryRunIndex, dryRunBodies.length - 1)] }
    return { status: 200, json: async () => ({ ok: true, snapshots: [{ id: '20261128-221500-manual', createdAt: '2026-11-28T22:15:00+08:00', reason: 'manual', bytes: 102160552, status: 'ok', containsSecrets: true }] }) }
  }
  const draw = () => {
    const tree = loadedOut.exported.SnapshotsPanel({})
    for (const effect of live.begin()) {
      try { effect() } catch (error) { check('交互流程的 effect 不抛错', false, String(error?.message ?? error)) }
    }
    return tree
  }
  let tree = draw()
  await tick()
  tree = draw()
  const listing = textOf(tree).join(' ')
  check('有数据时列出快照', listing.includes('20261128-221500-manual') && listing.includes('手动（manual）'), listing.slice(0, 160))
  check('行的形状里带 id（不只是时间）', findClickable(tree, '20261128-221500-manual') !== undefined, listing.slice(0, 200))

  findClickable(tree, '20261128-221500-manual')?.props.onClick({})
  tree = draw()
  check('点一行会选中', textOf(tree).join(' ').includes('已选 20261128-221500-manual'), textOf(tree).join(' ').slice(0, 160))

  findButton(tree, '恢复选中')?.props.onClick({})
  await tick()
  tree = draw()
  check('恢复先发 dry-run', requests.includes('POST /dsh-guard/restore?id=20261128-221500-manual&dryRun=1'), JSON.stringify(requests))
  check('还没确认就不发 yes', !requests.some((one) => one.includes('yes=1')), JSON.stringify(requests))
  const previewText = textOf(tree).join(' ')
  check('改动数 = added+changed+deleted（3，不是 changed 的 1）', previewText.includes('将改动 3 个文件'), previewText.slice(0, 240))
  check('改动数带分类明细', previewText.includes('新增 1 · 改动 1 · 删除 1'), previewText.slice(0, 240))
  check('逐项列出改了什么', previewText.includes('diary：新增 0，改动 1，删除 1') && previewText.includes('skills：新增 1'), previewText.slice(0, 300))
  check('预览明说没动磁盘', previewText.includes('还没动磁盘'))

  // 换一种 diff 形状再预览一次：8 = 2 + 5 + 1，不是 files 的 731
  dryRunIndex = 1
  findButton(tree, '恢复选中')?.props.onClick({})
  await tick()
  tree = draw()
  check('diff:{added,updated,deleted} 也算总数（8，不是 731）', textOf(tree).join(' ').includes('将改动 8 个文件'), textOf(tree).join(' ').slice(0, 240))
}
globalThis.fetch = realFetch

// D2. 文案字典：中英齐全、英文里没有残留中文
if (mod !== null) {
  const zhKeys = Object.keys(mod.MESSAGES.zh).sort()
  const enKeys = Object.keys(mod.MESSAGES.en).sort()
  check('中英文案键集合一致', JSON.stringify(zhKeys) === JSON.stringify(enKeys), zhKeys.length + ' / ' + enKeys.length)
  const blank = zhKeys.filter((key) => typeof mod.MESSAGES.zh[key] !== 'string' || mod.MESSAGES.zh[key].length === 0 || typeof mod.MESSAGES.en[key] !== 'string' || mod.MESSAGES.en[key].length === 0)
  check('文案没有空值', blank.length === 0, blank.join(','))
  const cjkInEnglish = Object.entries(mod.MESSAGES.en).filter(([, value]) => /[\u4e00-\u9fff]/.test(value)).map(([key]) => key)
  check('英文文案里没有中文', cjkInEnglish.length === 0, cjkInEnglish.join(','))
  const en = mod.MESSAGES.en
  check('英文按钮用词按约定', en.create === 'Back up now' && en.verify === 'Verify' && en.delete === 'Delete' && en.restore === 'Restore' && en.refresh === 'Refresh' && en.reveal === 'Reveal folder' && en.copyPath === 'Copy path' && en.change === 'Change', [en.create, en.verify, en.delete, en.restore, en.refresh, en.reveal, en.copyPath, en.change].join(' / '))
  check('说明文案里写了「已有快照留在原处」', mod.MESSAGES.zh.locationHint.includes('已有快照留在原处') && mod.MESSAGES.zh.configHint.includes('已有快照留在原处'), mod.MESSAGES.zh.locationHint)
  check('凭据说明讲清默认与生效范围', mod.MESSAGES.zh.secretsHint.includes('.credentials.yaml') && mod.MESSAGES.zh.secretsHint.includes('下一次备份起生效'), mod.MESSAGES.zh.secretsHint)
  check('删除/恢复后果写清楚', mod.MESSAGES.zh.policy1.includes('可以找回') && mod.MESSAGES.zh.policy1.includes('pre-restore-<时间>'), mod.MESSAGES.zh.policy1)
}

// D3. 英文渲染：宿主是英文时整块面板都是英文
{
  setBrowserLocale('en-US')
  const live = makeLiveReact()
  const loadedOut = await loadClient(live.React)
  globalThis.fetch = async (url) => {
    const text = String(url)
    if (text.includes('/dsh-guard/config')) return { status: 200, json: async () => ({ ok: true, config: { backupRoot: '/home/u/.dsh/guard/backups', includeSecrets: true, configFile: '/x/config.json', configExists: true } }) }
    return { status: 200, json: async () => ({ ok: true, snapshots: [{ id: 's-1', createdAt: '2026-11-28T22:15:00+08:00', reason: 'manual', bytes: 102160552, status: 'ok', containsSecrets: true }] }) }
  }
  const draw = () => {
    const tree = loadedOut.exported.SnapshotsPanel({})
    for (const effect of live.begin()) effect()
    return tree
  }
  let tree = draw()
  await tick()
  tree = draw()
  const text = textOf(tree).join(' ')
  const en = loadedOut.exported.MESSAGES.en
  check('英文标题', text.includes(en.title), text.slice(0, 120))
  check('英文按钮', [en.create, en.verify, en.delete, en.restore, en.refresh, en.reveal, en.copyPath, en.change].every((label) => text.includes(label)), text.slice(0, 260))
  check('英文表头', [en.colTime, en.colReason, en.colSize, en.colStatus, en.colCreds].every((label) => text.includes(label)), text.slice(0, 260))
  check('英文凭据徽章', text.includes(en.secretBadge), text.slice(0, 320))
  const enTitles = findAll(tree, (node) => typeof node.props?.['data-tip'] === 'string').map((node) => node.props['data-tip']).join(' \n ')
  // 2.x 起小字全进了 tooltip：断言改为看 title，而不是可见文本
  check('英文设置区说明（tooltip）', text.includes(en.secretsLabel) && enTitles.includes('Reveal folder'), enTitles.slice(0, 300))
  check('英文渲染里没有中文', !/[\u4e00-\u9fff]/.test(text), (text.match(/[\u4e00-\u9fff]+/g) ?? []).slice(0, 5).join('|'))
  check('分节标题跟着语言走', loadedOut.exported.TITLE === en.title, loadedOut.exported.TITLE)
  const headers = findAll(tree, (node) => node.type === 'div' && [en.colSize, en.colStatus, en.colCreds].includes(textOf(node).join('').trim()))
  check('数值列表头居中', headers.length === 3 && headers.every((node) => node.props.style?.textAlign === 'center'), headers.map((node) => node.props.style?.textAlign).join(','))
  const sizeCell = findAll(tree, (node) => node.type === 'div' && textOf(node).join('').trim() === '97 MB')
  check('大小单元格居中', sizeCell.length === 1 && sizeCell[0].props.style?.textAlign === 'center', sizeCell.map((node) => node.props.style?.textAlign).join(','))
  const grids = findAll(tree, (node) => node.props?.style?.gridTemplateColumns !== undefined).map((node) => node.props.style.gridTemplateColumns)
  check('列宽用固定模板', grids.length >= 2 && grids.every((one) => one === 'minmax(0,1.5fr) minmax(0,1fr) 76px 60px 72px'), JSON.stringify(grids))
  const badge = findAll(tree, (node) => node.type === 'span' && textOf(node).join('') === en.secretBadge)[0]
  check('凭据徽章带 tooltip', badge?.props['data-tip'] === en.secretShort, badge?.props['data-tip'])
}
globalThis.fetch = realFetch

// D4. 语言检测顺序：locale 模块 > ctx.locale > navigator
{
  setBrowserLocale('zh-CN')
  const live = makeLiveReact()
  const loadedOut = await loadClient(live.React, { localeModule: { getLocale: () => ({ active: 'en-US' }) } })
  const tree = loadedOut.exported.SnapshotsPanel({})
  check('locale 模块优先于 navigator', textOf(tree).join(' ').includes('guard · Backups'), textOf(tree).join(' ').slice(0, 120))
}
{
  setBrowserLocale('zh-CN')
  const live = makeLiveReact()
  const loadedOut = await loadClient(live.React)
  const registered = []
  loadedOut.exported.apply({
    slots: {
      inject(name, fn) { fn() },
      register(options) { registered.push({ options }); return () => {} }
    },
    get(name) {
      if (name !== 'locale') return undefined
      return { getLocale: () => ({ active: 'en-US' }), subscribe: () => () => {} }
    }
  })
  const tree = loadedOut.exported.SnapshotsPanel({})
  const text = textOf(tree).join(' ')
  check('ctx.locale 优先于 navigator', text.includes('guard · Backups'), text.slice(0, 120))
  check('英文下分节 label 也跟着变', registered[0]?.options.label?.() === 'guard · Backups', registered[0]?.options.label?.())
}
globalThis.fetch = realFetch

// D5. 设置区真实交互：位置、打开目录、复制路径、凭据开关、更改后保存
{
  setBrowserLocale('zh-CN')
  const copied = []
  Object.defineProperty(globalThis, 'navigator', {
    value: { language: 'zh-CN', languages: ['zh-CN'], clipboard: { writeText: (value) => { copied.push(value); return Promise.resolve() } } },
    configurable: true,
    writable: true
  })
  let currentRoot = '/home/u/.dsh/guard/backups'
  let currentSecrets = true
  const requests = []
  const credentials = []
  const live = makeLiveReact()
  const loadedOut = await loadClient(live.React)
  const zh = loadedOut.exported.MESSAGES.zh
  const configBody = () => ({ ok: true, config: { backupRoot: currentRoot, includeSecrets: currentSecrets, configFile: '/home/u/.dsh/guard/config.json', configExists: true } })
  globalThis.fetch = async (url, options) => {
    const text = String(url)
    const method = String(options?.method ?? 'GET')
    requests.push(method + ' ' + text)
    credentials.push(options?.credentials)
    if (text.includes('/config?backupRoot=')) { currentRoot = decodeURIComponent(text.split('backupRoot=')[1]); return { status: 200, json: async () => configBody() } }
    if (text.includes('/config?includeSecrets=')) { currentSecrets = text.includes('includeSecrets=1'); return { status: 200, json: async () => configBody() } }
    if (text.endsWith('/config')) return { status: 200, json: async () => configBody() }
    if (text.endsWith('/reveal')) return { status: 200, json: async () => ({ ok: true, opened: currentRoot }) }
    return { status: 200, json: async () => ({ ok: true, snapshots: [{ id: 's-1', createdAt: '2026-11-28T22:15:00+08:00', reason: 'manual', bytes: 102160552, status: 'ok', containsSecrets: true }] }) }
  }
  const draw = () => {
    const tree = loadedOut.exported.SnapshotsPanel({})
    for (const effect of live.begin()) effect()
    return tree
  }
  const checkbox = (tree) => findAll(tree, (node) => node.type === 'input' && node.props.type === 'checkbox')[0]
  const textInput = (tree) => findAll(tree, (node) => node.type === 'input' && node.props.type === 'text')[0]
  let tree = draw()
  await tick()
  tree = draw()
  let text = textOf(tree).join(' ')
  check('位置行显示完整路径', text.includes(currentRoot), text.slice(0, 320))
  const zhTitles = findAll(tree, (node) => typeof node.props?.['data-tip'] === 'string').map((node) => node.props['data-tip']).join(' \n ')
  check('位置行的说明进了 tooltip', zhTitles.includes('点「打开目录」查看') && zhTitles.includes('只影响之后的备份'), zhTitles.slice(0, 300))
  check('包含凭据开关默认开', checkbox(tree)?.props.checked === true, String(checkbox(tree)?.props.checked))
  check('凭据说明进了 tooltip', zhTitles.includes(zh.secretsShort) && zhTitles.includes('下一次备份起生效'), zhTitles.slice(0, 300))
  check('所有请求都带 same-origin', credentials.length > 0 && credentials.every((one) => one === 'same-origin'), JSON.stringify(credentials))

  findButton(tree, '打开目录')?.props.onClick({})
  await tick()
  tree = draw()
  check('打开目录 → POST reveal', requests.includes('POST /dsh-guard/reveal'), JSON.stringify(requests))
  check('打开目录有可见提示', textOf(tree).join(' ').includes('已在文件管理器打开：' + currentRoot), textOf(tree).join(' ').slice(0, 320))

  findButton(tree, '复制路径')?.props.onClick({})
  await tick()
  tree = draw()
  check('复制路径写了完整路径', copied.length === 1 && copied[0] === currentRoot, JSON.stringify(copied))
  check('复制成功有提示', textOf(tree).join(' ').includes('路径已复制'), textOf(tree).join(' ').slice(0, 320))

  checkbox(tree)?.props.onChange({ target: { checked: false } })
  await tick()
  tree = draw()
  check('关掉凭据 → POST includeSecrets=0', requests.includes('POST /dsh-guard/config?includeSecrets=0'), JSON.stringify(requests))
  check('关掉凭据后提示生效范围', textOf(tree).join(' ').includes('已关闭：下一次备份起生效，已有快照不受影响。'), textOf(tree).join(' ').slice(0, 420))
  check('关掉凭据后开关不再打勾', checkbox(tree)?.props.checked === false, String(checkbox(tree)?.props.checked))

  check('默认不显示改位置的输入框', findButton(tree, '保存') === undefined && textInput(tree) === undefined)
  findButton(tree, '更改')?.props.onClick({})
  tree = draw()
  check('点「更改」露出输入框且值=backupRoot', textInput(tree)?.props.value === currentRoot, String(textInput(tree)?.props.value))
  textInput(tree)?.props.onChange({ target: { value: '/tmp/guard-new' } })
  tree = draw()
  findButton(tree, '保存')?.props.onClick({})
  await tick()
  tree = draw()
  check('保存位置 → POST backupRoot', requests.includes('POST /dsh-guard/config?backupRoot=%2Ftmp%2Fguard-new'), JSON.stringify(requests))
  check('保存后显示新位置', textOf(tree).join(' ').includes('/tmp/guard-new'), textOf(tree).join(' ').slice(0, 420))
  check('保存后有提示并收起编辑器', textOf(tree).join(' ').includes('存储位置已保存：/tmp/guard-new') && findButton(tree, '保存') === undefined, textOf(tree).join(' ').slice(0, 420))
}
globalThis.fetch = realFetch

// D6. 没有剪贴板时明确说复制失败（不静默）
{
  setBrowserLocale('zh-CN')
  const live = makeLiveReact()
  const loadedOut = await loadClient(live.React)
  globalThis.fetch = async (url) => {
    const text = String(url)
    if (text.endsWith('/config')) return { status: 200, json: async () => ({ ok: true, config: { backupRoot: '/home/u/.dsh/guard/backups', includeSecrets: true } }) }
    return { status: 200, json: async () => ({ ok: true, snapshots: [] }) }
  }
  const draw = () => {
    const tree = loadedOut.exported.SnapshotsPanel({})
    for (const effect of live.begin()) effect()
    return tree
  }
  draw()
  await tick()
  const tree = draw()
  findButton(tree, '复制路径')?.props.onClick({})
  const after = draw()
  check('复制不可用时明确说失败', textOf(after).join(' ').includes('复制失败'), textOf(after).join(' ').slice(0, 320))
}
globalThis.fetch = realFetch

// D7. 目录选择器可用时，选完把路径填进输入框
{
  setBrowserLocale('zh-CN')
  const live = makeLiveReact()
  const loadedOut = await loadClient(live.React)
  loadedOut.exported.apply({
    slots: {
      inject(name, fn) { fn() },
      register() { return () => {} }
    },
    get(name) {
      if (name !== 'uiWorkspace') return undefined
      return { directoryPicker: { pick: async () => ({ ok: true, value: '/picked/dir' }) } }
    }
  })
  globalThis.fetch = async (url) => {
    const text = String(url)
    if (text.endsWith('/config')) return { status: 200, json: async () => ({ ok: true, config: { backupRoot: '/home/u/.dsh/guard/backups', includeSecrets: true } }) }
    return { status: 200, json: async () => ({ ok: true, snapshots: [] }) }
  }
  const draw = () => {
    const tree = loadedOut.exported.SnapshotsPanel({})
    for (const effect of live.begin()) effect()
    return tree
  }
  draw()
  await tick()
  let tree = draw()
  findButton(tree, '更改')?.props.onClick({})
  tree = draw()
  check('目录选择器可用时出现「选择目录」', findButton(tree, '选择目录') !== undefined)
  findButton(tree, '选择目录')?.props.onClick({})
  await tick()
  tree = draw()
  const box = findAll(tree, (node) => node.type === 'input' && node.props.type === 'text')[0]
  check('选完目录把路径填进输入框', box?.props.value === '/picked/dir', box?.props.value)
}
globalThis.fetch = realFetch

// D8. CLI 缺失：不是只说「未安装」，给出能照做的下一步并保留刷新
{
  setBrowserLocale('zh-CN')
  const live = makeLiveReact()
  const loadedOut = await loadClient(live.React)
  globalThis.fetch = async () => ({ status: 503, json: async () => ({ ok: false, error: 'dsh-guard 未安装' }) })
  const draw = () => {
    const tree = loadedOut.exported.SnapshotsPanel({})
    for (const effect of live.begin()) effect()
    return tree
  }
  draw()
  await tick()
  const tree = draw()
  const text = textOf(tree).join(' ')
  check('缺 CLI：标题说清状态', text.includes('guard 还没装'), text.slice(0, 160))
  check('缺 CLI：给出能照做的下一步', text.includes('运行 dsh-guard 仓库里的 install.sh') && text.includes('点下面的「刷新」'), text.slice(0, 360))
  check('缺 CLI：保留刷新按钮', findButton(tree, '刷新') !== undefined, text.slice(0, 160))
}
globalThis.fetch = realFetch

setBrowserLocale('zh-CN')

// D. apply → settings.section
if (mod !== null) {
  const registrations = []
  const injections = []
  const clientCtx = {
    slots: {
      inject(name, register) { injections.push({ name, register }) },
      register(options, component) { registrations.push({ options, component }); return () => {} }
    }
  }
  try {
    mod.apply(clientCtx)
  } catch (error) {
    check('apply 不抛错', false, String(error?.message ?? error))
  }
  check('注册到 settings.section', injections[0]?.name === 'settings.section', injections[0]?.name)
  try { injections[0].register() } catch (error) { check('slots.inject 回调可执行', false, String(error?.message ?? error)) }
  check('slots.register 被调用', registrations.length === 1, registrations.length)
  const options = registrations[0]?.options ?? {}
  check('section id = dsh-guard-panel', options.id === 'dsh-guard-panel', options.id)
  check('section label = guard · 备份', options.label?.() === 'guard · 备份', options.label?.())
  check('注册的是边界组件', typeof registrations[0]?.component === 'function')

  // E. 边界组件：子组件抛错时给错误块，不白屏
  try {
    const instance = new mod.SoftPanel({})
    const healthy = instance.render()
    check('边界正常时渲染面板', healthy !== null && typeof healthy === 'object')
    instance.state = { error: new Error('boom') }
    const broken = instance.render()
    const text = textOf(broken).join(' ')
    check('边界接住渲染错误', text.includes('这个面板出了个错'), text.slice(0, 160))
  } catch (error) {
    check('边界组件不抛错', false, String(error?.stack ?? error).slice(0, 300))
  }
}

// ── 收尾 ─────────────────────────────────────────────────────────────────────
resetBrowserLocale()
for (const key of ENV_KEYS) {
  if (savedEnv[key] === undefined) delete process.env[key]
  else process.env[key] = savedEnv[key]
}
try { rmSync(box, { recursive: true, force: true }) } catch { /* 删不掉不影响结论 */ }

const failed = results.filter((one) => !one.ok).length
const width = Math.max(...results.map((one) => one.name.length))
for (const one of results) {
  console.log((one.ok ? '  ok  ' : ' FAIL ') + one.name.padEnd(width) + (one.detail.length > 0 ? '  ' + one.detail : ''))
}
console.log('')
console.log(failed === 0 ? 'all ' + results.length + ' checks passed' : failed + ' of ' + results.length + ' checks FAILED')
process.exit(failed === 0 ? 0 : 1)
