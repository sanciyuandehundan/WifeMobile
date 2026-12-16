"""Opus both ways without a phone: her speech is paced in real time and reported played; his frames decode."""
import asyncio
import io
import time
import wave

import av
import numpy as np

from mobile.her import Her, _TurnVoice
from mobile.voice import MIC_FRAME_BYTES, MicIn, VoiceOut, encode_her, her_recording, unpack


def tone(rate, seconds):
    t = np.arange(int(rate * seconds)) / rate
    return (np.sin(2 * np.pi * 440 * t) * 8000).astype(np.int16).tobytes()


async def test_her_speech_goes_out_in_real_time_and_is_reported_played():
    frames, played = [], []
    out = VoiceOut(lambda frame: frames.append((time.monotonic(), frame)), played.append)
    runner = asyncio.create_task(out.run())
    out.start(7, 32000)
    pcm = tone(32000, 0.5)
    for i in range(0, len(pcm), 3200):                   # Wife sends 50 ms pieces
        out.chunk(7, pcm[i:i + 3200])
    out.end(7)
    await asyncio.sleep(1.0)
    runner.cancel()
    spread = frames[-1][0] - frames[0][0]
    assert 25 <= len(frames) <= 28 and 0.45 <= spread <= 0.6         # ~0.52 s of audio, not sent all at once
    assert played == [7] and not out.pending
    decoder = av.CodecContext.create("libopus", "r")
    decoder.sample_rate, decoder.layout = 48000, "mono"
    samples = sum(f.samples for _, data in frames for f in decoder.decode(av.Packet(data)))
    assert samples >= 0.5 * 48000


async def test_an_interrupted_sentence_stops_and_is_not_reported():
    frames, played = [], []
    out = VoiceOut(frames.append, played.append)
    runner = asyncio.create_task(out.run())
    out.start(1, 24000)
    out.chunk(1, tone(24000, 2))
    await asyncio.sleep(0.2)
    out.cancel(1)
    sent = len(frames)
    await asyncio.sleep(0.3)
    runner.cancel()
    assert len(frames) <= sent + 1 and played == []


def test_his_frames_decode_to_16_khz_and_lost_ones_become_silence():
    encoder = av.CodecContext.create("libopus", "w")
    encoder.sample_rate, encoder.layout, encoder.format, encoder.bit_rate = 16000, "mono", "s16", 24000
    pcm = np.frombuffer(tone(16000, 0.2), dtype=np.int16)
    packets = []
    for i in range(0, len(pcm), 320):
        frame = av.AudioFrame.from_ndarray(pcm[i:i + 320].reshape(1, -1), format="s16", layout="mono")
        frame.sample_rate, frame.pts = 16000, i
        packets += [bytes(p) for p in encoder.encode(frame)]
    mic = MicIn()
    heard = [mic.frame(seq, data) for seq, data in enumerate(packets[:4])]
    heard.append(mic.frame(6, packets[6]))               # frames 4 and 5 were lost on the way
    assert heard[-1][:2 * MIC_FRAME_BYTES] == bytes(2 * MIC_FRAME_BYTES)
    assert mic.frame(2, packets[2]) == b""               # a late frame is dropped
    assert sum(map(len, heard)) >= 5 * MIC_FRAME_BYTES


def _decode_stereo_opus(encoded: str) -> np.ndarray:
    decoder = av.CodecContext.create("libopus", "r")
    decoder.sample_rate, decoder.layout = 48000, "stereo"
    resampler = av.AudioResampler(format="s16", layout="stereo", rate=48000)
    chunks = []
    for packet in unpack(encoded):
        for frame in decoder.decode(av.Packet(packet)):
            for out in resampler.resample(frame):
                chunks.append(out.to_ndarray().reshape(-1, 2))
    return np.concatenate(chunks, axis=0)


def _stereo_wav(stereo: np.ndarray, rate: int) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as out:
        out.setnchannels(2)
        out.setsampwidth(2)
        out.setframerate(rate)
        out.writeframes(stereo.astype(np.int16).tobytes())
    return buf.getvalue()


def _rms(channel: np.ndarray) -> float:
    return float(np.sqrt(np.mean(channel.astype(np.float64) ** 2)))


def test_her_recording_and_encode_her_preserve_binaural_stereo():
    rate, seconds = 44100, 0.5
    t = np.arange(int(rate * seconds)) / rate
    sine = (np.sin(2 * np.pi * 440 * t) * 12000).astype(np.int16)

    # 左耳 440 Hz 正弦波、右耳静音：经 her_recording (44.1 kHz 2ch WAV) 编解码后左耳能量远大于右耳
    left_only = np.zeros((len(sine), 2), dtype=np.int16)
    left_only[:, 0] = sine
    encoded_wav, ms_wav = her_recording(_stereo_wav(left_only, rate))
    decoded_wav = _decode_stereo_opus(encoded_wav)
    assert 480 <= ms_wav <= 520
    assert _rms(decoded_wav[:, 0]) > 4000
    assert _rms(decoded_wav[:, 0]) > 20 * max(_rms(decoded_wav[:, 1]), 1.0)

    # 反向：右耳 440 Hz 正弦波、左耳静音：经 encode_her (交错 1D PCM) 编解码后右耳能量远大于左耳
    right_only = np.zeros((len(sine), 2), dtype=np.int16)
    right_only[:, 1] = sine
    encoded_pcm, ms_pcm = encode_her(right_only.reshape(-1), rate, channels=2)
    decoded_pcm = _decode_stereo_opus(encoded_pcm)
    assert 480 <= ms_pcm <= 520
    assert _rms(decoded_pcm[:, 1]) > 4000
    assert _rms(decoded_pcm[:, 1]) > 20 * max(_rms(decoded_pcm[:, 0]), 1.0)


def test_encode_her_mono_remains_balanced_stereo():
    mono = np.frombuffer(tone(24000, 0.4), dtype=np.int16)
    encoded, ms = encode_her(mono, 24000, channels=1)
    decoded = _decode_stereo_opus(encoded)
    assert 380 <= ms <= 420
    left_rms, right_rms = _rms(decoded[:, 0]), _rms(decoded[:, 1])
    assert left_rms > 3000 and right_rms > 3000
    assert abs(left_rms - right_rms) / max(left_rms, right_rms) < 0.05


def test_append_turn_pcm_keeps_stereo_across_sample_rates():
    t1 = np.arange(int(44100 * 0.25)) / 44100
    part1 = np.zeros((len(t1), 2), dtype=np.int16)
    part1[:, 0] = (np.sin(2 * np.pi * 440 * t1) * 12000).astype(np.int16)

    t2 = np.arange(int(48000 * 0.25)) / 48000
    part2 = np.zeros((len(t2), 2), dtype=np.int16)
    part2[:, 0] = (np.sin(2 * np.pi * 440 * t2) * 12000).astype(np.int16)

    entry = _TurnVoice(item=None, phones=[])
    Her._append_turn_pcm(entry, part1.tobytes(), 44100, 2)
    Her._append_turn_pcm(entry, part2.tobytes(), 48000, 2)
    assert entry.channels == 2 and entry.rate == 44100
    encoded, ms = encode_her(np.frombuffer(bytes(entry.pcm), dtype=np.int16), entry.rate, entry.channels)
    decoded = _decode_stereo_opus(encoded)
    assert 480 <= ms <= 520
    assert _rms(decoded[:, 0]) > 4000
    assert _rms(decoded[:, 0]) > 20 * max(_rms(decoded[:, 1]), 1.0)
