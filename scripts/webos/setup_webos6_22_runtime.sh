#!/usr/bin/env bash
# Fetches, SHA256-verifies, and builds the bundled webOS 6-22 (baseline: LG C1 /
# kernel 4.4 / glibc 2.28 / Wayland < 1.20) runtime into an out-of-tree cache:
#   - Debian 13 (trixie) armel glibc 2.41 (32-bit softfp EABI, min kernel 3.2)
#   - Debian 13 (trixie) armel libsqlite3.so.0 (SQLite 3.46 with sqlite3_stmt_isexplain)
#   - LG NDK GCC 13 C++ runtime (libstdc++.so.6, libgcc_s.so.1, libatomic.so.1)
#   - 3 glibc-2.12-baseline shims compiled via openlgtv/buildroot-nc4:
#       * libwl-marshal-flags-shim.so  (Wayland 1.11 marshal_flags + Back + multi-seat)
#       * libwayland-egl.so.1          (forwards to TV's libwayland-egl.so.0)
#       * libSDL2-2.0.so.0             (NDL_MediaInitWithWindowId + SDL exported window)
#
# Usage:
#   ./scripts/webos/setup_webos6_22_runtime.sh [--force]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ -f "$REPO_ROOT/scripts/webos/env.sh" ]; then
  # shellcheck source=/dev/null
  source "$REPO_ROOT/scripts/webos/env.sh"
fi

WEBOS_SDK_DIR="${WEBOS_SDK_DIR:-/usr/local/starfish-sdk-x86_64}"
CACHE_DIR="${WEBOS6_22_RUNTIME_CACHE_DIR:-$HOME/.cache/plezy-webos6-22-runtime}"
FORCE_REBUILD=0

while [ $# -gt 0 ]; do
  case "$1" in
    --force) FORCE_REBUILD=1; shift ;;
    -h|--help)
      echo "Usage: $0 [--force]"
      echo "Cache dir: \$WEBOS6_22_RUNTIME_CACHE_DIR (default: \$HOME/.cache/plezy-webos6-22-runtime)"
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

for tool in curl tar xz dpkg-deb sha256sum readelf awk; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: Required tool not found in PATH: $tool" >&2
    exit 1
  fi
done

BUILDROOT_URL="https://github.com/openlgtv/buildroot-nc4/releases/download/2026.08-webos/arm-webos-linux-gnueabi_sdk-buildroot-x86_64.tar.gz"
DEBIAN_MIRROR="https://deb.debian.org/debian"
DEBIAN_SUITE="trixie"

# Pinned Webos-Flutter-Legacy-TV/flutter-webos commit + SHA256 for the 3 shims
LEGACY_WEBOS_COMMIT="efb3780e346b4b8427b53706df2097fb0fe561b7"
LEGACY_WEBOS_RAW="https://raw.githubusercontent.com/Webos-Flutter-Legacy-TV/flutter-webos/${LEGACY_WEBOS_COMMIT}"

SHIM_WL_PATH="legacy-webos/compat/wayland-shim/wl_marshal_flags_shim.c"
SHIM_WL_SHA="ec50693509b1b6fa1000305ddeff13af5ceec67b21ec6f18a7fe0ee202c369d9"

SHIM_EGL_PATH="legacy-webos/compat/wayland-egl-forward/wayland_egl_forward.c"
SHIM_EGL_SHA="b655d7b21d0bccd5ec82591d5ebcae11e007535fbc4c9c286d8fbb39a62d7966"

SHIM_NDL_PATH="legacy-webos/compat/ndl-sdl-shim/ndl_sdl_compat.c"
SHIM_NDL_SHA="df88eab984a2a4bdd850ff28766febc453d3d8a880df35986ab2a45bea1a715e"

DL_DIR="$CACHE_DIR/downloads"
BR_DIR="$CACHE_DIR/buildroot-nc4"
DEB_ROOT="$CACHE_DIR/debian-armel/root"
SRC_DIR="$CACHE_DIR/shims-src"
RUNTIME_DIR="$CACHE_DIR/runtime"

mkdir -p "$DL_DIR" "$BR_DIR" "$DEB_ROOT" "$SRC_DIR" "$RUNTIME_DIR"

# Seed downloaded tarballs/debs from the earlier local cache dir if present.
OLD_CACHE_DIR="$HOME/.cache/plezy-webos6-runtime"
if [ "$CACHE_DIR" != "$OLD_CACHE_DIR" ] && [ -d "$OLD_CACHE_DIR/downloads" ]; then
  for f in "$OLD_CACHE_DIR/downloads/"*; do
    [ -f "$f" ] || continue
    base="$(basename "$f")"
    [ -f "$DL_DIR/$base" ] || cp -f "$f" "$DL_DIR/$base"
  done
fi

echo "=== [webos6-22-runtime] Cache directory: $CACHE_DIR ==="

# 1. openlgtv/buildroot-nc4 toolchain (glibc 2.12 baseline for shims)
BR_SDK="$BR_DIR/arm-webos-linux-gnueabi_sdk-buildroot"
BR_CC="$BR_SDK/bin/arm-webos-linux-gnueabi-gcc"
if [ ! -x "$BR_CC" ]; then
  echo "=== [1/4] Downloading buildroot-nc4 toolchain ==="
  BR_TAR="$DL_DIR/buildroot-nc4-2026.08-webos.tar.gz"
  if [ ! -f "$BR_TAR" ]; then
    curl -fSL --retry 3 "$BUILDROOT_URL" -o "$BR_TAR.tmp"
    mv -f "$BR_TAR.tmp" "$BR_TAR"
  fi
  rm -rf "$BR_SDK"
  tar -xzf "$BR_TAR" -C "$BR_DIR"
  (cd "$BR_SDK" && ./relocate-sdk.sh >/dev/null)
else
  echo "=== [1/4] Using cached buildroot-nc4 toolchain ==="
fi

# 2. Debian 13 (trixie) armel glibc 2.41 (softfp EABI, min kernel 3.2)
DEB_LIB_DIR="$DEB_ROOT/usr/lib/arm-linux-gnueabi"
if [ "$FORCE_REBUILD" -eq 1 ] || [ ! -f "$CACHE_DIR/debian-armel/.installed-libc6" ]; then
  echo "=== [2/4] Downloading & SHA256-verifying Debian $DEBIAN_SUITE armel libc6 ==="
  PKG_INDEX="$CACHE_DIR/debian-armel/Packages"
  if [ "$FORCE_REBUILD" -eq 1 ] || [ ! -s "$PKG_INDEX" ]; then
    curl -fsSL --retry 3 "$DEBIAN_MIRROR/dists/$DEBIAN_SUITE/main/binary-armel/Packages.xz" \
      | xz -d > "$PKG_INDEX.tmp"
    mv -f "$PKG_INDEX.tmp" "$PKG_INDEX"
  fi

  read -r deb_rel deb_sha < <(
    awk '$0=="Package: libc6"{f=1} f&&/^Filename:/{fn=$2} f&&/^SHA256:/{print fn, $2; exit}' "$PKG_INDEX"
  )
  if [ -z "${deb_rel:-}" ] || [ -z "${deb_sha:-}" ]; then
    echo "ERROR: Could not locate libc6 entry in Debian $DEBIAN_SUITE armel Packages" >&2
    exit 1
  fi
  deb_file="$DL_DIR/$(basename "$deb_rel")"
  if [ ! -f "$deb_file" ] || ! echo "$deb_sha  $deb_file" | sha256sum -c --quiet; then
    curl -fsSL --retry 3 "$DEBIAN_MIRROR/$deb_rel" -o "$deb_file.tmp"
    echo "$deb_sha  $deb_file.tmp" | sha256sum -c --quiet
    mv -f "$deb_file.tmp" "$deb_file"
  fi
  rm -rf "$DEB_ROOT"
  mkdir -p "$DEB_ROOT"
  dpkg-deb -x "$deb_file" "$DEB_ROOT"
  touch "$CACHE_DIR/debian-armel/.installed-libc6"
  echo "  -> Verified & extracted $(basename "$deb_rel")"
else
  echo "=== [2/4] Using cached Debian $DEBIAN_SUITE armel glibc 2.41 ==="
fi

GLIBC_LIBS=(
  ld-linux.so.3
  libc.so.6
  libm.so.6
  libpthread.so.0
  libdl.so.2
  librt.so.1
  libresolv.so.2
  libutil.so.1
  libanl.so.1
  libnss_files.so.2
  libnss_dns.so.2
)

for lib in "${GLIBC_LIBS[@]}"; do
  if [ ! -e "$DEB_LIB_DIR/$lib" ]; then
    echo "ERROR: Missing expected Debian armel glibc library: $DEB_LIB_DIR/$lib" >&2
    exit 1
  fi
  cp -fL "$DEB_LIB_DIR/$lib" "$RUNTIME_DIR/$lib"
  chmod 0755 "$RUNTIME_DIR/$lib"
done

# 2b. Debian 13 (trixie) armel libsqlite3-0: webOS 6's /usr/lib/libsqlite3.so.0 is
# older than SQLite 3.28 and lacks sqlite3_stmt_isexplain (needed by Drift/sqlite3 FFI).
SQLITE_ROOT="$CACHE_DIR/debian-armel/sqlite-root"
PKG_INDEX="$CACHE_DIR/debian-armel/Packages"
if [ "$FORCE_REBUILD" -eq 1 ] || [ ! -f "$CACHE_DIR/debian-armel/.installed-libsqlite3-0" ]; then
  echo "=== [2b/4] Downloading & SHA256-verifying Debian $DEBIAN_SUITE armel libsqlite3-0 ==="
  read -r sq_rel sq_sha < <(
    awk '$0=="Package: libsqlite3-0"{f=1} f&&/^Filename:/{fn=$2} f&&/^SHA256:/{print fn, $2; exit}' "$PKG_INDEX"
  )
  if [ -z "${sq_rel:-}" ] || [ -z "${sq_sha:-}" ]; then
    echo "ERROR: Could not locate libsqlite3-0 entry in Debian $DEBIAN_SUITE armel Packages" >&2
    exit 1
  fi
  sq_file="$DL_DIR/$(basename "$sq_rel")"
  if [ ! -f "$sq_file" ] || ! echo "$sq_sha  $sq_file" | sha256sum -c --quiet; then
    curl -fsSL --retry 3 "$DEBIAN_MIRROR/$sq_rel" -o "$sq_file.tmp"
    echo "$sq_sha  $sq_file.tmp" | sha256sum -c --quiet
    mv -f "$sq_file.tmp" "$sq_file"
  fi
  rm -rf "$SQLITE_ROOT"
  mkdir -p "$SQLITE_ROOT"
  dpkg-deb -x "$sq_file" "$SQLITE_ROOT"
  touch "$CACHE_DIR/debian-armel/.installed-libsqlite3-0"
  echo "  -> Verified & extracted $(basename "$sq_rel")"
else
  echo "=== [2b/4] Using cached Debian $DEBIAN_SUITE armel libsqlite3-0 ==="
fi
# Resolve symlink chain (libsqlite3.so.0 -> libsqlite3.so.0.8.6) to the real file.
cp -fL "$SQLITE_ROOT/usr/lib/arm-linux-gnueabi/libsqlite3.so.0" "$RUNTIME_DIR/libsqlite3.so.0"
chmod 0755 "$RUNTIME_DIR/libsqlite3.so.0"
SQLITE_DYNSYMS="$(readelf --dyn-syms -W "$RUNTIME_DIR/libsqlite3.so.0")"
if ! grep -Eq '[[:space:]]sqlite3_stmt_isexplain$' <<< "$SQLITE_DYNSYMS"; then
  echo "ERROR: bundled libsqlite3.so.0 does not export sqlite3_stmt_isexplain" >&2
  exit 1
fi
# DT_NEEDED must be satisfied by lib/compat (glibc) only.
for n in $(readelf -d "$RUNTIME_DIR/libsqlite3.so.0" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p'); do
  case "$n" in
    libc.so.6|libm.so.6|libpthread.so.0|libdl.so.2|ld-linux.so.3) ;;
    *) echo "ERROR: libsqlite3.so.0 has unexpected DT_NEEDED: $n" >&2; exit 1 ;;
  esac
done
echo "  -> libsqlite3.so.0 exports sqlite3_stmt_isexplain; DT_NEEDED: $(readelf -d "$RUNTIME_DIR/libsqlite3.so.0" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | tr '\n' ' ')"

# 3. LG NDK GCC 13 C++ runtime (ARMv7 softfp, matches LG engine & plugins)
echo "=== [3/4] Staging LG NDK GCC 13 C++ runtime ==="
NDK_LIB_DIR="$WEBOS_SDK_DIR/sysroots/ca9v1-webosmllib32-linux-gnueabi/usr/lib"
CXX_LIBS=(
  libstdc++.so.6
  libgcc_s.so.1
  libatomic.so.1
)
for lib in "${CXX_LIBS[@]}"; do
  if [ ! -e "$NDK_LIB_DIR/$lib" ]; then
    echo "ERROR: Missing LG NDK C++ runtime library: $NDK_LIB_DIR/$lib" >&2
    exit 1
  fi
  cp -fL "$NDK_LIB_DIR/$lib" "$RUNTIME_DIR/$lib"
  chmod 0755 "$RUNTIME_DIR/$lib"
done

# 4. Fetch, SHA256-verify, and compile the 3 webOS 6 compatibility shims
fetch_verified_shim() {
  local rel_path="$1"
  local expected_sha="$2"
  local dst="$3"
  if [ "$FORCE_REBUILD" -eq 0 ] && [ -f "$dst" ] && echo "$expected_sha  $dst" | sha256sum -c --quiet; then
    return 0
  fi
  curl -fsSL --retry 3 "${LEGACY_WEBOS_RAW}/${rel_path}" -o "$dst.tmp"
  if ! echo "$expected_sha  $dst.tmp" | sha256sum -c --quiet; then
    echo "ERROR: SHA256 mismatch for $rel_path" >&2
    rm -f "$dst.tmp"
    exit 1
  fi
  mv -f "$dst.tmp" "$dst"
}

echo "=== [4/4] Fetching & building webOS 6 shims (commit ${LEGACY_WEBOS_COMMIT:0:10}) ==="
WL_SRC="$SRC_DIR/wl_marshal_flags_shim.c"
EGL_SRC="$SRC_DIR/wayland_egl_forward.c"
NDL_SRC="$SRC_DIR/ndl_sdl_compat.c"

fetch_verified_shim "$SHIM_WL_PATH" "$SHIM_WL_SHA" "$WL_SRC"
fetch_verified_shim "$SHIM_EGL_PATH" "$SHIM_EGL_SHA" "$EGL_SRC"
fetch_verified_shim "$SHIM_NDL_PATH" "$SHIM_NDL_SHA" "$NDL_SRC"

if [ "$FORCE_REBUILD" -eq 1 ] || [ ! -f "$RUNTIME_DIR/libwl-marshal-flags-shim.so" ] || [ "$WL_SRC" -nt "$RUNTIME_DIR/libwl-marshal-flags-shim.so" ]; then
  "$BR_CC" -O2 -fPIC -shared -Wall -Wextra \
    -Wl,-soname,libwl-marshal-flags-shim.so \
    -o "$RUNTIME_DIR/libwl-marshal-flags-shim.so" \
    "$WL_SRC" -lwayland-client -ldl
fi

if [ "$FORCE_REBUILD" -eq 1 ] || [ ! -f "$RUNTIME_DIR/libwayland-egl.so.1" ] || [ "$EGL_SRC" -nt "$RUNTIME_DIR/libwayland-egl.so.1" ]; then
  "$BR_CC" -O2 -fPIC -shared -Wall -Wextra -fvisibility=hidden \
    -Wl,-soname,libwayland-egl.so.1 \
    -o "$RUNTIME_DIR/libwayland-egl.so.1" \
    "$EGL_SRC" -ldl
fi

if [ "$FORCE_REBUILD" -eq 1 ] || [ ! -f "$RUNTIME_DIR/libSDL2-2.0.so.0" ] || [ "$NDL_SRC" -nt "$RUNTIME_DIR/libSDL2-2.0.so.0" ]; then
  "$BR_CC" -O2 -fPIC -shared -Wall -Wextra \
    -Wl,-soname,libSDL2-2.0.so.0 \
    -o "$RUNTIME_DIR/libSDL2-2.0.so.0" \
    "$NDL_SRC" -ldl
fi

chmod 0755 \
  "$RUNTIME_DIR/libwl-marshal-flags-shim.so" \
  "$RUNTIME_DIR/libwayland-egl.so.1" \
  "$RUNTIME_DIR/libSDL2-2.0.so.0"

# Final sanity verification of all staged libraries
ALL_LIBS=("${GLIBC_LIBS[@]}" "${CXX_LIBS[@]}" libsqlite3.so.0 libwl-marshal-flags-shim.so libwayland-egl.so.1 libSDL2-2.0.so.0)
for lib in "${ALL_LIBS[@]}"; do
  p="$RUNTIME_DIR/$lib"
  if [ ! -f "$p" ] || [ -L "$p" ]; then
    echo "ERROR: Expected regular non-symlink file at $p" >&2
    exit 1
  fi
  hdr="$(readelf -h "$p")"
  if ! echo "$hdr" | grep -q "ELF32" || ! echo "$hdr" | grep -q "soft-float ABI"; then
    echo "ERROR: $p is not a 32-bit ARM soft-float ELF" >&2
    exit 1
  fi
done

echo "=== [webos6-22-runtime] Ready: ${#ALL_LIBS[@]} verified libraries in $RUNTIME_DIR ==="
ls -lh "$RUNTIME_DIR"
