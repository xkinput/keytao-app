use crate::{
    api::{core::theme_library_host, types::KeyboardImportPreviewDto},
    runtime,
};
use keytao_app_core::{
    market::{
        self, InstalledMarketItem, MarketAuthor, MarketError, MarketErrorCode, MarketInstallResult,
        MarketItem, MarketItemStats, MarketItemStatus, MarketKind, MarketListPage,
        MarketLoadedItem, MarketLoadedKeyboard, MarketLoadedPictures, MarketLoadedScheme,
        MarketLoadedTheme, MarketMark, MarketMineResult, MarketPicture, MarketReportReason,
        MarketSchemeSharePreview, MarketShareCandidate, MarketSharePreview, MarketSort,
    },
    scheme_info::{MarketSchemeSummary, SchemeFileInfo, SchemeInfo, SchemeSchemaInfo},
};
use std::{collections::HashMap, fmt};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MarketKindDto {
    Theme,
    Scheme,
    Keyboard,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MarketSortDto {
    Downloads,
    Newest,
    Likes,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MarketItemStatusDto {
    Published,
    Hidden,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MarketReportReasonDto {
    Infringement,
    Sexual,
    Violence,
    Spam,
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MarketErrorCodeDto {
    Unauthorized,
    Forbidden,
    NotFound,
    Invalid,
    TextRejected,
    TooLarge,
    LimitReached,
    RateLimited,
    Unavailable,
    Offline,
    NeedsAppUpdate,
    NotDownloaded,
    OwnItem,
    PictureMissing,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketErrorDto {
    pub code: MarketErrorCodeDto,
    pub message: String,
    pub retry_after_secs: Option<u32>,
}

impl fmt::Display for MarketErrorDto {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for MarketErrorDto {}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketAuthorDto {
    pub id: String,
    pub name: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketSchemeSummaryDto {
    pub version: Option<String>,
    pub author: Option<String>,
    pub schema_count: u32,
    pub entry_count: u64,
    pub has_scripts: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketSchemeSchemaInfoDto {
    pub id: String,
    pub name: String,
    pub version: Option<String>,
    pub authors: Vec<String>,
    pub description: Option<String>,
    pub switches: Vec<Vec<String>>,
    pub page_size: Option<u32>,
    pub reverse_lookup: Vec<String>,
    pub dependencies: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketSchemeFileInfoDto {
    pub name: String,
    pub size: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketSchemeInfoDto {
    pub version: u32,
    pub schemas: Vec<MarketSchemeSchemaInfoDto>,
    pub entry_count: u64,
    pub has_scripts: bool,
    pub files: Vec<MarketSchemeFileInfoDto>,
    pub file_count: u32,
    pub total_bytes: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketShareCandidateDto {
    pub scheme_key: String,
    pub display_name: String,
    pub version: Option<String>,
    pub package_source: String,
    pub default_source: Option<String>,
}

#[flutter_rust_bridge::frb]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketSchemeSharePreviewDto {
    pub scheme_key: String,
    pub default_name: String,
    pub default_source: Option<String>,
    pub info: MarketSchemeInfoDto,
    pub archive_bytes: u64,
    pub max_archive_bytes: u64,
    pub sha256: String,
    #[frb(default = "const []")]
    pub excluded_files: Vec<String>,
    #[frb(default = 0)]
    pub excluded_count: u32,
}

#[flutter_rust_bridge::frb]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketPictureDto {
    pub id: String,
    pub url: Option<String>,
    pub preview_url: Option<String>,
    pub bytes: u64,
    #[frb(default = 0)]
    pub width: u32,
    #[frb(default = 0)]
    pub height: u32,
}

#[flutter_rust_bridge::frb]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketItemDto {
    pub id: String,
    pub kind: MarketKindDto,
    pub name: String,
    pub description: String,
    pub author: MarketAuthorDto,
    pub format_version: u32,
    pub content_hash: String,
    pub content_bytes: u64,
    pub published_at: String,
    #[frb(default = 0)]
    pub download_count: u32,
    #[frb(default = 0)]
    pub like_count: u32,
    pub status: Option<MarketItemStatusDto>,
    pub note: Option<String>,
    pub file_url: Option<String>,
    pub source: Option<String>,
    pub scheme: Option<MarketSchemeSummaryDto>,
    #[frb(default = "const []")]
    pub pictures: Vec<MarketPictureDto>,
}

#[flutter_rust_bridge::frb]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketListPageDto {
    pub items: Vec<MarketItemDto>,
    pub next_cursor: Option<String>,
    #[frb(default = true)]
    pub stats_supported: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketItemStatsDto {
    pub download_count: u32,
    pub like_count: u32,
    pub liked: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketMarkDto {
    pub id: String,
    pub liked: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketMineResultDto {
    pub items: Vec<MarketItemDto>,
    pub limit: u32,
}

#[flutter_rust_bridge::frb]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketLoadedPicturesDto {
    pub dir: String,
    pub changed: bool,
}

#[flutter_rust_bridge::frb]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketLoadedItemDto {
    pub kind: MarketKindDto,
    pub content_hash: String,
    pub from_cache: bool,
    pub light_preview_json: Option<String>,
    pub dark_preview_json: Option<String>,
    pub keyboard_preview: Option<KeyboardImportPreviewDto>,
    pub scheme_info: Option<MarketSchemeInfoDto>,
    pub picture_cache_dir: Option<String>,
}

#[flutter_rust_bridge::frb]
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketSharePreviewDto {
    pub kind: MarketKindDto,
    pub local_id: String,
    pub default_name: String,
    pub removed_own_pictures: bool,
    #[frb(default = false)]
    pub has_own_pictures: bool,
    pub content_bytes: u64,
    pub max_bytes: u64,
    pub light_preview_json: Option<String>,
    pub dark_preview_json: Option<String>,
    pub keyboard_preview: Option<KeyboardImportPreviewDto>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarketInstallResultDto {
    pub item_id: String,
    pub kind: MarketKindDto,
    pub local_id: String,
    pub local_name: String,
    pub disposition: String,
    pub content_hash: String,
    pub warnings: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InstalledMarketItemDto {
    pub kind: MarketKindDto,
    pub local_id: String,
    pub content_hash: String,
}

fn runtime_err(message: String) -> MarketErrorDto {
    MarketErrorDto {
        code: MarketErrorCodeDto::Invalid,
        message,
        retry_after_secs: None,
    }
}

impl From<MarketKindDto> for MarketKind {
    fn from(value: MarketKindDto) -> Self {
        match value {
            MarketKindDto::Theme => Self::Theme,
            MarketKindDto::Scheme => Self::Scheme,
            MarketKindDto::Keyboard => Self::Keyboard,
        }
    }
}

impl From<MarketKind> for MarketKindDto {
    fn from(value: MarketKind) -> Self {
        match value {
            MarketKind::Theme => Self::Theme,
            MarketKind::Scheme => Self::Scheme,
            MarketKind::Keyboard => Self::Keyboard,
        }
    }
}

impl From<MarketSortDto> for MarketSort {
    fn from(value: MarketSortDto) -> Self {
        match value {
            MarketSortDto::Downloads => Self::Downloads,
            MarketSortDto::Newest => Self::Newest,
            MarketSortDto::Likes => Self::Likes,
        }
    }
}

impl From<MarketSort> for MarketSortDto {
    fn from(value: MarketSort) -> Self {
        match value {
            MarketSort::Downloads => Self::Downloads,
            MarketSort::Newest => Self::Newest,
            MarketSort::Likes => Self::Likes,
        }
    }
}

impl From<MarketItemStatusDto> for MarketItemStatus {
    fn from(value: MarketItemStatusDto) -> Self {
        match value {
            MarketItemStatusDto::Published => Self::Published,
            MarketItemStatusDto::Hidden => Self::Hidden,
        }
    }
}

impl From<MarketItemStatus> for MarketItemStatusDto {
    fn from(value: MarketItemStatus) -> Self {
        match value {
            MarketItemStatus::Published => Self::Published,
            MarketItemStatus::Hidden => Self::Hidden,
        }
    }
}

impl From<MarketReportReasonDto> for MarketReportReason {
    fn from(value: MarketReportReasonDto) -> Self {
        match value {
            MarketReportReasonDto::Infringement => Self::Infringement,
            MarketReportReasonDto::Sexual => Self::Sexual,
            MarketReportReasonDto::Violence => Self::Violence,
            MarketReportReasonDto::Spam => Self::Spam,
            MarketReportReasonDto::Other => Self::Other,
        }
    }
}

impl From<MarketErrorCode> for MarketErrorCodeDto {
    fn from(value: MarketErrorCode) -> Self {
        match value {
            MarketErrorCode::Unauthorized => Self::Unauthorized,
            MarketErrorCode::Forbidden => Self::Forbidden,
            MarketErrorCode::NotFound => Self::NotFound,
            MarketErrorCode::Invalid => Self::Invalid,
            MarketErrorCode::TextRejected => Self::TextRejected,
            MarketErrorCode::TooLarge => Self::TooLarge,
            MarketErrorCode::LimitReached => Self::LimitReached,
            MarketErrorCode::RateLimited => Self::RateLimited,
            MarketErrorCode::Unavailable => Self::Unavailable,
            MarketErrorCode::Offline => Self::Offline,
            MarketErrorCode::NeedsAppUpdate => Self::NeedsAppUpdate,
            MarketErrorCode::NotDownloaded => Self::NotDownloaded,
            MarketErrorCode::OwnItem => Self::OwnItem,
            MarketErrorCode::PictureMissing => Self::PictureMissing,
        }
    }
}

impl From<MarketError> for MarketErrorDto {
    fn from(value: MarketError) -> Self {
        Self {
            code: value.code.into(),
            message: value.message,
            retry_after_secs: value.retry_after_secs,
        }
    }
}

impl From<MarketAuthor> for MarketAuthorDto {
    fn from(value: MarketAuthor) -> Self {
        Self {
            id: value.id,
            name: value.name,
        }
    }
}

impl From<MarketAuthorDto> for MarketAuthor {
    fn from(value: MarketAuthorDto) -> Self {
        Self {
            id: value.id,
            name: value.name,
        }
    }
}

impl From<MarketSchemeSummary> for MarketSchemeSummaryDto {
    fn from(value: MarketSchemeSummary) -> Self {
        Self {
            version: value.version,
            author: value.author,
            schema_count: value.schema_count,
            entry_count: value.entry_count,
            has_scripts: value.has_scripts,
        }
    }
}

impl From<MarketSchemeSummaryDto> for MarketSchemeSummary {
    fn from(value: MarketSchemeSummaryDto) -> Self {
        Self {
            version: value.version,
            author: value.author,
            schema_count: value.schema_count,
            entry_count: value.entry_count,
            has_scripts: value.has_scripts,
        }
    }
}

impl From<SchemeSchemaInfo> for MarketSchemeSchemaInfoDto {
    fn from(value: SchemeSchemaInfo) -> Self {
        Self {
            id: value.id,
            name: value.name,
            version: value.version,
            authors: value.authors,
            description: value.description,
            switches: value.switches,
            page_size: value.page_size,
            reverse_lookup: value.reverse_lookup,
            dependencies: value.dependencies,
        }
    }
}

impl From<SchemeFileInfo> for MarketSchemeFileInfoDto {
    fn from(value: SchemeFileInfo) -> Self {
        Self {
            name: value.name,
            size: value.size,
        }
    }
}

impl From<SchemeInfo> for MarketSchemeInfoDto {
    fn from(value: SchemeInfo) -> Self {
        Self {
            version: value.version,
            schemas: value.schemas.into_iter().map(Into::into).collect(),
            entry_count: value.entry_count,
            has_scripts: value.has_scripts,
            files: value.files.into_iter().map(Into::into).collect(),
            file_count: value.file_count,
            total_bytes: value.total_bytes,
        }
    }
}

impl From<MarketShareCandidate> for MarketShareCandidateDto {
    fn from(value: MarketShareCandidate) -> Self {
        Self {
            scheme_key: value.scheme_key,
            display_name: value.display_name,
            version: value.version,
            package_source: value.package_source,
            default_source: value.default_source,
        }
    }
}

impl From<MarketSchemeSharePreview> for MarketSchemeSharePreviewDto {
    fn from(value: MarketSchemeSharePreview) -> Self {
        Self {
            scheme_key: value.scheme_key,
            default_name: value.default_name,
            default_source: value.default_source,
            info: value.info.into(),
            archive_bytes: value.archive_bytes,
            max_archive_bytes: value.max_archive_bytes,
            sha256: value.sha256,
            excluded_files: value.excluded_files,
            excluded_count: value.excluded_count,
        }
    }
}

impl From<MarketPicture> for MarketPictureDto {
    fn from(value: MarketPicture) -> Self {
        Self {
            id: value.id,
            url: value.url,
            preview_url: value.preview_url,
            bytes: value.bytes,
            width: value.width,
            height: value.height,
        }
    }
}

impl From<MarketPictureDto> for MarketPicture {
    fn from(value: MarketPictureDto) -> Self {
        Self {
            id: value.id,
            url: value.url,
            preview_url: value.preview_url,
            bytes: value.bytes,
            width: value.width,
            height: value.height,
        }
    }
}

impl From<MarketItem> for MarketItemDto {
    fn from(value: MarketItem) -> Self {
        Self {
            id: value.id,
            kind: value.kind.into(),
            name: value.name,
            description: value.description,
            author: value.author.into(),
            format_version: value.format_version,
            content_hash: value.content_hash,
            content_bytes: value.content_bytes,
            published_at: value.published_at,
            download_count: value.download_count,
            like_count: value.like_count,
            status: value.status.map(Into::into),
            note: value.note,
            file_url: value.file_url,
            source: value.source,
            scheme: value.scheme.map(Into::into),
            pictures: value.pictures.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<MarketItemDto> for MarketItem {
    fn from(value: MarketItemDto) -> Self {
        Self {
            id: value.id,
            kind: value.kind.into(),
            name: value.name,
            description: value.description,
            author: value.author.into(),
            format_version: value.format_version,
            content_hash: value.content_hash,
            content_bytes: value.content_bytes,
            published_at: value.published_at,
            download_count: value.download_count,
            like_count: value.like_count,
            status: value.status.map(Into::into),
            note: value.note,
            file_url: value.file_url,
            source: value.source,
            scheme: value.scheme.map(Into::into),
            pictures: value.pictures.into_iter().map(Into::into).collect(),
        }
    }
}

impl From<MarketListPage> for MarketListPageDto {
    fn from(value: MarketListPage) -> Self {
        Self {
            items: value.items.into_iter().map(Into::into).collect(),
            next_cursor: value.next_cursor,
            stats_supported: value.stats_supported,
        }
    }
}

impl From<MarketItemStats> for MarketItemStatsDto {
    fn from(value: MarketItemStats) -> Self {
        Self {
            download_count: value.download_count,
            like_count: value.like_count,
            liked: value.liked,
        }
    }
}

impl From<MarketMark> for MarketMarkDto {
    fn from(value: MarketMark) -> Self {
        Self {
            id: value.id,
            liked: value.liked,
        }
    }
}

impl From<MarketMineResult> for MarketMineResultDto {
    fn from(value: MarketMineResult) -> Self {
        Self {
            items: value.items.into_iter().map(Into::into).collect(),
            limit: value.limit,
        }
    }
}

impl From<MarketLoadedPictures> for MarketLoadedPicturesDto {
    fn from(value: MarketLoadedPictures) -> Self {
        Self {
            dir: value.dir,
            changed: value.changed,
        }
    }
}

impl From<MarketInstallResult> for MarketInstallResultDto {
    fn from(value: MarketInstallResult) -> Self {
        Self {
            item_id: value.item_id,
            kind: value.kind.into(),
            local_id: value.local_id,
            local_name: value.local_name,
            disposition: value.disposition,
            content_hash: value.content_hash,
            warnings: value.warnings,
        }
    }
}

impl From<InstalledMarketItem> for InstalledMarketItemDto {
    fn from(value: InstalledMarketItem) -> Self {
        Self {
            kind: value.kind.into(),
            local_id: value.local_id,
            content_hash: value.content_hash,
        }
    }
}

fn loaded_item_to_dto(item: MarketLoadedItem) -> Result<MarketLoadedItemDto, MarketErrorDto> {
    match item {
        MarketLoadedItem::Theme(MarketLoadedTheme {
            light_preview_json,
            dark_preview_json,
            content_hash,
            from_cache,
            picture_cache_dir,
        }) => Ok(MarketLoadedItemDto {
            kind: MarketKindDto::Theme,
            content_hash,
            from_cache,
            light_preview_json: Some(light_preview_json),
            dark_preview_json: Some(dark_preview_json),
            keyboard_preview: None,
            scheme_info: None,
            picture_cache_dir,
        }),
        MarketLoadedItem::Scheme(MarketLoadedScheme {
            info,
            content_hash,
            from_cache,
        }) => Ok(MarketLoadedItemDto {
            kind: MarketKindDto::Scheme,
            content_hash,
            from_cache,
            light_preview_json: None,
            dark_preview_json: None,
            keyboard_preview: None,
            scheme_info: Some(info.into()),
            picture_cache_dir: None,
        }),
        MarketLoadedItem::Keyboard(MarketLoadedKeyboard {
            preview,
            content_hash,
            from_cache,
        }) => Ok(MarketLoadedItemDto {
            kind: MarketKindDto::Keyboard,
            content_hash,
            from_cache,
            light_preview_json: None,
            dark_preview_json: None,
            keyboard_preview: Some(runtime::dto(preview).map_err(runtime_err)?),
            scheme_info: None,
            picture_cache_dir: None,
        }),
    }
}

fn share_preview_to_dto(
    preview: MarketSharePreview,
) -> Result<MarketSharePreviewDto, MarketErrorDto> {
    Ok(MarketSharePreviewDto {
        kind: preview.kind.into(),
        local_id: preview.local_id,
        default_name: preview.default_name,
        removed_own_pictures: preview.removed_own_pictures,
        has_own_pictures: preview.has_own_pictures,
        content_bytes: preview.content_bytes,
        max_bytes: preview.max_bytes,
        light_preview_json: preview.light_preview_json,
        dark_preview_json: preview.dark_preview_json,
        keyboard_preview: preview
            .keyboard_preview
            .map(runtime::dto)
            .transpose()
            .map_err(runtime_err)?,
    })
}

pub async fn market_list(
    kind: MarketKindDto,
    query: Option<String>,
    cursor: Option<String>,
    sort: Option<MarketSortDto>,
) -> Result<MarketListPageDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::list(
        &core,
        kind.into(),
        query.as_deref(),
        cursor.as_deref(),
        sort.map(Into::into).unwrap_or_default(),
    )
    .await
    .map(Into::into)
    .map_err(Into::into)
}

pub async fn market_record_download(id: String) -> Result<MarketItemStatsDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::record_download(&core, &id)
        .await
        .map(Into::into)
        .map_err(Into::into)
}

pub async fn market_report_pending_downloads(
) -> Result<HashMap<String, MarketItemStatsDto>, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    Ok(market::report_pending_downloads(&core)
        .await
        .into_iter()
        .map(|(id, stats)| (id, stats.into()))
        .collect())
}

pub async fn market_set_like(
    id: String,
    liked: bool,
    report_download_first: bool,
) -> Result<MarketItemStatsDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::set_like(&core, &id, liked, report_download_first)
        .await
        .map(Into::into)
        .map_err(Into::into)
}

pub async fn market_marks() -> Result<Vec<MarketMarkDto>, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::marks(&core)
        .await
        .map(|items| items.into_iter().map(Into::into).collect())
        .map_err(Into::into)
}

pub async fn market_get_item(id: String) -> Result<MarketItemDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::get_item(&core, &id)
        .await
        .map(Into::into)
        .map_err(Into::into)
}

pub async fn market_mine() -> Result<MarketMineResultDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::mine(&core)
        .await
        .map(Into::into)
        .map_err(Into::into)
}

pub async fn market_report(
    id: String,
    reason: MarketReportReasonDto,
    detail: Option<String>,
) -> Result<(), MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::report(&core, &id, reason.into(), detail.as_deref())
        .await
        .map_err(Into::into)
}

pub async fn market_update(
    id: String,
    name: Option<String>,
    description: Option<String>,
    source: Option<String>,
) -> Result<MarketItemDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::update(
        &core,
        &id,
        name.as_deref(),
        description.as_deref(),
        source.as_deref(),
    )
    .await
    .map(Into::into)
    .map_err(Into::into)
}

pub async fn market_withdraw(id: String) -> Result<(), MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::withdraw(&core, &id).await.map_err(Into::into)
}

pub async fn market_load(item: MarketItemDto) -> Result<MarketLoadedItemDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    let host = theme_library_host().map_err(runtime_err)?;
    let loaded = market::load(&core, &host, &item.into())
        .await
        .map_err(MarketErrorDto::from)?;
    loaded_item_to_dto(loaded)
}

pub async fn market_load_pictures(
    item: MarketItemDto,
    full: bool,
) -> Result<MarketLoadedPicturesDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::load_pictures(&core, &item.into(), full)
        .await
        .map(Into::into)
        .map_err(Into::into)
}

pub async fn market_scheme_info(
    item: MarketItemDto,
) -> Result<MarketSchemeInfoDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::load_scheme_info(&core, &item.into())
        .await
        .map(Into::into)
        .map_err(Into::into)
}

pub fn market_share_scheme_candidates() -> Result<Vec<MarketShareCandidateDto>, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::share_scheme_candidates(&core)
        .map(|items| items.into_iter().map(Into::into).collect())
        .map_err(Into::into)
}

pub async fn market_share_scheme_preview(
    scheme_key: String,
) -> Result<MarketSchemeSharePreviewDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    tokio::task::spawn_blocking(move || market::share_scheme_preview(&core, &scheme_key))
        .await
        .map_err(|e| runtime_err(format!("生成方案预览失败：{e}")))?
        .map(Into::into)
        .map_err(Into::into)
}

pub async fn market_share_scheme(
    scheme_key: String,
    name: String,
    description: String,
    source: String,
    expected_sha256: String,
) -> Result<MarketItemDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::share_scheme(
        &core,
        &scheme_key,
        &name,
        &description,
        &source,
        &expected_sha256,
    )
    .await
    .map(Into::into)
    .map_err(Into::into)
}

pub fn market_cancel_share() {
    market::cancel_share();
}

pub fn market_share_preview(
    kind: MarketKindDto,
    local_id: String,
) -> Result<MarketSharePreviewDto, MarketErrorDto> {
    let host = theme_library_host().map_err(runtime_err)?;
    let preview =
        market::share_preview(&host, kind.into(), &local_id).map_err(MarketErrorDto::from)?;
    share_preview_to_dto(preview)
}

pub async fn market_share(
    kind: MarketKindDto,
    local_id: String,
    name: String,
    description: String,
) -> Result<MarketItemDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    let host = theme_library_host().map_err(runtime_err)?;
    market::share(&core, &host, kind.into(), &local_id, &name, &description)
        .await
        .map(Into::into)
        .map_err(Into::into)
}

pub async fn market_install(
    item: MarketItemDto,
) -> Result<MarketInstallResultDto, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    let host = theme_library_host().map_err(runtime_err)?;
    market::install(&core, &host, &item.into())
        .await
        .map(Into::into)
        .map_err(Into::into)
}

pub fn market_installed_items() -> Result<HashMap<String, InstalledMarketItemDto>, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    let host = theme_library_host().map_err(runtime_err)?;
    market::installed_items(&core, &host)
        .map(|items| items.into_iter().map(|(k, v)| (k, v.into())).collect())
        .map_err(Into::into)
}

pub fn market_blocked_authors() -> Result<Vec<String>, MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    Ok(market::blocked_authors(&core))
}

pub fn market_block_author(author_id: String) -> Result<(), MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::block_author(&core, &author_id).map_err(Into::into)
}

pub fn market_unblock_author(author_id: String) -> Result<(), MarketErrorDto> {
    let core = runtime::state().map_err(runtime_err)?.core.clone();
    market::unblock_author(&core, &author_id).map_err(Into::into)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn market_item_and_error_dtos_round_trip_all_variants() {
        let item = MarketItem {
            id: "mk-42".into(),
            kind: MarketKind::Theme,
            name: "Ink".into(),
            description: "Minimal".into(),
            author: MarketAuthor {
                id: "auth-1".into(),
                name: "键友".into(),
            },
            format_version: 3,
            content_hash: "a".repeat(64),
            content_bytes: 512,
            published_at: "2026-12-28T00:00:00Z".into(),
            download_count: 1286,
            like_count: 418,
            status: Some(MarketItemStatus::Hidden),
            note: Some("审核隐藏".into()),
            file_url: Some("https://dl.keytao.rea.ink/market/themes/mk-42.json".into()),
            source: Some("https://github.com/org/repo".into()),
            scheme: Some(MarketSchemeSummary {
                version: Some("3.2".into()),
                author: Some("林间松".into()),
                schema_count: 2,
                entry_count: 124_000,
                has_scripts: true,
            }),
            pictures: vec![MarketPicture {
                id: format!("custom-{}", "1".repeat(64)),
                url: Some("https://dl.keytao.rea.ink/market/pictures/abc.jpg".into()),
                preview_url: Some("https://dl.keytao.rea.ink/market/pictures/abc-480.jpg".into()),
                bytes: 20480,
                width: 1200,
                height: 800,
            }],
        };
        let dto: MarketItemDto = item.clone().into();
        let back: MarketItem = dto.into();
        assert_eq!(back, item);

        for (core_kind, dto_kind) in [
            (MarketKind::Theme, MarketKindDto::Theme),
            (MarketKind::Scheme, MarketKindDto::Scheme),
            (MarketKind::Keyboard, MarketKindDto::Keyboard),
        ] {
            let converted: MarketKindDto = core_kind.into();
            assert_eq!(converted, dto_kind);
            assert_eq!(MarketKind::from(converted), core_kind);
        }

        for (core_sort, dto_sort) in [
            (MarketSort::Downloads, MarketSortDto::Downloads),
            (MarketSort::Newest, MarketSortDto::Newest),
            (MarketSort::Likes, MarketSortDto::Likes),
        ] {
            let converted: MarketSortDto = core_sort.into();
            assert_eq!(converted, dto_sort);
            assert_eq!(MarketSort::from(converted), core_sort);
        }

        let stats_dto: MarketItemStatsDto = MarketItemStats {
            download_count: 12,
            like_count: 3,
            liked: true,
        }
        .into();
        assert_eq!(stats_dto.download_count, 12);
        assert_eq!(stats_dto.like_count, 3);
        assert!(stats_dto.liked);

        let mark_dto: MarketMarkDto = MarketMark {
            id: "mk-42".into(),
            liked: true,
        }
        .into();
        assert_eq!(mark_dto.id, "mk-42");
        assert!(mark_dto.liked);

        for (core_code, dto_code) in [
            (MarketErrorCode::Unauthorized, MarketErrorCodeDto::Unauthorized),
            (MarketErrorCode::Forbidden, MarketErrorCodeDto::Forbidden),
            (MarketErrorCode::NotFound, MarketErrorCodeDto::NotFound),
            (MarketErrorCode::Invalid, MarketErrorCodeDto::Invalid),
            (MarketErrorCode::TextRejected, MarketErrorCodeDto::TextRejected),
            (MarketErrorCode::TooLarge, MarketErrorCodeDto::TooLarge),
            (MarketErrorCode::LimitReached, MarketErrorCodeDto::LimitReached),
            (MarketErrorCode::RateLimited, MarketErrorCodeDto::RateLimited),
            (MarketErrorCode::Unavailable, MarketErrorCodeDto::Unavailable),
            (MarketErrorCode::Offline, MarketErrorCodeDto::Offline),
            (MarketErrorCode::NeedsAppUpdate, MarketErrorCodeDto::NeedsAppUpdate),
            (MarketErrorCode::NotDownloaded, MarketErrorCodeDto::NotDownloaded),
            (MarketErrorCode::OwnItem, MarketErrorCodeDto::OwnItem),
            (MarketErrorCode::PictureMissing, MarketErrorCodeDto::PictureMissing),
        ] {
            let err = MarketError {
                code: core_code,
                message: "测试中文提示".into(),
                retry_after_secs: Some(12),
            };
            let err_dto: MarketErrorDto = err.into();
            assert_eq!(err_dto.code, dto_code);
            assert_eq!(err_dto.message, "测试中文提示");
            assert_eq!(err_dto.retry_after_secs, Some(12));
        }

        let preview = MarketSchemeSharePreview {
            scheme_key: "local-demo".into(),
            default_name: "Demo".into(),
            default_source: Some("https://github.com/org/demo".into()),
            info: SchemeInfo {
                version: 1,
                schemas: vec![],
                entry_count: 10,
                has_scripts: false,
                files: vec![SchemeFileInfo {
                    name: "demo.schema.yaml".into(),
                    size: 128,
                }],
                file_count: 1,
                total_bytes: 128,
            },
            archive_bytes: 100,
            max_archive_bytes: 30 * 1024 * 1024,
            sha256: "b".repeat(64),
            excluded_files: vec!["notes.txt".into(), "user.yaml".into()],
            excluded_count: 2,
        };
        let preview_dto: MarketSchemeSharePreviewDto = preview.into();
        assert_eq!(preview_dto.excluded_files, vec!["notes.txt", "user.yaml"]);
        assert_eq!(preview_dto.excluded_count, 2);
        assert_eq!(preview_dto.info.file_count, 1);
    }
}
