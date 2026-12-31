//! Pure handwriting interaction state machine shared by Android and iOS.
//!
//! Encodes the exact rules from the Contract:
//! - Auto-commit pause: 500 ms for a certain result, 700 ms for an uncertain result.
//! - Backspace while strokes exist removes the last stroke and re-recognizes;
//!   otherwise passes through to delete host text.
//! - Tapping a candidate while composing (or while a newer recognition is running)
//!   commits the candidate the user saw immediately and clears the pad.
//! - After auto-commit, candidates remain visible; tapping another replaces the
//!   committed text until the cursor moves, another key is pressed, or a new
//!   stroke starts.
//! - Space / punctuation / enter while strokes exist commits the top candidate first;
//!   if the first recognition has not returned yet, answers `effect: "wait"` for up
//!   to 600 ms so the writing is never dropped.
//! - `strokeCancel` discards an interrupted stroke and restores the prior phase and timer.

use serde::{Deserialize, Serialize};

use crate::Candidate;

/// Auto-commit pause in milliseconds when top-1 confidence is certain.
pub const CERTAIN_PAUSE_MS: u32 = 500;
/// Auto-commit pause in milliseconds when recognition is uncertain.
pub const UNCERTAIN_PAUSE_MS: u32 = 700;
/// Maximum wait in milliseconds when a key is pressed before the first
/// recognition result arrives.
pub const PENDING_KEY_WAIT_TIMEOUT_MS: u32 = 600;

const CERTAIN_MIN_SCORE: f32 = 0.85;
const CERTAIN_MIN_MARGIN: f32 = 0.25;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionPhase {
    Idle,
    Writing,
    Composing,
    Replaceable,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionEffect {
    None,
    Commit,
    Replace,
    Wait,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionState {
    pub phase: SessionPhase,
    pub generation: u64,
    pub stroke_count: u32,
    pub replaceable: bool,
    pub waiting_key_commit: bool,
    pub selected_index: usize,
    pub candidates: Vec<Candidate>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionResponse {
    pub effect: SessionEffect,
    pub text: Option<String>,
    pub previous_text: Option<String>,
    pub delete_chars: usize,
    pub delete_utf16: usize,
    pub consumed: bool,
    pub pop_stroke: bool,
    pub strokes_cleared: bool,
    pub need_recognize: bool,
    pub cancel_timer: bool,
    pub auto_commit_delay_ms: Option<u32>,
    pub stale: bool,
    pub state: SessionState,
}

#[derive(Clone, Debug)]
struct PreStrokeSnapshot {
    phase: SessionPhase,
    candidates: Vec<Candidate>,
    committed_text: Option<String>,
    selected_index: usize,
    recognition_pending: bool,
}

/// Pure, deterministic state machine for handwriting input.
#[derive(Clone, Debug)]
pub struct Session {
    phase: SessionPhase,
    generation: u64,
    stroke_count: u32,
    candidates: Vec<Candidate>,
    committed_text: Option<String>,
    selected_index: usize,
    waiting_key_commit: bool,
    recognition_pending: bool,
    pre_stroke: Option<PreStrokeSnapshot>,
}

impl Default for Session {
    fn default() -> Self {
        Self::new()
    }
}

/// Returns whether a candidate list is "certain" (triggers 500 ms pause)
/// versus "uncertain" (triggers 700 ms pause).
pub fn is_certain_result(candidates: &[Candidate]) -> bool {
    let Some(first) = candidates.first() else {
        return false;
    };
    if first.score < CERTAIN_MIN_SCORE {
        return false;
    }
    match candidates.get(1) {
        None => true,
        Some(second) => (first.score - second.score) >= CERTAIN_MIN_MARGIN,
    }
}

/// Base auto-commit pause before subtracting recognition elapsed time.
pub fn auto_commit_pause_ms(candidates: &[Candidate]) -> Option<u32> {
    if candidates.is_empty() {
        return None;
    }
    Some(if is_certain_result(candidates) {
        CERTAIN_PAUSE_MS
    } else {
        UNCERTAIN_PAUSE_MS
    })
}

impl Session {
    pub fn new() -> Self {
        Self {
            phase: SessionPhase::Idle,
            generation: crate::next_generation(),
            stroke_count: 0,
            candidates: Vec::new(),
            committed_text: None,
            selected_index: 0,
            waiting_key_commit: false,
            recognition_pending: false,
            pre_stroke: None,
        }
    }

    pub fn snapshot(&self) -> SessionState {
        SessionState {
            phase: self.phase,
            generation: self.generation,
            stroke_count: self.stroke_count,
            replaceable: self.phase == SessionPhase::Replaceable,
            waiting_key_commit: self.waiting_key_commit,
            selected_index: self.selected_index,
            candidates: self.candidates.clone(),
        }
    }

    pub fn state_response(&self) -> SessionResponse {
        self.make_response(SessionEffect::None)
    }

    fn make_response(&self, effect: SessionEffect) -> SessionResponse {
        SessionResponse {
            effect,
            text: None,
            previous_text: None,
            delete_chars: 0,
            delete_utf16: 0,
            consumed: true,
            pop_stroke: false,
            strokes_cleared: false,
            need_recognize: false,
            cancel_timer: false,
            auto_commit_delay_ms: None,
            stale: false,
            state: self.snapshot(),
        }
    }

    fn clear_replaceable(&mut self) {
        if self.phase == SessionPhase::Replaceable {
            self.candidates.clear();
            self.committed_text = None;
            self.selected_index = 0;
            self.phase = SessionPhase::Idle;
        }
    }

    fn finish_to_idle(&mut self) {
        self.stroke_count = 0;
        self.candidates.clear();
        self.committed_text = None;
        self.selected_index = 0;
        self.waiting_key_commit = false;
        self.recognition_pending = false;
        self.pre_stroke = None;
        self.generation = crate::next_generation();
        self.phase = SessionPhase::Idle;
    }

    /// User touched down on the handwriting area to start a new stroke.
    pub fn stroke_down(&mut self) -> SessionResponse {
        if self.phase != SessionPhase::Writing {
            self.pre_stroke = Some(PreStrokeSnapshot {
                phase: self.phase,
                candidates: self.candidates.clone(),
                committed_text: self.committed_text.clone(),
                selected_index: self.selected_index,
                recognition_pending: self.recognition_pending,
            });
        }
        self.waiting_key_commit = false;
        self.clear_replaceable();
        self.generation = crate::next_generation();
        self.phase = SessionPhase::Writing;
        let mut resp = self.make_response(SessionEffect::None);
        resp.cancel_timer = true;
        resp
    }

    /// The running stroke was cancelled by the system (e.g. palm rejection or edge swipe).
    /// Earlier strokes and their candidates stay; phase and auto-commit pause restore.
    pub fn stroke_cancel(&mut self) -> SessionResponse {
        if self.phase != SessionPhase::Writing {
            let mut resp = self.make_response(SessionEffect::None);
            resp.consumed = false;
            return resp;
        }
        let prev = self.pre_stroke.take();
        self.waiting_key_commit = false;

        match prev {
            Some(snap) if snap.phase == SessionPhase::Composing && self.stroke_count > 0 => {
                self.phase = SessionPhase::Composing;
                self.candidates = snap.candidates;
                self.selected_index = snap.selected_index;
                if snap.recognition_pending {
                    self.recognition_pending = true;
                    self.generation = crate::next_generation();
                    let mut resp = self.make_response(SessionEffect::None);
                    resp.need_recognize = true;
                    resp.cancel_timer = true;
                    resp
                } else {
                    self.recognition_pending = false;
                    let delay = auto_commit_pause_ms(&self.candidates);
                    let mut resp = self.make_response(SessionEffect::None);
                    resp.cancel_timer = true;
                    resp.auto_commit_delay_ms = delay;
                    resp
                }
            }
            Some(snap) if snap.phase == SessionPhase::Replaceable => {
                self.phase = SessionPhase::Replaceable;
                self.candidates = snap.candidates;
                self.committed_text = snap.committed_text;
                self.selected_index = snap.selected_index;
                self.recognition_pending = false;
                let mut resp = self.make_response(SessionEffect::None);
                resp.cancel_timer = true;
                resp
            }
            _ => {
                if self.stroke_count > 0 {
                    self.phase = SessionPhase::Composing;
                    let delay = auto_commit_pause_ms(&self.candidates);
                    let mut resp = self.make_response(SessionEffect::None);
                    resp.cancel_timer = true;
                    resp.auto_commit_delay_ms = delay;
                    resp
                } else {
                    self.phase = SessionPhase::Idle;
                    self.recognition_pending = false;
                    let mut resp = self.make_response(SessionEffect::None);
                    resp.cancel_timer = true;
                    resp
                }
            }
        }
    }

    /// User lifted their finger, completing a stroke.
    pub fn stroke_up(&mut self) -> SessionResponse {
        self.pre_stroke = None;
        self.waiting_key_commit = false;
        self.stroke_count = self.stroke_count.saturating_add(1);
        self.recognition_pending = true;
        self.generation = crate::next_generation();
        self.phase = SessionPhase::Composing;
        let mut resp = self.make_response(SessionEffect::None);
        resp.need_recognize = true;
        resp.cancel_timer = true;
        resp
    }

    /// Background recognition finished for `generation`.
    pub fn recognition_result(
        &mut self,
        generation: u64,
        candidates: Vec<Candidate>,
        elapsed_ms: u32,
    ) -> SessionResponse {
        if generation != self.generation || self.stroke_count == 0 {
            let mut resp = self.make_response(SessionEffect::None);
            resp.stale = true;
            return resp;
        }
        self.recognition_pending = false;

        if self.waiting_key_commit {
            let first = candidates.into_iter().next().map(|c| c.text);
            self.finish_to_idle();
            let effect = if first.is_some() {
                SessionEffect::Commit
            } else {
                SessionEffect::None
            };
            let mut resp = self.make_response(effect);
            resp.text = first;
            resp.strokes_cleared = true;
            resp.cancel_timer = true;
            return resp;
        }

        self.candidates = candidates;
        self.selected_index = 0;

        let delay = if self.phase == SessionPhase::Composing {
            auto_commit_pause_ms(&self.candidates).map(|d| d.saturating_sub(elapsed_ms))
        } else {
            None
        };
        let mut resp = self.make_response(SessionEffect::None);
        resp.auto_commit_delay_ms = delay;
        resp
    }

    /// Auto-commit pause timer (or 600 ms pending-key wait timer) fired for `generation`.
    pub fn timer_fired(&mut self, generation: u64) -> SessionResponse {
        if self.waiting_key_commit {
            if generation != self.generation || self.stroke_count == 0 {
                let mut resp = self.make_response(SessionEffect::None);
                resp.stale = true;
                return resp;
            }
            self.finish_to_idle();
            let mut resp = self.make_response(SessionEffect::None);
            resp.strokes_cleared = true;
            resp.cancel_timer = true;
            return resp;
        }

        if generation != self.generation
            || self.phase != SessionPhase::Composing
            || self.stroke_count == 0
            || self.candidates.is_empty()
        {
            let mut resp = self.make_response(SessionEffect::None);
            resp.stale = true;
            return resp;
        }
        let text = self.candidates[0].text.clone();
        self.stroke_count = 0;
        self.committed_text = Some(text.clone());
        self.selected_index = 0;
        self.recognition_pending = false;
        self.pre_stroke = None;
        self.phase = SessionPhase::Replaceable;

        let mut resp = self.make_response(SessionEffect::Commit);
        resp.text = Some(text);
        resp.strokes_cleared = true;
        resp.cancel_timer = true;
        resp
    }

    /// User tapped candidate at `index`.
    pub fn select_candidate(&mut self, index: usize) -> SessionResponse {
        if index >= self.candidates.len() {
            let mut resp = self.make_response(SessionEffect::None);
            resp.consumed = false;
            return resp;
        }
        match self.phase {
            SessionPhase::Writing | SessionPhase::Composing => {
                let text = self.candidates[index].text.clone();
                let had_strokes = self.stroke_count > 0;
                self.finish_to_idle();

                let mut resp = self.make_response(SessionEffect::Commit);
                resp.text = Some(text);
                resp.strokes_cleared = had_strokes;
                resp.cancel_timer = true;
                resp
            }
            SessionPhase::Replaceable => {
                if index == self.selected_index {
                    return self.make_response(SessionEffect::None);
                }
                let previous = self.committed_text.clone().unwrap_or_default();
                let delete_chars = previous.chars().count();
                let delete_utf16 = previous.encode_utf16().count();
                let text = self.candidates[index].text.clone();
                self.committed_text = Some(text.clone());
                self.selected_index = index;

                let mut resp = self.make_response(SessionEffect::Replace);
                resp.text = Some(text);
                resp.previous_text = Some(previous);
                resp.delete_chars = delete_chars;
                resp.delete_utf16 = delete_utf16;
                resp
            }
            SessionPhase::Idle => {
                let mut resp = self.make_response(SessionEffect::None);
                resp.consumed = false;
                resp
            }
        }
    }

    /// User tapped Backspace (⌫).
    pub fn backspace(&mut self) -> SessionResponse {
        self.waiting_key_commit = false;
        self.pre_stroke = None;
        if self.stroke_count > 0 {
            self.stroke_count -= 1;
            self.generation = crate::next_generation();
            if self.stroke_count == 0 {
                self.candidates.clear();
                self.selected_index = 0;
                self.recognition_pending = false;
                self.phase = SessionPhase::Idle;
                let mut resp = self.make_response(SessionEffect::None);
                resp.consumed = true;
                resp.pop_stroke = true;
                resp.strokes_cleared = true;
                resp.cancel_timer = true;
                resp
            } else {
                self.recognition_pending = true;
                self.phase = SessionPhase::Composing;
                let mut resp = self.make_response(SessionEffect::None);
                resp.consumed = true;
                resp.pop_stroke = true;
                resp.need_recognize = true;
                resp.cancel_timer = true;
                resp
            }
        } else {
            self.clear_replaceable();
            let mut resp = self.make_response(SessionEffect::None);
            resp.consumed = false;
            resp.cancel_timer = true;
            resp
        }
    }

    /// Called before handling Space, comma, period, question/exclamation mark,
    /// enter, or any other text key.
    pub fn before_key_commit(&mut self) -> SessionResponse {
        if self.stroke_count > 0 {
            if let Some(first) = self.candidates.first().map(|c| c.text.clone()) {
                self.finish_to_idle();
                let mut resp = self.make_response(SessionEffect::Commit);
                resp.text = Some(first);
                resp.strokes_cleared = true;
                resp.cancel_timer = true;
                return resp;
            }
            if self.waiting_key_commit {
                // Additional key pressed while waiting: keep original deadline and generation.
                return self.make_response(SessionEffect::Wait);
            }
            self.waiting_key_commit = true;
            self.pre_stroke = None;
            let mut resp = self.make_response(SessionEffect::Wait);
            resp.cancel_timer = true;
            resp.auto_commit_delay_ms = Some(PENDING_KEY_WAIT_TIMEOUT_MS);
            resp
        } else {
            self.clear_replaceable();
            self.make_response(SessionEffect::None)
        }
    }

    /// Cursor moved, selection changed, or external text was committed.
    pub fn invalidate_replace(&mut self) -> SessionResponse {
        self.clear_replaceable();
        self.make_response(SessionEffect::None)
    }

    /// Clear everything (keyboard switched, hidden, or reset).
    pub fn reset(&mut self) -> SessionResponse {
        let had_strokes = self.stroke_count > 0;
        self.finish_to_idle();

        let mut resp = self.make_response(SessionEffect::None);
        resp.strokes_cleared = had_strokes;
        resp.cancel_timer = true;
        resp
    }
}

/// Parse candidates from either a full recognize response object
/// `{"candidates":[...]}` or a bare JSON array `[{"text":"...","score":0.9}]`.
pub fn parse_candidates_json(raw: &str) -> Result<Vec<Candidate>, serde_json::Error> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    if trimmed.starts_with('[') {
        serde_json::from_str::<Vec<Candidate>>(trimmed)
    } else {
        #[derive(Deserialize)]
        struct Wrapper {
            #[serde(default)]
            candidates: Vec<Candidate>,
        }
        serde_json::from_str::<Wrapper>(trimmed).map(|w| w.candidates)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn c(text: &str, score: f32) -> Candidate {
        Candidate {
            text: text.to_string(),
            score,
        }
    }

    #[test]
    fn certain_result_schedules_500ms_and_uncertain_schedules_700ms() {
        let _guard = crate::test_generation_shared();
        let mut s = Session::new();
        s.stroke_down();
        let up = s.stroke_up();
        assert!(up.need_recognize);
        let gen = up.state.generation;

        // Certain: >= 0.85 and gap >= 0.25 -> 500 ms
        let r_certain = s.recognition_result(gen, vec![c("谢", 0.94), c("子", 0.30)], 0);
        assert_eq!(r_certain.auto_commit_delay_ms, Some(500));

        // Uncertain: close runner-up -> 700 ms
        let r_uncertain = s.recognition_result(gen, vec![c("谢", 0.90), c("謝", 0.82)], 0);
        assert_eq!(r_uncertain.auto_commit_delay_ms, Some(700));

        // Uncertain: low top score -> 700 ms
        let r_low = s.recognition_result(gen, vec![c("谢", 0.72)], 0);
        assert_eq!(r_low.auto_commit_delay_ms, Some(700));

        // Subtracts elapsed recognition time
        let r_elapsed = s.recognition_result(gen, vec![c("谢", 0.96)], 25);
        assert_eq!(r_elapsed.auto_commit_delay_ms, Some(475));
    }

    #[test]
    fn stale_recognition_and_timer_events_are_ignored() {
        let _guard = crate::test_generation_shared();
        let mut s = Session::new();
        s.stroke_down();
        let g1 = s.stroke_up().state.generation;
        // Start a second stroke before first recognition returns
        s.stroke_down();
        let g2 = s.stroke_up().state.generation;
        assert!(g2 > g1);

        let stale = s.recognition_result(g1, vec![c("一", 0.95)], 0);
        assert!(stale.stale);
        assert!(stale.state.candidates.is_empty());

        let stale_timer = s.timer_fired(g1);
        assert!(stale_timer.stale);
        assert_eq!(stale_timer.effect, SessionEffect::None);
    }

    #[test]
    fn auto_commit_keeps_candidates_for_replacement_until_invalidated() {
        let _guard = crate::test_generation_shared();
        let mut s = Session::new();
        s.stroke_down();
        let gen = s.stroke_up().state.generation;
        s.recognition_result(
            gen,
            vec![c("明天见", 0.92), c("明天見", 0.85), c("明夭见", 0.40)],
            0,
        );

        let committed = s.timer_fired(gen);
        assert_eq!(committed.effect, SessionEffect::Commit);
        assert_eq!(committed.text.as_deref(), Some("明天见"));
        assert!(committed.strokes_cleared);
        assert_eq!(committed.state.phase, SessionPhase::Replaceable);
        assert!(committed.state.replaceable);
        assert_eq!(committed.state.candidates.len(), 3);

        // Tapping same candidate is a no-op
        let same = s.select_candidate(0);
        assert_eq!(same.effect, SessionEffect::None);

        // Tapping candidate 1 replaces committed text
        let rep = s.select_candidate(1);
        assert_eq!(rep.effect, SessionEffect::Replace);
        assert_eq!(rep.previous_text.as_deref(), Some("明天见"));
        assert_eq!(rep.delete_chars, 3);
        assert_eq!(rep.delete_utf16, 3);
        assert_eq!(rep.text.as_deref(), Some("明天見"));
        assert_eq!(rep.state.selected_index, 1);
        assert!(rep.state.replaceable);

        // Cursor move clears the replacement window
        let inv = s.invalidate_replace();
        assert_eq!(inv.state.phase, SessionPhase::Idle);
        assert!(inv.state.candidates.is_empty());
    }

    #[test]
    fn tapping_candidate_while_composing_or_recognizing_takes_visible_candidate() {
        let _guard = crate::test_generation_shared();
        let mut s = Session::new();
        s.stroke_down();
        let g1 = s.stroke_up().state.generation;
        s.recognition_result(g1, vec![c("谢", 0.90), c("謝", 0.88)], 0);

        // Start a second stroke so a newer recognition g2 is now running while
        // the user still sees ["谢", "謝"].
        s.stroke_down();
        let g2 = s.stroke_up().state.generation;
        assert!(g2 > g1);

        // User taps candidate 1 ("謝") before g2 finishes.
        let tap = s.select_candidate(1);
        assert_eq!(tap.effect, SessionEffect::Commit);
        assert_eq!(tap.text.as_deref(), Some("謝"));
        assert!(tap.strokes_cleared);
        assert!(tap.cancel_timer);
        assert_eq!(tap.state.phase, SessionPhase::Idle);
        assert!(tap.state.candidates.is_empty());
        assert!(tap.state.generation > g2);

        // Late result for g2 is stale and ignored.
        let late = s.recognition_result(g2, vec![c("树", 0.95)], 20);
        assert!(late.stale);
    }

    #[test]
    fn backspace_pops_strokes_first_then_passes_through() {
        let _guard = crate::test_generation_shared();
        let mut s = Session::new();
        s.stroke_down();
        s.stroke_up();
        s.stroke_down();
        let g2 = s.stroke_up().state.generation;
        s.recognition_result(g2, vec![c("二", 0.92)], 0);

        // First backspace removes second stroke and triggers re-recognition
        let bs1 = s.backspace();
        assert!(bs1.consumed);
        assert!(bs1.pop_stroke);
        assert!(bs1.need_recognize);
        assert!(bs1.cancel_timer);
        assert_eq!(bs1.state.stroke_count, 1);

        // Second backspace removes last stroke and returns to idle
        let bs2 = s.backspace();
        assert!(bs2.consumed);
        assert!(bs2.pop_stroke);
        assert!(bs2.strokes_cleared);
        assert!(!bs2.need_recognize);
        assert_eq!(bs2.state.phase, SessionPhase::Idle);
        assert!(bs2.state.candidates.is_empty());

        // Third backspace passes through to host text deletion
        let bs3 = s.backspace();
        assert!(!bs3.consumed);
        assert!(!bs3.pop_stroke);
    }

    #[test]
    fn backspace_in_replaceable_clears_candidates_and_passes_through() {
        let _guard = crate::test_generation_shared();
        let mut s = Session::new();
        s.stroke_down();
        let gen = s.stroke_up().state.generation;
        s.recognition_result(gen, vec![c("谢", 0.96)], 0);
        s.timer_fired(gen);
        assert_eq!(s.snapshot().phase, SessionPhase::Replaceable);

        let bs = s.backspace();
        assert!(!bs.consumed);
        assert_eq!(bs.state.phase, SessionPhase::Idle);
        assert!(bs.state.candidates.is_empty());
    }

    #[test]
    fn space_or_punctuation_commits_strokes_first() {
        let _guard = crate::test_generation_shared();
        let mut s = Session::new();
        s.stroke_down();
        let gen = s.stroke_up().state.generation;
        s.recognition_result(gen, vec![c("好", 0.93), c("女", 0.20)], 0);

        let pre = s.before_key_commit();
        assert_eq!(pre.effect, SessionEffect::Commit);
        assert_eq!(pre.text.as_deref(), Some("好"));
        assert!(pre.strokes_cleared);
        assert!(pre.cancel_timer);
        assert_eq!(pre.state.phase, SessionPhase::Idle);
        assert!(pre.state.candidates.is_empty());
    }

    #[test]
    fn before_key_commit_before_first_result_waits_then_commits_and_preserves_key_order() {
        let _guard = crate::test_generation_shared();
        let mut s = Session::new();
        s.stroke_down();
        let gen = s.stroke_up().state.generation;

        // First key pressed before recognition returns -> wait 600 ms.
        let mut pending_keys: Vec<&str> = Vec::new();
        let w1 = s.before_key_commit();
        assert_eq!(w1.effect, SessionEffect::Wait);
        assert!(!w1.strokes_cleared);
        assert!(w1.cancel_timer);
        assert_eq!(w1.auto_commit_delay_ms, Some(PENDING_KEY_WAIT_TIMEOUT_MS));
        assert_eq!(w1.state.generation, gen);
        assert!(w1.state.waiting_key_commit);
        pending_keys.push("，");

        // Second key pressed while still waiting -> stays waiting, keeps timer & order.
        let w2 = s.before_key_commit();
        assert_eq!(w2.effect, SessionEffect::Wait);
        assert!(!w2.cancel_timer);
        assert_eq!(w2.auto_commit_delay_ms, None);
        assert_eq!(w2.state.generation, gen);
        pending_keys.push(" ");

        // Recognition arrives for `gen` -> commits first candidate; host replays keys in order.
        let res = s.recognition_result(gen, vec![c("好", 0.91), c("女", 0.20)], 30);
        assert_eq!(res.effect, SessionEffect::Commit);
        assert_eq!(res.text.as_deref(), Some("好"));
        assert!(res.strokes_cleared);
        assert!(res.cancel_timer);
        assert_eq!(res.state.phase, SessionPhase::Idle);
        assert!(!res.state.waiting_key_commit);

        let mut output = String::new();
        if let Some(text) = res.text {
            output.push_str(&text);
        }
        for key in pending_keys {
            output.push_str(key);
        }
        assert_eq!(output, "好， ");
    }

    #[test]
    fn before_key_commit_wait_clears_on_empty_result_or_600ms_timeout() {
        let _guard = crate::test_generation_shared();
        // Case A: empty / error recognition result while waiting.
        let mut s1 = Session::new();
        s1.stroke_down();
        let g1 = s1.stroke_up().state.generation;
        assert_eq!(s1.before_key_commit().effect, SessionEffect::Wait);

        let empty = s1.recognition_result(g1, Vec::new(), 40);
        assert_eq!(empty.effect, SessionEffect::None);
        assert!(empty.strokes_cleared);
        assert!(empty.cancel_timer);
        assert_eq!(empty.state.phase, SessionPhase::Idle);
        assert!(!empty.state.waiting_key_commit);

        // Case B: 600 ms timer fires before any recognition returns.
        let mut s2 = Session::new();
        s2.stroke_down();
        let g2 = s2.stroke_up().state.generation;
        let w = s2.before_key_commit();
        assert_eq!(w.effect, SessionEffect::Wait);
        assert_eq!(w.auto_commit_delay_ms, Some(600));

        let timed_out = s2.timer_fired(g2);
        assert!(!timed_out.stale);
        assert_eq!(timed_out.effect, SessionEffect::None);
        assert!(timed_out.strokes_cleared);
        assert!(timed_out.cancel_timer);
        assert_eq!(timed_out.state.phase, SessionPhase::Idle);
        assert!(!timed_out.state.waiting_key_commit);

        // Late recognition after timeout is ignored as stale.
        let late = s2.recognition_result(g2, vec![c("一", 0.9)], 650);
        assert!(late.stale);
    }

    #[test]
    fn stroke_cancel_restores_idle_composing_pending_and_replaceable() {
        let _guard = crate::test_generation_shared();
        // 1. From Idle -> strokeDown -> strokeCancel -> Idle.
        let mut s = Session::new();
        s.stroke_down();
        assert_eq!(s.snapshot().phase, SessionPhase::Writing);
        let c_idle = s.stroke_cancel();
        assert!(c_idle.consumed);
        assert_eq!(c_idle.state.phase, SessionPhase::Idle);
        assert_eq!(c_idle.state.stroke_count, 0);
        assert_eq!(c_idle.auto_commit_delay_ms, None);

        // 2. From Composing with candidates -> strokeDown -> strokeCancel -> Composing + restarted pause.
        s.stroke_down();
        let g1 = s.stroke_up().state.generation;
        s.recognition_result(g1, vec![c("一", 0.95), c("乙", 0.10)], 20);
        s.stroke_down();
        let c_comp = s.stroke_cancel();
        assert!(c_comp.consumed);
        assert_eq!(c_comp.state.phase, SessionPhase::Composing);
        assert_eq!(c_comp.state.stroke_count, 1);
        assert_eq!(c_comp.state.candidates[0].text, "一");
        assert!(!c_comp.need_recognize);
        assert_eq!(c_comp.auto_commit_delay_ms, Some(CERTAIN_PAUSE_MS));
        // Auto-commit timer with current generation succeeds after pause.
        let committed = s.timer_fired(c_comp.state.generation);
        assert_eq!(committed.effect, SessionEffect::Commit);
        assert_eq!(committed.text.as_deref(), Some("一"));
        assert_eq!(committed.state.phase, SessionPhase::Replaceable);

        // 3. From Replaceable -> strokeDown -> strokeCancel -> Replaceable restored.
        s.stroke_down();
        assert_eq!(s.snapshot().phase, SessionPhase::Writing);
        let c_rep = s.stroke_cancel();
        assert!(c_rep.consumed);
        assert_eq!(c_rep.state.phase, SessionPhase::Replaceable);
        assert_eq!(c_rep.state.candidates.len(), 2);

        // 4. From Composing while recognition was still pending -> strokeDown -> strokeCancel -> re-recognize.
        let mut s2 = Session::new();
        s2.stroke_down();
        let g_orig = s2.stroke_up().state.generation;
        s2.stroke_down(); // cancels g_orig while recognition was pending
        let c_pend = s2.stroke_cancel();
        assert!(c_pend.consumed);
        assert_eq!(c_pend.state.phase, SessionPhase::Composing);
        assert_eq!(c_pend.state.stroke_count, 1);
        assert!(c_pend.need_recognize);
        assert!(c_pend.state.generation > g_orig);
        assert_eq!(c_pend.auto_commit_delay_ms, None);
    }

    #[test]
    fn stroke_down_cancels_timer_and_clears_replaceable() {
        let _guard = crate::test_generation_shared();
        let mut s = Session::new();
        s.stroke_down();
        let gen = s.stroke_up().state.generation;
        s.recognition_result(gen, vec![c("谢", 0.95)], 0);
        s.timer_fired(gen);
        assert!(s.snapshot().replaceable);

        let down = s.stroke_down();
        assert!(down.cancel_timer);
        assert!(!down.state.replaceable);
        assert!(down.state.candidates.is_empty());
        assert_eq!(down.state.phase, SessionPhase::Writing);
    }

    #[test]
    fn parses_both_wrapped_and_bare_candidates_json() {
        let wrapped = r#"{"ok":true,"generation":3,"cancelled":false,"candidates":[{"text":"谢","score":0.95}]}"#;
        let bare = r#"[{"text":"谢","score":0.95}]"#;
        assert_eq!(parse_candidates_json(wrapped).unwrap().len(), 1);
        assert_eq!(parse_candidates_json(bare).unwrap().len(), 1);
    }
}
