import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:push_kit/push_kit.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sp_util/sp_util.dart';

import 'push_registration_identity.dart';
import 'push_storage_lock.dart';

/// Keep errors and other transient platform fields out of persisted snapshots.
String encodePushSnapshot(PushTokenResult token) => jsonEncode({
  'provider': token.provider,
  'token': token.token,
  'available': token.available,
  'supportStatus': token.supportStatus.name,
  'lastUpdatedAt': token.lastUpdatedAt?.millisecondsSinceEpoch,
  if (token.apnsEnvironment != null)
    'apnsEnvironment': token.apnsEnvironment!.name,
});

/// One physical install can talk to several independent backend applications.
class PushInstallationStore {
  PushInstallationStore._(this._file, this._values);

  static const _channel = MethodChannel(PushKitChannels.method);
  static const _id = 'push.installation_id';
  static const _migrated = 'push.migrated_v1';
  static const _legacyState = [
    'push.installation_status',
    'push.pending_deactivate_reason',
    'push.pending_deactivate_user_id',
    'push.last_sync_at',
    'push.last_sync_action',
  ];
  static const _legacyKeys = [
    _id,
    ..._legacyState,
    'push.cached_token',
    'push.cached_token_provider',
    'push.cached_token_support_status',
    'push.cached_token_available',
    'push.cached_token_updated_at',
    'push.last_synced_token',
    'push.last_synced_provider',
    'push.last_synced_user_id',
    'push.has_synced',
  ];
  static final _stores = <String, PushInstallationStore>{};
  static Future<void> _queue = Future.value();

  final File _file;
  Map<String, String> _values;
  bool unavailable = false;

  String get installationId => _values[_id]!;
  String? read(String scope, String key) => _values[_key(scope, key)];
  static String _key(String scope, String key) =>
      scope.isEmpty ? key : '$scope#$key';

  static Future<T> _serialized<T>(Future<T> Function() action) {
    final next = _queue.then((_) => action());
    _queue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  static const status = 'push.installation_status';
  static const pendingReason = 'push.pending_deactivate_reason';
  static const pendingUser = 'push.pending_deactivate_user_id';
  static const _deactivated = 'deactivated';
  static const _active = 'active';

  // Submit the platform read before the first await, even if only the host's
  // SharedPreferences singleton (and not SpUtil) was initialized.
  static Future<Map<String, String>?> captureLegacy() async {
    try {
      if (!SpUtil.isInitialized()) {
        final raw = await SharedPreferencesStorePlatform.instance.getAll();
        if (await SpUtil.getInstance() == null) return null;
        return {
          for (final key in [_migrated, ..._legacyKeys])
            if (raw['flutter.$key'] case final String value
                when value.isNotEmpty)
              key: value,
        };
      }
      return {
        for (final key in [_migrated, ..._legacyKeys])
          if (SpUtil.getString(key) case final String value
              when value.isNotEmpty)
            key: value,
      };
    } catch (_) {
      return null;
    }
  }

  static Future<PushInstallationStore> open(
    String prefix,
    PushTarget target,
    Future<Map<String, String>?> legacy, {
    bool managed = false,
    Set<String> businessExpiryReasons = const {},
  }) => _serialized(() async {
    final root = await _channel.invokeMethod<String>('getPushStorageDirectory');
    if (root == null || root.isEmpty) throw const FileSystemException();
    final directory = Directory('$root/push-kit-v1');
    final file = File('${directory.path}/state.json');
    final previous = await legacy;
    return PushStorageLock.run(Directory(root), () async {
      if (!await directory.exists()) {
        if (previous == null) {
          throw const FileSystemException('Legacy preferences unavailable');
        }
        // A backed-up mirror without a private file belongs to another install.
        final input = previous[_migrated] == 'true'
            ? <String, String>{}
            : previous;
        final initial = _migrate(prefix, {
          ...input,
          if (input[_id]?.trim().isNotEmpty == true &&
              businessExpiryReasons.contains(input[pendingReason]))
            pendingReason: 'logout',
        });
        if (input.isNotEmpty) {
          initial['legacyTarget'] = jsonEncode(target.toMap());
        }
        final staging = await Directory(root).createTemp('push-kit-init-');
        try {
          await File(
            '${staging.path}/state.json',
          ).writeAsString(jsonEncode(initial), flush: true);
          await staging.rename(directory.path);
        } on FileSystemException {
          if (!await file.exists()) rethrow;
        } finally {
          if (await staging.exists()) await staging.delete(recursive: true);
        }
      }
      final store = _stores[file.path] ??= PushInstallationStore._(
        file,
        await _read(file),
      );
      await store._reload();
      await store._normalizeScopes();
      await store._claimLegacy(target);
      if (previous != null) {
        await store._restoreRollback(managed: managed);
        await store._mirror();
        for (final key in _legacyKeys) {
          if (key == _id || key == status || SpUtil.containsKey(key) != true) {
            continue;
          }
          if (await SpUtil.remove(key) != true) {
            throw const FileSystemException(
              'Failed to retire legacy preferences',
            );
          }
        }
      }
      return store;
    });
  });

  // Only ID and a conservative stop flag are meaningful to a single-target
  // 0.8 binary. Never put tokens or scoped actions back in shared preferences.
  Future<void> _mirror() async {
    if (!SpUtil.isInitialized()) return;
    final stopped = _values.entries.any(
      (e) =>
          (e.key == status || e.key.endsWith('#$status')) &&
              e.value == _deactivated ||
          e.key == pendingReason ||
          e.key.endsWith('#$pendingReason') ||
          e.key.endsWith('#invalidToken') ||
          e.key.startsWith('deferredStop:') ||
          e.key.endsWith('#snapshot') && _sandbox(e.value),
    );
    if (await SpUtil.putString(_migrated, 'true') != true ||
        await SpUtil.putString(status, stopped ? _deactivated : _active) !=
            true ||
        await SpUtil.putString(_id, installationId) != true) {
      throw const FileSystemException(
        'Failed to save legacy installation mirror',
      );
    }
  }

  bool _sandbox(String raw) =>
      (jsonDecode(raw) as Map)['apnsEnvironment'] == 'sandbox';

  Future<bool> prepareRollback(PushTarget target) => _locked(() async {
    final targets = _targets;
    if (!SpUtil.isInitialized() ||
        !target.complete ||
        targets.length != 1 ||
        targets.single.scope != target.scope ||
        _values.containsKey('legacyTarget') ||
        hasDeferredStop ||
        read(target.scope, pendingReason) != null ||
        read(target.scope, 'pendingWrite') != null ||
        read(target.scope, 'needsBinding') != null ||
        read(target.scope, 'invalidToken') != null ||
        read(target.scope, 'needsApnsToken') != null) {
      return false;
    }
    final snapshot = read(target.scope, 'snapshot');
    if (snapshot != null && _sandbox(snapshot)) return false;
    await _mirror();
    return SpUtil.getString(_id) == installationId &&
        SpUtil.getString(status) == (read(target.scope, status) ?? _active);
  });

  Future<void> _restoreRollback({required bool managed}) async {
    // Read the live platform values under the same lock as the mirror.
    // A second engine may have taken its startup snapshot before a login.
    final targets = _targets;
    if (targets.length != 1) return;
    final raw = await SharedPreferencesStorePlatform.instance.getAll();
    if (raw['flutter.$_migrated'] != 'true' ||
        raw['flutter.$_id'] != installationId) {
      return;
    }
    final reason = raw['flutter.$pendingReason'];
    final action = raw['flutter.push.last_sync_action'];
    final scope = targets.single.scope;
    final exiting =
        raw['flutter.$status'] == _deactivated &&
        (reason == 'logout' ||
            action == 'deactivate:logout' ||
            action == 'deactivate_retry:logout');
    final legacyUser = raw['flutter.push.last_synced_user_id'] as String?;
    // Only ID and status are mirrored. Any other 0.8 field written since
    // migration may be the only trace of a login with a lost response.
    final oldActivity = _legacyKeys.any(
      (key) => key != _id && key != status && raw.containsKey('flutter.$key'),
    );
    final resumed =
        raw['flutter.$status'] == _active &&
        read(scope, status) == _deactivated &&
        read(scope, pendingReason) == null;
    if (managed && (oldActivity || resumed)) {
      await _commit(scope, {
        status: exiting ? _deactivated : _active,
        'owner': null,
        'identity': null,
        'sessionIntent': null,
        'sessionAt': DateTime.now().toUtc().toIso8601String(),
        'bindingVersion': null,
        'bindingAcknowledged': null,
        'legacyExit': 'true',
        'legacyUser': legacyUser,
        'recipientHistory': '*',
        'snapshot': null,
        'pendingWrite': null,
        'stopWrite': null,
        'stopTried': null,
        'deactivatedAt': null,
        pendingReason: reason == 'logout' ? 'logout' : null,
        pendingUser: reason == 'logout'
            ? raw['flutter.$pendingUser'] as String?
            : null,
      });
      return;
    }
    if (!exiting ||
        (read(scope, status) == _deactivated && reason != 'logout')) {
      return;
    }
    await _commit(scope, {
      status: _deactivated,
      'owner': null,
      'sessionAt': DateTime.now().toUtc().toIso8601String(),
      if (reason == 'logout') ...{
        pendingReason: 'logout',
        pendingUser: raw['flutter.$pendingUser'] as String?,
      },
    });
  }

  static Future<Map<String, String>> _read(File file) async {
    final values = Map<String, String>.from(
      jsonDecode(await file.readAsString()) as Map,
    );
    if ((values[_id] ?? '').trim().isEmpty) {
      throw const FormatException('Missing installation ID');
    }
    return values;
  }

  static Map<String, String> _migrate(
    String prefix,
    Map<String, String> previous,
  ) {
    final id = previous[_id]?.trim() ?? '';
    final values = <String, String>{
      _id: id.isNotEmpty
          ? id
          : '$prefix-${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}',
      for (final key in _legacyState)
        if (previous[key] != null) key: previous[key]!,
    };
    if (previous['push.last_synced_user_id'] case final String user) {
      values['legacyUser'] = user;
    }
    if (previous[pendingReason] == 'token_invalid') {
      values[status] = _active;
      values['invalidToken'] = previous['push.cached_token'] ?? '';
    }
    final provider = previous['push.cached_token_provider'];
    final token = previous['push.cached_token'];
    if (id.isNotEmpty ||
        provider == 'apns' ||
        previous['push.last_synced_provider'] == 'apns') {
      values['needsApnsToken'] = 'true';
    }
    if (provider != null && provider != 'apns' && token != null) {
      values['snapshot'] = encodePushSnapshot(
        PushTokenResult.fromMap({
          'provider': provider,
          'token': token,
          'available': previous['push.cached_token_available'] == 'true',
          'supportStatus': previous['push.cached_token_support_status'],
          'lastUpdatedAt': DateTime.tryParse(
            previous['push.cached_token_updated_at'] ?? '',
          )?.millisecondsSinceEpoch,
        }),
      );
    }
    return values;
  }

  Future<void> _reload() async {
    try {
      final next = await _read(_file);
      if (next[_id] != installationId) {
        throw const FileSystemException('Installation changed');
      }
      _values = next;
      unavailable = false;
    } catch (_) {
      unavailable = true;
      rethrow;
    }
  }

  List<PushTarget> get _targets => _values.keys
      .where((key) => key.contains('#'))
      .map((key) => key.substring(0, key.lastIndexOf('#')))
      .toSet()
      .map(PushTarget.parse)
      .whereType<PushTarget>()
      .toList();

  Future<void> _normalizeScopes() async {
    final changes = <String, String?>{};
    final stopped = <String>{};
    for (final entry in _values.entries) {
      final index = entry.key.lastIndexOf('#');
      if (index < 0) continue;
      final raw = entry.key.substring(0, index);
      final target = PushTarget.parse(raw);
      if (target == null) {
        throw const FormatException('Invalid registration target');
      }
      final scope = target.scope;
      final key = entry.key.substring(index + 1);
      final canonical = _key(scope, key);
      var value = entry.value;
      if (key == 'identity') {
        final identity = PushRegistrationIdentity.decode(value);
        if (identity.tenant != target.tenant || identity.app != target.app) {
          throw const FormatException('Wrong registration identity');
        }
        value = identity.encode();
      }
      if (key == status && value == _deactivated ||
          key == pendingReason && value == 'logout') {
        stopped.add(scope);
      }
      if (canonical != entry.key) {
        changes[entry.key] = null;
        if (!_values.containsKey(canonical) ||
            key == pendingReason && value == 'logout') {
          changes[canonical] = value;
        }
      } else if (value != entry.value) {
        changes[canonical] = value;
      }
    }
    if (changes.isEmpty) return;
    for (final scope in stopped) {
      changes[_key(scope, status)] = _deactivated;
      changes[_key(scope, 'owner')] = null;
    }
    await _write(changes);
  }

  // A managed login or logout confirmed at this destination fences all
  // pre-upgrade exits. A local intent or version conflict alone does not.
  Map<String, String?> _adoptOldLogout(String scope, String? user, String? at) {
    if (read(scope, 'bindingAcknowledged') != null) return {};
    final owners = <String?>{
      user,
      ...(jsonDecode(read(scope, 'possibleOwners') ?? '[]') as List)
          .cast<String?>(),
    };
    return {
      'legacyExit': 'true',
      'possibleOwners': jsonEncode(owners.toList()),
      if (read(scope, pendingReason) != 'logout') ...{
        status: _deactivated,
        pendingReason: 'logout',
        pendingUser: user,
        'deactivatedAt': at,
        'stopWrite': null,
        'stopTried': null,
      },
    };
  }

  Future<void> _claimLegacy(PushTarget target) async {
    if (!target.complete) return;
    if (_values['legacyTarget'] case final String raw) {
      if (!PushTarget.fromMap(jsonDecode(raw) as Map).matches(target)) return;
    }
    if (_values['identity'] case final String raw) {
      final old = PushRegistrationIdentity.decode(raw);
      if (old.tenant != target.tenant || old.app != target.app) return;
    }
    final changes = <String, String?>{};
    final scope = target.scope;
    final managed = read(scope, 'sessionIntent') != null;
    for (final key in [
      ..._legacyState,
      'legacyUser',
      'identity',
      'snapshot',
      'needsApnsToken',
      'deactivatedAt',
      'invalidToken',
    ]) {
      if (_values[key] case final String value) {
        if (!managed) {
          changes[_key(scope, key)] = key == 'identity'
              ? PushRegistrationIdentity.decode(value).encode()
              : value;
        }
        changes[key] = null;
      }
    }
    if (_values.containsKey('legacyTarget')) changes['legacyTarget'] = null;
    if (managed && changes.isNotEmpty) {
      changes[_key(scope, 'recipientHistory')] = '*';
      if (hasUnscopedLogout ||
          hasUnscopedInstallation && _values[status] != _deactivated) {
        final exit = _adoptOldLogout(
          scope,
          _values[pendingUser] ?? _values['legacyUser'],
          _values['deactivatedAt'],
        );
        for (final field in exit.entries) {
          changes[_key(scope, field.key)] = field.value;
        }
      }
      changes[_key(scope, 'revision')] = '${revision(scope) + 1}';
    }
    if (changes[_key(target.scope, 'identity')] case final String raw) {
      final identity = PushRegistrationIdentity.decode(raw);
      if (identity.provider == 'apns' &&
          identity.token != null &&
          _values['snapshot'] == null) {
        changes[_key(target.scope, 'needsApnsToken')] = 'true';
      }
    }
    if (changes.isNotEmpty) await _write(changes);
  }

  Future<T> _locked<T>(Future<T> Function() work) => _serialized(() async {
    try {
      return await PushStorageLock.run(_file.parent.parent, () async {
        await _reload();
        return work();
      });
    } on PushTargetUnavailable {
      rethrow;
    } catch (_) {
      unavailable = true;
      rethrow;
    }
  });

  String? get managedEpoch => _values['managedEpoch'];
  PushTarget? get managedTarget {
    final scope = _values['managedTarget'];
    if (scope != null) return PushTarget.parse(scope);
    // Before opt-in, only an unambiguous 0.9 destination may be adopted.
    final targets = _targets;
    return targets.length == 1 ? targets.single : null;
  }

  // 0.9 wrote owner before login and cleared it on logout. A subsequent
  // login can therefore be live even while the old status is deactivated.
  bool hasLegacyRegistration(String scope) {
    if (read(scope, 'sessionIntent') != null) return false;
    if (read(scope, 'legacyExit') != null ||
        read(scope, pendingReason) == 'logout' ||
        read(scope, 'owner') != null) {
      return true;
    }
    // 0.9 accepted installation-not-found as a completed logout. A
    // token without an acknowledged identity can still be registering.
    if (read(scope, status) == _deactivated) {
      return read(scope, 'identity') == null &&
          (read(scope, 'snapshot') != null || read(scope, 'tokenAt') != null);
    }
    return read(scope, status) == _active ||
        read(scope, 'identity') != null ||
        read(scope, 'snapshot') != null ||
        read(scope, 'tokenAt') != null ||
        read(scope, 'needsApnsToken') != null ||
        read(scope, 'legacyUser') != null;
  }

  Iterable<PushTarget> get legacyActiveTargets =>
      _targets.where((t) => hasLegacyRegistration(t.scope));

  bool get hasUnscopedInstallation =>
      _values['needsApnsToken'] != null ||
      _values['legacyUser'] != null ||
      _values['identity'] != null ||
      _values['snapshot'] != null ||
      _values[pendingReason] != null;
  bool get hasDeferredStop =>
      _values.keys.any((key) => key.startsWith('deferredStop:'));
  bool get hasUnscopedPrivateOwner =>
      _values['legacyUser'] != null ||
      _values[pendingUser] != null ||
      _values['identity'] != null &&
          PushRegistrationIdentity.decode(_values['identity']!).user != null ||
      _values.entries.any(
        (entry) =>
            entry.key.startsWith('deferredStop:') &&
            PushStop.decode(entry.value).user != null,
      );
  bool get hasDeferredLogout => _values.entries.any(
    (entry) =>
        entry.key.startsWith('deferredStop:') &&
        !PushStop.decode(entry.value).invalid,
  );
  bool get hasUnscopedLogout => _values[pendingReason] == 'logout';
  List<PushTarget> get pendingKeyRemoval =>
      _targets.where((t) => read(t.scope, 'eraseKey') != null).toList();
  List<PushTarget> get pendingLogouts =>
      _targets.where((t) => read(t.scope, pendingReason) == 'logout').toList();

  // A recipient ID is scoped to an application. The provider envelope has
  // no trusted tenant field. Refuse ambiguous messages even after logout.
  bool canAttribute(String scope, String? user) {
    if (hasUnscopedInstallation ||
        _values.containsKey('legacyTarget') ||
        hasDeferredStop) {
      return false;
    }
    for (final other in _targets.where((t) => t.scope != scope)) {
      final raw = read(other.scope, 'recipientHistory');
      if (user == null ||
          raw == null ||
          raw == '*' ||
          (jsonDecode(raw) as List).contains(user)) {
        return false;
      }
    }
    return true;
  }

  String rememberRecipients(String scope, Iterable<String?> owners) {
    final raw = read(scope, 'recipientHistory');
    // A pre-managed target has no complete history, even if its last
    // known owner is signed out. It can still have queued messages.
    if (raw == '*' ||
        raw == null && _targets.any((target) => target.scope == scope)) {
      return '*';
    }
    final ids = <String?>{
      if (raw != null) ...(jsonDecode(raw) as List).cast<String?>(),
      ...owners,
    };
    return ids.length > 64 ? '*' : jsonEncode(ids.toList());
  }

  /// A new service takes ownership before requesting asynchronous app
  /// configuration, including a signed-out startup with no destination.
  Future<void> enterSession(String epoch) =>
      _locked(() => _write({'managedEpoch': epoch}));

  /// Serialize the local intent only. Never hold a file lock during HTTP,
  /// native token acquisition, Keychain access or a user callback.
  Future<String?> planSession({
    required String? expectedEpoch,
    required String nextEpoch,
    required PushTarget target,
    required Map<String, Map<String, String?>> Function() plan,
  }) => _locked(() async {
    if (expectedEpoch != managedEpoch) return null;
    final updates = plan();
    if (updates.isEmpty) return managedEpoch;
    await _write({
      'managedEpoch': nextEpoch,
      if (target.complete) 'managedTarget': target.scope,
      for (final entry in updates.entries) ...{
        for (final field in entry.value.entries)
          _key(entry.key, field.key): field.value,
        _key(entry.key, 'revision'): '${revision(entry.key) + 1}',
      },
    });
    // The private file is authoritative. A failed compatibility mirror
    // must never revoke an epoch that was already committed.
    try {
      await _mirror();
    } on Exception {
      // A subsequent confirmed write or prepareRollback rebuilds it.
    }
    return nextEpoch;
  });

  int revision(String scope) => int.parse(read(scope, 'revision') ?? '0');

  Future<void> _commit(String scope, Map<String, String?> changes) async {
    if (scope.isEmpty) {
      throw const FormatException('Missing registration target');
    }
    final identity = changes['identity'];
    await _write({
      if (identity != null)
        ..._observe(
          jsonEncode([scope, PushRegistrationIdentity.decode(identity).user]),
        ),
      for (final entry in changes.entries) _key(scope, entry.key): entry.value,
      _key(scope, 'revision'): '${revision(scope) + 1}',
    });
  }

  Future<bool> update(
    String scope,
    Map<String, String?> changes, {
    required int expected,
    String? expectedEpoch,
  }) => _locked(() async {
    if (expectedEpoch != null && managedEpoch != expectedEpoch ||
        revision(scope) != expected) {
      return false;
    }
    await _commit(scope, changes);
    if (changes.containsKey(status) || changes.containsKey('snapshot')) {
      await _mirror();
    }
    return true;
  });

  // Import only an unscoped 0.8 installation. Never resolve independent
  // deferred stops or incomplete 0.9 targets using a dynamic endpoint.
  Future<void> adoptInstallation(PushTarget target, String epoch) =>
      _locked(() async {
        if (managedEpoch != epoch) return;
        if (_values['legacyTarget'] case final String raw) {
          final previous = PushTarget.fromMap(jsonDecode(raw) as Map);
          if (!previous.complete &&
              (previous.base.isNotEmpty ||
                  previous.tenant.isNotEmpty ||
                  previous.app.isNotEmpty)) {
            return;
          }
        }
        await _claimLegacy(target);
      });

  Future<void> refresh(
    PushTarget target, {
    bool adoptLegacy = true,
    String? expectedEpoch,
  }) => _locked(() async {
    if (expectedEpoch != null && expectedEpoch != managedEpoch) return;
    if (!target.complete || !adoptLegacy) return;
    await _claimLegacy(target);
    for (final key
        in _values.keys.where((k) => k.startsWith('deferredStop:')).toList()) {
      final stop = PushStop.decode(_values[key]!);
      if (!stop.target.matches(target)) continue;
      final scope = target.scope;
      if (!stop.invalid && managedEpoch != null) {
        final exit = _adoptOldLogout(scope, stop.user, stop.at);
        await _write({
          key: null,
          _key(scope, 'recipientHistory'): '*',
          _key(scope, 'revision'): '${revision(scope) + 1}',
          for (final field in exit.entries) _key(scope, field.key): field.value,
        });
      } else {
        await _applyStop(target, stop);
        await _write({key: null});
      }
      await _mirror();
    }
  });

  Future<String?> stop(PushStop stop) => _locked(() async {
    var target = stop.target;
    if (!target.complete) {
      final candidates = _targets.where(target.matches).toList();
      if (candidates.length != 1) {
        if (candidates.length > 1 ||
            target.tenant.isEmpty ||
            target.app.isEmpty) {
          throw const PushTargetUnavailable();
        }
        // Missing configuration must never authorize a network operation for
        // whichever application happens to become ready first.
        await _write({
          'deferredStop:${Uri.encodeComponent(jsonEncode(target.toMap()))}':
              stop.encode(),
        });
        await _mirror();
        return null;
      }
      target = candidates.single;
    }
    await _claimLegacy(target);
    if (!await _applyStop(target, stop)) return null;
    await _mirror();
    return target.scope;
  });

  Future<bool> _applyStop(PushTarget target, PushStop stop) async {
    final scope = target.scope;
    final owner = read(scope, 'owner');
    final session = read(scope, 'sessionAt');
    if (session != null &&
        DateTime.parse(session).isAfter(DateTime.parse(stop.at))) {
      return false;
    }
    if (owner != null && jsonDecode(owner) != stop.user) return false;
    if (owner == null &&
        read(scope, status) == _active &&
        read(scope, 'identity') != null) {
      final user = PushRegistrationIdentity.decode(
        read(scope, 'identity')!,
      ).user;
      if (user != null && stop.user != null && user != stop.user) return false;
    }
    if (stop.invalid &&
        (read(scope, status) == _deactivated ||
            read(scope, pendingReason) == 'logout')) {
      return false;
    }
    final snapshot = read(scope, 'snapshot');
    if (stop.invalid && snapshot != null) {
      final token = jsonDecode(snapshot) as Map;
      if (token['provider'] == 'apns' &&
          (stop.environment == null ||
              token['apnsEnvironment'] != stop.environment)) {
        return false;
      }
    }
    await _commit(scope, {
      if (!stop.invalid) ...{
        status: _deactivated,
        'owner': null,
      } else ...{
        'invalidToken': snapshot == null
            ? ''
            : jsonDecode(snapshot)['token'] as String?,
        'snapshot': null,
      },
      'sessionAt': stop.at,
      pendingReason: stop.reason,
      pendingUser: stop.user,
      'deactivatedAt': stop.at,
    });
    return true;
  }

  // Remember only an opaque provider/message pair and the original account.
  // A tap may arrive much later and in another engine. Never copy the payload.
  Future<bool> acceptEvent(
    PushTarget target,
    String? user,
    String provider,
    String id, {
    required bool tap,
    bool addressed = false,
  }) => _locked(() async {
    final scope = target.scope;
    await _claimLegacy(target);
    if (read(scope, status) == _deactivated ||
        read(scope, pendingReason) == 'logout') {
      return false;
    }
    final owner = read(scope, 'owner');
    if (owner != null && jsonDecode(owner) != user) return false;
    final origin = jsonEncode([scope, user]);
    final key = jsonEncode([provider, id]);
    final origins = Map<String, String>.from(
      jsonDecode(_values['messageOrigins'] ?? '{}') as Map,
    );
    if (addressed && !canAttribute(scope, user)) return false;
    if (origins.containsKey(key)) return origins[key] == origin;
    // APNs/FCM payloads do not carry a trusted tenant or app identifier.
    // Even a delivery can arrive after a switch while both targets are live.
    if (_targets.any(
      (t) => t.scope != scope && read(t.scope, status) == _active,
    )) {
      return false;
    }
    final previous = read(scope, 'identity');
    if (tap &&
        previous != null &&
        PushRegistrationIdentity.decode(previous).user != user) {
      return false;
    }
    if (tap &&
        !addressed &&
        (_values['multipleOrigins'] == 'true' ||
            _targets.any((t) => t.scope != scope) ||
            (_values['firstOrigin'] ?? origin) != origin)) {
      return false;
    }
    if (origins.length >= 128) origins.remove(origins.keys.first);
    origins[key] = origin;
    await _write({'messageOrigins': jsonEncode(origins), ..._observe(origin)});
    return true;
  });

  Map<String, String> _observe(String origin) => {
    if (_values['firstOrigin'] == null)
      'firstOrigin': origin
    else if (_values['firstOrigin'] != origin)
      'multipleOrigins': 'true',
  };
  Future<void> _write(Map<String, String?> changes) async {
    final next = Map.of(_values);
    if (changes.containsKey(_id)) {
      throw const FileSystemException('Installation changed');
    }
    changes.forEach((key, value) {
      if (value == null) {
        next.remove(key);
      } else {
        next[key] = value;
      }
    });
    final temp = File('${_file.path}.${Random.secure().nextInt(1 << 32)}.tmp');
    try {
      await temp.writeAsString(jsonEncode(next), flush: true);
      await temp.rename(_file.path);
      _values = next;
    } catch (_) {
      unavailable = true;
      rethrow;
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }
}
