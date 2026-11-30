// What the drawer's folder and multi-select controls do:
// the flows behind the sheets, bulk 归档 / 置顶 / 移到文件夹, and the undo
// toasts. Archiving follows the single-row archive in sessions_drawer.dart
// (hide at once; stop running work and archive when the undo window ends).
// Permanent session deletion lives in session_deletion.dart and has no undo;
// deleting a folder here keeps its conversations and can be undone.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show AgentConversation, DshRemoteException, SessionSummary;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/agent_conversations_state.dart';
import '../../../state/drawer_view_state.dart';
import '../../../state/connection_state.dart';
import '../../../state/hosts_state.dart';
import '../../../state/read_list_cache.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/sessions_state.dart';
import '../../../state/workspaces_state.dart';
import '../../agents/agent_launch_sheet.dart' show isExternalAgentTab, showAgentLaunchSheet;
import 'agent_drawer_selection.dart';
import 'agent_sidebar_widgets.dart' show isDshAgentId;
import 'folder_sheets.dart';
import '../session_search_page.dart' show showSessionSearch;
import 'archive_notice.dart';
import '../../common/brief_notice.dart';
import '../../common/undo_notice_window.dart';

void _toast(ScaffoldMessengerState? messenger, String text, {String? undoLabel, VoidCallback? onUndo}) {
  if (messenger == null) return;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      content: Text(text),
      persist: false,
      action: onUndo == null ? null : SnackBarAction(label: undoLabel ?? appL10n.shellUndo, onPressed: onUndo),
    ),
  );
}

/// 「对话列表」: the sheet, then what was picked in it.
Future<void> openDrawerViewOptions(BuildContext context, WidgetRef ref, {VoidCallback? onClose}) async {
  final action = await showDrawerViewSheet(context);
  if (!context.mounted || action == null) return;
  switch (action) {
    case DrawerViewAction.archived:
      final host = ref.read(activeHostProvider);
      final sessionId = await showSessionSearch(context, archivedOnly: true);
      if (sessionId == null || !context.mounted || ref.read(activeHostProvider) != host) return;
      ref.read(currentSessionProvider.notifier).select(sessionId);
      if (ref.read(agentConversationCatalogProvider).value != null) {
        ref.read(agentWorkbenchProvider.notifier).showNative(sessionId);
      }
      onClose?.call();
    case DrawerViewAction.newFolder:
      await createFolderFlow(context, ref);
    case DrawerViewAction.manageFolders:
      await showManageFolders(context, onEdit: (folder) => editFolderFlow(context, ref, folder));
    case DrawerViewAction.select:
      ref.read(drawerSelectionProvider.notifier).start();
  }
}

/// 新建文件夹, filing [sessionIds] in it. Returns the new folder's id.
Future<String?> createFolderFlow(
  BuildContext context,
  WidgetRef ref, {
  List<String> sessionIds = const [],
  bool Function()? isCurrent,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final owner = container.read(activeHostProvider);
  var retired = false;
  final subscription = container.listen(activeHostProvider, (_, next) {
    if (next != owner) retired = true;
  });
  bool owned() => !retired && !subscription.closed && (isCurrent?.call() ?? true);
  try {
    final view = ref.read(drawerViewProvider.notifier);
    final draft = await showFolderEditor(context, takenNames: ref.read(drawerViewProvider).folders.map((f) => f.name));
    if (!context.mounted || draft == null || !owned()) return null;
    return await view.createFolder(
      draft.name,
      tint: draft.tint,
      emoji: draft.emoji,
      sessionIds: sessionIds,
      isCurrent: owned,
    );
  } finally {
    subscription.close();
  }
}

/// 编辑 a folder's name and mark.
Future<void> editFolderFlow(BuildContext context, WidgetRef ref, DrawerFolder folder) async {
  final view = ref.read(drawerViewProvider.notifier);
  final draft = await showFolderEditor(
    context,
    initial: folder,
    takenNames: ref.read(drawerViewProvider).folders.where((f) => f.id != folder.id).map((f) => f.name),
  );
  if (draft == null) return;
  await view.updateFolder(folder.id, name: draft.name, tint: () => draft.tint, emoji: () => draft.emoji);
}

/// Long press on a folder: start a chat, edit, or delete the folder.
/// Deleting keeps its conversations; undo puts the folder back.
Future<void> folderActionsFlow(
  BuildContext context,
  WidgetRef ref,
  DrawerFolder folder, {
  VoidCallback? onNewChat,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final owner = container.read(activeHostProvider);
  var retired = false;
  final subscription = container.listen(activeHostProvider, (_, next) {
    if (next != owner) retired = true;
  });
  bool owned() => !retired && !subscription.closed;
  Future<void>? undo;
  try {
    final action = await showFolderActionSheet(context, folder);
    if (!context.mounted || action == null || !owned()) return;
    switch (action) {
      case FolderAction.newChat:
        if (ref.read(drawerViewProvider).byId(folder.id) == null) return;
        final picked = await showAgentLaunchSheet(context);
        if (picked == null || !owned()) return;
        if (!isExternalAgentTab(container.read(agentWorkbenchProvider).activeTab) &&
            container.read(drawerViewProvider).byId(folder.id) != null) {
          container.read(pendingSessionFolderProvider.notifier).select(folder.id);
        }
        onNewChat?.call();
      case FolderAction.edit:
        await editFolderFlow(context, ref, folder);
      case FolderAction.delete:
        Feel.thud();
        final messenger = ScaffoldMessenger.maybeOf(context);
        final view = ref.read(drawerViewProvider.notifier);
        final removed = await view.deleteFolder(folder.id, isCurrent: owned);
        if (removed == null || !owned() || messenger == null || !messenger.mounted) return;
        final notice = messenger.showUndoNotice(
          appL10n.shellFolderDeleted(folder.name),
          undoLabel: appL10n.shellUndo,
          window: const Duration(seconds: 4),
          onUndo: () {
            if (!owned()) return;
            undo = view.restoreFolder(removed.$1, removed.$2, isCurrent: owned);
          },
        );
        await notice.closed;
        // Keep the lease through restore's own await, even if the action closes
        // its Snackbar first. Container disposal closes the subscription itself.
        await undo;
    }
  } finally {
    subscription.close();
  }
}

/// All external member keys in the current workspace scope, including rows
/// inside collapsed folders, so folder counts in [moveToFolderFlow] include
/// collapsed external members.
Set<String> _scopedExternalMemberKeys(
  ProviderContainer container,
  DrawerView view,
  Iterable<SessionSummary> nativeSessions,
) {
  final owner = container.read(verifiedHostPreferenceIdentityProvider);
  if (owner == null || container.read(agentConversationCatalogProvider).value == null) return const {};
  final inputs = container.read(drawerAgentInputsProvider);
  final folderOf = view.folderOf;
  final nativeIds = {for (final s in nativeSessions) s.sessionId};
  final attached = {
    for (final tab in inputs.tabs) ?tab.conversation?.id: ?tab.conversation,
  };
  final byId = {...attached, ...inputs.history};
  final keys = <String>{};
  for (final row in byId.values) {
    if (isDshAgentId(row.agent) || row.archived) continue;
    final key = drawerAgentMemberKey(owner, row.id);
    final hasLead = nativeIds.contains(row.leadId);
    if (!attached.containsKey(row.id) &&
        !agentDrawerIncludesRow(row, filed: folderOf.containsKey(key), hasLead: hasLead)) {
      continue;
    }
    keys.add(key);
  }
  return keys;
}


Future<void> _restoreArchivedExternal(
  AgentWorkbenchController workbench,
  List<AgentConversation> rows, {
  required bool Function() owned,
  required ScaffoldMessengerState messenger,
  required ModalRoute<dynamic>? route,
}) async {
  var failed = false;
  for (final row in rows) {
    if (!owned()) return;
    try {
      await workbench.updateConversation(row.id, archived: false);
      if (!owned()) return;
    } catch (_) {
      if (!owned()) return;
      failed = true;
    }
  }
  if (!failed || !owned()) return;
  bool canShow() => owned() && messenger.mounted && (route?.isCurrent ?? true);
  await publishAfterUndoNotice(messenger, canShow, () {
    messenger.clearSnackBars();
    messenger.removeCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(appL10n.shellRestoreFailed)));
  });
}

/// 移到文件夹 for [ids] (one row, or the multi-select). Ends multi-select
/// once something moved.
///
/// When filing a single external conversation directly from History, Projects,
/// Activity, or a header menu (where the row may be absent from the open
/// drawer's [drawerAgentRowsProvider]), pass [conversation]; [ids] must match
/// `[drawerAgentMemberKey(ownerPref, conversation.id)]` and the row must belong
/// to the current backend and [readListIdentityProvider].
Future<void> moveToFolderFlow(
  BuildContext context,
  WidgetRef ref,
  List<String> ids, {
  AgentConversation? conversation,
}) async {
  if (ids.isEmpty) return;
  final container = ProviderScope.containerOf(context, listen: false);
  final hasExternal = conversation != null || ids.any(isDrawerAgentMember);
  final ownerHost = container.read(activeHostProvider);
  final ownerIdentity = hasExternal ? container.read(readListIdentityProvider) : null;
  final ownerPref = hasExternal ? container.read(verifiedHostPreferenceIdentityProvider) : null;
  final ownerBackend = conversation != null ? container.read(agentConversationBackendProvider) : null;
  if (conversation != null) {
    if (isDshAgentId(conversation.agent) || ownerPref == null || ownerBackend == null) return;
    final expectedKey = drawerAgentMemberKey(ownerPref, conversation.id);
    if (ids.length != 1 || ids.single != expectedKey) return;
    if (!container.read(readListCacheProvider).current(conversation, ownerIdentity, ownerBackend)) return;
  } else if (hasExternal) {
    if (ownerPref == null) return;
    final agentRows = container.read(drawerAgentRowsProvider);
    if (ids.any((id) => isDrawerAgentMember(id) && !agentRows.containsKey(id))) return;
  }
  final chosen = conversation == null ? container.read(drawerSelectionProvider) : null;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final route = ModalRoute.of(context);
  var retired = false;
  final hostChanges = container.listen(activeHostProvider, (_, next) {
    if (next != ownerHost) retired = true;
  });
  final identityChanges = hasExternal
      ? container.listen(readListIdentityProvider, (_, next) {
          if (next != ownerIdentity) retired = true;
        })
      : null;
  final prefChanges = hasExternal
      ? container.listen(verifiedHostPreferenceIdentityProvider, (_, next) {
          if (next != ownerPref) retired = true;
        })
      : null;
  final backendChanges = conversation != null
      ? container.listen(agentConversationBackendProvider, (_, next) {
          if (!identical(next, ownerBackend)) retired = true;
        })
      : null;
  bool owned() {
    if (retired ||
        hostChanges.closed ||
        (identityChanges?.closed ?? false) ||
        (prefChanges?.closed ?? false) ||
        (backendChanges?.closed ?? false)) {
      return false;
    }
    try {
      return !retired &&
          hostChanges.read() == ownerHost &&
          (!hasExternal || (identityChanges!.read() == ownerIdentity && prefChanges!.read() == ownerPref)) &&
          (conversation == null ||
              (identical(backendChanges!.read(), ownerBackend) &&
                  container.read(readListCacheProvider).current(conversation, ownerIdentity, ownerBackend)));
    } on StateError {
      retired = true;
      return false;
    }
  }

  Future<void>? undo;
  try {
    final view = container.read(drawerViewProvider);
    final viewNotifier = container.read(drawerViewProvider.notifier);
    final selection = container.read(drawerSelectionProvider.notifier);
    final folderOf = view.folderOf;
    final homes = {for (final id in ids) folderOf[id]};
    final nativeSessions = container.read(drawerScopeProvider)?.sessions ?? const <SessionSummary>[];
    final listed = {
      for (final s in nativeSessions) s.sessionId,
      ..._scopedExternalMemberKeys(container, view, nativeSessions),
    };
    final pick = await showMoveToFolderSheet(
      context,
      folders: view.folders,
      counts: {for (final f in view.folders) f.id: f.sessionIds.where(listed.contains).length},
      currentFolder: homes.length == 1 ? homes.first : null,
      anyFiled: homes.any((h) => h != null),
    );
    if (!context.mounted || pick == null || !owned()) return;
    if (chosen != null && !identical(container.read(drawerSelectionProvider), chosen)) return;
    if (conversation == null && hasExternal) {
      final currentAgentRows = container.read(drawerAgentRowsProvider);
      if (ids.any((id) => isDrawerAgentMember(id) && !currentAgentRows.containsKey(id))) return;
    }

    String? target;
    Map<String, String?> previous;
    switch (pick) {
      case PickFolder(:final folderId):
        target = folderId;
        previous = await viewNotifier.moveSessions(ids, target, isCurrent: owned);
        if (!owned() || previous.isEmpty) return;
      case PickNoFolder():
        target = null;
        previous = await viewNotifier.moveSessions(ids, target, isCurrent: owned);
        if (!owned() || previous.isEmpty) return;
      case PickNewFolder():
        // The editor files them; undo takes them back out (the folder stays).
        final currentFolders = container.read(drawerViewProvider).folderOf;
        previous = {for (final id in ids) id: currentFolders[id]};
        final id = await createFolderFlow(context, ref, sessionIds: ids, isCurrent: owned);
        if (id == null || !owned()) return;
        target = id;
    }
    if (chosen != null) {
      if (!identical(container.read(drawerSelectionProvider), chosen)) return;
      selection.end();
    }
    if (!owned() || messenger == null || !messenger.mounted || !(route?.isCurrent ?? true)) return;
    final name = target == null ? null : container.read(drawerViewProvider).byId(target)?.name;
    final notice = messenger.showUndoNotice(
      name == null ? appL10n.shellMovedOutOfFolder : appL10n.shellMovedToFolder(name),
      undoLabel: appL10n.shellUndo,
      window: const Duration(seconds: 4),
      onUndo: () {
        if (!owned()) return;
        undo = viewNotifier.restoreAssignments(previous, isCurrent: owned);
      },
    );
    await notice.closed;
    await undo;
  } finally {
    hostChanges.close();
    identityChanges?.close();
    prefChanges?.close();
    backendChanges?.close();
  }
}

/// Bulk 置顶: pins the chosen conversations, or unpins them when all are
/// pinned already.
Future<void> pinSelectionFlow(BuildContext context, WidgetRef ref) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final chosen = container.read(drawerSelectionProvider);
  final ids = chosen?.toList() ?? const [];
  if (ids.isEmpty) return;
  final nativeIds = <String>[];
  final externalKeys = <String>[];
  for (final id in ids) {
    if (isDrawerAgentMember(id)) {
      externalKeys.add(id);
    } else {
      nativeIds.add(id);
    }
  }
  final hasExternal = externalKeys.isNotEmpty;
  final selectedHost = container.read(activeHostProvider);
  final connection = container.read(readListLiveConnectionProvider);
  if (connection == null) return;
  final generation = connection.client.mux.generation;
  final ready = connection.client.mux.lastReadyGenerationNumber;
  final ownerIdentity = hasExternal ? container.read(readListIdentityProvider) : null;
  final ownerPref = hasExternal ? container.read(verifiedHostPreferenceIdentityProvider) : null;
  final agentBackend = hasExternal ? container.read(agentConversationBackendProvider) : null;
  final externalRows = <AgentConversation>[];
  if (hasExternal) {
    if (ownerPref == null || agentBackend == null) return;
    if (container.read(agentConversationManagementProvider).value != true) return;
    final agentRows = container.read(drawerAgentRowsProvider);
    for (final key in externalKeys) {
      final row = agentRows[key];
      if (row == null) return;
      externalRows.add(row);
    }
  }
  final messenger = ScaffoldMessenger.maybeOf(context);
  final route = ModalRoute.of(context);
  final registry = container.read(workspacesProvider.notifier);
  final workbench = hasExternal ? container.read(agentWorkbenchProvider.notifier) : null;
  final selection = container.read(drawerSelectionProvider.notifier);
  final pinned = container.read(workspacesProvider).pinnedSessionIds.toSet();
  final unpin = nativeIds.every(pinned.contains) && externalRows.every((row) => row.pinned);
  // A return to A cannot revive a batch retired while B was selected. Keep
  // ownership independent of the drawer widget, which can close mid-request.
  var retired = false;
  final hostChanges = container.listen(activeHostProvider, (_, next) {
    if (next != selectedHost) retired = true;
  });
  final liveChanges = container.listen(readListLiveConnectionProvider, (_, next) {
    if (!identical(next, connection)) retired = true;
  });
  final identityChanges = hasExternal
      ? container.listen(readListIdentityProvider, (_, next) {
          if (next != ownerIdentity) retired = true;
        })
      : null;
  final prefChanges = hasExternal
      ? container.listen(verifiedHostPreferenceIdentityProvider, (_, next) {
          if (next != ownerPref) retired = true;
        })
      : null;
  final backendChanges = hasExternal
      ? container.listen(agentConversationBackendProvider, (_, next) {
          if (!identical(next, agentBackend)) retired = true;
        })
      : null;
  bool owned() {
    if (retired ||
        hostChanges.closed ||
        liveChanges.closed ||
        (identityChanges?.closed ?? false) ||
        (prefChanges?.closed ?? false) ||
        (backendChanges?.closed ?? false)) {
      return false;
    }
    try {
      final host = hostChanges.read();
      final live = liveChanges.read();
      return !retired &&
          !hostChanges.closed &&
          !liveChanges.closed &&
          host == selectedHost &&
          identical(live, connection) &&
          identical(connection.client.mux.generation, generation) &&
          connection.client.mux.lastReadyGenerationNumber == ready &&
          (!hasExternal ||
              (identityChanges!.read() == ownerIdentity &&
                  prefChanges!.read() == ownerPref &&
                  identical(backendChanges!.read(), agentBackend)));
    } on StateError {
      // A synchronous dependency notification can dispose the scope while a
      // subscription read is flushing. An unavailable owner cannot continue.
      retired = true;
      return false;
    }
  }

  var done = 0;
  var failed = 0;
  try {
    // Pinned last ends up first: preserve the original bottom-up order.
    for (final id in unpin ? nativeIds : nativeIds.reversed.where((id) => !pinned.contains(id))) {
      if (!owned()) return;
      try {
        await (unpin ? registry.unpinSession(id) : registry.pinSession(id));
        if (!owned()) return;
        done++;
      } catch (_) {
        if (!owned()) return;
        failed++;
      }
    }
    for (final row in unpin ? externalRows : externalRows.where((row) => !row.pinned)) {
      if (!owned()) return;
      try {
        await workbench!.updateConversation(row.id, pinned: !unpin);
        if (!owned()) return;
        done++;
      } catch (_) {
        if (!owned()) return;
        failed++;
      }
    }
    if (!owned() || !identical(container.read(drawerSelectionProvider), chosen)) return;
    selection.end();
    // Ending selection may synchronously create a new selection or switch Host.
    if (!owned() ||
        container.read(drawerSelectionProvider) != null ||
        !context.mounted ||
        messenger == null ||
        !messenger.mounted ||
        !(route?.isCurrent ?? true)) {
      return;
    }
    if (done == 0) {
      _toast(messenger, unpin ? appL10n.shellUnpinFailed : appL10n.shellPinFailed);
      return;
    }
    final summary = unpin ? appL10n.shellChatsUnpinned(done) : appL10n.shellChatsPinned(done);
    if (failed > 0) {
      _toast(messenger, '$summary · ${unpin ? appL10n.shellUnpinFailed : appL10n.shellPinFailed}');
      return;
    }
    messenger.showBriefNotice(summary);
  } finally {
    hostChanges.close();
    liveChanges.close();
    identityChanges?.close();
    prefChanges?.close();
    backendChanges?.close();
  }
}

/// Bulk 归档: one undo window for the selected batch; running native work
/// stops when it is archived. External rows are always sent to the host, which
/// alone decides whether a conversation may be archived; its refusal is
/// reported as a user-visible failure.
Future<void> archiveSelectionFlow(BuildContext context, WidgetRef ref) async {
  final selection = ref.read(drawerSelectionProvider);
  final ids = selection?.toList() ?? const <String>[];
  if (ids.isEmpty) return;
  final nativeIds = <String>[];
  final externalKeys = <String>[];
  for (final id in ids) {
    if (isDrawerAgentMember(id)) {
      externalKeys.add(id);
    } else {
      nativeIds.add(id);
    }
  }
  if (externalKeys.isEmpty) {
    final running = {
      for (final s in ref.read(sessionsProvider).value ?? const <SessionSummary>[])
        if (s.running) s.sessionId,
    };
    final text = nativeIds.any(running.contains)
        ? appL10n.shellChatsStoppedArchived(nativeIds.length)
        : appL10n.shellChatsArchived(nativeIds.length);
    final host = ref.read(activeHostProvider);
    final connection = ref.read(activeConnectionProvider).value;
    final generation = connection?.client.mux.generation;
    final readyGeneration = connection?.client.mux.lastReadyGenerationNumber;
    unawaited(scheduleArchiveNotice(context, ref, nativeIds, text));
    // Scheduling clears the current conversation synchronously. A listener may
    // change Host or start a new selection, even with exactly the same IDs.
    if (!context.mounted ||
        ref.read(activeHostProvider) != host ||
        !identical(ref.read(activeConnectionProvider).value, connection) ||
        !identical(connection?.client.mux.generation, generation) ||
        connection?.client.mux.lastReadyGenerationNumber != readyGeneration ||
        !identical(ref.read(drawerSelectionProvider), selection)) {
      return;
    }
    ref.read(drawerSelectionProvider.notifier).end();
    return;
  }

  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final route = ModalRoute.of(context);
  final selectedHost = container.read(activeHostProvider);
  final connection = container.read(readListLiveConnectionProvider);
  final ownerIdentity = container.read(readListIdentityProvider);
  final ownerPref = container.read(verifiedHostPreferenceIdentityProvider);
  final agentBackend = container.read(agentConversationBackendProvider);
  if (connection == null || ownerPref == null || agentBackend == null) return;
  if (container.read(agentConversationManagementProvider).value != true) return;
  final agentRows = container.read(drawerAgentRowsProvider);
  final externalEntries = <({String key, AgentConversation row})>[];
  for (final key in externalKeys) {
    final row = agentRows[key];
    if (row == null) return;
    externalEntries.add((key: key, row: row));
  }
  final generation = connection.client.mux.generation;
  final readyGeneration = connection.client.mux.lastReadyGenerationNumber;
  final workbench = container.read(agentWorkbenchProvider.notifier);

  var retired = false;
  final hostChanges = container.listen(activeHostProvider, (_, next) {
    if (next != selectedHost) retired = true;
  });
  final liveChanges = container.listen(readListLiveConnectionProvider, (_, next) {
    if (!identical(next, connection)) retired = true;
  });
  final identityChanges = container.listen(readListIdentityProvider, (_, next) {
    if (next != ownerIdentity) retired = true;
  });
  final prefChanges = container.listen(verifiedHostPreferenceIdentityProvider, (_, next) {
    if (next != ownerPref) retired = true;
  });
  final backendChanges = container.listen(agentConversationBackendProvider, (_, next) {
    if (!identical(next, agentBackend)) retired = true;
  });
  bool owned() {
    if (retired ||
        hostChanges.closed ||
        liveChanges.closed ||
        identityChanges.closed ||
        prefChanges.closed ||
        backendChanges.closed) {
      return false;
    }
    try {
      return !retired &&
          hostChanges.read() == selectedHost &&
          identical(liveChanges.read(), connection) &&
          identityChanges.read() == ownerIdentity &&
          prefChanges.read() == ownerPref &&
          identical(backendChanges.read(), agentBackend);
    } on StateError {
      retired = true;
      return false;
    }
  }

  bool nativeOwned() =>
      owned() &&
      identical(connection.client.mux.generation, generation) &&
      connection.client.mux.lastReadyGenerationNumber == readyGeneration;

  try {
    final archivedExternal = <AgentConversation>[];
    final failedExternalKeys = <String>[];
    for (final entry in externalEntries) {
      if (!owned()) return;
      try {
        await workbench.updateConversation(entry.row.id, archived: true);
        if (!owned()) return;
        archivedExternal.add(entry.row);
      } on DshRemoteException catch (_) {
        if (!owned()) return;
        failedExternalKeys.add(entry.key);
      } catch (_) {
        if (!owned()) return;
        failedExternalKeys.add(entry.key);
      }
    }
    if (!owned() || !identical(container.read(drawerSelectionProvider), selection)) return;

    if (nativeIds.isEmpty) {
      final selectionNotifier = container.read(drawerSelectionProvider.notifier);
      if (failedExternalKeys.isEmpty) {
        selectionNotifier.end();
      } else if (archivedExternal.isNotEmpty) {
        selectionNotifier.setAll(failedExternalKeys);
      }
      if (!owned() || messenger == null || !messenger.mounted || !(route?.isCurrent ?? true)) return;
      if (archivedExternal.isEmpty) {
        _toast(messenger, appL10n.shellArchiveFailed);
        return;
      }
      final message = failedExternalKeys.isEmpty
          ? appL10n.shellChatsArchived(archivedExternal.length)
          : appL10n.shellChatsArchivedPartial(archivedExternal.length, failedExternalKeys.length);
      Future<void>? undo;
      final notice = messenger.showUndoNotice(
        message,
        undoLabel: appL10n.shellUndo,
        window: SessionsController.archiveUndoWindow,
        onUndo: () {
          if (!owned()) return;
          undo = _restoreArchivedExternal(
            workbench,
            archivedExternal,
            owned: owned,
            messenger: messenger,
            route: route,
          );
        },
      );
      await notice.closed;
      await undo;
      return;
    }

    if (messenger == null || !messenger.mounted || !(route?.isCurrent ?? true)) return;
    final nativeRunning = {
      for (final s in container.read(sessionsProvider).value ?? const <SessionSummary>[])
        if (s.running) s.sessionId,
    };
    final nativeHasRunning = nativeIds.any(nativeRunning.contains);
    final intent = reserveUndoNotice(messenger);
    PendingSessionArchive pending;
    try {
      if (!nativeOwned()) throw StateError('native archive owner changed');
      pending = container.read(sessionsProvider.notifier).scheduleArchive(nativeIds);
    } catch (_) {
      if (!owned()) return;
      if (identical(container.read(drawerSelectionProvider), selection)) {
        container.read(drawerSelectionProvider.notifier).setAll([...nativeIds, ...failedExternalKeys]);
      }
      if (!messenger.mounted || !(route?.isCurrent ?? true)) return;
      if (archivedExternal.isEmpty) {
        bool canShow() => owned() && messenger.mounted && (route?.isCurrent ?? true) && intent.isCurrent;
        await publishAfterUndoNotice(messenger, canShow, () {
          messenger.clearSnackBars();
          messenger.removeCurrentSnackBar();
          messenger.showSnackBar(SnackBar(content: Text(appL10n.shellArchiveFailed)));
        });
        return;
      }
      Future<void>? undo;
      final notice = messenger.showUndoNotice(
        appL10n.shellChatsArchivedPartial(archivedExternal.length, nativeIds.length + failedExternalKeys.length),
        undoLabel: appL10n.shellUndo,
        window: SessionsController.archiveUndoWindow,
        onUndo: () {
          if (!owned()) return;
          undo = _restoreArchivedExternal(
            workbench,
            archivedExternal,
            owned: owned,
            messenger: messenger,
            route: route,
          );
        },
      );
      await notice.closed;
      await undo;
      return;
    }

    if (!pending.owned || !pending.canUndo || !messenger.mounted || !(route?.isCurrent ?? true)) {
      pending.cancel();
      pending.release();
      return;
    }
    final lease = intent.claim(
      identity: pending,
      canUndo: () => pending.canUndo,
      cancel: pending.cancel,
      commit: pending.commitNow,
      windowClosed: pending.windowClosed,
    );
    if (lease == null) {
      pending.release();
      return;
    }
    if (!identical(lease.intent, intent)) return;
    if (!pending.owned ||
        !pending.canUndo ||
        !lease.isCurrent ||
        !intent.isCurrent ||
        !messenger.mounted ||
        !(route?.isCurrent ?? true)) {
      pending.cancel();
      pending.release();
      return;
    }
    if (nativeOwned() && identical(container.read(drawerSelectionProvider), selection)) {
      final selectionNotifier = container.read(drawerSelectionProvider.notifier);
      if (failedExternalKeys.isEmpty) {
        selectionNotifier.end();
      } else {
        selectionNotifier.setAll(failedExternalKeys);
      }
    }
    final plannedCount = nativeIds.length + archivedExternal.length;
    final text = failedExternalKeys.isNotEmpty
        ? appL10n.shellChatsArchivedPartial(plannedCount, failedExternalKeys.length)
        : nativeHasRunning
        ? appL10n.shellChatsStoppedArchived(plannedCount)
        : appL10n.shellChatsArchived(plannedCount);
    Future<void>? externalUndo;
    final notice = messenger.showUndoNotice(
      text,
      undoLabel: appL10n.shellUndo,
      onUndo: () {
        pending.undo();
        if (archivedExternal.isNotEmpty && owned()) {
          externalUndo = _restoreArchivedExternal(
            workbench,
            archivedExternal,
            owned: owned,
            messenger: messenger,
            route: route,
          );
        }
      },
      window: SessionsController.archiveUndoWindow,
    );
    lease.attach(messenger, notice);
    try {
      final result = await pending.done;
      await externalUndo;
      final String? failure;
      if (result == null) {
        if (pending.undone || pending.sent) {
          failure = null;
        } else {
          failure = archivedExternal.isEmpty
              ? appL10n.shellArchiveFailed
              : appL10n.shellChatsArchivedPartial(archivedExternal.length, nativeIds.length + failedExternalKeys.length);
        }
      } else if (result.failed.isEmpty) {
        failure = null;
      } else {
        final totalArchived = result.archived.length + archivedExternal.length;
        final totalFailed = result.failed.length + failedExternalKeys.length;
        failure = totalArchived == 0
            ? appL10n.shellArchiveFailed
            : appL10n.shellChatsArchivedPartial(totalArchived, totalFailed);
      }
      if (failure != null) {
        bool canShow() =>
            messenger.mounted && (route?.isCurrent ?? true) && container.read(activeHostProvider) == selectedHost;
        await publishAfterUndoNotice(messenger, canShow, () {
          messenger.clearSnackBars();
          messenger.removeCurrentSnackBar();
          messenger.showSnackBar(SnackBar(content: Text(failure!)));
        });
      }
    } finally {
      pending.release();
    }
  } finally {
    hostChanges.close();
    liveChanges.close();
    identityChanges.close();
    prefChanges.close();
    backendChanges.close();
  }
}
