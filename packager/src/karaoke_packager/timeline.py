"""词轴构建：把「只有词起点」的 LRC 推导为端侧需要的 start/end 结构（ADR-003）。

推导规则
--------
1. 词终点 = 下一个词的起点 − `word_gap_ms`（默认 60ms，留出换字气口）。
2. 行末词终点 = 下一行起点 − `word_gap_ms`；若该跨度超过 `max_tail_ms`（默认 2500ms，
   说明中间是间奏或长停顿），退化为 `start + default_tail_ms`（默认 800ms），
   避免最后一个字被"拖长"扫光到下一句。
3. 全曲最后一个词：终点 = `min(start + default_tail_ms, duration_ms)`。
4. 保护：每个词至少 `min_word_ms`（默认 120ms）；与下一个词重叠时以下一词起点为硬上界。
5. 行 `start`/`end` 取首词起点与末词终点。
6. 制作信息行（作词/作曲/编曲…）默认整体丢弃：端侧按行计分，没人会唱这些行。

这些参数是**打包期**决策，端侧只消费结果，不做二次推导。
"""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any

from .lrc import RawLine


@dataclass
class TimelineParams:
    word_gap_ms: int = 60
    min_word_ms: int = 120
    max_tail_ms: int = 2500
    default_tail_ms: int = 800
    # 丢弃「作词/作曲/编曲」这类字幕行。端侧按行评分，没人会唱这些行，
    # 留着就是稳稳的 0 分；真实产物里前 3 行全是这类内容。
    drop_credits: bool = True


# 制作信息行特征词。只匹配行首，避免误伤把「作曲」写进歌词的句子。
CREDIT_PREFIXES = (
    "作词", "作曲", "编曲", "填词", "制作人", "出品", "原唱", "监制",
    "录音", "混音", "母带", "和声编写",
    "lyricist", "composer", "arranger",
)
# 带冒号的写法出现在行中也能认出来（如「词：林佳凝」）。
CREDIT_INLINE = ("词：", "曲：", "词:", "曲:", "词/曲", "作词/作曲")
CREDIT_MAX_CHARS = 24


def is_credit_line(text: str) -> bool:
    """判断是否为制作信息字幕行。

    真实产物里是「作 词 林佳凝」「作曲 林佳凝」这种短行，用户不会唱，
    而端侧按行评分会把它们算成 0 分。

    只认行首特征词 + 长度上限，是为了不误伤「我想为你作曲写一首歌」这类正常歌词。
    """
    compact = "".join(text.split())
    if not compact or len(compact) > CREDIT_MAX_CHARS:
        return False
    lowered = compact.lower()
    if any(lowered.startswith(prefix) for prefix in CREDIT_PREFIXES):
        return True
    return any(marker in lowered for marker in CREDIT_INLINE)


@dataclass
class TimelineResult:
    timeline: dict[str, Any]
    stats: dict[str, Any] = field(default_factory=dict)


def _word_dict(start_ms: int, end_ms: int, text: str) -> dict[str, Any]:
    return {
        "start_ms": int(start_ms),
        "end_ms": int(end_ms),
        "text": text,
        "confidence": None,
    }


def build_timeline(
    lines: list[RawLine],
    duration_ms: int,
    params: TimelineParams | None = None,
) -> TimelineResult:
    params = params or TimelineParams()
    trimmed_tails = 0
    overlaps = 0
    out_lines: list[dict[str, Any]] = []

    dropped_credits: list[str] = []
    if params.drop_credits:
        kept = []
        for line in lines:
            if is_credit_line(line.text):
                dropped_credits.append(line.text)
            else:
                kept.append(line)
        lines = kept

    for line_index, line in enumerate(lines):
        words = line.words
        if not words:
            continue
        next_line_start = (
            lines[line_index + 1].words[0].start_ms
            if line_index + 1 < len(lines) and lines[line_index + 1].words
            else None
        )

        built: list[dict[str, Any]] = []
        for word_index, word in enumerate(words):
            start = word.start_ms
            is_last = word_index == len(words) - 1

            if not is_last:
                next_start = words[word_index + 1].start_ms
                end = next_start - params.word_gap_ms
            elif next_line_start is not None:
                if next_line_start - start <= params.max_tail_ms:
                    end = next_line_start - params.word_gap_ms
                else:
                    end = start + params.default_tail_ms
                    trimmed_tails += 1
            else:
                end = min(start + params.default_tail_ms, duration_ms)

            if end - start < params.min_word_ms:
                end = start + params.min_word_ms

            if not is_last and end >= words[word_index + 1].start_ms:
                end = words[word_index + 1].start_ms
                overlaps += 1
                if end - start < 1:
                    end = start + 1

            if duration_ms:
                end = min(end, duration_ms)

            built.append(_word_dict(start, end, word.text))

        out_lines.append(
            {
                "start_ms": built[0]["start_ms"],
                "end_ms": built[-1]["end_ms"],
                "text": line.text,
                "translation": None,
                "words": built,
            }
        )

    word_count = sum(len(line["words"]) for line in out_lines)
    durations = [
        word["end_ms"] - word["start_ms"] for line in out_lines for word in line["words"]
    ]
    stats = {
        "lines": len(out_lines),
        "words": word_count,
        "trimmed_tails": trimmed_tails,
        "overlap_fixes": overlaps,
        "dropped_credits": len(dropped_credits),
        "min_word_ms": min(durations) if durations else 0,
        "median_word_ms": sorted(durations)[len(durations) // 2] if durations else 0,
    }
    return TimelineResult(timeline={"lines": out_lines}, stats=stats)
