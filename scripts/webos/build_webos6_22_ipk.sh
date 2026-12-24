#!/usr/bin/env bash
# Repackages an unpatched Plezy webOS IPK (e.g. build/webos/.../*.ipk or
# dist/*_arm_webos25-26.ipk) into a self-contained 32-bit ARM IPK for LG
# webOS 6-22 (baseline: LG OLED55C17LB, kernel 4.4, glibc 2.28, Wayland < 1.20;
# also works as a fallback on un-updated webOS 23 TVs):
#   dist/com.edde746.plezy_<ver>_arm_webos6-22.ipk
#
# Default: PLEZY_WEBOS6_22_INCLUDE_LIBASS=1 (bundles libplezy_ass.so with
# DT_RPATH=$ORIGIN/compat:$ORIGIN so it resolves cleanly against bundled glibc 2.41).
# Set PLEZY_WEBOS6_22_INCLUDE_LIBASS=0 to omit libplezy_ass.so and use Dart ASS fallback.
#
# Usage:
#   ./scripts/webos/build_webos6_22_ipk.sh [--orig-ipk <path>] [--version <x.y.z>] [--side-by-side]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/dist}"
CACHE_DIR="${WEBOS6_22_RUNTIME_CACHE_DIR:-$HOME/.cache/plezy-webos6-22-runtime}"
RUNTIME_DIR="$CACHE_DIR/runtime"

if [ -f "$REPO_ROOT/scripts/webos/env.sh" ]; then
  # shellcheck source=/dev/null
  source "$REPO_ROOT/scripts/webos/env.sh"
fi

ORIG_IPK_ARG="${ORIG_IPK:-}"
PKG_VERSION_ARG="${WEBOS_PKG_VERSION:-}"
SIDE_BY_SIDE=0
INCLUDE_LIBASS="${PLEZY_WEBOS6_22_INCLUDE_LIBASS:-${PLEZY_WEBOS6_INCLUDE_LIBASS:-1}}"

while [ $# -gt 0 ]; do
  case "$1" in
    --orig-ipk)
      [ $# -ge 2 ] || { echo "ERROR: --orig-ipk requires a path argument" >&2; exit 2; }
      ORIG_IPK_ARG="$2"
      shift 2
      ;;
    --orig-ipk=*)
      ORIG_IPK_ARG="${1#*=}"
      shift
      ;;
    --version)
      [ $# -ge 2 ] || { echo "ERROR: --version requires a 3-part SemVer argument" >&2; exit 2; }
      PKG_VERSION_ARG="$2"
      shift 2
      ;;
    --version=*)
      PKG_VERSION_ARG="${1#*=}"
      shift
      ;;
    --side-by-side)
      SIDE_BY_SIDE=1
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--orig-ipk <path>] [--version <x.y.z>] [--side-by-side]"
      echo "Env: PLEZY_WEBOS6_22_INCLUDE_LIBASS=0|1 (default: 1)"
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

for tool in patchelf ar tar python3 readelf; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: Required tool not found in PATH: $tool" >&2
    exit 1
  fi
done

BASE_APP_VER="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["version"])' "$REPO_ROOT/webos/meta/appinfo.json")"
APP_VER="$(python3 "$REPO_ROOT/scripts/webos/ci/webos_version.py" --version "$PKG_VERSION_ARG" --ref-name "${GITHUB_REF_NAME:-}" --appinfo "$REPO_ROOT/webos/meta/appinfo.json")"
echo "=== [webos6-22] Target version: $APP_VER (base appinfo: $BASE_APP_VER, include_libass=$INCLUDE_LIBASS) ==="

# Ensure bundled glibc 2.41 + NDK C++ + 3 shims exist in cache
REQUIRED_COMPAT_LIBS=(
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
  libstdc++.so.6
  libgcc_s.so.1
  libatomic.so.1
  libsqlite3.so.0
  libwl-marshal-flags-shim.so
  libwayland-egl.so.1
  libSDL2-2.0.so.0
)

NEED_SETUP=0
for lib in "${REQUIRED_COMPAT_LIBS[@]}"; do
  if [ ! -f "$RUNTIME_DIR/$lib" ]; then
    NEED_SETUP=1
    break
  fi
done
if [ "$NEED_SETUP" -eq 1 ]; then
  echo "=== [webos6-22] Runtime cache incomplete; running setup_webos6_22_runtime.sh ==="
  "$REPO_ROOT/scripts/webos/setup_webos6_22_runtime.sh"
fi

# Locate base unpatched IPK
ORIG_IPK="$ORIG_IPK_ARG"
if [ -z "$ORIG_IPK" ] || [ ! -f "$ORIG_IPK" ]; then
  ORIG_IPK="$(find "$REPO_ROOT/build" -path "$REPO_ROOT/build/webos_libass" -prune -o -name "*.ipk" -print 2>/dev/null \
    | grep -v -E "(-32bit|_webos23-24|_webos25-26|_webos6-22|_webos6-24|_webos6|_libass)\.ipk" | head -n 1 || true)"
fi
if [ -z "$ORIG_IPK" ] || [ ! -f "$ORIG_IPK" ]; then
  ORIG_IPK="$OUT_DIR/com.edde746.plezy_${APP_VER}_arm_webos25-26.ipk"
fi
if [ ! -f "$ORIG_IPK" ] && [ -f "$OUT_DIR/com.edde746.plezy_${BASE_APP_VER}_arm_webos25-26.ipk" ]; then
  ORIG_IPK="$OUT_DIR/com.edde746.plezy_${BASE_APP_VER}_arm_webos25-26.ipk"
fi
if [ ! -f "$ORIG_IPK" ]; then
  echo "ERROR: Base IPK not found. Pass --orig-ipk <path> or run 'flutter-webos build webos --release' first." >&2
  exit 1
fi
ORIG_IPK="$(readlink -f "$ORIG_IPK")"

if [ "$SIDE_BY_SIDE" -eq 1 ]; then
  TARGET_APP_ID="com.edde746.plezy.webos622"
  PKG_PREFIX="com.edde746.plezy.webos622"
  PKG_SUFFIX="_sxs"
else
  TARGET_APP_ID="com.edde746.plezy"
  PKG_PREFIX="com.edde746.plezy"
  PKG_SUFFIX=""
fi

mkdir -p "$OUT_DIR"
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/plezy_webos6_stage.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

mkdir -p "$STAGE_DIR/ipk_extract" "$STAGE_DIR/data_extract" "$STAGE_DIR/ctrl_extract"

echo "=== [webos6-22] Extracting base IPK: $(basename "$ORIG_IPK") ==="
(cd "$STAGE_DIR/ipk_extract" && ar x "$ORIG_IPK")
(cd "$STAGE_DIR/data_extract" && tar -xzf "$STAGE_DIR/ipk_extract/data.tar.gz")
(cd "$STAGE_DIR/ctrl_extract" && tar -xzf "$STAGE_DIR/ipk_extract/control.tar.gz")

ORIG_APP_DIR="$(dirname "$(find "$STAGE_DIR/data_extract" -name "plezy" -type f | head -n 1)")"
if [ -z "$ORIG_APP_DIR" ] || [ ! -d "$ORIG_APP_DIR" ]; then
  echo "ERROR: Could not locate plezy binary inside base IPK" >&2
  exit 1
fi

APP_DIR="$ORIG_APP_DIR"
ORIG_PKG_DIR="$STAGE_DIR/data_extract/usr/palm/packages/$(basename "$ORIG_APP_DIR")"
PKG_DIR="$ORIG_PKG_DIR"
if [ "$SIDE_BY_SIDE" -eq 1 ]; then
  APP_DIR="$(dirname "$ORIG_APP_DIR")/$TARGET_APP_ID"
  [ "$ORIG_APP_DIR" = "$APP_DIR" ] || mv "$ORIG_APP_DIR" "$APP_DIR"
  PKG_DIR="$STAGE_DIR/data_extract/usr/palm/packages/$TARGET_APP_ID"
  if [ -d "$ORIG_PKG_DIR" ] && [ "$ORIG_PKG_DIR" != "$PKG_DIR" ]; then
    mv "$ORIG_PKG_DIR" "$PKG_DIR"
  fi
fi

# Stamp 3-part SemVer & App ID into staged appinfo.json, packageinfo.json, and control
python3 - "$APP_DIR/appinfo.json" "$PKG_DIR/packageinfo.json" "$STAGE_DIR/ctrl_extract/control" "$TARGET_APP_ID" "$APP_VER" "$SIDE_BY_SIDE" << 'PYEOF'
import json
import re
import sys
from pathlib import Path

appinfo_path = Path(sys.argv[1])
packageinfo_path = Path(sys.argv[2])
control_path = Path(sys.argv[3])
target_id = sys.argv[4]
pkg_ver = sys.argv[5]
side_by_side = sys.argv[6] == "1"

for p in (appinfo_path, packageinfo_path, control_path):
    if not p.is_file():
        sys.exit(f"ERROR: Missing staged metadata file: {p}")

info = json.loads(appinfo_path.read_text(encoding="utf-8"))
info["id"] = target_id
info["version"] = pkg_ver
if side_by_side:
    info["title"] = "Plezy (webOS 6-22)"
appinfo_path.write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")

pkg_info = json.loads(packageinfo_path.read_text(encoding="utf-8"))
pkg_info["id"] = target_id
pkg_info["version"] = pkg_ver
pkg_info["app"] = target_id
packageinfo_path.write_text(json.dumps(pkg_info, indent=2) + "\n", encoding="utf-8")

ctrl = control_path.read_text(encoding="utf-8")
ctrl = re.sub(r"^Package:\s*.*$", f"Package: {target_id}", ctrl, flags=re.MULTILINE)
if re.search(r"^Version:\s*.*$", ctrl, flags=re.MULTILINE):
    ctrl = re.sub(r"^Version:\s*.*$", f"Version: {pkg_ver}", ctrl, flags=re.MULTILINE)
else:
    ctrl = ctrl.rstrip("\n") + f"\nVersion: {pkg_ver}\n"
control_path.write_text(ctrl, encoding="utf-8")
PYEOF

# Strip unreachable desktop assets (same as build_32bit_ipk.sh)
ASSETS_DIR="$APP_DIR/data/flutter_assets/assets"
rm -rf \
  "$ASSETS_DIR/shaders/artcnn" \
  "$ASSETS_DIR/shaders/anime4k" \
  "$ASSETS_DIR/shaders/nvscaler"
rm -f "$ASSETS_DIR/licenses/SpatialAudioBridge.txt"

# Clean appdata directory
rm -rf "$APP_DIR/appdata/"* "$APP_DIR/appdata/".[!.]* "$APP_DIR/appdata/"..?* 2>/dev/null || true
chmod 0777 "$APP_DIR/appdata" 2>/dev/null || true

# Remove any native-glibc compat shim if an already-patched IPK was passed
rm -f "$APP_DIR/lib/libwebos_compat32.so"

# Default: bundle native libplezy_ass.so (resolves against bundled glibc 2.41 via DT_RPATH)
if [ "$INCLUDE_LIBASS" = "1" ]; then
  LIBASS_SO="$REPO_ROOT/build/webos_libass/libplezy_ass.so"
  if [ ! -f "$LIBASS_SO" ] || [ "$REPO_ROOT/native/webos_libass/plezy_ass_bridge.c" -nt "$LIBASS_SO" ]; then
    echo "=== [webos6-22] Building libplezy_ass.so (PLEZY_WEBOS6_22_INCLUDE_LIBASS=1) ==="
    "$REPO_ROOT/scripts/webos/build_libass_so.sh"
  fi
  cp -f "$LIBASS_SO" "$APP_DIR/lib/libplezy_ass.so"
  chmod 0755 "$APP_DIR/lib/libplezy_ass.so"
else
  rm -f "$APP_DIR/lib/libplezy_ass.so"
fi

# Stage bundled glibc 2.41 + NDK C++ runtime + 3 webOS 6 shims into lib/compat/
COMPAT_DIR="$APP_DIR/lib/compat"
rm -rf "$COMPAT_DIR"
mkdir -p "$COMPAT_DIR"
for lib in "${REQUIRED_COMPAT_LIBS[@]}"; do
  cp -fL "$RUNTIME_DIR/$lib" "$COMPAT_DIR/$lib"
  chmod 0755 "$COMPAT_DIR/$lib"
done

# Neutralize firmware /etc/ld.so.preload (/lib/libSegFault.so linked against old glibc 2.28)
echo "=== [webos6-22] Patching bundled ld-linux.so.3 (/etc/ld.so.preload -> /etc/ld.so.nopreld) ==="
python3 - "$COMPAT_DIR/ld-linux.so.3" << 'PYEOF'
import sys
p = sys.argv[1]
b = open(p, "rb").read()
old, new = b"/etc/ld.so.preload\0", b"/etc/ld.so.nopreld\0"
assert len(old) == len(new)
n = b.count(old)
if n != 1:
    sys.exit(f"ERROR: expected exactly 1 occurrence of {old!r} in {p}, found {n}")
open(p, "wb").write(b.replace(old, new, 1))
PYEOF

# Patch plezy executable: PT_INTERP -> bundled loader, DT_RPATH -> lib/compat first, direct NEEDED
INSTALL_DIR="/media/developer/apps/usr/palm/applications/${TARGET_APP_ID}"
EXE="$APP_DIR/plezy"
chmod 0755 "$EXE"

echo "=== [webos6-22] Patching plezy PT_INTERP, DT_RPATH & DT_NEEDED ==="
EXISTING_NEEDED="$(patchelf --print-needed "$EXE" 2>/dev/null || true)"
EXE_PATCH_ARGS=(
  --set-interpreter "${INSTALL_DIR}/lib/compat/ld-linux.so.3"
  --force-rpath
  --set-rpath '$ORIGIN/lib/compat:$ORIGIN/lib:$ORIGIN'
)
if echo "$EXISTING_NEEDED" | grep -qx "libwebos_compat32.so"; then
  EXE_PATCH_ARGS+=(--remove-needed libwebos_compat32.so)
fi
for needed_lib in \
  libwl-marshal-flags-shim.so \
  libpthread.so.0 \
  libdl.so.2 \
  librt.so.1 \
  libSDL2-2.0.so.0; do
  if ! echo "$EXISTING_NEEDED" | grep -qx "$needed_lib"; then
    EXE_PATCH_ARGS+=(--add-needed "$needed_lib")
  fi
done
patchelf "${EXE_PATCH_ARGS[@]}" "$EXE"

# Patch every bundled lib/*.so with DT_RPATH (never DT_RUNPATH)
echo "=== [webos6-22] Patching lib/*.so DT_RPATH ==="
for sofile in "$APP_DIR/lib/"*.so; do
  [ -f "$sofile" ] && [ ! -L "$sofile" ] || continue
  chmod u+w "$sofile"
  so_needed="$(patchelf --print-needed "$sofile" 2>/dev/null || true)"
  SO_ARGS=(--force-rpath --set-rpath '$ORIGIN/compat:$ORIGIN')
  if echo "$so_needed" | grep -qx "libwebos_compat32.so"; then
    SO_ARGS+=(--remove-needed libwebos_compat32.so)
  fi
  patchelf "${SO_ARGS[@]}" "$sofile"
done

# Runtime shim marker files:
# - compat-back-as-key: deliver remote Back as key event so the shim does not
#   double-pop against Plezy's own Back-key handler (commit c62603e4b).
# - Single-surface mode (default in wl_marshal_flags_shim.c when compat-dual-surface
#   is absent): saves VRAM on the C1's tight ~525 MB MemAvailable budget.
rm -f "$APP_DIR/compat-dual-surface"
: > "$APP_DIR/compat-back-as-key"

# Recalculate Installed-Size accurately
INSTALLED_BYTES="$(du -sb "$STAGE_DIR/data_extract/usr" | awk '{print $1}')"
python3 - "$STAGE_DIR/ctrl_extract/control" "$INSTALLED_BYTES" << 'PYEOF'
import re
import sys
from pathlib import Path

control_path = Path(sys.argv[1])
installed_bytes = sys.argv[2]
ctrl = control_path.read_text(encoding="utf-8")
if re.search(r"^Installed-Size:\s*\d+", ctrl, flags=re.MULTILINE):
    ctrl = re.sub(r"^Installed-Size:\s*\d+", f"Installed-Size: {installed_bytes}", ctrl, flags=re.MULTILINE)
else:
    ctrl = ctrl.rstrip("\n") + f"\nInstalled-Size: {installed_bytes}\n"
control_path.write_text(ctrl, encoding="utf-8")
PYEOF

OUT_IPK="$OUT_DIR/${PKG_PREFIX}_${APP_VER}_arm_webos6-22${PKG_SUFFIX}.ipk"
echo "=== [webos6-22] Packing ares-compatible IPK: $(basename "$OUT_IPK") (Installed-Size=${INSTALLED_BYTES}) ==="
(
  cd "$STAGE_DIR/data_extract"
  tar --format=ustar --numeric-owner --owner=0 --group=0 -czf "$STAGE_DIR/ipk_extract/data.tar.gz" ./usr
)
(
  cd "$STAGE_DIR/ctrl_extract"
  tar --format=ustar --numeric-owner --owner=0 --group=0 -czf "$STAGE_DIR/ipk_extract/control.tar.gz" ./control
)

python3 - "$OUT_IPK" "$STAGE_DIR/ipk_extract/debian-binary" "$STAGE_DIR/ipk_extract/control.tar.gz" "$STAGE_DIR/ipk_extract/data.tar.gz" << 'PYEOF'
import os
import sys
import time

out_path = sys.argv[1]
member_paths = sys.argv[2:]
epoch = int(time.time())

def ar_header(name: str, size: int) -> bytes:
    hdr = (
        f"{name:<16}"
        f"{epoch:<12}"
        f"{'0':<6}"
        f"{'0':<6}"
        f"{'100644':<8}"
        f"{size:<10}"
        "`\n"
    ).encode("ascii")
    assert len(hdr) == 60
    return hdr

with open(out_path, "wb") as out:
    out.write(b"!<arch>\n")
    for p in member_paths:
        name = os.path.basename(p)
        data = open(p, "rb").read()
        out.write(ar_header(name, len(data)))
        out.write(data)
        if len(data) % 2 != 0:
            out.write(b"\n")
PYEOF

# Built-in end-to-end verification gate (ar headers + control.tar.gz + ELF + webOS 6-22 DT_NEEDED)
echo "=== [webos6-22] Running built-in IPK & ELF verification gate ==="
python3 - "$OUT_IPK" "$TARGET_APP_ID" "$INCLUDE_LIBASS" << 'PYEOF'
import io
import os
import re
import subprocess
import sys
import tarfile

ipk_path = sys.argv[1]
app_id = sys.argv[2]
include_libass = sys.argv[3] == "1"

problems = []

# 1. Verify outer ar headers match ares-package (fixes -5: ipk verified failed)
raw = open(ipk_path, "rb").read()
if not raw.startswith(b"!<arch>\n"):
    sys.exit("VERIFY FAIL: missing !<arch> magic")

members = {}
pos = 8
expected_order = ["debian-binary", "control.tar.gz", "data.tar.gz"]
seen_order = []
while pos + 60 <= len(raw):
    hdr = raw[pos:pos + 60]
    raw_name = hdr[0:16].decode("latin1")
    mtime = int(hdr[16:28].decode("latin1").strip())
    mode = hdr[40:48].decode("latin1").strip()
    size = int(hdr[48:58].decode("latin1").strip())
    end = hdr[58:60]
    if "/" in raw_name:
        problems.append(f"ar member {raw_name!r} has GNU trailing '/'")
    if mtime <= 0:
        problems.append(f"ar member {raw_name.strip()!r} has epoch-0 mtime={mtime}")
    if mode != "100644":
        problems.append(f"ar member {raw_name.strip()!r} has mode={mode!r}, expected '100644'")
    if end != b"`\n":
        problems.append(f"ar member {raw_name.strip()!r} has invalid trailer {end!r}")
    name = raw_name.strip()
    seen_order.append(name)
    members[name] = raw[pos + 60:pos + 60 + size]
    pos += 60 + size + (size & 1)

if seen_order != expected_order:
    problems.append(f"ar member order {seen_order}, expected {expected_order}")

# 2. Verify control.tar.gz has ./control only (no stray ./)
with tarfile.open(fileobj=io.BytesIO(members["control.tar.gz"]), mode="r:gz") as ctar:
    cnames = [m.name for m in ctar.getmembers()]
    if cnames != ["./control"] and cnames != ["control"]:
        problems.append(f"control.tar.gz unexpected entries: {cnames}")

# 3. Inspect data.tar.gz ELFs & markers
prefix = f"usr/palm/applications/{app_id}/"
app_files = {}
with tarfile.open(fileobj=io.BytesIO(members["data.tar.gz"]), mode="r:gz") as dtar:
    for m in dtar.getmembers():
        clean = m.name.lstrip("./")
        if clean.startswith(prefix):
            rel = clean[len(prefix):]
            if m.isfile():
                app_files[rel] = dtar.extractfile(m).read()
            elif m.issym():
                problems.append(f"unexpected symlink in app dir: {rel} -> {m.linkname}")

if "compat-back-as-key" not in app_files:
    problems.append("missing compat-back-as-key marker file")
if "compat-dual-surface" in app_files:
    problems.append("unexpected compat-dual-surface marker file (should be single-surface)")
if include_libass and "lib/libplezy_ass.so" not in app_files:
    problems.append("PLEZY_WEBOS6_22_INCLUDE_LIBASS=1 but lib/libplezy_ass.so missing")
if not include_libass and "lib/libplezy_ass.so" in app_files:
    problems.append("PLEZY_WEBOS6_22_INCLUDE_LIBASS=0 but lib/libplezy_ass.so still bundled")

sqlite_blob = app_files.get("lib/compat/libsqlite3.so.0", b"")
if not sqlite_blob:
    problems.append("missing lib/compat/libsqlite3.so.0")
else:
    import re as _re
    _fd = os.memfd_create("sqlite_check")
    try:
        os.write(_fd, sqlite_blob)
        _syms = subprocess.run(["readelf", "--dyn-syms", "-W", f"/proc/self/fd/{_fd}"],
                               capture_output=True, text=True, pass_fds=(_fd,)).stdout
    finally:
        os.close(_fd)
    if not _re.search(r"\sDEFAULT\s+\d+\s+sqlite3_stmt_isexplain", _syms):
        problems.append("lib/compat/libsqlite3.so.0 does not export sqlite3_stmt_isexplain")

ld_blob = app_files.get("lib/compat/ld-linux.so.3", b"")
if b"/etc/ld.so.preload\0" in ld_blob:
    problems.append("bundled ld-linux.so.3 still contains /etc/ld.so.preload")
if ld_blob.count(b"/etc/ld.so.nopreld\0") != 1:
    problems.append("bundled ld-linux.so.3 missing /etc/ld.so.nopreld patch")

def run_readelf(args, blob):
    fd = os.memfd_create("verify_elf")
    try:
        os.write(fd, blob)
        os.lseek(fd, 0, os.SEEK_SET)
        return subprocess.run(["readelf"] + args + [f"/proc/self/fd/{fd}"],
                              capture_output=True, text=True, pass_fds=(fd,)).stdout
    finally:
        os.close(fd)

# Verified webOS 6.0 (LG C1) firmware system libraries
WEBOS6_SYSTEM_LIBS = {
    "libxkbcommon.so.0",
    "libwayland-client.so.0",
    "libwayland-cursor.so.0",
    "libEGL.so.1",
    "libGLESv2.so.2",
    "libsystemd.so.0",
    "libPmLogLib.so.3",
    "libwayland-webos-client.so.1",
    "libglib-2.0.so.0",
    "libluna-service2++.so.3",
    "libluna-service2.so.3",
    "libwebosi18n.so.1",
    "libfontconfig.so.1",
    "libfreetype.so.6",
    "libsqlite3.so.0",
    "libpbnjson_cpp.so.2",
    "libNDL_media.so.1",
}

bundled_names = {
    os.path.basename(k)
    for k in app_files
    if k.startswith("lib/") and ".so" in os.path.basename(k)
}

# Check plezy main binary
exe_blob = app_files.get("plezy")
if not exe_blob:
    problems.append("missing plezy executable")
else:
    expected_interp = f"/media/developer/apps/usr/palm/applications/{app_id}/lib/compat/ld-linux.so.3"
    l_out = run_readelf(["-lW"], exe_blob)
    d_out = run_readelf(["-dW"], exe_blob)
    if expected_interp not in l_out:
        problems.append(f"plezy PT_INTERP does not match {expected_interp}")
    if "Library runpath:" in d_out:
        problems.append("plezy uses DT_RUNPATH instead of DT_RPATH")
    if "Library rpath: [$ORIGIN/lib/compat:$ORIGIN/lib:$ORIGIN]" not in d_out:
        problems.append("plezy missing expected DT_RPATH [$ORIGIN/lib/compat:$ORIGIN/lib:$ORIGIN]")
    needed = re.findall(r"Shared library: \[([^\]]+)\]", d_out)
    for req in ("libwl-marshal-flags-shim.so", "libpthread.so.0", "libdl.so.2", "librt.so.1", "libSDL2-2.0.so.0"):
        if req not in needed:
            problems.append(f"plezy missing direct DT_NEEDED {req}")
    for n in needed:
        if n not in bundled_names and n not in WEBOS6_SYSTEM_LIBS:
            problems.append(f"plezy unresolved DT_NEEDED on webOS 6: {n}")

# Check all lib/*.so
for rel, blob in sorted(app_files.items()):
    if not rel.startswith("lib/") or rel.startswith("lib/compat/"):
        continue
    if not blob.startswith(b"\x7fELF"):
        continue
    d_out = run_readelf(["-dW"], blob)
    if "Library runpath:" in d_out:
        problems.append(f"{rel} uses DT_RUNPATH instead of DT_RPATH")
    if "Library rpath: [$ORIGIN/compat:$ORIGIN]" not in d_out:
        problems.append(f"{rel} missing expected DT_RPATH [$ORIGIN/compat:$ORIGIN]")
    needed = re.findall(r"Shared library: \[([^\]]+)\]", d_out)
    for n in needed:
        if n not in bundled_names and n not in WEBOS6_SYSTEM_LIBS:
            problems.append(f"{rel} unresolved DT_NEEDED on webOS 6: {n}")

if problems:
    print(f"ERROR: Verification failed for {os.path.basename(ipk_path)} ({len(problems)} issue(s)):", file=sys.stderr)
    for item in problems:
        print(f"  - {item}", file=sys.stderr)
    sys.exit(1)

print(f"VERIFY PASS: {os.path.basename(ipk_path)} ({len(raw):,} bytes, {len(bundled_names)} bundled .so, ar/ELF/webOS 6-22 checks clean)")
PYEOF

ls -lh "$OUT_IPK"
