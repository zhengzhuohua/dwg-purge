<#
.SYNOPSIS
    Show live progress of a RecoverPurgeRunner run (Error(53) rescue pipeline).

.DESCRIPTION
    Reads the state folder written by RecoverPurgeRunner.ps1 (list.txt, ledger.csv,
    done.csv, failed.csv, runner.log, cur.txt) and renders a one-screen dashboard:
    done / failed / pending, size saved, average seconds, current drawing, failures.

    Read-only. It never touches the drawings or the running job.

.PARAMETER StateDir
    State folder passed to RecoverPurgeRunner.ps1. Default %TEMP%\dwgpurge_recover\state.

.PARAMETER Watch
    Refresh every -Interval seconds until Ctrl+C.

.PARAMETER Interval
    Refresh interval in seconds when -Watch is used. Default 15.

.EXAMPLE
    Show_RecoverProgress.ps1 -StateDir "$env:TEMP\dwgpurge_recover\state"

.EXAMPLE
    Show_RecoverProgress.ps1 -StateDir "$env:TEMP\dwgpurge_recover\state" -Watch
#>
[CmdletBinding()]
param(
    [string]$StateDir = (Join-Path $env:TEMP 'dwgpurge_recover\state'),
    [string]$ListFile = '',
    [switch]$Watch,
    [int]$Interval = 15
)

$ErrorActionPreference = 'Stop'

function Format-Size([long]$b) {
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    if ($b -ge 1KB) { return ('{0:N1} KB' -f ($b / 1KB)) }
    return "$b B"
}

function Show-Once {
    if (-not $ListFile) { $ListFile = Join-Path $StateDir 'list.txt' }
    $ledger = Join-Path $StateDir 'ledger.csv'
    $failedFile = Join-Path $StateDir 'failed.csv'
    $runnerLog = Join-Path $StateDir 'runner.log'
    $curFile = Join-Path $StateDir 'cur.txt'

    if (-not (Test-Path -LiteralPath $StateDir)) {
        Write-Host ("  状态目录不存在: " + $StateDir) -ForegroundColor Yellow
        return
    }

    $total = 0
    if (Test-Path -LiteralPath $ListFile) {
        $total = @([System.IO.File]::ReadAllLines($ListFile, [System.Text.Encoding]::UTF8) | Where-Object { $_.Trim() -ne '' }).Count
    }

    $rows = @()
    if (Test-Path -LiteralPath $ledger) {
        foreach ($l in [System.IO.File]::ReadAllLines($ledger, [System.Text.Encoding]::UTF8)) {
            if (-not $l -or $l.StartsWith('idx,')) { continue }
            $p = $l -split ',', 6
            if ($p.Count -lt 6) { continue }
            $rows += [pscustomobject]@{ Idx = [int]$p[0]; Status = $p[1]; Before = [long]$p[2]; After = [long]$p[3]; Sec = [double]$p[4]; Path = $p[5] }
        }
    }
    $doneIdx = @{}
    foreach ($r in $rows) { $doneIdx[$r.Idx] = $true }
    if (Test-Path -LiteralPath (Join-Path $StateDir 'done.csv')) {
        foreach ($l in [System.IO.File]::ReadAllLines((Join-Path $StateDir 'done.csv'), [System.Text.Encoding]::UTF8)) {
            if ($l -match '^(\d+)\|(\d+)$') { $doneIdx[[int]$Matches[1]] = $true }
        }
    }

    $failed = @()
    $failedIdx = @{}
    if (Test-Path -LiteralPath $failedFile) {
        foreach ($l in [System.IO.File]::ReadAllLines($failedFile, [System.Text.Encoding]::UTF8)) {
            if ($l -match '^(\d+)\|(.+)$') {
                $failed += [pscustomobject]@{ Idx = [int]$Matches[1]; Why = $Matches[2].Trim() }
                $failedIdx[[int]$Matches[1]] = $true
            }
        }
    }

    $doneCount = $doneIdx.Count
    $failedLive = @($failedIdx.Keys | Where-Object { -not $doneIdx.ContainsKey($_) }).Count
    $pending = if ($total -gt 0) { $total - $doneCount - $failedLive } else { 0 }
    if ($pending -lt 0) { $pending = 0 }
    $stPurged = @($rows | Where-Object { $_.Status -eq 'PURGED' }).Count
    $stGrew = @($rows | Where-Object { $_.Status -eq 'GREW' }).Count
    $stOther = @($rows | Where-Object { $_.Status -notin @('PURGED', 'GREW') }).Count
    $sumBefore = [long]0; $sumAfter = [long]0
    foreach ($r in $rows) { $sumBefore += $r.Before; $sumAfter += $r.After }
    # ledger.csv stores the elapsed time of the whole chunk on every row of that chunk;
    # consecutive rows with the same value belong to one chunk, so sum each run once.
    $chunkSecSum = 0.0; $prevSec = -1.0
    foreach ($r in $rows) {
        if ($r.Sec -ne $prevSec) { $chunkSecSum += $r.Sec; $prevSec = $r.Sec }
    }
    $avgSec = if ($rows.Count -gt 0) { $chunkSecSum / $rows.Count } else { 0 }
    $saved = $sumBefore - $sumAfter
    $pct = if ($sumBefore -gt 0) { 100.0 * $saved / $sumBefore } else { 0 }

    Write-Host
    Write-Host ('  RecoverPurge 进度  [{0}]  {1}' -f $StateDir, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) -ForegroundColor Cyan
    Write-Host ('  清单总数 : {0}    已完成: {1}（PURGED {2} / GREW {3} / 其他 {4}）    失败: {5}    待处理: {6}' -f $total, $doneCount, $stPurged, $stGrew, $stOther, $failed.Count, $pending)
    Write-Host ('  体积     : {0} -> {1}    净减 {2} ({3:N1}%)' -f (Format-Size $sumBefore), (Format-Size $sumAfter), (Format-Size $saved), $pct)
    Write-Host ('  平均耗时 : {0:N0} s/张（按批次耗时均摊）' -f $avgSec)
    if ($total -eq 0) { Write-Host ('  [提示] 未找到清单文件 ' + $ListFile + '，总数/待处理无法统计（可用 -ListFile 指定）') -ForegroundColor Yellow }

    if (Test-Path -LiteralPath $curFile) {
        $cur = ''
        try { $cur = ([System.IO.File]::ReadAllText($curFile)).Trim() } catch { }
        if ($cur) {
            $ci = ($cur -split '\|', 2)[0]
            $cp = ($cur -split '\|', 2)[1]
            $leaf = ''
            try { $leaf = [System.IO.Path]::GetFileName($cp) } catch { $leaf = $cp }
            Write-Host ('  当前     : idx {0}  {1}' -f $ci, $leaf)
        }
    }
    if (Test-Path -LiteralPath $runnerLog) {
        $tail = @([System.IO.File]::ReadAllLines($runnerLog, [System.Text.Encoding]::UTF8) | Where-Object { $_.Trim() -ne '' })
        if ($tail.Count -gt 0) {
            Write-Host ('  最近日志 : ' + $tail[$tail.Count - 1])
            if ($tail.Count -gt 1) { Write-Host ('             ' + $tail[$tail.Count - 2]) }
        }
    }
    $acad = @(Get-Process -Name acad -ErrorAction SilentlyContinue)
    if ($acad.Count -gt 0) {
        $a = $acad[0]
        $title = $a.MainWindowTitle
        Write-Host ('  AutoCAD  : pid={0} cpu={1:N0}s mem={2}MB 窗口=[{3}]' -f $a.Id, $a.TotalProcessorTime.TotalSeconds, [int]($a.WorkingSet64 / 1MB), $title)
    } else {
        Write-Host '  AutoCAD  : 未运行（任务已结束或等待启动）'
    }

    if ($rows.Count -gt 0) {
        Write-Host '  最近完成 :'
        foreach ($r in @($rows | Select-Object -Last 3)) {
            $leaf = ''
            try { $leaf = [System.IO.Path]::GetFileName($r.Path) } catch { $leaf = $r.Path }
            Write-Host ('    idx {0} {1} {2} -> {3}  {4}' -f $r.Idx, $r.Status, $r.Before, $r.After, $leaf)
        }
    }
    if ($failed.Count -gt 0) {
        Write-Host ('  失败清单（原文件未改，可用 RecoverPurgePrepare.ps1 -RetryFailed 重试）:') -ForegroundColor Yellow
        foreach ($f in ($failed | Select-Object -First 15)) { Write-Host ('    idx {0}  {1}' -f $f.Idx, $f.Why) -ForegroundColor Yellow }
        if ($failed.Count -gt 15) { Write-Host ('    ... 共 {0} 条，见 failed.csv' -f $failed.Count) -ForegroundColor Yellow }
    }
    Write-Host
}

if ($Watch) {
    while ($true) {
        Clear-Host
        try { Show-Once } catch { Write-Host ("  读取失败: " + $_.Exception.Message) -ForegroundColor Red }
        Start-Sleep -Seconds $Interval
    }
} else {
    Show-Once
}

