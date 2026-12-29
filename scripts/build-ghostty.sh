#!/bin/bash
# Builds the terminal engine (libghostty) into Frameworks/GhosttyKit.xcframework.
#   scripts/build-ghostty.sh               current machine's architecture (debug builds)
#   scripts/build-ghostty.sh --universal   Apple silicon and Intel (release builds)
# The source is pinned by scripts/ghostty/COMMIT and changed by scripts/ghostty/ghostty.patch. The result is
# reused until one of them or this script changes, so only the first build downloads Ghostty and Zig and takes minutes.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

TARGET=native
if [[ "${1:-}" == "--universal" ]]; then TARGET=universal; fi

COMMIT="$(tr -d '[:space:]' < scripts/ghostty/COMMIT)"
PATCH="$ROOT/scripts/ghostty/ghostty.patch"
SOURCE="$ROOT/vendor/ghostty"
KIT="$ROOT/Frameworks/GhosttyKit.xcframework"
STAMP="$ROOT/Frameworks/GhosttyKit.stamp"
WANT="$COMMIT $(cat "$PATCH" scripts/build-ghostty.sh | shasum -a 256 | cut -d ' ' -f 1)"

# A universal framework also serves debug builds.
if [[ -f "$KIT/Info.plist" && -d "$ROOT/Frameworks/share/terminfo" ]]; then
    HAVE="$(cat "$STAMP" 2>/dev/null || true)"
    if [[ "$HAVE" == "$WANT universal" || "$HAVE" == "$WANT $TARGET" ]]; then exit 0; fi
fi

ZIG_VERSION=0.17.0
case "$(uname -m)" in
    arm64) ZIG_ARCH=aarch64; ZIG_SHA256=b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a ;;
    x86_64) ZIG_ARCH=x86_64; ZIG_SHA256=4f9a1c5269aa17ebda5e6d3c2b89d6cbf36f7d2b22a0306e9ab98f25f95529c6 ;;
    *) echo "error: unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac

DOWNLOADS="$(mktemp -d)"
trap 'rm -rf "$DOWNLOADS"' EXIT

ZIG_DIR="$ROOT/.tools/zig"
if [[ "$("$ZIG_DIR/zig" version 2>/dev/null || true)" != "$ZIG_VERSION" ]]; then
    curl -fL --proto '=https' -o "$DOWNLOADS/zig.tar.xz" \
        "https://ziglang.org/download/$ZIG_VERSION/zig-$ZIG_ARCH-macos-$ZIG_VERSION.tar.xz"
    echo "$ZIG_SHA256  $DOWNLOADS/zig.tar.xz" | shasum -a 256 -c -
    rm -rf "$ZIG_DIR"
    mkdir -p "$ZIG_DIR"
    tar -xJf "$DOWNLOADS/zig.tar.xz" -C "$ZIG_DIR" --strip-components 1
fi

# Ghostty compiles its shaders with the Metal toolchain, a separate Xcode component.
if ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then
    xcodebuild -downloadComponent MetalToolchain
fi

# Always start from the pinned source, so that a changed patch applies cleanly.
curl -fL --proto '=https' -o "$DOWNLOADS/ghostty.tar.gz" \
    "https://github.com/ghostty-org/ghostty/archive/$COMMIT.tar.gz"
rm -rf "$SOURCE"
mkdir -p "$SOURCE"
tar -xzf "$DOWNLOADS/ghostty.tar.gz" -C "$SOURCE" --strip-components 1
patch -d "$SOURCE" -p1 --forward --silent < "$PATCH"

# The archive has no Git history to read a version from; without an explicit one, Ghostty's build would
# read Sumi's. The caches live outside the source folder and survive a patch change.
VERSION="$(sed -n 's/^ *\.version = "\([0-9.]*\).*/\1/p' "$SOURCE/build.zig.zon" | head -n 1)"
(cd "$SOURCE" && "$ZIG_DIR/zig" build --cache-dir "$ROOT/.tools/zig-cache" \
    -Demit-xcframework=true "-Dxcframework-target=$TARGET" -Demit-macos-app=false \
    -Demit-exe=false -Demit-docs=false -Demit-themes=false -Dsentry=false -Di18n=false \
    -Doptimize=ReleaseFast "-Dversion-string=$VERSION")

mkdir -p Frameworks/share/ghostty
rm -rf "$KIT" Frameworks/share/terminfo Frameworks/share/ghostty/shell-integration
cp -R "$SOURCE/macos/GhosttyKit.xcframework" "$KIT"
# Ghostty names the universal library without the "lib" that SwiftPM requires of a static library.
for library in "$KIT"/macos-*/ghostty-internal.a; do
    [[ -f "$library" ]] || continue
    mv "$library" "$(dirname "$library")/libghostty-internal.a"
    for key in BinaryPath LibraryPath; do
        /usr/libexec/PlistBuddy -c "Set :AvailableLibraries:0:$key libghostty-internal.a" "$KIT/Info.plist"
    done
done
cp -R "$SOURCE/zig-out/share/terminfo" Frameworks/share/terminfo
cp -R "$SOURCE/zig-out/share/ghostty/shell-integration" Frameworks/share/ghostty/shell-integration
echo "$WANT $TARGET" > "$STAMP"
echo "$KIT"
