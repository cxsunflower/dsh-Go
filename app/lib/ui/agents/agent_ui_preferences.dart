// Host-backed vendor-agent preferences for the Orca-style Agents settings
// surface and launcher.
//
// Directly consumes `dsh_client`'s `AgentVendorSettings`,
// `AgentVendorPreference`, `DshClient.agentVendorSettings()`, and
// `DshClient.saveAgentVendorSettings(...)` when connected to a patched host,
// with a host-identity-scoped local fallback (`verifiedHostPreferenceIdentityProvider`)
// for legacy hosts and per-agent model overrides.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../state/agent_conversations_state.dart' show agentConversationCatalogProvider;
import '../../state/agent_profile_launch.dart' show realModelsForAgent, resolveLaunchSurface;
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart' show activeHostProvider;
import '../../state/read_list_identity.dart' show verifiedHostPreferenceIdentityProvider;

bool _isDshId(String id) => id.trim().toLowerCase() == 'dsh';

/// Host seam wrapping `DshClient.agentVendorSettings` and
/// `DshClient.saveAgentVendorSettings`. Override in tests via
/// [agentVendorSettingsBackendProvider].
abstract class AgentVendorSettingsBackend {
  /// Returns null on legacy hosts that do not expose `/dsh-go/v1/agent-conversations/settings`.
  Future<AgentVendorSettings?> load();

  /// Persists [settings] on the host; returns null on legacy hosts.
  Future<AgentVendorSettings?> save(AgentVendorSettings settings);
}

class ClientAgentVendorSettingsBackend implements AgentVendorSettingsBackend {
  const ClientAgentVendorSettingsBackend(this.client);

  final DshClient client;

  @override
  Future<AgentVendorSettings?> load() => client.agentVendorSettings();

  @override
  Future<AgentVendorSettings?> save(AgentVendorSettings settings) => client.saveAgentVendorSettings(settings);
}

final agentVendorSettingsBackendProvider = Provider.autoDispose<AgentVendorSettingsBackend?>((ref) {
  ref.watch(activeHostProvider);
  final client = ref.watch(activeConnectionProvider.select((c) => c.value?.client));
  return client == null ? null : ClientAgentVendorSettingsBackend(client);
});

@immutable
class AgentUiPreferences {
  const AgentUiPreferences({
    this.defaultSurface = 'chat',
    this.defaultAgentId,
    this.enabledOverrides = const <String, bool>{},
    this.surfaceOverrides = const <String, String>{},
    this.hostVendorSurfaces = const <String, String>{},
    this.modelOverrides = const <String, String>{},
    this.permissionModes = const <String, String>{},
    this.orchestrationLanguage = 'en',
    this.hostBacked = false,
  });

  /// Host default open surface (`'chat'` or `'cli'`).
  final String defaultSurface;

  /// Host default launch agent ID (e.g. `'dsh'`, `'claude'`, `'codex'`).
  final String? defaultAgentId;

  /// Explicit per-vendor enabled/disabled overrides (`true` or `false`),
  /// excluding built-in `'dsh'`. Absent entries fall back to `agent.enabled`.
  final Map<String, bool> enabledOverrides;

  /// Per-vendor surface override (`'chat'` or `'cli'`). Absent means follow
  /// [defaultSurface] (clamped to a surface supported by the vendor).
  final Map<String, String> surfaceOverrides;

  /// Last host-confirmed surface per vendor, preserved when a vendor row is
  /// serialized without a live catalog entry.
  final Map<String, String> hostVendorSurfaces;

  /// Per-agent preferred model ID (validated against real host models on use).
  final Map<String, String> modelOverrides;

  /// Per-vendor permission mode (e.g. `'default'`, `'plan'`, `'read-only'`,
  /// `'workspace-write'`, `'acceptEdits'`), excluding built-in `'dsh'`.
  final Map<String, String> permissionModes;

  /// Preferred language (`'zh'` or `'en'`) for orchestration messages sent to
  /// the Lead and collaboration tasks.
  final String orchestrationLanguage;

  /// Whether the active preferences were hydrated from the host's
  /// `/dsh-go/v1/agent-conversations/settings` endpoint.
  final bool hostBacked;

  /// Effective enabled flag for [agentId]. Built-in DSH always remains enabled;
  /// explicit `true`/`false` overrides take precedence; absent entries respect
  /// the authoritative `agent.enabled` flag from the host catalog.
  bool isEnabled(String agentId, {AgentConversationAgent? agent}) {
    final clean = agentId.trim();
    if (_isDshId(clean)) return true;
    final explicit = enabledOverrides[clean];
    if (explicit != null) return explicit;
    return agent?.enabled ?? true;
  }

  String? surfaceOverrideFor(String agentId) {
    final clean = agentId.trim();
    if (_isDshId(clean)) return null;
    return surfaceOverrides[clean];
  }

  String effectiveSurfaceFor(AgentConversationAgent agent) {
    final preferred = _isDshId(agent.id) ? defaultSurface : (surfaceOverrides[agent.id] ?? defaultSurface);
    return resolveLaunchSurface(agent, preferred);
  }

  String? effectiveModelFor(AgentConversationAgent agent) {
    final models = realModelsForAgent(agent);
    if (models.isEmpty) return null;
    final override = modelOverrides[agent.id]?.trim();
    if (override != null && models.contains(override)) return override;
    final hostDefault = agent.model?.trim();
    if (hostDefault != null && models.contains(hostDefault)) return hostDefault;
    return models.first;
  }

  String effectiveDefaultAgentId(Iterable<AgentConversationAgent> detected) {
    final list = detected.toList(growable: false);
    final byId = {for (final a in list) a.id: a};
    final picked = defaultAgentId?.trim();
    if (picked != null && picked.isNotEmpty) {
      final candidate = byId[picked];
      if (candidate != null &&
          (_isDshId(candidate.id) || (candidate.installed && (candidate.chat || candidate.cli))) &&
          isEnabled(candidate.id, agent: candidate)) {
        return candidate.id;
      }
    }
    if (byId.containsKey('dsh')) return 'dsh';
    for (final a in list) {
      if ((_isDshId(a.id) || (a.installed && (a.chat || a.cli))) && isEnabled(a.id, agent: a)) {
        return a.id;
      }
    }
    return 'dsh';
  }

  /// Authoritative permission mode for [agentId]. Returns `null` for built-in
  /// DSH or when the host catalog advertises no vendor permission modes.
  String? permissionModeFor(String agentId, {AgentConversationAgent? agent}) {
    final clean = agentId.trim();
    if (_isDshId(clean)) return null;
    final saved = permissionModes[clean];
    if (agent != null) {
      if (agent.permissionModes.isEmpty) return null;
      if (saved != null && agent.permissionModes.contains(saved)) return saved;
      return agent.permissionModes.contains('default') ? 'default' : agent.permissionModes.first;
    }
    return saved;
  }

  bool collabWriteDefaultFor(String agentId) {
    final clean = agentId.trim();
    if (_isDshId(clean)) return false;
    final mode = permissionModes[clean];
    return mode == 'workspace-write' || mode == 'acceptEdits';
  }

  /// Converts UI state into the host SDK [AgentVendorSettings] wire payload.
  ///
  /// Preserves explicit `enabled: true/false` rows through every save, never
  /// emits built-in `'dsh'` inside `vendors`, and resolves a supported
  /// per-vendor surface from [catalog] (keeping CLI-only vendors on `'cli'`
  /// even when global [defaultSurface] is `'chat'`).
  AgentVendorSettings toVendorSettings({Iterable<AgentConversationAgent> catalog = const []}) {
    final byId = {for (final a in catalog) a.id: a};
    final ids = <String>{
      ...enabledOverrides.keys,
      ...surfaceOverrides.keys,
      ...permissionModes.keys,
    };
    final vendors = <String, AgentVendorPreference>{};
    for (final rawId in ids) {
      final id = rawId.trim();
      if (id.isEmpty || _isDshId(id)) continue;
      final agent = byId[id];
      final enabled = enabledOverrides[id] ?? agent?.enabled ?? true;
      final preferredSurface = surfaceOverrides[id] ?? (agent == null ? hostVendorSurfaces[id] : null) ?? defaultSurface;
      final surface = agent != null ? resolveLaunchSurface(agent, preferredSurface) : _validSurface(preferredSurface);
      final savedPerm = permissionModes[id];
      final allowedModes = agent?.permissionModes ?? const <String>[];
      final String perm;
      if (savedPerm != null && (allowedModes.isEmpty || allowedModes.contains(savedPerm))) {
        perm = savedPerm;
      } else if (allowedModes.isNotEmpty) {
        perm = allowedModes.contains('default') ? 'default' : allowedModes.first;
      } else {
        perm = 'default';
      }
      vendors[id] = AgentVendorPreference(
        enabled: enabled,
        surface: surface,
        permissionMode: perm,
      );
    }
    final resolvedDefault = defaultAgentId?.trim();
    return AgentVendorSettings(
      defaultAgentId: resolvedDefault == null || resolvedDefault.isEmpty ? 'dsh' : resolvedDefault,
      defaultSurface: _validSurface(defaultSurface),
      vendors: vendors,
    );
  }

  /// Hydrates from host [AgentVendorSettings] while keeping local [modelOverrides]
  /// and preserving explicit `enabled: true` and `enabled: false` rows.
  factory AgentUiPreferences.fromVendorSettings(
    AgentVendorSettings settings, {
    Map<String, String> modelOverrides = const <String, String>{},
    String orchestrationLanguage = 'en',
  }) {
    final enabled = <String, bool>{};
    final surfaces = <String, String>{};
    final hostSurfaces = <String, String>{};
    final perms = <String, String>{};
    final globalSurface = _validSurface(settings.defaultSurface);
    for (final entry in settings.vendors.entries) {
      final id = entry.key.trim();
      if (id.isEmpty || _isDshId(id)) continue;
      final pref = entry.value;
      enabled[id] = pref.enabled;
      if (pref.surface == 'chat' || pref.surface == 'cli') {
        hostSurfaces[id] = pref.surface;
        if (pref.surface != globalSurface) {
          surfaces[id] = pref.surface;
        }
      }
      final mode = pref.permissionMode.trim();
      if (mode.isNotEmpty && mode != 'default') {
        perms[id] = mode;
      }
    }
    return AgentUiPreferences(
      defaultSurface: globalSurface,
      defaultAgentId: settings.defaultAgentId.trim().isEmpty ? 'dsh' : settings.defaultAgentId.trim(),
      enabledOverrides: Map.unmodifiable(enabled),
      surfaceOverrides: Map.unmodifiable(surfaces),
      hostVendorSurfaces: Map.unmodifiable(hostSurfaces),
      modelOverrides: Map.unmodifiable(modelOverrides),
      permissionModes: Map.unmodifiable(perms),
      orchestrationLanguage: _validLanguage(orchestrationLanguage),
      hostBacked: true,
    );
  }

  AgentUiPreferences copyWith({
    String? defaultSurface,
    String? Function()? defaultAgentId,
    Map<String, bool>? enabledOverrides,
    Map<String, String>? surfaceOverrides,
    Map<String, String>? hostVendorSurfaces,
    Map<String, String>? modelOverrides,
    Map<String, String>? permissionModes,
    String? orchestrationLanguage,
    bool? hostBacked,
  }) => AgentUiPreferences(
    defaultSurface: defaultSurface ?? this.defaultSurface,
    defaultAgentId: defaultAgentId == null ? this.defaultAgentId : defaultAgentId(),
    enabledOverrides: enabledOverrides ?? this.enabledOverrides,
    surfaceOverrides: surfaceOverrides ?? this.surfaceOverrides,
    hostVendorSurfaces: hostVendorSurfaces ?? this.hostVendorSurfaces,
    modelOverrides: modelOverrides ?? this.modelOverrides,
    permissionModes: permissionModes ?? this.permissionModes,
    orchestrationLanguage: orchestrationLanguage == null
        ? this.orchestrationLanguage
        : _validLanguage(orchestrationLanguage),
    hostBacked: hostBacked ?? this.hostBacked,
  );

  Map<String, Object?> toJson() => {
    'defaultSurface': defaultSurface,
    if (defaultAgentId != null) 'defaultAgentId': defaultAgentId,
    if (enabledOverrides.isNotEmpty) 'enabledOverrides': enabledOverrides,
    if (surfaceOverrides.isNotEmpty) 'surfaceOverrides': surfaceOverrides,
    if (hostVendorSurfaces.isNotEmpty) 'hostVendorSurfaces': hostVendorSurfaces,
    if (modelOverrides.isNotEmpty) 'modelOverrides': modelOverrides,
    if (permissionModes.isNotEmpty) 'permissionModes': permissionModes,
    if (orchestrationLanguage != 'en') 'orchestrationLanguage': orchestrationLanguage,
  };

  static String _validSurface(Object? raw, {String fallback = 'chat'}) =>
      raw == 'cli' ? 'cli' : (raw == 'chat' ? 'chat' : fallback);

  static String _validLanguage(Object? raw, {String fallback = 'en'}) =>
      raw == 'zh' ? 'zh' : (raw == 'en' ? 'en' : fallback);

  factory AgentUiPreferences.fromJson(Object? value) {
    if (value is! Map) return const AgentUiPreferences();
    final enabled = <String, bool>{};
    if (value['disabledAgents'] is List) {
      for (final item in value['disabledAgents'] as List) {
        if (item is String) {
          final id = item.trim();
          if (id.isNotEmpty && !_isDshId(id)) enabled[id] = false;
        }
      }
    }
    if (value['enabledOverrides'] is Map) {
      for (final entry in (value['enabledOverrides'] as Map).entries) {
        if (entry.key is String && entry.value is bool) {
          final id = (entry.key as String).trim();
          if (id.isNotEmpty && !_isDshId(id)) enabled[id] = entry.value as bool;
        }
      }
    }
    final surfaces = <String, String>{};
    if (value['surfaceOverrides'] is Map) {
      for (final entry in (value['surfaceOverrides'] as Map).entries) {
        if (entry.key is String && (entry.value == 'chat' || entry.value == 'cli')) {
          final id = (entry.key as String).trim();
          if (id.isNotEmpty && !_isDshId(id)) surfaces[id] = entry.value as String;
        }
      }
    }
    final hostSurfaces = <String, String>{};
    if (value['hostVendorSurfaces'] is Map) {
      for (final entry in (value['hostVendorSurfaces'] as Map).entries) {
        if (entry.key is String && (entry.value == 'chat' || entry.value == 'cli')) {
          final id = (entry.key as String).trim();
          if (id.isNotEmpty && !_isDshId(id)) hostSurfaces[id] = entry.value as String;
        }
      }
    }
    final models = <String, String>{};
    if (value['modelOverrides'] is Map) {
      for (final entry in (value['modelOverrides'] as Map).entries) {
        if (entry.key is String && entry.value is String && (entry.value as String).trim().isNotEmpty) {
          models[(entry.key as String).trim()] = (entry.value as String).trim();
        }
      }
    }
    final perms = <String, String>{};
    if (value['permissionModes'] is Map) {
      for (final entry in (value['permissionModes'] as Map).entries) {
        if (entry.key is String && entry.value is String && (entry.value as String).trim().isNotEmpty) {
          final id = (entry.key as String).trim();
          if (id.isNotEmpty && !_isDshId(id)) perms[id] = (entry.value as String).trim();
        }
      }
    }
    final rawDefault = value['defaultAgentId'];
    final defaultId = rawDefault is String && rawDefault.trim().isNotEmpty ? rawDefault.trim() : null;
    return AgentUiPreferences(
      defaultSurface: _validSurface(value['defaultSurface']),
      defaultAgentId: defaultId,
      enabledOverrides: Map.unmodifiable(enabled),
      surfaceOverrides: Map.unmodifiable(surfaces),
      hostVendorSurfaces: Map.unmodifiable(hostSurfaces),
      modelOverrides: Map.unmodifiable(models),
      permissionModes: Map.unmodifiable(perms),
      orchestrationLanguage: _validLanguage(value['orchestrationLanguage']),
    );
  }
}

/// Returns the authoritative host-provided command preview for [agent] under
/// [permissionMode], or `null` when the host catalog does not advertise one.
/// Never synthesizes client-side shell flags.
String? agentCommandPreview(
  AgentConversationAgent agent, {
  String? permissionMode,
}) {
  if (agent.commandPreviews.isEmpty) return null;
  final trimmedMode = permissionMode?.trim();
  final hostPreview = (trimmedMode != null && trimmedMode.isNotEmpty
          ? agent.commandPreviews[trimmedMode]?.trim()
          : null) ??
      agent.commandPreviews['default']?.trim();
  if (hostPreview == null || hostPreview.isEmpty) return null;
  return hostPreview;
}

final _prefsStorageKeyProvider = Provider<String?>((ref) {
  final identity = ref.watch(verifiedHostPreferenceIdentityProvider);
  return identity == null ? null : 'agentUiPreferences.v1.${identity.digest}';
});

final _pendingWrites = <String, Future<void>>{};

Future<T> _serialized<T>(String key, Future<T> Function() run) async {
  final prior = _pendingWrites[key];
  final done = Completer<void>();
  _pendingWrites[key] = done.future;
  try {
    if (prior != null) await prior;
    return await run();
  } finally {
    if (_pendingWrites[key] == done.future) _pendingWrites.remove(key);
    done.complete();
  }
}

Future<AgentUiPreferences> _loadPrefs(String key) async {
  try {
    final raw = await SharedPreferencesAsync().getString(key);
    if (raw == null || raw.isEmpty) return const AgentUiPreferences();
    return AgentUiPreferences.fromJson(jsonDecode(raw));
  } catch (_) {
    return const AgentUiPreferences();
  }
}

Future<void> _savePrefs(String key, AgentUiPreferences value) async {
  try {
    await SharedPreferencesAsync().setString(key, jsonEncode(value.toJson()));
  } catch (_) {
    // Keep in-memory state usable if preferences backend is unavailable.
  }
}

class AgentUiPreferencesController extends Notifier<AgentUiPreferences> {
  String? _loadedKey;
  AgentVendorSettingsBackend? _backend;
  int _generation = 0;
  int _inFlightWrites = 0;
  int _confirmedWriteRevision = 0;
  AgentUiPreferences _confirmed = const AgentUiPreferences();
  Future<void> _saveQueue = Future<void>.value();

  @override
  AgentUiPreferences build() {
    final key = ref.watch(_prefsStorageKeyProvider);
    final backend = ref.watch(agentVendorSettingsBackendProvider);
    final gen = ++_generation;
    _loadedKey = key;
    _backend = backend;
    _inFlightWrites = 0;
    _confirmedWriteRevision = 0;
    _confirmed = const AgentUiPreferences();
    _saveQueue = Future<void>.value();
    if (key != null || backend != null) {
      unawaited(_hydrate(key, backend, gen));
    }
    return const AgentUiPreferences();
  }

  Future<void> _hydrate(String? key, AgentVendorSettingsBackend? backend, int gen) async {
    final startConfirmedWrite = _confirmedWriteRevision;
    var local = const AgentUiPreferences();
    if (key != null) {
      local = await _serialized(key, () => _loadPrefs(key));
      if (!ref.mounted || _generation != gen || _loadedKey != key || !identical(_backend, backend)) return;
      if (_confirmedWriteRevision == startConfirmedWrite && !_confirmed.hostBacked) {
        _confirmed = local;
        if (_inFlightWrites == 0) state = local;
      }
    }
    if (backend != null) {
      try {
        final remote = await backend.load();
        if (!ref.mounted || _generation != gen || !identical(_backend, backend)) return;
        if (_confirmedWriteRevision != startConfirmedWrite) return;
        if (remote != null) {
          final models = state.modelOverrides.isNotEmpty ? state.modelOverrides : local.modelOverrides;
          final lang = state.orchestrationLanguage != 'en' ? state.orchestrationLanguage : local.orchestrationLanguage;
          final hydrated = AgentUiPreferences.fromVendorSettings(
            remote,
            modelOverrides: models,
            orchestrationLanguage: lang,
          );
          _confirmed = hydrated;
          if (_inFlightWrites == 0) {
            state = hydrated;
          }
        }
      } catch (_) {
        // Keep local fallback if the host settings endpoint is unreachable.
      }
    }
  }

  Future<void> _mutate(
    AgentUiPreferences Function(AgentUiPreferences current) update, {
    bool syncHost = true,
  }) {
    final owner = ref;
    final key = owner.read(_prefsStorageKeyProvider);
    final backend = _backend;
    final gen = _generation;

    if (!syncHost || backend == null) {
      final next = update(state);
      state = next;
      if (_inFlightWrites == 0) _confirmed = next;
      if (key == null) return Future<void>.value();
      return _serialized(key, () async {
        await _savePrefs(key, next);
        if (owner.mounted && _generation == gen && _loadedKey == key) {
          state = next;
        }
      });
    }

    _inFlightWrites++;
    final previousTail = _saveQueue;
    final result = Completer<void>();
    _saveQueue = result.future.catchError((Object _) {});

    unawaited(
      () async {
        try {
          await previousTail;
          if (!owner.mounted || !identical(_backend, backend)) {
            result.complete();
            return;
          }
          final base = _generation == gen ? state : _confirmed;
          final next = update(base);
          if (_generation == gen) state = next;

          final catalogAsync = owner.read(agentConversationCatalogProvider);
          final catalog = catalogAsync.isLoading || catalogAsync.hasError
              ? const <AgentConversationAgent>[]
              : (catalogAsync.value ?? const <AgentConversationAgent>[]);

          final saved = await backend.save(next.toVendorSettings(catalog: catalog));
          if (!owner.mounted || !identical(_backend, backend)) {
            result.complete();
            return;
          }
          if (_generation != gen) {
            // A reload raced on the same backend while our host save succeeded:
            // re-sync the newer generation so it converges to host state.
            if (saved != null) {
              owner.invalidate(agentUiPreferencesProvider);
              owner.invalidate(agentConversationCatalogProvider);
            }
            result.complete();
            return;
          }
          if (saved != null) {
            _confirmedWriteRevision++;
            final confirmed = AgentUiPreferences.fromVendorSettings(
              saved,
              modelOverrides: state.modelOverrides,
              orchestrationLanguage: state.orchestrationLanguage,
            );
            _confirmed = confirmed;
            if (_inFlightWrites <= 1) {
              state = confirmed;
            }
            owner.invalidate(agentConversationCatalogProvider);
            if (key != null) {
              await _serialized(key, () => _savePrefs(key, confirmed));
            }
          } else {
            _confirmed = next;
            if (_inFlightWrites <= 1) {
              state = next;
            }
            if (key != null) {
              await _serialized(key, () => _savePrefs(key, next));
            }
          }
          result.complete();
        } catch (error, stackTrace) {
          if (owner.mounted && _generation == gen && identical(_backend, backend)) {
            state = _confirmed;
          }
          result.completeError(error, stackTrace);
        } finally {
          if (owner.mounted && _generation == gen && identical(_backend, backend) && _inFlightWrites > 0) {
            _inFlightWrites--;
          }
        }
      }(),
    );

    return result.future;
  }

  Future<void> setDefaultSurface(String surface) {
    final clean = surface == 'cli' ? 'cli' : 'chat';
    return _mutate((s) => s.copyWith(defaultSurface: clean));
  }

  Future<void> setDefaultAgent(String agentId) {
    final clean = agentId.trim();
    if (clean.isEmpty) return Future<void>.value();
    if (_isDshId(clean)) {
      return _mutate((s) => s.copyWith(defaultAgentId: () => 'dsh'));
    }
    return _mutate((s) {
      final enabled = Map<String, bool>.of(s.enabledOverrides)..[clean] = true;
      return s.copyWith(defaultAgentId: () => clean, enabledOverrides: Map.unmodifiable(enabled));
    });
  }

  Future<void> setAgentEnabled(String agentId, bool enabled) {
    final clean = agentId.trim();
    if (clean.isEmpty || _isDshId(clean)) return Future<void>.value();
    return _mutate((s) {
      final nextEnabled = Map<String, bool>.of(s.enabledOverrides)..[clean] = enabled;
      final nextDefault = !enabled && s.defaultAgentId == clean ? () => 'dsh' : null;
      return s.copyWith(defaultAgentId: nextDefault, enabledOverrides: Map.unmodifiable(nextEnabled));
    });
  }

  Future<void> setAgentSurface(String agentId, String? surface) {
    final clean = agentId.trim();
    if (clean.isEmpty || _isDshId(clean)) return Future<void>.value();
    return _mutate((s) {
      final next = Map<String, String>.of(s.surfaceOverrides);
      final nextHost = Map<String, String>.of(s.hostVendorSurfaces);
      if (surface == 'chat' || surface == 'cli') {
        next[clean] = surface!;
        nextHost[clean] = surface;
      } else {
        next.remove(clean);
        nextHost.remove(clean);
      }
      return s.copyWith(
        surfaceOverrides: Map.unmodifiable(next),
        hostVendorSurfaces: Map.unmodifiable(nextHost),
      );
    });
  }

  Future<void> setAgentModel(String agentId, String? model) {
    final clean = agentId.trim();
    if (clean.isEmpty) return Future<void>.value();
    return _mutate((s) {
      final next = Map<String, String>.of(s.modelOverrides);
      final trimmed = model?.trim();
      if (trimmed == null || trimmed.isEmpty) {
        next.remove(clean);
      } else {
        next[clean] = trimmed;
      }
      return s.copyWith(modelOverrides: Map.unmodifiable(next));
    }, syncHost: false);
  }

  Future<void> setAgentPermissionMode(String agentId, String mode) {
    final clean = agentId.trim();
    final trimmedMode = mode.trim();
    if (clean.isEmpty || trimmedMode.isEmpty || _isDshId(clean)) return Future<void>.value();
    return _mutate((s) {
      final next = Map<String, String>.of(s.permissionModes);
      if (trimmedMode == 'default') {
        next.remove(clean);
      } else {
        next[clean] = trimmedMode;
      }
      return s.copyWith(permissionModes: Map.unmodifiable(next));
    });
  }

  Future<void> setOrchestrationLanguage(String language) {
    final clean = language.trim() == 'zh' ? 'zh' : 'en';
    return _mutate((s) => s.copyWith(orchestrationLanguage: clean), syncHost: false);
  }
}

final agentUiPreferencesProvider = NotifierProvider<AgentUiPreferencesController, AgentUiPreferences>(
  AgentUiPreferencesController.new,
);
