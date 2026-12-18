<#
.SYNOPSIS
    Scan (and optionally clean) residue left behind by a Drawing Purge run.

.DESCRIPTION
    The batch tool in -InPlace mode writes a temporary backup next to each
    drawing (<name>.dwg.purgebak), verifies the result, then deletes it.
    Normally nothing is left behind. But if a run was interrupted (Ctrl+C,
    crash, power loss) or a file could not be restored, residue stays:

      <name>.dwg.purgebak   temp backup from an interrupted file
      <name>.bak            previous save created by QSAVE
      %TEMP%\UNDO*.ac$      accoreconsole undo snapshots
      %TEMP%\REDO*.ac$      accoreconsole redo snapshots
      %TEMP%\accc<pid>      accoreconsole scratch

    This script finds them and tells you, per file, whether it is safe to
    delete or whether the drawing needs to be restored from the backup.

    DEFAULT IS READ-ONLY. Nothing is deleted unless you pass -Purge.
    A .purgebak is NEVER deleted when its .dwg looks damaged.

.PARAMETER Path
    Folder to scan for .purgebak / .bak residue. Optional; if omitted only
    the %TEMP% accoreconsole residue is examined.

.PARAMETER Purge
    Actually delete. Without it the script only prints the plan.

.PARAMETER Restore
    Restore damaged drawings from their .purgebak (backup must itself be a
    valid DWG). Only touches drawings whose header is not AC10xx or whose
    size collapsed to zero.

.PARAMETER IncludeBak
    Also consider old AutoCAD *.bak files (the "previous version" copy that
    every SAVE leaves behind). OFF by default: a project folder can hold
    thousands of these from years of normal drafting, and they are not ours
    to delete. When enabled, -BakAgeDays limits it to recent ones.

.PARAMETER BakAgeDays
    With -IncludeBak, only consider *.bak modified within this many days.
    Default 1 (i.e. created by a run in the last day).

.PARAMETER Force
    Skip the confirmation prompt.

.EXAMPLE
    .\Cleanup_AfterPurge.ps1 -Path "D:\Projects\Sample\Workshop\MECH"

.EXAMPLE
    .\Cleanup_AfterPurge.ps1 -Path "D:\图纸" -Purge
#>

[CmdletBinding()]
param(
    [string]$Path = '',
    [switch]$Purge,
    [switch]$Restore,
    [switch]$IncludeBak,
    [int]$BakAgeDays = 1,
    [switch]$Force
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

function Format-Size([long]$bytes) {
    if ($bytes -ge 1GB) { return ('{0:N2} GB' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N1} MB' -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ('{0:N1} KB' -f ($bytes / 1KB)) }
    return "$bytes B"
}

function Write-Head([string]$text) {
    Write-Host ''
    Write-Host ('=' * 64) -ForegroundColor DarkCyan
    Write-Host "  $text" -ForegroundColor Cyan
    Write-Host ('=' * 64) -ForegroundColor DarkCyan
}

function Test-DwgIntact([string]$file) {
    try {
        if (-not (Test-Path -LiteralPath $file)) { return $false }
        if ((Get-Item -LiteralPath $file).Length -lt 1024) { return $false }
        $fs = [System.IO.File]::OpenRead($file)
        try {
            $buf = New-Object byte[] 6
            [void]$fs.Read($buf, 0, 6)
        } finally { $fs.Close() }
        $s = [System.Text.Encoding]::ASCII.GetString($buf)
        return ($s -match '^AC10\d\d$')
    } catch { return $false }
}

function Get-FileSha256([string]$file) {
    try {
        $fs = [System.IO.File]::Open($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try { return [System.BitConverter]::ToString($sha.ComputeHash($fs)).Replace('-', '') }
            finally { $sha.Dispose() }
        } finally { $fs.Close() }
    } catch { return $null }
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
    } catch { return $false }
}

Write-Head (T 'Drawing Purge - 残留扫描 / 清理' 'Drawing Purge - Residue scan / cleanup')

if (-not $Purge -and -not $Restore) {
    Write-Host ''
    Write-Host (T '  当前为【只读扫描】模式，不会删除或修改任何文件。' '  READ-ONLY scan. Nothing will be deleted or modified.') -ForegroundColor Yellow
    Write-Host (T '  要真正清理，加 -Purge；要还原损坏图纸，加 -Restore。' '  Add -Purge to delete, -Restore to restore damaged drawings.') -ForegroundColor Yellow
}

# ---------------------------------------------------------------- 1. %TEMP%
Write-Host ''
Write-Host (T '  [1/3] 扫描 %TEMP% 里的 accoreconsole 临时文件 ...' '  [1/3] Scanning %TEMP% for accoreconsole temp files ...') -ForegroundColor Gray

$tmpFiles = @(Get-ChildItem $env:TEMP -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^(UNDO|REDO)[0-9A-F]+\.ac\$' -or $_.Name -match '^accc\d+$' })

$tmpSize = [long]0
if ($tmpFiles.Count -gt 0) { $tmpSize = ($tmpFiles | Measure-Object Length -Sum).Sum }
$runningAccore = @(Get-Process -Name accoreconsole -ErrorAction SilentlyContinue)
$tmpDeletable = @()
if ($tmpFiles.Count -gt 0) {
    if ($runningAccore.Count -gt 0) {
        Write-Host ((T '        {0} 个文件，共 {1} —— 检测到 accoreconsole 正在运行，本次不删除' '        {0} files, {1} - accoreconsole is running, will not delete') -f $tmpFiles.Count, (Format-Size $tmpSize)) -ForegroundColor Yellow
    } else {
        $tmpDeletable = $tmpFiles
        Write-Host ((T '        {0} 个文件，共 {1} —— 可安全删除' '        {0} files, {1} - safe to delete') -f $tmpFiles.Count, (Format-Size $tmpSize)) -ForegroundColor Gray
    }
}

# ---------------------------------------------------------------- 2. purgebak
$needRestore = @()
$bakDeletable = @()

if ($Path) {
    Write-Host ''
    Write-Host (T "  [2/3] 扫描临时备份 *.purgebak ..." '  [2/3] Scanning for *.purgebak ...') -ForegroundColor Gray
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Host (T "        路径不存在: $Path" "        Path not found: $Path") -ForegroundColor Red
    }
    else {
        $pbs = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Filter '*.purgebak' -ErrorAction SilentlyContinue)
        Write-Host ((T '        找到 {0} 个' '        found {0}') -f $pbs.Count) -ForegroundColor Gray

        foreach ($pb in $pbs) {
            # foo.dwg.purgebak  ->  foo.dwg
            $orig = $pb.FullName.Substring(0, $pb.FullName.Length - '.purgebak'.Length)

            # 判据不能只看文件头：截断的 dwg 文件头依然是 AC10xx。
            # 主脚本只在"确认成功"后才删备份，所以留存的 .purgebak
            # 一定意味着那张图没走完确认流程。按可判定性分三档：
            #   大小与备份完全一致 -> accoreconsole 根本没动它 -> 可删
            #   文件头/体积异常或图纸消失          -> 必须还原
            #   其余（已被改写但没确认成功）        -> 无法判定，建议还原
            $dwgExists = Test-Path -LiteralPath $orig
            $dwgOk     = (Test-DwgIntact $orig)
            $sameSize  = $false
            if ($dwgExists -and $dwgOk) {
                try { $sameSize = ((Get-Item -LiteralPath $orig).Length -eq $pb.Length) } catch { }
            }

            if (-not $dwgExists) {
                $needRestore += [pscustomobject]@{
                    Backup = $pb; Target = $orig
                    BakOk  = (Test-DwgIntact $pb.FullName)
                    Reason = T '图纸文件不存在' 'drawing is missing'
                }
            }
            elseif (-not $dwgOk) {
                $needRestore += [pscustomobject]@{
                    Backup = $pb; Target = $orig
                    BakOk  = (Test-DwgIntact $pb.FullName)
                    Reason = T '图纸文件头或体积异常（被写坏）' 'drawing header/size damaged'
                }
            }
            elseif ($sameSize) {
                # 未被改动过（InvalidFile / OpenFailed / 超时前就被杀）
                if (Test-SameFileContent $orig $pb.FullName) {
                    $bakDeletable += $pb
                } else {
                    $needRestore += [pscustomobject]@{
                        Backup = $pb; Target = $orig
                        BakOk  = (Test-DwgIntact $pb.FullName)
                        Reason = T '图纸大小相同但内容已变化（无法判断清理结果）' 'drawing size matches but content changed'
                    }
                }
            }
            else {
                $needRestore += [pscustomobject]@{
                    Backup = $pb; Target = $orig
                    BakOk  = (Test-DwgIntact $pb.FullName)
                    Reason = T '图纸已被改写，脚本未确认成功（无法判断清理成功还是写到一半）' 'drawing was rewritten but never confirmed'
                }
            }
        }
    }
} else {
    Write-Host ''
    Write-Host (T '  [2/3] 未指定 -Path，跳过 *.purgebak 扫描。' '  [2/3] No -Path given, skipping *.purgebak scan.') -ForegroundColor Gray
}

# ---------------------------------------------------------------- 3. .bak
$dotBak = @()
$bakInfo = ''
if ($Path -and (Test-Path -LiteralPath $Path)) {
    Write-Host ''
    Write-Host (T '  [3/3] 扫描 QSAVE 生成的 *.bak ...' '  [3/3] Scanning for QSAVE *.bak ...') -ForegroundColor Gray

    $cut = (Get-Date).AddDays(-$BakAgeDays)
    $all = @(Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -ceq '.bak' })

    # 只有同名的 .dwg 还在，才算 AutoCAD 的旧存档
    $paired = @()
    foreach ($b in $all) {
        $sib = [System.IO.Path]::ChangeExtension($b.FullName, '.dwg')
        if (Test-Path -LiteralPath $sib) { $paired += $b }
    }

    $oldSize = [long]0
    foreach ($b in $paired) { $oldSize += $b.Length }

    if ($IncludeBak) {
        $dotBak = @($paired | Where-Object { $_.LastWriteTime -ge $cut })
        $newSize = [long]0
        foreach ($b in $dotBak) { $newSize += $b.Length }
        Write-Host ((T '        合计 {0} 个，{1}' '        {0} in total, {1}') -f $paired.Count, (Format-Size $oldSize)) -ForegroundColor Gray
        Write-Host ((T '        其中 {0} 天内修改的 {1} 个，{2} —— 列入删除' '        {1} modified within {0} day(s), {2} - marked deletable') -f $BakAgeDays, $dotBak.Count, (Format-Size $newSize)) -ForegroundColor Gray
    } else {
        $bakInfo = (T ('发现 {0} 个历史 .bak，共 {1}；未列入删除（加 -IncludeBak 才处理）') ('found {0} old .bak, {1}; not marked for deletion (use -IncludeBak)')) -f $paired.Count, (Format-Size $oldSize)
        Write-Host ((T '        {0} 个，{1}' '        {0} files, {1}') -f $paired.Count, (Format-Size $oldSize)) -ForegroundColor Gray
        Write-Host (T '        这是 AutoCAD 历次保存留下的旧版本，默认不动。' '        These are older versions left by normal saves; left alone by default.') -ForegroundColor DarkGray
    }
} else {
    Write-Host ''
    Write-Host (T '  [3/3] 跳过 *.bak 扫描。' '  [3/3] Skipping *.bak scan.') -ForegroundColor Gray
}

# ---------------------------------------------------------------- plan
$delList = @($tmpDeletable) + @($bakDeletable) + @($dotBak)
$delSize = [long]0
foreach ($d in $delList) { $delSize += $d.Length }

Write-Head (T '扫描结果' 'Result')

Write-Host ((T '  可删除     : {0} 个，{1}' '  Deletable  : {0} files, {1}') -f $delList.Count, (Format-Size $delSize)) -ForegroundColor Green
if ($bakInfo) {
    Write-Host ((T '  历史 .bak  : {0}' '  Old .bak   : {0}') -f $bakInfo) -ForegroundColor DarkGray
}
if ($needRestore.Count -gt 0) {
    Write-Host ((T '  需还原     : {0} 个（绝不自动删除）' '  Needs restore : {0} (never auto-deleted)') -f $needRestore.Count) -ForegroundColor Red
}

if ($needRestore.Count -gt 0) {
    Write-Host ''
    Write-Host (T '  ---- 以下图纸的备份需要还原（绝不自动删除）----' '  ---- These need restoring from backup (never auto-deleted) ----') -ForegroundColor Red
    foreach ($r in $needRestore) {
        Write-Host ("  [X] $($r.Target)") -ForegroundColor Red
        Write-Host ((T '      原因: {0}' '      reason: {0}') -f $r.Reason) -ForegroundColor DarkGray
        Write-Host ((T '      备份: {0}  ({1})' '      backup: {0}  ({1})') -f $r.Backup.FullName, (Format-Size $r.Backup.Length)) -ForegroundColor DarkGray
        if (-not $r.BakOk) {
            Write-Host (T '      !! 备份本身也不是有效 DWG，无法自动还原' '      !! backup is not a valid DWG either - manual recovery needed') -ForegroundColor Red
        }
    }
    Write-Host ''
    Write-Host (T '  加 -Restore 可从备份还原（备份本身有效的才会还原）。' '  Add -Restore to recover them (only valid backups are used).') -ForegroundColor Yellow
    Write-Host (T '  还原 = 回到清理前的原件，清理可以之后重跑，不会丢东西。' '  Restore reverts to the pre-purge original; you can re-run the purge later.') -ForegroundColor Yellow
}

if ($delList.Count -eq 0 -and $needRestore.Count -eq 0) {
    Write-Host ''
    if ($tmpFiles.Count -gt 0 -and $runningAccore.Count -gt 0) {
        Write-Host (T '  只发现正在使用的 accoreconsole 临时文件，已跳过未删除。' '  Only in-use accoreconsole temp files found; left untouched.') -ForegroundColor Yellow
    } else {
        Write-Host (T '  很干净，没有任何残留。' '  Clean - no residue found.') -ForegroundColor Green
    }
    Write-Host ''
    exit 0
}

# ---------------------------------------------------------------- confirm
if (-not $Purge -and -not $Restore) {
    Write-Host ''
    Write-Host (T '  未做任何改动。加 -Purge / -Restore 才会执行。' '  Nothing changed. Pass -Purge / -Restore to act.') -ForegroundColor Yellow
    Write-Host ''
    exit 0
}

if (-not $Force) {
    Write-Host ''
    $ans = Read-Host (T '  确认执行？(y/N)' '  Proceed? (y/N)')
    if ($ans -notmatch '^[Yy]') {
        Write-Host (T '  已取消，未改动任何文件。' '  Cancelled. Nothing changed.') -ForegroundColor Gray
        Write-Host ''
        exit 0
    }
}

# ---------------------------------------------------------------- act
$nDel = 0; $sDel = [long]0
if ($Purge) {
    foreach ($f in $delList) {
        try {
            $sz = $f.Length
            [System.IO.File]::Delete($f.FullName)
            $nDel++; $sDel += $sz
        } catch {
            Write-Host ((T '  删除失败: {0}' '  delete failed: {0}') -f $f.FullName) -ForegroundColor Red
        }
    }
}

$nRes = 0
if ($Restore) {
    foreach ($r in $needRestore) {
        if (-not $r.BakOk) { continue }
        $done = $false
        for ($try = 0; $try -lt 3; $try++) {
            try {
                Copy-Item -LiteralPath $r.Backup.FullName -Destination $r.Target -Force -ErrorAction Stop
                if (Test-SameFileContent $r.Target $r.Backup.FullName) { $done = $true; break }
            } catch { Start-Sleep -Milliseconds 400 }
        }
        if ($done) {
            try { [System.IO.File]::Delete($r.Backup.FullName) } catch { }
            $nRes++
        } else {
            Write-Host ((T '  还原失败，备份已保留: {0}' '  restore failed, backup kept: {0}') -f $r.Backup.FullName) -ForegroundColor Red
        }
    }
}

Write-Head (T '完成' 'Done')
if ($Purge) {
    Write-Host ((T '  已删除     : {0} 个，{1}' '  deleted    : {0} files, {1}') -f $nDel, (Format-Size $sDel)) -ForegroundColor Green
}
if ($Restore) {
    Write-Host ((T '  已还原     : {0} 个' '  restored   : {0} files') -f $nRes) -ForegroundColor Green
}
Write-Host ''
