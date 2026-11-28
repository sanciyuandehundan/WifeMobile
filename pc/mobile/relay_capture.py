"""The WifeBody helper opens one WASAPI playback endpoint, never a microphone."""
from __future__ import annotations

import asyncio
import json
import os
import subprocess
from pathlib import Path

HELPER = Path(__file__).resolve().parents[3] / "WifeBody" / "native_audio" / "process_loopback_capture.exe"
RATE, FRAME, BYTES = 48000, 480, 1920
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def endpoints(helper=HELPER):
    if not helper.is_file():
        return []
    try:
        result = subprocess.run([str(helper), "--list-endpoints"], capture_output=True, check=True,
                                encoding="utf-8", timeout=3, creationflags=NO_WINDOW)
    except (OSError, subprocess.SubprocessError):
        return []
    return [tuple(row.split("\t", 1)) for row in result.stdout.splitlines() if "\t" in row]


async def capture(endpoint, *, helper=HELPER, exclude_pid=None):
    if not helper.is_file():
        raise OSError("缺少 WifeBody 的电脑音频采集组件")
    mode = ("--exclude-stereo", str(exclude_pid)) if exclude_pid else ("--endpoint", endpoint)
    process = await asyncio.create_subprocess_exec(str(helper), *mode, str(os.getpid()),
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE, limit=BYTES * 3, creationflags=NO_WINDOW)
    try:
        line = await asyncio.wait_for(process.stderr.readline(), 3)
        if not line.startswith(b"{") or json.loads(line) != {
                "event": "capture_ready", "sample_rate": RATE, "channels": 2}:
            raise OSError("无法采集选定的播放设备：" + line.decode(errors="replace").strip())
    except (OSError, ValueError, asyncio.TimeoutError, asyncio.CancelledError):
        await stop(process)
        raise
    return process


async def stop(process):
    if process.returncode is None:
        try:
            process.kill()
        except ProcessLookupError:
            pass
    # Drain the bounded pipe so Windows can deliver process exit even on a blocked reader.
    await process.communicate()
