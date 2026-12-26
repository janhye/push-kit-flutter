import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'push_registration_identity.dart';

typedef PushBackendTokenProvider = String? Function();
typedef PushBackendValueProvider = String? Function();
typedef PushBackendLogWriter = void Function(String message);
typedef PushBackendLoggingEnabledProvider = bool Function();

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

  /// Parse a business API's push-only configuration. Never pass a login
  /// response here. The legacy bearer_token must be an ingest key as well.
  static PushBackendConfig? fromIngest(Object? data) {
    if (data is! Map) return null;
    String read(String key) =>
        data[key] is String ? (data[key] as String).trim() : '';
    final ingest = read('ingest_token');
    final token = ingest.isEmpty ? read('bearer_token') : ingest;
    final config = PushBackendConfig(
      baseUrl: read('base_url'),
      tenantId: read('tenant_id'),
      appId: read('app_id'),
      bearerTokenProvider: () => token,
    );
    return config.isReadyForIngest ? config : null;
  }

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
  bool get hasScopedConfig => target.complete;
  bool get hasBearerToken => _resolveValue(bearerTokenProvider, null) != null;
  bool get isReadyForScopedRequests => hasScopedConfig && hasBearerToken;

  /// Business-provided and migrated ingest credentials require HTTPS.
  bool get isReadyForIngest =>
      isReadyForScopedRequests && target.base.startsWith('https://');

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

    final target = PushTarget(
      normalizedBaseUrl,
      normalizedTenantId,
      normalizedAppId,
    );
    if (!target.complete) {
      throw const PushBackendClientException(
        message: 'Invalid push backend address.',
        code: 'invalid_base_url',
      );
    }
    return '${target.scope}$path';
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

extension PushBackendSnapshot on PushBackendConfig {
  PushTarget get target => PushTarget(baseUrl, tenantId, appId);

  /// Resolve runtime providers together before asynchronous work begins.
  PushBackendConfig snapshot() {
    final token = bearerTokenProvider?.call();
    return PushBackendConfig(
      baseUrl: baseUrl,
      tenantId: tenantId,
      appId: appId,
      bearerTokenProvider: () => token,
    );
  }
}

extension PushBackendScopedPost on PushBackendClient {
  Future<Map<String, dynamic>> postTo(
    PushBackendConfig target,
    String path,
    Map<String, Object?> payload,
  ) => post(path, _ScopedBody(target, payload));
}

// Keep the two-argument post override used by custom transports. Routing
// metadata is deliberately outside the map entries and the JSON body.
class _ScopedBody extends MapView<String, Object?> {
  _ScopedBody(this._target, super.map);
  final PushBackendConfig _target;
}

class PushBackendClient {
  PushBackendClient({
    required this.config,
    http.Client? client,
    PushBackendLogWriter? logger,
    bool enableLogging = false,
    PushBackendLoggingEnabledProvider? loggingEnabledProvider,
  }) : _client = client ?? http.Client(),
       _logger = logger,
       _enableLogging = enableLogging,
       _loggingEnabledProvider = loggingEnabledProvider;

  static const String upsertInstallationPath = '/installations/upsert';
  static const String syncInstallationStatusPath = '/installations/status';
  static const String deactivateInstallationPath = '/installations/deactivate';
  static const String conditionalUpsertPath =
      '/installations/conditional/upsert';
  static const String conditionalStatusPath =
      '/installations/conditional/status';
  static const String conditionalDeactivatePath =
      '/installations/conditional/deactivate';
  static const String deliveredEventPath = '/events/delivered';
  static const String openEventPath = '/events/open';

  final PushBackendConfig config;
  final http.Client _client;
  final PushBackendLogWriter? _logger;
  final bool _enableLogging;
  final PushBackendLoggingEnabledProvider? _loggingEnabledProvider;

  Future<Map<String, dynamic>> post(
    String path,
    Map<String, Object?> payload,
  ) async {
    final target = payload is _ScopedBody ? payload._target : config;
    final Uri url = Uri.parse(target.resolveScopedUrl(path));
    final String bearerToken = target.resolveBearerToken();
    final Map<String, String> headers = <String, String>{
      'Accept': 'application/json',
      'Content-Type': 'application/json',
      'Authorization': 'Bearer $bearerToken',
    };
    _logRequest(method: 'POST', url: url, headers: headers, body: payload);
    http.Response response;
    try {
      response = await _client
          .post(url, headers: headers, body: jsonEncode(payload))
          .timeout(const Duration(seconds: 20));
    } on PushBackendClientException {
      rethrow;
    } on Exception catch (error) {
      _logFailure(method: 'POST', url: url, error: error);
      throw PushBackendClientException(
        message: error.toString(),
        code: 'request_failed',
      );
    }

    final Map<String, dynamic> body = _normalizeResponseBody(response.body);
    _logResponse(
      method: 'POST',
      url: url,
      statusCode: response.statusCode,
      body: body.isEmpty ? response.body : body,
    );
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

  void _logRequest({
    required String method,
    required Uri url,
    required Map<String, String> headers,
    required Object? body,
  }) {
    _writeLog(
      '[push_kit][http] request'
      '\n  method: $method'
      '\n  url: $url'
      '\n  headers: ${_formatJson(_sanitizeForLogging(headers))}'
      '\n  body: ${_formatJson(_sanitizeForLogging(body))}',
    );
  }

  void _logResponse({
    required String method,
    required Uri url,
    required int statusCode,
    required Object? body,
  }) {
    _writeLog(
      '[push_kit][http] response'
      '\n  method: $method'
      '\n  url: $url'
      '\n  status: $statusCode'
      '\n  body: ${_formatJson(_sanitizeForLogging(body))}',
    );
  }

  void _logFailure({
    required String method,
    required Uri url,
    required Object error,
  }) {
    _writeLog(
      '[push_kit][http] failure'
      '\n  method: $method'
      '\n  url: $url'
      '\n  error: $error',
    );
  }

  void _writeLog(String message) {
    if (!_isLoggingEnabled) {
      return;
    }
    final PushBackendLogWriter? writer = _logger;
    if (writer != null) {
      writer(message);
      return;
    }
    debugPrint(message);
  }

  bool get _isLoggingEnabled =>
      _loggingEnabledProvider?.call() ?? _enableLogging;

  Object? _sanitizeForLogging(Object? value, {String? key}) {
    if (value is Map) {
      return value.map<String, Object?>((Object? mapKey, Object? mapValue) {
        final String normalizedKey = mapKey.toString();
        return MapEntry(
          normalizedKey,
          _sanitizeForLogging(mapValue, key: normalizedKey),
        );
      });
    }
    if (value is List) {
      return value
          .map<Object?>((Object? item) => _sanitizeForLogging(item))
          .toList(growable: false);
    }
    if (_shouldRedactKey(key) && value != null) {
      return _maskSensitiveValue(value.toString());
    }
    return value;
  }

  bool _shouldRedactKey(String? key) {
    if (key == null) {
      return false;
    }
    switch (key.toLowerCase()) {
      case 'authorization':
      case 'token':
      case 'push_token':
      case 'access_token':
      case 'bearer_token':
        return true;
    }
    return false;
  }

  String _maskSensitiveValue(String value) {
    if (value.isEmpty) {
      return value;
    }
    if (value.length <= 8) {
      return '***';
    }
    return '${value.substring(0, 4)}***${value.substring(value.length - 4)}';
  }

  String _formatJson(Object? value) {
    if (value == null) {
      return 'null';
    }
    if (value is String) {
      return value;
    }
    try {
      return const JsonEncoder.withIndent('  ').convert(value);
    } on JsonUnsupportedObjectError {
      return value.toString();
    }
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
