use crate::{account::API_BASE, state::STATE_FILE};
use keytao_core::{
    InputMetricsDelta, PredictionCancel, PredictionItem, PredictionProvider, PredictionRequest,
    rt_log, runtime_log::Level,
};
use reqwest::{Client, StatusCode, header::HeaderMap, redirect::Policy};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, OnceLock, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant, SystemTime},
};
use tokio::{
    runtime::{Builder, Runtime},
    sync::Notify,
};

const REQUEST_TIMEOUT: Duration = Duration::from_secs(5);
const CLAIM_TIMEOUT: Duration = Duration::from_secs(3);
const METRICS_TIMEOUT: Duration = Duration::from_secs(4);
const METRICS_FLUSH_EVENT_THRESHOLD: u64 = 15;
const METRICS_FLUSH_INTERVAL: Duration = Duration::from_secs(20);
const METRICS_AI_ACCEPT_INTERVAL: Duration = Duration::from_secs(5);
const METRICS_MAX_BUFFERED_VALUE: u64 = 5_000;
const DEADLINE_MS: u32 = 4500;
const PREDICT_PROTOCOL_HEADER: &str = "X-KeyTao-Predict-Protocol";
const PREDICT_PROTOCOL_VERSION: &str = "2";
const PREDICT_DEADLINE_HEADER: &str = "X-KeyTao-Predict-Deadline-Ms";
const CLIENT_VERSION_HEADER: &str = "X-KeyTao-Client-Version";
const CLIENT_VERSION: &str = env!("CARGO_PKG_VERSION");

thread_local! {
    // Keep reqwest's runtime on the prediction worker, off the key path.
    static PREDICTION_RUNTIME: Option<Runtime> = Builder::new_current_thread().enable_all().build().ok();
}

struct MetricsState {
    delta: InputMetricsDelta,
    last_flush: Instant,
    flushing: bool,
}

impl Default for MetricsState {
    fn default() -> Self {
        Self {
            delta: InputMetricsDelta::default(),
            last_flush: Instant::now() - METRICS_FLUSH_INTERVAL,
            flushing: false,
        }
    }
}

fn clamp_delta(mut delta: InputMetricsDelta) -> InputMetricsDelta {
    delta.word_commits = delta.word_commits.min(METRICS_MAX_BUFFERED_VALUE);
    delta.space_word_commits = delta.space_word_commits.min(METRICS_MAX_BUFFERED_VALUE);
    delta.tab_word_commits = delta.tab_word_commits.min(METRICS_MAX_BUFFERED_VALUE);
    delta.ai_shown_count = delta.ai_shown_count.min(METRICS_MAX_BUFFERED_VALUE);
    delta.ai_accepted_count = delta.ai_accepted_count.min(METRICS_MAX_BUFFERED_VALUE);
    delta.ai_accepted_tab_count = delta.ai_accepted_tab_count.min(METRICS_MAX_BUFFERED_VALUE);
    delta.ai_accepted_space_count = delta.ai_accepted_space_count.min(METRICS_MAX_BUFFERED_VALUE);
    delta.ai_accepted_other_count = delta.ai_accepted_other_count.min(METRICS_MAX_BUFFERED_VALUE);
    delta.ai_correction_shown_count = delta
        .ai_correction_shown_count
        .min(METRICS_MAX_BUFFERED_VALUE);
    delta.ai_correction_accepted_count = delta
        .ai_correction_accepted_count
        .min(METRICS_MAX_BUFFERED_VALUE);
    delta
}

pub struct HttpPredictionProvider {
    endpoint: String,
    metrics_endpoint: String,
    state_file: PathBuf,
    cached_token: Mutex<Option<(SystemTime, Option<String>)>>,
    client: OnceLock<Option<Client>>,
    metrics: Arc<Mutex<MetricsState>>,
    habits_unsupported: AtomicBool,
}

impl HttpPredictionProvider {
    pub fn for_desktop() -> Option<Self> {
        let data_dir = dirs::data_local_dir()?.join("ink.rea.keytao-app");
        Some(Self::for_data_dir(data_dir))
    }

    pub fn for_macos() -> Option<Self> {
        Self::for_desktop()
    }

    pub fn for_data_dir(data_dir: PathBuf) -> Self {
        Self::new(API_BASE, data_dir.join(STATE_FILE))
    }

    fn new(api_base: &str, state_file: PathBuf) -> Self {
        Self {
            endpoint: format!("{api_base}/api/ai/predict"),
            metrics_endpoint: format!("{api_base}/api/ai/metrics"),
            state_file,
            cached_token: Mutex::default(),
            client: OnceLock::new(),
            metrics: Arc::new(Mutex::new(MetricsState::default())),
            habits_unsupported: AtomicBool::new(false),
        }
    }

    fn auth_token(&self) -> Option<String> {
        load_token(&self.state_file, &self.cached_token)
    }

    async fn request(
        &self,
        body: RequestBody<'_>,
        token: &str,
        cancel: &PredictionCancel,
    ) -> Vec<PredictionItem> {
        let client = self
            .client
            .get_or_init(|| http_client(&self.endpoint, REQUEST_TIMEOUT));
        let Some(client) = client else {
            return Vec::new();
        };

        let started = Instant::now();
        let sent_habits = !body.habits.is_empty();
        let mut claim_status: Option<u16> = None;
        let mut claim_ms: Option<f64> = None;
        let (status, timings, items) = match client
            .post(&self.endpoint)
            .bearer_auth(token)
            .header(PREDICT_PROTOCOL_HEADER, PREDICT_PROTOCOL_VERSION)
            .header(PREDICT_DEADLINE_HEADER, DEADLINE_MS.to_string())
            .header(CLIENT_VERSION_HEADER, CLIENT_VERSION)
            .json(&body)
            .send()
            .await
        {
            Ok(response) => {
                let status = response.status();
                let timings =
                    ["auth", "model", "total"].map(|name| server_timing(response.headers(), name));
                let items = if status == StatusCode::OK {
                    match response.json::<PrepareResponse>().await {
                        Ok(prepared) if prepared.ready == Some(true) => {
                            if let Some(claim_token) = prepared
                                .claim_token
                                .filter(|value| !value.trim().is_empty())
                                .filter(|_| !cancel.is_cancelled())
                            {
                                let claim_started = Instant::now();
                                let claim_res = client
                                    .post(&self.endpoint)
                                    .timeout(CLAIM_TIMEOUT)
                                    .bearer_auth(token)
                                    .header(PREDICT_PROTOCOL_HEADER, PREDICT_PROTOCOL_VERSION)
                                    .header(CLIENT_VERSION_HEADER, CLIENT_VERSION)
                                    .json(&ClaimRequest {
                                        claim_token: &claim_token,
                                    })
                                    .send()
                                    .await;
                                claim_ms = Some(claim_started.elapsed().as_secs_f64() * 1000.0);
                                match claim_res {
                                    Ok(claim_response) => {
                                        let code = claim_response.status();
                                        claim_status = Some(code.as_u16());
                                        if code == StatusCode::OK {
                                            claim_response.json::<ResponseBody>().await.map_or_else(
                                                |_| Vec::new(),
                                                |body| extract_known_items(body.items),
                                            )
                                        } else {
                                            Vec::new()
                                        }
                                    }
                                    Err(_) => Vec::new(),
                                }
                            } else {
                                Vec::new()
                            }
                        }
                        Ok(prepared) if prepared.ready == Some(false) => Vec::new(),
                        Ok(legacy) => extract_known_items(legacy.items),
                        Err(_) => Vec::new(),
                    }
                } else {
                    if status == StatusCode::BAD_REQUEST && sent_habits {
                        let mut response = response;
                        let mut body = Vec::new();
                        while body.len() < 4096 {
                            match response.chunk().await {
                                Ok(Some(chunk)) => {
                                    let take = chunk.len().min(4096 - body.len());
                                    body.extend_from_slice(&chunk[..take]);
                                }
                                _ => break,
                            }
                        }
                        if response_body_mentions_habits(&body) {
                            self.habits_unsupported.store(true, Ordering::Release);
                        }
                    }
                    Vec::new()
                };
                (Some(status.as_u16()), timings, items)
            }
            Err(_) => (None, [None; 3], Vec::new()),
        };
        rt_log!(
            Level::Info,
            "prediction",
            "http",
            dur_ms = started.elapsed().as_secs_f64() * 1000.0,
            status = status,
            claim_status = claim_status,
            claim_ms = claim_ms,
            item_count = items.len(),
            auth_ms = timings[0],
            model_ms = timings[1],
            total_ms = timings[2],
        );
        items
    }
}

fn response_body_mentions_habits(body: &[u8]) -> bool {
    let text = String::from_utf8_lossy(body).to_ascii_lowercase();
    let bytes = text.as_bytes();
    let needle = "habits";
    let mut i = 0usize;
    while let Some(pos) = text[i..].find(needle) {
        let start = i + pos;
        let end = start + needle.len();
        let before_ok = start == 0 || !bytes[start - 1].is_ascii_alphanumeric();
        let after_ok = end == bytes.len() || !bytes[end].is_ascii_alphanumeric();
        if before_ok && after_ok {
            return true;
        }
        i = start + 1;
    }
    false
}

fn extract_known_items(items: Vec<ResponseItem>) -> Vec<PredictionItem> {
    items
        .into_iter()
        .filter_map(|item| match item {
            ResponseItem::Known(item) => Some(item),
            ResponseItem::Unknown(_) => None,
        })
        .collect()
}

fn load_token(
    state_file: &Path,
    cached_token: &Mutex<Option<(SystemTime, Option<String>)>>,
) -> Option<String> {
    #[derive(Deserialize)]
    struct AuthState {
        auth_token: Option<String>,
    }

    let mut cached = cached_token.lock().unwrap_or_else(PoisonError::into_inner);
    let modified = fs::metadata(state_file)
        .ok()
        .filter(|metadata| metadata.is_file())
        .and_then(|metadata| metadata.modified().ok());
    let Some(modified) = modified else {
        *cached = None;
        return None;
    };
    if !cached.as_ref().is_some_and(|(mtime, _)| *mtime == modified) {
        *cached = fs::read(state_file)
            .ok()
            .and_then(|bytes| serde_json::from_slice::<AuthState>(&bytes).ok())
            .map(|state| {
                (
                    modified,
                    state.auth_token.filter(|token| !token.trim().is_empty()),
                )
            });
    }
    cached.as_ref()?.1.clone()
}

fn http_client(endpoint: &str, timeout: Duration) -> Option<Client> {
    let builder = Client::builder()
        .connect_timeout(timeout)
        .timeout(timeout)
        .redirect(Policy::none());
    let builder = if endpoint.starts_with("http://") {
        builder.no_proxy()
    } else {
        builder
    };
    builder.build().ok()
}

impl PredictionProvider for HttpPredictionProvider {
    fn can_predict(&self) -> bool {
        self.auth_token().is_some()
    }

    fn record_metrics(&self, delta: InputMetricsDelta) {
        if delta.is_empty() {
            return;
        }
        let batch = {
            let mut state = self.metrics.lock().unwrap_or_else(PoisonError::into_inner);
            state.delta.add_assign(delta);
            state.delta = clamp_delta(state.delta);
            let elapsed = state.last_flush.elapsed();
            let should_flush = !state.flushing
                && (state.delta.total_events() >= METRICS_FLUSH_EVENT_THRESHOLD
                    || (state.delta.ai_accepted_count > 0
                        && elapsed >= METRICS_AI_ACCEPT_INTERVAL)
                    || elapsed >= METRICS_FLUSH_INTERVAL);
            if !should_flush {
                return;
            }
            let Some(token) = self.auth_token() else {
                return;
            };
            state.flushing = true;
            state.last_flush = Instant::now();
            (std::mem::take(&mut state.delta), token)
        };
        let (batch_delta, token) = batch;
        let endpoint = self.metrics_endpoint.clone();
        let metrics = Arc::clone(&self.metrics);
        let spawned = std::thread::Builder::new()
            .name("keytao-ai-metrics".into())
            .spawn(move || {
                let sent = post_metrics_batch(&endpoint, &token, &batch_delta);
                let mut state = metrics.lock().unwrap_or_else(PoisonError::into_inner);
                if !sent {
                    state.delta.add_assign(batch_delta);
                    state.delta = clamp_delta(state.delta);
                }
                state.flushing = false;
            });
        if spawned.is_err() {
            let mut state = self.metrics.lock().unwrap_or_else(PoisonError::into_inner);
            state.delta.add_assign(batch_delta);
            state.delta = clamp_delta(state.delta);
            state.flushing = false;
        }
    }

    fn predict(&self, request: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
        self.predict_cancellable(request, &PredictionCancel::new())
    }

    fn predict_cancellable(
        &self,
        request: &PredictionRequest,
        cancel: &PredictionCancel,
    ) -> Result<Vec<PredictionItem>, String> {
        if cancel.is_cancelled() {
            return Ok(Vec::new());
        }
        let include_habits = !self.habits_unsupported.load(Ordering::Acquire);
        let Some(body) = RequestBody::new(request, include_habits) else {
            return Ok(Vec::new());
        };
        let Some(token) = self.auth_token() else {
            return Ok(Vec::new());
        };
        let notify = Arc::new(Notify::new());
        cancel.on_cancel({
            let notify = Arc::clone(&notify);
            move || notify.notify_one()
        });
        let items = PREDICTION_RUNTIME.with(|runtime| {
            runtime.as_ref().map_or_else(Vec::new, |runtime| {
                runtime.block_on(async {
                    if cancel.is_cancelled() {
                        return Vec::new();
                    }
                    let started = Instant::now();
                    tokio::select! {
                        biased;
                        _ = notify.notified() => {
                            rt_log!(
                                Level::Info,
                                "prediction",
                                "http_cancelled",
                                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                            );
                            Vec::new()
                        }
                        items = self.request(body, &token, cancel) => items,
                    }
                })
            })
        });
        Ok(items)
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(tag = "mode", rename_all = "lowercase")]
pub enum AiTransformRequest {
    Polish {
        text: String,
        #[serde(default = "natural_style")]
        style: String,
    },
    Translate {
        text: String,
        #[serde(rename = "targetLang", default = "english_target")]
        target_lang: String,
    },
}

fn sanitize_transform_text(text: &str) -> String {
    text.chars()
        .filter_map(|ch| match ch {
            '\u{200B}' | '\u{200E}' | '\u{200F}' | '\u{2060}' | '\u{FEFF}' | '\u{00AD}'
            | '\u{FFFC}' => None,
            '\u{2028}' | '\u{2029}' => Some('\n'),
            other => Some(other),
        })
        .collect()
}

fn natural_style() -> String {
    "natural".into()
}

fn english_target() -> String {
    "en".into()
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AiTransformResponse {
    pub result: String,
    pub mode: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detected_lang: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target_lang: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub style: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AiTransformError {
    ok: bool,
    error: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    reset_at: Option<String>,
}

impl From<String> for AiTransformError {
    fn from(error: String) -> Self {
        Self {
            ok: false,
            error,
            code: None,
            reset_at: None,
        }
    }
}

impl From<&str> for AiTransformError {
    fn from(error: &str) -> Self {
        error.to_owned().into()
    }
}

impl AiTransformError {
    fn auth(error: &str) -> Self {
        Self {
            code: Some("AUTH_REQUIRED".into()),
            ..error.into()
        }
    }

    async fn from_response(response: reqwest::Response) -> Self {
        let status = response.status();
        let mut failure: Self = match status {
            StatusCode::UNAUTHORIZED => return Self::auth("登录已过期，请重新登录 KeyTao App。"),
            StatusCode::FORBIDDEN => "当前账号没有权限使用 AI 服务。".into(),
            StatusCode::UNPROCESSABLE_ENTITY => "无法处理这段文本，请检查文本和选项。".into(),
            StatusCode::TOO_MANY_REQUESTS => "请求过于频繁，请稍后重试。".into(),
            StatusCode::UPGRADE_REQUIRED => {
                "当前客户端版本过旧，请升级至最新版 KeyTao App 后继续使用 AI 功能。".into()
            }
            status if status.is_server_error() => "AI 服务暂时不可用，请稍后重试。".into(),
            _ => "AI 请求失败，请检查文本后重试。".into(),
        };
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct ServerError {
            error: Option<String>,
            code: Option<String>,
            reset_at: Option<String>,
        }
        if let Ok(body) = response.json::<ServerError>().await {
            failure.code = body.code.filter(|code| {
                matches!(
                    code.as_str(),
                    "AUTH_REQUIRED"
                        | "UPGRADE_REQUIRED"
                        | "TRIAL_AVAILABLE"
                        | "TRIAL_EXHAUSTED"
                        | "TRIAL_EXPIRED"
                        | "SUBSCRIPTION_REQUIRED"
                        | "DAILY_QUOTA_EXCEEDED"
                        | "MONTHLY_QUOTA_EXCEEDED"
                )
            });
            if status == StatusCode::UPGRADE_REQUIRED && failure.code.is_none() {
                failure.code = Some("UPGRADE_REQUIRED".into());
            }
            if failure.code.is_some() || status == StatusCode::BAD_REQUEST {
                failure.reset_at = body.reset_at;
                if let Some(message) = body.error.filter(|message| !message.trim().is_empty()) {
                    failure.error = message;
                }
            }
        }
        failure
    }
}

pub struct HttpAiTransformClient {
    endpoint: String,
    state_file: PathBuf,
    cached_token: Mutex<Option<(SystemTime, Option<String>)>>,
}

impl HttpAiTransformClient {
    pub fn for_desktop() -> Option<Self> {
        let data_dir = dirs::data_local_dir()?.join("ink.rea.keytao-app");
        Some(Self::for_data_dir(data_dir))
    }

    pub fn for_macos() -> Option<Self> {
        Self::for_desktop()
    }

    pub fn for_data_dir(data_dir: PathBuf) -> Self {
        Self::new(API_BASE, data_dir.join(STATE_FILE))
    }

    fn new(api_base: &str, state_file: PathBuf) -> Self {
        Self {
            endpoint: format!("{api_base}/api/ai/transform"),
            state_file,
            cached_token: Mutex::default(),
        }
    }

    pub fn transform(
        &self,
        req: &AiTransformRequest,
    ) -> Result<AiTransformResponse, AiTransformError> {
        let sanitized = match req {
            AiTransformRequest::Polish { text, style } => AiTransformRequest::Polish {
                text: sanitize_transform_text(text),
                style: style.clone(),
            },
            AiTransformRequest::Translate { text, target_lang } => AiTransformRequest::Translate {
                text: sanitize_transform_text(text),
                target_lang: target_lang.clone(),
            },
        };
        let text = match &sanitized {
            AiTransformRequest::Polish { text, .. }
            | AiTransformRequest::Translate { text, .. } => text,
        };
        if text.trim().is_empty() || text.chars().nth(500).is_some() {
            return Err("请输入 1–500 个字符。".into());
        }
        let token = load_token(&self.state_file, &self.cached_token)
            .ok_or_else(|| AiTransformError::auth("请先登录 KeyTao App。"))?;
        // The caller may use a different thread-local runtime for each transform.
        let client =
            http_client(&self.endpoint, Duration::from_secs(12)).ok_or("无法连接 AI 服务。")?;
        PREDICTION_RUNTIME.with(|runtime| {
            runtime
                .as_ref()
                .ok_or("无法启动 AI 请求。")?
                .block_on(async {
                    let response = client
                        .post(&self.endpoint)
                        .bearer_auth(token)
                        .header(CLIENT_VERSION_HEADER, CLIENT_VERSION)
                        .json(&sanitized)
                        .send()
                        .await
                        .map_err(transform_network_error)?;
                    if response.status() == StatusCode::OK {
                        Ok(response.json().await.map_err(transform_network_error)?)
                    } else {
                        Err(AiTransformError::from_response(response).await)
                    }
                })
        })
    }
}

fn transform_network_error(error: reqwest::Error) -> String {
    if error.is_timeout() {
        "AI 请求超时，请重试。".into()
    } else if error.is_decode() {
        "AI 服务返回了无法读取的结果。".into()
    } else {
        "无法连接 AI 服务，请检查网络后重试。".into()
    }
}

pub fn ai_transform_json(client: Option<&HttpAiTransformClient>, request: Option<&str>) -> String {
    let result = (|| {
        let req = request
            .and_then(|value| serde_json::from_str(value).ok())
            .ok_or("无法读取 AI 请求。")?;
        client
            .ok_or("无法找到 KeyTao App 登录状态。")?
            .transform(&req)
    })();
    match result {
        Ok(data) => serde_json::json!({"ok": true, "data": data}).to_string(),
        Err(error) => serde_json::json!(error).to_string(),
    }
}

#[derive(Serialize)]
struct RequestBody<'a> {
    context: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    composing: Option<ComposingBody<'a>>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    habits: Vec<&'a str>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ClaimRequest<'a> {
    claim_token: &'a str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ComposingBody<'a> {
    input: &'a str,
    candidates: Vec<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    preedit: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    selected_prefix: Option<&'a str>,
}

impl<'a> RequestBody<'a> {
    fn new(request: &'a PredictionRequest, include_habits: bool) -> Option<Self> {
        let context = request.context.trim();
        let offset = context.char_indices().rev().nth(63).map_or(0, |(i, _)| i);
        let context = context[offset..].trim_start();
        if context.chars().any(char::is_control) {
            return None;
        }
        let composing = if let Some(snapshot) = &request.composing {
            let input = snapshot.input.trim();
            if input.is_empty()
                || input.len() > 64
                || !input.bytes().all(|byte| (b' '..=b'~').contains(&byte))
            {
                return None;
            }
            let candidates: Vec<_> = snapshot
                .candidates
                .iter()
                .map(String::as_str)
                .filter(|text| {
                    !text.trim().is_empty()
                        && text.chars().nth(32).is_none()
                        && !text.chars().any(char::is_control)
                })
                .take(5)
                .collect();
            if candidates.is_empty() {
                return None;
            }
            let preedit = snapshot
                .preedit
                .as_deref()
                .map(str::trim)
                .filter(|text| {
                    !text.is_empty()
                        && text.chars().nth(64).is_none()
                        && !text.chars().any(char::is_control)
                });
            let selected_prefix = snapshot
                .selected_prefix
                .as_deref()
                .map(str::trim)
                .filter(|text| {
                    !text.is_empty()
                        && text.chars().nth(48).is_none()
                        && !text.chars().any(char::is_control)
                });
            Some(ComposingBody {
                input,
                candidates,
                preedit,
                selected_prefix,
            })
        } else {
            if context.is_empty() {
                return None;
            }
            None
        };
        let habits = if include_habits && composing.is_none() {
            request
                .habits
                .iter()
                .map(String::as_str)
                .filter(|text| {
                    !text.trim().is_empty()
                        && text.chars().nth(16).is_none()
                        && !text.chars().any(char::is_control)
                })
                .take(5)
                .collect()
        } else {
            Vec::new()
        };
        Some(Self {
            context,
            composing,
            habits,
        })
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PrepareResponse {
    #[serde(default)]
    ready: Option<bool>,
    #[serde(default)]
    claim_token: Option<String>,
    #[serde(default)]
    items: Vec<ResponseItem>,
}

#[derive(Deserialize)]
struct ResponseBody {
    items: Vec<ResponseItem>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum ResponseItem {
    Known(PredictionItem),
    Unknown(serde::de::IgnoredAny),
}

fn server_timing(headers: &HeaderMap, name: &str) -> Option<f64> {
    headers
        .get_all("server-timing")
        .iter()
        .filter_map(|header| header.to_str().ok())
        .flat_map(|header| header.split(','))
        .find_map(|part| {
            let (metric, params) = part.split_once(';')?;
            if metric.trim() != name {
                return None;
            }
            params.split(';').find_map(|param| {
                let (key, duration) = param.split_once('=')?;
                (key.trim() == "dur").then_some(())?;
                duration
                    .trim()
                    .parse::<f64>()
                    .ok()
                    .filter(|ms| ms.is_finite() && *ms >= 0.0)
            })
        })
}

fn post_metrics_batch(endpoint: &str, token: &str, delta: &InputMetricsDelta) -> bool {
    let Some(client) = http_client(endpoint, METRICS_TIMEOUT) else {
        return false;
    };
    let Ok(runtime) = Builder::new_current_thread().enable_all().build() else {
        return false;
    };
    runtime.block_on(async {
        match client
            .post(endpoint)
            .bearer_auth(token)
            .header(CLIENT_VERSION_HEADER, CLIENT_VERSION)
            .json(delta)
            .send()
            .await
        {
            Ok(response) => response.status().is_success(),
            Err(_) => false,
        }
    })
}

#[cfg(test)]
#[path = "prediction_tests.rs"]
mod tests;
