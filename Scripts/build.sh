#!/bin/bash
set -euo pipefail

if [[ $# -gt 1 || ${1:-LocalFlow.app} == -* ]]; then
    echo 'Usage: Scripts/build.sh [PATH/LocalFlow.app]' >&2
    exit 1
fi
destination=${1:-/Applications/LocalFlow.app}
[[ "$destination" == /* ]] || destination="$PWD/$destination"
if [[ ${destination##*/} != LocalFlow.app ]]; then
    echo 'Choose a destination named LocalFlow.app.' >&2
    exit 1
fi
cd "$(dirname "$0")/.."
mkdir -p build
legacy="$PWD/build/LocalFlow.app"
parent=$(cd -P "${destination%/*}/" && pwd)
destination="${parent%/}/LocalFlow.app"
id=$(plutil -extract CFBundleIdentifier raw Info.plist)
work=$(mktemp -d "$PWD/build/pack.XXXXXXXX")
stage=
committed=0

cleanup() {
    local status=$?
    trap '' INT TERM HUP
    if [[ -n "$stage" && -d "$stage" ]]; then
        if [[ "$committed" == 0 ]]; then
            if [[ -d "$work/legacy.app" ]]; then
                if ! mv "$work/legacy.app" "$legacy"; then
                    echo "Could not restore the previous build from $work/legacy.app." >&2
                    exit 1
                fi
            fi
            if [[ -d "$stage/previous.app" ]] || [[ -f "$stage/installing" && ! -e "$stage/new.app" ]]; then
                if [[ -e "$destination" ]] && ! mv "$destination" "$stage/new.app"; then
                    echo "Could not roll back the install. The staging folder is $stage." >&2
                    exit 1
                fi
                if [[ -d "$stage/previous.app" ]] && ! mv "$stage/previous.app" "$destination"; then
                    echo "Could not restore the previous app from $stage/previous.app." >&2
                    exit 1
                fi
            fi
        fi
        rm -rf -- "$stage"
    fi
    rm -rf -- "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

previous=
if [[ -e "$destination" || -L "$destination" ]]; then
    if [[ -L "$destination" ]] || [[ $(plutil -extract CFBundleIdentifier raw "$destination/Contents/Info.plist" 2>/dev/null) != "$id" ]]; then
        echo "The destination already contains something other than LocalFlow." >&2
        exit 1
    fi
    previous=$(stat -f '%d:%i' "$destination")
fi

identity=${LOCALFLOW_SIGNING_ID:--}
if [[ -z ${LOCALFLOW_SIGNING_ID:-} && -n "$previous" ]] &&
   codesign --display --extract-certificates "$work/cert" "$destination" >/dev/null 2>&1 &&
   [[ -f "$work/cert0" ]]; then
    fingerprint=$(shasum "$work/cert0" | cut -d ' ' -f 1 | tr '[:lower:]' '[:upper:]')
    match=$(security find-identity -v -p codesigning | awk -v hash="$fingerprint" '$2 == hash {print $2; exit}')
    identity=${match:--}
fi

"$PWD/Scripts/build-app.sh" "$work/LocalFlow.app" "$identity"
swiftc Scripts/QuitApp.swift -o "$work/quit-app"

if ! mkdir "${parent%/}/.LocalFlow-install"; then
    echo "Could not stage LocalFlow in $parent." >&2
    exit 1
fi
stage="${parent%/}/.LocalFlow-install"
if [[ $(stat -f '%d:%i' "$destination" 2>/dev/null || true) != "$previous" || -L "$destination" ]]; then
    echo 'The LocalFlow destination changed during the build. Build again.' >&2
    exit 1
fi
ditto "$work/LocalFlow.app" "$stage/new.app"
codesign --verify --deep --strict "$stage/new.app"

reopen=0
if "$work/quit-app" "$id"; then
    reopen=1
else
    status=$?
    if [[ "$status" != 2 ]]; then
        echo 'LocalFlow is still open, so the app was not replaced.' >&2
        exit 1
    fi
fi

if [[ -n "$previous" ]]; then
    mv "$destination" "$stage/previous.app"
fi
touch "$stage/installing"
mv "$stage/new.app" "$destination"
if [[ "$legacy" != "$destination" && ! -L "$legacy" ]] &&
   [[ $(plutil -extract CFBundleIdentifier raw "$legacy/Contents/Info.plist" 2>/dev/null) == "$id" ]]; then
    mv "$legacy" "$work/legacy.app"
fi
if [[ "$reopen" == 1 ]]; then open "$destination"; fi
committed=1
echo "$destination"
