#!/usr/bin/env python3
"""生成一份用于开发联调的样例 song.kpkg。

注意：**这不是 ADR-008 要决定的生产级打包器**。它只产出结构合法的测试包，
用来验证端侧解析、逐字高亮、评分链路是否跑通，音频是程序合成的正弦和弦，
歌词是占位文本，不涉及任何真实音源。

用法：
    python3 scripts/make_sample_kpkg.py            # 输出 dist/sample-001.kpkg
    python3 scripts/make_sample_kpkg.py -o /tmp/x.kpkg
"""

from __future__ import annotations

import argparse
import json
import math
import shutil
import struct
import subprocess
import tempfile
import wave
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

SAMPLE_RATE = 44100
DURATION_MS = 20000
LINE_GAP_MS = 800
WORD_MS = 600

# (整行文本, 该行每个词的音高 midi)
LINES = [
    ("小河淌水清又清", [60, 62, 64, 62]),
    ("月亮出来亮汪汪", [64, 65, 67, 65]),
    ("想起我的阿哥在深山", [62, 64, 65, 67, 65, 64, 62, 60]),
    ("一阵清风吹上坡", [60, 62, 64, 65]),
    ("歌声飘过山岗", [65, 64, 62, 60]),
]


def build_timeline() -> tuple[dict, dict]:
    lines: list[dict] = []
    notes: list[dict] = []

    cursor = LINE_GAP_MS
    for text, pitches in LINES:
        # 按字符均分到 4（或实际音高数）个词上
        chars = list(text)
        n = len(pitches)
        # 把字符尽量均匀分成 n 段
        chunks: list[str] = []
        for i in range(n):
            start = round(i * len(chars) / n)
            end = round((i + 1) * len(chars) / n)
            chunks.append("".join(chars[start:end]))

        words = []
        for i, (chunk, midi) in enumerate(zip(chunks, pitches)):
            w_start = cursor + i * WORD_MS
            w_end = w_start + WORD_MS
            words.append({"start_ms": w_start, "end_ms": w_end, "text": chunk})
            notes.append(
                {
                    "start_ms": w_start,
                    "end_ms": w_end,
                    "midi": midi,
                    "confidence": 0.9,
                }
            )

        lines.append(
            {
                "start_ms": words[0]["start_ms"],
                "end_ms": words[-1]["end_ms"],
                "text": text,
                "words": words,
            }
        )
        cursor = words[-1]["end_ms"] + LINE_GAP_MS

    return {"lines": lines}, {"notes": notes}


def write_wav(path: Path) -> None:
    """合成一段柔和的伴奏：每 2.5 秒换一个和弦，带缓慢颤音。"""
    chords = [
        (220.00, 277.18, 329.63),  # A 大三和弦
        (196.00, 246.94, 293.66),  # G
        (174.61, 220.00, 261.63),  # F
        (196.00, 246.94, 293.66),  # G
    ]
    total = SAMPLE_RATE * DURATION_MS // 1000
    per_chord = total // len(chords)

    with wave.open(str(path), "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(SAMPLE_RATE)
        frames = bytearray()
        for i in range(total):
            chord = chords[min(i // per_chord, len(chords) - 1)]
            t = i / SAMPLE_RATE
            env = 0.25 * (0.85 + 0.15 * math.sin(2 * math.pi * 0.7 * t))
            s = sum(math.sin(2 * math.pi * f * t) for f in chord) / len(chord)
            frames += struct.pack("<h", int(max(-1.0, min(1.0, s * env)) * 32767))
        wav.writeframes(bytes(frames))


def transpose_to_flac(wav_path: Path, flac_path: Path) -> bool:
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        return False
    result = subprocess.run(
        [ffmpeg, "-y", "-loglevel", "error", "-i", str(wav_path), str(flac_path)],
        capture_output=True,
    )
    return result.returncode == 0 and flac_path.exists()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("-o", "--output", default=str(ROOT / "dist" / "sample-001.kpkg"))
    args = parser.parse_args()

    out = Path(args.output)
    out.parent.mkdir(parents=True, exist_ok=True)

    timeline, pitch = build_timeline()
    audio_name = "instrumental.flac"

    with tempfile.TemporaryDirectory() as tmp:
        tmpdir = Path(tmp)
        wav_path = tmpdir / "instrumental.wav"
        flac_path = tmpdir / audio_name
        write_wav(wav_path)
        if not transpose_to_flac(wav_path, flac_path):
            # 没有 ffmpeg 时退化为 WAV，manifest 同步改名，端侧仍可打开（播放取决于解码器）。
            audio_name = "instrumental.wav"
            flac_path = wav_path

        manifest = {
            "schema_version": 1,
            "song_id": "sample-001",
            "title": "样例曲目（合成伴奏）",
            "artist": "karaoke dev fixture",
            "duration_ms": DURATION_MS,
            "files": {
                "accompaniment": audio_name,
                "lyrics": "timeline.json",
                "pitch": "pitch.json",
            },
        }

        with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("manifest.json", json.dumps(manifest, ensure_ascii=False, indent=2))
            zf.writestr("timeline.json", json.dumps(timeline, ensure_ascii=False, indent=2))
            zf.writestr("pitch.json", json.dumps(pitch, ensure_ascii=False, indent=2))
            zf.write(flac_path, audio_name)

    size = out.stat().st_size
    print(f"已生成 {out}（{size / 1024:.0f} KB，{len(timeline['lines'])} 行歌词，"
          f"{len(pitch['notes'])} 个音符，音频 {audio_name}）")


if __name__ == "__main__":
    main()
