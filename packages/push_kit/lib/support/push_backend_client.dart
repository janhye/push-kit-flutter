import 'dart:convert';

import 'package:http/http.dart' as http;

typedef PushBackendTokenProvider = String? Function();

class PushBackendConfig {
  PushBackendConfig({
    required this.baseUrl,
    required this.tenantId,
    required this.appId,
    this.bearerTokenProvider,
  });

  factory PushBackendConfig.fromEnvironment({
    required String fallbackTenantId,
    required String fallbackAppId,
    String defaultBaseUrl = '',
    String? defaultBearerToken,
  }) {
    const String envBaseUrl = String.fromEnvironment('PUSH_SERVICE_BASE_URL');
    const String envTenantId = String.fromEnvironment('PUSH_SERVICE_TENANT_ID');
    const String envAppId = String.fromEnvironment('PUSH_SERVICE_APP_ID');
    const String envBearerToken = String.fromEnvironment(
      'PUSH_SERVICE_INGEST_TOKEN',
    );
    final String? resolvedBearerToken = envBearerToken.isNotEmpty
        ? envBearerToken
        : _normalizeNullable(defaultBearerToken);

    return PushBackendConfig(
      baseUrl: envBaseUrl.isNotEmpty ? envBaseUrl : defaultBaseUrl,
      tenantId: envTenantId.isNotEmpty ? envTenantId : fallbackTenantId,
      appId: envAppId.isNotEmpty ? envAppId : fallbackAppId,
      bearerTokenProvider: resolvedBearerToken == null
          ? null
          : () => resolvedBearerToken,
    );
  }

  final String baseUrl;
  final String tenantId;
  final String appId;
  final PushBackendTokenProvider? bearerTokenProvider;

  String resolveScopedUrl(String path) {
    final String normalizedBaseUrl = baseUrl.trim();
    if (normalizedBaseUrl.isEmpty) {
      throw const PushBackendClientException(
        message: 'Push backend base URL is empty.',
        code: 'missing_base_url',
      );
    }
    final String normalizedTenantId = tenantId.trim();
    if (normalizedTenantId.isEmpty) {
      throw const PushBackendClientException(
        message: 'Push backend tenant ID is empty.',
        code: 'missing_tenant_id',
      );
    }
    final String normalizedAppId = appId.trim();
    if (normalizedAppId.isEmpty) {
      throw const PushBackendClientException(
        message: 'Push backend app ID is empty.',
        code: 'missing_app_id',
      );
    }

    final String trimmedBase = normalizedBaseUrl.endsWith('/')
        ? normalizedBaseUrl.substring(0, normalizedBaseUrl.length - 1)
        : normalizedBaseUrl;
    return '$trimmedBase'
        '/v1/tenants/${Uri.encodeComponent(normalizedTenantId)}'
        '/apps/${Uri.encodeComponent(normalizedAppId)}$path';
  }

  String resolveBearerToken() {
    final String? token = _normalizeNullable(bearerTokenProvider?.call());
    if (token == null) {
      throw const PushBackendClientException(
        message: 'Push backend Bearer token is empty.',
        code: 'missing_bearer_token',
      );
    }
    return token;
  }
}

class PushBackendClient {
  PushBackendClient({required this.config, http.Client? client})
    : _client = client ?? http.Client();

  static const String upsertInstallationPath = '/installations/upsert';
  static const String syncInstallationStatusPath = '/installations/status';
  static const String deactivateInstallationPath = '/installations/deactivate';
  static const String deliveredEventPath = '/events/delivered';
  static const String openEventPath = '/events/open';

  final PushBackendConfig config;
  final http.Client _client;

  Future<Map<String, dynamic>> post(
    String path,
    Map<String, Object?> payload,
  ) async {
    final Uri url = Uri.parse(config.resolveScopedUrl(path));
    final String bearerToken = config.resolveBearerToken();
    http.Response response;
    try {
      response = await _client
          .post(
            url,
            headers: <String, String>{
              'Accept': 'application/json',
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $bearerToken',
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

String? _normalizeNullable(Object? value) {
  final String? normalized = value?.toString().trim();
  if (normalized == null || normalized.isEmpty) {
    return null;
  }
  return normalized;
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
