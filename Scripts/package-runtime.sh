#!/bin/bash
set -euo pipefail

destination=${1:?Usage: Scripts/package-runtime.sh DESTINATION}
engine=Engine/recognize.py

if [[ -z ${LOCALFLOW_PYTHON:-} ]]; then
    uv sync --script "$engine" --locked --managed-python --no-install-package torch
    LOCALFLOW_PYTHON=$(uv python find --script "$engine")
fi

# The app feeds PCM to MLX directly and uses Whisper only for scoring.
uv export --script "$engine" --locked --offline --no-cache --no-hashes --no-annotate --no-header \
    --prune torch --prune numba --prune scipy --prune kernels --prune hf-xet \
    --prune sentencepiece --prune miniaudio --prune sounddevice |
    "$LOCALFLOW_PYTHON" -I -B Scripts/runtime.py "$destination"
