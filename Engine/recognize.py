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
import json
import math
import os
import plistlib
import re
import select
import sys
import time
from pathlib import Path

import mlx.core as mx
import numpy as np
from mlx_audio.stt import load
from mlx_audio.stt.models.qwen3_asr.qwen3_asr import _get_feat_extract_output_lengths
from mlx_whisper.audio import HOP_LENGTH, N_SAMPLES, SAMPLE_RATE, log_mel_spectrogram, pad_or_trim
from mlx_whisper.load_models import load_model
from mlx_whisper.tokenizer import get_tokenizer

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


def _encode_window(whisper_model, mel):
    import mlx.nn as nn

    enc = whisper_model.encoder
    x = nn.gelu(enc.conv2(nn.gelu(enc.conv1(mel))))
    x = x + enc._positional_embedding[: x.shape[1]]
    for block in enc.blocks:
        x, _, _ = block(x)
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


def recognize(audio, qwen, whisper, tokenizer, emit=None, proposal=()) -> tuple[str, str]:
    """Return Qwen’s first choice and the final choice from the same candidate list."""
    if not len(audio) or np.max(np.abs(audio)) < 1e-4:
        return "", ""

    beams = _beam_decode_qwen(qwen, audio, emit=emit, proposal=proposal)
    if not beams:
        return "", ""

    texts = [_guard_transcript(text, len(audio) / SAMPLE_RATE) for _, text in beams]
    if len({tuple(_norm_words(text)) for text in texts}) == 1:
        return texts[0], texts[0]

    scores = _turbo_forced_score(whisper, tokenizer, audio, texts)
    combined = [q + score for (q, _), score in zip(beams, scores)]
    best = max(range(len(texts)), key=combined.__getitem__)
    final = texts[best] if combined[best] - combined[0] > 0.05 else texts[0]
    return texts[0], final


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


def transcribe(audio, preview, qwen, whisper, tokenizer, replies, proposal=()):
    parts = []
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
                return {"text": draft(audio, qwen, emit, preview)}
            cut = len(audio)

        if preview:
            proposal = preview.tokens
        _, text = recognize(audio[:cut], qwen, whisper, tokenizer, emit if replies else None, proposal)
        proposal = ()
        if preview:
            return {"text": text, "consumed": cut}
        if text:
            parts.append(text)
        audio = audio[cut:]
    return {"text": " ".join(parts)}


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
        result = transcribe(audio, None, qwen, whisper, tokenizer, None)
        print(result["text"], file=replies)
        return

    warmup = np.full(16000, 1e-3, dtype=np.float32)
    recognize(warmup, qwen, whisper, tokenizer)
    _turbo_forced_score(whisper, tokenizer, warmup, ["hello"])
    mx.clear_cache()
    replies.write('{"ready":true}\n')

    stream = sys.stdin.buffer
    preview = None
    while mode := stream.read(1):
        if mode == b"X":
            preview = None
            mx.clear_cache()
            continue
        if mode == b"S":
            continue
        header = stream.read(4)
        if len(header) != 4 or mode not in (b"D", b"C", b"F"):
            break

        proposal = ()
        if mode == b"F":
            if preview:
                proposal = preview.tokens
            preview = None
        elif mode == b"D" or preview is None:
            preview = Draft()

        size = int.from_bytes(header, "little")
        samples = stream.read(size)
        if len(samples) != size or size % 4:
            break
        audio = np.frombuffer(samples, dtype="<f4")
        try:
            result = transcribe(audio, preview, qwen, whisper, tokenizer, replies, proposal)
            if result.get("consumed"):
                preview = None
            replies.write(json.dumps(result) + "\n")
            del result
        except Exception:
            preview = None
            replies.write('{"error":true}\n')
        finally:
            del audio, samples, proposal
            if preview is None:
                mx.clear_cache()


if __name__ == "__main__":
    main()
