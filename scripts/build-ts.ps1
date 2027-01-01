param(
  [ValidateSet('all', 'aarch64', 'x86_64')]
  [string]$Arch = 'all',
  [string]$SdkRoot = 'C:\Users\GelisX\orca\projects\orca-harmony\tools\command-line-tools\sdk\default\openharmony',
  [string]$GoExe = ''
)

$ErrorActionPreference = 'Stop'

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$EngineDir = Join-Path $ProjectRoot 'engines\ts-engine'
$ShimDir = (Join-Path $EngineDir 'android-shim') -replace '\\', '/'

if (-not $GoExe) {
  $found = Get-Command go.exe -ErrorAction SilentlyContinue
  if ($found) {
    $GoExe = $found.Source
  } else {
    throw "go.exe not found. Install Go 1.27.4+ or pass -GoExe <path>."
  }
}

$NativeRoot = Join-Path $SdkRoot 'native'
$LlvmBin = Join-Path $NativeRoot 'llvm\bin'
$Sysroot = (Join-Path $NativeRoot 'sysroot') -replace '\\', '/'
$Clang = (Join-Path $LlvmBin 'clang.exe') -replace '\\', '/'
$LlvmAr = Join-Path $LlvmBin 'llvm-ar.exe'
$LlvmStrip = Join-Path $LlvmBin 'llvm-strip.exe'
$LlvmReadobj = Join-Path $LlvmBin 'llvm-readobj.exe'

if (-not (Test-Path $Clang)) {
  throw "OHOS clang not found at $Clang"
}

$OmitTags = @(
  'netgo','osusergo',
  'ts_omit_ace','ts_omit_acme','ts_omit_advertiseexitnode','ts_omit_advertiseroutes',
  'ts_omit_androidbin','ts_omit_androiddns','ts_omit_appconnectors','ts_omit_aws',
  'ts_omit_bird','ts_omit_c2n','ts_omit_captiveportal','ts_omit_capture',
  'ts_omit_cliconndiag','ts_omit_clientmetrics','ts_omit_clientupdate','ts_omit_cloud',
  'ts_omit_colorable','ts_omit_completion','ts_omit_completion_scripts','ts_omit_conn25',
  'ts_omit_connreject','ts_omit_dbus','ts_omit_debug','ts_omit_debugeventbus',
  'ts_omit_debugportmapper','ts_omit_desktop_sessions','ts_omit_dnsresolvecache',
  'ts_omit_doctor','ts_omit_drive','ts_omit_exitnodehealth','ts_omit_favorites',
  'ts_omit_flashappliance','ts_omit_gro','ts_omit_hujsonconf','ts_omit_identityfederation',
  'ts_omit_iptables','ts_omit_kube','ts_omit_linkspeed','ts_omit_linuxdnsfight',
  'ts_omit_listenrawdisco','ts_omit_logtail','ts_omit_netlog','ts_omit_netstack',
  'ts_omit_networkmanager','ts_omit_oauthkey','ts_omit_osrouter','ts_omit_outboundproxy',
  'ts_omit_peerapiclient','ts_omit_peerapiserver','ts_omit_portlist','ts_omit_posture',
  'ts_omit_qrcodes','ts_omit_relayserver','ts_omit_remoteconfig','ts_omit_resolved',
  'ts_omit_routecheck','ts_omit_runtimemetrics','ts_omit_sdnotify','ts_omit_serve',
  'ts_omit_serviceclientprefs','ts_omit_ssh','ts_omit_synology','ts_omit_syslog',
  'ts_omit_syspolicy','ts_omit_systray','ts_omit_taildrop','ts_omit_tailnetlock',
  'ts_omit_tap','ts_omit_tpm','ts_omit_tundevstats','ts_omit_udptransport',
  'ts_omit_unixsocketidentity','ts_omit_useproxy','ts_omit_wakeonlan','ts_omit_webbrowser',
  'ts_omit_webclient'
) -join ','

$targets = @()
if ($Arch -eq 'all' -or $Arch -eq 'aarch64') {
  $targets += @{ GoArch = 'arm64'; Abi = 'arm64-v8a'; Triple = 'aarch64-linux-ohos' }
}
if ($Arch -eq 'all' -or $Arch -eq 'x86_64') {
  $targets += @{ GoArch = 'amd64'; Abi = 'x86_64'; Triple = 'x86_64-linux-ohos' }
}

Push-Location $EngineDir
$tmpRoot = Join-Path ([IO.Path]::GetTempPath()) "ts_ohos_build_$PID"
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null
try {
  # Empty liblog.a satisfies Go cgo's hardcoded -llog on GOOS=android (zero runtime dep).
  $stubLogLib = Join-Path $tmpRoot 'liblog.a'
  & $LlvmAr rcs $stubLogLib | Out-Null
  $tmpRootPosix = $tmpRoot -replace '\\', '/'

  # GOOS=android eliminates PT_TLS / STATIC_TLS / R_*_TPOFF64 so OHOS musl dlopen()
  # loads libts_engine.so cleanly, and exposes netns.SetAndroidProtectFunc() natively.
  $env:GOOS = 'android'
  $env:CGO_ENABLED = '1'
  foreach ($t in $targets) {
    Write-Host "=== Building libts_engine.so ($($t.Abi), TLS-free musl dlopen) ==="
    $env:GOARCH = $t.GoArch
    $env:CC = "$Clang --target=$($t.Triple) --sysroot=$Sysroot"
    $env:CGO_CFLAGS = "-D__MUSL__ -fPIC -I$ShimDir"
    $env:CGO_LDFLAGS = "--target=$($t.Triple) --sysroot=$Sysroot -L$tmpRootPosix -Wl,-soname,libts_engine.so"

    $dstDir = Join-Path $ProjectRoot "entry\libs\$($t.Abi)"
    New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
    $rawSo = Join-Path $tmpRoot "libts_engine_$($t.Abi).so"
    $dstSo = Join-Path $dstDir 'libts_engine.so'
    & $GoExe build -buildmode=c-shared -trimpath -tags $OmitTags -ldflags='-s -w' -o $rawSo .
    if ($LASTEXITCODE -ne 0) {
      throw "go build libts_engine.so failed for $($t.Abi) (exit $LASTEXITCODE)"
    }
    & $LlvmStrip -s -o $dstSo $rawSo
    if ($LASTEXITCODE -ne 0) {
      throw "llvm-strip failed for $rawSo"
    }
    $mb = [math]::Round((Get-Item $dstSo).Length / 1MB, 2)
    Write-Host "Built libts_engine.so ($($t.Abi)): ${mb} MB -> $dstSo"
    if (Test-Path $LlvmReadobj) {
      & $LlvmReadobj --needed-libs $dstSo
    }
  }
} finally {
  if (Test-Path $tmpRoot) {
    Remove-Item -Recurse -Force $tmpRoot -ErrorAction SilentlyContinue
  }
  Pop-Location
}
