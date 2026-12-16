#!/bin/bash
set -euo pipefail

destination=${1:?Usage: Scripts/package-runtime.sh DESTINATION}
engine=Engine/recognize.py

if [[ -z ${LOCALFLOW_PYTHON:-} ]]; then
    # MLX ships a build per macOS release. Bundle the one for the oldest system the app runs on.
    MACOSX_DEPLOYMENT_TARGET=$(plutil -extract LSMinimumSystemVersion raw Info.plist) \
        uv sync --script "$engine" --locked --managed-python --no-install-package torch --python-platform aarch64-apple-darwin
    LOCALFLOW_PYTHON=$(uv python find --script "$engine")
fi

# The app feeds PCM to MLX directly and uses Whisper only for scoring.
uv export --script "$engine" --locked --offline --no-cache --no-hashes --no-annotate --no-header \
    --prune torch --prune numba --prune scipy --prune kernels --prune hf-xet \
    --prune sentencepiece --prune miniaudio --prune sounddevice |
    "$LOCALFLOW_PYTHON" -I -B Scripts/runtime.py "$destination"
