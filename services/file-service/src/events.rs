use chrono::Utc;
use serde::Serialize;
use uuid::Uuid;

use aws_sdk_sns::types::MessageAttributeValue;

use crate::config::SnsConfig;
use crate::errors::ServiceError;
use crate::models::SharePermission;

/// Publisher for file-service domain events via SNS.
#[derive(Clone)]
pub struct EventPublisher {
    client: aws_sdk_sns::Client,
    topic_arn: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FileEvent {
    pub event_type: String,
    pub file_id: String,
    pub owner_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub folder_id: Option<String>,
    #[serde(rename = "sharedWithUserId", skip_serializing_if = "Option::is_none")]
    pub shared_with: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permission: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deleted_by: Option<String>,
    pub timestamp: String,
    #[serde(rename = "fileName", skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mime_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub size_bytes: Option<u64>,
}

impl EventPublisher {
    pub async fn new(sns_config: &SnsConfig, aws_config: &crate::config::AwsConfig) -> Self {
        let mut aws_cfg_builder = aws_config::defaults(aws_config::BehaviorVersion::latest())
            .region(aws_config::Region::new(aws_config.region.clone()));

        if let Some(endpoint) = &aws_config.endpoint_url {
            aws_cfg_builder = aws_cfg_builder.endpoint_url(endpoint);
        }

        let aws_cfg = aws_cfg_builder.load().await;
        let client = aws_sdk_sns::Client::new(&aws_cfg);

        Self {
            client,
            topic_arn: sns_config.topic_arn.clone(),
        }
    }

    async fn publish(&self, event: &FileEvent) -> Result<(), ServiceError> {
        let topic_arn = match &self.topic_arn {
            Some(arn) => arn,
            None => {
                tracing::debug!("SNS topic not configured, skipping event publish");
                return Ok(());
            }
        };

        let message =
            serde_json::to_string(event).map_err(|e| ServiceError::Internal(e.to_string()))?;

        let event_type_attribute = MessageAttributeValue::builder()
            .data_type("String")
            .string_value(&event.event_type)
            .build()
            .map_err(|e| ServiceError::Internal(e.to_string()))?;
        let mut req = self
            .client
            .publish()
            .topic_arn(topic_arn)
            .message(&message)
            .message_attributes("eventType", event_type_attribute);

        // message_group_id and message_deduplication_id are only valid for FIFO topics
        if topic_arn.ends_with(".fifo") {
            let dedup_id = format!("{}_{}", event.file_id, event.timestamp);
            req = req
                .message_group_id(&event.event_type)
                .message_deduplication_id(&dedup_id);
        }

        req.send()
            .await
            .map_err(|e| ServiceError::SnsError(e.to_string()))?;

        tracing::info!(
            event_type = %event.event_type,
            file_id = %event.file_id,
            "Published event to SNS"
        );
        Ok(())
    }

    pub async fn file_uploaded(
        &self,
        file_id: &Uuid,
        owner_id: &Uuid,
        folder_id: Option<&Uuid>,
        name: &str,
        mime_type: &str,
        size_bytes: u64,
    ) -> Result<(), ServiceError> {
        self.publish(&FileEvent::uploaded(
            file_id, owner_id, folder_id, name, mime_type, size_bytes,
        ))
        .await
    }

    pub async fn file_deleted(
        &self,
        file_id: &Uuid,
        owner_id: &Uuid,
        deleted_by: &Uuid,
    ) -> Result<(), ServiceError> {
        self.publish(&FileEvent::deleted(file_id, owner_id, deleted_by))
            .await
    }

    pub async fn file_shared(
        &self,
        file_id: &Uuid,
        owner_id: &Uuid,
        shared_with: &Uuid,
        permission: &SharePermission,
    ) -> Result<(), ServiceError> {
        self.publish(&FileEvent::shared(
            file_id,
            owner_id,
            shared_with,
            permission,
        ))
        .await
    }

    pub async fn file_trashed(&self, file_id: &Uuid, owner_id: &Uuid) -> Result<(), ServiceError> {
        self.publish(&FileEvent::trashed(file_id, owner_id)).await
    }

    pub async fn file_restored(
        &self,
        file_id: &Uuid,
        owner_id: &Uuid,
        folder_id: Option<&Uuid>,
        name: &str,
        mime_type: &str,
        size_bytes: u64,
    ) -> Result<(), ServiceError> {
        self.publish(&FileEvent::restored(
            file_id, owner_id, folder_id, name, mime_type, size_bytes,
        ))
        .await
    }

    pub async fn file_updated(
        &self,
        file_id: &Uuid,
        owner_id: &Uuid,
        folder_id: Option<&Uuid>,
        name: &str,
        mime_type: &str,
        size_bytes: u64,
    ) -> Result<(), ServiceError> {
        self.publish(&FileEvent::updated(
            file_id, owner_id, folder_id, name, mime_type, size_bytes,
        ))
        .await
    }

    pub async fn file_moved(
        &self,
        file_id: &Uuid,
        owner_id: &Uuid,
        folder_id: Option<&Uuid>,
    ) -> Result<(), ServiceError> {
        self.publish(&FileEvent::moved(file_id, owner_id, folder_id))
            .await
    }
}

impl FileEvent {
    fn base(event_type: &str, file_id: &Uuid, owner_id: &Uuid) -> Self {
        Self {
            event_type: event_type.into(),
            file_id: file_id.to_string(),
            owner_id: owner_id.to_string(),
            folder_id: None,
            shared_with: None,
            permission: None,
            deleted_by: None,
            timestamp: Utc::now().to_rfc3339(),
            name: None,
            mime_type: None,
            size_bytes: None,
        }
    }

    fn with_metadata(
        mut self,
        folder_id: Option<&Uuid>,
        name: &str,
        mime_type: &str,
        size_bytes: u64,
    ) -> Self {
        self.folder_id = folder_id.map(|f| f.to_string());
        self.name = Some(name.to_string());
        self.mime_type = Some(mime_type.to_string());
        self.size_bytes = Some(size_bytes);
        self
    }

    pub fn uploaded(
        file_id: &Uuid,
        owner_id: &Uuid,
        folder_id: Option<&Uuid>,
        name: &str,
        mime_type: &str,
        size_bytes: u64,
    ) -> Self {
        Self {
            event_type: "file_uploaded".into(),
            ..Self::base("", file_id, owner_id)
        }
        .with_metadata(folder_id, name, mime_type, size_bytes)
    }

    pub fn deleted(file_id: &Uuid, owner_id: &Uuid, deleted_by: &Uuid) -> Self {
        Self {
            event_type: "file_deleted".into(),
            deleted_by: Some(deleted_by.to_string()),
            ..Self::base("", file_id, owner_id)
        }
    }

    pub fn shared(
        file_id: &Uuid,
        owner_id: &Uuid,
        shared_with: &Uuid,
        permission: &SharePermission,
    ) -> Self {
        Self {
            event_type: "file_shared".into(),
            shared_with: Some(shared_with.to_string()),
            permission: Some(permission.to_string()),
            ..Self::base("", file_id, owner_id)
        }
    }

    pub fn trashed(file_id: &Uuid, owner_id: &Uuid) -> Self {
        Self {
            event_type: "file_trashed".into(),
            ..Self::base("", file_id, owner_id)
        }
    }

    pub fn restored(
        file_id: &Uuid,
        owner_id: &Uuid,
        folder_id: Option<&Uuid>,
        name: &str,
        mime_type: &str,
        size_bytes: u64,
    ) -> Self {
        Self {
            event_type: "file_restored".into(),
            ..Self::base("", file_id, owner_id)
        }
        .with_metadata(folder_id, name, mime_type, size_bytes)
    }

    pub fn updated(
        file_id: &Uuid,
        owner_id: &Uuid,
        folder_id: Option<&Uuid>,
        name: &str,
        mime_type: &str,
        size_bytes: u64,
    ) -> Self {
        Self {
            event_type: "file_updated".into(),
            ..Self::base("", file_id, owner_id)
        }
        .with_metadata(folder_id, name, mime_type, size_bytes)
    }

    pub fn moved(file_id: &Uuid, owner_id: &Uuid, folder_id: Option<&Uuid>) -> Self {
        Self {
            event_type: "file_moved".into(),
            folder_id: folder_id.map(|f| f.to_string()),
            ..Self::base("", file_id, owner_id)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_file_event_serialization() {
        let event = FileEvent {
            event_type: "file_uploaded".into(),
            file_id: Uuid::new_v4().to_string(),
            owner_id: Uuid::new_v4().to_string(),
            folder_id: None,
            shared_with: None,
            permission: None,
            deleted_by: None,
            timestamp: Utc::now().to_rfc3339(),
            name: Some("test.txt".to_string()),
            mime_type: Some("text/plain".to_string()),
            size_bytes: Some(100),
        };
        let json = serde_json::to_string(&event).unwrap();
        assert!(json.contains("file_uploaded"));
        assert!(json.contains("eventType"));
        assert!(json.contains("fileId"));
        assert!(json.contains("ownerId"));
    }

    #[test]
    fn test_file_event_with_folder() {
        let folder = Uuid::new_v4();
        let event = FileEvent {
            event_type: "file_moved".into(),
            file_id: Uuid::new_v4().to_string(),
            owner_id: Uuid::new_v4().to_string(),
            folder_id: Some(folder.to_string()),
            shared_with: None,
            permission: None,
            deleted_by: None,
            timestamp: Utc::now().to_rfc3339(),
            name: None,
            mime_type: None,
            size_bytes: None,
        };
        let json = serde_json::to_string(&event).unwrap();
        assert!(json.contains(&folder.to_string()));
        assert!(json.contains("folderId"));
    }

    mod contract {
        use super::*;
        use serde_json::Value;

        const SCHEMA: &str = include_str!("../../../shared/events/schemas/file-events.json");

        fn assert_conforms(event: &FileEvent) -> Value {
            let instance = serde_json::to_value(event).unwrap();
            let schema: Value = serde_json::from_str(SCHEMA).unwrap();
            let event_type = instance["eventType"].as_str().unwrap().to_string();
            let definition = schema["definitions"]
                .as_object()
                .unwrap()
                .values()
                .find(|d| d["properties"]["eventType"]["const"] == event_type.as_str())
                .unwrap_or_else(|| panic!("{event_type} is not defined in file-events.json"))
                .clone();
            let compiled = jsonschema::JSONSchema::options()
                .with_draft(jsonschema::Draft::Draft7)
                .should_validate_formats(true)
                .compile(&definition)
                .unwrap();
            if let Err(errors) = compiled.validate(&instance) {
                let messages: Vec<String> = errors
                    .map(|e| format!("{}: {e}", e.instance_path))
                    .collect();
                panic!("{event_type} violates file-events.json: {messages:?}\n{instance}");
            }
            instance
        }

        #[test]
        fn file_uploaded_conforms() {
            let event = assert_conforms(&FileEvent::uploaded(
                &Uuid::new_v4(),
                &Uuid::new_v4(),
                None,
                "report.pdf",
                "application/pdf",
                42,
            ));
            assert_eq!(event["fileName"], "report.pdf");
            assert!(event.get("name").is_none());
        }

        #[test]
        fn file_uploaded_into_folder_conforms() {
            assert_conforms(&FileEvent::uploaded(
                &Uuid::new_v4(),
                &Uuid::new_v4(),
                Some(&Uuid::new_v4()),
                "a.txt",
                "text/plain",
                1,
            ));
        }

        #[test]
        fn file_shared_conforms_with_permission() {
            let event = assert_conforms(&FileEvent::shared(
                &Uuid::new_v4(),
                &Uuid::new_v4(),
                &Uuid::new_v4(),
                &SharePermission::Editor,
            ));
            assert_eq!(event["permission"], "editor");
        }

        #[test]
        fn file_deleted_conforms_with_deleted_by() {
            let actor = Uuid::new_v4();
            let event = assert_conforms(&FileEvent::deleted(
                &Uuid::new_v4(),
                &Uuid::new_v4(),
                &actor,
            ));
            assert_eq!(event["deletedBy"], actor.to_string());
        }

        #[test]
        fn file_lifecycle_events_conform() {
            let (file, owner) = (Uuid::new_v4(), Uuid::new_v4());
            assert_conforms(&FileEvent::trashed(&file, &owner));
            assert_conforms(&FileEvent::restored(
                &file,
                &owner,
                None,
                "a",
                "text/plain",
                1,
            ));
            assert_conforms(&FileEvent::updated(
                &file,
                &owner,
                None,
                "b",
                "text/plain",
                1,
            ));
            assert_conforms(&FileEvent::moved(&file, &owner, Some(&Uuid::new_v4())));
            assert_conforms(&FileEvent::moved(&file, &owner, None));
        }
    }
}
