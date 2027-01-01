#!/usr/bin/env bash
set -euo pipefail

# Build WireNext standalone liboc_engine.so (LGPL-2.1 dynamic boundary)
# Dependencies (all statically linked with --exclude-libs,ALL + version script):
#   - libopenconnect v9.21 (LGPL-2.1)
#   - OpenSSL 3.5.10 (Apache-2.0)  [NOTE: keep EC_KEY (no no-deprecated) & EVP_rc4 (no no-rc4)]
#   - libxml2 2.15.4 (MIT)
#   - zlib 1.3.1 (Zlib)
# Works both on GitHub Actions ubuntu-latest (with OHOS Linux NDK) and inside
# Docker on Windows (with Ubuntu clang-18 + mounted /ohos-sysroot & /ohos-rt).

ARCH="all"
WORK="${OC_BUILD_WORK:-/tmp/wirenext-oc-build}"
SDK_ROOT="${OHOS_SDK_HOME:-}"
PROJECT_ROOT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch) ARCH="${2:-}"; shift 2 ;;
    --work) WORK="${2:-}"; shift 2 ;;
    --sdk-root) SDK_ROOT="${2:-}"; shift 2 ;;
    --project-root) PROJECT_ROOT="${2:-}"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "$PROJECT_ROOT" ]]; then
  PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fi
ENGINE_DIR="$PROJECT_ROOT/engines/oc-engine"

ZLIB_VER="1.3.1"
OSSL_VER="3.5.10"
XML2_VER="2.15.4"
OC_VER="v9.21"

SRC="$WORK/src"
mkdir -p "$SRC"

# Discover compiler mode: real OHOS NDK clang vs Docker clang-18 + /ohos-rt
SYSROOT="${OHOS_SYSROOT_OVERRIDE:-}"
CLANG_BIN=""
AR_BIN=""
RANLIB_BIN=""
STRIP_BIN=""
READOBJ_BIN=""
RT_BASE="${OHOS_RT_OVERRIDE:-}"

has_ndk() {
  local dir="$1"
  [[ -n "$dir" && -x "$dir/native/llvm/bin/clang" && -d "$dir/native/sysroot" ]]
}

if [[ -n "$SDK_ROOT" ]] && has_ndk "$SDK_ROOT"; then
  CLANG_BIN="$SDK_ROOT/native/llvm/bin/clang"
  SYSROOT="$SDK_ROOT/native/sysroot"
  AR_BIN="$SDK_ROOT/native/llvm/bin/llvm-ar"
  RANLIB_BIN="$SDK_ROOT/native/llvm/bin/llvm-ranlib"
  STRIP_BIN="$SDK_ROOT/native/llvm/bin/llvm-strip"
  READOBJ_BIN="$SDK_ROOT/native/llvm/bin/llvm-readobj"
elif command -v hvigorw >/dev/null 2>&1; then
  HV_BIN="$(readlink -f "$(command -v hvigorw)")"
  TOOL_ROOT="$(cd "$(dirname "$HV_BIN")/.." && pwd)"
  for cand in "$TOOL_ROOT/sdk/default/openharmony" "$TOOL_ROOT/sdk/openharmony"; do
    if has_ndk "$cand"; then
      SDK_ROOT="$cand"
      CLANG_BIN="$SDK_ROOT/native/llvm/bin/clang"
      SYSROOT="$SDK_ROOT/native/sysroot"
      AR_BIN="$SDK_ROOT/native/llvm/bin/llvm-ar"
      RANLIB_BIN="$SDK_ROOT/native/llvm/bin/llvm-ranlib"
      STRIP_BIN="$SDK_ROOT/native/llvm/bin/llvm-strip"
      READOBJ_BIN="$SDK_ROOT/native/llvm/bin/llvm-readobj"
      break
    fi
  done
fi

if [[ -z "$CLANG_BIN" ]]; then
  # Container fallback mode
  CLANG_BIN="$(command -v clang)"
  [[ -n "$SYSROOT" ]] || SYSROOT="/ohos-sysroot"
  [[ -n "$RT_BASE" ]] || RT_BASE="/ohos-rt"
  AR_BIN="$(command -v llvm-ar || command -v ar)"
  RANLIB_BIN="$(command -v llvm-ranlib || command -v ranlib)"
  STRIP_BIN="$(command -v llvm-strip || command -v strip)"
  READOBJ_BIN="$(command -v llvm-readobj || command -v readelf)"
fi

echo "Using CLANG=$CLANG_BIN SYSROOT=$SYSROOT"

# Fetch sources if not pre-populated
fetch_file() {
  local name="$1" url="$2"
  if [[ ! -f "$SRC/$name" ]]; then
    curl -fSL --retry 3 -o "$SRC/$name" "$url"
  fi
}

fetch_file "zlib-${ZLIB_VER}.tar.gz" "https://github.com/madler/zlib/releases/download/v${ZLIB_VER}/zlib-${ZLIB_VER}.tar.gz"
fetch_file "openssl-${OSSL_VER}.tar.gz" "https://github.com/openssl/openssl/releases/download/openssl-${OSSL_VER}/openssl-${OSSL_VER}.tar.gz"
fetch_file "libxml2-${XML2_VER}.tar.xz" "https://download.gnome.org/sources/libxml2/2.15/libxml2-${XML2_VER}.tar.xz"

[[ -d "$SRC/zlib-${ZLIB_VER}" ]] || tar -xf "$SRC/zlib-${ZLIB_VER}.tar.gz" -C "$SRC"
[[ -d "$SRC/openssl-${OSSL_VER}" ]] || tar -xf "$SRC/openssl-${OSSL_VER}.tar.gz" -C "$SRC"
[[ -d "$SRC/libxml2-${XML2_VER}" ]] || tar -xf "$SRC/libxml2-${XML2_VER}.tar.xz" -C "$SRC"

if [[ ! -d "$SRC/openconnect" ]]; then
  git clone --depth 1 --branch "$OC_VER" https://gitlab.com/openconnect/openconnect.git "$SRC/openconnect"
fi

# Always normalize LF endings so libtool/autogen never fail when sourced from Windows
find "$SRC/openconnect" -type f ! -path '*/.git/*' -exec sed -i 's/\r$//' {} +
chmod +x "$SRC/openconnect"/*.sh
if [[ ! -x "$SRC/openconnect/configure" ]]; then
  (cd "$SRC/openconnect" && ./autogen.sh)
fi

build_arch() {
  local ABI="$1" TRIPLE="$2" AUTOTARGET="$3" OSSL_TARGET="$4"
  local PREFIX="$WORK/stage-$ABI"
  local BUILD="$WORK/build-$ABI"
  local DST_DIR="$PROJECT_ROOT/entry/libs/$ABI"
  mkdir -p "$PREFIX/lib/pkgconfig" "$PREFIX/include" "$BUILD" "$DST_DIR"

  echo "=========================================="
  echo "Building liboc_engine.so for $ABI ($TRIPLE)"
  echo "=========================================="

  local CC_WRAP="$BUILD/ohos-cc"
  if [[ -n "$RT_BASE" && -d "$RT_BASE/$TRIPLE" ]]; then
    local RT_DIR="$RT_BASE/$TRIPLE"
    ln -sf "$RT_DIR/clang_rt.crtbegin.o" "$RT_DIR/crtbeginS.o" 2>/dev/null || true
    ln -sf "$RT_DIR/clang_rt.crtend.o" "$RT_DIR/crtendS.o" 2>/dev/null || true
    ln -sf "$RT_DIR/clang_rt.crtbegin.o" "$RT_DIR/crtbegin.o" 2>/dev/null || true
    ln -sf "$RT_DIR/clang_rt.crtend.o" "$RT_DIR/crtend.o" 2>/dev/null || true
    mkdir -p /usr/lib/llvm-18/lib/clang/18/lib
    ln -sfn "$RT_DIR" "/usr/lib/llvm-18/lib/clang/18/lib/$TRIPLE"
    cat > "$CC_WRAP" <<EOF
#!/usr/bin/env bash
ARGS=()
IS_COMPILE_ONLY=0
for a in "\$@"; do
  ARGS+=("\$a")
  case "\$a" in -c|-E|-S|-M|-MM) IS_COMPILE_ONLY=1 ;; esac
done
if [ "\$IS_COMPILE_ONLY" = "1" ]; then
  exec "$CLANG_BIN" --target=$TRIPLE --sysroot="$SYSROOT" -D__MUSL__ -fPIC "\${ARGS[@]}"
else
  exec "$CLANG_BIN" --target=$TRIPLE --sysroot="$SYSROOT" -D__MUSL__ -fPIC -fuse-ld=lld -B "$RT_DIR" -B "$SYSROOT/usr/lib/$TRIPLE" -L "$RT_DIR" -L "$SYSROOT/usr/lib/$TRIPLE" "\${ARGS[@]}"
fi
EOF
  else
    cat > "$CC_WRAP" <<EOF
#!/usr/bin/env bash
exec "$CLANG_BIN" --target=$TRIPLE --sysroot="$SYSROOT" -D__MUSL__ -fPIC "\$@"
EOF
  fi
  chmod +x "$CC_WRAP"

  export CC="$CC_WRAP"
  export AR="$AR_BIN"
  export RANLIB="$RANLIB_BIN"
  export STRIP="$STRIP_BIN"
  export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig"
  export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
  export CFLAGS="-O2 -fPIC -D__MUSL__ -ffunction-sections -fdata-sections"
  export LDFLAGS="-Wl,--gc-sections"

  # 1. zlib (static)
  if [[ ! -f "$PREFIX/lib/libz.a" ]]; then
    echo "--- [1/4] zlib $ZLIB_VER ($ABI) ---"
    rm -rf "$BUILD/zlib" && mkdir -p "$BUILD/zlib"
    (cd "$BUILD/zlib" && cmake -G Ninja "$SRC/zlib-${ZLIB_VER}" \
      -DCMAKE_SYSTEM_NAME=Linux \
      -DCMAKE_C_COMPILER="$CC_WRAP" \
      -DCMAKE_AR="$AR_BIN" \
      -DCMAKE_RANLIB="$RANLIB_BIN" \
      -DCMAKE_INSTALL_PREFIX="$PREFIX" \
      -DCMAKE_C_FLAGS="-O2 -fPIC -D__MUSL__" \
      -DZLIB_BUILD_EXAMPLES=OFF && \
      cmake --build . --target zlibstatic -j"$(nproc)" && \
      cp libz.a "$PREFIX/lib/" && \
      cp "$SRC/zlib-${ZLIB_VER}/zlib.h" zconf.h "$PREFIX/include/")
    cat > "$PREFIX/lib/pkgconfig/zlib.pc" <<EOF
prefix=$PREFIX
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include
Name: zlib
Description: zlib compression library
Version: ${ZLIB_VER}
Libs: -L\${libdir} -lz
Cflags: -I\${includedir}
EOF
  fi

  # 2. OpenSSL 3.5.10 (static, keep EC_KEY & EVP_rc4 for openconnect v9.21)
  if [[ ! -f "$PREFIX/lib/libssl.a" ]]; then
    echo "--- [2/4] OpenSSL $OSSL_VER ($ABI) ---"
    rm -rf "$BUILD/openssl" && mkdir -p "$BUILD/openssl"
    (cd "$BUILD/openssl" && "$SRC/openssl-${OSSL_VER}/Configure" "$OSSL_TARGET" \
      no-shared no-tests no-docs no-apps no-dso no-engine no-async no-comp \
      no-ui-console no-afalgeng no-gost no-idea no-rc2 no-cast no-seed \
      no-camellia no-aria no-sm2 no-sm3 no-sm4 no-blake2 no-mdc2 no-whirlpool \
      no-ssl3 no-weak-ssl-ciphers \
      --prefix="$PREFIX" --libdir=lib --openssldir=/etc/ssl \
      CC="$CC_WRAP" AR="$AR_BIN" RANLIB="$RANLIB_BIN" \
      -O2 -fPIC -D__MUSL__ -DOPENSSL_NO_SECURE_MEMORY -ffunction-sections -fdata-sections > "$BUILD/openssl.log" 2>&1 && \
      make -j"$(nproc)" build_libs >> "$BUILD/openssl.log" 2>&1 && \
      make install_dev >> "$BUILD/openssl.log" 2>&1) || { tail -n 40 "$BUILD/openssl.log"; exit 1; }
  fi

  # 3. libxml2 2.15.4 (static, minimal parser)
  if [[ ! -f "$PREFIX/lib/libxml2.a" ]]; then
    echo "--- [3/4] libxml2 $XML2_VER ($ABI) ---"
    rm -rf "$BUILD/libxml2" && mkdir -p "$BUILD/libxml2"
    (cd "$BUILD/libxml2" && cmake -G Ninja "$SRC/libxml2-${XML2_VER}" \
      -DCMAKE_SYSTEM_NAME=Linux \
      -DCMAKE_C_COMPILER="$CC_WRAP" \
      -DCMAKE_AR="$AR_BIN" \
      -DCMAKE_RANLIB="$RANLIB_BIN" \
      -DCMAKE_INSTALL_PREFIX="$PREFIX" \
      -DCMAKE_C_FLAGS="-O2 -fPIC -D__MUSL__ -ffunction-sections -fdata-sections" \
      -DBUILD_SHARED_LIBS=OFF \
      -DLIBXML2_WITH_ICONV=OFF -DLIBXML2_WITH_LZMA=OFF -DLIBXML2_WITH_PYTHON=OFF \
      -DLIBXML2_WITH_PROGRAMS=OFF -DLIBXML2_WITH_TESTS=OFF -DLIBXML2_WITH_THREADS=ON \
      -DLIBXML2_WITH_ZLIB=OFF -DLIBXML2_WITH_HTTP=OFF -DLIBXML2_WITH_FTP=OFF \
      -DLIBXML2_WITH_SCHEMAS=OFF -DLIBXML2_WITH_SCHEMATRON=OFF -DLIBXML2_WITH_XPATH=OFF \
      -DLIBXML2_WITH_XPTR=OFF -DLIBXML2_WITH_XINCLUDE=OFF -DLIBXML2_WITH_REGEXPS=OFF \
      -DLIBXML2_WITH_PATTERN=OFF -DLIBXML2_WITH_PUSH=OFF -DLIBXML2_WITH_SAX1=ON \
      -DLIBXML2_WITH_TREE=ON -DLIBXML2_WITH_HTML=ON -DLIBXML2_WITH_WRITER=ON \
      -DLIBXML2_WITH_OUTPUT=ON -DLIBXML2_WITH_C14N=OFF -DLIBXML2_WITH_VALID=OFF && \
      cmake --build . -j"$(nproc)" && cmake --install .)
  fi

  # 4. libopenconnect v9.21 (static archive, --disable-vhost-net for OHOS sandbox)
  if [[ ! -f "$PREFIX/lib/libopenconnect.a" ]]; then
    echo "--- [4/4] libopenconnect $OC_VER ($ABI) ---"
    rm -rf "$BUILD/openconnect" && mkdir -p "$BUILD/openconnect"
    (cd "$BUILD/openconnect" && "$SRC/openconnect/configure" \
      --host="$AUTOTARGET" \
      --prefix="$PREFIX" \
      --disable-shared --enable-static \
      --without-gnutls --with-openssl \
      --without-lz4 --without-gssapi --without-libpskc --without-stoken \
      --without-libpcsclite --without-libproxy \
      --with-vpnc-script=/etc/vpnc/vpnc-script \
      --disable-vhost-net --disable-nls --disable-docs --without-java \
      OPENSSL_CFLAGS="-I$PREFIX/include" \
      OPENSSL_LIBS="-L$PREFIX/lib -lssl -lcrypto" \
      LIBXML2_CFLAGS="-I$PREFIX/include/libxml2" \
      LIBXML2_LIBS="-L$PREFIX/lib -lxml2" \
      ZLIB_CFLAGS="-I$PREFIX/include" \
      ZLIB_LIBS="-L$PREFIX/lib -lz" \
      CFLAGS="-O2 -fPIC -D__MUSL__ -ffunction-sections -fdata-sections -I$PREFIX/include" \
      LDFLAGS="-Wl,--gc-sections" && \
      make -j"$(nproc)" libopenconnect.la && \
      cp .libs/libopenconnect.a "$PREFIX/lib/")
  fi

  # 5. Link thin C-ABI wrapper with strict version script (0 internal symbol leakage)
  echo "--- [5/5] Linking liboc_engine.so ($ABI) ---"
  local RAW_SO="$BUILD/liboc_engine_raw.so"
  local DST_SO="$DST_DIR/liboc_engine.so"
  "$CC_WRAP" -O2 -shared -o "$RAW_SO" \
    -I"$SRC/openconnect" -I"$ENGINE_DIR" \
    -Wl,-soname,liboc_engine.so \
    -Wl,--gc-sections \
    -Wl,--exclude-libs,ALL \
    -Wl,--version-script="$ENGINE_DIR/oc_engine.map" \
    "$ENGINE_DIR/oc_helpers.c" \
    "$ENGINE_DIR/oc_engine_wrapper.c" \
    "$PREFIX/lib/libopenconnect.a" \
    "$PREFIX/lib/libxml2.a" \
    "$PREFIX/lib/libssl.a" \
    "$PREFIX/lib/libcrypto.a" \
    "$PREFIX/lib/libz.a" \
    -lnet_connection -ldl -lm -lc

  "$STRIP_BIN" -s -o "$DST_SO" "$RAW_SO"
  echo "Built $DST_SO ($(stat -c%s "$DST_SO") bytes)"
  "$READOBJ_BIN" --needed-libs "$DST_SO" || true
}

if [[ "$ARCH" == "all" || "$ARCH" == "aarch64" ]]; then
  build_arch arm64-v8a aarch64-linux-ohos aarch64-unknown-linux-musl linux-aarch64
fi
if [[ "$ARCH" == "all" || "$ARCH" == "x86_64" ]]; then
  build_arch x86_64 x86_64-linux-ohos x86_64-unknown-linux-musl linux-x86_64
fi
