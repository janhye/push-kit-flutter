part of 'push_kit_support_service.dart';

// Receipts are applied with the same local revision that published the
// request. Server binding versions independently fence delayed HTTP writes.
extension _SessionWrites on _PushSessionSync {
  int? _version(_Operation op, Map data) {
    if (data['installation_id'] != store.installationId ||
        data.containsKey('tenant_id') &&
            data['tenant_id'] != op.target.tenant ||
        data.containsKey('app_id') && data['app_id'] != op.target.app ||
        data['binding_version'] is! int) {
      return null;
    }
    final value = data['replayed'] == true
        ? data['current_binding_version']
        : data['binding_version'];
    return value is int && value >= 0 ? value : null;
  }

  static const _clearStop = <String, String?>{
    'stopWrite': null,
    'stopTried': null,
    PushInstallationStore.pendingReason: null,
    PushInstallationStore.pendingUser: null,
    'deactivatedAt': null,
  };

  Future<void> _resumeAfterInvalidation(
    String scope,
    int version,
    int revision,
  ) async {
    // A missing installation or a different owner cannot be invalidated by
    // this operation. Keep rejecting the old token until we get a new one.
    if (await service._save(scope, {
      ..._clearStop,
      'bindingVersion': '$version',
      'needsBinding': 'true',
      'snapshot': null,
    }, expected: revision)) {
      _error('push_token_pending');
    }
  }

  Future<void> _deactivate(_Operation op, bool Function() current) async {
    final scope = op.scope;
    String? read(String key) => store.read(scope, key);
    final maxAttempts = 3 + _owners(scope).length * 2;
    for (var attempt = 0; attempt < maxAttempts && current(); attempt++) {
      var revision = store.revision(scope);
      final reason = read(PushInstallationStore.pendingReason);
      if (reason == null) return;
      final saved = read('stopWrite');
      final body = saved != null
          ? jsonDecode(saved) as Map<String, dynamic>
          : <String, dynamic>{
              'installation_id': store.installationId,
              'user_id': read(PushInstallationStore.pendingUser),
              'reason': reason,
              'deactivated_at': read('deactivatedAt') ?? op.at,
              'expected_binding_version': int.parse(
                read('bindingVersion') ?? '0',
              ),
              'operation_id': _operationId(),
            };
      if (saved == null) {
        if (!await service._save(scope, {
              'stopWrite': jsonEncode(body),
            }, expected: revision) ||
            !current()) {
          return;
        }
        revision++;
      }
      final invalid = reason == 'token_invalid';
      final Map<String, dynamic> response;
      try {
        response = await service._backendClient.postTo(
          op.backend,
          PushBackendClient.conditionalDeactivatePath,
          body,
        );
      } on PushBackendClientException catch (e) {
        if (!current()) return;
        if (!invalid || e.code != '4001004') rethrow;
        await _resumeAfterInvalidation(scope, 0, revision);
        return;
      }
      if (!current()) return;
      final data = response['data'];
      if (data is! Map || data['processed'] != true) {
        _error('push_deactivate_unconfirmed');
        return;
      }
      final version = _version(op, data);
      if (version == null || version < 1) {
        _error('push_deactivate_unconfirmed');
        return;
      }
      final changed =
          data['result'] == 'version_mismatch' ||
          version != data['binding_version'];
      if (invalid && (changed || data['result'] == 'user_mismatch')) {
        await _resumeAfterInvalidation(scope, version, revision);
        return;
      }
      final unconfirmedLogin =
          read('pendingWrite') != null && read('writeRolledBack') == null;
      if (changed) {
        if (read('needsBinding') != null &&
            unconfirmedLogin &&
            reason == 'logout') {
          // A conflicting version can be the unconfirmed new login. The
          // active session must resolve it through its registration request.
          _error('push_binding_changed');
          return;
        }
        if (!await service._save(scope, {
          'bindingVersion': '$version',
          'stopWrite': null,
          'stopTried': null,
        }, expected: revision)) {
          return;
        }
        continue;
      }
      if (!invalid && data['result'] == 'user_mismatch') {
        final tried = <String?>{
          ...(jsonDecode(read('stopTried') ?? '[]') as List).cast<String?>(),
          body['user_id'] as String?,
        };
        final options = _owners(
          scope,
        ).where((id) => !tried.contains(id)).toList();
        // 0.8 persisted only the last acknowledged user. A later login
        // could have committed without a response. Only retire the exact
        // version of a migrated target no longer in use by a registration.
        if (options.isEmpty &&
            read(PushInstallationStore.status) == 'deactivated' &&
            !unconfirmedLogin &&
            read('legacyExit') == 'true' &&
            !tried.contains(null) &&
            body['expected_binding_version'] == version &&
            version > 0) {
          options.add(null);
        }
        if (options.isNotEmpty) {
          if (!await service._save(scope, {
            PushInstallationStore.pendingUser: options.first,
            'stopWrite': null,
            'stopTried': jsonEncode(tried.toList()),
            'bindingVersion': '$version',
          }, expected: revision)) {
            return;
          }
          continue;
        }
      }
      if (!(invalid
          ? data['result'] == 'token_invalid'
          : const [
              'deactivated',
              'already_deactivated',
            ].contains(data['result']))) {
        _error('push_deactivate_unconfirmed');
        return;
      }
      if (!await service._persistLastSync(
        scope,
        expected: revision,
        action: 'deactivate:$reason',
        changes: {
          'bindingVersion': '$version',
          ..._clearStop,
          if (invalid) ...{
            'invalidToken': read('invalidToken') ?? '',
            'snapshot': null,
          },
          if (!invalid) ...{
            'identity': null,
            'bindingAcknowledged': 'true',
            // This confirmed stop fenced all registrations with a prior version.
            'pendingWrite': null,
            'attemptedRegistration': null,
            'legacyExit': null,
            'needsApnsToken': null,
            if (service.config.retainIngestKey || read('retainedKey') != null)
              'eraseKey': 'true',
            'retainedKey': null,
            'previousOwner': null,
            'possibleOwners': null,
            PushInstallationStore.status: 'deactivated',
          },
        },
      )) {
        return;
      }
      if (current() && invalid) service._lastError = null;
      return;
    }
    if (current()) _error('push_binding_changed');
  }

  // A reply confirming rollback applies to one HTTP attempt only. A prior
  // timeout on the same operation ID still means a binding may exist.
  Future<void> _firstRejected(String scope, String attemptId) async {
    final task = _planning.then((_) async {
      String? read(String key) => store.read(scope, key);
      if (!ownsSession ||
          read('attemptedRegistration') != attemptId ||
          read('legacyExit') != null ||
          read('identity') != null ||
          read('bindingVersion') != null) {
        return;
      }
      final closing = read(PushInstallationStore.pendingReason) == 'logout';
      if (await service._save(scope, {
            'attemptedRegistration': null,
            if (closing) ...{
              ..._clearStop,
              if (read('retainedKey') != null) 'eraseKey': 'true',
              'retainedKey': null,
            },
          }) &&
          closing &&
          !service._disposed) {
        unawaited(run());
      }
    });
    _planning = task.catchError((Object _) {});
    await task;
  }

  Future<void> _send(
    _Operation op,
    PushTokenResult token,
    bool Function() current,
    bool heartbeat,
  ) async {
    final scope = op.scope;
    String? read(String key) => store.read(scope, key);
    for (var attempt = 0; attempt < 3 && current(); attempt++) {
      var revision = store.revision(scope);
      final saved = read('pendingWrite');
      final status = saved != null
          ? read('writePath') == PushBackendClient.conditionalStatusPath
          : heartbeat &&
                read('needsBinding') == null &&
                read('tokenRejected') == null &&
                read('identity') != null &&
                PushRegistrationIdentity.decode(read('identity')!).token ==
                    token.token;
      final path = status
          ? PushBackendClient.conditionalStatusPath
          : PushBackendClient.conditionalUpsertPath;
      final Map<String, dynamic> body;
      if (saved != null) {
        body = jsonDecode(saved) as Map<String, dynamic>;
      } else {
        body =
            Map.of(
              service._buildInstallationPayload(
                info: service._platformInfo!,
                tokenResult: status ? null : token,
                userId: op.userId,
                installationStatus: 'active',
                lastSeenAt: attempt == 0 ? op.at : service._nowIso8601(),
              ),
            )..addAll({
              'expected_binding_version': int.parse(
                read('bindingVersion') ?? '0',
              ),
              'operation_id': _operationId(),
              if (read('needsBinding') != null)
                'binding_mode': op.userId == null ? 'anonymous' : 'login',
            });
        if (op.userId == null) body.remove('user_id');
      }
      final first =
          !status && read('bindingVersion') == null && !_mayBeRegistered(scope);
      final priorUncertain = saved != null && read('writeRolledBack') == null;
      final attemptId = saved == null
          ? body['operation_id'] as String
          : _operationId();
      final recorded = await service._save(scope, {
        'attemptedRegistration': attemptId,
        'writeRolledBack': null,
        // A refresh may arrive while a different registration is being
        // replayed. Persist the newest token independently of that body.
        'snapshot': encodePushSnapshot(token),
        'needsApnsToken': null,
        if (saved == null) ...{
          'pendingWrite': jsonEncode(body),
          'writePath': path,
        },
      }, expected: revision);
      if (!recorded || !current()) {
        if (first) await _firstRejected(scope, attemptId);
        return;
      }
      revision++;
      final Map<String, dynamic> response;
      try {
        response = await service._backendClient.postTo(op.backend, path, body);
      } on PushBackendClientException catch (e) {
        // A bare 503/404 or a timeout is inconclusive.
        if (e.code == '5000002' || _denied(e)) {
          if (first) {
            await _firstRejected(scope, attemptId);
          } else if (!priorUncertain && current()) {
            // Preserve the request for a retry, but allow a previous exit
            // to advance if no attempt of this login could have committed.
            await service._save(scope, {
              'writeRolledBack': 'true',
            }, expected: revision);
          }
        }
        rethrow;
      }
      if (!current()) return;
      final data = response['data'];
      if (data is! Map) {
        _error('push_unconfirmed');
        return;
      }
      final version = _version(op, data);
      if (version == null) {
        _error('push_unconfirmed');
        return;
      }
      if (data['result'] == 'version_mismatch' ||
          data['result'] == 'stale' ||
          version != data['binding_version']) {
        if (!await service._save(scope, {
          'bindingVersion': '$version',
          'pendingWrite': null,
          // Clock skew alone does not begin another login or fence messages.
          if (data['result'] != 'stale' || version != data['binding_version'])
            'needsBinding': 'true',
        }, expected: revision)) {
          return;
        }
        continue;
      }
      if (data['result'] != 'applied' ||
          version == 0 ||
          data[status ? 'synced' : 'registered'] != true ||
          !status && data['user_bound'] != (op.userId != null)) {
        _error('push_unconfirmed');
        return;
      }
      final accepted = status || data['token_accepted'] == true;
      final changes = <String, String?>{
        'bindingVersion': '$version',
        'pendingWrite': null,
        'needsBinding': null,
        'owner': jsonEncode(op.userId),
        'bindingAcknowledged': 'true',
        'attemptedRegistration': null,
        'legacyExit': null,
        PushInstallationStore.status: 'active',
        'previousOwner': null,
        'possibleOwners': null,
        ..._clearStop,
        'tokenRejected': accepted
            ? null
            : body['token_updated_at'] as String? ?? '',
        'invalidToken': null,
        if (!status)
          'identity': PushRegistrationIdentity(
            tenant: op.target.tenant,
            app: op.target.app,
            user: op.userId,
            provider: body['provider'],
            token: body['push_token'],
            environment: body['apns_environment'],
          ).encode(),
      };
      if (!accepted) {
        final replacement =
            body['push_token'] != token.token ||
            body['token_updated_at'] !=
                token.lastUpdatedAt?.toUtc().toIso8601String();
        if (!await service._save(scope, {
              ...changes,
              'snapshot': replacement ? encodePushSnapshot(token) : null,
            }, expected: revision) ||
            !current()) {
          return;
        }
        if (replacement) continue;
        service._tokenResult = null;
        _error('push_token_rejected');
        return;
      }
      changes['snapshot'] = encodePushSnapshot(token);
      if (!await service._persistLastSync(
        scope,
        action: status ? 'status:session' : 'upsert:session',
        expected: revision,
        changes: changes,
      )) {
        return;
      }
      if (!current()) return;
      if (op.userId != null &&
          service.config.migrateAuthenticatedInstallation &&
          _legacyLookup == null &&
          store.hasUnscopedInstallation) {
        // Only a confirmed login can supersede an unattributed old record.
        // Never submit its user ID, token, or logout to the new endpoint.
        await store.adoptInstallation(op.target, _epoch!);
        if (!current()) return;
      }
      service._lastError = null;
      try {
        await _keys.remember(
          store.installationId,
          op.backend,
          current,
          confirmed: true,
        );
        if (current() &&
            service.config.retainIngestKey &&
            read('eraseKey') != null) {
          await service._save(scope, {'eraseKey': null});
        }
      } on Exception {
        service._appendEvent('push_key_storage_unavailable');
      }
      if (!current()) return;
      confirmed = generation;
      await _present(active: true, clear: false);
      if (!status && body['push_token'] != token.token ||
          status &&
              PushRegistrationIdentity.decode(read('identity')!).token !=
                  token.token) {
        continue;
      }
      return;
    }
    if (current()) _error('push_binding_changed');
  }
}
