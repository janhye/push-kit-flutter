import 'dart:convert';

import 'package:push_kit/push_kit.dart';

/// Correlates APNs top-level fields, FCM data and a tap's nested message.
/// A malformed or conflicting recipient must never become a public message.
abstract final class PushRecipient {
  static bool matches(
    PushMessage message,
    String? user, {
    PushPayload? tap,
    bool allowUnaddressed = false,
  }) {
    // Only the provider's top-level recipient is reserved by the server.
    // Business fields can contradict that address, but never authorize it.
    final address = message.provider == 'apns' && message.rawPayload.isNotEmpty
        ? message.rawPayload['recipient_user_id']
        : message.data['recipient_user_id'];
    if (!allowUnaddressed &&
        (user == null || address is! String || address != user)) {
      return false;
    }
    String? recipient;
    bool inspect(Map source, int depth) {
      for (final key in const [
        'recipient_user_id',
        'target_user_id',
        'user_id',
      ]) {
        if (!source.containsKey(key)) continue;
        final raw = source[key];
        if (raw is! String && raw is! int) return false;
        final id = raw.toString();
        if (id.isEmpty || recipient != null && recipient != id) return false;
        recipient = id;
      }
      for (final key in const ['data', 'message', 'rawPayload']) {
        Object? value = source[key];
        if (value is String && value.trimLeft().startsWith('{')) {
          try {
            value = jsonDecode(value);
          } on FormatException {
            return false;
          }
        }
        if (value is Map && (depth >= 4 || !inspect(value, depth + 1))) {
          return false;
        }
      }
      return true;
    }

    if (!inspect(message.rawPayload, 0) ||
        !inspect(message.data, 0) ||
        tap != null && !inspect(tap, 0)) {
      return false;
    }
    return recipient == null ? allowUnaddressed : recipient == user;
  }
}
