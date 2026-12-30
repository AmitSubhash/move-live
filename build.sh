#!/bin/bash
# Builds build/Move Live.app (universal, ad hoc signed) and build/Move-Live-macOS.zip.
# Needs macOS with Xcode or its command line tools. Usage: bash build.sh
set -euo pipefail

# Use the system tools and fixed settings so results do not depend on the caller's shell.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C TZ=UTC
umask 022

APP_NAME="Move Live"
EXECUTABLE=MoveLive
BUNDLE_ID=io.github.amitsubhash.MoveLive
MIN_MACOS=14.0
ARCHS=(arm64 x86_64)
# Timestamp for every packaged file. Override it with SOURCE_DATE_EPOCH.
EPOCH="${SOURCE_DATE_EPOCH:-1767225600}"

die() { echo "build.sh: $*" >&2; exit 1; }

[[ "$(uname -s)" == Darwin ]] || die "this script needs macOS"
xcrun --sdk macosx --find swiftc >/dev/null 2>&1 || die "Swift not found; run: xcode-select --install"

cd "$(dirname "${BASH_SOURCE[0]}")"
ROOT="$(pwd -P)"
shopt -s nullglob
SOURCES=(Sources/*.swift)
[[ ${#SOURCES[@]} -gt 0 ]] || die "no Swift files in Sources"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/move-live.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

APP="$WORK/$APP_NAME.app"
BINARY="$APP/Contents/MacOS/$EXECUTABLE"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Drawing icon"
xcrun --sdk macosx swiftc -swift-version 5 -gnone Tools/Icon.swift -o "$WORK/icon"
"$WORK/icon" "$WORK/AppIcon.iconset"
iconutil --convert icns --output "$APP/Contents/Resources/AppIcon.icns" "$WORK/AppIcon.iconset"

SLICES=()
for arch in "${ARCHS[@]}"; do
  echo "Compiling $arch"
  slice="$WORK/$EXECUTABLE-$arch"
  # Relative sources, no debug info and prefix maps keep local paths out of the binary.
  xcrun --sdk macosx swiftc \
    -swift-version 5 \
    -target "$arch-apple-macos$MIN_MACOS" \
    -module-name "$EXECUTABLE" \
    -O -whole-module-optimization -gnone \
    -file-prefix-map "$ROOT=." \
    -file-prefix-map "$WORK=." \
    -Xlinker -dead_strip \
    -Xlinker -reproducible \
    "${SOURCES[@]}" -o "$slice"
  xcrun strip -S -x "$slice"
  SLICES+=("$slice")
done
xcrun lipo -create "${SLICES[@]}" -output "$BINARY"
built_archs="$(xcrun lipo -archs "$BINARY")"
for arch in "${ARCHS[@]}"; do
  [[ " $built_archs " == *" $arch "* ]] || die "missing $arch in $built_archs"
done

cp Info.plist "$APP/Contents/Info.plist"
plutil -lint -s "$APP/Contents/Info.plist"

# Stop rather than ship a path that identifies whoever built this.
for private in "$ROOT" "$WORK" "${HOME:-}"; do
  [[ -n "$private" ]] || continue
  if grep -raqF -- "$private" "$APP"; then
    die "the app contains a local build path"
  fi
done

echo "Signing and packaging"
xattr -cr "$APP"
chmod -R u=rwX,go=rX "$APP"
codesign --force --sign - --timestamp=none --identifier "$BUNDLE_ID" "$APP"
codesign --verify --deep --strict "$APP"
find "$APP" -exec touch -h -t "$(date -u -r "$EPOCH" +%Y%m%d%H%M.%S)" {} +

ZIP="$WORK/Move-Live-macOS.zip"
ditto -c -k --norsrc --noextattr --noqtn --noacl --keepParent "$APP" "$ZIP"

mkdir -p build
rm -rf "build/$APP_NAME.app" build/Move-Live-macOS.zip
mv "$APP" build/
mv "$ZIP" build/

echo "Built build/$APP_NAME.app"
echo "Built build/Move-Live-macOS.zip"
