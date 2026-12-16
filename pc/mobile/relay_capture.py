"""通过 WASAPI 镜像选定的播放设备。独立进程隔离阻塞读取和 Qt 的 COM 上下文。"""
from __future__ import annotations

import asyncio
import json
import subprocess
import sys

import numpy as np

RATE, FRAME, BYTES = 48000, 480, 1920
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
COMMAND = (sys.executable, "-X", "utf8", "-u", __file__)


def endpoints():
    try:
        result = subprocess.run(COMMAND, capture_output=True, check=True, timeout=5, creationflags=NO_WINDOW)
        return json.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError):
        return []


def _mirror(devices, endpoint, output):
    device = next((d for d in devices if d.isloopback and d.id == endpoint), None)
    if device is None:
        raise OSError("找不到选中的播放设备")
    with device.recorder(samplerate=RATE, channels=2, blocksize=FRAME) as reader:
        output.write(b"OK")
        while True:
            block = reader.record(numframes=FRAME)
            output.write(np.clip(block * 32768, -32768, 32767).astype("<i2").tobytes())


async def capture(endpoint):
    process = await asyncio.create_subprocess_exec(*COMMAND, endpoint, stdout=asyncio.subprocess.PIPE,
        stderr=subprocess.DEVNULL, limit=BYTES * 3, creationflags=NO_WINDOW)
    try:
        if await asyncio.wait_for(process.stdout.readexactly(2), 5) != b"OK":
            raise OSError("播放设备没有回应")
    except (OSError, EOFError, asyncio.TimeoutError, asyncio.CancelledError) as exc:
        await stop(process)
        if isinstance(exc, asyncio.CancelledError):
            raise
        raise OSError("没能听到电脑的声音，请重新选择播放设备") from exc
    return process


async def stop(process):
    if process.returncode is None:
        try:
            process.kill()
        except ProcessLookupError:
            pass
    # Drain the bounded pipe so Windows can deliver process exit even on a blocked reader.
    await process.communicate()


if __name__ == "__main__":
    import soundcard

    if len(sys.argv) == 1:
        print(json.dumps([(d.id, d.name) for d in soundcard.all_speakers()]))
    else:
        _mirror(soundcard.all_microphones(include_loopback=True), sys.argv[1], sys.stdout.buffer)
