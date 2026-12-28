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
    is_inline_english_composing, ComposingOverlay, Context, LoadingState, PredictionRuntime,
    RequestKind,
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
    use crate::{english_mode, lock_ignore_poison, Candidate, ImeState, PendingRuntimeInput};
    use std::{
        collections::VecDeque,
        panic::{catch_unwind, AssertUnwindSafe},
        path::Path,
        sync::{Arc, Condvar, Mutex, PoisonError, Weak},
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
            self.page == 0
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

    #[derive(Default)]
    pub(crate) struct Context {
        pub(crate) settings: PredictionSettings,
        pub(crate) generation: u64,
        pub(crate) active_entries: usize,
        pub(crate) armed: Option<ImeState>,
        pub(crate) overlay: Option<ImeState>,
        pub(crate) composing: Option<ComposingOverlay>,
        pub(crate) loading: Option<LoadingState>,
        pub(crate) navigated_native_candidates: bool,
        history: VecDeque<char>,
        recent_input: VecDeque<Instant>,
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
        pub(crate) fn advance(&mut self) -> u64 {
            self.composing = None;
            self.loading = None;
            self.generation = self.generation.wrapping_add(1);
            self.generation
        }

        pub(crate) fn clear(&mut self) {
            self.advance();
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

    impl PredictionRuntime {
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

        pub(crate) fn cancel_queued(&self, pending: &Arc<Mutex<PendingRuntimeInput>>) {
            let target = Arc::downgrade(pending);
            let cancelled = {
                let mut input = lock_ignore_poison(&self.worker.input);
                if input
                    .request
                    .as_ref()
                    .is_some_and(|request| request.pending.ptr_eq(&target))
                {
                    input.request = None;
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
                || !state.candidates.is_empty()
            {
                return;
            }
            self.enqueue(
                pending,
                context,
                delay_ms,
                Target::PostCommit(ImeState {
                    ascii_mode: state.ascii_mode,
                    chord_composer: state.chord_composer,
                    schema_shortcuts: state.schema_shortcuts.clone(),
                    ai_shortcuts: state.ai_shortcuts.clone(),
                    ai_bindings: state.ai_bindings.clone(),
                    voice_shortcut: state.voice_shortcut,
                    modifier_taps: state.modifier_taps.clone(),
                    schema_id: state.schema_id.clone(),
                    schema_name: state.schema_name.clone(),
                    cloud_focused: true,
                    ..ImeState::empty()
                }),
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
                if input.provider.is_none() {
                    return;
                }
                if !input.started {
                    let worker = Arc::clone(&self.worker);
                    if thread::Builder::new()
                        .name("keytao-prediction".into())
                        .spawn(move || worker.run())
                        .is_err()
                    {
                        return;
                    }
                    input.started = true;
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
                let cancelled = input.in_flight.take().map(|(_, _, cancel)| cancel);
                self.worker.ready.notify_one();
                cancelled
            };
            if let Some(cancel) = cancelled {
                cancel.cancel();
            }
        }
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
        in_flight: Option<(Weak<Mutex<PendingRuntimeInput>>, u64, PredictionCancel)>,
        started: bool,
        shutdown: bool,
    }

    #[derive(Default)]
    struct Worker {
        input: Mutex<WorkerInput>,
        ready: Condvar,
    }

    impl Worker {
        fn next_request(&self) -> Option<(Request, Arc<dyn PredictionProvider>, PredictionCancel)> {
            let mut input = lock_ignore_poison(&self.input);
            while !input.shutdown {
                if let Some(request) = &input.request {
                    let remaining = request.ready_at.saturating_duration_since(Instant::now());
                    if remaining.is_zero() {
                        let provider = Arc::clone(input.provider.as_ref()?);
                        let request = input.request.take()?;
                        let cancel = PredictionCancel::new();
                        input.in_flight =
                            Some((request.pending.clone(), request.generation, cancel.clone()));
                        return Some((request, provider, cancel));
                    }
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
            while let Some((request, provider, cancel)) = self.next_request() {
                if !provider.can_predict() {
                    self.clear_in_flight(&cancel);
                    continue;
                }
                let Some(context) = request.context_text(self) else {
                    self.clear_in_flight(&cancel);
                    continue;
                };
                if cancel.is_cancelled() {
                    self.clear_in_flight(&cancel);
                    continue;
                }
                let loading_callback = {
                    let Some(pending) = request.pending.upgrade() else {
                        self.clear_in_flight(&cancel);
                        continue;
                    };
                    let mut pending = lock_ignore_poison(&pending);
                    if pending.prediction.generation != request.generation
                        || !self.current_provider(request.provider_generation)
                        || cancel.is_cancelled()
                    {
                        self.clear_in_flight(&cancel);
                        continue;
                    }
                    pending.prediction.loading = Some(match &request.target {
                        Target::PostCommit(_) => LoadingState::PostCommit,
                        Target::Composing(_, snapshot) => {
                            LoadingState::Composing(snapshot.input.clone())
                        }
                    });
                    pending.state_callback.clone()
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
                };
                let result = catch_unwind(AssertUnwindSafe(|| {
                    provider.predict_cancellable(&input, &cancel)
                }));
                self.clear_in_flight(&cancel);
                if cancel.is_cancelled() {
                    clear_loading();
                    continue;
                }
                let Ok(Ok(items)) = result else {
                    clear_loading();
                    continue;
                };
                if items.is_empty() {
                    clear_loading();
                    continue;
                }
                let Some(pending) = request.pending.upgrade() else {
                    continue;
                };
                let publish = |state, composing_input| {
                    let mut pending = lock_ignore_poison(&pending);
                    if pending.prediction.generation != request.generation
                        || !self.current_provider(request.provider_generation)
                    {
                        return (false, None);
                    }
                    pending.prediction.loading = None;
                    if let Some(input) = composing_input {
                        pending.prediction.composing = Some(ComposingOverlay { input, state });
                    } else {
                        pending.prediction.overlay = Some(state);
                    }
                    (true, pending.state_callback.clone())
                };
                let (published, has_correction, callback) = match request.target {
                    Target::PostCommit(mut state) => {
                        state.candidates = items
                            .into_iter()
                            .filter_map(|item| post_commit_item(item, &input.context))
                            .take(MAX_ITEMS)
                            .collect();
                        if state.candidates.is_empty() {
                            clear_loading();
                            continue;
                        }
                        let has_correction = state
                            .candidates
                            .iter()
                            .any(|candidate| candidate.replace.is_some());
                        state.page_size = state.candidates.len();
                        state.prediction = true;
                        state.prediction_loading = false;
                        state.select_keys = Some("123456789"[..state.page_size].into());
                        let (published, callback) = publish(state, None);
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
                            continue;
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
                        let (published, callback) = publish(state, Some(snapshot.input));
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
