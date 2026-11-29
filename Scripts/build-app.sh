#!/bin/bash
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
destination="${1:-$project/dist}"
scratch="${2:-$project/.build}"
stage="$(mktemp -d "${TMPDIR:-/tmp}/mac-resource-care.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT

swift build --package-path "$project" --scratch-path "$scratch" -c release
bin="$(swift build --package-path "$project" --scratch-path "$scratch" -c release --show-bin-path)"
bundle="$stage/Mac Resource Care.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Helpers" "$bundle/Contents/Resources" "$stage/CareIcon.iconset" "$destination"
# Swift's debug symbols can include the builder's home and object-file paths.
for part in MacOS/MacResourceCare Helpers/care-run Helpers/care-codex-hook; do
    executable="$bundle/Contents/$part"
    install -m 755 "$bin/$(basename "$part")" "$executable"
    if codesign --display "$executable" >/dev/null 2>&1; then
        codesign --remove-signature "$executable"
    fi
    strip -S -x "$executable"
    codesign --force --sign - "$executable"
done
install -m 644 "$project/Packaging/Info.plist" "$bundle/Contents/Info.plist"
swift "$project/Scripts/icon.swift" "$stage/CareIcon.iconset"
iconutil -c icns "$stage/CareIcon.iconset" -o "$bundle/Contents/Resources/CareIcon.icns"
codesign --force --sign - "$bundle"
ditto "$bundle" "$destination/Mac Resource Care.app"
codesign --verify --deep --strict "$destination/Mac Resource Care.app"
echo "$destination/Mac Resource Care.app"
