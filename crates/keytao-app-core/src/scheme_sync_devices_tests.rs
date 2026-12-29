use super::*;
use crate::{AppEnv, AppState, CoreEvent, EventSink, Platform, state::InstalledPackage};
use serde_json::{Map, Value, json};
use std::{
    collections::{BTreeSet, HashMap},
    path::PathBuf,
    sync::{Arc, Mutex},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    sync::oneshot,
};

struct TestSink;
impl EventSink for TestSink {
    fn emit(&self, _: CoreEvent) {}
}

#[derive(Clone)]
struct CloudPkgBlob {
    id: String,
    scheme_key: String,
    sha256: String,
    zip_bytes: Vec<u8>,
}

#[derive(Default)]
struct CloudAccountStore {
    profile: Option<Value>,
    update_at: Option<String>,
    put_count: usize,
    seq: u64,
    packages: Vec<CloudPkgBlob>,
}

#[derive(Default)]
struct CloudFaults {
    fail_next_put_500: bool,
    fail_pkg_id_once: Option<String>,
    pause_pkg_id_once: Option<(String, oneshot::Sender<()>, oneshot::Receiver<()>)>,
}

struct CloudServerState {
    accounts: HashMap<String, CloudAccountStore>,
    faults: CloudFaults,
}

struct LocalCloud {
    base_url: String,
    state: Arc<Mutex<CloudServerState>>,
    _handle: tokio::task::JoinHandle<()>,
}

impl LocalCloud {
    async fn start() -> Self {
        let state = Arc::new(Mutex::new(CloudServerState {
            accounts: HashMap::new(),
            faults: CloudFaults::default(),
        }));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let base_url = format!("http://{addr}");
        let srv_state = Arc::clone(&state);
        let srv_base = base_url.clone();
        let handle = tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    break;
                };
                let srv_state = Arc::clone(&srv_state);
                let srv_base = srv_base.clone();
                tokio::spawn(async move {
                    let mut buf = Vec::new();
                    let mut tmp = [0u8; 4096];
                    let mut header_end;
                    let mut content_len;
                    loop {
                        let Ok(n) = stream.read(&mut tmp).await else {
                            return;
                        };
                        if n == 0 {
                            return;
                        }
                        buf.extend_from_slice(&tmp[..n]);
                        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                            let h = String::from_utf8_lossy(&buf[..pos]).to_lowercase();
                            content_len = h
                                .lines()
                                .find_map(|l| l.strip_prefix("content-length:"))
                                .and_then(|v| v.trim().parse::<usize>().ok())
                                .unwrap_or(0);
                            header_end = pos + 4;
                            if buf.len() >= header_end + content_len {
                                break;
                            }
                        }
                    }
                    let req_head = String::from_utf8_lossy(&buf[..header_end]).into_owned();
                    let body_bytes = &buf[header_end..header_end + content_len];
                    let mut lines = req_head.lines();
                    let first = lines.next().unwrap_or("");
                    let mut parts = first.split_whitespace();
                    let method = parts.next().unwrap_or("");
                    let path = parts.next().unwrap_or("");
                    let token = lines
                        .find_map(|l| {
                            let (k, v) = l.split_once(':')?;
                            if k.eq_ignore_ascii_case("authorization") {
                                v.trim().strip_prefix("Bearer ").map(str::to_owned)
                            } else {
                                None
                            }
                        })
                        .unwrap_or_default();

                    if method == "GET" && path == "/api/user/scheme-profile" {
                        let resp_body = {
                            let mut st = srv_state.lock().unwrap();
                            let acct = st.accounts.entry(token.clone()).or_default();
                            json!({
                                "profile": acct.profile.clone().unwrap_or(Value::Null),
                                "updateAt": acct.update_at.clone(),
                            })
                            .to_string()
                        };
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                            resp_body.len()
                        );
                        let _ = stream.write_all(resp.as_bytes()).await;
                    } else if method == "PUT" && path == "/api/user/scheme-profile" {
                        let payload: Value =
                            serde_json::from_slice(body_bytes).unwrap_or(Value::Null);
                        let data = payload["data"].clone();
                        let (status, resp_body) = {
                            let mut st = srv_state.lock().unwrap();
                            if st.faults.fail_next_put_500 {
                                st.faults.fail_next_put_500 = false;
                                (
                                    "500 Internal Server Error",
                                    json!({"error": "server"}).to_string(),
                                )
                            } else {
                                let acct = st.accounts.entry(token.clone()).or_default();
                                acct.seq += 1;
                                acct.put_count += 1;
                                let ts = format!(
                                    "2026-12-29T12:{:02}:{:02}Z",
                                    acct.seq / 60,
                                    acct.seq % 60
                                );
                                acct.profile = Some(data.clone());
                                acct.update_at = Some(ts.clone());
                                (
                                    "200 OK",
                                    json!({"profile": data, "updateAt": ts}).to_string(),
                                )
                            }
                        };
                        let resp = format!(
                            "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                            resp_body.len()
                        );
                        let _ = stream.write_all(resp.as_bytes()).await;
                    } else if method == "GET" && path == "/api/user/scheme-packages" {
                        let resp_body = {
                            let mut st = srv_state.lock().unwrap();
                            let acct = st.accounts.entry(token.clone()).or_default();
                            let list: Vec<Value> = acct
                                .packages
                                .iter()
                                .map(|p| {
                                    json!({
                                        "id": p.id,
                                        "schemeKey": p.scheme_key,
                                        "name": format!("{}.zip", p.scheme_key),
                                        "version": "1.0.0",
                                        "size": p.zip_bytes.len(),
                                        "sha256": p.sha256,
                                        "createAt": "2026-12-29T00:00:00Z",
                                    })
                                })
                                .collect();
                            json!({"packages": list}).to_string()
                        };
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                            resp_body.len()
                        );
                        let _ = stream.write_all(resp.as_bytes()).await;
                    } else if method == "GET" && path.starts_with("/api/user/scheme-packages/") {
                        let id = path.trim_start_matches("/api/user/scheme-packages/");
                        let location = format!("{srv_base}/blob/{token}/{id}");
                        let resp = format!(
                            "HTTP/1.1 302 Found\r\nLocation: {location}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        );
                        let _ = stream.write_all(resp.as_bytes()).await;
                    } else if method == "GET" && path.starts_with("/blob/") {
                        let rest = path.trim_start_matches("/blob/");
                        let (blob_token, id) = rest.split_once('/').unwrap_or(("", ""));
                        let pause = {
                            let mut st = srv_state.lock().unwrap();
                            if st
                                .faults
                                .pause_pkg_id_once
                                .as_ref()
                                .is_some_and(|(target, _, _)| target == id)
                            {
                                st.faults.pause_pkg_id_once.take().map(|(_, tx, rx)| (tx, rx))
                            } else {
                                None
                            }
                        };
                        if let Some((arrived, release)) = pause {
                            let _ = arrived.send(());
                            let _ = release.await;
                        }
                        let maybe_bytes = {
                            let mut st = srv_state.lock().unwrap();
                            if st.faults.fail_pkg_id_once.as_deref() == Some(id) {
                                st.faults.fail_pkg_id_once = None;
                                Err("500 Internal Server Error")
                            } else {
                                let acct = st.accounts.entry(blob_token.to_owned()).or_default();
                                acct.packages
                                    .iter()
                                    .find(|p| p.id == id)
                                    .map(|p| p.zip_bytes.clone())
                                    .ok_or("404 Not Found")
                            }
                        };
                        match maybe_bytes {
                            Ok(bytes) => {
                                let head = format!(
                                    "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                                    bytes.len()
                                );
                                let _ = stream.write_all(head.as_bytes()).await;
                                let _ = stream.write_all(&bytes).await;
                            }
                            Err(status) => {
                                let body = json!({"error": status}).to_string();
                                let resp = format!(
                                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                                    body.len()
                                );
                                let _ = stream.write_all(resp.as_bytes()).await;
                            }
                        }
                    } else {
                        let body =
                            json!({"error": format!("unhandled {method} {path}")}).to_string();
                        let resp = format!(
                            "HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                            body.len()
                        );
                        let _ = stream.write_all(resp.as_bytes()).await;
                    }
                });
            }
        });
        Self {
            base_url,
            state,
            _handle: handle,
        }
    }

    fn seed_package(&self, token: &str, id: &str, scheme_key: &str) {
        use sha2::{Digest, Sha256};
        use std::io::Write;
        let mut cursor = std::io::Cursor::new(Vec::new());
        {
            let mut zip = zip::ZipWriter::new(&mut cursor);
            zip.start_file(
                format!("{scheme_key}.schema.yaml"),
                zip::write::SimpleFileOptions::default(),
            )
            .unwrap();
            zip.write_all(format!("schema:\n  schema_id: {scheme_key}\n").as_bytes())
                .unwrap();
            zip.finish().unwrap();
        }
        let bytes = cursor.into_inner();
        let sha = format!("{:x}", Sha256::digest(&bytes));
        let mut st = self.state.lock().unwrap();
        let acct = st.accounts.entry(token.to_owned()).or_default();
        acct.packages.retain(|p| p.id != id);
        acct.packages.push(CloudPkgBlob {
            id: id.to_owned(),
            scheme_key: scheme_key.to_owned(),
            sha256: sha,
            zip_bytes: bytes,
        });
    }

    fn put_count(&self, token: &str) -> usize {
        self.state
            .lock()
            .unwrap()
            .accounts
            .get(token)
            .map(|a| a.put_count)
            .unwrap_or(0)
    }

    fn current_profile(&self, token: &str) -> Option<Value> {
        self.state
            .lock()
            .unwrap()
            .accounts
            .get(token)
            .and_then(|a| a.profile.clone())
    }

    fn current_update_at(&self, token: &str) -> Option<String> {
        self.state
            .lock()
            .unwrap()
            .accounts
            .get(token)
            .and_then(|a| a.update_at.clone())
    }
}

fn rule_has_news(
    offer: &Value,
    local: &Value,
    platform: Platform,
    known_themes: &BTreeSet<String>,
    last_sync_at: Option<&str>,
) -> bool {
    let is_mobile = matches!(platform, Platform::Android | Platform::Ios);
    let is_windows = matches!(platform, Platform::Windows);
    let o_set = offer.get("settings").and_then(Value::as_object);
    let l_set = local.get("settings").and_then(Value::as_object);

    let leaf_diff = |o: Option<&Map<String, Value>>,
                     l: Option<&Map<String, Value>>,
                     k: &str,
                     allow_null: bool| {
        let Some(om) = o else { return false };
        let Some(ov) = om.get(k) else { return false };
        if !allow_null && ov.is_null() {
            return false;
        }
        let lv = l.and_then(|m| m.get(k));
        match lv {
            None => !ov.is_null(),
            Some(lv) => !profile_parts::values_equal(ov, lv),
        }
    };

    if leaf_diff(o_set, l_set, "selected_scheme", false) {
        return true;
    }
    if o_set.is_some_and(|m| m.contains_key("hidden_schemes")) {
        let norm = |m: Option<&Map<String, Value>>| -> Vec<String> {
            m.and_then(|m| m.get("hidden_schemes"))
                .and_then(Value::as_array)
                .map(|a| {
                    a.iter()
                        .filter_map(Value::as_str)
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned)
                        .collect::<BTreeSet<_>>()
                        .into_iter()
                        .collect()
                })
                .unwrap_or_default()
        };
        if norm(o_set) != norm(l_set) {
            return true;
        }
    }
    if !is_mobile {
        for k in [
            "desktop_english_mode",
            "desktop_english_switch_key",
            "desktop_switcher_hotkey",
        ] {
            if leaf_diff(o_set, l_set, k, false) {
                return true;
            }
        }
    }
    if is_mobile
        && let Some(oa) = o_set.and_then(|m| m.get("android")).and_then(Value::as_object)
    {
        let la = l_set.and_then(|m| m.get("android")).and_then(Value::as_object);
        for (k, v) in oa {
            if v.is_null() {
                continue;
            }
            if k == "key_sound_profile" && v.as_str().is_none_or(|s| s.is_empty()) {
                continue;
            }
            if leaf_diff(Some(oa), la, k, false) {
                return true;
            }
        }
    }
    if let Some(oui) = o_set.and_then(|m| m.get("ime_ui")).and_then(Value::as_object) {
        let lui = l_set.and_then(|m| m.get("ime_ui")).and_then(Value::as_object);
        if leaf_diff(Some(oui), lui, "color_scheme", false) {
            return true;
        }
        if !is_mobile {
            for k in ["embedded_composition", "hide_candidate_panel"] {
                if leaf_diff(Some(oui), lui, k, false) {
                    return true;
                }
            }
            if leaf_diff(Some(oui), lui, "candidate_panel_max_width", true) {
                return true;
            }
        }
        if is_windows && leaf_diff(Some(oui), lui, "show_tray_mode_indicator", false) {
            return true;
        }
        if oui.contains_key("theme_id") || oui.contains_key("theme_adjustments") {
            let o_has_adj = oui.get("theme_adjustments").is_some_and(Value::is_object);
            let o_tid = oui
                .get("theme_id")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty());
            let l_tid = lui
                .and_then(|m| m.get("theme_id"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty());
            let known = o_tid.is_none_or(|id| known_themes.is_empty() || known_themes.contains(id));
            if !o_has_adj {
                let can_adopt = last_sync_at.is_none_or(|s| s.is_empty())
                    && lui.is_some()
                    && l_tid.is_none()
                    && lui
                        .and_then(|m| m.get("theme_adjustments"))
                        .and_then(Value::as_object)
                        .is_none_or(|a| a.is_empty());
                if o_tid.is_some() && known && can_adopt {
                    return true;
                }
            } else if known && !(o_tid.is_none() && l_tid.is_some()) {
                let o_adj = oui.get("theme_adjustments").unwrap();
                let empty = json!({});
                let l_adj = lui.and_then(|m| m.get("theme_adjustments")).unwrap_or(&empty);
                if o_tid != l_tid || !profile_parts::values_equal(o_adj, l_adj) {
                    return true;
                }
            }
        }
    }
    let pkg_keys = |p: &Value, include_local: bool| -> BTreeSet<String> {
        p.get("packages")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(|e| {
                        let k = e.get("scheme_key")?.as_str()?;
                        if k.is_empty() {
                            return None;
                        }
                        if !include_local
                            && e.get("source").and_then(Value::as_str) == Some("local")
                        {
                            return None;
                        }
                        Some(k.to_owned())
                    })
                    .collect()
            })
            .unwrap_or_default()
    };
    let local_pkgs = pkg_keys(local, true);
    let offer_installable = pkg_keys(offer, false);
    if offer_installable.iter().any(|k| !local_pkgs.contains(k)) {
        return true;
    }
    if let Some(oa) = offer
        .get("active_scheme")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        let can_take = local_pkgs.contains(oa) || offer_installable.contains(oa);
        let la = local
            .get("active_scheme")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty());
        if can_take && Some(oa) != la {
            return true;
        }
    }
    false
}

fn cloud_is_newer(cloud_at: Option<&str>, synced_at: Option<&str>) -> bool {
    let (Some(c), Some(s)) = (
        cloud_at.filter(|x| !x.is_empty()),
        synced_at.filter(|x| !x.is_empty()),
    ) else {
        return true;
    };
    c > s
}

/// Real `Core` + disk-backed device mirroring `controller.dart`'s 3-step accept
/// (`_packages_only: true` -> native OS settings -> final `apply_profile_at`) and refusal flow.
struct RealDevice {
    _dir: tempfile::TempDir,
    env: AppEnv,
    user_root: PathBuf,
    core: Arc<Core>,
    account_id: i64,
    api_base: String,
    selected_scheme: String,
    color_scheme: String,
    theme_id: Option<String>,
    theme_adjustments: Map<String, Value>,
    known_themes: BTreeSet<String>,
    desktop_english_mode: String,
    desktop_english_switch_key: String,
    desktop_switcher_hotkey: String,
    embedded_composition: bool,
    hide_candidate_panel: bool,
    candidate_panel_max_width: Option<f64>,
    show_tray_mode_indicator: bool,
    haptics_enabled: bool,
    number_row_enabled: bool,
    mnemonic_hints_enabled: bool,
    key_sound_profile: String,
    pending_profile: Option<Value>,
    pending_offer: Option<Value>,
    pending_update_at: Option<String>,
    pending_active_scheme: Option<String>,
    active_scheme_dialog_count: usize,
}

impl RealDevice {
    fn new(platform: Platform, api_base: &str, account_id: i64, token: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let env = AppEnv {
            data_dir: dir.path().join("data"),
            cache_dir: dir.path().join("cache"),
            resource_dir: dir.path().join("resources"),
            app_version: "4.0.0-test".into(),
            platform,
        };
        let user_root = dir.path().join("rime");
        std::fs::create_dir_all(&user_root).unwrap();
        let core = Core::new(env.clone(), Arc::new(TestSink)).unwrap();
        core.import_legacy_state(
            Some(token.into()),
            Some(json!({"id": account_id, "email": format!("u{account_id}@example.invalid")})),
            false,
        )
        .unwrap();
        core.update_state(|st| {
            st.installed_packages.insert(
                "keytao".into(),
                InstalledPackage {
                    version: Some("1.0.0".into()),
                },
            );
            st.active_scheme = Some("keytao".into());
            st.follow_account_sync = true;
            st.scheme_profile_dirty = false;
        })
        .unwrap();
        let known_themes = ["keytao.blank", "keytao.peach", "keytao.mist"]
            .into_iter()
            .map(str::to_owned)
            .collect();
        Self {
            _dir: dir,
            env,
            user_root,
            core,
            account_id,
            api_base: api_base.into(),
            selected_scheme: "keytao".into(),
            color_scheme: "auto".into(),
            theme_id: None,
            theme_adjustments: Map::new(),
            known_themes,
            desktop_english_mode: "schema".into(),
            desktop_english_switch_key: "shift".into(),
            desktop_switcher_hotkey: "Control+grave".into(),
            embedded_composition: false,
            hide_candidate_panel: false,
            candidate_panel_max_width: None,
            show_tray_mode_indicator: true,
            haptics_enabled: true,
            number_row_enabled: false,
            mnemonic_hints_enabled: false,
            key_sound_profile: "system".into(),
            pending_profile: None,
            pending_offer: None,
            pending_update_at: None,
            pending_active_scheme: None,
            active_scheme_dialog_count: 0,
        }
    }

    fn is_mobile(&self) -> bool {
        matches!(self.env.platform, Platform::Android | Platform::Ios)
    }

    fn is_windows(&self) -> bool {
        matches!(self.env.platform, Platform::Windows)
    }

    fn restart(&mut self) {
        self.pending_profile = None;
        self.pending_offer = None;
        self.pending_update_at = None;
        self.pending_active_scheme = None;
        let core = Core::new(self.env.clone(), Arc::new(TestSink)).unwrap();
        let st = sync_state(&core);
        if let Some(s) = st["settings"]["selected_scheme"].as_str() {
            self.selected_scheme = s.to_owned();
        }
        self.core = core;
    }

    fn snapshot_settings(&self) -> Value {
        let cur_state = sync_state(&self.core);
        let mut base = cur_state["settings"]
            .as_object()
            .cloned()
            .unwrap_or_default();
        if self.is_mobile() {
            base.remove("desktop_english_mode");
            base.remove("desktop_english_switch_key");
            base.remove("desktop_switcher_hotkey");
        } else {
            base.remove("android");
        }
        base.insert("selected_scheme".into(), json!(self.selected_scheme));
        if self.is_mobile() {
            base.insert(
                "android".into(),
                json!({
                    "haptics_enabled": self.haptics_enabled,
                    "number_row_enabled": self.number_row_enabled,
                    "mnemonic_hints_enabled": self.mnemonic_hints_enabled,
                    "key_sound_profile": self.key_sound_profile,
                }),
            );
        } else {
            base.insert(
                "desktop_english_mode".into(),
                json!(self.desktop_english_mode),
            );
            base.insert(
                "desktop_english_switch_key".into(),
                json!(self.desktop_english_switch_key),
            );
            base.insert(
                "desktop_switcher_hotkey".into(),
                json!(self.desktop_switcher_hotkey),
            );
        }
        let mut ui = Map::new();
        if let Some(tid) = &self.theme_id {
            ui.insert("theme_id".into(), json!(tid));
        }
        ui.insert("color_scheme".into(), json!(self.color_scheme));
        ui.insert(
            "theme_adjustments".into(),
            Value::Object(self.theme_adjustments.clone()),
        );
        if !self.is_mobile() {
            ui.insert(
                "embedded_composition".into(),
                json!(self.embedded_composition),
            );
            ui.insert(
                "hide_candidate_panel".into(),
                json!(self.hide_candidate_panel),
            );
            ui.insert(
                "candidate_panel_max_width".into(),
                match self.candidate_panel_max_width {
                    Some(w) => json!(w),
                    None => Value::Null,
                },
            );
        }
        if self.is_windows() {
            ui.insert(
                "show_tray_mode_indicator".into(),
                json!(self.show_tray_mode_indicator),
            );
        }
        base.insert("ime_ui".into(), Value::Object(ui));
        Value::Object(base)
    }

    fn persist_local_change(&mut self) {
        let mut snap = self.snapshot_settings();
        snap["_sync_dirty"] = json!(true);
        set_preferences(&self.core, None, None, None, Some(snap)).unwrap();
    }

    fn install_package_local(&mut self, key: &str, version: &str, cloud_id: Option<&str>) {
        self.core
            .update_state(|st| {
                st.installed_packages.insert(
                    key.into(),
                    InstalledPackage {
                        version: Some(version.into()),
                    },
                );
                if let Some(id) = cloud_id {
                    st.scheme_cloud_ids.insert(key.into(), id.into());
                }
            })
            .unwrap();
    }

    fn switch_active_scheme(&mut self, key: &str) {
        self.core
            .update_state(|st| {
                st.active_scheme = Some(key.into());
            })
            .unwrap();
    }

    fn apply_platform_settings_from_offer(
        &mut self,
        settings: &Value,
        last_sync_at: Option<&str>,
    ) {
        let Some(obj) = settings.as_object() else {
            return;
        };
        if let Some(s) = obj.get("selected_scheme").and_then(Value::as_str) {
            self.selected_scheme = s.to_owned();
        }
        if self.is_mobile()
            && let Some(a) = obj.get("android").and_then(Value::as_object)
        {
            if let Some(v) = a.get("haptics_enabled").and_then(Value::as_bool) {
                self.haptics_enabled = v;
            }
            if let Some(v) = a.get("number_row_enabled").and_then(Value::as_bool) {
                self.number_row_enabled = v;
            }
            if let Some(v) = a.get("mnemonic_hints_enabled").and_then(Value::as_bool) {
                self.mnemonic_hints_enabled = v;
            }
            if let Some(v) = a.get("key_sound_profile").and_then(Value::as_str)
                && !v.is_empty()
            {
                self.key_sound_profile = v.to_owned();
            }
        }
        if let Some(ui) = obj.get("ime_ui").and_then(Value::as_object) {
            let incoming_tid = ui
                .get("theme_id")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty());
            let has_adj = ui.get("theme_adjustments").is_some_and(Value::is_object);
            let adopt_old = !has_adj
                && incoming_tid.is_some()
                && last_sync_at.is_none_or(|s| s.is_empty())
                && self.theme_id.is_none()
                && self.theme_adjustments.is_empty();
            if has_adj || adopt_old {
                match incoming_tid {
                    Some(tid) if self.known_themes.contains(tid) => {
                        self.theme_id = Some(tid.to_owned());
                        if let Some(adj) = ui.get("theme_adjustments").and_then(Value::as_object) {
                            self.theme_adjustments = adj.clone();
                        }
                    }
                    Some(_) => {}
                    None => {
                        if self.theme_id.is_none()
                            && let Some(adj) =
                                ui.get("theme_adjustments").and_then(Value::as_object)
                        {
                            self.theme_adjustments = adj.clone();
                        }
                    }
                }
            }
            if let Some(cs) = ui.get("color_scheme").and_then(Value::as_str) {
                self.color_scheme = cs.to_owned();
            }
            if !self.is_mobile() {
                if let Some(v) = ui.get("embedded_composition").and_then(Value::as_bool) {
                    self.embedded_composition = v;
                }
                if let Some(v) = ui.get("hide_candidate_panel").and_then(Value::as_bool) {
                    self.hide_candidate_panel = v;
                }
                if ui.contains_key("candidate_panel_max_width") {
                    self.candidate_panel_max_width =
                        ui.get("candidate_panel_max_width").and_then(Value::as_f64);
                }
            }
            if self.is_windows()
                && let Some(v) = ui.get("show_tray_mode_indicator").and_then(Value::as_bool)
            {
                self.show_tray_mode_indicator = v;
            }
        }
        if !self.is_mobile() {
            if let Some(v) = obj.get("desktop_english_mode").and_then(Value::as_str) {
                self.desktop_english_mode = v.to_owned();
            }
            if let Some(v) = obj.get("desktop_english_switch_key").and_then(Value::as_str) {
                self.desktop_english_switch_key = v.to_owned();
            }
            if let Some(v) = obj.get("desktop_switcher_hotkey").and_then(Value::as_str) {
                self.desktop_switcher_hotkey = v.to_owned();
            }
        }
    }

    fn is_hydration_only(
        &self,
        prev: &Value,
        next: &Value,
        has_seen: bool,
        last_sync_at: Option<&str>,
    ) -> bool {
        let has_synced = prev.as_object().is_some_and(|m| {
            m.keys()
                .any(|k| k != "scheme_library" && k != "custom_git_schemes")
        });
        if !has_synced {
            return true;
        }
        if has_seen {
            return false;
        }
        !rule_has_news(
            &json!({"version": 1, "packages": [], "settings": prev}),
            &json!({"version": 1, "packages": [], "settings": next}),
            self.env.platform,
            &self.known_themes,
            last_sync_at,
        )
    }

    async fn open(&mut self) -> Result<bool, CoreError> {
        let st = sync_state(&self.core);
        if st["follow_account_sync"] != json!(true) {
            return Ok(false);
        }
        let known_sync_at = st["last_sync_at"].as_str().map(str::to_owned);
        let seen_profile = st
            .get("last_cloud_profile")
            .filter(|v| v.is_object())
            .cloned();
        let prev_settings = st["settings"].clone();
        let env = fetch_profile_at(&self.core, &self.api_base).await?;
        let hydrated = set_preferences(
            &self.core,
            None,
            None,
            None,
            Some(self.snapshot_settings()),
        )?;
        if hydrated["was_dirty"] != json!(true)
            && hydrated["profile_dirty"] == json!(true)
            && self.is_hydration_only(
                &prev_settings,
                &hydrated["settings"],
                seen_profile.is_some(),
                known_sync_at.as_deref(),
            )
        {
            set_preferences(
                &self.core,
                None,
                None,
                None,
                Some(json!({
                    "_meta_only": true,
                    "_ack_revision": hydrated["revision"],
                    "_ack_account": self.account_id,
                })),
            )?;
        }
        let local = export_profile(&self.core)?;
        let opened_dialog = self.evaluate_fetched(
            &env["profile"],
            &env["offer"],
            env["updateAt"].as_str(),
            &local,
            known_sync_at.as_deref(),
            seen_profile.as_ref(),
        )?;
        let after = sync_state(&self.core);
        if !opened_dialog && after["profile_dirty"] == json!(true) {
            self.auto_upload().await?;
        }
        Ok(opened_dialog)
    }

    fn evaluate_fetched(
        &mut self,
        profile: &Value,
        offer: &Value,
        cloud_at: Option<&str>,
        local: &Value,
        known_sync_at: Option<&str>,
        seen_profile: Option<&Value>,
    ) -> Result<bool, CoreError> {
        if !profile.is_object() {
            self.pending_profile = None;
            self.pending_offer = None;
            self.pending_update_at = None;
            return Ok(false);
        }
        let eff_offer = if offer.is_object() { offer } else { profile };
        let newer = cloud_is_newer(cloud_at, known_sync_at);
        if newer
            && rule_has_news(
                eff_offer,
                local,
                self.env.platform,
                &self.known_themes,
                known_sync_at,
            )
        {
            self.pending_profile = Some(profile.clone());
            self.pending_offer = Some(eff_offer.clone());
            self.pending_update_at = cloud_at.map(str::to_owned);
            return Ok(true);
        }
        self.pending_profile = None;
        self.pending_offer = None;
        self.pending_update_at = None;
        if let Some(ts) = cloud_at.filter(|s| !s.is_empty())
            && (newer || (seen_profile.is_none() && Some(ts) == known_sync_at))
        {
            set_preferences(
                &self.core,
                None,
                None,
                None,
                Some(json!({
                    "_meta_only": true,
                    "_ack_sync_at": ts,
                    "_ack_profile": profile,
                    "_ack_account": self.account_id,
                })),
            )?;
        }
        Ok(false)
    }

    /// Step a only (`_packages_only: true`).
    async fn accept_step_a(&self) -> Result<Value, CoreError> {
        let profile = self.pending_profile.clone().expect("no pending profile");
        let offer = self.pending_offer.clone().unwrap_or_else(|| profile.clone());
        let base_rev = sync_state(&self.core)["revision"].as_u64().unwrap();
        let mut payload = profile;
        payload["_offer"] = offer;
        payload["_base_revision"] = json!(base_rev);
        payload["_packages_only"] = json!(true);
        apply_profile_at(&self.core, payload, &self.user_root, &self.api_base).await
    }

    /// Step b only (native OS settings).
    fn accept_step_b(&mut self) {
        let profile = self.pending_profile.clone().expect("no pending profile");
        let offer = self.pending_offer.clone().unwrap_or(profile);
        let last_sync_at = sync_state(&self.core)["last_sync_at"]
            .as_str()
            .map(str::to_owned);
        self.apply_platform_settings_from_offer(&offer["settings"], last_sync_at.as_deref());
    }

    /// Full 3-step accept mirroring `applyCloudProfile` in `controller.dart`.
    async fn accept(&mut self, accept_active_scheme: bool) -> Result<Value, CoreError> {
        let pkg_result = self.accept_step_a().await?;
        if pkg_result["account_changed"] == json!(true) {
            return Err(CoreError::Other("account_changed".into()));
        }
        let next_rev = pkg_result["revision"].as_u64().unwrap();
        self.accept_step_b();
        self.accept_step_c(next_rev, accept_active_scheme).await
    }

    async fn accept_step_c(
        &mut self,
        expected_rev: u64,
        accept_active_scheme: bool,
    ) -> Result<Value, CoreError> {
        let profile = self.pending_profile.clone().expect("no pending profile");
        let offer = self.pending_offer.clone().unwrap_or_else(|| profile.clone());
        let cloud_at = self.pending_update_at.clone();
        let mut payload = profile;
        payload["_offer"] = offer.clone();
        payload["_base_revision"] = json!(expected_rev);
        if let Some(ts) = &cloud_at {
            payload["_cloud_update_at"] = json!(ts);
        }
        let result =
            apply_profile_at(&self.core, payload, &self.user_root, &self.api_base).await?;
        if result["account_changed"] == json!(true) {
            return Err(CoreError::Other("account_changed".into()));
        }
        let active = result["active_scheme"].as_str().map(str::to_owned);
        let cur_active = self.core.state().active_scheme;
        self.pending_active_scheme = active.filter(|a| cur_active.as_deref() != Some(a.as_str()));
        if self.pending_active_scheme.is_some() {
            self.active_scheme_dialog_count += 1;
        }
        self.pending_profile = None;
        self.pending_offer = None;
        self.pending_update_at = None;

        if result["dirty"] != json!(true) {
            let snap = set_preferences(
                &self.core,
                None,
                None,
                None,
                Some(self.snapshot_settings()),
            )?;
            let snap_rev = snap["revision"].as_u64().unwrap();
            set_preferences(
                &self.core,
                None,
                None,
                None,
                Some(json!({
                    "_meta_only": true,
                    "_ack_revision": snap_rev,
                    "_ack_account": self.account_id,
                })),
            )?;
        } else if result["was_dirty"] == json!(true) && result["concurrent_change"] != json!(true) {
            let mut snap = self.snapshot_settings();
            snap["_base_offer"] = offer;
            snap["_ack_account"] = json!(self.account_id);
            set_preferences(&self.core, None, None, None, Some(snap))?;
        }

        if let Some(target) = self.pending_active_scheme.take()
            && accept_active_scheme
            && self.core.state().installed_packages.contains_key(&target)
        {
            self.switch_active_scheme(&target);
        }
        if sync_state(&self.core)["profile_dirty"] == json!(true) {
            self.auto_upload().await?;
        }
        Ok(result)
    }

    /// Mirrors `dismissCloudProfileOffer` in `controller.dart` (Amendment 3 point 2).
    async fn refuse(&mut self) -> Result<(), CoreError> {
        let profile = self.pending_profile.take();
        let cloud_at = self.pending_update_at.take();
        self.pending_offer = None;
        let st = sync_state(&self.core);
        let first_decision = !st["last_cloud_profile"].is_object();
        let rev = st["revision"].as_u64().unwrap();
        if let (Some(p), Some(ts)) = (profile, cloud_at.filter(|s| !s.is_empty())) {
            let mut payload = json!({
                "_meta_only": true,
                "_ack_sync_at": ts,
                "_ack_profile": p,
                "_ack_account": self.account_id,
            });
            if first_decision {
                payload["_ack_revision"] = json!(rev);
            }
            set_preferences(&self.core, None, None, None, Some(payload))?;
        }
        if sync_state(&self.core)["profile_dirty"] == json!(true) {
            self.auto_upload().await?;
        }
        Ok(())
    }

    async fn auto_upload(&mut self) -> Result<bool, CoreError> {
        let st = sync_state(&self.core);
        if st["follow_account_sync"] != json!(true) || self.pending_profile.is_some() {
            return Ok(false);
        }
        let known_sync_at = st["last_sync_at"].as_str().map(str::to_owned);
        let seen_profile = st
            .get("last_cloud_profile")
            .filter(|v| v.is_object())
            .cloned();
        let env = fetch_profile_at(&self.core, &self.api_base).await?;
        if env["profile"].is_object() {
            let newer = cloud_is_newer(env["updateAt"].as_str(), known_sync_at.as_deref());
            let local = if newer {
                set_preferences(
                    &self.core,
                    None,
                    None,
                    None,
                    Some(self.snapshot_settings()),
                )?;
                export_profile(&self.core)?
            } else {
                json!({})
            };
            if self.evaluate_fetched(
                &env["profile"],
                &env["offer"],
                env["updateAt"].as_str(),
                &local,
                known_sync_at.as_deref(),
                seen_profile.as_ref(),
            )? {
                return Ok(false);
            }
        }
        set_preferences(
            &self.core,
            None,
            None,
            None,
            Some(self.snapshot_settings()),
        )?;
        let res = upload_profile_at(&self.core, &self.api_base).await?;
        if res["account_changed"] == json!(true) {
            return Ok(false);
        }
        Ok(true)
    }

    async fn manual_upload(&mut self) -> Result<Value, CoreError> {
        set_preferences(
            &self.core,
            None,
            None,
            None,
            Some(json!({
                "_meta_only": true,
                "_drop_base": true,
                "_ack_account": self.account_id,
            })),
        )?;
        set_preferences(
            &self.core,
            None,
            None,
            None,
            Some(self.snapshot_settings()),
        )?;
        upload_profile_at(&self.core, &self.api_base).await
    }
}

#[tokio::test]
async fn step_a_failure_retry_and_refusal_matrix_leaves_no_trace() {
    // Matrix: (first_sync vs synced_device) x (1st pkg fails vs 2nd pkg fails) x (retry vs refuse)
    for first_sync in [true, false] {
        for fail_second_pkg in [false, true] {
            for do_retry in [true, false] {
                let label = format!(
                    "first_sync={first_sync} fail_second={fail_second_pkg} retry={do_retry}"
                );
                let cloud = LocalCloud::start().await;
                let tok = "tok-step-a";
                cloud.seed_package(tok, "11", "xmjd");
                cloud.seed_package(tok, "12", "txjx");

                let mut mac = RealDevice::new(Platform::MacOs, &cloud.base_url, 1, tok);
                let mut phone = RealDevice::new(Platform::Android, &cloud.base_url, 1, tok);

                if !first_sync {
                    mac.color_scheme = "light".into();
                    mac.persist_local_change();
                    mac.auto_upload().await.unwrap();
                    assert!(phone.open().await.unwrap(), "{label}");
                    phone.accept(true).await.unwrap();
                    assert_eq!(sync_state(&phone.core)["profile_dirty"], false, "{label}");
                } else {
                    phone.theme_id = Some("keytao.mist".into());
                    phone.color_scheme = "light".into();
                    phone
                        .core
                        .update_state(|st| st.scheme_profile_dirty = false)
                        .unwrap();
                }

                // Mac adds two cloud packages (txjx, xmjd sorted alphabetically -> txjx first, xmjd second)
                // plus color_scheme=dark and active_scheme=xmjd.
                mac.install_package_local("txjx", "1.0.0", Some("12"));
                mac.install_package_local("xmjd", "1.0.0", Some("11"));
                mac.switch_active_scheme("xmjd");
                mac.theme_id = Some("keytao.peach".into());
                mac.color_scheme = "dark".into();
                mac.persist_local_change();
                mac.auto_upload().await.unwrap();

                let cloud_before = cloud.current_profile(tok).unwrap();
                let puts_before = cloud.put_count(tok);
                let phone_settings_before = phone.core.state().scheme_sync_settings.clone();

                assert!(phone.open().await.unwrap(), "{label}");
                // Offer packages are sorted by scheme_key: "txjx" (id 12) then "xmjd" (id 11).
                let failing_id = if fail_second_pkg { "11" } else { "12" };
                cloud.state.lock().unwrap().faults.fail_pkg_id_once = Some(failing_id.into());

                assert!(
                    phone.accept(false).await.is_err(),
                    "{label}: step a must fail on HTTP 500"
                );
                // After failure in step a: dirty restored to false, device settings untouched,
                // native OS settings untouched, no upload!
                let disk_after_fail = AppState::load(&phone.env.data_dir).unwrap();
                assert!(!disk_after_fail.scheme_profile_dirty, "{label}: dirty after fail");
                assert_eq!(phone.color_scheme, "light", "{label}: OS color_scheme untouched");
                assert_eq!(
                    disk_after_fail.scheme_sync_settings["ime_ui"]["color_scheme"],
                    json!("light"),
                    "{label}: disk settings untouched"
                );
                if fail_second_pkg {
                    assert!(
                        disk_after_fail.installed_packages.contains_key("txjx"),
                        "{label}: first pkg stayed installed"
                    );
                    assert!(
                        !disk_after_fail.installed_packages.contains_key("xmjd"),
                        "{label}: failing second pkg not installed"
                    );
                } else {
                    assert!(
                        !disk_after_fail.installed_packages.contains_key("txjx"),
                        "{label}: failing first pkg not installed"
                    );
                }
                assert_eq!(cloud.put_count(tok), puts_before, "{label}: no upload on fail");

                if do_retry {
                    phone.accept(false).await.unwrap();
                    assert_eq!(phone.color_scheme, "dark", "{label}: retry applied dark");
                    assert!(
                        phone.core.state().installed_packages.contains_key("txjx")
                            && phone.core.state().installed_packages.contains_key("xmjd"),
                        "{label}: retry installed both packages"
                    );
                    assert!(
                        !AppState::load(&phone.env.data_dir)
                            .unwrap()
                            .scheme_profile_dirty,
                        "{label}: clean after retry"
                    );
                    assert_eq!(
                        cloud.put_count(tok),
                        puts_before,
                        "{label}: retry ends without an additional upload"
                    );
                } else {
                    phone.refuse().await.unwrap();
                    assert_eq!(phone.color_scheme, "light", "{label}: refuse kept OS light");
                    assert_eq!(
                        AppState::load(&phone.env.data_dir)
                            .unwrap()
                            .scheme_sync_settings["ime_ui"]["color_scheme"],
                        json!("light"),
                        "{label}: refuse kept disk settings"
                    );
                    if !first_sync {
                        assert_eq!(
                            AppState::load(&phone.env.data_dir)
                                .unwrap()
                                .scheme_sync_settings,
                            phone_settings_before,
                            "{label}: synced device settings unchanged"
                        );
                    }
                    assert_eq!(
                        cloud.put_count(tok),
                        puts_before,
                        "{label}: refuse must not upload"
                    );
                    assert_eq!(
                        cloud.current_profile(tok).unwrap(),
                        cloud_before,
                        "{label}: whole cloud untouched after refusal"
                    );
                }
            }
        }
    }
}

#[tokio::test]
async fn app_killed_after_step_a_and_after_step_b_loses_nothing() {
    let cloud = LocalCloud::start().await;
    let tok = "tok-kill";
    cloud.seed_package(tok, "21", "xmjd");

    let mut mac = RealDevice::new(Platform::MacOs, &cloud.base_url, 1, tok);
    let mut phone = RealDevice::new(Platform::Android, &cloud.base_url, 1, tok);

    // Align first so we test a synced device with a kept difference (theme=mist vs peach).
    mac.theme_id = Some("keytao.peach".into());
    mac.color_scheme = "light".into();
    mac.persist_local_change();
    mac.auto_upload().await.unwrap();

    phone.theme_id = Some("keytao.mist".into());
    phone.color_scheme = "light".into();
    assert!(phone.open().await.unwrap());
    phone.refuse().await.unwrap();

    // Mac adds xmjd + color_scheme=dark.
    mac.install_package_local("xmjd", "1.0.0", Some("21"));
    mac.color_scheme = "dark".into();
    mac.persist_local_change();
    mac.auto_upload().await.unwrap();
    let cloud_before = cloud.current_profile(tok).unwrap();
    let puts_before = cloud.put_count(tok);

    // 1. Kill after step a (packages installed, step b & c never ran).
    assert!(phone.open().await.unwrap());
    let step_a = phone.accept_step_a().await.unwrap();
    assert_eq!(step_a["dirty"], json!(false));
    assert!(phone.core.state().installed_packages.contains_key("xmjd"));
    phone.restart();

    assert!(
        !AppState::load(&phone.env.data_dir)
            .unwrap()
            .scheme_profile_dirty,
        "after kill post-a, dirty must still be false"
    );
    // Next start still offers color_scheme=dark (without uploading!).
    assert!(phone.open().await.unwrap());
    assert_eq!(cloud.put_count(tok), puts_before);

    // 2. Kill after step b (native OS settings already have dark, step c never ran).
    let _ = phone.accept_step_a().await.unwrap();
    phone.accept_step_b();
    assert_eq!(phone.color_scheme, "dark");
    phone.restart();

    // Next start sees its own values equal to the cloud -> no dialog, cloud never overwritten with old light!
    assert!(!phone.open().await.unwrap());
    assert_eq!(phone.color_scheme, "dark");
    assert_eq!(phone.theme_id.as_deref(), Some("keytao.mist"));
    let cp_after_kill = cloud.current_profile(tok).unwrap();
    assert_eq!(cp_after_kill["settings"]["ime_ui"]["color_scheme"], "dark");
    assert_eq!(
        cp_after_kill["settings"]["ime_ui"]["theme_id"],
        "keytao.peach",
        "kept theme difference preserved after kill between b and c"
    );
    assert_eq!(
        cp_after_kill["settings"]["desktop_english_mode"],
        cloud_before["settings"]["desktop_english_mode"],
        "desktop settings preserved after kill between b and c"
    );
    assert_eq!(
        cp_after_kill["packages"],
        cloud_before["packages"],
        "cloud packages preserved after kill between b and c"
    );
}

#[tokio::test]
async fn own_change_during_step_a_stays_visible_and_reaches_cloud() {
    for first_sync in [false, true] {
        let label = format!("first_sync={first_sync}");
        let cloud = LocalCloud::start().await;
        let tok = "tok-own-a";
        cloud.seed_package(tok, "31", "xmjd");

        let mut mac = RealDevice::new(Platform::MacOs, &cloud.base_url, 1, tok);
        let mut phone = RealDevice::new(Platform::Android, &cloud.base_url, 1, tok);

        if !first_sync {
            mac.color_scheme = "light".into();
            mac.persist_local_change();
            mac.auto_upload().await.unwrap();
            assert!(phone.open().await.unwrap(), "{label}");
            phone.accept(true).await.unwrap();
        }

        mac.install_package_local("xmjd", "1.0.0", Some("31"));
        mac.color_scheme = "dark".into();
        mac.persist_local_change();
        mac.auto_upload().await.unwrap();

        assert!(phone.open().await.unwrap(), "{label}");
        let (arr_tx, arr_rx) = oneshot::channel();
        let (rel_tx, rel_rx) = oneshot::channel();
        cloud.state.lock().unwrap().faults.pause_pkg_id_once =
            Some(("31".into(), arr_tx, rel_rx));

        let profile = phone.pending_profile.clone().unwrap();
        let offer = phone.pending_offer.clone().unwrap();
        let base_rev = sync_state(&phone.core)["revision"].as_u64().unwrap();
        let mut pkg_payload = profile;
        pkg_payload["_offer"] = offer;
        pkg_payload["_base_revision"] = json!(base_rev);
        pkg_payload["_packages_only"] = json!(true);

        let core_a = Arc::clone(&phone.core);
        let root_a = phone.user_root.clone();
        let url_a = cloud.base_url.clone();
        let step_a_task =
            tokio::spawn(async move { apply_profile_at(&core_a, pkg_payload, &root_a, &url_a).await });

        arr_rx.await.unwrap();
        // Concurrent own change arrives DURING step a!
        phone.number_row_enabled = true;
        phone.persist_local_change();
        rel_tx.send(()).unwrap();

        let step_a_res = step_a_task.await.unwrap().unwrap();
        assert_eq!(
            step_a_res["dirty"],
            json!(true),
            "{label}: own change during step a keeps dirty"
        );
        assert_eq!(
            step_a_res["concurrent_change"],
            json!(true),
            "{label}: own change during step a reported as concurrent_change"
        );
        let next_rev = step_a_res["revision"].as_u64().unwrap();

        phone.accept_step_b();
        let step_c_res = phone.accept_step_c(next_rev, false).await.unwrap();
        assert_eq!(
            step_c_res["concurrent_change"],
            json!(true),
            "{label}: step c sees own change from step a via returned revision"
        );
        assert_eq!(phone.color_scheme, "dark", "{label}");
        assert!(phone.number_row_enabled, "{label}");
        let cp = cloud.current_profile(tok).unwrap();
        assert_eq!(cp["settings"]["ime_ui"]["color_scheme"], "dark", "{label}");
        assert_eq!(
            cp["settings"]["android"]["number_row_enabled"],
            json!(true),
            "{label}: own change during step a reached cloud"
        );
    }
}

#[tokio::test]
async fn first_decision_with_prior_changes_never_overwrites_cloud_while_silent_ack_still_uploads() {
    // 1. First refusal with prior local changes (dirty=true, seen=None) -> cloud unchanged, 0 uploads.
    let cloud = LocalCloud::start().await;
    let tok = "tok-first-refuse";
    cloud.seed_package(tok, "41", "xmjd");
    let mut mac = RealDevice::new(Platform::MacOs, &cloud.base_url, 1, tok);
    let mut phone = RealDevice::new(Platform::Android, &cloud.base_url, 1, tok);

    mac.install_package_local("xmjd", "1.0.0", Some("41"));
    mac.switch_active_scheme("xmjd");
    mac.theme_id = Some("keytao.peach".into());
    mac.color_scheme = "dark".into();
    mac.persist_local_change();
    mac.auto_upload().await.unwrap();
    let cloud_before = cloud.current_profile(tok).unwrap();
    let puts_before = cloud.put_count(tok);

    // Phone made local changes BEFORE its first sync (dirty=true, seen=None)!
    phone.theme_id = Some("keytao.mist".into());
    phone.color_scheme = "light".into();
    phone.haptics_enabled = false;
    phone.persist_local_change();
    assert!(AppState::load(&phone.env.data_dir).unwrap().scheme_profile_dirty);

    assert!(phone.open().await.unwrap());
    phone.refuse().await.unwrap();

    let phone_disk = AppState::load(&phone.env.data_dir).unwrap();
    assert!(!phone_disk.scheme_profile_dirty, "first refusal puts device in step");
    assert!(phone_disk.last_local_profile.is_some(), "first refusal sets base by rule 3");
    assert_eq!(cloud.put_count(tok), puts_before, "first refusal must not upload");
    assert_eq!(cloud.current_profile(tok).unwrap(), cloud_before, "cloud unchanged");

    // Subsequent own change on Phone merges cleanly: keeps Mac's xmjd & peach, sends Phone's android leaves.
    phone.number_row_enabled = true;
    phone.persist_local_change();
    assert!(phone.auto_upload().await.unwrap());
    let cp = cloud.current_profile(tok).unwrap();
    assert_eq!(cp["active_scheme"], "xmjd");
    assert_eq!(cp["settings"]["ime_ui"]["theme_id"], "keytao.peach");
    assert_eq!(cp["settings"]["android"]["haptics_enabled"], false);
    assert_eq!(cp["settings"]["android"]["number_row_enabled"], true);

    // 2. First accept with prior local changes (dirty=true, seen=None) -> clean, base set, 0 uploads.
    let mut phone2 = RealDevice::new(Platform::Android, &cloud.base_url, 1, tok);
    phone2.theme_id = Some("keytao.mist".into());
    phone2.color_scheme = "light".into();
    phone2.persist_local_change();
    let puts_before_accept = cloud.put_count(tok);
    assert!(phone2.open().await.unwrap());
    phone2.accept(false).await.unwrap();
    assert!(!AppState::load(&phone2.env.data_dir).unwrap().scheme_profile_dirty);
    assert_eq!(cloud.put_count(tok), puts_before_accept, "first accept must not upload");

    // 3. Silent ack without dialog (alpha.2 upgrade: seen=None, last_sync_at==cloud_update_at, dirty=true)
    //    must STILL upload the waiting own change!
    let mut alpha2_mac = RealDevice::new(Platform::MacOs, &cloud.base_url, 1, tok);
    let ts = cloud.current_update_at(tok).unwrap();
    alpha2_mac.desktop_english_mode = "ascii".into();
    alpha2_mac.persist_local_change();
    alpha2_mac
        .core
        .update_state(|st| {
            st.last_scheme_sync_at = Some(ts);
            st.last_cloud_profile = None;
            st.last_local_profile = None;
            st.scheme_profile_dirty = true;
        })
        .unwrap();
    assert!(!alpha2_mac.open().await.unwrap(), "same timestamp -> silent ack, no dialog");
    assert_eq!(
        cloud.current_profile(tok).unwrap()["settings"]["desktop_english_mode"],
        "ascii",
        "alpha.2 waiting change must still upload after silent ack"
    );
}

#[tokio::test]
async fn failed_manual_upload_then_partial_accept_still_uploads_whole_device() {
    let cloud = LocalCloud::start().await;
    let tok = "tok-manual";
    cloud.seed_package(tok, "51", "xmjd");

    let mut mac = RealDevice::new(Platform::MacOs, &cloud.base_url, 1, tok);
    let mut phone = RealDevice::new(Platform::Android, &cloud.base_url, 1, tok);

    // Cloud has xmjd + theme=blank + color_scheme=dark.
    mac.install_package_local("xmjd", "1.0.0", Some("51"));
    mac.theme_id = Some("keytao.blank".into());
    mac.color_scheme = "dark".into();
    mac.persist_local_change();
    mac.manual_upload().await.unwrap();

    // Phone refuses (keeps [keytao], theme=peach, dark).
    phone.theme_id = Some("keytao.peach".into());
    phone.color_scheme = "dark".into();
    assert!(phone.open().await.unwrap());
    phone.refuse().await.unwrap();
    assert!(!phone.core.state().installed_packages.contains_key("xmjd"));

    // Phone taps 「上传配置」 -> fails 500! (base=None, seen=Some, dirty=true)
    cloud.state.lock().unwrap().faults.fail_next_put_500 = true;
    assert!(phone.manual_upload().await.is_err());
    let disk = AppState::load(&phone.env.data_dir).unwrap();
    assert!(disk.last_local_profile.is_none());
    assert!(disk.last_cloud_profile.is_some());
    assert!(disk.scheme_profile_dirty);

    // Meanwhile Mac changes ONLY color_scheme=light and uploads.
    mac.color_scheme = "light".into();
    mac.persist_local_change();
    mac.auto_upload().await.unwrap();

    // Phone tries retry -> fetches partial offer {color_scheme: light} -> accepts it!
    // Base must stay None, so the subsequent retry upload sends the WHOLE phone (drops xmjd, pushes peach + light).
    assert!(!phone.auto_upload().await.unwrap());
    assert!(phone.pending_profile.is_some());
    phone.accept(false).await.unwrap();

    let cp = cloud.current_profile(tok).unwrap();
    let xmjd_in_cloud = cp["packages"]
        .as_array()
        .unwrap()
        .iter()
        .any(|p| p["scheme_key"] == "xmjd");
    assert!(!xmjd_in_cloud, "whole retry upload must remove uninstalled xmjd from cloud");
    assert_eq!(cp["settings"]["ime_ui"]["theme_id"], "keytao.peach");
    assert_eq!(cp["settings"]["ime_ui"]["color_scheme"], "light");
}

#[tokio::test]
async fn refused_or_local_package_as_active_scheme_returns_no_activate_prompt() {
    let cloud = LocalCloud::start().await;
    let tok = "tok-active";
    cloud.seed_package(tok, "61", "txjx");

    let mut mac = RealDevice::new(Platform::MacOs, &cloud.base_url, 1, tok);
    let mut phone = RealDevice::new(Platform::Android, &cloud.base_url, 1, tok);

    // 1. Phone refuses txjx; later Mac activates txjx + changes color_scheme=light.
    mac.install_package_local("txjx", "1.0.0", Some("61"));
    mac.color_scheme = "dark".into();
    mac.persist_local_change();
    mac.auto_upload().await.unwrap();

    assert!(phone.open().await.unwrap());
    phone.refuse().await.unwrap();
    assert!(!phone.core.state().installed_packages.contains_key("txjx"));

    mac.switch_active_scheme("txjx");
    mac.color_scheme = "light".into();
    mac.persist_local_change();
    mac.auto_upload().await.unwrap();

    phone.restart();
    assert!(phone.open().await.unwrap());
    let before_dialogs = phone.active_scheme_dialog_count;
    let res = phone.accept(false).await.unwrap();
    assert_eq!(res["active_scheme"], Value::Null, "uninstalled refused scheme must not be returned");
    assert_eq!(phone.active_scheme_dialog_count, before_dialogs, "no 「启用」 prompt");
    assert!(!phone.core.state().installed_packages.contains_key("txjx"));
    assert_eq!(phone.color_scheme, "light");

    // 2. Un-uploaded local-* package as active_scheme -> skipped, no 「启用」 prompt.
    mac.install_package_local("local-custom", "1.0.0", None);
    mac.switch_active_scheme("local-custom");
    mac.color_scheme = "auto".into();
    mac.persist_local_change();
    mac.auto_upload().await.unwrap();

    phone.restart();
    assert!(phone.open().await.unwrap());
    let res2 = phone.accept(false).await.unwrap();
    assert_eq!(res2["active_scheme"], Value::Null, "skipped local-* scheme must not be returned");
    assert_eq!(phone.active_scheme_dialog_count, before_dialogs);
}
