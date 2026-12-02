//! 开发期校验工具：用端侧真实解析器打开一个 kpkg，打印摘要。
//!
//! 用途是打通「打包器输出 ↔ 端侧解析」的交叉验证，不参与 App 构建：
//!
//! ```bash
//! cargo run --quiet --example inspect_kpkg -- ../../dist/xxx.kpkg
//! ```

use std::path::PathBuf;
use std::process::ExitCode;

fn main() -> ExitCode {
    let Some(raw) = std::env::args().nth(1) else {
        eprintln!("用法：cargo run --example inspect_kpkg -- <song.kpkg>");
        return ExitCode::from(2);
    };
    let path = PathBuf::from(&raw);

    let info = match karaoke_core::read_info(&path) {
        Ok(info) => info,
        Err(error) => {
            eprintln!("打开失败：{error}");
            return ExitCode::FAILURE;
        }
    };

    let manifest = &info.manifest;
    println!("路径      : {raw}");
    println!("schema    : {}", manifest.schema_version);
    println!("song_id   : {}", manifest.song_id);
    println!("标题      : {}", manifest.title);
    println!("歌手      : {}", manifest.artist.clone().unwrap_or_else(|| "-".into()));
    println!("时长      : {} ms", manifest.duration_ms);
    println!("伴奏字节  : {}", info.accompaniment_bytes);
    match (manifest.files.vocal.as_deref(), info.vocal_bytes) {
        (Some(name), Some(bytes)) => println!("原唱轨    : {name} / {bytes} 字节"),
        _ => println!("原唱轨    : 缺失（端侧隐藏原唱/伴唱开关）"),
    }
    println!(
        "词轴      : {} 行 / {} 词",
        info.timeline.lines.len(),
        info.timeline.lines.iter().map(|line| line.words.len()).sum::<usize>()
    );

    for (index, line) in info.timeline.lines.iter().enumerate().take(3) {
        println!(
            "  行{index}: {}–{}ms 「{}」",
            line.start_ms, line.end_ms, line.text
        );
    }

    match &info.pitch {
        Some(pitch) => println!("参考音高  : {} 个音符", pitch.notes.len()),
        None => println!("参考音高  : 缺失（端侧降级为节奏评分）"),
    }

    match &info.score {
        Some(score) => {
            let voiced = score.pitch.iter().filter(|v| **v > 0).count();
            let ratio = if score.frame_count > 0 {
                voiced as f32 / score.frame_count as f32
            } else {
                0.0
            };
            println!(
                "评分参考  : {} 帧 @{}ms（首帧 {}ms）/ {} 句 / 发声帧 {:.0}%",
                score.frame_count,
                score.frame_ms,
                score.frame_offset_ms,
                score.phrases.len(),
                ratio * 100.0
            );
            if let Some(phrase) = score.phrases.iter().find(|p| p.voiced_ratio > 0.0) {
                let word = phrase.words.iter().find(|w| w.onset_ms.is_some());
                println!(
                    "  首个有声句: {}–{}ms 发声占比 {:.2} 起唱偏移 {:?}ms；首词偏移 {:?}ms",
                    phrase.start_ms,
                    phrase.end_ms,
                    phrase.voiced_ratio,
                    phrase.onset_ms,
                    word.and_then(|w| w.onset_ms)
                );
            }
            let mid = score.duration_ms / 2;
            println!(
                "  ref@{}ms: pitch={:?} energy={:?} dBFS",
                mid,
                score.pitch_at(mid),
                score.energy_at(mid)
            );
        }
        None => println!("评分参考  : 缺失（包内无 score.json）"),
    }

    // 端侧逐字渲染抽查：取第一行中点，确认 render 能给出词索引。
    let mid = info
        .timeline
        .lines
        .first()
        .map(|line| line.start_ms + (line.end_ms - line.start_ms) / 2)
        .unwrap_or(0);
    let state = karaoke_core::timeline::render_state(&info.timeline, mid);
    println!(
        "render@{}ms: line={:?} word={:?} progress={:.2} current={:?}",
        mid, state.line_index, state.word_index, state.word_progress, state.current_word
    );

    // 结构校验：行/词时间必须单调且不跨行，否则端侧高亮会跳。
    let mut problems = 0;
    let mut previous_end = 0;
    for (index, line) in info.timeline.lines.iter().enumerate() {
        if line.end_ms <= line.start_ms {
            eprintln!("  ✗ 行{index} end <= start");
            problems += 1;
        }
        if line.start_ms < previous_end {
            eprintln!("  ✗ 行{index} 与上一行重叠");
            problems += 1;
        }
        previous_end = line.end_ms;
        for (word_index, word) in line.words.iter().enumerate() {
            if word.end_ms <= word.start_ms {
                eprintln!("  ✗ 行{index} 词{word_index} end <= start");
                problems += 1;
            }
            if word.start_ms < line.start_ms || word.end_ms > line.end_ms {
                eprintln!("  ✗ 行{index} 词{word_index} 超出所在行");
                problems += 1;
            }
        }
    }

    if problems == 0 {
        println!("结论      : 通过（端侧解析无异常）");
        ExitCode::SUCCESS
    } else {
        println!("结论      : 发现 {problems} 处结构问题");
        ExitCode::FAILURE
    }
}
