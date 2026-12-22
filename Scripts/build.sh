#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

mkdir -p build
work=$(mktemp -d build/pack.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
app="$work/LocalFlow.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/Helpers" "$contents/MacOS" "$resources" "$work/LocalFlow.iconset"
cp -X Info.plist "$contents"
cp -X Engine/recognize.py Engine/spellings.json Engine/models.sha256 "$resources"
cp -RX Notices "$resources"

if [[ -n ${LOCALFLOW_MODELS:-} ]]; then
    if [[ -f "$LOCALFLOW_MODELS/models.sha256" ]]; then
        cp -X "$LOCALFLOW_MODELS/models.sha256" "$resources"
        plutil -remove LocalFlowModelRevision "$contents/Info.plist"
    fi

    models="$HOME/Library/Application Support/LocalFlow/Models/$(shasum -a 256 < "$resources/models.sha256" | cut -c 1-64)"
    if [[ ! -d "$models" ]]; then
        mkdir -p "${models%/*}"
        copy=$(mktemp -d "$models.XXXXXXXX")
        trap 'rm -rf -- "$work" "$copy"' EXIT
        cp -cRL "$LOCALFLOW_MODELS"/{qwen,whisper} "$copy"
        (cd "$copy" && shasum -a 256 -c) < "$resources/models.sha256"
        # If another build gets here first, mv would put one folder inside the other. This fails instead.
        perl -e 'exit !rename shift, shift' "$copy" "$models" || [[ -d "$models" ]]
    fi
    (cd "$models" && shasum -a 256 --status -c) < "$resources/models.sha256" ||
        { echo "The models in $models are damaged. Delete that folder and build again." >&2; exit 1; }
elif [[ -n ${LOCALFLOW_HF_REVISION:-} ]]; then
    [[ ${LOCALFLOW_HF_REPO:-} =~ ^[a-zA-Z0-9_-]+/[a-zA-Z0-9._-]+$ && ${LOCALFLOW_HF_REVISION:-} =~ ^[0-9a-f]{40}$ ]] ||
        { echo 'Set LOCALFLOW_HF_REPO and a full 40-character LOCALFLOW_HF_REVISION.' >&2; exit 1; }
    plutil -replace LocalFlowModelRepo -string "$LOCALFLOW_HF_REPO" "$contents/Info.plist"
    plutil -replace LocalFlowModelRevision -string "$LOCALFLOW_HF_REVISION" "$contents/Info.plist"
fi

swift build -c release -j 4
bin="$(swift build -c release --show-bin-path)"
cp -X "$bin/LocalFlow" "$contents/MacOS"
cp -X "$bin/LocalFlowSettings" "$contents/Helpers"
swiftc -parse-as-library Scripts/Icon.swift Sources/LocalFlow/FlowMark.swift -o "$work/icon"
"$work/icon" "$work/LocalFlow.iconset"
iconutil -c icns "$work/LocalFlow.iconset" -o "$resources/LocalFlow.icns"

python="$resources/Python"
Scripts/package-runtime.sh "$python"
identity=${LOCALFLOW_SIGNING_ID:--}
sign=(--force --sign "$identity")
if [[ "$identity" != "-" ]]; then sign+=(--options runtime --timestamp); fi

find "$python" -type f \( -name '*.so' -o -name '*.dylib' -o -name python3 \) \
    -exec codesign "${sign[@]}" {} +
codesign "${sign[@]}" "$contents/Helpers/LocalFlowSettings"
codesign "${sign[@]}" --entitlements Scripts/LocalFlow.entitlements "$app"
codesign --verify --deep --strict "$app"

if [[ -e build/LocalFlow.app ]]; then
    mv build/LocalFlow.app "$work/previous.app"
fi
mv "$app" build/LocalFlow.app
echo "$PWD/build/LocalFlow.app"
