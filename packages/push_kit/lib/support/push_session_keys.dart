part of 'push_kit_support_service.dart';

/// Only dedicated app ingest keys can be retained. A previous credential is
/// only ever used for cleanup at the exact destination it came from.
class _SessionKeys {
  _SessionKeys(this.retain);
  final bool retain;
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(storageNamespace: 'push_kit_ingest'),
    iOptions: IOSOptions(
      accountName: 'push_kit_ingest',
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );
  final _memory = <String, List<String>>{};
  static Future<void> _tail = Future.value();
  String _id(String install, String scope) =>
      'push_kit_${base64UrlEncode(utf8.encode(jsonEncode([install, scope])))}';

  Future<T> _serial<T>(Future<T> Function() action) {
    final next = _tail.then((_) => action());
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<List<String>> _read(String id) async {
    if (!retain) return _memory[id] ?? [];
    final json = await _storage.read(key: id);
    return json == null ? [] : (jsonDecode(json) as List).cast<String>();
  }

  void stage(String install, PushBackendConfig config) {
    final id = _id(install, config.target.scope);
    _memory[id] = <String>{
      config.resolveBearerToken(),
      ...?_memory[id],
    }.toList();
  }

  Future<void> remember(
    String install,
    PushBackendConfig config,
    bool Function() current, {
    bool confirmed = false,
  }) => _serial(() async {
    if (!current()) return;
    final id = _id(install, config.target.scope);
    final key = config.resolveBearerToken();
    final saved = _memory[id] ?? [];
    stage(install, config);
    final previous = confirmed ? <String>[] : await _read(id);
    if (!current()) return;
    // A lost response may have accepted any attempted key. Keep candidates
    // for that one destination until a successful write confirms the rotation.
    final values = <String>{
      key,
      ...previous,
      if (!confirmed) ...saved,
    }.toList();
    _memory[id] = values;
    if (retain) await _storage.write(key: id, value: jsonEncode(values));
  });

  Future<List<PushBackendConfig>> forStop(
    String install,
    PushTarget target,
    PushBackendConfig runtime, {
    PushBackendConfig? original,
    required bool Function() current,
    required void Function() onStorageFailure,
  }) => _serial(() async {
    final id = _id(install, target.scope);
    final keys = <String>{
      if (runtime.target.scope == target.scope && runtime.hasBearerToken)
        runtime.resolveBearerToken(),
      if (original != null &&
          original.target.scope == target.scope &&
          original.hasBearerToken)
        original.resolveBearerToken(),
      ...?_memory[id],
    };
    if (retain) {
      try {
        final saved = await _read(id);
        keys.addAll(saved);
        // The first login can be interrupted after staging its key but
        // before persisting it. An offline exit still needs it on restart.
        if (current() && keys.any((key) => !saved.contains(key))) {
          await _storage.write(key: id, value: jsonEncode(keys.toList()));
        }
      } catch (_) {
        onStorageFailure();
        if (keys.isEmpty) {
          throw const PushKitException(
            code: 'push_key_storage_unavailable',
            message: 'Stored push configuration is temporarily unavailable.',
          );
        }
      }
    }
    return [
      for (final key in keys)
        PushBackendConfig(
          baseUrl: target.base,
          tenantId: target.tenant,
          appId: target.app,
          bearerTokenProvider: () => key,
        ),
    ];
  });
  Future<void> forget(
    String install,
    String scope,
    bool Function() current, {
    required bool persisted,
  }) => _serial(() async {
    if (!current()) return;
    final id = _id(install, scope);
    _memory.remove(id);
    if (retain || persisted) await _storage.delete(key: id);
  });
}
