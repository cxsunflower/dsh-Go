// Compact DSH-native interactive collaboration task-result card rendered inside
// the native Lead conversation transcript/history when a `dsh-go-collaboration`
// notice is present (either live in inbox or restored from durable history).
//
// Strictly consumes host-provided `sourceRaw` metadata (`leadId`, `taskId`,
// `agent`, `status`, `summary`) — never reconstructs task or lead IDs from
// content text.

import 'dart:async' show unawaited;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agents_state.dart' show selectSubagent;
import '../../../state/collaboration_state.dart';
import '../../agents/agent_brand_mark.dart';
import '../../agents/collaboration_member_page.dart';
import '../../agents/provider_theme.dart';
import '../../agents/provider_transcript_widgets.dart';
import '../../agents/team_page.dart';
import '../../common/expand_reveal.dart';
import '../../common/status_chip.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../secret_mask.dart';
import 'message_actions.dart' show copyMessage;

/// Structured host provenance read strictly from `UserChatItem.sourceRaw` /
/// `PendingPrompt.sourceRaw` (`source.kind == 'dsh-go-collaboration'` or
/// `'subagent-settled'`).
@immutable
class CollaborationNoticeMeta {
  const CollaborationNoticeMeta({
    required this.agentId,
    required this.status,
    this.kind,
    this.leadId,
    this.taskId,
    this.senderSessionId,
    this.summary,
  });

  final String agentId;
  final String status;
  final String? kind;
  final String? leadId;
  final String? taskId;
  final String? senderSessionId;
  final String? summary;

  bool get isNativeSubagentSettled => kind == 'subagent-settled';

  static String? _nonBlank(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Normalizes a host status string into a known canonical status or `'unknown'`.
  /// Never defaults missing or unrecognized metadata to `'completed'`.
  static String normalizeStatus(Object? raw) {
    final value = _nonBlank(raw)?.toLowerCase();
    if (value == null) return 'unknown';
    return switch (value) {
      'running' || 'reported' || 'active' => 'running',
      'completed' || 'done' => 'completed',
      'failed' || 'error' => 'failed',
      'cancelled' || 'canceled' => 'cancelled',
      'pending' => 'pending',
      _ => 'unknown',
    };
  }

  /// Reads metadata strictly from [sourceRaw]. Never reconstructs IDs from text
  /// and never infers a board task ID for ordinary native `subagent-settled` children.
  factory CollaborationNoticeMeta.fromSourceRaw(Map<String, Object?> sourceRaw, {String? sourceKind}) {
    final kind = _nonBlank(sourceRaw['kind'])?.toLowerCase() ?? _nonBlank(sourceKind)?.toLowerCase();
    final isNativeSettled = kind == 'subagent-settled';
    final agent = isNativeSettled ? 'dsh' : (_nonBlank(sourceRaw['agent'])?.toLowerCase() ?? 'dsh');
    return CollaborationNoticeMeta(
      agentId: agent,
      status: normalizeStatus(sourceRaw['status']),
      kind: kind,
      leadId: isNativeSettled ? null : _nonBlank(sourceRaw['leadId']),
      taskId: isNativeSettled ? null : _nonBlank(sourceRaw['taskId']),
      senderSessionId: _nonBlank(sourceRaw['senderSessionId']),
      summary: _nonBlank(sourceRaw['summary']),
    );
  }
}

/// Interactive task/subagent result card rendered in the native Lead chat list
/// for `sourceKind == 'dsh-go-collaboration'` and `'subagent-settled'`.
/// Non-resendable, non-user content.
class CollaborationResultCard extends ConsumerStatefulWidget {
  const CollaborationResultCard({
    super.key,
    required this.sessionId,
    required this.text,
    this.sourceRaw = const <String, Object?>{},
    this.sourceKind,
    this.pending = false,
  });

  final String sessionId;
  final String text;
  final Map<String, Object?> sourceRaw;
  final String? sourceKind;
  final bool pending;

  static Key cardKey(String? id) => ValueKey<String>('lead-collab-card-${id ?? 'notice'}');
  static Key toggleTranscriptKey(String taskId) => ValueKey<String>('lead-collab-transcript-toggle-$taskId');
  static Key openTaskKey(String taskId) => ValueKey<String>('lead-collab-open-task-$taskId');
  static Key openChildSessionKey(String childSessionId) => ValueKey<String>('lead-collab-open-child-$childSessionId');
  static const openBoardKey = ValueKey<String>('lead-collab-open-board');
  static const copyReportKey = ValueKey<String>('lead-collab-copy-report');

  @override
  ConsumerState<CollaborationResultCard> createState() => _CollaborationResultCardState();
}

class _CollaborationResultCardState extends ConsumerState<CollaborationResultCard> {
  bool _transcriptOpen = false;
  bool _summaryExpanded = false;
  String? _maskedBody;
  late CollaborationNoticeMeta _meta;

  static const _longBodyChars = 420;
  static const _longBodyLines = 7;

  @override
  void initState() {
    super.initState();
    _meta = CollaborationNoticeMeta.fromSourceRaw(widget.sourceRaw, sourceKind: widget.sourceKind);
  }

  @override
  void didUpdateWidget(CollaborationResultCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sourceRaw != widget.sourceRaw || oldWidget.sourceKind != widget.sourceKind) {
      _meta = CollaborationNoticeMeta.fromSourceRaw(widget.sourceRaw, sourceKind: widget.sourceKind);
    }
    if (oldWidget.text != widget.text) {
      _maskedBody = null;
    }
  }

  bool _isLong(String text) => text.length > _longBodyChars || '\n'.allMatches(text).length >= _longBodyLines;

  (String, StatusTone) _statusBadge(L10n l10n, String status) => switch (status) {
    'completed' => (l10n.collabStatusCompleted, StatusTone.ok),
    'failed' => (l10n.collabStatusFailed, StatusTone.error),
    'cancelled' => (l10n.collabStatusCancelled, StatusTone.idle),
    'running' => (l10n.collabStatusRunning, StatusTone.busy),
    'pending' => (l10n.collabStatusPending, StatusTone.warn),
    _ => (l10n.collabStatusUnknown, StatusTone.idle),
  };

  String get _effectiveLeadId => _meta.leadId ?? widget.sessionId;

  void _openBoard() {
    Navigator.of(context).push(
      TeamPage.route(sessionId: _effectiveLeadId, initialCollab: !_meta.isNativeSubagentSettled),
    );
  }

  void _openChildSession(String childSessionId) {
    selectSubagent(
      ref,
      SubagentAddress(
        parentSessionId: widget.sessionId,
        childSessionId: childSessionId,
        mode: SubagentMode.continuable,
      ),
    );
  }

  void _openTask(CollaborationTask? liveTask) {
    final taskId = _meta.taskId;
    if (taskId == null) return;
    final leadId = _effectiveLeadId;
    final isDsh = CollaborationAgent.tryParse(_meta.agentId) == CollaborationAgent.dsh;
    if (isDsh) {
      final childSessionId = liveTask?.sessionId ?? _meta.senderSessionId;
      if (childSessionId != null && childSessionId.isNotEmpty) {
        selectSubagent(
          ref,
          SubagentAddress(parentSessionId: leadId, childSessionId: childSessionId, mode: SubagentMode.continuable),
        );
        return;
      }
      _openBoard();
      return;
    }
    final task = liveTask ??
        CollaborationTask(
          id: taskId,
          title: _meta.summary ?? taskId,
          description: '',
          agent: _meta.agentId,
          status: _meta.status,
          result: widget.text.trim().isEmpty ? null : widget.text.trim(),
        );
    Navigator.of(context).push(CollaborationMemberPage.route(leadId: leadId, task: task));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final surfaces = DshSurfaces.of(context);

    final leadId = _effectiveLeadId;
    final taskId = _meta.taskId;
    final senderSessionId = _meta.senderSessionId;
    final agentName = agentDisplayName(_meta.agentId, l10n);
    final body = _maskedBody ??= widget.text.trim().isEmpty ? '' : maskSecrets(widget.text.trim(), mark: '•');
    final isLong = _isLong(body);

    CollaborationTask? liveTask;
    if (taskId != null && ref.exists(collaborationBoardProvider(leadId))) {
      final board = ref.watch(collaborationBoardProvider(leadId)).value;
      if (board != null) {
        for (final t in board.tasks) {
          if (t.id == taskId) {
            liveTask = t;
            break;
          }
        }
      }
    }

    final effectiveStatus = liveTask != null
        ? CollaborationNoticeMeta.normalizeStatus(liveTask.status)
        : _meta.status;
    final (statusLabel, statusTone) = _statusBadge(l10n, effectiveStatus);

    final heading = liveTask?.title.trim().isNotEmpty == true
        ? liveTask!.title.trim()
        : (_meta.summary ?? l10n.collabLeadReportTitle(agentName));

    return Container(
      key: CollaborationResultCard.cardKey(taskId ?? senderSessionId),
      decoration: ShapeDecoration(
        color: surfaces.card.fill,
        shape: Squircle.border(
          AppShape.lg,
          side: BorderSide(
            color: effectiveStatus == 'failed'
                ? dsh.danger.withValues(alpha: 0.35)
                : scheme.outlineVariant,
            width: 0.75,
          ),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              AgentBrandMark(agentId: _meta.agentId, size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      heading,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    Text(
                      l10n.collabLeadReportTitle(agentName),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              StatusChip(tone: statusTone, label: statusLabel),
            ],
          ),
          if (body.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: ShapeDecoration(
                color: effectiveStatus == 'failed'
                    ? dsh.dangerContainer.withValues(alpha: 0.45)
                    : scheme.surfaceContainerHighest.withValues(alpha: theme.brightness == Brightness.dark ? 0.35 : 0.55),
                shape: Squircle.border(AppShape.md),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (isLong && !_summaryExpanded)
                    Text(
                      body,
                      maxLines: 6,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        height: 1.48,
                        color: effectiveStatus == 'failed' ? dsh.onDangerContainer : scheme.onSurface,
                      ),
                    )
                  else
                    SelectableText(
                      body,
                      style: theme.textTheme.bodySmall?.copyWith(
                        height: 1.48,
                        color: effectiveStatus == 'failed' ? dsh.onDangerContainer : scheme.onSurface,
                      ),
                    ),
                  if (isLong) ...[
                    const SizedBox(height: 4),
                    GestureDetector(
                      onTap: () => setState(() => _summaryExpanded = !_summaryExpanded),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          _summaryExpanded ? l10n.collabLeadReportCollapseSummary : l10n.collabLeadReportExpandSummary,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              if (body.isNotEmpty)
                TextButton.icon(
                  key: CollaborationResultCard.copyReportKey,
                  onPressed: () => unawaited(copyMessage(context, body)),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    minimumSize: const Size(0, 34),
                  ),
                  icon: const Icon(AppIcons.copy, size: 15),
                  label: Text(l10n.collabLeadReportCopy, style: theme.textTheme.labelMedium),
                ),
              if (taskId != null)
                TextButton.icon(
                  key: CollaborationResultCard.toggleTranscriptKey(taskId),
                  onPressed: () => setState(() => _transcriptOpen = !_transcriptOpen),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    minimumSize: const Size(0, 34),
                  ),
                  icon: Icon(_transcriptOpen ? AppIcons.collapse : AppIcons.history, size: 15),
                  label: Text(
                    _transcriptOpen ? l10n.collabLeadReportHideTranscript : l10n.collabLeadReportViewTranscript,
                    style: theme.textTheme.labelMedium,
                  ),
                ),
              if (taskId != null)
                TextButton.icon(
                  key: CollaborationResultCard.openTaskKey(taskId),
                  onPressed: () => _openTask(liveTask),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    minimumSize: const Size(0, 34),
                  ),
                  icon: const Icon(AppIcons.openExternal, size: 15),
                  label: Text(l10n.collabLeadReportOpenWorkspace, style: theme.textTheme.labelMedium),
                )
              else if (senderSessionId != null)
                TextButton.icon(
                  key: CollaborationResultCard.openChildSessionKey(senderSessionId),
                  onPressed: () => _openChildSession(senderSessionId),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    minimumSize: const Size(0, 34),
                  ),
                  icon: const Icon(AppIcons.openExternal, size: 15),
                  label: Text(l10n.collabOpenChildSession, style: theme.textTheme.labelMedium),
                ),
              TextButton.icon(
                key: CollaborationResultCard.openBoardKey,
                onPressed: _openBoard,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  minimumSize: const Size(0, 34),
                ),
                icon: const Icon(AppIcons.team, size: 15),
                label: Text(l10n.collabLeadReportOpenBoard, style: theme.textTheme.labelMedium),
              ),
            ],
          ),
          if (taskId != null)
            ExpandReveal(
              open: _transcriptOpen,
              child: _transcriptOpen
                  ? Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: _InlineTaskTranscript(
                        leadId: leadId,
                        taskId: taskId,
                        agentId: _meta.agentId,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
        ],
      ),
    );
  }
}

class _InlineTaskTranscript extends ConsumerWidget {
  const _InlineTaskTranscript({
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
    final dsh = DshColors.of(context);
    final async = ref.watch(collaborationTranscriptProvider((leadId: leadId, taskId: taskId)));
    final spec = ProviderVisualSpec.of(agentId, theme.brightness);
    final agent = CollaborationAgent.tryParse(agentId);

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: ShapeDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.7),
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
        error: (error, _) => Row(
          children: [
            Icon(AppIcons.error, size: 16, color: dsh.danger),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                l10n.collabTranscriptLoadFailed,
                style: theme.textTheme.bodySmall?.copyWith(color: dsh.danger),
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
              style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
            );
          }
          final shown = items.length > 12 ? items.sublist(items.length - 12) : items;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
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
