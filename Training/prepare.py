"""Split reviewed LocalFlow recordings by session, keeping the latest sessions for testing."""

import argparse
import hashlib
import json
import os
import re
import tarfile
import wave
from pathlib import Path

from models.audio import recordings


def prepare(directory, *, archive=False):
    directory = directory.resolve()
    names = ("train", "validation", "test")
    outputs = [directory / f"{name}.jsonl" for name in names]
    bundle = directory / "train.tar"
    if any(path.exists() for path in outputs) or (archive and bundle.exists()):
        raise ValueError("A split already exists. Keep it for comparison or use a fresh data directory.")

    sessions = {}
    ids = set()
    hashes = set()
    for number, (row, pcm) in enumerate(recordings(directory / "manifest.jsonl", captured=True), 1):
        clip_id = row.pop("id").strip()
        session = row.pop("session").strip()
        if not clip_id or not session:
            raise ValueError(f"Line {number} needs a clip ID and session.")

        digest = hashlib.sha256(pcm).digest()
        if clip_id in ids or digest in hashes:
            raise ValueError(f"Repeated clip ID or audio on line {number}. Keep one copy.")
        ids.add(clip_id)
        hashes.add(digest)
        sessions.setdefault(session, []).append(row)

    if len(sessions) < 3:
        raise ValueError("Record at least three sessions. Quit and reopen Capture between sessions.")

    held = max(1, round(len(sessions) / 10))
    groups = list(sessions.values())
    parts = (groups[:-2 * held], groups[-2 * held:-held], groups[-held:])
    seen = set()
    splits = []
    for name, part in zip(names, parts):
        current = set()
        kept = []
        for session in part:
            for row in session:
                phrase = tuple(re.findall(r"\w+", row["text"].casefold()))
                if phrase and phrase in seen:
                    continue
                if phrase:
                    current.add(phrase)
                kept.append(row)
        if not current:
            raise ValueError(f"No new speech in {name}. Add sessions with different phrases.")
        seen.update(current)
        splits.append(kept)

    for path, rows in zip(outputs, splits):
        with path.open("x", encoding="utf-8") as stream:
            for row in rows:
                print(json.dumps(row, ensure_ascii=False), file=stream)
        print(f"{path.name}  {len(rows)} clips")
    print(f"Skipped {len(ids) - sum(map(len, splits))} phrases already in an earlier split.")

    if archive:
        with tarfile.open(bundle, "x", dereference=True) as tar:
            tar.add(outputs[0], arcname="train.jsonl")
            for row in splits[0]:
                tar.add(directory / row["audio"], arcname=row["audio"])
        print("Created train.tar with the training split only. Keep this archive private.")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Record with Training/capture/run.sh. See Training/README.md for the format and transfer steps.",
    )
    parser.add_argument("directory", type=Path, help="Folder containing manifest.jsonl and audio/")
    parser.add_argument("--archive", action="store_true", help="Also create train.tar for your training machine")
    args = parser.parse_args()
    try:
        prepare(args.directory, archive=args.archive)
    except (OSError, ValueError, wave.Error, EOFError) as error:
        parser.error(str(error) or "Invalid WAV header.")
