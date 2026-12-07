//! flutter_rust_bridge 对外 API（ADR-002）。
//!
//! 本模块是 Dart 可见的唯一入口。内部类型位于 crate::model / crate::kpkg /
//! crate::timeline / crate::score，通过本文件中的镜像结构体转换后暴露，
//! 避免 codegen 无法解析外部模块类型，也避免在 Dart 侧传 JSON 字符串。
//! PCM 流不跨桥：只传已提取的音高采样序列。

use crate::kpkg::{self, KpkgError as InnerKpkgError};
use crate::model as m;
use crate::{score, timeline};
use std::fmt;
use std::path::Path;

/// 稳定错误码，Dart 侧由 bridge.dart 统一包装为 KaraokeBridgeException。
#[derive(Debug, Clone, PartialEq)]
pub enum KaraokeError {
    InvalidHandle,
    Kpkg(String),
    Io(String),
    Config(String),
}

impl fmt::Display for KaraokeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            KaraokeError::InvalidHandle => write!(f, "invalid handle"),
            KaraokeError::Kpkg(msg) => write!(f, "kpkg error: {}", msg),
            KaraokeError::Io(msg) => write!(f, "io error: {}", msg),
            KaraokeError::Config(msg) => write!(f, "config error: {}", msg),
        }
    }
}

impl std::error::Error for KaraokeError {}

impl From<InnerKpkgError> for KaraokeError {
    fn from(e: InnerKpkgError) -> Self {
        match e {
            InnerKpkgError::Io(inner) => KaraokeError::Io(inner.to_string()),
            other => KaraokeError::Kpkg(other.to_string()),
        }
    }
}

/// 已打开的 kpkg 会话。用 opaque 对象替代 C ABI 的 i64 handle，
/// 生命周期由 frb 的 Arc 管理，Dart 侧无需手动释放句柄。
///
/// 标 `opaque` 后 frb 走借用编码（Auto_Ref）：Dart 句柄在多次调用之间保持有效。
/// 若去掉该标注或把参数写回 `Arc<KpkgSession>`，会退化为 Auto_Owned，
/// 每次调用都会消费掉 Dart 侧句柄，第二次调用即抛 DroppableDisposedException。
#[flutter_rust_bridge::frb(opaque)]
pub struct KpkgSession {
    pub(crate) info: kpkg::KpkgInfo,
}

// ---- Dart 可见的镜像类型 -------------------------------------------------

#[derive(Clone, Debug)]
pub struct Manifest {
    pub schema_version: i64,
    pub song_id: String,
    pub title: String,
    pub artist: Option<String>,
    pub duration_ms: i64,
    pub files: ManifestFiles,
}

#[derive(Clone, Debug)]
pub struct ManifestFiles {
    pub accompaniment: String,
    /// 原唱（导唱）轨路径，是带伴奏的成品混音；为 None 时端侧隐藏切换开关。
    pub vocal: Option<String>,
    /// 评分参考数据路径（逐帧音高/能量 + 发声段）；为 None 时老包没有这项。
    pub score: Option<String>,
    pub lyrics: String,
    pub pitch: Option<String>,
    pub cover: Option<String>,
}

#[derive(Clone, Debug)]
pub struct KpkgInfo {
    pub manifest: Manifest,
    pub timeline: LyricTimeline,
    pub pitch: Option<PitchData>,
    /// 评分参考数据。评分算法尚未定案（ADR-006），这里只做解析与透出。
    pub score: Option<ScoreData>,
    pub accompaniment_bytes: i64,
    /// 原唱轨字节数；包内无原唱轨时为 None。
    pub vocal_bytes: Option<i64>,
    pub source_path: String,
}

#[derive(Clone, Debug)]
pub struct LyricTimeline {
    pub lines: Vec<LyricLine>,
}

#[derive(Clone, Debug)]
pub struct LyricLine {
    pub start_ms: i64,
    pub end_ms: i64,
    pub text: String,
    pub translation: Option<String>,
    pub words: Vec<LyricWord>,
}

#[derive(Clone, Debug)]
pub struct LyricWord {
    pub start_ms: i64,
    pub end_ms: i64,
    pub text: String,
    pub confidence: Option<f32>,
}

#[derive(Clone, Debug)]
pub struct PitchData {
    pub notes: Vec<PitchNote>,
}

#[derive(Clone, Debug)]
pub struct PitchNote {
    pub start_ms: i64,
    pub end_ms: i64,
    pub midi: u8,
    pub confidence: f32,
}

#[derive(Clone, Debug)]
pub struct UserPitchSample {
    pub time_ms: i64,
    pub midi: u8,
}

/// 评分参考数据（ADR-011）。逐帧数组长度相同，均为 `frame_count`。
#[derive(Clone, Debug)]
pub struct ScoreData {
    pub frame_ms: i64,
    /// 第 i 帧对应 `frame_offset_ms + i * frame_ms` 时刻。
    pub frame_offset_ms: i64,
    pub frame_count: i64,
    pub duration_ms: i64,
    /// 逐帧参考音高（MIDI×100），0 表示该帧未发声。
    pub pitch: Vec<i32>,
    /// 逐帧参考响度（整数 dBFS，静音 -96）。
    pub energy: Vec<i32>,
    pub phrases: Vec<ScorePhrase>,
}

#[derive(Clone, Debug)]
pub struct ScorePhrase {
    pub start_ms: i64,
    pub end_ms: i64,
    pub line_index: Option<i64>,
    pub voiced_ratio: f32,
    pub mean_db: Option<i32>,
    pub peak_db: Option<i32>,
    /// 句内第一个发声帧相对行起点的偏移。
    pub onset_ms: Option<i64>,
    pub voiced_ms: i64,
    pub words: Vec<ScoreWord>,
}

#[derive(Clone, Debug)]
pub struct ScoreWord {
    pub start_ms: i64,
    pub end_ms: i64,
    /// 第一个发声帧相对**词起点**的偏移。
    pub onset_ms: Option<i64>,
    pub voiced_ms: i64,
}

#[derive(Clone, Debug)]
pub struct PhraseScore {
    pub start_ms: i64,
    pub end_ms: i64,
    pub pitch_score: Option<f32>,
    pub rhythm_score: f32,
    pub total: f32,
    pub sample_count: i64,
}

#[derive(Clone, Debug)]
pub struct RenderState {
    pub line_index: Option<i64>,
    pub word_index: Option<i64>,
    pub word_progress: f32,
    pub line_text: Option<String>,
    pub current_word: Option<String>,
}

// ---- 内部类型 -> 镜像类型 -------------------------------------------------

impl From<m::Manifest> for Manifest {
    fn from(v: m::Manifest) -> Self {
        Manifest {
            schema_version: v.schema_version as i64,
            song_id: v.song_id,
            title: v.title,
            artist: v.artist,
            duration_ms: v.duration_ms as i64,
            files: v.files.into(),
        }
    }
}

impl From<m::ManifestFiles> for ManifestFiles {
    fn from(v: m::ManifestFiles) -> Self {
        ManifestFiles {
            accompaniment: v.accompaniment,
            vocal: v.vocal,
            score: v.score,
            lyrics: v.lyrics,
            pitch: v.pitch,
            cover: v.cover,
        }
    }
}

impl From<m::ScoreData> for ScoreData {
    fn from(v: m::ScoreData) -> Self {
        ScoreData {
            frame_ms: v.frame_ms as i64,
            frame_offset_ms: v.frame_offset_ms as i64,
            frame_count: v.frame_count as i64,
            duration_ms: v.duration_ms as i64,
            pitch: v.pitch,
            energy: v.energy.into_iter().map(i32::from).collect(),
            phrases: v.phrases.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<m::ScorePhrase> for ScorePhrase {
    fn from(v: m::ScorePhrase) -> Self {
        ScorePhrase {
            start_ms: v.start_ms as i64,
            end_ms: v.end_ms as i64,
            line_index: v.line_index.map(|i| i as i64),
            voiced_ratio: v.voiced_ratio,
            mean_db: v.mean_db.map(i32::from),
            peak_db: v.peak_db.map(i32::from),
            onset_ms: v.onset_ms.map(|i| i as i64),
            voiced_ms: v.voiced_ms as i64,
            words: v.words.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<m::ScoreWord> for ScoreWord {
    fn from(v: m::ScoreWord) -> Self {
        ScoreWord {
            start_ms: v.start_ms as i64,
            end_ms: v.end_ms as i64,
            onset_ms: v.onset_ms.map(|i| i as i64),
            voiced_ms: v.voiced_ms as i64,
        }
    }
}

impl From<m::LyricTimeline> for LyricTimeline {
    fn from(v: m::LyricTimeline) -> Self {
        LyricTimeline {
            lines: v.lines.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<m::LyricLine> for LyricLine {
    fn from(v: m::LyricLine) -> Self {
        LyricLine {
            start_ms: v.start_ms as i64,
            end_ms: v.end_ms as i64,
            text: v.text,
            translation: v.translation,
            words: v.words.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<m::LyricWord> for LyricWord {
    fn from(v: m::LyricWord) -> Self {
        LyricWord {
            start_ms: v.start_ms as i64,
            end_ms: v.end_ms as i64,
            text: v.text,
            confidence: v.confidence,
        }
    }
}

impl From<m::PitchData> for PitchData {
    fn from(v: m::PitchData) -> Self {
        PitchData {
            notes: v.notes.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<m::PitchNote> for PitchNote {
    fn from(v: m::PitchNote) -> Self {
        PitchNote {
            start_ms: v.start_ms as i64,
            end_ms: v.end_ms as i64,
            midi: v.midi,
            confidence: v.confidence,
        }
    }
}

impl From<UserPitchSample> for m::UserPitchSample {
    fn from(v: UserPitchSample) -> Self {
        m::UserPitchSample {
            time_ms: v.time_ms as u64,
            midi: v.midi,
        }
    }
}

impl From<m::PhraseScore> for PhraseScore {
    fn from(v: m::PhraseScore) -> Self {
        PhraseScore {
            start_ms: v.start_ms as i64,
            end_ms: v.end_ms as i64,
            pitch_score: v.pitch_score,
            rhythm_score: v.rhythm_score,
            total: v.total,
            sample_count: v.sample_count as i64,
        }
    }
}

impl From<timeline::RenderState> for RenderState {
    fn from(v: timeline::RenderState) -> Self {
        RenderState {
            line_index: v.line_index.map(|i| i as i64),
            word_index: v.word_index.map(|i| i as i64),
            word_progress: v.word_progress,
            line_text: v.line_text,
            current_word: v.current_word,
        }
    }
}

impl From<kpkg::KpkgInfo> for KpkgInfo {
    fn from(v: kpkg::KpkgInfo) -> Self {
        KpkgInfo {
            manifest: v.manifest.into(),
            timeline: v.timeline.into(),
            pitch: v.pitch.map(Into::into),
            score: v.score.map(Into::into),
            accompaniment_bytes: v.accompaniment_bytes as i64,
            vocal_bytes: v.vocal_bytes.map(|n| n as i64),
            source_path: v.source_path,
        }
    }
}

// ---- 对外函数 -------------------------------------------------------------

/// 打开并解析 kpkg。耗时操作，frb 自动放到线程池。
///
/// 返回 `KpkgSession`（而非 `Arc<KpkgSession>`）：opaque 类型按值返回时，
/// Dart 侧拿到的是可与后续借用参数复用的 `KpkgSession` 句柄；返回 Arc 会
/// 生成另一个包装类型 `ArcKpkgSession`，两者在 Dart 里不可互相赋值。
pub async fn open_kpkg(path: String) -> Result<KpkgSession, KaraokeError> {
    let info = kpkg::read_info(Path::new(&path))?;
    Ok(KpkgSession { info })
}

/// 读取会话快照：manifest、词轴、可选参考音高与伴奏字节数。
///
/// 注意：会话参数必须用借用 `&KpkgSession`，不能用 `Arc<KpkgSession>`。
/// 后者会被 frb 生成为 **Auto_Owned** 编码，即每次调用都会把 Dart 侧的句柄
/// 消费掉，第二次调用就抛 `DroppableDisposedException`。
pub async fn get_info(session: &KpkgSession) -> KpkgInfo {
    session.info.clone().into()
}

/// 计算某一播放位置的歌词渲染状态。纯内存计算，Dart 侧同步调用。
#[flutter_rust_bridge::frb(sync)]
pub fn render(session: &KpkgSession, position_ms: i64) -> RenderState {
    timeline::render_state(&session.info.timeline, position_ms.max(0) as u64).into()
}

/// 逐行评分。参考音高缺失时自动降级为节奏评分。
pub async fn score(session: &KpkgSession, samples: Vec<UserPitchSample>) -> Vec<PhraseScore> {
    let notes: &[m::PitchNote] = session
        .info
        .pitch
        .as_ref()
        .map(|p| p.notes.as_slice())
        .unwrap_or_default();
    let samples: Vec<m::UserPitchSample> = samples.into_iter().map(Into::into).collect();
    score::score_lines(notes, &samples, &session.info.timeline.lines)
        .into_iter()
        .map(Into::into)
        .collect()
}

/// 将包内伴奏提取到目标路径，供原生播放器读取。
pub async fn extract_accompaniment(
    session: &KpkgSession,
    out_path: String,
) -> Result<(), KaraokeError> {
    kpkg::extract_accompaniment(&session.info, Path::new(&out_path))?;
    Ok(())
}

/// 将包内原唱轨提取到目标路径。
///
/// 包内没有原唱轨时返回 `KaraokeError::kpkg`，调用方在打开时用
/// `manifest.files.vocal` 判断即可，不需要靠这个错误来探测。
pub async fn extract_vocal(
    session: &KpkgSession,
    out_path: String,
) -> Result<(), KaraokeError> {
    kpkg::extract_vocal(&session.info, Path::new(&out_path))?;
    Ok(())
}

/// 将包内封面提取到目标路径。
///
/// 封面是可选项：没有时返回 `KaraokeError::kpkg`，调用方按「无封面」处理，
/// 不该因此把整首歌标成坏包。
pub async fn extract_cover(
    session: &KpkgSession,
    out_path: String,
) -> Result<(), KaraokeError> {
    kpkg::extract_cover(&session.info, Path::new(&out_path))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use zip::write::SimpleFileOptions;

    fn sample_kpkg() -> Vec<u8> {
        let mut buf = Vec::new();
        {
            let mut zip = zip::ZipWriter::new(std::io::Cursor::new(&mut buf));
            let options = SimpleFileOptions::default();
            zip.start_file("manifest.json", options).unwrap();
            zip.write_all(
                br#"{"schema_version":1,"song_id":"x","title":"x","files":{"accompaniment":"a.flac","lyrics":"t.json"}}"#,
            )
            .unwrap();
            zip.start_file("t.json", options).unwrap();
            let timeline = r#"{"lines":[{"start_ms":1000,"end_ms":2000,"text":"歌","words":[{"start_ms":1000,"end_ms":2000,"text":"歌"}]}]}"#;
            zip.write_all(timeline.as_bytes()).unwrap();
            zip.start_file("a.flac", options).unwrap();
            zip.write_all(b"x").unwrap();
            zip.finish().unwrap();
        }
        buf
    }

    #[test]
    fn api_types_convert_and_render() {
        let info = kpkg::read_info_from_bytes(&sample_kpkg()).unwrap();
        let state: RenderState = timeline::render_state(&info.timeline, 1500).into();
        assert_eq!(state.line_index, Some(0));
        assert_eq!(state.current_word.as_deref(), Some("歌"));

        let exposed: KpkgInfo = info.clone().into();
        assert_eq!(exposed.manifest.song_id, "x");
        assert!(exposed.pitch.is_none());
        assert!(exposed.score.is_none());
    }
}
