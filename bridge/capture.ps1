# Screen-captures the top-left corner of the WoW client window and decodes the
# WoWAI pixel strip (see Codec.lua in the addon). Prints one JSON line per
# new message to stdout. Started by bridge.js; can also be run by hand.
#
#   capture.ps1 -TestImage strip.png    decode a PNG once and exit (used by tests)
#   capture.ps1 -Probe out.png          save what the capture sees once, say what it decoded, exit
#   capture.ps1 -ExitWhenStdinCloses    exit once whoever started it closes stdin (the bridge
#                                       under WSL: a killed bridge must not leave it running)

param(
  [int]$Cell = 4,
  [int]$Cells = 200,
  [int]$MaxRows = 48,
  [int]$IntervalMs = 250,
  [string]$ProcessName = "Wow",
  [string]$ClientFolder = "",
  [string]$TestImage = "",
  [string]$Probe = "",
  [switch]$ExitWhenStdinCloses
)

$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class CapWin {
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref POINT p);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
}
"@
[void][CapWin]::SetProcessDPIAware()

function Emit($obj) {
  [Console]::Out.WriteLine((ConvertTo-Json -Compress -InputObject $obj))
  [Console]::Out.Flush()
}

# Each channel is either fully on or off, so anything past mid-grey counts as on.
function CellValue($bmp, [int]$c, [int]$r) {
  $px = $bmp.GetPixel($c * $Cell + [int]($Cell / 2), $r * $Cell + [int]($Cell / 2))
  $v = 0
  if ($px.R -ge 128) { $v += 4 }
  if ($px.G -ge 128) { $v += 2 }
  if ($px.B -ge 128) { $v += 1 }
  return $v
}

function Decode($bmp) {
  $acc = 0; $nbits = 0
  $bytes = New-Object System.Collections.Generic.List[int]
  $needed = 6
  $total = $Cells * $MaxRows
  for ($i = 0; $i -lt $total; $i++) {
    $c = $i % $Cells
    $r = [int][Math]::Floor($i / $Cells)
    $v = CellValue $bmp $c $r
    $acc = ($acc -shl 3) -bor $v
    $nbits += 3
    while ($nbits -ge 8) {
      $b = ($acc -shr ($nbits - 8)) -band 0xFF
      $bytes.Add($b)
      $nbits -= 8
      $acc = $acc -band ((1 -shl $nbits) - 1)
      if ($bytes.Count -eq 2) {
        if ($bytes[0] -ne 0xC7 -or $bytes[1] -ne 0x1A) { return $null }
      }
      if ($bytes.Count -eq 6) {
        $len = ($bytes[4] * 256) + $bytes[5]
        $needed = 8 + $len
        if ($needed -gt [int]($total * 3 / 8)) { return @{ error = "length" } }
      }
      if ($bytes.Count -ge $needed) { break }
    }
    if ($bytes.Count -ge $needed) { break }
  }
  if ($bytes.Count -lt $needed) { return @{ error = "truncated" } }
  $len = ($bytes[4] * 256) + $bytes[5]
  $s1 = 0; $s2 = 0
  for ($k = 2; $k -lt (6 + $len); $k++) {
    $s1 = ($s1 + $bytes[$k]) % 255
    $s2 = ($s2 + $s1) % 255
  }
  if ($bytes[6 + $len] -ne $s1 -or $bytes[7 + $len] -ne $s2) { return @{ error = "checksum" } }
  $payload = New-Object byte[] $len
  for ($k = 0; $k -lt $len; $k++) { $payload[$k] = [byte]$bytes[6 + $k] }
  return @{ id = (($bytes[2] * 256) + $bytes[3]); text = [Text.Encoding]::UTF8.GetString($payload) }
}

if ($TestImage -ne "") {
  $bmp = [System.Drawing.Bitmap]::FromFile($TestImage)
  $msg = Decode $bmp
  $bmp.Dispose()
  if ($msg) { Emit $msg } else { Emit @{ error = "no valid strip in image" } }
  exit 0
}

function FindGame {
  # Retail's exe is also Wow.exe: skip a game running from another client folder.
  Get-Process $ProcessName -ErrorAction SilentlyContinue | Where-Object {
    $_.MainWindowHandle -ne 0 -and (-not $ClientFolder -or -not $_.Path -or (Split-Path -Leaf (Split-Path -Parent $_.Path)) -eq $ClientFolder)
  } | Select-Object -First 1
}

# The strip's corner of the game window's client area, or $null.
function Grab($proc, [int]$w, [int]$h) {
  $hwnd = $proc.MainWindowHandle
  if ([CapWin]::IsIconic($hwnd)) { return $null }
  $pt = New-Object CapWin+POINT
  [void][CapWin]::ClientToScreen($hwnd, [ref]$pt)
  $bmp = New-Object System.Drawing.Bitmap $w, $h
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  try { $g.CopyFromScreen($pt.X, $pt.Y, 0, 0, $bmp.Size) } catch { $g.Dispose(); $bmp.Dispose(); return $null }
  $g.Dispose()
  return $bmp
}

if ($Probe -ne "") {
  $proc = FindGame
  if (-not $proc) { Emit @{ error = "no $ProcessName window found$(if ($ClientFolder) { " in $ClientFolder" })" }; exit 1 }
  $bmp = Grab $proc ($Cells * $Cell) ($MaxRows * $Cell)
  if (-not $bmp) { Emit @{ error = "capture failed (is the game minimized?)" }; exit 1 }
  $bmp.Save($Probe, [System.Drawing.Imaging.ImageFormat]::Png)
  $msg = Decode $bmp
  Emit @{ info = "saved $($bmp.Width)x$($bmp.Height) of '$($proc.MainWindowTitle)' to $Probe"; strip = $msg }
  $bmp.Dispose()
  exit 0
}

# A read on stdin completes with 0 bytes once the other end is closed.
$stdinTask = $null
if ($ExitWhenStdinCloses) {
  $stdinStream = [Console]::OpenStandardInput()
  $stdinBuf = New-Object byte[] 256
  $stdinTask = $stdinStream.ReadAsync($stdinBuf, 0, $stdinBuf.Length)
}
function StdinClosed {
  if (-not $script:stdinTask -or -not $script:stdinTask.IsCompleted) { return $false }
  if ($script:stdinTask.IsFaulted -or $script:stdinTask.Result -eq 0) { return $true }
  $script:stdinTask = $stdinStream.ReadAsync($stdinBuf, 0, $stdinBuf.Length)
  return $false
}

$lastId = -1
$lastWarn = [DateTime]::MinValue
$proc = $null
$w = $Cells * $Cell
$h = $MaxRows * $Cell
while ($true) {
  if (StdinClosed) { exit 0 }
  if (-not $proc -or $proc.HasExited) {
    $proc = FindGame
    if (-not $proc) {
      Emit @{ info = "waiting for $ProcessName window$(if ($ClientFolder) { " in $ClientFolder" })" }
      Start-Sleep -Seconds 3
      continue
    }
    Emit @{ info = "attached to '$($proc.MainWindowTitle)' (pid $($proc.Id))" }
  }
  $bmp = Grab $proc $w $h
  if (-not $bmp) { Start-Sleep -Milliseconds 1000; continue }
  $msg = Decode $bmp
  if ($msg -and $msg.error) {
    # Magic matched but the frame didn't validate: say so, at most every 5 s.
    if (([DateTime]::Now - $lastWarn).TotalSeconds -ge 5) {
      $lastWarn = [DateTime]::Now
      Emit @{ warn = "strip seen but rejected: $($msg.error)" }
    }
  } elseif ($msg) {
    $key = "$($msg.id):$($msg.text)"
    if ($key -ne $lastId) {
      $lastId = $key
      Emit $msg
    }
  }
  $bmp.Dispose()
  Start-Sleep -Milliseconds $IntervalMs
}
