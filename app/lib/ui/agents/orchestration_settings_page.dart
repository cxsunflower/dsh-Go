// 设置 › 编排 (Settings › Orchestration): what this host can coordinate right
// now, read from the host itself.
//
// Every row is status. The page never starts a Lead and never reads a
// collaboration board — reading a board lets the host keep dispatching tasks
// that are already ready — so opening the page does nothing on the host;
// Refresh re-reads the same side-effect-free sources. Rows that change
// something open the page that already owns it (Plugins for the Agent Teams
// bundle, Agents for per-agent access, DSH subagent settings for the native
// limits, cleanup and permissions for the task lifecycle).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_conversations_state.dart' show visibleNativeSessionProvider;
import '../../state/agents_state.dart' show agentTeamBundleProvider;
import '../../state/connection_state.dart' show activeConnectionProvider;
import '../../state/engine_settings_state.dart' show FieldRef, engineSettingsProvider;
import '../../state/orchestration_workers_state.dart';
import '../../state/plugins_state.dart' show installedPluginsProvider;
import '../../state/sessions_state.dart' show currentSessionProvider;
import '../common/app_sheet.dart';
import '../common/list_page_row.dart';
import '../common/status_chip.dart';
import '../engine_settings/namespace_copy.dart' show copyOf;
import '../engine_settings/schema_fields.dart' show FieldUnit, formatFieldNumber;
import '../engine_settings/subagent_settings_page.dart';
import '../features/permission_page.dart' show PermissionPage;
import '../plugins/plugins_screen.dart' show PluginsScreen, PluginsTab;
import '../settings/settings_widgets.dart' show SettingsSection;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../workspace/workspace_cleanup_page.dart';
import 'agent_cli_setup_sheet.dart' show activeHostDisplayName;
import 'agent_ui_preferences.dart';
import 'agents_settings_page.dart';
import 'provider_theme.dart' show agentDisplayName;
import 'team_page.dart';

bool _isDshId(String id) => id.trim().toLowerCase() == 'dsh';

/// Which workers start with writes and which start read-only, from the
/// per-agent collaboration access saved for this host. DSH's own subagents
/// follow each task's own write flag instead, so they are not listed.
({List<String> writable, List<String> readOnly}) orchestrationAccess(
  Iterable<String> workers,
  AgentUiPreferences prefs,
) => (
  writable: [
    for (final id in workers)
      if (!_isDshId(id) && prefs.collabWriteDefaultFor(id)) id,
  ],
  readOnly: [
    for (final id in workers)
      if (!_isDshId(id) && !prefs.collabWriteDefaultFor(id)) id,
  ],
);

/// How the board row reads.
enum OrchestrationBoardState {
  /// No host connection: nothing can be opened.
  offline,

  /// This host has no collaboration board route.
  unavailable,

  /// No conversation at all is open.
  noChat,

  /// An external agent is on screen, so the native conversation behind it is
  /// hidden: an unrelated Lead must not be acted on.
  external,

  /// A visible native conversation can carry a board.
  ready,
}

/// Decides the board row from what is on screen, never from a hidden
/// selection: only the visible native conversation may open its own board.
///
/// The host decides whether a conversation is a Lead (any top-level native
/// session with no delegation depth; the board's own `resolveLead` refuses
/// subagents), so this never second-guesses it — requiring a team projection
/// or a session-list row here would wrongly block ordinary DSH chats.
OrchestrationBoardState orchestrationBoardState({
  required bool connected,
  required bool boardOffered,
  required String? currentSessionId,
  required String? visibleNativeSessionId,
}) {
  if (!connected) return OrchestrationBoardState.offline;
  if (!boardOffered) return OrchestrationBoardState.unavailable;
  if (visibleNativeSessionId != null) return OrchestrationBoardState.ready;
  return currentSessionId == null ? OrchestrationBoardState.noChat : OrchestrationBoardState.external;
}

/// Settings › Orchestration: the host's own Agent Teams bundle row, the
/// workers its board can dispatch to, how those workers start, the native DSH
/// subagent limits, the task lifecycle, and the way into the visible
/// conversation's collaboration board.
class OrchestrationSettingsPage extends ConsumerWidget {
  const OrchestrationSettingsPage({super.key});

  static const pageKey = ValueKey<String>('orchestration-settings-page');
  static const refreshButtonKey = ValueKey<String>('orchestration-settings-refresh');
  static const hostCollabRowKey = ValueKey<String>('orchestration-settings-host-collab');
  static const workersRowKey = ValueKey<String>('orchestration-settings-workers');
  static const accessRowKey = ValueKey<String>('orchestration-settings-access');
  static const messageLanguageRowKey = ValueKey<String>('orchestration-settings-language');
  static Key messageLanguageOptionKey(String lang) => ValueKey<String>('orchestration-settings-language-$lang');
  static const subagentDepthRowKey = ValueKey<String>('orchestration-settings-subagent-depth');
  static const subagentConcurrencyRowKey = ValueKey<String>('orchestration-settings-subagent-concurrency');
  static const cleanupRowKey = ValueKey<String>('orchestration-settings-cleanup');
  static const approvalsRowKey = ValueKey<String>('orchestration-settings-approvals');
  static const boardRowKey = ValueKey<String>('orchestration-settings-board');

  void _refresh(WidgetRef ref) {
    ref.invalidate(installedPluginsProvider);
    ref.invalidate(orchestrationWorkersProvider);
    ref.invalidate(agentUiPreferencesProvider);
    ref.invalidate(engineSettingsProvider);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final connected = ref.watch(activeConnectionProvider).value != null;
    final hostName = activeHostDisplayName(context, ref);

    // The host's own read-only worker list, not the app's agent catalog: the
    // catalog also lists CLIs that only chat, and the host decides which of
    // its CLIs are enabled for collaboration and can run.
    final workersAsync = ref.watch(orchestrationWorkersProvider);
    final workers = workersAsync.value;
    final boardOffered = !workersAsync.hasError && workers != null;
    final prefs = ref.watch(agentUiPreferencesProvider);
    final access = orchestrationAccess(workers ?? const [], prefs);

    final bundleAsync = ref.watch(agentTeamBundleProvider);
    final bundle = bundleAsync.value;
    final (String collabBody, StatusChip? collabChip) = switch (bundleAsync) {
      _ when !connected => (l10n.orchestrationOffline, null),
      AsyncValue(isLoading: true, hasValue: false) => (l10n.orchestrationHostCollabChecking, null),
      AsyncValue(hasError: true, hasValue: false) => (l10n.orchestrationHostCollabFailed, null),
      _ => switch (bundle) {
        null => (l10n.orchestrationHostCollabMissing, StatusChip(tone: StatusTone.idle, label: l10n.orchestrationNotOffered)),
        final row when row.enabled => (
          l10n.orchestrationHostCollabOn,
          StatusChip(tone: StatusTone.ok, label: l10n.stateInventoryEnabled),
        ),
        _ => (l10n.orchestrationHostCollabOff, StatusChip(tone: StatusTone.warn, label: l10n.stateInventoryDisabled)),
      },
    };

    final String workersBody;
    if (!connected) {
      workersBody = l10n.orchestrationOffline;
    } else if (workersAsync.isLoading && !workersAsync.hasValue) {
      workersBody = l10n.orchestrationWorkersChecking;
    } else if (workersAsync.hasError) {
      workersBody = l10n.orchestrationWorkersFailed;
    } else if (workers == null) {
      workersBody = l10n.orchestrationWorkersUnavailable;
    } else if (workers.isEmpty) {
      workersBody = l10n.orchestrationWorkersNone;
    } else {
      workersBody = l10n.orchestrationWorkersList(
        [for (final id in workers) agentDisplayName(id, l10n)].join(', '),
        workers.length,
      );
    }

    final String accessBody;
    if (!connected) {
      accessBody = l10n.orchestrationOffline;
    } else if (workers == null) {
      accessBody = l10n.orchestrationAccessUnavailable;
    } else if (access.writable.isEmpty) {
      accessBody = l10n.orchestrationAccessReadOnly;
    } else {
      accessBody = l10n.orchestrationAccessWrites(
        [for (final id in access.writable) agentDisplayName(id, l10n)].join(', '),
      );
    }

    // Native DSH subagent limits, read from the engine's own `subagent`
    // namespace; the rows open the real subagent settings page.
    final engine = ref.watch(engineSettingsProvider).value;
    final limitsServed = engine?.served(SubagentSettingsPage.limitsNs) ?? false;
    String? limitOf(String key) {
      final value = engine?.valueOf(FieldRef(SubagentSettingsPage.limitsNs, [key]));
      final copy = copyOf(SubagentSettingsPage.limitsNs, [key]);
      return value is num ? formatFieldNumber(value, FieldUnit.plain, copy) : null;
    }

    // The board row only ever describes the conversation that is on screen.
    final currentSessionId = ref.watch(currentSessionProvider);
    final visibleNative = ref.watch(visibleNativeSessionProvider);
    final boardState = orchestrationBoardState(
      connected: connected,
      boardOffered: boardOffered,
      currentSessionId: currentSessionId,
      visibleNativeSessionId: visibleNative,
    );
    final boardBody = switch (boardState) {
      OrchestrationBoardState.offline => l10n.orchestrationBoardOffline,
      OrchestrationBoardState.unavailable => l10n.orchestrationBoardUnavailable,
      OrchestrationBoardState.noChat => l10n.orchestrationBoardNone,
      OrchestrationBoardState.external => l10n.orchestrationBoardExternal,
      OrchestrationBoardState.ready => l10n.orchestrationBoardReady,
    };

    void openBoard() {
      final lead = visibleNative;
      if (lead == null || boardState != OrchestrationBoardState.ready) return;
      unawaited(Navigator.of(context).push(TeamPage.route(sessionId: lead, initialCollab: true)));
    }

    void openSubagents() => unawaited(
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SubagentSettingsPage())),
    );

    void openAgents() => unawaited(
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const AgentsSettingsPage())),
    );

    final languageLabel = prefs.orchestrationLanguage == 'zh'
        ? l10n.orchestrationMessageLanguageZh
        : l10n.orchestrationMessageLanguageEn;

    Future<void> pickLanguage() async {
      final chosen = await showAppSheet<String>(
        context,
        builder: (sheet) {
          final colors = Theme.of(sheet).colorScheme;
          return SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SheetHeader(l10n.orchestrationMessageLanguage),
                SheetGroup(
                  children: [
                    for (final entry in [
                      (id: 'zh', label: l10n.orchestrationMessageLanguageZh),
                      (id: 'en', label: l10n.orchestrationMessageLanguageEn),
                    ])
                      ListTile(
                        key: OrchestrationSettingsPage.messageLanguageOptionKey(entry.id),
                        title: Text(entry.label),
                        trailing: prefs.orchestrationLanguage == entry.id
                            ? Icon(AppIcons.selected, size: 18, color: colors.primary)
                            : null,
                        onTap: () => Navigator.pop(sheet, entry.id),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
            ),
          );
        },
      );
      if (chosen == null) return;
      await ref.read(agentUiPreferencesProvider.notifier).setOrchestrationLanguage(chosen);
    }

    return AppPage.list(
      key: OrchestrationSettingsPage.pageKey,
      title: l10n.orchestrationSettingsTitle,
      subtitle: Text('${l10n.orchestrationSettingsSubtitle} · $hostName'),
      actions: [
        GlassIconButton(
          key: OrchestrationSettingsPage.refreshButtonKey,
          icon: AppIcons.refresh,
          tooltip: l10n.agentSettingsRecheck,
          onPressed: connected ? () => _refresh(ref) : null,
        ),
      ],
      children: [
        SettingsSection(
          title: l10n.orchestrationHostSection,
          footer: Text(l10n.orchestrationHostFooter),
          children: [
            ListPageRow(
              key: OrchestrationSettingsPage.hostCollabRowKey,
              icon: AppIcons.team,
              title: l10n.orchestrationHostCollab,
              subtitle: collabBody,
              subtitleMaxLines: 2,
              trailing: collabChip,
              onTap: connected
                  ? () => unawaited(
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const PluginsScreen(initialTab: PluginsTab.installed),
                        ),
                      ),
                    )
                  : null,
            ),
            ListPageRow(
              key: OrchestrationSettingsPage.workersRowKey,
              icon: AppIcons.subagents,
              title: l10n.orchestrationWorkers,
              subtitle: workersBody,
              subtitleMaxLines: 2,
              onTap: connected ? openAgents : null,
            ),
            ListPageRow(
              key: OrchestrationSettingsPage.accessRowKey,
              icon: AppIcons.lock,
              title: l10n.orchestrationAccess,
              subtitle: accessBody,
              subtitleMaxLines: 2,
              onTap: connected ? openAgents : null,
            ),
          ],
        ),
        SettingsSection(
          title: l10n.orchestrationSubagentsSection,
          footer: Text(l10n.orchestrationSubagentsFooter),
          children: [
            ListPageRow(
              key: OrchestrationSettingsPage.subagentDepthRowKey,
              icon: AppIcons.subagents,
              title: copyOf(SubagentSettingsPage.limitsNs, ['maxDepth']).label ?? l10n.engineSubagentMaxDepth,
              subtitle: limitsServed ? limitOf('maxDepth') : l10n.orchestrationSubagentsUnavailable,
              subtitleMaxLines: 2,
              onTap: connected ? openSubagents : null,
            ),
            ListPageRow(
              key: OrchestrationSettingsPage.subagentConcurrencyRowKey,
              icon: AppIcons.subagents,
              title: copyOf(SubagentSettingsPage.limitsNs, ['maxActiveSubagents']).label ?? l10n.engineSubagentMaxActive,
              subtitle: limitsServed ? limitOf('maxActiveSubagents') : l10n.orchestrationSubagentsUnavailable,
              subtitleMaxLines: 2,
              onTap: connected ? openSubagents : null,
            ),
          ],
        ),
        SettingsSection(
          title: l10n.orchestrationLifecycleSection,
          children: [
            ListPageRow(
              key: OrchestrationSettingsPage.cleanupRowKey,
              icon: AppIcons.clearAll,
              title: l10n.workspaceCleanupTitle,
              subtitle: l10n.orchestrationCleanupBody,
              subtitleMaxLines: 2,
              onTap: connected
                  ? () => unawaited(
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => WorkspaceCleanupPage(leadId: visibleNative),
                        ),
                      ),
                    )
                  : null,
            ),
            ListPageRow(
              key: OrchestrationSettingsPage.approvalsRowKey,
              icon: AppIcons.lock,
              title: l10n.orchestrationApprovals,
              subtitle: l10n.orchestrationApprovalsBody,
              subtitleMaxLines: 3,
              onTap: connected
                  ? () => unawaited(
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(builder: (_) => PermissionPage(sessionId: visibleNative)),
                      ),
                    )
                  : null,
            ),
          ],
        ),
        SettingsSection(
          title: l10n.orchestrationBoardSection,
          footer: Text(l10n.orchestrationBoardFooter),
          children: [
            ListPageRow(
              key: OrchestrationSettingsPage.messageLanguageRowKey,
              icon: AppIcons.chat,
              title: l10n.orchestrationMessageLanguage,
              subtitle: l10n.orchestrationMessageLanguageSubtitle(languageLabel),
              subtitleMaxLines: 2,
              value: languageLabel,
              onTap: () => unawaited(pickLanguage()),
            ),
            ListPageRow(
              key: OrchestrationSettingsPage.boardRowKey,
              icon: AppIcons.team,
              title: l10n.orchestrationBoardOpen,
              subtitle: boardBody,
              subtitleMaxLines: 3,
              onTap: boardState == OrchestrationBoardState.ready ? openBoard : null,
            ),
          ],
        ),
      ],
    );
  }
}
