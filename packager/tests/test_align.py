"""词轴对齐（ADR-012）的单元测试。

核心场景来自真实事故：LRC 对齐的是带 3 秒倒数的 Padded 版，打包用的是正常版，
于是整首词轴稳定晚 3000ms。测试用合成的「发声段 + 歌词行」复现这个结构。
"""

import numpy as np

from karaoke_packager.align import (
    align_timeline,
    drop_decorative_lines,
    estimate_offset,
    is_decorative_line,
    shift_timeline,
)
from karaoke_packager.pitch import PitchFrames

HOP = 20
OFFSET = 32


def make_frames(duration_ms: int, voiced: list[tuple[int, int]]) -> PitchFrames:
    """按区间构造逐帧分析结果，标出哪些帧「有人声」。"""
    count = (duration_ms - OFFSET) // HOP + 1
    times = OFFSET + np.arange(count) * HOP
    valid = np.zeros(count, dtype=bool)
    for start, end in voiced:
        lo = max(0, int((start - OFFSET) // HOP))
        hi = min(count, int((end - OFFSET) // HOP) + 1)
        valid[lo:hi] = True
    return PitchFrames(
        times_ms=times.astype(np.float64),
        midi_centi=np.where(valid, 6000, 0).astype(np.int32),
        energy_db=np.where(valid, -20, -96).astype(np.int16),
        valid=valid,
    )


def make_timeline(lines: list[tuple[int, int, str]]) -> dict:
    return {
        "lines": [
            {
                "start_ms": start,
                "end_ms": end,
                "text": text,
                "words": [
                    {
                        "text": text[:1] or "x",
                        "start_ms": start,
                        "end_ms": end,
                    }
                ],
            }
            for start, end, text in lines
        ]
    }


def test_decorative_countdown_is_recognized():
    assert is_decorative_line("3... 2... 1...")
    assert is_decorative_line("· · ·")
    assert is_decorative_line("1 2 3")


def test_real_lyrics_are_not_decorative():
    assert not is_decorative_line("从靠近走到结局告别的话")
    assert not is_decorative_line("3 6 5 天")
    assert not is_decorative_line("")


def test_countdown_dropped_when_silent():
    frames = make_frames(10000, [(3000, 6000)])
    timeline = make_timeline([(100, 900, "3... 2... 1..."), (3000, 6000, "从靠近走到结局")])
    cleaned, dropped = drop_decorative_lines(frames, timeline)
    assert dropped == ["3... 2... 1..."]
    assert [line["text"] for line in cleaned["lines"]] == ["从靠近走到结局"]


def test_numeric_line_kept_when_actually_sung():
    """「1 2 3 4」这类数字歌词必须保住：判据是音频里有人声，不是长得像数字。"""
    frames = make_frames(10000, [(3000, 6000)])
    timeline = make_timeline([(3000, 6000, "1 2 3")])
    cleaned, dropped = drop_decorative_lines(frames, timeline)
    assert dropped == []
    assert len(cleaned["lines"]) == 1


def test_offset_detected_on_padded_source():
    """歌词整体晚 3000ms（对齐了带 3 秒倒数的版本），应被反推出来。"""
    starts = [2000 + i * 4000 for i in range(10)]
    # 音频在 LRC 标注之后 3000ms 才真正开口；
    # 要把词轴往后推 +3000ms 才贴得上。
    frames = make_frames(45000, [(s + 3000, s + 3000 + 1200) for s in starts])
    timeline = make_timeline([(s, s + 1200, "词") for s in starts])

    diagnosis = estimate_offset(frames, timeline)
    assert diagnosis["enabled"]
    assert diagnosis["applied"]
    # 需要把词轴往后推 3000ms 才能贴上音频
    assert abs(diagnosis["best_offset_ms"] - 3000) <= 30
    assert diagnosis["hits_best"] >= diagnosis["hits_zero"]


def test_aligned_timeline_is_left_alone():
    """本来就对齐的包不能被「优化」出偏移。"""
    starts = [2000 + i * 4000 for i in range(12)]
    frames = make_frames(50000, [(s, s + 1200) for s in starts])
    timeline = make_timeline([(s, s + 1200, "词") for s in starts])

    outcome = align_timeline(frames, timeline, 50000)
    assert outcome.offset_ms == 0
    assert [line["start_ms"] for line in outcome.timeline["lines"]] == starts


def test_shift_moves_lines_and_words_together():
    timeline = make_timeline([(5000, 6500, "从靠近")])
    shifted, dropped = shift_timeline(timeline, -3000, 10000)
    assert dropped == 0
    line = shifted["lines"][0]
    assert line["start_ms"] == 2000
    assert line["end_ms"] == 3500
    assert line["words"][0]["start_ms"] == 2000


def test_shift_clips_at_zero():
    """平移到负时间时裁到 0，而不是留负数给端侧。"""
    timeline = make_timeline([(1000, 2000, "开头")])
    shifted, _ = shift_timeline(timeline, -3000, 10000)
    # 整行落到 0 之前，直接丢弃
    assert shifted["lines"] == []


def test_shift_without_frames_still_drops_nothing():
    """没有逐帧数据时不做猜测，timeline 原样返回。"""
    timeline = make_timeline([(100, 900, "3... 2... 1...")])
    outcome = align_timeline(None, timeline, 10000)
    assert outcome.offset_ms == 0
    assert len(outcome.timeline["lines"]) == 1
    assert not outcome.stats["enabled"]
