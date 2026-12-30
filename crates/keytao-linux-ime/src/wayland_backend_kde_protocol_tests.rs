//! Exercise the real KDE dispatch handlers over an isolated Wayland socket.
//! The fake compositor follows KWin: deactivate deletes the server resources.

use super::*;
use crate::wayland_common::tempfile;
use std::{
    io::{Read, Write},
    os::unix::net::UnixStream,
    sync::{Mutex, MutexGuard, OnceLock},
    time::Duration,
};
use wayland_client::{protocol::wl_registry::WlRegistry, EventQueue};

#[path = "../../keytao-core/tests/support/smoke_fixture.rs"]
mod smoke_fixture;

struct RegistryState;
delegate_noop!(RegistryState: ignore WlRegistry);

struct Compositor {
    server: UnixStream,
    conn: Connection,
    queue: EventQueue<App>,
    app: App,
    input_method: ZwpInputMethodV1,
    engine: &'static CoreEngine,
    _rime: MutexGuard<'static, ()>,
}

impl Compositor {
    fn new() -> Self {
        static RIME: Mutex<()> = Mutex::new(());
        let rime = RIME
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        static ENGINE: OnceLock<CoreEngine> = OnceLock::new();
        let engine = ENGINE.get_or_init(|| {
            let dir = smoke_fixture::scratch_dir("kde-protocol");
            smoke_fixture::write(&dir).expect("write isolated Rime fixture");
            std::fs::write(
                dir.join(keytao_core::english_mode::SETTINGS_FILE),
                r#"{"cloudPrediction":{"enabled":true,"delayMs":0,"contextChars":8,"composing":false}}"#,
            )
            .expect("write prediction settings");
            let engine = CoreEngine::with_dirs(&dir, dir.to_string_lossy().into_owned());
            engine.init().expect("initialize isolated Rime fixture");
            engine
        });
        let (client, server) = UnixStream::pair().expect("Wayland socket pair");
        let conn = Connection::from_socket(client).expect("Wayland connection");
        let registry_queue = conn.new_event_queue::<RegistryState>();
        let registry = conn.display().get_registry(&registry_queue.handle(), ());
        let queue = conn.new_event_queue::<App>();
        let input_method = registry.bind::<ZwpInputMethodV1, _, _>(1, 1, &queue.handle(), ());
        let mut app = App::new(
            crate::engine::create_session(engine).expect("Rime session"),
            None,
        );
        app.renderer = None;
        app.input_method = Some(input_method.clone());
        let mut compositor = Self {
            server,
            conn,
            queue,
            app,
            input_method,
            engine,
            _rime: rime,
        };
        compositor.requests();
        compositor
    }

    fn event(&mut self, object: u32, opcode: u16, args: &[u32]) {
        let size = 8 + 4 * args.len();
        let mut bytes = Vec::with_capacity(size);
        bytes.extend_from_slice(&object.to_ne_bytes());
        bytes.extend_from_slice(&(((size as u32) << 16) | u32::from(opcode)).to_ne_bytes());
        for arg in args {
            bytes.extend_from_slice(&arg.to_ne_bytes());
        }
        self.server.write_all(&bytes).expect("send Wayland event");
    }

    fn dispatch(&mut self) {
        self.conn
            .prepare_read()
            .expect("prepare read")
            .read()
            .expect("read events");
        self.queue
            .dispatch_pending(&mut self.app)
            .expect("dispatch events");
    }

    fn activate(&mut self, id: u32) {
        self.event(self.input_method.id().protocol_id(), 0, &[id]);
        self.dispatch();
    }

    fn requests(&mut self) -> Vec<(u32, u16)> {
        self.conn.flush().expect("flush requests");
        self.server.set_nonblocking(true).unwrap();
        let mut bytes = Vec::new();
        match self.server.read_to_end(&mut bytes) {
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
            result => {
                result.expect("read requests");
            }
        }
        self.server.set_nonblocking(false).unwrap();
        let mut requests = Vec::new();
        let mut offset = 0;
        while offset < bytes.len() {
            let object = u32::from_ne_bytes(bytes[offset..offset + 4].try_into().unwrap());
            let header = u32::from_ne_bytes(bytes[offset + 4..offset + 8].try_into().unwrap());
            requests.push((object, header as u16));
            offset += (header >> 16) as usize;
        }
        requests
    }

    fn install_keymap(&mut self) {
        // A self-contained keymap avoids depending on the host's XKB files.
        let keymap = b"xkb_keymap {\n\
            xkb_keycodes { minimum = 8; maximum = 255; <AD04> = 27; <AC01> = 38; <SPCE> = 65; };\n\
            xkb_types { type \"ONE_LEVEL\" { modifiers = None; level_name[Level1] = \"Any\"; }; };\n\
            xkb_compatibility {};\n\
            xkb_symbols { key <AD04> { [ r ] }; key <AC01> { [ a ] }; key <SPCE> { [ space ] }; };\n\
        };\0";
        let mut fd = tempfile(libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING).unwrap();
        fd.write_all(keymap).unwrap();
        let keyboard = self.app.keyboard.clone().unwrap();
        <App as Dispatch<WlKeyboard, ()>>::event(
            &mut self.app,
            &keyboard,
            wl_keyboard::Event::Keymap {
                format: WEnum::Value(wl_keyboard::KeymapFormat::XkbV1),
                fd: fd.into(),
                size: keymap.len() as u32,
            },
            &(),
            &self.conn,
            &self.queue.handle(),
        );
        assert!(self.app.xkb_keymap.is_some());
    }
}

#[test]
fn panel_buffers_are_reused_only_after_compositor_release() {
    let mut compositor = Compositor::new();
    let registry_queue = compositor.conn.new_event_queue::<RegistryState>();
    let registry = compositor
        .conn
        .display()
        .get_registry(&registry_queue.handle(), ());
    let qh = compositor.queue.handle();
    let shm = registry.bind::<WlShm, _, _>(2, 1, &qh, ());
    let buffers = &mut compositor.app.panel_buffers;
    let first = buffers
        .write(0, &shm, &qh, (1, 1), 1, &[0; 4])
        .unwrap()
        .clone();
    assert_eq!(buffers.available_slot(), Some(1));
    buffers.write(1, &shm, &qh, (2, 2), 2, &[1; 16]).unwrap();
    assert_eq!(buffers.available_slot(), None);

    let requests = compositor.requests();
    assert_eq!(
        requests
            .iter()
            .filter(|&&req| req == (shm.id().protocol_id(), 0))
            .count(),
        1
    );
    compositor.event(first.id().protocol_id(), 0, &[]);
    compositor.dispatch();

    let buffers = &mut compositor.app.panel_buffers;
    assert_eq!(buffers.available_slot(), Some(0));
    let reused = buffers.write(0, &shm, &qh, (1, 1), 1, &[2; 4]).unwrap();
    assert_eq!(*reused, first);
    assert!(compositor.requests().is_empty());
}

#[test]
fn deactivate_retires_server_deleted_objects_without_sending_requests() {
    let mut compositor = Compositor::new();
    let context_id = 0xff00_0000;
    compositor.activate(context_id);
    let context = compositor.app.context.clone().unwrap();
    let keyboard = compositor.app.keyboard.clone().unwrap();
    compositor.requests();

    // KWin deletes both resources when it sends deactivate, before the client
    // can answer. A delayed destroy/release would hit an invalid object.
    compositor.event(compositor.input_method.id().protocol_id(), 1, &[context_id]);
    compositor.event(1, 1, &[keyboard.id().protocol_id()]); // wl_display.delete_id
    compositor.dispatch();

    assert!(
        !compositor.app.active,
        "deactivation must stop input immediately"
    );
    assert!(compositor.app.context.is_none());
    assert!(compositor.app.keyboard.is_none());
    assert!(!context.is_alive(), "retire the local context proxy too");
    assert!(!keyboard.is_alive(), "retire the local keyboard proxy too");
    assert!(
        compositor.requests().is_empty(),
        "never send requests to resources KWin deleted"
    );
}

#[test]
fn replacement_does_not_send_destructors_for_the_previous_context() {
    let mut compositor = Compositor::new();
    compositor.activate(0xff00_0000);
    let old_context = compositor.app.context.clone().unwrap();
    let old_keyboard = compositor.app.keyboard.clone().unwrap();
    compositor.requests();

    compositor.activate(0xff00_0001);
    let requests = compositor.requests();
    assert!(
        requests
            .iter()
            .all(|(id, _)| *id != old_context.id().protocol_id()
                && *id != old_keyboard.id().protocol_id()),
        "old-object requests: {requests:?}"
    );
    assert!(!old_context.is_alive());
    assert!(!old_keyboard.is_alive());
    assert!(compositor.app.active);
    assert_eq!(
        compositor.app.context.as_ref().unwrap().id().protocol_id(),
        0xff00_0001
    );
    // The replacement still grabs a keyboard, so native input can resume.
    assert_eq!(requests, vec![(0xff00_0001, 9)]);
}

#[test]
fn queued_events_from_an_old_keyboard_cannot_reach_the_new_context() {
    let mut compositor = Compositor::new();
    compositor.activate(0xff00_0000);
    let old_keyboard = compositor.app.keyboard.clone().unwrap();
    compositor.requests();

    // Both events are read before dispatching; replacing the context must
    // invalidate even keyboard events already waiting in the event queue.
    compositor.event(
        compositor.input_method.id().protocol_id(),
        0,
        &[0xff00_0001],
    );
    compositor.event(old_keyboard.id().protocol_id(), 3, &[42, 100, 30, 1]);
    compositor.event(old_keyboard.id().protocol_id(), 4, &[43, 0, 0, 0, 0]);
    compositor.dispatch();
    assert_eq!(
        compositor.app.last_key_serial, 0,
        "ignore stale key serials"
    );
    assert!(compositor.app.forwarded_keys.is_empty());
    assert_eq!(compositor.requests(), vec![(0xff00_0001, 9)]);
}

#[test]
fn repeated_focus_changes_keep_the_new_keyboard_working() {
    let mut compositor = Compositor::new();
    for index in 0..100 {
        // KWin may reuse a server-allocated context id after deactivation.
        let context_id = 0xff00_0000;
        compositor.activate(context_id);
        compositor.requests();
        let keyboard_id = compositor.app.keyboard.as_ref().unwrap().id().protocol_id();
        compositor.event(keyboard_id, 3, &[index + 1, 100, 30, 1]);
        compositor.dispatch();
        // Without a keymap, the real handler forwards this press; it must
        // always target the new context instead of losing input after a switch.
        assert_eq!(compositor.app.last_key_serial, index + 1);
        assert_eq!(compositor.requests(), vec![(context_id, 10)]);
        compositor.app.key_repeat.set_info(25, 0);
        compositor.app.key_repeat.arm(30, true);
        compositor.event(compositor.input_method.id().protocol_id(), 1, &[context_id]);
        compositor.event(1, 1, &[keyboard_id]);
        compositor.dispatch();
        assert!(compositor.app.key_repeat.key().is_none());
        assert!(compositor.app.forwarded_keys.is_empty());
        assert_eq!(compositor.app.last_key_serial, 0);
        compositor.app.handle_reload();
        assert!(
            compositor.requests().is_empty(),
            "reload after deactivate must not write through the old context"
        );
    }
}

#[test]
fn a_late_deactivate_for_the_old_context_leaves_the_replacement_active() {
    let mut compositor = Compositor::new();
    compositor.activate(0xff00_0000);
    compositor.requests();
    // Both events are queued before replacement retires the old proxy.
    compositor.event(
        compositor.input_method.id().protocol_id(),
        0,
        &[0xff00_0001],
    );
    compositor.event(
        compositor.input_method.id().protocol_id(),
        1,
        &[0xff00_0000],
    );
    compositor.dispatch();
    assert!(compositor.app.active);
    assert_eq!(
        compositor.app.context.as_ref().unwrap().id().protocol_id(),
        0xff00_0001
    );
    assert_eq!(compositor.requests(), vec![(0xff00_0001, 9)]);
}

#[test]
fn chinese_composition_and_commit_work_after_each_focus_change() {
    let mut compositor = Compositor::new();
    compositor
        .app
        .session
        .select_schema(smoke_fixture::SCHEMA_ID)
        .unwrap();
    compositor.app.session.set_ascii_mode(false);
    for _ in 0..10 {
        let context_id = 0xff00_0000;
        compositor.activate(context_id);
        compositor.install_keymap();
        compositor.requests();
        let keyboard_id = compositor.app.keyboard.as_ref().unwrap().id().protocol_id();
        for serial in 1..=2 {
            compositor.event(keyboard_id, 3, &[serial, 100, 30, 1]); // a
            compositor.dispatch();
        }
        assert!(!compositor.app.session.state().candidates.is_empty());
        compositor.requests();
        compositor.event(keyboard_id, 3, &[3, 100, 57, 1]); // Space selects 甲
        compositor.dispatch();
        assert_eq!(
            compositor
                .app
                .pending_kimpanel_state
                .as_ref()
                .and_then(|(state, _)| state.committed.as_deref()),
            Some(smoke_fixture::WORDS[0]),
        );
        let requests = compositor.requests();
        assert!(
            requests.contains(&(context_id, 1)),
            "Chinese commit must reach the client"
        );
        assert!(
            !requests.contains(&(context_id, 10)),
            "the selection key was consumed"
        );
        compositor.event(compositor.input_method.id().protocol_id(), 1, &[context_id]);
        compositor.event(1, 1, &[keyboard_id]);
        compositor.dispatch();
        assert!(compositor.requests().is_empty());
    }
}

#[test]
fn a_closed_wayland_socket_returns_an_error_instead_of_waiting_or_spinning() {
    let (sender, receiver) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut compositor = Compositor::new();
        let runtime = tokio::runtime::Runtime::new().unwrap();
        drop(compositor.server);
        let result = run_event_loop(
            &compositor.conn,
            &mut compositor.queue,
            &mut compositor.app,
            &runtime,
        );
        sender.send(result).unwrap();
    });
    let result = receiver
        .recv_timeout(Duration::from_secs(3))
        .expect("closed socket must wake the backend");
    assert!(result.is_err(), "disconnect must reach the recovery path");
}

#[test]
fn stale_correction_is_neither_shown_nor_deleted_on_kde() {
    let mut compositor = Compositor::new();
    let context_id = 0xff00_0000;
    compositor.activate(context_id);
    compositor.requests();

    // Send zwp_input_method_context_v1::Event::SurroundingText (opcode 0):
    // text = "格式文本" (12 UTF-8 bytes + NUL = 13 -> padded to 16), cursor = 12, anchor = 12.
    let text = "格式文本";
    let mut args = vec![(text.len() + 1) as u32];
    let mut padded = text.as_bytes().to_vec();
    padded.push(0);
    while padded.len() % 4 != 0 {
        padded.push(0);
    }
    for chunk in padded.chunks_exact(4) {
        args.push(u32::from_ne_bytes(chunk.try_into().unwrap()));
    }
    args.push(text.len() as u32);
    args.push(text.len() as u32);
    compositor.event(context_id, 0, &args);
    compositor.dispatch();

    // Stale correction targeting "格试文本" when surrounding text is already "格式文本".
    let mut stale_commit = ImeState::empty();
    stale_commit.prediction = true;
    stale_commit.committed = Some("格式文本".into());
    stale_commit.delete_before = 4;
    stale_commit.replace_original = Some("格试文本".into());
    let theme = ResolvedImeTheme::default();
    compositor.app.commit_state_to_context(&stale_commit, &theme);
    let requests = compositor.requests();
    // Must not send delete_surrounding_text (opcode 5) or commit_string (opcode 1) for stale text.
    assert!(
        !requests.iter().any(|&(id, op)| id == context_id && (op == 1 || op == 5)),
        "stale correction must not delete or commit on mismatch, got requests={requests:?}"
    );
}

#[test]
fn mid_char_and_missing_surrounding_text_never_delete_or_commit_correction_on_kde() {
    let mut compositor = Compositor::new();
    let context_id = 0xff00_0000;
    compositor.activate(context_id);
    compositor.requests();

    let mut correction_commit = ImeState::empty();
    correction_commit.prediction = true;
    correction_commit.committed = Some("格式文本".into());
    correction_commit.delete_before = 4;
    correction_commit.replace_original = Some("格试文本".into());
    let theme = ResolvedImeTheme::default();

    // Case 1: no SurroundingText received at all.
    compositor
        .app
        .commit_state_to_context(&correction_commit, &theme);
    let requests = compositor.requests();
    assert!(
        !requests
            .iter()
            .any(|&(id, op)| id == context_id && (op == 1 || op == 5)),
        "missing surrounding text must not delete or commit correction, got requests={requests:?}"
    );

    // Case 2: mid-character UTF-8 byte offset (cursor=2, anchor=2 inside "格式文本").
    let text = "格式文本";
    let mut args = vec![(text.len() + 1) as u32];
    let mut padded = text.as_bytes().to_vec();
    padded.push(0);
    while padded.len() % 4 != 0 {
        padded.push(0);
    }
    for chunk in padded.chunks_exact(4) {
        args.push(u32::from_ne_bytes(chunk.try_into().unwrap()));
    }
    args.push(2);
    args.push(2);
    compositor.event(context_id, 0, &args);
    compositor.dispatch();

    compositor
        .app
        .commit_state_to_context(&correction_commit, &theme);
    let requests = compositor.requests();
    assert!(
        !requests
            .iter()
            .any(|&(id, op)| id == context_id && (op == 1 || op == 5)),
        "mid-char surrounding text must not delete or commit correction, got requests={requests:?}"
    );
}

#[test]
fn kde_forwarded_key_and_arrival_orders_and_click() {
    struct StaticCorrectionProvider;
    impl keytao_core::PredictionProvider for StaticCorrectionProvider {
        fn predict(
            &self,
            _request: &keytao_core::PredictionRequest,
        ) -> Result<Vec<keytao_core::PredictionItem>, String> {
            Ok(vec![keytao_core::PredictionItem {
                text: "乙".into(),
                kind: keytao_core::PredictionKind::Correction,
                replace: Some("甲".into()),
                delete_chars: Some(1),
                commit_text: Some("乙".into()),
            }])
        }
    }

    let mut compositor = Compositor::new();
    compositor
        .engine
        .set_prediction_provider(Some(std::sync::Arc::new(StaticCorrectionProvider)));
    let (arr_tx, arr_rx) = std::sync::mpsc::channel();
    compositor
        .app
        .session
        .set_state_callback(Some(std::sync::Arc::new(move || {
            let _ = arr_tx.send(());
        })));
    compositor
        .app
        .session
        .select_schema(smoke_fixture::SCHEMA_ID)
        .unwrap();
    compositor.app.session.set_ascii_mode(false);

    let context_id = 0xff00_0000;
    compositor.activate(context_id);
    // Install extended keymap with Tab(15), BackSpace(14), Left(105), a(30), z(44), v(47).
    let keymap = b"xkb_keymap {\n\
        xkb_keycodes { minimum = 8; maximum = 255; <BKSP> = 22; <TAB> = 23; <AC01> = 38; <AB01> = 52; <AB04> = 55; <LEFT> = 113; };\n\
        xkb_types { type \"ONE_LEVEL\" { modifiers = None; level_name[Level1] = \"Any\"; }; };\n\
        xkb_compatibility {};\n\
        xkb_symbols { key <BKSP> { [ BackSpace ] }; key <TAB> { [ Tab ] }; key <AC01> { [ a ] }; key <AB01> { [ z ] }; key <AB04> { [ v ] }; key <LEFT> { [ Left ] }; };\n\
    };\0";
    let mut fd = tempfile(libc::MFD_CLOEXEC | libc::MFD_ALLOW_SEALING).unwrap();
    fd.write_all(keymap).unwrap();
    let keyboard = compositor.app.keyboard.clone().unwrap();
    <App as Dispatch<WlKeyboard, ()>>::event(
        &mut compositor.app,
        &keyboard,
        wl_keyboard::Event::Keymap {
            format: WEnum::Value(wl_keyboard::KeymapFormat::XkbV1),
            fd: fd.into(),
            size: keymap.len() as u32,
        },
        &(),
        &compositor.conn,
        &compositor.queue.handle(),
    );
    compositor.requests();

    let send_surr = |compositor: &mut Compositor, text: &str| {
        let mut args = vec![(text.len() + 1) as u32];
        let mut padded = text.as_bytes().to_vec();
        padded.push(0);
        while padded.len() % 4 != 0 {
            padded.push(0);
        }
        for chunk in padded.chunks_exact(4) {
            args.push(u32::from_ne_bytes(chunk.try_into().unwrap()));
        }
        args.push(text.len() as u32);
        args.push(text.len() as u32);
        compositor.event(context_id, 0, &args);
        compositor.dispatch();
    };

    let theme = ResolvedImeTheme::default();
    let commit_and_wait = |compositor: &mut Compositor| {
        let _ = compositor.app.session.process_key_result(b'a' as u32, 0);
        let _ = compositor.app.session.process_key_result(b'a' as u32, 0);
        let commit = compositor.app.session.select_candidate_on_page(0).unwrap();
        assert_eq!(commit.committed.as_deref(), Some("甲"));
        compositor.app.commit_state_to_context(&commit, &theme);
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while !compositor.app.session.peek_state().prediction {
            let rem = deadline.saturating_duration_since(std::time::Instant::now());
            assert!(!rem.is_zero(), "timed out waiting for KDE prediction");
            let _ = arr_rx.recv_timeout(rem);
        }
    };

    // 1. PROBE kde_forwarded_key: forwarding BackSpace, Left, Ctrl+A, Ctrl+Z, Ctrl+V
    // must invalidate surrounding_text and end prediction so nothing is deleted.
    for (evdev, mods) in [
        (14u32, 0u32),                    // BackSpace
        (105u32, 0u32),                   // Left
        (30u32, RIME_MOD_CONTROL),        // Ctrl+A
        (44u32, RIME_MOD_CONTROL),        // Ctrl+Z
        (47u32, RIME_MOD_CONTROL),        // Ctrl+V
    ] {
        compositor.app.mods = 0;
        send_surr(&mut compositor, "甲");
        compositor.app.mods = mods;
        let qh = compositor.queue.handle();
        compositor
            .app
            .handle_key_event(evdev, wl_keyboard::KeyState::Pressed, &qh);
        compositor.app.mods = 0;
        assert!(
            !compositor
                .app
                .surrounding_text
                .allows_inline_replacement(Some("甲")),
            "kde_forwarded_key: forwarding evdev={evdev} mods={mods:#x} must invalidate surrounding_text"
        );
        compositor.requests();
        let mut stale = ImeState::empty();
        stale.prediction = true;
        stale.committed = Some("乙".into());
        stale.delete_before = 1;
        stale.replace_original = Some("甲".into());
        compositor.app.commit_state_to_context(&stale, &theme);
        let reqs = compositor.requests();
        assert!(
            !reqs
                .iter()
                .any(|&(id, op)| id == context_id && (op == 1 || op == 5)),
            "kde_forwarded_key: must not delete/commit after forwarding evdev={evdev} mods={mods:#x}, got {reqs:?}"
        );
    }

    // 2. Order B (prediction before echo) on KDE: expected snapshot shows card,
    // real echo permits accepting.
    send_surr(&mut compositor, "");
    commit_and_wait(&mut compositor);
    {
        let qh = compositor.queue.handle();
        compositor.app.handle_prediction(&qh);
    }
    assert!(
        compositor.app.session.peek_state().prediction,
        "KDE Order B: expected snapshot must allow showing correction before echo"
    );
    send_surr(&mut compositor, "甲");
    compositor.requests();
    {
        let qh = compositor.queue.handle();
        compositor
            .app
            .handle_key_event(15, wl_keyboard::KeyState::Pressed, &qh); // Tab accepts
    }
    let reqs = compositor.requests();
    assert!(
        reqs.iter().any(|&(id, op)| id == context_id && op == 5),
        "KDE Order B: Tab must delete surrounding text after matching real echo, got {reqs:?}"
    );

    // 3. Order A (echo before prediction) + click (new surrounding text) on KDE.
    send_surr(&mut compositor, "");
    commit_and_wait(&mut compositor);
    send_surr(&mut compositor, "甲");
    {
        let qh = compositor.queue.handle();
        compositor.app.handle_prediction(&qh);
    }
    assert!(compositor.app.session.peek_state().prediction);
    // Click moves caret to unrelated text -> clears correction, Tab deletes nothing.
    send_surr(&mut compositor, "别的内容");
    assert!(!compositor.app.session.peek_state().prediction);
    compositor.requests();
    {
        let qh = compositor.queue.handle();
        compositor
            .app
            .handle_key_event(15, wl_keyboard::KeyState::Pressed, &qh);
    }
    let reqs = compositor.requests();
    assert!(!reqs.iter().any(|&(id, op)| id == context_id && op == 5));

    compositor.engine.set_prediction_provider(None);
}

#[test]
fn kde_context_reset_event_cancels_active_voice_dictation() {
    let dir = smoke_fixture::scratch_dir("kde-voice-b2");
    let _voice_guard = crate::voice::install_test_global_voice(
        Some(crate::voice::test_fake_helper(&dir, None)),
        Some(std::path::PathBuf::from("/fake/model.gguf")),
    );

    let mut compositor = Compositor::new();
    let context_id = 0xff00_0000;
    compositor.activate(context_id);
    compositor.requests();

    let field_before = compositor.app.field_id();
    assert!(matches!(
        crate::voice::global().on_voice_toggle(field_before, true, true),
        crate::voice::ToggleOutcome::Handled(_)
    ));
    assert!(crate::voice::global().is_active_for(field_before));
    compositor.app.voice.voice_bar = Some(crate::voice::VoiceBarFrame {
        dictation: 1,
        phase: keytao_theme::voice_bar::VoiceBarPhase::Listening,
        text: "测试".into(),
        level: 0.4,
        anim_time: Duration::from_millis(16),
        opacity: 1.0,
        offset_y: 0.0,
        reduce_motion: true,
    });

    // B2: Dispatch the real Wayland `zwp_input_method_context_v1::Event::Reset`
    // (opcode 1) over the socket. It must cancel voice, rotate field_epoch, and
    // clear voice UI immediately.
    compositor.event(context_id, 1, &[]);
    compositor.dispatch();

    assert!(
        !crate::voice::global().is_active_for(field_before),
        "KDE Event::Reset must cancel active voice dictation"
    );
    assert_ne!(
        compositor.app.field_id(),
        field_before,
        "KDE Event::Reset must rotate field_epoch"
    );
    assert!(compositor.app.voice.voice_bar.is_none());

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn activate_syncs_voice_gate_and_missing_helper_matches_main_with_open_composition() {
    crate::reload_bus::set_engine_enabled(true);
    let guard = crate::voice::install_test_global_voice(None, None);
    let mut compositor = Compositor::new();
    compositor.activate(0xff00_0000);
    compositor.install_keymap();
    compositor.app.session.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
    compositor.app.session.set_ascii_mode(false);
    assert!(!compositor.app.session.voice_available());

    // Open composition with 'a' (evdev 30), then press Ctrl+Alt+R (evdev 19).
    let qh = compositor.queue.handle();
    compositor
        .app
        .handle_key_event(30, wl_keyboard::KeyState::Pressed, &qh);
    assert!(!compositor.app.session.peek_state().preedit.is_empty());

    compositor.app.mods = keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT;
    compositor
        .app
        .handle_key_event(19, wl_keyboard::KeyState::Pressed, &qh);
    compositor.app.mods = 0;

    assert!(!crate::voice::global().is_active_for(compositor.app.field_id()));
    assert!(compositor.app.forwarded_keys.contains(&19));
    assert!(
        !compositor.app.session.peek_state().preedit.is_empty(),
        "helper-missing Ctrl+Alt+R must leave open composition intact like main"
    );

    // Helper installed -> next activation enables the core voice gate.
    guard.set_resolvers(
        Some(keytao_voice::HelperSpec {
            program: std::path::PathBuf::from("/usr/bin/true"),
            args: Vec::new(),
            mic: true,
        }),
        None,
    );
    compositor.activate(0xff00_0001);
    assert!(compositor.app.session.voice_available());
    assert!(compositor.app.session.state().voice_shortcut.is_some());

    // Helper removed -> next activation disables it again.
    guard.set_resolvers(None, None);
    compositor.activate(0xff00_0002);
    assert!(!compositor.app.session.voice_available());
    assert!(compositor.app.session.state().voice_shortcut.is_none());
}

#[test]
fn kde_tray_menu_click_starts_commits_composition_waits_for_refocus_and_honors_password_fields() {
    crate::reload_bus::set_engine_enabled(true);
    let dir = smoke_fixture::scratch_dir("kde-voice-menu");
    let runtime_dir = dir.join("runtime");
    std::fs::create_dir_all(&runtime_dir).unwrap();
    let _rt_guard = crate::reload_bus::install_test_voice_menu_runtime_dir(runtime_dir.clone());

    // Fake helper that stays listening on START (1) and delivers DONE (0x14) only on FINISH (3).
    let helper_script = dir.join("finish-helper.py");
    std::fs::write(
        &helper_script,
        r#"import json, struct, sys
def send(kind, message):
    out = json.dumps(message, ensure_ascii=False).encode()
    sys.stdout.buffer.write(struct.pack('<BI', kind, len(out)) + out)
    sys.stdout.buffer.flush()
while True:
    header = sys.stdin.buffer.read(5)
    if len(header) < 5:
        break
    kind, size = struct.unpack('<BI', header)
    payload = sys.stdin.buffer.read(size)
    if kind == 1:
        send(0x11, {'id': json.loads(payload)['id']})
    elif kind == 3:
        send(0x14, {'id': json.loads(payload)['id'], 'text': '语音菜单文本'})
"#,
    )
    .unwrap();
    let helper = keytao_voice::HelperSpec {
        program: std::path::PathBuf::from("/usr/bin/env"),
        args: vec![
            "python3".into(),
            "-u".into(),
            helper_script.display().to_string(),
        ],
        mic: true,
    };
    let _voice_guard = crate::voice::install_test_global_voice(
        Some(helper),
        Some(std::path::PathBuf::from("/fake/model.gguf")),
    );

    let (mut watcher, existing) = crate::reload_bus::VoiceSignalWatcher::new();
    assert!(!existing);
    let mut compositor = Compositor::new();
    let context_id = 0xff00_0000;
    compositor.activate(context_id);
    compositor.install_keymap();
    compositor
        .app
        .session
        .select_schema(smoke_fixture::SCHEMA_ID)
        .unwrap();
    compositor.app.session.set_ascii_mode(false);
    compositor.requests();

    let wait_listening = |compositor: &mut Compositor| {
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        while std::time::Instant::now() < deadline {
            {
                let qh = compositor.queue.handle();
                compositor.app.tick_voice(&qh);
            }
            if compositor.app.voice.voice_bar.is_some()
                || compositor
                    .app
                    .voice
                    .voice_aux_last
                    .as_deref()
                    .is_some_and(|t| t.starts_with("🎤"))
            {
                return;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        panic!("dictation did not reach Listening (READY) within 3s");
    };

    // 1) Open composition, then click tray voice menu while context already has settled focus.
    {
        let qh = compositor.queue.handle();
        compositor
            .app
            .handle_key_event(30, wl_keyboard::KeyState::Pressed, &qh);
    }
    assert!(!compositor.app.session.peek_state().preedit.is_empty());
    compositor.requests();

    crate::reload_bus::request_voice_toggle();
    assert!(
        watcher.handle_revents(libc::POLLIN),
        "KWin process must wake via inotify on tray click"
    );
    let settled = std::time::Instant::now() + Duration::from_millis(60);
    compositor.app.menu_voice_gate.on_click_notified(settled);
    {
        let qh = compositor.queue.handle();
        assert!(compositor.app.maybe_claim_menu_voice_toggle(&qh, settled));
        // Second claim sees nothing left.
        assert!(!compositor.app.maybe_claim_menu_voice_toggle(&qh, settled));
    }
    let field_active = compositor.app.field_id();
    assert!(crate::voice::global().is_active_for(field_active));
    assert!(
        compositor.app.session.peek_state().preedit.is_empty(),
        "open composition must be committed first on menu click"
    );
    let reqs = compositor.requests();
    assert!(
        reqs.iter().any(|&(id, op)| id == context_id && op == 1),
        "expected commit_string (opcode 1) for open composition: {reqs:?}"
    );
    // Menu click must not mark any physical key as swallowed.
    assert!(!compositor
        .app
        .swallowed_ai_keys
        .take_release(crate::ai_actions::LinuxPhysicalKey::new(19, b'r' as u32), None));

    // Wait until helper answers START with READY (Listening) before clicking again;
    // toggling while still in Starting cancels instead of finishing (same as shortcut).
    wait_listening(&mut compositor);

    // Clicking the menu again while listening ends dictation normally and commits recognized text.
    crate::reload_bus::request_voice_toggle();
    assert!(watcher.handle_revents(libc::POLLIN));
    let settled2 = std::time::Instant::now() + Duration::from_millis(60);
    compositor.app.menu_voice_gate.on_click_notified(settled2);
    {
        let qh = compositor.queue.handle();
        assert!(compositor.app.maybe_claim_menu_voice_toggle(&qh, settled2));
    }
    let deadline = std::time::Instant::now() + Duration::from_secs(3);
    let mut saw_voice_commit = false;
    while std::time::Instant::now() < deadline {
        {
            let qh = compositor.queue.handle();
            compositor.app.tick_voice(&qh);
        }
        let reqs = compositor.requests();
        if reqs.iter().any(|&(id, op)| id == context_id && op == 1) {
            saw_voice_commit = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(saw_voice_commit, "second tray click must finish dictation and commit text");

    // 2) Tray menu took focus while idle (Deactivate) -> click waits until Activate settles (50 ms).
    compositor.event(compositor.input_method.id().protocol_id(), 1, &[context_id]);
    compositor.dispatch();
    assert!(!compositor.app.active);

    crate::reload_bus::request_voice_toggle();
    assert!(watcher.handle_revents(libc::POLLIN));
    compositor
        .app
        .menu_voice_gate
        .on_click_notified(std::time::Instant::now());
    {
        let qh = compositor.queue.handle();
        assert!(
            !compositor
                .app
                .maybe_claim_menu_voice_toggle(&qh, std::time::Instant::now()),
            "inactive KWin backend must not claim the request before refocus"
        );
    }

    // Focus returns to a normal field -> must wait 50 ms before claiming.
    let context_id_2 = 0xff00_0001;
    let before_activate_2 = std::time::Instant::now();
    compositor.activate(context_id_2);
    {
        let qh = compositor.queue.handle();
        assert!(
            !compositor
                .app
                .maybe_claim_menu_voice_toggle(&qh, before_activate_2),
            "must not claim immediately on Activate before 50 ms settle"
        );
        let timeout = compositor
            .app
            .menu_voice_gate
            .poll_timeout_ms(before_activate_2, true);
        assert_eq!(
            timeout, 50,
            "waiting click on unsettled focus must arm 50 ms settle timeout"
        );
        let after_settle = std::time::Instant::now() + Duration::from_millis(60);
        assert!(compositor
            .app
            .maybe_claim_menu_voice_toggle(&qh, after_settle));
    }
    assert!(crate::voice::global().is_active_for(compositor.app.field_id()));
    wait_listening(&mut compositor);

    // 3) L1: Deactivate cancels running dictation -> menu click within 5 s takes request and starts nothing.
    compositor.event(compositor.input_method.id().protocol_id(), 1, &[context_id_2]);
    compositor.dispatch();
    crate::reload_bus::request_voice_toggle();
    assert!(watcher.handle_revents(libc::POLLIN));
    compositor
        .app
        .menu_voice_gate
        .on_click_notified(std::time::Instant::now());
    let context_id_3 = 0xff00_0002;
    compositor.activate(context_id_3);
    {
        let qh = compositor.queue.handle();
        let after_settle = std::time::Instant::now() + Duration::from_millis(60);
        assert!(compositor
            .app
            .maybe_claim_menu_voice_toggle(&qh, after_settle));
    }
    assert!(
        !crate::voice::global().is_active_for(compositor.app.field_id()),
        "L1: menu click within 5 s of focus-out cancel must not start a new dictation"
    );
    assert!(crate::reload_bus::claim_voice_toggle_request().is_none());

    // 4) L2: Deactivate, click tray, Activate, delayed ContentType(PASSWORD) arrives before settle -> no claim/start.
    compositor.event(compositor.input_method.id().protocol_id(), 1, &[context_id_3]);
    compositor.dispatch();
    crate::reload_bus::request_voice_toggle();
    assert!(watcher.handle_revents(libc::POLLIN));
    compositor
        .app
        .menu_voice_gate
        .on_click_notified(std::time::Instant::now());
    let context_id_4 = 0xff00_0003;
    let before_activate_4 = std::time::Instant::now();
    compositor.activate(context_id_4);
    {
        let qh = compositor.queue.handle();
        assert!(!compositor
            .app
            .maybe_claim_menu_voice_toggle(&qh, before_activate_4));
    }
    // Delayed ContentType(hint=0, purpose=8 [password]) arrives in a separate packet before 50 ms.
    compositor.event(context_id_4, 2, &[0, 8]);
    compositor.dispatch();
    assert!(!compositor.app.session.input_policy().composing);
    {
        let qh = compositor.queue.handle();
        let after_settle = std::time::Instant::now() + Duration::from_millis(60);
        assert!(!compositor
            .app
            .maybe_claim_menu_voice_toggle(&qh, after_settle));
    }
    assert!(
        !crate::voice::global().is_active_for(compositor.app.field_id()),
        "L2: password field arriving before focus settle must not start dictation"
    );

    let _ = std::fs::remove_dir_all(&dir);
}
