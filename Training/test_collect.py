import json
import tempfile
import unittest
import wave
from pathlib import Path

from collect import collect
from prepare import prepare


class CollectTests(unittest.TestCase):
    def test_only_trusted_dictations_reach_the_split(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        (root / "audio").mkdir()

        def save(clip, day, after, *kinds, review="unchecked", phrases=16_000, **more):
            with wave.open(str(root / f"audio/{clip}.wav"), "wb") as recording:
                recording.setparams((1, 2, 16_000, 0, "NONE", ""))
                recording.writeframes(sum(clip.encode()).to_bytes(2, "little") * 16_000)
            row = dict(id=clip, at=f"2030-01-0{day}T09:00:00Z", after=after, review=review, phrases=[{"samples": phrases}],
                       changes=[{"kind": kind} for kind in kinds],
                       recordings=[{"audio": f"audio/{clip}.wav", "microphone": "Desk Mic"},
                                   {"audio": f"audio/{clip}-second.wav", "microphone": "Phone", "startOffsetSeconds": 0.3}], **more)
            with (root / "dictations.jsonl").open("a") as rows:
                print(json.dumps(row), file=rows)

        save("weighed", 1, "Restart the\ncloud.", "unsure")
        save("alone", 1, "Never looked at.")
        save("reworded", 1, "Another thought.", "fix", "reworded")
        save("partial", 1, "Half of it.", "fix", phrases=8_000)
        save("later", 1, "Read it again.", "fix", later=True)
        save("passed", 1, "Send it to Ann.", "fix", doubts=[{"outcome": "arrow"}, {"outcome": "not checked"}])
        save("heard", 2, "By ear.", review="checked", later=True, doubts=[{"outcome": "not checked"}])
        save("fixed", 3, "Beech, not beach.", "fix", "spelling", doubts=[{"outcome": "typed"}])
        save("weighed", 1, "Restart the\ncloud.", "fix")
        collect(root)
        prepare(root)

        texts = [json.loads((root / f"{split}.jsonl").read_text())["text"] for split in ("train", "validation", "test")]
        self.assertEqual(texts, ["Restart the cloud.", "By ear.", "Beech, not beach."])


if __name__ == "__main__":
    unittest.main()
