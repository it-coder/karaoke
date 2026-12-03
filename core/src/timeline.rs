use crate::model::{LyricLine, LyricTimeline, LyricWord};

/// 当前所在行索引。position 落在行区间内（含起点、不含终点）时命中。
///
/// 词轴按 start_ms 升序（打包器生成时已保证），所以用二分找「最后一个
/// start <= position」的行。演唱期每 16ms 调一次，线性扫描在 42 行的歌里
/// 只要 9ns 不算问题，但换成二分后单次代价与歌词行数脱钩，长歌、多语种
/// 字幕或将来逐句叠加翻译时不会悄悄变慢。
pub fn active_line_index(timeline: &LyricTimeline, position_ms: u64) -> Option<usize> {
    let lines = &timeline.lines;
    let index = last_started(lines.len(), |i| lines[i].start_ms, position_ms)?;
    if position_ms < lines[index].end_ms {
        Some(index)
    } else {
        None
    }
}

/// 当前所在词在行内的索引。语义与 [active_line_index] 一致。
pub fn active_word_index(line: &LyricLine, position_ms: u64) -> Option<usize> {
    let words = &line.words;
    let index = last_started(words.len(), |i| words[i].start_ms, position_ms)?;
    if position_ms < words[index].end_ms {
        Some(index)
    } else {
        None
    }
}

/// 在升序的起点序列里找最后一个 `<= position` 的下标。
///
/// 用 `start_at` 闭包按下标取值，而不是把起点复制成 Vec——热路径上不留分配。
fn last_started<F>(len: usize, start_at: F, position_ms: u64) -> Option<usize>
where
    F: Fn(usize) -> u64,
{
    if len == 0 {
        return None;
    }
    let mut lo = 0usize;
    let mut hi = len;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if start_at(mid) <= position_ms {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    lo.checked_sub(1)
}

/// 词的逐字高亮进度，0.0 到 1.0，供 UI 做扫光效果。
pub fn word_progress(word: &LyricWord, position_ms: u64) -> f32 {
    if word.end_ms <= word.start_ms {
        return if position_ms >= word.end_ms { 1.0 } else { 0.0 };
    }
    let elapsed = position_ms.saturating_sub(word.start_ms) as f32;
    let total = (word.end_ms - word.start_ms) as f32;
    (elapsed / total).clamp(0.0, 1.0)
}

#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub struct RenderState {
    pub line_index: Option<usize>,
    pub word_index: Option<usize>,
    pub word_progress: f32,
    pub line_text: Option<String>,
    pub current_word: Option<String>,
}

/// 一帧歌词渲染所需的全部信息。
pub fn render_state(timeline: &LyricTimeline, position_ms: u64) -> RenderState {
    let line_index = active_line_index(timeline, position_ms);
    let (line_text, word_index, word_progress, current_word) = match line_index {
        Some(i) => {
            let line = &timeline.lines[i];
            let wi = active_word_index(line, position_ms);
            let (p, text) = match wi {
                Some(w) => (word_progress(&line.words[w], position_ms), Some(line.words[w].text.clone())),
                None => (0.0, None),
            };
            (Some(line.text.clone()), wi, p, text)
        }
        None => (None, None, 0.0, None),
    };

    RenderState {
        line_index,
        word_index,
        word_progress,
        line_text,
        current_word,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn timeline() -> LyricTimeline {
        LyricTimeline {
            lines: vec![LyricLine {
                start_ms: 1000,
                end_ms: 4000,
                text: "测试歌词".into(),
                translation: None,
                words: vec![
                    LyricWord { start_ms: 1000, end_ms: 2000, text: "测".into(), confidence: None },
                    LyricWord { start_ms: 2000, end_ms: 3000, text: "试".into(), confidence: None },
                    LyricWord { start_ms: 3000, end_ms: 4000, text: "词".into(), confidence: None },
                ],
            }],
        }
    }

    /// 二分与原来的线性扫描必须完全等价，尤其是这些边界：
    /// 前奏（早于第一行）、行起点、行末（不含）、气口、末行之后。
    #[test]
    fn binary_search_matches_linear_scan() {
        let t = LyricTimeline {
            lines: (0..50)
                .map(|i| LyricLine {
                    start_ms: 1000 + i * 2000,
                    end_ms: 1000 + i * 2000 + 1500,
                    text: format!("第{i}句"),
                    translation: None,
                    words: vec![
                        LyricWord { start_ms: 1000 + i * 2000, end_ms: 1000 + i * 2000 + 700, text: "a".into(), confidence: None },
                        LyricWord { start_ms: 1000 + i * 2000 + 700, end_ms: 1000 + i * 2000 + 1500, text: "b".into(), confidence: None },
                    ],
                })
                .collect(),
        };

        let linear = |pos: u64| {
            t.lines
                .iter()
                .position(|l| pos >= l.start_ms && pos < l.end_ms)
        };

        for pos in (0..120_000).step_by(37) {
            assert_eq!(active_line_index(&t, pos), linear(pos), "pos={pos}");
        }

        // 词级同样对一遍。
        let line = &t.lines[7];
        let linear_word = |pos: u64| {
            line.words
                .iter()
                .position(|w| pos >= w.start_ms && pos < w.end_ms)
        };
        for pos in (0..20_000).step_by(11) {
            assert_eq!(active_word_index(line, pos), linear_word(pos), "word pos={pos}");
        }
    }

    #[test]
    fn finds_active_line_and_word() {
        let t = timeline();
        assert_eq!(active_line_index(&t, 999), None);
        assert_eq!(active_line_index(&t, 1000), Some(0));
        assert_eq!(active_line_index(&t, 4000), None);
        assert_eq!(active_word_index(&t.lines[0], 2500), Some(1));
    }

    #[test]
    fn word_progress_is_clamped() {
        let t = timeline();
        let w = &t.lines[0].words[0];
        assert_eq!(word_progress(w, 500), 0.0);
        assert_eq!(word_progress(w, 1500), 0.5);
        assert_eq!(word_progress(w, 9000), 1.0);
    }

    #[test]
    fn render_state_reports_current_word() {
        let t = timeline();
        let state = render_state(&t, 2500);
        assert_eq!(state.line_index, Some(0));
        assert_eq!(state.word_index, Some(1));
        assert_eq!(state.current_word.as_deref(), Some("试"));
        assert_eq!(state.word_progress, 0.5);

        let silence = render_state(&t, 500);
        assert_eq!(silence.line_text, None);
    }
}
