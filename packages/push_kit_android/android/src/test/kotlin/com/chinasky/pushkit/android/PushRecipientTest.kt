package com.chinasky.pushkit.android

import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class PushRecipientTest {
    @Test
    fun requiresConsistentAddressesAcrossFcmAndTap() {
        val payload = mapOf("data" to mapOf("recipient_user_id" to "bob"))
        assertTrue(PushRecipient.matches(payload, "bob"))
        assertFalse(PushRecipient.matches(payload, "alice"))
        assertFalse(PushRecipient.matches(payload, "bob "))
        assertFalse(PushRecipient.matches(payload, null))
        assertFalse(PushRecipient.matches(payload + ("rawPayload" to mapOf("user_id" to "alice")), "bob"))
        assertFalse(PushRecipient.matches(payload + ("message" to """{"user_id":"alice"}"""), "bob"))
        assertFalse(PushRecipient.matches(mapOf("data" to """{"recipient_user_id":"bob"}"""), "bob"))
        assertFalse(PushRecipient.matches(mapOf("data" to mapOf("user_id" to "bob")), "bob"))
        assertFalse(PushRecipient.matches(mapOf("data" to mapOf("target_user_id" to "bob")), "bob"))
        assertFalse(PushRecipient.matches(mapOf("user_id" to ""), null))
        assertFalse(PushRecipient.matches(emptyMap<String, String>(), "bob"))
        assertTrue(PushRecipient.matches(emptyMap<String, String>(), null))
    }
}
