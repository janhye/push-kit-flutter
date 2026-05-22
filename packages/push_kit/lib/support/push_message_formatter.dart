import 'package:push_kit/push_kit.dart';

final class PushMessageFormatter {
  const PushMessageFormatter._();

  static String? foregroundSummary(PushMessage message) {
    final String title = message.notification?.title?.trim() ?? '';
    final String body = message.notification?.body?.trim() ?? '';
    final String fallbackTitle = message.data['title']?.trim() ?? '';
    final String fallbackBody = message.data['body']?.trim() ?? '';
    final String effectiveTitle = title.isNotEmpty ? title : fallbackTitle;
    final String effectiveBody = body.isNotEmpty ? body : fallbackBody;

    return switch ((effectiveTitle, effectiveBody)) {
      ('', '') => null,
      ('', final String onlyBody) => onlyBody,
      (final String onlyTitle, '') => onlyTitle,
      (final String finalTitle, final String finalBody) =>
        '$finalTitle\n$finalBody',
    };
  }
}
