// Active conversation tabs bar mirroring Orca v1.4.266 MobileSessionTabBar:
// compact handset bar (count button, one full-width active session cell with
// tap actions and horizontal previous/next swipe, plus) and desktop-wide multi-
// pill tab strip on wide views. Preserves count sheet, new picker, native and
// external status/title resolution, same-provider identity, and closing a tab
// distinctly separated from process stop / history delete.

import 'dart:async';
import 'dart:math' as math;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_conversations_state.dart';
import '../../state/hosts_state.dart';
import '../../state/session_attention_state.dart';
import '../../state/sessions_state.dart';
import '../../state/workspaces_state.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../common/status_dot.dart';
import '../shell/adaptive/adaptive_layout.dart' show WindowClass;
import '../shell/drawer/agent_sidebar_widgets.dart';
import '../shell/sessions_drawer.dart' show sessionSelectionColor, sessionTitle;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_brand_mark.dart';
import 'provider_theme.dart';

class AgentConversationTabBar extends ConsumerWidget {
  const AgentConversationTabBar({super.key, required this.onNew});

  final VoidCallback onNew;

  static const barKey = ValueKey<String>('agent-conversation-tab-bar');
  static const countButtonKey = ValueKey<String>('agent-tab-count-button');
  static const newButtonKey = ValueKey<String>('agent-tab-new-button');
  static const activeCellKey = ValueKey<String>('agent-tab-active-cell');
  static const sheetKey = ValueKey<String>('agent-tabs-sheet');
  static const actionSheetKey = ValueKey<String>('agent-tab-action-sheet');
  static const actionSwitchChatKey = ValueKey<String>('agent-tab-action-chat');
  static const actionSwitchCliKey = ValueKey<String>('agent-tab-action-cli');
  static const actionCloseTabKey = ValueKey<String>('agent-tab-action-close');
  static Key tabPillKey(String key) => ValueKey<String>('agent-tab-pill-$key');
  static Key tabCloseKey(String key) => ValueKey<String>('agent-tab-close-$key');
  static Key sheetRowKey(String key) => ValueKey<String>('agent-tabs-sheet-row-$key');
  static Key sheetCloseKey(String key) => ValueKey<String>('agent-tabs-sheet-close-$key');

  static Map<String, AgentConversation> _watchHistoryById(
    WidgetRef ref,
    List<AgentConversationTab> tabs,
  ) {
    final externalWithConv = [
      for (final tab in tabs)
        if (tab.conversation != null && !isDshAgentId(tab.agent)) tab,
    ];
    if (externalWithConv.isEmpty) return const {};
    final selectedWorkspace = ref.watch(selectedWorkspaceProvider);
    final primary = ref.watch(agentConversationHistoryProvider(currentHostOpenHistoryQuery(selectedWorkspace))).value;
    final byId = <String, AgentConversation>{
      if (primary != null)
        for (final row in primary.conversations) row.id: row,
    };
    final needsAll =
        selectedWorkspace != null &&
        primary != null &&
        externalWithConv.any((tab) => !byId.containsKey(tab.conversation!.id));
    if (needsAll) {
      final all = ref.watch(agentConversationHistoryProvider(const AgentHistoryQuery(scope: 'all'))).value;
      if (all != null) {
        for (final row in all.conversations) {
          byId.putIfAbsent(row.id, () => row);
        }
      }
    }
    return byId;
  }

  static String? _titleOverride(
    AgentConversationTab tab,
    Map<String, String> knownTitles,
    Map<String, AgentConversation> historyById,
  ) {
    final id = tab.conversation?.id;
    if (id == null) return null;
    final hostRow = historyById[id];
    if (hostRow != null && !isPlaceholderAgentConversationTitle(hostRow.title, hostRow.agent)) {
      return hostRow.title;
    }
    return knownTitles[id];
  }

  static void _activateTab(WidgetRef ref, AgentConversationTab tab, {AgentConversation? hostRow}) {
    final notifier = ref.read(agentWorkbenchProvider.notifier);
    final seenConv = hostRow ?? tab.conversation;
    if (seenConv != null) {
      ref.read(agentSidebarSeenProvider.notifier).markSeen(seenConv.id, seenConv.updatedAt);
    }
    if (isDshAgentId(tab.agent)) {
      if (tab.dshSessionId != null) {
        notifier.showNative(tab.dshSessionId);
      } else {
        // Selecting a DSH draft keeps ChatScreen native with null sessionId.
        notifier.activate(tab.key);
      }
      return;
    }
    notifier.activate(tab.key);
  }

  /// Closes ONLY the local workbench tab — never stops a running process or
  /// deletes host history.
  static void _closeTabOnly(WidgetRef ref, AgentConversationTab tab) {
    ref.read(agentWorkbenchProvider.notifier).close(tab.key);
  }

  static void _stepTab(
    WidgetRef ref,
    List<AgentConversationTab> tabs,
    String? activeKey,
    int delta, {
    Map<String, AgentConversation> historyById = const {},
  }) {
    if (tabs.length < 2) return;
    final currentIndex = tabs.indexWhere((t) => t.key == activeKey);
    if (currentIndex < 0) return;
    final nextIndex = (currentIndex + delta).clamp(0, tabs.length - 1);
    if (nextIndex == currentIndex) return;
    final target = tabs[nextIndex];
    final hostRow = target.conversation == null ? null : historyById[target.conversation!.id];
    _activateTab(ref, target, hostRow: hostRow);
  }

  static String _tabTitle(
    AgentConversationTab tab,
    String? titleOverride,
    Map<String, SessionSummary> sessionsById,
    L10n l10n,
  ) {
    final dshRow = tab.dshSessionId == null ? null : sessionsById[tab.dshSessionId];
    final isDraft = tab.conversation == null && tab.dshSessionId == null;
    return agentConversationDisplayTitle(
      agent: tab.agent,
      conversation: tab.conversation,
      titleOverride: titleOverride,
      dshSessionTitle: dshRow == null ? null : sessionTitle(dshRow),
      displayName: isDraft ? tab.displayName : null,
      l10n: l10n,
    );
  }

  static String? _tabStatus(
    AgentConversationTab tab, {
    required AgentConversation? statusConv,
    required Map<String, SessionSummary> sessionsById,
    required Map<String, PendingKind> pendingInteractions,
  }) {
    if (!isDshAgentId(tab.agent)) return statusConv?.status;
    final dshSessionId = tab.dshSessionId;
    if (dshSessionId != null && dshSessionId.isNotEmpty) {
      if (pendingInteractions.containsKey(dshSessionId)) return 'waiting';
      final dshRow = sessionsById[dshSessionId];
      if (dshRow != null) return dshRow.running ? 'running' : 'idle';
    }
    final convStatus = statusConv?.status.trim();
    if (convStatus != null && convStatus.isNotEmpty) return statusConv!.status;
    return null;
  }

  static String? _sheetStatusLabel(
    AgentConversationTab tab, {
    required AgentConversation? statusConv,
    required Map<String, SessionSummary> sessionsById,
    required Map<String, PendingKind> pendingInteractions,
    required L10n l10n,
  }) {
    if (!isDshAgentId(tab.agent)) {
      return statusConv == null
          ? l10n.agentSidebarDraftBadge
          : agentConversationStatusLabel(statusConv.status, l10n);
    }
    final hasDshSession = tab.dshSessionId != null && tab.dshSessionId!.isNotEmpty;
    if (!hasDshSession && statusConv == null) return l10n.agentSidebarDraftBadge;
    final status = _tabStatus(
      tab,
      statusConv: statusConv,
      sessionsById: sessionsById,
      pendingInteractions: pendingInteractions,
    );
    return status == null ? null : agentConversationStatusLabel(status, l10n);
  }

  Future<void> _openTabsSheet(BuildContext context, WidgetRef ref) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final host = ref.read(activeHostProvider);
    await showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (_) => _OpenTabsSheet(
        ownerHost: host,
        onNew: onNew,
      ),
    );
  }

  Future<void> _openActiveTabActions(
    BuildContext context,
    WidgetRef ref,
    AgentConversationTab tab, {
    required String title,
  }) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final ownerHost = ref.read(activeHostProvider);
    final catalog = ref.read(agentConversationCatalogProvider).value ?? const <AgentConversationAgent>[];
    final agentSpec = catalog.where((a) => a.id == tab.agent).firstOrNull;
    final canChat = !isDshAgentId(tab.agent) && (agentSpec?.chat ?? true);
    final canCli = !isDshAgentId(tab.agent) && (agentSpec?.cli ?? false);

    final action = await showAppSheet<String>(
      context,
      builder: (sheet) => SafeArea(
        key: actionSheetKey,
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetHeader(title, leading: AgentBrandMark(agentId: tab.agent, size: 22)),
            SheetGroup(
              children: [
                if (canChat && tab.surface != 'chat')
                  ListTile(
                    key: actionSwitchChatKey,
                    leading: const Icon(AppIcons.chat),
                    title: Text(sheet.l10n.agentSidebarSwitchToChat),
                    onTap: () => Navigator.pop(sheet, 'chat'),
                  ),
                if (canCli && tab.surface != 'cli')
                  ListTile(
                    key: actionSwitchCliKey,
                    leading: const Icon(AppIcons.terminal),
                    title: Text(sheet.l10n.agentSidebarSwitchToCli),
                    onTap: () => Navigator.pop(sheet, 'cli'),
                  ),
                ListTile(
                  key: actionCloseTabKey,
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
    if (!context.mounted || action == null || ref.read(activeHostProvider) != ownerHost) return;
    final currentTab = ref.read(agentWorkbenchProvider).tabs.where((t) => t.key == tab.key).firstOrNull;
    if (currentTab == null) return;
    final notifier = ref.read(agentWorkbenchProvider.notifier);
    switch (action) {
      case 'chat':
        notifier.setSurface(tab.key, 'chat');
        notifier.activate(tab.key);
      case 'cli':
        notifier.setSurface(tab.key, 'cli');
        notifier.activate(tab.key);
      case 'close':
        _closeTabOnly(ref, currentTab);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final workbench = ref.watch(agentWorkbenchProvider);
    final tabs = workbench.tabs;
    // Preserve old app behavior on legacy / when no workbench tabs are open.
    if (tabs.isEmpty) return const SizedBox.shrink();

    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hairline = scheme.outlineVariant;
    final sessions = ref.watch(sessionsProvider).value ?? const <SessionSummary>[];
    final sessionsById = {for (final s in sessions) s.sessionId: s};
    final pendingInteractions = ref.watch(pendingInteractionsProvider);
    final knownTitles = ref.watch(agentConversationTitlesProvider);
    final historyById = _watchHistoryById(ref, tabs);
    // Keep agent capabilities (chat / CLI) warm for active-tab actions.
    ref.watch(agentConversationCatalogProvider);

    final activeKey = workbench.activeKey;
    final activeIndex = tabs.indexWhere((t) => t.key == activeKey);
    final activeTab = activeIndex >= 0 ? tabs[activeIndex] : null;
    final previousTab = activeIndex > 0 ? tabs[activeIndex - 1] : null;
    final nextTab = activeIndex >= 0 && activeIndex + 1 < tabs.length ? tabs[activeIndex + 1] : null;

    final resolved = [
      for (final tab in tabs)
        () {
          final hostRow = tab.conversation == null ? null : historyById[tab.conversation!.id];
          final statusConv = hostRow ?? tab.conversation;
          final title = _tabTitle(tab, _titleOverride(tab, knownTitles, historyById), sessionsById, l10n);
          final status =
              _tabStatus(
                tab,
                statusConv: statusConv,
                sessionsById: sessionsById,
                pendingInteractions: pendingInteractions,
              ) ??
              '';
          final statusLabel = _sheetStatusLabel(
            tab,
            statusConv: statusConv,
            sessionsById: sessionsById,
            pendingInteractions: pendingInteractions,
            l10n: l10n,
          );
          return _ResolvedTab(
            tab: tab,
            hostRow: hostRow,
            title: title,
            status: status,
            statusLabel: statusLabel,
            active: tab.key == activeKey,
          );
        }(),
    ];

    final activeResolved = activeIndex >= 0 ? resolved[activeIndex] : null;
    final othersNeedAttention = resolved.any((r) => !r.active && isAgentConversationPending(r.status));
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final barMinHeight = math.max(44.0, 34.0 + 12.0 * textScale);
    final windowHeight = MediaQuery.sizeOf(context).height;

    void stepBy(int delta) => _stepTab(ref, tabs, activeKey, delta, historyById: historyById);

    void onSwipeEnd(DragEndDetails details) {
      final vx = details.primaryVelocity ?? 0;
      if (vx.abs() < 180) return;
      // Swipe left -> next tab, swipe right -> previous tab.
      stepBy(vx < 0 ? 1 : -1);
    }

    return Material(
      key: barKey,
      color: scheme.surface.withValues(alpha: theme.brightness == Brightness.dark ? 0.92 : 0.96),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: hairline)),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: barMinHeight),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final wide = constraints.maxWidth >= WindowClass.mediumMin && windowHeight >= WindowClass.compactHeight;

                final row = Row(
                  children: [
                    _TabCountButton(
                      key: countButtonKey,
                      count: tabs.length,
                      attention: othersNeedAttention,
                      onTap: () => unawaited(_openTabsSheet(context, ref)),
                      onSwipeEnd: onSwipeEnd,
                    ),
                    const SizedBox(width: 6),
                    if (wide)
                      Expanded(
                        child: _WideTabStrip(
                          items: resolved,
                          activeKey: activeKey,
                          height: math.max(34.0, 26.0 + 10.0 * textScale),
                          onActivate: (item) => _activateTab(ref, item.tab, hostRow: item.hostRow),
                          onClose: (item) => _closeTabOnly(ref, item.tab),
                        ),
                      )
                    else
                      Expanded(
                        child: _CompactActiveTabCell(
                          key: activeCellKey,
                          item: activeResolved,
                          countFallbackTitle: l10n.agentSidebarTabsCountSemantics(tabs.length),
                          minHeight: math.max(36.0, 26.0 + 12.0 * textScale),
                          previousTabKey: previousTab?.key,
                          nextTabKey: nextTab?.key,
                          onTap: activeTab != null && activeResolved != null
                              ? () => unawaited(_openActiveTabActions(context, ref, activeTab, title: activeResolved.title))
                              : () => unawaited(_openTabsSheet(context, ref)),
                          onStep: stepBy,
                        ),
                      ),
                    const SizedBox(width: 6),
                    Tooltip(
                      message: l10n.agentSidebarTabsNewTooltip,
                      child: Semantics(
                        button: true,
                        label: l10n.agentSidebarTabsNewTooltip,
                        excludeSemantics: true,
                        onTap: onNew,
                        child: Material(
                          type: MaterialType.transparency,
                          shape: const CircleBorder(),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            key: newButtonKey,
                            onTap: onNew,
                            child: SizedBox.square(
                              dimension: 34,
                              child: Icon(AppIcons.add, size: 18, color: scheme.onSurface),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                );

                if (!wide) return row;
                return GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onHorizontalDragEnd: onSwipeEnd,
                  child: row,
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _ResolvedTab {
  const _ResolvedTab({
    required this.tab,
    required this.hostRow,
    required this.title,
    required this.status,
    required this.statusLabel,
    required this.active,
  });

  final AgentConversationTab tab;
  final AgentConversation? hostRow;
  final String title;
  final String status;
  final String? statusLabel;
  final bool active;
}

class _TabCountButton extends StatelessWidget {
  const _TabCountButton({
    super.key,
    required this.count,
    required this.attention,
    required this.onTap,
    required this.onSwipeEnd,
  });

  final int count;
  final bool attention;
  final VoidCallback onTap;
  final ValueChanged<DragEndDetails> onSwipeEnd;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final shape = RoundedSuperellipseBorder(
      borderRadius: BorderRadius.circular(AppShape.sm),
      side: BorderSide(color: scheme.onSurface.withValues(alpha: 0.28), width: 1.3),
    );
    return GestureDetector(
      onHorizontalDragEnd: onSwipeEnd,
      child: Semantics(
        button: true,
        label: l10n.agentSidebarTabsCountSemantics(count),
        onTap: onTap,
        excludeSemantics: true,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Material(
              type: MaterialType.transparency,
              shape: shape,
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onTap,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    child: Center(
                      child: Text(
                        '$count',
                        style: AppType.tabular(
                          theme.textTheme.labelMedium!.copyWith(
                            fontWeight: FontWeight.w700,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (attention)
              Positioned(
                top: -2,
                right: -2,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.warning,
                      shape: BoxShape.circle,
                      border: Border.all(color: scheme.surface, width: 1.5),
                    ),
                    child: const SizedBox.square(dimension: 9),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Handset compact active session cell mirroring Orca's MobileSessionTabBar:
/// one full-width active session cell where tapping opens tab actions and
/// swiping horizontally steps to the previous or next tab with follow-finger
/// translation, edge resistance, and entry glide.
class _CompactActiveTabCell extends StatefulWidget {
  const _CompactActiveTabCell({
    super.key,
    required this.item,
    required this.countFallbackTitle,
    required this.minHeight,
    required this.previousTabKey,
    required this.nextTabKey,
    required this.onTap,
    required this.onStep,
  });

  final _ResolvedTab? item;
  final String countFallbackTitle;
  final double minHeight;
  final String? previousTabKey;
  final String? nextTabKey;
  final VoidCallback onTap;
  final ValueChanged<int> onStep;

  bool get hasPrevious => previousTabKey != null;
  bool get hasNext => nextTabKey != null;
  bool get canSwipe => hasPrevious || hasNext;

  @override
  State<_CompactActiveTabCell> createState() => _CompactActiveTabCellState();
}

class _CompactActiveTabCellState extends State<_CompactActiveTabCell> with SingleTickerProviderStateMixin {
  static const _swipeEntryShare = 0.4;
  static const _flickVelocity = 350.0;
  static const _edgeResistance = 0.25;

  late final AnimationController _offset = AnimationController.unbounded(vsync: this);
  double _dragDelta = 0;
  double _cellWidth = 0;
  String? _pendingSwipeTargetKey;

  @override
  void didUpdateWidget(_CompactActiveTabCell oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldKey = oldWidget.item?.tab.key;
    final newKey = widget.item?.tab.key;
    if (oldKey != newKey) {
      if (_pendingSwipeTargetKey != null && _pendingSwipeTargetKey == newKey) {
        _pendingSwipeTargetKey = null;
      } else {
        _pendingSwipeTargetKey = null;
        _dragDelta = 0;
        _offset.stop();
        _offset.value = 0;
      }
    }
  }

  @override
  void dispose() {
    _offset.dispose();
    super.dispose();
  }

  void _settleToZero() {
    final duration = AppMotion.of(context, AppMotion.standard);
    if (duration == Duration.zero || _offset.value == 0) {
      _offset.value = 0;
      return;
    }
    unawaited(_offset.animateTo(0, duration: duration, curve: AppMotion.glide));
  }

  void _onDragStart(DragStartDetails details) {
    _pendingSwipeTargetKey = null;
    _dragDelta = 0;
    _offset.stop();
  }

  void _onDragUpdate(DragUpdateDetails details) {
    _dragDelta += details.delta.dx;
    final hasTarget = _dragDelta > 0 ? widget.hasPrevious : widget.hasNext;
    _offset.value = hasTarget ? _dragDelta : _dragDelta * _edgeResistance;
  }

  void _onDragEnd(DragEndDetails details) {
    final dx = _dragDelta;
    _dragDelta = 0;
    final vx = details.primaryVelocity ?? 0;
    final width = _cellWidth > 0 ? _cellWidth : (context.size?.width ?? 240.0);
    final direction = dx != 0 ? (dx > 0 ? 1 : -1) : (vx != 0 ? (vx > 0 ? 1 : -1) : 0);
    if (direction == 0) {
      _settleToZero();
      return;
    }
    final hasTarget = direction > 0 ? widget.hasPrevious : widget.hasNext;
    final flicked = vx.abs() >= _flickVelocity && (vx > 0 ? 1 : -1) == direction;
    if (hasTarget && (dx.abs() > width / 2 || flicked)) {
      unawaited(HapticFeedback.selectionClick());
      _pendingSwipeTargetKey = direction > 0 ? widget.previousTabKey : widget.nextTabKey;
      widget.onStep(direction > 0 ? -1 : 1);
      if (AppMotion.reduced(context)) {
        _offset.value = 0;
      } else {
        _offset.value = -direction * width * _swipeEntryShare;
        _settleToZero();
      }
      return;
    }
    _settleToZero();
  }

  void _onDragCancel() {
    _dragDelta = 0;
    _settleToZero();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final item = widget.item;
    final tab = item?.tab;
    final title = item?.title ?? widget.countFallbackTitle;
    final status = item?.status ?? '';
    final running = isAgentConversationRunning(status);
    final pending = isAgentConversationPending(status);

    final bg = tab != null
        ? sessionSelectionColor(context)
        : scheme.onSurface.withValues(alpha: dark ? 0.06 : 0.04);
    final borderColor = tab != null ? scheme.primary.withValues(alpha: dark ? 0.42 : 0.28) : scheme.outlineVariant;
    final shape = RoundedSuperellipseBorder(
      borderRadius: BorderRadius.circular(AppShape.md),
      side: BorderSide(color: borderColor),
    );

    final semanticsLabel = tab == null
        ? widget.countFallbackTitle
        : [
            agentDisplayName(tab.agent, l10n),
            title,
            ?item?.statusLabel,
            if (tab.surface == 'cli') l10n.agentSidebarSurfaceCli,
          ].join(l10n.shellSemanticsSeparator);

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth.isFinite && constraints.maxWidth > 0) {
          _cellWidth = constraints.maxWidth;
        }
        final width = _cellWidth > 0 ? _cellWidth : 240.0;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: widget.canSwipe ? _onDragStart : null,
          onHorizontalDragUpdate: widget.canSwipe ? _onDragUpdate : null,
          onHorizontalDragEnd: widget.canSwipe ? _onDragEnd : null,
          onHorizontalDragCancel: widget.canSwipe ? _onDragCancel : null,
          child: Semantics(
            button: true,
            label: semanticsLabel,
            hint: widget.canSwipe ? l10n.agentSidebarTabsSwipeHint : null,
            onTap: widget.onTap,
            onLongPress: widget.onTap,
            excludeSemantics: true,
            child: Material(
              color: bg,
              shape: shape,
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: widget.onTap,
                onLongPress: () {
                  unawaited(HapticFeedback.mediumImpact());
                  widget.onTap();
                },
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: widget.minHeight),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    child: AnimatedBuilder(
                      animation: _offset,
                      builder: (context, child) {
                        final dx = _offset.value;
                        final opacity = 1.0 - (dx.abs() / width).clamp(0.0, 1.0) * 0.6;
                        return Transform.translate(
                          offset: Offset(dx, 0),
                          child: Opacity(opacity: opacity, child: child),
                        );
                      },
                      child: Row(
                        children: [
                          if (tab != null) ...[
                            AgentProviderMark(agentId: tab.agent, size: 18),
                            const SizedBox(width: 7),
                          ],
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelLarge?.copyWith(
                                color: scheme.onSurface,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (tab != null && tab.surface == 'cli') ...[
                            const SizedBox(width: 5),
                            AgentSurfaceBadge(surface: tab.surface),
                          ],
                          if (running) ...[
                            const SizedBox(width: 6),
                            const StatusDot(tone: StatusTone.busy, size: 6),
                          ] else if (pending) ...[
                            const SizedBox(width: 6),
                            const StatusDot(tone: StatusTone.warn, size: 6),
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
      },
    );
  }
}

/// Desktop-wide horizontal pill strip that keeps the active tab revealed when
/// selection changes from the count sheet or sidebar.
class _WideTabStrip extends StatefulWidget {
  const _WideTabStrip({
    required this.items,
    required this.activeKey,
    required this.height,
    required this.onActivate,
    required this.onClose,
  });

  final List<_ResolvedTab> items;
  final String? activeKey;
  final double height;
  final ValueChanged<_ResolvedTab> onActivate;
  final ValueChanged<_ResolvedTab> onClose;

  @override
  State<_WideTabStrip> createState() => _WideTabStripState();
}

class _WideTabStripState extends State<_WideTabStrip> {
  static const _activeMaxWidth = 220.0;
  static const _inactiveMaxWidth = 176.0;

  final ScrollController _scrollController = ScrollController();
  final Map<String, GlobalKey> _itemKeys = <String, GlobalKey>{};

  @override
  void initState() {
    super.initState();
    _syncKeys();
    _scheduleReveal(animate: false);
  }

  @override
  void didUpdateWidget(_WideTabStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncKeys();
    if (oldWidget.activeKey != widget.activeKey) {
      _scheduleReveal(animate: true);
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _syncKeys() {
    final activeKeys = {for (final item in widget.items) item.tab.key};
    _itemKeys.removeWhere((key, _) => !activeKeys.contains(key));
    for (final key in activeKeys) {
      _itemKeys.putIfAbsent(key, GlobalKey.new);
    }
  }

  void _scheduleReveal({required bool animate}) {
    final activeKey = widget.activeKey;
    if (activeKey == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.activeKey != activeKey || !_scrollController.hasClients) return;
      final ctx = _itemKeys[activeKey]?.currentContext;
      final renderObject = ctx?.findRenderObject();
      if (renderObject == null) return;
      final viewport = RenderAbstractViewport.maybeOf(renderObject);
      if (viewport == null) return;
      final revealStart = viewport.getOffsetToReveal(renderObject, 0.0).offset;
      final revealEnd = viewport.getOffsetToReveal(renderObject, 1.0).offset;
      final pos = _scrollController.position;
      double? target;
      if (pos.pixels > revealStart) {
        target = revealStart.clamp(pos.minScrollExtent, pos.maxScrollExtent);
      } else if (pos.pixels < revealEnd) {
        target = revealEnd.clamp(pos.minScrollExtent, pos.maxScrollExtent);
      }
      if (target == null) return;
      if (!animate || AppMotion.reduced(context)) {
        _scrollController.jumpTo(target);
      } else {
        unawaited(_scrollController.animateTo(target, duration: AppMotion.quick, curve: AppMotion.std));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: widget.height,
      child: SingleChildScrollView(
        controller: _scrollController,
        scrollDirection: Axis.horizontal,
        physics: const ClampingScrollPhysics(),
        child: Row(
          children: [
            for (var i = 0; i < widget.items.length; i++) ...[
              if (i > 0) const SizedBox(width: 6),
              KeyedSubtree(
                key: _itemKeys[widget.items[i].tab.key],
                child: _TabPill(
                  key: AgentConversationTabBar.tabPillKey(widget.items[i].tab.key),
                  tab: widget.items[i].tab,
                  status: widget.items[i].status,
                  title: widget.items[i].title,
                  active: widget.items[i].active,
                  maxWidth: widget.items[i].active ? _activeMaxWidth : _inactiveMaxWidth,
                  onTap: () => widget.onActivate(widget.items[i]),
                  onClose: () => widget.onClose(widget.items[i]),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _TabPill extends StatelessWidget {
  const _TabPill({
    super.key,
    required this.tab,
    required this.status,
    required this.title,
    required this.active,
    required this.maxWidth,
    required this.onTap,
    required this.onClose,
  });

  final AgentConversationTab tab;
  final String status;
  final String title;
  final bool active;
  final double maxWidth;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final running = isAgentConversationRunning(status);
    final pending = isAgentConversationPending(status);

    final bg = active
        ? sessionSelectionColor(context)
        : scheme.onSurface.withValues(alpha: dark ? 0.06 : 0.04);
    final borderColor = active ? scheme.primary.withValues(alpha: dark ? 0.42 : 0.28) : scheme.outlineVariant;
    final shape = RoundedSuperellipseBorder(
      borderRadius: BorderRadius.circular(AppShape.md),
      side: BorderSide(color: borderColor),
    );

    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth, minHeight: 32),
      child: Material(
        color: bg,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: EdgeInsets.fromLTRB(8, 4, active ? 4 : 8, 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AgentProviderMark(
                  agentId: tab.agent,
                  size: 18,
                  semanticLabel: agentDisplayName(tab.agent, l10n),
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                ),
                if (tab.surface == 'cli') ...[
                  const SizedBox(width: 4),
                  AgentSurfaceBadge(surface: tab.surface),
                ],
                if (running) ...[
                  const SizedBox(width: 5),
                  const StatusDot(tone: StatusTone.busy, size: 6),
                ] else if (pending) ...[
                  const SizedBox(width: 5),
                  const StatusDot(tone: StatusTone.warn, size: 6),
                ],
                if (active) ...[
                  const SizedBox(width: 4),
                  Tooltip(
                    message: l10n.agentSidebarTabsCloseTooltip(title),
                    child: Semantics(
                      button: true,
                      label: l10n.agentSidebarTabsCloseTooltip(title),
                      onTap: onClose,
                      excludeSemantics: true,
                      child: InkResponse(
                        key: AgentConversationTabBar.tabCloseKey(tab.key),
                        onTap: onClose,
                        radius: 14,
                        child: Padding(
                          padding: const EdgeInsets.all(3),
                          child: Icon(AppIcons.close, size: 14, color: scheme.onSurfaceVariant),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _OpenTabsSheet extends ConsumerWidget {
  const _OpenTabsSheet({required this.ownerHost, required this.onNew});

  final HostRef ownerHost;
  final VoidCallback onNew;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final workbench = ref.watch(agentWorkbenchProvider);
    final tabs = workbench.tabs;
    final sessions = ref.watch(sessionsProvider).value ?? const <SessionSummary>[];
    final sessionsById = {for (final s in sessions) s.sessionId: s};
    final pendingInteractions = ref.watch(pendingInteractionsProvider);
    final knownTitles = ref.watch(agentConversationTitlesProvider);
    final historyById = AgentConversationTabBar._watchHistoryById(ref, tabs);

    bool sameHost() => ref.read(activeHostProvider) == ownerHost;

    return SafeArea(
      key: AgentConversationTabBar.sheetKey,
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.78),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(
              l10n.agentSidebarTabsSheetTitle(tabs.length),
              actions: [
                SheetIconButton(
                  icon: AppIcons.add,
                  tooltip: l10n.agentSidebarTabsNewTooltip,
                  onPressed: () {
                    Navigator.of(context).pop();
                    if (sameHost()) onNew();
                  },
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 10),
              child: Text(
                l10n.agentSidebarCloseTabNotice,
                style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
              ),
            ),
            if (tabs.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(kSheetGutter, 12, kSheetGutter, 24),
                child: Text(
                  l10n.agentSidebarTabsEmpty,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(color: colors.textTertiary),
                ),
              )
            else
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 16),
                  itemCount: tabs.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final tab = tabs[index];
                    final active = tab.key == workbench.activeKey;
                    final hostRow = tab.conversation == null ? null : historyById[tab.conversation!.id];
                    final statusConv = hostRow ?? tab.conversation;
                    final title = AgentConversationTabBar._tabTitle(
                      tab,
                      AgentConversationTabBar._titleOverride(tab, knownTitles, historyById),
                      sessionsById,
                      l10n,
                    );
                    final statusLabel = AgentConversationTabBar._sheetStatusLabel(
                      tab,
                      statusConv: statusConv,
                      sessionsById: sessionsById,
                      pendingInteractions: pendingInteractions,
                      l10n: l10n,
                    );
                    final subtitleParts = <String>[
                      agentDisplayName(tab.agent, l10n),
                      ?statusLabel,
                      if (tab.surface == 'cli') l10n.agentSidebarSurfaceCli,
                    ];

                    return Dismissible(
                      key: ValueKey<String>('dismiss-tab-${tab.key}'),
                      direction: DismissDirection.horizontal,
                      onDismissed: (_) {
                        if (!sameHost()) return;
                        AgentConversationTabBar._closeTabOnly(ref, tab);
                        if (ref.read(agentWorkbenchProvider).tabs.isEmpty && context.mounted) {
                          Navigator.of(context).maybePop();
                        }
                      },
                      background: Container(
                        alignment: Alignment.centerLeft,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        decoration: ShapeDecoration(
                          color: scheme.surfaceContainerHighest,
                          shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(AppShape.md)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(AppIcons.close, size: 16, color: scheme.onSurfaceVariant),
                            const SizedBox(width: 6),
                            Text(l10n.agentSidebarCloseTabOnly, style: theme.textTheme.labelMedium),
                          ],
                        ),
                      ),
                      secondaryBackground: Container(
                        alignment: Alignment.centerRight,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        decoration: ShapeDecoration(
                          color: scheme.surfaceContainerHighest,
                          shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(AppShape.md)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(l10n.agentSidebarCloseTabOnly, style: theme.textTheme.labelMedium),
                            const SizedBox(width: 6),
                            Icon(AppIcons.close, size: 16, color: scheme.onSurfaceVariant),
                          ],
                        ),
                      ),
                      child: Material(
                        key: AgentConversationTabBar.sheetRowKey(tab.key),
                        color: active
                            ? sessionSelectionColor(context)
                            : scheme.surfaceContainerHighest.withValues(alpha: theme.brightness == Brightness.dark ? 0.36 : 0.55),
                        shape: RoundedSuperellipseBorder(
                          borderRadius: BorderRadius.circular(AppShape.md),
                          side: BorderSide(color: active ? scheme.primary.withValues(alpha: 0.35) : scheme.outlineVariant),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: () {
                            if (sameHost()) {
                              AgentConversationTabBar._activateTab(ref, tab, hostRow: hostRow);
                            }
                            Navigator.of(context).pop();
                          },
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
                            child: Row(
                              children: [
                                AgentProviderMark(agentId: tab.agent, size: 24),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.bodyMedium?.copyWith(
                                          fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        subtitleParts.join(' · '),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary),
                                      ),
                                    ],
                                  ),
                                ),
                                if (active) ...[
                                  const SizedBox(width: 6),
                                  Text(
                                    l10n.agentSidebarTabsCurrent,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: scheme.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                                IconButton(
                                  key: AgentConversationTabBar.sheetCloseKey(tab.key),
                                  tooltip: l10n.agentSidebarTabsCloseTooltip(title),
                                  onPressed: () {
                                    if (!sameHost()) return;
                                    AgentConversationTabBar._closeTabOnly(ref, tab);
                                    if (ref.read(agentWorkbenchProvider).tabs.isEmpty && context.mounted) {
                                      Navigator.of(context).maybePop();
                                    }
                                  },
                                  constraints: const BoxConstraints(minWidth: 38, minHeight: 38),
                                  icon: Icon(AppIcons.close, size: 17, color: scheme.onSurfaceVariant),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}
