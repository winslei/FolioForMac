#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
root="$PWD"
output="$root/dist"
app="$output/Folio.app"
image="$output/Folio.dmg"
derived="$root/.build/xcode"
mkdir -p "$output"
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    elif selected="$(xcode-select -p 2>/dev/null)"; then
        export DEVELOPER_DIR="$selected"
    fi
fi
if ! xcodebuild -version >/dev/null 2>&1; then
    echo "Folio requires a full Xcode installation selected with xcode-select." >&2
    exit 1
fi

if [[ -n "${SIGN_IDENTITY:-}" && -z "${NOTARY_PROFILE:-}" ]]; then
    echo "Set NOTARY_PROFILE to a stored notarytool keychain profile." >&2
    exit 1
fi
if [[ -z "${SIGN_IDENTITY:-}" && -n "${NOTARY_PROFILE:-}" ]]; then
    echo "Set SIGN_IDENTITY to a Developer ID Application identity." >&2
    exit 1
fi

xcodebuild \
    -project "$root/Folio.xcodeproj" \
    -scheme Folio \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$derived" \
    CODE_SIGNING_ALLOWED=NO \
    ARCHS='arm64 x86_64' \
    ONLY_ACTIVE_ARCH=NO \
    build

built="$derived/Build/Products/Release/Folio.app"
[[ -d "$built" ]] || { echo "Missing Xcode product: $built" >&2; exit 1; }

rm -rf "$app"
ditto "$built" "$app"

staging="$(mktemp -d "${TMPDIR:-/tmp}/folio-package.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$app"
else
    codesign --force --sign - "$app"
fi
codesign --verify --strict "$app"
ditto "$app" "$staging/Folio.app"
ln -s /Applications "$staging/Applications"
hdiutil create -ov -format UDZO -volname Folio -srcfolder "$staging" "$image"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$image"
    xcrun notarytool submit "$image" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$image"
    xcrun stapler validate "$image"
fi
