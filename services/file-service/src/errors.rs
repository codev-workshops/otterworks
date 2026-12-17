use actix_web::{HttpResponse, ResponseError};
use std::fmt;

#[derive(Debug, thiserror::Error)]
pub enum ServiceError {
    #[error("File not found: {0}")]
    FileNotFound(String),

    #[error("Folder not found: {0}")]
    FolderNotFound(String),

    #[error("Version not found: {0}")]
    VersionNotFound(String),

    #[error("Share not found: {0}")]
    ShareNotFound(String),

    #[error("Bad request: {0}")]
    BadRequest(String),

    #[error("File too large: max {max_bytes} bytes, got {actual_bytes} bytes")]
    FileTooLarge { max_bytes: u64, actual_bytes: u64 },

    #[error("Unauthorized: {0}")]
    Unauthorized(String),

    #[error("Forbidden: {0}")]
    Forbidden(String),

    #[error("S3 error: {0}")]
    S3Error(String),

    #[error("DynamoDB error: {0}")]
    DynamoError(String),

    #[error("SNS error: {0}")]
    SnsError(String),

    #[error("Internal error: {0}")]
    Internal(String),
}

impl ResponseError for ServiceError {
    fn error_response(&self) -> HttpResponse {
        let (status, error_type) = match self {
            ServiceError::FileNotFound(_) => {
                (actix_web::http::StatusCode::NOT_FOUND, "file_not_found")
            }
            ServiceError::FolderNotFound(_) => {
                (actix_web::http::StatusCode::NOT_FOUND, "folder_not_found")
            }
            ServiceError::VersionNotFound(_) => {
                (actix_web::http::StatusCode::NOT_FOUND, "version_not_found")
            }
            ServiceError::ShareNotFound(_) => {
                (actix_web::http::StatusCode::NOT_FOUND, "share_not_found")
            }
            ServiceError::BadRequest(_) => {
                (actix_web::http::StatusCode::BAD_REQUEST, "bad_request")
            }
            ServiceError::FileTooLarge { .. } => (
                actix_web::http::StatusCode::PAYLOAD_TOO_LARGE,
                "file_too_large",
            ),
            ServiceError::Unauthorized(_) => {
                (actix_web::http::StatusCode::UNAUTHORIZED, "unauthorized")
            }
            ServiceError::Forbidden(_) => (actix_web::http::StatusCode::FORBIDDEN, "forbidden"),
            ServiceError::S3Error(_) => (
                actix_web::http::StatusCode::INTERNAL_SERVER_ERROR,
                "storage_error",
            ),
            ServiceError::DynamoError(_) => (
                actix_web::http::StatusCode::INTERNAL_SERVER_ERROR,
                "metadata_error",
            ),
            ServiceError::SnsError(_) => (
                actix_web::http::StatusCode::INTERNAL_SERVER_ERROR,
                "event_error",
            ),
            ServiceError::Internal(_) => (
                actix_web::http::StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
            ),
        };

        HttpResponse::build(status).json(ErrorResponse {
            error: error_type.to_string(),
            message: self.to_string(),
        })
    }
}

#[derive(Debug, serde::Serialize)]
pub struct ErrorResponse {
    pub error: String,
    pub message: String,
}

impl fmt::Display for ErrorResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.error, self.message)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use actix_web::body::to_bytes;
    use actix_web::http::StatusCode;
    use serde_json::Value;

    #[actix_rt::test]
    async fn test_all_service_error_variants_map_status_and_json_body() {
        let cases: Vec<(ServiceError, StatusCode, &str, &str)> = vec![
            (
                ServiceError::FileNotFound("f-1".into()),
                StatusCode::NOT_FOUND,
                "file_not_found",
                "File not found: f-1",
            ),
            (
                ServiceError::FolderNotFound("d-1".into()),
                StatusCode::NOT_FOUND,
                "folder_not_found",
                "Folder not found: d-1",
            ),
            (
                ServiceError::VersionNotFound("v-1".into()),
                StatusCode::NOT_FOUND,
                "version_not_found",
                "Version not found: v-1",
            ),
            (
                ServiceError::ShareNotFound("s-1".into()),
                StatusCode::NOT_FOUND,
                "share_not_found",
                "Share not found: s-1",
            ),
            (
                ServiceError::BadRequest("invalid input".into()),
                StatusCode::BAD_REQUEST,
                "bad_request",
                "Bad request: invalid input",
            ),
            (
                ServiceError::FileTooLarge {
                    max_bytes: 1024,
                    actual_bytes: 2048,
                },
                StatusCode::PAYLOAD_TOO_LARGE,
                "file_too_large",
                "File too large: max 1024 bytes, got 2048 bytes",
            ),
            (
                ServiceError::Unauthorized("missing token".into()),
                StatusCode::UNAUTHORIZED,
                "unauthorized",
                "Unauthorized: missing token",
            ),
            (
                ServiceError::Forbidden("access denied".into()),
                StatusCode::FORBIDDEN,
                "forbidden",
                "Forbidden: access denied",
            ),
            (
                ServiceError::S3Error("NoSuchBucket".into()),
                StatusCode::INTERNAL_SERVER_ERROR,
                "storage_error",
                "S3 error: NoSuchBucket",
            ),
            (
                ServiceError::DynamoError("ProvisionedThroughputExceeded".into()),
                StatusCode::INTERNAL_SERVER_ERROR,
                "metadata_error",
                "DynamoDB error: ProvisionedThroughputExceeded",
            ),
            (
                ServiceError::SnsError("TopicNotFound".into()),
                StatusCode::INTERNAL_SERVER_ERROR,
                "event_error",
                "SNS error: TopicNotFound",
            ),
            (
                ServiceError::Internal("unexpected".into()),
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal_error",
                "Internal error: unexpected",
            ),
        ];

        for (err, expected_status, expected_type, expected_msg) in cases {
            let resp = err.error_response();
            assert_eq!(resp.status(), expected_status);
            let body = to_bytes(resp.into_body()).await.unwrap();
            let parsed: Value = serde_json::from_slice(&body).unwrap();
            assert_eq!(parsed["error"], expected_type);
            assert_eq!(parsed["message"], expected_msg);
        }
    }

    #[test]
    fn test_error_response_display() {
        let resp = ErrorResponse {
            error: "bad_request".into(),
            message: "Bad request: missing id".into(),
        };
        assert_eq!(resp.to_string(), "bad_request: Bad request: missing id");
    }
}
