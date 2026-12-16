package com.otterworks.notification.model

import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder

@Serializable
enum class EventType {
    file_shared,
    comment_added,
    document_edited,
    user_mentioned;

    companion object {
        fun fromString(value: String): EventType? = entries.find { it.name == value }
    }
}

@Serializable
data class NotificationEvent(
    val eventType: String,
    val sourceService: String = "",
    val userId: String,
    val actorId: String = "",
    val resourceId: String = "",
    val resourceType: String = "",
    val title: String = "",
    val message: String = "",
    val metadata: Map<String, String> = emptyMap(),
    val timestamp: String,
)

@Serializable
data class SqsNotificationMessage(
    val eventType: String,
    val fileId: String = "",
    val ownerId: String = "",
    val sharedWithUserId: String = "",
    val documentId: String = "",
    val commentId: String = "",
    val userId: String = "",
    val actorId: String = "",
    val mentionedUserId: String = "",
    val authorId: String = "",
    val editedBy: String = "",
    val mentionedUserIds: List<String> = emptyList(),
    val content: String = "",
    val permission: String = "",
    val timestamp: String,
)

@Serializable
data class Notification(
    val id: String,
    val userId: String,
    val type: String,
    val title: String,
    val message: String,
    val resourceId: String = "",
    val resourceType: String = "",
    val actorId: String = "",
    val read: Boolean = false,
    val deliveredVia: List<String> = emptyList(),
    val createdAt: String,
)

@Serializable(with = DeliveryChannelSerializer::class)
enum class DeliveryChannel(val wireName: String) {
    EMAIL("email"),
    IN_APP("in_app"),
    PUSH("push");

    companion object {
        /** Accepts the lowercase wire value and, for stored legacy data, the constant name. */
        fun fromWire(value: String): DeliveryChannel? =
            entries.find { it.wireName == value || it.name == value }
    }
}

object DeliveryChannelSerializer : KSerializer<DeliveryChannel> {
    override val descriptor: SerialDescriptor =
        PrimitiveSerialDescriptor("DeliveryChannel", PrimitiveKind.STRING)

    override fun serialize(encoder: Encoder, value: DeliveryChannel) = encoder.encodeString(value.wireName)

    override fun deserialize(decoder: Decoder): DeliveryChannel {
        val value = decoder.decodeString()
        return DeliveryChannel.fromWire(value) ?: throw SerializationException("Unknown delivery channel: $value")
    }
}

@Serializable
data class NotificationLifecycleEvent(
    val eventType: String,
    val notificationId: String,
    val userId: String,
    val type: String? = null,
    val channel: DeliveryChannel? = null,
    val subject: String? = null,
    val resourceId: String? = null,
    val resourceType: String? = null,
    val readAt: String? = null,
    val errorCode: String? = null,
    val errorMessage: String? = null,
    val retryCount: Int? = null,
    val timestamp: String,
)

@Serializable
data class NotificationPreference(
    val userId: String,
    val channels: Map<String, List<DeliveryChannel>> = mapOf(
        "file_shared" to listOf(DeliveryChannel.EMAIL, DeliveryChannel.IN_APP, DeliveryChannel.PUSH),
        "comment_added" to listOf(DeliveryChannel.IN_APP, DeliveryChannel.PUSH),
        "document_edited" to listOf(DeliveryChannel.IN_APP),
        "user_mentioned" to listOf(DeliveryChannel.EMAIL, DeliveryChannel.IN_APP, DeliveryChannel.PUSH),
    ),
)

@Serializable
data class PaginatedResponse<T>(
    val data: List<T>,
    val total: Int,
    val page: Int,
    val pageSize: Int,
    val hasMore: Boolean,
)

@Serializable
data class UnreadCountResponse(
    val userId: String,
    val unreadCount: Int,
)

@Serializable
data class NotificationPreferenceRequest(
    val userId: String,
    val eventType: String,
    val channels: List<DeliveryChannel>,
)
