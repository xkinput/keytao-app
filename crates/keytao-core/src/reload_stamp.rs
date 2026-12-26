use super::*;
use std::path::{Path, PathBuf};

// ── Reload stamp ─────────────────────────────────────────────────────────────

/// Name of the reload signal the app writes into the user data directory.
pub const RELOAD_STAMP_FILE_NAME: &str = "keytao-ime.reload";

/// The single implementation of the reload signal: path, write format and
/// change detection. Frontends must not invent their own signature, otherwise
/// the same deployment reloads on some platforms and not on others.
///
/// The signature detects both rewrites and publication of a migration marker.
pub struct ReloadStamp;

/// The package manifest has been published but its reload stamp is still pending.
pub const PACKAGE_SWITCH_PENDING: &str = "Rime package switch is pending";

impl ReloadStamp {
    pub fn path(user_data_dir: &Path) -> PathBuf {
        user_data_dir.join(RELOAD_STAMP_FILE_NAME)
    }

    pub fn default_path() -> Option<PathBuf> {
        default_user_data_dir().map(|dir| Self::path(&dir))
    }

    /// Request a reload from every running frontend watching `user_data_dir`.
    pub fn write(user_data_dir: &Path) -> Result<PathBuf, String> {
        if !RuntimeDirs::needs_migration(user_data_dir) {
            if let Some(key) = RuntimeDirs::active_package_key(user_data_dir) {
                return Self::write_package(user_data_dir, &key);
            }
        }
        std::fs::create_dir_all(user_data_dir)
            .map_err(|error| format!("failed to create {}: {error}", user_data_dir.display()))?;
        let stamp = Self::path(user_data_dir);
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0);
        std::fs::write(&stamp, format!("{now}\n"))
            .map_err(|error| format!("failed to write {}: {error}", stamp.display()))?;
        Ok(stamp)
    }

    pub fn write_package(control_root: &Path, key: &str) -> Result<PathBuf, String> {
        RuntimeDirs::isolated_user_data_dir(control_root, key).ok_or("invalid package key")?;
        let stamp = Self::path(control_root);
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0);
        write_file_atomic(&stamp, format!("package:{key}:{now}\n").as_bytes())
            .map_err(|error| format!("failed to write {}: {error}", stamp.display()))?;
        Ok(stamp)
    }

    pub fn package_key(path: &Path) -> Option<String> {
        let stamp = std::fs::read_to_string(path).ok()?;
        let (key, time) = stamp.trim_end().strip_prefix("package:")?.split_once(':')?;
        time.parse::<u128>().ok()?;
        Some(key.to_owned())
    }

    pub fn write_schema(user_data_dir: &Path) -> Result<PathBuf, String> {
        let dirs = RuntimeDirs::resolve(user_data_dir, user_data_dir)?;
        let request = schema_switch_request::read_at(&dirs.user_data_dir)?;
        if request.schema_id.is_none() && request.options.is_empty() {
            return Err("no schema switch request".into());
        }
        let stamp = Self::path(user_data_dir);
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0);
        write_file_atomic(
            &stamp,
            format!("schema:{}:{now}\n", request.generation).as_bytes(),
        )
        .map_err(|error| format!("failed to write {}: {error}", stamp.display()))?;
        Ok(stamp)
    }

    pub fn write_default() -> Result<PathBuf, String> {
        let dir = default_user_data_dir().ok_or("cannot determine keytao data directory")?;
        Self::write(&dir)
    }

    /// `None` when no stamp has been written yet.
    pub fn current_signature(user_data_dir: &Path) -> Option<String> {
        Self::signature_at(&Self::path(user_data_dir))
    }

    pub fn signature_at(path: &Path) -> Option<String> {
        // A migration publishes its stamp before committing the marker.
        // Observe both so even a reader that sees the early stamp reloads again.
        let migrated = path.parent().is_some_and(RuntimeDirs::migration_complete);
        let metadata = std::fs::metadata(path).ok()?;
        if !metadata.is_file() {
            return None;
        }
        let modified = metadata
            .modified()
            .ok()
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0);
        let content_hash = std::fs::read(path)
            .map(|bytes| fnv1a64(&bytes))
            .unwrap_or(0);
        Some(Self::format_signature(
            metadata.len(),
            modified,
            content_hash,
            migrated,
        ))
    }

    pub(crate) fn format_signature(
        len: u64,
        modified: u128,
        content_hash: u64,
        migrated: bool,
    ) -> String {
        let migration = if migrated { ":migrated" } else { "" };
        format!("{len}:{modified}:{content_hash:016x}{migration}")
    }
}

/// Peek/commit view of the reload signal. A failed reload leaves its request
/// pending; committing the loaded signature also preserves newer requests.
pub struct ReloadStampGate {
    path: PathBuf,
    loaded_signature: Option<String>,
}

impl ReloadStampGate {
    /// Seed with the deployment the frontend just loaded at startup.
    pub fn new(user_data_dir: &Path) -> Self {
        let path = ReloadStamp::path(user_data_dir);
        let loaded_signature = ReloadStamp::signature_at(&path);
        Self {
            path,
            loaded_signature,
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// A missing stamp is not a reload request, so an uninstalled or not yet
    /// deployed app never triggers one. Peeking does not consume a request.
    pub fn pending(&self) -> Option<String> {
        let current = ReloadStamp::signature_at(&self.path)?;
        (self.loaded_signature.as_deref() != Some(current.as_str())).then_some(current)
    }

    /// Record exactly the signature a successful reload loaded.
    pub fn commit(&mut self, signature: String) {
        self.loaded_signature = Some(signature);
    }
}

pub(crate) fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in bytes {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn reload_stamp_signature_tracks_rewrites() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-reload-stamp-test-{suffix}"));
        std::fs::create_dir_all(&dir).unwrap();

        assert_eq!(ReloadStamp::path(&dir), dir.join(RELOAD_STAMP_FILE_NAME));
        assert!(
            ReloadStamp::current_signature(&dir).is_none(),
            "a missing stamp has no signature"
        );

        let mut gate = ReloadStampGate::new(&dir);
        assert_eq!(gate.path(), ReloadStamp::path(&dir));
        assert_eq!(gate.pending(), None, "a missing stamp is not a request");

        let stamp = ReloadStamp::write(&dir).unwrap();
        assert_eq!(stamp, ReloadStamp::path(&dir));
        gate.commit(gate.pending().expect("the first stamp is a request"));
        assert_eq!(gate.pending(), None, "a loaded stamp fires once");

        // Same length and same mtime resolution: only the content hash differs.
        let signature_before = ReloadStamp::current_signature(&dir).unwrap();
        std::fs::write(&stamp, "0123456789\n").unwrap();
        let signature_after = ReloadStamp::current_signature(&dir).unwrap();
        assert_ne!(signature_before, signature_after);
        assert!(gate.pending().is_some(), "a rewritten stamp is a request");

        std::fs::remove_file(&stamp).unwrap();
        assert_eq!(gate.pending(), None, "a removed stamp is not a request");

        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn reload_stamp_failed_reload_keeps_request_pending() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-reload-stamp-retry-{suffix}"));
        let mut gate = ReloadStampGate::new(&dir);
        ReloadStamp::write(&dir).unwrap();

        let requested = gate.pending().expect("the first stamp is a request");
        assert_eq!(
            gate.pending().as_deref(),
            Some(requested.as_str()),
            "a failed reload must leave the request pending",
        );
        gate.commit(requested);
        assert_eq!(gate.pending(), None, "a loaded stamp fires once");

        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn reload_stamp_commit_preserves_a_newer_request() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-reload-stamp-overlap-{suffix}"));
        ReloadStamp::write(&dir).unwrap();
        let mut gate = ReloadStampGate::new(&dir);
        assert_eq!(gate.pending(), None, "startup adopts the loaded deployment");

        let stamp = ReloadStamp::path(&dir);
        std::fs::write(&stamp, "next deployment\n").unwrap();
        let requested = gate.pending().expect("a rewrite is a request");
        std::fs::write(&stamp, "newer deployment\n").unwrap();
        gate.commit(requested.clone());
        let newer = gate.pending().expect("a newer request must remain pending");
        assert_ne!(requested, newer);
        gate.commit(newer);
        assert_eq!(gate.pending(), None);

        std::fs::remove_dir_all(dir).ok();
    }
}
