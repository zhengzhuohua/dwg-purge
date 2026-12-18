<#
.SYNOPSIS
    Find byte-identical DWG files under a folder, so a batch purge can be run
    once per unique file and the result copied to the rest.

.DESCRIPTION
    Three-stage filter so that most of the data is never read in full:

      1. Group by exact file size. A size that occurs once cannot be a
         duplicate, so it is dropped without reading a single byte.
      2. For the remaining candidates, hash the first and last 128 KB
         plus the size. Cheap, and already separates almost everything.
      3. For what survives stage 2, compute a full SHA-256.

    Only stage-3 matches are reported as duplicates. The criterion is
    byte-identical, which is the only level at which "purge one, copy the
    result to the others" is guaranteed to be sound.

    Read-only. Never modifies a drawing.

.PARAMETER Path
    Folder to scan.

.PARAMETER MinSizeMB
    Ignore files smaller than this. Default 0 (consider everything).

.PARAMETER OutDir
    Where to write duplicates.csv and the JSON summary.
    Default %TEMP%\dwgpurge_dedup

.PARAMETER AsObject
    Return the summary object instead of JSON text.

.EXAMPLE
    DedupeScan.ps1 -Path "E:\07_Workshop\Proj\Workshop" -OutDir "D:\dedup"
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Path,

    [double]$MinSizeMB = 0,

    [string]$OutDir = (Join-Path $env:TEMP 'dwgpurge_dedup'),

    [switch]$AsObject
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Path)) {
    Write-Error "Path not found: $Path"
    exit 1
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$MB = [double]1048576
$sw = [System.Diagnostics.Stopwatch]::StartNew()

# 进度文件：供 Show_Progress.ps1 在另一个窗口观察长扫描
$progressPath = Join-Path $OutDir 'progress.txt'
function Write-Prog([string]$stage, [int]$done, [int]$total, [string]$note) {
    try {
        $pct = 0
        if ($total -gt 0) { $pct = [math]::Round($done * 100.0 / $total, 1) }
        $line = @($stage, $done, $total, $pct, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $note) -join ([char]9)
        [System.IO.File]::WriteAllText($progressPath, $line, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

Write-Host ''
Write-Host ('=' * 62) -ForegroundColor DarkCyan
Write-Host '  DWG 查重扫描' -ForegroundColor Cyan
Write-Host ('=' * 62) -ForegroundColor DarkCyan

# ---------------------------------------------------------------- 1. 枚举
Write-Host ''
Write-Host '  [1/3] 枚举文件 ...' -ForegroundColor Gray
Write-Prog '1/3 枚举文件' 0 0 'starting'

$item = Get-Item -LiteralPath $Path
$files = if ($item.PSIsContainer) {
    @(Get-ChildItem -LiteralPath $item.FullName -Filter '*.dwg' -File -Recurse -ErrorAction SilentlyContinue)
} else {
    @($item)
}

$minBytes = [long]($MinSizeMB * $MB)
if ($minBytes -gt 0) { $files = @($files | Where-Object { $_.Length -ge $minBytes }) }

$totalBytes = [long]0
foreach ($f in $files) { $totalBytes += $f.Length }
Write-Host ("        文件 {0:N0} 个，共 {1:N1} GB" -f $files.Count, ($totalBytes / 1GB)) -ForegroundColor Gray

# ---------------------------------------------------------------- 2. 按大小分组
$bySize = @{}
foreach ($f in $files) {
    $k = $f.Length
    if (-not $bySize.ContainsKey($k)) { $bySize[$k] = New-Object System.Collections.ArrayList }
    [void]$bySize[$k].Add($f)
}

$candidates = New-Object System.Collections.ArrayList
foreach ($k in $bySize.Keys) {
    if ($bySize[$k].Count -ge 2) {
        foreach ($f in $bySize[$k]) { [void]$candidates.Add($f) }
    }
}

$candBytes = [long]0
foreach ($f in $candidates) { $candBytes += $f.Length }
Write-Host ("        大小重复的候选 {0:N0} 个，共 {1:N1} GB（唯一大小的 {2:N0} 个直接排除）" -f `
    $candidates.Count, ($candBytes / 1GB), ($files.Count - $candidates.Count)) -ForegroundColor Gray

# ---------------------------------------------------------------- 3. 头尾快速哈希
Write-Host ''
Write-Host '  [2/3] 头尾快速哈希（首尾各 128 KB）...' -ForegroundColor Gray
Write-Prog '2/3 头尾哈希' 0 $candidates.Count 'starting'

$CHUNK = 131072
$skipped = New-Object System.Collections.ArrayList

function Get-QuickHash([string]$path, [long]$size) {
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $buf = New-Object byte[] $CHUNK
            $n = $fs.Read($buf, 0, [Math]::Min($CHUNK, $size))
            $sha.TransformBlock($buf, 0, $n, $null, 0) | Out-Null
            if ($size -gt $CHUNK) {
                $fs.Seek([Math]::Max($CHUNK, $size - $CHUNK), [System.IO.SeekOrigin]::Begin) | Out-Null
                $n2 = $fs.Read($buf, 0, $CHUNK)
                if ($n2 -gt 0) { $sha.TransformBlock($buf, 0, $n2, $null, 0) | Out-Null }
            }
            $sha.TransformFinalBlock((New-Object byte[] 0), 0, 0) | Out-Null
            return ($size.ToString() + ':' + [System.BitConverter]::ToString($sha.Hash).Replace('-', ''))
        } finally { $sha.Dispose() }
    } finally { $fs.Close() }
}

$byQuick = @{}
$i = 0
foreach ($f in $candidates) {
    $i++
    if ($i % 500 -eq 0) {
        Write-Host ("        {0:N0}/{1:N0} ..." -f $i, $candidates.Count) -ForegroundColor DarkGray
        Write-Prog '2/3 头尾哈希' $i $candidates.Count ("candidates {0:N0} / {1:N1} GB" -f $candidates.Count, ($candBytes / 1GB))
    }
    try {
        $h = Get-QuickHash $f.FullName $f.Length
        if (-not $byQuick.ContainsKey($h)) { $byQuick[$h] = New-Object System.Collections.ArrayList }
        [void]$byQuick[$h].Add($f)
    } catch {
        [void]$skipped.Add([pscustomobject]@{ File = $f.FullName; Reason = $_.Exception.Message })
    }
}

$quickDup = New-Object System.Collections.ArrayList
foreach ($k in $byQuick.Keys) {
    if ($byQuick[$k].Count -ge 2) {
        foreach ($f in $byQuick[$k]) { [void]$quickDup.Add($f) }
    }
}
Write-Host ("        快速哈希后仍有重复可能的 {0:N0} 个" -f $quickDup.Count) -ForegroundColor Gray

# ---------------------------------------------------------------- 4. 全文哈希
Write-Host ''
Write-Host '  [3/3] 全文 SHA-256 ...' -ForegroundColor Gray
Write-Prog '3/3 全文哈希' 0 $quickDup.Count 'starting'

function Get-FullHash([string]$path) {
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { return [System.BitConverter]::ToString($sha.ComputeHash($fs)).Replace('-', '') }
        finally { $sha.Dispose() }
    } finally { $fs.Close() }
}

$byFull = @{}
$i = 0
foreach ($f in $quickDup) {
    $i++
    if ($i % 100 -eq 0) {
        Write-Host ("        {0:N0}/{1:N0} ..." -f $i, $quickDup.Count) -ForegroundColor DarkGray
        Write-Prog '3/3 全文哈希' $i $quickDup.Count ("survivors {0:N0}" -f $quickDup.Count)
    }
    try {
        $h = Get-FullHash $f.FullName
        if (-not $byFull.ContainsKey($h)) { $byFull[$h] = New-Object System.Collections.ArrayList }
        [void]$byFull[$h].Add($f)
    } catch {
        [void]$skipped.Add([pscustomobject]@{ File = $f.FullName; Reason = $_.Exception.Message })
    }
}

# ---------------------------------------------------------------- 汇总
$groups = @()
foreach ($k in $byFull.Keys) {
    $g = $byFull[$k]
    if ($g.Count -lt 2) { continue }
    $sorted = @($g | Sort-Object FullName)
    $groups += [pscustomobject]@{
        Hash  = $k
        Bytes = $sorted[0].Length
        Count = $sorted.Count
        Files = $sorted
    }
}
$groups = @($groups | Sort-Object { $_.Bytes * ($_.Count - 1) } -Descending)

$dupFileCount = 0
$redundantBytes = [long]0
foreach ($g in $groups) {
    $dupFileCount += ($g.Count - 1)
    $redundantBytes += $g.Bytes * ($g.Count - 1)
}

# CSV：每组一行代表 + 每个成员一行
$csvPath = Join-Path $OutDir 'duplicates.csv'
$rows = @()
$gid = 0
foreach ($g in $groups) {
    $gid++
    $first = $true
    foreach ($f in $g.Files) {
        $rows += [pscustomobject]@{
            GroupId  = $gid
            Hash     = $g.Hash
            Bytes    = $g.Bytes
            IsKeeper = $first
            File     = $f.FullName
        }
        $first = $false
    }
}
$rows | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8

$sw.Stop()

$summary = [pscustomobject]@{
    root            = $item.FullName
    scannedFiles    = $files.Count
    scannedBytes    = $totalBytes
    scannedGB       = [math]::Round($totalBytes / 1GB, 2)
    sizeCandidates  = $candidates.Count
    quickCandidates = $quickDup.Count
    duplicateGroups = $groups.Count
    duplicateFiles  = $dupFileCount
    redundantBytes  = $redundantBytes
    redundantGB     = [math]::Round($redundantBytes / 1GB, 2)
    savedPurges     = $dupFileCount
    skipped         = @($skipped)
    csv             = $csvPath
    elapsedSec      = [math]::Round($sw.Elapsed.TotalSeconds, 1)
}

Write-Host ''
Write-Host ('=' * 62) -ForegroundColor DarkCyan
Write-Host '  结果' -ForegroundColor Cyan
Write-Host ('=' * 62) -ForegroundColor DarkCyan
Write-Host ''
Write-Host ("  扫描        : {0:N0} 个文件，{1:N2} GB" -f $summary.scannedFiles, $summary.scannedGB) -ForegroundColor Gray
Write-Host ("  重复组      : {0:N0} 组" -f $summary.duplicateGroups) -ForegroundColor Green
Write-Host ("  多余副本    : {0:N0} 个文件，{1:N2} GB" -f $summary.duplicateFiles, $summary.redundantGB) -ForegroundColor Green
Write-Host ("  可省清理    : {0:N0} 次（每次约 21 秒，约 {1:N1} 小时）" -f $summary.savedPurges, ($summary.savedPurges * 21 / 3600)) -ForegroundColor Cyan
if ($skipped.Count -gt 0) {
    Write-Host ("  跳过        : {0} 个（被占用或无权限）" -f $skipped.Count) -ForegroundColor Yellow
}
Write-Host ("  清单        : {0}" -f $csvPath) -ForegroundColor Gray
Write-Host ("  耗时        : {0:N1} 秒" -f $summary.elapsedSec) -ForegroundColor DarkGray
Write-Host ''
Write-Prog '完成' 1 1 ("{0} groups / {1} redundant" -f $summary.duplicateGroups, $summary.duplicateFiles)

if ($AsObject) { return $summary }
$summary | ConvertTo-Json -Depth 4
