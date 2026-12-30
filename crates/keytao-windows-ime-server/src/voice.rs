//! Server-side voice dictation ownership, session binding, ack delivery, and
//! silent-client watchdog.
//!
//! Lives behind its own mutex so `VoiceToggle` / `VoiceCancel` / `VoicePoll`
//! never wait on the engine runtime mutex or deployment lock.

use std::{
    collections::VecDeque,
    path::{Path, PathBuf},
    sync::Arc,
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

use keytao_core::ai_shortcuts::{AiShortcutPlatform, VoiceEngine, read_voice_engine_for_platform};
use keytao_ime_ipc::{EngineError, Response, VoicePhase, VoiceView};
use keytao_voice::{Dictation, HelperSpec, Phase};
use parking_lot::{Condvar, Mutex};

pub(crate) const VOICE_HELPER_EXE: &str = "keytao-voice.exe";
pub(crate) const SILENT_CLIENT_TIMEOUT: Duration = Duration::from_secs(3);
/// Windows `SECURITY_MANDATORY_MEDIUM_RID` (`S-1-16-8192`).
pub(crate) const SECURITY_MANDATORY_MEDIUM_RID: u32 = 0x2000;
const WATCHDOG_MAX_SLEEP: Duration = Duration::from_millis(500);
const MAX_PENDING_FINISHED: usize = 8;

#[cfg(test)]
type ModelResolver = Arc<dyn Fn() -> Option<PathBuf> + Send + Sync>;
type SelectedModelResolver =
    Arc<dyn Fn() -> (Option<VoiceEngine>, Option<PathBuf>) + Send + Sync>;

pub(crate) fn resolve_selected_model_in(
    models_root: &Path,
    control_root: &Path,
) -> (VoiceEngine, Option<PathBuf>) {
    let engine = read_voice_engine_for_platform(control_root, AiShortcutPlatform::Windows);
    let model = keytao_core::speech_models::read_selected(
        models_root,
        control_root,
        AiShortcutPlatform::Windows,
    )
    .map(|model| model.model_path);
    (engine, model)
}

pub(crate) fn missing_model_text(engine: VoiceEngine) -> &'static str {
    match engine {
        VoiceEngine::TinyAsr => "还没有 TinyASR 模型",
        VoiceEngine::SenseVoice | VoiceEngine::System => "还没有 SenseVoice 模型",
    }
}

/// Resolve the helper binary adjacent to the server executable.
pub(crate) fn helper_path_beside(server_exe: &Path) -> Option<PathBuf> {
    if !server_exe.is_absolute() {
        return None;
    }
    Some(server_exe.parent()?.join(VOICE_HELPER_EXE))
}

/// True when the helper path is absolute and points to a regular file.
pub(crate) fn helper_available(path: Option<&Path>) -> bool {
    path.is_some_and(|path| {
        path.is_absolute()
            && std::fs::symlink_metadata(path).is_ok_and(|meta| meta.is_file())
    })
}

/// Decide once per pipe connection whether voice is enabled.
///
/// Fails closed when the pipe client's token could not be read (`None`), when
/// the caller runs in an AppContainer (`Some(true)`), when the client's token
/// integrity level is below Medium or unreadable (`None` or `< 0x2000`), or
/// when the voice helper binary is absent (including Windows 7 installs).
pub(crate) fn voice_allowed_for_connection(
    token_is_appcontainer: Option<bool>,
    integrity_level: Option<u32>,
    helper_exists: bool,
) -> bool {
    matches!(token_is_appcontainer, Some(false))
        && integrity_level.is_some_and(|level| level >= SECURITY_MANDATORY_MEDIUM_RID)
        && helper_exists
}

/// Strip voice capability and trigger flags from any `ImeState` response sent
/// to a connection that is not allowed to use voice.
pub(crate) fn strip_voice_from_response(response: &mut Response) {
    match response {
        Response::Key(Some(result)) => {
            result.state.voice_shortcut = None;
            result.state.voice_toggle = false;
        }
        Response::State(Some(state)) | Response::English(Ok(state)) => {
            state.voice_shortcut = None;
            state.voice_toggle = false;
        }
        _ => {}
    }
}

fn map_phase(phase: Phase) -> VoicePhase {
    match phase {
        Phase::Hidden => VoicePhase::Hidden,
        // Alpha.4 DLLs stay loaded in running programs after an update and map
        // unknown VoicePhase values to Hidden; reuse Converting with empty text
        // on the wire so both old and new DLLs show the loader immediately.
        Phase::Starting | Phase::Converting => VoicePhase::Converting,
        Phase::Listening => VoicePhase::Listening,
        Phase::NoPermission => VoicePhase::NoPermission,
        Phase::NoMicrophone => VoicePhase::NoMicrophone,
        Phase::NoModel => VoicePhase::NoModel,
        Phase::Failed => VoicePhase::Failed,
    }
}

struct VoiceInner {
    dictation: Option<Dictation>,
    helper_spec: Option<HelperSpec>,
    owner: Option<u64>,
    last_activity: Option<Instant>,
    pending_finished: VecDeque<(u64, String)>,
    last_finished_id: u64,
    selected_engine: Option<VoiceEngine>,
    watchdog_running: bool,
    shutting_down: bool,
    silent_timeout: Duration,
    model_resolver: SelectedModelResolver,
}

impl VoiceInner {
    fn needs_watchdog(&self) -> bool {
        if self.owner.is_none() {
            return false;
        }
        !self.pending_finished.is_empty()
            || self.dictation.as_ref().is_some_and(Dictation::is_active)
    }

    fn cancel_locked(&mut self) {
        if let Some(dictation) = self.dictation.as_mut() {
            dictation.cancel();
        }
        self.owner = None;
        self.last_activity = None;
        self.pending_finished.clear();
    }

    fn drain_completed_texts_locked(&mut self) {
        if self.owner.is_none() {
            return;
        }
        let Some(dictation) = self.dictation.as_mut() else {
            return;
        };
        let current_dictation = dictation.view().dictation;
        while let Some(text) = dictation.take_text() {
            if text.is_empty() {
                continue;
            }
            let id = if current_dictation > self.last_finished_id {
                current_dictation
            } else {
                self.last_finished_id.saturating_add(1).max(1)
            };
            self.last_finished_id = id;
            if self.pending_finished.len() < MAX_PENDING_FINISHED {
                self.pending_finished.push_back((id, text));
            }
        }
    }

    fn snapshot_for_owner(&mut self, session_id: u64, ack: u64) -> VoiceView {
        if self.owner != Some(session_id) {
            return VoiceView::default();
        }
        if ack != 0
            && self
                .pending_finished
                .front()
                .is_some_and(|(id, _)| *id == ack)
        {
            self.pending_finished.pop_front();
        }
        self.drain_completed_texts_locked();
        let Some(dictation) = self.dictation.as_mut() else {
            return VoiceView::default();
        };
        let view = dictation.view();
        let dictation_active = dictation.is_active();
        if !dictation_active && self.pending_finished.is_empty() {
            self.owner = None;
            self.last_activity = None;
            return VoiceView::default();
        }
        let (finished_id, finished) = match self.pending_finished.front() {
            Some((fin_id, fin_text)) => (Some(*fin_id), Some(fin_text.clone())),
            None => (None, None),
        };
        let text = if view.phase == Phase::NoModel && view.text.is_empty() {
            self.selected_engine
                .map(missing_model_text)
                .unwrap_or_default()
                .to_owned()
        } else {
            view.text
        };
        VoiceView {
            epoch: view.epoch,
            dictation: if dictation_active { view.dictation } else { 0 },
            phase: map_phase(view.phase),
            text,
            level: view.level,
            finished_id,
            finished,
        }
    }
}

pub(crate) struct VoiceManager {
    inner: Mutex<VoiceInner>,
    condvar: Condvar,
    watchdog_handle: Mutex<Option<JoinHandle<()>>>,
}

impl VoiceManager {
    #[allow(dead_code)]
    pub(crate) fn new_for_server() -> Arc<Self> {
        let helper_path = std::env::current_exe()
            .ok()
            .and_then(|exe| exe.canonicalize().ok().or(Some(exe)))
            .and_then(|exe| helper_path_beside(&exe));
        let spec = helper_path.map(|program| HelperSpec {
            program,
            args: Vec::new(),
            mic: true,
        });
        Self::with_selected_config(
            spec,
            SILENT_CLIENT_TIMEOUT,
            Arc::new(|| {
                let Some(control_root) = keytao_core::default_user_data_dir() else {
                    return (
                        Some(VoiceEngine::default_for_platform(
                            AiShortcutPlatform::Windows,
                        )),
                        None,
                    );
                };
                let Some(models_root) = keytao_core::speech_models::default_models_dir() else {
                    let engine = read_voice_engine_for_platform(
                        &control_root,
                        AiShortcutPlatform::Windows,
                    );
                    return (Some(engine), None);
                };
                let (engine, model) = resolve_selected_model_in(&models_root, &control_root);
                (Some(engine), model)
            }),
        )
    }

    #[cfg(test)]
    pub(crate) fn with_config(
        helper_spec: Option<HelperSpec>,
        silent_timeout: Duration,
        model_resolver: ModelResolver,
    ) -> Arc<Self> {
        Self::with_selected_config(
            helper_spec,
            silent_timeout,
            Arc::new(move || (None, model_resolver())),
        )
    }

    pub(crate) fn with_selected_config(
        helper_spec: Option<HelperSpec>,
        silent_timeout: Duration,
        model_resolver: SelectedModelResolver,
    ) -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(VoiceInner {
                dictation: None,
                helper_spec,
                owner: None,
                last_activity: None,
                pending_finished: VecDeque::new(),
                last_finished_id: 0,
                selected_engine: None,
                watchdog_running: false,
                shutting_down: false,
                silent_timeout,
                model_resolver,
            }),
            condvar: Condvar::new(),
            watchdog_handle: Mutex::new(None),
        })
    }

    pub(crate) fn helper_exists(&self) -> bool {
        let inner = self.inner.lock();
        helper_available(inner.helper_spec.as_ref().map(|spec| spec.program.as_path()))
    }

    pub(crate) fn toggle(self: &Arc<Self>, session_id: u64) -> Response {
        let (helper_spec, model_resolver) = {
            let inner = self.inner.lock();
            if inner.shutting_down {
                keytao_core::rt_log!(
                    keytao_core::runtime_log::Level::Info,
                    "input",
                    "voice_start_refused",
                    reason = "unsupported"
                );
                return Response::Err(EngineError::Unsupported);
            }
            (
                inner.helper_spec.clone(),
                Arc::clone(&inner.model_resolver),
            )
        };
        let Some(spec) = helper_spec.filter(|spec| helper_available(Some(spec.program.as_path())))
        else {
            keytao_core::rt_log!(
                keytao_core::runtime_log::Level::Info,
                "input",
                "voice_start_refused",
                reason = "helper_missing"
            );
            return Response::Err(EngineError::Unsupported);
        };
        let (selected_engine, model) = model_resolver();

        let (view, start_watchdog) = {
            let mut inner = self.inner.lock();
            if inner.shutting_down {
                return Response::Err(EngineError::Unsupported);
            }
            if inner.owner.is_some_and(|owner| owner != session_id) {
                if let Some(dictation) = inner.dictation.as_mut() {
                    dictation.cancel();
                }
                inner.pending_finished.clear();
            } else if inner.owner == Some(session_id) {
                // Amendment 1 rule 6: text that is finished but not fetched yet
                // survives a new shortcut from the same session so the client
                // writes it first.
                inner.drain_completed_texts_locked();
            }
            inner.owner = Some(session_id);
            inner.last_activity = Some(Instant::now());
            inner.selected_engine = selected_engine;
            inner
                .dictation
                .get_or_insert_with(|| Dictation::new(spec))
                .toggle(model.as_deref());
            let view = inner.snapshot_for_owner(session_id, 0);
            keytao_core::rt_log!(
                keytao_core::runtime_log::Level::Info,
                "input",
                "voice_toggle",
                phase = match view.phase {
                    VoicePhase::Hidden => "Hidden",
                    VoicePhase::Listening => "Listening",
                    VoicePhase::Converting => "Converting",
                    VoicePhase::NoPermission => "NoPermission",
                    VoicePhase::NoMicrophone => "NoMicrophone",
                    VoicePhase::NoModel => "NoModel",
                    VoicePhase::Failed => "Failed",
                },
                has_model = model.is_some(),
            );
            let needs = inner.needs_watchdog();
            let start = needs && !inner.watchdog_running;
            if start {
                inner.watchdog_running = true;
            }
            self.condvar.notify_all();
            (view, start)
        };

        if start_watchdog {
            self.spawn_watchdog();
        }
        Response::Voice(view)
    }

    pub(crate) fn cancel(&self, session_id: u64) -> Response {
        let mut inner = self.inner.lock();
        if inner.owner == Some(session_id) {
            inner.cancel_locked();
            self.condvar.notify_all();
        }
        Response::Voice(VoiceView::default())
    }

    pub(crate) fn poll(&self, session_id: u64, ack: u64) -> Response {
        let mut inner = self.inner.lock();
        if inner.owner != Some(session_id) {
            return Response::Voice(VoiceView::default());
        }
        inner.last_activity = Some(Instant::now());
        let view = inner.snapshot_for_owner(session_id, ack);
        if !inner.needs_watchdog() {
            inner.owner = None;
            inner.last_activity = None;
        }
        self.condvar.notify_all();
        Response::Voice(view)
    }

    pub(crate) fn on_session_closed(&self, session_id: u64) {
        let mut inner = self.inner.lock();
        if inner.owner == Some(session_id) {
            inner.cancel_locked();
            self.condvar.notify_all();
        }
    }

    #[allow(dead_code)]
    pub(crate) fn shutdown(&self) {
        {
            let mut inner = self.inner.lock();
            inner.shutting_down = true;
            inner.cancel_locked();
            inner.dictation = None;
            self.condvar.notify_all();
        }
        if let Some(handle) = self.watchdog_handle.lock().take() {
            let _ = handle.join();
        }
    }

    #[cfg(test)]
    pub(crate) fn watchdog_is_running(&self) -> bool {
        self.inner.lock().watchdog_running
    }

    #[cfg(test)]
    pub(crate) fn has_dictation(&self) -> bool {
        self.inner.lock().dictation.is_some()
    }

    #[cfg(test)]
    pub(crate) fn owner(&self) -> Option<u64> {
        self.inner.lock().owner
    }

    fn spawn_watchdog(self: &Arc<Self>) {
        let previous = self.watchdog_handle.lock().take();
        if let Some(handle) = previous {
            let _ = handle.join();
        }
        let manager = Arc::clone(self);
        match thread::Builder::new()
            .name("ime-voice-watchdog".into())
            .spawn(move || watchdog_loop(manager))
        {
            Ok(handle) => {
                *self.watchdog_handle.lock() = Some(handle);
            }
            Err(_) => {
                let mut inner = self.inner.lock();
                inner.watchdog_running = false;
            }
        }
    }
}

impl Drop for VoiceManager {
    fn drop(&mut self) {
        {
            let mut inner = self.inner.lock();
            inner.shutting_down = true;
            inner.cancel_locked();
            inner.dictation = None;
            self.condvar.notify_all();
        }
        if let Some(handle) = self.watchdog_handle.lock().take() {
            let _ = handle.join();
        }
    }
}

fn watchdog_loop(manager: Arc<VoiceManager>) {
    let mut inner = manager.inner.lock();
    loop {
        if inner.shutting_down {
            inner.watchdog_running = false;
            return;
        }
        inner.drain_completed_texts_locked();
        if !inner.needs_watchdog() {
            inner.owner = None;
            inner.last_activity = None;
            inner.watchdog_running = false;
            return;
        }
        let now = Instant::now();
        let deadline = inner
            .last_activity
            .map(|last| last + inner.silent_timeout)
            .unwrap_or(now);
        if now >= deadline {
            inner.cancel_locked();
            inner.watchdog_running = false;
            return;
        }
        let wait = deadline
            .saturating_duration_since(now)
            .min(WATCHDOG_MAX_SLEEP);
        manager.condvar.wait_for(&mut inner, wait);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use keytao_core::ai_shortcuts::{AiShortcutPlatform, AiShortcuts};
    use keytao_core::{ImeState, KeyProcessResult};
    use std::fs;
    #[cfg(unix)]
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[cfg(unix)]
    fn write_fake_helper(dir: &Path, name: &str, python_body: &str) -> PathBuf {
        use std::os::unix::fs::PermissionsExt;
        let path = dir.join(name);
        let header = r#"#!/usr/bin/env python3
import json, struct, sys, time

def read_frame():
    hdr = sys.stdin.buffer.read(5)
    if not hdr or len(hdr) < 5:
        return None
    t = hdr[0]
    ln = struct.unpack('<I', hdr[1:5])[0]
    body = sys.stdin.buffer.read(ln)
    if len(body) < ln:
        return None
    return (t, json.loads(body.decode('utf-8')) if t != 2 else body)

def write_frame(t, obj):
    data = json.dumps(obj).encode('utf-8')
    sys.stdout.buffer.write(bytes([t]) + struct.pack('<I', len(data)) + data)
    sys.stdout.buffer.flush()
"#;
        let script = format!("{header}\n{python_body}\n");
        fs::write(&path, script).unwrap();
        let mut perms = fs::metadata(&path).unwrap().permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&path, perms).unwrap();
        path
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "keytao-win-server-voice-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn wait_for(timeout: Duration, mut pred: impl FnMut() -> bool) -> bool {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if pred() {
                return true;
            }
            thread::sleep(Duration::from_millis(10));
        }
        pred()
    }

    #[test]
    fn voice_allowed_requires_non_appcontainer_medium_integrity_token_and_existing_helper() {
        const UNTRUSTED_RID: u32 = 0x0000;
        const LOW_RID: u32 = 0x1000;
        const MEDIUM_RID: u32 = SECURITY_MANDATORY_MEDIUM_RID;
        const MEDIUM_PLUS_RID: u32 = 0x2100;
        const HIGH_RID: u32 = 0x3000;

        assert!(voice_allowed_for_connection(Some(false), Some(MEDIUM_RID), true));
        assert!(voice_allowed_for_connection(Some(false), Some(MEDIUM_PLUS_RID), true));
        assert!(voice_allowed_for_connection(Some(false), Some(HIGH_RID), true));

        // Low integrity, below Medium, and unreadable integrity are treated as AppContainer.
        assert!(!voice_allowed_for_connection(Some(false), Some(UNTRUSTED_RID), true));
        assert!(!voice_allowed_for_connection(Some(false), Some(LOW_RID), true));
        assert!(!voice_allowed_for_connection(Some(false), Some(MEDIUM_RID - 1), true));
        assert!(!voice_allowed_for_connection(Some(false), None, true));

        // AppContainer, unreadable AppContainer flag, or missing helper are rejected.
        assert!(!voice_allowed_for_connection(Some(true), Some(MEDIUM_RID), true));
        assert!(!voice_allowed_for_connection(None, Some(MEDIUM_RID), true));
        assert!(!voice_allowed_for_connection(Some(false), Some(MEDIUM_RID), false));
        assert!(!voice_allowed_for_connection(Some(true), Some(HIGH_RID), false));
        assert!(!voice_allowed_for_connection(None, None, false));
    }

    #[test]
    fn strip_voice_removes_shortcut_and_toggle_from_every_state_response() {
        let (_, shortcut) = AiShortcuts::for_platform(AiShortcutPlatform::Windows)
            .voice
            .resolve_voice(AiShortcutPlatform::Windows)
            .expect("default voice shortcut");
        let state_with_voice = || ImeState {
            voice_shortcut: Some(shortcut),
            voice_toggle: true,
            ..ImeState::empty()
        };

        let mut key_resp = Response::Key(Some(KeyProcessResult {
            state: state_with_voice(),
            accepted: true,
        }));
        strip_voice_from_response(&mut key_resp);
        if let Response::Key(Some(res)) = key_resp {
            assert_eq!(res.state.voice_shortcut, None);
            assert!(!res.state.voice_toggle);
        } else {
            panic!("expected key response");
        }

        let mut state_resp = Response::State(Some(state_with_voice()));
        strip_voice_from_response(&mut state_resp);
        if let Response::State(Some(st)) = state_resp {
            assert_eq!(st.voice_shortcut, None);
            assert!(!st.voice_toggle);
        } else {
            panic!("expected state response");
        }

        let mut eng_resp = Response::English(Ok(state_with_voice()));
        strip_voice_from_response(&mut eng_resp);
        if let Response::English(Ok(st)) = eng_resp {
            assert_eq!(st.voice_shortcut, None);
            assert!(!st.voice_toggle);
        } else {
            panic!("expected english response");
        }
    }

    #[test]
    fn missing_helper_returns_unsupported_and_never_starts_dictation() {
        let dir = temp_dir("missing-helper");
        let missing = dir.join(VOICE_HELPER_EXE);
        let mgr = VoiceManager::with_config(
            Some(HelperSpec {
                program: missing,
                args: vec![],
                mic: true,
            }),
            SILENT_CLIENT_TIMEOUT,
            Arc::new(|| Some(PathBuf::from("/tmp/fake.gguf"))),
        );
        assert!(!mgr.helper_exists());
        assert!(matches!(
            mgr.toggle(1),
            Response::Err(EngineError::Unsupported)
        ));
        assert!(!mgr.has_dictation());
        assert!(!mgr.watchdog_is_running());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn no_model_returns_no_model_and_clears_when_cancelled() {
        let dir = temp_dir("no-model");
        let fake = dir.join(VOICE_HELPER_EXE);
        fs::write(&fake, b"stub").unwrap();
        let mgr = VoiceManager::with_config(
            Some(HelperSpec {
                program: fake,
                args: vec![],
                mic: true,
            }),
            Duration::from_secs(3),
            Arc::new(|| None),
        );
        assert!(mgr.helper_exists());
        let Response::Voice(view) = mgr.toggle(10) else {
            panic!("expected Voice response");
        };
        assert_eq!(view.phase, VoicePhase::NoModel);
        assert_eq!(mgr.owner(), Some(10));
        // Other session sees Hidden, never NoModel.
        let Response::Voice(other) = mgr.poll(20, 0) else {
            panic!("expected Voice response");
        };
        assert_eq!(other.phase, VoicePhase::Hidden);
        // Other session cannot cancel owner's bar.
        let _ = mgr.cancel(20);
        let Response::Voice(still_owner) = mgr.poll(10, 0) else {
            panic!("expected Voice response");
        };
        assert_eq!(still_owner.phase, VoicePhase::NoModel);
        // Owner cancels -> watchdog stops and owner clears.
        let _ = mgr.cancel(10);
        assert!(wait_for(Duration::from_secs(1), || !mgr.watchdog_is_running()));
        assert_eq!(mgr.owner(), None);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn start_text_finish_delivers_finished_until_acked_and_hides_from_other_sessions() {
        let dir = temp_dir("roundtrip");
        let fake = write_fake_helper(
            &dir,
            "fake-helper.py",
            r#"
while True:
    frame = read_frame()
    if frame is None:
        break
    t, payload = frame
    if t == 1:  # start
        did = payload['id']
        write_frame(0x11, {'id': did})  # ready
        write_frame(0x12, {'id': did, 'fixed': '你好', 'open': '世界', 'level': 0.6, 'heard': True})
    elif t == 3:  # finish
        did = payload['id']
        write_frame(0x13, {'id': did, 'text': '你好世界'})  # converting
        write_frame(0x14, {'id': did, 'text': '你好世界'})  # done
    elif t == 4:  # cancel
        pass
"#,
        );
        let model = dir.join("model.gguf");
        fs::write(&model, b"m").unwrap();
        let mgr = VoiceManager::with_config(
            Some(HelperSpec {
                program: fake,
                args: vec![],
                mic: true,
            }),
            Duration::from_secs(3),
            Arc::new(move || Some(model.clone())),
        );
        assert!(!mgr.has_dictation());
        assert!(!mgr.watchdog_is_running());

        // Session 1 starts dictation.
        let Response::Voice(start_view) = mgr.toggle(1) else {
            panic!("expected Voice response");
        };
        assert_ne!(start_view.dictation, 0);
        let did = start_view.dictation;

        // Wait until Listening with text.
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(
                mgr.poll(1, 0),
                Response::Voice(v) if v.phase == VoicePhase::Listening && v.text == "你好世界"
            )
        }));

        // Session 2 never sees session 1's listening view.
        let Response::Voice(s2) = mgr.poll(2, 0) else {
            panic!("expected Voice response");
        };
        assert_eq!(s2, VoiceView::default());

        // Session 1 toggles again to finish.
        let _ = mgr.toggle(1);

        // Finished text arrives with its own finished_id (dictation is idle = 0).
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(
                mgr.poll(1, 0),
                Response::Voice(v) if v.dictation == 0 && v.finished_id == Some(did) && v.finished.as_deref() == Some("你好世界")
            )
        }));

        // Lost answer: polling again with ack=0 or wrong ack still returns finished text!
        for wrong_ack in [0, did + 99] {
            let Response::Voice(retry) = mgr.poll(1, wrong_ack) else {
                panic!("expected Voice response");
            };
            assert_eq!(retry.dictation, 0);
            assert_eq!(retry.finished_id, Some(did));
            assert_eq!(retry.finished.as_deref(), Some("你好世界"));
        }

        // Session 2 NEVER sees finished text either.
        let Response::Voice(s2_fin) = mgr.poll(2, 0) else {
            panic!("expected Voice response");
        };
        assert_eq!(s2_fin.finished, None);
        assert_eq!(s2_fin.phase, VoicePhase::Hidden);

        // Ack with exact dictation id clears finished text and shuts down watchdog.
        let Response::Voice(acked) = mgr.poll(1, did) else {
            panic!("expected Voice response");
        };
        assert_eq!(acked.finished, None);
        assert_eq!(acked.phase, VoicePhase::Hidden);
        assert_eq!(acked.dictation, 0);
        assert!(wait_for(Duration::from_secs(1), || !mgr.watchdog_is_running()));
        assert_eq!(mgr.owner(), None);

        mgr.shutdown();
        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn another_session_toggle_cancels_first_and_starts_for_new_owner() {
        let dir = temp_dir("takeover");
        let log_path = dir.join("events.log");
        let log_str = log_path.to_string_lossy().replace('\\', "\\\\");
        let fake = write_fake_helper(
            &dir,
            "fake-helper.py",
            &format!(
                r#"
log = open(r'{log_str}', 'a', buffering=1)
while True:
    frame = read_frame()
    if frame is None:
        break
    t, payload = frame
    if t == 1:
        did = payload['id']
        log.write(f'start:{{did}}\n')
        write_frame(0x11, {{'id': did}})
    elif t == 4:
        log.write(f'cancel:{{payload["id"]}}\n')
"#
            ),
        );
        let model = dir.join("model.gguf");
        fs::write(&model, b"m").unwrap();
        let mgr = VoiceManager::with_config(
            Some(HelperSpec {
                program: fake,
                args: vec![],
                mic: true,
            }),
            Duration::from_secs(3),
            Arc::new(move || Some(model.clone())),
        );

        let Response::Voice(v1) = mgr.toggle(1) else {
            panic!("expected Voice response");
        };
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(mgr.poll(1, 0), Response::Voice(v) if v.phase == VoicePhase::Listening)
        }));

        // Session 2 toggles -> cancels session 1 and becomes owner with new dictation id.
        let Response::Voice(v2) = mgr.toggle(2) else {
            panic!("expected Voice response");
        };
        assert!(v2.dictation > v1.dictation);
        assert_eq!(mgr.owner(), Some(2));
        // Session 1 now sees Hidden.
        assert_eq!(
            match mgr.poll(1, 0) {
                Response::Voice(v) => v,
                _ => panic!("expected Voice"),
            },
            VoiceView::default()
        );
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(mgr.poll(2, 0), Response::Voice(v) if v.phase == VoicePhase::Listening)
        }));
        let events = fs::read_to_string(&log_path).unwrap_or_default();
        assert!(events.contains(&format!("cancel:{}", v1.dictation)), "{events}");
        assert!(events.contains(&format!("start:{}", v2.dictation)), "{events}");

        mgr.shutdown();
        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn silent_client_watchdog_cancels_when_nobody_asks_and_exits_afterwards() {
        let dir = temp_dir("silent-watchdog");
        let log_path = dir.join("events.log");
        let log_str = log_path.to_string_lossy().replace('\\', "\\\\");
        let fake = write_fake_helper(
            &dir,
            "fake-helper.py",
            &format!(
                r#"
log = open(r'{log_str}', 'a', buffering=1)
while True:
    frame = read_frame()
    if frame is None:
        break
    t, payload = frame
    if t == 1:
        did = payload['id']
        log.write(f'start:{{did}}\n')
        write_frame(0x11, {{'id': did}})
    elif t == 4:
        log.write(f'cancel:{{payload["id"]}}\n')
"#
            ),
        );
        let model = dir.join("model.gguf");
        fs::write(&model, b"m").unwrap();
        let mgr = VoiceManager::with_config(
            Some(HelperSpec {
                program: fake,
                args: vec![],
                mic: true,
            }),
            Duration::from_millis(250),
            Arc::new(move || Some(model.clone())),
        );

        let Response::Voice(v1) = mgr.toggle(1) else {
            panic!("expected Voice response");
        };
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(mgr.poll(1, 0), Response::Voice(v) if v.phase == VoicePhase::Listening)
        }));
        assert!(mgr.watchdog_is_running());

        // Now STOP polling completely! Watchdog must cancel dictation and exit.
        assert!(wait_for(Duration::from_secs(2), || {
            !mgr.watchdog_is_running() && mgr.owner().is_none()
        }));
        assert!(wait_for(Duration::from_secs(1), || {
            fs::read_to_string(&log_path)
                .unwrap_or_default()
                .contains(&format!("cancel:{}", v1.dictation))
        }));

        mgr.shutdown();
        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn session_closed_cancels_immediately_and_exits_watchdog() {
        let dir = temp_dir("session-closed");
        let log_path = dir.join("events.log");
        let log_str = log_path.to_string_lossy().replace('\\', "\\\\");
        let fake = write_fake_helper(
            &dir,
            "fake-helper.py",
            &format!(
                r#"
log = open(r'{log_str}', 'a', buffering=1)
while True:
    frame = read_frame()
    if frame is None:
        break
    t, payload = frame
    if t == 1:
        did = payload['id']
        write_frame(0x11, {{'id': did}})
    elif t == 4:
        log.write(f'cancel:{{payload["id"]}}\n')
"#
            ),
        );
        let model = dir.join("model.gguf");
        fs::write(&model, b"m").unwrap();
        let mgr = VoiceManager::with_config(
            Some(HelperSpec {
                program: fake,
                args: vec![],
                mic: true,
            }),
            Duration::from_secs(30),
            Arc::new(move || Some(model.clone())),
        );

        let Response::Voice(v1) = mgr.toggle(7) else {
            panic!("expected Voice response");
        };
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(mgr.poll(7, 0), Response::Voice(v) if v.phase == VoicePhase::Listening)
        }));

        // Unrelated session closing does nothing.
        mgr.on_session_closed(8);
        assert_eq!(mgr.owner(), Some(7));

        // Owner closing cancels immediately.
        mgr.on_session_closed(7);
        assert_eq!(mgr.owner(), None);
        assert!(wait_for(Duration::from_secs(1), || !mgr.watchdog_is_running()));
        assert!(wait_for(Duration::from_secs(1), || {
            fs::read_to_string(&log_path)
                .unwrap_or_default()
                .contains(&format!("cancel:{}", v1.dictation))
        }));

        mgr.shutdown();
        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn helper_crash_and_nonsense_yield_failed_phase() {
        for (tag, body) in [
            (
                "crash",
                "frame = read_frame()\nsys.exit(1)\n",
            ),
            (
                "nonsense",
                "frame = read_frame()\nsys.stdout.buffer.write(b'\\xff\\xff\\xff\\xff\\xffgarbage')\nsys.stdout.buffer.flush()\ntime.sleep(0.2)\n",
            ),
        ] {
            let dir = temp_dir(tag);
            let fake = write_fake_helper(&dir, "bad-helper.py", body);
            let model = dir.join("model.gguf");
            fs::write(&model, b"m").unwrap();
            let calls = Arc::new(AtomicUsize::new(0));
            let calls_clone = Arc::clone(&calls);
            let mgr = VoiceManager::with_config(
                Some(HelperSpec {
                    program: fake,
                    args: vec![],
                    mic: true,
                }),
                Duration::from_secs(3),
                Arc::new(move || {
                    calls_clone.fetch_add(1, Ordering::SeqCst);
                    Some(model.clone())
                }),
            );
            let _ = mgr.toggle(1);
            assert!(
                wait_for(Duration::from_secs(3), || {
                    matches!(mgr.poll(1, 0), Response::Voice(v) if v.phase == VoicePhase::Failed)
                }),
                "case {tag} should transition to Failed"
            );
            assert_eq!(calls.load(Ordering::SeqCst), 1);
            mgr.shutdown();
            fs::remove_dir_all(&dir).unwrap();
        }
    }

    #[cfg(unix)]
    #[test]
    fn unfinished_text_survives_new_toggle_from_same_session() {
        let dir = temp_dir("rule6-survives-toggle");
        let fake = write_fake_helper(
            &dir,
            "fake-helper.py",
            r#"
while True:
    frame = read_frame()
    if frame is None:
        break
    t, payload = frame
    if t == 1:
        did = payload['id']
        write_frame(0x11, {'id': did})
        if did == 1:
            write_frame(0x14, {'id': did, 'text': '未取走的文本'})
"#,
        );
        let model = dir.join("model.gguf");
        fs::write(&model, b"m").unwrap();
        let mgr = VoiceManager::with_config(
            Some(HelperSpec {
                program: fake,
                args: vec![],
                mic: true,
            }),
            Duration::from_secs(30),
            Arc::new(move || Some(model.clone())),
        );

        let _ = mgr.toggle(1);
        // Wait deterministically for dictation 1 to finish on the helper
        // WITHOUT calling `poll` or `take_text`.
        assert!(wait_for(Duration::from_secs(5), || {
            let mut inner = mgr.inner.lock();
            inner
                .dictation
                .as_mut()
                .is_some_and(|d| !d.is_active() && d.view().dictation == 1)
        }));

        // Same session presses the shortcut again before fetching dictation 1's text.
        // `dictation` stays the present one (2) while `finished_id` carries 1.
        let Response::Voice(v2) = mgr.toggle(1) else {
            panic!("expected Voice response");
        };
        assert_eq!(v2.dictation, 2);
        assert_eq!(v2.finished_id, Some(1));
        assert_eq!(v2.finished.as_deref(), Some("未取走的文本"));

        // Polling until dictation 2 is listening still carries dictation 1's unacked text.
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(
                mgr.poll(1, 0),
                Response::Voice(v)
                    if v.phase == VoicePhase::Listening
                        && v.dictation == 2
                        && v.finished_id == Some(1)
                        && v.finished.as_deref() == Some("未取走的文本")
            )
        }));

        // Acking dictation 1 clears its finished text while dictation 2 continues listening.
        let Response::Voice(v3) = mgr.poll(1, 1) else {
            panic!("expected Voice response");
        };
        assert_eq!(v3.finished, None);
        assert_eq!(v3.finished_id, None);
        assert_eq!(v3.dictation, 2);
        assert_eq!(v3.phase, VoicePhase::Listening);

        mgr.shutdown();
        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn finished_texts_queue_in_order_without_overwriting_and_cap_at_8() {
        let dir = temp_dir("fifo-queue");
        let fake = write_fake_helper(
            &dir,
            "fake-helper.py",
            r#"
while True:
    frame = read_frame()
    if frame is None:
        break
    t, payload = frame
    if t == 1:
        did = payload['id']
        write_frame(0x11, {'id': did})
        write_frame(0x14, {'id': did, 'text': f'第{did}句'})
"#,
        );
        let model = dir.join("model.gguf");
        fs::write(&model, b"m").unwrap();
        let mgr = VoiceManager::with_config(
            Some(HelperSpec {
                program: fake,
                args: vec![],
                mic: true,
            }),
            Duration::from_secs(30),
            Arc::new(move || Some(model.clone())),
        );

        // Trigger 10 dictations without acking any of them; server keeps the
        // oldest 8 in strict FIFO order and never replaces an unacked text.
        for expected in 1..=10u64 {
            let _ = mgr.toggle(1);
            assert!(wait_for(Duration::from_secs(5), || {
                let mut inner = mgr.inner.lock();
                inner
                    .dictation
                    .as_mut()
                    .is_some_and(|d| !d.is_active() && d.view().dictation == expected)
            }));
            // Drain into server state via poll(ack=0): must STILL report #1!
            let Response::Voice(v) = mgr.poll(1, 0) else {
                panic!("expected Voice response");
            };
            assert_eq!(v.finished_id, Some(1));
            assert_eq!(v.finished.as_deref(), Some("第1句"));
        }

        // Ack 1..=8 in order and observe each oldest waiting text in turn.
        for id in 1..=8u64 {
            let Response::Voice(v) = mgr.poll(1, 0) else {
                panic!("expected Voice response");
            };
            assert_eq!(v.finished_id, Some(id));
            assert_eq!(v.finished.as_deref(), Some(format!("第{id}句").as_str()));

            let Response::Voice(next) = mgr.poll(1, id) else {
                panic!("expected Voice response");
            };
            if id < 8 {
                assert_eq!(next.finished_id, Some(id + 1));
                assert_eq!(
                    next.finished.as_deref(),
                    Some(format!("第{}句", id + 1).as_str())
                );
            } else {
                assert_eq!(next.finished_id, None);
                assert_eq!(next.finished, None);
                assert_eq!(next.dictation, 0);
            }
        }

        mgr.shutdown();
        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn error_after_recognized_words_delivers_text_through_server() {
        let dir = temp_dir("error-after-words");
        let fake = write_fake_helper(
            &dir,
            "fake-helper.py",
            r#"
while True:
    frame = read_frame()
    if frame is None:
        break
    t, payload = frame
    if t == 1:
        did = payload['id']
        write_frame(0x11, {'id': did})
        write_frame(0x12, {'id': did, 'fixed': '已识别', 'open': '文字', 'level': 0.5, 'heard': True})
        time.sleep(0.05)
        write_frame(0x15, {'id': did, 'code': 'failed'})
"#,
        );
        let model = dir.join("model.gguf");
        fs::write(&model, b"m").unwrap();
        let mgr = VoiceManager::with_config(
            Some(HelperSpec {
                program: fake,
                args: vec![],
                mic: true,
            }),
            Duration::from_secs(30),
            Arc::new(move || Some(model.clone())),
        );

        let _ = mgr.toggle(1);
        assert!(wait_for(Duration::from_secs(5), || {
            matches!(
                mgr.poll(1, 0),
                Response::Voice(v)
                    if v.phase == VoicePhase::Hidden
                        && v.finished_id == Some(1)
                        && v.finished.as_deref() == Some("已识别文字")
            )
        }));

        let Response::Voice(done) = mgr.poll(1, 1) else {
            panic!("expected Voice response");
        };
        assert_eq!(done.finished, None);
        assert_eq!(done.dictation, 0);

        mgr.shutdown();
        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn slow_helper_startup_reports_hidden_with_nonzero_dictation_and_cancels() {
        let dir = temp_dir("slow-helper-esc");
        let log_path = dir.join("events.log");
        let log_str = log_path.to_string_lossy().replace('\\', "\\\\");
        let fake = write_fake_helper(
            &dir,
            "fake-helper.py",
            &format!(
                r#"
log = open(r'{log_str}', 'a', buffering=1)
while True:
    frame = read_frame()
    if frame is None:
        break
    t, payload = frame
    if t == 1:
        log.write(f'start:{{payload["id"]}}\n')
        # Deliberately stay slow and never send ready before cancel arrives.
    elif t == 4:
        log.write(f'cancel:{{payload["id"]}}\n')
"#
            ),
        );
        let model = dir.join("model.gguf");
        fs::write(&model, b"m").unwrap();
        let mgr = VoiceManager::with_config(
            Some(HelperSpec {
                program: fake,
                args: vec![],
                mic: true,
            }),
            Duration::from_secs(30),
            Arc::new(move || Some(model.clone())),
        );

        let Response::Voice(v) = mgr.toggle(1) else {
            panic!("expected Voice response");
        };
        assert_eq!(v.phase, VoicePhase::Converting);
        assert!(v.text.is_empty());
        assert_ne!(v.dictation, 0);

        // Wait until the slow helper has actually received `start` (without sending `ready`).
        assert!(wait_for(Duration::from_secs(3), || {
            fs::read_to_string(&log_path)
                .unwrap_or_default()
                .contains(&format!("start:{}", v.dictation))
        }));

        let Response::Voice(polled) = mgr.poll(1, 0) else {
            panic!("expected Voice response");
        };
        assert_eq!(polled.phase, VoicePhase::Converting);
        assert!(polled.text.is_empty());
        assert_eq!(polled.dictation, v.dictation);

        let _ = mgr.cancel(1);
        assert!(wait_for(Duration::from_secs(3), || {
            fs::read_to_string(&log_path)
                .unwrap_or_default()
                .contains(&format!("cancel:{}", v.dictation))
        }));

        mgr.shutdown();
        fs::remove_dir_all(&dir).unwrap();
    }

    fn write_manifest_json(
        models_root: &Path,
        id: &str,
        version: &str,
        dir: &str,
        file_name: &str,
        size: u64,
        sha256: &str,
        format: &str,
    ) {
        let json = format!(
            r#"{{"version":"{version}","dir":"{dir}","fileName":"{file_name}","size":{size},"sha256":"{sha256}","format":"{format}"}}"#
        );
        fs::write(
            keytao_core::speech_models::manifest_path(models_root, id).unwrap(),
            json,
        )
        .unwrap();
    }

    fn write_test_sensevoice(models_root: &Path) -> PathBuf {
        use keytao_core::speech_models::{
            SENSEVOICE_SMALL_FILE, SENSEVOICE_SMALL_FORMAT, SENSEVOICE_SMALL_ID, version_dir,
        };
        let ver = version_dir(models_root, SENSEVOICE_SMALL_ID, "sv1").unwrap();
        fs::create_dir_all(&ver).unwrap();
        let file = ver.join(SENSEVOICE_SMALL_FILE);
        fs::write(&file, b"sv-model").unwrap();
        write_manifest_json(
            models_root,
            SENSEVOICE_SMALL_ID,
            "sv1",
            "sv1",
            SENSEVOICE_SMALL_FILE,
            8,
            &"a".repeat(64),
            SENSEVOICE_SMALL_FORMAT,
        );
        file
    }

    fn write_test_tinyasr(models_root: &Path, include_en: bool) -> PathBuf {
        use keytao_core::speech_models::{
            TINYASR_CONFIG_FILE, TINYASR_CONFIG_FORMAT, TINYASR_ID, version_dir,
        };
        use keytao_core::tinyasr::{
            TINYASR_LID_FILE, TINYASR_LID_FORMAT, TINYASR_LID_ID, TINYASR_PACK_FORMAT,
            TINYASR_VAD_FILE, TINYASR_VAD_FORMAT, TINYASR_VAD_ID, TinyAsrConfig,
            TinyAsrConfigLanguage, ZH_SIMPLIFIED_CODE, write_config_to_path,
        };
        let mut items: Vec<(&str, &str, &str, &[u8], &str)> = vec![
            ("tinyasr-zh", "p1", "zh.tzf", b"zh-pack", TINYASR_PACK_FORMAT),
            (TINYASR_LID_ID, "l1", TINYASR_LID_FILE, b"lid", TINYASR_LID_FORMAT),
            (TINYASR_VAD_ID, "d1", TINYASR_VAD_FILE, b"vad", TINYASR_VAD_FORMAT),
        ];
        if include_en {
            items.push((
                "tinyasr-en-es-it-pt",
                "p2",
                "en-es-it-pt.tzf",
                b"en-pack",
                TINYASR_PACK_FORMAT,
            ));
        }
        let sha_b = "b".repeat(64);
        for (id, d, f, payload, fmt) in items {
            let ver = version_dir(models_root, id, d).unwrap();
            fs::create_dir_all(&ver).unwrap();
            fs::write(ver.join(f), payload).unwrap();
            write_manifest_json(models_root, id, d, d, f, payload.len() as u64, &sha_b, fmt);
        }
        let mut languages = vec![TinyAsrConfigLanguage {
            id: "zh".into(),
            code: ZH_SIMPLIFIED_CODE.into(),
            lid: "zh".into(),
            pack: "tinyasr-zh/p1/zh.tzf".into(),
        }];
        if include_en {
            languages.push(TinyAsrConfigLanguage {
                id: "en".into(),
                code: "en".into(),
                lid: "en".into(),
                pack: "tinyasr-en-es-it-pt/p2/en-es-it-pt.tzf".into(),
            });
        }
        let cfg = TinyAsrConfig {
            format: TINYASR_CONFIG_FORMAT.into(),
            languages,
            lid: format!("{TINYASR_LID_ID}/l1/{TINYASR_LID_FILE}"),
            vad: format!("{TINYASR_VAD_ID}/d1/{TINYASR_VAD_FILE}"),
        };
        let (bytes, version, sha256) = cfg.content_version().unwrap();
        let ver = version_dir(models_root, TINYASR_ID, &version).unwrap();
        fs::create_dir_all(&ver).unwrap();
        let cfg_path = ver.join(TINYASR_CONFIG_FILE);
        write_config_to_path(&cfg, &cfg_path).unwrap();
        write_manifest_json(
            models_root,
            TINYASR_ID,
            &version,
            &version,
            TINYASR_CONFIG_FILE,
            bytes.len() as u64,
            &sha256,
            TINYASR_CONFIG_FORMAT,
        );
        cfg_path
    }

    fn write_voice_setting(control_root: &Path, raw: Option<&str>) {
        let p = control_root.join("keytao-ime.json");
        match raw {
            None => {
                let _ = fs::remove_file(&p);
            }
            Some(v) => fs::write(&p, format!(r#"{{"voiceEngine":"{v}"}}"#)).unwrap(),
        }
    }

    #[test]
    fn windows_selection_matrix_covers_missing_sensevoice_tinyasr_nonsense() {
        let dir = temp_dir("win-matrix");
        let control = dir.join("control");
        let m_none = dir.join("m-none");
        let m_sv = dir.join("m-sv");
        let m_ta = dir.join("m-ta");
        let m_both = dir.join("m-both");
        for d in [&control, &m_none, &m_sv, &m_ta, &m_both] {
            fs::create_dir_all(d).unwrap();
        }
        let sv_only = write_test_sensevoice(&m_sv);
        let ta_only = write_test_tinyasr(&m_ta, false);
        let sv_both = write_test_sensevoice(&m_both);
        let ta_both = write_test_tinyasr(&m_both, false);

        for (setting, exp_eng, exp_none, exp_sv, exp_ta, exp_both) in [
            (
                None,
                VoiceEngine::SenseVoice,
                None,
                Some(sv_only.clone()),
                None,
                Some(sv_both.clone()),
            ),
            (
                Some("sensevoice"),
                VoiceEngine::SenseVoice,
                None,
                Some(sv_only.clone()),
                None,
                Some(sv_both.clone()),
            ),
            (
                Some("nonsense"),
                VoiceEngine::SenseVoice,
                None,
                Some(sv_only.clone()),
                None,
                Some(sv_both.clone()),
            ),
            (
                Some("system"),
                VoiceEngine::SenseVoice,
                None,
                Some(sv_only.clone()),
                None,
                Some(sv_both.clone()),
            ),
            (
                Some("tinyasr"),
                VoiceEngine::TinyAsr,
                None,
                None,
                Some(ta_only.clone()),
                Some(ta_both.clone()),
            ),
        ] {
            write_voice_setting(&control, setting);
            assert_eq!(resolve_selected_model_in(&m_none, &control), (exp_eng, exp_none));
            assert_eq!(resolve_selected_model_in(&m_sv, &control), (exp_eng, exp_sv));
            assert_eq!(resolve_selected_model_in(&m_ta, &control), (exp_eng, exp_ta));
            assert_eq!(resolve_selected_model_in(&m_both, &control), (exp_eng, exp_both));
        }

        assert_eq!(missing_model_text(VoiceEngine::SenseVoice), "还没有 SenseVoice 模型");
        assert_eq!(missing_model_text(VoiceEngine::TinyAsr), "还没有 TinyASR 模型");

        fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn windows_voice_manager_reports_engine_missing_switches_between_dictations_and_replaces_text() {
        let dir = temp_dir("win-switch");
        let models = dir.join("models");
        let control = dir.join("control");
        fs::create_dir_all(&models).unwrap();
        fs::create_dir_all(&control).unwrap();
        let log_path = dir.join("starts.log");
        let log_str = log_path.to_string_lossy().replace('\\', "\\\\");
        let fake = write_fake_helper(
            &dir,
            "switch-helper.py",
            &format!(
                r#"
log = open(r'{log_str}', 'a', buffering=1)
while True:
    frame = read_frame()
    if frame is None:
        break
    t, payload = frame
    if t == 1:
        did = payload['id']
        log.write(payload['model'] + '\n')
        write_frame(0x11, {{'id': did}})
        write_frame(0x12, {{'id': did, 'fixed': '旧中文文本', 'open': '', 'level': 0.5, 'heard': True}})
        time.sleep(0.03)
        write_frame(0x12, {{'id': did, 'fixed': 'hi', 'open': '', 'level': 0.4, 'heard': True}})
    elif t == 3:
        did = payload['id']
        write_frame(0x13, {{'id': did, 'text': 'hi'}})
        write_frame(0x14, {{'id': did, 'text': 'replaced result'}})
    elif t == 4:
        pass
"#
            ),
        );

        let models_cl = models.clone();
        let control_cl = control.clone();
        let mgr = VoiceManager::with_selected_config(
            Some(HelperSpec {
                program: fake,
                args: vec![],
                mic: true,
            }),
            Duration::from_secs(5),
            Arc::new(move || {
                let (eng, path) = resolve_selected_model_in(&models_cl, &control_cl);
                (Some(eng), path)
            }),
        );

        // 1. Old installation (no setting), no model -> NoModel naming SenseVoice.
        let Response::Voice(v_missing_sv) = mgr.toggle(1) else {
            panic!("expected Voice");
        };
        assert_eq!(v_missing_sv.phase, VoicePhase::NoModel);
        assert_eq!(v_missing_sv.text, "还没有 SenseVoice 模型");
        let _ = mgr.cancel(1);

        // 2. Install SenseVoice only; select TinyASR -> NoModel naming TinyASR (never falls back!).
        let sv_path = write_test_sensevoice(&models);
        write_voice_setting(&control, Some("tinyasr"));
        let Response::Voice(v_missing_ta) = mgr.toggle(1) else {
            panic!("expected Voice");
        };
        assert_eq!(v_missing_ta.phase, VoicePhase::NoModel);
        assert_eq!(v_missing_ta.text, "还没有 TinyASR 模型");
        let _ = mgr.cancel(1);

        // 3. Switch back to SenseVoice (no setting) -> Dictation 1 uses SenseVoice and replaces text on takeover.
        write_voice_setting(&control, None);
        let Response::Voice(d1) = mgr.toggle(1) else {
            panic!("expected Voice");
        };
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(
                mgr.poll(1, 0),
                Response::Voice(v) if v.phase == VoicePhase::Listening && v.text == "hi"
            )
        }));
        let _ = mgr.toggle(1);
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(
                mgr.poll(1, 0),
                Response::Voice(v) if v.finished_id == Some(d1.dictation) && v.finished.as_deref() == Some("replaced result")
            )
        }));
        let _ = mgr.poll(1, d1.dictation);

        // 4. Install TinyASR v1, switch setting -> Dictation 2 uses TinyASR v1 without restart!
        let ta_v1 = write_test_tinyasr(&models, false);
        write_voice_setting(&control, Some("tinyasr"));
        let _ = mgr.toggle(1);
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(mgr.poll(1, 0), Response::Voice(v) if v.phase == VoicePhase::Listening)
        }));
        let _ = mgr.cancel(1);

        // 5. Update TinyASR languages (v2) -> Dictation 3 uses TinyASR v2 without restart!
        let ta_v2 = write_test_tinyasr(&models, true);
        assert_ne!(ta_v1, ta_v2);
        let _ = mgr.toggle(1);
        assert!(wait_for(Duration::from_secs(3), || {
            matches!(mgr.poll(1, 0), Response::Voice(v) if v.phase == VoicePhase::Listening)
        }));
        let _ = mgr.cancel(1);

        mgr.shutdown();

        let starts: Vec<String> = fs::read_to_string(&log_path)
            .unwrap()
            .lines()
            .map(str::to_owned)
            .collect();
        assert_eq!(
            starts,
            vec![
                sv_path.to_string_lossy().into_owned(),
                ta_v1.to_string_lossy().into_owned(),
                ta_v2.to_string_lossy().into_owned(),
            ]
        );
        fs::remove_dir_all(&dir).unwrap();
    }
}
