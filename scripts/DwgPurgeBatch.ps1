<#
.SYNOPSIS
    Drawing Purge - Batch Purge工具（accoreconsole 无界面驱动）

.DESCRIPTION
    默认（-Engine Auto）调用同目录的 DwgPurgeNativeBatch.ps1，只依赖 AutoCAD
    自带命令清理，不需要第三方插件；需要旧版 Drawing Purge 插件时传 -Engine Plugin。
    插件引擎每张图纸独立一个进程，因此：
      - 某一张图纸出错不会影响其他图纸
      - 可以精确定位到底是哪一张图纸出问题
      - 每张图纸的完整 AutoCAD 输出单独存档，出错原因可追溯

.PARAMETER Path
    要清理的文件夹，或单个 .dwg 文件

.PARAMETER OutDir
    输出目录，只用来放日志和 report.csv（KB 级别）。
    -InPlace 模式下默认 %TEMP%\dwgpurge_<时间戳>；
    另存模式默认在源目录旁边建 _PurgeOut_<时间戳>。

.PARAMETER InPlace
    直接清理原文件。每张图先在同目录生成 <文件名>.purgebak
    临时备份，校验通过后立即彻底删除，不在任何其他位置留副本。

.PARAMETER Recurse
    递归处理子文件夹

.PARAMETER TimeoutSec
    单张图纸超时秒数，默认 300。超大图纸建议给到 900。

.PARAMETER MinSizeMB
    只处理大于等于该大小（MB）的图纸，跳过收益很小的碎图。

.PARAMETER MaxFiles
    只处理最大的 N 张（按大小降序），用于先跑一批试水。

.PARAMETER Engine
    Auto（默认，优先原生引擎）、Native（原生引擎）或 Plugin（旧版第三方插件引擎）

.PARAMETER BatchSize
    原生引擎单进程连续处理的图纸数，默认 10；设为 1 则逐张独立进程

.PARAMETER BatchMaxMB
    原生引擎单批累计原始体积上限（MB），默认 256；0 表示不限

.EXAMPLE
    .\DwgPurgeBatch.ps1 -Path "D:\图纸" -Recurse

.EXAMPLE
    .\DwgPurgeBatch.ps1 -Path "D:\图纸" -Recurse -MinSizeMB 20 -MaxFiles 50 -TimeoutSec 900

.EXAMPLE
    .\DwgPurgeBatch.ps1 -Path "D:\图纸\某张.dwg" -InPlace
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Path,

    [string]$OutDir = '',

    [switch]$InPlace,

    [switch]$Recurse,

    [int]$TimeoutSec = 300,

    [double]$MinSizeMB = 0,

    [int]$MaxFiles = 0,

    [string]$FileList = '',

    [switch]$Fresh,

    [switch]$DryRun,

    [ValidateSet('Auto', 'Native', 'Plugin')]
    [string]$Engine = 'Auto',

    [ValidateRange(1, 200)]
    [int]$BatchSize = 10,

    [double]$BatchMaxMB = 256
)

$ErrorActionPreference = 'Stop'

$nativeScript = Join-Path $PSScriptRoot 'DwgPurgeNativeBatch.ps1'
$useNative = ($Engine -eq 'Native') -or (($Engine -eq 'Auto') -and (Test-Path -LiteralPath $nativeScript))
if ($useNative) {
    if (-not (Test-Path -LiteralPath $nativeScript)) {
        Write-Host "[ERROR] Native engine script not found: $nativeScript" -ForegroundColor Red
        exit 1
    }
    $passArgs = @{}
    foreach ($name in @('Path', 'OutDir', 'InPlace', 'Recurse', 'TimeoutSec', 'MinSizeMB', 'MaxFiles', 'FileList', 'Fresh', 'DryRun')) {
        if ($PSBoundParameters.ContainsKey($name)) { $passArgs[$name] = $PSBoundParameters[$name] }
    }
    $passArgs['BatchSize'] = $BatchSize
    $passArgs['BatchMaxMB'] = $BatchMaxMB
    & $nativeScript @passArgs
    exit $LASTEXITCODE
}

# ---------------------------------------------------------------- 语言
# 系统代码页为中文(936/54936)或 UTF-8(65001) 时输出中文，否则输出英文，
# 避免在非中文代码页下出现乱码。
$script:UseCN = $false
try {
    $cp = [Console]::OutputEncoding.CodePage
    if ($cp -eq 936 -or $cp -eq 54936 -or $cp -eq 65001) { $script:UseCN = $true }
} catch { }

function T([string]$cn, [string]$en) {
    if ($script:UseCN) { return $cn } else { return $en }
}

# ---------------------------------------------------------------- 辅助函数

function Write-Head([string]$text) {
    Write-Host ''
    Write-Host ('=' * 62) -ForegroundColor DarkCyan
    Write-Host "  $text" -ForegroundColor Cyan
    Write-Host ('=' * 62) -ForegroundColor DarkCyan
}

function Find-AccoreConsole {
    $roots = @("$env:ProgramFiles\Autodesk", "${env:ProgramFiles(x86)}\Autodesk")
    $found = @()
    foreach ($r in $roots) {
        if (-not (Test-Path $r)) { continue }
        Get-ChildItem $r -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'AutoCAD 20*' } |
            ForEach-Object {
                $exe = Join-Path $_.FullName 'accoreconsole.exe'
                if (Test-Path $exe) {
                    $year = 0
                    if ($_.Name -match '(\d{4})') { $year = [int]$Matches[1] }
                    $found += [pscustomobject]@{ Exe = $exe; Year = $year; Dir = $_.FullName }
                }
            }
    }
    if ($found.Count -eq 0) { return $null }
    return ($found | Sort-Object Year -Descending | Select-Object -First 1)
}

function Get-ModuleRelPath([int]$Year) {
    if ($Year -ge 2025) { return 'Contents\Windows\2025\AVVADrawingPurge09-2025.dll' }
    if ($Year -ge 2021) { return 'Contents\Windows\2021-2024\AVVADrawingPurge09-2021-2024.dll' }
    if ($Year -ge 2018) { return 'Contents\Windows\2018-2019\AVVADrawingPurge08-2018-2019.dll' }
    if ($Year -ge 2016) { return 'Contents\Windows\2016-2017\AVVADrawingPurge08-2016-2017.dll' }
    if ($Year -eq 2015) { return 'Contents\Windows\2015\AVVADrawingPurge08-2015.dll' }
    if ($Year -ge 2013) { return 'Contents\Windows\2013-2014\AVVADrawingPurge08-2013-2014.dll' }
    if ($Year -eq 2012) { return 'Contents\Windows\2012\AVVADrawingPurge08-2012.dll' }
    return $null
}

function Find-PluginDll([int]$Year) {
    $rel = Get-ModuleRelPath $Year
    if (-not $rel) { return $null }
    $bundleNames = @('AVVADwgPurge.bundle', 'AVVADwgPurge83.bundle')
    $repoRoot = Split-Path -Parent $PSScriptRoot
    $bases = @(
        (Join-Path $env:APPDATA 'Autodesk\ApplicationPlugins'),
        (Join-Path $env:ProgramData 'Autodesk\ApplicationPlugins'),
        (Join-Path $repoRoot 'vendor'),
        $PSScriptRoot
    )
    foreach ($b in $bases) {
        foreach ($n in $bundleNames) {
            $p = Join-Path (Join-Path $b $n) $rel
            if (Test-Path $p) { return $p }
        }
    }
    return $null
}

function Format-Size([long]$bytes) {
    if ($bytes -ge 1MB) { return ('{0:N2} MB' -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ('{0:N1} KB' -f ($bytes / 1KB)) }
    return "$bytes B"
}

function Test-DwgIntact([string]$path) {
    # 校验 DWG 文件头是否为 AC10xx，用于判断强杀后文件是否被写坏
    try {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $buf = New-Object byte[] 6
            $n = $fs.Read($buf, 0, 6)
        } finally { $fs.Close() }
        if ($n -lt 6) { return $false }
        $s = [System.Text.Encoding]::ASCII.GetString($buf)
        return ($s -match '^AC10\d\d$')
    } catch {
        return $false
    }
}

function Get-FileSha256([string]$path) {
    try {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try { return [System.BitConverter]::ToString($sha.ComputeHash($fs)).Replace('-', '') }
            finally { $sha.Dispose() }
        } finally { $fs.Close() }
    } catch {
        return $null
    }
}

function Test-SameFileContent([string]$pathA, [string]$pathB) {
    try {
        if (-not (Test-Path -LiteralPath $pathA) -or -not (Test-Path -LiteralPath $pathB)) { return $false }
        $a = Get-Item -LiteralPath $pathA -Force -ErrorAction Stop
        $b = Get-Item -LiteralPath $pathB -Force -ErrorAction Stop
        if ($a.Length -ne $b.Length) { return $false }
        $ha = Get-FileSha256 $pathA
        $hb = Get-FileSha256 $pathB
        return ($ha -and $hb -and $ha -eq $hb)
    } catch {
        return $false
    }
}

function Get-StatusFromOutput([string]$out, [int]$code) {
    if ($code -eq 0 -and $out -match 'Purge finished Successfully') { return 'Success' }
    if ($code -eq 434) { return 'InvalidFile' }
    if ($out -match 'Drawing file is not valid') { return 'InvalidFile' }
    if ($out -match 'Unknown command "DWG-PURGE-CONSOLE"') { return 'PluginNotLoaded' }
    if ($out -match 'was not found|Cannot open|Unable to open') { return 'OpenFailed' }
    if ($code -ne 0) { return "Error($code)" }
    return 'NoOutput'
}

function Get-ShortHash([string]$text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($text.ToLowerInvariant())
        return [System.BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').Substring(0, 24)
    } finally { $sha.Dispose() }
}

function Get-DirLocks([string[]]$dirs) {
    # 同一目录同一时间只允许一个原地清理任务；不同 OutDir 也不能同时写同一批图纸。
    $locks = @()
    foreach ($d in ($dirs | Where-Object { $_ } | Sort-Object -Unique)) {
        $m = New-Object System.Threading.Mutex($false, ('Local\DwgPurge_' + (Get-ShortHash $d)))
        $got = $false
        try { $got = $m.WaitOne(0) }
        catch [System.Threading.AbandonedMutexException] { $got = $true }
        if (-not $got) {
            $m.Dispose()
            foreach ($held in $locks) {
                try { $held.ReleaseMutex() } catch { }
                $held.Dispose()
            }
            return $null
        }
        $locks += $m
    }
    return $locks
}

function Release-DirLocks($locks) {
    foreach ($m in @($locks)) {
        if ($m) {
            try { $m.ReleaseMutex() } catch { }
            $m.Dispose()
        }
    }
}

# ---------------------------------------------------------------- 环境检查

Write-Head (T 'Drawing Purge 批量清理' 'Drawing Purge - Batch Purge')

$accore = Find-AccoreConsole
if (-not $accore) {
    Write-Host (T '  [错误] 没找到 accoreconsole.exe，请确认已安装 AutoCAD 2013 或更高版本。' '  [ERROR] accoreconsole.exe not found. AutoCAD 2013 or later is required.') -ForegroundColor Red
    exit 1
}
Write-Host (T "  AutoCAD 核心 : $($accore.Exe)" "  AutoCAD core : $($accore.Exe)") -ForegroundColor Gray
Write-Host (T "  AutoCAD 年份 : $($accore.Year)" "  AutoCAD year : $($accore.Year)") -ForegroundColor Gray

$dll = Find-PluginDll $accore.Year
if (-not $dll) {
    Write-Host (T "  [错误] 找不到匹配 AutoCAD $($accore.Year) 的插件 DLL。" "  [ERROR] No plugin DLL matches AutoCAD $($accore.Year).") -ForegroundColor Red
    Write-Host (T '         请先把 AVVADwgPurge.bundle / AVVADwgPurge83.bundle 放到插件目录。' '         Please place AVVADwgPurge.bundle / AVVADwgPurge83.bundle into the plugin folder first.') -ForegroundColor Yellow
    exit 1
}
Write-Host (T "  插件模块     : $dll" "  Plugin DLL   : $dll") -ForegroundColor Gray

# ---------------------------------------------------------------- 收集文件

if (-not (Test-Path -LiteralPath $Path)) {
    Write-Host (T "  [错误] 路径不存在: $Path" "  [ERROR] Path not found: $Path") -ForegroundColor Red
    exit 1
}
$item = Get-Item -LiteralPath $Path
$files = @()
if ($FileList) {
    # 从清单文件读取要处理的图纸（每行一个绝对路径）。
    # 用于查重后只清理「每组保留的那一个」，避免重复劳动。
    if (-not (Test-Path -LiteralPath $FileList)) {
        Write-Host (T "  [错误] 清单文件不存在: $FileList" "  [ERROR] File list not found: $FileList") -ForegroundColor Red
        exit 1
    }
    $lines = @(Get-Content -LiteralPath $FileList -Encoding UTF8 | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($p in $lines) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $fi = Get-Item -LiteralPath $p
        if ($fi.Extension -ieq '.dwg') { $files += $fi }
    }
    if ($files.Count -gt 0) {
        $srcRoot = Split-Path -Parent $files[0].FullName
    } else {
        $srcRoot = $item.FullName
    }
    Write-Host ((T '  清单文件     : {0} 行，命中 {1} 张' '  File list    : {0} lines, {1} resolved') -f $lines.Count, $files.Count) -ForegroundColor Gray
} elseif ($item.PSIsContainer) {
    $files = Get-ChildItem -LiteralPath $item.FullName -Filter *.dwg -File -Recurse:$Recurse -ErrorAction SilentlyContinue
    $srcRoot = $item.FullName
} else {
    if ($item.Extension.ToLower() -ne '.dwg') {
        Write-Host (T '  [错误] 请指定 .dwg 文件或文件夹。' '  [ERROR] Specify a .dwg file or a folder.') -ForegroundColor Red
        exit 1
    }
    $files = @($item)
    $srcRoot = $item.DirectoryName
}

if ($files.Count -eq 0) {
    Write-Host (T '  [提示] 没有找到 .dwg 文件。' '  [INFO] No .dwg files found.') -ForegroundColor Yellow
    exit 0
}

$scanned = $files.Count
if ($MinSizeMB -gt 0) {
    $minBytes = [long]($MinSizeMB * 1MB)
    $files = @($files | Where-Object { $_.Length -ge $minBytes })
    Write-Host ((T '  按大小筛选   : >= {0} MB，命中 {1} 张（原有 {2} 张）' '  Size filter  : >= {0} MB, matched {1} of {2}') -f $MinSizeMB, $files.Count, $scanned) -ForegroundColor Gray
}
if ($MaxFiles -gt 0 -and $files.Count -gt $MaxFiles) {
    $files = @($files | Sort-Object Length -Descending | Select-Object -First $MaxFiles)
    Write-Host ((T '  按大小截取   : 取最大的 {0} 张' '  Top N        : largest {0} files') -f $MaxFiles) -ForegroundColor Gray
}
if ($files.Count -eq 0) {
    Write-Host (T '  [提示] 筛选后没有符合条件的图纸。' '  [INFO] No files matched the filter.') -ForegroundColor Yellow
    exit 0
}

# 记录本次应处理的总数，供进度查看脚本换算百分比与剩余时间
$matchedTotal = $files.Count

if ($DryRun) {
    $scanCsv = Join-Path $env:TEMP ('dwgpurge_scan_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.csv')
    $files |
        Select-Object FullName, Length,
            @{n = 'SizeMB'; e = { [math]::Round($_.Length / 1MB, 2) } },
            LastWriteTime |
        Sort-Object Length -Descending |
        Export-Csv -Path $scanCsv -NoTypeInformation -Encoding UTF8
    Write-Host ''
    Write-Host (T '  [扫描模式] 未执行任何清理，未改动任何文件。' '  [SCAN] Dry run only. Nothing was purged, no file was modified.') -ForegroundColor Cyan
    Write-Host ((T '  命中图纸 : {0} 张，共 {1}' '  Matched      : {0} files, {1}') -f $files.Count, (Format-Size (($files | Measure-Object Length -Sum).Sum))) -ForegroundColor Cyan
    Write-Host (T "  清单文件 : $scanCsv" "  Scan CSV     : $scanCsv") -ForegroundColor Gray
    Write-Host ''
    exit 0
}

if (-not $OutDir) {
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    if ($InPlace) {
        # 原地模式只产生日志，放系统临时目录，不污染源目录
        $OutDir = Join-Path $env:TEMP ("dwgpurge_" + $stamp)
    } else {
        $OutDir = Join-Path $srcRoot ("_PurgeOut_" + $stamp)
    }
}
$purgedDir = Join-Path $OutDir 'purged'
$logDir    = Join-Path $OutDir 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
if (-not $InPlace) { New-Item -ItemType Directory -Force -Path $purgedDir | Out-Null }

# 总数落盘，供 Show_Progress 计算进度百分比和剩余时间
Set-Content -LiteralPath (Join-Path $OutDir 'total.txt') -Value $matchedTotal -Encoding ASCII

# ---------------------------------------------------------------- 防重入
# 两个进程同时处理同一张图会把 dwg 写坏。锁文件按 OutDir 区分，
# 里面存 PID；PID 已死则视为残留锁，直接接管。

$lockPath = Join-Path $OutDir '.lock'
if (Test-Path -LiteralPath $lockPath) {
    $oldPid = Get-Content -LiteralPath $lockPath -ErrorAction SilentlyContinue
    $oldNum = 0
    if ($oldPid -and [int]::TryParse(([string]$oldPid).Trim(), [ref]$oldNum)) {
        if (Get-Process -Id $oldNum -ErrorAction SilentlyContinue) {
            Write-Host ''
            Write-Host (T "  [中止] 这个输出目录正被另一个清理任务占用（PID $oldNum）。" "  [ABORT] This output dir is in use by another purge run (PID $oldNum).") -ForegroundColor Red
            Write-Host (T '         两个任务同时改同一批图纸会把文件写坏。' '         Two runs on the same files will corrupt them.') -ForegroundColor Red
            Write-Host (T '         等它结束，或换一个 -OutDir。' '         Wait for it to finish, or use a different -OutDir.') -ForegroundColor Gray
            Write-Host ''
            exit 2
        }
    }
}
Set-Content -LiteralPath $lockPath -Value $PID

# ---------------------------------------------------------------- 断点续跑
# 每张图处理完立刻把结果追加到 report.csv；再次启动同一 OutDir 时，
# 已经在 report.csv 里出现过的图会被跳过。两天以上的长任务靠这个续跑。

$csvPath = Join-Path $OutDir 'report.csv'
$csvCols = @('File', 'SizeBefore', 'SizeAfter', 'Saved', 'SavedPct', 'Status', 'ExitCode', 'Seconds', 'Log')
$resumed = 0

if ((Test-Path -LiteralPath $csvPath) -and -not $Fresh) {
    $done = @{}
    try {
        foreach ($r in (Import-Csv -LiteralPath $csvPath)) {
            if ($r.File) { $done[[string]$r.File] = [string]$r.Status }
        }
    } catch { }

    if ($done.Count -gt 0) {
        $beforeN = $files.Count
        $files = @($files | Where-Object {
            $st = if ($done.ContainsKey($_.FullName)) { $done[$_.FullName] } else { '' }
            $st -notin @('Success', 'Grew', 'Copied')
        })
        $resumed = $beforeN - $files.Count
    }
}

if ($Fresh -and (Test-Path -LiteralPath $csvPath)) {
    Remove-Item -LiteralPath $csvPath -Force -ErrorAction SilentlyContinue
}

# 必须在删除之后再判断，否则 -Fresh 时新文件会缺表头
$csvNeedsHeader = -not (Test-Path -LiteralPath $csvPath)

$csvEnc = New-Object System.Text.UTF8Encoding($csvNeedsHeader)
$csvWriter = New-Object System.IO.StreamWriter($csvPath, (-not $csvNeedsHeader), $csvEnc)
$csvWriter.AutoFlush = $true
if ($csvNeedsHeader) {
    $csvWriter.WriteLine((($csvCols | ForEach-Object { '"' + $_ + '"' }) -join ','))
}

function Add-CsvRow($row) {
    $cells = foreach ($c in $csvCols) {
        $v = $row.$c
        if ($null -eq $v) { '""' }
        else { '"' + ([string]$v).Replace('"', '""') + '"' }
    }
    $script:csvWriter.WriteLine(($cells -join ','))
}

if ($resumed -gt 0) {
    Write-Host ((T '  断点续跑     : 跳过已完成 {0} 张，本次处理 {1} 张' '  Resume       : {0} already done, {1} to process') -f $resumed, $files.Count) -ForegroundColor Yellow
}

if ($files.Count -eq 0) {
    $csvWriter.Close()
    Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
    Write-Host (T '  [提示] 这个输出目录里的图纸都已处理完毕。' '  [INFO] Everything in this output dir is already done.') -ForegroundColor Green
    Write-Host (T '         要重新全部处理，加 -Fresh 参数。' '         Pass -Fresh to reprocess everything.') -ForegroundColor Gray
    exit 0
}

# 原地模式下按目标目录加进程间互斥锁；任何共享目录被占用就整体中止。
$dirLocks = $null
if ($InPlace) {
    $lockDirs = @($files | ForEach-Object { $_.DirectoryName } | Sort-Object -Unique)
    $dirLocks = Get-DirLocks $lockDirs
    if ($null -eq $dirLocks) {
        $csvWriter.Close()
        Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
        Write-Host ''
        Write-Host (T '  [中止] 有另一个清理任务正在处理同一目录，已拒绝启动。' '  [ABORT] Another purge job is already working in the same directory.') -ForegroundColor Red
        Write-Host (T '         两个任务同时写同一张图会把文件写坏；请等待它结束。' '         Two concurrent runs can corrupt a drawing; wait for it to finish.') -ForegroundColor Red
        Write-Host ''
        exit 2
    }
}

Write-Host (T "  待处理图纸   : $($files.Count) 张" "  Files        : $($files.Count)") -ForegroundColor Gray
Write-Host (T "  输出目录     : $OutDir" "  Output dir   : $OutDir") -ForegroundColor Gray
Write-Host (T "  模式         : $(if ($InPlace) { '原地清理（临时备份，完成即删）' } else { '另存清理（原件不动）' })" "  Mode         : $(if ($InPlace) { 'In-place (temp backup, auto-delete)' } else { 'Copy mode (originals untouched)' })") -ForegroundColor Gray

# ---------------------------------------------------------------- 生成脚本

$scrPath = Join-Path $env:TEMP ('dwgpurge_' + [guid]::NewGuid().ToString('N') + '.scr')
$scrLines = @(
    'secureload'
    '0'
    'netload'
    ('"' + $dll + '"')
    'dwg-purge-console'
    'qsave'
    ''
)
Set-Content -Path $scrPath -Value $scrLines -Encoding Default

# ---------------------------------------------------------------- 逐张处理

Write-Head (T '开始处理' 'Processing')

$results = New-Object System.Collections.ArrayList
$i = 0
$totalBefore = [long]0
$totalAfter  = [long]0
$skippedBackup = 0
$leftoverBackups = 0

# 同步客户端（Resilio/OneDrive 等）在 qsave 替换文件的瞬间会让文件短暂不可访问。
# 直接 Get-Item 会抛 ObjectNotFound 并终止整个批量任务（实测在 2,131/5,108 处崩溃）。
# 统一走重试；仍失败时返回 -1，由调用方按"未变化"保守处理。
function Get-SizeSafe([string]$path, [int]$tries = 12) {
    for ($t = 0; $t -lt $tries; $t++) {
        try {
            if (Test-Path -LiteralPath $path) {
                return (Get-Item -LiteralPath $path -Force -ErrorAction Stop).Length
            }
        } catch { }
        Start-Sleep -Milliseconds 250
    }
    return -1
}

foreach ($f in $files) {
    $i++
    $relPath = ''
    if ($f.DirectoryName.Equals($srcRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        $relPath = ''
    } elseif ($f.DirectoryName.StartsWith($srcRoot.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $relPath = $f.DirectoryName.Substring($srcRoot.Length).TrimStart('\')
    } else {
        $relPath = ($f.DirectoryName -replace '[:\\/]+', '_').Trim('_')
    }
    $tag = "[$i/$($files.Count)]"

    # 目标位置与备份。绝不覆盖上次中断留下的 .purgebak，否则可能把唯一的好备份冲掉。
    $bak = $null
    if ($InPlace) {
        $targetDwg = $f.FullName
        $bak = $f.FullName + '.purgebak'
        if (Test-Path -LiteralPath $bak) {
            $skippedBackup++
            Write-Host ((T '  {0} [跳过] 发现上次残留备份，未改动: {1}（请先运行 Cleanup_AfterPurge.ps1）' '  {0} [SKIP] leftover backup exists, untouched: {1} (run Cleanup_AfterPurge.ps1 first)') -f $tag, $f.FullName) -ForegroundColor Yellow
            continue
        }
        $workDwg = $f.FullName
    } else {
        $dstDir = Join-Path $purgedDir $relPath
        $targetDwg = Join-Path $dstDir $f.Name
        $workDwg = $targetDwg
    }

    $prepFailed = $false
    $prepError = ''
    if ($InPlace) {
        $srcSize = Get-SizeSafe $f.FullName
        try {
            [System.IO.File]::Copy($f.FullName, $bak, $false)
            $bi = Get-Item -LiteralPath $bak -Force -ErrorAction Stop
            if ($srcSize -ge 0 -and $bi.Length -ne $srcSize) { throw 'backup size mismatch' }
            try { $bi.Attributes = 'Hidden' } catch { }
        } catch {
            $prepFailed = $true
            $prepError = $_.Exception.Message
            try { if (Test-Path -LiteralPath $bak) { [System.IO.File]::Delete($bak) } } catch { }
        }
    } else {
        try {
            New-Item -ItemType Directory -Force -Path $dstDir -ErrorAction Stop | Out-Null
            Copy-Item -LiteralPath $f.FullName -Destination $targetDwg -Force -ErrorAction Stop
        } catch {
            $prepFailed = $true
            $prepError = $_.Exception.Message
        }
    }

    $before = Get-SizeSafe $workDwg
    if ($before -lt 0) { $before = 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    # 记录 QSAVE 之前是否已有同名 .bak；只删除本次运行创建或改写的 .bak。
    $qBak = [System.IO.Path]::ChangeExtension($workDwg, '.bak')
    $qBakBefore = $null
    if (Test-Path -LiteralPath $qBak) {
        try {
            $qi = Get-Item -LiteralPath $qBak -Force -ErrorAction Stop
            $qBakBefore = @{ Length = [long]$qi.Length; LastWriteTimeUtc = $qi.LastWriteTimeUtc }
        } catch { }
    }

    $out = ''
    $err = ''
    $code = -1
    $timedOut = $false

    if (-not $prepFailed) {
        # Snapshot existing accoreconsole temp files, so we only delete ours afterwards
        $tmpBefore = @{}
        Get-ChildItem $env:TEMP -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^(UNDO|REDO).*\.ac\$' -or $_.Name -match '^accc\d+$' } |
            ForEach-Object { $tmpBefore[$_.Name] = 1 }

        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $accore.Exe
            $psi.Arguments = '/i "' + $workDwg + '" /s "' + $scrPath + '"'
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $psi.WorkingDirectory = $logDir
            # accoreconsole 重定向输出为 UTF-16LE，必须显式指定，否则关键词匹配全失效
            $psi.StandardOutputEncoding = [System.Text.Encoding]::Unicode
            $psi.StandardErrorEncoding = [System.Text.Encoding]::Unicode

            $proc = New-Object System.Diagnostics.Process
            $proc.StartInfo = $psi
            [void]$proc.Start()
            $taskOut = $proc.StandardOutput.ReadToEndAsync()
            $taskErr = $proc.StandardError.ReadToEndAsync()

            if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
                $timedOut = $true
                try { $proc.Kill() } catch { }
                Start-Sleep -Milliseconds 800
            }
            try { $out = $taskOut.Result } catch { }
            try { $err = $taskErr.Result } catch { }
            try { $code = $proc.ExitCode } catch { }
            $proc.Dispose()
        } catch {
            $prepFailed = $true
            $prepError = $_.Exception.Message
        }

        # Delete temp files created by this run (UNDO/REDO snapshots can be huge)
        Get-ChildItem $env:TEMP -File -ErrorAction SilentlyContinue |
            Where-Object {
                $n = $_.Name
                ($n -match '^(UNDO|REDO).*\.ac\$' -or $n -match '^accc\d+$') -and -not $tmpBefore.ContainsKey($n)
            } |
            ForEach-Object { try { [System.IO.File]::Delete($_.FullName) } catch { } }
    }
    $sw.Stop()

    $after = Get-SizeSafe $workDwg
    if ($after -lt 0) { $after = $before }

    if ($prepFailed) {
        $status = if ($InPlace) { 'BackupFailed' } else { 'CopyFailed' }
        $out = $prepError
        $after = $before
    } elseif ($timedOut) {
        $status = 'Timeout'
    } else {
        $status = Get-StatusFromOutput $out $code
        if ($status -eq 'Success' -and $after -gt $before) { $status = 'Grew' }
    }

    # 原地模式：只有确认成功或确认文件完全未变时才删除备份；其余情况先还原并校验。
    if ($InPlace -and $bak -and (Test-Path -LiteralPath $bak)) {
        $targetIntact = (Test-DwgIntact $workDwg) -and ($after -gt 1024)
        $confirmed = ($status -in @('Success', 'Grew')) -and $targetIntact
        $unchanged = $false
        if (-not $confirmed) { $unchanged = Test-SameFileContent $workDwg $bak }

        if ($confirmed -or $unchanged) {
            $deleted = $false
            for ($try = 0; $try -lt 3; $try++) {
                try { [System.IO.File]::Delete($bak); $deleted = $true; break }
                catch { Start-Sleep -Milliseconds 300 }
            }
            if (-not $deleted) { $leftoverBackups++ }
        } else {
            $restored = $false
            for ($try = 0; $try -lt 3; $try++) {
                try {
                    Copy-Item -LiteralPath $bak -Destination $workDwg -Force -ErrorAction Stop
                    if (Test-SameFileContent $workDwg $bak) { $restored = $true; break }
                } catch { Start-Sleep -Milliseconds 400 }
            }
            if ($restored) {
                $after = Get-SizeSafe $workDwg
                if ($after -lt 0) { $after = $before }
                if ($status -in @('Success', 'Grew')) { $status = 'Restored' }
                $deleted = $false
                for ($try = 0; $try -lt 3; $try++) {
                    try { [System.IO.File]::Delete($bak); $deleted = $true; break }
                    catch { Start-Sleep -Milliseconds 300 }
                }
                if (-not $deleted) { $leftoverBackups++ }
            } else {
                # 还原也失败或校验不一致：保留 .purgebak 供人工恢复
                $status = "$status-BakKept"
                $leftoverBackups++
            }
        }
        $bak = $null
    }

    # 只清理本次 QSAVE 创建或改写的 .bak；原有且未被改写的 .bak 保留。
    if ($qBak -and (Test-Path -LiteralPath $qBak)) {
        $qBakChanged = $false
        try {
            $qi = Get-Item -LiteralPath $qBak -Force -ErrorAction Stop
            if (-not $qBakBefore) { $qBakChanged = $true }
            elseif ($qi.Length -ne $qBakBefore.Length -or $qi.LastWriteTimeUtc -ne $qBakBefore.LastWriteTimeUtc) { $qBakChanged = $true }
        } catch { }
        if ($qBakChanged) {
            try { [System.IO.File]::Delete($qBak) } catch { }
        }
    }

    # 写日志
    $logName = ($relPath + '_' + $f.BaseName).TrimStart('_') + '.log'
    $logPath = Join-Path $logDir ($logName -replace '[\\/]', '__')
    $header = @(
        '============================================================'
        "File        : $($f.FullName)"
        "Processed   : $workDwg"
        "Size before : $before"
        "Size after  : $after"
        "Delta       : $($after - $before)"
        "Status      : $status"
        "ExitCode    : $code"
        "Seconds     : $([math]::Round($sw.Elapsed.TotalSeconds,1))"
        "AutoCAD     : $($accore.Year)  /  $($accore.Exe)"
        "Module      : $dll"
        "Time        : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
        '============================================================'
        ''
    )
    $body = ($header -join "`r`n") + "----- STDOUT -----`r`n" + $out + "`r`n----- STDERR -----`r`n" + $err
    [System.IO.File]::WriteAllText($logPath, $body, (New-Object System.Text.UTF8Encoding($false)))

    $saved = $before - $after
    $pct = 0
    if ($before -gt 0) { $pct = [math]::Round($saved * 100.0 / $before, 1) }
    $totalBefore += $before
    $totalAfter  += $after

    $color = 'Gray'
    switch -Wildcard ($status) {
        'Success'        { $color = 'Green' }
        'Grew'           { $color = 'Yellow' }
        'Restored'       { $color = 'Yellow' }
        'InvalidFile'    { $color = 'Red' }
        'Timeout'        { $color = 'Red' }
        'PluginNotLoaded'{ $color = 'Red' }
        'OpenFailed'     { $color = 'Red' }
        'BackupFailed'   { $color = 'Red' }
        'CopyFailed'     { $color = 'Red' }
        '*BakKept'       { $color = 'Red' }
        'Error*'         { $color = 'Red' }
        default          { $color = 'Yellow' }
    }
    $arrow = if ($saved -ge 0) { '-' } else { '+' }
    Write-Host ("  $tag {0,-38} {1,10} -> {2,10}  {3}{4,7}%  {5,6}s  {6}" -f `
        $f.Name, (Format-Size $before), (Format-Size $after), $arrow, [math]::Abs($pct), `
        [math]::Round($sw.Elapsed.TotalSeconds, 1), $status) -ForegroundColor $color

    $row = [pscustomobject]@{
        File       = $f.FullName
        SizeBefore = $before
        SizeAfter  = $after
        Saved      = $saved
        SavedPct   = $pct
        Status     = $status
        ExitCode   = $code
        Seconds    = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        Log        = $logPath
    }
    [void]$results.Add($row)
    Add-CsvRow $row   # 立刻落盘，长任务中断也不丢进度
}

$csvWriter.Flush()
$csvWriter.Close()
$csvWriter = $null

Remove-Item -LiteralPath $scrPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------- Summary

Write-Head (T '汇总' 'Summary')

$ok      = @($results | Where-Object { $_.Status -eq 'Success' })
$grew    = @($results | Where-Object { $_.Status -eq 'Grew' })
$bad     = @($results | Where-Object { $_.Status -notin @('Success', 'Grew') })
$totalSaved = $totalBefore - $totalAfter
$totalPct = 0
if ($totalBefore -gt 0) { $totalPct = [math]::Round($totalSaved * 100.0 / $totalBefore, 1) }

Write-Host ((T '  成功        : {0}' '  Succeeded    : {0}') -f $ok.Count) -ForegroundColor Green
if ($grew.Count -gt 0) {
    Write-Host ((T '  变大(无内容可清): {0}' '  Grew (nothing to purge) : {0}') -f $grew.Count) -ForegroundColor Yellow
}
if ($bad.Count -gt 0) {
    Write-Host ((T '  失败/异常   : {0}' '  Failed       : {0}') -f $bad.Count) -ForegroundColor Red
}
if ($skippedBackup -gt 0) {
    Write-Host ((T '  残留备份跳过: {0}（未改动，先运行 Cleanup_AfterPurge.ps1）' '  Skipped (backup exists): {0} (run Cleanup_AfterPurge.ps1 first)') -f $skippedBackup) -ForegroundColor Yellow
}
Write-Host ''
Write-Host ((T '  总大小      : {0}  ->  {1}' '  Total size   : {0}  ->  {1}') -f (Format-Size $totalBefore), (Format-Size $totalAfter)) -ForegroundColor Cyan
Write-Host ((T '  共减少      : {0}  ({1}%)' '  Reduced by   : {0}  ({1}%)') -f (Format-Size $totalSaved), $totalPct) -ForegroundColor Cyan

Write-Host ''
Write-Host (T "  明细报告    : $csvPath" "  Report       : $csvPath") -ForegroundColor Gray
Write-Host (T "  逐图日志    : $logDir" "  Logs         : $logDir") -ForegroundColor Gray
if ($resumed -gt 0) {
    Write-Host ((T '  本报告仅含本次新增的 {0} 条，历史记录仍在同一文件里' '  This run added {0} rows; earlier rows are still in the same file') -f $results.Count) -ForegroundColor Gray
}
if (-not $InPlace) {
    Write-Host (T "  清理后图纸  : $purgedDir" "  Purged files : $purgedDir") -ForegroundColor Gray
} else {
    if ($leftoverBackups -gt 0 -or $skippedBackup -gt 0) {
        Write-Host ((T '  临时备份    : 仍有 {0} 个 .purgebak 残留，请先处理' '  Temp backups : {0} .purgebak still present - handle them first') -f ($leftoverBackups + $skippedBackup)) -ForegroundColor Yellow
    } else {
        Write-Host (T '  临时备份    : 已全部删除，无残留' '  Temp backups : all removed, no leftovers') -ForegroundColor Gray
    }
}

if ($bad.Count -gt 0) {
    Write-Host ''
    Write-Host (T '  ---- 需要关注的图纸 ----' '  ---- Needs attention ----') -ForegroundColor Red
    foreach ($b in $bad) {
        Write-Host ("  [{0}] {1}" -f $b.Status, $b.File) -ForegroundColor Red
        Write-Host ((T '        日志: {0}' '        Log: {0}') -f $b.Log) -ForegroundColor DarkGray
    }
}

Write-Host ''
Release-DirLocks $dirLocks
exit 0
