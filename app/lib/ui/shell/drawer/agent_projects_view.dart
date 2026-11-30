// Project tree of the active host for the mixed-agent drawer: one collapsible
// row per host Workspace (registry order, stable workspaceId), and under it
// the conversations the host says belong there — DSH native sessions by exact
// `Workspace.sessionIds` membership, external agent conversations and drafts
// by the membership of their Lead/owner session, their tab's workspaceId, or
// an exactly equal normalized cwd. Child tasks nest under their Lead.
// Conversations that match no workspace stay reachable under "Not in a
// workspace". No branch level: the host reports no branch metadata, and a
// guessed repository/branch hierarchy would be wrong more often than right.
//
// Rendering only reads: the session list, the workspace registry, the
// workbench tabs and the first agent-history page(s). Opening a row reuses the
// drawer's navigation (native → showNative, tab → activate, history row →
// open without resume); nothing here resumes or starts an agent.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_conversations_state.dart';
import '../../../state/bots_state.dart' show dsBotOwnedSessionsProvider;
import '../../../state/draft_store.dart';
import '../../../state/drawer_view_state.dart' show drawerClockProvider, isReservedAgentOwnerSessionId;
import '../../../state/hosts_state.dart';
import '../../../state/read_list_cache.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/session_attention_state.dart';
import '../../../state/session_deletion_state.dart';
import '../../../state/sessions_state.dart';
import '../../../state/workspaces_state.dart';
import '../../agents/agent_conversation_actions.dart';
import '../../agents/collaboration_sheets.dart' show describeCollaborationError;
import '../../agents/provider_theme.dart';
import '../../common/app_dialog.dart';
import '../../common/empty_view.dart';
import '../../common/status_dot.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../../workspace/workspace_actions.dart' show showWorkspaceActions;
import '../sessions_drawer.dart' show sessionSelectionColor, sessionTitle;
import 'agent_sidebar_widgets.dart';
import 'native_conversation_actions.dart';
import 'session_deletion.dart';
import 'session_tile.dart';

/// Which project groups the user opened or closed, by group id. Rebuilt (and
/// so forgotten) whenever the active host or its verified identity changes,
/// so one host's choices never apply to another host's same-named folder.
class _ProjectExpansionController extends Notifier<Map<String, bool>> {
  @override
  Map<String, bool> build() {
    ref.watch(activeHostProvider);
    ref.watch(readListIdentityProvider);
    return const {};
  }

  void set(String groupId, bool expanded) {
    if (state[groupId] == expanded) return;
    state = {...state, groupId: expanded};
  }
}

final _projectExpansionProvider = NotifierProvider<_ProjectExpansionController, Map<String, bool>>(
  _ProjectExpansionController.new,
);

const _unassignedGroupId = 'unassigned';
String _workspaceGroupId(String workspaceId) => 'ws:$workspaceId';

@immutable
class _ProjectRow {
  const _ProjectRow({
    required this.key,
    required this.agent,
    required this.title,
    required this.statusLabel,
    required this.current,
    this.subtitle,
    this.updatedAt,
    this.running = false,
    this.pending = false,
    this.unread = false,
    this.failed = false,
    this.isDraft = false,
    this.surface = 'chat',
    this.nativeSessionId,
    this.nativeSession,
    this.tab,
    this.conversation,
    this.leadId,
  });

  /// Stable within a host: `native:<sessionId>`, `tab:<key>` or `conv:<id>`.
  final String key;
  final String agent;
  final String title;
  final String? subtitle;
  final String? statusLabel;
  final DateTime? updatedAt;
  final bool current, running, pending, unread, failed, isDraft;
  final String surface;
  final String? nativeSessionId;
  final SessionSummary? nativeSession;
  final AgentConversationTab? tab;
  final AgentConversation? conversation;
  final String? leadId;
}

class _ProjectGroup {
  _ProjectGroup(this.id, this.workspace);

  final String id;

  /// Null for the unassigned group (and the no-registry fallback).
  final Workspace? workspace;
  final List<_ProjectRow> rows = [];
  final Map<String, List<_ProjectRow>> children = {};

  Iterable<_ProjectRow> get _all => rows.followedBy(children.values.expand((c) => c));
  bool get containsCurrent => _all.any((r) => r.current);
  bool get running => _all.any((r) => r.running);
  bool get pending => _all.any((r) => r.pending);
  DateTime? get latest {
    DateTime? latest;
    for (final r in _all) {
      final at = r.updatedAt;
      if (at != null && (latest == null || at.isAfter(latest))) latest = at;
    }
    return latest;
  }

  bool get isEmpty => rows.isEmpty;
}

class AgentProjectsView extends ConsumerStatefulWidget {
  const AgentProjectsView({super.key, required this.onClose});

  final VoidCallback onClose;

  static const listKey = ValueKey<String>('agent-projects-list');
  static const unassignedHeaderKey = ValueKey<String>('agent-projects-unassigned');
  static const loadMoreKey = ValueKey<String>('agent-projects-load-more');
  static const historyErrorKey = ValueKey<String>('agent-projects-history-error');
  static Key workspaceHeaderKey(String workspaceId) => ValueKey<String>('agent-projects-ws-$workspaceId');
  static Key rowKey(String groupId, String rowKey) => ValueKey<String>('agent-projects-row-$groupId-$rowKey');
  static Key deleteButtonKey(String groupId, String rowKey) =>
      ValueKey<String>('agent-projects-delete-$groupId-$rowKey');

  @override
  ConsumerState<AgentProjectsView> createState() => _AgentProjectsViewState();
}

class _AgentProjectsViewState extends ConsumerState<AgentProjectsView> {
  HostRef? _lastHost;
  ReadListIdentity? _lastIdentity;

  /// Server-returned history cursors fetched so far (`null` = first page).
  List<String?> _cursors = <String?>[null];

  void _syncOwner(HostRef host, ReadListIdentity? identity) {
    if (_lastHost == host && _lastIdentity == identity) return;
    _lastHost = host;
    _lastIdentity = identity;
    _cursors = <String?>[null];
  }

  void _showOpenFailed(Object error) {
    final detail = describeCollaborationError(error);
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(context.l10n.agentSidebarHistoryResumeFailed(detail.isEmpty ? error.toString() : detail)),
          persist: false,
        ),
      );
  }

  void _open(_ProjectRow row, HostRef host, ReadListIdentity? identity) {
    if (ref.read(activeHostProvider) != host || ref.read(readListIdentityProvider) != identity) return;
    final workbench = ref.read(agentWorkbenchProvider.notifier);
    if (row.nativeSessionId case final id?) {
      workbench.showNative(id);
    } else if (row.tab case final tab?) {
      if (isDshAgentId(tab.agent) && tab.dshSessionId == null) {
        ref.read(currentSessionProvider.notifier).select(null);
      }
      workbench.activate(tab.key);
    } else if (row.conversation case final conv?) {
      // Historic browse: opens the transcript tab; resuming stays explicit.
      try {
        workbench.open(conv);
      } catch (error) {
        if (mounted) _showOpenFailed(error);
        return;
      }
    }
    if (row.conversation case final conv?) {
      ref.read(agentSidebarSeenProvider.notifier).markSeen(conv.id, conv.updatedAt);
    }
    widget.onClose();
  }

  Future<void> _deleteRow(_ProjectRow row, HostRef host, ReadListIdentity? identity) async {
    if (ref.read(activeHostProvider) != host || ref.read(readListIdentityProvider) != identity) return;
    if (row.nativeSessionId case final id?) {
      final owner = captureSessionDeletionOwner(ref);
      if (owner == null) return;
      try {
        await deleteSessionsFlow(context, ref, [id], owner: owner, allSessions: true);
      } finally {
        owner.close();
      }
      return;
    }
    if (row.isDraft && row.tab != null && row.conversation == null) {
      ref.read(agentWorkbenchProvider.notifier).close(row.tab!.key);
      return;
    }
    final conv = row.conversation;
    if (conv == null) return;
    if (isDshAgentId(conv.agent)) {
      final nativeId = conv.nativeId ?? conv.ownerSessionId ?? conv.id;
      final owner = captureSessionDeletionOwner(ref);
      if (owner == null) return;
      try {
        await deleteSessionsFlow(context, ref, [nativeId], owner: owner, allSessions: true);
      } finally {
        owner.close();
      }
      return;
    }
    final l10n = context.l10n;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        key: const ValueKey('agent-projects-delete-confirmation'),
        title: Text(l10n.agentSidebarDeleteConfirmTitle(row.title)),
        content: Text(l10n.agentSidebarDeleteConfirmBody),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
          FilledButton(
            key: const ValueKey('agent-projects-delete-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(dialog).danger,
              foregroundColor: DshColors.of(dialog).onDanger,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(l10n.commonDelete),
          ),
        ],
      ),
    );
    if (confirmed != true ||
        !mounted ||
        ref.read(activeHostProvider) != host ||
        ref.read(readListIdentityProvider) != identity) {
      return;
    }
    try {
      await ref.read(agentWorkbenchProvider.notifier).deleteConversation(conv.id);
    } catch (error) {
      if (!mounted) return;
      final detail = describeCollaborationError(error);
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(context.l10n.agentSidebarDeleteFailed(detail.isEmpty ? error.toString() : detail)),
            persist: false,
          ),
        );
    }
  }

  Future<void> _showRowActions(_ProjectRow row, HostRef host, ReadListIdentity? identity, NativeActionsOwner owner) async {
    if (ref.read(activeHostProvider) != host || ref.read(readListIdentityProvider) != identity) return;
    if (row.nativeSession case final session?) {
      if (!isNativeSessionActionTargetCurrent(ref, session, owner: owner)) return;
      await showNativeConversationActions(context, ref, session, allSessions: true, owner: owner);
      return;
    }
    if (row.conversation == null && row.tab == null) return;
    final conv = row.conversation;
    // Only a *tab-less* DSH history row is the empty-sheet case: with an open
    // tab the external sheet still offers that tab's own actions (close, switch
    // surface), so leave it on that path.
    if (conv != null && isDshAgentId(conv.agent) && row.tab == null) {
      // A DSH history row whose native session the inventory no longer lists
      // (host restart, stale page) has nothing the external sheet can offer:
      // every DSH mutation is gated off there, leaving a title over an empty
      // group. Resolve the live row, or explain it and offer a refresh.
      await showDshConversationActions(
        context,
        ref,
        title: row.title,
        conversationId: conv.id,
        candidateNativeIds: [conv.nativeId, conv.ownerSessionId, row.nativeSessionId],
        owner: owner,
      );
      return;
    }
    await showAgentConversationActions(
      context,
      ref,
      title: row.title,
      conversation: conv,
      tab: row.tab,
      onCloseDrawer: widget.onClose,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final host = ref.watch(activeHostProvider);
    final identity = ref.watch(readListIdentityProvider);
    _syncOwner(host, identity);

    final connection = ref.watch(readListLiveConnectionProvider);
    if (connection == null) {
      return _Centered(
        child: EmptyView(compact: true, icon: AppIcons.offline, title: l10n.projectViewOffline),
      );
    }
    // Stamped into every row callback: actions act on the host / account /
    // connection this tree was rendered under, never on a same-id replacement.
    final renderedOwner = NativeActionsOwner(host: host, identity: identity, client: connection.client);
    final cache = ref.watch(readListCacheProvider);
    ref.watch(readListCacheChangesProvider);

    final sessionsAsync = ref.watch(sessionsProvider);
    final allSessions = sessionsAsync.value;
    if (allSessions == null || !cache.current(allSessions, identity, connection.client)) {
      if (sessionsAsync.hasError) {
        return _Centered(
          child: EmptyView(
            compact: true,
            icon: AppIcons.offline,
            title: l10n.shellChatsLoadFailed,
            actionLabel: l10n.commonRetry,
            onAction: () => ref.read(sessionsProvider.notifier).refresh(),
          ),
        );
      }
      return const _Centered(child: CircularProgressIndicator());
    }

    final registry = ref.watch(workspacesProvider);
    final registryKnown = registry.ready && cache.current(registry, identity, connection.client);
    if (!registryKnown && registry.status != WorkspacesStatus.failed) {
      return _Centered(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 12),
            Text(l10n.projectViewWorkspacesLoading, textAlign: TextAlign.center),
          ],
        ),
      );
    }

    // ── Native sessions (as the drawer lists them) ──────────────────────────
    final archived = registryKnown ? registry.archivedSessionIds.toSet() : const <String>{};
    final botOwned = ref.watch(dsBotOwnedSessionsProvider);
    final allNativeIds = {for (final s in allSessions) s.sessionId};
    final sessions = [
      for (final s in allSessions)
        if (!isReservedAgentOwnerSessionId(s.sessionId) &&
            !archived.contains(s.sessionId) &&
            !botOwned.contains(s.sessionId))
          s,
    ];
    final currentNative = ref.watch(currentSessionProvider);
    final pending = ref.watch(pendingInteractionsProvider);
    final unreadNative = ref.watch(unreadSessionIdsProvider);

    // ── Workbench + host agent history ──────────────────────────────────────
    final workbench = ref.watch(agentWorkbenchProvider);
    final activeTab = workbench.activeTab;
    final externalActive = activeTab != null && (!isDshAgentId(activeTab.agent) || activeTab.dshSessionId == null);
    final activeConvId = activeTab?.conversation?.id;
    final knownTitles = ref.watch(agentConversationTitlesProvider);
    final backend = ref.watch(agentConversationBackendProvider);
    final hasAgents = ref.watch(agentConversationCatalogProvider.select((a) => a.value != null));
    final queries = [
      if (hasAgents)
        for (final cursor in _cursors) AgentHistoryQuery(scope: 'all', cursor: cursor),
    ];
    final pages = [for (final q in queries) ref.watch(agentConversationHistoryProvider(q))];
    final historyRows = <AgentConversation>[];
    final historyIds = <String>{};
    for (final page in pages) {
      for (final row in page.value?.conversations ?? const <AgentConversation>[]) {
        if (cache.current(row, identity, backend) && historyIds.add(row.id)) historyRows.add(row);
      }
    }
    final historyById = {for (final row in historyRows) row.id: row};
    final lastPage = pages.isEmpty ? null : pages.last;
    final nextCursor = lastPage?.value?.nextCursor;
    final canLoadMore = nextCursor != null && nextCursor.isNotEmpty && !_cursors.contains(nextCursor);
    final historyFailed = lastPage?.hasError == true;
    final loadingMore = pages.length > 1 && lastPage!.isLoading;

    final observed = <AgentConversation>[
      for (final tab in workbench.tabs)
        if (tab.conversation case final conv? when !isDshAgentId(tab.agent) && cache.current(conv, identity, backend))
          historyById[conv.id] ?? conv,
      for (final row in historyRows)
        if (!isDshAgentId(row.agent)) row,
    ];
    if (observed.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ref.read(activeHostProvider) == host && ref.read(readListIdentityProvider) == identity) {
          ref.read(agentSidebarSeenProvider.notifier).observe(observed, activeConversationId: activeConvId);
        }
      });
    }
    final externalUnread = ref.watch(agentSidebarSeenProvider.select((s) => s.unread));

    // ── Groups ──────────────────────────────────────────────────────────────
    final workspaces = registryKnown ? registry.workspaces : const <Workspace>[];
    final groups = <String, _ProjectGroup>{
      for (final w in workspaces) _workspaceGroupId(w.workspaceId): _ProjectGroup(_workspaceGroupId(w.workspaceId), w),
    };
    final unassigned = _ProjectGroup(_unassignedGroupId, null);
    final members = {for (final w in workspaces) w.workspaceId: w.sessionIds.toSet()};
    final pathOwners = <String, List<String>>{};
    for (final w in workspaces) {
      final norm = normalizeConversationDir(w.path);
      if (norm.isNotEmpty) pathOwners.putIfAbsent(norm, () => []).add(w.workspaceId);
    }

    Iterable<String> workspacesOfSession(String sessionId) =>
        workspaces.where((w) => members[w.workspaceId]!.contains(sessionId)).map((w) => w.workspaceId);

    /// The one workspace an external row belongs to, by host authority first:
    /// the membership of its Lead or owner session, then the workspace its tab
    /// was created in, then an exactly equal (never prefix) normalized cwd
    /// shared by no other workspace.
    String? workspaceOfExternal({String? leadId, String? ownerSessionId, String? tabWorkspaceId, String? cwd}) {
      for (final sid in [leadId, ownerSessionId]) {
        if (sid == null) continue;
        final hit = workspacesOfSession(sid).firstOrNull;
        if (hit != null) return hit;
      }
      if (tabWorkspaceId != null && members.containsKey(tabWorkspaceId)) return tabWorkspaceId;
      if (cwd != null) {
        final owners = pathOwners[normalizeConversationDir(cwd)];
        if (owners != null && owners.length == 1) return owners.single;
      }
      return null;
    }

    _ProjectGroup groupOf(String? workspaceId) =>
        workspaceId == null ? unassigned : groups[_workspaceGroupId(workspaceId)] ?? unassigned;

    for (final s in sessions) {
      final id = s.sessionId;
      final kind = pending[id];
      final row = _ProjectRow(
        key: 'native:$id',
        agent: 'dsh',
        title: sessionTitle(s),
        statusLabel: kind != null
            ? l10n.agentSidebarStatusWaiting
            : s.running
            ? l10n.agentSidebarStatusRunning
            : null,
        updatedAt: s.updatedAt,
        current: !externalActive && id == currentNative,
        running: s.running,
        pending: kind != null,
        unread: unreadNative.contains(id),
        nativeSessionId: id,
        nativeSession: s,
      );
      final owners = workspacesOfSession(id).toList();
      if (owners.isEmpty) {
        unassigned.rows.add(row);
      } else {
        for (final w in owners) {
          groups[_workspaceGroupId(w)]!.rows.add(row);
        }
      }
    }

    bool representsNative(AgentConversation? conv) {
      if (conv == null || !isDshAgentId(conv.agent)) return false;
      return allNativeIds.contains(conv.nativeId) ||
          allNativeIds.contains(conv.ownerSessionId) ||
          allNativeIds.contains(conv.id);
    }

    String externalTitle({
      required String agent,
      required AgentConversation conv,
      AgentConversation? tabConv,
    }) {
      final custom = conv.customTitle?.trim();
      if (custom != null && custom.isNotEmpty) {
        return agentConversationDisplayTitle(
          agent: agent,
          conversation: conv,
          l10n: l10n,
        );
      }
      final tabCustom = tabConv?.customTitle?.trim();
      if (tabCustom != null && tabCustom.isNotEmpty) return tabCustom;
      final known = knownTitles[conv.id]?.trim();
      if (known != null && known.isNotEmpty && known != conv.title.trim()) {
        return known;
      }
      return agentConversationDisplayTitle(
        agent: agent,
        conversation: conv,
        titleOverride: known,
        l10n: l10n,
      );
    }

    final externals = <(_ProjectRow, String?)>[];
    final seenConvIds = <String>{};
    for (final tab in workbench.tabs) {
      final tabConv = tab.conversation;
      final hostRow = tabConv == null ? null : historyById[tabConv.id];
      if (hostRow == null && tabConv != null && !cache.current(tabConv, identity, backend)) continue;
      final conv = hostRow ?? tabConv;
      if (conv?.archived == true) continue;
      if (conv != null) seenConvIds.add(conv.id);
      if ((isDshAgentId(tab.agent) && tab.dshSessionId != null) || representsNative(conv)) continue;
      final active = workbench.activeKey == tab.key;
      String? draftText;
      if (conv == null) {
        draftText = tab.draft;
        if (tab.isNativeDraft) {
          final live = ref.watch(draftStoreProvider.select((s) => s.drafts['new:${tab.key}']?.text));
          if (live != null && live.trim().isNotEmpty) draftText = live;
        }
      }
      final customName = conv == null ? tab.displayName?.trim() : null;
      final hasCustomName = customName != null && customName.isNotEmpty;
      final title = conv == null
          ? agentConversationDisplayTitle(
              agent: tab.agent,
              displayName: hasCustomName ? customName : null,
              draft: draftText,
              l10n: l10n,
            )
          : externalTitle(agent: tab.agent, conv: conv, tabConv: tabConv);
      final snippet = agentDraftSnippet(draftText);
      final status = conv?.status ?? '';
      externals.add((
        _ProjectRow(
          key: 'tab:${tab.key}',
          agent: tab.agent,
          title: title,
          subtitle: conv == null && hasCustomName && snippet != null && snippet != title ? snippet : null,
          statusLabel: conv == null ? l10n.agentSidebarDraftBadge : agentConversationStatusLabel(status, l10n),
          updatedAt: conv?.updatedAt,
          current: active,
          running: conv != null && isAgentConversationRunning(status),
          pending: conv != null && isAgentConversationPending(status),
          unread: !active && conv != null && externalUnread.contains(conv.id),
          failed: conv != null && agentConversationStatusTone(status) == StatusTone.error,
          isDraft: conv == null,
          surface: tab.surface,
          tab: tab,
          conversation: conv,
          leadId: conv?.leadId,
        ),
        workspaceOfExternal(
          leadId: conv?.leadId,
          ownerSessionId: conv?.ownerSessionId,
          tabWorkspaceId: tab.workspaceId,
          cwd: tab.cwd ?? conv?.cwd,
        ),
      ));
    }
    for (final conv in historyRows) {
      if (conv.archived || !seenConvIds.add(conv.id) || representsNative(conv)) continue;
      final active = activeConvId == conv.id;
      externals.add((
        _ProjectRow(
          key: 'conv:${conv.id}',
          agent: conv.agent,
          title: externalTitle(agent: conv.agent, conv: conv),
          statusLabel: agentConversationStatusLabel(conv.status, l10n),
          updatedAt: conv.updatedAt,
          current: active,
          running: isAgentConversationRunning(conv.status),
          pending: isAgentConversationPending(conv.status),
          unread: !active && externalUnread.contains(conv.id),
          failed: agentConversationStatusTone(conv.status) == StatusTone.error,
          conversation: conv,
          leadId: conv.leadId,
        ),
        workspaceOfExternal(leadId: conv.leadId, ownerSessionId: conv.ownerSessionId, cwd: conv.cwd),
      ));
    }
    for (final (row, workspaceId) in externals) {
      final group = groupOf(workspaceId);
      final lead = row.leadId;
      if (lead != null && group.rows.any((r) => r.nativeSessionId == lead)) {
        group.children.putIfAbsent(lead, () => []).add(row);
      } else {
        group.rows.add(row);
      }
    }

    int byRecency(_ProjectRow a, _ProjectRow b) {
      if (a.isDraft != b.isDraft) return a.isDraft ? -1 : 1;
      final at = a.updatedAt, bt = b.updatedAt;
      if (at != null && bt != null && at != bt) return bt.compareTo(at);
      if ((at == null) != (bt == null)) return at == null ? -1 : 1;
      return a.key.compareTo(b.key);
    }

    final ordered = [...groups.values, if (!unassigned.isEmpty || workspaces.isEmpty) unassigned];
    for (final g in ordered) {
      g.rows.sort(byRecency);
      for (final c in g.children.values) {
        c.sort(byRecency);
      }
    }

    final now = ref.watch(drawerClockProvider)();
    final expansion = ref.watch(_projectExpansionProvider);
    final selectedWorkspaceId = ref.watch(selectedWorkspaceProvider)?.workspaceId;

    if (ordered.every((g) => g.isEmpty) && historyRows.isEmpty && !historyFailed && workspaces.isEmpty) {
      return _Centered(
        child: EmptyView(compact: true, icon: AppIcons.chat, title: l10n.projectViewEmpty),
      );
    }

    final items = <({Key key, WidgetBuilder builder})>[];
    void add(Key key, WidgetBuilder builder) => items.add((key: key, builder: builder));

    if (!registryKnown) {
      const key = ValueKey('agent-projects-registry-failed');
      add(key, (_) => _Notice(key: key, text: l10n.projectViewWorkspacesFailed));
    }

    for (final g in ordered) {
      final w = g.workspace;
      final defaultExpanded =
          g.containsCurrent ||
          (w != null && w.workspaceId == selectedWorkspaceId) ||
          (w == null && workspaces.isEmpty) ||
          ordered.length == 1;
      final expanded = expansion[g.id] ?? defaultExpanded;
      final headerKey = w == null
          ? AgentProjectsView.unassignedHeaderKey
          : AgentProjectsView.workspaceHeaderKey(w.workspaceId);
      final title = w == null
          ? (registryKnown ? l10n.projectViewUnassigned : l10n.projectViewAllConversations)
          : workspaceTitle(w);
      add(
        headerKey,
        (_) => _ProjectHeader(
          key: headerKey,
          title: title,
          path: w?.path,
          unassigned: w == null,
          expanded: expanded,
          containsCurrent: g.containsCurrent,
          running: g.running,
          pending: g.pending,
          latest: g.latest == null ? null : formatConversationTime(g.latest!, now, l10n),
          onTap: () => ref.read(_projectExpansionProvider.notifier).set(g.id, !expanded),
          onLongPress: w == null ? null : () => showWorkspaceActions(context, w),
        ),
      );
      if (!expanded) continue;
      if (g.isEmpty) {
        final key = ValueKey('agent-projects-empty-${g.id}');
        add(key, (_) => _GroupEmpty(key: key));
        continue;
      }
      for (final row in g.rows) {
        final key = AgentProjectsView.rowKey(g.id, row.key);
        final deleteKey = AgentProjectsView.deleteButtonKey(g.id, row.key);
        add(
          key,
          (_) => _ProjectRowTile(
            key: key,
            deleteButtonKey: deleteKey,
            row: row,
            depth: 1,
            now: now,
            onTap: () => _open(row, host, identity),
            onLongPress: () => unawaited(_showRowActions(row, host, identity, renderedOwner)),
            onDelete: () => unawaited(_deleteRow(row, host, identity)),
          ),
        );
        final lead = row.nativeSessionId;
        for (final child in lead == null ? const <_ProjectRow>[] : g.children[lead] ?? const <_ProjectRow>[]) {
          final childKey = AgentProjectsView.rowKey(g.id, '${row.key}/${child.key}');
          final childDeleteKey = AgentProjectsView.deleteButtonKey(g.id, '${row.key}/${child.key}');
          add(
            childKey,
            (_) => _ProjectRowTile(
              key: childKey,
              deleteButtonKey: childDeleteKey,
              row: child,
              depth: 2,
              now: now,
              onTap: () => _open(child, host, identity),
              onLongPress: () => unawaited(_showRowActions(child, host, identity, renderedOwner)),
              onDelete: () => unawaited(_deleteRow(child, host, identity)),
            ),
          );
        }
      }
    }

    if (historyFailed) {
      add(
        AgentProjectsView.historyErrorKey,
        (_) => _FooterAction(
          key: AgentProjectsView.historyErrorKey,
          icon: AppIcons.retry,
          label: l10n.projectViewHistoryFailed,
          onTap: () => ref.invalidate(agentConversationHistoryProvider(queries.last)),
        ),
      );
    } else if (canLoadMore || loadingMore) {
      add(
        AgentProjectsView.loadMoreKey,
        (_) => _FooterAction(
          key: AgentProjectsView.loadMoreKey,
          icon: AppIcons.expand,
          label: l10n.projectViewLoadMore,
          busy: loadingMore,
          onTap: loadingMore ? null : () => setState(() => _cursors = [..._cursors, nextCursor]),
        ),
      );
    }

    final indices = {for (var i = 0; i < items.length; i++) items[i].key: i};
    return ListView.builder(
      key: AgentProjectsView.listKey,
      physics: AppMotion.scrollPhysics(context),
      padding: const EdgeInsets.fromLTRB(10, 2, 10, 16),
      itemCount: items.length,
      itemBuilder: (context, index) => items[index].builder(context),
      findChildIndexCallback: (key) => indices[key],
    );
  }
}

class _ProjectHeader extends StatelessWidget {
  const _ProjectHeader({
    super.key,
    required this.title,
    required this.path,
    required this.unassigned,
    required this.expanded,
    required this.containsCurrent,
    required this.running,
    required this.pending,
    required this.latest,
    required this.onTap,
    this.onLongPress,
  });

  final String title;
  final String? path;
  final bool unassigned, expanded, containsCurrent, running, pending;
  final String? latest;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final shape = Squircle.border(AppShape.md);
    final path = this.path?.trim();
    final label = [
      title,
      if (path != null && path.isNotEmpty) path,
      if (running) l10n.agentSidebarStatusRunning,
      if (pending) l10n.agentSidebarStatusWaiting,
      if (containsCurrent) l10n.projectViewContainsCurrent,
      if (latest != null) l10n.projectViewUpdated(latest!),
    ].join(l10n.shellSemanticsSeparator);
    final accent = containsCurrent ? scheme.primary : scheme.onSurfaceVariant;

    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Semantics(
        button: true,
        expanded: expanded,
        label: label,
        hint: expanded ? l10n.projectViewCollapse : l10n.projectViewExpand,
        onTap: onTap,
        onLongPress: onLongPress,
        excludeSemantics: true,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onTap,
            onLongPress: onLongPress,
            customBorder: shape,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 6, 10, 6),
                child: Row(
                  children: [
                    Icon(expanded ? AppIcons.expand : AppIcons.disclosure, size: 14, color: colors.textTertiary),
                    const SizedBox(width: 6),
                    Icon(
                      unassigned ? AppIcons.chat : (expanded ? AppIcons.folderOpen : AppIcons.folder),
                      size: 18,
                      color: accent,
                    ),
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
                            style: theme.textTheme.titleSmall?.copyWith(
                              color: scheme.onSurface,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (path != null && path.isNotEmpty)
                            Text(
                              path,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary),
                            ),
                        ],
                      ),
                    ),
                    if (pending) ...[
                      const SizedBox(width: 6),
                      Icon(AppIcons.toConfirm, size: 14, color: colors.warning),
                    ],
                    if (running) ...[
                      const SizedBox(width: 6),
                      const StatusDot(tone: StatusTone.busy, size: SessionTile.dot),
                    ],
                    if (latest != null) ...[
                      const SizedBox(width: 8),
                      Text(
                        latest!,
                        style: AppType.tabular(theme.textTheme.labelSmall!.copyWith(color: colors.textTertiary)),
                      ),
                    ],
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

class _ProjectRowTile extends StatelessWidget {
  const _ProjectRowTile({
    super.key,
    this.deleteButtonKey,
    required this.row,
    required this.depth,
    required this.now,
    required this.onTap,
    this.onLongPress,
    this.onDelete,
  });

  final Key? deleteButtonKey;
  final _ProjectRow row;
  final int depth;
  final DateTime now;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final shape = Squircle.border(AppShape.md);
    final child = depth > 1;
    final time = row.updatedAt == null ? null : formatConversationTime(row.updatedAt!, now, l10n);

    final Widget? marker = switch (row) {
      _ProjectRow(isDraft: true) => Text(
        l10n.agentSidebarDraftBadge,
        style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary, fontWeight: FontWeight.w500),
      ),
      _ProjectRow(pending: true) => Text(
        row.statusLabel ?? l10n.agentSidebarStatusWaiting,
        style: theme.textTheme.labelMedium?.copyWith(color: colors.warning, fontWeight: FontWeight.w500),
      ),
      _ProjectRow(running: true) => const StatusDot(tone: StatusTone.busy, size: SessionTile.dot),
      _ProjectRow(unread: true) => Container(
        width: SessionTile.dot,
        height: SessionTile.dot,
        decoration: BoxDecoration(color: scheme.onSurfaceVariant, shape: BoxShape.circle),
      ),
      _ProjectRow(failed: true) => const StatusDot(tone: StatusTone.error, size: SessionTile.dot),
      _ => null,
    };

    final semanticsLabel = [
      agentDisplayName(row.agent, l10n),
      row.title,
      if (row.subtitle != null) row.subtitle!,
      if (row.statusLabel != null && row.statusLabel!.isNotEmpty) row.statusLabel!,
      if (row.unread) l10n.agentSidebarUnread,
      if (row.current) l10n.projectViewCurrent,
      if (child) l10n.projectViewChildTask,
      if (time != null) l10n.projectViewUpdated(time),
    ].join(l10n.shellSemanticsSeparator);

    final titleWidget = Text(
      row.title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.bodyLarge?.copyWith(
        fontSize: child ? 14 : 15,
        height: 1.35,
        color: scheme.onSurface,
        fontWeight: row.current ? FontWeight.w600 : FontWeight.w400,
      ),
    );

    return Semantics(
      selected: row.current,
      button: true,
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
              color: row.current ? sessionSelectionColor(context) : Colors.transparent,
              shape: shape,
            ),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: child ? 40 : SessionTile.height),
              child: Padding(
                padding: EdgeInsets.fromLTRB(10 + 18.0 * depth, 6, 10, 6),
                child: Row(
                  children: [
                    if (child) ...[
                      Icon(AppIcons.subagents, size: 13, color: colors.textTertiary),
                      const SizedBox(width: 6),
                    ],
                    AgentProviderMark(agentId: row.agent, size: child ? 18 : 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: row.subtitle == null
                          ? titleWidget
                          : Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                titleWidget,
                                Text(
                                  row.subtitle!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                                ),
                              ],
                            ),
                    ),
                    if (row.surface == 'cli') ...[const SizedBox(width: 6), AgentSurfaceBadge(surface: row.surface)],
                    if (marker != null) ...[const SizedBox(width: 8), marker],
                    if (time != null) ...[
                      const SizedBox(width: 8),
                      Text(
                        time,
                        style: AppType.tabular(theme.textTheme.labelSmall!.copyWith(color: colors.textTertiary)),
                      ),
                    ],
                    if (onDelete != null && !(row.nativeSessionId != null && row.running)) ...[
                      const SizedBox(width: 4),
                      SizedBox.square(
                        dimension: 28,
                        child: IconButton(
                          key: deleteButtonKey,
                          padding: EdgeInsets.zero,
                          iconSize: 15,
                          tooltip: l10n.commonDelete,
                          icon: Icon(AppIcons.delete, color: colors.textTertiary),
                          onPressed: onDelete,
                        ),
                      ),
                    ],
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

class _GroupEmpty extends StatelessWidget {
  const _GroupEmpty({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(46, 4, 10, 8),
      child: Text(
        context.l10n.projectViewGroupEmpty,
        style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
      child: Text(text, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
    );
  }
}

class _FooterAction extends StatelessWidget {
  const _FooterAction({super.key, required this.icon, required this.label, required this.onTap, this.busy = false});

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          customBorder: Squircle.border(AppShape.md),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  if (busy)
                    const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 1.8))
                  else
                    Icon(icon, size: 14, color: scheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      label,
                      style: theme.textTheme.labelLarge?.copyWith(color: scheme.primary, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Centered extends StatelessWidget {
  const _Centered({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(24, 56, 24, 24),
    child: Align(alignment: Alignment.topCenter, child: child),
  );
}
