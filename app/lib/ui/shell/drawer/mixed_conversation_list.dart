// Mixed open conversation list inserted directly into the actual sidebar:
// preserves DSH native blocks (DS Bot, pinned, folders, day groups, sort,
// status filters, multi-select) while inserting open external conversations
// (workbench tabs + live host rows, deduplicated by host+id), keeping DSH
// native rows once, and nesting child tasks directly under their matching Lead.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_conversations_state.dart';
import '../../../state/drawer_view_state.dart';
import '../../../state/hosts_state.dart';
import '../../../state/read_list_identity.dart';
import '../../../state/session_attention_state.dart';
import '../../../state/session_created_state.dart';
import '../../../state/sessions_state.dart';
import '../../../state/workspaces_state.dart';
import '../../agents/collaboration_sheets.dart' show describeCollaborationError;
import '../../agents/provider_theme.dart';
import '../../common/app_sheet.dart';
import '../../common/empty_view.dart';
import '../../common/status_dot.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../sessions_drawer.dart' show sessionSelectionColor, sessionTitle;
import 'agent_sidebar_widgets.dart';
import 'drawer_actions.dart';
import 'drawer_list.dart';
import 'folder_header.dart';
import 'session_tile.dart';

/// Unified open-row entry for an external (or DSH draft) conversation in the
/// mixed sidebar.
@immutable
class _MixedAgentEntry {
  const _MixedAgentEntry({
    required this.entryKey,
    required this.agent,
    required this.title,
    required this.status,
    required this.updatedAt,
    required this.surface,
    required this.isDraft,
    required this.active,
    required this.unread,
    this.tab,
    this.conversation,
    this.leadId,
  });

  final String entryKey;
  final String agent;
  final String title;
  final String status;
  final DateTime updatedAt;
  final String surface;
  final bool isDraft;
  final bool active;
  final bool unread;
  final AgentConversationTab? tab;
  final AgentConversation? conversation;
  final String? leadId;

  bool get running => isAgentConversationRunning(status);
  bool get pending => isAgentConversationPending(status);
}

class MixedConversationList extends ConsumerWidget {
  const MixedConversationList({
    super.key,
    required this.onOpenNative,
    required this.onLongPressNative,
    required this.onCloseDrawer,
    required this.localTabs,
    required this.historyById,
    this.leading,
    this.now,
    this.readOnly = false,
  });

  final ValueChanged<String> onOpenNative;
  final void Function(SessionSummary session) onLongPressNative;
  final VoidCallback onCloseDrawer;
  final List<AgentConversationTab> localTabs;
  final Map<String, AgentConversation> historyById;
  final Widget? leading;
  final DateTime? now;
  final bool readOnly;

  static Key externalTileKey(String key) => ValueKey<String>('mixed-agent-$key');
  static Key childTaskTileKey(String leadId, String key) => ValueKey<String>('mixed-child-$leadId-$key');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final scope = ref.watch(drawerScopeProvider);
    final blocks = watchDrawerBlocks(ref, now: now);
    final selection = ref.watch(drawerSelectionProvider);
    final selecting = !readOnly && selection != null;
    final filter = ref.watch(drawerFilterProvider);
    final currentNative = ref.watch(currentSessionProvider);
    final pending = ref.watch(pendingInteractionsProvider);
    final unreadNative = ref.watch(unreadSessionIdsProvider);
    final pinned = ref.watch(workspacesProvider.select((s) => s.pinnedSessionIds)).toSet();
    final sort = ref.watch(drawerViewProvider.select((v) => v.sort));
    final host = ref.watch(activeHostProvider);
    final identity = ref.watch(readListIdentityProvider);
    final catalog = ref.watch(agentConversationCatalogProvider).value ?? const <AgentConversationAgent>[];
    final catalogById = {for (final a in catalog) a.id: a};

    final workbench = ref.watch(agentWorkbenchProvider);
    final activeTab = workbench.activeTab;
    final externalActive = activeTab != null && (!isDshAgentId(activeTab.agent) || activeTab.dshSessionId == null);

    final knownTitles = ref.watch(agentConversationTitlesProvider);

    // Observe external rows (deduplicated by id, preferring authoritative host
    // rows) to maintain per-host unread indicators.
    final observedById = <String, AgentConversation>{};
    for (final tab in workbench.tabs) {
      if (tab.conversation != null && !isDshAgentId(tab.agent)) {
        final conv = tab.conversation!;
        observedById[conv.id] = historyById[conv.id] ?? conv;
      }
    }
    for (final conv in historyById.values) {
      if (!isDshAgentId(conv.agent) && isAgentConversationOpenStatus(conv.status)) {
        observedById.putIfAbsent(conv.id, () => conv);
      }
    }
    final observedExternal = observedById.values.toList(growable: false);
    final activeConvId = activeTab?.conversation?.id;
    if (observedExternal.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted &&
            ref.read(activeHostProvider) == host &&
            ref.read(readListIdentityProvider) == identity) {
          ref.read(agentSidebarSeenProvider.notifier).observe(observedExternal, activeConversationId: activeConvId);
        }
      });
    }
    final externalUnread = ref.watch(agentSidebarSeenProvider.select((s) => s.unread));

    // Native DSH session IDs currently in scope (never duplicate these!).
    final nativeSessions = scope?.sessions ?? const <SessionSummary>[];
    final nativeIds = {for (final s in nativeSessions) s.sessionId};

    if (!readOnly && sort == DrawerSort.created && blocks != null) {
      final ids = [
        for (final block in blocks)
          for (final s in block.items) s.sessionId,
      ];
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) ref.read(sessionCreatedProvider.notifier).ensure(ids);
      });
    }

    // Build deduplicated external & draft entries:
    // 1. Workbench tabs (using authoritative same-id host row when available)
    // 2. Host live/open rows from history not already represented by an open tab
    final seenConvIds = <String>{};
    final allExternalEntries = <_MixedAgentEntry>[];

    bool representsExistingDsh(AgentConversation? conv) {
      if (conv == null || !isDshAgentId(conv.agent)) return false;
      if (conv.nativeId != null && nativeIds.contains(conv.nativeId)) return true;
      if (conv.ownerSessionId != null && nativeIds.contains(conv.ownerSessionId)) return true;
      return nativeIds.contains(conv.id);
    }

    for (final tab in localTabs) {
      final tabConv = tab.conversation;
      final hostRow = tabConv == null ? null : historyById[tabConv.id];
      final conv = hostRow ?? tabConv;
      if ((isDshAgentId(tab.agent) && tab.dshSessionId != null) || representsExistingDsh(conv)) {
        if (conv != null) seenConvIds.add(conv.id);
        continue;
      }
      if (conv != null) seenConvIds.add(conv.id);
      final isActive = workbench.activeKey == tab.key;
      final titleOverride = conv == null
          ? null
          : (hostRow != null && !isPlaceholderAgentConversationTitle(hostRow.title, hostRow.agent)
              ? hostRow.title
              : knownTitles[conv.id]);
      final title = agentConversationDisplayTitle(
        agent: tab.agent,
        conversation: conv,
        titleOverride: titleOverride,
        displayName: conv == null ? tab.displayName : null,
        l10n: l10n,
      );
      allExternalEntries.add(
        _MixedAgentEntry(
          entryKey: 'tab:${tab.key}',
          agent: tab.agent,
          title: title,
          status: conv?.status ?? 'draft',
          updatedAt: conv?.updatedAt ?? DateTime.now().toUtc(),
          surface: tab.surface,
          isDraft: conv == null,
          active: isActive,
          unread: !isActive && conv != null && externalUnread.contains(conv.id),
          tab: tab,
          conversation: conv,
          leadId: conv?.leadId,
        ),
      );
    }

    for (final conv in historyById.values) {
      if (!seenConvIds.add(conv.id) || representsExistingDsh(conv)) continue;
      final hasMatchingLead = conv.leadId != null && nativeIds.contains(conv.leadId);
      if (!isAgentConversationOpenStatus(conv.status) && !hasMatchingLead) continue;
      allExternalEntries.add(
        _MixedAgentEntry(
          entryKey: 'conv:${conv.id}',
          agent: conv.agent,
          title: agentConversationDisplayTitle(
            agent: conv.agent,
            conversation: conv,
            titleOverride: isPlaceholderAgentConversationTitle(conv.title, conv.agent) ? knownTitles[conv.id] : null,
            l10n: l10n,
          ),
          status: conv.status,
          updatedAt: conv.updatedAt,
          surface: 'chat',
          isDraft: false,
          active: activeConvId == conv.id,
          unread: activeConvId != conv.id && externalUnread.contains(conv.id),
          conversation: conv,
          leadId: conv.leadId,
        ),
      );
    }

    bool matchesFilter(_MixedAgentEntry entry) => switch (filter) {
      DrawerFilter.all => true,
      DrawerFilter.running => entry.running,
      DrawerFilter.pending => entry.pending,
      DrawerFilter.unread => entry.unread,
    };

    // Split entries into child tasks nested under a visible matching Lead vs
    // top-level mixed external rows.
    final childrenByLead = <String, List<_MixedAgentEntry>>{};
    final standaloneExternal = <_MixedAgentEntry>[];
    final nativeBlocks = blocks ?? const <DrawerBlock>[];
    final listedNativeIds = {for (final block in nativeBlocks) for (final row in block.items) row.sessionId};
    for (final entry in allExternalEntries) {
      if (!matchesFilter(entry)) continue;
      final leadId = entry.leadId;
      if (leadId != null && listedNativeIds.contains(leadId)) {
        childrenByLead.putIfAbsent(leadId, () => []).add(entry);
      } else {
        standaloneExternal.add(entry);
      }
    }

    void openExternal(_MixedAgentEntry entry) {
      if (ref.read(activeHostProvider) != host || ref.read(readListIdentityProvider) != identity) return;
      final notifier = ref.read(agentWorkbenchProvider.notifier);
      if (entry.tab != null) {
        final tab = entry.tab!;
        if (isDshAgentId(tab.agent) && tab.dshSessionId == null) {
          ref.read(currentSessionProvider.notifier).select(null);
        }
        notifier.activate(tab.key);
      } else if (entry.conversation != null) {
        try {
          notifier.open(entry.conversation!);
        } catch (error) {
          if (!context.mounted ||
              ref.read(activeHostProvider) != host ||
              ref.read(readListIdentityProvider) != identity) {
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
      if (entry.conversation != null) {
        ref.read(agentSidebarSeenProvider.notifier).markSeen(entry.conversation!.id, entry.conversation!.updatedAt);
      }
      onCloseDrawer();
    }

    Future<void> showExternalActions(_MixedAgentEntry entry) async {
      final tab = entry.tab;
      if (tab == null) return;
      final agentSpec = catalogById[tab.agent];
      final canChat = agentSpec?.chat ?? true;
      final canCli = agentSpec?.cli ?? false;
      final action = await showAppSheet<String>(
        context,
        builder: (sheet) => SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetHeader(entry.title),
              SheetGroup(
                children: [
                  if (canChat && tab.surface != 'chat')
                    ListTile(
                      leading: const Icon(AppIcons.chat),
                      title: Text(sheet.l10n.agentSidebarSwitchToChat),
                      onTap: () => Navigator.pop(sheet, 'chat'),
                    ),
                  if (canCli && tab.surface != 'cli')
                    ListTile(
                      leading: const Icon(AppIcons.terminal),
                      title: Text(sheet.l10n.agentSidebarSwitchToCli),
                      onTap: () => Navigator.pop(sheet, 'cli'),
                    ),
                  ListTile(
                    leading: const Icon(AppIcons.close),
                    title: Text(sheet.l10n.agentSidebarCloseTabOnly),
                    subtitle: Text(sheet.l10n.agentSidebarCloseTabNotice),
                    onTap: () => Navigator.pop(sheet, 'close'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      );
      if (!context.mounted ||
          action == null ||
          ref.read(activeHostProvider) != host ||
          ref.read(readListIdentityProvider) != identity) {
        return;
      }
      final notifier = ref.read(agentWorkbenchProvider.notifier);
      switch (action) {
        case 'chat':
          notifier.setSurface(tab.key, 'chat');
          notifier.activate(tab.key);
          onCloseDrawer();
        case 'cli':
          notifier.setSurface(tab.key, 'cli');
          notifier.activate(tab.key);
          onCloseDrawer();
        case 'close':
          notifier.close(tab.key);
          final next = ref.read(agentWorkbenchProvider).activeTab;
          if (next != null && isDshAgentId(next.agent)) {
            ref.read(currentSessionProvider.notifier).select(next.dshSessionId);
          }
      }
    }

    final selectionNotifier = ref.read(drawerSelectionProvider.notifier);

    Widget nativeTile(SessionSummary s, {bool inFolder = false}) {
      final id = s.sessionId;
      return SessionTile(
        key: ValueKey('session-$id'),
        title: sessionTitle(s),
        running: s.running,
        current: !externalActive && id == currentNative,
        pending: readOnly ? null : pending[id],
        unread: !readOnly && unreadNative.contains(id),
        pinned: inFolder && pinned.contains(id),
        indent: inFolder ? SessionTile.folderIndent : 0,
        selecting: selecting,
        selected: selection?.contains(id) ?? false,
        onTap: selecting
            ? () => selectionNotifier.toggle(id)
            : () {
                if (ref.read(readListIdentityProvider) != identity || ref.read(activeHostProvider) != host) return;
                onOpenNative(id);
              },
        onLongPress: readOnly
            ? null
            : selecting
            ? () => selectionNotifier.toggle(id)
            : () => onLongPressNative(s),
      );
    }

    Widget externalTile(_MixedAgentEntry entry, {double indent = 0, bool isChild = false}) {
      return _ExternalConversationTile(
        key: isChild && entry.leadId != null
            ? childTaskTileKey(entry.leadId!, entry.entryKey)
            : externalTileKey(entry.entryKey),
        entry: entry,
        indent: indent,
        isChild: isChild,
        dimmedForSelect: selecting,
        onTap: selecting ? null : () => openExternal(entry),
        onLongPress: selecting || entry.tab == null ? null : () => unawaited(showExternalActions(entry)),
      );
    }

    final rows = <({Key key, WidgetBuilder builder})>[];
    void add(Key key, WidgetBuilder builder) => rows.add((key: key, builder: builder));

    void addNativeWithChildren(SessionSummary s, {bool inFolder = false}) {
      add(ValueKey('session-${s.sessionId}'), (_) => nativeTile(s, inFolder: inFolder));
      final children = childrenByLead[s.sessionId];
      if (children != null && children.isNotEmpty) {
        final childIndent = (inFolder ? SessionTile.folderIndent : 0) + 22.0;
        for (final child in children) {
          add(
            childTaskTileKey(s.sessionId, child.entryKey),
            (_) => externalTile(child, indent: childIndent, isChild: true),
          );
        }
      }
    }

    final showLeading = leading != null && filter == DrawerFilter.all && !selecting;
    if (showLeading) {
      const key = ValueKey('leading');
      add(key, (_) => KeyedSubtree(key: key, child: leading!));
    }

    if (standaloneExternal.isNotEmpty) {
      const eyebrowKey = ValueKey('mixed-external-label');
      add(eyebrowKey, (_) => DrawerEyebrow(l10n.agentSidebarOpenSection, key: eyebrowKey));
      for (final entry in standaloneExternal) {
        add(externalTileKey(entry.entryKey), (_) => externalTile(entry));
      }
    }

    final hasExternalVisible = standaloneExternal.isNotEmpty || childrenByLead.isNotEmpty;
    var foldersLabelled = false;
    for (final block in nativeBlocks) {
      switch (block) {
        case FilteredBlock(filter: final matching, :final items) when items.isEmpty:
          if (!hasExternalVisible) {
            const key = ValueKey('filter-empty');
            add(key, (_) => _MixedFilterEmpty(matching, key: key));
          }
        case FilteredBlock(:final items):
          for (final s in items) {
            addNativeWithChildren(s);
          }
        case PinnedBlock(:final items):
          const key = ValueKey('pinned-label');
          add(key, (_) => DrawerEyebrow(l10n.commonPin, key: key));
          for (final s in items) {
            addNativeWithChildren(s);
          }
        case FolderBlock(:final folder, :final items):
          if (!foldersLabelled) {
            foldersLabelled = true;
            const key = ValueKey('folders-label');
            add(key, (_) => DrawerEyebrow(l10n.shellFolders, key: key));
          }
          final headerKey = ValueKey('folder-${folder.id}');
          add(
            headerKey,
            (_) => DrawerFolderHeader(
              key: headerKey,
              folder: folder,
              count: items.length,
              onTap: () => ref.read(drawerViewProvider.notifier).toggleCollapsed(folder.id),
              onLongPress: () {
                if (!readOnly) folderActionsFlow(context, ref, folder, onNewChat: onCloseDrawer);
              },
            ),
          );
          final bodyKey = ValueKey('folder-body-${folder.id}');
          add(
            bodyKey,
            (_) => DrawerFolderBody(
              key: bodyKey,
              open: !folder.collapsed,
              childrenBuilder: () => [
                for (final s in items) ...[
                  nativeTile(s, inFolder: true),
                  if (childrenByLead[s.sessionId] case final children?)
                    for (final child in children)
                      externalTile(child, indent: SessionTile.folderIndent + 22.0, isChild: true),
                ],
              ],
            ),
          );
        case DayBlock(:final day, :final items):
          final key = ValueKey('day-${day.name}');
          add(key, (_) => DrawerEyebrow(sessionDayLabels[day]!, key: key));
          for (final s in items) {
            addNativeWithChildren(s);
          }
      }
    }

    if (rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: 56),
        child: EmptyView(compact: true, icon: AppIcons.chat, title: l10n.shellNoChatsYet),
      );
    }

    final indices = {for (var i = 0; i < rows.length; i++) rows[i].key: i};
    return ListView.builder(
      key: ValueKey('mixed-${filter.name}'),
      physics: AppMotion.scrollPhysics(context),
      padding: DrawerConversationList.padding,
      itemCount: rows.length,
      itemBuilder: (context, index) => rows[index].builder(context),
      findChildIndexCallback: (key) => indices[key],
    );
  }
}

class _ExternalConversationTile extends StatelessWidget {
  const _ExternalConversationTile({
    super.key,
    required this.entry,
    required this.indent,
    required this.isChild,
    required this.dimmedForSelect,
    required this.onTap,
    required this.onLongPress,
  });

  final _MixedAgentEntry entry;
  final double indent;
  final bool isChild;
  final bool dimmedForSelect;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final shape = Squircle.border(AppShape.md);
    final statusTone = agentConversationStatusTone(entry.status);
    final statusLabel = entry.isDraft ? l10n.agentSidebarDraftBadge : agentConversationStatusLabel(entry.status, l10n);

    final Widget? marker = switch ((entry.isDraft, entry.pending, entry.running, entry.unread)) {
      (true, _, _, _) => Text(
        l10n.agentSidebarDraftBadge,
        style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary, fontWeight: FontWeight.w500),
      ),
      (_, true, _, _) => Text(
        statusLabel,
        style: theme.textTheme.labelMedium?.copyWith(color: colors.warning, fontWeight: FontWeight.w500),
      ),
      (_, _, true, _) => const StatusDot(tone: StatusTone.busy, size: SessionTile.dot),
      (_, _, _, true) => Container(
        width: SessionTile.dot,
        height: SessionTile.dot,
        decoration: BoxDecoration(color: scheme.onSurfaceVariant, shape: BoxShape.circle),
      ),
      _ when statusTone == StatusTone.error => StatusDot(tone: StatusTone.error, size: SessionTile.dot),
      _ => null,
    };

    final semanticsLabel = [
      agentDisplayName(entry.agent, l10n),
      entry.title,
      statusLabel,
      if (entry.unread) l10n.agentSidebarUnread,
    ].join(l10n.shellSemanticsSeparator);

    return Semantics(
      selected: entry.active && !dimmedForSelect,
      button: onTap != null,
      enabled: onTap != null,
      label: semanticsLabel,
      onTap: onTap,
      onLongPress: onLongPress,
      excludeSemantics: true,
      child: AnimatedOpacity(
        opacity: dimmedForSelect ? 0.45 : 1,
        duration: AppMotion.of(context, AppMotion.quick),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onTap,
            onLongPress: onLongPress,
            customBorder: shape,
            child: Ink(
              decoration: ShapeDecoration(
                color: entry.active && !dimmedForSelect ? sessionSelectionColor(context) : Colors.transparent,
                shape: shape,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: isChild ? 40 : SessionTile.height),
                child: Padding(
                  padding: EdgeInsets.fromLTRB(10 + indent, 6, 10, 6),
                  child: Row(
                    children: [
                      if (isChild) ...[
                        Icon(AppIcons.subagents, size: 13, color: colors.textTertiary),
                        const SizedBox(width: 6),
                      ],
                      AgentProviderMark(agentId: entry.agent, size: isChild ? 18 : 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          entry.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyLarge?.copyWith(
                            fontSize: isChild ? 14 : 15,
                            height: 1.35,
                            color: scheme.onSurface,
                            fontWeight: entry.active && !dimmedForSelect ? FontWeight.w600 : FontWeight.w400,
                          ),
                        ),
                      ),
                      if (entry.surface == 'cli') ...[
                        const SizedBox(width: 6),
                        AgentSurfaceBadge(surface: entry.surface),
                      ],
                      if (marker != null) ...[
                        const SizedBox(width: 8),
                        marker,
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MixedFilterEmpty extends StatelessWidget {
  const _MixedFilterEmpty(this.filter, {super.key});

  final DrawerFilter filter;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final (icon, title) = switch (filter) {
      DrawerFilter.running => (AppIcons.running, l10n.shellNoRunningChats),
      DrawerFilter.pending => (AppIcons.toConfirm, l10n.shellNoPendingChats),
      DrawerFilter.unread => (AppIcons.allRead, l10n.shellNoUnreadChats),
      DrawerFilter.all => (AppIcons.chat, l10n.shellNoChatsYet),
    };
    return Padding(
      padding: const EdgeInsets.only(top: 56),
      child: EmptyView(compact: true, icon: icon, title: title),
    );
  }
}
