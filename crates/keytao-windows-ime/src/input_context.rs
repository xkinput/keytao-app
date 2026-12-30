//! Detects input contexts a keyboard TIP must keep its hands off.
//!
//! TSF expresses this through compartments: `GUID_COMPARTMENT_KEYBOARD_DISABLED`
//! is set by hosts such as Chromium for password fields, `GUID_COMPARTMENT_EMPTYCONTEXT`
//! marks a context without a text store, and `GUID_COMPARTMENT_KEYBOARD_OPENCLOSE`
//! carries the system-wide on/off state (Ctrl+Space, the input indicator).
//! Password, PIN and private fields that leave the compartments alone are still
//! recognised through their input scope.
//!
//! Password/PIN and disabled contexts pass keys through unaltered. Private
//! scopes keep composing in the separate no-learning runtime.
//!
//! Probe outcomes distinguish a declared restriction, a clear answer, an
//! invalid/unknown answer, and unavailable optional metadata. Failed selection
//! reads and malformed properties remain restricted. Word can return E_FAIL
//! for the optional input-scope value even in a valid, enabled text context;
//! that alone must not disable Chinese input. As with a refused synchronous
//! scope session, retain a known answer for the same context and retry later.
//! An unavailable value is not proof that a field is non-sensitive: native
//! password controls, declared scopes and disabled/empty compartments still
//! take precedence.

use std::{cell::Cell, rc::Rc};

use keytao_core::InputContextPolicy;
use windows::{
    core::{Interface, GUID, HRESULT, VARIANT},
    Win32::{
        Foundation::{E_FAIL, E_INVALIDARG, E_NOTIMPL, E_POINTER, HWND, LPARAM, S_FALSE, S_OK, WPARAM},
        System::Com::CoTaskMemFree,
        System::Threading::GetCurrentThreadId,
        UI::Controls::EM_GETPASSWORDCHAR,
        UI::TextServices::{
            ITfCompartmentMgr, ITfContext, ITfDocumentMgr, ITfInputScope, ITfReadOnlyProperty,
            ITfThreadMgr, InputScope, GUID_COMPARTMENT_EMPTYCONTEXT,
            GUID_COMPARTMENT_KEYBOARD_DISABLED, GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION,
            GUID_COMPARTMENT_KEYBOARD_OPENCLOSE, GUID_PROP_INPUTSCOPE, IS_ALPHANUMERIC_PIN,
            IS_ALPHANUMERIC_PIN_SET, IS_NUMERIC_PASSWORD, IS_NUMERIC_PIN, IS_PASSWORD, IS_PRIVATE,
            TF_CONVERSIONMODE_NATIVE, TF_DEFAULT_SELECTION, TF_E_DISCONNECTED, TF_E_NOLOCK,
            TF_SELECTION, TS_E_SYNCHRONOUS,
        },
        UI::WindowsAndMessaging::{
            GetWindowLongW, GetWindowThreadProcessId, RealGetWindowClassW, SendMessageTimeoutW,
            ES_PASSWORD, GWL_STYLE, SMTO_ABORTIFHUNG, SMTO_ERRORONEXIT,
        },
    },
};

use crate::{
    edit_session::{take_selection_range, with_read_session},
    state::append_diagnostic,
};

/// The compartments that live on the *context* rather than on the thread
/// manager, and that a host flips to take the keyboard away mid-session.
///
/// They have to be watched with a sink advised on the focused context: a host
/// that disables an already-composing context reports it nowhere else, and the
/// key path alone would leave the existing preedit and candidate window on
/// screen.
pub(crate) const CONTEXT_SENSITIVITY_COMPARTMENTS: [GUID; 2] = [
    GUID_COMPARTMENT_KEYBOARD_DISABLED,
    GUID_COMPARTMENT_EMPTYCONTEXT,
];

/// Input scopes that mean "compose nothing here, remember nothing".
///
const SENSITIVE_INPUT_SCOPES: [InputScope; 5] = [
    IS_PASSWORD,
    IS_NUMERIC_PASSWORD,
    IS_NUMERIC_PIN,
    IS_ALPHANUMERIC_PIN,
    IS_ALPHANUMERIC_PIN_SET,
];

fn classify_input_scopes(scopes: &[InputScope]) -> ContextProbe {
    if scopes
        .iter()
        .any(|scope| SENSITIVE_INPUT_SCOPES.contains(scope))
    {
        ContextProbe::Restricted
    } else if scopes.contains(&IS_PRIVATE) {
        ContextProbe::Private
    } else {
        ContextProbe::Clear
    }
}

/// Outcome of a single TSF probe.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum ContextProbe {
    /// The context declared the restriction.
    Restricted,
    /// The host allows composition but requires no learning.
    Private,
    /// An inconclusive read after an explicit private declaration. Block
    /// until the scope is known, including across subsequent optional reads.
    UncertainPrivate,
    /// The context answered, and declared nothing.
    Clear,
    /// The read failed. Counts as restricted until a later probe answers.
    #[default]
    Unknown,
    /// A valid selection's optional input-scope value is unavailable (E_FAIL).
    /// This is not a host instruction to disable input. Keep any known answer
    /// for the same context and retry; do not treat it as an explicit Clear.
    Unavailable,
    /// TSF refused the synchronous password-probe edit session. Unlike an
    /// invalid property answer, this does not prove the field is sensitive.
    ProbeFailed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum InputBlockReason {
    KeyboardClosed,
    Sensitive,
    ContextDisabled,
    ProbeFailed,
}

impl InputBlockReason {
    pub(crate) fn diagnostic_name(self) -> &'static str {
        match self {
            Self::KeyboardClosed => "keyboard_closed",
            Self::Sensitive => "sensitive",
            Self::ContextDisabled => "context_disabled",
            Self::ProbeFailed => "probe_failed",
        }
    }
}

impl ContextProbe {
    fn declared(set: bool) -> Self {
        if set {
            Self::Restricted
        } else {
            Self::Clear
        }
    }

    fn blocks_input(self) -> bool {
        matches!(
            self,
            Self::Restricted | Self::Unknown | Self::UncertainPrivate
        )
    }

    pub(crate) fn diagnostic_name(self) -> &'static str {
        match self {
            Self::Restricted => "restricted",
            Self::Private => "private",
            Self::UncertainPrivate => "unknown_private",
            Self::Clear => "clear",
            Self::Unknown => "unknown",
            Self::Unavailable => "unavailable",
            Self::ProbeFailed => "probe_failed",
        }
    }

    fn is_known(self) -> bool {
        matches!(self, Self::Restricted | Self::Clear | Self::Private)
    }
}

/// What the current input context allows, as declared by TSF.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct ContextInputState {
    /// `GUID_COMPARTMENT_KEYBOARD_DISABLED` is set on the context.
    pub(crate) keyboard_disabled: ContextProbe,
    /// `GUID_COMPARTMENT_EMPTYCONTEXT` is set on the context.
    pub(crate) empty_context: ContextProbe,
    /// The context's password, PIN or private input scope.
    pub(crate) password: ContextProbe,
    /// The most recent password-scope read was unavailable or refused. The effective
    /// `password` value may still be the last known answer for this context.
    pub(crate) password_probe_failed: bool,
}

impl ContextInputState {
    /// Every probe answered, none of them declared a restriction.
    #[cfg(test)]
    pub(crate) fn unrestricted() -> Self {
        Self {
            keyboard_disabled: ContextProbe::Clear,
            empty_context: ContextProbe::Clear,
            password: ContextProbe::Clear,
            password_probe_failed: false,
        }
    }

    /// No composition, no candidates, no user-dictionary learning.
    pub(crate) fn is_sensitive(&self) -> bool {
        self.keyboard_disabled.blocks_input()
            || self.empty_context.blocks_input()
            || self.password.blocks_input()
    }

    pub(crate) fn uses_private_runtime(&self) -> bool {
        matches!(
            self.password,
            ContextProbe::Private | ContextProbe::UncertainPrivate
        )
    }

    pub(crate) fn input_policy(&self) -> InputContextPolicy {
        if self.is_sensitive() {
            InputContextPolicy::sensitive()
        } else if self.uses_private_runtime() {
            InputContextPolicy::private()
        } else {
            InputContextPolicy::default()
        }
    }

    pub(crate) fn block_reason(&self) -> Option<InputBlockReason> {
        if matches!(
            (self.keyboard_disabled, self.empty_context),
            (ContextProbe::Restricted, _) | (_, ContextProbe::Restricted)
        ) {
            return Some(InputBlockReason::ContextDisabled);
        }
        if self.password == ContextProbe::Restricted {
            return Some(InputBlockReason::Sensitive);
        }
        if [self.keyboard_disabled, self.empty_context, self.password]
            .into_iter()
            .any(|probe| matches!(probe, ContextProbe::Unknown | ContextProbe::UncertainPrivate))
        {
            return Some(InputBlockReason::ProbeFailed);
        }
        None
    }

    /// Take fresh compartment answers, keep the input-scope one.
    ///
    /// The input scope is the expensive probe and the compartments cannot
    /// change it; dropping it here would let a password field go back to
    /// composing the moment its host touched an unrelated compartment.
    fn with_compartments(
        self,
        keyboard_disabled: ContextProbe,
        empty_context: ContextProbe,
    ) -> Self {
        Self {
            keyboard_disabled,
            empty_context,
            password: self.password,
            password_probe_failed: self.password_probe_failed,
        }
    }

    /// A transient lock refusal or unreadable restriction needs another probe.
    /// Steady `Unavailable` on optional input-scope metadata (as in Word and
    /// RichEdit) does not re-run synchronous edit sessions every 250 ms while typing.
    pub(crate) fn needs_retry(&self) -> bool {
        self.password_probe_failed
            || [self.keyboard_disabled, self.empty_context, self.password]
                .into_iter()
                .any(|probe| {
                    matches!(
                        probe,
                        ContextProbe::Unknown
                            | ContextProbe::UncertainPrivate
                            | ContextProbe::ProbeFailed
                    )
                })
    }
}

pub(crate) fn merge_probe_failed_state(
    previous_same_context: Option<ContextInputState>,
    mut inspected: ContextInputState,
) -> ContextInputState {
    let previous = previous_same_context.map(|state| state.password);
    match inspected.password {
        ContextProbe::ProbeFailed => {
            if let Some(previous) =
                previous.filter(|scope| scope.is_known() || *scope == ContextProbe::UncertainPrivate)
            {
                inspected.password = previous;
            }
            inspected.password_probe_failed = true;
        }
        ContextProbe::Unavailable => {
            // Optional metadata absence never weakens a known scope on the same
            // context, and does not trigger an endless 250 ms synchronous retry loop.
            if let Some(previous) =
                previous.filter(|scope| scope.is_known() || *scope == ContextProbe::UncertainPrivate)
            {
                inspected.password = previous;
            }
        }
        ContextProbe::Unknown => {
            // Optional reads cannot later clear a declared restriction that was
            // followed by an invalid answer in this same context.
            match previous {
                Some(ContextProbe::Restricted) => inspected.password = ContextProbe::Restricted,
                Some(ContextProbe::Private | ContextProbe::UncertainPrivate) => {
                    inspected.password = ContextProbe::UncertainPrivate;
                }
                _ => return inspected,
            }
            inspected.password_probe_failed = true;
        }
        _ => {}
    }
    inspected
}

fn compartment_probe(manager: &ITfCompartmentMgr, guid: &GUID) -> ContextProbe {
    unsafe {
        let Ok(compartment) = manager.GetCompartment(guid) else {
            return ContextProbe::Unknown;
        };
        let Ok(value) = compartment.GetValue() else {
            return ContextProbe::Unknown;
        };
        // An undeclared compartment reads back empty; that is a real "not set".
        if value.is_empty() {
            return ContextProbe::Clear;
        }
        match i32::try_from(&value) {
            Ok(flag) => ContextProbe::declared(flag != 0),
            Err(_) => ContextProbe::Unknown,
        }
    }
}

fn focus_context(thread_mgr: Option<&ITfThreadMgr>) -> Option<ITfContext> {
    let thread_mgr = thread_mgr?;
    let document_mgr: ITfDocumentMgr = unsafe { thread_mgr.GetFocus() }.ok()?;
    unsafe { document_mgr.GetTop() }.ok()
}

/// The context a caller means: the one it was handed, or the focused one.
pub(crate) fn resolve_context(
    thread_mgr: Option<&ITfThreadMgr>,
    context: Option<&ITfContext>,
) -> Option<ITfContext> {
    match context {
        Some(context) => Some(context.clone()),
        None => focus_context(thread_mgr),
    }
}

/// True when TSF told us to stop processing keys for this context.
///
/// Cheap enough for the key callbacks: two compartment reads, and only when the
/// caller could not supply a context does it ask the thread manager for the
/// focus document.
pub(crate) fn context_block_reason(
    thread_mgr: Option<&ITfThreadMgr>,
    context: Option<&ITfContext>,
) -> Option<InputBlockReason> {
    let owned;
    let context = match context {
        Some(context) => context,
        None => match focus_context(thread_mgr) {
            Some(context) => {
                owned = context;
                &owned
            }
            // No focus document at all: nothing may be composed into it.
            None => return Some(InputBlockReason::ProbeFailed),
        },
    };
    let Ok(manager) = context.cast::<ITfCompartmentMgr>() else {
        return Some(InputBlockReason::ProbeFailed);
    };
    let keyboard_disabled = compartment_probe(&manager, &GUID_COMPARTMENT_KEYBOARD_DISABLED);
    let empty_context = compartment_probe(&manager, &GUID_COMPARTMENT_EMPTYCONTEXT);
    if matches!(
        (keyboard_disabled, empty_context),
        (ContextProbe::Restricted, _) | (_, ContextProbe::Restricted)
    ) {
        Some(InputBlockReason::ContextDisabled)
    } else if matches!(
        (keyboard_disabled, empty_context),
        (ContextProbe::Unknown, _) | (_, ContextProbe::Unknown)
    ) {
        Some(InputBlockReason::ProbeFailed)
    } else {
        None
    }
}

/// The system on/off state. A closed keyboard passes every key through.
pub(crate) fn keyboard_is_open(thread_mgr: Option<&ITfThreadMgr>) -> bool {
    let Some(thread_mgr) = thread_mgr else {
        return true;
    };
    let Ok(manager) = thread_mgr.cast::<ITfCompartmentMgr>() else {
        return true;
    };
    unsafe {
        let Ok(compartment) = manager.GetCompartment(&GUID_COMPARTMENT_KEYBOARD_OPENCLOSE) else {
            return true;
        };
        let Ok(value) = compartment.GetValue() else {
            return true;
        };
        // An unset compartment means "not declared yet", not "closed".
        if value.is_empty() {
            return true;
        }
        i32::try_from(&value).map(|flag| flag != 0).unwrap_or(true)
    }
}

pub(crate) fn set_keyboard_open(thread_mgr: Option<&ITfThreadMgr>, client_id: u32, open: bool) {
    set_thread_compartment(
        thread_mgr,
        client_id,
        &GUID_COMPARTMENT_KEYBOARD_OPENCLOSE,
        i32::from(open),
    );
}

fn set_thread_compartment(
    thread_mgr: Option<&ITfThreadMgr>,
    client_id: u32,
    guid: &GUID,
    value: i32,
) {
    let Some(thread_mgr) = thread_mgr else {
        return;
    };
    let Ok(manager) = thread_mgr.cast::<ITfCompartmentMgr>() else {
        return;
    };
    unsafe {
        let Ok(compartment) = manager.GetCompartment(guid) else {
            return;
        };
        let value = VARIANT::from(value);
        let _ = compartment.SetValue(client_id, &value);
    }
}

/// The system conversion mode, translated to KeyTao's `ascii_mode`.
///
/// `None` while the compartment is undeclared — then the language bar value is
/// authoritative and nothing needs to be pushed into Rime.
pub(crate) fn conversion_mode_is_ascii(thread_mgr: Option<&ITfThreadMgr>) -> Option<bool> {
    let mode =
        thread_compartment_value(thread_mgr, &GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION)?;
    Some(mode & TF_CONVERSIONMODE_NATIVE as i32 == 0)
}

fn thread_compartment_value(thread_mgr: Option<&ITfThreadMgr>, guid: &GUID) -> Option<i32> {
    let thread_mgr = thread_mgr?;
    let manager = thread_mgr.cast::<ITfCompartmentMgr>().ok()?;
    unsafe {
        let compartment = manager.GetCompartment(guid).ok()?;
        let value = compartment.GetValue().ok()?;
        if value.is_empty() {
            return None;
        }
        i32::try_from(&value).ok()
    }
}

/// Ask the context for its input scopes. Requires an edit cookie, so it runs in
/// a synchronous read session; hosts refuse one while the document is locked and
/// that answer is `ProbeFailed`, distinct from an invalid property answer.
fn context_password_probe(context: &ITfContext, client_id: u32) -> (ContextProbe, bool) {
    if client_id == 0 {
        return (ContextProbe::Unknown, false);
    }
    // Native Edit/RichEdit password styles need no edit cookie; run before the
    // read session so a synchronous refusal cannot hide an ES_PASSWORD field.
    if unsafe { native_edit_password_probe(context) } == ContextProbe::Restricted {
        return (ContextProbe::Restricted, false);
    }
    let probe = Rc::new(Cell::new(ContextProbe::Unknown));
    let probe_for_session = Rc::clone(&probe);
    let result = with_read_session(context, client_id, move |ec, ctx| {
        probe_for_session.set(read_password_scope(ec, ctx));
        Ok(())
    });
    if let Err(error) = result {
        append_diagnostic(format!(
            "password probe session hr=0x{:08X}",
            error.code().0 as u32
        ));
        return (ContextProbe::ProbeFailed, error.code() == TS_E_SYNCHRONOUS);
    }
    (probe.get(), false)
}

fn read_password_scope(ec: u32, context: &ITfContext) -> ContextProbe {
    unsafe {
        let native_password = native_edit_password_probe(context);
        if native_password == ContextProbe::Restricted {
            return native_password;
        }
        // S_FALSE explicitly means the host does not support this optional
        // application property. The generated GetAppProperty projection turns
        // its null output into E_POINTER and loses that distinction, which made
        // ordinary editors with no input-scope property permanently restricted.
        let mut raw_property = std::ptr::null_mut();
        let result = (Interface::vtable(context).GetAppProperty)(
            context.as_raw(),
            &GUID_PROP_INPUTSCOPE,
            &mut raw_property,
        );
        let property = if raw_property.is_null() {
            None
        } else {
            Some(ITfReadOnlyProperty::from_raw(raw_property))
        };
        if (result == S_FALSE || result == E_NOTIMPL) && property.is_none() {
            // GetAppProperty documents E_NOTIMPL as an owner that does not
            // implement this optional method, rather than a failed scope read.
            // Keyboard-disabled/empty-context compartments still apply.
            report_scope_probe("app_property_absent", result, 0);
            return ContextProbe::Clear;
        }
        if result.is_err() {
            report_scope_probe("app_property", result, 0);
            return ContextProbe::Unknown;
        }
        let Some(property) = property else {
            // S_OK with a null object is malformed, not an absent property.
            report_scope_probe("app_property_null", result, 0);
            return ContextProbe::Unknown;
        };
        let mut selections = [TF_SELECTION::default()];
        let mut count = 0u32;
        let fetched = context.GetSelection(ec, TF_DEFAULT_SELECTION, &mut selections, &mut count);
        // The range is a `ManuallyDrop`, so it has to be taken even when the call
        // failed after filling the entry.
        let range = take_selection_range(&mut selections[0]);
        if let Err(error) = fetched {
            let hr = error.code();
            report_scope_probe("selection", hr, count);
            return if hr == TF_E_DISCONNECTED {
                ContextProbe::Unknown
            } else if hr == TF_E_NOLOCK {
                ContextProbe::ProbeFailed
            } else {
                ContextProbe::Unavailable
            };
        }
        if count == 0 {
            // Hosts without an active selection yet (e.g. newly focused custom
            // editors) cannot supply a range-scoped input scope; allow typing.
            report_scope_probe("selection_empty", S_OK, count);
            return ContextProbe::Unavailable;
        }
        let Some(range) = range else {
            report_scope_probe("selection_null", E_POINTER, count);
            return ContextProbe::Unknown;
        };
        input_scopes_probe(&property, ec, &range)
    }
}

/// Freshly probe the context's input scope and native Edit/RichEdit password
/// state using an already-held TSF edit cookie (inside `DoEditSession`).
pub(crate) fn probe_password_scope_in_session(ec: u32, context: &ITfContext) -> ContextProbe {
    read_password_scope(ec, context)
}

/// Cheap synchronous check for native Win32 Edit / RichEdit password controls
/// on the current UI thread (`ES_PASSWORD` style or nonzero `EM_GETPASSWORDCHAR`).
pub(crate) fn is_native_password_window(window: HWND) -> bool {
    unsafe { native_window_password_probe(window) == ContextProbe::Restricted }
}

unsafe fn native_window_password_probe(window: HWND) -> ContextProbe {
    if window.0.is_null() || GetWindowThreadProcessId(window, None) != GetCurrentThreadId() {
        return ContextProbe::Unknown;
    }
    let mut name = [0_u16; 64];
    let length = RealGetWindowClassW(window, &mut name) as usize;
    if length == 0 || length >= name.len() {
        return ContextProbe::Unknown;
    }
    let name = String::from_utf16_lossy(&name[..length]);
    if ![
        "Edit",
        "RichEdit20A",
        "RichEdit20W",
        "RICHEDIT50A",
        "RICHEDIT50W",
        "RICHEDIT60A",
        "RICHEDIT60W",
        "RichEditD2D",
        "RichEditD2DPT",
    ]
    .iter()
    .any(|class| name.eq_ignore_ascii_case(class))
    {
        return ContextProbe::Unknown;
    }
    if GetWindowLongW(window, GWL_STYLE) & ES_PASSWORD != 0 {
        return ContextProbe::Restricted;
    }
    let mut password_char = 0;
    if SendMessageTimeoutW(
        window,
        EM_GETPASSWORDCHAR,
        WPARAM(0),
        LPARAM(0),
        SMTO_ABORTIFHUNG | SMTO_ERRORONEXIT,
        10,
        Some(&mut password_char),
    )
    .0 == 0
    {
        return ContextProbe::Unknown;
    }
    ContextProbe::declared(password_char != 0)
}

/// RichEdit and standard Win32 Edit controls expose password state
/// independently of the optional TSF input-scope property. Use only the exact
/// view's native window, on this thread: a container/foreground window says
/// nothing about its field.
unsafe fn native_edit_password_probe(context: &ITfContext) -> ContextProbe {
    let Ok(view) = context.GetActiveView() else {
        return ContextProbe::Unknown;
    };
    let Ok(window) = view.GetWnd() else {
        return ContextProbe::Unknown;
    };
    native_window_password_probe(window)
}

/// Record only the failing API and numeric result, never document text or keys.
/// Deduplication and a per-thread cap keep a refusing host from flooding its log.
fn report_scope_probe(stage: &'static str, hr: HRESULT, detail: u32) {
    thread_local! {
        static LAST: Cell<Option<(&'static str, i32, u32)>> = const { Cell::new(None) };
        static COUNT: Cell<u32> = const { Cell::new(0) };
    }
    let signature = (stage, hr.0, detail);
    if LAST.with(|last| last.replace(Some(signature)) == Some(signature)) {
        return;
    }
    if COUNT.with(|count| {
        let n = count.get();
        count.set(n.saturating_add(1));
        n >= 64
    }) {
        return;
    }
    keytao_core::rt_log!(
        keytao_core::runtime_log::Level::Info,
        "input",
        "input_scope_probe",
        stage = stage,
        hr = format!("0x{:08X}", hr.0 as u32),
        detail = detail
    );
}

#[cfg(test)]
#[path = "input_context_property_tests.rs"]
mod property_tests;

#[cfg(test)]
#[path = "input_context_unavailable_tests.rs"]
mod unavailable_tests;

#[cfg(test)]
#[path = "input_context_native_tests.rs"]
mod native_tests;

unsafe fn input_scopes_probe(
    property: &ITfReadOnlyProperty,
    ec: u32,
    range: &windows::Win32::UI::TextServices::ITfRange,
) -> ContextProbe {
    // Call the raw vtable slot so S_FALSE is not collapsed into Ok(empty VARIANT),
    // which would misclassify unavailable input-scope metadata as Clear.
    let mut value = VARIANT::default();
    let code = (Interface::vtable(property).GetValue)(
        property.as_raw(),
        ec,
        range.as_raw(),
        std::ptr::from_mut(&mut value).cast(),
    );
    if matches!(code, E_FAIL | S_FALSE | E_NOTIMPL | E_INVALIDARG) {
        // Word, RichEdit, and custom TSF hosts return these when no input
        // scope is attached. Input scopes are optional and must not block
        // Chinese input or trigger continuous re-probing.
        report_scope_probe("property_value_unavailable", code, 0);
        return ContextProbe::Unavailable;
    }
    if code == TF_E_NOLOCK {
        report_scope_probe("property_value_nolock", code, 0);
        return ContextProbe::ProbeFailed;
    }
    if code.is_err() {
        report_scope_probe("property_value", code, 0);
        return ContextProbe::Unknown;
    }
    input_scope_value_probe(&value)
}

unsafe fn input_scope_value_probe(value: &VARIANT) -> ContextProbe {
    // No input scope attached to this range: an ordinary, unrestricted field.
    if value.is_empty() {
        return ContextProbe::Clear;
    }
    let unknown = match windows::core::IUnknown::try_from(value) {
        Ok(unknown) => unknown,
        Err(error) => {
            report_scope_probe(
                "value_unknown",
                error.code(),
                value.as_raw().Anonymous.Anonymous.vt as u32,
            );
            return ContextProbe::Unknown;
        }
    };
    let scopes = match unknown.cast::<ITfInputScope>() {
        Ok(scopes) => scopes,
        Err(error) => {
            report_scope_probe("input_scope_interface", error.code(), 0);
            return ContextProbe::Unknown;
        }
    };
    let mut buffer: *mut InputScope = std::ptr::null_mut();
    let mut count = 0u32;
    if let Err(error) = scopes.GetInputScopes(&mut buffer, &mut count) {
        if !buffer.is_null() {
            CoTaskMemFree(Some(buffer.cast()));
        }
        report_scope_probe("input_scopes", error.code(), count);
        return ContextProbe::Unknown;
    }
    if buffer.is_null() {
        // A successful call with no buffer only makes sense for an empty list.
        return if count == 0 {
            ContextProbe::Clear
        } else {
            report_scope_probe("input_scopes_null", E_POINTER, count);
            ContextProbe::Unknown
        };
    }
    let scope = classify_input_scopes(std::slice::from_raw_parts(buffer, count as usize));
    CoTaskMemFree(Some(buffer.cast()));
    scope
}

/// The two context compartments. Plain reads: no edit cookie, no session, so
/// they are cheap enough for a notification callback.
fn context_compartment_probes(context: &ITfContext) -> (ContextProbe, ContextProbe) {
    match context.cast::<ITfCompartmentMgr>() {
        Ok(manager) => (
            compartment_probe(&manager, &GUID_COMPARTMENT_KEYBOARD_DISABLED),
            compartment_probe(&manager, &GUID_COMPARTMENT_EMPTYCONTEXT),
        ),
        // A context that will not answer is not one we may compose into.
        Err(_) => (ContextProbe::Unknown, ContextProbe::Unknown),
    }
}

/// Full inspection for a focus change: compartments plus input scope.
pub(crate) fn inspect_context(
    thread_mgr: Option<&ITfThreadMgr>,
    context: Option<&ITfContext>,
    client_id: u32,
) -> (ContextInputState, bool) {
    let Some(context) = resolve_context(thread_mgr, context) else {
        // Nothing to inspect: no focus document, or the host refused to hand one
        // out. Both leave every probe `Unknown`, which keeps the session in
        // pass-through and marks the state for a retry on the next key.
        return (ContextInputState::default(), false);
    };
    let (keyboard_disabled, empty_context) = context_compartment_probes(&context);
    let (password, sync_refused) = context_password_probe(&context, client_id);
    (
        ContextInputState {
            keyboard_disabled,
            empty_context,
            password,
            password_probe_failed: false,
        },
        sync_refused,
    )
}

/// Re-read the two compartments, keeping the input scope from the last full
/// inspection.
///
/// For the compartment sink. Neither compartment can change the input scope, so
/// re-running that probe would only spend a synchronous read session inside a
/// notification callback — where the document is most likely still locked, and
/// a refusal would turn a known-ordinary field into a spurious `Unknown`.
pub(crate) fn refresh_context_compartments(
    thread_mgr: Option<&ITfThreadMgr>,
    context: Option<&ITfContext>,
    previous: ContextInputState,
) -> ContextInputState {
    let Some(context) = resolve_context(thread_mgr, context) else {
        return ContextInputState::default();
    };
    let (keyboard_disabled, empty_context) = context_compartment_probes(&context);
    previous.with_compartments(keyboard_disabled, empty_context)
}

#[cfg(test)]
mod tests {
    use super::{
        classify_input_scopes, merge_probe_failed_state, ContextInputState, ContextProbe,
        InputContextPolicy,
    };
    use windows::Win32::UI::TextServices::{
        IS_ALPHANUMERIC_PIN, IS_ALPHANUMERIC_PIN_SET, IS_DEFAULT, IS_EMAIL_USERNAME,
        IS_NUMERIC_PASSWORD, IS_NUMERIC_PIN, IS_PASSWORD, IS_PRIVATE, IS_URL,
    };

    #[test]
    fn password_and_pin_scopes_block_composing_even_with_private_scope() {
        for scope in [
            IS_PASSWORD,
            IS_NUMERIC_PASSWORD,
            IS_NUMERIC_PIN,
            IS_ALPHANUMERIC_PIN,
            IS_ALPHANUMERIC_PIN_SET,
        ] {
            assert_eq!(
                classify_input_scopes(&[IS_DEFAULT, IS_PRIVATE, scope]),
                ContextProbe::Restricted
            );
        }
    }

    #[test]
    fn private_scope_only_allows_composing_in_an_enabled_context() {
        let private = ContextInputState {
            password: classify_input_scopes(&[IS_DEFAULT, IS_PRIVATE]),
            ..ContextInputState::unrestricted()
        };
        assert_eq!(private.block_reason(), None);
        assert!(private.uses_private_runtime());
        assert_eq!(private.input_policy(), InputContextPolicy::private());
        for compartments in [
            (ContextProbe::Restricted, ContextProbe::Clear),
            (ContextProbe::Clear, ContextProbe::Restricted),
            (ContextProbe::Unknown, ContextProbe::Clear),
        ] {
            let restricted = private.with_compartments(compartments.0, compartments.1);
            assert!(restricted.block_reason().is_some());
            assert_eq!(restricted.input_policy(), InputContextPolicy::sensitive());
        }
    }

    #[test]
    fn private_scope_cannot_fall_back_to_learning_after_an_inconclusive_retry() {
        let private = ContextInputState {
            password: ContextProbe::Private,
            ..ContextInputState::unrestricted()
        };
        let probe = |previous, password| {
            merge_probe_failed_state(
                previous,
                ContextInputState {
                    password,
                    ..ContextInputState::unrestricted()
                },
            )
        };
        let unavailable = probe(Some(private), ContextProbe::Unavailable);
        assert_eq!(unavailable.input_policy(), InputContextPolicy::private());
        let unknown = probe(Some(unavailable), ContextProbe::Unknown);
        let still_unavailable = probe(Some(unknown), ContextProbe::Unavailable);
        assert!(still_unavailable.uses_private_runtime());
        assert_eq!(
            still_unavailable.input_policy(),
            InputContextPolicy::sensitive()
        );
        assert_eq!(
            probe(Some(still_unavailable), ContextProbe::Clear).input_policy(),
            InputContextPolicy::default()
        );
        assert!(!probe(None, ContextProbe::Unavailable).uses_private_runtime());
    }

    #[test]
    fn ordinary_scopes_leave_composing_alone() {
        assert_eq!(classify_input_scopes(&[]), ContextProbe::Clear);
        assert_eq!(classify_input_scopes(&[IS_DEFAULT]), ContextProbe::Clear);
        assert_eq!(
            classify_input_scopes(&[IS_EMAIL_USERNAME, IS_URL]),
            ContextProbe::Clear
        );
    }

    #[test]
    fn any_declared_restriction_makes_the_context_sensitive() {
        assert!(!ContextInputState::unrestricted().is_sensitive());
        for state in [
            ContextInputState {
                keyboard_disabled: ContextProbe::Restricted,
                ..ContextInputState::unrestricted()
            },
            ContextInputState {
                empty_context: ContextProbe::Restricted,
                ..ContextInputState::unrestricted()
            },
            ContextInputState {
                password: ContextProbe::Restricted,
                ..ContextInputState::unrestricted()
            },
        ] {
            assert!(state.is_sensitive());
        }
    }

    #[test]
    fn a_failed_probe_fails_closed_and_asks_for_a_retry() {
        for state in [
            ContextInputState {
                keyboard_disabled: ContextProbe::Unknown,
                ..ContextInputState::unrestricted()
            },
            ContextInputState {
                empty_context: ContextProbe::Unknown,
                ..ContextInputState::unrestricted()
            },
            ContextInputState {
                password: ContextProbe::Unknown,
                ..ContextInputState::unrestricted()
            },
        ] {
            assert!(state.is_sensitive());
            assert!(state.needs_retry());
        }
        assert!(!ContextInputState::unrestricted().needs_retry());
    }

    #[test]
    fn an_uninspected_context_starts_out_sensitive() {
        // `TsfState::new` and the "no focus document" branch both land here.
        let state = ContextInputState::default();
        assert!(state.is_sensitive());
        assert!(state.needs_retry());
    }

    #[test]
    fn a_compartment_refresh_keeps_the_input_scope_answer() {
        // The compartment sink only re-reads the two compartments. A password
        // field whose host toggles an unrelated compartment must not lose the
        // `IS_PASSWORD` answer and start composing again.
        let password_field = ContextInputState {
            password: ContextProbe::Restricted,
            ..ContextInputState::unrestricted()
        };
        let refreshed = password_field.with_compartments(ContextProbe::Clear, ContextProbe::Clear);
        assert_eq!(refreshed.password, ContextProbe::Restricted);
        assert!(refreshed.is_sensitive());

        // The compartments themselves are taken from the fresh read, so a
        // context the host just disabled becomes sensitive right away.
        let ordinary = ContextInputState::unrestricted();
        assert!(ordinary
            .with_compartments(ContextProbe::Restricted, ContextProbe::Clear)
            .is_sensitive());
        // And one the host re-enabled goes back to composing.
        let disabled = ContextInputState {
            keyboard_disabled: ContextProbe::Restricted,
            ..ContextInputState::unrestricted()
        };
        assert!(!disabled
            .with_compartments(ContextProbe::Clear, ContextProbe::Clear)
            .is_sensitive());
    }

    #[test]
    fn a_declared_restriction_needs_no_retry() {
        let state = ContextInputState {
            password: ContextProbe::Restricted,
            ..ContextInputState::unrestricted()
        };
        assert!(!state.needs_retry());
    }

    #[test]
    fn password_probe_failure_keeps_a_known_clear_answer_or_retries_open() {
        let failed = ContextInputState {
            password: ContextProbe::ProbeFailed,
            ..ContextInputState::unrestricted()
        };

        let kept = merge_probe_failed_state(Some(ContextInputState::unrestricted()), failed);
        assert_eq!(kept.password, ContextProbe::Clear);
        assert!(!kept.is_sensitive());
        assert!(kept.needs_retry());
        assert!(kept.password_probe_failed);

        let first_failure = merge_probe_failed_state(None, failed);
        assert_eq!(first_failure.password, ContextProbe::ProbeFailed);
        assert!(!first_failure.is_sensitive());
        assert!(first_failure.needs_retry());
        assert!(first_failure.password_probe_failed);
    }
}
