#![cfg_attr(windows, windows_subsystem = "windows")]

mod mic;

use std::io::{self, BufReader, BufWriter, ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant};

use keytao_speech::audio::{SAMPLE_RATE, rms_level};
use keytao_speech::{Error as SpeechError, Recognizer, Session, check_model};
use keytao_voice::{
    ClientMessage, ErrorCode, HelperMessage, join_text, read_client_frame, write_helper_frame,
};

use crate::mic::{AudioChunk, AudioStream, MicError, open_audio};

const IDLE_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_PRE_BUFFER_SAMPLES: usize = SAMPLE_RATE * 30; // 30 s
const SILENCE_AFTER_SPEECH_MS: u32 = 2_000;
const SILENCE_NO_SPEECH_MS: u32 = 6_000;
const HEARTBEAT_INTERVAL: Duration = Duration::from_millis(350);
const LOOP_POLL_STEP: Duration = Duration::from_millis(20);

enum StdinEvent {
    Message(ClientMessage),
    Eof,
    ProtocolError,
}

enum DictationOutcome {
    Idle,
    NextStart { id: u64, model: String, mic: bool },
    Exit,
}

struct CachedModel {
    path: PathBuf,
    recognizer: Recognizer,
}

fn parse_args() -> Result<Option<PathBuf>, ()> {
    let mut args = std::env::args_os().skip(1);
    let mut wav_path: Option<PathBuf> = None;

    while let Some(arg) = args.next() {
        if arg == "--wav" {
            let allowed = cfg!(test)
                || std::env::var("KEYTAO_VOICE_TEST").as_deref() == Ok("1");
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

fn send_frame(out: &mut BufWriter<io::Stdout>, msg: &HelperMessage) -> bool {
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
                        break;
                    }
                    Err(_) => {
                        let _ = tx.send(StdinEvent::ProtocolError);
                        break;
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
    let mut cached_model: Option<CachedModel> = None;
    let mut last_id: u64 = 0;
    let mut idle_since = Instant::now();
    let mut pending_start: Option<(u64, String, bool)> = None;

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
            &mut cached_model,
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
            DictationOutcome::Exit => break,
        }
    }

    drop(cached_model);
    let _ = out.flush();
}

enum FinishTrigger {
    None,
    Finish,
    SilenceNoSpeech,
    Cancel,
    NextStart { id: u64, model: String, mic: bool },
    Exit,
}

fn run_dictation(
    id: u64,
    model: String,
    mic: bool,
    wav_override: Option<&Path>,
    stdin_rx: &Receiver<StdinEvent>,
    out: &mut BufWriter<io::Stdout>,
    cached_model: &mut Option<CachedModel>,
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
    let has_cached = cached_model
        .as_ref()
        .is_some_and(|c| c.path == model_path);

    // Fast header-only model check before opening the microphone.
    if !has_cached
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
        match open_audio(wav_override) {
            Ok(stream) => Some(stream),
            Err(err) => {
                let _ = send_frame(
                    out,
                    &HelperMessage::Error {
                        id,
                        code: map_mic_error(err),
                    },
                );
                return DictationOutcome::Idle;
            }
        }
    } else {
        None
    };

    // Start model loading concurrently (or reuse the warm cached Recognizer).
    let mut session: Option<Session> = None;
    let mut model_rx: Option<Receiver<Result<Recognizer, SpeechError>>> = None;

    if has_cached {
        let cached = cached_model.take().unwrap();
        session = Some(Session::new(cached.recognizer));
    } else {
        // Drop any different cached model first so two models are never resident at once.
        cached_model.take();
        let (tx, rx) = mpsc::sync_channel(1);
        let load_path = model_path.clone();
        let _ = thread::Builder::new()
            .name("keytao-voice-load".into())
            .spawn(move || {
                let _ = tx.send(Recognizer::open(&load_path));
            });
        model_rx = Some(rx);
    }

    if !send_frame(out, &HelperMessage::Ready { id }) {
        drop(audio_stream);
        reclaim_session(session, &model_path, cached_model);
        return DictationOutcome::Exit;
    }

    let mut pre_buffer: Vec<i16> = Vec::new();
    let mut last_fixed = String::new();
    let mut last_open = String::new();
    let mut last_level: f32 = 0.0;
    let mut last_heard = false;
    let mut last_update_sent = Instant::now();

    let trigger = loop {
        // 1. Check if background model load has finished.
        if let Some(rx) = &model_rx {
            match rx.try_recv() {
                Ok(Ok(recognizer)) => {
                    let s = Session::new(recognizer);
                    if !pre_buffer.is_empty() {
                        s.push(&pre_buffer);
                        pre_buffer.clear();
                        pre_buffer.shrink_to_fit();
                    }
                    session = Some(s);
                    model_rx = None;
                }
                Ok(Err(err)) => {
                    drop(audio_stream.take());
                    let _ = send_frame(
                        out,
                        &HelperMessage::Error {
                            id,
                            code: map_speech_open_error(&err),
                        },
                    );
                    return DictationOutcome::Idle;
                }
                Err(mpsc::TryRecvError::Empty) => {}
                Err(mpsc::TryRecvError::Disconnected) => {
                    drop(audio_stream.take());
                    let _ = send_frame(
                        out,
                        &HelperMessage::Error {
                            id,
                            code: ErrorCode::Failed,
                        },
                    );
                    return DictationOutcome::Idle;
                }
            }
        }

        // 2. Drain microphone chunks (when `mic == true`).
        if let Some(stream) = &audio_stream {
            let mut device_lost = false;
            loop {
                match stream.rx.try_recv() {
                    Ok(AudioChunk::Samples(samples)) => {
                        push_audio_samples(&samples, &session, &mut pre_buffer, &mut last_level);
                    }
                    Ok(AudioChunk::DeviceLost) => {
                        device_lost = true;
                        break;
                    }
                    Err(mpsc::TryRecvError::Empty) => break,
                    Err(mpsc::TryRecvError::Disconnected) => {
                        device_lost = true;
                        break;
                    }
                }
            }
            if device_lost {
                break FinishTrigger::Finish;
            }
        }

        // 3. Drain session updates & check 2 s / 6 s sample-based end rules.
        if let Some(sess) = session.as_mut() {
            let mut end_trigger = FinishTrigger::None;
            while let Some(upd) = sess.poll() {
                last_fixed = upd.fixed;
                last_open = upd.open;
                last_level = upd.level;
                last_heard = upd.heard;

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
                last_update_sent = Instant::now();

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

        // 4. Guarantee at least two `update` frames per second while listening.
        if last_update_sent.elapsed() >= HEARTBEAT_INTERVAL {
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
        }

        // 5. Wait up to 20 ms for client frames (audio, finish, cancel, newer start, or EOF).
        match stdin_rx.recv_timeout(LOOP_POLL_STEP) {
            Ok(StdinEvent::Message(msg)) => {
                if let Some(t) =
                    handle_listening_client_msg(id, mic, msg, &session, &mut pre_buffer, &mut last_level)
                {
                    break t;
                }
                // Drain any immediately queued stdin frames without sleeping.
                let mut follow_trigger = None;
                while let Ok(ev) = stdin_rx.try_recv() {
                    match ev {
                        StdinEvent::Message(m) => {
                            if let Some(t) = handle_listening_client_msg(
                                id,
                                mic,
                                m,
                                &session,
                                &mut pre_buffer,
                                &mut last_level,
                            ) {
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

    // Always close the microphone immediately when leaving the listening phase.
    drop(audio_stream.take());

    match trigger {
        FinishTrigger::Exit => {
            reclaim_session(session, &model_path, cached_model);
            return DictationOutcome::Exit;
        }
        FinishTrigger::Cancel => {
            reclaim_session(session, &model_path, cached_model);
            return DictationOutcome::Idle;
        }
        FinishTrigger::NextStart {
            id: next_id,
            model: next_model,
            mic: next_mic,
        } => {
            reclaim_session(session, &model_path, cached_model);
            return DictationOutcome::NextStart {
                id: next_id,
                model: next_model,
                mic: next_mic,
            };
        }
        FinishTrigger::SilenceNoSpeech => {
            reclaim_session(session, &model_path, cached_model);
            if !send_frame(
                out,
                &HelperMessage::Done {
                    id,
                    text: String::new(),
                },
            ) {
                return DictationOutcome::Exit;
            }
            return DictationOutcome::Idle;
        }
        FinishTrigger::Finish | FinishTrigger::None => {}
    }

    // Finishing / converting phase.
    let preview = join_text(&last_fixed, &last_open);
    if !send_frame(
        out,
        &HelperMessage::Converting {
            id,
            text: preview,
        },
    ) {
        reclaim_session(session, &model_path, cached_model);
        return DictationOutcome::Exit;
    }

    // If the model was still loading when finish arrived, wait for it while watching cancel/EOF.
    if session.is_none()
        && let Some(rx) = model_rx.take()
    {
        loop {
            match rx.try_recv() {
                Ok(Ok(recognizer)) => {
                    let s = Session::new(recognizer);
                    if !pre_buffer.is_empty() {
                        s.push(&pre_buffer);
                        pre_buffer.clear();
                    }
                    session = Some(s);
                    break;
                }
                Ok(Err(err)) => {
                    let _ = send_frame(
                        out,
                        &HelperMessage::Error {
                            id,
                            code: map_speech_open_error(&err),
                        },
                    );
                    return DictationOutcome::Idle;
                }
                Err(mpsc::TryRecvError::Disconnected) => {
                    let _ = send_frame(
                        out,
                        &HelperMessage::Error {
                            id,
                            code: ErrorCode::Failed,
                        },
                    );
                    return DictationOutcome::Idle;
                }
                Err(mpsc::TryRecvError::Empty) => {}
            }

            match stdin_rx.recv_timeout(LOOP_POLL_STEP) {
                Ok(StdinEvent::Message(ClientMessage::Cancel { id: cid })) if cid == id => {
                    return DictationOutcome::Idle;
                }
                Ok(StdinEvent::Message(ClientMessage::Start {
                    id: nid,
                    model: nm,
                    mic: nmic,
                })) if nid > id => {
                    return DictationOutcome::NextStart {
                        id: nid,
                        model: nm,
                        mic: nmic,
                    };
                }
                Ok(StdinEvent::Eof | StdinEvent::ProtocolError)
                | Err(RecvTimeoutError::Disconnected) => {
                    return DictationOutcome::Exit;
                }
                _ => {}
            }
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

    let finish_res = sess.finish();
    let recognizer = sess.into_recognizer();
    *cached_model = Some(CachedModel {
        path: model_path,
        recognizer,
    });

    // Check whether cancel / EOF / newer start arrived while `finish()` ran.
    while let Ok(ev) = stdin_rx.try_recv() {
        match ev {
            StdinEvent::Eof | StdinEvent::ProtocolError => return DictationOutcome::Exit,
            StdinEvent::Message(ClientMessage::Cancel { id: cid }) if cid == id => {
                return DictationOutcome::Idle;
            }
            StdinEvent::Message(ClientMessage::Start {
                id: nid,
                model: nm,
                mic: nmic,
            }) if nid > id => {
                return DictationOutcome::NextStart {
                    id: nid,
                    model: nm,
                    mic: nmic,
                };
            }
            StdinEvent::Message(_) => {}
        }
    }

    match finish_res {
        Ok(text) => {
            if !send_frame(out, &HelperMessage::Done { id, text }) {
                return DictationOutcome::Exit;
            }
        }
        Err(SpeechError::Cancelled) => {}
        Err(_) => {
            if !send_frame(
                out,
                &HelperMessage::Error {
                    id,
                    code: ErrorCode::Failed,
                },
            ) {
                return DictationOutcome::Exit;
            }
        }
    }

    DictationOutcome::Idle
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
    if let Some(sess) = session {
        sess.push(samples);
    } else {
        *last_level = rms_level(samples);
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
    session: &Option<Session>,
    pre_buffer: &mut Vec<i16>,
    last_level: &mut f32,
) -> Option<FinishTrigger> {
    match msg {
        ClientMessage::Audio(samples) => {
            if !mic {
                push_audio_samples(&samples, session, pre_buffer, last_level);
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

fn reclaim_session(
    session: Option<Session>,
    model_path: &Path,
    cached_model: &mut Option<CachedModel>,
) {
    if let Some(sess) = session {
        sess.cancel();
        let recognizer = sess.into_recognizer();
        *cached_model = Some(CachedModel {
            path: model_path.to_path_buf(),
            recognizer,
        });
    }
}
