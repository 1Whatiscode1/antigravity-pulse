#requires -Version 5.1
<#
.SYNOPSIS
  Antigravity Pulse — Minimalist Always-on-Top Floating Top-Bar HUD for Windows.
.DESCRIPTION
  Docks a translucent floating pill into the empty top bar of Google Antigravity App,
  displaying live context window usage, prompt cache hit rate, and model quota without
  requiring any clicks. Automatically hides when Antigravity is not focused.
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
# Data Readers: Local transcript.jsonl (Context) + Official `agy usage --json`
# ---------------------------------------------------------------------------
function Format-Tokens([double]$n) {
  if ($n -ge 1000000) { return ('{0:N2}M' -f ($n / 1000000.0)) }
  if ($n -ge 1000)    { return ('{0:N1}K' -f ($n / 1000.0)) }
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

function Read-ContextSnapshot {
  $brainDir = if ($env:ANTIGRAVITY_BRAIN_DIR) { $env:ANTIGRAVITY_BRAIN_DIR } else { Join-Path $env:USERPROFILE '.gemini\antigravity\brain' }
  if (-not (Test-Path $brainDir)) {
    return @{ Available = $false }
  }

  $latestFile = $null
  $latestMtime = [DateTime]::MinValue

  try {
    foreach ($dir in [System.IO.Directory]::EnumerateDirectories($brainDir)) {
      $tp = Join-Path $dir '.system_generated\logs\transcript.jsonl'
      if ([System.IO.File]::Exists($tp)) {
        $wt = [System.IO.File]::GetLastWriteTimeUtc($tp)
        if ($wt -gt $latestMtime) {
          $latestMtime = $wt
          $latestFile = $tp
        }
      }
    }
  } catch {
    return @{ Available = $false }
  }

  if (-not $latestFile) {
    return @{ Available = $false }
  }

  $model = ''
  $inputTok = 0.0
  $cacheTok = 0.0
  $outputTok = 0.0
  $turns = 0

  try {
    # Open with FileShare.ReadWrite so we never block Antigravity from writing
    $fs = New-Object System.IO.FileStream($latestFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
    try {
      while (($line = $sr.ReadLine()) -ne $null) {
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
    return @{ Available = $false }
  }

  $meta = Resolve-ModelMeta $model
  $active = $inputTok + $cacheTok
  $win = [double]$meta.Window
  $pct = if ($win -gt 0) { [Math]::Min(100.0, [Math]::Round(($active / $win) * 100.0, 1)) } else { 0.0 }
  $cacheRate = if ($active -gt 0) { [Math]::Round(($cacheTok / $active) * 100.0, 0) } else { $null }

  return @{
    Available     = $true
    ModelLabel    = $meta.Label
    ActiveTokens  = $active
    ContextWindow = $win
    UsagePercent  = $pct
    CacheHitRate  = $cacheRate
    Turns         = $turns
    OutputTokens  = $outputTok
  }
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
    if ($d -gt 0) { return "${d}d${h}h" }
    if ($h -gt 0) { return "${h}h${m}m" }
    return "${m}m"
  } catch {
    return ''
  }
}

function Format-BucketShortLabel([string]$id, [string]$group) {
  $lower = ("$group $id").ToLowerInvariant()
  if ($lower -match '5h|5_hour|five_hour') { return '5h' }
  if ($lower -match '7d|7_day|week')       { return '7d' }
  if ($lower -match '24h|daily')           { return '24h' }
  if ($id) { return $id }
  return '额度'
}

# Background quota fetcher (runs asynchronously via Runspace so UI never blocks)
$script:QuotaState = [hashtable]::Synchronized(@{
  Status      = 'loading'   # loading | ok | cli_missing | not_logged_in | error
  Buckets     = @()
  PlanName    = ''
  FetchedAt   = $null
  ErrorMsg    = ''
  InFlight    = $false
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

      if ($parsedBuckets.Count -eq 0 -and $null -ne $data.PSObject.Properties['buckets'] -and $data.buckets) {
        foreach ($b in @($data.buckets)) {
          if ($null -eq $b.PSObject.Properties['remaining_fraction']) { continue }
          $frac = [Math]::Max(0.0, [Math]::Min(1.0, [double]$b.remaining_fraction))
          $bid = if ($b.id) { [string]$b.id } else { 'quota' }
          $rt = if ($b.reset_time) { [string]$b.reset_time } else { '' }
          [void]$parsedBuckets.Add(@{
            Id        = $bid
            Group     = ''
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
# WPF Floating Glass Pill UI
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
          CornerRadius="13"
          Background="#EA161B22"
          BorderBrush="#2CFFFFFF"
          BorderThickness="1"
          Padding="10,4,7,4"
          Height="26"
          Margin="4">
    <Border.Effect>
      <DropShadowEffect BlurRadius="10" ShadowDepth="2" Opacity="0.45" Color="#000000"/>
    </Border.Effect>

    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
      <!-- Live status dot -->
      <Ellipse x:Name="LiveDot" Width="6" Height="6" Fill="#34D399" VerticalAlignment="Center" Margin="0,0,6,0"/>

      <!-- Active model -->
      <TextBlock x:Name="TxtModel"
                 Text="Neon"
                 Foreground="#E6EDF3"
                 FontFamily="Segoe UI Variable Text, Segoe UI"
                 FontSize="11"
                 FontWeight="SemiBold"
                 VerticalAlignment="Center"/>

      <!-- Divider -->
      <Border Width="1" Height="11" Background="#24FFFFFF" Margin="8,0,8,0" VerticalAlignment="Center"/>

      <!-- Context section -->
      <TextBlock Text="上下文"
                 Foreground="#8B949E"
                 FontFamily="Segoe UI Variable Text, Segoe UI"
                 FontSize="10.5"
                 VerticalAlignment="Center"
                 Margin="0,0,5,0"/>
      <Border Width="42" Height="5" CornerRadius="2.5" Background="#24FFFFFF" VerticalAlignment="Center" Margin="0,0,5,0" ClipToBounds="True">
        <Border x:Name="CtxBar" HorizontalAlignment="Left" Width="4" Height="5" CornerRadius="2.5" Background="#34D399"/>
      </Border>
      <TextBlock x:Name="TxtCtxPct"
                 Text="0.0%"
                 Foreground="#34D399"
                 FontFamily="Cascadia Mono, Consolas"
                 FontSize="10.5"
                 FontWeight="SemiBold"
                 VerticalAlignment="Center"/>
      <TextBlock x:Name="TxtCtxDetail"
                 Text=" (0K) · 缓存 —"
                 Foreground="#8B949E"
                 FontFamily="Segoe UI Variable Text, Segoe UI"
                 FontSize="10.5"
                 VerticalAlignment="Center"/>

      <!-- Divider -->
      <Border Width="1" Height="11" Background="#24FFFFFF" Margin="8,0,8,0" VerticalAlignment="Center"/>

      <!-- Quota section: 5h + Weekly for active model family -->
      <TextBlock Text="5h"
                 Foreground="#8B949E"
                 FontFamily="Segoe UI Variable Text, Segoe UI"
                 FontSize="10.5"
                 VerticalAlignment="Center"
                 Margin="0,0,4,0"/>
      <Border x:Name="Quota5hTrack" Width="34" Height="5" CornerRadius="2.5" Background="#24FFFFFF" VerticalAlignment="Center" Margin="0,0,4,0" ClipToBounds="True">
        <Border x:Name="Quota5hBar" HorizontalAlignment="Left" Width="0" Height="5" CornerRadius="2.5" Background="#34D399"/>
      </Border>
      <TextBlock x:Name="TxtQuota5h"
                 Text="—"
                 Foreground="#C9D1D9"
                 FontFamily="Cascadia Mono, Consolas"
                 FontSize="10.5"
                 FontWeight="SemiBold"
                 VerticalAlignment="Center"/>
      <TextBlock x:Name="TxtQuota5hReset"
                 Text=""
                 Foreground="#6E7681"
                 FontFamily="Segoe UI Variable Text, Segoe UI"
                 FontSize="10"
                 VerticalAlignment="Center"
                 Margin="3,0,0,0"/>

      <TextBlock x:Name="TxtQuotaSep"
                 Text="·"
                 Foreground="#484F58"
                 FontSize="10.5"
                 VerticalAlignment="Center"
                 Margin="5,0,5,0"/>

      <TextBlock x:Name="LblQuotaWk"
                 Text="周"
                 Foreground="#8B949E"
                 FontFamily="Segoe UI Variable Text, Segoe UI"
                 FontSize="10.5"
                 VerticalAlignment="Center"
                 Margin="0,0,4,0"/>
      <Border x:Name="QuotaWkTrack" Width="34" Height="5" CornerRadius="2.5" Background="#24FFFFFF" VerticalAlignment="Center" Margin="0,0,4,0" ClipToBounds="True">
        <Border x:Name="QuotaWkBar" HorizontalAlignment="Left" Width="0" Height="5" CornerRadius="2.5" Background="#38BDF8"/>
      </Border>
      <TextBlock x:Name="TxtQuotaWk"
                 Text="—"
                 Foreground="#C9D1D9"
                 FontFamily="Cascadia Mono, Consolas"
                 FontSize="10.5"
                 FontWeight="SemiBold"
                 VerticalAlignment="Center"/>
      <TextBlock x:Name="TxtQuotaWkReset"
                 Text=""
                 Foreground="#6E7681"
                 FontFamily="Segoe UI Variable Text, Segoe UI"
                 FontSize="10"
                 VerticalAlignment="Center"
                 Margin="3,0,0,0"/>

      <!-- Refresh icon button -->
      <Button x:Name="BtnRefresh"
              Content="↻"
              ToolTip="刷新额度 (右键查看更多选项)"
              Width="18" Height="18"
              Margin="6,0,0,0"
              Padding="0"
              Foreground="#8B949E"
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
                      <Setter TargetName="bg" Property="Background" Value="#22FFFFFF"/>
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
$CtxBar          = $window.FindName('CtxBar')
$TxtCtxPct       = $window.FindName('TxtCtxPct')
$TxtCtxDetail    = $window.FindName('TxtCtxDetail')
$Quota5hTrack    = $window.FindName('Quota5hTrack')
$Quota5hBar      = $window.FindName('Quota5hBar')
$TxtQuota5h      = $window.FindName('TxtQuota5h')
$TxtQuota5hReset = $window.FindName('TxtQuota5hReset')
$TxtQuotaSep     = $window.FindName('TxtQuotaSep')
$LblQuotaWk      = $window.FindName('LblQuotaWk')
$QuotaWkTrack    = $window.FindName('QuotaWkTrack')
$QuotaWkBar      = $window.FindName('QuotaWkBar')
$TxtQuotaWk      = $window.FindName('TxtQuotaWk')
$TxtQuotaWkReset = $window.FindName('TxtQuotaWkReset')
$BtnRefresh      = $window.FindName('BtnRefresh')

$brushConverter = New-Object System.Windows.Media.BrushConverter
$BrushGood   = $brushConverter.ConvertFromString('#34D399')
$BrushBlue   = $brushConverter.ConvertFromString('#38BDF8')
$BrushWarn   = $brushConverter.ConvertFromString('#FBBF24')
$BrushDanger = $brushConverter.ConvertFromString('#FB7185')
$BrushMuted  = $brushConverter.ConvertFromString('#8B949E')
$BrushText   = $brushConverter.ConvertFromString('#C9D1D9')

function Get-ContextBrush([double]$pct) {
  if ($pct -ge 85) { return $BrushDanger }
  if ($pct -ge 60) { return $BrushWarn }
  return $BrushGood
}

function Get-QuotaBrush([double]$pct) {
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
    # Clicking pill when login is needed opens a terminal with `agy`
    Start-Process 'powershell.exe' -ArgumentList '-NoExit', '-Command', 'agy'
  }
})

$BtnRefresh.Add_Click({
  $TxtQuota5h.Text = '…'
  Start-QuotaFetchAsync
})

# Context Menu (shared actions with System Tray)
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
$bgBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 22, 27, 34))
$g.FillEllipse($bgBrush, 1, 1, 14, 14)
$dotBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 52, 211, 153))
$g.FillEllipse($dotBrush, 4, 4, 8, 8)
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
    $TxtCtxPct.Text = ('{0:N1}%' -f $pct)
    $TxtCtxPct.Foreground = $ctxBrush
    $CtxBar.Background = $ctxBrush
    $CtxBar.Width = [Math]::Max(2.0, [Math]::Min(42.0, 42.0 * ($pct / 100.0)))

    $tokStr = Format-Tokens $ctx.ActiveTokens
    $winStr = Format-Tokens $ctx.ContextWindow
    $cacheStr = if ($null -ne $ctx.CacheHitRate) { "缓存 $($ctx.CacheHitRate)%" } else { '缓存 —' }
    $TxtCtxDetail.Text = " ($tokStr) · $cacheStr"
    $tooltipLines.Add("模型: $($ctx.ModelLabel)")
    $tooltipLines.Add("上下文: $tokStr / $winStr ($($pct)%) · $cacheStr · $($ctx.Turns) 轮")
  } else {
    $LiveDot.Fill = $BrushMuted
    $TxtModel.Text = 'Idle'
    $TxtCtxPct.Text = '0%'
    $TxtCtxPct.Foreground = $BrushMuted
    $CtxBar.Width = 0
    $TxtCtxDetail.Text = ' (等待会话)'
    $tooltipLines.Add('上下文: 暂无本地对话日志')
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

    # 5h bucket
    $Quota5hTrack.Visibility = [System.Windows.Visibility]::Visible
    $p5 = [double]$b5h.Pct
    $br5 = Get-QuotaBrush $p5
    $Quota5hBar.Background = $br5
    $Quota5hBar.Width = [Math]::Max(2.0, [Math]::Min(34.0, 34.0 * ($p5 / 100.0)))
    $TxtQuota5h.Text = "$([int][Math]::Round($p5))%"
    $TxtQuota5h.Foreground = $br5
    $cd5 = Format-Countdown $b5h.ResetTime
    $TxtQuota5hReset.Text = if ($cd5) { "($cd5)" } else { '' }

    # Weekly bucket
    if ($null -ne $bWk) {
      $TxtQuotaSep.Visibility = [System.Windows.Visibility]::Visible
      $LblQuotaWk.Visibility = [System.Windows.Visibility]::Visible
      $QuotaWkTrack.Visibility = [System.Windows.Visibility]::Visible
      $TxtQuotaWk.Visibility = [System.Windows.Visibility]::Visible
      $TxtQuotaWkReset.Visibility = [System.Windows.Visibility]::Visible

      $pw = [double]$bWk.Pct
      $brw = Get-QuotaBrush $pw
      $QuotaWkBar.Background = $brw
      $QuotaWkBar.Width = [Math]::Max(2.0, [Math]::Min(34.0, 34.0 * ($pw / 100.0)))
      $TxtQuotaWk.Text = "$([int][Math]::Round($pw))%"
      $TxtQuotaWk.Foreground = $brw
      $cdw = Format-Countdown $bWk.ResetTime
      $TxtQuotaWkReset.Text = if ($cdw) { "($cdw)" } else { '' }
    } else {
      $TxtQuotaSep.Visibility = [System.Windows.Visibility]::Collapsed
      $LblQuotaWk.Visibility = [System.Windows.Visibility]::Collapsed
      $QuotaWkTrack.Visibility = [System.Windows.Visibility]::Collapsed
      $TxtQuotaWk.Visibility = [System.Windows.Visibility]::Collapsed
      $TxtQuotaWkReset.Visibility = [System.Windows.Visibility]::Collapsed
    }

    $tooltipLines.Add('')
    $tooltipLines.Add('全部模型额度明细:')
    foreach ($b in $qs.Buckets) {
      $grp = if ($b.Group) { "$($b.Group) · " } else { '' }
      $bl = Format-BucketShortLabel $b.Id $b.Group
      $bcd = Format-Countdown $b.ResetTime
      $bcdTxt = if ($bcd) { " ($bcd 后重置)" } else { '' }
      $tooltipLines.Add("  • $grp$bl : $($b.Pct)%$bcdTxt")
    }
  } else {
    $Quota5hTrack.Visibility = [System.Windows.Visibility]::Collapsed
    $TxtQuota5hReset.Text = ''
    $TxtQuotaSep.Visibility = [System.Windows.Visibility]::Collapsed
    $LblQuotaWk.Visibility = [System.Windows.Visibility]::Collapsed
    $QuotaWkTrack.Visibility = [System.Windows.Visibility]::Collapsed
    $TxtQuotaWk.Visibility = [System.Windows.Visibility]::Collapsed
    $TxtQuotaWkReset.Visibility = [System.Windows.Visibility]::Collapsed

    if ($qs.Status -eq 'ok') {
      $TxtQuota5h.Text = if ($qs.PlanName) { $qs.PlanName } else { '共享/按量' }
      $TxtQuota5h.Foreground = $BrushBlue
    } elseif ($qs.Status -eq 'not_logged_in') {
      $TxtQuota5h.Text = '点此登录 agy'
      $TxtQuota5h.Foreground = $BrushWarn
      $tooltipLines.Add('额度: 请在终端运行 agy 登录 Google 账号')
    } elseif ($qs.Status -eq 'cli_missing') {
      $TxtQuota5h.Text = '未装 agy'
      $TxtQuota5h.Foreground = $BrushMuted
    } elseif ($qs.Status -eq 'loading') {
      $TxtQuota5h.Text = '加载中…'
      $TxtQuota5h.Foreground = $BrushMuted
    } else {
      $TxtQuota5h.Text = '刷新失败'
      $TxtQuota5h.Foreground = $BrushDanger
      if ($qs.ErrorMsg) { $tooltipLines.Add("额度错误: $($qs.ErrorMsg)") }
    }
  }

  $tooltipLines.Add('')
  $tooltipLines.Add('提示: 右键菜单可解锁拖动 / 切换始终显示 / 开机自启')
  $PillBorder.ToolTip = ($tooltipLines -join "`n")
}

function Update-WindowPosition {
  $fg = [PulseWin32]::GetForegroundWindow()
  if ($fg -eq [IntPtr]::Zero) { return }

  # Don't hide while user interacts with our own HUD / context menu
  if ($fg -eq $script:SelfHwnd) { return }

  $procName = [PulseWin32]::GetProcessName($fg)
  $title = [PulseWin32]::GetTitle($fg)
  $isAntigravity = ($procName -match 'antigravity') -or ($title -match 'Antigravity')

  if ($isAntigravity -and -not [PulseWin32]::IsIconic($fg)) {
    $rect = New-Object PulseWin32+RECT
    if ([PulseWin32]::TryGetWindowBounds($fg, [ref]$rect)) {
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

      if ($window.Visibility -ne [System.Windows.Visibility]::Visible) {
        $window.Visibility = [System.Windows.Visibility]::Visible
      }

      $pillW = if ($window.ActualWidth -gt 0) { $window.ActualWidth } else { 360.0 }
      if ($null -ne $script:Prefs.customOffsetX -and $null -ne $script:Prefs.customOffsetY) {
        $targetLeft = $winLeft + [double]$script:Prefs.customOffsetX
        $targetTop = $winTop + [double]$script:Prefs.customOffsetY
      } else {
        # Dock centered right inside Antigravity's empty top bar
        $targetLeft = $winLeft + (($winWidth - $pillW) / 2.0)
        $targetTop = $winTop + 3.0
      }

      if ([Math]::Abs($window.Left - $targetLeft) -gt 0.5) { $window.Left = $targetLeft }
      if ([Math]::Abs($window.Top - $targetTop) -gt 0.5)   { $window.Top = $targetTop }
    }
  } else {
    if ($script:Prefs.onlyWhenAntigravityActive) {
      if ($window.Visibility -eq [System.Windows.Visibility]::Visible) {
        $window.Visibility = [System.Windows.Visibility]::Collapsed
      }
    } else {
      if ($window.Visibility -ne [System.Windows.Visibility]::Visible) {
        $window.Visibility = [System.Windows.Visibility]::Visible
      }
    }
  }
}

# Timers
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
  # Default position at top-center of primary screen before first lock-on
  $wa = [System.Windows.SystemParameters]::WorkArea
  $window.Left = ($wa.Width - $window.ActualWidth) / 2.0
  $window.Top = 6.0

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
