import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import mlx.core as mx
import numpy as np
from mlx_whisper.tokenizer import get_tokenizer
from mlx_whisper.whisper import ModelDimensions, Whisper

from recognize import _turbo_transcript, doubts


class DoubtTests(unittest.TestCase):
    def check(self, text, candidates, heard):
        """Each doubt as the words shown and what else they could be."""
        ranked = [{"text": words, "qwen": score} for words, score in candidates]
        found = doubts(text, ranked, {"whisper": heard})
        return [(text[d["start"]:d["end"]], [(r["text"], r["who"], r.get("gap")) for r in d["readings"]]) for d in found]

    def test_a_listener_always_counts_and_a_candidate_only_when_close(self):
        text = "Please restart the clod build before noon."
        candidates = [(text, -0.20), ("Please restart the cloud build before noon.", -0.25),
                      ("Please restart the clod build before moon.", -0.60)]
        self.assertEqual(self.check(text, candidates, "Please restart the cloud build before noon"),
                         [("clod", [("cloud", ["whisper", "qwen"], 0.05)])])
        self.assertEqual(self.check(text, candidates[::2], text), [])

    def test_a_listener_without_words_raises_no_doubt(self):
        text = "Restart the clod build."
        for heard in ("", "Um."):
            self.assertEqual(self.check(text, [(text, -0.2)], heard), [])
            self.assertEqual(self.check(text, [(text, -0.2), ("Restart the cloud build.", -0.25)], heard),
                             [("clod", [("cloud", ["qwen"], 0.05)])])

    def test_only_different_words_count(self):
        text = "We're meeting twenty five people at the colour-coded desk, um, by the bookshelf."
        heard = "we are meeting 25 people at the color coded desk by the book shelf"
        self.assertEqual(self.check(text, [(text, -0.2)], heard), [])

    def test_missing_and_extra_words_have_a_place_and_nearby_ones_share_it(self):
        text = "I want to see it. Bring the big old coat, and call me later today."
        heard = "I really want to see it. Bring the coat, and call us later tonight."
        self.assertEqual(self.check(text, [(text, -0.2)], heard), [
            ("", [("really", ["whisper"], None)]),
            ("big old", [("", ["whisper"], None)]),
            ("me later today", [("us later tonight", ["whisper"], None)]),
        ])

    def test_a_place_never_cuts_a_written_word(self):
        text = "I don't want 25 of them."
        heard = "I do want twenty six of them."
        self.assertEqual(self.check(text, [(text, -0.2)], heard), [("don't want 25", [("do want twenty six", ["whisper"], None)])])


class TranscriptTests(unittest.TestCase):
    def test_whisper_can_write_nothing(self):
        mx.set_default_device(mx.cpu)
        whisper = Whisper(ModelDimensions(n_mels=128, n_audio_ctx=1500, n_audio_state=4, n_audio_head=1, n_audio_layer=1,
                                          n_vocab=51866, n_text_ctx=448, n_text_state=4, n_text_head=1, n_text_layer=1))
        # Only the end of the text is ever likely.
        likely = np.zeros((51866, 4), dtype=np.float32)
        likely[get_tokenizer(True).eot] = 1
        whisper.decoder.token_embedding.weight = mx.array(likely)
        whisper.decoder.ln.bias = mx.ones(4)
        with patch("recognize._give_way"):
            self.assertEqual(_turbo_transcript(whisper, np.zeros(16000, dtype=np.float32)), "")


class RequestTests(unittest.TestCase):
    def test_a_stop_that_came_with_the_request_is_seen(self):
        engine = """
import recognize, sys
recognize.load_models = lambda root: (None, None, None)
recognize.recognize = recognize._turbo_forced_score = lambda *_: None
recognize._turbo_transcript = lambda *_: recognize._give_way()
sys.argv = ["recognize.py", "."]
recognize.main()
"""
        with subprocess.Popen([sys.executable, "-c", engine], cwd=Path(__file__).parent, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as run:
            run.stdout.readline()
            sample, phrase = bytes(4), b'{"text":"","candidates":[]}'
            run.stdin.write(b"T" + len(sample).to_bytes(4, "little") + sample + len(phrase).to_bytes(4, "little") + phrase + b"S")
            run.stdin.flush()
            self.assertEqual(run.stdout.readline(), b'{"interrupted":true}\n')
            run.stdin.close()


if __name__ == "__main__":
    unittest.main()
