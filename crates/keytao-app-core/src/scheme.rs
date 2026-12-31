use crate::{
    Core, CoreError,
    http_client::{ClientProfile, cached_client},
    scheme_types::*,
};
use std::path::PathBuf;

pub fn build_client(core: &Core) -> Result<reqwest::Client, String> {
    build_client_with_redirects(core, true)
}

pub(crate) fn build_client_with_redirects(
    core: &Core,
    follow_redirects: bool,
) -> Result<reqwest::Client, String> {
    let version = &core.env().app_version;
    let profile = ClientProfile::App {
        version: version.clone(),
        follow_redirects,
    };
    cached_client(profile, || {
        let builder = reqwest::Client::builder()
            .user_agent(format!("keytao-app/{version}"))
            .connect_timeout(std::time::Duration::from_secs(8));
        // Loopback HTTP fixtures must bypass the host's system proxy.
        #[cfg(test)]
        let builder = builder.no_proxy();
        if follow_redirects {
            builder
        } else {
            builder.redirect(reqwest::redirect::Policy::none())
        }
    })
}

/// The published KeyTao release; without a connection, the one that was seen last.
pub async fn fetch_latest_release(core: &Core) -> Result<ReleaseInfo, CoreError> {
    let path = core.env().cache_dir.join("release_cache.json");
    let entry = match crate::cdn::scheme_entry("keytao").await {
        Ok(entry) => entry,
        Err(error) => {
            return std::fs::read(path)
                .ok()
                .and_then(|bytes| serde_json::from_slice(&bytes).ok())
                .ok_or(CoreError::Other(error));
        }
    };
    let release = ReleaseInfo {
        name: if entry.name.is_empty() {
            format!("KeyTao {}", entry.version)
        } else {
            entry.name
        },
        version: entry.version,
        published_at: entry.published_at.unwrap_or_default(),
        body: entry.body,
        download_url: entry.file.url,
    };
    if let Ok(bytes) = serde_json::to_vec(&release) {
        std::fs::create_dir_all(&core.env().cache_dir).ok();
        std::fs::write(path, bytes).ok();
    }
    Ok(release)
}

pub async fn api_error_message(response: reqwest::Response, fallback: &str) -> String {
    let status = response.status();
    let text = response.text().await.unwrap_or_default();
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(&text) {
        if let Some(error) = value.get("error").and_then(|v| v.as_str()) {
            return error.to_string();
        }
        if let Some(message) = value.get("message").and_then(|v| v.as_str()) {
            return message.to_string();
        }
    }
    let trimmed = text.trim();
    if trimmed.is_empty() {
        format!("{fallback}，HTTP {status}")
    } else {
        format!("{fallback}，HTTP {status}: {trimmed}")
    }
}

pub fn is_local_scheme_key(scheme: &str) -> bool {
    scheme.strip_prefix("local-").is_some_and(|slug| {
        !slug.is_empty()
            && slug.len() <= 100
            && !slug.starts_with('-')
            && !slug.ends_with('-')
            && slug
                .bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
    })
}

pub(crate) const BUILTIN_SCHEMES: &[&str] =
    &["keytao", "xmjd", "xmjd-feiding", "txjx", "keydo", "snow_jiandao"];

pub fn validate_scheme_key(scheme: &str) -> Result<&str, String> {
    if !keytao_theme::source::has_windows_reserved_segment(scheme)
        && (BUILTIN_SCHEMES.contains(&scheme) || is_local_scheme_key(scheme))
    {
        Ok(scheme)
    } else {
        Err("不支持的方案".into())
    }
}

pub async fn fetch_scheme_release(scheme: &str) -> Result<SchemeReleaseInfo, CoreError> {
    let scheme = validate_scheme_key(scheme.trim()).map_err(CoreError::Other)?;
    if is_local_scheme_key(scheme) {
        return Err(CoreError::Other("本地方案请重新导入".into()));
    }
    let entry = crate::cdn::scheme_entry(scheme).await.map_err(CoreError::Other)?;
    Ok(SchemeReleaseInfo {
        scheme: scheme.into(),
        label: scheme.into(),
        name: if entry.name.is_empty() {
            entry.version.clone()
        } else {
            entry.name
        },
        version: entry.version,
        published_at: entry.published_at,
        download_url: entry.file.url,
        asset_name: entry.asset_name,
    })
}

pub fn check_local_schema(core: &Core, dir: Option<PathBuf>) -> Result<LocalSchemaInfo, CoreError> {
    let Some(dir) = dir else {
        return Ok(LocalSchemaInfo {
            installed: false,
            deployed: false,
            build_available: false,
            version: None,
            schemas: vec![],
            deploy_warning: None,
        });
    };

    let shared = crate::deploy::deploy_shared_data_dir(core, &dir);
    let state = keytao_core::schema_install_state_with_shared(&dir, &shared);
    let build_available = state.deployed
        || keytao_core::isolated_ime_schema_state(&dir, &shared)
            .is_some_and(|build| build.deployed);
    let installed = state.installed
        || !core.lock_state().installed_packages.is_empty()
        || crate::addon_store::IDS.iter().any(|id| {
                    crate::package_store::PackageStore::new(core)
                        .checked_addon_path(id)
                        .is_ok_and(|path| path.is_dir())
                });
    let version = state
        .installed
        .then(|| {
            keytao_core::RuntimeDirs::resolve(&dir, &shared).ok()
                .and_then(|dirs| std::fs::read_to_string(dirs.user_data_dir.join("version.txt"))
                    .or_else(|_| std::fs::read_to_string(dirs.shared_data_dir.join("version.txt"))).ok())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        })
        .flatten();

    Ok(LocalSchemaInfo {
        installed,
        deployed: state.deployed,
        build_available,
        version,
        schemas: state.schemas,
        deploy_warning: keytao_core::deployment_warning_with_shared(&dir, &shared),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    struct NullSink;
    impl crate::EventSink for NullSink {
        fn emit(&self, _: crate::CoreEvent) {}
    }

    #[tokio::test]
    async fn shared_clients_reuse_one_tcp_connection_across_cores() {
        use tokio::{
            io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
            net::TcpListener,
        };

        let dir = tempfile::tempdir().unwrap();
        let mut env = crate::AppEnv {
            data_dir: dir.path().join("first"),
            cache_dir: dir.path().join("cache"),
            resource_dir: dir.path().join("resources"),
            app_version: "keep-alive-test".into(),
            platform: crate::Platform::MacOs,
        };
        let first = Core::new(env.clone(), std::sync::Arc::new(NullSink)).unwrap();
        env.data_dir = dir.path().join("second");
        let second = Core::new(env, std::sync::Arc::new(NullSink)).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let serve = async {
            let (socket, _) = listener.accept().await.unwrap();
            let mut socket = BufReader::new(socket);
            let mut line = String::new();
            for request in ["GET /first HTTP/1.1\r\n", "GET /second HTTP/1.1\r\n"] {
                line.clear();
                socket.read_line(&mut line).await.unwrap();
                assert_eq!(line, request);
                loop {
                    line.clear();
                    assert_ne!(socket.read_line(&mut line).await.unwrap(), 0);
                    if line == "\r\n" {
                        break;
                    }
                }
                socket
                    .get_mut()
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
                    .await
                    .unwrap();
            }
        };
        let request = async {
            for (core, path) in [(&first, "first"), (&second, "second")] {
                let body = build_client(core)
                    .unwrap()
                    .get(format!("http://{address}/{path}"))
                    .send()
                    .await
                    .unwrap()
                    .text()
                    .await
                    .unwrap();
                assert_eq!(body, "ok");
            }
        };
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            tokio::join!(serve, request);
        })
        .await
        .expect("both requests must complete over the one accepted connection");
    }

    #[tokio::test]
    async fn stale_release_cache_survives_request_setup_failure() {
        let dir = tempfile::tempdir().unwrap();
        let core = Core::new(
            crate::AppEnv {
                data_dir: dir.path().join("state"),
                cache_dir: dir.path().to_owned(),
                resource_dir: dir.path().join("resources"),
                app_version: "invalid\nuser-agent".into(),
                platform: crate::Platform::MacOs,
            },
            std::sync::Arc::new(NullSink),
        )
        .unwrap();
        assert!(build_client(&core).is_err());
        let release = serde_json::json!({
            "version": "v1", "name": "release", "published_at": "date", "body": "notes",
            "download_url": "https://dl.keytao.rea.ink/keytao.zip",
        });
        let path = dir.path().join("release_cache.json");
        let bytes = serde_json::to_vec(&release).unwrap();
        std::fs::write(&path, &bytes).unwrap();
        let actual = fetch_latest_release(&core).await.unwrap();
        assert_eq!(serde_json::to_value(actual).unwrap(), release);
        assert_eq!(std::fs::read(&path).unwrap(), bytes);

        // The cache of App 3.0.4 holds upstream addresses; it is not used.
        let old = serde_json::json!({"cached_at": 0, "release": {"version": "v1", "github": null}});
        std::fs::write(&path, serde_json::to_vec(&old).unwrap()).unwrap();
        assert!(fetch_latest_release(&core).await.is_err());
    }

    #[tokio::test]
    async fn scheme_release_rejects_unknown_without_network() {
        for scheme in ["../keytao", "foo"] {
            assert!(matches!(
                fetch_scheme_release(scheme).await,
                Err(CoreError::Other(message)) if message == "不支持的方案"
            ));
        }
    }
}
