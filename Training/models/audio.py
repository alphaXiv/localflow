import json
import wave
from pathlib import Path

RATE = 16_000
FRAME = 320


def recordings(manifest, *, captured=False):
    root = manifest.parent.resolve()
    keys = {"audio", "text", "session", "id"} if captured else {"audio", "text"}
    with manifest.open(encoding="utf-8") as source:
        for number, line in enumerate(source, 1):
            row = json.loads(line)
            if not isinstance(row, dict) or row.keys() != keys or not all(isinstance(v, str) for v in row.values()):
                raise ValueError(f"Line {number} needs string fields {', '.join(sorted(keys))}.")

            path = Path(row["audio"])
            if (
                path.is_absolute() or ".." in path.parts or path.suffix.lower() != ".wav"
                or not (root / path).resolve().is_relative_to(root)
            ):
                raise ValueError(f"Line {number} needs a WAV path inside the data directory.")

            with wave.open(str(root / path), "rb") as wav:
                frames = wav.getnframes()
                format_info = (wav.getnchannels(), wav.getsampwidth(), wav.getframerate())
                if format_info != (1, 2, RATE) or not 0 < frames <= 30 * RATE:
                    raise ValueError(f"Line {number} needs mono 16 kHz PCM16 audio up to 30 seconds.")
                pcm = wav.readframes(frames)
                if len(pcm) != 2 * frames:
                    raise ValueError(f"Truncated WAV on line {number}.")

            row["text"] = row["text"].strip()
            yield row, pcm


def load_manifest(manifest):
    import numpy as np

    for row, pcm in recordings(manifest):
        samples = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768
        yield row["audio"], samples, row["text"]


def room_tones(examples):
    import numpy as np

    bank = []
    for index in np.random.default_rng(0).permutation(len(examples))[:192]:
        samples = examples[index][0]
        frames = samples[: len(samples) // FRAME * FRAME].reshape(-1, FRAME)
        power = np.mean(frames**2, axis=1)
        nonzero = power[power > 1e-10]
        if len(nonzero) < 25:
            continue

        floor, loud = np.percentile(nonzero, [15, 90])
        windows = np.lib.stride_tricks.sliding_window_view(power, 25)
        peaks, troughs = windows.max(axis=1), windows.min(axis=1)
        steady = (troughs > 1e-10) & (peaks <= 8 * troughs)
        candidates = np.flatnonzero(steady & (peaks <= min(loud * 0.16, floor * 4)))
        if not candidates.size:
            continue

        start = candidates[np.argmin(peaks[candidates])] * FRAME
        pause = samples[start : start + RATE // 2]
        # A quiet syllable may pass the energy gate but change spectral shape.
        blocks = pause.reshape(5, 1600) * np.hanning(1600)
        spectra = np.abs(np.fft.rfft(blocks)) ** 2
        bands = np.add.reduceat(spectra, [0, 12, 25, 50, 100, 200, 400], axis=1)
        profiles = np.sqrt(bands / bands.sum(axis=1, keepdims=True))
        center = profiles.mean(axis=0)
        if np.min(profiles @ center / np.linalg.norm(center)) >= 0.9:
            bank.append(pause)
            if len(bank) == 32:
                break
    return bank


def mix(samples, bank, rng):
    import numpy as np

    noise = bank[rng.integers(len(bank))]
    snr = rng.uniform(5, 15)
    if len(noise) >= len(samples):
        start = rng.integers(len(noise) - len(samples) + 1)
        noise = noise[start : start + len(samples)]
    else:
        # Reflect short pauses so the waveform stays continuous at each join.
        period = 2 * len(noise)
        indices = (rng.integers(period) + np.arange(len(samples))) % period
        noise = noise[np.minimum(indices, period - 1 - indices)]

    starts = np.arange(0, len(samples), FRAME)
    energy = np.add.reduceat(samples**2, starts)
    power = energy / np.minimum(FRAME, len(samples) - starts)
    floor, loud = np.percentile(power, [10, 90])
    loud = max(loud, power.max() * 0.01)
    active = power >= max(loud * 10**-2.5, min(floor * 8, loud * 0.25))
    signal_energy = energy[active].sum()
    noise_energy = np.add.reduceat(noise**2, starts)[active].sum()
    if not signal_energy or not noise_energy:
        return samples

    gain = np.sqrt(float(signal_energy) / noise_energy) * 10 ** (-snr / 20)
    result = samples.astype(np.float64) + gain * noise.astype(np.float64)
    return (result / max(1.0, np.abs(result).max())).astype(np.float32)
