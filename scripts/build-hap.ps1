param(
  [ValidateSet('debug', 'release')]
  [string]$BuildMode = 'debug',
  [string]$ToolsRoot = 'C:\Users\GelisX\orca\projects\orca-harmony\tools\command-line-tools',
  [switch]$SkipRust
)

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot

if (-not $SkipRust) {
  powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'build-rust.ps1') -Profile release -Arch all
}

$env:DEVECO_SDK_HOME = Join-Path $ToolsRoot 'sdk'
$env:OHOS_SDK_HOME = Join-Path $ToolsRoot 'sdk\default\openharmony'
$env:NODE_HOME = Join-Path $ToolsRoot 'tool\node'
$env:PATH = "$env:NODE_HOME;$(Join-Path $ToolsRoot 'bin');$env:PATH"

$Ohpm = Join-Path $ToolsRoot 'bin\ohpm.bat'
$Hvigorw = Join-Path $ToolsRoot 'bin\hvigorw.bat'

Push-Location $ProjectRoot
try {
  Write-Host "=== ohpm install ==="
  & $Ohpm install --all
  if ($LASTEXITCODE -ne 0) {
    throw "ohpm install failed ($LASTEXITCODE)"
  }

  Write-Host "=== hvigorw assembleHap ($BuildMode) ==="
  & $Hvigorw assembleHap --mode module -p product=default -p buildMode=$BuildMode --no-daemon
  if ($LASTEXITCODE -ne 0) {
    throw "hvigorw assembleHap failed ($LASTEXITCODE)"
  }

  $hap = Join-Path $ProjectRoot "entry\build\default\outputs\default\entry-default-unsigned.hap"
  if (-not (Test-Path $hap)) {
    throw "Unsigned HAP not found: $hap"
  }
  $sizeMB = [math]::Round((Get-Item $hap).Length / 1MB, 2)
  Write-Host "Built unsigned HAP ($sizeMB MB): $hap"
} finally {
  Pop-Location
}
