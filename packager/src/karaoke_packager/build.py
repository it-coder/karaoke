"""组装 song.kpkg。

写入策略：JSON 走 deflate；伴奏与封面本身已是压缩格式，用 store 直接落盘，
避免为 0.1% 的体积付出几十秒 CPU。容器仍是标准 ZIP，端侧解析不受影响。

原唱轨（`vocal.m4a`）是唯一需要转码的条目：上游 `(Original)` 是 48kHz 的
wav/mp3，而伴奏是 44.1kHz，两条轨采样率必须一致，否则端侧切轨时解码器要
重新配置输出，切换会卡一下。
"""

from __future__ import annotations

import hashlib
import json
import re
import shutil
import tempfile
import zipfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from .align import align_timeline
from .audio import (
    downscale_cover,
    extract_embedded_cover,
    probe_audio_format,
    transcode_aac,
)
from .pitch import PitchExtraction, extract_notes
from .probe import TrackInputs
from .score import build_reference
from .timeline import TimelineParams, build_timeline

SCHEMA_VERSION = 1
#: 原唱轨码率。192k 立体声 AAC 在 3 分钟曲目上约 4.4MB，
#: 与原唱本身的听感需求匹配（它是导唱参考，不是母带交付）。
VOCAL_BITRATE = "192k"


@dataclass
class BuildResult:
    output: Path
    manifest: dict[str, Any]
    timeline_stats: dict[str, Any]
    pitch_stats: dict[str, Any] = field(default_factory=dict)
    vocal_stats: dict[str, Any] = field(default_factory=dict)
    score_stats: dict[str, Any] = field(default_factory=dict)
    align_stats: dict[str, Any] = field(default_factory=dict)
    cover_stats: dict[str, Any] = field(default_factory=dict)
    size_bytes: int = 0
    warnings: list[str] = field(default_factory=list)


def _prepare_cover(inputs: TrackInputs, workdir: Path) -> Path | None:
    """把封面准备成入库用的 640px JPEG，返回临时文件路径。

    来源优先级与 probe 一致：显式/命名封面图 → 音频内嵌封面。
    统一转码的理由见 [audio.downscale_cover]：4K 视频帧或 PNG 原图进包
    白占体积，而列表缩略图只有 44px。
    """
    target = workdir / "cover.jpg"
    if inputs.cover is not None:
        if downscale_cover(inputs.cover, target):
            return target
        # 转码失败就原样塞进去：宁可图大一点，也别让这首歌没封面。
        fallback = workdir / f"cover{inputs.cover.suffix.lower()}"
        shutil.copyfile(inputs.cover, fallback)
        return fallback
    if inputs.cover_audio is not None:
        if extract_embedded_cover(inputs.cover_audio, target):
            return target
    return None


def _slug(text: str) -> str:
    cleaned = re.sub(r"[^\w\u4e00-\u9fff]+", "-", text.strip().lower()).strip("-")
    return cleaned or "song"


def default_song_id(inputs: TrackInputs) -> str:
    basis = f"{inputs.artist or ''}|{inputs.title}".strip("|")
    digest = hashlib.sha1(basis.encode("utf-8")).hexdigest()[:8]
    return f"{_slug(inputs.title)}-{digest}"


def build_kpkg(
    inputs: TrackInputs,
    output: Path,
    *,
    song_id: str | None = None,
    with_pitch: bool = True,
    with_vocal: bool = True,
    with_score: bool = True,
    align_lyrics: bool = True,
    params: TimelineParams | None = None,
    sample_rate: int = 16000,
) -> BuildResult:
    timeline = build_timeline(inputs.lyrics.lines, inputs.duration_ms, params)

    pitch_notes: list[dict] = []
    pitch_stats: dict[str, Any] = {"enabled": False}
    extraction: PitchExtraction | None = None
    if with_pitch and inputs.vocals is not None:
        extraction = extract_notes(
            inputs.vocals, inputs.duration_ms, sample_rate=sample_rate
        )
        pitch_notes = extraction.notes
        pitch_stats = {"enabled": True, "source": str(inputs.vocals), **extraction.stats}
        if not pitch_notes:
            pitch_stats["warning"] = "人声轨未抽出任何音符，将退化为节奏评分"
    elif with_pitch and inputs.vocals is None:
        pitch_stats = {"enabled": False, "reason": "缺少人声 stem"}

    # ---- 词轴对齐（ADR-012）-----------------------------------------------
    # 转录器读的音频版本与打包选的音频版本可能差一个片头（真实事故是 Padded
    # 版的 3 秒倒数），那条时间轴会整首平移。这里用同一份 YIN 逐帧结果反推
    # 偏移量，顺手把「3…2…1…」这类纯数字装饰行剔掉。
    timeline_payload = timeline.timeline
    align_stats: dict[str, Any] = {"enabled": False}
    if not align_lyrics:
        align_stats = {"enabled": False, "reason": "已关闭（--no-align）"}
    else:
        frames = extraction.frames if extraction is not None else None
        outcome = align_timeline(frames, timeline.timeline, inputs.duration_ms)
        timeline_payload = outcome.timeline
        align_stats = outcome.stats
        if outcome.stats.get("dropped_decorative"):
            align_stats["dropped_decorative"] = outcome.stats["dropped_decorative"]
    # 摘要要报包内真实的行/词数：剔掉装饰行之后与 timeline.stats 会不一致。
    final_lines = timeline_payload.get("lines") or []
    timeline_stats = {
        **timeline.stats,
        "lines": len(final_lines),
        "words": sum(len(line.get("words") or []) for line in final_lines),
    }
    # ---- 评分参考数据 -----------------------------------------------------
    # 与 pitch.json 共用同一次 YIN 分析：逐帧曲线是「不能端侧重算」的那部分，
    # 但让它和量化音符分别跑两遍分析只会得到两份互相矛盾的参考。
    score_name: str | None = None
    score_json: str | None = None
    score_stats: dict[str, Any] = {"enabled": False}
    if not with_score:
        score_stats = {"enabled": False, "reason": "已关闭（--no-score）"}
    elif not with_pitch:
        # 两者共用同一次 YIN 分析，不做音高就没有逐帧数据可言。
        score_stats = {"enabled": False, "reason": "参考音高分析已关闭（--no-pitch）"}
    elif extraction is None or extraction.frames is None:
        score_stats = {"enabled": False, "reason": "缺少人声 stem，无法生成参考数据"}
    else:
        reference = build_reference(
            extraction.frames, timeline_payload, inputs.duration_ms
        )
        if reference is None:
            score_stats = {"enabled": False, "reason": "人声分析没有产出任何帧"}
        else:
            score_json = json.dumps(
                reference.payload, ensure_ascii=False, separators=(",", ":")
            )
            score_name = "score.json"
            score_stats = {**reference.stats, "json_bytes": len(score_json.encode("utf-8"))}

    warnings = list(inputs.warnings)
    tail_padded = int(score_stats.get("tail_padded_frames") or 0)
    if tail_padded > 5:
        warnings.append(
            f"人声分析比伴奏短 {tail_padded * score_stats['frame_ms']}ms，"
            "尾部参考数据已按静音补齐（人声 stem 可能被截尾）"
        )
    if align_stats.get("offset_ms"):
        warnings.append(
            f"词轴整体平移 {align_stats['offset_ms']:+d}ms"
            "（转录所用音频与打包伴奏的时间零点不同，已按人声起音对齐）"
        )
    elif align_stats.get("enabled") and abs(int(align_stats.get("best_offset_ms") or 0)) >= 120:
        warnings.append(
            f"检测到疑似词轴偏移 {align_stats['best_offset_ms']:+d}ms 但未采纳："
            f"{align_stats.get('reason', '判定为噪声')}"
        )
    if not align_stats.get("enabled"):
        warnings.append(
            "未做词轴对齐校验"
            + (f"（{align_stats.get('reason')}）" if align_stats.get("reason") else "")
        )

    # ---- 原唱轨 -----------------------------------------------------------
    # 采样率跟随伴奏：两条轨一致，端侧切轨时解码器无需重配。
    vocal_name: str | None = None
    vocal_stats: dict[str, Any] = {"enabled": False}
    # 封面也要落临时文件（转码 + 缩放），所以无条件建 tmpdir。
    tmpdir: str | None = tempfile.mkdtemp(prefix="kpkg-build-")
    vocal_source: Path | None = None
    try:
        if with_vocal and inputs.vocal_guide_kind != "none":
            target_rate = probe_audio_format(inputs.instrumental).sample_rate
            mixed = inputs.vocal_guide_kind == "mixed"
            source = inputs.instrumental if mixed else inputs.vocal_guide
            if source is None:
                raise RuntimeError("vocal_guide_kind 为 original 但缺少源文件，探测结果不自洽")
            vocal_source = Path(tmpdir) / "vocal.m4a"
            transcode_aac(
                source,
                vocal_source,
                sample_rate=target_rate,
                bitrate=VOCAL_BITRATE,
                mix_with=inputs.vocals if mixed else None,
            )
            vocal_name = "vocal.m4a"
            vocal_stats = {
                "enabled": True,
                "kind": inputs.vocal_guide_kind,
                "source": str(source)
                + (f" + {inputs.vocals}" if mixed else ""),
                "sample_rate": target_rate,
                "bitrate": VOCAL_BITRATE,
                "size_bytes": vocal_source.stat().st_size,
            }

        audio_suffix = inputs.instrumental.suffix.lower()
        audio_name = f"instrumental{audio_suffix}"
        cover_source = _prepare_cover(inputs, Path(tmpdir))
        cover_name: str | None = cover_source.name if cover_source else None
        cover_stats = {
            "enabled": cover_source is not None,
            "source": str(inputs.cover or inputs.cover_audio or ""),
            "from_embedded": inputs.cover is None and inputs.cover_audio is not None,
            "bytes": cover_source.stat().st_size if cover_source else 0,
        }

        manifest: dict[str, Any] = {
            "schema_version": SCHEMA_VERSION,
            "song_id": song_id or default_song_id(inputs),
            "title": inputs.title,
            "artist": inputs.artist,
            "duration_ms": int(inputs.duration_ms),
            # 词轴相对音频的自校准量，0 或缺省表示未平移。
            # 纯增量字段：老客户端忽略它，仍按平移后的 timeline.json 渲染。
            "lyrics_offset_ms": int(align_stats.get("offset_ms") or 0),
            "files": {
                "accompaniment": audio_name,
                "vocal": vocal_name,
                "score": score_name,
                "lyrics": "timeline.json",
                "pitch": "pitch.json" if pitch_notes else None,
                "cover": cover_name,
            },
        }

        output.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            archive.writestr(
                "manifest.json", json.dumps(manifest, ensure_ascii=False, indent=2)
            )
            archive.writestr(
                "timeline.json", json.dumps(timeline_payload, ensure_ascii=False)
            )
            if pitch_notes:
                archive.writestr(
                    "pitch.json", json.dumps({"notes": pitch_notes}, ensure_ascii=False)
                )
            if score_json is not None:
                archive.writestr("score.json", score_json)
            archive.write(inputs.instrumental, audio_name, compress_type=zipfile.ZIP_STORED)
            if vocal_source is not None and vocal_name is not None:
                archive.write(vocal_source, vocal_name, compress_type=zipfile.ZIP_STORED)
            if cover_name and cover_source is not None:
                archive.write(cover_source, cover_name, compress_type=zipfile.ZIP_STORED)
    finally:
        if tmpdir is not None:
            shutil.rmtree(tmpdir, ignore_errors=True)

    return BuildResult(
        output=output,
        manifest=manifest,
        timeline_stats=timeline_stats,
        pitch_stats=pitch_stats,
        vocal_stats=vocal_stats,
        score_stats=score_stats,
        align_stats=align_stats,
        cover_stats=cover_stats,
        size_bytes=output.stat().st_size,
        warnings=warnings,
    )
