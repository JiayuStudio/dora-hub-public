#!/bin/bash
# Package an already-built native application as an installable disk image.
set -euo pipefail
if [[ $# != 2 ]]; then
    echo 'Usage: package-dmg.sh APP OUTPUT.dmg' >&2
    exit 64
fi
app=$1
image=$2
[[ "$image" == *.dmg && ! -e "$image" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")" == app.dorahub.public ]]
codesign --verify --deep --strict "$app"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
ditto --norsrc --noextattr --noacl "$app" "$stage/Dora Hub Public.app"
ln -s /Applications "$stage/Applications"
mkdir -p "$(dirname "$image")"
hdiutil create -quiet -volname "Dora Hub Public" -srcfolder "$stage" -fs HFS+ -format UDZO "$image"
hdiutil verify -quiet "$image"
