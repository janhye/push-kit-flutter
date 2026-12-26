part of 'push_kit_support_service.dart';

extension _SessionIntent on PushSession {
  String get intent => jsonEncode([active, userId, loginId]);
}

String _operationId() {
  final random = Random.secure();
  return base64UrlEncode(List.generate(18, (_) => random.nextInt(256)));
}

typedef _SessionAttempt = ({
  PushSession state,
  String intent,
  int sequence,
  bool renew,
  PushTokenResult? refresh,
  bool fetchOnly,
  bool invalid,
  bool heartbeat,
});

/// A managed service shares native token acquisition and durable installation
/// storage with the original API. Conditional writes never use a legacy route.
class _PushSessionSync {
  _PushSessionSync(this.service);
  final PushKitSupportService service;
  Future<void> latest = Future.value();
  PushSession get account => service.config.session!.value;
  bool _sameSession(PushSession state) =>
      account.active == state.active &&
      account.restoring == state.restoring &&
      account.userId == state.userId &&
      account.loginId == state.loginId;
  PushInstallationStore get store => service._store!;

  late final _keys = _SessionKeys(service.config.retainIngestKey);
  String? _epoch;
  Future<void> _tail = Future.value(), _planning = Future.value();
  Timer? _retry;
  int _retryCount = 0;
  bool get stopped => forcedStop || (!account.restoring && !account.active);
  bool get ownsSession =>
      service._store == null || _epoch == null || store.managedEpoch == _epoch;
  void dispose() {
    _retry?.cancel();
  }

  static final _empty = PushBackendConfig(baseUrl: '', tenantId: '', appId: '');
  PushBackendConfig? _loaded;
  int _lookupNumber = 0;
  bool _reloadRejectedKey = false;
  PushBackendConfig? get destination =>
      service.config.loadBackend == null || stopped ? null : _loaded ?? _empty;
  bool _imported = false;
  int? _legacyLookup;
  final Set<int> _legacyRequests = {};
  bool _migrationPending = false;
  bool _restoring = false;
  PushTapEvent? _coldTap;
  bool deferTap(PushTapEvent tap) {
    if (stopped ||
        (!account.restoring && !tap.launchedFromTerminated) ||
        confirmed == generation) {
      return false;
    }
    _coldTap = tap;
    return true;
  }

  void _releaseTap() {
    final tap = _coldTap;
    _coldTap = null;
    if (tap != null) unawaited(service._receive(tap.message, tap: tap));
  }

  int generation = 0;
  bool forcedStop = false;
  String? lastIntent;
  int? confirmed;
  static const _channel = MethodChannel(PushKitChannels.method);
  Future<void> _present({required bool active, required bool clear}) async {
    try {
      await _channel.invokeMethod<void>('updatePushPresentation', {
        'user': active ? account.userId : null,
        'active':
            active &&
            !_migrationPending &&
            store.canAttribute(service._currentScope, service._currentUserId),
        'clear': clear,
      });
    } on MissingPluginException {
      // Tests and custom transports may not have an OS notification center.
    } on PlatformException {
      service._appendEvent('push_presentation_unavailable');
    }
  }

  Future<bool> accepts(
    _Operation op,
    PushMessage message,
    PushTapEvent? tap,
  ) async {
    final seq = generation;
    bool eligible() =>
        seq == generation &&
        !_migrationPending &&
        ownsSession &&
        account.active &&
        !forcedStop &&
        service._current(op) &&
        op.target.complete &&
        PushRecipient.matches(
          message,
          op.userId,
          tap: tap?.rawPayload,
          allowUnaddressed: op.userId == null,
        );
    if (!eligible()) return false;
    if (confirmed != seq) await latest;
    if (!eligible() || confirmed != seq || service._store == null) return false;
    try {
      await store.refresh(op.target, adoptLegacy: false);
    } catch (_) {
      service._storageError();
      return false;
    }
    return eligible() &&
        store.canAttribute(op.scope, op.userId) &&
        store.read(op.scope, 'owner') == jsonEncode(op.userId) &&
        store.read(op.scope, PushInstallationStore.status) == 'active' &&
        store.read(op.scope, 'needsBinding') == null;
  }

  Future<void> stop(String reason) {
    if (reason == 'token_invalid') return run(invalid: true);
    forcedStop = true;
    return run();
  }

  Future<void> run({
    bool reload = false,
    bool change = false,
    PushTokenResult? refresh,
    bool fetchOnly = false,
    bool invalid = false,
    bool heartbeat = false,
  }) {
    if (service._disposed) return Future.value();
    if (change) forcedStop = false;
    if (_reloadRejectedKey) {
      reload = true;
      _reloadRejectedKey = false;
    }
    final state = forcedStop ? const PushSession.signedOut() : account;
    if (reload || change || !state.active) _loaded = null;
    final wasRestoring = _restoring;
    _restoring = state.restoring;
    if (stopped || change && !wasRestoring) _coldTap = null;
    final op = service._capture();
    final intent = state.intent;
    final localKey = jsonEncode([
      service.config.loadBackend == null ? op.scope : '',
      intent,
      state.restoring,
    ]);
    if (state.loginId != null && localKey == lastIntent) change = false;
    if (change ||
        localKey != lastIntent ||
        invalid ||
        reload && service.config.loadBackend != null) {
      generation++;
      confirmed = null;
      _retryCount = 0;
      _retry?.cancel();
      _tail = Future.value();
      if (ownsSession) {
        unawaited(
          _present(
            active: false,
            clear:
                !state.restoring &&
                (!state.active ||
                    lastIntent != null && !wasRestoring && change),
          ),
        );
      }
    }
    lastIntent = localKey;
    // Capture legacy preferences synchronously, before the app can clear them.
    unawaited(service._ensureStorage(op));
    final _SessionAttempt attempt = (
      state: state,
      intent: intent,
      sequence: generation,
      renew: change && !wasRestoring,
      refresh: refresh,
      fetchOnly: fetchOnly,
      invalid: invalid,
      heartbeat: heartbeat,
    );
    final task = _tail.then((_) => _run(op, attempt));
    _tail = task.catchError((Object _) {});
    return latest = task;
  }

  List<String?> _owners(String scope) =>
      (jsonDecode(store.read(scope, 'possibleOwners') ?? '[]') as List)
          .cast<String?>();

  List<String?> _possibleUsers(String scope) {
    String? read(String key) => store.read(scope, key);
    return <String?>{
      ?read(PushInstallationStore.pendingUser),
      if (read('owner') case final owner?) jsonDecode(owner) as String?,
      if (read('identity') case final identity?)
        PushRegistrationIdentity.decode(identity).user,
      ?read('legacyUser'),
      ..._owners(scope),
    }.toList();
  }

  bool _mayBeRegistered(String scope) {
    String? read(String key) => store.read(scope, key);
    return read(PushInstallationStore.pendingReason) != null ||
        // A saved body can be awaiting retry after a definite rollback.
        // Only a transmitted attempt is evidence of a possible binding.
        read('attemptedRegistration') != null ||
        read('needsApnsToken') != null ||
        read('legacyUser') != null ||
        read('identity') != null ||
        read(PushInstallationStore.status) == 'active' ||
        store.hasLegacyRegistration(scope);
  }

  // Older clients could clear their local account while the backend kept
  // the binding. Keep the distinction between an unknown owner and a new ID.
  bool _legacyBinding(String scope) =>
      store.read(scope, 'legacyExit') == 'true' ||
      (store.read(scope, 'bindingVersion') == null &&
          store.read(scope, 'sessionIntent') == null &&
          _mayBeRegistered(scope));

  Map<String, String?> _logout(String scope, String at) {
    String? read(String field) => store.read(scope, field);
    final users = _possibleUsers(scope);
    final pending = read(PushInstallationStore.pendingReason);
    final known = users.firstOrNull;
    final needsStop = _mayBeRegistered(scope);
    return {
      'sessionIntent': const PushSession.signedOut().intent,
      'recipientHistory': store.rememberRecipients(scope, users),
      'possibleOwners': jsonEncode(users),
      if (_legacyBinding(scope)) 'legacyExit': 'true',
      if (!needsStop && read('retainedKey') != null) ...{
        'eraseKey': 'true',
        'retainedKey': null,
      },
      'pendingWrite': null,
      'sessionAt': at,
      'owner': null,
      'needsBinding': null,
      'legacyUser': null,
      PushInstallationStore.status: 'deactivated',
      if (pending != 'logout' || read('sessionIntent') == null) ...{
        'stopWrite': null,
        'stopTried': null,
        PushInstallationStore.pendingReason: needsStop ? 'logout' : null,
        PushInstallationStore.pendingUser: needsStop ? known : null,
        'deactivatedAt': !needsStop
            ? null
            : pending == 'logout'
            ? read('deactivatedAt') ?? at
            : at,
      },
    };
  }

  Future<bool> _claim(
    _Operation op,
    PushSession state,
    String intent,
    bool change,
    bool invalid,
    bool Function() live,
  ) async {
    // A new user's configuration cannot prove where an unscoped exit
    // belongs. Only the original destination may claim a partial record.
    final original = service._backendClient.config.target;
    await store.refresh(original);
    if (!live()) return false;
    final nextEpoch = _operationId();
    var clear = false;
    final epoch = await store.planSession(
      expectedEpoch: _epoch,
      nextEpoch: nextEpoch,
      target: op.target,
      plan: () {
        final changes = <String, Map<String, String?>>{};
        if (!live()) return changes;
        // 0.9 can have multiple historical targets. Retire each active one
        // with credentials scoped to that destination, even on a cold logout.
        for (final target in store.legacyActiveTargets) {
          if (target.scope == op.scope) continue;
          // The last owner may only be the last *acknowledged* login.
          // A missing current configuration cannot establish ownership.
          changes[target.scope] = _logout(target.scope, op.at);
          clear = true;
        }
        final prior = store.managedTarget;
        if (prior != null &&
            prior.scope != op.scope &&
            !changes.containsKey(prior.scope)) {
          final previousIntent = store.read(prior.scope, 'sessionIntent');
          final different =
              op.target.complete || !prior.compatibleWith(op.target);
          if (state.active &&
              !different &&
              previousIntent == intent &&
              store.read(prior.scope, 'needsBinding') != null) {
            // Missing configuration is not a sign-out. Keep the pending
            // login as a fence against rebasing a previous account's exit.
            if (store.read(prior.scope, PushInstallationStore.pendingReason) ==
                null) {
              final exit = _priorExit(prior.scope, op.userId, op.at);
              if (exit != null) changes[prior.scope] = exit;
            }
          } else if (previousIntent != const PushSession.signedOut().intent &&
              (!state.active ||
                  different ||
                  _legacyBinding(prior.scope) ||
                  _possibleUsers(prior.scope).any((id) => id != op.userId))) {
            changes[prior.scope] = _logout(prior.scope, op.at);
            clear = true;
          }
        }
        if (store.hasUnscopedInstallation &&
            !store.hasUnscopedLogout &&
            (!state.active || op.target.complete)) {
          changes[''] = {
            PushInstallationStore.status: 'deactivated',
            PushInstallationStore.pendingReason: 'logout',
            PushInstallationStore.pendingUser: store.read('', 'legacyUser'),
            'deactivatedAt': op.at,
          };
        }
        if (!op.target.complete) return changes;
        String? read(String key) => store.read(op.scope, key);
        if (read('sessionIntent') != intent ||
            change && state.active ||
            invalid ||
            state.active &&
                read(PushInstallationStore.pendingReason) == 'logout' &&
                read('needsBinding') == null) {
          final pending = read(PushInstallationStore.pendingReason) == 'logout';
          final users = _possibleUsers(op.scope);
          final legacy = _legacyBinding(op.scope);
          final previous = users.isEmpty && !legacy
              ? null
              : jsonEncode(users.firstOrNull);
          clear =
              clear ||
              previous != null && previous != jsonEncode(op.userId) ||
              !state.active;
          changes[op.scope] = !state.active
              ? _logout(op.scope, op.at)
              : {
                  'sessionIntent': intent,
                  if (legacy) 'legacyExit': 'true',
                  if (read('sessionIntent') == null &&
                      _mayBeRegistered(op.scope))
                    'attemptedRegistration': 'legacy',
                  'recipientHistory': store.rememberRecipients(op.scope, [
                    ...users,
                    op.userId,
                  ]),
                  'sessionAt': op.at,
                  'owner': jsonEncode(op.userId),
                  'previousOwner': previous ?? read('previousOwner'),
                  'possibleOwners': jsonEncode(
                    <String?>{
                      if (previous != null) jsonDecode(previous) as String?,
                      ...users,
                    }.toList(),
                  ),
                  'needsBinding': invalid ? read('needsBinding') : 'true',
                  'pendingWrite': null,
                  'legacyUser': null,
                  if (!pending) ...{
                    'stopWrite': null,
                    'stopTried': null,
                    PushInstallationStore.pendingReason: invalid
                        ? 'token_invalid'
                        : null,
                    PushInstallationStore.pendingUser: invalid
                        ? op.userId
                        : null,
                    'deactivatedAt': invalid ? op.at : null,
                  },
                  if (invalid) 'invalidToken': service.tokenResult?.token ?? '',
                };
        }
        return changes;
      },
    );
    if (epoch == null && store.managedEpoch != null) {
      if (live()) _error('push_session_superseded');
      return false;
    }
    _epoch = epoch;
    if (!live() || !ownsSession) return false;
    if (clear) await _present(active: false, clear: true);
    return live() && ownsSession;
  }

  Future<void> _run(
    _Operation op,
    _SessionAttempt attempt, {
    bool canRefresh = true,
  }) async {
    final (
      :state,
      :intent,
      :sequence,
      :renew,
      :refresh,
      :fetchOnly,
      :invalid,
      :heartbeat,
    ) = attempt;
    bool live() =>
        generation == sequence &&
        (!state.active ||
            (!service._disposed &&
                _sameSession(state) &&
                service._current(op)));
    bool current() => live() && ownsSession;
    if (!live()) return;
    service._syncCount++;
    try {
      if (!await service._ensureStorage(op) || !live()) {
        return;
      }
      if (_epoch == null) {
        final reservation = _planning.then((_) async {
          if (!live() || _epoch != null) return;
          final owner = _operationId();
          await store.enterSession(owner);
          _epoch = owner;
        });
        _planning = reservation.catchError((Object _) {});
        await reservation;
        if (!current()) return;
      }
      if (state.restoring) return;
      final migration = _planning.then((_) async {
        try {
          await _importBindings(current);
          if (current()) _migrationPending = false;
        } catch (_) {
          if (current()) {
            _migrationPending = true;
            service._appendEvent('push_migration_pending');
          }
        }
      });
      _planning = migration.catchError((Object _) {});
      await migration;
      if (!current()) return;
      if (state.userId != null && op.userId == null) {
        _error('push_invalid_user');
        return;
      }
      final loader = service.config.loadBackend;
      if (state.active && loader != null) {
        if (_loaded?.isReadyForScopedRequests != true) {
          PushBackendConfig? result;
          final number = ++_lookupNumber;
          if (service.config.migrateAuthenticatedInstallation &&
              _sameLegacyOwner(state)) {
            _legacyLookup ??= sequence;
            if (_legacyLookup == sequence) _legacyRequests.add(number);
          }
          try {
            final lookup = loader(state)
                .then((value) => value?.snapshot())
                .then((config) {
                  if (config?.isReadyForScopedRequests != true) {
                    _releaseLookup(sequence, number);
                  }
                  return config;
                });

            result = await lookup.timeout(
              const Duration(seconds: 10),
              onTimeout: () {
                unawaited(_afterTimeout(state, lookup, sequence, number));
                return null;
              },
            );
          } catch (_) {
            _releaseLookup(sequence, number);
            service._appendEvent('push_config_unavailable');
          }
          if (sequence != generation ||
              service._disposed ||
              !_sameSession(state)) {
            if (sequence != generation &&
                result != null &&
                result.isReadyForScopedRequests) {
              await _completeEarlierLogout(state, result, sequence);
            }
            return;
          }
          // Even a partial destination can rule out the previous app.
          _loaded = result;
        }
        op = service._capture();
      }
      if (state.active && current() && op.backend.isReadyForScopedRequests) {
        await _restoreAuthenticatedTarget(state, op.backend, sequence);
        if (!current()) return;
        _keys.stage(store.installationId, op.backend);
      }
      final claim = _planning.then(
        (_) => _claim(
          op,
          state,
          intent,
          canRefresh && renew,
          canRefresh && invalid,
          live,
        ),
      );
      _planning = claim.then<void>((_) {}, onError: (Object _) {});
      if (!await claim || !current()) return;
      for (final target in store.pendingKeyRemoval) {
        await _forget(target.scope, current);
        if (!current()) return;
      }
      if (state.active && op.backend.isReadyForScopedRequests) {
        // Logout can run while native token acquisition is still pending.
        if (!await _markRetention(op.scope, current)) return;
        try {
          await _keys.remember(store.installationId, op.backend, current);
        } on Exception {
          service._appendEvent('push_key_storage_unavailable');
        }
        if (!current()) return;
      }
      final stops = <Future<void>>[];
      for (final target in store.pendingLogouts) {
        if (!state.active || target.scope != op.scope) {
          stops.add(_flush(target, op, current));
        }
      }
      try {
        if (state.active && op.target.complete) {
          try {
            await _register(
              op,
              refresh,
              fetchOnly,
              heartbeat,
              current,
              invalidating: invalid,
            );
          } on PushBackendClientException catch (e) {
            if (!current()) return;
            if (!canRefresh || loader == null || !_denied(e)) {
              // A confirmed login fences the old logout. Until then retain the
              // exact stop, but don't hold up a new login behind a prior HTTP call.
              if (store.read(op.scope, PushInstallationStore.pendingReason) ==
                  'logout') {
                await _flush(op.target, op, current);
              } else if (store.read(op.scope, 'needsBinding') != null &&
                  store.read(op.scope, PushInstallationStore.pendingReason) ==
                      null) {
                // Even if upsert is unavailable, a conditional stop may still
                // retire the previous account. Preserve uncertain requests.
                await _deferBinding(op, current, e.code ?? 'request_failed');
              }
              rethrow;
            }
            _loaded = null;
            await _run(service._capture(), attempt, canRefresh: false);
            return;
          }
        } else if (state.active) {
          _error('push_config_pending');
        }
      } finally {
        await Future.wait(stops);
      }
      if (confirmed == sequence && current()) _releaseTap();
      if (!current()) return;
      if (_migrationPending) {
        _error('push_migration_pending');
      } else if (store.pendingKeyRemoval.isNotEmpty) {
        _error('push_key_storage_unavailable');
      } else if (store.hasUnscopedLogout || store.hasDeferredLogout) {
        _error('push_target_unresolved');
      } else if (store.pendingLogouts.isNotEmpty) {
        if (service._lastError == null) _error('push_deactivate_unconfirmed');
      } else if (!state.active) {
        service._lastError = null;
      }
    } on PushBackendClientException catch (e) {
      if (current()) {
        _reloadRejectedKey = service.config.loadBackend != null && _denied(e);
        _error(e.code ?? 'request_failed');
      }
    } on PushKitException catch (e) {
      if (current()) _error(e.code);
    } on FileSystemException {
      if (live()) service._storageError();
    } on FormatException {
      if (live()) _error('push_invalid_state');
    } on Exception {
      if (live()) _error('push_sync_failed');
    } finally {
      service._syncCount--;
      if (!service._disposed &&
          sequence != generation &&
          stopped &&
          service._store?.pendingLogouts.isNotEmpty == true &&
          ownsSession) {
        unawaited(run());
      }
      if (current() && !service._disposed && !state.restoring) {
        _retry?.cancel();
        if (service._lastError != null || service.hasPendingLogout) {
          _retry = Timer(Duration(seconds: 5 << min(6, _retryCount++)), () {
            if (current() && !service._disposed) unawaited(run());
          });
        } else {
          _retryCount = 0;
        }
      }
      service.notifyListeners();
    }
  }

  Future<bool> _markRetention(String scope, bool Function() current) async {
    if (service.config.retainIngestKey &&
        store.read(scope, 'retainedKey') == null) {
      if (!await service._save(scope, {'retainedKey': 'true'})) return false;
    }
    return current();
  }

  // Timeouts bound one sync attempt. Accept late success only for the
  // newest request of an unchanged session, or a verified earlier exit.
  Future<void> _afterTimeout(
    PushSession state,
    Future<PushBackendConfig?> lookup,
    int sequence,
    int number,
  ) async {
    try {
      final result = await lookup;
      if (result == null ||
          !result.isReadyForScopedRequests ||
          service._disposed) {
        return;
      }
      await latest;
      if (service._disposed || !ownsSession) return;
      if (sequence == generation &&
          number == _lookupNumber &&
          !stopped &&
          _sameSession(state)) {
        _loaded = result;
        await run();
      } else if (sequence != generation) {
        await _completeEarlierLogout(state, result, sequence);
      } else {
        _releaseLookup(sequence, number);
      }
    } catch (_) {
      _releaseLookup(sequence, number);
      if (!service._disposed) service._appendEvent('push_config_unavailable');
    }
  }

  // A configuration request started before logout can supply the missing
  // ingest key only for the exact installation scope and previous user.
  Future<void> _completeEarlierLogout(
    PushSession state,
    PushBackendConfig result,
    int sequence,
  ) async {
    if (service._disposed || state.userId == null) return;
    // While another account is loading, the user may already have signed
    // out again. Inspect the latest settled intent before using the key.
    int logout;
    do {
      logout = generation;
      await latest;
      if (service._disposed || !ownsSession) return;
    } while (logout != generation);
    final scope = result.target.scope;
    bool current() =>
        !service._disposed &&
        logout == generation &&
        ownsSession &&
        (stopped ||
            !account.restoring &&
                (service._currentScope != scope &&
                        store.read(scope, 'sessionIntent') ==
                            const PushSession.signedOut().intent ||
                    service._currentScope == scope &&
                        store.read(scope, 'needsBinding') != null &&
                        account.userId != state.userId));
    bool matches() =>
        current() &&
        store.read(scope, PushInstallationStore.pendingReason) == 'logout' &&
        (store.read(scope, PushInstallationStore.pendingUser) == state.userId ||
            _owners(scope).contains(state.userId));
    bool live() => !service._disposed && logout == generation && ownsSession;
    if (live() && _legacyLookup == sequence && store.hasUnscopedInstallation) {
      await _restoreAuthenticatedTarget(state, result, sequence);
      if (live() && !account.restoring && store.hasLegacyRegistration(scope)) {
        final migration = _planning.then(
          (_) => _claim(
            service._capture(),
            account,
            account.intent,
            false,
            false,
            live,
          ),
        );
        _planning = migration.then<void>((_) {}, onError: (Object _) {});
        if (!await migration) return;
      }
    }
    // Repeated lookups for one restored login may return rotated keys.
    // Stage candidates only for that original target and user. No HTTP
    // operation is allowed until the app resolves the login.
    bool canRetain() =>
        matches() ||
        live() &&
            account.restoring &&
            _mayBeRegistered(scope) &&
            _possibleUsers(scope).contains(state.userId);
    if (!canRetain()) return;
    _keys.stage(store.installationId, result);
    if (service.config.retainIngestKey &&
        await _markRetention(scope, canRetain)) {
      try {
        await _keys.remember(store.installationId, result, canRetain);
      } on Exception {
        service._appendEvent('push_key_storage_unavailable');
      }
    }
    if (!matches()) return;
    if (stopped) return run();

    // A different destination is already active. Retry just this exit,
    // without loading configuration or writing a registration for either user.
    final task = _tail.then((_) async {
      if (!matches()) return;
      await _flush(result.target, service._capture(), current);
      if (!current()) return;
      if (confirmed == generation &&
          !service.hasPendingLogout &&
          store.pendingKeyRemoval.isEmpty &&
          const {
            'push_config_pending',
            'push_deactivate_unconfirmed',
          }.contains(service._lastError?.code)) {
        service._lastError = null;
        _retry?.cancel();
      }
      service.notifyListeners();
    });
    latest = task;
    _tail = task.catchError((Object _) {});
    await task;
  }

  bool _denied(PushBackendClientException error) =>
      RegExp(r'^(401|403)').hasMatch(error.code ?? '');

  Future<void> _flush(
    PushTarget target,
    _Operation op,
    bool Function() current,
  ) async {
    try {
      final configs = await _keys.forStop(
        store.installationId,
        target,
        op.backend,
        onReadFailure: () {
          if (current()) service._appendEvent('push_key_storage_unavailable');
        },
        original: service.config.loadBackend == null
            ? null
            : service._backendClient.config.snapshot(),
      );
      if (!current()) return;
      if (configs.isEmpty) {
        _error('push_config_pending');
        return;
      }
      for (final config in configs) {
        try {
          await _deactivate(_Operation(config, null, op.order), current);
          if (current() &&
              store.read(target.scope, PushInstallationStore.pendingReason) ==
                  null) {
            await _forget(target.scope, current);
          }
          return;
        } on PushBackendClientException catch (e) {
          if (!current()) return;
          if (config == configs.last || !_denied(e)) {
            rethrow;
          }
        }
      }
    } on PushBackendClientException catch (e) {
      if (current()) _error(e.code ?? 'request_failed');
    } on PushKitException catch (error) {
      if (current()) _error(error.code);
    } on Exception {
      if (current()) _error('push_logout_pending');
    }
  }

  Future<void> _forget(String scope, bool Function() current) async {
    final persisted = store.read(scope, 'eraseKey') != null;
    final revision = store.revision(scope);
    try {
      await _keys.forget(
        store.installationId,
        scope,
        current,
        persisted: persisted,
      );
      if (current() && persisted) {
        await service._save(scope, {'eraseKey': null}, expected: revision);
      }
    } on Exception {
      if (current()) _error('push_key_storage_unavailable');
    }
  }

  Future<void> _register(
    _Operation op,
    PushTokenResult? refresh,
    bool fetchOnly,
    bool heartbeat,
    bool Function() current, {
    required bool invalidating,
  }) async {
    String? read(String key) => store.read(op.scope, key);
    if (read('tokenRejected') == null &&
        read('needsBinding') == null &&
        read(PushInstallationStore.status) == 'active' &&
        read('invalidToken') == null) {
      confirmed = generation;
      await _present(active: true, clear: false);
    }
    if (!current()) return;
    if (read(PushInstallationStore.pendingReason) == 'logout' &&
        read('needsBinding') == null) {
      return;
    }
    if (!op.backend.isReadyForScopedRequests) {
      await _deferBinding(op, current, 'push_config_pending');
      return;
    }
    if (read(PushInstallationStore.pendingReason) == 'token_invalid') {
      await _deactivate(op, current);
      if (!current() || read(PushInstallationStore.pendingReason) != null) {
        return;
      }
      if (invalidating) {
        if (read('needsBinding') != null) {
          await _deferBinding(op, current, 'push_token_pending');
        }
        return;
      }
      // The provider may have already sent the replacement while the
      // invalidation request was offline. Consume that same stream event.
    }
    if (!await service._prepare(op) || !current()) {
      if (current()) {
        await _deferBinding(op, current, 'push_platform_unavailable');
      }
      return;
    }
    await service.refreshPlatformInfo();
    if (!current()) return;
    service._selectToken(op.scope);
    final info = service._platformInfo!;
    final rejectedAt = read('tokenRejected');
    PushTokenResult? token = refresh;
    if (token == null) {
      try {
        // On iOS getToken reads the last callback. init asks APNs for a
        // new registration without requesting permission a second time.
        if (rejectedAt != null && info.platform == PushPlatform.ios) {
          await service._pushKit.init().timeout(const Duration(seconds: 10));
          if (!current()) return;
        }
        token = await service._pushKit.getToken().timeout(
          const Duration(seconds: 10),
        );
      } on PushKitException {
        // A scoped snapshot can be used while the OS obtains a fresh token.
      } on TimeoutException {
        // No network dependency can prevent a local logout.
      }
    }
    if (!current()) return;
    if (!service._hasUsableToken(token)) token = service.tokenResult;
    if (token == null ||
        !service._hasUsableToken(token) ||
        read('invalidToken') == token.token) {
      await _deferBinding(op, current, 'push_token_pending');
      return;
    }
    if (!service._matchesPlatform(info, token)) {
      service._rejectEnvironment();
      await _deferBinding(op, current, 'apns_environment_mismatch');
      return;
    }
    if (rejectedAt != null &&
        read('needsBinding') == null &&
        rejectedAt == (token.lastUpdatedAt?.toUtc().toIso8601String() ?? '') &&
        read('identity') != null &&
        PushRegistrationIdentity.decode(read('identity')!).token ==
            token.token) {
      _error('push_token_rejected');
      return;
    }
    service._tokenResult = token;
    service._awaitingMatchingToken = false;
    if (fetchOnly) return;
    await store.refresh(op.target, adoptLegacy: false);
    if (!current()) return;
    if (read('pendingWrite') case final String saved) {
      final body = jsonDecode(saved) as Map;
      if (body['platform'] != info.platform.name ||
          body['push_token'] != null &&
              (body['apns_environment'] != token.apnsEnvironment?.name ||
                  body['provider'] != token.provider ||
                  read('invalidToken') == body['push_token'])) {
        if (!await service._save(op.scope, {
              'pendingWrite': null,
              'needsBinding': 'true',
            }) ||
            !current()) {
          return;
        }
      }
    }
    await _send(op, token, current, heartbeat);
  }

  Map<String, String?>? _priorExit(String scope, String? user, String at) {
    final currentOwner = jsonEncode(user);
    final prior =
        _owners(
          scope,
        ).map(jsonEncode).where((id) => id != currentOwner).firstOrNull ??
        (_legacyBinding(scope) ? store.read(scope, 'previousOwner') : null);
    if (prior == null || !_mayBeRegistered(scope)) return null;
    return {
      PushInstallationStore.pendingReason: 'logout',
      PushInstallationStore.pendingUser: jsonDecode(prior) as String?,
      'deactivatedAt': at,
      PushInstallationStore.status: 'deactivated',
    };
  }

  // Never bind a new user to an unverified old token. If an account switch
  // cannot proceed, stop the prior registration until a valid token arrives.
  Future<void> _deferBinding(
    _Operation op,
    bool Function() current,
    String code,
  ) async {
    if (store.read(op.scope, PushInstallationStore.pendingReason) == 'logout') {
      await _flush(op.target, op, current);
      if (current()) _error(code);
      return;
    }
    final exit = _priorExit(op.scope, op.userId, op.at);
    if (exit != null && current()) {
      // A missing key, provider or matching token cannot disprove a login.
      // Keep its original request until the session or server resolves it.
      if (!await service._save(op.scope, exit) || !current()) {
        return;
      }
      await _flush(op.target, op, current);
    }
    if (current()) _error(code);
  }

  void _error(String code) {
    service._lastError = PushKitException(
      code: code,
      message: 'Push synchronization is pending.',
    );
    service._appendEvent('sync_deferred -> $code');
  }
}
