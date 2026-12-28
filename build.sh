#!/bin/zsh
set -euo pipefail

cd -- "${0:A:h}"
stage="$(mktemp -d "${TMPDIR:-/tmp}/edgephoto-build.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
app="$stage/EdgePhoto.app"
destination="${1:-$HOME/Applications/EdgePhoto.app}"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
xcrun swiftc -O -target "$(uname -m)-apple-macos13.0" \
    -o "$app/Contents/MacOS/EdgePhoto" Sources/main.swift Sources/PhotoStore.swift
codesign --force --sign - "$app"
mkdir -p -- "${destination:h}"
ditto --noextattr "$app" "$destination"
codesign --verify --strict "$destination"
print -r -- "$destination"
