import numpy as np

from karaoke_packager.pitch import _fix_note_octaves, _octave_shifts, extract_notes


def test_notes_match_known_melody(track_dir):
    inputs_vocals = track_dir / "stems" / "lead_vocals.flac"
    extraction = extract_notes(inputs_vocals, duration_ms=5000)
    midis = [note["midi"] for note in extraction.notes]
    # 合成人声是 A4 / C5 / F4 三个长音，允许 ±1 半音的检测误差。
    assert any(abs(midi - 69) <= 1 for midi in midis)
    assert any(abs(midi - 72) <= 1 for midi in midis)
    assert any(abs(midi - 65) <= 1 for midi in midis)


def test_notes_are_monotonic_and_within_duration(track_dir):
    extraction = extract_notes(track_dir / "stems" / "lead_vocals.flac", duration_ms=5000)
    assert extraction.notes
    previous_end = -1
    for note in extraction.notes:
        assert 0 <= note["start_ms"] < note["end_ms"] <= 5000
        assert note["start_ms"] >= previous_end
        previous_end = note["end_ms"]


def test_stats_are_reported(track_dir):
    extraction = extract_notes(track_dir / "stems" / "lead_vocals.flac", duration_ms=5000)
    assert extraction.stats["notes"] == len(extraction.notes)
    assert 0.0 <= extraction.stats["coverage_ratio"] <= 1.0
    assert extraction.stats["frames"] > 0


# ---- 八度误判修正（真实曲目实测约 4% 音符受影响） ------------------------
#
# `_octave_shifts` 返回的是「每帧应施加的半音平移」，不是修正后的数组：
# 同一组判定要同时作用在量化音符和 score.json 的音分曲线上，
# 各判一次会出现「音符是 C4、曲线是 C5」。


def _corrected(midi: np.ndarray, radius: int) -> np.ndarray:
    return midi + _octave_shifts(midi, np.ones(len(midi), dtype=bool), radius=radius)


def test_isolated_octave_drop_is_pulled_back():
    midi = np.array([60.0, 60, 60, 48, 60, 60, 60, 60])
    assert _corrected(midi, radius=3)[3] == 60


def test_isolated_octave_rise_is_pulled_back():
    midi = np.array([60.0, 60, 60, 72, 60, 60, 60, 60])
    assert _corrected(midi, radius=3)[3] == 60


def test_sustained_octave_change_is_kept():
    """真实的音区跳进不会被误伤：窗口内多数帧都在新音高上，中值会跟着走。"""
    midi = np.array([48.0] * 20 + [60.0] * 20)
    assert np.array_equal(_corrected(midi, radius=7), midi)


def test_stepwise_melody_is_untouched():
    midi = np.array([60.0, 62, 64, 65, 67, 65, 64, 62])
    assert np.array_equal(_corrected(midi, radius=3), midi)


# ---- 逐帧参考数据（score.json 的原料） ------------------------------------


def test_frames_are_exposed_for_score_reference(track_dir):
    extraction = extract_notes(track_dir / "stems" / "lead_vocals.flac", duration_ms=5000)
    frames = extraction.frames
    assert frames is not None
    assert len(frames) == extraction.stats["frames"]
    assert len(frames.midi_centi) == len(frames.energy_db) == len(frames.valid)


def test_unvoiced_frames_carry_no_pitch_and_are_silent(track_dir):
    frames = extract_notes(
        track_dir / "stems" / "lead_vocals.flac", duration_ms=5000
    ).frames
    assert frames is not None
    silent = ~frames.valid
    assert silent.any(), "合成人声之间有静音段，应当存在未发声帧"
    # 0 是「未发声」的哨兵值；MIDI 0 不是人声可能落到的音高。
    assert np.all(frames.midi_centi[silent] == 0)
    assert np.all(frames.energy_db[silent] == -96)


def test_voiced_frame_pitch_is_within_a_semitone_of_the_note(track_dir):
    """曲线保留音分，量化音符是四舍五入；两者必须落在同一个半音附近。"""
    extraction = extract_notes(track_dir / "stems" / "lead_vocals.flac", duration_ms=5000)
    frames = extraction.frames
    assert frames is not None
    for note in extraction.notes:
        lo, hi = note["start_ms"], note["end_ms"]
        mask = frames.valid & (frames.times_ms >= lo) & (frames.times_ms < hi)
        if not mask.any():
            continue
        centre = float(np.median(frames.midi_centi[mask])) / 100.0
        assert abs(centre - note["midi"]) <= 1.0
        assert np.all(frames.energy_db[mask] > -60)


# ---- 乐句边缘的孤立尖刺（帧窗口一半落在静音上，修不到） ------------------


def test_phrase_edge_spike_is_snapped_to_neighbour():
    notes = [
        {"start_ms": 18_002, "end_ms": 18_062, "midi": 74, "confidence": 0.44},
        {"start_ms": 18_222, "end_ms": 18_442, "midi": 58, "confidence": 0.95},
    ]
    assert _fix_note_octaves(notes) == 1
    assert notes[0]["midi"] == 62


def test_interior_spike_between_agreeing_neighbours_is_fixed():
    """词与词之间有气口，帧级窗口拿不到足够有效帧，靠这一层补。"""
    notes = [
        {"start_ms": 0, "end_ms": 500, "midi": 58, "confidence": 0.9},
        {"start_ms": 520, "end_ms": 580, "midi": 74, "confidence": 0.4},
        {"start_ms": 700, "end_ms": 1200, "midi": 58, "confidence": 0.9},
    ]
    assert _fix_note_octaves(notes) == 1
    assert notes[1]["midi"] == 62


def test_real_octave_leap_between_different_neighbours_is_kept():
    notes = [
        {"start_ms": 0, "end_ms": 500, "midi": 48, "confidence": 0.9},
        {"start_ms": 520, "end_ms": 580, "midi": 72, "confidence": 0.9},
        {"start_ms": 700, "end_ms": 1200, "midi": 74, "confidence": 0.9},
    ]
    assert _fix_note_octaves(notes) == 0
    assert notes[1]["midi"] == 72


def test_long_note_at_edge_is_not_touched():
    """长音可能是真实的音区跳进，不能动。"""
    notes = [
        {"start_ms": 0, "end_ms": 800, "midi": 74, "confidence": 0.9},
        {"start_ms": 900, "end_ms": 1800, "midi": 58, "confidence": 0.9},
    ]
    assert _fix_note_octaves(notes) == 0
    assert notes[0]["midi"] == 74
