// Bottom sheets for mixed-agent collaboration: manual task creation, Lead goal
// auto-decomposition, and task details with complete/cancel actions.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/collaboration_state.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/capsule_chip.dart';
import '../common/expand_reveal.dart';
import '../common/list_page_row.dart';
import '../common/sheet_title_bar.dart';
import '../common/status_chip.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_brand_mark.dart';
import 'agent_ui_preferences.dart';
import 'provider_theme.dart';
import 'provider_transcript_widgets.dart';

/// Concise human-readable error text for collaboration actions.
String describeCollaborationError(Object? error) => switch (error) {
  DshRemoteException(:final message) when message.trim().isNotEmpty => message.trim(),
  DshHttpException(:final message) when message.trim().isNotEmpty => message.trim(),
  DshProtocolException(:final message) when message.trim().isNotEmpty => message.trim(),
  null => '',
  _ => error.toString(),
};

/// Returns whether [task] is still waiting on at least one unfinished dependency.
bool isCollaborationTaskBlocked(CollaborationTask task, Map<String, CollaborationTask> tasksById) {
  if (task.status != 'pending' || task.blockedBy.isEmpty) return false;
  for (final depId in task.blockedBy) {
    final dep = tasksById[depId];
    if (dep == null || dep.status != 'completed') return true;
  }
  return false;
}

/// Maps a task's real host status + dependency state to its localized label,
/// status tone, and blocked flag.
(String label, StatusTone tone, bool blocked) collaborationStatusInfo(
  CollaborationTask task,
  Map<String, CollaborationTask> tasksById,
  L10n l10n,
) {
  final blocked = isCollaborationTaskBlocked(task, tasksById);
  return switch (task.status) {
    'running' => (l10n.collabStatusRunning, StatusTone.busy, false),
    'completed' => (l10n.collabStatusCompleted, StatusTone.ok, false),
    'failed' => (l10n.collabStatusFailed, StatusTone.error, false),
    'cancelled' => (l10n.collabStatusCancelled, StatusTone.idle, false),
    'pending' => (l10n.collabStatusPending, blocked ? StatusTone.warn : StatusTone.idle, blocked),
    _ => (task.status, StatusTone.idle, false),
  };
}

/// Compact agent pill used on board rows and task details.
class CollaborationAgentBadge extends StatelessWidget {
  const CollaborationAgentBadge({super.key, required this.agentId});

  final String agentId;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bg = scheme.secondaryContainer;
    final fg = scheme.onSecondaryContainer;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: ShapeDecoration(
        color: bg,
        shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(AppShape.sm)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AgentBrandMark(agentId: agentId, size: 14, unknownColor: fg),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              agentDisplayName(agentId, l10n),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(color: fg, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

/// Compact tag showing writable vs provider-authentic read-only mode.
class CollaborationModeBadge extends StatelessWidget {
  const CollaborationModeBadge({super.key, required this.agentId, required this.write});

  final String agentId;
  final bool write;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final bg = write ? colors.infoContainer : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.7);
    final fg = write ? colors.onInfoContainer : colors.textTertiary;
    final label = write ? l10n.collabWritable : agentReadOnlyLabel(agentId, l10n);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: ShapeDecoration(
        color: bg,
        shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(AppShape.sm)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(write ? AppIcons.edit : AppIcons.lock, size: 12, color: fg),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(color: fg, fontWeight: FontWeight.w500),
            ),
          ),
        ],
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Manual task creation sheet

Future<CollaborationTask?> showCreateCollaborationTaskSheet(
  BuildContext context, {
  required String leadId,
  required CollaborationBoard board,
}) => showAppSheet<CollaborationTask>(
  context,
  isScrollControlled: true,
  builder: (_) => CreateCollaborationTaskSheet(leadId: leadId, board: board),
);

class CreateCollaborationTaskSheet extends ConsumerStatefulWidget {
  const CreateCollaborationTaskSheet({super.key, required this.leadId, required this.board});

  final String leadId;
  final CollaborationBoard board;

  static const sheetKey = ValueKey<String>('collab-create-task-sheet');
  static const titleFieldKey = ValueKey<String>('collab-create-title');
  static const descriptionFieldKey = ValueKey<String>('collab-create-description');
  static const writeSwitchKey = ValueKey<String>('collab-create-write');
  static const submitButtonKey = ValueKey<String>('collab-create-submit');
  static const sourceNoneKey = ValueKey<String>('collab-create-source-none');

  static Key agentOptionKey(String agentId) => ValueKey<String>('collab-create-agent-$agentId');
  static Key dependencyOptionKey(String taskId) => ValueKey<String>('collab-create-dep-$taskId');
  static Key sourceOptionKey(String taskId) => ValueKey<String>('collab-create-source-$taskId');
  static Key languageOptionKey(String lang) => ValueKey<String>('collab-create-lang-$lang');

  @override
  ConsumerState<CreateCollaborationTaskSheet> createState() => _CreateCollaborationTaskSheetState();
}

class _CreateCollaborationTaskSheetState extends ConsumerState<CreateCollaborationTaskSheet> {
  final _titleController = TextEditingController();
  final _descriptionController = TextEditingController();

  late String? _agent = widget.board.agents.isEmpty ? null : widget.board.agents.first;
  late String _language = ref.read(agentUiPreferencesProvider).orchestrationLanguage;
  bool _write = false;
  bool _writePickedByUser = false;
  final Set<String> _blockedBy = <String>{};
  String? _sourceTaskId;
  bool _submitting = false;
  String? _titleError;
  String? _submitError;
  String _requestId = newCollaborationRequestId();

  @override
  void initState() {
    super.initState();
    if (_agent case final agent?) {
      _write = ref.read(agentUiPreferencesProvider).collabWriteDefaultFor(agent);
    }
    _titleController.addListener(_onInputChanged);
    _descriptionController.addListener(_onInputChanged);
  }

  @override
  void dispose() {
    _titleController
      ..removeListener(_onInputChanged)
      ..dispose();
    _descriptionController
      ..removeListener(_onInputChanged)
      ..dispose();
    super.dispose();
  }

  void _onInputChanged() {
    _requestId = newCollaborationRequestId();
    if (_titleError != null && _titleController.text.trim().isNotEmpty) {
      setState(() => _titleError = null);
    }
  }

  void _mutateForm(VoidCallback update) {
    setState(() {
      _requestId = newCollaborationRequestId();
      _submitError = null;
      update();
    });
  }

  Future<void> _submit() async {
    final l10n = context.l10n;
    final title = _titleController.text.trim();
    if (title.isEmpty) {
      setState(() => _titleError = l10n.collabTitleRequired);
      return;
    }
    final agent = _agent;
    if (agent == null || agent.isEmpty || _submitting) return;
    setState(() {
      _submitting = true;
      _titleError = null;
      _submitError = null;
    });
    final orderedDeps = [
      for (final task in widget.board.tasks)
        if (_blockedBy.contains(task.id)) task.id,
    ];
    try {
      final created = await ref
          .read(collaborationBoardProvider(widget.leadId).notifier)
          .createTask(
            requestId: _requestId,
            title: title,
            description: _descriptionController.text.trim(),
            agent: agent,
            blockedBy: orderedDeps,
            write: _write,
            sourceTaskId: _sourceTaskId,
            language: _language,
          );
      if (!mounted) return;
      Navigator.of(context).pop(created);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = l10n.collabCreateFailed(describeCollaborationError(error));
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final media = MediaQuery.of(context);
    final agents = widget.board.agents;
    final tasks = widget.board.tasks;

    return Padding(
      key: CreateCollaborationTaskSheet.sheetKey,
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: media.size.height * 0.88),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(l10n.collabNewTask),
            Flexible(
              child: SingleChildScrollView(
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                padding: EdgeInsets.fromLTRB(kSheetGutter, 4, kSheetGutter, media.padding.bottom + 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _FieldHeading(l10n.collabTaskAgent),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        for (final agentId in agents)
                          _AgentChoiceChip(
                            key: CreateCollaborationTaskSheet.agentOptionKey(agentId),
                            agentId: agentId,
                            selected: _agent == agentId,
                            onSelected: _submitting
                                ? null
                                : () => _mutateForm(() {
                                    _agent = agentId;
                                    if (!_writePickedByUser) {
                                      _write = ref.read(agentUiPreferencesProvider).collabWriteDefaultFor(agentId);
                                    }
                                  }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      key: CreateCollaborationTaskSheet.titleFieldKey,
                      controller: _titleController,
                      enabled: !_submitting,
                      textInputAction: TextInputAction.next,
                      decoration: InputDecoration(
                        labelText: l10n.collabTaskTitle,
                        hintText: l10n.collabTaskTitleHint,
                        errorText: _titleError,
                        border: const OutlineInputBorder(borderRadius: AppShape.radiusMd),
                      ),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      key: CreateCollaborationTaskSheet.descriptionFieldKey,
                      controller: _descriptionController,
                      enabled: !_submitting,
                      minLines: 2,
                      maxLines: 5,
                      decoration: InputDecoration(
                        labelText: l10n.collabTaskDescription,
                        hintText: l10n.collabTaskDescriptionHint,
                        alignLabelWithHint: true,
                        border: const OutlineInputBorder(borderRadius: AppShape.radiusMd),
                      ),
                    ),
                    const SizedBox(height: 16),
                    SheetGroup(
                      margin: EdgeInsets.zero,
                      children: [
                        ListPageRow(
                          title: l10n.collabWritableWorktree,
                          titleMaxLines: 2,
                          subtitle: l10n.collabWritableWorktreeHint,
                          subtitleMaxLines: 3,
                          onTap: _submitting
                              ? null
                              : () => _mutateForm(() {
                                  _writePickedByUser = true;
                                  _write = !_write;
                                }),
                          trailing: Switch(
                            key: CreateCollaborationTaskSheet.writeSwitchKey,
                            value: _write,
                            onChanged: _submitting
                                ? null
                                : (value) => _mutateForm(() {
                                    _writePickedByUser = true;
                                    _write = value;
                                  }),
                          ),
                        ),
                        ListPageRow(
                          title: l10n.orchestrationMessageLanguage,
                          chevron: false,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final entry in [
                                (id: 'zh', label: l10n.orchestrationMessageLanguageZh),
                                (id: 'en', label: l10n.orchestrationMessageLanguageEn),
                              ]) ...[
                                if (entry.id == 'en') const SizedBox(width: 6),
                                ChoiceChip(
                                  key: CreateCollaborationTaskSheet.languageOptionKey(entry.id),
                                  visualDensity: VisualDensity.compact,
                                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  selected: _language == entry.id,
                                  onSelected: _submitting
                                      ? null
                                      : (_) {
                                          _mutateForm(() => _language = entry.id);
                                          unawaited(
                                            ref
                                                .read(agentUiPreferencesProvider.notifier)
                                                .setOrchestrationLanguage(entry.id),
                                          );
                                        },
                                  label: Text(entry.label),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    _FieldHeading(l10n.collabTaskDependencies),
                    const SizedBox(height: 8),
                    if (tasks.isEmpty)
                      Text(
                        l10n.collabTaskDependenciesNone,
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                      )
                    else
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final task in tasks)
                            FilterChip(
                              key: CreateCollaborationTaskSheet.dependencyOptionKey(task.id),
                              selected: _blockedBy.contains(task.id),
                              onSelected: _submitting
                                  ? null
                                  : (selected) => _mutateForm(() {
                                      if (selected) {
                                        _blockedBy.add(task.id);
                                      } else {
                                        _blockedBy.remove(task.id);
                                      }
                                    }),
                              label: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 240),
                                child: Text(
                                  '${task.title} · ${task.id}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                        ],
                      ),
                    const SizedBox(height: 16),
                    _FieldHeading(l10n.collabSourceWorktree),
                    const SizedBox(height: 8),
                    if (tasks.isEmpty)
                      Text(
                        l10n.collabSourceWorktreeNone,
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                      )
                    else
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          ChoiceChip(
                            key: CreateCollaborationTaskSheet.sourceNoneKey,
                            selected: _sourceTaskId == null,
                            onSelected: _submitting ? null : (_) => _mutateForm(() => _sourceTaskId = null),
                            label: Text(l10n.collabSourceWorktreeNone),
                          ),
                          for (final task in tasks)
                            ChoiceChip(
                              key: CreateCollaborationTaskSheet.sourceOptionKey(task.id),
                              selected: _sourceTaskId == task.id,
                              onSelected: _submitting
                                  ? null
                                  : (selected) => _mutateForm(() => _sourceTaskId = selected ? task.id : null),
                              label: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 240),
                                child: Text(
                                  '${task.title} · ${task.id}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                        ],
                      ),
                    if (_submitError case final error?) ...[
                      const SizedBox(height: 14),
                      _InlineErrorBanner(error),
                    ],
                    const SizedBox(height: 20),
                    FilledButton(
                      key: CreateCollaborationTaskSheet.submitButtonKey,
                      onPressed: _submitting || _agent == null ? null : _submit,
                      style: FilledButton.styleFrom(minimumSize: const Size(double.infinity, 48)),
                      child: Text(_submitting ? l10n.collabCreating : l10n.collabCreateSubmit),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Lead goal auto-decomposition sheet

Future<bool?> showLeadGoalSheet(
  BuildContext context, {
  required String leadId,
  required List<String> availableAgents,
}) => showAppSheet<bool>(
  context,
  isScrollControlled: true,
  builder: (_) => LeadGoalSheet(leadId: leadId, availableAgents: availableAgents),
);

class LeadGoalSheet extends ConsumerStatefulWidget {
  const LeadGoalSheet({super.key, required this.leadId, required this.availableAgents});

  final String leadId;
  final List<String> availableAgents;

  static const sheetKey = ValueKey<String>('collab-lead-goal-sheet');
  static const goalFieldKey = ValueKey<String>('collab-goal-field');
  static const submitButtonKey = ValueKey<String>('collab-goal-submit');

  static Key preferredAgentKey(String agentId) => ValueKey<String>('collab-goal-agent-$agentId');
  static Key languageOptionKey(String lang) => ValueKey<String>('collab-goal-lang-$lang');

  @override
  ConsumerState<LeadGoalSheet> createState() => _LeadGoalSheetState();
}

class _LeadGoalSheetState extends ConsumerState<LeadGoalSheet> {
  final _goalController = TextEditingController();
  final Set<String> _preferred = <String>{};
  late String _language = ref.read(agentUiPreferencesProvider).orchestrationLanguage;
  bool _submitting = false;
  String? _goalError;
  String? _submitError;
  String _requestId = newCollaborationRequestId();

  @override
  void initState() {
    super.initState();
    _goalController.addListener(_onGoalChanged);
  }

  @override
  void dispose() {
    _goalController
      ..removeListener(_onGoalChanged)
      ..dispose();
    super.dispose();
  }

  void _onGoalChanged() {
    _requestId = newCollaborationRequestId();
    if (_goalError != null && _goalController.text.trim().isNotEmpty) {
      setState(() => _goalError = null);
    }
  }

  Future<void> _submit() async {
    final l10n = context.l10n;
    final goal = _goalController.text.trim();
    if (goal.isEmpty) {
      setState(() => _goalError = l10n.collabGoalRequired);
      return;
    }
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _goalError = null;
      _submitError = null;
    });
    final orderedPreferred = [
      for (final agent in widget.availableAgents)
        if (_preferred.contains(agent)) agent,
    ];
    try {
      await ref
          .read(collaborationBoardProvider(widget.leadId).notifier)
          .sendLeadGoal(goal, preferredAgents: orderedPreferred, requestId: _requestId, language: _language);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = l10n.collabGoalFailed(describeCollaborationError(error));
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final media = MediaQuery.of(context);

    return Padding(
      key: LeadGoalSheet.sheetKey,
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: media.size.height * 0.85),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(l10n.collabGoalSheetTitle),
            Flexible(
              child: SingleChildScrollView(
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                padding: EdgeInsets.fromLTRB(kSheetGutter, 4, kSheetGutter, media.padding.bottom + 20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      l10n.collabGoalSheetHint,
                      style: theme.textTheme.bodyMedium?.copyWith(color: colors.textTertiary, height: 1.45),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      key: LeadGoalSheet.goalFieldKey,
                      controller: _goalController,
                      enabled: !_submitting,
                      minLines: 3,
                      maxLines: 7,
                      decoration: InputDecoration(
                        labelText: l10n.collabGoalFieldLabel,
                        hintText: l10n.collabGoalFieldHint,
                        errorText: _goalError,
                        alignLabelWithHint: true,
                        border: const OutlineInputBorder(borderRadius: AppShape.radiusMd),
                      ),
                    ),
                    const SizedBox(height: 16),
                    _FieldHeading(l10n.orchestrationMessageLanguage),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final entry in [
                          (id: 'zh', label: l10n.orchestrationMessageLanguageZh),
                          (id: 'en', label: l10n.orchestrationMessageLanguageEn),
                        ])
                          ChoiceChip(
                            key: LeadGoalSheet.languageOptionKey(entry.id),
                            selected: _language == entry.id,
                            onSelected: _submitting
                                ? null
                                : (_) {
                                    setState(() {
                                      _requestId = newCollaborationRequestId();
                                      _language = entry.id;
                                    });
                                    unawaited(
                                      ref.read(agentUiPreferencesProvider.notifier).setOrchestrationLanguage(entry.id),
                                    );
                                  },
                            label: Text(entry.label),
                          ),
                      ],
                    ),
                    if (widget.availableAgents.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      _FieldHeading(l10n.collabGoalPreferredAgents),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          for (final agentId in widget.availableAgents)
                            _AgentChoiceChip(
                              key: LeadGoalSheet.preferredAgentKey(agentId),
                              agentId: agentId,
                              selected: _preferred.contains(agentId),
                              onSelected: _submitting
                                  ? null
                                  : () => setState(() {
                                      _requestId = newCollaborationRequestId();
                                      if (!_preferred.remove(agentId)) {
                                        _preferred.add(agentId);
                                      }
                                    }),
                            ),
                        ],
                      ),
                    ],
                    if (_submitError case final error?) ...[
                      const SizedBox(height: 14),
                      _InlineErrorBanner(error),
                    ],
                    const SizedBox(height: 20),
                    FilledButton(
                      key: LeadGoalSheet.submitButtonKey,
                      onPressed: _submitting ? null : _submit,
                      style: FilledButton.styleFrom(minimumSize: const Size(double.infinity, 48)),
                      child: Text(_submitting ? l10n.collabGoalSending : l10n.collabGoalSend),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------
// Task detail & lifecycle actions sheet

Future<void> showCollaborationTaskDetailSheet(
  BuildContext context, {
  required String leadId,
  required CollaborationTask task,
  required List<CollaborationTask> allTasks,
  VoidCallback? onOpenTask,
  VoidCallback? onOpenLeadChat,
}) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => CollaborationTaskDetailSheet(
    leadId: leadId,
    task: task,
    allTasks: allTasks,
    onOpenTask: onOpenTask,
    onOpenLeadChat: onOpenLeadChat,
  ),
);

class CollaborationTaskDetailSheet extends ConsumerStatefulWidget {
  const CollaborationTaskDetailSheet({
    super.key,
    required this.leadId,
    required this.task,
    required this.allTasks,
    this.onOpenTask,
    this.onOpenLeadChat,
  });

  final String leadId;
  final CollaborationTask task;
  final List<CollaborationTask> allTasks;
  final VoidCallback? onOpenTask;
  final VoidCallback? onOpenLeadChat;

  static const sheetKey = ValueKey<String>('collab-task-detail-sheet');
  static Key completeKey(String taskId) => ValueKey<String>('collab-task-complete-$taskId');
  static Key cancelKey(String taskId) => ValueKey<String>('collab-task-cancel-$taskId');
  static Key openKey(String taskId) => ValueKey<String>('collab-task-open-$taskId');
  static Key transcriptToggleKey(String taskId) => ValueKey<String>('collab-task-transcript-$taskId');
  static const openLeadKey = ValueKey<String>('collab-task-open-lead');

  @override
  ConsumerState<CollaborationTaskDetailSheet> createState() => _CollaborationTaskDetailSheetState();
}

class _CollaborationTaskDetailSheetState extends ConsumerState<CollaborationTaskDetailSheet> {
  bool _busy = false;
  bool _showTranscript = false;
  String? _error;

  Future<void> _complete() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(collaborationBoardProvider(widget.leadId).notifier).completeTask(widget.task.id);
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = context.l10n.collabUpdateFailed(describeCollaborationError(error));
      });
    }
  }

  Future<void> _cancel() async {
    if (_busy) return;
    final l10n = context.l10n;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.collabCancelTaskConfirm(widget.task.title)),
        content: Text(l10n.collabCancelTaskConfirmBody),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(l10n.commonCancel)),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(context).danger,
              foregroundColor: DshColors.of(context).onDanger,
            ),
            child: Text(l10n.collabCancelTask),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(collaborationBoardProvider(widget.leadId).notifier).cancelTask(widget.task.id);
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = context.l10n.collabUpdateFailed(describeCollaborationError(error));
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final media = MediaQuery.of(context);
    final task = widget.task;
    final byId = {for (final t in widget.allTasks) t.id: t};
    final (statusLabel, statusTone, _) = collaborationStatusInfo(task, byId, l10n);
    final isDsh = CollaborationAgent.tryParse(task.agent) == CollaborationAgent.dsh;
    final canOpen = isDsh ? (task.sessionId != null && task.sessionId!.isNotEmpty) : true;
    final canMutate = task.status == 'pending' || task.status == 'running';

    String formatTaskRef(String id) {
      final refTask = byId[id];
      return refTask == null ? id : '${refTask.title} ($id)';
    }

    return ConstrainedBox(
      key: CollaborationTaskDetailSheet.sheetKey,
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
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      StatusChip(tone: statusTone, label: statusLabel),
                      CollaborationAgentBadge(agentId: task.agent),
                      CollaborationModeBadge(agentId: task.agent, write: task.write),
                    ],
                  ),
                  if (task.description.trim().isNotEmpty) ...[
                    const SizedBox(height: 16),
                    SelectableText(task.description.trim(), style: theme.textTheme.bodyMedium?.copyWith(height: 1.55)),
                  ],
                  if (task.error case final err? when err.trim().isNotEmpty) ...[
                    const SizedBox(height: 14),
                    _InlineErrorBanner('${l10n.collabTaskError}: ${err.trim()}'),
                  ],
                  if (task.result case final res? when res.trim().isNotEmpty) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: ShapeDecoration(
                        color: colors.successContainer.withValues(alpha: 0.45),
                        shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusMd),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.collabTaskResult,
                            style: theme.textTheme.labelMedium?.copyWith(color: colors.onSuccessContainer),
                          ),
                          const SizedBox(height: 4),
                          SelectableText(
                            res.trim(),
                            style: theme.textTheme.bodySmall?.copyWith(color: colors.onSuccessContainer, height: 1.45),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  SheetGroup(
                    margin: EdgeInsets.zero,
                    children: [
                      ListPageRow(
                        title: l10n.collabTaskAgent,
                        trailing: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 180),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              AgentBrandMark(agentId: task.agent, size: 16),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  agentDisplayName(task.agent, l10n),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      ListPageRow(title: l10n.botsTaskId, value: task.id),
                      if (task.blockedBy.isNotEmpty)
                        ListPageRow(
                          title: l10n.botsDependencies,
                          value: task.blockedBy.map(formatTaskRef).join('\n'),
                        ),
                      if (task.sourceTaskId case final sourceId? when sourceId.isNotEmpty)
                        ListPageRow(title: l10n.collabSourceWorktree, value: formatTaskRef(sourceId)),
                      if (task.cwd case final cwd? when cwd.isNotEmpty)
                        ListPageRow(title: l10n.collabTaskWorktree, value: cwd),
                      ListPageRow(
                        key: CollaborationTaskDetailSheet.transcriptToggleKey(task.id),
                        icon: AppIcons.history,
                        title: l10n.collabDetailTranscriptSection,
                        trailing: Icon(
                          _showTranscript ? AppIcons.collapse : AppIcons.expand,
                          size: 18,
                          color: colors.textTertiary,
                        ),
                        chevron: false,
                        onTap: () => setState(() => _showTranscript = !_showTranscript),
                      ),
                    ],
                  ),
                  ExpandReveal(
                    open: _showTranscript,
                    child: _showTranscript
                        ? Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: _DetailTranscriptPreview(
                              leadId: widget.leadId,
                              taskId: task.id,
                              agentId: task.agent,
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                  if (isDsh && !canOpen) ...[
                    const SizedBox(height: 12),
                    Text(
                      l10n.collabNoSessionYet,
                      style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                    ),
                  ],
                  if (_error case final error?) ...[
                    const SizedBox(height: 12),
                    _InlineErrorBanner(error),
                  ],
                  if (canOpen && widget.onOpenTask != null) ...[
                    const SizedBox(height: 16),
                    FilledButton.icon(
                      key: CollaborationTaskDetailSheet.openKey(task.id),
                      onPressed: _busy
                          ? null
                          : () {
                              Navigator.of(context).pop();
                              widget.onOpenTask!();
                            },
                      icon: Icon(isDsh ? AppIcons.chat : AppIcons.openExternal, size: 18),
                      style: FilledButton.styleFrom(minimumSize: const Size(double.infinity, 46)),
                      label: Text(isDsh ? l10n.collabOpenChildSession : l10n.collabOpenWorkspace),
                    ),
                  ],
                  if (widget.onOpenLeadChat != null) ...[
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      key: CollaborationTaskDetailSheet.openLeadKey,
                      onPressed: _busy
                          ? null
                          : () {
                              Navigator.of(context).pop();
                              widget.onOpenLeadChat!();
                            },
                      icon: const Icon(AppIcons.chat, size: 18),
                      style: OutlinedButton.styleFrom(minimumSize: const Size(double.infinity, 44)),
                      label: Text(l10n.collabOpenLeadChat),
                    ),
                  ],
                  if (canMutate) ...[
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        OutlinedButton.icon(
                          key: CollaborationTaskDetailSheet.completeKey(task.id),
                          onPressed: _busy ? null : _complete,
                          icon: const Icon(AppIcons.completed, size: 18),
                          style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
                          label: Text(l10n.collabCompleteTask),
                        ),
                        OutlinedButton.icon(
                          key: CollaborationTaskDetailSheet.cancelKey(task.id),
                          onPressed: _busy ? null : _cancel,
                          icon: Icon(AppIcons.stopped, size: 18, color: colors.danger),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 44),
                            foregroundColor: colors.danger,
                            side: BorderSide(color: colors.danger.withValues(alpha: 0.45)),
                          ),
                          label: Text(l10n.collabCancelTask),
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
  }
}

// -----------------------------------------------------------------------------
// Shared sheet helpers

class _DetailTranscriptPreview extends ConsumerWidget {
  const _DetailTranscriptPreview({
    required this.leadId,
    required this.taskId,
    required this.agentId,
  });

  final String leadId;
  final String taskId;
  final String agentId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final async = ref.watch(collaborationTranscriptProvider((leadId: leadId, taskId: taskId)));
    final spec = ProviderVisualSpec.of(agentId, theme.brightness);
    final agent = CollaborationAgent.tryParse(agentId);

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: ShapeDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
        shape: Squircle.border(
          AppShape.md,
          side: BorderSide(color: theme.colorScheme.outlineVariant, width: 0.5),
        ),
      ),
      child: async.when(
        loading: () => const Padding(
          padding: EdgeInsets.symmetric(vertical: 12),
          child: Center(child: SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))),
        ),
        error: (_, _) => Row(
          children: [
            Icon(AppIcons.error, size: 16, color: colors.danger),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                l10n.collabTranscriptLoadFailed,
                style: theme.textTheme.bodySmall?.copyWith(color: colors.danger),
              ),
            ),
            TextButton(
              onPressed: () =>
                  ref.read(collaborationTranscriptProvider((leadId: leadId, taskId: taskId)).notifier).refresh(),
              child: Text(l10n.commonRetry),
            ),
          ],
        ),
        data: (items) {
          if (items.isEmpty) {
            return Text(
              l10n.collabLeadReportTranscriptEmpty,
              style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
            );
          }
          final shown = items.length > 10 ? items.sublist(items.length - 10) : items;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  l10n.collabDetailTranscriptCount(items.length),
                  style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary),
                ),
              ),
              for (var i = 0; i < shown.length; i++)
                Padding(
                  padding: EdgeInsets.only(bottom: i == shown.length - 1 ? 0 : 8),
                  child: ProviderTranscriptItemView(
                    spec: spec,
                    agent: agent,
                    item: shown[i],
                    stepNumber: i + 1,
                    isLast: i == shown.length - 1,
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _FieldHeading extends StatelessWidget {
  const _FieldHeading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Semantics(
    header: true,
    child: Text(text, style: groupTitleStyle(context)),
  );
}

class _AgentChoiceChip extends StatelessWidget {
  const _AgentChoiceChip({
    super.key,
    required this.agentId,
    required this.selected,
    required this.onSelected,
  });

  final String agentId;
  final bool selected;
  final VoidCallback? onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final chipSurface = selected ? (dark ? Brightness.light : Brightness.dark) : theme.brightness;
    return CapsuleChoiceChip(
      label: agentDisplayName(agentId, l10n),
      avatar: AgentBrandMark(
        agentId: agentId,
        size: 16,
        surfaceBrightness: chipSurface,
        unknownColor: selected ? scheme.surface : scheme.onSurfaceVariant,
      ),
      selected: selected,
      onSelected: onSelected,
      materialTapTargetSize: MaterialTapTargetSize.padded,
    );
  }
}

class _InlineErrorBanner extends StatelessWidget {
  const _InlineErrorBanner(this.message);

  final String message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: ShapeDecoration(
        color: colors.dangerContainer,
        shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusMd),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(AppIcons.error, size: 18, color: colors.onDangerContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodySmall?.copyWith(color: colors.onDangerContainer, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }
}
