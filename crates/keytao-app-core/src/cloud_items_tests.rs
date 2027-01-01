use super::{
    archive::{
        LocalItemMeta, LocalScanCache, PackedLocalItem, scan_local_items_meta_cached,
        scan_local_items_meta_cached_with_hooks, unpack_and_validate_theme,
        validate_cloud_keyboard_bytes, validate_image_bytes,
    },
    http::{CloudTransport, HttpTransport, RemoteCloudPackage, UploadOutcome, get_cloud_usage_at},
    *,
};
use crate::{AppEnv, CoreEvent, EventSink, Platform, scheme, scheme_sync};
use flate2::{Compression, read::GzDecoder, write::ZlibEncoder};
use keytao_theme::{EffectiveColorScheme, keyboard_store, source, theme_store};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{Cursor, Read, Write},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::{Duration, Instant, UNIX_EPOCH},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    sync::oneshot,
};
use zip::{CompressionMethod, DateTime, ZipWriter, write::SimpleFileOptions};

struct NoopSink;
impl EventSink for NoopSink {
    fn emit(&self, _: CoreEvent) {}
}

struct TestDevice {
    dir: tempfile::TempDir,
    core: Arc<Core>,
    theme_path: PathBuf,
    keyboard_path: PathBuf,
}

impl TestDevice {
    fn new(account_id: i64, follow_sync: bool) -> Self {
        Self::new_with_version(account_id, follow_sync, "4.0.0-alpha.6")
    }

    fn new_with_version(account_id: i64, follow_sync: bool, app_version: &str) -> Self {
        Self::new_with_env(account_id, follow_sync, app_version, Platform::MacOs)
    }

    fn new_with_env(
        account_id: i64,
        follow_sync: bool,
        app_version: &str,
        platform: Platform,
    ) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let core = Core::new(
            AppEnv {
                data_dir: dir.path().join("data"),
                cache_dir: dir.path().join("cache"),
                resource_dir: dir.path().join("resources"),
                app_version: app_version.into(),
                platform,
            },
            Arc::new(NoopSink),
        )
        .unwrap();
        core.import_legacy_state(
            Some(format!("token-{account_id}")),
            Some(json!({"id": account_id})),
            true,
        )
        .unwrap();
        if follow_sync {
            core.update_state(|s| s.follow_account_sync = true).unwrap();
        }
        let looks_dir = dir.path().join("looks");
        fs::create_dir_all(&looks_dir).unwrap();
        Self {
            theme_path: looks_dir.join("theme.yaml"),
            keyboard_path: looks_dir.join("keyboard.yaml"),
            dir,
            core,
        }
    }

    fn core_with_app_version(&self, app_version: &str) -> Arc<Core> {
        Core::new(
            AppEnv {
                data_dir: self.dir.path().join("data"),
                cache_dir: self.dir.path().join("cache"),
                resource_dir: self.dir.path().join("resources"),
                app_version: app_version.into(),
                platform: Platform::MacOs,
            },
            Arc::new(NoopSink),
        )
        .unwrap()
    }

    fn switch_account(&self, account_id: i64) {
        self.core
            .update_state(|s| {
                s.auth_token = Some(format!("token-{account_id}"));
                s.user = Some(json!({"id": account_id}));
                s.follow_account_sync = true;
            })
            .unwrap();
    }

    fn set_consent(&self, consent: Option<CloudConsent>) {
        match consent {
            Some(CloudConsent::None) => {
                self.core.clear_auth().unwrap();
            }
            Some(c) => {
                let Some(account) = account_id(&self.core) else {
                    return;
                };
                let label = match c {
                    CloudConsent::Yes => crate::input_memory::CONSENT_YES,
                    CloudConsent::No => crate::input_memory::CONSENT_NO,
                    CloudConsent::Ask => crate::input_memory::CONSENT_ASK,
                    CloudConsent::None => unreachable!(),
                };
                let path = self
                    .core
                    .env()
                    .data_dir
                    .join(crate::input_memory::MEMORY_STATE_FILE);
                let mut state: Value = fs::read(&path)
                    .ok()
                    .and_then(|b| serde_json::from_slice(&b).ok())
                    .unwrap_or_else(|| json!({"version": 1, "consents": {}}));
                state["consents"][account.to_string()] = label.into();
                fs::create_dir_all(path.parent().unwrap()).unwrap();
                fs::write(&path, serde_json::to_vec(&state).unwrap()).unwrap();
            }
            None => {}
        }
    }

    fn write_own_theme(&self, id: &str, name: &str, accent: &str, bg_image: Option<&str>) {
        let mut doc = json!({
            "version": 3,
            "meta": { "id": id, "name": name, "appearance": "both" },
            "common": { "accentColor": accent }
        });
        if let Some(img) = bg_image {
            doc["light"]["pc"]["panel"]["backgroundImage"] = json!(img);
            doc["light"]["mobile"]["keyboard"]["backgroundImage"] = json!(img);
        }
        theme_store::save_cloud_theme(&self.theme_path, id, &doc.to_string()).unwrap();
    }

    fn set_theme_mtime(&self, id: &str, secs: u64) {
        let path = self
            .theme_path
            .with_file_name("themes")
            .join(format!("{id}.yaml"));
        crate::set_test_mtime(&path, UNIX_EPOCH + Duration::from_secs(secs));
    }

    fn write_own_keyboard_variants(
        &self,
        id: &str,
        name: &str,
        first_key: &str,
        with_compact: bool,
    ) {
        let mut doc = json!({
            "version": 2,
            "meta": { "id": id, "name": name, "variantName": "默认" },
            "rows": [[
                { "label": first_key, "value": first_key },
                { "label": "b", "value": "b" }
            ]]
        });
        if with_compact {
            doc["variants"] = json!([{
                "id": "compact",
                "name": "紧凑",
                "rows": [[{ "label": first_key, "value": first_key }]]
            }]);
        }
        keyboard_store::save_cloud_keyboard(&self.keyboard_path, id, &doc.to_string()).unwrap();
    }

    fn write_own_keyboard(&self, id: &str, name: &str, first_key: &str) {
        self.write_own_keyboard_variants(id, name, first_key, true);
    }

    fn local_themes(&self) -> BTreeMap<String, LocalItemMeta> {
        let mut cache = LocalScanCache::default();
        scan_local_items_meta_cached(
            CloudItemKind::Theme,
            &self.theme_path,
            &self.keyboard_path,
            &mut cache,
        )
        .unwrap()
        .0
    }

    fn local_theme_ids(&self) -> BTreeSet<String> {
        let dir = self.theme_path.with_file_name("themes");
        let Ok(entries) = fs::read_dir(&dir) else {
            return BTreeSet::new();
        };
        entries
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .filter_map(|n| n.strip_suffix(".yaml").map(str::to_owned))
            .filter(|id| !id.starts_with("keytao."))
            .collect()
    }

    fn local_keyboard_ids(&self) -> BTreeSet<String> {
        let dir = self.keyboard_path.with_file_name("keyboards");
        let Ok(entries) = fs::read_dir(&dir) else {
            return BTreeSet::new();
        };
        entries
            .flatten()
            .filter_map(|e| e.file_name().into_string().ok())
            .filter_map(|n| n.strip_suffix(".yaml").map(str::to_owned))
            .filter(|id| !id.starts_with("keytao."))
            .collect()
    }

    fn local_keyboards(&self) -> BTreeMap<String, LocalItemMeta> {
        let mut cache = LocalScanCache::default();
        scan_local_items_meta_cached(
            CloudItemKind::Keyboard,
            &self.theme_path,
            &self.keyboard_path,
            &mut cache,
        )
        .unwrap()
        .0
    }

    async fn sync_http(&self, url: &str, force: bool) -> Result<CloudItemsSyncResult, CoreError> {
        self.sync_http_at(url, force, now_epoch_ms()).await
    }

    async fn sync_http_at(
        &self,
        url: &str,
        force: bool,
        now_ms: u64,
    ) -> Result<CloudItemsSyncResult, CoreError> {
        let transport = HttpTransport {
            core: &self.core,
            api_base: url,
        };
        sync_cloud_items_with_transport(
            &self.core,
            &self.theme_path,
            &self.keyboard_path,
            &transport,
            force,
            now_ms,
        )
        .await
    }

    async fn set_synced_http(
        &self,
        url: &str,
        kind: CloudItemKind,
        key: &str,
        synced: bool,
    ) -> Result<CloudItem, CoreError> {
        let transport = HttpTransport {
            core: &self.core,
            api_base: url,
        };
        set_cloud_item_synced_with_transport(
            &self.core,
            &self.theme_path,
            &self.keyboard_path,
            &transport,
            kind,
            key,
            synced,
        )
        .await
    }

    async fn download_http(
        &self,
        url: &str,
        kind: CloudItemKind,
        key: &str,
    ) -> Result<CloudItem, CoreError> {
        let transport = HttpTransport {
            core: &self.core,
            api_base: url,
        };
        download_cloud_item_with_transport(
            &self.core,
            &self.theme_path,
            &self.keyboard_path,
            &transport,
            kind,
            key,
        )
        .await
    }

    async fn delete_http(
        &self,
        url: &str,
        kind: CloudItemKind,
        key: &str,
    ) -> Result<(), CoreError> {
        let transport = HttpTransport {
            core: &self.core,
            api_base: url,
        };
        delete_cloud_item_with_transport(
            &self.core,
            &self.theme_path,
            &self.keyboard_path,
            &transport,
            kind,
            key,
        )
        .await
    }
}

fn push_png_chunk(out: &mut Vec<u8>, ctype: &[u8; 4], data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    out.extend_from_slice(ctype);
    out.extend_from_slice(data);
    let mut crc_input = Vec::with_capacity(4 + data.len());
    crc_input.extend_from_slice(ctype);
    crc_input.extend_from_slice(data);
    out.extend_from_slice(&crc32fast::hash(&crc_input).to_be_bytes());
}

/// Real structurally valid PNG (with valid IHDR, zlib-compressed IDAT, tEXt tag,
/// valid CRC32 on every chunk, and IEND) for byte-for-byte photo tests.
fn sample_png_bytes(tag: &[u8]) -> Vec<u8> {
    sample_png_with_size(2, 2, tag)
}

fn sample_png_with_size(width: u32, height: u32, tag: &[u8]) -> Vec<u8> {
    let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
    let mut ihdr = Vec::with_capacity(13);
    ihdr.extend_from_slice(&width.to_be_bytes());
    ihdr.extend_from_slice(&height.to_be_bytes());
    ihdr.extend_from_slice(&[8, 2, 0, 0, 0]); // 8-bit RGB
    push_png_chunk(&mut png, b"IHDR", &ihdr);
    if !tag.is_empty() {
        push_png_chunk(&mut png, b"tEXt", tag);
    }
    let mut enc = ZlibEncoder::new(Vec::new(), Compression::fast());
    // Minimal 1-row scanline payload so IDAT is real zlib data.
    enc.write_all(&[0, 12, 34, 56, 78, 90, 11]).unwrap();
    let idat = enc.finish().unwrap();
    push_png_chunk(&mut png, b"IDAT", &idat);
    push_png_chunk(&mut png, b"IEND", &[]);
    png
}

/// Real structurally valid baseline JPEG (SOI + APP0 + COM + SOF0 + SOS + scan + EOI).
fn sample_jpg_bytes(tag: &[u8]) -> Vec<u8> {
    let mut jpg = vec![0xFF, 0xD8];
    // APP0 JFIF (len 16)
    jpg.extend_from_slice(&[0xFF, 0xE0, 0x00, 0x10]);
    jpg.extend_from_slice(b"JFIF\0\x01\x01\0\0\x01\0\x01\0\0");
    // COM tag
    if !tag.is_empty() {
        let len = (tag.len() + 2) as u16;
        jpg.extend_from_slice(&[0xFF, 0xFE]);
        jpg.extend_from_slice(&len.to_be_bytes());
        jpg.extend_from_slice(tag);
    }
    // SOF0 2x2 3-component baseline (len = 8 + 3*3 = 17)
    jpg.extend_from_slice(&[
        0xFF, 0xC0, 0x00, 0x11, 0x08, 0x00, 0x02, 0x00, 0x02, 0x03, 0x01, 0x22, 0x00, 0x02, 0x11,
        0x01, 0x03, 0x11, 0x01,
    ]);
    // SOS (len = 12 for 3 components) + scan bytes + EOI
    jpg.extend_from_slice(&[
        0xFF, 0xDA, 0x00, 0x0C, 0x03, 0x01, 0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3F, 0x00,
    ]);
    jpg.extend_from_slice(&[0x12, 0x34, 0x56, 0x78, 0xFF, 0x00, 0x9A]);
    jpg.extend_from_slice(&[0xFF, 0xD9]);
    jpg
}

fn install_custom_bg(theme_path: &Path, ext: &str, bytes: &[u8]) -> String {
    let hash = format!("{:x}", Sha256::digest(bytes));
    let id = format!("custom-{hash}");
    let bg_dir = theme_path.with_file_name("theme-backgrounds");
    fs::create_dir_all(&bg_dir).unwrap();
    fs::write(bg_dir.join(format!("{id}.{ext}")), bytes).unwrap();
    id
}

#[derive(Clone, Debug)]
struct StoredCloudRecord {
    id: i64,
    account: String,
    kind: String,
    scheme_key: String,
    name: String,
    size: u64,
    sha256: String,
    create_at: String,
    bytes: Vec<u8>,
}

#[derive(Clone, Debug)]
struct StagedUpload {
    id: i64,
    account: String,
    kind: String,
    scheme_key: String,
    name: String,
    size: u64,
    sha256: String,
    bytes: Option<Vec<u8>>,
}

/// Strict contract fake server mirroring every field type and validation rule in
/// `keytao-next/app/api/user/scheme-packages/{route.ts,[id]/route.ts,[id]/complete/route.ts}`
/// and `keytao-next/app/api/user/cloud-usage/route.ts`.
struct FakeServerState {
    tier: String,
    theme_limit: u32,
    keyboard_limit: u32,
    scheme_limit: u32,
    next_id: i64,
    clock_seq: u64,
    records: BTreeMap<i64, StoredCloudRecord>,
    staged: BTreeMap<i64, StagedUpload>,
    profiles: BTreeMap<String, (Value, String)>,
    requests: usize,
    uploads: usize,
    downloads: usize,
    html_404_usage: bool,
    html_502_list: bool,
    fail_next_put_storage: bool,
    truncate_next_download: bool,
    corrupt_next_download_sha: bool,
    force_409_once: bool,
    always_409_complete: bool,
    disconnected: bool,
    last_complete_body: Option<Value>,
}

impl FakeServerState {
    fn new(tier: &str, theme_limit: u32, keyboard_limit: u32, scheme_limit: u32) -> Self {
        Self {
            tier: tier.into(),
            theme_limit,
            keyboard_limit,
            scheme_limit,
            next_id: 1,
            clock_seq: 1,
            records: BTreeMap::new(),
            staged: BTreeMap::new(),
            profiles: BTreeMap::new(),
            requests: 0,
            uploads: 0,
            downloads: 0,
            html_404_usage: false,
            html_502_list: false,
            fail_next_put_storage: false,
            truncate_next_download: false,
            corrupt_next_download_sha: false,
            force_409_once: false,
            always_409_complete: false,
            disconnected: false,
            last_complete_body: None,
        }
    }

    fn limit_for(&self, kind: &str) -> u32 {
        match kind {
            "theme" => self.theme_limit,
            "keyboard" => self.keyboard_limit,
            _ => self.scheme_limit,
        }
    }

    fn distinct_used(&self, account: &str, kind: &str) -> u32 {
        self.records
            .values()
            .filter(|r| r.account == account && r.kind == kind)
            .map(|r| r.scheme_key.as_str())
            .collect::<BTreeSet<_>>()
            .len() as u32
    }

    fn current_for(&self, account: &str, kind: &str, key: &str) -> Option<&StoredCloudRecord> {
        self.records
            .values()
            .find(|r| r.account == account && r.kind == kind && r.scheme_key == key)
    }

    fn next_timestamp(&mut self) -> String {
        let s = self.clock_seq;
        self.clock_seq += 1;
        format!("2026-12-31T00:{:02}:{:02}Z", (s / 60) % 60, s % 60)
    }

    fn insert_raw_record(
        &mut self,
        account: &str,
        kind: &str,
        key: &str,
        name: &str,
        bytes: Vec<u8>,
    ) {
        self.insert_raw_record_with_size(account, kind, key, name, bytes.len() as u64, bytes);
    }

    fn insert_raw_record_with_size(
        &mut self,
        account: &str,
        kind: &str,
        key: &str,
        name: &str,
        declared_size: u64,
        bytes: Vec<u8>,
    ) {
        let id = self.next_id;
        self.next_id += 1;
        let sha256 = format!("{:x}", Sha256::digest(&bytes));
        let create_at = self.next_timestamp();
        self.records.insert(
            id,
            StoredCloudRecord {
                id,
                account: account.into(),
                kind: kind.into(),
                scheme_key: key.into(),
                name: name.into(),
                size: declared_size,
                sha256,
                create_at,
                bytes,
            },
        );
    }

    fn usage_json(&self, account: &str) -> Value {
        json!({
            "tier": self.tier,
            "themes": { "used": self.distinct_used(account, "theme"), "limit": self.theme_limit },
            "keyboards": { "used": self.distinct_used(account, "keyboard"), "limit": self.keyboard_limit },
            "schemes": { "used": self.distinct_used(account, "scheme"), "limit": self.scheme_limit },
        })
    }

    fn list_kind(&self, account: &str, kind: &str) -> BTreeMap<String, RemoteCloudPackage> {
        let mut out = BTreeMap::new();
        for rec in self
            .records
            .values()
            .filter(|r| r.account == account && r.kind == kind)
        {
            out.insert(
                rec.scheme_key.clone(),
                RemoteCloudPackage {
                    id: rec.id.to_string(),
                    scheme_key: rec.scheme_key.clone(),
                    name: rec.name.clone(),
                    size: rec.size,
                    sha256: rec.sha256.clone(),
                    create_at: rec.create_at.clone(),
                },
            );
        }
        out
    }

    /// Strict POST /api/user/scheme-packages validation matching `route.ts:53-91`.
    fn begin_upload_json(&mut self, account: &str, body: &Value) -> Result<i64, (u16, Value)> {
        let Some(obj) = body.as_object() else {
            return Err((400, json!({"error": "请求格式错误"})));
        };
        let kind = match obj.get("kind") {
            None => "scheme",
            Some(Value::String(k)) if matches!(k.as_str(), "scheme" | "theme" | "keyboard") => {
                k.as_str()
            }
            _ => return Err((400, json!({"error": "同步类型无效"}))),
        };
        let max_key_len = if kind == "scheme" { 40usize } else { 80usize };
        let max_size = match kind {
            "theme" => MAX_THEME_CLOUD_BYTES as u64,
            "keyboard" => MAX_KEYBOARD_CLOUD_BYTES as u64,
            _ => 30 * 1024 * 1024,
        };
        let Some(scheme_key) = obj.get("schemeKey").and_then(Value::as_str) else {
            return Err((400, json!({"error": "方案包参数无效"})));
        };
        let Some(name) = obj.get("name").and_then(Value::as_str) else {
            return Err((400, json!({"error": "方案包参数无效"})));
        };
        if let Some(v) = obj.get("version")
            && !v.is_string()
        {
            return Err((400, json!({"error": "方案包参数无效"})));
        }
        let Some(size) = obj.get("size").and_then(Value::as_u64) else {
            return Err((400, json!({"error": "方案包参数无效"})));
        };
        let Some(sha256) = obj.get("sha256").and_then(Value::as_str) else {
            return Err((400, json!({"error": "方案包参数无效"})));
        };
        if scheme_key.trim().is_empty()
            || scheme_key.encode_utf16().count() > max_key_len
            || name.trim().is_empty()
            || name.encode_utf16().count() > 100
            || size < 1
            || size > max_size
            || sha256.len() != 64
            || !sha256.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err((400, json!({"error": "方案包参数无效"})));
        }
        let trimmed_key = scheme_key.trim();
        let trimmed_name = name.trim();
        let exists = self.current_for(account, kind, trimmed_key).is_some();
        let used = self.distinct_used(account, kind);
        let limit = self.limit_for(kind);
        if !exists && used >= limit {
            return Err((
                403,
                json!({
                    "error": "Cloud limit reached",
                    "code": "cloud_limit",
                    "kind": kind,
                    "used": used,
                    "limit": limit,
                }),
            ));
        }
        let id = self.next_id;
        self.next_id += 1;
        self.staged.insert(
            id,
            StagedUpload {
                id,
                account: account.to_owned(),
                kind: kind.to_owned(),
                scheme_key: trimmed_key.to_owned(),
                name: trimmed_name.to_owned(),
                size,
                sha256: sha256.to_ascii_lowercase(),
                bytes: None,
            },
        );
        Ok(id)
    }

    /// Strict POST /api/user/scheme-packages/[id]/complete matching `complete/route.ts:71-202`.
    fn complete_upload_json(
        &mut self,
        account: &str,
        id: i64,
        body: &Value,
    ) -> Result<StoredCloudRecord, (u16, Value)> {
        self.last_complete_body = Some(body.clone());
        if self.always_409_complete {
            return Err((409, json!({"error": "Conflict", "currentId": 9999})));
        }
        let replaces: Option<i64> = match body.get("replaces") {
            None | Some(Value::Null) => None,
            Some(Value::Number(n))
                if n.as_i64()
                    .is_some_and(|x| x > 0 && x <= i64::from(i32::MAX)) =>
            {
                n.as_i64()
            }
            _ => return Err((400, json!({"error": "replaces 参数无效"}))),
        };
        let staged = self
            .staged
            .get(&id)
            .filter(|s| s.account == account)
            .cloned()
            .ok_or_else(|| (404, json!({"error": "方案包不存在"})))?;
        let bytes = staged.bytes.clone().ok_or_else(|| {
            (
                400,
                json!({"error": "方案包大小或校验和不匹配，请重新上传"}),
            )
        })?;
        let actual_sha = format!("{:x}", Sha256::digest(&bytes));
        if bytes.len() as u64 != staged.size || !actual_sha.eq_ignore_ascii_case(&staged.sha256) {
            self.staged.remove(&id);
            return Err((
                400,
                json!({"error": "方案包大小或校验和不匹配，请重新上传"}),
            ));
        }
        if self.force_409_once {
            self.force_409_once = false;
            self.staged.remove(&id);
            return Err((409, json!({"error": "Conflict", "currentId": 9999})));
        }
        let current_id = self
            .current_for(&staged.account, &staged.kind, &staged.scheme_key)
            .map(|r| r.id);
        if staged.kind == "theme" || staged.kind == "keyboard" {
            if current_id != replaces {
                self.staged.remove(&id);
                return Err((409, json!({"error": "Conflict", "currentId": current_id})));
            }
        }
        let exists = current_id.is_some();
        let used = self.distinct_used(&staged.account, &staged.kind);
        let limit = self.limit_for(&staged.kind);
        if !exists && used >= limit {
            self.staged.remove(&id);
            return Err((
                403,
                json!({
                    "error": "Cloud limit reached",
                    "code": "cloud_limit",
                    "kind": staged.kind,
                    "used": used,
                    "limit": limit,
                }),
            ));
        }
        self.staged.remove(&id);
        if let Some(old_id) = current_id {
            self.records.remove(&old_id);
        }
        let create_at = self.next_timestamp();
        let rec = StoredCloudRecord {
            id: staged.id,
            account: staged.account,
            kind: staged.kind,
            scheme_key: staged.scheme_key,
            name: staged.name,
            size: staged.size,
            sha256: staged.sha256,
            create_at,
            bytes,
        };
        self.records.insert(rec.id, rec.clone());
        self.uploads += 1;
        Ok(rec)
    }
}

struct FakeHttpServer {
    url: String,
    state: Arc<Mutex<FakeServerState>>,
    stop: Option<oneshot::Sender<()>>,
    handle: Option<tokio::task::JoinHandle<()>>,
}

impl FakeHttpServer {
    async fn start(state: FakeServerState) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let url = format!("http://{addr}");
        let state = Arc::new(Mutex::new(state));
        let server_state = state.clone();
        let server_url = url.clone();
        let (stop_tx, mut stop_rx) = oneshot::channel();
        let handle = tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = &mut stop_rx => break,
                    accept = listener.accept() => {
                        let Ok((mut stream, _)) = accept else { break };
                        let st = server_state.clone();
                        let base = server_url.clone();
                        tokio::spawn(async move {
                            let _ = handle_http_conn(&mut stream, &st, &base).await;
                        });
                    }
                }
            }
        });
        Self {
            url,
            state,
            stop: Some(stop_tx),
            handle: Some(handle),
        }
    }

    async fn shutdown(mut self) {
        if let Some(tx) = self.stop.take() {
            let _ = tx.send(());
        }
        if let Some(handle) = self.handle.take() {
            let _ = handle.await;
        }
    }
}

async fn handle_http_conn(
    stream: &mut tokio::net::TcpStream,
    state: &Arc<Mutex<FakeServerState>>,
    base_url: &str,
) -> std::io::Result<()> {
    let mut buf = Vec::new();
    let mut tmp = [0u8; 8192];
    let header_end = loop {
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
    };
    let header_text = String::from_utf8_lossy(&buf[..header_end]).to_string();
    let mut lines = header_text.lines();
    let req_line = lines.next().unwrap_or("");
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("GET").to_string();
    let target = parts.next().unwrap_or("/").to_string();
    let mut content_length = 0usize;
    let mut account = "default".to_string();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                content_length = v.trim().parse().unwrap_or(0);
            } else if k.trim().eq_ignore_ascii_case("authorization") {
                account = v.trim().trim_start_matches("Bearer ").to_string();
            }
        }
    }
    let mut body = buf[header_end..].to_vec();
    while body.len() < content_length {
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&tmp[..n]);
    }
    body.truncate(content_length);

    enum Reply {
        Drop,
        Raw(Vec<u8>),
        Http(&'static str, Vec<(&'static str, String)>, Vec<u8>),
    }
    let reply: Reply = {
        let mut st = state.lock().unwrap();
        st.requests += 1;
        if st.disconnected {
            Reply::Drop
        } else if method == "GET" && target == "/api/user/cloud-usage" {
            if st.html_404_usage {
                Reply::Http(
                    "404 Not Found",
                    vec![("Content-Type", "text/html; charset=utf-8".into())],
                    b"<!doctype html><html><body>404</body></html>".to_vec(),
                )
            } else {
                Reply::Http(
                    "200 OK",
                    vec![("Content-Type", "application/json".into())],
                    serde_json::to_vec(&st.usage_json(&account)).unwrap(),
                )
            }
        } else if method == "GET" && target == "/api/user/scheme-profile" {
            let reply = match st.profiles.get(&account) {
                Some((prof, ts)) => json!({"profile": prof, "updateAt": ts}),
                None => json!({"profile": null, "updateAt": null}),
            };
            Reply::Http(
                "200 OK",
                vec![("Content-Type", "application/json".into())],
                serde_json::to_vec(&reply).unwrap(),
            )
        } else if method == "PUT" && target == "/api/user/scheme-profile" {
            let val: Value = serde_json::from_slice(&body).unwrap_or(Value::Null);
            let ts = st.next_timestamp();
            let prof = val["data"].clone();
            st.profiles
                .insert(account.clone(), (prof.clone(), ts.clone()));
            Reply::Http(
                "200 OK",
                vec![("Content-Type", "application/json".into())],
                serde_json::to_vec(&json!({"profile": prof, "updateAt": ts})).unwrap(),
            )
        } else if method == "GET"
            && (target == "/api/user/scheme-packages"
                || target.starts_with("/api/user/scheme-packages?"))
        {
            if st.html_502_list {
                Reply::Http(
                    "502 Bad Gateway",
                    vec![("Content-Type", "text/html; charset=utf-8".into())],
                    b"<html><body>502 Bad Gateway</body></html>".to_vec(),
                )
            } else {
                let kind = target
                    .split("kind=")
                    .nth(1)
                    .and_then(|s| s.split('&').next())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("scheme");
                if !matches!(kind, "scheme" | "theme" | "keyboard") {
                    Reply::Http(
                        "400 Bad Request",
                        vec![("Content-Type", "application/json".into())],
                        b"{\"error\":\"invalid kind\"}".to_vec(),
                    )
                } else {
                    let pkgs: Vec<Value> = st.records.values().filter(|r| r.account == account && r.kind == kind).map(|r| {
                        json!({ "id": r.id, "schemeKey": r.scheme_key, "name": r.name, "size": r.size, "sha256": r.sha256, "createAt": r.create_at })
                    }).collect();
                    Reply::Http(
                        "200 OK",
                        vec![("Content-Type", "application/json".into())],
                        serde_json::to_vec(&json!({"packages": pkgs})).unwrap(),
                    )
                }
            }
        } else if method == "POST" && target == "/api/user/scheme-packages" {
            let val: Value = serde_json::from_slice(&body).unwrap_or(Value::Null);
            match st.begin_upload_json(&account, &val) {
                Ok(id) => Reply::Http(
                    "201 Created",
                    vec![("Content-Type", "application/json".into())],
                    serde_json::to_vec(&json!({ "id": id, "uploadUrl": format!("{base_url}/storage/{id}"), "headers": { "X-Test-Upload": "1" } })).unwrap(),
                ),
                Err((403, e)) => Reply::Http("403 Forbidden", vec![("Content-Type", "application/json".into())], serde_json::to_vec(&e).unwrap()),
                Err((_, e)) => Reply::Http("400 Bad Request", vec![("Content-Type", "application/json".into())], serde_json::to_vec(&e).unwrap()),
            }
        } else if method == "PUT" && target.starts_with("/storage/") {
            if st.fail_next_put_storage {
                st.fail_next_put_storage = false;
                Reply::Http(
                    "500 Internal Server Error",
                    vec![],
                    b"storage fail".to_vec(),
                )
            } else {
                let id: i64 = target.trim_start_matches("/storage/").parse().unwrap_or(-1);
                if let Some(staged) = st.staged.get_mut(&id) {
                    staged.bytes = Some(body);
                    Reply::Http("200 OK", vec![], Vec::new())
                } else {
                    Reply::Http("404 Not Found", vec![], b"no staged".to_vec())
                }
            }
        } else if method == "POST"
            && target.starts_with("/api/user/scheme-packages/")
            && target.ends_with("/complete")
        {
            let id: i64 = target
                .trim_start_matches("/api/user/scheme-packages/")
                .trim_end_matches("/complete")
                .parse()
                .unwrap_or(-1);
            let val: Value = if body.is_empty() {
                json!({})
            } else {
                serde_json::from_slice(&body).unwrap_or(Value::Null)
            };
            match st.complete_upload_json(&account, id, &val) {
                // Real server omits `createAt` and returns `{ id, status: "READY" }`.
                Ok(rec) => Reply::Http(
                    "200 OK",
                    vec![("Content-Type", "application/json".into())],
                    serde_json::to_vec(&json!({ "id": rec.id, "status": "READY" })).unwrap(),
                ),
                Err((409, e)) => Reply::Http(
                    "409 Conflict",
                    vec![("Content-Type", "application/json".into())],
                    serde_json::to_vec(&e).unwrap(),
                ),
                Err((403, e)) => Reply::Http(
                    "403 Forbidden",
                    vec![("Content-Type", "application/json".into())],
                    serde_json::to_vec(&e).unwrap(),
                ),
                Err((404, e)) => Reply::Http(
                    "404 Not Found",
                    vec![("Content-Type", "application/json".into())],
                    serde_json::to_vec(&e).unwrap(),
                ),
                Err((_, e)) => Reply::Http(
                    "400 Bad Request",
                    vec![("Content-Type", "application/json".into())],
                    serde_json::to_vec(&e).unwrap(),
                ),
            }
        } else if method == "GET" && target.starts_with("/api/user/scheme-packages/") {
            let id: i64 = target
                .trim_start_matches("/api/user/scheme-packages/")
                .parse()
                .unwrap_or(-1);
            if st.records.get(&id).is_some_and(|r| r.account == account) {
                Reply::Http(
                    "302 Found",
                    vec![("Location", format!("{base_url}/storage/{id}"))],
                    Vec::new(),
                )
            } else {
                Reply::Http(
                    "404 Not Found",
                    vec![],
                    b"{\"error\":\"not found\"}".to_vec(),
                )
            }
        } else if method == "GET" && target.starts_with("/storage/") {
            let id: i64 = target.trim_start_matches("/storage/").parse().unwrap_or(-1);
            if let Some(rec) = st.records.get(&id).cloned() {
                st.downloads += 1;
                if st.truncate_next_download {
                    st.truncate_next_download = false;
                    let half = (rec.bytes.len() / 2).max(1);
                    let mut out = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        rec.bytes.len()
                    )
                    .into_bytes();
                    out.extend_from_slice(&rec.bytes[..half]);
                    Reply::Raw(out)
                } else {
                    let mut data = rec.bytes;
                    if st.corrupt_next_download_sha {
                        st.corrupt_next_download_sha = false;
                        if let Some(first) = data.first_mut() {
                            *first ^= 0xFF;
                        }
                    }
                    Reply::Http(
                        "200 OK",
                        vec![("Content-Type", "application/octet-stream".into())],
                        data,
                    )
                }
            } else {
                Reply::Http("404 Not Found", vec![], Vec::new())
            }
        } else if method == "DELETE" && target.starts_with("/api/user/scheme-packages/") {
            let id: i64 = target
                .trim_start_matches("/api/user/scheme-packages/")
                .parse()
                .unwrap_or(-1);
            if st.records.get(&id).is_some_and(|r| r.account == account) {
                st.records.remove(&id);
            }
            Reply::Http(
                "200 OK",
                vec![("Content-Type", "application/json".into())],
                b"{\"success\":true}".to_vec(),
            )
        } else {
            Reply::Http("404 Not Found", vec![], b"{\"error\":\"unknown\"}".to_vec())
        }
    };

    match reply {
        Reply::Drop => Ok(()),
        Reply::Raw(raw) => stream.write_all(&raw).await,
        Reply::Http(status, extra_headers, resp_body) => {
            let mut response = format!(
                "HTTP/1.1 {status}\r\nContent-Length: {}\r\n",
                resp_body.len()
            );
            for (k, v) in extra_headers {
                response.push_str(&format!("{k}: {v}\r\n"));
            }
            response.push_str("Connection: close\r\n\r\n");
            stream.write_all(response.as_bytes()).await?;
            stream.write_all(&resp_body).await
        }
    }
}

/// Direct in-process transport backed by the same strict `FakeServerState` contract,
/// used for the fast 2,500-sequence multi-device simulation.
struct DirectTransport {
    state: Arc<Mutex<FakeServerState>>,
    account_id: i64,
    fail_after_ops: Arc<AtomicUsize>,
    fault_active: Arc<AtomicBool>,
}

impl DirectTransport {
    fn new(state: Arc<Mutex<FakeServerState>>, account_id: i64) -> Self {
        Self {
            state,
            account_id,
            fail_after_ops: Arc::new(AtomicUsize::new(usize::MAX)),
            fault_active: Arc::new(AtomicBool::new(false)),
        }
    }

    fn account_key(&self) -> String {
        format!("token-{}", self.account_id)
    }

    fn arm_disconnect_after(&self, ops: usize) {
        self.fail_after_ops.store(ops, Ordering::SeqCst);
        self.fault_active.store(true, Ordering::SeqCst);
    }

    fn clear_disconnect(&self) {
        self.fault_active.store(false, Ordering::SeqCst);
        self.fail_after_ops.store(usize::MAX, Ordering::SeqCst);
    }

    fn check_link(&self) -> Result<(), CoreError> {
        if self.fault_active.load(Ordering::SeqCst) {
            if self.fail_after_ops.load(Ordering::SeqCst) == 0 {
                return Err(CoreError::Network("simulated disconnect".into()));
            }
            self.fail_after_ops.fetch_sub(1, Ordering::SeqCst);
        }
        Ok(())
    }
}

impl CloudTransport for DirectTransport {
    async fn list(
        &self,
        kind: CloudItemKind,
    ) -> Result<BTreeMap<String, RemoteCloudPackage>, CoreError> {
        self.check_link()?;
        let mut st = self.state.lock().unwrap();
        st.requests += 1;
        Ok(st.list_kind(&self.account_key(), kind.as_str()))
    }

    async fn upload(
        &self,
        account: i64,
        kind: CloudItemKind,
        item: &PackedLocalItem,
        replaces: Option<&str>,
    ) -> Result<UploadOutcome, CoreError> {
        self.check_link()?;
        let acc = format!("token-{account}");
        let replaces_num: Option<i64> = replaces.map(|r| r.parse::<i64>().unwrap());
        let id = {
            let mut st = self.state.lock().unwrap();
            st.requests += 1;
            let body = json!({
                "kind": kind.as_str(),
                "schemeKey": item.key,
                "name": crate::cloud_packages::truncate_utf16(&item.name, crate::cloud_packages::MAX_SERVER_NAME_UTF16, &item.key),
                "size": item.bytes.len(),
                "sha256": item.sha256,
            });
            match st.begin_upload_json(&acc, &body) {
                Ok(id) => id,
                Err((403, val)) if val["code"].as_str() == Some("cloud_limit") => {
                    return Ok(UploadOutcome::LimitReached);
                }
                Err((_, val)) => {
                    return Err(CoreError::Other(
                        val["error"].as_str().unwrap_or("err").into(),
                    ));
                }
            }
        };
        self.check_link()?;
        {
            let mut st = self.state.lock().unwrap();
            st.requests += 1;
            if let Some(staged) = st.staged.get_mut(&id) {
                staged.bytes = Some(item.bytes.clone());
            }
        }
        self.check_link()?;
        let mut st = self.state.lock().unwrap();
        st.requests += 1;
        match st.complete_upload_json(&acc, id, &json!({ "replaces": replaces_num })) {
            Ok(rec) => Ok(UploadOutcome::Uploaded {
                id: rec.id.to_string(),
                updated_at: rec.create_at,
            }),
            Err((409, _)) => Ok(UploadOutcome::Conflict),
            Err((403, val)) if val["code"].as_str() == Some("cloud_limit") => {
                Ok(UploadOutcome::LimitReached)
            }
            Err((_, val)) => Err(CoreError::Other(
                val["error"].as_str().unwrap_or("complete err").into(),
            )),
        }
    }

    async fn download(
        &self,
        account: i64,
        _kind: CloudItemKind,
        remote: &RemoteCloudPackage,
    ) -> Result<Vec<u8>, CoreError> {
        self.check_link()?;
        let acc = format!("token-{account}");
        let mut st = self.state.lock().unwrap();
        st.requests += 1;
        let id: i64 = remote.id.parse().unwrap_or(-1);
        let rec = st
            .records
            .get(&id)
            .filter(|r| r.account == acc)
            .cloned()
            .ok_or_else(|| CoreError::Other("not found".into()))?;
        st.downloads += 1;
        Ok(rec.bytes)
    }

    async fn delete(&self, account: i64, id: &str) -> Result<(), CoreError> {
        self.check_link()?;
        let acc = format!("token-{account}");
        let mut st = self.state.lock().unwrap();
        st.requests += 1;
        let id_num: i64 = id.parse().unwrap_or(-1);
        if st.records.get(&id_num).is_some_and(|r| r.account == acc) {
            st.records.remove(&id_num);
        }
        Ok(())
    }
}

// =============================================================================
// 1. Inverted review proofs M1–M8 and Small 1–10
// =============================================================================

#[tokio::test]
async fn m1_s3_s8_real_server_replaces_integer_updated_at_and_utf16_name_truncation() {
    let server = FakeHttpServer::start(FakeServerState::new("pro", 30, 30, 20)).await;
    let dev = TestDevice::new(101, true);
    // 64 surrogate-pair emojis = 128 UTF-16 code units (> server's 100-unit cap).
    let long_emoji_name: String = std::iter::repeat('🌸').take(60).collect();
    assert_eq!(long_emoji_name.encode_utf16().count(), 120);
    dev.write_own_theme("my.replaces-1111111111", &long_emoji_name, "#112233", None);

    // 1. Initial upload: real server omits `createAt`, yet client fills `updated_at` and truncates UTF-16 name <= 100.
    let initial = dev.sync_http(&server.url, true).await.unwrap();
    assert_eq!(initial.items[0].state, "synced");
    assert!(
        initial.items[0].updated_at.is_some(),
        "updated_at must be populated even when complete omits createAt"
    );
    assert!(
        !initial.themes_changed,
        "upload-only sync must report themes_changed = false"
    );

    // 2. Edit and re-sync -> client sends integer `replaces: 1` (NOT string), strict real-server check accepts!
    dev.write_own_theme("my.replaces-1111111111", "改版主题", "#445566", None);
    let updated = dev.sync_http(&server.url, true).await.unwrap();
    assert_eq!(updated.items[0].state, "synced");
    let sent = server
        .state
        .lock()
        .unwrap()
        .last_complete_body
        .clone()
        .unwrap();
    assert!(
        sent["replaces"].is_i64(),
        "replaces must be a JSON integer, got {sent}"
    );
    assert_eq!(sent["replaces"].as_i64(), Some(1));
    server.shutdown().await;
}

#[tokio::test]
async fn m2_deleting_or_switching_off_full_conflict_copy_never_destroys_other_device_edit() {
    let server = FakeHttpServer::start(FakeServerState::new("free", 1, 1, 1)).await;
    let dev_a = TestDevice::new(102, true);
    let dev_b = TestDevice::new(102, true);

    dev_a.write_own_theme("my.loss-1111111111", "主主题", "#111111", None);
    dev_a.sync_http(&server.url, true).await.unwrap();
    dev_b.sync_http(&server.url, true).await.unwrap();

    // Offline edits on both: A uploads #AA0000; B edits to #00BB00 and syncs at limit=1.
    dev_a.write_own_theme("my.loss-1111111111", "主主题", "#AA0000", None);
    dev_a.sync_http(&server.url, true).await.unwrap();

    dev_b.write_own_theme("my.loss-1111111111", "主主题", "#00BB00", None);
    let res_b = dev_b.sync_http(&server.url, true).await.unwrap();
    assert!(res_b.themes_changed);
    // Cloud item stays at original ID (synced), B's moved copy is `full` (no `conflict` state).
    assert!(res_b.items.iter().all(|i| i.state != "conflict"));
    let orig = res_b
        .items
        .iter()
        .find(|i| i.key == "my.loss-1111111111")
        .unwrap();
    assert_eq!(orig.state, "synced");
    let moved = res_b
        .items
        .iter()
        .find(|i| i.key != "my.loss-1111111111" && i.state == "full")
        .unwrap();
    let moved_key = moved.key.clone();
    assert!(moved_key.starts_with("my.loss-1111111111-"));

    // User on B deletes the local-only `full` copy -> cloud item MUST stay A's #AA0000!
    theme_store::delete_theme(&dev_b.theme_path, &moved_key).unwrap();
    dev_b.sync_http(&server.url, true).await.unwrap();
    dev_a.sync_http(&server.url, true).await.unwrap();

    let a_themes = theme_store::list_own_themes_for_cloud(&dev_a.theme_path).unwrap();
    let b_themes = theme_store::list_own_themes_for_cloud(&dev_b.theme_path).unwrap();
    let cloud_has_aa = server
        .state
        .lock()
        .unwrap()
        .records
        .values()
        .any(|r| String::from_utf8_lossy(&r.bytes).contains("#AA0000"));
    assert!(a_themes.iter().any(|t| t.export_json.contains("#AA0000")));
    assert!(b_themes.iter().any(|t| t.export_json.contains("#AA0000")));
    assert!(
        cloud_has_aa,
        "Device A edit #AA0000 must survive everywhere"
    );
    server.shutdown().await;
}

#[tokio::test]
async fn m3_toggle_sync_on_uses_one_conflict_rule_and_preserves_both_edits() {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
    let dev_a = TestDevice::new(103, true);
    let dev_b = TestDevice::new(103, true);

    dev_a.write_own_theme("my.tog-2222222222", "切换主题", "#111111", None);
    dev_a.sync_http(&server.url, true).await.unwrap();
    dev_b.sync_http(&server.url, true).await.unwrap();
    dev_b
        .set_synced_http(
            &server.url,
            CloudItemKind::Theme,
            "my.tog-2222222222",
            false,
        )
        .await
        .unwrap();

    // A edits to #CC00CC and re-enables sync.
    dev_a.write_own_theme("my.tog-2222222222", "切换主题", "#CC00CC", None);
    dev_a
        .set_synced_http(&server.url, CloudItemKind::Theme, "my.tog-2222222222", true)
        .await
        .unwrap();

    // B (still on #111111) switches sync back ON -> must NOT overwrite cloud's #CC00CC!
    let toggled = dev_b
        .set_synced_http(&server.url, CloudItemKind::Theme, "my.tog-2222222222", true)
        .await
        .unwrap();
    assert_eq!(toggled.state, "synced");
    dev_a.sync_http(&server.url, true).await.unwrap();

    let a_themes = theme_store::list_own_themes_for_cloud(&dev_a.theme_path).unwrap();
    let b_themes = theme_store::list_own_themes_for_cloud(&dev_b.theme_path).unwrap();
    assert!(a_themes.iter().any(|t| t.export_json.contains("#CC00CC")));
    assert!(b_themes.iter().any(|t| t.export_json.contains("#CC00CC")));
    assert!(a_themes.iter().any(|t| t.export_json.contains("#111111")));
    assert!(b_themes.iter().any(|t| t.export_json.contains("#111111")));
    server.shutdown().await;
}

#[tokio::test]
async fn m4_rule3_rule4_legacy_colliding_ids_keep_both_devices_active_looks_market_and_profile_quiet()
 {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
    let dev_a = TestDevice::new(104, true);
    let dev_b = TestDevice::new(104, true);

    // Both devices start with legacy colliding `my.blank-2` and `my.qwerty26#compact`!
    dev_a.write_own_theme("my.blank-2", "粉色主题", "#FF00AA", None);
    theme_store::apply_theme(&dev_a.theme_path, "my.blank-2").unwrap();
    theme_store::set_theme_adjustment(&dev_a.theme_path, "cornerRadius", Some(json!(20.0)))
        .unwrap();
    dev_a.write_own_keyboard("my.qwerty26", "A键盘", "a");
    keyboard_store::apply_keyboard(&dev_a.keyboard_path, "my.qwerty26#compact").unwrap();

    dev_b.write_own_theme("my.blank-2", "绿色主题", "#00AA00", None);
    theme_store::apply_theme(&dev_b.theme_path, "my.blank-2").unwrap();
    theme_store::set_theme_adjustment(&dev_b.theme_path, "cornerRadius", Some(json!(8.0))).unwrap();
    dev_b.write_own_keyboard("my.qwerty26", "B键盘", "z");
    keyboard_store::apply_keyboard(&dev_b.keyboard_path, "my.qwerty26#compact").unwrap();

    // Seed a market-state.json installed record on Device B pointing to `my.blank-2` and `my.qwerty26`.
    fs::create_dir_all(&dev_b.core.env().data_dir).unwrap();
    fs::write(
        dev_b.core.env().data_dir.join("market-state.json"),
        serde_json::to_vec_pretty(&json!({
            "installed": {
                "mkt-theme-1": { "kind": "theme", "localId": "my.blank-2", "contentHash": "abc" },
                "mkt-kb-1": { "kind": "keyboard", "localId": "my.qwerty26", "contentHash": "def" }
            },
            "blockedAuthors": []
        }))
        .unwrap(),
    )
    .unwrap();

    // Seed matching profile settings on both devices (both used `my.blank-2` and `my.qwerty26#compact`).
    scheme_sync::set_preferences(
        &dev_a.core,
        Some(true),
        None,
        None,
        Some(json!({
            "ime_ui": { "color_scheme": "light", "theme_id": "my.blank-2", "theme_adjustments": { "cornerRadius": 20.0 } },
            "android": { "active_keyboard": "my.qwerty26#compact" }
        })),
    )
    .unwrap();
    scheme_sync::set_preferences(
        &dev_b.core,
        Some(true),
        None,
        None,
        Some(json!({
            "ime_ui": { "color_scheme": "light", "theme_id": "my.blank-2", "theme_adjustments": { "cornerRadius": 8.0 } },
            "android": { "active_keyboard": "my.qwerty26#compact" }
        })),
    )
    .unwrap();

    // Device A syncs cloud items and uploads its profile first.
    dev_a.sync_http(&server.url, true).await.unwrap();
    scheme_sync::upload_profile_at(&dev_a.core, &server.url)
        .await
        .unwrap();

    // Device B syncs cloud items -> conflict moves B's own theme & keyboard to `my.*-<10hex>`.
    let res_b = dev_b.sync_http(&server.url, true).await.unwrap();
    assert!(res_b.themes_changed && res_b.keyboards_changed);

    // 1. Device B's active theme + adjustments + active keyboard#compact are preserved under its moved IDs!
    let b_active_theme = theme_store::read_current_theme_source(&dev_b.theme_path)
        .unwrap()
        .unwrap();
    assert_ne!(b_active_theme.id(), "my.blank-2");
    assert!(b_active_theme.id().starts_with("my.blank-2-"));
    let b_compiled_theme = fs::read_to_string(&dev_b.theme_path).unwrap();
    assert!(b_compiled_theme.contains("#00AA00"));
    assert_eq!(
        theme_store::get_theme_adjustments(&dev_b.theme_path)
            .unwrap()
            .corner_radius,
        Some(8.0)
    );

    let b_active_kb = keyboard_store::resolve_active_keyboard(&dev_b.keyboard_path);
    assert_ne!(b_active_kb.id, "my.qwerty26");
    assert!(b_active_kb.id.starts_with("my.qwerty26-"));
    assert_eq!(b_active_kb.variant.as_deref(), Some("compact"));
    assert_eq!(
        b_active_kb
            .last_variants
            .get(&b_active_kb.id)
            .map(String::as_str),
        Some("compact")
    );

    // 2. Market installed record on Device B was repointed to the moved IDs!
    let market_json: Value = serde_json::from_slice(
        &fs::read(dev_b.core.env().data_dir.join("market-state.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(
        market_json["installed"]["mkt-theme-1"]["localId"],
        b_active_theme.id()
    );
    assert_eq!(
        market_json["installed"]["mkt-kb-1"]["localId"],
        b_active_kb.id
    );

    // 3. Profile sync on Device B:
    //    - export_profile still reports `my.blank-2` and `my.qwerty26#compact` (never uploads moved ID!)
    //    - fetch_profile suppresses aliased `my.blank-2` and `my.qwerty26#compact` from offer -> no dialog, no switch!
    let b_exported = scheme_sync::export_profile(&dev_b.core).unwrap();
    assert_eq!(b_exported["settings"]["ime_ui"]["theme_id"], "my.blank-2");
    assert_eq!(
        b_exported["settings"]["android"]["active_keyboard"],
        "my.qwerty26#compact"
    );

    let b_fetched = scheme_sync::fetch_profile_at(&dev_b.core, &server.url)
        .await
        .unwrap();
    assert!(
        b_fetched["offer"]["settings"]["ime_ui"]
            .get("theme_id")
            .is_none(),
        "offer must not hijack B's moved theme"
    );
    assert!(
        b_fetched["offer"]["settings"]["android"]
            .get("active_keyboard")
            .is_none(),
        "offer must not hijack B's moved keyboard"
    );

    // Even if Flutter writes B's moved active IDs into preferences, dirty stays false and export still maps back!
    dev_b
        .core
        .update_state(|s| s.scheme_profile_dirty = false)
        .unwrap();
    scheme_sync::set_preferences(
        &dev_b.core,
        None,
        None,
        None,
        Some(json!({
            "ime_ui": { "color_scheme": "light", "theme_id": b_active_theme.id(), "theme_adjustments": { "cornerRadius": 8.0 } },
            "android": { "active_keyboard": format!("{}#compact", b_active_kb.id) }
        })),
    )
    .unwrap();
    assert!(
        !dev_b.core.state().scheme_profile_dirty,
        "writing moved IDs back must not mark profile dirty"
    );

    // 4. Device A syncs again -> A stays on Pink `my.blank-2` with `cornerRadius: 20.0`, no switch, no profile diff!
    dev_a.sync_http(&server.url, true).await.unwrap();
    let a_active_theme = theme_store::read_current_theme_source(&dev_a.theme_path)
        .unwrap()
        .unwrap();
    assert_eq!(a_active_theme.id(), "my.blank-2");
    assert_eq!(a_active_theme.name(), "粉色主题");
    assert!(
        fs::read_to_string(&dev_a.theme_path)
            .unwrap()
            .contains("#FF00AA")
    );
    assert_eq!(
        theme_store::get_theme_adjustments(&dev_a.theme_path)
            .unwrap()
            .corner_radius,
        Some(20.0)
    );
    let a_active_kb = keyboard_store::resolve_active_keyboard(&dev_a.keyboard_path);
    assert_eq!(a_active_kb.id, "my.qwerty26");
    assert_eq!(a_active_kb.variant.as_deref(), Some("compact"));
    let a_fetched = scheme_sync::fetch_profile_at(&dev_a.core, &server.url)
        .await
        .unwrap();
    assert_eq!(
        a_fetched["offer"]["settings"],
        json!({}),
        "Device A must see zero profile diff"
    );

    // 5. As soon as user on B explicitly picks another theme (`keytao.sky`), the alias drops and profile sync resumes!
    scheme_sync::set_preferences(
        &dev_b.core,
        None,
        None,
        None,
        Some(json!({
            "ime_ui": { "color_scheme": "light", "theme_id": "keytao.sky", "theme_adjustments": {} },
            "android": { "active_keyboard": format!("{}#compact", b_active_kb.id) }
        })),
    )
    .unwrap();
    assert!(dev_b.core.state().scheme_profile_dirty);
    assert!(
        move_aliases_for_account(&dev_b.core, Some(104))
            .keys()
            .all(|k| !k.starts_with("theme:"))
    );
    assert_eq!(
        scheme_sync::export_profile(&dev_b.core).unwrap()["settings"]["ime_ui"]["theme_id"],
        "keytao.sky"
    );

    server.shutdown().await;
}

#[tokio::test]
async fn conflict_move_killed_between_every_step_recovers_without_loss_or_second_copy() {
    for kill_point in [
        ConflictKillPoint::AfterCopy,
        ConflictKillPoint::AfterRepoint,
        ConflictKillPoint::AfterCloudWrite,
    ] {
        let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
        let dev_a = TestDevice::new(105, true);
        let dev_b = TestDevice::new(105, true);

        dev_a.write_own_theme("my.crash-1", "云端主题", "#AA1111", None);
        dev_a.sync_http(&server.url, true).await.unwrap();

        dev_b.write_own_theme("my.crash-1", "本地主题", "#11AA11", None);
        theme_store::apply_theme(&dev_b.theme_path, "my.crash-1").unwrap();
        theme_store::set_theme_adjustment(&dev_b.theme_path, "cornerRadius", Some(json!(15.0)))
            .unwrap();

        set_test_conflict_kill_point(&dev_b.core, Some(kill_point));
        let err = dev_b.sync_http(&server.url, true).await.unwrap_err();
        assert!(
            err.to_string().contains("__test_conflict_kill__"),
            "{kill_point:?}: {err}"
        );

        // Even if A updates `my.crash-1` while B was dead after AfterCloudWrite, B must NOT create a second copy!
        if kill_point == ConflictKillPoint::AfterCloudWrite {
            dev_a.write_own_theme("my.crash-1", "云端主题", "#AA2222", None);
            dev_a.sync_http(&server.url, true).await.unwrap();
        }

        // Recovery run finishes cleanly with exactly 2 themes (original + 1 moved copy, NEVER 3!).
        dev_b.sync_http(&server.url, true).await.unwrap();
        let b_themes = theme_store::list_own_themes_for_cloud(&dev_b.theme_path).unwrap();
        assert_eq!(
            b_themes.len(),
            2,
            "{kill_point:?}: must create exactly one moved copy"
        );
        assert!(
            b_themes.iter().any(|t| t.export_json.contains("#11AA11")),
            "{kill_point:?}: B's edit lost"
        );
        let expected_cloud = if kill_point == ConflictKillPoint::AfterCloudWrite {
            "#AA2222"
        } else {
            "#AA1111"
        };
        assert!(
            b_themes
                .iter()
                .any(|t| t.id == "my.crash-1" && t.export_json.contains(expected_cloud))
        );
        let active = theme_store::read_current_theme_source(&dev_b.theme_path)
            .unwrap()
            .unwrap();
        assert_ne!(active.id(), "my.crash-1");
        assert_eq!(
            theme_store::get_theme_adjustments(&dev_b.theme_path)
                .unwrap()
                .corner_radius,
            Some(15.0)
        );

        server.shutdown().await;
    }
}

#[test]
fn m8_save_cloud_theme_preserves_manual_edits_and_rolls_back_active_theme_and_keyboard_on_error() {
    // Part A: Manual edit on theme.yaml is preserved as a copy when cloud update arrives.
    let dir = tempfile::tempdir().unwrap();
    let theme_path = dir.path().join("theme.yaml");
    let v1 = json!({
        "version": 3,
        "meta": { "id": "my.man-1111111111", "name": "手动主题", "appearance": "both" },
        "common": { "accentColor": "#111111" }
    });
    let v2 = json!({
        "version": 3,
        "meta": { "id": "my.man-1111111111", "name": "手动主题", "appearance": "both" },
        "common": { "accentColor": "#222222" }
    });
    theme_store::save_cloud_theme(&theme_path, "my.man-1111111111", &v1.to_string()).unwrap();
    theme_store::apply_theme(&theme_path, "my.man-1111111111").unwrap();
    let mut compiled: Value =
        serde_yaml::from_str(&fs::read_to_string(&theme_path).unwrap()).unwrap();
    compiled["candidate"]["labelSuffix"] = json!(")");
    fs::write(&theme_path, serde_yaml::to_string(&compiled).unwrap()).unwrap();

    theme_store::save_cloud_theme(&theme_path, "my.man-1111111111", &v2.to_string()).unwrap();
    let after_val: Value = serde_yaml::from_str(&fs::read_to_string(&theme_path).unwrap()).unwrap();
    let own_count = theme_store::list_own_themes_for_cloud(&theme_path)
        .unwrap()
        .len();
    assert_eq!(
        after_val
            .pointer("/candidate/labelSuffix")
            .and_then(Value::as_str),
        Some(")")
    );
    assert_eq!(
        own_count, 2,
        "manual edit must be preserved as its own copy"
    );

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;

        // Part B: Active theme.yaml write failure leaves BOTH themes/<id>.yaml and theme.yaml at old V1!
        let dir2 = tempfile::tempdir().unwrap();
        let root2 = dir2.path().join("root");
        fs::create_dir_all(root2.join("themes")).unwrap();
        let tp2 = root2.join("theme.yaml");
        theme_store::save_cloud_theme(&tp2, "my.ro-1111111111", &json!({
            "version": 3, "meta": { "id": "my.ro-1111111111", "name": "旧版", "appearance": "both" },
            "common": { "accentColor": "#111111" }
        }).to_string()).unwrap();
        theme_store::apply_theme(&tp2, "my.ro-1111111111").unwrap();
        let orig_mode = fs::metadata(&root2).unwrap().permissions().mode();
        fs::set_permissions(&root2, fs::Permissions::from_mode(0o555)).unwrap();
        let res = theme_store::save_cloud_theme(&tp2, "my.ro-1111111111", &json!({
            "version": 3, "meta": { "id": "my.ro-1111111111", "name": "新版", "appearance": "both" },
            "common": { "accentColor": "#999999" }
        }).to_string());
        fs::set_permissions(&root2, fs::Permissions::from_mode(orig_mode)).unwrap();
        assert!(res.is_err());
        let lib_src = fs::read_to_string(root2.join("themes/my.ro-1111111111.yaml")).unwrap();
        let active_compiled = fs::read_to_string(&tp2).unwrap();
        assert!(
            lib_src.contains("#111111") && !lib_src.contains("#999999"),
            "source must stay at old V1"
        );
        assert!(
            active_compiled.contains("#111111"),
            "compiled theme.yaml must stay at old V1"
        );

        // Part C: Active keyboard.yaml write failure leaves BOTH keyboards/<id>.yaml and keyboard.yaml at old V1!
        let dir3 = tempfile::tempdir().unwrap();
        let root3 = dir3.path().join("root");
        fs::create_dir_all(root3.join("keyboards")).unwrap();
        let kp3 = root3.join("keyboard.yaml");
        let kb_v1 = json!({ "version": 2, "meta": { "id": "my.rokb-1111111111", "name": "旧键盘" }, "rows": [[{"label": "old", "value": "old"}]] });
        let kb_v2 = json!({ "version": 2, "meta": { "id": "my.rokb-1111111111", "name": "新键盘" }, "rows": [[{"label": "new", "value": "new"}]] });
        keyboard_store::save_cloud_keyboard(&kp3, "my.rokb-1111111111", &kb_v1.to_string())
            .unwrap();
        keyboard_store::apply_keyboard(&kp3, "my.rokb-1111111111").unwrap();
        let orig_mode3 = fs::metadata(&root3).unwrap().permissions().mode();
        fs::set_permissions(&root3, fs::Permissions::from_mode(0o555)).unwrap();
        let res3 =
            keyboard_store::save_cloud_keyboard(&kp3, "my.rokb-1111111111", &kb_v2.to_string());
        fs::set_permissions(&root3, fs::Permissions::from_mode(orig_mode3)).unwrap();
        assert!(res3.is_err());
        let kb_lib = fs::read_to_string(root3.join("keyboards/my.rokb-1111111111.yaml")).unwrap();
        let kb_active = fs::read_to_string(&kp3).unwrap();
        assert!(
            kb_lib.contains("old") && !kb_lib.contains("new"),
            "keyboard source must stay at old V1"
        );
        assert!(
            kb_active.contains("old"),
            "active keyboard.yaml must stay at old V1"
        );
    }
}

#[tokio::test]
async fn m7_html_404_old_server_surfaces_http_404_error() {
    let mut ms = FakeServerState::new("lite", 10, 10, 10);
    ms.html_404_usage = true;
    let server = FakeHttpServer::start(ms).await;
    let dev = TestDevice::new(106, true);
    let err = get_cloud_usage_at(&dev.core, &server.url)
        .await
        .unwrap_err();
    let lower = err.to_string().to_lowercase();
    assert!(
        lower.contains("404") && lower.contains("not found"),
        "unexpected error: {err}"
    );
    server.shutdown().await;
}

#[tokio::test]
async fn m5_hostile_images_sha_poisoning_zip_bomb_and_windows_device_names_rejected() {
    // All bundled theme JPEGs must pass our strict JPEG validator.
    let bg_root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../keytao-theme/backgrounds");
    for entry in fs::read_dir(&bg_root).unwrap().flatten() {
        let p = entry.path();
        if p.extension().and_then(|e| e.to_str()) == Some("jpg") {
            let bytes = fs::read(&p).unwrap();
            assert!(
                validate_image_bytes("jpg", &bytes),
                "bundled JPEG {} must pass",
                p.display()
            );
        }
    }
    // 4096 edge accepted, 4097 rejected.
    assert!(validate_image_bytes(
        "png",
        &sample_png_with_size(4096, 1, b"ok")
    ));
    assert!(!validate_image_bytes(
        "png",
        &sample_png_with_size(4097, 1, b"too-wide")
    ));

    // Shared Windows reserved device name check across schemes, themes, and keyboards.
    for bad in ["CON", "nul", "COM1", "LPT9", "my.CON", "my.aux.theme"] {
        assert!(source::has_windows_reserved_segment(bad));
        assert!(source::validate_theme_id(bad).is_err());
        assert!(keyboard_store::validate_keyboard_id(bad).is_err());
        assert!(scheme::validate_scheme_key(bad).is_err());
    }

    let server = FakeHttpServer::start(FakeServerState::new("pro", 30, 30, 20)).await;
    let dev = TestDevice::new(107, true);

    let real_png = sample_png_bytes(b"user-real-family-photo");
    let real_img_id = install_custom_bg(&dev.theme_path, "png", &real_png);
    let bg_dir = dev.theme_path.with_file_name("theme-backgrounds");

    // 7a: Fake JPEG reusing real_img_id (SHA-256 mismatch) -> rejected, real PNG untouched.
    let fake_jpg = b"\xFF\xD8\xFFthis-is-not-a-valid-jpeg-at-all-poisoned-payload".to_vec();
    let poison_zip = make_zip(&[
        ("theme.json", json!({"version":3,"meta":{"id":"my.poison-1111111111","name":"毒","appearance":"both"},"light":{"pc":{"panel":{"backgroundImage":real_img_id}}}}).to_string().as_bytes(), None),
        (&format!("images/{real_img_id}.jpg"), &fake_jpg, None),
    ]);
    assert!(unpack_and_validate_theme("my.poison-1111111111", &poison_zip).is_err());

    // 7b: 65535x65535 JPEG bomb -> rejected.
    let mut jpeg_bomb = vec![
        0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0x03, 0x01, 0x22, 0x00,
        0x02, 0x11, 0x01, 0x03, 0x11, 0x01, 0xFF, 0xD9,
    ];
    while jpeg_bomb.len() < 32 {
        jpeg_bomb.push(0);
    }
    let bomb_id = format!("custom-{:x}", Sha256::digest(&jpeg_bomb));
    let bomb_zip = make_zip(&[
        ("theme.json", json!({"version":3,"meta":{"id":"my.jpgbomb-1111111111","name":"炸弹","appearance":"both"},"light":{"pc":{"panel":{"backgroundImage":bomb_id}}}}).to_string().as_bytes(), None),
        (&format!("images/{bomb_id}.jpg"), &jpeg_bomb, None),
    ]);
    assert!(unpack_and_validate_theme("my.jpgbomb-1111111111", &bomb_zip).is_err());

    // 7c: 8192x8192 truncated fake PNG -> rejected.
    let mut fake_png_8k = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".to_vec();
    fake_png_8k.extend_from_slice(&8192u32.to_be_bytes());
    fake_png_8k.extend_from_slice(&8192u32.to_be_bytes());
    fake_png_8k.extend_from_slice(b"NOT_A_REAL_PNG");
    let png8k_id = format!("custom-{:x}", Sha256::digest(&fake_png_8k));
    let png8k_zip = make_zip(&[
        ("theme.json", json!({"version":3,"meta":{"id":"my.png8k-1111111111","name":"8K","appearance":"both"},"light":{"pc":{"panel":{"backgroundImage":png8k_id}}}}).to_string().as_bytes(), None),
        (&format!("images/{png8k_id}.png"), &fake_png_8k, None),
    ]);
    assert!(unpack_and_validate_theme("my.png8k-1111111111", &png8k_zip).is_err());

    // 7h: 11 MiB zero-filled fake JPEG zip bomb -> rejected before writing anything to disk!
    let mut zero_jpg = vec![0u8; 11 * 1024 * 1024];
    zero_jpg[0] = 0xFF;
    zero_jpg[1] = 0xD8;
    zero_jpg[2] = 0xFF;
    let zb_id = format!("custom-{:x}", Sha256::digest(&zero_jpg));
    let zb_zip = make_zip(&[
        ("theme.json", json!({"version":3,"meta":{"id":"my.zipbomb-1111111111","name":"零炸弹","appearance":"both"},"light":{"pc":{"panel":{"backgroundImage":zb_id}}}}).to_string().as_bytes(), None),
        (&format!("images/{zb_id}.jpg"), &zero_jpg, None),
    ]);
    assert!(unpack_and_validate_theme("my.zipbomb-1111111111", &zb_zip).is_err());

    // 7e: Windows reserved keyboard ID `CON` from server is ignored/rejected and never written.
    let con_kb = json!({"version":2,"meta":{"id":"CON","name":"设备名键盘"},"rows":[[{"label":"a","value":"a"}]]}).to_string().into_bytes();
    server.state.lock().unwrap().insert_raw_record(
        "token-107",
        "keyboard",
        "CON",
        "设备名键盘",
        con_kb,
    );
    dev.sync_http(&server.url, true).await.unwrap();
    assert!(
        !dev.keyboard_path
            .with_file_name("keyboards/CON.yaml")
            .exists()
    );
    assert!(!bg_dir.join(format!("{real_img_id}.jpg")).exists());
    assert_eq!(
        fs::read(bg_dir.join(format!("{real_img_id}.png"))).unwrap(),
        real_png
    );
    server.shutdown().await;
}

fn last_synced_account_id(core: &Core) -> Option<i64> {
    let path = core
        .env()
        .data_dir
        .join(crate::input_memory::MEMORY_STATE_FILE);
    let state: serde_json::Value = serde_json::from_slice(&fs::read(path).ok()?).ok()?;
    state["lastSyncedAccountId"].as_i64()
}

/// The yes of the consent dialog.
fn accept_consent(core: &Core, account: i64) {
    let path = core
        .env()
        .data_dir
        .join(crate::input_memory::MEMORY_STATE_FILE);
    let mut state: serde_json::Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    state["consents"][account.to_string()] = crate::input_memory::CONSENT_YES.into();
    fs::write(path, state.to_string()).unwrap();
}

#[tokio::test]
async fn m6_account_switch_asks_consent_and_blocks_leak_and_mid_download_write() {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
    let dev = TestDevice::new(201, true);

    let photo = sample_png_bytes(b"account-a-private-photo");
    let photo_id = install_custom_bg(&dev.theme_path, "png", &photo);
    dev.write_own_theme(
        "my.priv-1111111111",
        "A的私密照片主题",
        "#123456",
        Some(&photo_id),
    );
    dev.sync_http(&server.url, true).await.unwrap();
    assert_eq!(last_synced_account_id(&dev.core), Some(201));

    // Account A signs out; Account B signs in on the same device!
    dev.switch_account(202);
    assert_eq!(cloud_consent(&dev.core), CloudConsent::Ask);
    let reqs_before = server.state.lock().unwrap().requests;
    dev.sync_http(&server.url, true).await.unwrap();
    assert_eq!(
        server.state.lock().unwrap().requests,
        reqs_before,
        "account B must send 0 requests before yes"
    );
    let b_count = server
        .state
        .lock()
        .unwrap()
        .records
        .values()
        .filter(|r| r.account == "token-202")
        .count();
    assert_eq!(
        b_count, 0,
        "Account A's private photo theme must NOT leak to Account B!"
    );

    // Mid-download account switch check: transport switches account during download -> write MUST be aborted!
    struct SwitchDuringDownload {
        core: Arc<Core>,
        payload: Vec<u8>,
        sha: String,
    }
    impl CloudTransport for SwitchDuringDownload {
        async fn list(
            &self,
            _: CloudItemKind,
        ) -> Result<BTreeMap<String, RemoteCloudPackage>, CoreError> {
            let mut m = BTreeMap::new();
            m.insert(
                "my.race-1111111111".into(),
                RemoteCloudPackage {
                    id: "77".into(),
                    scheme_key: "my.race-1111111111".into(),
                    name: "竞态主题".into(),
                    size: self.payload.len() as u64,
                    sha256: self.sha.clone(),
                    create_at: "2026-12-31T00:00:01Z".into(),
                },
            );
            Ok(m)
        }
        async fn upload(
            &self,
            _: i64,
            _: CloudItemKind,
            _: &PackedLocalItem,
            _: Option<&str>,
        ) -> Result<UploadOutcome, CoreError> {
            unreachable!()
        }
        async fn download(
            &self,
            _: i64,
            _: CloudItemKind,
            _: &RemoteCloudPackage,
        ) -> Result<Vec<u8>, CoreError> {
            // Switch account right before returning bytes so only the pre-write check catches it!
            self.core
                .update_state(|s| {
                    s.user = Some(json!({"id": 999}));
                    s.auth_token = Some("token-999".into());
                })
                .unwrap();
            Ok(self.payload.clone())
        }
        async fn delete(&self, _: i64, _: &str) -> Result<(), CoreError> {
            Ok(())
        }
    }
    let dev2 = TestDevice::new(301, true);
    let payload = json!({"version":3,"meta":{"id":"my.race-1111111111","name":"竞态主题","appearance":"both"},"common":{"accentColor":"#123456"}}).to_string().into_bytes();
    let sha = format!("{:x}", Sha256::digest(&payload));
    let race_t = SwitchDuringDownload {
        core: dev2.core.clone(),
        payload,
        sha,
    };
    let res = download_cloud_item_with_transport(
        &dev2.core,
        &dev2.theme_path,
        &dev2.keyboard_path,
        &race_t,
        CloudItemKind::Theme,
        "my.race-1111111111",
    )
    .await;
    assert!(matches!(res, Err(CoreError::Permission(_))));
    assert!(!theme_store::is_own_theme_installed(
        &dev2.theme_path,
        "my.race-1111111111"
    ));

    server.shutdown().await;
}

#[tokio::test]
async fn m8_3_s1_s7_profile_variant_prefetch_broken_theme_backup_fonts_and_409_no_throttle() {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
    let dev_a = TestDevice::new(301, true);
    let dev_b = TestDevice::new(301, true);

    // 9a: Japanese keyboard + #romaji + numberRows round-trip.
    let jp = keyboard_store::duplicate_keyboard(
        &dev_a.keyboard_path,
        "keytao.japanese",
        Some("我的日语"),
    )
    .unwrap();
    dev_a.sync_http(&server.url, true).await.unwrap();
    let res_b = dev_b.sync_http(&server.url, true).await.unwrap();
    assert!(res_b.keyboards_changed);
    assert!(
        keyboard_store::apply_synced_keyboard(&dev_b.keyboard_path, &format!("{}#romaji", jp.id))
            .unwrap()
    );
    let active_jp = keyboard_store::resolve_active_keyboard(&dev_b.keyboard_path);
    assert_eq!(active_jp.id, jp.id);
    assert_eq!(active_jp.variant.as_deref(), Some("romaji"));
    assert!(!active_jp.layout.number_rows.is_empty());

    // 9b (M8.3): Profile selects newly added `#compact` on an already-installed own keyboard.
    dev_a.write_own_keyboard_variants("my.var-1111111111", "变体测试", "a", false);
    dev_a.sync_http(&server.url, true).await.unwrap();
    dev_b.sync_http(&server.url, true).await.unwrap();
    // Now A adds `#compact` and uploads; B has NOT synced cloud_items yet when profile arrives!
    dev_a.write_own_keyboard_variants("my.var-1111111111", "变体测试", "a", true);
    dev_a.sync_http(&server.url, true).await.unwrap();
    let profile = json!({
        "version": 1, "active_scheme": null, "packages": [],
        "settings": { "android": { "active_keyboard": "my.var-1111111111#compact" } }
    });
    let root_b = dev_b.dir.path().join("looks");
    scheme_sync::apply_profile_at(&dev_b.core, profile, &root_b, &server.url)
        .await
        .unwrap();
    assert!(
        keyboard_store::apply_synced_keyboard(&dev_b.keyboard_path, "my.var-1111111111#compact")
            .unwrap()
    );

    // 9c (Small 7): Broken local theme file is backed up before cloud theme writes.
    dev_a.write_own_theme("my.brk-1111111111", "好主题", "#334455", None);
    dev_a.sync_http(&server.url, true).await.unwrap();
    let themes_dir_b = dev_b.theme_path.with_file_name("themes");
    fs::create_dir_all(&themes_dir_b).unwrap();
    fs::write(
        themes_dir_b.join("my.brk-1111111111.yaml"),
        "version: [broken",
    )
    .unwrap();
    dev_b.sync_http(&server.url, true).await.unwrap();
    let backups: Vec<_> = fs::read_dir(&themes_dir_b)
        .unwrap()
        .flatten()
        .filter(|e| {
            e.file_name()
                .to_string_lossy()
                .starts_with("my.brk-1111111111.broken-")
        })
        .collect();
    assert_eq!(
        backups.len(),
        1,
        "broken local theme must be backed up before overwriting"
    );
    assert_eq!(
        fs::read_to_string(backups[0].path()).unwrap(),
        "version: [broken"
    );
    assert!(theme_store::is_own_theme_installed(
        &dev_b.theme_path,
        "my.brk-1111111111"
    ));

    // 9d: Missing imported font preserved verbatim with zero re-uploads.
    let font_doc = json!({
        "version": 3, "meta": { "id": "my.font-1111111111", "name": "自定义字体", "appearance": "both" },
        "common": { "accentColor": "#556677", "font": { "family": "MyPrivateImportedFont" } }
    });
    theme_store::save_cloud_theme(
        &dev_a.theme_path,
        "my.font-1111111111",
        &font_doc.to_string(),
    )
    .unwrap();
    dev_a.sync_http(&server.url, true).await.unwrap();
    dev_b.sync_http(&server.url, true).await.unwrap();
    theme_store::apply_theme(&dev_b.theme_path, "my.font-1111111111").unwrap();
    let resolved = keytao_theme::resolve_theme_from_paths_with_system_scheme(
        None,
        Some(&dev_b.theme_path),
        EffectiveColorScheme::Light,
    );
    assert_eq!(resolved.font.effective_family, None);
    assert!(
        fs::read_to_string(themes_dir_b.join("my.font-1111111111.yaml"))
            .unwrap()
            .contains("MyPrivateImportedFont")
    );
    let u0 = server.state.lock().unwrap().uploads;
    dev_b.sync_http(&server.url, true).await.unwrap();
    assert_eq!(server.state.lock().unwrap().uploads, u0);

    // 9e (Small 1): 3x 409 exhaustion must NOT stamp 10-minute throttle!
    dev_a.write_own_theme("my.loop409-1111111111", "409测试", "#111111", None);
    dev_a.sync_http(&server.url, true).await.unwrap();
    dev_a.write_own_theme("my.loop409-1111111111", "409测试", "#222222", None);
    server.state.lock().unwrap().always_409_complete = true;
    dev_a
        .sync_http_at(&server.url, false, 1_700_000_000_000)
        .await
        .unwrap();
    let reqs_after_409 = server.state.lock().unwrap().requests;
    server.state.lock().unwrap().always_409_complete = false;
    // Immediate non-forced auto-sync retries immediately (NOT throttled!).
    dev_a
        .sync_http_at(&server.url, false, 1_700_000_001_000)
        .await
        .unwrap();
    assert!(
        server.state.lock().unwrap().requests > reqs_after_409,
        "409 exhaustion must not throttle next auto-sync"
    );

    server.shutdown().await;
}

// =============================================================================
// 2. Contract HTTP tests: usage, consent, photo round-trip, variants, limits
// =============================================================================

#[tokio::test]
async fn cloud_usage_returns_tier_and_per_kind_limits() {
    let server = FakeHttpServer::start(FakeServerState::new("pro", 30, 30, 20)).await;
    let dev = TestDevice::new(42, true);
    let usage = get_cloud_usage_at(&dev.core, &server.url).await.unwrap();
    assert_eq!(usage.tier, "pro");
    assert_eq!(usage.themes, CloudUsageCount { used: 0, limit: 30 });
    assert_eq!(usage.keyboards, CloudUsageCount { used: 0, limit: 30 });
    assert_eq!(usage.schemes, CloudUsageCount { used: 0, limit: 20 });
    server.shutdown().await;
}

#[tokio::test]
async fn consent_ask_and_no_send_zero_requests() {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
    let dev = TestDevice::new(7, true);
    dev.write_own_theme("my.theme-1111111111", "私密主题", "#112233", None);
    dev.write_own_keyboard("my.kb-1111111111", "私密键盘", "q");

    for consent in [CloudConsent::Ask, CloudConsent::No, CloudConsent::None] {
        dev.set_consent(Some(consent));
        let res = dev.sync_http(&server.url, true).await.unwrap();
        assert_eq!(res.items.len(), 2);
        assert!(res.items.iter().all(|i| !i.cloud && !i.synced));
        let _ = dev.sync_http(&server.url, false).await.unwrap();
        let listed = list_cloud_items_at(
            &dev.core,
            &dev.theme_path,
            &dev.keyboard_path,
            &server.url,
            CloudItemKind::Theme,
        )
        .await
        .unwrap();
        assert_eq!(listed.len(), 1);
        assert!(!listed[0].cloud);
        assert!(
            dev.set_synced_http(
                &server.url,
                CloudItemKind::Theme,
                "my.theme-1111111111",
                true
            )
            .await
            .is_err()
        );
        assert!(
            dev.download_http(&server.url, CloudItemKind::Theme, "my.theme-1111111111")
                .await
                .is_err()
        );
        assert!(
            dev.delete_http(&server.url, CloudItemKind::Theme, "my.theme-1111111111")
                .await
                .is_err()
        );
    }
    assert_eq!(server.state.lock().unwrap().requests, 0);
    server.shutdown().await;
}

#[tokio::test]
async fn theme_with_photo_roundtrips_byte_for_byte_and_keyboard_keeps_variants() {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
    let dev_a = TestDevice::new(9, true);
    let dev_b = TestDevice::new(9, true);

    theme_store::apply_theme(&dev_a.theme_path, theme_store::BLANK_THEME_ID).unwrap();
    theme_store::set_theme_adjustment(&dev_a.theme_path, "accentColor", Some(json!("#AA5522")))
        .unwrap();
    keyboard_store::apply_keyboard(&dev_a.keyboard_path, "keytao.pinyin9").unwrap();

    let png_bytes = sample_png_bytes(b"family-photo-2026-byte-exact");
    let jpg_bytes = sample_jpg_bytes(b"night-photo-jpeg-exact");
    let png_id = install_custom_bg(&dev_a.theme_path, "png", &png_bytes);
    let jpg_id = install_custom_bg(&dev_a.theme_path, "jpg", &jpg_bytes);

    let theme_id = "my.photo-a1b2c3d4e5";
    let theme_doc = json!({
        "version": 3,
        "meta": { "id": theme_id, "name": "旅行照片", "appearance": "both" },
        "common": { "accentColor": "#2266CC", "font": { "family": "MyImportedFont, PingFang SC" } },
        "light": { "pc": { "panel": { "backgroundImage": png_id } }, "mobile": { "keyboard": { "backgroundImage": png_id } } },
        "dark": { "pc": { "panel": { "backgroundImage": jpg_id } } }
    });
    theme_store::save_cloud_theme(&dev_a.theme_path, theme_id, &theme_doc.to_string()).unwrap();

    let kb_id = "my.kb-9876543210";
    dev_a.write_own_keyboard(kb_id, "多变体键盘", "x");

    let res_a = dev_a.sync_http(&server.url, true).await.unwrap();
    assert_eq!(res_a.items.len(), 2);
    let t_a = res_a.items.iter().find(|i| i.kind == "theme").unwrap();
    assert!(t_a.has_image && t_a.state == "synced");

    let res_b = dev_b.sync_http(&server.url, true).await.unwrap();
    assert!(res_b.themes_changed && res_b.keyboards_changed);
    let bg_b = dev_b.theme_path.with_file_name("theme-backgrounds");
    assert_eq!(
        fs::read(bg_b.join(format!("{png_id}.png"))).unwrap(),
        png_bytes
    );
    assert_eq!(
        fs::read(bg_b.join(format!("{jpg_id}.jpg"))).unwrap(),
        jpg_bytes
    );

    let kb_b = keyboard_store::list_keyboards(&dev_b.keyboard_path)
        .unwrap()
        .into_iter()
        .find(|k| k.id == kb_id)
        .unwrap();
    assert_eq!(kb_b.variants.len(), 2);

    // Edit on B -> sync back to A -> verify byte-for-byte on A and fresh C!
    let mut edited = theme_doc.clone();
    edited["common"]["accentColor"] = json!("#CC3366");
    theme_store::save_cloud_theme(&dev_b.theme_path, theme_id, &edited.to_string()).unwrap();
    dev_b.sync_http(&server.url, true).await.unwrap();
    dev_a.sync_http(&server.url, true).await.unwrap();
    let dev_c = TestDevice::new(9, true);
    dev_c.sync_http(&server.url, true).await.unwrap();

    for d in [&dev_a, &dev_c] {
        let bg = d.theme_path.with_file_name("theme-backgrounds");
        assert_eq!(
            fs::read(bg.join(format!("{png_id}.png"))).unwrap(),
            png_bytes
        );
        assert_eq!(
            fs::read(bg.join(format!("{jpg_id}.jpg"))).unwrap(),
            jpg_bytes
        );
    }
    let u0 = server.state.lock().unwrap().uploads;
    let d0 = server.state.lock().unwrap().downloads;
    for d in [&dev_a, &dev_b, &dev_c] {
        let r = d.sync_http(&server.url, true).await.unwrap();
        assert!(!r.themes_changed && !r.keyboards_changed);
    }
    assert_eq!(server.state.lock().unwrap().uploads, u0);
    assert_eq!(server.state.lock().unwrap().downloads, d0);
    server.shutdown().await;
}

#[tokio::test]
async fn limit_reached_marks_full_never_evicts_and_uploads_newest_changed_first() {
    let server = FakeHttpServer::start(FakeServerState::new("free", 2, 2, 2)).await;
    let dev = TestDevice::new(11, true);

    for (id, name, color, mtime) in [
        ("my.t1-aaaaaaaaaa", "主题一", "#111111", 100),
        ("my.t2-bbbbbbbbbb", "主题二", "#222222", 200),
        ("my.t3-cccccccccc", "主题三", "#333333", 300),
        ("my.t4-dddddddddd", "主题四", "#444444", 400),
    ] {
        dev.write_own_theme(id, name, color, None);
        dev.set_theme_mtime(id, mtime);
    }

    let by_key = |items: Vec<CloudItem>| -> BTreeMap<String, CloudItem> {
        items.into_iter().map(|i| (i.key.clone(), i)).collect()
    };
    let map = by_key(dev.sync_http(&server.url, true).await.unwrap().items);
    assert_eq!(map["my.t4-dddddddddd"].state, "synced");
    assert_eq!(map["my.t3-cccccccccc"].state, "synced");
    assert_eq!(map["my.t2-bbbbbbbbbb"].state, "full");
    assert_eq!(map["my.t1-aaaaaaaaaa"].state, "full");

    // Updating already-synced item at limit succeeds.
    dev.write_own_theme("my.t4-dddddddddd", "主题四改", "#4444FF", None);
    let map = by_key(dev.sync_http(&server.url, true).await.unwrap().items);
    assert_eq!(map["my.t4-dddddddddd"].state, "synced");

    // Make t1 newest, switch off t3 -> t1 goes up first, t2 stays full, t3 stays off.
    dev.write_own_theme("my.t1-aaaaaaaaaa", "主题一更新", "#11FF11", None);
    dev.set_theme_mtime("my.t1-aaaaaaaaaa", 900);
    dev.set_theme_mtime("my.t2-bbbbbbbbbb", 200);
    let off_t3 = dev
        .set_synced_http(&server.url, CloudItemKind::Theme, "my.t3-cccccccccc", false)
        .await
        .unwrap();
    assert_eq!(off_t3.state, "off");

    let map = by_key(dev.sync_http(&server.url, true).await.unwrap().items);
    assert_eq!(map["my.t4-dddddddddd"].state, "synced");
    assert_eq!(map["my.t1-aaaaaaaaaa"].state, "synced");
    assert_eq!(map["my.t2-bbbbbbbbbb"].state, "full");
    assert_eq!(map["my.t3-cccccccccc"].state, "off");
    server.shutdown().await;
}

#[tokio::test]
async fn local_delete_stays_cloud_only_and_switch_off_propagates_as_off() {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
    let dev_a = TestDevice::new(15, true);
    let dev_b = TestDevice::new(15, true);

    dev_a.write_own_theme("my.del-aaaaaaaaaa", "可删主题", "#123456", None);
    dev_a.write_own_theme("my.off-bbbbbbbbbb", "可关主题", "#654321", None);
    dev_a.sync_http(&server.url, true).await.unwrap();
    dev_b.sync_http(&server.url, true).await.unwrap();

    theme_store::delete_theme(&dev_a.theme_path, "my.del-aaaaaaaaaa").unwrap();
    let items_a = dev_a.sync_http(&server.url, true).await.unwrap().items;
    let del_a = items_a
        .iter()
        .find(|i| i.key == "my.del-aaaaaaaaaa")
        .unwrap();
    assert_eq!(del_a.state, "cloudOnly");
    dev_a.sync_http(&server.url, true).await.unwrap();
    assert!(!theme_store::is_own_theme_installed(
        &dev_a.theme_path,
        "my.del-aaaaaaaaaa"
    ));

    let restored = dev_a
        .download_http(&server.url, CloudItemKind::Theme, "my.del-aaaaaaaaaa")
        .await
        .unwrap();
    assert_eq!(restored.state, "synced");

    dev_a
        .set_synced_http(
            &server.url,
            CloudItemKind::Theme,
            "my.off-bbbbbbbbbb",
            false,
        )
        .await
        .unwrap();
    let items_b = dev_b.sync_http(&server.url, true).await.unwrap().items;
    let off_b = items_b
        .iter()
        .find(|i| i.key == "my.off-bbbbbbbbbb")
        .unwrap();
    assert_eq!(off_b.state, "off");
    assert!(theme_store::is_own_theme_installed(
        &dev_b.theme_path,
        "my.off-bbbbbbbbbb"
    ));
    server.shutdown().await;
}

#[tokio::test]
async fn complete_409_retries_and_interrupted_transfers_recover_cleanly() {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
    let dev_a = TestDevice::new(33, true);
    let dev_b = TestDevice::new(33, true);

    dev_a.write_own_theme("my.retry-aaaaaaaaaa", "并发主题", "#112233", None);
    server.state.lock().unwrap().fail_next_put_storage = true;
    assert!(dev_a.sync_http(&server.url, true).await.is_err());
    dev_a.sync_http(&server.url, true).await.unwrap();

    server.state.lock().unwrap().truncate_next_download = true;
    assert!(dev_b.sync_http(&server.url, true).await.is_err());
    assert!(!theme_store::is_own_theme_installed(
        &dev_b.theme_path,
        "my.retry-aaaaaaaaaa"
    ));

    server.state.lock().unwrap().corrupt_next_download_sha = true;
    // R1: wrong hash skips that one item (not installed, shown as cloudOnly, run succeeds);
    // explicit download still surfaces the SHA-256 error and recovers once valid bytes arrive.
    let skipped_res = dev_b.sync_http(&server.url, true).await.unwrap();
    assert!(!theme_store::is_own_theme_installed(
        &dev_b.theme_path,
        "my.retry-aaaaaaaaaa"
    ));
    let skipped_item = skipped_res
        .items
        .iter()
        .find(|i| i.key == "my.retry-aaaaaaaaaa")
        .unwrap();
    assert_eq!(skipped_item.state, "cloudOnly");
    server.state.lock().unwrap().corrupt_next_download_sha = true;
    assert!(
        dev_b
            .download_http(&server.url, CloudItemKind::Theme, "my.retry-aaaaaaaaaa")
            .await
            .is_err()
    );
    assert!(!theme_store::is_own_theme_installed(
        &dev_b.theme_path,
        "my.retry-aaaaaaaaaa"
    ));

    dev_b
        .download_http(&server.url, CloudItemKind::Theme, "my.retry-aaaaaaaaaa")
        .await
        .unwrap();
    dev_a.write_own_theme("my.retry-aaaaaaaaaa", "并发主题", "#445566", None);
    server.state.lock().unwrap().force_409_once = true;
    dev_a.sync_http(&server.url, true).await.unwrap();
    dev_b.sync_http(&server.url, true).await.unwrap();
    assert_eq!(
        dev_a.local_themes()["my.retry-aaaaaaaaaa"].sha256,
        dev_b.local_themes()["my.retry-aaaaaaaaaa"].sha256
    );
    server.shutdown().await;
}

#[tokio::test]
async fn auto_sync_respects_ten_minute_throttle_and_local_changes() {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
    let dev = TestDevice::new(44, true);
    dev.write_own_theme("my.thr-aaaaaaaaaa", "节流主题", "#223344", None);

    let t0 = 1_700_000_000_000u64;
    dev.sync_http_at(&server.url, false, t0).await.unwrap();
    let r1 = server.state.lock().unwrap().requests;
    dev.sync_http_at(&server.url, false, t0 + 5 * 60 * 1000)
        .await
        .unwrap();
    assert_eq!(server.state.lock().unwrap().requests, r1);

    dev.write_own_theme("my.thr-aaaaaaaaaa", "节流主题", "#998877", None);
    dev.sync_http_at(&server.url, false, t0 + 6 * 60 * 1000)
        .await
        .unwrap();
    let r2 = server.state.lock().unwrap().requests;
    assert!(r2 > r1);

    dev.sync_http_at(&server.url, false, t0 + 16 * 60 * 1000 + 1)
        .await
        .unwrap();
    assert!(server.state.lock().unwrap().requests > r2);
    server.shutdown().await;
}

// =============================================================================
// 3. Damaged and hostile archives
// =============================================================================

fn make_zip(entries: &[(&str, &[u8], Option<u32>)]) -> Vec<u8> {
    let mut cursor = Cursor::new(Vec::new());
    {
        let mut zip = ZipWriter::new(&mut cursor);
        for &(name, data, mode) in entries {
            let mut opts = SimpleFileOptions::default()
                .compression_method(CompressionMethod::Deflated)
                .last_modified_time(DateTime::default());
            if let Some(m) = mode {
                opts = opts.unix_permissions(m);
            }
            zip.start_file(name, opts).unwrap();
            zip.write_all(data).unwrap();
        }
        zip.finish().unwrap();
    }
    cursor.into_inner()
}

#[test]
fn damaged_and_hostile_archives_are_rejected() {
    let valid_theme = json!({
        "version": 3, "meta": { "id": "my.safe-1111111111", "name": "安全主题", "appearance": "both" },
        "common": { "accentColor": "#112233" }
    }).to_string();
    let png = sample_png_bytes(b"ok");
    let img_id = format!("custom-{:x}", Sha256::digest(&png));

    assert!(unpack_and_validate_theme("my.safe-1111111111", b"").is_err());
    assert!(unpack_and_validate_theme("my.safe-1111111111", b"not json or zip").is_err());
    assert!(unpack_and_validate_theme("my.safe-1111111111", b"PK\x03\x04truncated").is_err());

    for bad_path in [
        "../escape.png",
        "images/../../escape.png",
        "/etc/passwd",
        "images\\evil.png",
        "C:evil.png",
        "images/sub/deep.png",
        "evil.sh",
    ] {
        let z = make_zip(&[
            ("theme.json", valid_theme.as_bytes(), None),
            (bad_path, &png, None),
        ]);
        assert!(unpack_and_validate_theme("my.safe-1111111111", &z).is_err());
    }
    let symlink_zip = make_zip(&[
        ("theme.json", valid_theme.as_bytes(), None),
        (&format!("images/{img_id}.png"), &png, Some(0o120777)),
    ]);
    assert!(unpack_and_validate_theme("my.safe-1111111111", &symlink_zip).is_err());
    let smuggle_zip = make_zip(&[
        ("theme.json", valid_theme.as_bytes(), None),
        (&format!("images/{img_id}.png"), &png, Some(0o644)),
    ]);
    assert!(unpack_and_validate_theme("my.safe-1111111111", &smuggle_zip).is_err());
    let huge_json = vec![b' '; MAX_THEME_SOURCE_BYTES + 2048];
    assert!(
        unpack_and_validate_theme(
            "my.safe-1111111111",
            &make_zip(&[("theme.json", &huge_json, None)])
        )
        .is_err()
    );
    assert!(
        unpack_and_validate_theme(
            "my.safe-1111111111",
            r#"{"version":3,"meta":{"id":"my.safe-1111111111","name":"NFC"},"é":1,"e\u0301":2}"#
                .as_bytes()
        )
        .is_err()
    );

    let many_rows: Vec<Value> = (0..1005)
        .map(|_| json!([{"label": "a", "value": "a"}]))
        .collect();
    let big_kb =
        json!({"version":2,"meta":{"id":"my.kb-1111111111","name":"超长"},"rows":many_rows})
            .to_string();
    assert!(validate_cloud_keyboard_bytes("my.kb-1111111111", big_kb.as_bytes()).is_err());
}

// =============================================================================
// 4. Upgrade matrix fixtures: 3.0.4, alpha.4, and alpha.5
// =============================================================================

#[tokio::test]
async fn upgrade_matrix_304_alpha4_and_alpha5_fixtures_sync_cleanly() {
    let matrix_path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../keytao-theme/testdata/upgrade-matrix.json.gz");
    let compressed = fs::read(&matrix_path).expect("upgrade-matrix.json.gz must exist");
    let mut raw = String::new();
    GzDecoder::new(compressed.as_slice())
        .read_to_string(&mut raw)
        .unwrap();
    let matrix: Value = serde_json::from_str(&raw).unwrap();
    let entries = matrix["entries"].as_array().unwrap();
    let server = FakeHttpServer::start(FakeServerState::new("pro", 30, 30, 20)).await;

    for target_ver in ["3.0.4", "4.0.0-alpha.4"] {
        let entry = entries
            .iter()
            .find(|e| e["version"].as_str() == Some(target_ver))
            .unwrap();
        let dev_a = TestDevice::new(50, true);
        let dev_b = TestDevice::new(50, true);
        let kb_sources_dir = dev_a.keyboard_path.with_file_name("keyboards");
        fs::create_dir_all(&kb_sources_dir).unwrap();
        fs::write(
            &dev_a.keyboard_path,
            entry["keyboard"]["activeYaml"].as_str().unwrap(),
        )
        .unwrap();
        for (name, content) in entry["keyboard"]["sources"].as_object().unwrap() {
            fs::write(kb_sources_dir.join(name), content.as_str().unwrap()).unwrap();
        }
        if let Some(yaml) = entry
            .pointer("/retiredTheme/themeYaml")
            .and_then(Value::as_str)
        {
            fs::write(&dev_a.theme_path, yaml).unwrap();
            let _ = theme_store::refresh_current_theme(&dev_a.theme_path);
        }
        let legacy_theme_id = format!("my.legacy-{}", target_ver.replace('.', "-"));
        dev_a.write_own_theme(
            &legacy_theme_id,
            &format!("旧版主题 {target_ver}"),
            "#336699",
            None,
        );

        dev_a.sync_http(&server.url, true).await.unwrap();
        dev_b.sync_http(&server.url, true).await.unwrap();
        for (k, v_a) in dev_a.local_themes() {
            assert_eq!(
                v_a.sha256,
                dev_b.local_themes()[&k].sha256,
                "{target_ver}: theme {k}"
            );
        }
        for (k, v_a) in dev_a.local_keyboards() {
            assert_eq!(
                v_a.sha256,
                dev_b.local_keyboards()[&k].sha256,
                "{target_ver}: keyboard {k}"
            );
        }
        let (u0, d0) = {
            let st = server.state.lock().unwrap();
            (st.uploads, st.downloads)
        };
        dev_b.sync_http(&server.url, true).await.unwrap();
        let (u1, d1) = {
            let st = server.state.lock().unwrap();
            (st.uploads, st.downloads)
        };
        assert_eq!((u1, d1), (u0, d0));
    }

    // 4.0.0-alpha.5 fixture with photo + quick adjustments + multi-variant keyboard.
    let dev_a5 = TestDevice::new(51, true);
    let dev_b5 = TestDevice::new(51, true);
    let a5_png = sample_png_bytes(b"alpha5-wallpaper");
    let a5_img = install_custom_bg(&dev_a5.theme_path, "png", &a5_png);
    dev_a5.write_own_theme("my.alpha5-theme", "Alpha5 主题", "#4477AA", Some(&a5_img));
    theme_store::apply_theme(&dev_a5.theme_path, "my.alpha5-theme").unwrap();
    theme_store::set_theme_adjustment(&dev_a5.theme_path, "cornerRadius", Some(json!(14.0)))
        .unwrap();
    let dup_kb = keyboard_store::duplicate_keyboard(
        &dev_a5.keyboard_path,
        "keytao.keytao26",
        Some("Alpha5 键道"),
    )
    .unwrap();

    dev_a5.sync_http(&server.url, true).await.unwrap();
    dev_b5.sync_http(&server.url, true).await.unwrap();
    assert_eq!(
        dev_a5.local_themes()["my.alpha5-theme"].sha256,
        dev_b5.local_themes()["my.alpha5-theme"].sha256
    );
    assert_eq!(
        dev_a5.local_keyboards()[&dup_kb.id].sha256,
        dev_b5.local_keyboards()[&dup_kb.id].sha256
    );
    assert_eq!(
        fs::read(
            dev_b5
                .theme_path
                .with_file_name("theme-backgrounds")
                .join(format!("{a5_img}.png"))
        )
        .unwrap(),
        a5_png
    );
    server.shutdown().await;
}

// =============================================================================
// 5. Randomized 2- & 3-device simulation (>= 2,000 sequences, under 40s)
// =============================================================================

struct Rng(u64);
impl Rng {
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }
    fn usize(&mut self, bound: usize) -> usize {
        (self.next_u64() as usize) % bound
    }
}

fn active_theme_id_and_accent(theme_path: &Path) -> (Option<String>, Option<String>) {
    let Ok(raw) = fs::read_to_string(theme_path) else {
        return (None, None);
    };
    let mut id = None;
    let mut in_ui = false;
    let mut accent = None;
    for line in raw.lines() {
        if let Some(v) = line.strip_prefix("themeId:") {
            id = Some(v.trim().trim_matches(|c| c == '\'' || c == '"').to_owned());
        } else if line == "ui:" {
            in_ui = true;
        } else if !line.starts_with(' ') && !line.is_empty() {
            in_ui = false;
        } else if in_ui {
            if let Some(v) = line.trim_start().strip_prefix("accentColor:") {
                accent = Some(v.trim().trim_matches(|c| c == '\'' || c == '"').to_owned());
            }
        }
    }
    (id, accent)
}

fn active_theme_accent(theme_path: &Path) -> Option<String> {
    active_theme_id_and_accent(theme_path).1
}

fn active_keyboard_id_and_variant(keyboard_path: &Path) -> (Option<String>, Option<String>) {
    let Ok(raw) = fs::read_to_string(keyboard_path) else {
        return (None, None);
    };
    let (mut id, mut var) = (None, None);
    for line in raw.lines().take(20) {
        if let Some(v) = line.strip_prefix("keyboardId:") {
            id = Some(v.trim().trim_matches(|c| c == '\'' || c == '"').to_owned());
        } else if let Some(v) = line.strip_prefix("keyboardVariant:") {
            let clean = v.trim().trim_matches(|c| c == '\'' || c == '"');
            if !clean.is_empty() && clean != "null" && clean != "~" {
                var = Some(clean.to_owned());
            }
        }
    }
    (id, var)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 6)]
async fn random_two_and_three_device_simulation_2000_plus_under_40s() {
    let started = Instant::now();
    let total_clusters = 50usize;
    let steps_per_cluster = 40usize; // 2,000 randomized steps across 50 2- & 3-device clusters

    async fn run_cluster(cluster_idx: usize, steps_per_cluster: usize) {
        let mut rng = Rng(0xC0FF_EE42_1234_5678u64
            ^ ((cluster_idx as u64 + 1).wrapping_mul(0x9E37_79B9_7F4A_7C15)));
        let mut color_counter: u32 = ((cluster_idx as u32) * 97).wrapping_add(1);
        let base_seq = cluster_idx * steps_per_cluster;
        let num_devices = if cluster_idx % 2 == 0 { 2 } else { 3 };
        let initial_limit = 2 + (rng.usize(3) as u32);
        let server_state = Arc::new(Mutex::new(FakeServerState::new(
            "free",
            initial_limit,
            initial_limit,
            initial_limit,
        )));
        // Seed one newer-version (v4) item in the cloud for every cluster: must NEVER block,
        // never be installed, never be overwritten, and never be deleted!
        let future_v4_key = "my.future-v4-0000000001";
        let future_v4_bytes = json!({
            "version": 4,
            "meta": { "id": future_v4_key, "name": "未来主题", "appearance": "both" },
            "common": { "accentColor": "#FF00FF" }
        })
        .to_string()
        .into_bytes();
        let future_v4_sha = format!("{:x}", Sha256::digest(&future_v4_bytes));
        server_state.lock().unwrap().insert_raw_record(
            "token-100",
            "theme",
            future_v4_key,
            "未来主题",
            future_v4_bytes,
        );
        let transport_a = DirectTransport::new(server_state.clone(), 100);
        let devices: Vec<TestDevice> = (0..num_devices)
            .map(|_| TestDevice::new(100, true))
            .collect();

        // Seed colliding legacy IDs (`my.blank-2`, `my.qwerty26`) on every other cluster!
        let mut active_looks: Vec<Option<String>> = vec![None; num_devices];
        let mut active_kb_variants: Vec<Option<String>> = vec![None; num_devices];
        let mut user_deleted: Vec<BTreeSet<String>> = vec![BTreeSet::new(); num_devices];
        let mut must_exist_keys: Vec<BTreeSet<String>> = vec![BTreeSet::new(); num_devices];
        if cluster_idx % 2 == 0 {
            for (d, dev) in devices.iter().enumerate() {
                let color = format!("#{:06X}", (color_counter * 17 + 0x102030) & 0xFFFFFF);
                color_counter += 1;
                dev.write_own_theme("my.blank-2", &format!("旧主题{d}"), &color, None);
                theme_store::apply_theme(&dev.theme_path, "my.blank-2").unwrap();
                active_looks[d] = active_theme_accent(&dev.theme_path);
                let ch = char::from(b'a' + (d as u8)).to_string();
                dev.write_own_keyboard("my.qwerty26", &format!("旧键盘{d}"), &ch);
                keyboard_store::apply_keyboard(&dev.keyboard_path, "my.qwerty26#compact").unwrap();
                active_kb_variants[d] = Some("compact".into());
                scheme_sync::set_preferences(
                    &dev.core,
                    Some(true),
                    None,
                    None,
                    Some(json!({
                        "ime_ui": { "theme_id": "my.blank-2" },
                        "android": { "active_keyboard": "my.qwerty26#compact" }
                    })),
                )
                .unwrap();
                must_exist_keys[d].insert("theme:my.blank-2".into());
                must_exist_keys[d].insert("keyboard:my.qwerty26".into());
            }
        }

        let mut item_counter = 0usize;
        for step in 1..=steps_per_cluster {
            let seq = base_seq + step;
            let dev_idx = rng.usize(num_devices);
            let dev = &devices[dev_idx];
            let action = rng.usize(100);
            let mut allow_clean_update_look_change = false;

            match action {
                // 0..14: Create a new own theme or keyboard (capped at 6 new items/cluster)
                0..=13 if item_counter < 6 => {
                    item_counter += 1;
                    if rng.usize(3) != 0 {
                        let key = format!("my.sim-t{:04x}{:04x}", seq, item_counter);
                        let color = format!("#{:06X}", (color_counter * 17 + 0x102030) & 0xFFFFFF);
                        color_counter += 1;
                        dev.write_own_theme(&key, &format!("主题{item_counter}"), &color, None);
                        dev.set_theme_mtime(&key, (seq * 10) as u64);
                        if rng.usize(3) == 0 {
                            theme_store::apply_theme(&dev.theme_path, &key).unwrap();
                            active_looks[dev_idx] = active_theme_accent(&dev.theme_path);
                        }
                        must_exist_keys[dev_idx].insert(format!("theme:{key}"));
                        user_deleted[dev_idx].remove(&format!("theme:{key}"));
                    } else {
                        let key = format!("my.sim-k{:04x}{:04x}", seq, item_counter);
                        let ch = char::from(b'a' + (item_counter % 26) as u8).to_string();
                        dev.write_own_keyboard(&key, &format!("键盘{item_counter}"), &ch);
                        must_exist_keys[dev_idx].insert(format!("keyboard:{key}"));
                        user_deleted[dev_idx].remove(&format!("keyboard:{key}"));
                    }
                }
                // 14..32: Edit an existing local theme or keyboard (user edit may change active look!)
                14..=31 => {
                    let themes = dev.local_theme_ids();
                    let kbs = dev.local_keyboard_ids();
                    if !themes.is_empty() && (kbs.is_empty() || rng.usize(2) == 0) {
                        let keys: Vec<_> = themes.into_iter().collect();
                        let key = &keys[rng.usize(keys.len())];
                        let color = format!("#{:06X}", (color_counter * 29 + 0x203040) & 0xFFFFFF);
                        color_counter += 1;
                        dev.write_own_theme(key, &format!("编辑{seq}"), &color, None);
                        dev.set_theme_mtime(key, (seq * 10) as u64);
                        active_looks[dev_idx] = active_theme_accent(&dev.theme_path);
                    } else if !kbs.is_empty() {
                        let keys: Vec<_> = kbs.into_iter().collect();
                        let key = &keys[rng.usize(keys.len())];
                        let ch = char::from(b'a' + (rng.usize(26) as u8)).to_string();
                        dev.write_own_keyboard(key, &format!("编辑键盘{seq}"), &ch);
                    }
                }
                // 32..38: Quick settings at random moments on active own theme!
                32..=37 => {
                    let (active_id, _) = active_theme_id_and_accent(&dev.theme_path);
                    if active_id
                        .as_deref()
                        .is_some_and(|id| !id.starts_with("keytao."))
                    {
                        let radius = if rng.usize(4) == 0 {
                            None
                        } else {
                            Some(json!(6.0 + (rng.usize(20) as f64)))
                        };
                        let _ = theme_store::set_theme_adjustment(
                            &dev.theme_path,
                            "cornerRadius",
                            radius,
                        );
                        active_looks[dev_idx] = active_theme_accent(&dev.theme_path);
                    }
                }
                // 38..43: Pick a theme by hand (switches active theme & clears theme move alias)
                38..=42 => {
                    let themes: Vec<_> = dev.local_theme_ids().into_iter().collect();
                    if !themes.is_empty() {
                        let pick = &themes[rng.usize(themes.len())];
                        theme_store::apply_theme(&dev.theme_path, pick).unwrap();
                        let _ = scheme_sync::set_preferences(
                            &dev.core,
                            None,
                            None,
                            None,
                            Some(json!({ "ime_ui": { "theme_id": pick } })),
                        );
                        active_looks[dev_idx] = active_theme_accent(&dev.theme_path);
                    }
                }
                // 43..48: Switch active keyboard #variant (between main and #compact)
                43..=47 => {
                    let (active_id, active_var) =
                        active_keyboard_id_and_variant(&dev.keyboard_path);
                    if let Some(kb_id) = active_id.filter(|id| !id.starts_with("keytao."))
                        && keyboard_store::is_own_keyboard_installed(
                            &dev.keyboard_path,
                            &format!("{kb_id}#compact"),
                        )
                    {
                        let next_var = if active_var.as_deref() == Some("compact") {
                            None
                        } else {
                            Some("compact")
                        };
                        let target = match next_var {
                            Some(v) => format!("{kb_id}#{v}"),
                            None => kb_id,
                        };
                        keyboard_store::apply_keyboard(&dev.keyboard_path, &target).unwrap();
                        let _ = scheme_sync::set_preferences(
                            &dev.core,
                            None,
                            None,
                            None,
                            Some(json!({ "android": { "active_keyboard": target } })),
                        );
                        active_kb_variants[dev_idx] = next_var.map(str::to_owned);
                    }
                }
                // 48..54: User deletes a non-active local theme
                48..=53 => {
                    let (active_id, _) = active_theme_id_and_accent(&dev.theme_path);
                    let themes = dev.local_theme_ids();
                    let deletable: Vec<_> = themes
                        .into_iter()
                        .filter(|k| Some(k.as_str()) != active_id.as_deref())
                        .collect();
                    if !deletable.is_empty() {
                        let key = deletable[rng.usize(deletable.len())].clone();
                        theme_store::delete_theme(&dev.theme_path, &key).unwrap();
                        user_deleted[dev_idx].insert(format!("theme:{key}"));
                        must_exist_keys[dev_idx].remove(&format!("theme:{key}"));
                    }
                }
                // 54..61: Switch an item off or on
                54..=60 => {
                    let themes = dev.local_theme_ids();
                    if !themes.is_empty() {
                        let keys: Vec<_> = themes.into_iter().collect();
                        let key = keys[rng.usize(keys.len())].clone();
                        let synced = rng.usize(2) == 0;
                        let _ = set_cloud_item_synced_with_transport(
                            &dev.core,
                            &dev.theme_path,
                            &dev.keyboard_path,
                            &transport_a,
                            CloudItemKind::Theme,
                            &key,
                            synced,
                        )
                        .await;
                    }
                }
                // 61..65: Sign out and sign back in as the SAME account (move aliases must survive!)
                61..=64 => {
                    let aliases_before = move_aliases_for_account(&dev.core, Some(100));
                    dev.core
                        .update_state(|s| {
                            s.auth_token = None;
                            s.user = None;
                        })
                        .unwrap();
                    let r_out = server_state.lock().unwrap().requests;
                    let _ = sync_cloud_items_with_transport(
                        &dev.core,
                        &dev.theme_path,
                        &dev.keyboard_path,
                        &transport_a,
                        true,
                        (seq * 1000) as u64,
                    )
                    .await;
                    assert_eq!(
                        server_state.lock().unwrap().requests,
                        r_out,
                        "seq {seq}: signed-out sync must send 0 requests"
                    );
                    dev.switch_account(100);
                    assert_eq!(
                        move_aliases_for_account(&dev.core, Some(100)),
                        aliases_before,
                        "seq {seq}: move aliases lost across sign-out/sign-in!"
                    );
                }
                // 65..69: Change plan limit
                65..=68 => {
                    let new_limit = 1 + (rng.usize(6) as u32);
                    let mut st = server_state.lock().unwrap();
                    st.theme_limit = new_limit;
                    st.keyboard_limit = new_limit;
                }
                // 69..73: Switch temporarily to account 200 without consent -> 0 items may reach account 200!
                69..=72 => {
                    if last_synced_account_id(&dev.core) == Some(100) {
                        dev.switch_account(200);
                        assert_eq!(cloud_consent(&dev.core), CloudConsent::Ask);
                        let t_b = DirectTransport::new(server_state.clone(), 200);
                        let _ = sync_cloud_items_with_transport(
                            &dev.core,
                            &dev.theme_path,
                            &dev.keyboard_path,
                            &t_b,
                            true,
                            (seq * 1000) as u64,
                        )
                        .await;
                        assert_eq!(
                            server_state
                                .lock()
                                .unwrap()
                                .records
                                .values()
                                .filter(|r| r.account == "token-200")
                                .count(),
                            0,
                            "seq {seq}: account 100 item leaked to account 200!"
                        );
                        dev.switch_account(100);
                        accept_consent(&dev.core, 100);
                    }
                }
                // 73..79: Sync with simulated conflict-move kill!
                73..=78 => {
                    let kp = match rng.usize(3) {
                        0 => ConflictKillPoint::AfterCopy,
                        1 => ConflictKillPoint::AfterRepoint,
                        _ => ConflictKillPoint::AfterCloudWrite,
                    };
                    set_test_conflict_kill_point(&dev.core, Some(kp));
                    allow_clean_update_look_change = true;
                    let _ = sync_cloud_items_with_transport(
                        &dev.core,
                        &dev.theme_path,
                        &dev.keyboard_path,
                        &transport_a,
                        true,
                        (seq * 1000) as u64,
                    )
                    .await;
                    set_test_conflict_kill_point(&dev.core, None);
                }
                // 79..87: Sync with simulated mid-operation disconnect!
                79..=86 => {
                    transport_a.arm_disconnect_after(rng.usize(5));
                    allow_clean_update_look_change = true;
                    let _ = sync_cloud_items_with_transport(
                        &dev.core,
                        &dev.theme_path,
                        &dev.keyboard_path,
                        &transport_a,
                        true,
                        (seq * 1000) as u64,
                    )
                    .await;
                    transport_a.clear_disconnect();
                }
                // 87..100: Normal sync
                _ => {
                    allow_clean_update_look_change = true;
                    let _ = sync_cloud_items_with_transport(
                        &dev.core,
                        &dev.theme_path,
                        &dev.keyboard_path,
                        &transport_a,
                        true,
                        (seq * 1000) as u64,
                    )
                    .await;
                }
            }

            // Check invariants after EVERY step:
            // 0. Newer-version cloud item is NEVER installed locally and NEVER deleted/overwritten in cloud!
            assert!(
                !theme_store::is_own_theme_installed(&dev.theme_path, future_v4_key),
                "seq {seq}: v4 item must never be installed"
            );
            {
                let st = server_state.lock().unwrap();
                let rec = st
                    .current_for("token-100", "theme", future_v4_key)
                    .expect("seq: v4 item deleted from cloud!");
                assert_eq!(
                    rec.sha256, future_v4_sha,
                    "seq {seq}: v4 item overwritten in cloud!"
                );
            }
            // 1. No own item disappears unless deleted by user there.
            // 2. Active theme look on a device NEVER changes except by user edit or clean cloud update!
            // 3. Active keyboard variant stays preserved across conflict moves!
            let (active_id_after, look_after) = active_theme_id_and_accent(&dev.theme_path);
            if allow_clean_update_look_change && look_after != active_looks[dev_idx] {
                assert!(
                    active_id_after.as_deref().is_some_and(|id| {
                        let st = load_account_state(&dev.core, 100);
                        st.bases
                            .contains_key(&composite_key(CloudItemKind::Theme, id))
                    }),
                    "seq {seq}: device {dev_idx} active theme look changed unexpectedly from {:?} to {:?} (id={active_id_after:?})",
                    active_looks[dev_idx],
                    look_after
                );
                active_looks[dev_idx] = look_after;
            } else if !allow_clean_update_look_change {
                assert_eq!(
                    look_after, active_looks[dev_idx],
                    "seq {seq}: non-sync action unexpectedly altered active look"
                );
            }
            if let Some(expected_var) = &active_kb_variants[dev_idx] {
                let raw_kb = fs::read_to_string(&dev.keyboard_path).unwrap_or_default();
                assert!(
                    raw_kb.contains(&format!("keyboardVariant: {expected_var}"))
                        || raw_kb.contains(&format!("keyboardVariant: '{expected_var}'"))
                        || raw_kb.contains(&format!("keyboardVariant: \"{expected_var}\"")),
                    "seq {seq}: device {dev_idx} lost active keyboard variant {expected_var}"
                );
            }

            for d in 0..num_devices {
                let themes = devices[d].local_theme_ids();
                let kbs = devices[d].local_keyboard_ids();
                for ck in &must_exist_keys[d] {
                    if let Some(k) = ck.strip_prefix("theme:") {
                        assert!(
                            themes.contains(k),
                            "seq {seq}: device {d} lost own theme {k}!"
                        );
                    } else if let Some(k) = ck.strip_prefix("keyboard:") {
                        assert!(
                            kbs.contains(k),
                            "seq {seq}: device {d} lost own keyboard {k}!"
                        );
                    }
                }
                for k in &themes {
                    let ck = format!("theme:{k}");
                    if !user_deleted[d].contains(&ck) {
                        must_exist_keys[d].insert(ck);
                    }
                }
                for k in &kbs {
                    let ck = format!("keyboard:{k}");
                    if !user_deleted[d].contains(&ck) {
                        must_exist_keys[d].insert(ck);
                    }
                }
            }
        }

        // End of cluster: lift quota, reconnect, settle all devices until a full quiet round.
        transport_a.clear_disconnect();
        {
            let mut st = server_state.lock().unwrap();
            st.theme_limit = 200;
            st.keyboard_limit = 200;
        }
        let mut converged_quiet = false;
        for round in 0..4usize {
            let (u_before, d_before) = {
                let st = server_state.lock().unwrap();
                (st.uploads, st.downloads)
            };
            let mut any_changed = false;
            for dev in &devices {
                let res = sync_cloud_items_with_transport(
                    &dev.core,
                    &dev.theme_path,
                    &dev.keyboard_path,
                    &transport_a,
                    true,
                    (1_000_000 + round * 1000) as u64,
                )
                .await
                .unwrap();
                any_changed |= res.themes_changed || res.keyboards_changed;
            }
            let (u_after, d_after) = {
                let st = server_state.lock().unwrap();
                (st.uploads, st.downloads)
            };
            if !any_changed && u_after == u_before && d_after == d_before {
                converged_quiet = true;
                break;
            }
        }
        assert!(
            converged_quiet,
            "cluster {cluster_idx}: failed to converge to 0 uploads/downloads (v4 item must not loop!)"
        );

        // After settling, auto-sync sends ZERO requests at all (even with the skipped v4 item in cloud)!
        let r0 = server_state.lock().unwrap().requests;
        for dev in &devices {
            let res = sync_cloud_items_with_transport(
                &dev.core,
                &dev.theme_path,
                &dev.keyboard_path,
                &transport_a,
                false,
                1_005_000,
            )
            .await
            .unwrap();
            assert!(!res.themes_changed && !res.keyboards_changed);
            let v4_item = res
                .items
                .iter()
                .find(|i| i.key == future_v4_key)
                .expect("v4 item must show in list");
            assert_eq!(v4_item.state, "cloudOnly");
            assert!(!v4_item.local && v4_item.cloud && !v4_item.synced);
        }
        assert_eq!(
            server_state.lock().unwrap().requests,
            r0,
            "cluster {cluster_idx}: auto-sync still sent requests after settling!"
        );

        // All synced devices agree byte-for-byte with cloud (excluding skipped v4 item)!
        let cloud_themes = server_state.lock().unwrap().list_kind("token-100", "theme");
        let cloud_kbs = server_state
            .lock()
            .unwrap()
            .list_kind("token-100", "keyboard");
        for (d, dev) in devices.iter().enumerate() {
            let acc_state = load_account_state(&dev.core, 100);
            let local_t = dev.local_themes();
            for (k, remote) in &cloud_themes {
                if k == future_v4_key {
                    continue;
                }
                let ck = composite_key(CloudItemKind::Theme, k);
                if acc_state.deleted_locally.contains_key(&ck) || acc_state.off.contains(&ck) {
                    continue;
                }
                assert_eq!(
                    local_t[k].sha256, remote.sha256,
                    "cluster {cluster_idx}: device {d} theme {k} diverged"
                );
            }
            let local_k = dev.local_keyboards();
            for (k, remote) in &cloud_kbs {
                let ck = composite_key(CloudItemKind::Keyboard, k);
                if acc_state.deleted_locally.contains_key(&ck) || acc_state.off.contains(&ck) {
                    continue;
                }
                assert_eq!(
                    local_k[k].sha256, remote.sha256,
                    "cluster {cluster_idx}: device {d} keyboard {k} diverged"
                );
            }
        }
    }

    let mut handles = Vec::new();
    for worker in 0..6usize {
        handles.push(tokio::spawn(async move {
            let mut c = worker;
            while c < total_clusters {
                run_cluster(c, steps_per_cluster).await;
                c += 6;
            }
        }));
    }
    for h in handles {
        h.await.unwrap();
    }

    let elapsed = started.elapsed();
    assert!(
        elapsed < Duration::from_secs(180),
        "2,000-sequence simulation unexpectedly stalled: {elapsed:?}"
    );
}

// =============================================================================
// 6. Second-review inverted proofs: R1, R2, R3, R4, Small 1, Small 3
// =============================================================================

#[tokio::test]
async fn r1_bad_or_newer_version_items_never_stop_others_and_retry_on_hash_or_app_version_change() {
    let server = FakeHttpServer::start(FakeServerState::new("pro", 30, 30, 20)).await;
    let dev = TestDevice::new(603, true);
    dev.write_own_theme("my.zzlocal-1111111111", "本地主题", "#123456", None);
    dev.write_own_keyboard("my.zzkb-1111111111", "本地键盘", "z");
    // Also create a local item whose key matches a future v4 cloud theme -> must NOT upload over it!
    dev.write_own_theme("my.aaa-future-1111", "旧版同名", "#111111", None);
    // Create a directory blocking one specific local theme write -> local write error of ONE item!
    let themes_dir = dev.theme_path.with_file_name("themes");
    fs::create_dir_all(themes_dir.join("my.blocked-write.yaml")).unwrap();

    let future_v4 = json!({
        "version": 4,
        "meta": { "id": "my.aaa-future-1111", "name": "未来主题", "appearance": "both" },
        "common": { "accentColor": "#FF00FF" }
    })
    .to_string()
    .into_bytes();
    let future_v4_sha = format!("{:x}", Sha256::digest(&future_v4));
    let broken_zip = b"PK\x03\x04corrupted-archive-payload".to_vec();
    let valid_v3 = json!({
        "version": 3,
        "meta": { "id": "my.zzz-valid-1111", "name": "正常主题", "appearance": "both" },
        "common": { "accentColor": "#00FF00" }
    })
    .to_string()
    .into_bytes();
    let blocked_v3 = json!({
        "version": 3,
        "meta": { "id": "my.blocked-write", "name": "写失败主题", "appearance": "both" },
        "common": { "accentColor": "#333333" }
    })
    .to_string()
    .into_bytes();
    let valid_kb = json!({
        "version": 2,
        "meta": { "id": "my.zzz-kb-1111", "name": "正常键盘" },
        "rows": [[{"label": "x", "value": "x"}]]
    })
    .to_string()
    .into_bytes();
    let con_kb = json!({
        "version": 2,
        "meta": { "id": "CON", "name": "设备名" },
        "rows": [[{"label": "a", "value": "a"}]]
    })
    .to_string()
    .into_bytes();

    {
        let mut st = server.state.lock().unwrap();
        st.insert_raw_record(
            "token-603",
            "theme",
            "my.aaa-future-1111",
            "未来主题",
            future_v4,
        );
        st.insert_raw_record(
            "token-603",
            "theme",
            "my.bbb-broken-1111",
            "损坏包",
            broken_zip,
        );
        st.insert_raw_record_with_size(
            "token-603",
            "theme",
            "my.ccc-huge-1111",
            "超大主题",
            15 * 1024 * 1024,
            b"placeholder".to_vec(),
        );
        st.insert_raw_record(
            "token-603",
            "theme",
            "my.blocked-write",
            "写失败主题",
            blocked_v3,
        );
        st.insert_raw_record(
            "token-603",
            "theme",
            "my.zzz-valid-1111",
            "正常主题",
            valid_v3,
        );
        st.insert_raw_record("token-603", "keyboard", "CON", "设备名", con_kb);
        st.insert_raw_record(
            "token-603",
            "keyboard",
            "my.zzz-kb-1111",
            "正常键盘",
            valid_kb,
        );
    }

    // 1. Run succeeds despite 5 bad/too-new/oversized/unwritable items; ALL valid items sync!
    let t0 = 1_700_000_000_000u64;
    let res = dev.sync_http_at(&server.url, true, t0).await.unwrap();
    assert!(theme_store::is_own_theme_installed(
        &dev.theme_path,
        "my.zzz-valid-1111"
    ));
    assert!(keyboard_store::is_own_keyboard_installed(
        &dev.keyboard_path,
        "my.zzz-kb-1111"
    ));
    assert!(
        server
            .state
            .lock()
            .unwrap()
            .current_for("token-603", "theme", "my.zzlocal-1111111111")
            .is_some()
    );
    assert!(
        server
            .state
            .lock()
            .unwrap()
            .current_for("token-603", "keyboard", "my.zzkb-1111111111")
            .is_some()
    );
    // Future v4 item was NEVER overwritten in cloud and appears as cloudOnly (not offered as free space)!
    assert_eq!(
        server
            .state
            .lock()
            .unwrap()
            .current_for("token-603", "theme", "my.aaa-future-1111")
            .unwrap()
            .sha256,
        future_v4_sha
    );
    for skipped_key in [
        "my.aaa-future-1111",
        "my.bbb-broken-1111",
        "my.ccc-huge-1111",
        "my.blocked-write",
        "CON",
    ] {
        let item = res
            .items
            .iter()
            .find(|i| i.key == skipped_key)
            .expect(skipped_key);
        assert_eq!(
            item.state, "cloudOnly",
            "{skipped_key} must show as cloudOnly"
        );
        assert!(!item.local && item.cloud && !item.synced);
    }
    // Never deleted or switched off via UI actions!
    assert!(
        dev.delete_http(&server.url, CloudItemKind::Theme, "my.aaa-future-1111")
            .await
            .is_err()
    );
    assert!(
        dev.set_synced_http(
            &server.url,
            CloudItemKind::Theme,
            "my.aaa-future-1111",
            false
        )
        .await
        .is_err()
    );
    assert!(
        server
            .state
            .lock()
            .unwrap()
            .current_for("token-603", "theme", "my.aaa-future-1111")
            .is_some()
    );

    // 2. Timestamp WAS set -> warm non-forced sync sends 0 requests!
    let r_before_warm = server.state.lock().unwrap().requests;
    dev.sync_http_at(&server.url, false, t0 + 60_000)
        .await
        .unwrap();
    assert_eq!(
        server.state.lock().unwrap().requests,
        r_before_warm,
        "successful run with skipped item must stamp throttle"
    );

    // 3. Forced sync with same hash & same app version does NOT re-download skipped items!
    let d_before = server.state.lock().unwrap().downloads;
    dev.sync_http_at(&server.url, true, t0 + 120_000)
        .await
        .unwrap();
    assert_eq!(
        server.state.lock().unwrap().downloads,
        d_before,
        "skipped items must not re-download in a loop"
    );

    // 4. App version changes -> skipped items ARE tried again!
    let upgraded_core = dev.core_with_app_version("4.1.0");
    let upgraded_transport = HttpTransport {
        core: &upgraded_core,
        api_base: &server.url,
    };
    let d_before_upgrade = server.state.lock().unwrap().downloads;
    sync_cloud_items_with_transport(
        &upgraded_core,
        &dev.theme_path,
        &dev.keyboard_path,
        &upgraded_transport,
        true,
        t0 + 180_000,
    )
    .await
    .unwrap();
    assert!(
        server.state.lock().unwrap().downloads > d_before_upgrade,
        "newer App version must retry skipped items"
    );

    // 5. Cloud hash changes (replaced with readable v3) -> loads cleanly!
    {
        let mut st = server.state.lock().unwrap();
        let old_id = st
            .current_for("token-603", "theme", "my.bbb-broken-1111")
            .unwrap()
            .id;
        st.records.remove(&old_id);
        let fixed_v3 = json!({
            "version": 3, "meta": { "id": "my.bbb-broken-1111", "name": "修复包", "appearance": "both" },
            "common": { "accentColor": "#229944" }
        }).to_string().into_bytes();
        st.insert_raw_record(
            "token-603",
            "theme",
            "my.bbb-broken-1111",
            "修复包",
            fixed_v3,
        );
    }
    dev.sync_http_at(&server.url, true, t0 + 240_000)
        .await
        .unwrap();
    assert!(theme_store::is_own_theme_installed(
        &dev.theme_path,
        "my.bbb-broken-1111"
    ));

    // 6. Small 3: HTML 502 on GET /api/user/scheme-packages surfaces clear HTTP 502 error and aborts run!
    server.state.lock().unwrap().html_502_list = true;
    let err = dev
        .sync_http_at(&server.url, true, t0 + 300_000)
        .await
        .unwrap_err()
        .to_string();
    assert!(err.contains("502"), "expected HTTP 502 error, got: {err}");
    server.state.lock().unwrap().html_502_list = false;

    server.shutdown().await;
}

#[tokio::test]
async fn r2_move_aliases_survive_relogin_rollback_inactive_conflict_variant_switch_and_adj_isolation()
 {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;

    // 4B: Inactive theme conflict does NOT create a move alias -> A later picking `my.blank-2` arrives on B!
    {
        let a = TestDevice::new(502, true);
        let b = TestDevice::new(502, true);
        a.write_own_theme("my.blank-2", "A主题", "#AA0000", None);
        theme_store::apply_theme(&a.theme_path, "keytao.blank").unwrap();
        scheme_sync::set_preferences(
            &a.core,
            None,
            None,
            None,
            Some(json!({"ime_ui": {"theme_id": "keytao.blank"}})),
        )
        .unwrap();
        a.sync_http(&server.url, true).await.unwrap();
        scheme_sync::upload_profile_at(&a.core, &server.url)
            .await
            .unwrap();

        b.write_own_theme("my.blank-2", "B备用", "#00AA00", None);
        theme_store::apply_theme(&b.theme_path, "keytao.blank").unwrap();
        scheme_sync::set_preferences(
            &b.core,
            None,
            None,
            None,
            Some(json!({"ime_ui": {"theme_id": "keytao.blank"}})),
        )
        .unwrap();
        let env = scheme_sync::fetch_profile_at(&b.core, &server.url)
            .await
            .unwrap();
        let mut p = env["profile"].clone();
        p["_cloud_update_at"] = env["updateAt"].clone();
        scheme_sync::apply_profile_at(&b.core, p, &b.dir.path().join("looks"), &server.url)
            .await
            .unwrap();
        b.sync_http(&server.url, true).await.unwrap();
        assert!(
            move_aliases_for_account(&b.core, Some(502)).is_empty(),
            "inactive conflict must not write move alias"
        );

        // A genuinely picks `my.blank-2` -> B receives it!
        scheme_sync::set_preferences(
            &a.core,
            None,
            None,
            None,
            Some(json!({"ime_ui": {"theme_id": "my.blank-2"}})),
        )
        .unwrap();
        scheme_sync::upload_profile_at(&a.core, &server.url)
            .await
            .unwrap();
        let fetched = scheme_sync::fetch_profile_at(&b.core, &server.url)
            .await
            .unwrap();
        assert_eq!(
            fetched["offer"]["settings"]["ime_ui"]["theme_id"].as_str(),
            Some("my.blank-2")
        );
    }

    // 4C + Small 2: Sign-out, alpha.5 app-state rewrite, and sign-in as same account preserves move alias!
    {
        let a = TestDevice::new(503, true);
        let b = TestDevice::new(503, true);
        a.write_own_theme("my.blank-2", "A主题", "#AA0000", None);
        theme_store::apply_theme(&a.theme_path, "my.blank-2").unwrap();
        scheme_sync::set_preferences(
            &a.core,
            None,
            None,
            None,
            Some(json!({"ime_ui": {"theme_id": "my.blank-2"}})),
        )
        .unwrap();
        a.sync_http(&server.url, true).await.unwrap();
        scheme_sync::upload_profile_at(&a.core, &server.url)
            .await
            .unwrap();

        b.write_own_theme("my.blank-2", "B主题", "#00AA00", None);
        theme_store::apply_theme(&b.theme_path, "my.blank-2").unwrap();
        scheme_sync::set_preferences(
            &b.core,
            None,
            None,
            None,
            Some(json!({"ime_ui": {"theme_id": "my.blank-2"}})),
        )
        .unwrap();
        b.sync_http(&server.url, true).await.unwrap();
        assert!(!move_aliases_for_account(&b.core, Some(503)).is_empty());

        // Sign out and sign back in as the SAME account (and check another account sees empty aliases).
        b.core
            .update_state(|s| {
                s.auth_token = None;
                s.user = None;
            })
            .unwrap();
        assert!(move_aliases_for_account(&b.core, Some(999)).is_empty());
        b.switch_account(503);
        let fetched = scheme_sync::fetch_profile_at(&b.core, &server.url)
            .await
            .unwrap();
        assert!(
            fetched["offer"]["settings"]["ime_ui"]
                .get("theme_id")
                .is_none(),
            "re-login must keep suppressing aliased old_id"
        );
        let exported = scheme_sync::export_profile(&b.core).unwrap();
        assert_eq!(
            exported["settings"]["ime_ui"]["theme_id"].as_str(),
            Some("my.blank-2")
        );
    }

    // 4D: Keyboard `#variant` switch on A (phone) arrives on B's moved keyboard when it has the variant,
    // and falls back to `old_id#variant` when the moved keyboard lacks that variant!
    {
        let a = TestDevice::new_with_env(504, true, "4.0.0-alpha.6", Platform::Android);
        let b = TestDevice::new_with_env(504, true, "4.0.0-alpha.6", Platform::Android);
        a.write_own_keyboard_variants("my.qwerty26", "A键盘", "a", true);
        keyboard_store::apply_keyboard(&a.keyboard_path, "my.qwerty26").unwrap();
        scheme_sync::set_preferences(
            &a.core,
            None,
            None,
            None,
            Some(json!({"android": {"active_keyboard": "my.qwerty26"}})),
        )
        .unwrap();
        a.sync_http(&server.url, true).await.unwrap();
        scheme_sync::upload_profile_at(&a.core, &server.url)
            .await
            .unwrap();

        b.write_own_keyboard_variants("my.qwerty26", "B键盘", "b", true);
        keyboard_store::apply_keyboard(&b.keyboard_path, "my.qwerty26").unwrap();
        scheme_sync::set_preferences(
            &b.core,
            None,
            None,
            None,
            Some(json!({"android": {"active_keyboard": "my.qwerty26"}})),
        )
        .unwrap();
        let env = scheme_sync::fetch_profile_at(&b.core, &server.url)
            .await
            .unwrap();
        let mut p = env["profile"].clone();
        p["_cloud_update_at"] = env["updateAt"].clone();
        scheme_sync::apply_profile_at(&b.core, p, &b.dir.path().join("looks"), &server.url)
            .await
            .unwrap();
        b.sync_http(&server.url, true).await.unwrap();
        let moved_kb = keyboard_store::resolve_active_keyboard(&b.keyboard_path).id;
        assert_ne!(moved_kb, "my.qwerty26");

        // A switches to `my.qwerty26#compact` -> B's moved keyboard HAS `#compact` -> arrives on `<moved_kb>#compact`!
        scheme_sync::set_preferences(
            &a.core,
            None,
            None,
            None,
            Some(json!({"android": {"active_keyboard": "my.qwerty26#compact"}})),
        )
        .unwrap();
        scheme_sync::upload_profile_at(&a.core, &server.url)
            .await
            .unwrap();
        assert_eq!(
            server.state.lock().unwrap().profiles["token-504"].0["settings"]["android"]["active_keyboard"].as_str(),
            Some("my.qwerty26#compact")
        );
        let fetched = scheme_sync::fetch_profile_at(&b.core, &server.url)
            .await
            .unwrap();
        let expected_target = format!("{moved_kb}#compact");
        assert_eq!(
            fetched["offer"]["settings"]["android"]["active_keyboard"].as_str(),
            Some(expected_target.as_str())
        );

        // Apply it on B -> alias stays intact and B's export canonicalizes to `my.qwerty26#compact`!
        let mut p2 = fetched["profile"].clone();
        p2["_cloud_update_at"] = fetched["updateAt"].clone();
        p2["_offer"] = fetched["offer"].clone();
        let applied =
            scheme_sync::apply_profile_at(&b.core, p2, &b.dir.path().join("looks"), &server.url)
                .await
                .unwrap();
        assert_eq!(
            applied["settings"]["android"]["active_keyboard"].as_str(),
            Some(expected_target.as_str())
        );
        assert!(!move_aliases_for_account(&b.core, Some(504)).is_empty());
        assert_eq!(
            scheme_sync::export_profile(&b.core).unwrap()["settings"]["android"]["active_keyboard"]
                .as_str(),
            Some("my.qwerty26#compact")
        );

        // Now A switches to a variant `#extra` that B's moved keyboard does NOT have -> arrives as `my.qwerty26#extra`!
        scheme_sync::set_preferences(
            &a.core,
            None,
            None,
            None,
            Some(json!({"android": {"active_keyboard": "my.qwerty26#extra"}})),
        )
        .unwrap();
        scheme_sync::upload_profile_at(&a.core, &server.url)
            .await
            .unwrap();
        let fetched2 = scheme_sync::fetch_profile_at(&b.core, &server.url)
            .await
            .unwrap();
        assert_eq!(
            fetched2["offer"]["settings"]["android"]["active_keyboard"].as_str(),
            Some("my.qwerty26#extra")
        );
    }

    // 4E: First-time upload without `last_cloud_profile` NEVER attaches B's adjustments onto A's `my.blank-2`!
    {
        let a = TestDevice::new(505, true);
        let b = TestDevice::new(505, true);
        a.write_own_theme("my.blank-2", "A主题", "#AA0000", None);
        a.sync_http(&server.url, true).await.unwrap();

        b.write_own_theme("my.blank-2", "B主题", "#00AA00", None);
        theme_store::apply_theme(&b.theme_path, "my.blank-2").unwrap();
        scheme_sync::set_preferences(&b.core, None, None, None, Some(json!({
            "ime_ui": { "theme_id": "my.blank-2", "theme_adjustments": { "cornerRadius": 24.0 } }
        }))).unwrap();
        b.sync_http(&server.url, true).await.unwrap();
        let exported = scheme_sync::export_profile(&b.core).unwrap();
        assert_eq!(
            exported["settings"]["ime_ui"]["theme_id"].as_str(),
            Some("my.blank-2")
        );
        assert!(
            exported["settings"]["ime_ui"]
                .get("theme_adjustments")
                .is_none(),
            "B's adjustments must not leak onto A's theme id"
        );
    }

    // 4G: Picking `my.blank-2` by hand drops alias; re-picking moved ID exports moved ID!
    {
        let a = TestDevice::new(506, true);
        let b = TestDevice::new(506, true);
        a.write_own_theme("my.blank-2", "A主题", "#AA0000", None);
        a.sync_http(&server.url, true).await.unwrap();
        b.write_own_theme("my.blank-2", "B主题", "#00AA00", None);
        theme_store::apply_theme(&b.theme_path, "my.blank-2").unwrap();
        scheme_sync::set_preferences(
            &b.core,
            None,
            None,
            None,
            Some(json!({"ime_ui": {"theme_id": "my.blank-2"}})),
        )
        .unwrap();
        b.sync_http(&server.url, true).await.unwrap();
        let moved = theme_store::read_current_theme_source(&b.theme_path)
            .unwrap()
            .unwrap()
            .id()
            .to_string();
        scheme_sync::set_preferences(
            &b.core,
            None,
            None,
            None,
            Some(json!({"ime_ui": {"theme_id": "my.blank-2"}})),
        )
        .unwrap();
        assert!(move_aliases_for_account(&b.core, Some(506)).is_empty());
        scheme_sync::set_preferences(
            &b.core,
            None,
            None,
            None,
            Some(json!({"ime_ui": {"theme_id": moved}})),
        )
        .unwrap();
        assert_eq!(
            scheme_sync::export_profile(&b.core).unwrap()["settings"]["ime_ui"]["theme_id"]
                .as_str(),
            Some(moved.as_str())
        );
    }

    server.shutdown().await;
}

#[tokio::test]
async fn r3_quick_adjustments_clean_update_conflict_after_sync_and_mid_download_race() {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;

    // Scenario A (turns ITEM 2C round): Clean cloud update compiles cloud source ALONE (no stale 18.0 baked in).
    {
        let a = TestDevice::new(303, true);
        let b = TestDevice::new(303, true);
        a.write_own_theme("my.qadj-1111111111", "快调主题", "#1111FF", None);
        theme_store::apply_theme(&a.theme_path, "my.qadj-1111111111").unwrap();
        theme_store::set_theme_adjustment(&a.theme_path, "cornerRadius", Some(json!(18.0)))
            .unwrap();
        a.sync_http(&server.url, true).await.unwrap();

        b.sync_http(&server.url, true).await.unwrap();
        let doc2 = json!({
            "version": 3, "meta": { "id": "my.qadj-1111111111", "name": "快调主题", "appearance": "both" },
            "common": { "accentColor": "#00AA88", "cornerRadius": 6.0 }
        });
        theme_store::save_cloud_theme(&b.theme_path, "my.qadj-1111111111", &doc2.to_string())
            .unwrap();
        b.sync_http(&server.url, true).await.unwrap();

        a.sync_http(&server.url, true).await.unwrap();
        assert_eq!(
            theme_store::get_theme_adjustments(&a.theme_path)
                .unwrap()
                .corner_radius,
            None
        );
        let resolved = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&a.theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            resolved.panel.corner_radius, 6.0,
            "clean cloud update must compile cloud source alone (6.0, not stale 18.0)"
        );

        // Subsequent V3 clean update stays at 1 theme (no false manual-edit copy!).
        let doc3 = json!({
            "version": 3, "meta": { "id": "my.qadj-1111111111", "name": "快调主题", "appearance": "both" },
            "common": { "accentColor": "#00CC44", "cornerRadius": 8.0 }
        });
        theme_store::save_cloud_theme(&b.theme_path, "my.qadj-1111111111", &doc3.to_string())
            .unwrap();
        b.sync_http(&server.url, true).await.unwrap();
        a.sync_http(&server.url, true).await.unwrap();
        assert_eq!(
            theme_store::list_own_themes_for_cloud(&a.theme_path)
                .unwrap()
                .len(),
            1
        );
        assert_eq!(
            theme_store::read_current_theme_source(&a.theme_path)
                .unwrap()
                .unwrap()
                .id(),
            "my.qadj-1111111111"
        );
    }

    // Scenario B: Quick settings made AFTER last sync are a local change -> conflict rule (own look moves & stays active)!
    {
        let a = TestDevice::new(304, true);
        let b = TestDevice::new(304, true);
        a.write_own_theme("my.qpost-1111111111", "同步后快调", "#1111FF", None);
        theme_store::apply_theme(&a.theme_path, "my.qpost-1111111111").unwrap();
        a.sync_http(&server.url, true).await.unwrap();
        b.sync_http(&server.url, true).await.unwrap();

        // B edits and syncs; A makes a quick adjustment AFTER last sync!
        let doc_b = json!({
            "version": 3, "meta": { "id": "my.qpost-1111111111", "name": "同步后快调", "appearance": "both" },
            "common": { "accentColor": "#00AA88", "cornerRadius": 6.0 }
        });
        theme_store::save_cloud_theme(&b.theme_path, "my.qpost-1111111111", &doc_b.to_string())
            .unwrap();
        b.sync_http(&server.url, true).await.unwrap();

        theme_store::set_theme_adjustment(&a.theme_path, "cornerRadius", Some(json!(22.0)))
            .unwrap();
        a.sync_http(&server.url, true).await.unwrap();

        let active_a = theme_store::read_current_theme_source(&a.theme_path)
            .unwrap()
            .unwrap();
        assert_ne!(
            active_a.id(),
            "my.qpost-1111111111",
            "quick settings after sync must trigger conflict move, not clean overwrite"
        );
        assert_eq!(
            theme_store::get_theme_adjustments(&a.theme_path)
                .unwrap()
                .corner_radius,
            Some(22.0)
        );
        let resolved_a = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&a.theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(resolved_a.panel.corner_radius, 22.0);
        // Cloud version sits cleanly under `my.qpost-1111111111` and A's moved look is uploaded too!
        assert_eq!(
            theme_store::list_own_themes_for_cloud(&a.theme_path)
                .unwrap()
                .len(),
            2
        );
    }

    // Scenario C: Quick settings made WHILE download of the same theme runs -> re-check right before writing -> conflict rule!
    {
        let a = TestDevice::new(305, true);
        let b = TestDevice::new(305, true);
        a.write_own_theme("my.qrace-1111111111", "下载中快调", "#1111FF", None);
        theme_store::apply_theme(&a.theme_path, "my.qrace-1111111111").unwrap();
        a.sync_http(&server.url, true).await.unwrap();
        b.sync_http(&server.url, true).await.unwrap();

        let doc_b = json!({
            "version": 3, "meta": { "id": "my.qrace-1111111111", "name": "下载中快调", "appearance": "both" },
            "common": { "accentColor": "#00CC44", "cornerRadius": 6.0 }
        });
        theme_store::save_cloud_theme(&b.theme_path, "my.qrace-1111111111", &doc_b.to_string())
            .unwrap();
        b.sync_http(&server.url, true).await.unwrap();

        struct AdjustDuringDownload<'a> {
            inner: HttpTransport<'a>,
            theme_path: PathBuf,
            fired: AtomicBool,
        }
        impl CloudTransport for AdjustDuringDownload<'_> {
            async fn list(
                &self,
                kind: CloudItemKind,
            ) -> Result<BTreeMap<String, RemoteCloudPackage>, CoreError> {
                self.inner.list(kind).await
            }
            async fn upload(
                &self,
                account: i64,
                kind: CloudItemKind,
                item: &PackedLocalItem,
                replaces: Option<&str>,
            ) -> Result<UploadOutcome, CoreError> {
                self.inner.upload(account, kind, item, replaces).await
            }
            async fn download(
                &self,
                account: i64,
                kind: CloudItemKind,
                remote: &RemoteCloudPackage,
            ) -> Result<Vec<u8>, CoreError> {
                let bytes = self.inner.download(account, kind, remote).await?;
                if kind == CloudItemKind::Theme && !self.fired.swap(true, Ordering::SeqCst) {
                    theme_store::set_theme_adjustment(
                        &self.theme_path,
                        "cornerRadius",
                        Some(json!(24.0)),
                    )
                    .unwrap();
                }
                Ok(bytes)
            }
            async fn delete(&self, account: i64, id: &str) -> Result<(), CoreError> {
                self.inner.delete(account, id).await
            }
        }

        let racing_transport = AdjustDuringDownload {
            inner: HttpTransport {
                core: &a.core,
                api_base: &server.url,
            },
            theme_path: a.theme_path.clone(),
            fired: AtomicBool::new(false),
        };
        sync_cloud_items_with_transport(
            &a.core,
            &a.theme_path,
            &a.keyboard_path,
            &racing_transport,
            true,
            now_epoch_ms(),
        )
        .await
        .unwrap();
        assert!(racing_transport.fired.load(Ordering::SeqCst));
        let active_a = theme_store::read_current_theme_source(&a.theme_path)
            .unwrap()
            .unwrap();
        assert_ne!(
            active_a.id(),
            "my.qrace-1111111111",
            "mid-download quick setting must trigger conflict move, not get dropped"
        );
        assert_eq!(
            theme_store::get_theme_adjustments(&a.theme_path)
                .unwrap()
                .corner_radius,
            Some(24.0)
        );
        let resolved_a = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&a.theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(resolved_a.panel.corner_radius, 24.0);
        assert_eq!(
            theme_store::list_own_themes_for_cloud(&a.theme_path)
                .unwrap()
                .len(),
            2
        );
        // Moved copy with 24.0 was also uploaded to cloud!
        assert!(
            server
                .state
                .lock()
                .unwrap()
                .current_for("token-305", "theme", active_a.id())
                .is_some()
        );
    }

    server.shutdown().await;
}

#[tokio::test]
async fn r4_stat_cache_reuses_hashes_and_small1_jpeg_trailing_bytes_roundtrip() {
    let server = FakeHttpServer::start(FakeServerState::new("lite", 10, 10, 10)).await;
    let a = TestDevice::new(602, true);
    let b = TestDevice::new(602, true);

    // Small 1: Valid JPEG with trailing bytes after EOI travels byte-for-byte; invalid/oversized still rejected.
    let mut jpg_trail = sample_jpg_bytes(b"exif-camera");
    jpg_trail.extend_from_slice(b"\x00\x00MOTION_PHOTO_TRAILER_2026");
    assert!(validate_image_bytes("jpg", &jpg_trail));
    let bg_id = install_custom_bg(&a.theme_path, "jpg", &jpg_trail);
    a.write_own_theme("my.jpgt-1111111111", "尾部JPG", "#222222", Some(&bg_id));

    let res_a = a.sync_http(&server.url, true).await.unwrap();
    let item_a = res_a
        .items
        .iter()
        .find(|i| i.key == "my.jpgt-1111111111")
        .unwrap();
    assert!(item_a.has_image && item_a.state == "synced");

    b.sync_http(&server.url, true).await.unwrap();
    let got_b = fs::read(
        b.theme_path
            .with_file_name("theme-backgrounds")
            .join(format!("{bg_id}.jpg")),
    )
    .unwrap();
    assert_eq!(
        got_b, jpg_trail,
        "JPEG with trailing bytes must travel byte-for-byte"
    );

    // R4 stat cache: warm rescan hits cache (dirty == false), and editing quick adjustments or image invalidates!
    let mut cache = load_state_file(&a.core).local_cache;
    let (m1, dirty1) = scan_local_items_meta_cached(
        CloudItemKind::Theme,
        &a.theme_path,
        &a.keyboard_path,
        &mut cache,
    )
    .unwrap();
    assert!(
        !dirty1,
        "warm scan with unchanged files must hit stat cache"
    );
    let sha_before = m1["my.jpgt-1111111111"].sha256.clone();

    theme_store::apply_theme(&a.theme_path, "my.jpgt-1111111111").unwrap();
    theme_store::set_theme_adjustment(&a.theme_path, "cornerRadius", Some(json!(19.0))).unwrap();
    let (m2, dirty2) = scan_local_items_meta_cached(
        CloudItemKind::Theme,
        &a.theme_path,
        &a.keyboard_path,
        &mut cache,
    )
    .unwrap();
    assert!(
        dirty2,
        "modifying .theme-adjustments.json must invalidate theme stat cache"
    );
    assert_ne!(m2["my.jpgt-1111111111"].sha256, sha_before);

    // Warm scan again hits cache!
    let (_, dirty3) = scan_local_items_meta_cached(
        CloudItemKind::Theme,
        &a.theme_path,
        &a.keyboard_path,
        &mut cache,
    )
    .unwrap();
    assert!(!dirty3);

    server.shutdown().await;
}

#[test]
fn stat_cache_rejects_mid_scan_theme_adjustment_and_image_changes() {
    let dev = TestDevice::new(603, true);
    let theme_id = "my.race-1111111111";

    // 1. Theme YAML changes right after read_own_theme_for_cloud: must NOT cache old hash under new stamp.
    dev.write_own_theme(theme_id, "竞态主题", "#111111", None);
    let mut cache = LocalScanCache::default();
    let (m1, _) = scan_local_items_meta_cached_with_hooks(
        CloudItemKind::Theme,
        &dev.theme_path,
        &dev.keyboard_path,
        &mut cache,
        |id| {
            if id == theme_id {
                dev.write_own_theme(theme_id, "竞态主题已改", "#222222", None);
            }
        },
        |_| {},
    )
    .unwrap();
    assert!(
        !cache.themes.contains_key(theme_id),
        "theme changed after read must not be stored in stat cache"
    );
    let (m2, dirty2) = scan_local_items_meta_cached(
        CloudItemKind::Theme,
        &dev.theme_path,
        &dev.keyboard_path,
        &mut cache,
    )
    .unwrap();
    assert!(dirty2, "next scan must re-read the modified theme");
    assert_ne!(
        m2[theme_id].sha256, m1[theme_id].sha256,
        "next scan must observe the new theme hash so the edit is uploaded"
    );

    // 2. .theme-adjustments.json changes right after read_own_theme_for_cloud: must NOT cache old hash under new stamp.
    theme_store::apply_theme(&dev.theme_path, theme_id).unwrap();
    cache.themes.clear();
    let (m3, _) = scan_local_items_meta_cached_with_hooks(
        CloudItemKind::Theme,
        &dev.theme_path,
        &dev.keyboard_path,
        &mut cache,
        |id| {
            if id == theme_id {
                theme_store::set_theme_adjustment(
                    &dev.theme_path,
                    "cornerRadius",
                    Some(json!(21.0)),
                )
                .unwrap();
            }
        },
        |_| {},
    )
    .unwrap();
    assert!(
        !cache.themes.contains_key(theme_id),
        "theme whose adjustments changed after read must not be stored in stat cache"
    );
    let (m4, dirty4) = scan_local_items_meta_cached(
        CloudItemKind::Theme,
        &dev.theme_path,
        &dev.keyboard_path,
        &mut cache,
    )
    .unwrap();
    assert!(dirty4);
    assert_ne!(m4[theme_id].sha256, m3[theme_id].sha256);

    // 3. Background image changes between pre-pack stamp and pack completion: must NOT cache.
    let img_v1 = sample_jpg_bytes(b"bg-v1");
    let img_v2 = sample_jpg_bytes(b"bg-v2-longer-payload");
    let bg_id = "dune-light";
    let bg_dir = dev.theme_path.with_file_name("theme-backgrounds");
    fs::create_dir_all(&bg_dir).unwrap();
    let bg_file = bg_dir.join(format!("{bg_id}.jpg"));
    fs::write(&bg_file, &img_v1).unwrap();
    dev.write_own_theme(theme_id, "竞态配图", "#333333", Some(bg_id));
    cache.themes.clear();

    let (m5, _) = scan_local_items_meta_cached_with_hooks(
        CloudItemKind::Theme,
        &dev.theme_path,
        &dev.keyboard_path,
        &mut cache,
        |_| {},
        |id| {
            if id == theme_id {
                keytao_core::write_file_atomic(&bg_file, &img_v2).unwrap();
            }
        },
    )
    .unwrap();
    assert!(
        !cache.themes.contains_key(theme_id),
        "theme whose image changed during pack must not be stored in stat cache"
    );
    let (m6, dirty6) = scan_local_items_meta_cached(
        CloudItemKind::Theme,
        &dev.theme_path,
        &dev.keyboard_path,
        &mut cache,
    )
    .unwrap();
    assert!(dirty6);
    assert_eq!(m6[theme_id].sha256, m5[theme_id].sha256);
    // Warm rescan now hits the freshly stored cache.
    let (_, dirty7) = scan_local_items_meta_cached(
        CloudItemKind::Theme,
        &dev.theme_path,
        &dev.keyboard_path,
        &mut cache,
    )
    .unwrap();
    assert!(!dirty7);
}

#[test]
fn repair2_f06_install_validated_payload_rolls_back_created_images_and_guards_sibling_removal() {
    let dev = TestDevice::new(101, true);
    let bg_dir = dev.theme_path.with_file_name("theme-backgrounds");
    fs::create_dir_all(&bg_dir).unwrap();

    let new_img_bytes = sample_jpg_bytes(b"cloud-rollback-new");
    let new_img_id = format!("custom-{:x}", Sha256::digest(&new_img_bytes));
    let new_img_path = bg_dir.join(format!("{new_img_id}.jpg"));

    let existing_img_bytes = sample_jpg_bytes(b"cloud-rollback-existing");
    let existing_img_id = format!("custom-{:x}", Sha256::digest(&existing_img_bytes));
    let existing_img_path = bg_dir.join(format!("{existing_img_id}.jpg"));
    fs::write(&existing_img_path, &existing_img_bytes).unwrap();

    // Invalid source_json (meta.id mismatch) forces save_cloud_theme / save_cloud_theme_if_unchanged to return Err
    // right after install_theme_images has written new_img_path.
    let mismatched_payload = archive::ValidatedCloudPayload::Theme(archive::UnpackedTheme {
        source_json: json!({
            "version": 1,
            "meta": { "id": "my.other-id", "name": "Mismatch" },
            "light": { "pc": { "panel": { "background": "#FFFFFF" } } }
        })
        .to_string(),
        images: vec![
            (existing_img_id.clone(), "jpg".into(), existing_img_bytes.clone()),
            (new_img_id.clone(), "jpg".into(), new_img_bytes.clone()),
        ],
    });

    // Site 3: expected_local_sha256 == None -> save_cloud_theme fails.
    assert!(
        archive::install_validated_payload(
            "my.rollback-a",
            &mismatched_payload,
            &dev.theme_path,
            &dev.keyboard_path,
            None,
        )
        .is_err()
    );
    assert!(
        !new_img_path.exists(),
        "Site 3: newly created image must be removed when save_cloud_theme fails"
    );
    assert!(
        existing_img_path.exists(),
        "Site 3: pre-existing image must stay intact on rollback"
    );

    // Site 1: expected_local_sha256 == Some(_), but theme deleted locally -> save_cloud_theme fails.
    assert!(
        archive::install_validated_payload(
            "my.rollback-missing",
            &mismatched_payload,
            &dev.theme_path,
            &dev.keyboard_path,
            Some("deadbeef"),
        )
        .is_err()
    );
    assert!(
        !new_img_path.exists(),
        "Site 1: newly created image must be removed when save_cloud_theme fails"
    );
    assert!(existing_img_path.exists());

    // Site 2: expected_local_sha256 == Some(matching_sha), local theme exists -> save_cloud_theme_if_unchanged fails.
    dev.write_own_theme("my.rollback-b", "本地主题", "#222222", None);
    let local_sha = archive::pack_single_local_item(
        CloudItemKind::Theme,
        "my.rollback-b",
        &dev.theme_path,
        &dev.keyboard_path,
    )
    .unwrap()
    .unwrap()
    .sha256;
    assert!(
        archive::install_validated_payload(
            "my.rollback-b",
            &mismatched_payload,
            &dev.theme_path,
            &dev.keyboard_path,
            Some(&local_sha),
        )
        .is_err()
    );
    assert!(
        !new_img_path.exists(),
        "Site 2: newly created image must be removed when save_cloud_theme_if_unchanged fails"
    );
    assert!(existing_img_path.exists());

    // Item 8: remove_mismatched_sibling_image must only touch ids starting with "custom-".
    let preset_sibling = bg_dir.join("dune-light.png");
    fs::write(&preset_sibling, b"not-a-valid-image").unwrap();
    let preset_jpg = sample_jpg_bytes(b"preset-dune");
    archive::install_theme_images(
        &dev.theme_path,
        &[("dune-light".into(), "jpg".into(), preset_jpg)],
    )
    .unwrap();
    assert!(
        preset_sibling.exists(),
        "non-custom sibling image must not be removed by remove_mismatched_sibling_image"
    );
}
