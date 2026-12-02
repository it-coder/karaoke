"""MidiCo LRC 解析。

上游 `karaoke_gen/lyrics_transcriber/output/lyrics_file.py` 写出的格式是
**一个词一行**，行首用 `/` 标记新的一句：

```
[re:MidiCo]
[00:01.234]1:/He
[00:01.500]1:llo
```

只有词起点时间，没有词终点，也没有行尾时间——终点由 `timeline.py` 按 ADR-003 推导。
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from pathlib import Path

TIMESTAMP_RE = re.compile(r"^\[(\d{1,3}):(\d{2})[.:](\d{1,3})\](.*)$")
META_RE = re.compile(r"^\[([A-Za-z][A-Za-z0-9_]*):(.*)\]$")
WORD_PREFIX_RE = re.compile(r"^\d+:")


@dataclass
class RawWord:
    start_ms: int
    text: str
    trailing_space: bool = False


@dataclass
class RawLine:
    words: list[RawWord] = field(default_factory=list)

    @property
    def text(self) -> str:
        parts = [word.text + (" " if word.trailing_space else "") for word in self.words]
        return "".join(parts).strip()

    @property
    def start_ms(self) -> int:
        return self.words[0].start_ms


@dataclass
class ParsedLyrics:
    lines: list[RawLine]
    meta: dict[str, str]
    mode: str  # "word"：词级；"line"：仅行级（降级）
    warnings: list[str]


def _timestamp_to_ms(minutes: str, seconds: str, fraction: str) -> int:
    scale = {"1": 100, "2": 10, "3": 1}.get(str(len(fraction)), 1)
    return int(minutes) * 60_000 + int(seconds) * 1000 + int(fraction) * scale


def parse_lrc_text(text: str) -> ParsedLyrics:
    meta: dict[str, str] = {}
    lines: list[RawLine] = []
    warnings: list[str] = []
    current: RawLine | None = None
    saw_line_marker = False
    saw_word_prefix = False
    last_start = -1

    for raw_line in text.splitlines():
        # 只去掉行尾换行与行首空白：词尾空格是重建整行文本的依据，必须保留。
        line = raw_line.rstrip("\r\n")
        stripped = line.lstrip()
        if not stripped:
            continue

        if stripped.startswith("["):
            meta_match = META_RE.match(stripped)
            if meta_match and not TIMESTAMP_RE.match(stripped):
                meta[meta_match.group(1).lower()] = meta_match.group(2).strip()
                continue

        match = TIMESTAMP_RE.match(stripped)
        if not match:
            continue

        start_ms = _timestamp_to_ms(match.group(1), match.group(2), match.group(3))
        rest = match.group(4)
        if WORD_PREFIX_RE.match(rest):
            saw_word_prefix = True
            rest = WORD_PREFIX_RE.sub("", rest, count=1)

        begins_line = rest.startswith("/")
        if begins_line:
            saw_line_marker = True
            rest = rest[1:]

        trailing_space = rest.endswith(" ")
        word_text = rest.strip()
        if not word_text:
            if begins_line:
                current = RawLine()
                lines.append(current)
            continue

        if start_ms < last_start:
            warnings.append(f"时间戳不单调：{start_ms}ms 出现在 {last_start}ms 之后")
        last_start = start_ms

        if begins_line or current is None:
            current = RawLine()
            lines.append(current)

        current.words.append(
            RawWord(start_ms=start_ms, text=word_text, trailing_space=trailing_space)
        )

    lines = [line for line in lines if line.words]
    mode = "word" if saw_line_marker or saw_word_prefix else "line"
    if mode == "line":
        # 行级 LRC：每个时间戳就是一句，不能按词累积，否则整首歌会挤成一行。
        lines = [RawLine(words=[word]) for line in lines for word in line.words]
        warnings.append("未发现词级标记（`/` 前缀或 `N:` 前缀），已降级为行级时间轴")

    return ParsedLyrics(lines=lines, meta=meta, mode=mode, warnings=warnings)


def parse_lrc_file(path: Path) -> ParsedLyrics:
    raw = path.read_bytes()
    for encoding in ("utf-8-sig", "utf-8", "gb18030"):
        try:
            return parse_lrc_text(raw.decode(encoding))
        except UnicodeDecodeError:
            continue
    return parse_lrc_text(raw.decode("utf-8", "replace"))
