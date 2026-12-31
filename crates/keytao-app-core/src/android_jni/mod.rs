//! JNI entry points shared by Android hosts loading `libkeytao_app_lib.so`.
//! The host owns the cdylib; this module owns the IME runtime and JNI boundary.

use jni::{
    objects::{JByteArray, JFloatArray, JIntArray, JObject, JString},
    sys::{jboolean, jfloat, jint, jlong, jstring, JNI_FALSE, JNI_TRUE},
    JNIEnv,
};
use serde::Serialize;
use std::{
    path::{Path, PathBuf},
    sync::{Arc, LazyLock, Mutex, PoisonError},
};

#[cfg(target_os = "android")]
fn optional_jni_path(env: &mut JNIEnv<'_>, value: JString<'_>) -> Option<PathBuf> {
    if value.is_null() {
        return None;
    }
    let value = env.get_string(&value).ok()?;
    let value = value.to_string_lossy();
    let trimmed = value.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(PathBuf::from(trimmed))
    }
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeConfigureLibjd(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    data_dir: JString<'_>,
    library_path: JString<'_>,
) {
    android_jni_guard("nativeConfigureLibjd", (), || {
        let Some(data_dir) = optional_jni_path(&mut env, data_dir).filter(|path| path.is_absolute())
        else {
            return;
        };
        keytao_core::set_android_libjd_data_root(data_dir);
        if let Some(path) = optional_jni_path(&mut env, library_path) {
            keytao_core::libjd::set_android_bundled_engine_library(path);
        }
    });
}

#[cfg(target_os = "android")]
fn optional_jni_text(env: &mut JNIEnv<'_>, value: JString<'_>) -> Option<String> {
    if value.is_null() {
        return None;
    }
    let value = env.get_string(&value).ok()?;
    let value = value.to_string_lossy();
    let trimmed = value.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_owned())
    }
}

/// Like [`optional_jni_text`] but keeps the text as typed: a soft keyboard's
/// space key must stay a space instead of being trimmed away.
#[cfg(target_os = "android")]
fn optional_jni_raw_text(env: &mut JNIEnv<'_>, value: JString<'_>) -> Option<String> {
    if value.is_null() {
        return None;
    }
    let value = env.get_string(&value).ok()?;
    Some(String::from(value))
}

#[cfg(target_os = "android")]
fn optional_jni_effective_color_scheme(
    env: &mut JNIEnv<'_>,
    value: JString<'_>,
) -> Option<keytao_theme::EffectiveColorScheme> {
    if value.is_null() {
        return None;
    }
    let value = env.get_string(&value).ok()?;
    match value.to_string_lossy().trim().to_ascii_lowercase().as_str() {
        "dark" | "night" => Some(keytao_theme::EffectiveColorScheme::Dark),
        "light" | "day" => Some(keytao_theme::EffectiveColorScheme::Light),
        _ => None,
    }
}

#[cfg(target_os = "android")]
fn jni_string(env: &mut JNIEnv<'_>, value: &str) -> jstring {
    env.new_string(value)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeAiTransform(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    data_dir: JString<'_>,
    request_json: JString<'_>,
) -> jstring {
    use crate::prediction::{HttpAiTransformClient, ai_transform_json};
    android_jni_guard("nativeAiTransform", std::ptr::null_mut(), || {
        let client = optional_jni_path(&mut env, data_dir)
            .filter(|path| path.is_absolute())
            .map(HttpAiTransformClient::for_data_dir);
        let request = optional_jni_raw_text(&mut env, request_json);
        let response = ai_transform_json(client.as_ref(), request.as_deref());
        jni_string(&mut env, &response)
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSuggestKeytaoCodes(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    word: JString<'_>,
) -> jstring {
    android_jni_guard("nativeSuggestKeytaoCodes", std::ptr::null_mut(), || {
        let word = optional_jni_raw_text(&mut env, word);
        crate::code_suggest::suggest_codes_json(word.as_deref())
            .map_or(std::ptr::null_mut(), |json| jni_string(&mut env, &json))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeCancelKeytaoCodeSuggest(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) {
    android_jni_guard("nativeCancelKeytaoCodeSuggest", (), || {
        crate::code_suggest::cancel_code_suggest();
    });
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSpeechModelPath(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    data_dir: JString<'_>,
    model_id: JString<'_>,
) -> jstring {
    android_jni_guard("nativeSpeechModelPath", std::ptr::null_mut(), || {
        let Some(data_dir) = optional_jni_path(&mut env, data_dir).filter(|path| path.is_absolute())
        else {
            return std::ptr::null_mut();
        };
        let Some(model_id) = optional_jni_text(&mut env, model_id) else {
            return std::ptr::null_mut();
        };
        let models_root = keytao_core::speech_models::android_models_dir(&data_dir);
        let Some(installed) = keytao_core::speech_models::read_installed(&models_root, &model_id)
        else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &installed.model_path.to_string_lossy())
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeClaimLuaAction(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jstring {
    android_jni_guard("nativeClaimLuaAction", std::ptr::null_mut(), || {
        let Some(root) = optional_jni_path(&mut env, user_dir) else {
            return std::ptr::null_mut();
        };
        let Some(request) = keytao_core::lua_action::claim_lua_action(&root) else {
            return std::ptr::null_mut();
        };
        serde_json::to_string(&request)
            .map(|json| jni_string(&mut env, &json))
            .unwrap_or_default()
    })
}

#[cfg(target_os = "android")]
mod android_log {
    use std::ffi::CString;
    use std::os::raw::c_char;

    const ANDROID_LOG_ERROR: i32 = 6;
    const TAG: &str = "KeytaoNative";

    #[link(name = "log")]
    unsafe extern "C" {
        fn __android_log_write(prio: i32, tag: *const c_char, text: *const c_char) -> i32;
    }

    pub fn error(message: &str) {
        let (Ok(tag), Ok(text)) = (CString::new(TAG), CString::new(message)) else {
            return;
        };
        unsafe { __android_log_write(ANDROID_LOG_ERROR, tag.as_ptr(), text.as_ptr()) };
    }
}

/// Run `body` and turn a panic into `default`.
///
/// Unwinding out of an `extern "system"` function aborts the process, and for
/// the `:ime` process that means the keyboard disappears mid-typing, so every
/// JNI export funnels through here.
#[cfg(target_os = "android")]
fn android_jni_guard<T>(name: &str, default: T, body: impl FnOnce() -> T) -> T {
    let started =
        (!matches!(
            name,
            "nativeLogEnabled"
                | "nativeLogEvent"
                | "nativeLogKeystroke"
                | "nativeLogDrainKeyStats"
                | "nativeLogFlush"
        ) && keytao_core::runtime_log::enabled(keytao_core::runtime_log::Level::Verbose))
        .then(std::time::Instant::now);
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(body)) {
        Ok(value) => {
            if let Some(started) = started {
                let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    keytao_core::rt_log!(
                        keytao_core::runtime_log::Level::Verbose,
                        "rime",
                        "jni",
                        dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                        fn = name
                    );
                }));
            }
            value
        }
        Err(payload) => {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let message = if let Some(message) = payload.downcast_ref::<&'static str>() {
                    message
                } else if let Some(message) = payload.downcast_ref::<String>() {
                    message.as_str()
                } else {
                    "unknown panic"
                };
                keytao_core::rt_log!(
                    keytao_core::runtime_log::Level::Info,
                    "error",
                    "jni_panic",
                    fn = name,
                    msg = message
                );
                android_log::error(&format!("{name}: panicked: {message}"));
            }));
            default
        }
    }
}

#[cfg(target_os = "android")]
static ANDROID_IME_RUNTIME: Mutex<Option<keytao_core::ImeRuntime>> = Mutex::new(None);

/// Directories the live runtime was built for, so a reinitialize can tell
/// whether it may reuse it instead of tearing librime down behind its back.
#[cfg(target_os = "android")]
static ANDROID_IME_RUNTIME_DIRS: Mutex<Option<(PathBuf, String)>> = Mutex::new(None);

#[cfg(target_os = "android")]
static ANDROID_DEPLOYMENT_STATE: std::sync::LazyLock<Mutex<keytao_core::DeploymentState>> =
    std::sync::LazyLock::new(|| Mutex::new(keytao_core::DeploymentState::default()));

#[cfg(target_os = "android")]
struct AndroidImeThemeSource {
    user_theme_path: Option<PathBuf>,
    system_scheme: keytao_theme::EffectiveColorScheme,
}

#[cfg(target_os = "android")]
static ANDROID_IME_THEME_SOURCE: Mutex<AndroidImeThemeSource> = Mutex::new(AndroidImeThemeSource {
    user_theme_path: None,
    system_scheme: keytao_theme::EffectiveColorScheme::Light,
});

#[cfg(target_os = "android")]
static ANDROID_IME_THEME: LazyLock<Mutex<Arc<keytao_theme::ResolvedImeTheme>>> =
    LazyLock::new(|| Mutex::new(Arc::new(keytao_theme::ResolvedImeTheme::default())));

#[cfg(target_os = "android")]
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AndroidImeStateJson {
    preedit: String,
    cursor: usize,
    sel_start: usize,
    sel_end: usize,
    candidates: Vec<keytao_core::Candidate>,
    highlighted_candidate_index: usize,
    page_size: usize,
    page: usize,
    is_last_page: bool,
    committed: String,
    #[serde(rename = "delete_before")]
    delete_before: usize,
    #[serde(rename = "replace_original")]
    replace_original: Option<String>,
    select_keys: String,
    ascii_mode: bool,
    chord_composer: bool,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    modifier_tap_keys: Vec<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    switch_hint: Option<String>,
    schema_id: String,
    schema_name: String,
    accepted: bool,
    prediction: bool,
    #[serde(rename = "prediction_source", skip_serializing_if = "Option::is_none")]
    prediction_source: Option<keytao_core::PredictionSource>,
    #[serde(rename = "prediction_loading")]
    prediction_loading: bool,
    #[serde(rename = "cloud_start")]
    cloud_start: Option<usize>,
    #[serde(rename = "cloud_focused")]
    cloud_focused: bool,
    candidate_panel: keytao_theme::CandidatePanelModel,
}

#[cfg(target_os = "android")]
fn android_state_json(state: keytao_core::ImeState, accepted: bool) -> String {
    let theme = android_current_theme();
    let mut ui_capabilities = keytao_theme::UiCapabilities::full_custom();
    ui_capabilities.supports_vertical = false;
    let candidate_panel = theme.candidate_panel_model(
        keytao_theme::CandidatePanelInput {
            preedit: state.preedit.clone(),
            candidates: state
                .candidates
                .iter()
                .map(|candidate| keytao_theme::ThemeCandidate {
                    text: candidate.text.clone(),
                    comment: candidate.comment.clone(),
                    replace: candidate.replace.clone(),
                    delete_chars: candidate.delete_chars,
                    replace_tail: candidate.replace_tail.clone(),
                })
                .collect(),
            highlighted_candidate_index: state.highlighted_candidate_index,
            page: state.page,
            is_last_page: state.is_last_page,
            select_keys: state.select_keys.clone(),
        },
        &ui_capabilities,
    );
    let value = AndroidImeStateJson {
        preedit: state.preedit,
        cursor: state.cursor,
        sel_start: state.sel_start,
        sel_end: state.sel_end,
        candidates: state.candidates,
        highlighted_candidate_index: state.highlighted_candidate_index,
        page_size: state.page_size,
        page: state.page,
        is_last_page: state.is_last_page,
        committed: state.committed.unwrap_or_default(),
        delete_before: state.delete_before,
        replace_original: state.replace_original,
        select_keys: state.select_keys.unwrap_or_default(),
        ascii_mode: state.ascii_mode,
        chord_composer: state.chord_composer,
        modifier_tap_keys: state.modifier_taps,
        switch_hint: state.switch_hint,
        schema_id: state.schema_id,
        schema_name: state.schema_name,
        accepted,
        prediction: state.prediction,
        prediction_source: state.prediction_source,
        prediction_loading: state.prediction_loading,
        cloud_start: state.cloud_start,
        cloud_focused: state.cloud_focused,
        candidate_panel,
    };
    serde_json::to_string(&value).unwrap_or_else(|_| "{}".into())
}

#[cfg(target_os = "android")]
fn android_candidates_json(candidates: Vec<keytao_core::Candidate>) -> String {
    serde_json::to_string(&candidates).unwrap_or_else(|_| "[]".into())
}

#[cfg(target_os = "android")]
fn android_current_theme() -> Arc<keytao_theme::ResolvedImeTheme> {
    Arc::clone(
        &ANDROID_IME_THEME
            .lock()
            .unwrap_or_else(PoisonError::into_inner),
    )
}

#[cfg(target_os = "android")]
fn android_refresh_ime_theme(
    user_theme_path: Option<&Path>,
    system_scheme: keytao_theme::EffectiveColorScheme,
) -> Arc<keytao_theme::ResolvedImeTheme> {
    let theme = Arc::new(keytao_theme::resolve_theme_from_paths_with_system_scheme(
        None,
        user_theme_path,
        system_scheme,
    ));
    *ANDROID_IME_THEME
        .lock()
        .unwrap_or_else(PoisonError::into_inner) = Arc::clone(&theme);
    theme
}

#[cfg(target_os = "android")]
fn android_refresh_presentation_theme(
    user_theme_path: Option<&Path>,
    system_scheme: keytao_theme::EffectiveColorScheme,
) -> Option<Arc<keytao_theme::ResolvedImeTheme>> {
    let mut source = ANDROID_IME_THEME_SOURCE
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    if source
        .user_theme_path
        .as_deref()
        .is_some_and(|path| Some(path) != user_theme_path)
    {
        return None;
    }
    let theme = android_refresh_ime_theme(user_theme_path, system_scheme);
    source.system_scheme = system_scheme;
    Some(theme)
}

#[cfg(target_os = "android")]
fn android_result_json(result: keytao_core::KeyProcessResult) -> String {
    android_state_json(result.state, result.accepted)
}

#[cfg(target_os = "android")]
fn android_set_user_theme_path(path: PathBuf) {
    let mut source = ANDROID_IME_THEME_SOURCE
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    android_refresh_ime_theme(Some(&path), source.system_scheme);
    source.user_theme_path = Some(path);
}

#[cfg(test)]
#[test]
fn ime_theme_stays_cached_until_presentation_refresh() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("theme.yaml");
    std::fs::write(&path, "candidate:\n  labelSuffix: ')'\n").unwrap();
    android_set_user_theme_path(path.clone());
    let initial = android_current_theme();
    assert_eq!(initial.candidate.label_suffix, ")");

    std::fs::remove_file(&path).unwrap();
    let scheme = keytao_theme::EffectiveColorScheme::Light;
    assert!(android_refresh_presentation_theme(None, scheme).is_none());
    assert!(Arc::ptr_eq(&initial, &android_current_theme()));

    let refreshed = android_refresh_presentation_theme(Some(&path), scheme).unwrap();
    assert_eq!(refreshed.candidate.label_suffix, ".");
    assert!(Arc::ptr_eq(&refreshed, &android_current_theme()));
}

#[cfg(any(target_os = "android", test))]
fn parse_android_switch_options_json(raw: &str) -> Option<Vec<(String, bool)>> {
    keytao_core::parse_switch_option_updates_json(raw)
}

#[cfg(test)]
#[test]
fn android_switch_options_parser_is_all_or_nothing_and_bounded() {
    assert!(parse_android_switch_options_json("[]").is_none());
    assert!(parse_android_switch_options_json("{}").is_none());
    assert!(parse_android_switch_options_json(
        r#"[{"name":"s2s","enabled":false},{"name":"s2t","enabled":"bad"}]"#,
    )
    .is_none());
    assert!(parse_android_switch_options_json(r#"[{"name":"","enabled":true}]"#).is_none());
    let over_64 = serde_json::Value::Array(
        (0..65)
            .map(|_| serde_json::json!({"name": "s2t", "enabled": true}))
            .collect(),
    )
    .to_string();
    assert!(parse_android_switch_options_json(&over_64).is_none());
    let exact_64 = serde_json::Value::Array(
        (0..64)
            .map(|_| serde_json::json!({"name": "s2t", "enabled": true}))
            .collect(),
    )
    .to_string();
    assert_eq!(parse_android_switch_options_json(&exact_64).unwrap().len(), 64);
    assert_eq!(
        parse_android_switch_options_json(
            r#"[{"name":"s2s","enabled":false},{"name":"s2t","enabled":true}]"#,
        ),
        Some(vec![("s2s".into(), false), ("s2t".into(), true)])
    );
}

#[cfg(target_os = "android")]
static ANDROID_HABITS_DIR: LazyLock<Mutex<Option<PathBuf>>> = LazyLock::new(|| Mutex::new(None));

#[cfg(target_os = "android")]
fn android_new_runtime(user_dir: &Path, shared_dir: &str) -> keytao_core::ImeRuntime {
    let mut runtime = keytao_core::ImeRuntime::with_dirs(user_dir, shared_dir);
    if let Some(habits_dir) = ANDROID_HABITS_DIR
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone()
    {
        runtime = runtime.with_habits_dir(habits_dir);
    }
    // The app and deployment service load the same library as the :ime host.
    let command = std::fs::read("/proc/self/cmdline").unwrap_or_default();
    let name = command.split(|byte| *byte == 0).next().unwrap_or_default();
    if name.ends_with(b":ime") {
        runtime.with_ime_host()
    } else {
        runtime
    }
}

#[cfg(target_os = "android")]
fn android_install_runtime(runtime: keytao_core::ImeRuntime, user_dir: &Path, shared_dir: &str) {
    if let Ok(mut dirs) = ANDROID_IME_RUNTIME_DIRS.lock() {
        *dirs = Some((user_dir.to_path_buf(), shared_dir.to_string()));
    }
    if let Ok(mut slot) = ANDROID_IME_RUNTIME.lock() {
        *slot = Some(runtime);
    }
}

/// The live runtime when it was built for these directories. Reloading through
/// it makes every session it handed out drop its engine before librime is
/// finalized, so a session the IME still holds cannot keep the previous
/// deployment's config and dictionaries alive.
#[cfg(target_os = "android")]
fn android_runtime_for(user_dir: &Path, shared_dir: &str) -> Option<keytao_core::ImeRuntime> {
    let matches = ANDROID_IME_RUNTIME_DIRS.lock().ok().is_some_and(|dirs| {
        dirs.as_ref().is_some_and(|(known_user, known_shared)| {
            known_user == user_dir && known_shared == shared_dir
        })
    });
    if !matches {
        return None;
    }
    ANDROID_IME_RUNTIME.lock().ok()?.as_ref().cloned()
}

#[cfg(target_os = "android")]
fn android_session<'a>(session: jlong) -> Option<&'a keytao_core::ImeRuntimeSession> {
    if session == 0 {
        return None;
    }
    Some(unsafe { &*(session as *mut keytao_core::ImeRuntimeSession) })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeLogEnabled(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    level: jint,
) -> jboolean {
    android_jni_guard("nativeLogEnabled", 0, || {
        let level = match level {
            1 => keytao_core::runtime_log::Level::Info,
            2 => keytao_core::runtime_log::Level::Verbose,
            _ => return 0,
        };
        keytao_core::runtime_log::enabled(level) as jboolean
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeLogEvent(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    level: jint,
    cat: JString<'_>,
    ev: JString<'_>,
    dur_ms: jni::sys::jdouble,
    kv_json: JString<'_>,
) {
    android_jni_guard("nativeLogEvent", (), || {
        let level = match level {
            1 => keytao_core::runtime_log::Level::Info,
            2 => keytao_core::runtime_log::Level::Verbose,
            _ => return,
        };
        if !keytao_core::runtime_log::enabled(level) {
            return;
        }
        let Some(cat) = optional_jni_text(&mut env, cat) else {
            return;
        };
        let Some(ev) = optional_jni_text(&mut env, ev) else {
            return;
        };
        let kv = if kv_json.is_null() {
            serde_json::Map::new()
        } else {
            let Some(json) = optional_jni_raw_text(&mut env, kv_json) else {
                return;
            };
            let Ok(kv) = serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(&json)
            else {
                return;
            };
            kv
        };
        keytao_core::runtime_log::log_event(
            level,
            &cat,
            &ev,
            (!dur_ms.is_nan()).then_some(dur_ms),
            kv,
        );
    });
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeLogKeystroke(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    ms: jni::sys::jdouble,
) {
    android_jni_guard("nativeLogKeystroke", (), || {
        keytao_core::runtime_log::record_keystroke(ms);
    });
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeLogDrainKeyStats(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) {
    android_jni_guard("nativeLogDrainKeyStats", (), || {
        keytao_core::runtime_log::drain_key_stats();
    });
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeLogFlush(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    timeout_ms: jint,
) {
    android_jni_guard("nativeLogFlush", (), || {
        keytao_core::runtime_log::flush_blocking(std::time::Duration::from_millis(
            timeout_ms.max(0) as u64,
        ));
    });
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeConfigureSystemFontCache(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    cache_path: JString<'_>,
    build_fingerprint: JString<'_>,
    non_blocking: jboolean,
) {
    android_jni_guard("nativeConfigureSystemFontCache", (), || {
        let Some(cache_path) =
            optional_jni_path(&mut env, cache_path).filter(|path| path.is_absolute())
        else {
            return;
        };
        let fingerprint = optional_jni_text(&mut env, build_fingerprint);
        keytao_theme::font_resolution::configure_system_font_cache(
            cache_path,
            fingerprint,
            non_blocking != 0,
        );
    });
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeWarmSystemFontCache(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) -> jboolean {
    android_jni_guard("nativeWarmSystemFontCache", 0, || {
        keytao_theme::font_resolution::warm_system_font_cache() as jboolean
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeTakeSystemFontCacheNeedsWarm(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) -> jboolean {
    android_jni_guard("nativeTakeSystemFontCacheNeedsWarm", 0, || {
        keytao_theme::font_resolution::take_system_font_cache_needs_warm() as jboolean
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeResolveThemeJson(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    default_theme_path: JString<'_>,
    user_theme_path: JString<'_>,
    system_color_scheme: JString<'_>,
) -> jstring {
    android_jni_guard("nativeResolveThemeJson", std::ptr::null_mut(), || {
        let default_path = optional_jni_path(&mut env, default_theme_path);
        let user_path = optional_jni_path(&mut env, user_theme_path);
        let system_scheme = optional_jni_effective_color_scheme(&mut env, system_color_scheme);
        let theme = system_scheme
            .filter(|_| default_path.is_none())
            .and_then(|scheme| android_refresh_presentation_theme(user_path.as_deref(), scheme))
            .unwrap_or_else(|| {
                Arc::new(keytao_theme::resolve_theme_from_paths_with_system_scheme(
                    default_path.as_deref(),
                    user_path.as_deref(),
                    system_scheme.unwrap_or(keytao_theme::EffectiveColorScheme::Light),
                ))
            });
        match keytao_theme::resolved_theme_json(&theme) {
            Ok(json) => jni_string(&mut env, &json),
            Err(error) => jni_string(&mut env, &format!(r#"{{"error":"{error}"}}"#)),
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSyncSystemPalette(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    path: JString<'_>,
    palette_json: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeSyncSystemPalette", 0, || {
        let Some(path) = optional_jni_path(&mut env, path) else {
            return 0;
        };
        let value;
        let palette = if palette_json.is_null() {
            None
        } else {
            let Ok(decoded) = env.get_string(&palette_json) else {
                return 0;
            };
            value = decoded;
            // The palette wire format is ASCII, so no modified UTF-8 conversion is needed.
            let Ok(json) = value.to_str() else {
                return 0;
            };
            Some(json)
        };
        matches!(
            keytao_theme::theme_store::set_system_palette(&path, palette),
            Ok(true)
        ) as jboolean
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeWriteThemeUi(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    path: JString<'_>,
    color_scheme: JString<'_>,
    accent_hex: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeWriteThemeUi", 0, || {
        write_android_theme_appearance(
            &mut env,
            path,
            color_scheme,
            accent_hex,
            None,
            JString::default(),
        )
    })
}

/// Negative radii clear the override; null colors preserve and empty colors clear.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeWriteThemeAppearance(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    path: JString<'_>,
    color_scheme: JString<'_>,
    accent_hex: JString<'_>,
    corner_radius: jni::sys::jfloat,
    background_hex: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeWriteThemeAppearance", 0, || {
        if !corner_radius.is_finite() {
            return 0;
        }
        write_android_theme_appearance(
            &mut env,
            path,
            color_scheme,
            accent_hex,
            Some((corner_radius >= 0.0).then_some(corner_radius)),
            background_hex,
        )
    })
}

#[cfg(target_os = "android")]
fn write_android_theme_appearance(
    env: &mut JNIEnv<'_>,
    path: JString<'_>,
    color_scheme: JString<'_>,
    accent_hex: JString<'_>,
    corner_radius: Option<Option<f32>>,
    background_hex: JString<'_>,
) -> jboolean {
    let Some(path) = optional_jni_path(env, path) else {
        return 0;
    };
    let Some(color_scheme) = optional_jni_text(env, color_scheme) else {
        return 0;
    };
    let color_scheme = match color_scheme.to_ascii_lowercase().as_str() {
        "auto" => keytao_theme::UiColorScheme::Auto,
        "light" => keytao_theme::UiColorScheme::Light,
        "dark" => keytao_theme::UiColorScheme::Dark,
        _ => return 0,
    };
    let mut color = |value: JString<'_>| {
        if value.is_null() {
            Ok(None)
        } else {
            env.get_string(&value)
                .map(|value| Some(value.to_string_lossy().trim().to_owned()))
        }
    };
    let (Ok(accent_hex), Ok(background_hex)) = (color(accent_hex), color(background_hex)) else {
        return 0;
    };
    if keytao_theme::write_theme_appearance_to_path(
        &path,
        color_scheme,
        accent_hex,
        corner_radius,
        background_hex,
    )
    .is_err()
    {
        return 0;
    }
    1
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDefaultKeyboardYaml(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) -> jstring {
    android_jni_guard("nativeDefaultKeyboardYaml", std::ptr::null_mut(), || {
        jni_string(&mut env, keytao_theme::default_keyboard_yaml())
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeResolveKeyboardJson(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    default_keyboard_path: JString<'_>,
    user_keyboard_path: JString<'_>,
) -> jstring {
    android_jni_guard("nativeResolveKeyboardJson", std::ptr::null_mut(), || {
        let default_path = optional_jni_path(&mut env, default_keyboard_path);
        let user_path = optional_jni_path(&mut env, user_keyboard_path);
        // Null on a read failure: the IME caches what it gets, never the bundled default.
        let Ok(keyboard) = keytao_theme::resolve_keyboard_from_paths(
            default_path.as_deref(),
            user_path.as_deref(),
        ) else {
            return std::ptr::null_mut();
        };
        match keytao_theme::resolved_keyboard_json(&keyboard) {
            Ok(json) => jni_string(&mut env, &json),
            Err(error) => {
                eprintln!("[keytao-keyboard-fallback] id={} stage=jni_serialize reason={error}", keyboard.id);
                std::ptr::null_mut()
            }
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeListKeyboardsJson(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_keyboard_path: JString<'_>,
) -> jstring {
    android_jni_guard("nativeListKeyboardsJson", std::ptr::null_mut(), || {
        let Some(user_path) = optional_jni_path(&mut env, user_keyboard_path) else {
            return jni_string(&mut env, "[]");
        };
        match keytao_theme::keyboard_store::list_keyboards(&user_path)
            .and_then(|list| serde_json::to_string(&list).map_err(|e| e.to_string()))
        {
            Ok(json) => jni_string(&mut env, &json),
            Err(_) => jni_string(&mut env, "[]"),
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeApplyKeyboard(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_keyboard_path: JString<'_>,
    keyboard_id: JString<'_>,
) -> jint {
    android_jni_guard("nativeApplyKeyboard", 0, || {
        let Some(user_path) = optional_jni_path(&mut env, user_keyboard_path) else {
            return 0;
        };
        let Ok(id) = env.get_string(&keyboard_id).map(|s| s.to_string_lossy().into_owned()) else {
            return 0;
        };
        if keytao_theme::keyboard_store::apply_keyboard(&user_path, &id).is_ok() {
            1
        } else {
            0
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeListThemesJson(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    theme_path: JString<'_>,
) -> jstring {
    let json = android_jni_guard("nativeListThemesJson", None, || {
        let path = optional_jni_path(&mut env, theme_path)?;
        let themes = keytao_theme::theme_store::list_switcher_themes(&path).ok()?;
        serde_json::to_string(&themes).ok()
    });
    jni_string(&mut env, json.as_deref().unwrap_or("[]"))
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeApplyTheme(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    theme_path: JString<'_>,
    theme_id: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeApplyTheme", 0, || {
        let Some(path) = optional_jni_path(&mut env, theme_path) else {
            return 0;
        };
        let Some(id) = optional_jni_text(&mut env, theme_id) else {
            return 0;
        };
        // ponytail: App and IME writes are atomic, with the last writer winning.
        crate::theme_library::apply_theme_at(&path, &id)
            .is_ok()
            .into()
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeEngineEnabled(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeEngineEnabled", 1, || {
        optional_jni_path(&mut env, user_dir)
            .is_none_or(|root| keytao_core::engine_choice::is_enabled(&root))
            .into()
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSuspendEngine(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeSuspendEngine", 0, || {
        let Some(root) = optional_jni_path(&mut env, user_dir) else {
            return 0;
        };
        if keytao_core::engine_choice::is_enabled(&root) {
            return 0;
        }
        let shared = root.join("rime-data").to_string_lossy().into_owned();
        android_runtime_for(&root, &shared)
            .is_none_or(|runtime| runtime.shutdown().is_ok())
            .into()
    })
}

#[cfg(target_os = "android")]
fn android_prefers_libjd(root: &Path) -> bool {
    crate::libjd::input_engine(root) == keytao_core::engine_choice::PackageEngine::LibjdEngine
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHasDeployedSchema(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeHasDeployedSchema", 0, || {
        let Some(user_dir) = optional_jni_path(&mut env, user_dir) else {
            return 0;
        };
        if android_prefers_libjd(&user_dir) {
            keytao_core::android_libjd_ready(&user_dir) as jboolean
        } else {
            keytao_core::schema_build_is_available(&user_dir) as jboolean
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeIsolatedSchemaState(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jint {
    android_jni_guard("nativeIsolatedSchemaState", 0, || {
        let Some(root) = optional_jni_path(&mut env, user_dir) else {
            return 0;
        };
        let prefers_libjd = android_prefers_libjd(&root);
        if prefers_libjd && keytao_core::android_libjd_ready(&root) {
            return 2;
        }
        match keytao_core::isolated_ime_schema_state(&root, &root.join("rime-data")) {
            None => -1,
            Some(state) if !prefers_libjd && state.deployed => 2,
            Some(state) => jint::from(state.installed),
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDeploymentInProgress(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeDeploymentInProgress", 0, || {
        optional_jni_path(&mut env, user_dir)
            .is_some_and(|root| keytao_core::deployment_in_progress(&root)) as jboolean
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDeploymentHint(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jstring {
    android_jni_guard("nativeDeploymentHint", std::ptr::null_mut(), || {
        let Some(root) = optional_jni_path(&mut env, user_dir) else {
            return std::ptr::null_mut();
        };
        let hint = ANDROID_DEPLOYMENT_STATE
            .lock()
            .ok()
            .and_then(|mut state| state.hint(&root));
        keytao_core::DeploymentState::display_hint(&root, hint)
            .as_deref()
            .map_or(std::ptr::null_mut(), |hint| jni_string(&mut env, hint))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDeploymentProgressMessage(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jstring {
    android_jni_guard("nativeDeploymentProgressMessage", std::ptr::null_mut(), || {
        optional_jni_path(&mut env, user_dir)
            .and_then(|root| keytao_core::deployment_progress_message(&root))
            .as_deref()
            .map_or(std::ptr::null_mut(), |hint| jni_string(&mut env, hint))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSchemeOperationProgress(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jstring {
    android_jni_guard("nativeSchemeOperationProgress", std::ptr::null_mut(), || {
        optional_jni_path(&mut env, user_dir)
            .and_then(|root| keytao_core::scheme_operation_progress_message(&root))
            .as_deref()
            .map_or(std::ptr::null_mut(), |message| jni_string(&mut env, message))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDeploymentBlocksInput(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeDeploymentBlocksInput", 0, || {
        let Some(root) = optional_jni_path(&mut env, user_dir) else {
            return 0;
        };
        ANDROID_DEPLOYMENT_STATE
            .lock()
            .ok()
            .is_some_and(|state| state.blocks_input(&root)) as jboolean
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDeploymentKeyPressed(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jstring {
    android_jni_guard("nativeDeploymentKeyPressed", std::ptr::null_mut(), || {
        let Some(root) = optional_jni_path(&mut env, user_dir) else {
            return std::ptr::null_mut();
        };
        let hint = ANDROID_DEPLOYMENT_STATE.lock().ok().and_then(|mut state| {
            state.key_pressed(&root);
            state.cached_hint()
        });
        keytao_core::DeploymentState::display_hint(&root, hint)
            .as_deref()
            .map_or(std::ptr::null_mut(), |hint| jni_string(&mut env, hint))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeResetDeploymentInput(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) {
    android_jni_guard("nativeResetDeploymentInput", (), || {
        if let Ok(mut state) = ANDROID_DEPLOYMENT_STATE.lock() {
            state.reset_input();
        }
    });
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeRetainSession(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jlong {
    android_jni_guard("nativeRetainSession", 0, || {
        android_session(session)
            .map(|session| Box::into_raw(Box::new(session.clone())) as jlong)
            .unwrap_or(0)
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativePrewarm(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jboolean {
    android_jni_guard("nativePrewarm", 0, || {
        let runtime = ANDROID_IME_RUNTIME
            .lock()
            .ok()
            .and_then(|slot| slot.clone());
        let root = ANDROID_IME_RUNTIME_DIRS
            .lock()
            .ok()
            .and_then(|dirs| dirs.as_ref().map(|(root, _)| root.clone()));
        let (Some(runtime), Some(root)) = (runtime, root) else {
            return 0;
        };
        let result = runtime.prewarm(android_session(session));
        if let Ok(mut state) = ANDROID_DEPLOYMENT_STATE.lock() {
            if result.is_ok() {
                state.loaded(&root);
            } else if !keytao_core::deployment_in_progress(&root)
                && result
                    .as_ref()
                    .err()
                    .is_some_and(|error| error != "Rime generation changed")
            {
                state.failed();
            }
        }
        result.is_ok() as jboolean
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeCompleteDeployment(
    #[cfg_attr(not(debug_assertions), allow(unused_mut))] mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeCompleteDeployment", 0, || {
        #[cfg(not(debug_assertions))]
        {
            let _ = (&env, &user_dir);
            0
        }
        #[cfg(debug_assertions)]
        {
            let Some(user_dir) = optional_jni_path(&mut env, user_dir) else {
                return 0;
            };
            let result = keytao_core::complete_deployment_with_cleanup(&user_dir, || {
                crate::deploy::verify_android_deployment(&user_dir)
                    .map_err(|error| error.to_string())?;
                keytao_core::prune_rime_build_artifacts(
                    &user_dir,
                    Some(&user_dir.join("rime-data")),
                )
                .map(|_| ())
            });
            match result {
                Ok(()) => 1,
                Err(error) => {
                    let _ = keytao_core::mark_deployment_failed(&user_dir);
                    android_log::error(&format!("complete deployment: {error}"));
                    0
                }
            }
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDeployPackages(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
    has_plan: jboolean,
) -> jstring {
    android_jni_guard("nativeDeployPackages", std::ptr::null_mut(), || {
        use keytao_core::isolated_deploy::{deploy_packages, PackageDeployTarget};
        use std::io::Write;

        let result = (|| {
            let root = optional_jni_path(&mut env, user_dir).ok_or("missing user directory")?;
            if keytao_core::RuntimeDirs::needs_migration(&root) {
                return Err("scheme directory migration is required before deployment".to_string());
            }
            crate::deploy::run_android_deploy_request(
                &root,
                has_plan != 0,
                |plan, journal| {
                    let claimed = plan.with_extension("running");
                    std::fs::rename(plan, &claimed)
                        .map_err(|error| format!("claim Android deployment plan: {error}"))?;
                    let bytes = std::fs::read(&claimed);
                    let _ = std::fs::remove_file(claimed);
                    let bytes =
                        bytes.map_err(|error| format!("read Android deployment plan: {error}"))?;
                    let targets: Vec<PackageDeployTarget> = serde_json::from_slice(&bytes)
                        .map_err(|error| format!("decode Android deployment plan: {error}"))?;
                    let mut journal = std::fs::OpenOptions::new()
                        .append(true)
                        .open(journal)
                        .map_err(|error| format!("open Android deployment progress: {error}"))?;
                    let mut journal_error = None;
                    let mut stamp_error = None;
                    let result = deploy_packages(
                        &root,
                        &root.join("rime-data"),
                        None,
                        &targets,
                        |progress| {
                            if progress.step == keytao_core::DeployStep::Done
                                && keytao_core::RuntimeDirs::active_package_key(&root).as_deref()
                                    == Some(progress.package_key.as_str())
                            {
                                stamp_error = keytao_core::ReloadStamp::write_package(
                                    &root,
                                    &progress.package_key,
                                )
                                .err()
                                .map(|error| format!("系统输入法重载通知失败：{error}"));
                            }
                            if journal_error.is_none() {
                                journal_error = (|| -> std::io::Result<()> {
                                    let mut line = serde_json::to_vec(&progress)?;
                                    line.push(b'\n');
                                    journal.write_all(&line)
                                })()
                                .err();
                            }
                        },
                    );
                    Ok([
                        result.err(),
                        stamp_error,
                        journal_error
                            .map(|error| format!("write Android deployment progress: {error}")),
                    ]
                    .into_iter()
                    .flatten()
                    .collect::<Vec<_>>()
                    .join("\n"))
                },
                || {
                    let data_dir = keytao_core::android_libjd_data_root()
                        .ok_or("missing Android app data directory")?;
                    crate::deploy::deploy_active_package_standalone(data_dir, &root)
                },
            )
        })();
        jni_string(&mut env, &result.unwrap_or_else(|error| error))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeInit(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
    deploy: jboolean,
) -> jboolean {
    android_jni_guard("nativeInit", 0, || {
        let Some(user_dir) = optional_jni_path(&mut env, user_dir) else {
            return 0;
        };
        let user_theme_path = user_dir.join("theme.yaml");
        let shared_dir = user_dir.join("rime-data").to_string_lossy().into_owned();

        let runtime = android_new_runtime(&user_dir, &shared_dir);
        let init_result = if deploy != 0 && cfg!(debug_assertions) {
            runtime.init()
        } else if deploy != 0 {
            return 0;
        } else {
            runtime.init_without_deploy()
        };
        if init_result.is_err() {
            return 0;
        }
        android_set_user_theme_path(user_theme_path);
        android_install_runtime(runtime, &user_dir, &shared_dir);
        1
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeReinitialize(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeReinitialize", 0, || {
        let Some(user_dir) = optional_jni_path(&mut env, user_dir) else {
            return 0;
        };
        let user_theme_path = user_dir.join("theme.yaml");
        let shared_dir = user_dir.join("rime-data").to_string_lossy().into_owned();
        // The runtime knows every session it handed out, so reloading through it
        // drops their engines before librime is finalized. Going around it would
        // leave a session the IME still holds pointing at a torn-down librime.
        let runtime = android_runtime_for(&user_dir, &shared_dir);
        if runtime
            .as_ref()
            .is_some_and(|runtime| runtime.reload_without_deploy().is_ok())
        {
            android_set_user_theme_path(user_theme_path);
            return 1;
        }

        let legacy_rime = keytao_core::engine_choice::is_enabled(&user_dir)
            && !android_prefers_libjd(&user_dir)
            && keytao_core::RuntimeDirs::needs_migration(&user_dir);
        if runtime.is_some() && (!legacy_rime || keytao_core::deployment_in_progress(&user_dir)) {
            return 0;
        }
        if legacy_rime {
            if let Ok(mut slot) = ANDROID_IME_RUNTIME.lock() {
                *slot = None;
            }
            if keytao_core::reinitialize(
                user_dir.to_string_lossy().into_owned(),
                shared_dir.clone(),
            )
            .is_err()
            {
                return 0;
            }
        }

        let runtime = android_new_runtime(&user_dir, &shared_dir);
        if runtime.init_without_deploy().is_err() {
            return 0;
        }
        android_set_user_theme_path(user_theme_path);
        android_install_runtime(runtime, &user_dir, &shared_dir);
        1
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeCreateSession(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) -> jlong {
    android_jni_guard("nativeCreateSession", 0, || {
        let Ok(slot) = ANDROID_IME_RUNTIME.lock() else {
            return 0;
        };
        let Some(runtime) = slot.as_ref().cloned() else {
            return 0;
        };
        drop(slot);
        match runtime.create_session() {
            Ok(session) => Box::into_raw(Box::new(session)) as jlong,
            Err(_) => 0,
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDestroySession(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) {
    android_jni_guard("nativeDestroySession", (), || {
        if session == 0 {
            return;
        }
        unsafe {
            drop(Box::from_raw(
                session as *mut keytao_core::ImeRuntimeSession,
            ));
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeConfigurePrediction(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    data_dir: JString<'_>,
    callback: JObject<'_>,
) {
    android_jni_guard("nativeConfigurePrediction", (), || {
        let Some(session) = android_session(session) else {
            return;
        };
        let Some(data_dir) = optional_jni_path(&mut env, data_dir) else {
            return;
        };
        let (Ok(vm), Ok(callback)) = (env.get_java_vm(), env.new_global_ref(callback)) else {
            return;
        };
        let runtime = ANDROID_IME_RUNTIME.lock().ok().and_then(|slot| slot.clone());
        let Some(runtime) = runtime else {
            return;
        };
        session.set_state_callback(Some(Arc::new(move || {
            if let Ok(mut env) = vm.attach_current_thread() {
                if env.call_method(callback.as_obj(), "run", "()V", &[]).is_err() {
                    let _ = env.exception_clear();
                }
            }
        })));
        runtime.set_prediction_provider(Some(Arc::new(
            crate::prediction::HttpPredictionProvider::for_data_dir(data_dir),
        )));
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeTriggerArmedPrediction(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jboolean {
    android_jni_guard("nativeTriggerArmedPrediction", 0, || {
        android_session(session).is_some_and(|session| session.trigger_armed_prediction()) as jboolean
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeInvalidatePredictionContext(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) {
    android_jni_guard("nativeInvalidatePredictionContext", (), || {
        if let Some(session) = android_session(session) {
            session.invalidate_prediction_context();
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDiscardPredictionAfterDelete(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) {
    android_jni_guard("nativeDiscardPredictionAfterDelete", (), || {
        if let Some(session) = android_session(session) {
            session.discard_prediction_after_delete();
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSetInputHabitsDir(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    dir: JString<'_>,
) {
    android_jni_guard("nativeSetInputHabitsDir", (), || {
        let parsed = optional_jni_path(&mut env, dir).filter(|path| path.is_absolute());
        *ANDROID_HABITS_DIR
            .lock()
            .unwrap_or_else(PoisonError::into_inner) = parsed.clone();
        let runtime = ANDROID_IME_RUNTIME
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        if let Some(runtime) = runtime {
            runtime.set_habits_dir(parsed);
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSyncInputHabits(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) {
    android_jni_guard("nativeSyncInputHabits", (), || {
        let runtime = ANDROID_IME_RUNTIME
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        if let Some(runtime) = runtime {
            runtime.sync_input_habits();
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeMemoryReminderStep(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) -> jint {
    android_jni_guard("nativeMemoryReminderStep", 0, || {
        let runtime = ANDROID_IME_RUNTIME
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        runtime
            .and_then(|rt| rt.memory_reminder_step())
            .map(|step| step.min(i32::MAX as u32) as jint)
            .unwrap_or(0)
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeMemoryReminderShown(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    step: jint,
) -> jboolean {
    android_jni_guard("nativeMemoryReminderShown", 0, || {
        if step <= 0 {
            return 0;
        }
        let runtime = ANDROID_IME_RUNTIME
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        jboolean::from(runtime.is_some_and(|rt| rt.mark_memory_reminder_shown(step as u32)))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeMarkPredictionInUse(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) {
    android_jni_guard("nativeMarkPredictionInUse", (), || {
        if let Some(session) = android_session(session) {
            session.mark_prediction_in_use();
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeForgetHabitSuggestion(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    text: JString<'_>,
) -> jstring {
    android_jni_guard("nativeForgetHabitSuggestion", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(text) = optional_jni_raw_text(&mut env, text) else {
            return std::ptr::null_mut();
        };
        let Some(state) = session.forget_habit_suggestion(&text) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, true))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSessionState(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeSessionState", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(session.peek_state(), false))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDrainPendingState(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeDrainPendingState", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(session.state(), false))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeProcessKey(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    keyval: jint,
    modifiers: jint,
) -> jstring {
    android_jni_guard("nativeProcessKey", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(result) = session.process_key_result(keyval as u32, modifiers as u32) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_result_json(result))
    })
}

/// `Return` handling shared by every frontend: librime decides, and only if it
/// passes the key back is the raw input committed.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeProcessEnter(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeProcessEnter", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(result) = session.process_enter() else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_result_json(result))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSelectCandidate(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    index: jint,
) -> jstring {
    android_jni_guard("nativeSelectCandidate", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(state) = session.select_candidate_on_page(index.max(0) as usize) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, true))
    })
}

/// Forget a learned phrase, the action behind "delete candidate" gestures.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeDeleteCandidate(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    index: jint,
) -> jstring {
    android_jni_guard("nativeDeleteCandidate", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some((state, deleted)) = session.delete_candidate_on_page_result(index.max(0) as usize)
        else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, deleted))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeCandidateWordTarget(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    index: jint,
) -> jstring {
    android_jni_guard("nativeCandidateWordTarget", std::ptr::null_mut(), || {
        let target = usize::try_from(index).ok()
            .and_then(|index| android_session(session)?.candidate_word_action_global(index))
            .and_then(|action| serde_json::to_string(&action).ok());
        target.map_or(std::ptr::null_mut(), |json| jni_string(&mut env, &json))
    })
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeLoadedPackageKey(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeLoadedPackageKey", std::ptr::null_mut(), || {
        android_session(session)
            .and_then(|session| session.loaded_package_key())
            .map_or(std::ptr::null_mut(), |key| jni_string(&mut env, &key))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeCandidateIsUserPhrase(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    index: jint,
) -> jboolean {
    android_jni_guard(
        "nativeCandidateIsUserPhrase",
        0,
        || match android_session(session)
            .and_then(|session| session.candidate_is_user_phrase_on_page(index.max(0) as usize))
        {
            Some(true) => 1,
            _ => 0,
        },
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSelectCandidateGlobal(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    index: jint,
    native_only: jboolean,
) -> jstring {
    android_jni_guard("nativeSelectCandidateGlobal", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let index = index.max(0) as usize;
        let state = if native_only != 0 {
            session.select_native_candidate_global(index)
        } else {
            session.select_candidate_global(index)
        };
        let Some(state) = state else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, true))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeAllCandidates(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    limit: jint,
) -> jstring {
    android_jni_guard("nativeAllCandidates", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(candidates) = session.all_candidates_limited(limit.max(0) as usize) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_candidates_json(candidates))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeListSchemas(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeListSchemas", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(schemas) = session.list_schemas() else {
            return std::ptr::null_mut();
        };
        let Ok(json) = serde_json::to_string(&schemas) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &json)
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeListSwitcherPackages(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeListSwitcherPackages", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Ok(json) = serde_json::to_string(&session.list_switcher_packages()) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &json)
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSelectPackageSchema(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    package_key: JString<'_>,
    schema_id: JString<'_>,
) -> jstring {
    android_jni_guard("nativeSelectPackageSchema", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(package_key) = optional_jni_text(&mut env, package_key) else {
            return std::ptr::null_mut();
        };
        let Some(schema_id) = optional_jni_text(&mut env, schema_id) else {
            return std::ptr::null_mut();
        };
        let Some(result) = session.select_package_schema(&package_key, &schema_id) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(result.state, result.accepted))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSchemaSwitches(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeSchemaSwitches", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(switches) = session.schema_switches() else {
            return std::ptr::null_mut();
        };
        let Ok(json) = serde_json::to_string(&switches) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &json)
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeCurrentSchema(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeCurrentSchema", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(schema) = session.current_schema() else {
            return std::ptr::null_mut();
        };
        let Ok(json) = serde_json::to_string(&schema) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &json)
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSelectSchema(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    schema_id: JString<'_>,
) -> jstring {
    android_jni_guard("nativeSelectSchema", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(schema_id) = optional_jni_text(&mut env, schema_id) else {
            return std::ptr::null_mut();
        };
        let Ok(state) = session.select_schema(&schema_id) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, false))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeGetOption(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    option_name: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeGetOption", 0, || {
        let Some(session) = android_session(session) else {
            return 0;
        };
        let Some(option_name) = optional_jni_text(&mut env, option_name) else {
            return 0;
        };
        if session.get_option(&option_name) {
            1
        } else {
            0
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSetOption(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    option_name: JString<'_>,
    enabled: jboolean,
) -> jstring {
    android_jni_guard("nativeSetOption", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(option_name) = optional_jni_text(&mut env, option_name) else {
            return std::ptr::null_mut();
        };
        let Some(state) = session.set_option(&option_name, enabled != 0) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, false))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSetSwitchOptions(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    options_json: JString<'_>,
) -> jstring {
    android_jni_guard("nativeSetSwitchOptions", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(raw) = optional_jni_text(&mut env, options_json) else {
            return std::ptr::null_mut();
        };
        let Some(pairs) = parse_android_switch_options_json(&raw) else {
            return std::ptr::null_mut();
        };
        let Some(state) = session.set_schema_switch_options(&pairs) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, false))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeChangePage(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    backward: jboolean,
) -> jstring {
    android_jni_guard("nativeChangePage", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(state) = session.change_page(backward != 0) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, true))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeReset(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeReset", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(state) = session.reset() else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, true))
    })
}

/// Commit what is being composed; the path to take when the input context ends
/// and the composition must not be lost.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeCommitComposition(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeCommitComposition", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(state) = session.commit_composition() else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, true))
    })
}

/// Discard what is being composed; the path to take when the input context ends
/// and the composition must not reach the editor.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeClearComposition(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_jni_guard("nativeClearComposition", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(state) = session.clear_composition() else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, true))
    })
}

/// Declare what the current editor allows. Password and PIN fields pass
/// `composing = false`, which stops keys from reaching librime at all, so no
/// preedit appears and nothing is learned. Returns the state to apply.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSetEditorPolicy(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    composing: jboolean,
    learning: jboolean,
    candidate_word_actions: jboolean,
) -> jstring {
    android_jni_guard("nativeSetEditorPolicy", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(state) = session.set_input_policy(keytao_core::InputContextPolicy {
            composing: composing != 0,
            learning: learning != 0,
            allow_explicit_word_actions: candidate_word_actions != 0 && learning == 0,
        }) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, true))
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeSetAsciiMode(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    enabled: jboolean,
) -> jstring {
    android_jni_guard("nativeSetAsciiMode", std::ptr::null_mut(), || {
        let Some(session) = android_session(session) else {
            return std::ptr::null_mut();
        };
        let Some(state) = session.set_ascii_mode(enabled != 0) else {
            return std::ptr::null_mut();
        };
        jni_string(&mut env, &android_state_json(state, true))
    })
}

/// The X11 keysym a soft keyboard key should send, or 0 when the text is not a
/// single typable character and has to be committed directly instead.
///
/// Latin-1 maps onto itself and everything else uses X11's `0x01000000 | cp`
/// encoding, so `（` (U+FF08) never arrives as `XK_BackSpace`.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeTextToKeysym(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    text: JString<'_>,
) -> jint {
    android_jni_guard("nativeTextToKeysym", 0, || {
        let Some(text) = optional_jni_raw_text(&mut env, text) else {
            return 0;
        };
        keytao_core::key_policy::keysym_for_text(&text).unwrap_or(0) as jint
    })
}

/// Whether a key must be handed straight to the editor instead of librime.
///
/// `ascii_mode` deliberately plays no part: English mode still needs librime's
/// `ascii_composer` to see the key, and Control/Alt chords carry Rime's own
/// switcher hotkeys, so only window-system modifiers pass through early.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeShouldBypassKey(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    keyval: jint,
    modifiers: jint,
) -> jboolean {
    android_jni_guard("nativeShouldBypassKey", 0, || {
        let Some(session) = android_session(session) else {
            return 0;
        };
        let state = session.state();
        if keytao_core::key_policy::should_bypass_empty_composition(
            keyval as u32,
            modifiers as u32,
            &state,
        ) {
            1
        } else {
            0
        }
    })
}

/// Map a Unicode scalar offset into `text` to a UTF-16 code unit offset, the
/// unit `InputConnection` counts in.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeUtf16OffsetFromChars(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    text: JString<'_>,
    char_offset: jint,
) -> jint {
    android_jni_guard("nativeUtf16OffsetFromChars", 0, || {
        let Some(text) = optional_jni_raw_text(&mut env, text) else {
            return 0;
        };
        keytao_core::utf16_offset_from_chars(&text, char_offset.max(0) as usize) as jint
    })
}

/// Signature of the reload signal in `user_dir`, or null when no deployment has
/// requested a reload yet. The format is keytao-core's; the IME must not invent
/// its own, otherwise the same deployment reloads on some platforms only.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeReloadStampSignature(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jstring {
    android_jni_guard("nativeReloadStampSignature", std::ptr::null_mut(), || {
        let Some(user_dir) = optional_jni_path(&mut env, user_dir) else {
            return std::ptr::null_mut();
        };
        match keytao_core::ReloadStamp::current_signature(&user_dir) {
            Some(signature) => jni_string(&mut env, &signature),
            None => std::ptr::null_mut(),
        }
    })
}

/// Path of the reload signal inside `user_dir`.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeReloadStampPath(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
) -> jstring {
    android_jni_guard("nativeReloadStampPath", std::ptr::null_mut(), || {
        let Some(user_dir) = optional_jni_path(&mut env, user_dir) else {
            return std::ptr::null_mut();
        };
        jni_string(
            &mut env,
            &keytao_core::ReloadStamp::path(&user_dir).to_string_lossy(),
        )
    })
}

/// Add a user word directly from the Android IME native quick-add popup (`ozz`),
/// avoiding any overlay permission or secondary Flutter engine launch.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeQuickAddUserWord(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
    package_key: JString<'_>,
    schema_id: JString<'_>,
    word: JString<'_>,
    code: JString<'_>,
) -> jstring {
    android_jni_guard("nativeQuickAddUserWord", std::ptr::null_mut(), || {
        let Some(user_dir) = optional_jni_path(&mut env, user_dir) else {
            return jni_string(
                &mut env,
                &serde_json::json!({ "ok": false, "error": "缺少输入法数据目录" }).to_string(),
            );
        };
        let package_key = optional_jni_text(&mut env, package_key);
        let schema_id = optional_jni_text(&mut env, schema_id);
        let word = optional_jni_raw_text(&mut env, word).unwrap_or_default();
        let code = optional_jni_raw_text(&mut env, code).unwrap_or_default();
        let payload = match crate::user_words::quick_add_ime_user_word(
            &user_dir,
            package_key.as_deref(),
            schema_id.as_deref(),
            &word,
            &code,
        ) {
            Ok(result) => serde_json::json!({
                "ok": true,
                "word": result.word,
                "code": result.code,
                "alreadyExists": result.already_exists,
                "message": result.message,
                "needsDeploy": result.needs_deploy,
            }),
            Err(error) => serde_json::json!({
                "ok": false,
                "error": error.to_string(),
            }),
        };
        jni_string(&mut env, &payload.to_string())
    })
}

/// Executes Android IME candidate word actions (`pin_candidate`, `hide_candidate`,
/// `replace_candidate`, `restore_chain`) directly through `dictionary_editor`.
#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeCandidateWordAction(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    user_dir: JString<'_>,
    package_key: JString<'_>,
    schema_id: JString<'_>,
    action: JString<'_>,
    word: JString<'_>,
    code: JString<'_>,
    new_word: JString<'_>,
    new_code: JString<'_>,
    restore_chain_json: JString<'_>,
) -> jstring {
    android_jni_guard("nativeCandidateWordAction", std::ptr::null_mut(), || {
        let Some(user_dir) = optional_jni_path(&mut env, user_dir) else {
            return jni_string(
                &mut env,
                &serde_json::json!({ "ok": false, "error": "缺少输入法数据目录" }).to_string(),
            );
        };
        let package_key = optional_jni_text(&mut env, package_key).unwrap_or_default();
        let schema_id = optional_jni_text(&mut env, schema_id).unwrap_or_default();
        let action = optional_jni_text(&mut env, action).unwrap_or_default();
        let word = optional_jni_raw_text(&mut env, word).unwrap_or_default();
        let code = optional_jni_raw_text(&mut env, code).unwrap_or_default();
        let new_word = optional_jni_raw_text(&mut env, new_word);
        let new_code = optional_jni_raw_text(&mut env, new_code);
        let restore_words = optional_jni_raw_text(&mut env, restore_chain_json)
            .and_then(|raw| serde_json::from_str::<Vec<String>>(&raw).ok());
        let data_dir = keytao_core::android_libjd_data_root();
        let payload = match crate::dictionary_editor::ime_candidate_word_action(
            &user_dir,
            data_dir.as_deref(),
            &package_key,
            &schema_id,
            &action,
            &word,
            &code,
            new_word.as_deref(),
            new_code.as_deref(),
            restore_words.as_deref(),
        ) {
            Ok(result) => serde_json::json!({
                "ok": true,
                "message": result.message,
                "resolvedCode": result.resolved_code,
                "needsDeploy": result.needs_deploy,
                "previousChain": result.previous_chain,
            }),
            Err(error) => serde_json::json!({
                "ok": false,
                "error": error.to_string(),
            }),
        };
        jni_string(&mut env, &payload.to_string())
    })
}

// ── Handwriting recognizer & session state machine ──────────────────────────

#[cfg(target_os = "android")]
static ANDROID_HANDWRITING_RECOGNIZER: LazyLock<keytao_handwriting::Recognizer> =
    LazyLock::new(keytao_handwriting::Recognizer::new_unloaded);

#[cfg(target_os = "android")]
static ANDROID_HW_NEXT_SESSION_ID: std::sync::atomic::AtomicI64 =
    std::sync::atomic::AtomicI64::new(1);

#[cfg(target_os = "android")]
static ANDROID_HW_SESSIONS: LazyLock<
    Mutex<std::collections::HashMap<i64, Arc<Mutex<keytao_handwriting::Session>>>>,
> = LazyLock::new(|| Mutex::new(std::collections::HashMap::new()));

#[cfg(target_os = "android")]
fn android_hw_jni_json(
    name: &str,
    mut env: JNIEnv<'_>,
    fallback: impl FnOnce() -> String,
    body: impl FnOnce(&mut JNIEnv<'_>) -> String,
) -> jstring {
    let mut fallback = Some(fallback);
    let json = android_jni_guard(name, None, || Some(body(&mut env))).unwrap_or_else(|| {
        fallback
            .take()
            .map(|f| f())
            .unwrap_or_else(|| "{}".to_string())
    });
    android_jni_guard(name, std::ptr::null_mut(), || {
        if env.exception_check().unwrap_or(false) {
            let _ = env.exception_clear();
        }
        jni_string(&mut env, &json)
    })
}

#[cfg(target_os = "android")]
fn android_hw_with_session(
    name: &str,
    env: JNIEnv<'_>,
    session: jlong,
    f: impl FnOnce(
        &mut JNIEnv<'_>,
        &mut keytao_handwriting::Session,
    ) -> keytao_handwriting::SessionResponse,
) -> jstring {
    android_hw_jni_json(
        name,
        env,
        || {
            serde_json::to_string(&keytao_handwriting::SessionResponse::idle())
                .unwrap_or_else(|_| "{}".to_string())
        },
        |env| {
            let entry = if session <= 0 {
                None
            } else {
                ANDROID_HW_SESSIONS
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .get(&session)
                    .cloned()
            };
            let resp = match entry {
                Some(entry) => {
                    let mut guard = entry.lock().unwrap_or_else(PoisonError::into_inner);
                    f(env, &mut guard)
                }
                None => keytao_handwriting::SessionResponse::idle(),
            };
            serde_json::to_string(&resp).unwrap_or_else(|_| "{}".to_string())
        },
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingLoadFile(
    mut env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    path: JString<'_>,
) -> jboolean {
    android_jni_guard("nativeHandwritingLoadFile", JNI_FALSE, || {
        let Some(path) = optional_jni_path(&mut env, path).filter(|p| p.is_absolute()) else {
            return JNI_FALSE;
        };
        if ANDROID_HANDWRITING_RECOGNIZER.reload_file(&path).is_ok() {
            JNI_TRUE
        } else {
            JNI_FALSE
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingLoadBytes(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    bytes: JByteArray<'_>,
) -> jboolean {
    android_jni_guard("nativeHandwritingLoadBytes", JNI_FALSE, || {
        if bytes.is_null() {
            return JNI_FALSE;
        }
        let Ok(raw) = env.convert_byte_array(bytes) else {
            return JNI_FALSE;
        };
        if raw.is_empty() {
            return JNI_FALSE;
        }
        if ANDROID_HANDWRITING_RECOGNIZER.reload_bytes(raw).is_ok() {
            JNI_TRUE
        } else {
            JNI_FALSE
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingIsLoaded(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) -> jboolean {
    android_jni_guard("nativeHandwritingIsLoaded", JNI_FALSE, || {
        if ANDROID_HANDWRITING_RECOGNIZER.is_loaded() {
            JNI_TRUE
        } else {
            JNI_FALSE
        }
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingUnload(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) {
    android_jni_guard("nativeHandwritingUnload", (), || {
        ANDROID_HANDWRITING_RECOGNIZER.unload();
    });
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingRecognize(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    points_xy: JFloatArray<'_>,
    stroke_lengths: JIntArray<'_>,
    area_width: jfloat,
    area_height: jfloat,
    generation: jlong,
    max_candidates: jint,
    prefer_simplified: jboolean,
) -> jstring {
    let gen_u64 = generation.max(0) as u64;
    android_hw_jni_json(
        "nativeHandwritingRecognize",
        env,
        move || {
            serde_json::json!({
                "ok": false,
                "generation": gen_u64,
                "cancelled": false,
                "error": "手写识别异常",
                "candidates": [],
            })
            .to_string()
        },
        |env| {
            let pts = if points_xy.is_null() {
                Vec::new()
            } else {
                match env.get_array_length(&points_xy) {
                    Ok(n) if n > 0 => {
                        let mut buf = vec![0.0f32; n as usize];
                        if env.get_float_array_region(&points_xy, 0, &mut buf).is_err() {
                            return serde_json::json!({
                                "ok": false,
                                "generation": gen_u64,
                                "cancelled": false,
                                "error": "failed to read points_xy array",
                                "candidates": [],
                            })
                            .to_string();
                        }
                        buf
                    }
                    Ok(_) => Vec::new(),
                    Err(_) => {
                        return serde_json::json!({
                            "ok": false,
                            "generation": gen_u64,
                            "cancelled": false,
                            "error": "failed to read points_xy length",
                            "candidates": [],
                        })
                        .to_string();
                    }
                }
            };
            let lens: Vec<u32> = if stroke_lengths.is_null() {
                Vec::new()
            } else {
                match env.get_array_length(&stroke_lengths) {
                    Ok(n) if n > 0 => {
                        let mut buf = vec![0i32; n as usize];
                        if env.get_int_array_region(&stroke_lengths, 0, &mut buf).is_err() {
                            return serde_json::json!({
                                "ok": false,
                                "generation": gen_u64,
                                "cancelled": false,
                                "error": "failed to read stroke_lengths array",
                                "candidates": [],
                            })
                            .to_string();
                        }
                        buf.into_iter().map(|v| v.max(0) as u32).collect()
                    }
                    Ok(_) => Vec::new(),
                    Err(_) => {
                        return serde_json::json!({
                            "ok": false,
                            "generation": gen_u64,
                            "cancelled": false,
                            "error": "failed to read stroke_lengths length",
                            "candidates": [],
                        })
                        .to_string();
                    }
                }
            };
            let opts = keytao_handwriting::RecognizeOptions {
                area_width,
                area_height,
                max_candidates: max_candidates.max(0) as usize,
                prefer_simplified: prefer_simplified != JNI_FALSE,
                generation: Some(gen_u64),
            };
            let payload = match ANDROID_HANDWRITING_RECOGNIZER.recognize_flat(&pts, &lens, &opts) {
                Ok(keytao_handwriting::RecognizeOutcome::Candidates(candidates)) => {
                    serde_json::json!({
                        "ok": true,
                        "generation": gen_u64,
                        "cancelled": false,
                        "candidates": candidates,
                    })
                }
                Ok(keytao_handwriting::RecognizeOutcome::Cancelled) => serde_json::json!({
                    "ok": true,
                    "generation": gen_u64,
                    "cancelled": true,
                    "candidates": [],
                }),
                Err(err) => serde_json::json!({
                    "ok": false,
                    "generation": gen_u64,
                    "cancelled": false,
                    "error": err.to_string(),
                    "candidates": [],
                }),
            };
            payload.to_string()
        },
    )
}

#[cfg(target_os = "android")]
static ANDROID_HW_DOWNLOAD_RT: LazyLock<Option<tokio::runtime::Runtime>> = LazyLock::new(|| {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .enable_all()
        .thread_name("keytao-hw-dl")
        .build()
        .ok()
});

#[cfg(target_os = "android")]
fn android_hw_model_error_json(error: &str) -> String {
    let status = match crate::handwriting_model::current_platform_target() {
        Some(target) => crate::handwriting_model::HandwritingModelStatus::failed(&target, error),
        None => crate::handwriting_model::HandwritingModelStatus::unsupported(),
    };
    serde_json::to_string(&status).unwrap_or_else(|_| "{}".to_string())
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingModelStatus(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    data_dir: JString<'_>,
) -> jstring {
    android_hw_jni_json(
        "nativeHandwritingModelStatus",
        env,
        || android_hw_model_error_json("手写模型状态异常"),
        |env| {
            let Some(target) = crate::handwriting_model::current_platform_target() else {
                return serde_json::to_string(
                    &crate::handwriting_model::HandwritingModelStatus::unsupported(),
                )
                .unwrap_or_else(|_| "{}".to_string());
            };
            let Some(data_dir) = optional_jni_path(env, data_dir).filter(|p| p.is_absolute()) else {
                return serde_json::to_string(
                    &crate::handwriting_model::HandwritingModelStatus::failed(
                        &target,
                        "缺少数据目录",
                    ),
                )
                .unwrap_or_else(|_| "{}".to_string());
            };
            let dir = crate::handwriting_model::android_models_dir(&data_dir);
            let status = crate::handwriting_model::status_in_dir(&dir, &target);
            serde_json::to_string(&status).unwrap_or_else(|_| "{}".to_string())
        },
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingModelDownload(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    data_dir: JString<'_>,
) -> jstring {
    android_hw_jni_json(
        "nativeHandwritingModelDownload",
        env,
        || android_hw_model_error_json("手写模型下载异常"),
        |env| {
            let Some(target) = crate::handwriting_model::current_platform_target() else {
                return serde_json::to_string(
                    &crate::handwriting_model::HandwritingModelStatus::unsupported(),
                )
                .unwrap_or_else(|_| "{}".to_string());
            };
            let Some(data_dir) = optional_jni_path(env, data_dir).filter(|p| p.is_absolute()) else {
                return serde_json::to_string(
                    &crate::handwriting_model::HandwritingModelStatus::failed(
                        &target,
                        "缺少数据目录",
                    ),
                )
                .unwrap_or_else(|_| "{}".to_string());
            };
            let Some(rt) = ANDROID_HW_DOWNLOAD_RT.as_ref() else {
                return serde_json::to_string(
                    &crate::handwriting_model::HandwritingModelStatus::failed(
                        &target,
                        "无法启动下载线程",
                    ),
                )
                .unwrap_or_else(|_| "{}".to_string());
            };
            let dir = crate::handwriting_model::android_models_dir(&data_dir);
            let status = rt.block_on(crate::handwriting_model::download_in_dir(
                &dir, &target, None,
            ));
            serde_json::to_string(&status).unwrap_or_else(|_| "{}".to_string())
        },
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingModelCancel(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) {
    android_jni_guard("nativeHandwritingModelCancel", (), || {
        crate::handwriting_model::cancel_in_dir(None);
    });
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionCreate(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
) -> jlong {
    android_jni_guard("nativeHandwritingSessionCreate", 0, || {
        let id = ANDROID_HW_NEXT_SESSION_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        ANDROID_HW_SESSIONS
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(id, Arc::new(Mutex::new(keytao_handwriting::Session::new())));
        id
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionDestroy(
    _env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) {
    android_jni_guard("nativeHandwritingSessionDestroy", (), || {
        if session > 0 {
            ANDROID_HW_SESSIONS
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .remove(&session);
        }
    });
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionStrokeDown(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_hw_with_session(
        "nativeHandwritingSessionStrokeDown",
        env,
        session,
        |_, s| s.stroke_down(),
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionStrokeUp(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_hw_with_session("nativeHandwritingSessionStrokeUp", env, session, |_, s| {
        s.stroke_up()
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionStrokeCancel(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_hw_with_session(
        "nativeHandwritingSessionStrokeCancel",
        env,
        session,
        |_, s| s.stroke_cancel(),
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionRecognitionResult(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    generation: jlong,
    candidates_json: JString<'_>,
    elapsed_ms: jint,
) -> jstring {
    let gen_u64 = generation.max(0) as u64;
    let elapsed = elapsed_ms.max(0) as u32;
    android_hw_with_session(
        "nativeHandwritingSessionRecognitionResult",
        env,
        session,
        move |env, s| {
            let raw = optional_jni_raw_text(env, candidates_json).unwrap_or_default();
            if keytao_handwriting::session::is_cancelled_recognition_json(&raw) {
                let mut resp = s.state_response();
                resp.stale = true;
                return resp;
            }
            let candidates = keytao_handwriting::parse_candidates_json(&raw).unwrap_or_default();
            s.recognition_result(gen_u64, candidates, elapsed)
        },
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionTimerFired(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    generation: jlong,
) -> jstring {
    let gen_u64 = generation.max(0) as u64;
    android_hw_with_session(
        "nativeHandwritingSessionTimerFired",
        env,
        session,
        move |_, s| s.timer_fired(gen_u64),
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionSelectCandidate(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
    index: jint,
) -> jstring {
    let idx = if index < 0 { usize::MAX } else { index as usize };
    android_hw_with_session(
        "nativeHandwritingSessionSelectCandidate",
        env,
        session,
        move |_, s| s.select_candidate(idx),
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionBackspace(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_hw_with_session(
        "nativeHandwritingSessionBackspace",
        env,
        session,
        |_, s| s.backspace(),
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionBeforeKeyCommit(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_hw_with_session(
        "nativeHandwritingSessionBeforeKeyCommit",
        env,
        session,
        |_, s| s.before_key_commit(),
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionInvalidateReplace(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_hw_with_session(
        "nativeHandwritingSessionInvalidateReplace",
        env,
        session,
        |_, s| s.invalidate_replace(),
    )
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionReset(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_hw_with_session("nativeHandwritingSessionReset", env, session, |_, s| {
        s.reset()
    })
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_ink_rea_keytao_1app_KeytaoNativeBridge_nativeHandwritingSessionState(
    env: JNIEnv<'_>,
    _receiver: JObject<'_>,
    session: jlong,
) -> jstring {
    android_hw_with_session("nativeHandwritingSessionState", env, session, |_, s| {
        s.state_response()
    })
}
