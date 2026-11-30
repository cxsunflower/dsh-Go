import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../state/agent_activity_history.dart';
import '../../../state/agent_conversations_state.dart';
import '../../../state/drawer_view_state.dart';
import '../../../state/read_list_cache.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/workspaces_state.dart';
import 'agent_sidebar_widgets.dart';

/// Precomputed workspace membership matcher for a single projection pass:
/// builds selected-workspace and other-workspace session-id sets plus the
/// normalized target directory once, then reuses them across all history rows
/// and workbench tabs.
class _WorkspaceMembership {
  _WorkspaceMembership({
    required Workspace? selectedWorkspace,
    required List<Workspace> allWorkspaces,
    required Set<String> scopeNativeIds,
  }) : selectedId = selectedWorkspace?.workspaceId,
       targetPath = selectedWorkspace == null ? '' : normalizeConversationDir(selectedWorkspace.path),
       selectedMembers = selectedWorkspace == null
           ? const <String>{}
           : <String>{...selectedWorkspace.sessionIds, ...scopeNativeIds},
       otherMembers = selectedWorkspace == null
           ? const <String>{}
           : <String>{
               for (final w in allWorkspaces)
                 if (w.workspaceId != selectedWorkspace.workspaceId) ...w.sessionIds,
             };

  final String? selectedId;
  final String targetPath;
  final Set<String> selectedMembers;
  final Set<String> otherMembers;

  bool contains({
    String? leadId,
    String? ownerSessionId,
    String? tabWorkspaceId,
    String? cwd,
  }) {
    final id = selectedId;
    if (id == null) return true;
    if (leadId != null && leadId.isNotEmpty) {
      if (selectedMembers.contains(leadId)) return true;
      if (otherMembers.contains(leadId)) return false;
    }
    if (ownerSessionId != null && ownerSessionId.isNotEmpty) {
      if (selectedMembers.contains(ownerSessionId)) return true;
      if (otherMembers.contains(ownerSessionId)) return false;
    }
    if (tabWorkspaceId != null) {
      return tabWorkspaceId == id;
    }
    if (targetPath.isEmpty || cwd == null || cwd.trim().isEmpty) return false;
    return normalizeConversationDir(cwd) == targetPath;
  }
}

/// Whether an external conversation (or its workbench tab) belongs to
/// [selectedWorkspace], following host-authoritative membership first:
/// 1. Lead or owner session membership in [Workspace.sessionIds] (covers task
///    worktrees whose cwd differs from the workspace root, and excludes tasks
///    owned by another workspace's Lead).
/// 2. Explicit [tabWorkspaceId] when the tab was created in a workspace.
/// 3. Exact normalized [cwd] equality with [selectedWorkspace.path].
bool agentConversationInWorkspace({
  required Workspace? selectedWorkspace,
  required List<Workspace> allWorkspaces,
  Set<String> scopeNativeIds = const {},
  String? leadId,
  String? ownerSessionId,
  String? tabWorkspaceId,
  String? cwd,
}) => _WorkspaceMembership(
  selectedWorkspace: selectedWorkspace,
  allWorkspaces: allWorkspaces,
  scopeNativeIds: scopeNativeIds,
).contains(
  leadId: leadId,
  ownerSessionId: ownerSessionId,
  tabWorkspaceId: tabWorkspaceId,
  cwd: cwd,
);

/// Whether [conv] has unread external activity, excluding the currently active
/// external conversation.
bool isExternalConversationUnread(
  AgentConversation conv, {
  required String? activeExternalId,
  required AgentSeenState seenState,
}) {
  if (conv.id == activeExternalId) return false;
  if (seenState.unread.contains(conv.id)) return true;
  final prev = seenState.seenAt[conv.id];
  return prev != null && conv.updatedAt.isAfter(prev);
}

/// Shared by the open list, filter counts, and bulk controls. Consumes
/// [agentActivityHistoryProvider] (atomic all-host metadata across all pages,
/// beyond the first 50 records) and projects rows to the selected workspace
/// using host-authoritative membership (including task lead and cwd).
final drawerAgentInputsProvider = Provider.autoDispose((ref) {
  final workspace = ref.watch(selectedWorkspaceProvider);
  final ready = workspace != null || ref.watch(workspacePrefsProvider.select((p) => p.loaded && p.selected == null));
  if (!ready) {
    return (history: const <String, AgentConversation>{}, tabs: const <AgentConversationTab>[]);
  }
  final backend = ref.watch(agentConversationBackendProvider);
  final hasAgents =
      backend != null &&
      ref.watch(agentConversationCatalogProvider.select((a) => !a.isLoading && !a.hasError && a.value != null));
  if (!hasAgents) {
    return (history: const <String, AgentConversation>{}, tabs: const <AgentConversationTab>[]);
  }
  final identity = ref.watch(readListIdentityProvider);
  final connection = ref.watch(readListLiveConnectionProvider);
  final cache = ref.watch(readListCacheProvider);
  ref.watch(readListCacheChangesProvider);

  final registry = ref.watch(workspacesProvider);
  final registryCurrent = cache.current(registry, identity, connection?.client);
  final allWorkspaces = registryCurrent && registry.ready ? registry.workspaces : const <Workspace>[];
  final scope = ref.watch(drawerScopeProvider);
  final scopeNativeIds = workspace == null
      ? const <String>{}
      : {
          for (final s in scope?.sessions ?? const <SessionSummary>[]) s.sessionId,
        };
  final membership = _WorkspaceMembership(
    selectedWorkspace: workspace,
    allWorkspaces: allWorkspaces,
    scopeNativeIds: scopeNativeIds,
  );

  final allRows = ref.watch(agentActivityHistoryProvider).value ?? const <AgentConversation>[];
  final allHistoryById = <String, AgentConversation>{};
  final history = <String, AgentConversation>{};
  for (final row in allRows) {
    if (!cache.current(row, identity, backend)) continue;
    allHistoryById[row.id] = row;
    if (membership.contains(
      leadId: row.leadId,
      ownerSessionId: row.ownerSessionId,
      cwd: row.cwd,
    )) {
      history[row.id] = row;
    }
  }

  final tabs = ref.watch(agentWorkbenchProvider).tabs;
  final scopedTabs = <AgentConversationTab>[];
  for (final tab in tabs) {
    final tabConv = tab.conversation;
    final hostRow = tabConv == null ? null : allHistoryById[tabConv.id];
    if (hostRow == null && tabConv != null && !cache.current(tabConv, identity, backend)) {
      continue;
    }
    final conv = hostRow ?? tabConv;
    if (membership.contains(
      leadId: conv?.leadId,
      ownerSessionId: conv?.ownerSessionId,
      tabWorkspaceId: tab.workspaceId,
      cwd: tab.cwd ?? conv?.cwd,
    )) {
      scopedTabs.add(tab);
      if (hostRow != null) {
        history.putIfAbsent(hostRow.id, () => hostRow);
      }
    }
  }

  return (history: history, tabs: List<AgentConversationTab>.unmodifiable(scopedTabs));
});

bool agentDrawerIncludesRow(AgentConversation row, {required bool filed, required bool hasLead}) =>
    !row.archived && (row.pinned || filed || hasLead || isAgentConversationOpenStatus(row.status));

/// Deduplicated current-workspace external filter counts and visibility flag
/// for [DrawerFilterBar]. Excludes reserved, archived, native DSH, drafts,
/// and active-conversation unread state.
@immutable
class DrawerExternalFilterSummary {
  const DrawerExternalFilterSummary({
    this.hasVisibleExternal = false,
    this.running = 0,
    this.pending = 0,
    this.unread = 0,
  });

  final bool hasVisibleExternal;
  final int running;
  final int pending;
  final int unread;

  @override
  bool operator ==(Object other) =>
      other is DrawerExternalFilterSummary &&
      hasVisibleExternal == other.hasVisibleExternal &&
      running == other.running &&
      pending == other.pending &&
      unread == other.unread;

  @override
  int get hashCode => Object.hash(hasVisibleExternal, running, pending, unread);
}

final drawerExternalFilterSummaryProvider = Provider.autoDispose<DrawerExternalFilterSummary>((ref) {
  final backend = ref.watch(agentConversationBackendProvider);
  final hasAgents =
      backend != null &&
      ref.watch(agentConversationCatalogProvider.select((a) => !a.isLoading && !a.hasError && a.value != null));
  if (!hasAgents) return const DrawerExternalFilterSummary();

  final inputs = ref.watch(drawerAgentInputsProvider);
  final scope = ref.watch(drawerScopeProvider);
  final nativeIds = {
    for (final s in scope?.sessions ?? const <SessionSummary>[]) s.sessionId,
  };
  final owner = ref.watch(verifiedHostPreferenceIdentityProvider);
  final folderOf = ref.watch(drawerViewProvider.select((v) => v.folderOf));

  final workbench = ref.watch(agentWorkbenchProvider);
  final activeTab = workbench.activeTab;
  final externalActive = activeTab != null && (!isDshAgentId(activeTab.agent) || activeTab.dshSessionId == null);
  final activeExternalId = externalActive ? activeTab.conversation?.id : null;
  final seenState = ref.watch(agentSidebarSeenProvider);

  final externalById = <String, AgentConversation>{};
  final attachedIds = <String>{};
  var hasDraftTab = false;
  for (final tab in inputs.tabs) {
    final tabConv = tab.conversation;
    if (tabConv == null) {
      if (!isDshAgentId(tab.agent) || tab.dshSessionId == null) {
        hasDraftTab = true;
      }
      continue;
    }
    final conv = inputs.history[tabConv.id] ?? tabConv;
    if (isDshAgentId(conv.agent) || conv.archived || isReservedAgentOwnerSessionId(conv.id)) {
      continue;
    }
    attachedIds.add(conv.id);
    externalById[conv.id] = conv;
  }
  for (final conv in inputs.history.values) {
    if (isDshAgentId(conv.agent) || conv.archived || isReservedAgentOwnerSessionId(conv.id)) {
      continue;
    }
    externalById.putIfAbsent(conv.id, () => conv);
  }

  var running = 0;
  var pending = 0;
  var unread = 0;
  var hasVisibleExternal = hasDraftTab;
  for (final conv in externalById.values) {
    final isRunning = isAgentConversationRunning(conv.status);
    final isPending = isAgentConversationPending(conv.status);
    final isUnread = isExternalConversationUnread(
      conv,
      activeExternalId: activeExternalId,
      seenState: seenState,
    );
    if (isRunning) running++;
    if (isPending) pending++;
    if (isUnread) unread++;
    if (!hasVisibleExternal) {
      final filed = owner != null && folderOf.containsKey(drawerAgentMemberKey(owner, conv.id));
      final hasLead = conv.leadId != null && nativeIds.contains(conv.leadId);
      if (attachedIds.contains(conv.id) || isUnread || agentDrawerIncludesRow(conv, filed: filed, hasLead: hasLead)) {
        hasVisibleExternal = true;
      }
    }
  }

  return DrawerExternalFilterSummary(
    hasVisibleExternal: hasVisibleExternal,
    running: running,
    pending: pending,
    unread: unread,
  );
});

/// The same row keys used in folders and in mixed selection. Drafts have no
/// host session to mutate. A collapsed folder's children are not selectable.
final drawerAgentRowsProvider = Provider.autoDispose<Map<String, AgentConversation>>((ref) {
  final owner = ref.watch(verifiedHostPreferenceIdentityProvider);
  final scope = ref.watch(drawerScopeProvider);
  if (owner == null || scope == null || scope.readOnly || ref.watch(agentConversationCatalogProvider).value == null) {
    return const {};
  }
  final inputs = ref.watch(drawerAgentInputsProvider);
  final view = ref.watch(drawerViewProvider);
  final folderOf = view.folderOf;
  final nativeIds = {for (final s in scope.sessions) s.sessionId};
  final closedFolders = {
    for (final f in view.folders)
      if (f.collapsed) f.id,
  };
  final filter = ref.watch(drawerFilterProvider);
  final workbench = ref.watch(agentWorkbenchProvider);
  final activeTab = workbench.activeTab;
  final externalActive = activeTab != null && (!isDshAgentId(activeTab.agent) || activeTab.dshSessionId == null);
  final activeExternalId = externalActive ? activeTab.conversation?.id : null;
  final seenState = ref.watch(agentSidebarSeenProvider);
  final attached = {for (final row in inputs.tabs.map((tab) => tab.conversation).nonNulls) row.id: row};
  final byId = {
    ...attached,
    ...inputs.history,
  };
  final result = <String, AgentConversation>{};
  for (final row in byId.values) {
    if (isDshAgentId(row.agent) || row.archived || isReservedAgentOwnerSessionId(row.id)) continue;
    final key = drawerAgentMemberKey(owner, row.id);
    final folder = folderOf[key];
    final hasLead = nativeIds.contains(row.leadId);
    final isUnread = isExternalConversationUnread(
      row,
      activeExternalId: activeExternalId,
      seenState: seenState,
    );
    final includeInOpen =
        attached.containsKey(row.id) || agentDrawerIncludesRow(row, filed: folder != null, hasLead: hasLead);
    if (!includeInOpen && !(filter == DrawerFilter.unread && isUnread)) {
      continue;
    }
    final visible = switch (filter) {
      DrawerFilter.all => !closedFolders.contains(folder ?? (hasLead && !row.pinned ? folderOf[row.leadId] : null)),
      DrawerFilter.pending => isAgentConversationPending(row.status),
      DrawerFilter.running => isAgentConversationRunning(row.status),
      DrawerFilter.unread => isUnread,
    };
    if (visible) result[key] = row;
  }
  return result;
});
