use std::collections::VecDeque;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{ChildStdin, ChildStdout, ExitStatus};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, Sender, SyncSender, TrySendError};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::process::SpawnedChild;
use crate::protocol::{
    ClientMessage, ErrorCode, HelperMessage, encode_client_frame, join_text, read_helper_frame,
};

const START_TIMEOUT: Duration = Duration::from_secs(10);
const LISTENING_FRAME_TIMEOUT: Duration = Duration::from_secs(5);
const CONVERTING_IDLE_TIMEOUT: Duration = Duration::from_secs(15);
const CONVERTING_TOTAL_TIMEOUT: Duration = Duration::from_secs(60);
const ERROR_HIDE_TIMEOUT: Duration = Duration::from_secs(4);

/// Maximum samples packed into a single `audio` frame (16 kHz * 1 s = 32 KiB, well under 1 MiB).
const AUDIO_CHUNK_SAMPLES: usize = 16_000;
/// Bounded queue depth for non-blocking `stdin` writes.
const WRITER_QUEUE_CAP: usize = 64;

/// Monotonic clock that stands still while the machine is asleep:
/// - macOS: `std::time::Instant` uses `CLOCK_UPTIME_RAW` (pauses during sleep).
/// - Linux: `std::time::Instant` uses `CLOCK_MONOTONIC` (pauses during suspend).
/// - Windows: `std::time::Instant` uses `QueryPerformanceCounter` (advances during sleep),
///   so we use `QueryUnbiasedInterruptTime` (100 ns units, pauses during sleep/hibernation).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct AwakeInstant(
    #[cfg(not(windows))] Instant,
    #[cfg(windows)] Duration,
);

impl AwakeInstant {
    fn now() -> Self {
        #[cfg(not(windows))]
        {
            Self(Instant::now())
        }
        #[cfg(windows)]
        {
            use windows::Win32::System::WindowsProgramming::QueryUnbiasedInterruptTime;
            let mut ticks: u64 = 0;
            // SAFETY: `&mut ticks` is a valid, aligned writable `u64` pointer.
            let ok = unsafe { QueryUnbiasedInterruptTime(&mut ticks) };
            debug_assert!(ok.as_bool());
            Self(Duration::new(
                ticks / 10_000_000,
                ((ticks % 10_000_000) * 100) as u32,
            ))
        }
    }

    fn from_instant(now: Instant) -> Self {
        #[cfg(not(windows))]
        {
            Self(now)
        }
        #[cfg(windows)]
        {
            let real_now = Instant::now();
            let awake_now = Self::now().0;
            let mapped = if now >= real_now {
                awake_now.saturating_add(now.saturating_duration_since(real_now))
            } else {
                awake_now.saturating_sub(real_now.saturating_duration_since(now))
            };
            Self(mapped)
        }
    }

    fn saturating_duration_since(self, earlier: Self) -> Duration {
        #[cfg(not(windows))]
        {
            self.0.saturating_duration_since(earlier.0)
        }
        #[cfg(windows)]
        {
            self.0.saturating_sub(earlier.0)
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Hidden,
    Starting,
    Listening,
    Converting,
    NoPermission,
    NoMicrophone,
    NoModel,
    Failed,
}

impl Phase {
    pub fn is_error(self) -> bool {
        matches!(
            self,
            Self::NoPermission | Self::NoMicrophone | Self::NoModel | Self::Failed
        )
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct View {
    pub epoch: u64,
    pub dictation: u64,
    pub phase: Phase,
    pub text: String,
    pub level: f32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HelperSpec {
    pub program: PathBuf,
    pub args: Vec<String>,
    pub mic: bool,
}

#[derive(Debug, Clone)]
enum InternalStage {
    Idle,
    Starting {
        id: u64,
        model: String,
        started_at: AwakeInstant,
        reused_child: bool,
        retried_once: bool,
    },
    Listening {
        id: u64,
        last_frame_at: AwakeInstant,
    },
    Converting {
        id: u64,
        started_at: AwakeInstant,
        last_converting_at: AwakeInstant,
    },
    Error {
        since: AwakeInstant,
    },
}

struct SharedState {
    epoch: u64,
    dictation: u64,
    phase: Phase,
    text: String,
    level: f32,
    stage: InternalStage,
    completed_texts: VecDeque<String>,
    active_child_gen: Option<u64>,
    active_child_pid: Option<u32>,
    active_writer_stats: Option<(Arc<AtomicUsize>, Arc<AtomicUsize>)>,
    shutting_down: bool,
}

impl SharedState {
    fn new() -> Self {
        Self {
            epoch: 0,
            dictation: 0,
            phase: Phase::Hidden,
            text: String::new(),
            level: 0.0,
            stage: InternalStage::Idle,
            completed_texts: VecDeque::new(),
            active_child_gen: None,
            active_child_pid: None,
            active_writer_stats: None,
            shutting_down: false,
        }
    }

    fn snapshot(&self) -> View {
        View {
            epoch: self.epoch,
            dictation: self.dictation,
            phase: self.phase,
            text: self.text.clone(),
            level: self.level,
        }
    }

    fn set_phase(&mut self, phase: Phase) {
        if self.phase != phase {
            self.phase = phase;
            self.epoch += 1;
        }
    }

    fn set_error(&mut self, phase: Phase, now: AwakeInstant) {
        debug_assert!(phase.is_error());
        // Words that were already recognized are delivered, not thrown away with the error.
        if !self.text.trim().is_empty() {
            let text = std::mem::take(&mut self.text);
            self.completed_texts.push_back(text);
            self.set_hidden_idle();
            return;
        }
        self.text.clear();
        self.level = 0.0;
        self.stage = InternalStage::Error { since: now };
        self.set_phase(phase);
    }

    fn set_hidden_idle(&mut self) {
        let was_starting = matches!(self.stage, InternalStage::Starting { .. });
        self.text.clear();
        self.level = 0.0;
        self.stage = InternalStage::Idle;
        if self.phase != Phase::Hidden || was_starting {
            self.phase = Phase::Hidden;
            self.epoch += 1;
        }
    }

    fn advance_timeouts(&mut self, now: AwakeInstant) -> Option<u64> {
        match &self.stage {
            InternalStage::Starting { started_at, .. } => {
                if now.saturating_duration_since(*started_at) >= START_TIMEOUT {
                    let kill_gen = self.active_child_gen;
                    self.set_error(Phase::Failed, now);
                    return kill_gen;
                }
            }
            InternalStage::Listening { last_frame_at, .. } => {
                if now.saturating_duration_since(*last_frame_at) >= LISTENING_FRAME_TIMEOUT {
                    let kill_gen = self.active_child_gen;
                    self.set_error(Phase::Failed, now);
                    return kill_gen;
                }
            }
            InternalStage::Converting {
                started_at,
                last_converting_at,
                ..
            } => {
                if now.saturating_duration_since(*last_converting_at) >= CONVERTING_IDLE_TIMEOUT
                    || now.saturating_duration_since(*started_at) >= CONVERTING_TOTAL_TIMEOUT
                {
                    let kill_gen = self.active_child_gen;
                    self.set_error(Phase::Failed, now);
                    return kill_gen;
                }
            }
            InternalStage::Error { since } => {
                if now.saturating_duration_since(*since) >= ERROR_HIDE_TIMEOUT {
                    self.set_hidden_idle();
                }
            }
            InternalStage::Idle => {}
        }
        None
    }

    fn on_helper_message(&mut self, child_gen: u64, msg: HelperMessage, now: AwakeInstant) {
        if self.shutting_down || self.active_child_gen != Some(child_gen) {
            return;
        }
        let msg_id = msg.id();
        if msg_id != self.dictation {
            // Older (or mismatched) dictation id: throw away silently.
            return;
        }

        match msg {
            HelperMessage::Ready { id } => {
                if matches!(self.stage, InternalStage::Starting { id: sid, .. } if sid == id) {
                    self.stage = InternalStage::Listening {
                        id,
                        last_frame_at: now,
                    };
                    self.set_phase(Phase::Listening);
                }
            }
            HelperMessage::Update {
                id,
                fixed,
                open,
                level,
                heard: _,
            } => {
                if let InternalStage::Listening {
                    id: lid,
                    last_frame_at,
                } = &mut self.stage
                    && *lid == id
                {
                    *last_frame_at = now;
                    self.text = join_text(&fixed, &open);
                    self.level = if level.is_finite() {
                        level.clamp(0.0, 1.0)
                    } else {
                        0.0
                    };
                }
            }
            HelperMessage::Converting { id, text } => match &mut self.stage {
                InternalStage::Listening { id: lid, .. } if *lid == id => {
                    if !text.is_empty() {
                        self.text = text;
                    }
                    self.level = 0.0;
                    self.stage = InternalStage::Converting {
                        id,
                        started_at: now,
                        last_converting_at: now,
                    };
                    self.set_phase(Phase::Converting);
                }
                InternalStage::Converting {
                    id: cid,
                    last_converting_at,
                    ..
                } if *cid == id => {
                    *last_converting_at = now;
                    if !text.is_empty() {
                        self.text = text;
                    }
                    self.level = 0.0;
                }
                _ => {}
            },
            HelperMessage::Done { id, text } => {
                let valid_stage = matches!(
                    self.stage,
                    InternalStage::Listening { id: aid, .. }
                        | InternalStage::Converting { id: aid, .. }
                        if aid == id
                );
                if valid_stage {
                    if !text.is_empty() {
                        self.completed_texts.push_back(text);
                    }
                    self.set_hidden_idle();
                }
            }
            HelperMessage::Error { id, code } => {
                let valid_stage = matches!(
                    self.stage,
                    InternalStage::Starting { id: aid, .. }
                        | InternalStage::Listening { id: aid, .. }
                        | InternalStage::Converting { id: aid, .. }
                        if aid == id
                );
                if valid_stage {
                    let phase = match code {
                        ErrorCode::NoModel => Phase::NoModel,
                        ErrorCode::NoMicrophone => Phase::NoMicrophone,
                        ErrorCode::NoPermission => Phase::NoPermission,
                        ErrorCode::Failed => Phase::Failed,
                    };
                    self.set_error(phase, now);
                }
            }
        }
    }

    /// Returns `Some((id, model))` if we should transparently retry `Start` on a fresh helper
    /// (reused helper exited cleanly with code 0 right as we sent `start`, e.g. 60 s idle race).
    fn on_child_exited(
        &mut self,
        child_gen: u64,
        protocol_error: bool,
        exit_status: Option<ExitStatus>,
        now: AwakeInstant,
    ) -> Option<(u64, String)> {
        if self.active_child_gen != Some(child_gen) {
            return None;
        }
        self.active_child_gen = None;
        self.active_child_pid = None;
        self.active_writer_stats = None;

        if self.shutting_down {
            return None;
        }

        match &mut self.stage {
            InternalStage::Starting {
                id,
                model,
                reused_child,
                retried_once,
                ..
            } => {
                let clean_idle_race = !protocol_error
                    && *reused_child
                    && !*retried_once
                    && exit_status.is_some_and(|s| s.success());
                if clean_idle_race {
                    *reused_child = false;
                    *retried_once = true;
                    return Some((*id, model.clone()));
                }
                self.set_error(Phase::Failed, now);
            }
            InternalStage::Listening { .. } | InternalStage::Converting { .. } => {
                self.set_error(Phase::Failed, now);
            }
            InternalStage::Idle | InternalStage::Error { .. } => {
                // Helper left while idle (e.g. 60 s timeout) or after already reporting an error:
                // show no error; next toggle starts a fresh helper.
            }
        }
        None
    }
}

enum SupervisorCmd {
    Start {
        id: u64,
        model: String,
    },
    Audio {
        id: u64,
        frame: Vec<u8>,
    },
    Finish {
        id: u64,
    },
    Cancel {
        id: u64,
    },
    KillChild {
        child_gen: u64,
    },
    ChildExited {
        child_gen: u64,
    },
    RetryStart {
        child_gen: u64,
        id: u64,
        model: String,
    },
    Shutdown,
}

struct ActiveChild {
    generation: u64,
    child_slot: Arc<Mutex<Option<SpawnedChild>>>,
    writer_tx: Option<SyncSender<Vec<u8>>>,
    audio_queued: Arc<AtomicUsize>,
    writer_queued: Arc<AtomicUsize>,
    writer_handle: Option<JoinHandle<()>>,
    reader_handle: Option<JoinHandle<()>>,
}

impl ActiveChild {
    fn try_send_frame(&self, frame: Vec<u8>) -> Result<(), TrySendError<Vec<u8>>> {
        let Some(tx) = self.writer_tx.as_ref() else {
            return Err(TrySendError::Disconnected(frame));
        };
        self.writer_queued.fetch_add(1, Ordering::Relaxed);
        match tx.try_send(frame) {
            Ok(()) => Ok(()),
            Err(err) => {
                self.writer_queued.fetch_sub(1, Ordering::Relaxed);
                Err(err)
            }
        }
    }

    fn is_alive(&self) -> bool {
        let mut slot = self.child_slot.lock().unwrap();
        let Some(child) = slot.as_mut() else {
            return false;
        };
        match child.try_wait() {
            Ok(None) => true,
            Ok(Some(_)) | Err(_) => false,
        }
    }

    fn shutdown_and_join(mut self, allow_graceful_eof: bool) {
        // Close stdin first so a healthy helper exits cleanly on EOF.
        self.writer_tx.take();
        if allow_graceful_eof {
            let deadline = Instant::now() + Duration::from_millis(100);
            loop {
                let done = {
                    let mut slot = self.child_slot.lock().unwrap();
                    match slot.as_mut() {
                        None => true,
                        Some(child) => matches!(child.try_wait(), Ok(Some(_)) | Err(_)),
                    }
                };
                if done || Instant::now() >= deadline {
                    break;
                }
                thread::sleep(Duration::from_millis(5));
            }
        }
        {
            let mut slot = self.child_slot.lock().unwrap();
            if let Some(child) = slot.as_mut()
                && matches!(child.try_wait(), Ok(None))
            {
                child.kill();
            }
        }
        if let Some(h) = self.writer_handle.take() {
            let _ = h.join();
        }
        if let Some(h) = self.reader_handle.take() {
            let _ = h.join();
        }
        // Final safety reap in case reader exited before child was cleared.
        let mut slot = self.child_slot.lock().unwrap();
        if let Some(mut child) = slot.take() {
            if matches!(child.try_wait(), Ok(None)) {
                child.kill();
            }
            let _ = child.wait();
        }
    }
}

pub struct Dictation {
    spec: HelperSpec,
    state: Arc<Mutex<SharedState>>,
    cmd_tx: Option<Sender<SupervisorCmd>>,
}

impl Dictation {
    pub fn new(spec: HelperSpec) -> Self {
        Self {
            spec,
            state: Arc::new(Mutex::new(SharedState::new())),
            cmd_tx: None,
        }
    }

    fn ensure_supervisor(&mut self) -> &Sender<SupervisorCmd> {
        if self.cmd_tx.is_none() {
            let (tx, rx) = mpsc::channel();
            let tx_retry = tx.clone();
            let spec = self.spec.clone();
            let state = Arc::clone(&self.state);
            let _ = thread::Builder::new()
                .name("keytao-voice-supervisor".into())
                .spawn(move || supervisor_loop(spec, state, rx, tx_retry))
                .expect("failed to spawn keytao-voice supervisor thread");
            self.cmd_tx = Some(tx);
        }
        self.cmd_tx.as_ref().unwrap()
    }

    pub fn toggle(&mut self, model: Option<&Path>) {
        self.toggle_awake(AwakeInstant::now(), model);
    }

    pub fn toggle_at(&mut self, now: Instant, model: Option<&Path>) {
        self.toggle_awake(AwakeInstant::from_instant(now), model);
    }

    fn toggle_awake(&mut self, now: AwakeInstant, model: Option<&Path>) {
        enum Action {
            None,
            SendStart { id: u64, model: String },
            SendFinish { id: u64 },
            SendCancel { id: u64 },
            Kill { child_gen: u64 },
            KillAndStart { kill_gen: u64, id: u64, model: String },
        }

        let action = {
            let mut st = self.state.lock().unwrap();
            let timeout_kill = st.advance_timeouts(now);

            match &st.stage {
                InternalStage::Converting { .. } => {
                    // Contract: toggle during Converting does nothing.
                    if let Some(child_gen) = timeout_kill {
                        Action::Kill { child_gen }
                    } else {
                        Action::None
                    }
                }
                InternalStage::Listening { id, .. } => {
                    let id = *id;
                    st.level = 0.0;
                    st.stage = InternalStage::Converting {
                        id,
                        started_at: now,
                        last_converting_at: now,
                    };
                    st.set_phase(Phase::Converting);
                    Action::SendFinish { id }
                }
                InternalStage::Starting { id, .. } => {
                    let id = *id;
                    st.set_hidden_idle();
                    Action::SendCancel { id }
                }
                InternalStage::Idle | InternalStage::Error { .. } => {
                    st.dictation += 1;
                    let id = st.dictation;
                    match model {
                        None => {
                            st.text.clear();
                            st.level = 0.0;
                            st.stage = InternalStage::Error { since: now };
                            st.phase = Phase::NoModel;
                            st.epoch += 1;
                            if let Some(child_gen) = timeout_kill {
                                Action::Kill { child_gen }
                            } else {
                                Action::None
                            }
                        }
                        Some(path) => {
                            let model_str = path.to_string_lossy().into_owned();
                            let reused_child = st.active_child_gen.is_some();
                            st.text.clear();
                            st.level = 0.0;
                            st.phase = Phase::Starting;
                            st.epoch += 1;
                            st.stage = InternalStage::Starting {
                                id,
                                model: model_str.clone(),
                                started_at: now,
                                reused_child,
                                retried_once: false,
                            };
                            if let Some(kill_gen) = timeout_kill {
                                Action::KillAndStart {
                                    kill_gen,
                                    id,
                                    model: model_str,
                                }
                            } else {
                                Action::SendStart {
                                    id,
                                    model: model_str,
                                }
                            }
                        }
                    }
                }
            }
        };

        match action {
            Action::None => {}
            Action::SendStart { id, model } => {
                let tx = self.ensure_supervisor();
                let _ = tx.send(SupervisorCmd::Start { id, model });
            }
            Action::SendFinish { id } => {
                if let Some(tx) = &self.cmd_tx {
                    let _ = tx.send(SupervisorCmd::Finish { id });
                }
            }
            Action::SendCancel { id } => {
                if let Some(tx) = &self.cmd_tx {
                    let _ = tx.send(SupervisorCmd::Cancel { id });
                }
            }
            Action::Kill { child_gen } => {
                if let Some(tx) = &self.cmd_tx {
                    let _ = tx.send(SupervisorCmd::KillChild { child_gen });
                }
            }
            Action::KillAndStart {
                kill_gen,
                id,
                model,
            } => {
                let tx = self.ensure_supervisor();
                let _ = tx.send(SupervisorCmd::KillChild {
                    child_gen: kill_gen,
                });
                let _ = tx.send(SupervisorCmd::Start { id, model });
            }
        }
    }

    pub fn push_audio(&mut self, samples: &[i16]) {
        if self.spec.mic || samples.is_empty() {
            return;
        }
        let active_id = {
            let st = self.state.lock().unwrap();
            match st.stage {
                InternalStage::Starting { id, .. } | InternalStage::Listening { id, .. } => {
                    Some(id)
                }
                _ => None,
            }
        };
        let Some(id) = active_id else {
            return;
        };
        let Some(tx) = &self.cmd_tx else {
            return;
        };
        for chunk in samples.chunks(AUDIO_CHUNK_SAMPLES) {
            if let Ok(frame) = encode_client_frame(&ClientMessage::Audio(chunk.to_vec())) {
                let _ = tx.send(SupervisorCmd::Audio { id, frame });
            }
        }
    }

    pub fn cancel(&mut self) {
        let cancel_id = {
            let mut st = self.state.lock().unwrap();
            st.completed_texts.clear();
            let active_id = match st.stage {
                InternalStage::Starting { id, .. }
                | InternalStage::Listening { id, .. }
                | InternalStage::Converting { id, .. } => Some(id),
                InternalStage::Idle | InternalStage::Error { .. } => None,
            };
            if active_id.is_some() || st.phase != Phase::Hidden {
                st.set_hidden_idle();
            }
            active_id
        };
        if let Some(id) = cancel_id
            && let Some(tx) = &self.cmd_tx
        {
            let _ = tx.send(SupervisorCmd::Cancel { id });
        }
    }

    /// Hides an active error phase immediately (e.g. on the next key press).
    pub fn dismiss_error(&mut self) {
        let mut st = self.state.lock().unwrap();
        if matches!(st.stage, InternalStage::Error { .. }) {
            st.set_hidden_idle();
        }
    }

    pub fn view(&mut self) -> View {
        self.view_awake(AwakeInstant::now())
    }

    pub fn view_at(&mut self, now: Instant) -> View {
        self.view_awake(AwakeInstant::from_instant(now))
    }

    fn view_awake(&mut self, now: AwakeInstant) -> View {
        let (view, kill_gen) = {
            let mut st = self.state.lock().unwrap();
            let kill_gen = st.advance_timeouts(now);
            (st.snapshot(), kill_gen)
        };
        if let Some(child_gen) = kill_gen
            && let Some(tx) = &self.cmd_tx
        {
            let _ = tx.send(SupervisorCmd::KillChild { child_gen });
        }
        view
    }

    /// Returns finished dictation texts in FIFO order, once each, then `None`.
    pub fn take_text(&mut self) -> Option<String> {
        let mut st = self.state.lock().unwrap();
        st.completed_texts.pop_front()
    }

    /// True while a dictation is starting, listening, converting, or showing an error bar.
    pub fn is_active(&self) -> bool {
        let st = self.state.lock().unwrap();
        !matches!(st.stage, InternalStage::Idle) || st.phase != Phase::Hidden
    }

    /// Current helper child PID if a helper process is running.
    pub fn helper_pid(&self) -> Option<u32> {
        let st = self.state.lock().unwrap();
        st.active_child_pid
    }

    /// Returns `(queued_in_channel, popped_by_writer)` for the active helper's stdin writer.
    #[doc(hidden)]
    pub fn debug_writer_stats(&self) -> (usize, usize) {
        let st = self.state.lock().unwrap();
        st.active_writer_stats
            .as_ref()
            .map(|(q, p)| (q.load(Ordering::Relaxed), p.load(Ordering::Relaxed)))
            .unwrap_or((0, 0))
    }
}

impl Drop for Dictation {
    fn drop(&mut self) {
        {
            let mut st = self.state.lock().unwrap();
            st.shutting_down = true;
        }
        if let Some(tx) = self.cmd_tx.take() {
            let _ = tx.send(SupervisorCmd::Shutdown);
        }
    }
}

fn end_and_reap(
    child: ActiveChild,
    state: &Arc<Mutex<SharedState>>,
    allow_graceful_eof: bool,
) {
    {
        let mut st = state.lock().unwrap();
        if st.active_child_gen == Some(child.generation) {
            st.active_child_gen = None;
            st.active_child_pid = None;
            st.active_writer_stats = None;
        }
    }
    child.shutdown_and_join(allow_graceful_eof);
}

fn supervisor_loop(
    spec: HelperSpec,
    state: Arc<Mutex<SharedState>>,
    rx: Receiver<SupervisorCmd>,
    tx_retry: Sender<SupervisorCmd>,
) {
    let mut current: Option<ActiveChild> = None;
    let mut next_gen: u64 = 1;
    let mut active_audio_id: Option<u64> = None;
    let mut last_started_id: u64 = 0;

    while let Ok(cmd) = rx.recv() {
        match cmd {
            SupervisorCmd::Shutdown => {
                if let Some(child) = current.take() {
                    end_and_reap(child, &state, true);
                }
                break;
            }
            SupervisorCmd::KillChild { child_gen } => {
                if current.as_ref().is_some_and(|c| c.generation == child_gen) {
                    if let Some(c) = current.take() {
                        end_and_reap(c, &state, false);
                    }
                    active_audio_id = None;
                }
            }
            SupervisorCmd::ChildExited { child_gen } => {
                if current.as_ref().is_some_and(|c| c.generation == child_gen) {
                    if let Some(c) = current.take() {
                        end_and_reap(c, &state, false);
                    }
                    active_audio_id = None;
                }
            }
            SupervisorCmd::Start { id, model } => {
                // Skip stale or already-started dictations (e.g. RetryStart ran first).
                if !is_current_starting(&state, id) || id <= last_started_id {
                    continue;
                }
                if start_or_reuse_child(
                    &spec,
                    &state,
                    &tx_retry,
                    &mut current,
                    &mut next_gen,
                    &mut active_audio_id,
                    id,
                    model,
                    false,
                ) {
                    last_started_id = id;
                }
            }
            SupervisorCmd::RetryStart {
                child_gen,
                id,
                model,
            } => {
                if !is_current_starting(&state, id) {
                    continue;
                }
                // Only retry for the exact child generation that exited; leave a newer child alone.
                if current.as_ref().is_some_and(|c| c.generation != child_gen) {
                    continue;
                }
                if let Some(old) = current.take() {
                    end_and_reap(old, &state, false);
                }
                if start_or_reuse_child(
                    &spec,
                    &state,
                    &tx_retry,
                    &mut current,
                    &mut next_gen,
                    &mut active_audio_id,
                    id,
                    model,
                    true,
                ) {
                    last_started_id = id;
                }
            }
            SupervisorCmd::Audio { id, frame } => {
                if active_audio_id == Some(id)
                    && let Some(ref child) = current
                {
                    // Reserve half the writer queue for control frames so audio never crowds
                    // out Start/Finish/Cancel.
                    if child.audio_queued.load(Ordering::Relaxed) < WRITER_QUEUE_CAP / 2 {
                        child.audio_queued.fetch_add(1, Ordering::Relaxed);
                        if child.try_send_frame(frame).is_err() {
                            child.audio_queued.fetch_sub(1, Ordering::Relaxed);
                        }
                    }
                }
            }
            SupervisorCmd::Finish { id } => {
                if active_audio_id == Some(id) {
                    active_audio_id = None;
                }
                let sent = current
                    .as_ref()
                    .and_then(|c| {
                        encode_client_frame(&ClientMessage::Finish { id })
                            .ok()
                            .map(|frame| c.try_send_frame(frame).is_ok())
                    })
                    .unwrap_or(false);
                if !sent {
                    if let Some(old) = current.take() {
                        end_and_reap(old, &state, false);
                    }
                    let mut st = state.lock().unwrap();
                    if matches!(st.stage, InternalStage::Converting { id: cid, .. } if cid == id) {
                        st.set_error(Phase::Failed, AwakeInstant::now());
                    }
                }
            }
            SupervisorCmd::Cancel { id } => {
                if active_audio_id == Some(id) {
                    active_audio_id = None;
                }
                let sent = current
                    .as_ref()
                    .and_then(|c| {
                        encode_client_frame(&ClientMessage::Cancel { id })
                            .ok()
                            .map(|frame| c.try_send_frame(frame).is_ok())
                    })
                    .unwrap_or(false);
                if !sent && let Some(old) = current.take() {
                    end_and_reap(old, &state, false);
                }
            }
        }
    }

    if let Some(child) = current.take() {
        end_and_reap(child, &state, true);
    }
}

fn is_current_starting(state: &Arc<Mutex<SharedState>>, id: u64) -> bool {
    let st = state.lock().unwrap();
    !st.shutting_down && matches!(st.stage, InternalStage::Starting { id: sid, .. } if sid == id)
}

#[allow(clippy::too_many_arguments)]
fn start_or_reuse_child(
    spec: &HelperSpec,
    state: &Arc<Mutex<SharedState>>,
    tx_retry: &Sender<SupervisorCmd>,
    current: &mut Option<ActiveChild>,
    next_gen: &mut u64,
    active_audio_id: &mut Option<u64>,
    id: u64,
    model: String,
    force_fresh: bool,
) -> bool {
    let start_frame = match encode_client_frame(&ClientMessage::Start {
        id,
        model: model.clone(),
        mic: spec.mic,
    }) {
        Ok(f) => f,
        Err(_) => {
            let mut st = state.lock().unwrap();
            if matches!(st.stage, InternalStage::Starting { id: sid, .. } if sid == id) {
                st.set_error(Phase::Failed, AwakeInstant::now());
            }
            return false;
        }
    };

    if !force_fresh && let Some(child) = current.as_mut() {
        let can_reuse = child.is_alive() && child.writer_tx.is_some();
        if can_reuse {
            match child.try_send_frame(start_frame.clone()) {
                Ok(()) => {
                    *active_audio_id = Some(id);
                    return true;
                }
                Err(TrySendError::Full(_)) | Err(TrySendError::Disconnected(_)) => {
                    // Old helper pipe closed or wedged: end and reap it before spawning fresh.
                }
            }
        }
    }

    // Always end and reap any previous helper before spawning a replacement so two never coexist.
    if let Some(old) = current.take() {
        end_and_reap(old, state, false);
    }

    if !is_current_starting(state, id) {
        return false;
    }

    // Spawn a fresh helper child; `spawn_active_child` registers `active_child_gen` before
    // starting `reader_loop` so an immediate child crash is never ignored.
    let child_gen = *next_gen;
    *next_gen += 1;

    match spawn_active_child(spec, child_gen, id, Arc::clone(state), tx_retry.clone()) {
        Ok(child) => {
            let queued = child.try_send_frame(start_frame).is_ok();
            if queued {
                *active_audio_id = Some(id);
                *current = Some(child);
                true
            } else {
                end_and_reap(child, state, false);
                *active_audio_id = None;
                let mut st = state.lock().unwrap();
                if matches!(st.stage, InternalStage::Starting { id: sid, .. } if sid == id) {
                    st.set_error(Phase::Failed, AwakeInstant::now());
                }
                false
            }
        }
        Err(_) => {
            *active_audio_id = None;
            let mut st = state.lock().unwrap();
            st.active_child_gen = None;
            st.active_child_pid = None;
            st.active_writer_stats = None;
            if matches!(st.stage, InternalStage::Starting { id: sid, .. } if sid == id) {
                st.set_error(Phase::Failed, AwakeInstant::now());
            }
            false
        }
    }
}

fn spawn_active_child(
    spec: &HelperSpec,
    child_gen: u64,
    start_id: u64,
    state: Arc<Mutex<SharedState>>,
    tx_retry: Sender<SupervisorCmd>,
) -> std::io::Result<ActiveChild> {
    let (spawned, stdin, stdout) = SpawnedChild::spawn(spec)?;
    let pid = spawned.pid();
    let child_slot = Arc::new(Mutex::new(Some(spawned)));

    let (writer_tx, writer_rx) = mpsc::sync_channel::<Vec<u8>>(WRITER_QUEUE_CAP);
    let audio_queued = Arc::new(AtomicUsize::new(0));
    let writer_queued = Arc::new(AtomicUsize::new(0));
    let writer_popped = Arc::new(AtomicUsize::new(0));

    // Register active child generation and PID BEFORE starting `reader_loop` so an
    // immediate startup crash is always attributed to this child.
    {
        let mut st = state.lock().unwrap();
        st.active_child_gen = Some(child_gen);
        st.active_child_pid = Some(pid);
        st.active_writer_stats = Some((Arc::clone(&writer_queued), Arc::clone(&writer_popped)));
        if let InternalStage::Starting {
            id: sid,
            reused_child,
            ..
        } = &mut st.stage
            && *sid == start_id
        {
            *reused_child = false;
        }
    }

    let writer_audio_queued = Arc::clone(&audio_queued);
    let writer_q = Arc::clone(&writer_queued);
    let writer_p = Arc::clone(&writer_popped);
    let writer_handle = thread::Builder::new()
        .name(format!("keytao-voice-in-{child_gen}"))
        .spawn(move || writer_loop(stdin, writer_rx, writer_audio_queued, writer_q, writer_p))
        .expect("failed to spawn keytao-voice writer thread");

    let reader_slot = Arc::clone(&child_slot);
    let reader_handle = thread::Builder::new()
        .name(format!("keytao-voice-out-{child_gen}"))
        .spawn(move || reader_loop(stdout, child_gen, reader_slot, state, tx_retry))
        .expect("failed to spawn keytao-voice reader thread");

    Ok(ActiveChild {
        generation: child_gen,
        child_slot,
        writer_tx: Some(writer_tx),
        audio_queued,
        writer_queued,
        writer_handle: Some(writer_handle),
        reader_handle: Some(reader_handle),
    })
}

fn writer_loop(
    mut stdin: ChildStdin,
    rx: Receiver<Vec<u8>>,
    audio_queued: Arc<AtomicUsize>,
    writer_queued: Arc<AtomicUsize>,
    writer_popped: Arc<AtomicUsize>,
) {
    while let Ok(frame) = rx.recv() {
        let _ = writer_queued.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |v| {
            Some(v.saturating_sub(1))
        });
        writer_popped.fetch_add(1, Ordering::Relaxed);
        if frame.first() == Some(&crate::protocol::FRAME_AUDIO) {
            let _ = audio_queued.fetch_update(Ordering::Relaxed, Ordering::Relaxed, |v| {
                Some(v.saturating_sub(1))
            });
        }
        if stdin.write_all(&frame).is_err() {
            break;
        }
        if stdin.flush().is_err() {
            break;
        }
    }
    // Dropping `stdin` closes the child's stdin pipe so Unix helpers exit cleanly.
}

fn reader_loop(
    mut stdout: ChildStdout,
    child_gen: u64,
    child_slot: Arc<Mutex<Option<SpawnedChild>>>,
    state: Arc<Mutex<SharedState>>,
    tx_retry: Sender<SupervisorCmd>,
) {
    let mut protocol_error = false;
    loop {
        match read_helper_frame(&mut stdout) {
            Ok(Some(msg)) => {
                let mut st = state.lock().unwrap();
                st.on_helper_message(child_gen, msg, AwakeInstant::now());
            }
            Ok(None) => break,
            Err(_) => {
                protocol_error = true;
                let mut slot = child_slot.lock().unwrap();
                if let Some(child) = slot.as_mut() {
                    child.kill();
                }
                break;
            }
        }
    }
    drop(stdout);

    // Reap the child process so no zombie is ever left behind.
    let exit_status = reap_child_slot(&child_slot, protocol_error);

    let retry = {
        let mut st = state.lock().unwrap();
        st.on_child_exited(child_gen, protocol_error, exit_status, AwakeInstant::now())
    };
    if let Some((id, model)) = retry {
        let _ = tx_retry.send(SupervisorCmd::RetryStart {
            child_gen,
            id,
            model,
        });
    } else {
        let _ = tx_retry.send(SupervisorCmd::ChildExited { child_gen });
    }
}

fn reap_child_slot(
    child_slot: &Arc<Mutex<Option<SpawnedChild>>>,
    kill_immediately: bool,
) -> Option<ExitStatus> {
    if kill_immediately {
        let mut slot = child_slot.lock().unwrap();
        if let Some(mut child) = slot.take() {
            child.kill();
            return child.wait().ok();
        }
        return None;
    }

    // Wait briefly for a clean exit after stdout closed; kill if it stays stuck.
    let deadline = Instant::now() + Duration::from_millis(100);
    loop {
        {
            let mut slot = child_slot.lock().unwrap();
            let child = slot.as_mut()?;
            match child.try_wait() {
                Ok(Some(status)) => {
                    slot.take();
                    return Some(status);
                }
                Ok(None) => {}
                Err(_) => {
                    slot.take();
                    return None;
                }
            }
        }
        if Instant::now() >= deadline {
            let mut slot = child_slot.lock().unwrap();
            if let Some(mut child) = slot.take() {
                child.kill();
                return child.wait().ok();
            }
            return None;
        }
        thread::sleep(Duration::from_millis(5));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn stale_retry_start_leaves_newer_child_alone() {
        let state = Arc::new(Mutex::new(SharedState::new()));
        let (tx, rx) = mpsc::channel();
        let tx_retry = tx.clone();

        // Use /bin/sleep on Unix to simulate a live child that writes nothing yet,
        // so `is_current_starting` stays true.
        let spec = HelperSpec {
            program: PathBuf::from("/bin/sleep"),
            args: vec!["60".into()],
            mic: true,
        };

        {
            let mut st = state.lock().unwrap();
            st.dictation = 1;
            st.stage = InternalStage::Starting {
                id: 1,
                model: "/fake/model.gguf".into(),
                started_at: AwakeInstant::now(),
                reused_child: false,
                retried_once: true,
            };
        }

        let state_sup = Arc::clone(&state);
        let handle = thread::spawn(move || supervisor_loop(spec, state_sup, rx, tx_retry));

        // 1. Spawn gen 1 for dictation 1.
        tx.send(SupervisorCmd::Start {
            id: 1,
            model: "/fake/model.gguf".into(),
        })
        .unwrap();

        let deadline = Instant::now() + Duration::from_secs(2);
        let pid1 = loop {
            if let Some(pid) = state.lock().unwrap().active_child_pid {
                break pid;
            }
            assert!(Instant::now() < deadline, "timed out waiting for gen 1");
            thread::sleep(Duration::from_millis(5));
        };
        assert_eq!(state.lock().unwrap().active_child_gen, Some(1));

        // 2. Send a stale RetryStart naming an older child_gen (0 != 1) while still Starting.
        tx.send(SupervisorCmd::RetryStart {
            child_gen: 0,
            id: 1,
            model: "/fake/model.gguf".into(),
        })
        .unwrap();
        // Send a no-op Cancel for a non-matching id or wait briefly so RetryStart is processed.
        thread::sleep(Duration::from_millis(80));

        {
            let st = state.lock().unwrap();
            assert_eq!(st.active_child_gen, Some(1), "newer child gen must be left alone");
            assert_eq!(st.active_child_pid, Some(pid1), "newer child pid must be left alone");
            assert_ne!(st.phase, Phase::Failed, "stale RetryStart must not fail dictation");
        }

        tx.send(SupervisorCmd::Shutdown).unwrap();
        handle.join().unwrap();
    }

    #[test]
    fn converting_heartbeats_extend_to_60s_total_and_silence_fails_at_15s() {
        // One base for all points in time: the Windows clock moves in steps of up to 15 ms.
        let base = AwakeInstant::now();
        let at = |secs: u64| AwakeInstant(base.0 + Duration::from_secs(secs));
        let mut st = SharedState::new();
        st.active_child_gen = Some(1);
        st.dictation = 1;
        st.stage = InternalStage::Listening {
            id: 1,
            last_frame_at: at(0),
        };
        st.phase = Phase::Listening;

        // Initial Converting at t0.
        st.on_helper_message(
            1,
            HelperMessage::Converting {
                id: 1,
                text: String::new(),
            },
            at(0),
        );
        assert_eq!(st.phase, Phase::Converting);

        // Repeated Converting frames every 10 s must keep Converting alive past 15 s up to 60 s.
        for secs in [10u64, 20, 30, 40, 50] {
            let now = at(secs);
            assert_eq!(
                st.advance_timeouts(now),
                None,
                "heartbeat at {secs}s must not time out"
            );
            assert_eq!(st.phase, Phase::Converting);
            st.on_helper_message(
                1,
                HelperMessage::Converting {
                    id: 1,
                    text: String::new(),
                },
                now,
            );
        }
        // At t0 + 59 s (9 s after last Converting, < 60 s total): still Converting.
        assert_eq!(st.advance_timeouts(at(59)), None);
        assert_eq!(st.phase, Phase::Converting);

        // Even with another heartbeat at 55 s, total 60 s cap must fail at t0 + 60 s.
        st.on_helper_message(
            1,
            HelperMessage::Converting {
                id: 1,
                text: String::new(),
            },
            at(55),
        );
        assert_eq!(
            st.advance_timeouts(at(60)),
            Some(1),
            "60 s total converting cap must kill helper and fail"
        );
        assert_eq!(st.phase, Phase::Failed);

        // Separate dictation: heartbeat at t0 + 10 s, then silence until t0 + 25 s -> 15 s idle fail.
        let mut st2 = SharedState::new();
        st2.active_child_gen = Some(2);
        st2.dictation = 2;
        st2.stage = InternalStage::Listening {
            id: 2,
            last_frame_at: at(0),
        };
        st2.phase = Phase::Listening;
        st2.on_helper_message(
            2,
            HelperMessage::Converting {
                id: 2,
                text: String::new(),
            },
            at(0),
        );
        st2.on_helper_message(
            2,
            HelperMessage::Converting {
                id: 2,
                text: String::new(),
            },
            at(10),
        );
        assert_eq!(st2.advance_timeouts(at(24)), None);
        assert_eq!(st2.phase, Phase::Converting);
        assert_eq!(
            st2.advance_timeouts(at(25)),
            Some(2),
            "15 s after last Converting frame must kill helper and fail"
        );
        assert_eq!(st2.phase, Phase::Failed);
    }

    #[test]
    fn error_after_recognized_words_delivers_them_once() {
        let now = AwakeInstant::now();
        for helper_dies in [true, false] {
            for (words, phase, delivered) in [
                ("你好", Phase::Hidden, Some("你好")),
                ("", Phase::Failed, None),
            ] {
                let mut st = SharedState::new();
                st.active_child_gen = Some(1);
                st.dictation = 1;
                st.stage = InternalStage::Listening { id: 1, last_frame_at: now };
                st.phase = Phase::Listening;
                st.text = words.into();
                if helper_dies {
                    st.on_child_exited(1, false, None, now);
                } else {
                    let code = ErrorCode::Failed;
                    st.on_helper_message(1, HelperMessage::Error { id: 1, code }, now);
                }
                assert_eq!(st.phase, phase);
                assert_eq!(st.completed_texts.pop_front().as_deref(), delivered);
                assert!(st.completed_texts.is_empty());
            }
        }
    }

    #[cfg(unix)]
    #[test]
    fn spawn_active_child_registers_gen_before_reader_starts() {
        let state = Arc::new(Mutex::new(SharedState::new()));
        let (tx_retry, _rx_retry) = mpsc::channel();
        {
            let mut st = state.lock().unwrap();
            st.dictation = 1;
            st.stage = InternalStage::Starting {
                id: 1,
                model: "/fake/model.gguf".into(),
                started_at: AwakeInstant::now(),
                reused_child: false,
                retried_once: true,
            };
        }
        let spec = HelperSpec {
            program: PathBuf::from("/usr/bin/false"),
            args: vec![],
            mic: true,
        };
        let child = spawn_active_child(&spec, 7, 1, Arc::clone(&state), tx_retry)
            .expect("spawn /usr/bin/false");
        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            if state.lock().unwrap().phase == Phase::Failed {
                break;
            }
            thread::sleep(Duration::from_millis(5));
        }
        let phase = state.lock().unwrap().phase;
        child.shutdown_and_join(false);
        assert_eq!(
            phase,
            Phase::Failed,
            "reader_loop must see active_child_gen set before it starts so immediate exit fails promptly"
        );
    }
}
