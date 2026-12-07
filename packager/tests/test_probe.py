from pathlib import Path

import pytest

from karaoke_packager.probe import ProbeError, probe


def test_picks_stems_lyrics_and_cover(track_dir):
    inputs = probe(track_dir)
    assert inputs.instrumental.name == "instrumental_clean.flac"
    assert inputs.selection == "clean"
    assert inputs.vocals.name == "lead_vocals.flac"
    assert inputs.lrc.suffix == ".lrc"
    assert inputs.cover is not None and inputs.cover.name == "cover.jpg"
    assert inputs.duration_ms == pytest.approx(5000, abs=120)
    assert inputs.lyrics.mode == "word"


def test_artist_and_title_come_from_directory_name(track_dir):
    inputs = probe(track_dir)
    assert inputs.artist == "Test Artist"
    assert inputs.title == "Test Song"


def test_cli_overrides_win(track_dir):
    inputs = probe(track_dir, title="改过的名字", artist="别的歌手")
    assert inputs.title == "改过的名字"
    assert inputs.artist == "别的歌手"


def test_clean_is_preferred_over_with_backing(track_dir_with_backing):
    inputs = probe(track_dir_with_backing)
    assert inputs.instrumental.name == "instrumental_clean.flac"


def test_with_backing_can_be_requested(track_dir_with_backing):
    inputs = probe(track_dir_with_backing, selection="with-backing")
    assert inputs.instrumental.name == "instrumental_with_backing.flac"
    assert inputs.selection == "with_backing"


def test_lead_vocals_beats_mixed_vocals(track_dir_with_backing):
    inputs = probe(track_dir_with_backing)
    assert inputs.vocals.name == "lead_vocals.flac"


def test_missing_lyrics_is_an_error(tmp_path):
    (tmp_path / "stems").mkdir()
    with pytest.raises(ProbeError):
        probe(tmp_path)


def test_empty_directory_is_an_error(tmp_path):
    empty = tmp_path / "empty"
    empty.mkdir()
    with pytest.raises(ProbeError):
        probe(empty)


def test_explicit_missing_instrumental_is_reported(track_dir):
    with pytest.raises(ProbeError):
        probe(track_dir, instrumental=Path("/nonexistent.flac"))


# ---- 上游本地 CLI 命名（真实产物验证过的三种坑） -------------------------


def test_padded_instrumental_is_never_auto_selected(track_dir_upstream):
    """`(Padded)` 比原始长 3 秒，选中就整首词轴晚 3 秒。"""
    inputs = probe(track_dir_upstream)
    assert "padded" not in inputs.instrumental.name.lower()
    assert inputs.selection == "clean"


def test_plus_bv_is_recognised_as_with_backing(track_dir_upstream):
    inputs = probe(track_dir_upstream, selection="with-backing")
    assert "+BV" in inputs.instrumental.name
    assert "padded" not in inputs.instrumental.name.lower()
    assert inputs.selection == "with_backing"


def test_lyrics_dir_wins_over_stale_root_copy(track_dir_upstream):
    inputs = probe(track_dir_upstream)
    assert inputs.lrc.parent.name == "lyrics"
    assert any("内容不同" in w for w in inputs.warnings)


def test_video_frames_are_not_covers(track_dir_upstream):
    """`(Title).jpg` / `(End).jpg` 是视频帧，不是封面：宁可没有图也不要放错图。"""
    inputs = probe(track_dir_upstream)
    assert inputs.cover is None
    assert inputs.cover_audio is None


def test_embedded_cover_found_when_only_video_frames_exist(track_dir_embedded_cover):
    inputs = probe(track_dir_embedded_cover)
    assert inputs.cover is None
    assert inputs.cover_audio is not None
    assert inputs.cover_audio.name.endswith("(Original).mp3")


def test_lead_vocals_preferred_in_upstream_layout(track_dir_upstream):
    inputs = probe(track_dir_upstream)
    assert "Lead Vocals" in inputs.vocals.name


# ---- 原唱（导唱）轨 -------------------------------------------------------


def test_vocal_guide_is_the_original_mix(track_dir):
    inputs = probe(track_dir)
    assert inputs.vocal_guide_kind == "original"
    assert inputs.vocal_guide is not None
    assert inputs.vocal_guide.name == "original.wav"


def test_vocal_guide_prefers_lossless_and_skips_with_vocals_export(track_dir_upstream):
    """`(Original)` 有 wav/mp3 两份取 wav；`(With Vocals).m4a` 是视频旁的导出，必须跳过。"""
    inputs = probe(track_dir_upstream)
    assert inputs.vocal_guide_kind == "original"
    assert inputs.vocal_guide is not None
    assert inputs.vocal_guide.suffix == ".wav"
    assert "with vocals" not in inputs.vocal_guide.name.lower()


def test_vocal_guide_is_never_the_plain_vocal_stem(track_dir_upstream):
    """纯人声 stem 只给 YIN 用。若当原唱播，切过去只剩清唱、伴奏消失。"""
    inputs = probe(track_dir_upstream)
    assert inputs.vocal_guide != inputs.vocals


def test_vocal_guide_falls_back_to_online_mix(track_dir_no_original):
    inputs = probe(track_dir_no_original)
    assert inputs.vocal_guide is None
    assert inputs.vocal_guide_kind == "mixed"
    assert inputs.vocals is not None
    assert any("现场混音" in warning for warning in inputs.warnings)


def test_no_vocal_sources_reports_none(track_dir_without_any_vocal):
    inputs = probe(track_dir_without_any_vocal)
    assert inputs.vocal_guide_kind == "none"
    assert any("不含原唱轨" in warning for warning in inputs.warnings)


def test_vocal_guide_can_be_overridden(track_dir_without_any_vocal, track_dir):
    explicit = track_dir / "original.wav"
    inputs = probe(track_dir_without_any_vocal, vocal_guide=explicit)
    assert inputs.vocal_guide_kind == "original"
    assert inputs.vocal_guide == explicit
