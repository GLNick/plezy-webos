#!/usr/bin/env bash
# Creates the GitHub release <tag> with all three unified IPKs in dist/
# (webos25-26, webos23-24, webos6-22), their Homebrew Channel manifest and
# repository JSON files (6 JSONs), SHA256SUMS.txt (10 assets total), and
# release notes.
# Needs GH_TOKEN with contents:write on <repo>.
# Usage: publish.sh <owner/name> <tag>
set -euo pipefail
REPO="$1"
TAG="$2"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
DIST="$REPO_ROOT/dist"

PKG_VER="$(python3 "$REPO_ROOT/scripts/webos/ci/webos_version.py" \
  --ref-name "$TAG" \
  --appinfo "$REPO_ROOT/webos/meta/appinfo.json")"

python3 "$REPO_ROOT/scripts/webos/ci/make_homebrew_repo.py" "$DIST" --repo "$REPO" --tag "$TAG"

(
  cd "$DIST"
  sha256sum \
    "com.edde746.plezy_${PKG_VER}_arm_webos25-26.ipk" \
    "com.edde746.plezy_${PKG_VER}_arm_webos23-24.ipk" \
    "com.edde746.plezy_${PKG_VER}_arm_webos6-22.ipk" > SHA256SUMS.txt
)

ASSETS=()
require_single_asset() {
  local glob="$1"
  local matches=()
  shopt -s nullglob
  matches=("$DIST"/$glob)
  shopt -u nullglob
  if [ "${#matches[@]}" -ne 1 ] || [ ! -f "${matches[0]}" ]; then
    echo "ERROR: Expected exactly 1 file matching '$DIST/$glob', found ${#matches[@]}" >&2
    exit 1
  fi
  ASSETS+=("${matches[0]}")
}

require_single_asset "*_${PKG_VER}_arm_webos25-26.ipk"
require_single_asset "*_${PKG_VER}_arm_webos23-24.ipk"
require_single_asset "*_${PKG_VER}_arm_webos6-22.ipk"
require_single_asset "plezy-webos25-26.manifest.json"
require_single_asset "plezy-webos25-26.repo.json"
require_single_asset "plezy-webos23-24.manifest.json"
require_single_asset "plezy-webos23-24.repo.json"
require_single_asset "plezy-webos6-22.manifest.json"
require_single_asset "plezy-webos6-22.repo.json"
require_single_asset "SHA256SUMS.txt"

NOTES_TMP="$(mktemp)"
trap 'rm -f "$NOTES_TMP"' EXIT
sed -e "s|__REPO__|${REPO}|g" -e "s|__PKG_VER__|${PKG_VER}|g" -e "s|__TAG__|${TAG}|g" << 'NOTES_EOF' > "$NOTES_TMP"
Native 32-bit ARM (`armv7l`) packages of Plezy for LG webOS TVs (`__TAG__`, webOS package version `__PKG_VER__`).

All three builds (**`webos25-26`**, **`webos23-24`**, and **`webos6-22`**) include native `libass 0.17.4` ASS/SSA subtitle rendering out of the box and share the application ID `com.edde746.plezy` — enable **only one** Homebrew repository or IPK on a TV at a time.

> **Migration Notice (`2.26.11`+):** The previous `plezy-webos6-24.repo.json` feed has been split and renamed into accurate version ranges. If you previously subscribed to `plezy-webos6-24.repo.json` in Homebrew Channel, remove it and add **`plezy-webos23-24.repo.json`** (for webOS 23/24 and 2022–2024 Re:New TVs) or **`plezy-webos6-22.repo.json`** (for webOS 6–22 TVs such as 2021 C1/G1/B1 and un-updated 2022 models). Because all builds share `com.edde746.plezy`, your login and settings stay intact.

### Which Version Should I Pick?

| Target | TV Models & webOS Version | Runtime Baseline | Homebrew Repository URL (add in Homebrew Settings) | Direct Manifest URL |
| :--- | :--- | :--- | :--- | :--- |
| **`webos25-26`** | **2025+ LG TVs** shipped with webOS 25 or 26 from the factory (e.g. C5 / G5 / B5) | Native `glibc 2.38`, `wl_webos_shell` v2 | https://github.com/__REPO__/releases/latest/download/plezy-webos25-26.repo.json | https://github.com/__REPO__/releases/latest/download/plezy-webos25-26.manifest.json |
| **`webos23-24`** | **webOS 23 & 24 TVs**, **and** 2022–2024 TVs upgraded to webOS 24 or 25 via **LG Re:New** (e.g. C2/C3/C4, G2/G3/G4) | Native `glibc 2.35`, `wl_webos_shell` v1 (`libwebos_compat32.so`) | https://github.com/__REPO__/releases/latest/download/plezy-webos23-24.repo.json | https://github.com/__REPO__/releases/latest/download/plezy-webos23-24.manifest.json |
| **`webos6-22`** | **webOS 6–22 TVs** (e.g. 2021 LG C1 / G1 / B1 and un-updated 2022 models); also works as a fallback if an un-updated webOS 23 TV fails to launch `webos23-24` | Bundled Debian 13 `armel` `glibc 2.41` + `libsqlite3` + Wayland/EGL/SDL2 shims (kernel 4.4+) | https://github.com/__REPO__/releases/latest/download/plezy-webos6-22.repo.json | https://github.com/__REPO__/releases/latest/download/plezy-webos6-22.manifest.json |

**Simple Decision Rule:**
1. **2025+ TV bought with webOS 25/26?** → Pick **`webos25-26`**.
2. **webOS 23 or 24 TV, or a 2022–2024 TV updated to webOS 24/25 via LG Re:New?** → Pick **`webos23-24`**.
3. **2021 TV (webOS 6, e.g. C1/G1/B1), un-updated 2022 TV (webOS 22), or `webos23-24` closes immediately on launch?** → Pick **`webos6-22`**.

### Highlights (`2.26.11`)

* **New `webos6-22` Build (Hardware-Verified on LG OLED55C17LB / webOS 6.0):** Full native Flutter UI, NDL HDR + Dolby Atmos playback, SQLite/Drift persistence, Magic Remote Back handling, and native `libass 0.17.4` ASS/SSA subtitle rendering on kernel 4.4 / `glibc 2.28` TVs.
* **Fixed `-5: ipk verified failed` on webOS 6:** Outer `ar` archive headers now match `ares-package` exactly (no GNU trailing `/`, live timestamps, `mode 100644`, `./control`-only `control.tar.gz`).
* **Tight-RAM (`MemAvailable`) Hardening:** Automatically detects TVs with `< 768 MiB` `MemAvailable` (such as the LG C1) to bound Flutter `imageCache` (40 MB / 200 items), Skia resource cache (28 MB), MKV subtitle prefetch/attachment windows, and `libass` (720p render surface + 256 glyphs / 8 MB bitmap cache) while keeping full `1920x1080` `libass` unchanged on webOS 23–26 TVs.
* **Sharper 16:9 Episode Thumbnails:** Floored 16:9 thumbnail decode density on 1080p webOS surfaces (`440×248` with bicubic filtering) so episode thumbnails look crisp on 55"+ 4K panels without increasing poster/backdrop RAM.
* **Session 404 Artwork Negative Cache & Fallback:** Permanently missing (`HTTP 404`) artwork URLs are cached in a bounded session LRU to eliminate repeated 404 retry storms during browsing/scrolling, with graceful `EpisodeCard` fallback to `parentThumb` / `grandparentThumb`.
* **Unified 3-Target IPK & Homebrew Channel Feeds:** Clean version-range naming (`webos25-26`, `webos23-24`, `webos6-22`) with `SHA256SUMS.txt` attached to every release.

### Installation, Automatic Updates & Package Versioning

* **webOS Homebrew Channel:** Open Homebrew Channel on your TV, go to **Settings -> Repositories**, and add **only ONE `.repo.json` URL** matching your TV from the table above (never enter a `.manifest.json` URL there, and never enable multiple Plezy repositories at once).
* **Manual Installation:** Download the matching `.ipk` file from the release assets below (`com.edde746.plezy___PKG_VER___arm_<target>.ipk`), optionally verify against `SHA256SUMS.txt`, and install via **webOS Dev Manager** or `ares-install <package>.ipk`.
* **Why package version `__PKG_VER__`?** LG webOS strictly requires a 3-part numeric `MAJOR.MINOR.PATCH` version. Release tags `v<MAJOR>.<MINOR>.<PATCH>-webos.<REV>` map `PATCH_FINAL = PATCH * 100 + REV` (for example, `v2.26.0-webos.11` -> `2.26.11`, and `v2.26.1-webos.1` -> `2.26.101`) so Homebrew Channel detects every update automatically.

### Third-Party & LGPL Notice (`webos6-22`)

The **`webos6-22`** package bundles unmodified runtime shared libraries to run on older webOS kernels and C runtimes:
* **Debian 13 (`trixie`) `armel` `libc6` (`glibc 2.41`, LGPL-2.1+)** and **`libsqlite3-0` (Public Domain)** — corresponding source packages are available from `https://deb.debian.org/debian` (Debian 13 `trixie` archive).
* **LG Starfish NDK GCC 13 runtime (`libstdc++.so.6`, `libgcc_s.so.1`, `libatomic.so.1`, GPL-3.0 with GCC Runtime Library Exception)**.
* **Wayland / EGL / NDL-SDL2 shims** compiled from pinned sources of [`Webos-Flutter-Legacy-TV/flutter-webos`](https://github.com/Webos-Flutter-Legacy-TV/flutter-webos) (`efb3780e34`).
NOTES_EOF

gh release delete "$TAG" --repo "$REPO" --yes 2>/dev/null || true
gh release create "$TAG" --repo "$REPO" --title "$TAG" --notes-file "$NOTES_TMP" \
  "${ASSETS[@]}"
