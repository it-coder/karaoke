import json
import zipfile

import numpy as np

from karaoke_packager.build import build_kpkg
from karaoke_packager.pitch import PitchFrames
from karaoke_packager.probe import probe
from karaoke_packager.score import build_reference
from karaoke_packager.verify import verify_kpkg


def _synthetic_frames() -> PitchFrames:
    """20ms 栅格、offset=0 的 1 秒轨道，第 10–19 帧（200–380ms）有人声。"""
    times = np.arange(0, 1020, 20, dtype=np.float64)
    valid = np.zeros(len(times), dtype=bool)
    valid[10:20] = True
    return PitchFrames(
        times_ms=times,
        midi_centi=np.where(valid, 6000 + np.arange(len(times)) * 10, 0).astype(np.int32),
        energy_db=np.where(valid, -20, -96).astype(np.int16),
        valid=valid,
    )


def _synthetic_timeline() -> dict:
    return {
        "lines": [
            {
                "start_ms": 0,
                "end_ms": 500,
                "text": "ab",
                "words": [
                    {"start_ms": 0, "end_ms": 250, "text": "a"},
                    {"start_ms": 250, "end_ms": 500, "text": "b"},
                ],
            },
            {"start_ms": 500, "end_ms": 1000, "text": "...", "words": []},
        ]
    }


def test_reference_measures_voiced_segments_per_phrase_and_word():
    reference = build_reference(_synthetic_frames(), _synthetic_timeline(), 1000)
    assert reference is not None
    payload = reference.payload

    assert payload["frame_ms"] == 20
    assert payload["frame_offset_ms"] == 0
    assert payload["frame_count"] == 51
    assert len(payload["pitch"]) == len(payload["energy"]) == 51
    assert payload["pitch"][9] == 0
    assert payload["pitch"][10] == 6100

    first, second = payload["phrases"]
    # 乐句 0–500ms 覆盖 25 帧，其中 10 帧发声。
    assert first["line_index"] == 0
    assert first["voiced_ratio"] == 0.4
    assert first["onset_ms"] == 200
    assert first["voiced_ms"] == 200
    assert first["mean_db"] == -20
    assert first["peak_db"] == -20

    # 逐词锚点：起唱相对词起点，而不是相对乐句。
    assert first["words"][0]["onset_ms"] == 200
    assert first["words"][0]["voiced_ms"] == 60
    assert first["words"][1]["onset_ms"] == 10
    assert first["words"][1]["voiced_ms"] == 140

    # 整行没人唱（倒数/制作信息这类）必须能识别出来，且不给虚假能量值。
    assert second["voiced_ratio"] == 0.0
    assert second["onset_ms"] is None
    assert second["mean_db"] is None
    assert reference.stats["silent_phrases"] == 1


def test_reference_truncates_to_declared_duration():
    """人声 stem 常比伴奏长（分离工具补尾巴），超出时长的帧不该进包。"""
    frames = _synthetic_frames()
    reference = build_reference(frames, {"lines": []}, 500)
    assert reference is not None
    assert reference.payload["frame_count"] == 26
    assert len(reference.payload["pitch"]) == 26  # 第 25 帧是 500ms，之后全部丢掉


def test_reference_without_frames_is_none():
    assert build_reference(None, _synthetic_timeline(), 1000) is None


# ---- 打包产物里的 score.json ---------------------------------------------


def _build(track_dir, tmp_path, **kwargs):
    inputs = probe(track_dir)
    return build_kpkg(inputs, tmp_path / "song.kpkg", **kwargs)


def test_package_carries_score_reference(track_dir, tmp_path):
    result = _build(track_dir, tmp_path)
    assert result.manifest["files"]["score"] == "score.json"
    assert result.score_stats["enabled"]

    with zipfile.ZipFile(result.output) as archive:
        assert archive.getinfo("score.json").compress_type == zipfile.ZIP_DEFLATED
        score = json.loads(archive.read("score.json"))
        timeline = json.loads(archive.read("timeline.json"))

    assert score["frame_count"] == len(score["pitch"]) == len(score["energy"])
    assert len(score["phrases"]) == len(timeline["lines"])
    for phrase, line in zip(score["phrases"], timeline["lines"]):
        assert (phrase["start_ms"], phrase["end_ms"]) == (line["start_ms"], line["end_ms"])
        assert len(phrase["words"]) == len(line["words"])

    # 合成人声只有三个长音，起唱锚点必须落在音符起点附近（±200ms）。
    first_word = score["phrases"][0]["words"][0]
    assert first_word["onset_ms"] is not None
    assert first_word["onset_ms"] < 200


def test_score_reference_stays_small(track_dir, tmp_path):
    """一帧十几到几十字节是预期量级；超了说明编码方式退化（比如写成了浮点）。"""
    result = _build(track_dir, tmp_path)
    frames = result.score_stats["frames"]
    assert result.score_stats["json_bytes"] < frames * 40


def test_no_score_flag_omits_entry(track_dir, tmp_path):
    result = _build(track_dir, tmp_path, with_score=False)
    assert result.manifest["files"]["score"] is None
    with zipfile.ZipFile(result.output) as archive:
        assert "score.json" not in archive.namelist()
    report = verify_kpkg(result.output)
    assert report.ok
    assert any("score.json" in warning for warning in report.warnings)


def test_score_needs_vocals_stem(track_dir_without_any_vocal, tmp_path):
    result = _build(track_dir_without_any_vocal, tmp_path)
    assert not result.score_stats["enabled"]
    assert result.score_stats["reason"]
    assert verify_kpkg(result.output).ok


def test_verify_rejects_inconsistent_score_block(track_dir, tmp_path):
    result = _build(track_dir, tmp_path)
    with zipfile.ZipFile(result.output) as archive:
        payload = {name: archive.read(name) for name in archive.namelist()}

    score = json.loads(payload["score.json"])
    score["energy"] = score["energy"][:-1]  # 与 pitch 长度不一致
    payload["score.json"] = json.dumps(score).encode("utf-8")

    broken = tmp_path / "broken-score.kpkg"
    with zipfile.ZipFile(broken, "w") as archive:
        for name, data in payload.items():
            archive.writestr(name, data)

    report = verify_kpkg(broken, check_audio=False)
    assert not report.ok
    assert any("长度不一致" in error for error in report.errors)
