package com.otterworks.notification.consumer

import aws.sdk.kotlin.services.sqs.SqsClient
import com.otterworks.notification.config.AppConfig
import com.otterworks.notification.events.NotificationEventPublisher
import com.otterworks.notification.model.DeliveryChannel
import com.otterworks.notification.model.NotificationLifecycleEvent
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import com.otterworks.notification.service.NotificationService
import aws.sdk.kotlin.services.sqs.model.Message
import io.mockk.coVerify
import io.mockk.mockk
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull

/** Consumer/producer contract against shared/events/schemas/. */
class EventContractTest {

    private val config = AppConfig(
        port = 8086,
        awsRegion = "us-east-1",
        awsEndpointUrl = null,
        sqsQueueUrl = "http://localhost:4566/000000000000/test-queue",
        snsTopicArn = "arn:aws:sns:us-east-1:000000000000:test-topic",
        dynamoDbTableNotifications = "test-notifications",
        dynamoDbTablePreferences = "test-preferences",
        sesFromEmail = "test@otterworks.io",
        sqsPollIntervalMs = 1000,
        sqsMaxMessages = 10,
        sqsWaitTimeSeconds = 5,
    )
    private val sqsClient = mockk<SqsClient>(relaxed = true)
    private val notificationService = mockk<NotificationService>(relaxed = true)
    private val consumer = SqsConsumer(sqsClient, notificationService, config)

    @Test
    fun `delivery channels serialize as lowercase wire values`() {
        assertEquals("\"email\"", Json.encodeToString(DeliveryChannel.EMAIL))
        assertEquals("\"in_app\"", Json.encodeToString(DeliveryChannel.IN_APP))
        assertEquals("\"push\"", Json.encodeToString(DeliveryChannel.PUSH))
    }

    @Test
    fun `delivery channels decode both lowercase and legacy uppercase`() {
        assertEquals(DeliveryChannel.IN_APP, Json.decodeFromString<DeliveryChannel>("\"in_app\""))
        assertEquals(DeliveryChannel.IN_APP, Json.decodeFromString<DeliveryChannel>("\"IN_APP\""))
    }

    @Test
    fun `parses canonical flat comment_added from document-service`() {
        val event = consumer.parseMessage(
            """{"eventType":"comment_added","documentId":"d-1","commentId":"c-1","authorId":"a-1",
               "ownerId":"o-1","content":"hi","mentionedUserIds":["m-1"],"timestamp":"2026-01-01T00:00:00+00:00"}""",
        )
        assertNotNull(event)
        assertEquals("comment_added", event.eventType)
        assertEquals("d-1", event.documentId)
        assertEquals("c-1", event.commentId)
        assertEquals("o-1", event.ownerId)
    }

    @Test
    fun `parses legacy nested document-service envelope during transition`() {
        val event = consumer.parseMessage(
            """{"event_type":"comment_added","timestamp":"2026-01-01T00:00:00+00:00",
               "payload":{"comment_id":"c-1","document_id":"d-1","author_id":"a-1"}}""",
        )
        assertNotNull(event)
        assertEquals("comment_added", event.eventType)
        assertEquals("d-1", event.documentId)
        assertEquals("c-1", event.commentId)
    }

    @Test
    fun `unparseable messages are deleted instead of redelivered`() = runTest {
        consumer.handleMessage(Message { messageId = "m-1"; receiptHandle = "rh-1"; body = "not json" })
        coVerify(exactly = 0) { notificationService.processEvent(any()) }
        coVerify(exactly = 1) { sqsClient.deleteMessage(match { it.receiptHandle == "rh-1" }) }
    }

    @Test
    fun `SNS-wrapped canonical event is processed and deleted`() = runTest {
        val inner = """{"eventType":"file_shared","fileId":"f-1","ownerId":"o-1","sharedWithUserId":"u-2","permission":"viewer","timestamp":"2026-01-01T00:00:00Z"}"""
        val body = Json.encodeToString(mapOf("Type" to "Notification", "TopicArn" to "arn", "Message" to inner))
        consumer.handleMessage(Message { messageId = "m-2"; receiptHandle = "rh-2"; this.body = body })
        coVerify(exactly = 1) { notificationService.processEvent(match { it.sharedWithUserId == "u-2" && it.permission == "viewer" }) }
        coVerify(exactly = 1) { sqsClient.deleteMessage(match { it.receiptHandle == "rh-2" }) }
    }

    @Test
    fun `notification_sent serializes schema fields with lowercase channel and no nulls`() {
        val encoded = NotificationEventPublisher.encode(
            NotificationLifecycleEvent(
                eventType = "notification_sent",
                notificationId = "n-1",
                userId = "u-1",
                type = "comment_added",
                channel = DeliveryChannel.IN_APP,
                timestamp = "2026-01-01T00:00:00Z",
            ),
        )
        val obj = Json.parseToJsonElement(encoded).jsonObject
        assertEquals(setOf("eventType", "notificationId", "userId", "type", "channel", "timestamp"), obj.keys)
        assertEquals("in_app", obj["channel"]!!.jsonPrimitive.content)
    }

    @Test
    fun `notification_failed carries error fields and retry count`() {
        val obj = Json.parseToJsonElement(
            NotificationEventPublisher.encode(
                NotificationLifecycleEvent(
                    eventType = "notification_failed",
                    notificationId = "n-1",
                    userId = "u-1",
                    channel = DeliveryChannel.EMAIL,
                    errorCode = "EMAIL_SEND_FAILED",
                    errorMessage = "boom",
                    retryCount = 0,
                    timestamp = "2026-01-01T00:00:00Z",
                ),
            ),
        ).jsonObject
        assertEquals("email", obj["channel"]!!.jsonPrimitive.content)
        assertEquals("EMAIL_SEND_FAILED", obj["errorCode"]!!.jsonPrimitive.content)
        assertEquals("0", obj["retryCount"]!!.jsonPrimitive.content)
    }
}
