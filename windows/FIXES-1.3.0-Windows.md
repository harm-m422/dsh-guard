# dsh-guard 1.3.0 · 本机 Windows 热修（PS 5.1）

> 修复时间：2026-12-11
> 修复对象：`windows\dsh-guard-backup.ps1`、`windows\dsh-guard.cmd`
> 验证：`test.ps1` **11/11 passed**、`test-backup.ps1` **83/83 passed**（Windows 11 + Windows PowerShell 5.1，本机）

## 一、修了什么

### 问题 1（阻断功能）：`guard-backup.cmd create` 永远失败

**现象**

```
dsh-guard-backup: 配置包生成失败：Unable to find type [IO.Compression.ZipArchiveMode].
{"ok":false,"error":"配置包生成失败：Unable to find type [IO.Compression.ZipArchiveMode]."}
```

`create` 退出码 1，`tree\` 被丢进 `trash\partial-*`，`last-good` 永远写不出来 —— 也就是 1.3.0 的备份功能在本机**完全不能用**。

**根因**：`Write-ConfigZip` 只做了

```powershell
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [IO.Compression.ZipFile]::Open($zip, [IO.Compression.ZipArchiveMode]::Create)
```

Windows PowerShell 5.1 里 `System.IO.Compression.FileSystem` 能加载（`ZipFile` 类型可用），但**不会**把 `System.IO.Compression` 里的枚举 `ZipArchiveMode` / `CompressionLevel` 带进来，所以解析 `[IO.Compression.ZipArchiveMode]` 时抛 `Unable to find type`。

**修复**：先显式加载 `System.IO.Compression`，再加载 `FileSystem`：

```powershell
try { Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop } catch { }
try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop } catch { }
$archive = [IO.Compression.ZipFile]::Open($zip, [IO.Compression.ZipArchiveMode]::Create)
```

### 问题 2（视觉/噪音）：`dsh-guard.cmd` 的中文注释在 cmd.exe 里炸成报错

**现象**：双击或 `cmd /c windows\dsh-guard.cmd -Check`，控制台先吐两行：

```
'停用，再启动桌面版。' is not recognized as an internal or external command
'…启动：dsh-guard.cmd' is not recognized as an internal or external command
```

体检本身仍然跑完，但这两行像是“坏了”。

**根因**：`dsh-guard.cmd` 是 **UTF-8 无 BOM**，`rem` 注释里写中文；cmd.exe 按 OEM 代码页（简中 = 936/GBK）逐字节解析，UTF-8 的三字节汉字被两两配对，行尾的 `。`（`E3 80 82`）把 CR 吞进 GBK 双字节字符，剩下的 `rem` 文本被当成命令执行。

**修复**：`rem` 注释改成纯 ASCII（和 1.1.1 的写法一致），并在开头加 `chcp 65001 >nul`，让 PowerShell 输出的中文（`可加载`）在控制台正常显示。

```bat
@echo off
chcp 65001 >nul
rem Double-click or run from a shortcut: health-check the profile plugins,
rem disable the ones that cannot load, then launch the desktop app.
rem Check only, no launch: dsh-guard.cmd -Check
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0dsh-guard.ps1" %*
if errorlevel 1 pause
```

## 二、没有改的部分

- `dsh-guard.ps1`、`test.ps1`：1.3.0 自带的 1.2.8 修复仍在，`-Check` 本机 4 个插件全部 `ok 可加载`。
- `dsh-guard.cmd` 的行为不变：`-Check` / `-NoLaunch` / 无参数三种用法、失败时 `pause` 都保留。
- 所有 `.ps1` 仍是 **UTF-8 with BOM** —— 这条别动：PS 5.1 把无 BOM 的 UTF-8 按 ANSI 读，中文会变成乱码进而解析失败。

## 三、回滚

升级前把旧安装目录整目录备份成 `%USERPROFILE%\.dsh\guard.bak-<升级时间戳>\`；要回滚就把它拷回 `%USERPROFILE%\.dsh\guard\`。
