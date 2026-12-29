#![cfg_attr(windows, windows_subsystem = "windows")]

mod mic;

use std::io::{self, BufReader, BufWriter, ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, TryRecvError};
use std::thread;
use std::time::{Duration, Instant};

use keytao_speech::audio::{SAMPLE_RATE, rms_level};
use keytao_speech::{Error as SpeechError, Recognizer, Session, check_model};
use keytao_voice::{
    ClientMessage, ErrorCode, HelperMessage, join_text, read_client_frame, write_helper_frame,
};

use crate::mic::{AudioChunk, AudioStream, MicError, PendingMic, start_open_audio};

const IDLE_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_PRE_BUFFER_SAMPLES: usize = SAMPLE_RATE * 30; // 30 s
const SILENCE_AFTER_SPEECH_MS: u32 = 2_000;
const SILENCE_NO_SPEECH_MS: u32 = 6_000;
const LEVEL_UPDATE_INTERVAL: Duration = Duration::from_millis(25);
const CONVERTING_HEARTBEAT_INTERVAL: Duration = Duration::from_secs(1);
const LOOP_POLL_STEP: Duration = Duration::from_millis(10);
const STDIN_EOF_GRACE: Duration = Duration::from_millis(60);

const MIC_OPEN_TIMEOUT: Duration = Duration::from_secs(5);
const CLOSE_TIMEOUT: Duration = Duration::from_millis(500);
const FINISH_DRAIN_TIMEOUT: Duration = Duration::from_millis(300);
const NO_AUDIO_TIMEOUT: Duration = Duration::from_secs(3);
const MODEL_LOAD_TIMEOUT: Duration = Duration::from_secs(20);
const MAX_DICTATION_SECS: u64 = 5 * 60;
const MAX_DICTATION_SAMPLES: u64 = (SAMPLE_RATE as u64) * MAX_DICTATION_SECS;

#[derive(Clone, Copy)]
struct DictationLimits {
    mic_open_timeout: Duration,
    close_timeout: Duration,
    finish_drain_timeout: Duration,
    no_audio_timeout: Duration,
    model_load_timeout: Duration,
    converting_heartbeat: Duration,
    max_dictation_samples: u64,
    max_dictation_duration: Duration,
}

impl Default for DictationLimits {
    fn default() -> Self {
        Self {
            mic_open_timeout: MIC_OPEN_TIMEOUT,
            close_timeout: CLOSE_TIMEOUT,
            finish_drain_timeout: FINISH_DRAIN_TIMEOUT,
            no_audio_timeout: NO_AUDIO_TIMEOUT,
            model_load_timeout: MODEL_LOAD_TIMEOUT,
            converting_heartbeat: CONVERTING_HEARTBEAT_INTERVAL,
            max_dictation_samples: MAX_DICTATION_SAMPLES,
            max_dictation_duration: Duration::from_secs(MAX_DICTATION_SECS),
        }
    }
}

enum StdinEvent {
    Message(ClientMessage),
    Eof,
    ProtocolError,
}

enum DictationOutcome {
    Idle,
    NextStart { id: u64, model: String, mic: bool },
    ExitNow,
}

struct CachedModel {
    path: PathBuf,
    recognizer: Recognizer,
}

struct LoadingModel {
    path: PathBuf,
    rx: Receiver<Result<Recognizer, SpeechError>>,
}

enum ModelSlot {
    Empty,
    Loading(LoadingModel),
    Ready(Box<CachedModel>),
}

impl ModelSlot {
    /// Promotes a completed background load if ready without blocking.
    fn poll_idle(&mut self) {
        let done = match self {
            Self::Loading(loading) => match loading.rx.try_recv() {
                Ok(res) => Some((loading.path.clone(), Some(res))),
                Err(TryRecvError::Disconnected) => Some((loading.path.clone(), None)),
                Err(TryRecvError::Empty) => None,
            },
            _ => None,
        };
        if let Some((path, res)) = done {
            *self = match res {
                Some(Ok(recognizer)) => Self::Ready(Box::new(CachedModel { path, recognizer })),
                _ => Self::Empty,
            };
        }
    }

    fn has_validated_path(&self, path: &Path) -> bool {
        match self {
            Self::Ready(c) => c.path == path,
            Self::Loading(l) => l.path == path,
            Self::Empty => false,
        }
    }

    fn spawn_load(&mut self, path: PathBuf) {
        let (tx, rx) = mpsc::sync_channel(1);
        let load_path = path.clone();
        let _ = thread::Builder::new()
            .name("keytao-voice-load".into())
            .spawn(move || {
                let _ = tx.send(Recognizer::open(&load_path));
            });
        *self = Self::Loading(LoadingModel { path, rx });
    }
}

fn parse_args() -> Result<Option<PathBuf>, ()> {
    let mut args = std::env::args_os().skip(1);
    let mut wav_path: Option<PathBuf> = None;

    while let Some(arg) = args.next() {
        if arg == "--wav" {
            let allowed =
                cfg!(test) || std::env::var("KEYTAO_VOICE_TEST").as_deref() == Ok("1");
            if !allowed {
                return Err(());
            }
            let Some(file) = args.next() else {
                return Err(());
            };
            wav_path = Some(PathBuf::from(file));
        } else {
            return Err(());
        }
    }
    Ok(wav_path)
}

fn map_speech_open_error(err: &SpeechError) -> ErrorCode {
    match err {
        SpeechError::Io(e) if e.kind() == ErrorKind::NotFound => ErrorCode::NoModel,
        SpeechError::InvalidModel(_) | SpeechError::UnsupportedStructure(_) => ErrorCode::NoModel,
        _ => ErrorCode::Failed,
    }
}

fn map_mic_error(err: MicError) -> ErrorCode {
    match err {
        MicError::NoPermission => ErrorCode::NoPermission,
        MicError::NoMicrophone => ErrorCode::NoMicrophone,
        MicError::Failed => ErrorCode::Failed,
    }
}

fn send_frame<W: Write>(out: &mut W, msg: &HelperMessage) -> bool {
    write_helper_frame(out, msg).is_ok()
}

fn spawn_stdin_reader() -> Receiver<StdinEvent> {
    let (tx, rx) = mpsc::channel();
    let _ = thread::Builder::new()
        .name("keytao-voice-stdin".into())
        .spawn(move || {
            let stdin = io::stdin();
            let mut reader = BufReader::new(stdin.lock());
            loop {
                match read_client_frame(&mut reader) {
                    Ok(Some(msg)) => {
                        if tx.send(StdinEvent::Message(msg)).is_err() {
                            break;
                        }
                    }
                    Ok(None) => {
                        let _ = tx.send(StdinEvent::Eof);
                        // Give the main thread a brief window to release resources cleanly,
                        // then end the process unconditionally whatever main is blocked in.
                        thread::sleep(STDIN_EOF_GRACE);
                        std::process::exit(0);
                    }
                    Err(_) => {
                        let _ = tx.send(StdinEvent::ProtocolError);
                        thread::sleep(STDIN_EOF_GRACE);
                        std::process::exit(1);
                    }
                }
            }
        });
    rx
}

fn main() {
    let Ok(wav_override) = parse_args() else {
        std::process::exit(2);
    };

    let stdin_rx = spawn_stdin_reader();
    let mut out = BufWriter::new(io::stdout());
    let mut model_slot = ModelSlot::Empty;
    let mut last_id: u64 = 0;
    let mut idle_since = Instant::now();
    let mut pending_start: Option<(u64, String, bool)> = None;
    let limits = DictationLimits::default();

    loop {
        let (id, model, mic) = if let Some(next) = pending_start.take() {
            next
        } else {
            let elapsed = idle_since.elapsed();
            if elapsed >= IDLE_TIMEOUT {
                break;
            }
            match stdin_rx.recv_timeout(IDLE_TIMEOUT - elapsed) {
                Ok(StdinEvent::Message(ClientMessage::Start { id, model, mic })) => {
                    if id <= last_id {
                        continue;
                    }
                    (id, model, mic)
                }
                Ok(StdinEvent::Message(_)) => continue,
                Ok(StdinEvent::Eof | StdinEvent::ProtocolError)
                | Err(RecvTimeoutError::Disconnected)
                | Err(RecvTimeoutError::Timeout) => break,
            }
        };

        last_id = id;
        match run_dictation(
            id,
            model,
            mic,
            wav_override.as_deref(),
            &stdin_rx,
            &mut out,
            &mut model_slot,
            limits,
        ) {
            DictationOutcome::Idle => {
                idle_since = Instant::now();
            }
            DictationOutcome::NextStart { id, model, mic } => {
                if id > last_id {
                    pending_start = Some((id, model, mic));
                } else {
                    idle_since = Instant::now();
                }
            }
            DictationOutcome::ExitNow => {
                let _ = out.flush();
                std::process::exit(0);
            }
        }
    }

    drop(model_slot);
    let _ = out.flush();
}

enum OpenAudioResult {
    Ready(AudioStream),
    Outcome(DictationOutcome),
}

fn open_audio_bounded<W: Write>(
    id: u64,
    wav_override: Option<&Path>,
    stdin_rx: &Receiver<StdinEvent>,
    out: &mut W,
    limits: DictationLimits,
) -> OpenAudioResult {
    let mut pending: PendingMic = match start_open_audio(wav_override) {
        Ok(p) => p,
        Err(err) => {
            let _ = send_frame(
                out,
                &HelperMessage::Error {
                    id,
                    code: map_mic_error(err),
                },
            );
            return OpenAudioResult::Outcome(DictationOutcome::Idle);
        }
    };

    let deadline = Instant::now() + limits.mic_open_timeout;
    loop {
        if let Some(res) = pending.try_ready() {
            match res {
                Ok(stream) => return OpenAudioResult::Ready(stream),
                Err(err) => {
                    let _ = send_frame(
                        out,
                        &HelperMessage::Error {
                            id,
                            code: map_mic_error(err),
                        },
                    );
                    if !pending.cancel_and_wait(Duration::from_millis(200)) {
                        return OpenAudioResult::Outcome(DictationOutcome::ExitNow);
                    }
                    return OpenAudioResult::Outcome(DictationOutcome::Idle);
                }
            }
        }

        let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
            let _ = send_frame(
                out,
                &HelperMessage::Error {
                    id,
                    code: ErrorCode::NoMicrophone,
                },
            );
            if !pending.cancel_and_wait(Duration::from_millis(50)) {
                return OpenAudioResult::Outcome(DictationOutcome::ExitNow);
            }
            return OpenAudioResult::Outcome(DictationOutcome::Idle);
        };

        match stdin_rx.recv_timeout(rem.min(LOOP_POLL_STEP)) {
            Ok(StdinEvent::Message(ClientMessage::Cancel { id: cid })) if cid == id => {
                if !pending.cancel_and_wait(limits.close_timeout) {
                    return OpenAudioResult::Outcome(DictationOutcome::ExitNow);
                }
                return OpenAudioResult::Outcome(DictationOutcome::Idle);
            }
            Ok(StdinEvent::Message(ClientMessage::Start {
                id: nid,
                model: nm,
                mic: nmic,
            })) if nid > id => {
                if !pending.cancel_and_wait(limits.close_timeout) {
                    return OpenAudioResult::Outcome(DictationOutcome::ExitNow);
                }
                return OpenAudioResult::Outcome(DictationOutcome::NextStart {
                    id: nid,
                    model: nm,
                    mic: nmic,
                });
            }
            Ok(StdinEvent::Eof | StdinEvent::ProtocolError)
            | Err(RecvTimeoutError::Disconnected) => {
                let _ = pending.cancel_and_wait(Duration::from_millis(50));
                return OpenAudioResult::Outcome(DictationOutcome::ExitNow);
            }
            Ok(StdinEvent::Message(_)) | Err(RecvTimeoutError::Timeout) => {}
        }
    }
}

enum FinishTrigger {
    None,
    Finish,
    SilenceNoSpeech,
    NoAudioOrDeviceLost,
    ModelTimeout,
    ModelError(ErrorCode),
    Cancel,
    NextStart { id: u64, model: String, mic: bool },
    Exit,
}

struct AudioTrack<'a> {
    session: &'a Option<Session>,
    pre_buffer: &'a mut Vec<i16>,
    last_level: &'a mut f32,
    last_sample_at: &'a mut Instant,
    got_new_samples: &'a mut bool,
    total_samples: &'a mut u64,
}

impl AudioTrack<'_> {
    fn ingest(&mut self, samples: &[i16]) {
        if samples.is_empty() {
            return;
        }
        *self.last_sample_at = Instant::now();
        *self.got_new_samples = true;
        *self.total_samples = self.total_samples.saturating_add(samples.len() as u64);
        push_audio_samples(samples, self.session, self.pre_buffer, self.last_level);
    }
}

/// Polls `model_slot` without blocking. If the target model finished loading, creates `Session`
/// and flushes `pre_buffer`. If an older load for a different path finished, discards it and
/// begins loading `model_path` so at most one model load runs at a time.
fn poll_model_slot(
    model_slot: &mut ModelSlot,
    model_path: &Path,
    pre_buffer: &mut Vec<i16>,
) -> Result<Option<Session>, ErrorCode> {
    let event = match model_slot {
        ModelSlot::Loading(loading) => match loading.rx.try_recv() {
            Ok(res) => Some((loading.path.clone(), Some(res))),
            Err(TryRecvError::Disconnected) => Some((loading.path.clone(), None)),
            Err(TryRecvError::Empty) => None,
        },
        ModelSlot::Ready(c) if c.path == model_path => {
            let ModelSlot::Ready(cached) = std::mem::replace(model_slot, ModelSlot::Empty) else {
                unreachable!()
            };
            let s = Session::new(cached.recognizer);
            if !pre_buffer.is_empty() {
                s.push(pre_buffer);
                pre_buffer.clear();
                pre_buffer.shrink_to_fit();
            }
            return Ok(Some(s));
        }
        _ => None,
    };

    let Some((loaded_path, res)) = event else {
        return Ok(None);
    };
    *model_slot = ModelSlot::Empty;

    if loaded_path != model_path {
        // Older load for a different model finished: drop it and start the requested model now.
        model_slot.spawn_load(model_path.to_path_buf());
        return Ok(None);
    }

    match res {
        Some(Ok(recognizer)) => {
            let s = Session::new(recognizer);
            if !pre_buffer.is_empty() {
                s.push(pre_buffer);
                pre_buffer.clear();
                pre_buffer.shrink_to_fit();
            }
            Ok(Some(s))
        }
        Some(Err(err)) => Err(map_speech_open_error(&err)),
        None => Err(ErrorCode::Failed),
    }
}

#[allow(clippy::too_many_arguments)]
fn run_dictation<W: Write>(
    id: u64,
    model: String,
    mic: bool,
    wav_override: Option<&Path>,
    stdin_rx: &Receiver<StdinEvent>,
    out: &mut W,
    model_slot: &mut ModelSlot,
    limits: DictationLimits,
) -> DictationOutcome {
    if model.is_empty() {
        let _ = send_frame(
            out,
            &HelperMessage::Error {
                id,
                code: ErrorCode::NoModel,
            },
        );
        return DictationOutcome::Idle;
    }

    let model_path = PathBuf::from(&model);
    model_slot.poll_idle();

    // Fast header-only model check before opening the microphone.
    if !model_slot.has_validated_path(&model_path)
        && let Err(err) = check_model(&model_path)
    {
        let _ = send_frame(
            out,
            &HelperMessage::Error {
                id,
                code: map_speech_open_error(&err),
            },
        );
        return DictationOutcome::Idle;
    }

    // Open microphone BEFORE loading the full model so the first words are never lost.
    let mut audio_stream: Option<AudioStream> = if mic {
        match open_audio_bounded(id, wav_override, stdin_rx, out, limits) {
            OpenAudioResult::Ready(stream) => Some(stream),
            OpenAudioResult::Outcome(outcome) => return outcome,
        }
    } else {
        None
    };

    // Reuse cached recognizer, wait on an already-running load (one load at a time), or start one.
    let mut session: Option<Session> = None;
    match model_slot {
        ModelSlot::Ready(c) if c.path == model_path => {
            let ModelSlot::Ready(cached) = std::mem::replace(model_slot, ModelSlot::Empty) else {
                unreachable!()
            };
            session = Some(Session::new(cached.recognizer));
        }
        ModelSlot::Loading(_) => {
            // Keep the single in-flight load running; `poll_model_slot` uses it if paths match
            // or starts the new path right after it completes.
        }
        ModelSlot::Ready(_) | ModelSlot::Empty => {
            // Drop any different cached model first so two models are never resident at once.
            *model_slot = ModelSlot::Empty;
            model_slot.spawn_load(model_path.clone());
        }
    }

    if !send_frame(out, &HelperMessage::Ready { id }) {
        let deadline = Instant::now() + limits.close_timeout;
        let _ = close_resources_bounded(audio_stream, session, &model_path, model_slot, deadline);
        return DictationOutcome::ExitNow;
    }

    let ready_at = Instant::now();
    let mut pre_buffer: Vec<i16> = Vec::new();
    let mut last_fixed = String::new();
    let mut last_open = String::new();
    let mut last_level: f32 = 0.0;
    let mut last_heard = false;
    let mut last_update_sent = ready_at;
    let mut last_sample_at = ready_at;
    let mut got_new_samples = false;
    let mut total_samples: u64 = 0;

    let trigger = loop {
        // 1. Check if background model load has finished or timed out (20 s after ready).
        if session.is_none() {
            match poll_model_slot(model_slot, &model_path, &mut pre_buffer) {
                Ok(Some(s)) => session = Some(s),
                Ok(None) => {
                    if ready_at.elapsed() >= limits.model_load_timeout {
                        break FinishTrigger::ModelTimeout;
                    }
                }
                Err(code) => break FinishTrigger::ModelError(code),
            }
        }

        // 2. Drain microphone chunks (when `mic == true`).
        if let Some(stream) = &audio_stream {
            let mut device_lost = false;
            loop {
                match stream.rx.try_recv() {
                    Ok(AudioChunk::Samples(samples)) => {
                        let mut track = AudioTrack {
                            session: &session,
                            pre_buffer: &mut pre_buffer,
                            last_level: &mut last_level,
                            last_sample_at: &mut last_sample_at,
                            got_new_samples: &mut got_new_samples,
                            total_samples: &mut total_samples,
                        };
                        track.ingest(&samples);
                    }
                    Ok(AudioChunk::DeviceLost) | Err(TryRecvError::Disconnected) => {
                        device_lost = true;
                        break;
                    }
                    Err(TryRecvError::Empty) => break,
                }
            }
            if device_lost {
                break FinishTrigger::NoAudioOrDeviceLost;
            }
        }

        // 3. Drain session updates & check 2 s / 6 s sample-based end rules.
        //    Level always comes from live captured audio (`last_level`), never from `upd.level`.
        if let Some(sess) = session.as_mut() {
            let mut end_trigger = FinishTrigger::None;
            while let Some(upd) = sess.poll() {
                let text_or_heard_changed =
                    upd.fixed != last_fixed || upd.open != last_open || upd.heard != last_heard;
                last_fixed = upd.fixed;
                last_open = upd.open;
                last_heard = upd.heard;

                if text_or_heard_changed {
                    if !send_frame(
                        out,
                        &HelperMessage::Update {
                            id,
                            fixed: last_fixed.clone(),
                            open: last_open.clone(),
                            level: last_level,
                            heard: last_heard,
                        },
                    ) {
                        end_trigger = FinishTrigger::Exit;
                        break;
                    }
                    if got_new_samples {
                        last_update_sent = Instant::now();
                        got_new_samples = false;
                    }
                }

                if last_heard && upd.silence_ms >= SILENCE_AFTER_SPEECH_MS {
                    end_trigger = FinishTrigger::Finish;
                    break;
                }
                if !last_heard && upd.silence_ms >= SILENCE_NO_SPEECH_MS {
                    end_trigger = FinishTrigger::SilenceNoSpeech;
                    break;
                }
            }
            if !matches!(end_trigger, FinishTrigger::None) {
                break end_trigger;
            }
        }

        // 4. Send audio-driven level updates at ~40 Hz ONLY when new sound arrived.
        if got_new_samples && last_update_sent.elapsed() >= LEVEL_UPDATE_INTERVAL {
            if !send_frame(
                out,
                &HelperMessage::Update {
                    id,
                    fixed: last_fixed.clone(),
                    open: last_open.clone(),
                    level: last_level,
                    heard: last_heard,
                },
            ) {
                break FinishTrigger::Exit;
            }
            last_update_sent = Instant::now();
            got_new_samples = false;
        }

        // 5. End dictation on 3 s without new samples or at 5-minute maximum duration.
        if last_sample_at.elapsed() >= limits.no_audio_timeout {
            break FinishTrigger::NoAudioOrDeviceLost;
        }
        if total_samples >= limits.max_dictation_samples
            || ready_at.elapsed() >= limits.max_dictation_duration
        {
            break FinishTrigger::Finish;
        }

        // 6. Wait up to 20 ms for client frames (audio, finish, cancel, newer start, or EOF).
        match stdin_rx.recv_timeout(LOOP_POLL_STEP) {
            Ok(StdinEvent::Message(msg)) => {
                let mut track = AudioTrack {
                    session: &session,
                    pre_buffer: &mut pre_buffer,
                    last_level: &mut last_level,
                    last_sample_at: &mut last_sample_at,
                    got_new_samples: &mut got_new_samples,
                    total_samples: &mut total_samples,
                };
                if let Some(t) = handle_listening_client_msg(id, mic, msg, &mut track) {
                    break t;
                }
                // Drain any immediately queued stdin frames without sleeping.
                let mut follow_trigger = None;
                while let Ok(ev) = stdin_rx.try_recv() {
                    match ev {
                        StdinEvent::Message(m) => {
                            if let Some(t) = handle_listening_client_msg(id, mic, m, &mut track) {
                                follow_trigger = Some(t);
                                break;
                            }
                        }
                        StdinEvent::Eof | StdinEvent::ProtocolError => {
                            follow_trigger = Some(FinishTrigger::Exit);
                            break;
                        }
                    }
                }
                if let Some(t) = follow_trigger {
                    break t;
                }
            }
            Ok(StdinEvent::Eof | StdinEvent::ProtocolError)
            | Err(RecvTimeoutError::Disconnected) => {
                break FinishTrigger::Exit;
            }
            Err(RecvTimeoutError::Timeout) => {}
        }
    };

    let no_mic_if_empty = match trigger {
        FinishTrigger::Exit => {
            let deadline = Instant::now() + limits.close_timeout;
            let _ =
                close_resources_bounded(audio_stream, session, &model_path, model_slot, deadline);
            return DictationOutcome::ExitNow;
        }
        FinishTrigger::Cancel => {
            let deadline = Instant::now() + limits.close_timeout;
            if !close_resources_bounded(audio_stream, session, &model_path, model_slot, deadline) {
                return DictationOutcome::ExitNow;
            }
            return DictationOutcome::Idle;
        }
        FinishTrigger::NextStart {
            id: next_id,
            model: next_model,
            mic: next_mic,
        } => {
            let deadline = Instant::now() + limits.close_timeout;
            if !close_resources_bounded(audio_stream, session, &model_path, model_slot, deadline) {
                return DictationOutcome::ExitNow;
            }
            return DictationOutcome::NextStart {
                id: next_id,
                model: next_model,
                mic: next_mic,
            };
        }
        FinishTrigger::SilenceNoSpeech => {
            if !send_frame(
                out,
                &HelperMessage::Done {
                    id,
                    text: String::new(),
                },
            ) {
                return DictationOutcome::ExitNow;
            }
            let deadline = Instant::now() + limits.close_timeout;
            if !close_resources_bounded(audio_stream, session, &model_path, model_slot, deadline) {
                return DictationOutcome::ExitNow;
            }
            return DictationOutcome::Idle;
        }
        FinishTrigger::ModelTimeout => {
            let _ = send_frame(
                out,
                &HelperMessage::Error {
                    id,
                    code: ErrorCode::Failed,
                },
            );
            let deadline = Instant::now() + limits.close_timeout;
            if !close_resources_bounded(audio_stream, session, &model_path, model_slot, deadline) {
                return DictationOutcome::ExitNow;
            }
            return DictationOutcome::Idle;
        }
        FinishTrigger::ModelError(code) => {
            let _ = send_frame(out, &HelperMessage::Error { id, code });
            let deadline = Instant::now() + limits.close_timeout;
            if !close_resources_bounded(audio_stream, session, &model_path, model_slot, deadline) {
                return DictationOutcome::ExitNow;
            }
            return DictationOutcome::Idle;
        }
        FinishTrigger::NoAudioOrDeviceLost => {
            let has_text_or_speech =
                last_heard || !last_fixed.trim().is_empty() || !last_open.trim().is_empty();
            if !has_text_or_speech {
                let _ = send_frame(
                    out,
                    &HelperMessage::Error {
                        id,
                        code: ErrorCode::NoMicrophone,
                    },
                );
                let deadline = Instant::now() + limits.close_timeout;
                if !close_resources_bounded(
                    audio_stream,
                    session,
                    &model_path,
                    model_slot,
                    deadline,
                ) {
                    return DictationOutcome::ExitNow;
                }
                return DictationOutcome::Idle;
            }
            true
        }
        FinishTrigger::Finish | FinishTrigger::None => false,
    };

    // Drain any samples recorded up to the moment of `finish` (until channel closes, max 300 ms).
    if let Some(stream) = audio_stream.as_mut() {
        stream.request_finish();
        let drain_deadline = Instant::now() + limits.finish_drain_timeout;
        while let Some(rem) = drain_deadline.checked_duration_since(Instant::now()) {
            match stream.rx.recv_timeout(rem) {
                Ok(AudioChunk::Samples(samples)) => {
                    push_audio_samples(&samples, &session, &mut pre_buffer, &mut last_level);
                }
                Ok(AudioChunk::DeviceLost)
                | Err(RecvTimeoutError::Disconnected)
                | Err(RecvTimeoutError::Timeout) => break,
            }
        }
    }

    // Finishing / converting phase.
    let preview = join_text(&last_fixed, &last_open);
    if !send_frame(
        out,
        &HelperMessage::Converting {
            id,
            text: preview.clone(),
        },
    ) {
        let deadline = Instant::now() + limits.close_timeout;
        let _ = close_resources_bounded(audio_stream, session, &model_path, model_slot, deadline);
        return DictationOutcome::ExitNow;
    }
    let mut last_converting_sent = Instant::now();

    // If the model was still loading when finish arrived, wait while watching cancel/EOF/20 s cap
    // and repeating `converting` so the client knows the helper is still alive.
    while session.is_none() {
        match poll_model_slot(model_slot, &model_path, &mut pre_buffer) {
            Ok(Some(s)) => {
                session = Some(s);
                break;
            }
            Ok(None) => {
                if ready_at.elapsed() >= limits.model_load_timeout {
                    let _ = send_frame(
                        out,
                        &HelperMessage::Error {
                            id,
                            code: ErrorCode::Failed,
                        },
                    );
                    let deadline = Instant::now() + limits.close_timeout;
                    if !close_resources_bounded(
                        audio_stream,
                        None,
                        &model_path,
                        model_slot,
                        deadline,
                    ) {
                        return DictationOutcome::ExitNow;
                    }
                    return DictationOutcome::Idle;
                }
            }
            Err(code) => {
                let _ = send_frame(out, &HelperMessage::Error { id, code });
                let deadline = Instant::now() + limits.close_timeout;
                if !close_resources_bounded(audio_stream, None, &model_path, model_slot, deadline) {
                    return DictationOutcome::ExitNow;
                }
                return DictationOutcome::Idle;
            }
        }

        if last_converting_sent.elapsed() >= limits.converting_heartbeat {
            if !send_frame(
                out,
                &HelperMessage::Converting {
                    id,
                    text: preview.clone(),
                },
            ) {
                let deadline = Instant::now() + limits.close_timeout;
                let _ = close_resources_bounded(audio_stream, None, &model_path, model_slot, deadline);
                return DictationOutcome::ExitNow;
            }
            last_converting_sent = Instant::now();
        }

        match stdin_rx.recv_timeout(LOOP_POLL_STEP) {
            Ok(StdinEvent::Message(ClientMessage::Cancel { id: cid })) if cid == id => {
                let deadline = Instant::now() + limits.close_timeout;
                if !close_resources_bounded(audio_stream, None, &model_path, model_slot, deadline) {
                    return DictationOutcome::ExitNow;
                }
                return DictationOutcome::Idle;
            }
            Ok(StdinEvent::Message(ClientMessage::Start {
                id: nid,
                model: nm,
                mic: nmic,
            })) if nid > id => {
                let deadline = Instant::now() + limits.close_timeout;
                if !close_resources_bounded(audio_stream, None, &model_path, model_slot, deadline) {
                    return DictationOutcome::ExitNow;
                }
                return DictationOutcome::NextStart {
                    id: nid,
                    model: nm,
                    mic: nmic,
                };
            }
            Ok(StdinEvent::Eof | StdinEvent::ProtocolError)
            | Err(RecvTimeoutError::Disconnected) => {
                return DictationOutcome::ExitNow;
            }
            _ => {}
        }
    }

    let Some(mut sess) = session else {
        let _ = send_frame(
            out,
            &HelperMessage::Error {
                id,
                code: ErrorCode::Failed,
            },
        );
        return DictationOutcome::Idle;
    };

    // Run `sess.finish()` on a worker thread so stdin Cancel / NextStart / EOF and
    // periodic `converting` heartbeats are handled without blocking the main loop.
    let cancel_handle = sess.cancel_handle();
    drive_finish_wait(
        id,
        &preview,
        no_mic_if_empty,
        audio_stream,
        stdin_rx,
        out,
        &model_path,
        model_slot,
        limits,
        &mut last_converting_sent,
        move || {
            let (finish_tx, finish_rx) = mpsc::sync_channel(1);
            thread::Builder::new()
                .name("keytao-voice-finish".into())
                .spawn(move || {
                    let res = sess.finish();
                    let rec = sess.into_recognizer();
                    let _ = finish_tx.send((res, Some(rec)));
                })?;
            Ok(FinishTask {
                rx: finish_rx,
                cancel: move || cancel_handle.cancel(),
            })
        },
    )
}

type FinishWorkerResult = (Result<String, SpeechError>, Option<Recognizer>);

struct FinishTask<C> {
    rx: Receiver<FinishWorkerResult>,
    cancel: C,
}

#[allow(clippy::too_many_arguments)]
fn drive_finish_wait<W: Write, F, C>(
    id: u64,
    preview: &str,
    no_mic_if_empty: bool,
    mut audio_stream: Option<AudioStream>,
    stdin_rx: &Receiver<StdinEvent>,
    out: &mut W,
    model_path: &Path,
    model_slot: &mut ModelSlot,
    limits: DictationLimits,
    last_converting_sent: &mut Instant,
    spawn_finish: F,
) -> DictationOutcome
where
    F: FnOnce() -> io::Result<FinishTask<C>>,
    C: FnOnce(),
{
    let FinishTask {
        rx: finish_rx,
        cancel: cancel_finish,
    } = match spawn_finish() {
        Ok(task) => task,
        Err(_) => {
            let send_ok = send_frame(
                out,
                &HelperMessage::Error {
                    id,
                    code: ErrorCode::Failed,
                },
            );
            if !send_ok {
                return DictationOutcome::ExitNow;
            }
            if let Some(stream) = audio_stream.take()
                && !stream.close(limits.close_timeout)
            {
                return DictationOutcome::ExitNow;
            }
            return DictationOutcome::Idle;
        }
    };

    // No hard deadline inside the helper: the client owns timeout policy (15 s since last
    // `converting` heartbeat, 60 s total awake time) and closes stdin or kills on expiry.
    let finish_res = loop {
        match finish_rx.try_recv() {
            Ok((res, recognizer)) => {
                if let Some(rec) = recognizer {
                    *model_slot = ModelSlot::Ready(Box::new(CachedModel {
                        path: model_path.to_path_buf(),
                        recognizer: rec,
                    }));
                }
                break Some(res);
            }
            Err(TryRecvError::Disconnected) => break None,
            Err(TryRecvError::Empty) => {}
        }

        if last_converting_sent.elapsed() >= limits.converting_heartbeat {
            if !send_frame(
                out,
                &HelperMessage::Converting {
                    id,
                    text: preview.to_string(),
                },
            ) {
                cancel_finish();
                let deadline = Instant::now() + limits.close_timeout;
                let _ = close_resources_bounded(audio_stream, None, model_path, model_slot, deadline);
                return DictationOutcome::ExitNow;
            }
            *last_converting_sent = Instant::now();
        }

        match stdin_rx.recv_timeout(LOOP_POLL_STEP) {
            Ok(StdinEvent::Message(ClientMessage::Cancel { id: cid })) if cid == id => {
                return finish_cancelled_converting(
                    cancel_finish,
                    audio_stream,
                    finish_rx,
                    model_path,
                    model_slot,
                    limits.close_timeout,
                    DictationOutcome::Idle,
                );
            }
            Ok(StdinEvent::Message(ClientMessage::Start {
                id: nid,
                model: nm,
                mic: nmic,
            })) if nid > id => {
                return finish_cancelled_converting(
                    cancel_finish,
                    audio_stream,
                    finish_rx,
                    model_path,
                    model_slot,
                    limits.close_timeout,
                    DictationOutcome::NextStart {
                        id: nid,
                        model: nm,
                        mic: nmic,
                    },
                );
            }
            Ok(StdinEvent::Eof | StdinEvent::ProtocolError)
            | Err(RecvTimeoutError::Disconnected) => {
                cancel_finish();
                if let Some(stream) = audio_stream.as_ref() {
                    stream.request_cancel();
                }
                return DictationOutcome::ExitNow;
            }
            Ok(StdinEvent::Message(_)) | Err(RecvTimeoutError::Timeout) => {}
        }
    };

    // Check whether cancel / EOF / newer start arrived right as `finish()` returned.
    while let Ok(ev) = stdin_rx.try_recv() {
        match ev {
            StdinEvent::Eof | StdinEvent::ProtocolError => return DictationOutcome::ExitNow,
            StdinEvent::Message(ClientMessage::Cancel { id: cid }) if cid == id => {
                let deadline = Instant::now() + limits.close_timeout;
                if !close_resources_bounded(audio_stream, None, model_path, model_slot, deadline) {
                    return DictationOutcome::ExitNow;
                }
                return DictationOutcome::Idle;
            }
            StdinEvent::Message(ClientMessage::Start {
                id: nid,
                model: nm,
                mic: nmic,
            }) if nid > id => {
                let deadline = Instant::now() + limits.close_timeout;
                if !close_resources_bounded(audio_stream, None, model_path, model_slot, deadline) {
                    return DictationOutcome::ExitNow;
                }
                return DictationOutcome::NextStart {
                    id: nid,
                    model: nm,
                    mic: nmic,
                };
            }
            StdinEvent::Message(_) => {}
        }
    }

    // Send `done` (or `error`) FIRST, then ensure microphone is closed within 500 ms or exit.
    let send_ok = match finish_res {
        Some(Ok(text)) => {
            if no_mic_if_empty && text.trim().is_empty() {
                send_frame(
                    out,
                    &HelperMessage::Error {
                        id,
                        code: ErrorCode::NoMicrophone,
                    },
                )
            } else {
                send_frame(out, &HelperMessage::Done { id, text })
            }
        }
        Some(Err(SpeechError::Cancelled)) => true,
        Some(Err(_)) | None => send_frame(
            out,
            &HelperMessage::Error {
                id,
                code: ErrorCode::Failed,
            },
        ),
    };
    if !send_ok {
        return DictationOutcome::ExitNow;
    }

    if let Some(stream) = audio_stream.take()
        && !stream.close(limits.close_timeout)
    {
        return DictationOutcome::ExitNow;
    }

    DictationOutcome::Idle
}

fn finish_cancelled_converting<C: FnOnce()>(
    cancel_finish: C,
    mut audio_stream: Option<AudioStream>,
    finish_rx: Receiver<FinishWorkerResult>,
    model_path: &Path,
    model_slot: &mut ModelSlot,
    close_timeout: Duration,
    on_clean: DictationOutcome,
) -> DictationOutcome {
    cancel_finish();
    let deadline = Instant::now() + close_timeout;
    if let Some(stream) = audio_stream.take() {
        stream.request_cancel();
        let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
            return DictationOutcome::ExitNow;
        };
        if !stream.close(rem) {
            return DictationOutcome::ExitNow;
        }
    }
    let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
        return DictationOutcome::ExitNow;
    };
    match finish_rx.recv_timeout(rem) {
        Ok((_, Some(recognizer))) => {
            *model_slot = ModelSlot::Ready(Box::new(CachedModel {
                path: model_path.to_path_buf(),
                recognizer,
            }));
            on_clean
        }
        Ok((_, None)) => on_clean,
        Err(_) => DictationOutcome::ExitNow,
    }
}

fn close_resources_bounded(
    mut audio_stream: Option<AudioStream>,
    session: Option<Session>,
    model_path: &Path,
    model_slot: &mut ModelSlot,
    deadline: Instant,
) -> bool {
    if let Some(stream) = audio_stream.as_ref() {
        stream.request_cancel();
    }
    let reclaim_rx = session.map(|sess| {
        sess.cancel();
        let (tx, rx) = mpsc::sync_channel(1);
        let _ = thread::Builder::new()
            .name("keytao-voice-reclaim".into())
            .spawn(move || {
                let rec = sess.into_recognizer();
                let _ = tx.send(rec);
            });
        rx
    });

    if let Some(stream) = audio_stream.take() {
        let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
            return false;
        };
        if !stream.close(rem) {
            return false;
        }
    }

    if let Some(rx) = reclaim_rx {
        let Some(rem) = deadline.checked_duration_since(Instant::now()) else {
            return false;
        };
        match rx.recv_timeout(rem) {
            Ok(recognizer) => {
                *model_slot = ModelSlot::Ready(Box::new(CachedModel {
                    path: model_path.to_path_buf(),
                    recognizer,
                }));
            }
            Err(_) => return false,
        }
    }

    true
}

fn push_audio_samples(
    samples: &[i16],
    session: &Option<Session>,
    pre_buffer: &mut Vec<i16>,
    last_level: &mut f32,
) {
    if samples.is_empty() {
        return;
    }
    *last_level = rms_level(samples);
    if let Some(sess) = session {
        sess.push(samples);
    } else {
        let remaining = MAX_PRE_BUFFER_SAMPLES.saturating_sub(pre_buffer.len());
        if remaining > 0 {
            let take = remaining.min(samples.len());
            pre_buffer.extend_from_slice(&samples[..take]);
        }
    }
}

fn handle_listening_client_msg(
    id: u64,
    mic: bool,
    msg: ClientMessage,
    track: &mut AudioTrack<'_>,
) -> Option<FinishTrigger> {
    match msg {
        ClientMessage::Audio(samples) => {
            if !mic {
                track.ingest(&samples);
            }
            None
        }
        ClientMessage::Finish { id: fid } if fid == id => Some(FinishTrigger::Finish),
        ClientMessage::Cancel { id: cid } if cid == id => Some(FinishTrigger::Cancel),
        ClientMessage::Start {
            id: nid,
            model,
            mic: nmic,
        } if nid > id => Some(FinishTrigger::NextStart {
            id: nid,
            model,
            mic: nmic,
        }),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use keytao_voice::read_helper_frame;
    use std::io::Cursor;

    fn decode_all_frames(buf: &[u8]) -> Vec<HelperMessage> {
        let mut cursor = Cursor::new(buf);
        let mut out = Vec::new();
        while let Ok(Some(msg)) = read_helper_frame(&mut cursor) {
            out.push(msg);
        }
        out
    }

    #[test]
    fn model_not_loaded_timeout_emits_error_failed() {
        let model_path = PathBuf::from("/fake/stuck-model.gguf");
        // Keep sender alive so the model load never completes.
        let (_model_tx, model_rx) = mpsc::sync_channel::<Result<Recognizer, SpeechError>>(1);
        let mut model_slot = ModelSlot::Loading(LoadingModel {
            path: model_path.clone(),
            rx: model_rx,
        });

        let (stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();
        // Feed audio samples periodically so the 3 s no-audio timeout does not trigger first.
        let feeder = thread::spawn(move || {
            for _ in 0..20 {
                if stdin_tx
                    .send(StdinEvent::Message(ClientMessage::Audio(vec![100i16; 320])))
                    .is_err()
                {
                    break;
                }
                thread::sleep(Duration::from_millis(20));
            }
        });

        let mut out = Vec::new();
        let limits = DictationLimits {
            model_load_timeout: Duration::from_millis(120),
            no_audio_timeout: Duration::from_secs(3),
            ..DictationLimits::default()
        };

        let outcome = run_dictation(
            1,
            model_path.to_string_lossy().into_owned(),
            false,
            None,
            &stdin_rx,
            &mut out,
            &mut model_slot,
            limits,
        );
        assert!(matches!(outcome, DictationOutcome::Idle));
        drop(stdin_rx);
        let _ = feeder.join();

        let frames = decode_all_frames(&out);
        assert!(matches!(frames.first(), Some(HelperMessage::Ready { id: 1 })));
        assert!(matches!(
            frames.last(),
            Some(HelperMessage::Error {
                id: 1,
                code: ErrorCode::Failed
            })
        ));
    }

    #[test]
    fn no_audio_sends_zero_updates_and_errors_no_microphone() {
        let model_path = PathBuf::from("/fake/no-audio-model.gguf");
        let (_model_tx, model_rx) = mpsc::sync_channel::<Result<Recognizer, SpeechError>>(1);
        let mut model_slot = ModelSlot::Loading(LoadingModel {
            path: model_path.clone(),
            rx: model_rx,
        });

        let (_stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();
        let mut out = Vec::new();
        let limits = DictationLimits {
            no_audio_timeout: Duration::from_millis(500),
            model_load_timeout: Duration::from_secs(20),
            ..DictationLimits::default()
        };

        let outcome = run_dictation(
            2,
            model_path.to_string_lossy().into_owned(),
            false,
            None,
            &stdin_rx,
            &mut out,
            &mut model_slot,
            limits,
        );
        assert!(matches!(outcome, DictationOutcome::Idle));

        let frames = decode_all_frames(&out);
        assert_eq!(
            frames,
            vec![
                HelperMessage::Ready { id: 2 },
                HelperMessage::Error {
                    id: 2,
                    code: ErrorCode::NoMicrophone,
                },
            ],
            "must emit zero Update frames when no audio arrives"
        );
    }

    #[test]
    fn quick_cancel_and_restart_reuses_running_model_load() {
        let model_path = PathBuf::from("/fake/shared-load.gguf");
        let (_model_tx, model_rx) = mpsc::sync_channel::<Result<Recognizer, SpeechError>>(1);
        let mut model_slot = ModelSlot::Loading(LoadingModel {
            path: model_path.clone(),
            rx: model_rx,
        });

        let (stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();
        stdin_tx
            .send(StdinEvent::Message(ClientMessage::Cancel { id: 1 }))
            .unwrap();

        let mut out = Vec::new();
        let outcome = run_dictation(
            1,
            model_path.to_string_lossy().into_owned(),
            false,
            None,
            &stdin_rx,
            &mut out,
            &mut model_slot,
            DictationLimits::default(),
        );
        assert!(matches!(outcome, DictationOutcome::Idle));
        // The single running load must still be in `model_slot` for the next Start to reuse.
        assert!(
            matches!(&model_slot, ModelSlot::Loading(l) if l.path == model_path),
            "running model load must be preserved across quick cancel"
        );
    }

    #[test]
    fn max_dictation_cap_triggers_converting() {
        let model_path = PathBuf::from("/fake/max-dur.gguf");
        let (model_tx, model_rx) = mpsc::sync_channel::<Result<Recognizer, SpeechError>>(1);
        let mut model_slot = ModelSlot::Loading(LoadingModel {
            path: model_path.clone(),
            rx: model_rx,
        });

        let (stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();
        // Push samples exceeding the configured max_dictation_samples cap, then drop model_tx
        // so converting terminates cleanly once triggered.
        let feeder = thread::spawn(move || {
            let _ = stdin_tx.send(StdinEvent::Message(ClientMessage::Audio(vec![100i16; 640])));
            thread::sleep(Duration::from_millis(60));
            drop(model_tx);
        });

        let mut out = Vec::new();
        let limits = DictationLimits {
            max_dictation_samples: 640,
            ..DictationLimits::default()
        };

        let _ = run_dictation(
            3,
            model_path.to_string_lossy().into_owned(),
            false,
            None,
            &stdin_rx,
            &mut out,
            &mut model_slot,
            limits,
        );
        let _ = feeder.join();

        let frames = decode_all_frames(&out);
        assert!(
            frames
                .iter()
                .any(|f| matches!(f, HelperMessage::Converting { id: 3, .. })),
            "hitting max_dictation_samples must enter Converting like after a pause, got {frames:?}"
        );
    }

    #[test]
    fn converting_repeats_frame_about_once_per_second() {
        let model_path = PathBuf::from("/fake/slow-converting.gguf");
        let (model_tx, model_rx) = mpsc::sync_channel::<Result<Recognizer, SpeechError>>(1);
        let mut model_slot = ModelSlot::Loading(LoadingModel {
            path: model_path.clone(),
            rx: model_rx,
        });

        let (stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();
        stdin_tx
            .send(StdinEvent::Message(ClientMessage::Finish { id: 4 }))
            .unwrap();
        let feeder = thread::spawn(move || {
            // Stay in Converting for ~2.3 s so at least 2 repeated Converting frames must be sent.
            thread::sleep(Duration::from_millis(2300));
            drop(model_tx);
        });

        let mut out = Vec::new();
        let outcome = run_dictation(
            4,
            model_path.to_string_lossy().into_owned(),
            false,
            None,
            &stdin_rx,
            &mut out,
            &mut model_slot,
            DictationLimits::default(),
        );
        drop(stdin_tx);
        let _ = feeder.join();

        assert!(matches!(outcome, DictationOutcome::Idle));
        let frames = decode_all_frames(&out);
        let converting_count = frames
            .iter()
            .filter(|f| matches!(f, HelperMessage::Converting { id: 4, .. }))
            .count();
        assert!(
            converting_count >= 3,
            "expected initial Converting + ~1/s repeats (>=3 frames in 2.3s), got {converting_count}: {frames:?}"
        );
        assert!(matches!(
            frames.last(),
            Some(HelperMessage::Error {
                id: 4,
                code: ErrorCode::Failed
            })
        ));
    }

    #[test]
    fn finish_wait_repeats_converting_and_delivers_done() {
        let model_path = PathBuf::from("/fake/finish-hb.gguf");
        let mut model_slot = ModelSlot::Empty;
        let (_stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();
        let mut out = Vec::new();
        let mut last_sent = Instant::now();
        let limits = DictationLimits {
            converting_heartbeat: Duration::from_millis(35),
            ..DictationLimits::default()
        };

        let outcome = drive_finish_wait(
            5,
            "partial",
            false,
            None,
            &stdin_rx,
            &mut out,
            &model_path,
            &mut model_slot,
            limits,
            &mut last_sent,
            || {
                let (tx, rx) = mpsc::sync_channel(1);
                thread::spawn(move || {
                    // Far longer than three heartbeats: Windows timers and busy CI machines are coarse.
                    thread::sleep(Duration::from_millis(1000));
                    let _ = tx.send((Ok("final text".to_string()), None));
                });
                Ok(FinishTask { rx, cancel: || {} })
            },
        );
        assert!(matches!(outcome, DictationOutcome::Idle));
        let frames = decode_all_frames(&out);
        let repeats = frames
            .iter()
            .filter(|f| {
                matches!(
                    f,
                    HelperMessage::Converting { id: 5, text } if text == "partial"
                )
            })
            .count();
        assert!(
            repeats >= 3,
            "expected >=3 Converting heartbeats while finish runs, got {repeats}: {frames:?}"
        );
        assert_eq!(
            frames.last(),
            Some(&HelperMessage::Done {
                id: 5,
                text: "final text".into(),
            })
        );
    }

    #[test]
    fn finish_thread_spawn_error_and_panic_emit_error_failed() {
        let model_path = PathBuf::from("/fake/finish-err.gguf");
        let mut model_slot = ModelSlot::Empty;
        let (_stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();

        // 1. Thread cannot be started -> Error::Failed, never silent end.
        let mut out_spawn = Vec::new();
        let mut last_sent = Instant::now();
        let outcome1 = drive_finish_wait(
            6,
            "preview",
            false,
            None,
            &stdin_rx,
            &mut out_spawn,
            &model_path,
            &mut model_slot,
            DictationLimits::default(),
            &mut last_sent,
            || -> io::Result<FinishTask<fn()>> { Err(io::Error::other("simulated spawn failure")) },
        );
        assert!(matches!(outcome1, DictationOutcome::Idle));
        assert_eq!(
            decode_all_frames(&out_spawn),
            vec![HelperMessage::Error {
                id: 6,
                code: ErrorCode::Failed,
            }]
        );

        // 2. Finish worker thread panics / dies -> Error::Failed, never silent end.
        let mut out_panic = Vec::new();
        let mut last_sent2 = Instant::now();
        let outcome2 = drive_finish_wait(
            7,
            "preview",
            false,
            None,
            &stdin_rx,
            &mut out_panic,
            &model_path,
            &mut model_slot,
            DictationLimits::default(),
            &mut last_sent2,
            || {
                let (tx, rx) = mpsc::sync_channel::<FinishWorkerResult>(1);
                thread::spawn(move || {
                    let _keep = tx;
                    panic!("simulated worker crash");
                });
                Ok(FinishTask { rx, cancel: || {} })
            },
        );
        assert!(matches!(outcome2, DictationOutcome::Idle));
        assert_eq!(
            decode_all_frames(&out_panic),
            vec![HelperMessage::Error {
                id: 7,
                code: ErrorCode::Failed,
            }]
        );
    }

    #[test]
    fn finish_cancel_and_eof_stop_computation_without_leaking_result() {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};

        let model_path = PathBuf::from("/fake/cancel-converting.gguf");
        let mut model_slot = ModelSlot::Empty;

        // 1. Cancel during converting invokes cancel handle immediately, waits for the cancelled
        //    worker to hand back cleanly, emits zero frames, and returns Idle.
        let (stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();
        let cancelled = Arc::new(AtomicBool::new(false));
        let cancelled_w = Arc::clone(&cancelled);
        let cancelled_cb = Arc::clone(&cancelled);
        let mut out = Vec::new();
        let mut last_sent = Instant::now();
        let sender = thread::spawn(move || {
            thread::sleep(Duration::from_millis(25));
            let _ = stdin_tx.send(StdinEvent::Message(ClientMessage::Cancel { id: 8 }));
        });
        let t0 = Instant::now();
        let outcome = drive_finish_wait(
            8,
            "preview",
            false,
            None,
            &stdin_rx,
            &mut out,
            &model_path,
            &mut model_slot,
            DictationLimits::default(),
            &mut last_sent,
            || {
                let (tx, rx) = mpsc::sync_channel(1);
                thread::spawn(move || {
                    let deadline = Instant::now() + Duration::from_secs(5);
                    while !cancelled_w.load(Ordering::Acquire) && Instant::now() < deadline {
                        thread::sleep(Duration::from_millis(5));
                    }
                    let res = if cancelled_w.load(Ordering::Acquire) {
                        Err(SpeechError::Cancelled)
                    } else {
                        Ok("stale text".into())
                    };
                    let _ = tx.send((res, None));
                });
                Ok(FinishTask {
                    rx,
                    cancel: move || cancelled_cb.store(true, Ordering::Release),
                })
            },
        );
        let elapsed = t0.elapsed();
        let _ = sender.join();
        assert!(matches!(outcome, DictationOutcome::Idle));
        assert!(cancelled.load(Ordering::Acquire), "cancel handle must be called");
        assert!(decode_all_frames(&out).is_empty(), "must emit no result after cancel");
        assert!(elapsed < Duration::from_millis(300), "cancel took {elapsed:?}");

        // 2. Stdin EOF during converting invokes cancel handle and returns ExitNow immediately
        //    without waiting for a still-running worker.
        let (stdin_tx2, stdin_rx2) = mpsc::channel::<StdinEvent>();
        let cancelled2 = Arc::new(AtomicBool::new(false));
        let cancelled2_cb = Arc::clone(&cancelled2);
        let mut out2 = Vec::new();
        let mut last_sent2 = Instant::now();
        let _ = stdin_tx2.send(StdinEvent::Eof);
        let t1 = Instant::now();
        let (_hold_tx, never_rx) = mpsc::sync_channel::<FinishWorkerResult>(1);
        let outcome2 = drive_finish_wait(
            9,
            "preview",
            false,
            None,
            &stdin_rx2,
            &mut out2,
            &model_path,
            &mut model_slot,
            DictationLimits::default(),
            &mut last_sent2,
            move || {
                Ok(FinishTask {
                    rx: never_rx,
                    cancel: move || cancelled2_cb.store(true, Ordering::Release),
                })
            },
        );
        let eof_elapsed = t1.elapsed();
        assert!(matches!(outcome2, DictationOutcome::ExitNow));
        assert!(cancelled2.load(Ordering::Acquire), "EOF must also invoke cancel handle");
        assert!(decode_all_frames(&out2).is_empty());
        assert!(
            eof_elapsed < Duration::from_millis(100),
            "EOF must not wait for computation, took {eof_elapsed:?}"
        );
    }

    #[test]
    fn finish_takeover_keeps_converting_alive_and_replaces_preview_text() {
        let model_path = PathBuf::from("/fake/tinyasr/0123456789abcdef/tinyasr.json");
        let mut model_slot = ModelSlot::Empty;
        let (_stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();
        let mut out = Vec::new();
        let mut last_sent = Instant::now();
        let limits = DictationLimits {
            converting_heartbeat: Duration::from_millis(30),
            ..DictationLimits::default()
        };

        // Simulates an end-of-dictation TinyASR language takeover: a second pack is loaded and
        // the recording is recognized again, returning text that completely replaces the preview.
        let outcome = drive_finish_wait(
            10,
            "错误语言的旧预览文字",
            false,
            None,
            &stdin_rx,
            &mut out,
            &model_path,
            &mut model_slot,
            limits,
            &mut last_sent,
            || {
                let (tx, rx) = mpsc::sync_channel(1);
                thread::spawn(move || {
                    thread::sleep(Duration::from_millis(160));
                    let _ = tx.send((Ok("hello".to_string()), None));
                });
                Ok(FinishTask { rx, cancel: || {} })
            },
        );
        assert!(matches!(outcome, DictationOutcome::Idle));
        let frames = decode_all_frames(&out);
        let heartbeats = frames
            .iter()
            .filter(|f| matches!(f, HelperMessage::Converting { id: 10, .. }))
            .count();
        assert!(
            heartbeats >= 3,
            "expected >=3 Converting heartbeats during takeover, got {heartbeats}: {frames:?}"
        );
        assert_eq!(
            frames.last(),
            Some(&HelperMessage::Done {
                id: 10,
                text: "hello".into(),
            })
        );
    }

    #[test]
    fn run_dictation_precheck_accepts_tinyasr_config_and_keeps_heartbeat_during_stall() {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!(
            "keytao-helper-tinyasr-run-{}-{now}",
            std::process::id()
        ));
        let models_root = root.join("speech-models");
        for (rel, payload) in [
            ("tinyasr-zh/v1/zh.tzf", b"TZF".as_slice()),
            ("tinyasr-lid/v1/tinylid.bin", b"TLID"),
            ("tinyasr-vad/v1/silero_vad.onnx", b""),
        ] {
            let p = models_root.join(rel);
            std::fs::create_dir_all(p.parent().unwrap()).unwrap();
            let mut file = payload.to_vec();
            file.resize(64, 0);
            std::fs::write(&p, file).unwrap();
        }
        let cfg_path = models_root.join("tinyasr/0123456789abcdef/tinyasr.json");
        std::fs::create_dir_all(cfg_path.parent().unwrap()).unwrap();
        std::fs::write(
            &cfg_path,
            r#"{"format":"tinyasr-config-1","languages":[{"id":"zh","code":"zh-Hans","lid":"zh","pack":"tinyasr-zh/v1/zh.tzf"}],"lid":"tinyasr-lid/v1/tinylid.bin","vad":"tinyasr-vad/v1/silero_vad.onnx"}"#,
        )
        .unwrap();

        // Pre-check accepts the config and emits Ready + periodic Update heartbeats while audio
        // arrives even if recognition has not emitted an update yet (e.g. cold load / takeover).
        let (_model_tx, model_rx) = mpsc::sync_channel::<Result<Recognizer, SpeechError>>(1);
        let mut model_slot = ModelSlot::Loading(LoadingModel {
            path: cfg_path.clone(),
            rx: model_rx,
        });
        let (stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();
        let feeder = thread::spawn(move || {
            for _ in 0..25 {
                if stdin_tx
                    .send(StdinEvent::Message(ClientMessage::Audio(vec![4000i16; 320])))
                    .is_err()
                {
                    break;
                }
                thread::sleep(Duration::from_millis(35));
            }
            let _ = stdin_tx.send(StdinEvent::Message(ClientMessage::Cancel { id: 11 }));
        });
        let mut out = Vec::new();
        let outcome = run_dictation(
            11,
            cfg_path.to_string_lossy().into_owned(),
            false,
            None,
            &stdin_rx,
            &mut out,
            &mut model_slot,
            DictationLimits::default(),
        );
        assert!(matches!(outcome, DictationOutcome::Idle));
        let _ = feeder.join();

        let frames = decode_all_frames(&out);
        assert!(matches!(frames.first(), Some(HelperMessage::Ready { id: 11 })));
        let updates = frames
            .iter()
            .filter(|f| matches!(f, HelperMessage::Update { id: 11, .. }))
            .count();
        assert!(
            updates >= 2,
            "expected >=2 Update heartbeats during ~875 ms audio stream, got {updates}: {frames:?}"
        );

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn level_updates_keep_coming_while_decode_blocks() {
        let model_path = PathBuf::from("/fake/blocked-decode.gguf");
        // Keep sender alive so the recognizer never delivers an update (simulating a blocked decode).
        let (_model_tx, model_rx) = mpsc::sync_channel::<Result<Recognizer, SpeechError>>(1);
        let mut model_slot = ModelSlot::Loading(LoadingModel {
            path: model_path.clone(),
            rx: model_rx,
        });

        let (stdin_tx, stdin_rx) = mpsc::channel::<StdinEvent>();
        let feeder = thread::spawn(move || {
            // Stream 20 ms chunks for ~400 ms with varying amplitude while decode produces nothing.
            for idx in 0..20 {
                let amp: i16 = if idx % 2 == 0 { 8_000 } else { 1_000 };
                if stdin_tx
                    .send(StdinEvent::Message(ClientMessage::Audio(vec![amp; 320])))
                    .is_err()
                {
                    break;
                }
                thread::sleep(Duration::from_millis(20));
            }
            let _ = stdin_tx.send(StdinEvent::Message(ClientMessage::Cancel { id: 12 }));
        });

        let mut out = Vec::new();
        let outcome = run_dictation(
            12,
            model_path.to_string_lossy().into_owned(),
            false,
            None,
            &stdin_rx,
            &mut out,
            &mut model_slot,
            DictationLimits::default(),
        );
        assert!(matches!(outcome, DictationOutcome::Idle));
        let _ = feeder.join();

        let frames = decode_all_frames(&out);
        let levels: Vec<f32> = frames
            .iter()
            .filter_map(|f| match f {
                HelperMessage::Update { id: 12, level, .. } => Some(*level),
                _ => None,
            })
            .collect();
        // ~400 ms of 20 ms audio at >= 30 Hz should yield at least 10 level updates (not 1 every 350 ms).
        assert!(
            levels.len() >= 10,
            "expected >=10 audio-driven level updates in ~400 ms while decode blocks, got {} ({levels:?})",
            levels.len()
        );
        assert!(
            levels.iter().any(|&l| l > 0.15) && levels.iter().any(|&l| l < 0.08),
            "expected live audio levels to track amplitude changes, got {levels:?}"
        );
    }
}
