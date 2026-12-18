<#
.SYNOPSIS
    原生 DWG 批量清理引擎（不依赖第三方插件）。

.DESCRIPTION
    只使用 AutoCAD 自带的 accoreconsole.exe，执行：
      -PURGE Regapps * N
      -PURGE All * N
      -PURGE O              （Orphaned data，清理未引用的 DGN 线型数据）
      QSAVE

    多张图纸默认在同一个 accoreconsole 进程里连续处理（-BatchSize），
    减少重复启动开销；某张图纸崩溃或超时后，自动改为逐张独立进程重试，
    既能保持速度，又能定位问题图纸。原地模式仍逐张校验并在失败时从
    .purgebak 还原。

.PARAMETER Path
    要清理的文件夹，或单个 .dwg 文件

.PARAMETER OutDir
    输出目录，只用来放日志和 report.csv（KB 级别）。
    -InPlace 模式下默认 %TEMP%\dwgpurge_native_<时间戳>；
    另存模式默认在源目录旁边建 _PurgeOut_<时间戳>。

.PARAMETER InPlace
    直接清理原文件。批次内每张图先在同目录生成 <文件名>.purgebak
    临时备份，校验通过后立即彻底删除，不在其他位置留副本。

.PARAMETER Recurse
    递归处理子文件夹

.PARAMETER TimeoutSec
    单张图纸超时秒数，默认 300。超大图纸建议给到 900。

.PARAMETER MinSizeMB
    只处理大于等于该大小（MB）的图纸，跳过收益很小的碎图。

.PARAMETER MaxFiles
    只处理最大的 N 张（按大小降序），用于先跑一批试水。

.PARAMETER FileList
    只处理清单文件里的图纸（每行一个绝对路径）。

.PARAMETER Fresh
    清空同一 OutDir 里的旧进度，从头重跑。

.PARAMETER DryRun
    只输出待处理清单，不改动任何文件。

.PARAMETER BatchSize
    单个 accoreconsole 进程连续处理的图纸数，默认 10；设为 1 则逐张独立进程。

.PARAMETER BatchMaxMB
    单个批次累计原始体积上限（MB），默认 256；0 表示不限。
    用于限制原地模式下同时存在的 .purgebak 总量。

.PARAMETER SkipOrphanedData
    跳过 -PURGE Orphaned data 步骤（用于旧版 AutoCAD 或排查问题）。

.EXAMPLE
    .\DwgPurgeNativeBatch.ps1 -Path "D:\图纸" -Recurse

.EXAMPLE
    .\DwgPurgeNativeBatch.ps1 -Path "D:\图纸" -Recurse -MinSizeMB 20 -InPlace -OutDir "$env:TEMP\dwgpurge_main"

.EXAMPLE
    .\DwgPurgeNativeBatch.ps1 -Path "D:\图纸\某张.dwg" -InPlace -BatchSize 1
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

    [ValidateRange(1, 200)]
    [int]$BatchSize = 10,

    [double]$BatchMaxMB = 256,

    [switch]$SkipOrphanedData
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- 语言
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
        if (-not $r -or -not (Test-Path -LiteralPath $r)) { continue }
        Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'AutoCAD 20*' } |
            ForEach-Object {
                $exe = Join-Path $_.FullName 'accoreconsole.exe'
                if (Test-Path -LiteralPath $exe) {
                    $year = 0
                    if ($_.Name -match '(\d{4})') { $year = [int]$Matches[1] }
                    $found += [pscustomobject]@{ Exe = $exe; Year = $year; Dir = $_.FullName }
                }
            }
    }
    if ($found.Count -eq 0) { return $null }
    return ($found | Sort-Object Year -Descending | Select-Object -First 1)
}

function Format-Size([long]$bytes) {
    if ($bytes -ge 1GB) { return ('{0:N2} GB' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N2} MB' -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ('{0:N1} KB' -f ($bytes / 1KB)) }
    return "$bytes B"
}

function Test-DwgIntact([string]$path) {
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

function Get-TempSnapshot {
    $h = @{}
    Get-ChildItem -LiteralPath $env:TEMP -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^(UNDO|REDO).*\.ac\$$' -or $_.Name -match '^accc\d+$' } |
        ForEach-Object { $h[$_.Name] = 1 }
    return $h
}

function Remove-NewTemp($before) {
    Get-ChildItem -LiteralPath $env:TEMP -File -ErrorAction SilentlyContinue |
        Where-Object {
            $n = $_.Name
            ($n -match '^(UNDO|REDO).*\.ac\$$' -or $n -match '^accc\d+$') -and -not $before.ContainsKey($n)
        } |
        ForEach-Object { try { [System.IO.File]::Delete($_.FullName) } catch { } }
}

function Get-StatusFromOutput([string]$out, [int]$code) {
    if ($code -eq 434) { return 'InvalidFile' }
    if ($out -match 'Drawing file is not valid') { return 'InvalidFile' }
    if ($out -match 'was not found|Cannot open|Unable to open|Unable to load|not a valid drawing') { return 'OpenFailed' }
    if ($out -match 'ErrorStatus=(\d+)') { return ('Error(' + $Matches[1] + ')') }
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

function Get-RelPath($fileInfo, [string]$root) {
    if ($fileInfo.DirectoryName.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        return ''
    }
    if ($fileInfo.DirectoryName.StartsWith($root.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        return $fileInfo.DirectoryName.Substring($root.Length).TrimStart('\')
    }
    return ($fileInfo.DirectoryName -replace '[:\\/]+', '_').Trim('_')
}

function Get-MarkerLine([string]$kind, [int]$slot) {
    return ('(princ (strcat "\n@@DWG" "PURGE_NATIVE_' + $kind + ':" "' + $slot + '" "@@\n"))')
}

function Get-PurgeBlock([int]$slot) {
    $b = New-Object System.Collections.ArrayList
    [void]$b.Add((Get-MarkerLine 'BEGIN' $slot))
    foreach ($ln in @('_.-PURGE', 'Regapps', '*', 'N', '_.-PURGE', 'All', '*', 'N')) { [void]$b.Add($ln) }
    if ($script:UseOrphaned) {
        [void]$b.Add('_.-PURGE')
        [void]$b.Add('O')
    }
    [void]$b.Add('_.QSAVE')
    [void]$b.Add((Get-MarkerLine 'DONE' $slot))
    return $b.ToArray()
}

function Build-NativeScript($jobList, [string]$scrPath) {
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('(setvar "FILEDIA" 0)')
    $list = @($jobList)
    for ($idx = 0; $idx -lt $list.Count; $idx++) {
        if ($idx -gt 0) {
            [void]$lines.Add('_.OPEN')
            [void]$lines.Add('"' + $list[$idx].WorkDwg + '"')
        }
        foreach ($ln in (Get-PurgeBlock ($idx + 1))) { [void]$lines.Add($ln) }
    }
    [void]$lines.Add('')
    Set-Content -LiteralPath $scrPath -Value $lines.ToArray() -Encoding Unicode
}

function Invoke-AccoreScript($jobs, [string]$scrPath, [int]$timeoutSec) {
    $list = @($jobs)
    $n = $list.Count
    $lines = New-Object System.Collections.Generic.List[string]
    $segments = @{}
    for ($k = 1; $k -le $n; $k++) { $segments[$k] = New-Object System.Collections.Generic.List[string] }
    $done = @{}
    $beginTimes = @{}
    $runSeconds = @{}
    $active = 1
    $startTime = 0.0
    $beginTimes[1] = 0.0
    $timedOut = $false
    $timedOutIndex = 0
    $killed = $false
    $allDoneAt = $null
    $exitCode = -1
    $err = ''
    $tmpBefore = Get-TempSnapshot
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = $null

    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:AccoreExe
        $psi.Arguments = '/i "' + $list[0].WorkDwg + '" /s "' + $scrPath + '"'
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.WorkingDirectory = $script:LogDir
        $psi.StandardOutputEncoding = [System.Text.Encoding]::Unicode
        $psi.StandardErrorEncoding = [System.Text.Encoding]::Unicode

        $proc = [System.Diagnostics.Process]::Start($psi)
        $stdOutTask = $proc.StandardOutput.ReadLineAsync()
        $stdErrTask = $proc.StandardError.ReadToEndAsync()
        $beginRx = '^\s*@@DWGPURGE_NATIVE_BEGIN:(\d+)@@\s*$'
        $doneRx = '^\s*@@DWGPURGE_NATIVE_DONE:(\d+)@@\s*$'

        while ($true) {
            $gotLine = $false
            $line = $null
            if ($null -ne $stdOutTask) {
                try {
                    if ($stdOutTask.Wait(100)) {
                        $gotLine = $true
                        try { $line = $stdOutTask.Result } catch { $line = $null }
                    }
                } catch {
                    $gotLine = $true
                    $line = $null
                }
            } else {
                Start-Sleep -Milliseconds 100
            }

            if ($gotLine) {
                if ($null -eq $line) {
                    $stdOutTask = $null
                } else {
                    [void]$lines.Add($line)
                    if ($active -ge 1 -and $active -le $n -and $segments.ContainsKey($active)) {
                        [void]$segments[$active].Add($line)
                    }
                    if ($line -match $beginRx) {
                        $k = [int]$Matches[1]
                        if ($k -ge 1 -and $k -le $n -and -not $done.ContainsKey($k)) {
                            if (-not $beginTimes.ContainsKey($k)) { $beginTimes[$k] = $sw.Elapsed.TotalSeconds }
                            if ($k -lt $active -or $k -gt $active) {
                                $active = $k
                                $startTime = [double]$beginTimes[$k]
                            }
                        }
                    } elseif ($line -match $doneRx) {
                        $k = [int]$Matches[1]
                        if ($k -ge 1 -and $k -le $n -and -not $done.ContainsKey($k)) {
                            $now = $sw.Elapsed.TotalSeconds
                            $done[$k] = $true
                            if (-not $beginTimes.ContainsKey($k)) { $beginTimes[$k] = $startTime }
                            $runSeconds[$k] = [math]::Max(0.0, $now - [double]$beginTimes[$k])
                            if ($k -lt $n) {
                                $active = $k + 1
                                $startTime = $now
                                $beginTimes[$active] = $now
                            } else {
                                $active = $n + 1
                                if ($null -eq $allDoneAt) { $allDoneAt = $now }
                            }
                        }
                    }
                    try { $stdOutTask = $proc.StandardOutput.ReadLineAsync() } catch { $stdOutTask = $null }
                }
            }

            $exited = $false
            try { $exited = $proc.HasExited } catch { $exited = $true }
            if ($exited -and $null -eq $stdOutTask) { break }

            $now = $sw.Elapsed.TotalSeconds
            if (-not $exited -and -not $killed) {
                if ($active -ge 1 -and $active -le $n -and -not $done.ContainsKey($active) -and ($now - [double]$beginTimes[$active]) -gt $timeoutSec) {
                    $timedOut = $true
                    $timedOutIndex = $active
                    $killed = $true
                    try { $proc.Kill() } catch { }
                } elseif ($null -ne $allDoneAt -and ($now - [double]$allDoneAt) -gt 30) {
                    $killed = $true
                    try { $proc.Kill() } catch { }
                }
            }
        }

        try { [void]$proc.WaitForExit(15000) } catch { }
        try { $exitCode = $proc.ExitCode } catch { }
        if ($stdErrTask -and $stdErrTask.Wait(2000)) {
            try { $err = $stdErrTask.Result } catch { }
        }
    } catch {
        $err = $_.Exception.Message
    } finally {
        if ($proc) {
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
            try { $proc.Dispose() } catch { }
        }
        Remove-NewTemp $tmpBefore
        $sw.Stop()
    }

    $segOut = @{}
    for ($k = 1; $k -le $n; $k++) { $segOut[$k] = ($segments[$k] -join "`r`n") }
    return [pscustomobject]@{
        Done          = $done
        TimedOut      = $timedOut
        TimedOutIndex = $timedOutIndex
        ExitCode      = $exitCode
        Output        = ($lines -join "`r`n")
        Segments      = $segOut
        Error         = $err
        RunSeconds    = $runSeconds
        Elapsed       = $sw.Elapsed.TotalSeconds
    }
}

function New-PurgeJob($fileInfo, [int]$index, [string]$relPath) {
    $targetDwg = ''
    $dstDir = ''
    $workDwg = ''
    $bak = ''
    if ($script:InPlaceMode) {
        $workDwg = $fileInfo.FullName
        $targetDwg = $fileInfo.FullName
        $bak = $fileInfo.FullName + '.purgebak'
    } else {
        $dstDir = Join-Path $script:PurgedDir $relPath
        $targetDwg = Join-Path $dstDir $fileInfo.Name
        $workDwg = $targetDwg
    }
    $logName = ($relPath + '_' + $fileInfo.BaseName).TrimStart('_') + '.log'
    $logPath = Join-Path $script:LogDir ($logName -replace '[\\/]', '__')
    return [pscustomobject]@{
        FileInfo      = $fileInfo
        File          = $fileInfo.FullName
        Name          = $fileInfo.Name
        BaseName      = $fileInfo.BaseName
        Index         = $index
        RelPath       = $relPath
        TargetDwg     = $targetDwg
        DstDir        = $dstDir
        WorkDwg       = $workDwg
        Bak           = $bak
        Before        = [long]0
        Qbak          = ''
        QbakBefore    = $null
        PrepFailed    = $false
        PreInvalid    = $false
        PrepError     = ''
        LogPath       = $logPath
        Slot          = 0
        Seconds       = 0.0
        Status        = ''
    }
}

function Initialize-JobTarget($job) {
    if (-not (Test-DwgIntact $job.File)) {
        $job.PrepFailed = $true
        $job.PreInvalid = $true
        $job.PrepError = 'DWG file header is not AC10xx'
        $len = Get-SizeSafe $job.File
        if ($len -lt 0) { $len = [long]$job.FileInfo.Length }
        $job.Before = $len
        return
    }
    if ($script:InPlaceMode) {
        $srcSize = Get-SizeSafe $job.File
        try {
            [System.IO.File]::Copy($job.File, $job.Bak, $false)
            $bi = Get-Item -LiteralPath $job.Bak -Force -ErrorAction Stop
            if ($srcSize -ge 0 -and $bi.Length -ne $srcSize) { throw 'backup size mismatch' }
            try { $bi.Attributes = 'Hidden' } catch { }
        } catch {
            $job.PrepFailed = $true
            $job.PrepError = $_.Exception.Message
            try { if (Test-Path -LiteralPath $job.Bak) { [System.IO.File]::Delete($job.Bak) } } catch { }
        }
    } else {
        try {
            New-Item -ItemType Directory -Force -Path $job.DstDir -ErrorAction Stop | Out-Null
            Copy-Item -LiteralPath $job.File -Destination $job.TargetDwg -Force -ErrorAction Stop
        } catch {
            $job.PrepFailed = $true
            $job.PrepError = $_.Exception.Message
        }
    }

    $before = Get-SizeSafe $job.WorkDwg
    if ($before -lt 0) { $before = 0 }
    $job.Before = $before

    $qBak = [System.IO.Path]::ChangeExtension($job.WorkDwg, '.bak')
    $job.Qbak = $qBak
    if (Test-Path -LiteralPath $qBak) {
        try {
            $qi = Get-Item -LiteralPath $qBak -Force -ErrorAction Stop
            $job.QbakBefore = @{ Length = [long]$qi.Length; LastWriteTimeUtc = $qi.LastWriteTimeUtc }
        } catch { }
    }
}

function Add-CsvRow($row) {
    $cells = foreach ($c in $script:CsvCols) {
        $v = $row.$c
        if ($null -eq $v) { '""' }
        else { '"' + ([string]$v).Replace('"', '""') + '"' }
    }
    $script:CsvWriter.WriteLine(($cells -join ','))
}

function Complete-Job($job, [string]$status, [int]$exitCode, [string]$out, [string]$err, [bool]$timedOut, [double]$seconds) {
    $workDwg = $job.WorkDwg
    $before = [long]$job.Before

    $after = Get-SizeSafe $workDwg
    if ($after -lt 0) { $after = $before }

    if ($job.PrepFailed) {
        if ($job.PreInvalid) { $status = 'InvalidFile' }
        else { $status = if ($script:InPlaceMode) { 'BackupFailed' } else { 'CopyFailed' } }
        $out = $job.PrepError
        $after = $before
    } elseif ($status -eq 'Success' -and $after -gt $before) {
        $status = 'Grew'
    }

    if ($script:InPlaceMode -and $job.Bak -and (Test-Path -LiteralPath $job.Bak)) {
        $targetIntact = (Test-DwgIntact $workDwg) -and ($after -gt 1024)
        $confirmed = ($status -in @('Success', 'Grew')) -and $targetIntact
        $unchanged = $false
        if (-not $confirmed) { $unchanged = Test-SameFileContent $workDwg $job.Bak }

        if ($confirmed -or $unchanged) {
            $deleted = $false
            for ($try = 0; $try -lt 3; $try++) {
                try { [System.IO.File]::Delete($job.Bak); $deleted = $true; break }
                catch { Start-Sleep -Milliseconds 300 }
            }
            if (-not $deleted) { $script:LeftoverBackups++ }
        } else {
            $restored = $false
            for ($try = 0; $try -lt 3; $try++) {
                try {
                    Copy-Item -LiteralPath $job.Bak -Destination $workDwg -Force -ErrorAction Stop
                    if (Test-SameFileContent $workDwg $job.Bak) { $restored = $true; break }
                } catch { Start-Sleep -Milliseconds 400 }
            }
            if ($restored) {
                $after = Get-SizeSafe $workDwg
                if ($after -lt 0) { $after = $before }
                if ($status -in @('Success', 'Grew')) { $status = 'Restored' }
                $deleted = $false
                for ($try = 0; $try -lt 3; $try++) {
                    try { [System.IO.File]::Delete($job.Bak); $deleted = $true; break }
                    catch { Start-Sleep -Milliseconds 300 }
                }
                if (-not $deleted) { $script:LeftoverBackups++ }
            } else {
                $status = "$status-BakKept"
                $script:LeftoverBackups++
            }
        }
    }

    if ($job.Qbak -and (Test-Path -LiteralPath $job.Qbak)) {
        $qBakChanged = $false
        try {
            $qi = Get-Item -LiteralPath $job.Qbak -Force -ErrorAction Stop
            if (-not $job.QbakBefore) { $qBakChanged = $true }
            elseif ($qi.Length -ne $job.QbakBefore.Length -or $qi.LastWriteTimeUtc -ne $job.QbakBefore.LastWriteTimeUtc) { $qBakChanged = $true }
        } catch { }
        if ($qBakChanged) {
            try { [System.IO.File]::Delete($job.Qbak) } catch { }
        }
    }

    $logBody = @(
        '============================================================'
        "File        : $($job.File)"
        "Processed   : $workDwg"
        "Size before : $before"
        "Size after  : $after"
        "Delta       : $($after - $before)"
        "Status      : $status"
        "ExitCode    : $exitCode"
        "Seconds     : $([math]::Round($seconds, 1))"
        "Engine      : Native (built-in PURGE)"
        "AutoCAD     : $($script:AccoreYear)  /  $($script:AccoreExe)"
        "Time        : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')"
        '============================================================'
        ''
    )
    $body = ($logBody -join "`r`n") + "----- STDOUT -----`r`n" + [string]$out + "`r`n----- STDERR -----`r`n" + [string]$err
    try {
        [System.IO.File]::WriteAllText($job.LogPath, $body, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }

    $saved = $before - $after
    $pct = 0
    if ($before -gt 0) { $pct = [math]::Round($saved * 100.0 / $before, 1) }
    $script:TotalBefore += $before
    $script:TotalAfter += $after

    $color = 'Gray'
    switch -Wildcard ($status) {
        'Success'         { $color = 'Green' }
        'Grew'            { $color = 'Yellow' }
        'Restored'        { $color = 'Yellow' }
        'InvalidFile'     { $color = 'Red' }
        'Timeout'         { $color = 'Red' }
        'OpenFailed'      { $color = 'Red' }
        'BackupFailed'    { $color = 'Red' }
        'CopyFailed'      { $color = 'Red' }
        '*BakKept'        { $color = 'Red' }
        'Error*'          { $color = 'Red' }
        default           { $color = 'Yellow' }
    }
    $arrow = if ($saved -ge 0) { '-' } else { '+' }
    $tag = "[$($job.Index)/$($script:PendingTotal)]"
    Write-Host ("  $tag {0,-38} {1,10} -> {2,10}  {3}{4,7}%  {5,6}s  {6}" -f `
            $job.Name, (Format-Size $before), (Format-Size $after), $arrow, [math]::Abs($pct), `
        [math]::Round($seconds, 1), $status) -ForegroundColor $color

    $row = [pscustomobject]@{
        File       = $job.File
        SizeBefore = $before
        SizeAfter  = $after
        Saved      = $saved
        SavedPct   = $pct
        Status     = $status
        ExitCode   = $exitCode
        Seconds    = [math]::Round($seconds, 1)
        Log        = $job.LogPath
    }
    [void]$script:Results.Add($row)
    Add-CsvRow $row
}

function Invoke-SinglePreparedJob($job) {
    $job.Slot = 1
    Build-NativeScript @($job) $script:ScrPath
    $run = Invoke-AccoreScript @($job) $script:ScrPath $TimeoutSec
    if ($run.Done.ContainsKey(1)) {
        $sec = if ($run.RunSeconds.ContainsKey(1)) { [double]$run.RunSeconds[1] } else { [double]$run.Elapsed }
        $seg = if ($run.Segments.ContainsKey(1) -and $run.Segments[1]) { $run.Segments[1] } else { $run.Output }
        Complete-Job $job 'Success' 0 $seg $run.Error $false $sec
    } elseif ($run.TimedOut -and $run.TimedOutIndex -eq 1) {
        $seg = if ($run.Segments.ContainsKey(1) -and $run.Segments[1]) { $run.Segments[1] } else { $run.Output }
        Complete-Job $job 'Timeout' $run.ExitCode $seg $run.Error $true ([double]$TimeoutSec)
    } else {
        $status = Get-StatusFromOutput $run.Output $run.ExitCode
        $seg = if ($run.Segments.ContainsKey(1) -and $run.Segments[1]) { $run.Segments[1] } else { $run.Output }
        Complete-Job $job $status $run.ExitCode $seg $run.Error $false ([double]$run.Elapsed)
    }
}

# ---------------------------------------------------------------- 环境检查

Write-Head (T 'DWG 原生批量清理' 'DWG Native Batch Purge')

$accore = Find-AccoreConsole
if (-not $accore) {
    Write-Host (T '  [错误] 没找到 accoreconsole.exe，请确认已安装 AutoCAD 2013 或更高版本。' '  [ERROR] accoreconsole.exe not found. AutoCAD 2013 or later is required.') -ForegroundColor Red
    exit 1
}
$script:AccoreExe = $accore.Exe
$script:AccoreYear = $accore.Year
$script:InPlaceMode = [bool]$InPlace
$script:UseOrphaned = (-not $SkipOrphanedData) -and ($accore.Year -ge 2016)

Write-Host (T "  AutoCAD 核心 : $($accore.Exe)" "  AutoCAD core : $($accore.Exe)") -ForegroundColor Gray
Write-Host (T "  AutoCAD 年份 : $($accore.Year)" "  AutoCAD year : $($accore.Year)") -ForegroundColor Gray
Write-Host (T '  清理引擎     : Native（AutoCAD 内置 PURGE，无第三方插件）' '  Engine       : Native (AutoCAD built-in PURGE, no third-party plugin)') -ForegroundColor Gray
if ($script:UseOrphaned) {
    Write-Host (T '  DGN 孤儿数据 : 启用（-PURGE Regapps / All / O）' '  Orphaned data: enabled (-PURGE Regapps / All / O)') -ForegroundColor Gray
} elseif ($SkipOrphanedData) {
    Write-Host (T '  DGN 孤儿数据 : 已按参数跳过（-SkipOrphanedData）' '  Orphaned data: skipped (-SkipOrphanedData)') -ForegroundColor Yellow
} else {
    Write-Host ((T '  DGN 孤儿数据 : 已跳过（AutoCAD {0} 低于原生 O 选项的保守支持线 2016）' '  Orphaned data: skipped (AutoCAD {0} is below the conservative 2016 support line for O)') -f $accore.Year) -ForegroundColor Yellow
}

# ---------------------------------------------------------------- 收集文件

if (-not (Test-Path -LiteralPath $Path)) {
    Write-Host (T "  [错误] 路径不存在: $Path" "  [ERROR] Path not found: $Path") -ForegroundColor Red
    exit 1
}
$item = Get-Item -LiteralPath $Path
$files = @()
if ($FileList) {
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
    if ($files.Count -gt 0) { $srcRoot = Split-Path -Parent $files[0].FullName } else { $srcRoot = $item.FullName }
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
        $OutDir = Join-Path $env:TEMP ("dwgpurge_native_" + $stamp)
    } else {
        $OutDir = Join-Path $srcRoot ("_PurgeOut_" + $stamp)
    }
}
$script:PurgedDir = Join-Path $OutDir 'purged'
$script:LogDir = Join-Path $OutDir 'logs'
New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
if (-not $InPlace) { New-Item -ItemType Directory -Force -Path $script:PurgedDir | Out-Null }

Set-Content -LiteralPath (Join-Path $OutDir 'total.txt') -Value $matchedTotal -Encoding ASCII

# ---------------------------------------------------------------- 防重入

$lockPath = Join-Path $OutDir '.lock'
if (Test-Path -LiteralPath $lockPath) {
    $oldPid = Get-Content -LiteralPath $lockPath -ErrorAction SilentlyContinue
    $oldNum = 0
    if ($oldPid -and [int]::TryParse(([string]$oldPid).Trim(), [ref]$oldNum)) {
        if (Get-Process -Id $oldNum -ErrorAction SilentlyContinue) {
            Write-Host ''
            Write-Host (T "  [中止] 这个输出目录正被另一个清理任务占用（PID $oldNum）。" "  [ABORT] This output dir is in use by another purge run (PID $oldNum).") -ForegroundColor Red
            Write-Host (T '         等它结束，或换一个 -OutDir。' '         Wait for it to finish, or use a different -OutDir.') -ForegroundColor Gray
            Write-Host ''
            exit 2
        }
    }
}
Set-Content -LiteralPath $lockPath -Value $PID

# ---------------------------------------------------------------- 断点续跑

$csvPath = Join-Path $OutDir 'report.csv'
$script:CsvCols = @('File', 'SizeBefore', 'SizeAfter', 'Saved', 'SavedPct', 'Status', 'ExitCode', 'Seconds', 'Log')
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

$csvNeedsHeader = -not (Test-Path -LiteralPath $csvPath)
$csvEnc = New-Object System.Text.UTF8Encoding($csvNeedsHeader)
$script:CsvWriter = New-Object System.IO.StreamWriter($csvPath, (-not $csvNeedsHeader), $csvEnc)
$script:CsvWriter.AutoFlush = $true
if ($csvNeedsHeader) {
    $script:CsvWriter.WriteLine((($script:CsvCols | ForEach-Object { '"' + $_ + '"' }) -join ','))
}

if ($resumed -gt 0) {
    Write-Host ((T '  断点续跑     : 跳过已完成 {0} 张，本次处理 {1} 张' '  Resume       : {0} already done, {1} to process') -f $resumed, $files.Count) -ForegroundColor Yellow
}

if ($files.Count -eq 0) {
    $script:CsvWriter.Close()
    Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
    Write-Host (T '  [提示] 这个输出目录里的图纸都已处理完毕。' '  [INFO] Everything in this output dir is already done.') -ForegroundColor Green
    Write-Host (T '         要重新全部处理，加 -Fresh 参数。' '         Pass -Fresh to reprocess everything.') -ForegroundColor Gray
    exit 0
}

$dirLocks = $null
if ($InPlace) {
    $lockDirs = @($files | ForEach-Object { $_.DirectoryName } | Sort-Object -Unique)
    $dirLocks = Get-DirLocks $lockDirs
    if ($null -eq $dirLocks) {
        $script:CsvWriter.Close()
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
Write-Host ((T '  批处理       : 每批最多 {0} 张 / {1} MB' '  Batch        : up to {0} files / {1} MB per accoreconsole') -f $BatchSize, $BatchMaxMB) -ForegroundColor Gray

# ---------------------------------------------------------------- 逐批处理

Write-Head (T '开始处理' 'Processing')

$script:Results = New-Object System.Collections.ArrayList
$script:TotalBefore = [long]0
$script:TotalAfter = [long]0
$script:PendingTotal = $files.Count
$script:LeftoverBackups = 0
$skippedBackup = 0
$script:ScrPath = Join-Path $env:TEMP ('dwgpurge_native_' + [guid]::NewGuid().ToString('N') + '.scr')
$batchMaxBytes = [long]($BatchMaxMB * 1MB)
$script:DisplayIndex = 0

$pos = 0
while ($pos -lt $files.Count) {
    $chunkFiles = New-Object System.Collections.ArrayList
    $cumBytes = [long]0
    while ($pos -lt $files.Count -and $chunkFiles.Count -lt $BatchSize) {
        $f = $files[$pos]
        if ($InPlace -and (Test-Path -LiteralPath ($f.FullName + '.purgebak'))) {
            $script:DisplayIndex++
            $skippedBackup++
            $tag = "[$($script:DisplayIndex)/$($script:PendingTotal)]"
            Write-Host ((T '  {0} [跳过] 发现上次残留备份，未改动: {1}（请先运行 Cleanup_AfterPurge.ps1）' '  {0} [SKIP] leftover backup exists, untouched: {1} (run Cleanup_AfterPurge.ps1 first)') -f $tag, $f.FullName) -ForegroundColor Yellow
            $pos++
            continue
        }
        if ($chunkFiles.Count -gt 0 -and $batchMaxBytes -gt 0 -and ($cumBytes + $f.Length) -gt $batchMaxBytes) { break }
        [void]$chunkFiles.Add($f)
        $cumBytes += $f.Length
        $pos++
    }
    if ($chunkFiles.Count -eq 0) { continue }

    $runJobs = New-Object System.Collections.ArrayList
    foreach ($f in $chunkFiles) {
        $script:DisplayIndex++
        $relPath = Get-RelPath $f $srcRoot
        $job = New-PurgeJob $f $script:DisplayIndex $relPath
        Initialize-JobTarget $job
        if ($job.PrepFailed) {
            Complete-Job $job '' -1 '' '' $false 0
        } else {
            [void]$runJobs.Add($job)
        }
    }
    if ($runJobs.Count -eq 0) { continue }

    if ($runJobs.Count -eq 1) {
        Invoke-SinglePreparedJob $runJobs[0]
        continue
    }

    for ($s = 0; $s -lt $runJobs.Count; $s++) { $runJobs[$s].Slot = $s + 1 }
    Build-NativeScript $runJobs $script:ScrPath
    $run = Invoke-AccoreScript $runJobs $script:ScrPath $TimeoutSec

    $batchLogDir = Join-Path $script:LogDir '_batches'
    if (-not (Test-Path -LiteralPath $batchLogDir)) { New-Item -ItemType Directory -Force -Path $batchLogDir | Out-Null }
    $batchLog = Join-Path $batchLogDir ('native_chunk_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.log')
    $batchHeader = "Files:`r`n" + (($runJobs | ForEach-Object { "  [$($_.Slot)] $($_.File)" }) -join "`r`n") +
        "`r`nExitCode: $($run.ExitCode)`r`nElapsed: $([math]::Round($run.Elapsed, 1))s`r`n----- STDOUT -----`r`n"
    try { [System.IO.File]::WriteAllText($batchLog, ($batchHeader + $run.Output + "`r`n----- STDERR -----`r`n" + $run.Error), (New-Object System.Text.UTF8Encoding($false))) } catch { }

    $retryJobs = New-Object System.Collections.ArrayList
    foreach ($job in $runJobs) {
        $slot = [int]$job.Slot
        if ($run.Done.ContainsKey($slot)) {
            $sec = if ($run.RunSeconds.ContainsKey($slot)) { [double]$run.RunSeconds[$slot] } else { 0.0 }
            $seg = if ($run.Segments.ContainsKey($slot) -and $run.Segments[$slot]) { $run.Segments[$slot] } else { '' }
            Complete-Job $job 'Success' 0 $seg $run.Error $false $sec
        } elseif ($run.TimedOut -and $run.TimedOutIndex -eq $slot) {
            $seg = if ($run.Segments.ContainsKey($slot)) { $run.Segments[$slot] } else { '' }
            Complete-Job $job 'Timeout' $run.ExitCode $seg $run.Error $true ([double]$TimeoutSec)
        } else {
            [void]$retryJobs.Add($job)
        }
    }

    foreach ($job in $retryJobs) {
        $ready = $true
        if ($script:InPlaceMode) {
            if ((Test-Path -LiteralPath $job.Bak) -and -not (Test-SameFileContent $job.WorkDwg $job.Bak)) {
                $restored = $false
                for ($try = 0; $try -lt 3; $try++) {
                    try {
                        Copy-Item -LiteralPath $job.Bak -Destination $job.WorkDwg -Force -ErrorAction Stop
                        if (Test-SameFileContent $job.WorkDwg $job.Bak) { $restored = $true; break }
                    } catch { Start-Sleep -Milliseconds 400 }
                }
                if (-not $restored) {
                    Complete-Job $job 'RetryRestoreFailed' -1 '' 'Could not restore original before per-file retry.' $false 0
                    $ready = $false
                }
            }
        } else {
            try {
                Copy-Item -LiteralPath $job.File -Destination $job.TargetDwg -Force -ErrorAction Stop
            } catch {
                Complete-Job $job 'CopyFailed' -1 $_.Exception.Message '' $false 0
                $ready = $false
            }
        }
        if ($ready) { Invoke-SinglePreparedJob $job }
    }
}

$script:CsvWriter.Flush()
$script:CsvWriter.Close()
$script:CsvWriter = $null

Remove-Item -LiteralPath $script:ScrPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------- Summary

Write-Head (T '汇总' 'Summary')

$ok = @($script:Results | Where-Object { $_.Status -eq 'Success' })
$grew = @($script:Results | Where-Object { $_.Status -eq 'Grew' })
$bad = @($script:Results | Where-Object { $_.Status -notin @('Success', 'Grew') })
$totalSaved = $script:TotalBefore - $script:TotalAfter
$totalPct = 0
if ($script:TotalBefore -gt 0) { $totalPct = [math]::Round($totalSaved * 100.0 / $script:TotalBefore, 1) }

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
Write-Host ((T '  总大小      : {0}  ->  {1}' '  Total size   : {0}  ->  {1}') -f (Format-Size $script:TotalBefore), (Format-Size $script:TotalAfter)) -ForegroundColor Cyan
Write-Host ((T '  共减少      : {0}  ({1}%)' '  Reduced by   : {0}  ({1}%)') -f (Format-Size $totalSaved), $totalPct) -ForegroundColor Cyan

Write-Host ''
Write-Host (T "  明细报告    : $csvPath" "  Report       : $csvPath") -ForegroundColor Gray
Write-Host (T "  逐图日志    : $($script:LogDir)" "  Logs         : $($script:LogDir)") -ForegroundColor Gray
if ($resumed -gt 0) {
    Write-Host ((T '  本报告仅含本次新增的 {0} 条，历史记录仍在同一文件里' '  This run added {0} rows; earlier rows are still in the same file') -f $script:Results.Count) -ForegroundColor Gray
}
if (-not $InPlace) {
    Write-Host (T "  清理后图纸  : $($script:PurgedDir)" "  Purged files : $($script:PurgedDir)") -ForegroundColor Gray
} else {
    if ($script:LeftoverBackups -gt 0 -or $skippedBackup -gt 0) {
        Write-Host ((T '  临时备份    : 仍有 {0} 个 .purgebak 残留，请先处理' '  Temp backups : {0} .purgebak still present - handle them first') -f ($script:LeftoverBackups + $skippedBackup)) -ForegroundColor Yellow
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
