import 'dart:convert';

import 'package:http/http.dart' as http;

typedef PushBackendTokenProvider = String? Function();
typedef PushBackendValueProvider = String? Function();

class PushBackendConfig {
  PushBackendConfig({
    required String baseUrl,
    required String tenantId,
    required String appId,
    this.baseUrlProvider,
    this.tenantIdProvider,
    this.appIdProvider,
    this.bearerTokenProvider,
  }) : _baseUrl = baseUrl,
       _tenantId = tenantId,
       _appId = appId;

  PushBackendConfig.runtime({
    required this.baseUrlProvider,
    required this.tenantIdProvider,
    required this.appIdProvider,
    this.bearerTokenProvider,
  }) : _baseUrl = '',
       _tenantId = '',
       _appId = '';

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

  final String _baseUrl;
  final String _tenantId;
  final String _appId;
  final PushBackendValueProvider? baseUrlProvider;
  final PushBackendValueProvider? tenantIdProvider;
  final PushBackendValueProvider? appIdProvider;
  final PushBackendTokenProvider? bearerTokenProvider;

  String get baseUrl => _resolveValue(baseUrlProvider, _baseUrl) ?? '';
  String get tenantId => _resolveValue(tenantIdProvider, _tenantId) ?? '';
  String get appId => _resolveValue(appIdProvider, _appId) ?? '';
  bool get hasScopedConfig =>
      _resolveValue(baseUrlProvider, _baseUrl) != null &&
      _resolveValue(tenantIdProvider, _tenantId) != null &&
      _resolveValue(appIdProvider, _appId) != null;
  bool get hasBearerToken => _resolveValue(bearerTokenProvider, null) != null;
  bool get isReadyForScopedRequests => hasScopedConfig && hasBearerToken;

  String resolveScopedUrl(String path) {
    final String? normalizedBaseUrl = _resolveValue(baseUrlProvider, _baseUrl);
    if (normalizedBaseUrl == null) {
      throw const PushBackendClientException(
        message: 'Push backend base URL is empty.',
        code: 'missing_base_url',
      );
    }
    final String? normalizedTenantId = _resolveValue(
      tenantIdProvider,
      _tenantId,
    );
    if (normalizedTenantId == null) {
      throw const PushBackendClientException(
        message: 'Push backend tenant ID is empty.',
        code: 'missing_tenant_id',
      );
    }
    final String? normalizedAppId = _resolveValue(appIdProvider, _appId);
    if (normalizedAppId == null) {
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
    final String? token = _resolveValue(bearerTokenProvider, null);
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

String? _resolveValue(PushBackendValueProvider? provider, String? fallback) {
  return _normalizeNullable(provider?.call()) ?? _normalizeNullable(fallback);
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
