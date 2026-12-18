<#
.SYNOPSIS
    Check that this machine can run a Drawing Purge batch job.

.DESCRIPTION
    Locates accoreconsole.exe (ships with AutoCAD 2013+), the built-in native
    engine script, and optionally the Drawing Purge plugin DLL
    (AVVADwgPurge.bundle / AVVADwgPurge83.bundle under ApplicationPlugins).
    Emits JSON so the calling agent can decide what to do without parsing prose.

    Read-only. Touches nothing.

.PARAMETER AsObject
    Return the result object instead of JSON text.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File preflight.ps1
#>

[CmdletBinding()]
param(
    [switch]$AsObject
)

$ErrorActionPreference = 'Stop'

function Find-AccoreConsole {
    $found = @()
    $roots = @()
    if ($env:ProgramFiles) { $roots += (Join-Path $env:ProgramFiles 'Autodesk') }
    if (${env:ProgramFiles(x86)}) { $roots += (Join-Path ${env:ProgramFiles(x86)} 'Autodesk') }
    foreach ($r in $roots) {
        if (-not $r -or -not (Test-Path $r)) { continue }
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

function Get-PluginBases {
    $bases = @()
    if ($env:APPDATA)     { $bases += (Join-Path $env:APPDATA 'Autodesk\ApplicationPlugins') }
    if ($env:ProgramData) { $bases += (Join-Path $env:ProgramData 'Autodesk\ApplicationPlugins') }
    $repoRoot = Split-Path -Parent $PSScriptRoot
    if ($repoRoot)        { $bases += (Join-Path $repoRoot 'vendor') }
    $bases += $PSScriptRoot
    return $bases
}

$accore = Find-AccoreConsole
$bundles = @()
$dll = $null
$relNeeded = $null
$nativeScript = Join-Path $PSScriptRoot 'DwgPurgeNativeBatch.ps1'
$nativeReady = $false

foreach ($b in Get-PluginBases) {
    if (-not (Test-Path $b)) { continue }
    foreach ($d in (Get-ChildItem $b -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'AVVADwgPurge*' })) {
        $bundles += $d.FullName
    }
}

if ($accore) {
    $relNeeded = Get-ModuleRelPath $accore.Year
    if ($relNeeded) {
        foreach ($base in Get-PluginBases) {
            foreach ($name in @('AVVADwgPurge.bundle', 'AVVADwgPurge83.bundle')) {
                $p = Join-Path (Join-Path $base $name) $relNeeded
                if (Test-Path $p) { $dll = $p; break }
            }
            if ($dll) { break }
        }
    }
}

$pluginProblems = @()
if (-not $accore) {
    $pluginProblems += 'accoreconsole.exe not found. Install AutoCAD 2013 or later (the core console ships with it).'
} elseif (-not $relNeeded) {
    $pluginProblems += "AutoCAD $($accore.Year) is not supported by any known Drawing Purge module. Supported: 2012-2026."
}
if ($accore -and $relNeeded -and -not $dll) {
    $pluginProblems += "Drawing Purge plugin DLL for AutoCAD $($accore.Year) not found. Expected at <ApplicationPlugins>\AVVADwgPurge.bundle\$relNeeded . Run the MSI or copy the .bundle folders into %APPDATA%\Autodesk\ApplicationPlugins."
}

$nativeReady = ($null -ne $accore) -and (Test-Path -LiteralPath $nativeScript)
$pluginReady = [bool]($accore -and $relNeeded -and $dll)

$problems = @()
if (-not $accore) {
    $problems += 'accoreconsole.exe not found. Install AutoCAD 2013 or later (the core console ships with it).'
} elseif (-not $nativeReady -and -not $pluginReady) {
    $problems += "No purge engine is available. Restore scripts\DwgPurgeNativeBatch.ps1, or install a Drawing Purge module matching AutoCAD $($accore.Year)."
}

$result = [pscustomobject]@{
    ok               = ($problems.Count -eq 0)
    accoreconsole    = $(if ($accore) { $accore.Exe } else { $null })
    autocadYear      = $(if ($accore) { $accore.Year } else { 0 })
    defaultEngine    = $(if ($nativeReady) { 'Native' } elseif ($pluginReady) { 'Plugin' } else { $null })
    nativeReady      = $nativeReady
    nativeScript     = $nativeScript
    nativeOrphanedData = [bool]($accore -and $accore.Year -ge 2016)
    pluginReady      = $pluginReady
    pluginDll        = $dll
    moduleRelPath    = $relNeeded
    bundlesFound     = $bundles
    pluginBases      = (Get-PluginBases)
    pluginProblems   = $pluginProblems
    problems         = $problems
}

if ($AsObject) { return $result }
$result | ConvertTo-Json -Depth 4
