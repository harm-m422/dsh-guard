# test-backup.ps1 — dsh-guard-backup.ps1 的测试。
#
# 全部在 %TEMP% 下的临时目录里跑，绝不碰真实的 %USERPROFILE%\.dsh：
# 每次调用子进程都显式设 DSH_HOME，并清掉 DSH_BACKUP_*，跑完删临时目录。
#
# 在 Linux 上也能跑（pwsh 7 + ext4 硬链接可用），但**它不能代替 Windows 实测**：
# NTFS 的硬链接、"跨卷退回复制"、Compress-Archive 的字符集/长路径，只有真 Windows 能验。
#
#   pwsh -NoProfile -File test-backup.ps1
$ErrorActionPreference = "Stop"

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$engine = Join-Path $here "dsh-guard-backup.ps1"
$results = @()
$script:runs = @()

# 本机可能只有 Windows PowerShell 5.1（没有 pwsh 7）。优先 pwsh，退回 powershell。
$psCmd = Get-Command pwsh -ErrorAction SilentlyContinue
if (-not $psCmd) { $psCmd = Get-Command powershell -ErrorAction SilentlyContinue }
$script:psExe = ""
if ($psCmd) { $script:psExe = $psCmd.Source }

$script:EnvKeys = @("DSH_HOME", "DSH_BACKUP_ROOT", "DSH_BACKUP_KEEP", "DSH_BACKUP_MAX_GB",
  "DSH_BACKUP_MIN_HOURS", "DSH_BACKUP_INCLUDE_SECRETS", "DSH_GUARD_LOG", "DSH_PROFILE_DIR")

$script:LinkCountLoaded = $false

function Check([string]$name, [bool]$ok, [string]$detail = "") {
  $script:results += [pscustomobject]@{ ok = $ok; name = $name; detail = $detail }
}

function Get-Field($obj, [string]$name) {
  if ($null -eq $obj) { return $null }
  $p = $obj.PSObject.Properties[$name]
  if ($null -eq $p) { return $null }
  return $p.Value
}

function Get-Json($run) {
  if ($null -eq $run) { return $null }
  $lines = @($run.stdout -split "`r?`n" | Where-Object { $_.Trim() -ne "" })
  if ($lines.Count -eq 0) { return $null }
  try { return ($lines[0] | ConvertFrom-Json -ErrorAction Stop) } catch { return $null }
}

function Get-OutputLines($run) {
  return @($run.stdout -split "`r?`n" | Where-Object { $_.Trim() -ne "" })
}

# 子进程调用：显式控制环境变量，捕获 stdout / stderr / 退出码分开看（验证 stdout 纯度）。
function Invoke-Engine {
  param([string[]]$cmdArgs = @(), [hashtable]$envs = @(), [string]$label = "")

  $saved = @{}
  foreach ($k in $script:EnvKeys) {
    $saved[$k] = [Environment]::GetEnvironmentVariable($k)
    [Environment]::SetEnvironmentVariable($k, $null)
  }
  foreach ($k in $envs.Keys) { [Environment]::SetEnvironmentVariable($k, [string]$envs[$k]) }

  $out = ""
  $err = ""
  $code = -1
  try {
    if ($script:psExe -eq "") {
      $err = "no pwsh/powershell found"
    } else {
      $argList = @("-NoProfile", "-NonInteractive", "-File", $engine) + $cmdArgs
      $psi = New-Object System.Diagnostics.ProcessStartInfo
      $psi.FileName = $script:psExe
      $psi.Arguments = (($argList | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
      }) -join ' ')
      $psi.UseShellExecute = $false
      $psi.RedirectStandardOutput = $true
      $psi.RedirectStandardError = $true
      $psi.CreateNoWindow = $true
      $p = [System.Diagnostics.Process]::Start($psi)
      $outTask = $p.StandardOutput.ReadToEndAsync()
      $errTask = $p.StandardError.ReadToEndAsync()
      $p.WaitForExit(180000) | Out-Null
      if (-not $p.HasExited) {
        try { $p.Kill() } catch { }
        $p.WaitForExit(3000) | Out-Null
      }
      $out = if ($outTask.Wait(5000)) { $outTask.Result } else { "" }
      $err = if ($errTask.Wait(5000)) { $errTask.Result } else { "" }
      if ($p.HasExited) { $code = $p.ExitCode }
    }
  } finally {
    foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
  }

  $isJson = $false
  foreach ($a in $cmdArgs) { if ($a -eq "--json") { $isJson = $true } }
  $run = [pscustomobject]@{
    label = $label
    code = $code
    stdout = $out
    stderr = $err
    json = $isJson
    args = ($cmdArgs -join " ")
  }
  $script:runs += $run
  return $run
}

# 硬链接数：Windows 走 GetFileInformationByHandle，Unix 走 stat。返回 -1 表示查不到。
function Get-LinkCount([string]$path) {
  $onWindows = ($env:OS -eq "Windows_NT")
  if (-not $onWindows) {
    try { if ([IO.Path]::DirectorySeparatorChar -eq [char]'\') { $onWindows = $true } } catch { }
  }
  if ($onWindows) {
    if (-not $script:LinkCountLoaded) {
      $script:LinkCountLoaded = $true
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
public static class DshTestLinkCount {
  [StructLayout(LayoutKind.Sequential)]
  private struct BY_HANDLE_FILE_INFORMATION {
    public uint FileAttributes;
    public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
    public uint VolumeSerialNumber;
    public uint FileSizeHigh;
    public uint FileSizeLow;
    public uint NumberOfLinks;
    public uint FileIndexHigh;
    public uint FileIndexLow;
  }
  [DllImport("kernel32.dll", SetLastError = true)]
  private static extern bool GetFileInformationByHandle(SafeFileHandle h, out BY_HANDLE_FILE_INFORMATION info);
  public static int Get(string path) {
    using (var fs = new System.IO.FileStream(path, System.IO.FileMode.Open, System.IO.FileAccess.Read, System.IO.FileShare.ReadWrite)) {
      BY_HANDLE_FILE_INFORMATION info;
      if (!GetFileInformationByHandle(fs.SafeFileHandle, out info)) { return -1; }
      return (int)info.NumberOfLinks;
    }
  }
}
'@
    }
    try { return [DshTestLinkCount]::Get($path) } catch { return -1 }
  }
  $stat = Get-Command stat -ErrorAction SilentlyContinue
  if ($stat) {
    try { $n = & $stat.Source -c "%h" -- $path 2>$null } catch { $n = $null }
    if ($n -match '^\d+$') { return [int]$n }
  }
  try {
    $i = Get-Item -Force -LiteralPath $path
    if ($i.LinkType -eq "HardLink") { return 2 }
  } catch { }
  return -1
}

# 独立于引擎的文件统计（不调引擎，用来核对 manifest.files / bytes）。
function Get-RealFileStats([string]$root) {
  $count = 0
  $bytes = [long]0
  if (-not [IO.Directory]::Exists($root)) { return [pscustomobject]@{ count = 0; bytes = [long]0 } }
  $stack = New-Object System.Collections.Stack
  $stack.Push($root)
  while ($stack.Count -gt 0) {
    $d = [string]$stack.Pop()
    foreach ($e in [IO.Directory]::GetFileSystemEntries($d)) {
      $fi = New-Object System.IO.FileInfo $e
      if (($fi.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0) { $stack.Push($e) }
      else { $count = $count + 1; $bytes = $bytes + $fi.Length }
    }
  }
  return [pscustomobject]@{ count = $count; bytes = $bytes }
}

function New-Sandbox([string]$tag) {
  $root = Join-Path ([System.IO.Path]::GetTempPath()) ("winbackup-" + $tag + "-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
  $dshHome = Join-Path $root ".dsh"
  $files = @{
    "profiles/web/cordis.patch.yml" = "id: demo-plugin`nname: demo-plugin`n"
    "profiles/web/package.json" = '{"name":"web-profile","version":"1.0.0"}' + "`n"
    "profiles/web/node_modules/demo/package.json" = '{"name":"demo","version":"1.0.0"}' + "`n"
    "sessions/s1.jsonl" = '{"role":"user","text":"hello"}' + "`n"
    "sessions/s2.jsonl" = '{"role":"assistant","text":"hi"}' + "`n"
    "diary/2026-11-28.json" = '{"title":"day"}' + "`n"
    "skills/skill-a/SKILL.md" = "# skill a`n"
    "temperature/temperature.json" = '{"value":0.6}' + "`n"
    "plugin-shelf/plugin-shelf.json" = '{"plugins":[]}' + "`n"
    ".credentials.yaml" = "apiKey: SECRET-MARKER-1`n"
    "attachments/big.bin" = "ATTACHMENT-DO-NOT-BACKUP"
    "rea-engines/engine.bin" = "REA-ENGINE"
    "rea-jdk/jdk.zip" = "JDK"
    "cache/cache.bin" = "CACHE"
    "guard/notes.txt" = "GUARD-NOTES"
    ".trash/old.txt" = "TRASH"
  }
  foreach ($rel in $files.Keys) {
    $p = [IO.Path]::Combine($dshHome, $rel.Replace('/', [IO.Path]::DirectorySeparatorChar))
    $dir = [IO.Path]::GetDirectoryName($p)
    if (-not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    [IO.File]::WriteAllText($p, $files[$rel], (New-Object System.Text.UTF8Encoding($false)))
  }
  return [pscustomobject]@{
    root = $root
    dshHome = $dshHome
    backupRoot = [IO.Path]::Combine([IO.Path]::Combine($dshHome, "guard"), "backups")
  }
}

if (-not (Test-Path -LiteralPath $engine)) {
  Write-Host ("缺少引擎: " + $engine)
  exit 1
}
if ($script:psExe -eq "") {
  Write-Host "找不到 pwsh / powershell，无法跑测试"
  exit 1
}

$sandboxes = @()

try {
  # ── 1. create：目录结构与 manifest 字段 ─────────────────────────────────
  $box = New-Sandbox "a"
  $sandboxes += $box
  $r1 = Invoke-Engine -cmdArgs @("create", "--reason", "manual", "--json") -envs @{ DSH_HOME = $box.dshHome } -label "create#1"
  $j1 = Get-Json $r1
  Check "create 退出码 0" ($r1.code -eq 0) ("exit " + $r1.code + " / " + $r1.stderr.Trim())
  Check "create 输出 ok:true" ($null -ne $j1 -and $j1.ok -eq $true) $r1.stdout.Trim()
  $id1 = ""
  if ($null -ne $j1) { $id1 = [string]$j1.id }
  Check "id 形状 = <8位日期>-<6位时间>-<reason>" ($id1 -match '^\d{8}-\d{6}-manual$') $id1
  $dir1 = [IO.Path]::Combine($box.backupRoot, $id1)
  $tree1 = [IO.Path]::Combine($dir1, "tree")
  Check "备份目录 <root>/<id> 存在" (Test-Path -LiteralPath $dir1 -PathType Container) $dir1
  Check "tree/ 存在" (Test-Path -LiteralPath $tree1 -PathType Container) $tree1
  Check "config.zip 存在" (Test-Path -LiteralPath ([IO.Path]::Combine($dir1, "config.zip")) -PathType Leaf) ""
  $manPath = [IO.Path]::Combine($dir1, "manifest.json")
  Check "manifest.json 存在" (Test-Path -LiteralPath $manPath -PathType Leaf) ""

  $man = $null
  $manRaw = ""
  if (Test-Path -LiteralPath $manPath) {
    $manRaw = [IO.File]::ReadAllText($manPath, [Text.Encoding]::UTF8)
    try { $man = $manRaw | ConvertFrom-Json } catch { $man = $null }
  }
  Check "manifest 可解析为 JSON" ($null -ne $man) ""

  $expectedGuard = "unknown"
  $vf = Join-Path $here "VERSION"
  if (Test-Path -LiteralPath $vf) {
    $tv = (Get-Content -LiteralPath $vf -Raw).Trim()
    if ($tv -ne "") { $expectedGuard = $tv }
  }
  Check "manifest.id 与目录名一致" ([string](Get-Field $man "id") -eq $id1) ([string](Get-Field $man "id"))
  Check "manifest.createdAt 是 ISO8601（带时区）" ($manRaw -match '"createdAt":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}"') ([string](Get-Field $man "createdAt"))
  Check "manifest.reason = manual" ([string](Get-Field $man "reason") -eq "manual") ([string](Get-Field $man "reason"))
  Check "manifest.guardVersion 读同目录 VERSION（没有则 unknown）" ([string](Get-Field $man "guardVersion") -eq $expectedGuard) ([string](Get-Field $man "guardVersion"))
  $inc = ""
  if ($null -ne (Get-Field $man "included")) { $inc = (@(Get-Field $man "included") -join ",") }
  Check "manifest.included 顺序与契约一致" ($inc -eq "profiles,sessions,diary,skills,temperature,plugin-shelf,.credentials.yaml") $inc
  $stats = Get-RealFileStats $tree1
  Check "manifest.files = tree 中普通文件数" ([long](Get-Field $man "files") -eq $stats.count) ([string](Get-Field $man "files") + " vs " + $stats.count)
  Check "manifest.bytes = tree 总字节" ([long](Get-Field $man "bytes") -eq $stats.bytes) ([string](Get-Field $man "bytes") + " vs " + $stats.bytes)
  $zipPath = [IO.Path]::Combine($dir1, "config.zip")
  $zipLen = [long]0
  if (Test-Path -LiteralPath $zipPath) { $zipLen = [long](New-Object System.IO.FileInfo $zipPath).Length }
  Check "manifest.configBundle = config.zip" ([string](Get-Field $man "configBundle") -eq "config.zip") ([string](Get-Field $man "configBundle"))
  Check "manifest.configCompressor = zip" ([string](Get-Field $man "configCompressor") -eq "zip") ([string](Get-Field $man "configCompressor"))
  Check "manifest.configBytes = zip 实际大小" ([long](Get-Field $man "configBytes") -eq $zipLen) ([string](Get-Field $man "configBytes") + " vs " + $zipLen)
  Check "manifest.containsSecrets = true" ((Get-Field $man "containsSecrets") -eq $true) ([string](Get-Field $man "containsSecrets"))
  Check "manifest.treeSha256 是 64 位十六进制" (([string](Get-Field $man "treeSha256")) -match '^[0-9a-f]{64}$') ([string](Get-Field $man "treeSha256"))

  # 配置包只装文本配置：不能把 sessions / node_modules 卷进来（那是 tree 的事）。
  $zipNames = @()
  if (Test-Path -LiteralPath $zipPath) {
    try {
      Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
      $za = [IO.Compression.ZipFile]::OpenRead($zipPath)
      try { foreach ($en in $za.Entries) { $zipNames += $en.FullName } } finally { $za.Dispose() }
    } catch { }
  }
  Check "config.zip 收进了 profiles 的配置" (($zipNames -join ",") -match 'profiles/.*cordis\.patch\.yml') (($zipNames -join ",").Substring(0, [Math]::Min(160, ($zipNames -join ",").Length)))
  Check "config.zip 没有 sessions" (-not (($zipNames -join ",") -match '(^|,)sessions/')) ($zipNames -join ",")
  Check "config.zip 没有 node_modules" (-not (($zipNames -join ",") -match 'node_modules')) ""
  Check "config.zip 比 tree 小得多（只装配置）" ($zipLen -lt [long](Get-Field $man "bytes") -or $zipLen -lt 200000) ([string]$zipLen)

  $missingItems = @()
  foreach ($n in @("profiles", "sessions", "diary", "skills", "temperature", "plugin-shelf", ".credentials.yaml")) {
    if (-not (Test-Path -LiteralPath ([IO.Path]::Combine($tree1, $n)))) { $missingItems += $n }
  }
  Check "tree 含全部纳入项" ($missingItems.Count -eq 0) ($missingItems -join ",")
  $excludedHit = @()
  foreach ($n in @("attachments", "rea-engines", "rea-jdk", "cache", "guard", ".trash")) {
    if (Test-Path -LiteralPath ([IO.Path]::Combine($tree1, $n))) { $excludedHit += $n }
  }
  Check "tree 不含排除项" ($excludedHit.Count -eq 0) ($excludedHit -join ",")

  # 后面 restore 要对比的原始内容：从第一张快照里取（此时 DSH_HOME 里的 s1.jsonl 还没被改）
  $origPatch = [IO.File]::ReadAllText([IO.Path]::Combine($tree1, "profiles", "web", "cordis.patch.yml"), [Text.Encoding]::UTF8)
  $origS1 = [IO.File]::ReadAllText([IO.Path]::Combine($tree1, "sessions", "s1.jsonl"), [Text.Encoding]::UTF8)

  # ── 2. 第二张：未改动文件是硬链接 ───────────────────────────────────────
  # 先改一个文件、加一个新文件，它们必须复制；没动过的必须硬链接。
  $s1Path = [IO.Path]::Combine($box.dshHome, "sessions", "s1.jsonl")
  Add-Content -LiteralPath $s1Path -Value '{"role":"user","text":"more"}'
  [IO.File]::WriteAllText([IO.Path]::Combine($box.dshHome, "sessions", "s3.jsonl"), '{"new":true}' + "`n", (New-Object System.Text.UTF8Encoding($false)))

  $r2 = Invoke-Engine -cmdArgs @("create", "--json") -envs @{ DSH_HOME = $box.dshHome } -label "create#2"
  $j2 = Get-Json $r2
  Check "第二张 create 成功" ($r2.code -eq 0 -and $null -ne $j2 -and $j2.ok -eq $true) $r2.stdout.Trim()
  $id2 = ""
  if ($null -ne $j2) { $id2 = [string]$j2.id }
  $tree2 = [IO.Path]::Combine($box.backupRoot, $id2, "tree")

  $sameNew = [IO.Path]::Combine($tree2, "profiles", "web", "package.json")
  $sameOld = [IO.Path]::Combine($tree1, "profiles", "web", "package.json")
  $nlink = Get-LinkCount $sameNew
  Check "未改动文件是硬链接（nlink>=2）" ($nlink -ge 2) ("nlink=" + $nlink)
  Check "硬链接的另一半还在第一张里" (Test-Path -LiteralPath $sameOld) $sameOld
  $credLink = Get-LinkCount ([IO.Path]::Combine($tree2, ".credentials.yaml"))
  Check "未改动的 .credentials.yaml 也走硬链接" ($credLink -ge 2) ("nlink=" + $credLink)
  $changedLink = Get-LinkCount ([IO.Path]::Combine($tree2, "sessions", "s1.jsonl"))
  Check "改动过的文件不硬链接（走复制）" ($changedLink -eq 1) ("nlink=" + $changedLink)
  $newLink = Get-LinkCount ([IO.Path]::Combine($tree2, "sessions", "s3.jsonl"))
  Check "新文件不硬链接" ($newLink -eq 1) ("nlink=" + $newLink)
  $tree2Stats = Get-RealFileStats $tree2
  Check "第二张文件数 = 第一张 + 1" ($tree2Stats.count -eq ($stats.count + 1)) ($tree2Stats.count.ToString() + " vs " + ($stats.count + 1))
  $tmpLeft = @(Get-ChildItem -LiteralPath $box.backupRoot -Directory -Force | Where-Object { $_.Name.StartsWith(".tmp-") })
  Check "create 不留下半成品 .tmp-*" ($tmpLeft.Count -eq 0) ($tmpLeft.Name -join ",")

  # ── 3. list ─────────────────────────────────────────────────────────────
  $r = Invoke-Engine -cmdArgs @("list", "--json") -envs @{ DSH_HOME = $box.dshHome } -label "list"
  $j = Get-Json $r
  Check "list 退出码 0" ($r.code -eq 0) ("exit " + $r.code)
  Check "list.count = 2" ($null -ne $j -and [int]$j.count -eq 2) ([string]$j.count)
  $backups = @()
  if ($null -ne $j -and $null -ne (Get-Field $j "backups")) { $backups = @($j.backups) }
  Check "list.backups 是 2 个对象" ($backups.Count -eq 2) ([string]$backups.Count)
  $newestId = ""
  if ($backups.Count -gt 0) { $newestId = [string](Get-Field $backups[0] "id") }
  Check "list 最新的在前" ($newestId -eq $id2) $newestId
  $need = @("id", "createdAt", "reason", "files", "bytes", "configBytes", "configCompressor", "containsSecrets", "status", "treeSha256")
  $miss = @()
  if ($backups.Count -gt 0) {
    foreach ($f in $need) { if ($null -eq (Get-Field $backups[0] $f)) { $miss += $f } }
  } else { $miss = $need }
  Check "list 每张都带契约字段" ($miss.Count -eq 0) ($miss -join ",")

  # ── 4. verify ───────────────────────────────────────────────────────────
  $r = Invoke-Engine -cmdArgs @("verify", $id1, "--json") -envs @{ DSH_HOME = $box.dshHome } -label "verify"
  $j = Get-Json $r
  Check "verify 退出码 0" ($r.code -eq 0) ("exit " + $r.code + " / " + $r.stderr.Trim())
  Check "verify ok:true" ($null -ne $j -and $j.ok -eq $true) $r.stdout.Trim()
  Check "verify 报文件数" ($null -ne $j -and [long](Get-Field $j "files") -gt 0) ([string](Get-Field $j "files"))
  Check "verify 记了 lastGood" ($null -ne $j -and (Get-Field $j "lastGood") -eq $true) ([string](Get-Field $j "lastGood"))
  Check "last-good/manifest.json 已写" (Test-Path -LiteralPath ([IO.Path]::Combine($box.backupRoot, "last-good", "manifest.json")) -PathType Leaf) ""

  # ── 5. delete（只进 trash）──────────────────────────────────────────────
  $r = Invoke-Engine -cmdArgs @("delete", $id2, "--json") -envs @{ DSH_HOME = $box.dshHome } -label "delete"
  $j = Get-Json $r
  Check "delete 退出码 0" ($r.code -eq 0) ("exit " + $r.code + " / " + $r.stderr.Trim())
  $trashPath = ""
  if ($null -ne $j) { $trashPath = [string](Get-Field $j "trash") }
  Check "delete.trash 指向实际存在的目录" ($trashPath -ne "" -and (Test-Path -LiteralPath $trashPath -PathType Container)) $trashPath
  Check "被删的 id 不在 backup root 下了" (-not (Test-Path -LiteralPath ([IO.Path]::Combine($box.backupRoot, $id2)))) ""
  $r = Invoke-Engine -cmdArgs @("list", "--json") -envs @{ DSH_HOME = $box.dshHome } -label "list-after-delete"
  $j = Get-Json $r
  $idsText = ""
  if ($null -ne $j) {
    $ids = @()
    foreach ($b in @($j.backups)) { $ids += [string](Get-Field $b "id") }
    $idsText = ($ids -join ",")
  }
  Check "delete 后 list 不再包含它" ($null -ne $j -and [int]$j.count -eq 1 -and $idsText -notmatch [regex]::Escape($id2)) ($idsText)

  # ── 6. restore：dry-run 报差异，--yes 真的改回来 ───────────────────────
  $patchPath = [IO.Path]::Combine($box.dshHome, "profiles", "web", "cordis.patch.yml")
  $diaryPath = [IO.Path]::Combine($box.dshHome, "diary", "2026-11-28.json")

  Add-Content -LiteralPath $patchPath -Value "# local edit"
  Remove-Item -LiteralPath $diaryPath -Force
  [IO.File]::WriteAllText([IO.Path]::Combine($box.dshHome, "sessions", "extra.jsonl"), '{"extra":true}' + "`n", (New-Object System.Text.UTF8Encoding($false)))
  $newSkillDir = [IO.Path]::Combine($box.dshHome, "skills", "new-skill")
  [void][IO.Directory]::CreateDirectory($newSkillDir)
  [IO.File]::WriteAllText([IO.Path]::Combine($newSkillDir, "SKILL.md"), "# new`n", (New-Object System.Text.UTF8Encoding($false)))

  $r = Invoke-Engine -cmdArgs @("restore", $id1, "--json") -envs @{ DSH_HOME = $box.dshHome } -label "restore-dry"
  $j = Get-Json $r
  Check "restore 默认是 dry-run" ($null -ne $j -and (Get-Field $j "dryRun") -eq $true) $r.stdout.Trim()
  Check "dry-run 报出差异（新增/改动/删除都 >0）" ($null -ne $j -and [long](Get-Field $j "added") -gt 0 -and [long](Get-Field $j "changed") -gt 0 -and [long](Get-Field $j "deleted") -gt 0) $r.stdout.Trim()
  $items = @()
  if ($null -ne $j -and $null -ne (Get-Field $j "items")) { $items = @($j.items) }
  Check "dry-run 的 items 带 name/added/changed/deleted" ($items.Count -gt 0 -and $null -ne (Get-Field $items[0] "name") -and $null -ne (Get-Field $items[0] "added") -and $null -ne (Get-Field $items[0] "changed") -and $null -ne (Get-Field $items[0] "deleted")) ([string]$items.Count)
  $profRow = $null
  foreach ($it in $items) { if ([string](Get-Field $it "name") -eq "profiles") { $profRow = $it } }
  Check "dry-run 指出 profiles 有改动" ($null -ne $profRow -and [long](Get-Field $profRow "changed") -ge 1) ""
  Check "dry-run 没有碰文件" ([IO.File]::ReadAllText($patchPath, [Text.Encoding]::UTF8).Contains("# local edit")) ""

  $r = Invoke-Engine -cmdArgs @("restore", $id1, "--yes", "--json") -envs @{ DSH_HOME = $box.dshHome } -label "restore-yes"
  $j = Get-Json $r
  Check "restore --yes 退出码 0" ($r.code -eq 0) ("exit " + $r.code + " / " + $r.stderr.Trim())
  Check "restore --yes 输出 ok:true" ($null -ne $j -and $j.ok -eq $true) $r.stdout.Trim()
  $pre = ""
  if ($null -ne $j) { $pre = [string](Get-Field $j "preRestore") }
  Check "pre-restore 目录存在且有内容" ($pre -ne "" -and (Test-Path -LiteralPath $pre -PathType Container) -and (@(Get-ChildItem -LiteralPath $pre -Force).Count -gt 0)) $pre
  Check "pre-restore 在 DSH_HOME\guard 下（不是 backups 里）" ($pre -ne "" -and $pre.Replace("\", "/").Contains("/guard/pre-restore-") -and -not $pre.Replace("\", "/").Contains("/guard/backups/")) $pre
  Check "pre-restore 里存着被改前的 patch" (($pre -ne "") -and (Test-Path -LiteralPath ([IO.Path]::Combine($pre, "profiles", "web", "cordis.patch.yml")))) ""
  if (($pre -ne "") -and (Test-Path -LiteralPath ([IO.Path]::Combine($pre, "profiles", "web", "cordis.patch.yml")))) {
    $preText = [IO.File]::ReadAllText([IO.Path]::Combine($pre, "profiles", "web", "cordis.patch.yml"), [Text.Encoding]::UTF8)
    Check "pre-restore 的 patch 含本地改动" ($preText.Contains("# local edit")) ""
  }
  Check "restore 后 patch 回到快照内容" ([IO.File]::ReadAllText($patchPath, [Text.Encoding]::UTF8) -eq $origPatch) ""
  Check "restore 后 diary 文件回来了" (Test-Path -LiteralPath $diaryPath -PathType Leaf) ""
  Check "restore 后 sessions/s1.jsonl 回到快照内容" ([IO.File]::ReadAllText($s1Path, [Text.Encoding]::UTF8) -eq $origS1) ""
  Check "restore 后多出来的 sessions/extra.jsonl 被清掉" (-not (Test-Path -LiteralPath ([IO.Path]::Combine($box.dshHome, "sessions", "extra.jsonl")))) ""
  Check "restore 后多出来的 skills/new-skill 被清掉" (-not (Test-Path -LiteralPath $newSkillDir)) ""
  Check "restore 后 .credentials.yaml 还在" (Test-Path -LiteralPath ([IO.Path]::Combine($box.dshHome, ".credentials.yaml")) -PathType Leaf) ""
  Check "restore 不碰 attachments（不在保护区里的东西）" (Test-Path -LiteralPath ([IO.Path]::Combine($box.dshHome, "attachments", "big.bin")) -PathType Leaf) ""
  $r = Invoke-Engine -cmdArgs @("list", "--json") -envs @{ DSH_HOME = $box.dshHome } -label "list-after-restore"
  $j = Get-Json $r
  Check "pre-restore / trash 不算备份" ($null -ne $j -and [int]$j.count -eq 1) ([string]$j.count)

  # ── 8. auto：没变化就跳过 ───────────────────────────────────────────────
  $r = Invoke-Engine -cmdArgs @("auto", "--json") -envs @{ DSH_HOME = $box.dshHome } -label "auto#1"
  $j1a = Get-Json $r
  Check "auto 第一次不报错" ($r.code -eq 0 -and $null -ne $j1a) $r.stdout.Trim()
  $r = Invoke-Engine -cmdArgs @("auto", "--json") -envs @{ DSH_HOME = $box.dshHome } -label "auto#2"
  $j2a = Get-Json $r
  $skipped = ""
  if ($null -ne $j2a) { $skipped = [string](Get-Field $j2a "skipped") }
  Check "auto 二次调用 → skipped:no-change" ($r.code -eq 0 -and $skipped -eq "no-change") $r.stdout.Trim()

  # 错误路径：退出码与 JSON 形状
  $r = Invoke-Engine -cmdArgs @("show", "no-such-id", "--json") -envs @{ DSH_HOME = $box.dshHome } -label "show-missing"
  $j = Get-Json $r
  Check "show 不存在 → 退出码 3" ($r.code -eq 3) ("exit " + $r.code)
  Check "show 不存在 → JSON ok:false + error" ($null -ne $j -and (Get-Field $j "ok") -eq $false -and [string](Get-Field $j "error") -ne "") $r.stdout.Trim()
  $r = Invoke-Engine -cmdArgs @("frobnicate", "--json") -envs @{ DSH_HOME = $box.dshHome } -label "unknown-cmd"
  Check "未知命令 → 退出码 2" ($r.code -eq 2) ("exit " + $r.code)

  # ── 7. config：换保存位置 / 关掉凭据 ───────────────────────────────────
  $box2 = New-Sandbox "b"
  $sandboxes += $box2
  $newRoot = [IO.Path]::Combine($box2.root, "elsewhere-backups")
  $r = Invoke-Engine -cmdArgs @("config", "--root", $newRoot, "--json") -envs @{ DSH_HOME = $box2.dshHome } -label "config-root"
  $j = Get-Json $r
  $wantRoot = [IO.Path]::GetFullPath($newRoot)
  Check "config --root 退出码 0" ($r.code -eq 0) ("exit " + $r.code + " / " + $r.stderr.Trim())
  Check "config --root 回显新目录" ($null -ne $j -and [string](Get-Field $j "backupRoot") -eq $wantRoot) ([string](Get-Field $j "backupRoot"))
  Check "config 写出 config.json" (Test-Path -LiteralPath ([IO.Path]::Combine($box2.dshHome, "guard", "config.json")) -PathType Leaf) ""

  $r = Invoke-Engine -cmdArgs @("create", "--json") -envs @{ DSH_HOME = $box2.dshHome } -label "create-newroot"
  $j = Get-Json $r
  $idN = ""
  if ($null -ne $j) { $idN = [string](Get-Field $j "id") }
  Check "换目录后 create 落在新目录" ($r.code -eq 0 -and (Test-Path -LiteralPath ([IO.Path]::Combine($newRoot, $idN)) -PathType Container)) ([string](Get-Field $j "path"))
  Check "旧目录没有新快照" (-not (Test-Path -LiteralPath ([IO.Path]::Combine($box2.backupRoot, $idN)))) ""

  $r = Invoke-Engine -cmdArgs @("config", "--secrets", "0", "--json") -envs @{ DSH_HOME = $box2.dshHome } -label "config-secrets"
  $j = Get-Json $r
  Check "config --secrets 0 回显 includeSecrets:false" ($null -ne $j -and (Get-Field $j "includeSecrets") -eq $false) ([string](Get-Field $j "includeSecrets"))

  $r = Invoke-Engine -cmdArgs @("create", "--json") -envs @{ DSH_HOME = $box2.dshHome } -label "create-nosecrets"
  $j = Get-Json $r
  $idS = ""
  if ($null -ne $j) { $idS = [string](Get-Field $j "id") }
  Check "关凭据后 containsSecrets:false" ($null -ne $j -and (Get-Field $j "containsSecrets") -eq $false) ([string](Get-Field $j "containsSecrets"))
  $treeS = [IO.Path]::Combine($newRoot, $idS, "tree")
  Check "关凭据后 tree 里没有 .credentials.yaml" (-not (Test-Path -LiteralPath ([IO.Path]::Combine($treeS, ".credentials.yaml")))) ""
  $manS = $null
  $manSPath = [IO.Path]::Combine($newRoot, $idS, "manifest.json")
  if (Test-Path -LiteralPath $manSPath) { try { $manS = [IO.File]::ReadAllText($manSPath, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { } }
  $incS = ""
  if ($null -ne (Get-Field $manS "included")) { $incS = (@(Get-Field $manS "included") -join ",") }
  Check "关凭据后 included 不含 .credentials.yaml" ($incS -ne "" -and $incS -notmatch 'credentials') $incS

  # ── 9. stdout 纯度：所有 --json 调用只许单行 JSON ──────────────────────
  $badLines = @()
  $badCount = @()
  foreach ($run in $script:runs) {
    if (-not $run.json) { continue }
    $lines = @(Get-OutputLines $run)
    if ($lines.Count -ne 1) { $badCount += ($run.label + "=" + $lines.Count) }
    foreach ($l in $lines) {
      if ($l -notmatch '^\{.*\}$') { $badLines += ($run.label + ": " + $l) }
    }
  }
  Check "JSON 调用的 stdout 只有单行" ($badCount.Count -eq 0) (($badCount -join " | "))
  Check "JSON 调用 stdout 全部匹配 ^\{.*\}$" ($badLines.Count -eq 0) (($badLines -join " | "))
}
finally {
  # 退出时清理临时目录（含硬链接快照、隐藏的 .trash）
  foreach ($b in $sandboxes) {
    try {
      if (Test-Path -LiteralPath $b.root) { Remove-Item -LiteralPath $b.root -Recurse -Force -ErrorAction SilentlyContinue }
    } catch { }
  }
}

# ── 汇总 ────────────────────────────────────────────────────────────────────
$failed = @($results | Where-Object { -not $_.ok })
foreach ($one in $results) {
  $mark = if ($one.ok) { "ok   " } else { "FAIL " }
  $suffix = if ($one.detail) { "   [" + $one.detail + "]" } else { "" }
  Write-Host ($mark + $one.name + $suffix)
}
Write-Host ""
Write-Host ("{0}/{1} passed" -f ($results.Count - $failed.Count), $results.Count)
if ($failed.Count -gt 0) {
  Write-Host ""
  Write-Host "失败项："
  foreach ($one in $failed) { Write-Host ("  - " + $one.name + "   [" + $one.detail + "]") }
  exit 1
}
exit 0
