// Shared native-parity action sheet for external agent conversations and
// unsent workbench drafts. Used by MixedConversationList, AgentConversationView
// (Chat and CLI headers), AgentHistoryView, AgentProjectsView, and
// AgentActivityView.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../share_code/conversation_share.dart';
import '../../state/agent_conversations_state.dart';
import '../../state/chat_state.dart';
import '../../state/drawer_view_state.dart';
import '../../state/hosts_state.dart';
import '../../state/read_list_cache.dart';
import '../../state/read_list_identity.dart';
import '../../state/sessions_state.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/undo_notice_window.dart';
import '../share/share_content.dart' show shareableItems;
import '../share/share_panel.dart';
import '../shell/drawer/agent_drawer_selection.dart';
import '../shell/drawer/agent_sidebar_widgets.dart' show isDshAgentId;
import '../shell/drawer/drawer_actions.dart' show moveToFolderFlow;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../workspace/text_prompt.dart';
import 'collaboration_sheets.dart' show describeCollaborationError;

// Preserved sheet & action keys shared with MixedConversationList.
const agentConversationActionSheetKey = ValueKey<String>('mixed-agent-action-sheet');
const agentConversationActionPinKey = ValueKey<String>('agent-conv-action-pin');
const agentConversationActionRenameKey = ValueKey<String>('agent-conv-action-rename');
const agentConversationActionFolderKey = ValueKey<String>('agent-conv-action-folder');
const agentConversationActionShareKey = ValueKey<String>('agent-conv-action-share');
const agentConversationActionSelectKey = ValueKey<String>('agent-conv-action-select');
const agentConversationActionSwitchChatKey = ValueKey<String>('mixed-agent-action-chat');
const agentConversationActionSwitchCliKey = ValueKey<String>('mixed-agent-action-cli');
const agentConversationActionArchiveKey = ValueKey<String>('agent-conv-action-archive');
const agentConversationActionCloseTabKey = ValueKey<String>('mixed-agent-action-close');
const agentConversationActionDeleteKey = ValueKey<String>('mixed-agent-action-delete');
const agentConversationActionDeleteConfirmDialogKey = ValueKey<String>('mixed-agent-delete-confirmation');
const agentConversationActionDeleteConfirmButtonKey = ValueKey<String>('mixed-agent-delete-confirm');

/// Opens the shared native-parity action sheet for an external agent
/// conversation or unsent workbench draft.
///
/// Captures irrevocable host / read-list identity / preference-owner / backend
/// fences before opening any UI and re-checks them across every await so host
/// or account switches can never apply stale mutations.
Future<void> showAgentConversationActions(
  BuildContext context,
  WidgetRef ref, {
  required String title,
  AgentConversation? conversation,
  AgentConversationTab? tab,
  VoidCallback? onCloseDrawer,
  bool allowSelection = false,
}) async {
  if (tab == null && conversation == null) return;

  final container = ProviderScope.containerOf(context, listen: false);
  final ownerHost = container.read(activeHostProvider);
  final ownerIdentity = container.read(readListIdentityProvider);
  final ownerPref = container.read(verifiedHostPreferenceIdentityProvider);
  final ownerBackend = container.read(agentConversationBackendProvider);
  final messenger = ScaffoldMessenger.maybeOf(context);
  final route = ModalRoute.of(context);

  var retired = false;
  final hostSub = container.listen(activeHostProvider, (_, next) {
    if (next != ownerHost) retired = true;
  });
  final identitySub = container.listen(readListIdentityProvider, (_, next) {
    if (next != ownerIdentity) retired = true;
  });
  final prefSub = container.listen(verifiedHostPreferenceIdentityProvider, (_, next) {
    if (next != ownerPref) retired = true;
  });
  final backendSub = container.listen(agentConversationBackendProvider, (_, next) {
    if (!identical(next, ownerBackend)) retired = true;
  });

  bool owned() {
    if (retired || hostSub.closed || identitySub.closed || prefSub.closed || backendSub.closed) {
      return false;
    }
    try {
      return !retired &&
          hostSub.read() == ownerHost &&
          identitySub.read() == ownerIdentity &&
          prefSub.read() == ownerPref &&
          identical(backendSub.read(), ownerBackend);
    } on StateError {
      retired = true;
      return false;
    }
  }

  AgentConversationTab? liveTabFor(AgentConversationTab? source) {
    if (source == null) return null;
    for (final candidate in container.read(agentWorkbenchProvider).tabs) {
      if (candidate.key == source.key) return candidate;
    }
    return null;
  }

  try {
    // A long-press callback can outlive the host/account that produced the row.
    // Reject a row stamped by a different owner instead of capturing the new one.
    if (conversation != null &&
        !container.read(readListCacheProvider).current(conversation, ownerIdentity, ownerBackend)) {
      return;
    }
    // A closed or replaced tab is not a target: look it up live, never fall back
    // to the caller's stale snapshot.
    final initialTab = tab == null ? null : liveTabFor(tab);
    if (tab != null && initialTab == null) return;
    final initialConv = conversation ?? initialTab?.conversation;
    if (initialTab == null && initialConv == null) return;

    final agentId = initialConv?.agent ?? initialTab!.agent;
    final isDsh = isDshAgentId(agentId);
    final isExternalConv = initialConv != null && !isDsh;
    final isDraft = initialConv == null && initialTab != null;
    final archived = initialConv?.archived == true;
    final pinned = initialConv?.pinned == true;
    final memberKey = ownerPref != null && isExternalConv && !archived
        ? drawerAgentMemberKey(ownerPref, initialConv.id)
        : null;

    final action = await showAppSheet<String>(
      context,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        key: agentConversationActionSheetKey,
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * 0.8),
          child: SingleChildScrollView(
            child: Consumer(
              builder: (sheet, sheetRef, _) {
                final l10n = sheet.l10n;
                final errorColor = Theme.of(sheet).colorScheme.error;
                final canManage = sheetRef.watch(agentConversationManagementProvider).value == true;
                final catalog = sheetRef.watch(agentConversationCatalogProvider).value ?? const <AgentConversationAgent>[];
                AgentConversationAgent? agentSpec;
                for (final candidate in catalog) {
                  if (candidate.id == agentId) {
                    agentSpec = candidate;
                    break;
                  }
                }
                final inFolder = memberKey != null && sheetRef.watch(drawerViewProvider).folderOf.containsKey(memberKey);
                final inDrawerRows =
                    memberKey != null && sheetRef.watch(drawerAgentRowsProvider).containsKey(memberKey);

                final canPin = isExternalConv && canManage && !archived;
                final canRename = isDraft || (isExternalConv && canManage);
                final canMoveToFolder = memberKey != null;
                final canShare = isExternalConv;
                final canSelect = allowSelection && memberKey != null && inDrawerRows;
                final canChat = initialTab != null && !isDsh && (agentSpec?.chat ?? true);
                final canCli = initialTab != null && !isDsh && (agentSpec?.cli ?? false);
                final canArchiveOrRestore = isExternalConv && canManage;
                final canCloseTab = initialTab != null;
                final canDelete = isExternalConv;

                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SheetHeader(title),
                    SheetGroup(
                      children: [
                        if (canPin)
                          ListTile(
                            key: agentConversationActionPinKey,
                            leading: Icon(pinned ? AppIcons.pinActive : AppIcons.pin),
                            title: Text(pinned ? l10n.shellUnpin : l10n.commonPin),
                            onTap: () => Navigator.pop(sheet, pinned ? 'unpin' : 'pin'),
                          ),
                        if (canRename)
                          ListTile(
                            key: agentConversationActionRenameKey,
                            leading: const Icon(AppIcons.rename),
                            title: Text(l10n.commonRename),
                            onTap: () => Navigator.pop(sheet, 'rename'),
                          ),
                        if (canMoveToFolder)
                          ListTile(
                            key: agentConversationActionFolderKey,
                            leading: const Icon(AppIcons.moveToFolder),
                            title: Text(inFolder ? l10n.shellMoveToOtherFolder : l10n.shellMoveToFolder),
                            onTap: () => Navigator.pop(sheet, 'folder'),
                          ),
                        if (canShare)
                          ListTile(
                            key: agentConversationActionShareKey,
                            leading: const Icon(AppIcons.share),
                            title: Text(l10n.commonShare),
                            onTap: () => Navigator.pop(sheet, 'share'),
                          ),
                        if (canSelect)
                          ListTile(
                            key: agentConversationActionSelectKey,
                            leading: const Icon(AppIcons.multiSelect),
                            title: Text(l10n.shellMultiSelect),
                            onTap: () => Navigator.pop(sheet, 'select'),
                          ),
                        if (canChat && initialTab.surface != 'chat')
                          ListTile(
                            key: agentConversationActionSwitchChatKey,
                            leading: const Icon(AppIcons.chat),
                            title: Text(l10n.agentSidebarSwitchToChat),
                            onTap: () => Navigator.pop(sheet, 'chat'),
                          ),
                        if (canCli && initialTab.surface != 'cli')
                          ListTile(
                            key: agentConversationActionSwitchCliKey,
                            leading: const Icon(AppIcons.terminal),
                            title: Text(l10n.agentSidebarSwitchToCli),
                            onTap: () => Navigator.pop(sheet, 'cli'),
                          ),
                        if (canArchiveOrRestore)
                          ListTile(
                            key: agentConversationActionArchiveKey,
                            leading: const Icon(AppIcons.archive),
                            title: Text(archived ? l10n.shellRestoreChat : l10n.shellArchive),
                            onTap: () => Navigator.pop(sheet, archived ? 'restore' : 'archive'),
                          ),
                        if (canCloseTab)
                          ListTile(
                            key: agentConversationActionCloseTabKey,
                            leading: const Icon(AppIcons.close),
                            title: Text(l10n.agentSidebarCloseTabOnly),
                            subtitle: Text(l10n.agentSidebarCloseTabNotice),
                            onTap: () => Navigator.pop(sheet, 'close'),
                          ),
                        if (canDelete)
                          ListTile(
                            key: agentConversationActionDeleteKey,
                            leading: Icon(AppIcons.delete, color: errorColor),
                            title: Text(l10n.agentSidebarDeleteAction, style: TextStyle(color: errorColor)),
                            subtitle: Text(l10n.shellDeleteNoUndo),
                            onTap: () => Navigator.pop(sheet, 'delete'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );

    if (!context.mounted || !owned() || action == null) return;

    final workbench = container.read(agentWorkbenchProvider.notifier);

    switch (action) {
      case 'pin' || 'unpin':
        if (!isExternalConv) return;
        try {
          await workbench.updateConversation(initialConv.id, pinned: action == 'pin');
        } catch (_) {
          if (!context.mounted || !owned()) return;
          _showSnack(messenger, action == 'pin' ? appL10n.shellPinFailed : appL10n.shellUnpinFailed);
        }

      case 'rename':
        final initialText = _initialRenameText(
          container: container,
          isDraft: isDraft,
          tab: initialTab,
          conversation: initialConv,
        );
        final next = await showTextPrompt(
          context,
          title: context.l10n.shellRenameChat,
          initial: initialText,
          hint: context.l10n.shellChatTitle,
          maxLength: 80,
        );
        if (!context.mounted || !owned() || next == null || next.isEmpty || next == initialText) return;
        if (isDraft) {
          final currentTab = liveTabFor(initialTab);
          if (currentTab == null) return;
          if (currentTab.conversation == null) {
            workbench.renameDraft(currentTab.key, next);
          } else if (container.read(agentConversationManagementProvider).value == true) {
            try {
              await workbench.updateConversation(currentTab.conversation!.id, title: next);
            } catch (_) {
              if (!context.mounted || !owned()) return;
              _showSnack(messenger, appL10n.shellRenameFailed);
            }
          }
          return;
        }
        if (!isExternalConv) return;
        try {
          await workbench.updateConversation(initialConv.id, title: next);
        } catch (_) {
          if (!context.mounted || !owned()) return;
          _showSnack(messenger, appL10n.shellRenameFailed);
        }

      case 'folder':
        if (memberKey == null || !isExternalConv) return;
        // Binding the conversation lets history / projects / activity rows
        // (absent from the open drawer) still file themselves.
        await moveToFolderFlow(context, ref, [memberKey], conversation: initialConv);

      case 'share':
        if (!isExternalConv) return;
        await _shareExternalConversation(
          context,
          container,
          title: title,
          conversation: initialConv,
          backend: ownerBackend,
          owned: owned,
          messenger: messenger,
        );

      case 'select':
        if (!allowSelection || memberKey == null) return;
        if (!container.read(drawerAgentRowsProvider).containsKey(memberKey)) return;
        container.read(drawerSelectionProvider.notifier).start(memberKey);

      case 'chat':
        final currentTab = liveTabFor(initialTab);
        if (currentTab == null) return;
        workbench.setSurface(currentTab.key, 'chat');
        workbench.activate(currentTab.key);
        onCloseDrawer?.call();

      case 'cli':
        final currentTab = liveTabFor(initialTab);
        if (currentTab == null) return;
        workbench.setSurface(currentTab.key, 'cli');
        workbench.activate(currentTab.key);
        onCloseDrawer?.call();

      case 'archive':
        if (!isExternalConv) return;
        try {
          await workbench.updateConversation(initialConv.id, archived: true);
        } catch (error) {
          if (!context.mounted || !owned()) return;
          final detail = describeCollaborationError(error);
          _showSnack(messenger, detail.isEmpty ? appL10n.shellArchiveFailed : detail);
          return;
        }
        if (!owned() || messenger == null || !messenger.mounted || !(route?.isCurrent ?? true)) return;
        Future<void>? undo;
        final notice = messenger.showUndoNotice(
          appL10n.shellChatArchived(title),
          undoLabel: appL10n.shellUndo,
          window: SessionsController.archiveUndoWindow,
          onUndo: () {
            if (!owned()) return;
            undo = _undoExternalArchive(
              workbench,
              initialConv.id,
              owned: owned,
              messenger: messenger,
              route: route,
            );
          },
        );
        await notice.closed;
        await undo;

      case 'restore':
        if (!isExternalConv) return;
        try {
          await workbench.updateConversation(initialConv.id, archived: false);
        } catch (error) {
          if (!context.mounted || !owned()) return;
          final detail = describeCollaborationError(error);
          _showSnack(messenger, detail.isEmpty ? appL10n.shellRestoreFailed : detail);
        }

      case 'close':
        final currentTab = liveTabFor(initialTab);
        if (currentTab == null) return;
        workbench.close(currentTab.key);
        final next = container.read(agentWorkbenchProvider).activeTab;
        if (next != null && isDshAgentId(next.agent)) {
          container.read(currentSessionProvider.notifier).select(next.dshSessionId);
        }

      case 'delete':
        if (!isExternalConv) return;
        final l10n = context.l10n;
        final confirmed = await showAppDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            key: agentConversationActionDeleteConfirmDialogKey,
            title: Text(l10n.agentSidebarDeleteConfirmTitle(title)),
            content: Text(l10n.agentSidebarDeleteConfirmBody),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
              FilledButton(
                key: agentConversationActionDeleteConfirmButtonKey,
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
        if (confirmed != true || !context.mounted || !owned()) return;
        try {
          await workbench.deleteConversation(initialConv.id);
          if (!owned()) return;
          if (memberKey != null) {
            try {
              await container.read(drawerViewProvider.notifier).forgetSessions({memberKey}, isCurrent: owned);
            } catch (_) {
              // A local folder cleanup failure must not mask an acknowledged deletion.
            }
          }
          if (!owned()) return;
          final next = container.read(agentWorkbenchProvider).activeTab;
          if (next != null && isDshAgentId(next.agent)) {
            container.read(currentSessionProvider.notifier).select(next.dshSessionId);
          }
        } catch (error) {
          if (!context.mounted || !owned()) return;
          final detail = describeCollaborationError(error);
          _showSnack(
            messenger,
            context.l10n.agentSidebarDeleteFailed(detail.isEmpty ? error.toString() : detail),
          );
        }
    }
  } finally {
    hostSub.close();
    identitySub.close();
    prefSub.close();
    backendSub.close();
  }
}

void _showSnack(ScaffoldMessengerState? messenger, String text) {
  if (messenger == null || !messenger.mounted) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text), persist: false));
}

Future<void> _undoExternalArchive(
  AgentWorkbenchController workbench,
  String conversationId, {
  required bool Function() owned,
  required ScaffoldMessengerState messenger,
  required ModalRoute<dynamic>? route,
}) async {
  try {
    await workbench.updateConversation(conversationId, archived: false);
  } catch (_) {
    if (!owned()) return;
    bool canShow() => owned() && messenger.mounted && (route?.isCurrent ?? true);
    await publishAfterUndoNotice(messenger, canShow, () {
      messenger.clearSnackBars();
      messenger.removeCurrentSnackBar();
      messenger.showSnackBar(SnackBar(content: Text(appL10n.shellRestoreFailed), persist: false));
    });
  }
}

String _initialRenameText({
  required ProviderContainer container,
  required bool isDraft,
  required AgentConversationTab? tab,
  required AgentConversation? conversation,
}) {
  if (isDraft) return tab?.displayName?.trim() ?? '';
  if (conversation == null) return '';
  final custom = conversation.customTitle?.trim();
  if (custom != null && custom.isNotEmpty) return custom;
  final known = container.read(agentConversationTitlesProvider)[conversation.id]?.trim();
  if (known != null && known.isNotEmpty) return known;
  if (!isPlaceholderAgentConversationTitle(conversation.title, conversation.agent)) {
    return conversation.title.trim();
  }
  return '';
}

Future<void> _shareExternalConversation(
  BuildContext context,
  ProviderContainer container, {
  required String title,
  required AgentConversation conversation,
  required AgentConversationBackend? backend,
  required bool Function() owned,
  required ScaffoldMessengerState? messenger,
}) async {
  final cached = container.exists(agentConversationTranscriptProvider(conversation.id))
      ? container.read(agentConversationTranscriptProvider(conversation.id)).value
      : null;

  List<CollaborationItem> items;
  if (cached != null && cached.isNotEmpty) {
    items = cached;
  } else if (backend != null) {
    try {
      items = await backend.transcript(conversation.id);
    } catch (_) {
      if (!context.mounted || !owned()) return;
      _showSnack(messenger, appL10n.viewShareOpenFailed);
      return;
    }
    if (!context.mounted || !owned()) return;
  } else {
    items = const [];
  }

  final resolvedTitle = title.trim().isEmpty ? appL10n.viewShareChat : title.trim();
  final replay = _buildExternalShareReplay(
    title: resolvedTitle,
    conversation: conversation,
    items: items,
    container: container,
  );
  // Share strictly the visible transcript through the share panel. There is no
  // plain-text / preview fallback: an empty public transcript reports the
  // localized empty state instead of leaking a list preview.
  if (replay == null) {
    if (!context.mounted || !owned()) return;
    _showSnack(messenger, appL10n.viewShareEmpty);
    return;
  }
  await showSharePanel(context, ConversationSubject(replay: replay), scope: ShareScope.whole);
}

/// Builds a replay from the public transcript only.
///
/// Recognized `user` and `assistant` entries (plus a public `summary`) are the
/// whole share. Tool calls, tool results, errors, stream/status/system rows and
/// private reasoning never enter it, unknown provider kinds are not re-labelled
/// as assistant text, and the conversation list preview is not a transcript —
/// so an empty selection reports the localized empty state instead.
ReplaySource? _buildExternalShareReplay({
  required String title,
  required AgentConversation conversation,
  required List<CollaborationItem> items,
  required ProviderContainer container,
}) {
  final baseTime = conversation.updatedAt.toUtc();
  final chatItems = <ChatItem>[];
  var seq = 1;

  for (final item in items) {
    if (item.text.trim().isEmpty) continue;
    switch (item.kind) {
      case 'user':
        chatItems.add(
          UserChatItem(
            seq: seq,
            time: baseTime.add(Duration(milliseconds: seq)),
            text: item.text,
            images: const [],
            files: const [],
          ),
        );
      case 'assistant' || 'summary':
        chatItems.add(
          AssistantChatItem(
            id: item.id.isEmpty ? 'a$seq' : item.id,
            seq: seq,
            time: baseTime.add(Duration(milliseconds: seq)),
            text: item.text,
            reasoning: '',
            model: conversation.model,
          ),
        );
      default:
        continue;
    }
    seq++;
  }

  if (shareableItems(chatItems).isEmpty) return null;

  final model = conversation.model?.trim();
  final share = ConversationShare(
    title: title,
    start: baseTime,
    entries: const [],
    model: model != null && model.isNotEmpty ? model : null,
  );
  return ReplaySource(
    share: share,
    state: ChatState(
      title: title,
      loading: false,
      items: chatItems,
    ),
    container: container,
  );
}

/// Builds a replay from the public transcript only.
