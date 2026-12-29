#!/bin/zsh
set -euo pipefail

cd -- "${0:A:h}"
stage="$(mktemp -d "${TMPDIR:-/tmp}/edgephoto-build.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
app="$stage/Jiyusaeso.app"
destination="${1:-$HOME/Applications/Jiyusaeso.app}"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
for arch in arm64 x86_64; do
    xcrun swiftc -O -target "$arch-apple-macos13.0" \
        -o "$stage/$arch" Sources/main.swift Sources/PhotoStore.swift
done
xcrun lipo -create "$stage/arm64" "$stage/x86_64" -output "$app/Contents/MacOS/Jiyusaeso"
codesign --force --sign - "$app"
mkdir -p -- "${destination:h}"
ditto --noextattr "$app" "$destination"
codesign --verify --strict "$destination"
print -r -- "$destination"
