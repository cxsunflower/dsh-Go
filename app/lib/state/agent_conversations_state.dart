import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'connection_state.dart';
import 'hosts_state.dart';
import 'new_chat_modes.dart';
import 'read_list_cache.dart';
import 'read_list_epoch.dart';
import 'read_list_identity.dart';
import 'sessions_state.dart' show currentSessionProvider;
import 'workspaces_state.dart' show selectedWorkspaceProvider;

class AgentHistoryQuery {
  const AgentHistoryQuery({this.cwd, this.scope = 'workspace', this.agent, this.query, this.cursor});

  final String? cwd, agent, query, cursor;
  final String scope;

  @override
  bool operator ==(Object other) =>
      other is AgentHistoryQuery &&
      cwd == other.cwd &&
      scope == other.scope &&
      agent == other.agent &&
      query == other.query &&
      cursor == other.cursor;

  @override
  int get hashCode => Object.hash(cwd, scope, agent, query, cursor);
}

/// Shared current-host history query used by open-conversation UI surfaces
/// (mixed sidebar, tab bar, conversation view) so Riverpod deduplicates fetches.
AgentHistoryQuery currentHostOpenHistoryQuery(Workspace? selectedWorkspace) =>
    AgentHistoryQuery(cwd: selectedWorkspace?.path, scope: selectedWorkspace != null ? 'workspace' : 'all');

/// Whether [title] is empty or only the raw provider-id placeholder returned by
/// the bridge at create time (e.g. `'codex'`, `'claude'`, `'antigravity'`).
bool isPlaceholderAgentConversationTitle(String? title, String agent) {
  final trimmed = title?.trim() ?? '';
  if (trimmed.isEmpty) return true;
  final normAgent = agent.trim().toLowerCase();
  return normAgent.isNotEmpty && trimmed.toLowerCase() == normAgent;
}

/// Derives a bounded in-memory display title from the user's first prompt.
/// Never persisted to SharedPreferences.
String? agentConversationTitleFromPrompt(String? prompt, String agent, {int maxChars = 120}) {
  if (prompt == null) return null;
  for (final line in prompt.split(RegExp(r'\r?\n'))) {
    final clean = line.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (clean.isEmpty) continue;
    final bounded = clean.length <= maxChars ? clean : clean.substring(0, maxChars).trimRight();
    return isPlaceholderAgentConversationTitle(bounded, agent) ? null : bounded;
  }
  return null;
}

/// Process-local, host+identity-scoped map of conversation ID -> display title
/// derived from authoritative current-host history or first prompt on start.
/// Never persisted to SharedPreferences and never holds control fields.
class AgentConversationTitlesController extends Notifier<Map<String, String>> {
  final _hostConfirmed = <String>{};

  @override
  Map<String, String> build() {
    ref.watch(activeHostProvider);
    ref.watch(readListIdentityProvider);
    ref.watch(agentConversationBackendProvider);
    _hostConfirmed.clear();
    return const {};
  }

  void observeHostRows(Iterable<AgentConversation> rows) {
    Map<String, String>? next;
    for (final row in rows) {
      if (isPlaceholderAgentConversationTitle(row.title, row.agent)) continue;
      final title = row.title.trim();
      _hostConfirmed.add(row.id);
      if ((next ?? state)[row.id] != title) {
        next ??= Map<String, String>.of(state);
        next[row.id] = title;
      }
    }
    if (next != null) state = Map.unmodifiable(next);
  }

  void observePrompt(String id, String agent, String? prompt) {
    if (_hostConfirmed.contains(id)) return;
    final title = agentConversationTitleFromPrompt(prompt, agent);
    if (title == null || state[id] == title) return;
    state = Map.unmodifiable({...state, id: title});
  }
}

final agentConversationTitlesProvider = NotifierProvider<AgentConversationTitlesController, Map<String, String>>(
  AgentConversationTitlesController.new,
);

/// Operations on one connected host. Override [agentConversationBackendProvider] in tests.
class AgentConversationBackend {
  const AgentConversationBackend(this._client);
  final DshClient _client;

  Future<List<AgentConversationAgent>?> catalog() => _client.agentConversationCatalog();

  Future<AgentConversationPage> history(AgentHistoryQuery query) => _client.agentConversationHistory(
    cwd: query.cwd,
    scope: query.scope,
    agent: query.agent,
    query: query.query,
    cursor: query.cursor,
  );

  Future<AgentConversation> create({
    required String requestId,
    required String agent,
    String? cwd,
    String? workspaceId,
    String? model,
    String surface = 'chat',
    String? prompt,
  }) => _client.createAgentConversation(
    requestId: requestId,
    agent: agent,
    cwd: cwd,
    workspaceId: workspaceId,
    model: model,
    surface: surface,
    prompt: prompt,
  );

  Future<AgentConversation> resume(String id, {required String requestId, String surface = 'chat'}) =>
      _client.resumeAgentConversation(id, requestId: requestId, surface: surface);

  Future<List<CollaborationItem>> transcript(String id) => _client.agentConversationTranscript(id);
}

final _agentConversationClientProvider = Provider<DshClient?>((ref) {
  final host = ref.watch(activeHostProvider);
  return ref.watch(activeConnectionProvider.select((value) => readListConnection(value, host)?.client));
});

final agentConversationBackendProvider = Provider<AgentConversationBackend?>((ref) {
  ref.watch(readListIdentityProvider);
  ref.watch(readListCredentialEpochProvider);
  final client = ref.watch(_agentConversationClientProvider);
  return client == null ? null : AgentConversationBackend(client);
});

final agentCliManagementProvider = Provider<Future<void> Function(String, AgentCliAction)?>((ref) {
  ref.watch(verifiedHostPreferenceIdentityProvider);
  ref.watch(readListCredentialEpochProvider);
  final client = ref.watch(_agentConversationClientProvider);
  if (client == null) return null;
  return (agent, action) async {
    try {
      await client.manageAgentCli(agent, action);
    } finally {
      if (ref.mounted) {
        ref.invalidate(agentConversationCatalogProvider);
      }
    }
  };
});

const _offline = DshRemoteException('unavailable', 'Not connected to host');

final agentConversationCatalogProvider = FutureProvider.autoDispose<List<AgentConversationAgent>?>((ref) {
  return (ref.watch(agentConversationBackendProvider) ?? (throw _offline)).catalog();
});

/// On reload Riverpod normally retains the last value. History and transcript
/// consumers render that value during refresh, so discard it on owner changes.
abstract class _OwnedRead<T> extends AsyncNotifier<T> {
  AgentConversationBackend backend(T empty) {
    ref.watch(activeHostProvider);
    ref.watch(readListIdentityProvider);
    final backend = ref.watch(agentConversationBackendProvider);
    if (ref.isReload) {
      state = AsyncData(empty);
      state = const AsyncLoading();
    }
    return backend ?? (throw _offline);
  }
}

class _History extends _OwnedRead<AgentConversationPage> {
  _History(this.query);
  final AgentHistoryQuery query;

  @override
  Future<AgentConversationPage> build() async {
    final source = backend(const AgentConversationPage(conversations: []));
    final identity = ref.read(readListIdentityProvider);
    final cache = ref.read(readListCacheProvider);
    final page = await source.history(query);
    for (final row in page.conversations) {
      cache.stamp(row, identity, source);
    }
    if (ref.mounted &&
        ref.read(readListIdentityProvider) == identity &&
        ref.read(agentConversationBackendProvider) == source) {
      ref.read(agentConversationTitlesProvider.notifier).observeHostRows(page.conversations);
    }
    return page;
  }
}

final agentConversationHistoryProvider = AsyncNotifierProvider.autoDispose
    .family<_History, AgentConversationPage, AgentHistoryQuery>(_History.new);

class _Transcript extends _OwnedRead<List<CollaborationItem>> {
  _Transcript(this.id);
  final String id;

  @override
  Future<List<CollaborationItem>> build() async {
    final ref = this.ref;
    final source = backend(const []);
    Timer? timer;
    var finished = false;
    void schedule() {
      if (finished && ref.mounted && !ref.isPaused) {
        timer = Timer(const Duration(seconds: 2), ref.invalidateSelf);
      }
    }

    ref.onCancel(() => timer?.cancel());
    ref.onResume(schedule);
    ref.onDispose(() => timer?.cancel());
    try {
      return await source.transcript(id);
    } finally {
      finished = true;
      schedule();
    }
  }
}

final agentConversationTranscriptProvider = AsyncNotifierProvider.autoDispose
    .family<_Transcript, List<CollaborationItem>, String>(_Transcript.new, retry: (_, _) => null);

String _surface(String value) {
  if (value != 'chat' && value != 'cli') throw ArgumentError.value(value, 'surface');
  return value;
}

class AgentConversationTab {
  const AgentConversationTab({
    required this.key,
    required this.agent,
    this.displayName,
    this.model,
    this.draftModel,
    this.draftPreset,
    this._unsentAlias = false,
    this.theme,
    this.surface = 'chat',
    this.conversation,
    this.dshSessionId,
    this.cwd,
    this.draft = '',
    this.workspaceId,
    this._createRequestId,
    this._resumeRequestId,
  });

  final String key, agent, surface, draft;

  /// User-assigned launch profile label, independent of the host conversation title.
  final String? displayName;

  /// Full native choices until the first send binds this tab to a session.
  final ModelSelection? draftModel;
  final String? draftPreset;
  final bool _unsentAlias;
  bool get isNativeDraft => agent == 'dsh' && conversation == null && dshSessionId == null;
  bool get _recoverable =>
      displayName?.trim().isNotEmpty == true &&
      conversation == null &&
      dshSessionId == null &&
      _resumeRequestId == null &&
      (isNativeDraft || _unsentAlias);
  final String? model, theme, cwd, workspaceId, dshSessionId;
  final AgentConversation? conversation;
  final String? _createRequestId;
  final String? _resumeRequestId;

  AgentConversationTab _copy({
    String? displayName,
    String? Function()? model,
    ModelSelection? Function()? draftModel,
    String? Function()? draftPreset,
    bool? unsentAlias,
    String? surface,
    String? draft,
    AgentConversation? row,
    String? sessionId,
    String? Function()? createId,
    String? Function()? resumeId,
    ({String? workspaceId, String? cwd})? workspace,
  }) => AgentConversationTab(
    key: key,
    agent: agent,
    displayName: displayName ?? this.displayName,
    model: row?.model ?? (model == null ? this.model : model()),
    draftModel: row != null || sessionId != null ? null : (draftModel == null ? this.draftModel : draftModel()),
    draftPreset: row != null || sessionId != null ? null : (draftPreset == null ? this.draftPreset : draftPreset()),
    unsentAlias: row == null && (unsentAlias ?? _unsentAlias),
    theme: row?.theme ?? theme,
    cwd: workspace == null ? row?.cwd ?? cwd : workspace.cwd,
    workspaceId: workspace == null ? workspaceId : workspace.workspaceId,
    surface: surface ?? this.surface,
    draft: draft ?? this.draft,
    conversation: row ?? conversation,
    dshSessionId: agent == 'dsh' ? row?.nativeId ?? sessionId ?? dshSessionId : null,
    createRequestId: createId == null ? _createRequestId : createId(),
    resumeRequestId: resumeId == null ? _resumeRequestId : resumeId(),
  );

  Map<String, Object?> toJson() => {
    'key': key,
    'agent': agent,
    'displayName': ?displayName,
    'model': ?model,
    'draftModel': ?draftModel?.toJson(),
    'draftPreset': ?draftPreset,
    if (_unsentAlias) 'unsentAlias': true,
    'theme': ?theme,
    'cwd': ?cwd,
    'workspaceId': ?workspaceId,
    'dshSessionId': ?dshSessionId,
    'surface': surface,
    'draft': draft,
    // Whitelist the routing and display metadata needed to reopen a tab.
    // Both title and lastMessage may contain a verbatim user prompt.
    if (conversation case final row?)
      'conversation': {
        'id': row.id,
        'agent': row.agent,
        'cwd': row.cwd,
        'status': row.status,
        'updatedAt': row.updatedAt.toUtc().toIso8601String(),
        'nativeId': ?row.nativeId,
        'ownerSessionId': ?row.ownerSessionId,
        'terminalId': ?row.terminalId,
        'leadId': ?row.leadId,
        'taskId': ?row.taskId,
        'canResume': row.canResume,
      },
    'resumeRequestId': ?_resumeRequestId,
    'createRequestId': ?_createRequestId,
  };

  factory AgentConversationTab.fromJson(Map<String, dynamic> map) => AgentConversationTab(
    key: map['key'] as String,
    agent: map['agent'] as String,
    displayName: map['displayName'] as String?,
    model: map['model'] as String?,
    draftModel: ModelSelection.fromJson(map['draftModel']),
    draftPreset: map['draftPreset'] as String?,
    unsentAlias: map['unsentAlias'] == true,
    theme: map['theme'] as String?,
    cwd: map['cwd'] as String?,
    workspaceId: map['workspaceId'] as String?,
    dshSessionId: map['dshSessionId'] as String?,
    surface: _surface(map['surface'] as String),
    draft: map['draft'] as String? ?? '',
    createRequestId: map['createRequestId'] as String?,
    resumeRequestId: map['resumeRequestId'] as String?,
    conversation: map['conversation'] == null
        ? null
        : AgentConversation.fromJson({
            ...map['conversation'] as Map<String, dynamic>,
            'title': '',
            'model': map['model'],
            'theme': map['theme'],
          }),
  );
}

class AgentWorkbenchState {
  const AgentWorkbenchState({this.tabs = const [], this.activeKey});
  final List<AgentConversationTab> tabs;
  final String? activeKey;
  AgentConversationTab? _tab(String? key) => tabs.where((tab) => tab.key == key).firstOrNull;
  AgentConversationTab? get activeTab => _tab(activeKey);

  AgentWorkbenchState _select(String? key) => AgentWorkbenchState(tabs: tabs, activeKey: key);

  AgentWorkbenchState get _namedDrafts {
    final drafts = AgentWorkbenchState(tabs: tabs.where((tab) => tab._recoverable).toList());
    return drafts._select(drafts._tab(activeKey)?.key);
  }

  AgentWorkbenchState _restoreNamedDrafts(AgentWorkbenchState saved) {
    final drafts = {
      for (final tab in saved.tabs)
        if (tab._recoverable) tab.key: tab,
    };
    final merged = <AgentConversationTab>[];
    for (final tab in tabs) {
      final replacement = drafts.remove(tab.key);
      if (!tab._recoverable) {
        merged.add(tab);
      } else if (replacement != null) {
        merged.add(replacement);
      }
    }
    final next = AgentWorkbenchState(tabs: List.unmodifiable([...merged, ...drafts.values]));
    final recovered = next._tab(saved.activeKey);
    return next._select(next._tab(activeKey)?.key ?? (recovered?._recoverable == true ? recovered!.key : null));
  }

  AgentWorkbenchState _put(AgentConversationTab tab, {bool activate = false}) {
    final next = <AgentConversationTab>[];
    var inserted = false;
    var selection = activeKey;
    for (final old in tabs) {
      if (old.key == tab.key || tab.conversation != null && old.conversation?.id == tab.conversation!.id) {
        if (!inserted) next.add(tab);
        inserted = true;
        if (old.key == activeKey) selection = tab.key;
      } else {
        next.add(old);
      }
    }
    if (!inserted) next.add(tab);
    return AgentWorkbenchState(tabs: List.unmodifiable(next), activeKey: activate ? tab.key : selection);
  }

  AgentWorkbenchState _remove(String key) {
    final next = tabs.where((tab) => tab.key != key).toList(growable: false);
    return AgentWorkbenchState(
      tabs: List.unmodifiable(next),
      activeKey: activeKey == key ? next.lastOrNull?.key : activeKey,
    );
  }

  Map<String, Object?> toJson() => {
    'activeKey': activeKey,
    'tabs': [for (final tab in tabs) tab.toJson()],
  };

  factory AgentWorkbenchState.fromJson(Map<String, dynamic> map) {
    final tabs = (map['tabs'] as List).cast<Map<String, dynamic>>().map(AgentConversationTab.fromJson);
    final state = AgentWorkbenchState(tabs: List.unmodifiable(tabs));
    return state._select(state._tab(map['activeKey'] as String?)?.key);
  }
}

typedef _Edit = AgentWorkbenchState Function(AgentWorkbenchState);

/// Replays edits made during the initial preference read over the saved tabs.
/// Each instance owns its host key, even if the user switches hosts mid-read.
class _StoredWorkbench {
  _StoredWorkbench(this.host, ReadListIdentity? identity, ReadListIdentity? draftOwner)
    : key = identity == null ? null : _key(host, identity),
      draftKey = draftOwner == null ? null : 'agentWorkbenchDrafts.v1.${draftOwner.digest}';
  static String _key(HostRef host, ReadListIdentity id) => 'agentWorkbench.${host.kind.name}.${host.id}.${id.digest}';
  final HostRef host;
  final String? key;
  final String? draftKey;
  AgentWorkbenchState value = const AgentWorkbenchState();
  SharedPreferences? _prefs;
  List<_Edit>? _early;

  AgentWorkbenchState? _read(SharedPreferences prefs, String key) {
    final raw = prefs.get(key);
    if (raw is! String) return null;
    try {
      return AgentWorkbenchState.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } on Object {
      return null;
    }
  }

  Future<void> load(Iterable<ReadListIdentity> legacyDraftIdentities) async {
    final key = this.key;
    if (key == null) return;
    final early = _early = <_Edit>[];
    final SharedPreferences prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (_) {
      // Storage is unavailable. The edits already took effect in memory.
      return;
    } finally {
      // Only a pending restore needs to retain edit callbacks.
      _early = null;
    }
    final strict = _read(prefs, key);
    var restored = strict ?? const AgentWorkbenchState();
    final draftKey = this.draftKey;
    if (draftKey != null) {
      final durable = _read(prefs, draftKey);
      if (durable != null) {
        restored = restored._restoreNamedDrafts(durable);
      } else if (strict == null && !prefs.containsKey(draftKey)) {
        // Older local installs wrote only the epoch-scoped workbench. Only
        // names derived from this verified root and account can supply drafts.
        for (final identity in legacyDraftIdentities) {
          final legacy = _read(prefs, _key(host, identity));
          if (legacy != null) {
            restored = legacy._namedDrafts;
            break;
          }
        }
      }
    }
    _prefs = prefs;
    value = early.fold(restored, (view, edit) => edit(view));
    if (early.isNotEmpty) {
      unawaited(_save(prefs));
    } else if (draftKey != null && !prefs.containsKey(draftKey) && value.tabs.any((tab) => tab._recoverable)) {
      unawaited(_saveNamedDrafts(prefs));
    }
  }

  void edit(_Edit change) {
    value = change(value);
    final prefs = _prefs;
    _early?.add(change);
    if (prefs != null) unawaited(_save(prefs));
  }

  Future<void> _save(SharedPreferences prefs) async {
    final snapshot = jsonEncode(value.toJson());
    try {
      await Future.wait([prefs.setString(key!, snapshot), _saveNamedDrafts(prefs)]);
    } catch (_) {
      // Keep this view usable. The next edit writes the complete snapshot.
    }
  }

  Future<void> _saveNamedDrafts(SharedPreferences prefs) async {
    final key = draftKey;
    if (key == null) return;
    final drafts = value._namedDrafts;
    if (drafts.tabs.isEmpty && !prefs.containsKey(key)) return;
    final json = jsonEncode(drafts.toJson());
    if (prefs.get(key) == json) return;
    try {
      await prefs.setString(key, json);
    } on Object {
      // As with the live workbench, the next edit retries this snapshot.
    }
  }
}

class AgentWorkbenchController extends Notifier<AgentWorkbenchState> {
  _StoredWorkbench? _store;
  int? _retiredNativeRevision;
  final _pending = <String, ({AgentConversationBackend backend, Future<AgentConversation> result})>{};

  @override
  AgentWorkbenchState build() {
    final owner = ref;
    final host = owner.watch(activeHostProvider);
    final identity = owner.watch(readListIdentityProvider);
    final draftOwner = owner.watch(verifiedHostPreferenceIdentityProvider);
    // Without a verified identity, live tabs last only for this connection.
    if (identity == null) owner.watch(agentConversationBackendProvider);
    final previous = _store;
    final store = _store = _StoredWorkbench(host, identity, draftOwner);
    _pending.clear();
    final current = owner.read(currentSessionProvider.notifier);
    var revision = current.selectionRevision;
    var observedRevision = revision;
    final native = owner.read(currentSessionProvider);
    if (previous?.host == host &&
        native != null &&
        (_retiredNativeRevision == revision || previous!.value.tabs.any((t) => t.dshSessionId == native))) {
      // The native controller is host-scoped. Until its selection is cleared
      // outside build, an immediate new draft must not capture the old ID.
      _retiredNativeRevision = revision;
      scheduleMicrotask(() {
        if (owner.mounted && identical(_store, store) && current.selectionRevision == revision) {
          current.select(null);
          revision = current.selectionRevision;
        }
      });
    }
    unawaited(
      store.load(draftOwner == null ? const [] : verifiedLocalInstallDisplayIdentities(owner)).then((_) {
        if (!owner.mounted ||
            !identical(_store, store) ||
            host != owner.read(activeHostProvider) ||
            identity != owner.read(readListIdentityProvider)) {
          return;
        }
        state = store.value;
        if (state.activeTab != null && revision == current.selectionRevision) _syncNative();
      }),
    );
    owner.listen(currentSessionProvider, (_, sessionId) {
      if (host != owner.read(activeHostProvider) || identity != owner.read(readListIdentityProvider)) return;
      // CurrentSession's own cold-start read may finish after our view. It
      // restores the underlying native screen, not a new picker selection.
      if (current.selectionRevision == observedRevision) return;
      observedRevision = current.selectionRevision;
      final tab = state.activeTab;
      if (tab?.agent == 'dsh' &&
          tab!.key == current.creatingDraftKey &&
          tab.dshSessionId == null &&
          sessionId != null &&
          tab.conversation == null &&
          !state.tabs.any((t) => t.dshSessionId == sessionId)) {
        _update(tab.key, (t) => t._copy(sessionId: sessionId));
      } else if (state.tabs.isNotEmpty && tab?.dshSessionId != sessionId) {
        _selectNative(sessionId);
      }
    });
    return store.value;
  }

  void _edit(_Edit change) {
    final store = _store!;
    store.edit(change);
    state = store.value;
  }

  void _syncNative() {
    final tab = state.activeTab;
    if (tab == null || tab.agent == 'dsh') ref.read(currentSessionProvider.notifier).select(tab?.dshSessionId);
  }

  String newDraft(
    AgentConversationAgent agent, {
    String? displayName,
    String? model,
    ModelSelection? draftModel,
    String? draftPreset,
    String surface = 'chat',
    String? cwd,
    Workspace? workspace,
  }) {
    workspace ??= ref.read(selectedWorkspaceProvider);
    final tab = AgentConversationTab(
      key: uuidV4(),
      agent: agent.id,
      displayName: displayName,
      model: draftModel?.model ?? model ?? agent.model,
      draftModel: draftModel,
      draftPreset: draftPreset,
      unsentAlias: agent.id != 'dsh' && displayName != null,
      theme: agent.theme,
      surface: _surface(surface),
      cwd: cwd ?? workspace?.path,
      workspaceId: cwd == null || cwd == workspace?.path ? workspace?.workspaceId : null,
    );
    _openTab(tab);
    _syncNative();
    return tab.key;
  }

  String open(AgentConversation conversation, {String surface = 'chat'}) {
    // A history row may still be in a tap callback when the account changes.
    if (!ref
        .read(readListCacheProvider)
        .current(conversation, ref.read(readListIdentityProvider), ref.read(agentConversationBackendProvider))) {
      throw const DshClosedException('Conversation history owner changed');
    }
    ref.read(agentConversationTitlesProvider.notifier).observeHostRows([conversation]);
    final existing = state.tabs
        .where(
          (t) =>
              t.conversation?.id == conversation.id ||
              conversation.agent == 'dsh' && t.dshSessionId != null && t.dshSessionId == conversation.nativeId,
        )
        .firstOrNull;
    final key = existing?.key ?? conversation.id;
    final tab = existing ?? AgentConversationTab(key: key, agent: conversation.agent);
    _openTab(tab._copy(row: conversation, surface: _surface(surface)));
    _syncNative();
    return key;
  }

  void _openTab(AgentConversationTab tab) {
    final native = _retiredNativeRevision == ref.read(currentSessionProvider.notifier).selectionRevision
        ? null
        : ref.read(currentSessionProvider);
    _edit((s) {
      if (s.activeKey == null &&
          native != null &&
          native != tab.dshSessionId &&
          !s.tabs.any((t) => t.dshSessionId == native)) {
        s = s._put(_nativeTab(native));
      }
      // A history pick can arrive before the initial preference read completes.
      // Keep the composer's saved text when replaying that pick over storage.
      final saved = tab.conversation == null
          ? null
          : s.tabs.where((t) => t.conversation?.id == tab.conversation!.id).firstOrNull;
      return s._put(
        saved == null
            ? tab
            : tab._copy(displayName: saved.displayName, draft: saved.draft, resumeId: () => saved._resumeRequestId),
        activate: true,
      );
    });
  }

  AgentConversationTab _nativeTab(String sessionId) =>
      AgentConversationTab(key: 'native:$sessionId', agent: 'dsh', dshSessionId: sessionId);

  void activate(String key) {
    if (state._tab(key) == null) return;
    _edit((s) => s._select(key));
    _syncNative();
  }

  void close(String key) {
    final active = state.activeKey == key;
    _pending.remove(key);
    ref.invalidate(draftNewChatModesProvider(key));
    _edit((s) => s._remove(key));
    if (active) _syncNative();
  }

  void _selectNative(String? sessionId) {
    _edit((s) {
      if (sessionId == null || s.tabs.isEmpty) return s._select(null);
      final existing = s.tabs.where((t) => t.dshSessionId == sessionId).firstOrNull;
      return existing == null ? s._put(_nativeTab(sessionId), activate: true) : s._select(existing.key);
    });
  }

  void showNative(String? sessionId) {
    _selectNative(sessionId);
    ref.read(currentSessionProvider.notifier).select(sessionId);
  }

  void _update(String key, AgentConversationTab Function(AgentConversationTab) update) {
    _edit((s) {
      final tab = s._tab(key);
      return tab == null ? s : s._put(update(tab));
    });
  }

  void setDraftWorkspace(String key, Workspace? workspace) =>
      _update(key, (tab) => tab._copy(workspace: (workspaceId: workspace?.workspaceId, cwd: workspace?.path)));

  void setSurface(String key, String surface) => _update(key, (t) => t._copy(surface: _surface(surface)));
  void setDraft(String key, String text) => _update(key, (t) => t._copy(draft: text));
  void setNativeDraftModel(String key, ModelSelection? selection) {
    if (state._tab(key)?.isNativeDraft != true) return;
    _update(key, (t) => t._copy(draftModel: () => selection, model: () => selection?.model));
  }

  void setNativeDraftPreset(String key, String? preset) {
    if (state._tab(key)?.isNativeDraft != true) return;
    _update(key, (t) => t._copy(draftPreset: () => preset));
  }

  void setModel(String key, String? model) {
    final tab = state._tab(key);
    if (_pending.containsKey(key) || tab?.conversation != null || tab?.dshSessionId != null || tab?.model == model) {
      return;
    }
    _update(key, (t) => t._copy(model: () => model, draftModel: () => null));
  }

  Future<AgentConversation> start(String key, {String? prompt, bool newAttempt = false}) =>
      _launch(key, resume: false, prompt: prompt, newAttempt: newAttempt);
  Future<AgentConversation> resume(String key) => _launch(key, resume: true);

  Future<AgentConversation> _launch(String key, {required bool resume, String? prompt, bool newAttempt = false}) async {
    final owner = ref;
    final host = owner.read(activeHostProvider);
    final store = _store;
    final identity = owner.read(readListIdentityProvider);
    final tab = state._tab(key);
    if (tab == null) throw StateError('Unknown conversation tab');
    final row = tab.conversation;
    if (!resume && row != null) return row;
    if (resume && row == null) throw StateError('A draft has no conversation to resume');
    final backend = owner.read(agentConversationBackendProvider) ?? (throw _offline);
    final pending = _pending[key];
    if (pending?.backend == backend) return pending!.result;

    // An ordinary retry replays the same receipt, including across a restart.
    // Only an explicit new attempt abandons that receipt.
    final requestId = resume ? tab._resumeRequestId ?? uuidV4() : (newAttempt ? uuidV4() : tab._createRequestId ?? key);
    if (resume) _update(key, (t) => t._copy(resumeId: () => requestId));
    // A lost create response can still own a live terminal on the host. Only
    // the original display identity may reopen that tab and retry its receipt.
    if (!resume && (newAttempt || tab._unsentAlias)) {
      _update(key, (t) => t._copy(unsentAlias: false, createId: () => newAttempt ? requestId : t._createRequestId));
    }
    final response = resume
        ? backend.resume(row!.id, requestId: requestId, surface: tab.surface)
        : backend.create(
            requestId: requestId,
            agent: tab.agent,
            model: tab.model,
            cwd: tab.cwd,
            workspaceId: tab.workspaceId,
            surface: tab.surface,
            prompt: prompt,
          );
    late final Future<AgentConversation> result;
    result = response
        .then((created) {
          if (!owner.mounted ||
              !identical(_store, store) ||
              identity != owner.read(readListIdentityProvider) ||
              host != owner.read(activeHostProvider) ||
              backend != owner.read(agentConversationBackendProvider) ||
              _pending[key]?.result != result) {
            throw const DshClosedException('Conversation tab or host changed');
          }
          final titles = owner.read(agentConversationTitlesProvider.notifier);
          titles.observeHostRows([created]);
          if (!resume) titles.observePrompt(created.id, created.agent, prompt);
          _update(
            key,
            (t) => t._copy(
              row: created,
              draft: !resume && prompt == t.draft ? '' : t.draft,
              createId: () => null,
              resumeId: () => null,
            ),
          );
          if (state.activeKey == key) _syncNative();
          owner.invalidate(agentConversationHistoryProvider);
          owner.invalidate(agentConversationTranscriptProvider(created.id));
          return created;
        })
        .whenComplete(() {
          if (_pending[key]?.result == result) _pending.remove(key);
        });
    _pending[key] = (backend: backend, result: result);
    return result;
  }
}

final agentWorkbenchProvider = NotifierProvider<AgentWorkbenchController, AgentWorkbenchState>(
  AgentWorkbenchController.new,
);

/// Native-only actions target the conversation on screen. An external tab
/// keeps the last DSH selection alive for when the user switches back.
final visibleNativeSessionProvider = Provider<String?>((ref) {
  final agent = ref.watch(agentWorkbenchProvider.select((state) => state.activeTab?.agent));
  if (agent != null && agent != 'dsh') return null;
  return ref.watch(currentSessionProvider);
});
