package com.otterworks.notification.consumer

import aws.sdk.kotlin.services.sqs.SqsClient
import com.otterworks.notification.config.AppConfig
import com.otterworks.notification.model.DeliveryChannel
import com.otterworks.notification.service.NotificationService
import io.mockk.mockk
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
    private val consumer = SqsConsumer(mockk<SqsClient>(relaxed = true), mockk<NotificationService>(relaxed = true), config)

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
}
