param(
  [ValidateSet('all', 'aarch64', 'x86_64')]
  [string]$Arch = 'all',
  [string]$SdkRoot = 'C:\Users\GelisX\orca\projects\orca-harmony\tools\command-line-tools\sdk\default\openharmony',
  [string]$DockerImage = 'wirenext-oc-probe:local',
  [string]$CacheSrcDir = '',
  [switch]$RunTests
)

$ErrorActionPreference = 'Stop'

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$NativeRoot = Join-Path $SdkRoot 'native'
$Sysroot = Join-Path $NativeRoot 'sysroot'

if (-not (Test-Path $Sysroot)) {
  throw "OHOS sysroot not found at $Sysroot"
}

$RtStage = Join-Path ([IO.Path]::GetTempPath()) "wirenext_ohos_rt_$PID"
$ContainerName = "wirenext-oc-build-$PID"
try {
  foreach ($triple in @('aarch64-linux-ohos', 'x86_64-linux-ohos')) {
    $dir = Join-Path $RtStage $triple
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Copy-Item -Force "$NativeRoot\llvm\lib\clang\15.0.4\lib\$triple\*" $dir
    Copy-Item -Force "$NativeRoot\llvm\lib\$triple\libunwind.a" $dir
  }

  $StageWork = Join-Path ([IO.Path]::GetTempPath()) "wirenext_oc_stage_$PID"
  New-Item -ItemType Directory -Force -Path "$StageWork\engines", "$StageWork\scripts" | Out-Null
  Copy-Item -Recurse -Force "$ProjectRoot\engines\oc-engine" "$StageWork\engines\oc-engine"
  Copy-Item -Force "$ProjectRoot\scripts\build-openconnect.sh" "$StageWork\scripts\build-openconnect.sh"

  $cmd = "set -e; tr -d '\r' < /work/scripts/build-openconnect.sh > /tmp/build-oc.sh && chmod +x /tmp/build-oc.sh && /tmp/build-oc.sh --arch $Arch --work /ocwork --project-root /work"
  if ($RunTests) {
    $cmd += " && clang -O2 -I/work/engines/oc-engine /work/engines/oc-engine/oc_helpers.c /work/engines/oc-engine/test_oc_helpers.c -o /tmp/test_oc_helpers && /tmp/test_oc_helpers"
  }

  docker rm -f $ContainerName 2>$null | Out-Null
  docker create --name $ContainerName $DockerImage bash -c $cmd | Out-Null
  docker cp "$StageWork\." "${ContainerName}:/work/"
  docker cp $Sysroot "${ContainerName}:/ohos-sysroot"
  docker cp $RtStage "${ContainerName}:/ohos-rt"

  if ($CacheSrcDir -and (Test-Path $CacheSrcDir)) {
    $SrcStage = Join-Path ([IO.Path]::GetTempPath()) "wirenext_oc_src_$PID"
    New-Item -ItemType Directory -Force -Path "$SrcStage\src" | Out-Null
    Copy-Item -Force "$CacheSrcDir\*" "$SrcStage\src\"
    docker cp $SrcStage "${ContainerName}:/ocwork"
    Remove-Item -Recurse -Force $SrcStage -ErrorAction SilentlyContinue
  }
  Remove-Item -Recurse -Force $StageWork -ErrorAction SilentlyContinue

  docker start -a $ContainerName
  if ($LASTEXITCODE -ne 0) {
    throw "OpenConnect container build failed (exit $LASTEXITCODE)"
  }

  $abis = @()
  if ($Arch -eq 'all' -or $Arch -eq 'aarch64') { $abis += 'arm64-v8a' }
  if ($Arch -eq 'all' -or $Arch -eq 'x86_64') { $abis += 'x86_64' }
  foreach ($abi in $abis) {
    $dstDir = Join-Path $ProjectRoot "entry\libs\$abi"
    New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
    docker cp "${ContainerName}:/work/entry/libs/$abi/liboc_engine.so" (Join-Path $dstDir 'liboc_engine.so')
    $mb = [math]::Round((Get-Item (Join-Path $dstDir 'liboc_engine.so')).Length / 1MB, 2)
    Write-Host "Copied liboc_engine.so ($abi): ${mb} MB -> $dstDir"
  }
} finally {
  docker rm -f $ContainerName 2>$null | Out-Null
  if (Test-Path $RtStage) {
    Remove-Item -Recurse -Force $RtStage -ErrorAction SilentlyContinue
  }
}
