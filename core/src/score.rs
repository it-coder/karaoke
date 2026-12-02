use crate::model::{LyricLine, PhraseScore, PitchNote, UserPitchSample};

/// 采样间隔基准，20ms 一个采样点。用于估算期望采样数。
const SAMPLE_INTERVAL_MS: u64 = 20;
/// 音准容差：±2 个半音（200 cents）记 0 分。
const TOLERANCE_SEMITONES: f32 = 2.0;
/// 总分权重：音准 70%，节奏 30%。
const PITCH_WEIGHT: f32 = 0.7;
const RHYTHM_WEIGHT: f32 = 0.3;

/// 查某一时刻的参考音高。
///
/// 早先的实现每个采样点都 `filter` 出一个 Vec 再 `sort_by` 选置信度最高的
/// 覆盖音符——一次评分里是「采样数 × 一个 Vec 分配 + 一次排序」。整首三四千
/// 个采样点、四十多行的实时评分要跑上万次分配，端侧 CPU 会直接顶上去。
/// 改成单次扫描不分配内存。
fn reference_midi_at(notes: &[PitchNote], time_ms: u64) -> Option<u8> {
    let mut best: Option<&PitchNote> = None;
    for note in notes {
        if time_ms >= note.start_ms && time_ms < note.end_ms {
            let replace = match best {
                None => true,
                Some(current) => note.confidence > current.confidence,
            };
            if replace {
                best = Some(note);
            }
        }
    }
    if let Some(note) = best {
        return Some(note.midi);
    }

    // 否则取中心点最近的音符，允许起音/收音的宽容。
    notes
        .iter()
        .min_by_key(|n| {
            let center = n.start_ms + (n.end_ms - n.start_ms) / 2;
            center.abs_diff(time_ms)
        })
        .map(|n| n.midi)
}

fn pitch_accuracy(user: u8, reference: u8) -> f32 {
    let diff = (user as i16 - reference as i16).abs() as f32;
    (1.0 - diff / TOLERANCE_SEMITONES).clamp(0.0, 1.0)
}

/// 对单个时间窗口评分。参考音高为空时音准分为 None，只算节奏分。
pub fn score_window(
    notes: &[PitchNote],
    samples: &[UserPitchSample],
    start_ms: u64,
    end_ms: u64,
) -> PhraseScore {
    let in_window: Vec<&UserPitchSample> = samples
        .iter()
        .filter(|s| s.time_ms >= start_ms && s.time_ms < end_ms)
        .collect();

    let duration = end_ms.saturating_sub(start_ms);
    let expected = (duration / SAMPLE_INTERVAL_MS) as usize;
    let rhythm_score = if expected == 0 {
        0.0
    } else {
        (in_window.len() as f32 / expected as f32).clamp(0.0, 1.0)
    };

    let pitch_score = if notes.is_empty() || in_window.is_empty() {
        None
    } else {
        let sum: f32 = in_window
            .iter()
            .filter_map(|s| reference_midi_at(notes, s.time_ms).map(|r| pitch_accuracy(s.midi, r)))
            .sum();
        let matched = in_window
            .iter()
            .filter(|s| reference_midi_at(notes, s.time_ms).is_some())
            .count();
        if matched == 0 {
            None
        } else {
            Some(sum / matched as f32)
        }
    };

    let total = match pitch_score {
        Some(p) => PITCH_WEIGHT * p + RHYTHM_WEIGHT * rhythm_score,
        None => rhythm_score,
    };

    PhraseScore {
        start_ms,
        end_ms,
        pitch_score,
        rhythm_score,
        total,
        sample_count: in_window.len(),
    }
}

/// 一行歌词是否值得计分。
///
/// 真实产物首行常是「3... 2... 1...」倒数，个别曲子还会残留「作词：…」这类
/// 制作信息行。这些行没人唱，按窗口算分只会稳定拿 0 分并拉低平均分
/// （S4-18）。判据很保守：**整行没有任何字母（含 CJK）**才算装饰行，
/// 所以「啊——」「Oh yeah」这类拟声、英文短句仍会正常计分。
fn is_singable(text: &str) -> bool {
    text.chars().any(|c| c.is_alphabetic())
}

/// 按歌词行逐行评分，供 UI 在句末展示。
///
/// 装饰行会被**整行跳过**，所以返回的条数可能少于歌词行数；调用方不要用
/// 下标去对应歌词行，两侧都靠 `start_ms` / `end_ms` 对齐。
pub fn score_lines(
    notes: &[PitchNote],
    samples: &[UserPitchSample],
    lines: &[LyricLine],
) -> Vec<PhraseScore> {
    lines
        .iter()
        .filter(|line| is_singable(&line.text))
        .map(|line| score_window(notes, samples, line.start_ms, line.end_ms))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn notes() -> Vec<PitchNote> {
        vec![
            PitchNote { start_ms: 1000, end_ms: 2000, midi: 60, confidence: 0.9 },
            PitchNote { start_ms: 2000, end_ms: 3000, midi: 62, confidence: 0.9 },
        ]
    }

    #[test]
    fn perfect_match_scores_one() {
        let samples: Vec<UserPitchSample> = (0..100)
            .map(|i| {
                let time_ms = 1000 + i * 20;
                UserPitchSample { time_ms, midi: if time_ms < 2000 { 60 } else { 62 } }
            })
            .collect();
        let score = score_window(&notes(), &samples, 1000, 3000);
        assert!((score.pitch_score.unwrap() - 1.0).abs() < 0.001);
        assert!((score.rhythm_score - 1.0).abs() < 0.001);
        assert!((score.total - 1.0).abs() < 0.001);
    }

    #[test]
    fn off_by_two_semitones_scores_zero_pitch() {
        let samples: Vec<UserPitchSample> = (0..50)
            .map(|i| UserPitchSample { time_ms: 1000 + i * 20, midi: if i < 25 { 62 } else { 64 } })
            .collect();
        let score = score_window(&notes(), &samples, 1000, 3000);
        assert!((score.pitch_score.unwrap() - 0.0).abs() < 0.001);
    }

    #[test]
    fn missing_reference_degrades_to_rhythm_only() {
        let samples = vec![UserPitchSample { time_ms: 1000, midi: 60 }];
        let score = score_window(&[], &samples, 1000, 2000);
        assert!(score.pitch_score.is_none());
        assert_eq!(score.total, score.rhythm_score);
    }

    #[test]
    fn no_samples_scores_zero() {
        let score = score_window(&notes(), &[], 1000, 3000);
        assert!(score.pitch_score.is_none());
        assert_eq!(score.total, 0.0);
        assert_eq!(score.sample_count, 0);
    }

    fn line(start_ms: u64, end_ms: u64, text: &str) -> LyricLine {
        LyricLine {
            start_ms,
            end_ms,
            text: text.to_string(),
            translation: None,
            words: Vec::new(),
        }
    }

    #[test]
    fn countdown_line_is_not_scored() {
        // 真实产物首行就是「3... 2... 1...」，没人会跟着唱。
        let lines = vec![
            line(0, 3000, "3... 2... 1..."),
            line(3000, 6000, "我退出单恋的剧本"),
        ];
        let scored = score_lines(&notes(), &[], &lines);
        assert_eq!(scored.len(), 1);
        assert_eq!(scored[0].start_ms, 3000);
    }

    #[test]
    fn credit_lines_stay_scored_because_core_cannot_tell_them_apart() {
        // 「作词：某某」里有汉字，core 无法与真实歌词区分，故保留。
        // 制作信息行由打包器按关键词丢弃（timeline.py 的 CREDIT_MARKERS），
        // 这里保持保守：宁可多算一行，也不能误删「啊——」这种真歌词。
        let lines = vec![
            line(0, 2000, "作词：某某"),
            line(2000, 4000, "月亮出来"),
        ];
        assert_eq!(score_lines(&notes(), &[], &lines).len(), 2);
    }

    #[test]
    fn vocable_and_english_lines_are_still_scored() {
        // 判据必须保守：只有整行没有任何字母才算装饰行。
        let lines = vec![
            line(0, 1000, "啊——"),
            line(1000, 2000, "Oh yeah"),
            line(2000, 3000, "。。。"),
        ];
        assert_eq!(score_lines(&notes(), &[], &lines).len(), 2);
    }
}
