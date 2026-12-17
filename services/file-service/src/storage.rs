use aws_sdk_s3::presigning::PresigningConfig;
use bytes::Bytes;
use std::time::Duration;

use crate::config::AwsConfig;
use crate::errors::ServiceError;

/// S3 client for file blob operations.
#[derive(Clone)]
pub struct S3Client {
    pub client: aws_sdk_s3::Client,
    pub bucket: String,
}

impl S3Client {
    pub async fn new(config: &AwsConfig) -> Self {
        let mut aws_config_builder = aws_config::defaults(aws_config::BehaviorVersion::latest())
            .region(aws_config::Region::new(config.region.clone()));

        if let Some(endpoint) = &config.endpoint_url {
            aws_config_builder = aws_config_builder.endpoint_url(endpoint);
        }

        let aws_config = aws_config_builder.load().await;
        let s3_config = aws_sdk_s3::config::Builder::from(&aws_config)
            .force_path_style(true)
            .build();
        let client = aws_sdk_s3::Client::from_conf(s3_config);

        Self {
            client,
            bucket: config.s3_bucket.clone(),
        }
    }

    /// Upload file content to S3.
    pub async fn upload_object(
        &self,
        key: &str,
        body: Bytes,
        content_type: &str,
    ) -> Result<(), ServiceError> {
        self.client
            .put_object()
            .bucket(&self.bucket)
            .key(key)
            .body(body.into())
            .content_type(content_type)
            .send()
            .await
            .map_err(|e| ServiceError::S3Error(format!("upload failed: {e}")))?;

        tracing::info!(key = %key, bucket = %self.bucket, "Uploaded object to S3");
        Ok(())
    }

    /// Download file content from S3.
    pub async fn download_object(&self, key: &str) -> Result<Bytes, ServiceError> {
        let resp = self
            .client
            .get_object()
            .bucket(&self.bucket)
            .key(key)
            .send()
            .await
            .map_err(|e| ServiceError::S3Error(format!("download failed: {e}")))?;

        let body = resp
            .body
            .collect()
            .await
            .map_err(|e| ServiceError::S3Error(format!("body read failed: {e}")))?;

        Ok(body.into_bytes())
    }

    /// Generate a presigned download URL.
    pub async fn presigned_download_url(
        &self,
        key: &str,
        expires_in_secs: u64,
    ) -> Result<String, ServiceError> {
        let presigning = PresigningConfig::expires_in(Duration::from_secs(expires_in_secs))
            .map_err(|e| ServiceError::S3Error(format!("presign config error: {e}")))?;

        let presigned = self
            .client
            .get_object()
            .bucket(&self.bucket)
            .key(key)
            .presigned(presigning)
            .await
            .map_err(|e| ServiceError::S3Error(format!("presign failed: {e}")))?;

        Ok(presigned.uri().to_string())
    }

    /// Delete an object from S3.
    pub async fn delete_object(&self, key: &str) -> Result<(), ServiceError> {
        self.client
            .delete_object()
            .bucket(&self.bucket)
            .key(key)
            .send()
            .await
            .map_err(|e| ServiceError::S3Error(format!("delete failed: {e}")))?;

        tracing::info!(key = %key, "Deleted object from S3");
        Ok(())
    }

    /// Copy an object within S3 (used for versioning).
    pub async fn copy_object(&self, source_key: &str, dest_key: &str) -> Result<(), ServiceError> {
        let copy_source = format!("{}/{}", self.bucket, source_key);
        self.client
            .copy_object()
            .bucket(&self.bucket)
            .copy_source(&copy_source)
            .key(dest_key)
            .send()
            .await
            .map_err(|e| ServiceError::S3Error(format!("copy failed: {e}")))?;

        tracing::info!(source = %source_key, dest = %dest_key, "Copied object in S3");
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::TestEnv;
    use std::sync::atomic::Ordering;

    #[actix_rt::test]
    async fn test_s3_upload_download_copy_delete_roundtrip() {
        let env = TestEnv::new().await;

        let payload = Bytes::from_static(b"hello otterworks storage");
        env.s3
            .upload_object("files/u1/doc.txt", payload.clone(), "text/plain")
            .await
            .expect("upload should succeed");

        let downloaded = env
            .s3
            .download_object("files/u1/doc.txt")
            .await
            .expect("download should succeed");
        assert_eq!(downloaded, payload);

        env.s3
            .copy_object("files/u1/doc.txt", "files/u1/doc-v2.txt")
            .await
            .expect("copy should succeed");
        let copied = env
            .s3
            .download_object("files/u1/doc-v2.txt")
            .await
            .expect("copied object should be downloadable");
        assert_eq!(copied, payload);

        env.s3
            .delete_object("files/u1/doc.txt")
            .await
            .expect("delete should succeed");
        let err = env
            .s3
            .download_object("files/u1/doc.txt")
            .await
            .expect_err("deleted object should return error");
        assert!(matches!(err, ServiceError::S3Error(msg) if msg.contains("download failed")));
    }

    #[actix_rt::test]
    async fn test_s3_presigned_download_url_success_and_invalid_expiry() {
        let env = TestEnv::new().await;

        let url = env
            .s3
            .presigned_download_url("files/u1/report.pdf", 3600)
            .await
            .expect("presign should succeed");
        assert!(url.starts_with(&env.aws_endpoint));
        assert!(url.contains("/otterworks-files/files/u1/report.pdf"));
        assert!(url.contains("X-Amz-Signature="));
        assert!(url.contains("X-Amz-Expires=3600"));

        // S3 presigned URLs cannot exceed 7 days (604800s)
        let err = env
            .s3
            .presigned_download_url("files/u1/report.pdf", 604_801)
            .await
            .expect_err("expiry over 7 days should fail");
        assert!(matches!(err, ServiceError::S3Error(msg) if msg.contains("presign config error")));
    }

    #[actix_rt::test]
    async fn test_s3_operations_map_errors_to_s3_error() {
        let env = TestEnv::new().await;

        // Copy from missing source key -> 404 -> S3Error
        let copy_err = env
            .s3
            .copy_object("files/missing", "files/dest")
            .await
            .expect_err("copy missing source should fail");
        assert!(matches!(copy_err, ServiceError::S3Error(msg) if msg.contains("copy failed")));

        // Force S3 backend errors for upload, download, delete
        env.state.s3_fail.store(true, Ordering::SeqCst);

        let upload_err = env
            .s3
            .upload_object("files/fail.txt", Bytes::from_static(b"x"), "text/plain")
            .await
            .expect_err("upload should fail");
        assert!(matches!(upload_err, ServiceError::S3Error(msg) if msg.contains("upload failed")));

        let delete_err = env
            .s3
            .delete_object("files/fail.txt")
            .await
            .expect_err("delete should fail");
        assert!(matches!(delete_err, ServiceError::S3Error(msg) if msg.contains("delete failed")));
    }
}
