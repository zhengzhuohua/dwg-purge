<#
.SYNOPSIS
    Prepare a RecoverPurge batch for drawings accoreconsole cannot open (Error(53) etc.).

.DESCRIPTION
    Collects the target drawings (from a DwgPurgeBatch report.csv filtered by Status,
    or from a plain list file), validates that each one has an ASCII-only 8.3 short path
    (required because AutoCAD .scr scripts cannot carry non-ASCII paths), sorts them,
    writes <StateDir>\list.txt and copies a blank acadiso.dwt template to
    <StateDir>\starter.dwg for RecoverPurgeRunner.ps1.

    With -RetryFailed it does not build a list; it removes entries from
    <StateDir>\failed.csv so the next runner run picks those drawings up again.

.PARAMETER ReportCsv
    report.csv written by DwgPurgeBatch.ps1. Rows whose Status equals -Status are selected.

.PARAMETER ListFile
    Plain text file, one absolute drawing path per line.

.PARAMETER Status
    Status value to select from report.csv. Default 'Error(53)'.

.PARAMETER StateDir
    State folder shared by RecoverPurgeRunner.ps1 / RecoverPurgeWatchdog.ps1 /
    Show_RecoverProgress.ps1. Default %TEMP%\dwgpurge_recover\state.

.PARAMETER Template
    Blank .dwt copied to <StateDir>\starter.dwg. Default: Tangent (天正建筑) template when installed,
    otherwise acadiso.dwt of the installed AutoCAD.

.PARAMETER TemplateMode
    Auto (default): prefer the Tangent template when Tangent is installed; Default: installed AutoCAD;
    Tangent: require Tangent.

.PARAMETER SortBy
    Size (default: small drawings first) or Name.

.PARAMETER RetryFailed
    Clear failed.csv entries (all, or only those in -RetryIdx) and exit.

.PARAMETER RetryIdx
    Indexes (1-based, as shown in failed.csv / ledger.csv) to clear with -RetryFailed.

.EXAMPLE
    RecoverPurgePrepare.ps1 -ReportCsv "$env:TEMP\dwgpurge_xxx\report.csv"

.EXAMPLE
    RecoverPurgePrepare.ps1 -ListFile "D:\todo.txt" -StateDir "$env:TEMP\dwgpurge_recover\state"

.EXAMPLE
    RecoverPurgePrepare.ps1 -StateDir "$env:TEMP\dwgpurge_recover\state" -RetryFailed -RetryIdx 58,67
#>
[CmdletBinding()]
param(
    [string]$ReportCsv = '',
    [string]$ListFile = '',
    [string]$Status = 'Error(53)',
    [string]$StateDir = (Join-Path $env:TEMP 'dwgpurge_recover\state'),
    [string]$Template = '',
    [ValidateSet('Auto', 'Default', 'Tangent')][string]$TemplateMode = 'Auto',
    [ValidateSet('Size', 'Name')][string]$SortBy = 'Size',
    [switch]$RetryFailed,
    [int[]]$RetryIdx = @()
)

$ErrorActionPreference = 'Stop'
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Format-Size([long]$b) {
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N1} KB' -f ($b / 1KB)) }
    return "$b B"
}

# Tangent (天正建筑) is preferred when installed: its template is older-format (AC1021) so both the
# 2018/Tangent engine and the default AutoCAD can open the starter drawing.
$tangentPick = $null
if ($TemplateMode -ne 'Default') {
    $lib = Join-Path $PSScriptRoot 'TangentDetect.ps1'
    if (Test-Path -LiteralPath $lib) {
        . $lib
        if (Get-Command Resolve-TangentEngine -ErrorAction SilentlyContinue) { $tangentPick = Resolve-TangentEngine }
    }
    if ($TemplateMode -eq 'Tangent' -and -not $tangentPick) { throw '未找到 Tangent（天正建筑）及其匹配的 AutoCAD；请用 -Template 指定模板或改 -TemplateMode Default。' }
}

function Resolve-Template([string]$explicit) {
    if ($explicit) {
        if (Test-Path -LiteralPath $explicit) { return $explicit }
        throw ("模板不存在: " + $explicit)
    }
    if ($tangentPick -and $tangentPick.Template -and (Test-Path -LiteralPath $tangentPick.Template)) {
        return $tangentPick.Template
    }
    $c = @()
    foreach ($rel in @(Get-ChildItem 'HKCU:\Software\Autodesk\AutoCAD' -ErrorAction SilentlyContinue | Sort-Object PSChildName -Descending)) {
        foreach ($prod in @(Get-ChildItem $rel.PSPath -ErrorAction SilentlyContinue)) {
            try {
                $loc = (Get-ItemProperty -LiteralPath $prod.PSPath -ErrorAction Stop).LocalRootFolder
                if ($loc) {
                    $t = Join-Path $loc 'Template\acadiso.dwt'
                    if (Test-Path -LiteralPath $t) { $c += $t }
                }
            } catch { }
        }
    }
    if ($c.Count -eq 0) {
        foreach ($d in @(Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Autodesk') -Directory -Filter 'AutoCAD 20*' -ErrorAction SilentlyContinue)) {
            foreach ($r in @(Get-ChildItem $d.FullName -Directory -ErrorAction SilentlyContinue)) {
                $t = Join-Path $r.FullName 'enu\Template\acadiso.dwt'
                if (Test-Path -LiteralPath $t) { $c += $t }
            }
        }
    }
    if ($c.Count -eq 0) { throw '找不到 acadiso.dwt，请用 -Template 指定空白模板文件。' }
    return (@($c | Sort-Object -Descending))[0]
}

# ---- 8.3 short path helper (same logic as RecoverPurgeRunner.ps1) ----
$cs = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class RpShortPrep {
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
  public static extern uint GetShortPathName(string lpszLongPath, StringBuilder lpszShortPath, uint cchBuffer);
  public static string Get(string p) {
    var sb = new StringBuilder(1024);
    uint n = GetShortPathName(p, sb, (uint)sb.Capacity);
    if (n == 0) return "";
    return sb.ToString();
  }
}
'@
if (-not ('RpShortPrep' -as [type])) { Add-Type -TypeDefinition $cs }

if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
$failedFile = Join-Path $StateDir 'failed.csv'
$listOut = Join-Path $StateDir 'list.txt'

# ---------------------------------------------------------------- -RetryFailed
if ($RetryFailed) {
    if (-not (Test-Path -LiteralPath $failedFile)) {
        Write-Host '  failed.csv 不存在，没有需要清除的失败记录。'
        exit 0
    }
    $lines = @([System.IO.File]::ReadAllLines($failedFile, $utf8) | Where-Object { $_.Trim() -ne '' })
    $keep = @()
    $removed = @()
    foreach ($l in $lines) {
        $i = 0
        if ($l -match '^(\d+)\|') { $i = [int]$Matches[1] }
        if ($RetryIdx.Count -eq 0 -or ($RetryIdx -contains $i)) { $removed += $l } else { $keep += $l }
    }
    if ($keep.Count -eq 0) {
        if (Test-Path -LiteralPath $failedFile) { [System.IO.File]::Delete($failedFile) }
    } else {
        [System.IO.File]::WriteAllLines($failedFile, $keep, $utf8)
    }
    Write-Host ("  已从 failed.csv 清除 {0} 条，下次运行 RecoverPurgeRunner.ps1 会重试这些图:" -f $removed.Count)
    foreach ($r in $removed) { Write-Host ("    " + $r) }
    exit 0
}

# ---------------------------------------------------------------- collect paths
if (-not $ReportCsv -and -not $ListFile) {
    throw '请指定 -ReportCsv（DwgPurgeBatch 的 report.csv）或 -ListFile（每行一个 dwg 路径），或使用 -RetryFailed。'
}
$raw = @()
if ($ReportCsv) {
    if (-not (Test-Path -LiteralPath $ReportCsv)) { throw ("report.csv 不存在: " + $ReportCsv) }
    $rows = @(Import-Csv -LiteralPath $ReportCsv -Encoding UTF8)
    $raw += @($rows | Where-Object { $_.Status -eq $Status -and $_.File } | ForEach-Object { [string]$_.File })
    Write-Host ("  report.csv: 共 {0} 行，Status={1} 的 {2} 张" -f $rows.Count, $Status, $raw.Count)
}
if ($ListFile) {
    if (-not (Test-Path -LiteralPath $ListFile)) { throw ("清单不存在: " + $ListFile) }
    $raw += @([System.IO.File]::ReadAllLines($ListFile, $utf8) | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
}
if ($raw.Count -eq 0) { throw ("没有找到 Status={0} 的图纸。" -f $Status) }

# dedupe (case-insensitive) and validate
$seen = @{}
$items = @()
$skipped = @()
foreach ($p in $raw) {
    $full = $p
    try { $full = [System.IO.Path]::GetFullPath($p) } catch { }
    $key = $full.ToLowerInvariant()
    if ($seen.ContainsKey($key)) { continue }
    $seen[$key] = $true
    if (-not (Test-Path -LiteralPath $full)) { $skipped += ("Missing|" + $full); continue }
    $sp = [RpShortPrep]::Get($full)
    if (-not $sp -or ($sp -notmatch '^[\x20-\x7E]+$')) { $skipped += ("NoAsciiShortPath|" + $full); continue }
    $fi = Get-Item -LiteralPath $full
    $items += [pscustomobject]@{ Path = $full; Size = [long]$fi.Length; ShortLen = $sp.Length }
}

if ($SortBy -eq 'Size') {
    $items = @($items | Sort-Object Size, Path)
} else {
    $items = @($items | Sort-Object Path)
}

# ---------------------------------------------------------------- starter drawing
$starter = Join-Path $StateDir 'starter.dwg'
if (-not (Test-Path -LiteralPath $starter)) {
    $tpl = Resolve-Template $Template
    Copy-Item -LiteralPath $tpl -Destination $starter -Force
    Write-Host ("  starter.dwg 已从模板复制: " + $tpl)
    if ($tangentPick -and $tpl -eq $tangentPick.Template) {
        Write-Host ("  引擎偏好: 检测到 Tangent " + $tangentPick.Profile + "（" + $tangentPick.AcadExe + "），Runner 默认优先使用它（-AcadMode Default 可强制改用默认 AutoCAD）")
    }
} else {
    Write-Host ("  starter.dwg 已存在，沿用: " + $starter)
    if ($tangentPick) {
        Write-Host ("  引擎偏好: 检测到 Tangent " + $tangentPick.Profile + "，Runner 默认优先使用它（-AcadMode Default 可强制改用默认 AutoCAD）")
    }
}

# ---------------------------------------------------------------- write list
[System.IO.File]::WriteAllLines($listOut, @($items | ForEach-Object { $_.Path }), $utf8)
$skipFile = Join-Path $StateDir 'prepare_skipped.txt'
if ($skipped.Count -gt 0) {
    [System.IO.File]::WriteAllLines($skipFile, $skipped, $utf8)
} elseif (Test-Path -LiteralPath $skipFile) {
    [System.IO.File]::Delete($skipFile)
}

# ---------------------------------------------------------------- summary
$totalBytes = [long]0
$b = [ordered]@{ '0-10MB' = 0; '10-20MB' = 0; '20-30MB' = 0; '30-40MB' = 0; '40-50MB' = 0; '50MB+' = 0 }
$maxShort = 0
foreach ($it in $items) {
    $totalBytes += $it.Size
    if ($it.ShortLen -gt $maxShort) { $maxShort = $it.ShortLen }
    $mb = $it.Size / 1MB
    if ($mb -lt 10) { $b['0-10MB']++ }
    elseif ($mb -lt 20) { $b['10-20MB']++ }
    elseif ($mb -lt 30) { $b['20-30MB']++ }
    elseif ($mb -lt 40) { $b['30-40MB']++ }
    elseif ($mb -lt 50) { $b['40-50MB']++ }
    else { $b['50MB+']++ }
}
$estH = $items.Count * 2.5 / 60.0

Write-Host
Write-Host ('  清单写入   : ' + $listOut)
Write-Host ('  待处理     : {0} 张 / {1}' -f $items.Count, (Format-Size $totalBytes))
Write-Host ('  体积分布   : ' + (($b.Keys | ForEach-Object { "$_ $($b[$_])" }) -join ' | '))
Write-Host ('  短路径最长 : {0} 字符' -f $maxShort)
Write-Host ('  跳过       : {0} 张{1}' -f $skipped.Count, $(if ($skipped.Count -gt 0) { "  -> $skipFile" } else { '' }))
Write-Host ('  预计耗时   : 约 {0:N1} 小时（按 2.5 分钟/张；大图审计可能更久）' -f $estH)
Write-Host
Write-Host '  下一步: 先小批验证'
Write-Host ('    RecoverPurgeRunner.ps1 -ListFile "{0}" -StateDir "{1}" -ChunkSize 10 -ChunkMaxMB 60 -Limit 10 -StallSec 300' -f $listOut, $StateDir)
Write-Host '          体积自适应: 小图<=5MB 每批最多10张; 5-20MB 每批3-5张; >20MB 每批1-2张 (ChunkMaxMB=60)'
Write-Host '  正式运行: 同时开一个窗口跑 RecoverPurgeWatchdog.ps1（见 SKILL.md）'

