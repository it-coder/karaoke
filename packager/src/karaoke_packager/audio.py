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



# ---- 封面 ----------------------------------------------------------------

#: 封面入库前的边长上限。列表缩略图只有 44px，640 已经够任何界面用；
#: 真实专辑图常见 500~1500px，而 karaoke-gen 的视频帧是 3840×2160。
COVER_MAX_SIZE = 640


def _cover_scale(max_size: int) -> str:
    """等比缩到不超过 [max_size] 的滤镜表达式。

    必须显式取 `min(max_size, 原尺寸)`：`scale=640:640` 对 300×300 的源图
    会**放大**到 640，白白多占几十 KB，图还更糊。
    """
    return (
        f"scale=w='min({max_size},iw)':h='min({max_size},ih)'"
        ":force_original_aspect_ratio=decrease"
    )


def has_embedded_cover(path: Path) -> bool:
    """音频里是否带内嵌封面（ID3 APIC / FLAC PICTURE / MP4 covr）。

    只探测不解码：调用方要在一堆音频里挑一个带封面的，先问比先抽便宜得多。
    探测失败（文件损坏、ffprobe 不认识）一律当"没有"，不该让探测中断打包。
    """
    cmd = [
        _binary("ffprobe"),
        "-v",
        "error",
        "-select_streams",
        "v",
        "-show_entries",
        "stream_disposition=attached_pic",
        "-of",
        "json",
        str(path),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        return False
    try:
        streams = json.loads(proc.stdout).get("streams") or []
    except (ValueError, AttributeError):
        return False
    return any(
        (stream.get("disposition") or {}).get("attached_pic") == 1
        for stream in streams
    )


def extract_embedded_cover(
    path: Path, target: Path, max_size: int = COVER_MAX_SIZE
) -> bool:
    """把音频内嵌封面抽成 JPEG 并缩到 [max_size]。

    返回是否成功。封面是可选件：抽不出来就返回 False，调用方继续走
    "没有封面"的分支，不能因此让整首歌打包失败。
    """
    if not has_embedded_cover(path):
        return False
    cmd = [
        _binary("ffmpeg"),
        "-v",
        "error",
        "-y",
        "-nostdin",
        "-i",
        str(path),
        "-map",
        "0:v:0",
        "-frames:v",
        "1",
        "-vf",
        _cover_scale(max_size),
        "-q:v",
        "3",
        str(target),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0 or not target.is_file() or target.stat().st_size == 0:
        return False
    return True


def downscale_cover(
    source: Path, target: Path, max_size: int = COVER_MAX_SIZE
) -> bool:
    """把一张图片转成 [max_size] 以内的 JPEG。

    封面来源不受控（用户 `--cover` 可能给 4K PNG），统一转码有两个理由：
    列表缩略图只有 44px，4K 原图进包白占 100~250KB；PNG 封面动辄 1MB。
    """
    cmd = [
        _binary("ffmpeg"),
        "-v",
        "error",
        "-y",
        "-nostdin",
        "-i",
        str(source),
        "-frames:v",
        "1",
        "-vf",
        _cover_scale(max_size),
        "-q:v",
        "3",
        str(target),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0 or not target.is_file() or target.stat().st_size == 0:
        return False
    return True
