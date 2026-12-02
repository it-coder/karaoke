"""构建评分参考数据 `score.json`（ADR-011）。

**这里只测客观量，不含任何评分策略。** 容差、权重、颤音加分、难度系数都属于
ADR-006（评分算法），还没决策，不能固化进资源包——一旦写进包里，改算法就要重打
所有曲目。所以本模块的输出只有三类「离线才算得出来、端侧再也补不回来」的东西：

1. **逐帧参考音高**（`pitch`，MIDI×100）。`pitch.json` 的音符是量化到半音的，
   表达不了滑音、颤音和「唱高了 30 音分」。要做音分级容差只能靠这条曲线。
2. **逐帧参考能量**（`energy`，整数 dBFS）。用来判断「原唱这一帧到底有没有唱」：
   现在的评分只看歌词行的时间窗，间奏、气口照样按满节奏分算；有了能量，
   端侧才能区分「这里没人唱」和「这里唱了但用户没跟上」。
3. **逐行 / 逐词发声锚点**（`phrases[].onset_ms` 等）。逐字评分做局部对齐时，
   需要知道原唱在这个词里**从第几毫秒真正开始发声**（词轴起点包含辅音，
   而从辅音起算容差会把正常起唱判成抢拍）。

尺寸参考：3 分钟歌约 9000 帧，pitch + energy 各 9000 个整数，JSON 原文约 100KB，
包内 deflate 后几十 KB，相对 19MB 的伴奏可以忽略。
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

import numpy as np

from .pitch import SILENCE_DBFS, PitchFrames

SCHEMA_VERSION = 1
#: 帧栅格与 `core/src/score.rs` 的 SAMPLE_INTERVAL_MS、YIN 的 HOP_MS 对齐。
#: 栅格不一致会让节奏分系统性偏低（ADR-004 决策 3）。
FRAME_MS = 20
#: 参考音高的合法区间（MIDI×100）：MIDI 24–108，覆盖男低音到女高音还有余量。
#: 越界的帧是 YIN 在分离残留/爆音上的误判，压成「未发声」。
PITCH_MIN_CENTI = 2400
PITCH_MAX_CENTI = 10800


@dataclass
class Reference:
    payload: dict[str, Any]
    stats: dict[str, Any]


def _index_range(times: np.ndarray, start_ms: int, end_ms: int) -> tuple[int, int]:
    """取帧中心落在 [start, end) 的帧下标区间。"""
    lo = int(np.searchsorted(times, start_ms, side="left"))
    hi = int(np.searchsorted(times, end_ms, side="left"))
    return lo, max(lo, hi)


def _onset_ms(
    times: np.ndarray, valid: np.ndarray, lo: int, hi: int, origin_ms: int
) -> int | None:
    """区间内第一个发声帧相对 `origin_ms` 的偏移；整段无声时为 None。"""
    window = valid[lo:hi]
    if not window.any():
        return None
    first = lo + int(np.argmax(window))
    return max(0, int(round(float(times[first]) - origin_ms)))


def _phrase_stats(
    times: np.ndarray,
    valid: np.ndarray,
    energy: np.ndarray,
    start_ms: int,
    end_ms: int,
) -> tuple[float, int | None, int | None, int | None, int]:
    """返回 (发声帧占比, 平均 dBFS, 峰值 dBFS, 起唱偏移, 发声帧数)。"""
    lo, hi = _index_range(times, start_ms, end_ms)
    span = hi - lo
    window = valid[lo:hi]
    voiced = int(window.sum())
    ratio = round(voiced / span, 3) if span else 0.0
    if voiced == 0:
        return ratio, None, None, None, 0
    levels = energy[lo:hi][window].astype(np.int32)
    return (
        ratio,
        int(round(float(levels.mean()))),
        int(levels.max()),
        _onset_ms(times, valid, lo, hi, start_ms),
        voiced,
    )


def build_reference(
    frames: PitchFrames | None,
    timeline: dict[str, Any],
    duration_ms: int,
) -> Reference | None:
    """把逐帧分析结果与词轴折成 `score.json` 的 payload。

    没有逐帧数据（未做人声分析）时返回 None，调用方据此不写该文件。
    """
    if frames is None:
        return None

    times = np.asarray(frames.times_ms, dtype=np.float64)
    if times.size == 0:
        return None

    hop_ms = float(np.median(np.diff(times))) if times.size > 1 else float(FRAME_MS)
    if abs(hop_ms - FRAME_MS) > 0.5:
        # 端侧按 frame_ms 推算帧下标，这里若与 20ms 不一致必须暴露出来，
        # 否则时间轴整条会错位而没有任何报错。
        raise ValueError(f"帧移 {hop_ms}ms 与约定的 {FRAME_MS}ms 不一致")

    offset_ms = int(round(float(times[0])))
    # 人声 stem 可能比伴奏短（分离工具截尾）或长（补齐尾巴）。这里统一铺成
    # 「覆盖全曲的矩形栅格」：端侧取帧只要 `(t - offset) / frame_ms`，不用再判边界。
    # 尾部缺分析结果时按「未发声 + 静音」补齐，并把补齐帧数记进 stats 供排查。
    count = max(0, int(np.floor((duration_ms - offset_ms) / hop_ms)) + 1)
    if count == 0:
        return None
    grid = offset_ms + np.arange(count) * hop_ms
    available = min(times.size, count)

    pitch = np.zeros(count, dtype=np.int32)
    pitch[:available] = np.where(
        frames.valid[:available], frames.midi_centi[:available], 0
    )
    energy = np.full(count, SILENCE_DBFS, dtype=np.int16)
    energy[:available] = frames.energy_db[:available]
    valid = np.zeros(count, dtype=bool)
    valid[:available] = frames.valid[:available]
    # YIN 偶尔会在分离残留的低频嗡鸣上锁到一个荒唐的「音高」（实测 MIDI 1.3），
    # 这种帧既不能当参考也不能当静音。统一压成 0（未发声），只留计数。
    out_of_range = int(
        np.count_nonzero(valid & ((pitch < PITCH_MIN_CENTI) | (pitch > PITCH_MAX_CENTI)))
    )
    if out_of_range:
        pitch = np.where(valid & (pitch < PITCH_MIN_CENTI), 0, pitch)
        pitch = np.where(valid & (pitch > PITCH_MAX_CENTI), 0, pitch)
        valid &= pitch != 0
    times = grid
    tail_padded = count - available

    phrases: list[dict[str, Any]] = []
    words_total = 0
    words_with_onset = 0
    silent_phrases = 0

    for index, line in enumerate(timeline.get("lines") or []):
        start_ms = int(line["start_ms"])
        end_ms = int(line["end_ms"])
        ratio, mean_db, peak_db, onset_ms, voiced = _phrase_stats(
            times, valid, energy, start_ms, end_ms
        )
        words: list[dict[str, Any]] = []
        for word in line.get("words") or []:
            w_start = int(word["start_ms"])
            w_end = int(word["end_ms"])
            w_lo, w_hi = _index_range(times, w_start, w_end)
            w_voiced = int(valid[w_lo:w_hi].sum())
            w_onset = _onset_ms(times, valid, w_lo, w_hi, w_start)
            words_total += 1
            if w_onset is not None:
                words_with_onset += 1
            words.append(
                {
                    "start_ms": w_start,
                    "end_ms": w_end,
                    "onset_ms": w_onset,
                    "voiced_ms": int(round(w_voiced * hop_ms)),
                }
            )
        if voiced == 0:
            silent_phrases += 1
        phrases.append(
            {
                "line_index": index,
                "start_ms": start_ms,
                "end_ms": end_ms,
                "voiced_ratio": ratio,
                "mean_db": mean_db,
                "peak_db": peak_db,
                "onset_ms": onset_ms,
                "voiced_ms": int(round(voiced * hop_ms)),
                "words": words,
            }
        )

    payload: dict[str, Any] = {
        "schema_version": SCHEMA_VERSION,
        "frame_ms": int(round(hop_ms)),
        # 第 i 帧代表 frame_offset_ms + i * frame_ms 时刻；端侧按此换算帧下标。
        # 之所以不为 0，是因为 YIN 的时间戳取的是分析窗中心（64ms 窗 → 32ms）。
        "frame_offset_ms": offset_ms,
        "frame_count": int(count),
        "duration_ms": int(duration_ms),
        "pitch_unit": "centi_semitone",
        "pitch": pitch.tolist(),
        "energy": energy.tolist(),
        "phrases": phrases,
    }

    voiced_total = int(valid.sum())
    stats: dict[str, Any] = {
        "enabled": True,
        "frame_ms": int(round(hop_ms)),
        "frame_offset_ms": offset_ms,
        "frames": int(count),
        "voiced_ratio": round(voiced_total / count, 3),
        "phrases": len(phrases),
        "words": words_total,
        "word_onsets": words_with_onset,
        "silent_phrases": silent_phrases,
        # 人声分析没覆盖到尾部时补的帧数；超过 ~100ms 说明 stem 被截过。
        "tail_padded_frames": int(tail_padded),
        # 音高越界被判为误判的帧数，正常应接近 0。
        "out_of_range_frames": out_of_range,
    }
    return Reference(payload=payload, stats=stats)
