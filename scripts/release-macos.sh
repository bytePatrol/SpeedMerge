#!/bin/bash
# Run on the approved release host after the owner authorizes signing and notarization.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() {
  echo "Release blocked: $*" >&2
  exit 1
}

[[ $# == 0 ]] || fail "Usage: $0"
: "${CODESIGN_IDENTITY:?Set the approved Developer ID Application identity}"
: "${APPLE_TEAM_ID:?Set the approved Apple Developer Team ID}"
: "${NOTARY_KEYCHAIN_PROFILE:?Set the approved notary Keychain profile}"
[[ "$CODESIGN_IDENTITY" == "Developer ID Application: "* && "$CODESIGN_IDENTITY" == *" ($APPLE_TEAM_ID)" ]] ||
  fail "The signing identity must be a Developer ID Application identity for $APPLE_TEAM_ID"

plist_value() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$2"
}

require_clean_revision() {
  [[ "$(git rev-parse HEAD)" == "$revision" && -z "$(git status --porcelain)" ]] ||
    fail "The release needs a clean checkout of $revision"
}

plist=Resources/Info.plist
version=$(plist_value CFBundleShortVersionString "$plist")
build=$(plist_value CFBundleVersion "$plist")
minimum_os=$(plist_value LSMinimumSystemVersion "$plist")
identifier=$(plist_value CFBundleIdentifier "$plist")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Invalid release version: $version"
revision=$(git rev-parse HEAD)
require_clean_revision

# Coordinate releases across this user's worktrees on the signing host.
lock="$(getconf DARWIN_USER_TEMP_DIR)/com.bytepatrol.SpeedMerge-$version.release-lock"
mkdir "$lock" || fail "Another release may be running. Check the lock at $lock."
work=
mount=

detach_image() {
  local delay
  for delay in 1 2 4; do
    if hdiutil detach "$mount"; then
      return 0
    fi
    sleep "$delay"
  done
  hdiutil detach "$mount"
}

cleanup() {
  if [[ -n "$mount" ]]; then
    detach_image || return 1
  fi
  if [[ -n "$work" ]]; then
    rm -rf "$work"
  fi
  rmdir "$lock"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "Source: $revision (clean); $identifier $version ($build); macOS $minimum_os minimum"
hostname -s
sw_vers
uname -m
xcode-select -p
xcodebuild -version
swift --version
df -h .
security find-identity -v -p codesigning |
  awk -v identity="$CODESIGN_IDENTITY" 'index($0, "\"" identity "\"") { print; count++ } END { exit(count != 1) }' ||
  fail "Expected exactly one valid identity named $CODESIGN_IDENTITY"
xcrun notarytool history --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --output-format json |
  python3 -c 'import json, sys; print("Notary history accessible:", len(json.load(sys.stdin)["history"]), "submissions")'

mkdir -p dist
git check-ignore -q dist/ || fail "The release output directory must be ignored by Git"
output=$(mktemp -d "$PWD/dist/release-$version.XXXXXX")
work=$(mktemp -d)
echo "Release output: $output"

verify_signature() {
  local target=$1 details
  codesign --verify --deep --strict --verbose=2 "$target"
  details=$(codesign --display --verbose=4 "$target" 2>&1)
  printf '%s\n' "$details"
  grep -Fxq "Authority=$CODESIGN_IDENTITY" <<< "$details" || fail "Unexpected signing identity on $target"
  grep -Fxq "TeamIdentifier=$APPLE_TEAM_ID" <<< "$details" || fail "Unexpected team on $target"
  grep -q '^Timestamp=.' <<< "$details" || fail "Missing secure timestamp on $target"
  if [[ "$target" == *.app ]]; then
    grep -Eq '^CodeDirectory .*flags=.*\(runtime\)' <<< "$details" || fail "Hardened Runtime missing on $target"
    details=$(codesign --display --entitlements - "$target")
    [[ -z "$details" ]] || fail "Unexpected entitlements on $target"
    echo "Entitlements: none"
  fi
}

assess() {
  local result
  result=$(spctl --assess --verbose=4 "$@" 2>&1) || { printf '%s\n' "$result" >&2; fail "Gatekeeper rejected $*"; }
  printf '%s\n' "$result"
  grep -Fxq 'source=Notarized Developer ID' <<< "$result" || fail "Unexpected Gatekeeper source for $*"
}

notarize() {
  local target=$1 staple_target=$2 label=$3 id status
  local submission="$output/$label-submission.json" result="$output/$label-result.json" log="$output/$label-log.json"
  xcrun notarytool submit "$target" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --output-format json > "$submission" ||
    fail "$label submission failed. Check $submission and notary history before uploading again."
  id=$(python3 -c 'import json, sys, uuid; print(uuid.UUID(json.load(open(sys.argv[1]))["id"]))' "$submission")
  echo "$label notarization submission: $id"
  if ! xcrun notarytool wait "$id" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --timeout 15m --output-format json > "$result"; then
    xcrun notarytool info "$id" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --output-format json > "$output/$label-info.json" ||
      fail "Could not check $label submission $id. Query that ID before uploading again."
    result="$output/$label-info.json"
  fi
  status=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["status"])' "$result")
  echo "$label notarization status: $status"
  case "$status" in
    Accepted|Invalid|Rejected)
      xcrun notarytool log "$id" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" "$log"
      ;;
    *) fail "$label submission $id is $status. Query that ID before uploading again." ;;
  esac
  [[ "$status" == Accepted ]] || fail "$label submission $id was $status. See $log."
  python3 - "$log" "$id" <<'PY'
import json
import sys

with open(sys.argv[1]) as stream:
    log = json.load(stream)
if log["jobId"] != sys.argv[2] or log["status"] != "Accepted":
    sys.exit(f"Unexpected notarization log: {sys.argv[1]}")
if log["issues"]:
    sys.exit(f"Notarization issues require review: {sys.argv[1]}")
print("Notarization log reviewed: no issues")
PY
  xcrun stapler staple "$staple_target"
  xcrun stapler validate "$staple_target"
}

verify_app() {
  local app=$1
  [[ "$(plist_value CFBundleShortVersionString "$app/Contents/Info.plist")" == "$version" &&
     "$(plist_value CFBundleVersion "$app/Contents/Info.plist")" == "$build" &&
     "$(plist_value CFBundleIdentifier "$app/Contents/Info.plist")" == "$identifier" ]] ||
    fail "Unexpected version or identifier in $app"
  verify_signature "$app"
  xcrun stapler validate "$app"
  assess --type execute "$app"
}

smoke_test() {
  local app=$1 fixture
  fixture=$(mktemp -d "$work/smoke.XXXXXX")
  mkdir -p "$fixture/source/nested" "$fixture/destination"
  printf 'SpeedMerge release smoke test\n' > "$fixture/expected.txt"
  cp "$fixture/expected.txt" "$fixture/source/nested/file.txt"
  "$app/Contents/MacOS/SpeedMerge" --cli "$fixture/source" "$fixture/destination" --parallel 1
  cmp "$fixture/expected.txt" "$fixture/destination/nested/file.txt"
  cmp "$fixture/expected.txt" "$fixture/source/nested/file.txt"
  echo "CLI merge passed for $app"
}

swift test
./build.sh --stage "$work"
require_clean_revision
app="$work/SpeedMerge.app"
binary="$app/Contents/MacOS/SpeedMerge"
[[ "$(plist_value LSMinimumSystemVersion "$app/Contents/Info.plist")" == "$minimum_os" ]] || fail "Bundle minimum OS mismatch"
file "$binary"
architectures=$(lipo -archs "$binary")
echo "Architectures: $architectures"
[[ "$architectures" == "arm64 x86_64" || "$architectures" == "x86_64 arm64" ]] || fail "Expected arm64 and x86_64"
for arch in arm64 x86_64; do
  build_version=$(xcrun vtool -arch "$arch" -show-build "$binary")
  printf '%s\n' "$build_version"
  awk -v minimum="$minimum_os" '$1 == "platform" && $2 == "MACOS" { macos = 1 }
    $1 == "minos" && $2 == minimum { supported = 1 } END { exit !(macos && supported) }' <<< "$build_version" ||
    fail "Unexpected deployment target for $arch"
done
dependencies=$(otool -arch all -L "$binary")
printf '%s\n' "$dependencies"
awk '/^[[:space:]]/ && $1 !~ /^\/(usr\/lib|System\/Library)\// { exit 1 }' <<< "$dependencies" ||
  fail "Unexpected non-system dependency"
nested=$(find "$app/Contents" \( -type l -o -type f -perm +111 \) ! -path "$binary" -print)
other_files=$(find "$app/Contents" -type f ! -path "$binary" -exec file {} +)
[[ -z "$nested" && "$other_files" != *Mach-O* ]] || fail "Unexpected embedded code or symlink"
echo "Bundle contains only the main executable"

echo "Signing the app. If Keychain asks for access, stop and have the owner approve locally."
codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$app"
verify_signature "$app"
ditto -c -k --keepParent "$app" "$work/SpeedMerge-$version-app-submission.zip"
notarize "$work/SpeedMerge-$version-app-submission.zip" "$app" app
verify_app "$app"
if command -v syspolicy_check >/dev/null 2>&1; then
  syspolicy_check distribution "$app"
fi

stage="$work/image"
dmg="$output/SpeedMerge-$version.dmg"
zip="$output/SpeedMerge-$version.zip"
mkdir "$stage"
ditto "$app" "$stage/SpeedMerge.app"
ln -s /Applications "$stage/Applications"
hdiutil create -quiet -volname "SpeedMerge $version" -srcfolder "$stage" -fs HFS+ -format UDZO "$dmg"
echo "Signing the DMG."
codesign --timestamp --sign "$CODESIGN_IDENTITY" "$dmg"
verify_signature "$dmg"
notarize "$dmg" "$dmg" dmg
verify_signature "$dmg"
hdiutil verify "$dmg"
assess --type open --context context:primary-signature "$dmg"
ditto -c -k --keepParent "$app" "$zip"

mkdir "$work/mount" "$work/download"
quarantine="0081;$(printf '%x' "$(date +%s)");Safari;"
ditto "$dmg" "$work/download/$(basename "$dmg")"
downloaded_dmg="$work/download/$(basename "$dmg")"
xattr -w com.apple.quarantine "$quarantine" "$downloaded_dmg"
assess --type open --context context:primary-signature "$downloaded_dmg"
hdiutil attach -readonly -nobrowse -mountpoint "$work/mount" "$downloaded_dmg"
mount="$work/mount"
[[ "$(readlink "$mount/Applications")" == /Applications ]] || fail "Missing Applications link in image"
verify_app "$mount/SpeedMerge.app"
smoke_test "$mount/SpeedMerge.app"
if ! detach_image; then
  trap - EXIT
  fail "Could not eject $mount after retries. Leaving the staging directory and lock for manual cleanup."
fi
mount=

ditto -x -k "$zip" "$work/download"
extracted_app="$work/download/SpeedMerge.app"
xattr -w com.apple.quarantine "$quarantine" "$extracted_app"
verify_app "$extracted_app"
smoke_test "$extracted_app"
require_clean_revision
(cd "$output" && shasum -a 256 "$(basename "$dmg")" "$(basename "$zip")" | tee SHA256SUMS.txt)
echo "Local release gates passed. Artifacts and notary evidence: $output"
