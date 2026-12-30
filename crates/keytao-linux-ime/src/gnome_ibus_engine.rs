//! IBus engine backend for GNOME Wayland.
//!
//! GNOME/mutter does NOT support zwp_input_method_manager_v2.  Instead it
//! runs its own ibus-daemon and exposes input methods as IBus engines.
//!
//! This module implements the IBus Engine protocol:
//!   1. Connect to the ibus-daemon's own bus (IBUS_ADDRESS, not the session bus).
//!   2. Serve org.freedesktop.IBus.Factory at /org/freedesktop/IBus/Factory and
//!      own the component name so the daemon can find the factory.
//!   3. Call org.freedesktop.IBus.RegisterComponent for sessions where no
//!      component XML is installed.
//!   4. When the user switches to "keytao" in GNOME Settings / ibus-setup,
//!      the daemon calls Factory.CreateEngine("keytao").
//!   5. We create an engine object and return its path.
//!   6. The daemon routes ProcessKeyEvent calls to our engine object.
//!   7. Our engine emits CommitText / UpdatePreeditText / UpdateLookupTable
//!      signals which the daemon proxies to the focused application.

use crate::{
    engine::{client_preedit, panel_has_composition, ControlAltTap, CoreEngine, ImeSession},
    ibus_shared::{
        self, ibus_engine_desc, ibus_lookup_table_value, ibus_preedit_text_variant,
        ibus_text_as_variant, ibus_text_variant, state_to_panel_model, ContentTypeState,
        CursorLocation, IbusSurroundingText, KeyOutcome, ModeIndicator,
    },
    panel::{spawn_x11_overlay_panel, OverlayPanelMessage},
    voice::{self, BackendKind, FieldId},
    voice_wiring::{self, BackendVoiceGuard, IbusCommitStep},
};
use keytao_core::{runtime_log, ImeState};
use keytao_theme::ThemeResolver;
use std::sync::{
    atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering},
    Arc, Mutex,
};
use std::time::{Duration, Instant};
use zbus::{interface, object_server::SignalContext, proxy, zvariant};

// ── IBus constants ────────────────────────────────────────────────────────────

/// `IBusPreeditFocusMode::CLEAR`.  The engine drops the composition itself when
/// the input context goes away (see `focus_out`), so the client must not commit
/// the leftover preedit; the protocol's other value is `COMMIT` (1).
const IBUS_ENGINE_PREEDIT_CLEAR: u32 = 0;

/// `IBusPropType::NORMAL` and `IBusPropState::UNCHECKED`.
const IBUS_PROP_TYPE_NORMAL: u32 = 0;
const IBUS_PROP_STATE_UNCHECKED: u32 = 0;

/// Key of the conversion-mode property the panel shows in its indicator.
const MODE_PROPERTY_KEY: &str = "InputMode";

/// Bus name the component owns; it must match `<name>` in the component XML and
/// the name inside `ibus_component()`, because that is how ibus-daemon looks up
/// the factory of a component it started.
const IBUS_COMPONENT_BUS_NAME: &str = "org.freedesktop.IBus.KeyTao";

/// Well-known name of the desktop's own IBus panel (gnome-shell, ibus-ui-gtk3).
const IBUS_PANEL_BUS_NAME: &str = "org.freedesktop.IBus.Panel";

/// Draw the X11 overlay even when the desktop has its own panel.
const FORCE_OVERLAY_ENV: &str = "KEYTAO_IME_FORCE_OVERLAY";

/// Maximum time standalone `--ibus-engine` retries connecting before letting
/// `wait_for_frontends`'s 3-second startup deadline fire.
const STANDALONE_CONNECT_TIMEOUT: Duration = Duration::from_millis(2_500);

/// Delay before reconnecting after an established IBus connection drops.
const RECONNECT_DELAY: Duration = Duration::from_millis(250);

// ── IBus type builders ────────────────────────────────────────────────────────

/// Build an IBusPropList: `("IBusPropList", a{sv}, av)`.
fn ibus_prop_list_variant(props: Vec<zvariant::Value<'static>>) -> zvariant::Value<'static> {
    use zvariant::{Array, Dict, Signature, StructureBuilder, Value};
    let sig_s = Signature::try_from("s").unwrap();
    let sig_v = Signature::try_from("v").unwrap();
    let empty_dict = Dict::new(sig_s, sig_v.clone());
    let mut items = Array::new(sig_v);
    for prop in props {
        items.append(Value::Value(Box::new(prop))).ok();
    }
    let list = StructureBuilder::new()
        .add_field("IBusPropList".to_owned())
        .append_field(Value::Dict(empty_dict))
        .append_field(Value::Array(items))
        .build();
    Value::Structure(list)
}

/// Build an IBusProperty:
/// `("IBusProperty", a{sv}, key, type, label, icon, tooltip, sensitive,
///   visible, state, sub_props, symbol)`.
fn ibus_property_variant(
    key: &str,
    label: &str,
    symbol: &str,
    tooltip: &str,
) -> zvariant::Value<'static> {
    use zvariant::{Dict, Signature, StructureBuilder, Value};
    let sig_s = Signature::try_from("s").unwrap();
    let sig_v = Signature::try_from("v").unwrap();
    let empty_dict = Dict::new(sig_s, sig_v);
    let property = StructureBuilder::new()
        .add_field("IBusProperty".to_owned())
        .append_field(Value::Dict(empty_dict))
        .add_field(key.to_owned())
        .add_field(IBUS_PROP_TYPE_NORMAL)
        .append_field(ibus_text_as_variant(label))
        .add_field(String::new()) // icon
        .append_field(ibus_text_as_variant(tooltip))
        .add_field(true) // sensitive
        .add_field(true) // visible
        .add_field(IBUS_PROP_STATE_UNCHECKED)
        .append_field(Value::Value(Box::new(ibus_prop_list_variant(Vec::new()))))
        .append_field(ibus_text_as_variant(symbol))
        .build();
    Value::Structure(property)
}

fn ibus_mode_property_variant(ascii_mode: bool) -> zvariant::Value<'static> {
    let (label, symbol) = if ascii_mode {
        ("英文", "英")
    } else {
        ("中文", "中")
    };
    ibus_property_variant(MODE_PROPERTY_KEY, label, symbol, label)
}

/// Build an IBusComponent OwnedValue containing the keytao engine descriptor.
/// D-Bus type: (sa{sv}ssssssssavavav)
fn ibus_component() -> zvariant::OwnedValue {
    use zvariant::{Array, Dict, OwnedValue, Signature, StructureBuilder, Value};

    let sig_s = Signature::try_from("s").unwrap();
    let sig_v = Signature::try_from("v").unwrap();
    let empty_dict = Dict::new(sig_s, sig_v.clone());

    // engines array: av of IBusEngineDesc (each wrapped as v inside av)
    let mut engines = Array::new(sig_v.clone());
    let engine_ov: OwnedValue = ibus_engine_desc();
    let engine_v = Value::try_from(engine_ov).expect("engine value");
    engines
        .append(Value::Value(Box::new(engine_v)))
        .expect("append engine");

    let empty_paths = Array::new(sig_v.clone());
    let empty_sub = Array::new(sig_v);

    let exec = std::env::current_exe()
        .ok()
        .and_then(|p| p.to_str().map(String::from))
        .unwrap_or_else(|| "keytao-ime".to_string());

    let component = StructureBuilder::new()
        .add_field("IBusComponent".to_owned())
        .append_field(Value::Dict(empty_dict))
        .add_field(IBUS_COMPONENT_BUS_NAME.to_owned())
        .add_field("KeyTao Input Method".to_owned())
        .add_field(env!("CARGO_PKG_VERSION").to_owned())
        .add_field("free".to_owned())
        .add_field("KeyTao Team".to_owned())
        .add_field("https://keytao.app".to_owned())
        .add_field(format!("{exec} --ibus-engine"))
        .add_field("keytao".to_owned())
        .append_field(Value::Array(empty_paths)) // observed_paths
        .append_field(Value::Array(empty_sub)) // sub_components
        .append_field(Value::Array(engines)) // engines
        .build();

    zvariant::OwnedValue::try_from(Value::Structure(component)).expect("ibus_component")
}

// ── IBusBus proxy (to call RegisterComponent on the existing daemon) ──────────

#[proxy(
    interface = "org.freedesktop.IBus",
    default_service = "org.freedesktop.IBus",
    default_path = "/org/freedesktop/IBus"
)]
trait IBusBusDaemon {
    async fn list_active_engines(&self) -> zbus::Result<Vec<zvariant::OwnedValue>>;
    async fn register_component(&self, component: &zvariant::Value<'_>) -> zbus::Result<()>;
}

// ── IBus Factory (we expose this so the daemon can call CreateEngine) ─────────

pub struct IBusFactory {
    engine: CoreEngine,
    counter: Arc<AtomicU32>,
    theme_resolver: Arc<ThemeResolver>,
    x11_panel_tx: Option<crate::panel::OverlaySender>,
    force_overlay: bool,
    panel_available: Arc<AtomicBool>,
}

#[interface(name = "org.freedesktop.IBus.Factory")]
impl IBusFactory {
    async fn create_engine(
        &self,
        engine_name: &str,
        #[zbus(object_server)] server: &zbus::ObjectServer,
        #[zbus(connection)] connection: &zbus::Connection,
    ) -> zbus::fdo::Result<zvariant::OwnedObjectPath> {
        tracing::info!("IBus Factory: CreateEngine({engine_name})");
        let n = self.counter.fetch_add(1, Ordering::SeqCst);
        let path = format!("/org/freedesktop/IBus/engines/keytao{n}");
        let session = crate::engine::create_session(&self.engine)
            .map_err(|e| zbus::fdo::Error::Failed(e.to_string()))?;
        let signal_ctxt = SignalContext::new(connection, path.clone()).ok();
        let cursor = Arc::new(CursorLocation::default());
        let deployment = ibus_shared::IbusDeploymentHint::new(
            session.clone(),
            signal_ctxt.clone(),
            None,
            "org.freedesktop.IBus.Engine",
            self.x11_panel_tx.clone(),
            cursor.clone(),
        );
        let engine_field = Arc::new(AtomicU64::new(next_gnome_field_id()));
        let menu_voice = Arc::new(ibus_shared::MenuVoiceSync::default());
        let voice_task = Arc::new(Mutex::new(voice_wiring::VoiceTickerSlot::default()));
        let voice_menu_task = signal_ctxt.clone().map(|ctxt| {
            let menu_voice = menu_voice.clone();
            tokio::spawn(async move {
                menu_voice
                    .run_watcher(|| async {
                        let Ok(iface) = ctxt.connection().object_server().interface::<_, IBusEngine>(ctxt.path()).await else {
                            return std::ops::ControlFlow::Break(());
                        };
                        let guard = iface.get().await;
                        let (clicked, wait) = menu_voice.try_claim(guard.session.input_policy().composing);
                        if let Some(clicked_at_ms) = clicked {
                            guard.toggle_voice(&ctxt, voice_wiring::VoiceTrigger::Menu { clicked_at_ms }, None).await;
                        }
                        std::ops::ControlFlow::Continue(wait)
                    })
                    .await;
            })
            .abort_handle()
        });
        server
            .at(
                path.clone(),
                IBusEngine {
                    field_id: engine_field.clone(),
                    menu_voice: menu_voice.clone(),
                    session: session.clone(),
                    control_alt_tap: ControlAltTap::default(),
                    swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys::default(),
                    theme_resolver: self.theme_resolver.clone(),
                    cursor,
                    deployment: deployment.clone(),
                    mode: ModeIndicator::new(),
                    x11_panel_tx: self.x11_panel_tx.clone(),
                    force_overlay: self.force_overlay,
                    panel_available: self.panel_available.clone(),
                    content_type: ContentTypeState::new(),
                    surrounding_text: IbusSurroundingText::default(),
                    ui_state: Mutex::new(GnomeUiState::default()),
                    voice_task: voice_task.clone(),
                    signal_ctxt,
                },
            )
            .await
            .map_err(|e| zbus::fdo::Error::Failed(e.to_string()))?;
        // The daemon destroys engines through org.freedesktop.IBus.Service, so
        // that interface has to live at the same path as the engine.
        server
            .at(
                path.clone(),
                IBusEngineService {
                    field_id: engine_field,
                    menu_voice,
                    voice_task,
                    voice_menu_task: Mutex::new(voice_menu_task),
                    session,
                    deployment: deployment.clone(),
                    x11_panel_tx: self.x11_panel_tx.clone(),
                },
            )
            .await
            .map_err(|e| zbus::fdo::Error::Failed(e.to_string()))?;
        deployment.watch_reload(|ctxt| async move {
            if !crate::reload_bus::engine_enabled() {
                voice::global().on_daemon_disabled();
            }
            let server = ctxt.connection().object_server();
            if let Ok(engine) = server.interface::<_, IBusEngine>(ctxt.path()).await {
                // Serialize reset with key replies that may still be publishing.
                engine.get_mut().await.reset(ctxt.clone()).await;
            }
        });
        deployment.watch_prediction(|ctxt| async move {
            let server = ctxt.connection().object_server();
            if let Ok(engine) = server.interface::<_, IBusEngine>(ctxt.path()).await {
                let guard = engine.get().await;
                if !crate::reload_bus::engine_enabled() || !guard.session.input_policy().composing {
                    return;
                }
                let pruned = guard.surrounding_text.prune_session(&guard.session);
                let state = guard.session.peek_state();
                if state.prediction || state.cloud_start.is_some() || state.prediction_loading || pruned {
                    guard.apply_ime_state(state, &ctxt).await;
                }
            }
        });
        zvariant::OwnedObjectPath::try_from(path)
            .map_err(|e| zbus::fdo::Error::Failed(e.to_string()))
    }
}

/// `org.freedesktop.IBus.Service` for the factory: the daemon calls it when it
/// drops the component.  Engines are destroyed through their own object, so
/// there is nothing to release here.
pub struct IBusFactoryService;

#[interface(name = "org.freedesktop.IBus.Service")]
impl IBusFactoryService {
    async fn destroy(&self) {
        tracing::info!("IBus Factory: Destroy");
    }
}

// ── IBus Engine ───────────────────────────────────────────────────────────────

static NEXT_GNOME_FIELD_ID: AtomicU64 = AtomicU64::new(1);

fn next_gnome_field_id() -> u64 {
    NEXT_GNOME_FIELD_ID.fetch_add(1, Ordering::Relaxed)
}

#[derive(Default)]
struct GnomeUiState {
    preedit: Option<(String, usize, bool)>,
    lookup_visible: bool,
}

impl GnomeUiState {
    fn clear(&mut self) {
        self.preedit = None;
        self.lookup_visible = false;
    }
}

pub struct IBusEngine {
    field_id: Arc<AtomicU64>,
    menu_voice: Arc<ibus_shared::MenuVoiceSync>,
    session: ImeSession,
    control_alt_tap: ControlAltTap,
    swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys,
    deployment: Arc<ibus_shared::IbusDeploymentHint>,
    theme_resolver: Arc<ThemeResolver>,
    cursor: Arc<CursorLocation>,
    mode: ModeIndicator,
    /// `None` when the desktop already runs its own IBus panel at startup or no
    /// X11 display is available.
    x11_panel_tx: Option<crate::panel::OverlaySender>,
    force_overlay: bool,
    panel_available: Arc<AtomicBool>,
    content_type: ContentTypeState,
    surrounding_text: IbusSurroundingText,
    ui_state: Mutex<GnomeUiState>,
    voice_task: Arc<Mutex<voice_wiring::VoiceTickerSlot<tokio::task::AbortHandle>>>,
    /// Signal context for paths that do not get one from the caller, such as the
    /// `ContentType` property setter.
    signal_ctxt: Option<SignalContext<'static>>,
}

impl IBusEngine {
    fn current_field_id(&self) -> FieldId {
        FieldId::GnomeEngine(self.field_id.load(Ordering::Acquire))
    }

    fn rotate_field_id(&self) -> FieldId {
        let next = next_gnome_field_id();
        let prev = self.field_id.swap(next, Ordering::AcqRel);
        let _ = voice::global().end_field(FieldId::GnomeEngine(prev), voice::FieldEnd::Other);
        FieldId::GnomeEngine(next)
    }

    fn stop_voice_task(&self) -> bool {
        if let Some(handle) = self
            .voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
        {
            // Never abort the currently running task; returning `None` ends it
            // cleanly after UI teardown finishes.
            if tokio::task::try_id() != Some(handle.id()) {
                handle.abort();
            }
            true
        } else {
            false
        }
    }

    fn mark_voice_task_exiting(&self, token: u64) {
        self.voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .mark_exiting(token);
    }

    fn is_current_voice_task(&self, token: u64) -> bool {
        self.voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .is_current(token)
    }

    fn finish_voice_task(&self, token: u64) {
        self.voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .finish(token);
    }

    async fn hide_voice_ui(&self) {
        self.overlay(OverlayPanelMessage::VoiceHide);
        self.deployment.set_voice_aux(None, !self.draws_candidates()).await;
    }

    /// Single "this field has ended" entry point for GNOME IBus engine.
    async fn end_voice_field(&self, reason: voice::FieldEnd) {
        let field = self.current_field_id();
        let ended = voice::global().end_field(field, reason);
        let stopped = self.stop_voice_task();
        if ended || stopped {
            self.hide_voice_ui().await;
        }
    }

    fn has_open_composition(&self) -> bool {
        let state = self.session.peek_state();
        let theme = self.theme_resolver.current_for_key_path();
        panel_has_composition(&state, &theme.ui)
            || !state.preedit.is_empty()
            || !state.candidates.is_empty()
    }

    async fn apply_voice_tick(
        &self,
        tick: voice::VoiceTick,
        ctxt: &SignalContext<'_>,
        ticker_token: Option<u64>,
    ) -> Option<Duration> {
        let ui = voice_wiring::plan_ibus_ui(&tick, self.draws_candidates());
        if ui.stop_ticker {
            if let Some(token) = ticker_token {
                self.mark_voice_task_exiting(token);
            }
        }
        let step = voice_wiring::plan_ibus_commit_step(
            tick.commit,
            true,
            false,
            self.session.input_policy().composing,
            crate::reload_bus::engine_enabled(),
            self.has_open_composition(),
        );
        match step {
            IbusCommitStep::None => {}
            IbusCommitStep::CancelSensitive => {
                self.end_voice_field(voice::FieldEnd::Other).await;
                return None;
            }
            IbusCommitStep::CancelDisabled => {
                voice::global().on_daemon_disabled();
                self.stop_voice_task();
                self.hide_voice_ui().await;
                return None;
            }
            IbusCommitStep::CommitComposition => {
                let _ = IBusEngine::update_preedit_text(
                    ctxt,
                    ibus_text_variant(""),
                    0,
                    false,
                    IBUS_ENGINE_PREEDIT_CLEAR,
                )
                .await;
                self.ui_state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .preedit = None;
                if let Some(comp_text) = self
                    .session
                    .commit_composition()
                    .as_ref()
                    .and_then(|s| s.committed.as_deref())
                    .filter(|t| !t.is_empty())
                {
                    let _ = IBusEngine::commit_text(ctxt, ibus_text_variant(comp_text)).await;
                    self.surrounding_text.apply_commit("", comp_text);
                    let _ = Self::require_surrounding_text(ctxt).await;
                }
                self.clear_ui(ctxt).await;
                self.deployment
                    .apply_state(&ImeState::empty(), false, false)
                    .await;
            }
            IbusCommitStep::WriteText { id, text } => {
                // Never log recognized voice text; break habit chain on voice commit.
                self.session.invalidate_prediction_context();
                let ok = IBusEngine::commit_text(ctxt, ibus_text_variant(&text))
                    .await
                    .is_ok();
                if ok {
                    self.surrounding_text.apply_commit("", &text);
                    let _ = Self::require_surrounding_text(ctxt).await;
                }
                voice::global().report_commit_result(self.current_field_id(), id, ok);
            }
        }
        if ticker_token.is_some_and(|token| !self.is_current_voice_task(token)) {
            return None;
        }
        if let Some(frame) = ui.show_overlay {
            self.overlay(OverlayPanelMessage::VoiceShow {
                owner: self.current_field_id(),
                frame,
                anchor: self.cursor.anchor(),
            });
        } else if ui.hide_overlay {
            self.overlay(OverlayPanelMessage::VoiceHide);
        }
        self.deployment
            .set_voice_aux(ui.aux_text, ui.force_system_aux)
            .await;
        if ui.stop_ticker {
            if let Some(token) = ticker_token {
                self.finish_voice_task(token);
            } else {
                self.stop_voice_task();
            }
        }
        tick.next_poll
    }

    fn ensure_voice_ticker(&self, dictation: u64, initial_delay: Duration) {
        let Some(ctxt) = self.signal_ctxt.clone() else {
            return;
        };
        let mut slot = self
            .voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !slot.needs_spawn(dictation, tokio::task::AbortHandle::is_finished) {
            return;
        }
        let token = slot.reserve_token();
        let handle = tokio::spawn(async move {
            let mut delay = initial_delay;
            loop {
                tokio::time::sleep(delay).await;
                let server = ctxt.connection().object_server();
                let Ok(iface) = server.interface::<_, IBusEngine>(ctxt.path()).await else {
                    break;
                };
                let guard = iface.get().await;
                if !crate::reload_bus::engine_enabled() {
                    voice::global().on_daemon_disabled();
                    guard.finish_voice_task(token);
                    guard.hide_voice_ui().await;
                    break;
                }
                let comp_open = guard.has_open_composition();
                let tick = voice::global().tick(guard.current_field_id(), comp_open);
                match guard.apply_voice_tick(tick, &ctxt, Some(token)).await {
                    Some(next) => delay = next,
                    None => {
                        guard.finish_voice_task(token);
                        break;
                    }
                }
            }
        })
        .abort_handle();
        if let Some(old) = slot.install(token, dictation, handle) {
            if tokio::task::try_id() != Some(old.id()) {
                old.abort();
            }
        }
    }

    async fn toggle_voice(
        &self,
        ctxt: &SignalContext<'_>,
        trigger: voice_wiring::VoiceTrigger,
        committed: Option<&str>,
    ) -> bool {
        let is_menu = matches!(trigger, voice_wiring::VoiceTrigger::Menu { .. });
        if is_menu {
            crate::engine::sync_voice_available(&self.session, voice::global().is_available());
        }
        let Some(tick) = voice_wiring::handle_ibus_voice_toggle(
            self.current_field_id(),
            trigger,
            Some(&self.swallowed_ai_keys),
            self.session.input_policy().composing,
            crate::reload_bus::engine_enabled(),
            voice::global(),
        ) else {
            return false;
        };
        let menu_comp = is_menu.then(|| self.session.commit_composition()).flatten();
        let text = committed
            .or_else(|| menu_comp.as_ref().and_then(|s| s.committed.as_deref()))
            .filter(|t| !t.is_empty());
        if let Some(text) = text {
            let _ = IBusEngine::update_preedit_text(
                ctxt,
                ibus_text_variant(""),
                0,
                false,
                IBUS_ENGINE_PREEDIT_CLEAR,
            )
            .await;
            let _ = IBusEngine::commit_text(ctxt, ibus_text_variant(text)).await;
            self.surrounding_text.apply_commit("", text);
            let _ = Self::require_surrounding_text(ctxt).await;
        }
        self.clear_ui(ctxt).await;
        self.deployment
            .apply_state(&ImeState::empty(), false, false)
            .await;
        let dictation = tick.dictation;
        if let Some(delay) = self.apply_voice_tick(tick, ctxt, None).await {
            self.ensure_voice_ticker(dictation, delay);
        }
        true
    }

    fn overlay(&self, message: OverlayPanelMessage) {
        if let Some(tx) = &self.x11_panel_tx {
            let _ = tx.send(message);
        }
    }

    /// Whether the engine, not the desktop panel, draws the candidate list.
    fn draws_candidates(&self) -> bool {
        self.x11_panel_tx.is_some()
            && should_draw_overlay(
                self.force_overlay,
                self.panel_available.load(Ordering::Relaxed),
                true,
            )
    }

    async fn clear_ui(&self, ctxt: &SignalContext<'_>) {
        self.ui_state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clear();
        let _ = IBusEngine::hide_preedit_text(ctxt).await;
        let _ = IBusEngine::hide_lookup_table(ctxt).await;
        self.overlay(OverlayPanelMessage::Hide);
    }

    fn show_mode_hint(&self, ascii_mode: bool) {
        self.overlay(OverlayPanelMessage::ModeHint {
            ascii_mode,
            anchor: self.cursor.anchor(),
        });
    }

    /// Announce the conversion-mode indicator, showing the mode Rime is actually
    /// in rather than the one this engine object last saw.
    async fn register_mode_property(&self, ctxt: &SignalContext<'_>) {
        let ascii_mode = self.session.state().is_english_mode();
        self.mode.adopt(ascii_mode);
        let props = ibus_prop_list_variant(vec![ibus_mode_property_variant(ascii_mode)]);
        let _ = IBusEngine::register_properties(ctxt, props).await;
    }

    /// Keep the panel indicator and the overlay hint in sync with Rime's mode.
    async fn apply_mode_change(&self, ascii_mode: bool, show_hint: bool, ctxt: &SignalContext<'_>) {
        let Some(change) = self.mode.update(ascii_mode, show_hint) else {
            return;
        };
        let _ =
            IBusEngine::update_property(ctxt, ibus_mode_property_variant(change.ascii_mode)).await;
        if change.hint {
            self.show_mode_hint(change.ascii_mode);
        }
    }

    fn note_key_left_to_application(&self, keyval: u32, state: u32) {
        if state & keytao_core::RIME_RELEASE_MASK != 0
            || keytao_core::key_policy::is_modifier_keysym(keyval)
        {
            return;
        }
        self.surrounding_text.invalidate();
        self.session
            .key_left_to_application(keyval, ibus_shared::normalize_ibus_mods(state));
    }

    async fn apply_ime_state(&self, mut ime_state: ImeState, ctxt: &SignalContext<'_>) {
        let ascii_mode = ime_state.is_english_mode();
        let theme = self.theme_resolver.current_for_key_path();
        let hide_candidate_panel =
            theme.ui.hide_candidate_panel && !ime_state.is_package_switcher();
        let allow_inline_replacement = ime_state.delete_before > 0
            && self
                .surrounding_text
                .allows_inline_replacement(ime_state.replace_original.as_deref());
        if let Some(ref text) = ime_state.committed {
            if !text.is_empty() {
                tracing::debug!("IBus Engine CommitText: {} chars", text.chars().count());
                tracing::trace!("IBus Engine CommitText: {text:?}");
                let _ = IBusEngine::update_preedit_text(
                    ctxt,
                    ibus_text_variant(""),
                    0,
                    false,
                    IBUS_ENGINE_PREEDIT_CLEAR,
                )
                .await;
                self.ui_state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .preedit = None;
                if ime_state.delete_before > 0 {
                    if !allow_inline_replacement {
                        tracing::debug!(
                            "IBus Engine inline correction skipped: surrounding text unverified"
                        );
                    } else if let Some(original) = ime_state
                        .replace_original
                        .as_deref()
                        .filter(|s| !s.is_empty())
                    {
                        let (del_suffix, ins_suffix) =
                            crate::surrounding::minimal_inline_replacement(original, text);
                        let delete_chars = del_suffix.chars().count();
                        if delete_chars > 0 {
                            let _ = IBusEngine::delete_surrounding_text(
                                ctxt,
                                -(delete_chars as i32),
                                delete_chars as u32,
                            )
                            .await;
                        }
                        if !ins_suffix.is_empty() {
                            let _ =
                                IBusEngine::commit_text(ctxt, ibus_text_variant(ins_suffix)).await;
                        }
                        self.surrounding_text.apply_commit(del_suffix, ins_suffix);
                        let _ = Self::require_surrounding_text(ctxt).await;
                    }
                } else {
                    let _ = IBusEngine::commit_text(ctxt, ibus_text_variant(text)).await;
                    self.surrounding_text.apply_commit("", text);
                    let _ = Self::require_surrounding_text(ctxt).await;
                }
            }
        }
        self.surrounding_text.strip_unverified(&mut ime_state);
        let has_content = panel_has_composition(&ime_state, &theme.ui);
        let auxiliary_preedit = !self.draws_candidates()
            && !theme.ui.effective_embedded_composition()
            && !ime_state.preedit.is_empty();

        let (preedit, cursor) = client_preedit(&ime_state, &theme.ui, true);
        if preedit.is_empty() {
            let had_preedit = self
                .ui_state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .preedit
                .take()
                .is_some();
            if had_preedit {
                let _ = IBusEngine::hide_preedit_text(ctxt).await;
            }
        } else {
            let next_preedit = (preedit.to_owned(), cursor, hide_candidate_panel);
            let preedit_changed = {
                let mut ui = self
                    .ui_state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if ui.preedit.as_ref() == Some(&next_preedit) {
                    false
                } else {
                    ui.preedit = Some(next_preedit);
                    true
                }
            };
            if preedit_changed {
                let _ = IBusEngine::update_preedit_text(
                    ctxt,
                    ibus_preedit_text_variant(preedit, hide_candidate_panel, &self.theme_resolver),
                    cursor as u32,
                    true,
                    IBUS_ENGINE_PREEDIT_CLEAR,
                )
                .await;
            }
        }

        let draws_candidates = self.draws_candidates();
        if ime_state.candidates.is_empty() || hide_candidate_panel || draws_candidates {
            let was_lookup = {
                let mut ui = self
                    .ui_state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                std::mem::replace(&mut ui.lookup_visible, false)
            };
            if was_lookup {
                let _ = IBusEngine::hide_lookup_table(ctxt).await;
            }
        } else {
            let model = state_to_panel_model(&ime_state, &self.theme_resolver);
            self.ui_state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .lookup_visible = true;
            let _ = IBusEngine::update_lookup_table(ctxt, ibus_lookup_table_value(&model), true)
                .await;
        }

        if self.draws_candidates() {
            self.overlay(if has_content {
                OverlayPanelMessage::Show {
                    menu: self.deployment.word_menu.clone(),
                    session: self.session.clone(),
                    state: ime_state.clone(),
                    anchor: self.cursor.anchor(),
                }
            } else {
                OverlayPanelMessage::Hide
            });
        }

        self.apply_mode_change(ascii_mode, !has_content, ctxt).await;
        self.deployment
            .apply_state(&ime_state, has_content, auxiliary_preedit)
            .await;
    }

    async fn select_candidate_at(&self, index: usize, ctxt: &SignalContext<'_>) {
        let _activity = crate::hot_update::activity();
        if self.surrounding_text.prune_session(&self.session) {
            self.apply_ime_state(self.session.peek_state(), ctxt).await;
            return;
        }
        if let Some(ime_state) = ibus_shared::select_candidate(&self.session, index) {
            self.apply_ime_state(ime_state, ctxt).await;
        }
    }

    async fn change_page(&self, backward: bool, ctxt: &SignalContext<'_>) {
        let _activity = crate::hot_update::activity();
        if let Some(ime_state) = ibus_shared::change_page(&self.session, backward) {
            self.apply_ime_state(ime_state, ctxt).await;
        }
    }

    async fn process_navigation_key(&self, keyval: u32, ctxt: &SignalContext<'_>) {
        let _activity = crate::hot_update::activity();
        if let Some(ime_state) = ibus_shared::navigation_key(&self.session, keyval) {
            self.apply_ime_state(ime_state, ctxt).await;
        }
    }

    /// Apply an IBus content-type: password and PIN fields stop composing so
    /// that no secret ever reaches librime or the user dictionary.
    async fn apply_content_type(&self, purpose: u32, hints: u32) {
        let _activity = crate::hot_update::activity();
        let change = self.content_type.set(purpose, hints);
        if change.turned_sensitive {
            self.control_alt_tap.clear();
            self.swallowed_ai_keys.clear();
            self.deployment.reset().await;
        }
        self.session.set_input_policy(change.policy);
        if !change.policy.composing {
            self.surrounding_text.invalidate();
        }
        if change.turned_sensitive {
            tracing::debug!("IBus Engine: sensitive content type, passing keys through");
            self.end_voice_field(voice::FieldEnd::Other).await;
            if let Some(ctxt) = &self.signal_ctxt {
                self.clear_ui(ctxt).await;
            }
        } else if change.policy.composing {
            self.menu_voice.notify_if_waiting();
        }
    }
}

// zbus 4.4's macro inverts the explicit `spawn` flag: true generates
// spawn_tasks_for_methods() == false. Keep key/focus/reset calls serialized
// across signal publication. ibus_shared tests guard this dependency behavior.
#[interface(name = "org.freedesktop.IBus.Engine", spawn = true)]
impl IBusEngine {
    // ── Signals (emitted by our engine to the daemon) ─────────────────────

    #[zbus(signal)]
    async fn commit_text(ctxt: &SignalContext<'_>, text: zvariant::Value<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn delete_surrounding_text(
        ctxt: &SignalContext<'_>,
        offset: i32,
        nchars: u32,
    ) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn require_surrounding_text(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    /// `mode` is an `IBusPreeditFocusMode`; ibus-daemon parses this signal as
    /// `(vubu)` and drops it when the fourth argument is missing.
    #[zbus(signal)]
    async fn update_preedit_text(
        ctxt: &SignalContext<'_>,
        text: zvariant::Value<'_>,
        cursor_pos: u32,
        visible: bool,
        mode: u32,
    ) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn hide_preedit_text(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn update_lookup_table(
        ctxt: &SignalContext<'_>,
        table: zvariant::Value<'_>,
        visible: bool,
    ) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn show_lookup_table(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn hide_lookup_table(ctxt: &SignalContext<'_>) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn register_properties(
        ctxt: &SignalContext<'_>,
        props: zvariant::Value<'_>,
    ) -> zbus::Result<()>;

    #[zbus(signal)]
    async fn update_property(
        ctxt: &SignalContext<'_>,
        prop: zvariant::Value<'_>,
    ) -> zbus::Result<()>;

    // ── Methods (called by the daemon on key/focus events) ────────────────

    async fn process_key_event(
        &self,
        keyval: u32,
        keycode: u32,
        state: u32,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) -> crate::hot_update::KeyReply {
        let activity = crate::hot_update::activity();
        if !crate::reload_bus::engine_enabled() {
            self.note_key_left_to_application(keyval, state);
            return crate::hot_update::KeyReply::new(false, activity);
        }
        let started = Instant::now();
        if state & keytao_core::RIME_RELEASE_MASK == 0 && self.session.input_policy().composing {
            if let Some(handled) = self.deployment.word_key(keyval) {
                self.apply_ime_state(self.session.peek_state(), &ctxt).await;
                if handled {
                    return crate::hot_update::KeyReply::new(true, activity);
                }
            }
            self.deployment.key_pressed().await;
        }
        self.surrounding_text.prune_session(&self.session);
        // The decision is shared with the standalone IBus shim; this object only
        // publishes the outcome over org.freedesktop.IBus.Engine.
        let dispatch = ibus_shared::process_key_event(
            self.current_field_id(),
            &self.session,
            &self.control_alt_tap,
            &self.swallowed_ai_keys,
            keyval,
            keycode,
            state,
            &self.theme_resolver,
        );
        if voice_wiring::should_hide_voice_on_key(dispatch.dismissed_voice_error) {
            self.stop_voice_task();
            self.hide_voice_ui().await;
        }
        let outcome = dispatch.outcome;
        let accepted = outcome.accepted();
        let forwarded_without_ui = matches!(outcome, KeyOutcome::Forward);
        match outcome {
            KeyOutcome::Forward | KeyOutcome::Consumed => {}
            KeyOutcome::VoiceCancelled => {
                let tick = voice::global().tick(self.current_field_id(), false);
                let dictation = tick.dictation;
                if let Some(delay) = self.apply_voice_tick(tick, &ctxt, None).await {
                    self.ensure_voice_ticker(dictation, delay);
                }
            }
            KeyOutcome::VoiceToggle {
                state: ime_state,
                physical_key,
            } => {
                if !self
                    .toggle_voice(
                        &ctxt,
                        voice_wiring::VoiceTrigger::Key(physical_key),
                        ime_state.committed.as_deref(),
                    )
                    .await
                {
                    return crate::hot_update::KeyReply::new(false, activity);
                }
            }
            KeyOutcome::ClearUi => {
                self.clear_ui(&ctxt).await;
                self.deployment
                    .apply_state(&ImeState::empty(), false, false)
                    .await;
            }
            KeyOutcome::Publish { state, .. } => {
                self.apply_ime_state(*state, &ctxt).await;
                runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
            }
        }
        if !accepted {
            self.note_key_left_to_application(keyval, state);
            if forwarded_without_ui
                && self.deployment.showing_prediction()
                && !self.session.peek_state().prediction
            {
                self.clear_ui(&ctxt).await;
                self.deployment
                    .apply_state(&ImeState::empty(), false, false)
                    .await;
            }
        }
        crate::hot_update::KeyReply::new(accepted, activity)
    }

    async fn focus_in(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        // L2: reset stored content type to default on focus_in; never claim
        // inside focus_in so a follow-up SetContentType(PASSWORD) arrives first.
        let change = self.content_type.set(0, 0);
        self.session.set_input_policy(change.policy);
        self.menu_voice.on_focus_in();
        self.stop_voice_task();
        let new_field = self.rotate_field_id();
        crate::engine::sync_voice_available(&self.session, voice::global().is_available());
        let _ = voice::global().on_focus_in(new_field);
        self.hide_voice_ui().await;
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.surrounding_text.invalidate();
        self.session.clear_inline_corrections();
        tracing::debug!("IBus Engine: FocusIn");
        self.deployment.reset().await;
        let _ = Self::require_surrounding_text(&ctxt).await;
        self.register_mode_property(&ctxt).await;
    }

    async fn focus_out(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.menu_voice.on_focus_out();
        self.end_voice_field(voice::FieldEnd::FocusOut).await;
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.surrounding_text.invalidate();
        let _activity = crate::hot_update::activity();
        self.deployment.reset().await;
        self.session.clear_composition();
        self.clear_ui(&ctxt).await;
        runtime_log::drain_key_stats();
    }

    async fn reset(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.end_voice_field(voice::FieldEnd::Other).await;
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.surrounding_text.invalidate();
        let _activity = crate::hot_update::activity();
        self.deployment.reset().await;
        self.session.clear_composition();
        self.clear_ui(&ctxt).await;
    }

    async fn enable(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        let change = self.content_type.set(0, 0);
        self.session.set_input_policy(change.policy);
        self.menu_voice.on_focus_in();
        self.stop_voice_task();
        let new_field = self.rotate_field_id();
        crate::engine::sync_voice_available(&self.session, voice::global().is_available());
        let _ = voice::global().on_focus_in(new_field);
        self.hide_voice_ui().await;
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.surrounding_text.invalidate();
        self.session.clear_inline_corrections();
        tracing::debug!("IBus Engine: Enable");
        self.deployment.reset().await;
        let _ = Self::require_surrounding_text(&ctxt).await;
        self.register_mode_property(&ctxt).await;
    }

    async fn disable(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.menu_voice.on_focus_out();
        self.end_voice_field(voice::FieldEnd::Other).await;
        self.control_alt_tap.clear();
        self.swallowed_ai_keys.clear();
        self.surrounding_text.invalidate();
        let _activity = crate::hot_update::activity();
        self.deployment.reset().await;
        self.session.clear_composition();
        self.clear_ui(&ctxt).await;
        runtime_log::drain_key_stats();
    }

    async fn set_cursor_location(&self, x: i32, y: i32, _w: i32, h: i32) {
        let anchor = self.cursor.set(x, y, h);
        if self.draws_candidates() {
            self.overlay(OverlayPanelMessage::Move { anchor });
        }
    }
    async fn set_capabilities(&self, _caps: u32) {}
    async fn set_surrounding_text(
        &self,
        text: zvariant::Value<'_>,
        cursor: u32,
        anchor: u32,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) {
        self.surrounding_text.set_ibus(&text, cursor, anchor);
        if self.surrounding_text.prune_session(&self.session) {
            self.apply_ime_state(self.session.peek_state(), &ctxt).await;
        }
    }

    /// ibus-daemon writes the content type through `Properties.Set`, so this has
    /// to be a property; the method below stays for older callers.
    #[zbus(property(emits_changed_signal = "false"))]
    fn content_type(&self) -> (u32, u32) {
        self.content_type.get()
    }

    #[zbus(property)]
    async fn set_content_type(&mut self, value: (u32, u32)) {
        let (purpose, hints) = value;
        self.apply_content_type(purpose, hints).await;
    }

    #[zbus(name = "SetContentType")]
    async fn set_content_type_method(&self, purpose: u32, hints: u32) {
        self.apply_content_type(purpose, hints).await;
    }

    async fn page_up(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.change_page(true, &ctxt).await;
    }

    async fn page_down(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.change_page(false, &ctxt).await;
    }

    async fn cursor_up(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.process_navigation_key(0xff52, &ctxt).await;
    }

    async fn cursor_down(&self, #[zbus(signal_context)] ctxt: SignalContext<'_>) {
        self.process_navigation_key(0xff54, &ctxt).await;
    }

    async fn candidate_clicked(
        &self,
        index: u32,
        button: u32,
        _state: u32,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) {
        match self
            .deployment
            .word_click(&self.session, button, index as usize)
        {
            ibus_shared::LookupClick::Select => {
                self.select_candidate_at(index as usize, &ctxt).await
            }
            ibus_shared::LookupClick::Display(display) => {
                let model = state_to_panel_model(&display, &self.theme_resolver);
                let _ = Self::update_lookup_table(
                    &ctxt,
                    ibus_lookup_table_value(&model),
                    !model.candidates.is_empty(),
                )
                .await;
            }
            ibus_shared::LookupClick::Ignore => {}
        }
    }

    async fn property_activate(&self, _name: &str, _state: u32) {}
    async fn property_show(&self, _name: &str) {}
    async fn property_hide(&self, _name: &str) {}

    #[zbus(property)]
    fn name(&self) -> String {
        "keytao".to_string()
    }
}

/// `org.freedesktop.IBus.Service` for an engine object.
///
/// `ibus_proxy_real_destroy()` calls this when the daemon drops an engine; not
/// answering it would leak one object and one librime session per input context.
pub struct IBusEngineService {
    field_id: Arc<AtomicU64>,
    menu_voice: Arc<ibus_shared::MenuVoiceSync>,
    voice_task: Arc<Mutex<voice_wiring::VoiceTickerSlot<tokio::task::AbortHandle>>>,
    voice_menu_task: Mutex<Option<tokio::task::AbortHandle>>,
    session: ImeSession,
    deployment: Arc<ibus_shared::IbusDeploymentHint>,
    x11_panel_tx: Option<crate::panel::OverlaySender>,
}

impl IBusEngineService {
    fn abort_voice_menu_task(&self) {
        if let Some(handle) = self
            .voice_menu_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
        {
            handle.abort();
        }
    }
}

impl Drop for IBusEngineService {
    fn drop(&mut self) {
        self.abort_voice_menu_task();
    }
}

// Use the same serialized dispatch as IBusEngine, including Destroy.
#[interface(name = "org.freedesktop.IBus.Service", spawn = true)]
impl IBusEngineService {
    async fn destroy(
        &self,
        #[zbus(object_server)] server: &zbus::ObjectServer,
        #[zbus(signal_context)] ctxt: SignalContext<'_>,
    ) -> zbus::fdo::Result<()> {
        let _activity = crate::hot_update::activity();
        tracing::info!("IBus Engine: Destroy {}", ctxt.path());
        self.menu_voice.on_focus_out();
        self.abort_voice_menu_task();
        runtime_log::drain_key_stats();
        let _ = voice::global().end_field(
            FieldId::GnomeEngine(self.field_id.load(Ordering::Acquire)),
            voice::FieldEnd::Other,
        );
        if let Some(handle) = self
            .voice_task
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
        {
            if tokio::task::try_id() != Some(handle.id()) {
                handle.abort();
            }
        }
        self.deployment.reset().await;
        self.session.clear_composition();
        if let Some(tx) = &self.x11_panel_tx {
            let _ = tx.send(OverlayPanelMessage::Hide);
            let _ = tx.send(OverlayPanelMessage::VoiceHide);
        }
        // Both interfaces have to go before the object server drops the node.
        let path = ctxt.path().to_owned();
        server
            .remove::<IBusEngine, _>(&path)
            .await
            .map_err(|e| zbus::fdo::Error::Failed(e.to_string()))?;
        server
            .remove::<IBusEngineService, _>(&path)
            .await
            .map_err(|e| zbus::fdo::Error::Failed(e.to_string()))?;
        Ok(())
    }
}

// ── IBus bus discovery ────────────────────────────────────────────────────────

/// Address of the ibus-daemon bus.
///
/// ibus-daemon runs its own bus and only owns `org.freedesktop.IBus` on the
/// session bus as a discovery marker, so an engine that talks to the session
/// bus never reaches the daemon.
fn ibus_bus_address() -> Option<String> {
    if let Ok(address) = std::env::var("IBUS_ADDRESS") {
        let address = address.trim().to_owned();
        if !address.is_empty() {
            return Some(address);
        }
    }
    ibus_address_from_files()
}

fn ibus_address_from_files() -> Option<String> {
    let bus_dir = dirs::config_dir()?.join("ibus").join("bus");
    let machine_id = crate::ibus_backend::read_machine_id();
    let mut names = Vec::new();
    if let Some(number) = crate::ibus_backend::wayland_display_number() {
        names.push(format!("{machine_id}-unix-wayland-{number}"));
    }
    names.push(format!("{machine_id}-unix-wayland-0"));
    names.push(format!(
        "{machine_id}-unix-{}",
        crate::ibus_backend::display_number()
    ));

    for name in names {
        if let Some(address) = read_ibus_address_file(&bus_dir.join(name)) {
            return Some(address);
        }
    }
    None
}

fn read_ibus_address_file(path: &std::path::Path) -> Option<String> {
    let content = std::fs::read_to_string(path).ok()?;
    let mut address = None;
    for line in content.lines() {
        if let Some(value) = line.strip_prefix("IBUS_ADDRESS=") {
            address = Some(value.trim().to_owned());
        } else if let Some(value) = line.strip_prefix("IBUS_DAEMON_PID=") {
            // The IBus shim in this very process writes the same files; talking
            // to ourselves would register the engine with nobody.
            if value.trim().parse::<u32>().ok() == Some(std::process::id()) {
                return None;
            }
        }
    }
    address.filter(|address| !address.is_empty())
}

/// Whether this process draws the candidate list itself.
///
/// The desktop panel renders every lookup table it is sent, so running the X11
/// overlay next to gnome-shell puts two candidate lists on screen; the overlay
/// only exists for sessions that have no panel of their own.
fn should_draw_overlay(force: bool, panel_available: bool, has_display: bool) -> bool {
    force || (!panel_available && has_display)
}

async fn ibus_panel_available(conn: &zbus::Connection) -> bool {
    let Ok(proxy) = zbus::fdo::DBusProxy::new(conn).await else {
        return false;
    };
    let Ok(name) = zbus::names::BusName::try_from(IBUS_PANEL_BUS_NAME) else {
        return false;
    };
    proxy.name_has_owner(name).await.unwrap_or(false)
}

fn ibus_connect_retry_delay(attempt: u32) -> Duration {
    match attempt {
        0 => Duration::from_millis(250),
        1 => Duration::from_millis(500),
        2 => Duration::from_secs(1),
        _ => Duration::from_secs(2),
    }
}

fn should_retry_ibus_connect(reconnect: bool, elapsed: Duration, stop_requested: bool) -> bool {
    if stop_requested {
        return false;
    }
    reconnect || elapsed < STANDALONE_CONNECT_TIMEOUT
}

async fn connect_ibus_daemon() -> Result<(zbus::Connection, IBusBusDaemonProxy<'static>), String> {
    let address = ibus_bus_address();
    let builder = match &address {
        Some(address) => {
            tracing::info!("IBus engine backend: connecting to daemon bus {address}");
            zbus::connection::Builder::address(address.as_str())
        }
        None => {
            tracing::warn!(
                "IBus engine backend: no IBUS_ADDRESS and no ~/.config/ibus/bus address file; \
                 falling back to the session bus"
            );
            zbus::connection::Builder::session()
        }
    };

    let conn = builder
        .map_err(|e| format!("builder error: {e}"))?
        .build()
        .await
        .map_err(|e| format!("failed to connect to the IBus bus: {e}"))?;

    let daemon = IBusBusDaemonProxy::new(&conn)
        .await
        .map_err(|e| format!("IBus daemon proxy failed: {e}"))?;

    // A session bus connection alone does not establish an IBus frontend.
    daemon
        .list_active_engines()
        .await
        .map_err(|e| format!("IBus daemon is unavailable: {e}"))?;

    Ok((conn, daemon))
}

async fn sleep_or_stop(duration: Duration) -> bool {
    let deadline = Instant::now() + duration;
    loop {
        if crate::stop_requested() {
            return false;
        }
        let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
            return true;
        };
        tokio::time::sleep(remaining.min(Duration::from_millis(100))).await;
    }
}

async fn wait_for_ibus_disconnect_and_cleanup(
    conn: &zbus::Connection,
    mut owner_changes: zbus::proxy::OwnerChangedStream<'_>,
    mut panel_owner_changes: Option<zbus::fdo::NameOwnerChangedStream<'_>>,
    panel_available: &AtomicBool,
    force_overlay: bool,
    x11_panel_tx: Option<&crate::panel::OverlaySender>,
) {
    use zbus::export::futures_util::StreamExt;
    let mut messages = zbus::MessageStream::from(conn);
    loop {
        tokio::select! {
            _ = owner_changes.next() => {
                tracing::warn!("IBus daemon owner changed; engine connection dropped");
                break;
            }
            signal = async {
                match panel_owner_changes.as_mut() {
                    Some(stream) => stream.next().await,
                    None => std::future::pending().await,
                }
            } => {
                match signal {
                    Some(signal) => {
                        if let Ok(args) = signal.args() {
                            let now_available = args.new_owner().is_some();
                            let previously = panel_available.swap(now_available, Ordering::Relaxed);
                            if previously != now_available {
                                tracing::info!(
                                    "IBus desktop panel availability changed: available={now_available}"
                                );
                                if now_available && !force_overlay {
                                    if let Some(tx) = x11_panel_tx {
                                        let _ = tx.send(OverlayPanelMessage::Hide);
                                        let _ = tx.send(OverlayPanelMessage::VoiceHide);
                                    }
                                }
                            }
                        }
                    }
                    None => {
                        panel_owner_changes = None;
                    }
                }
            }
            message = messages.next() => match message {
                Some(Ok(_)) => {}
                Some(Err(error)) => {
                    tracing::error!("IBus engine connection lost: {error}");
                    break;
                }
                None => {
                    tracing::warn!("IBus engine connection closed");
                    break;
                }
            }
        }
    }

    // Finding 6: ibus-daemon restarted or connection dropped — cancel any
    // active GNOME voice dictation immediately so the mic never stays open.
    voice::global().end_backend(BackendKind::GnomeIbus);
    if let Some(tx) = x11_panel_tx {
        let _ = tx.send(OverlayPanelMessage::Hide);
        let _ = tx.send(OverlayPanelMessage::VoiceHide);
    }
}

// ── Public entry point ────────────────────────────────────────────────────────

/// Connect to the running IBus daemon (GNOME's ibus-daemon) and register as an
/// IBus engine.
///
/// When `reconnect` is true (session-daemon mode, e.g. GNOME XDG autostart),
/// keeps retrying until `ibus-daemon` is reachable and reconnects if the daemon
/// restarts while the session stays alive.
pub async fn run(engine: CoreEngine, frontend: crate::frontend::Frontend, reconnect: bool) {
    tracing::info!("IBus engine backend starting (GNOME mode, reconnect={reconnect})");

    let force_overlay = std::env::var_os(FORCE_OVERLAY_ENV).is_some();
    let has_display = std::env::var_os("DISPLAY").is_some();
    let mut x11_panel_tx: Option<crate::panel::OverlaySender> = None;
    let _voice_guard = BackendVoiceGuard::new(|| {
        voice::global().end_backend(BackendKind::GnomeIbus);
    });

    loop {
        let connect_started = Instant::now();
        let mut attempt: u32 = 0;
        let (conn, daemon) = loop {
            match connect_ibus_daemon().await {
                Ok(pair) => break pair,
                Err(error) => {
                    let elapsed = connect_started.elapsed();
                    if !should_retry_ibus_connect(reconnect, elapsed, crate::stop_requested()) {
                        tracing::error!("IBus engine backend: {error}");
                        return;
                    }
                    let delay = ibus_connect_retry_delay(attempt);
                    if attempt == 0 {
                        tracing::warn!(
                            "IBus engine backend: {error}; retrying in {}ms",
                            delay.as_millis()
                        );
                    } else {
                        tracing::debug!(
                            "IBus engine backend: {error}; retrying in {}ms (attempt {})",
                            delay.as_millis(),
                            attempt + 1
                        );
                    }
                    attempt = attempt.saturating_add(1);
                    if !sleep_or_stop(delay).await {
                        return;
                    }
                }
            }
        };

        let owner_changes = match daemon.inner().receive_owner_changed().await {
            Ok(changes) => changes,
            Err(error) => {
                tracing::error!("IBus daemon owner watch failed: {error}");
                if !reconnect || !sleep_or_stop(RECONNECT_DELAY).await {
                    return;
                }
                continue;
            }
        };

        // Subscribe to panel name ownership BEFORE probing `name_has_owner` so
        // gnome-shell acquiring `org.freedesktop.IBus.Panel` during cold login
        // is never missed.
        let dbus_proxy = zbus::fdo::DBusProxy::new(&conn).await.ok();
        let panel_owner_changes = match &dbus_proxy {
            Some(dbus) => dbus
                .receive_name_owner_changed_with_args(&[(0, IBUS_PANEL_BUS_NAME)])
                .await
                .ok(),
            None => None,
        };
        let has_panel = ibus_panel_available(&conn).await;
        let panel_available = Arc::new(AtomicBool::new(has_panel));

        // GNOME renders the lookup table itself.  Only fall back to the X11
        // overlay when no panel owns the name, otherwise every candidate shows
        // up twice.  If a panel appears later during desktop startup, hide the
        // overlay and hand rendering back to the panel.
        if should_draw_overlay(force_overlay, has_panel, has_display) && x11_panel_tx.is_none() {
            let (tx, rx) = std::sync::mpsc::channel::<OverlayPanelMessage>();
            let tx = Arc::new(tx);
            if spawn_x11_overlay_panel(rx, &tx) {
                tracing::info!("IBus engine backend: drawing candidates in the X11 overlay");
                x11_panel_tx = Some(tx);
            }
        } else if !should_draw_overlay(force_overlay, has_panel, has_display) {
            if let Some(tx) = &x11_panel_tx {
                let _ = tx.send(OverlayPanelMessage::Hide);
            }
            tracing::info!("IBus engine backend: candidates rendered by the desktop IBus panel");
        }

        let factory = IBusFactory {
            engine: engine.clone(),
            counter: Arc::new(AtomicU32::new(0)),
            theme_resolver: Arc::new(ThemeResolver::from_default_locations()),
            x11_panel_tx: x11_panel_tx.clone(),
            force_overlay,
            panel_available: panel_available.clone(),
        };

        if let Err(e) = conn
            .object_server()
            .at("/org/freedesktop/IBus/Factory", factory)
            .await
        {
            tracing::error!("IBus engine backend: failed to serve the factory: {e}");
            if !reconnect || !sleep_or_stop(RECONNECT_DELAY).await {
                return;
            }
            continue;
        }
        if let Err(e) = conn
            .object_server()
            .at("/org/freedesktop/IBus/Factory", IBusFactoryService)
            .await
        {
            tracing::warn!(
                "IBus engine backend: failed to serve the factory service interface: {e}"
            );
        }

        tracing::info!(
            "IBus engine factory ready at /org/freedesktop/IBus/Factory (unique name: {})",
            conn.unique_name().map(|n| n.as_str()).unwrap_or("?")
        );

        // Register our component with the running IBus daemon so that sessions
        // without an installed component XML still see the "keytao" engine.
        let component_ov = ibus_component();
        match zvariant::Value::try_from(&component_ov) {
            Ok(component_v) => match daemon.register_component(&component_v).await {
                Ok(()) => tracing::info!("IBus component registered with daemon"),
                Err(e) => tracing::warn!(
                    "IBus RegisterComponent failed (the installed component XML takes over): {e}"
                ),
            },
            Err(e) => tracing::warn!("Failed to serialize IBus component: {e}"),
        }

        // ibus-daemon looks the factory up by the component's bus name.
        match conn.request_name(IBUS_COMPONENT_BUS_NAME).await {
            Ok(()) => tracing::info!("IBus component name {IBUS_COMPONENT_BUS_NAME} acquired"),
            Err(e) => {
                tracing::error!("IBus engine backend: cannot own {IBUS_COMPONENT_BUS_NAME}: {e}");
                if !reconnect || !sleep_or_stop(RECONNECT_DELAY).await {
                    return;
                }
                continue;
            }
        }

        tracing::info!(
            "IBus engine backend ready. \
             To activate: open ibus-setup or GNOME Settings → Keyboard → Input Sources \
             and add 'KeyTao' (Other → Chinese → KeyTao)."
        );

        frontend.connected();
        wait_for_ibus_disconnect_and_cleanup(
            &conn,
            owner_changes,
            panel_owner_changes,
            &panel_available,
            force_overlay,
            x11_panel_tx.as_ref(),
        )
        .await;
        if !reconnect || crate::stop_requested() {
            return;
        }
        tracing::info!("IBus engine backend: waiting for ibus-daemon to reconnect");
        if !sleep_or_stop(RECONNECT_DELAY).await {
            return;
        }
    }
}

#[cfg(test)]
#[path = "../../keytao-core/tests/support/smoke_fixture.rs"]
mod smoke_fixture;

#[cfg(test)]
mod tests {
    use super::{
        ibus_connect_retry_delay, ibus_mode_property_variant, ibus_prop_list_variant,
        read_ibus_address_file, should_draw_overlay, should_retry_ibus_connect,
        STANDALONE_CONNECT_TIMEOUT,
    };
    use std::time::Duration;
    use zbus::zvariant::{self, Type};

    #[test]
    fn mode_property_matches_the_ibus_property_signature() {
        let value = ibus_mode_property_variant(false);
        assert_eq!(value.value_signature().as_str(), "(sa{sv}suvsvbbuvv)");
    }

    #[test]
    fn prop_list_matches_the_ibus_prop_list_signature() {
        let value = ibus_prop_list_variant(vec![ibus_mode_property_variant(true)]);
        assert_eq!(value.value_signature().as_str(), "(sa{sv}av)");
    }

    #[test]
    fn engine_desc_and_component_keep_their_signatures() {
        // The daemon rejects the whole component when a field type drifts.
        let component = super::ibus_component();
        assert_eq!(
            zvariant::Value::try_from(&component)
                .expect("component value")
                .value_signature()
                .as_str(),
            "(sa{sv}ssssssssavavav)"
        );
        assert_eq!(
            <(u32, u32)>::signature().as_str(),
            "(uu)",
            "the ContentType property must stay (uu)"
        );
    }

    #[test]
    fn the_overlay_stays_off_while_a_desktop_panel_is_running() {
        // GNOME: a panel owns the name and XWayland provides DISPLAY.
        assert!(!should_draw_overlay(false, true, true));
        assert!(!should_draw_overlay(false, true, false));
        // No panel: the overlay is the only candidate UI, but it needs X11.
        assert!(should_draw_overlay(false, false, true));
        assert!(!should_draw_overlay(false, false, false));
        // KEYTAO_IME_FORCE_OVERLAY wins over the panel probe.
        assert!(should_draw_overlay(true, true, true));
    }

    #[test]
    fn address_files_written_by_this_process_are_ignored() {
        let dir = std::env::temp_dir().join(format!("keytao-ibus-address-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");

        let foreign = dir.join("foreign");
        std::fs::write(
            &foreign,
            "IBUS_ADDRESS=unix:path=/run/user/1000/ibus/dbus-abc\nIBUS_DAEMON_PID=4242\n",
        )
        .expect("write");
        assert_eq!(
            read_ibus_address_file(&foreign).as_deref(),
            Some("unix:path=/run/user/1000/ibus/dbus-abc")
        );

        let ours = dir.join("ours");
        std::fs::write(
            &ours,
            format!(
                "IBUS_ADDRESS=unix:path=/run/user/1000/ibus/dbus-abc\nIBUS_DAEMON_PID={}\n",
                std::process::id()
            ),
        )
        .expect("write");
        assert_eq!(read_ibus_address_file(&ours), None);

        assert_eq!(read_ibus_address_file(&dir.join("missing")), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn connect_retry_policy_respects_mode_deadline_and_stop() {
        assert_eq!(ibus_connect_retry_delay(0), Duration::from_millis(250));
        assert_eq!(ibus_connect_retry_delay(1), Duration::from_millis(500));
        assert_eq!(ibus_connect_retry_delay(2), Duration::from_secs(1));
        assert_eq!(ibus_connect_retry_delay(3), Duration::from_secs(2));
        assert_eq!(ibus_connect_retry_delay(99), Duration::from_secs(2));

        // Session daemon keeps retrying past the standalone deadline until stopped.
        assert!(should_retry_ibus_connect(true, Duration::from_secs(60), false));
        assert!(!should_retry_ibus_connect(true, Duration::ZERO, true));

        // Standalone `--ibus-engine` retries briefly for cold-start races, then exits.
        assert!(should_retry_ibus_connect(
            false,
            STANDALONE_CONNECT_TIMEOUT - Duration::from_millis(1),
            false
        ));
        assert!(!should_retry_ibus_connect(
            false,
            STANDALONE_CONNECT_TIMEOUT,
            false
        ));
        assert!(!should_retry_ibus_connect(false, Duration::ZERO, true));
    }

    #[tokio::test]
    async fn gnome_ibus_disconnect_cancels_active_voice_and_hides_overlay() {
        use super::{wait_for_ibus_disconnect_and_cleanup, IBusBusDaemonProxy};
        use crate::{
            panel::OverlayPanelMessage,
            voice::{self, FieldId, ToggleOutcome},
        };
        use std::{
            process::Stdio,
            sync::{atomic::AtomicBool, Arc},
        };
        use tokio::io::{AsyncBufReadExt, BufReader};

        let dir = std::env::temp_dir().join(format!(
            "keytao-gnome-b3-test-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let _voice_guard = voice::install_test_global_voice(
            Some(voice::test_fake_helper(&dir, None)),
            Some(std::path::PathBuf::from("/fake/model.gguf")),
        );

        let mut daemon = tokio::process::Command::new("dbus-daemon")
            .args(["--session", "--nofork", "--print-address=1"])
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("start isolated dbus-daemon");
        let mut address = String::new();
        tokio::time::timeout(
            Duration::from_secs(5),
            BufReader::new(daemon.stdout.take().unwrap()).read_line(&mut address),
        )
        .await
        .expect("dbus-daemon start timeout")
        .unwrap();
        let addr = address.trim().to_owned();

        // Simulate ibus-daemon owning `org.freedesktop.IBus`.
        let owner_conn = zbus::connection::Builder::address(addr.as_str())
            .unwrap()
            .build()
            .await
            .unwrap();
        owner_conn
            .request_name("org.freedesktop.IBus")
            .await
            .unwrap();

        let engine_conn = zbus::connection::Builder::address(addr.as_str())
            .unwrap()
            .build()
            .await
            .unwrap();

        let field = FieldId::GnomeEngine(77);
        assert!(matches!(
            voice::global().on_voice_toggle(field, true, true),
            ToggleOutcome::Handled(_)
        ));
        assert!(voice::global().is_active_for(field));

        let (tx, rx) = std::sync::mpsc::channel();
        let tx = Arc::new(tx);
        let panel_available = AtomicBool::new(false);
        let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
        let task = tokio::spawn({
            let tx = tx.clone();
            async move {
                let bus_proxy = IBusBusDaemonProxy::new(&engine_conn).await.unwrap();
                let owner_changes = bus_proxy.inner().receive_owner_changed().await.unwrap();
                let _ = ready_tx.send(());
                wait_for_ibus_disconnect_and_cleanup(
                    &engine_conn,
                    owner_changes,
                    None,
                    &panel_available,
                    false,
                    Some(&tx),
                )
                .await;
            }
        });

        // Wait until owner_changes subscription is armed, then drop the
        // simulated ibus-daemon owner (mirrors `ibus-daemon -rd`).
        tokio::time::timeout(Duration::from_secs(2), ready_rx)
            .await
            .expect("owner_changes subscription ready")
            .unwrap();
        drop(owner_conn);

        tokio::time::timeout(Duration::from_secs(2), task)
            .await
            .expect("GNOME disconnect cleanup must finish promptly")
            .unwrap();

        // B3: voice dictation owned by GnomeIbus MUST be cancelled and overlay hidden!
        assert!(
            !voice::global().is_active_for(field),
            "ibus-daemon disconnect must cancel active GNOME voice dictation"
        );
        let msgs: Vec<_> = rx.try_iter().collect();
        assert!(msgs.iter().any(|m| matches!(m, OverlayPanelMessage::VoiceHide)));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn gnome_focus_in_and_enable_sync_voice_shortcut_gate() {
        use super::{next_gnome_field_id, IBusEngine};
        use crate::{
            engine::{ControlAltTap, CoreEngine},
            ibus_shared::{
                self, ContentTypeState, CursorLocation, IbusSurroundingText, ModeIndicator,
            },
            voice,
        };
        use keytao_theme::ThemeResolver;
        use std::{
            process::Stdio,
            sync::{
                atomic::{AtomicBool, AtomicU64},
                Arc, Mutex,
            },
        };
        use tokio::io::{AsyncBufReadExt, BufReader};
        use zbus::object_server::SignalContext;

        let dir = super::smoke_fixture::scratch_dir("gnome-voice-gate");
        super::smoke_fixture::write(&dir).expect("write isolated Rime fixture");
        let guard = voice::install_test_global_voice(None, None);

        let mut daemon = tokio::process::Command::new("dbus-daemon")
            .args(["--session", "--nofork", "--print-address=1"])
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("start isolated dbus-daemon");
        let mut address = String::new();
        tokio::time::timeout(
            Duration::from_secs(5),
            BufReader::new(daemon.stdout.take().unwrap()).read_line(&mut address),
        )
        .await
        .expect("dbus-daemon start timeout")
        .unwrap();
        let conn = zbus::connection::Builder::address(address.trim())
            .unwrap()
            .build()
            .await
            .unwrap();
        let engine = CoreEngine::with_dirs(&dir, dir.to_string_lossy().into_owned());
        engine.init().expect("init isolated Rime fixture");
        let session = crate::engine::create_session(&engine).unwrap();
        assert!(!session.voice_available());

        let path = "/org/freedesktop/IBus/engines/keytao_gate";
        let signal_ctxt = SignalContext::new(&conn, path).unwrap();
        let cursor = Arc::new(CursorLocation::default());
        let deployment = ibus_shared::IbusDeploymentHint::new(
            session.clone(),
            Some(signal_ctxt.clone()),
            None,
            "org.freedesktop.IBus.Engine",
            None,
            cursor.clone(),
        );
        let ibus_engine = IBusEngine {
            field_id: Arc::new(AtomicU64::new(next_gnome_field_id())),
            menu_voice: Arc::new(ibus_shared::MenuVoiceSync::default()),
            session: session.clone(),
            control_alt_tap: ControlAltTap::default(),
            swallowed_ai_keys: crate::ai_actions::SwallowedAiKeys::default(),
            theme_resolver: Arc::new(ThemeResolver::new(None, None)),
            cursor,
            deployment,
            mode: ModeIndicator::new(),
            x11_panel_tx: None,
            force_overlay: false,
            panel_available: Arc::new(AtomicBool::new(false)),
            content_type: ContentTypeState::new(),
            surrounding_text: IbusSurroundingText::default(),
            ui_state: Mutex::new(super::GnomeUiState::default()),
            voice_task: Arc::new(Mutex::new(crate::voice_wiring::VoiceTickerSlot::default())),
            signal_ctxt: Some(signal_ctxt.clone()),
        };

        guard.set_resolvers(
            Some(keytao_voice::HelperSpec {
                program: std::path::PathBuf::from("/usr/bin/true"),
                args: Vec::new(),
                mic: true,
            }),
            None,
        );
        ibus_engine.focus_in(signal_ctxt.clone()).await;
        assert!(ibus_engine.session.voice_available());

        guard.set_resolvers(None, None);
        ibus_engine.enable(signal_ctxt).await;
        assert!(!ibus_engine.session.voice_available());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
