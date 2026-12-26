$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$TargetDir = Join-Path $env:USERPROFILE '.gemini\config\plugins\antigravity-pulse'

if (-not (Test-Path (Join-Path $RepoRoot 'dist\server.mjs')) -or -not (Test-Path (Join-Path $RepoRoot 'dist\index.html'))) {
  Write-Host 'Building Antigravity Pulse...' -ForegroundColor Cyan
  Push-Location $RepoRoot
  try {
    if (-not (Test-Path (Join-Path $RepoRoot 'node_modules'))) {
      npm install
    }
    npm run build
  } finally {
    Pop-Location
  }
}

Write-Host "Installing Antigravity Pulse to $TargetDir ..." -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $TargetDir 'dist') | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $TargetDir 'assets') | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $TargetDir 'skills\pulse') | Out-Null

Copy-Item -Force (Join-Path $RepoRoot 'plugin.json') $TargetDir
Copy-Item -Force (Join-Path $RepoRoot 'mcp_config.json') $TargetDir
Copy-Item -Force (Join-Path $RepoRoot 'assets\logo.svg') (Join-Path $TargetDir 'assets\logo.svg')
Copy-Item -Force (Join-Path $RepoRoot 'skills\pulse\SKILL.md') (Join-Path $TargetDir 'skills\pulse\SKILL.md')
Copy-Item -Force (Join-Path $RepoRoot 'dist\server.mjs') (Join-Path $TargetDir 'dist\server.mjs')
Copy-Item -Force (Join-Path $RepoRoot 'dist\index.html') (Join-Path $TargetDir 'dist\index.html')

Write-Host 'Installed! Open Antigravity App -> Side Pane "+" -> Pulse.' -ForegroundColor Green
