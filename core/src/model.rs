use serde::{Deserialize, Serialize};

/// 顶层 kpkg 清单。对应 ADR-001 的初步倾向：ZIP + manifest.json + schema_version。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Manifest {
    pub schema_version: u32,
    pub song_id: String,
    pub title: String,
    #[serde(default)]
    pub artist: Option<String>,
    #[serde(default)]
    pub duration_ms: u64,
    pub files: ManifestFiles,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ManifestFiles {
    /// 包内伴奏文件路径，例如 "instrumental.flac"
    pub accompaniment: String,
    /// 原唱（导唱）轨路径，例如 "vocal.m4a"。
    ///
    /// 是**带伴奏的成品混音**，不是纯人声 stem：端侧切「原唱」时整轨替换播放，
    /// 与伴奏轨时长对齐（打包器自检要求相差 ≤100ms）。
    /// 缺失时端侧隐藏原唱/伴唱开关。
    #[serde(default)]
    pub vocal: Option<String>,
    /// 词轴文件路径，例如 "timeline.json"
    pub lyrics: String,
    /// 参考音高文件，缺失时降级为节奏评分
    #[serde(default)]
    pub pitch: Option<String>,
    /// 评分参考数据（ADR-011）：逐帧音高/能量 + 发声段锚点。
    ///
    /// 与 `pitch` 的区别是**不量化**——音高保留到音分、能量逐帧，
    /// 供后续评分做音分级容差与「这里到底有没有唱」的判定。
    /// 缺失不影响现有评分，只是拿不到这些增强维度。
    #[serde(default)]
    pub score: Option<String>,
    #[serde(default)]
    pub cover: Option<String>,
}

/// 词轴。对应 ADR-003 的初步倾向：行嵌套词 + 毫秒整数。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LyricTimeline {
    pub lines: Vec<LyricLine>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LyricLine {
    pub start_ms: u64,
    pub end_ms: u64,
    pub text: String,
    #[serde(default)]
    pub translation: Option<String>,
    #[serde(default)]
    pub words: Vec<LyricWord>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LyricWord {
    pub start_ms: u64,
    pub end_ms: u64,
    pub text: String,
    #[serde(default)]
    pub confidence: Option<f32>,
}

/// 参考音高，逐音符表示。对应 ADR-004 的初步倾向：MIDI 整数 + 起止 + 置信度。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PitchData {
    #[serde(default)]
    pub notes: Vec<PitchNote>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PitchNote {
    pub start_ms: u64,
    pub end_ms: u64,
    pub midi: u8,
    #[serde(default = "default_confidence")]
    pub confidence: f32,
}

fn default_confidence() -> f32 {
    1.0
}

/// 用户音高采样点，由原生音频层提取后传入核心。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct UserPitchSample {
    pub time_ms: u64,
    pub midi: u8,
}

/// 评分参考数据（ADR-011）。
///
/// **只含客观测量，不含评分策略**：容差、权重、颤音加分都在评分算法里定，
/// 不进包——否则改算法就要重打所有曲目。
///
/// 三类数据：
/// 1. `pitch`：逐帧参考音高（MIDI×100），保留音分，能表达滑音与「唱高了一点」；
/// 2. `energy`：逐帧参考响度，用来判断原唱这一帧是否真的在唱（间奏/气口/无人声行）；
/// 3. `phrases`：逐行、逐词的发声锚点，供逐字评分做局部对齐容差。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ScoreData {
    /// 帧移（毫秒）。端侧评分栅格按此对齐，约定为 20。
    #[serde(default = "default_frame_ms")]
    pub frame_ms: u32,
    /// 第 i 帧对应 `frame_offset_ms + i * frame_ms` 时刻。
    ///
    /// YIN 的时间戳取分析窗中心（64ms 窗 → 32ms），所以不是 0。
    #[serde(default)]
    pub frame_offset_ms: u32,
    #[serde(default)]
    pub frame_count: usize,
    #[serde(default)]
    pub duration_ms: u64,
    /// 逐帧参考音高，MIDI×100；`0` 表示该帧未发声（人声到不了 MIDI 0）。
    #[serde(default)]
    pub pitch: Vec<i32>,
    /// 逐帧参考响度（整数 dBFS，满幅 0，静音 -96）。
    #[serde(default)]
    pub energy: Vec<i16>,
    #[serde(default)]
    pub phrases: Vec<ScorePhrase>,
}

fn default_frame_ms() -> u32 {
    20
}

impl ScoreData {
    /// 把播放位置换算成帧下标；越界时返回 None。
    ///
    /// 数组覆盖 `[frame_offset_ms, duration_ms]`，末尾不足一帧的部分由打包器按
    /// 静音补齐，所以正常情况下任何合法位置都能落到帧上。
    pub fn frame_index(&self, time_ms: u64) -> Option<usize> {
        if time_ms < self.frame_offset_ms as u64 || self.frame_ms == 0 {
            return None;
        }
        let index = ((time_ms - self.frame_offset_ms as u64) / self.frame_ms as u64) as usize;
        if index < self.pitch.len().min(self.energy.len()) {
            Some(index)
        } else {
            None
        }
    }

    /// 某一时刻的参考音高（MIDI 浮点）；该帧未发声时返回 None。
    pub fn pitch_at(&self, time_ms: u64) -> Option<f32> {
        let index = self.frame_index(time_ms)?;
        let centi = *self.pitch.get(index)?;
        if centi <= 0 {
            None
        } else {
            Some(centi as f32 / 100.0)
        }
    }

    /// 某一时刻的参考响度（dBFS）；没有数据时返回 None。
    pub fn energy_at(&self, time_ms: u64) -> Option<i16> {
        self.energy.get(self.frame_index(time_ms)?).copied()
    }
}

/// 单个乐句（对应一行歌词）的参考发声统计。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ScorePhrase {
    pub start_ms: u64,
    pub end_ms: u64,
    /// 对应 `timeline.lines` 的下标，两侧靠它对齐。
    #[serde(default)]
    pub line_index: Option<usize>,
    /// 行区间内发声帧占比。接近 0 说明这行原唱没唱（倒数、制作信息）。
    #[serde(default)]
    pub voiced_ratio: f32,
    #[serde(default)]
    pub mean_db: Option<i16>,
    #[serde(default)]
    pub peak_db: Option<i16>,
    /// 句内第一个发声帧相对行起点的偏移；整句无人声时为 None。
    #[serde(default)]
    pub onset_ms: Option<u32>,
    #[serde(default)]
    pub voiced_ms: u32,
    #[serde(default)]
    pub words: Vec<ScoreWord>,
}

/// 单个词的发声锚点。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ScoreWord {
    pub start_ms: u64,
    pub end_ms: u64,
    /// 第一个发声帧相对**词起点**的偏移（词轴起点含辅音，从辅音起算会把正常起唱判成抢拍）。
    #[serde(default)]
    pub onset_ms: Option<u32>,
    /// 词区间内实际发声时长。词轴尾部有 60ms 气口与 800ms 尾巴，
    /// 所以它通常小于 `end_ms - start_ms`。
    #[serde(default)]
    pub voiced_ms: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PhraseScore {
    pub start_ms: u64,
    pub end_ms: u64,
    pub pitch_score: Option<f32>,
    pub rhythm_score: f32,
    pub total: f32,
    pub sample_count: usize,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn score_data() -> ScoreData {
        ScoreData {
            frame_ms: 20,
            frame_offset_ms: 32,
            frame_count: 3,
            duration_ms: 100,
            pitch: vec![0, 6100, 0],
            energy: vec![-96, -20, -96],
            phrases: Vec::new(),
        }
    }

    #[test]
    fn frame_index_applies_offset_and_hop() {
        let score = score_data();
        // 首帧在 32ms（64ms 分析窗的中心），之前的时刻没有参考。
        assert_eq!(score.frame_index(0), None);
        assert_eq!(score.frame_index(31), None);
        assert_eq!(score.frame_index(32), Some(0));
        assert_eq!(score.frame_index(51), Some(0));
        assert_eq!(score.frame_index(52), Some(1));
    }

    #[test]
    fn frame_index_clamps_out_of_range() {
        let score = score_data();
        assert_eq!(score.frame_index(72), Some(2));
        assert_eq!(score.frame_index(92), None);
    }

    #[test]
    fn unvoiced_frame_has_energy_but_no_pitch() {
        let score = score_data();
        assert_eq!(score.pitch_at(32), None);
        assert_eq!(score.pitch_at(52), Some(61.0));
        assert_eq!(score.energy_at(32), Some(-96));
        assert_eq!(score.energy_at(52), Some(-20));
    }
}
