"""命令行入口：probe / build / verify。"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from . import __version__
from .build import build_kpkg, default_song_id
from .probe import ProbeError, probe
from .timeline import TimelineParams
from .verify import format_report, verify_kpkg


def _print_inputs(inputs) -> None:
    summary = inputs.summary()
    print("探测结果：")
    for key in (
        "title",
        "artist",
        "instrumental",
        "instrumental_selection",
        "vocals",
        "vocal_guide",
        "vocal_guide_kind",
        "lrc",
        "cover",
        "duration_ms",
        "lyrics_mode",
        "lines",
        "words",
    ):
        print(f"  {key}: {summary[key]}")
    for warning in summary["warnings"]:
        print(f"  ! {warning}")


def _add_probe_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("track_dir", type=Path, help="karaoke-gen 产物目录（单曲目录或 job 目录）")
    parser.add_argument("--title", help="覆盖曲名（默认取目录名 / metadata.json）")
    parser.add_argument("--artist", help="覆盖歌手")
    parser.add_argument("--instrumental", type=Path, help="指定伴奏文件")
    parser.add_argument(
        "--selection",
        default="auto",
        choices=["auto", "clean", "with-backing"],
        help="伴奏版本偏好（auto 依次尝试 custom > clean > with_backing）",
    )
    parser.add_argument("--vocals", type=Path, help="指定人声 stem（用于抽取参考音高）")
    parser.add_argument(
        "--vocal-guide",
        type=Path,
        help="指定原唱（导唱）轨，通常是上游 `(Original)` 成品混音；默认自动探测",
    )
    parser.add_argument("--lrc", type=Path, help="指定歌词文件")
    parser.add_argument("--cover", type=Path, help="指定封面图")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="karaoke-packager",
        description="把 karaoke-gen 产物目录打包为 song.kpkg",
    )
    parser.add_argument("--version", action="version", version=f"karaoke-packager {__version__}")
    sub = parser.add_subparsers(dest="command", required=True)

    probe_parser = sub.add_parser("probe", help="只探测输入，不打包")
    _add_probe_args(probe_parser)
    probe_parser.add_argument("--json", action="store_true", help="输出 JSON")

    build_parser_ = sub.add_parser("build", help="打包为 .kpkg")
    _add_probe_args(build_parser_)
    build_parser_.add_argument("-o", "--output", type=Path, help="输出路径（默认 dist/<song_id>.kpkg）")
    build_parser_.add_argument("--song-id", help="覆盖 song_id")
    build_parser_.add_argument("--no-pitch", action="store_true", help="跳过参考音高抽取")
    build_parser_.add_argument(
        "--no-score",
        action="store_true",
        help="不写 score.json（逐帧音高/能量与发声段，后续评分要用；缺了就只能重打包补）",
    )
    build_parser_.add_argument(
        "--no-vocal", action="store_true", help="不打包原唱轨（包更小，但端侧没有原唱/伴唱切换）"
    )
    build_parser_.add_argument(
        "--no-align",
        action="store_true",
        help="跳过词轴与音频的自动对齐（默认会用参考音高反推偏移量并纠正）",
    )
    build_parser_.add_argument(
        "--sample-rate", type=int, default=16000, help="音高分析重采样率（默认 16000）"
    )
    build_parser_.add_argument("--word-gap-ms", type=int, default=60, help="词间气口（默认 60）")
    build_parser_.add_argument("--min-word-ms", type=int, default=120, help="词最短时长（默认 120）")
    build_parser_.add_argument(
        "--max-tail-ms", type=int, default=2500, help="行末词最大尾长（默认 2500）"
    )
    build_parser_.add_argument(
        "--default-tail-ms", type=int, default=800, help="行末词默认尾长（默认 800）"
    )
    build_parser_.add_argument(
        "--keep-credits",
        action="store_true",
        help="保留「作词/作曲」这类字幕行（默认丢弃：端侧按行评分，没人唱的行是必然的 0 分）",
    )
    build_parser_.add_argument("--json", action="store_true", help="输出 JSON")
    build_parser_.add_argument("--no-verify", action="store_true", help="打包后不做自检")

    verify_parser = sub.add_parser("verify", help="校验已有 .kpkg")
    verify_parser.add_argument("kpkg", type=Path)
    verify_parser.add_argument("--json", action="store_true")
    verify_parser.add_argument("--no-audio-check", action="store_true", help="跳过音频时长校验")

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.command == "probe":
        try:
            inputs = probe(
                args.track_dir,
                title=args.title,
                artist=args.artist,
                instrumental=args.instrumental,
                selection=args.selection,
                vocals=args.vocals,
                vocal_guide=args.vocal_guide,
                lrc=args.lrc,
                cover=args.cover,
            )
        except ProbeError as exc:
            print(f"探测失败：{exc}", file=sys.stderr)
            return 2
        if args.json:
            print(json.dumps(inputs.summary(), ensure_ascii=False, indent=2))
        else:
            _print_inputs(inputs)
        return 0

    if args.command == "build":
        try:
            inputs = probe(
                args.track_dir,
                title=args.title,
                artist=args.artist,
                instrumental=args.instrumental,
                selection=args.selection,
                vocals=args.vocals,
                vocal_guide=args.vocal_guide,
                lrc=args.lrc,
                cover=args.cover,
            )
        except ProbeError as exc:
            print(f"探测失败：{exc}", file=sys.stderr)
            return 2

        if not args.json:
            _print_inputs(inputs)

        params = TimelineParams(
            word_gap_ms=args.word_gap_ms,
            min_word_ms=args.min_word_ms,
            max_tail_ms=args.max_tail_ms,
            default_tail_ms=args.default_tail_ms,
            drop_credits=not args.keep_credits,
        )
        output = args.output or Path("dist") / f"{args.song_id or default_song_id(inputs)}.kpkg"
        result = build_kpkg(
            inputs,
            output,
            song_id=args.song_id,
            with_pitch=not args.no_pitch,
            with_vocal=not args.no_vocal,
            with_score=not args.no_score,
            align_lyrics=not args.no_align,
            params=params,
            sample_rate=args.sample_rate,
        )

        report = None
        if not args.no_verify:
            report = verify_kpkg(result.output)

        if args.json:
            payload = {
                "output": str(result.output),
                "manifest": result.manifest,
                "timeline": result.timeline_stats,
                "pitch": result.pitch_stats,
                "vocal": result.vocal_stats,
                "score": result.score_stats,
                "align": result.align_stats,
                "cover": result.cover_stats,
                "size_bytes": result.size_bytes,
                "warnings": result.warnings,
                "verify": None
                if report is None
                else {
                    "ok": report.ok,
                    "errors": report.errors,
                    "warnings": report.warnings,
                    "info": report.info,
                },
            }
            print(json.dumps(payload, ensure_ascii=False, indent=2))
        else:
            print(f"\n已生成 {result.output}（{result.size_bytes / 1024 / 1024:.1f} MB）")
            print(
                "  时间轴：{lines} 行 / {words} 词，行末尾长裁剪 {trimmed_tails} 处，"
                "重叠修正 {overlap_fixes} 处，丢弃制作信息行 {dropped_credits} 行".format(
                    **result.timeline_stats
                )
            )
            if result.pitch_stats.get("enabled"):
                print(
                    "  参考音高：{notes} 个音符，有效帧占比 {valid_ratio}，覆盖率 {coverage_ratio}，"
                    "八度修正 {octave_fixed} 帧".format(**result.pitch_stats)
                )
                if result.pitch_stats.get("warning"):
                    print(f"  ! {result.pitch_stats['warning']}")
            else:
                print(f"  参考音高：未生成（{result.pitch_stats.get('reason', '已关闭')}）")
            score_stats = result.score_stats
            if score_stats.get("enabled"):
                print(
                    "  评分参考：{frames} 帧 / {phrases} 句 / {words} 词，"
                    "发声帧占比 {voiced_ratio}，起唱锚点 {word_onsets}，"
                    "静音行 {silent_phrases}，{size:.1f} KB".format(
                        size=score_stats["json_bytes"] / 1024, **score_stats
                    )
                )
            else:
                print(f"  评分参考：未生成（{score_stats.get('reason', '已关闭')}）")
            align_stats = result.align_stats
            if align_stats.get("enabled"):
                offset = int(align_stats.get("offset_ms") or 0)
                dropped = align_stats.get("dropped_decorative") or []
                print(
                    "  词轴对齐：句首命中 {hits_best}/{phrases}，距离中位 {median:.0f}ms，"
                    "偏移 {offset:+d}ms{note}".format(
                        hits_best=align_stats.get("hits_best", 0),
                        phrases=align_stats.get("phrases", 0),
                        median=align_stats.get("median_dist_best_ms", 0),
                        offset=offset,
                        note="" if offset else "（无需校正）",
                    )
                )
                if dropped:
                    print(f"    剔除装饰行 {len(dropped)} 行：{' / '.join(dropped)}")
            else:
                print(f"  词轴对齐：未执行（{align_stats.get('reason', '已关闭')}）")
            cover_stats = result.cover_stats
            if cover_stats.get("enabled"):
                # 标明图是哪来的：内嵌抽的和目录里拿的，出问题时排查方向完全不同。
                origin = "音频内嵌" if cover_stats.get("from_embedded") else "目录图片"
                print(
                    "  封面：{origin} · {size:.0f} KB · {source}".format(
                        origin=origin,
                        size=cover_stats.get("bytes", 0) / 1024,
                        source=Path(str(cover_stats.get("source") or "")).name,
                    )
                )
            else:
                print("  封面：未找到")
            if result.vocal_stats.get("enabled"):
                print(
                    "  原唱轨：{kind} · {sample_rate}Hz · {bitrate} · {size:.1f} MB".format(
                        size=result.vocal_stats["size_bytes"] / 1024 / 1024,
                        **result.vocal_stats,
                    )
                )
            else:
                print("  原唱轨：未打包")
            if report is not None:
                print()
                print(format_report(report))

        if report is not None and not report.ok:
            return 1
        return 0

    if args.command == "verify":
        report = verify_kpkg(args.kpkg, check_audio=not args.no_audio_check)
        if args.json:
            print(
                json.dumps(
                    {
                        "ok": report.ok,
                        "errors": report.errors,
                        "warnings": report.warnings,
                        "info": report.info,
                    },
                    ensure_ascii=False,
                    indent=2,
                )
            )
        else:
            print(format_report(report))
        return 0 if report.ok else 1

    parser.error("未知命令")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
