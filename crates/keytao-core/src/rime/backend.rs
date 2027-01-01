use super::*;
use crate::english_mode::EnglishBackend;
use crate::runtime_log::Level;
use librime_sys::{rime_get_api, RimeApi};
use rime_api::{create_session, KeyEvent, KeyStatus};
use std::cell::{Cell, RefCell};
use std::ffi::CString;
use std::mem::ManuallyDrop;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::time::Instant;

#[derive(Default)]
pub(super) struct SchemaKeyPolicy {
    pub(super) schema_id: String,
    pub(super) chord_composer: bool,
    pub(super) shortcuts: Vec<SchemaShortcut>,
    pub(super) paging_symbol_bindings: Vec<SchemaShortcut>,
    pub(super) shift_space_option_binding: Option<(OptionAction, String)>,
    pub(super) speller_alphabet: String,
    pub(super) modifier_taps: Vec<u32>,
    pub(super) switch_names: Option<Vec<(String, CString)>>,
    pub(super) schema_switches: Option<Vec<SchemaSwitch>>,
    pub(super) user_dictionaries: Option<Vec<String>>,
}

#[derive(Clone, PartialEq, Eq)]
struct CompiledSchemaStamp {
    len: u64,
    modified: Option<std::time::SystemTime>,
    #[cfg(unix)]
    unix_meta: (u64, u64, i64, i64),
    #[cfg(windows)]
    win_meta: (u64, u64),
}

impl CompiledSchemaStamp {
    fn read(path: &Path) -> Option<Self> {
        let meta = std::fs::symlink_metadata(path).ok()?;
        if !meta.is_file() {
            return None;
        }
        #[cfg(unix)]
        let unix_meta = {
            use std::os::unix::fs::MetadataExt;
            (meta.dev(), meta.ino(), meta.ctime(), meta.ctime_nsec())
        };
        #[cfg(windows)]
        let win_meta = {
            use std::os::windows::fs::MetadataExt;
            (meta.creation_time(), meta.last_write_time())
        };
        Some(Self {
            len: meta.len(),
            modified: meta.modified().ok(),
            #[cfg(unix)]
            unix_meta,
            #[cfg(windows)]
            win_meta,
        })
    }
}

static VALIDATED_COMPILED_SCHEMAS: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<(PathBuf, String), CompiledSchemaStamp>>,
> = std::sync::LazyLock::new(|| std::sync::Mutex::new(std::collections::HashMap::new()));

pub(super) fn clear_validated_compiled_schemas() {
    lock_ignore_poison(&VALIDATED_COMPILED_SCHEMAS).clear();
}

pub(super) enum OptionAction {
    Toggle,
    Set,
    Unset,
}

enum PagingSymbol {
    Page(bool),
    Binding { keycode: u32, mask: u32 },
}

/// An active rime input session.
pub struct RimeBackend {
    pub(super) session: ManuallyDrop<rime_api::Session>,
    schema_keys: RefCell<SchemaKeyPolicy>,
    switcher_hotkeys: Vec<SchemaShortcut>,
    user_data_dir: Option<PathBuf>,
    user_dictionary_source_available: bool,
    forced_private_restore: Cell<Option<bool>>,
}

// SAFETY: Session holds only a usize (session_id) and librime itself is not
// thread-safe, so every method — including `Drop`, which destroys the
// session — serializes on `RIME_API_LOCK` before touching rime_api or the
// per-session chord cache.
unsafe impl Send for RimeBackend {}
unsafe impl Sync for RimeBackend {}

/// The session whose last commit librime may still hold in an open user
/// dictionary transaction, or 0. Only used while `RIME_API_LOCK` is held.
pub(super) static LAST_COMMIT_SESSION: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);

/// Since 1.19 librime writes a learned word only once the session that
/// committed it goes on, no longer when another one does. Pass that session a
/// key nothing binds, so that a kill after the user moved to another field
/// does not lose the word.
pub(super) fn save_commit_of_other_session(current: librime_sys::RimeSessionId) {
    const XK_VOID_SYMBOL: i32 = 0xff_ffff;
    let last = LAST_COMMIT_SESSION.load(Ordering::Relaxed);
    if last == 0 || last == current {
        return;
    }
    LAST_COMMIT_SESSION.store(0, Ordering::Relaxed);
    // SAFETY: callers hold the librime lock; librime ignores a session id
    // that no longer exists.
    unsafe {
        let api = rime_get_api();
        if let Some(process_key) = rime_api_member!(api, process_key) {
            process_key(last, XK_VOID_SYMBOL, 0);
        }
    }
}

/// Flush any pending librime user dictionary transaction on `LAST_COMMIT_SESSION`
/// before closing live sessions (e.g. for a LevelDB snapshot copy).
pub(crate) fn flush_last_commit_session() {
    const XK_VOID_SYMBOL: i32 = 0xff_ffff;
    let _rime = rime_api_lock();
    let last = LAST_COMMIT_SESSION.swap(0, Ordering::Relaxed);
    if last == 0 {
        return;
    }
    unsafe {
        let api = rime_get_api();
        if let Some(process_key) = rime_api_member!(api, process_key) {
            process_key(last, XK_VOID_SYMBOL, 0);
        }
    }
}

impl Drop for RimeBackend {
    fn drop(&mut self) {
        let _rime = rime_api_lock();
        save_commit_of_other_session(self.session.session_id);
        // SAFETY: `session` is initialized in `new_with_user_data_dir` and
        // dropped exactly once, here, while the librime lock is held.
        unsafe { ManuallyDrop::drop(&mut self.session) };
    }
}

pub(super) fn key_event(keycode: u32, mask: u32) -> KeyEvent {
    KeyEvent::new(keycode as _, mask as _)
}

/// Which of the candidate, paging and composition entry points the linked
/// librime actually exports.
pub(crate) fn engine_capabilities() -> EngineCapabilities {
    let _rime = rime_api_lock();
    // SAFETY: the librime lock is held and only the function pointers of
    // the static API table are read, each one gated on `data_size`.
    unsafe {
        let api = rime_get_api();
        if api.is_null() {
            return EngineCapabilities::none();
        }

        let native_paging = rime_api_member!(api, change_page).is_some();
        let candidate_highlight =
            rime_api_member!(api, highlight_candidate_on_current_page).is_some();

        EngineCapabilities {
            candidate_selection: rime_api_member!(api, select_candidate_on_current_page).is_some(),
            global_candidate_selection: rime_api_member!(api, select_candidate).is_some(),
            candidate_highlight,
            candidate_deletion: rime_api_member!(api, delete_candidate_on_current_page).is_some(),
            native_paging,
            commit_composition: rime_api_member!(api, commit_composition).is_some(),
            clear_composition: rime_api_member!(api, clear_composition).is_some(),
        }
    }
}

impl RimeBackend {
    pub(crate) fn prepare_switch_request(
        root: &Path,
    ) -> Result<Option<SchemaSwitchRequest>, String> {
        let schema_root = loaded_schema_root(root);
        let request = schema_switch_request::pending_for_process(&schema_root)?;
        if let Some(requested) = request.as_ref() {
            let dirs = loaded_runtime().filter(|dirs| dirs.active_package_key.is_some());
            let schema_id = requested.schema_id.clone().or_else(|| match &dirs {
                Some(dirs) => resolved_deployed_schema_id(dirs),
                None => deployed_schema_id_from_dir(root),
            });
            let Some(schema_id) = schema_id else {
                return Ok(request);
            };
            if requested.schema_id.is_some()
                && !dirs
                    .as_ref()
                    .map_or_else(|| deployed_schemas(root), resolved_deployed_schemas)
                    .iter()
                    .any(|schema| schema.id == schema_id)
            {
                return Err(format!("schema {schema_id} is not deployed"));
            }
            let _rime = rime_api_lock();
            persist_requested_switches_locked(&schema_id, requested)?;
            if let Some(schema_id) = requested.schema_id.as_deref() {
                persist_selected_schema(&schema_root, schema_id)?;
            }
        }
        Ok(request)
    }

    pub(crate) fn new_with_user_data_dir(user_data_dir: &Path) -> Result<Self, String> {
        // Locating and checking the compiled schema is file I/O; the
        // librime lock is only taken once the session is actually created.
        let dirs = match loaded_runtime() {
            Some(dirs)
                if dirs.active_package_key.is_some() || dirs.user_data_dir == user_data_dir =>
            {
                dirs
            }
            _ => RuntimeDirs::resolve(user_data_dir, user_data_dir)?,
        };
        let preferred = resolved_deployed_schema_id(&dirs);
        if let Some(schema_id) = &preferred {
            let compiled_path = dirs.staging_dir.join(format!("{schema_id}.schema.yaml"));
            let stamp = CompiledSchemaStamp::read(&compiled_path);
            let key = (dirs.staging_dir.clone(), schema_id.clone());
            let already_validated = stamp.as_ref().is_some_and(|current| {
                lock_ignore_poison(&VALIDATED_COMPILED_SCHEMAS)
                    .get(&key)
                    .is_some_and(|cached| cached == current)
            });
            if !already_validated {
                let result = require_compiled_schema(&compiled_path, schema_id);
                match (&result, stamp) {
                    (Ok(()), Some(current)) => {
                        lock_ignore_poison(&VALIDATED_COMPILED_SCHEMAS).insert(key, current);
                    }
                    _ => {
                        lock_ignore_poison(&VALIDATED_COMPILED_SCHEMAS).remove(&key);
                    }
                }
                result?;
            }
        }
        let user_dictionary_source_available =
            user_dictionary_cache_available_for(Some(&dirs.user_data_dir));
        let _rime = rime_api_lock();
        #[cfg(all(
            test,
            any(target_os = "linux", target_os = "windows", target_os = "macos")
        ))]
        super::runtime_access_tests::pause_engine_creation();
        let session = create_session().map_err(|e| format!("{e:?}"))?;
        if let Some(schema_id) = &preferred {
            // ascii_mode is left to the schema switches and to ascii_composer;
            // a session must not silently override the user's mode.
            if USER_CONFIG_NEEDS_FLUSH.load(Ordering::Relaxed)
                || !session
                    .status()
                    .is_ok_and(|status| !status.is_disabled && status.schema_id() == schema_id)
            {
                select_schema_checked(&session, schema_id)?;
                USER_CONFIG_NEEDS_FLUSH.store(false, Ordering::Relaxed);
            }
        } else {
            validate_active_schema(&session)?;
        }
        Ok(Self {
            session: ManuallyDrop::new(session),
            schema_keys: RefCell::new(SchemaKeyPolicy::default()),
            switcher_hotkeys: switcher_hotkeys_locked(),
            user_data_dir: Some(dirs.user_data_dir),
            user_dictionary_source_available,
            forced_private_restore: Cell::new(None),
        })
    }

    fn user_dictionary_contains(&self, dictionaries: &[String], text: &str) -> bool {
        if !self.user_dictionary_source_available {
            return false;
        }
        let cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
        if cache.user_data_dir.as_deref() != self.user_data_dir.as_deref()
            || !cache.source_available
        {
            return false;
        }
        dictionaries.iter().any(|dictionary| {
            cache
                .entries
                .get(dictionary)
                .is_some_and(|words| words.contains(text))
        })
    }

    /// Fallback for ABIs without `select_candidate_on_current_page`.
    fn send_select_key(&self, index: usize) {
        let select_keys = session_select_keys(&self.session);
        let select_keys = select_keys.as_deref().unwrap_or(DEFAULT_SELECT_KEYS);
        if let Some(key) = select_keys.chars().nth(index) {
            self.session.process_key(key_event(key as u32, 0));
        }
    }

    fn remember_committed_user_phrase(&self, state: &ImeState) {
        if !self.user_dictionary_source_available {
            return;
        }
        let Some(committed) = state.committed.as_ref().filter(|text| !text.is_empty()) else {
            return;
        };
        let schema_id = if !state.schema_id.is_empty() {
            state.schema_id.as_str()
        } else {
            return;
        };
        let dictionaries = {
            let mut policy = self.schema_key_policy(schema_id);
            policy
                .user_dictionaries
                .get_or_insert_with(|| schema_user_dictionary_names_locked(schema_id))
                .clone()
        };
        if dictionaries.is_empty() {
            return;
        }
        let mut cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
        if !cache.source_available
            || cache.user_data_dir.as_deref() != self.user_data_dir.as_deref()
        {
            return;
        }
        for dictionary in dictionaries {
            cache
                .entries
                .entry(dictionary)
                .or_default()
                .insert(committed.clone());
        }
    }

    fn clear_composition_impl(&self, consume_commit: bool) -> ImeState {
        let _rime = rime_api_lock();
        // SAFETY: the librime lock is held; a missing pointer falls back to
        // the historical synthetic key.
        let handled = unsafe {
            let api = rime_get_api();
            rime_api_member!(api, clear_composition).map(|clear| {
                clear(self.session.session_id);
            })
        };
        if handled.is_none() {
            self.session
                .process_key(key_event(key_policy::XK_ESCAPE, 0));
        }
        if consume_commit {
            extract_state_with_commit(self)
        } else {
            extract_state_readonly(self)
        }
    }

    fn raw_input_locked(&self) -> Option<String> {
        // SAFETY: the librime lock is held; the pointer is checked and the
        // returned buffer is owned by librime and only read here.
        unsafe {
            let api = rime_get_api();
            let get_input = rime_api_member!(api, get_input)?;
            cstr_to_str(get_input(self.session.session_id))
        }
    }

    fn change_page_native_locked(&self, backward: bool) -> bool {
        // SAFETY: Callers hold the librime lock. The entry point is optional.
        unsafe {
            let api = rime_get_api();
            rime_api_member!(api, change_page)
                .map(|change_page| change_page(self.session.session_id, i32::from(backward)))
                .is_some()
        }
    }

    fn paging_symbol_locked(&self, keycode: u32, mask: u32) -> Option<PagingSymbol> {
        let backward = match (keycode, mask & !RIME_MOD_LOCK) {
            (0x2d, 0) => true,
            (0x2b, 0 | RIME_MOD_SHIFT) => false,
            _ => return None,
        };
        let status = self.session.status().ok()?;
        if status.is_ascii_mode {
            return None;
        }
        let context = self.session.context()?;
        let menu = context.menu();
        if menu.candidates.is_empty() {
            return None;
        }
        let symbol = char::from_u32(keycode)?;
        let policy = self.schema_key_policy(status.schema_id());
        let bound = |key, mods| {
            policy
                .paging_symbol_bindings
                .iter()
                .any(|binding| binding.matches_key(key, mods))
        };
        if bound(keycode, mask) {
            return None;
        }
        if symbol == '+' && mask & RIME_MOD_SHIFT != 0 {
            if bound(u32::from(b'='), mask) {
                return Some(PagingSymbol::Binding {
                    keycode: u32::from(b'='),
                    mask,
                });
            }
            let unshifted = mask & !RIME_MOD_SHIFT;
            if bound(keycode, unshifted) {
                return Some(PagingSymbol::Binding {
                    keycode,
                    mask: unshifted,
                });
            }
        }
        if menu.select_keys.is_some_and(|keys| keys.contains(symbol))
            || policy.speller_alphabet.contains(symbol)
        {
            return None;
        }
        // In a formula ("=1", "cC1") the symbol is input. Lists such as "/10" keep paging.
        let formula = self.raw_input_locked().is_some_and(|input| {
            !input.starts_with('/')
                && input.chars().any(|ch| {
                    (ch == '=' || ch.is_ascii_digit()) && !policy.speller_alphabet.contains(ch)
                })
        });
        if formula {
            return None;
        }
        Some(PagingSymbol::Page(backward))
    }

    pub(super) fn schema_key_policy(
        &self,
        schema_id: &str,
    ) -> std::cell::RefMut<'_, SchemaKeyPolicy> {
        let mut cached = self.schema_keys.borrow_mut();
        if cached.schema_id != schema_id {
            *cached = schema_key_policy_locked(schema_id);
            cached.schema_id = schema_id.into();
            cached.shortcuts.extend_from_slice(&self.switcher_hotkeys);
        }
        cached
    }

    fn apply_shift_space_binding_locked(&self) -> bool {
        let Ok(status) = self.session.status() else {
            return false;
        };
        if status.is_composing {
            return false;
        }
        let policy = self.schema_key_policy(status.schema_id());
        let Some((action, name)) = &policy.shift_space_option_binding else {
            return false;
        };
        let enabled = match action {
            OptionAction::Toggle => !get_session_option(&self.session, name),
            OptionAction::Set => true,
            OptionAction::Unset => false,
        };
        set_session_option(&self.session, name, enabled);
        true
    }

    fn input_state_locked(&self, schema_id: &str, ascii_mode: bool) -> global_input::InputState {
        let mut cached = self.schema_key_policy(schema_id);
        if cached.switch_names.is_none() {
            let switches = cached
                .schema_switches
                .get_or_insert_with(|| read_schema_switches_locked(schema_id))
                .clone();
            if !switches.is_empty() || schema_id != ".default" {
                cached.switch_names = Some(
                    english_mode::schema_option_names(switches)
                        .filter_map(|name| CString::new(name.as_str()).ok().map(|c| (name, c)))
                        .collect(),
                );
            }
        }
        global_input::InputState {
            schema_id: schema_id.into(),
            ascii_mode,
            options: cached
                .switch_names
                .iter()
                .flatten()
                .map(|(name, cname)| (name.clone(), get_session_option_cstr(&self.session, cname)))
                .collect(),
        }
    }

    fn switches_before_shortcut(&self, keycode: u32, mask: u32) -> Vec<SchemaSwitchSetting> {
        if mask & RIME_RELEASE_MASK != 0 {
            return Vec::new();
        }
        let mut cached = self.schema_keys.borrow_mut();
        if cached.schema_id.is_empty() {
            if let Ok(status) = self.session.status() {
                *cached = schema_key_policy_locked(status.schema_id());
                cached.schema_id = status.schema_id().into();
                cached.shortcuts.extend_from_slice(&self.switcher_hotkeys);
            }
        }
        if !cached
            .shortcuts
            .iter()
            .any(|shortcut| !shortcut.is_switcher() && shortcut.matches_key(keycode, mask))
        {
            return Vec::new();
        }
        visible_switch_settings(
            &cached.schema_id,
            read_schema_switches_locked(&cached.schema_id),
            |name, _| Some(get_session_option(&self.session, name)),
        )
        .into_iter()
        .filter(|switch| switch.name != "ascii_mode")
        .collect()
    }
}

impl ImeBackend for RimeBackend {
    fn input_state(&self) -> global_input::InputState {
        let _rime = rime_api_lock();
        let Ok(status) = self.session.status() else {
            return global_input::InputState::default();
        };
        self.input_state_locked(status.schema_id(), status.is_ascii_mode)
    }

    fn switcher_hotkeys(&self) -> &[SchemaShortcut] {
        &self.switcher_hotkeys
    }

    fn has_declared_shortcut(&self, keycode: u32, mask: u32) -> bool {
        self.schema_keys
            .borrow()
            .shortcuts
            .iter()
            .any(|shortcut| (shortcut.key, shortcut.modifiers) == (keycode, mask))
    }

    fn shift_switch_disabled(&self, schema: &str, keycode: u32) -> bool {
        let _rime = rime_api_lock();
        let path = if keycode == 0xffe1 {
            "ascii_composer/switch_key/Shift_L"
        } else {
            "ascii_composer/switch_key/Shift_R"
        };
        let Ok(schema) = CString::new(schema) else {
            return false;
        };
        read_rime_config_locked(&schema, true, |config| {
            ascii_switch_disabled_in_config(config, path)
        })
        .flatten()
        .or_else(|| {
            read_rime_config_locked(c"default", false, |config| {
                ascii_switch_disabled_in_config(config, path)
            })
            .flatten()
        })
        .unwrap_or(false)
    }

    fn supports_native_inline_ascii(&self) -> bool {
        true
    }

    /// What this librime can do natively, see [`EngineCapabilities`].
    fn capabilities(&self) -> EngineCapabilities {
        let mut capabilities = engine_capabilities();
        capabilities.candidate_deletion &= self.user_dictionary_source_available;
        capabilities
    }

    fn process_key_result(&self, keycode: u32, mask: u32) -> KeyProcessResult {
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let _rime = rime_api_lock();
        save_commit_of_other_session(self.session.session_id);
        // The editor may commit punctuation, so test paging before sending
        // an unbound symbol through the processor chain.
        let (keycode, mask, paged) = match self.paging_symbol_locked(keycode, mask) {
            Some(PagingSymbol::Page(backward)) => {
                (keycode, mask, self.change_page_native_locked(backward))
            }
            Some(PagingSymbol::Binding { keycode, mask }) => (keycode, mask, false),
            None => (keycode, mask, false),
        };
        let switches = if paged {
            Vec::new()
        } else {
            self.switches_before_shortcut(keycode, mask)
        };
        let mut status = if paged {
            KeyStatus::Accept
        } else {
            self.session.process_key(key_event(keycode, mask))
        };
        // ponytail: Restore only option actions; select/send and inline ASCII preedit keep
        // librime 1.18 behavior. Remove once librime restores the Shift+space clause.
        // Only plain or undeclared options qualify; indexed and grouped targets are skipped.
        if matches!(status, KeyStatus::Pass)
            && keycode == key_policy::XK_SPACE
            && mask == RIME_MOD_SHIFT
            && get_session_option(&self.session, "ascii_mode")
            && self.apply_shift_space_binding_locked()
        {
            status = KeyStatus::Accept;
        }
        let mut state = extract_state_with_commit(self);
        if matches!(status, KeyStatus::Accept) {
            state.switch_hint = switches
                .into_iter()
                .filter(|switch| switch.schema_id == state.schema_id)
                .find_map(|switch| {
                    let get = |name| get_session_option(&self.session, name);
                    let value = if switch.options.is_empty() {
                        usize::from(get(switch.name.as_str()))
                    } else {
                        switch.options.iter().position(|name| get(name))?
                    };
                    (value != switch.value)
                        .then(|| &switch.states[value])
                        .filter(|label| !label.trim().is_empty())
                        .cloned()
                });
        }
        self.remember_committed_user_phrase(&state);
        drop(_rime);
        let result = KeyProcessResult {
            state,
            accepted: matches!(status, KeyStatus::Accept),
        };
        if let Some(started) = started {
            let ms = started.elapsed().as_secs_f64() * 1000.0;
            runtime_log::record_engine_key(&result.state.schema_id, ms);
            if ms > 50.0 {
                crate::rt_log!(
                    Level::Info,
                    "rime",
                    "slow_key",
                    dur_ms = ms,
                    accepted = result.accepted,
                    preedit_len = result.state.preedit.len(),
                    cand = result.state.candidates.len()
                );
            }
            crate::rt_log!(
                Level::Verbose,
                "rime",
                "process_key",
                dur_ms = ms,
                accepted = result.accepted,
                preedit_len = result.state.preedit.len(),
                cand = result.state.candidates.len()
            );
        }
        result
    }

    fn process_key_result_with_raw(
        &self,
        keycode: u32,
        mask: u32,
    ) -> (KeyProcessResult, Option<std::ops::Range<usize>>) {
        if !key_policy::is_enter_key(keycode) || mask & RIME_RELEASE_MASK != 0 {
            return (self.process_key_result(keycode, mask), None);
        }
        let _rime = rime_api_lock();
        let input = self.raw_input_locked().filter(|input| !input.is_empty());
        let result = self.process_key_result(keycode, mask);
        // Rime's editor can accept Enter by committing the typed code itself.
        let raw = input
            .filter(|input| result.state.committed.as_ref() == Some(input))
            .map(|input| 0..input.len());
        (result, raw)
    }

    /// Pick the `index`-th candidate of the current page through librime's
    /// own API, so that selection does not depend on `menu/select_keys`
    /// being long enough or on the schema's alphabet.
    fn select_candidate_on_page(&self, index: usize) -> ImeState {
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let _rime = rime_api_lock();
        // SAFETY: the librime lock is held; the entry point is optional in
        // older ABIs, so a missing pointer falls back to the select key.
        let handled = unsafe {
            let api = rime_get_api();
            rime_api_member!(api, select_candidate_on_current_page)
                .map(|select| select(self.session.session_id, index))
        };
        if handled.is_none() {
            self.send_select_key(index);
        }
        let state = extract_state_with_commit(self);
        self.remember_committed_user_phrase(&state);
        drop(_rime);
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "select_candidate",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                index = index,
                global = false
            );
        }
        state
    }

    /// Move the highlight without committing, for hover/arrow interactions.
    fn highlight_candidate_on_page(&self, index: usize) -> ImeState {
        let _rime = rime_api_lock();
        // SAFETY: the librime lock is held; the pointer is checked.
        unsafe {
            let api = rime_get_api();
            if let Some(highlight) = rime_api_member!(api, highlight_candidate_on_current_page) {
                highlight(self.session.session_id, index);
            }
        }
        extract_state_with_commit(self)
    }

    /// Whether the `index`-th candidate on the current page is backed by an
    /// entry in one of the active schema's user dictionaries.
    fn candidate_is_user_phrase_on_page(&self, index: usize) -> bool {
        let candidate = {
            let _rime = rime_api_lock();
            let state = extract_state_readonly(self);
            let Some(candidate) = state.candidates.get(index) else {
                return false;
            };
            let Ok(status) = self.session.status() else {
                return false;
            };
            (
                candidate.text.clone(),
                schema_user_dictionary_names_locked(status.schema_id()),
            )
        };
        self.user_dictionary_contains(&candidate.1, &candidate.0)
    }

    /// Forget the `index`-th candidate of the current page, but only after
    /// the active user dictionary confirms that it is a learned phrase.
    fn delete_candidate_on_page_result(&self, index: usize) -> (ImeState, bool) {
        let (before, candidate_text, dictionaries) = {
            let _rime = rime_api_lock();
            let before = extract_state_readonly(self);
            let Some(candidate_text) = before
                .candidates
                .get(index)
                .map(|candidate| candidate.text.clone())
            else {
                return (before, false);
            };
            let Ok(status) = self.session.status() else {
                return (extract_state_readonly(self), false);
            };
            let dictionaries = schema_user_dictionary_names_locked(status.schema_id());
            (before, candidate_text, dictionaries)
        };
        if !self.user_dictionary_contains(&dictionaries, &candidate_text) {
            return (before, false);
        }

        let _rime = rime_api_lock();
        let current = extract_state_readonly(self);
        if current
            .candidates
            .get(index)
            .map(|candidate| candidate.text.as_str())
            != Some(candidate_text.as_str())
        {
            return (current, false);
        }
        // SAFETY: the librime lock is held; the pointer is checked.
        let deleted = unsafe {
            let api = rime_get_api();
            if let Some(delete) = rime_api_member!(api, delete_candidate_on_current_page) {
                delete(self.session.session_id, index) != 0
            } else {
                false
            }
        };
        if deleted {
            PROCESS_RIME.record_word_mutation();
            let mut cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
            if cache.user_data_dir.as_deref() == self.user_data_dir.as_deref() {
                for dictionary in dictionaries {
                    if let Some(words) = cache.entries.get_mut(&dictionary) {
                        words.remove(&candidate_text);
                    }
                }
            }
        }
        (extract_state_with_commit(self), deleted)
    }

    fn select_candidate_global(&self, index: usize) -> ImeState {
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let _rime = rime_api_lock();
        // SAFETY: the librime lock is held; the pointer is checked.
        unsafe {
            let api = rime_get_api();
            if let Some(select_candidate) = rime_api_member!(api, select_candidate) {
                select_candidate(self.session.session_id, index);
            }
        }
        let state = extract_state_with_commit(self);
        self.remember_committed_user_phrase(&state);
        drop(_rime);
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "select_candidate",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                index = index,
                global = true
            );
        }
        state
    }

    fn all_candidates_limited(&self, max_count: usize) -> Vec<Candidate> {
        let _rime = rime_api_lock();
        extract_all_candidates(&self.session, max_count).unwrap_or_default()
    }

    /// Turn a candidate page through librime instead of replaying the
    /// `-`/`=` bindings, which only exist when a schema imports the default
    /// `key_binder` paging preset.
    fn change_page(&self, backward: bool) -> ImeState {
        let _rime = rime_api_lock();
        if !self.change_page_native_locked(backward) {
            let kc = if backward { b'-' as u32 } else { b'=' as u32 };
            self.session.process_key(key_event(kc, 0));
        }
        extract_state_with_commit(self)
    }

    /// Drop the composition without committing anything.
    ///
    /// Kept as the historical name of [`RimeBackend::clear_composition`].
    fn reset(&self) -> ImeState {
        self.clear_composition()
    }

    /// Discard the composition through librime, so that the outcome does
    /// not depend on how a schema bound `Escape`.
    fn clear_composition(&self) -> ImeState {
        self.clear_composition_impl(true)
    }

    /// Commit whatever librime currently holds, the way a frontend has to
    /// finish a composition when the input context goes away.
    fn commit_composition(&self) -> ImeState {
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let _rime = rime_api_lock();
        // SAFETY: the librime lock is held; a missing pointer falls back to
        // handing Return to the schema's editor.
        let handled = unsafe {
            let api = rime_get_api();
            rime_api_member!(api, commit_composition).map(|commit| commit(self.session.session_id))
        };
        if handled.is_none() {
            self.session
                .process_key(key_event(key_policy::XK_RETURN, 0));
        }
        let state = extract_state_with_commit(self);
        drop(_rime);
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "commit",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                committed_len = state.committed.as_ref().map_or(0, String::len)
            );
        }
        state
    }

    /// The raw input string librime is composing from, before any editor or
    /// filter rewrote it for display.
    fn raw_input(&self) -> Option<String> {
        let _rime = rime_api_lock();
        self.raw_input_locked()
    }

    /// Commit the raw input and drop the composition.
    ///
    /// This is the documented fallback for `Return` when the schema's
    /// editor passes the key back: the typed code must reach the client
    /// instead of being thrown away with the composition.
    fn commit_raw_input(&self) -> ImeState {
        self.commit_raw_input_with_raw().0
    }

    fn commit_raw_input_with_raw(&self) -> (ImeState, Option<std::ops::Range<usize>>) {
        let _rime = rime_api_lock();
        let raw = self.raw_input_locked().unwrap_or_default();
        if raw.is_empty() {
            return (extract_state_with_commit(self), None);
        }
        let mut state = self.clear_composition();
        let raw_len = raw.len();
        let pending = state.committed.take();
        let start = pending.as_ref().map_or(0, String::len);
        state.committed = Some(match pending {
            Some(pending) => format!("{pending}{raw}"),
            None => raw,
        });
        (state, Some(start..start + raw_len))
    }

    /// `Return` handling shared by every frontend: librime decides first,
    /// and only when it passes the key while a composition exists does the
    /// raw input get committed (see [`RimeBackend::commit_raw_input`]).
    fn process_enter(&self) -> KeyProcessResult {
        self.process_enter_with_raw().0
    }

    fn process_enter_with_raw(&self) -> (KeyProcessResult, Option<std::ops::Range<usize>>) {
        let _rime = rime_api_lock();
        let composing = !extract_state_readonly(self).preedit.is_empty();
        let (result, raw) = self.process_key_result_with_raw(key_policy::XK_RETURN, 0);
        if result.accepted || !composing {
            return (result, raw);
        }
        let (mut state, mut raw_range) = self.commit_raw_input_with_raw();
        // Whatever librime had already produced still has to reach the
        // client, and it was produced before the raw input.
        if let Some(pending) = result.state.committed {
            if let Some(raw) = raw_range.as_mut() {
                raw.start += pending.len();
                raw.end += pending.len();
            }
            let raw = state.committed.take();
            state.committed = Some(match raw {
                Some(raw) => format!("{pending}{raw}"),
                None => pending,
            });
        }
        (
            KeyProcessResult {
                state,
                accepted: true,
            },
            raw_range,
        )
    }

    fn list_schemas(&self) -> Vec<SchemaInfo> {
        let Some(user_data_dir) = self.user_data_dir.as_deref() else {
            return Vec::new();
        };
        if let Some(dirs) = loaded_runtime()
            .filter(|dirs| dirs.active_package_key.is_some() && dirs.user_data_dir == user_data_dir)
        {
            return resolved_deployed_schemas(&dirs);
        }
        deployed_schemas(user_data_dir)
    }

    fn active_switches(&self) -> Vec<SchemaSwitchSetting> {
        let _rime = rime_api_lock();
        let Ok(status) = self.session.status() else {
            return Vec::new();
        };
        let schema_id = status.schema_id().to_owned();
        if schema_id.is_empty() || schema_id == ".default" {
            return Vec::new();
        }
        let switches = read_schema_switches_locked(&schema_id);
        use crate::english_mode::EnglishBackend as _;
        visible_switch_settings(&schema_id, switches, |name, _| Some(self.get_option(name)))
    }

    fn persist_switch_options(&self, options: &[(String, bool)]) {
        if options.is_empty() {
            return;
        }
        let _rime = rime_api_lock();
        let Ok(status) = self.session.status() else {
            return;
        };
        let schema_id = status.schema_id().to_owned();
        if schema_id.is_empty() || schema_id == ".default" {
            return;
        }
        let request = SchemaSwitchRequest {
            generation: 0,
            schema_id: None,
            options: options.iter().cloned().collect(),
        };
        if let Err(error) = persist_requested_switches_locked(&schema_id, &request) {
            crate::rt_log!(Level::Info, "error", "persist_switch_options", msg = error);
        }
    }

    fn apply_switch_request(
        &self,
        request: &SchemaSwitchRequest,
        reset_only: bool,
    ) -> Result<(), String> {
        let _rime = rime_api_lock();
        let status = self
            .session
            .status()
            .map_err(|error| format!("read switch schema: {error:?}"))?;
        let switches = {
            let mut cached = self.schema_key_policy(status.schema_id());
            cached
                .schema_switches
                .get_or_insert_with(|| read_schema_switches_locked(status.schema_id()))
                .clone()
        };
        for switch in switches {
            if reset_only && !switch.reset.is_some_and(|value| value >= 0) {
                continue;
            }
            if !switch.options.is_empty() {
                if let Some(selected) = switch
                    .options
                    .iter()
                    .position(|name| !name.is_empty() && request.options.get(name) == Some(&true))
                {
                    for (index, name) in switch.options.iter().enumerate() {
                        if !name.is_empty() {
                            set_session_option(&self.session, name, index == selected);
                        }
                    }
                }
                // Never leave a radio group with zero options on when the file
                // names no option of this group as enabled.
                continue;
            }
            if let Some(name) = switch.name.as_deref().filter(|name| !name.is_empty()) {
                if let Some(&enabled) = request.options.get(name) {
                    set_session_option(&self.session, name, enabled);
                }
            }
        }
        if self.forced_private_restore.get().is_some() {
            set_session_option(&self.session, "private_mode", true);
        }
        Ok(())
    }

    fn apply_reset_switch_request(&self, root: &Path) -> Result<(), String> {
        // A schema reset overrides save_options whenever librime loads it.
        self.apply_switch_request(&schema_switch_request::read_at(root)?, true)
    }

    fn is_ascii_mode(&self) -> bool {
        let _rime = rime_api_lock();
        self.session
            .status()
            .map(|s| s.is_ascii_mode)
            .unwrap_or(false)
    }

    fn is_composing(&self) -> bool {
        let _rime = rime_api_lock();
        self.session
            .status()
            .map(|s| s.is_composing)
            .unwrap_or(true)
    }

    fn apply_private_mode(&self, private: bool) {
        let _rime = rime_api_lock();
        if private {
            if self.forced_private_restore.get().is_none() {
                // Flush any previous normal field's pending userdb transaction
                // before entering private mode so keys here cannot alter it.
                let sid = self.session.session_id;
                if LAST_COMMIT_SESSION.load(Ordering::Relaxed) == sid {
                    LAST_COMMIT_SESSION.store(0, Ordering::Relaxed);
                    unsafe {
                        let api = rime_get_api();
                        if let Some(process_key) = rime_api_member!(api, process_key) {
                            process_key(sid, 0xff_ffff, 0);
                        }
                    }
                }
                let prev = get_session_option(&self.session, "private_mode");
                self.forced_private_restore.set(Some(prev));
            }
            // Always enforce private_mode=true while inside a private field so
            // schema switches or switch resets cannot silently drop it.
            if !get_session_option(&self.session, "private_mode") {
                set_session_option(&self.session, "private_mode", true);
            }
        } else if let Some(prev) = self.forced_private_restore.take() {
            set_session_option(&self.session, "private_mode", prev);
        }
    }
}

impl EnglishBackend for RimeBackend {
    /// Read-only snapshot: `RimeGetCommit` consumes the pending commit, so a
    /// query must never call it or the text would never reach the client.
    fn state(&self) -> ImeState {
        let _rime = rime_api_lock();
        extract_state_readonly(self)
    }

    /// Clear preedit without consuming a pending commit during a schema
    /// transition that can still fail and roll back.
    fn discard_composition(&self) {
        self.clear_composition_impl(false);
    }

    fn current_schema(&self) -> Option<SchemaInfo> {
        let _rime = rime_api_lock();
        self.session.status().ok().map(|status| SchemaInfo {
            id: status.schema_id().to_string(),
            name: status.schema_name().to_string(),
        })
    }

    fn schema_switches(&self) -> Vec<SchemaSwitch> {
        let _rime = rime_api_lock();
        let Ok(status) = self.session.status() else {
            return Vec::new();
        };
        read_schema_switches_locked(status.schema_id())
    }

    fn select_schema(&self, schema_id: &str) -> Result<ImeState, String> {
        let _rime = rime_api_lock();
        select_schema_checked(&self.session, schema_id)?;
        if self.forced_private_restore.get().is_some() {
            set_session_option(&self.session, "private_mode", true);
        }
        Ok(extract_state_readonly(self))
    }

    /// Set the session option without reading any state back, so that a
    /// pending commit stays pending (see [`RimeBackend::state`]).
    fn apply_ascii_mode(&self, enabled: bool) {
        let _rime = rime_api_lock();
        set_session_option(&self.session, "ascii_mode", enabled);
    }

    fn set_ascii_mode(&self, enabled: bool) -> ImeState {
        let _rime = rime_api_lock();
        set_session_option(&self.session, "ascii_mode", enabled);
        extract_state_with_commit(self)
    }

    fn get_option(&self, option_name: &str) -> bool {
        let _rime = rime_api_lock();
        get_session_option(&self.session, option_name)
    }

    fn set_option(&self, option_name: &str, enabled: bool) -> ImeState {
        let _rime = rime_api_lock();
        set_session_option(&self.session, option_name, enabled);
        extract_state_readonly(self)
    }
}

pub(super) fn select_schema_checked(
    session: &rime_api::Session,
    schema_id: &str,
) -> Result<(), String> {
    session
        .select_schema(schema_id)
        .map_err(|error| format!("failed to select schema {schema_id}: {error:?}"))?;
    let status = session
        .status()
        .map_err(|error| format!("read schema {schema_id} status: {error:?}"))?;
    if status.is_disabled {
        return Err(format!("schema {schema_id} is disabled after selection"));
    }
    if status.schema_id() != schema_id {
        return Err(format!(
            "selected schema mismatch: expected {schema_id}, got {}",
            status.schema_id()
        ));
    }
    Ok(())
}

fn validate_active_schema(session: &rime_api::Session) -> Result<(), String> {
    let status = session
        .status()
        .map_err(|error| format!("read active schema status: {error:?}"))?;
    if status.is_disabled || status.schema_id().is_empty() {
        return Err("Rime session has no active schema".into());
    }
    Ok(())
}

fn set_session_option(session: &rime_api::Session, option_name: &str, enabled: bool) {
    let Ok(option) = CString::new(option_name) else {
        return;
    };
    unsafe {
        let api = rime_get_api();
        if let Some(set_option) = rime_api_member!(api, set_option) {
            set_option(session.session_id, option.as_ptr(), i32::from(enabled));
        }
    }
}

pub(super) fn get_session_option(session: &rime_api::Session, option_name: &str) -> bool {
    let Ok(option) = CString::new(option_name) else {
        return false;
    };
    get_session_option_cstr(session, &option)
}

fn get_session_option_cstr(session: &rime_api::Session, option: &std::ffi::CStr) -> bool {
    unsafe {
        let api = rime_get_api();
        rime_api_member!(api, get_option)
            .map(|get_option| get_option(session.session_id, option.as_ptr()) != 0)
            .unwrap_or(false)
    }
}
