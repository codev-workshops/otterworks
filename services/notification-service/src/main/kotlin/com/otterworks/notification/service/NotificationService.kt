package com.otterworks.notification.service

import com.otterworks.notification.events.NotificationEventPublisher
import com.otterworks.notification.model.DeliveryChannel
import com.otterworks.notification.model.EventType
import com.otterworks.notification.model.Notification
import com.otterworks.notification.model.NotificationPreference
import com.otterworks.notification.model.SqsNotificationMessage
import com.otterworks.notification.repository.NotificationRepository
import com.otterworks.notification.template.NotificationTemplates
import com.otterworks.notification.websocket.WebSocketManager
import io.micrometer.core.instrument.Counter
import io.micrometer.core.instrument.MeterRegistry
import mu.KotlinLogging
import java.time.Instant
import java.util.UUID

private val logger = KotlinLogging.logger {}

class NotificationService(
    private val repository: NotificationRepository,
    private val emailSender: EmailSender,
    private val webSocketManager: WebSocketManager,
    private val meterRegistry: MeterRegistry?,
    private val eventPublisher: NotificationEventPublisher? = null,
) {
    private val processedCounter: Counter? = meterRegistry?.counter("notifications.processed")
    private val emailSentCounter: Counter? = meterRegistry?.counter("notifications.email.sent")
    private val pushSentCounter: Counter? = meterRegistry?.counter("notifications.push.sent")

    suspend fun processEvent(event: SqsNotificationMessage) {
        if (EventType.fromString(event.eventType) == null) {
            logger.debug { "Ignoring non-notification event: ${event.eventType}" }
            return
        }
        notify(event)
        if (event.eventType == "comment_added") {
            event.mentionedUserIds.distinct().forEach { mentioned ->
                notify(event.copy(eventType = "user_mentioned", mentionedUserId = mentioned))
            }
        }
    }

    private suspend fun notify(event: SqsNotificationMessage) {
        val targetUserId = resolveTargetUserId(event)
        if (targetUserId.isBlank()) {
            logger.warn { "No target user for event: ${event.eventType}" }
            return
        }
        val actorId = resolveActorId(event)
        if (actorId == targetUserId && event.eventType != "file_shared") {
            logger.debug { "Skipping self-notification for ${event.eventType} by $actorId" }
            return
        }

        val preferences = repository.getPreferences(targetUserId)
        val enabledChannels = preferences.channels[event.eventType]
            ?: NotificationPreference(userId = targetUserId).channels[event.eventType]
            ?: listOf(DeliveryChannel.IN_APP)

        val rendered = NotificationTemplates.render(event)
        val deliveredVia = mutableListOf<String>()

        if (DeliveryChannel.IN_APP in enabledChannels) {
            deliveredVia.add("in_app")
        }

        var emailFailed = false
        if (DeliveryChannel.EMAIL in enabledChannels) {
            val emailSent = emailSender.sendEmail(
                toAddress = "$targetUserId@otterworks.io",
                subject = rendered.emailSubject,
                htmlBody = rendered.emailBody,
            )
            if (emailSent) {
                deliveredVia.add("email")
                emailSentCounter?.increment()
            } else {
                emailFailed = true
            }
        }

        // Create notification and persist for audit trail and offline retrieval
        val notification = Notification(
            id = UUID.randomUUID().toString(),
            userId = targetUserId,
            type = event.eventType,
            title = rendered.title,
            message = rendered.message,
            resourceId = resolveResourceId(event),
            resourceType = resolveResourceType(event),
            actorId = actorId,
            read = false,
            deliveredVia = deliveredVia,
            createdAt = Instant.now().toString(),
        )

        repository.saveNotification(notification)
        logger.info { "Stored notification ${notification.id} for user $targetUserId" }
        deliveredVia.mapNotNull(DeliveryChannel::fromWire).forEach { eventPublisher?.notificationSent(notification, it) }
        if (emailFailed) {
            eventPublisher?.notificationFailed(
                notification,
                DeliveryChannel.EMAIL,
                errorCode = "EMAIL_SEND_FAILED",
                errorMessage = "Email delivery via SES failed",
            )
        }

        // Attempt WebSocket push after save, then update record with actual delivery status
        if (DeliveryChannel.PUSH in enabledChannels) {
            val pushCount = webSocketManager.pushNotification(targetUserId, notification)
            if (pushCount > 0) {
                deliveredVia.add("push")
                pushSentCounter?.increment()
                repository.saveNotification(notification.copy(deliveredVia = deliveredVia))
                eventPublisher?.notificationSent(notification, DeliveryChannel.PUSH)
                logger.info { "Pushed notification ${notification.id} to $pushCount session(s) for user $targetUserId" }
            }
        }

        processedCounter?.increment()
        logger.info {
            "Processed ${event.eventType} for user $targetUserId via ${deliveredVia.joinToString()}"
        }
    }

    suspend fun getNotifications(userId: String, page: Int, pageSize: Int) =
        repository.getNotificationsByUserId(userId, page, pageSize)

    suspend fun getUnreadCount(userId: String): Int =
        repository.getUnreadCount(userId)

    suspend fun markAsRead(notificationId: String): Boolean {
        val publisher = eventPublisher ?: return repository.markAsRead(notificationId)
        val notification = repository.getNotificationById(notificationId)
        val marked = repository.markAsRead(notificationId)
        if (marked && notification != null && !notification.read) {
            publisher.notificationRead(notification)
        }
        return marked
    }

    suspend fun markAllAsRead(userId: String): Int {
        val publisher = eventPublisher ?: return repository.markAllAsRead(userId)
        val (notifications, _) = repository.getNotificationsByUserId(userId, page = 1, pageSize = Int.MAX_VALUE)
        val count = repository.markAllAsRead(userId)
        notifications.filter { !it.read }.forEach { publisher.notificationRead(it) }
        return count
    }

    suspend fun deleteNotification(notificationId: String): Boolean =
        repository.deleteNotification(notificationId)

    suspend fun getNotificationById(id: String): Notification? =
        repository.getNotificationById(id)

    suspend fun getPreferences(userId: String): NotificationPreference =
        repository.getPreferences(userId)

    suspend fun updatePreferences(userId: String, eventType: String, channels: List<DeliveryChannel>) {
        val current = repository.getPreferences(userId)
        val updatedChannels = current.channels.toMutableMap()
        updatedChannels[eventType] = channels
        repository.savePreferences(current.copy(channels = updatedChannels))
    }

    companion object {
        fun resolveTargetUserId(event: SqsNotificationMessage): String {
            return when (event.eventType) {
                "file_shared" -> event.sharedWithUserId
                "comment_added" -> event.userId.ifEmpty { event.ownerId }
                "document_edited" -> event.userId.ifEmpty { event.ownerId }
                "user_mentioned" -> event.mentionedUserId.ifEmpty { event.userId }
                else -> event.userId
            }
        }

        fun resolveActorId(event: SqsNotificationMessage): String = when (event.eventType) {
            "comment_added", "user_mentioned" -> event.actorId.ifEmpty { event.authorId }
            "document_edited" -> event.actorId.ifEmpty { event.editedBy }
            else -> event.actorId
        }.ifEmpty { event.ownerId }

        fun resolveResourceId(event: SqsNotificationMessage): String {
            return when (event.eventType) {
                "file_shared" -> event.fileId
                "comment_added" -> event.commentId.ifEmpty { event.documentId }
                "document_edited" -> event.documentId
                "user_mentioned" -> event.documentId
                else -> ""
            }
        }

        fun resolveResourceType(event: SqsNotificationMessage): String {
            return when (event.eventType) {
                "file_shared" -> "file"
                "comment_added" -> "comment"
                "document_edited" -> "document"
                "user_mentioned" -> "document"
                else -> "unknown"
            }
        }
    }
}
