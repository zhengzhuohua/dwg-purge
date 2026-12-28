param(
  [Parameter(Mandatory=$true)][string]$ListFile,
  [string]$StateDir = (Join-Path $env:TEMP 'dwgpurge_recover\state'),
  [string]$LogDir   = (Join-Path $env:TEMP 'dwgpurge_recover\logs'),
  [string]$BackupDir = '',
  [int]$ChunkSize = 8,
  [double]$ChunkMaxMB = 0,
  [int]$StallSec = 480,
  [int]$HardSec = 0,
  [int]$Limit = 0,
  [int]$MaxChunks = 0,
  [string]$LspPath = '',
  [string]$Starter = '',
  [string]$AcadExe = '',
  [string]$AcadRegKey = '',
  [string]$AcadExtraArgs = '',
  [switch]$CompatRunAsInvoker,
  [switch]$AllowRunningAcad,
  [switch]$NativePurge,
  [ValidateSet('Auto', 'Default', 'Tangent')][string]$AcadMode = 'Auto',
  [string]$TangentDir = '',
  [switch]$DetectOnly
)

$ErrorActionPreference = 'Stop'
if (-not $LspPath) { $LspPath = Join-Path $PSScriptRoot 'RecoverPurge.lsp' }
if (-not $BackupDir) { $BackupDir = Join-Path (Split-Path -Parent $StateDir) 'backup' }
if ($HardSec -le 0) { $HardSec = $ChunkSize * 3600 + 600 }
if (-not $Starter) { $Starter = Join-Path $StateDir 'starter.dwg' }

# ---- locate acad.exe and the profile key that stores the support search path ----
function Resolve-AcadExe([string]$explicit) {
  if ($explicit) {
    if (Test-Path -LiteralPath $explicit) { return $explicit }
    throw ("acad.exe not found: " + $explicit)
  }
  $c = @()
  foreach ($rel in @(Get-ChildItem 'HKLM:\SOFTWARE\Autodesk\AutoCAD' -ErrorAction SilentlyContinue)) {
    foreach ($prod in @(Get-ChildItem $rel.PSPath -ErrorAction SilentlyContinue)) {
      try {
        $loc = (Get-ItemProperty -LiteralPath $prod.PSPath -ErrorAction Stop).AcadLocation
        if ($loc) { $exe = Join-Path $loc 'acad.exe'; if (Test-Path -LiteralPath $exe) { $c += $exe } }
      } catch { }
    }
  }
  if ($c.Count -eq 0) {
    foreach ($d in @(Get-ChildItem 'C:\Program Files\Autodesk' -Directory -Filter 'AutoCAD 20*' -ErrorAction SilentlyContinue)) {
      $exe = Join-Path $d.FullName 'acad.exe'; if (Test-Path -LiteralPath $exe) { $c += $exe }
    }
  }
  if ($c.Count -eq 0) { throw 'acad.exe not found. Pass -AcadExe <full path to acad.exe>.' }
  return (@($c | Sort-Object -Descending | Select-Object -Unique))[0]
}

function Resolve-AcadProfileKey([string]$explicit) {
  if ($explicit) {
    if (Test-Path -LiteralPath $explicit) { return $explicit }
    throw ("AutoCAD profile key not found: " + $explicit)
  }
  foreach ($rel in @(Get-ChildItem 'HKCU:\Software\Autodesk\AutoCAD' -ErrorAction SilentlyContinue | Sort-Object PSChildName -Descending)) {
    foreach ($prod in @(Get-ChildItem $rel.PSPath -ErrorAction SilentlyContinue)) {
      foreach ($prof in @(Get-ChildItem ($prod.PSPath + '\Profiles') -ErrorAction SilentlyContinue)) {
        $gen = $prof.PSPath + '\General'
        if (Test-Path -LiteralPath $gen) {
          $v = $null
          try { $v = (Get-ItemProperty -LiteralPath $gen -ErrorAction Stop).ACAD } catch { }
          if ($null -ne $v) { return $gen }
        }
      }
    }
  }
  throw 'AutoCAD profile General key (with ACAD value) not found. Pass -AcadRegKey <HKCU path>.'
}

# ---- engine selection: prefer Tangent (天正建筑 T20/T30) when installed ----
$tangentLib = Join-Path $PSScriptRoot 'TangentDetect.ps1'
if (Test-Path -LiteralPath $tangentLib) { . $tangentLib }
$tangent = $null
$tangentCloneName = ''
$tangentCloneKey = ''
$engineMode = 'Default'
if ($AcadMode -eq 'Tangent' -and ($AcadExe -or $AcadRegKey)) {
  throw '-AcadMode Tangent cannot be combined with -AcadExe / -AcadRegKey.'
}
if ($AcadMode -ne 'Default' -and -not $AcadExe -and -not $AcadRegKey -and (Get-Command Resolve-TangentEngine -ErrorAction SilentlyContinue)) {
  $tangent = Resolve-TangentEngine -PreferDir $TangentDir
  if ($AcadMode -eq 'Tangent' -and -not $tangent) {
    throw 'Tangent (天正建筑) + a matching AutoCAD install was not found. Pass -AcadMode Default to use the default AutoCAD instead.'
  }
}
if ($tangent) {
  $engineMode = 'Tangent'
  $acad = $tangent.AcadExe
  $tangentCloneName = $tangent.Profile + '_RP'
  $tangentCloneKey = Join-Path $tangent.ProfilesKey $tangentCloneName
  $script:acadReg = Join-Path $tangentCloneKey 'General'   # cloned for real after the DetectOnly block
  # Tangent mode always runs a cloned profile -> safe to run alongside the user's own T20 window,
  # needs __COMPAT_LAYER=RunAsInvoker (2018 acad.exe carries a RUNASADMIN compat flag) and native -PURGE
  # (the 2018 Tangent session does not load the Drawing Purge plugin).
  $AllowRunningAcad = $true
  $CompatRunAsInvoker = $true
  $NativePurge = $true
  $pArg = '/p "' + $tangentCloneName + '"'
  if ($AcadExtraArgs -notmatch [regex]::Escape($pArg)) {
    if ($AcadExtraArgs) { $AcadExtraArgs = $AcadExtraArgs + ' ' + $pArg } else { $AcadExtraArgs = $pArg }
  }
} else {
  $acad = Resolve-AcadExe $AcadExe
  $script:acadReg = Resolve-AcadProfileKey $AcadRegKey
}

if ($DetectOnly) {
  Write-Output ("mode      = " + $engineMode + "  (-AcadMode " + $AcadMode + ")")
  if ($tangent) {
    Write-Output ("tangent   = " + $tangent.Profile + " @ " + $tangent.AcadExe + "  install=" + $tangent.InstallDir)
    Write-Output ("tangentSys= " + $tangent.AcaddocDir + "  (acaddoc.lsp injected here during the run)")
    Write-Output ("clone     = " + $tangentCloneKey + "  (copied from " + $tangent.Profile + ", removed after run)")
    Write-Output ("acadArgs  = " + $AcadExtraArgs)
    Write-Output ("native    = " + $NativePurge + "  compatRunAsInvoker=" + $CompatRunAsInvoker + "  allowRunningAcad=" + $AllowRunningAcad)
  }
  Write-Output ("acadExe   = " + $acad + "  (exists=" + (Test-Path -LiteralPath $acad) + ")")
  Write-Output ("acadReg   = " + $script:acadReg)
  Write-Output ("starter   = " + $Starter + "  (exists=" + (Test-Path -LiteralPath $Starter) + ")")
  Write-Output ("lsp       = " + $LspPath + "  (exists=" + (Test-Path -LiteralPath $LspPath) + ")")
  Write-Output ("stateDir  = " + $StateDir)
  Write-Output ("logDir    = " + $LogDir)
  Write-Output ("backupDir = " + $BackupDir)
  exit 0
}

if (-not (Test-Path -LiteralPath $Starter)) { throw ("Starter drawing missing: " + $Starter + "  (run RecoverPurgePrepare.ps1 first, or pass -Starter)") }
if (-not (Test-Path -LiteralPath $LspPath)) { throw ("LSP missing: " + $LspPath) }
if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
if ($BackupDir -and -not (Test-Path -LiteralPath $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null }

$doneFile   = Join-Path $StateDir 'done.csv'
$failedFile = Join-Path $StateDir 'failed.csv'
$ledgerFile = Join-Path $StateDir 'ledger.csv'
$chunkFile  = Join-Path $StateDir 'chunk.txt'
$bootFile   = Join-Path $StateDir 'boot.scr'
$markFile   = Join-Path $StateDir 'chunk.done'
$runnerLog  = Join-Path $StateDir 'runner.log'
$utf8 = New-Object System.Text.UTF8Encoding($false)

# AutoCAD profile support-file search path (needed so acaddoc.lsp in StateDir is found);
# $script:acadReg was resolved above.
$origSupportFile = Join-Path $StateDir 'acad_support_orig.txt'

function Write-Log([string]$msg) {
  $line = ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg)
  [System.IO.File]::AppendAllText($runnerLog, $line + "`r`n", $utf8)
  Write-Host $line
}

# .NET delete: bypasses any PowerShell Remove-Item wrapper/limit in the host
function Del-File([string]$p) {
  try {
    if ([System.IO.File]::Exists($p)) {
      [System.IO.File]::SetAttributes($p, [System.IO.FileAttributes]::Normal)
      [System.IO.File]::Delete($p)
    }
  } catch { }
}

function Restore-AcadSupport {
  if (Test-Path -LiteralPath $origSupportFile) {
    $orig = [System.IO.File]::ReadAllText($origSupportFile, $utf8)
    if (Test-Path -LiteralPath $script:acadReg) {
      Set-ItemProperty -LiteralPath $script:acadReg -Name 'ACAD' -Value $orig
    }
    Del-File $origSupportFile
    Write-Log 'support path restored'
  }
}

function Add-AcadSupport([string]$dir) {
  if (-not (Test-Path -LiteralPath $script:acadReg)) { throw ("AutoCAD profile key not found: " + $script:acadReg) }
  if (Test-Path -LiteralPath $origSupportFile) {
    $orig = [System.IO.File]::ReadAllText($origSupportFile, $utf8)
  } else {
    $orig = (Get-ItemProperty -LiteralPath $script:acadReg).ACAD
    [System.IO.File]::WriteAllText($origSupportFile, $orig, $utf8)
  }
  $fwd = $dir.Replace('\', '/')
  $new = $orig
  if (-not $new.EndsWith(';' + $fwd)) { $new = $orig + ';' + $fwd }
  Set-ItemProperty -LiteralPath $script:acadReg -Name 'ACAD' -Value $new
}

# Tangent mode resets the profile ACAD support path on startup, so acaddoc.lsp is also
# injected into %APPDATA%\Tangent\<TArch>\sys for the duration of the run and restored afterwards.
$tangentInjectMarker = Join-Path $StateDir 'tangent_acaddoc_marker.txt'

function Restore-TangentInject {
  if (-not (Test-Path -LiteralPath $tangentInjectMarker)) { return }
  try {
    $lines = @([System.IO.File]::ReadAllLines($tangentInjectMarker, $utf8))
    if ($lines.Count -ge 2) {
      $tgt = $lines[0]; $how = $lines[1]
      if ($how -eq 'backup' -and (Test-Path -LiteralPath ($tangentInjectMarker + '.orig'))) {
        Copy-Item -LiteralPath ($tangentInjectMarker + '.orig') -Destination $tgt -Force
      } elseif (Test-Path -LiteralPath $tgt) {
        Del-File $tgt
      }
    }
  } catch { }
  Del-File $tangentInjectMarker
  Del-File ($tangentInjectMarker + '.orig')
}

function Set-TangentInject([string]$dir, [string]$srcAcaddoc) {
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
  $tgt = Join-Path $dir 'acaddoc.lsp'
  $how = 'created'
  if (Test-Path -LiteralPath $tgt) {
    Copy-Item -LiteralPath $tgt -Destination ($tangentInjectMarker + '.orig') -Force
    $how = 'backup'
  }
  [System.IO.File]::WriteAllLines($tangentInjectMarker, @($tgt, $how), $utf8)
  Copy-Item -LiteralPath $srcAcaddoc -Destination $tgt -Force
}

# ---- short path helper (ASCII only) ----
$cs = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class RpShort {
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
if (-not ('RpShort' -as [type])) { Add-Type -TypeDefinition $cs }

function Read-Done {
  $h = @{}
  if (Test-Path -LiteralPath $doneFile) {
    try {
      $fs = [System.IO.File]::Open($doneFile, 'Open', 'Read', 'ReadWrite')
      $sr = New-Object System.IO.StreamReader($fs)
      $txt = $sr.ReadToEnd(); $sr.Close(); $fs.Close()
      foreach ($l in ($txt -split "`r?`n")) {
        if ($l -match '^(\d+)\|(\d+)$') { $h[[int]$Matches[1]] = [long]$Matches[2] }
      }
    } catch { }
  }
  return $h
}

function Read-Failed {
  $h = @{}
  if (Test-Path -LiteralPath $failedFile) {
    foreach ($l in [System.IO.File]::ReadAllLines($failedFile, $utf8)) {
      if ($l -match '^(\d+)\|') { $h[[int]$Matches[1]] = $l }
    }
  }
  return $h
}

function Cleanup-Locks([string]$dwgPath) {
  try {
    $d = Split-Path -Parent $dwgPath
    $b = [System.IO.Path]::GetFileNameWithoutExtension($dwgPath)
    foreach ($ext in @('.dwl', '.dwl2')) {
      $lp = Join-Path $d ($b + $ext)
      Del-File $lp
    }
  } catch { }
}

# ---- preflight ----
if (-not $AllowRunningAcad -and @(Get-Process -Name acad -ErrorAction SilentlyContinue).Count -gt 0) { throw 'acad.exe is already running; close it first.' }
if (-not (Test-Path -LiteralPath $ledgerFile)) {
  [System.IO.File]::WriteAllText($ledgerFile, "idx,status,before,after,seconds,path`r`n", $utf8)
}
$acadDocSrc = Join-Path $PSScriptRoot 'RecoverPurgeAcadDoc.lsp'
if (-not (Test-Path -LiteralPath $acadDocSrc)) { throw ("Missing " + $acadDocSrc) }
Copy-Item -LiteralPath $acadDocSrc -Destination (Join-Path $StateDir 'acaddoc.lsp') -Force

Restore-TangentInject   # clean leftovers of a previous crashed run
if ($tangent) {
  # fresh clone of the Tangent profile each run; the user's own profile is never modified
  if (Test-Path -LiteralPath $tangentCloneKey) { Remove-Item -LiteralPath $tangentCloneKey -Recurse -Force }
  Copy-Item -LiteralPath $tangent.ProfileKey -Destination $tangentCloneKey -Recurse -Force
  Write-Log ("engine=tangent profile=" + $tangent.Profile + " clone=" + $tangentCloneName + " acad=" + $tangent.AcadExe + " nativePurge=" + $NativePurge + " runAsInvoker=" + $CompatRunAsInvoker + " allowRunningAcad=" + $AllowRunningAcad)
  Set-TangentInject $tangent.AcaddocDir (Join-Path $StateDir 'acaddoc.lsp')
  Write-Log ("acaddoc injected: " + (Join-Path $tangent.AcaddocDir 'acaddoc.lsp'))
} else {
  Write-Log ("engine=default acad=" + $acad)
}

$paths = @([System.IO.File]::ReadAllLines($ListFile, [System.Text.Encoding]::UTF8) | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
$total = $paths.Count
# sizes for adaptive chunking (ChunkMaxMB); -1 when the file is missing/unreadable
$sizes = New-Object 'long[]' $total
for ($i = 0; $i -lt $total; $i++) {
  try { $sizes[$i] = (Get-Item -LiteralPath $paths[$i] -ErrorAction Stop).Length } catch { $sizes[$i] = -1 }
}
Write-Log ("list=" + $ListFile + " total=" + $total + " chunk=" + $ChunkSize + " chunkMaxMB=" + $ChunkMaxMB + " stall=" + $StallSec + "s hard=" + $HardSec + "s backup=" + $BackupDir)

Restore-AcadSupport   # recover from a previous interrupted run
Add-AcadSupport $StateDir
Write-Log ("support path appended: " + $StateDir.Replace('\', '/'))

$processedThisRun = 0
$chunkNo = 0

try {
  while ($true) {
    $done = Read-Done
    $failed = Read-Failed
    $pending = New-Object System.Collections.Generic.List[int]
    for ($i = 1; $i -le $total; $i++) {
      if (-not $done.ContainsKey($i) -and -not $failed.ContainsKey($i)) { $pending.Add($i) }
    }
    if ($pending.Count -eq 0) { Write-Log 'no pending files left.'; break }
    if ($Limit -gt 0 -and $processedThisRun -ge $Limit) { Write-Log ("limit reached: " + $processedThisRun); break }
    if ($MaxChunks -gt 0 -and $chunkNo -ge $MaxChunks) { Write-Log ("max chunks reached: " + $chunkNo); break }

    $take = $ChunkSize
    if ($Limit -gt 0) {
      $left = $Limit - $processedThisRun
      if ($left -lt $take) { $take = $left }
    }
    if ($take -gt $pending.Count) { $take = $pending.Count }
    if ($ChunkMaxMB -gt 0) {
      # adaptive chunking: never exceed ChunkSize drawings nor ChunkMaxMB of
      # original bytes (one drawing always fits, even if it alone is larger)
      $sel = New-Object System.Collections.Generic.List[int]
      $accMB = 0.0
      for ($j = 0; $j -lt $take; $j++) {
        $idxJ = $pending[$j]
        $mbJ = 0.0
        if ($sizes[$idxJ - 1] -gt 0) { $mbJ = $sizes[$idxJ - 1] / 1MB }
        if ($sel.Count -gt 0 -and ($accMB + $mbJ) -gt $ChunkMaxMB) { break }
        $sel.Add($idxJ)
        $accMB += $mbJ
      }
      $chunkIdx = @($sel)
    } else {
      $chunkIdx = @($pending.GetRange(0, $take))
    }
    $chunkNo++

    # build chunk entries with short paths and before sizes
    $entries = @()
    $skip = @{}
    foreach ($idx in $chunkIdx) {
      $p = $paths[$idx - 1]
      if (-not (Test-Path -LiteralPath $p)) {
        [System.IO.File]::AppendAllText($failedFile, ("{0}|Missing`r`n" -f $idx), $utf8)
        $skip[$idx] = $true
        Write-Log ("idx " + $idx + " MISSING: " + $p)
        continue
      }
      $sp = [RpShort]::Get($p)
      if (-not $sp -or ($sp -notmatch '^[\x20-\x7E]+$')) {
        [System.IO.File]::AppendAllText($failedFile, ("{0}|NoAsciiShortPath`r`n" -f $idx), $utf8)
        $skip[$idx] = $true
        Write-Log ("idx " + $idx + " NO ASCII SHORT PATH: " + $p + " -> [" + $sp + "]")
        continue
      }
      $before = (Get-Item -LiteralPath $p).Length
      $adtPath = [System.IO.Path]::ChangeExtension($p, '.adt')
      $entries += [pscustomobject]@{ Idx = $idx; Path = $p; Short = $sp.Replace('\', '/'); Before = [long]$before; Adt = $adtPath; AdtExisted = (Test-Path -LiteralPath $adtPath) }
    }
    if ($entries.Count -eq 0) { continue }

    # optional backup
    if ($BackupDir) {
      foreach ($e in $entries) {
        $bk = Join-Path $BackupDir ($e.Idx.ToString() + '.dwg')
        if (-not (Test-Path -LiteralPath $bk)) {
          try { Copy-Item -LiteralPath $e.Path -Destination $bk -Force }
          catch { Write-Log ("idx " + $e.Idx + " backup failed: " + $_.Exception.Message); [System.IO.File]::AppendAllText($failedFile, ("{0}|BackupFailed`r`n" -f $e.Idx), $utf8); $skip[$e.Idx] = $true }
        }
      }
      $entries = @($entries | Where-Object { -not $skip.ContainsKey($_.Idx) })
      if ($entries.Count -eq 0) { continue }
    }

    # write chunk list (ASCII) and boot script
    $cl = @()
    foreach ($e in $entries) { $cl += ("{0}|{1}" -f $e.Idx, $e.Short) }
    [System.IO.File]::WriteAllLines($chunkFile, $cl, [System.Text.Encoding]::ASCII)
    $lspFwd = $LspPath.Replace('\', '/')
    [System.IO.File]::WriteAllLines($bootFile, @(('(load "' + $lspFwd + '")'), '(c:RP-RUN)'), [System.Text.Encoding]::ASCII)

    foreach ($f in @('chunk.done', 'cur.txt')) {
      $p = Join-Path $StateDir $f
      Del-File $p
    }
    foreach ($pat in @('step_*.scr', 'work_*.scr')) {
      $old = @(Get-ChildItem -LiteralPath $StateDir -Filter $pat -ErrorAction SilentlyContinue)
      foreach ($o in $old) { Del-File $o.FullName }
    }
    foreach ($lk in @('starter.dwl', 'starter.dwl2')) {
      $lp = Join-Path (Split-Path -Parent $Starter) $lk
      Del-File $lp
    }

    $env:RP_CHUNK = $chunkFile.Replace('\', '/')
    $env:RP_DONE = $doneFile.Replace('\', '/')
    $env:RP_MARK = $markFile.Replace('\', '/')
    $env:RP_LOGDIR = $LogDir.Replace('\', '/')
    $env:RP_STATE = $StateDir.Replace('\', '/')
    $env:RP_LSP = $lspFwd
    $env:RP_ACTIVE = '1'
    if ($NativePurge) { $env:RP_PURGE_NATIVE = '1' } else { $env:RP_PURGE_NATIVE = '0' }

    $chunkMB = [math]::Round((($entries | ForEach-Object { [double]$_.Before }) | Measure-Object -Sum).Sum / 1MB, 1)
    Write-Log ("chunk " + $chunkNo + " start: idx " + (($entries | ForEach-Object { $_.Idx }) -join ',') + " size=" + $entries.Count + " (" + $chunkMB + "MB)")

    $doneBefore = (Read-Done).Count
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $acad
    $argLine = '"' + $Starter + '" /b "' + $bootFile + '"'
    if ($AcadExtraArgs) { $argLine = $AcadExtraArgs + ' ' + $argLine }
    $psi.Arguments = $argLine
    if ($CompatRunAsInvoker) { try { $psi.EnvironmentVariables['__COMPAT_LAYER'] = 'RunAsInvoker' } catch { } }
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $StateDir
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $proc.Start() | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $StateDir 'acad.pid'), ("{0}|{1}" -f $proc.Id, $proc.StartTime.ToUniversalTime().Ticks), $utf8)
    try { $proc.BeginOutputReadLine(); $proc.BeginErrorReadLine() } catch { }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $lastProgress = $sw.Elapsed.TotalSeconds
    $lastDoneTime = $sw.Elapsed.TotalSeconds
    $lastDoneCount = $doneBefore
    $lastLogWrite = [datetime]::MinValue
    $lastCpu = 0.0
    $lastDialogTry = -100.0
    $reason = 'marker'
    while ($true) {
      Start-Sleep -Seconds 3
      if (Test-Path -LiteralPath $markFile) { $reason = 'marker'; break }
      if ($proc.HasExited) { $reason = 'exited'; break }
      $dn = (Read-Done).Count
      if ($dn -gt $lastDoneCount) { $lastDoneCount = $dn; $lastProgress = $sw.Elapsed.TotalSeconds; $lastDoneTime = $sw.Elapsed.TotalSeconds }
      # activity heartbeat: newest AutoCAD command log write
      try {
        $newest = [datetime]::MinValue
        foreach ($lf in @(Get-ChildItem -LiteralPath $LogDir -Filter '*.log' -ErrorAction SilentlyContinue)) {
          if ($lf.LastWriteTime -gt $newest) { $newest = $lf.LastWriteTime }
        }
        if ($newest -gt $lastLogWrite) { $lastLogWrite = $newest; $lastProgress = $sw.Elapsed.TotalSeconds }
      } catch { }
      # activity heartbeat: process CPU time still advancing
      try {
        $cpu = $proc.TotalProcessorTime.TotalSeconds
        if ($cpu -gt ($lastCpu + 0.5)) { $lastCpu = $cpu; $lastProgress = $sw.Elapsed.TotalSeconds }
      } catch { }
      # idle for a while: try to dismiss known blocking modal dialogs
      if (($sw.Elapsed.TotalSeconds - $lastProgress) -gt 12 -and ($sw.Elapsed.TotalSeconds - $lastDialogTry) -gt 12) {
        $lastDialogTry = $sw.Elapsed.TotalSeconds
        try {
          $dout = @(& (Join-Path $PSScriptRoot 'RecoverPurgeDialogs.ps1') -AcadPid $proc.Id 2>&1)
          $dismissed = $false
          foreach ($dl in $dout) {
            $s = [string]$dl
            if ($s -match 'DISMISSED|UNKNOWN') { Write-Log ("  dialog: " + $s) }
            if ($s -match '^DISMISSED') { $dismissed = $true }
          }
          if ($dismissed) { $lastProgress = $sw.Elapsed.TotalSeconds }
        } catch { Write-Log ("  dialog helper error: " + $_.Exception.Message) }
      }
      if (($sw.Elapsed.TotalSeconds - $lastProgress) -gt $StallSec) { $reason = 'stall'; break }
      # hard timeout is per drawing: the clock resets every time a drawing completes
      if (($sw.Elapsed.TotalSeconds - $lastDoneTime) -gt $HardSec) { $reason = 'hardtimeout'; break }
    }
    $elapsed = [math]::Round($sw.Elapsed.TotalSeconds)
    if (-not $proc.HasExited -and $reason -eq 'marker') {
      # give AutoCAD a few seconds to quit gracefully (saves profile preferences)
      for ($w = 0; $w -lt 10; $w++) { Start-Sleep -Seconds 1; if ($proc.HasExited) { break } }
    }
    if (-not $proc.HasExited) { try { $proc.Kill() } catch { }; Start-Sleep -Seconds 2 }
    if (Test-Path -LiteralPath (Join-Path $StateDir 'acad.pid')) {
      try {
        if ([System.IO.File]::ReadAllText((Join-Path $StateDir 'acad.pid')).Trim() -like "$($proc.Id)|*") {
          Del-File (Join-Path $StateDir 'acad.pid')
        }
      } catch { }
    }
    foreach ($lk in @('starter.dwl', 'starter.dwl2')) {
      $lp = Join-Path (Split-Path -Parent $Starter) $lk
      Del-File $lp
    }

    $doneNow = Read-Done
    $okCount = 0
    $firstMissing = $true
    foreach ($e in $entries) {
      if ($doneNow.ContainsKey($e.Idx)) {
        $after = [long]$doneNow[$e.Idx]
        $st = 'SAME'
        if ($after -eq 0) { $st = 'MISSING' }
        elseif ($after -lt $e.Before) { $st = 'PURGED' }
        elseif ($after -gt $e.Before) { $st = 'GREW' }
        $line = ("{0},{1},{2},{3},{4},{5}`r`n" -f $e.Idx, $st, $e.Before, $after, $elapsed, $e.Path)
        [System.IO.File]::AppendAllText($ledgerFile, $line, $utf8)
        if ($st -eq 'PURGED' -or $st -eq 'GREW') {
          $okCount++
          if ($BackupDir) {
            $bk = Join-Path $BackupDir ($e.Idx.ToString() + '.dwg')
            Del-File $bk
          }
        }
        Write-Log ("  idx " + $e.Idx + " " + $st + " " + $e.Before + " -> " + $after)
      } elseif ($firstMissing) {
        $why = 'Timeout'
        if ($reason -eq 'exited') { $why = 'AcadExited' }
        [System.IO.File]::AppendAllText($failedFile, ("{0}|{1}`r`n" -f $e.Idx, $why), $utf8)
        Write-Log ("  idx " + $e.Idx + " FAILED " + $why + " (chunk reason=" + $reason + ", elapsed=" + $elapsed + "s)")
        $firstMissing = $false
        $processedThisRun++
      }
      Cleanup-Locks $e.Path
      if (-not $e.AdtExisted -and (Test-Path -LiteralPath $e.Adt)) {
        Del-File $e.Adt
      }
    }
    $processedThisRun += $okCount
    Write-Log ("chunk " + $chunkNo + " end: reason=" + $reason + " elapsed=" + $elapsed + "s ok=" + $okCount + "/" + $entries.Count)
  }
} finally {
  Restore-AcadSupport
  Restore-TangentInject
  if ($tangentCloneKey -and (Test-Path -LiteralPath $tangentCloneKey)) {
    try { Remove-Item -LiteralPath $tangentCloneKey -Recurse -Force } catch { }
    if ($tangent) { try { Write-Log 'tangent cleanup: acaddoc restored, clone profile removed' } catch { } }
  }
}

# ---- summary ----
$done = Read-Done
$failed = Read-Failed
Write-Log ("SUMMARY total=" + $total + " done=" + $done.Count + " failed=" + $failed.Count + " pending=" + ($total - $done.Count - $failed.Count))

