// Manage vendor agents, defaults, open surface, permissions, commands, and
// custom launch profiles available on the current host — modeled after the
// Orca Agents settings surface using native dsh-Go components and theming.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../runtime/runtime_state.dart';
import '../../state/agent_conversations_state.dart';
import '../../state/agent_launch_profiles.dart';
import '../../state/agent_profile_launch.dart';
import '../../state/connection_state.dart';
import '../../state/features_state.dart' show agentPresetsProvider, permissionStateProvider;
import '../../state/hosts_state.dart' show HostRef, activeHostProvider;
import '../../state/models_state.dart' show currentModelCatalogProvider;
import '../../state/read_list_identity.dart' show ReadListIdentity, verifiedHostPreferenceIdentityProvider;
import '../../state/settings_state.dart' show settingsProvider;
import '../../state/workspaces_state.dart' show workspacePrefsProvider;
import '../chat/model_sheet.dart' show effortLabel, modelShortName;
import '../chat/new_chat_options.dart' show newChatPresets;
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/list_page_row.dart';
import '../common/segmented_pill.dart';
import '../common/sheet_title_bar.dart';
import '../common/status_chip.dart';
import '../features/agent_presets_page.dart';
import '../features/feature_format.dart' show agentPresetName, permissionHint, permissionName;
import '../features/permission_page.dart' show PermissionPage, confirmPermission, writePermissionDefault;
import '../providers/providers_page.dart';
import '../remote/remote_screen.dart';
import '../settings/index/spots.dart';
import '../settings/settings_widgets.dart' show SettingsSection;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../workspace/github_work_page.dart';
import '../workspace/workspace_cleanup_page.dart';
import 'agent_brand_mark.dart';
import 'agent_cli_setup_sheet.dart';
import 'agent_profile_form_page.dart';
import 'agent_ui_preferences.dart';
import 'provider_theme.dart';

/// Settings › Agents page, also reachable from the New Conversation launch
/// sheet via "Manage or add agents".
class AgentsSettingsPage extends ConsumerStatefulWidget {
  const AgentsSettingsPage({super.key, this.workspace, this.initialDraft, this.onLaunched});

  /// Explicit workspace forwarded from a workspace-scoped launch picker.
  final Workspace? workspace;

  /// Optional initial draft text forwarded from a chooser caller (e.g. GitHub ref).
  final String? initialDraft;

  /// Optional callback invoked after launching an agent or custom profile.
  /// Defaults to popping back to the root chat route.
  final VoidCallback? onLaunched;

  static const pageKey = ValueKey<String>('agents-settings-page');
  static const recheckButtonKey = ValueKey<String>('agents-settings-recheck');
  static const addButtonKey = ValueKey<String>('agents-settings-add');
  static const addRowKey = ValueKey<String>('agents-settings-add-row');
  static const launchErrorKey = ValueKey<String>('agents-settings-launch-error');
  static const configSaveErrorKey = ValueKey<String>('agents-config-save-error');
  static const openModeChatCardKey = ValueKey<String>('agents-settings-open-chat');
  static const openModeCliCardKey = ValueKey<String>('agents-settings-open-cli');
  static const openModePerAgentKey = ValueKey<String>('agents-settings-open-per-agent');
  static const newAgentsPermissionKey = ValueKey<String>('agents-settings-permission-picker');
  static const installedCountBadgeKey = ValueKey<String>('agents-settings-installed-count');
  static const installedRefreshKey = ValueKey<String>('agents-settings-installed-refresh');
  static const workspaceCleanupEntryKey = ValueKey<String>('agents-settings-workspace-cleanup');
  static const githubWorkEntryKey = ValueKey<String>('agents-settings-github-work');

  static Key profileRowKey(String profileId) => ValueKey<String>('agents-settings-profile-$profileId');
  static Key profileLaunchButtonKey(String profileId) => ValueKey<String>('agents-settings-profile-launch-$profileId');
  static Key profileDeleteButtonKey(String profileId) => ValueKey<String>('agents-settings-profile-delete-$profileId');
  static Key availableAgentRowKey(String agentId) => ValueKey<String>('agents-settings-available-$agentId');
  static Key unavailableAgentRowKey(String agentId) => ValueKey<String>('agents-settings-unavailable-$agentId');
  static Key agentSurfaceToggleKey(String agentId) => ValueKey<String>('agents-settings-surface-$agentId');
  static Key agentEnableSwitchKey(String agentId) => ValueKey<String>('agents-settings-enable-$agentId');
  static Key agentOverflowKey(String agentId) => ValueKey<String>('agents-settings-more-$agentId');
  static Key agentDefaultBadgeKey(String agentId) => ValueKey<String>('agents-settings-default-$agentId');

  @override
  ConsumerState<AgentsSettingsPage> createState() => _AgentsSettingsPageState();
}

class _AgentsSettingsPageState extends ConsumerState<AgentsSettingsPage> {
  ({AgentLaunchProfile profile, HostRef host, ReadListIdentity? identity})? _failedLaunch;
  late final HostRef _ownerHost;
  late final ReadListIdentity? _ownerIdentity;
  bool _hostRetired = false;
  bool _savingPermission = false;
  final GlobalKey _installedSectionKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _ownerHost = ref.read(activeHostProvider);
    _ownerIdentity = ref.read(verifiedHostPreferenceIdentityProvider);
    ref.listenManual(activeHostProvider, (prev, next) {
      if (prev != next) {
        if (next != _ownerHost) _hostRetired = true;
        if (_failedLaunch != null && mounted) {
          setState(() => _failedLaunch = null);
        }
      }
    });
    ref.listenManual(verifiedHostPreferenceIdentityProvider, (prev, next) {
      if (prev != next) {
        if (_ownerIdentity != null && next != _ownerIdentity) _hostRetired = true;
        if (_failedLaunch != null && mounted) {
          setState(() => _failedLaunch = null);
        }
      }
    });
  }

  Workspace? get _explicitWorkspace =>
      !_hostRetired && ref.read(activeHostProvider) == _ownerHost ? widget.workspace : null;

  String? get _scopedInitialDraft {
    if (_hostRetired || ref.read(activeHostProvider) != _ownerHost) return null;
    if (_ownerIdentity != null && ref.read(verifiedHostPreferenceIdentityProvider) != _ownerIdentity) return null;
    final draft = widget.initialDraft;
    return draft == null || draft.isEmpty ? null : draft;
  }

  Future<void> _runVendorPrefUpdate(Future<void> Function() action, {String? successNotice}) async {
    try {
      await action();
      if (mounted && successNotice != null) {
        showBriefNotice(context, successNotice);
      }
    } catch (_) {
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(SnackBar(content: Text(context.l10n.agentSettingsSaveFailed)));
    }
  }

  void _commitExplicitWorkspace(Workspace? workspace) {
    if (workspace == null) return;
    unawaited(ref.read(workspacePrefsProvider.notifier).select(workspace.workspaceId));
  }

  void _returnToChat() {
    if (widget.onLaunched case final callback?) {
      callback();
      return;
    }
    if (mounted) Navigator.of(context).popUntil((route) => route.isFirst);
  }

  void _scrollToInstalled() {
    final target = _installedSectionKey.currentContext;
    if (target != null) {
      unawaited(
        Scrollable.ensureVisible(
          target,
          duration: AppMotion.of(context, AppMotion.standard),
          curve: AppMotion.std,
          alignment: 0.08,
        ),
      );
    }
  }

  Future<void> _openForm({AgentLaunchProfile? existing, String? initialAgent}) async {
    await Navigator.of(context).push<AgentLaunchProfile?>(
      MaterialPageRoute<AgentLaunchProfile?>(
        builder: (_) => AgentProfileFormPage(existing: existing, initialAgent: initialAgent),
      ),
    );
    if (mounted && _failedLaunch != null) {
      setState(() => _failedLaunch = null);
    }
  }

  void _launchProfile(
    AgentLaunchProfile profile, {
    required HostRef ownerHost,
    required ReadListIdentity? ownerIdentity,
  }) {
    if (ref.read(activeHostProvider) != ownerHost ||
        ref.read(verifiedHostPreferenceIdentityProvider) != ownerIdentity) {
      return;
    }
    HapticFeedback.selectionClick();
    final explicitWorkspace = _explicitWorkspace;
    final scopedDraft = _scopedInitialDraft;
    try {
      final prefs = ref.read(agentUiPreferencesProvider);
      final tabKey = launchSavedAgentProfile(
        ref,
        profile,
        workspace: explicitWorkspace,
        surface: prefs.surfaceOverrideFor(profile.agent),
      );
      if (scopedDraft != null) {
        ref.read(agentWorkbenchProvider.notifier).setDraft(tabKey, scopedDraft);
      }
      _commitExplicitWorkspace(explicitWorkspace);
      if (mounted && _failedLaunch != null) {
        setState(() => _failedLaunch = null);
      }
      _returnToChat();
    } on AgentLaunchProfileUnavailable {
      if (mounted) {
        setState(() => _failedLaunch = (profile: profile, host: ownerHost, identity: ownerIdentity));
      }
    }
  }

  void _launchBaseAgent(AgentConversationAgent agent) {
    HapticFeedback.selectionClick();
    final explicitWorkspace = _explicitWorkspace;
    final scopedDraft = _scopedInitialDraft;
    _commitExplicitWorkspace(explicitWorkspace);
    final prefs = ref.read(agentUiPreferencesProvider);
    final model = prefs.effectiveModelFor(agent);
    final tabKey = ref.read(agentWorkbenchProvider.notifier).newDraft(
          agent,
          model: model,
          surface: prefs.effectiveSurfaceFor(agent),
          workspace: readLaunchWorkspace(ref, workspace: explicitWorkspace),
        );
    if (scopedDraft != null) {
      ref.read(agentWorkbenchProvider.notifier).setDraft(tabKey, scopedDraft);
    }
    _returnToChat();
  }

  Future<void> _pickDefaultPermission() async {
    if (_savingPermission) return;
    final l10n = context.l10n;
    final owner = ref.read(activeHostProvider);
    final client = ref.read(activeConnectionProvider).value?.client;
    final permState = ref.read(permissionStateProvider(null)).value;
    final options = permState?.defaultOptions ?? permState?.options.where((o) => o.value != 'auto').toList();

    final picked = await showAppSheet<String>(
      context,
      isScrollControlled: true,
      builder: (sheet) {
        final scheme = Theme.of(sheet).colorScheme;
        final isLocal = ref.read(activeConnectionProvider).value?.isLocal ?? true;
        final autoApprove = ref.read(settingsProvider).autoApproveCommands;
        final safe = ref.read(localRuntimeProvider).status.inSafeMode;
        final current = isLocal && autoApprove && !safe ? 'danger-full-access' : permState?.hostDefault;

        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * 0.78),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SheetTitleBar(l10n.agentSettingsPermissionLabel, leading: const Icon(AppIcons.permissions, size: 20)),
                  if (client == null || options == null || options.isEmpty)
                    SheetGroup(
                      children: [
                        ListPageRow(
                          icon: AppIcons.info,
                          title: l10n.agentSettingsPermissionUnavailable,
                          titleMaxLines: 2,
                          chevron: false,
                        ),
                      ],
                    )
                  else
                    SheetGroup(
                      children: [
                        for (final o in options)
                          ListPageRow(
                            key: ValueKey('agents-perm-option-${o.value}'),
                            icon: o.value == 'danger-full-access' || o.value == 'auto'
                                ? AppIcons.securityWarning
                                : AppIcons.permissions,
                            iconColor: o.value == 'danger-full-access' || o.value == 'auto'
                                ? DshColors.of(sheet).warning
                                : null,
                            title: permissionName(o.value, o.name),
                            subtitle: permissionHint(o.value, o.description),
                            subtitleMaxLines: 2,
                            chevron: false,
                            trailing: o.value == current
                                ? Icon(AppIcons.selected, size: 20, color: scheme.primary)
                                : const SizedBox(width: 20),
                            onTap: () => Navigator.of(sheet).pop(o.value),
                          ),
                      ],
                    ),
                  SheetGroup(
                    children: [
                      ListPageRow(
                        icon: AppIcons.configure,
                        title: l10n.agentSettingsPermissionFullSettings,
                        onTap: () => Navigator.of(sheet).pop('__open_full__'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
        );
      },
    );

    if (!mounted || picked == null) return;
    if (picked == '__open_full__') {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => PermissionPage(sessionId: ref.read(visibleNativeSessionProvider)),
        ),
      );
      return;
    }
    if (client == null || permState?.defaultRevision == null || ref.read(activeHostProvider) != owner) return;
    if (!await confirmPermission(context, picked) || !mounted || ref.read(activeHostProvider) != owner) return;

    setState(() => _savingPermission = true);
    try {
      final problem = await writePermissionDefault(ref, client, picked, permState!.defaultRevision!);
      if (problem != null && mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(problem)));
      }
    } finally {
      ref.invalidate(permissionStateProvider(null));
      if (mounted) setState(() => _savingPermission = false);
    }
  }

  Future<void> _confirmDeleteProfile(
    AgentLaunchProfile profile,
    String hostName, {
    required HostRef ownerHost,
    required ReadListIdentity? ownerIdentity,
  }) async {
    if (ownerIdentity == null) return;
    final l10n = context.l10n;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(l10n.agentProfileDeleteTitle(profile.name)),
        content: Text(l10n.agentProfileDeleteBody(hostName)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
          FilledButton(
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
    if (ok != true || !mounted) return;
    if (ref.read(activeHostProvider) != ownerHost ||
        ref.read(verifiedHostPreferenceIdentityProvider) != ownerIdentity) {
      return;
    }
    try {
      await ref.read(agentLaunchProfilesProvider.notifier).remove(profile.id);
      if (!mounted) return;
      if (_failedLaunch?.profile.id == profile.id) {
        setState(() => _failedLaunch = null);
      }
      showBriefNotice(context, l10n.agentProfileDeleted(profile.name));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(l10n.agentProfileDeleteFailed('$error'))),
      );
    }
  }

  Future<void> _openAvailableAgentActions(
    AgentConversationAgent agent, {
    required bool canEdit,
    required bool isDefault,
    required bool enabled,
    required HostRef ownerHost,
    required ReadListIdentity? ownerIdentity,
  }) async {
    final l10n = context.l10n;
    final isDsh = agent.id == 'dsh';
    final label = agentDisplayName(agent.id, l10n);
    final action = await showAppSheet<String>(
      context,
      builder: (sheet) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(label, leading: AgentBrandMark(agentId: agent.id, size: 22)),
            SheetGroup(
              children: [
                if (isDsh || enabled)
                  ListPageRow(
                    icon: AppIcons.play,
                    title: l10n.commonNewChat,
                    chevron: false,
                    onTap: () => Navigator.of(sheet).pop('launch'),
                  ),
                if (canEdit)
                  ListPageRow(
                    key: ValueKey('agents-action-default-${agent.id}'),
                    icon: isDefault ? AppIcons.isDefault : AppIcons.setDefault,
                    title: isDefault ? l10n.agentSettingsAlreadyDefault : l10n.agentSettingsSetDefault,
                    chevron: false,
                    onTap: isDefault ? null : () => Navigator.of(sheet).pop('set-default'),
                  ),
                if (!isDsh)
                  ListPageRow(
                    key: ValueKey('agents-action-config-${agent.id}'),
                    icon: AppIcons.command,
                    title: l10n.agentSettingsCommandConfig,
                    onTap: () => Navigator.of(sheet).pop('config'),
                  ),
                if (!isDsh && agent.cliManagement != null)
                  ListPageRow(
                    icon: AppIcons.download,
                    title: l10n.agentCliManage,
                    onTap: () => Navigator.of(sheet).pop('manage-cli'),
                  ),
                if (canEdit)
                  ListPageRow(
                    icon: AppIcons.add,
                    title: l10n.agentSettingsCreateForAgent(label),
                    onTap: () => Navigator.of(sheet).pop('create'),
                  ),
                if (isDsh) ...[
                  ListPageRow(
                    icon: AppIcons.providers,
                    title: l10n.agentSettingsManageModels,
                    onTap: () => Navigator.of(sheet).pop('models'),
                  ),
                  ListPageRow(
                    icon: AppIcons.configure,
                    title: l10n.agentSettingsManagePresets,
                    onTap: () => Navigator.of(sheet).pop('presets'),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (ref.read(activeHostProvider) != ownerHost ||
        ref.read(verifiedHostPreferenceIdentityProvider) != ownerIdentity) {
      return;
    }
    switch (action) {
      case 'launch':
        final catalog = ref.read(agentConversationCatalogProvider);
        final prefs = ref.read(agentUiPreferencesProvider);
        final current = catalog.isLoading || catalog.hasError
            ? null
            : resolveLaunchableCatalogAgent(catalog.value, agent.id, uiPrefs: prefs);
        if (current != null || isDsh) {
          _launchBaseAgent(current ?? const AgentConversationAgent(id: 'dsh'));
        } else {
          await showAgentCliSetupSheet(
            context,
            agentId: agent.id,
            workspace: _explicitWorkspace,
            initialDraft: _scopedInitialDraft,
            showManageAgents: true,
            onLaunched: _returnToChat,
          );
        }
      case 'set-default':
        await _runVendorPrefUpdate(
          () => ref.read(agentUiPreferencesProvider.notifier).setDefaultAgent(agent.id),
          successNotice: '${l10n.agentSettingsDefaultBadge}: $label',
        );
      case 'config':
        await _openAgentConfigSheet(agent, canEdit: canEdit, ownerHost: ownerHost, ownerIdentity: ownerIdentity);
      case 'manage-cli':
        await showAgentCliSetupSheet(context, agentId: agent.id);
      case 'create':
        if (ownerIdentity == null) return;
        await _openForm(initialAgent: agent.id);
      case 'models':
        await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const ProvidersPage()));
      case 'presets':
        await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const AgentPresetsPage()));
    }
  }

  Future<void> _openAgentConfigSheet(
    AgentConversationAgent agent, {
    required bool canEdit,
    required HostRef ownerHost,
    required ReadListIdentity? ownerIdentity,
  }) async {
    if (agent.id == 'dsh') return;
    final l10n = context.l10n;
    final label = agentDisplayName(agent.id, l10n);
    final models = realModelsForAgent(agent);
    String? sheetError;

    await showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheet) => StatefulBuilder(
        builder: (sheetContext, setSheetState) => Consumer(
          builder: (sheetContext, sheetRef, _) {
            final prefs = sheetRef.watch(agentUiPreferencesProvider);
            final notifier = sheetRef.read(agentUiPreferencesProvider.notifier);
            final surfaceOverride = prefs.surfaceOverrideFor(agent.id);
            final selectedModel = prefs.effectiveModelFor(agent);
            final permMode = prefs.permissionModeFor(agent.id, agent: agent);
            final availableModes = agent.permissionModes;
            final cmdPreview = agentCommandPreview(agent, permissionMode: permMode);
            final globalLabel = prefs.defaultSurface == 'cli'
                ? l10n.agentSettingsOpenModeCliTitle
                : l10n.agentSettingsOpenModeChatTitle;
            final dsh = DshColors.of(sheetContext);
            final theme = Theme.of(sheetContext);
            final canMutate = canEdit &&
                sheetRef.read(activeHostProvider) == ownerHost &&
                sheetRef.read(verifiedHostPreferenceIdentityProvider) == ownerIdentity;

            Future<void> runSheetSave(Future<void> Function() op) async {
              try {
                await op();
                if (sheetContext.mounted && sheetError != null) {
                  setSheetState(() => sheetError = null);
                }
              } catch (_) {
                if (sheetContext.mounted) {
                  setSheetState(() => sheetError = l10n.agentSettingsSaveFailed);
                }
              }
            }

            return SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.82),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SheetTitleBar(
                        '$label · ${l10n.agentSettingsCommandConfig}',
                        leading: AgentBrandMark(agentId: agent.id, size: 22),
                      ),
                      if (sheetError case final err?)
                        Padding(
                          key: AgentsSettingsPage.configSaveErrorKey,
                          padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 12),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                            decoration: ShapeDecoration(
                              color: dsh.dangerContainer.withValues(alpha: 0.55),
                              shape: Squircle.border(
                                AppShape.md,
                                side: BorderSide(color: dsh.danger.withValues(alpha: 0.4), width: 0.75),
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(AppIcons.error, size: 16, color: dsh.danger),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    err,
                                    style: theme.textTheme.bodySmall?.copyWith(color: dsh.onDangerContainer),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (cmdPreview != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 12),
                          child: Container(
                            padding: const EdgeInsets.all(12),
                            decoration: ShapeDecoration(
                              color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.55),
                              shape: Squircle.border(AppShape.md),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  l10n.agentSettingsCommandPreviewLabel,
                                  style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
                                ),
                                const SizedBox(height: 4),
                                SelectableText(
                                  cmdPreview,
                                  style: AppType.mono(size: 13, color: theme.colorScheme.onSurface),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  l10n.agentSettingsCommandHostManagedNote,
                                  style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.4),
                                ),
                              ],
                            ),
                          ),
                        ),
                      if (agent.chat && agent.cli)
                        SheetGroup(
                          title: l10n.agentSettingsPerAgentSurfaceLabel,
                          children: [
                            ListPageRow(
                              title: l10n.agentSettingsFollowGlobalDefault(globalLabel),
                              chevron: false,
                              trailing: surfaceOverride == null
                                  ? Icon(AppIcons.selected, size: 18, color: theme.colorScheme.primary)
                                  : null,
                              onTap: canMutate
                                  ? () => unawaited(runSheetSave(() => notifier.setAgentSurface(agent.id, null)))
                                  : null,
                            ),
                            ListPageRow(
                              icon: AppIcons.chat,
                              title: l10n.agentSettingsOpenModeChatTitle,
                              chevron: false,
                              trailing: surfaceOverride == 'chat'
                                  ? Icon(AppIcons.selected, size: 18, color: theme.colorScheme.primary)
                                  : null,
                              onTap: canMutate
                                  ? () => unawaited(runSheetSave(() => notifier.setAgentSurface(agent.id, 'chat')))
                                  : null,
                            ),
                            ListPageRow(
                              icon: AppIcons.terminal,
                              title: l10n.agentSettingsOpenModeCliTitle,
                              chevron: false,
                              trailing: surfaceOverride == 'cli'
                                  ? Icon(AppIcons.selected, size: 18, color: theme.colorScheme.primary)
                                  : null,
                              onTap: canMutate
                                  ? () => unawaited(runSheetSave(() => notifier.setAgentSurface(agent.id, 'cli')))
                                  : null,
                            ),
                          ],
                        ),
                      if (availableModes.isNotEmpty)
                        SheetGroup(
                          title: l10n.agentSettingsPerAgentCollabModeLabel,
                          children: [
                            for (final mode in availableModes)
                              ListPageRow(
                                key: ValueKey('agents-config-perm-${agent.id}-$mode'),
                                icon: mode == 'read-only' || mode == 'plan'
                                    ? AppIcons.lock
                                    : mode == 'workspace-write' || mode == 'acceptEdits'
                                    ? AppIcons.edit
                                    : AppIcons.permissions,
                                title: switch (mode) {
                                  'default' => l10n.commonDefault,
                                  'read-only' => l10n.agentSettingsPerAgentCollabReadOnly,
                                  'plan' => l10n.agentSettingsPermissionPlan,
                                  'workspace-write' => l10n.agentSettingsPerAgentCollabWrite,
                                  'acceptEdits' => l10n.agentSettingsPermissionAcceptEdits,
                                  _ => mode,
                                },
                                chevron: false,
                                trailing: permMode == mode
                                    ? Icon(AppIcons.selected, size: 18, color: theme.colorScheme.primary)
                                    : null,
                                onTap: canMutate
                                    ? () => unawaited(runSheetSave(() => notifier.setAgentPermissionMode(agent.id, mode)))
                                    : null,
                              ),
                          ],
                        ),
                      if (models.isNotEmpty)
                        SheetGroup(
                          title: l10n.agentProfileModelLabel,
                          children: [
                            for (final m in models)
                              ListPageRow(
                                icon: AppIcons.modelItem,
                                title: m,
                                subtitle: m == agent.model ? l10n.agentLaunchModelHostDefault : null,
                                chevron: false,
                                trailing: selectedModel == m
                                    ? Icon(AppIcons.selected, size: 18, color: theme.colorScheme.primary)
                                    : null,
                                onTap: canMutate ? () => unawaited(notifier.setAgentModel(agent.id, m)) : null,
                              ),
                          ],
                        ),
                      const SizedBox(height: 12),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  String _profileSubtitle(
    L10n l10n,
    AgentLaunchProfile profile,
    AgentProfileAvailability status, {
    required String hostName,
    required ModelCatalog? dshCatalog,
    required List<AgentPresetInfo> presets,
  }) {
    final agentLabel = agentDisplayName(profile.agent, l10n);
    if (profile.agent == 'dsh') {
      if (status == AgentProfileAvailability.modelMissing && profile.selection != null) {
        return l10n.agentSettingsModelMissingSubtitle(agentLabel, profile.selection!.model);
      }
      final parts = <String>[agentLabel];
      if (profile.selection case final selection?) {
        final name = modelShortName(selection, dshCatalog);
        parts.add(selection.reasoningEffort == null ? name : '$name · ${effortLabel(selection.reasoningEffort!)}');
      }
      if (profile.preset case final presetId?) {
        final preset = presets.where((p) => p.id == presetId).firstOrNull;
        parts.add(preset != null ? agentPresetName(preset) : presetId);
      }
      return parts.join(' · ');
    }
    return switch (status) {
      AgentProfileAvailability.ready =>
        profile.model == null ? agentLabel : '$agentLabel · ${profile.model}',
      AgentProfileAvailability.checking => l10n.agentSettingsCatalogChecking,
      AgentProfileAvailability.catalogError => l10n.agentSettingsCatalogFailed,
      AgentProfileAvailability.cliPending => l10n.agentSettingsPendingProfileSubtitle(agentLabel, hostName),
      AgentProfileAvailability.agentDisabled => l10n.agentSettingsDisabledProfileSubtitle(agentLabel, hostName),
      AgentProfileAvailability.modelMissing => l10n.agentSettingsModelMissingSubtitle(agentLabel, profile.model ?? ''),
      AgentProfileAvailability.presetMissing => agentLabel,
    };
  }

  (String label, bool risky) _resolvePermissionSummary(L10n l10n) {
    final local = ref.watch(activeHostProvider).isLocal;
    final auto = ref.watch(settingsProvider.select((s) => s.autoApproveCommands));
    final safe = ref.watch(localRuntimeProvider.select((s) => s.status.inSafeMode));
    if (local && auto && !safe) {
      return (permissionName('danger-full-access'), true);
    }
    if (ref.watch(activeConnectionProvider).value == null) {
      return (l10n.commonNotSet, false);
    }
    final state = ref.watch(permissionStateProvider(null)).value;
    final value = state?.hostDefault;
    if (state == null || value == null || state.invalidDefault) {
      return (l10n.commonDefault, false);
    }
    final name = state.options.where((o) => o.value == value).firstOrNull?.name;
    return (permissionName(value, name), value == 'danger-full-access' || value == 'auto');
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final surfaces = DshSurfaces.of(context);

    final currentHost = ref.watch(activeHostProvider);
    final currentIdentity = ref.watch(verifiedHostPreferenceIdentityProvider);
    final hostName = activeHostDisplayName(context, ref);
    final canEdit = currentIdentity != null;
    final profilesAsync = ref.watch(agentLaunchProfilesProvider);
    final profiles = profilesAsync.value ?? const <AgentLaunchProfile>[];
    final catalogAsync = ref.watch(agentConversationCatalogProvider);
    final catalog = catalogAsync.isLoading || catalogAsync.hasError ? null : catalogAsync.value;
    final dshCatalog = ref.watch(currentModelCatalogProvider);
    final presetsAsync = ref.watch(agentPresetsProvider);
    final presets = newChatPresets(presetsAsync.value);
    final uiPrefs = ref.watch(agentUiPreferencesProvider);

    final dshAgent = resolveHostCatalogAgent(catalog, 'dsh') ?? const AgentConversationAgent(id: 'dsh');
    final seenExternal = <String>{'dsh'};
    final detectedExternal = <AgentConversationAgent>[
      if (catalog != null)
        for (final agent in catalog)
          if (agent.installed && (agent.chat || agent.cli) && seenExternal.add(agent.id)) agent,
    ];
    final allInstalled = <AgentConversationAgent>[dshAgent, ...detectedExternal];
    final defaultAgentId = uiPrefs.effectiveDefaultAgentId(allInstalled);

    final missingClis = missingVendorCliIds(catalogAsync);
    final unverifiedClis = unverifiedVendorCliIds(catalogAsync);
    final isLegacyHost = !catalogAsync.isLoading && !catalogAsync.hasError && catalog == null;

    final dshDefaultModel = dshCatalog?.defaultSelection;
    final dshModelShort = dshDefaultModel == null ? null : modelShortName(dshDefaultModel, dshCatalog);
    final (permLabel, permRisky) = _resolvePermissionSummary(l10n);

    final failedLaunch = _failedLaunch != null &&
            _failedLaunch!.host == currentHost &&
            _failedLaunch!.identity == currentIdentity
        ? _failedLaunch!.profile
        : null;

    void refreshCatalog() {
      ref.invalidate(agentConversationCatalogProvider);
      ref.invalidate(agentLaunchProfilesProvider);
      ref.invalidate(agentUiPreferencesProvider);
    }

    return AppPage.list(
      key: AgentsSettingsPage.pageKey,
      title: l10n.agentSettingsTitle,
      subtitle: Text('${l10n.agentSettingsHeaderSubtitle} · ${l10n.agentSettingsHostScopeNote(hostName)}'),
      actions: [
        GlassIconButton(
          key: AgentsSettingsPage.recheckButtonKey,
          icon: AppIcons.refresh,
          tooltip: l10n.agentSettingsRecheck,
          onPressed: catalogAsync.isLoading ? null : refreshCatalog,
        ),
        GlassIconButton(
          key: AgentsSettingsPage.addButtonKey,
          icon: AppIcons.add,
          tooltip: l10n.agentSettingsAddCustom,
          onPressed: canEdit ? () => unawaited(_openForm()) : null,
        ),
      ],
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
        if (failedLaunch case final failed?)
          SettingsSection(
            children: [
              ListPageRow(
                key: AgentsSettingsPage.launchErrorKey,
                icon: AppIcons.warning,
                iconColor: dsh.warning,
                title: l10n.agentLaunchProfileUnavailableNotice(failed.name),
                titleMaxLines: 3,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SheetIconButton(
                      icon: AppIcons.refresh,
                      tooltip: l10n.agentSettingsRecheck,
                      onPressed: () {
                        setState(() => _failedLaunch = null);
                        ref.invalidate(agentConversationCatalogProvider);
                      },
                    ),
                    SheetIconButton(
                      icon: AppIcons.close,
                      tooltip: l10n.commonClose,
                      onPressed: () => setState(() => _failedLaunch = null),
                    ),
                  ],
                ),
                onTap: () {
                  if (ref.read(activeHostProvider) != currentHost ||
                      ref.read(verifiedHostPreferenceIdentityProvider) != currentIdentity) {
                    return;
                  }
                  unawaited(
                    failed.agent == 'dsh'
                        ? _openForm(existing: failed)
                        : showAgentCliSetupSheet(
                            context,
                            agentId: failed.agent,
                            profile: failed,
                            workspace: _explicitWorkspace,
                            onLaunched: _returnToChat,
                          ),
                  );
                },
              ),
            ],
          ),

        // ── Orca Section 1: How agents open (Chat vs Terminal preview cards) ──
        _OrcaSectionBlock(
          title: l10n.agentSettingsOpenModeSection,
          subtitle: l10n.agentSettingsOpenModeHint,
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: ShapeDecoration(
              color: surfaces.card.fill,
              shape: AppShape.outlined(theme.colorScheme.outlineVariant, width: 0.75),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: _OpenModePreviewCard(
                        key: AgentsSettingsPage.openModeChatCardKey,
                        selected: uiPrefs.defaultSurface == 'chat',
                        isTerminal: false,
                        title: l10n.agentSettingsOpenModeChatTitle,
                        description: l10n.agentSettingsOpenModeChatBody,
                        onTap: () => unawaited(
                          _runVendorPrefUpdate(
                            () => ref.read(agentUiPreferencesProvider.notifier).setDefaultSurface('chat'),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _OpenModePreviewCard(
                        key: AgentsSettingsPage.openModeCliCardKey,
                        selected: uiPrefs.defaultSurface == 'cli',
                        isTerminal: true,
                        title: l10n.agentSettingsOpenModeCliTitle,
                        description: l10n.agentSettingsOpenModeCliBody,
                        onTap: () => unawaited(
                          _runVendorPrefUpdate(
                            () => ref.read(agentUiPreferencesProvider.notifier).setDefaultSurface('cli'),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton.icon(
                    key: AgentsSettingsPage.openModePerAgentKey,
                    onPressed: _scrollToInstalled,
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    ),
                    iconAlignment: IconAlignment.end,
                    icon: const Icon(AppIcons.disclosure, size: 15),
                    label: Text(l10n.agentSettingsOpenModePerAgent),
                  ),
                ),
              ],
            ),
          ),
        ),

        // ── Orca Section 2: New agents -> Permissions ─────────────────────────
        _OrcaSectionBlock(
          title: l10n.agentSettingsNewAgentsSection,
          subtitle: l10n.agentSettingsNewAgentsHint,
          child: Container(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
            decoration: ShapeDecoration(
              color: surfaces.card.fill,
              shape: AppShape.outlined(theme.colorScheme.outlineVariant, width: 0.75),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      l10n.agentSettingsPermissionLabel,
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    InkWell(
                      key: AgentsSettingsPage.newAgentsPermissionKey,
                      onTap: _savingPermission ? null : () => unawaited(_pickDefaultPermission()),
                      borderRadius: BorderRadius.circular(AppShape.md),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                        decoration: ShapeDecoration(
                          color: permRisky
                              ? dsh.warningContainer.withValues(alpha: 0.45)
                              : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.65),
                          shape: Squircle.border(
                            AppShape.md,
                            side: BorderSide(
                              color: permRisky ? dsh.warning.withValues(alpha: 0.5) : theme.colorScheme.outlineVariant,
                              width: 0.75,
                            ),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              permRisky ? AppIcons.securityWarning : AppIcons.permissions,
                              size: 16,
                              color: permRisky ? dsh.warning : theme.colorScheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              permLabel,
                              style: theme.textTheme.labelLarge?.copyWith(
                                color: permRisky ? dsh.warning : theme.colorScheme.onSurface,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Icon(AppIcons.expand, size: 15, color: dsh.textTertiary),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  l10n.agentSettingsPermissionHint,
                  style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
                ),
              ],
            ),
          ),
        ),

        // ── Orca Section 3: Installed (N detected + Refresh) ──────────────────
        Padding(
          key: _installedSectionKey,
          padding: const EdgeInsets.fromLTRB(20, 8, 16, 8),
          child: Row(
            children: [
              Text(
                l10n.agentSettingsInstalledSection,
                style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 8),
              StatusChip(
                key: AgentsSettingsPage.installedCountBadgeKey,
                tone: StatusTone.idle,
                label: l10n.agentSettingsDetectedBadge(allInstalled.length),
              ),
              const Spacer(),
              TextButton.icon(
                key: AgentsSettingsPage.installedRefreshKey,
                onPressed: catalogAsync.isLoading ? null : refreshCatalog,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                ),
                icon: const Icon(AppIcons.refresh, size: 15),
                label: Text(l10n.agentSettingsRecheck),
              ),
            ],
          ),
        ),
        SettingsSection(
          children: [
            if (catalogAsync.isLoading)
              ListPageRow(
                icon: AppIcons.loading,
                title: l10n.agentSettingsCatalogChecking,
              )
            else if (catalogAsync.hasError)
              ListPageRow(
                icon: AppIcons.offline,
                iconColor: dsh.warning,
                title: l10n.agentSettingsCatalogFailed,
                meta: l10n.commonRetry,
                chevron: false,
                onTap: () => ref.invalidate(agentConversationCatalogProvider),
              ),
            for (final agent in allInstalled)
              _InstalledVendorRow(
                key: AgentsSettingsPage.availableAgentRowKey(agent.id),
                agent: agent,
                isDsh: agent.id == 'dsh',
                isDefault: agent.id == defaultAgentId,
                enabled: uiPrefs.isEnabled(agent.id, agent: agent),
                effectiveSurface: uiPrefs.effectiveSurfaceFor(agent),
                commandPreview: agentCommandPreview(
                  agent,
                  permissionMode: uiPrefs.permissionModeFor(agent.id, agent: agent),
                ),
                fallbackSubtitle: agent.id == 'dsh'
                    ? (dshModelShort != null
                        ? l10n.agentSettingsDshModelSummary(dshModelShort)
                        : l10n.agentSettingsDshSubtitle)
                    : (uiPrefs.effectiveModelFor(agent) ?? l10n.agentSettingsDetectedReady(hostName)),
                canEdit: canEdit,
                onSurfaceChanged: agent.id != 'dsh' && agent.chat && agent.cli
                    ? (next) => unawaited(
                        _runVendorPrefUpdate(
                          () => ref.read(agentUiPreferencesProvider.notifier).setAgentSurface(agent.id, next),
                        ),
                      )
                    : null,
                onEnabledChanged: agent.id == 'dsh'
                    ? null
                    : (next) => unawaited(
                        _runVendorPrefUpdate(
                          () => ref.read(agentUiPreferencesProvider.notifier).setAgentEnabled(agent.id, next),
                        ),
                      ),
                onOpenActions: () => unawaited(
                  _openAvailableAgentActions(
                    agent,
                    canEdit: canEdit,
                    isDefault: agent.id == defaultAgentId,
                    enabled: uiPrefs.isEnabled(agent.id, agent: agent),
                    ownerHost: currentHost,
                    ownerIdentity: currentIdentity,
                  ),
                ),
              ),
            if (isLegacyHost)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: Text(
                  l10n.agentSettingsLegacyHostNote,
                  style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
                ),
              ),
          ],
        ),

        // ── Custom agents (host-scoped launch profiles) ───────────────────────
        SettingsSection(
          title: l10n.agentSettingsCustomSection,
          children: [
            if (!canEdit)
              ListPageRow(
                icon: AppIcons.info,
                title: l10n.agentSettingsHostIdentityRequired,
                titleMaxLines: 3,
              ),
            if (profilesAsync.hasError)
              ListPageRow(
                icon: AppIcons.error,
                iconColor: dsh.danger,
                title: l10n.agentSettingsProfilesReadFailed,
                meta: l10n.commonRetry,
                chevron: false,
                onTap: () => ref.invalidate(agentLaunchProfilesProvider),
              )
            else if (profiles.isEmpty && !profilesAsync.isLoading)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Text(
                  l10n.agentSettingsEmptyCustomHint,
                  style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
                ),
              )
            else
              for (final profile in profiles)
                Builder(
                  builder: (context) {
                    final status = evaluateProfileAvailability(
                      profile,
                      catalogAsync: catalogAsync,
                      dshCatalog: dshCatalog,
                      presetsAsync: presetsAsync,
                      uiPrefs: uiPrefs,
                    );
                    final ready = status == AgentProfileAvailability.ready;
                    final checking = status == AgentProfileAvailability.checking;
                    final catalogError = status == AgentProfileAvailability.catalogError;
                    final agentDisabled = status == AgentProfileAvailability.agentDisabled;
                    final modelOrPresetMissing = status == AgentProfileAvailability.modelMissing ||
                        status == AgentProfileAvailability.presetMissing;
                    return ListPageRow(
                      key: AgentsSettingsPage.profileRowKey(profile.id),
                      leading: AgentBrandMark(agentId: profile.agent, size: 24),
                      title: profile.name,
                      titleMaxLines: 2,
                      badge: ready || checking
                          ? null
                          : StatusChip(
                              tone: catalogError
                                  ? StatusTone.error
                                  : agentDisabled
                                  ? StatusTone.idle
                                  : StatusTone.warn,
                              label: catalogError
                                  ? l10n.commonRetry
                                  : agentDisabled
                                  ? l10n.agentSettingsDisabledBadge
                                  : l10n.agentSettingsPendingBadge,
                            ),
                      subtitle: _profileSubtitle(
                        l10n,
                        profile,
                        status,
                        hostName: hostName,
                        dshCatalog: dshCatalog,
                        presets: presets,
                      ),
                      subtitleColor: ready || checking || agentDisabled ? null : (catalogError ? dsh.danger : dsh.warning),
                      subtitleMaxLines: 2,
                      chevron: false,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SheetIconButton(
                            key: AgentsSettingsPage.profileLaunchButtonKey(profile.id),
                            icon: ready
                                ? AppIcons.play
                                : catalogError
                                ? AppIcons.refresh
                                : modelOrPresetMissing
                                ? AppIcons.edit
                                : AppIcons.configure,
                            tooltip: ready
                                ? l10n.commonNewChat
                                : catalogError
                                ? l10n.agentSettingsRecheck
                                : modelOrPresetMissing
                                ? l10n.agentSetupEditPending(profile.name)
                                : l10n.agentSettingsSetupBadge,
                            onPressed: checking
                                ? null
                                : ready
                                ? () => _launchProfile(
                                    profile,
                                    ownerHost: currentHost,
                                    ownerIdentity: currentIdentity,
                                  )
                                : catalogError
                                ? () => ref.invalidate(agentConversationCatalogProvider)
                                : modelOrPresetMissing
                                ? (canEdit ? () => unawaited(_openForm(existing: profile)) : null)
                                : () => unawaited(
                                    showAgentCliSetupSheet(
                                      context,
                                      agentId: profile.agent,
                                      profile: profile,
                                      workspace: _explicitWorkspace,
                                      initialDraft: _scopedInitialDraft,
                                      showManageAgents: agentDisabled,
                                      onLaunched: _returnToChat,
                                    ),
                                  ),
                          ),
                          if (canEdit)
                            SheetIconButton(
                              key: AgentsSettingsPage.profileDeleteButtonKey(profile.id),
                              icon: AppIcons.delete,
                              tooltip: l10n.commonDelete,
                              onPressed: () => unawaited(
                                _confirmDeleteProfile(
                                  profile,
                                  hostName,
                                  ownerHost: currentHost,
                                  ownerIdentity: currentIdentity,
                                ),
                              ),
                            ),
                        ],
                      ),
                      onTap: canEdit ? () => unawaited(_openForm(existing: profile)) : null,
                    );
                  },
                ),
            ListPageRow(
              key: AgentsSettingsPage.addRowKey,
              spot: Spots.addAgentProfile,
              icon: AppIcons.add,
              onTap: canEdit ? () => unawaited(_openForm()) : null,
            ),
          ],
        ),

        // ── Needs CLI setup / unverified CLIs ─────────────────────────────────
        if (missingClis.isNotEmpty)
          SettingsSection(
            title: l10n.agentSettingsUnavailableSection,
            children: [
              for (final cliId in missingClis)
                ListPageRow(
                  key: AgentsSettingsPage.unavailableAgentRowKey(cliId),
                  leading: AgentBrandMark(agentId: cliId, size: 24),
                  title: agentDisplayName(cliId, l10n),
                  subtitle: l10n.agentSettingsNotDetectedSubtitle(hostName),
                  subtitleMaxLines: 2,
                  trailing: StatusChip(tone: StatusTone.idle, label: l10n.agentSettingsSetupBadge),
                  onTap: () => unawaited(
                    showAgentCliSetupSheet(
                      context,
                      agentId: cliId,
                      workspace: _explicitWorkspace,
                      onLaunched: _returnToChat,
                    ),
                  ),
                ),
            ],
          )
        else if (unverifiedClis.isNotEmpty)
          SettingsSection(
            title: l10n.agentSettingsTitle,
            children: [
              for (final cliId in unverifiedClis)
                ListPageRow(
                  key: AgentsSettingsPage.unavailableAgentRowKey(cliId),
                  leading: AgentBrandMark(agentId: cliId, size: 24),
                  title: agentDisplayName(cliId, l10n),
                  titleMaxLines: 2,
                  onTap: () => unawaited(
                    showAgentCliSetupSheet(
                      context,
                      agentId: cliId,
                      workspace: _explicitWorkspace,
                      onLaunched: _returnToChat,
                    ),
                  ),
                ),
            ],
          ),

        // ── Related: Models, Presets, Cleanup, GitHub, Remote ─────────────────
        SettingsSection(
          title: l10n.agentSettingsRelatedSection,
          children: [
            ListPageRow(
              key: AgentsSettingsPage.workspaceCleanupEntryKey,
              icon: AppIcons.clearAll,
              title: l10n.workspaceCleanupTitle,
              subtitle: l10n.workspaceCleanupSubtitle,
              subtitleMaxLines: 2,
              onTap: () => unawaited(
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => WorkspaceCleanupPage(leadId: ref.read(visibleNativeSessionProvider)),
                  ),
                ),
              ),
            ),
            ListPageRow(
              key: AgentsSettingsPage.githubWorkEntryKey,
              icon: AppIcons.fork,
              title: l10n.githubWorkTitle,
              subtitle: l10n.githubWorkSubtitle,
              subtitleMaxLines: 2,
              onTap: () => unawaited(
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => GitHubWorkPage(
                      initialWorkspace: _explicitWorkspace,
                      leadSessionId: ref.read(visibleNativeSessionProvider),
                    ),
                  ),
                ),
              ),
            ),
            ListPageRow(
              icon: AppIcons.providers,
              title: l10n.agentSettingsManageModels,
              subtitle: l10n.agentSettingsManageModelsHint,
              onTap: () => unawaited(
                Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const ProvidersPage())),
              ),
            ),
            ListPageRow(
              icon: AppIcons.configure,
              title: l10n.agentSettingsManagePresets,
              onTap: () => unawaited(
                Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const AgentPresetsPage())),
              ),
            ),
            ListPageRow(
              icon: AppIcons.remoteHosts,
              title: l10n.agentSettingsConnectRemote,
              subtitle: l10n.agentSettingsConnectRemoteHint,
              onTap: () => unawaited(
                Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const RemoteScreen())),
              ),
            ),
          ],
        ),
          ],
        ),
      ],
    );
  }
}

// ── Orca-inspired layout widgets ─────────────────────────────────────────────

class _OrcaSectionBlock extends StatelessWidget {
  const _OrcaSectionBlock({
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text(subtitle, style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary)),
              ],
            ),
          ),
          child,
        ],
      ),
    );
  }
}

class _OpenModePreviewCard extends StatelessWidget {
  const _OpenModePreviewCard({
    super.key,
    required this.selected,
    required this.isTerminal,
    required this.title,
    required this.description,
    required this.onTap,
  });

  final bool selected;
  final bool isTerminal;
  final String title;
  final String description;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final borderColor = selected ? scheme.onSurface : scheme.outlineVariant;
    final cardBg = dark
        ? scheme.surfaceContainerHighest.withValues(alpha: selected ? 0.55 : 0.28)
        : scheme.surfaceContainerHighest.withValues(alpha: selected ? 0.65 : 0.35);

    return Semantics(
      button: true,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          customBorder: Squircle.border(AppShape.lg),
          child: AnimatedContainer(
            duration: AppMotion.of(context, AppMotion.quick),
            padding: const EdgeInsets.all(10),
            decoration: ShapeDecoration(
              color: cardBg,
              shape: Squircle.border(
                AppShape.lg,
                side: BorderSide(color: borderColor, width: selected ? 1.5 : 0.75),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _MiniSurfacePreview(isTerminal: isTerminal),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Icon(
                      selected ? AppIcons.radioOn : AppIcons.radioOff,
                      size: 18,
                      color: selected ? scheme.onSurface : dsh.textTertiary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  description,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.35),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MiniSurfacePreview extends StatelessWidget {
  const _MiniSurfacePreview({required this.isTerminal});

  final bool isTerminal;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final terminalPalette = ProviderVisualSpec.of('dsh', theme.brightness).terminalPalette;
    final frameBg = isTerminal ? terminalPalette.background : scheme.surface;
    final lineMuted = isTerminal
        ? terminalPalette.muted.withValues(alpha: 0.55)
        : scheme.onSurfaceVariant.withValues(alpha: 0.35);
    final accent = isTerminal ? terminalPalette.ansi[2] : scheme.primary;

    return Container(
      key: ValueKey<String>(isTerminal ? 'agents-preview-terminal' : 'agents-preview-chat'),
      height: 78,
      padding: const EdgeInsets.all(8),
      decoration: ShapeDecoration(
        color: frameBg,
        shape: Squircle.border(
          AppShape.md,
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.5), width: 0.5),
        ),
      ),
      child: isTerminal
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Container(width: 6, height: 6, decoration: BoxDecoration(color: accent, shape: BoxShape.circle)),
                    const SizedBox(width: 5),
                    Container(width: 34, height: 4, decoration: BoxDecoration(color: lineMuted, borderRadius: BorderRadius.circular(2))),
                  ],
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(width: 64, height: 4, decoration: BoxDecoration(color: accent.withValues(alpha: 0.8), borderRadius: BorderRadius.circular(2))),
                    const SizedBox(height: 5),
                    Container(width: 82, height: 3.5, decoration: BoxDecoration(color: lineMuted, borderRadius: BorderRadius.circular(2))),
                    const SizedBox(height: 4),
                    Container(width: 52, height: 3.5, decoration: BoxDecoration(color: lineMuted, borderRadius: BorderRadius.circular(2))),
                  ],
                ),
                Row(
                  children: [
                    Text('>', style: AppType.mono(size: 10, color: accent)),
                    const SizedBox(width: 4),
                    Container(width: 5, height: 9, color: terminalPalette.cursor),
                  ],
                ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Container(
                    width: 46,
                    height: 11,
                    decoration: BoxDecoration(
                      color: scheme.primary.withValues(alpha: 0.22),
                      borderRadius: BorderRadius.circular(6),
                    ),
                  ),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(width: 78, height: 4, decoration: BoxDecoration(color: lineMuted, borderRadius: BorderRadius.circular(2))),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Container(width: 24, height: 12, decoration: BoxDecoration(color: accent.withValues(alpha: 0.25), borderRadius: BorderRadius.circular(4))),
                        const SizedBox(width: 4),
                        Container(width: 24, height: 12, decoration: BoxDecoration(color: accent.withValues(alpha: 0.25), borderRadius: BorderRadius.circular(4))),
                        const SizedBox(width: 4),
                        Container(width: 20, height: 12, decoration: BoxDecoration(color: accent.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(4))),
                      ],
                    ),
                  ],
                ),
                Container(
                  height: 13,
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(alpha: 0.65),
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: Row(
                    children: [
                      Container(width: 36, height: 3.5, decoration: BoxDecoration(color: lineMuted, borderRadius: BorderRadius.circular(2))),
                      const Spacer(),
                      Container(width: 7, height: 7, decoration: BoxDecoration(color: accent, shape: BoxShape.circle)),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

class _InstalledVendorRow extends StatelessWidget {
  const _InstalledVendorRow({
    super.key,
    required this.agent,
    required this.isDsh,
    required this.isDefault,
    required this.enabled,
    required this.effectiveSurface,
    required this.commandPreview,
    required this.fallbackSubtitle,
    required this.canEdit,
    required this.onSurfaceChanged,
    required this.onEnabledChanged,
    required this.onOpenActions,
  });

  final AgentConversationAgent agent;
  final bool isDsh;
  final bool isDefault;
  final bool enabled;
  final String effectiveSurface;
  final String? commandPreview;
  final String fallbackSubtitle;
  final bool canEdit;
  final ValueChanged<String>? onSurfaceChanged;
  final ValueChanged<bool>? onEnabledChanged;
  final VoidCallback onOpenActions;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final label = agentDisplayName(agent.id, l10n);
    final hasPreview = commandPreview != null && commandPreview!.isNotEmpty;

    return InkWell(
      onTap: onOpenActions,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(ListPageRow.horizontal, 12, 10, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Opacity(
                    opacity: enabled ? 1.0 : 0.45,
                    child: AgentBrandMark(agentId: agent.id, size: 26),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            label,
                            style: theme.textTheme.bodyLarge?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: enabled ? theme.colorScheme.onSurface : dsh.textTertiary,
                            ),
                          ),
                          if (isDefault)
                            StatusChip(
                              key: AgentsSettingsPage.agentDefaultBadgeKey(agent.id),
                              tone: StatusTone.idle,
                              label: l10n.agentSettingsDefaultBadge,
                            ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        enabled
                            ? (hasPreview ? commandPreview! : fallbackSubtitle)
                            : l10n.agentSettingsDisabledStatus,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: enabled && hasPreview
                            ? AppType.monoLabel(color: dsh.textTertiary)
                            : theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: AgentsSettingsPage.agentOverflowKey(agent.id),
                  onPressed: onOpenActions,
                  tooltip: l10n.agentSettingsMoreActions,
                  constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
                  icon: Icon(AppIcons.more, size: 20, color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.only(left: 38),
              child: Row(
                children: [
                  if (onSurfaceChanged != null)
                    SegmentedPill<String>(
                      key: AgentsSettingsPage.agentSurfaceToggleKey(agent.id),
                      expand: false,
                      height: 30,
                      segments: [
                        PillSegment('chat', l10n.agentSettingsOpenModeChatTitle),
                        PillSegment('cli', l10n.agentLaunchSurfaceCli),
                      ],
                      selected: effectiveSurface,
                      onChanged: enabled ? onSurfaceChanged! : (_) {},
                    )
                  else
                    StatusChip(
                      tone: StatusTone.idle,
                      label: agent.cli ? l10n.agentLaunchCliOnly : l10n.agentLaunchChatOnly,
                    ),
                  const Spacer(),
                  if (isDsh)
                    StatusChip(
                      tone: StatusTone.ok,
                      label: l10n.agentSettingsBuiltInBadge,
                    )
                  else if (onEnabledChanged != null)
                    Semantics(
                      label: l10n.agentSettingsEnableToggleSemantics(label),
                      child: Switch.adaptive(
                        key: AgentsSettingsPage.agentEnableSwitchKey(agent.id),
                        value: enabled,
                        onChanged: onEnabledChanged,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
