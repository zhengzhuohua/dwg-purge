<#
.SYNOPSIS
    Report the size profile of the DWG files under a folder, so a size
    threshold can be chosen with real numbers instead of a guess.

.DESCRIPTION
    Walks a folder, counts .dwg files, and returns JSON with:
      - buckets      : fixed size ranges (count + bytes)
      - thresholds   : cumulative counts for -MinSizeMB 0/1/5/10/20/50/100
      - topDirs      : per immediate-subfolder breakdown
      - elapsedSec

    Read-only. Does not modify, move or open any drawing.

.PARAMETER Path
    Folder to scan.

.PARAMETER TopDirs
    How many immediate subfolders to break down. Default 15. Use 0 to skip.

.PARAMETER AsObject
    Return the object instead of JSON text.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scan_scope.ps1 -Path "E:\07_Workshop\Proj\Workshop"
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Path,

    [int]$TopDirs = 15,

    [switch]$AsObject
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Path)) {
    Write-Error "Path not found: $Path"
    exit 1
}

$item = Get-Item -LiteralPath $Path
$sw = [System.Diagnostics.Stopwatch]::StartNew()

$root = $item.FullName
$files = if ($item.PSIsContainer) {
    @(Get-ChildItem -LiteralPath $root -Filter '*.dwg' -File -Recurse -ErrorAction SilentlyContinue)
} else {
    @($item)
}

$MB = [double]1048576

$total = [long]0
foreach ($f in $files) { $total += $f.Length }

# ---- 固定区间 ----
$ranges = @(
    @{ label = '100 MB+'; min = 100.0; max = [double]::MaxValue },
    @{ label = '20-100 MB'; min = 20.0; max = 100.0 },
    @{ label = '10-20 MB'; min = 10.0; max = 20.0 },
    @{ label = '5-10 MB'; min = 5.0; max = 10.0 },
    @{ label = '1-5 MB'; min = 1.0; max = 5.0 },
    @{ label = '<1 MB'; min = 0.0; max = 1.0 }
)

$buckets = @()
foreach ($r in $ranges) {
    $lo = [long]($r.min * $MB)
    $hi = if ($r.max -eq [double]::MaxValue) { [long]::MaxValue } else { [long]($r.max * $MB) }
    $n = 0; $s = [long]0
    foreach ($f in $files) {
        if ($f.Length -ge $lo -and $f.Length -lt $hi) { $n++; $s += $f.Length }
    }
    $buckets += [pscustomobject]@{
        range = $r.label
        files = $n
        bytes = $s
        mb    = [math]::Round($s / $MB, 1)
    }
}

# ---- 累计阈值（对应 -MinSizeMB）----
$thresholds = @()
foreach ($t in @(0, 1, 5, 10, 20, 50, 100)) {
    $lo = [long]($t * $MB)
    $n = 0; $s = [long]0
    foreach ($f in $files) {
        if ($f.Length -ge $lo) { $n++; $s += $f.Length }
    }
    $thresholds += [pscustomobject]@{
        minMB = $t
        files = $n
        bytes = $s
        mb    = [math]::Round($s / $MB, 1)
        pctOfFiles = $(if ($files.Count -gt 0) { [math]::Round($n * 100.0 / $files.Count, 1) } else { 0 })
        pctOfBytes = $(if ($total -gt 0) { [math]::Round($s * 100.0 / $total, 1) } else { 0 })
    }
}

# ---- 子目录分布 ----
$dirRows = @()
if ($TopDirs -gt 0 -and $item.PSIsContainer) {
    $subs = Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue
    foreach ($d in $subs) {
        $sub = @(Get-ChildItem -LiteralPath $d.FullName -Filter '*.dwg' -File -Recurse -ErrorAction SilentlyContinue)
        if ($sub.Count -eq 0) { continue }
        $s = [long]0; $ge20 = 0; $ge5 = 0
        foreach ($f in $sub) {
            $s += $f.Length
            if ($f.Length -ge 20 * $MB) { $ge20++ }
            if ($f.Length -ge 5 * $MB) { $ge5++ }
        }
        $dirRows += [pscustomobject]@{
            name = $d.Name
            files = $sub.Count
            mb = [math]::Round($s / $MB, 1)
            ge20 = $ge20
            ge5 = $ge5
        }
    }
    $dirRows = @($dirRows | Sort-Object files -Descending | Select-Object -First $TopDirs)
}

$sw.Stop()

$result = [pscustomobject]@{
    root       = $root
    scanned    = $files.Count
    totalBytes = $total
    totalMB    = [math]::Round($total / $MB, 1)
    buckets    = $buckets
    thresholds = $thresholds
    topDirs    = $dirRows
    elapsedSec = [math]::Round($sw.Elapsed.TotalSeconds, 1)
}

if ($AsObject) { return $result }
$result | ConvertTo-Json -Depth 5
