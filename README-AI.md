# 给 AI 的安装说明：dsh-guard

> 这份文档是给 **AI agent** 看的：每一步都有确切命令和验收标准，照着做即可，不要即兴发挥。
> 用户通常会说：「按这份说明把 dsh-guard 装到我的机器上」。

> ⚠️ **它不是插件，装不进插件目录。**
> 仓库里没有 `package.json`，所以 `plugin_manager` / `install_bundle` / 插件管理器的
> 「安装」按钮**对它全部无效** —— 不要尝试，也不要把这当成安装失败。
> 它必须跑在 harness 进程外面（做成插件，最需要它的时候它自己也不在）。
> **唯一正确的装法是 `./install.sh`**；Windows 走 `windows\dsh-guard.ps1`。

## 它是什么

一个**进程外**的 DSH 插件体检与启动自愈工具。

- `dsh-guard --check`：列出 profile 里每个插件能不能被装起来（YAML 能否解析、入口能否 import、版本、启用状态）。
- `dsh-guard --heal-log <日志>`：从启动日志里认出是哪个插件让 web boot 失败，只给它插一行 `disabled: true`（动手前先落一份快照到 `$DSH_HOME/guard-snapshots/`），然后弹窗告知。
- `dsh-guard`：前台启动 `dsh web`，启动失败时自动停用肇事插件并重启一次。

**它不能做什么**（不要向用户承诺）：不能在应用内显示告示（启动失败时应用根本没挂载）；这个 bash 脚本不支持 Windows（Windows 走 `windows\dsh-guard.ps1`）；不会替你更新插件。

## 前置检查（先做，失败就停）

```bash
command -v bash python3 >/dev/null && echo ok
python3 -c "import yaml" 2>/dev/null && echo yaml-ok || echo "yaml 缺失：体检的 YAML 校验会跳过，其余功能不受影响"
test -d "$HOME/.dsh" && echo dsh-home-ok || echo "还没有 ~/.dsh：先让用户启动一次 DSH 再装"
```

若系统是 Windows：**不要装 Linux 版**，改走文末「Windows 桌面版」那一节（`windows\dsh-guard.ps1`）。

## 安装（三条命令）

```bash
cd <解压后的目录>
chmod +x install.sh dsh-guard
./install.sh --desktop
```

`install.sh` 会：把 `dsh-guard` 装到 `~/.local/bin`、立刻跑一次体检、建桌面入口「DSH（守护启动）」。

### 更新

```bash
rm -rf dsh-guard && unzip dsh-guard-X.Y.Z.zip
cd dsh-guard && ./install.sh --desktop
```

**不要直接 `unzip` 覆盖**：文件已存在时它交互式问 `replace?`，非交互下读不到输入会以 **exit 1** 失败，
`&&` 链直接断。**也不要以为解压就等于更新** —— `install.sh` 是拷贝，不重跑就还是旧版本。
它**不会**修改用户的其它插件配置，也**不会**用 sudo。

## 验收（全过才算装好）

```bash
~/.local/bin/dsh-guard --check        # 应打印每一行 engine 与 yaml ok
test -x ~/.local/bin/dsh-guard && echo binary-ok
```

守护启动（不带参数）会走三级阶梯：停用肇事插件 → 干净启动 → 校验 harness 并告知重装，每级等 120 秒。想缩短等待用 `DSH_HEALTH_TIMEOUT=20`，换端口用 `DSH_WEB_PORT=3081`。

`--check` 的正常输出形如：

```
profile : /home/<user>/.dsh/profiles/web
patch   : .../cordis.patch.yml
yaml    : ok (11 rows)
engine  : dsh-memory    enabled  v1.4.0  可加载（./index.js）
engine  : dsh-liquid    enabled  v3.0.0  可加载（lib/index.js）
```

若某行出现「加载失败 -> …」，**把这一行原样报告给用户**，不要自行卸载任何插件。

## 接到启动路径（二选一，问用户偏好）

1. **用新入口**：以后从「DSH（守护启动）」启动，而不是原来的开关。
2. **接进现有启动脚本**（用户已有 `~/.local/bin/dsh-toggle.sh` 时）：在该脚本「启动成功」之后加一段
   `~/.local/bin/dsh-guard --heal-log ~/.cache/dsh-desktop/dsh-web.log`，命中即表示有插件拖垮了启动、已被停用。

改用户脚本前**先备份**（`cp script script.bak-$(date +%Y%m%d)`），改完 `bash -n` 验语法。

## 备份（1.2 起）

`dsh-guard backup …` 是硬链接快照，不是压缩存档（原因见 `接口-备份.md`：压缩比天花板 2.2×，
而会话日志本身就是 zstd）。

```bash
dsh-guard backup create --reason manual     # 拍一张（首次约 100 MB，之后增量≈0）
dsh-guard backup list --json                # 键是 backups[]
dsh-guard backup verify <id>                # 通过才进 last-good
dsh-guard backup restore <id> --dry-run     # 先看会改什么（默认就是 dry-run）
dsh-guard backup restore <id> --yes         # 当前内容先进 pre-restore-<stamp>/
dsh-guard backup delete <id>                # 进 trash/，不删
dsh-guard backup auto                       # 定时器用：无变化 → skipped=no-change
```

定时：`./install.sh --timer`（systemd --user，每天一次）。
设置页：装 `dsh-guard-panel` 插件后，设置里出现「guard · 备份」，只通过 CLI 工作。

**恢复只依赖 rsync + tar + zstd/gzip**；任何第三方压缩器都不在恢复路径上。

## 卸载

```bash
./install.sh --uninstall
```

只删二进制与桌面入口；`$DSH_HOME/guard-snapshots/` 里的快照不动。

## 失败时怎么回报

- `--check` 抛错 → 贴完整 stderr。
- 插件「加载失败」→ 贴那一行（插件名 + 版本 + 错误前 160 字）。
- 已装但用户说没效果 → 确认他们**从哪个入口启动**的：只有走 dsh-guard（或接进启动脚本）时才有自愈。

## 给用户的模板句（可直接粘给别的 AI）

> 我有一份 dsh-guard 的压缩包。请按 `README-AI.md` 把它装到我的机器上：
> 先做前置检查，再运行 `./install.sh --desktop`，然后跑 `~/.local/bin/dsh-guard --check`
> 把完整输出贴给我。全程不要用 sudo，不要改我其它插件的配置。

---

## Windows 桌面版（另一个实现，不是同一份脚本）

Windows 上没有 bash，桌面版从快捷方式启动、也没有控制台 —— 所以那边**不靠读控制台日志**，
改成：**启动前体检** + **自己启动并把输出重定向到文件**，再按和 Linux 一样的阶梯恢复：

- 用桌面版自己的运行时（Electron 的 Node）把 profile 里每个插件 import 一次；
- 导不进来就说明它一定会把启动拖垮 —— 先在 `cordis.patch.yml` 里停用它（只插一行，动手前落一份快照）；
- 自己启动桌面版、把输出重定向到文件，从里面接住**系统分配**的端口；
- 起不来就从输出里认出被点名的插件再停用；仍不行就干净启动；最后校验安装、建议重装；
- 「起来了」还要过**宽限期**（`-GraceSec`，默认 120 秒）才算好，只有通过才写 `last-good`。

### 给 AI 的步骤

```powershell
cd <解压后>\windows
powershell -NoProfile -ExecutionPolicy Bypass -File .\dsh-guard.ps1 -Check
```

`-Check` 只体检、不改任何文件。确认输出里没有 `fail` 之后：

```powershell
.\dsh-guard.cmd            # 体检 → 停用坏插件 → 启动桌面版
.\dsh-guard.cmd -NoLaunch  # 体检 → 停用，但不启动
.\dsh-guard.cmd -DshHome "D:\my\.dsh"   # 桌面版数据目录不在默认位置时
```

默认数据目录：`%USERPROFILE%\.dsh\profiles\web\cordis.patch.yml`。
找不到时脚本会直接说“没有找到 profile”，**不要猜路径**，让用户告诉你 `%USERPROFILE%\.dsh` 是否存在。

### 自检（可选）

```powershell
pwsh -NoProfile -File .\test.ps1    # 11 项，只跑逻辑层，不会真的启动桌面版
```

### 验收

`-Check` 输出形如：

```
profile : C:\Users\me\.dsh\profiles\web\cordis.patch.yml
runtime : C:\Users\me\AppData\Local\Programs\DeepSeek Harness\DeepSeek Harness.exe
engine  : dsh-memory        ok  可加载
engine  : @deepseek-ai/...  core（在桌面版安装目录里）
```

### 它怎么判断“起没起来”

桌面版的端口是**系统分配**的（官方文档：Desktop 默认监听系统分配的端口，profile 配置可覆盖），
配置里查不到。所以脚本自己启动桌面版并重定向输出，从这一行里取端口：

```
dsh web: http://127.0.0.1:<PORT>/?token=...
```

拿到端口就对它发一个 HTTP 请求；**通了还不算完** —— 还要在宽限期（`-GraceSec`，默认 120 秒）里
持续确认进程没退、端口没掉。120 秒还没通算失败。

### 三级阶梯

1. 启动前体检：导不进来的插件先停用；
2. 启动 → 等 120 秒 → 日志点名了某个插件就停用它再等 120 秒；
3. 还不行 → 干净启动（停用全部第三方插件）再等 120 秒；
4. 仍失败 → 校验安装目录与日志，弹窗「harness 可能彻底损坏，建议重新装」。

`-WaitSec 30` 可以缩短等待，调试时很有用。

### 设置页面板（可选，「guard · 备份」）

设置里的备份页是独立插件 `dsh-guard-panel`，不随 CLI 安装。要点：

- **Desktop 用的 profile 是 `desktop`**（`~/.dsh/profiles/desktop`），不是 `web`；装错 profile 不会显示。
  `dsh-guard.ps1` 的 `-ProfileName` 默认是 `web`，体检桌面版时传 `-ProfileName desktop`。
- DSH 0.3+ 用 pnpm 管 profile 依赖：把 `dsh-guard-panel/` 拷到 `~/.dsh/local-packages/`，在 profile 的
  `package.json` 里登记 `"dsh-guard-panel": "link:..."` 并加入 `dsh.profile.bundles`，然后重启 DSH
  （或直接用插件管理器的 `install_bundle`）。
- Windows 上还要一个能被 `execFile` 执行的 CLI 入口：用 `windows/dsh-guard-shim.cs` 编出
  `%USERPROFILE%\.local\bin\dsh-guard.exe` 并复制一份无扩展名的 `dsh-guard`（或设 `DSH_GUARD_BIN`）。

完整步骤和验证见 `dsh-guard-panel/README.md` 与 `windows/FIXES-1.3.0-Windows.md` 第四节。
### 已知限制

- 桌面版安装位置按三个常见路径找；不在其中就传 `-AppPath`。
- 只拦「导入失败」与「启动超时」；插件装上后工具报错这类它看不见。
- 假阳性的代价很低：停用只插一行，改动前的原文留在 `$DSH_HOME/guard-snapshots/`，随时可以删掉那行恢复。
