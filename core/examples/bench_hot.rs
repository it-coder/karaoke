//! 热路径与一次性路径的微基准。
//!
//! 为什么不用 criterion：仓库在 exFAT 卷上且构建机可能离线，加一个只在
//! `cargo bench` 里用得到的大依赖不划算。这里用 `Instant` 手搓，输出
//! 单次调用耗时，量级判断够用，也不影响 `cargo test`。
//!
//! 用法：
//!   cargo run --release --example bench_hot -- /path/to/song.kpkg
//!
//! 关注三类数字：
//!   1. `open`  —— 打开包（解压 manifest + 词轴 + 评分参考）
//!   2. `render` —— 演唱期每 16ms 调一次的热路径
//!   3. `score`  —— 收尾一次的评分
use std::path::Path;
use std::time::Instant;

use karaoke_core::{kpkg, score, timeline};

fn main() {
    let path = std::env::args()
        .nth(1)
        .unwrap_or_else(|| "dist/tuichu-004-autalign.kpkg".to_string());

    println!("== bench: {path} ==");

    // ---- 一次性：打开包 ----------------------------------------------------
    let warmup = kpkg::read_info(Path::new(&path)).expect("open kpkg");
    let lines = warmup.timeline.lines.len();
    let words: usize = warmup.timeline.lines.iter().map(|l| l.words.len()).sum();
    let frames = warmup.score.as_ref().map(|s| s.pitch.len()).unwrap_or(0);
    println!(
        "包内容：{} 行 / {} 词 / score {} 帧 / 伴奏 {} KiB / 原唱 {}",
        lines,
        words,
        frames,
        warmup.accompaniment_bytes / 1024,
        warmup
            .vocal_bytes
            .map(|b| format!("{} KiB", b / 1024))
            .unwrap_or_else(|| "无".into())
    );

    const OPEN_RUNS: u32 = 10;
    let t = Instant::now();
    for _ in 0..OPEN_RUNS {
        std::hint::black_box(kpkg::read_info(Path::new(&path)).expect("open"));
    }
    let open_ms = t.elapsed().as_secs_f64() * 1000.0 / f64::from(OPEN_RUNS);
    println!("open        : {open_ms:8.2} ms/次（{OPEN_RUNS} 次均值）");

    // ---- 热路径：render_state ----------------------------------------------
    // 覆盖整首歌的时间轴：每首歌 60fps 采样一遍，统计平均与最坏单次。
    let duration: i64 = (warmup.manifest.duration_ms.max(1000)) as i64;
    const STEP_MS: i64 = 16;
    let positions: Vec<i64> = (0..=duration / STEP_MS).map(|i| i * STEP_MS).collect();

    // 预热：把字符串分配器与 CPU 缓存喂热。
    for &p in positions.iter().take(2000) {
        std::hint::black_box(timeline::render_state(&warmup.timeline, p.max(0) as u64));
    }

    let mut worst_us = 0u128;
    let mut total_us = 0u128;
    let t = Instant::now();
    for &p in &positions {
        let one = Instant::now();
        std::hint::black_box(timeline::render_state(&warmup.timeline, p.max(0) as u64));
        let us = one.elapsed().as_micros();
        total_us += us;
        if us > worst_us {
            worst_us = us;
        }
    }
    let n = positions.len() as f64;
    println!(
        "render      : {:8.3} us/次均值，最坏 {} us，整首 {} 帧共 {:.1} ms",
        total_us as f64 / n,
        worst_us,
        positions.len(),
        t.elapsed().as_secs_f64() * 1000.0
    );

    // ---- 一次性：评分 -------------------------------------------------------
    let ref_notes = warmup
        .pitch
        .as_ref()
        .map(|p| p.notes.clone())
        .unwrap_or_default();
    // 造一份 10Hz 的采样，模拟唱满整首。
    let samples: Vec<karaoke_core::UserPitchSample> = (0..duration / 100)
        .map(|i| karaoke_core::UserPitchSample {
            time_ms: (i as u64) * 100,
            midi: 60,
        })
        .collect();
    const SCORE_RUNS: u32 = 5;
    let t = Instant::now();
    for _ in 0..SCORE_RUNS {
        std::hint::black_box(score::score_lines(
            &ref_notes,
            &samples,
            &warmup.timeline.lines,
        ));
    }
    let score_ms = t.elapsed().as_secs_f64() * 1000.0 / f64::from(SCORE_RUNS);
    println!(
        "score       : {score_ms:8.2} ms/次（{} 采样，参考音高 {}）",
        samples.len(),
        if ref_notes.is_empty() { "缺失" } else { "有" }
    );

    // ---- 对照：定位当前行 --------------------------------------------
    // 只测最内层的"定位当前行"，确认二分之后的单次代价。
    const LOOKUP_RUNS: u32 = 200_000;
    let t = Instant::now();
    for i in 0..LOOKUP_RUNS {
        let pos = (i as i64 * 7) % duration;
        std::hint::black_box(timeline::active_line_index(&warmup.timeline, pos.max(0) as u64));
    }
    let linear_ns = t.elapsed().as_nanos() as f64 / f64::from(LOOKUP_RUNS);
    println!("line_lookup : {linear_ns:8.1} ns/次（{} 行，二分）", lines);
}
