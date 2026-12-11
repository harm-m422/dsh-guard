# dsh-guard-backup.ps1 — DSH_HOME 的硬链接快照备份引擎（纯 Windows PowerShell 5.1）
#
# 这是 guard-backup.sh 的 Windows 移植版。目标机器上**没有** bash / python3 /
# rsync / git / zstd —— 一切只用 Windows 11 自带的 Windows PowerShell 5.1：
#   · 硬链接快照 = .NET 的文件枚举 + New-Item -ItemType HardLink（等价 rsync --link-dest）
#   · 配置包     = Compress-Archive（等价 tar + zstd，扩展名不撒谎：config.zip / zip）
#   · JSON       = 自带的单行序列化（不用 ConvertTo-Json，5.1 的转义/单元素数组不可控）
#
# 行为标准是仓库里的 guard-backup.sh，逐个子命令对照实现。差异只有两类，都是环境所限：
#   1. 配置包从 tar.zst 换成 zip（Windows 没有 tar/zstd，Compress-Archive 是系统自带）；
#      另外 Compress-Archive 不收录子目录里的隐藏文件（Windows 上一般只有 .credentials.yaml
#      这类顶层点文件，顶层项是显式传入的，所以能进去）。tree/ 才是权威，zip 只是便携包。
#   2. 权限位（0700/0600）没有对应实现：Windows 上靠用户目录本身的 ACL，不额外 chmod。
#
# 设计要点（与 bash 版一致）：
#   · tree/ 里没变过的文件优先硬链接到上一张快照，第二张起几乎不占空间；
#   · 删除与裁剪只移进 trash/，本脚本里没有物理删除；
#   · 快照文件从不写回 DSH_HOME；restore 才写，且写之前先把现有内容移进 pre-restore；
#   · stdout 只出单行 JSON（--json 时），人读信息一律走 stderr。
#
# 用法见 Show-Usage（-h / --help）。

param(
  # 手写参数解析：调用形状是 `create --json`、`restore <id> --yes` 这种，
  # 不能让 PowerShell 的 -Switch 绑定去猜（--json 会被当成参数名）。
  [Parameter(ValueFromRemainingArguments = $true)]
  $Args
)

$ErrorActionPreference = "Stop"

# ── 全局状态 ────────────────────────────────────────────────────────────────
$script:Argv = @()
if ($null -ne $Args) { foreach ($a in $Args) { $script:Argv += [string]$a } }

$script:Json = $false
foreach ($a in $script:Argv) { if ($a -eq "--json") { $script:Json = $true } }

# 1970-01-01 UTC：mtime 换算成秒与 bash 的 find %T@ 对齐（只用于我们自己的指纹比较）。
$script:EpochUtc = [datetime]::SpecifyKind(([datetime]"1970-01-01"), [DateTimeKind]::Utc)

$script:ExcludeOrder = @("attachments", "rea-engines", "rea-jdk", "cache", "guard/backups", ".trash")

# 其余全局状态在函数定义之后初始化（PowerShell 按顺序执行，函数要先定义）。

# ── 基础输出：stdout 只留给 JSON，人读的一律 stderr ─────────────────────────
function Write-JsonLine([string]$text) {
  [Console]::Out.WriteLine($text)
}

# 人读信息。脚本被面板/定时器调用时没人看它，写 stderr 不会污染 JSON。
function Say([string]$msg) {
  [Console]::Error.WriteLine($msg)
}

function Clean-Text([string]$s) {
  if ($null -eq $s) { return "" }
  $t = ($s -replace "[`r`n`t]", " ").Trim()
  if ($t.Length -gt 200) { $t = $t.Substring(0, 200) }
  return $t
}

# 失败一律：stderr 一句人话，stdout 一句 JSON（--json 时），退出码按契约。
function Fail([int]$code, [string]$msg) {
  [Console]::Error.WriteLine("dsh-guard-backup: " + $msg)
  if ($script:Json) {
    $o = [ordered]@{}
    $o["ok"] = $false
    $o["error"] = Clean-Text $msg
    Write-JsonLine (ConvertTo-JsonText $o)
  }
  exit $code
}

function Show-Usage {
  $text = @'
用法:
  dsh-guard-backup.ps1 create [--reason R] [--json]        # 显式创建，总是建一张
  dsh-guard-backup.ps1 list [--json]
  dsh-guard-backup.ps1 show <id> [--json]
  dsh-guard-backup.ps1 delete <id> [--json]                # 只移进 trash/，不物理删除
  dsh-guard-backup.ps1 restore <id> [--dry-run|--yes] [--json]
  dsh-guard-backup.ps1 prune [--keep N] [--max-gb X] [--json]
  dsh-guard-backup.ps1 verify <id> [--json]
  dsh-guard-backup.ps1 auto [--force] [--json]             # 定时器用；--force 越过 too-soon
  dsh-guard-backup.ps1 config [--root <路径>] [--secrets 0|1] [--json]
  dsh-guard-backup.ps1 reveal [<id>]                       # 在资源管理器里打开

环境变量:
  DSH_HOME                    DSH 用户数据目录（默认 %USERPROFILE%\.dsh）
  DSH_BACKUP_ROOT             备份根目录（默认 <DSH_HOME>\guard\backups）
  DSH_BACKUP_KEEP             保留份数（默认 7）
  DSH_BACKUP_MAX_GB           备份总大小上限（默认 20）
  DSH_BACKUP_MIN_HOURS        auto 的最小间隔小时数（默认 24）
  DSH_BACKUP_INCLUDE_SECRETS  是否把 .credentials.yaml 放进快照（默认 1）
  DSH_GUARD_LOG               日志路径（默认 <DSH_HOME>\guard.log）

退出码: 0 成功 / 1 一般错误 / 2 用法错误 / 3 目标不存在
'@
  [Console]::Error.WriteLine($text)
}

# ── 小工具 ──────────────────────────────────────────────────────────────────
function Get-EnvOrEmpty([string]$name) {
  $v = [Environment]::GetEnvironmentVariable($name)
  if ($null -eq $v) { return "" }
  return [string]$v
}

function Get-ScriptDir {
  if ($PSScriptRoot -and $PSScriptRoot -ne "") { return $PSScriptRoot }
  try { return (Split-Path -Parent $MyInvocation.MyCommand.Path) } catch { return "." }
}

function Remove-TrailingSep([string]$p) {
  if ($null -eq $p -or $p -eq "") { return "" }
  $t = $p -replace '[\\/]+$', ''
  # 别把根目录 / 盘符根削坏："C:\" -> "C:\"，"/" -> "/"
  if ($t -eq "") { return [string][IO.Path]::DirectorySeparatorChar }
  if ($t -match '^[A-Za-z]:$') { return ($t + [string][IO.Path]::DirectorySeparatorChar) }
  return $t
}

function Get-FullPath([string]$p) {
  try { return [IO.Path]::GetFullPath($p) } catch { return $p }
}

function Write-Utf8NoBom([string]$path, [string]$text) {
  $dir = [IO.Path]::GetDirectoryName($path)
  if ($dir -and -not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
  [IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-Sha256Hex([string]$text) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    $bytes = [Text.Encoding]::UTF8.GetBytes($text)
    $hash = $sha.ComputeHash($bytes)
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $hash) { [void]$sb.Append($b.ToString("x2")) }
    return $sb.ToString()
  } finally {
    [void]$sha.Dispose()
  }
}

function Get-Sha256File([string]$path) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  $stream = $null
  try {
    $stream = [IO.File]::OpenRead($path)
    $hash = $sha.ComputeHash($stream)
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $hash) { [void]$sb.Append($b.ToString("x2")) }
    return $sb.ToString()
  } finally {
    if ($null -ne $stream) { [void]$stream.Dispose() }
    [void]$sha.Dispose()
  }
}

function Get-EpochSeconds([datetime]$utc) {
  $d = $utc
  if ($d.Kind -ne [DateTimeKind]::Utc) { $d = $d.ToUniversalTime() }
  return [long][math]::Floor(($d - $script:EpochUtc).TotalSeconds)
}

function ConvertFrom-IsoSeconds([string]$s) {
  if ([string]::IsNullOrEmpty($s)) { return $null }
  try {
    $dto = [System.DateTimeOffset]::Parse($s, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None)
    return $dto.UtcDateTime
  } catch {
    return $null
  }
}

function ConvertTo-BoolLoose($v) {
  # bash 的判定：0/false/False/no/none 算关，其余（含空）算开。
  if ($null -eq $v) { return $true }
  if ($v -is [bool]) { return [bool]$v }
  $s = ([string]$v).ToLowerInvariant()
  if ($s -eq "0" -or $s -eq "false" -or $s -eq "no" -or $s -eq "none") { return $false }
  return $true
}

function ConvertTo-BoolStrict($v) {
  # config 命令里 --secrets 的判定：只有 1/true/yes 算开（与 bash 的 ('1','true','True','yes') 一致）。
  $s = ([string]$v).ToLowerInvariant()
  if ($s -eq "1" -or $s -eq "true" -or $s -eq "yes") { return $true }
  return $false
}

function Get-HumanBytes([long]$b) {
  $units = @("B", "KiB", "MiB", "GiB", "TiB")
  $n = [double]$b
  $i = 0
  while ($n -ge 1024 -and $i -lt 4) { $n = $n / 1024; $i++ }
  if ($i -eq 0) { return ([string][long]$n + " " + $units[$i]) }
  return ([string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0:F1}", $n) + " " + $units[$i])
}

function Add-Log([string]$msg) {
  try {
    $dir = [IO.Path]::GetDirectoryName($script:Log)
    if ($dir -and -not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $line = (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + " " + $msg + "`n"
    [IO.File]::AppendAllText($script:Log, $line, (New-Object System.Text.UTF8Encoding($false)))
  } catch { }
}

# ── JSON：单行、字段有序、非 ASCII 转 \uXXXX（Windows 控制台代码页不参与，永远合法）──
function ConvertTo-JsonText {
  param($Value, [int]$Indent = -1)
  return (Format-JsonValue $Value 0 $Indent)
}

function Format-JsonString([string]$s) {
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append('"')
  for ($i = 0; $i -lt $s.Length; $i++) {
    $ch = $s[$i]
    $code = [int][char]$ch
    if ($ch -eq '"') { [void]$sb.Append('\"') }
    elseif ($ch -eq '\') { [void]$sb.Append('\\') }
    elseif ($code -eq 8) { [void]$sb.Append('\b') }
    elseif ($code -eq 12) { [void]$sb.Append('\f') }
    elseif ($code -eq 10) { [void]$sb.Append('\n') }
    elseif ($code -eq 13) { [void]$sb.Append('\r') }
    elseif ($code -eq 9) { [void]$sb.Append('\t') }
    elseif ($code -lt 32 -or $code -gt 126) { [void]$sb.Append(('\u{0:x4}' -f $code)) }
    else { [void]$sb.Append($ch) }
  }
  [void]$sb.Append('"')
  return $sb.ToString()
}

function Format-JsonValue {
  param($Value, [int]$Level, [int]$Indent)

  $pad = ""
  $padIn = ""
  if ($Indent -ge 0) {
    $pad = " " * ($Indent * $Level)
    $padIn = " " * ($Indent * ($Level + 1))
  }

  if ($null -eq $Value) { return "null" }
  if ($Value -is [bool]) { if ($Value) { return "true" } else { return "false" } }
  if ($Value -is [string]) { return (Format-JsonString $Value) }
  if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte] -or $Value -is [uint32] -or $Value -is [uint64]) {
    return [string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0}", $Value)
  }
  if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
    return [string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0}", $Value)
  }

  # 对象：OrderedDictionary 按插入顺序；PSCustomObject 按 JSON 里的顺序。
  $pairs = @()
  if ($Value -is [System.Collections.IDictionary]) {
    foreach ($k in $Value.Keys) { $pairs += ,@([string]$k, $Value[$k]) }
  } elseif ($Value -is [System.Management.Automation.PSCustomObject]) {
    foreach ($p in $Value.PSObject.Properties) { $pairs += ,@([string]$p.Name, $p.Value) }
  }

  if ($pairs.Count -gt 0 -or $Value -is [System.Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]) {
    if ($pairs.Count -eq 0) { return "{}" }
    $parts = @()
    foreach ($pair in $pairs) {
      $k = Format-JsonString ([string]$pair[0])
      $v = Format-JsonValue $pair[1] ($Level + 1) $Indent
      if ($Indent -ge 0) { $parts += ($padIn + $k + ": " + $v) }
      else { $parts += ($k + ":" + $v) }
    }
    if ($Indent -lt 0) { return "{" + ($parts -join ",") + "}" }
    return "{" + "`n" + ($parts -join (",`n")) + "`n" + $pad + "}"
  }

  if ($Value -is [System.Collections.IEnumerable]) {
    $items = @()
    foreach ($item in $Value) {
      $items += (Format-JsonValue $item ($Level + 1) $Indent)
    }
    if ($items.Count -eq 0) { return "[]" }
    if ($Indent -lt 0) { return "[" + ($items -join ",") + "]" }
    $inner = @()
    foreach ($it in $items) { $inner += ($padIn + $it) }
    return "[" + "`n" + ($inner -join (",`n")) + "`n" + $pad + "]"
  }

  return (Format-JsonString ([string]$Value))
}

# PowerShell 7 的 ConvertFrom-Json 会把 ISO 时间字符串自动转成 DateTime（5.1 不会）。
# 统一转回带偏移的字符串，两个版本读出来的 manifest 才是同一个形状。
function Normalize-JsonDates($doc) {
  if ($null -eq $doc) { return $null }
  if (-not ($doc -is [System.Management.Automation.PSCustomObject])) { return $doc }
  foreach ($p in $doc.PSObject.Properties) {
    if ($p.Value -is [datetime]) {
      $p.Value = ([System.DateTimeOffset]$p.Value).ToString("yyyy-MM-ddTHH:mm:sszzz")
    } elseif ($p.Value -is [System.DateTimeOffset]) {
      $p.Value = ([System.DateTimeOffset]$p.Value).ToString("yyyy-MM-ddTHH:mm:sszzz")
    }
  }
  return $doc
}

function Read-JsonFile([string]$path) {
  if (-not [IO.File]::Exists($path)) { return $null }
  try {
    $text = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
    $text = $text.TrimStart([char]0xFEFF).Trim()
    if ($text -eq "") { return $null }
    $doc = $text | ConvertFrom-Json -ErrorAction Stop
    return (Normalize-JsonDates $doc)
  } catch {
    return $null
  }
}

# ── 配置（backupRoot / includeSecrets）──────────────────────────────────────
function Get-ConfigMap {
  $map = [ordered]@{}
  $doc = Read-JsonFile $script:ConfigFile
  if ($null -ne $doc) {
    foreach ($p in $doc.PSObject.Properties) { $map[[string]$p.Name] = $p.Value }
  }
  return $map
}

function Get-EffectiveRoot {
  $envRoot = Get-EnvOrEmpty "DSH_BACKUP_ROOT"
  if ($envRoot -ne "") { return (Remove-TrailingSep $envRoot) }
  if ($script:CfgMap.Contains("backupRoot")) {
    $v = [string]$script:CfgMap["backupRoot"]
    if ($v -ne "") { return (Remove-TrailingSep $v) }
  }
  return (Remove-TrailingSep ([IO.Path]::Combine([IO.Path]::Combine($script:DshHome, "guard"), "backups")))
}

function Get-EffectiveSecrets {
  $envSec = Get-EnvOrEmpty "DSH_BACKUP_INCLUDE_SECRETS"
  if ($envSec -ne "") { return (ConvertTo-BoolLoose $envSec) }
  if ($script:CfgMap.Contains("includeSecrets")) {
    $v = $script:CfgMap["includeSecrets"]
    if ($null -eq $v) { return $true }
    if ($v -is [string] -and $v -eq "") { return $true }
    return (ConvertTo-BoolLoose $v)
  }
  return $true
}

# 保护清单（顺序即 manifest.included 的顺序）；.credentials.yaml 受 includeSecrets 控制。
function Get-IncludeOrder {
  $names = @("profiles", "sessions", "diary", "skills", "temperature", "plugin-shelf")
  if ($script:IncludeSecrets) { $names += ".credentials.yaml" }
  return $names
}

function Get-IncludedExisting {
  $out = @()
  foreach ($n in (Get-IncludeOrder)) {
    $p = [IO.Path]::Combine($script:DshHome, $n)
    if ([IO.Directory]::Exists($p) -or [IO.File]::Exists($p)) { $out += $n }
  }
  return $out
}

# ── 文件枚举：只算普通文件，跳过重解析点（junction / symlink）──────────────
# 相对路径统一用 "/"：与 bash 的 find 输出一致，指纹跨实现可比。
function Get-FileList {
  param([string]$root)
  $out = New-Object System.Collections.ArrayList
  if (-not [IO.Directory]::Exists($root)) { return $out }
  $stack = New-Object System.Collections.Stack
  $stack.Push("")
  while ($stack.Count -gt 0) {
    $rel = [string]$stack.Pop()
    if ($rel -eq "") { $dir = $root }
    else { $dir = [IO.Path]::Combine($root, $rel.Replace('/', [IO.Path]::DirectorySeparatorChar)) }
    $entries = @()
    try { $entries = [IO.Directory]::GetFileSystemEntries($dir) } catch { continue }
    foreach ($e in $entries) {
      $fi = New-Object System.IO.FileInfo $e
      $attrs = $null
      try { $attrs = $fi.Attributes } catch { continue }
      if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
      $childRel = ""
      if ($rel -eq "") { $childRel = $fi.Name } else { $childRel = $rel + "/" + $fi.Name }
      if (($attrs -band [IO.FileAttributes]::Directory) -ne 0) {
        $stack.Push($childRel)
      } else {
        [void]$out.Add([pscustomobject]@{
          rel = $childRel
          size = [long]$fi.Length
          mtime = (Get-EpochSeconds $fi.LastWriteTimeUtc)
        })
      }
    }
  }
  return $out
}

function Get-IncludedHash {
  # 相对路径 + 大小 + mtime(秒)，按字节序排序后拼行取 SHA-256。
  param($files, [string[]]$names)
  $set = @{}
  foreach ($n in $names) { if ($n -ne "") { $set[$n] = 1 } }
  $lines = New-Object System.Collections.ArrayList
  foreach ($f in $files) {
    $seg = [string]$f.rel
    $idx = $seg.IndexOf("/")
    if ($idx -ge 0) { $seg = $seg.Substring(0, $idx) }
    if ($set.ContainsKey($seg)) { [void]$lines.Add((Get-TreeLine $f)) }
  }
  $arr = [string[]]$lines.ToArray()
  [array]::Sort($arr, [System.StringComparer]::Ordinal)
  $sb = New-Object System.Text.StringBuilder
  foreach ($l in $arr) { [void]$sb.Append($l); [void]$sb.Append("`n") }
  return (Get-Sha256Hex $sb.ToString())
}

function Get-TreeLine($f) {
  # 一行 = 相对路径 \t 大小 \t mtime(秒)。与 bash 的 find %p/%s/%T@ 拼法一致。
  return ([string]$f.rel + "`t" + [string]$f.size + "`t" + [string]$f.mtime)
}

# 从 DSH_HOME 直接算指纹（auto 用）：只遍历保护清单里的顶层项。
function Get-SourceHash {
  param([string]$base, [string[]]$names)
  $files = New-Object System.Collections.ArrayList
  foreach ($name in $names) {
    if ($name -eq "") { continue }
    $p = [IO.Path]::Combine($base, $name)
    if ([IO.Directory]::Exists($p)) {
      foreach ($f in @(Get-FileList $p)) {
        [void]$files.Add([pscustomobject]@{
          rel = ($name + "/" + $f.rel)
          size = [long]$f.size
          mtime = [long]$f.mtime
        })
      }
    } elseif ([IO.File]::Exists($p)) {
      $fi = New-Object System.IO.FileInfo $p
      [void]$files.Add([pscustomobject]@{
        rel = $name
        size = [long]$fi.Length
        mtime = (Get-EpochSeconds $fi.LastWriteTimeUtc)
      })
    }
  }
  return (Get-IncludedHash $files $names)
}

# ── 快照清单（用于 list / latest / prune / delete）──────────────────────────
function Get-BackupRows {
  $rows = New-Object System.Collections.ArrayList
  if (-not [IO.Directory]::Exists($script:BackupRoot)) { return $rows }
  foreach ($d in [IO.Directory]::GetDirectories($script:BackupRoot)) {
    $name = [IO.Path]::GetFileName($d)
    if ($name -eq "") { continue }
    if ($name.StartsWith(".")) { continue }
    if ($name -eq "trash" -or $name -eq "last-good") { continue }
    $man = [IO.Path]::Combine($d, "manifest.json")
    if (-not [IO.File]::Exists($man)) { continue }
    $doc = Read-JsonFile $man
    if ($null -eq $doc) { continue }
    $created = ""
    try { $created = [string]$doc.createdAt } catch { }
    $ts = 0.0
    $dt = ConvertFrom-IsoSeconds $created
    if ($null -ne $dt) { $ts = ($dt - $script:EpochUtc).TotalSeconds }
    $mt = [long]0
    try { $mt = (New-Object System.IO.DirectoryInfo $d).LastWriteTimeUtc.Ticks } catch { }
    [void]$rows.Add([pscustomobject]@{
      id = $name
      ts = $ts
      mt = $mt
      manifest = $doc
    })
  }
  return $rows
}

function Get-LatestId {
  $rows = @(Get-BackupRows)
  if ($rows.Count -eq 0) { return "" }
  $sorted = @($rows | Sort-Object -Property ts, mt)
  return [string]$sorted[$sorted.Count - 1].id
}

# ── 配置包：Compress-Archive 打 zip ─────────────────────────────────────────
# 输入是刚建好（或上一张）的 tree，不是活的 DSH_HOME —— 备份期间用户还在写文件。
# 进配置包的文件规则：与 guard-backup.sh 的 config_select 一致——
# 只收文本配置，不收 sessions、node_modules、attachments（那是 tree 的事，不是配置包的事）。
function Test-ConfigFile([string]$rel, [long]$size) {
  $p = $rel.Replace("\", "/")
  if ($p -match '(^|/)node_modules/' -or $p -match '(^|/)vendor/' -or $p -match '(^|/)attachments/' -or $p -match '(^|/)rea-engines/' -or $p -match '(^|/)rea-jdk/') { return $false }
  $slash = $p.LastIndexOf("/")
  if ($slash -lt 0) { $leaf = $p } else { $leaf = $p.Substring($slash + 1) }
  if ($p -match '^profiles/[^/]+/[^/]+$') {
    if ($leaf -eq "cordis.patch.yml" -or $leaf -eq "package.json" -or $leaf -match '\.(yaml|yml|json)$') { return ($size -le 4194304) }
    return $false
  }
  if ($p -match '^diary/.+\.json') { return $true }
  if ($p -match '^(temperature|plugin-shelf|skills)/') {
    return (($leaf -match '\.(yaml|yml|json|jsonl|json5|toml|ini|conf|cfg)$') -and ($size -le 1048576))
  }
  if ($p.Contains("/")) { return $false }
  return ($leaf -match '\.(yaml|yml|json|toml|ini|conf|cfg)$')
}

function Get-ConfigFileList([string]$tree) {
  $list = New-Object System.Collections.ArrayList
  $stack = New-Object System.Collections.Stack
  $stack.Push("")
  while ($stack.Count -gt 0) {
    $rel = [string]$stack.Pop()
    if ($rel -eq "") { $dir = $tree } else { $dir = [IO.Path]::Combine($tree, $rel.Replace("/", [IO.Path]::DirectorySeparatorChar)) }
    $entries = @()
    try { $entries = [IO.Directory]::GetFileSystemEntries($dir) } catch { continue }
    foreach ($e in $entries) {
      $fi = New-Object System.IO.FileInfo $e
      $attrs = $null
      try { $attrs = $fi.Attributes } catch { continue }
      if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
      if ($rel -eq "") { $childRel = $fi.Name } else { $childRel = $rel + "/" + $fi.Name }
      if (($attrs -band [IO.FileAttributes]::Directory) -ne 0) { $stack.Push($childRel); continue }
      if (Test-ConfigFile $childRel ([long]$fi.Length)) {
        [void]$list.Add([pscustomobject]@{ rel = $childRel.Replace("\", "/"); full = $e; size = [long]$fi.Length })
      }
    }
  }
  return $list
}

function Write-ConfigZip([string]$zip, $files) {
  if ([IO.File]::Exists($zip)) { Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue }
  # PS 5.1: loading only System.IO.Compression.FileSystem does not bring in the
  # ZipArchiveMode enum -- load System.IO.Compression first or this throws
  # 'Unable to find type [IO.Compression.ZipArchiveMode]'.
  try { Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop } catch { }
  try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop } catch { }
  $archive = [IO.Compression.ZipFile]::Open($zip, [IO.Compression.ZipArchiveMode]::Create)
  try {
    foreach ($f in $files) {
      try { [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $f.full, $f.rel, [IO.Compression.CompressionLevel]::Optimal) | Out-Null } catch { }
    }
  } finally { $archive.Dispose() }
}

function New-ConfigBundle {
  param([string]$tree, [string]$work, [string[]]$included, [string]$prevId, [string]$treeSha)
  $zip = [IO.Path]::Combine($work, "config.zip")

  # 复用：上一张的 tree 指纹与本张完全相同 ⇒ 内容一模一样，直接把 zip 拷过来。
  # 只认压缩器是 zip 的上一张（bash 时代的 tar.zst 不能冒充 config.zip）。
  if ($prevId -ne "") {
    $prevDir = [IO.Path]::Combine($script:BackupRoot, $prevId)
    $prevMan = Read-JsonFile ([IO.Path]::Combine($prevDir, "manifest.json"))
    if ($null -ne $prevMan) {
      $prevSha = ""
      $prevBundle = ""
      $prevComp = ""
      try { $prevSha = [string]$prevMan.treeSha256 } catch { }
      try { $prevBundle = [string]$prevMan.configBundle } catch { }
      try { $prevComp = [string]$prevMan.configCompressor } catch { }
      if ($prevSha -ne "" -and $prevSha -eq $treeSha -and $prevComp -eq "zip" -and $prevBundle -ne "") {
        $prevZip = [IO.Path]::Combine($prevDir, $prevBundle)
        if ([IO.File]::Exists($prevZip)) {
          try {
            Copy-Item -LiteralPath $prevZip -Destination $zip -Force -ErrorAction Stop
            return [pscustomobject]@{ ok = $true; name = $prevBundle; bytes = [long](New-Object IO.FileInfo $zip).Length; reused = $true }
          } catch { }
        }
      }
    }
  }

  # 只打包「配置类」文件，用 ZipFile 逐条写相对路径：
  # Compress-Archive 会把整棵目录（含 sessions、node_modules）卷进来，还会对点文件报警。
  $configFiles = Get-ConfigFileList $tree
  Write-ConfigZip $zip $configFiles
  if (-not [IO.File]::Exists($zip)) {
    return [pscustomobject]@{ ok = $false; name = ""; bytes = [long]0; reused = $false }
  }
  $len = [long](New-Object IO.FileInfo $zip).Length
  if ($len -le 0) {
    return [pscustomobject]@{ ok = $false; name = ""; bytes = [long]0; reused = $false }
  }
  return [pscustomobject]@{ ok = $true; name = "config.zip"; bytes = $len; reused = $false }
}

# ── tree 构建：优先硬链接到上一张同路径、同大小、同 mtime 的文件 ────────────
function Copy-SnapshotTree {
  param([string]$srcRoot, [string]$dstRoot, [string]$prevRoot)
  $stats = [pscustomobject]@{ linked = [long]0; copied = [long]0 }
  [void][IO.Directory]::CreateDirectory($dstRoot)
  $stack = New-Object System.Collections.Stack
  $stack.Push("")
  while ($stack.Count -gt 0) {
    $rel = [string]$stack.Pop()
    if ($rel -eq "") {
      $srcDir = $srcRoot
      $dstDir = $dstRoot
    } else {
      $srcDir = [IO.Path]::Combine($srcRoot, $rel.Replace('/', [IO.Path]::DirectorySeparatorChar))
      $dstDir = [IO.Path]::Combine($dstRoot, $rel.Replace('/', [IO.Path]::DirectorySeparatorChar))
    }
    $entries = @()
    try { $entries = [IO.Directory]::GetFileSystemEntries($srcDir) } catch { continue }
    foreach ($e in $entries) {
      $fi = New-Object System.IO.FileInfo $e
      $attrs = $null
      try { $attrs = $fi.Attributes } catch { continue }
      if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
      if ($rel -eq "") { $childRel = $fi.Name } else { $childRel = $rel + "/" + $fi.Name }
      $dstPath = [IO.Path]::Combine($dstDir, $fi.Name)
      if (($attrs -band [IO.FileAttributes]::Directory) -ne 0) {
        if (-not [IO.Directory]::Exists($dstPath)) { [void][IO.Directory]::CreateDirectory($dstPath) }
        $stack.Push($childRel)
        continue
      }

      $size = [long]$fi.Length
      $linked = $false
      if ($prevRoot -ne "") {
        $prevPath = [IO.Path]::Combine($prevRoot, $childRel.Replace('/', [IO.Path]::DirectorySeparatorChar))
        $same = $false
        try {
          if ([IO.File]::Exists($prevPath)) {
            $pfi = New-Object System.IO.FileInfo $prevPath
            if ((($pfi.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) -and
                $pfi.Length -eq $size -and
                $pfi.LastWriteTimeUtc -eq $fi.LastWriteTimeUtc) {
              $same = $true
            }
          }
        } catch { $same = $false }
        if ($same) {
          try {
            New-Item -ItemType HardLink -Path $dstPath -Target $prevPath -ErrorAction Stop | Out-Null
            $linked = $true
          } catch { $linked = $false }
        }
      }

      if (-not $linked) {
        # 跨卷 / 新文件 / 内容变了：复制。复制期间文件被删（rsync 退出码 24 那种）就跳过。
        try {
          Copy-Item -LiteralPath $e -Destination $dstPath -Force -ErrorAction Stop
        } catch {
          if (-not [IO.File]::Exists($e)) { continue }
          throw
        }
        $dfi = New-Object System.IO.FileInfo $dstPath
        if ($dfi.LastWriteTimeUtc -ne $fi.LastWriteTimeUtc) { $dfi.LastWriteTimeUtc = $fi.LastWriteTimeUtc }
        $stats.copied = $stats.copied + 1
      } else {
        $stats.linked = $stats.linked + 1
      }
    }
  }
  return $stats
}

function Copy-DirTree {
  # restore 用：快照 → 工作目录，必须是真复制（硬链接回去会让恢复后改文件又改到备份）。
  param([string]$srcRoot, [string]$dstRoot)
  [void][IO.Directory]::CreateDirectory($dstRoot)
  $stack = New-Object System.Collections.Stack
  $stack.Push("")
  while ($stack.Count -gt 0) {
    $rel = [string]$stack.Pop()
    if ($rel -eq "") {
      $srcDir = $srcRoot
      $dstDir = $dstRoot
    } else {
      $srcDir = [IO.Path]::Combine($srcRoot, $rel.Replace('/', [IO.Path]::DirectorySeparatorChar))
      $dstDir = [IO.Path]::Combine($dstRoot, $rel.Replace('/', [IO.Path]::DirectorySeparatorChar))
    }
    $entries = @()
    try { $entries = [IO.Directory]::GetFileSystemEntries($srcDir) } catch { continue }
    foreach ($e in $entries) {
      $fi = New-Object System.IO.FileInfo $e
      $attrs = $null
      try { $attrs = $fi.Attributes } catch { continue }
      if (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
      if ($rel -eq "") { $childRel = $fi.Name } else { $childRel = $rel + "/" + $fi.Name }
      $dstPath = [IO.Path]::Combine($dstDir, $fi.Name)
      if (($attrs -band [IO.FileAttributes]::Directory) -ne 0) {
        if (-not [IO.Directory]::Exists($dstPath)) { [void][IO.Directory]::CreateDirectory($dstPath) }
        $stack.Push($childRel)
        continue
      }
      Copy-Item -LiteralPath $e -Destination $dstPath -Force -ErrorAction Stop
      $dfi = New-Object System.IO.FileInfo $dstPath
      if ($dfi.LastWriteTimeUtc -ne $fi.LastWriteTimeUtc) { $dfi.LastWriteTimeUtc = $fi.LastWriteTimeUtc }
    }
  }
}

function Abort-Create([string]$work) {
  if (-not [IO.Directory]::Exists($work)) { return }
  try { [void][IO.Directory]::CreateDirectory($script:TrashDir) } catch { }
  $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
  $leaf = [IO.Path]::GetFileName($work)
  if ($leaf.StartsWith(".tmp-")) { $leaf = $leaf.Substring(5) }
  $base = [IO.Path]::Combine($script:TrashDir, "partial-" + $leaf + "-" + $stamp)
  $dest = $base
  $k = 1
  while ([IO.Directory]::Exists($dest)) { $k = $k + 1; $dest = $base + "-" + $k }
  try {
    Move-Item -LiteralPath $work -Destination $dest -ErrorAction Stop
    Add-Log ("create: partial moved to " + $dest)
  } catch {
    Say ("guard-backup: 清理失败，半成品留在 " + $work)
  }
}

# ── create ──────────────────────────────────────────────────────────────────
function Get-SanitizedId([string]$s) {
  $t = [regex]::Replace($s, '[^A-Za-z0-9._-]', '-')
  $t = $t.Trim('-')
  if ($t.Length -gt 40) { $t = $t.Substring(0, 40) }
  if ($t -eq "") { return "r" }
  return $t
}

function Test-ValidId([string]$id) {
  if ([string]::IsNullOrEmpty($id)) { return $false }
  if ($id -eq "." -or $id -eq "..") { return $false }
  if ($id.StartsWith(".")) { return $false }
  if ($id -notmatch '^[A-Za-z0-9._-]+$') { return $false }
  # Windows 会吃掉名字末尾的点和空格，与其碰运气不如判非法
  if ($id -match '[ .]$') { return $false }
  return $true
}

function Get-DshVersion {
  if (-not $env:USERPROFILE) { return "unknown" }
  $base = [IO.Path]::Combine($env:USERPROFILE, ".dsh-cli")
  if (-not [IO.Directory]::Exists($base)) { return "unknown" }
  $names = @()
  foreach ($d in [IO.Directory]::GetDirectories($base)) { $names += [IO.Path]::GetFileName($d) }
  if ($names.Count -eq 0) { return "unknown" }
  [array]::Sort($names, [System.StringComparer]::Ordinal)
  return [string]$names[$names.Count - 1]
}

function Invoke-Create {
  param([string]$reason = "manual", [bool]$force = $false)

  $reason = Clean-Text $reason
  if ($reason -eq "") { $reason = "manual" }

  if (-not [IO.Directory]::Exists($script:DshHome)) { Fail 3 ("DSH_HOME 不存在: " + $script:DshHome) }

  $included = @(Get-IncludedExisting)
  if ($included.Count -eq 0) { Fail 1 ("DSH_HOME 里没有可备份的内容: " + $script:DshHome) }

  # create 总是建一张；「没变化就跳过」是 auto 的职责。--force 是契约里的参数，这里接受但不改变行为。
  $null = $force

  $prevId = Get-LatestId

  try { [void][IO.Directory]::CreateDirectory($script:BackupRoot) } catch { Fail 1 ("无法创建备份根目录: " + $script:BackupRoot) }
  try { [void][IO.Directory]::CreateDirectory($script:TrashDir) } catch { Fail 1 ("无法创建 trash: " + $script:TrashDir) }

  $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
  $base = $stamp + "-" + (Get-SanitizedId $reason)
  $id = $base
  $n = 1
  while ([IO.Directory]::Exists([IO.Path]::Combine($script:BackupRoot, $id)) -or
         [IO.Directory]::Exists([IO.Path]::Combine($script:BackupRoot, ".tmp-" + $id))) {
    $n = $n + 1
    $id = $base + "-" + $n
  }

  $work = [IO.Path]::Combine($script:BackupRoot, ".tmp-" + $id)
  $tree = [IO.Path]::Combine($work, "tree")
  try {
    [void][IO.Directory]::CreateDirectory($tree)
  } catch {
    Fail 1 ("无法创建备份目录: " + $work)
  }

  $prevTree = ""
  if ($prevId -ne "") {
    $cand = [IO.Path]::Combine($script:BackupRoot, $prevId, "tree")
    if ([IO.Directory]::Exists($cand)) { $prevTree = $cand }
  }

  $stLinked = [long]0
  $stCopied = [long]0
  try {
    foreach ($name in $included) {
      $src = [IO.Path]::Combine($script:DshHome, $name)
      $dst = [IO.Path]::Combine($tree, $name)
      if ([IO.Directory]::Exists($src)) {
        $prevItem = ""
        if ($prevTree -ne "") {
          $cand = [IO.Path]::Combine($prevTree, $name)
          if ([IO.Directory]::Exists($cand)) { $prevItem = $cand }
        }
        $st = Copy-SnapshotTree $src $dst $prevItem
        $stLinked = $stLinked + $st.linked
        $stCopied = $stCopied + $st.copied
      } elseif ([IO.File]::Exists($src)) {
        $fi = New-Object System.IO.FileInfo $src
        $linked = $false
        if ($prevTree -ne "") {
          $prevFile = [IO.Path]::Combine($prevTree, $name)
          $same = $false
          try {
            if ([IO.File]::Exists($prevFile)) {
              $pfi = New-Object System.IO.FileInfo $prevFile
              if ($pfi.Length -eq $fi.Length -and $pfi.LastWriteTimeUtc -eq $fi.LastWriteTimeUtc) { $same = $true }
            }
          } catch { $same = $false }
          if ($same) {
            try {
              New-Item -ItemType HardLink -Path $dst -Target $prevFile -ErrorAction Stop | Out-Null
              $linked = $true
            } catch { $linked = $false }
          }
        }
        if (-not $linked) {
          Copy-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop
          $dfi = New-Object System.IO.FileInfo $dst
          if ($dfi.LastWriteTimeUtc -ne $fi.LastWriteTimeUtc) { $dfi.LastWriteTimeUtc = $fi.LastWriteTimeUtc }
          $stCopied = $stCopied + 1
        } else {
          $stLinked = $stLinked + 1
        }
      }
    }
  } catch {
    Abort-Create $work
    Fail 1 ("复制失败：" + $_.Exception.Message)
  }

  # 以 tree 为准统计（硬链接的文件也各算一份，和 rsync 一致）。
  $treeFiles = @(Get-FileList $tree)
  $files = [long]$treeFiles.Count
  $bytes = [long]0
  $secrets = $false
  foreach ($f in $treeFiles) {
    $bytes = $bytes + [long]$f.size
    if ([string]$f.rel -match '(^|/)\.credentials\.yaml$') { $secrets = $true }
  }

  $treeSha = Get-IncludedHash $treeFiles ([string[]]$included)

  $patchSha = ""
  $patchFile = [IO.Path]::Combine($script:ProfileDir, "cordis.patch.yml")
  if ([IO.File]::Exists($patchFile)) {
    try { $patchSha = Get-Sha256File $patchFile } catch { $patchSha = "" }
  }

  $bundle = $null
  try {
    $bundle = New-ConfigBundle $tree $work ([string[]]$included) $prevId $treeSha
  } catch {
    Abort-Create $work
    Fail 1 ("配置包生成失败：" + $_.Exception.Message)
  }
  if ($null -eq $bundle -or -not $bundle.ok) {
    Abort-Create $work
    Fail 1 "配置包生成失败"
  }

  $created = (Get-Date).ToString("yyyy-MM-ddTHH:mm:sszzz")
  $m = [ordered]@{}
  $m["version"] = 1
  $m["id"] = $id
  $m["createdAt"] = $created
  $m["reason"] = $reason
  $m["kind"] = "hardlink"
  $m["dshVersion"] = Get-DshVersion
  $m["guardVersion"] = $script:GuardVersion
  $m["profile"] = $script:ProfileName
  $m["patchSha256"] = $patchSha
  $m["treeSha256"] = $treeSha
  $m["files"] = $files
  $m["bytes"] = $bytes
  $m["included"] = [string[]]$included
  $m["excluded"] = [string[]]$script:ExcludeOrder
  $m["configBundle"] = $bundle.name
  $m["configBytes"] = [long]$bundle.bytes
  $m["configCompressor"] = "zip"
  $m["containsSecrets"] = $secrets
  $m["status"] = "ok"

  try {
    Write-Utf8NoBom ([IO.Path]::Combine($work, "manifest.json")) ((ConvertTo-JsonText $m) + "`n")
    Write-Utf8NoBom ([IO.Path]::Combine($work, "AT")) ($created + "`n")
    Write-Utf8NoBom ([IO.Path]::Combine($work, "REASON")) ($reason + "`n")
  } catch {
    Abort-Create $work
    Fail 1 ("manifest 写入失败：" + $_.Exception.Message)
  }

  $final = [IO.Path]::Combine($script:BackupRoot, $id)
  try {
    Move-Item -LiteralPath $work -Destination $final -ErrorAction Stop
  } catch {
    Abort-Create $work
    Fail 1 "无法把备份落盘"
  }
  Add-Log ("create: id=" + $id + " reason=" + $reason + " files=" + $files + " bytes=" + $bytes +
    " linked=" + $stLinked + " copied=" + $stCopied + " config=" + $bundle.name + "(" + $bundle.bytes + ")")

  if ($script:Json) {
    $o = [ordered]@{}
    $o["ok"] = $true
    $o["id"] = $id
    $o["createdAt"] = $created
    $o["reason"] = $reason
    $o["files"] = $files
    $o["bytes"] = $bytes
    $o["configBytes"] = [long]$bundle.bytes
    $o["configCompressor"] = "zip"
    $o["treeSha256"] = $treeSha
    $o["containsSecrets"] = $secrets
    $o["path"] = $final
    Write-JsonLine (ConvertTo-JsonText $o)
  } else {
    Say ("已创建备份 " + $id)
    Say ("  文件 " + $files + " 个，逻辑大小 " + (Get-HumanBytes $bytes))
    $reuse = ""
    if ($bundle.reused) { $reuse = "，配置没动，复用上一张" }
    Say ("  配置包 " + $bundle.name + "（" + (Get-HumanBytes $bundle.bytes) + "，zip）" + $reuse)
    Say ("  目录 " + $final)
  }
}

# ── list ────────────────────────────────────────────────────────────────────
function Invoke-List {
  if (-not [IO.Directory]::Exists($script:BackupRoot)) {
    if ($script:Json) { Write-JsonLine '{"ok":true,"count":0,"backups":[]}' }
    else { Say ("还没有备份（" + $script:BackupRoot + " 不存在）") }
    return
  }
  $rows = @(Get-BackupRows)
  $sorted = @($rows | Sort-Object -Property ts, mt -Descending)

  if ($script:Json) {
    $items = @()
    foreach ($r in $sorted) {
      $d = $r.manifest
      $o = [ordered]@{}
      $o["id"] = [string]$d.id
      $o["createdAt"] = [string]$d.createdAt
      $o["reason"] = [string]$d.reason
      $o["files"] = [long]$d.files
      $o["bytes"] = [long]$d.bytes
      $o["configBytes"] = [long]$d.configBytes
      $o["configCompressor"] = [string]$d.configCompressor
      $o["containsSecrets"] = [bool]$d.containsSecrets
      $o["status"] = [string]$d.status
      $o["treeSha256"] = [string]$d.treeSha256
      $items += $o
    }
    $root = [ordered]@{}
    $root["ok"] = $true
    $root["count"] = $sorted.Count
    $root["backups"] = $items
    Write-JsonLine (ConvertTo-JsonText $root)
  } else {
    if ($sorted.Count -eq 0) { Say ("还没有备份（" + $script:BackupRoot + "）") }
    foreach ($r in $sorted) {
      $d = $r.manifest
      Say (([string]$d.id).PadRight(28) + " " + ([string]$d.reason).PadRight(10) + " " +
        ([string]$d.files).PadLeft(6) + " files " + (Get-HumanBytes ([long]$d.bytes)).PadLeft(10) + "  " + [string]$d.createdAt)
    }
  }
}

# ── show ────────────────────────────────────────────────────────────────────
function Invoke-Show([string]$id) {
  if ($id -eq "") { Fail 2 "show 需要 <id>" }
  if (-not (Test-ValidId $id)) { Fail 2 ("非法 id: " + $id) }
  $man = [IO.Path]::Combine($script:BackupRoot, $id, "manifest.json")
  if (-not [IO.File]::Exists($man)) { Fail 3 ("备份不存在: " + $id) }
  $doc = Read-JsonFile $man
  if ($null -eq $doc) { Fail 1 "manifest.json 解析失败" }

  if ($script:Json) {
    $o = [ordered]@{}
    $o["ok"] = $true
    $o["id"] = [string]$doc.id
    $o["manifest"] = $doc
    Write-JsonLine (ConvertTo-JsonText $o)
  } else {
    foreach ($p in $doc.PSObject.Properties) {
      $v = $p.Value
      if ($v -is [System.Collections.IEnumerable] -and -not ($v -is [string])) {
        $tmp = @()
        foreach ($x in $v) { $tmp += [string]$x }
        $v = ($tmp -join ", ")
      }
      Say (([string]$p.Name).PadRight(18) + " " + [string]$v)
    }
  }
}

# ── verify ──────────────────────────────────────────────────────────────────
function Test-ZipFile([string]$path) {
  if (-not ("System.IO.Compression.ZipFile" -as [type])) {
    try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop } catch { }
  }
  if ("System.IO.Compression.ZipFile" -as [type]) {
    try {
      $z = [System.IO.Compression.ZipFile]::OpenRead($path)
      try { $n = $z.Entries.Count } finally { $z.Dispose() }
      return ($n -ge 0)
    } catch { return $false }
  }
  # 兜底：zip 的本地文件头 + 中央目录结束标记
  try {
    $bytes = [IO.File]::ReadAllBytes($path)
    if ($bytes.Length -lt 22) { return $false }
    if ($bytes[0] -ne 0x50 -or $bytes[1] -ne 0x4B) { return $false }
    $start = [math]::Max(0, $bytes.Length - 65557)
    for ($i = $start; $i -le ($bytes.Length - 4); $i++) {
      if ($bytes[$i] -eq 0x50 -and $bytes[$i + 1] -eq 0x4B -and $bytes[$i + 2] -eq 0x05 -and $bytes[$i + 3] -eq 0x06) { return $true }
    }
    return $false
  } catch { return $false }
}

# 返回 0 通过 / 1 校验失败 / 3 目标不存在；原因放 msg。
function Invoke-VerifyImpl {
  param([string]$id, [bool]$writeLastGood)
  $result = [pscustomobject]@{ code = 0; msg = ""; files = [long]0; bytes = [long]0; compressor = "" }

  $dir = [IO.Path]::Combine($script:BackupRoot, $id)
  if (-not [IO.Directory]::Exists($dir)) { $result.code = 3; $result.msg = "备份不存在: " + $id; return $result }
  $man = [IO.Path]::Combine($dir, "manifest.json")
  if (-not [IO.File]::Exists($man)) { $result.code = 3; $result.msg = "manifest.json 不存在: " + $id; return $result }
  $tree = [IO.Path]::Combine($dir, "tree")
  if (-not [IO.Directory]::Exists($tree)) { $result.code = 1; $result.msg = "tree 不存在: " + $id; return $result }

  $doc = Read-JsonFile $man
  if ($null -eq $doc) { $result.code = 1; $result.msg = "manifest.json 解析失败"; return $result }

  $mFiles = [long]$doc.files
  $mBytes = [long]$doc.bytes
  $mSha = [string]$doc.treeSha256
  $mBundle = [string]$doc.configBundle
  $mCBytes = [long]$doc.configBytes
  $mComp = [string]$doc.configCompressor
  $mIncluded = @()
  if ($null -ne $doc.included) { foreach ($x in $doc.included) { $mIncluded += [string]$x } }

  $treeFiles = @(Get-FileList $tree)
  $files = [long]$treeFiles.Count
  $bytes = [long]0
  foreach ($f in $treeFiles) { $bytes = $bytes + [long]$f.size }
  $result.files = $files
  $result.bytes = $bytes
  $result.compressor = $mComp

  if ($files -ne $mFiles) { $result.code = 1; $result.msg = "文件数不吻合：manifest " + $mFiles + "，实际 " + $files; return $result }
  if ($bytes -ne $mBytes) { $result.code = 1; $result.msg = "总大小不吻合：manifest " + $mBytes + "，实际 " + $bytes; return $result }

  $actualSha = Get-IncludedHash $treeFiles ([string[]]$mIncluded)
  if ($mSha -ne "" -and $actualSha -ne $mSha) {
    $result.code = 1; $result.msg = "tree 指纹不吻合：内容或 mtime 被改过"; return $result
  }

  if ($mBundle -eq "") { $result.code = 1; $result.msg = "配置包不存在: <未记录>"; return $result }
  $bundle = [IO.Path]::Combine($dir, $mBundle)
  if (-not [IO.File]::Exists($bundle)) { $result.code = 1; $result.msg = "配置包不存在: " + $mBundle; return $result }
  $cbytes = [long](New-Object IO.FileInfo $bundle).Length
  if ($cbytes -ne $mCBytes) {
    $result.code = 1; $result.msg = "配置包大小不吻合：manifest " + $mCBytes + "，实际 " + $cbytes; return $result
  }
  if ($mComp -ne "zip") {
    $result.code = 1; $result.msg = "未知压缩器: " + $mComp; return $result
  }
  if (-not (Test-ZipFile $bundle)) {
    $result.code = 1; $result.msg = "配置包 zip 校验失败"; return $result
  }

  if ($writeLastGood) {
    try {
      [void][IO.Directory]::CreateDirectory($script:LastGood)
      Copy-Item -LiteralPath $man -Destination ([IO.Path]::Combine($script:LastGood, "manifest.json")) -Force -ErrorAction Stop
    } catch {
      Say ("guard-backup: 无法写入 " + [IO.Path]::Combine($script:LastGood, "manifest.json"))
    }
  }
  return $result
}

function Invoke-Verify([string]$id) {
  if ($id -eq "") { Fail 2 "verify 需要 <id>" }
  if (-not (Test-ValidId $id)) { Fail 2 ("非法 id: " + $id) }
  $r = Invoke-VerifyImpl $id $true
  if ($r.code -ne 0) {
    if ($r.code -eq 3) { Fail 3 $r.msg } else { Fail 1 $r.msg }
  }
  if ($script:Json) {
    $o = [ordered]@{}
    $o["ok"] = $true
    $o["id"] = $id
    $o["files"] = [long]$r.files
    $o["bytes"] = [long]$r.bytes
    $o["configCompressor"] = $r.compressor
    $o["lastGood"] = $true
    Write-JsonLine (ConvertTo-JsonText $o)
  } else {
    Say ("校验通过 " + $id + "：" + $r.files + " 个文件，" + (Get-HumanBytes $r.bytes) + "，配置包 zip 正常")
    Say ("已更新 " + [IO.Path]::Combine($script:LastGood, "manifest.json"))
  }
}

# ── delete / prune 共用：移进 trash ─────────────────────────────────────────
function Drop-DanglingLastGood([string]$id) {
  $lgMan = [IO.Path]::Combine($script:LastGood, "manifest.json")
  if (-not [IO.File]::Exists($lgMan)) { return }
  $doc = Read-JsonFile $lgMan
  $pointed = ""
  if ($null -ne $doc) { $pointed = [string]$doc.id }
  if ($pointed -ne $id) { return }
  $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
  $base = [IO.Path]::Combine($script:TrashDir, "last-good-" + $id + "-" + $stamp)
  $dest = $base
  $k = 1
  while ([IO.Directory]::Exists($dest)) { $k = $k + 1; $dest = $base + "-" + $k }
  try { [void][IO.Directory]::CreateDirectory($script:TrashDir) } catch { }
  try {
    Move-Item -LiteralPath $script:LastGood -Destination $dest -ErrorAction Stop
    Add-Log ("last-good 指向被删的 " + $id + "，已挪进 " + $dest)
  } catch { }
}

function Move-ToTrash([string]$id) {
  try { [void][IO.Directory]::CreateDirectory($script:TrashDir) } catch { Fail 1 "无法创建 trash" }
  $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
  $base = [IO.Path]::Combine($script:TrashDir, $id + "-" + $stamp)
  $dest = $base
  $k = 1
  while ([IO.Directory]::Exists($dest)) { $k = $k + 1; $dest = $base + "-" + $k }
  Move-Item -LiteralPath ([IO.Path]::Combine($script:BackupRoot, $id)) -Destination $dest -ErrorAction Stop
  Drop-DanglingLastGood $id
  return $dest
}

function Invoke-Delete([string]$id) {
  if ($id -eq "") { Fail 2 "delete 需要 <id>" }
  if (-not (Test-ValidId $id)) { Fail 2 ("非法 id: " + $id) }
  if ($id -eq "trash" -or $id -eq "last-good") { Fail 3 ("不是备份: " + $id) }
  if (-not [IO.Directory]::Exists([IO.Path]::Combine($script:BackupRoot, $id))) { Fail 3 ("备份不存在: " + $id) }

  $dest = ""
  try {
    $dest = Move-ToTrash $id
  } catch {
    Fail 1 ("移入 trash 失败: " + $id)
  }
  Add-Log ("delete: " + $id + " -> " + $dest)

  if ($script:Json) {
    $o = [ordered]@{}
    $o["ok"] = $true
    $o["id"] = $id
    $o["trash"] = $dest
    Write-JsonLine (ConvertTo-JsonText $o)
  } else {
    Say ("已删除 " + $id + "（移入 " + $dest + "，并未真正抹掉）")
  }
}

function Invoke-Prune([string]$keepRaw, [string]$maxGbRaw) {
  if ($keepRaw -notmatch '^\d+$') { Fail 2 ("--keep 需要非负整数: " + $keepRaw) }
  $keep = 0
  if (-not [int]::TryParse($keepRaw, [ref]$keep)) { Fail 2 ("--keep 需要非负整数: " + $keepRaw) }
  if ($maxGbRaw -notmatch '^\d+(\.\d+)?$') { Fail 2 ("--max-gb 需要非负数字: " + $maxGbRaw) }
  $maxGb = [double]::Parse($maxGbRaw, [Globalization.CultureInfo]::InvariantCulture)

  $rows = @(Get-BackupRows)
  $sorted = @($rows | Sort-Object -Property ts, mt -Descending)
  $remaining = @($sorted | Select-Object -First $keep)
  $deleted = @($sorted | Select-Object -Skip $keep)

  $total = 0.0
  foreach ($r in $remaining) { $total = $total + [double]([long]$r.manifest.bytes) }
  $limit = $maxGb * 1024.0 * 1024.0 * 1024.0
  while ($total -gt $limit -and $remaining.Count -gt 1) {
    $old = $remaining[$remaining.Count - 1]
    if ($remaining.Count -eq 1) { break }
    $tmp = @()
    for ($i = 0; $i -lt ($remaining.Count - 1); $i++) { $tmp += $remaining[$i] }
    $remaining = $tmp
    $deleted = @($deleted) + @($old)
    $total = $total - [double]([long]$old.manifest.bytes)
  }

  $delIds = @()
  $reclaimed = [long]0
  foreach ($r in $deleted) {
    $delIds += [string]$r.id
    $reclaimed = $reclaimed + [long]$r.manifest.bytes
  }

  if ($delIds.Count -gt 0) {
    Add-Log ("prune: deleting " + ($delIds -join " "))
    foreach ($one in $delIds) {
      try { [void](Move-ToTrash $one) } catch { Fail 1 ("移入 trash 失败: " + $one) }
    }
  }

  if ($script:Json) {
    $o = [ordered]@{}
    $o["ok"] = $true
    $o["deleted"] = [string[]]$delIds
    $o["kept"] = $remaining.Count
    $o["reclaimedBytes"] = $reclaimed
    Write-JsonLine (ConvertTo-JsonText $o)
  } else {
    if ($delIds.Count -eq 0) {
      Say ("没有需要裁剪的备份（保留 " + $remaining.Count + " 份）")
    } else {
      Say ("已裁剪 " + $delIds.Count + " 份（移入 " + $script:TrashDir + "），保留 " + $remaining.Count + " 份")
      foreach ($one in $delIds) { Say ("  - " + $one) }
    }
  }
}

# ── restore ─────────────────────────────────────────────────────────────────
function Get-DiffCounts([string]$treeItem, [string]$curItem) {
  $res = [pscustomobject]@{ added = [long]0; changed = [long]0; deleted = [long]0; applicable = $true }

  if ([IO.Directory]::Exists($treeItem)) {
    $snap = @(Get-FileList $treeItem)
    $curMap = @{}
    if ([IO.Directory]::Exists($curItem)) {
      foreach ($f in @(Get-FileList $curItem)) { $curMap[[string]$f.rel] = $f }
    }
    foreach ($f in $snap) {
      $key = [string]$f.rel
      if (-not $curMap.ContainsKey($key)) { $res.added = $res.added + 1; continue }
      $c = $curMap[$key]
      if (([long]$c.size -ne [long]$f.size) -or ([long]$c.mtime -ne [long]$f.mtime)) { $res.changed = $res.changed + 1 }
      $curMap.Remove($key)
    }
    $res.deleted = [long]$curMap.Count
  } elseif ([IO.File]::Exists($treeItem)) {
    if ([IO.File]::Exists($curItem)) {
      $a = New-Object System.IO.FileInfo $treeItem
      $b = New-Object System.IO.FileInfo $curItem
      if ($a.Length -ne $b.Length -or (Get-EpochSeconds $a.LastWriteTimeUtc) -ne (Get-EpochSeconds $b.LastWriteTimeUtc)) {
        $res.changed = $res.changed + 1
      }
    } else {
      $res.added = $res.added + 1
    }
  } elseif (Test-Path -LiteralPath $curItem) {
    $res.deleted = $res.deleted + 1
  } else {
    $res.applicable = $false
  }
  return $res
}

function Invoke-Restore {
  param([string]$id, [string]$mode = "dry")

  if ($id -eq "") { Fail 2 "restore 需要 <id>" }
  if (-not (Test-ValidId $id)) { Fail 2 ("非法 id: " + $id) }
  if (-not [IO.Directory]::Exists([IO.Path]::Combine($script:BackupRoot, $id))) { Fail 3 ("备份不存在: " + $id) }

  # 先把关：verify 不过就不许动任何东西（--yes 时顺手刷新 last-good）。
  $writeGood = $false
  if ($mode -eq "yes") { $writeGood = $true }
  $vr = Invoke-VerifyImpl $id $writeGood
  if ($vr.code -ne 0) {
    if ($vr.code -eq 3) { Fail 3 $vr.msg } else { Fail 1 ("校验失败，拒绝恢复：" + $vr.msg) }
  }

  $tree = [IO.Path]::Combine($script:BackupRoot, $id, "tree")
  $order = @(Get-IncludeOrder)

  if ($mode -eq "dry") {
    $items = @()
    $totalAdd = [long]0
    $totalChg = [long]0
    $totalDel = [long]0
    foreach ($name in $order) {
      $t = [IO.Path]::Combine($tree, $name)
      $c = [IO.Path]::Combine($script:DshHome, $name)
      $d = Get-DiffCounts $t $c
      if (-not $d.applicable) { continue }
      if (($d.added + $d.changed + $d.deleted) -eq 0) { continue }
      $row = [ordered]@{}
      $row["name"] = $name
      $row["added"] = [long]$d.added
      $row["changed"] = [long]$d.changed
      $row["deleted"] = [long]$d.deleted
      $items += $row
      $totalAdd = $totalAdd + $d.added
      $totalChg = $totalChg + $d.changed
      $totalDel = $totalDel + $d.deleted
    }

    if ($script:Json) {
      $o = [ordered]@{}
      $o["ok"] = $true
      $o["id"] = $id
      $o["dryRun"] = $true
      $o["items"] = $items
      $o["added"] = $totalAdd
      $o["changed"] = $totalChg
      $o["deleted"] = $totalDel
      Write-JsonLine (ConvertTo-JsonText $o)
    } else {
      Say ("恢复预演 " + $id + "（不会写任何文件）")
      if ($items.Count -eq 0) {
        Say "  目标已经和这份备份一致"
      } else {
        foreach ($row in $items) {
          Say ("  " + $row["name"] + ": 新增 " + $row["added"] + "，改动 " + $row["changed"] + "，删除 " + $row["deleted"])
        }
        Say ("合计：新增 " + $totalAdd + "，改动 " + $totalChg + "，删除 " + $totalDel)
        Say ("加 --yes 才会真的恢复；动手前当前内容会移到 " + [IO.Path]::Combine($script:DshHome, "guard") + "\pre-restore-<时间戳>\")
      }
    }
    return
  }

  # --yes：真的动手。先把每个受保护顶层项的现有内容整体挪走（既是回退点，
  # 也让后面的复制天然带上 --delete 语义——只作用于这一个个顶层项，不碰整棵 DSH_HOME）。
  $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
  # 文档与 bash 版都在 $DSH_HOME/guard/ 下留回退点；放 backupRoot 里会和备份混在一起。
  $preBase = [IO.Path]::Combine([IO.Path]::Combine($script:DshHome, "guard"), "pre-restore-" + $stamp)
  $pre = $preBase
  $k = 1
  while (Test-Path -LiteralPath $pre) { $k = $k + 1; $pre = $preBase + "-" + $k }
  Add-Log ("restore: id=" + $id + " pre-restore=" + $pre)
  try {
    [void][IO.Directory]::CreateDirectory($pre)
  } catch {
    Fail 1 ("无法创建 pre-restore 目录: " + $pre)
  }

  foreach ($name in $order) {
    $cur = [IO.Path]::Combine($script:DshHome, $name)
    if (-not (Test-Path -LiteralPath $cur)) { continue }
    try {
      Move-Item -LiteralPath $cur -Destination ([IO.Path]::Combine($pre, $name)) -Force -ErrorAction Stop
    } catch {
      Fail 1 ("移动到 pre-restore 失败: " + $name)
    }
  }

  $restored = @()
  foreach ($name in $order) {
    $t = [IO.Path]::Combine($tree, $name)
    $c = [IO.Path]::Combine($script:DshHome, $name)
    if ([IO.Directory]::Exists($t)) {
      try { Copy-DirTree $t $c } catch { Fail 1 ("恢复 " + $name + " 失败: " + $_.Exception.Message) }
      $restored += $name
    } elseif ([IO.File]::Exists($t)) {
      try { Copy-Item -LiteralPath $t -Destination $c -Force -ErrorAction Stop } catch { Fail 1 ("恢复 " + $name + " 失败: " + $_.Exception.Message) }
      $restored += $name
    }
  }
  Add-Log ("restore: done id=" + $id + " items=" + ($restored -join ","))

  if ($script:Json) {
    $o = [ordered]@{}
    $o["ok"] = $true
    $o["restored"] = $id
    $o["preRestore"] = $pre
    $o["items"] = [string[]]$restored
    Write-JsonLine (ConvertTo-JsonText $o)
  } else {
    if ($restored.Count -eq 0) { Say ("已从 " + $id + " 恢复：（无可恢复项）") }
    else { Say ("已从 " + $id + " 恢复：" + ($restored -join ", ")) }
    Say ("恢复前的当前内容在 " + $pre)
  }
}

# ── auto ────────────────────────────────────────────────────────────────────
function Invoke-Auto([bool]$force) {
  if (-not [IO.Directory]::Exists($script:DshHome)) { Fail 3 ("DSH_HOME 不存在: " + $script:DshHome) }
  $included = @(Get-IncludedExisting)
  if ($included.Count -eq 0) { Fail 1 ("DSH_HOME 里没有可备份的内容: " + $script:DshHome) }

  $prevId = Get-LatestId
  if ($prevId -eq "") {
    Invoke-Create "auto" $false
    return
  }

  $cur = Get-SourceHash $script:DshHome ([string[]]$included)
  $prevMan = Read-JsonFile ([IO.Path]::Combine($script:BackupRoot, $prevId, "manifest.json"))
  $prevSha = ""
  if ($null -ne $prevMan) { try { $prevSha = [string]$prevMan.treeSha256 } catch { } }

  if ($prevSha -ne "" -and $prevSha -eq $cur) {
    if ($script:Json) { Write-JsonLine '{"ok":true,"skipped":"no-change"}' }
    else { Say ("没有变化，跳过（上一张 " + $prevId + "）") }
    return
  }

  $minRaw = Get-EnvOrEmpty "DSH_BACKUP_MIN_HOURS"
  if ($minRaw -eq "") { $minRaw = "24" }
  if ($minRaw -notmatch '^\d+(\.\d+)?$') { Fail 2 ("DSH_BACKUP_MIN_HOURS 不是非负数: " + $minRaw) }
  $minHours = [double]::Parse($minRaw, [Globalization.CultureInfo]::InvariantCulture)

  $prevCreated = ""
  if ($null -ne $prevMan) { try { $prevCreated = [string]$prevMan.createdAt } catch { } }
  $createdDt = ConvertFrom-IsoSeconds $prevCreated
  $age = 0.0
  $hasAge = $false
  if ($null -ne $createdDt) {
    $hasAge = $true
    $age = ((Get-Date).ToUniversalTime() - $createdDt).TotalSeconds
    if ($age -lt 0) { $age = 0 }
  }
  if (-not $force -and $hasAge -and $age -lt ($minHours * 3600)) {
    if ($script:Json) { Write-JsonLine '{"ok":true,"skipped":"too-soon"}' }
    else { Say ("距上一张 " + $prevId + " 只过了 " + [long]($age / 60) + " 分钟（下限 " + $minRaw + " 小时），跳过") }
    return
  }

  Invoke-Create "auto" $false
}

# ── config ──────────────────────────────────────────────────────────────────
function Invoke-Config([string]$root, [string]$secrets) {
  $map = Get-ConfigMap
  $changed = $false

  if ($root -ne "") {
    $expanded = [Environment]::ExpandEnvironmentVariables($root)
    if ($expanded.StartsWith("~")) {
      $tail = $expanded.Substring(1)
      if ($script:HomeDir -ne "") { $expanded = $script:HomeDir + $tail } else { $expanded = $tail }
    }
    $full = Get-FullPath $expanded
    $map["backupRoot"] = $full
    $changed = $true
  }
  if ($secrets -ne "") {
    $map["includeSecrets"] = ConvertTo-BoolStrict $secrets
    $changed = $true
  }
  if ($changed) {
    try {
      Write-Utf8NoBom $script:ConfigFile ((ConvertTo-JsonText $map -Indent 2) + "`n")
    } catch {
      Fail 1 ("写配置失败: " + $script:ConfigFile)
    }
    # 刚写进去的值要立刻反映到输出里，否则 config 自己的回显会骗人。
    $script:CfgMap = Get-ConfigMap
    $script:BackupRoot = Get-EffectiveRoot
    $script:IncludeSecrets = Get-EffectiveSecrets
  }

  $exists = [IO.File]::Exists($script:ConfigFile)
  if ($script:Json) {
    $o = [ordered]@{}
    $o["ok"] = $true
    $o["configFile"] = $script:ConfigFile
    $o["configExists"] = $exists
    $o["backupRoot"] = $script:BackupRoot
    $o["includeSecrets"] = $script:IncludeSecrets
    Write-JsonLine (ConvertTo-JsonText $o)
  } else {
    Say ("配置文件 " + $script:ConfigFile + "（" + $(if ($exists) { "存在" } else { "还没有" }) + "）")
    Say ("备份位置 " + $script:BackupRoot)
    Say ("含凭据   " + $script:IncludeSecrets)
  }
}

# ── reveal ──────────────────────────────────────────────────────────────────
function Invoke-Reveal([string]$id) {
  $target = $script:BackupRoot
  if ($id -ne "") { $target = [IO.Path]::Combine($script:BackupRoot, $id) }
  if (-not (Test-Path -LiteralPath $target)) { Fail 3 ("目录不存在: " + $target) }

  if ([IO.Path]::DirectorySeparatorChar -eq [char]'\') {
    try { Start-Process -FilePath "explorer.exe" -ArgumentList ('"' + $target + '"') -ErrorAction Stop | Out-Null } catch { }
  } else {
    $xdg = Get-Command xdg-open -ErrorAction SilentlyContinue
    if ($xdg) { try { Start-Process -FilePath $xdg.Source -ArgumentList $target -ErrorAction Stop | Out-Null } catch { } }
  }
  Write-JsonLine (ConvertTo-JsonText ([ordered]@{ ok = $true; opened = $target }))
}

# ── 参数解析（手写：--json 是参数值，不是 PowerShell 开关）───────────────────
function Invoke-CreateCmd([string[]]$argv) {
  $reason = "manual"
  $force = $false
  $i = 0
  while ($i -lt $argv.Count) {
    $a = $argv[$i]
    if ($a -eq "--reason") {
      if ($i + 1 -ge $argv.Count) { Fail 2 "--reason 需要一个值" }
      $reason = $argv[$i + 1]; $i += 2
    } elseif ($a -eq "--force") { $force = $true; $i++ }
    elseif ($a -eq "--json") { $i++ }
    else { Fail 2 ("未知参数: " + $a) }
  }
  Invoke-Create $reason $force
}

function Invoke-ListCmd([string[]]$argv) {
  $i = 0
  while ($i -lt $argv.Count) {
    if ($argv[$i] -eq "--json") { $i++ }
    else { Fail 2 ("未知参数: " + $argv[$i]) }
  }
  Invoke-List
}

function Invoke-IdCmd([string[]]$argv, [string]$name) {
  $id = ""
  $i = 0
  while ($i -lt $argv.Count) {
    $a = $argv[$i]
    if ($a -eq "--json") { $i++ }
    elseif ($a.StartsWith("-")) { Fail 2 ("未知参数: " + $a) }
    else {
      if ($id -ne "") { Fail 2 ("多余参数: " + $a) }
      $id = $a; $i++
    }
  }
  if ($id -eq "") { Fail 2 ($name + " 需要 <id>") }
  return $id
}

function Invoke-ShowCmd([string[]]$argv) { Invoke-Show (Invoke-IdCmd $argv "show") }
function Invoke-DeleteCmd([string[]]$argv) { Invoke-Delete (Invoke-IdCmd $argv "delete") }
function Invoke-VerifyCmd([string[]]$argv) { Invoke-Verify (Invoke-IdCmd $argv "verify") }

function Invoke-RestoreCmd([string[]]$argv) {
  $id = ""
  $mode = "dry"
  $sawYes = $false
  $sawDry = $false
  $i = 0
  while ($i -lt $argv.Count) {
    $a = $argv[$i]
    if ($a -eq "--dry-run") { $sawDry = $true; $mode = "dry"; $i++ }
    elseif ($a -eq "--yes") { $sawYes = $true; $mode = "yes"; $i++ }
    elseif ($a -eq "--json") { $i++ }
    elseif ($a.StartsWith("-")) { Fail 2 ("未知参数: " + $a) }
    else {
      if ($id -ne "") { Fail 2 ("多余参数: " + $a) }
      $id = $a; $i++
    }
  }
  if ($sawYes -and $sawDry) { Fail 2 "--dry-run 与 --yes 不能同时用" }
  Invoke-Restore $id $mode
}

function Invoke-PruneCmd([string[]]$argv) {
  $keep = $script:KeepRaw
  $maxGb = $script:MaxGbRaw
  $i = 0
  while ($i -lt $argv.Count) {
    $a = $argv[$i]
    if ($a -eq "--keep") {
      if ($i + 1 -ge $argv.Count) { Fail 2 "--keep 需要一个值" }
      $keep = $argv[$i + 1]; $i += 2
    } elseif ($a -eq "--max-gb") {
      if ($i + 1 -ge $argv.Count) { Fail 2 "--max-gb 需要一个值" }
      $maxGb = $argv[$i + 1]; $i += 2
    } elseif ($a -eq "--json") { $i++ }
    else { Fail 2 ("未知参数: " + $a) }
  }
  Invoke-Prune $keep $maxGb
}

function Invoke-AutoCmd([string[]]$argv) {
  $force = $false
  $i = 0
  while ($i -lt $argv.Count) {
    if ($argv[$i] -eq "--force") { $force = $true; $i++ }
    elseif ($argv[$i] -eq "--json") { $i++ }
    else { Fail 2 ("未知参数: " + $argv[$i]) }
  }
  Invoke-Auto $force
}

function Invoke-ConfigCmd([string[]]$argv) {
  $root = ""
  $secrets = ""
  $i = 0
  while ($i -lt $argv.Count) {
    $a = $argv[$i]
    if ($a -eq "--root") {
      if ($i + 1 -ge $argv.Count) { Fail 2 "--root 需要一个值" }
      $root = $argv[$i + 1]; $i += 2
    } elseif ($a -eq "--secrets") {
      if ($i + 1 -ge $argv.Count) { Fail 2 "--secrets 需要一个值" }
      $secrets = $argv[$i + 1]; $i += 2
    } elseif ($a -eq "--json") { $i++ }
    else { Fail 2 ("未知参数: " + $a) }
  }
  Invoke-Config $root $secrets
}

function Invoke-RevealCmd([string[]]$argv) {
  $id = ""
  $i = 0
  while ($i -lt $argv.Count) {
    $a = $argv[$i]
    if ($a -eq "--json") { $i++ }
    elseif ($a.StartsWith("-")) { Fail 2 ("未知参数: " + $a) }
    else {
      if ($id -ne "") { Fail 2 ("多余参数: " + $a) }
      $id = $a; $i++
    }
  }
  Invoke-Reveal $id
}

# ── 全局状态初始化（函数定义之后：PowerShell 顺序执行）────────────────────
# 用户目录：优先 DSH_HOME，其次 %USERPROFILE%\.dsh。
$script:HomeDir = ""
if ($env:USERPROFILE) { $script:HomeDir = $env:USERPROFILE }
$script:DshHome = Get-EnvOrEmpty "DSH_HOME"
if ($script:DshHome -eq "") {
  if ($script:HomeDir -ne "") { $script:DshHome = [IO.Path]::Combine($script:HomeDir, ".dsh") }
  else { $script:DshHome = ".dsh" }
}
$script:DshHome = Remove-TrailingSep $script:DshHome

$script:ConfigFile = [IO.Path]::Combine([IO.Path]::Combine($script:DshHome, "guard"), "config.json")

$script:ProfileDir = Get-EnvOrEmpty "DSH_PROFILE_DIR"
if ($script:ProfileDir -eq "") { $script:ProfileDir = [IO.Path]::Combine([IO.Path]::Combine($script:DshHome, "profiles"), "web") }
$script:ProfileDir = Remove-TrailingSep $script:ProfileDir
$script:ProfileName = [IO.Path]::GetFileName($script:ProfileDir)
if ($script:ProfileName -eq "") { $script:ProfileName = "web" }

$script:Log = Get-EnvOrEmpty "DSH_GUARD_LOG"
if ($script:Log -eq "") { $script:Log = [IO.Path]::Combine($script:DshHome, "guard.log") }

# guardVersion 跟脚本同目录的 VERSION 走（装到别处时可以放一份）。没有就是 unknown。
$script:GuardVersion = "unknown"
$script:VersionFile = [IO.Path]::Combine((Get-ScriptDir), "VERSION")
if ([IO.File]::Exists($script:VersionFile)) {
  try {
    $v = ([IO.File]::ReadAllText($script:VersionFile, [Text.Encoding]::UTF8)).Trim()
    if ($v -ne "") { $script:GuardVersion = $v }
  } catch { }
}

# 配置优先级：环境变量 > config.json > 默认。
$script:CfgMap = Get-ConfigMap
$script:BackupRoot = Get-EffectiveRoot
$script:IncludeSecrets = Get-EffectiveSecrets
$script:TrashDir = [IO.Path]::Combine($script:BackupRoot, "trash")
$script:LastGood = [IO.Path]::Combine($script:BackupRoot, "last-good")

$script:KeepRaw = Get-EnvOrEmpty "DSH_BACKUP_KEEP"
if ($script:KeepRaw -eq "") { $script:KeepRaw = "7" }
$script:MaxGbRaw = Get-EnvOrEmpty "DSH_BACKUP_MAX_GB"
if ($script:MaxGbRaw -eq "") { $script:MaxGbRaw = "20" }

# ── 入口 ────────────────────────────────────────────────────────────────────
$cmd = ""
if ($script:Argv.Count -gt 0) { $cmd = [string]$script:Argv[0] }

if ($cmd -eq "") { Show-Usage; exit 2 }
if ($cmd -eq "-h" -or $cmd -eq "--help") { Show-Usage; exit 0 }

$rest = @()
for ($i = 1; $i -lt $script:Argv.Count; $i++) { $rest += [string]$script:Argv[$i] }

switch ($cmd) {
  "create"  { Invoke-CreateCmd $rest }
  "list"    { Invoke-ListCmd $rest }
  "show"    { Invoke-ShowCmd $rest }
  "delete"  { Invoke-DeleteCmd $rest }
  "restore" { Invoke-RestoreCmd $rest }
  "prune"   { Invoke-PruneCmd $rest }
  "verify"  { Invoke-VerifyCmd $rest }
  "auto"    { Invoke-AutoCmd $rest }
  "config"  { Invoke-ConfigCmd $rest }
  "reveal"  { Invoke-RevealCmd $rest }
  default   { Fail 2 ("未知命令: " + $cmd) }
}
