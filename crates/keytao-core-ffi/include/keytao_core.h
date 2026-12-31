#ifndef KEYTAO_CORE_H
#define KEYTAO_CORE_H

#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

/**
 * Bit 0. `RimeSelectCandidateOnCurrentPage` is there: tapping a candidate
 * selects it. Without this bit a tap can only send the schema's
 * `menu/select_keys` character, which schemas without select keys type into
 * the composition instead — so the frontend must not offer tap-to-select.
 */
#define KEYTAO_CAP_CANDIDATE_SELECTION 1

/**
 * Bit 1. `RimeSelectCandidate`: selection by index into the whole candidate
 * list, what keytao_session_select_candidate_global_json() needs.
 */
#define KEYTAO_CAP_GLOBAL_CANDIDATE_SELECTION 2

/**
 * Bit 2. `RimeHighlightCandidateOnCurrentPage`: moving the highlight without
 * committing. Without this bit hover and arrow-key highlighting do nothing.
 */
#define KEYTAO_CAP_CANDIDATE_HIGHLIGHT 4

/**
 * Bit 3. `RimeDeleteCandidateOnCurrentPage`, the "forget this phrase" gesture.
 */
#define KEYTAO_CAP_CANDIDATE_DELETION 8

/**
 * Bit 4. `RimeChangePage`: paging through librime. Without this bit paging
 * replays the `-`/`=` bindings of the default `key_binder` preset, which many
 * schemas never import — so the frontend must not offer page up/down controls.
 */
#define KEYTAO_CAP_NATIVE_PAGING 16

/**
 * Whether a runtime log level is enabled (0 = off, 1 = info, 2 = verbose).
 * Invalid levels are disabled.
 */
bool keytao_log_enabled(int32_t level);

/**
 * Record a runtime event. `dur_ms` may be NaN to omit the duration;
 * `kv_json` may be null, otherwise it must be a UTF-8 JSON object.
 * `cat` and `ev` must be non-null, null-terminated UTF-8 strings.
 * Fields must contain only metadata, never typed, candidate or committed text.
 */
void keytao_log_event(int32_t level,
                      const char *cat,
                      const char *ev,
                      double dur_ms,
                      const char *kv_json);

void keytao_log_keystroke(double ms);

void keytao_log_keystroke_stages(const char *schema,
                                 double ms,
                                 double ffi_ms,
                                 double decode_ms,
                                 double client_ms,
                                 double panel_ms);

void keytao_log_drain_key_stats(void);

/**
 * Wait up to `timeout_ms` for queued runtime log events to be written, without fsync.
 */
void keytao_log_flush(uint32_t timeout_ms);

/**
 * Run the macOS executable's `--deploy` entry without initializing a session.
 * Terminates the process without running librime's static destructors.
 */
void keytao_run_deploy_child_main(void);

/**
 * Run the macOS executable's read-only `--preview-candidates` entry.
 * Terminates the process without running librime's static destructors.
 */
void keytao_run_preview_child_main(void);

/**
 * Atomically consume a Lua/script `.keytao-redeploy` trigger file if present.
 */
bool keytao_claim_redeploy_request(void);

/**
 * Atomically consume a Lua `.keytao-action.json` trigger file, stage it for the
 * GUI app, and write its `keytao://ime/...` URL into `buf` (NUL-terminated).
 */
bool keytao_claim_lua_action_url(char *buf, uintptr_t cap);

/**
 * Queue a captured macOS menu action; only the wake-up URL leaves the input method.
 */
bool keytao_stage_candidate_word_action(const char *request_json);

/**
 * Redeploy through the macOS executable itself, with a 600-second timeout.
 * Returns true only for a successful exit and a valid success protocol result.
 */
bool keytao_run_deploy_child(void);

/**
 * Read the enabled flag before an IME creates its process-wide runtime.
 */
bool keytao_engine_enabled_at(const char *user_dir);

/**
 * Read the installed offline speech model for the engine selected in
 * `<user_root>/keytao-ime.json` (iOS `user_root`, typically `<AppGroup>/keytao`,
 * with models stored beside it under `<AppGroup>/speech-models`; defaults to
 * SenseVoice when unset). Returns JSON `{"path","version"}` or null.
 * Free with `keytao_free_string()`.
 */
char *keytao_speech_installed_model_json(const char *user_root);

/**
 * Read resolved macOS AI shortcuts for `user_dir` as JSON.
 * Free with keytao_free_string().
 */
char *keytao_ai_shortcuts_json_at(const char *user_dir);

/**
 * Initialize the Rime runtime. Must be called once before any other function.
 * Both `user_dir` and `shared_dir` must be non-null UTF-8 strings.
 * Returns true on success.
 *
 * Calls are serialized. A repeat for the running directories keeps its
 * session unless an isolated reload is pending. Switching to different
 * control directories retires old handles, which must be recreated with
 * keytao_create_session().
 */
bool keytao_init(const char *user_dir, const char *shared_dir);

bool keytao_is_initialized(void);

uint64_t keytao_session_pool_generation(void);

/**
 * Redeploy Rime data through the shared runtime. Every session created through
 * this library drops its engine first, so librime re-reads the deployment
 * instead of serving its cached config and dictionaries.
 */
bool keytao_reload(void);

/**
 * Path of the reload signal inside `user_dir`, for frontends that watch the
 * file before keytao_init() has succeeded. Free with keytao_free_string().
 */
char *keytao_reload_stamp_path_at(const char *user_dir);

/**
 * Report the stamp the current runtime has applied, including option-only changes.
 */
char *keytao_loaded_reload_stamp_signature(void);

/**
 * Reload when the app requested one, returning true only if a reload actually
 * ran. Cheap enough for a timer, but not for the key path: it stats a file.
 */
bool keytao_reload_if_stamp_changed(void);

int32_t keytao_isolated_schema_state_at(const char *user_dir, const char *shared_dir);

/**
 * Cached shared key gate, including failed initialization before a session exists.
 */
bool keytao_deployment_blocks_input(void);

/**
 * Whether the process currently holds a live usable input session for the active root.
 */
bool keytao_has_usable_input_session(void);

/**
 * Release any idle background spare session (for example before system sleep).
 */
void keytao_release_spare_session(void);

/**
 * Whether the deployment sentinel belongs to a live deployer. This reads the filesystem.
 */
bool keytao_deployment_in_progress_at(const char *user_dir);

/**
 * Read the scheme name and work stage for a keyboard options panel.
 */
char *keytao_scheme_operation_progress_at(const char *user_dir);

/**
 * Read the shared deployment hint off the key thread. Free with keytao_free_string().
 * Returns null once the transient hint expires.
 */
char *keytao_deployment_hint(void);

/**
 * Record a key before waiting for deployment or engine rebuilding.
 */
void keytao_deployment_key_pressed(void);

/**
 * Clear deployment presentation when focus or the input session changes.
 */
void keytao_deployment_reset_input(void);

/**
 * Remember a session clone for focused-first prewarming without retaining a raw handle.
 */
void keytao_set_focused_session(void *session);

/**
 * Register a process-wide notification for prewarm and prediction state changes.
 * The worker callback must enqueue work and return. Its context must outlive
 * any in-flight callbacks.
 */
void keytao_set_state_callback(void (*cb)(void*), void *ctx);

/**
 * Register async prediction notifications using the same slot as keytao_set_state_callback.
 */
void keytao_set_prediction_callback(void (*cb)(void*), void *ctx);

/**
 * Install a process-wide provider, or clear it with a null predict function.
 * Both functions run on the prediction worker. The request is borrowed for
 * the duration of the call. Return null or a JSON array string.
 *
 * # Safety
 * The callbacks and context must remain valid for any in-flight calls after
 * replacement. Each non-null response must be a NUL-terminated string owned
 * by the provider and valid until freed with `free`.
 */
void keytao_set_custom_prediction_provider(char *(*predict)(const char*, void*),
                                           void (*free)(char*),
                                           void *ctx);

/**
 * Register an optional cancellation callback for the active custom prediction
 * provider so in-flight mobile HTTP requests abort immediately when superseded.
 *
 * # Safety
 * The callback and context must remain valid until replaced or cleared.
 */
void keytao_set_custom_prediction_cancel(void (*cancel)(void*), void *ctx);

/**
 * Run an AI transform on a background thread. Free the response with keytao_string_free.
 *
 * # Safety
 * A non-null request must point to a valid NUL-terminated string.
 */
char *keytao_ai_transform_json(const char *request_json);

/**
 * # Safety
 * The pointer must be null or an owned string returned by KeyTao FFI.
 */
void keytao_string_free(char *ptr);

/**
 * Override the folder storing `.keytao-input-habits` (Small 6).
 * Pass null or an empty string to revert to `user_dir` from `keytao_init()`.
 * May be called before or after `keytao_init()`.
 */
void keytao_set_input_habits_dir(const char *dir);

/**
 * Compare the in-memory input-habits store with the file on disk (called off
 * the key path when an input field gets focus or the keyboard is shown).
 */
void keytao_sync_input_habits(void);

/**
 * Return the one-time memory reminder step for the running runtime's root
 * directory (0 = none). Call on a background queue only.
 */
uint32_t keytao_memory_reminder_step(void);

/**
 * Record `shownKeyboard = max(existing, step)` in `.keytao-memory-notice.json`
 * for the running runtime's root directory. The lock is released before
 * returning. Call on a background queue only.
 */
bool keytao_memory_reminder_shown(uint32_t step);

/**
 * Clear prediction history and invalidate any visible or pending predictions.
 */
void keytao_clear_prediction_context(void);

/**
 * Record that the user deleted or undid what was just written in the host
 * editor (e.g. iPhone Backspace without composition, macOS Cmd+Backspace or
 * Cmd+Z). Discards any held-back habit pair and clears prediction context
 * without touching disk.
 */
void keytao_session_discard_prediction_after_delete(void *session);

/**
 * Record that a key press was left to the application rather than consumed by
 * the IME (discards held-back habit pair on Backspace/Delete, breaks chain on
 * Enter/Space/navigation, and clears any post-commit prediction overlay without
 * disk I/O).
 */
void keytao_session_key_left_to_application(void *session, uint32_t keyval, uint32_t modifiers);

/**
 * Tell the prediction overlay that the user is actively interacting with the
 * current list (e.g., touched on iOS), preventing an in-flight AI reply from
 * swapping or reordering the visible items.
 */
void keytao_session_mark_prediction_in_use(void *session);

/**
 * Forget one habit suggestion (all stored entries that would produce it for
 * the current context) and return the updated state JSON. Free with
 * `keytao_free_string()`.
 */
char *keytao_session_forget_habit_suggestion_json(void *session, const char *text);

/**
 * Rebuild sessions in focused-first order. Call on a background worker after reload.
 * Returns true only when at least one session was rebuilt.
 */
bool keytao_prewarm(void);

/**
 * Create a per-client input session. Returns null if keytao_init() has not
 * completed successfully. Destroy with keytao_destroy_session().
 *
 * The session belongs to the directories keytao_init() was last called with;
 * a later init for different ones retires it, and every call on it then
 * returns null or false.
 */
void *keytao_create_session(void);

void *keytao_try_create_spare_session(void);

/**
 * Destroy a session created by keytao_create_session(). Retired handles are
 * freed too; only their librime session is already gone.
 */
void keytao_destroy_session(void *session);

bool keytao_session_candidate_is_user_phrase(void *session, uint32_t index);

/**
 * Return the source of a candidate on the current page. Free with keytao_free_string().
 */
char *keytao_session_candidate_word_action_json(void *session, uintptr_t index);

/**
 * Return the source of an expanded candidate by absolute index. Free with keytao_free_string().
 */
char *keytao_session_candidate_word_action_global_json(void *session, uintptr_t index);

/**
 * Read the literal input without applying the schema's preedit formatting.
 * Free the returned string with keytao_free_string().
 */
char *keytao_session_raw_input(void *session);

/**
 * Return the package key backing this session's currently loaded engine in memory
 * without disk I/O, rebuilding, or waiting for locks or builds (returns NULL if unavailable or busy).
 * Free the returned string with keytao_free_string().
 */
char *keytao_session_loaded_package_key(void *session);

/**
 * Return whether a per-client session is in ASCII mode.
 */
bool keytao_session_get_ascii_mode(void *session);

/**
 * Logical English input (ASCII or the configured English dictionary schema).
 * The existing get_ascii_mode export continues to mean raw pass-through.
 */
bool keytao_session_get_english_mode(void *session);

/**
 * What the linked librime can do through its own entry points, as a mask of
 * the `KEYTAO_CAP_*` bits.
 *
 * A missing capability degrades to a synthesized key stroke whose meaning
 * depends on the schema — a select key, `-`/`=`, `Escape` — so a control that
 * needs one must be hidden rather than shown and quietly typing characters
 * into the composition.
 *
 * Answerable before keytao_init(): it only inspects the ABI.
 */
uint32_t keytao_engine_capabilities(void);

/**
 * The `KEYTAO_CAP_*` mask for the librime a session is composing against.
 *
 * Zero — every control disabled — for a null or retired handle, which is the
 * safe answer: a handle that cannot reach librime cannot select or page
 * either.
 */
uint32_t keytao_session_capabilities(void *session);

/**
 * The X11 keysym a soft keyboard key should send, or 0 when the text is not a
 * single typable character and has to be committed directly instead.
 *
 * Latin-1 maps onto itself and everything else uses X11's `0x01000000 | cp`
 * encoding, so `（` (U+FF08) never arrives as `XK_BackSpace`.
 */
uint32_t keytao_text_to_keysym(const char *text);

/**
 * Whether a keysym is `Return` or keypad `Return`.
 */
bool keytao_key_policy_is_enter(uint32_t keyval);

/**
 * Fixed soft cool grey (`#8B93A1`) RGBA packed as `0xRRGGBBAA` for still
 * own-word sparkle icons across all themes.
 */
uint32_t keytao_theme_habit_sparkle_rgba(void);

/**
 * Whether a key must be handed straight to the application instead of librime.
 *
 * `ascii_mode` deliberately plays no part: English mode still needs librime's
 * `ascii_composer` to see the key, and Control/Alt chords carry Rime's own
 * switcher hotkeys, so only window-system modifiers pass through early.
 */
bool keytao_key_policy_should_bypass(void *session, uint32_t keyval, uint32_t modifiers);

/**
 * Map a Unicode scalar offset into `text` to a UTF-16 code unit offset, the
 * unit IMKit, TSF and Android's InputConnection count in.
 */
uint32_t keytao_utf16_offset_from_chars(const char *text, uint32_t char_offset);

/**
 * What the frontend's candidate panel can actually render. A soft keyboard bar
 * and an IMKit panel disagree on this, and the theme layer needs to know which
 * one it is building a model for.
 */
void keytao_set_ui_capabilities(bool supports_custom_colors,
                                bool supports_vertical,
                                bool supports_hover,
                                bool supports_shadow,
                                bool supports_separator,
                                bool system_lookup_table_only);

/**
 * Configure optional default/user theme paths used by JSON state helpers.
 */
void keytao_set_theme_paths(const char *default_theme_path, const char *user_theme_path);

/**
 * Tell the JSON state helpers which color scheme the platform is showing, so
 * the IME process never probes the system itself. Pass null to go back to
 * keytao-theme's own detection.
 */
void keytao_set_system_color_scheme(const char *system_color_scheme);

/**
 * Resolve theme YAML from the optional default and user paths and return a
 * normalized JSON theme. The caller must free the string with
 * keytao_free_string().
 */
char *keytao_resolve_theme_json(const char *default_theme_path, const char *user_theme_path);

/**
 * Resolve theme YAML with a platform-provided system color scheme and return a
 * normalized JSON theme. The caller must free the string with
 * keytao_free_string().
 */
char *keytao_resolve_theme_json_with_system_scheme(const char *default_theme_path,
                                                   const char *user_theme_path,
                                                   const char *system_color_scheme);

/**
 * Resolve desktop renderer metadata and candidate metric scaling in Rust.
 */
char *keytao_resolve_renderer_theme_json_with_system_scheme(const char *default_theme_path,
                                                            const char *user_theme_path,
                                                            const char *system_color_scheme);

/**
 * Persist the mobile theme color scheme and optionally its accent. A null
 * accent preserves the key; an empty accent removes it.
 */
bool keytao_write_theme_ui(const char *path, const char *color_scheme, const char *accent_hex);

/**
 * Persist mobile appearance. A negative radius clears the override; non-finite
 * radii are rejected. Null colors preserve their keys; empty colors clear them.
 */
bool keytao_write_theme_appearance(const char *path,
                                   const char *color_scheme,
                                   const char *accent_hex,
                                   float corner_radius,
                                   const char *background_hex);

/**
 * Fit measured candidate widths into a horizontal row.
 *
 * # Safety
 * The two input arrays and the output array must be valid for `count` floats.
 */
bool keytao_fit_candidate_widths(const float *natural,
                                 const float *minimum,
                                 uintptr_t count,
                                 uintptr_t selected,
                                 float available,
                                 float *output);

/**
 * Returns NULL when an existing keyboard file cannot be read, so the caller
 * does not cache the bundled default as the user's layout.
 */
char *keytao_resolve_keyboard_json(const char *default_keyboard_path,
                                   const char *user_keyboard_path);

char *keytao_list_keyboards_json(const char *user_keyboard_path);

bool keytao_apply_keyboard(const char *user_keyboard_path, const char *keyboard_id);

/**
 * Return the visible themes as JSON. Free the result with keytao_free_string.
 */
char *keytao_list_themes_json(const char *theme_path);

bool keytao_apply_theme(const char *theme_path, const char *theme_id);

/**
 * Refresh the compiled theme.yaml from its active source (for example when an
 * upgraded binary updates a built-in preset) without overwriting custom themes
 * or manual edits. Returns true when theme.yaml was updated on disk.
 */
bool keytao_refresh_current_theme(const char *theme_path);

char *keytao_session_state_json(void *session);

char *keytao_session_process_key_json(void *session, uint32_t keyval, uint32_t modifiers);

/**
 * Send a confirmed solo Shift, Control or Alt tap as a single press/release batch.
 */
char *keytao_session_process_modifier_tap_json(void *session, uint32_t keyval);

char *keytao_session_process_key_with_panel_json(void *session,
                                                 uint32_t keyval,
                                                 uint32_t modifiers,
                                                 bool panel_visible,
                                                 bool vertical);

/**
 * Handle `Return` the way every frontend must: librime decides, and only if it
 * passes the key back is the raw input committed.
 */
char *keytao_session_process_enter_json(void *session);

char *keytao_session_select_candidate_json(void *session, uint32_t index);

char *keytao_session_delete_candidate_json(void *session, uint32_t index);

char *keytao_session_select_candidate_global_json(void *session, uint32_t index);

char *keytao_session_all_candidates_json(void *session, uint32_t limit);

char *keytao_session_list_schemas_json(void *session);

char *keytao_session_list_switcher_packages_json(void *session);

char *keytao_session_select_package_schema_json(void *session,
                                                const char *package_key,
                                                const char *schema_id);

char *keytao_session_schema_switches_json(void *session);

char *keytao_session_current_schema_json(void *session);

char *keytao_session_select_schema_json(void *session, const char *schema_id);

bool keytao_session_get_option(void *session, const char *option_name);

char *keytao_session_set_option_json(void *session, const char *option_name, bool enabled);

char *keytao_session_set_switch_options_json(void *session, const char *options_json);

char *keytao_session_change_page_json(void *session, bool backward);

char *keytao_session_reset_json(void *session);

char *keytao_session_commit_composition_json(void *session);

char *keytao_session_clear_composition_json(void *session);

/**
 * Declare what the current input context allows. Password and PIN fields pass
 * `composing = false`, which stops keys from reaching librime at all, so no
 * preedit appears and nothing is learned. Returns the state to apply.
 *
 * A null return means there was no state to hand back — the handle was
 * retired, or no engine was up — **not** that the policy was rejected. The
 * policy is recorded either way and applies to every later key, so a frontend
 * must never read null as "still composing" and fall back to sending the
 * password to librime.
 */
char *keytao_session_set_input_policy_json(void *session, bool composing, bool learning);

char *keytao_session_set_ascii_mode_json(void *session, bool enabled);

/**
 * Add a user word directly from the mobile IME word card without launching the containing app.
 *
 * Writes to the user dictionary under `.keytao-user-words.lock` using streaming O(1) memory,
 * and invalidates the isolated deployment receipt when a new word is added so the containing
 * app deploys it automatically on next launch.
 *
 * Returns a newly allocated JSON string (`{ok, word, code, alreadyExists, message, needsDeploy}`
 * or `{ok: false, error}`). Free with `keytao_free_string()`.
 */
char *keytao_quick_add_user_word_json(const char *user_dir,
                                      const char *package_key,
                                      const char *schema_id,
                                      const char *word,
                                      const char *code);

/**
 * Free a UTF-8 string returned by keytao-core-ffi.
 *
 * # Safety
 * `ptr` must be null or a pointer returned by keytao-core-ffi that has not
 * already been freed and whose string has not been modified.
 */
void keytao_free_string(char *ptr);

/**
 * Create a desktop voice dictation client for `helper_path`.
 *
 * No process, thread, or timer is started until the first `keytao_voice_toggle`.
 * Free with `keytao_voice_free()`. Returns null unless `helper_path` is an
 * absolute path to an existing file.
 */
void *keytao_voice_new(const char *helper_path);

/**
 * Destroy a handle created by `keytao_voice_new()`.
 * Null and already-freed handles are harmless no-ops.
 */
void keytao_voice_free(void *handle);

/**
 * Toggle dictation on `handle`: start, finish, or restart after an error.
 * Resolves the installed SenseVoice model path in Rust before acquiring the dictation lock.
 */
void keytao_voice_toggle(void *handle);

/**
 * Push 16 kHz mono 16-bit PCM samples to the active dictation session.
 * Null/freed handles, null sample pointers, and zero length are harmless no-ops.
 *
 * # Safety
 * If `samples` is non-null and `len > 0`, `samples` must point to `len` valid,
 * initialized `i16` values for the duration of this call.
 */
void keytao_voice_push(void *handle, const int16_t *samples, uintptr_t len);

/**
 * Cancel an active dictation or immediately hide an error phase.
 */
void keytao_voice_cancel(void *handle);

/**
 * Snapshot the current voice view as JSON (`{epoch, dictation, phase, text, level, active}`).
 * Free the returned string with `keytao_free_string()`. Returns null for invalid handles.
 */
char *keytao_voice_view_json(void *handle);

/**
 * Take the completed recognition text at most once.
 * Free a non-null string with `keytao_free_string()`. Returns null when none is ready.
 */
char *keytao_voice_take_text(void *handle);

/**
 * Return the iPhone handwriting model descriptor as JSON:
 * `{"id","fileName","size","sha256","url"}`. Free with `keytao_free_string()`.
 */
char *keytao_handwriting_model_info_json(void);

/**
 * Return true if `path` (either the `handwriting-models` directory or the full
 * `.kthw` model file path) exists and matches the exact expected byte size and
 * SHA-256 of the iPhone handwriting model.
 */
bool keytao_handwriting_model_is_ready(const char *path);

/**
 * Return the iOS handwriting-models directory beside `speech-models` inside the
 * App Group container (`<AppGroup>/handwriting-models`) for `user_root`.
 * Free with `keytao_free_string()`.
 */
char *keytao_handwriting_models_dir(const char *user_root);

/**
 * Load a self-contained handwriting model from `path`.
 *
 * Returns an opaque handle on success, or null if `path` is invalid or loading fails.
 * Release all model memory with `keytao_handwriting_unload()`.
 */
void *keytao_handwriting_load_file(const char *path);

/**
 * Load a self-contained handwriting model from raw bytes.
 *
 * # Safety
 * When `len > 0`, `data` must point to `len` readable bytes for the duration of this call.
 */
void *keytao_handwriting_load_bytes(const uint8_t *data, uintptr_t len);

/**
 * Unload the model and retire `handle` without blocking on an in-flight recognition.
 * Null and already-unloaded handles are harmless no-ops.
 */
void keytao_handwriting_unload(void *handle);

/**
 * Recognize strokes represented as flat `[x0, y0, ...]` (`point_count` points =
 * `2 * point_count` floats) and `stroke_lengths` (`stroke_count` entries).
 *
 * Returns JSON `{"ok":bool,"generation":u64,"cancelled":bool,"candidates":[{"text","score"}]}`.
 * Free with `keytao_free_string()`.
 *
 * # Safety
 * When `point_count > 0`, `points_xy` must point to `2 * point_count` readable `f32` values.
 * When `stroke_count > 0`, `stroke_lengths` must point to `stroke_count` readable `u32` values.
 */
char *keytao_handwriting_recognize_json(void *handle,
                                        const float *points_xy,
                                        uintptr_t point_count,
                                        const uint32_t *stroke_lengths,
                                        uintptr_t stroke_count,
                                        float area_width,
                                        float area_height,
                                        uint64_t generation,
                                        uint32_t max_candidates,
                                        bool prefer_simplified);

/**
 * Create a handwriting interaction session state machine.
 * Free with `keytao_handwriting_session_free()`.
 */
void *keytao_handwriting_session_new(void);

/**
 * Destroy a session created by `keytao_handwriting_session_new()`.
 */
void keytao_handwriting_session_free(void *session);

/**
 * Notify the session that the user touched down to start a stroke.
 */
char *keytao_handwriting_session_stroke_down_json(void *session);

/**
 * Notify the session that the user lifted their finger after finishing a stroke.
 */
char *keytao_handwriting_session_stroke_up_json(void *session);

/**
 * Notify the session that the running stroke was cancelled (e.g. touchesCancelled).
 */
char *keytao_handwriting_session_stroke_cancel_json(void *session);

/**
 * Feed background recognition results for `generation` into the session.
 * `candidates_json` accepts either the full `keytao_handwriting_recognize_json`
 * object or a bare JSON array `[{"text":"...","score":0.9}]`.
 */
char *keytao_handwriting_session_recognition_result_json(void *session,
                                                         uint64_t generation,
                                                         const char *candidates_json,
                                                         uint32_t elapsed_ms);

/**
 * Notify the session that the auto-commit pause timer fired for `generation`.
 */
char *keytao_handwriting_session_timer_fired_json(void *session, uint64_t generation);

/**
 * Notify the session that the user tapped candidate `index`.
 */
char *keytao_handwriting_session_select_candidate_json(void *session, uint32_t index);

/**
 * Notify the session that the user tapped Backspace (⌫).
 */
char *keytao_handwriting_session_backspace_json(void *session);

/**
 * Flush/commit active strokes before handling Space, punctuation, or Enter.
 */
char *keytao_handwriting_session_before_key_commit_json(void *session);

/**
 * Clear any post-auto-commit replacement window when cursor moves or external input occurs.
 */
char *keytao_handwriting_session_invalidate_replace_json(void *session);

/**
 * Clear strokes, candidates, and pending state.
 */
char *keytao_handwriting_session_reset_json(void *session);

/**
 * Read the current session snapshot without mutating state.
 */
char *keytao_handwriting_session_state_json(void *session);

#endif  /* KEYTAO_CORE_H */
