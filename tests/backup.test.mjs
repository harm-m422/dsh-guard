#!/usr/bin/env node
/**
 * guard-backup.sh 的测试。没有第三方依赖，跑 `node tests/backup.test.mjs` 就行。
 *
 * 每条用例都在自己的临时 DSH_HOME 里跑，绝不碰真实数据：这个引擎会 rsync 整棵
 * 用户目录、会 mv 到 trash/、会在 restore 时搬走当前内容，测试必须先在沙盒里
 * 证明它只动该动的东西。
 */
import { spawnSync } from 'node:child_process'
import {
  appendFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  readlinkSync,
  statSync,
  writeFileSync
} from 'node:fs'
import { tmpdir } from 'node:os'
import { join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const BACKUP = fileURLToPath(new URL('../guard-backup.sh', import.meta.url))
const HAS_ZSTD = spawnSync('bash', ['-c', 'command -v zstd >/dev/null']).status === 0
const INCLUDED = ['profiles', 'sessions', 'diary', 'skills', 'temperature', 'plugin-shelf', '.credentials.yaml']
const EXCLUDED = ['attachments', 'rea-engines', 'rea-jdk', 'cache', 'guard/backups', '.trash']

const results = []
function pass(name, detail) { results.push({ ok: true, name, detail }) }
function fail(name, detail) { results.push({ ok: false, name, detail }) }
function check(name, condition, detail) {
  if (condition) pass(name, detail)
  else fail(name, detail)
}

const PATCH = '# 用户注释\n- id: demo\n  name: demo\n'

/** 一个可丢弃的 DSH_HOME：几百 KB，结构贴近真实目录但小到能秒级跑完。 */
function sandbox() {
  const root = mkdtempSync(join(tmpdir(), 'dsh-guard-backup-test-'))
  const home = join(root, 'home')
  for (const d of [
    'profiles/web/node_modules/demo',
    'sessions',
    'diary',
    'skills/foo',
    'temperature',
    'plugin-shelf',
    'attachments',
    'rea-engines',
    'rea-jdk',
    'cache'
  ]) {
    mkdirSync(join(home, d), { recursive: true })
  }
  writeFileSync(join(home, 'profiles/web/cordis.patch.yml'), PATCH)
  writeFileSync(join(home, 'profiles/web/package.json'), JSON.stringify({ name: 'web', version: '1.0.0' }))
  writeFileSync(join(home, 'profiles/web/node_modules/demo/index.js'), 'export default {}\n')
  writeFileSync(join(home, 'sessions/s1.jsonl'), 'x'.repeat(150 * 1024))
  writeFileSync(join(home, 'diary/2026-11-28.json'), '{"day":1}\n')
  writeFileSync(join(home, 'skills/foo/SKILL.md'), '# skill\n')
  writeFileSync(join(home, 'temperature/t.json'), '{"t":1}\n')
  writeFileSync(join(home, 'plugin-shelf/p.json'), '{"p":1}\n')
  writeFileSync(join(home, '.credentials.yaml'), 'token: very-secret\n')
  writeFileSync(join(home, 'attachments/big.bin'), Buffer.alloc(200 * 1024, 7))
  writeFileSync(join(home, 'rea-engines/engine.bin'), Buffer.alloc(100 * 1024, 8))
  return { root, home, backupRoot: join(home, 'guard', 'backups'), log: join(home, 'guard.log') }
}

function run(box, args, env = {}) {
  const out = spawnSync('bash', [BACKUP, ...args], {
    env: {
      PATH: process.env.PATH,
      HOME: box.home,
      DSH_HOME: box.home,
      DSH_GUARD_LOG: box.log,
      ...env
    },
    encoding: 'utf8',
    timeout: 60000
  })
  return {
    code: out.status,
    stdout: out.stdout ?? '',
    stderr: out.stderr ?? '',
    out: (out.stdout ?? '') + (out.stderr ?? '')
  }
}

/** 跑一条 --json 命令并断言 stdout 是「单行、可 JSON.parse」。 */
function runJson(box, args, env = {}) {
  const r = run(box, args, env)
  const line = r.stdout.trim()
  let data = null
  try { data = JSON.parse(line) } catch { data = null }
  return { ...r, data, raw: line, singleLine: line !== '' && !line.includes('\n') }
}

let bumpSeq = 0
/** 在 diary 里加一个小文件：改变 treeSha256，但不动 sessions 里的大文件。 */
function bump(box, tag = 'b') {
  bumpSeq += 1
  writeFileSync(join(box.home, 'diary', `bump-${tag}-${bumpSeq}.json`), `{"bump":${bumpSeq}}\n`)
}

function create(box, extra = [], env = {}) {
  return runJson(box, ['create', '--json', ...extra], env)
}

function backupIds(box) {
  if (!existsSync(box.backupRoot)) return []
  return readdirSync(box.backupRoot)
    .filter((n) => !n.startsWith('.') && n !== 'trash' && n !== 'last-good')
    .filter((n) => existsSync(join(box.backupRoot, n, 'manifest.json')))
    .sort()
}

function mode(p) { return (statSync(p).mode & 0o777).toString(8) }

/** 递归快照（相对路径 + 大小 + mtime）：用来证明「没写任何文件」。 */
function walk(base, dir = base, acc = []) {
  for (const ent of readdirSync(dir, { withFileTypes: true })) {
    const p = join(dir, ent.name)
    const rel = relative(base, p)
    if (ent.isDirectory()) {
      acc.push(rel + '/')
      walk(base, p, acc)
    } else if (ent.isFile()) {
      const st = statSync(p)
      acc.push(rel + ':' + st.size + ':' + st.mtimeMs)
    } else if (ent.isSymbolicLink()) {
      acc.push(rel + '->' + readlinkSync(p))
    }
  }
  return acc.sort()
}

// ── 1. create：磁盘结构、manifest 字段、排除项、权限 ──────────────────────
{
  const box = sandbox()
  const r = create(box, ['--reason', 'before upgrade'])
  check('create: 返回单行合法 JSON', r.code === 0 && r.singleLine && r.data?.ok === true, r.raw.slice(0, 160))
  const id = r.data?.id ?? ''
  check('create: id 是时间戳-原因', /^\d{8}-\d{6}-before-upgrade$/.test(id), id)

  const dir = join(box.backupRoot, id)
  for (const f of ['tree', 'manifest.json', 'AT', 'REASON']) {
    check('create: 产出 ' + f, existsSync(join(dir, f)), join(dir, f))
  }

  const m = existsSync(join(dir, 'manifest.json'))
    ? JSON.parse(readFileSync(join(dir, 'manifest.json'), 'utf8'))
    : {}
  // guardVersion 现在读仓库的 VERSION，跟脚本写死的旧值无关
  const repoVersion = readFileSync(fileURLToPath(new URL('../VERSION', import.meta.url)), 'utf8').trim()
  check('manifest: version/kind/guardVersion',
    m.version === 1 && m.kind === 'hardlink' && m.guardVersion === repoVersion,
    JSON.stringify({ version: m.version, kind: m.kind, guardVersion: m.guardVersion }))
  check('manifest: profile 为 web', m.profile === 'web', String(m.profile))
  check('manifest: included 只含存在项', JSON.stringify(m.included) === JSON.stringify(INCLUDED), JSON.stringify(m.included))
  check('manifest: excluded 固定清单', JSON.stringify(m.excluded) === JSON.stringify(EXCLUDED), JSON.stringify(m.excluded))
  check('manifest: files/bytes 为正', m.files > 0 && m.bytes > 100000, `${m.files} files / ${m.bytes} bytes`)
  check('manifest: containsSecrets', m.containsSecrets === true, String(m.containsSecrets))
  check('manifest: treeSha256 是 64 位 hex', /^[0-9a-f]{64}$/.test(m.treeSha256 ?? ''), String(m.treeSha256))
  check('manifest: patchSha256 是 64 位 hex', /^[0-9a-f]{64}$/.test(m.patchSha256 ?? ''), String(m.patchSha256))
  check('manifest: 压缩器记录正确',
    HAS_ZSTD ? m.configCompressor === 'zstd' : m.configCompressor === 'gzip', String(m.configCompressor))
  check('manifest: configBytes 非空', m.configBytes > 0, String(m.configBytes))
  check('manifest: configBundle 存在', existsSync(join(dir, m.configBundle ?? '')), String(m.configBundle))
  check('create: AT/REASON 可读',
    readFileSync(join(dir, 'AT'), 'utf8').includes('T') && readFileSync(join(dir, 'REASON'), 'utf8').trim() === 'before upgrade',
    readFileSync(join(dir, 'REASON'), 'utf8').trim())
  check('create: 备份目录 0700', mode(dir) === '700', mode(dir))
  check('create: manifest 0600', mode(join(dir, 'manifest.json')) === '600', mode(join(dir, 'manifest.json')))

  const treeTop = readdirSync(join(dir, 'tree'))
  check('create: tree 只装保护项',
    !treeTop.some((n) => ['attachments', 'rea-engines', 'rea-jdk', 'cache', 'guard', 'trash'].includes(n)),
    treeTop.join(','))
  check('create: 排除项确实没进 tree', !existsSync(join(dir, 'tree', 'attachments', 'big.bin')))

  // ── 2. config 包内容：文本配置在，node_modules 不在 ──
  const dec = m.configCompressor === 'zstd' ? 'zstd -dc' : 'gzip -dc'
  const unpack = spawnSync('bash', ['-c', `${dec} ${JSON.stringify(join(dir, m.configBundle ?? ''))} | tar -tf -`], {
    encoding: 'utf8'
  })
  const entries = unpack.stdout.split('\n').filter(Boolean)
  for (const want of ['profiles/web/cordis.patch.yml', 'profiles/web/package.json', 'diary/2026-11-28.json', '.credentials.yaml']) {
    check('config: 含 ' + want, entries.includes(want), entries.join(',').slice(0, 200))
  }
  check('config: 不含 node_modules', !entries.some((e) => e.includes('node_modules')), entries.join(',').slice(0, 200))
  check('config: 能解压（tar -t 成功）', unpack.status === 0, String(unpack.stderr ?? '').slice(0, 120))
}

// ── 3. 第二张是硬链接：nlink>=2、同 inode、树大小不重复计算 ────────────────
{
  const box = sandbox()
  const a = create(box)
  const b = create(box)
  const id1 = a.data?.id ?? ''
  const id2 = b.data?.id ?? ''
  check('硬链接: 两次 create 都成功', a.code === 0 && b.code === 0 && id1 !== id2, `${id1} / ${id2}`)
  check('硬链接: 数据没变时两张指纹一致',
    a.data?.treeSha256 === b.data?.treeSha256 && a.data?.bytes === b.data?.bytes,
    `${a.data?.treeSha256} / ${b.data?.treeSha256}`)

  const f1 = join(box.backupRoot, id1, 'tree', 'sessions', 's1.jsonl')
  const f2 = join(box.backupRoot, id2, 'tree', 'sessions', 's1.jsonl')
  const st = spawnSync('stat', ['-c', '%h %i', f2], { encoding: 'utf8' }).stdout.trim().split(/\s+/)
  const nlink = Number(st[0])
  const ino2 = st[1]
  const ino1 = spawnSync('stat', ['-c', '%i', f1], { encoding: 'utf8' }).stdout.trim()
  check('硬链接: 未变文件 nlink>=2', nlink >= 2, 'nlink=' + nlink)
  check('硬链接: 两张快照共用同一 inode', ino1 === ino2, `${ino1} vs ${ino2}`)

  const duRoot = Number(spawnSync('du', ['-sk', box.backupRoot], { encoding: 'utf8' }).stdout.split(/\s+/)[0])
  const duTree1 = Number(spawnSync('du', ['-sk', join(box.backupRoot, id1, 'tree')], { encoding: 'utf8' }).stdout.split(/\s+/)[0])
  check('硬链接: 第二张不重复占空间', duRoot < duTree1 * 1.8, `root ${duRoot}K / tree1 ${duTree1}K`)

  const forced = create(box, ['--force'])
  check('create --force: 照样生成新的一张',
    forced.code === 0 && forced.data?.ok === true && forced.data.id !== id2, String(forced.data?.id))
}

// ── 4. auto：没变化 → no-change，且什么都不写 ─────────────────────────────
{
  const box = sandbox()
  create(box)
  const beforeIds = backupIds(box).join(',')
  const beforeLog = readFileSync(box.log, 'utf8')
  const r = runJson(box, ['auto', '--json'])
  check('auto: 无变化报 no-change',
    r.code === 0 && r.singleLine && r.data?.ok === true && r.data.skipped === 'no-change', r.raw)
  check('auto: no-change 不写任何东西',
    backupIds(box).join(',') === beforeIds && readFileSync(box.log, 'utf8') === beforeLog,
    `${backupIds(box).length} backups`)
}

// ── 5. auto：太频繁 → too-soon；MIN_HOURS=0 时才补拍 ──────────────────────
{
  const box = sandbox()
  create(box)
  bump(box, 'auto')
  const r = runJson(box, ['auto', '--json'])
  check('auto: 太频繁报 too-soon',
    r.code === 0 && r.data?.ok === true && r.data.skipped === 'too-soon', r.raw)
  check('auto: too-soon 也没写备份', backupIds(box).length === 1, `${backupIds(box).length} backups`)

  const r2 = runJson(box, ['auto', '--json'], { DSH_BACKUP_MIN_HOURS: '0' })
  const id2 = r2.data?.id ?? ''
  check('auto: MIN_HOURS=0 时补一张', r2.code === 0 && r2.data?.ok === true && /-auto$/.test(id2), r2.raw)
  const m2 = existsSync(join(box.backupRoot, id2, 'manifest.json'))
    ? JSON.parse(readFileSync(join(box.backupRoot, id2, 'manifest.json'), 'utf8'))
    : {}
  check('auto: 补的那张 reason=auto', m2.reason === 'auto', String(m2.reason))
  const listed = runJson(box, ['list', '--json'])
  check('auto: list 把 auto 那张排在最新', listed.data?.backups?.[0]?.id === id2, String(listed.data?.backups?.[0]?.id))
}

// ── 6. 只改 sessions 时复用 config 包；配置一变就重打 ─────────────────────
{
  const box = sandbox()
  const a = create(box)
  const m1 = JSON.parse(readFileSync(join(box.backupRoot, a.data.id, 'manifest.json'), 'utf8'))
  const c1 = join(box.backupRoot, a.data.id, m1.configBundle)
  const mtime1 = statSync(c1, { bigint: true }).mtimeNs

  appendFileSync(join(box.home, 'sessions/s1.jsonl'), 'more-session-data')
  const b = create(box)
  const m2 = JSON.parse(readFileSync(join(box.backupRoot, b.data.id, 'manifest.json'), 'utf8'))
  const c2 = join(box.backupRoot, b.data.id, m2.configBundle)
  check('config 复用: 只改会话时不重打配置包', statSync(c2, { bigint: true }).mtimeNs === mtime1, String(statSync(c2, { bigint: true }).mtimeNs))
  check('config 复用: 复用的包字节一致', readFileSync(c1).equals(readFileSync(c2)))
  const v = runJson(box, ['verify', b.data.id, '--json'])
  check('config 复用: 复用后 verify 仍通过', v.code === 0 && v.data?.ok === true, v.raw.slice(0, 120))

  writeFileSync(join(box.home, 'profiles/web/cordis.patch.yml'), '# 改了\n- id: demo\n')
  const c = create(box)
  const m3 = JSON.parse(readFileSync(join(box.backupRoot, c.data.id, 'manifest.json'), 'utf8'))
  const c3 = join(box.backupRoot, c.data.id, m3.configBundle)
  check('config 复用: 配置变了要重打', statSync(c3, { bigint: true }).mtimeNs !== mtime1, String(statSync(c3, { bigint: true }).mtimeNs))
  const unpack = spawnSync('bash', ['-c', `zstd -dc ${JSON.stringify(c3)} | tar -xOf - profiles/web/cordis.patch.yml`], { encoding: 'utf8' })
  check('config 复用: 新包里是新配置', unpack.stdout.includes('改了'), unpack.stdout.slice(0, 80))
}

// ── 7. auto --force：越过 too-soon ────────────────────────────────────────
{
  const box = sandbox()
  create(box)
  bump(box, 'force')
  const normal = runJson(box, ['auto', '--json'])
  check('auto --force: 不加 force 仍是 too-soon', normal.data?.skipped === 'too-soon', normal.raw)
  const forced = runJson(box, ['auto', '--force', '--json'])
  check('auto --force: 加 force 立刻建一张',
    forced.code === 0 && forced.data?.ok === true && /-auto$/.test(forced.data.id ?? ''), forced.raw.slice(0, 160))
}

// ── 8. restore --dry-run：只列 diff，不改任何文件 ──────────────────────────
{
  const box = sandbox()
  const a = create(box)
  const id = a.data?.id ?? ''
  bump(box, 'dry')
  const before = walk(box.home)
  const r = runJson(box, ['restore', id, '--dry-run', '--json'])
  const after = walk(box.home)
  check('restore --dry-run: JSON 合法且是预演',
    r.code === 0 && r.singleLine && r.data?.ok === true && r.data.dryRun === true, r.raw.slice(0, 200))
  check('restore --dry-run: 能看出差异',
    (r.data?.added ?? 0) + (r.data?.changed ?? 0) + (r.data?.deleted ?? 0) > 0,
    JSON.stringify({ added: r.data?.added, changed: r.data?.changed, deleted: r.data?.deleted }))
  const diff = before.find((x, i) => x !== after[i])
  check('restore --dry-run: 没有改动任何文件', diff === undefined, diff ?? '')
}

// ── 9. restore --yes：先留 pre-restore，再按快照恢复 ──────────────────────
{
  const box = sandbox()
  const a = create(box)
  const id = a.data?.id ?? ''
  const diary = join(box.home, 'diary/2026-11-28.json')
  writeFileSync(diary, '{"day":999}\n')
  writeFileSync(join(box.home, 'sessions/created-after-backup.txt'), 'new\n')

  const r = runJson(box, ['restore', id, '--yes', '--json'])
  const pre = r.data?.preRestore ?? ''
  check('restore --yes: 成功', r.code === 0 && r.data?.ok === true && r.data.restored === id, r.raw.slice(0, 200))
  check('restore --yes: 先留了 pre-restore 目录', pre !== '' && existsSync(pre), pre)
  check('restore --yes: pre-restore 存的是恢复前版本',
    existsSync(join(pre, 'diary/2026-11-28.json')) && readFileSync(join(pre, 'diary/2026-11-28.json'), 'utf8').includes('999'))
  check('restore --yes: 日记恢复到快照版本', readFileSync(diary, 'utf8') === '{"day":1}\n', readFileSync(diary, 'utf8'))
  check('restore --yes: 备份后新增的文件被移走',
    !existsSync(join(box.home, 'sessions/created-after-backup.txt')))
  check('restore --yes: 那个新文件在 pre-restore 里',
    existsSync(join(pre, 'sessions/created-after-backup.txt')))
  check('restore --yes: 备份本身没被动', existsSync(join(box.backupRoot, id, 'manifest.json')))
}

// ── 10. verify 通过 → 写 last-good ─────────────────────────────────────────
{
  const box = sandbox()
  const a = create(box)
  const id = a.data?.id ?? ''
  const r = runJson(box, ['verify', id, '--json'])
  check('verify: 通过', r.code === 0 && r.singleLine && r.data?.ok === true && r.data.lastGood === true, r.raw)
  const lg = join(box.backupRoot, 'last-good', 'manifest.json')
  check('verify: last-good 指向这张', existsSync(lg) && JSON.parse(readFileSync(lg, 'utf8')).id === id, lg)
  check('verify: last-good 0600', existsSync(lg) && mode(lg) === '600', existsSync(lg) ? mode(lg) : 'missing')
}

// ── 11. 篡改一个文件 → verify 失败；restore 拒绝动手 ───────────────────────
{
  const box = sandbox()
  const a = create(box)
  const id = a.data?.id ?? ''
  appendFileSync(join(box.backupRoot, id, 'tree', 'sessions', 's1.jsonl'), 'TAMPER')
  const r = runJson(box, ['verify', id, '--json'])
  check('verify: 篡改后失败', r.code === 1 && r.singleLine && r.data?.ok === false, r.raw.slice(0, 200))
  check('verify: 失败不写 last-good', !existsSync(join(box.backupRoot, 'last-good', 'manifest.json')))

  const before = walk(box.home)
  const r2 = runJson(box, ['restore', id, '--yes', '--json'])
  const after = walk(box.home)
  check('restore: verify 不过就拒绝恢复', r2.code === 1 && r2.data?.ok === false, r2.raw.slice(0, 200))
  check('restore: 拒绝时没有动文件', JSON.stringify(before) === JSON.stringify(after))
}

// ── 12. delete：只进 trash，不 rm ─────────────────────────────────────────
{
  const box = sandbox()
  const a = create(box)
  const id = a.data?.id ?? ''
  const r = runJson(box, ['delete', id, '--json'])
  check('delete: 成功', r.code === 0 && r.singleLine && r.data?.ok === true, r.raw)
  check('delete: 原目录消失', !existsSync(join(box.backupRoot, id)))
  const trash = existsSync(join(box.backupRoot, 'trash')) ? readdirSync(join(box.backupRoot, 'trash')) : []
  check('delete: 进了 trash 且内容还在',
    trash.length === 1 && existsSync(join(box.backupRoot, 'trash', trash[0], 'manifest.json')),
    trash.join(','))
  const listed = runJson(box, ['list', '--json'])
  check('delete: list 不再列出', listed.data?.count === 0 && (listed.data?.backups ?? []).length === 0, listed.raw)
  const logText = existsSync(box.log) ? readFileSync(box.log, 'utf8') : ''
  check('delete: 破坏性操作前写了 guard.log', logText.includes('delete: ' + id), logText.split('\n').slice(-1)[0])
}

// ── 13. prune：保留 N；--max-gb 再按大小裁 ────────────────────────────────
{
  const box = sandbox()
  for (let i = 0; i < 4; i += 1) {
    bump(box, 'prune' + i)
    create(box)
  }
  check('prune: 先有 4 份', backupIds(box).length === 4, String(backupIds(box).length))
  const r = runJson(box, ['prune', '--keep', '2', '--json'])
  check('prune: 保留 2 份', r.code === 0 && r.data?.kept === 2 && (r.data?.deleted ?? []).length === 2, r.raw)
  check('prune: list 只剩 2 份', backupIds(box).length === 2, String(backupIds(box).length))
  const trash = existsSync(join(box.backupRoot, 'trash')) ? readdirSync(join(box.backupRoot, 'trash')) : []
  check('prune: 被裁的进了 trash', trash.length === 2, trash.join(','))
  const logText = readFileSync(box.log, 'utf8')
  check('prune: 裁剪前写了 guard.log', logText.includes('prune: deleting'), logText.split('\n').filter((l) => l.includes('prune:')).join(' | '))

  // max-gb：单张约 150KB，3 张约 450KB；上限 0.0002GB ≈ 214KB，只能留 1 张。
  const box2 = sandbox()
  for (let i = 0; i < 3; i += 1) {
    bump(box2, 'max' + i)
    create(box2)
  }
  const r2 = runJson(box2, ['prune', '--max-gb', '0.0002', '--json'])
  check('prune: --max-gb 触发裁剪且至少留 1 份',
    r2.code === 0 && (r2.data?.deleted ?? []).length === 2 && backupIds(box2).length === 1,
    r2.raw)
}

// ── 14. 所有命令的 --json 都是单行可解析 JSON ─────────────────────────────
{
  const box = sandbox()
  const a = create(box)
  const id = a.data?.id ?? ''
  const cmds = [
    ['list', ['list', '--json']],
    ['show', ['show', id, '--json']],
    ['verify', ['verify', id, '--json']],
    ['auto', ['auto', '--json']],
    ['prune', ['prune', '--keep', '7', '--json']],
    ['restore', ['restore', id, '--dry-run', '--json']],
    ['delete', ['delete', id, '--json']]
  ]
  for (const [name, args] of cmds) {
    const r = runJson(box, args)
    check(`json: ${name} 输出单行可解析`, r.singleLine && r.data !== null && typeof r.data === 'object', r.raw.slice(0, 120))
  }
  check('json: create 也是单行', a.singleLine && a.data !== null, a.raw.slice(0, 120))
}

// ── 15. 退出码：0/1/2/3 ──────────────────────────────────────────────────
{
  const box = sandbox()
  check('退出码: show 不存在 = 3', run(box, ['show', '20200101-000000-x']).code === 3)
  check('退出码: delete 不存在 = 3', run(box, ['delete', '20200101-000000-x']).code === 3)
  check('退出码: restore 不存在 = 3', run(box, ['restore', '20200101-000000-x', '--yes']).code === 3)
  check('退出码: verify 不存在 = 3', run(box, ['verify', '20200101-000000-x']).code === 3)
  check('退出码: 未知命令 = 2', run(box, ['bogus']).code === 2)
  check('退出码: 非法 --keep = 2', run(box, ['prune', '--keep', 'abc']).code === 2)
  check('退出码: restore 同时 --yes/--dry-run = 2',
    run(box, ['restore', '20200101-000000-x', '--yes', '--dry-run']).code === 2)
  check('退出码: create --reason 缺值 = 2', run(box, ['create', '--reason']).code === 2)
  check('退出码: id 为 .. 视为用法错误 = 2', run(box, ['show', '..']).code === 2)
  check('退出码: delete .. 不会动任何目录', run(box, ['delete', '..']).code === 2)
}

// ── 16. 没有 zstd 时退回 gzip -9，并在 manifest 标出来 ────────────────────
{
  const box = sandbox()
  const fake = join(box.root, 'fakebin')
  mkdirSync(fake)
  spawnSync('bash', ['-c',
    `for c in bash sh env find awk sort sha256sum cut tr sed date mkdir chmod stat basename dirname tail head ls cat printf rsync tar gzip python3 mktemp mv cp rm grep echo wc; do p=$(command -v "$c") && ln -sf "$p" "${fake}/$c"; done`
  ], { encoding: 'utf8' })
  const noZstd = { PATH: fake }
  const r = runJson(box, ['create', '--force', '--json'], noZstd)
  check('gzip 回退: 没有 zstd 时用 gzip',
    r.code === 0 && r.data?.configCompressor === 'gzip', r.raw.slice(0, 200))
  const id = r.data?.id ?? ''
  check('gzip 回退: 包名是 config.tar.gz', existsSync(join(box.backupRoot, id, 'config.tar.gz')))
  const v = runJson(box, ['verify', id, '--json'], noZstd)
  check('gzip 回退: verify 用 gzip -t 能过', v.code === 0 && v.data?.ok === true, v.raw.slice(0, 200))
}

// ── last-good 悬空：删掉它指向的那张时，指针要一起挪走 ────────────────────
{
  const box = sandbox()
  mkdirSync(join(box.home, 'diary'), { recursive: true })
  writeFileSync(join(box.home, 'diary', 'a.json'), '{"v":1}\n')
  const a = create(box, ['--reason', 'one'])
  const b = create(box, ['--reason', 'two'])
  const idB = b.data?.id
  const vr = runJson(box, ['verify', idB, '--json'])
  check('last-good: verify 之后指向最新一张', vr.data?.ok === true, JSON.stringify(vr.data ?? vr.raw ?? '').slice(0, 80))
  const lgs = join(box.backupRoot, 'last-good', 'manifest.json')
  check('last-good: 文件存在', existsSync(lgs), lgs)
  const del = runJson(box, ['delete', idB, '--json'])
  check('last-good: 删掉那张成功', del.code === 0, JSON.stringify(del.data ?? {}).slice(0, 60))
  check('last-good: 悬空指针被挪走（不再指向已删除的）', !existsSync(lgs), lgs)
  const trashDir = join(box.backupRoot, 'trash')
  const moved = existsSync(trashDir) && readdirSync(trashDir).some((n) => n.startsWith('last-good-'))
  check('last-good: 挪进了 trash 而不是删掉', moved, trashDir)
}

// ── 汇总 ──────────────────────────────────────────────────────────────────
const failed = results.filter((r) => !r.ok)
for (const r of results) {
  console.log((r.ok ? 'ok   ' : 'FAIL ') + r.name + (r.detail ? '   [' + r.detail + ']' : ''))
}
console.log('\n' + (results.length - failed.length) + '/' + results.length + ' passed')
process.exit(failed.length === 0 ? 0 : 1)
