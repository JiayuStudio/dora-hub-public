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
here=$(cd "$(dirname "$0")" && pwd -P)
mkdir -p "$(dirname "$image")"
[[ ! -L "$image" ]]
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/source"
ditto --norsrc --noextattr --noacl "$app" "$stage/source/Dora Hub Public.app"
ln -s /Applications "$stage/source/Applications"
hdiutil makehybrid -quiet -hfs -hfs-volume-name 'Dora Hub Public' -o "$stage/hybrid.dmg" "$stage/source"
python3 -B "$here/normalize-hfs.py" "$stage/hybrid.dmg" "$stage/normalized.dmg"
hdiutil convert "$stage/normalized.dmg" -format UDZO -o "$image" -quiet
hdiutil verify -quiet "$image"
