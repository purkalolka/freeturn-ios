#!/usr/bin/env bash
# Build exactly HEAD and the checksum-locked core; never publish from CI.
set -euo pipefail
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }
[[ $# == 1 && $1 =~ ^[1-9][0-9]{0,8}$ ]] || fail 'Usage: bash scripts/build-unsigned-ipa.sh BUILD_NUMBER'
[[ $(uname -s) == Darwin ]] || fail 'Full Xcode on macOS is required (Linux cannot generate this IPA).'
build_number=$1
for name in git curl awk tar zip unzip shasum ditto xcrun xcodebuild xcodegen; do
    command -v "$name" >/dev/null || fail "$name is required"
done
xcodebuild -version
xcrun --sdk iphoneos --show-sdk-path >/dev/null || fail 'Install the iOS SDK in Xcode first.'
repo=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
app_sha=$(git -C "$repo" rev-parse --verify HEAD)
work=$(mktemp -d "$repo/build-unsigned.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/app" "$work/Payload"
git -C "$repo" archive "$app_sha" | tar -xf - -C "$work/app"
pin=$work/app/core-release.lock
core_sha=$(awk '$1 == "commit" {print $2}' "$pin")
core_tag=$(awk '$1 == "tag" {print $2}' "$pin")
core_zip_sha=$(awk '$1 == "sha256" {print $2}' "$pin")
[[ $core_sha =~ ^[a-f0-9]{40}$ && $core_tag =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ && $core_zip_sha =~ ^[a-f0-9]{64}$ ]] || fail 'Invalid core-release.lock.'
core_repo=https://github.com/purkalolka/free-turn-proxy
framework=$work/app/Lib/Mobile.xcframework
archive=$work/Mobile.xcframework.zip
mkdir -p "$work/app/Lib"
curl --fail --silent --show-error --location --retry 2 --connect-timeout 20 --max-time 300 \
    "$core_repo/releases/download/$core_tag/Mobile.xcframework.zip" --output "$archive"
printf '%s  %s\n' "$core_zip_sha" "$archive" | shasum -a 256 -c -
unzip -q "$archive" 'Mobile.xcframework/*' -d "$work/app/Lib"
[[ -f $framework/Info.plist ]] || fail 'Mobile.xcframework Info.plist is missing.'
device_binary=$framework/ios-arm64/Mobile.framework/Mobile
[[ -f $device_binary ]] || fail 'Mobile.xcframework has no ios-arm64 device binary.'
xcrun lipo -verify_arch arm64 "$device_binary"
cd "$work/app"
bash Tests/run-recovery-tests.sh
bash Tests/run-vk-session-tests.sh
bash Tests/run-configuration-import-tests.sh
xcodegen generate
xcodebuild -project FreeTurn.xcodeproj -scheme FreeTurn -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$work/FreeTurn.xcarchive" \
    -derivedDataPath "$work/DerivedData" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM= CURRENT_PROJECT_VERSION="$build_number" clean archive
check_bundle() {
    local bundle=$1 bundle_id=$2 executable actual
    [[ -f $bundle/Info.plist ]] || fail "Missing bundle: $bundle"
    actual=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Info.plist")
    [[ $actual == "$bundle_id" ]] || fail "Unexpected bundle identifier: $actual"
    actual=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$bundle/Info.plist")
    [[ $actual == "$build_number" ]] || fail "Incorrect build number in $bundle"
    executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$bundle/Info.plist")
    xcrun lipo -verify_arch arm64 "$bundle/$executable"
    platform=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleSupportedPlatforms:0' "$bundle/Info.plist")
    [[ $platform == iPhoneOS ]] || fail "Unexpected archive platform: $platform"
}
app=$work/FreeTurn.xcarchive/Products/Applications/FreeTurn.app
[[ -n $(/usr/libexec/PlistBuddy -c 'Print :NSCameraUsageDescription' "$app/Info.plist") ]] || fail 'Missing camera privacy description.'
check_bundle "$app" com.purkalolka.freeturn
check_bundle "$app/PlugIns/FreeTurnTunnel.appex" com.purkalolka.freeturn.tunnel
check_bundle "$app/PlugIns/FreeTurnControl.appex" com.purkalolka.freeturn.control
ditto "$app" "$work/Payload/FreeTurn.app"
(cd "$work" && zip -qry FreeTurn-unsigned.ipa Payload)
unzip -tq "$work/FreeTurn-unsigned.ipa"
(cd "$work" && shasum -a 256 FreeTurn-unsigned.ipa > FreeTurn-unsigned.ipa.sha256)
{
    printf 'app_commit=%s\ncore_commit=%s\ncore_tag=%s\ncore_asset_sha256=%s\napp_build_number=%s\n' \
        "$app_sha" "$core_sha" "$core_tag" "$core_zip_sha" "$build_number"
    xcodebuild -version
} > "$work/FreeTurn-unsigned.build-info.txt"
mkdir -p "$repo/build/ipa"
cp "$work/FreeTurn-unsigned.ipa" "$work/FreeTurn-unsigned.ipa.sha256" \
    "$work/FreeTurn-unsigned.build-info.txt" "$repo/build/ipa/"
printf 'Verified unsigned archive: %s/build/ipa/FreeTurn-unsigned.ipa\n' "$repo"
