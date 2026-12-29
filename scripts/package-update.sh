#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
derived="${DERIVED_DATA:-$PWD/build/Release}"
xcodebuild -quiet -scheme AIQuotaIsland -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$derived" ONLY_ACTIVE_ARCH=NO build
app="$derived/Build/Products/Release/AIQuotaIsland.app"
tools="$derived/SourcePackages/artifacts/sparkle/Sparkle/bin"
info="$app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw "$info")
account=$(plutil -extract CFBundleIdentifier raw "$info")
key=$(plutil -extract SUPublicEDKey raw "$info")
codesign --verify --strict --deep "$app"
archs=$(lipo -archs "$app/Contents/MacOS/AIQuotaIsland")
for arch in arm64 x86_64; do
    [[ " $archs " == *" $arch "* ]] || { echo "Missing $arch" >&2; exit 1; }
done
if [[ "$("$tools/generate_keys" --account "$account" -p)" != "$key" ]]; then
    echo "更新签名密钥与项目公钥不匹配。" >&2
    exit 1
fi
prefix="https://github.com/lbyxunxunnini/quota-island/releases/download/$version/"
mkdir -p build
out=$(mktemp -d "$PWD/build/release-$version.XXXXXX")
base="QuotaIsland-$version-macOS-universal"
ditto -c -k --keepParent "$app" "$out/$base.zip"
for lang in en zh; do
    feed=appcast.xml
    if [[ "$lang" == zh ]]; then feed=appcast-zh.xml; fi
    cp "release-notes/$version.$lang.html" "$out/$base.html"
    "$tools/generate_appcast" --account "$account" --embed-release-notes --maximum-deltas 0 \
        --download-url-prefix "$prefix" -o "$out/$feed" "$out"
    swift scripts/verify-update.swift "$key" "$out/$feed" "$out/$base.zip" "$prefix$base.zip" "$account"
    grep -Fq "$(head -n 2 "release-notes/$version.$lang.html" | tail -1)" "$out/$feed"
done
rm "$out/$base.html"
(cd "$out" && shasum -a 256 "$base.zip" appcast.xml appcast-zh.xml > SHA256SUMS.txt)
echo "$out"
