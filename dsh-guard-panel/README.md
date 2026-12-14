# dsh-guard-panel

DSH 设置页里的**「guard · 备份」**一栏。它只是 `dsh-guard` 备份引擎的一个窗口：

```
设置页这个面板 ── HTTP /dsh-guard/* ──▶ 本插件的服务端 ── execFile ──▶ dsh-guard backup … --json
```

面板**不自己读写备份目录**，也不实现恢复逻辑。权限、路径、硬链接树、trash、
pre-restore 都只由外面的 CLI 负责——所以它不可能和 CLI 对磁盘的判断不一致。

## 依赖

必须先有带 `backup` 子命令的 `dsh-guard`（本仓库的 `dsh-guard` 会把 `backup` 转给
同目录的 `guard-backup.sh`，所以 `./install.sh` 要把**两个**文件都装到 `~/.local/bin`）。

CLI 的查找顺序：

1. `$DSH_GUARD_BIN`（只要设了就以它为准，指错了不会回退——免得你以为在用自己的那份）
2. `~/.local/bin/dsh-guard`
3. `PATH` 里的 `dsh-guard`

找不到就返回 503，面板整块显示「dsh-guard 未安装」，**不报错、不白屏**。

## 装

**先确认装在哪个 profile**：设置页只显示当前运行 profile 里的插件。DSH Desktop 默认是
`desktop`（`~/.dsh/profiles/desktop`），`dsh web` 通常是 `web`；装错 profile 设置里不会出现。

### DSH 0.3+（含桌面版）：走插件管理器

`dsh-guard-panel/` 本身就是一个 bundle（`dsh.bundle.patch` → `cordis.patch.yml`）。把整个目录拷到
`~/.dsh/local-packages/dsh-guard-panel/`，然后在 profile 的 `package.json` 里登记：

```json
{
  "dependencies": {
    "dsh-guard-panel": "link:C:/Users/<you>/.dsh/local-packages/dsh-guard-panel"
  },
  "dsh": {
    "profile": {
      "bundles": ["@deepseek-ai/dsh-base", "@deepseek-ai/dsh-web-app", "dsh-guard-panel"]
    }
  }
}
```

也可以直接对 `dsh-guard-panel` 目录调用 `plugin_manager` 的 `install_bundle`。装完**重启 DSH**。

> 注意：DSH 0.3 用 pnpm 管 profile 依赖。不在 `dependencies` 里的手工插件，下次 pnpm 安装时会被
> 挪进 `node_modules/.ignored/` —— 本地插件都登记成 `link:` 最稳。

### 手工方式（旧版 / 不想动 pnpm）

```bash
# 1. 放进 profile 的 node_modules（纯 JS，无构建、无依赖）
mkdir -p ~/.dsh/profiles/<profile>/node_modules/dsh-guard-panel
cp package.json index.js client.js README.md ~/.dsh/profiles/<profile>/node_modules/dsh-guard-panel/

# 2. 在 ~/.dsh/profiles/<profile>/cordis.patch.yml 末尾加
- insert: {id: guard-panel, name: dsh-guard-panel}

# 3. 重启/刷新（服务端路由要重启才在；客户端要刷新页面）
```

### Windows：还需要一个能被 `execFile` 执行的 CLI 入口

面板调用 `dsh-guard backup … --json`，而 Windows 上没有无扩展名的 `dsh-guard` 脚本，
Node 的 `execFile` 也不能直接起 `.cmd`。做法是用 `windows/dsh-guard-shim.cs` 编译一个原生入口
放到 `%USERPROFILE%\.local\bin\`（`resolveBin()` 的第二个查找位置）：

```powershell
New-Item -ItemType Directory -Force "$env:USERPROFILE\.local\bin" | Out-Null
Add-Type -TypeDefinition (Get-Content windows\dsh-guard-shim.cs -Raw) `
  -OutputAssembly "$env:USERPROFILE\.local\bin\dsh-guard.exe" -OutputType ConsoleApplication -Language CSharp
Copy-Item "$env:USERPROFILE\.local\bin\dsh-guard.exe" "$env:USERPROFILE\.local\bin\dsh-guard" -Force
```

也可以设用户级环境变量 `DSH_GUARD_BIN=%USERPROFILE%\.local\bin\dsh-guard.exe`（需重启 DSH 生效）。
细节见 `windows/FIXES-1.3.0-Windows.md`。
## 路由

服务端注册**前缀路由** `/dsh-guard`，全部返回 `application/json; charset=utf-8`。

| 方法 | 路径 | 干什么 | CLI |
|---|---|---|---|
| GET | `/dsh-guard/snapshots` | 列快照 | `backup list --json` |
| POST | `/dsh-guard/create?reason=manual` | 建一份 | `backup create --reason <…> --json` |
| POST | `/dsh-guard/delete?id=<id>` | 删除（只进 trash/） | `backup delete <id> --json` |
| POST | `/dsh-guard/verify?id=<id>` | 校验 | `backup verify <id> --json` |
| POST | `/dsh-guard/restore?id=<id>&dryRun=1` | 预览要改哪些文件 | `backup restore <id> --dry-run --json` |
| POST | `/dsh-guard/restore?id=<id>&yes=1` | 真的恢复 | `backup restore <id> --yes --json` |

返回形状：

- 列表：`{ok:true, snapshots:[…]}` — CLI 回数组或回 `{snapshots:[…]}` 都认
  （`guard-backup.sh` 实际回的是 `{ok,count,backups:[…]}`，面板按这个键取）
- 其余：`{ok:true, result:<CLI 的 JSON 原样>}`
- 失败：`{ok:false, error:"…"}`

状态码：CLI 不在 → **503**（`dsh-guard 未安装`）；超时 30 s → **504**；
CLI 输出不是 JSON → **500**；CLI 退出码 2（用法）→ 400、3（不存在）→ 404；
其余非零 → 500。`reason` 不传默认 `manual`。

面板如实转述 CLI 的判断，不自己编结论：

- `create` 可能回 `{"ok":true,"skipped":"no-change"}`（树没变）——面板会显示
  「这次没建快照：no-change」，不会假装备份成功。
- `restore --dry-run` 回的是 `{items:[{item,added,changed,deleted}], added, changed, deleted}`。
  预览里的总数是 **added+changed+deleted**（`changed` 只是「改动」那一类），
  并且逐项列出 `diary：新增 0，改动 1，删除 1`。
- `restore --yes` 回 `preRestore`，面板把那句「当前内容已放到 …（没删）」直接显示出来。
- `verify` 成功回 `{ok:true,files,bytes,configCompressor,lastGood}`；失败时 CLI 是
  `{"ok":false,"error":…}` + 退出码 1（不存在是 3），面板照实显示 CLI 的原话。

## 三条安全约定

1. **恢复必须点名模式**。只给 `id` 的 `/restore` 一律 400——恢复会写盘，
   不能因为「请求格式正确」就发生。`dryRun=1` 与 `yes=1` 也不许同时给。
2. **argv 数组，不是 shell 字符串**。`execFile(cli, ['backup','restore', id, …])`，
   `id` 来自查询串，shell 拼串就是注入。以 `-` 开头的 `id` 直接 400，
   否则它会被 CLI 当成参数读掉（`rm` 的那类事故）。
3. **组件永不抛错**。三层：fetch/按钮回调全部 catch（`request()` 永远 resolve，
   永不 reject）、渲染体整块 try/catch、外面再包一个 ErrorBoundary。
   任何一层出事都只显示一块红色提示，设置页本身照常。

## 测试

```bash
node dsh-guard-panel/test.mjs      # 零依赖，69 条断言
```

- 服务端：假 `ctx` 装路由 → stub CLI（临时目录里的 `sh` 脚本，经 `DSH_GUARD_BIN` 指过去）
  → 断言转发出去的 argv、以及 400/503/504/500/404 的映射。
- 客户端：`node --check`，再用极简 React 桩（`createElement`/`useState`/`useEffect`）
  渲染一次；把 `fetch` 打成「拒绝」和「503」两条路，确认不抛错、无未处理 rejection、
  503 走的是 `cliMissing` 分支；再用一个「会把 setState 落地」的桩点一遍真实流程
  （选行 → 恢复先发 dry-run → 预览显示 added+changed+deleted 与逐项明细、此时不发 yes），最后验证
  `apply` 把这一节注册成 `settings.section` 且 `label()` 是「guard · 备份」。
- 全程 `mkdtemp`，不碰 `~/.dsh`、不联网。

测试专用环境变量：`DSH_GUARD_PANEL_TIMEOUT_MS`（默认 30000，用来在 300 ms 内验证 504）。

## 会咬人的地方

- **CLI 版本要够新**。旧版 `dsh-guard` 没有 `backup` 子命令，`backup list --json`
  只会打 usage 并以非零码退出；面板会显示「CLI 已找到但读不到列表」+ 一条 500 的说明。
  本仓库的 `dsh-guard` 只是把 `backup` 转给同目录的 `guard-backup.sh`，
  所以 `./install.sh` 必须把两个文件都装进 `~/.local/bin`——只更新主脚本会得到
  「备份功能没安装」。
- **CLI 的 `--json` 必须真的单行 JSON 且在 stdout**。人读信息请走 stderr/guard.log
  （`guard-backup.sh` 正是这样分的：`say` 在 `--json` 时闭嘴，`note` 走 stderr）。
- **恢复后要重启 harness**：面板只负责写回文件，进程里跑着的还是旧配置。
- 面板不缓存：每次刷新/操作都是一次 CLI 调用（`rsync -an` + `tar` 在真实数据上
  可能花几百毫秒，恢复更有几秒），期间按钮变灰。

---

## 用户怎么用（写给面板使用者）

1. **备份在哪**：设置 → guard · 备份 的「位置」那一行就是备份目录；点「打开目录」能在文件管理器里看到每一张快照。
2. **现在备份**：点「现在备份」。第一张约 100 MB（配置 + 会话），之后只增改动部分，几乎不占空间。
3. **换保存位置**：点「更改」选一个新目录，或直接改输入框里的路径再保存。**只影响之后的备份**，已有快照留在原处；要连历史一起搬，先把旧目录整个挪过去，再把位置指过去。
4. **「含凭据」是什么意思**：默认会把登录凭据（`.credentials.yaml`）一起备份，这样恢复后还能直接登录。不想让凭据进备份，就把「包含登录凭据」关掉——**下一次备份起生效**，已有快照不变。
5. **删除 / 恢复**：删除只是把快照移到 `trash/`，可以找回；恢复前会自动把当前内容存到 `pre-restore-<时间>/`，所以恢复本身也是可退回的。
6. **定时备份**：让帮你维护这台机器的人跑一次 `dsh-guard install.sh --timer`，之后每天自动备份；没有变化会自动跳过。

## How to use (English)

1. **Where backups live** — the "Location" row shows the folder; "Reveal folder" opens it.
2. **Back up now** — the first snapshot is ~100 MB (config + sessions); later ones only add what changed.
3. **Change location** — edit the path (or pick a folder) and save. Only *future* backups move; existing snapshots stay.
4. **"creds" badge** — the snapshot contains `.credentials.yaml`. Turn off "Include credentials" to exclude it from the *next* backup; existing snapshots are unchanged.
5. **Delete / Restore** — delete moves the snapshot to `trash/`; restore first saves the current state to `pre-restore-<time>/`, so it is reversible too.
