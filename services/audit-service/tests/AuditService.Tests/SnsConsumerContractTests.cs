using System.Text.Json;
using OtterWorks.AuditService.Services;

namespace AuditService.Tests;

/// <summary>
/// Consumer contract: canonical events from shared/events/schemas/ must map to
/// audit rows carrying the real actor and entity, never "system"/"unknown".
/// </summary>
public class SnsConsumerContractTests
{
    private const string Owner = "6f1c2b0e-0000-4000-8000-000000000001";
    private const string Collaborator = "6f1c2b0e-0000-4000-8000-000000000002";
    private const string FileId = "6f1c2b0e-0000-4000-8000-0000000000f1";
    private const string DocumentId = "6f1c2b0e-0000-4000-8000-0000000000d1";
    private const string Timestamp = "2026-01-01T00:00:00+00:00";

    private static string Wrap(object inner) =>
        JsonSerializer.Serialize(new
        {
            Type = "Notification",
            MessageId = "sns-1",
            TopicArn = "arn:aws:sns:us-east-1:000000000000:otterworks-events",
            Message = JsonSerializer.Serialize(inner),
        });

    [Fact]
    public void FileShared_CapturesPermissionAndActor()
    {
        var row = SnsConsumer.MapMessage(Wrap(new
        {
            eventType = "file_shared",
            fileId = FileId,
            ownerId = Owner,
            sharedWithUserId = Collaborator,
            permission = "editor",
            timestamp = Timestamp,
        }), "m-1");

        Assert.NotNull(row);
        Assert.Equal(Owner, row!.UserId);
        Assert.Equal("share", row.Action);
        Assert.Equal("file", row.ResourceType);
        Assert.Equal(FileId, row.ResourceId);
        Assert.Equal(Collaborator, row.Details!["sharedWithUserId"]);
        Assert.Equal("editor", row.Details["permission"]);
    }

    [Fact]
    public void FileDeleted_UsesDeletedByAsActor()
    {
        var row = SnsConsumer.MapMessage(Wrap(new
        {
            eventType = "file_deleted",
            fileId = FileId,
            ownerId = Owner,
            deletedBy = Collaborator,
            timestamp = Timestamp,
        }), "m-2");

        Assert.NotNull(row);
        Assert.Equal(Collaborator, row!.UserId);
        Assert.Equal("delete", row.Action);
        Assert.Equal("file", row.ResourceType);
        Assert.Equal(FileId, row.ResourceId);
    }

    [Fact]
    public void DocumentEdited_UsesEditedByAsActor()
    {
        var row = SnsConsumer.MapMessage(Wrap(new
        {
            eventType = "document_edited",
            documentId = DocumentId,
            ownerId = Owner,
            editedBy = Collaborator,
            versionNumber = 3,
            wordCount = 12,
            timestamp = Timestamp,
        }), "m-3");

        Assert.NotNull(row);
        Assert.Equal(Collaborator, row!.UserId);
        Assert.Equal("update", row.Action);
        Assert.Equal("document", row.ResourceType);
        Assert.Equal(DocumentId, row.ResourceId);
        Assert.Equal("3", row.Details!["versionNumber"]);
    }

    [Fact]
    public void CommentAdded_UsesAuthorAsActor()
    {
        var row = SnsConsumer.MapMessage(Wrap(new
        {
            eventType = "comment_added",
            documentId = DocumentId,
            commentId = "6f1c2b0e-0000-4000-8000-0000000000c1",
            authorId = Collaborator,
            content = "hi",
            mentionedUserIds = new[] { Owner },
            timestamp = Timestamp,
        }), "m-4");

        Assert.NotNull(row);
        Assert.Equal(Collaborator, row!.UserId);
        Assert.Equal("comment", row.Action);
        Assert.Equal("document", row.ResourceType);
        Assert.Equal(DocumentId, row.ResourceId);
    }

    [Fact]
    public void CanonicalAuditEvent_MapsAuditSchemaFields()
    {
        var auditId = "6f1c2b0e-0000-4000-8000-0000000000a1";
        var row = SnsConsumer.MapMessage(Wrap(new
        {
            eventType = "entity_updated",
            auditId,
            entityType = "folder",
            entityId = FileId,
            actorId = Owner,
            changedFields = new[] { "name" },
            timestamp = Timestamp,
        }), "m-5");

        Assert.NotNull(row);
        Assert.Equal(auditId, row!.Id);
        Assert.Equal(Owner, row.UserId);
        Assert.Equal("update", row.Action);
        Assert.Equal("folder", row.ResourceType);
        Assert.Equal(FileId, row.ResourceId);
    }

    [Fact]
    public void CanonicalAccessGranted_MapsToShareRow()
    {
        var row = SnsConsumer.MapMessage(Wrap(new
        {
            eventType = "access_granted",
            auditId = "6f1c2b0e-0000-4000-8000-0000000000a2",
            resourceId = DocumentId,
            resourceType = "document",
            grantedTo = Collaborator,
            permission = "viewer",
            grantedBy = Owner,
            timestamp = Timestamp,
        }), "m-6");

        Assert.NotNull(row);
        Assert.Equal(Owner, row!.UserId);
        Assert.Equal("share", row.Action);
        Assert.Equal("document", row.ResourceType);
        Assert.Equal(DocumentId, row.ResourceId);
        Assert.Equal("viewer", row.Details!["permission"]);
        Assert.Equal(Collaborator, row.Details["grantedTo"]);
    }

    [Theory]
    [InlineData("file_uploaded", "create", "file")]
    [InlineData("file_updated", "update", "file")]
    [InlineData("file_moved", "move", "file")]
    [InlineData("file_trashed", "trash", "file")]
    [InlineData("file_restored", "restore", "file")]
    [InlineData("document_created", "create", "document")]
    [InlineData("document_deleted", "delete", "document")]
    public void DomainEvents_MapToActionsWithRealActor(string eventType, string action, string resourceType)
    {
        var resourceId = resourceType == "file" ? FileId : DocumentId;
        var row = SnsConsumer.MapMessage(Wrap(new Dictionary<string, object>
        {
            ["eventType"] = eventType,
            [resourceType == "file" ? "fileId" : "documentId"] = resourceId,
            ["ownerId"] = Owner,
            ["deletedBy"] = Owner,
            ["fileName"] = "a.txt",
            ["title"] = "Doc",
            ["timestamp"] = Timestamp,
        }), "m-7");

        Assert.NotNull(row);
        Assert.Equal(Owner, row!.UserId);
        Assert.Equal(action, row.Action);
        Assert.Equal(resourceType, row.ResourceType);
        Assert.Equal(resourceId, row.ResourceId);
    }

    [Theory]
    [InlineData("notification_sent")]
    [InlineData("user_joined")]
    [InlineData("something_else")]
    public void NonAuditableEvents_AreNotRecorded(string eventType)
    {
        var row = SnsConsumer.MapMessage(Wrap(new
        {
            eventType,
            userId = Owner,
            timestamp = Timestamp,
        }), "m-8");

        Assert.Null(row);
    }

    [Fact]
    public void LegacyDocumentEnvelope_IsNotRecordedAsUnknown()
    {
        var row = SnsConsumer.MapMessage(Wrap(new
        {
            event_type = "document_created",
            timestamp = Timestamp,
            payload = new { id = DocumentId, owner_id = Owner, title = "Doc" },
        }), "m-9");

        Assert.True(row is null || (row.Action != "unknown" && row.UserId != "system"));
    }
}
