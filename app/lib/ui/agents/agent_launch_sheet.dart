// Choose a native chat, an external CLI or a saved profile for a new conversation.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_conversations_state.dart';
import '../../state/agent_launch_profiles.dart';
import '../../state/agent_profile_launch.dart';
import '../../state/features_state.dart' show agentPresetsProvider;
import '../../state/hosts_state.dart';
import '../../state/models_state.dart';
import '../../state/read_list_identity.dart' show ReadListIdentity, verifiedHostPreferenceIdentityProvider;
import '../../state/sessions_state.dart';
import '../../state/workspaces_state.dart';
import '../chat/empty_actions.dart';
import '../chat/model_sheet.dart' show effortLabel, modelShortName, showModelSheet;
import '../chat/new_chat_options.dart' show newChatPresets;
import '../common/app_sheet.dart';
import '../common/empty_view.dart';
import '../common/list_page_row.dart';
import '../common/pressable.dart';
import '../common/segmented_pill.dart';
import '../common/sheet_title_bar.dart';
import '../common/status_chip.dart';
import '../features/feature_format.dart' show agentPresetName;
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_brand_mark.dart';
import 'agent_cli_setup_sheet.dart';
import 'agent_profile_form_page.dart';
import 'agent_ui_preferences.dart';
import 'agents_settings_page.dart';
import 'provider_theme.dart';

export '../../state/agent_profile_launch.dart'
    show DshDraftModelsController, dshDraftModelsProvider, readLaunchWorkspace, realModelsForAgent, resolveLaunchSurface;

/// Whether [id] identifies the native DSH agent.
bool isDshAgentId(String id) => id.trim().toLowerCase() == 'dsh';

/// Whether [tab] belongs to an external agent (rendered by
/// `AgentConversationView` rather than native `ChatScreen`).
bool isExternalAgentTab(AgentConversationTab? tab) => tab != null && !isDshAgentId(tab.agent);

/// Returns the active DSH draft tab (not yet bound to a host session), or null.
AgentConversationTab? activeNativeDraftTab(AgentWorkbenchState state) {
  final tab = state.activeTab;
  if (tab != null && isDshAgentId(tab.agent) && tab.dshSessionId == null && tab.conversation == null) {
    return tab;
  }
  return null;
}

/// Draft storage key for native [ChatScreen]: existing session id, unique key
/// for an active DSH draft tab (`new:<tabKey>`), else legacy `new`.
String nativeDraftKeyFor({required String? sessionId, required String? draftTabKey}) =>
    sessionId ?? (draftTabKey == null ? 'new' : 'new:$draftTabKey');

/// Resolves a model id string from a DSH draft tab against [catalog], if known.
ModelSelection? dshModelSelectionForId(ModelCatalog? catalog, String? modelId) {
  final target = modelId?.trim();
  if (catalog == null || target == null || target.isEmpty) return null;
  for (final group in catalog.groups) {
    for (final model in group.models) {
      if (model.id == target) {
        return ModelSelection(
          provider: model.provider,
          model: model.id,
          reasoningEffort: startingEffort(model),
        );
      }
    }
  }
  return null;
}

/// Effective pending [ModelSelection] for the current native new-chat surface:
/// isolated per [draftTabKey] when a DSH draft tab is active, else global
/// [pendingModelProvider] for legacy/bare new chat.
ModelSelection? watchNativeDraftModel(
  WidgetRef ref, {
  required String? draftTabKey,
  required String? tabModelId,
}) {
  if (draftTabKey == null) return ref.watch(pendingModelProvider);
  final explicit = ref.watch(dshDraftModelsProvider.select((m) => m[draftTabKey]));
  if (explicit != null) return explicit;
  return dshModelSelectionForId(ref.watch(currentModelCatalogProvider), tabModelId);
}

ModelSelection? readNativeDraftModel(
  WidgetRef ref, {
  required String? draftTabKey,
  required String? tabModelId,
}) {
  if (draftTabKey == null) return ref.read(pendingModelProvider);
  final explicit = ref.read(dshDraftModelsProvider)[draftTabKey];
  if (explicit != null) return explicit;
  return dshModelSelectionForId(ref.read(currentModelCatalogProvider), tabModelId);
}

/// Whether [catalog] comes from a host that offers at least one installed
/// external agent. `null` means a legacy host without agent-conversation support.
bool hasExternalAgents(List<AgentConversationAgent>? catalog) =>
    catalog != null && catalog.any((agent) => !isDshAgentId(agent.id) && agent.installed && (agent.chat || agent.cli));

/// Whether the host-offered [agents] expose a real Chat vs CLI choice.
bool hasLaunchSurfaceChoice(List<AgentConversationAgent> agents) =>
    agents.any((agent) => agent.chat) && agents.any((agent) => agent.cli);

/// Workspace display title for the new-conversation launch sheet subtitle.
String? watchLaunchWorkspaceTitle(
  BuildContext context,
  WidgetRef ref, {
  Workspace? workspace,
}) {
  final effective = workspace ?? ref.watch(selectedWorkspaceProvider) ?? ref.watch(recentWorkspaceForNewChatProvider);
  if (effective != null) return workspaceTitle(effective);
  if (ref.watch(newChatInHostDefaultProvider)) return context.l10n.agentLaunchWorkspaceDefault;
  return null;
}

/// Single entry point for "New conversation" buttons, header `+`, `/new`, and
/// system shortcuts.
///
/// Presents [AgentLaunchSheet] immediately without gating on the host catalog
/// so loading, error, legacy fallback, and DSH-only states remain visible.
Future<void> openNewConversationEntry(
  BuildContext context,
  WidgetRef ref, {
  VoidCallback? onBeforeOpen,
}) async {
  if (!context.mounted) return;
  final sheet = showAgentLaunchSheet(context);
  onBeforeOpen?.call();
  await sheet;
}

/// Returns the selected agent ID, or null if the sheet was dismissed.
Future<String?> showAgentLaunchSheet(
  BuildContext context, {
  Workspace? workspace,
  String? initialDraft,
}) => showAppSheet<String>(
  context,
  isScrollControlled: true,
  builder: (_) => AgentLaunchSheet(workspace: workspace, initialDraft: initialDraft),
);

/// Mobile new-conversation launch sheet: workspace subtitle, compact Chat/CLI
/// switch, base host agents, host-scoped custom agent profiles, discoverable
/// unavailable CLIs with setup links, and direct "Manage or add agents" entry.
class AgentLaunchSheet extends ConsumerStatefulWidget {
  const AgentLaunchSheet({super.key, this.workspace, this.initialDraft});

  final Workspace? workspace;
  final String? initialDraft;

  static const sheetKey = ValueKey<String>('agent-launch-sheet');
  static const surfacePickerKey = ValueKey<String>('agent-launch-surface');
  static const fallbackNativeButtonKey = ValueKey<String>('agent-launch-native-fallback');
  static const workspaceSubtitleKey = ValueKey<String>('agent-launch-workspace');
  static const manageAgentsHeaderButtonKey = ValueKey<String>('agent-launch-manage-agents-header');
  static const launchErrorKey = ValueKey<String>('agent-launch-error');

  /// The agent's row; tapping it starts the agent.
  static Key agentTileKey(String agentId) => ValueKey<String>('agent-launch-agent-$agentId');

  /// A saved custom [AgentLaunchProfile] row.
  static Key profileTileKey(String profileId) => ValueKey<String>('agent-launch-profile-$profileId');

  /// A discoverable vendor CLI row that needs CLI setup on the active host.
  static Key unavailableAgentTileKey(String agentId) => ValueKey<String>('agent-launch-unavailable-$agentId');

  /// The row's separate model key, present only with more than one model.
  static Key agentModelButtonKey(String agentId) => ValueKey<String>('agent-launch-model-button-$agentId');
  static Key modelOptionKey(String agentId, String model) => ValueKey<String>('agent-launch-model-$agentId-$model');

  @override
  ConsumerState<AgentLaunchSheet> createState() => _AgentLaunchSheetState();
}

class _AgentLaunchSheetState extends ConsumerState<AgentLaunchSheet> {
  String _surface = 'chat';
  bool _surfacePickedByUser = false;
  final Map<String, String> _selectedModels = <String, String>{};
  ModelSelection? _selectedDshModel;
  ({AgentLaunchProfile profile, HostRef host, ReadListIdentity? identity})? _failedLaunch;
  late final HostRef _ownerHost;
  late final ReadListIdentity? _ownerIdentity;
  bool _hostRetired = false;

  @override
  void initState() {
    super.initState();
    _ownerHost = ref.read(activeHostProvider);
    _ownerIdentity = ref.read(verifiedHostPreferenceIdentityProvider);
    _surface = ref.read(agentUiPreferencesProvider).defaultSurface;
    ref.listenManual(activeHostProvider, (prev, next) {
      if (prev != next && mounted) {
        setState(() {
          if (next != _ownerHost) _hostRetired = true;
          _surfacePickedByUser = false;
          _surface = ref.read(agentUiPreferencesProvider).defaultSurface;
          _selectedModels.clear();
          _selectedDshModel = null;
          _failedLaunch = null;
        });
      }
    });
    ref.listenManual(agentUiPreferencesProvider, (prev, next) {
      if (!_surfacePickedByUser && prev?.defaultSurface != next.defaultSurface && mounted) {
        setState(() => _surface = next.defaultSurface);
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

  void _commitExplicitWorkspace(Workspace? workspace) {
    if (workspace == null) return;
    unawaited(ref.read(workspacePrefsProvider.notifier).select(workspace.workspaceId));
  }

  String? _chosenModelFor(AgentConversationAgent agent) {
    final models = realModelsForAgent(agent);
    if (models.isEmpty) return null;
    final picked = _selectedModels[agent.id];
    if (picked != null && models.contains(picked)) return picked;
    final prefModel = ref.read(agentUiPreferencesProvider).effectiveModelFor(agent);
    if (prefModel != null && models.contains(prefModel)) return prefModel;
    final hostDefault = agent.model?.trim();
    if (hostDefault != null && models.contains(hostDefault)) return hostDefault;
    return models.first;
  }

  /// Resolves the effective native DSH [ModelSelection] shared by both row
  /// display and launch: explicit user pick first (retaining chosen provider
  /// and effort), then host-agent model resolved against [dshCatalog], then
  /// [dshCatalog]'s default selection.
  ModelSelection? _effectiveDshSelection(AgentConversationAgent agent, ModelCatalog? dshCatalog) {
    if (_selectedDshModel case final picked?) return picked;
    if (dshModelSelectionForId(dshCatalog, _chosenModelFor(agent)) case final resolved?) return resolved;
    final hasCatalogModels = dshCatalog?.groups.any((g) => g.models.isNotEmpty) ?? false;
    return hasCatalogModels ? dshCatalog!.defaultSelection : null;
  }

  /// One-tap entry (matching MobileNewTabSheet `closeAndRun`): closes the
  /// sheet and opens the chosen agent immediately after verifying fresh
  /// installed + enabled state.
  void _launchAgent(AgentConversationAgent agent, {required HostRef expectedHost}) {
    if (ref.read(activeHostProvider) != expectedHost) return;
    final catalog = ref.read(agentConversationCatalogProvider);
    final prefs = ref.read(agentUiPreferencesProvider);
    final liveAgent = catalog.isLoading || catalog.hasError
        ? null
        : resolveLaunchableCatalogAgent(catalog.value, agent.id, uiPrefs: prefs);
    if (!isDshAgentId(agent.id) && liveAgent == null) {
      unawaited(
        showAgentCliSetupSheet(
          context,
          agentId: agent.id,
          workspace: _explicitWorkspace,
          initialDraft: _scopedInitialDraft,
          surface: _surface,
          showManageAgents: true,
          onLaunched: () {
            if (mounted) Navigator.of(context).pop(agent.id);
          },
        ),
      );
      return;
    }
    final target = liveAgent ?? const AgentConversationAgent(id: 'dsh');
    HapticFeedback.selectionClick();
    final preferredSurface = _surfacePickedByUser ? _surface : prefs.effectiveSurfaceFor(target);
    final surface = resolveLaunchSurface(target, preferredSurface);
    final explicitWorkspace = _explicitWorkspace;
    final scopedDraft = _scopedInitialDraft;
    _commitExplicitWorkspace(explicitWorkspace);
    final workspace = readLaunchWorkspace(ref, workspace: explicitWorkspace);
    final dshCatalog = ref.read(currentModelCatalogProvider);
    final dshSelection = isDshAgentId(target.id) ? _effectiveDshSelection(target, dshCatalog) : null;
    final String? model = isDshAgentId(target.id)
        ? (dshSelection?.model ?? _chosenModelFor(target))
        : _chosenModelFor(target);
    Navigator.of(context).pop(target.id);
    final tabKey = ref
        .read(agentWorkbenchProvider.notifier)
        .newDraft(target, model: model, surface: surface, workspace: workspace);
    if (dshSelection != null) {
      ref.read(dshDraftModelsProvider.notifier).select(tabKey, dshSelection);
    }
    if (scopedDraft != null) {
      ref.read(agentWorkbenchProvider.notifier).setDraft(tabKey, scopedDraft);
    }
  }

  /// Launches a saved [AgentLaunchProfile] via [launchSavedAgentProfile].
  /// Keeps the sheet open with localized recovery if the profile became stale,
  /// uninstalled, or disabled at activation time.
  void _launchProfile(
    AgentLaunchProfile profile, {
    required HostRef expectedHost,
    required ReadListIdentity? expectedIdentity,
  }) {
    if (ref.read(activeHostProvider) != expectedHost ||
        ref.read(verifiedHostPreferenceIdentityProvider) != expectedIdentity) {
      return;
    }
    HapticFeedback.selectionClick();
    final explicitWorkspace = _explicitWorkspace;
    final scopedDraft = _scopedInitialDraft;
    try {
      final tabKey = launchSavedAgentProfile(
        ref,
        profile,
        workspace: explicitWorkspace,
        surface: _surfacePickedByUser ? _surface : null,
      );
      if (scopedDraft != null) {
        ref.read(agentWorkbenchProvider.notifier).setDraft(tabKey, scopedDraft);
      }
      _commitExplicitWorkspace(explicitWorkspace);
      Navigator.of(context).pop(profile.agent);
    } on AgentLaunchProfileUnavailable {
      if (mounted) {
        setState(() => _failedLaunch = (profile: profile, host: expectedHost, identity: expectedIdentity));
      }
    }
  }

  void _fallbackNative() {
    final explicitWorkspace = _explicitWorkspace;
    final scopedDraft = _scopedInitialDraft;
    _commitExplicitWorkspace(explicitWorkspace);
    Navigator.of(context).pop('dsh');
    if (scopedDraft != null) {
      final tabKey = ref.read(agentWorkbenchProvider.notifier).newDraft(
            const AgentConversationAgent(id: 'dsh'),
            workspace: readLaunchWorkspace(ref, workspace: explicitWorkspace),
          );
      ref.read(agentWorkbenchProvider.notifier).setDraft(tabKey, scopedDraft);
      return;
    }
    ref.read(agentWorkbenchProvider.notifier).showNative(null);
  }

  /// Opens Settings › Agents above the sheet: tapping Back returns directly to
  /// this live chooser with updated profiles; launching from Settings pops both
  /// and returns the launched agent id so workspace callers unwind cleanly.
  Future<void> _openAgentsSettings() async {
    final launched = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (pageContext) => AgentsSettingsPage(
          workspace: _explicitWorkspace,
          initialDraft: _scopedInitialDraft,
          onLaunched: () => Navigator.of(pageContext).pop(true),
        ),
      ),
    );
    if (!mounted) return;
    if (launched == true) {
      Navigator.of(context).pop(ref.read(agentWorkbenchProvider).activeTab?.agent ?? 'dsh');
    } else if (_failedLaunch != null) {
      setState(() => _failedLaunch = null);
    }
  }

  Future<void> _pickAgentModel(AgentConversationAgent agent, List<String> models, {required HostRef expectedHost}) async {
    final chosen = _chosenModelFor(agent);
    final hostDefault = agent.model?.trim();
    final l10n = context.l10n;
    final picked = await showAppSheet<String>(
      context,
      isScrollControlled: true,
      builder: (sheet) {
        final scheme = Theme.of(sheet).colorScheme;
        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheet).height * 0.72),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SheetTitleBar(
                    '${agentDisplayName(agent.id, sheet.l10n)} · ${sheet.l10n.agentLaunchModelSection}',
                    leading: AgentBrandMark(agentId: agent.id, size: 22),
                  ),
                  SheetGroup(
                    children: [
                      for (final model in models)
                        ListPageRow(
                          key: AgentLaunchSheet.modelOptionKey(agent.id, model),
                          icon: AppIcons.modelItem,
                          title: model,
                          titleMaxLines: 2,
                          subtitle: model == hostDefault ? l10n.agentLaunchModelHostDefault : null,
                          chevron: false,
                          trailing: model == chosen
                              ? Icon(AppIcons.selected, size: 20, color: scheme.primary)
                              : const SizedBox(width: 20),
                          onTap: () => Navigator.of(sheet).pop(model),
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
    if (picked == null || !mounted || ref.read(activeHostProvider) != expectedHost) return;
    setState(() => _selectedModels[agent.id] = picked);
  }

  String _profileSubtitle(
    L10n l10n,
    AgentLaunchProfile profile,
    AgentProfileAvailability status, {
    required ModelCatalog? dshCatalog,
    required List<AgentPresetInfo> presets,
  }) {
    final agentLabel = agentDisplayName(profile.agent, l10n);
    if (profile.agent == 'dsh') {
      if (status == AgentProfileAvailability.modelMissing) {
        return l10n.agentLaunchProfileModelMissing(agentLabel);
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
      AgentProfileAvailability.cliPending => l10n.agentLaunchProfileCliPending(agentLabel),
      AgentProfileAvailability.agentDisabled => l10n.agentLaunchProfileDisabled(agentLabel),
      AgentProfileAvailability.modelMissing => l10n.agentLaunchProfileModelMissing(agentLabel),
      AgentProfileAvailability.presetMissing => agentLabel,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final media = MediaQuery.of(context);
    final catalogAsync = ref.watch(agentConversationCatalogProvider);
    final catalog = catalogAsync.isLoading || catalogAsync.hasError ? null : catalogAsync.value;
    final profiles = ref.watch(agentLaunchProfilesProvider).value ?? const <AgentLaunchProfile>[];
    final dshCatalog = ref.watch(currentModelCatalogProvider);
    final presetsAsync = ref.watch(agentPresetsProvider);
    final presets = newChatPresets(presetsAsync.value);
    final currentHost = ref.watch(activeHostProvider);
    final currentIdentity = ref.watch(verifiedHostPreferenceIdentityProvider);
    final hostName = activeHostDisplayName(context, ref);
    final explicitWorkspace = !_hostRetired && currentHost == _ownerHost ? widget.workspace : null;
    final workspaceTitleText = watchLaunchWorkspaceTitle(context, ref, workspace: explicitWorkspace);
    final missingClis = missingVendorCliIds(catalogAsync);
    final unverifiedClis = unverifiedVendorCliIds(catalogAsync);
    final isDshOnly = !catalogAsync.isLoading &&
        !catalogAsync.hasError &&
        catalog != null &&
        catalog.isNotEmpty &&
        !hasExternalAgents(catalog);
    final failedProfile = _failedLaunch != null &&
            _failedLaunch!.host == currentHost &&
            _failedLaunch!.identity == currentIdentity
        ? _failedLaunch!.profile
        : null;

    final Widget baseBody;
    if (catalog == null) {
      if (catalogAsync.isLoading) {
        baseBody = _SheetStatusBody(
          loading: true,
          message: l10n.agentLaunchLoading,
          nativeLabel: l10n.agentLaunchUseNativeDsh,
          onNative: _fallbackNative,
        );
      } else if (catalogAsync.hasError) {
        baseBody = _SheetStatusBody(
          icon: AppIcons.offline,
          message: l10n.agentLaunchLoadFailed,
          retryLabel: l10n.commonRetry,
          onRetry: () => ref.invalidate(agentConversationCatalogProvider),
          nativeLabel: l10n.agentLaunchUseNativeDsh,
          onNative: _fallbackNative,
        );
      } else {
        baseBody = _SheetStatusBody(
          icon: AppIcons.bot,
          message: l10n.agentLaunchNoAgents,
          nativeLabel: l10n.agentLaunchUseNativeDsh,
          onNative: _fallbackNative,
        );
      }
    } else if (catalog.isEmpty) {
      baseBody = _SheetStatusBody(
        icon: AppIcons.bot,
        message: l10n.agentLaunchNoAgents,
        nativeLabel: l10n.agentLaunchUseNativeDsh,
        onNative: _fallbackNative,
      );
    } else {
      baseBody = _buildCatalogContent(context, catalog, dshCatalog, currentHost: currentHost);
    }

    return ConstrainedBox(
      key: AgentLaunchSheet.sheetKey,
      constraints: BoxConstraints(maxHeight: media.size.height * 0.88),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetTitleBar(
            l10n.agentLaunchSheetTitle,
            actions: [
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: TextButton.icon(
                  key: AgentLaunchSheet.manageAgentsHeaderButtonKey,
                  onPressed: () => unawaited(_openAgentsSettings()),
                  icon: const Icon(AppIcons.configure, size: 16),
                  label: Text(l10n.agentLaunchManageAgents, maxLines: 1, overflow: TextOverflow.ellipsis),
                  style: TextButton.styleFrom(
                    foregroundColor: theme.colorScheme.onSurfaceVariant,
                    backgroundColor: theme.colorScheme.onSurface.withValues(
                      alpha: theme.brightness == Brightness.dark ? 0.10 : 0.06,
                    ),
                    minimumSize: const Size(0, 34),
                    tapTargetSize: MaterialTapTargetSize.padded,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    shape: const StadiumBorder(),
                    textStyle: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            ],
          ),
          if (workspaceTitleText != null)
            Padding(
              key: AgentLaunchSheet.workspaceSubtitleKey,
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 10),
              child: Row(
                children: [
                  Icon(AppIcons.workspace, size: 14, color: dsh.textTertiary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      workspaceTitleText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                    ),
                  ),
                ],
              ),
            ),
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.only(bottom: media.padding.bottom + 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (failedProfile != null) ...[
                    SheetGroup(
                      children: [
                        ListPageRow(
                          key: AgentLaunchSheet.launchErrorKey,
                          icon: AppIcons.warning,
                          iconColor: dsh.warning,
                          title: l10n.agentLaunchProfileUnavailableNotice(failedProfile.name),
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
                            if (failedProfile.agent == 'dsh') {
                              unawaited(
                                Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => AgentProfileFormPage(existing: failedProfile),
                                  ),
                                ),
                              );
                            } else {
                              unawaited(
                                showAgentCliSetupSheet(
                                  context,
                                  agentId: failedProfile.agent,
                                  profile: failedProfile,
                                  workspace: _explicitWorkspace,
                                  initialDraft: _scopedInitialDraft,
                                  surface: _surface,
                                  showManageAgents: true,
                                  onLaunched: () {
                                    if (mounted) Navigator.of(context).pop(failedProfile.agent);
                                  },
                                ),
                              );
                            }
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                  ],
                  baseBody,
                  if (profiles.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    SheetSectionLabel(l10n.agentLaunchCustomSection),
                    SheetGroup(
                      children: [
                        for (final profile in profiles)
                          _buildProfileRow(
                            context,
                            profile,
                            catalogAsync: catalogAsync,
                            dshCatalog: dshCatalog,
                            presetsAsync: presetsAsync,
                            presets: presets,
                            currentHost: currentHost,
                            currentIdentity: currentIdentity,
                          ),
                      ],
                    ),
                  ],
                  if (missingClis.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    SheetSectionLabel(l10n.agentLaunchNeedsSetupSection),
                    if (isDshOnly)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset + 8, 0, SheetTitleBar.inset + 8, 8),
                        child: Text(
                          l10n.agentLaunchDshOnlyHint,
                          style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.4),
                        ),
                      ),
                    SheetGroup(
                      children: [
                        for (final cliId in missingClis)
                          ListPageRow(
                            key: AgentLaunchSheet.unavailableAgentTileKey(cliId),
                            leading: AgentBrandMark(agentId: cliId, size: 24),
                            title: agentDisplayName(cliId, l10n),
                            titleMaxLines: 2,
                            subtitle: l10n.agentSettingsNotDetectedSubtitle(hostName),
                            subtitleMaxLines: 2,
                            chevron: false,
                            trailing: StatusChip(tone: StatusTone.idle, label: l10n.agentSettingsSetupBadge),
                            onTap: () => unawaited(
                              showAgentCliSetupSheet(
                                context,
                                agentId: cliId,
                                workspace: _explicitWorkspace,
                                initialDraft: _scopedInitialDraft,
                                surface: _surface,
                                onLaunched: () {
                                  if (mounted) Navigator.of(context).pop(cliId);
                                },
                              ),
                            ),
                          ),
                      ],
                    ),
                  ] else if (unverifiedClis.isNotEmpty) ...[
                    const SizedBox(height: 14),
                    SheetSectionLabel(l10n.agentLaunchAgentsSection),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset + 8, 0, SheetTitleBar.inset + 8, 8),
                      child: Text(
                        catalogAsync.isLoading ? l10n.agentSettingsCatalogChecking : l10n.agentSettingsCatalogFailed,
                        style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.4),
                      ),
                    ),
                    SheetGroup(
                      children: [
                        for (final cliId in unverifiedClis)
                          ListPageRow(
                            key: AgentLaunchSheet.unavailableAgentTileKey(cliId),
                            leading: AgentBrandMark(agentId: cliId, size: 24),
                            title: agentDisplayName(cliId, l10n),
                            titleMaxLines: 2,
                            onTap: () => unawaited(
                              showAgentCliSetupSheet(
                                context,
                                agentId: cliId,
                                workspace: _explicitWorkspace,
                                initialDraft: _scopedInitialDraft,
                                surface: _surface,
                                onLaunched: () {
                                  if (mounted) Navigator.of(context).pop(cliId);
                                },
                              ),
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
  }

  Widget _buildProfileRow(
    BuildContext context,
    AgentLaunchProfile profile, {
    required AsyncValue<List<AgentConversationAgent>?> catalogAsync,
    required ModelCatalog? dshCatalog,
    required AsyncValue<List<AgentPresetInfo>?> presetsAsync,
    required List<AgentPresetInfo> presets,
    required HostRef currentHost,
    required ReadListIdentity? currentIdentity,
  }) {
    final l10n = context.l10n;
    final dsh = DshColors.of(context);
    final prefs = ref.watch(agentUiPreferencesProvider);
    final status = evaluateProfileAvailability(
      profile,
      catalogAsync: catalogAsync,
      dshCatalog: dshCatalog,
      presetsAsync: presetsAsync,
      uiPrefs: prefs,
    );
    final ready = status == AgentProfileAvailability.ready;
    final checking = status == AgentProfileAvailability.checking;
    final catalogError = status == AgentProfileAvailability.catalogError;
    final cliPending = status == AgentProfileAvailability.cliPending;
    final agentDisabled = status == AgentProfileAvailability.agentDisabled;

    return ListPageRow(
      key: AgentLaunchSheet.profileTileKey(profile.id),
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
      subtitle: _profileSubtitle(l10n, profile, status, dshCatalog: dshCatalog, presets: presets),
      subtitleColor: ready || checking || agentDisabled ? null : (catalogError ? dsh.danger : dsh.warning),
      subtitleMaxLines: 2,
      chevron: false,
      onTap: checking
          ? null
          : catalogError
          ? () => ref.invalidate(agentConversationCatalogProvider)
          : cliPending || agentDisabled
          ? () => unawaited(
              showAgentCliSetupSheet(
                context,
                agentId: profile.agent,
                profile: profile,
                workspace: _explicitWorkspace,
                initialDraft: _scopedInitialDraft,
                surface: _surface,
                showManageAgents: agentDisabled,
                onLaunched: () {
                  if (mounted) Navigator.of(context).pop(profile.agent);
                },
              ),
            )
          : () => _launchProfile(
              profile,
              expectedHost: currentHost,
              expectedIdentity: currentIdentity,
            ),
    );
  }

  Widget _buildCatalogContent(
    BuildContext context,
    List<AgentConversationAgent> agents,
    ModelCatalog? dshCatalog, {
    required HostRef currentHost,
  }) {
    final l10n = context.l10n;
    final prefs = ref.watch(agentUiPreferencesProvider);
    final enabledAgents = [
      for (final agent in agents)
        if (isDshAgentId(agent.id) ||
            (agent.installed && (agent.chat || agent.cli) && prefs.isEnabled(agent.id, agent: agent)))
          agent,
    ];
    final visibleAgents = enabledAgents.isNotEmpty
        ? enabledAgents
        : const <AgentConversationAgent>[AgentConversationAgent(id: 'dsh')];
    final defaultAgentId = prefs.effectiveDefaultAgentId(visibleAgents);
    final showSurface = hasLaunchSurfaceChoice(visibleAgents);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showSurface)
          Padding(
            padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 4),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: SegmentedPill<String>(
                key: AgentLaunchSheet.surfacePickerKey,
                expand: false,
                height: 32,
                segments: [
                  PillSegment('chat', l10n.agentLaunchSurfaceChat),
                  PillSegment('cli', l10n.agentLaunchSurfaceCli),
                ],
                selected: _surface,
                onChanged: (value) => setState(() {
                  _surfacePickedByUser = true;
                  _surface = value;
                }),
              ),
            ),
          ),
        SheetGroup(
          children: [
            for (final agent in visibleAgents)
              _buildAgentRow(
                context,
                agent,
                dshCatalog,
                showSurface: showSurface,
                isDefault: visibleAgents.length > 1 && agent.id == defaultAgentId,
                currentHost: currentHost,
              ),
          ],
        ),
      ],
    );
  }

  /// One agent's row: the model it starts with (DSH's from the model catalog,
  /// an external agent's from the host) and a model key only when there is
  /// more than one to choose from.
  Widget _buildAgentRow(
    BuildContext context,
    AgentConversationAgent agent,
    ModelCatalog? dshCatalog, {
    required bool showSurface,
    required bool isDefault,
    required HostRef currentHost,
  }) {
    final l10n = context.l10n;
    String? model;
    VoidCallback? onPickModel;
    final dshModels = dshCatalog?.groups.fold<int>(0, (n, g) => n + g.models.length) ?? 0;
    if (isDshAgentId(agent.id)) {
      final effective = _effectiveDshSelection(agent, dshCatalog);
      model = effective != null && dshCatalog != null
          ? modelShortName(effective, dshCatalog)
          : _chosenModelFor(agent);
      if (dshModels > 1 && effective != null) {
        onPickModel = () => unawaited(
          showModelSheet(
            context,
            current: effective,
            onSelected: (next) {
              if (mounted && ref.read(activeHostProvider) == currentHost) {
                setState(() => _selectedDshModel = next);
              }
            },
          ),
        );
      }
    } else {
      final models = realModelsForAgent(agent);
      model = _chosenModelFor(agent);
      if (models.length > 1) {
        onPickModel = () => unawaited(_pickAgentModel(agent, models, expectedHost: currentHost));
      }
    }

    final String? surfaceNote = !showSurface
        ? null
        : switch (_surface) {
            'chat' when !agent.chat && agent.cli => l10n.agentLaunchCliOnly,
            'cli' when !agent.cli && agent.chat => l10n.agentLaunchChatOnly,
            _ => null,
          };
    final label = agentDisplayName(agent.id, l10n);
    final modelActionLabel = [l10n.viewModelSelect, label].join(l10n.viewListSeparator);

    return ListPageRow(
      key: AgentLaunchSheet.agentTileKey(agent.id),
      leading: AgentBrandMark(agentId: agent.id, size: 24),
      title: label,
      titleMaxLines: 2,
      badge: switch ((isDefault, surfaceNote)) {
        (true, final note?) => Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            StatusChip(tone: StatusTone.idle, label: l10n.agentSettingsDefaultBadge),
            Text(
              note,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
            ),
          ],
        ),
        (true, null) => StatusChip(tone: StatusTone.idle, label: l10n.agentSettingsDefaultBadge),
        (false, final note?) => Text(
          note,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
        ),
        (false, null) => null,
      },
      subtitle: model,
      subtitleMaxLines: 2,
      chevron: false,
      trailing: onPickModel == null
          ? null
          : SheetIconButton(
              key: AgentLaunchSheet.agentModelButtonKey(agent.id),
              icon: AppIcons.model,
              tooltip: modelActionLabel,
              onPressed: onPickModel,
            ),
      trailingSemanticLabel: onPickModel == null ? null : modelActionLabel,
      onTap: () => _launchAgent(agent, expectedHost: currentHost),
    );
  }
}

class _SheetStatusBody extends StatelessWidget {
  const _SheetStatusBody({
    this.loading = false,
    this.icon,
    required this.message,
    this.retryLabel,
    this.onRetry,
    required this.nativeLabel,
    required this.onNative,
  });

  final bool loading;
  final IconData? icon;
  final String message;
  final String? retryLabel;
  final VoidCallback? onRetry;
  final String nativeLabel;
  final VoidCallback onNative;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(kSheetGutter, 12, kSheetGutter, 0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (loading)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2.2)),
                  const SizedBox(height: 12),
                  Text(
                    message,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: DshColors.of(context).textTertiary),
                  ),
                ],
              ),
            )
          else
            EmptyView(
              compact: true,
              icon: icon ?? AppIcons.bot,
              title: message,
              actionLabel: retryLabel,
              onAction: onRetry,
              padding: const EdgeInsets.symmetric(vertical: 16),
            ),
          const SizedBox(height: 8),
          OutlinedButton(
            key: AgentLaunchSheet.fallbackNativeButtonKey,
            onPressed: onNative,
            style: OutlinedButton.styleFrom(minimumSize: const Size(double.infinity, 44)),
            child: Text(nativeLabel),
          ),
        ],
      ),
    );
  }
}

/// First-entry agent picker shown on the DSH native new-chat home screen when
/// the active host offers external agents or saved launchable custom profiles.
/// Keeps DSH selected by default so usual DSH presets (`NewChatOptions`) remain
/// right beneath it, while letting the user one-tap into any offered agent or
/// custom profile or open the full launch sheet for surface / model / setup.
class HomeAgentFirstEntryPicker extends ConsumerWidget {
  const HomeAgentFirstEntryPicker({super.key});

  static const pickerKey = ValueKey<String>('home-agent-first-entry-picker');
  static const moreKey = ValueKey<String>('home-agent-pick-more');
  static Key agentChipKey(String agentId) => ValueKey<String>('home-agent-pick-$agentId');
  static Key profileChipKey(String profileId) => ValueKey<String>('home-agent-profile-$profileId');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final catalogAsync = ref.watch(agentConversationCatalogProvider);
    final catalog = catalogAsync.isLoading || catalogAsync.hasError ? null : catalogAsync.value;
    final uiPrefs = ref.watch(agentUiPreferencesProvider);
    final profiles = ref.watch(agentLaunchProfilesProvider).value ?? const <AgentLaunchProfile>[];
    final dshCatalog = ref.watch(currentModelCatalogProvider);
    final presetsAsync = ref.watch(agentPresetsProvider);
    final readyProfiles = [
      for (final profile in profiles)
        if (evaluateProfileAvailability(
              profile,
              catalogAsync: catalogAsync,
              dshCatalog: dshCatalog,
              presetsAsync: presetsAsync,
              uiPrefs: uiPrefs,
            ) ==
            AgentProfileAvailability.ready)
          profile,
    ];
    final enabledAgents = <AgentConversationAgent>[
      if (catalog != null)
        for (final agent in catalog)
          if (isDshAgentId(agent.id) ||
              (agent.installed && (agent.chat || agent.cli) && uiPrefs.isEnabled(agent.id, agent: agent)))
            agent,
    ];
    final multiAgent = enabledAgents.any((a) => !isDshAgentId(a.id));
    if (!multiAgent && readyProfiles.isEmpty) return const SizedBox.shrink();

    final agents = enabledAgents.isNotEmpty
        ? enabledAgents
        : const <AgentConversationAgent>[AgentConversationAgent(id: 'dsh')];
    final currentHost = ref.watch(activeHostProvider);
    final currentIdentity = ref.watch(verifiedHostPreferenceIdentityProvider);
    final activeDraftName = ref.watch(agentWorkbenchProvider.select((s) => activeNativeDraftTab(s)?.displayName));
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Semantics(
      container: true,
      label: l10n.agentLaunchHomePickerLabel,
      child: Wrap(
        key: pickerKey,
        alignment: WrapAlignment.center,
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final agent in agents)
            _HomeAgentChip(
              key: agentChipKey(agent.id),
              agentId: agent.id,
              label: agentDisplayName(agent.id, l10n),
              selected: isDshAgentId(agent.id) && (activeDraftName == null || activeDraftName.isEmpty),
              onTap: () {
                if (ref.read(activeHostProvider) != currentHost) return;
                HapticFeedback.selectionClick();
                if (isDshAgentId(agent.id)) {
                  ref.read(agentWorkbenchProvider.notifier).showNative(null);
                  return;
                }
                final liveCatalog = ref.read(agentConversationCatalogProvider);
                final livePrefs = ref.read(agentUiPreferencesProvider);
                final liveAgent = liveCatalog.isLoading || liveCatalog.hasError
                    ? null
                    : resolveLaunchableCatalogAgent(liveCatalog.value, agent.id, uiPrefs: livePrefs);
                if (liveAgent == null) {
                  unawaited(showAgentLaunchSheet(context));
                  return;
                }
                ref.read(agentWorkbenchProvider.notifier).newDraft(
                  liveAgent,
                  model: livePrefs.effectiveModelFor(liveAgent),
                  surface: livePrefs.effectiveSurfaceFor(liveAgent),
                  workspace: readLaunchWorkspace(ref),
                );
              },
            ),
          for (final profile in readyProfiles)
            _HomeAgentChip(
              key: profileChipKey(profile.id),
              agentId: profile.agent,
              label: profile.name,
              selected: activeDraftName == profile.name,
              onTap: () {
                if (ref.read(activeHostProvider) != currentHost ||
                    ref.read(verifiedHostPreferenceIdentityProvider) != currentIdentity) {
                  return;
                }
                HapticFeedback.selectionClick();
                try {
                  launchSavedAgentProfile(ref, profile);
                } on AgentLaunchProfileUnavailable {
                  unawaited(showAgentLaunchSheet(context));
                }
              },
            ),
          Pressable(
            child: Material(
              key: moreKey,
              color: quietChipFill(theme),
              shape: StadiumBorder(
                side: BorderSide(color: quietCardRim(theme), width: 0.5),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () {
                  HapticFeedback.selectionClick();
                  unawaited(showAgentLaunchSheet(context));
                },
                customBorder: const StadiumBorder(),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: EmptyActions.height),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: EmptyActions.padV),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(AppIcons.add, size: EmptyActions.iconSize, color: scheme.onSurfaceVariant),
                        const SizedBox(width: 4),
                        Text(
                          l10n.agentLaunchHomePickerMore,
                          maxLines: 1,
                          style: EmptyActions.labelStyle(context)?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _HomeAgentChip extends StatelessWidget {
  const _HomeAgentChip({
    super.key,
    required this.agentId,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String agentId;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;

    final fill = selected
        ? scheme.primary.withValues(alpha: dark ? 0.20 : 0.11)
        : quietChipFill(theme);
    final border = selected
        ? BorderSide(color: scheme.primary, width: 1.2)
        : BorderSide(color: quietCardRim(theme), width: 0.5);

    return Semantics(
      button: true,
      selected: selected,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: Pressable(
        child: Material(
          color: fill,
          shape: StadiumBorder(side: border),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            customBorder: const StadiumBorder(),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: EmptyActions.height),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: EmptyActions.padV),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AgentBrandMark(
                      agentId: agentId,
                      size: EmptyActions.iconSize,
                      unknownColor: selected ? scheme.primary : scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: EmptyActions.iconGap),
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: EmptyActions.labelStyle(context)?.copyWith(
                        color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
                        fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
