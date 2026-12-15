import json
import tarfile
import tempfile
import unittest
import wave
from pathlib import Path

from prepare import prepare


class SessionTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        (self.root / "audio").mkdir()

    def record(self, clip, session, text, value):
        audio = f"audio/{clip}.wav"
        with wave.open(str(self.root / audio), "wb") as stream:
            stream.setparams((1, 2, 16_000, 0, "NONE", ""))
            stream.writeframes(value.to_bytes(2, "little") * 16_000)
        with (self.root / "manifest.jsonl").open("a") as manifest:
            print(json.dumps(dict(audio=audio, session=session, text=text, id=clip)), file=manifest)

    def test_holds_out_whole_sessions_and_excludes_repeated_phrases(self):
        self.record("one", "a", "Far away.", 1)
        self.record("two", "b", "Nearby", 2)
        self.record("three", "a", "Here", 3)
        self.record("four", "c", "FAR away!", 4)
        self.record("five", "c", "Beyond", 5)
        prepare(self.root)

        for split, expected in (("train", ["one", "three"]), ("validation", ["two"]), ("test", ["five"])):
            rows = [json.loads(line) for line in (self.root / f"{split}.jsonl").read_text().splitlines()]
            self.assertEqual([row["audio"] for row in rows], [f"audio/{clip}.wav" for clip in expected])
            self.assertTrue(all(set(row) == {"audio", "text"} for row in rows))

        self.record("six", "d", "Elsewhere", 6)
        with self.assertRaisesRegex(ValueError, "already exists"):
            prepare(self.root)

    def test_training_archive_excludes_held_out_recordings_and_labels(self):
        self.record("one", "a", "First", 1)
        self.record("two", "b", "Second", 2)
        self.record("three", "c", "Third", 3)
        prepare(self.root, archive=True)

        with tarfile.open(self.root / "train.tar") as archive:
            self.assertEqual(set(archive.getnames()), {"train.jsonl", "audio/one.wav"})
            manifest = archive.extractfile("train.jsonl").read()
            self.assertEqual(json.loads(manifest), {"audio": "audio/one.wav", "text": "First"})

    def test_refuses_links_that_would_pack_files_outside_the_dataset(self):
        self.record("one", "a", "First", 1)
        self.record("two", "b", "Second", 2)
        self.record("three", "c", "Third", 3)
        with tempfile.TemporaryDirectory() as other:
            clip = self.root / "audio/one.wav"
            target = Path(other) / "outside.wav"
            clip.rename(target)
            clip.symlink_to(target)
            with self.assertRaisesRegex(ValueError, "inside the data directory"):
                prepare(self.root, archive=True)
        self.assertFalse((self.root / "train.tar").exists())

    def test_rejects_duplicate_audio_under_new_names_before_writing(self):
        self.record("one", "a", "First", 1)
        self.record("two", "b", "Second", 2)
        self.record("three", "c", "Third", 1)
        with self.assertRaisesRegex(ValueError, "Repeated"):
            prepare(self.root)
        self.assertFalse((self.root / "train.jsonl").exists())
