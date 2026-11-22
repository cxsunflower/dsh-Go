// Directory-grouped conversation history browser for the active host:
// defaults to the viewport's selected workspace with a current-host
// all-workspaces toggle, debounced search, agent filter chips, true
// server-page cursor pagination, expandable recent transcript previews,
// and resume support for old native IDs.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_conversations_state.dart';
import '../../../state/hosts_state.dart';
import '../../../state/sessions_state.dart';
import '../../../state/workspaces_state.dart';
import '../../agents/agent_brand_mark.dart';
import '../../agents/collaboration_sheets.dart' show describeCollaborationError;
import '../../agents/provider_theme.dart';
import '../../common/capsule_chip.dart';
import '../../common/empty_view.dart';
import '../../common/scroll_edge_fade.dart';
import '../../common/status_dot.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'agent_sidebar_widgets.dart';

class AgentHistoryView extends ConsumerStatefulWidget {
  const AgentHistoryView({
    super.key,
    required this.onClose,
    this.now,
    this.query = TextEditingValue.empty,
    this.horizontalPadding = 10,
    this.bottomPadding = 16,
  });

  final VoidCallback onClose;
  final TextEditingValue query;

  /// Optional clock override for relative timestamps in tests.
  final DateTime? now;

  /// Horizontal inset for the stationary filter bar and scrolling history body
  /// (10dp in the drawer; the reading-column edge in full-screen search).
  final double horizontalPadding;

  /// Bottom inset for the scrolling history body.
  final double bottomPadding;

  static const scopeWorkspaceKey = ValueKey<String>('agent-history-scope-workspace');
  static const scopeAllKey = ValueKey<String>('agent-history-scope-all');
  static const loadMoreKey = ValueKey<String>('agent-history-load-more');
  static Key agentFilterKey(String? agentId) => ValueKey<String>('agent-history-agent-${agentId ?? 'all'}');
  static Key dirHeaderKey(String dir) => ValueKey<String>('agent-history-dir-$dir');
  static Key rowKey(String id) => ValueKey<String>('agent-history-row-$id');
  static Key previewToggleKey(String id) => ValueKey<String>('agent-history-preview-$id');
  static Key resumeButtonKey(String id) => ValueKey<String>('agent-history-resume-$id');

  @override
  ConsumerState<AgentHistoryView> createState() => _AgentHistoryViewState();
}

class _AgentHistoryViewState extends ConsumerState<AgentHistoryView> {
  Timer? _debounce;

  HostRef? _lastHost;
  String? _lastWorkspacePath;

  /// True when the user explicitly toggled to all workspaces on this host.
  bool _allWorkspaces = false;
  String? _agentFilter;
  String _query = '';

  /// Server-returned pagination cursors fetched so far (`null` = first page).
  List<String?> _cursors = <String?>[null];

  final Set<String> _expandedPreviewIds = <String>{};
  final Set<String> _collapsedDirs = <String>{};
  String? _resumingId;

  @override
  void didUpdateWidget(covariant AgentHistoryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.query != oldWidget.query) _onSearchChanged();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  void _syncHostAndWorkspace(HostRef host, String? workspacePath) {
    if (_lastHost != host) {
      _debounce?.cancel();
      final composing = widget.query.isComposingRangeValid && !widget.query.composing.isCollapsed;
      _query = _lastHost == null && !composing ? widget.query.text.trim() : '';
      _lastHost = host;
      _lastWorkspacePath = workspacePath;
      _allWorkspaces = workspacePath == null;
      _agentFilter = null;
      _cursors = <String?>[null];
      _expandedPreviewIds.clear();
      _collapsedDirs.clear();
      _resumingId = null;
      return;
    }
    if (_lastWorkspacePath != workspacePath) {
      _lastWorkspacePath = workspacePath;
      _allWorkspaces = workspacePath == null;
      _cursors = <String?>[null];
    }
  }

  void _onSearchChanged() {
    final value = widget.query;
    _debounce?.cancel();
    if (value.isComposingRangeValid && !value.composing.isCollapsed) return;
    final trimmed = value.text.trim();
    if (trimmed == _query) return;
    if (trimmed.isEmpty) {
      setState(() {
        _query = '';
        _cursors = <String?>[null];
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 220), () {
      if (!mounted) return;
      setState(() {
        _query = trimmed;
        _cursors = <String?>[null];
      });
    });
  }

  void _setScope({required bool allWorkspaces}) {
    if (_allWorkspaces == allWorkspaces) return;
    setState(() {
      _allWorkspaces = allWorkspaces;
      _cursors = <String?>[null];
    });
  }

  void _setAgent(String? agentId) {
    if (_agentFilter == agentId) return;
    setState(() {
      _agentFilter = agentId;
      _cursors = <String?>[null];
    });
  }

  void _loadNextPage(String nextCursor) {
    if (nextCursor.isEmpty || _cursors.contains(nextCursor)) return;
    setState(() {
      _cursors = [..._cursors, nextCursor];
    });
  }

  void _togglePreview(String id) {
    setState(() {
      if (!_expandedPreviewIds.remove(id)) {
        _expandedPreviewIds.add(id);
      }
    });
  }

  void _toggleDir(String dir) {
    setState(() {
      if (!_collapsedDirs.remove(dir)) {
        _collapsedDirs.add(dir);
      }
    });
  }

  Future<void> _openOrResume(AgentConversation conv, {required bool resume}) async {
    final host = ref.read(activeHostProvider);
    if (isDshAgentId(conv.agent)) {
      final nativeSessionId = conv.nativeId ?? conv.ownerSessionId;
      if (nativeSessionId != null && nativeSessionId.isNotEmpty) {
        if (ref.read(activeHostProvider) != host) return;
        ref.read(currentSessionProvider.notifier).select(nativeSessionId);
        ref.read(agentWorkbenchProvider.notifier).showNative(nativeSessionId);
        widget.onClose();
        return;
      }
    }

    final workbench = ref.read(agentWorkbenchProvider.notifier);
    final String tabKey;
    try {
      tabKey = workbench.open(conv);
    } catch (error) {
      if (!mounted || ref.read(activeHostProvider) != host) return;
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
    ref.read(agentSidebarSeenProvider.notifier).markSeen(conv.id, conv.updatedAt);

    if (!resume) {
      widget.onClose();
      return;
    }

    if (_resumingId != null) return;

    setState(() => _resumingId = conv.id);
    try {
      await workbench.resume(tabKey);
      if (!mounted || ref.read(activeHostProvider) != host) return;
      widget.onClose();
    } catch (error) {
      if (!mounted || ref.read(activeHostProvider) != host) return;
      final detail = describeCollaborationError(error);
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(context.l10n.agentSidebarHistoryResumeFailed(detail.isEmpty ? error.toString() : detail)),
            persist: false,
          ),
        );
    } finally {
      if (mounted && _resumingId == conv.id) {
        setState(() => _resumingId = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final host = ref.watch(activeHostProvider);
    final selectedWorkspace = ref.watch(selectedWorkspaceProvider);
    final workspacePath = selectedWorkspace?.path;
    _syncHostAndWorkspace(host, workspacePath);

    final effectiveAll = _allWorkspaces || workspacePath == null;
    final effectiveScope = effectiveAll ? 'all' : 'workspace';
    final effectiveCwd = effectiveAll ? null : workspacePath;
    final catalog = ref.watch(agentConversationCatalogProvider).value ?? const <AgentConversationAgent>[];
    final activeFilter = _agentFilter != null && catalog.any((a) => a.id == _agentFilter) ? _agentFilter : null;

    final queries = [
      for (final cursor in _cursors)
        AgentHistoryQuery(
          cwd: effectiveCwd,
          scope: effectiveScope,
          agent: activeFilter,
          query: _query.isEmpty ? null : _query,
          cursor: cursor,
        ),
    ];
    final pages = [for (final q in queries) ref.watch(agentConversationHistoryProvider(q))];
    final knownTitles = ref.watch(agentConversationTitlesProvider);

    // Merge server pages in order, deduplicating by conversation.id on this host.
    final seenIds = <String>{};
    final conversations = <AgentConversation>[];
    for (final asyncPage in pages) {
      final page = asyncPage.value;
      if (page == null) continue;
      for (final row in page.conversations) {
        if (seenIds.add(row.id)) {
          conversations.add(row);
        }
      }
    }

    final firstPage = pages.first;
    final lastPage = pages.last;
    final nextCursor = lastPage.value?.nextCursor;
    final canLoadMore = nextCursor != null && nextCursor.isNotEmpty && !_cursors.contains(nextCursor);
    final loadingMore = pages.length > 1 && lastPage.isLoading;
    final loadMoreError = pages.length > 1 && lastPage.hasError;

    // Workspace path -> title lookup for clean directory group labels.
    final workspaces = ref.watch(workspacesProvider.select((s) => s.workspaces));
    final workspaceTitles = <String, String>{
      for (final w in workspaces) normalizeConversationDir(w.path): workspaceTitle(w),
    };

    // Group conversations by normalized cwd directory.
    final groupsByDir = <String, List<AgentConversation>>{};
    for (final conv in conversations) {
      final dir = normalizeConversationDir(conv.cwd);
      groupsByDir.putIfAbsent(dir, () => []).add(conv);
    }
    final dirGroups = groupsByDir.entries.toList()
      ..sort((a, b) {
        final aLatest = a.value.first.updatedAt;
        final bLatest = b.value.first.updatedAt;
        final byTime = bLatest.compareTo(aLatest);
        return byTime != 0 ? byTime : a.key.compareTo(b.key);
      });

    final clock = widget.now ?? DateTime.now();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Scope toggle (viewport workspace vs all workspaces on this host) + agent filter chips.
        // Keep the fixed chip row outside any vertical edge fade and clear the
        // chip canvas on drawer/page glass (matching DrawerFilterBar).
        Theme(
          data: theme.copyWith(canvasColor: Colors.transparent),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.fromLTRB(widget.horizontalPadding, 2, widget.horizontalPadding, 6),
            child: Row(
              children: [
                if (workspacePath != null) ...[
                  CapsuleChoiceChip(
                    key: AgentHistoryView.scopeWorkspaceKey,
                    icon: AppIcons.workspace,
                    label: l10n.agentSidebarScopeWorkspace,
                    selected: !effectiveAll,
                    onSelected: () => _setScope(allWorkspaces: false),
                  ),
                  const SizedBox(width: 6),
                ],
                CapsuleChoiceChip(
                  key: AgentHistoryView.scopeAllKey,
                  icon: AppIcons.conversations,
                  label: l10n.agentSidebarScopeAll,
                  selected: effectiveAll,
                  onSelected: () => _setScope(allWorkspaces: true),
                ),
                if (catalog.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Container(width: 1, height: 18, color: theme.colorScheme.outlineVariant),
                  const SizedBox(width: 8),
                  CapsuleChoiceChip(
                    key: AgentHistoryView.agentFilterKey(null),
                    label: l10n.agentSidebarAllAgents,
                    selected: activeFilter == null,
                    onSelected: () => _setAgent(null),
                  ),
                  for (final agent in catalog) ...[
                    const SizedBox(width: 6),
                    Builder(
                      builder: (context) {
                        final selected = activeFilter == agent.id;
                        final dark = theme.brightness == Brightness.dark;
                        final chipSurface = selected ? (dark ? Brightness.light : Brightness.dark) : theme.brightness;
                        return CapsuleChoiceChip(
                          key: AgentHistoryView.agentFilterKey(agent.id),
                          avatar: AgentBrandMark(
                            agentId: agent.id,
                            size: 16,
                            surfaceBrightness: chipSurface,
                            unknownColor: selected ? theme.colorScheme.surface : theme.colorScheme.onSurfaceVariant,
                          ),
                          label: agentDisplayName(agent.id, l10n),
                          selected: selected,
                          onSelected: () => _setAgent(selected ? null : agent.id),
                        );
                      },
                    ),
                  ],
                ],
              ],
            ),
          ),
        ),
        Expanded(
          child: _buildBody(
            context: context,
            firstPage: firstPage,
            dirGroups: dirGroups,
            knownTitles: knownTitles,
            workspaceTitles: workspaceTitles,
            clock: clock,
            canLoadMore: canLoadMore,
            nextCursor: nextCursor,
            loadingMore: loadingMore,
            loadMoreError: loadMoreError,
            onRetryFirst: () => ref.invalidate(agentConversationHistoryProvider(queries.first)),
            onRetryLast: () => ref.invalidate(agentConversationHistoryProvider(queries.last)),
            isFiltered: _query.isNotEmpty || activeFilter != null,
          ),
        ),
      ],
    );
  }

  Widget _buildBody({
    required BuildContext context,
    required AsyncValue<AgentConversationPage> firstPage,
    required List<MapEntry<String, List<AgentConversation>>> dirGroups,
    required Map<String, String> knownTitles,
    required Map<String, String> workspaceTitles,
    required DateTime clock,
    required bool canLoadMore,
    required String? nextCursor,
    required bool loadingMore,
    required bool loadMoreError,
    required VoidCallback onRetryFirst,
    required VoidCallback onRetryLast,
    required bool isFiltered,
  }) {
    final l10n = context.l10n;
    if (firstPage.isLoading && dirGroups.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2)),
        ),
      );
    }
    if (firstPage.hasError && dirGroups.isEmpty) {
      return ScrollEdgeFade(
        child: Center(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              widget.horizontalPadding + 10,
              20,
              widget.horizontalPadding + 10,
              widget.bottomPadding + 4,
            ),
            child: EmptyView(
              compact: true,
              icon: AppIcons.offline,
              title: l10n.agentSidebarHistoryLoadFailed,
              message: describeCollaborationError(firstPage.error),
              actionLabel: l10n.commonRetry,
              onAction: onRetryFirst,
            ),
          ),
        ),
      );
    }
    if (dirGroups.isEmpty) {
      return ScrollEdgeFade(
        child: Center(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              widget.horizontalPadding + 10,
              20,
              widget.horizontalPadding + 10,
              widget.bottomPadding + 4,
            ),
            child: EmptyView(
              compact: true,
              icon: isFiltered ? AppIcons.noResults : AppIcons.history,
              title: isFiltered ? l10n.agentSidebarHistoryEmptyFiltered : l10n.agentSidebarHistoryEmpty,
            ),
          ),
        ),
      );
    }

    return ScrollEdgeFade(
      child: ListView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        physics: AppMotion.scrollPhysics(context),
        padding: EdgeInsets.fromLTRB(widget.horizontalPadding, 2, widget.horizontalPadding, widget.bottomPadding),
        children: [
        for (final group in dirGroups) ...[
          _DirectoryGroupHeader(
            key: AgentHistoryView.dirHeaderKey(group.key),
            dir: group.key,
            title: conversationDirTitle(group.key, workspaceTitlesByPath: workspaceTitles, l10n: l10n),
            count: group.value.length,
            collapsed: _collapsedDirs.contains(group.key),
            onTap: () => _toggleDir(group.key),
          ),
          if (!_collapsedDirs.contains(group.key))
            for (final conv in group.value)
              _HistoryConversationCard(
                key: AgentHistoryView.rowKey(conv.id),
                conversation: conv,
                titleOverride: isPlaceholderAgentConversationTitle(conv.title, conv.agent)
                    ? knownTitles[conv.id]
                    : null,
                now: clock,
                expanded: _expandedPreviewIds.contains(conv.id),
                resuming: _resumingId == conv.id,
                onTogglePreview: () => _togglePreview(conv.id),
                onOpen: () => unawaited(_openOrResume(conv, resume: false)),
                onResume: conv.canResume ? () => unawaited(_openOrResume(conv, resume: true)) : null,
              ),
        ],
        if (loadingMore)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 8),
                Text(
                  l10n.agentSidebarHistoryLoadingMore,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
                ),
              ],
            ),
          )
        else if (loadMoreError)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Center(
              child: TextButton.icon(
                onPressed: onRetryLast,
                icon: const Icon(AppIcons.retry, size: 16),
                label: Text(l10n.commonRetry),
              ),
            ),
          )
        else if (canLoadMore)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Center(
              child: OutlinedButton(
                key: AgentHistoryView.loadMoreKey,
                onPressed: () => _loadNextPage(nextCursor!),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(120, 36),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                ),
                child: Text(l10n.agentSidebarHistoryLoadMore),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DirectoryGroupHeader extends StatelessWidget {
  const _DirectoryGroupHeader({
    super.key,
    required this.dir,
    required this.title,
    required this.count,
    required this.collapsed,
    required this.onTap,
  });

  final String dir;
  final String title;
  final int count;
  final bool collapsed;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    return Semantics(
      header: true,
      button: true,
      expanded: !collapsed,
      child: InkWell(
        onTap: onTap,
        customBorder: Squircle.border(AppShape.sm),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(6, 10, 6, 6),
          child: Row(
            children: [
              Icon(AppIcons.workspace, size: 15, color: colors.textTertiary),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(color: theme.colorScheme.onSurface),
                    ),
                    if (dir.isNotEmpty && dir != title)
                      Text(
                        dir,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Text('$count', style: AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: colors.textTertiary))),
              const SizedBox(width: 2),
              Icon(collapsed ? AppIcons.disclosure : AppIcons.expand, size: 15, color: colors.textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

class _HistoryConversationCard extends StatelessWidget {
  const _HistoryConversationCard({
    super.key,
    required this.conversation,
    this.titleOverride,
    required this.now,
    required this.expanded,
    required this.resuming,
    required this.onTogglePreview,
    required this.onOpen,
    required this.onResume,
  });

  final AgentConversation conversation;
  final String? titleOverride;
  final DateTime now;
  final bool expanded;
  final bool resuming;
  final VoidCallback onTogglePreview;
  final VoidCallback onOpen;
  final VoidCallback? onResume;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final title = agentConversationDisplayTitle(
      agent: conversation.agent,
      conversation: conversation,
      titleOverride: titleOverride,
      l10n: l10n,
    );
    final statusTone = agentConversationStatusTone(conversation.status);
    final statusLabel = agentConversationStatusLabel(conversation.status, l10n);
    final timeLabel = formatConversationTime(conversation.updatedAt, now, l10n);
    final lastMsg = conversation.lastMessage?.trim();
    final nativeId = conversation.nativeId?.trim();
    final model = conversation.model?.trim();
    const actionTarget = BoxConstraints(minWidth: kMinInteractiveDimension, minHeight: kMinInteractiveDimension);

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: scheme.surfaceContainerHighest.withValues(alpha: theme.brightness == Brightness.dark ? 0.34 : 0.45),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(AppShape.md),
          side: BorderSide(color: scheme.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onOpen,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    AgentProviderMark(
                      agentId: conversation.agent,
                      size: 20,
                      semanticLabel: agentDisplayName(conversation.agent, l10n),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w500,
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      timeLabel,
                      style: AppType.tabular(theme.textTheme.labelSmall!.copyWith(color: colors.textTertiary)),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        StatusDot(tone: statusTone, size: 6),
                        const SizedBox(width: 4),
                        Text(statusLabel, style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary)),
                      ],
                    ),
                    if (model != null && model.isNotEmpty)
                      Text(
                        model,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary),
                      ),
                    if (nativeId != null && nativeId.isNotEmpty)
                      Text(
                        l10n.agentSidebarHistoryNativeId(shortNativeId(nativeId)),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.tabular(theme.textTheme.labelSmall!.copyWith(color: colors.textTertiary)),
                      ),
                  ],
                ),
                if (!expanded && lastMsg != null && lastMsg.isNotEmpty) ...[
                  const SizedBox(height: 5),
                  Text(
                    lastMsg,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ],
                const SizedBox(height: 6),
                Wrap(
                  // Keep keyboard focus when expanding the preview removes the last-message line above.
                  key: const ValueKey('history-actions'),
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    InkWell(
                      key: AgentHistoryView.previewToggleKey(conversation.id),
                      onTap: onTogglePreview,
                      customBorder: const StadiumBorder(),
                      child: Container(
                        constraints: actionTarget,
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              expanded ? AppIcons.collapse : AppIcons.expand,
                              size: 14,
                              color: scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 4),
                            Text(
                              expanded ? l10n.agentSidebarHistoryHidePreview : l10n.agentSidebarHistoryPreview,
                              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (onResume != null)
                      InkWell(
                        key: AgentHistoryView.resumeButtonKey(conversation.id),
                        onTap: resuming ? null : onResume,
                        customBorder: const StadiumBorder(),
                        child: Container(
                          constraints: actionTarget,
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (resuming)
                                const SizedBox.square(dimension: 12, child: CircularProgressIndicator(strokeWidth: 1.8))
                              else
                                Icon(AppIcons.play, size: 13, color: scheme.primary),
                              const SizedBox(width: 4),
                              Text(
                                resuming ? l10n.agentSidebarHistoryResuming : l10n.agentSidebarHistoryResume,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: scheme.primary,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
                if (expanded) ...[const SizedBox(height: 6), _TranscriptPreviewPanel(conversationId: conversation.id)],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TranscriptPreviewPanel extends ConsumerWidget {
  const _TranscriptPreviewPanel({required this.conversationId});

  final String conversationId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final asyncItems = ref.watch(agentConversationTranscriptProvider(conversationId));

    return Container(
      padding: const EdgeInsets.all(8),
      decoration: ShapeDecoration(
        color: theme.colorScheme.surface.withValues(alpha: theme.brightness == Brightness.dark ? 0.55 : 0.7),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(AppShape.sm),
          side: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
      ),
      child: asyncItems.when(
        loading: () => const Center(
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 6),
            child: SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 1.8)),
          ),
        ),
        error: (_, _) => Text(
          l10n.agentSidebarHistoryPreviewFailed,
          style: theme.textTheme.bodySmall?.copyWith(color: colors.danger),
        ),
        data: (items) {
          if (items.isEmpty) {
            return Text(
              l10n.agentSidebarHistoryPreviewEmpty,
              style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
            );
          }
          final recent = items.length > 4 ? items.sublist(items.length - 4) : items;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < recent.length; i++) ...[
                if (i > 0)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Divider(height: 1, color: theme.colorScheme.outlineVariant),
                  ),
                _PreviewItemLine(item: recent[i]),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _PreviewItemLine extends StatelessWidget {
  const _PreviewItemLine({required this.item});

  final CollaborationItem item;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final role = switch (item.kind.trim().toLowerCase()) {
      'user' => l10n.agentSidebarPreviewRoleUser,
      'assistant' => l10n.agentSidebarPreviewRoleAssistant,
      _ => item.title.trim().isNotEmpty ? item.title.trim() : l10n.agentSidebarPreviewRoleTool,
    };
    final body = item.text.trim().isNotEmpty ? item.text.trim() : item.title.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          role,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary, fontWeight: FontWeight.w600),
        ),
        if (body.isNotEmpty)
          Text(
            body,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurface),
          ),
      ],
    );
  }
}
