#!/bin/bash
# Builds dist/GameHush.app and dist/GameHush-<version>.zip with a .sha256 file next to it.
#
#   scripts/build-app.sh [version]
#
# The version is MAJOR.MINOR or MAJOR.MINOR.PATCH, with or without a leading "v". Without one,
# the version in Support/Info.plist is used. The app is signed ad hoc: there is no Developer ID,
# so Gatekeeper will still warn on other Macs. Needs only the Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")/.."

info_plist=Support/Info.plist
app_name=GameHush
guard_name=gamehush-guard

version=${1:-$(plutil -extract CFBundleShortVersionString raw -o - "$info_plist")}
version=${version#v}
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "error: version must look like 1.2 or 1.2.3, not '$version'" >&2
    exit 64
fi
bundle_id=$(plutil -extract CFBundleIdentifier raw -o - "$info_plist")

dist=dist
app="$dist/$app_name.app"
zip_name="$app_name-$version.zip"

echo "==> Building $app_name $version for arm64"
build=(swift build --configuration release --arch arm64)
"${build[@]}"
bin=$("${build[@]}" --show-bin-path)

# SwiftPM resource bundles would have to be copied into the app; there are none yet.
if compgen -G "$bin/*.bundle" >/dev/null; then
    echo "error: $bin contains resource bundles, which this script does not package" >&2
    exit 1
fi

echo "==> Assembling $app"
rm -rf "$app" "$dist/$zip_name" "$dist/$zip_name.sha256"
mkdir -p "$app/Contents/MacOS"
cp "$info_plist" "$app/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$app/Contents/Info.plist"
plutil -lint -s "$app/Contents/Info.plist"
cp "$bin/$app_name" "$bin/$guard_name" "$app/Contents/MacOS/"
for binary in "$app/Contents/MacOS/"*; do
    archs=$(lipo -archs "$binary")
    if [[ "$archs" != arm64 ]]; then
        echo "error: $binary is built for '$archs', not arm64" >&2
        exit 1
    fi
done

echo "==> Signing ad hoc"
# codesign refuses files with Finder info or resource forks.
xattr -cr "$app"
# Inside out: the helper first, then the bundle, which seals the main executable and the helper.
codesign --force --sign - --timestamp=none --identifier "$bundle_id.guard" "$app/Contents/MacOS/$guard_name"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict --deep --verbose=2 "$app"

echo "==> Packing $dist/$zip_name"
# Without extended attributes: macOS tags new files with com.apple.provenance, which would land
# in the zip as ._ files, and any unzip other than ditto would add them to the signed bundle.
ditto -c -k --norsrc --keepParent "$app" "$dist/$zip_name"
(cd "$dist" && shasum -a 256 "$zip_name" >"$zip_name.sha256")

echo "==> Checking the archive"
tmp_root=${TMPDIR:-/tmp}
unpacked=$(mktemp -d "${tmp_root%/}/gamehush-check.XXXXXX")
trap 'rm -rf "$unpacked"' EXIT
(cd "$dist" && shasum -a 256 --check --status "$zip_name.sha256")
ditto -x -k "$dist/$zip_name" "$unpacked"
codesign --verify --strict --deep --verbose=2 "$unpacked/$app_name.app"
packed_version=$(plutil -extract CFBundleShortVersionString raw -o - "$unpacked/$app_name.app/Contents/Info.plist")
if [[ "$packed_version" != "$version" ]]; then
    echo "error: the archive holds version '$packed_version', not '$version'" >&2
    exit 1
fi

echo "==> Done"
cat "$dist/$zip_name.sha256"
