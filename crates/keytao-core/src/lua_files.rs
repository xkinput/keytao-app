use super::*;
use crate::runtime_log::Level;
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};

fn extract_lua_require(line: &str) -> Option<String> {
    let pos = line.find("require")?;
    let after = line[pos + 7..].trim_start();
    if !after.starts_with('(') {
        return None;
    }
    let after = after[1..].trim_start();
    let quote = after.chars().next()?;
    if quote != '"' && quote != '\'' {
        return None;
    }
    let content = &after[1..];
    let end = content.find(quote)?;
    Some(content[..end].to_string())
}

fn parse_rime_lua_require_bindings(content: &str) -> HashMap<String, String> {
    let mut bindings = HashMap::new();
    let mut in_block_comment = false;
    for line in content.lines() {
        let trimmed = line.trim();
        if in_block_comment {
            if trimmed.contains("--]]") {
                in_block_comment = false;
            }
            continue;
        }
        if trimmed.starts_with("--[[") {
            in_block_comment = true;
            continue;
        }
        if trimmed.is_empty() || trimmed.starts_with("--") {
            continue;
        }

        let Some((name, _)) = trimmed.split_once('=') else {
            continue;
        };
        let name = name.trim();
        if name.is_empty()
            || !name
                .chars()
                .all(|character| character.is_ascii_alphanumeric() || character == '_')
        {
            continue;
        }
        if let Some(module) = extract_lua_require(trimmed) {
            bindings.insert(name.to_string(), module);
        }
    }
    bindings
}

fn rewrite_lua_component_autoloads(
    schema_content: &str,
    bindings: &HashMap<String, String>,
) -> Option<String> {
    let mut ordered_bindings: Vec<_> = bindings.iter().collect();
    ordered_bindings.sort_by(|(left, _), (right, _)| {
        right.len().cmp(&left.len()).then_with(|| left.cmp(right))
    });

    let mut changed = false;
    let mut output = String::with_capacity(schema_content.len());
    for line in schema_content.split_inclusive('\n') {
        let mut rewritten = line.to_string();
        for component in [
            "lua_processor",
            "lua_translator",
            "lua_filter",
            "lua_segmentor",
        ] {
            for (name, module) in &ordered_bindings {
                let old = format!("{component}@{name}");
                let replacement = format!("{component}@*{module}");
                let mut search_from = 0;
                while let Some(relative) = rewritten[search_from..].find(&old) {
                    let start = search_from + relative;
                    let end = start + old.len();
                    let has_boundary = rewritten[end..].chars().next().is_none_or(|character| {
                        !character.is_ascii_alphanumeric() && character != '_'
                    });
                    if has_boundary {
                        rewritten.replace_range(start..end, &replacement);
                        search_from = start + replacement.len();
                    } else {
                        search_from = end;
                    }
                }
            }
        }
        changed |= rewritten != line;
        output.push_str(&rewritten);
    }

    changed.then_some(output)
}

fn patch_keydo_helpers(content: &str) -> Option<String> {
    const VULNERABLE: &str = "    local target_key = string.char(key_event.keycode) -- 当前按键对应字符\n\n    -- 若无目标键位，则交由其它函数进行判断\n    if not key then\n        return true\n    end";
    const PATCHED: &str = "    -- A wildcard match does not need a printable character conversion.\n    if not key then\n        return true\n    end\n\n    local keycode = key_event.keycode\n    if type(keycode) ~= \"number\" or keycode < 0x20 or keycode >= 0x7f then\n        return false\n    end\n    local target_key = string.char(keycode) -- 当前按键对应字符";

    content
        .contains("local function is_key(key, key_event)")
        .then(|| content.replace(VULNERABLE, PATCHED))
        .filter(|patched| patched != content)
}

/// Source adjustments required by Windows hosts that keep a Lua VM alive.
pub struct WindowsLuaCompatibility {
    bindings: HashMap<String, String>,
}

impl WindowsLuaCompatibility {
    pub fn new(entry: &str) -> Self {
        Self {
            bindings: parse_rime_lua_require_bindings(entry),
        }
    }

    pub fn patch_source(&self, path: &str, content: &[u8]) -> Option<String> {
        if self.bindings.is_empty() {
            return None;
        }
        if path.eq_ignore_ascii_case("lua/helpers.lua") {
            patch_keydo_helpers(std::str::from_utf8(content).ok()?)
        } else if path.ends_with(".schema.yaml") && !path.contains('/') {
            rewrite_lua_component_autoloads(std::str::from_utf8(content).ok()?, &self.bindings)
        } else {
            None
        }
    }
}

/// Convert package-global Lua components to librime-lua's lazy module form.
///
/// Windows loads a TSF DLL into long-lived host processes such as Explorer.
/// Replacing `rime.lua` on disk does not update the Lua VM in those processes,
/// so a newly installed scheme must not depend on new global variables there.
pub fn patch_windows_lua_compatibility(user_data_dir: &Path) -> Result<Vec<String>, String> {
    let dirs = RuntimeDirs::resolve(user_data_dir, user_data_dir)?;
    let rime_lua_path = dirs.user_data_dir.join("rime.lua");
    let rime_lua = match std::fs::read_to_string(&rime_lua_path) {
        Ok(content) => content,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(format!("read {}: {error}", rime_lua_path.display())),
    };
    let compatibility = WindowsLuaCompatibility::new(&rime_lua);
    if compatibility.bindings.is_empty() {
        return Ok(Vec::new());
    }

    let mut changed = Vec::new();
    let entries = std::fs::read_dir(user_data_dir)
        .map_err(|error| format!("read {}: {error}", user_data_dir.display()))?;
    for entry in entries.filter_map(Result::ok) {
        let path = entry.path();
        let Some(file_name) = path.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        if !path.is_file() || !file_name.ends_with(".schema.yaml") {
            continue;
        }
        let content = std::fs::read_to_string(&path)
            .map_err(|error| format!("read {}: {error}", path.display()))?;
        let Some(patched) = compatibility.patch_source(file_name, content.as_bytes()) else {
            continue;
        };
        // A deployment stage can share this file with the live package via a hard link.
        write_file_atomic(&path, patched.as_bytes())
            .map_err(|error| format!("write {}: {error}", path.display()))?;
        changed.push(file_name.to_string());

        let compiled_path = dirs.staging_dir.join(file_name);
        match std::fs::read_to_string(&compiled_path) {
            Ok(compiled) => {
                if let Some(patched) = compatibility.patch_source(file_name, compiled.as_bytes()) {
                    write_file_atomic(&compiled_path, patched.as_bytes())
                        .map_err(|error| format!("write {}: {error}", compiled_path.display()))?;
                    changed.push(format!("build/{file_name}"));
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(format!("read {}: {error}", compiled_path.display())),
        }
    }

    let helpers_path = user_data_dir.join("lua").join("helpers.lua");
    if let Ok(content) = std::fs::read_to_string(&helpers_path) {
        if let Some(patched) = compatibility.patch_source("lua/helpers.lua", content.as_bytes()) {
            write_file_atomic(&helpers_path, patched.as_bytes())
                .map_err(|error| format!("write {}: {error}", helpers_path.display()))?;
            changed.push("lua/helpers.lua".to_string());
        }
    }

    changed.sort();
    Ok(changed)
}

/// Add-ons use built-in components or lazy Lua modules, without root rime.lua lines.
pub fn installed_addon_rime_lua_lines(_user_data_dir: &Path) -> &'static [&'static str] {
    &[]
}

/// Restore the active package snapshot before any platform starts deployment.
pub fn regenerate_active_rime_lua(user_data_dir: &Path) -> Result<(), String> {
    rime_lua::regenerate(user_data_dir)
}

/// Prepare an isolated package stage before its selected schema has been built.
pub fn regenerate_active_rime_lua_for_schema(
    user_data_dir: &Path,
    schema_id: &str,
) -> Result<(), String> {
    rime_lua::select(user_data_dir, schema_id).map(|_| ())
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) fn defer_rime_lua_reload(root: &Path, error: &str) {
    rime_lua::RELOAD_PENDING.store(true, Ordering::Release);
    *lock_ignore_poison(&PROCESS_RIME.lua_retry_after) =
        Some((root.to_path_buf(), Instant::now() + Duration::from_secs(1)));
    crate::rt_log!(Level::Info, "error", "schema_lua_reload", msg = error);
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) fn regenerate_rime_lua_for_ime(root: &Path) -> bool {
    match regenerate_active_rime_lua(root) {
        Ok(()) => {
            *lock_ignore_poison(&PROCESS_RIME.lua_retry_after) = None;
            true
        }
        Err(error) => {
            defer_rime_lua_reload(root, &error);
            false
        }
    }
}

pub(crate) fn regenerate_legacy_rime_lua(user_data_dir: &Path) -> Result<(), String> {
    let manifest_path = user_data_dir.join(ACTIVE_SCHEME_MANIFEST);
    let rime_lua_path = RuntimeDirs::resolve(user_data_dir, user_data_dir)?
        .user_data_dir
        .join("rime.lua");
    for path in [&manifest_path, &rime_lua_path] {
        match std::fs::symlink_metadata(path) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                return Err(format!("refuse symbolic link: {}", path.display()));
            }
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(format!("inspect {}: {error}", path.display())),
        }
    }
    let bytes = match std::fs::read(&manifest_path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(format!("read {}: {error}", manifest_path.display())),
    };
    let manifest: serde_json::Value = serde_json::from_slice(&bytes)
        .map_err(|error| format!("parse {}: {error}", manifest_path.display()))?;
    let Some(package_content) = manifest.get("rime_lua") else {
        return Ok(());
    };
    let root = user_data_dir
        .canonicalize()
        .map_err(|error| format!("resolve {}: {error}", user_data_dir.display()))?;
    if manifest["root"].as_str().map(Path::new) != Some(root.as_path()) {
        return Err(format!(
            "active scheme root does not match {}",
            root.display()
        ));
    }
    let package_content = match package_content {
        serde_json::Value::String(content) => Some(content.as_str()),
        serde_json::Value::Null => None,
        _ => return Err("active scheme rime_lua must be a string or null".into()),
    };
    let generated = generate_rime_lua_content(
        package_content,
        installed_addon_rime_lua_lines(user_data_dir),
    );
    preserve_rime_lua_user_edits(user_data_dir, generated.as_deref())?;
    match generated {
        Some(content) => write_file_atomic(&rime_lua_path, content.as_bytes())
            .map_err(|error| format!("write {}: {error}", rime_lua_path.display())),
        None => match std::fs::remove_file(&rime_lua_path) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(format!("remove {}: {error}", rime_lua_path.display())),
        },
    }
}

/// Keep manual entry-point changes once before restoring the active package snapshot.
pub fn preserve_rime_lua_user_edits(
    user_data_dir: &Path,
    expected: Option<&str>,
) -> Result<Option<std::path::PathBuf>, String> {
    let source = RuntimeDirs::resolve(user_data_dir, user_data_dir)?
        .user_data_dir
        .join("rime.lua");
    match std::fs::symlink_metadata(&source) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            return Err(format!("refuse symbolic link: {}", source.display()));
        }
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error.to_string()),
    }
    let current = match std::fs::read(source) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(format!("read rime.lua: {error}")),
    };
    if current.is_empty() || expected.is_some_and(|value| value.as_bytes() == current) {
        return Ok(None);
    }
    for index in 0.. {
        let path = user_data_dir.join(format!(".keytao-rime-user-{index}.lua"));
        match std::fs::symlink_metadata(&path) {
            Ok(meta) if meta.is_file() => {
                if std::fs::read(&path).map_err(|error| error.to_string())? == current {
                    return Ok(None);
                }
            }
            Ok(_) => continue,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                use std::io::Write;
                let mut file = std::fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&path)
                    .map_err(|error| error.to_string())?;
                file.write_all(&current)
                    .and_then(|_| file.sync_all())
                    .map_err(|error| error.to_string())?;
                eprintln!("Preserved manual rime.lua changes: {}", path.display());
                return Ok(Some(path));
            }
            Err(error) => return Err(error.to_string()),
        }
    }
    unreachable!()
}

/// Regenerate the active package's Lua entry point with explicit add-on registrations.
/// Add-on lines must be single-line assignments to global identifiers.
pub fn generate_rime_lua_content(
    package_content: Option<&str>,
    addon_lines: &[&str],
) -> Option<String> {
    if addon_lines.is_empty() {
        return package_content
            .filter(|content| !content.is_empty())
            .map(str::to_owned);
    }

    fn global_names(line: &str) -> Vec<&str> {
        let names = if let Some(function) = line
            .strip_prefix("function")
            .filter(|rest| rest.starts_with(char::is_whitespace))
        {
            function.split_once('(').map(|(name, _)| name)
        } else {
            line.split_once('=').map(|(names, _)| names)
        };
        names
            .into_iter()
            .flat_map(|names| names.split(','))
            .map(str::trim)
            .filter(|name| {
                name.chars()
                    .next()
                    .is_some_and(|first| first.is_ascii_alphabetic() || first == '_')
                    && name
                        .chars()
                        .all(|character| character.is_ascii_alphanumeric() || character == '_')
            })
            .collect()
    }

    let package_content = package_content.unwrap_or_default();
    let mut content = package_content.to_string();
    let mut scheme_globals = HashSet::new();
    let mut seen_lines = HashSet::new();
    let mut in_block_comment = false;
    for line in package_content.lines().map(str::trim) {
        if in_block_comment {
            in_block_comment = !line.contains("]]");
            continue;
        }
        if let Some(comment) = line.strip_prefix("--[[") {
            in_block_comment = !comment.contains("]]");
            continue;
        }
        if line.is_empty() || line.starts_with("--") {
            continue;
        }
        scheme_globals.extend(global_names(line));
        seen_lines.insert(line);
    }

    for line in addon_lines.iter().map(|line| line.trim()) {
        let bindings = global_names(line);
        if bindings.is_empty()
            || bindings.iter().any(|name| scheme_globals.contains(name))
            || !seen_lines.insert(line)
        {
            continue;
        }
        if !content.is_empty() && !content.ends_with('\n') {
            content.push('\n');
        }
        content.push_str(line);
        content.push('\n');
    }
    (!content.is_empty()).then_some(content)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn parse_rime_lua_require_bindings_skips_comments() {
        let content = "--[[\nfoo = require(\"bar\")\n--]]\n-- baz = require(\"baz\")\nreal = require(\"real\")\n";
        assert_eq!(
            parse_rime_lua_require_bindings(content),
            [("real".to_string(), "real".to_string())].into()
        );
    }

    #[test]
    fn generate_rime_lua_preserves_package_verbatim() {
        let package = "-- Package settings\r\ncollectgarbage('setpause', 150)\r\ncollectgarbage('setstepmul', 200)";
        assert_eq!(
            generate_rime_lua_content(Some(package), &[]).as_deref(),
            Some(package)
        );
        assert_eq!(generate_rime_lua_content(None, &[]), None);
        assert_eq!(generate_rime_lua_content(Some(""), &[]), None);
    }

    #[test]
    fn generate_rime_lua_appends_each_addon_registration_once() {
        let package = "scheme = require('scheme')";
        let addon = "addon = require('addon')";
        let generated = generate_rime_lua_content(
            Some(package),
            &[addon, "  addon = require('addon')  ", package],
        )
        .unwrap();
        assert_eq!(generated, format!("{package}\n{addon}\n"));
        assert_eq!(
            generate_rime_lua_content(None, &[addon]).unwrap(),
            format!("{addon}\n")
        );
        assert_eq!(
            generate_rime_lua_content(Some(&generated), &[addon]).unwrap(),
            generated,
        );
    }

    #[test]
    fn generate_rime_lua_keeps_scheme_globals_over_addons() {
        let package = concat!(
            "number_translator = require('xnumber')\n",
            "flag = true\n",
            "first, second = 1, 2\n",
            "function translator(input, seg)\nend\n",
        );
        let addon_lines = [
            "number_translator = require('translators.xnumber')",
            "flag = false",
            "second = require('addon')",
            "translator = require('addon')",
            "addon = require('addon')",
        ];
        assert_eq!(
            generate_rime_lua_content(Some(package), &addon_lines).unwrap(),
            format!("{package}addon = require('addon')\n"),
        );
    }

    #[test]
    fn generate_rime_lua_ignores_commented_scheme_bindings() {
        let package = "--[[\naddon = false\n]]\n-- addon = false\n";
        let addon = "addon = require('addon')";
        assert_eq!(
            generate_rime_lua_content(Some(package), &[addon]).unwrap(),
            format!("{package}{addon}\n"),
        );
    }

    #[test]
    fn deployment_regenerates_active_rime_lua_idempotently() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-active-lua-{suffix}"));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("rime.lua");
        let manifest_path = dir.join(super::ACTIVE_SCHEME_MANIFEST);
        let package = "number_translator = require('xnumber')\ncollectgarbage('setpause', 150)";
        let mut manifest = serde_json::json!({
            "root": dir.canonicalize().unwrap(), "rime_lua": package,
        });
        std::fs::write(
            &path,
            "number_translator = require('translators.xnumber')\n",
        )
        .unwrap();
        std::fs::write(&manifest_path, manifest.to_string()).unwrap();
        for _ in 0..2 {
            super::begin_deployment(&dir).unwrap();
            assert_eq!(std::fs::read_to_string(&path).unwrap(), package);
        }
        manifest["rime_lua"] = serde_json::Value::Null;
        std::fs::write(&manifest_path, manifest.to_string()).unwrap();
        for _ in 0..2 {
            super::begin_deployment(&dir).unwrap();
            assert!(!path.exists());
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn deployment_keeps_legacy_lua_without_snapshot() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-legacy-active-lua-{suffix}"));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("rime.lua");
        let manifest_path = dir.join(super::ACTIVE_SCHEME_MANIFEST);
        let existing = "existing = true\r\n";
        let manifest = serde_json::json!({
            "root": dir.canonicalize().unwrap(), "scheme_key": "keytao", "manifest": {},
        })
        .to_string();
        std::fs::write(&path, existing).unwrap();
        std::fs::write(&manifest_path, &manifest).unwrap();
        for _ in 0..2 {
            super::begin_deployment(&dir).unwrap();
            assert_eq!(std::fs::read_to_string(&path).unwrap(), existing);
            assert_eq!(std::fs::read_to_string(&manifest_path).unwrap(), manifest);
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn lua_user_edits_are_preserved_once_while_package_changes() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-lua-user-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let user = "require('old-package')\nmanual = true\r\n";
        std::fs::write(dir.join("rime.lua"), user).unwrap();
        let preserved = super::preserve_rime_lua_user_edits(&dir, Some("require('old-package')\n"))
            .unwrap()
            .unwrap();
        assert_eq!(std::fs::read_to_string(&preserved).unwrap(), user);
        assert!(
            super::preserve_rime_lua_user_edits(&dir, Some("require('old-package')\n"))
                .unwrap()
                .is_none()
        );
        let manifest = serde_json::json!({"root": dir.canonicalize().unwrap(),
            "rime_lua": "require('new-package')\n"});
        std::fs::write(
            dir.join(super::ACTIVE_SCHEME_MANIFEST),
            manifest.to_string(),
        )
        .unwrap();
        super::regenerate_active_rime_lua(&dir).unwrap();
        assert_eq!(
            std::fs::read_to_string(dir.join("rime.lua")).unwrap(),
            "require('new-package')\n"
        );
        assert_eq!(std::fs::read_to_string(preserved).unwrap(), user);
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 3);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn deployment_keeps_lua_until_snapshot_is_valid() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-invalid-active-lua-{suffix}"));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("rime.lua");
        let manifest_path = dir.join(super::ACTIVE_SCHEME_MANIFEST);
        let existing = "existing = true\n";
        std::fs::write(&path, existing).unwrap();
        super::begin_deployment(&dir).unwrap();
        let deployed_marker = dir.join("build").join(super::DEPLOYED_FILE);
        std::fs::write(&deployed_marker, "previous deployment").unwrap();
        for manifest in [
            serde_json::json!({"root": dir.canonicalize().unwrap(), "rime_lua": 7}),
            serde_json::json!({"root": dir.join("other"), "rime_lua": "bad = true"}),
            serde_json::json!({"rime_lua": null}),
        ] {
            std::fs::write(&manifest_path, manifest.to_string()).unwrap();
            assert!(super::begin_deployment(&dir).is_err());
            assert_eq!(std::fs::read_to_string(&path).unwrap(), existing);
        }
        assert!(!deployed_marker.exists());
        std::fs::write(&manifest_path, "invalid json").unwrap();
        assert!(super::begin_deployment(&dir).is_err());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), existing);
        std::fs::remove_file(&manifest_path).unwrap();
        std::fs::create_dir(&manifest_path).unwrap();
        assert!(super::begin_deployment(&dir).is_err());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), existing);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn deployment_rejects_symlinked_active_lua_or_manifest() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-symlink-active-lua-{suffix}"));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("rime.lua");
        let target = dir.join("other.lua");
        let manifest_path = dir.join(super::ACTIVE_SCHEME_MANIFEST);
        let manifest = serde_json::json!({
            "root": dir.canonicalize().unwrap(), "rime_lua": "scheme = true\n",
        });
        std::fs::write(&manifest_path, manifest.to_string()).unwrap();
        std::fs::write(&target, "preserve = true\n").unwrap();
        std::os::unix::fs::symlink(&target, &path).unwrap();
        assert!(super::begin_deployment(&dir).is_err());
        assert_eq!(
            std::fs::read_to_string(&target).unwrap(),
            "preserve = true\n"
        );
        std::fs::remove_file(&path).unwrap();
        std::fs::remove_file(&manifest_path).unwrap();
        std::os::unix::fs::symlink(&target, &manifest_path).unwrap();
        assert!(super::begin_deployment(&dir).is_err());
        assert_eq!(
            std::fs::read_to_string(&target).unwrap(),
            "preserve = true\n"
        );
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn windows_lua_compatibility_replaces_staged_files_without_changing_hard_links() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-lua-compat-test-{suffix}"));
        std::fs::create_dir_all(dir.join("build")).unwrap();
        std::fs::create_dir_all(dir.join("lua")).unwrap();
        std::fs::write(
            dir.join("rime.lua"),
            concat!(
                "-- keydo_select_processor = require(\"ignored\")\n",
                "keydo_select_processor = require(\"keydo.processors.select\")\n",
                "keydo_date_time_translator = require('keydo.translators.date_time')\n",
                "keydo_cand_filter = require(\"keydo.filters.cand\")\n",
            ),
        )
        .unwrap();
        std::fs::write(
            dir.join("keydo.schema.yaml"),
            concat!(
                "engine:\n",
                "  processors:\n",
                "    - lua_processor@keydo_select_processor\n",
                "  translators:\n",
                "    - lua_translator@keydo_date_time_translator\n",
                "  filters:\n",
                "    - lua_filter@keydo_cand_filter\n",
            ),
        )
        .unwrap();
        std::fs::write(
            dir.join("build/keydo.schema.yaml"),
            concat!(
                "engine:\n",
                "  processors:\n",
                "    - lua_processor@keydo_select_processor\n",
                "  translators:\n",
                "    - lua_translator@keydo_date_time_translator\n",
                "  filters:\n",
                "    - lua_filter@keydo_cand_filter\n",
            ),
        )
        .unwrap();
        std::fs::write(
            dir.join("lua/helpers.lua"),
            concat!(
                "local function is_key(key, key_event)\n",
                "    local target_key = string.char(key_event.keycode) -- 当前按键对应字符\n\n",
                "    -- 若无目标键位，则交由其它函数进行判断\n",
                "    if not key then\n",
                "        return true\n",
                "    end\n",
                "    return target_key == key\n",
                "end\n",
            ),
        )
        .unwrap();

        let original_files = [
            "keydo.schema.yaml",
            "build/keydo.schema.yaml",
            "lua/helpers.lua",
        ]
        .map(|relative| {
            let path = dir.join(relative);
            let original = path.with_extension("original");
            std::fs::hard_link(&path, &original).unwrap();
            (original, std::fs::read(path).unwrap())
        });

        let changed = patch_windows_lua_compatibility(&dir).unwrap();
        assert_eq!(
            changed,
            vec![
                "build/keydo.schema.yaml",
                "keydo.schema.yaml",
                "lua/helpers.lua"
            ]
        );
        let schema = std::fs::read_to_string(dir.join("keydo.schema.yaml")).unwrap();
        assert!(schema.contains("lua_processor@*keydo.processors.select"));
        assert!(schema.contains("lua_translator@*keydo.translators.date_time"));
        assert!(schema.contains("lua_filter@*keydo.filters.cand"));
        let compiled = std::fs::read_to_string(dir.join("build/keydo.schema.yaml")).unwrap();
        assert!(compiled.contains("lua_processor@*keydo.processors.select"));
        assert!(compiled.contains("lua_translator@*keydo.translators.date_time"));
        assert!(compiled.contains("lua_filter@*keydo.filters.cand"));
        let helpers = std::fs::read_to_string(dir.join("lua/helpers.lua")).unwrap();
        assert!(helpers.contains("if not key then\n        return true"));
        assert!(helpers.contains("keycode >= 0x7f"));
        assert_eq!(
            patch_windows_lua_compatibility(&dir).unwrap(),
            Vec::<String>::new()
        );
        for (original, bytes) in original_files {
            assert_eq!(std::fs::read(original).unwrap(), bytes);
        }

        let _ = std::fs::remove_dir_all(dir);
    }
}
