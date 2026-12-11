#!/bin/bash
set -euo pipefail
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
export PATH="$DEVELOPER_DIR/usr/bin:$PATH"
export SDKROOT="${SDKROOT:-$DEVELOPER_DIR/SDKs/MacOSX.sdk}"
if [[ -d "$DEVELOPER_DIR/SDKs/MacOSX26.5.sdk" ]]; then export SDKROOT="$DEVELOPER_DIR/SDKs/MacOSX26.5.sdk"; fi
project=$(cd "$(dirname "$0")/.." && pwd -P)
output=${1:-"$project/.build"}
mkdir -p "$output"
output=$(cd "$output" && pwd -P)
stage=$(mktemp -d "$output/.build-public.XXXXXX")
trap 'rm -rf "$stage"' EXIT
arch=$(uname -m)
app="$stage/Dora Hub Public.app"
mac="$app/Contents/MacOS"
res="$app/Contents/Resources"
mkdir -p "$mac" "$res/Review" "$res/DoraMCP"
cp -R "$project/ThirdParty/zstd" "$stage/zstd"
make -s -C "$stage/zstd/lib" libzstd.a LIB_SRCDIR=./ LIB_BINDIR=./ ZSTD_LEGACY_SUPPORT=0 ZSTD_MULTITHREAD=0 CFLAGS="-O2 -target $arch-apple-macos14.0" > "$stage/zstd.log"
cp "$stage/zstd/LICENSE" "$res/Zstandard-LICENSE.txt"
cp "$project/Resources/Info.plist" "$app/Contents/Info.plist"
cp "$project"/Review/*.py "$project"/Review/*.json "$project/Review/SIGNAL.md" "$res/Review/"
cp "$project"/MCP/*.py "$project"/MCP/*.json "$res/DoraMCP/"
install -m 755 "$project/Scripts/Token Bridge Offline.command" "$res/Token Bridge Offline.command"
for mark in AppIcon.icns DoraMark.png SignalMark.png; do
    cp "$project/Resources/Brand/$mark" "$res/$mark"
done
flags=(-sdk "$SDKROOT" -O -swift-version 5 -target "$arch-apple-macos14.0" -file-prefix-map "$project"=.)
for helper in SignalWorkbench TeamConsent RuntimeBoot; do
    "$DEVELOPER_DIR/usr/bin/swiftc" "${flags[@]}" -parse-as-library "$project/Sources/PublicEdition.swift" "$project/Sources/$helper.swift" -o "$mac/$helper"
    codesign --force --sign - "$mac/$helper"
done
compile_target() {
    local manifest=$1 binary=$2
    shift 2
    local sources=()
    while IFS= read -r filename; do sources+=("$project/Sources/$filename"); done < "$project/Scripts/$manifest-sources.txt"
    "$DEVELOPER_DIR/usr/bin/swiftc" "${flags[@]}" -whole-module-optimization "${sources[@]}" "$@" -o "$mac/$binary"
}
compile_target bridge APIBridge -I "$stage/zstd" "$stage/zstd/lib/libzstd.a" -lz
codesign --force --sign - "$mac/APIBridge"
compile_target ui DoraHubPublic
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
# Replace only a build product with this edition's bundle identity.
target="$output/Dora Hub Public.app"
if [[ -e "$target" ]]; then
    [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$target/Contents/Info.plist")" == app.dorahub.public ]] || exit 1
    mv "$target" "$stage/previous.app"
fi
if ! mv "$app" "$target"; then
    [[ ! -d "$stage/previous.app" ]] || mv "$stage/previous.app" "$target"
    exit 1
fi
echo "$target"
