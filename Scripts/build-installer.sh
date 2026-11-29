#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:-$project/dist/Mac Resource Care.app}"
destination="${2:-$project/dist}"
plist="$app/Contents/Info.plist"
executable="$app/Contents/MacOS/MacResourceCare"
identifier="local.macresourcecare.app.installer"
stage="$(mktemp -d "${TMPDIR:-/tmp}/mac-resource-installer.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT

codesign --verify --deep --strict "$app"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist")" = "local.macresourcecare.app"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")"
minimum="$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$plist")"
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ && "$minimum" =~ ^[0-9]+(\.[0-9]+)*$ ]]
case "$(lipo -archs "$executable")" in
    arm64) label=arm64; architectures=arm64 ;;
    x86_64) label=x86_64; architectures=x86_64 ;;
    "arm64 x86_64"|"x86_64 arm64") label=universal; architectures=arm64,x86_64 ;;
    *) echo "対応していないCPUアーキテクチャです。" >&2; exit 1 ;;
esac

mkdir -p "$stage/root" "$destination"
ditto --norsrc --noqtn --noextattr "$app" "$stage/root/Mac Resource Care.app"
pkgbuild --analyze --root "$stage/root" "$stage/components.plist"
# Keep upgrades in ~/Applications even when the user has another copy elsewhere.
plutil -replace 0.BundleIsRelocatable -bool NO "$stage/components.plist"
pkgbuild --root "$stage/root" --component-plist "$stage/components.plist" \
    --install-location /Applications --ownership recommended \
    --identifier "$identifier" --version "$version" "$stage/component.pkg"

cat > "$stage/Distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Mac Resource Care</title>
    <product id="$identifier" version="$version"/>
    <options customize="never" require-scripts="false" hostArchitectures="$architectures"/>
    <domains enable_anywhere="false" enable_currentUserHome="true" enable_localSystem="false"/>
    <volume-check><allowed-os-versions><os-version min="$minimum"/></allowed-os-versions></volume-check>
    <choices-outline><line choice="app"/></choices-outline>
    <choice id="app" visible="false" title="Mac Resource Care"><pkg-ref id="$identifier"/></choice>
    <pkg-ref id="$identifier" version="$version">component.pkg</pkg-ref>
</installer-gui-script>
XML

productbuild --distribution "$stage/Distribution.xml" --package-path "$stage" "$stage/installer.pkg"
output="$destination/MacResourceCare-$label.pkg"
install -m 644 "$stage/installer.pkg" "$output"
echo "$output"
