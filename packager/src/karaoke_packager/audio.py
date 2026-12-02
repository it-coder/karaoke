"""ffmpeg / ffprobe 薄封装。

打包器不自带音频解码库，统一走 ffmpeg：

- 伴奏只做字节级拷贝（不转码）；
- 人声 stem 解码为单声道 float32 供音高分析；
- 原唱轨（导唱）转成 AAC/m4a，采样率跟随伴奏，保证切轨时解码器不用重配。
"""

from __future__ import annotations

import json
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path

import numpy as np


class AudioToolError(RuntimeError):
    """ffmpeg / ffprobe 不可用或执行失败。"""


def _binary(name: str) -> str:
    path = shutil.which(name)
    if not path:
        raise AudioToolError(
            f"找不到 {name}。打包器依赖 ffmpeg 解码音频，请先安装 ffmpeg 并确保在 PATH 中。"
        )
    return path


def probe_duration_ms(path: Path) -> int:
    """读取媒体时长（毫秒）。"""
    cmd = [
        _binary("ffprobe"),
        "-v",
        "error",
        "-show_entries",
        "format=duration",
        "-of",
        "json",
        str(path),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise AudioToolError(f"ffprobe 读取时长失败：{path}\n{proc.stderr.strip()}")
    try:
        seconds = float(json.loads(proc.stdout)["format"]["duration"])
    except (KeyError, ValueError, json.JSONDecodeError) as exc:
        raise AudioToolError(f"ffprobe 输出无法解析：{proc.stdout[:200]}") from exc
    return int(round(seconds * 1000))


def decode_mono(path: Path, sample_rate: int = 16000) -> np.ndarray:

    """解码为单声道 float32，范围 [-1, 1]。"""
    cmd = [
        _binary("ffmpeg"),
        "-v",
        "error",
        "-nostdin",
        "-i",
        str(path),
        "-vn",
        "-f",
        "f32le",
        "-ac",
        "1",
        "-ar",
        str(sample_rate),
        "-",
    ]
    proc = subprocess.run(cmd, capture_output=True)
    if proc.returncode != 0:
        detail = proc.stderr.decode("utf-8", "replace").strip()
        raise AudioToolError(f"ffmpeg 解码失败：{path}\n{detail}")
    return np.frombuffer(proc.stdout, dtype=np.float32)


# ---- 格式探测与转码 -------------------------------------------------------


@dataclass(frozen=True)
class AudioFormat:
    duration_ms: int
    sample_rate: int
    channels: int


def probe_audio_format(path: Path) -> AudioFormat:
    """读取第一条音轨的时长 / 采样率 / 声道数。"""
    cmd = [
        _binary("ffprobe"),
        "-v",
        "error",
        "-select_streams",
        "a:0",
        "-show_entries",
        "stream=sample_rate,channels:format=duration",
        "-of",
        "json",
        str(path),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise AudioToolError(f"ffprobe 读取音频信息失败：{path}\n{proc.stderr.strip()}")
    try:
        payload = json.loads(proc.stdout)
        stream = (payload.get("streams") or [{}])[0]
        seconds = float(payload["format"]["duration"])
        sample_rate = int(stream["sample_rate"])
        channels = int(stream["channels"])
    except (KeyError, IndexError, TypeError, ValueError, json.JSONDecodeError) as exc:
        raise AudioToolError(f"ffprobe 输出缺少音轨信息：{path}") from exc
    return AudioFormat(
        duration_ms=int(round(seconds * 1000)),
        sample_rate=sample_rate,
        channels=channels,
    )


def transcode_aac(
    source: Path,
    target: Path,
    *,
    sample_rate: int,
    bitrate: str = "192k",
    mix_with: Path | None = None,
) -> None:
    """转成 AAC/m4a。

    `mix_with` 非空时与 `source` 混合（原唱轨的兜底方案：伴奏 + lead_vocals）。
    混音用 `normalize=0`，否则 amix 会把每路音量各压一半，"原唱"听起来比伴奏还轻。
    """
    cmd = [_binary("ffmpeg"), "-v", "error", "-y", "-nostdin", "-i", str(source)]
    if mix_with is not None:
        cmd += ["-i", str(mix_with)]
        cmd += [
            "-filter_complex",
            "[0:a][1:a]amix=inputs=2:duration=first:normalize=0[a]",
            "-map",
            "[a]",
        ]
    cmd += [
        "-vn",
        "-c:a",
        "aac",
        "-b:a",
        bitrate,
        "-ar",
        str(sample_rate),
        "-ac",
        "2",
        "-movflags",
        "+faststart",
        str(target),
    ]
    proc = subprocess.run(cmd, capture_output=True)
    if proc.returncode != 0:
        detail = proc.stderr.decode("utf-8", "replace").strip()
        raise AudioToolError(f"ffmpeg 转码失败：{source} → {target}\n{detail}")

