param([int]$AcadPid = 0)
# Dismiss known blocking AutoCAD modal dialogs for the given acad.exe process.
# Handles both standalone dialog windows and prompts nested inside the AutoCAD main frame
# (the Annotation Scale prompt is a child of the main window, not a top-level window).
# Annotation Scale prompt is answered with NO (keep the drawing's scale list untouched).
# Prints lines: "DISMISSED: <window title> | <action>" or "UNKNOWN: <window title>"
$ErrorActionPreference = 'SilentlyContinue'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$src = @'
using System;
using System.Runtime.InteropServices;
public static class RpWin {
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, UIntPtr e);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr h);
  public static void Click(int x, int y) {
    SetCursorPos(x, y); System.Threading.Thread.Sleep(120);
    mouse_event(2, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(50);
    mouse_event(4, 0, 0, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(150);
  }
  public static void BmClick(IntPtr h) {
    // standard Win32 button click, works even when the window is covered / not foreground
    PostMessage(h, 0x00F5, IntPtr.Zero, IntPtr.Zero); // BM_CLICK
  }
}
'@
if (-not ('RpWin' -as [type])) { Add-Type -TypeDefinition $src }

$auto = [System.Windows.Automation.AutomationElement]
$root = $auto::RootElement
$wins = $root.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)

function Get-AllDesc($w) {
  return @($w.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition))
}

function Click-Element($el) {
  try {
    $hw = $el.Current.NativeWindowHandle
    if ($hw -ne 0 -and [RpWin]::IsWindowEnabled([IntPtr]$hw)) {
      [RpWin]::BmClick([IntPtr]$hw)
      return 'bm_click'
    }
  } catch { }
  try {
    $ip = $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
    if ($ip) { $ip.Invoke(); return 'invoke' }
  } catch { }
  try {
    $r = $el.Current.BoundingRectangle
    if ($r.Width -gt 0 -and $r.Height -gt 0) {
      [RpWin]::Click([int]($r.X + $r.Width / 2), [int]($r.Y + $r.Height / 2))
      return 'mouse'
    }
  } catch { }
  return $null
}

function Find-ScalePrompt($desc) {
  foreach ($e in $desc) {
    try { if ($e.Current.Name -match 'large number of annotation scales') { return $true } } catch { }
  }
  return $false
}

function Handle-AnnotationScale($w, [string]$title, $desc) {
  $h = [IntPtr]$w.Current.NativeWindowHandle
  try { [RpWin]::ShowWindow($h, 5) | Out-Null; [RpWin]::BringWindowToTop($h) | Out-Null; [RpWin]::SetForegroundWindow($h) | Out-Null; Start-Sleep -Milliseconds 200 } catch { }

  # 0) narrow down to the dialog container (child window #32770 titled "Annotation Scale - ...") when present
  $scope = $desc
  $dlgEl = $null
  foreach ($e in $desc) {
    try {
      if ($e.Current.ControlType.ProgrammaticName -eq 'ControlType.Window' -and $e.Current.Name -match 'Annotation Scale|Large Number of Scales') { $dlgEl = $e }
    } catch { }
  }
  if ($dlgEl) { $scope = Get-AllDesc $dlgEl }

  # 1) tick "Always perform my current choice" (best effort)
  foreach ($e in $scope) {
    try {
      $nm = $e.Current.Name
      $ct = $e.Current.ControlType.ProgrammaticName
      if ($ct -eq 'ControlType.CheckBox' -and $nm -match 'Always|始终') {
        $tp = $e.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
        if ($tp -and $tp.Current.ToggleState -ne 'On') { $tp.Toggle() }
      }
    } catch { }
  }

  # 2) find the NO button ("否(N)" / "No")
  $no = $null
  $seen = @()
  foreach ($e in $scope) {
    try {
      $nm = $e.Current.Name
      if (-not $nm) { continue }
      if ($nm -match '\(N\)|^No$|^No\b|^否') { $no = $e }
      elseif ($nm -match '\(Y\)|^Yes$|^是' -and $seen -notcontains $nm) { $seen += $nm }
    } catch { }
  }
  if (-not $no) {
    Write-Output ("UNKNOWN: " + $title + " | Annotation Scale: No button not found (yes-like names: " + ($seen -join ',') + ")")
    return
  }

  # 3) click and verify the prompt is really gone; try alternative methods if it stays
  for ($attempt = 0; $attempt -lt 3; $attempt++) {
    $how = Click-Element $no
    Start-Sleep -Milliseconds 700
    $still = Find-ScalePrompt (Get-AllDesc $w)
    if (-not $still) { Write-Output ("DISMISSED: " + $title + " | Annotation Scale -> No (" + $how + ")"); return }
    Start-Sleep -Milliseconds 400
  }
  Write-Output ("UNKNOWN: " + $title + " | Annotation Scale: clicked No but prompt still present")
}

function Handle-Simple($w, [string]$title, $desc, [string]$label, [string]$btnRegex, [string]$actName) {
  $btn = $null
  foreach ($e in $desc) {
    try { if ($e.Current.Name -match $btnRegex) { $btn = $e; break } } catch { }
  }
  if ($btn) {
    $how = Click-Element $btn
    if ($how) { Write-Output ("DISMISSED: " + $title + " | " + $label + " -> " + $actName + " (" + $how + ")"); return }
  }
  Write-Output ("UNKNOWN: " + $title + " | " + $label + " button not found")
}

foreach ($w in $wins) {
  try {
    if ($AcadPid -gt 0 -and $w.Current.ProcessId -ne $AcadPid) { continue }
    $title = $w.Current.Name
    if (-not $title) { continue }

    # 1) standalone known dialogs (top-level windows)
    if ($title -like '*Annotation Scale*' -or $title -like '*Large Number of Scales*') {
      Handle-AnnotationScale $w $title (Get-AllDesc $w); continue
    }
    if ($title -like '*Proxy Information*') { Handle-Simple $w $title (Get-AllDesc $w) 'Proxy' '^OK$|^确定' 'OK'; continue }
    if ($title -like '*Missing SHX*') { Handle-Simple $w $title (Get-AllDesc $w) 'SHX' 'Ignore|忽略' 'Ignore'; continue }
    if ($title -like '*Drawing Recovery*') { Handle-Simple $w $title (Get-AllDesc $w) 'Recovery' '^Close$|^OK$|^Cancel$' 'Close'; continue }

    # 2) AutoCAD main frame / drawing window: look for embedded prompt content
    if ($title -like 'Autodesk AutoCAD*' -or $title -like '*.dwg') {
      $desc = Get-AllDesc $w
      $hasScale = $false; $hasProxy = $false; $hasShx = $false
      foreach ($e in $desc) {
        try {
          $nm = $e.Current.Name
          if (-not $nm) { continue }
          if ($nm -match 'large number of annotation scales') { $hasScale = $true }
          elseif ($nm -match 'Proxy Information') { $hasProxy = $true }
          elseif ($nm -match 'Missing SHX Files|Shape file.*not found') { $hasShx = $true }
        } catch { }
      }
      if ($hasScale) { Handle-AnnotationScale $w $title $desc; continue }
      if ($hasProxy) { Handle-Simple $w $title $desc 'Proxy' '^OK$|^确定' 'OK'; continue }
      if ($hasShx) { Handle-Simple $w $title $desc 'SHX' 'Ignore|忽略' 'Ignore'; continue }
      continue
    }
    Write-Output ("UNKNOWN: " + $title)
  } catch { }
}

