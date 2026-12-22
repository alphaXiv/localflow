"""List the dictations saved by the app whose text can be trusted, ready for prepare.py."""

import argparse
import json
import os
import wave
from collections import Counter
from pathlib import Path

from models.audio import RATE


def reason_to_skip(row, frames):
    kinds = {change["kind"] for change in row["changes"]}
    if row["review"] != "checked":
        if kinds & {"reworded", "unsure"}:
            return "changed in a way the recording doesn’t support"
        if "fix" not in kinds:
            return "never checked"
        if row.get("later") or any(doubt["outcome"] == "not checked" for doubt in row.get("doubts") or []):
            return "left to check later"
    if frames > 30 * RATE:
        return "longer than 30 seconds"
    if sum(phrase["samples"] for phrase in row["phrases"]) < frames:
        return "cut short"


def collect(directory):
    rows = {}
    with (directory / "dictations.jsonl").open(encoding="utf-8") as saved:
        for line in saved:
            row = json.loads(line)
            rows[row["id"]] = row

    skipped = Counter()
    with (directory / "manifest.jsonl").open("x", encoding="utf-8") as manifest:
        for row in rows.values():
            audio = row["recordings"][0]["audio"]
            with wave.open(str(directory / audio), "rb") as recording:
                reason = reason_to_skip(row, recording.getnframes())
            if reason:
                skipped[reason] += 1
                continue
            clip = {"id": row["id"], "session": row["at"][:10], "audio": audio, "text": " ".join(row["after"].split())}
            print(json.dumps(clip, ensure_ascii=False), file=manifest)

    print(f"manifest.jsonl  {len(rows) - sum(skipped.values())} clips")
    for reason, count in skipped.most_common():
        print(f"Skipped {count}: {reason}.")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, nargs="?", default=Path.home() / "LocalFlowData/dictations")
    args = parser.parse_args()
    try:
        collect(args.directory)
    except FileExistsError:
        parser.error("manifest.jsonl already exists. Move it away to collect again.")
    except (OSError, ValueError, wave.Error) as error:
        parser.error(str(error))
