#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

dry=0
if [[ $# == 1 && $1 == --dry-run ]]; then
    dry=1
elif [[ $# != 0 ]]; then
    echo 'Usage: Scripts/release.sh [--dry-run]' >&2
    exit 1
fi

identity=-
profile=${LOCALFLOW_NOTARY_PROFILE:-localflow}
if [[ "$dry" == 0 ]]; then
    identity=${LOCALFLOW_SIGNING_ID:-}
    certificate=$(security find-identity -v -p codesigning | awk -v id="$identity" '
        /"Developer ID Application: / {
            name = $0
            sub(/^[^"]*"/, "", name)
            sub(/".*$/, "", name)
            if (name == id || $2 == toupper(id)) print name
        }')
    if [[ -z "$certificate" || "$certificate" == *$'\n'* ]]; then
        echo 'Choose a Developer ID Application identity from: security find-identity -v -p codesigning' >&2
        echo "export LOCALFLOW_SIGNING_ID='Developer ID Application: NAME (TEAMID)'" >&2
        exit 1
    fi
    team=${certificate##* (}
    team=${team%)}
    if ! xcrun notarytool history --keychain-profile "$profile" >/dev/null; then
        printf 'Set up the notarization profile with: xcrun notarytool store-credentials %q --team-id %q\n' "$profile" "$team" >&2
        exit 1
    fi
fi
command -v uvx >/dev/null || { echo 'Install uv to build the disk image.' >&2; exit 1; }

mkdir -p build
work=$(mktemp -d "$PWD/build/release.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
app="$work/LocalFlow.app"
dmg="$work/LocalFlow.dmg"
unset LOCALFLOW_MODELS LOCALFLOW_HF_REVISION LOCALFLOW_HF_REPO
Scripts/build-app.sh "$app" "$identity"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")

if [[ "$dry" == 0 ]]; then
    ditto -c -k --keepParent "$app" "$work/LocalFlow.zip"
    xcrun notarytool submit "$work/LocalFlow.zip" --keychain-profile "$profile" --wait
    xcrun stapler staple "$app"
    rm "$work/LocalFlow.zip"
fi

uvx dmgbuild@2.0.0 -s Scripts/disk-image.py -D "app=$app" LocalFlow "$dmg"

if [[ "$dry" == 1 ]]; then
    codesign --force --sign - "$dmg"
else
    codesign --force --sign "$identity" --timestamp "$dmg"
    xcrun notarytool submit "$dmg" --keychain-profile "$profile" --wait
    xcrun stapler staple "$dmg"
fi
codesign --verify --deep --strict "$app"
codesign --verify --strict "$dmg"

assess() {
    local assessment
    if assessment=$(spctl --assess --verbose=4 "$@" 2>&1) &&
       printf '%s\n' "$assessment" | grep -Fxq 'source=Notarized Developer ID'; then
        printf '%s\n' "$assessment"
    else
        printf '%s\n' "$assessment" >&2
        return 1
    fi
}
if [[ "$dry" == 0 ]]; then
    xcrun stapler validate "$app"
    xcrun stapler validate "$dmg"
    assess --type execute "$app"
    assess --type open --context context:primary-signature "$dmg"
fi

output=build/LocalFlow.dmg
mv -f "$dmg" "$output"
printf '%s (%s bytes)\n' "$output" "$(stat -f %z "$output")"
shasum -a 256 "$output"
if [[ "$dry" == 1 ]]; then
    echo 'Run Scripts/release.sh to replace the dry-run disk image before publishing.'
fi
printf 'gh release create %q %q --repo alphaXiv/localflow --verify-tag --generate-notes\n' "v$version" "$output"
