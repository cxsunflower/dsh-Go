// Host- and identity-scoped Activity view and actionable badge count for the
// multi-agent sidebar:
//
// - [agentActivityCountProvider] derives the real count of distinct actionable
//   conversations on the active host (waiting for user input or unread),
//   never double-counting a conversation that is both pending and unread, and
//   never counting background running work that needs no action.
// - [AgentActivityView] lists actionable conversations first (Needs input, then
//   Unread), followed by actually running work as useful context.
// - Opening the Activity view never marks conversations read; tapping a row
//   validates owner fencing, navigates to the conversation, marks it seen
//   through the normal seen controllers, and closes the drawer.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_conversations_state.dart';
import '../../../state/bots_state.dart' show dsBotOwnedSessionsProvider;
import '../../../state/drawer_view_state.dart';
import '../../../state/hosts_state.dart';
import '../../../state/read_list_cache.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/session_attention_state.dart';
import '../../../state/sessions_state.dart';
import '../../../state/workspaces_state.dart';
import '../../agents/agent_conversation_actions.dart';
import '../../agents/collaboration_sheets.dart' show describeCollaborationError;
import '../../agents/provider_theme.dart';
import '../../common/empty_view.dart';
import '../../common/scroll_edge_fade.dart';
import '../../common/status_dot.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../sessions_drawer.dart' show sessionSelectionColor, sessionTitle;
import 'agent_sidebar_widgets.dart';
import 'native_conversation_actions.dart';
import 'session_tile.dart';

enum _ActivityCategory {
  needsInput,
  unread,
  running;

  bool get actionable => this != _ActivityCategory.running;
}

@immutable
class _ActivityItem {
  const _ActivityItem({
    required this.id,
    required this.agent,
    required this.category,
    required this.updatedAt,
    required this.active,
    required this.pending,
    required this.unread,
    required this.running,
    this.nativeSession,
    this.pendingKind,
    this.conversation,
    this.tab,
    this.workspaceLabel,
    this.leadTitle,
  });

  /// Stable conversation identifier on the active host (`sessionId` for native
  /// DSH sessions, `conversation.id` for external agent conversations).
  final String id;
  final String agent;
  final _ActivityCategory category;
  final DateTime updatedAt;
  final bool active;
  final bool pending;
  final bool unread;
  final bool running;
  final SessionSummary? nativeSession;
  final PendingKind? pendingKind;
  final AgentConversation? conversation;
  final AgentConversationTab? tab;
  final String? workspaceLabel;
  final String? leadTitle;

  bool get isNative => nativeSession != null;
  String get surface => tab?.surface ?? 'chat';
}

@immutable
class _AgentActivitySnapshot {
  const _AgentActivitySnapshot({
    required this.host,
    required this.identity,
    required this.backend,
    required this.needsInput,
    required this.unread,
    required this.running,
    required this.knownTitles,
    required this.isOffline,
    required this.isLoading,
    required this.hasError,
    this.error,
    this.readOnlyStatus = ReadListStatus.current,
  });

  final HostRef host;
  final ReadListIdentity? identity;
  final AgentConversationBackend? backend;
  final List<_ActivityItem> needsInput;
  final List<_ActivityItem> unread;
  final List<_ActivityItem> running;
  final Map<String, String> knownTitles;
  final bool isOffline;
  final bool isLoading;
  final bool hasError;
  final Object? error;
  final ReadListStatus readOnlyStatus;

  int get actionableCount => needsInput.length + unread.length;
  int get totalCount => needsInput.length + unread.length + running.length;
  bool get isEmpty => totalCount == 0;
}

const AgentHistoryQuery _allHostActivityQuery = AgentHistoryQuery(scope: 'all');

final _agentActivitySnapshotProvider = Provider<_AgentActivitySnapshot>((ref) {
  final host = ref.watch(activeHostProvider);
  final identity = ref.watch(readListIdentityProvider);
  final connection = ref.watch(readListLiveConnectionProvider);
  final cache = ref.watch(readListCacheProvider);
  ref.watch(readListCacheChangesProvider);

  // Keep per-host native seen baseline active even when mounted standalone.
  ref.watch(drawerSeenProvider);

  final sessionsAsync = ref.watch(sessionsProvider);
  final allSessions = sessionsAsync.value;
  final validNativeSource = allSessions != null && cache.current(allSessions, identity, connection?.client);
  final refreshActivity = cache.refresh(ReadListKind.sessions, identity, allSessions);
  final nativeReadOnly =
      !validNativeSource ||
      sessionsAsync.isLoading ||
      sessionsAsync.hasError ||
      refreshActivity?.pending == true ||
      refreshActivity?.failed == true;

  final registry = ref.watch(workspacesProvider);
  final registryCurrent = cache.current(registry, identity, connection?.client);
  final registryReady = registry.ready && registryCurrent;
  final archivedIds = registryReady ? registry.archivedSessionIds.toSet() : const <String>{};
  final botOwned = ref.watch(dsBotOwnedSessionsProvider);

  final currentNative = ref.watch(currentSessionProvider);
  final pendingNative = nativeReadOnly ? const <String, PendingKind>{} : ref.watch(pendingInteractionsProvider);
  final unreadNative = nativeReadOnly ? const <String>{} : ref.watch(unreadSessionIdsProvider);

  final backend = ref.watch(agentConversationBackendProvider);
  final catalogAsync = ref.watch(agentConversationCatalogProvider);
  final hasAgents = backend != null && catalogAsync.value != null;
  final externalEligible = backend != null && (!catalogAsync.hasValue || catalogAsync.value != null);

  final historyAsync = hasAgents ? ref.watch(agentConversationHistoryProvider(_allHostActivityQuery)) : null;
  final selectedWorkspace = ref.watch(selectedWorkspaceProvider);
  final scopedQuery = selectedWorkspace != null ? currentHostOpenHistoryQuery(selectedWorkspace) : null;
  final scopedHistoryAsync =
      hasAgents && scopedQuery != null && (historyAsync == null || !historyAsync.hasValue)
          ? ref.watch(agentConversationHistoryProvider(scopedQuery))
          : null;

  final historyById = <String, AgentConversation>{};
  for (final row in scopedHistoryAsync?.value?.conversations ?? const <AgentConversation>[]) {
    if (cache.current(row, identity, backend)) {
      historyById[row.id] = row;
    }
  }
  for (final row in historyAsync?.value?.conversations ?? const <AgentConversation>[]) {
    if (cache.current(row, identity, backend)) {
      historyById[row.id] = row;
    }
  }

  final workbench = ref.watch(agentWorkbenchProvider);
  final activeTab = workbench.activeTab;
  final externalActive = activeTab != null && (!isDshAgentId(activeTab.agent) || activeTab.dshSessionId == null);
  final activeExternalId = externalActive ? activeTab.conversation?.id : null;
  final knownTitles = ref.watch(agentConversationTitlesProvider);
  final seenState = ref.watch(agentSidebarSeenProvider);

  // Maintain per-host baseline & unread tracking for external rows without
  // marking non-active unread conversations as seen.
  if (externalEligible) {
    final observedById = <String, AgentConversation>{};
    for (final tab in workbench.tabs) {
      final tabConv = tab.conversation;
      if (tabConv != null && !isDshAgentId(tab.agent) && cache.current(tabConv, identity, backend)) {
        observedById[tabConv.id] = historyById[tabConv.id] ?? tabConv;
      }
    }
    for (final conv in historyById.values) {
      if (!isDshAgentId(conv.agent)) {
        observedById.putIfAbsent(conv.id, () => conv);
      }
    }
    var needsObserve = false;
    for (final row in observedById.values) {
      final id = row.id;
      if (id == activeExternalId) {
        if (seenState.seenAt[id] != row.updatedAt || seenState.unread.contains(id)) {
          needsObserve = true;
          break;
        }
      } else {
        final prev = seenState.seenAt[id];
        if (prev == null || (row.updatedAt.isAfter(prev) && !seenState.unread.contains(id))) {
          needsObserve = true;
          break;
        }
      }
    }
    if (needsObserve) {
      final rowsToObserve = observedById.values.toList(growable: false);
      Future<void>.microtask(() {
        if (ref.mounted &&
            ref.read(activeHostProvider) == host &&
            ref.read(readListIdentityProvider) == identity &&
            ref.read(agentConversationBackendProvider) == backend) {
          ref.read(agentSidebarSeenProvider.notifier).observe(rowsToObserve, activeConversationId: activeExternalId);
        }
      });
    }
  }

  bool isExternalUnread(AgentConversation conv) {
    if (conv.id == activeExternalId) return false;
    if (seenState.unread.contains(conv.id)) return true;
    final prev = seenState.seenAt[conv.id];
    return prev != null && conv.updatedAt.isAfter(prev);
  }

  // Workspace lookup helpers for clean context subtitles.
  final workspaces = registryReady ? registry.workspaces : const <Workspace>[];
  final workspaceById = <String, Workspace>{for (final w in workspaces) w.workspaceId: w};
  final membersByWorkspace = <String, Set<String>>{for (final w in workspaces) w.workspaceId: w.sessionIds.toSet()};
  final workspaceTitlesByPath = <String, String>{
    for (final w in workspaces)
      if (normalizeConversationDir(w.path).isNotEmpty) normalizeConversationDir(w.path): workspaceTitle(w),
  };

  String? workspaceLabelForSession(SessionSummary s) {
    for (final w in workspaces) {
      if (membersByWorkspace[w.workspaceId]!.contains(s.sessionId)) {
        return workspaceTitle(w);
      }
    }
    final cwd = s.cwd;
    if (cwd != null && cwd.trim().isNotEmpty) {
      final norm = normalizeConversationDir(cwd);
      if (norm.isNotEmpty) return workspaceTitlesByPath[norm] ?? norm.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty).lastOrNull;
    }
    return null;
  }

  String? workspaceLabelForExternal({
    String? leadId,
    String? ownerSessionId,
    String? tabWorkspaceId,
    String? cwd,
  }) {
    for (final sid in [leadId, ownerSessionId]) {
      if (sid == null) continue;
      for (final w in workspaces) {
        if (membersByWorkspace[w.workspaceId]!.contains(sid)) {
          return workspaceTitle(w);
        }
      }
    }
    if (tabWorkspaceId != null) {
      final w = workspaceById[tabWorkspaceId];
      if (w != null) return workspaceTitle(w);
    }
    if (cwd != null && cwd.trim().isNotEmpty) {
      final norm = normalizeConversationDir(cwd);
      if (norm.isNotEmpty) {
        return workspaceTitlesByPath[norm] ?? norm.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty).lastOrNull;
      }
    }
    return null;
  }

  final needsInput = <_ActivityItem>[];
  final unread = <_ActivityItem>[];
  final running = <_ActivityItem>[];

  void addCategorized(_ActivityItem item) {
    switch (item.category) {
      case _ActivityCategory.needsInput:
        needsInput.add(item);
      case _ActivityCategory.unread:
        unread.add(item);
      case _ActivityCategory.running:
        running.add(item);
    }
  }

  final nativeSessions = !nativeReadOnly
      ? <SessionSummary>[
          for (final s in allSessions)
            if (!isReservedAgentOwnerSessionId(s.sessionId) &&
                !archivedIds.contains(s.sessionId) &&
                !botOwned.contains(s.sessionId))
              s,
        ]
      : const <SessionSummary>[];

  final nativeById = <String, SessionSummary>{for (final s in nativeSessions) s.sessionId: s};
  final allKnownNativeIds = <String>{
    ...nativeById.keys,
    ...archivedIds,
    ...botOwned,
    if (validNativeSource)
      for (final s in allSessions) s.sessionId,
  };

  // 1. Native DSH sessions on the active host.
  for (final s in nativeSessions) {
    final id = s.sessionId;
    final pendingKind = pendingNative[id];
    final isUnread = unreadNative.contains(id);
    final isRunning = s.running;
    if (pendingKind == null && !isUnread && !isRunning) continue;

    final category = pendingKind != null
        ? _ActivityCategory.needsInput
        : isUnread
        ? _ActivityCategory.unread
        : _ActivityCategory.running;

    addCategorized(
      _ActivityItem(
        id: id,
        agent: 'dsh',
        category: category,
        updatedAt: s.updatedAt,
        active: !externalActive && id == currentNative,
        pending: pendingKind != null,
        unread: isUnread,
        running: isRunning,
        nativeSession: s,
        pendingKind: pendingKind,
        workspaceLabel: workspaceLabelForSession(s),
      ),
    );
  }

  bool representsNativeOrReservedDsh(AgentConversation? conv) {
    if (conv == null || !isDshAgentId(conv.agent)) return false;
    if (isReservedAgentOwnerSessionId(conv.id)) return true;
    final nativeId = conv.nativeId;
    if (nativeId != null && (isReservedAgentOwnerSessionId(nativeId) || allKnownNativeIds.contains(nativeId))) {
      return true;
    }
    final ownerId = conv.ownerSessionId;
    if (ownerId != null && (isReservedAgentOwnerSessionId(ownerId) || allKnownNativeIds.contains(ownerId))) {
      return true;
    }
    return allKnownNativeIds.contains(conv.id);
  }

  // 2. External agent conversations (workbench tabs + host history rows,
  //    deduplicated by conversation.id, preferring authoritative host rows).
  if (externalEligible) {
    final seenConvIds = <String>{};

    for (final tab in workbench.tabs) {
      final tabConv = tab.conversation;
      if (tabConv == null) continue; // Unsent drafts are not activity/running work.
      if ((isDshAgentId(tab.agent) && tab.dshSessionId != null) || !cache.current(tabConv, identity, backend)) {
        continue;
      }
      final hostRow = historyById[tabConv.id];
      final conv = hostRow ?? tabConv;
      if (conv.archived || representsNativeOrReservedDsh(conv)) {
        seenConvIds.add(conv.id);
        continue;
      }
      if (!seenConvIds.add(conv.id)) continue;

      final isPending = isAgentConversationPending(conv.status);
      final isRunning = isAgentConversationRunning(conv.status);
      final isActive = externalActive && (workbench.activeKey == tab.key || activeExternalId == conv.id);
      final isUnread = !isActive && isExternalUnread(conv);
      if (!isPending && !isUnread && !isRunning) continue;

      final category = isPending
          ? _ActivityCategory.needsInput
          : isUnread
          ? _ActivityCategory.unread
          : _ActivityCategory.running;
      final leadSession = conv.leadId != null ? nativeById[conv.leadId!] : null;

      addCategorized(
        _ActivityItem(
          id: conv.id,
          agent: conv.agent,
          category: category,
          updatedAt: conv.updatedAt,
          active: isActive,
          pending: isPending,
          unread: isUnread,
          running: isRunning,
          conversation: conv,
          tab: tab,
          workspaceLabel: workspaceLabelForExternal(
            leadId: conv.leadId,
            ownerSessionId: conv.ownerSessionId,
            tabWorkspaceId: tab.workspaceId,
            cwd: tab.cwd ?? conv.cwd,
          ),
          leadTitle: leadSession != null ? sessionTitle(leadSession) : null,
        ),
      );
    }

    for (final conv in historyById.values) {
      if (conv.archived || !seenConvIds.add(conv.id) || representsNativeOrReservedDsh(conv)) continue;
      final isPending = isAgentConversationPending(conv.status);
      final isRunning = isAgentConversationRunning(conv.status);
      final isActive = externalActive && activeExternalId == conv.id;
      final isUnread = !isActive && isExternalUnread(conv);
      if (!isPending && !isUnread && !isRunning) continue;

      final category = isPending
          ? _ActivityCategory.needsInput
          : isUnread
          ? _ActivityCategory.unread
          : _ActivityCategory.running;
      final leadSession = conv.leadId != null ? nativeById[conv.leadId!] : null;

      addCategorized(
        _ActivityItem(
          id: conv.id,
          agent: conv.agent,
          category: category,
          updatedAt: conv.updatedAt,
          active: isActive,
          pending: isPending,
          unread: isUnread,
          running: isRunning,
          conversation: conv,
          workspaceLabel: workspaceLabelForExternal(
            leadId: conv.leadId,
            ownerSessionId: conv.ownerSessionId,
            cwd: conv.cwd,
          ),
          leadTitle: leadSession != null ? sessionTitle(leadSession) : null,
        ),
      );
    }
  }

  int compareActivity(_ActivityItem a, _ActivityItem b) {
    if (a.category == _ActivityCategory.needsInput && b.category == _ActivityCategory.needsInput) {
      final aKind = a.pendingKind?.index ?? 99;
      final bKind = b.pendingKind?.index ?? 99;
      if (aKind != bKind) return aKind.compareTo(bKind);
    }
    final byTime = b.updatedAt.compareTo(a.updatedAt);
    if (byTime != 0) return byTime;
    return a.id.compareTo(b.id);
  }

  needsInput.sort(compareActivity);
  unread.sort(compareActivity);
  running.sort(compareActivity);

  final scope = ref.watch(drawerScopeProvider);
  final isOffline =
      connection == null &&
      backend == null &&
      (!validNativeSource || scope?.status == ReadListStatus.offline);
  final hasError =
      (sessionsAsync.hasError && !validNativeSource) ||
      (hasAgents && historyAsync?.hasError == true && historyById.isEmpty);
  final error = sessionsAsync.error ?? historyAsync?.error;
  final isLoading =
      !isOffline &&
      !hasError &&
      ((sessionsAsync.isLoading && !validNativeSource) ||
          (hasAgents && historyAsync?.isLoading == true && historyById.isEmpty && !validNativeSource));
  final readOnlyStatus = scope?.readOnly == true ? scope!.status : ReadListStatus.current;

  return _AgentActivitySnapshot(
    host: host,
    identity: identity,
    backend: backend,
    needsInput: List.unmodifiable(needsInput),
    unread: List.unmodifiable(unread),
    running: List.unmodifiable(running),
    knownTitles: knownTitles,
    isOffline: isOffline,
    isLoading: isLoading,
    hasError: hasError,
    error: error,
    readOnlyStatus: readOnlyStatus,
  );
});

/// Real badge count of distinct actionable conversations on the active host
/// (waiting for user input or unread). Never double-counts a conversation that
/// both needs input and has unread updates, and excludes background running
/// work that requires no user action.
final agentActivityCountProvider = Provider<int>((ref) {
  return ref.watch(_agentActivitySnapshotProvider.select((s) => s.actionableCount));
});

/// Sidebar Activity view: lists actionable conversations (Needs input, then
/// Unread) followed by actually running conversations as useful context.
///
/// Opening this view does not mark conversations read; selecting a conversation
/// navigates to it and marks it seen through the normal seen controllers.
class AgentActivityView extends ConsumerWidget {
  const AgentActivityView({
    super.key,
    required this.onClose,
    this.now,
    this.horizontalPadding = 10,
    this.bottomPadding = 16,
  });

  final VoidCallback onClose;

  /// Optional clock override for relative timestamps in tests.
  final DateTime? now;
  final double horizontalPadding;
  final double bottomPadding;

  static const viewKey = ValueKey<String>('agent-activity-view');
  static const listKey = ValueKey<String>('agent-activity-list');
  static const needsInputSectionKey = ValueKey<String>('agent-activity-section-needs-input');
  static const unreadSectionKey = ValueKey<String>('agent-activity-section-unread');
  static const runningSectionKey = ValueKey<String>('agent-activity-section-running');
  static const emptyKey = ValueKey<String>('agent-activity-empty');
  static const offlineKey = ValueKey<String>('agent-activity-offline');
  static const errorKey = ValueKey<String>('agent-activity-error');
  static Key rowKey(String id) => ValueKey<String>('agent-activity-row-$id');

  void _openItem(BuildContext context, WidgetRef ref, _ActivityItem item, _AgentActivitySnapshot snapshot) {
    if (ref.read(activeHostProvider) != snapshot.host ||
        ref.read(readListIdentityProvider) != snapshot.identity) {
      return;
    }

    if (item.isNative) {
      final session = item.nativeSession!;
      final sessions = ref.read(sessionsProvider).value;
      final connection = ref.read(readListLiveConnectionProvider);
      final cache = ref.read(readListCacheProvider);
      if (sessions == null ||
          !cache.current(sessions, snapshot.identity, connection?.client) ||
          !sessions.any((s) => s.sessionId == session.sessionId)) {
        return;
      }
      ref.read(drawerSeenProvider.notifier).markSeen(session.sessionId);
      ref.read(agentWorkbenchProvider.notifier).showNative(session.sessionId);
      onClose();
      return;
    }

    final conv = item.conversation;
    if (conv == null) return;
    final backend = ref.read(agentConversationBackendProvider);
    final cache = ref.read(readListCacheProvider);
    if (!identical(backend, snapshot.backend) || !cache.current(conv, snapshot.identity, backend)) {
      return;
    }

    final workbench = ref.read(agentWorkbenchProvider.notifier);
    if (item.tab case final tab?) {
      if (isDshAgentId(tab.agent) && tab.dshSessionId == null) {
        ref.read(currentSessionProvider.notifier).select(null);
      }
      workbench.activate(tab.key);
    } else {
      try {
        workbench.open(conv);
      } catch (error) {
        if (!context.mounted ||
            ref.read(activeHostProvider) != snapshot.host ||
            ref.read(readListIdentityProvider) != snapshot.identity) {
          return;
        }
        final detail = describeCollaborationError(error);
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(context.l10n.agentSidebarHistoryResumeFailed(detail.isEmpty ? error.toString() : detail)),
              persist: false,
            ),
          );
        return;
      }
    }
    ref.read(agentSidebarSeenProvider.notifier).markSeen(conv.id, conv.updatedAt);
    onClose();
  }

  String _itemTitle(_ActivityItem item, Map<String, String> knownTitles, L10n l10n) {
    if (item.isNative) {
      return sessionTitle(item.nativeSession!);
    }
    final conv = item.conversation!;
    final custom = conv.customTitle?.trim();
    if (custom != null && custom.isNotEmpty) {
      return agentConversationDisplayTitle(
        agent: item.agent,
        conversation: conv,
        displayName: item.tab?.displayName,
        l10n: l10n,
      );
    }
    final tabCustom = item.tab?.conversation?.customTitle?.trim();
    if (tabCustom != null && tabCustom.isNotEmpty) return tabCustom;
    final known = knownTitles[conv.id]?.trim();
    if (known != null && known.isNotEmpty && known != conv.title.trim()) {
      return known;
    }
    return agentConversationDisplayTitle(
      agent: item.agent,
      conversation: conv,
      titleOverride: known,
      displayName: item.tab?.displayName,
      l10n: l10n,
    );
  }

  Future<void> _showItemActions(
    BuildContext context,
    WidgetRef ref,
    _ActivityItem item,
    _AgentActivitySnapshot snapshot,
    String title,
  ) async {
    if (ref.read(activeHostProvider) != snapshot.host ||
        ref.read(readListIdentityProvider) != snapshot.identity) {
      return;
    }
    final owner = NativeActionsOwner(
      host: snapshot.host,
      identity: snapshot.identity,
      client: ref.read(readListLiveConnectionProvider)?.client,
    );

    if (item.isNative) {
      if (snapshot.readOnlyStatus != ReadListStatus.current) return;
      final session = item.nativeSession!;
      final sessions = ref.read(sessionsProvider).value;
      final connection = ref.read(readListLiveConnectionProvider);
      final cache = ref.read(readListCacheProvider);
      if (sessions == null || !cache.current(sessions, snapshot.identity, connection?.client)) {
        return;
      }
      final live = sessions.where((s) => s.sessionId == session.sessionId).firstOrNull;
      if (live == null) return;
      await showNativeConversationActions(context, ref, live, allSessions: true, owner: owner);
      return;
    }

    final conv = item.conversation;
    if (conv == null) return;
    final backend = ref.read(agentConversationBackendProvider);
    final cache = ref.read(readListCacheProvider);
    if (!identical(backend, snapshot.backend) || !cache.current(conv, snapshot.identity, backend)) {
      return;
    }
    if (isDshAgentId(conv.agent) && item.tab == null) {
      // DSH rows in Activity are the native sessions above unless the external
      // history happens to carry one whose inventory row the snapshot skipped
      // (archived, reserved owner, read-only). The external sheet would show a
      // title and no actions for those; resolve the native row or explain it.
      await showDshConversationActions(
        context,
        ref,
        title: title,
        conversationId: conv.id,
        candidateNativeIds: [conv.nativeId, conv.ownerSessionId],
        owner: owner,
      );
      return;
    }
    await showAgentConversationActions(
      context,
      ref,
      title: title,
      conversation: conv,
      tab: item.tab,
      onCloseDrawer: onClose,
    );
  }

  void _retry(WidgetRef ref) {
    unawaited(ref.read(sessionsProvider.notifier).refresh());
    ref.invalidate(agentConversationCatalogProvider);
    ref.invalidate(agentConversationHistoryProvider(_allHostActivityQuery));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final snapshot = ref.watch(_agentActivitySnapshotProvider);
    final clock = now ?? ref.watch(drawerClockProvider)();

    if (snapshot.isEmpty) {
      if (snapshot.isLoading) {
        return const Center(
          key: viewKey,
          child: Padding(
            padding: EdgeInsets.all(24),
            child: SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2)),
          ),
        );
      }
      if (snapshot.isOffline || snapshot.readOnlyStatus == ReadListStatus.offline) {
        return _ActivityCentered(
          key: viewKey,
          horizontalPadding: horizontalPadding,
          bottomPadding: bottomPadding,
          child: EmptyView(
            key: offlineKey,
            compact: true,
            icon: AppIcons.offline,
            title: l10n.agentActivityOfflineTitle,
            message: l10n.agentActivityOfflineBody,
          ),
        );
      }
      if (snapshot.hasError || snapshot.readOnlyStatus == ReadListStatus.failed) {
        final detail = snapshot.error != null ? describeCollaborationError(snapshot.error) : '';
        return _ActivityCentered(
          key: viewKey,
          horizontalPadding: horizontalPadding,
          bottomPadding: bottomPadding,
          child: EmptyView(
            key: errorKey,
            compact: true,
            icon: AppIcons.offline,
            title: l10n.agentActivityLoadFailed,
            message: detail.isEmpty ? null : detail,
            actionLabel: l10n.commonRetry,
            onAction: () => _retry(ref),
          ),
        );
      }
      return _ActivityCentered(
        key: viewKey,
        horizontalPadding: horizontalPadding,
        bottomPadding: bottomPadding,
        child: EmptyView(
          key: emptyKey,
          compact: true,
          icon: AppIcons.allRead,
          title: l10n.agentActivityEmptyTitle,
          message: l10n.agentActivityEmptyBody,
        ),
      );
    }

    final rows = <({Key key, WidgetBuilder builder})>[];
    void add(Key key, WidgetBuilder builder) => rows.add((key: key, builder: builder));

    void addSection(Key sectionKey, String label, List<_ActivityItem> items) {
      if (items.isEmpty) return;
      add(
        sectionKey,
        (_) => _ActivitySectionHeader(
          key: sectionKey,
          title: label,
          count: items.length,
        ),
      );
      for (final item in items) {
        final key = rowKey(item.id);
        final title = _itemTitle(item, snapshot.knownTitles, l10n);
        add(
          key,
          (_) => _ActivityRowTile(
            key: key,
            item: item,
            title: title,
            now: clock,
            onTap: () => _openItem(context, ref, item, snapshot),
            onLongPress: item.isNative && snapshot.readOnlyStatus != ReadListStatus.current
                ? null
                : () => unawaited(_showItemActions(context, ref, item, snapshot, title)),
          ),
        );
      }
    }

    addSection(needsInputSectionKey, l10n.agentActivitySectionNeedsInput, snapshot.needsInput);
    addSection(unreadSectionKey, l10n.agentActivitySectionUnread, snapshot.unread);
    addSection(runningSectionKey, l10n.agentActivitySectionRunning, snapshot.running);

    final indices = {for (var i = 0; i < rows.length; i++) rows[i].key: i};
    return KeyedSubtree(
      key: viewKey,
      child: ScrollEdgeFade(
        child: ListView.builder(
          key: listKey,
          physics: AppMotion.scrollPhysics(context),
          padding: EdgeInsets.fromLTRB(horizontalPadding, 4, horizontalPadding, bottomPadding),
          itemCount: rows.length,
          itemBuilder: (context, index) => rows[index].builder(context),
          findChildIndexCallback: (key) => indices[key],
        ),
      ),
    );
  }
}

class _ActivityCentered extends StatelessWidget {
  const _ActivityCentered({
    super.key,
    required this.horizontalPadding,
    required this.bottomPadding,
    required this.child,
  });

  final double horizontalPadding;
  final double bottomPadding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ScrollEdgeFade(
      child: Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(horizontalPadding + 10, 20, horizontalPadding + 10, bottomPadding + 4),
          child: child,
        ),
      ),
    );
  }
}

class _ActivitySectionHeader extends StatelessWidget {
  const _ActivitySectionHeader({
    super.key,
    required this.title,
    required this.count,
  });

  final String title;
  final int count;

  @override
  Widget build(BuildContext context) {
    final colors = DshColors.of(context);
    final style = AppType.eyebrow(color: colors.textTertiary);
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 14, 10, 6),
      child: Semantics(
        header: true,
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '$count',
              style: AppType.tabular(style),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActivityRowTile extends StatelessWidget {
  const _ActivityRowTile({
    super.key,
    required this.item,
    required this.title,
    required this.now,
    required this.onTap,
    this.onLongPress,
  });

  final _ActivityItem item;
  final String title;
  final DateTime now;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final shape = Squircle.border(AppShape.md);

    final String statusLabel;
    final Widget marker;
    switch (item.category) {
      case _ActivityCategory.needsInput:
        statusLabel = item.pendingKind?.label ?? agentConversationStatusLabel(item.conversation?.status ?? 'waiting', l10n);
        marker = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (item.unread) ...[
              Container(
                key: const ValueKey('unread-dot'),
                width: SessionTile.dot,
                height: SessionTile.dot,
                decoration: BoxDecoration(color: scheme.onSurfaceVariant, shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
            ],
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 112),
              child: Text(
                statusLabel,
                key: const ValueKey('pending'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(color: colors.warning, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        );
      case _ActivityCategory.unread:
        final rawStatus = item.conversation?.status;
        final secondaryStatus = item.running
            ? l10n.agentSidebarStatusRunning
            : (rawStatus != null && !isAgentConversationPending(rawStatus) && rawStatus.trim().isNotEmpty
                  ? agentConversationStatusLabel(rawStatus, l10n)
                  : null);
        statusLabel = secondaryStatus != null && secondaryStatus != l10n.agentSidebarStatusIdle
            ? '${l10n.agentSidebarUnread} · $secondaryStatus'
            : l10n.agentSidebarUnread;
        marker = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (item.running) ...[
              const StatusDot(key: ValueKey('running'), tone: StatusTone.busy, size: SessionTile.dot),
              const SizedBox(width: 6),
            ],
            Container(
              key: const ValueKey('unread'),
              width: SessionTile.dot,
              height: SessionTile.dot,
              decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle),
            ),
          ],
        );
      case _ActivityCategory.running:
        statusLabel = item.isNative
            ? l10n.commonRunning
            : agentConversationStatusLabel(item.conversation?.status ?? 'running', l10n);
        marker = const StatusDot(key: ValueKey('running'), tone: StatusTone.busy, size: SessionTile.dot);
    }

    final timeLabel = formatConversationTime(item.updatedAt, now, l10n);
    final subtitleParts = <String>[
      if (!item.isNative) agentDisplayName(item.agent, l10n),
      if (item.workspaceLabel != null && item.workspaceLabel!.isNotEmpty) item.workspaceLabel!,
      if (item.leadTitle != null && item.leadTitle!.isNotEmpty) l10n.agentActivityParentLead(item.leadTitle!),
      timeLabel,
    ];
    final subtitle = subtitleParts.join(' · ');

    final semanticsLabel = <String>[
      agentDisplayName(item.agent, l10n),
      title,
      statusLabel,
      if (item.category == _ActivityCategory.needsInput && item.unread) l10n.agentSidebarUnread,
      if (item.workspaceLabel != null && item.workspaceLabel!.isNotEmpty) item.workspaceLabel!,
      if (item.leadTitle != null && item.leadTitle!.isNotEmpty) l10n.agentActivityParentLead(item.leadTitle!),
      timeLabel,
    ].join(l10n.shellSemanticsSeparator);

    return Semantics(
      selected: item.active,
      button: true,
      enabled: true,
      label: semanticsLabel,
      onTap: onTap,
      onLongPress: onLongPress,
      excludeSemantics: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          customBorder: shape,
          child: Ink(
            decoration: ShapeDecoration(
              color: item.active ? sessionSelectionColor(context) : Colors.transparent,
              shape: shape,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                child: Row(
                  children: [
                    AgentProviderMark(agentId: item.agent, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyLarge?.copyWith(
                              fontSize: 15,
                              height: 1.35,
                              color: scheme.onSurface,
                              fontWeight: item.active ? FontWeight.w600 : FontWeight.w400,
                            ),
                          ),
                          if (subtitle.isNotEmpty)
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppType.tabular(
                                theme.textTheme.bodySmall!.copyWith(
                                  fontSize: 12,
                                  height: 1.25,
                                  color: colors.textTertiary,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (item.surface == 'cli') ...[
                      const SizedBox(width: 6),
                      const AgentSurfaceBadge(surface: 'cli'),
                    ],
                    const SizedBox(width: 8),
                    marker,
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
