import 'package:push_kit/push_kit.dart';

final class PushMessageFormatter {
  const PushMessageFormatter._();

  static PushNotification? foregroundContent(PushMessage message) {
    final String title = message.notification?.title?.trim() ?? '';
    final String body = message.notification?.body?.trim() ?? '';
    final String fallbackTitle = message.data['title']?.trim() ?? '';
    final String fallbackBody = message.data['body']?.trim() ?? '';
    final String effectiveTitle = title.isNotEmpty ? title : fallbackTitle;
    final String effectiveBody = body.isNotEmpty ? body : fallbackBody;

    if (effectiveTitle.isEmpty && effectiveBody.isEmpty) return null;
    return PushNotification(
      title: effectiveTitle.isEmpty ? effectiveBody : effectiveTitle,
      body: effectiveTitle.isEmpty || effectiveBody.isEmpty
          ? null
          : effectiveBody,
      imageUrl: message.notification?.imageUrl,
    );
  }

  static String? foregroundSummary(PushMessage message) {
    final content = foregroundContent(message);
    if (content == null) return null;
    return [content.title, ?content.body].join('\n');
  }
}
