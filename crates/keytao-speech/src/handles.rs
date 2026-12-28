//! Shared handle table for the C FFI (`c_api`) and Android JNI (`android_jni`).
//!
//! Hands out monotonic non-zero integer IDs mapped to `Arc<SpeechHandle>` entries, never raw
//! heap addresses. Unknown, closed, or null (0) handles safely return an error or do nothing.
//! No mutex is ever held while joining a worker thread, running inference, or invoking a callback.

use std::collections::HashMap;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use crate::engine::Recognizer;
use crate::error::Error;
use crate::session::{Session, SessionControl, Update};

enum HandleState {
    Idle(Recognizer),
    /// `Recognizer` is checked out by `transcribe()` outside the lock.
    Transcribing,
    Streaming(Session),
    /// `Session` is checked out by `finish()`, `start()`, or `transcribe()` outside the lock.
    Busy,
    Closed,
}

struct HandleInner {
    state: HandleState,
    closed: bool,
    transcribe_cancel: Option<Arc<AtomicBool>>,
    active_session: Option<SessionControl>,
}

impl HandleInner {
    fn is_on_active_worker_thread(&self) -> bool {
        self.active_session
            .as_ref()
            .is_some_and(SessionControl::is_worker_thread)
    }
}

struct SpeechHandle {
    inner: Mutex<HandleInner>,
}

struct HandleTable {
    next_id: AtomicUsize,
    entries: Mutex<HashMap<usize, Arc<SpeechHandle>>>,
}

impl HandleTable {
    fn new() -> Self {
        Self {
            next_id: AtomicUsize::new(1),
            entries: Mutex::new(HashMap::new()),
        }
    }

    fn insert(&self, rec: Recognizer) -> usize {
        let handle = Arc::new(SpeechHandle {
            inner: Mutex::new(HandleInner {
                state: HandleState::Idle(rec),
                closed: false,
                transcribe_cancel: None,
                active_session: None,
            }),
        });
        let mut map = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            let id = self.next_id.fetch_add(1, Ordering::Relaxed);
            if id == 0 || map.contains_key(&id) {
                continue;
            }
            map.insert(id, handle);
            return id;
        }
    }

    fn get(&self, id: usize) -> Option<Arc<SpeechHandle>> {
        if id == 0 {
            return None;
        }
        let map = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        map.get(&id).cloned()
    }

    fn remove(&self, id: usize) -> Option<Arc<SpeechHandle>> {
        if id == 0 {
            return None;
        }
        let mut map = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        map.remove(&id)
    }
}

fn table() -> &'static HandleTable {
    static TABLE: OnceLock<HandleTable> = OnceLock::new();
    TABLE.get_or_init(HandleTable::new)
}

/// Truncates `s` to at most `max_bytes` bytes without splitting a UTF-8 code point.
pub(crate) fn truncate_utf8(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

/// Opens a recognizer from `path` and registers it in the shared handle table.
pub(crate) fn open(path: &Path) -> Result<usize, Error> {
    let rec = Recognizer::open(path)?;
    Ok(table().insert(rec))
}

/// Runs a blocking single-shot transcription on handle `id` without holding locks during inference.
pub(crate) fn transcribe(id: usize, samples: &[i16]) -> Result<String, Error> {
    let handle = table()
        .get(id)
        .ok_or_else(|| Error::Engine("unknown or closed recognizer handle".into()))?;

    loop {
        let mut stale_session: Option<Session> = None;
        let acquired: Option<(Recognizer, Arc<AtomicBool>)>;

        {
            let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
            if inner.is_on_active_worker_thread() {
                return Err(Error::Engine(
                    "cannot call transcribe from inside update callback".into(),
                ));
            }
            if inner.closed {
                return Err(Error::Engine("recognizer handle is closed".into()));
            }
            match std::mem::replace(&mut inner.state, HandleState::Busy) {
                HandleState::Idle(rec) => {
                    let flag = Arc::new(AtomicBool::new(false));
                    inner.state = HandleState::Transcribing;
                    inner.transcribe_cancel = Some(Arc::clone(&flag));
                    acquired = Some((rec, flag));
                }
                HandleState::Streaming(sess) if sess.control().is_cancelled() => {
                    stale_session = Some(sess);
                    acquired = None;
                }
                HandleState::Streaming(sess) => {
                    inner.state = HandleState::Streaming(sess);
                    return Err(Error::Engine(
                        "recognizer is busy in an active streaming session".into(),
                    ));
                }
                other => {
                    inner.state = other;
                    return Err(Error::Engine("recognizer is busy or closed".into()));
                }
            }
        }

        if let Some(sess) = stale_session {
            let rec = sess.into_recognizer();
            let mut drop_rec = None;
            {
                let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
                inner.active_session = None;
                if inner.closed {
                    inner.state = HandleState::Closed;
                    drop_rec = Some(rec);
                } else {
                    inner.state = HandleState::Idle(rec);
                }
            }
            if drop_rec.is_some() {
                drop(drop_rec);
                return Err(Error::Engine("recognizer handle is closed".into()));
            }
            continue;
        }

        let (mut rec, flag) = acquired.expect("recognizer acquired");
        let res = rec.transcribe(samples, &flag);

        let mut drop_rec = None;
        {
            let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
            inner.transcribe_cancel = None;
            if inner.closed {
                inner.state = HandleState::Closed;
                drop_rec = Some(rec);
            } else {
                inner.state = HandleState::Idle(rec);
            }
        }
        drop(drop_rec);
        return res;
    }
}

/// Starts a streaming session on handle `id`, stopping any prior session outside the handle lock.
pub(crate) fn start<F>(id: usize, callback: Option<F>) -> Result<(), Error>
where
    F: FnMut(Update) + Send + 'static,
{
    let handle = table()
        .get(id)
        .ok_or_else(|| Error::Engine("unknown or closed recognizer handle".into()))?;

    let mut old_session: Option<Session> = None;
    let mut rec_opt: Option<Recognizer> = None;

    {
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        if inner.is_on_active_worker_thread() {
            return Err(Error::Engine(
                "cannot call start from inside update callback".into(),
            ));
        }
        if inner.closed {
            return Err(Error::Engine("recognizer handle is closed".into()));
        }
        match std::mem::replace(&mut inner.state, HandleState::Busy) {
            HandleState::Idle(rec) => {
                rec_opt = Some(rec);
            }
            HandleState::Streaming(sess) => {
                old_session = Some(sess);
            }
            other => {
                inner.state = other;
                return Err(Error::Engine("recognizer is busy or closed".into()));
            }
        }
    }

    let rec = if let Some(sess) = old_session {
        sess.cancel();
        sess.into_recognizer()
    } else {
        rec_opt.expect("idle recognizer")
    };

    let mut drop_rec = None;
    {
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        if inner.closed {
            inner.active_session = None;
            inner.state = HandleState::Closed;
            drop_rec = Some(rec);
        } else {
            let session = match callback {
                Some(cb) => Session::with_callback(rec, cb),
                None => Session::new(rec),
            };
            inner.active_session = Some(session.control());
            inner.state = HandleState::Streaming(session);
        }
    }
    if drop_rec.is_some() {
        drop(drop_rec);
        return Err(Error::Engine("recognizer handle is closed".into()));
    }
    Ok(())
}

/// Pushes PCM16 audio into an active streaming session. Safe to call from inside a callback.
pub(crate) fn push(id: usize, samples: &[i16]) {
    if samples.is_empty() {
        return;
    }
    let Some(handle) = table().get(id) else {
        return;
    };
    let control = {
        let inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        if inner.closed {
            None
        } else {
            inner.active_session.clone()
        }
    };
    if let Some(ctrl) = control {
        ctrl.push(samples);
    }
}

/// Finishes the active streaming session and returns its final text.
/// While waiting, `cancel(id)` or `close(id)` from another thread will abort this call.
pub(crate) fn finish(id: usize) -> Result<String, Error> {
    let handle = table()
        .get(id)
        .ok_or_else(|| Error::Engine("unknown or closed recognizer handle".into()))?;

    let mut session = {
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        if inner.is_on_active_worker_thread() {
            return Err(Error::Engine(
                "cannot call finish from inside update callback".into(),
            ));
        }
        match std::mem::replace(&mut inner.state, HandleState::Busy) {
            HandleState::Streaming(sess) => sess,
            other => {
                inner.state = other;
                return Err(Error::Engine("no active streaming session".into()));
            }
        }
    };

    let result = session.finish();
    let rec = session.into_recognizer();

    let mut drop_rec = None;
    {
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.active_session = None;
        if inner.closed {
            inner.state = HandleState::Closed;
            drop_rec = Some(rec);
        } else {
            inner.state = HandleState::Idle(rec);
        }
    }
    drop(drop_rec);
    result
}

/// Cancels an active `transcribe`, active streaming session, or waiting `finish`.
/// Safe to call from inside a callback without deadlocking or joining the worker thread.
/// When called from another thread, waits for a running callback at most 200 ms, then returns
/// without waiting for an in-flight recognition pass.
pub(crate) fn cancel(id: usize) {
    let Some(handle) = table().get(id) else {
        return;
    };
    let control = {
        let inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(ref flag) = inner.transcribe_cancel {
            flag.store(true, Ordering::Release);
        }
        inner.active_session.clone()
    };
    if let Some(ctrl) = control {
        let _ = ctrl.cancel();
    }
}

/// Removes `id` from the handle table, cancels any active work (waiting at most 200 ms for a
/// running callback), and lets the last user free it.
/// Safe to call twice, with an unknown/null ID, concurrently with `finish`, or from a callback.
pub(crate) fn close(id: usize) {
    let Some(handle) = table().remove(id) else {
        return;
    };
    let mut drop_rec: Option<Recognizer> = None;
    let mut drop_sess: Option<Session> = None;
    let control: Option<SessionControl>;

    {
        let mut inner = handle.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.closed = true;
        if let Some(ref flag) = inner.transcribe_cancel {
            flag.store(true, Ordering::Release);
        }
        control = inner.active_session.clone();
        match std::mem::replace(&mut inner.state, HandleState::Closed) {
            HandleState::Idle(rec) => {
                drop_rec = Some(rec);
            }
            HandleState::Streaming(sess) => {
                inner.active_session = None;
                drop_sess = Some(sess);
            }
            HandleState::Transcribing => {
                inner.state = HandleState::Transcribing;
            }
            HandleState::Busy => {
                inner.state = HandleState::Busy;
            }
            HandleState::Closed => {}
        }
    }

    // If `drop_sess` is Some, dropping it runs `Session::drop` which cancels with a single
    // 200 ms callback wait cap and detaches rather than hanging if a callback is blocked.
    // Otherwise (e.g. `finish()` checked out the session), cancel via `control` directly.
    if drop_sess.is_some() {
        drop(drop_sess);
    } else if let Some(ctrl) = control {
        let _ = ctrl.cancel();
    }
    drop(drop_rec);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn truncate_utf8_respects_char_boundaries() {
        assert_eq!(truncate_utf8("hello", 10), "hello");
        assert_eq!(truncate_utf8("hello", 3), "hel");
        assert_eq!(truncate_utf8("hello", 0), "");
        // 3-byte CJK chars
        let zh = "错误消息";
        assert_eq!(truncate_utf8(zh, 0), "");
        assert_eq!(truncate_utf8(zh, 1), "");
        assert_eq!(truncate_utf8(zh, 2), "");
        assert_eq!(truncate_utf8(zh, 3), "错");
        assert_eq!(truncate_utf8(zh, 4), "错");
        assert_eq!(truncate_utf8(zh, 5), "错");
        assert_eq!(truncate_utf8(zh, 6), "错误");
        // 4-byte emoji & CJK Ext B
        let four = "😀𠀀a";
        assert_eq!(truncate_utf8(four, 3), "");
        assert_eq!(truncate_utf8(four, 4), "😀");
        assert_eq!(truncate_utf8(four, 7), "😀");
        assert_eq!(truncate_utf8(four, 8), "😀𠀀");
        assert_eq!(truncate_utf8(four, 9), "😀𠀀a");
    }

    #[test]
    fn unknown_and_zero_handles_are_safe() {
        assert!(transcribe(0, &[]).is_err());
        assert!(transcribe(999_999, &[]).is_err());
        assert!(start::<fn(Update)>(0, None).is_err());
        assert!(start::<fn(Update)>(999_999, None).is_err());
        assert!(finish(0).is_err());
        assert!(finish(999_999).is_err());
        push(0, &[1, 2, 3]);
        push(999_999, &[1, 2, 3]);
        cancel(0);
        cancel(999_999);
        close(0);
        close(999_999);
    }
}
