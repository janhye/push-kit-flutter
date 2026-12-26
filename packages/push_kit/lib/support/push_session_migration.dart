part of 'push_kit_support_service.dart';

extension _SessionMigration on _PushSessionSync {
  // App journals can contain several attempts for the same target. Secure the
  // original keys first. A crash before the single state commit is retryable.
  Future<void> _importBindings(bool Function() current) async {
    final load = service.config.loadLegacyBindings;
    if (load == null || _imported || !current()) return;
    final id = store.installationId;
    final batch = await load(id).timeout(const Duration(seconds: 10));
    if (!current()) return;
    final updates = <String, Map<String, String?>>{};
    final owners = <String, Set<String?>>{};
    for (final record in batch.records) {
      if (record.installationId != id) continue;
      final config = record.config.snapshot();
      if (!config.isReadyForScopedRequests ||
          !config.target.base.startsWith('https://')) {
        throw const FormatException('Invalid legacy push destination');
      }
      final scope = config.target.scope;
      // A prior import or managed login supersedes this journal. In
      // particular, never reactivate an old exit after a process restart.
      if (store.read(scope, 'bindingAcknowledged') != null &&
          store.read(scope, PushInstallationStore.pendingReason) == null) {
        continue;
      }
      try {
        await _keys.remember(id, config, current);
      } on Exception {
        service._appendEvent('push_key_storage_unavailable');
        rethrow;
      }
      final intent = store.read(scope, 'sessionIntent');
      if (intent != null &&
          store.read(scope, PushInstallationStore.pendingReason) == 'logout') {
        if (!await _markRetention(scope, current)) return;
        continue;
      }
      if (!current()) return;
      final users = owners.putIfAbsent(
        scope,
        () => _possibleUsers(scope).toSet(),
      );
      users.add(record.userId);
      final update = updates.putIfAbsent(
        scope,
        () => {'legacyExit': 'true', 'retainedKey': 'true'},
      );
      update['possibleOwners'] = jsonEncode(users.toList());
      if (record.logoutAt != null || intent != null) {
        final time = record.logoutAt ?? DateTime.now();
        update[PushInstallationStore.pendingReason] = 'logout';
        update[PushInstallationStore.pendingUser] = record.userId;
        update['deactivatedAt'] = time.toUtc().toIso8601String();
      }
    }
    if (!current()) return;
    if (updates.isNotEmpty) {
      final epoch = await store.planSession(
        expectedEpoch: _epoch,
        nextEpoch: _epoch!,
        target: _PushSessionSync._empty.target,
        plan: () => current() ? updates : {},
      );
      if (!current() || epoch == null) return;
      final user =
          store.read('', PushInstallationStore.pendingUser) ??
          store.read('', 'legacyUser');
      if (updates.length == 1 &&
          (user == null || owners.values.single.contains(user))) {
        await store.adoptInstallation(
          PushTarget.parse(updates.keys.single)!,
          _epoch!,
        );
      }
    }
    if (!current()) return;
    _imported = true;
    if (batch.onImported case final retire?) unawaited(_retireImport(retire));
  }

  Future<void> _retireImport(Future<void> Function() retire) async {
    try {
      await retire().timeout(const Duration(seconds: 10));
    } catch (_) {
      _imported = false;
      if (!service._disposed) {
        service._appendEvent('push_migration_cleanup_pending');
      }
    }
  }

  bool _sameLegacyOwner(PushSession state) {
    final users = <String>{
      ?store.read('', 'legacyUser'),
      ?store.read('', PushInstallationStore.pendingUser),
    };
    return users.length == 1 && users.single == state.userId;
  }

  void _releaseLookup(int sequence, int number) {
    if (_legacyLookup != sequence ||
        !_legacyRequests.remove(number) ||
        _legacyRequests.isNotEmpty) {
      return;
    }
    _legacyLookup = null;
    if (!service._disposed &&
        sequence != generation &&
        ownsSession &&
        account.active) {
      unawaited(run());
    }
  }

  // A late authenticated result may complete only its own original exit.
  Future<void> _restoreAuthenticatedTarget(
    PushSession state,
    PushBackendConfig config,
    int sequence,
  ) async {
    if (!service.config.migrateAuthenticatedInstallation ||
        state.userId == null ||
        !config.isReadyForScopedRequests ||
        !store.hasUnscopedInstallation ||
        !_sameLegacyOwner(state) ||
        _legacyLookup != null && sequence != _legacyLookup) {
      return;
    }
    await store.adoptInstallation(config.target, _epoch!);
    if (sequence == _legacyLookup) {
      _legacyRequests.clear();
      _legacyLookup = null;
    }
  }
}
