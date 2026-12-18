#Requires -Version 5.1
<#
.SYNOPSIS
  DWG 查重 -> 清理代表文件 -> 回填副本（省掉重复清理）

.DESCRIPTION
  配合 DedupeScan.ps1 使用。duplicates.csv 里每一组内容完全相同的图纸，
  只把「保留的那一个」（IsKeeper=1）交给 DwgPurgeBatch.ps1 清理，
  清理完成后把这个结果复制覆盖该组其余所有副本。

  这样 100 张一模一样的图纸只需要清理 1 次，而不是 100 次。

  安全性：
    * 回填前先核对副本当前大小 == 查重时记录的大小，变了就跳过（不覆盖别人改过的文件）
    * 覆盖前把副本另存为隐藏的 .dedupebak，写完后校验大小 + AC10xx 文件头，通过才删
    * 校验不通过立刻从 .dedupebak 还原；还原也失败就保留 .dedupebak 并在 CSV 里标出
    * 每个目标处理完立刻追加一行到 dedupe_copy.csv，中断后可续跑

.PARAMETER DupeCsv
  DedupeScan.ps1 产出的 duplicates.csv（必填）

.PARAMETER Path
  扫描根目录。省略时自动取所有 keeper 的公共父目录。

.PARAMETER OutDir
  工作目录（默认 %TEMP%\dwgpurge_dedupe），存放 keepers.txt / purge 子目录 / dedupe_copy.csv

.PARAMETER PurgeOutDir
  指定清理结果的输出目录（report.csv + logs 放这里），默认 <OutDir>\purge。
  指向主清理任务的 -OutDir 时，代表文件和回填副本会直接记进那份 report.csv，
  之后主任务续跑就不会再重复处理它们。

.PARAMETER TimeoutSec
  单张图纸清理超时秒数（默认 600）

.PARAMETER MinSizeMB
  只处理大于等于该大小的重复分组（0 = 全部）。同组文件字节相同，所以整组一起入选或排除。
  注意：查重扫描始终覆盖全部文件，这个阈值只决定「清理哪一档」。

.PARAMETER SkipPurge
  跳过清理阶段，只做回填（用于清理已经跑完、只补回填）

.PARAMETER SkipCopy
  只清理，不回填

.PARAMETER Fresh
  清空旧的 purge 报告和 dedupe_copy.csv，从头开始

.PARAMETER DryRun
  只打印计划，不动任何文件

.EXAMPLE
  .\DedupePurge.ps1 -DupeCsv "$env:TEMP\dwgpurge_dedup_all\duplicates.csv"

.EXAMPLE
  .\DedupePurge.ps1 -DupeCsv ...\duplicates.csv -SkipPurge   # 清理跑完了，只回填
#>
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$DupeCsv,

    [string]$Path = '',
    [string]$OutDir = '',
    [string]$PurgeOutDir = '',
    [int]$TimeoutSec = 600,
    [double]$MinSizeMB = 0,
    [ValidateSet('Auto', 'Native', 'Plugin')]
    [string]$Engine = 'Auto',
    [ValidateRange(1, 200)]
    [int]$BatchSize = 10,
    [double]$BatchMaxMB = 256,
    [switch]$SkipPurge,
    [switch]$SkipCopy,
    [switch]$Fresh,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Format-Size([long]$bytes) {
    if ($bytes -ge 1TB) { return ('{0:N2} TB' -f ($bytes / 1TB)) }
    if ($bytes -ge 1GB) { return ('{0:N2} GB' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N2} MB' -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ('{0:N1} KB' -f ($bytes / 1KB)) }
    return "$bytes B"
}

function Test-DwgIntact([string]$path) {
    # 校验 DWG 文件头是否为 AC10xx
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

function Get-CommonRoot([string[]]$paths) {
    # 取一组文件路径的公共父目录
    if (-not $paths -or $paths.Count -eq 0) { return ($env:SystemDrive + '\') }
    $dirs = @($paths | ForEach-Object { [System.IO.Path]::GetFullPath((Split-Path -Parent $_)) } | Where-Object { $_ })
    if ($dirs.Count -eq 0) { return ($env:SystemDrive + '\') }
    $common = $dirs[0]
    foreach ($d in $dirs) {
        while ($common -and -not ($d.Equals($common, [System.StringComparison]::OrdinalIgnoreCase) -or $d.StartsWith($common.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase))) {
            $common = Split-Path -Parent $common
        }
        if (-not $common) { break }
    }
    if (-not $common) { return ($env:SystemDrive + '\') }
    return $common
}

function Add-Row($writer, [string[]]$cols, $row) {
    $cells = foreach ($c in $cols) {
        $v = [string]$row.$c
        $v = $v -replace '"', '""'
        '"' + $v + '"'
    }
    $writer.WriteLine(($cells -join ','))
}

$sw0 = [System.Diagnostics.Stopwatch]::StartNew()

Write-Host ''
Write-Host '=============================================================='
Write-Host '  DWG 查重清理（清理代表 + 回填副本）'
Write-Host '=============================================================='

# ---------------------------------------------------------------- 预检

$batch = Join-Path $PSScriptRoot 'DwgPurgeBatch.ps1'
if (-not (Test-Path -LiteralPath $batch)) {
    Write-Host "  [错误] 同目录下找不到 DwgPurgeBatch.ps1：$batch" -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $DupeCsv)) {
    Write-Host "  [错误] 查重结果不存在：$DupeCsv" -ForegroundColor Red
    Write-Host '         先跑 DedupeScan.ps1 生成 duplicates.csv' -ForegroundColor Gray
    exit 1
}
if (-not $OutDir) { $OutDir = Join-Path $env:TEMP 'dwgpurge_dedupe' }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force -ErrorAction Stop | Out-Null }

Write-Host "  查重结果 : $DupeCsv" -ForegroundColor Gray
Write-Host "  工作目录 : $OutDir" -ForegroundColor Gray

# ---------------------------------------------------------------- 读分组

$rows = @(Import-Csv -LiteralPath $DupeCsv)
if ($rows.Count -eq 0) {
    Write-Host '  [提示] 查重结果里没有重复文件，无事可做。' -ForegroundColor Yellow
    exit 0
}

$groups = @{}
foreach ($r in $rows) {
    $g = [string]$r.GroupId
    if (-not $g) { continue }
    if (-not $groups.ContainsKey($g)) { $groups[$g] = New-Object System.Collections.ArrayList }
    [void]$groups[$g].Add($r)
}

$keeperOf = @{}
$groupIds = New-Object System.Collections.ArrayList
foreach ($g in @($groups.Keys | Sort-Object)) {
    $list = $groups[$g]
    if ($list.Count -lt 2) { continue }
    $k = $null
    foreach ($r in $list) {
        if ("$($r.IsKeeper)".Trim() -in @('1', 'True', 'TRUE', 'true')) { $k = $r; break }
    }
    if (-not $k) { $k = $list[0] }
    $keeperOf[$g] = $k
    [void]$groupIds.Add($g)
}

if ($groupIds.Count -eq 0) {
    Write-Host '  [提示] 没有 2 个以上副本的分组，无事可做。' -ForegroundColor Yellow
    exit 0
}

# 阈值在这里按「整组」过滤：同组文件字节相同，大小必然一样，不会出现半组入选
$belowThreshold = 0
if ($MinSizeMB -gt 0) {
    $minBytes = [long]($MinSizeMB * 1MB)
    $kept = New-Object System.Collections.ArrayList
    foreach ($g in $groupIds) {
        if ([long]$keeperOf[$g].Bytes -ge $minBytes) { [void]$kept.Add($g) } else { $belowThreshold++ }
    }
    $groupIds = $kept
    if ($groupIds.Count -eq 0) {
        Write-Host "  [提示] 没有大于等于 $MinSizeMB MB 的重复分组，无事可做。" -ForegroundColor Yellow
        exit 0
    }
}

$totalMembers = 0
$totalRedundant = 0
$redundantBytes = [long]0
foreach ($g in $groupIds) {
    $list = $groups[$g]
    $totalMembers += $list.Count
    $totalRedundant += ($list.Count - 1)
    $redundantBytes += [long]$keeperOf[$g].Bytes * ($list.Count - 1)
}

Write-Host ''
if ($MinSizeMB -gt 0) {
    Write-Host "  大小阈值 : >= $MinSizeMB MB（另有 $belowThreshold 组因太小被排除）" -ForegroundColor Cyan
}
Write-Host "  重复分组 : $($groupIds.Count) 组 / 共 $totalMembers 张" -ForegroundColor Cyan
Write-Host "  需清理   : $($groupIds.Count) 张（每组一个代表）" -ForegroundColor Cyan
Write-Host "  可省清理 : $totalRedundant 张（回填代替）" -ForegroundColor Cyan
Write-Host "  重复占用 : $(Format-Size $redundantBytes)" -ForegroundColor Cyan

# keeper 清单
$keeperList = Join-Path $OutDir 'keepers.txt'
$keeperPaths = @($groupIds | ForEach-Object { [string]$keeperOf[$_].File } | Where-Object { Test-Path -LiteralPath $_ })
Set-Content -LiteralPath $keeperList -Value $keeperPaths -Encoding UTF8 -ErrorAction Stop
Write-Host "  清单文件 : $keeperList（$($keeperPaths.Count) 行）" -ForegroundColor Gray

if (-not $Path) { $Path = Get-CommonRoot $keeperPaths }
Write-Host "  扫描根   : $Path" -ForegroundColor Gray

if ($DryRun) {
    Write-Host ''
    Write-Host '  [演练模式] 不会清理、不会覆盖任何文件。' -ForegroundColor Cyan
    $top = @($groupIds | Sort-Object { -[long]$keeperOf[$_].Bytes } | Select-Object -First 10)
    Write-Host '  最大的 10 组：' -ForegroundColor Gray
    foreach ($g in $top) {
        $list = $groups[$g]
        Write-Host ("    {0}   {1} 张   {2}   保留: {3}" -f $g, $list.Count, (Format-Size ([long]$keeperOf[$g].Bytes)), (Split-Path -Leaf $keeperOf[$g].File)) -ForegroundColor Gray
    }
    Write-Host ''
    exit 0
}

# 清理前复核 keeper 仍与查重时逐字节一致；但已经成功清理过的 keeper
# （例如清理阶段完成、回填阶段中断后重跑）以清理报告为准，不要求仍是原哈希。
$purgeOut = Join-Path $OutDir 'purge'
if ($PurgeOutDir) { $purgeOut = $PurgeOutDir }
$purgeReport = Join-Path $purgeOut 'report.csv'
$existingPurge = @{}
if (-not $Fresh -and (Test-Path -LiteralPath $purgeReport)) {
    try {
        foreach ($r in (Import-Csv -LiteralPath $purgeReport)) {
            if ($r.File) { $existingPurge[[string]$r.File] = $r }
        }
    } catch { }
}

$invalidKeeper = 0
$validGroups = New-Object System.Collections.ArrayList
foreach ($g in $groupIds) {
    $k = $keeperOf[$g]
    $kp = [string]$k.File
    $why = ''
    if (-not (Test-Path -LiteralPath $kp)) {
        $why = 'keeper-missing'
    } elseif (-not $SkipPurge) {
        $alreadyPurged = $false
        if ($existingPurge.ContainsKey($kp)) {
            $er = $existingPurge[$kp]
            if ($er.Status -in @('Success', 'Grew')) {
                try {
                    $ki = Get-Item -LiteralPath $kp -Force -ErrorAction Stop
                    if ([string]$er.SizeAfter -and ([long]$er.SizeAfter -eq $ki.Length) -and (Test-DwgIntact $kp)) { $alreadyPurged = $true }
                } catch { }
            }
        }
        if (-not $alreadyPurged) {
            try {
                $ki = Get-Item -LiteralPath $kp -Force -ErrorAction Stop
                if ($ki.Length -ne [long]$k.Bytes) {
                    $why = 'keeper-size-changed'
                } else {
                    $kh = Get-FileSha256 $kp
                    if (-not $kh -or $kh -ne [string]$k.Hash) { $why = 'keeper-hash-changed' }
                }
            } catch {
                $why = 'keeper-unreadable'
            }
        }
    }
    if ($why) {
        $invalidKeeper++
        Write-Host ("  [跳过] 分组 {0} 的 keeper 已变化（{1}）: {2}" -f $g, $why, $kp) -ForegroundColor Yellow
    } else {
        [void]$validGroups.Add($g)
    }
}
if ($invalidKeeper -gt 0) {
    $groupIds = $validGroups
    $totalMembers = 0
    $totalRedundant = 0
    $redundantBytes = [long]0
    foreach ($g in $groupIds) {
        $list = $groups[$g]
        $totalMembers += $list.Count
        $totalRedundant += ($list.Count - 1)
        $redundantBytes += [long]$keeperOf[$g].Bytes * ($list.Count - 1)
    }
    Write-Host ("  [提示] {0} 组因 keeper 已变化被排除；剩余 {1} 组。" -f $invalidKeeper, $groupIds.Count) -ForegroundColor Yellow
}
if ($groupIds.Count -eq 0) {
    Write-Host '  [提示] 没有可安全处理的重复分组。' -ForegroundColor Yellow
    exit 0
}

$keeperPaths = @($groupIds | ForEach-Object { [string]$keeperOf[$_].File })
Set-Content -LiteralPath $keeperList -Value $keeperPaths -Encoding UTF8 -ErrorAction Stop
Write-Host "  复核后清单: $keeperList（$($keeperPaths.Count) 行）" -ForegroundColor Gray

$lockDirs = @()
foreach ($g in $groupIds) {
    foreach ($r in $groups[$g]) {
        $d = Split-Path -Parent ([string]$r.File)
        if ($d) { $lockDirs += $d }
    }
}
$dirLocks = Get-DirLocks $lockDirs
if ($null -eq $dirLocks) {
    Write-Host ''
    Write-Host '  [中止] 有另一个清理任务正在处理相同目录，已拒绝启动。' -ForegroundColor Red
    Write-Host '         两个任务同时写同一张图会把文件写坏；请等待它结束。' -ForegroundColor Red
    Write-Host ''
    exit 2
}

# ---------------------------------------------------------------- 阶段 1：清理 keeper

if (-not $SkipPurge) {
    Write-Host ''
    Write-Host '--------------------------------------------------------------'
    Write-Host '  [1/2] 清理每组代表'
    Write-Host '--------------------------------------------------------------'
    if (-not (Test-Path -LiteralPath $purgeOut)) { New-Item -ItemType Directory -Path $purgeOut -Force -ErrorAction Stop | Out-Null }
    if ($Fresh -and (Test-Path -LiteralPath $purgeReport)) { Remove-Item -LiteralPath $purgeReport -Force -ErrorAction SilentlyContinue }

    # 必须用哈希表 splat，数组 splat 会被当成位置参数
    $batchArgs = @{
        Path       = $Path
        FileList   = $keeperList
        InPlace    = $true
        OutDir     = $purgeOut
        TimeoutSec = $TimeoutSec
        Engine     = $Engine
        BatchSize  = $BatchSize
        BatchMaxMB = $BatchMaxMB
    }
    if ($Fresh) { $batchArgs['Fresh'] = $true }

    $global:LASTEXITCODE = 0
    $batchExit = 0
    try {
        & $batch @batchArgs
        $batchExit = $LASTEXITCODE
    } catch {
        Write-Host ''
        Write-Host ("  [中止] 清理脚本异常：{0}" -f $_.Exception.Message) -ForegroundColor Red
        $batchExit = 1
    }
    if ($batchExit -ne 0) {
        Write-Host ''
        Write-Host "  [中止] 清理脚本返回 $batchExit；为避免用不完整结果覆盖副本，不回填。" -ForegroundColor Red
        Release-DirLocks $dirLocks
        exit 1
    }
} else {
    Write-Host ''
    Write-Host '  [1/2] 已跳过清理阶段（-SkipPurge）' -ForegroundColor Gray
}

# 读清理结果
$purge = @{}
if (Test-Path -LiteralPath $purgeReport) {
    try {
        foreach ($r in (Import-Csv -LiteralPath $purgeReport -ErrorAction Stop)) {
            if ($r.File) { $purge[[string]$r.File] = $r }
        }
    } catch {
        Write-Host ("  [警告] 清理报告无法读取：{0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
}
Write-Host "  清理记录 : $($purge.Count) 条" -ForegroundColor Gray

if ($SkipCopy) {
    Write-Host ''
    Write-Host '  [2/2] 已跳过回填阶段（-SkipCopy）' -ForegroundColor Gray
    Write-Host ''
    Release-DirLocks $dirLocks
    exit 0
}

# ---------------------------------------------------------------- 阶段 2：回填副本

Write-Host ''
Write-Host '--------------------------------------------------------------'
Write-Host '  [2/2] 把清理结果覆盖到同组其余副本'
Write-Host '--------------------------------------------------------------'

$copyCsv = Join-Path $OutDir 'dedupe_copy.csv'
$cols = @('GroupId', 'Keeper', 'Target', 'BytesBefore', 'BytesAfter', 'Status', 'Note')

$doneTargets = @{}
if ((Test-Path -LiteralPath $copyCsv) -and -not $Fresh) {
    try {
        foreach ($r in (Import-Csv -LiteralPath $copyCsv)) {
            if ($r.Target -and ($r.Status -in @('Copied', 'AlreadySame'))) { $doneTargets[[string]$r.Target] = $true }
        }
    } catch { }
    if ($doneTargets.Count -gt 0) {
        Write-Host "  续跑     : 已有 $($doneTargets.Count) 个副本处理过，跳过" -ForegroundColor Gray
    }
}
if ($Fresh -and (Test-Path -LiteralPath $copyCsv)) { Remove-Item -LiteralPath $copyCsv -Force -ErrorAction SilentlyContinue }

$needHeader = -not (Test-Path -LiteralPath $copyCsv)
$enc = New-Object System.Text.UTF8Encoding($needHeader)
$writer = New-Object System.IO.StreamWriter($copyCsv, (-not $needHeader), $enc)
$writer.AutoFlush = $true
if ($needHeader) {
    $writer.WriteLine((($cols | ForEach-Object { '"' + $_ + '"' }) -join ','))
}

$nGroup = 0
$nCopied = 0
$nSame = 0
$nSkip = 0
$nFail = 0
$bytesBefore = [long]0
$bytesAfter = [long]0
$skipReason = @{}
$keptBackups = New-Object System.Collections.ArrayList

foreach ($g in $groupIds) {
    $nGroup++
    $k = $keeperOf[$g]
    $src = [string]$k.File
    $origBytes = [long]$k.Bytes
    $groupHash = [string]$k.Hash
    $members = @($groups[$g] | ForEach-Object { [string]$_.File } | Where-Object { $_ -ne $src })

    # 先判断 keeper 是否真的被清理了
    $pr = $null
    if ($purge.ContainsKey($src)) { $pr = $purge[$src] }
    $ready = $false
    $why = ''
    $srcSize = [long]0
    $srcHash = $null

    if (-not $pr) { $why = 'keeper-not-processed' }
    elseif ($pr.Status -notin @('Success', 'Grew')) { $why = "keeper-$($pr.Status)" }
    elseif (-not (Test-Path -LiteralPath $src)) { $why = 'keeper-missing' }
    else {
        try {
            $srcSize = (Get-Item -LiteralPath $src -Force -ErrorAction Stop).Length
            if (-not (Test-DwgIntact $src)) { $why = 'keeper-damaged' }
            elseif ($srcSize -ge $origBytes) { $why = 'keeper-not-shrunk' }
            elseif ([string]$pr.SizeAfter -and ([long]$pr.SizeAfter -ne $srcSize)) { $why = 'keeper-changed-after-purge' }
            else {
                $srcHash = Get-FileSha256 $src
                if (-not $srcHash) { $why = 'keeper-unreadable' }
                else { $ready = $true }
            }
        } catch {
            $why = 'keeper-unreadable'
        }
    }

    if (-not $ready) {
        # keeper 没清理成功：同组副本内容一样，清理也不会成功，保持原样
        foreach ($m in $members) {
            if ($doneTargets.ContainsKey($m)) { continue }
            $nSkip++
            if (-not $skipReason.ContainsKey($why)) { $skipReason[$why] = 0 }
            $skipReason[$why]++
            Add-Row $writer $cols ([pscustomobject]@{
                    GroupId = $g; Keeper = $src; Target = $m
                    BytesBefore = $origBytes; BytesAfter = $origBytes
                    Status = 'Skipped'; Note = $why
                })
        }
        Write-Host ("  [{0}/{1}] {2,-8} 跳过：{3}" -f $nGroup, $groupIds.Count, $g, $why) -ForegroundColor DarkYellow
        continue
    }

    $gCopied = 0
    $gSkip = 0
    foreach ($m in $members) {
        if ($doneTargets.ContainsKey($m)) { continue }

        $before = [long]0
        $after = [long]0
        $status = ''
        $note = ''
        $bak = $null

        if (-not (Test-Path -LiteralPath $m)) {
            $status = 'Skipped'; $note = 'target-missing'
        } else {
            try {
                $mi = Get-Item -LiteralPath $m -Force -ErrorAction Stop
                $before = $mi.Length
                $after = $before
                if ($mi.PSIsContainer) {
                    $status = 'Skipped'; $note = 'target-is-folder'
                } else {
                    $targetHash = Get-FileSha256 $m
                    if (-not $targetHash) {
                        $status = 'Skipped'; $note = 'target-unreadable'
                    } elseif ($before -eq $srcSize -and $targetHash -eq $srcHash) {
                        $status = 'AlreadySame'
                    } elseif ($before -ne $origBytes) {
                        # 查重之后大小变了，不覆盖
                        $status = 'Skipped'; $note = "size-changed($before vs $origBytes)"
                    } elseif ($targetHash -ne $groupHash) {
                        # 大小没变但内容变了，也不能覆盖
                        $status = 'Skipped'; $note = 'content-changed'
                    } else {
                        $bak = $m + '.dedupebak'
                        $bakOk = $false
                        if (Test-Path -LiteralPath $bak) {
                            # 不覆盖上次中断留下的备份；只有确认它仍是原文件副本时才复用。
                            if (Test-SameFileContent $m $bak) { $bakOk = $true }
                            else { $status = 'Skipped'; $note = 'backup-exists-unknown' }
                        } else {
                            for ($t = 0; $t -lt 3; $t++) {
                                try {
                                    [System.IO.File]::Copy($m, $bak, $false)
                                    if (Test-SameFileContent $m $bak) { $bakOk = $true; break }
                                } catch {
                                    try { if (Test-Path -LiteralPath $bak) { [System.IO.File]::Delete($bak) } } catch { }
                                }
                                Start-Sleep -Milliseconds 400
                            }
                            if (-not $bakOk) {
                                try { if (Test-Path -LiteralPath $bak) { [System.IO.File]::Delete($bak) } } catch { }
                                $status = 'Failed'; $note = 'backup-failed'
                            }
                        }

                        if ($bakOk) {
                            try { (Get-Item -LiteralPath $bak -Force -ErrorAction Stop).Attributes = 'Hidden' } catch { }
                            $copied = $false
                            for ($t = 0; $t -lt 3; $t++) {
                                try {
                                    Copy-Item -LiteralPath $src -Destination $m -Force -ErrorAction Stop
                                    $copied = $true
                                    break
                                } catch { Start-Sleep -Milliseconds 500 }
                            }
                            try { $after = (Get-Item -LiteralPath $m -Force -ErrorAction Stop).Length } catch { $after = $before }

                            $copyHash = Get-FileSha256 $m
                            if ($copied -and $after -eq $srcSize -and $copyHash -eq $srcHash -and (Test-DwgIntact $m)) {
                                $status = 'Copied'
                                $deleted = $false
                                for ($t = 0; $t -lt 3; $t++) {
                                    try { [System.IO.File]::Delete($bak); $deleted = $true; break }
                                    catch { Start-Sleep -Milliseconds 300 }
                                }
                                if (-not $deleted) { $note = 'backup-left'; [void]$keptBackups.Add($bak) }
                            } else {
                                # 写坏了或校验不一致：从 .dedupebak 还原并逐字节校验
                                $restored = $false
                                for ($t = 0; $t -lt 3; $t++) {
                                    try {
                                        Copy-Item -LiteralPath $bak -Destination $m -Force -ErrorAction Stop
                                        if (Test-SameFileContent $m $bak) { $restored = $true; break }
                                    } catch { }
                                    Start-Sleep -Milliseconds 500
                                }
                                try { $after = (Get-Item -LiteralPath $m -Force -ErrorAction Stop).Length } catch { $after = $before }
                                if ($restored) {
                                    $status = 'CopyFailed'; $note = 'restored'
                                    $deleted = $false
                                    for ($t = 0; $t -lt 3; $t++) {
                                        try { [System.IO.File]::Delete($bak); $deleted = $true; break }
                                        catch { Start-Sleep -Milliseconds 300 }
                                    }
                                    if (-not $deleted) { [void]$keptBackups.Add($bak) }
                                } else {
                                    $status = 'CopyFailed'; $note = "BACKUP KEPT: $bak"
                                    [void]$keptBackups.Add($bak)
                                }
                            }
                        }
                    }
                }
            } catch {
                $status = 'Skipped'; $note = 'target-unreadable'
            }
        }

        switch ($status) {
            'Copied' { $nCopied++; $gCopied++; $bytesBefore += $before; $bytesAfter += $after }
            'AlreadySame' { $nSame++; $gSkip++ }
            'Skipped' {
                $nSkip++; $gSkip++
                if (-not $skipReason.ContainsKey($note)) { $skipReason[$note] = 0 }
                $skipReason[$note]++
            }
            'Failed' { $nFail++; $gSkip++ }
            'CopyFailed' { $nFail++; $gSkip++ }
        }

        Add-Row $writer $cols ([pscustomobject]@{
                GroupId = $g; Keeper = $src; Target = $m
                BytesBefore = $before; BytesAfter = $after
                Status = $status; Note = $note
            })
    }

    $tag = ''
    if ($gCopied -gt 0) { $tag = "覆盖 $gCopied 个" }
    if ($gSkip -gt 0) { $tag = ($tag + " 跳过 $gSkip 个").Trim() }
    if (-not $tag) { $tag = '已处理' }
    Write-Host ("  [{0}/{1}] {2,-8} {3,-22} {4}" -f $nGroup, $groupIds.Count, $g, $tag, (Split-Path -Leaf $src)) -ForegroundColor Green
}

$writer.Flush()
$writer.Close()
$writer = $null

# ---------------------------------------------------------------- 并入主报告
# 指定了 -PurgeOutDir 时（通常指向主清理任务的 OutDir），把回填过的副本也记进那份
# report.csv，状态写 Copied。这样主任务续跑时不会再对这些副本重复清理。
$merged = 0
if ($PurgeOutDir -and (Test-Path -LiteralPath $purgeReport) -and (Test-Path -LiteralPath $copyCsv)) {
    $seen = @{}
    try {
        foreach ($r in (Import-Csv -LiteralPath $purgeReport)) {
            if ($r.File) { $seen[[string]$r.File] = $true }
        }
    } catch { }
    $pending = @()
    try {
        foreach ($r in (Import-Csv -LiteralPath $copyCsv)) {
            if ($r.Status -notin @('Copied', 'AlreadySame')) { continue }
            if (-not $r.Target) { continue }
            if ($seen.ContainsKey([string]$r.Target)) { continue }
            $pending += $r
        }
    } catch { }

    if ($pending.Count -gt 0) {
        $rcols = @('File', 'SizeBefore', 'SizeAfter', 'Saved', 'SavedPct', 'Status', 'ExitCode', 'Seconds', 'Log')
        $renc = New-Object System.Text.UTF8Encoding($false)
        $rw = New-Object System.IO.StreamWriter($purgeReport, $true, $renc)
        $rw.AutoFlush = $true
        foreach ($r in $pending) {
            $b = [long]$r.BytesBefore
            $a = [long]$r.BytesAfter
            $sv = $b - $a
            $pc = 0
            if ($b -gt 0) { $pc = [math]::Round($sv * 100.0 / $b, 1) }
            Add-Row $rw $rcols ([pscustomobject]@{
                    File = [string]$r.Target; SizeBefore = $b; SizeAfter = $a
                    Saved = $sv; SavedPct = $pc; Status = 'Copied'
                    ExitCode = 0; Seconds = 0; Log = ''
                })
            $merged++
        }
        $rw.Flush()
        $rw.Close()
    }
    Write-Host ''
    Write-Host "  并入主报告 : $merged 条（副本记为 Copied，主任务续跑会自动跳过）" -ForegroundColor Cyan
}

# 主报告可能同时包含 keeper 和回填副本；把 total.txt 至少更新到去重后的记录数，
# 避免 Show_Progress 显示完成数超过总数。
if ((Test-Path -LiteralPath $purgeReport) -and (Test-Path -LiteralPath $copyCsv)) {
    try {
        $uniqueDone = @(Import-Csv -LiteralPath $purgeReport | ForEach-Object { [string]$_.File } | Where-Object { $_ } | Select-Object -Unique).Count
        $totalPath = Join-Path $purgeOut 'total.txt'
        $oldTotal = 0
        if (Test-Path -LiteralPath $totalPath) {
            [void][int]::TryParse((Get-Content -LiteralPath $totalPath -ErrorAction SilentlyContinue | Select-Object -First 1), [ref]$oldTotal)
        }
        if ($uniqueDone -gt $oldTotal) {
            Set-Content -LiteralPath $totalPath -Value $uniqueDone -Encoding ASCII
        }
    } catch { }
}

# ---------------------------------------------------------------- 汇总

$sw0.Stop()

Write-Host ''
Write-Host '=============================================================='
Write-Host '  汇总'
Write-Host '=============================================================='
Write-Host ("  重复分组   : {0}" -f $groupIds.Count)
Write-Host ("  已清理代表 : {0}" -f @($purge.Values | Where-Object { $_.Status -in @('Success', 'Grew') }).Count) -ForegroundColor Green
Write-Host ("  回填成功   : {0} 个副本" -f $nCopied) -ForegroundColor Green
Write-Host ("  本来就一致 : {0} 个" -f $nSame) -ForegroundColor Gray
Write-Host ("  跳过       : {0} 个" -f $nSkip) -ForegroundColor Yellow
Write-Host ("  失败       : {0} 个" -f $nFail) -ForegroundColor $(if ($nFail -gt 0) { 'Red' } else { 'Gray' })
if ($bytesBefore -gt 0) {
    $pct = [math]::Round(($bytesBefore - $bytesAfter) * 100.0 / $bytesBefore, 1)
    Write-Host ("  回填体积   : {0} -> {1}  (减少 {2}，{3}%)" -f (Format-Size $bytesBefore), (Format-Size $bytesAfter), (Format-Size ($bytesBefore - $bytesAfter)), $pct) -ForegroundColor Cyan
}
if ($skipReason.Count -gt 0) {
    Write-Host ''
    Write-Host '  跳过原因：' -ForegroundColor Gray
    foreach ($k in ($skipReason.Keys | Sort-Object)) {
        Write-Host ("    {0,-32} {1}" -f $k, $skipReason[$k]) -ForegroundColor Gray
    }
}
Write-Host ''
Write-Host ("  明细 : $copyCsv") -ForegroundColor Gray
Write-Host ("  耗时 : {0:N1} 分钟" -f $sw0.Elapsed.TotalMinutes) -ForegroundColor Gray
Write-Host ''

# 检查残留
$leftover = @(Get-ChildItem -Path $OutDir -Filter '*.dedupebak' -File -Recurse -Force -ErrorAction SilentlyContinue)
$leftover2 = @($keptBackups | Select-Object -Unique | ForEach-Object { Get-Item -LiteralPath $_ -Force -ErrorAction SilentlyContinue })
$allLeft = @($leftover + $leftover2 | Where-Object { $_ } | Select-Object -Unique FullName)
if ($allLeft.Count -gt 0) {
    Write-Host ("  [注意] 还有 {0} 个 .dedupebak 残留（原文件已保留；确认后再手工删除）：" -f $allLeft.Count) -ForegroundColor Yellow
    $allLeft | Select-Object -First 20 | ForEach-Object { Write-Host ("         " + $_.FullName) -ForegroundColor Yellow }
} else {
    Write-Host '  临时备份 : 已全部清理，无残留' -ForegroundColor Green
}
Write-Host ''
Release-DirLocks $dirLocks
