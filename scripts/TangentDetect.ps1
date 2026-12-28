# TangentDetect.ps1
# 探测本机安装的天正建筑（Tangent T20/T30）及其绑定的一份 AutoCAD 配置（profile）。
# 被 RecoverPurgeRunner.ps1 / RecoverPurgePrepare.ps1 dot-source。
# 返回候选列表（按优先级排序由 Resolve-TangentEngine 完成）：
#   Release / Product / Profile / ProfileKey / ProfilesKey / AcadExe / InstallDir / Template / AcaddocDir

function Get-TangentCandidates {
    $list = @()
    $roots = @(Get-ChildItem 'HKCU:\Software\Autodesk\AutoCAD' -ErrorAction SilentlyContinue | Sort-Object PSChildName -Descending)
    foreach ($root in $roots) {
        $rel = $root.PSChildName
        foreach ($prod in @(Get-ChildItem $root.PSPath -ErrorAction SilentlyContinue)) {
            $prodName = $prod.PSChildName
            # 该 AutoCAD 版本实际安装的 acad.exe
            $loc = ''
            foreach ($k in @(
                    "HKLM:\SOFTWARE\Autodesk\AutoCAD\$rel\$prodName",
                    "HKLM:\SOFTWARE\WOW6432Node\Autodesk\AutoCAD\$rel\$prodName",
                    "HKCU:\Software\Autodesk\AutoCAD\$rel\$prodName")) {
                if (Test-Path -LiteralPath $k) {
                    try { $loc = [string](Get-ItemProperty -LiteralPath $k -ErrorAction Stop).AcadLocation } catch { }
                    if ($loc) { break }
                }
            }
            $exe = ''
            if ($loc) {
                $cand = Join-Path $loc 'acad.exe'
                if (Test-Path -LiteralPath $cand) { $exe = $cand }
            }
            if (-not $exe) { continue }

            $profilesKey = "HKCU:\Software\Autodesk\AutoCAD\$rel\$prodName\Profiles"
            if (-not (Test-Path -LiteralPath $profilesKey)) { continue }
            foreach ($p in @(Get-ChildItem -LiteralPath $profilesKey -ErrorAction SilentlyContinue)) {
                $pname = $p.PSChildName
                $pkey = Join-Path $profilesKey $pname
                $gen = Join-Path $pkey 'General'
                $v = ''
                try { $v = [string](Get-ItemProperty -LiteralPath $gen -ErrorAction Stop).ACAD } catch { }
                if (-not $v) { continue }
                if ($pname -notmatch 'TArch' -and $v -notmatch '(?i)tangent') { continue }
                if ($v -notmatch '(?i)tangent') { continue }

                $instDir = ''
                $sysDir = ''
                foreach ($seg in @($v -split ';')) {
                    $s = $seg.Trim().TrimEnd('\')
                    if (-not $s) { continue }
                    if ($s -match '(?i)^(.*)\\sys\d+x64$') {
                        if (Test-Path -LiteralPath (Join-Path $s 'ACAD.DWT')) {
                            $sysDir = $s
                            $instDir = $Matches[1].TrimEnd('\')
                            break
                        }
                    }
                }
                if (-not $instDir) {
                    # 兜底：没有 sysNNx64 段时取第一条 tangent 路径
                    foreach ($seg in @($v -split ';')) {
                        $s = $seg.Trim().TrimEnd('\')
                        if (-not $s) { continue }
                        if ($s -match '(?i)^(.*\\tangent\\[^\\]+)') { $instDir = $Matches[1].TrimEnd('\'); break }
                    }
                }
                # 注册表里路径多为小写，用文件系统实际大小写规范化
                if ($instDir -and (Test-Path -LiteralPath $instDir)) { try { $instDir = (Get-Item -LiteralPath $instDir).FullName } catch { } }
                if ($sysDir -and (Test-Path -LiteralPath $sysDir)) { try { $sysDir = (Get-Item -LiteralPath $sysDir).FullName } catch { } }
                $tpl = ''
                if ($sysDir) { $tpl = Join-Path $sysDir 'ACAD.DWT' }
                if (-not $tpl -and $instDir -and (Test-Path -LiteralPath $instDir)) {
                    foreach ($d in @(Get-ChildItem -LiteralPath $instDir -Directory -Filter 'sys*x64' -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
                        $c = Join-Path $d.FullName 'ACAD.DWT'
                        if (Test-Path -LiteralPath $c) { $tpl = $c; break }
                    }
                }
                # T20/T30 用户支持目录（acaddoc.lsp 生效目录）：优先取 profile ACAD 里 ...\Tangent\<TArch>\sys 段
                $acc = ''
                foreach ($seg in @($v -split ';')) {
                    $s = $seg.Trim().TrimEnd('\')
                    if (-not $s) { continue }
                    if ($s -match '(?i)^(.*\\tangent\\[^\\]+\\sys)$') { $acc = $s; break }
                }
                if (-not $acc) {
                    $tangentBase = Join-Path $env:APPDATA 'Tangent'
                    $name = $pname
                    if (Test-Path -LiteralPath $tangentBase) {
                        $hit = @(Get-ChildItem -LiteralPath $tangentBase -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ieq $name }) | Select-Object -First 1
                        if ($hit) { $name = $hit.Name }
                    }
                    $acc = Join-Path (Join-Path $tangentBase $name) 'sys'
                }

                $list += [pscustomobject]@{
                    Release     = $rel
                    Product     = $prodName
                    Profile     = $pname
                    ProfileKey  = $pkey
                    ProfilesKey = $profilesKey
                    AcadExe     = $exe
                    InstallDir  = $instDir
                    Template    = $tpl
                    AcaddocDir  = $acc
                }
            }
        }
    }
    return $list
}

function Resolve-TangentEngine {
    param([string]$PreferDir = '')
    $c = @(Get-TangentCandidates)
    if ($PreferDir) {
        $want = $PreferDir.TrimEnd('\')
        $c = @($c | Where-Object { $_.InstallDir -and ($_.InstallDir.TrimEnd('\') -ieq $want) })
    }
    if ($c.Count -eq 0) { return $null }
    # 优先级：AutoCAD 2018（实测最快、兼容 AC1015） > T20 > 配置名
    $sorted = @($c | Sort-Object `
            @{Expression = { if ($_.Release -eq 'R22.0') { 0 } else { 1 } } }, `
            @{Expression = { if ($_.Profile -match 'TArch20') { 0 } else { 1 } } }, `
            @{Expression = { $_.Profile }})
    return $sorted[0]
}
