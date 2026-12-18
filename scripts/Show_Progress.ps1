<#
.SYNOPSIS
    Show live progress of a DwgPurgeBatch run by reading its report.csv.

.DESCRIPTION
    The batch job writes one row per finished drawing, so progress is simply
    the row count. This script renders it as a one-screen dashboard:
    done/total, size before -> after, status split, average seconds per file,
    remaining time, and the last few drawings processed.

    Read-only. It never touches the drawings or the job.

.PARAMETER OutDir
    The -OutDir used by the running job. Default: %TEMP%\dwgpurge_all_5mb

.PARAMETER Watch
    Refresh every -Interval seconds until Ctrl+C.

.PARAMETER Interval
    Refresh interval in seconds when -Watch is used. Default 10.

.EXAMPLE
    Show_Progress.ps1
    Show_Progress.ps1 -OutDir "$env:TEMP\dwgpurge_xxx" -Watch
#>

[CmdletBinding()]
param(
    [string]$OutDir = (Join-Path $env:TEMP 'dwgpurge_all_5mb'),
    [switch]$Watch,
    [int]$Interval = 10
)

$ErrorActionPreference = 'Stop'

function Format-Size([long]$b) {
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N1} KB' -f ($b / 1KB)) }
    return "$b B"
}

function Format-Span([double]$hours) {
    if ($hours -le 0) { return '-' }
    if ($hours -ge 48) { return ('{0:N1} 天' -f ($hours / 24)) }
    if ($hours -ge 1) { return ('{0:N1} 小时' -f $hours) }
    return ('{0:N0} 分钟' -f ($hours * 60))
}

function Show-ScanOnce {
    # 查重扫描没有 report.csv，只有 progress.txt（阶段 / 已完成 / 总数）
    $progFile = Join-Path $OutDir 'progress.txt'
    $line = Get-Content -LiteralPath $progFile -Encoding UTF8 -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $line) {
        Write-Host '  没有可读的进度文件。' -ForegroundColor Yellow
        Write-Host ''
        return
    }
    $p = ([string]$line) -split "`t"
    $stage = if ($p.Count -gt 0) { $p[0] } else { '?' }
    $done = 0; $total = 0; $pct = 0.0
    if ($p.Count -gt 1) { [void][int]::TryParse($p[1], [ref]$done) }
    if ($p.Count -gt 2) { [void][int]::TryParse($p[2], [ref]$total) }
    if ($p.Count -gt 3) { [void][double]::TryParse($p[3], [ref]$pct) }
    $stamp = if ($p.Count -gt 4) { $p[4] } else { '' }
    $note = if ($p.Count -gt 5) { $p[5] } else { '' }

    $barW = 40
    $fill = if ($total -gt 0) { [int][math]::Round($barW * $done / $total) } else { 0 }
    $bar = ('#' * $fill) + ('.' * ($barW - $fill))

    Write-Host ''
    Write-Host '  查重扫描（三段式）' -ForegroundColor White
    Write-Host ''
    Write-Host ("  阶段   : {0}" -f $stage) -ForegroundColor Cyan
    if ($total -gt 0) {
        Write-Host ("  [$bar]  {0:N1}%" -f $pct) -ForegroundColor Green
        Write-Host ("  {0:N0} / {1:N0}" -f $done, $total) -ForegroundColor Gray
    } else {
        Write-Host '  正在枚举文件 ...' -ForegroundColor Gray
    }
    if ($note) { Write-Host ("  备注   : {0}" -f $note) -ForegroundColor DarkGray }
    if ($stamp) { Write-Host ("  更新于 : {0}" -f $stamp) -ForegroundColor DarkGray }
    Write-Host ''
    Write-Host '  提示：阶段 2 是最慢的一段（要打开近十万个文件读头尾）。' -ForegroundColor DarkGray
    Write-Host '        看到数字在涨就是正常在跑。' -ForegroundColor DarkGray
    Write-Host ''
}

function Show-Once {
    $csv = Join-Path $OutDir 'report.csv'
    $totalFile = Join-Path $OutDir 'total.txt'

    Write-Host ''
    Write-Host ('=' * 62) -ForegroundColor DarkCyan
    Write-Host ("  Drawing Purge 进度    $OutDir") -ForegroundColor Cyan
    Write-Host ('=' * 62) -ForegroundColor DarkCyan

    if (-not (Test-Path -LiteralPath $csv)) {
        if (Test-Path -LiteralPath (Join-Path $OutDir 'progress.txt')) {
            Show-ScanOnce
            return
        }
        Write-Host '  report.csv 还不存在 —— 任务可能刚启动，还在扫描文件。' -ForegroundColor Yellow
        Write-Host ''
        return
    }

    try {
        $rawRows = @(Import-Csv -LiteralPath $csv -ErrorAction Stop)
    } catch {
        Write-Host '  report.csv 正在写入，稍后刷新即可。' -ForegroundColor Yellow
        Write-Host ''
        return
    }
    # 同一张图只保留最后一条记录，避免多次续跑或合并报告时重复计数。
    $latest = @{}
    foreach ($r in $rawRows) {
        if ($r.File) { $latest[[string]$r.File] = $r }
    }
    $rows = @($latest.Values)
    $total = 0
    if (Test-Path -LiteralPath $totalFile) {
        $t = Get-Content -LiteralPath $totalFile -ErrorAction SilentlyContinue
        if ($t) { [void][int]::TryParse(([string]$t).Trim(), [ref]$total) }
    }
    if ($total -lt $rows.Count) { $total = $rows.Count }

    $b = [long]0; $a = [long]0; $sec = [double]0
    foreach ($r in $rows) {
        $b += [long]$r.SizeBefore
        $a += [long]$r.SizeAfter
        $sec += [double]$r.Seconds
    }

    $done = $rows.Count
    $pct = if ($total -gt 0) { [math]::Min(100.0, [math]::Round($done * 100.0 / $total, 1)) } else { 0 }
    $barW = 40
    $fill = if ($total -gt 0) { [int][math]::Min($barW, [math]::Round($barW * $done / $total)) } else { 0 }
    $bar = ('#' * $fill) + ('.' * ($barW - $fill))

    $avg = if ($done -gt 0) { $sec / $done } else { 0 }
    $left = [math]::Max(0, $total - $done)
    $etaH = if ($avg -gt 0) { $left * $avg / 3600 } else { 0 }

    Write-Host ''
    Write-Host ("  [$bar]  {0:N1}%" -f $pct) -ForegroundColor Green
    Write-Host ("  {0} / {1} 张    剩余 {2} 张" -f $done, $total, $left) -ForegroundColor Gray
    Write-Host ''
    Write-Host ("  体积   : {0} -> {1}" -f (Format-Size $b), (Format-Size $a)) -ForegroundColor Cyan
    if ($b -gt 0) {
        $savePct = [math]::Round(($b - $a) * 100.0 / $b, 1)
        Write-Host ("  净减少 : {0}  ({1}%)" -f (Format-Size ($b - $a)), $savePct) -ForegroundColor Cyan
    }
    Write-Host ("  平均   : {0:N1} 秒/张" -f $avg) -ForegroundColor Gray
    Write-Host ("  预计还需: {0}" -f (Format-Span $etaH)) -ForegroundColor Yellow

    Write-Host ''
    $groups = $rows | Group-Object Status | Sort-Object Count -Descending
    foreach ($g in $groups) {
        $c = switch -Wildcard ($g.Name) {
            'Success' { 'Green' }
            'Grew'    { 'Yellow' }
            default   { 'Red' }
        }
        Write-Host ("    {0,-16} {1,6}" -f $g.Name, $g.Count) -ForegroundColor $c
    }

    # 当前正在处理的那张（有 accoreconsole 在跑时）
    $live = @()
    try {
        $live = @(Get-CimInstance Win32_Process -Filter "Name='accoreconsole.exe'" -ErrorAction Stop)
    } catch { }
    Write-Host ''
    if ($live.Count -gt 0) {
        foreach ($p in $live) {
            $f = ($p.CommandLine -replace '.*?/i "([^"]+)".*', '$1')
            $started = $p.CreationDate
            $elapsed = if ($started) { [math]::Round(((Get-Date) - $started).TotalSeconds) } else { 0 }
            Write-Host ("  正在处理: {0}" -f (Split-Path -Leaf $f)) -ForegroundColor White
            Write-Host ("            已用 {0} 秒" -f $elapsed) -ForegroundColor DarkGray
        }
    } else {
        Write-Host '  当前没有 accoreconsole 进程在跑' -ForegroundColor DarkGray
    }

    Write-Host ''
    Write-Host '  最近完成：' -ForegroundColor Gray
    $rows | Select-Object -Last 5 | ForEach-Object {
        Write-Host ("    {0,-42} {1,9} -> {2,9}  {3}" -f `
            $_.File.Split('\')[-1], (Format-Size ([long]$_.SizeBefore)), (Format-Size ([long]$_.SizeAfter)), $_.Status)
    }
    Write-Host ''
}

if ($Watch) {
    while ($true) {
        Clear-Host
        Show-Once
        Write-Host ("  每 {0} 秒刷新，Ctrl+C 退出" -f $Interval) -ForegroundColor DarkGray
        Start-Sleep -Seconds $Interval
    }
} else {
    Show-Once
}
