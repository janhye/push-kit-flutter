import 'dart:convert';

/// A destination never contains a bearer token. Incomplete targets can only
/// constrain a later operation, never supply credentials for one.
class PushTarget {
  PushTarget(String url, this.tenant, this.app) : base = normalizeBase(url);
  final String base;
  final String tenant;
  final String app;

  static String normalizeBase(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        !['https', 'http'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return '';
    }
    return uri.normalizePath().toString().replaceFirst(RegExp(r'/+$'), '');
  }

  bool get complete => base.isNotEmpty && _validId(tenant) && _validId(app);
  static bool _validId(String value) =>
      value.isNotEmpty && value != '.' && value != '..';
  String get scope => !complete
      ? ''
      : '$base/v1/tenants/${Uri.encodeComponent(tenant)}/apps/${Uri.encodeComponent(app)}';

  static PushTarget? parse(String scope) {
    final match = RegExp(
      r'^(.+)/v1/tenants/([^/]+)/apps/([^/]+)$',
    ).firstMatch(scope);
    if (match == null) return null;
    final target = PushTarget(
      match[1]!,
      Uri.decodeComponent(match[2]!),
      Uri.decodeComponent(match[3]!),
    );
    return target.complete ? target : null;
  }

  bool matches(PushTarget other) =>
      (base.isEmpty || base == other.base) &&
      (tenant.isEmpty || tenant == other.tenant) &&
      (app.isEmpty || app == other.app);

  bool compatibleWith(PushTarget other) =>
      (base.isEmpty || other.base.isEmpty || base == other.base) &&
      (tenant.isEmpty || other.tenant.isEmpty || tenant == other.tenant) &&
      (app.isEmpty || other.app.isEmpty || app == other.app);

  Map<String, String> toMap() => {'base': base, 'tenant': tenant, 'app': app};
  factory PushTarget.fromMap(Map map) => PushTarget(
    map['base'] as String,
    map['tenant'] as String,
    map['app'] as String,
  );
}

/// Version 1 of the on-disk identity. Early previews wrote positional lists.
class PushRegistrationIdentity {
  const PushRegistrationIdentity({
    required this.tenant,
    required this.app,
    required this.user,
    required this.provider,
    required this.token,
    required this.environment,
  });
  final String tenant, app;
  final String? user, provider, token, environment;

  String encode() => jsonEncode({
    'version': 1,
    'tenant': tenant,
    'app': app,
    'user': user,
    'provider': provider,
    'token': token,
    'environment': environment,
  });

  factory PushRegistrationIdentity.decode(String raw) {
    final value = jsonDecode(raw);
    final Map fields = switch (value) {
      {'version': 1, 'tenant': String _, 'app': String _} => value,
      [
        String tenant,
        String app,
        final user,
        final provider,
        final token,
        final env,
      ] =>
        {
          'tenant': tenant,
          'app': app,
          'user': user,
          'provider': provider,
          'token': token,
          'environment': env,
        },
      _ => throw const FormatException('Invalid push identity'),
    };
    final identity = PushRegistrationIdentity(
      tenant: fields['tenant'] as String,
      app: fields['app'] as String,
      user: fields['user'] as String?,
      provider: fields['provider'] as String?,
      token: fields['token'] as String?,
      environment: fields['environment'] as String?,
    );
    if (identity.tenant.isEmpty ||
        identity.app.isEmpty ||
        ![null, 'production', 'sandbox'].contains(identity.environment)) {
      throw const FormatException('Invalid push identity');
    }
    return identity;
  }
}

class PushTargetUnavailable implements Exception {
  const PushTargetUnavailable();
}

class PushStop {
  const PushStop(
    this.target,
    this.user,
    this.reason,
    this.at,
    this.order, {
    this.environment,
  });
  final PushTarget target;
  final String? user, environment;
  final String reason, at;
  final int order;
  bool get invalid => reason == 'token_invalid';
  String get scope => target.scope;
  String encode() => jsonEncode({
    'target': target.toMap(),
    'user': user,
    'reason': reason,
    'at': at,
    if (environment != null) 'environment': environment,
  });
  factory PushStop.decode(String raw) {
    final map = jsonDecode(raw) as Map;
    return PushStop(
      PushTarget.fromMap(map['target'] as Map),
      map['user'] as String?,
      map['reason'] as String,
      map['at'] as String,
      0,
      environment: map['environment'] as String?,
    );
  }
}
