"""Compares echo cancellers on one echo-check folder: the voice that played, and the microphone
recorded through Apple's voice processing (apple.wav) and raw (raw.wav). Runs cancel for SpeexDSP
and WebRTC on each, and prints how loud the far end's voice still is in what would be sent."""
import struct
import subprocess
import sys
from pathlib import Path

import numpy as np

RATE = 16000
LEAD_IN_SECONDS = 3.0
# The reference leads the echo by this much, as Maxwell's queue of played frames makes it.
REFERENCE_LEAD = 320
FRAME = 320


def read_wav(path):
    data = Path(path).read_bytes()
    position, fmt, samples = 12, None, None
    while position + 8 <= len(data):
        chunk_id, size = data[position:position + 4], struct.unpack("<I", data[position + 4:position + 8])[0]
        body = data[position + 8:position + 8 + size]
        if chunk_id == b"fmt ":
            fmt = struct.unpack("<HHIIHH", body[:16])
        elif chunk_id == b"data":
            samples = body
        position += 8 + size + (size & 1)
    tag, channels, rate, _, _, bits = fmt
    if rate != RATE:
        sys.exit(f"{path}: {rate} Hz, expected {RATE}")
    if bits == 32:
        values = np.frombuffer(samples, dtype="<f4")
    elif bits == 16:
        values = np.frombuffer(samples, dtype="<i2") / 32768.0
    else:
        sys.exit(f"{path}: {bits}-bit samples")
    return values.reshape(-1, channels)[:, 0].astype(np.float32)


def echo_delay(recording, played):
    """Samples from the recording's start to where the played voice's echo starts, and how clear that is."""
    size = 1 << int(np.ceil(np.log2(len(recording) + len(played))))
    correlation = np.fft.irfft(np.fft.rfft(recording, size) * np.conj(np.fft.rfft(played, size)), size)[: len(recording)]
    lag = int(np.argmax(np.abs(correlation)))
    clarity = float(np.abs(correlation[lag]) / (np.median(np.abs(correlation)) + 1e-12))
    return lag, clarity


def cancel(canceller, microphone, reference, work):
    mic_path, ref_path, out_path = work / "mic.f32", work / "ref.f32", work / "out.f32"
    microphone.astype("<f4").tofile(mic_path)
    reference.astype("<f4").tofile(ref_path)
    subprocess.run([str(work / "cancel"), canceller, str(mic_path), str(ref_path), str(out_path)], check=True)
    return np.fromfile(out_path, dtype="<f4")


def levels(sent, reference):
    """The far end's voice still in what is sent, and the room's own level, both in dB against the voice."""
    noise = sent[int(0.5 * RATE):int((LEAD_IN_SECONDS - 0.5) * RATE)]
    noise_energy = float(np.mean(noise ** 2))
    frames = min(len(sent), len(reference)) // FRAME
    # The last 12 seconds of the voice, once a canceller has had time to learn the room.
    speech_end = int((LEAD_IN_SECONDS + 25) * RATE) // FRAME
    voiced = [i for i in range(max(0, speech_end - 12 * RATE // FRAME), min(frames, speech_end))
              if np.mean(reference[i * FRAME:(i + 1) * FRAME] ** 2) > 1e-4]
    voice_energy = float(np.mean([np.mean(reference[i * FRAME:(i + 1) * FRAME] ** 2) for i in voiced]))
    sent_energy = float(np.mean([np.mean(sent[i * FRAME:(i + 1) * FRAME] ** 2) for i in voiced]))
    echo_energy = max(sent_energy - noise_energy, 1e-12)
    return 10 * np.log10(echo_energy / voice_energy), 10 * np.log10(max(noise_energy, 1e-12) / voice_energy)


def main(folder, work):
    folder, work = Path(folder), Path(work)
    played = read_wav(folder / "played.wav")
    recordings = {name: read_wav(folder / f"{name}.wav") for name in ("apple", "raw")}
    lag, clarity = echo_delay(recordings["raw"], played)
    print(f"{folder.name}: {(folder / 'devices.txt').read_text().strip()}")
    print(f"Echo of the raw microphone starts {lag / RATE * 1000:.0f} ms into the recording (clarity {clarity:.0f}), "
          f"{(lag / RATE - LEAD_IN_SECONDS) * 1000:.0f} ms after the voice was handed to the speakers.")
    print(f"{'what is sent':<30}{'echo left, dB':>14}{'room, dB':>10}")
    for name, recording in recordings.items():
        reference = np.zeros_like(recording)
        start = max(lag - REFERENCE_LEAD, 0)
        count = min(len(played), len(recording) - start)
        reference[start:start + count] = played[:count]
        for canceller in (None, "speex", "webrtc"):
            sent = recording if canceller is None else cancel(canceller, recording, reference, work)
            echo, room = levels(sent, reference)
            label = {"apple": "Apple's", "raw": "raw mic"}[name] + ("" if canceller is None else f" + {canceller}")
            print(f"{label:<30}{echo:>14.0f}{room:>10.0f}")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
