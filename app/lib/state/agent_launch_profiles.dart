import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' show ModelSelection;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hosts_state.dart';
import 'read_list_identity.dart';

/// A user-created shortcut. The launcher supplies the id and the host catalog
/// supplies agent, model and role preset identifiers.
class AgentLaunchProfile {
  const AgentLaunchProfile({
    required this.id,
    required this.name,
    required this.agent,
    this.selection,
    this.model,
    this.preset,
  });

  final String id, name, agent;
  final ModelSelection? selection;
  final String? model, preset;

  void _validate() {
    void nonblank(String field, String? value) {
      if (value != null && value.trim().isEmpty) throw ArgumentError('$field must not be blank.');
    }

    nonblank('id', id);
    nonblank('name', name);
    nonblank('agent', agent);
    if (agent == 'dsh') {
      if (model != null) throw ArgumentError('Use selection for the native DSH model.');
      nonblank('provider', selection?.provider);
      nonblank('model', selection?.model);
      nonblank('reasoningEffort', selection?.reasoningEffort);
      nonblank('preset', preset);
    } else {
      if (selection != null || preset != null) throw ArgumentError('Only DSH profiles accept a selection or preset.');
      nonblank('model', model);
    }
  }

  Map<String, Object?> _toJson() => {
    'name': name,
    'agent': agent,
    'selection': ?selection?.toJson(),
    'model': ?model,
    'preset': ?preset,
  };

  factory AgentLaunchProfile._fromJson(String id, Map<String, dynamic> row) {
    final route = row['selection'] as Map<String, dynamic>?;
    return AgentLaunchProfile(
      id: id,
      name: row['name'] as String,
      agent: row['agent'] as String,
      selection: route == null
          ? null
          : ModelSelection(
              provider: route['provider'] as String,
              model: route['model'] as String,
              reasoningEffort: route['reasoningEffort'] as String?,
            ),
      model: row['model'] as String?,
      preset: row['preset'] as String?,
    ).._validate();
  }
}

final _storageKeyProvider = Provider<String?>((ref) {
  final identity = ref.watch(verifiedHostPreferenceIdentityProvider);
  return identity == null ? null : 'agentLaunchProfiles.v2.${identity.digest}';
});

// Capture v1 lookup keys under the current proof, before async I/O. V1
// stored only a hash, so enumerating preferences cannot establish ownership.
List<String> _legacyKeys(Ref ref) {
  final host = ref.read(activeHostProvider);
  final identity = ref.read(readListIdentityProvider);
  if (identity == null) return const [];
  String key(ReadListIdentity source) =>
      'agentLaunchProfiles.v1.${ReadListIdentity.of([host.kind.name, host.id, source.digest]).digest}';
  return [key(identity), if (host.isLocal) ...verifiedLocalInstallDisplayIdentities(ref).map(key)];
}

Future<Map<String, AgentLaunchProfile>> _readProfiles(String key, List<String> legacyKeys) async {
  String? raw;
  var migrating = false;
  try {
    final prefs = SharedPreferencesAsync();
    raw = await prefs.getString(key);
    for (final legacyKey in legacyKeys) {
      if (raw != null) break;
      raw = await prefs.getString(legacyKey);
      migrating = raw != null;
    }
  } catch (_) {
    throw StateError('Could not read saved agent launch profiles.');
  }
  if (raw == null) return {};
  final Map<String, AgentLaunchProfile> profiles;
  try {
    final rows = jsonDecode(raw) as Map<String, dynamic>;
    profiles = rows.map((id, row) => MapEntry(id, AgentLaunchProfile._fromJson(id, row as Map<String, dynamic>)));
  } catch (_) {
    // A JSON decoding error can contain the original preference text.
    throw const FormatException('Invalid saved agent launch profiles.');
  }
  if (migrating) await _writeProfiles(key, profiles);
  return profiles;
}

Future<void> _writeProfiles(String key, Map<String, AgentLaunchProfile> profiles) async {
  try {
    await SharedPreferencesAsync().setString(key, jsonEncode(profiles.map((id, p) => MapEntry(id, p._toJson()))));
  } catch (_) {
    throw StateError('Could not save agent launch profiles.');
  }
}

// A returning host must observe its earlier writes, even across a provider
// rebuild. Other hosts can load and edit while this host's I/O is pending.
final _pending = <String, Future<void>>{};

Future<T> _inOrder<T>(String key, Future<T> Function() operation) async {
  final previous = _pending[key];
  final done = Completer<void>();
  _pending[key] = done.future;
  try {
    if (previous != null) await previous;
    return await operation();
  } finally {
    if (_pending[key] == done.future) _pending.remove(key);
    done.complete();
  }
}

class AgentLaunchProfilesController extends AsyncNotifier<List<AgentLaunchProfile>> {
  @override
  FutureOr<List<AgentLaunchProfile>> build() {
    final key = ref.watch(_storageKeyProvider);
    if (key == null) return const [];
    if (!ref.isFirstBuild) {
      // Riverpod normally carries the previous value through AsyncLoading.
      state = const AsyncData([]);
      state = const AsyncLoading();
    }
    final legacyKeys = _legacyKeys(ref);
    return _inOrder(
      key,
      () async => List<AgentLaunchProfile>.unmodifiable((await _readProfiles(key, legacyKeys)).values),
    );
  }

  Future<void> save(AgentLaunchProfile profile) async {
    profile._validate();
    await _edit(profile.id, profile);
  }

  Future<void> remove(String id) async {
    if (id.trim().isEmpty) throw ArgumentError('id must not be blank.');
    await _edit(id, null);
  }

  Future<void> _edit(String id, AgentLaunchProfile? profile) async {
    final owner = ref;
    final key = owner.read(_storageKeyProvider);
    if (key == null) throw StateError('A verified host identity is required to edit agent launch profiles.');
    final legacyKeys = _legacyKeys(owner);
    await _inOrder(key, () async {
      final profiles = await _readProfiles(key, legacyKeys);
      if (profile != null) {
        profiles[id] = profile;
      } else {
        profiles.remove(id);
      }
      await _writeProfiles(key, profiles);
      if (owner.mounted && owner.read(_storageKeyProvider) == key) {
        state = AsyncData(List.unmodifiable(profiles.values));
      }
    });
  }
}

final agentLaunchProfilesProvider = AsyncNotifierProvider<AgentLaunchProfilesController, List<AgentLaunchProfile>>(
  AgentLaunchProfilesController.new,
  retry: (_, _) => null,
);
