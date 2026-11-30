// Permanent deletion is separate from archive and never has an undo window.
import 'dart:async';

import 'package:dsh_client/dsh_client.dart'
    show
        AgentConversation,
        DshCarrierLostException,
        DshClosedException,
        DshHttpException,
        DshProtocolException,
        DshRemoteException,
        DshTransportException,
        SessionSummary;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/agent_conversations_state.dart';
import '../../../state/drawer_view_state.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/session_deletion_state.dart';
import '../../../state/sessions_state.dart';
import '../../common/app_dialog.dart';
import '../../theme/app_icons.dart';
import '../sessions_drawer.dart' show sessionTitle;
import 'agent_drawer_selection.dart';
import 'agent_sidebar_widgets.dart' show agentConversationDisplayTitle;

class _ExternalDeletionBusy extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}

/// Set by [deleteSessionsFlow] only while external conversation deletions are
/// in flight and cleared in its `finally` block; container disposal tears down
/// the provider itself.
final _externalDeletionBusyProvider = NotifierProvider<_ExternalDeletionBusy, bool>(_ExternalDeletionBusy.new);

bool isAnySessionDeletionBusy(WidgetRef ref) =>
    ref.watch(sessionDeletionBusyProvider) || ref.watch(_externalDeletionBusyProvider);

/// A disabled destructive control always explains why it cannot be used.
///
/// Three distinct situations, three different answers: still finding out
/// ("checking" / "temporarily unavailable"), the Host's own refusal, and a
/// deletion that is fine to offer. "Not answered yet" is never reported as
/// "this host does not support it".
String? sessionDeletionDisabledReason(
  BuildContext context, {
  required AsyncValue<SessionDeletionSupport> available,
  required bool busy,
  required Iterable<SessionSummary> sessions,
  required Iterable<String> ids,
  Map<String, AgentConversation>? agentRows,
  bool externalAvailable = true,
}) {
  final l10n = context.l10n;
  if (busy) return l10n.shellDeletingChats;
  final nativeIds = <String>[];
  final externalKeys = <String>[];
  for (final id in ids) {
    if (isDrawerAgentMember(id)) {
      externalKeys.add(id);
    } else {
      nativeIds.add(id);
    }
  }
  if (nativeIds.isNotEmpty || externalKeys.isEmpty) {
    if (available.hasError) return l10n.shellDeleteUnavailable;
    if (available.isLoading) return l10n.shellDeleteChecking;
    // Exhaustive on purpose: a new capability state must decide its copy here,
    // and "not asked yet" can never quietly borrow the Host's refusal.
    final String? capability = switch (available.value) {
      null || SessionDeletionSupport.unknown =>
        // No live connection or no ready mux generation: nothing was asked, so
        // say "try again once connected", not "unsupported".
        l10n.shellDeleteUnavailable,
      SessionDeletionSupport.supported => null,
      SessionDeletionSupport.unsupported => l10n.shellDeleteUnsupported,
    };
    if (capability != null) return capability;
  }
  if (nativeIds.isNotEmpty) {
    final rows = {for (final row in sessions) row.sessionId: row};
    if (nativeIds.any((id) => rows[id] == null)) return l10n.shellDeleteInventoryChanged;
    if (nativeIds.any((id) => rows[id]!.running)) return l10n.shellDeleteRunning;
  }
  if (externalKeys.isNotEmpty) {
    if (!externalAvailable) return l10n.shellDeleteUnavailable;
    if (agentRows == null || externalKeys.any((key) => agentRows[key] == null)) {
      return l10n.shellDeleteInventoryChanged;
    }
  }
  return null;
}

class SessionDeleteTile extends ConsumerWidget {
  const SessionDeleteTile({
    super.key,
    required this.ids,
    required this.onTap,
    required this.owner,
    this.archived = false,
    this.allSessions = false,
  });

  final List<String> ids;
  final VoidCallback onTap;
  final SessionDeletionOwner? owner;

  /// Validate against the live archive instead of the drawer's visible rows.
  final bool archived;

  /// Validate against all active host sessions (e.g. from History or Projects
  /// views when a workspace filter is selected in the main drawer).
  final bool allSessions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scope = ref.watch(drawerScopeProvider);
    final reason = sessionDeletionDisabledReason(
      context,
      available: ref.watch(sessionDeletionAvailableProvider),
      busy: isAnySessionDeletionBusy(ref),
      sessions: archived
          ? ref.read(sessionsProvider.notifier).archivedSessions
          : allSessions
          ? (ref.watch(sessionsProvider).value ?? scope?.sessions ?? const <SessionSummary>[])
          : scope?.sessions ?? const <SessionSummary>[],
      ids: ids,
    );
    final current = owner?.isCurrent(ref) == true;
    final enabled = current && reason == null && (allSessions ? scope?.readOnly != true : scope?.readOnly == false);
    final color = Theme.of(context).colorScheme.error;
    return ListTile(
      key: const ValueKey('session-delete-action'),
      enabled: enabled,
      leading: Icon(AppIcons.delete, color: enabled ? color : null),
      title: Text(context.l10n.shellDeletePermanently, style: TextStyle(color: enabled ? color : null)),
      subtitle: Text(!current ? context.l10n.shellDeleteOwnerChanged : reason ?? context.l10n.shellDeleteNoUndo),
      onTap: enabled ? onTap : null,
    );
  }
}

Future<void> deleteSelectionFlow(BuildContext context, WidgetRef ref) async {
  final chosen = ref.read(drawerSelectionProvider);
  if (chosen == null || chosen.isEmpty) return;
  final owner = captureSessionDeletionOwner(ref);
  if (owner == null) return;
  try {
    await deleteSessionsFlow(context, ref, chosen.toList(), owner: owner, selection: chosen);
  } finally {
    owner.close();
  }
}

/// [owner] must predate every sheet in the intent (including a row's action
/// sheet). Its irrevocable lease prevents A -> B -> A from reviving consent.
Future<void> deleteSessionsFlow(
  BuildContext context,
  WidgetRef ref,
  List<String> ids, {
  required SessionDeletionOwner owner,
  Set<String>? selection,
  bool archived = false,
  bool allSessions = false,
}) async {
  if (ids.isEmpty || !owner.isCurrent(ref)) return;
  final scope = ref.read(drawerScopeProvider);
  if (scope?.readOnly == true || (!allSessions && scope == null)) return;
  final container = ProviderScope.containerOf(context, listen: false);
  final nativeIds = <String>[];
  final externalKeys = <String>[];
  for (final id in ids.toSet()) {
    if (isDrawerAgentMember(id)) {
      externalKeys.add(id);
    } else {
      nativeIds.add(id);
    }
  }
  final hasNative = nativeIds.isNotEmpty;
  final hasExternal = externalKeys.isNotEmpty;
  final rows = archived
      ? ref.read(sessionsProvider.notifier).archivedSessions
      : allSessions
      ? (ref.read(sessionsProvider).value ?? scope?.sessions ?? const <SessionSummary>[])
      : scope!.sessions;
  final initialAgentRows = hasExternal ? ref.read(drawerAgentRowsProvider) : const <String, AgentConversation>{};
  final initialBackend = hasExternal ? ref.read(agentConversationBackendProvider) : null;
  final initialIdentity = hasExternal ? ref.read(readListIdentityProvider) : null;
  final initialPrefOwner = hasExternal ? ref.read(verifiedHostPreferenceIdentityProvider) : null;
  final initialAvailable = hasNative
      ? ref.read(sessionDeletionAvailableProvider)
      : const AsyncData(SessionDeletionSupport.supported);
  final reason = sessionDeletionDisabledReason(
    context,
    available: initialAvailable,
    busy: ref.read(sessionDeletionBusyProvider) || ref.read(_externalDeletionBusyProvider),
    sessions: rows,
    ids: ids,
    agentRows: initialAgentRows,
    externalAvailable: !hasExternal || (initialBackend != null && initialPrefOwner != null),
  );
  if (reason != null) return;

  final titles = <String, String>{for (final row in rows) row.sessionId: sessionTitle(row)};
  final externalIds = <String, String>{};
  if (hasExternal) {
    final knownTitles = ref.read(agentConversationTitlesProvider);
    for (final key in externalKeys) {
      final row = initialAgentRows[key]!;
      externalIds[key] = row.id;
      titles[key] = agentConversationDisplayTitle(
        agent: row.agent,
        conversation: row,
        titleOverride: isPlaceholderAgentConversationTitle(row.title, row.agent) ? knownTitles[row.id] : null,
        l10n: context.l10n,
      );
    }
  }

  var externalRetired = false;
  var vanishedBeforeConfirm = false;
  final identitySub = hasExternal
      ? container.listen(readListIdentityProvider, (_, next) {
          if (next != initialIdentity) externalRetired = true;
        })
      : null;
  final prefSub = hasExternal
      ? container.listen(verifiedHostPreferenceIdentityProvider, (_, next) {
          if (next != initialPrefOwner) externalRetired = true;
        })
      : null;
  final backendSub = hasExternal
      ? container.listen(agentConversationBackendProvider, (_, next) {
          if (!identical(next, initialBackend) || next == null) externalRetired = true;
        })
      : null;
  ProviderSubscription<Map<String, AgentConversation>>? vanishSub;
  if (hasExternal) {
    vanishSub = container.listen(drawerAgentRowsProvider, (_, next) {
      if (externalKeys.any((key) => next[key] == null)) vanishedBeforeConfirm = true;
    });
  }

  bool externalOwned() {
    if (!hasExternal) return true;
    if (externalRetired ||
        (identitySub?.closed ?? true) ||
        (prefSub?.closed ?? true) ||
        (backendSub?.closed ?? true)) {
      return false;
    }
    try {
      return !externalRetired &&
          identitySub!.read() == initialIdentity &&
          prefSub!.read() == initialPrefOwner &&
          identical(backendSub!.read(), initialBackend);
    } on StateError {
      externalRetired = true;
      return false;
    }
  }

  try {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => Consumer(
        builder: (context, ref, _) {
          // Rebuild on capability/connection/external-row changes; confirmation
          // still checks the lease synchronously right before returning consent.
          final available = hasNative
              ? ref.watch(sessionDeletionAvailableProvider)
              : const AsyncData(SessionDeletionSupport.supported);
          final busy = isAnySessionDeletionBusy(ref);
          final scope = ref.watch(drawerScopeProvider);
          final agentRows = hasExternal ? ref.watch(drawerAgentRowsProvider) : const <String, AgentConversation>{};
          final externalReady = hasExternal
              ? identical(ref.watch(agentConversationBackendProvider), initialBackend) &&
                    ref.watch(readListIdentityProvider) == initialIdentity &&
                    ref.watch(verifiedHostPreferenceIdentityProvider) == initialPrefOwner
              : true;
          if (hasExternal && externalKeys.any((key) => agentRows[key] == null)) {
            vanishedBeforeConfirm = true;
          }
          final reason = sessionDeletionDisabledReason(
            context,
            available: available,
            busy: busy,
            sessions: archived
                ? ref.read(sessionsProvider.notifier).archivedSessions
                : allSessions
                ? (ref.watch(sessionsProvider).value ?? scope?.sessions ?? const <SessionSummary>[])
                : scope?.sessions ?? const <SessionSummary>[],
            ids: ids,
            agentRows: agentRows,
            externalAvailable: externalReady,
          );
          final ownerCurrent = owner.isCurrent(ref) && externalOwned();
          final current = ownerCurrent && !vanishedBeforeConfirm;
          final warning = switch ((hasNative, hasExternal)) {
            (true, false) => context.l10n.shellDeleteWarning,
            (false, true) => context.l10n.agentSidebarDeleteConfirmBody,
            _ => [context.l10n.shellDeleteWarning, context.l10n.agentSidebarDeleteConfirmBody].join('\n\n'),
          };
          final bodyText = !ownerCurrent
              ? context.l10n.shellDeleteOwnerChanged
              : vanishedBeforeConfirm
              ? context.l10n.shellDeleteInventoryChanged
              : [warning, ?reason].join('\n\n');
          return AlertDialog(
            key: const ValueKey('session-delete-confirmation'),
            title: Text(
              ids.length == 1
                  ? context.l10n.shellDeleteChatConfirmation(titles[ids.single] ?? ids.single)
                  : context.l10n.shellDeleteChatsConfirmation(ids.length),
            ),
            content: SingleChildScrollView(child: Text(bodyText)),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(context.l10n.commonCancel)),
              FilledButton(
                key: const ValueKey('session-delete-confirm'),
                style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error),
                onPressed: current && reason == null && (allSessions ? scope?.readOnly != true : scope?.readOnly == false)
                    ? () => Navigator.pop(dialog, owner.isCurrent(ref) && externalOwned() && !vanishedBeforeConfirm)
                    : null,
                child: Text(context.l10n.shellDeletePermanently),
              ),
            ],
          );
        },
      ),
    );
    if (!context.mounted || confirmed != true || !owner.isCurrent(ref) || !externalOwned() || vanishedBeforeConfirm) {
      return;
    }
    // Do not reinterpret an old selection as a newly created selection with the
    // same IDs while the confirmation was open.
    if (selection != null && !identical(ref.read(drawerSelectionProvider), selection)) return;
    final externalTargets = <({String key, AgentConversation row})>[];
    if (hasExternal) {
      final liveRows = ref.read(drawerAgentRowsProvider);
      for (final key in externalKeys) {
        final row = liveRows[key];
        if (row == null) return;
        externalTargets.add((key: key, row: row));
      }
    }
    // Pre-confirmation vanish detection ends here: deleting an external row
    // legitimately removes it from drawerAgentRowsProvider during the batch.
    vanishSub?.close();
    vanishSub = null;

    Feel.thud();
    final navigator = Navigator.of(context, rootNavigator: true);
    final progress = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: AlertDialog(
          key: const ValueKey('session-delete-progress'),
          content: Row(
            children: [
              const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 16),
              Expanded(child: Text(context.l10n.shellDeletingChats)),
            ],
          ),
        ),
      ),
    );
    unawaited(navigator.push(progress));
    final deleted = <String>[];
    final failures = <String, String>{};
    var retired = false;
    try {
      var stopExternal = false;
      if (hasNative) {
        try {
          final result = await ref.read(sessionDeletionProvider.notifier).delete(nativeIds, owner: owner);
          if (!context.mounted || result.retired || !owner.isCurrent(ref) || !externalOwned()) {
            retired = true;
          } else {
            deleted.addAll(result.deleted);
            failures.addAll(result.failures);
            stopExternal = result.failures.values.any((code) => code == 'connection-lost' || code == 'protocol-error');
          }
        } catch (_) {
          if (!context.mounted || !owner.isCurrent(ref) || !externalOwned()) {
            retired = true;
          } else {
            for (final id in nativeIds) {
              failures[id] = 'failed';
            }
          }
        }
      }
      if (!retired && externalTargets.isNotEmpty) {
        if (stopExternal) {
          for (final target in externalTargets) {
            failures[target.key] = 'not-attempted';
          }
        } else {
          final workbench = container.read(agentWorkbenchProvider.notifier);
          final drawerView = container.read(drawerViewProvider.notifier);
          var busySet = false;
          try {
            container.read(_externalDeletionBusyProvider.notifier).set(true);
            busySet = true;
            for (var i = 0; i < externalTargets.length; i++) {
              final target = externalTargets[i];
              if (!owner.isCurrent(ref) || !externalOwned()) {
                retired = true;
                break;
              }
              try {
                await workbench.deleteConversation(target.row.id);
                if (!owner.isCurrent(ref) || !externalOwned()) {
                  retired = true;
                  break;
                }
                deleted.add(target.key);
                try {
                  await drawerView.forgetSessions({target.key}, isCurrent: () => owner.current && externalOwned());
                } catch (_) {
                  // A local folder cleanup failure must not relabel an
                  // acknowledged host deletion as failed.
                }
              } catch (error) {
                if (!owner.isCurrent(ref) || !externalOwned()) {
                  retired = true;
                  break;
                }
                if (!deleted.contains(target.key)) {
                  final code = _externalDeletionFailureCode(error);
                  failures[target.key] = code;
                  if (code == 'connection-lost' || code == 'protocol-error') {
                    for (final remaining in externalTargets.skip(i + 1)) {
                      failures[remaining.key] = 'not-attempted';
                    }
                    break;
                  }
                }
              }
            }
          } finally {
            if (busySet) {
              try {
                container.read(_externalDeletionBusyProvider.notifier).set(false);
              } on StateError {
                // Container already disposed.
              }
            }
          }
        }
      }
    } finally {
      // Remove only our own route, never a host switcher's or another dialog.
      if (navigator.mounted && progress.isActive) navigator.removeRoute(progress);
    }
    if (retired || !context.mounted || !owner.isCurrent(ref) || !externalOwned()) return;
    if (selection != null) {
      if (!identical(ref.read(drawerSelectionProvider), selection)) return;
      final notifier = ref.read(drawerSelectionProvider.notifier);
      if (failures.isEmpty) {
        notifier.end();
      } else {
        // Successful rows disappear only after server acknowledgement. Failed
        // rows stay selected so they can be inspected or explicitly retried.
        notifier.setAll(failures.keys);
      }
      if (!context.mounted || !owner.isCurrent(ref) || !externalOwned()) return;
      final current = ref.read(drawerSelectionProvider);
      final selectionChanged = failures.isEmpty
          ? current != null
          : current == null || current.length != failures.length || !current.containsAll(failures.keys);
      if (selectionChanged) return;
    }
    if (failures.isEmpty) {
      if (deleted.isEmpty) return;
      _showDeletionReceipt(context, deleted.length);
      return;
    }
    await showAppDialog<void>(
      context: context,
      builder: (dialog) => AlertDialog(
        key: const ValueKey('session-delete-failures'),
        title: Text(context.l10n.shellDeletePartial(deleted.length, failures.length)),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final entry in failures.entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    '${titles[entry.key] ?? externalIds[entry.key] ?? entry.key}\n${externalIds[entry.key] ?? entry.key}\n${sessionDeletionFailureText(context, entry.value)} (${entry.value})',
                  ),
                ),
            ],
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(dialog), child: Text(context.l10n.commonDone))],
      ),
    );
  } finally {
    vanishSub?.close();
    identitySub?.close();
    prefSub?.close();
    backendSub?.close();
  }
}

String _externalDeletionFailureCode(Object error) => switch (error) {
  DshRemoteException(:final code) => switch (code) {
    'conversation-not-found' || 'not-found' => 'not-found',
    'conversation-active' || 'session-active' => 'session-active',
    'unavailable' || 'host-unavailable' || 'agent-conversations-unavailable' => 'unavailable',
    'busy' => 'busy',
    _ => 'failed',
  },
  DshProtocolException() => 'protocol-error',
  DshHttpException() ||
  DshTransportException() ||
  DshCarrierLostException() ||
  DshClosedException() => 'connection-lost',
  _ => 'failed',
};

// This receipt belongs at the top: a bottom snackbar covers the composer
// as soon as the person closes the drawer to continue chatting.
void _showDeletionReceipt(BuildContext context, int count) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger
    ..clearMaterialBanners()
    ..removeCurrentMaterialBanner();
  var current = true;
  late final ScaffoldFeatureController<MaterialBanner, MaterialBannerClosedReason> receipt;
  void close() {
    if (current && messenger.mounted) receipt.close();
  }

  receipt = messenger.showMaterialBanner(
    MaterialBanner(
      content: _DeletionReceiptText(text: context.l10n.shellChatsDeleted(count), onTimeout: close),
      actions: [TextButton(onPressed: close, child: Text(context.l10n.commonClose))],
    ),
  );
  unawaited(receipt.closed.then((_) => current = false));
}

class _DeletionReceiptText extends StatefulWidget {
  const _DeletionReceiptText({required this.text, required this.onTimeout});

  final String text;
  final VoidCallback onTimeout;

  @override
  State<_DeletionReceiptText> createState() => _DeletionReceiptTextState();
}

class _DeletionReceiptTextState extends State<_DeletionReceiptText> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(seconds: 4), widget.onTimeout);
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Text(widget.text);
}

String sessionDeletionFailureText(BuildContext context, String code) => switch (code) {
  'session-active' => context.l10n.shellDeleteRunning,
  'session-related' => context.l10n.shellDeleteRelated,
  'writer-held' => context.l10n.shellDeleteWriterHeld,
  'not-found' => context.l10n.shellDeleteNotFound,
  'unavailable' => context.l10n.shellDeleteUnavailable,
  'connection-lost' => context.l10n.shellDeleteConnectionLost,
  'busy' => context.l10n.shellDeletingChats,
  'archive-pending' => context.l10n.shellDeleteArchivePending,
  'inventory-changed' => context.l10n.shellDeleteInventoryChanged,
  'protocol-error' => context.l10n.shellDeleteProtocolError,
  'not-attempted' => context.l10n.shellDeleteNotAttempted,
  _ => context.l10n.shellDeleteFailed,
};
