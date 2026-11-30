import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'connection_state.dart';
import 'drawer_view_state.dart' show drawerAgentMemberKey, drawerViewProvider;
import 'hosts_state.dart';
import 'new_chat_modes.dart';
import 'read_list_cache.dart';
import 'read_list_epoch.dart';
import 'read_list_identity.dart';
import 'sessions_state.dart'
    show currentSessionProvider, localWorkspaceDir, recentWorkspaceForNewChatProvider, sessionsProvider;
import 'workspaces_state.dart' show selectedWorkspaceProvider, workspacesProvider;

class AgentHistoryQuery {
  const AgentHistoryQuery({
    this.cwd,
    this.scope = 'workspace',
    this.agent,
    this.query,
    this.cursor,
    this.archived = false,
  });

  final String? cwd, agent, query, cursor;
  final String scope;
  final bool archived;

  @override
  bool operator ==(Object other) =>
      other is AgentHistoryQuery &&
      cwd == other.cwd &&
      scope == other.scope &&
      agent == other.agent &&
      query == other.query &&
      cursor == other.cursor &&
      archived == other.archived;

  @override
  int get hashCode => Object.hash(cwd, scope, agent, query, cursor, archived);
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
/// derived from authoritative current-host history, explicit user renames, or
/// first prompt on start. Never persisted to SharedPreferences and never holds
/// control fields.
class AgentConversationTitlesController extends Notifier<Map<String, String>> {
  final _hostConfirmed = <String>{};

  /// Conversation IDs with an explicit user-assigned draft rename still awaiting
  /// host confirmation. Cleared on host confirmation, permanent failure, tab
  /// close, manual rename, or owner/backend rebuild.
  final _pendingExplicit = <String>{};

  @override
  Map<String, String> build() {
    ref.watch(activeHostProvider);
    ref.watch(readListIdentityProvider);
    ref.watch(agentConversationBackendProvider);
    _hostConfirmed.clear();
    _pendingExplicit.clear();
    return const {};
  }

  void observeHostRows(Iterable<AgentConversation> rows) {
    Map<String, String>? next;
    for (final row in rows) {
      if (_pendingExplicit.contains(row.id)) continue;
      final custom = row.customTitle?.trim();
      final title = (custom != null && custom.isNotEmpty)
          ? custom
          : (!isPlaceholderAgentConversationTitle(row.title, row.agent) ? row.title.trim() : null);
      if (title == null) continue;
      _hostConfirmed.add(row.id);
      if ((next ?? state)[row.id] != title) {
        next ??= Map<String, String>.of(state);
        next[row.id] = title;
      }
    }
    if (next != null) state = Map.unmodifiable(next);
  }

  void observePendingTitle(String id, String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return;
    _pendingExplicit.add(id);
    if (state[id] == trimmed) return;
    state = Map.unmodifiable({...state, id: trimmed});
  }

  /// Keeps a user-assigned name after the host refused to apply it. The title
  /// is shown locally without claiming host confirmation, so a real host title
  /// found later still takes precedence.
  void retainLocalTitle(String id, String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return;
    _pendingExplicit.remove(id);
    _hostConfirmed.remove(id);
    if (state[id] == trimmed) return;
    state = Map.unmodifiable({...state, id: trimmed});
  }

  void confirmExplicitTitle(String id, String title, {String? aliasId}) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return;
    _pendingExplicit.remove(id);
    _hostConfirmed.add(id);
    Map<String, String>? next;
    if (state[id] != trimmed) {
      next = Map<String, String>.of(state)..[id] = trimmed;
    }
    if (aliasId != null && aliasId != id) {
      _pendingExplicit.remove(aliasId);
      _hostConfirmed.add(aliasId);
      if ((next ?? state)[aliasId] != trimmed) {
        next ??= Map<String, String>.of(state);
        next[aliasId] = trimmed;
      }
    }
    if (next != null) state = Map.unmodifiable(next);
  }

  void clearPendingTitle(String id) {
    _pendingExplicit.remove(id);
  }

  void forget(String id) {
    _hostConfirmed.remove(id);
    _pendingExplicit.remove(id);
    if (!state.containsKey(id)) return;
    final next = Map<String, String>.of(state)..remove(id);
    state = Map.unmodifiable(next);
  }

  void observePrompt(String id, String agent, String? prompt) {
    if (_hostConfirmed.contains(id) || _pendingExplicit.contains(id)) return;
    final title = agentConversationTitleFromPrompt(prompt, agent);
    if (title == null || state[id] == title) return;
    state = Map.unmodifiable({...state, id: title});
  }
}

final agentConversationTitlesProvider = NotifierProvider<AgentConversationTitlesController, Map<String, String>>(
  AgentConversationTitlesController.new,
);

/// Conversation IDs whose explicit user title the host refused to apply. A
/// surface that shows the conversation reports it once with
/// [AgentTitleRejectionsController.acknowledge] and localizes it there with
/// the existing `shellRenameFailed` copy; state never carries user-facing
/// words. Process-local, never persisted.
class AgentTitleRejectionsController extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    ref.watch(activeHostProvider);
    ref.watch(readListIdentityProvider);
    return const {};
  }

  void report(String id) {
    if (state.contains(id)) return;
    state = Set.unmodifiable({...state, id});
  }

  /// True when [id] was reported and no surface has shown it yet; claiming it
  /// marks it shown. Notifier listeners never call this, so a rebuild does not
  /// consume the notice before a visible surface reads it.
  bool acknowledge(String id) {
    if (!state.contains(id)) return false;
    state = Set.unmodifiable({...state}..remove(id));
    return true;
  }

  void forget(String id) {
    if (!state.contains(id)) return;
    state = Set.unmodifiable({...state}..remove(id));
  }
}

final agentConversationTitleRejectionsProvider = NotifierProvider<AgentTitleRejectionsController, Set<String>>(
  AgentTitleRejectionsController.new,
);

/// Bridge capability advertising external conversation rename, pin, archive,
/// restore, and archived history listing (`GET /dsh-go/v1/capabilities`).
const agentConversationManagementCapability = 'agent-conversation-management';

/// Operations on one connected host. Override [agentConversationBackendProvider] in tests.
class AgentConversationBackend {
  const AgentConversationBackend(this._client);
  final DshClient _client;

  Future<List<AgentConversationAgent>?> catalog() => _client.agentConversationCatalog();

  Future<bool> supportsManagement() async {
    if (!_client.canReachDshGo) return false;
    final caps = await _client.readDshGoBridgeCapabilities();
    return caps?.capabilities.contains(agentConversationManagementCapability) == true;
  }

  Future<AgentConversationPage> history(AgentHistoryQuery query) => _client.agentConversationHistory(
    cwd: query.cwd,
    scope: query.scope,
    agent: query.agent,
    query: query.query,
    cursor: query.cursor,
    archived: query.archived,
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

  Future<AgentConversation> resume(
    String id, {
    required String requestId,
    String surface = 'chat',
    bool restart = false,
  }) => _client.resumeAgentConversation(id, requestId: requestId, surface: surface, restart: restart);

  Future<AgentConversation> update(
    String id, {
    required String requestId,
    String? title,
    bool? pinned,
    bool? archived,
  }) => _client.updateAgentConversation(
    id,
    requestId: requestId,
    title: title,
    pinned: pinned,
    archived: archived,
  );

  Future<String> renameNativeSession(String sessionId, String title) => _client.renameSession(sessionId, title);

  Future<void> delete(String id, {required String requestId}) =>
      _client.deleteAgentConversation(id, requestId: requestId);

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

final agentCliStatusProvider = Provider<Future<AgentCliOperationStatus?> Function(String)?>((ref) {
  ref.watch(verifiedHostPreferenceIdentityProvider);
  ref.watch(readListCredentialEpochProvider);
  final client = ref.watch(_agentConversationClientProvider);
  if (client == null) return null;
  return client.agentCliStatus;
});

const _offline = DshRemoteException('unavailable', 'Not connected to host');

final agentConversationCatalogProvider = FutureProvider.autoDispose<List<AgentConversationAgent>?>((ref) {
  return (ref.watch(agentConversationBackendProvider) ?? (throw _offline)).catalog();
});

/// Whether the connected host advertises `agent-conversation-management`
/// (external rename, pin, archive/restore, and archived history listing).
/// Re-probes on host, identity, backend, and mux generation changes, discarding
/// any previous owner's capability result during reload.
class _ManagementSupport extends AsyncNotifier<bool> {
  @override
  Future<bool> build() async {
    ref.watch(activeHostProvider);
    ref.watch(readListIdentityProvider);
    final backend = ref.watch(agentConversationBackendProvider);
    if (ref.isReload) {
      state = const AsyncData(false);
      state = const AsyncLoading();
    }
    if (backend == null) return false;
    final client = ref.watch(_agentConversationClientProvider);
    if (client != null) {
      final ready = client.mux.generations.listen((_) => ref.invalidateSelf());
      ref.onDispose(() => unawaited(ready.cancel()));
    }
    return backend.supportsManagement();
  }
}

final agentConversationManagementProvider = AsyncNotifierProvider.autoDispose<_ManagementSupport, bool>(
  _ManagementSupport.new,
  retry: (_, _) => null,
);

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
    const empty = AgentConversationPage(conversations: []);
    final source = backend(empty);
    final identity = ref.read(readListIdentityProvider);
    final cache = ref.read(readListCacheProvider);
    var disposed = false;
    ref.onDispose(() => disposed = true);
    if (ref.isReload && ref.exists(agentConversationCatalogProvider)) {
      final catalog = await ref.watch(agentConversationCatalogProvider.future);
      if (disposed || catalog == null) return empty;
    }
    final page = await source.history(query);
    if (disposed) return page;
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

bool _isTransientPendingTitleError(Object error) => switch (error) {
  DshTransportException() || DshCarrierLostException() || DshClosedException() => true,
  DshHttpException(:final statusCode) => statusCode == 401 || statusCode == 408 || statusCode == 429 || statusCode >= 500,
  DshRemoteException(:final code) => const {
    'unavailable',
    'host-unavailable',
    'agent-conversations-unavailable',
    'gateway/internal',
    'session/agent-busy',
    'session/writer-held',
    'dsh-go/http-401',
    'dsh-go/http-500',
    'dsh-go/http-502',
    'dsh-go/http-503',
    'dsh-go/http-504',
  }.contains(code),
  _ => false,
};

AgentConversation _withConversationTitle(AgentConversation row, String title) => AgentConversation(
  id: row.id,
  agent: row.agent,
  title: title,
  customTitle: row.customTitle,
  cwd: row.cwd,
  status: row.status,
  updatedAt: row.updatedAt,
  model: row.model,
  theme: row.theme,
  nativeId: row.nativeId,
  ownerSessionId: row.ownerSessionId,
  terminalId: row.terminalId,
  leadId: row.leadId,
  taskId: row.taskId,
  lastMessage: row.lastMessage,
  canResume: row.canResume,
  pinned: row.pinned,
  archived: row.archived,
);

class AgentConversationTab {
  const AgentConversationTab({
    required this.key,
    required this.agent,
    this.displayName,
    this.pendingTitle,
    this._pendingTitleRequestId,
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

  /// User-assigned launch profile label or draft name, independent of the host conversation title.
  final String? displayName;

  /// Explicit user-assigned draft title (set only via `renameDraft`, never from a
  /// launch profile label) awaiting host confirmation after first send. Cleared on
  /// host confirmation, permanent rejection, explicit rename, or tab close.
  final String? pendingTitle;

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
  final String? _pendingTitleRequestId;
  final String? _createRequestId;
  final String? _resumeRequestId;

  AgentConversationTab _copy({
    String? displayName,
    String? Function()? pendingTitle,
    String? Function()? pendingTitleRequestId,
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
    pendingTitle: pendingTitle == null ? this.pendingTitle : pendingTitle(),
    pendingTitleRequestId: pendingTitleRequestId == null ? _pendingTitleRequestId : pendingTitleRequestId(),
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
    'pendingTitle': ?pendingTitle,
    'pendingTitleRequestId': ?_pendingTitleRequestId,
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
        if (row.pinned) 'pinned': true,
        if (row.archived) 'archived': true,
      },
    'resumeRequestId': ?_resumeRequestId,
    'createRequestId': ?_createRequestId,
  };

  factory AgentConversationTab.fromJson(Map<String, dynamic> map) => AgentConversationTab(
    key: map['key'] as String,
    agent: map['agent'] as String,
    displayName: map['displayName'] as String?,
    pendingTitle: map['pendingTitle'] as String?,
    pendingTitleRequestId: map['pendingTitleRequestId'] as String?,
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
  final _pendingTitleFlushes =
      <String, ({AgentConversationBackend backend, String title, String? requestId, Future<void> task})>{};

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
    _pendingTitleFlushes.clear();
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
    StreamSubscription<Object?>? muxGenerations;
    void watchMux(DshClient? client) {
      unawaited(muxGenerations?.cancel());
      muxGenerations = client?.mux.generations.listen((_) {
        _restorePendingTitlesAndFlush(host: host, identity: identity, store: store);
      });
    }

    watchMux(owner.read(_agentConversationClientProvider));
    owner.listen(_agentConversationClientProvider, (previous, next) {
      if (!identical(previous, next)) watchMux(next);
    });
    owner.listen(agentConversationBackendProvider, (previous, next) {
      if (next != null && next != previous) {
        _restorePendingTitlesAndFlush(host: host, identity: identity, store: store);
      }
    });
    owner.onDispose(() {
      unawaited(muxGenerations?.cancel());
      muxGenerations = null;
    });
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
        _restorePendingTitlesAndFlush(host: host, identity: identity, store: store);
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
        final pendingTitle = tab.pendingTitle?.trim();
        if (pendingTitle != null && pendingTitle.isNotEmpty) {
          owner.read(agentConversationTitlesProvider.notifier).observePendingTitle('dsh:$sessionId', pendingTitle);
          final backend = owner.read(agentConversationBackendProvider);
          if (backend != null) {
            unawaited(_flushPendingTitle(tab.key, host: host, identity: identity, store: store, backend: backend));
          }
        }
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

  static String _normWorkspacePath(String value) =>
      value.trim().replaceAll(r'\', '/').replaceAll(RegExp(r'/+$'), '');

  ({String? cwd, String? workspaceId}) _resolveExternalWorkspace({Workspace? workspace, String? cwd}) {
    final host = ref.read(activeHostProvider);
    final conn = readListConnection(ref.read(activeConnectionProvider), host);
    final registry = ref.read(workspacesProvider).workspaces;
    workspace ??= ref.read(selectedWorkspaceProvider) ?? ref.read(recentWorkspaceForNewChatProvider);
    var resolvedCwd = cwd ?? workspace?.path;
    resolvedCwd ??= host.isLocal ? localWorkspaceDir : conn?.workingDirectory;
    var resolvedWorkspaceId = (cwd == null || cwd == workspace?.path) ? workspace?.workspaceId : null;
    if (resolvedWorkspaceId == null && resolvedCwd != null) {
      final norm = _normWorkspacePath(resolvedCwd);
      if (norm.isNotEmpty) {
        final matched = registry.where((w) => _normWorkspacePath(w.path) == norm).toList(growable: false);
        if (matched.length == 1) {
          resolvedWorkspaceId = matched.single.workspaceId;
        }
      }
    }
    return (cwd: resolvedCwd, workspaceId: resolvedWorkspaceId);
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
    final ({String? cwd, String? workspaceId}) resolved;
    if (agent.id == 'dsh') {
      workspace ??= ref.read(selectedWorkspaceProvider);
      resolved = (
        cwd: cwd ?? workspace?.path,
        workspaceId: cwd == null || cwd == workspace?.path ? workspace?.workspaceId : null,
      );
    } else {
      resolved = _resolveExternalWorkspace(workspace: workspace, cwd: cwd);
    }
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
      cwd: resolved.cwd,
      workspaceId: resolved.workspaceId,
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
            : tab._copy(
                displayName: saved.displayName,
                pendingTitle: () => saved.pendingTitle,
                pendingTitleRequestId: () => saved._pendingTitleRequestId,
                draft: saved.draft,
                resumeId: () => saved._resumeRequestId,
              ),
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
    final tab = state._tab(key);
    final active = state.activeKey == key;
    _pending.remove(key);
    _pendingTitleFlushes.remove(key);
    if (tab != null && tab.pendingTitle != null) {
      final targetId = _pendingTitleTargetId(tab);
      if (targetId != null) {
        ref.read(agentConversationTitlesProvider.notifier).clearPendingTitle(targetId);
      }
    }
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

  /// Assigns an explicit user title to an unsent draft tab (external or native
  /// DSH). Unlike launch profile labels passed to [newDraft], this title is
  /// preserved and sent to the host once first send binds a real conversation.
  void renameDraft(String key, String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return;
    final tab = state._tab(key);
    if (tab == null || tab.conversation != null || tab.dshSessionId != null) return;
    final canRecoverAlias = tab.agent != 'dsh' && tab._createRequestId == null && !_pending.containsKey(key);
    _update(
      key,
      (t) => t.conversation != null || t.dshSessionId != null
          ? t
          : t._copy(
              displayName: trimmed,
              pendingTitle: () => trimmed,
              pendingTitleRequestId: () => null,
              unsentAlias: canRecoverAlias ? true : null,
            ),
    );
  }

  /// Reconciles workbench tabs and title overrides after a native DSH session
  /// rename is confirmed by the host (e.g. from `SessionsController.rename`).
  void onNativeSessionRenamed(String sessionId, String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return;
    final dshId = 'dsh:$sessionId';
    final matchingKeys = <String>[];
    String? aliasId;
    for (final tab in state.tabs) {
      if (tab.agent == 'dsh' &&
          (tab.dshSessionId == sessionId ||
              tab.conversation?.nativeId == sessionId ||
              tab.conversation?.id == dshId)) {
        matchingKeys.add(tab.key);
        if (tab.conversation?.id case final convId? when convId != dshId) {
          aliasId = convId;
        }
      }
    }
    for (final key in matchingKeys) {
      _pendingTitleFlushes.remove(key);
      _update(
        key,
        (t) => t._copy(
          row: t.conversation == null ? null : _withConversationTitle(t.conversation!, trimmed),
          pendingTitle: () => null,
          pendingTitleRequestId: () => null,
        ),
      );
    }
    ref.read(agentConversationTitlesProvider.notifier).confirmExplicitTitle(dshId, trimmed, aliasId: aliasId);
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
  Future<AgentConversation> reload(String key) => _launch(key, resume: true, restart: true);

  Future<void> updateConversation(
    String id, {
    String? title,
    bool? pinned,
    bool? archived,
  }) async {
    final trimmedTitle = title?.trim();
    if (title != null && (trimmedTitle == null || trimmedTitle.isEmpty)) {
      throw ArgumentError.value(title, 'title', 'Conversation title must not be empty');
    }
    if (trimmedTitle == null && pinned == null && archived == null) {
      throw ArgumentError('At least one conversation field must be updated');
    }
    final owner = ref;
    final host = owner.read(activeHostProvider);
    final store = _store;
    final identity = owner.read(readListIdentityProvider);
    final backend = owner.read(agentConversationBackendProvider) ?? (throw _offline);
    final updated = await backend.update(
      id,
      requestId: uuidV4(),
      title: trimmedTitle,
      pinned: pinned,
      archived: archived,
    );
    if (!owner.mounted ||
        !identical(_store, store) ||
        host != owner.read(activeHostProvider) ||
        identity != owner.read(readListIdentityProvider) ||
        backend != owner.read(agentConversationBackendProvider)) {
      return;
    }
    final titles = owner.read(agentConversationTitlesProvider.notifier);
    final aliasId = updated.id != id ? id : null;
    final confirmedCustom = updated.customTitle?.trim();
    if (confirmedCustom != null && confirmedCustom.isNotEmpty) {
      titles.confirmExplicitTitle(updated.id, confirmedCustom, aliasId: aliasId);
    } else if (trimmedTitle != null) {
      final effective = updated.title.trim().isNotEmpty ? updated.title.trim() : trimmedTitle;
      titles.confirmExplicitTitle(updated.id, effective, aliasId: aliasId);
    } else {
      titles.observeHostRows([updated]);
    }
    final matching = state.tabs
        .where((tab) => tab.conversation?.id == id || tab.conversation?.id == updated.id)
        .toList(growable: false);
    if (updated.archived) {
      for (final tab in matching) {
        close(tab.key);
      }
    } else {
      final clearPending = trimmedTitle != null || (confirmedCustom != null && confirmedCustom.isNotEmpty);
      for (final tab in matching) {
        if (clearPending) _pendingTitleFlushes.remove(tab.key);
        _update(
          tab.key,
          (t) => t._copy(
            row: updated,
            pendingTitle: clearPending ? () => null : null,
            pendingTitleRequestId: clearPending ? () => null : null,
          ),
        );
      }
    }
    owner.invalidate(agentConversationHistoryProvider);
  }

  Future<void> deleteConversation(String id) async {
    final owner = ref;
    final host = owner.read(activeHostProvider);
    final store = _store;
    final identity = owner.read(readListIdentityProvider);
    // Folder membership is keyed by the verified account, not the display
    // identity, and must be dropped only on an acknowledged deletion by the
    // same owner that asked for it.
    final prefOwner = owner.read(verifiedHostPreferenceIdentityProvider);
    final backend = owner.read(agentConversationBackendProvider) ?? (throw _offline);
    await backend.delete(id, requestId: uuidV4());
    if (!owner.mounted ||
        !identical(_store, store) ||
        host != owner.read(activeHostProvider) ||
        identity != owner.read(readListIdentityProvider) ||
        prefOwner != owner.read(verifiedHostPreferenceIdentityProvider) ||
        backend != owner.read(agentConversationBackendProvider)) {
      return;
    }
    for (final tab in state.tabs.toList(growable: false)) {
      if (tab.conversation?.id == id) {
        close(tab.key);
      }
    }
    owner.read(agentConversationTitlesProvider.notifier).forget(id);
    owner.read(agentConversationTitleRejectionsProvider.notifier).forget(id);
    if (prefOwner != null) {
      try {
        await owner
            .read(drawerViewProvider.notifier)
            .forgetSessions(
              {drawerAgentMemberKey(prefOwner, id)},
              isCurrent: () =>
                  owner.mounted && prefOwner == owner.read(verifiedHostPreferenceIdentityProvider),
            );
      } catch (_) {
        // A local folder cleanup failure must not mask an acknowledged deletion.
      }
      if (!owner.mounted || prefOwner != owner.read(verifiedHostPreferenceIdentityProvider)) return;
    }
    owner.invalidate(agentConversationHistoryProvider);
    owner.invalidate(agentConversationTranscriptProvider(id));
  }

  String? _pendingTitleTargetId(AgentConversationTab tab) {
    if (tab.agent == 'dsh') {
      final nativeId = tab.dshSessionId ?? tab.conversation?.nativeId;
      return nativeId == null || nativeId.isEmpty ? null : 'dsh:$nativeId';
    }
    return tab.conversation?.id;
  }

  void _restorePendingTitlesAndFlush({
    required HostRef host,
    required ReadListIdentity? identity,
    required _StoredWorkbench store,
  }) {
    if (!ref.mounted ||
        !identical(_store, store) ||
        host != ref.read(activeHostProvider) ||
        identity != ref.read(readListIdentityProvider)) {
      return;
    }
    final backend = ref.read(agentConversationBackendProvider);
    for (final tab in state.tabs.toList(growable: false)) {
      final pendingTitle = tab.pendingTitle?.trim();
      if (pendingTitle == null || pendingTitle.isEmpty) continue;
      final targetId = _pendingTitleTargetId(tab);
      if (targetId == null) continue;
      ref.read(agentConversationTitlesProvider.notifier).observePendingTitle(targetId, pendingTitle);
      if (backend != null) {
        unawaited(_flushPendingTitle(tab.key, host: host, identity: identity, store: store, backend: backend));
      }
    }
  }

  Future<void> _flushPendingTitle(
    String key, {
    required HostRef host,
    required ReadListIdentity? identity,
    required _StoredWorkbench store,
    required AgentConversationBackend backend,
  }) async {
    final owner = ref;
    bool owned() =>
        owner.mounted &&
        identical(_store, store) &&
        host == owner.read(activeHostProvider) &&
        identity == owner.read(readListIdentityProvider) &&
        backend == owner.read(agentConversationBackendProvider);
    if (!owned()) return;
    final tab = state._tab(key);
    final pendingTitle = tab?.pendingTitle?.trim();
    if (tab == null || pendingTitle == null || pendingTitle.isEmpty) return;
    final existing = _pendingTitleFlushes[key];
    if (existing != null &&
        existing.backend == backend &&
        existing.title == pendingTitle &&
        existing.requestId == tab._pendingTitleRequestId) {
      return existing.task;
    }

    final isNative = tab.agent == 'dsh';
    final nativeId = isNative ? (tab.dshSessionId ?? tab.conversation?.nativeId) : null;
    final convId = isNative ? null : tab.conversation?.id;
    if (isNative && (nativeId == null || nativeId.isEmpty)) return;
    if (!isNative && (convId == null || convId.isEmpty)) return;

    var requestId = tab._pendingTitleRequestId;
    if (!isNative && requestId == null) {
      requestId = uuidV4();
      _update(
        key,
        (t) => t.pendingTitle?.trim() == pendingTitle ? t._copy(pendingTitleRequestId: () => requestId) : t,
      );
    }
    final targetId = isNative ? 'dsh:$nativeId' : convId!;
    owner.read(agentConversationTitlesProvider.notifier).observePendingTitle(targetId, pendingTitle);

    late final Future<void> task;
    task = () async {
      try {
        if (isNative) {
          final confirmed = await backend.renameNativeSession(nativeId!, pendingTitle);
          if (!owned()) return;
          final current = state._tab(key);
          if (current == null ||
              (current.dshSessionId != nativeId && current.conversation?.nativeId != nativeId) ||
              current.pendingTitle?.trim() != pendingTitle) {
            return;
          }
          final effectiveTitle = confirmed.trim().isNotEmpty ? confirmed.trim() : pendingTitle;
          _update(
            key,
            (t) => t._copy(
              row: t.conversation == null ? null : _withConversationTitle(t.conversation!, effectiveTitle),
              pendingTitle: () => null,
              pendingTitleRequestId: () => null,
            ),
          );
          owner.read(agentConversationTitlesProvider.notifier).confirmExplicitTitle(
            targetId,
            effectiveTitle,
            aliasId: current.conversation?.id != null && current.conversation!.id != targetId
                ? current.conversation!.id
                : null,
          );
          if (owner.exists(sessionsProvider)) {
            unawaited(owner.read(sessionsProvider.notifier).refresh());
          }
          owner.invalidate(agentConversationHistoryProvider);
        } else {
          final supported = await backend.supportsManagement();
          if (!owned()) return;
          final afterProbe = state._tab(key);
          if (afterProbe == null ||
              afterProbe.conversation?.id != convId ||
              afterProbe.pendingTitle?.trim() != pendingTitle ||
              afterProbe._pendingTitleRequestId != requestId) {
            return;
          }
          if (!supported) {
            // The host cannot rename external conversations. Keep the chosen
            // name on this phone and tell a visible surface, rather than
            // silently falling back to the prompt-derived host title.
            _update(key, (t) => t._copy(pendingTitle: () => null, pendingTitleRequestId: () => null));
            final titles = owner.read(agentConversationTitlesProvider.notifier);
            titles.retainLocalTitle(convId!, pendingTitle);
            owner.read(agentConversationTitleRejectionsProvider.notifier).report(convId);
            return;
          }
          final updated = await backend.update(convId!, requestId: requestId!, title: pendingTitle);
          if (!owned()) return;
          final current = state._tab(key);
          if (current == null ||
              (current.conversation?.id != convId && current.conversation?.id != updated.id) ||
              current.pendingTitle?.trim() != pendingTitle ||
              current._pendingTitleRequestId != requestId) {
            return;
          }
          _update(
            key,
            (t) => t._copy(
              row: updated,
              pendingTitle: () => null,
              pendingTitleRequestId: () => null,
            ),
          );
          final confirmed = updated.customTitle?.trim().isNotEmpty == true
              ? updated.customTitle!.trim()
              : (updated.title.trim().isNotEmpty ? updated.title.trim() : pendingTitle);
          owner.read(agentConversationTitlesProvider.notifier).confirmExplicitTitle(
            updated.id,
            confirmed,
            aliasId: updated.id != convId ? convId : null,
          );
          owner.invalidate(agentConversationHistoryProvider);
        }
      } catch (error) {
        if (!owned()) return;
        if (_isTransientPendingTitleError(error)) return;
        final current = state._tab(key);
        if (current != null &&
            current.pendingTitle?.trim() == pendingTitle &&
            (isNative || current._pendingTitleRequestId == requestId)) {
          // The host refused this title for good. Keep the user's name locally
          // and report the refusal once so a visible surface can say so; the
          // launched conversation itself stays usable either way.
          _update(key, (t) => t._copy(pendingTitle: () => null, pendingTitleRequestId: () => null));
          final titles = owner.read(agentConversationTitlesProvider.notifier);
          titles.retainLocalTitle(targetId, pendingTitle);
          owner.read(agentConversationTitleRejectionsProvider.notifier).report(targetId);
        }
      } finally {
        if (_pendingTitleFlushes[key]?.task == task) {
          _pendingTitleFlushes.remove(key);
        }
      }
    }();
    _pendingTitleFlushes[key] = (
      backend: backend,
      title: pendingTitle,
      requestId: requestId,
      task: task,
    );
    return task;
  }

  Future<AgentConversation> _launch(
    String key, {
    required bool resume,
    bool restart = false,
    String? prompt,
    bool newAttempt = false,
  }) async {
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
    // Only an explicit new attempt or terminal reload abandons that receipt.
    final requestId = restart
        ? uuidV4()
        : (resume ? tab._resumeRequestId ?? uuidV4() : (newAttempt ? uuidV4() : tab._createRequestId ?? key));
    if (resume) _update(key, (t) => t._copy(resumeId: () => requestId));
    // A lost create response can still own a live terminal on the host. Only
    // the original display identity may reopen that tab and retry its receipt.
    if (!resume && (newAttempt || tab._unsentAlias)) {
      _update(key, (t) => t._copy(unsentAlias: false, createId: () => newAttempt ? requestId : t._createRequestId));
    }
    final resolvedLaunchWorkspace = !resume && tab.agent != 'dsh' && (tab.cwd == null || tab.workspaceId == null)
        ? _resolveExternalWorkspace(cwd: tab.cwd)
        : (cwd: tab.cwd, workspaceId: tab.workspaceId);
    final response = resume
        ? backend.resume(row!.id, requestId: requestId, surface: tab.surface, restart: restart)
        : backend.create(
            requestId: requestId,
            agent: tab.agent,
            model: tab.model,
            cwd: resolvedLaunchWorkspace.cwd,
            workspaceId: resolvedLaunchWorkspace.workspaceId ?? tab.workspaceId,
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
          final currentTab = state._tab(key);
          if (currentTab == null) {
            throw const DshClosedException('Conversation tab or host changed');
          }
          final pendingTitle = !resume ? currentTab.pendingTitle?.trim() : null;
          final hasPendingTitle = pendingTitle != null && pendingTitle.isNotEmpty;
          final titles = owner.read(agentConversationTitlesProvider.notifier);
          if (hasPendingTitle) {
            titles.observePendingTitle(created.id, pendingTitle);
          }
          titles.observeHostRows([created]);
          if (!resume) titles.observePrompt(created.id, created.agent, prompt);
          final pendingTitleRequestId = hasPendingTitle && created.agent != 'dsh'
              ? (currentTab._pendingTitleRequestId ?? uuidV4())
              : null;
          _update(
            key,
            (t) => t._copy(
              row: created,
              draft: !resume && prompt == t.draft ? '' : t.draft,
              createId: () => null,
              resumeId: () => null,
              pendingTitleRequestId: hasPendingTitle ? () => pendingTitleRequestId : null,
            ),
          );
          if (state.activeKey == key) _syncNative();
          owner.invalidate(agentConversationHistoryProvider);
          owner.invalidate(agentConversationTranscriptProvider(created.id));
          if (hasPendingTitle) {
            unawaited(_flushPendingTitle(key, host: host, identity: identity, store: store!, backend: backend));
          }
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
