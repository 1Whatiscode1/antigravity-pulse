$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$VbsPath = Join-Path $RepoRoot 'hud\Launch-PulseHUD.vbs'
Start-Process 'wscript.exe' -ArgumentList "`"$VbsPath`""
Write-Host 'Antigravity Pulse HUD started in background.' -ForegroundColor Green
