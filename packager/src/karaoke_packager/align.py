"""词轴与音频的时间基准校准（ADR-012）。

上游 `karaoke-gen` 的转录器读哪条音频，决定了 LRC 的时间零点归谁。
真实事故：转录器读的是 `(Padded)` 版（KTV 版，片头带 3 秒「3…2…1…」倒数画面），
而打包选的伴奏/原唱是正常版（没有那 3 秒）。两条时间轴差整整 3000ms，
于是**整首词轴稳定晚 3 秒**：伴奏已经唱到「结局」，屏幕上才亮「从靠近」。

这类偏差靠 `verify.py` 原来的「时长一致性」查不出来——两轨时长只差 3 秒的
千分之一，人耳却是灾难级的。所以必须在**打包期**用参考音高做一次交叉对齐：

1. 从 `lead_vocals` 的逐帧分析里取出所有「发声段起点」（valid 由假转真的帧）；
2. 对每个候选偏移 X，检查每一句的行首平移后是否紧挨着一个发声段起点；
3. 取「平均截断距离」最小的 X，只有明显优于 0 才采纳。

为什么用「发声段起点」而不是「最近音符」：音符密度约 2.4 个/秒，任何位置
±200ms 内都能找到音符，最近邻目标函数会退化成平原，扫不出峰。而「句首之后
第一个发声起点」是有物理含义的——人换气后重新开口就在那里。

同时剔除装饰行（`3… 2… 1…` 这类纯数字字幕）。它们在音频里根本没有发音，
留着只会白白拉低节奏分，还会把对齐算法带偏。
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Any

import numpy as np

from .pitch import PitchFrames

#: 搜索范围。LRC 可能晚于音频（Padded 片头），也可能早于音频（片尾被裁）。
SEARCH_MIN_MS = -5000
SEARCH_MAX_MS = 5000
SEARCH_STEP_MS = 10
#: 句首允许的搜索窗：起点之前 200ms 到之后 400ms。
#: 窗口再放宽就会捞到上一句的拖音尾，把偏移量拽偏。
HEAD_BEFORE_MS = 200
HEAD_AFTER_MS = 400
#: 距离截断。超过它就说明「这句附近根本没开口」，按最差情况计。
MAX_DIST_MS = 300
#: 采纳门槛：必须偏离 0 超过该值，否则视为本来就对齐。
MIN_APPLY_MS = 120
#: 采纳门槛：代价至少要比「不校正」低 25%。
MIN_IMPROVEMENT = 0.25
#: 平滑半径（格）。单点噪声不该决定整首歌的偏移。
SMOOTH_RADIUS = 2

#: 纯数字/标点的字幕行：`3... 2... 1...`、`· · ·`。
DECORATIVE_RE = re.compile(r"^[\d\s.。…、,，!！?？\-—~～·]+$")
#: 装饰行还必须在音频里确实没人唱，避免误伤「1234」这类正常歌词。
DECORATIVE_MAX_VOICED = 0.1


@dataclass
class AlignOutcome:
    timeline: dict[str, Any]
    #: 采纳的偏移量，0 表示未校正。
    offset_ms: int = 0
    stats: dict[str, Any] = field(default_factory=dict)


def _fill_short_gaps(valid: np.ndarray, max_gap_frames: int) -> np.ndarray:
    """把长度不超过 `max_gap_frames` 的空洞补上。

    YIN 在气声、颤音、窄母音处会间断地判成「未发声」，于是一个词会被切成
    七八个假边沿。不补的话每句都能在窗口里捞到一堆起点，位置就没有意义了。
    换气停顿在 150ms 以上，不会被填掉。
    """
    if valid.size == 0 or max_gap_frames <= 0:
        return valid
    idx = np.flatnonzero(valid)
    if idx.size < 2:
        return valid
    filled = valid.copy()
    gaps = np.diff(idx) - 1
    for a, b in zip(idx[:-1][gaps <= max_gap_frames], idx[1:][gaps <= max_gap_frames]):
        filled[a : b + 1] = True
    return filled


def _voiced_onsets(frames: PitchFrames) -> np.ndarray:
    """发声段起点时刻（毫秒）。先把短空洞填平，再取 `valid` 由假转真的帧。"""
    valid = np.asarray(frames.valid, dtype=bool)
    if valid.size == 0:
        return np.zeros(0, dtype=np.float64)
    times = np.asarray(frames.times_ms, dtype=np.float64)
    # 60ms：宽于 YIN 的抖动，窄于换气。
    hop = float(np.median(np.diff(times))) if times.size > 1 else 20.0
    valid = _fill_short_gaps(valid, max(1, int(round(60.0 / max(hop, 1e-6)))))
    edges = np.zeros_like(valid)
    edges[0] = valid[0]
    edges[1:] = valid[1:] & ~valid[:-1]
    return times[edges]


def _voiced_ratio(frames: PitchFrames, start_ms: int, end_ms: int) -> float:
    times = np.asarray(frames.times_ms, dtype=np.float64)
    valid = np.asarray(frames.valid, dtype=bool)
    lo = int(np.searchsorted(times, start_ms, side="left"))
    hi = int(np.searchsorted(times, end_ms, side="left"))
    if hi <= lo:
        return 0.0
    return float(valid[lo:hi].mean())


def is_decorative_line(text: str) -> bool:
    stripped = text.strip()
    if not stripped:
        return False
    return DECORATIVE_RE.match(stripped) is not None


def drop_decorative_lines(
    frames: PitchFrames | None, timeline: dict[str, Any]
) -> tuple[dict[str, Any], list[str]]:
    """丢掉「纯数字且整段无人声」的行，返回新 timeline 与被丢掉的文本。"""
    lines = list(timeline.get("lines") or [])
    if frames is None:
        return timeline, []
    kept: list[dict[str, Any]] = []
    dropped: list[str] = []
    for line in lines:
        text = str(line.get("text", ""))
        if is_decorative_line(text):
            ratio = _voiced_ratio(frames, int(line["start_ms"]), int(line["end_ms"]))
            if ratio <= DECORATIVE_MAX_VOICED:
                dropped.append(text)
                continue
        kept.append(line)
    if not dropped:
        return timeline, []
    return {**timeline, "lines": kept}, dropped


def _head_cost(
    onsets: np.ndarray, starts: np.ndarray, offset_ms: int
) -> tuple[float, int, float]:
    """给定偏移，返回 (平均截断距离, 命中句数, 距离中位数)。"""
    if starts.size == 0:
        return 0.0, 0, 0.0
    shifted = starts + offset_ms
    total = 0.0
    hits = 0
    dists: list[float] = []
    # onsets 有序，用 searchsorted 取每条句首之后最近的发声起点即可，
    # 不必对 42 句各扫一遍全曲（真实曲目 40+ 句 × 1000 个候选偏移）。
    lo_idx = np.searchsorted(onsets, shifted - HEAD_BEFORE_MS, side="left")
    hi_idx = np.searchsorted(onsets, shifted + HEAD_AFTER_MS, side="right")
    for i, (s, lo, hi) in enumerate(zip(shifted, lo_idx, hi_idx)):
        if hi <= lo:
            total += MAX_DIST_MS
            continue
        # 窗口内最早的那个起点，就是这句话真正的开口点。
        d = float(onsets[lo] - s)
        econ = min(abs(d), MAX_DIST_MS)
        total += econ
        dists.append(d)
        if abs(d) <= MAX_DIST_MS:
            hits += 1
    n = starts.size
    median = float(np.median(dists)) if dists else 0.0
    return total / n, hits, median


def _smooth(values: np.ndarray, radius: int) -> np.ndarray:
    if radius <= 0 or values.size <= 2 * radius + 1:
        return values
    kernel = np.ones(2 * radius + 1, dtype=np.float64)
    kernel /= kernel.sum()
    padded = np.pad(values, radius, mode="edge")
    return np.convolve(padded, kernel, mode="valid")


def estimate_offset(frames: PitchFrames | None, timeline: dict[str, Any]) -> dict[str, Any]:
    """扫描最优词轴偏移，返回诊断信息（不修改 timeline）。"""
    starts = np.array(
        [float(line["start_ms"]) for line in timeline.get("lines") or []], dtype=np.float64
    )
    result: dict[str, Any] = {
        "enabled": False,
        "phrases": int(starts.size),
    }
    if frames is None or starts.size < 3:
        result["reason"] = "缺少逐帧人声分析或歌词行太少"
        return result

    onsets = _voiced_onsets(frames)
    if onsets.size < 3:
        result["reason"] = "人声分析没有产出足够的发声段"
        return result

    candidates = np.arange(SEARCH_MIN_MS, SEARCH_MAX_MS + 1, SEARCH_STEP_MS)
    costs = np.array([_head_cost(onsets, starts, int(x))[0] for x in candidates])
    smooth = _smooth(costs, SMOOTH_RADIUS)
    coarse = int(np.argmin(smooth))
    # 平滑用来抗单点噪声，但会把谷底拉偏一格。在粗位置 ±SMOOTH_RADIUS 格内
    # 回到原始代价曲线上再取一次最小，拿到真正的谷底。
    lo = max(0, coarse - SMOOTH_RADIUS)
    hi = min(len(costs), coarse + SMOOTH_RADIUS + 1)
    best_index = lo + int(np.argmin(costs[lo:hi]))
    best_offset = int(candidates[best_index])
    best_cost = float(costs[best_index])
    base_cost = float(costs[int(np.argmin(np.abs(candidates)))])

    base_hits = _head_cost(onsets, starts, 0)[1]
    best_hits = _head_cost(onsets, starts, best_offset)[1]

    # 落在搜索边界说明真实偏移超出量程，宁可不动也不要掰一半。
    at_edge = (
        best_offset <= SEARCH_MIN_MS + SEARCH_STEP_MS
        or best_offset >= SEARCH_MAX_MS - SEARCH_STEP_MS
    )
    improvement = 1.0 - (best_cost / base_cost) if base_cost > 0 else 0.0
    applied = (
        abs(best_offset) >= MIN_APPLY_MS
        and improvement >= MIN_IMPROVEMENT
        and best_hits >= base_hits
        and not at_edge
    )

    result.update(
        {
            "enabled": True,
            "best_offset_ms": best_offset,
            "applied": applied,
            "at_edge": at_edge,
            "cost_zero": round(base_cost, 1),
            "cost_best": round(best_cost, 1),
            "improvement": round(improvement, 3),
            "hits_zero": int(base_hits),
            "hits_best": int(best_hits),
            "median_dist_zero_ms": round(_head_cost(onsets, starts, 0)[2], 1),
            "median_dist_best_ms": round(_head_cost(onsets, starts, best_offset)[2], 1),
        }
    )
    if not applied and abs(best_offset) >= MIN_APPLY_MS:
        if at_edge:
            result["reason"] = f"最优偏移落在搜索边界 {best_offset}ms，疑似时间轴不同源"
        elif best_hits < base_hits:
            result["reason"] = "偏移后命中句数反而下降，判为噪声"
        else:
            result["reason"] = f"改善不足（{improvement:.0%} < {MIN_IMPROVEMENT:.0%}）"
    return result


def shift_timeline(
    timeline: dict[str, Any], offset_ms: int, duration_ms: int
) -> tuple[dict[str, Any], int]:
    """整体平移词轴，返回新 timeline 与被裁掉的行数。

    平移到 0 之前的部分一律裁到 0：端侧按毫秒取当前行，负时间没有意义。
    若某行平移后整行落在 0 之前（只会发生在极端偏移下），直接丢弃。
    """
    if offset_ms == 0:
        return timeline, 0
    out_lines: list[dict[str, Any]] = []
    dropped = 0
    for line in timeline.get("lines") or []:
        end = int(line["end_ms"]) + offset_ms
        if end <= 0:
            dropped += 1
            continue
        words = [
            {
                **word,
                "start_ms": max(0, int(word["start_ms"]) + offset_ms),
                "end_ms": max(0, int(word["end_ms"]) + offset_ms),
            }
            for word in line.get("words") or []
        ]
        out_lines.append(
            {
                **line,
                "start_ms": max(0, int(line["start_ms"]) + offset_ms),
                "end_ms": min(max(0, end), duration_ms) if duration_ms else max(0, end),
                "words": words,
            }
        )
    return {**timeline, "lines": out_lines}, dropped


def align_timeline(
    frames: PitchFrames | None,
    timeline: dict[str, Any],
    duration_ms: int,
) -> AlignOutcome:
    """装饰行剔除 + 偏移估计 + 平移，一步到位。"""
    cleaned, dropped = drop_decorative_lines(frames, timeline)
    diagnosis = estimate_offset(frames, cleaned)
    offset = int(diagnosis.get("best_offset_ms", 0)) if diagnosis.get("applied") else 0
    shifted, clipped = shift_timeline(cleaned, offset, duration_ms)
    stats = {
        **diagnosis,
        "offset_ms": offset,
        "dropped_decorative": dropped,
        "dropped_out_of_range": clipped,
    }
    return AlignOutcome(timeline=shifted, offset_ms=offset, stats=stats)
