//! C ABI 桥接层。因本机暂无 Flutter SDK 与 flutter_rust_bridge_codegen，
//! 一期先用 dart:ffi 直连 C ABI；ADR-002 拍板后可替换为 frb 生成代码。
//! 所有字符串均为 UTF-8，返回的字符串必须由调用方通过 karaoke_free 释放。

use crate::kpkg::{read_info, KpkgInfo};
use crate::model::UserPitchSample;
use crate::score;
use crate::timeline;
use serde::Serialize;
use std::collections::HashMap;
use std::ffi::{c_char, CStr, CString};
use std::path::Path;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Mutex, OnceLock};

static SESSIONS: OnceLock<Mutex<HashMap<i64, KpkgInfo>>> = OnceLock::new();
static NEXT_HANDLE: AtomicI64 = AtomicI64::new(1);

fn sessions() -> &'static Mutex<HashMap<i64, KpkgInfo>> {
    SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

#[derive(Serialize)]
struct ErrorValue {
    error: String,
}

fn error_json(message: impl Into<String>) -> *mut c_char {
    to_json_ptr(&ErrorValue { error: message.into() })
}

fn to_json_ptr<T: Serialize>(value: &T) -> *mut c_char {
    let json = serde_json::to_string(value).unwrap_or_else(|_| "{\"error\":\"serialize failed\"}".into());
    CString::new(json)
        .unwrap_or_else(|_| CString::new("{\"error\":\"nul byte in json\"}").unwrap())
        .into_raw()
}

unsafe fn read_cstr(ptr: *const c_char) -> Result<String, String> {
    if ptr.is_null() {
        return Err("null pointer".into());
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(|s| s.to_string())
        .map_err(|e| e.to_string())
}

/// 打开 kpkg，返回正整数 handle；失败返回 -1 并通过 karaoke_last_error_json 无法追溯，
/// 因此失败时本函数返回 0，Dart 侧检查 handle <= 0 并展示通用错误。
#[no_mangle]
pub extern "C" fn karaoke_open(path: *const c_char) -> i64 {
    let path = unsafe { match read_cstr(path) {
        Ok(p) => p,
        Err(_) => return 0,
    }};
    let info = match read_info(Path::new(&path)) {
        Ok(info) => info,
        Err(_) => return 0,
    };
    let handle = NEXT_HANDLE.fetch_add(1, Ordering::SeqCst);
    if let Ok(mut map) = sessions().lock() {
        map.insert(handle, info);
        handle
    } else {
        0
    }
}

#[no_mangle]
pub extern "C" fn karaoke_close(handle: i64) {
    if let Ok(mut map) = sessions().lock() {
        map.remove(&handle);
    }
}

/// 返回 manifest + timeline + pitch 摘要 + 伴奏字节数。
#[no_mangle]
pub extern "C" fn karaoke_info(handle: i64) -> *mut c_char {
    let map = match sessions().lock() {
        Ok(map) => map,
        Err(_) => return error_json("lock poisoned"),
    };
    match map.get(&handle) {
        Some(info) => to_json_ptr(info),
        None => error_json("invalid handle"),
    }
}

/// 按播放位置返回当前歌词渲染状态。
#[no_mangle]
pub extern "C" fn karaoke_render(handle: i64, position_ms: u64) -> *mut c_char {
    let map = match sessions().lock() {
        Ok(map) => map,
        Err(_) => return error_json("lock poisoned"),
    };
    match map.get(&handle) {
        Some(info) => to_json_ptr(&timeline::render_state(&info.timeline, position_ms)),
        None => error_json("invalid handle"),
    }
}

/// 输入用户音高采样 JSON 数组，返回逐行评分 JSON 数组。
#[no_mangle]
pub extern "C" fn karaoke_score(handle: i64, samples_json: *const c_char) -> *mut c_char {
    let json = unsafe { match read_cstr(samples_json) {
        Ok(s) => s,
        Err(e) => return error_json(e),
    }};
    let samples: Vec<UserPitchSample> = match serde_json::from_str(&json) {
        Ok(v) => v,
        Err(e) => return error_json(e.to_string()),
    };

    let map = match sessions().lock() {
        Ok(map) => map,
        Err(_) => return error_json("lock poisoned"),
    };
    let info = match map.get(&handle) {
        Some(info) => info,
        None => return error_json("invalid handle"),
    };

    let notes: &[crate::model::PitchNote] = match &info.pitch {
        Some(pitch) => &pitch.notes,
        None => &[],
    };
    let scores = score::score_lines(notes, &samples, &info.timeline.lines);
    to_json_ptr(&scores)
}

/// 将包内伴奏提取到指定路径，成功返回 0，失败返回 -1。
#[no_mangle]
pub extern "C" fn karaoke_extract_accompaniment(handle: i64, out_path: *const c_char) -> i32 {
    let out_path = unsafe { match read_cstr(out_path) {
        Ok(p) => p,
        Err(_) => return -1,
    }};
    let map = match sessions().lock() {
        Ok(map) => map,
        Err(_) => return -1,
    };
    let info = match map.get(&handle) {
        Some(info) => info,
        None => return -1,
    };
    match crate::kpkg::extract_accompaniment(info, Path::new(&out_path)) {
        Ok(()) => 0,
        Err(_) => -1,
    }
}

/// 释放由本库返回的字符串。
#[no_mangle]
pub unsafe extern "C" fn karaoke_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use zip::write::SimpleFileOptions;

    fn write_sample(path: &std::path::Path) {
        let file = std::fs::File::create(path).unwrap();
        let mut zip = zip::ZipWriter::new(file);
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

    #[test]
    fn open_info_render_and_close() {
        let dir = std::env::temp_dir();
        let path = dir.join("karaoke_ffi_test.kpkg");
        write_sample(&path);

        let cpath = CString::new(path.to_str().unwrap()).unwrap();
        let handle = karaoke_open(cpath.as_ptr());
        assert!(handle > 0);

        let info_ptr = karaoke_info(handle);
        let info_str = unsafe { CStr::from_ptr(info_ptr) }.to_str().unwrap().to_string();
        assert!(info_str.contains("\"song_id\":\"x\""));
        unsafe { karaoke_free(info_ptr) };

        let render_ptr = karaoke_render(handle, 1500);
        let render_str = unsafe { CStr::from_ptr(render_ptr) }.to_str().unwrap().to_string();
        assert!(render_str.contains("\"word_index\":0"));
        unsafe { karaoke_free(render_ptr) };

        let out = dir.join("karaoke_extract_test.flac");
        let out_c = CString::new(out.to_str().unwrap()).unwrap();
        assert_eq!(karaoke_extract_accompaniment(handle, out_c.as_ptr()), 0);
        assert_eq!(std::fs::metadata(&out).unwrap().len(), 1);

        karaoke_close(handle);
        std::fs::remove_file(path).unwrap();
        std::fs::remove_file(out).unwrap();
    }
}
