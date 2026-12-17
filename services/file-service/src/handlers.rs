use actix_multipart::Multipart;
use actix_web::{web, HttpRequest, HttpResponse};
use bytes::BytesMut;
use chrono::Utc;
use futures_util::StreamExt;
use uuid::Uuid;

async fn chaos_active(cm: &mut redis::aio::ConnectionManager, flag: &str) -> bool {
    let result: redis::RedisResult<i64> = redis::cmd("EXISTS").arg(flag).query_async(cm).await;
    result.unwrap_or(0) > 0
}

use crate::config::AppConfig;
use crate::errors::ServiceError;
use crate::events::EventPublisher;
use crate::metadata::MetadataClient;
use crate::middleware;
use crate::models::{
    ActivityItem, ActivityQuery, ActivityResponse, CreateFolderRequest, DownloadResponse,
    FileDetailResponse, FileMetadata, FileShare, FileVersion, Folder, HealthResponse,
    ListFilesQuery, ListFilesResponse, ListFoldersQuery, ListFoldersResponse, ListVersionsResponse,
    MoveFileRequest, RenameFileRequest, ShareFileRequest, ShareFileResponse, UpdateFolderRequest,
    UploadResponse,
};
use crate::storage::S3Client;

// -- Health & Metrics --

pub async fn health() -> HttpResponse {
    HttpResponse::Ok().json(HealthResponse {
        status: "healthy".into(),
        service: "file-service".into(),
        version: env!("CARGO_PKG_VERSION").into(),
    })
}

pub async fn metrics() -> HttpResponse {
    HttpResponse::Ok()
        .content_type("text/plain; charset=utf-8")
        .body(middleware::render_metrics())
}

// -- File Handlers --

pub async fn upload_file(
    req: HttpRequest,
    s3: web::Data<S3Client>,
    meta: web::Data<MetadataClient>,
    events: web::Data<EventPublisher>,
    config: web::Data<AppConfig>,
    redis_cm: web::Data<redis::aio::ConnectionManager>,
    mut payload: Multipart,
) -> Result<HttpResponse, ServiceError> {
    // Prefer owner_id from X-User-ID header (injected by api-gateway from JWT).
    // Fall back to the multipart field for direct/internal callers.
    let header_owner_id = req
        .headers()
        .get("X-User-ID")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.trim().parse::<Uuid>().ok());

    let mut file_bytes = BytesMut::new();
    let mut file_name = String::from("unnamed");
    let mut content_type = String::from("application/octet-stream");
    let mut owner_id: Option<Uuid> = None;
    let mut folder_id: Option<Uuid> = None;

    while let Some(item) = payload.next().await {
        let mut field = item.map_err(|e| ServiceError::BadRequest(e.to_string()))?;
        let disposition = field.content_disposition().cloned();
        let field_name = disposition
            .as_ref()
            .and_then(|d| d.get_name().map(|s| s.to_string()))
            .unwrap_or_default();

        match field_name.as_str() {
            "file" => {
                if let Some(fname) = disposition.as_ref().and_then(|d| d.get_filename()) {
                    file_name = fname.to_string();
                }
                if let Some(ct) = field.content_type() {
                    content_type = ct.to_string();
                }
                while let Some(chunk) = field.next().await {
                    let data = chunk.map_err(|e| ServiceError::BadRequest(e.to_string()))?;
                    file_bytes.extend_from_slice(&data);
                    if file_bytes.len() as u64 > config.server.max_upload_bytes {
                        return Err(ServiceError::FileTooLarge {
                            max_bytes: config.server.max_upload_bytes,
                            actual_bytes: file_bytes.len() as u64,
                        });
                    }
                }
            }
            "owner_id" => {
                let mut value = BytesMut::new();
                while let Some(chunk) = field.next().await {
                    let data = chunk.map_err(|e| ServiceError::BadRequest(e.to_string()))?;
                    value.extend_from_slice(&data);
                }
                let s = String::from_utf8_lossy(&value).to_string();
                owner_id = Some(
                    s.trim()
                        .parse::<Uuid>()
                        .map_err(|e| ServiceError::BadRequest(format!("invalid owner_id: {e}")))?,
                );
            }
            "folder_id" => {
                let mut value = BytesMut::new();
                while let Some(chunk) = field.next().await {
                    let data = chunk.map_err(|e| ServiceError::BadRequest(e.to_string()))?;
                    value.extend_from_slice(&data);
                }
                let s = String::from_utf8_lossy(&value).to_string();
                let trimmed = s.trim();
                if !trimmed.is_empty() {
                    folder_id = Some(trimmed.parse::<Uuid>().map_err(|e| {
                        ServiceError::BadRequest(format!("invalid folder_id: {e}"))
                    })?);
                }
            }
            _ => {}
        }
    }

    let owner = header_owner_id
        .or(owner_id)
        .ok_or_else(|| ServiceError::BadRequest("owner_id is required".into()))?;

    if file_bytes.is_empty() {
        return Err(ServiceError::BadRequest("file field is required".into()));
    }

    let file_id = Uuid::new_v4();
    let s3_key = format!("files/{}/{}", owner, file_id);
    let now = Utc::now();
    let size = file_bytes.len() as u64;

    // CHAOS: when this flag is active the S3 client targets a nonexistent
    // bucket, simulating a misconfigured bucket name after a recent infra
    // change.  The AWS SDK returns NoSuchBucket which surfaces as a 500.
    let effective_bucket = if chaos_active(
        &mut redis_cm.get_ref().clone(),
        "chaos:file-service:upload_s3_error",
    )
    .await
    {
        tracing::warn!("Chaos flag active: redirecting upload to nonexistent bucket");
        "otterworks-files-chaos-nonexistent".to_string()
    } else {
        s3.bucket.clone()
    };
    let chaos_s3 = crate::storage::S3Client {
        client: s3.client.clone(),
        bucket: effective_bucket,
    };
    chaos_s3
        .upload_object(&s3_key, file_bytes.freeze(), &content_type)
        .await?;

    let file_meta = FileMetadata {
        id: file_id,
        name: file_name,
        mime_type: content_type,
        size_bytes: size,
        s3_key: s3_key.clone(),
        folder_id,
        owner_id: owner,
        version: 1,
        is_trashed: false,
        created_at: now,
        updated_at: now,
    };

    meta.put_file(&file_meta).await?;

    let version = FileVersion {
        file_id,
        version: 1,
        s3_key,
        size_bytes: size,
        created_by: owner,
        created_at: now,
    };
    meta.put_version(&version).await?;

    let _ = events
        .file_uploaded(
            &file_id,
            &owner,
            folder_id.as_ref(),
            &file_meta.name,
            &file_meta.mime_type,
            file_meta.size_bytes,
        )
        .await;

    tracing::info!(file_id = %file_id, name = %file_meta.name, size = %size, "File uploaded");

    Ok(HttpResponse::Created().json(UploadResponse { file: file_meta }))
}

pub async fn get_file_metadata(
    meta: web::Data<MetadataClient>,
    path: web::Path<String>,
) -> Result<HttpResponse, ServiceError> {
    let file_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid file id: {e}")))?;
    let file = meta.get_file(&file_id).await?;
    let shares = meta.list_shares(&file_id).await.unwrap_or_default();
    Ok(HttpResponse::Ok().json(FileDetailResponse {
        file,
        shared_with: shares,
    }))
}

/// Resolve the effective owner_id for list operations.
///
/// Prefer the `X-User-ID` header injected by the api-gateway from the
/// authenticated JWT. This prevents a caller from spoofing another user's
/// `owner_id` via the query string. Fall back to `query.owner_id` only when
/// no header is present (direct/internal callers).
fn resolve_owner_id(req: &HttpRequest, query_owner_id: Option<Uuid>) -> Option<Uuid> {
    let header_owner_id = req
        .headers()
        .get("X-User-ID")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.trim().parse::<Uuid>().ok());

    header_owner_id.or(query_owner_id)
}

pub async fn list_files(
    req: HttpRequest,
    meta: web::Data<MetadataClient>,
    query: web::Query<ListFilesQuery>,
) -> Result<HttpResponse, ServiceError> {
    let include_trashed = query.include_trashed.unwrap_or(false);
    let owner_id = resolve_owner_id(&req, query.owner_id);
    let files = meta
        .list_files(query.folder_id, owner_id, include_trashed)
        .await?;

    let page = query.page.unwrap_or(1).max(1);
    let page_size = query.page_size.unwrap_or(50).min(100);
    let total = files.len();
    let start = (page - 1).saturating_mul(page_size) as usize;
    let paged: Vec<FileMetadata> = files
        .into_iter()
        .skip(start)
        .take(page_size as usize)
        .collect();

    Ok(HttpResponse::Ok().json(ListFilesResponse {
        files: paged,
        total,
        page,
        page_size,
    }))
}

pub async fn list_shared_files(
    meta: web::Data<MetadataClient>,
    req: HttpRequest,
    query: web::Query<ListFilesQuery>,
) -> Result<HttpResponse, ServiceError> {
    let user_id: Uuid = req
        .headers()
        .get("X-User-ID")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| ServiceError::BadRequest("missing X-User-ID header".into()))?;

    let shares = meta.list_shares_for_user(&user_id).await?;

    // Deduplicate by file_id to handle legacy duplicate share records
    let mut seen_file_ids = std::collections::HashSet::new();
    let mut files = Vec::new();
    for share in &shares {
        if !seen_file_ids.insert(share.file_id) {
            continue;
        }
        match meta.get_file(&share.file_id).await {
            Ok(file) if !file.is_trashed => files.push(file),
            _ => {}
        }
    }

    let page = query.page.unwrap_or(1).max(1);
    let page_size = query.page_size.unwrap_or(50).min(100);
    let total = files.len();
    let start = (page - 1).saturating_mul(page_size) as usize;
    let paged: Vec<FileMetadata> = files
        .into_iter()
        .skip(start)
        .take(page_size as usize)
        .collect();

    Ok(HttpResponse::Ok().json(ListFilesResponse {
        files: paged,
        total,
        page,
        page_size,
    }))
}

pub async fn list_trashed(
    req: HttpRequest,
    meta: web::Data<MetadataClient>,
    query: web::Query<ListFilesQuery>,
) -> Result<HttpResponse, ServiceError> {
    let owner_id = resolve_owner_id(&req, query.owner_id);
    let files = meta.list_trashed(owner_id).await?;

    let page = query.page.unwrap_or(1).max(1);
    let page_size = query.page_size.unwrap_or(50).min(100);
    let total = files.len();
    let start = (page - 1).saturating_mul(page_size) as usize;
    let paged: Vec<FileMetadata> = files
        .into_iter()
        .skip(start)
        .take(page_size as usize)
        .collect();

    Ok(HttpResponse::Ok().json(ListFilesResponse {
        files: paged,
        total,
        page,
        page_size,
    }))
}
pub async fn delete_file(
    s3: web::Data<S3Client>,
    meta: web::Data<MetadataClient>,
    events: web::Data<EventPublisher>,
    path: web::Path<String>,
) -> Result<HttpResponse, ServiceError> {
    let file_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid file id: {e}")))?;

    let file = meta.get_file(&file_id).await?;
    meta.delete_file(&file_id).await?;
    s3.delete_object(&file.s3_key).await?;

    let _ = events.file_deleted(&file_id, &file.owner_id).await;

    tracing::info!(file_id = %file_id, "File deleted");
    Ok(HttpResponse::NoContent().finish())
}

pub async fn download_file(
    s3: web::Data<S3Client>,
    meta: web::Data<MetadataClient>,
    path: web::Path<String>,
) -> Result<HttpResponse, ServiceError> {
    let file_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid file id: {e}")))?;

    let file = meta.get_file(&file_id).await?;
    let url = s3.presigned_download_url(&file.s3_key, 3600).await?;

    Ok(HttpResponse::Ok().json(DownloadResponse {
        url,
        expires_in_secs: 3600,
    }))
}

pub async fn move_file(
    meta: web::Data<MetadataClient>,
    events: web::Data<EventPublisher>,
    path: web::Path<String>,
    body: web::Json<MoveFileRequest>,
) -> Result<HttpResponse, ServiceError> {
    let file_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid file id: {e}")))?;

    let file = meta.move_file(&file_id, body.folder_id).await?;

    let _ = events
        .file_moved(&file_id, &file.owner_id, body.folder_id.as_ref())
        .await;

    tracing::info!(file_id = %file_id, folder_id = ?body.folder_id, "File moved");
    Ok(HttpResponse::Ok().json(file))
}

pub async fn rename_file(
    meta: web::Data<MetadataClient>,
    events: web::Data<EventPublisher>,
    path: web::Path<String>,
    body: web::Json<RenameFileRequest>,
) -> Result<HttpResponse, ServiceError> {
    let file_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid file id: {e}")))?;

    let name = body.name.trim();
    if name.is_empty() {
        return Err(ServiceError::BadRequest("name cannot be empty".into()));
    }

    let file = meta.rename_file(&file_id, name).await?;

    let _ = events
        .file_updated(
            &file_id,
            &file.owner_id,
            file.folder_id.as_ref(),
            &file.name,
            &file.mime_type,
            file.size_bytes as u64,
        )
        .await;

    tracing::info!(file_id = %file_id, new_name = %name, "File renamed");
    Ok(HttpResponse::Ok().json(file))
}

pub async fn list_versions(
    meta: web::Data<MetadataClient>,
    path: web::Path<String>,
) -> Result<HttpResponse, ServiceError> {
    let file_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid file id: {e}")))?;

    let versions = meta.list_versions(&file_id).await?;
    Ok(HttpResponse::Ok().json(ListVersionsResponse { versions }))
}

pub async fn trash_file(
    meta: web::Data<MetadataClient>,
    events: web::Data<EventPublisher>,
    path: web::Path<String>,
) -> Result<HttpResponse, ServiceError> {
    let file_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid file id: {e}")))?;

    let file = meta.trash_file(&file_id).await?;

    let _ = events.file_trashed(&file_id, &file.owner_id).await;

    tracing::info!(file_id = %file_id, "File trashed");
    Ok(HttpResponse::Ok().json(file))
}

pub async fn restore_file(
    meta: web::Data<MetadataClient>,
    events: web::Data<EventPublisher>,
    path: web::Path<String>,
) -> Result<HttpResponse, ServiceError> {
    let file_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid file id: {e}")))?;

    let file = meta.restore_file(&file_id).await?;

    let _ = events
        .file_restored(
            &file_id,
            &file.owner_id,
            file.folder_id.as_ref(),
            &file.name,
            &file.mime_type,
            file.size_bytes as u64,
        )
        .await;

    tracing::info!(file_id = %file_id, "File restored");
    Ok(HttpResponse::Ok().json(file))
}

pub async fn share_file(
    meta: web::Data<MetadataClient>,
    events: web::Data<EventPublisher>,
    path: web::Path<String>,
    body: web::Json<ShareFileRequest>,
) -> Result<HttpResponse, ServiceError> {
    let file_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid file id: {e}")))?;

    // Ensure file exists
    let file = meta.get_file(&file_id).await?;

    // Check if share already exists for this file + user
    if let Some(existing) = meta
        .find_existing_share(&file_id, &body.shared_with)
        .await?
    {
        // Update permission if different, otherwise return existing
        if existing.permission != body.permission {
            let updated = FileShare {
                id: existing.id,
                file_id,
                shared_with: body.shared_with,
                permission: body.permission.clone(),
                shared_by: body.shared_by,
                created_at: existing.created_at,
            };
            meta.put_share(&updated).await?;
            tracing::info!(file_id = %file_id, shared_with = %body.shared_with, "File share updated");
            return Ok(HttpResponse::Ok().json(ShareFileResponse { share: updated }));
        }
        tracing::info!(file_id = %file_id, shared_with = %body.shared_with, "File already shared");
        return Ok(HttpResponse::Ok().json(ShareFileResponse { share: existing }));
    }

    let share = FileShare {
        id: Uuid::new_v4(),
        file_id,
        shared_with: body.shared_with,
        permission: body.permission.clone(),
        shared_by: body.shared_by,
        created_at: Utc::now(),
    };

    meta.put_share(&share).await?;

    let _ = events
        .file_shared(&file_id, &file.owner_id, &body.shared_with)
        .await;

    tracing::info!(file_id = %file_id, shared_with = %body.shared_with, "File shared");
    Ok(HttpResponse::Created().json(ShareFileResponse { share }))
}

pub async fn remove_share(
    meta: web::Data<MetadataClient>,
    path: web::Path<(String, String)>,
) -> Result<HttpResponse, ServiceError> {
    let (file_id_str, user_id_str) = path.into_inner();
    let file_id: Uuid = file_id_str
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid file id: {e}")))?;
    let user_id: Uuid = user_id_str
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid user id: {e}")))?;

    // Ensure file exists
    let _file = meta.get_file(&file_id).await?;

    // Find the existing share
    let share = meta
        .find_existing_share(&file_id, &user_id)
        .await?
        .ok_or_else(|| ServiceError::ShareNotFound("Share not found".into()))?;

    meta.delete_share(&share.id).await?;

    tracing::info!(file_id = %file_id, user_id = %user_id, "File share removed");
    Ok(HttpResponse::NoContent().finish())
}

// -- Folder Handlers --

pub async fn list_folders(
    req: HttpRequest,
    meta: web::Data<MetadataClient>,
    query: web::Query<ListFoldersQuery>,
) -> Result<HttpResponse, ServiceError> {
    let owner_id = resolve_owner_id(&req, query.owner_id);
    let folders = meta.list_folders(query.parent_id, owner_id).await?;
    Ok(HttpResponse::Ok().json(ListFoldersResponse { folders }))
}

pub async fn create_folder(
    meta: web::Data<MetadataClient>,
    body: web::Json<CreateFolderRequest>,
) -> Result<HttpResponse, ServiceError> {
    let now = Utc::now();
    let folder = Folder {
        id: Uuid::new_v4(),
        name: body.name.clone(),
        parent_id: body.parent_id,
        owner_id: body.owner_id,
        created_at: now,
        updated_at: now,
    };

    meta.put_folder(&folder).await?;
    tracing::info!(folder_id = %folder.id, name = %folder.name, "Folder created");
    Ok(HttpResponse::Created().json(folder))
}

pub async fn get_folder(
    meta: web::Data<MetadataClient>,
    path: web::Path<String>,
) -> Result<HttpResponse, ServiceError> {
    let folder_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid folder id: {e}")))?;

    let folder = meta.get_folder(&folder_id).await?;
    Ok(HttpResponse::Ok().json(folder))
}

pub async fn update_folder(
    meta: web::Data<MetadataClient>,
    path: web::Path<String>,
    body: web::Json<UpdateFolderRequest>,
) -> Result<HttpResponse, ServiceError> {
    let folder_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid folder id: {e}")))?;

    let folder = meta
        .update_folder(&folder_id, body.name.clone(), body.parent_id)
        .await?;
    Ok(HttpResponse::Ok().json(folder))
}

pub async fn delete_folder(
    meta: web::Data<MetadataClient>,
    path: web::Path<String>,
) -> Result<HttpResponse, ServiceError> {
    let folder_id: Uuid = path
        .into_inner()
        .parse()
        .map_err(|e| ServiceError::BadRequest(format!("invalid folder id: {e}")))?;

    meta.delete_folder(&folder_id).await?;
    tracing::info!(folder_id = %folder_id, "Folder deleted");
    Ok(HttpResponse::NoContent().finish())
}

// -- Activity Handler --

pub async fn list_activity(
    req: HttpRequest,
    meta: web::Data<MetadataClient>,
    query: web::Query<ActivityQuery>,
) -> Result<HttpResponse, ServiceError> {
    let owner_id = req
        .headers()
        .get("X-User-ID")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.trim().parse::<Uuid>().ok())
        .ok_or_else(|| ServiceError::BadRequest("missing owner context".into()))?;

    let limit = query.limit.unwrap_or(20).min(50) as usize;

    let (files, shares) = futures_util::future::join(
        meta.list_files(None, Some(owner_id), true),
        meta.list_shares_by_owner(&owner_id),
    )
    .await;

    let files = files.unwrap_or_default();
    let shares = shares.unwrap_or_default();

    // Build a file-id → name lookup for share descriptions
    let file_names: std::collections::HashMap<Uuid, String> =
        files.iter().map(|f| (f.id, f.name.clone())).collect();

    let mut items: Vec<ActivityItem> = Vec::new();

    for f in &files {
        items.push(ActivityItem {
            id: format!("upload-{}", f.id),
            activity_type: "upload".into(),
            description: format!("Uploaded {}", f.name),
            actor_name: "You".into(),
            resource_name: f.name.clone(),
            resource_type: "file".into(),
            resource_id: f.id.to_string(),
            created_at: f.created_at.to_rfc3339(),
        });
    }

    for s in &shares {
        let name = file_names
            .get(&s.file_id)
            .cloned()
            .unwrap_or_else(|| "a file".into());
        items.push(ActivityItem {
            id: format!("share-{}", s.id),
            activity_type: "share".into(),
            description: format!("Shared {}", name),
            actor_name: "You".into(),
            resource_name: name,
            resource_type: "file".into(),
            resource_id: s.file_id.to_string(),
            created_at: s.created_at.to_rfc3339(),
        });
    }

    items.sort_by(|a, b| b.created_at.cmp(&a.created_at));
    items.truncate(limit);

    Ok(HttpResponse::Ok().json(ActivityResponse { items }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::SharePermission;
    use crate::test_support::{build_multipart_body, MultipartPart, TestEnv};
    use actix_web::{http::StatusCode, test, App};
    use serde_json::{json, Value};

    macro_rules! init_test_app {
        ($env:expr) => {
            test::init_service(
                App::new()
                    .wrap(crate::middleware::RequestId)
                    .app_data(web::Data::new($env.config.clone()))
                    .app_data(web::Data::new($env.s3.clone()))
                    .app_data(web::Data::new($env.meta.clone()))
                    .app_data(web::Data::new($env.events.clone()))
                    .app_data(web::Data::new($env.redis_cm.clone()))
                    .route("/health", web::get().to(health))
                    .route("/metrics", web::get().to(metrics))
                    .service(
                        web::scope("/api/v1/files")
                            .route("/upload", web::post().to(upload_file))
                            .route("/shared", web::get().to(list_shared_files))
                            .route("/trash", web::get().to(list_trashed))
                            .route("/activity", web::get().to(list_activity))
                            .route("", web::get().to(list_files))
                            .route("/{file_id}", web::get().to(get_file_metadata))
                            .route("/{file_id}", web::delete().to(delete_file))
                            .route("/{file_id}/download", web::get().to(download_file))
                            .route("/{file_id}/move", web::put().to(move_file))
                            .route("/{file_id}/rename", web::patch().to(rename_file))
                            .route("/{file_id}/versions", web::get().to(list_versions))
                            .route("/{file_id}/trash", web::post().to(trash_file))
                            .route("/{file_id}/restore", web::post().to(restore_file))
                            .route("/{file_id}/share", web::post().to(share_file))
                            .route("/{file_id}/share/{user_id}", web::delete().to(remove_share)),
                    )
                    .service(
                        web::scope("/api/v1/folders")
                            .route("", web::get().to(list_folders))
                            .route("", web::post().to(create_folder))
                            .route("/{folder_id}", web::get().to(get_folder))
                            .route("/{folder_id}", web::put().to(update_folder))
                            .route("/{folder_id}", web::delete().to(delete_folder)),
                    ),
            )
            .await
        };
    }

    async fn seed_file(
        env: &TestEnv,
        owner_id: Uuid,
        name: &str,
        folder_id: Option<Uuid>,
        is_trashed: bool,
    ) -> FileMetadata {
        let file_id = Uuid::new_v4();
        let s3_key = format!("files/{owner_id}/{file_id}");
        let now = Utc::now();
        let meta = FileMetadata {
            id: file_id,
            name: name.to_string(),
            mime_type: "text/plain".to_string(),
            size_bytes: 11,
            s3_key: s3_key.clone(),
            folder_id,
            owner_id,
            version: 1,
            is_trashed,
            created_at: now,
            updated_at: now,
        };
        env.s3
            .upload_object(
                &s3_key,
                bytes::Bytes::from_static(b"hello world"),
                "text/plain",
            )
            .await
            .unwrap();
        env.meta.put_file(&meta).await.unwrap();
        env.meta
            .put_version(&FileVersion {
                file_id,
                version: 1,
                s3_key,
                size_bytes: 11,
                created_by: owner_id,
                created_at: now,
            })
            .await
            .unwrap();
        meta
    }

    #[actix_rt::test]
    async fn test_health_endpoint() {
        let resp = health().await;
        assert_eq!(resp.status(), StatusCode::OK);
    }

    #[actix_rt::test]
    async fn test_metrics_endpoint() {
        let resp = metrics().await;
        assert_eq!(resp.status(), StatusCode::OK);
    }

    // ── Area 1: File upload & validation ───────────────────────────────────

    #[actix_rt::test]
    async fn test_upload_file_header_owner_precedence_and_storage_writes() {
        let env = TestEnv::new().await;
        let app = init_test_app!(env);

        let header_owner = Uuid::new_v4();
        let form_owner = Uuid::new_v4();
        let folder_id = Uuid::new_v4();
        let boundary = "----OtterBoundary1";
        let body = build_multipart_body(
            boundary,
            &[
                MultipartPart::Text {
                    name: "owner_id",
                    value: &form_owner.to_string(),
                },
                MultipartPart::Text {
                    name: "folder_id",
                    value: &folder_id.to_string(),
                },
                MultipartPart::Text {
                    name: "ignored_extra",
                    value: "noop",
                },
                MultipartPart::File {
                    name: "file",
                    filename: "quarterly.csv",
                    content_type: "text/csv",
                    data: b"col1,col2\n1,2\n",
                },
            ],
        );

        let req = test::TestRequest::post()
            .uri("/api/v1/files/upload")
            .insert_header(("X-User-ID", header_owner.to_string()))
            .insert_header((
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            ))
            .set_payload(body)
            .to_request();

        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::CREATED);
        let parsed: Value = test::read_body_json(resp).await;
        assert_eq!(parsed["file"]["owner_id"], header_owner.to_string());
        assert_eq!(parsed["file"]["folder_id"], folder_id.to_string());
        assert_eq!(parsed["file"]["name"], "quarterly.csv");
        assert_eq!(parsed["file"]["mime_type"], "text/csv");
        assert_eq!(parsed["file"]["size_bytes"], 14);

        let file_id: Uuid = parsed["file"]["id"].as_str().unwrap().parse().unwrap();
        let s3_key = parsed["file"]["s3_key"].as_str().unwrap();

        // Verify S3, DynamoDB metadata, version, and SNS event were written
        let s3_data = env.s3.download_object(s3_key).await.unwrap();
        assert_eq!(s3_data.as_ref(), b"col1,col2\n1,2\n");
        let stored = env.meta.get_file(&file_id).await.unwrap();
        assert_eq!(stored.owner_id, header_owner);
        let versions = env.meta.list_versions(&file_id).await.unwrap();
        assert_eq!(versions.len(), 1);
        assert_eq!(versions[0].version, 1);
        let events = env.state.published_events();
        assert_eq!(events.len(), 1);
        assert!(events[0].message.contains("file_uploaded"));
    }

    #[actix_rt::test]
    async fn test_upload_file_falls_back_to_form_owner_id() {
        let env = TestEnv::new().await;
        let app = init_test_app!(env);

        let form_owner = Uuid::new_v4();
        let boundary = "----OtterBoundary2";
        let body = build_multipart_body(
            boundary,
            &[
                MultipartPart::Text {
                    name: "owner_id",
                    value: &form_owner.to_string(),
                },
                MultipartPart::File {
                    name: "file",
                    filename: "notes.txt",
                    content_type: "text/plain",
                    data: b"notes body",
                },
            ],
        );

        let req = test::TestRequest::post()
            .uri("/api/v1/files/upload")
            .insert_header((
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            ))
            .set_payload(body)
            .to_request();

        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::CREATED);
        let parsed: Value = test::read_body_json(resp).await;
        assert_eq!(parsed["file"]["owner_id"], form_owner.to_string());
        assert!(parsed["file"]["folder_id"].is_null());
    }

    #[actix_rt::test]
    async fn test_upload_file_validation_errors_and_size_limit() {
        // Configure tight max_upload_bytes = 10
        let env = TestEnv::with_options(10, None).await;
        let app = init_test_app!(env);
        let owner = Uuid::new_v4();
        let boundary = "----OtterBoundaryVal";

        // 1. File exceeds max_upload_bytes -> 413 Payload Too Large
        let big_body = build_multipart_body(
            boundary,
            &[MultipartPart::File {
                name: "file",
                filename: "big.bin",
                content_type: "application/octet-stream",
                data: b"0123456789abcdef",
            }],
        );
        let req = test::TestRequest::post()
            .uri("/api/v1/files/upload")
            .insert_header(("X-User-ID", owner.to_string()))
            .insert_header((
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            ))
            .set_payload(big_body)
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::PAYLOAD_TOO_LARGE);
        let err: Value = test::read_body_json(resp).await;
        assert_eq!(err["error"], "file_too_large");

        // 2. Missing owner_id (no header and no form field) -> 400
        let no_owner_body = build_multipart_body(
            boundary,
            &[MultipartPart::File {
                name: "file",
                filename: "a.txt",
                content_type: "text/plain",
                data: b"abc",
            }],
        );
        let req = test::TestRequest::post()
            .uri("/api/v1/files/upload")
            .insert_header((
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            ))
            .set_payload(no_owner_body)
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
        let err: Value = test::read_body_json(resp).await;
        assert_eq!(err["error"], "bad_request");

        // 3. Empty file payload -> 400
        let empty_file_body = build_multipart_body(
            boundary,
            &[MultipartPart::File {
                name: "file",
                filename: "empty.txt",
                content_type: "text/plain",
                data: b"",
            }],
        );
        let req = test::TestRequest::post()
            .uri("/api/v1/files/upload")
            .insert_header(("X-User-ID", owner.to_string()))
            .insert_header((
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            ))
            .set_payload(empty_file_body)
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);

        // 4. Invalid owner_id UUID -> 400
        let bad_owner_body = build_multipart_body(
            boundary,
            &[
                MultipartPart::Text {
                    name: "owner_id",
                    value: "not-a-uuid",
                },
                MultipartPart::File {
                    name: "file",
                    filename: "a.txt",
                    content_type: "text/plain",
                    data: b"abc",
                },
            ],
        );
        let req = test::TestRequest::post()
            .uri("/api/v1/files/upload")
            .insert_header((
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            ))
            .set_payload(bad_owner_body)
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);

        // 5. Invalid folder_id UUID -> 400
        let bad_folder_body = build_multipart_body(
            boundary,
            &[
                MultipartPart::Text {
                    name: "folder_id",
                    value: "bad-folder-uuid",
                },
                MultipartPart::File {
                    name: "file",
                    filename: "a.txt",
                    content_type: "text/plain",
                    data: b"abc",
                },
            ],
        );
        let req = test::TestRequest::post()
            .uri("/api/v1/files/upload")
            .insert_header(("X-User-ID", owner.to_string()))
            .insert_header((
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            ))
            .set_payload(bad_folder_body)
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
    }

    #[actix_rt::test]
    async fn test_upload_file_chaos_bucket_flag_returns_storage_error() {
        let env = TestEnv::new().await;
        env.state
            .set_redis_key("chaos:file-service:upload_s3_error");
        let app = init_test_app!(env);

        let owner = Uuid::new_v4();
        let boundary = "----OtterChaos";
        let body = build_multipart_body(
            boundary,
            &[MultipartPart::File {
                name: "file",
                filename: "chaos.txt",
                content_type: "text/plain",
                data: b"trigger chaos",
            }],
        );

        let req = test::TestRequest::post()
            .uri("/api/v1/files/upload")
            .insert_header(("X-User-ID", owner.to_string()))
            .insert_header((
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            ))
            .set_payload(body)
            .to_request();

        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::INTERNAL_SERVER_ERROR);
        let err: Value = test::read_body_json(resp).await;
        assert_eq!(err["error"], "storage_error");

        // Clearing chaos flag restores normal upload
        env.state
            .clear_redis_key("chaos:file-service:upload_s3_error");
        let body2 = build_multipart_body(
            boundary,
            &[MultipartPart::File {
                name: "file",
                filename: "recovered.txt",
                content_type: "text/plain",
                data: b"recovered",
            }],
        );
        let req2 = test::TestRequest::post()
            .uri("/api/v1/files/upload")
            .insert_header(("X-User-ID", owner.to_string()))
            .insert_header((
                "Content-Type",
                format!("multipart/form-data; boundary={boundary}"),
            ))
            .set_payload(body2)
            .to_request();
        let resp2 = test::call_service(&app, req2).await;
        assert_eq!(resp2.status(), StatusCode::CREATED);
    }

    // ── Area 4: Folder CRUD endpoints ──────────────────────────────────────

    #[actix_rt::test]
    async fn test_folder_crud_and_listing() {
        let env = TestEnv::new().await;
        let app = init_test_app!(env);

        let owner_a = Uuid::new_v4();
        let owner_b = Uuid::new_v4();

        // Create root folder for owner_a
        let req = test::TestRequest::post()
            .uri("/api/v1/folders")
            .set_json(json!({
                "name": "Engineering",
                "parent_id": null,
                "owner_id": owner_a
            }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::CREATED);
        let root_folder: Value = test::read_body_json(resp).await;
        let root_id: Uuid = root_folder["id"].as_str().unwrap().parse().unwrap();
        assert_eq!(root_folder["name"], "Engineering");

        // Create child folder under root_id
        let req = test::TestRequest::post()
            .uri("/api/v1/folders")
            .set_json(json!({
                "name": "Specs",
                "parent_id": root_id,
                "owner_id": owner_a
            }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::CREATED);
        let child_folder: Value = test::read_body_json(resp).await;
        let child_id: Uuid = child_folder["id"].as_str().unwrap().parse().unwrap();

        // Create root folder for owner_b to verify owner filtering
        let req = test::TestRequest::post()
            .uri("/api/v1/folders")
            .set_json(json!({
                "name": "Finance",
                "parent_id": null,
                "owner_id": owner_b
            }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::CREATED);

        // Get folder
        let req = test::TestRequest::get()
            .uri(&format!("/api/v1/folders/{root_id}"))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let fetched: Value = test::read_body_json(resp).await;
        assert_eq!(fetched["name"], "Engineering");

        // List root folders for owner_a (via X-User-ID header)
        let req = test::TestRequest::get()
            .uri("/api/v1/folders")
            .insert_header(("X-User-ID", owner_a.to_string()))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let listed: Value = test::read_body_json(resp).await;
        assert_eq!(listed["folders"].as_array().unwrap().len(), 1);
        assert_eq!(listed["folders"][0]["id"], root_id.to_string());

        // List child folders under root_id
        let req = test::TestRequest::get()
            .uri(&format!("/api/v1/folders?parent_id={root_id}"))
            .insert_header(("X-User-ID", owner_a.to_string()))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let children: Value = test::read_body_json(resp).await;
        assert_eq!(children["folders"].as_array().unwrap().len(), 1);
        assert_eq!(children["folders"][0]["id"], child_id.to_string());

        // Update folder name and parent_id
        let req = test::TestRequest::put()
            .uri(&format!("/api/v1/folders/{child_id}"))
            .set_json(json!({
                "name": "Architecture Specs",
                "parent_id": root_id
            }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let updated: Value = test::read_body_json(resp).await;
        assert_eq!(updated["name"], "Architecture Specs");

        // Delete child folder -> 204, subsequent GET -> 404
        let req = test::TestRequest::delete()
            .uri(&format!("/api/v1/folders/{child_id}"))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::NO_CONTENT);

        let req = test::TestRequest::get()
            .uri(&format!("/api/v1/folders/{child_id}"))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);

        // Update nonexistent folder -> 404 FolderNotFound
        let missing = Uuid::new_v4();
        let req = test::TestRequest::put()
            .uri(&format!("/api/v1/folders/{missing}"))
            .set_json(json!({ "name": "Ghost" }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
        let err: Value = test::read_body_json(resp).await;
        assert_eq!(err["error"], "folder_not_found");

        // Invalid UUIDs -> 400
        for (method, path) in [
            ("GET", "/api/v1/folders/not-a-uuid"),
            ("PUT", "/api/v1/folders/not-a-uuid"),
            ("DELETE", "/api/v1/folders/not-a-uuid"),
        ] {
            let req = match method {
                "GET" => test::TestRequest::get().uri(path).to_request(),
                "PUT" => test::TestRequest::put()
                    .uri(path)
                    .set_json(json!({ "name": "x" }))
                    .to_request(),
                _ => test::TestRequest::delete().uri(path).to_request(),
            };
            let resp = test::call_service(&app, req).await;
            assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
        }
    }

    // ── Area 2: File sharing & access control ──────────────────────────────

    #[actix_rt::test]
    async fn test_share_file_create_idempotent_update_and_errors() {
        let env = TestEnv::new().await;
        let app = init_test_app!(env);

        let owner = Uuid::new_v4();
        let recipient = Uuid::new_v4();
        let file = seed_file(&env, owner, "roadmap.pdf", None, false).await;

        // 1. New share -> 201 Created + file_shared SNS event
        let req = test::TestRequest::post()
            .uri(&format!("/api/v1/files/{}/share", file.id))
            .set_json(json!({
                "shared_with": recipient,
                "permission": "viewer",
                "shared_by": owner
            }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::CREATED);
        let created: Value = test::read_body_json(resp).await;
        let share_id = created["share"]["id"].as_str().unwrap().to_string();
        assert_eq!(created["share"]["permission"], "viewer");
        assert_eq!(env.state.published_events().len(), 1);
        assert!(env.state.published_events()[0]
            .message
            .contains("file_shared"));

        // 2. Idempotent re-share with same permission -> 200 OK, same share ID, no extra event
        let req = test::TestRequest::post()
            .uri(&format!("/api/v1/files/{}/share", file.id))
            .set_json(json!({
                "shared_with": recipient,
                "permission": "viewer",
                "shared_by": owner
            }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let idempotent: Value = test::read_body_json(resp).await;
        assert_eq!(idempotent["share"]["id"], share_id);
        assert_eq!(idempotent["share"]["permission"], "viewer");
        assert_eq!(env.state.published_events().len(), 1);

        // 3. Re-share with different permission -> 200 OK, updated permission, same share ID
        let req = test::TestRequest::post()
            .uri(&format!("/api/v1/files/{}/share", file.id))
            .set_json(json!({
                "shared_with": recipient,
                "permission": "editor",
                "shared_by": owner
            }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let updated: Value = test::read_body_json(resp).await;
        assert_eq!(updated["share"]["id"], share_id);
        assert_eq!(updated["share"]["permission"], "editor");

        // 4. Sharing missing file -> 404 FileNotFound
        let missing = Uuid::new_v4();
        let req = test::TestRequest::post()
            .uri(&format!("/api/v1/files/{missing}/share"))
            .set_json(json!({
                "shared_with": recipient,
                "permission": "viewer",
                "shared_by": owner
            }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);

        // 5. Invalid file UUID -> 400 BadRequest
        let req = test::TestRequest::post()
            .uri("/api/v1/files/invalid-uuid/share")
            .set_json(json!({
                "shared_with": recipient,
                "permission": "viewer",
                "shared_by": owner
            }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
    }

    #[actix_rt::test]
    async fn test_remove_share_existing_missing_and_invalid_uuids() {
        let env = TestEnv::new().await;
        let app = init_test_app!(env);

        let owner = Uuid::new_v4();
        let recipient = Uuid::new_v4();
        let other_user = Uuid::new_v4();
        let file = seed_file(&env, owner, "shared.txt", None, false).await;

        env.meta
            .put_share(&FileShare {
                id: Uuid::new_v4(),
                file_id: file.id,
                shared_with: recipient,
                permission: SharePermission::Viewer,
                shared_by: owner,
                created_at: Utc::now(),
            })
            .await
            .unwrap();

        // Remove existing share -> 204 No Content
        let req = test::TestRequest::delete()
            .uri(&format!("/api/v1/files/{}/share/{}", file.id, recipient))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::NO_CONTENT);

        // Removing again (or for unshared user) -> 404 ShareNotFound
        let req = test::TestRequest::delete()
            .uri(&format!("/api/v1/files/{}/share/{}", file.id, other_user))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::NOT_FOUND);
        let err: Value = test::read_body_json(resp).await;
        assert_eq!(err["error"], "share_not_found");

        // Invalid file_id and invalid user_id -> 400 BadRequest
        let req = test::TestRequest::delete()
            .uri(&format!("/api/v1/files/bad-id/share/{recipient}"))
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::BAD_REQUEST
        );

        let req = test::TestRequest::delete()
            .uri(&format!("/api/v1/files/{}/share/bad-user", file.id))
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::BAD_REQUEST
        );
    }

    #[actix_rt::test]
    async fn test_list_shared_files_deduplicates_skips_trashed_and_requires_header() {
        let env = TestEnv::new().await;
        let app = init_test_app!(env);

        let owner = Uuid::new_v4();
        let recipient = Uuid::new_v4();
        let active1 = seed_file(&env, owner, "active1.txt", None, false).await;
        let active2 = seed_file(&env, owner, "active2.txt", None, false).await;
        let trashed = seed_file(&env, owner, "trashed.txt", None, true).await;
        let missing_file_id = Uuid::new_v4();

        // Duplicate share records for active1 + share for active2 + trashed + dangling file
        for fid in [
            active1.id,
            active1.id,
            active2.id,
            trashed.id,
            missing_file_id,
        ] {
            env.meta
                .put_share(&FileShare {
                    id: Uuid::new_v4(),
                    file_id: fid,
                    shared_with: recipient,
                    permission: SharePermission::Viewer,
                    shared_by: owner,
                    created_at: Utc::now(),
                })
                .await
                .unwrap();
        }

        // Missing X-User-ID header -> 400
        let req = test::TestRequest::get()
            .uri("/api/v1/files/shared")
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::BAD_REQUEST
        );

        // With X-User-ID + pagination -> total 2 (deduplicated, trashed & missing excluded)
        let req = test::TestRequest::get()
            .uri("/api/v1/files/shared?page=1&page_size=1")
            .insert_header(("X-User-ID", recipient.to_string()))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let parsed: Value = test::read_body_json(resp).await;
        assert_eq!(parsed["total"], 2);
        assert_eq!(parsed["page"], 1);
        assert_eq!(parsed["page_size"], 1);
        assert_eq!(parsed["files"].as_array().unwrap().len(), 1);
    }

    // ── Area 3: File lifecycle operations ──────────────────────────────────

    #[actix_rt::test]
    async fn test_file_lifecycle_trash_restore_move_rename_download_delete() {
        let env = TestEnv::new().await;
        let app = init_test_app!(env);

        let owner = Uuid::new_v4();
        let recipient = Uuid::new_v4();
        let folder_id = Uuid::new_v4();
        let file = seed_file(&env, owner, "draft.txt", None, false).await;

        // Add a share so get_file_metadata exercises shared_with lookup
        env.meta
            .put_share(&FileShare {
                id: Uuid::new_v4(),
                file_id: file.id,
                shared_with: recipient,
                permission: SharePermission::Editor,
                shared_by: owner,
                created_at: Utc::now(),
            })
            .await
            .unwrap();

        // 1. Get file metadata -> includes file + shared_with
        let req = test::TestRequest::get()
            .uri(&format!("/api/v1/files/{}", file.id))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let detail: Value = test::read_body_json(resp).await;
        assert_eq!(detail["name"], "draft.txt");
        assert_eq!(detail["shared_with"].as_array().unwrap().len(), 1);

        // 2. List versions -> returns version 1
        let req = test::TestRequest::get()
            .uri(&format!("/api/v1/files/{}/versions", file.id))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let versions: Value = test::read_body_json(resp).await;
        assert_eq!(versions["versions"].as_array().unwrap().len(), 1);

        // 3. Download file -> presigned URL with 3600s expiry
        let req = test::TestRequest::get()
            .uri(&format!("/api/v1/files/{}/download", file.id))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let dl: Value = test::read_body_json(resp).await;
        assert_eq!(dl["expires_in_secs"], 3600);
        assert!(dl["url"].as_str().unwrap().contains(&file.s3_key));

        // 4. Move file into folder and back to root
        let req = test::TestRequest::put()
            .uri(&format!("/api/v1/files/{}/move", file.id))
            .set_json(json!({ "folder_id": folder_id }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let moved: Value = test::read_body_json(resp).await;
        assert_eq!(moved["folder_id"], folder_id.to_string());

        let req = test::TestRequest::put()
            .uri(&format!("/api/v1/files/{}/move", file.id))
            .set_json(json!({ "folder_id": null }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let moved_root: Value = test::read_body_json(resp).await;
        assert!(moved_root["folder_id"].is_null());

        // 5. Rename file (valid + blank name validation)
        let req = test::TestRequest::patch()
            .uri(&format!("/api/v1/files/{}/rename", file.id))
            .set_json(json!({ "name": "   " }))
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::BAD_REQUEST
        );

        let req = test::TestRequest::patch()
            .uri(&format!("/api/v1/files/{}/rename", file.id))
            .set_json(json!({ "name": "  final.txt  " }))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let renamed: Value = test::read_body_json(resp).await;
        assert_eq!(renamed["name"], "final.txt");

        // 6. Trash file -> is_trashed=true + visible in list_trashed
        let req = test::TestRequest::post()
            .uri(&format!("/api/v1/files/{}/trash", file.id))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let trashed: Value = test::read_body_json(resp).await;
        assert_eq!(trashed["is_trashed"], true);

        let req = test::TestRequest::get()
            .uri("/api/v1/files/trash")
            .insert_header(("X-User-ID", owner.to_string()))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let trash_list: Value = test::read_body_json(resp).await;
        assert_eq!(trash_list["total"], 1);

        // 7. Restore file -> is_trashed=false
        let req = test::TestRequest::post()
            .uri(&format!("/api/v1/files/{}/restore", file.id))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let restored: Value = test::read_body_json(resp).await;
        assert_eq!(restored["is_trashed"], false);

        // 8. Delete file -> 204 No Content, removes DynamoDB metadata & S3 object
        let req = test::TestRequest::delete()
            .uri(&format!("/api/v1/files/{}", file.id))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::NO_CONTENT);
        assert!(env.meta.get_file(&file.id).await.is_err());
        assert!(env.s3.download_object(&file.s3_key).await.is_err());

        // Verify all lifecycle events were emitted
        let event_types: Vec<String> = env
            .state
            .published_events()
            .iter()
            .map(|e| e.message.clone())
            .collect();
        assert!(event_types.iter().any(|m| m.contains("file_moved")));
        assert!(event_types.iter().any(|m| m.contains("file_updated")));
        assert!(event_types.iter().any(|m| m.contains("file_trashed")));
        assert!(event_types.iter().any(|m| m.contains("file_restored")));
        assert!(event_types.iter().any(|m| m.contains("file_deleted")));
    }

    #[actix_rt::test]
    async fn test_file_lifecycle_not_found_and_invalid_uuid_errors() {
        let env = TestEnv::new().await;
        let app = init_test_app!(env);
        let missing = Uuid::new_v4();

        // Missing file -> 404 FileNotFound across lifecycle endpoints
        let req = test::TestRequest::post()
            .uri(&format!("/api/v1/files/{missing}/trash"))
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::NOT_FOUND
        );

        let req = test::TestRequest::post()
            .uri(&format!("/api/v1/files/{missing}/restore"))
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::NOT_FOUND
        );

        let req = test::TestRequest::put()
            .uri(&format!("/api/v1/files/{missing}/move"))
            .set_json(json!({ "folder_id": null }))
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::NOT_FOUND
        );

        let req = test::TestRequest::patch()
            .uri(&format!("/api/v1/files/{missing}/rename"))
            .set_json(json!({ "name": "new.txt" }))
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::NOT_FOUND
        );

        let req = test::TestRequest::get()
            .uri(&format!("/api/v1/files/{missing}/download"))
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::NOT_FOUND
        );

        let req = test::TestRequest::delete()
            .uri(&format!("/api/v1/files/{missing}"))
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::NOT_FOUND
        );

        // Invalid UUIDs -> 400 BadRequest across endpoints
        for req in [
            test::TestRequest::get()
                .uri("/api/v1/files/bad")
                .to_request(),
            test::TestRequest::delete()
                .uri("/api/v1/files/bad")
                .to_request(),
            test::TestRequest::get()
                .uri("/api/v1/files/bad/download")
                .to_request(),
            test::TestRequest::get()
                .uri("/api/v1/files/bad/versions")
                .to_request(),
            test::TestRequest::post()
                .uri("/api/v1/files/bad/trash")
                .to_request(),
            test::TestRequest::post()
                .uri("/api/v1/files/bad/restore")
                .to_request(),
            test::TestRequest::put()
                .uri("/api/v1/files/bad/move")
                .set_json(json!({ "folder_id": null }))
                .to_request(),
            test::TestRequest::patch()
                .uri("/api/v1/files/bad/rename")
                .set_json(json!({ "name": "x.txt" }))
                .to_request(),
        ] {
            assert_eq!(
                test::call_service(&app, req).await.status(),
                StatusCode::BAD_REQUEST
            );
        }
    }

    #[actix_rt::test]
    async fn test_list_files_list_activity_and_resolve_owner_id_precedence() {
        let env = TestEnv::new().await;
        let app = init_test_app!(env);

        let owner_a = Uuid::new_v4();
        let owner_b = Uuid::new_v4();
        let recipient = Uuid::new_v4();
        let folder_id = Uuid::new_v4();

        let f1 = seed_file(&env, owner_a, "alpha.txt", Some(folder_id), false).await;
        let _f2 = seed_file(&env, owner_a, "trashed.txt", None, true).await;
        let _f3 = seed_file(&env, owner_b, "other.txt", None, false).await;

        env.meta
            .put_share(&FileShare {
                id: Uuid::new_v4(),
                file_id: f1.id,
                shared_with: recipient,
                permission: SharePermission::Viewer,
                shared_by: owner_a,
                created_at: Utc::now(),
            })
            .await
            .unwrap();

        // X-User-ID header overrides query owner_id (cannot spoof owner_b)
        let req = test::TestRequest::get()
            .uri(&format!(
                "/api/v1/files?owner_id={owner_b}&folder_id={folder_id}&page=1&page_size=10"
            ))
            .insert_header(("X-User-ID", owner_a.to_string()))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let listed: Value = test::read_body_json(resp).await;
        assert_eq!(listed["total"], 1);
        assert_eq!(listed["files"][0]["id"], f1.id.to_string());

        // include_trashed=true returns both active and trashed files for owner_a
        let req = test::TestRequest::get()
            .uri("/api/v1/files?include_trashed=true")
            .insert_header(("X-User-ID", owner_a.to_string()))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let all_a: Value = test::read_body_json(resp).await;
        assert_eq!(all_a["total"], 2);

        // list_activity requires X-User-ID header -> 400 when missing
        let req = test::TestRequest::get()
            .uri("/api/v1/files/activity")
            .to_request();
        assert_eq!(
            test::call_service(&app, req).await.status(),
            StatusCode::BAD_REQUEST
        );

        // list_activity combines upload + share items and applies limit
        let req = test::TestRequest::get()
            .uri("/api/v1/files/activity?limit=2")
            .insert_header(("X-User-ID", owner_a.to_string()))
            .to_request();
        let resp = test::call_service(&app, req).await;
        assert_eq!(resp.status(), StatusCode::OK);
        let activity: Value = test::read_body_json(resp).await;
        assert_eq!(activity["items"].as_array().unwrap().len(), 2);

        // Direct unit check on resolve_owner_id precedence
        let req_both = test::TestRequest::get()
            .insert_header(("X-User-ID", owner_a.to_string()))
            .to_http_request();
        assert_eq!(resolve_owner_id(&req_both, Some(owner_b)), Some(owner_a));

        let req_invalid_header = test::TestRequest::get()
            .insert_header(("X-User-ID", "not-a-uuid"))
            .to_http_request();
        assert_eq!(
            resolve_owner_id(&req_invalid_header, Some(owner_b)),
            Some(owner_b)
        );

        let req_none = test::TestRequest::get().to_http_request();
        assert_eq!(resolve_owner_id(&req_none, None), None);
    }
}
