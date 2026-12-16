package com.otterworks.notification.events

import aws.sdk.kotlin.services.sns.SnsClient
import aws.sdk.kotlin.services.sns.model.MessageAttributeValue
import aws.sdk.kotlin.services.sns.model.PublishRequest
import com.otterworks.notification.config.AppConfig
import com.otterworks.notification.model.DeliveryChannel
import com.otterworks.notification.model.EventType
import com.otterworks.notification.model.Notification
import com.otterworks.notification.model.NotificationLifecycleEvent
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import mu.KotlinLogging
import java.time.Instant

private val logger = KotlinLogging.logger {}

/** Publishes notification lifecycle events (shared/events/schemas/notification-events.json). */
open class NotificationEventPublisher(
    private val snsClient: SnsClient,
    private val config: AppConfig,
) {
    open suspend fun notificationSent(notification: Notification, channel: DeliveryChannel) {
        val type = EventType.fromString(notification.type)?.name ?: return
        val resource = notification.takeIf {
            it.resourceType in SCHEMA_RESOURCE_TYPES && it.resourceId.isNotBlank()
        }
        publish(
            NotificationLifecycleEvent(
                eventType = "notification_sent",
                notificationId = notification.id,
                userId = notification.userId,
                type = type,
                channel = channel,
                subject = notification.title.ifBlank { null },
                resourceId = resource?.resourceId,
                resourceType = resource?.resourceType,
                timestamp = Instant.now().toString(),
            ),
        )
    }

    open suspend fun notificationRead(notification: Notification, readAt: Instant = Instant.now()) {
        publish(
            NotificationLifecycleEvent(
                eventType = "notification_read",
                notificationId = notification.id,
                userId = notification.userId,
                readAt = readAt.toString(),
                timestamp = Instant.now().toString(),
            ),
        )
    }

    open suspend fun notificationFailed(
        notification: Notification,
        channel: DeliveryChannel,
        errorCode: String,
        errorMessage: String,
        retryCount: Int = 0,
    ) {
        publish(
            NotificationLifecycleEvent(
                eventType = "notification_failed",
                notificationId = notification.id,
                userId = notification.userId,
                channel = channel,
                errorCode = errorCode,
                errorMessage = errorMessage,
                retryCount = retryCount,
                timestamp = Instant.now().toString(),
            ),
        )
    }

    private suspend fun publish(event: NotificationLifecycleEvent) {
        try {
            snsClient.publish(
                PublishRequest {
                    topicArn = config.snsTopicArn
                    message = encode(event)
                    messageAttributes = mapOf(
                        "eventType" to MessageAttributeValue {
                            dataType = "String"
                            stringValue = event.eventType
                        },
                    )
                },
            )
        } catch (e: Exception) {
            logger.warn(e) { "Failed to publish ${event.eventType} for notification ${event.notificationId}" }
        }
    }

    companion object {
        private val SCHEMA_RESOURCE_TYPES = setOf("document", "file", "folder")

        @OptIn(ExperimentalSerializationApi::class)
        private val json = Json { explicitNulls = false }

        fun encode(event: NotificationLifecycleEvent): String = json.encodeToString(event)
    }
}
