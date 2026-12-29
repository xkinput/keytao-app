//! Spoken language detection for multi-language TinyASR sessions (contract §4).
//!
//! Uses incremental Silero VAD speech extraction (matching `tinyasr::lid::Model::speech`) and
//! `tinyasr::lid::Model` restricted to the enabled languages. Audio is retained only while a
//! takeover is still possible; long dictations drop the detection buffer as soon as the last
//! possible check finishes.

use std::collections::{HashSet, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};

use crate::audio::SAMPLE_RATE;
use crate::engine::Recognizer;
use crate::error::Error;
use crate::tinyasr_backend::{TinyAsrBackend, catch_tinyasr};

/// Speech-duration checkpoints (in 16 kHz samples) and required sure probabilities (contract §4).
const CHECKPOINTS: &[(usize, f32)] = &[
    (SAMPLE_RATE, 0.85),      // 1 s
    (2 * SAMPLE_RATE, 0.75),  // 2 s
    (5 * SAMPLE_RATE, 0.60),  // 5 s
    (10 * SAMPLE_RATE, 0.60), // 10 s
    (20 * SAMPLE_RATE, 0.60), // 20 s
];

/// Minimum probability required to take over after a language has already been confirmed sure.
const TAKEOVER_AFTER_SURE: f32 = 0.80;

/// Minimum speech length (0.5 s) for the end-of-dictation check when never sure.
const FINAL_MIN_SPEECH: usize = SAMPLE_RATE / 2;

/// Sure threshold for the end-of-dictation check.
const FINAL_SURE_PROB: f32 = 0.60;

/// Unsure takeover threshold for the end-of-dictation check (does not overwrite `last-language`).
const FINAL_UNSURE_PROB: f32 = 0.40;

/// Maximum speech audio retained for LID (30 s, matching `tinylid`'s 30 s window and official rules).
const MAX_SPEECH_SAMPLES: usize = 30 * SAMPLE_RATE;

// Silero VAD parameters matching `tinyasr::lid::Model::speech_ranges`.
const VAD_CHUNK: usize = 512;
const VAD_ON: f32 = 0.5;
const VAD_OFF: f32 = 0.35;
const VAD_MIN_SPEECH: usize = SAMPLE_RATE / 4; // 250 ms = 4000
const VAD_MIN_SILENCE: usize = SAMPLE_RATE / 10; // 100 ms = 1600
const VAD_PAD: usize = SAMPLE_RATE / 5; // 200 ms = 3200

/// Decision returned by [`LanguageDetector::check`] to `session::worker_loop`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LanguageDecision {
    Stay,
    TakeOver,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum VerdictAction {
    Stay,
    ConfirmCurrent,
    TakeOver { lang_idx: usize, sure: bool },
}

/// Pure decision function for unit testing and reuse across live checkpoints and final check.
fn evaluate_checkpoint(
    current_idx: usize,
    confirmed: bool,
    best_idx: usize,
    prob: f32,
    sure_threshold: f32,
) -> VerdictAction {
    if prob < sure_threshold {
        return VerdictAction::Stay;
    }
    if best_idx == current_idx {
        return VerdictAction::ConfirmCurrent;
    }
    if confirmed && prob < TAKEOVER_AFTER_SURE {
        return VerdictAction::Stay;
    }
    VerdictAction::TakeOver {
        lang_idx: best_idx,
        sure: true,
    }
}

fn evaluate_final(
    current_idx: usize,
    best_idx: usize,
    prob: f32,
) -> VerdictAction {
    if prob >= FINAL_SURE_PROB {
        if best_idx == current_idx {
            VerdictAction::ConfirmCurrent
        } else {
            VerdictAction::TakeOver {
                lang_idx: best_idx,
                sure: true,
            }
        }
    } else if prob >= FINAL_UNSURE_PROB && best_idx != current_idx {
        VerdictAction::TakeOver {
            lang_idx: best_idx,
            sure: false,
        }
    } else {
        VerdictAction::Stay
    }
}

/// Incremental Silero VAD speech extractor matching `tinyasr::lid::Model::speech_ranges`.
pub(crate) struct IncrementalSpeechVad {
    state: tinyasr::VadState,
    rem: Vec<f32>,
    pre_roll: VecDeque<f32>,
    speech_pcm: Vec<f32>,
    post_pad_rem: usize,
    in_speech: bool,
    active_stretch: Vec<f32>,
    active_speech_len: usize,
    active_quiet_len: usize,
    heard_since_mark: bool,
}

impl IncrementalSpeechVad {
    pub(crate) fn new() -> Self {
        Self {
            state: tinyasr::VadState::new(),
            rem: Vec::with_capacity(VAD_CHUNK),
            pre_roll: VecDeque::with_capacity(VAD_PAD + VAD_CHUNK),
            speech_pcm: Vec::new(),
            post_pad_rem: 0,
            in_speech: false,
            active_stretch: Vec::new(),
            active_speech_len: 0,
            active_quiet_len: 0,
            heard_since_mark: false,
        }
    }

    fn push_pre_roll(&mut self, slice: &[f32]) {
        for &v in slice {
            if self.pre_roll.len() >= VAD_PAD {
                self.pre_roll.pop_front();
            }
            self.pre_roll.push_back(v);
        }
    }

    fn append_to_speech(&mut self, slice: &[f32]) {
        let cap_left = MAX_SPEECH_SAMPLES.saturating_sub(self.speech_pcm.len());
        if cap_left > 0 {
            let take = slice.len().min(cap_left);
            self.speech_pcm.extend_from_slice(&slice[..take]);
        }
    }

    fn append_to_active(&mut self, slice: &[f32]) {
        let total = self.speech_pcm.len() + self.active_stretch.len();
        let cap_left = MAX_SPEECH_SAMPLES.saturating_sub(total);
        if cap_left > 0 {
            let take = slice.len().min(cap_left);
            self.active_stretch.extend_from_slice(&slice[..take]);
        }
    }

    fn process_chunk(&mut self, vad: &tinyasr::Vad, chunk: &[f32; VAD_CHUNK]) -> Result<(), Error> {
        let p = catch_tinyasr("Vad::chunk", || vad.chunk(&mut self.state, chunk))?;
        // A first word can be shorter than VAD_MIN_SPEECH. Measured on 48 short words and 43 noises
        // and pieces of music: a higher bar or a minimum length loses words, keeping every piece
        // fills the replay with noise.
        self.heard_since_mark |= p > VAD_ON;
        if !self.in_speech {
            if p > VAD_ON {
                self.in_speech = true;
                self.active_stretch.clear();
                self.active_speech_len = VAD_CHUNK;
                self.active_quiet_len = 0;
                if self.post_pad_rem > 0 {
                    // Overlap with previous stretch's post-pad: pre-roll is already in speech_pcm.
                    self.post_pad_rem = 0;
                    self.pre_roll.clear();
                } else if !self.pre_roll.is_empty() {
                    let pre: Vec<f32> = self.pre_roll.drain(..).collect();
                    self.append_to_active(&pre);
                }
                self.append_to_active(chunk);
            } else if self.post_pad_rem > 0 {
                let take = self.post_pad_rem.min(VAD_CHUNK);
                self.append_to_speech(&chunk[..take]);
                self.post_pad_rem -= take;
                if take < VAD_CHUNK {
                    self.push_pre_roll(&chunk[take..]);
                }
            } else {
                self.push_pre_roll(chunk);
            }
        } else {
            self.append_to_active(chunk);
            if p > VAD_OFF {
                self.active_speech_len += self.active_quiet_len + VAD_CHUNK;
                self.active_quiet_len = 0;
                if self.active_speech_len >= VAD_MIN_SPEECH {
                    self.heard_since_mark = true;
                }
            } else {
                self.active_quiet_len += VAD_CHUNK;
                if self.active_quiet_len >= VAD_MIN_SILENCE {
                    if self.active_speech_len >= VAD_MIN_SPEECH {
                        let stretch = std::mem::take(&mut self.active_stretch);
                        self.append_to_speech(&stretch);
                        self.post_pad_rem = VAD_PAD.saturating_sub(self.active_quiet_len);
                        self.pre_roll.clear();
                        self.heard_since_mark = true;
                    } else {
                        // Short click/cough (< 250 ms): discard, keeping trailing pre-roll.
                        let stretch = std::mem::take(&mut self.active_stretch);
                        let keep_from = stretch.len().saturating_sub(VAD_PAD);
                        self.pre_roll.clear();
                        self.push_pre_roll(&stretch[keep_from..]);
                    }
                    self.in_speech = false;
                    self.active_speech_len = 0;
                    self.active_quiet_len = 0;
                }
            }
        }
        Ok(())
    }

    pub(crate) fn ingest_i16(&mut self, vad: &tinyasr::Vad, samples: &[i16]) -> Result<(), Error> {
        if self.speech_pcm.len() >= MAX_SPEECH_SAMPLES {
            return Ok(());
        }
        let mut idx = 0usize;
        while idx < samples.len() {
            let need = VAD_CHUNK - self.rem.len();
            let take = need.min(samples.len() - idx);
            for &s in &samples[idx..idx + take] {
                self.rem.push(f32::from(s) / 32768.0);
            }
            idx += take;
            if self.rem.len() == VAD_CHUNK {
                let mut chunk = [0.0f32; VAD_CHUNK];
                chunk.copy_from_slice(&self.rem);
                self.rem.clear();
                self.process_chunk(vad, &chunk)?;
                if self.speech_pcm.len() >= MAX_SPEECH_SAMPLES {
                    break;
                }
            }
        }
        Ok(())
    }

    pub(crate) fn speech_len(&self) -> usize {
        let extra = if self.in_speech && self.active_speech_len >= VAD_MIN_SPEECH {
            self.active_stretch.len()
        } else {
            0
        };
        (self.speech_pcm.len() + extra).min(MAX_SPEECH_SAMPLES)
    }

    pub(crate) fn collect_speech(&self, limit: usize) -> Vec<f32> {
        let n = self.speech_len().min(limit);
        let mut out = Vec::with_capacity(n);
        let from_committed = n.min(self.speech_pcm.len());
        out.extend_from_slice(&self.speech_pcm[..from_committed]);
        let rem = n - from_committed;
        if rem > 0 && self.in_speech && self.active_speech_len >= VAD_MIN_SPEECH {
            let take = rem.min(self.active_stretch.len());
            out.extend_from_slice(&self.active_stretch[..take]);
        }
        out
    }

    pub(crate) fn take_heard_since_mark(&mut self) -> bool {
        let h = self.heard_since_mark
            || (self.in_speech && self.active_speech_len >= VAD_MIN_SPEECH);
        self.heard_since_mark = false;
        h
    }

    pub(crate) fn release_buffers(&mut self) {
        self.rem = Vec::new();
        self.pre_roll = VecDeque::new();
        self.speech_pcm = Vec::new();
        self.active_stretch = Vec::new();
        self.in_speech = false;
        self.active_speech_len = 0;
        self.active_quiet_len = 0;
        self.post_pad_rem = 0;
    }
}

fn predict_best_enabled(
    backend: &TinyAsrBackend,
    speech: &[f32],
) -> Result<Option<(usize, f32)>, Error> {
    let Some(lid) = backend.lid_model() else {
        return Ok(None);
    };
    let langs = backend.languages();
    let cand: Vec<&str> = langs.iter().map(|l| l.lid.as_str()).collect();
    let restricted = catch_tinyasr("lid::Model::predict_parallel", || {
        let probs = lid.predict_parallel(speech, tinyasr::lid::Mode::Fast);
        lid.restrict(&probs, &cand)
    })?;

    let lid_langs = lid.languages();
    let mut best: Option<(usize, f32)> = None;
    for (i, &p) in restricted.iter().enumerate() {
        let Some(code) = lid_langs.get(i) else {
            continue;
        };
        if let Some(cfg_idx) = langs.iter().position(|l| l.lid.eq_ignore_ascii_case(code)) {
            if best.is_none_or(|(_, bp)| p.total_cmp(&bp).is_gt()) {
                best = Some((cfg_idx, p));
            }
        }
    }
    Ok(best)
}

/// Per-dictation language detection controller owned by `session::worker_loop`.
pub(crate) struct LanguageDetector {
    active: bool,
    step: usize,
    confirmed: bool,
    takeover_possible: bool,
    failed_langs: HashSet<usize>,
    vad: Option<IncrementalSpeechVad>,
}

impl LanguageDetector {
    pub(crate) fn new(recognizer: &mut Recognizer) -> Self {
        let active = recognizer.prepare_dictation_language();
        if !active {
            return Self {
                active: false,
                step: 0,
                confirmed: false,
                takeover_possible: false,
                failed_langs: HashSet::new(),
                vad: None,
            };
        }
        Self {
            active: true,
            step: 0,
            confirmed: false,
            takeover_possible: true,
            failed_langs: HashSet::new(),
            vad: Some(IncrementalSpeechVad::new()),
        }
    }

    /// True while a language takeover is still possible in this dictation.
    /// Once false, the caller should drop any retained dictation audio to keep memory bounded.
    pub(crate) fn can_takeover(&self) -> bool {
        self.takeover_possible
    }

    /// True if Silero VAD heard a voice since the previous call, however short (used to avoid retaining
    /// pure noise/music/silence cuts in the replay buffer).
    pub(crate) fn take_heard_speech_in_cut(&mut self) -> bool {
        self.vad
            .as_mut()
            .is_some_and(IncrementalSpeechVad::take_heard_since_mark)
    }

    pub(crate) fn stop_tracking(&mut self) {
        self.takeover_possible = false;
        if let Some(ref mut v) = self.vad {
            v.release_buffers();
        }
        self.vad = None;
    }

    fn maybe_finish_tracking(&mut self, speech_len: usize) {
        if self.step >= CHECKPOINTS.len() && (self.confirmed || speech_len >= MAX_SPEECH_SAMPLES) {
            self.stop_tracking();
        }
    }

    /// Single entry point called by `worker_loop`: feeds new audio (when `!is_final`) or runs
    /// the end-of-dictation check (when `is_final`), returning `Stay` or `TakeOver`.
    pub(crate) fn check(
        &mut self,
        samples: &[i16],
        is_final: bool,
        recognizer: &mut Recognizer,
        cancel: &AtomicBool,
    ) -> Result<LanguageDecision, Error> {
        if !self.active || !self.takeover_possible {
            return Ok(LanguageDecision::Stay);
        }
        if cancel.load(Ordering::Acquire) {
            return Err(Error::Cancelled);
        }

        let Some(backend) = recognizer.tinyasr_backend_mut() else {
            self.stop_tracking();
            return Ok(LanguageDecision::Stay);
        };

        if !samples.is_empty()
            && let (Some(vad_tracker), Some(vad_model)) = (self.vad.as_mut(), backend.lid_vad())
        {
            vad_tracker.ingest_i16(vad_model, samples)?;
        }

        let mut took_over = false;

        // Run any scheduled speech-duration checkpoints (1, 2, 5, 10, 20 s) reached so far.
        while self.step < CHECKPOINTS.len() {
            let speech_len = self.vad.as_ref().map_or(0, IncrementalSpeechVad::speech_len);
            let (target_samples, sure_threshold) = CHECKPOINTS[self.step];
            if speech_len < target_samples {
                break;
            }
            if cancel.load(Ordering::Acquire) {
                return Err(Error::Cancelled);
            }
            let speech = self
                .vad
                .as_ref()
                .expect("vad active")
                .collect_speech(target_samples);
            self.step += 1;

            if let Some((best_idx, prob)) = predict_best_enabled(backend, &speech)? {
                let current_idx = backend.active_lang_idx();
                match evaluate_checkpoint(
                    current_idx,
                    self.confirmed,
                    best_idx,
                    prob,
                    sure_threshold,
                ) {
                    VerdictAction::Stay => {}
                    VerdictAction::ConfirmCurrent => {
                        self.confirmed = true;
                        backend.remember_sure_language(current_idx);
                    }
                    VerdictAction::TakeOver { lang_idx, sure } => {
                        if !self.failed_langs.contains(&lang_idx) {
                            if apply_switch(backend, lang_idx, sure) {
                                self.confirmed = true;
                                took_over = true;
                            } else {
                                self.failed_langs.insert(lang_idx);
                            }
                        }
                    }
                }
            }

            let cur_len = self.vad.as_ref().map_or(0, IncrementalSpeechVad::speech_len);
            self.maybe_finish_tracking(cur_len);
            if !self.takeover_possible {
                break;
            }
        }

        // Never sure within 30 s of speech: the closing check runs now. Waiting for the end would
        // need the whole dictation for the replay.
        let speech_len = self.vad.as_ref().map_or(0, IncrementalSpeechVad::speech_len);
        let is_last = is_final || speech_len >= MAX_SPEECH_SAMPLES;
        if is_last && self.takeover_possible && !self.confirmed {
            if (FINAL_MIN_SPEECH..=MAX_SPEECH_SAMPLES).contains(&speech_len) {
                if cancel.load(Ordering::Acquire) {
                    return Err(Error::Cancelled);
                }
                let speech = self
                    .vad
                    .as_ref()
                    .expect("vad active")
                    .collect_speech(speech_len);
                if let Some((best_idx, prob)) = predict_best_enabled(backend, &speech)? {
                    let current_idx = backend.active_lang_idx();
                    match evaluate_final(current_idx, best_idx, prob) {
                        VerdictAction::Stay => {}
                        VerdictAction::ConfirmCurrent => {
                            self.confirmed = true;
                            backend.remember_sure_language(current_idx);
                        }
                        VerdictAction::TakeOver { lang_idx, sure } => {
                            if !self.failed_langs.contains(&lang_idx) {
                                if apply_switch(backend, lang_idx, sure) {
                                    if sure {
                                        self.confirmed = true;
                                    }
                                    took_over = true;
                                } else {
                                    self.failed_langs.insert(lang_idx);
                                }
                            }
                        }
                    }
                }
            }
            self.stop_tracking();
        } else if is_last {
            self.stop_tracking();
        }

        Ok(if took_over {
            LanguageDecision::TakeOver
        } else {
            LanguageDecision::Stay
        })
    }
}

fn apply_switch(backend: &mut TinyAsrBackend, lang_idx: usize, sure: bool) -> bool {
    match backend.switch_language(lang_idx) {
        Ok(()) => {
            if sure {
                backend.remember_sure_language(lang_idx);
            }
            true
        }
        Err(err) => {
            // Contract §4: a pack that cannot be loaded during a dictation stays with the
            // current language, writes one log line, and produces no error for the user.
            eprintln!(
                "keytao-speech: cannot load TinyASR pack for '{}', staying with '{}': {err}",
                backend.languages()[lang_idx].id,
                backend.active_language_id()
            );
            false
        }
    }
}

/// Single-shot LID for `Recognizer::transcribe` when multiple languages are enabled.
pub(crate) fn detect_for_single_shot(
    backend: &mut TinyAsrBackend,
    samples: &[i16],
    cancel: &AtomicBool,
) -> Result<(), Error> {
    if cancel.load(Ordering::Acquire) {
        return Err(Error::Cancelled);
    }
    let Some(vad_model) = backend.lid_vad() else {
        return Ok(());
    };
    let mut vad = IncrementalSpeechVad::new();
    vad.ingest_i16(vad_model, samples)?;
    let speech_len = vad.speech_len();
    if speech_len < FINAL_MIN_SPEECH {
        return Ok(());
    }
    let speech = vad.collect_speech(speech_len);
    if cancel.load(Ordering::Acquire) {
        return Err(Error::Cancelled);
    }
    if let Some((best_idx, prob)) = predict_best_enabled(backend, &speech)? {
        let current_idx = backend.active_lang_idx();
        match evaluate_final(current_idx, best_idx, prob) {
            VerdictAction::Stay => {}
            VerdictAction::ConfirmCurrent => {
                backend.remember_sure_language(current_idx);
            }
            VerdictAction::TakeOver { lang_idx, sure } => {
                let _ = apply_switch(backend, lang_idx, sure);
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checkpoint_thresholds_and_confirmed_takeover_rules() {
        // Below threshold -> Stay
        assert_eq!(evaluate_checkpoint(0, false, 1, 0.84, 0.85), VerdictAction::Stay);
        // At/above threshold on same language -> ConfirmCurrent
        assert_eq!(
            evaluate_checkpoint(0, false, 0, 0.85, 0.85),
            VerdictAction::ConfirmCurrent
        );
        // At/above threshold on different language before confirmation -> TakeOver(sure=true)
        assert_eq!(
            evaluate_checkpoint(0, false, 2, 0.75, 0.75),
            VerdictAction::TakeOver {
                lang_idx: 2,
                sure: true
            }
        );
        // After confirmation: another language below 0.80 stays even if checkpoint threshold is 0.60
        assert_eq!(evaluate_checkpoint(0, true, 1, 0.79, 0.60), VerdictAction::Stay);
        // After confirmation: another language >= 0.80 takes over
        assert_eq!(
            evaluate_checkpoint(0, true, 1, 0.80, 0.60),
            VerdictAction::TakeOver {
                lang_idx: 1,
                sure: true
            }
        );
    }

    #[test]
    fn final_check_thresholds_sure_and_unsure() {
        // Below 0.40 -> Stay
        assert_eq!(evaluate_final(0, 1, 0.39), VerdictAction::Stay);
        // 0.40..0.60 on different language -> TakeOver(sure=false)
        assert_eq!(
            evaluate_final(0, 1, 0.40),
            VerdictAction::TakeOver {
                lang_idx: 1,
                sure: false
            }
        );
        assert_eq!(
            evaluate_final(0, 1, 0.59),
            VerdictAction::TakeOver {
                lang_idx: 1,
                sure: false
            }
        );
        // 0.40..0.60 on same language -> Stay (not sure, no last-language write)
        assert_eq!(evaluate_final(0, 0, 0.55), VerdictAction::Stay);
        // >= 0.60 on same language -> ConfirmCurrent
        assert_eq!(evaluate_final(0, 0, 0.60), VerdictAction::ConfirmCurrent);
        // >= 0.60 on different language -> TakeOver(sure=true)
        assert_eq!(
            evaluate_final(0, 2, 0.60),
            VerdictAction::TakeOver {
                lang_idx: 2,
                sure: true
            }
        );
    }
}
