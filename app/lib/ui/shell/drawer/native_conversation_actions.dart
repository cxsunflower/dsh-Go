import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_conversations_state.dart';
import '../../../state/drawer_view_state.dart';
import '../../../state/hosts_state.dart';
import '../../../state/read_list_cache.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/session_deletion_state.dart';
import '../../../state/sessions_state.dart';
import '../../../state/workspaces_state.dart';
import '../../common/app_sheet.dart';
import '../../share/share_entry.dart';
import '../../theme/app_icons.dart';
import '../../workspace/text_prompt.dart';
import '../sessions_drawer.dart' show sessionTitle;
import 'archive_notice.dart';
import 'drawer_actions.dart';
import 'session_deletion.dart';

/// Host, read-list identity and live client a row was *rendered* under.
///
/// Long-press callbacks outlive the build that produced their row. Capturing
/// this at render time lets invocation refuse a callback whose row came from an
/// earlier host / account / connection, even when the current one happens to
/// list a session with the same id.
@immutable
class NativeActionsOwner {
  const NativeActionsOwner({required this.host, required this.identity, required this.client});

  final HostRef host;
  final ReadListIdentity? identity;

  /// `HostConnection.client` at render time; null when offline.
  final Object? client;

  @override
  bool operator ==(Object other) =>
      other is NativeActionsOwner &&
      host == other.host &&
      identity == other.identity &&
      identical(client, other.client);

  @override
  int get hashCode => Object.hash(host, identity, client);
}

/// Captures the owner right now — for callers whose callback has no rendered
/// snapshot (e.g. a list that re-reads its scope on every build).
NativeActionsOwner captureNativeActionsOwner(WidgetRef ref) => NativeActionsOwner(
  host: ref.read(activeHostProvider),
  identity: ref.read(readListIdentityProvider),
  client: ref.read(readListLiveConnectionProvider)?.client,
);

/// Whether the host, identity and connection that [owner] was rendered under
/// are still the live ones.
bool isNativeActionsOwnerCurrent(WidgetRef ref, NativeActionsOwner owner) =>
    ref.read(activeHostProvider) == owner.host &&
    ref.read(readListIdentityProvider) == owner.identity &&
    identical(ref.read(readListLiveConnectionProvider)?.client, owner.client);

/// The live inventory row for [sessionId], active first, then archived.
///
/// DSH rows in History / Projects / Activity often carry only the native id:
/// resolving it here keeps their actions native instead of falling back to the
/// external sheet, which has nothing to offer for a DSH conversation.
({SessionSummary session, bool archived})? resolveNativeSessionActionRow(WidgetRef ref, String sessionId) {
  if (sessionId.isEmpty) return null;
  for (final row in ref.read(sessionsProvider).value ?? const <SessionSummary>[]) {
    if (row.sessionId == sessionId) return (session: row, archived: false);
  }
  for (final row in ref.read(sessionsProvider.notifier).archivedSessions) {
    if (row.sessionId == sessionId) return (session: row, archived: true);
  }
  return null;
}

/// Whether [row] is still a target of the active host's current read lists, so
/// a long-press that outlived its inventory page must not open actions against
/// a session that has gone (or a row offered by a previous owner).
///
/// Membership in the session list is the authority; daemon-side `archived` rows
/// live in the separate archive inventory. Both are only trusted when the list
/// is the *current* host/identity/client snapshot at invocation — a missing or
/// stale inventory proves nothing, so a callback that outlived it must not act.
bool isNativeSessionActionTargetCurrent(
  WidgetRef ref,
  SessionSummary row, {
  bool archived = false,
  NativeActionsOwner? owner,
}) => isNativeSessionIdActionTargetCurrent(ref, row.sessionId, archived: archived, owner: owner);

/// [isNativeSessionActionTargetCurrent] by id, for callers that only hold the
/// native id from a history row.
bool isNativeSessionIdActionTargetCurrent(
  WidgetRef ref,
  String sessionId, {
  bool archived = false,
  NativeActionsOwner? owner,
}) {
  if (owner != null && !isNativeActionsOwnerCurrent(ref, owner)) return false;
  final live = ref.read(sessionsProvider).value;
  // No authoritative inventory at invocation: nothing proves the row still
  // belongs to this host, and acting on it would mutate whatever the new owner
  // lists under the same id.
  if (live == null) return false;
  final identity = ref.read(readListIdentityProvider);
  final cache = ref.read(readListCacheProvider);
  if (!cache.current(live, identity, ref.read(readListLiveConnectionProvider)?.client)) return false;
  if (archived) {
    return ref.read(sessionsProvider.notifier).archivedSessions.any((s) => s.sessionId == sessionId);
  }
  return live.any((s) => s.sessionId == sessionId);
}

Future<void> showNativeConversationActions(
  BuildContext context,
  WidgetRef ref,
  SessionSummary s, {
  bool allSessions = false,
  bool archived = false,
  bool allowSelection = false,
  NativeActionsOwner? owner,
}) async {
  // A callback rendered for an earlier owner must not reach the sheet at all.
  if (owner != null && !isNativeActionsOwnerCurrent(ref, owner)) return;
  // Consent belongs to the host/generation present before the action sheet.
  final deletionOwner = captureSessionDeletionOwner(ref);
  try {
    await _showOwnedActions(
      context,
      ref,
      s,
      deletionOwner,
      allSessions: allSessions,
      archived: archived,
      allowSelection: allowSelection,
    );
  } finally {
    deletionOwner?.close();
  }
}

/// Stable per-row keys for the "native session unavailable" sheet.
ValueKey<String> nativeConversationUnavailableKey(String id) => ValueKey<String>('native-conv-unavailable-$id');
ValueKey<String> nativeConversationRefreshKey(String id) => ValueKey<String>('native-conv-refresh-$id');

/// Explains a row whose native session is gone from the live inventory (host
/// restart, stale page) and offers a non-destructive refresh.
///
/// Long-press must never drop straight into a permanent-delete confirmation for
/// a session the host no longer lists; removal stays with the row's explicit
/// delete affordance.
Future<void> showNativeConversationUnavailable(
  BuildContext context,
  WidgetRef ref, {
  required String title,
  required String conversationId,
  Key Function(String id)? unavailableKey,
  Key Function(String id)? refreshKey,
}) async {
  final host = ref.read(activeHostProvider);
  final identity = ref.read(readListIdentityProvider);
  final action = await showAppSheet<String>(
    context,
    builder: (sheet) => SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHeader(title),
          SheetGroup(
            children: [
              ListTile(
                key: (unavailableKey ?? nativeConversationUnavailableKey)(conversationId),
                enabled: false,
                leading: const Icon(AppIcons.offline),
                title: Text(sheet.l10n.agentCliUnavailable),
              ),
              ListTile(
                key: (refreshKey ?? nativeConversationRefreshKey)(conversationId),
                leading: const Icon(AppIcons.retry),
                title: Text(sheet.l10n.commonRetry),
                onTap: () => Navigator.pop(sheet, 'refresh'),
              ),
            ],
          ),
          const SizedBox(height: 12),
        ],
      ),
    ),
  );
  if (action != 'refresh' ||
      !context.mounted ||
      ref.read(activeHostProvider) != host ||
      ref.read(readListIdentityProvider) != identity) {
    return;
  }
  ref.invalidate(agentConversationHistoryProvider);
  await ref.read(sessionsProvider.notifier).refresh();
}

/// Actions for a DSH conversation row that may not carry a live
/// [SessionSummary] (History, Projects, Activity rows built from host history).
///
/// Resolves the row's native session from the current inventory (active first,
/// then archived) and opens the shared native sheet. When the host no longer
/// lists it, shows [showNativeConversationUnavailable] rather than the external
/// sheet: that sheet refuses every mutation for a DSH conversation with no open
/// tab, so it would render a title over an empty group.
Future<void> showDshConversationActions(
  BuildContext context,
  WidgetRef ref, {
  required String title,
  required String conversationId,
  Iterable<String?> candidateNativeIds = const [],
  NativeActionsOwner? owner,
  bool allSessions = true,
  bool allowSelection = false,
  Key Function(String id)? unavailableKey,
  Key Function(String id)? refreshKey,
}) async {
  if (owner != null && !isNativeActionsOwnerCurrent(ref, owner)) return;
  ({SessionSummary session, bool archived})? found;
  for (final id in [...candidateNativeIds, conversationId]) {
    final candidate = id?.trim();
    if (candidate == null || candidate.isEmpty) continue;
    found = resolveNativeSessionActionRow(ref, candidate);
    if (found != null) break;
  }
  if (found == null ||
      !isNativeSessionActionTargetCurrent(ref, found.session, archived: found.archived, owner: owner)) {
    await showNativeConversationUnavailable(
      context,
      ref,
      title: title,
      conversationId: conversationId,
      unavailableKey: unavailableKey,
      refreshKey: refreshKey,
    );
    return;
  }
  await showNativeConversationActions(
    context,
    ref,
    found.session,
    allSessions: allSessions,
    archived: found.archived,
    allowSelection: allowSelection,
    owner: owner,
  );
}

Future<void> _showOwnedActions(
  BuildContext context,
  WidgetRef ref,
  SessionSummary s,
  SessionDeletionOwner? deletionOwner, {
  required bool allSessions,
  required bool archived,
  required bool allowSelection,
}) async {
  final host = ref.read(activeHostProvider);
  final identity = ref.read(readListIdentityProvider);
  bool current() =>
      context.mounted &&
      ref.read(activeHostProvider) == host &&
      ref.read(readListIdentityProvider) == identity &&
      (deletionOwner?.isCurrent(ref) ?? true);
  final title = sessionTitle(s);
  final workspaces = ref.read(workspacesProvider);
  final pinned = workspaces.pinnedSessionIds.contains(s.sessionId);
  final inFolder = ref.read(drawerViewProvider).folderOf.containsKey(s.sessionId);
  final action = await showAppSheet<String>(
    context,
    isScrollControlled: true,
    builder: (sheet) => SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * 0.8),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SheetHeader(title),
              SheetGroup(
                children: [
                  // Pinning lives in the host's workspace registry.
                  if (workspaces.ready && !archived)
                    ListTile(
                      leading: Icon(pinned ? AppIcons.pinActive : AppIcons.pin),
                      title: Text(pinned ? context.l10n.shellUnpin : context.l10n.commonPin),
                      onTap: () => Navigator.pop(sheet, pinned ? 'unpin' : 'pin'),
                    ),
                  ListTile(
                    leading: const Icon(AppIcons.rename),
                    title: Text(context.l10n.commonRename),
                    onTap: () => Navigator.pop(sheet, 'rename'),
                  ),
                  ListTile(
                    leading: const Icon(AppIcons.moveToFolder),
                    title: Text(inFolder ? context.l10n.shellMoveToOtherFolder : context.l10n.shellMoveToFolder),
                    onTap: () => Navigator.pop(sheet, 'folder'),
                  ),
                  ListTile(
                    leading: const Icon(AppIcons.share),
                    title: Text(context.l10n.commonShare),
                    onTap: () => Navigator.pop(sheet, 'share'),
                  ),
                  if (allowSelection)
                    ListTile(
                      leading: const Icon(AppIcons.multiSelect),
                      title: Text(context.l10n.shellMultiSelect),
                      onTap: () => Navigator.pop(sheet, 'select'),
                    ),
                  ListTile(
                    leading: const Icon(AppIcons.archive),
                    title: Text(archived ? context.l10n.shellRestoreChat : context.l10n.shellArchive),
                    subtitle: archived ? null : Text(context.l10n.shellArchiveStopsTurn),
                    onTap: () => Navigator.pop(sheet, archived ? 'restore' : 'archive'),
                  ),
                  SessionDeleteTile(
                    ids: [s.sessionId],
                    owner: deletionOwner,
                    archived: archived,
                    allSessions: allSessions,
                    onTap: () {
                      if (deletionOwner?.isCurrent(ref) == true) Navigator.pop(sheet, 'delete');
                    },
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    ),
  );
  if (!context.mounted || !current() || action == null) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  switch (action) {
    case 'pin' || 'unpin':
      try {
        final notifier = ref.read(workspacesProvider.notifier);
        await (action == 'pin' ? notifier.pinSession(s.sessionId) : notifier.unpinSession(s.sessionId));
      } catch (_) {
        messenger?.showSnackBar(
          SnackBar(content: Text(action == 'pin' ? appL10n.shellPinFailed : appL10n.shellUnpinFailed)),
        );
      }
    case 'share':
      await shareConversation(context, s.sessionId);
    case 'folder':
      await moveToFolderFlow(context, ref, [s.sessionId]);
    case 'select':
      ref.read(drawerSelectionProvider.notifier).start(s.sessionId);
    case 'rename':
      final next = await _askTitle(context, s.title?.trim() ?? '');
      if (!current() || next == null || next.isEmpty || next == s.title) return;
      try {
        await ref.read(sessionsProvider.notifier).rename(s.sessionId, next);
        if (current()) ref.invalidate(agentConversationHistoryProvider);
      } catch (_) {
        messenger?.showSnackBar(SnackBar(content: Text(appL10n.shellRenameFailed)));
      }
    case 'delete':
      if (deletionOwner != null && deletionOwner.isCurrent(ref)) {
        await deleteSessionsFlow(
          context,
          ref,
          [s.sessionId],
          owner: deletionOwner,
          archived: archived,
          allSessions: allSessions,
        );
      }
    case 'restore':
      try {
        await ref.read(sessionsProvider.notifier).unarchive(s.sessionId);
        if (current()) ref.invalidate(agentConversationHistoryProvider);
      } catch (_) {
        if (current()) messenger?.showSnackBar(SnackBar(content: Text(appL10n.shellRestoreFailed)));
      }
    case 'archive':
      unawaited(
        scheduleArchiveNotice(context, ref, [
          s.sessionId,
        ], s.running ? appL10n.shellChatStoppedArchived(title) : appL10n.shellChatArchived(title)),
      );
  }
}

Future<String?> _askTitle(BuildContext context, String initial) {
  return showTextPrompt(
    context,
    title: context.l10n.shellRenameChat,
    initial: initial,
    hint: context.l10n.shellChatTitle,
    maxLength: 80,
  );
}