#!/usr/bin/env bash
set -euo pipefail

PROFILE="release"
ARCH="all"
ENGINE="all"
SDK_ROOT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      PROFILE="${2:-}"
      shift 2
      ;;
    --arch)
      ARCH="${2:-}"
      shift 2
      ;;
    --engine)
      ENGINE="${2:-}"
      shift 2
      ;;
    --sdk-root)
      SDK_ROOT="${2:-}"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--profile release|debug] [--arch all|aarch64|x86_64] [--engine all|wg|ovpn|et] [--sdk-root <path>]" >&2
      exit 1
      ;;
  esac
done

if [[ "$PROFILE" != "release" && "$PROFILE" != "debug" ]]; then
  echo "Invalid --profile: $PROFILE (expected release or debug)" >&2
  exit 1
fi
if [[ "$ARCH" != "all" && "$ARCH" != "aarch64" && "$ARCH" != "x86_64" ]]; then
  echo "Invalid --arch: $ARCH (expected all, aarch64, or x86_64)" >&2
  exit 1
fi
if [[ "$ENGINE" != "all" && "$ENGINE" != "wg" && "$ENGINE" != "ovpn" && "$ENGINE" != "et" ]]; then
  echo "Invalid --engine: $ENGINE (expected all, wg, ovpn, or et)" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RUST_DIR="$PROJECT_ROOT/rust"

has_ndk() {
  local dir="$1"
  [[ -n "$dir" && -x "$dir/native/llvm/bin/clang" && -d "$dir/native/sysroot" ]]
}

discover_sdk_root() {
  local candidates=()
  [[ -n "$SDK_ROOT" ]] && candidates+=("$SDK_ROOT")
  [[ -n "${OHOS_SDK_HOME:-}" ]] && candidates+=("$OHOS_SDK_HOME")
  [[ -n "${DEVECO_SDK_HOME:-}" ]] && candidates+=("$DEVECO_SDK_HOME/default/openharmony" "$DEVECO_SDK_HOME/openharmony" "$DEVECO_SDK_HOME")
  [[ -n "${OHOS_BASE_SDK_HOME:-}" ]] && candidates+=("$OHOS_BASE_SDK_HOME")

  if command -v hvigorw >/dev/null 2>&1; then
    local hv_bin
    hv_bin="$(readlink -f "$(command -v hvigorw)")"
    local tool_root
    tool_root="$(cd "$(dirname "$hv_bin")/.." && pwd)"
    candidates+=("$tool_root/sdk/default/openharmony" "$tool_root/sdk/openharmony")
  fi

  for cand in "${candidates[@]}"; do
    if has_ndk "$cand"; then
      echo "$cand"
      return 0
    fi
  done

  for base in "${OHOS_BASE_SDK_HOME:-}" "$HOME" "/opt" "/usr/local"; do
    [[ -n "$base" && -d "$base" ]] || continue
    local found
    found="$(find "$base" -maxdepth 7 -type f -path '*/native/llvm/bin/clang' 2>/dev/null | head -n 1 || true)"
    if [[ -n "$found" ]]; then
      echo "${found%/native/llvm/bin/clang}"
      return 0
    fi
  done

  return 1
}

SDK_ROOT="$(discover_sdk_root || true)"
if ! has_ndk "$SDK_ROOT"; then
  echo "Failed to locate OHOS Native SDK (expected native/llvm/bin/clang and native/sysroot)." >&2
  exit 1
fi

NATIVE_ROOT="$SDK_ROOT/native"
LLVM_BIN="$NATIVE_ROOT/llvm/bin"
SYSROOT="$NATIVE_ROOT/sysroot"
CLANG="$LLVM_BIN/clang"
CLANGXX="$LLVM_BIN/clang++"
LLVM_AR="$LLVM_BIN/llvm-ar"
LLVM_RANLIB="$LLVM_BIN/llvm-ranlib"
LLVM_STRIP="$LLVM_BIN/llvm-strip"
LLVM_READOBJ="$LLVM_BIN/llvm-readobj"

echo "Using OHOS SDK_ROOT=$SDK_ROOT"
echo "Clang: $("$CLANG" --version | head -n 1)"

export PATH="$LLVM_BIN:$PATH"
export OHOS_SDK_NATIVE="$NATIVE_ROOT"
if command -v ninja >/dev/null 2>&1; then
  export CMAKE_GENERATOR="Ninja"
fi

copy_stripped_so() {
  local src="$1"
  local dst="$2"
  mkdir -p "$(dirname "$dst")"
  if [[ -x "$LLVM_STRIP" ]]; then
    "$LLVM_STRIP" -s -o "$dst" "$src"
  else
    cp -f "$src" "$dst"
  fi
  echo "Copied $(basename "$dst"): raw=$(stat -c%s "$src")B stripped=$(stat -c%s "$dst")B -> $(dirname "$dst")"
  if [[ -x "$LLVM_READOBJ" ]]; then
    "$LLVM_READOBJ" --needed-libs "$dst" || true
  fi
}

build_target() {
  local rust_target="$1"
  local abi="$2"
  local clang_target="$3"
  local env_suffix="$4"
  local env_upper
  env_upper="$(echo "$env_suffix" | tr '[:lower:]' '[:upper:]')"

  local cflags="--target=${clang_target} --sysroot=${SYSROOT} -D__MUSL__ -fPIC"
  export "CC_${env_suffix}=${CLANG}"
  export "CXX_${env_suffix}=${CLANGXX}"
  export "AR_${env_suffix}=${LLVM_AR}"
  export "RANLIB_${env_suffix}=${LLVM_RANLIB}"
  export "CFLAGS_${env_suffix}=${cflags}"
  export "CXXFLAGS_${env_suffix}=${cflags}"
  export "BINDGEN_EXTRA_CLANG_ARGS=--target=${clang_target} --sysroot=${SYSROOT}"
  export "CARGO_TARGET_${env_upper}_LINKER=${CLANG}"
  export "CARGO_TARGET_${env_upper}_RUSTFLAGS=-C link-arg=--target=${clang_target} -C link-arg=--sysroot=${SYSROOT}"

  local profile_args=()
  if [[ "$PROFILE" == "release" ]]; then
    profile_args+=(--release)
  fi

  if [[ "$ENGINE" == "all" || "$ENGINE" == "wg" ]]; then
    echo "=== Building wgcore ($PROFILE) for $rust_target -> $abi ==="
    (cd "$RUST_DIR" && cargo build -p wgcore --lib "${profile_args[@]}" --target "$rust_target")
    local dst_dir="$PROJECT_ROOT/entry/src/main/cpp/prebuilt/$abi"
    mkdir -p "$dst_dir"
    cp -f "$RUST_DIR/target/$rust_target/$PROFILE/libwgcore.a" "$dst_dir/libwgcore.a"
    echo "Copied libwgcore.a ($(stat -c%s "$dst_dir/libwgcore.a") bytes) -> $dst_dir"
  fi

  if [[ "$ENGINE" == "all" || "$ENGINE" == "ovpn" ]]; then
    echo "=== Building ovpn-engine ($PROFILE) for $rust_target -> $abi ==="
    (cd "$RUST_DIR" && cargo build -p ovpn-engine --lib "${profile_args[@]}" --target "$rust_target")
    copy_stripped_so \
      "$RUST_DIR/target/$rust_target/$PROFILE/libovpn_engine.so" \
      "$PROJECT_ROOT/entry/libs/$abi/libovpn_engine.so"
  fi

  if [[ "$ENGINE" == "all" || "$ENGINE" == "et" ]]; then
    echo "=== Building et-engine ($PROFILE) for $rust_target -> $abi ==="
    (cd "$RUST_DIR" && cargo build -p et-engine --lib "${profile_args[@]}" --target "$rust_target")
    copy_stripped_so \
      "$RUST_DIR/target/$rust_target/$PROFILE/libet_engine.so" \
      "$PROJECT_ROOT/entry/libs/$abi/libet_engine.so"
  fi
}

if [[ "$ARCH" == "all" || "$ARCH" == "aarch64" ]]; then
  build_target "aarch64-unknown-linux-ohos" "arm64-v8a" "aarch64-linux-ohos" "aarch64_unknown_linux_ohos"
fi
if [[ "$ARCH" == "all" || "$ARCH" == "x86_64" ]]; then
  build_target "x86_64-unknown-linux-ohos" "x86_64" "x86_64-linux-ohos" "x86_64_unknown_linux_ohos"
fi
