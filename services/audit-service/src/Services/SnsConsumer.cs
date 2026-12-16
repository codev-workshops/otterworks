using System.Text.Json;
using Amazon.SimpleNotificationService;
using Amazon.SimpleNotificationService.Model;
using Amazon.SQS;
using Amazon.SQS.Model;
using Microsoft.Extensions.Options;
using OtterWorks.AuditService.Config;

namespace OtterWorks.AuditService.Services;

public class SnsConsumer : BackgroundService
{
    private readonly IAmazonSQS _sqsClient;
    private readonly IAuditRepository _repository;
    private readonly AwsSettings _settings;
    private readonly ILogger<SnsConsumer> _logger;
    private string? _queueUrl;

    public SnsConsumer(
        IAmazonSQS sqsClient,
        IAuditRepository repository,
        IOptions<AwsSettings> settings,
        ILogger<SnsConsumer> logger)
    {
        _sqsClient = sqsClient;
        _repository = repository;
        _settings = settings.Value;
        _logger = logger;
    }

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        _logger.LogInformation("SNS Consumer starting, waiting for audit events...");

        try
        {
            _queueUrl = await GetOrCreateQueueUrlAsync(stoppingToken);
        }
        catch (Exception ex)
        {
            _logger.LogWarning(ex, "Failed to initialize SQS queue. SNS Consumer will not process messages");
            return;
        }

        while (!stoppingToken.IsCancellationRequested)
        {
            try
            {
                var receiveRequest = new ReceiveMessageRequest
                {
                    QueueUrl = _queueUrl,
                    MaxNumberOfMessages = 10,
                    WaitTimeSeconds = 20,
                };

                var response = await _sqsClient.ReceiveMessageAsync(receiveRequest, stoppingToken);

                foreach (var message in response.Messages)
                {
                    await ProcessMessageAsync(message, stoppingToken);
                }
            }
            catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested)
            {
                break;
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Error processing SQS messages");
                await Task.Delay(TimeSpan.FromSeconds(5), stoppingToken);
            }
        }

        _logger.LogInformation("SNS Consumer stopping");
    }

    private async Task<string> GetOrCreateQueueUrlAsync(CancellationToken ct)
    {
        const string queueName = "otterworks-audit-events-queue";
        try
        {
            var response = await _sqsClient.GetQueueUrlAsync(queueName, ct);
            return response.QueueUrl;
        }
        catch (QueueDoesNotExistException)
        {
            var createResponse = await _sqsClient.CreateQueueAsync(new CreateQueueRequest
            {
                QueueName = queueName,
            }, ct);
            return createResponse.QueueUrl;
        }
    }

    private async Task ProcessMessageAsync(Message message, CancellationToken ct)
    {
        try
        {
            var entity = MapMessage(message.Body, message.MessageId);
            if (entity is null)
            {
                _logger.LogWarning("Failed to deserialize audit event from message {MessageId}", message.MessageId);
            }
            else
            {
                await _repository.SaveEventAsync(entity);
                _logger.LogDebug("Processed SNS event: {Action} on {ResourceType}/{ResourceId}",
                    entity.Action, entity.ResourceType, entity.ResourceId);
            }

            await _sqsClient.DeleteMessageAsync(_queueUrl, message.ReceiptHandle, ct);
        }
        catch (Exception ex)
        {
            _logger.LogError(ex, "Failed to process message {MessageId}", message.MessageId);
        }
    }

    private static readonly IReadOnlyDictionary<string, DerivedMapping> DerivedMappings =
        new Dictionary<string, DerivedMapping>
        {
            ["file_uploaded"] = new("create", "file", "fileId", ["ownerId"], ["fileName", "mimeType", "sizeBytes"]),
            ["file_updated"] = new("update", "file", "fileId", ["ownerId"], ["fileName", "mimeType", "sizeBytes"]),
            ["file_moved"] = new("move", "file", "fileId", ["ownerId"], ["folderId"]),
            ["file_trashed"] = new("trash", "file", "fileId", ["ownerId"], []),
            ["file_restored"] = new("restore", "file", "fileId", ["ownerId"], ["fileName"]),
            ["file_deleted"] = new("delete", "file", "fileId", ["deletedBy", "ownerId"], ["ownerId"]),
            ["file_shared"] = new("share", "file", "fileId", ["ownerId"], ["sharedWithUserId", "permission"]),
            ["document_created"] = new("create", "document", "documentId", ["ownerId"], ["title"]),
            ["document_edited"] = new("update", "document", "documentId", ["editedBy", "ownerId"], ["versionNumber", "wordCount"]),
            // Legacy alias emitted by document-service before document_edited became canonical.
            ["document_updated"] = new("update", "document", "documentId", ["editedBy", "ownerId"], ["versionNumber", "wordCount"]),
            ["document_deleted"] = new("delete", "document", "documentId", ["deletedBy", "ownerId"], ["ownerId"]),
            ["comment_added"] = new("comment", "document", "documentId", ["authorId"], ["commentId"]),
        };

    private static readonly IReadOnlyDictionary<string, string> EntityActions = new Dictionary<string, string>
    {
        ["entity_created"] = "create",
        ["entity_updated"] = "update",
        ["entity_deleted"] = "delete",
    };

    /// <summary>
    /// Maps a bus message to an audit row. Supports audit-events.json events and the
    /// domain events (file-events.json / document-events.json) audited by derivation.
    /// Returns null for events that are not auditable or lack a real actor/entity.
    /// </summary>
    public static AuditEvent? MapMessage(string body, string messageId)
    {
        JsonElement evt;
        try
        {
            evt = ParseEvent(body);
        }
        catch (JsonException)
        {
            return null;
        }

        if (evt.ValueKind != JsonValueKind.Object)
        {
            return null;
        }

        var eventType = GetString(evt, "eventType");
        if (eventType is null)
        {
            return null;
        }

        if (EntityActions.TryGetValue(eventType, out var entityAction))
        {
            var details = new Dictionary<string, string>();
            if (evt.TryGetProperty("changedFields", out var fields) && fields.ValueKind == JsonValueKind.Array)
            {
                details["changedFields"] = string.Join(",", fields.EnumerateArray().Select(f => f.ToString()));
            }

            AddDetails(details, evt, ["softDelete"]);
            return Build(GetString(evt, "auditId") ?? messageId, GetString(evt, "actorId"), entityAction,
                GetString(evt, "entityType"), GetString(evt, "entityId"), details, evt);
        }

        if (eventType == "access_granted")
        {
            var details = new Dictionary<string, string>();
            AddDetails(details, evt, ["grantedTo", "permission"]);
            return Build(GetString(evt, "auditId") ?? messageId, GetString(evt, "grantedBy"), "share",
                GetString(evt, "resourceType"), GetString(evt, "resourceId"), details, evt);
        }

        if (eventType == "access_revoked")
        {
            var details = new Dictionary<string, string>();
            AddDetails(details, evt, ["revokedFrom", "reason"]);
            return Build(GetString(evt, "auditId") ?? messageId, GetString(evt, "revokedBy"), "unshare",
                GetString(evt, "resourceType"), GetString(evt, "resourceId"), details, evt);
        }

        if (DerivedMappings.TryGetValue(eventType, out var mapping))
        {
            var details = new Dictionary<string, string>();
            AddDetails(details, evt, mapping.DetailFields);
            var actor = mapping.ActorFields.Select(f => GetString(evt, f)).FirstOrDefault(a => a is not null);
            return Build(messageId, actor, mapping.Action, mapping.ResourceType,
                GetString(evt, mapping.EntityIdField), details, evt);
        }

        return null;
    }

    private static AuditEvent? Build(
        string id,
        string? actorId,
        string action,
        string? resourceType,
        string? resourceId,
        Dictionary<string, string> details,
        JsonElement evt)
    {
        if (actorId is null || resourceType is null || resourceId is null)
        {
            return null;
        }

        return new AuditEvent
        {
            Id = id,
            UserId = actorId,
            Action = action,
            ResourceType = resourceType,
            ResourceId = resourceId,
            Details = details,
            Timestamp = evt.TryGetProperty("timestamp", out var ts) && ts.TryGetDateTime(out var parsed)
                ? parsed.ToUniversalTime()
                : DateTime.UtcNow,
        };
    }

    private static JsonElement ParseEvent(string body)
    {
        using var doc = JsonDocument.Parse(body);
        var root = doc.RootElement;
        if (root.ValueKind == JsonValueKind.Object
            && root.TryGetProperty("Message", out var inner)
            && inner.ValueKind == JsonValueKind.String)
        {
            using var innerDoc = JsonDocument.Parse(inner.GetString()!);
            return innerDoc.RootElement.Clone();
        }

        return root.Clone();
    }

    private static string? GetString(JsonElement evt, string name)
    {
        if (!evt.TryGetProperty(name, out var value))
        {
            return null;
        }

        var text = value.ValueKind switch
        {
            JsonValueKind.String => value.GetString(),
            JsonValueKind.Null or JsonValueKind.Undefined => null,
            _ => value.GetRawText(),
        };
        return string.IsNullOrEmpty(text) ? null : text;
    }

    private static void AddDetails(Dictionary<string, string> details, JsonElement evt, IEnumerable<string> fields)
    {
        foreach (var field in fields)
        {
            if (GetString(evt, field) is { } value)
            {
                details[field] = value;
            }
        }
    }

    private sealed record DerivedMapping(
        string Action,
        string ResourceType,
        string EntityIdField,
        string[] ActorFields,
        string[] DetailFields);
}
