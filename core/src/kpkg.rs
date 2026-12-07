use crate::model::{LyricTimeline, Manifest, PitchData, ScoreData};
use serde::{Deserialize, Serialize};
use std::io::{Cursor, Read};
use std::path::Path;
use zip::ZipArchive;

#[derive(Debug)]
pub enum KpkgError {
    Io(std::io::Error),
    Zip(zip::result::ZipError),
    Json(serde_json::Error),
    Missing(String),
}

impl std::fmt::Display for KpkgError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            KpkgError::Io(e) => write!(f, "io error: {}", e),
            KpkgError::Zip(e) => write!(f, "zip error: {}", e),
            KpkgError::Json(e) => write!(f, "json error: {}", e),
            KpkgError::Missing(name) => write!(f, "missing entry: {}", name),
        }
    }
}

impl std::error::Error for KpkgError {}

impl From<std::io::Error> for KpkgError {
    fn from(e: std::io::Error) -> Self {
        KpkgError::Io(e)
    }
}
impl From<zip::result::ZipError> for KpkgError {
    fn from(e: zip::result::ZipError) -> Self {
        KpkgError::Zip(e)
    }
}
impl From<serde_json::Error> for KpkgError {
    fn from(e: serde_json::Error) -> Self {
        KpkgError::Json(e)
    }
}

/// 打开后的 kpkg 内容快照。不持有文件句柄，便于跨 FFI 传递。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct KpkgInfo {
    pub manifest: Manifest,
    pub timeline: LyricTimeline,
    pub pitch: Option<PitchData>,
    /// 评分参考数据（逐帧音高/能量 + 发声段）。老包没有这一项。
    #[serde(default)]
    pub score: Option<ScoreData>,
    pub accompaniment_bytes: usize,
    /// 原唱轨字节数；包内没有原唱轨时为 None。
    #[serde(default)]
    pub vocal_bytes: Option<usize>,
    /// 源文件路径，用于按需提取伴奏；内存包为空字符串。
    #[serde(default)]
    pub source_path: String,
}

/// 从磁盘读取 kpkg，解析 manifest、词轴与可选音高。
pub fn read_info(path: &Path) -> Result<KpkgInfo, KpkgError> {
    let file = std::fs::File::open(path)?;
    let mut archive = ZipArchive::new(file)?;
    let mut info = read_info_from_archive(&mut archive)?;
    info.source_path = path.to_string_lossy().into_owned();
    Ok(info)
}

/// 从内存字节读取 kpkg，供测试与端侧缓存使用。
pub fn read_info_from_bytes(bytes: &[u8]) -> Result<KpkgInfo, KpkgError> {
    let mut archive = ZipArchive::new(Cursor::new(bytes))?;
    read_info_from_archive(&mut archive)
}

fn read_info_from_archive(archive: &mut ZipArchive<impl Read + std::io::Seek>) -> Result<KpkgInfo, KpkgError> {
    let manifest: Manifest = read_json(archive, "manifest.json")?;

    let timeline: LyricTimeline = read_json(archive, &manifest.files.lyrics)?;

    let pitch = match &manifest.files.pitch {
        Some(name) => Some(read_json(archive, name)?),
        None => None,
    };

    let score = match &manifest.files.score {
        Some(name) => Some(read_json(archive, name)?),
        None => None,
    };

    let accompaniment_bytes = entry_size(archive, &manifest.files.accompaniment)?;

    let vocal_bytes = match &manifest.files.vocal {
        Some(name) => Some(entry_size(archive, name)?),
        None => None,
    };

    Ok(KpkgInfo {
        manifest,
        timeline,
        pitch,
        score,
        accompaniment_bytes,
        vocal_bytes,
        source_path: String::new(),
    })
}

/// 读 ZIP 中央目录里记录的解压后大小，不把整个条目读进内存。
///
/// 伴奏动辄 15MB，打开包时只为报个字节数就整段读出来是纯浪费，
/// 而演唱页首帧延迟正是被打包体积拖慢的。
fn entry_size(
    archive: &mut ZipArchive<impl Read + std::io::Seek>,
    name: &str,
) -> Result<usize, KpkgError> {
    let entry = archive
        .by_name(name)
        .map_err(|_| KpkgError::Missing(name.to_string()))?;
    Ok(entry.size() as usize)
}

/// 按 manifest 声明提取伴奏到目标路径，供原生播放器读取。
pub fn extract_accompaniment(info: &KpkgInfo, out_path: &Path) -> Result<(), KpkgError> {
    extract_entry(info, &info.manifest.files.accompaniment, out_path)
}

/// 按 manifest 声明提取原唱轨到目标路径。
///
/// 包里没有原唱轨时返回 `Missing("vocal")`，调用方据此隐藏切换开关。
pub fn extract_vocal(info: &KpkgInfo, out_path: &Path) -> Result<(), KpkgError> {
    let name = info
        .manifest
        .files
        .vocal
        .as_deref()
        .ok_or_else(|| KpkgError::Missing("vocal".to_string()))?;
    extract_entry(info, name, out_path)
}

/// 按 manifest 声明提取封面到目标路径。
///
/// 封面是可选项（`docs/design/kpkg-format.md`），缺失时返回 `Missing("cover")`，
/// 曲库列表退回默认图标而不是整首歌消失。
pub fn extract_cover(info: &KpkgInfo, out_path: &Path) -> Result<(), KpkgError> {
    let name = info
        .manifest
        .files
        .cover
        .as_deref()
        .ok_or_else(|| KpkgError::Missing("cover".to_string()))?;
    extract_entry(info, name, out_path)
}

fn extract_entry(info: &KpkgInfo, name: &str, out_path: &Path) -> Result<(), KpkgError> {
    if info.source_path.is_empty() {
        return Err(KpkgError::Missing("source_path for in-memory kpkg".to_string()));
    }
    let file = std::fs::File::open(&info.source_path)?;
    let mut archive = ZipArchive::new(file)?;
    let mut entry = archive
        .by_name(name)
        .map_err(|_| KpkgError::Missing(name.to_string()))?;
    let mut out = std::fs::File::create(out_path)?;
    std::io::copy(&mut entry, &mut out)?;
    Ok(())
}

fn read_json<T: serde::de::DeserializeOwned>(
    archive: &mut ZipArchive<impl Read + std::io::Seek>,
    name: &str,
) -> Result<T, KpkgError> {
    let mut entry = archive
        .by_name(name)
        .map_err(|_| KpkgError::Missing(name.to_string()))?;
    let mut buf = Vec::new();
    entry.read_to_end(&mut buf)?;
    Ok(serde_json::from_slice(&buf)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use zip::write::SimpleFileOptions;

    fn sample_kpkg() -> Vec<u8> {
        let mut buf = Vec::new();
        {
            let mut zip = zip::ZipWriter::new(Cursor::new(&mut buf));
            let options = SimpleFileOptions::default();

            let manifest = r#"{
                "schema_version": 1,
                "song_id": "test-001",
                "title": "测试歌曲",
                "artist": "测试歌手",
                "duration_ms": 60000,
                "files": {
                    "accompaniment": "instrumental.flac",
                    "vocal": "vocal.m4a",
                    "score": "score.json",
                    "lyrics": "timeline.json",
                    "pitch": "pitch.json",
                    "cover": "cover.jpg"
                }
            }"#;
            zip.start_file("manifest.json", options).unwrap();
            zip.write_all(manifest.as_bytes()).unwrap();

            let timeline = r#"{
                "lines": [{
                    "start_ms": 1000,
                    "end_ms": 4000,
                    "text": "测试歌词",
                    "translation": "test lyric",
                    "words": [
                        {"start_ms": 1000, "end_ms": 2000, "text": "测"},
                        {"start_ms": 2000, "end_ms": 3000, "text": "试"},
                        {"start_ms": 3000, "end_ms": 4000, "text": "词"}
                    ]
                }]
            }"#;
            zip.start_file("timeline.json", options).unwrap();
            zip.write_all(timeline.as_bytes()).unwrap();

            let pitch = r#"{
                "notes": [
                    {"start_ms": 1000, "end_ms": 2000, "midi": 60, "confidence": 0.9},
                    {"start_ms": 2000, "end_ms": 3000, "midi": 62, "confidence": 0.8}
                ]
            }"#;
            zip.start_file("pitch.json", options).unwrap();
            zip.write_all(pitch.as_bytes()).unwrap();

            let score = r#"{
                "schema_version": 1,
                "frame_ms": 20,
                "frame_offset_ms": 32,
                "frame_count": 3,
                "duration_ms": 60000,
                "pitch_unit": "centi_semitone",
                "pitch": [0, 6000, 6200],
                "energy": [-96, -18, -17],
                "phrases": [{
                    "line_index": 0,
                    "start_ms": 1000,
                    "end_ms": 4000,
                    "voiced_ratio": 0.8,
                    "mean_db": -18,
                    "peak_db": -12,
                    "onset_ms": 20,
                    "voiced_ms": 2400,
                    "words": [{"start_ms": 1000, "end_ms": 2000, "onset_ms": 20, "voiced_ms": 960}]
                }]
            }"#;
            zip.start_file("score.json", options).unwrap();
            zip.write_all(score.as_bytes()).unwrap();

            zip.start_file("instrumental.flac", options).unwrap();
            zip.write_all(b"fake-flac-data").unwrap();

            zip.start_file("vocal.m4a", options).unwrap();
            zip.write_all(b"fake-vocal").unwrap();

            zip.start_file("cover.jpg", options).unwrap();
            zip.write_all(b"fake-cover").unwrap();

            zip.finish().unwrap();
        }
        buf
    }

    #[test]
    fn reads_manifest_timeline_and_pitch() {
        let info = read_info_from_bytes(&sample_kpkg()).unwrap();
        assert_eq!(info.manifest.song_id, "test-001");
        assert_eq!(info.manifest.title, "测试歌曲");
        assert_eq!(info.timeline.lines.len(), 1);
        assert_eq!(info.timeline.lines[0].words.len(), 3);
        assert_eq!(info.pitch.unwrap().notes.len(), 2);
        assert_eq!(info.accompaniment_bytes, 14);
    }

    #[test]
    fn reads_optional_vocal_track() {
        let info = read_info_from_bytes(&sample_kpkg()).unwrap();
        assert_eq!(info.manifest.files.vocal.as_deref(), Some("vocal.m4a"));
        assert_eq!(info.vocal_bytes, Some(10));
    }

    #[test]
    fn reads_optional_score_reference() {
        let info = read_info_from_bytes(&sample_kpkg()).unwrap();
        let score = info.score.expect("score.json 应当被解析");
        assert_eq!(score.frame_ms, 20);
        assert_eq!(score.frame_offset_ms, 32);
        assert_eq!(score.pitch.len(), 3);
        assert_eq!(score.energy.len(), 3);
        assert_eq!(score.phrases.len(), 1);
        assert_eq!(score.phrases[0].line_index, Some(0));
        assert_eq!(score.phrases[0].words[0].onset_ms, Some(20));
        // 帧 1 在 52ms，正好是 MIDI 60。
        assert_eq!(score.pitch_at(52), Some(60.0));
        assert_eq!(score.pitch_at(32), None);
    }

    #[test]
    fn package_without_vocal_reports_none() {
        let mut buf = Vec::new();
        {
            let mut zip = zip::ZipWriter::new(Cursor::new(&mut buf));
            let options = SimpleFileOptions::default();
            zip.start_file("manifest.json", options).unwrap();
            zip.write_all(
                br#"{"schema_version":1,"song_id":"x","title":"x","files":{"accompaniment":"a.flac","lyrics":"t.json"}}"#,
            )
            .unwrap();
            zip.start_file("t.json", options).unwrap();
            zip.write_all(br#"{"lines":[]}"#).unwrap();
            zip.start_file("a.flac", options).unwrap();
            zip.write_all(b"x").unwrap();
            zip.finish().unwrap();
        }
        let info = read_info_from_bytes(&buf).unwrap();
        assert!(info.manifest.files.vocal.is_none());
        assert!(info.vocal_bytes.is_none());
        // 老包（无 score.json）必须还能正常打开——这是纯增量字段的意义。
        assert!(info.manifest.files.score.is_none());
        assert!(info.score.is_none());
    }

    #[test]
    fn extract_vocal_writes_entry_bytes() {
        let dir = std::env::temp_dir().join(format!("karaoke-kpkg-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let kpkg_path = dir.join("song.kpkg");
        std::fs::write(&kpkg_path, sample_kpkg()).unwrap();

        let info = read_info(&kpkg_path).unwrap();
        let vocal = dir.join("vocal.m4a");
        extract_vocal(&info, &vocal).unwrap();
        assert_eq!(std::fs::read(&vocal).unwrap(), b"fake-vocal");

        let accompaniment = dir.join("instrumental.flac");
        extract_accompaniment(&info, &accompaniment).unwrap();
        assert_eq!(std::fs::read(&accompaniment).unwrap(), b"fake-flac-data");

        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn extract_cover_writes_entry_bytes() {
        let dir = std::env::temp_dir().join(format!("karaoke-cover-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let kpkg_path = dir.join("song.kpkg");
        std::fs::write(&kpkg_path, sample_kpkg()).unwrap();

        let info = read_info(&kpkg_path).unwrap();
        assert_eq!(info.manifest.files.cover.as_deref(), Some("cover.jpg"));
        let cover = dir.join("cover.jpg");
        extract_cover(&info, &cover).unwrap();
        assert_eq!(std::fs::read(&cover).unwrap(), b"fake-cover");

        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn extract_cover_without_cover_is_missing() {
        let mut buf = Vec::new();
        {
            let mut zip = zip::ZipWriter::new(Cursor::new(&mut buf));
            let options = SimpleFileOptions::default();
            zip.start_file("manifest.json", options).unwrap();
            zip.write_all(
                br#"{"schema_version":1,"song_id":"x","title":"x","files":{"accompaniment":"a.flac","lyrics":"t.json"}}"#,
            )
            .unwrap();
            zip.start_file("t.json", options).unwrap();
            zip.write_all(br#"{"lines":[]}"#).unwrap();
            zip.start_file("a.flac", options).unwrap();
            zip.write_all(b"x").unwrap();
            zip.finish().unwrap();
        }
        let mut info = read_info_from_bytes(&buf).unwrap();
        info.source_path = "/nonexistent.kpkg".to_string();
        let out = std::env::temp_dir().join("karaoke-no-cover.jpg");
        assert!(matches!(
            extract_cover(&info, &out),
            Err(KpkgError::Missing(ref name)) if name == "cover"
        ));
    }

    #[test]
    fn extract_vocal_without_track_is_missing() {
        let mut buf = Vec::new();
        {
            let mut zip = zip::ZipWriter::new(Cursor::new(&mut buf));
            let options = SimpleFileOptions::default();
            zip.start_file("manifest.json", options).unwrap();
            zip.write_all(
                br#"{"schema_version":1,"song_id":"x","title":"x","files":{"accompaniment":"a.flac","lyrics":"t.json"}}"#,
            )
            .unwrap();
            zip.start_file("t.json", options).unwrap();
            zip.write_all(br#"{"lines":[]}"#).unwrap();
            zip.start_file("a.flac", options).unwrap();
            zip.write_all(b"x").unwrap();
            zip.finish().unwrap();
        }
        let mut info = read_info_from_bytes(&buf).unwrap();
        info.source_path = "/nonexistent.kpkg".to_string();
        let out = std::env::temp_dir().join("karaoke-no-vocal.m4a");
        assert!(matches!(
            extract_vocal(&info, &out),
            Err(KpkgError::Missing(ref name)) if name == "vocal"
        ));
    }

    #[test]
    fn missing_pitch_is_allowed() {
        let mut buf = Vec::new();
        {
            let mut zip = zip::ZipWriter::new(Cursor::new(&mut buf));
            let options = SimpleFileOptions::default();
            zip.start_file("manifest.json", options).unwrap();
            zip.write_all(
                br#"{"schema_version":1,"song_id":"x","title":"x","files":{"accompaniment":"a.flac","lyrics":"t.json"}}"#,
            )
            .unwrap();
            zip.start_file("t.json", options).unwrap();
            zip.write_all(br#"{"lines":[]}"#).unwrap();
            zip.start_file("a.flac", options).unwrap();
            zip.write_all(b"x").unwrap();
            zip.finish().unwrap();
        }
        let info = read_info_from_bytes(&buf).unwrap();
        assert!(info.pitch.is_none());
    }
}
