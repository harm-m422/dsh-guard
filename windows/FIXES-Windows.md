# dsh-guard 1.2.8 · 本机（Windows）修复记录

> 记录时间：2026-11-29  
> 修复对象：`I:\dsh-guard-win-1.2.8\windows\dsh-guard.ps1`、`windows\test.ps1`、`sha256sums.txt`  
> 结论：修复后 `test.ps1` **11/11 passed**，`dsh-guard.cmd -Check` 本机 4 个插件全部 `ok`。

## 一、本机环境

| 项目 | 值 |
|---|---|
| OS | Windows 11（NT 10.0.26320） |
| PowerShell | **Windows PowerShell 5.1.26100.10021**（本机没有 pwsh 7） |
| bash / python3 | **都没有**（python3 只有 WindowsApps 存根，WSL 未安装发行版） |
| rsync / zstd / git | 都没有 |
| 桌面版 | DeepSeek Harness 44.7.0（`%LOCALAPPDATA%\Programs\DeepSeek Harness\DeepSeek Harness.exe`） |

## 二、修复后的验证结果

```
powershell -NoProfile -ExecutionPolicy Bypass -File windows\test.ps1
→ 11/11 passed

windows\dsh-guard.cmd -Check
→ engine : dsh-version-panel   ok
  engine : dsh-plugin-shelf    ok
  engine : dsh-liquid          ok
  engine : dsh-temperature     ok
```

`dsh-guard-panel`（可选设置页面板）单独 import 测试：`PANEL-OK`，本身没有错误。

---

## 三、发现的问题与修复

### 问题 1（最严重）：插件体检把所有正常插件误报为 `fail`

**现象**：`-Check` 输出 4 个插件全部 `fail`，`detail` 为空。实际这些插件都能正常加载。

**根因**：`dsh-guard.ps1` 的 `Test-Plugin` 用

```powershell
$out = & $runtime -e $code 2>&1
```

在 **PowerShell 5.1 的 `.ps1` 文件里**，用调用运算符抓 Electron / GUI 程序的 stdout 拿不到任何内容，`$LASTEXITCODE` 也为空，于是每个插件都被判成 `fail`。

**修复**：改成「写临时 `.mjs` → `Start-Process` 重定向输出到文件 → 读文件」：

```powershell
$jsText = "import('$url').then(()=>{console.log('ok');process.exit(0)}).catch(e=>{...exit(1)})"
[System.IO.File]::WriteAllText($js, $jsText, UTF8NoBOM)
$env:ELECTRON_RUN_AS_NODE = "1"
$p = Start-Process -FilePath $runtime -ArgumentList @($js) -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $outFile -RedirectStandardError $errFile
$ok = ($p.ExitCode -eq 0)
```

**验证**：修复后 `-Check` 4 个插件全部 `ok 可加载`。

---

### 问题 2：`test.ps1` 写死调用 `pwsh`，本机没有

**现象**：`& pwsh` 抛 `CommandNotFoundException`，测试直接退出（exit 1、无输出）。

**根因**：测试脚本内 `Run-Guard` 硬编码 `& pwsh -NoProfile -File $guard ...`，只在 PowerShell 7 环境可用。

**修复**：启动时自动检测，优先 `pwsh`，退回 `powershell`：

```powershell
$psExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { (Get-Command pwsh).Source }
         elseif (Get-Command powershell -ErrorAction SilentlyContinue) { (Get-Command powershell).Source }
         else { "" }
```

---

### 问题 3：宽限期测试依赖 `bash` + `python3`，本机都没有

**现象**：`New-FakeApp` 生成 bash 脚本 + `python3 -m http.server`，本机无 bash/python3，无法模拟被启动的 app。

**修复**：`New-FakeApp` 检测 bash：
- 有 bash：保持原来的 bash + python3 方案；
- 没有 bash：生成 **Windows 原生 `.cmd` + PowerShell `TcpListener`** 的 fake app（`.cmd` 先 `echo "dsh web: http://127.0.0.1:<port>/..."`，再起 TcpListener 应答 HTTP 200）。

`Get-FreePort` 从 `bash ss` 改为 `System.Net.Sockets.TcpListener` 试绑定探测；`Stop-FakeApp` 从 `pkill` 改为 `Get-NetTCPConnection -LocalPort` 按端口 `Stop-Process`。

---

### 问题 4：`-NoLaunch` 弹 MessageBox 把测试卡死

**现象**：快照测试调用 `-NoLaunch` 时，`dsh-guard.ps1` 发现坏插件后弹出「这些插件无法被加载」对话框，等待点击，无人值守测试永久挂起。

**根因**：`-NoLaunch` 仍走弹窗分支，测试环境没有交互桌面。

**修复**：
- `dsh-guard.ps1` 新增 `[switch]$NoPopup`；两处 `MessageBox` 判断改为 `if ($IsWindows -ne $false -and -not $NoPopup)`，被跳过时改为 `Write-Host` 输出；
- `test.ps1` 的 `Run-Guard` 统一传 `-NoPopup`。

正式双击 `dsh-guard.cmd` 时不传 `-NoPopup`，弹窗行为保持不变。

---

### 问题 5：测试进程被 stdout 管道卡死

**现象**：宽限期稳定测试中，`dsh-guard.ps1` 已经退出，但 `test.ps1` 卡在 `& ... | Out-String` 永远不返回。

**根因**：`dsh-guard.ps1` 启动的 fake app（`cmd.exe` → `powershell`）继承了 stdout 管道写端，只要 fake app 活着，管道就不关闭，`Out-String` 一直等。

**修复**：`Run-Guard` 改用 .NET `Process` + 异步读 + 有超时的 `WaitForExit(180000)`：

```powershell
$proc = [System.Diagnostics.Process]::Start($psi)
$outTask = $proc.StandardOutput.ReadToEndAsync()
$errTask = $proc.StandardError.ReadToEndAsync()
$proc.WaitForExit(180000) | Out-Null
if (-not $proc.HasExited) { $proc.Kill(); $proc.WaitForExit(3000) }
$out = if ($outTask.Wait(5000)) { $outTask.Result } else { "" }
```

---

### 问题 6：`Start-Process -PassThru` 的 `ExitCode` 在 PS 5.1 下为 `$null`

**现象**：「宽限期：稳定服务才算好」一项 FAIL，detail 显示「退出码 」为空；但 `last-good` 已正确写入。

**根因**：PowerShell 5.1 的 `Start-Process -PassThru` 走 ShellExecute 路径时，进程对象的 `ExitCode` 不填充（`$null`），导致 `$r.code -eq 0` 误判。

**修复**：同问题 5，`Run-Guard` 直接用 .NET `Process`，`ExitCode` 可靠。

---

### 问题 7：`Start-AppWithLog` 缺 `-NoNewWindow`

**现象**：非交互上下文（无桌面会话）启动 fake `.cmd` 时，`Start-Process` 可能失败或行为不稳定。

**修复**：`Start-Process` 加 `-NoNewWindow`。对正式启动的 GUI 主程序没有影响，对 `.cmd` 测试替身更稳。

---

## 四、次要问题

1. **`sha256sums.txt` 里中文文件名是 GBK 编码**：原文件里 `接口-备份.md` 一行用 GBK 字节写入，UTF-8 读取时变成 `鎺ュ彛-澶囦唤.md`，校验会显示 MISSING。已用 UTF-8 重新生成整份 `sha256sums.txt`。
2. **控制台中文偶发乱码**：`dsh-guard.cmd` 已 `chcp 65001`，但 PowerShell 5.1 把输出重定向到文件时按 GBK 写，读回来像乱码；真实双击窗口里通常显示正常。不影响功能。

## 五、修改过的文件

| 文件 | 修改 |
|---|---|
| `windows/dsh-guard.ps1` | `Test-Plugin` 改临时 `.mjs` + 重定向；新增 `-NoPopup`；`Start-AppWithLog` 加 `-NoNewWindow` |
| `windows/test.ps1` | pwsh 自动检测；宽限期测试跨平台（`.cmd`+`TcpListener`）；`Run-Guard` 用 .NET Process；`Stop-FakeApp` 按端口清理；`-NoPopup` |
| `sha256sums.txt` | 按修改后文件重新生成（UTF-8 文件名） |

## 六、怎么用

```powershell
# 体检（只读）
windows\dsh-guard.cmd -Check

# 全部 11 项测试
powershell -NoProfile -ExecutionPolicy Bypass -File windows\test.ps1

# 守护启动（体检 → 停用坏插件 → 启动桌面版）
windows\dsh-guard.cmd
```

回滚：`%USERPROFILE%\.dsh\guard-snapshots\` 里有每次停用前的快照。

## 七、已知限制

- 这些修复只针对 Windows 路径；`guard-backup.sh` 备份功能仍需要 WSL 或 Git Bash（本机两者都没有）。
- `dsh-guard-panel` 设置页面板 import 正常，但尚未安装；需要时按 `START-HERE-WINDOWS.md` 第三节装。
- `test.ps1` 的「宽限期」测试模拟的是 HTTP 端口健康检查，不覆盖真实桌面版的插件热加载行为。
