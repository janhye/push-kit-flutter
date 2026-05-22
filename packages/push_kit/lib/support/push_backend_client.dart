import 'dart:convert';

import 'package:http/http.dart' as http;

class PushBackendConfig {
  PushBackendConfig({required this.baseUrl, required this.appId});

  factory PushBackendConfig.fromEnvironment({
    required String fallbackAppId,
    String defaultBaseUrl = '',
  }) {
    const String envBaseUrl = String.fromEnvironment('PUSH_SERVICE_BASE_URL');
    const String envAppId = String.fromEnvironment('PUSH_SERVICE_APP_ID');

    return PushBackendConfig(
      baseUrl: envBaseUrl.isNotEmpty ? envBaseUrl : defaultBaseUrl,
      appId: envAppId.isNotEmpty ? envAppId : fallbackAppId,
    );
  }

  final String baseUrl;
  final String appId;

  String resolveUrl(String path) {
    final String normalizedBaseUrl = baseUrl.trim();
    if (normalizedBaseUrl.isEmpty) {
      throw const PushBackendClientException(
        message: 'Push backend base URL is empty.',
        code: 'missing_base_url',
      );
    }

    final String trimmedBase = normalizedBaseUrl.endsWith('/')
        ? normalizedBaseUrl.substring(0, normalizedBaseUrl.length - 1)
        : normalizedBaseUrl;
    return '$trimmedBase$path';
  }
}

class PushBackendClient {
  PushBackendClient({required this.config, http.Client? client})
    : _client = client ?? http.Client();

  static const String upsertInstallationPath = '/v1/push/installations/upsert';
  static const String syncInstallationStatusPath =
      '/v1/push/installations/status';
  static const String deactivateInstallationPath =
      '/v1/push/installations/deactivate';
  static const String deliveredEventPath = '/v1/push/events/delivered';
  static const String openEventPath = '/v1/push/events/open';

  final PushBackendConfig config;
  final http.Client _client;

  Future<Map<String, dynamic>> post(
    String path,
    Map<String, Object?> payload,
  ) async {
    final Uri url = Uri.parse(config.resolveUrl(path));
    http.Response response;
    try {
      response = await _client
          .post(
            url,
            headers: const <String, String>{
              'Accept': 'application/json',
              'Content-Type': 'application/json',
            },
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 20));
    } on PushBackendClientException {
      rethrow;
    } on Exception catch (error) {
      throw PushBackendClientException(
        message: error.toString(),
        code: 'request_failed',
      );
    }

    final Map<String, dynamic> body = _normalizeResponseBody(response.body);
    final Object? code = body['code'];
    if (response.statusCode != 200 || code != 0) {
      throw PushBackendClientException(
        message: body['message']?.toString() ?? 'Push backend request failed.',
        code: code?.toString() ?? response.statusCode.toString(),
        details: body.isEmpty ? response.body : body,
      );
    }
    return body;
  }

  Map<String, dynamic> _normalizeResponseBody(String body) {
    if (body.trim().isEmpty) {
      return <String, dynamic>{};
    }

    try {
      final Object? decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      if (decoded is Map) {
        return decoded.map<String, dynamic>(
          (Object? key, Object? value) => MapEntry(key.toString(), value),
        );
      }
    } on FormatException {
      return <String, dynamic>{};
    }
    return <String, dynamic>{};
  }
}

class PushBackendClientException implements Exception {
  const PushBackendClientException({
    required this.message,
    this.code,
    this.details,
  });

  final String message;
  final String? code;
  final Object? details;

  @override
  String toString() {
    return 'PushBackendClientException(code: $code, message: $message, '
        'details: $details)';
  }
}
