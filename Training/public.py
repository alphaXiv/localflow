"""Download the 54 public dictation and silence clips up to 30 seconds long."""

import argparse
import csv
import json
import tempfile
from collections import defaultdict
from pathlib import Path
from urllib.request import urlopen

DATASET = "https://huggingface.co/datasets/hey-lemon/streaming-dictation-asr"
REVISION = "1aa347ee84acd5f8c83e8d0e23532c2e170062b6"
GROUPS = {
    "en-dictation": "quiet",
    "en-dictation-whisper": "whisper",
    "en-dictation-noise": "fan",
    "nonspeech": "silence",
}
CREDIT = f"""Streaming Dictation ASR by Harras Mansoor, Muhammad Wisal, Hassan Bhatti and Masood Shakir
{DATASET}/tree/{REVISION}
CC BY 4.0 https://creativecommons.org/licenses/by/4.0/
Original WAVs up to 30 seconds. Reviewed edits applied to the scripts and reformatted as JSONL.
"""


def fetch(name):
    with urlopen(f"{DATASET}/resolve/{REVISION}/data/{name}", timeout=60) as response:
        return response.read()


def reference(clip, decision):
    if not decision["reviewed"]:
        raise ValueError(f"Missing review for {clip['id']}")
    if decision["override"] is not None:
        return decision["override"]

    # Positions refer to the original script, including the slot after its last word.
    words = clip["script"] + [""]
    inserts = defaultdict(list)
    for index, edit in enumerate(clip["proposals"]):
        if not decision["accepted"].get(str(index)):
            continue
        at = edit["at"]
        if edit["type"] == "ins":
            inserts[at].append(edit["words"])
        else:
            words[at] = "" if edit["type"] == "del" else edit["words"]

    result = []
    for index, word in enumerate(words):
        result.extend(inserts[index])
        if word:
            result.append(word)
    return " ".join(result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="New data directory outside the repository")
    args = parser.parse_args()
    output = args.directory.expanduser().resolve()
    if output.exists() or output.is_relative_to(Path(__file__).resolve().parents[1]):
        parser.error("Choose a new directory outside the repository.")

    metadata = csv.DictReader(fetch("metadata.csv").decode("utf-8").splitlines())
    drafts = {clip["id"]: clip for clip in json.loads(fetch("verbatim/draft.json"))["clips"]}
    decisions = json.loads(fetch("verbatim/decisions.json"))

    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temporary:
        root = Path(temporary)
        (root / "audio").mkdir()
        (root / "ATTRIBUTION.txt").write_text(CREDIT, encoding="utf-8")
        groups = defaultdict(list)
        for row in metadata:
            if float(row["duration_s"]) > 30:
                continue
            group = GROUPS[row["set"]]
            source = row["file_name"]
            key = source.removesuffix(".wav")
            text = "" if group == "silence" else reference(drafts[key], decisions[key])
            audio = Path("audio") / Path(source).name
            (root / audio).write_bytes(fetch(source))
            groups[group].append({"audio": audio.as_posix(), "text": text})

        for group, rows in groups.items():
            with (root / f"{group}.jsonl").open("x", encoding="utf-8") as stream:
                for row in rows:
                    print(json.dumps(row, ensure_ascii=False), file=stream)
            print(f"{group}.jsonl  {len(rows)} clips")
        root.rename(output)


if __name__ == "__main__":
    main()
