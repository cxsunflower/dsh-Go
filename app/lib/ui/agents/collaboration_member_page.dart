// Workspace page for one external collaboration task (Claude Code, Codex, or
// Antigravity).
//
// * Shares a single `task.terminalId` under `leadId` via a page-level
//   `taskTerminalProvider` watch, rendering only the active Touch Transcript
//   or Raw Terminal pane so the PTY attachment is never dropped, no second
//   agent is spawned, and offstage semantics never conflict.
// * Uses the ambient DSH theme (`Theme.of(context)`, `DshColors.of(context)`,
//   `DshSurfaces.of(context)`) and native DSH components (`showAppSheet`,
//   `SheetTitleBar`, `SheetGroup`, `ListPageRow`, `showAppDialog`,
//   `CollaborationAgentBadge`, `CollaborationModeBadge`) across the touch UI,
//   while `CollaborationTerminalView` honors the resolved CLI theme
//   (`board.themes[task.agent]`) in the raw terminal.
// * Polls `collaborationTranscriptProvider` strictly while the Touch Transcript
//   view is visible and the app is resumed.
// * Renders actual ordered transcript items (`user`, `assistant`, `tool`,
//   `tool-result`) without fabricating tool calls or guessing approvals; shows
//   an always-visible affordance to open the real terminal while running.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/collaboration_state.dart';
import '../../state/hosts_state.dart';
import '../../state/provider_transcript_state.dart';
import '../../state/read_list_identity.dart';
import '../../state/terminal_state.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/list_page_row.dart';
import '../common/sheet_title_bar.dart';
import '../common/side_insets.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_brand_mark.dart';
import 'collaboration_sheets.dart';
import 'collaboration_terminal_view.dart';
import 'provider_theme.dart';
import 'provider_transcript_widgets.dart';

enum CollaborationMemberViewMode { transcript, terminal }

class CollaborationMemberPage extends ConsumerStatefulWidget {
  const CollaborationMemberPage({
    super.key,
    required this.leadId,
    required this.task,
    this.hostTheme,
    this.initialMode = CollaborationMemberViewMode.transcript,
  });

  final String leadId;
  final CollaborationTask task;

  /// Optional override; defaults to `board.themes[task.agent]` from
  /// [collaborationBoardProvider].
  final String? hostTheme;
  final CollaborationMemberViewMode initialMode;

  static Route<void> route({
    required String leadId,
    required CollaborationTask task,
    String? hostTheme,
    CollaborationMemberViewMode initialMode = CollaborationMemberViewMode.transcript,
  }) => MaterialPageRoute<void>(
    builder: (_) => CollaborationMemberPage(
      leadId: leadId,
      task: task,
      hostTheme: hostTheme,
      initialMode: initialMode,
    ),
  );

  @override
  ConsumerState<CollaborationMemberPage> createState() => _CollaborationMemberPageState();
}

class _CollaborationMemberPageState extends ConsumerState<CollaborationMemberPage> {
  late CollaborationMemberViewMode _mode = widget.initialMode;
  final _composer = TextEditingController();
  late final AppLifecycleListener _lifecycle;
  bool _appResumed = true;
  bool _mutating = false;
  bool _sending = false;

  CollaborationTaskKey get _transcriptKey => (leadId: widget.leadId, taskId: widget.task.id);

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () {
        _appResumed = true;
        _syncTranscriptVisibility();
        final terminalId = _currentTask().terminalId;
        if (terminalId != null && terminalId.isNotEmpty) {
          ref.read(taskTerminalProvider((leadId: widget.leadId, terminalId: terminalId)).notifier).reconnectIfNeeded();
        }
        unawaited(ref.read(collaborationBoardProvider(widget.leadId).notifier).refresh());
      },
      onPause: () {
        _appResumed = false;
        _syncTranscriptVisibility();
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncTranscriptVisibility();
    });
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _composer.dispose();
    super.dispose();
  }

  CollaborationTask _currentTask() {
    final board = ref.read(collaborationBoardProvider(widget.leadId)).value;
    if (board != null) {
      for (final t in board.tasks) {
        if (t.id == widget.task.id) return t;
      }
    }
    return widget.task;
  }

  void _syncTranscriptVisibility() {
    if (!mounted) return;
    final visible = _appResumed && _mode == CollaborationMemberViewMode.transcript;
    ref.read(collaborationTranscriptProvider(_transcriptKey).notifier).setVisible(visible);
  }

  void _setMode(CollaborationMemberViewMode next) {
    if (_mode == next) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _mode = next);
    _syncTranscriptVisibility();
  }

  Future<void> _sendComposer(TaskTerminalKey terminalKey) async {
    final exactText = _composer.text;
    if (exactText.trim().isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      final ok = await ref.read(taskTerminalProvider(terminalKey).notifier).sendLine(exactText);
      if (!ok || !mounted) return;
      if (_composer.text == exactText) {
        _composer.clear();
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _completeTask(CollaborationTask task) async {
    if (_mutating) return;
    setState(() => _mutating = true);
    try {
      await ref.read(collaborationBoardProvider(widget.leadId).notifier).completeTask(task.id);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.collabUpdateFailed(_errorText(error)))),
      );
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
  }

  Future<void> _cancelTask(CollaborationTask task) async {
    if (_mutating) return;
    if (task.status == 'running') {
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (dialog) {
          final colors = DshColors.of(dialog);
          final l10n = dialog.l10n;
          return AlertDialog(
            title: Text(l10n.collabCancelTaskConfirm(task.title)),
            content: Text(l10n.collabCancelTaskConfirmBody),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: Text(l10n.commonCancel),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: colors.danger,
                  foregroundColor: colors.onDanger,
                ),
                onPressed: () => Navigator.pop(dialog, true),
                child: Text(l10n.collabCancelTask),
              ),
            ],
          );
        },
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() => _mutating = true);
    try {
      await ref.read(collaborationBoardProvider(widget.leadId).notifier).cancelTask(task.id);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.collabUpdateFailed(_errorText(error)))),
      );
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
  }

  Future<void> _showTaskDetails(CollaborationTask task, ProviderVisualSpec spec) {
    final l10n = context.l10n;
    final active = task.status == 'pending' || task.status == 'running';
    return showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheet) {
        final theme = Theme.of(sheet);
        final colors = DshColors.of(sheet);
        final media = MediaQuery.of(sheet);
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: media.size.height * 0.85),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar(task.title, maxLines: 2),
              Flexible(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(kSheetGutter, 4, kSheetGutter, media.padding.bottom + 20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          ProviderStatusPill(spec: spec, status: task.status),
                          CollaborationAgentBadge(agentId: task.agent),
                          CollaborationModeBadge(agentId: task.agent, write: task.write),
                          if (task.sourceTaskId case final src? when src.isNotEmpty)
                            ProviderMetaChip(spec: spec, label: l10n.collabSourceWorktreeTag(src)),
                        ],
                      ),
                      if (task.description.trim().isNotEmpty) ...[
                        const SizedBox(height: 16),
                        SelectableText(
                          task.description.trim(),
                          style: theme.textTheme.bodyMedium?.copyWith(height: 1.55),
                        ),
                      ],
                      const SizedBox(height: 16),
                      SheetGroup(
                        margin: EdgeInsets.zero,
                        children: [
                          ListPageRow(title: l10n.botsTaskId, value: task.id),
                          if (task.cwd case final cwd? when cwd.isNotEmpty)
                            ListPageRow(title: l10n.collabTaskWorktree, value: cwd),
                          if (task.blockedBy.isNotEmpty)
                            ListPageRow(
                              title: l10n.botsDependencies,
                              value: task.blockedBy.join(l10n.botsNameSeparator),
                            ),
                        ],
                      ),
                      ..._buildTaskOutcomeWidgets(
                        sheet,
                        task: task,
                        topGap: 12,
                        showStatusFallback: false,
                      ),
                      if (active) ...[
                        const SizedBox(height: 18),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton(
                                key: const ValueKey('collab-member-cancel'),
                                onPressed: _mutating
                                    ? null
                                    : () {
                                        Navigator.pop(sheet);
                                        unawaited(_cancelTask(task));
                                      },
                                style: OutlinedButton.styleFrom(
                                  minimumSize: const Size(0, 44),
                                  foregroundColor: colors.danger,
                                  side: BorderSide(color: colors.danger.withValues(alpha: 0.45)),
                                ),
                                child: Text(l10n.collabCancelTask),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: FilledButton(
                                key: const ValueKey('collab-member-complete'),
                                onPressed: _mutating
                                    ? null
                                    : () {
                                        Navigator.pop(sheet);
                                        unawaited(_completeTask(task));
                                      },
                                style: FilledButton.styleFrom(minimumSize: const Size(0, 44)),
                                child: Text(l10n.collabCompleteTask),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final ambient = Theme.of(context);
    final board = ref.watch(collaborationBoardProvider(widget.leadId)).value;
    CollaborationTask task = widget.task;
    if (board != null) {
      for (final candidate in board.tasks) {
        if (candidate.id == widget.task.id) {
          task = candidate;
          break;
        }
      }
    }

    final hostTheme = widget.hostTheme ?? board?.themes[task.agent];
    final spec = ProviderVisualSpec.of(task.agent, ambient.brightness, hostTheme: hostTheme);
    final agent = CollaborationAgent.tryParse(task.agent);
    final terminalId = task.terminalId;
    final hasTerminal = terminalId != null && terminalId.isNotEmpty;
    final terminalKey = hasTerminal ? (leadId: widget.leadId, terminalId: terminalId) : null;
    // Keep the shared terminal provider alive across mode switches so PTY is never lost.
    final terminalState = terminalKey == null ? null : ref.watch(taskTerminalProvider(terminalKey));
    final transcriptAsync = ref.watch(collaborationTranscriptProvider(_transcriptKey));
    final ownerKey = providerTranscriptOwnerKey(
      ref.watch(activeHostProvider),
      ref.watch(readListIdentityProvider),
    );
    final conversationKey = 'collab:${widget.leadId}:${widget.task.id}';
    final padding = MediaQuery.paddingOf(context);
    final hairline = ambient.colorScheme.outlineVariant;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: dshSystemOverlay(ambient.brightness),
      child: Scaffold(
        key: ValueKey('collab-member-page-${spec.agentId}-${spec.themeId}'),
        backgroundColor: ambient.scaffoldBackgroundColor,
        body: SideSafeArea(
          child: Padding(
            padding: EdgeInsets.only(top: padding.top),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _ProviderTopBar(
                  spec: spec,
                  agent: agent,
                  task: task,
                  mode: _mode,
                  onBack: () => Navigator.of(context).maybePop(),
                  onMode: _setMode,
                  onReload: _mode == CollaborationMemberViewMode.transcript
                      ? () => unawaited(ref.read(collaborationTranscriptProvider(_transcriptKey).notifier).refresh())
                      : terminalKey != null && terminalState?.canReloadView == true
                      ? () => ref.read(taskTerminalProvider(terminalKey).notifier).reconnect()
                      : null,
                  onDetails: () => unawaited(_showTaskDetails(task, spec)),
                ),
                Container(height: 0.5, color: hairline),
                Expanded(
                  child: _mode == CollaborationMemberViewMode.transcript
                      ? _TouchTranscriptPane(
                          ownerKey: ownerKey,
                          conversationKey: conversationKey,
                          spec: spec,
                          agent: agent,
                          task: task,
                          transcriptAsync: transcriptAsync,
                          terminalState: terminalState,
                          terminalKey: terminalKey,
                          composerController: _composer,
                          sending: _sending || (terminalState?.sending ?? false),
                          onOpenTerminal: () => _setMode(CollaborationMemberViewMode.terminal),
                          onRetryTranscript: () =>
                              ref.read(collaborationTranscriptProvider(_transcriptKey).notifier).refresh(),
                          onTakeOver: terminalKey == null
                              ? null
                              : () => ref.read(taskTerminalProvider(terminalKey).notifier).reconnect(),
                          onSend: terminalKey == null ? null : () => unawaited(_sendComposer(terminalKey)),
                        )
                      : Padding(
                          padding: EdgeInsets.fromLTRB(12, 10, 12, 10 + padding.bottom),
                          child: CollaborationTerminalView(
                            leadId: widget.leadId,
                            terminalId: terminalId,
                            spec: spec,
                            active: true,
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ── Top bar & mode switch ────────────────────────────────────────────────────

class _ProviderTopBar extends StatelessWidget {
  const _ProviderTopBar({
    required this.spec,
    required this.agent,
    required this.task,
    required this.mode,
    required this.onBack,
    required this.onMode,
    required this.onDetails,
    required this.onReload,
  });

  final ProviderVisualSpec spec;
  final CollaborationAgent? agent;
  final CollaborationTask task;
  final CollaborationMemberViewMode mode;
  final VoidCallback onBack;
  final ValueChanged<CollaborationMemberViewMode> onMode;
  final VoidCallback onDetails;
  final VoidCallback? onReload;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final providerName = agentDisplayName(task.agent, l10n);
    final modeLabel = task.write ? l10n.collabWritable : agentReadOnlyLabel(task.agent, l10n);

    return Container(
      key: ValueKey('collab-member-header-${spec.agentId}'),
      color: theme.scaffoldBackgroundColor,
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 330;
          final compactButtonStyle = compact
              ? IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(36, 36),
                  fixedSize: const Size(36, 36),
                  padding: EdgeInsets.zero,
                )
              : null;
          final statusLine = Wrap(
            spacing: 6,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ProviderStatusPill(spec: spec, status: task.status),
              Text(
                [
                  providerName,
                  modeLabel,
                  if (task.sourceTaskId case final src? when src.isNotEmpty) l10n.collabSourceWorktreeTag(src),
                ].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(fontSize: 12, color: colors.textTertiary),
              ),
            ],
          );
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  IconButton(
                    key: const ValueKey('collab-member-back'),
                    onPressed: onBack,
                    tooltip: l10n.commonBack,
                    style: compactButtonStyle,
                    icon: Icon(AppIcons.back, size: 20, color: scheme.onSurface),
                  ),
                  ProviderMark(spec: spec, agent: agent, size: compact ? 28 : 34),
                  SizedBox(width: compact ? 8 : 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          task.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontSize: 15.5,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                        if (!compact) ...[
                          const SizedBox(height: 3),
                          statusLine,
                        ],
                      ],
                    ),
                  ),
                  if (onReload != null)
                    IconButton(
                      key: const ValueKey('collab-member-reload'),
                      onPressed: onReload,
                      tooltip: l10n.agentConvReload,
                      style: compactButtonStyle,
                      icon: Icon(AppIcons.refresh, size: 18, color: scheme.onSurfaceVariant),
                    ),
                  IconButton(
                    key: const ValueKey('collab-member-details'),
                    onPressed: onDetails,
                    tooltip: l10n.collabTaskDetails,
                    style: compactButtonStyle,
                    icon: Icon(AppIcons.more, size: 20, color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
              if (compact) ...[
                const SizedBox(height: 4),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: statusLine,
                ),
              ],
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: ProviderSurfaceSwitcher<CollaborationMemberViewMode>(
                  spec: spec,
                  value: mode,
                  leftValue: CollaborationMemberViewMode.transcript,
                  leftIcon: AppIcons.chat,
                  leftLabel: l10n.collabViewTranscript,
                  leftKey: const ValueKey('collab-member-mode-transcript'),
                  rightValue: CollaborationMemberViewMode.terminal,
                  rightIcon: AppIcons.terminal,
                  rightLabel: l10n.collabViewTerminal,
                  rightKey: const ValueKey('collab-member-mode-terminal'),
                  onChanged: onMode,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

// ── Touch transcript pane ────────────────────────────────────────────────────

class _TouchTranscriptPane extends StatelessWidget {
  const _TouchTranscriptPane({
    required this.ownerKey,
    required this.conversationKey,
    required this.spec,
    required this.agent,
    required this.task,
    required this.transcriptAsync,
    required this.terminalState,
    required this.terminalKey,
    required this.composerController,
    required this.sending,
    required this.onOpenTerminal,
    required this.onRetryTranscript,
    required this.onTakeOver,
    required this.onSend,
  });

  final String ownerKey;
  final String conversationKey;
  final ProviderVisualSpec spec;
  final CollaborationAgent? agent;
  final CollaborationTask task;
  final AsyncValue<List<CollaborationItem>> transcriptAsync;
  final TaskTerminalState? terminalState;
  final TaskTerminalKey? terminalKey;
  final TextEditingController composerController;
  final bool sending;
  final VoidCallback onOpenTerminal;
  final VoidCallback onRetryTranscript;
  final VoidCallback? onTakeOver;
  final VoidCallback? onSend;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final surfaces = DshSurfaces.of(context);
    final items = transcriptAsync.value;
    final hasTerminal = terminalKey != null;
    final showRunningTerminalBar = task.status == 'running' && hasTerminal;

    Widget content;
    if (transcriptAsync.isLoading && items == null) {
      content = Center(
        child: SizedBox.square(
          dimension: 22,
          child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
        ),
      );
    } else if (transcriptAsync.hasError && items == null) {
      content = Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.error, size: 28, color: colors.danger),
              const SizedBox(height: 10),
              Text(
                l10n.collabTranscriptLoadFailed,
                textAlign: TextAlign.center,
                style: theme.textTheme.titleSmall?.copyWith(color: scheme.onSurface),
              ),
              const SizedBox(height: 6),
              Text(
                _errorText(transcriptAsync.error!),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  OutlinedButton(onPressed: onRetryTranscript, child: Text(l10n.commonRetry)),
                  if (hasTerminal) FilledButton(onPressed: onOpenTerminal, child: Text(l10n.collabOpenLiveTerminal)),
                ],
              ),
            ],
          ),
        ),
      );
    } else if (items == null || items.isEmpty) {
      content = SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(18),
              decoration: ShapeDecoration(
                color: surfaces.card.fill,
                shape: AppShape.outlined(scheme.outlineVariant, width: 0.5),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      AgentBrandMark(agentId: agent?.id ?? task.agent, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          agentDisplayName(task.agent, l10n),
                          style: theme.textTheme.titleSmall?.copyWith(color: scheme.onSurface),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    l10n.collabTranscriptNotReady,
                    style: theme.textTheme.bodyMedium?.copyWith(height: 1.5, color: scheme.onSurfaceVariant),
                  ),
                  if (hasTerminal) ...[
                    const SizedBox(height: 14),
                    FilledButton.icon(
                      key: const ValueKey('collab-member-empty-open-terminal'),
                      onPressed: onOpenTerminal,
                      icon: const Icon(AppIcons.terminal, size: 16),
                      label: Text(l10n.collabOpenLiveTerminal),
                    ),
                  ],
                ],
              ),
            ),
            ..._buildTaskOutcomeWidgets(
              context,
              task: task,
              topGap: 12,
              showStatusFallback: true,
            ),
          ],
        ),
      );
    } else {
      content = ProviderTranscriptListView(
        ownerKey: ownerKey,
        conversationKey: conversationKey,
        spec: spec,
        agent: agent,
        items: items,
        itemKeyPrefix: 'collab-item-',
        listKey: ValueKey('collab-member-transcript-${spec.agentId}'),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        footer: _TaskOutcomeFooter(task: task, visibleItems: items),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showRunningTerminalBar)
          ProviderRunningTerminalBanner(
            key: const ValueKey('collab-member-running-terminal-banner'),
            spec: spec,
            onOpenTerminal: onOpenTerminal,
            buttonKey: const ValueKey('collab-member-banner-open-terminal'),
          ),
        Expanded(child: content),
        _ProviderComposer(
          spec: spec,
          agent: agent,
          terminalState: terminalState,
          hasTerminal: hasTerminal,
          controller: composerController,
          sending: sending,
          onSend: onSend,
          onTakeOver: onTakeOver,
          onOpenTerminal: onOpenTerminal,
        ),
      ],
    );
  }
}

// ── Shared outcome footer & terminal composer ────────────────────────────────

class _TaskOutcomeFooter extends StatelessWidget {
  const _TaskOutcomeFooter({required this.task, required this.visibleItems});

  final CollaborationTask task;
  final List<CollaborationItem> visibleItems;

  @override
  Widget build(BuildContext context) {
    final boxes = _buildTaskOutcomeWidgets(
      context,
      task: task,
      visibleItems: visibleItems,
      topGap: 0,
      betweenGap: 8,
      showStatusFallback: true,
    );
    if (boxes.isEmpty) return const SizedBox(height: 8);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: boxes);
  }
}

enum _OutcomeTone { success, neutral, danger, muted }

String? _lastVisibleAssistantText(List<CollaborationItem> items) {
  for (var i = items.length - 1; i >= 0; i--) {
    final item = items[i];
    if (item.kind == 'assistant') {
      final text = item.text.trim();
      if (text.isNotEmpty) return text;
    }
  }
  return null;
}

/// Builds status-accurate outcome cards shared by the transcript footer, empty
/// transcript view, and member details sheet:
/// * Green `Result` (`_OutcomeTone.success`) is reserved strictly for
///   `status == 'completed'`.
/// * Identical text already shown in the last visible assistant turn is not
///   repeated below the transcript.
/// * Non-completed summaries stay neutral/muted so running, failed, and
///   cancelled tasks never falsely suggest completion.
List<Widget> _buildTaskOutcomeWidgets(
  BuildContext context, {
  required CollaborationTask task,
  List<CollaborationItem> visibleItems = const [],
  double topGap = 0,
  double betweenGap = 10,
  required bool showStatusFallback,
}) {
  final l10n = context.l10n;
  final trimmedResult = task.result?.trim() ?? '';
  final trimmedError = task.error?.trim() ?? '';
  final lastAssistant = _lastVisibleAssistantText(visibleItems);
  final duplicatedByTranscript = trimmedResult.isNotEmpty && lastAssistant == trimmedResult;
  final cards = <Widget>[];

  if (trimmedResult.isNotEmpty && !duplicatedByTranscript) {
    switch (task.status) {
      case 'completed':
        cards.add(
          _OutcomeBox(
            key: const ValueKey('collab-member-outcome-result'),
            label: l10n.collabTaskResult,
            body: trimmedResult,
            tone: _OutcomeTone.success,
          ),
        );
      case 'cancelled':
        cards.add(
          _OutcomeBox(
            key: const ValueKey('collab-member-outcome-summary'),
            label: '${l10n.collabStatusCancelled} · ${l10n.botsSummary}',
            body: trimmedResult,
            tone: _OutcomeTone.muted,
          ),
        );
      default:
        // Running, pending, or failed partial summary: neutral surface, never green Result.
        cards.add(
          _OutcomeBox(
            key: const ValueKey('collab-member-outcome-summary'),
            label: l10n.botsSummary,
            body: trimmedResult,
            tone: _OutcomeTone.neutral,
          ),
        );
    }
  }

  if (trimmedError.isNotEmpty) {
    cards.add(
      _OutcomeBox(
        key: const ValueKey('collab-member-outcome-error'),
        label: l10n.collabTaskError,
        body: trimmedError,
        tone: _OutcomeTone.danger,
      ),
    );
  }

  if (showStatusFallback && cards.isEmpty) {
    if (task.status == 'failed') {
      cards.add(
        _OutcomeStatusNote(
          key: const ValueKey('collab-member-outcome-status'),
          icon: AppIcons.error,
          label: l10n.collabStatusFailed,
          tone: _OutcomeTone.danger,
        ),
      );
    } else if (task.status == 'cancelled') {
      cards.add(
        _OutcomeStatusNote(
          key: const ValueKey('collab-member-outcome-status'),
          icon: AppIcons.stopped,
          label: l10n.collabStatusCancelled,
          tone: _OutcomeTone.muted,
        ),
      );
    }
  }

  if (cards.isEmpty) return const [];
  final out = <Widget>[];
  if (topGap > 0) out.add(SizedBox(height: topGap));
  for (var i = 0; i < cards.length; i++) {
    if (i > 0) out.add(SizedBox(height: betweenGap));
    out.add(cards[i]);
  }
  return out;
}

class _OutcomeBox extends StatelessWidget {
  const _OutcomeBox({
    super.key,
    required this.label,
    required this.body,
    required this.tone,
  });

  final String label;
  final String body;
  final _OutcomeTone tone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final (Color bg, Color border, Color labelColor, Color bodyColor) = switch (tone) {
      _OutcomeTone.success => (
        colors.successContainer.withValues(alpha: 0.55),
        colors.success.withValues(alpha: 0.35),
        colors.onSuccessContainer,
        colors.onSuccessContainer,
      ),
      _OutcomeTone.danger => (
        colors.dangerContainer.withValues(alpha: 0.65),
        colors.danger.withValues(alpha: 0.35),
        colors.onDangerContainer,
        colors.onDangerContainer,
      ),
      _OutcomeTone.neutral => (
        scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        scheme.outlineVariant,
        scheme.onSurfaceVariant,
        scheme.onSurface,
      ),
      _OutcomeTone.muted => (
        scheme.surfaceContainerHighest.withValues(alpha: 0.4),
        scheme.outlineVariant,
        colors.textTertiary,
        scheme.onSurfaceVariant,
      ),
    };
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: ShapeDecoration(
        color: bg,
        shape: RoundedSuperellipseBorder(
          borderRadius: AppShape.radiusMd,
          side: BorderSide(color: border, width: 0.5),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700, color: labelColor),
          ),
          const SizedBox(height: 4),
          SelectableText(
            body,
            style: theme.textTheme.bodySmall?.copyWith(fontSize: 13.5, height: 1.5, color: bodyColor),
          ),
        ],
      ),
    );
  }
}

class _OutcomeStatusNote extends StatelessWidget {
  const _OutcomeStatusNote({
    super.key,
    required this.icon,
    required this.label,
    required this.tone,
  });

  final IconData icon;
  final String label;
  final _OutcomeTone tone;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final (Color bg, Color border, Color fg) = switch (tone) {
      _OutcomeTone.danger => (
        colors.dangerContainer.withValues(alpha: 0.65),
        colors.danger.withValues(alpha: 0.35),
        colors.onDangerContainer,
      ),
      _ => (
        scheme.surfaceContainerHighest.withValues(alpha: 0.4),
        scheme.outlineVariant,
        colors.textTertiary,
      ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: ShapeDecoration(
        color: bg,
        shape: RoundedSuperellipseBorder(
          borderRadius: AppShape.radiusMd,
          side: BorderSide(color: border, width: 0.5),
        ),
      ),
      child: Row(
        children: [
          Icon(icon, size: 15, color: fg),
          const SizedBox(width: 8),
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600, color: fg),
          ),
        ],
      ),
    );
  }
}

class _ProviderComposer extends StatelessWidget {
  const _ProviderComposer({
    required this.spec,
    required this.agent,
    required this.terminalState,
    required this.hasTerminal,
    required this.controller,
    required this.sending,
    required this.onSend,
    required this.onTakeOver,
    required this.onOpenTerminal,
  });

  final ProviderVisualSpec spec;
  final CollaborationAgent? agent;
  final TaskTerminalState? terminalState;
  final bool hasTerminal;
  final TextEditingController controller;
  final bool sending;
  final VoidCallback? onSend;
  final VoidCallback? onTakeOver;
  final VoidCallback onOpenTerminal;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final state = terminalState;
    final canType = hasTerminal && (state?.canType ?? false);
    final ended = state?.phase == TerminalPhase.ended || state?.phase == TerminalPhase.missing;

    final String hint;
    if (!hasTerminal) {
      hint = l10n.collabComposerUnavailableHint;
    } else if (ended) {
      hint = l10n.collabComposerEndedHint;
    } else if (!canType) {
      hint = l10n.collabComposerReadOnlyHint;
    } else {
      hint = switch (agent) {
        CollaborationAgent.claude => l10n.collabComposerClaudeHint,
        CollaborationAgent.codex => l10n.collabComposerCodexHint,
        CollaborationAgent.antigravity => l10n.collabComposerAntigravityHint,
        _ => l10n.collabComposerGenericHint,
      };
    }

    return ProviderComposerBar(
      spec: spec,
      agent: agent,
      controller: controller,
      canType: canType,
      busy: sending,
      hint: hint,
      onSend: onSend,
      showTerminalShortcut: hasTerminal,
      onOpenTerminal: onOpenTerminal,
      terminalState: state,
      onTakeOver: onTakeOver,
      fieldKey: const ValueKey('collab-member-composer'),
      sendKey: const ValueKey('collab-member-send'),
      terminalShortcutKey: const ValueKey('collab-member-composer-terminal'),
    );
  }
}

String _errorText(Object error) => providerErrorText(error);
