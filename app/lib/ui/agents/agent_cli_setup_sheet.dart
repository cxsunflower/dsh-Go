// Setup and host detection for external agent CLIs.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_cli_operations_state.dart';
import '../../state/agent_conversations_state.dart';
import '../../state/agent_launch_profiles.dart';
import '../../state/agent_profile_launch.dart';
import '../../state/connection_state.dart' show hostNameProvider;
import '../../state/features_state.dart' show agentPresetsProvider;
import '../../state/hosts_state.dart';
import '../../state/models_state.dart' show currentModelCatalogProvider, isValidModelSelection;
import '../../state/new_chat_modes.dart' show hiddenNewChatPresets;
import '../../state/read_list_identity.dart' show ReadListIdentity, verifiedHostPreferenceIdentityProvider;
import '../../state/star_prompt.dart' show starLinkOpenerProvider;
import '../../state/workspaces_state.dart' show workspacePrefsProvider;
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/list_page_row.dart';
import '../common/sheet_title_bar.dart';
import '../common/status_chip.dart';
import '../remote/remote_screen.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_brand_mark.dart';
import 'agent_profile_form_page.dart';
import 'agent_ui_preferences.dart';
import 'agents_settings_page.dart';
import 'provider_theme.dart';

/// Discoverable external CLI agents surfaced by name even on DSH-only or legacy
/// hosts so users can find setup instructions, recheck availability, or save a
/// pending profile before installation.
const knownDiscoverableCliIds = <String>['claude', 'codex', 'antigravity'];

/// Official setup metadata for a known external CLI.
@immutable
class AgentCliSetupInfo {
  const AgentCliSetupInfo({
    required this.id,
    required this.binary,
    required this.docsUrl,
  });

  final String id;
  final String binary;
  final String docsUrl;
}

const _knownCliSetup = <String, AgentCliSetupInfo>{
  'claude': AgentCliSetupInfo(
    id: 'claude',
    binary: 'claude',
    docsUrl: 'https://code.claude.com/docs/en/setup',
  ),
  'codex': AgentCliSetupInfo(
    id: 'codex',
    binary: 'codex',
    docsUrl: 'https://developers.openai.com/codex/cli/',
  ),
  'antigravity': AgentCliSetupInfo(
    id: 'antigravity',
    binary: 'agy',
    docsUrl: 'https://antigravity.google/docs/overview?tab=cli',
  ),
  'gemini': AgentCliSetupInfo(
    id: 'gemini',
    binary: 'gemini',
    docsUrl: 'https://github.com/google-gemini/gemini-cli/blob/main/docs/get-started/installation.mdx',
  ),
  'opencode': AgentCliSetupInfo(id: 'opencode', binary: 'opencode', docsUrl: 'https://opencode.ai/docs/'),
};

/// Returns official CLI metadata for a known external vendor.
AgentCliSetupInfo? cliSetupInfoFor(String agentId) {
  final canonical = CollaborationAgent.tryParse(agentId)?.id ?? agentId.trim().toLowerCase();
  return _knownCliSetup[canonical];
}

bool _isDsh(String id) => id.trim().toLowerCase() == 'dsh';

/// Returns the installed host-catalog entry matching [agentId], or null when
/// the host does not currently advertise it as installed with a usable chat or
/// CLI surface.
AgentConversationAgent? resolveHostCatalogAgent(List<AgentConversationAgent>? catalog, String agentId) {
  if (catalog == null) return null;
  for (final entry in catalog) {
    if (entry.id == agentId && (_isDsh(entry.id) || (entry.installed && (entry.chat || entry.cli)))) {
      return entry;
    }
  }
  return null;
}

/// Returns the host-catalog entry matching [agentId] only when it is both
/// installed with a usable surface and enabled under [uiPrefs] (or the host
/// catalog's `enabled` flag when [uiPrefs] is omitted). Built-in DSH is always
/// considered enabled.
AgentConversationAgent? resolveLaunchableCatalogAgent(
  List<AgentConversationAgent>? catalog,
  String agentId, {
  AgentUiPreferences? uiPrefs,
}) {
  final installed = resolveHostCatalogAgent(catalog, agentId);
  if (installed == null) return null;
  if (_isDsh(installed.id)) return installed;
  final enabled = uiPrefs != null ? uiPrefs.isEnabled(installed.id, agent: installed) : installed.enabled;
  return enabled ? installed : null;
}

/// Discoverable vendor CLIs confirmed absent (not installed) from the active
/// host's catalog. Returns an empty list while the catalog is loading or
/// errored so offline / transient failures are never reported as confirmed-missing CLIs.
List<String> missingVendorCliIds(AsyncValue<List<AgentConversationAgent>?> catalogAsync) {
  if (catalogAsync.isLoading || catalogAsync.hasError) return const <String>[];
  final catalog = catalogAsync.value;
  final ids = {
    ...knownDiscoverableCliIds,
    for (final agent in catalog ?? const <AgentConversationAgent>[])
      if (agent.cliManagement != null) agent.id,
  };
  return [
    for (final id in ids)
      if (resolveHostCatalogAgent(catalog, id) == null) id,
  ];
}

/// Known vendor CLIs whose availability cannot be confirmed right now because
/// the host catalog is loading or failed.
List<String> unverifiedVendorCliIds(AsyncValue<List<AgentConversationAgent>?> catalogAsync) {
  if (!catalogAsync.isLoading && !catalogAsync.hasError) return const <String>[];
  return knownDiscoverableCliIds;
}

/// Runtime availability of a saved [AgentLaunchProfile] on the active host.
enum AgentProfileAvailability {
  /// Launchable right now on the active host.
  ready,

  /// External agent catalog is currently being checked.
  checking,

  /// Host catalog could not be queried (offline or RPC error) — unknown state,
  /// distinct from confirmed-absent CLI.
  catalogError,

  /// External CLI is confirmed absent (not installed) from the active host's
  /// catalog (or host is legacy without agent-conversation support).
  cliPending,

  /// External CLI is installed on the active host, but disabled in vendor settings.
  agentDisabled,

  /// Runtime is available, but the saved model is not in the current catalog.
  modelMissing,

  /// Native DSH runtime is available, but the saved preset is unavailable or
  /// hidden on the current host.
  presetMissing,
}

/// Evaluates whether [profile] can currently be launched on the active host,
/// aligning UI status with [launchSavedAgentProfile] while distinguishing
/// loading / catalog-error states from confirmed-absent, disabled, and expired models.
AgentProfileAvailability evaluateProfileAvailability(
  AgentLaunchProfile profile, {
  required AsyncValue<List<AgentConversationAgent>?> catalogAsync,
  required ModelCatalog? dshCatalog,
  required AsyncValue<List<AgentPresetInfo>?> presetsAsync,
  AgentUiPreferences? uiPrefs,
}) {
  if (_isDsh(profile.agent)) {
    if (profile.selection case final selection?) {
      if (dshCatalog != null && !isValidModelSelection(dshCatalog, selection)) {
        return AgentProfileAvailability.modelMissing;
      }
    }
    if (profile.preset case final preset?) {
      final presets = presetsAsync.isLoading || presetsAsync.hasError ? null : presetsAsync.value;
      if (hiddenNewChatPresets.contains(preset) ||
          (presets != null && !presets.any((p) => p.id == preset && p.broken == null))) {
        return AgentProfileAvailability.presetMissing;
      }
    }
    return AgentProfileAvailability.ready;
  }

  if (catalogAsync.isLoading) return AgentProfileAvailability.checking;
  if (catalogAsync.hasError) return AgentProfileAvailability.catalogError;
  final installed = resolveHostCatalogAgent(catalogAsync.value, profile.agent);
  if (installed == null) return AgentProfileAvailability.cliPending;
  final enabled = uiPrefs != null ? uiPrefs.isEnabled(installed.id, agent: installed) : installed.enabled;
  if (!enabled) return AgentProfileAvailability.agentDisabled;
  if (profile.model != null && !realModelsForAgent(installed).contains(profile.model)) {
    return AgentProfileAvailability.modelMissing;
  }
  return AgentProfileAvailability.ready;
}

/// Launches a saved [AgentLaunchProfile] after checking fresh host catalog
/// `installed && enabled` state for external agents.
String launchSavedAgentProfile(
  WidgetRef ref,
  AgentLaunchProfile profile, {
  Workspace? workspace,
  String? surface,
}) {
  final prefs = ref.read(agentUiPreferencesProvider);
  String effectiveSurface = surface ?? prefs.defaultSurface;
  if (!_isDsh(profile.agent)) {
    final catalog = ref.read(agentConversationCatalogProvider);
    if (catalog.isLoading || catalog.hasError) throw const AgentLaunchProfileUnavailable();
    final launchable = resolveLaunchableCatalogAgent(catalog.value, profile.agent, uiPrefs: prefs);
    if (launchable == null) throw const AgentLaunchProfileUnavailable();
    effectiveSurface = resolveLaunchSurface(launchable, surface ?? prefs.effectiveSurfaceFor(launchable));
  }
  return startAgentLaunchProfile(
    ref,
    profile,
    workspace: workspace,
    surface: effectiveSurface,
  );
}

/// Human-readable label for the currently selected host.
String activeHostDisplayName(BuildContext context, WidgetRef ref) {
  final l10n = context.l10n;
  final host = ref.watch(activeHostProvider);
  return host.isLocal ? l10n.commonThisPhone : (ref.watch(hostNameProvider(host)) ?? l10n.commonRemoteHost);
}

/// Opens [url] via the app's safe external browser opener, falling back to
/// copying the link to the clipboard with a SnackBar notice.
Future<void> openSafeExternalUrl(BuildContext context, WidgetRef ref, Uri url) async {
  final l10n = context.l10n;
  final messenger = ScaffoldMessenger.maybeOf(context);
  try {
    if (await ref.read(starLinkOpenerProvider)(url)) return;
  } catch (_) {
    // Fall back to copying the official URL when no browser is available.
  }
  var copied = true;
  try {
    await Clipboard.setData(ClipboardData(text: url.toString()));
  } catch (_) {
    copied = false;
  }
  if (messenger?.mounted ?? false) {
    messenger!.showSnackBar(
      SnackBar(content: Text(copied ? l10n.shellBrowserUrlCopied : l10n.stateBrowserOpenFailed)),
    );
  }
}

/// Presents the CLI setup, official documentation, host navigation, and live
/// recheck sheet for [agentId]. Returns true if the user launched a session
/// directly after the CLI became available.
Future<bool?> showAgentCliSetupSheet(
  BuildContext context, {
  required String agentId,
  AgentLaunchProfile? profile,
  Workspace? workspace,
  String? initialDraft,
  String surface = 'chat',
  bool showManageAgents = false,
  VoidCallback? onLaunched,
}) => showAppSheet<bool>(
  context,
  isScrollControlled: true,
  builder: (_) => AgentCliSetupSheet(
    agentId: agentId,
    profile: profile,
    workspace: workspace,
    initialDraft: initialDraft,
    surface: surface,
    showManageAgents: showManageAgents,
    onLaunched: onLaunched,
  ),
);

/// Bottom sheet guiding users to set up or recheck an external CLI without
/// faking a runnable session, silently falling back to a vendor default when a
/// saved profile's model expired, launching a disabled/uninstalled CLI, or
/// mutating across a host switch.
class AgentCliSetupSheet extends ConsumerStatefulWidget {
  const AgentCliSetupSheet({
    super.key,
    required this.agentId,
    this.profile,
    this.workspace,
    this.initialDraft,
    this.surface = 'chat',
    this.showManageAgents = false,
    this.onLaunched,
  });

  final String agentId;
  final AgentLaunchProfile? profile;
  final Workspace? workspace;
  final String? initialDraft;
  final String surface;
  final bool showManageAgents;
  final VoidCallback? onLaunched;

  static const sheetKey = ValueKey<String>('agent-cli-setup-sheet');
  static const recheckButtonKey = ValueKey<String>('agent-cli-setup-recheck');
  static const workingRowKey = ValueKey<String>('agent-cli-setup-working');
  static const progressBarKey = ValueKey<String>('agent-cli-setup-progress-bar');
  static const docsButtonKey = ValueKey<String>('agent-cli-setup-docs');
  static const remoteHostButtonKey = ValueKey<String>('agent-cli-setup-remote');
  static const saveProfileButtonKey = ValueKey<String>('agent-cli-setup-save-profile');
  static const createDshButtonKey = ValueKey<String>('agent-cli-setup-create-dsh');
  static const launchNowButtonKey = ValueKey<String>('agent-cli-setup-launch-now');
  static const editExpiredProfileButtonKey = ValueKey<String>('agent-cli-setup-edit-expired');
  static const manageAgentsButtonKey = ValueKey<String>('agent-cli-setup-manage');

  @override
  ConsumerState<AgentCliSetupSheet> createState() => _AgentCliSetupSheetState();
}

class _AgentCliSetupSheetState extends ConsumerState<AgentCliSetupSheet> {
  late final HostRef _ownerHost;
  late final ReadListIdentity? _ownerIdentity;
  bool _hostRetired = false;

  /// The entry host and verified identity own this vendor's CLI operation.
  AgentCliOperationKey? get _operationKey {
    final identity = _ownerIdentity;
    return identity == null
        ? null
        : AgentCliOperationKey(host: _ownerHost, identity: identity, agent: widget.agentId);
  }

  Future<void> _manageCli(AgentCliAction action, String agentLabel, String hostName) async {
    final key = _operationKey;
    if (key == null || !_sameOwnerIdentityRead()) return;
    // The registry outlives this sheet: a reopened sheet on the same host and
    // vendor sees the operation, and it must not be started twice.
    final operations = ref.read(agentCliOperationsProvider.notifier);
    if (operations.actionFor(key) != null) return;
    final l10n = context.l10n;
    if (action == AgentCliAction.uninstall) {
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text(l10n.agentCliUninstall),
          content: Text(l10n.agentCliUninstallBody(agentLabel, hostName)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: DshColors.of(dialog).danger,
                foregroundColor: DshColors.of(dialog).onDanger,
              ),
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(l10n.agentCliUninstall),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    if (!_sameOwnerIdentityRead() || operations.actionFor(key) != null) return;
    final catalog = ref.read(agentConversationCatalogProvider);
    final agent = catalog.isLoading || catalog.hasError
        ? null
        : catalog.value?.where((row) => row.id == widget.agentId).firstOrNull;
    if (agent?.cliManagement?.actions.contains(action) != true) return;
    final outcome = await operations.start(key, action);
    if (outcome == null || !mounted) return;
    // Completion refreshes the catalog on the host even if this sheet is gone;
    // a dismissed sheet reports its result only through that state.
    if (!_sameOwnerIdentityRead()) return;
    ref.invalidate(agentUiPreferencesProvider);
    showBriefNotice(
      context,
      switch (outcome) {
        AgentCliOperationOutcome.succeeded => switch (action) {
          AgentCliAction.install => l10n.agentCliInstalled(agentLabel),
          AgentCliAction.update => l10n.agentCliUpdated(agentLabel),
          AgentCliAction.uninstall => l10n.agentCliUninstalled(agentLabel),
        },
        AgentCliOperationOutcome.busy => l10n.agentCliBusy,
        AgentCliOperationOutcome.unavailable => l10n.agentCliUnavailable,
        AgentCliOperationOutcome.failed => l10n.agentCliFailed,
      },
    );
  }


  @override
  void initState() {
    super.initState();
    _ownerHost = ref.read(activeHostProvider);
    _ownerIdentity = ref.read(verifiedHostPreferenceIdentityProvider);
    ref.listenManual(activeHostProvider, (prev, next) {
      if (prev != next && next != _ownerHost) {
        _hostRetired = true;
      }
    });
  }

  bool _sameOwnerHostRead() => ref.read(activeHostProvider) == _ownerHost;

  bool _sameOwnerIdentityRead() =>
      _ownerIdentity != null &&
      _sameOwnerHostRead() &&
      ref.read(verifiedHostPreferenceIdentityProvider) == _ownerIdentity;

  Workspace? get _explicitWorkspace => !_hostRetired && _sameOwnerHostRead() ? widget.workspace : null;

  String? get _scopedInitialDraft {
    if (_hostRetired || !_sameOwnerHostRead()) return null;
    if (_ownerIdentity != null && ref.read(verifiedHostPreferenceIdentityProvider) != _ownerIdentity) return null;
    final draft = widget.initialDraft;
    return draft == null || draft.isEmpty ? null : draft;
  }

  void _commitExplicitWorkspace(Workspace? workspace) {
    if (workspace == null) return;
    unawaited(ref.read(workspacePrefsProvider.notifier).select(workspace.workspaceId));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final media = MediaQuery.of(context);

    final host = ref.watch(activeHostProvider);
    final currentIdentity = ref.watch(verifiedHostPreferenceIdentityProvider);
    final sameOwnerHost = host == _ownerHost;
    final sameOwnerIdentity = _ownerIdentity != null && sameOwnerHost && currentIdentity == _ownerIdentity;
    final hostName = activeHostDisplayName(context, ref);

    final catalogAsync = ref.watch(agentConversationCatalogProvider);
    final catalog = catalogAsync.isLoading || catalogAsync.hasError ? null : catalogAsync.value;
    final cliManagement = sameOwnerIdentity
        ? catalog?.where((agent) => agent.id == widget.agentId).firstOrNull?.cliManagement
        : null;
    final canManageCli = sameOwnerIdentity && ref.watch(agentCliManagementProvider) != null;
    // The in-flight action lives outside this widget, so dismissing and
    // reopening the sheet on the same host and vendor shows the real state.
    final ownerIdentity = _ownerIdentity;
    final operationKey = ownerIdentity == null || !sameOwnerIdentity
        ? null
        : AgentCliOperationKey(host: _ownerHost, identity: ownerIdentity, agent: widget.agentId);
    final runningAction = operationKey == null
        ? null
        : ref.watch(agentCliOperationsProvider.select((operations) => operations[operationKey]));
    final progressPercent = operationKey == null
        ? null
        : ref.watch(agentCliOperationProgressProvider.select((progress) => progress[operationKey]));
    final uiPrefs = ref.watch(agentUiPreferencesProvider);
    final installed = sameOwnerHost ? resolveHostCatalogAgent(catalog, widget.agentId) : null;
    final isEnabled = installed != null && uiPrefs.isEnabled(installed.id, agent: installed);
    final detected = isEnabled ? installed : null;
    final isInstalledDisabled = installed != null && !isEnabled;
    final canEditCurrent = currentIdentity != null && sameOwnerHost;

    // Bind saved profile strictly to the owner host/identity captured at entry:
    // if the host changed while open, never launch or edit host A's profile on B.
    final liveProfiles = sameOwnerIdentity ? ref.watch(agentLaunchProfilesProvider).value : null;
    final AgentLaunchProfile? currentProfile;
    if (widget.profile == null || !sameOwnerIdentity) {
      currentProfile = null;
    } else if (liveProfiles != null) {
      currentProfile = liveProfiles.where((p) => p.id == widget.profile!.id).firstOrNull;
    } else {
      currentProfile = widget.profile;
    }

    final dshCatalog = ref.watch(currentModelCatalogProvider);
    final presetsAsync = ref.watch(agentPresetsProvider);
    final profileStatus = currentProfile == null
        ? null
        : evaluateProfileAvailability(
            currentProfile,
            catalogAsync: catalogAsync,
            dshCatalog: dshCatalog,
            presetsAsync: presetsAsync,
            uiPrefs: uiPrefs,
          );

    final agentLabel = agentDisplayName(widget.agentId, l10n);
    final cliInfo = cliSetupInfoFor(widget.agentId);
    final binary = cliInfo?.binary ?? widget.agentId;
    final isLegacyHost = !catalogAsync.isLoading && !catalogAsync.hasError && catalog == null;
    final expiredProfile =
        detected != null && profileStatus == AgentProfileAvailability.modelMissing ? currentProfile : null;
    final canLaunchProfile = detected != null && currentProfile != null && profileStatus == AgentProfileAvailability.ready;
    final canLaunchBase = detected != null && widget.profile == null;

    void launchDetected() {
      if (!_sameOwnerHostRead() || runningAction != null) return;
      HapticFeedback.selectionClick();
      final explicitWorkspace = _explicitWorkspace;
      final scopedDraft = _scopedInitialDraft;
      final String tabKey;
      if (currentProfile != null) {
        if (!_sameOwnerIdentityRead() || profileStatus != AgentProfileAvailability.ready) return;
        try {
          tabKey = launchSavedAgentProfile(
            ref,
            currentProfile,
            workspace: explicitWorkspace,
            surface: widget.surface,
          );
          _commitExplicitWorkspace(explicitWorkspace);
        } on AgentLaunchProfileUnavailable {
          return;
        }
      } else if (widget.profile == null) {
        final liveCatalog = ref.read(agentConversationCatalogProvider);
        final livePrefs = ref.read(agentUiPreferencesProvider);
        final liveDetected = liveCatalog.isLoading || liveCatalog.hasError
            ? null
            : resolveLaunchableCatalogAgent(liveCatalog.value, widget.agentId, uiPrefs: livePrefs);
        if (liveDetected == null) return;
        _commitExplicitWorkspace(explicitWorkspace);
        final model = livePrefs.effectiveModelFor(liveDetected);
        tabKey = ref.read(agentWorkbenchProvider.notifier).newDraft(
          liveDetected,
          model: model,
          surface: resolveLaunchSurface(liveDetected, widget.surface),
          workspace: readLaunchWorkspace(ref, workspace: explicitWorkspace),
        );
      } else {
        return;
      }
      if (scopedDraft != null) {
        ref.read(agentWorkbenchProvider.notifier).setDraft(tabKey, scopedDraft);
      }
      Navigator.of(context).pop(true);
      widget.onLaunched?.call();
    }

    void openEditProfile(AgentLaunchProfile target) {
      if (!_sameOwnerIdentityRead()) return;
      unawaited(
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => AgentProfileFormPage(existing: target),
          ),
        ),
      );
    }

    return ConstrainedBox(
      key: AgentCliSetupSheet.sheetKey,
      constraints: BoxConstraints(maxHeight: media.size.height * 0.86),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetTitleBar(
            l10n.agentSetupTitle(agentLabel),
            leading: AgentBrandMark(agentId: widget.agentId, size: 22),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.only(bottom: media.padding.bottom + 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(kSheetGutter, 2, kSheetGutter, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (!sameOwnerHost || (widget.profile != null && !sameOwnerIdentity))
                          Text(
                            l10n.agentSettingsHostIdentityRequired,
                            style: theme.textTheme.bodyMedium?.copyWith(color: dsh.warning, height: 1.45),
                          )
                        else if (widget.profile != null && liveProfiles != null && currentProfile == null)
                          Text(l10n.agentProfileDeleted(widget.profile!.name))
                        else if (catalogAsync.isLoading)
                          Row(
                            children: [
                              const SizedBox.square(
                                dimension: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  l10n.agentSetupChecking(hostName),
                                  style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary),
                                ),
                              ),
                            ],
                          )
                        else if (catalogAsync.hasError) ...[
                          StatusChip(tone: StatusTone.error, label: l10n.agentSettingsCatalogFailed),
                        ] else if (isInstalledDisabled) ...[
                          StatusChip(tone: StatusTone.idle, label: l10n.agentSettingsDisabledBadge),
                          const SizedBox(height: 10),
                          Text(
                            l10n.agentSetupDisabledBody(agentLabel, hostName),
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                              height: 1.45,
                            ),
                          ),
                        ] else if (expiredProfile != null) ...[
                          StatusChip(tone: StatusTone.warn, label: l10n.agentSettingsPendingBadge),
                          const SizedBox(height: 10),
                          Text(
                            l10n.agentSettingsModelMissingSubtitle(agentLabel, expiredProfile.model ?? ''),
                            style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            l10n.agentLaunchProfileUnavailableNotice(expiredProfile.name),
                            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
                          ),
                          const SizedBox(height: 12),
                          FilledButton(
                            key: AgentCliSetupSheet.editExpiredProfileButtonKey,
                            onPressed: () => openEditProfile(expiredProfile),
                            style: FilledButton.styleFrom(minimumSize: const Size(double.infinity, 44)),
                            child: Text(l10n.agentSetupEditPending(expiredProfile.name)),
                          ),
                        ] else if (canLaunchProfile || canLaunchBase) ...[
                          StatusChip(tone: StatusTone.ok, label: l10n.agentSettingsDetectedReady(hostName)),
                          const SizedBox(height: 10),
                          Text(
                            l10n.agentSetupDetectedTitle(agentLabel, hostName),
                            style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            l10n.agentSetupDetectedBody(agentLabel),
                            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary, height: 1.45),
                          ),
                          const SizedBox(height: 12),
                          FilledButton(
                            key: AgentCliSetupSheet.launchNowButtonKey,
                            onPressed: runningAction == null ? launchDetected : null,
                            style: FilledButton.styleFrom(minimumSize: const Size(double.infinity, 44)),
                            child: Text(currentProfile?.name ?? agentLabel),
                          ),
                        ] else ...[
                          StatusChip(tone: StatusTone.warn, label: l10n.agentSettingsNotDetectedSubtitle(hostName)),
                          const SizedBox(height: 10),
                          Text(
                            isLegacyHost
                                ? l10n.agentSetupLegacyHostBody(hostName)
                                : host.isLocal
                                ? l10n.agentSetupUnavailableLocalBody(agentLabel, binary)
                                : l10n.agentSetupUnavailableRemoteBody(agentLabel, binary, hostName),
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                              height: 1.45,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  SheetGroup(
                    children: [
                      if (runningAction != null) ...[
                        ListPageRow(
                          key: AgentCliSetupSheet.workingRowKey,
                          leading: SizedBox.square(
                            dimension: 22,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              value: (progressPercent ?? 0) > 0 ? (progressPercent! / 100.0) : null,
                            ),
                          ),
                          title: l10n.agentCliWorking,
                          subtitle: switch (runningAction) {
                            AgentCliAction.install => l10n.agentCliInstall,
                            AgentCliAction.update => l10n.agentCliUpdate,
                            AgentCliAction.uninstall => l10n.agentCliUninstall,
                          },
                          value: '${progressPercent ?? 0}%',
                          chevron: false,
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: LinearProgressIndicator(
                              key: AgentCliSetupSheet.progressBarKey,
                              value: (progressPercent ?? 0) / 100.0,
                              minHeight: 4,
                            ),
                          ),
                        ),
                      ],
                      for (final action in cliManagement?.actions ?? const <AgentCliAction>{})
                        ListPageRow(
                          key: ValueKey('agent-cli-${action.name}'),
                          icon: switch (action) {
                            AgentCliAction.install => AppIcons.download,
                            AgentCliAction.update => AppIcons.refresh,
                            AgentCliAction.uninstall => AppIcons.delete,
                          },
                          title: switch (action) {
                            AgentCliAction.install => l10n.agentCliInstall,
                            AgentCliAction.update => l10n.agentCliUpdate,
                            AgentCliAction.uninstall => l10n.agentCliUninstall,
                          },
                          subtitle: action == AgentCliAction.update ? cliManagement?.version : null,
                          chevron: false,
                          onTap: canManageCli && runningAction == null
                              ? () => unawaited(_manageCli(action, agentLabel, hostName))
                              : null,
                        ),
                      if (installed != null && cliManagement?.managed == false)
                        ListPageRow(
                          icon: AppIcons.info,
                          title: l10n.agentCliExternal,
                          subtitle: l10n.agentCliExternalBody,
                          chevron: false,
                        ),
                      ListPageRow(
                        key: AgentCliSetupSheet.recheckButtonKey,
                        icon: AppIcons.refresh,
                        title: l10n.agentSetupRecheckAction,
                        subtitle: hostName,
                        chevron: false,
                        onTap: !sameOwnerHost || catalogAsync.isLoading
                            ? null
                            : () {
                                ref.invalidate(agentConversationCatalogProvider);
                                ref.invalidate(agentUiPreferencesProvider);
                              },
                      ),
                      if (cliInfo != null)
                        ListPageRow(
                          key: AgentCliSetupSheet.docsButtonKey,
                          icon: AppIcons.openExternal,
                          title: l10n.agentSetupOfficialDocs(agentLabel),
                          subtitle: cliInfo.docsUrl,
                          chevron: false,
                          trailing: Icon(AppIcons.openLink, size: 18, color: dsh.textTertiary),
                          onTap: () => unawaited(openSafeExternalUrl(context, ref, Uri.parse(cliInfo.docsUrl))),
                        ),
                      if (canEditCurrent && (widget.profile == null || currentProfile != null))
                        ListPageRow(
                          key: AgentCliSetupSheet.saveProfileButtonKey,
                          icon: currentProfile == null ? AppIcons.add : AppIcons.edit,
                          title: currentProfile == null
                              ? l10n.agentSetupSavePending(agentLabel)
                              : l10n.agentSetupEditPending(currentProfile.name),
                          onTap: () {
                            if (currentProfile != null) {
                              openEditProfile(currentProfile);
                              return;
                            }
                            if (!_sameOwnerHostRead() || ref.read(verifiedHostPreferenceIdentityProvider) == null) return;
                            unawaited(
                              Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => AgentProfileFormPage(initialAgent: widget.agentId),
                                ),
                              ),
                            );
                          },
                        ),
                      ListPageRow(
                        key: AgentCliSetupSheet.remoteHostButtonKey,
                        icon: AppIcons.remoteHosts,
                        title: l10n.agentSettingsConnectRemote,
                        subtitle: l10n.agentSettingsConnectRemoteHint,
                        onTap: () => unawaited(
                          Navigator.of(context).push(
                            MaterialPageRoute<void>(builder: (_) => const RemoteScreen()),
                          ),
                        ),
                      ),
                      if (canEditCurrent)
                        ListPageRow(
                          key: AgentCliSetupSheet.createDshButtonKey,
                          icon: AppIcons.providers,
                          title: l10n.agentSettingsCreateDshAssistant,
                          subtitle: l10n.agentSettingsCreateDshAssistantHint,
                          onTap: () {
                            if (!_sameOwnerHostRead() || ref.read(verifiedHostPreferenceIdentityProvider) == null) return;
                            unawaited(
                              Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => const AgentProfileFormPage(initialAgent: 'dsh'),
                                ),
                              ),
                            );
                          },
                        ),
                      if (widget.showManageAgents || isInstalledDisabled)
                        ListPageRow(
                          key: AgentCliSetupSheet.manageAgentsButtonKey,
                          icon: AppIcons.configure,
                          title: l10n.agentSettingsManageAction,
                          onTap: () => unawaited(
                            Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) => AgentsSettingsPage(
                                  workspace: _explicitWorkspace,
                                  initialDraft: _scopedInitialDraft,
                                  onLaunched: widget.onLaunched,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
