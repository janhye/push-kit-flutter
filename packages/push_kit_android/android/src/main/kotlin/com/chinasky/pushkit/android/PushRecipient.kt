package com.chinasky.pushkit.android

import org.json.JSONObject

// FCM data may contain JSON strings, while tap extras can already be maps.
internal object PushRecipient {
    fun matches(payload: Map<*, *>, user: String?): Boolean {
        val data = payload["data"] as? Map<*, *>
        val address = data?.get("recipient_user_id") as? String
        if (user != null && address != user) return false
        var recipient: String? = null

        fun inspect(fields: Map<*, *>, depth: Int): Boolean {
            if (depth > 4) return false
            for (key in listOf("recipient_user_id", "target_user_id", "user_id")) {
                if (!fields.containsKey(key)) continue
                val value = fields[key]
                if (value !is String && value !is Int && value !is Long) return false
                val id = value.toString()
                if (id.isEmpty() || (recipient != null && recipient != id)) return false
                recipient = id
            }
            for (key in listOf("data", "message", "rawPayload")) {
                val raw = fields[key]
                val nested = when {
                    raw is Map<*, *> -> raw
                    raw is JSONObject -> raw.keys().asSequence().associateWith { raw.get(it) }
                    raw is String && raw.trimStart().startsWith("{") -> {
                        val json = runCatching { JSONObject(raw) }.getOrNull() ?: return false
                        json.keys().asSequence().associateWith { json.get(it) }
                    }
                    else -> continue
                }
                if (!inspect(nested, depth + 1)) return false
            }
            return true
        }

        return inspect(payload, 0) && recipient == user
    }
}
