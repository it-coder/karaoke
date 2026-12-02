#!/usr/bin/env python3
"""生成一个仿 karaoke-gen 云端 job 布局的测试曲目目录，用于手工联调打包器。

产出结构（与 `backend/services/fake_workers` 的约定一致）：

```
<job_dir>/
├── stems/instrumental_clean.flac
├── stems/instrumental_with_backing.flac
├── stems/lead_vocals.flac
├── stems/vocals_clean.flac
├── lyrics/<Artist> - <Title> (Karaoke).lrc
└── title.jpg
```

音频全部为程序合成的正弦音（无版权问题），但保留了真实产物的**命名与目录结构**，
以及「长间奏」这种会触发时间轴尾长裁剪的边界情况。

用法：
    python3 packager/scripts/make_fixture_job.py -o /tmp/kjob
"""

from __future__ import annotations

import argparse
import math
import shutil
import subprocess
import tempfile
import wave
from pathlib import Path

ARTIST = "Demo Artist"
TITLE = "Demo Song"
SAMPLE_RATE = 44100
DURATION_S = 12.0

# (频率Hz, 起始秒, 结束秒)：C4 / E4 / G4，4–8s 是纯伴奏间奏，之后 A4 / C5
MELODY = [
    (261.63, 2.0, 3.0),
    (329.63, 3.1, 4.0),
    (392.00, 4.1, 5.0),
    (440.00, 8.0, 9.0),
    (523.25, 9.1, 10.0),
]

LRC = """[re:MidiCo]
[00:02.000]1:/Hel
[00:02.500]1:lo
[00:03.100]1:/Ev
[00:03.500]1:ery
[00:04.100]1:/One
[00:08.000]1:/Af
[00:09.100]1:/ter
[00:09.500]1:glow
"""


def write_wav(path: Path, notes, total_s: float, extras=()) -> None:
    total = int(total_s * SAMPLE_RATE)
    buffer = [0.0] * total
    for freq, start, end in list(notes) + list(extras):
        i0, i1 = int(start * SAMPLE_RATE), int(end * SAMPLE_RATE)
        for index in range(i0, i1):
            t = (index - i0) / SAMPLE_RATE
            fade = min(1.0, t * 50.0, ((i1 - i0) / SAMPLE_RATE - t) * 50.0)
            buffer[index] += 0.4 * math.sin(2 * math.pi * freq * t) * max(fade, 0.0)
    frames = bytearray()
    for value in buffer:
        frames += int(max(-1.0, min(1.0, value)) * 32767).to_bytes(2, "little", signed=True)
    with wave.open(str(path), "wb") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(SAMPLE_RATE)
        handle.writeframes(bytes(frames))


def to_flac(source: Path, target: Path) -> None:
    if shutil.which("ffmpeg") is None:
        raise SystemExit("需要 ffmpeg")
    subprocess.run(
        ["ffmpeg", "-v", "error", "-y", "-i", str(source), str(target)], check=True
    )


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("-o", "--output", default="/tmp/karaoke_fixture_job")
    args = parser.parse_args()

    job = Path(args.output).expanduser().resolve() / "jobs" / "demo-001"
    stems = job / "stems"
    lyrics = job / "lyrics"
    stems.mkdir(parents=True, exist_ok=True)
    lyrics.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory() as tmp:
        tmpdir = Path(tmp)

        write_wav(tmpdir / "instrumental.wav", [(220.0, 0.0, DURATION_S)], DURATION_S)
        to_flac(tmpdir / "instrumental.wav", stems / "instrumental_clean.flac")

        write_wav(
            tmpdir / "instrumental_backing.wav",
            [(220.0, 0.0, DURATION_S)],
            DURATION_S,
            extras=[(330.0, 4.0, 5.0)],
        )
        to_flac(tmpdir / "instrumental_backing.wav", stems / "instrumental_with_backing.flac")

        write_wav(tmpdir / "vocals.wav", MELODY, DURATION_S)
        to_flac(tmpdir / "vocals.wav", stems / "lead_vocals.flac")
        to_flac(tmpdir / "vocals.wav", stems / "vocals_clean.flac")

    (lyrics / f"{ARTIST} - {TITLE} (Karaoke).lrc").write_text(LRC, encoding="utf-8")

    subprocess.run(
        [
            "ffmpeg", "-v", "error", "-y",
            "-f", "lavfi", "-i", "color=c=0x1b2430:s=320x180:d=1",
            "-frames:v", "1", str(job / "title.jpg"),
        ],
        check=True,
    )

    print(f"已生成仿 job 目录：{job}")


if __name__ == "__main__":
    main()
