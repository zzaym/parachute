#!/bin/bash
set -euo pipefail

fail() {
    printf 'Parachute packaging: %s\n' "$1" >&2
    exit 1
}

[[ "$(uname -s)" == "Darwin" ]] || fail "Build the macOS app on a Mac with the Swift 6 toolchain."
[[ $# -le 2 ]] || fail "Usage: $0 [version [build-number]]"

cd "$(dirname "$0")/.."
packaging="$PWD/packaging/macos"
version="${1:-$(plutil -extract CFBundleShortVersionString raw "$packaging/Info.plist")}"
build_number="${2:-$(plutil -extract CFBundleVersion raw "$packaging/Info.plist")}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Use a three-component version like 0.1.0."
[[ "$build_number" =~ ^[1-9][0-9]*$ ]] || fail "Use a positive integer build number."

identity="${PARACHUTE_SIGN_IDENTITY:-}"
notary_profile="${PARACHUTE_NOTARY_PROFILE:-}"
if [[ -n "$identity" || -n "$notary_profile" ]]; then
    [[ "$identity" == "Developer ID Application: "* && -n "$notary_profile" ]] ||
        fail "Set both PARACHUTE_SIGN_IDENTITY (Developer ID Application) and PARACHUTE_NOTARY_PROFILE."
else
    printf '%s\n' "Building a local preview with an ad hoc app signature."
fi

dist="$PWD/.build/dist"
mkdir -p "$dist"
latest_local="$dist/latest-local"
if [[ -z "$identity" && -e "$latest_local" && ! -L "$latest_local" ]]; then
    fail "$latest_local must be a symbolic link. Move the existing item before building a local preview."
fi
stage="$(mktemp -d "$dist/.packaging.XXXXXX")"
output=""
cleanup() {
    if [[ "$1" != "0" && -n "$output" ]]; then
        rm -rf -- "$output"
    fi
    rm -rf -- "$stage"
}
trap 'cleanup "$?"' EXIT

swift build -c release --product PIIShield
bin_dir="$(swift build -c release --show-bin-path)"
executable="$bin_dir/PIIShield"
arch="$(lipo -archs "$executable")"
[[ "$arch" == "arm64" || "$arch" == "x86_64" ]] || fail "Unexpected build architecture: $arch"

volume="$stage/volume"
app="$volume/Parachute.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$executable" "$app/Contents/MacOS/PIIShield"
install -m 644 "$packaging/Info.plist" "$app/Contents/Info.plist"
install -m 644 LICENSE THIRD_PARTY_NOTICES "$app/Contents/Resources/"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build_number" "$app/Contents/Info.plist"
if [[ -z "$identity" ]]; then
    # Each ad hoc preview can coexist with older builds without Launch Services reopening a different copy.
    bundle_id="$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")"
    preview_id="$(/usr/bin/uuidgen | tr '[:upper:]' '[:lower:]')"
    plutil -replace CFBundleIdentifier -string "$bundle_id.local-$preview_id" "$app/Contents/Info.plist"
    plutil -replace CFBundleDisplayName -string 'Parachute Local' "$app/Contents/Info.plist"
    plutil -replace ParachuteAllowExternalONNX -bool YES "$app/Contents/Info.plist"
fi
plutil -lint "$app/Contents/Info.plist"

swift "$packaging/make-icon.swift" "$stage/Parachute.iconset"
iconutil -c icns "$stage/Parachute.iconset" -o "$app/Contents/Resources/Parachute.icns"

artifact="Parachute-$version-$arch"
if [[ -n "$identity" ]]; then
    codesign --force --sign "$identity" --options runtime --timestamp "$app"
else
    artifact="$artifact-local"
    codesign --force --sign - "$app"
fi
codesign --verify --strict --verbose=2 "$app"

ln -s /Applications "$volume/Applications"
dmg="$stage/$artifact.dmg"
hdiutil create -volname Parachute -srcfolder "$volume" -fs HFS+ -format UDZO "$dmg"

if [[ -n "$identity" ]]; then
    bundle_id="$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")"
    codesign --sign "$identity" --timestamp --identifier "$bundle_id.dmg" "$dmg"
    submission="$stage/notarization.plist"
    if ! xcrun notarytool submit "$dmg" --keychain-profile "$notary_profile" --wait --output-format plist > "$submission"; then
        cat "$submission" >&2
        fail "Notarization failed. Use the submission ID to retrieve the log with notarytool."
    fi
    plutil -p "$submission"
    [[ "$(plutil -extract status raw "$submission")" == "Accepted" ]] ||
        fail "The notary service did not accept the disk image. Check the submission log."
    xcrun stapler staple "$dmg"
    xcrun stapler validate "$dmg"
    codesign --verify --verbose=2 "$dmg"
    /usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
fi
hdiutil verify "$dmg"

output="$(mktemp -d "$dist/$artifact.XXXXXX")"
mv "$app" "$dmg" "$output/"
packaged_output="$output"
output=""

if [[ -z "$identity" ]]; then
    ln -s "${packaged_output##*/}" "$stage/latest-local"
    mv -fh "$stage/latest-local" "$latest_local"
    printf '\nLatest local preview: %s/Parachute.app\n' "$latest_local"
fi

printf '\nApp: %s/Parachute.app\nDMG: %s/%s.dmg\n' "$packaged_output" "$packaged_output" "$artifact"
