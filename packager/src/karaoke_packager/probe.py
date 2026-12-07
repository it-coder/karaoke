"""输入探测：在一个 karaoke-gen 产物目录里找出打包所需的文件。

需要同时兼容两种目录布局：

- 云端 job：`jobs/<id>/stems/instrumental_clean.flac`、`jobs/<id>/lyrics/<name> (Karaoke).lrc`
- 本地 CLI：`<Artist> - <Title>/<Artist> - <Title> (Instrumental <model>).flac`、`.../lyrics/`

因此这里靠**文件名打分**而不是固定路径。探测结果可用 CLI 参数逐项覆盖。
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from pathlib import Path

from .audio import has_embedded_cover, probe_duration_ms
from .lrc import ParsedLyrics, parse_lrc_file

AUDIO_EXTS = {".flac", ".wav", ".mp3", ".ogg", ".m4a", ".aac", ".opus", ".aiff", ".aif"}
IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp"}
META_FILES = ("metadata.json", "job.json", "info.json", "track.json")
SKIP_DIRS = {"version-", "cache", ".git", "node_modules", "review-audio", "preview"}
MAX_DEPTH = 3


@dataclass
class TrackInputs:
    track_dir: Path
    title: str
    artist: str | None
    instrumental: Path
    selection: str
    vocals: Path | None
    lrc: Path
    cover: Path | None
    duration_ms: int
    lyrics: ParsedLyrics
    #: 带内嵌封面的音频源。`cover` 为空时由它兜底（真专辑图通常在
    #: `(Original)` 里，而不是目录里那张视频标题帧）。
    cover_audio: Path | None = None
    #: 原唱（导唱）轨源文件。上游 `(Original)` 是成品混音，直接用；
    #: 缺失时为 None，由 build 用 `instrumental + vocals` 现场混音兜底。
    vocal_guide: Path | None = None
    #: "original" = 上游成品混音；"mixed" = 伴奏+人声混音；"none" = 无原唱
    vocal_guide_kind: str = "none"
    warnings: list[str] = field(default_factory=list)

    def summary(self) -> dict:
        return {
            "track_dir": str(self.track_dir),
            "title": self.title,
            "artist": self.artist,
            "instrumental": str(self.instrumental),
            "instrumental_selection": self.selection,
            "vocals": str(self.vocals) if self.vocals else None,
            "vocal_guide": str(self.vocal_guide) if self.vocal_guide else None,
            "vocal_guide_kind": self.vocal_guide_kind,
            "lrc": str(self.lrc),
            "cover": str(self.cover) if self.cover else None,
            "cover_audio": str(self.cover_audio) if self.cover_audio else None,
            "duration_ms": self.duration_ms,
            "lyrics_mode": self.lyrics.mode,
            "lines": len(self.lyrics.lines),
            "words": sum(len(line.words) for line in self.lyrics.lines),
            "warnings": self.warnings + self.lyrics.warnings,
        }


class ProbeError(RuntimeError):
    pass


def _iter_files(root: Path) -> list[Path]:
    files: list[Path] = []
    for path in root.rglob("*"):
        if not path.is_file():
            continue
        relative = path.relative_to(root)
        if len(relative.parts) > MAX_DEPTH:
            continue
        if any(part.startswith(".") for part in relative.parts):
            continue
        if any(part.startswith(skip) for part in relative.parts[:-1] for skip in SKIP_DIRS):
            continue
        files.append(path)
    return files


WITH_BACKING_MARKERS = ("with_backing", "with backing", "+bv", "+ bv", "backing_vocals")


def _is_with_backing(name: str) -> bool:
    """上游把带伴唱的伴奏命名成 `(Instrumental +BV <model>).flac`。"""
    return any(marker in name for marker in WITH_BACKING_MARKERS)


def _score_instrumental(path: Path) -> int:
    name = path.stem.lower()
    if "inst" not in name and "instrumental" not in name:
        return -1
    # `(Padded)` 是给视频片头补齐静音的版本：实测比原始伴奏长整整 3 秒，
    # 用它整首歌的词轴会晚 3 秒。默认永不选择，只能用 --instrumental 显式指定。
    if "padded" in name:
        return -1
    if "backing" in name and "instrumental" not in name:
        return -1
    score = 2
    if "custom" in name:
        score += 12
    elif _is_with_backing(name):
        # 与上游默认一致：纯净伴奏优先，带伴唱只是备选。
        score += 4
    else:
        # 注意「没有 clean 字样」不等于带伴唱，上游纯净版叫
        # `(Instrumental <model>).flac`，要按纯净版对待。
        score += 8
    return score


def _selection_of(path: Path) -> str:
    name = path.stem.lower()
    if "custom" in name:
        return "custom"
    if _is_with_backing(name):
        return "with_backing"
    return "clean"


def _score_vocals(path: Path) -> int:
    name = path.stem.lower()
    if "backing" in name or "with_vocals" in name or "with vocals" in name:
        return -1
    if "lead_vocals" in name or "lead vocal" in name:
        return 12
    if "vocals_clean" in name:
        return 10
    if "vocals" in name or "vocal" in name or " (vocals" in name:
        return 6
    return -1


# 原唱轨转码前优先用无损源：`(Original).wav` 35MB 但转 AAC 只需几秒，
# 用 mp3 当源等于把一次有损压缩再压一次。
VOCAL_GUIDE_EXT_PRIORITY = {
    ".wav": 4,
    ".flac": 3,
    ".aiff": 3,
    ".aif": 3,
    ".m4a": 2,
    ".mp3": 1,
    ".ogg": 1,
    ".opus": 0,
}


def _score_vocal_guide(path: Path) -> int:
    """原唱（导唱）轨打分。注意与 `_score_vocals` 的用途完全不同：

    - `_score_vocals` 找的是**纯人声 stem**，给 YIN 抽参考音高；
    - 这里找的是**带伴奏的成品混音**，端侧切"原唱"时直接整轨播放。

    两者绝不能混用：把纯人声当原唱播，用户切过去只会听到清唱，伴奏消失。
    """
    if path.suffix.lower() not in AUDIO_EXTS:
        return -1
    name = path.stem.lower()
    # 视频产物（(Karaoke).mp4 / (With Vocals).mp4）不在 AUDIO_EXTS 里，
    # 但上游也可能导出 .m4a 容器，所以这里再挡一道。
    if "with vocals" in name or "with_vocals" in name or "(karaoke)" in name:
        return -1
    if "instrumental" in name or "inst " in name:
        return -1
    if "(original)" in name or name.strip() == "original":
        return 12
    if "original" in name:
        return 10
    return -1


def _score_lrc(path: Path, head: str) -> int:
    score = 0
    name = path.stem.lower()
    if "(karaoke)" in name:
        score += 5
    # `lyrics/` 是 karaoke-gen 写最终修正版的目录；根目录可能残留上一轮的旧文件
    # （实测同一目录下两份 .lrc 内容完全不同），所以这里给足权重。
    if "lyrics" in path.parts:
        score += 6
    if "[re:midico]" in head.lower():
        score += 6
    score += min(head.count("]1:"), 50) // 5
    if "translat" in name or name.endswith("_en"):
        score -= 4
    return score


#: 明确表示"这是封面"的文件名（不含扩展名）。
COVER_STEMS = {"cover", "folder", "front", "album", "artwork"}

#: karaoke-gen 产出的视频帧。它们是 4K 16:9 的黑底字幕卡，不是专辑封面：
#: 列表缩略图是 1:1，裁进去会把歌名切掉；更糟的是这类帧由视频渲染器用字幕
#: 字体画字，字体缺字时整张就是方框（真实事故：「泡沫」的 Title 帧两个字
#: 全是 tofu，端侧原样显示成两张"错误图"）。所以一律不当封面。
VIDEO_FRAME_HINTS = ("title", "end", "final", "karaoke", "preview", "intro")

#: 可能内嵌封面的音频后缀。伴奏 stem 是从原曲切出来的，通常不带；
#: `(Original)` 与原始 mp3/flac 才带。
COVER_AUDIO_EXTS = {".mp3", ".flac", ".m4a", ".wav", ".ogg", ".opus", ".aiff", ".aif"}


def _score_cover(path: Path) -> int:
    """给图片候选打分。`<=0` 表示不该当封面。"""
    stem = path.stem.lower()
    if any(hint in stem for hint in VIDEO_FRAME_HINTS):
        return -10
    if stem in COVER_STEMS:
        score = 10
    elif "cover" in stem or "album" in stem or "artwork" in stem:
        score = 4
    else:
        # 目录里随手放的照片不该被当成封面：宁可没有图，也不要放错图。
        return -1
    if path.suffix.lower() in {".jpg", ".jpeg"}:
        score += 2
    return score


def _find_cover_audio(files: list[Path]) -> Path | None:
    """找一个带内嵌封面的音频文件。

    优先 `(Original)`——它是上游成品混音，元数据（含封面）最完整；其次是
    其它音频按体积降序（伴奏 stem 体积小且通常没有封面，排在最后自然跳过）。
    """
    candidates = [path for path in files if path.suffix.lower() in COVER_AUDIO_EXTS]
    candidates.sort(
        key=lambda path: (0 if "original" in path.stem.lower() else 1, -path.stat().st_size)
    )
    for path in candidates:
        try:
            if has_embedded_cover(path):
                return path
        except OSError:
            continue
    return None


def _read_meta(root: Path) -> dict:
    for name in META_FILES:
        path = root / name
        if not path.is_file():
            continue
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            continue
        if isinstance(data, dict):
            return data
    return {}


def _meta_field(meta: dict, *keys: str) -> str | None:
    for key in keys:
        value = meta.get(key)
        if isinstance(value, str) and value.strip():
            return value.strip()
    return None


def _split_dir_name(name: str) -> tuple[str | None, str]:
    if " - " in name:
        artist, title = name.split(" - ", 1)
        return artist.strip() or None, title.strip()
    return None, name.strip()


KARAOKE_SUFFIX_RE = re.compile(r"\s*[\(\[](karaoke|伴奏|instrumental)[\)\]]\s*$", re.IGNORECASE)
OPAQUE_NAME_RE = re.compile(r"^[0-9a-f][0-9a-f\-]{5,}$|^[a-z]+-?\d+$", re.IGNORECASE)


def _from_lrc_name(path: Path) -> tuple[str | None, str | None]:
    """从 `Artist - Title (Karaoke).lrc` 反推歌手与曲名。

    云端 job 目录名是 UUID，目录名不可用作曲名，这个来源比目录名可靠。
    """
    stem = KARAOKE_SUFFIX_RE.sub("", path.stem).strip()
    if not stem:
        return None, None
    if " - " in stem:
        artist, title = stem.split(" - ", 1)
        return artist.strip() or None, title.strip() or None
    return None, stem or None


def probe(
    track_dir: Path,
    *,
    title: str | None = None,
    artist: str | None = None,
    instrumental: Path | None = None,
    selection: str = "auto",
    vocals: Path | None = None,
    vocal_guide: Path | None = None,
    lrc: Path | None = None,
    cover: Path | None = None,
) -> TrackInputs:
    track_dir = Path(track_dir).expanduser()
    if not track_dir.is_dir():
        raise ProbeError(f"不是一个目录：{track_dir}")

    files = _iter_files(track_dir)
    if not files:
        raise ProbeError(f"目录为空：{track_dir}")

    warnings: list[str] = []

    # ---- 伴奏 -------------------------------------------------------------
    if instrumental is not None:
        chosen_instrumental = Path(instrumental).expanduser()
        if not chosen_instrumental.is_file():
            raise ProbeError(f"指定的伴奏不存在：{chosen_instrumental}")
        chosen_selection = _selection_of(chosen_instrumental)
    else:
        candidates = [(path, _score_instrumental(path)) for path in files]
        candidates = [(path, score) for path, score in candidates if score >= 0]
        if selection != "auto":
            mapping = {"clean": "clean", "with-backing": "with_backing", "with_backing": "with_backing"}
            wanted = mapping.get(selection, selection)
            filtered = [item for item in candidates if _selection_of(item[0]) == wanted]
            if filtered:
                candidates = filtered
            else:
                warnings.append(f"未找到 {selection} 伴奏，已退回自动选择")
        if not candidates:
            raise ProbeError(
                "未找到伴奏文件（期望 instrumental_clean / instrumental_with_backing / custom_instrumental）"
            )
        chosen_instrumental = max(candidates, key=lambda item: item[1])[0]
        chosen_selection = _selection_of(chosen_instrumental)

    # ---- 人声 -------------------------------------------------------------
    chosen_vocals: Path | None
    if vocals is not None:
        chosen_vocals = Path(vocals).expanduser()
        if not chosen_vocals.is_file():
            raise ProbeError(f"指定的人声不存在：{chosen_vocals}")
    else:
        vocals_candidates = [(path, _score_vocals(path)) for path in files]
        vocals_candidates = [(path, score) for path, score in vocals_candidates if score >= 0]
        chosen_vocals = (
            max(vocals_candidates, key=lambda item: item[1])[0] if vocals_candidates else None
        )
        if chosen_vocals is None:
            warnings.append("未找到人声 stem，pitch.json 将缺失，端侧降级为节奏评分")

    # ---- 原唱（导唱）轨 ---------------------------------------------------
    # 端侧"原唱/伴唱"开关播的是完整混音，不是纯人声：所以这里优先上游
    # `(Original)`，拿不到才用伴奏 + lead_vocals 现场混。
    chosen_vocal_guide: Path | None
    vocal_guide_kind: str
    if vocal_guide is not None:
        chosen_vocal_guide = Path(vocal_guide).expanduser()
        if not chosen_vocal_guide.is_file():
            raise ProbeError(f"指定的原唱轨不存在：{chosen_vocal_guide}")
        vocal_guide_kind = "original"
    else:
        guide_candidates = [(path, _score_vocal_guide(path)) for path in files]
        guide_candidates = [(path, score) for path, score in guide_candidates if score >= 0]
        if guide_candidates:
            chosen_vocal_guide = max(
                guide_candidates,
                key=lambda item: (
                    item[1],
                    VOCAL_GUIDE_EXT_PRIORITY.get(item[0].suffix.lower(), 0),
                ),
            )[0]
            vocal_guide_kind = "original"
            if chosen_vocal_guide.suffix.lower() in {".mp3", ".ogg", ".opus"}:
                warnings.append(
                    f"原唱轨源为有损 {chosen_vocal_guide.suffix}，转 AAC 会二次压缩"
                )
        elif chosen_vocals is not None:
            chosen_vocal_guide = None
            vocal_guide_kind = "mixed"
            warnings.append(
                "未找到 (Original) 成品混音，原唱轨将由伴奏 + 人声 stem 现场混音（音质弱于原混音）"
            )
        else:
            chosen_vocal_guide = None
            vocal_guide_kind = "none"
            warnings.append("既无 (Original) 也无可用人声 stem，包内将不含原唱轨")

    # ---- 歌词 -------------------------------------------------------------
    if lrc is not None:
        chosen_lrc = Path(lrc).expanduser()
        if not chosen_lrc.is_file():
            raise ProbeError(f"指定的歌词文件不存在：{chosen_lrc}")
    else:
        lrc_candidates = []
        for path in files:
            if path.suffix.lower() != ".lrc":
                continue
            try:
                head = path.read_text(encoding="utf-8", errors="replace")[:4096]
            except OSError:
                continue
            lrc_candidates.append((path, _score_lrc(path, head)))
        if not lrc_candidates:
            raise ProbeError("未找到 .lrc 歌词文件（词级时间轴的唯一来源）")
        chosen_lrc = max(lrc_candidates, key=lambda item: item[1])[0]
        if len(lrc_candidates) > 1:
            # 同目录下可能有上一轮残留的旧歌词，内容与成品完全不同。
            # 选错等于整首歌词错位，所以这里必须显式提示。
            try:
                chosen_bytes = chosen_lrc.read_bytes()
            except OSError:
                chosen_bytes = None
            diverged: list[str] = []
            for path, _ in lrc_candidates:
                if path == chosen_lrc or chosen_bytes is None:
                    continue
                try:
                    if path.read_bytes() != chosen_bytes:
                        # 两份同名文件可能在根目录与 lyrics/ 下，必须带上目录才看得懂
                        diverged.append(str(path.relative_to(track_dir)))
                except (OSError, ValueError):
                    continue
            detail = f"，其中与 {len(diverged)} 份内容不同（可能残留旧版本）：{', '.join(diverged)}" if diverged else "，内容一致"
            try:
                chosen_label = str(chosen_lrc.relative_to(track_dir))
            except ValueError:
                chosen_label = chosen_lrc.name
            warnings.append(
                f"存在 {len(lrc_candidates)} 个 .lrc，已选用 {chosen_label}{detail}"
            )

    # ---- 封面 -------------------------------------------------------------
    # 优先级：显式 --cover → 目录里明确命名的封面图 → 音频内嵌封面 → 无。
    # 视频标题帧不参与（见 VIDEO_FRAME_HINTS）。
    chosen_cover: Path | None = None
    chosen_cover_audio: Path | None = None
    if cover is not None:
        chosen_cover = Path(cover).expanduser()
        if not chosen_cover.is_file():
            raise ProbeError(f"指定的封面不存在：{chosen_cover}")
    else:
        covers = [
            (path, _score_cover(path)) for path in files if path.suffix.lower() in IMAGE_EXTS
        ]
        covers = [(path, score) for path, score in covers if score > 0]
        if covers:
            chosen_cover = max(covers, key=lambda item: item[1])[0]
        else:
            chosen_cover_audio = _find_cover_audio(files)

    # ---- 元数据 -----------------------------------------------------------
    # 优先级：CLI > metadata.json > 歌词文件名 > 目录名。
    # 云端 job 目录名是 UUID，所以歌词文件名比目录名更可信。
    meta = _read_meta(track_dir)
    dir_artist, dir_title = _split_dir_name(track_dir.name)
    lrc_artist, lrc_title = _from_lrc_name(chosen_lrc)
    if OPAQUE_NAME_RE.match(dir_title):
        dir_artist, dir_title = None, None

    resolved_title = (
        title
        or _meta_field(meta, "title", "song_title", "track_title")
        or lrc_title
        or dir_title
    )
    resolved_artist = (
        artist
        or _meta_field(meta, "artist", "singer", "track_artist")
        or lrc_artist
        or dir_artist
    )
    if not resolved_title:
        raise ProbeError("无法确定曲名，请用 --title 指定")

    lyrics = parse_lrc_file(chosen_lrc)
    duration_ms = probe_duration_ms(chosen_instrumental)

    if not lyrics.lines:
        raise ProbeError(f"歌词文件解析后没有任何行：{chosen_lrc}")

    last_word_start = lyrics.lines[-1].words[-1].start_ms
    if last_word_start > duration_ms:
        warnings.append(
            f"最后一个词的时间 {last_word_start}ms 超出伴奏时长 {duration_ms}ms，"
            "可能歌词与伴奏不是同一条音轨"
        )

    return TrackInputs(
        track_dir=track_dir,
        title=resolved_title,
        artist=resolved_artist,
        instrumental=chosen_instrumental,
        selection=chosen_selection,
        vocals=chosen_vocals,
        lrc=chosen_lrc,
        cover=chosen_cover,
        cover_audio=chosen_cover_audio,
        duration_ms=duration_ms,
        lyrics=lyrics,
        vocal_guide=chosen_vocal_guide,
        vocal_guide_kind=vocal_guide_kind,
        warnings=warnings,
    )
