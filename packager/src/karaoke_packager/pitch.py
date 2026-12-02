"""从 vocals stem 抽取参考音高，输出逐音符 MIDI（ADR-004）。

为什么用 lead_vocals 而不是 vocals_clean：后者已混入和声/伴唱，
YIN 会在两个基频之间反复跳，产生系统性偏差。
"""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

from .audio import decode_mono
from .yin import F0Track, estimate_f0

# 低于此置信度的帧不参与音符构建。
MIN_CONFIDENCE = 0.35
# 短于此长度的音符丢弃（避免把辅音、气声当成音符）。
MIN_NOTE_MS = 60
# 同音高片段之间允许的断点，短于此值合并成一个音符。
MAX_MERGE_GAP_MS = 60
# 人声合理音域，超出视为八度误判或噪声。
MIDI_MIN = 36
MIDI_MAX = 96
# 与局部中值相差超过此值（半音）就怀疑是 YIN 的八度误判。
OCTAVE_JUMP_SEMITONES = 9
# 局部中值窗口半径（帧）。20ms/帧 → ±140ms。
OCTAVE_WINDOW_FRAMES = 7
# 参考能量的下限（整数 dBFS）。低于此值一律按静音记录，
# 避免把 ffmpeg 解码的极小残差写成 -300dB 这种无意义数字。
SILENCE_DBFS = -96


def _rms_to_db(rms: np.ndarray) -> np.ndarray:
    """线性 RMS（满幅 1.0）→ 整数 dBFS，夹在 [-96, 0]。"""
    with np.errstate(divide="ignore"):
        db = 20.0 * np.log10(np.maximum(rms, 1e-6))
    return np.clip(np.rint(db), SILENCE_DBFS, 0).astype(np.int16)


@dataclass
class PitchFrames:
    """逐帧参考数据（未量化的音高曲线 + 能量），供 `score.json` 使用。

    与 `notes` 的区别：`notes` 是**量化到半音**的音符，适合做粗粒度参考与
    可视化；`midi_centi` 保留音分（≈1 音分精度，实际精度受 YIN 限制约 ±20 音分），
    才能表达滑音、颤音与「唱高了一点」。端侧要做音分级容差或颤音判定时只能靠它。
    """

    times_ms: np.ndarray
    #: MIDI × 100 的整数；0 表示该帧未发声（人声不可能落在 MIDI 0）。
    midi_centi: np.ndarray
    #: 每帧参考响度（整数 dBFS，满幅为 0，静音为 -96）。
    energy_db: np.ndarray
    #: 该帧是否被判定为「有把握的人声」。
    valid: np.ndarray

    def __len__(self) -> int:
        return len(self.times_ms)


@dataclass
class PitchExtraction:
    notes: list[dict] = field(default_factory=list)
    stats: dict = field(default_factory=dict)
    #: 逐帧结果；未做人声分析（或分析失败）时为 None。
    frames: PitchFrames | None = None


def _hz_to_midi(f0: np.ndarray) -> np.ndarray:
    with np.errstate(divide="ignore", invalid="ignore"):
        return 69.0 + 12.0 * np.log2(np.where(f0 > 0, f0, np.nan) / 440.0)


def _median_smooth(values: np.ndarray, valid: np.ndarray, radius: int = 1) -> np.ndarray:
    """只在有效帧之间做中值平滑，避免把静音补成音符。"""
    smoothed = values.copy()
    for index in np.nonzero(valid)[0]:
        lo = max(0, index - radius)
        hi = min(len(values), index + radius + 1)
        window = values[lo:hi][valid[lo:hi]]
        if window.size:
            smoothed[index] = np.median(window)
    return smoothed


def _runs(midi: np.ndarray, valid: np.ndarray) -> list[tuple[int, int, int]]:
    """把逐帧结果切成 (起始帧, 结束帧, midi) 片段。

    无效帧（静音或低置信度）必须断开片段，否则一个音符会跨过整段间奏，
    在端侧表现为「参考音高一直停在上一个音」。
    """
    result: list[tuple[int, int, int]] = []
    start: int | None = None
    current: int | None = None
    for index in range(len(midi)):
        if not valid[index]:
            if current is not None and start is not None:
                result.append((start, index, current))
            start, current = None, None
            continue
        value = int(midi[index])
        if current is None:
            start, current = index, value
        elif value != current:
            result.append((start, index, current))
            start, current = index, value
    if current is not None and start is not None:
        result.append((start, len(midi), current))
    return result


def _octave_shifts(
    midi: np.ndarray, valid: np.ndarray, radius: int = OCTAVE_WINDOW_FRAMES
) -> np.ndarray:
    """返回每帧应施加的半音平移（0 或 ±12 的整数倍），用于修 YIN 的八度误判。

    返回「修正量」而不是「修正后的数组」，是因为同一组修正要同时作用在两处：
    量化到半音的 `notes`，和保留音分的 `score.json` 曲线。如果各自再判一次，
    两边的八度判断可能不一致，端侧会同时看到「音符是 C4、曲线是 C5」。

    YIN 在气声、颤音、弱起处容易锁到 1/2 频率上，表现为一个孤立的低八度点。
    这类点会让评分把「唱准了」判成差 12 度，比噪声更有害。

    只在「该帧与局部中值差 ≥9 半音」且「平移整数个八度后能落到中值 ±3 半音内」时修。
    真实的长音区跳进不会被误伤：窗口内多数帧都在新音高上，中值会跟着走。
    """
    shifts = np.zeros(len(midi), dtype=np.int16)
    if not valid.any():
        return shifts
    for index in np.nonzero(valid)[0]:
        lo = max(0, index - radius)
        hi = min(len(midi), index + radius + 1)
        window = midi[lo:hi][valid[lo:hi]]
        if window.size < 3:
            continue
        reference = float(np.median(window))
        diff = float(midi[index]) - reference
        if abs(diff) < OCTAVE_JUMP_SEMITONES:
            continue
        shift = round(diff / 12.0) * 12
        if shift == 0:
            continue
        candidate = float(midi[index]) - shift
        if abs(candidate - reference) <= 3:
            shifts[index] = -shift
    return shifts


def _fix_note_octaves(
    notes: list[dict],
    *,
    max_note_ms: int = 300,
    jump_semitones: int = 10,
    neighbour_tolerance: int = 5,
) -> int:
    """修正孤立的八度尖刺，返回修正数量。

    帧级中值窗口在静音隔断处拿不到足够有效帧（词与词之间有气口），
    中值会跟着尖刺走，所以这里补一层音符级修正。

    典型表现：`58 → 74 → 58`，中间只有 60ms。真人 60ms 内唱不了 16 半音，
    是起音的气声/辅音把 YIN 拉到高八度。

    规则：片段很短 + 与邻居中值差 ≥10 半音 + 平移整数个八度后能落到中值附近，
    则按八度平移修正。两个邻居必须在同一音高附近（差 ≤5 半音），
    否则说明正处在真实的音区跳进中，不动。
    """
    fixed = 0
    for index, note in enumerate(notes):
        if note["end_ms"] - note["start_ms"] > max_note_ms:
            continue
        neighbours = [
            notes[i]["midi"] for i in (index - 1, index + 1) if 0 <= i < len(notes)
        ]
        if not neighbours:
            continue
        if len(neighbours) == 2 and abs(neighbours[0] - neighbours[1]) > neighbour_tolerance:
            continue
        reference = float(np.median(neighbours))
        diff = note["midi"] - reference
        if abs(diff) < jump_semitones:
            continue
        shift = round(diff / 12.0) * 12
        if shift == 0:
            continue
        candidate = note["midi"] - shift
        if abs(candidate - reference) > 4:
            continue
        note["midi"] = int(candidate)
        fixed += 1
    return fixed


def extract_notes(
    vocals_path: Path,
    duration_ms: int,
    *,
    sample_rate: int = 16000,
    min_confidence: float = MIN_CONFIDENCE,
    min_note_ms: int = MIN_NOTE_MS,
    max_merge_gap_ms: int = MAX_MERGE_GAP_MS,
) -> PitchExtraction:
    samples = decode_mono(vocals_path, sample_rate)
    track: F0Track = estimate_f0(samples, sample_rate)

    midi_float = _hz_to_midi(track.f0_hz)
    valid = (
        (track.confidence >= min_confidence)
        & np.isfinite(midi_float)
        & (midi_float >= MIDI_MIN)
        & (midi_float <= MIDI_MAX)
    )
    midi = np.where(valid, np.round(np.nan_to_num(midi_float)), 0.0)
    smoothed = _median_smooth(midi, valid)
    shifts = _octave_shifts(smoothed, valid)
    midi = smoothed - shifts
    octave_fixed = int(np.count_nonzero(shifts))

    # 逐帧曲线：未经半音量化的音高 + 能量，供 score.json 使用。
    # 平滑与八度修正都沿用音符那套的同一组判定（`shifts`），避免两份数据打架。
    centi_source = np.where(valid, np.nan_to_num(midi_float), 0.0)
    centi = np.where(
        valid,
        np.rint(_median_smooth(centi_source, valid) * 100.0) - shifts * 100,
        0,
    )
    frames = PitchFrames(
        times_ms=track.times_ms,
        midi_centi=centi.astype(np.int32),
        energy_db=_rms_to_db(track.rms),
        valid=valid,
    )

    raw_runs = _runs(midi, valid)

    # 把相邻同音高、间隔很短的片段合并，抵消颤音造成的抖动。
    merged: list[list[int]] = []
    for start, end, value in raw_runs:
        if merged:
            prev = merged[-1]
            gap_ms = track.times_ms[start] - track.times_ms[prev[1] - 1]
            if prev[2] == value and gap_ms <= max_merge_gap_ms:
                prev[1] = end
                continue
        merged.append([start, end, value])

    hop_ms = (
        float(np.median(np.diff(track.times_ms))) if len(track.times_ms) > 1 else 20.0
    )

    notes: list[dict] = []
    for start, end, value in merged:
        start_ms = int(round(track.times_ms[start] - hop_ms / 2.0))
        end_ms = int(round(track.times_ms[end - 1] + hop_ms / 2.0))
        start_ms = max(0, start_ms)
        end_ms = min(end_ms, duration_ms)
        if end_ms - start_ms < min_note_ms:
            continue
        confidence = float(np.mean(track.confidence[start:end]))
        notes.append(
            {
                "start_ms": start_ms,
                "end_ms": end_ms,
                "midi": int(value),
                "confidence": round(min(max(confidence, 0.0), 1.0), 3),
            }
        )

    octave_fixed += _fix_note_octaves(notes)

    total_ms = sum(note["end_ms"] - note["start_ms"] for note in notes)
    stats = {
        "frames": len(track),
        "valid_ratio": round(float(valid.mean()) if len(valid) else 0.0, 3),
        "notes": len(notes),
        "octave_fixed": octave_fixed,
        "coverage_ratio": round(total_ms / duration_ms, 3) if duration_ms else 0.0,
        "median_note_ms": int(np.median([n["end_ms"] - n["start_ms"] for n in notes]))
        if notes
        else 0,
    }
    return PitchExtraction(notes=notes, stats=stats, frames=frames)
