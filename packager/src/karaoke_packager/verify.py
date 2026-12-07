"""kpkg 自检：把端侧会踩的坑在打包机上先踩一遍。

检查分两级：`error` 表示包不可用，`warn` 表示可用但可疑。
"""

from __future__ import annotations

import json
import tempfile
import zipfile
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

from .align import _voiced_onsets
from .audio import AudioToolError, probe_duration_ms
from .pitch import PitchFrames

REQUIRED = ("manifest.json", "timeline.json")
#: 原唱轨与伴奏的时长容差。两条轨是切换播放的，起点必须对齐；
#: 实测 `(Original)` 与伴奏差 0.01ms，这里给 100ms 足够了。
#: 之所以卡这么死，是因为上游的 `(Padded)` 版比正常版长整整 3 秒。
VOCAL_ALIGN_TOLERANCE_MS = 100
#: 评分参考数据的帧栅格必须与端侧 `SAMPLE_INTERVAL_MS` 一致，否则整条时间轴错位。
SCORE_FRAME_MS = 20
#: 帧级音高的合法区间（MIDI×100）。人声 36–96，留足余量；0 是「未发声」。
SCORE_PITCH_RANGE = (1200, 12000)
#: 词轴对齐门槛（ADR-012）。每句句首允许往前 200ms、往后 400ms 找发声段起点。
#: 真实事故包实测：
#:   错位（晚 3000ms）→ 命中 25%（10/40 句），句首到起唱点中位 **362ms**
#:   对齐后          → 命中 70%（28/40 句），中位 **12ms**
#: 两个指标拉开 3 倍 / 30 倍，所以只在「两个都差」时报错，避免误伤
#: 「一行从长音中间开始」这类正常歌词。
ALIGN_HEAD_BEFORE_MS = 200
ALIGN_HEAD_AFTER_MS = 400
ALIGN_ERROR_SHARE = 0.40
ALIGN_ERROR_MEDIAN_MS = 150.0
ALIGN_WARN_SHARE = 0.45
ALIGN_WARN_MEDIAN_MS = 100.0
#: 封面应该是方的。视频标题帧是 16:9，缩完仍是 640×360——这是「打包器选错图」
#: 最可靠的机器可判特征（ADR-016 的事故就是这么被发现的）。给 10% 余量容忍
#: 轻微非方图的正常封面。
COVER_SQUARE_TOLERANCE = 0.10
#: 包内封面超过这个边长说明没走 `downscale_cover`（历史包或 `--cover` 转码失败兜底）。
COVER_MAX_EXPECTED = 640


def _image_size(data: bytes) -> tuple[int, int] | None:
    """读 JPEG/PNG 的宽高，不引 Pillow。

    打包器只用 ffmpeg，自检里为了读两个整数装一个图像库不值当；
    JPEG 扫到 SOF 段、PNG 读 IHDR 就够。认不出来返回 None（webp 等交给端侧）。
    """
    if data[:8] == b"\x89PNG\r\n\x1a\n" and len(data) >= 24:
        return (
            int.from_bytes(data[16:20], "big"),
            int.from_bytes(data[20:24], "big"),
        )
    if data[:2] != b"\xff\xd8":
        return None
    index = 2
    while index + 9 < len(data):
        if data[index] != 0xFF:
            return None
        marker = data[index + 1]
        # SOF0/1/2/3、5/6/7、9/10/11、13/14/15 都带宽高；C4/C8/CC 是 DHT/JPG/DAC。
        if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
            height = int.from_bytes(data[index + 5 : index + 7], "big")
            width = int.from_bytes(data[index + 7 : index + 9], "big")
            return (width, height) if width and height else None
        if marker in (0xD8, 0xD9, 0x01) or 0xD0 <= marker <= 0xD7:
            index += 2
            continue
        segment = int.from_bytes(data[index + 2 : index + 4], "big")
        if segment < 2:
            return None
        index += 2 + segment
    return None


def _check_cover(
    archive: zipfile.ZipFile, name: str, report: VerifyReport
) -> None:
    """封面「是不是专辑图」在打包期能判一部分，这里判最硬的那条：形状。"""
    try:
        data = archive.read(name)
    except KeyError:
        return
    size = _image_size(data)
    if size is None:
        report.info["cover_size"] = f"无法识别（{len(data)} B）"
        return
    width, height = size
    report.info["cover_size"] = f"{width}x{height}"
    report.info["cover_bytes"] = len(data)
    if height and abs(width / height - 1.0) > COVER_SQUARE_TOLERANCE:
        report.add_warning(
            f"封面 {width}×{height} 不是方图，多半是视频标题帧而不是专辑图（ADR-016）"
        )
    if max(width, height) > COVER_MAX_EXPECTED:
        report.add_warning(
            f"封面 {width}×{height} 超过 {COVER_MAX_EXPECTED}px，没有走缩图（历史包或转码兜底）"
        )


@dataclass
class VerifyReport:
    path: Path
    errors: list[str] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)
    info: dict = field(default_factory=dict)

    @property
    def ok(self) -> bool:
        return not self.errors

    def add_error(self, message: str) -> None:
        self.errors.append(message)

    def add_warning(self, message: str) -> None:
        self.warnings.append(message)


def _load_json(archive: zipfile.ZipFile, name: str, report: VerifyReport):
    try:
        return json.loads(archive.read(name).decode("utf-8"))
    except KeyError:
        report.add_error(f"缺少 {name}")
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        report.add_error(f"{name} 不是合法 JSON：{exc}")
    return None


def _check_score(score: dict, report: VerifyReport, duration_ms: int, timeline) -> None:
    """校验评分参考数据（ADR-011）的自洽性。

    这份数据只在打包时算得出来，一旦写错就没有第二次机会（端侧只能吞下错的
    参考曲线），所以这里把「点不开」的一致性全部前置到打包机上。
    """
    if score.get("schema_version") != 1:
        report.add_error(f"score.schema_version 应为 1，实际为 {score.get('schema_version')!r}")

    frame_ms = score.get("frame_ms")
    if frame_ms != SCORE_FRAME_MS:
        report.add_error(
            f"score.frame_ms 应为 {SCORE_FRAME_MS}，实际为 {frame_ms!r}："
            "端侧按 20ms 栅格换算帧下标，不一致会让整条参考曲线错位"
        )
    offset = score.get("frame_offset_ms")
    if not isinstance(offset, int) or offset < 0:
        report.add_error(f"score.frame_offset_ms 非负整数，实际为 {offset!r}")

    pitch = score.get("pitch") or []
    energy = score.get("energy") or []
    count = score.get("frame_count")
    if not isinstance(count, int) or count <= 0:
        report.add_error(f"score.frame_count 缺失或非正：{count!r}")
        return
    if len(pitch) != count or len(energy) != count:
        report.add_error(
            f"score 数组长度不一致：frame_count={count} pitch={len(pitch)} energy={len(energy)}"
        )
        return

    report.info["score_frames"] = count
    last_ms = (offset or 0) + (count - 1) * SCORE_FRAME_MS
    if duration_ms and abs(last_ms - duration_ms) > 1000:
        report.add_error(
            f"score 覆盖到 {last_ms}ms，与时长 {duration_ms}ms 相差超过 1s"
        )

    low, high = SCORE_PITCH_RANGE
    bad_pitch = [v for v in pitch if not isinstance(v, int) or (v != 0 and not low <= v <= high)]
    if bad_pitch:
        report.add_error(
            f"score.pitch 有 {len(bad_pitch)} 帧越界（应为 0 或 {low}–{high}），"
            f"首个为 {bad_pitch[0]!r}"
        )
    bad_energy = [v for v in energy if not isinstance(v, int) or not -96 <= v <= 0]
    if bad_energy:
        report.add_error(
            f"score.energy 有 {len(bad_energy)} 帧越界（应为 -96–0 dBFS），"
            f"首个为 {bad_energy[0]!r}"
        )

    voiced = sum(1 for v in pitch if v)
    report.info["score_voiced_ratio"] = round(voiced / count, 3)

    phrases = score.get("phrases") or []
    report.info["score_phrases"] = len(phrases)
    lines = (timeline or {}).get("lines") or []
    if lines and len(phrases) != len(lines):
        report.add_error(f"score.phrases({len(phrases)}) 与歌词行数({len(lines)}) 不一致")

    for index, phrase in enumerate(phrases):
        start, end = phrase.get("start_ms"), phrase.get("end_ms")
        if not isinstance(start, int) or not isinstance(end, int):
            report.add_error(f"score 第 {index} 个乐句缺少整型 start_ms/end_ms")
            continue
        if end <= start:
            report.add_error(f"score 第 {index} 个乐句 end({end}) <= start({start})")
        line_index = phrase.get("line_index")
        if not isinstance(line_index, int) or not 0 <= line_index < len(lines):
            report.add_error(f"score 第 {index} 个乐句的 line_index={line_index!r} 越界")
        else:
            line = lines[line_index]
            if (line.get("start_ms"), line.get("end_ms")) != (start, end):
                report.add_warning(
                    f"score 第 {index} 个乐句的行区间与 timeline 第 {line_index} 行不一致"
                )
        onset = phrase.get("onset_ms")
        if onset is not None and not 0 <= onset <= end - start:
            report.add_warning(f"score 第 {index} 个乐句 onset_ms={onset} 超出乐句范围")
        for word_index, word in enumerate(phrase.get("words") or []):
            w_start, w_end = word.get("start_ms"), word.get("end_ms")
            if not isinstance(w_start, int) or not isinstance(w_end, int):
                report.add_error(f"score 第 {index} 个乐句第 {word_index} 词缺少整型时间")
                continue
            if w_end <= w_start:
                report.add_error(
                    f"score 第 {index} 个乐句第 {word_index} 词 end({w_end}) <= start({w_start})"
                )
            if w_start < start or w_end > end:
                report.add_warning(f"score 第 {index} 个乐句第 {word_index} 词超出乐句区间")
            voiced_ms = word.get("voiced_ms")
            if isinstance(voiced_ms, int) and voiced_ms > (w_end - w_start) + 2 * SCORE_FRAME_MS:
                report.add_warning(
                    f"score 第 {index} 个乐句第 {word_index} 词 voiced_ms={voiced_ms} "
                    f"超过词长 {w_end - w_start}ms"
                )


def _check_timeline_alignment(
    pitch: list, frame_ms: int, frame_offset: int, lines: list, report: VerifyReport
) -> None:
    """检查「词轴句首是否真的有人开口」（ADR-012）。

    这是原来漏掉的那一环：`duration_ms` 和轨间时长只能证明「音频自洽」，
    证明不了「LRC 的时间零点归的是同一条音频」。真实事故里词轴整首晚 3000ms，
    所有结构检查全部通过。

    判据不能用「句首附近有没有发声帧」——人声密度约 2.4 个/秒，任意位置
    ±200ms 都能捞到帧，两个方向都是 100%，毫无分辨力。必须用**发声段起点**
    （换气后重新开口的那一帧）：对齐时句首紧贴着它，错位时窗口里一个都没有。
    真实数据实测差一个数量级：错位 7%（3/43），对齐 63%（27/43）。
    """
    starts = [int(line.get("start_ms") or 0) for line in lines]
    if not starts or not pitch:
        return
    frames = PitchFrames(
        times_ms=(frame_offset + np.arange(len(pitch)) * frame_ms).astype(np.float64),
        midi_centi=np.zeros(len(pitch), dtype=np.int32),
        energy_db=np.full(len(pitch), -96, dtype=np.int16),
        valid=np.asarray(pitch, dtype=np.int32) != 0,
    )
    onsets = _voiced_onsets(frames)
    if onsets.size == 0:
        return
    hit = 0
    dists: list[float] = []
    for start in starts:
        lo = np.searchsorted(onsets, start - ALIGN_HEAD_BEFORE_MS, side="left")
        hi = np.searchsorted(onsets, start + ALIGN_HEAD_AFTER_MS, side="right")
        if hi <= lo:
            continue
        hit += 1
        dists.append(float(onsets[lo] - start))
    share = hit / len(starts)
    median = float(np.median(dists)) if dists else float("inf")
    report.info["align_head_share"] = round(share, 3)
    if dists:
        report.info["align_head_median_ms"] = round(median, 1)
    if share < ALIGN_ERROR_SHARE and median > ALIGN_ERROR_MEDIAN_MS:
        report.add_error(
            f"词轴与音频不同源：句首只有 {share:.0%} 能找到人声起唱点"
            f"（{hit}/{len(starts)} 句），且距离中位 {median:.0f}ms。"
            "歌词的时间零点不是这条音轨，整首会平移（ADR-012）"
        )
    elif share < ALIGN_WARN_SHARE or median > ALIGN_WARN_MEDIAN_MS:
        report.add_warning(
            f"词轴句首命中率偏低（{share:.0%}，{hit}/{len(starts)} 句，"
            f"距离中位 {median:.0f}ms），建议人工抽听"
        )


def verify_kpkg(path: Path, *, check_audio: bool = True) -> VerifyReport:
    path = Path(path)
    report = VerifyReport(path=path)

    if not path.is_file():
        report.add_error(f"文件不存在：{path}")
        return report

    try:
        archive = zipfile.ZipFile(path)
    except zipfile.BadZipFile:
        report.add_error("不是合法 ZIP（端侧会直接打开失败）")
        return report

    with archive:
        names = set(archive.namelist())
        for required in REQUIRED:
            if required not in names:
                report.add_error(f"缺少 {required}")

        for name in names:
            if name.startswith("/") or ".." in Path(name).parts:
                report.add_error(f"包内路径不安全：{name}")

        manifest = _load_json(archive, "manifest.json", report)
        timeline = _load_json(archive, "timeline.json", report)
        pitch = _load_json(archive, "pitch.json", report) if "pitch.json" in names else None
        score = _load_json(archive, "score.json", report) if "score.json" in names else None

        duration_ms = 0
        if isinstance(manifest, dict):
            if manifest.get("schema_version") != 1:
                report.add_error(
                    f"schema_version 应为 1，实际为 {manifest.get('schema_version')!r}"
                )
            for key in ("song_id", "title", "duration_ms", "files"):
                if not manifest.get(key):
                    report.add_error(f"manifest 缺少 {key}")
            files = manifest.get("files") or {}
            for key in ("accompaniment", "lyrics"):
                target = files.get(key)
                if not target:
                    report.add_error(f"manifest.files 缺少 {key}")
                elif target not in names:
                    report.add_error(f"manifest 指向的 {target} 不在包内")
            for key in ("pitch", "cover", "vocal", "score"):
                target = files.get(key)
                if target and target not in names:
                    report.add_error(f"manifest 指向的 {target} 不在包内")
            if not files.get("pitch"):
                report.add_warning("无 pitch.json，端侧只能做节奏评分")
            if not files.get("score"):
                report.add_warning("无 score.json，端侧拿不到逐帧音高/能量与发声段（后续评分要用）")
            cover_name = files.get("cover")
            if cover_name and cover_name in names:
                _check_cover(archive, cover_name, report)
            duration_ms = int(manifest.get("duration_ms") or 0)
            report.info["song_id"] = manifest.get("song_id")
            report.info["title"] = manifest.get("title")
            report.info["duration_ms"] = duration_ms
            if manifest.get("lyrics_offset_ms"):
                report.info["lyrics_offset_ms"] = manifest["lyrics_offset_ms"]

        if isinstance(timeline, dict):
            lines = timeline.get("lines") or []
            if not lines:
                report.add_error("timeline.lines 为空")
            words_total = 0
            prev_line_end = -1
            for index, line in enumerate(lines):
                start, end = line.get("start_ms"), line.get("end_ms")
                if not isinstance(start, int) or not isinstance(end, int):
                    report.add_error(f"第 {index} 行缺少整型 start_ms/end_ms")
                    continue
                if end <= start:
                    report.add_error(f"第 {index} 行 end_ms({end}) <= start_ms({start})")
                if start < prev_line_end:
                    report.add_warning(f"第 {index} 行与上一行时间重叠")
                prev_line_end = max(prev_line_end, end)
                words = line.get("words") or []
                if not words:
                    report.add_warning(f"第 {index} 行没有词，端侧会退化为整行扫光")
                previous_word_end = start
                for word_index, word in enumerate(words):
                    words_total += 1
                    w_start, w_end = word.get("start_ms"), word.get("end_ms")
                    if not isinstance(w_start, int) or not isinstance(w_end, int):
                        report.add_error(f"第 {index} 行第 {word_index} 词缺少整型时间")
                        continue
                    if w_end <= w_start:
                        report.add_error(
                            f"第 {index} 行第 {word_index} 词 end({w_end}) <= start({w_start})"
                        )
                    if w_start < previous_word_end:
                        report.add_error(f"第 {index} 行第 {word_index} 词与前一词重叠")
                    if w_start < start or w_end > end:
                        report.add_warning(
                            f"第 {index} 行第 {word_index} 词超出所在行区间"
                        )
                    previous_word_end = w_end
            report.info["lines"] = len(lines)
            report.info["words"] = words_total
            if duration_ms and prev_line_end > duration_ms:
                report.add_warning(f"词轴末端 {prev_line_end}ms 超出时长 {duration_ms}ms")

        if isinstance(pitch, dict):
            notes = pitch.get("notes") or []
            previous_end = -1
            for index, note in enumerate(notes):
                start, end, midi = note.get("start_ms"), note.get("end_ms"), note.get("midi")
                if not isinstance(start, int) or not isinstance(end, int) or not isinstance(midi, int):
                    report.add_error(f"第 {index} 个音符字段类型不正确")
                    continue
                if end <= start:
                    report.add_error(f"第 {index} 个音符 end({end}) <= start({start})")
                if start < previous_end:
                    report.add_warning(f"第 {index} 个音符与上一个重叠")
                if not 0 <= midi <= 127:
                    report.add_error(f"第 {index} 个音符 midi={midi} 越界")
                if duration_ms and end > duration_ms + 1000:
                    report.add_warning(f"第 {index} 个音符超出时长")
                previous_end = end
            report.info["pitch_notes"] = len(notes)
            if not notes:
                report.add_warning("pitch.json 存在但没有音符")

        if isinstance(score, dict):
            _check_score(score, report, duration_ms, timeline)
            # 词轴-音频同源校验：需要逐帧发声标记，没有 score.json 就无从判断。
            _check_timeline_alignment(
                score.get("pitch") or [],
                int(score.get("frame_ms") or SCORE_FRAME_MS),
                int(score.get("frame_offset_ms") or 0),
                (timeline or {}).get("lines") or [],
                report,
            )

        if check_audio and isinstance(manifest, dict):
            files_map = manifest.get("files") or {}
            durations: dict[str, int] = {}
            with tempfile.TemporaryDirectory() as tmp:
                for key in ("accompaniment", "vocal"):
                    name = files_map.get(key)
                    if not name or name not in names:
                        continue
                    target = Path(tmp) / Path(name).name
                    target.write_bytes(archive.read(name))
                    try:
                        actual = probe_duration_ms(target)
                    except AudioToolError as exc:
                        report.add_warning(f"无法校验 {key} 的音频时长：{exc}")
                        continue
                    durations[key] = actual
                    if key == "accompaniment":
                        report.info["audio_duration_ms"] = actual
                        if duration_ms and abs(actual - duration_ms) > 1000:
                            report.add_error(
                                f"manifest.duration_ms({duration_ms}) 与实际音频({actual}) 相差超过 1s"
                            )

            if "accompaniment" in durations and "vocal" in durations:
                drift = abs(durations["accompaniment"] - durations["vocal"])
                report.info["vocal_duration_ms"] = durations["vocal"]
                report.info["vocal_drift_ms"] = drift
                if drift > VOCAL_ALIGN_TOLERANCE_MS:
                    report.add_error(
                        f"原唱轨({durations['vocal']}ms) 与伴奏({durations['accompaniment']}ms) "
                        f"相差 {drift}ms，超过 {VOCAL_ALIGN_TOLERANCE_MS}ms，切轨会错位"
                    )

        report.info["size_bytes"] = path.stat().st_size
        report.info["entries"] = sorted(names)

    return report


def format_report(report: VerifyReport) -> str:
    lines = [f"包：{report.path}"]
    for key, value in report.info.items():
        if key == "entries":
            continue
        lines.append(f"  {key}: {value}")
    if report.errors:
        lines.append("错误：")
        lines.extend(f"  ✗ {item}" for item in report.errors)
    if report.warnings:
        lines.append("警告：")
        lines.extend(f"  ! {item}" for item in report.warnings)
    lines.append("结论：" + ("通过" if report.ok else "不可用"))
    return "\n".join(lines)
