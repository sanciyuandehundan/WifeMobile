"""Opus both ways: his phone's microphone into 16 kHz PCM, her speech out as real-time 20 ms frames, and whole
recordings in a message (protocol.md: each frame after its 2-byte length, all of it b64)."""
from __future__ import annotations

import asyncio
import io
import time
import wave

import av
import numpy as np
import soxr

from .crypto import b64, unb64

RATE, FRAME = 48000, 960                 # her voice: 48 kHz, 20 ms frames
MIC_RATE, MIC_FRAME_BYTES = 16000, 640   # his microphone: 16 kHz, 20 ms of 16-bit samples
TAIL = 0.2                               # the phone plays this much behind what we send


def pack(frames: list[bytes]) -> str:
    return b64(b"".join(len(frame).to_bytes(2, "big") + frame for frame in frames))


def unpack(text: str) -> list[bytes]:
    data, frames, at = unb64(text), [], 0
    while at + 2 <= len(data):
        size = int.from_bytes(data[at:at + 2], "big")
        frames.append(data[at + 2:at + 2 + size])
        at += 2 + size
    return frames


def wav(pcm: bytes, rate: int = MIC_RATE) -> bytes:
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(rate)
        out.writeframes(pcm)
    return buffer.getvalue()


def his_recording(opus: str) -> bytes:
    """His voice message (or a recording for his voiceprint) as 16 kHz PCM."""
    mic = MicIn()
    return b"".join(mic.frame(seq, frame) for seq, frame in enumerate(unpack(opus)))


def her_recording(audio: bytes) -> tuple[str, int]:
    """Her voice (a WAV from Wife) as a message's recording: (opus, ms)."""
    with wave.open(io.BytesIO(audio)) as clip:
        rate, channels = clip.getframerate(), clip.getnchannels()
        samples = np.frombuffer(clip.readframes(clip.getnframes()), dtype=np.int16)
    return encode_her(samples, rate, channels)


def encode_her(samples: np.ndarray, rate: int, channels: int = 1) -> tuple[str, int]:
    pcm = np.asarray(samples, dtype=np.int16)
    if channels == 2:
        pcm = pcm.reshape(-1)[:pcm.size // 2 * 2].reshape(-1, 2)
        if len(pcm) and rate != RATE:
            pcm = soxr.resample(pcm, rate, RATE).astype(np.int16)
    else:
        if channels > 1:
            mono = pcm.reshape(-1)[:pcm.size // channels * channels].reshape(-1, channels).mean(axis=1).astype(np.int16)
        else:
            mono = pcm.reshape(-1)
        if len(mono) and rate != RATE:
            mono = soxr.resample(mono, rate, RATE).astype(np.int16)
        pcm = np.repeat(mono[:, None], 2, axis=1)
    encoder = av.CodecContext.create("libopus", "w")
    encoder.sample_rate, encoder.layout, encoder.format, encoder.bit_rate = RATE, "stereo", "s16", 64000
    frames = []
    for at in range(0, len(pcm), FRAME):
        chunk = np.zeros((FRAME, 2), dtype=np.int16)
        piece = pcm[at:at + FRAME]
        chunk[:len(piece)] = piece
        frame = av.AudioFrame.from_ndarray(chunk.reshape(1, -1), format="s16", layout="stereo")
        frame.sample_rate, frame.pts = RATE, at
        frames += [bytes(packet) for packet in encoder.encode(frame)]
    frames += [bytes(packet) for packet in encoder.encode(None)]
    return pack(frames), len(pcm) * 1000 // RATE


class MicIn:
    """Decodes the phone's frames. A few lost frames become silence: the recognizer only needs the words."""

    def __init__(self) -> None:
        self._decoder = av.CodecContext.create("libopus", "r")
        self._decoder.sample_rate, self._decoder.layout = 48000, "mono"
        self._resampler = av.AudioResampler(format="s16", layout="mono", rate=MIC_RATE)
        self._next: int | None = None

    def frame(self, seq: int, data: bytes) -> bytes:
        silence = 0
        if self._next is not None:
            gap = (seq - self._next) & 0xFFFF
            if gap >= 0x8000:                 # late or repeated
                return b""
            silence = min(gap, 5)
        self._next = (seq + 1) & 0xFFFF
        out = bytearray(MIC_FRAME_BYTES * silence)
        for decoded in self._decoder.decode(av.Packet(data)):
            for frame in self._resampler.resample(decoded):
                out += frame.to_ndarray().tobytes()
        return bytes(out)


class VoiceOut:
    """Her PCM from Wife (any rate) → 48 kHz → Opus, paced in real time. ``played(stream_id)`` fires when the
    phone should have finished playing a stream."""

    def __init__(self, send_frame, played, channels=1) -> None:
        self._send, self._played = send_frame, played
        self.channels = channels
        self._frame_bytes = FRAME * 2 * channels
        self._layout = "stereo" if channels == 2 else "mono"
        self._encoder = av.CodecContext.create("libopus", "w")
        self._encoder.sample_rate, self._encoder.layout, self._encoder.format = RATE, self._layout, "s16"
        self._encoder.bit_rate = 64000 if channels == 2 else 32000
        self._pts = 0
        self._pcm = bytearray()
        self._streams: dict[int, tuple[soxr.ResampleStream, int]] = {}
        self._ends: list[tuple[int, int]] = []        # (byte position in everything queued, stream id)
        self._queued = self._sent = 0
        self.pending: set[int] = set()
        self.bed_sid = None
        self._bed = bytearray()
        self._bed_primed = False
        self._bed_share = 0.
        self._duck = 1.0

    def start(self, stream_id: int, rate: int, channels: int = 1) -> None:
        self._streams[stream_id] = (soxr.ResampleStream(rate, RATE, self.channels, dtype="int16"), channels)
        self.pending.add(stream_id)

    def chunk(self, stream_id: int, data: bytes) -> None:
        entry = self._streams.get(stream_id)
        if entry is None:
            return
        samples = np.frombuffer(data[:len(data) // 2 * 2], dtype=np.int16)
        samples = samples.reshape(-1, entry[1])
        if entry[1] > self.channels:
            samples = samples.mean(axis=1, keepdims=True).astype(np.int16)
        elif entry[1] < self.channels:
            samples = np.repeat(samples, self.channels, axis=1)
        pcm = entry[0].resample_chunk(samples).tobytes()
        if stream_id == self.bed_sid:
            self._bed.extend(pcm)
            # Drop old ambience instead of playing it late after a stall.
            if len(self._bed) > 16 * self._frame_bytes:
                del self._bed[:(len(self._bed) // self._frame_bytes - 6) * self._frame_bytes]
        else:
            self._queue(pcm)

    def start_bed(self, sid, rate, channels, share):
        if self.bed_sid is not None:
            self._streams.pop(self.bed_sid, None)
        self._bed.clear()
        self._bed_primed = False
        self._bed_share = share
        self._duck = 1.
        self.start(sid, rate, channels)
        self.pending.discard(sid)
        self.bed_sid = sid

    def end_bed(self, sid):
        resample, _ = self._streams.pop(sid)
        self._bed.extend(resample.resample_chunk(np.empty((0, self.channels), dtype=np.int16), last=True).tobytes())
        self.bed_sid = None
        return len(self._bed) / (RATE * self.channels * 2)

    def end(self, stream_id: int) -> None:
        entry = self._streams.pop(stream_id, None)
        if entry is None:
            return
        self._queue(entry[0].resample_chunk(np.empty((0, self.channels), dtype=np.int16), last=True).tobytes())
        self._queue(bytes(self._frame_bytes))            # push the last frame out of the encoder
        self._ends.append((self._queued, stream_id))

    def cancel(self, stream_id: int) -> None:
        """Wife stopped her (he interrupted): drop what hasn't gone out yet."""
        self._streams.pop(stream_id, None)
        self.pending.discard(stream_id)
        self._pcm.clear()
        self._queued = self._sent
        self._ends = [(self._sent, sid) for _, sid in self._ends if sid != stream_id]

    def _queue(self, pcm: bytes) -> None:
        self._pcm += pcm
        self._queued += len(pcm)

    def _encode(self, pcm: bytes) -> None:
        frame = av.AudioFrame.from_ndarray(np.frombuffer(pcm, dtype=np.int16).reshape(1, -1), format="s16",
                                           layout=self._layout)
        frame.sample_rate, frame.pts = RATE, self._pts
        self._pts += FRAME
        for packet in self._encoder.encode(frame):
            self._send(bytes(packet))

    async def run(self) -> None:
        clock = time.monotonic()
        size = self._frame_bytes
        while True:
            whole = len(self._pcm) >= size
            speaking = whole or bool(self._pcm and not self.pending)
            if len(self._bed) >= 5 * size:
                self._bed_primed = True
            bed = bool(self._bed) and (self._bed_primed or self.bed_sid is None)
            if speaking or bed:
                pcm = bytes(self._pcm[:size]) if speaking else b""
                del self._pcm[:len(pcm)]
                self._sent += len(pcm)
                pcm = pcm.ljust(size, b"\0")
                if bed:
                    # Speech and ambience are limited at the source. Reserve their shares again when summing.
                    background = bytes(self._bed[:size]).ljust(size, b"\0")
                    del self._bed[:size]
                    target = .22 if speaking else 1.
                    step = .02 / (.16 if speaking else 1.05)
                    end = min(self._duck + step, max(self._duck - step, target))
                    ramp = np.linspace(self._duck, end, FRAME, dtype=np.float32)[:, None]
                    self._duck = end
                    voice = np.frombuffer(pcm, dtype="<i2").reshape(-1, self.channels)
                    quiet = np.frombuffer(background, dtype="<i2").reshape(-1, self.channels)
                    mixed = voice * (1. - self._bed_share) + quiet * ramp
                    pcm = np.clip(mixed, -32768, 32767).astype("<i2").tobytes()
                self._encode(pcm)
                while self._ends and self._ends[0][0] <= self._sent:
                    sid = self._ends.pop(0)[1]
                    asyncio.get_running_loop().call_later(TAIL, self._finished, sid)
                clock = max(clock + FRAME / RATE, time.monotonic() - 0.06)   # catch up at most 60 ms
                await asyncio.sleep(max(0.0, clock - time.monotonic()))
            else:
                clock = time.monotonic()
                await asyncio.sleep(0.005)

    def _finished(self, stream_id: int) -> None:
        if stream_id in self.pending:
            self.pending.discard(stream_id)
            self._played(stream_id)
