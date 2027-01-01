param(
  [ValidateSet('debug', 'release')]
  [string]$Profile = 'release',
  [ValidateSet('all', 'x86_64', 'aarch64')]
  [string]$Arch = 'all',
  [ValidateSet('all', 'wg', 'ovpn', 'et')]
  [string]$Engine = 'all',
  [string]$SdkRoot = 'C:\Users\GelisX\orca\projects\orca-harmony\tools\command-line-tools\sdk\default\openharmony',
  [string]$LlvmMingwBin = '',
  [string]$ProtocExe = ''
)

$ErrorActionPreference = 'Stop'

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$RustDir = Join-Path $ProjectRoot 'rust'
$CargoExe = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
$RustupExe = Join-Path $env:USERPROFILE '.cargo\bin\rustup.exe'

if (-not (Test-Path $CargoExe)) {
  throw "cargo.exe not found at $CargoExe"
}

$NativeRoot = Join-Path $SdkRoot 'native'
$LlvmBin = Join-Path $NativeRoot 'llvm\bin'
$CmakeBin = Join-Path $NativeRoot 'build-tools\cmake\bin'
$Sysroot = Join-Path $NativeRoot 'sysroot'
$Clang = (Join-Path $LlvmBin 'clang.exe') -replace '\\', '/'
$ClangXx = (Join-Path $LlvmBin 'clang++.exe') -replace '\\', '/'
$LlvmAr = (Join-Path $LlvmBin 'llvm-ar.exe') -replace '\\', '/'
$LlvmRanlib = (Join-Path $LlvmBin 'llvm-ranlib.exe') -replace '\\', '/'
$LlvmStrip = Join-Path $LlvmBin 'llvm-strip.exe'
$LlvmReadobj = Join-Path $LlvmBin 'llvm-readobj.exe'
$SysrootPosix = $Sysroot -replace '\\', '/'

if (-not (Test-Path $Clang)) {
  throw "OHOS clang not found at $Clang"
}
if (-not (Test-Path $Sysroot)) {
  throw "OHOS sysroot not found at $Sysroot"
}

# Prefer gnullvm + llvm-mingw when available (avoids rustup windows-gnu dlltool missing as.exe on raw-dylib crates).
$UseGnullvm = $false
if (Test-Path $RustupExe) {
  $tcList = & $RustupExe toolchain list 2>$null
  if ($tcList -match 'stable-x86_64-pc-windows-gnullvm') {
    if ($LlvmMingwBin -and (Test-Path $LlvmMingwBin)) {
      $UseGnullvm = $true
    } elseif ($env:LLVM_MINGW_BIN -and (Test-Path $env:LLVM_MINGW_BIN)) {
      $LlvmMingwBin = $env:LLVM_MINGW_BIN
      $UseGnullvm = $true
    } else {
      $found = Get-Command x86_64-w64-mingw32-clang.exe -ErrorAction SilentlyContinue
      if ($found) {
        $LlvmMingwBin = Split-Path -Parent $found.Source
        $UseGnullvm = $true
      }
    }
  }
}

$ExtraBins = @("$env:USERPROFILE\.cargo\bin")
if ($UseGnullvm) {
  $env:RUSTUP_TOOLCHAIN = 'stable-x86_64-pc-windows-gnullvm'
  $ExtraBins += $LlvmMingwBin
  Write-Host "Using host Rust toolchain: stable-x86_64-pc-windows-gnullvm ($LlvmMingwBin)"
} else {
  $GnuBin = "$env:USERPROFILE\.rustup\toolchains\stable-x86_64-pc-windows-gnu\lib\rustlib\x86_64-pc-windows-gnu\bin\self-contained"
  $ExtraBins += $GnuBin
  Write-Host "Using host Rust toolchain: stable-x86_64-pc-windows-gnu"
}
if (Test-Path $CmakeBin) {
  $ExtraBins += $CmakeBin
}
$ExtraBins += $LlvmBin
$env:PATH = ($ExtraBins -join ';') + ";$env:PATH"

$env:OHOS_SDK_NATIVE = $NativeRoot
$env:LIBCLANG_PATH = $LlvmBin
if (Test-Path (Join-Path $CmakeBin 'ninja.exe')) {
  $env:CMAKE_GENERATOR = 'Ninja'
}
if ($ProtocExe -and (Test-Path $ProtocExe)) {
  $env:PROTOC = $ProtocExe
}

$targets = @()
if ($Arch -eq 'all' -or $Arch -eq 'aarch64') {
  $targets += @{
    RustTarget = 'aarch64-unknown-linux-ohos'
    Abi = 'arm64-v8a'
    ClangTarget = 'aarch64-linux-ohos'
    EnvSuffix = 'aarch64_unknown_linux_ohos'
    LinkerEnv = 'CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER'
  }
}
if ($Arch -eq 'all' -or $Arch -eq 'x86_64') {
  $targets += @{
    RustTarget = 'x86_64-unknown-linux-ohos'
    Abi = 'x86_64'
    ClangTarget = 'x86_64-linux-ohos'
    EnvSuffix = 'x86_64_unknown_linux_ohos'
    LinkerEnv = 'CARGO_TARGET_X86_64_UNKNOWN_LINUX_OHOS_LINKER'
  }
}

$profileFlag = @()
if ($Profile -eq 'release') {
  $profileFlag += '--release'
}

function Copy-StrippedSo($Src, $Dst) {
  $dstDir = Split-Path -Parent $Dst
  New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
  if (Test-Path $LlvmStrip) {
    & $LlvmStrip -s -o $Dst $Src
    if ($LASTEXITCODE -ne 0) {
      throw "llvm-strip failed for $Src"
    }
  } else {
    Copy-Item -Force $Src $Dst
  }
  $rawMB = [math]::Round((Get-Item $Src).Length / 1MB, 2)
  $stripMB = [math]::Round((Get-Item $Dst).Length / 1MB, 2)
  Write-Host "Copied $(Split-Path -Leaf $Dst): raw=${rawMB}MB stripped=${stripMB}MB -> $dstDir"
  if (Test-Path $LlvmReadobj) {
    & $LlvmReadobj --needed-libs $Dst | Select-String 'NeededLibraries|\.so|\]'
  }
}

Push-Location $RustDir
try {
  foreach ($t in $targets) {
    $s = $t.EnvSuffix
    $cFlags = "--target=$($t.ClangTarget) --sysroot=$SysrootPosix -D__MUSL__ -fPIC"
    Set-Item -Path "Env:CC_$s" -Value $Clang
    Set-Item -Path "Env:CXX_$s" -Value $ClangXx
    Set-Item -Path "Env:AR_$s" -Value $LlvmAr
    Set-Item -Path "Env:RANLIB_$s" -Value $LlvmRanlib
    Set-Item -Path "Env:CFLAGS_$s" -Value $cFlags
    Set-Item -Path "Env:CXXFLAGS_$s" -Value $cFlags
    Set-Item -Path "Env:BINDGEN_EXTRA_CLANG_ARGS" -Value "--target=$($t.ClangTarget) --sysroot=$SysrootPosix"
    Set-Item -Path "Env:$($t.LinkerEnv)" -Value $Clang
    Set-Item -Path "Env:CARGO_TARGET_$($s.ToUpper())_RUSTFLAGS" -Value "-C link-arg=--target=$($t.ClangTarget) -C link-arg=--sysroot=$SysrootPosix"

    if ($Engine -eq 'all' -or $Engine -eq 'wg') {
      Write-Host "=== Building wgcore ($Profile) for $($t.RustTarget) -> $($t.Abi) ==="
      & $CargoExe build -p wgcore --lib @profileFlag --target $t.RustTarget
      if ($LASTEXITCODE -ne 0) {
        throw "cargo build wgcore failed for $($t.RustTarget) (exit $LASTEXITCODE)"
      }
      $srcLib = Join-Path $RustDir "target\$($t.RustTarget)\$Profile\libwgcore.a"
      $dstDir = Join-Path $ProjectRoot "entry\src\main\cpp\prebuilt\$($t.Abi)"
      New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
      Copy-Item -Force $srcLib (Join-Path $dstDir 'libwgcore.a')
      $sizeMB = [math]::Round((Get-Item $srcLib).Length / 1MB, 2)
      Write-Host "Copied libwgcore.a ($sizeMB MB) -> $dstDir"
    }

    if ($Engine -eq 'all' -or $Engine -eq 'ovpn') {
      Write-Host "=== Building ovpn-engine ($Profile) for $($t.RustTarget) -> $($t.Abi) ==="
      & $CargoExe build -p ovpn-engine --lib @profileFlag --target $t.RustTarget
      if ($LASTEXITCODE -ne 0) {
        throw "cargo build ovpn-engine failed for $($t.RustTarget) (exit $LASTEXITCODE)"
      }
      $srcSo = Join-Path $RustDir "target\$($t.RustTarget)\$Profile\libovpn_engine.so"
      $dstSo = Join-Path $ProjectRoot "entry\libs\$($t.Abi)\libovpn_engine.so"
      Copy-StrippedSo $srcSo $dstSo
    }

    if ($Engine -eq 'all' -or $Engine -eq 'et') {
      Write-Host "=== Building et-engine ($Profile) for $($t.RustTarget) -> $($t.Abi) ==="
      & $CargoExe build -p et-engine --lib @profileFlag --target $t.RustTarget
      if ($LASTEXITCODE -ne 0) {
        throw "cargo build et-engine failed for $($t.RustTarget) (exit $LASTEXITCODE)"
      }
      $srcSo = Join-Path $RustDir "target\$($t.RustTarget)\$Profile\libet_engine.so"
      $dstSo = Join-Path $ProjectRoot "entry\libs\$($t.Abi)\libet_engine.so"
      Copy-StrippedSo $srcSo $dstSo
    }
  }
} finally {
  Pop-Location
}
