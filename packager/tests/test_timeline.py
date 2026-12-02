from karaoke_packager.lrc import RawLine, RawWord
from karaoke_packager.timeline import TimelineParams, build_timeline, is_credit_line

PARAMS = TimelineParams()


def _line(*pairs: tuple[int, str]) -> RawLine:
    return RawLine(words=[RawWord(start_ms=start, text=text) for start, text in pairs])


def test_word_end_is_next_start_minus_gap():
    lines = [_line((1000, "a"), (2000, "b")), _line((3000, "c"))]
    result = build_timeline(lines, duration_ms=10_000, params=PARAMS)
    words = result.timeline["lines"][0]["words"]
    assert words[0]["end_ms"] == 1940
    assert words[1]["end_ms"] == 2940


def test_last_word_of_line_tail_is_capped_when_gap_is_huge():
    # 第二行在 6s，跨度 5s 超过 max_tail_ms，末词不应被拖到下一句。
    lines = [_line((1000, "a"), (2000, "b")), _line((6000, "c"))]
    result = build_timeline(lines, duration_ms=10_000, params=PARAMS)
    words = result.timeline["lines"][0]["words"]
    assert words[-1]["end_ms"] == 2800
    assert result.stats["trimmed_tails"] == 1


def test_final_word_is_clamped_by_duration():
    lines = [_line((9000, "尾"))]
    result = build_timeline(lines, duration_ms=9200, params=PARAMS)
    assert result.timeline["lines"][0]["words"][0]["end_ms"] == 9200


def test_tight_words_never_overlap_forward():
    lines = [_line((1000, "a"), (1050, "b"))]
    result = build_timeline(lines, duration_ms=5000, params=PARAMS)
    words = result.timeline["lines"][0]["words"]
    assert words[0]["end_ms"] <= words[1]["start_ms"]
    assert result.stats["overlap_fixes"] >= 1


def test_line_bounds_follow_first_and_last_word():
    lines = [_line((1000, "a"), (2000, "b")), _line((3000, "c"))]
    result = build_timeline(lines, duration_ms=10_000, params=PARAMS)
    first = result.timeline["lines"][0]
    assert first["start_ms"] == 1000
    assert first["end_ms"] == first["words"][-1]["end_ms"]
    assert first["text"] == "ab"


def test_stats_count_lines_and_words():
    lines = [_line((1000, "a"), (2000, "b")), _line((3000, "c"))]
    result = build_timeline(lines, duration_ms=10_000, params=PARAMS)
    assert result.stats["lines"] == 2
    assert result.stats["words"] == 3


def test_params_are_honoured():
    params = TimelineParams(word_gap_ms=0, default_tail_ms=500, max_tail_ms=1000)
    lines = [_line((0, "a")), _line((5000, "b"))]
    result = build_timeline(lines, duration_ms=9000, params=params)
    assert result.timeline["lines"][0]["words"][0]["end_ms"] == 500


# ---- 制作信息行（真实产物前 3 行是「3...2...1...」「作词 林佳凝」「作曲 林佳凝」）--


def test_credit_lines_are_dropped_by_default():
    lines = [
        _line((100, "3... 2... 1...")),
        _line((3000, "作 词"), (6000, "林佳凝")),
        _line((17860, "从"), (18220, "靠")),
    ]
    result = build_timeline(lines, duration_ms=30_000)
    texts = [line["text"].replace(" ", "") for line in result.timeline["lines"]]
    assert "作词林佳凝" not in texts
    assert len(result.timeline["lines"]) == 2
    assert result.stats["dropped_credits"] == 1


def test_count_in_line_is_kept():
    result = build_timeline([_line((100, "3... 2... 1..."))], duration_ms=5000)
    assert len(result.timeline["lines"]) == 1


def test_credit_detection_does_not_eat_long_lyrics():
    # 正常歌词行可能包含「作曲」二字，长度限制避免误伤。
    long_line = "我 想 为 你 作 曲 写 一 首 长 长 的 歌 唱 给 你 听 吧"
    assert not is_credit_line(long_line)


def test_credit_detection_can_be_disabled():
    params = TimelineParams(drop_credits=False)
    lines = [_line((3000, "作 词"), (6000, "林佳凝"))]
    result = build_timeline(lines, duration_ms=10_000, params=params)
    assert len(result.timeline["lines"]) == 1
    assert result.stats["dropped_credits"] == 0
