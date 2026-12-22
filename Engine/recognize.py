# /// script
# requires-python = "==3.12.*"
# dependencies = [
#     "huggingface-hub==2.4.0",
#     "mlx==0.32.4",
#     "mlx-audio==0.6.9",
#     "mlx-whisper==0.4.3",
#     "numpy==2.5.5",
# ]
# ///
import argparse
import hashlib
import io
import json
import math
import os
import plistlib
import re
import select
import sys
import time
from pathlib import Path
from typing import NamedTuple

import mlx.core as mx
import numpy as np
from mlx_audio.stt import load
from mlx_audio.stt.models.qwen3_asr.qwen3_asr import _get_feat_extract_output_lengths
from mlx_whisper.audio import HOP_LENGTH, N_SAMPLES, SAMPLE_RATE, log_mel_spectrogram, pad_or_trim
from mlx_whisper.decoding import DecodingOptions, DecodingTask
from mlx_whisper.load_models import load_model
from mlx_whisper.tokenizer import get_tokenizer
from transformers.models.whisper.english_normalizer import EnglishTextNormalizer

_FILLERS = ("hmm", "mm", "mhm", "mmm", "uh", "um")


def _norm_words(text: str | None) -> list[str]:
    return [w for w in re.findall(r"[a-z0-9']+", (text or "").lower().replace("’", "'")) if w not in _FILLERS]


def _guard_transcript(text: str, duration: float, max_width: int = 8) -> str:
    """Collapse 1..max_width word loops repeated >=4x and cap output at 6 words/s."""
    words = text.split()
    if not words:
        return ""
    normalized = [word.lower().strip(".,!?") for word in words]
    kept: list[str] = []
    start = 0
    while start < len(words):
        for width in range(1, min(max_width, (len(words) - start) // 4) + 1):
            phrase = normalized[start : start + width]
            end = start + 4 * width
            if normalized[start:end] != phrase * 4:
                continue
            while normalized[end : end + width] == phrase:
                end += width
            kept.extend(words[start : start + width])
            start = end
            break
        else:
            kept.append(words[start])
            start += 1
    return " ".join(kept[: max(1, int(6 * duration))])


class Draft:
    def __init__(self):
        self.tokens = []
        self.blocks = None

    def resume(self, model, features, mask, prompt):
        window = model.audio_tower.n_window_infer
        # Keep a full convolution chunk in the tail so its padding stays the same.
        complete = (features.shape[-1] - 2 * model.audio_tower.n_window) // window
        if complete <= 0:
            self.blocks = None
            return features, mask, prompt, model.make_cache()

        current = np.asarray(features[0, :, :complete * window])
        cache = None
        if self.blocks is not None:
            older, saved = self.blocks
            frames = older.shape[-1]
            # A new peak can change mel features even for unchanged PCM.
            if np.array_equal(older, current[:, :frames]):
                cache = saved
                start = int(np.argmax(np.asarray(prompt[0]) == model.config.audio_token_id))
                keep = start + int(_get_feat_extract_output_lengths(mx.array(frames)).item())
                for layer in cache:
                    layer.trim(layer.offset - keep)
                features = features[:, :, frames:]
                mask = mask[:, frames:]
                prompt = prompt[:, keep:]

        if cache is None:
            cache = model.make_cache()
        self.blocks = current.copy(), cache
        return features, mask, prompt, cache


def _prefill(model, audio, draft=None):
    features, mask, count = model._preprocess_audio(audio)
    prompt = model._build_prompt(count, "English", None)
    if draft is None:
        cache = model.make_cache()
    else:
        features, mask, prompt, cache = draft.resume(model, features, mask, prompt)

    embeddings = model._build_inputs_embeds(prompt, model.get_audio_features(features, mask))
    proposal = draft.tokens if draft else ()
    if proposal:
        candidates = model.model.embed_tokens(mx.array([proposal], dtype=mx.int32))
        embeddings = mx.concatenate([embeddings, candidates], axis=1)

    # Give Stop a chance to preempt between the audio encoder and the text decoder.
    if draft:
        mx.async_eval(embeddings)
    hidden = model.model(inputs_embeds=embeddings, cache=cache)
    if draft:
        mx.eval(embeddings)
    return model.model.embed_tokens.as_linear(hidden[0, -len(proposal) - 1:]), cache


def _greedy_decode(model, logits, cache, max_new_tokens: int, *, emit=None, draft=None) -> tuple[str, bool]:
    eos_ids = model._eos_token_ids()
    gen: list[int] = []
    hit_eos = False
    previous = draft.tokens if draft else []
    proposal = previous

    while len(gen) < max_new_tokens:
        # Stop can preempt a draft between tokens. Its reply still belongs to the waiting reader.
        if emit and select.select([sys.stdin], [], [], 0)[0]:
            if draft and len(gen) > len(draft.tokens):
                draft.tokens = gen
            return "", False

        if proposal:
            # Each position verifies the next proposed token using the new audio.
            predicted = mx.argmax(logits, axis=-1).tolist()
            agreed = 0
            for token, guess in zip(predicted, proposal):
                if token != guess:
                    break
                agreed += 1
            gen.extend(proposal[:agreed])
            for layer in cache:
                layer.trim(len(proposal) - agreed)
            proposal = []
            tok = predicted[agreed]
        else:
            tok = int(mx.argmax(logits[0]).item())

        if tok in eos_ids:
            hit_eos = True
            break
        gen.append(tok)
        if emit:
            emit(gen)
        if len(gen) >= max_new_tokens:
            break

        # A correction can shift the draft. Try a nearby match once, with at least eight tokens left.
        if previous and len(gen) >= 3:
            first = max(3, len(gen) - 4)
            last = min(len(gen) + 4, len(previous) - 8)
            for end in range(first, last + 1):
                if previous[end - 3:end] == gen[-3:]:
                    proposal = previous[end:]
                    previous = []
                    break
        logits = model(mx.array([[tok, *proposal]], dtype=mx.int32), cache=cache)[0]

    if draft:
        draft.tokens = gen if hit_eos else []
    txt = model._tokenizer.decode(gen, skip_special_tokens=True).strip()
    return txt, hit_eos


def _checked_prefix(model, logits, cache, proposal):
    # The last few tokens often change as the speaker finishes a word.
    body = proposal[:-3]
    if len(body) < 3:
        return logits, [], 0.0

    block = model(mx.array([body], dtype=mx.int32), cache=cache)[0]
    checks = mx.concatenate([logits, block], axis=0)
    guesses = mx.argmax(checks, axis=-1)
    scores = checks[:-1].astype(mx.float32)
    logp = mx.max(scores, axis=-1) - mx.logsumexp(scores, axis=-1)
    mx.eval(guesses, logp)
    choices = guesses.tolist()
    confidence = logp.tolist()

    verified = 0
    for token, guess, score in zip(body, choices, confidence):
        if guess != token or score < math.log(0.90):
            break
        verified += 1

    # Reopen the words around early uncertainty, without replaying an agreed opening.
    if verified < 0.75 * len(body):
        verified = max(0, verified - 3)
    if (
        verified < 3
        or not model._eos_token_ids().isdisjoint(choices[:verified + 1])
        or not _norm_words(model._tokenizer.decode(body[:verified], skip_special_tokens=True))
    ):
        verified = 0

    for layer in cache:
        layer.trim(len(body) - verified)
    return checks[verified:verified + 1], body[:verified], sum(confidence[:verified])


def _beam_decode_qwen(
    model, audio_np: np.ndarray, num_beams: int = 4, max_new_tokens: int = 512, *, emit=None, proposal=(),
):
    """Batched beam search, sharing the audio prompt with the silence check."""
    logits, cache = _prefill(model, audio_np)
    logits, prefix, prefix_score = _checked_prefix(model, logits, cache, proposal)
    eos_ids = model._eos_token_ids()
    logp0 = logits[0] - mx.logsumexp(logits[0], axis=-1, keepdims=True)

    top_k = 2 * num_beams
    part_idx = mx.argpartition(-logp0, top_k)[:top_k]
    part_vals = logp0[part_idx]
    mx.eval(part_idx, part_vals)
    idx_list = part_idx.tolist()
    val_list = part_vals.tolist()
    order = sorted(range(top_k), key=lambda i: val_list[i], reverse=True)

    tok0 = int(idx_list[order[0]])
    if not prefix:
        if tok0 in eos_ids:
            return []
        tok0_words = _norm_words(model._tokenizer.decode([tok0], skip_special_tokens=True))
        if all(any(f.startswith(w) for f in _FILLERS) for w in tok0_words):
            prompt_length = cache[0].offset
            raw, complete = _greedy_decode(model, logits, cache, max_new_tokens=8)
            if complete and not _norm_words(raw):
                return []
            for layer in cache:
                layer.trim(layer.offset - prompt_length)

    finished: list[tuple[float, list[int]]] = []
    active_seqs: list[list[int]] = []
    active_scores: list[float] = []
    for rank, o in enumerate(order):
        tok, sc = int(idx_list[o]), prefix_score + float(val_list[o])
        if tok in eos_ids:
            if rank < num_beams:
                finished.append((sc, prefix + [tok]))
        elif len(active_seqs) < num_beams:
            active_seqs.append(prefix + [tok])
            active_scores.append(sc)

    if not active_seqs:
        return []

    B = len(active_seqs)
    for c in cache:
        if c.keys is not None:
            c.keys = mx.repeat(c.keys, B, axis=0)
            c.values = mx.repeat(c.values, B, axis=0)

    for _step in range(len(prefix) + 1, max_new_tokens):
        if not active_seqs or len(finished) >= num_beams:
            break
        next_in = mx.array([[seq[-1]] for seq in active_seqs], dtype=mx.int32)
        logits = model(next_in, cache=cache)[:, -1, :]
        logp = logits - mx.logsumexp(logits, axis=-1, keepdims=True)

        p_idx = mx.argpartition(-logp, top_k, axis=-1)[:, :top_k]
        p_val = mx.take_along_axis(logp, p_idx, axis=-1)
        mx.eval(p_idx, p_val)
        p_idx_py = p_idx.tolist()
        p_val_py = p_val.tolist()

        candidates: list[tuple[float, int, int]] = []
        for b in range(len(active_seqs)):
            base = active_scores[b]
            for j in range(top_k):
                step_lp = float(p_val_py[b][j])
                candidates.append((base + step_lp, b, int(p_idx_py[b][j])))
        candidates.sort(key=lambda x: x[0], reverse=True)

        next_seqs, next_scores, parent_idxs = [], [], []
        for rank, (sc, b, tok) in enumerate(candidates):
            if tok in eos_ids:
                if rank < num_beams:
                    finished.append((sc, active_seqs[b] + [tok]))
            elif len(next_seqs) < num_beams:
                next_seqs.append(active_seqs[b] + [tok])
                next_scores.append(sc)
                parent_idxs.append(b)
            if len(next_seqs) >= num_beams and rank >= num_beams - 1:
                break

        if not next_seqs:
            break
        if emit:
            leading = next_scores[0] / len(next_seqs[0])
            if all(leading > score / len(seq) for score, seq in finished):
                emit(next_seqs[0])
        if parent_idxs != list(range(B)):
            gather_idx = mx.array(parent_idxs, dtype=mx.int32)
            for c in cache:
                if c.keys is not None:
                    c.keys = c.keys[gather_idx]
                    c.values = c.values[gather_idx]
            B = len(parent_idxs)
        active_seqs, active_scores = next_seqs, next_scores

    if len(finished) < num_beams:
        finished.extend(zip(active_scores, active_seqs))
    finished.sort(key=lambda x: x[0] / max(1, len(x[1])), reverse=True)

    # Show the last word before Whisper checks the alternatives.
    if emit:
        emit(finished[0][1], complete=True)

    results = []
    for sc, seq in finished[:num_beams]:
        norm_sc = sc / len(seq)
        raw = model._tokenizer.decode([t for t in seq if t not in eos_ids], skip_special_tokens=True)
        _, text = model.extract_language(raw)
        results.append((norm_sc, text.strip()))
    return results


class _Interrupted(Exception):
    pass


def _give_way():
    """Anything on stdin is about a newer dictation, which comes first."""
    if select.select([sys.stdin], [], [], 0)[0]:
        raise _Interrupted


class _GiveWay:
    """Decoding calls this filter before every token."""

    def apply(self, logits, tokens):
        _give_way()
        return logits


def _encode_window(whisper_model, mel, *, gives_way=False):
    import mlx.nn as nn

    enc = whisper_model.encoder
    x = nn.gelu(enc.conv2(nn.gelu(enc.conv1(mel))))
    x = x + enc._positional_embedding[: x.shape[1]]
    for block in enc.blocks:
        x, _, _ = block(x)
        if gives_way:
            mx.eval(x)
            _give_way()
    return enc.ln_post(x)


def _turbo_forced_score(
    whisper_model,
    tokenizer,
    audio: np.ndarray,
    texts: list[str],
) -> list[float]:
    # The scorer expects the clip plus a second of silence, in pairs of mel frames.
    frames = min(N_SAMPLES // HOP_LENGTH, 2 * math.ceil((len(audio) + SAMPLE_RATE) / (2 * HOP_LENGTH)))
    padded = pad_or_trim(mx.array(audio), frames * HOP_LENGTH)
    mel = log_mel_spectrogram(padded, n_mels=whisper_model.dims.n_mels)[None, ...].astype(mx.float16)
    audio_features = _encode_window(whisper_model, mel)

    prefix = list(tokenizer.sot_sequence_including_notimestamps)
    eot = tokenizer.eot
    seqs = [prefix + tokenizer.encode(" " + t.strip() if t.strip() else "") + [eot] for t in texts]
    max_len = max(len(s) for s in seqs)
    batch = len(seqs)

    inp_arr = np.full((batch, max_len - 1), eot, dtype=np.int32)
    tgt_arr = np.full((batch, max_len - 1), -100, dtype=np.int32)
    plen = len(prefix)
    for i, s in enumerate(seqs):
        inp_arr[i, : len(s) - 1] = s[:-1]
        tgt_arr[i, plen - 1 : len(s) - 1] = s[plen:]

    af_batched = mx.repeat(audio_features, batch, axis=0)
    logits = whisper_model.logits(mx.array(inp_arr), af_batched).astype(mx.float32)
    safe_tgt = np.where(tgt_arr >= 0, tgt_arr, 0)
    gathered = mx.take_along_axis(logits, mx.array(safe_tgt)[..., None], axis=-1)[..., 0]
    gathered = gathered - mx.logsumexp(logits, axis=-1)
    mask = mx.array((tgt_arr >= 0).astype(np.float32))
    scores = (gathered * mask).sum(axis=-1) / mx.maximum(mask.sum(axis=-1), 1.0)
    mx.eval(scores)
    return [float(x) for x in scores.tolist()]


def _turbo_transcript(whisper_model, audio: np.ndarray) -> str:
    """What Whisper writes by itself. Unlike the scorer, it hears the full 30-second window."""
    mel = log_mel_spectrogram(pad_or_trim(mx.array(audio)), n_mels=whisper_model.dims.n_mels)[None].astype(mx.float16)
    features = _encode_window(whisper_model, mel, gives_way=True)
    # Without a penalty of its own, the ranker divides by the length of the text, which is 0 when nobody speaks.
    options = DecodingOptions(language="en", without_timestamps=True, suppress_blank=False, length_penalty=0)
    task = DecodingTask(whisper_model, options)
    task.logit_filters.append(_GiveWay())
    return _guard_transcript(task.run(features)[0].text, len(audio) / SAMPLE_RATE)


def recognize(audio, qwen, whisper, tokenizer, emit=None, proposal=()) -> tuple[str, str, list[dict]]:
    """Return Qwen’s first choice, the final choice and the scored candidates both came from."""
    if not len(audio) or np.max(np.abs(audio)) < 1e-4:
        return "", "", []

    beams = _beam_decode_qwen(qwen, audio, emit=emit, proposal=proposal)
    if not beams:
        return "", "", []

    texts = [_guard_transcript(text, len(audio) / SAMPLE_RATE) for _, text in beams]
    candidates = [{"text": text, "qwen": round(score, 4)} for (score, _), text in zip(beams, texts)]
    if len({tuple(_norm_words(text)) for text in texts}) == 1:
        return texts[0], texts[0], candidates

    scores = _turbo_forced_score(whisper, tokenizer, audio, texts)
    for candidate, score in zip(candidates, scores):
        candidate["whisper"] = round(score, 4)
    combined = [q + score for (q, _), score in zip(beams, scores)]
    best = max(range(len(texts)), key=combined.__getitem__)
    final = texts[best] if combined[best] - combined[0] > 0.05 else texts[0]
    return texts[0], final, candidates


_JOINT_MARKS = ".,?!;:…"


def _joint_choices(before, after):
    """Every way to write two phrases as one text, as (mark, first text, second text). Their words never change."""
    stem = before.rstrip(_JOINT_MARKS)
    word, space, rest = after.partition(" ")
    # The last point of “a.m.” or “Dr.” belongs to the word.
    shortened = before.endswith(".") and re.search(r"(\w\.\w+|\b(Mr|Mrs|Ms|Dr|Prof|St|vs|etc))$", stem)
    if shortened or not stem[-1:].isalnum() or not word[:1].isalpha():
        return []

    small, large = word[0].lower() + word[1:], word[0].upper() + word[1:]
    # “I’m”, “API” and “iPhone” look the same anywhere in a sentence.
    if re.match(r"I\b", word) or any(letter.isupper() for letter in word[1:]):
        small = large = word
    # A name keeps its capital inside a sentence, so the model hears both.
    choices = [(".", large), ("?", large), (",", small), ("", small), (",", large), ("", large)]
    return [(mark, stem + mark, word + space + rest) for mark, word in dict.fromkeys(choices)]


def _score_texts(model, audio, texts):
    """How likely Qwen finds each text for the recording, as summed log probabilities. Their common beginning runs once."""
    encoded = [model._tokenizer.encode(text, add_special_tokens=False) for text in texts]
    shared = min(len(os.path.commonprefix(encoded)), min(map(len, encoded)) - 1)
    logits, cache = _prefill(model, audio)
    if shared:
        logits = model(mx.array([encoded[0][:shared]], dtype=mx.int32), cache=cache)[0, -1:]

    for layer in cache:
        layer.keys = mx.repeat(layer.keys, len(texts), axis=0)
        layer.values = mx.repeat(layer.values, len(texts), axis=0)
    endings = [tokens[shared:] for tokens in encoded]
    longest = max(map(len, endings))
    targets = mx.array([ending + [0] * (longest - len(ending)) for ending in endings], dtype=mx.int32)
    logits = mx.repeat(logits[None], len(texts), axis=0)
    if longest > 1:
        logits = mx.concatenate([logits, model(targets[:, :-1], cache=cache)], axis=1)

    logits = logits.astype(mx.float32)
    chosen = mx.take_along_axis(logits, targets[..., None], axis=-1)[..., 0] - mx.logsumexp(logits, axis=-1)
    real = mx.array([[1.0] * len(ending) + [0.0] * (longest - len(ending)) for ending in endings])
    return (chosen * real).sum(axis=-1).tolist()


class Previous:
    """The last phrase with words. Alone, every phrase sounds finished. Heard with the next one, it may go on."""

    def __init__(self):
        self.audio = np.zeros(0, dtype=np.float32)
        self.text = ""
        self.settled = None

    def _likeliest(self, audio, text, qwen):
        both = np.concatenate([self.audio, audio])
        choices = _joint_choices(self.text, text) if len(both) <= N_SAMPLES else []
        if not choices:
            return None
        scores = _score_texts(qwen, both, [f"{first} {second}" for _, first, second in choices])
        return choices[max(range(len(choices)), key=scores.__getitem__)]

    def settle(self, audio, draft, qwen):
        """Choose while the new phrase is still being said, so nobody waits at the end. Two seconds of it are enough."""
        if self.settled or len(audio) < 2 * SAMPLE_RATE:
            return
        if choice := self._likeliest(audio, draft, qwen):
            mark, _, second = choice
            self.settled = _norm_words(second)[:1], mark, second[0]

    def join(self, audio, text, qwen):
        """The mark that belongs before the new phrase, or None to leave it, and the phrase with the capital that fits."""
        if not text:
            self.audio = np.concatenate([self.audio, audio])
            return None, text

        # The final words can start differently from the draft. Then the choice is made again.
        start = _norm_words(text)[:1]
        choices = _joint_choices(self.text, text)
        choice = next((c for c in choices if self.settled == (start, c[0], c[2][0])), None)
        choice = choice or self._likeliest(audio, text, qwen)
        mark, _, text = choice or (None, None, text)
        self.audio, self.text, self.settled = audio, text, None
        return mark, text


def pause_cut(audio):
    # Use only the first four seconds to calibrate. More audio must never move a cut.
    frame = SAMPLE_RATE // 50
    start = 4 * SAMPLE_RATE // frame
    if len(audio) < start * frame:
        return 0

    end = min(len(audio), N_SAMPLES) // frame
    blocks = audio[:end * frame].reshape(-1, frame)
    power = np.mean(blocks * blocks, axis=1)
    threshold = min(np.percentile(power[:start], 90) / 16, 1e-4)
    # A soft word inside an otherwise quiet 400 ms must keep the phrase open.
    pause = 20
    gaps = np.lib.stride_tricks.sliding_window_view(power[start - pause:], pause)
    quiet = np.flatnonzero(np.all(gaps <= threshold, axis=1))
    return int(start + quiet[0] - pause // 2) * frame if len(quiet) else 0


def draft(audio, qwen, emit, preview):
    text = ""
    if len(audio) and np.max(np.abs(audio)) >= 1e-4:
        duration = len(audio) / SAMPLE_RATE
        limit = 8 + math.ceil(8 * duration)
        raw, _ = _greedy_decode(
            qwen, *_prefill(qwen, audio, preview), limit, emit=emit, draft=preview,
        )
        _, words = qwen.extract_language(raw)
        if _norm_words(words):
            text = _guard_transcript(words, duration)
    return text


def transcribe(audio, preview, previous, qwen, whisper, tokenizer, replies, proposal=()):
    parts = []
    joint = None
    phrases = []
    last_update = 0.0

    def emit(tokens, *, complete=False):
        nonlocal last_update
        now = time.monotonic()
        if not complete and (len(tokens) < 2 or now - last_update < 0.12):
            return
        raw = qwen._tokenizer.decode(tokens, skip_special_tokens=True)
        _, text = qwen.extract_language(raw)
        # The last token may still be part of a word.
        words = text.strip() if complete else text.strip().rpartition(" ")[0]
        if _norm_words(words):
            last_update = now
            partial = _guard_transcript(words, (cut or len(audio)) / SAMPLE_RATE)
            replies.write(json.dumps({"partial": " ".join([*parts, partial])}) + "\n")

    while len(audio):
        cut = pause_cut(audio) if preview else 0
        if not cut and len(audio) > N_SAMPLES:
            tail = audio[N_SAMPLES - 5 * SAMPLE_RATE:N_SAMPLES].reshape(-1, 800)
            quiet = int(np.argmin(np.sum(tail * tail, axis=1)))
            cut = N_SAMPLES - tail.size + quiet * 800 + 400
        if not cut:
            if preview:
                text = draft(audio, qwen, emit, preview)
                if not select.select([sys.stdin], [], [], 0)[0]:
                    previous.settle(audio, text, qwen)
                return {"text": text}
            cut = len(audio)

        if preview:
            proposal = preview.tokens
        _, text, candidates = recognize(audio[:cut], qwen, whisper, tokenizer, emit if replies else None, proposal)
        proposal = ()
        phrases.append({"samples": cut, "text": text, "candidates": candidates})
        mark, text = previous.join(audio[:cut], text, qwen)
        if preview:
            return {"text": text, "joint": mark, "consumed": cut, "phrases": phrases}
        if mark is not None and parts:
            parts[-1] = parts[-1].rstrip(_JOINT_MARKS) + mark
        elif mark is not None:
            joint = mark
        if text:
            parts.append(text)
        audio = audio[cut:]
    return {"text": " ".join(parts), "joint": joint, "phrases": phrases}


_NORMALIZE = EnglishTextNormalizer(json.loads(Path(__file__).with_name("spellings.json").read_text()))
_CLOSE_SCORE = 0.10
_NEARBY_WORDS = 2


def _sounds(text):
    return [word for word in _NORMALIZE(text).split() if any(c.isalnum() for c in word)]


def _changes(old, new):
    """The fewest word edits, neighbours joined, as (start, end, new start, new end)."""
    head = len(os.path.commonprefix([old, new]))
    old, new = old[head:], new[head:]
    costs = [list(range(len(new) + 1))]
    for y, word in enumerate(old, 1):
        row = [y]
        for x, other in enumerate(new, 1):
            row.append(min(costs[-1][x - 1] + (word != other), costs[-1][x] + 1, row[-1] + 1))
        costs.append(row)

    changes = []
    y, x = len(old), len(new)
    while y or x:
        end, new_end = y, x
        if y and x and costs[y][x] == costs[y - 1][x - 1] + (old[y - 1] != new[x - 1]):
            y, x = y - 1, x - 1
            if old[y] == new[x]:
                continue
        elif y and costs[y][x] == costs[y - 1][x] + 1:
            y -= 1
        else:
            x -= 1

        if changes and changes[-1][0] == end and changes[-1][2] == new_end:
            _, end, _, new_end = changes.pop()
        changes.append((y, end, x, new_end))
    return [tuple(head + index for index in change) for change in reversed(changes)]


def _spoken(text):
    """The words as they sound, and the stretch of text each was written as."""
    written = re.finditer(r"[\"'“‘(\[]*(\S+?)[.,!?;:…\"'”’)\]]*(?!\S)", text)
    alone = [(word, match.span(1)) for match in written for word in _sounds(match[1])]
    words = _sounds(text)

    # “twenty five” only sounds like “25” as a whole, so both words are its place.
    places = []
    matched = 0
    for start, end, first, last in _changes([word for word, _ in alone], words):
        places += [place for _, place in alone[matched:start]]
        group = [place for _, place in alone[start:end] or alone[max(start - 1, 0):][:1]]
        places += [(group[0][0], group[-1][1])] * (last - first)
        matched = end
    return words, places + [place for _, place in alone[matched:]]


class Reading(NamedTuple):
    who: str
    text: str
    words: list
    places: list
    changes: list
    gap: float | None

    @property
    def raises_doubt(self):
        return self.gap is None or self.gap < _CLOSE_SCORE

    def across(self, index, after):
        """Where the gap before a shown word falls in this reading, or None inside a change or a written word."""
        shift = 0
        for start, end, _, new_end in self.changes:
            if start < index < end:
                return None
            if end < index or end == index and (start < index or after):
                shift = new_end - end
        return None if _splits(self.places, index + shift) else index + shift


def _splits(places, index):
    return 0 < index < len(places) and places[index - 1] == places[index]


def _marks(words, readings):
    """The stretches of words worth checking. Nearby ones become one question."""
    close = sorted(
        (start, end) for reading in readings if reading.raises_doubt
        for start, end, first, last in reading.changes
        if "".join(words[start:end]) != "".join(reading.words[first:last])
    )
    marks = []
    for start, end in close:
        if marks and start - marks[-1][1] <= _NEARBY_WORDS:
            marks[-1][1] = max(end, marks[-1][1])
        else:
            marks.append([start, end])
    return marks


def _readings(words, candidates, heard):
    """Listeners first, then the candidates with how much less likely than the shown words each one is."""
    same = [c["qwen"] for c in candidates if "".join(_sounds(c["text"])) == "".join(words)]
    shown = max(same, default=candidates[0]["qwen"])

    sources = [(who, text, None) for who, text in heard.items()]
    sources += [("qwen", c["text"], max(0.0, shown - c["qwen"])) for c in candidates]
    readings = []
    for who, text, gap in sources:
        said, places = _spoken(text)
        if not said:
            continue  # Whoever wrote nothing offers no other words.
        readings.append(Reading(who, text, said, places, _changes(words, said), gap))
    return readings


def doubts(text, candidates, heard):
    """Each place worth checking in the text, with every other reading of it and who heard that."""
    words, places = _spoken(text)
    readings = _readings(words, candidates, heard)
    close = [reading for reading in readings if reading.raises_doubt]

    found = []
    for start, end in _marks(words, readings):
        # Widen to whole written words, in the text and in the readings that raised the doubt.
        while True:
            before = start, end
            if _splits(places, start) or any(r.across(start, False) is None for r in close):
                start -= 1
            if _splits(places, end) or any(r.across(end, True) is None for r in close):
                end += 1
            if (start, end) == before:
                break

        others = {}
        for reading in readings:
            first, last = reading.across(start, False), reading.across(end, True)
            if first is None or last is None:
                continue
            sound = "".join(reading.words[first:last])
            if sound == "".join(words[start:end]):
                continue
            written = reading.text[reading.places[first][0]:reading.places[last - 1][1]] if first < last else ""
            other = others.setdefault(sound, {"text": written, "who": []})
            if reading.who not in other["who"]:
                other["who"].append(reading.who)
            if reading.gap is not None:
                other["gap"] = round(min(reading.gap, other.get("gap", reading.gap)), 4)

        found.append({
            "start": places[start][0] if start < end else places[start - 1][1] if start else 0,
            "end": places[end - 1][1] if end else 0,
            "readings": list(others.values()),
        })
    return found


def released_models():
    from huggingface_hub import snapshot_download

    source = Path(__file__).resolve()
    info = plistlib.loads((source.parents[1] / "Info.plist").read_bytes())
    files = {}
    for line in source.with_name("models.sha256").read_text().splitlines():
        digest, name = line.split("  ")
        files[name] = digest

    root = Path(snapshot_download(
        repo_id=info["LocalFlowModelRepo"], revision=info["LocalFlowModelRevision"],
        allow_patterns=list(files), token=False,
    ))
    for name, digest in files.items():
        with (root / name).open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != digest:
                raise SystemExit(f"Checksum mismatch for {name}. Remove the damaged file and try again.")
    return root


def load_models(root):
    qwen = load(str(root / "qwen"))
    whisper = load_model(str(root / "whisper"), dtype=mx.float16)
    tokenizer = get_tokenizer(
        multilingual=whisper.is_multilingual, num_languages=whisper.num_languages,
        language="en", task="transcribe",
    )

    mx.set_cache_limit(512 * 1024**2)
    return qwen, whisper, tokenizer


def main():
    parser = argparse.ArgumentParser(description="Transcribe English speech locally on Apple silicon.")
    parser.add_argument("models", nargs="?", type=Path, help="Local qwen/ and whisper/ parent folder. Omit for public weights.")
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--file", type=Path, help="Transcribe a recording and print the final text")
    action.add_argument(
        "--download-models", action="store_true", help="Download and verify the public models, then print their folder"
    )
    args = parser.parse_args()
    if args.download_models:
        if args.models:
            parser.error("--download-models uses the public models. Omit the local model folder.")
        print(released_models())
        return
    if args.file is None and args.models is None:
        parser.error("Pass --file with a recording, --download-models, or a model folder for the app’s streaming protocol.")
    if args.file is not None and not args.file.is_file():
        parser.error(f"Recording not found: {args.file}")

    replies = os.fdopen(os.dup(sys.stdout.fileno()), "w", buffering=1)
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
    root = args.models.resolve() if args.models else released_models()
    qwen, whisper, tokenizer = load_models(root)
    if args.file is not None:
        from mlx_audio.stt.utils import load_audio

        audio = np.asarray(load_audio(str(args.file), sr=SAMPLE_RATE))
        result = transcribe(audio, None, Previous(), qwen, whisper, tokenizer, None)
        print(result["text"], file=replies)
        return

    warmup = np.full(16000, 1e-3, dtype=np.float32)
    recognize(warmup, qwen, whisper, tokenizer)
    _turbo_forced_score(whisper, tokenizer, warmup, ["hello"])
    mx.clear_cache()
    replies.write('{"ready":true}\n')

    # Each writes a finished phrase again by itself. Where one disagrees, the words are worth checking.
    listeners = {"whisper": lambda audio: _turbo_transcript(whisper, audio)}
    # Reading ahead would hide the next request from `select`.
    stream = io.BufferedReader(sys.stdin.buffer.raw, 1)
    preview = None
    previous = Previous()
    while mode := stream.read(1):
        if mode == b"X":
            preview = None
            previous = Previous()
            mx.clear_cache()
            continue
        if mode == b"S":
            continue
        header = stream.read(4)
        if len(header) != 4 or mode not in (b"D", b"C", b"F", b"W", b"T"):
            break

        proposal = ()
        if mode == b"F":
            if preview:
                proposal = preview.tokens
            preview = None
        elif mode == b"D" or (mode == b"C" and preview is None):
            preview = Draft()
            if mode == b"D":
                previous = Previous()

        size = int.from_bytes(header, "little")
        samples = stream.read(size)
        if len(samples) != size or size % 4:
            break
        audio = np.frombuffer(samples, dtype="<f4")
        try:
            if mode == b"W":
                # How well each text fits the recording. The texts follow it as sized JSON.
                texts = json.loads(stream.read(int.from_bytes(stream.read(4), "little")))
                replies.write(json.dumps({"scores": _turbo_forced_score(whisper, tokenizer, audio, texts)}) + "\n")
                continue
            if mode == b"T":
                # What the listeners make of a finished phrase, which follows the recording as sized JSON.
                phrase = json.loads(stream.read(int.from_bytes(stream.read(4), "little")))
                heard = {who: listen(audio) for who, listen in listeners.items()}
                found = doubts(phrase["text"], phrase["candidates"], heard)
                replies.write(json.dumps({"heard": heard, "doubts": found}) + "\n")
                continue
            result = transcribe(audio, preview, previous, qwen, whisper, tokenizer, replies, proposal)
            if result.get("consumed"):
                preview = None
            replies.write(json.dumps(result) + "\n")
            del result
        except _Interrupted:
            replies.write('{"interrupted":true}\n')
        except Exception:
            preview = None
            replies.write('{"error":true}\n')
        finally:
            if mode == b"F":
                previous = Previous()
            del audio, samples, proposal
            if preview is None:
                mx.clear_cache()


if __name__ == "__main__":
    main()
