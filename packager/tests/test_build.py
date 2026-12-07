import json
import zipfile

from karaoke_packager.build import build_kpkg
from karaoke_packager.probe import probe
from karaoke_packager.verify import verify_kpkg


def _build(track_dir, tmp_path, **kwargs):
    inputs = probe(track_dir)
    output = tmp_path / "song.kpkg"
    return build_kpkg(inputs, output, **kwargs)


def test_package_contains_expected_entries(track_dir, tmp_path):
    result = _build(track_dir, tmp_path)
    with zipfile.ZipFile(result.output) as archive:
        names = set(archive.namelist())
    assert {"manifest.json", "timeline.json", "pitch.json", "instrumental.flac"} <= names
    assert "cover.jpg" in names


def test_manifest_matches_format_contract(track_dir, tmp_path):
    result = _build(track_dir, tmp_path)
    with zipfile.ZipFile(result.output) as archive:
        manifest = json.loads(archive.read("manifest.json"))
        timeline = json.loads(archive.read("timeline.json"))

    assert manifest["schema_version"] == 1
    assert manifest["title"] == "Test Song"
    assert manifest["artist"] == "Test Artist"
    assert manifest["files"]["accompaniment"] == "instrumental.flac"
    assert manifest["files"]["lyrics"] == "timeline.json"
    assert manifest["files"]["pitch"] == "pitch.json"
    assert manifest["files"]["cover"] == "cover.jpg"
    assert manifest["song_id"]

    assert len(timeline["lines"]) == 2
    assert [word["text"] for word in timeline["lines"][0]["words"]] == ["Hel", "lo"]


def test_built_package_passes_verification(track_dir, tmp_path):
    result = _build(track_dir, tmp_path)
    report = verify_kpkg(result.output)
    assert report.ok, report.errors
    assert report.info["words"] == 4
    assert report.info["pitch_notes"] > 0


def test_no_pitch_build_degrades_but_stays_valid(track_dir, tmp_path):
    result = _build(track_dir, tmp_path, with_pitch=False)
    with zipfile.ZipFile(result.output) as archive:
        assert "pitch.json" not in archive.namelist()
        manifest = json.loads(archive.read("manifest.json"))
    assert manifest["files"]["pitch"] is None
    report = verify_kpkg(result.output)
    assert report.ok
    assert any("pitch.json" in warning for warning in report.warnings)


def test_song_id_can_be_overridden(track_dir, tmp_path):
    result = _build(track_dir, tmp_path, song_id="custom-id")
    assert result.manifest["song_id"] == "custom-id"


def test_audio_is_stored_not_deflated(track_dir, tmp_path):
    result = _build(track_dir, tmp_path)
    with zipfile.ZipFile(result.output) as archive:
        info = archive.getinfo("instrumental.flac")
    assert info.compress_type == zipfile.ZIP_STORED


def test_corrupt_package_is_rejected(tmp_path):
    broken = tmp_path / "broken.kpkg"
    broken.write_bytes(b"not a zip")
    report = verify_kpkg(broken)
    assert not report.ok


def test_timeline_error_is_detected(tmp_path):
    bad = tmp_path / "bad.kpkg"
    with zipfile.ZipFile(bad, "w") as archive:
        archive.writestr(
            "manifest.json",
            json.dumps(
                {
                    "schema_version": 1,
                    "song_id": "x",
                    "title": "t",
                    "duration_ms": 1000,
                    "files": {"accompaniment": "a.flac", "lyrics": "timeline.json"},
                }
            ),
        )
        archive.writestr(
            "timeline.json",
            json.dumps({"lines": [{"start_ms": 500, "end_ms": 400, "words": []}]}),
        )
    report = verify_kpkg(bad, check_audio=False)
    assert not report.ok
    assert any("end_ms" in error for error in report.errors)


# ---- 原唱（导唱）轨 -------------------------------------------------------


def test_vocal_track_is_packaged(track_dir, tmp_path):
    result = _build(track_dir, tmp_path)
    with zipfile.ZipFile(result.output) as archive:
        names = set(archive.namelist())
        manifest = json.loads(archive.read("manifest.json"))
    assert "vocal.m4a" in names
    assert manifest["files"]["vocal"] == "vocal.m4a"
    assert result.vocal_stats["enabled"] is True
    assert result.vocal_stats["kind"] == "original"
    # 采样率必须跟随伴奏，否则切轨时解码器要重配输出
    assert result.vocal_stats["sample_rate"] == 44100


def test_vocal_track_is_stored_not_deflated(track_dir, tmp_path):
    result = _build(track_dir, tmp_path)
    with zipfile.ZipFile(result.output) as archive:
        assert archive.getinfo("vocal.m4a").compress_type == zipfile.ZIP_STORED


def test_vocal_track_aligns_with_accompaniment(track_dir, tmp_path):
    result = _build(track_dir, tmp_path)
    report = verify_kpkg(result.output)
    assert report.ok, report.errors
    assert report.info["vocal_drift_ms"] <= 100


def test_no_vocal_build_omits_the_track(track_dir, tmp_path):
    result = _build(track_dir, tmp_path, with_vocal=False)
    with zipfile.ZipFile(result.output) as archive:
        assert "vocal.m4a" not in archive.namelist()
        manifest = json.loads(archive.read("manifest.json"))
    assert manifest["files"]["vocal"] is None
    assert verify_kpkg(result.output).ok


def test_vocal_is_mixed_when_original_is_missing(track_dir_no_original, tmp_path):
    result = _build(track_dir_no_original, tmp_path)
    assert result.vocal_stats["kind"] == "mixed"
    report = verify_kpkg(result.output)
    assert report.ok, report.errors


def test_package_without_any_vocal_stays_valid(track_dir_without_any_vocal, tmp_path):
    result = _build(track_dir_without_any_vocal, tmp_path)
    assert result.vocal_stats["enabled"] is False
    with zipfile.ZipFile(result.output) as archive:
        assert "vocal.m4a" not in archive.namelist()
    assert verify_kpkg(result.output).ok


def _tone(path, seconds):
    import subprocess

    subprocess.run(
        [
            "ffmpeg", "-v", "error", "-y", "-f", "lavfi",
            "-i", f"sine=frequency=440:duration={seconds}", "-ac", "1", str(path),
        ],
        check=True,
    )


def _package_with_drifted_vocal(tmp_path, vocal_seconds: float):
    accompaniment = tmp_path / "acc.wav"
    vocal = tmp_path / "voc.wav"
    _tone(accompaniment, 5.0)
    _tone(vocal, vocal_seconds)
    out = tmp_path / "drift.kpkg"
    with zipfile.ZipFile(out, "w") as archive:
        archive.writestr(
            "manifest.json",
            json.dumps(
                {
                    "schema_version": 1,
                    "song_id": "drift",
                    "title": "drift",
                    "duration_ms": 5000,
                    "files": {
                        "accompaniment": "acc.wav",
                        "vocal": "voc.wav",
                        "lyrics": "timeline.json",
                    },
                }
            ),
        )
        archive.writestr(
            "timeline.json",
            json.dumps(
                {
                    "lines": [
                        {
                            "start_ms": 0,
                            "end_ms": 4000,
                            "text": "x",
                            "words": [{"start_ms": 0, "end_ms": 1000, "text": "x"}],
                        }
                    ]
                }
            ),
        )
        archive.write(accompaniment, "acc.wav")
        archive.write(vocal, "voc.wav")
    return out


def test_vocal_drift_is_an_error(tmp_path):
    """上游 `(Padded)` 版比正常版长 3 秒；这类错位必须在打包时挡住。"""
    report = verify_kpkg(_package_with_drifted_vocal(tmp_path, 8.0))
    assert not report.ok
    assert any("错位" in error for error in report.errors)


def test_vocal_matching_duration_passes(tmp_path):
    report = verify_kpkg(_package_with_drifted_vocal(tmp_path, 5.0))
    assert report.ok, report.errors


# ---- 词轴对齐（ADR-012）---------------------------------------------------


def test_shifted_lyrics_are_auto_corrected(track_dir_shifted_lyrics, tmp_path):
    """LRC 对齐的是带 3 秒倒数的版本，打包时必须自动把词轴拉回来。

    真实事故：词轴整首晚 3000ms，所有结构检查全部通过，人耳却是灾难级的。
    """
    result = _build(track_dir_shifted_lyrics, tmp_path)
    with zipfile.ZipFile(result.output) as archive:
        timeline = json.loads(archive.read("timeline.json"))

    assert result.align_stats["enabled"]
    assert result.align_stats["offset_ms"] < 0, "应当把晚掉的词轴往前提"
    assert abs(abs(result.align_stats["offset_ms"]) - 3000) <= 60
    # 音频第一句在 500ms，纠正后行首应落回 500ms 附近
    assert abs(timeline["lines"][0]["start_ms"] - 500) <= 100
    assert result.manifest["lyrics_offset_ms"] == result.align_stats["offset_ms"]


def test_shifted_package_passes_verification(track_dir_shifted_lyrics, tmp_path):
    result = _build(track_dir_shifted_lyrics, tmp_path)
    report = verify_kpkg(result.output)
    assert report.ok, report.errors


def test_unaligned_package_is_rejected(track_dir_shifted_lyrics, tmp_path):
    """关掉对齐时，自检必须拦住这个包——这是原来漏掉的那一环。"""
    result = _build(track_dir_shifted_lyrics, tmp_path, align_lyrics=False)
    report = verify_kpkg(result.output)
    assert not report.ok
    assert any("不同源" in error for error in report.errors), report.errors
    assert report.info["align_head_share"] < 0.4


def _jpeg_size(data: bytes, tmp_path):
    """用 ffprobe 读图片尺寸，避免给打包器引入 Pillow 依赖。"""
    import subprocess

    path = tmp_path / "probe.jpg"
    path.write_bytes(data)
    proc = subprocess.run(
        [
            "ffprobe", "-v", "error",
            "-select_streams", "v:0",
            "-show_entries", "stream=width,height",
            "-of", "csv=p=0",
            str(path),
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    width, height = proc.stdout.strip().split(",")[:2]
    return int(width), int(height)


def test_cover_extracted_from_embedded_audio(track_dir_embedded_cover, tmp_path):
    result = _build(track_dir_embedded_cover, tmp_path)
    with zipfile.ZipFile(result.output) as archive:
        manifest = json.loads(archive.read("manifest.json"))
        data = archive.read(manifest["files"]["cover"])

    assert manifest["files"]["cover"] == "cover.jpg"
    assert result.cover_stats["from_embedded"] is True
    # 内嵌图 300×300，不该被放大；同时必须真的解出图而不是空文件。
    assert _jpeg_size(data, tmp_path) == (300, 300)


def test_cover_is_downscaled_to_640(track_dir, tmp_path):
    """4K 视频帧 / PNG 原图不该原样进包：列表缩略图只有 44px。"""
    import subprocess

    big = tmp_path / "big-cover.png"
    subprocess.run(
        [
            "ffmpeg", "-v", "error", "-y",
            "-f", "lavfi", "-i", "color=c=0x334455:s=3840x2160:d=1",
            "-frames:v", "1", str(big),
        ],
        check=True,
    )
    inputs = probe(track_dir, cover=big)
    result = build_kpkg(inputs, tmp_path / "big.kpkg")
    with zipfile.ZipFile(result.output) as archive:
        manifest = json.loads(archive.read("manifest.json"))
        data = archive.read(manifest["files"]["cover"])

    assert manifest["files"]["cover"] == "cover.jpg"
    width, height = _jpeg_size(data, tmp_path)
    assert max(width, height) == 640
    assert result.cover_stats["bytes"] < 100_000


def test_verify_warns_on_non_square_cover(track_dir, tmp_path):
    """16:9 的图缩完仍是 640×360——这是「选错图」最硬的机器可判特征（ADR-016）。"""
    import subprocess

    wide = tmp_path / "wide-frame.png"
    subprocess.run(
        [
            "ffmpeg", "-v", "error", "-y",
            "-f", "lavfi", "-i", "color=c=0x000000:s=3840x2160:d=1",
            "-frames:v", "1", str(wide),
        ],
        check=True,
    )
    inputs = probe(track_dir, cover=wide)
    result = build_kpkg(inputs, tmp_path / "wide.kpkg")

    report = verify_kpkg(result.output)

    assert report.info["cover_size"] == "640x360"
    assert any("不是方图" in warning for warning in report.warnings), report.warnings


def test_verify_accepts_square_cover(track_dir_embedded_cover, tmp_path):
    """300×300 的内嵌专辑图不该被误报。"""
    result = _build(track_dir_embedded_cover, tmp_path)

    report = verify_kpkg(result.output)

    assert report.info["cover_size"] == "300x300"
    assert not any("封面" in warning for warning in report.warnings), report.warnings
