param(
  [ValidateSet('debug', 'release')]
  [string]$Profile = 'release',
  [ValidateSet('all', 'x86_64', 'aarch64')]
  [string]$Arch = 'all',
  [string]$SdkRoot = 'C:\Users\GelisX\orca\projects\orca-harmony\tools\command-line-tools\sdk\default\openharmony'
)

$ErrorActionPreference = 'Stop'

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$RustDir = Join-Path $ProjectRoot 'rust'
$CargoExe = Join-Path $env:USERPROFILE '.cargo\bin\cargo.exe'
$RustupExe = Join-Path $env:USERPROFILE '.cargo\bin\rustup.exe'

if (-not (Test-Path $CargoExe)) {
  throw "cargo.exe not found at $CargoExe"
}

$LlvmBin = Join-Path $SdkRoot 'native\llvm\bin'
$Sysroot = Join-Path $SdkRoot 'native\sysroot'
$Clang = (Join-Path $LlvmBin 'clang.exe') -replace '\\', '/'
$LlvmAr = (Join-Path $LlvmBin 'llvm-ar.exe') -replace '\\', '/'
$SysrootPosix = $Sysroot -replace '\\', '/'

if (-not (Test-Path $Clang)) {
  throw "OHOS clang not found at $Clang"
}
if (-not (Test-Path $Sysroot)) {
  throw "OHOS sysroot not found at $Sysroot"
}

# Prepend cargo bin, self-contained GNU bin (for host proc-macros/build scripts), and OHOS llvm bin
$GnuBin = "$env:USERPROFILE\.rustup\toolchains\stable-x86_64-pc-windows-gnu\lib\rustlib\x86_64-pc-windows-gnu\bin\self-contained"
$env:PATH = "$env:USERPROFILE\.cargo\bin;$GnuBin;$LlvmBin;$env:PATH"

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

$cargoArgs = @('build', '--lib')
if ($Profile -eq 'release') {
  $cargoArgs += '--release'
}

Push-Location $RustDir
try {
  foreach ($t in $targets) {
    Write-Host "=== Building wgcore ($Profile) for $($t.RustTarget) -> $($t.Abi) ==="
    $s = $t.EnvSuffix
    $cFlags = "--target=$($t.ClangTarget) --sysroot=$SysrootPosix -D__MUSL__ -fPIC"
    Set-Item -Path "Env:CC_$s" -Value $Clang
    Set-Item -Path "Env:CXX_$s" -Value ((Join-Path $LlvmBin 'clang++.exe') -replace '\\', '/')
    Set-Item -Path "Env:AR_$s" -Value $LlvmAr
    Set-Item -Path "Env:RANLIB_$s" -Value ((Join-Path $LlvmBin 'llvm-ranlib.exe') -replace '\\', '/')
    Set-Item -Path "Env:CFLAGS_$s" -Value $cFlags
    Set-Item -Path "Env:CXXFLAGS_$s" -Value $cFlags
    Set-Item -Path "Env:$($t.LinkerEnv)" -Value $Clang
    Set-Item -Path "Env:CARGO_TARGET_$($s.ToUpper())_RUSTFLAGS" -Value "-C link-arg=--target=$($t.ClangTarget) -C link-arg=--sysroot=$SysrootPosix"

    & $CargoExe @cargoArgs --target $t.RustTarget
    if ($LASTEXITCODE -ne 0) {
      throw "cargo build failed for $($t.RustTarget) (exit $LASTEXITCODE)"
    }

    $srcLib = Join-Path $RustDir "target\$($t.RustTarget)\$Profile\libwgcore.a"
    if (-not (Test-Path $srcLib)) {
      throw "Expected static library not found: $srcLib"
    }

    $dstDir = Join-Path $ProjectRoot "entry\src\main\cpp\prebuilt\$($t.Abi)"
    New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
    Copy-Item -Force $srcLib (Join-Path $dstDir 'libwgcore.a')
    $sizeMB = [math]::Round((Get-Item $srcLib).Length / 1MB, 2)
    Write-Host "Copied libwgcore.a ($sizeMB MB) -> $dstDir"
  }
} finally {
  Pop-Location
}
