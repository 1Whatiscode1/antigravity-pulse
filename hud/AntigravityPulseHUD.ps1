#requires -Version 5.1
<#
.SYNOPSIS
  Antigravity Pulse — Minimalist Ring-Based Floating Top-Bar HUD for Windows.
.DESCRIPTION
  Docks a sleek translucent glass pill into the empty top bar of Google Antigravity App:
  - Context ring showing live context window usage & prompt cache hit rate
  - Concentric quota rings: outer ring = 5-hour limit, inner ring = weekly limit
  Automatically hides when Antigravity is not focused and never steals keyboard focus.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Ensure single instance
$mutexCreated = $false
$script:AppMutex = New-Object System.Threading.Mutex($true, 'Local\AntigravityPulseHUD_v1', [ref]$mutexCreated)
if (-not $mutexCreated) {
  exit 0
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Win32 interop for foreground tracking, DWM visible bounds, and non-activating overlay
Add-Type -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class PulseWin32 {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    public const int GWL_EXSTYLE = -20;
    public const int WS_EX_TOOLWINDOW = 0x00000080;
    public const int WS_EX_NOACTIVATE = 0x08000000;
    public const int DWMWA_EXTENDED_FRAME_BOUNDS = 9;
    public static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    public const uint SWP_NOSIZE = 0x0001;
    public const uint SWP_NOMOVE = 0x0002;
    public const uint SWP_NOACTIVATE = 0x0010;
    public const uint SWP_SHOWWINDOW = 0x0040;

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    public static void EnsureTopmost(IntPtr hWnd) {
        if (hWnd == IntPtr.Zero) return;
        SetWindowPos(hWnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("dwmapi.dll")]
    public static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out RECT pvAttribute, int cbAttribute);

    public static bool TryGetWindowBounds(IntPtr hWnd, out RECT rect) {
        int hr = DwmGetWindowAttribute(hWnd, DWMWA_EXTENDED_FRAME_BOUNDS, out rect, Marshal.SizeOf(typeof(RECT)));
        if (hr == 0 && (rect.Right - rect.Left) > 0 && (rect.Bottom - rect.Top) > 0) {
            return true;
        }
        return GetWindowRect(hWnd, out rect);
    }

    public static string GetProcessName(IntPtr hWnd) {
        try {
            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            if (pid == 0) return "";
            using (var proc = Process.GetProcessById((int)pid)) {
                return proc.ProcessName ?? "";
            }
        } catch {
            return "";
        }
    }

    public static string GetTitle(IntPtr hWnd) {
        var sb = new StringBuilder(256);
        GetWindowText(hWnd, sb, sb.Capacity);
        return sb.ToString();
    }
}
"@

# ---------------------------------------------------------------------------
# Preferences persistence (%APPDATA%\AntigravityPulse\prefs.json)
# ---------------------------------------------------------------------------
$script:ConfigDir = Join-Path $env:APPDATA 'AntigravityPulse'
$script:PrefsPath = Join-Path $script:ConfigDir 'prefs.json'
$script:StartupShortcut = Join-Path ([Environment]::GetFolderPath('Startup')) 'AntigravityPulse.lnk'

$script:Prefs = [ordered]@{
  onlyWhenAntigravityActive = $true
  customOffsetX             = $null
  customOffsetY             = $null
  dragUnlocked              = $false
}

# Active conversation tracking state
$script:PinnedConversationId = $null
$script:LastWindowTitle      = ''
$script:TitleToIdMap         = @{}
$script:IdToDisplayTitle     = @{}
$script:IdToLastViewSec      = @{}
$script:TitleMapFetchedAt    = [DateTime]::MinValue
$script:RecentConversations  = @()

function Unescape-PbtxtString([string]$raw) {
  if ([string]::IsNullOrEmpty($raw)) { return '' }
  # Decode protobuf octal UTF-8 escapes like \348\257\276 if present
  if ($raw -match '\\[0-7]{3}') {
    $bytes = New-Object System.Collections.Generic.List[byte]
    $i = 0
    while ($i -lt $raw.Length) {
      if ($raw[$i] -eq '\' -and ($i + 3) -lt $raw.Length -and $raw.Substring($i + 1, 3) -match '^[0-7]{3}$') {
        [void]$bytes.Add([Convert]::ToByte($raw.Substring($i + 1, 3), 8))
        $i += 4
      } elseif ($raw[$i] -eq '\' -and ($i + 1) -lt $raw.Length) {
        $next = $raw[$i + 1]
        $ch = switch ($next) { 'n' { "`n" } 't' { "`t" } 'r' { "`r" } default { [string]$next } }
        foreach ($b in [System.Text.Encoding]::UTF8.GetBytes($ch)) { [void]$bytes.Add($b) }
        $i += 2
      } else {
        foreach ($b in [System.Text.Encoding]::UTF8.GetBytes([string]$raw[$i])) { [void]$bytes.Add($b) }
        $i++
      }
    }
    return [System.Text.Encoding]::UTF8.GetString($bytes.ToArray())
  }
  return ($raw -replace '\\"', '"' -replace '\\\\', '\')
}

function Refresh-ConversationTitleMap([bool]$force = $false) {
  if (-not $force -and (([DateTime]::UtcNow - $script:TitleMapFetchedAt).TotalSeconds -lt 1.5)) {
    return
  }

  $map = @{}
  $idToTitle = @{}
  $idToView = @{}

  # Primary (100% local, zero env dependency): ~/.gemini/antigravity/annotations/<id>.pbtxt
  $annDir = Join-Path $env:USERPROFILE '.gemini\antigravity\annotations'
  if (Test-Path $annDir) {
    try {
      foreach ($file in [System.IO.Directory]::EnumerateFiles($annDir, '*.pbtxt')) {
        $cid = [System.IO.Path]::GetFileNameWithoutExtension($file)
        if (-not $cid) { continue }
        try {
          $content = [System.IO.File]::ReadAllText($file, [System.Text.Encoding]::UTF8)
          if ($content -match 'title\s*:\s*"((?:\\.|[^"\\])*)"') {
            $t = (Unescape-PbtxtString $Matches[1]).Trim()
            if ($t) {
              $idToTitle[$cid] = $t
              $k = $t.ToLowerInvariant()
              if (-not $map.ContainsKey($k)) { $map[$k] = $cid }
            }
          }
          if ($content -match 'last_user_view_time\s*:\s*\{[^}]*seconds\s*:\s*(\d+)') {
            $idToView[$cid] = [int64]$Matches[1]
          }
        } catch {}
      }
    } catch {}
  }

  $script:TitleToIdMap = $map
  $script:IdToDisplayTitle = $idToTitle
  $script:IdToLastViewSec = $idToView
  $script:TitleMapFetchedAt = [DateTime]::UtcNow
}

function Test-IsBlankViewTitle([string]$winTitle) {
  if ([string]::IsNullOrWhiteSpace($winTitle)) { return $true }
  $clean = ($winTitle -replace '\s*[-—|]\s*Antigravity.*$', '').Trim()
  if ([string]::IsNullOrWhiteSpace($clean)) { return $true }
  $blankTitles = @(
    'Antigravity', 'Google Antigravity', 'New Conversation', '新建对话',
    'Settings', '设置', 'Plugins', '插件', 'Customizations', 'Pulse',
    'Automations', '自动化', 'Scheduled Tasks', 'Projects', '项目'
  )
  return ($blankTitles -contains $clean)
}

function Match-TitleKey([string]$key) {
  if ($script:TitleToIdMap.ContainsKey($key)) {
    return $script:TitleToIdMap[$key]
  }
  # Prefix / contains match for truncated titles (e.g. "Antigravity Extension Dev")
  $bestId = $null
  $bestView = -1
  foreach ($k in $script:TitleToIdMap.Keys) {
    if ($k.StartsWith($key) -or ($k.Length -ge 3 -and $key.StartsWith($k))) {
      $cid = $script:TitleToIdMap[$k]
      $v = if ($script:IdToLastViewSec.ContainsKey($cid)) { [int64]$script:IdToLastViewSec[$cid] } else { 0 }
      if ($v -ge $bestView) {
        $bestView = $v
        $bestId = $cid
      }
    }
  }
  return $bestId
}

function Resolve-ConversationIdByTitle([string]$winTitle) {
  if (Test-IsBlankViewTitle $winTitle) { return $null }
  $clean = ($winTitle -replace '\s*[-—|]\s*Antigravity.*$', '').Trim()
  $cleanNoEllipsis = ($clean -replace '(\.{2,}|…)+$', '').Trim()
  if ([string]::IsNullOrWhiteSpace($cleanNoEllipsis)) { return $null }
  $key = $cleanNoEllipsis.ToLowerInvariant()

  Refresh-ConversationTitleMap $true
  return (Match-TitleKey $key)
}

function Load-Prefs {
  if (Test-Path $script:PrefsPath) {
    try {
      $loaded = Get-Content -Raw -Path $script:PrefsPath | ConvertFrom-Json
      if ($null -ne $loaded.onlyWhenAntigravityActive) { $script:Prefs.onlyWhenAntigravityActive = [bool]$loaded.onlyWhenAntigravityActive }
      if ($null -ne $loaded.customOffsetX) { $script:Prefs.customOffsetX = [double]$loaded.customOffsetX }
      if ($null -ne $loaded.customOffsetY) { $script:Prefs.customOffsetY = [double]$loaded.customOffsetY }
      if ($null -ne $loaded.dragUnlocked) { $script:Prefs.dragUnlocked = [bool]$loaded.dragUnlocked }
    } catch {}
  }
}

function Save-Prefs {
  try {
    if (-not (Test-Path $script:ConfigDir)) {
      New-Item -ItemType Directory -Force -Path $script:ConfigDir | Out-Null
    }
    $script:Prefs | ConvertTo-Json | Set-Content -Path $script:PrefsPath -Encoding UTF8
  } catch {}
}

Load-Prefs

# ---------------------------------------------------------------------------
# Vector Arc Geometry Helper (crisp round-capped circular rings)
# ---------------------------------------------------------------------------
function New-RingArcGeometry([double]$cx, [double]$cy, [double]$radius, [double]$percent) {
  $pct = [Math]::Max(0.0, [Math]::Min(100.0, $percent))
  if ($pct -le 0.05) {
    return $null
  }
  $angleDeg = if ($pct -ge 99.9) { 359.85 } else { ($pct / 100.0) * 360.0 }
  $angleRad = ($angleDeg - 90.0) * [Math]::PI / 180.0

  $startPt = New-Object System.Windows.Point($cx, ($cy - $radius))
  $endPt   = New-Object System.Windows.Point(($cx + $radius * [Math]::Cos($angleRad)), ($cy + $radius * [Math]::Sin($angleRad)))
  $isLarge = ($angleDeg -gt 180.0)

  $arc = New-Object System.Windows.Media.ArcSegment(
    $endPt,
    (New-Object System.Windows.Size($radius, $radius)),
    0.0,
    $isLarge,
    [System.Windows.Media.SweepDirection]::Clockwise,
    $true
  )

  $fig = New-Object System.Windows.Media.PathFigure
  $fig.StartPoint = $startPt
  $fig.IsClosed = $false
  [void]$fig.Segments.Add($arc)

  $geo = New-Object System.Windows.Media.PathGeometry
  [void]$geo.Figures.Add($fig)
  $geo.Freeze()
  return $geo
}

# ---------------------------------------------------------------------------
# Data Readers: Local transcript.jsonl (Context) + Official `agy usage --json`
# ---------------------------------------------------------------------------
function Format-Tokens([double]$n) {
  if ($n -ge 1000000) { return ('{0:N2}M' -f ($n / 1000000.0)) }
  if ($n -ge 1000)    { return ('{0:N0}K' -f ($n / 1000.0)) }
  return [string][int]$n
}

function Resolve-ModelMeta([string]$raw) {
  if ([string]::IsNullOrWhiteSpace($raw)) {
    return @{ Label = 'Idle'; Window = 1000000 }
  }
  $m = $raw.Trim().ToLowerInvariant()
  $effort = ''
  if ($m -match '-(low|medium|high|xhigh|extra)$') {
    $e = $Matches[1]
    $effort = if ($e -eq 'xhigh') { 'Extra' } else { $e.Substring(0,1).ToUpper() + $e.Substring(1) }
  }
  $suffix = if ($effort) { " · $effort" } else { '' }

  if ($m -like '*neon*')         { return @{ Label = "Neon$suffix"; Window = 1000000 } }
  if ($m -like '*carbon*')       { return @{ Label = "Carbon$suffix"; Window = 1000000 } }
  if ($m -like '*hydrogen*')     { return @{ Label = "Hydrogen$suffix"; Window = 1000000 } }
  if ($m -like '*orchestrator*') { return @{ Label = "Orchestrator$suffix"; Window = 1000000 } }
  if ($m -like '*gemini*')       { return @{ Label = $raw; Window = 1000000 } }
  if ($m -like '*claude*')       { return @{ Label = $raw; Window = 200000 } }
  if ($m -like '*gpt*' -or $m -match '^o[1-9]') { return @{ Label = $raw; Window = 200000 } }
  return @{ Label = $raw; Window = 1000000 }
}

function Parse-SingleTranscript([string]$id, [string]$filePath) {
  $model = ''
  $inputTok = 0.0
  $cacheTok = 0.0
  $outputTok = 0.0
  $turns = 0
  $firstPrompt = ''

  try {
    $fs = New-Object System.IO.FileStream($filePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
    try {
      while (($line = $sr.ReadLine()) -ne $null) {
        if (-not $firstPrompt -and $line.IndexOf('"USER_INPUT"') -ge 0) {
          try {
            $uObj = $line | ConvertFrom-Json
            if ($uObj.type -eq 'USER_INPUT' -and $uObj.content) {
              $rawContent = [string]$uObj.content
              if ($rawContent -match '(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>') {
                $rawContent = $Matches[1]
              }
              $cleaned = (($rawContent -replace '<[^>]+>', ' ') -replace '\s+', ' ').Trim()
              if ($cleaned.Length -gt 28) { $cleaned = $cleaned.Substring(0, 28) + '…' }
              $firstPrompt = $cleaned
            }
          } catch {}
        }
        if ($line.IndexOf('"PLANNER_RESPONSE"') -lt 0) { continue }
        try {
          $obj = $line | ConvertFrom-Json
          if ($obj.type -eq 'PLANNER_RESPONSE') {
            $hasInput = ($null -ne $obj.PSObject.Properties['input_tokens'])
            $hasCache = ($null -ne $obj.PSObject.Properties['cache_read_tokens'])
            if ($hasInput -or $hasCache) {
              if ($obj.model) { $model = [string]$obj.model }
              $inputTok = if ($hasInput) { [double]$obj.input_tokens } else { 0.0 }
              $cacheTok = if ($hasCache) { [double]$obj.cache_read_tokens } else { 0.0 }
              $outputTok = if ($null -ne $obj.PSObject.Properties['output_tokens']) { [double]$obj.output_tokens } else { 0.0 }
              $turns++
            }
          }
        } catch {}
      }
    } finally {
      $sr.Dispose()
      $fs.Dispose()
    }
  } catch {
    return $null
  }

  $meta = Resolve-ModelMeta $model
  $active = $inputTok + $cacheTok
  $win = [double]$meta.Window
  $pct = if ($win -gt 0) { [Math]::Min(100.0, [Math]::Round(($active / $win) * 100.0, 1)) } else { 0.0 }
  $cacheRate = if ($active -gt 0) { [Math]::Round(($cacheTok / $active) * 100.0, 0) } else { $null }

  # Prefer official conversation title if known
  $displayTitle = if ($script:IdToDisplayTitle.ContainsKey($id)) { $script:IdToDisplayTitle[$id] } else { $firstPrompt }
  if (-not $displayTitle) { $displayTitle = $id.Substring(0, [Math]::Min(8, $id.Length)) }

  return @{
    Available      = $true
    ConversationId = $id
    Title          = $displayTitle
    ModelLabel     = $meta.Label
    ActiveTokens   = $active
    ContextWindow  = $win
    UsagePercent   = $pct
    CacheHitRate   = $cacheRate
    Turns          = $turns
    OutputTokens   = $outputTok
  }
}

function Read-ContextSnapshot {
  $brainDir = if ($env:ANTIGRAVITY_BRAIN_DIR) { $env:ANTIGRAVITY_BRAIN_DIR } else { Join-Path $env:USERPROFILE '.gemini\antigravity\brain' }
  if (-not (Test-Path $brainDir)) {
    return @{ Available = $false }
  }

  $allFiles = New-Object System.Collections.ArrayList
  try {
    foreach ($dir in [System.IO.Directory]::EnumerateDirectories($brainDir)) {
      $tp = Join-Path $dir '.system_generated\logs\transcript.jsonl'
      if ([System.IO.File]::Exists($tp)) {
        [void]$allFiles.Add(@{
          Id    = [System.IO.Path]::GetFileName($dir)
          Path  = $tp
          Mtime = [System.IO.File]::GetLastWriteTimeUtc($tp)
        })
      }
    }
  } catch {
    return @{ Available = $false }
  }

  if ($allFiles.Count -eq 0) {
    return @{ Available = $false }
  }

  $sorted = @($allFiles | Sort-Object { $_.Mtime } -Descending)

  # Ensure local annotations title map is warm so titles & view timestamps are ready
  Refresh-ConversationTitleMap $false

  # Refresh recent conversations list (top 8) for right-click switcher
  $recentList = New-Object System.Collections.ArrayList
  foreach ($item in ($sorted | Select-Object -First 8)) {
    $parsedItem = Parse-SingleTranscript $item.Id $item.Path
    if ($parsedItem) {
      [void]$recentList.Add($parsedItem)
    }
  }
  $script:RecentConversations = @($recentList)

  # Resolve target conversation:
  # 1. User-pinned conversation
  # 2. Blank / New Conversation / Settings screen -> explicitly 0% (no stale context!)
  # 3. Active Antigravity window title match (instant switch on click!)
  # 4. Fallback to recent transcript ONLY if LS title map is unavailable
  $targetId = $script:PinnedConversationId
  $matchedBy = if ($targetId) { '已固定' } else { '' }

  if (-not $targetId) {
    if (Test-IsBlankViewTitle $script:LastWindowTitle) {
      return @{
        Available = $false
        IsNewChat = $true
        Title     = if ($script:LastWindowTitle) { $script:LastWindowTitle } else { '新对话' }
      }
    }

    $byTitle = Resolve-ConversationIdByTitle $script:LastWindowTitle
    if ($byTitle) {
      $targetId = $byTitle
      $matchedBy = '当前窗口'
    } else {
      # Also try matching window title against local first prompts
      $cleanTitle = (($script:LastWindowTitle -replace '\s*[-—|]\s*Antigravity.*$', '') -replace '(\.{2,}|…)+$', '').Trim().ToLowerInvariant()
      if ($cleanTitle) {
        foreach ($rc in $script:RecentConversations) {
          $rt = ([string]$rc.Title).ToLowerInvariant()
          if ($rt -and ($rt.StartsWith($cleanTitle) -or $cleanTitle.StartsWith($rt))) {
            $targetId = $rc.ConversationId
            $matchedBy = '本地标题'
            break
          }
        }
      }

      if (-not $targetId) {
        if ($script:TitleToIdMap.Count -gt 0) {
          # LS is connected and this window title has no transcript yet -> brand new empty chat (0%)
          return @{
            Available = $false
            IsNewChat = $true
            Title     = $script:LastWindowTitle
          }
        }
        # Standalone mode without LS connection: fallback to most recently written transcript
        $targetId = $sorted[0].Id
        $matchedBy = '最新活跃'
      }
    }
  }

  $targetEntry = $sorted | Where-Object { $_.Id -eq $targetId } | Select-Object -First 1
  if (-not $targetEntry) {
    # Matched a conversation ID in LS that hasn't written a transcript yet -> 0%
    return @{
      Available = $false
      IsNewChat = $true
      Title     = if ($script:IdToDisplayTitle.ContainsKey($targetId)) { $script:IdToDisplayTitle[$targetId] } else { '新对话' }
    }
  }

  $selected = $script:RecentConversations | Where-Object { $_.ConversationId -eq $targetEntry.Id } | Select-Object -First 1
  if (-not $selected) {
    $selected = Parse-SingleTranscript $targetEntry.Id $targetEntry.Path
  }
  if (-not $selected) {
    return @{ Available = $false; IsNewChat = $true; Title = '新对话' }
  }
  $selected.MatchedBy = $matchedBy
  return $selected
}

function Find-AgyBinary {
  if ($env:AGY_BIN -and (Test-Path $env:AGY_BIN)) { return $env:AGY_BIN }
  $cmd = Get-Command 'agy' -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }

  $candidates = @(
    (Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'),
    (Join-Path $env:USERPROFILE '.local\bin\agy.exe'),
    (Join-Path $env:USERPROFILE '.antigravity\bin\agy.exe'),
    (Join-Path $env:LOCALAPPDATA 'Programs\antigravity\agy.exe'),
    (Join-Path $env:LOCALAPPDATA 'Programs\agy\agy.exe'),
    (Join-Path $env:LOCALAPPDATA 'agy\agy.exe'),
    (Join-Path $env:APPDATA 'npm\agy.cmd')
  )
  foreach ($c in $candidates) {
    if ($c -and (Test-Path $c)) { return $c }
  }
  return $null
}

function Format-Countdown([string]$iso) {
  if ([string]::IsNullOrWhiteSpace($iso)) { return '' }
  if ($iso.StartsWith('1970-01-01') -or $iso.StartsWith('0001-01-01')) { return '' }
  try {
    $dt = [DateTimeOffset]::Parse($iso)
    $span = $dt - [DateTimeOffset]::UtcNow
    if ($span.TotalSeconds -le 0) { return '即将重置' }
    $totalMins = [int][Math]::Ceiling($span.TotalMinutes)
    $d = [int][Math]::Floor($totalMins / 1440)
    $h = [int][Math]::Floor(($totalMins % 1440) / 60)
    $m = $totalMins % 60
    if ($d -gt 0) { return "${d}d ${h}h" }
    if ($h -gt 0) { return "${h}h ${m}m" }
    return "${m}m"
  } catch {
    return ''
  }
}

function Format-BucketShortLabel([string]$id, [string]$group) {
  $lower = ("$group $id").ToLowerInvariant()
  if ($lower -match '5h|5_hour|five_hour') { return '5h' }
  if ($lower -match '7d|7_day|week')       { return '周' }
  if ($lower -match '24h|daily')           { return '24h' }
  if ($id) { return $id }
  return '额度'
}

# Background quota fetcher (runs asynchronously via Runspace so UI never blocks)
$script:QuotaState = [hashtable]::Synchronized(@{
  Status    = 'loading'
  Buckets   = @()
  PlanName  = ''
  FetchedAt = $null
  ErrorMsg  = ''
  InFlight  = $false
})

function Start-QuotaFetchAsync {
  if ($script:QuotaState.InFlight) { return }
  $script:QuotaState.InFlight = $true

  $bin = Find-AgyBinary
  if (-not $bin) {
    $script:QuotaState.Status = 'cli_missing'
    $script:QuotaState.Buckets = @()
    $script:QuotaState.InFlight = $false
    return
  }

  $ps = [PowerShell]::Create()
  [void]$ps.AddScript({
    param($agyBin, $state)
    try {
      $psi = New-Object System.Diagnostics.ProcessStartInfo
      $psi.FileName = $agyBin
      $psi.Arguments = 'usage --json'
      $psi.UseShellExecute = $false
      $psi.RedirectStandardOutput = $true
      $psi.RedirectStandardError = $true
      $psi.CreateNoWindow = $true
      $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
      $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

      $proc = [System.Diagnostics.Process]::Start($psi)
      $stdout = $proc.StandardOutput.ReadToEnd()
      $stderr = $proc.StandardError.ReadToEnd()
      if (-not $proc.WaitForExit(12000)) {
        try { $proc.Kill() } catch {}
        $state.Status = 'error'
        $state.ErrorMsg = 'agy usage 超时'
        return
      }

      if ($proc.ExitCode -ne 0) {
        $msg = ($stderr + ' ' + $stdout).Trim()
        if ($msg -match 'not logged in|sign in|authenticate|unauthenticated|login|api key') {
          $state.Status = 'not_logged_in'
          $state.ErrorMsg = '请先运行 agy 登录'
        } else {
          $state.Status = 'error'
          $state.ErrorMsg = if ($msg.Length -gt 80) { $msg.Substring(0, 80) } else { $msg }
        }
        $state.Buckets = @()
        return
      }

      $idx = $stdout.IndexOf('{')
      if ($idx -lt 0) {
        $state.Status = 'error'
        $state.ErrorMsg = '无效 JSON 输出'
        return
      }
      $json = $stdout.Substring($idx) | ConvertFrom-Json
      $data = $json
      if ($null -ne $json.PSObject.Properties['command'] -and $null -ne $json.command.PSObject.Properties['data']) {
        $data = $json.command.data
      } elseif ($null -ne $json.PSObject.Properties['data']) {
        $data = $json.data
      }

      $plan = ''
      foreach ($k in @('plan','plan_name','tier')) {
        if ($null -ne $data.PSObject.Properties[$k] -and $data.$k) { $plan = [string]$data.$k; break }
      }

      $parsedBuckets = New-Object System.Collections.ArrayList
      $rawGroups = if ($null -ne $data.PSObject.Properties['groups'] -and $data.groups) { @($data.groups) } else { @() }
      foreach ($g in $rawGroups) {
        $gName = if ($null -ne $g.PSObject.Properties['name'] -and $g.name) { [string]$g.name }
                 elseif ($null -ne $g.PSObject.Properties['label'] -and $g.label) { [string]$g.label }
                 else { '' }
        $gBuckets = if ($null -ne $g.PSObject.Properties['buckets'] -and $g.buckets) { @($g.buckets) } else { @($g) }
        foreach ($b in $gBuckets) {
          $frac = $null
          if ($null -ne $b.PSObject.Properties['remaining_fraction'] -and $null -ne $b.remaining_fraction) {
            $frac = [double]$b.remaining_fraction
          } elseif ($null -ne $b.PSObject.Properties['remainingFraction'] -and $null -ne $b.remainingFraction) {
            $frac = [double]$b.remainingFraction
          }
          if ($null -eq $frac) { continue }
          if ($frac -gt 1.0 -and $frac -le 100.0) { $frac = $frac / 100.0 }
          $frac = [Math]::Max(0.0, [Math]::Min(1.0, $frac))
          $bid = if ($null -ne $b.PSObject.Properties['id'] -and $b.id) { [string]$b.id } else { 'quota' }
          $rt = if ($null -ne $b.PSObject.Properties['reset_time'] -and $b.reset_time) { [string]$b.reset_time }
                elseif ($null -ne $b.PSObject.Properties['resetTime'] -and $b.resetTime) { [string]$b.resetTime }
                else { '' }
          [void]$parsedBuckets.Add(@{
            Id        = $bid
            Group     = $gName
            Pct       = [Math]::Round($frac * 100.0, 1)
            ResetTime = $rt
          })
        }
      }

      $state.PlanName = $plan
      $state.Buckets = @($parsedBuckets)
      $state.Status = 'ok'
      $state.FetchedAt = [DateTime]::Now
      $state.ErrorMsg = ''
    } catch {
      $state.Status = 'error'
      $state.ErrorMsg = $_.Exception.Message
    } finally {
      $state.InFlight = $false
    }
  }).AddArgument($bin).AddArgument($script:QuotaState)

  [void]$ps.BeginInvoke()
}

# ---------------------------------------------------------------------------
# WPF Ring-Based Floating Glass Pill UI
# ---------------------------------------------------------------------------
[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Antigravity Pulse HUD"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        Topmost="True"
        ShowInTaskbar="False"
        ResizeMode="NoResize"
        SizeToContent="WidthAndHeight"
        SnapsToDevicePixels="True"
        UseLayoutRounding="True">
  <Border x:Name="PillBorder"
          CornerRadius="15"
          Background="#E0161A20"
          BorderBrush="#1AFFFFFF"
          BorderThickness="1"
          Padding="10,0,7,0"
          Height="30"
          Margin="4">
    <Border.Effect>
      <DropShadowEffect BlurRadius="10" ShadowDepth="1.5" Opacity="0.28" Color="#000000"/>
    </Border.Effect>

    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
      <!-- Live status dot + active model -->
      <Ellipse x:Name="LiveDot" Width="5" Height="5" Fill="#5FB38E" VerticalAlignment="Center" Margin="0,0,6,0"/>
      <TextBlock x:Name="TxtModel"
                 Text="Neon"
                 Foreground="#C5CDD6"
                 FontFamily="Segoe UI Variable Text, Segoe UI"
                 FontSize="11"
                 FontWeight="Medium"
                 VerticalAlignment="Center"/>

      <!-- Divider -->
      <Border Width="1" Height="12" Background="#16FFFFFF" Margin="9,0,9,0" VerticalAlignment="Center"/>

      <!-- Context Ring (20x20) + compact readout -->
      <Canvas Width="20" Height="20" VerticalAlignment="Center" Margin="0,0,6,0">
        <Ellipse Width="16" Height="16" Canvas.Left="2" Canvas.Top="2"
                 Stroke="#18FFFFFF" StrokeThickness="2.4" Fill="Transparent"/>
        <Path x:Name="CtxArc"
              Stroke="#5FB38E"
              StrokeThickness="2.4"
              StrokeStartLineCap="Round"
              StrokeEndLineCap="Round"/>
      </Canvas>
      <TextBlock x:Name="TxtCtxPct"
                 Text="0%"
                 Foreground="#5FB38E"
                 FontFamily="Cascadia Mono, Consolas"
                 FontSize="10.5"
                 FontWeight="SemiBold"
                 VerticalAlignment="Center"/>
      <TextBlock x:Name="TxtCtxDetail"
                 Text=" · 0K"
                 Foreground="#78818C"
                 FontFamily="Segoe UI Variable Text, Segoe UI"
                 FontSize="10.5"
                 VerticalAlignment="Center"/>

      <!-- Divider -->
      <Border Width="1" Height="12" Background="#16FFFFFF" Margin="9,0,9,0" VerticalAlignment="Center"/>

      <!-- Concentric Quota Rings (24x24): Outer = 5h, Inner = Weekly -->
      <Canvas x:Name="QuotaRingCanvas" Width="24" Height="24" VerticalAlignment="Center" Margin="0,0,6,0">
        <!-- Outer track (5h, R=10) -->
        <Ellipse Width="20" Height="20" Canvas.Left="2" Canvas.Top="2"
                 Stroke="#18FFFFFF" StrokeThickness="2.4" Fill="Transparent"/>
        <!-- Outer arc (5h) -->
        <Path x:Name="QuotaOuterArc"
              Stroke="#6B9FC4"
              StrokeThickness="2.4"
              StrokeStartLineCap="Round"
              StrokeEndLineCap="Round"/>
        <!-- Inner track (Weekly, R=6.1) -->
        <Ellipse Width="12.2" Height="12.2" Canvas.Left="5.9" Canvas.Top="5.9"
                 Stroke="#15FFFFFF" StrokeThickness="2.2" Fill="Transparent"/>
        <!-- Inner arc (Weekly) -->
        <Path x:Name="QuotaInnerArc"
              Stroke="#5FB38E"
              StrokeThickness="2.2"
              StrokeStartLineCap="Round"
              StrokeEndLineCap="Round"/>
      </Canvas>

      <!-- Quota numbers (Outer 5h / Inner Weekly) -->
      <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
        <TextBlock Text="5h "
                   Foreground="#6C7580"
                   FontFamily="Segoe UI Variable Text, Segoe UI"
                   FontSize="10"
                   VerticalAlignment="Center"/>
        <TextBlock x:Name="TxtQuota5h"
                   Text="—"
                   Foreground="#6B9FC4"
                   FontFamily="Cascadia Mono, Consolas"
                   FontSize="10.5"
                   FontWeight="SemiBold"
                   VerticalAlignment="Center"/>
        <TextBlock x:Name="TxtQuotaSep"
                   Text=" / "
                   Foreground="#3A414A"
                   FontSize="10.5"
                   VerticalAlignment="Center"/>
        <TextBlock x:Name="LblQuotaWk"
                   Text="周 "
                   Foreground="#6C7580"
                   FontFamily="Segoe UI Variable Text, Segoe UI"
                   FontSize="10"
                   VerticalAlignment="Center"/>
        <TextBlock x:Name="TxtQuotaWk"
                   Text="—"
                   Foreground="#5FB38E"
                   FontFamily="Cascadia Mono, Consolas"
                   FontSize="10.5"
                   FontWeight="SemiBold"
                   VerticalAlignment="Center"/>
      </StackPanel>

      <!-- Refresh button -->
      <Button x:Name="BtnRefresh"
              Content="↻"
              ToolTip="刷新额度 (右键查看更多选项)"
              Width="18" Height="18"
              Margin="6,0,0,0"
              Padding="0"
              Foreground="#6E7681"
              Background="Transparent"
              BorderThickness="0"
              FontSize="11.5"
              Cursor="Hand"
              Focusable="False"
              VerticalAlignment="Center">
        <Button.Style>
          <Style TargetType="Button">
            <Setter Property="Template">
              <Setter.Value>
                <ControlTemplate TargetType="Button">
                  <Border x:Name="bg" CornerRadius="9" Background="{TemplateBinding Background}">
                    <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                  </Border>
                  <ControlTemplate.Triggers>
                    <Trigger Property="IsMouseOver" Value="True">
                      <Setter TargetName="bg" Property="Background" Value="#20FFFFFF"/>
                      <Setter Property="Foreground" Value="#FFFFFF"/>
                    </Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate>
              </Setter.Value>
            </Setter>
          </Style>
        </Button.Style>
      </Button>
    </StackPanel>
  </Border>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

$PillBorder      = $window.FindName('PillBorder')
$LiveDot         = $window.FindName('LiveDot')
$TxtModel        = $window.FindName('TxtModel')
$CtxArc          = $window.FindName('CtxArc')
$TxtCtxPct       = $window.FindName('TxtCtxPct')
$TxtCtxDetail    = $window.FindName('TxtCtxDetail')
$QuotaRingCanvas = $window.FindName('QuotaRingCanvas')
$QuotaOuterArc   = $window.FindName('QuotaOuterArc')
$QuotaInnerArc   = $window.FindName('QuotaInnerArc')
$TxtQuota5h      = $window.FindName('TxtQuota5h')
$TxtQuotaSep     = $window.FindName('TxtQuotaSep')
$LblQuotaWk      = $window.FindName('LblQuotaWk')
$TxtQuotaWk      = $window.FindName('TxtQuotaWk')
$BtnRefresh      = $window.FindName('BtnRefresh')

$brushConverter = New-Object System.Windows.Media.BrushConverter
$BrushGood   = $brushConverter.ConvertFromString('#5FB38E')
$BrushCyan   = $brushConverter.ConvertFromString('#6B9FC4')
$BrushWarn   = $brushConverter.ConvertFromString('#C99D55')
$BrushDanger = $brushConverter.ConvertFromString('#C96F7B')
$BrushMuted  = $brushConverter.ConvertFromString('#78818C')

function Get-ContextBrush([double]$pct) {
  if ($pct -ge 85) { return $BrushDanger }
  if ($pct -ge 60) { return $BrushWarn }
  return $BrushGood
}

function Get-OuterQuotaBrush([double]$pct) {
  if ($pct -le 15) { return $BrushDanger }
  if ($pct -le 40) { return $BrushWarn }
  return $BrushCyan
}

function Get-InnerQuotaBrush([double]$pct) {
  if ($pct -le 15) { return $BrushDanger }
  if ($pct -le 40) { return $BrushWarn }
  return $BrushGood
}

# Apply WS_EX_NOACTIVATE + WS_EX_TOOLWINDOW once native handle exists
$script:SelfHwnd = [IntPtr]::Zero
$window.Add_SourceInitialized({
  $helper = New-Object System.Windows.Interop.WindowInteropHelper($window)
  $script:SelfHwnd = $helper.Handle
  $ex = [PulseWin32]::GetWindowLong($script:SelfHwnd, [PulseWin32]::GWL_EXSTYLE)
  [void][PulseWin32]::SetWindowLong($script:SelfHwnd, [PulseWin32]::GWL_EXSTYLE, ($ex -bor [PulseWin32]::WS_EX_TOOLWINDOW -bor [PulseWin32]::WS_EX_NOACTIVATE))
})

# Drag support when unlocked (or holding Alt + drag anytime)
$script:LastAntigravityBounds = $null
$PillBorder.Add_MouseLeftButtonDown({
  param($s, $e)
  if ($e.OriginalSource -eq $BtnRefresh) { return }
  $altPressed = [System.Windows.Input.Keyboard]::IsKeyDown([System.Windows.Input.Key]::LeftAlt) -or
                [System.Windows.Input.Keyboard]::IsKeyDown([System.Windows.Input.Key]::RightAlt)
  if ($script:Prefs.dragUnlocked -or $altPressed) {
    try {
      $window.DragMove()
      if ($null -ne $script:LastAntigravityBounds) {
        $script:Prefs.customOffsetX = [Math]::Round($window.Left - $script:LastAntigravityBounds.Left, 1)
        $script:Prefs.customOffsetY = [Math]::Round($window.Top - $script:LastAntigravityBounds.Top, 1)
        Save-Prefs
      }
    } catch {}
  } elseif ($script:QuotaState.Status -eq 'not_logged_in') {
    $b = Find-AgyBinary
    $cmd = if ($b) { "& `"$b`"" } else { 'agy' }
    Start-Process 'powershell.exe' -ArgumentList '-NoExit', '-Command', $cmd
  }
})

$BtnRefresh.Add_Click({
  $TxtQuota5h.Text = '…'
  Refresh-ConversationTitleMap $true
  Update-HudText
  Start-QuotaFetchAsync
})

function Set-AutoStart([bool]$enable) {
  if ($enable) {
    $vbsPath = Join-Path $PSScriptRoot 'Launch-PulseHUD.vbs'
    $wsh = New-Object -ComObject WScript.Shell
    $sc = $wsh.CreateShortcut($script:StartupShortcut)
    $sc.TargetPath = 'wscript.exe'
    $sc.Arguments = "`"$vbsPath`""
    $sc.WorkingDirectory = $PSScriptRoot
    $sc.Description = 'Antigravity Pulse Floating Top-Bar HUD'
    $sc.Save()
  } else {
    if (Test-Path $script:StartupShortcut) {
      Remove-Item -Force $script:StartupShortcut -ErrorAction SilentlyContinue
    }
  }
}

$ctxMenu = New-Object System.Windows.Controls.ContextMenu

$miRefresh = New-Object System.Windows.Controls.MenuItem -Property @{ Header = '↻ 立即刷新额度' }
$miRefresh.Add_Click({ $TxtQuota5h.Text = '…'; Start-QuotaFetchAsync })

$miOnlyAgy = New-Object System.Windows.Controls.MenuItem -Property @{ Header = '仅在 Antigravity 前台显示'; IsCheckable = $true; IsChecked = $script:Prefs.onlyWhenAntigravityActive }
$miOnlyAgy.Add_Click({
  $script:Prefs.onlyWhenAntigravityActive = [bool]$miOnlyAgy.IsChecked
  Save-Prefs
})

$miDrag = New-Object System.Windows.Controls.MenuItem -Property @{ Header = '允许拖动微调位置 (或按住 Alt 拖动)'; IsCheckable = $true; IsChecked = $script:Prefs.dragUnlocked }
$miDrag.Add_Click({
  $script:Prefs.dragUnlocked = [bool]$miDrag.IsChecked
  Save-Prefs
})

$miResetPos = New-Object System.Windows.Controls.MenuItem -Property @{ Header = '↺ 重置到顶部栏居中' }
$miResetPos.Add_Click({
  $script:Prefs.customOffsetX = $null
  $script:Prefs.customOffsetY = $null
  Save-Prefs
})

$miLogin = New-Object System.Windows.Controls.MenuItem -Property @{ Header = '🔑 打开终端登录 agy 账号' }
$miLogin.Add_Click({
  $b = Find-AgyBinary
  $cmd = if ($b) { "& `"$b`"" } else { 'agy' }
  Start-Process 'powershell.exe' -ArgumentList '-NoExit', '-Command', $cmd
})

$miAutoStart = New-Object System.Windows.Controls.MenuItem -Property @{ Header = '🚀 开机自动启动'; IsCheckable = $true; IsChecked = (Test-Path $script:StartupShortcut) }
$miAutoStart.Add_Click({ Set-AutoStart ([bool]$miAutoStart.IsChecked) })

$miQuit = New-Object System.Windows.Controls.MenuItem -Property @{ Header = '✕ 退出 Antigravity Pulse' }
$miQuit.Add_Click({ $window.Close() })

$miSwitchConv = New-Object System.Windows.Controls.MenuItem -Property @{ Header = '💬 切换对话 (自动跟随)' }

$ctxMenu.Add_Opened({
  $miSwitchConv.Items.Clear()
  $autoItem = New-Object System.Windows.Controls.MenuItem -Property @{
    Header      = '✦ 自动跟随当前窗口 / 最新对话'
    IsCheckable = $true
    IsChecked   = ($null -eq $script:PinnedConversationId)
  }
  $autoItem.Add_Click({
    $script:PinnedConversationId = $null
    Update-HudText
  })
  [void]$miSwitchConv.Items.Add($autoItem)
  [void]$miSwitchConv.Items.Add((New-Object System.Windows.Controls.Separator))

  foreach ($c in @($script:RecentConversations)) {
    $cid = $c.ConversationId
    $lbl = "$($c.Title)  ($([int][Math]::Round([double]$c.UsagePercent))%)"
    $item = New-Object System.Windows.Controls.MenuItem -Property @{
      Header      = $lbl
      IsCheckable = $true
      IsChecked   = ($script:PinnedConversationId -eq $cid)
      Tag         = $cid
    }
    $item.Add_Click({
      param($sender, $args)
      $script:PinnedConversationId = [string]$sender.Tag
      Update-HudText
    })
    [void]$miSwitchConv.Items.Add($item)
  }
})

[void]$ctxMenu.Items.Add($miSwitchConv)
[void]$ctxMenu.Items.Add($miRefresh)
[void]$ctxMenu.Items.Add($miLogin)
[void]$ctxMenu.Items.Add((New-Object System.Windows.Controls.Separator))
[void]$ctxMenu.Items.Add($miOnlyAgy)
[void]$ctxMenu.Items.Add($miDrag)
[void]$ctxMenu.Items.Add($miResetPos)
[void]$ctxMenu.Items.Add($miAutoStart)
[void]$ctxMenu.Items.Add((New-Object System.Windows.Controls.Separator))
[void]$ctxMenu.Items.Add($miQuit)
$PillBorder.ContextMenu = $ctxMenu

# System Tray Icon
$script:TrayIcon = New-Object System.Windows.Forms.NotifyIcon
$bmp = New-Object System.Drawing.Bitmap(16, 16)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
$g.Clear([System.Drawing.Color]::Transparent)
$bgBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 20, 24, 31))
$g.FillEllipse($bgBrush, 1, 1, 14, 14)
$ringPen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 56, 189, 248), 2.0)
$g.DrawEllipse($ringPen, 2.5, 2.5, 11, 11)
$dotBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 52, 211, 153))
$g.FillEllipse($dotBrush, 5.5, 5.5, 5, 5)
$g.Dispose()
$script:TrayIcon.Icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
$script:TrayIcon.Text = 'Antigravity Pulse HUD'
$script:TrayIcon.Visible = $true

$trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$tRefresh = $trayMenu.Items.Add('立即刷新额度')
$tRefresh.Add_Click({ $window.Dispatcher.Invoke({ $TxtQuota5h.Text = '…'; Start-QuotaFetchAsync }) })
$tReset = $trayMenu.Items.Add('重置到顶部栏居中')
$tReset.Add_Click({ $window.Dispatcher.Invoke({ $script:Prefs.customOffsetX = $null; $script:Prefs.customOffsetY = $null; Save-Prefs }) })
$tQuit = $trayMenu.Items.Add('退出 Antigravity Pulse')
$tQuit.Add_Click({ $window.Dispatcher.Invoke({ $window.Close() }) })
$script:TrayIcon.ContextMenuStrip = $trayMenu

# ---------------------------------------------------------------------------
# UI Update & Window Tracking Timers
# ---------------------------------------------------------------------------
function Update-HudText {
  $ctx = Read-ContextSnapshot
  $tooltipLines = New-Object System.Collections.Generic.List[string]

  if ($ctx.Available) {
    $LiveDot.Fill = $BrushGood
    $TxtModel.Text = $ctx.ModelLabel
    $pct = [double]$ctx.UsagePercent
    $ctxBrush = Get-ContextBrush $pct
    $CtxArc.Stroke = $ctxBrush
    $CtxArc.Data = New-RingArcGeometry 10.0 10.0 8.0 ([Math]::Max($pct, 1.5))

    $TxtCtxPct.Text = ('{0:N0}%' -f $pct)
    $TxtCtxPct.Foreground = $ctxBrush

    $tokStr = Format-Tokens $ctx.ActiveTokens
    $winStr = Format-Tokens $ctx.ContextWindow
    $cachePart = if ($null -ne $ctx.CacheHitRate) { " · 缓存 $($ctx.CacheHitRate)%" } else { '' }
    $TxtCtxDetail.Text = " · $tokStr$cachePart"

    $tooltipLines.Add("会话 ($($ctx.MatchedBy)): $($ctx.Title)")
    $tooltipLines.Add("模型: $($ctx.ModelLabel)")
    $tooltipLines.Add("上下文: $tokStr / $winStr ($($pct)%)$cachePart · $($ctx.Turns) 轮")
  } else {
    $LiveDot.Fill = $BrushMuted
    $TxtModel.Text = '新对话'
    $CtxArc.Data = $null
    $TxtCtxPct.Text = '0%'
    $TxtCtxPct.Foreground = $BrushMuted
    $TxtCtxDetail.Text = ' · 0K'
    $tLbl = if ($ctx.ContainsKey('Title') -and $ctx.Title) { $ctx.Title } else { '未选择对话' }
    $tooltipLines.Add("当前界面: $tLbl (上下文 0%)")
  }

  $qs = $script:QuotaState
  $activeModelLower = if ($ctx.Available) { ([string]$ctx.ModelLabel).ToLowerInvariant() } else { 'neon' }
  $isThirdParty = ($activeModelLower -match 'claude|gpt|^o[1-9]')

  if ($qs.Status -eq 'ok' -and $qs.Buckets.Count -gt 0) {
    $familyBuckets = @(
      $qs.Buckets | Where-Object {
        $g = ([string]$_.Group + ' ' + [string]$_.Id).ToLowerInvariant()
        if ($isThirdParty) { $g -match 'claude|gpt|3p' } else { $g -match 'gemini' }
      }
    )
    if ($familyBuckets.Count -eq 0) { $familyBuckets = @($qs.Buckets) }

    $b5h = $familyBuckets | Where-Object { ([string]$_.Id).ToLowerInvariant() -match '5h|five' } | Select-Object -First 1
    $bWk = $familyBuckets | Where-Object { ([string]$_.Id).ToLowerInvariant() -match 'week|7d' } | Select-Object -First 1
    if (-not $b5h) { $b5h = $familyBuckets | Select-Object -First 1 }

    $QuotaRingCanvas.Visibility = [System.Windows.Visibility]::Visible

    # Outer ring = 5-hour quota (center 12,12; radius 10.0)
    $p5 = [double]$b5h.Pct
    $br5 = Get-OuterQuotaBrush $p5
    $QuotaOuterArc.Stroke = $br5
    $QuotaOuterArc.Data = New-RingArcGeometry 12.0 12.0 10.0 $p5
    $TxtQuota5h.Text = "$([int][Math]::Round($p5))%"
    $TxtQuota5h.Foreground = $br5

    # Inner ring = Weekly quota (center 12,12; radius 6.1)
    if ($null -ne $bWk) {
      $TxtQuotaSep.Visibility = [System.Windows.Visibility]::Visible
      $LblQuotaWk.Visibility  = [System.Windows.Visibility]::Visible
      $TxtQuotaWk.Visibility  = [System.Windows.Visibility]::Visible

      $pw = [double]$bWk.Pct
      $brw = Get-InnerQuotaBrush $pw
      $QuotaInnerArc.Stroke = $brw
      $QuotaInnerArc.Data = New-RingArcGeometry 12.0 12.0 6.1 $pw
      $TxtQuotaWk.Text = "$([int][Math]::Round($pw))%"
      $TxtQuotaWk.Foreground = $brw
    } else {
      $QuotaInnerArc.Data = $null
      $TxtQuotaSep.Visibility = [System.Windows.Visibility]::Collapsed
      $LblQuotaWk.Visibility  = [System.Windows.Visibility]::Collapsed
      $TxtQuotaWk.Visibility  = [System.Windows.Visibility]::Collapsed
    }

    $tooltipLines.Add('')
    $tooltipLines.Add('同心圆图例: 外圈 = 5h 额度 · 内圈 = 周额度')
    foreach ($b in $qs.Buckets) {
      $grp = if ($b.Group) { "$($b.Group) · " } else { '' }
      $bl = Format-BucketShortLabel $b.Id $b.Group
      $bcd = Format-Countdown $b.ResetTime
      $bcdTxt = if ($bcd) { " ($bcd 后重置)" } else { '' }
      $tooltipLines.Add("  • $grp$bl : $($b.Pct)%$bcdTxt")
    }
  } else {
    $QuotaOuterArc.Data = $null
    $QuotaInnerArc.Data = $null
    $TxtQuotaSep.Visibility = [System.Windows.Visibility]::Collapsed
    $LblQuotaWk.Visibility  = [System.Windows.Visibility]::Collapsed
    $TxtQuotaWk.Visibility  = [System.Windows.Visibility]::Collapsed

    if ($qs.Status -eq 'ok') {
      $TxtQuota5h.Text = if ($qs.PlanName) { $qs.PlanName } else { '共享' }
      $TxtQuota5h.Foreground = $BrushCyan
    } elseif ($qs.Status -eq 'not_logged_in') {
      $TxtQuota5h.Text = '需登录'
      $TxtQuota5h.Foreground = $BrushWarn
      $tooltipLines.Add('额度: 请在终端运行 agy 登录 Google 账号')
    } elseif ($qs.Status -eq 'cli_missing') {
      $TxtQuota5h.Text = '未装 agy'
      $TxtQuota5h.Foreground = $BrushMuted
    } elseif ($qs.Status -eq 'loading') {
      $TxtQuota5h.Text = '…'
      $TxtQuota5h.Foreground = $BrushMuted
    } else {
      $TxtQuota5h.Text = '错误'
      $TxtQuota5h.Foreground = $BrushDanger
      if ($qs.ErrorMsg) { $tooltipLines.Add("额度错误: $($qs.ErrorMsg)") }
    }
  }

  $tooltipLines.Add('')
  $tooltipLines.Add('提示: Alt+拖动可调整位置 · 右键可开启开机自启')
  $PillBorder.ToolTip = ($tooltipLines -join "`n")
}

$script:WasHiddenOrMinimized = $true

function Update-WindowPosition {
  $fg = [PulseWin32]::GetForegroundWindow()
  if ($fg -eq [IntPtr]::Zero) { return }
  if ($fg -eq $script:SelfHwnd) { return }

  $procName = [PulseWin32]::GetProcessName($fg)
  $title = [PulseWin32]::GetTitle($fg)
  $isAntigravity = ($procName -match 'antigravity') -or ($title -match 'Antigravity')

  if ($isAntigravity -and -not [PulseWin32]::IsIconic($fg)) {
    if ($title -and ($title -ne $script:LastWindowTitle)) {
      $script:LastWindowTitle = $title
      if ($null -eq $script:PinnedConversationId) {
        Update-HudText
      }
    }
    $rect = New-Object PulseWin32+RECT
    if ([PulseWin32]::TryGetWindowBounds($fg, [ref]$rect)) {
      # Skip transient off-screen bounds during minimize/restore animation
      if ($rect.Left -le -10000 -or $rect.Top -le -10000 -or ($rect.Right - $rect.Left) -lt 200) {
        return
      }

      $source = [System.Windows.PresentationSource]::FromVisual($window)
      $scaleX = 1.0
      $scaleY = 1.0
      if ($null -ne $source -and $null -ne $source.CompositionTarget) {
        $m = $source.CompositionTarget.TransformFromDevice
        $scaleX = $m.M11
        $scaleY = $m.M22
      }

      $winLeft = $rect.Left * $scaleX
      $winTop = $rect.Top * $scaleY
      $winWidth = ($rect.Right - $rect.Left) * $scaleX
      $script:LastAntigravityBounds = @{ Left = $winLeft; Top = $winTop; Width = $winWidth }

      $needsReassertTopmost = $script:WasHiddenOrMinimized -or ($window.Visibility -ne [System.Windows.Visibility]::Visible)
      if ($window.Visibility -ne [System.Windows.Visibility]::Visible) {
        $window.Visibility = [System.Windows.Visibility]::Visible
      }
      if ($window.WindowState -ne [System.Windows.WindowState]::Normal) {
        $window.WindowState = [System.Windows.WindowState]::Normal
      }

      $pillW = if ($window.ActualWidth -gt 0) { $window.ActualWidth } else { 320.0 }
      if ($null -ne $script:Prefs.customOffsetX -and $null -ne $script:Prefs.customOffsetY) {
        $targetLeft = $winLeft + [double]$script:Prefs.customOffsetX
        $targetTop = $winTop + [double]$script:Prefs.customOffsetY
      } else {
        $targetLeft = $winLeft + (($winWidth - $pillW) / 2.0)
        $targetTop = $winTop + 1.0
      }

      if ([Math]::Abs($window.Left - $targetLeft) -gt 0.5) { $window.Left = $targetLeft }
      if ([Math]::Abs($window.Top - $targetTop) -gt 0.5)   { $window.Top = $targetTop }

      if ($needsReassertTopmost) {
        $window.Topmost = $false
        $window.Topmost = $true
        [PulseWin32]::EnsureTopmost($script:SelfHwnd)
        $script:WasHiddenOrMinimized = $false
      }
    }
  } else {
    $script:WasHiddenOrMinimized = $true
    if ($script:Prefs.onlyWhenAntigravityActive) {
      if ($window.Visibility -eq [System.Windows.Visibility]::Visible) {
        $window.Visibility = [System.Windows.Visibility]::Collapsed
      }
    } else {
      if ($window.Visibility -ne [System.Windows.Visibility]::Visible) {
        $window.Visibility = [System.Windows.Visibility]::Visible
      }
      [PulseWin32]::EnsureTopmost($script:SelfHwnd)
    }
  }
}

$trackTimer = New-Object System.Windows.Threading.DispatcherTimer
$trackTimer.Interval = [TimeSpan]::FromMilliseconds(120)
$trackTimer.Add_Tick({ Update-WindowPosition })

$contextTimer = New-Object System.Windows.Threading.DispatcherTimer
$contextTimer.Interval = [TimeSpan]::FromSeconds(2.5)
$contextTimer.Add_Tick({ Update-HudText })

$quotaTimer = New-Object System.Windows.Threading.DispatcherTimer
$quotaTimer.Interval = [TimeSpan]::FromMinutes(5)
$quotaTimer.Add_Tick({ Start-QuotaFetchAsync })

$window.Add_Loaded({
  $wa = [System.Windows.SystemParameters]::WorkArea
  $window.Left = ($wa.Width - $window.ActualWidth) / 2.0
  $window.Top = 4.0

  Update-HudText
  Start-QuotaFetchAsync
  Update-WindowPosition

  $trackTimer.Start()
  $contextTimer.Start()
  $quotaTimer.Start()
})

$window.Add_Closed({
  $trackTimer.Stop()
  $contextTimer.Stop()
  $quotaTimer.Stop()
  if ($script:TrayIcon) {
    $script:TrayIcon.Visible = $false
    $script:TrayIcon.Dispose()
  }
  if ($script:AppMutex) {
    try { $script:AppMutex.ReleaseMutex() } catch {}
    $script:AppMutex.Dispose()
  }
})

[void]$window.ShowDialog()
