// Compact mixed-agent collaboration board backed by
// `collaborationBoardProvider(leadId)`. Lists real host-advertised workers,
// task statuses, true dependencies, manual task dispatch, and Lead goal
// decomposition. Native DSH tasks open their real child session; external
// tasks open `CollaborationMemberPage(leadId: leadId, task: task)`.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agents_state.dart';
import '../../state/collaboration_state.dart';
import '../common/capsule_chip.dart';
import '../common/empty_view.dart';
import '../common/fade_in.dart';
import '../common/list_page_row.dart';
import '../common/overview_card.dart' show OverviewChevron;
import '../common/segmented_pill.dart';
import '../common/status_chip.dart';
import '../features/feature_kit.dart' show QuietSpinner;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../workspace/github_work_page.dart';
import '../workspace/workspace_cleanup_page.dart';
import 'agent_brand_mark.dart';
import 'collaboration_member_page.dart';
import 'collaboration_sheets.dart';
import 'provider_theme.dart';

/// A single non-empty DAG stage after optional card filtering, preserving its
/// 1-based stage number from the complete task graph.
@immutable
class CollaborationDagStage {
  const CollaborationDagStage({required this.stageNumber, required this.tasks});

  final int stageNumber;
  final List<CollaborationTask> tasks;
}

/// Computes topological execution stages for [tasks] from `blockedBy` and
/// `sourceTaskId` edges so the DAG view shows clear dependency layers.
/// Cycles or unknown dependency references fall back gracefully without looping.
@visibleForTesting
List<List<CollaborationTask>> computeCollaborationDagStages(List<CollaborationTask> tasks) {
  if (tasks.isEmpty) return const [];
  final byId = {for (final t in tasks) t.id: t};
  final depth = <String, int>{};
  final visiting = <String>{};

  int resolveDepth(String id) {
    final cached = depth[id];
    if (cached != null) return cached;
    if (!visiting.add(id)) return 0; // Guard against cycles.
    final task = byId[id];
    var maxParent = -1;
    if (task != null) {
      final parents = <String>{
        ...task.blockedBy,
        if (task.sourceTaskId case final src? when src.isNotEmpty) src,
      };
      for (final depId in parents) {
        if (depId == id || !byId.containsKey(depId)) continue;
        final parentDepth = resolveDepth(depId);
        if (parentDepth > maxParent) maxParent = parentDepth;
      }
    }
    visiting.remove(id);
    final stage = maxParent + 1;
    depth[id] = stage;
    return stage;
  }

  final layers = <int, List<CollaborationTask>>{};
  for (final task in tasks) {
    final stage = resolveDepth(task.id);
    layers.putIfAbsent(stage, () => []).add(task);
  }
  final sortedKeys = layers.keys.toList()..sort();
  return [for (final k in sortedKeys) List.unmodifiable(layers[k]!)];
}

/// Computes topological stages from the complete [allTasks] graph and then
/// filters rendered cards to [visibleTasks], preserving original 1-based stage
/// numbers and omitting empty stage groups.
@visibleForTesting
List<CollaborationDagStage> computeVisibleCollaborationDagStages(
  List<CollaborationTask> allTasks,
  List<CollaborationTask> visibleTasks,
) {
  if (allTasks.isEmpty || visibleTasks.isEmpty) return const [];
  final fullStages = computeCollaborationDagStages(allTasks);
  final visibleIds = {for (final task in visibleTasks) task.id};
  return [
    for (var i = 0; i < fullStages.length; i++)
      if (fullStages[i].any((task) => visibleIds.contains(task.id)))
        CollaborationDagStage(
          stageNumber: i + 1,
          tasks: List.unmodifiable([
            for (final task in fullStages[i])
              if (visibleIds.contains(task.id)) task,
          ]),
        ),
  ];
}

enum _CollabViewMode { list, dag }

class CollaborationBoardView extends ConsumerStatefulWidget {
  const CollaborationBoardView({super.key, required this.leadId, this.onOpenLeadChat});

  final String leadId;

  /// Optional override for opening the Lead's chat after dispatching a goal.
  /// Defaults to selecting [leadId] and returning to the root chat route.
  final VoidCallback? onOpenLeadChat;

  static const boardKey = ValueKey<String>('collab-board');
  static const refreshButtonKey = ValueKey<String>('collab-refresh');
  static const newTaskButtonKey = ValueKey<String>('collab-new-task');
  static const leadGoalButtonKey = ValueKey<String>('collab-lead-goal');
  static const cleanupButtonKey = ValueKey<String>('collab-cleanup');
  static const githubButtonKey = ValueKey<String>('collab-github');
  static const viewModeSwitcherKey = ValueKey<String>('collab-view-mode');
  static const dagContainerKey = ValueKey<String>('collab-dag-view');
  static const agentFilterAllKey = ValueKey<String>('collab-filter-all');

  static Key agentFilterKey(String agentId) => ValueKey<String>('collab-filter-$agentId');
  static Key dagStageKey(int stage) => ValueKey<String>('collab-dag-stage-$stage');
  static Key dagNodeKey(String taskId) => ValueKey<String>('collab-dag-node-$taskId');
  static Key taskRowKey(String taskId) => ValueKey<String>('collab-task-$taskId');
  static Key taskActionKey(String taskId) => ValueKey<String>('collab-task-actions-$taskId');
  static Key taskCompleteKey(String taskId) => CollaborationTaskDetailSheet.completeKey(taskId);
  static Key taskCancelKey(String taskId) => CollaborationTaskDetailSheet.cancelKey(taskId);
  static Key taskOpenKey(String taskId) => CollaborationTaskDetailSheet.openKey(taskId);

  @override
  ConsumerState<CollaborationBoardView> createState() => _CollaborationBoardViewState();
}

class _CollaborationBoardViewState extends ConsumerState<CollaborationBoardView> {
  String? _selectedAgent;
  _CollabViewMode _viewMode = _CollabViewMode.list;

  void _openLeadChat() {
    final custom = widget.onOpenLeadChat;
    if (custom != null) {
      custom();
      return;
    }
    selectConversation(ref, widget.leadId);
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  void _openTask(CollaborationTask task, List<CollaborationTask> allTasks) {
    final isDsh = CollaborationAgent.tryParse(task.agent) == CollaborationAgent.dsh;
    if (isDsh) {
      final childId = task.sessionId;
      if (childId != null && childId.isNotEmpty) {
        selectSubagent(
          ref,
          SubagentAddress(parentSessionId: widget.leadId, childSessionId: childId, mode: SubagentMode.continuable),
        );
        Navigator.of(context).popUntil((route) => route.isFirst);
        return;
      }
      _openTaskDetails(task, allTasks);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CollaborationMemberPage(leadId: widget.leadId, task: task),
      ),
    );
  }

  void _openTaskDetails(CollaborationTask task, List<CollaborationTask> allTasks) {
    showCollaborationTaskDetailSheet(
      context,
      leadId: widget.leadId,
      task: task,
      allTasks: allTasks,
      onOpenTask: () => _openTask(task, allTasks),
      onOpenLeadChat: _openLeadChat,
    );
  }

  void _openCleanup() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => WorkspaceCleanupPage(leadId: widget.leadId)),
    );
  }

  void _openGitHub() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => GitHubWorkPage(leadSessionId: widget.leadId)),
    );
  }

  Future<void> _openCreateTask(CollaborationBoard board) async {
    await showCreateCollaborationTaskSheet(context, leadId: widget.leadId, board: board);
  }

  Future<void> _openLeadGoal(CollaborationBoard board) async {
    final sent = await showLeadGoalSheet(context, leadId: widget.leadId, availableAgents: board.agents);
    if (sent != true || !mounted) return;
    final l10n = context.l10n;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(l10n.collabGoalSent),
          persist: false,
          action: SnackBarAction(label: l10n.collabGoalOpenLead, onPressed: _openLeadChat),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final async = ref.watch(collaborationBoardProvider(widget.leadId));
    final board = async.value;

    if (board == null) {
      if (async.isLoading) {
        return const QuietSpinner(padding: EdgeInsets.symmetric(vertical: 40));
      }
      if (async.hasError) {
        final message = describeCollaborationError(async.error);
        return EmptyView(
          icon: AppIcons.team,
          title: l10n.collabBoardReadFailed,
          message: message.isEmpty ? null : message,
          actionLabel: l10n.commonRetry,
          onAction: () => ref.read(collaborationBoardProvider(widget.leadId).notifier).refresh(),
          compact: true,
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 24),
        );
      }
      return EmptyView(
        icon: AppIcons.team,
        title: l10n.collabBoardReadFailed,
        compact: true,
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 24),
      );
    }

    final agents = board.agents;
    final activeFilter = _selectedAgent != null && agents.contains(_selectedAgent) ? _selectedAgent : null;
    final allTasks = board.tasks;
    final tasksById = {for (final task in allTasks) task.id: task};
    final visibleTasks = activeFilter == null
        ? allTasks
        : [
            for (final task in allTasks)
              if (task.agent == activeFilter) task,
          ];
    final taskCountsByAgent = <String, int>{};
    for (final task in allTasks) {
      taskCountsByAgent[task.agent] = (taskCountsByAgent[task.agent] ?? 0) + 1;
    }

    final groups = <(String, List<CollaborationTask>)>[
      (
        l10n.collabStatusRunning,
        [
          for (final task in visibleTasks)
            if (task.status == 'running') task,
        ],
      ),
      (
        l10n.collabStatusPending,
        [
          for (final task in visibleTasks)
            if (task.status == 'pending') task,
        ],
      ),
      (
        l10n.collabStatusFailed,
        [
          for (final task in visibleTasks)
            if (task.status == 'failed') task,
        ],
      ),
      (
        l10n.collabStatusCompleted,
        [
          for (final task in visibleTasks)
            if (task.status == 'completed') task,
        ],
      ),
      (
        l10n.collabStatusCancelled,
        [
          for (final task in visibleTasks)
            if (task.status == 'cancelled') task,
        ],
      ),
    ];
    final knownStatuses = const {'running', 'pending', 'failed', 'completed', 'cancelled'};
    final otherTasks = [
      for (final task in visibleTasks)
        if (!knownStatuses.contains(task.status)) task,
    ];
    if (otherTasks.isNotEmpty) {
      groups.add((otherTasks.first.status, otherTasks));
    }

    var rowIndex = 0;

    return Column(
      key: CollaborationBoardView.boardKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              FilledButton.icon(
                key: CollaborationBoardView.newTaskButtonKey,
                onPressed: agents.isEmpty ? null : () => _openCreateTask(board),
                icon: const Icon(AppIcons.add, size: 18),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 44),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                ),
                label: Text(l10n.collabNewTask),
              ),
              OutlinedButton.icon(
                key: CollaborationBoardView.leadGoalButtonKey,
                onPressed: () => _openLeadGoal(board),
                icon: const Icon(AppIcons.goal, size: 18),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 44),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                ),
                label: Text(l10n.collabLeadGoal),
              ),
              OutlinedButton.icon(
                key: CollaborationBoardView.cleanupButtonKey,
                onPressed: _openCleanup,
                icon: const Icon(AppIcons.clearAll, size: 18),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 44),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                ),
                label: Text(l10n.workspaceCleanupAction),
              ),
              OutlinedButton.icon(
                key: CollaborationBoardView.githubButtonKey,
                onPressed: _openGitHub,
                icon: const Icon(AppIcons.fork, size: 18),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 44),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                ),
                label: Text(l10n.githubWorkTitle),
              ),
            ],
          ),
        ),
        if (allTasks.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: SegmentedPill<_CollabViewMode>(
              key: CollaborationBoardView.viewModeSwitcherKey,
              segments: [
                PillSegment(_CollabViewMode.list, l10n.collabViewModeList),
                PillSegment(_CollabViewMode.dag, l10n.collabViewModeDag),
              ],
              selected: _viewMode,
              onChanged: (mode) => setState(() => _viewMode = mode),
            ),
          ),
        if (agents.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 2, 24, 8),
            child: Semantics(
              header: true,
              child: Text(
                '${l10n.collabAgentsAvailable} · ${agents.length}',
                style: theme.textTheme.labelLarge?.copyWith(color: colors.textTertiary),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _WorkerFilterChip(
                  key: CollaborationBoardView.agentFilterAllKey,
                  label: allTasks.isEmpty ? l10n.collabAllAgents : '${l10n.collabAllAgents} · ${allTasks.length}',
                  selected: activeFilter == null,
                  onTap: () => setState(() => _selectedAgent = null),
                ),
                for (final agentId in agents)
                  _WorkerFilterChip(
                    key: CollaborationBoardView.agentFilterKey(agentId),
                    agentId: agentId,
                    label: (taskCountsByAgent[agentId] ?? 0) > 0
                        ? '${agentDisplayName(agentId, l10n)} · ${taskCountsByAgent[agentId]}'
                        : agentDisplayName(agentId, l10n),
                    selected: activeFilter == agentId,
                    onTap: () => setState(() => _selectedAgent = activeFilter == agentId ? null : agentId),
                  ),
              ],
            ),
          ),
        ],
        if (allTasks.isEmpty)
          EmptyView(
            icon: AppIcons.todo,
            title: l10n.collabNoTasks,
            message: l10n.collabNoTasksHint,
            compact: true,
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
          )
        else if (visibleTasks.isEmpty)
          EmptyView(
            icon: AppIcons.todo,
            title: l10n.collabNoTasks,
            actionLabel: l10n.collabAllAgents,
            onAction: () => setState(() => _selectedAgent = null),
            compact: true,
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
          )
        else if (_viewMode == _CollabViewMode.dag)
          _CollaborationDagView(
            allTasks: allTasks,
            visibleTasks: visibleTasks,
            tasksById: tasksById,
            onOpen: (task) => _openTask(task, allTasks),
            onDetails: (task) => _openTaskDetails(task, allTasks),
          )
        else
          for (final (title, list) in groups)
            if (list.isNotEmpty) ...[
              ListPageCard(
                title: '$title · ${list.length}',
                children: [
                  for (final task in list)
                    FadeSlideIn(
                      index: rowIndex++,
                      child: _CollaborationTaskRow(
                        key: CollaborationBoardView.taskRowKey(task.id),
                        task: task,
                        tasksById: tasksById,
                        onOpen: () => _openTask(task, allTasks),
                        onDetails: () => _openTaskDetails(task, allTasks),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 16),
            ],
        SizedBox(height: MediaQuery.paddingOf(context).bottom + 16),
      ],
    );
  }
}

class _WorkerFilterChip extends StatelessWidget {
  const _WorkerFilterChip({
    super.key,
    this.agentId,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String? agentId;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final chipSurface = selected ? (dark ? Brightness.light : Brightness.dark) : theme.brightness;
    return CapsuleChoiceChip(
      label: label,
      avatar: agentId == null
          ? null
          : AgentBrandMark(
              agentId: agentId!,
              size: 16,
              surfaceBrightness: chipSurface,
              unknownColor: selected ? scheme.surface : scheme.onSurfaceVariant,
            ),
      selected: selected,
      onSelected: onTap,
    );
  }
}

class _CollaborationTaskRow extends StatelessWidget {
  const _CollaborationTaskRow({
    super.key,
    required this.task,
    required this.tasksById,
    required this.onOpen,
    required this.onDetails,
  });

  final CollaborationTask task;
  final Map<String, CollaborationTask> tasksById;
  final VoidCallback onOpen;
  final VoidCallback onDetails;

  Widget _glyph(BuildContext context, bool blocked) {
    final colors = DshColors.of(context);
    final scheme = Theme.of(context).colorScheme;
    return switch (task.status) {
      'running' => const StatusDot(tone: StatusTone.busy, size: 10),
      'completed' => Icon(AppIcons.success, size: 20, color: colors.success),
      'failed' => Icon(AppIcons.stepFailed, size: 20, color: colors.danger),
      'cancelled' => Icon(AppIcons.stopped, size: 20, color: colors.textTertiary),
      _ when blocked => Icon(AppIcons.taskBlocked, size: 20, color: colors.warning),
      _ => Icon(AppIcons.pending, size: 20, color: scheme.outline),
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final (statusLabel, statusTone, blocked) = collaborationStatusInfo(task, tasksById, l10n);
    final depsText = task.blockedBy.isEmpty ? null : l10n.collabTaskBlockedBy(task.blockedBy.join(l10n.botsNameSeparator));
    final sourceId = task.sourceTaskId;
    final hasSource = sourceId != null && sourceId.isNotEmpty;
    final errorText = task.error?.trim();
    final resultText = task.result?.trim();

    return InkWell(
      onTap: onOpen,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 68),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(ListPageRow.horizontal, 12, 8, 12),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
              // Classic 3-column row reserves 44dp leading + 72dp trailing;
              // stack metadata across the full card width once the middle slot
              // gets tight (e.g. 274dp/320dp or 1.5x font scale).
              final compact = constraints.maxWidth - 116 < 168 * textScale;

              final titleWidget = Text(
                task.title,
                maxLines: compact ? 3 : 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyLarge?.copyWith(
                  fontSize: 15,
                  height: 1.35,
                  fontWeight: FontWeight.w500,
                ),
              );

              final chipsWrap = Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: StatusChip(tone: statusTone, label: statusLabel),
                  ),
                  CollaborationAgentBadge(agentId: task.agent),
                  CollaborationModeBadge(agentId: task.agent, write: task.write),
                  if (hasSource)
                    _MetaTag(
                      icon: AppIcons.fork,
                      label: l10n.collabSourceWorktreeTag(sourceId),
                    ),
                ],
              );

              final secondaryBody = <Widget>[
                if (depsText != null) ...[
                  const SizedBox(height: 6),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Icon(
                          blocked ? AppIcons.taskBlocked : AppIcons.link,
                          size: 13,
                          color: blocked ? colors.warning : colors.textTertiary,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          depsText,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: blocked ? colors.warning : colors.textTertiary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                if (errorText != null && errorText.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    errorText,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: colors.danger),
                  ),
                ] else if (resultText != null && resultText.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    resultText,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                  ),
                ],
              ];

              final detailsButton = IconButton(
                key: CollaborationBoardView.taskActionKey(task.id),
                onPressed: onDetails,
                tooltip: l10n.collabTaskDetails,
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                icon: Icon(AppIcons.more, size: 20, color: theme.colorScheme.onSurfaceVariant),
              );

              const chevron = Padding(
                padding: EdgeInsets.only(top: 12, right: 4),
                child: OverviewChevron(),
              );

              if (compact) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 24,
                          height: 24,
                          child: Center(child: _glyph(context, blocked)),
                        ),
                        const SizedBox(width: 8),
                        Expanded(child: titleWidget),
                        detailsButton,
                        chevron,
                      ],
                    ),
                    const SizedBox(height: 8),
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [chipsWrap, ...secondaryBody],
                      ),
                    ),
                  ],
                );
              }

              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: ListPageRow.glyphSlot,
                    height: 24,
                    child: Center(child: _glyph(context, blocked)),
                  ),
                  const SizedBox(width: ListPageRow.gap),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        titleWidget,
                        const SizedBox(height: 6),
                        chipsWrap,
                        ...secondaryBody,
                      ],
                    ),
                  ),
                  detailsButton,
                  chevron,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _CollaborationDagView extends StatelessWidget {
  const _CollaborationDagView({
    required this.allTasks,
    required this.visibleTasks,
    required this.tasksById,
    required this.onOpen,
    required this.onDetails,
  });

  final List<CollaborationTask> allTasks;
  final List<CollaborationTask> visibleTasks;
  final Map<String, CollaborationTask> tasksById;
  final ValueChanged<CollaborationTask> onOpen;
  final ValueChanged<CollaborationTask> onDetails;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final surfaces = DshSurfaces.of(context);
    final stages = computeVisibleCollaborationDagStages(allTasks, visibleTasks);
    final hasAnyDependencies = allTasks.any(
      (task) => task.blockedBy.isNotEmpty || (task.sourceTaskId?.isNotEmpty ?? false),
    );

    return Column(
      key: CollaborationBoardView.dagContainerKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < stages.length; i++) ...[
          Padding(
            key: CollaborationBoardView.dagStageKey(stages[i].stageNumber),
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: Row(
              children: [
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: StatusChip(
                      tone: StatusTone.idle,
                      label: !hasAnyDependencies && stages[i].stageNumber == 1
                          ? l10n.collabDagRootStage
                          : l10n.collabDagStageTitle(stages[i].stageNumber),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${stages[i].tasks.length}',
                  style: AppType.tabular(theme.textTheme.labelMedium!.copyWith(color: colors.textTertiary)),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final task in stages[i].tasks)
                  _DagTaskCard(
                    key: CollaborationBoardView.dagNodeKey(task.id),
                    task: task,
                    tasksById: tasksById,
                    surfaceColor: surfaces.card.fill,
                    onOpen: () => onOpen(task),
                    onDetails: () => onDetails(task),
                  ),
              ],
            ),
          ),
          if (i < stages.length - 1)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Center(
                child: Icon(AppIcons.scrollToBottom, size: 18, color: colors.textTertiary),
              ),
            ),
        ],
      ],
    );
  }
}

class _DagTaskCard extends StatelessWidget {
  const _DagTaskCard({
    super.key,
    required this.task,
    required this.tasksById,
    required this.surfaceColor,
    required this.onOpen,
    required this.onDetails,
  });

  final CollaborationTask task;
  final Map<String, CollaborationTask> tasksById;
  final Color surfaceColor;
  final VoidCallback onOpen;
  final VoidCallback onDetails;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final (statusLabel, statusTone, blocked) = collaborationStatusInfo(task, tasksById, l10n);

    final depIds = <String>{
      ...task.blockedBy,
      if (task.sourceTaskId case final src? when src.isNotEmpty) src,
    }.toList();
    final doneDeps = depIds.where((id) => tasksById[id]?.status == 'completed').length;
    final depNames = [
      for (final id in depIds)
        if (tasksById[id]?.title.trim() case final title? when title.isNotEmpty) title else id,
    ];
    final errorText = task.error?.trim();
    final resultText = task.result?.trim();

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: surfaceColor,
        shape: Squircle.border(
          AppShape.lg,
          side: BorderSide(
            color: task.status == 'failed'
                ? colors.danger.withValues(alpha: 0.45)
                : blocked
                ? colors.warning.withValues(alpha: 0.45)
                : scheme.outlineVariant,
            width: 0.75,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onOpen,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
                final compact = constraints.maxWidth - 80 < 168 * textScale;

                final titleWidget = Text(
                  task.title,
                  maxLines: compact ? 3 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                );

                final chipsWrap = Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: StatusChip(tone: statusTone, label: statusLabel),
                    ),
                    CollaborationAgentBadge(agentId: task.agent),
                    CollaborationModeBadge(agentId: task.agent, write: task.write),
                    if (depIds.isNotEmpty)
                      _MetaTag(
                        icon: blocked ? AppIcons.taskBlocked : AppIcons.link,
                        label: blocked
                            ? l10n.collabDagDepsWaiting(doneDeps, depIds.length)
                            : l10n.collabDagDepsReady(doneDeps, depIds.length),
                      ),
                  ],
                );

                final detailsButton = IconButton(
                  onPressed: onDetails,
                  tooltip: l10n.collabTaskDetails,
                  constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                  icon: Icon(AppIcons.more, size: 18, color: scheme.onSurfaceVariant),
                );

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: AgentBrandMark(agentId: task.agent, size: 22),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: compact
                              ? titleWidget
                              : Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    titleWidget,
                                    const SizedBox(height: 6),
                                    chipsWrap,
                                  ],
                                ),
                        ),
                        detailsButton,
                      ],
                    ),
                    if (compact) ...[
                      const SizedBox(height: 8),
                      Padding(padding: const EdgeInsets.only(right: 6), child: chipsWrap),
                    ],
                    if (depNames.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        '← ${depNames.join(l10n.botsNameSeparator)}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: blocked ? colors.warning : colors.textTertiary,
                        ),
                      ),
                    ],
                    if (errorText != null && errorText.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        errorText,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.danger),
                      ),
                    ] else if (resultText != null && resultText.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        resultText,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _MetaTag extends StatelessWidget {
  const _MetaTag({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: ShapeDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.65),
        shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(AppShape.sm)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: colors.textTertiary),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary),
            ),
          ),
        ],
      ),
    );
  }
}
