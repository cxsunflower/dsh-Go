// Safe, reviewable workspace & collaboration-worktree cleanup preview with
// explicit selection and host confirmation before removal.
//
// Directly wired to `dsh_client`:
// * `DshClient.collaborationCleanupPreview(leadId) -> Future<List<CollaborationCleanupItem>?>`
// * `DshClient.cleanupCollaborationWorkspaces(leadId, requestId: ..., taskIds: ...) -> Future<CollaborationCleanupResult?>`
// * Selected-only removal; dirty/running/dependent-review/primary/missing items
//   are NEVER selectable and there is NO forceDirty / allowDirty bypass.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/collaboration_state.dart' show newCollaborationRequestId;
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart' show HostRef, activeHostProvider;
import '../../state/read_list_identity.dart' show ReadListIdentity, verifiedHostPreferenceIdentityProvider;
import '../../state/workspaces_state.dart';
import '../agents/agent_brand_mark.dart';
import '../agents/collaboration_sheets.dart' show describeCollaborationError;
import '../agents/provider_theme.dart';
import '../common/app_dialog.dart';
import '../common/brief_notice.dart';
import '../common/list_page_row.dart';
import '../common/status_chip.dart';
import '../features/feature_kit.dart' show QuietSpinner;
import '../features/feature_widgets.dart' show FeatureOffline;
import '../settings/settings_widgets.dart' show SettingsSection;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'workspace_actions.dart' show conversationCountLabel, workspaceCountsProvider;
import 'workspace_format.dart';

/// Whether a host-reported cleanup preview item can be explicitly selected.
bool isCleanupItemRemovable(CollaborationCleanupItem item) => item.evaluation == 'removable' && !item.dirty;

/// Host seam wrapping `DshClient.collaborationCleanupPreview` and
/// `DshClient.cleanupCollaborationWorkspaces`. Override in tests via
/// [workspaceCleanupBackendProvider].
abstract class WorkspaceCleanupBackend {
  /// Returns null when the connected host does not expose `/dsh-go/v1/collaboration/cleanup`.
  Future<List<CollaborationCleanupItem>?> preview({required String leadId});

  /// Returns null on legacy unsupported hosts.
  Future<CollaborationCleanupResult?> execute({
    required String leadId,
    required String requestId,
    required List<String> taskIds,
  });
}

class ClientWorkspaceCleanupBackend implements WorkspaceCleanupBackend {
  const ClientWorkspaceCleanupBackend(this.client);

  final DshClient client;

  @override
  Future<List<CollaborationCleanupItem>?> preview({required String leadId}) =>
      client.collaborationCleanupPreview(leadId);

  @override
  Future<CollaborationCleanupResult?> execute({
    required String leadId,
    required String requestId,
    required List<String> taskIds,
  }) => client.cleanupCollaborationWorkspaces(
    leadId,
    requestId: requestId,
    taskIds: taskIds,
  );
}

typedef _CleanupOwner = ({HostRef host, ReadListIdentity? identity});

final workspaceCleanupBackendProvider = Provider.autoDispose<WorkspaceCleanupBackend?>((ref) {
  ref.watch(activeHostProvider);
  ref.watch(verifiedHostPreferenceIdentityProvider);
  final client = ref.watch(activeConnectionProvider.select((c) => c.value?.client));
  return client == null ? null : ClientWorkspaceCleanupBackend(client);
});

final _worktreePreviewProvider = FutureProvider.autoDispose.family<List<CollaborationCleanupItem>?, String?>((
  ref,
  leadId,
) async {
  if (leadId == null || leadId.isEmpty) return null;
  ref.watch(activeHostProvider);
  ref.watch(verifiedHostPreferenceIdentityProvider);
  final backend = ref.watch(workspaceCleanupBackendProvider);
  if (backend == null) return null;
  return backend.preview(leadId: leadId);
});

class WorkspaceCleanupPage extends ConsumerStatefulWidget {
  const WorkspaceCleanupPage({super.key, this.leadId});

  /// Lead session ID when inspecting collaboration worktrees via
  /// `/dsh-go/v1/collaboration/cleanup`.
  final String? leadId;

  static const pageKey = ValueKey<String>('workspace-cleanup-page');
  static const selectCleanWorktreesKey = ValueKey<String>('workspace-cleanup-select-clean');
  static const selectUnusedWorkspacesKey = ValueKey<String>('workspace-cleanup-select-unused');
  static const clearSelectionKey = ValueKey<String>('workspace-cleanup-clear');
  static const reviewButtonKey = ValueKey<String>('workspace-cleanup-review-button');
  static const confirmSubmitKey = ValueKey<String>('workspace-cleanup-confirm-submit');
  static Key worktreeRowKey(String taskId) => ValueKey<String>('workspace-cleanup-wt-$taskId');
  static Key workspaceRowKey(String workspaceId) => ValueKey<String>('workspace-cleanup-ws-$workspaceId');

  @override
  ConsumerState<WorkspaceCleanupPage> createState() => _WorkspaceCleanupPageState();
}

class _WorkspaceCleanupPageState extends ConsumerState<WorkspaceCleanupPage> {
  final Set<String> _selectedWorktrees = <String>{};
  final Set<String> _selectedWorkspaces = <String>{};
  _CleanupOwner? _lastOwner;
  bool _running = false;
  String? _lastOutcome;
  bool _lastOutcomePartial = false;
  bool _lastOutcomeError = false;

  _CleanupOwner _readOwner() => (
    host: ref.read(activeHostProvider),
    identity: ref.read(verifiedHostPreferenceIdentityProvider),
  );

  bool _sameOwner(_CleanupOwner expected) => _readOwner() == expected;

  void _clearSelectionAndOutcome() {
    _selectedWorktrees.clear();
    _selectedWorkspaces.clear();
    _lastOutcome = null;
    _lastOutcomePartial = false;
    _lastOutcomeError = false;
  }

  void _syncOwner(_CleanupOwner next) {
    if (_lastOwner == next) return;
    final changed = _lastOwner != null;
    _lastOwner = next;
    if (changed) {
      _clearSelectionAndOutcome();
    }
  }

  void _toggleWorktree(CollaborationCleanupItem item) {
    if (!isCleanupItemRemovable(item) || _running) return;
    setState(() {
      if (!_selectedWorktrees.remove(item.taskId)) {
        _selectedWorktrees.add(item.taskId);
      }
    });
  }

  void _toggleWorkspace(String workspaceId) {
    if (_running) return;
    setState(() {
      if (!_selectedWorkspaces.remove(workspaceId)) {
        _selectedWorkspaces.add(workspaceId);
      }
    });
  }

  Future<void> _reviewAndRemove({
    required _CleanupOwner owner,
    required List<CollaborationCleanupItem> allWorktrees,
    required List<Workspace> allWorkspaces,
    required bool isLocal,
  }) async {
    if (!_sameOwner(owner)) {
      if (mounted) setState(_clearSelectionAndOutcome);
      return;
    }

    final chosenWorktrees = [
      for (final wt in allWorktrees)
        if (_selectedWorktrees.contains(wt.taskId) && isCleanupItemRemovable(wt)) wt,
    ];
    final chosenWorkspaces = [
      for (final ws in allWorkspaces)
        if (_selectedWorkspaces.contains(ws.workspaceId)) ws,
    ];
    if (chosenWorktrees.isEmpty && chosenWorkspaces.isEmpty) return;

    final l10n = context.l10n;

    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) {
        final theme = Theme.of(dialog);
        final colors = DshColors.of(dialog);
        return AlertDialog(
          title: Text(l10n.workspaceCleanupConfirmTitle),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (chosenWorktrees.isNotEmpty) ...[
                  Text(
                    l10n.workspaceCleanupConfirmWorktrees(chosenWorktrees.length),
                    style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  for (final wt in chosenWorktrees)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        wt.cwd == null || wt.cwd!.isEmpty
                            ? '• ${wt.title}'
                            : '• ${wt.title} (${displayPath(wt.cwd!, local: isLocal)})',
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                      ),
                    ),
                ],
                if (chosenWorktrees.isNotEmpty && chosenWorkspaces.isNotEmpty) const SizedBox(height: 12),
                if (chosenWorkspaces.isNotEmpty) ...[
                  Text(
                    l10n.workspaceCleanupConfirmWorkspaces(chosenWorkspaces.length),
                    style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 6),
                  for (final ws in chosenWorkspaces)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        '• ${workspaceTitle(ws)} (${displayPath(ws.path, local: isLocal)})',
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                      ),
                    ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: Text(l10n.commonCancel),
            ),
            FilledButton(
              key: WorkspaceCleanupPage.confirmSubmitKey,
              style: FilledButton.styleFrom(
                backgroundColor: colors.danger,
                foregroundColor: colors.onDanger,
              ),
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(l10n.workspaceCleanupConfirmSubmit),
            ),
          ],
        );
      },
    );

    if (ok != true || !mounted) return;
    if (!_sameOwner(owner)) {
      setState(_clearSelectionAndOutcome);
      return;
    }

    setState(() {
      _running = true;
      _lastOutcome = null;
      _lastOutcomePartial = false;
      _lastOutcomeError = false;
    });

    var removedCount = 0;
    var skippedCount = 0;

    try {
      if (chosenWorktrees.isNotEmpty) {
        if (!_sameOwner(owner)) {
          setState(_clearSelectionAndOutcome);
          return;
        }
        final leadId = widget.leadId;
        final backend = ref.read(workspaceCleanupBackendProvider);
        if (backend != null && leadId != null && leadId.isNotEmpty) {
          final CollaborationCleanupResult? result;
          try {
            result = await backend.execute(
              leadId: leadId,
              requestId: newCollaborationRequestId(),
              taskIds: [for (final wt in chosenWorktrees) wt.taskId],
            );
          } catch (error) {
            if (!mounted) return;
            if (!_sameOwner(owner)) {
              setState(_clearSelectionAndOutcome);
              return;
            }
            ref.invalidate(_worktreePreviewProvider(leadId));
            final detail = describeCollaborationError(error);
            final message = l10n.workspaceCleanupFailed(detail.isEmpty ? error.toString() : detail);
            setState(() {
              _lastOutcome = message;
              _lastOutcomePartial = true;
              _lastOutcomeError = true;
            });
            showBriefNotice(context, message);
            return;
          }
          if (!mounted) return;
          if (!_sameOwner(owner)) {
            setState(_clearSelectionAndOutcome);
            return;
          }
          if (result == null) {
            skippedCount += chosenWorktrees.length;
          } else {
            for (final item in result.items) {
              if (item.outcome == 'removed') {
                removedCount++;
                _selectedWorktrees.remove(item.taskId);
              } else {
                skippedCount++;
              }
            }
          }
          ref.invalidate(_worktreePreviewProvider(leadId));
        } else {
          skippedCount += chosenWorktrees.length;
        }
      }

      if (chosenWorkspaces.isNotEmpty) {
        for (final ws in chosenWorkspaces) {
          if (!mounted) return;
          if (!_sameOwner(owner)) {
            setState(_clearSelectionAndOutcome);
            return;
          }
          try {
            await ref.read(workspacesProvider.notifier).remove(ws.workspaceId);
            if (!mounted) return;
            if (!_sameOwner(owner)) {
              setState(_clearSelectionAndOutcome);
              return;
            }
            removedCount++;
            _selectedWorkspaces.remove(ws.workspaceId);
          } catch (error) {
            if (!mounted) return;
            if (!_sameOwner(owner)) {
              setState(_clearSelectionAndOutcome);
              return;
            }
            ref.invalidate(workspacesProvider);
            final detail = describeCollaborationError(error);
            final message = l10n.workspaceCleanupFailed(detail.isEmpty ? error.toString() : detail);
            setState(() {
              _lastOutcome = message;
              _lastOutcomePartial = true;
              _lastOutcomeError = true;
            });
            showBriefNotice(context, message);
            return;
          }
        }
      }

      if (!mounted) return;
      if (!_sameOwner(owner)) {
        setState(_clearSelectionAndOutcome);
        return;
      }
      final summary = skippedCount > 0
          ? l10n.workspaceCleanupPartialSummary(removedCount, skippedCount)
          : l10n.workspaceCleanupDoneSummary(removedCount);
      setState(() {
        _lastOutcome = summary;
        _lastOutcomePartial = skippedCount > 0;
        _lastOutcomeError = false;
      });
      showBriefNotice(context, summary);
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final surfaces = DshSurfaces.of(context);
    final currentOwner = (
      host: ref.watch(activeHostProvider),
      identity: ref.watch(verifiedHostPreferenceIdentityProvider),
    );
    _syncOwner(currentOwner);
    final connected = ref.watch(activeConnectionProvider).value != null ||
        ref.watch(workspacesProvider).ready ||
        ref.watch(workspaceCleanupBackendProvider) != null;

    if (!connected) {
      return AppPage.list(
        key: WorkspaceCleanupPage.pageKey,
        title: l10n.workspaceCleanupTitle,
        children: const [FeatureOffline()],
      );
    }

    final local = ref.watch(activeConnectionProvider.select((c) => c.value?.isLocal ?? true));
    final workspacesState = ref.watch(workspacesProvider);
    final workspaces = workspacesState.workspaces;
    final counts = ref.watch(workspaceCountsProvider);
    final prefs = ref.watch(workspacePrefsProvider);
    final worktreesAsync = ref.watch(_worktreePreviewProvider(widget.leadId));
    final worktrees = worktreesAsync.value;

    final validWtIds = {
      if (worktrees != null)
        for (final wt in worktrees)
          if (isCleanupItemRemovable(wt)) wt.taskId,
    };
    final selectedWtCount = _selectedWorktrees.where(validWtIds.contains).length;
    final validWsIds = {for (final ws in workspaces) ws.workspaceId};
    final selectedWsCount = _selectedWorkspaces.where(validWsIds.contains).length;
    final totalSelected = selectedWtCount + selectedWsCount;

    final removableWorktrees = [
      if (worktrees != null)
        for (final wt in worktrees)
          if (isCleanupItemRemovable(wt)) wt.taskId,
    ];
    final unusedWorkspaces = [
      for (final ws in workspaces)
        if ((counts[ws.workspaceId] ?? 0) == 0 && !prefs.pinned.contains(ws.workspaceId)) ws.workspaceId,
    ];

    return Stack(
      key: WorkspaceCleanupPage.pageKey,
      fit: StackFit.expand,
      children: [
        AppPage.list(
          title: l10n.workspaceCleanupTitle,
          subtitle: Text(l10n.workspaceCleanupSubtitle),
          actions: [
            GlassIconButton(
              icon: AppIcons.refresh,
              tooltip: l10n.commonRetry,
              onPressed: _running
                  ? null
                  : () {
                      ref.invalidate(_worktreePreviewProvider(widget.leadId));
                      ref.invalidate(workspacesProvider);
                    },
            ),
          ],
          children: [
            if (_lastOutcome case final outcome?)
              SettingsSection(
                children: [
                  ListPageRow(
                    icon: _lastOutcomeError
                        ? AppIcons.error
                        : _lastOutcomePartial
                        ? AppIcons.warning
                        : AppIcons.success,
                    iconColor: _lastOutcomeError
                        ? colors.danger
                        : _lastOutcomePartial
                        ? colors.warning
                        : colors.success,
                    title: outcome,
                    titleMaxLines: 3,
                    chevron: false,
                  ),
                ],
              ),
            SettingsSection(
              title: l10n.workspaceCleanupWorktreesSection,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
                  child: Text(
                    l10n.workspaceCleanupWorktreesHint,
                    style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary, height: 1.45),
                  ),
                ),
                if (worktreesAsync.isLoading)
                  const QuietSpinner(padding: EdgeInsets.symmetric(vertical: 20))
                else if (worktreesAsync.hasError)
                  ListPageRow(
                    icon: AppIcons.error,
                    iconColor: colors.danger,
                    title: l10n.workspaceCleanupWorktreesLoadFailed,
                    meta: l10n.commonRetry,
                    chevron: false,
                    onTap: () => ref.invalidate(_worktreePreviewProvider(widget.leadId)),
                  )
                else if (worktrees == null)
                  ListPageRow(
                    icon: AppIcons.info,
                    iconColor: colors.info,
                    title: l10n.workspaceCleanupWorktreesUnsupported,
                    titleMaxLines: 4,
                    chevron: false,
                  )
                else if (worktrees.isEmpty)
                  ListPageRow(
                    icon: AppIcons.success,
                    iconColor: colors.success,
                    title: l10n.workspaceCleanupWorktreesEmpty,
                    chevron: false,
                  )
                else ...[
                  if (removableWorktrees.isNotEmpty || selectedWtCount > 0)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          if (removableWorktrees.isNotEmpty)
                            ActionChip(
                              key: WorkspaceCleanupPage.selectCleanWorktreesKey,
                              avatar: const Icon(AppIcons.checkboxOn, size: 16),
                              label: Text(l10n.workspaceCleanupSelectCleanFinished),
                              onPressed: _running
                                  ? null
                                  : () => setState(() => _selectedWorktrees.addAll(removableWorktrees)),
                            ),
                          if (selectedWtCount > 0)
                            ActionChip(
                              key: WorkspaceCleanupPage.clearSelectionKey,
                              label: Text(l10n.workspaceCleanupClearSelection),
                              onPressed: _running ? null : () => setState(_selectedWorktrees.clear),
                            ),
                        ],
                      ),
                    ),
                  for (final wt in worktrees)
                    _WorktreeCleanupRow(
                      key: WorkspaceCleanupPage.worktreeRowKey(wt.taskId),
                      item: wt,
                      selected: _selectedWorktrees.contains(wt.taskId),
                      local: local,
                      onTap: isCleanupItemRemovable(wt) && !_running ? () => _toggleWorktree(wt) : null,
                    ),
                ],
              ],
            ),
            SettingsSection(
              title: l10n.workspaceCleanupRegisteredSection,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
                  child: Text(
                    l10n.workspaceCleanupRegisteredHint,
                    style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary, height: 1.45),
                  ),
                ),
                if (workspaces.isEmpty)
                  ListPageRow(
                    icon: AppIcons.workspace,
                    title: l10n.workspaceCleanupRegisteredEmpty,
                    chevron: false,
                  )
                else ...[
                  if (unusedWorkspaces.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          ActionChip(
                            key: WorkspaceCleanupPage.selectUnusedWorkspacesKey,
                            avatar: const Icon(AppIcons.checkboxOn, size: 16),
                            label: Text(l10n.workspaceCleanupSelectUnusedWorkspaces),
                            onPressed: _running
                                ? null
                                : () => setState(() => _selectedWorkspaces.addAll(unusedWorkspaces)),
                          ),
                        ],
                      ),
                    ),
                  for (final ws in workspaces)
                    Builder(
                      builder: (context) {
                        final count = counts[ws.workspaceId] ?? 0;
                        final selected = _selectedWorkspaces.contains(ws.workspaceId);
                        final pinned = prefs.pinned.contains(ws.workspaceId);
                        return ListPageRow(
                          key: WorkspaceCleanupPage.workspaceRowKey(ws.workspaceId),
                          leading: Icon(
                            selected ? AppIcons.checkboxOn : AppIcons.checkboxOff,
                            size: 22,
                            color: selected ? theme.colorScheme.primary : colors.textTertiary,
                          ),
                          title: workspaceTitle(ws),
                          badge: pinned ? StatusChip(tone: StatusTone.idle, label: l10n.commonPin) : null,
                          subtitle: displayPath(ws.path, local: local),
                          subtitleMaxLines: 2,
                          meta: conversationCountLabel(count),
                          chevron: false,
                          onTap: _running ? null : () => _toggleWorkspace(ws.workspaceId),
                        );
                      },
                    ),
                ],
              ],
            ),
            const SizedBox(height: 112),
          ],
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: Container(
            padding: EdgeInsets.fromLTRB(16, 12, 16, MediaQuery.paddingOf(context).bottom + 12),
            decoration: BoxDecoration(
              color: surfaces.card.fill,
              border: Border(top: BorderSide(color: theme.colorScheme.outlineVariant, width: 0.5)),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  totalSelected == 0
                      ? l10n.workspaceCleanupNoneSelected
                      : l10n.workspaceCleanupSelectionSummary(selectedWtCount, selectedWsCount),
                  style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                ),
                const SizedBox(height: 8),
                FilledButton.icon(
                  key: WorkspaceCleanupPage.reviewButtonKey,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(double.infinity, 46),
                    backgroundColor: totalSelected > 0 ? colors.danger : null,
                    foregroundColor: totalSelected > 0 ? colors.onDanger : null,
                  ),
                  onPressed: totalSelected == 0 || _running
                      ? null
                      : () => unawaited(
                          _reviewAndRemove(
                            owner: currentOwner,
                            allWorktrees: worktrees ?? const [],
                            allWorkspaces: workspaces,
                            isLocal: local,
                          ),
                        ),
                  icon: _running
                      ? SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: colors.onDanger),
                        )
                      : const Icon(AppIcons.clearAll, size: 18),
                  label: Text(_running ? l10n.workspaceCleanupRunning : l10n.workspaceCleanupReviewButton(totalSelected)),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _WorktreeCleanupRow extends StatelessWidget {
  const _WorktreeCleanupRow({
    super.key,
    required this.item,
    required this.selected,
    required this.local,
    required this.onTap,
  });

  final CollaborationCleanupItem item;
  final bool selected;
  final bool local;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final removable = isCleanupItemRemovable(item);

    final StatusChip badge = switch (item.evaluation) {
      'removable' when !item.dirty => StatusChip(tone: StatusTone.ok, label: l10n.workspaceCleanupCleanBadge),
      'kept-dirty' => StatusChip(tone: StatusTone.warn, label: l10n.workspaceCleanupLockedDirty),
      'kept-dependent-review' => StatusChip(tone: StatusTone.busy, label: l10n.workspaceCleanupLockedReview),
      'kept-running' => StatusChip(tone: StatusTone.busy, label: l10n.workspaceCleanupLockedRunning),
      _ => StatusChip(
          tone: item.dirty ? StatusTone.warn : StatusTone.idle,
          label: item.reason.trim().isNotEmpty ? item.reason.trim() : l10n.workspaceCleanupLockedRunning,
        ),
    };

    final detailParts = <String>[
      agentDisplayName(item.agent, l10n),
      if (item.cwd case final cwd? when cwd.isNotEmpty) displayPath(cwd, local: local),
      if (!removable && item.reason.trim().isNotEmpty) item.reason.trim(),
    ];

    return ListPageRow(
      leading: removable
          ? Icon(
              selected ? AppIcons.checkboxOn : AppIcons.checkboxOff,
              size: 22,
              color: selected ? theme.colorScheme.primary : colors.textTertiary,
            )
          : Icon(AppIcons.lock, size: 20, color: item.dirty ? colors.warning : colors.textTertiary),
      title: item.title,
      titleMaxLines: 2,
      badge: badge,
      subtitle: detailParts.join(' · '),
      subtitleMaxLines: 3,
      trailing: AgentBrandMark(agentId: item.agent, size: 20),
      chevron: false,
      onTap: onTap,
    );
  }
}
