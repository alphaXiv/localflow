import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import mlx.core as mx
import numpy as np
from mlx_whisper.tokenizer import get_tokenizer
from mlx_whisper.whisper import ModelDimensions, Whisper

from recognize import N_SAMPLES, Previous, _joint_choices, _turbo_transcript, doubts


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


class JointTests(unittest.TestCase):
    def join(self, before, after, liked, *, silent=0, seconds=5):
        """What stands between two phrases when the model likes one way to write them best."""
        previous, sound = Previous(), np.zeros(seconds * 16000, dtype=np.float32)
        with patch("recognize._score_texts", lambda model, audio, texts: [float(text == liked) for text in texts]):
            previous.join(sound, before, None)
            if silent:
                previous.join(np.zeros(silent * 16000, dtype=np.float32), "", None)
            return previous.join(sound, after, None)

    def test_a_sentence_goes_on_when_the_model_hears_it_so(self):
        self.assertEqual(self.join("I like it.", "So that we leave early.", "I like it, so that we leave early."), (",", "so that we leave early."))
        self.assertEqual(self.join("I like it", "so we can go.", "I like it. So we can go."), (".", "So we can go."))

    def test_names_can_keep_their_capital_and_fixed_spellings_always_do(self):
        self.assertEqual(self.join("I asked.", "Clara about it.", "I asked Clara about it."), ("", "Clara about it."))
        for word in ("I", "I'm", "API", "iPhone"):
            self.assertEqual({second for _, _, second in _joint_choices("And then.", word + " again.")}, {word + " again."})

    def test_a_mark_that_belongs_to_the_word_or_a_quote_stays(self):
        for before in ("We meet at 5 p.m.", "I asked Dr.", "He said “go.”"):
            self.assertEqual(self.join(before, "So be there.", ""), (None, "So be there."))

    def test_a_silent_phrase_between_two_others_changes_nothing(self):
        self.assertEqual(self.join("I like it.", "So we go.", "I like it, so we go.", silent=1), (",", "so we go."))

    def test_a_joint_settled_during_a_draft_is_only_asked_again_for_another_first_word(self):
        sound, asked = np.zeros(2 * 16000, dtype=np.float32), []

        def score(model, audio, texts):
            asked.append(len(audio))
            return [float(", " in text and text.split()[3].islower()) for text in texts]

        for final, joined, questions in (("So, we go now.", "so, we go now.", 1), ("Though we go.", "though we go.", 2)):
            asked.clear()
            previous = Previous()
            previous.join(sound, "I like it.", None)
            with patch("recognize._score_texts", score):
                previous.settle(sound[1:], "So we", None)
                self.assertEqual(asked, [])
                previous.settle(sound, "So we", None)
                previous.settle(sound, "So we go", None)
                self.assertEqual(previous.join(sound, final, None), (",", joined))
            self.assertEqual(len(asked), questions)

    def test_phrases_too_long_to_hear_together_stay_as_they_are(self):
        self.assertEqual(self.join("I like it.", "So we go.", "I like it, so we go.", seconds=N_SAMPLES // 16000), (None, "So we go."))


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

    def test_a_dictation_is_joined_only_to_itself_even_after_an_error(self):
        engine = """
import recognize, sys
recognize.load_models = lambda root: (None, None, None)
recognize._turbo_forced_score = lambda *_: None
recognize.pause_cut = lambda audio: len(audio) if len(audio) == 2 else 0
recognize.draft = lambda *_: "draft"
recognize.recognize = lambda audio, *_: ("So we go.",) * 2 + ([],) if audio[0] < 1 else 1 / 0
recognize._score_texts = lambda model, audio, texts: [float(", so" in text) for text in texts]
sys.argv = ["recognize.py", "."]
recognize.main()
"""
        with subprocess.Popen([sys.executable, "-c", engine], cwd=Path(__file__).parent, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as run:
            run.stdout.readline()

            def ask(mode, samples, value=0):
                run.stdin.write(mode + (4 * samples).to_bytes(4, "little") + np.full(samples, value, dtype="<f4").tobytes())
                run.stdin.flush()
                reply = json.loads(run.stdout.readline())
                return reply.get("text"), reply.get("joint")

            self.assertEqual(ask(b"D", 2), ("So we go.", None))
            self.assertEqual(ask(b"C", 2, 1), (None, None))
            self.assertEqual(ask(b"C", 2), ("so we go.", ","))
            self.assertEqual(ask(b"C", 1), ("draft", None))
            self.assertEqual(ask(b"F", 1), ("so we go.", ","))
            self.assertEqual(ask(b"F", 1), ("So we go.", None))
            self.assertEqual(ask(b"D", 2), ("So we go.", None))
            self.assertEqual(ask(b"D", 2), ("So we go.", None))
            run.stdin.write(b"X")
            self.assertEqual(ask(b"C", 2), ("So we go.", None))
            run.stdin.close()


if __name__ == "__main__":
    unittest.main()
