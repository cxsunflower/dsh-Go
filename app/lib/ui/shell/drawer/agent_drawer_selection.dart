import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../state/agent_conversations_state.dart';
import '../../../state/drawer_view_state.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/workspaces_state.dart';
import 'agent_sidebar_widgets.dart';

/// Shared by the open list and its bulk controls. A scoped history result
/// also identifies task worktrees outside the selected workspace directory.
final drawerAgentInputsProvider = Provider.autoDispose((ref) {
  final workspace = ref.watch(selectedWorkspaceProvider);
  final ready = workspace != null || ref.watch(workspacePrefsProvider.select((p) => p.loaded && p.selected == null));
  final query = currentHostOpenHistoryQuery(workspace);
  final owner = ref.watch(verifiedHostPreferenceIdentityProvider);
  final filed = owner == null
      ? <String>{}
      : ref
            .watch(drawerViewProvider)
            .folderOf
            .keys
            .where((key) => key.startsWith(drawerAgentMemberKey(owner, '')))
            .toSet();
  final history = <String, AgentConversation>{};
  var page = ready ? ref.watch(agentConversationHistoryProvider(query)).value : null;
  final cursors = <String>{};
  while (page != null) {
    for (final row in page.conversations) {
      history[row.id] = row;
      if (owner != null) filed.remove(drawerAgentMemberKey(owner, row.id));
    }
    final cursor = page.nextCursor;
    // Pinned rows come first. Follow later pages only while a folder member
    // is missing or the last page was still inside the pinned group.
    if (cursor == null || !cursors.add(cursor) || (filed.isEmpty && page.conversations.lastOrNull?.pinned != true)) {
      break;
    }
    page = ref
        .watch(agentConversationHistoryProvider(AgentHistoryQuery(scope: query.scope, cwd: query.cwd, cursor: cursor)))
        .value;
  }
  final tabs = ready ? ref.watch(agentWorkbenchProvider).tabs : const <AgentConversationTab>[];
  return (
    history: history,
    tabs: tabs
        .where((tab) {
          if (workspace == null || history.containsKey(tab.conversation?.id)) return true;
          if (tab.workspaceId != null) return tab.workspaceId == workspace.workspaceId;
          final cwd = tab.cwd ?? tab.conversation?.cwd;
          return cwd != null && normalizeConversationDir(cwd) == normalizeConversationDir(workspace.path);
        })
        .toList(growable: false),
  );
});

bool agentDrawerIncludesRow(AgentConversation row, {required bool filed, required bool hasLead}) =>
    !row.archived && (row.pinned || filed || hasLead || isAgentConversationOpenStatus(row.status));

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
  final activeId = ref.watch(agentWorkbenchProvider).activeTab?.conversation?.id;
  final unread = ref.watch(agentSidebarSeenProvider).unread;
  final attached = {for (final row in inputs.tabs.map((tab) => tab.conversation).nonNulls) row.id: row};
  final needsAll =
      ref.watch(selectedWorkspaceProvider) != null && attached.keys.any((id) => !inputs.history.containsKey(id));
  final all = needsAll
      ? ref.watch(agentConversationHistoryProvider(const AgentHistoryQuery(scope: 'all'))).value
      : null;
  final byId = {
    ...attached,
    for (final row in all?.conversations ?? const <AgentConversation>[])
      if (attached.containsKey(row.id)) row.id: row,
    ...inputs.history,
  };
  final result = <String, AgentConversation>{};
  for (final row in byId.values) {
    if (isDshAgentId(row.agent) || row.archived) continue;
    final key = drawerAgentMemberKey(owner, row.id);
    final folder = folderOf[key];
    final hasLead = nativeIds.contains(row.leadId);
    if (!attached.containsKey(row.id) && !agentDrawerIncludesRow(row, filed: folder != null, hasLead: hasLead)) {
      continue;
    }
    final visible = switch (filter) {
      DrawerFilter.all => !closedFolders.contains(folder ?? (hasLead && !row.pinned ? folderOf[row.leadId] : null)),
      DrawerFilter.pending => isAgentConversationPending(row.status),
      DrawerFilter.running => isAgentConversationRunning(row.status),
      DrawerFilter.unread => activeId != row.id && unread.contains(row.id),
    };
    if (visible) result[key] = row;
  }
  return result;
});
