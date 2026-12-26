// Optional adapter for apps which used the push.account.v1 secure journal.
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'support/push_kit_support_config.dart';
import 'support/push_backend_client.dart';

/// Import verified entries only. A record with no known destination stays
/// local and cannot be completed with a different user's credentials.
Future<PushLegacyBindings> loadPushAccountV1(String installationId) async {
  const storage = FlutterSecureStorage(
    aOptions: AndroidOptions(storageNamespace: 'push_logout'),
    iOptions: IOSOptions(
      accountName: 'push_logout',
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );
  final key = 'push.account.v1.$installationId';
  final raw = await storage.read(key: key);
  if (raw == null) return const PushLegacyBindings([]);
  final Object? parsed;
  try {
    parsed = jsonDecode(raw);
  } on FormatException {
    return const PushLegacyBindings([]);
  }
  if (parsed is! Map) return const PushLegacyBindings([]);
  final remaining = Map.of(parsed);
  final imported = <PushLegacyBinding>[];
  for (final slot in remaining.keys.toList()) {
    final entry = remaining[slot];
    if (entry is! Map || entry['user'] is! String || entry['url'] == null) {
      continue;
    }
    final user = entry['user'] as String;
    final at = entry['logoutAt'];
    final logout = at is String ? DateTime.tryParse(at) : null;
    if (user.isEmpty || at != null && logout == null) continue;
    final tokens = <String>{
      if (entry['token'] case final String token) token,
      if (entry['previousToken'] case final String old) old,
      if (entry['lastAttempt'] case final String last) last,
    };
    if (entry['credentialHistory'] case final String history) {
      try {
        final values = jsonDecode(history);
        if (values is List) tokens.addAll(values.whereType<String>());
      } on FormatException {
        // The primary credential remains independently usable.
      }
    }
    final start = imported.length;
    for (final token in tokens) {
      final config = PushBackendConfig.fromIngest({
        'base_url': entry['url'],
        'tenant_id': entry['tenant'],
        'app_id': entry['app'],
        'ingest_token': token,
      });
      if (config == null) continue;
      final scope = config.resolveScopedUrl(
        PushBackendClient.deactivateInstallationPath,
      );
      if (slot != scope &&
          !(at != null &&
              entry['priorScope'] == scope &&
              slot == 'prior/$scope/$user/$at')) {
        continue;
      }
      imported.add(
        PushLegacyBinding(
          installationId: installationId,
          config: config,
          userId: user,
          logoutAt: logout,
        ),
      );
    }
    if (imported.length > start) remaining.remove(slot);
  }
  return PushLegacyBindings(
    imported,
    onImported: () async {
      if (imported.isEmpty || await storage.read(key: key) != raw) return;
      if (remaining.isEmpty) {
        await storage.delete(key: key);
      } else {
        await storage.write(key: key, value: jsonEncode(remaining));
      }
    },
  );
}
