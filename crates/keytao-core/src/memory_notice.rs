//! Shared `.keytao-memory-notice.json` rules for the App and phone keyboards.
//!
//! Single source of truth for reminder steps, atomic locked updates, read-only /
//! no-Full-Access gating, and short-lived locking (never held after a call
//! returns, so iOS cannot terminate the extension with `0xdead10cc`).

use serde_json::{Map, Value};
use std::{
    fs::{self, File, OpenOptions},
    io::ErrorKind,
    path::Path,
};

pub const MEMORY_NOTICE_FILE: &str = ".keytao-memory-notice.json";
pub const MEMORY_NOTICE_LOCK_FILE: &str = ".keytao-memory-notice.lock";

pub fn reminder_step_for_count(count: u32) -> Option<u32> {
    match count {
        0..=499 => None,
        500..=1_999 => Some(500),
        2_000..=4_999 => Some(2_000),
        5_000..=9_999 => Some(5_000),
        _ => Some((count / 10_000) * 10_000),
    }
}

fn get_u32(map: &Map<String, Value>, key: &str) -> u32 {
    map.get(key)
        .and_then(Value::as_u64)
        .unwrap_or(0)
        .min(u64::from(u32::MAX)) as u32
}

fn open_lock_file_writable(root: &Path) -> std::io::Result<File> {
    let meta = fs::metadata(root)?;
    if !meta.is_dir() {
        return Err(std::io::Error::new(
            ErrorKind::NotFound,
            "memory notice root is not a directory",
        ));
    }
    #[cfg(unix)]
    if meta.permissions().readonly() {
        return Err(std::io::Error::new(
            ErrorKind::PermissionDenied,
            "memory notice root is read-only",
        ));
    }
    OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(root.join(MEMORY_NOTICE_LOCK_FILE))
}

/// Read `.keytao-memory-notice.json` strictly:
/// - Missing file -> empty map (defaults to unsigned, 0 words, 0 shown).
/// - Non-regular file, unreadable, malformed JSON, non-object, or wrong field
///   type for `signedIn` / counters -> `None` (fail closed).
fn read_notice_map_strict(path: &Path) -> Option<Map<String, Value>> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.is_file() => {}
        Ok(_) => return None,
        Err(e) if e.kind() == ErrorKind::NotFound => return Some(Map::new()),
        Err(_) => return None,
    }
    let bytes = fs::read(path).ok()?;
    let Value::Object(map) = serde_json::from_slice(&bytes).ok()? else {
        return None;
    };
    if map.get("signedIn").is_some_and(|v| !v.is_boolean()) {
        return None;
    }
    for key in ["words", "shownKeyboard", "shownApp"] {
        if map.get(key).is_some_and(|v| v.as_u64().is_none()) {
            return None;
        }
    }
    Some(map)
}

/// App-side update of `.keytao-memory-notice.json` under `.keytao-memory-notice.lock`.
/// Preserves `shownKeyboard` and all unknown JSON fields. `words: None` = not known yet, keep the last count.
pub fn update_memory_notice(
    root: &Path,
    signed_in: bool,
    words: Option<u32>,
    shown_app_min: Option<u32>,
) -> Result<u32, String> {
    fs::create_dir_all(root).map_err(|e| format!("prepare memory notice dir: {e}"))?;
    let lock_file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(root.join(MEMORY_NOTICE_LOCK_FILE))
        .map_err(|e| format!("open memory notice lock: {e}"))?;
    let _ = crate::lock_file(&lock_file, true);

    let path = root.join(MEMORY_NOTICE_FILE);
    let existing_bytes = fs::read(&path).ok();
    let mut map = existing_bytes
        .as_deref()
        .and_then(|b| serde_json::from_slice::<Value>(b).ok())
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default();
    let shown_app = shown_app_min.map_or(get_u32(&map, "shownApp"), |s| {
        get_u32(&map, "shownApp").max(s)
    });
    let shown_keyboard = get_u32(&map, "shownKeyboard");
    let words = words.unwrap_or_else(|| get_u32(&map, "words"));
    map.insert("signedIn".into(), signed_in.into());
    map.insert("words".into(), words.into());
    map.insert("shownKeyboard".into(), shown_keyboard.into());
    map.insert("shownApp".into(), shown_app.into());
    let bytes = serde_json::to_vec(&Value::Object(map))
        .map_err(|e| format!("serialize memory notice: {e}"))?;
    if existing_bytes.as_deref() != Some(bytes.as_slice()) {
        crate::write_file_atomic(&path, &bytes).map_err(|e| format!("write memory notice: {e}"))?;
    }
    Ok(shown_app)
}

/// Decide which reminder step a phone keyboard should show, if any.
///
/// Returns `None` when:
/// - memory is switched off (`InputHabitsSettings::read(root).enabled == false`),
/// - `root` or the lock file is not writable (e.g. iPhone without Full Access),
/// - `.keytao-memory-notice.json` exists and is damaged,
/// - `signedIn` is true, or
/// - the step for `live_habits + words` is not above `max(shownKeyboard, shownApp)`.
///
/// Never acquires a file lock.
pub fn keyboard_reminder_step(root: &Path, live_habits: u32) -> Option<u32> {
    if !crate::InputHabitsSettings::read(root).enabled {
        return None;
    }
    drop(open_lock_file_writable(root).ok()?);
    let map = read_notice_map_strict(&root.join(MEMORY_NOTICE_FILE))?;
    if map
        .get("signedIn")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        return None;
    }
    let words = get_u32(&map, "words");
    let shown = get_u32(&map, "shownKeyboard").max(get_u32(&map, "shownApp"));
    let step = reminder_step_for_count(live_habits.saturating_add(words))?;
    (step > shown).then_some(step)
}

/// Atomically record `shownKeyboard = max(existing, step)` under `.keytao-memory-notice.lock`,
/// preserving all other known and unknown JSON fields.
///
/// Fails closed (returns `false`) on a damaged file, non-positive step, or unwritable folder.
/// The file lock is released before returning.
pub fn mark_keyboard_reminder_shown(root: &Path, step: u32) -> bool {
    if step == 0 {
        return false;
    }
    let Ok(lock_file) = open_lock_file_writable(root) else {
        return false;
    };
    if crate::lock_file(&lock_file, true).is_err() {
        return false;
    }
    let path = root.join(MEMORY_NOTICE_FILE);
    let Some(mut map) = read_notice_map_strict(&path) else {
        return false;
    };
    let shown_keyboard = get_u32(&map, "shownKeyboard").max(step);
    map.entry("signedIn".to_owned())
        .or_insert_with(|| Value::Bool(false));
    map.entry("words".to_owned())
        .or_insert_with(|| Value::from(0u32));
    map.entry("shownApp".to_owned())
        .or_insert_with(|| Value::from(0u32));
    map.insert("shownKeyboard".to_owned(), shown_keyboard.into());
    let Ok(bytes) = serde_json::to_vec(&Value::Object(map)) else {
        return false;
    };
    crate::write_file_atomic(&path, &bytes).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::process::Command;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct TestDir(PathBuf);

    impl TestDir {
        fn new(label: &str) -> Self {
            static SEQ: AtomicU64 = AtomicU64::new(0);
            let path = std::env::temp_dir().join(format!(
                "keytao-memory-notice-{label}-{}-{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(0o700));
            }
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn reminder_step_table() {
        let cases = [
            (0, None),
            (499, None),
            (500, Some(500)),
            (1_999, Some(500)),
            (2_000, Some(2_000)),
            (4_999, Some(2_000)),
            (5_000, Some(5_000)),
            (9_999, Some(5_000)),
            (10_000, Some(10_000)),
            (19_999, Some(10_000)),
            (20_000, Some(20_000)),
            (34_567, Some(30_000)),
            (u32::MAX, Some((u32::MAX / 10_000) * 10_000)),
        ];
        for (count, expected) in cases {
            assert_eq!(reminder_step_for_count(count), expected, "count={count}");
        }
    }

    #[test]
    fn keyboard_reminder_step_enforces_signed_in_disabled_damaged_and_shown_bounds() {
        let dir = TestDir::new("rules");
        let root = dir.path();

        // Missing file defaults to unsigned 0/0/0; live_habits alone can trigger.
        assert_eq!(keyboard_reminder_step(root, 499), None);
        assert_eq!(keyboard_reminder_step(root, 500), Some(500));

        // Combines live_habits + words and respects max(shownKeyboard, shownApp).
        update_memory_notice(root, false, Some(180), Some(0)).unwrap();
        assert_eq!(keyboard_reminder_step(root, 319), None);
        assert_eq!(keyboard_reminder_step(root, 320), Some(500));

        update_memory_notice(root, false, Some(180), Some(500)).unwrap();
        assert_eq!(keyboard_reminder_step(root, 800), None);
        assert_eq!(keyboard_reminder_step(root, 1_820), Some(2_000));

        // Signed in -> None.
        update_memory_notice(root, true, Some(5_000), Some(0)).unwrap();
        assert_eq!(keyboard_reminder_step(root, 5_000), None);

        // Signed out again, then memory switched off -> None.
        update_memory_notice(root, false, Some(5_000), Some(0)).unwrap();
        assert_eq!(keyboard_reminder_step(root, 0), Some(5_000));
        crate::InputHabitsSettings::write_enabled(root, false).unwrap();
        assert_eq!(keyboard_reminder_step(root, 5_000), None);
        crate::InputHabitsSettings::write_enabled(root, true).unwrap();
        assert_eq!(keyboard_reminder_step(root, 0), Some(5_000));

        // Damaged JSON -> None on read, false on write (file untouched).
        fs::write(root.join(MEMORY_NOTICE_FILE), b"{broken").unwrap();
        assert_eq!(keyboard_reminder_step(root, 10_000), None);
        assert!(!mark_keyboard_reminder_shown(root, 500));
        assert_eq!(fs::read(root.join(MEMORY_NOTICE_FILE)).unwrap(), b"{broken");

        // Non-object JSON or wrong signedIn type -> None.
        fs::write(root.join(MEMORY_NOTICE_FILE), b"[]").unwrap();
        assert_eq!(keyboard_reminder_step(root, 10_000), None);
        fs::write(
            root.join(MEMORY_NOTICE_FILE),
            br#"{"signedIn":"yes","words":500}"#,
        )
        .unwrap();
        assert_eq!(keyboard_reminder_step(root, 500), None);
    }

    #[test]
    fn mark_shown_preserves_unknown_fields_stays_monotonic_and_releases_lock() {
        let dir = TestDir::new("unknown");
        let root = dir.path();
        let file = root.join(MEMORY_NOTICE_FILE);
        fs::write(
            &file,
            br#"{"signedIn":false,"words":321,"shownKeyboard":0,"shownApp":500,"futureFlag":"keep-me","nested":{"k":7}}"#,
        )
        .unwrap();

        assert!(mark_keyboard_reminder_shown(root, 2_000));

        // Lock must not be held after mark_keyboard_reminder_shown returns (iOS 0xdead10cc).
        let probe = OpenOptions::new()
            .read(true)
            .write(true)
            .open(root.join(MEMORY_NOTICE_LOCK_FILE))
            .unwrap();
        crate::lock_file(&probe, false).expect("lock must be released immediately after write");
        drop(probe);

        let parsed: Value = serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
        assert_eq!(parsed["signedIn"], false);
        assert_eq!(parsed["words"], 321);
        assert_eq!(parsed["shownApp"], 500);
        assert_eq!(parsed["shownKeyboard"], 2_000);
        assert_eq!(parsed["futureFlag"], "keep-me");
        assert_eq!(parsed["nested"]["k"], 7);

        // Monotonic: lower step must not downgrade shownKeyboard.
        assert!(mark_keyboard_reminder_shown(root, 500));
        let parsed2: Value = serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
        assert_eq!(parsed2["shownKeyboard"], 2_000);
        assert_eq!(keyboard_reminder_step(root, 2_000), None);
        assert_eq!(keyboard_reminder_step(root, 4_679), Some(5_000));
    }

    #[cfg(unix)]
    #[test]
    fn read_only_folder_returns_none_and_false_without_probe_files() {
        use std::os::unix::fs::PermissionsExt;

        let dir = TestDir::new("readonly");
        let root = dir.path();
        fs::write(
            root.join(MEMORY_NOTICE_FILE),
            br#"{"signedIn":false,"words":1000,"shownKeyboard":0,"shownApp":0}"#,
        )
        .unwrap();

        fs::set_permissions(root, fs::Permissions::from_mode(0o500)).unwrap();
        assert_eq!(keyboard_reminder_step(root, 500), None);
        assert!(!mark_keyboard_reminder_shown(root, 500));

        // Even if the lock file was already created before the folder became read-only,
        // read-only folder still returns None.
        fs::set_permissions(root, fs::Permissions::from_mode(0o700)).unwrap();
        assert_eq!(keyboard_reminder_step(root, 500), Some(500));
        fs::set_permissions(root, fs::Permissions::from_mode(0o500)).unwrap();
        assert_eq!(keyboard_reminder_step(root, 500), None);
        assert!(!mark_keyboard_reminder_shown(root, 500));

        // No probe files left behind.
        fs::set_permissions(root, fs::Permissions::from_mode(0o700)).unwrap();
        let names: Vec<String> = fs::read_dir(root)
            .unwrap()
            .filter_map(|e| e.ok()?.file_name().into_string().ok())
            .collect();
        assert!(
            !names.iter().any(|n| n.contains("probe")),
            "unexpected probe files: {names:?}"
        );
    }

    #[test]
    fn two_processes_mark_and_update_concurrently() {
        const CHILD_ENV: &str = "KEYTAO_MEMORY_NOTICE_RACE_CHILD_DIR";
        const ITERATIONS: u32 = 80;

        if let Ok(child_dir) = std::env::var(CHILD_ENV) {
            let root = PathBuf::from(child_dir);
            for i in 1..=ITERATIONS {
                let step = if i >= 50 { 2_000 } else { 500 };
                assert!(
                    mark_keyboard_reminder_shown(&root, step),
                    "child mark failed at {i}"
                );
            }
            return;
        }

        let dir = TestDir::new("two-proc");
        let root = dir.path();
        let file = root.join(MEMORY_NOTICE_FILE);
        fs::write(
            &file,
            br#"{"signedIn":false,"words":100,"shownKeyboard":0,"shownApp":0,"extraKey":"preserve-me"}"#,
        )
        .unwrap();

        let exe = std::env::current_exe().expect("current_exe");
        let mut child = Command::new(exe)
            .args([
                "--exact",
                "memory_notice::tests::two_processes_mark_and_update_concurrently",
                "--nocapture",
            ])
            .env(CHILD_ENV, root)
            .spawn()
            .expect("spawn child process");

        for i in 1..=ITERATIONS {
            let shown_app = if i >= 40 { Some(500) } else { Some(0) };
            update_memory_notice(root, false, Some(100 + i), shown_app)
                .expect("parent update_memory_notice failed");
            // Also contend with keyboard marks from parent to test same-step races.
            assert!(mark_keyboard_reminder_shown(root, 500));
        }

        let status = child.wait().expect("wait child");
        assert!(status.success(), "child process failed: {status}");

        let final_json: Value = serde_json::from_slice(&fs::read(&file).unwrap()).unwrap();
        assert_eq!(final_json["extraKey"], "preserve-me");
        assert_eq!(final_json["signedIn"], false);
        assert_eq!(final_json["words"], 100 + ITERATIONS);
        assert_eq!(final_json["shownApp"], 500);
        assert_eq!(final_json["shownKeyboard"], 2_000);

        let leftover_tmp: Vec<String> = fs::read_dir(root)
            .unwrap()
            .filter_map(|e| e.ok()?.file_name().into_string().ok())
            .filter(|n| n.ends_with(".tmp"))
            .collect();
        assert!(
            leftover_tmp.is_empty(),
            "leftover tmp files: {leftover_tmp:?}"
        );
    }

    #[test]
    fn update_memory_notice_skips_write_when_unchanged() {
        let dir = TestDir::new("skip-write");
        let root = dir.path();
        let path = root.join(MEMORY_NOTICE_FILE);

        assert_eq!(
            update_memory_notice(root, true, Some(42), Some(0)).unwrap(),
            0
        );
        let past =
            std::time::SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(1_700_000_000);
        fs::OpenOptions::new()
            .write(true)
            .open(&path)
            .unwrap()
            .set_modified(past)
            .unwrap();
        let mtime_before = fs::metadata(&path).unwrap().modified().unwrap();
        #[cfg(unix)]
        let ino_before = {
            use std::os::unix::fs::MetadataExt;
            fs::metadata(&path).unwrap().ino()
        };

        assert_eq!(update_memory_notice(root, true, Some(42), None).unwrap(), 0);
        assert_eq!(
            fs::metadata(&path).unwrap().modified().unwrap(),
            mtime_before
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            assert_eq!(fs::metadata(&path).unwrap().ino(), ino_before);
        }

        // Changing a value does write the updated file.
        assert_eq!(update_memory_notice(root, true, Some(43), None).unwrap(), 0);
        let v: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        assert_eq!(v["words"], 43);
    }
}
