use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    io::{self, Read},
    path::{Path, PathBuf},
    sync::{LazyLock, Mutex},
    time::SystemTime,
};

pub const SCHEMA_SWITCH_REQUEST_FILE: &str = ".keytao-schema-switches.json";
pub const SCHEMA_SWITCH_APPLIED_FILE: &str = ".keytao-schema-switches.applied";
const LIVE_SWITCHES_FILE: &str = ".keytao-live-switches.json";
const MAX_LIVE_SWITCH_BYTES: u64 = 128 * 1024;

#[derive(Serialize, Deserialize)]
struct LiveSwitches {
    staging_dir: PathBuf,
    generation: u64,
    state: crate::global_input::InputState,
}

pub(crate) fn live_state(
    root: &Path,
    dirs: &crate::RuntimeDirs,
    schema_id: &str,
    generation: u64,
) -> Option<crate::global_input::InputState> {
    let bytes = read_live_bytes(&root.join(LIVE_SWITCHES_FILE))?;
    let live: LiveSwitches = serde_json::from_slice(&bytes).ok()?;
    (live.staging_dir == dirs.staging_dir
        && live.state.schema_id == schema_id
        && live.generation == generation)
        .then_some(live.state)
}

fn read_live_bytes(path: &Path) -> Option<Vec<u8>> {
    let metadata = std::fs::symlink_metadata(path).ok()?;
    if !metadata.is_file() || metadata.len() > MAX_LIVE_SWITCH_BYTES {
        return None;
    }
    let mut bytes = Vec::new();
    std::fs::File::open(path)
        .ok()?
        .take(MAX_LIVE_SWITCH_BYTES + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    (bytes.len() as u64 <= MAX_LIVE_SWITCH_BYTES).then_some(bytes)
}

pub(crate) fn publish_live_state(
    root: &Path,
    dirs: &crate::RuntimeDirs,
    state: &crate::global_input::InputState,
) {
    if state.schema_id.is_empty() || state.is_switcher() {
        return;
    }
    let result = (|| -> Result<(), String> {
        let schema_root = &dirs.user_data_dir;
        let generation = read_at(schema_root)?.generation;
        if generation > crate::lock_ignore_poison(&PROCESS_SWITCH_STATE).applied(schema_root)? {
            return Ok(());
        }
        let data = serde_json::to_vec(&LiveSwitches {
            staging_dir: dirs.staging_dir.clone(),
            generation,
            state: state.clone(),
        })
        .map_err(|error| error.to_string())?;
        if data.len() as u64 > MAX_LIVE_SWITCH_BYTES {
            return Err("live schema switches exceed the state size limit".into());
        }
        let path = root.join(LIVE_SWITCHES_FILE);
        if read_live_bytes(&path).as_deref() != Some(data.as_slice()) {
            write_file_atomic(&path, &data).map_err(|error| error.to_string())?;
        }
        Ok(())
    })();
    if let Err(error) = result {
        crate::rt_log!(crate::Level::Info, "error", "publish_live_switches", msg = error);
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SchemaSwitchRequest {
    pub generation: u64,
    pub options: BTreeMap<String, bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub schema_id: Option<String>,
}

pub fn read_schema_switch_request(root: &Path) -> Result<SchemaSwitchRequest, String> {
    let dirs = crate::RuntimeDirs::resolve(root, root)?;
    read_at(&dirs.user_data_dir)
}

pub(crate) fn read_at(root: &Path) -> Result<SchemaSwitchRequest, String> {
    read_request(&root.join(SCHEMA_SWITCH_REQUEST_FILE))
}

fn read_request(path: &Path) -> Result<SchemaSwitchRequest, String> {
    match std::fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes)
            .map_err(|error| format!("read schema switch request: {error}")),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            Ok(SchemaSwitchRequest::default())
        }
        Err(error) => Err(format!("read schema switch request: {error}")),
    }
}

pub fn schema_switch_applied_generation(root: &Path) -> Result<u64, String> {
    match std::fs::read_to_string(root.join(SCHEMA_SWITCH_APPLIED_FILE)) {
        Ok(value) => value
            .trim()
            .parse()
            .map_err(|error| format!("read applied schema switch generation: {error}")),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(0),
        Err(error) => Err(format!("read applied schema switch generation: {error}")),
    }
}

#[derive(PartialEq, Eq)]
struct RequestMetadata {
    len: u64,
    modified: SystemTime,
    #[cfg(unix)]
    identity: (u64, u64),
    #[cfg(windows)]
    identity: (u64, [u8; 16]),
}

impl RequestMetadata {
    fn read(path: &Path) -> io::Result<Self> {
        #[cfg(windows)]
        let (metadata, identity) = {
            use std::os::windows::{fs::OpenOptionsExt, io::AsRawHandle};
            use windows::Win32::{
                Foundation::HANDLE,
                Storage::FileSystem::{
                    FileIdInfo, GetFileInformationByHandleEx, FILE_ID_INFO, FILE_READ_ATTRIBUTES,
                    FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE,
                },
            };

            let file = std::fs::OpenOptions::new()
                .access_mode(FILE_READ_ATTRIBUTES.0)
                .share_mode(FILE_SHARE_READ.0 | FILE_SHARE_WRITE.0 | FILE_SHARE_DELETE.0)
                .open(path)?;
            let metadata = file.metadata()?;
            let mut info = FILE_ID_INFO::default();
            unsafe {
                GetFileInformationByHandleEx(
                    HANDLE(file.as_raw_handle()),
                    FileIdInfo,
                    (&mut info as *mut FILE_ID_INFO).cast(),
                    std::mem::size_of::<FILE_ID_INFO>() as u32,
                )
            }
            .map_err(io::Error::other)?;
            (metadata, (info.VolumeSerialNumber, info.FileId.Identifier))
        };
        #[cfg(not(windows))]
        let metadata = std::fs::metadata(path)?;
        #[cfg(unix)]
        let identity = {
            use std::os::unix::fs::MetadataExt;
            (metadata.dev(), metadata.ino())
        };
        if !metadata.is_file() {
            return Err(io::Error::other(
                "schema switch request is not a regular file",
            ));
        }
        Ok(Self {
            len: metadata.len(),
            modified: metadata.modified()?,
            #[cfg(any(unix, windows))]
            identity,
        })
    }
}

#[derive(Default)]
struct ProcessSwitchState {
    generations: BTreeMap<PathBuf, u64>,
    request: Option<(PathBuf, Option<RequestMetadata>, SchemaSwitchRequest)>,
}

// Keep each host's baseline across librime rebuilds; another host's ack is not ours.
static PROCESS_SWITCH_STATE: LazyLock<Mutex<ProcessSwitchState>> =
    LazyLock::new(|| Mutex::new(ProcessSwitchState::default()));

pub(crate) fn pending_for_process(root: &Path) -> Result<Option<SchemaSwitchRequest>, String> {
    crate::lock_ignore_poison(&PROCESS_SWITCH_STATE).pending(root)
}

pub(crate) fn acknowledge(root: &Path, generation: u64) -> Result<(), String> {
    crate::lock_ignore_poison(&PROCESS_SWITCH_STATE).acknowledge(root, generation)
}

fn filter_panel_updates(updates: &[(String, bool)]) -> Vec<(String, bool)> {
    updates
        .iter()
        .filter(|(name, _)| !name.is_empty() && name != "ascii_mode")
        .cloned()
        .collect()
}

fn read_panel_carry_forward(
    before: &SchemaSwitchRequest,
    applied: u64,
    mut read_option: impl FnMut(&str) -> Option<bool>,
) -> Option<Vec<(String, bool)>> {
    (before.generation <= applied).then(|| {
        before
            .options
            .iter()
            .filter(|(name, _)| !name.is_empty() && name.as_str() != "ascii_mode")
            .map(|(name, &previous)| (name.clone(), read_option(name).unwrap_or(previous)))
            .collect()
    })
}

/// Record options toggled from a mobile switch panel or F4 menu.
///
/// Leaves `ascii_mode` out of both tapped and carried options, reads only active
/// scheme options from the engine while preserving other schemas' entries as-is,
/// preserves any pending request (including one written concurrently by another
/// process), and acknowledges only a generation known to contain exclusively
/// this engine's applied state.
pub(crate) fn record_panel_options(
    root: &Path,
    updates: &[(String, bool)],
    read_option: impl FnMut(&str) -> Option<bool>,
) -> Result<bool, String> {
    let updates = filter_panel_updates(updates);
    if updates.is_empty() {
        return Ok(false);
    }
    let applied = crate::lock_ignore_poison(&PROCESS_SWITCH_STATE).applied(root)?;
    let before = read_at(root)?;
    let carry_forward = read_panel_carry_forward(&before, applied, read_option);
    crate::lock_ignore_poison(&PROCESS_SWITCH_STATE)
        .commit_panel_options(root, &before, carry_forward, updates)
}

impl ProcessSwitchState {
    fn applied(&mut self, root: &Path) -> Result<u64, String> {
        let generation = match self.generations.entry(root.to_path_buf()) {
            std::collections::btree_map::Entry::Occupied(entry) => *entry.get(),
            std::collections::btree_map::Entry::Vacant(entry) => {
                *entry.insert(schema_switch_applied_generation(root)?)
            }
        };
        Ok(generation)
    }

    fn pending(&mut self, root: &Path) -> Result<Option<SchemaSwitchRequest>, String> {
        let path = root.join(SCHEMA_SWITCH_REQUEST_FILE);
        let metadata = match RequestMetadata::read(&path) {
            Ok(metadata) => Some(metadata),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {
                self.request = None;
                self.applied(root)?;
                return Ok(None);
            }
            Err(_) => None,
        };
        if metadata.is_none()
            || !self
                .request
                .as_ref()
                .is_some_and(|(cached_path, cached_metadata, _)| {
                    cached_path == &path && cached_metadata == &metadata
                })
        {
            self.request = None;
            let request = read_request(&path)?;
            let metadata = metadata
                .filter(|before| RequestMetadata::read(&path).is_ok_and(|after| &after == before));
            self.request = Some((path, metadata, request));
        }
        let applied = self.applied(root)?;
        Ok(self.request.as_ref().and_then(|(_, _, request)| {
            (request.generation > applied).then(|| request.clone())
        }))
    }

    fn acknowledge(&mut self, root: &Path, generation: u64) -> Result<(), String> {
        let applied = self.generations.entry(root.to_path_buf()).or_default();
        *applied = (*applied).max(generation);
        let result = (|| -> Result<(), String> {
            let recorded = schema_switch_applied_generation(root)?.max(generation);
            write_file_atomic(
                &root.join(SCHEMA_SWITCH_APPLIED_FILE),
                recorded.to_string().as_bytes(),
            )
            .map_err(|error| format!("save applied schema switch generation: {error}"))
        })();
        if let Err(error) = result {
            crate::rt_log!(
                crate::Level::Info,
                "error",
                "acknowledge_schema_switches",
                msg = error
            );
        }
        Ok(())
    }

    fn commit_panel_options(
        &mut self,
        root: &Path,
        before: &SchemaSwitchRequest,
        carry_forward: Option<Vec<(String, bool)>>,
        updates: Vec<(String, bool)>,
    ) -> Result<bool, String> {
        let applied = self.applied(root)?;
        let mut current = read_at(root)?;
        if let Some(carry_forward) =
            carry_forward.filter(|_| current.generation <= applied && &current == before)
        {
            current.schema_id = None;
            current.options = carry_forward.into_iter().chain(updates).collect();
            save_request(root, &mut current)?;
            self.request = None;
            if read_at(root).ok().as_ref() == Some(&current) {
                self.acknowledge(root, current.generation)?;
                return Ok(true);
            }
            return Ok(false);
        }
        current.options.extend(updates);
        save_request(root, &mut current)?;
        self.request = None;
        Ok(false)
    }

    #[cfg(test)]
    fn record_panel_options(
        &mut self,
        root: &Path,
        updates: &[(String, bool)],
        read_option: impl FnMut(&str) -> Option<bool>,
    ) -> Result<bool, String> {
        let updates = filter_panel_updates(updates);
        if updates.is_empty() {
            return Ok(false);
        }
        let applied = self.applied(root)?;
        let before = read_at(root)?;
        let carry_forward = read_panel_carry_forward(&before, applied, read_option);
        self.commit_panel_options(root, &before, carry_forward, updates)
    }
}

pub(crate) fn merge(
    root: &Path,
    values: impl IntoIterator<Item = (String, bool)>,
) -> Result<u64, String> {
    let mut request = read_at(root)?;
    if request.generation <= schema_switch_applied_generation(root)? {
        request.schema_id = None;
    }
    request.options.extend(values);
    save_request(root, &mut request)?;
    Ok(request.generation)
}

pub fn request_schema(root: &Path, id: &str) -> Result<(), String> {
    let dirs = crate::RuntimeDirs::resolve(root, root)?;
    if !crate::resolved_deployed_schemas(&dirs)
        .iter()
        .any(|schema| schema.id == id)
    {
        return Err(format!("schema {id} is not deployed"));
    }
    let root = &dirs.user_data_dir;
    let mut request = read_at(root)?;
    request.schema_id = Some(id.to_owned());
    save_request(root, &mut request)
}

fn save_request(root: &Path, request: &mut SchemaSwitchRequest) -> Result<(), String> {
    request.generation = request
        .generation
        .max(schema_switch_applied_generation(root)?)
        .checked_add(1)
        .ok_or("schema switch generation exhausted")?;
    let bytes = serde_json::to_vec(request).map_err(|error| error.to_string())?;
    write_file_atomic(&root.join(SCHEMA_SWITCH_REQUEST_FILE), &bytes)
        .map_err(|error| format!("save schema switch request: {error}"))
}

/// Replace a shared file without exposing partially written contents.
/// Keep the temporary file beside the destination so rename is atomic.
pub fn write_file_atomic(path: &Path, content: &[u8]) -> std::io::Result<()> {
    publish_file(path, content, |temporary| std::fs::rename(temporary, path))
}

#[cfg(not(target_os = "android"))]
pub(crate) fn create_file_atomic(path: &Path, content: &[u8]) -> std::io::Result<()> {
    publish_file(path, content, |temporary| {
        std::fs::hard_link(temporary, path)?;
        let _ = std::fs::remove_file(temporary);
        Ok(())
    })
}

fn publish_file(
    path: &Path,
    content: &[u8],
    publish: impl FnOnce(&Path) -> std::io::Result<()>,
) -> std::io::Result<()> {
    use std::io::Write;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("keytao");
    let tmp = dir.join(format!(
        ".{name}.{}.{}.tmp",
        std::process::id(),
        TEMP_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let outcome = std::fs::File::create(&tmp)
        .and_then(|mut file| {
            file.write_all(content)?;
            file.sync_all()
        })
        .and_then(|()| publish(&tmp));
    if outcome.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    outcome
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn schema_requests_validate_deployed_order_and_option_writes_clear_selection() {
        let root =
            std::env::temp_dir().join(format!("keytao-schema-requests-{}", std::process::id()));
        std::fs::create_dir_all(root.join("build")).unwrap();
        std::fs::write(
            root.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: first\n",
        )
        .unwrap();
        std::fs::write(
            root.join("build/default.yaml"),
            "schema_list:\n  - schema: second\n  - schema: first\n",
        )
        .unwrap();
        for (id, name) in [("first", "First schema"), ("second", "Second schema")] {
            std::fs::write(
                root.join("build").join(format!("{id}.schema.yaml")),
                format!("schema:\n  schema_id: {id}\n  name: {name}\n"),
            )
            .unwrap();
        }
        std::fs::write(
            root.join("second.schema.yaml"),
            "schema:\n  name: Undeployed name\n",
        )
        .unwrap();
        assert_eq!(
            crate::deployed_schemas(&root)
                .into_iter()
                .map(|schema| (schema.id, schema.name))
                .collect::<Vec<_>>(),
            [
                ("second".into(), "Second schema".into()),
                ("first".into(), "First schema".into())
            ]
        );
        std::fs::write(
            root.join(SCHEMA_SWITCH_REQUEST_FILE),
            br#"{"generation":2,"options":{"full_shape":true}}"#,
        )
        .unwrap();
        assert_eq!(read_schema_switch_request(&root).unwrap().schema_id, None);
        let before = std::fs::read(root.join(SCHEMA_SWITCH_REQUEST_FILE)).unwrap();
        assert!(request_schema(&root, "unknown").is_err());
        assert_eq!(
            std::fs::read(root.join(SCHEMA_SWITCH_REQUEST_FILE)).unwrap(),
            before
        );
        request_schema(&root, "second").unwrap();
        let request = read_schema_switch_request(&root).unwrap();
        assert_eq!(request.schema_id.as_deref(), Some("second"));
        assert_eq!(request.generation, 3);
        crate::ReloadStamp::write_schema(&root).unwrap();
        assert!(std::fs::read_to_string(crate::ReloadStamp::path(&root))
            .unwrap()
            .starts_with("schema:3:"));
        crate::ReloadStamp::write(&root).unwrap();
        assert!(!std::fs::read_to_string(crate::ReloadStamp::path(&root))
            .unwrap()
            .starts_with("schema:"));
        crate::write_current_schema(&root, "second").unwrap();
        assert_eq!(
            crate::current_schema_id_from_dir(&root).as_deref(),
            Some("second")
        );
        crate::write_current_schema(&root, "unknown").unwrap();
        assert_ne!(
            crate::current_schema_id_from_dir(&root).as_deref(),
            Some("unknown")
        );
        acknowledge(&root, request.generation).unwrap();
        merge(&root, [("full_shape".into(), false)]).unwrap();
        let request = read_schema_switch_request(&root).unwrap();
        assert_eq!(request.schema_id, None);
        assert_eq!(request.generation, 4);
        assert!(!request.options["full_shape"]);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn option_merges_preserve_pending_schema_and_clear_applied_schema() {
        let root = std::env::temp_dir().join(format!("keytao-schema-merge-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(
            root.join(SCHEMA_SWITCH_REQUEST_FILE),
            br#"{"generation":1,"options":{},"schema_id":"second"}"#,
        )
        .unwrap();

        merge(&root, [("full_shape".into(), true)]).unwrap();
        let request = read_schema_switch_request(&root).unwrap();
        assert_eq!(request.schema_id.as_deref(), Some("second"));
        assert_eq!(request.generation, 2);
        assert!(request.options["full_shape"]);

        acknowledge(&root, request.generation).unwrap();
        merge(&root, [("full_shape".into(), false)]).unwrap();
        let request = read_schema_switch_request(&root).unwrap();
        assert_eq!(request.schema_id, None);
        assert_eq!(request.generation, 3);
        assert!(!request.options["full_shape"]);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_slower_process_cannot_decrease_the_applied_generation() {
        let root =
            std::env::temp_dir().join(format!("keytao-switch-monotonic-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let mut slow = ProcessSwitchState::default();
        assert!(slow.pending(&root).unwrap().is_none());
        ProcessSwitchState::default().acknowledge(&root, 5).unwrap();
        slow.acknowledge(&root, 3).unwrap();
        assert_eq!(schema_switch_applied_generation(&root).unwrap(), 5);
        assert_eq!(slow.generations[&root], 3);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn warm_processes_each_apply_a_shared_generation_once() {
        let root =
            std::env::temp_dir().join(format!("keytao-switch-processes-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let mut first = ProcessSwitchState::default();
        let mut second = ProcessSwitchState::default();

        merge(&root, [("mars".into(), true)]).unwrap();
        assert_eq!(first.pending(&root).unwrap().unwrap().generation, 1);
        assert_eq!(second.pending(&root).unwrap().unwrap().generation, 1);
        first.acknowledge(&root, 1).unwrap();
        second.acknowledge(&root, 1).unwrap();
        let mut idle = ProcessSwitchState::default();
        assert!(idle.pending(&root).unwrap().is_none());

        merge(&root, [("mars".into(), false)]).unwrap();
        let request = first.pending(&root).unwrap().unwrap();
        assert_eq!(request.generation, 2);
        assert!(!request.options["mars"]);
        first.acknowledge(&root, request.generation).unwrap();
        assert_eq!(schema_switch_applied_generation(&root).unwrap(), 2);

        // Another host's acknowledgment must not hide this process's update.
        let request = second.pending(&root).unwrap().unwrap();
        assert_eq!(request.generation, 2);
        assert!(!request.options["mars"]);
        second.acknowledge(&root, request.generation).unwrap();
        assert_eq!(idle.pending(&root).unwrap().unwrap().generation, 2);
        assert!(first.pending(&root).unwrap().is_none());
        assert!(second.pending(&root).unwrap().is_none());

        let mut fresh = ProcessSwitchState::default();
        assert!(fresh.pending(&root).unwrap().is_none());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[cfg(any(unix, windows))]
    #[test]
    fn same_size_and_mtime_replacement_invalidates_the_request_cache() {
        let root =
            std::env::temp_dir().join(format!("keytao-switch-replacement-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let path = root.join(SCHEMA_SWITCH_REQUEST_FILE);
        let first = br#"{"generation":1,"options":{"mars":true}}"#;
        let second = br#"{"generation":2,"options":{"mars":true}}"#;
        std::fs::write(&path, first).unwrap();
        let modified = std::fs::metadata(&path).unwrap().modified().unwrap();
        let mut process = ProcessSwitchState::default();
        assert_eq!(process.pending(&root).unwrap().unwrap().generation, 1);
        assert!(process.request.as_ref().unwrap().1.is_some());
        process.acknowledge(&root, 1).unwrap();
        assert!(process.pending(&root).unwrap().is_none());

        let replacement = root.join("replacement");
        std::fs::write(&replacement, second).unwrap();
        std::fs::OpenOptions::new()
            .write(true)
            .open(&replacement)
            .unwrap()
            .set_times(std::fs::FileTimes::new().set_modified(modified))
            .unwrap();
        std::fs::rename(replacement, &path).unwrap();
        let metadata = std::fs::metadata(&path).unwrap();
        assert_eq!(metadata.len(), first.len() as u64);
        assert_eq!(metadata.modified().unwrap(), modified);
        assert_eq!(process.pending(&root).unwrap().unwrap().generation, 2);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn process_baselines_are_per_root_and_recorded_before_the_first_request() {
        let root = std::env::temp_dir().join(format!("keytao-switch-roots-{}", std::process::id()));
        let other = root.join("other");
        std::fs::create_dir_all(&other).unwrap();
        let mut process = ProcessSwitchState::default();
        assert!(process.pending(&root).unwrap().is_none());
        assert!(process.pending(&other).unwrap().is_none());

        merge(&root, [("mars".into(), false)]).unwrap();
        merge(&other, [("mars".into(), true)]).unwrap();
        process.acknowledge(&root, 1).unwrap();
        ProcessSwitchState::default()
            .acknowledge(&other, 1)
            .unwrap();
        let request = process.pending(&other).unwrap().unwrap();
        assert_eq!(request.generation, 1);
        assert!(request.options["mars"]);
        assert!(process.pending(&root).unwrap().is_none());

        process.acknowledge(&other, 1).unwrap();
        assert!(process.pending(&other).unwrap().is_none());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn panel_switch_race_between_read_and_save_keeps_app_request_unacknowledged() {
        let root = std::env::temp_dir().join(format!("keytao-panel-race-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(
            root.join(SCHEMA_SWITCH_REQUEST_FILE),
            br#"{"generation":1,"options":{"mars":true}}"#,
        )
        .unwrap();
        let mut process = ProcessSwitchState::default();
        process.acknowledge(&root, 1).unwrap();
        assert!(process.pending(&root).unwrap().is_none());

        // Simulate another process (iOS App) writing a new schema + option request
        // between the panel reading the current request and saving its update.
        let acknowledged = process
            .record_panel_options(&root, &[("s2t".into(), true)], |name| {
                assert_eq!(name, "mars");
                std::fs::write(
                    root.join(SCHEMA_SWITCH_REQUEST_FILE),
                    br#"{"generation":2,"options":{"mars":false},"schema_id":"second"}"#,
                )
                .unwrap();
                Some(true)
            })
            .unwrap();
        assert!(!acknowledged);
        let pending = process
            .pending(&root)
            .unwrap()
            .expect("concurrent App request must remain pending");
        assert_eq!(pending.generation, 3);
        assert_eq!(pending.schema_id.as_deref(), Some("second"));
        assert_eq!(pending.options.get("mars"), Some(&false));
        assert_eq!(pending.options.get("s2t"), Some(&true));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn panel_switch_omits_ascii_mode_and_preserves_pending_even_if_another_host_acked() {
        let root = std::env::temp_dir().join(format!("keytao-panel-ascii-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(
            root.join(SCHEMA_SWITCH_REQUEST_FILE),
            br#"{"generation":1,"options":{"ascii_mode":true,"mars":true,"other_schema_opt":true},"schema_id":"first"}"#,
        )
        .unwrap();
        let mut process = ProcessSwitchState::default();
        process.acknowledge(&root, 1).unwrap();

        // Pure ascii_mode tap leaves the request file untouched.
        let acknowledged = process
            .record_panel_options(&root, &[("ascii_mode".into(), false)], |_| unreachable!())
            .unwrap();
        assert!(!acknowledged);
        assert_eq!(read_at(&root).unwrap().generation, 1);

        // Non-pending tap drops ascii_mode from carried + tapped options, preserves
        // options belonging to other schemas when read_option returns None, clears
        // applied schema_id, and acknowledges its own generation.
        let acknowledged = process
            .record_panel_options(
                &root,
                &[("ascii_mode".into(), true), ("s2t".into(), true)],
                |name| match name {
                    "mars" => Some(false),
                    "other_schema_opt" => None,
                    other => panic!("unexpected option {other}"),
                },
            )
            .unwrap();
        assert!(acknowledged);
        let saved = read_at(&root).unwrap();
        assert_eq!(saved.generation, 2);
        assert_eq!(saved.schema_id, None);
        assert_eq!(saved.options.get("mars"), Some(&false));
        assert_eq!(saved.options.get("other_schema_opt"), Some(&true));
        assert_eq!(saved.options.get("s2t"), Some(&true));
        assert!(!saved.options.contains_key("ascii_mode"));
        assert!(process.pending(&root).unwrap().is_none());

        // Another host acknowledges generation 3, while this process is still at 2.
        std::fs::write(
            root.join(SCHEMA_SWITCH_REQUEST_FILE),
            br#"{"generation":3,"options":{"mars":true},"schema_id":"second"}"#,
        )
        .unwrap();
        ProcessSwitchState::default().acknowledge(&root, 3).unwrap();
        let acknowledged = process
            .record_panel_options(&root, &[("s2hk".into(), true)], |_| {
                panic!("pending request must not carry forward old engine values")
            })
            .unwrap();
        assert!(!acknowledged);
        let pending = process
            .pending(&root)
            .unwrap()
            .expect("request pending for this process must stay pending");
        assert_eq!(pending.generation, 4);
        assert_eq!(pending.schema_id.as_deref(), Some("second"));
        assert_eq!(pending.options.get("mars"), Some(&true));
        assert_eq!(pending.options.get("s2hk"), Some(&true));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn two_processes_apply_f4_recording_once_without_loop_or_lost_request() {
        let root = std::env::temp_dir().join(format!("keytao-two-proc-f4-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let mut proc_a = ProcessSwitchState::default();
        let mut proc_b = ProcessSwitchState::default();
        assert!(proc_a.pending(&root).unwrap().is_none());
        assert!(proc_b.pending(&root).unwrap().is_none());

        // Process A records an F4 toggle -> acknowledged in A, delivered once to B.
        assert!(proc_a
            .record_panel_options(&root, &[("tone_display".into(), true)], |_| None)
            .unwrap());
        assert!(proc_a.pending(&root).unwrap().is_none());
        let seen_by_b = proc_b.pending(&root).unwrap().unwrap();
        assert_eq!(seen_by_b.generation, 1);
        assert_eq!(seen_by_b.options.get("tone_display"), Some(&true));
        proc_b.acknowledge(&root, seen_by_b.generation).unwrap();
        // Neither process sees any further pending request (no ping-pong loop).
        assert!(proc_a.pending(&root).unwrap().is_none());
        assert!(proc_b.pending(&root).unwrap().is_none());
        assert_eq!(read_at(&root).unwrap().generation, 1);

        // App writes a pending schema+option request (gen 2); before A applies it,
        // A records an F4 toggle -> gen 3 keeps schema_id and stays pending in A & B.
        std::fs::write(
            root.join(SCHEMA_SWITCH_REQUEST_FILE),
            br#"{"generation":2,"options":{"mars":false},"schema_id":"other"}"#,
        )
        .unwrap();
        assert!(!proc_a
            .record_panel_options(&root, &[("s2t".into(), true)], |_| {
                panic!("must not overwrite pending App request")
            })
            .unwrap());
        let pending_a = proc_a.pending(&root).unwrap().unwrap();
        let pending_b = proc_b.pending(&root).unwrap().unwrap();
        assert_eq!(pending_a, pending_b);
        assert_eq!(pending_a.generation, 3);
        assert_eq!(pending_a.schema_id.as_deref(), Some("other"));
        assert_eq!(pending_a.options.get("mars"), Some(&false));
        assert_eq!(pending_a.options.get("s2t"), Some(&true));
        std::fs::remove_dir_all(root).unwrap();
    }
}
