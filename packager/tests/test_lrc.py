from karaoke_packager.lrc import parse_lrc_text

MIDICO = """[re:MidiCo]
[00:01.234]1:/He
[00:01.500]1:llo
[00:02.000]1:world
[00:03.000]1:/Second
[00:03.500]1:line
"""


def test_groups_words_into_lines_by_slash_marker():
    parsed = parse_lrc_text(MIDICO)
    assert parsed.mode == "word"
    assert len(parsed.lines) == 2
    assert [word.text for word in parsed.lines[0].words] == ["He", "llo", "world"]
    assert [word.text for word in parsed.lines[1].words] == ["Second", "line"]
    assert parsed.lines[0].start_ms == 1234
    assert parsed.lines[1].start_ms == 3000


def test_meta_tags_and_word_prefix_are_stripped():
    parsed = parse_lrc_text("[ti:标题]\n[ar:歌手]\n" + MIDICO)
    assert parsed.meta["ti"] == "标题"
    assert parsed.meta["ar"] == "歌手"
    assert parsed.lines[0].words[0].text == "He"


def test_trailing_space_is_preserved_for_text_reconstruction():
    parsed = parse_lrc_text("[00:01.000]1:/hello \n[00:02.000]1:world\n")
    line = parsed.lines[0]
    assert line.words[0].text == "hello"
    assert line.words[0].trailing_space is True
    assert line.text == "hello world"


def test_line_level_lrc_degrades_with_warning():
    parsed = parse_lrc_text("[00:01.00]第一句\n[00:03.00]第二句\n")
    assert parsed.mode == "line"
    assert len(parsed.lines) == 2
    assert any("降级为行级" in warning for warning in parsed.warnings)


def test_non_monotonic_timestamps_are_reported():
    parsed = parse_lrc_text("[00:05.000]1:/late\n[00:02.000]1:early\n")
    assert any("不单调" in warning for warning in parsed.warnings)


def test_empty_lines_and_junk_are_ignored():
    parsed = parse_lrc_text("\n[re:MidiCo]\n不是时间戳\n[00:01.000]1:/a\n")
    assert len(parsed.lines) == 1
    assert len(parsed.lines[0].words) == 1
