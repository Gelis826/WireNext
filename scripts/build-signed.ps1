<#
.SYNOPSIS
  Builds, dual-signs, and verifies WireNext HarmonyOS NEXT packages (Debug .hap / Release .app + .hap).

.DESCRIPTION
  Reads signing credentials from gitignored `signing/signing.local.json` (or -SigningConfig).
  Zero passwords, certificates, or profiles are stored in Git.
  See `scripts/signing.local.example.json` for the expected JSON schema.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\build-signed.ps1 -Mode debug -SkipRust
  powershell -ExecutionPolicy Bypass -File scripts\build-signed.ps1 -Mode release -SkipRust
#>
param(
  [ValidateSet('debug', 'release', 'both')]
  [string]$Mode = 'both',
  [string]$SigningConfig = '',
  [string]$ToolsRoot = 'C:\Users\GelisX\orca\projects\orca-harmony\tools\command-line-tools',
  [string]$JavaExe = '',
  [switch]$SkipRust,
  [switch]$SkipBuild,
  [switch]$SkipVerify
)

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
$SigningDir = Join-Path $ProjectRoot 'signing'
$DistDir = Join-Path $ProjectRoot 'dist'

if (-not $SigningConfig) {
  $SigningConfig = Join-Path $SigningDir 'signing.local.json'
}
if (-not (Test-Path $SigningConfig)) {
  throw "Signing config not found: $SigningConfig. Copy scripts/signing.local.example.json to signing/signing.local.json and fill local paths/passwords."
}

$Cfg = Get-Content -Raw -Encoding UTF8 $SigningConfig | ConvertFrom-Json
$CfgDir = Split-Path -Parent (Resolve-Path $SigningConfig).Path

function Resolve-CfgPath([string]$RawPath) {
  if ([System.IO.Path]::IsPathRooted($RawPath)) {
    return $RawPath
  }
  return [System.IO.Path]::GetFullPath((Join-Path $CfgDir $RawPath))
}

$SdkDir = Join-Path $ToolsRoot 'sdk'
$BinDir = Join-Path $ToolsRoot 'bin'
$ToolchainsDir = Join-Path $SdkDir 'default\openharmony\toolchains'
$Hvigorw = Join-Path $BinDir 'hvigorw.bat'
$Ohpm = Join-Path $BinDir 'ohpm.bat'
$SignToolJar = Join-Path $ToolchainsDir 'lib\hap-sign-tool.jar'
$PackingToolJar = Join-Path $ToolchainsDir 'lib\app_packing_tool.jar'

if (-not $JavaExe) {
  $bundled = Join-Path $ToolsRoot 'tool\jre\bin\java.exe'
  if (Test-Path $bundled) {
    $JavaExe = $bundled
  } elseif (Test-Path 'C:\Users\GelisX\tools\jdk21\jdk-21.0.12.1+1\bin\java.exe') {
    $JavaExe = 'C:\Users\GelisX\tools\jdk21\jdk-21.0.12.1+1\bin\java.exe'
  } else {
    $JavaExe = 'java'
  }
}

$env:DEVECO_SDK_HOME = $SdkDir
$env:OHOS_SDK_HOME = Join-Path $SdkDir 'default\openharmony'
$env:NODE_HOME = Join-Path $ToolsRoot 'tool\node'
$env:PATH = "$env:NODE_HOME;$BinDir;$env:PATH"

$appJson = Get-Content -Raw -Encoding UTF8 (Join-Path $ProjectRoot 'AppScope\app.json5') | ConvertFrom-Json
$versionName = $appJson.app.versionName
$versionCode = $appJson.app.versionCode

New-Item -ItemType Directory -Force -Path $DistDir | Out-Null

function Assert-ToolSuccess([string]$Label) {
  if ($LASTEXITCODE -ne 0) {
    throw "$Label failed with exit code $LASTEXITCODE"
  }
}

function Ensure-OhpmAndRust {
  if (-not $SkipRust) {
    $arm = Join-Path $ProjectRoot 'entry\src\main\cpp\prebuilt\arm64-v8a\libwgcore.a'
    $x64 = Join-Path $ProjectRoot 'entry\src\main\cpp\prebuilt\x86_64\libwgcore.a'
    if (-not ((Test-Path $arm) -and (Test-Path $x64))) {
      powershell -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'build-rust.ps1') -Profile release -Arch all
      Assert-ToolSuccess 'build-rust.ps1'
    }
  }
  Push-Location $ProjectRoot
  try {
    & $Ohpm install --all
    Assert-ToolSuccess 'ohpm install'
  } finally {
    Pop-Location
  }
}

function Verify-SignedPackage([string]$PkgPath, [string]$Label) {
  if ($SkipVerify) { return }
  $verifyDir = Join-Path $DistDir '.verify-tmp'
  New-Item -ItemType Directory -Force -Path $verifyDir | Out-Null
  $outCert = Join-Path $verifyDir 'out-cert.cer'
  $outProf = Join-Path $verifyDir 'out-profile.p7b'
  try {
    Write-Host "=== Verifying $Label ==="
    & $JavaExe -jar $SignToolJar verify-app `
      -inFile $PkgPath `
      -outCertChain $outCert `
      -outProfile $outProf
    Assert-ToolSuccess "verify-app ($Label)"
    Write-Host "PASS verify-app: $PkgPath"
  } finally {
    Remove-Item -Recurse -Force $verifyDir -ErrorAction SilentlyContinue
  }
}

function Build-DebugSigned {
  $dc = $Cfg.debug
  if (-not $dc) { throw 'Missing "debug" section in signing config.' }
  $ks = Resolve-CfgPath $dc.keystoreFile
  $cert = Resolve-CfgPath $dc.appCertFile
  $prof = Resolve-CfgPath $dc.profileFile
  foreach ($f in @($ks, $cert, $prof)) {
    if (-not (Test-Path $f)) { throw "Debug signing file missing: $f" }
  }

  if (-not $SkipBuild) {
    Push-Location $ProjectRoot
    try {
      Write-Host "=== hvigorw assembleHap (debug) ==="
      & $Hvigorw assembleHap --mode module -p module=entry@default -p product=default -p buildMode=debug --no-daemon
      Assert-ToolSuccess 'hvigorw assembleHap (debug)'
    } finally {
      Pop-Location
    }
  }

  $unsignedHap = Join-Path $ProjectRoot 'entry\build\default\outputs\default\entry-default-unsigned.hap'
  if (-not (Test-Path $unsignedHap)) {
    throw "Unsigned debug HAP not found: $unsignedHap"
  }
  $signedHap = Join-Path $DistDir "wirenext-v$versionName-b$versionCode-debug-signed.hap"
  $keyPwd = if ($dc.keyPwd) { $dc.keyPwd } else { $dc.keystorePwd }

  Write-Host "=== Signing Debug HAP ==="
  & $JavaExe -jar $SignToolJar sign-app `
    -mode localSign `
    -keyAlias $dc.keyAlias `
    -keyPwd $keyPwd `
    -keystoreFile $ks `
    -keystorePwd $dc.keystorePwd `
    -appCertFile $cert `
    -profileFile $prof `
    -signAlg SHA256withECDSA `
    -inFile $unsignedHap `
    -outFile $signedHap
  Assert-ToolSuccess 'sign-app (debug hap)'

  Verify-SignedPackage $signedHap 'Debug HAP'
  $mb = [math]::Round((Get-Item $signedHap).Length / 1MB, 2)
  Write-Host "Debug signed HAP ready ($mb MB): $signedHap"
}

function Build-ReleaseSigned {
  $rc = $Cfg.release
  if (-not $rc) { throw 'Missing "release" section in signing config.' }
  $ks = Resolve-CfgPath $rc.keystoreFile
  $cert = Resolve-CfgPath $rc.appCertFile
  $prof = Resolve-CfgPath $rc.profileFile
  foreach ($f in @($ks, $cert, $prof)) {
    if (-not (Test-Path $f)) { throw "Release signing file missing: $f" }
  }

  if (-not $SkipBuild) {
    Push-Location $ProjectRoot
    try {
      Write-Host "=== hvigorw assembleApp (release) ==="
      & $Hvigorw assembleApp --mode project -p product=default -p buildMode=release --no-daemon
      Assert-ToolSuccess 'hvigorw assembleApp (release)'
    } finally {
      Pop-Location
    }
  }

  $appOutDir = Join-Path $ProjectRoot 'build\outputs\default'
  $hapOutDir = Join-Path $ProjectRoot 'entry\build\default\outputs\default'
  $unsignedHap = Join-Path $hapOutDir 'entry-default-unsigned.hap'
  $packInfo = Join-Path $appOutDir 'pack.info'
  $pacJson = Join-Path $appOutDir 'pac.json'
  if (-not (Test-Path $unsignedHap)) { throw "Unsigned release HAP not found: $unsignedHap" }
  if (-not (Test-Path $packInfo)) { throw "pack.info not found: $packInfo" }

  $keyPwd = if ($rc.keyPwd) { $rc.keyPwd } else { $rc.keystorePwd }
  $signedHap = Join-Path $DistDir "wirenext-v$versionName-b$versionCode-release-signed.hap"
  $signedApp = Join-Path $DistDir "wirenext-v$versionName-b$versionCode-release-signed.app"
  $tmpDir = Join-Path $DistDir '.tmp-release-pack'
  New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
  $packedUnsignedApp = Join-Path $tmpDir 'wirenext-release-packed-unsigned.app'
  $innerHapForPack = Join-Path $tmpDir 'entry-default.hap'

  try {
    Write-Host "=== Step A: Signing inner Release HAP (-signCode 1) ==="
    & $JavaExe -jar $SignToolJar sign-app `
      -mode localSign `
      -keyAlias $rc.keyAlias `
      -keyPwd $keyPwd `
      -keystoreFile $ks `
      -keystorePwd $rc.keystorePwd `
      -appCertFile $cert `
      -profileFile $prof `
      -signAlg SHA256withECDSA `
      -signCode 1 `
      -inFile $unsignedHap `
      -outFile $signedHap
    Assert-ToolSuccess 'sign-app (release inner hap)'

    # Inner HAP filename inside .app MUST match pack.info packages[].name ("entry-default.hap")
    Copy-Item -Force $signedHap $innerHapForPack

    Write-Host "=== Step B: Repacking signed entry-default.hap into Release .app ==="
    $packArgs = @(
      '-jar', $PackingToolJar,
      '--mode', 'app',
      '--hap-path', $innerHapForPack,
      '--pack-info-path', $packInfo,
      '--out-path', $packedUnsignedApp,
      '--force', 'true'
    )
    if (Test-Path $pacJson) {
      $packArgs += @('--pac-json-path', $pacJson)
    }
    & $JavaExe @packArgs
    Assert-ToolSuccess 'app_packing_tool (release app)'

    Write-Host "=== Step C: Signing outer Release .app ==="
    & $JavaExe -jar $SignToolJar sign-app `
      -mode localSign `
      -keyAlias $rc.keyAlias `
      -keyPwd $keyPwd `
      -keystoreFile $ks `
      -keystorePwd $rc.keystorePwd `
      -appCertFile $cert `
      -profileFile $prof `
      -signAlg SHA256withECDSA `
      -inFile $packedUnsignedApp `
      -outFile $signedApp
    Assert-ToolSuccess 'sign-app (release outer app)'
  } finally {
    Remove-Item -Recurse -Force $tmpDir -ErrorAction SilentlyContinue
  }

  Verify-SignedPackage $signedHap 'Release HAP'
  Verify-SignedPackage $signedApp 'Release APP'
  $hapMb = [math]::Round((Get-Item $signedHap).Length / 1MB, 2)
  $appMb = [math]::Round((Get-Item $signedApp).Length / 1MB, 2)
  Write-Host "Release signed HAP ready ($hapMb MB): $signedHap"
  Write-Host "Release signed APP ready ($appMb MB): $signedApp"
}

if (-not $SkipBuild) {
  Ensure-OhpmAndRust
}
if ($Mode -eq 'debug' -or $Mode -eq 'both') {
  Build-DebugSigned
}
if ($Mode -eq 'release' -or $Mode -eq 'both') {
  Build-ReleaseSigned
}
