use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LibraryCreateParams {
    pub name: String,
    pub db_dir: String,
    #[serde(default)]
    pub initial_root_paths: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LibraryMountRootParams {
    pub library_id: String,
    pub abs_path: String,
    #[serde(default)]
    pub display_name: Option<String>,
    #[serde(default)]
    pub auto_ingest_new: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LibraryMergeParams {
    pub target_library_id: String,
    pub source_library_db_path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LibraryUnmergeParams {
    pub target_library_id: String,
    pub attached_library_id: String,
    #[serde(default)]
    pub export_detached_db_path: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LibraryExportIndexParams {
    pub library_id: String,
    pub output_path: String,
    #[serde(default)]
    pub include_thumbnails: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LibraryImportRemapParams {
    pub package_path: String,
    #[serde(default)]
    pub target_root_paths: Vec<String>,
    #[serde(default)]
    pub auto_link_untracked: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AssetsListParams {
    pub library_id: String,
    #[serde(default)]
    pub album_id: Option<String>,
    #[serde(default)]
    pub ai_provenance_kind: Option<String>,
    #[serde(default)]
    pub online_only: Option<bool>,
    #[serde(default)]
    pub cursor: Option<String>,
    #[serde(default = "default_list_limit")]
    pub limit: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AssetsDetailParams {
    pub asset_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SearchQueryParams {
    pub library_id: String,
    pub query: String,
    #[serde(default)]
    pub filters: Option<SearchFilters>,
    #[serde(default = "default_search_limit")]
    pub limit: i64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SearchFilters {
    #[serde(default)]
    pub ai_provenance_kind: Option<String>,
    #[serde(default)]
    pub media_kind: Option<String>,
    #[serde(default)]
    pub has_ocr: Option<bool>,
    #[serde(default)]
    pub date_from: Option<String>,
    #[serde(default)]
    pub date_to: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AlbumsListParams {
    pub library_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JobsParams {
    pub library_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SetPolicyParams {
    pub library_id: String,
    pub policy: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExportCreateParams {
    pub library_id: String,
    pub asset_ids: Vec<String>,
    pub mode: String,
    pub target_path: String,
    #[serde(default)]
    pub passphrase_ref: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RestoreParams {
    pub archive_path: String,
    pub restore_dir: String,
    pub passphrase_ref: String,
}

fn default_list_limit() -> i64 {
    100
}

fn default_search_limit() -> i64 {
    50
}
