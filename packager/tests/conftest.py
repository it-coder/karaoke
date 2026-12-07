"""测试夹具：用 ffmpeg + 合成音构造一个仿 karaoke-gen 产物目录。

不依赖任何真实曲目（版权原因），而且合成音有已知基频，可以直接断言 YIN 的准确度。
"""

from __future__ import annotations

import subprocess
import wave
from pathlib import Path

import numpy as np
import pytest

SR = 44100

# (频率Hz, 起始秒, 结束秒) —— 440=A4(69)、523.25=C5(72)、349.23=F4(65)
VOCAL_NOTES = [
    (440.00, 0.5, 1.5),
    (523.25, 1.8, 2.8),
    (349.23, 3.0, 4.0),
]

LRC_TEXT = """[re:MidiCo]
[00:00.500]1:/Hel
[00:01.000]1:lo
[00:01.800]1:/A
[00:02.800]1:gain
"""

DURATION_S = 5.0


def write_tone_wav(path: Path, notes, total_s: float, sample_rate: int = SR) -> None:
    samples = np.zeros(int(total_s * sample_rate), dtype=np.float32)
    for freq, start, end in notes:
        i0, i1 = int(start * sample_rate), int(end * sample_rate)
        t = np.arange(i1 - i0) / sample_rate
        fade = np.minimum(1.0, np.minimum(t * 50.0, (t[-1] - t) * 50.0))
        samples[i0:i1] += 0.5 * np.sin(2 * np.pi * freq * t) * fade
    pcm = (np.clip(samples, -1.0, 1.0) * 32767).astype("<i2")
    with wave.open(str(path), "wb") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(sample_rate)
        handle.writeframes(pcm.tobytes())


def ffmpeg(*args: str) -> None:
    subprocess.run(["ffmpeg", "-v", "error", "-y", *args], check=True)


def to_flac(source: Path, target: Path) -> None:
    ffmpeg("-i", str(source), str(target))


def make_track(root: Path, *, with_backing: bool = False, with_original: bool = True) -> Path:
    """构造 `Artist - Title/stems/…` 布局的产物目录。"""
    track = root / "Test Artist - Test Song"
    stems = track / "stems"
    lyrics = track / "lyrics"
    stems.mkdir(parents=True)
    lyrics.mkdir()

    vocals_wav = root / "vocals.wav"
    write_tone_wav(vocals_wav, VOCAL_NOTES, DURATION_S)
    to_flac(vocals_wav, stems / "lead_vocals.flac")
    to_flac(vocals_wav, stems / "vocals_clean.flac")

    instrumental_wav = root / "instrumental.wav"
    write_tone_wav(instrumental_wav, [(220.0, 0.0, DURATION_S)], DURATION_S)
    to_flac(instrumental_wav, stems / "instrumental_clean.flac")

    if with_original:
        # `(Original)` 是成品混音（伴奏 + 人声），端侧切「原唱」播的就是它。
        # 时长必须与伴奏一致，否则 verify 会直接判 error。
        original_wav = root / "original.wav"
        write_tone_wav(
            original_wav, VOCAL_NOTES + [(220.0, 0.0, DURATION_S)], DURATION_S
        )
        ffmpeg("-i", str(original_wav), str(track / "original.wav"))

    if with_backing:
        backing_wav = root / "backing.wav"
        write_tone_wav(backing_wav, [(330.0, 0.0, DURATION_S)], DURATION_S)
        to_flac(backing_wav, stems / "instrumental_with_backing.flac")

    (lyrics / "Test Artist - Test Song (Karaoke).lrc").write_text(LRC_TEXT, encoding="utf-8")

    # karaoke-gen 会同时产出视频标题帧与（可选的）封面图。标题帧是 4K 黑底
    # 字幕卡，不该当封面（见 probe.VIDEO_FRAME_HINTS），所以两个都放。
    ffmpeg("-f", "lavfi", "-i", "color=c=0x223344:s=64x64:d=1", "-frames:v", "1",
           str(track / "title.jpg"))
    ffmpeg("-f", "lavfi", "-i", "color=c=0xcc8844:s=96x96:d=1", "-frames:v", "1",
           str(track / "cover.jpg"))

    return track


@pytest.fixture(scope="session")
def track_dir(tmp_path_factory) -> Path:
    root = tmp_path_factory.mktemp("fixture")
    return make_track(root)


@pytest.fixture(scope="session")
def track_dir_no_original(tmp_path_factory) -> Path:
    """有 lead_vocals 但没有 (Original)：原唱轨要走「伴奏 + 人声」混音兜底。"""
    root = tmp_path_factory.mktemp("fixture_no_original")
    return make_track(root, with_original=False)


@pytest.fixture(scope="session")
def track_dir_without_any_vocal(tmp_path_factory) -> Path:
    """既无 (Original) 也无人声 stem：包内不应有原唱轨。"""
    root = tmp_path_factory.mktemp("fixture_novocal")
    track = root / "Test Artist - Test Song"
    track.mkdir()
    instrumental_wav = root / "instrumental.wav"
    write_tone_wav(instrumental_wav, [(220.0, 0.0, DURATION_S)], DURATION_S)
    to_flac(instrumental_wav, track / "instrumental_clean.flac")
    (track / "Test Artist - Test Song (Karaoke).lrc").write_text(LRC_TEXT, encoding="utf-8")
    return track


@pytest.fixture(scope="session")
def track_dir_with_backing(tmp_path_factory) -> Path:
    root = tmp_path_factory.mktemp("fixture_backing")
    return make_track(root, with_backing=True)


#: 词轴对齐夹具（ADR-012）：音频从 0.5s 开始唱，但 LRC 标的是 3.5s——整整晚 3 秒，
#: 复刻真实事故「LRC 对齐的是带 3 秒倒数的 Padded 版」。
SHIFTED_NOTES = [
    (440.00, 0.5, 1.5),
    (523.25, 3.0, 4.0),
    (349.23, 5.5, 6.5),
    (440.00, 8.0, 9.0),
]
SHIFTED_LRC = """[re:MidiCo]
[00:03.500]1:/Hel
[00:04.000]1:lo
[00:06.000]1:/A
[00:07.000]1:gain
[00:08.500]1:/Third
[00:09.500]1:/line
[00:11.000]1:/End
"""


@pytest.fixture(scope="session")
def track_dir_shifted_lyrics(tmp_path_factory) -> Path:
    root = tmp_path_factory.mktemp("fixture_shifted")
    track = root / "Test Artist - Shifted Song"
    stems = track / "stems"
    lyrics = track / "lyrics"
    stems.mkdir(parents=True)
    lyrics.mkdir()

    vocals_wav = root / "vocals.wav"
    write_tone_wav(vocals_wav, SHIFTED_NOTES, 12.0)
    to_flac(vocals_wav, stems / "lead_vocals.flac")

    instrumental_wav = root / "instrumental.wav"
    write_tone_wav(instrumental_wav, [(220.0, 0.0, 12.0)], 12.0)
    to_flac(instrumental_wav, stems / "instrumental_clean.flac")

    (lyrics / "Test Artist - Shifted Song (Karaoke).lrc").write_text(
        SHIFTED_LRC, encoding="utf-8"
    )
    return track


# 上游本地 CLI 的真实命名（取自 `夏婉安 - 退出` 实际产物）。三个易踩的点：
# 1. `+BV` = 带伴唱，不是 clean；
# 2. `(Padded)` 版比原始长 3 秒（片头留白），选中就整首错位；
# 3. 根目录可能残留上一轮的旧 .lrc，内容与 lyrics/ 完全不同。
UPSTREAM_LRC = """[re:MidiCo]
[00:00.100]1:/3... 2... 1...
[00:03.000]1:/作 词 
[00:06.000]1:林佳凝
[00:17.860]1:/从 
[00:18.220]1:靠 
[00:18.720]1:近
"""

STALE_LRC = """[re:MidiCo]
[00:00.000]1:/作 
[00:05.960]1:词 
[00:10.500]1:李 
"""


@pytest.fixture(scope="session")
def track_dir_upstream(tmp_path_factory) -> Path:
    root = tmp_path_factory.mktemp("fixture_upstream")
    track = root / "Test Artist - Test Song"
    stems = track / "stems"
    lyrics = track / "lyrics"
    stems.mkdir(parents=True)
    lyrics.mkdir()

    base = "Test Artist - Test Song"
    vocals_wav = root / "vocals.wav"
    write_tone_wav(vocals_wav, VOCAL_NOTES, DURATION_S)

    instrumental_wav = root / "instrumental.wav"
    write_tone_wav(instrumental_wav, [(220.0, 0.0, DURATION_S)], DURATION_S)
    to_flac(instrumental_wav, track / f"{base} (Instrumental model_bs_roformer_sdr_12.9).flac")

    backing_wav = root / "backing.wav"
    write_tone_wav(backing_wav, [(330.0, 0.0, DURATION_S)], DURATION_S)
    to_flac(backing_wav, track / f"{base} (Instrumental +BV mel_band_karaoke_sdr_10.1).flac")
    # 片头补齐 3 秒，模拟上游 (Padded)
    padded_wav = root / "padded.wav"
    write_tone_wav(padded_wav, [(330.0, 0.0, DURATION_S + 3.0)], DURATION_S + 3.0)
    to_flac(
        padded_wav,
        track / f"{base} (Instrumental +BV mel_band_karaoke_sdr_10.1) (Padded).flac",
    )

    to_flac(vocals_wav, stems / f"{base} (Lead Vocals mel_band_karaoke_sdr_10.1).flac")
    to_flac(vocals_wav, stems / f"{base} (Backing Vocals mel_band_karaoke_sdr_10.1).flac")

    # 原唱轨：`(Original)` 同时存在 wav 与 mp3，打包器应优先取无损源；
    # `(With Vocals).m4a` 是上游导出视频时顺带产生的容器，必须被排除。
    original_wav = root / "original.wav"
    write_tone_wav(
        original_wav, VOCAL_NOTES + [(220.0, 0.0, DURATION_S)], DURATION_S
    )
    ffmpeg("-i", str(original_wav), str(track / f"{base} (Original).wav"))
    ffmpeg("-i", str(original_wav), str(track / f"{base} (Original).mp3"))
    ffmpeg(
        "-i", str(original_wav), "-c:a", "aac", "-b:a", "128k",
        str(track / f"{base} (With Vocals).m4a"),
    )

    (lyrics / f"{base} (Karaoke).lrc").write_text(UPSTREAM_LRC, encoding="utf-8")
    (track / f"{base} (Karaoke).lrc").write_text(STALE_LRC, encoding="utf-8")

    ffmpeg("-f", "lavfi", "-i", "color=c=0x223344:s=64x64:d=1", "-frames:v", "1",
           str(track / f"{base} (Title).jpg"))
    ffmpeg("-f", "lavfi", "-i", "color=c=0x112233:s=64x64:d=1", "-frames:v", "1",
           str(track / f"{base} (End).jpg"))

    return track


@pytest.fixture(scope="session")
def track_dir_embedded_cover(tmp_path_factory) -> Path:
    """目录里只有视频标题帧，真封面藏在 `(Original).mp3` 的内嵌 APIC 里。

    复刻真实事故：`泡沫` 的 `(Title).jpg` 是 4K 黑底字幕卡，渲染时字体缺字，
    两个字全是方框；而 `泡沫.flac` 里嵌着 500×500 的正版专辑图。打包器当时
    只看目录里的图片，于是把方框图打进了包。
    """
    root = tmp_path_factory.mktemp("fixture_embedded_cover")
    track = root / "Test Artist - Test Song"
    stems = track / "stems"
    stems.mkdir(parents=True)

    vocals_wav = root / "vocals.wav"
    write_tone_wav(vocals_wav, VOCAL_NOTES, DURATION_S)
    to_flac(vocals_wav, stems / "lead_vocals.flac")

    instrumental_wav = root / "instrumental.wav"
    write_tone_wav(instrumental_wav, [(220.0, 0.0, DURATION_S)], DURATION_S)
    to_flac(instrumental_wav, stems / "instrumental_clean.flac")

    (track / "Test Artist - Test Song (Karaoke).lrc").write_text(
        LRC_TEXT, encoding="utf-8"
    )

    # 视频标题帧：不该被当封面。
    ffmpeg("-f", "lavfi", "-i", "color=c=0x223344:s=64x64:d=1", "-frames:v", "1",
           str(track / "Test Artist - Test Song (Title).jpg"))

    # (Original).mp3 内嵌 300×300 封面（ID3v2 APIC）。
    ffmpeg(
        "-f", "lavfi", "-i", f"sine=frequency=440:duration={DURATION_S}",
        "-f", "lavfi", "-i", "color=c=0xcc3355:s=300x300:d=1",
        "-map", "0:a", "-map", "1:v", "-frames:v", "1",
        "-c:a", "libmp3lame", "-c:v", "mjpeg", "-id3v2_version", "3",
        str(track / "Test Artist - Test Song (Original).mp3"),
    )
    return track
