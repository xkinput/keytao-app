use serde::{Deserialize, Serialize};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex, PoisonError,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PredictionKind {
    Word,
    Phrase,
    Sentence,
    Emoji,
    Correction,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PredictionItem {
    pub text: String,
    pub kind: PredictionKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replace: Option<String>,
    #[serde(
        default,
        rename = "deleteChars",
        skip_serializing_if = "Option::is_none"
    )]
    pub delete_chars: Option<usize>,
    #[serde(
        default,
        rename = "commitText",
        skip_serializing_if = "Option::is_none"
    )]
    pub commit_text: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ComposingSnapshot {
    pub input: String,
    pub candidates: Vec<String>,
    pub preedit: Option<String>,
    pub selected_prefix: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PredictionRequest {
    pub context: String,
    pub composing: Option<ComposingSnapshot>,
    pub habits: Vec<String>,
}

#[derive(Default)]
struct CancelInner {
    cancelled: AtomicBool,
    callback: Mutex<Option<Box<dyn FnOnce() + Send>>>,
}

/// Cooperative cancellation handle for an in-flight prediction request.
///
/// Triggered immediately when newer input, context clear, or provider
/// replacement supersedes the request so HTTP clients can abort the connection
/// before the server charges quota or finishes upstream LLM work.
#[derive(Clone, Default)]
pub struct PredictionCancel {
    inner: Arc<CancelInner>,
}

impl PredictionCancel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_cancelled(&self) -> bool {
        self.inner.cancelled.load(Ordering::Acquire)
    }

    pub fn cancel(&self) {
        self.inner.cancelled.store(true, Ordering::Release);
        let callback = self
            .inner
            .callback
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(callback) = callback {
            callback();
        }
    }

    pub fn on_cancel(&self, callback: impl FnOnce() + Send + 'static) {
        let mut slot = self
            .inner
            .callback
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if self.inner.cancelled.load(Ordering::Acquire) {
            drop(slot);
            callback();
        } else {
            *slot = Some(Box::new(callback));
        }
    }

    fn ptr_eq(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.inner, &other.inner)
    }
}

/// Privacy-preserving, count-only input & AI adoption metrics delta.
/// Contains strictly non-negative integer counters — never any word/phrase text.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InputMetricsDelta {
    pub word_commits: u64,
    pub space_word_commits: u64,
    pub tab_word_commits: u64,
    pub ai_shown_count: u64,
    pub ai_accepted_count: u64,
    pub ai_accepted_tab_count: u64,
    pub ai_accepted_space_count: u64,
    pub ai_accepted_other_count: u64,
    pub ai_correction_shown_count: u64,
    pub ai_correction_accepted_count: u64,
}

impl InputMetricsDelta {
    pub fn is_empty(&self) -> bool {
        self.word_commits == 0
            && self.space_word_commits == 0
            && self.tab_word_commits == 0
            && self.ai_shown_count == 0
            && self.ai_accepted_count == 0
            && self.ai_accepted_tab_count == 0
            && self.ai_accepted_space_count == 0
            && self.ai_accepted_other_count == 0
            && self.ai_correction_shown_count == 0
            && self.ai_correction_accepted_count == 0
    }

    pub fn add_assign(&mut self, other: Self) {
        self.word_commits = self.word_commits.saturating_add(other.word_commits);
        self.space_word_commits = self
            .space_word_commits
            .saturating_add(other.space_word_commits);
        self.tab_word_commits = self.tab_word_commits.saturating_add(other.tab_word_commits);
        self.ai_shown_count = self.ai_shown_count.saturating_add(other.ai_shown_count);
        self.ai_accepted_count = self
            .ai_accepted_count
            .saturating_add(other.ai_accepted_count);
        self.ai_accepted_tab_count = self
            .ai_accepted_tab_count
            .saturating_add(other.ai_accepted_tab_count);
        self.ai_accepted_space_count = self
            .ai_accepted_space_count
            .saturating_add(other.ai_accepted_space_count);
        self.ai_accepted_other_count = self
            .ai_accepted_other_count
            .saturating_add(other.ai_accepted_other_count);
        self.ai_correction_shown_count = self
            .ai_correction_shown_count
            .saturating_add(other.ai_correction_shown_count);
        self.ai_correction_accepted_count = self
            .ai_correction_accepted_count
            .saturating_add(other.ai_correction_accepted_count);
    }

    pub fn total_events(&self) -> u64 {
        self.word_commits
            .saturating_add(self.ai_shown_count)
            .saturating_add(self.ai_accepted_count)
    }
}

/// Blocking; core calls it on its own background thread with no engine/Rime lock held.
/// The provider enforces its own network timeout.
pub trait PredictionProvider: Send + Sync {
    /// Whether this provider currently has credentials/config needed to send requests.
    /// Returning `false` skips showing the loading state and avoids no-op requests.
    fn can_predict(&self) -> bool {
        true
    }

    fn predict(&self, request: &PredictionRequest) -> Result<Vec<PredictionItem>, String>;

    fn predict_cancellable(
        &self,
        request: &PredictionRequest,
        cancel: &PredictionCancel,
    ) -> Result<Vec<PredictionItem>, String> {
        if cancel.is_cancelled() {
            return Ok(Vec::new());
        }
        self.predict(request)
    }

    /// Records privacy-safe, count-only input/AI adoption metrics (no word text).
    /// Must be non-blocking on the key path.
    fn record_metrics(&self, _delta: InputMetricsDelta) {}
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PredictionTrigger {
    Auto,
    Space,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PredictionSettings {
    pub enabled: bool,
    pub composing: bool,
    pub trigger: PredictionTrigger,
    pub delay_ms: u32,
    pub digit_select: bool,
    pub context_chars: u32,
}

impl Default for PredictionSettings {
    fn default() -> Self {
        Self {
            enabled: false,
            composing: true,
            trigger: PredictionTrigger::Auto,
            delay_ms: 650,
            digit_select: false,
            context_chars: 48,
        }
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) use runtime::{
    base_overlay_state, build_habit_overlay, is_inline_english_composing, ComposingOverlay,
    Context, LoadingState, PredictionRuntime, RequestKind,
};

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
mod runtime {
    use super::{
        ComposingSnapshot, InputMetricsDelta, PredictionCancel, PredictionItem, PredictionKind,
        PredictionProvider, PredictionRequest, PredictionSettings,
    };
    use crate::{
        english_mode,
        input_habits::{
            self, HabitChain, HabitStore, InputHabitsSettings, LookupContext, PendingHabitLearn,
            MAX_FLUSH_INTERVAL, MAX_SUGGESTIONS, PAUSE_FLUSH_DELAY,
        },
        lock_ignore_poison, Candidate, ImeState, PendingRuntimeInput, PredictionSource,
    };
    use std::{
        collections::{HashSet, VecDeque},
        panic::{catch_unwind, AssertUnwindSafe},
        path::{Path, PathBuf},
        sync::{
            atomic::{AtomicBool, AtomicU64, Ordering},
            Arc, Condvar, Mutex, PoisonError, Weak,
        },
        thread,
        time::{Duration, Instant},
    };

    const HISTORY_CHARS: usize = 64;
    const MAX_ITEMS: usize = 8;
    const MAX_COMPOSING_ITEMS: usize = 3;

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    enum TypingPace {
        Paused,
        Steady,
        Fast,
    }

    pub(crate) enum RequestKind {
        PostCommit,
        Composing,
        CandidateNavigation,
    }

    fn effective_delay_ms(base_delay_ms: u32, kind: RequestKind, pace: TypingPace) -> u32 {
        if base_delay_ms < 50 {
            return base_delay_ms;
        }
        match kind {
            RequestKind::PostCommit => match pace {
                TypingPace::Fast => base_delay_ms.saturating_add(450).clamp(1000, 2000),
                TypingPace::Steady => base_delay_ms.saturating_add(200).clamp(800, 2000),
                TypingPace::Paused => base_delay_ms,
            },
            RequestKind::Composing => match pace {
                TypingPace::Fast => base_delay_ms.saturating_add(500).clamp(1100, 2000),
                TypingPace::Steady => base_delay_ms.saturating_add(250).clamp(850, 2000),
                TypingPace::Paused => base_delay_ms.max(700),
            },
            RequestKind::CandidateNavigation => base_delay_ms.min(350),
        }
    }

    pub(crate) fn is_inline_english_composing(preedit: &str) -> bool {
        if !(3..=32).contains(&preedit.len()) {
            return false;
        }
        let first = preedit.as_bytes()[0];
        (first.is_ascii_alphabetic() || matches!(first, b';' | b'\''))
            && preedit.bytes().filter(u8::is_ascii_alphabetic).count() >= 3
            && preedit.bytes().skip(1).all(|byte| {
                byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'+' | b'-')
            })
    }

    impl ImeState {
        pub(crate) fn can_request_composing(&self) -> bool {
            // A list shown after a commit is no composition: phones attach own words to the
            // commit itself, and the AI request for the next word must still go out.
            !self.prediction
                && self.page == 0
                && self.schema_id != ".default"
                && !self.is_package_switcher()
                && (!self.candidates.is_empty()
                    || (!self.ascii_mode && is_inline_english_composing(&self.preedit)))
        }

        pub(crate) fn composing_snapshot(&self, input: String) -> Option<ComposingSnapshot> {
            if input.is_empty() || input.chars().nth(64).is_some() {
                return None;
            }
            let mut candidates = Vec::new();
            let native = &self.candidates[..self.cloud_start.unwrap_or(self.candidates.len())];
            if native.is_empty() && is_inline_english_composing(&input) {
                candidates.push(input[..input.len().min(32)].to_owned());
            }
            for candidate in native
                .get(self.highlighted_candidate_index)
                .into_iter()
                .chain(native)
            {
                if candidate.text.chars().nth(32).is_none() && !candidates.contains(&candidate.text)
                {
                    candidates.push(candidate.text.clone());
                    if candidates.len() == 5 {
                        break;
                    }
                }
            }
            if candidates.is_empty() {
                return None;
            }
            let top = candidates[0].as_str();
            let commit_preview = self.commit_preview.trim();
            let selected_prefix = if !commit_preview.is_empty() {
                commit_preview
                    .strip_suffix(top)
                    .map(str::trim)
                    .filter(|prefix| !prefix.is_empty() && prefix.chars().nth(48).is_none())
                    .map(str::to_owned)
            } else if self.sel_start > 0 {
                let raw_prefix: String = self.preedit.chars().take(self.sel_start).collect();
                let trimmed = raw_prefix.trim();
                (!trimmed.is_empty()
                    && trimmed.chars().nth(48).is_none()
                    && trimmed.chars().any(|ch| !ch.is_ascii()))
                .then(|| trimmed.to_owned())
            } else {
                None
            };
            let preedit = if !commit_preview.is_empty()
                && commit_preview.chars().nth(64).is_none()
                && (commit_preview != top || selected_prefix.is_some())
            {
                Some(commit_preview.to_owned())
            } else if let Some(prefix) = selected_prefix.as_deref() {
                let combined = format!("{prefix}{top}");
                (combined.chars().nth(64).is_none()).then_some(combined)
            } else {
                None
            };
            Some(ComposingSnapshot {
                input,
                candidates,
                preedit,
                selected_prefix,
            })
        }
    }

    impl PredictionSettings {
        pub(crate) fn read(root: &Path) -> Self {
            let settings: Option<Self> =
                crate::runtime_dirs::read_regular_file(&root.join(english_mode::SETTINGS_FILE))
                    .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
                    .and_then(|mut value| {
                        let settings = value.get_mut("cloudPrediction")?;
                        settings.is_object().then_some(())?;
                        serde_json::from_value(settings.take()).ok()
                    });
            let mut settings = settings.unwrap_or_default();
            settings.delay_ms = settings.delay_ms.min(2000);
            settings.context_chars = settings.context_chars.clamp(4, HISTORY_CHARS as u32);
            settings
        }
    }

    #[derive(Clone)]
    pub(crate) enum LoadingState {
        PostCommit,
        Composing(String),
    }

    pub(crate) struct Context {
        pub(crate) settings: PredictionSettings,
        pub(crate) habits_settings: InputHabitsSettings,
        pub(crate) generation: u64,
        pub(crate) active_entries: usize,
        pub(crate) armed: Option<ImeState>,
        pub(crate) overlay: Option<ImeState>,
        pub(crate) composing: Option<ComposingOverlay>,
        pub(crate) loading: Option<LoadingState>,
        pub(crate) navigated_native_candidates: bool,
        pub(crate) habit_chain: HabitChain,
        pub(crate) habit_context: Option<LookupContext>,
        pub(crate) active_habits: Vec<String>,
        pub(crate) ai_candidate_texts: HashSet<String>,
        pub(crate) forgotten_texts: Vec<String>,
        pub(crate) overlay_in_use: bool,
        pub(crate) selection_explicit: bool,
        pub(crate) ai_swapped: bool,
        pub(crate) instant_habits: bool,
        history: VecDeque<char>,
        recent_input: VecDeque<Instant>,
    }

    impl Default for Context {
        fn default() -> Self {
            Self {
                settings: PredictionSettings::default(),
                habits_settings: InputHabitsSettings::default(),
                generation: 0,
                active_entries: 0,
                armed: None,
                overlay: None,
                composing: None,
                loading: None,
                navigated_native_candidates: false,
                habit_chain: HabitChain::default(),
                habit_context: None,
                active_habits: Vec::new(),
                ai_candidate_texts: HashSet::new(),
                forgotten_texts: Vec::new(),
                overlay_in_use: false,
                selection_explicit: false,
                ai_swapped: false,
                instant_habits: cfg!(any(target_os = "android", target_os = "ios")),
                history: VecDeque::new(),
                recent_input: VecDeque::new(),
            }
        }
    }

    pub(crate) struct ComposingOverlay {
        pub(crate) input: String,
        pub(crate) state: ImeState,
    }

    impl ComposingOverlay {
        pub(crate) fn candidates_for(&self, state: &ImeState) -> Option<&[Candidate]> {
            let start = self.state.cloud_start?;
            let (native, cloud) = self.state.candidates.split_at(start);
            // Keep the published cloud indices and select keys aligned with the live page.
            (state.can_request_composing()
                && (native.is_empty() || state.select_keys == self.state.select_keys)
                && state
                    .candidates
                    .iter()
                    .map(|candidate| &candidate.text)
                    .eq(native.iter().map(|candidate| &candidate.text)))
            .then_some(cloud)
        }

        pub(crate) fn append_to(&self, state: &mut ImeState, candidates: &[Candidate]) {
            state.cloud_start = self.state.cloud_start;
            state.candidates.extend_from_slice(candidates);
            state.cloud_focused = self.state.cloud_focused;
            if state.cloud_start == Some(0) {
                state.page_size = self.state.page_size;
                state.select_keys.clone_from(&self.state.select_keys);
            }
            if state.cloud_focused {
                state.highlighted_candidate_index = self.state.highlighted_candidate_index;
            }
        }
    }

    impl Context {
        pub(crate) fn has_visible_ui(&self) -> bool {
            self.overlay.is_some() || self.loading.is_some()
        }

        pub(crate) fn has_post_commit_ui(&self) -> bool {
            self.overlay.is_some() || matches!(self.loading, Some(LoadingState::PostCommit))
        }

        pub(crate) fn advance(&mut self) -> u64 {
            self.composing = None;
            self.loading = None;
            self.overlay_in_use = false;
            self.selection_explicit = false;
            self.ai_swapped = false;
            self.active_habits.clear();
            self.forgotten_texts.clear();
            self.habit_context = None;
            self.generation = self.generation.wrapping_add(1);
            self.generation
        }

        pub(crate) fn clear(&mut self) {
            self.advance();
            self.ai_candidate_texts.clear();
            self.history.clear();
            self.recent_input.clear();
            self.navigated_native_candidates = false;
            self.armed = None;
            self.overlay = None;
        }

        pub(crate) fn record_input(&mut self, now: Instant) {
            if self.recent_input.len() == 6 {
                self.recent_input.pop_front();
            }
            self.recent_input.push_back(now);
        }

        fn typing_pace(&self, now: Instant) -> TypingPace {
            let recent_4_in_1300 = self.recent_input.iter().rev().nth(3).is_some_and(|fourth| {
                now.saturating_duration_since(*fourth) <= Duration::from_millis(1300)
            });
            let recent_3_in_850 = self.recent_input.iter().rev().nth(2).is_some_and(|third| {
                now.saturating_duration_since(*third) <= Duration::from_millis(850)
            });
            let rapid_burst = self.recent_input.back().zip(self.recent_input.iter().rev().nth(1))
                .is_some_and(|(latest, prev)| {
                    now.saturating_duration_since(*latest) <= Duration::from_millis(450)
                        && latest.saturating_duration_since(*prev) <= Duration::from_millis(320)
                });
            if recent_4_in_1300 || recent_3_in_850 || rapid_burst {
                return TypingPace::Fast;
            }
            if self.recent_input.iter().rev().nth(1).is_some_and(|second| {
                now.saturating_duration_since(*second) <= Duration::from_millis(1600)
            }) {
                return TypingPace::Steady;
            }
            TypingPace::Paused
        }

        pub(crate) fn delay_ms(&self, kind: RequestKind) -> u32 {
            effective_delay_ms(
                self.settings.delay_ms,
                kind,
                self.typing_pace(Instant::now()),
            )
        }

        pub(crate) fn record(&mut self, text: &str) {
            let start = text
                .char_indices()
                .rev()
                .nth(HISTORY_CHARS - 1)
                .map_or(0, |(index, _)| index);
            for ch in text[start..].chars() {
                if self.history.len() == HISTORY_CHARS {
                    self.history.pop_front();
                }
                self.history.push_back(ch);
            }
        }

        pub(crate) fn remove_tail(&mut self, tail: &str, count: usize) -> bool {
            if tail.chars().count() != count
                || !self
                    .history
                    .iter()
                    .rev()
                    .take(count)
                    .copied()
                    .eq(tail.chars().rev())
            {
                return false;
            }
            self.history.truncate(self.history.len() - count);
            true
        }

        fn text(&self) -> String {
            let skip = self
                .history
                .len()
                .saturating_sub(self.settings.context_chars as usize);
            self.history.iter().skip(skip).collect()
        }
    }

    #[derive(Default)]
    pub(crate) struct PredictionRuntime {
        worker: Arc<Worker>,
    }

    pub(crate) fn base_overlay_state(state: &ImeState) -> ImeState {
        ImeState {
            ascii_mode: state.ascii_mode,
            chord_composer: state.chord_composer,
            schema_shortcuts: state.schema_shortcuts.clone(),
            ai_shortcuts: state.ai_shortcuts.clone(),
            ai_bindings: state.ai_bindings.clone(),
            voice_shortcut: state.voice_shortcut,
            modifier_taps: state.modifier_taps.clone(),
            schema_id: state.schema_id.clone(),
            schema_name: state.schema_name.clone(),
            ..ImeState::empty()
        }
    }

    /// Normalize candidate text for AI + habit merge deduplication and
    /// forgotten-item matching (M12): strip trailing punctuation and all whitespace.
    pub(crate) fn normalize_for_merge_dedup(text: &str) -> String {
        let trimmed = text.trim_end_matches(|ch: char| {
            ch.is_whitespace() || input_habits::is_punctuation_char(ch)
        });
        trimmed.chars().filter(|ch| !ch.is_whitespace()).collect()
    }

    fn merge_texts_equivalent(a: &str, b: &str) -> bool {
        if a == b {
            return true;
        }
        let na = normalize_for_merge_dedup(a);
        let nb = normalize_for_merge_dedup(b);
        !na.is_empty() && na == nb
    }

    pub(crate) fn build_habit_overlay(mut state: ImeState, habits: &[String]) -> ImeState {
        state.candidates = habits
            .iter()
            .take(MAX_SUGGESTIONS)
            .map(|text| Candidate {
                text: text.clone(),
                comment: None,
                ..Candidate::default()
            })
            .collect();
        state.page_size = state.candidates.len();
        state.page = 0;
        state.is_last_page = true;
        state.prediction = true;
        state.prediction_source = Some(PredictionSource::Habit);
        state.prediction_loading = false;
        state.cloud_focused = true;
        state.highlighted_candidate_index = 0;
        state.select_keys = Some("123456789"[..state.page_size.min(9)].into());
        state
    }

    impl PredictionRuntime {
        pub(crate) fn for_root(root: Option<PathBuf>, habits_enabled: bool) -> Self {
            let runtime = Self::default();
            runtime.worker.habits_enabled.store(habits_enabled, Ordering::Release);
            if let Some(root) = root {
                runtime.set_habits_root(root);
            }
            runtime
        }

        pub(crate) fn set_habits_root(&self, root: PathBuf) {
            let enabled = self.worker.habits_enabled.load(Ordering::Acquire);
            let changed = {
                let mut input = lock_ignore_poison(&self.worker.input);
                if input.root.as_ref() == Some(&root) {
                    return;
                }
                input.root = Some(root);
                if enabled {
                    input.needs_load = true;
                    Self::ensure_worker_started(&self.worker, &mut input);
                } else {
                    input.needs_load = false;
                }
                true
            };
            if changed {
                let old = lock_ignore_poison(&self.worker.habits).reset_for_new_root();
                drop(old);
                if enabled {
                    self.worker.ready.notify_one();
                }
            }
        }

        pub(crate) fn set_habits_enabled(&self, enabled: bool) {
            let prev = self.worker.habits_enabled.swap(enabled, Ordering::AcqRel);
            if enabled && !prev {
                let loaded = lock_ignore_poison(&self.worker.habits).is_loaded();
                if !loaded {
                    let mut input = lock_ignore_poison(&self.worker.input);
                    if input.root.is_some() && !input.shutdown {
                        input.needs_load = true;
                        if Self::ensure_worker_started(&self.worker, &mut input) {
                            self.worker.ready.notify_one();
                        }
                    }
                }
            }
        }

        pub(crate) fn habits_root(&self) -> Option<PathBuf> {
            lock_ignore_poison(&self.worker.input).root.clone()
        }

        pub(crate) fn clear_seq(&self) -> u64 {
            self.worker.clear_seq.load(Ordering::Acquire)
        }

        fn ensure_worker_started(worker: &Arc<Worker>, input: &mut WorkerInput) -> bool {
            if input.started {
                return true;
            }
            let worker_clone = Arc::clone(worker);
            if thread::Builder::new()
                .name("keytao-prediction".into())
                .spawn(move || worker_clone.run())
                .is_err()
            {
                return false;
            }
            input.started = true;
            true
        }

        pub(crate) fn set_provider(&self, provider: Option<Arc<dyn PredictionProvider>>) {
            let (previous, cancelled) = {
                let mut input = lock_ignore_poison(&self.worker.input);
                input.provider_generation = input.provider_generation.wrapping_add(1);
                input.request = None;
                let cancelled = input.in_flight.take().map(|(_, _, cancel)| cancel);
                (std::mem::replace(&mut input.provider, provider), cancelled)
            };
            if let Some(cancel) = cancelled {
                cancel.cancel();
            }
            self.worker.ready.notify_one();
            drop(previous);
        }

        pub(crate) fn has_provider(&self) -> bool {
            lock_ignore_poison(&self.worker.input).provider.is_some()
        }

        pub(crate) fn record_metrics(&self, delta: InputMetricsDelta) {
            if delta.is_empty() {
                return;
            }
            let provider = lock_ignore_poison(&self.worker.input).provider.clone();
            if let Some(provider) = provider {
                let _ = catch_unwind(AssertUnwindSafe(|| provider.record_metrics(delta)));
            }
        }

        pub(crate) fn learn_pending_habit(&self, pending: PendingHabitLearn) {
            if pending.clear_seq != 0
                && pending.clear_seq != self.worker.clear_seq.load(Ordering::Acquire)
            {
                return;
            }
            let learned = {
                let mut store = lock_ignore_poison(&self.worker.habits);
                store.learn_pending(pending)
            };
            if learned {
                self.schedule_habit_flush(false);
            }
        }

        pub(crate) fn suggest_habits_now(&self, ctx: &LookupContext) -> Vec<String> {
            let now = input_habits::unix_now_secs();
            lock_ignore_poison(&self.worker.habits).suggest(ctx, now)
        }

        pub(crate) fn forget_habit(&self, ctx: &LookupContext, text: &str) -> bool {
            let now = input_habits::unix_now_secs();
            let removed = lock_ignore_poison(&self.worker.habits).forget_suggestion(ctx, text, now);
            if removed {
                self.schedule_habit_flush(true);
            }
            removed
        }

        pub(crate) fn habits_pair_count(&self) -> usize {
            lock_ignore_poison(&self.worker.habits).pair_count()
        }

        pub(crate) fn clear_habits(&self) -> Result<(), String> {
            self.worker.clear_seq.fetch_add(1, Ordering::AcqRel);
            let root = lock_ignore_poison(&self.worker.input).root.clone();
            if let Some(root) = &root {
                let _io = lock_ignore_poison(&self.worker.habits_io);
                HabitStore::clear_on_disk(root)?;
                let cursor = lock_ignore_poison(&self.worker.habits).cursor();
                let now = input_habits::unix_now_secs();
                let sync = HabitStore::read_disk_sync(root, cursor, now);
                let old = {
                    let mut store = lock_ignore_poison(&self.worker.habits);
                    store.clear_in_memory();
                    let (old, _) = store.apply_disk_sync(sync, now);
                    old
                };
                drop(old);
            } else {
                lock_ignore_poison(&self.worker.habits).clear_in_memory();
            }
            Ok(())
        }

        /// Clear in-memory habits after another in-process caller already cleared disk.
        pub(crate) fn apply_external_clear_in_process(&self) {
            self.worker.clear_seq.fetch_add(1, Ordering::AcqRel);
            let root = lock_ignore_poison(&self.worker.input).root.clone();
            if let Some(root) = &root {
                let _io = lock_ignore_poison(&self.worker.habits_io);
                let cursor = lock_ignore_poison(&self.worker.habits).cursor();
                let now = input_habits::unix_now_secs();
                let sync = HabitStore::read_disk_sync(&root, cursor, now);
                let old = {
                    let mut store = lock_ignore_poison(&self.worker.habits);
                    store.clear_in_memory();
                    let (old, _) = store.apply_disk_sync(sync, now);
                    old
                };
                drop(old);
            } else {
                lock_ignore_poison(&self.worker.habits).clear_in_memory();
            }
        }

        /// Synchronously compare the in-memory store with the file on disk
        /// (called off the key path on field focus / keyboard show).
        /// Skips disk I/O completely when `inputHabits.enabled` is false (R2).
        /// Returns `true` if an external clear or file deletion was observed.
        pub(crate) fn sync_habits_now(&self) -> bool {
            if !self.worker.habits_enabled.load(Ordering::Acquire) {
                return false;
            }
            self.worker.sync_habits_from_disk()
        }

        pub(crate) fn schedule_habit_flush(&self, immediate: bool) {
            let mut input = lock_ignore_poison(&self.worker.input);
            if input.root.is_none() || input.shutdown {
                return;
            }
            let now = Instant::now();
            let dirty_since = *input.dirty_since.get_or_insert(now);
            let target = if immediate {
                now
            } else {
                (now + PAUSE_FLUSH_DELAY).min(dirty_since + MAX_FLUSH_INTERVAL)
            };
            input.flush_at = Some(match input.flush_at {
                Some(existing) if immediate => existing.min(target),
                Some(existing) => existing.min(dirty_since + MAX_FLUSH_INTERVAL).max(target.min(dirty_since + MAX_FLUSH_INTERVAL)),
                None => target,
            });
            if Self::ensure_worker_started(&self.worker, &mut input) {
                self.worker.ready.notify_one();
            }
        }

        /// Synchronously flush pending habit writes (used in tests or clean shutdown).
        pub(crate) fn flush_habits_now(&self) {
            self.worker.flush_habits_blocking();
        }

        pub(crate) fn schedule_habit_overlay(
            &self,
            pending: &Arc<Mutex<PendingRuntimeInput>>,
            context: &Context,
            state: &ImeState,
            lookup: LookupContext,
            delay_ms: u64,
        ) {
            let mut input = lock_ignore_poison(&self.worker.input);
            if input.shutdown || !Self::ensure_worker_started(&self.worker, &mut input) {
                return;
            }
            input.habit_job = Some(HabitJob {
                pending: Arc::downgrade(pending),
                generation: context.generation,
                ready_at: Instant::now() + Duration::from_millis(delay_ms),
                base_state: base_overlay_state(state),
                lookup,
            });
            self.worker.ready.notify_one();
        }

        pub(crate) fn has_active_or_queued_request(&self) -> bool {
            let input = lock_ignore_poison(&self.worker.input);
            input.in_flight.is_some() || input.request.is_some()
        }

        pub(crate) fn cancel_queued(&self, pending: &Arc<Mutex<PendingRuntimeInput>>) {
            let target = Arc::downgrade(pending);
            let cancelled = {
                let mut input = lock_ignore_poison(&self.worker.input);
                let mut notify = false;
                if input
                    .request
                    .as_ref()
                    .is_some_and(|request| request.pending.ptr_eq(&target))
                {
                    input.request = None;
                    notify = true;
                }
                if input
                    .habit_job
                    .as_ref()
                    .is_some_and(|job| job.pending.ptr_eq(&target))
                {
                    input.habit_job = None;
                    notify = true;
                }
                if notify {
                    self.worker.ready.notify_one();
                }
                if input
                    .in_flight
                    .as_ref()
                    .is_some_and(|(active, _, _)| active.ptr_eq(&target))
                {
                    input.in_flight.take().map(|(_, _, cancel)| cancel)
                } else {
                    None
                }
            };
            if let Some(cancel) = cancelled {
                cancel.cancel();
            }
        }

        pub(crate) fn cancel_all(&self) {
            let cancelled = {
                let mut input = lock_ignore_poison(&self.worker.input);
                input.request = None;
                input.habit_job = None;
                self.worker.ready.notify_one();
                input.in_flight.take().map(|(_, _, cancel)| cancel)
            };
            if let Some(cancel) = cancelled {
                cancel.cancel();
            }
        }

        pub(crate) fn request(
            &self,
            pending: &Arc<Mutex<PendingRuntimeInput>>,
            context: &Context,
            state: &ImeState,
            delay_ms: u32,
        ) {
            if !context.settings.enabled
                || context.history.is_empty()
                || !state.preedit.is_empty()
                || (!state.candidates.is_empty() && !state.prediction)
            {
                return;
            }
            let mut base = base_overlay_state(state);
            base.cloud_focused = true;
            self.enqueue(
                pending,
                context,
                delay_ms,
                Target::PostCommit(base),
            );
        }

        pub(crate) fn request_composing(
            &self,
            pending: &Arc<Mutex<PendingRuntimeInput>>,
            context: &Context,
            state: ImeState,
            snapshot: ComposingSnapshot,
            kind: RequestKind,
        ) {
            self.enqueue(
                pending,
                context,
                context.delay_ms(kind),
                Target::Composing(state, snapshot),
            );
        }

        fn enqueue(
            &self,
            pending: &Arc<Mutex<PendingRuntimeInput>>,
            context: &Context,
            delay_ms: u32,
            target: Target,
        ) {
            let cancelled = {
                let mut input = lock_ignore_poison(&self.worker.input);
                if input.provider.is_none() || input.shutdown {
                    return;
                }
                if !Self::ensure_worker_started(&self.worker, &mut input) {
                    return;
                }
                let target_pending = Arc::downgrade(pending);
                let cancelled = if input.in_flight.as_ref().is_some_and(|(active, gen, _)| {
                    !active.ptr_eq(&target_pending) || *gen != context.generation
                }) {
                    input.in_flight.take().map(|(_, _, cancel)| cancel)
                } else {
                    None
                };
                input.request = Some(Request {
                    pending: target_pending,
                    generation: context.generation,
                    provider_generation: input.provider_generation,
                    ready_at: Instant::now() + Duration::from_millis(u64::from(delay_ms)),
                    target,
                });
                self.worker.ready.notify_one();
                cancelled
            };
            if let Some(cancel) = cancelled {
                cancel.cancel();
            }
        }
    }

    impl Drop for PredictionRuntime {
        fn drop(&mut self) {
            let cancelled = {
                let mut input = lock_ignore_poison(&self.worker.input);
                input.shutdown = true;
                input.request = None;
                input.habit_job = None;
                let cancelled = input.in_flight.take().map(|(_, _, cancel)| cancel);
                self.worker.ready.notify_one();
                cancelled
            };
            if let Some(cancel) = cancelled {
                cancel.cancel();
            }
            self.worker.flush_habits_blocking();
        }
    }

    struct HabitJob {
        pending: Weak<Mutex<PendingRuntimeInput>>,
        generation: u64,
        ready_at: Instant,
        base_state: ImeState,
        lookup: LookupContext,
    }

    struct Request {
        pending: Weak<Mutex<PendingRuntimeInput>>,
        generation: u64,
        provider_generation: u64,
        ready_at: Instant,
        target: Target,
    }

    enum Target {
        PostCommit(ImeState),
        Composing(ImeState, ComposingSnapshot),
    }

    impl Request {
        fn context_text(&self, worker: &Worker) -> Option<String> {
            let pending = self.pending.upgrade()?;
            let pending = lock_ignore_poison(&pending);
            let context = &pending.prediction;
            (context.generation == self.generation
                && worker.current_provider(self.provider_generation))
            .then(|| context.text())
        }
    }

    #[derive(Default)]
    struct WorkerInput {
        provider: Option<Arc<dyn PredictionProvider>>,
        provider_generation: u64,
        request: Option<Request>,
        habit_job: Option<HabitJob>,
        in_flight: Option<(Weak<Mutex<PendingRuntimeInput>>, u64, PredictionCancel)>,
        root: Option<PathBuf>,
        needs_load: bool,
        needs_sync: bool,
        dirty_since: Option<Instant>,
        flush_at: Option<Instant>,
        started: bool,
        shutdown: bool,
    }

    struct Worker {
        input: Mutex<WorkerInput>,
        ready: Condvar,
        habits: Mutex<HabitStore>,
        habits_io: Mutex<()>,
        clear_seq: AtomicU64,
        habits_enabled: AtomicBool,
    }

    impl Default for Worker {
        fn default() -> Self {
            Self {
                input: Mutex::default(),
                ready: Condvar::new(),
                habits: Mutex::default(),
                habits_io: Mutex::new(()),
                clear_seq: AtomicU64::new(1),
                habits_enabled: AtomicBool::new(true),
            }
        }
    }

    enum WorkerTask {
        SyncDisk,
        PublishHabits(HabitJob),
        Predict {
            request: Request,
            provider: Arc<dyn PredictionProvider>,
            cancel: PredictionCancel,
            paired_habits: Option<HabitJob>,
        },
        FlushHabits,
    }

    impl Worker {
        fn next_task(&self) -> Option<WorkerTask> {
            let mut input = lock_ignore_poison(&self.input);
            while !input.shutdown {
                if input.needs_load || input.needs_sync {
                    input.needs_load = false;
                    input.needs_sync = false;
                    return Some(WorkerTask::SyncDisk);
                }

                let now = Instant::now();

                // 1. Due habit overlay job.
                if input
                    .habit_job
                    .as_ref()
                    .is_some_and(|job| job.ready_at <= now)
                {
                    if let Some(job) = input.habit_job.take() {
                        return Some(WorkerTask::PublishHabits(job));
                    }
                }

                // 2. Due AI prediction request.
                if input
                    .request
                    .as_ref()
                    .is_some_and(|req| req.ready_at <= now)
                {
                    if let Some(provider) = input.provider.as_ref().map(Arc::clone) {
                        if let Some(request) = input.request.take() {
                            // If a habit job for this exact commit hasn't fired yet
                            // (e.g. ai_delay < 400ms), publish habits first before calling AI.
                            let paired_habits = if input.habit_job.as_ref().is_some_and(|job| {
                                job.generation == request.generation
                                    && job.pending.ptr_eq(&request.pending)
                            }) {
                                input.habit_job.take()
                            } else {
                                None
                            };
                            let cancel = PredictionCancel::new();
                            input.in_flight = Some((
                                request.pending.clone(),
                                request.generation,
                                cancel.clone(),
                            ));
                            return Some(WorkerTask::Predict {
                                request,
                                provider,
                                cancel,
                                paired_habits,
                            });
                        }
                    } else {
                        input.request = None;
                    }
                }

                // 3. Due habit flush.
                if input.flush_at.is_some_and(|at| at <= now) {
                    input.flush_at = None;
                    input.dirty_since = None;
                    return Some(WorkerTask::FlushHabits);
                }

                // Sleep until earliest deadline or wakeup.
                let mut earliest: Option<Instant> = None;
                let mut consider = |t: Instant| {
                    earliest = Some(earliest.map_or(t, |cur| cur.min(t)));
                };
                if let Some(job) = &input.habit_job {
                    consider(job.ready_at);
                }
                if let Some(req) = &input.request {
                    consider(req.ready_at);
                }
                if let Some(at) = input.flush_at {
                    consider(at);
                }

                if let Some(deadline) = earliest {
                    let remaining = deadline.saturating_duration_since(now);
                    (input, _) = self
                        .ready
                        .wait_timeout(input, remaining)
                        .unwrap_or_else(PoisonError::into_inner);
                } else {
                    input = self
                        .ready
                        .wait(input)
                        .unwrap_or_else(PoisonError::into_inner);
                }
            }
            None
        }

        fn sync_habits_from_disk(&self) -> bool {
            if !self.habits_enabled.load(Ordering::Acquire) {
                return false;
            }
            let Some(root) = lock_ignore_poison(&self.input).root.clone() else {
                return false;
            };
            let _io = lock_ignore_poison(&self.habits_io);
            let cursor = lock_ignore_poison(&self.habits).cursor();
            let now = input_habits::unix_now_secs();
            // M11: Parse outside the habits mutex, swap inside, drop old outside.
            let sync = HabitStore::read_disk_sync(&root, cursor, now);
            let (old, cleared) = lock_ignore_poison(&self.habits).apply_disk_sync(sync, now);
            drop(old);
            if cleared {
                self.clear_seq.fetch_add(1, Ordering::AcqRel);
            }
            cleared
        }

        fn flush_habits_blocking(&self) {
            if !self.habits_enabled.load(Ordering::Acquire)
                && !lock_ignore_poison(&self.habits).has_pending_writes()
            {
                return;
            }
            let Some(root) = lock_ignore_poison(&self.input).root.clone() else {
                return;
            };
            let _io = lock_ignore_poison(&self.habits_io);
            let batch = lock_ignore_poison(&self.habits).take_flush_batch();
            let now = input_habits::unix_now_secs();
            if let Some(batch) = batch {
                let outcome = HabitStore::execute_flush_batch(&root, batch, now);
                let (old, cleared) =
                    lock_ignore_poison(&self.habits).apply_flush_outcome(outcome, now);
                drop(old);
                if cleared {
                    self.clear_seq.fetch_add(1, Ordering::AcqRel);
                }
            } else {
                let cursor = lock_ignore_poison(&self.habits).cursor();
                let sync = HabitStore::read_disk_sync(&root, cursor, now);
                let (old, cleared) = lock_ignore_poison(&self.habits).apply_disk_sync(sync, now);
                drop(old);
                if cleared {
                    self.clear_seq.fetch_add(1, Ordering::AcqRel);
                }
            }
        }

        fn publish_habit_job(&self, job: HabitJob) {
            let Some(pending) = job.pending.upgrade() else {
                return;
            };
            // Always check for cross-process clear before showing habits.
            self.sync_habits_from_disk();
            let now = input_habits::unix_now_secs();
            let habits = lock_ignore_poison(&self.habits).suggest(&job.lookup, now);
            if habits.is_empty() {
                return;
            }
            let callback = {
                let mut pending = lock_ignore_poison(&pending);
                if pending.prediction.generation != job.generation
                    || pending.prediction.ai_swapped
                    || !pending.prediction.habits_settings.enabled
                {
                    return;
                }
                let mut overlay = build_habit_overlay(job.base_state, &habits);
                overlay.prediction_loading =
                    matches!(pending.prediction.loading, Some(LoadingState::PostCommit));
                pending.prediction.ai_candidate_texts.clear();
                pending.prediction.active_habits = habits;
                pending.prediction.habit_context = Some(job.lookup);
                pending.prediction.overlay = Some(overlay);
                pending.state_callback.clone()
            };
            if let Some(callback) = callback {
                let _ = catch_unwind(AssertUnwindSafe(|| callback()));
            }
        }

        fn clear_in_flight(&self, cancel: &PredictionCancel) {
            let mut input = lock_ignore_poison(&self.input);
            if input
                .in_flight
                .as_ref()
                .is_some_and(|(_, _, active)| active.ptr_eq(cancel))
            {
                input.in_flight = None;
            }
        }

        fn current_provider(&self, generation: u64) -> bool {
            let input = lock_ignore_poison(&self.input);
            !input.shutdown && input.provider_generation == generation
        }

        fn run(&self) {
            while let Some(task) = self.next_task() {
                match task {
                    WorkerTask::SyncDisk => {
                        self.sync_habits_from_disk();
                    }
                    WorkerTask::FlushHabits => {
                        self.flush_habits_blocking();
                    }
                    WorkerTask::PublishHabits(job) => {
                        self.publish_habit_job(job);
                    }
                    WorkerTask::Predict {
                        request,
                        provider,
                        cancel,
                        paired_habits,
                    } => {
                        if let Some(job) = paired_habits {
                            self.publish_habit_job(job);
                        }
                        self.run_prediction(request, provider, cancel);
                    }
                }
            }
        }

        fn run_prediction(
            &self,
            request: Request,
            provider: Arc<dyn PredictionProvider>,
            cancel: PredictionCancel,
        ) {
            if !provider.can_predict() {
                self.clear_in_flight(&cancel);
                return;
            }
            let Some(context) = request.context_text(self) else {
                self.clear_in_flight(&cancel);
                return;
            };
            if cancel.is_cancelled() {
                self.clear_in_flight(&cancel);
                return;
            }
            let (loading_callback, habits) = {
                let Some(pending) = request.pending.upgrade() else {
                    self.clear_in_flight(&cancel);
                    return;
                };
                let mut pending = lock_ignore_poison(&pending);
                if pending.prediction.generation != request.generation
                    || !self.current_provider(request.provider_generation)
                    || cancel.is_cancelled()
                {
                    self.clear_in_flight(&cancel);
                    return;
                }
                if matches!(&request.target, Target::PostCommit(_))
                    && (pending.prediction.overlay_in_use || pending.prediction.ai_swapped)
                {
                    self.clear_in_flight(&cancel);
                    return;
                }
                let habits = match &request.target {
                    Target::PostCommit(_) => pending
                        .prediction
                        .active_habits
                        .iter()
                        .take(MAX_SUGGESTIONS)
                        .cloned()
                        .collect(),
                    Target::Composing(_, _) => Vec::new(),
                };
                // Publish loading even while own-word suggestions are already visible so
                // frontends animate the sparkle in the AI colour until AI finishes.
                pending.prediction.loading = Some(match &request.target {
                    Target::PostCommit(_) => {
                        if let Some(ov) = pending.prediction.overlay.as_mut() {
                            ov.prediction_loading = true;
                        }
                        LoadingState::PostCommit
                    }
                    Target::Composing(_, snapshot) => {
                        LoadingState::Composing(snapshot.input.clone())
                    }
                });
                let callback = pending.state_callback.clone();
                (callback, habits)
            };
            if let Some(callback) = loading_callback {
                let _ = catch_unwind(AssertUnwindSafe(|| callback()));
            }
            let clear_loading = || {
                let Some(pending) = request.pending.upgrade() else {
                    return;
                };
                let callback = {
                    let mut pending = lock_ignore_poison(&pending);
                    if pending.prediction.generation == request.generation
                        && pending.prediction.loading.take().is_some()
                    {
                        if let Some(ov) = pending.prediction.overlay.as_mut() {
                            ov.prediction_loading = false;
                        }
                        pending.state_callback.clone()
                    } else {
                        None
                    }
                };
                if let Some(callback) = callback {
                    let _ = catch_unwind(AssertUnwindSafe(|| callback()));
                }
            };
            let input = PredictionRequest {
                context,
                composing: match &request.target {
                    Target::PostCommit(_) => None,
                    Target::Composing(_, snapshot) => Some(snapshot.clone()),
                },
                habits,
            };
            let result = catch_unwind(AssertUnwindSafe(|| {
                provider.predict_cancellable(&input, &cancel)
            }));
            self.clear_in_flight(&cancel);
            if cancel.is_cancelled() {
                clear_loading();
                return;
            }
            let Ok(Ok(items)) = result else {
                clear_loading();
                return;
            };
            if items.is_empty() {
                clear_loading();
                return;
            }
            let Some(pending) = request.pending.upgrade() else {
                return;
            };
            let (published, has_correction, callback) = match request.target {
                Target::PostCommit(mut state) => {
                    let mut ai_candidates: Vec<Candidate> = Vec::new();
                    for item in items {
                        let Some(candidate) = post_commit_item(item, &input.context) else {
                            continue;
                        };
                        if !ai_candidates.iter().any(|existing| existing.text == candidate.text) {
                            ai_candidates.push(candidate);
                            if ai_candidates.len() == MAX_ITEMS {
                                break;
                            }
                        }
                    }
                    if ai_candidates.is_empty() {
                        clear_loading();
                        return;
                    }
                    let (published, has_correction, callback) = {
                        let mut pending = lock_ignore_poison(&pending);
                        if pending.prediction.generation != request.generation
                            || !self.current_provider(request.provider_generation)
                        {
                            return;
                        }
                        let was_loading = pending.prediction.loading.take().is_some();
                        if let Some(ov) = pending.prediction.overlay.as_mut() {
                            ov.prediction_loading = false;
                        }
                        // Never swap once the user has entered or touched the list,
                        // and never swap more than once per generation.
                        if pending.prediction.overlay_in_use || pending.prediction.ai_swapped {
                            let cb = was_loading
                                .then(|| pending.state_callback.clone())
                                .flatten();
                            drop(pending);
                            if let Some(callback) = cb {
                                let _ = catch_unwind(AssertUnwindSafe(|| callback()));
                            }
                            return;
                        }
                        // M12: A forgotten entry must not come back with a running AI answer.
                        let is_forgotten = |candidate_text: &str| {
                            pending
                                .prediction
                                .forgotten_texts
                                .iter()
                                .any(|f| merge_texts_equivalent(f, candidate_text))
                        };
                        ai_candidates.retain(|c| !is_forgotten(&c.text));
                        let has_correction = ai_candidates
                            .iter()
                            .any(|candidate| candidate.replace.is_some());
                        let ai_texts: HashSet<String> =
                            ai_candidates.iter().map(|c| c.text.clone()).collect();
                        let mut merged = ai_candidates;
                        let mut appended_habit = false;
                        for habit in &pending.prediction.active_habits {
                            if merged.len() >= MAX_ITEMS {
                                break;
                            }
                            if is_forgotten(habit) {
                                continue;
                            }
                            // M12: Texts differing only in trailing punctuation or spaces
                            // are the same: AI stays, habit is dropped.
                            if !merged
                                .iter()
                                .any(|c| merge_texts_equivalent(&c.text, habit))
                            {
                                merged.push(Candidate {
                                    text: habit.clone(),
                                    comment: None,
                                    ..Candidate::default()
                                });
                                appended_habit = true;
                            }
                        }
                        if merged.is_empty() {
                            let cb = pending.state_callback.clone();
                            pending.prediction.overlay = None;
                            (false, false, cb)
                        } else {
                            let source = if ai_texts.is_empty() {
                                PredictionSource::Habit
                            } else if appended_habit {
                                PredictionSource::Mixed
                            } else {
                                PredictionSource::Ai
                            };
                            // Keep selection on an item highlighted via `highlight_candidate_on_page`
                            // (which updates `selection_explicit` without setting `overlay_in_use`).
                            let preserved_index = pending
                                .prediction
                                .overlay
                                .as_ref()
                                .filter(|ov| {
                                    pending.prediction.selection_explicit
                                        || ov.highlighted_candidate_index > 0
                                })
                                .and_then(|ov| ov.candidates.get(ov.highlighted_candidate_index))
                                .and_then(|selected| {
                                    merged
                                        .iter()
                                        .position(|c| merge_texts_equivalent(&c.text, &selected.text))
                                });
                            state.candidates = merged;
                            state.page_size = state.candidates.len();
                            state.page = 0;
                            state.is_last_page = true;
                            state.prediction = true;
                            state.prediction_source = Some(source);
                            state.prediction_loading = false;
                            state.cloud_focused = true;
                            state.highlighted_candidate_index = preserved_index.unwrap_or(0);
                            state.select_keys = Some("123456789"[..state.page_size.min(9)].into());
                            pending.prediction.ai_candidate_texts = ai_texts;
                            pending.prediction.ai_swapped = true;
                            pending.prediction.overlay = Some(state);
                            (true, has_correction, pending.state_callback.clone())
                        }
                    };
                    (published, has_correction, callback)
                }
                Target::Composing(mut state, snapshot) => {
                    let mut corrections = Vec::new();
                    let mut completions = Vec::new();
                    for item in items {
                        let is_correction = item.kind == PredictionKind::Correction;
                        let Some(candidate) =
                            composing_item(item, &snapshot, &state.candidates)
                        else {
                            continue;
                        };
                        if is_correction {
                            corrections.push(candidate);
                        } else {
                            completions.push(candidate);
                        }
                    }
                    let cap = if corrections.is_empty() {
                        MAX_COMPOSING_ITEMS
                    } else {
                        MAX_COMPOSING_ITEMS + 1
                    };
                    let has_correction = !corrections.is_empty();
                    let candidates: Vec<_> = corrections
                        .into_iter()
                        .chain(completions)
                        .take(cap)
                        .collect();
                    if candidates.is_empty() {
                        clear_loading();
                        return;
                    }
                    state.cloud_start = Some(state.candidates.len());
                    state.prediction_loading = false;
                    state.candidates.extend(candidates);
                    if state.cloud_start == Some(0) {
                        state.page_size = state.candidates.len();
                        if state.select_keys.as_deref().is_none_or(str::is_empty) {
                            state.select_keys = Some("123456789"[..state.page_size].into());
                        }
                    }
                    let (published, callback) = {
                        let mut pending = lock_ignore_poison(&pending);
                        if pending.prediction.generation != request.generation
                            || !self.current_provider(request.provider_generation)
                        {
                            return;
                        }
                        pending.prediction.loading = None;
                        pending.prediction.composing = Some(ComposingOverlay {
                            input: snapshot.input,
                            state,
                        });
                        (true, pending.state_callback.clone())
                    };
                    (published, has_correction, callback)
                }
            };
            if published {
                let _ = catch_unwind(AssertUnwindSafe(|| {
                    provider.record_metrics(InputMetricsDelta {
                        ai_shown_count: 1,
                        ai_correction_shown_count: u64::from(has_correction),
                        ..InputMetricsDelta::default()
                    })
                }));
            }
            if let Some(callback) = callback {
                let _ = catch_unwind(AssertUnwindSafe(|| callback()));
            }
        }
    }

    fn post_commit_item(item: PredictionItem, context: &str) -> Option<Candidate> {
        if item.kind != PredictionKind::Correction {
            return Some(cloud_item(item));
        }
        let count = item.delete_chars.filter(|count| (1..=32).contains(count))?;
        let replace = item.replace.filter(|text| !text.is_empty())?;
        let start = context.char_indices().rev().nth(count - 1)?.0;
        let tail = &context[start..];
        let suffix = tail.strip_prefix(&replace)?;
        let commit = item.commit_text.unwrap_or_else(|| item.text.clone());
        if item.text.is_empty() || commit.strip_prefix(&item.text) != Some(suffix) {
            return None;
        }
        Some(Candidate {
            text: item.text,
            replace: Some(replace),
            delete_chars: Some(count),
            commit_text: Some(commit),
            replace_tail: Some(tail.into()),
            ..Candidate::default()
        })
    }

    fn composing_item(
        item: PredictionItem,
        snapshot: &ComposingSnapshot,
        native: &[Candidate],
    ) -> Option<Candidate> {
        if item.kind == PredictionKind::Correction {
            let replace = item.replace.filter(|text| !text.is_empty())?;
            if item.text.is_empty() {
                return None;
            }
            let fallback_target;
            let target = if let Some(preedit) = snapshot.preedit.as_deref() {
                preedit
            } else {
                let prefix = snapshot.selected_prefix.as_deref().unwrap_or("");
                let top = snapshot.candidates.first().map(String::as_str).unwrap_or("");
                fallback_target = format!("{prefix}{top}");
                fallback_target.as_str()
            };
            let commit = match item.commit_text.filter(|text| !text.is_empty()) {
                Some(commit) => commit,
                None => {
                    let idx = target.rfind(&replace)?;
                    format!(
                        "{}{}{}",
                        &target[..idx],
                        item.text,
                        &target[idx + replace.len()..]
                    )
                }
            };
            if commit == target {
                return None;
            }
            let replace_tail = target.rfind(&replace).map(|idx| target[idx..].to_owned());
            return Some(Candidate {
                text: item.text,
                replace: Some(replace),
                delete_chars: None,
                commit_text: Some(commit),
                replace_tail,
                ..Candidate::default()
            });
        }
        if item.text.is_empty() || native.iter().any(|candidate| candidate.text == item.text) {
            return None;
        }
        let (text, commit_text) = match item.commit_text.filter(|text| !text.is_empty()) {
            Some(commit) => (item.text, Some(commit)),
            None => match snapshot.selected_prefix.as_deref().filter(|s| !s.is_empty()) {
                Some(prefix) => match item.text.strip_prefix(prefix).map(str::trim) {
                    Some(rest) if !rest.is_empty() => (rest.to_owned(), Some(item.text)),
                    _ => {
                        let full = format!("{prefix}{}", item.text);
                        (item.text, Some(full))
                    }
                },
                None => (item.text, None),
            },
        };
        if native.iter().any(|candidate| candidate.text == text)
            && commit_text.as_deref() == snapshot.preedit.as_deref()
        {
            return None;
        }
        Some(Candidate {
            text,
            commit_text,
            ..Candidate::default()
        })
    }

    fn cloud_item(item: PredictionItem) -> Candidate {
        Candidate {
            text: item.text,
            comment: None,
            ..Candidate::default()
        }
    }

    #[cfg(test)]
    #[test]
    fn stale_correction_dismisses_without_a_replacement() {
        let mut context = Context::default();
        context.record("我今天去吃肉");
        let item = serde_json::from_str(
            r#"{"text":"吃饭","kind":"correction","replace":"吃反","deleteChars":2}"#,
        )
        .unwrap();
        let candidate = post_commit_item(item, "我今天去吃反").unwrap();
        let mut state = ImeState::empty();
        state.prediction = true;
        state.candidates.push(candidate);
        let state = crate::ImeRuntimeSession::commit_prediction(&mut context, state, 0).unwrap();
        assert!(!state.prediction);
        assert_eq!(state.delete_before, 0);
        assert!(state.committed.is_none() && state.replace_original.is_none());
        assert_eq!(context.text(), "我今天去吃肉");
    }

    #[cfg(test)]
    #[test]
    fn correction_preserves_the_suffix_after_the_wrong_span() {
        let item: PredictionItem = serde_json::from_str(
            r#"{"text":"格式","kind":"correction","replace":"格试","deleteChars":3,"commitText":"格式🙂"}"#,
        )
        .unwrap();
        let candidate = post_commit_item(item.clone(), "格试🙂").unwrap();
        assert_eq!(candidate.replace_tail.as_deref(), Some("格试🙂"));
        assert!(post_commit_item(item.clone(), "格式🙂").is_none());
        let missing_commit = PredictionItem {
            commit_text: None,
            ..item
        };
        assert!(post_commit_item(missing_commit, "格试🙂").is_none());
    }

    #[cfg(test)]
    #[test]
    fn prediction_delay_adapts_to_request_kind_and_cadence() {
        use RequestKind::*;
        use TypingPace::*;
        assert_eq!(effective_delay_ms(650, PostCommit, Paused), 650);
        assert_eq!(effective_delay_ms(650, PostCommit, Steady), 850);
        assert_eq!(effective_delay_ms(650, PostCommit, Fast), 1100);
        assert_eq!(effective_delay_ms(250, PostCommit, Fast), 1000);
        assert_eq!(effective_delay_ms(650, Composing, Paused), 700);
        assert_eq!(effective_delay_ms(650, Composing, Steady), 900);
        assert_eq!(effective_delay_ms(650, Composing, Fast), 1150);
        assert_eq!(effective_delay_ms(1900, Composing, Paused), 1900);
        assert_eq!(effective_delay_ms(1900, Composing, Fast), 2000);
        assert_eq!(effective_delay_ms(650, CandidateNavigation, Fast), 350);
        assert_eq!(effective_delay_ms(200, CandidateNavigation, Paused), 200);
        assert_eq!(effective_delay_ms(0, PostCommit, Fast), 0);
        assert_eq!(effective_delay_ms(20, Composing, Fast), 20);
        assert_eq!(effective_delay_ms(20, CandidateNavigation, Fast), 20);
    }

    #[cfg(test)]
    #[test]
    fn prediction_cadence_counts_four_recent_events_and_resets() {
        let mut context = Context::default();
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        context.record_input(at(0));
        assert_eq!(context.typing_pace(at(0)), TypingPace::Paused);
        context.record_input(at(500));
        assert_eq!(context.typing_pace(at(500)), TypingPace::Steady);
        assert_eq!(context.typing_pace(at(1601)), TypingPace::Paused);
        context.record_input(at(700));
        assert_eq!(context.typing_pace(at(700)), TypingPace::Fast);
        context.record_input(at(1000));
        context.record_input(at(1250));
        context.record_input(at(1500));
        context.record_input(at(1750));
        assert_eq!(context.recent_input.len(), 6);
        assert_eq!(context.typing_pace(at(1750)), TypingPace::Fast);
        context.clear();
        assert_eq!(context.typing_pace(at(1750)), TypingPace::Paused);
    }

    #[cfg(test)]
    #[test]
    fn composing_snapshot_uses_inline_english_without_native_candidates() {
        let mut state = ImeState::empty();
        state.schema_id = "keytao".into();
        for word in ["Documetn", "Chrom", "'JavaScrpt", ";Web-API_2.+"] {
            state.preedit = word.into();
            assert!(state.can_request_composing());
            assert_eq!(
                state.composing_snapshot(word.into()),
                Some(ComposingSnapshot {
                    input: word.into(),
                    candidates: vec![word.into()],
                    preedit: None,
                    selected_prefix: None,
                })
            );
        }
        for input in ["ab", "a12", "1abc", "你好", "abc def", "abc!"] {
            state.preedit = input.into();
            assert!(!state.can_request_composing());
            assert!(state.composing_snapshot(input.into()).is_none());
        }
        let input = "a".repeat(32);
        assert_eq!(
            state.composing_snapshot(input.clone()),
            Some(ComposingSnapshot {
                candidates: vec!["a".repeat(32)],
                input,
                preedit: None,
                selected_prefix: None,
            })
        );
        assert!(state.composing_snapshot("a".repeat(33)).is_none());
    }

    #[cfg(test)]
    #[test]
    fn composing_snapshot_limits_input_and_the_first_five_candidates() {
        let long = "字".repeat(33);
        let fits = "字".repeat(32);
        let mut state = ImeState::empty();
        state.candidates = [long.as_str(), &fits, "乙", &long, "丙", "丁"]
            .into_iter()
            .map(|text| Candidate {
                text: text.into(),
                comment: None,
                ..Candidate::default()
            })
            .collect();
        state.highlighted_candidate_index = 4;
        assert_eq!(
            state
                .composing_snapshot("字".repeat(64))
                .unwrap()
                .candidates,
            ["丙".into(), fits, "乙".into(), "丁".into()],
        );
        assert!(state.composing_snapshot("字".repeat(65)).is_none());
        state.candidates.truncate(1);
        assert!(state.composing_snapshot("a".into()).is_none());
    }

    #[cfg(test)]
    #[test]
    fn composing_snapshot_extracts_partial_commit_prefix_and_composing_correction() {
        let mut state = ImeState::empty();
        state.preedit = "我今天 qu chi fan".into();
        state.commit_preview = "我今天去吃反".into();
        state.sel_start = 3;
        state.candidates = ["去吃反", "去"]
            .into_iter()
            .map(|text| Candidate {
                text: text.into(),
                ..Candidate::default()
            })
            .collect();
        let snapshot = state
            .composing_snapshot("wojintianquchifan".into())
            .unwrap();
        assert_eq!(snapshot.preedit.as_deref(), Some("我今天去吃反"));
        assert_eq!(snapshot.selected_prefix.as_deref(), Some("我今天"));
        assert_eq!(snapshot.candidates, vec!["去吃反", "去"]);

        let corrected = composing_item(
            PredictionItem {
                text: "吃饭".into(),
                kind: PredictionKind::Correction,
                replace: Some("吃反".into()),
                delete_chars: None,
                commit_text: Some("我今天去吃饭".into()),
            },
            &snapshot,
            &state.candidates,
        )
        .unwrap();
        assert_eq!(corrected.text, "吃饭");
        assert_eq!(corrected.replace.as_deref(), Some("吃反"));
        assert_eq!(corrected.commit_text.as_deref(), Some("我今天去吃饭"));
        assert_eq!(corrected.replace_tail.as_deref(), Some("吃反"));
        assert_eq!(corrected.delete_chars, None);

        let continued = composing_item(
            PredictionItem {
                text: "去吃饭吧".into(),
                kind: PredictionKind::Phrase,
                replace: None,
                delete_chars: None,
                commit_text: None,
            },
            &snapshot,
            &state.candidates,
        )
        .unwrap();
        assert_eq!(continued.text, "去吃饭吧");
        assert_eq!(continued.commit_text.as_deref(), Some("我今天去吃饭吧"));
    }
}
