param(
  [string]$StateDir = (Join-Path $env:TEMP 'dwgpurge_recover\state'),
  [string]$LogDir   = (Join-Path $env:TEMP 'dwgpurge_recover\logs'),
  [int]$MaxNoDocSec = 420,
  [int]$IntervalSec = 15
)
# Watchdog for the RecoverPurge pipeline.
# If cur.txt has pointed at a drawing for more than MaxNoDocSec and no new AutoCAD
# command log containing "Drawing recovery" has appeared since then, RECOVER is hung
# before creating the document (no log, no window, CPU spinning). Kill acad so the
# runner records the idx as failed and moves on to the next chunk.

$watchLog = Join-Path $StateDir 'watchdog.log'
function WLog([string]$m) {
  $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
  [System.IO.File]::AppendAllText($watchLog, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
  Write-Host $line
}

$curFile = Join-Path $StateDir 'cur.txt'
$pidFile = Join-Path $StateDir 'acad.pid'
$checkedTicks = -1
WLog ("watchdog started: MaxNoDocSec=$MaxNoDocSec IntervalSec=$IntervalSec StateDir=$StateDir")

while ($true) {
  Start-Sleep -Seconds $IntervalSec
  try {
    if (-not [System.IO.File]::Exists($curFile)) { continue }
    if (-not [System.IO.File]::Exists($pidFile)) { continue }
    $pidParts = ([System.IO.File]::ReadAllText($pidFile)).Trim() -split '\|', 2
    $acadPid = 0
    $startedTicks = [long]0
    if ($pidParts.Count -ne 2 -or
        -not [int]::TryParse($pidParts[0], [ref]$acadPid) -or
        -not [long]::TryParse($pidParts[1], [ref]$startedTicks)) { continue }
    $proc = Get-Process -Id $acadPid -ErrorAction SilentlyContinue
    if (-not $proc -or $proc.ProcessName -ne 'acad') { $checkedTicks = -1; continue }
    if ($proc.StartTime.ToUniversalTime().Ticks -ne $startedTicks) { $checkedTicks = -1; continue }
    $curTime = [System.IO.File]::GetLastWriteTime($curFile)
    # cur.txt must have been written after this acad process started (ignore stale cur from previous chunk)
    if ($curTime -lt $proc.StartTime.AddSeconds(-2)) { continue }
    $age = ((Get-Date) - $curTime).TotalSeconds
    if ($age -lt $MaxNoDocSec) { continue }
    if ($checkedTicks -eq $curTime.Ticks) { continue }

    # look for the recovered document's own log: a log file CREATED at/after cur.txt
    # whose head says "Drawing recovery". (LastWriteTime is not usable: the previous
    # document's own recovery log gets touched again when rp-next starts the next step.)
    $found = $false
    foreach ($f in [System.IO.Directory]::GetFiles($LogDir, '*.log')) {
      $ct = [System.IO.File]::GetCreationTime($f)
      if ($ct -lt $curTime.AddSeconds(-3)) { continue }
      try {
        $fs = [System.IO.File]::Open($f, 'Open', 'Read', 'ReadWrite')
        $buf = New-Object byte[] 256
        $n = $fs.Read($buf, 0, 256)
        $fs.Close()
        $head = [System.Text.Encoding]::ASCII.GetString($buf, 0, $n)
        if ($head -match 'Drawing recovery') { $found = $true; break }
      } catch { }
    }
    if ($found) { $checkedTicks = $curTime.Ticks; continue }

    $cur = ''
    try { $cur = [System.IO.File]::ReadAllText($curFile).Trim() } catch { }
    $idx = '?'
    if ($cur -match '^(\d+)\|') { $idx = $Matches[1] }
    WLog ("STUCK idx=$idx no document log {0:N0}s after cur.txt ({1:HH:mm:ss}) -> killing acad pid {2}" -f $age, $curTime, $proc.Id)
    try { Stop-Process -Id $proc.Id -Force -Confirm:$false } catch { WLog ("kill failed: " + $_.Exception.Message) }
    $checkedTicks = $curTime.Ticks
    Start-Sleep -Seconds 30
  } catch {
    WLog ("watchdog error: " + $_.Exception.Message)
  }
}

