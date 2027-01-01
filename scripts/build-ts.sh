#!/usr/bin/env bash
set -euo pipefail

# Build WireNext standalone libts_engine.so (Tailscale / Headscale, BSD-3-Clause).
# Uses GOOS=android + a 7-line android/log.h shim (forwards fatal log to stderr)
# so Go 1.27.x does NOT emit PT_TLS / STATIC_TLS / R_*_TPOFF64 relocations that
# OpenHarmony musl dlopen() rejects, and natively exposes netns.SetAndroidProtectFunc().

ARCH="all"
SDK_ROOT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) ARCH="${2:-}"; shift 2 ;;
    --sdk-root) SDK_ROOT="${2:-}"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENGINE_DIR="$PROJECT_ROOT/engines/ts-engine"
SHIM_DIR="$ENGINE_DIR/android-shim"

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
    if has_ndk "$cand"; then echo "$cand"; return 0; fi
  done
  return 1
}

SDK_ROOT="$(discover_sdk_root || true)"
if ! has_ndk "$SDK_ROOT"; then
  echo "Failed to locate OHOS Native SDK." >&2
  exit 1
fi

NATIVE_ROOT="$SDK_ROOT/native"
LLVM_BIN="$NATIVE_ROOT/llvm/bin"
SYSROOT="$NATIVE_ROOT/sysroot"
CLANG="$LLVM_BIN/clang"
LLVM_AR="$LLVM_BIN/llvm-ar"
LLVM_STRIP="$LLVM_BIN/llvm-strip"
LLVM_READOBJ="$LLVM_BIN/llvm-readobj"

OMIT_TAGS="netgo,osusergo,\
ts_omit_ace,ts_omit_acme,ts_omit_advertiseexitnode,ts_omit_advertiseroutes,\
ts_omit_androidbin,ts_omit_androiddns,ts_omit_appconnectors,ts_omit_aws,\
ts_omit_bird,ts_omit_c2n,ts_omit_captiveportal,ts_omit_capture,\
ts_omit_cliconndiag,ts_omit_clientmetrics,ts_omit_clientupdate,ts_omit_cloud,\
ts_omit_colorable,ts_omit_completion,ts_omit_completion_scripts,ts_omit_conn25,\
ts_omit_connreject,ts_omit_dbus,ts_omit_debug,ts_omit_debugeventbus,\
ts_omit_debugportmapper,ts_omit_desktop_sessions,ts_omit_dnsresolvecache,\
ts_omit_doctor,ts_omit_drive,ts_omit_exitnodehealth,ts_omit_favorites,\
ts_omit_flashappliance,ts_omit_gro,ts_omit_hujsonconf,ts_omit_identityfederation,\
ts_omit_iptables,ts_omit_kube,ts_omit_linkspeed,ts_omit_linuxdnsfight,\
ts_omit_listenrawdisco,ts_omit_logtail,ts_omit_netlog,ts_omit_netstack,\
ts_omit_networkmanager,ts_omit_oauthkey,ts_omit_osrouter,ts_omit_outboundproxy,\
ts_omit_peerapiclient,ts_omit_peerapiserver,ts_omit_portlist,ts_omit_posture,\
ts_omit_qrcodes,ts_omit_relayserver,ts_omit_remoteconfig,ts_omit_resolved,\
ts_omit_routecheck,ts_omit_runtimemetrics,ts_omit_sdnotify,ts_omit_serve,\
ts_omit_serviceclientprefs,ts_omit_ssh,ts_omit_synology,ts_omit_syslog,\
ts_omit_syspolicy,ts_omit_systray,ts_omit_taildrop,ts_omit_tailnetlock,\
ts_omit_tap,ts_omit_tpm,ts_omit_tundevstats,ts_omit_udptransport,\
ts_omit_unixsocketidentity,ts_omit_useproxy,ts_omit_wakeonlan,ts_omit_webbrowser,\
ts_omit_webclient"

TMP_ROOT="$(mktemp -d /tmp/ts_ohos_build.XXXXXX)"
trap 'rm -rf "$TMP_ROOT"' EXIT
"$LLVM_AR" rcs "$TMP_ROOT/liblog.a"

cd "$ENGINE_DIR"
go mod download

build_arch() {
  local goarch="$1" abi="$2" triple="$3"
  local dst_dir="$PROJECT_ROOT/entry/libs/$abi"
  mkdir -p "$dst_dir"
  local raw_so="$TMP_ROOT/libts_engine_${abi}.so"
  local dst_so="$dst_dir/libts_engine.so"

  echo "=== Building libts_engine.so ($abi, TLS-free musl dlopen) ==="
  GOOS=android GOARCH="$goarch" CGO_ENABLED=1 \
    CC="$CLANG --target=${triple} --sysroot=${SYSROOT}" \
    CGO_CFLAGS="-D__MUSL__ -fPIC -I${SHIM_DIR}" \
    CGO_LDFLAGS="--target=${triple} --sysroot=${SYSROOT} -L${TMP_ROOT} -Wl,-soname,libts_engine.so" \
    go build -buildmode=c-shared -trimpath -tags "$OMIT_TAGS" -ldflags="-s -w" -o "$raw_so" .

  "$LLVM_STRIP" -s -o "$dst_so" "$raw_so"
  echo "Built $dst_so ($(stat -c%s "$dst_so") bytes)"
  "$LLVM_READOBJ" --needed-libs "$dst_so" || true
}

if [[ "$ARCH" == "all" || "$ARCH" == "aarch64" ]]; then
  build_arch arm64 arm64-v8a aarch64-linux-ohos
fi
if [[ "$ARCH" == "all" || "$ARCH" == "x86_64" ]]; then
  build_arch amd64 x86_64 x86_64-linux-ohos
fi
