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
    Future<Map<String, String>?> legacy,
  ) => _serialized(() async {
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
        final initial = _migrate(prefix, input);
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
        await store._restoreLegacyLogout();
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
        _values.keys.any((key) => key.startsWith('deferredStop:')) ||
        read(target.scope, pendingReason) != null ||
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

  Future<void> _restoreLegacyLogout() async {
    // Read the live platform values under the same lock as the mirror.
    // A second engine may have taken its startup snapshot before a login.
    final targets = _targets;
    if (targets.length != 1) return;
    final raw = await SharedPreferencesStorePlatform.instance.getAll();
    if (raw['flutter.$_migrated'] != 'true' ||
        raw['flutter.$_id'] != installationId ||
        raw['flutter.$status'] != _deactivated) {
      return;
    }
    final reason = raw['flutter.$pendingReason'];
    final action = raw['flutter.push.last_sync_action'];
    if (reason != 'logout' &&
        !(action is String &&
            action.contains('deactivate') &&
            action.contains('logout'))) {
      return;
    }
    final scope = targets.single.scope;
    if (read(scope, status) == _deactivated) return;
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
    for (final key in [
      ..._legacyState,
      'identity',
      'snapshot',
      'needsApnsToken',
      'deactivatedAt',
      'invalidToken',
    ]) {
      if (_values[key] case final String value) {
        changes[_key(target.scope, key)] = key == 'identity'
            ? PushRegistrationIdentity.decode(value).encode()
            : value;
        changes[key] = null;
      }
    }
    if (_values.containsKey('legacyTarget')) changes['legacyTarget'] = null;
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
  }) => _locked(() async {
    if (revision(scope) != expected) return false;
    await _commit(scope, changes);
    if (changes.containsKey(status) || changes.containsKey('snapshot')) {
      await _mirror();
    }
    return true;
  });

  Future<void> refresh(PushTarget target) => _locked(() async {
    if (!target.complete) return;
    await _claimLegacy(target);
    for (final key
        in _values.keys.where((k) => k.startsWith('deferredStop:')).toList()) {
      final stop = PushStop.decode(_values[key]!);
      if (!stop.target.matches(target)) continue;
      await _applyStop(target, stop);
      await _write({key: null});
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
