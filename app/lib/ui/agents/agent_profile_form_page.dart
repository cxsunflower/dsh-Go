// Edit a named DSH model and role preset or an external CLI launch profile.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/agent_conversations_state.dart';
import '../../state/agent_launch_profiles.dart';
import '../../state/agent_profile_launch.dart' show realModelsForAgent;
import '../../state/features_state.dart' show agentPresetsProvider;
import '../../state/hosts_state.dart' show HostRef, activeHostProvider;
import '../../state/models_state.dart' show currentModelCatalogProvider, isValidModelSelection;
import '../../state/read_list_identity.dart' show ReadListIdentity, verifiedHostPreferenceIdentityProvider;
import '../chat/model_sheet.dart' show effortLabel, modelShortName, showModelSheet;
import '../chat/new_chat_options.dart' show newChatPresets, presetIcon;
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/brief_notice.dart';
import '../common/discard_guard.dart';
import '../common/list_page_row.dart';
import '../common/sheet_title_bar.dart';
import '../common/status_chip.dart';
import '../features/feature_format.dart' show agentPresetDescription, agentPresetName;
import '../providers/provider_widgets.dart' show FormBottomBar, FormFieldBlock, FormFieldGroup, FormSmallButton;
import '../settings/settings_widgets.dart' show SettingsSection;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_brand_mark.dart';
import 'agent_cli_setup_sheet.dart';
import 'provider_theme.dart';

/// Form page for creating or editing a custom [AgentLaunchProfile] scoped to
/// the active host. Pops with the saved [AgentLaunchProfile] on save.
class AgentProfileFormPage extends ConsumerStatefulWidget {
  const AgentProfileFormPage({super.key, this.existing, this.initialAgent});

  /// Existing profile when editing; null when adding a new profile.
  final AgentLaunchProfile? existing;

  /// Pre-selected runtime id when adding (defaults to `'dsh'`).
  final String? initialAgent;

  static const pageKey = ValueKey<String>('agent-profile-form-page');
  static const nameFieldKey = ValueKey<String>('agent-profile-name-field');
  static const saveButtonKey = ValueKey<String>('agent-profile-save-button');
  static const deleteButtonKey = ValueKey<String>('agent-profile-delete-button');
  static const modelRowKey = ValueKey<String>('agent-profile-model-row');
  static const presetRowKey = ValueKey<String>('agent-profile-preset-row');
  static const pendingSetupButtonKey = ValueKey<String>('agent-profile-pending-setup');
  static Key agentOptionKey(String agentId) => ValueKey<String>('agent-profile-runtime-$agentId');
  static Key externalModelOptionKey(String model) => ValueKey<String>('agent-profile-ext-model-$model');
  static const externalModelDefaultKey = ValueKey<String>('agent-profile-ext-model-default');
  static Key presetOptionKey(String presetId) => ValueKey<String>('agent-profile-preset-$presetId');
  static const presetDefaultKey = ValueKey<String>('agent-profile-preset-default');

  @override
  ConsumerState<AgentProfileFormPage> createState() => _AgentProfileFormPageState();
}

class _AgentProfileFormPageState extends ConsumerState<AgentProfileFormPage> {
  late final TextEditingController _name = TextEditingController(text: widget.existing?.name ?? '');
  late String _agent = widget.existing?.agent ?? widget.initialAgent ?? 'dsh';
  late ModelSelection? _dshSelection = widget.existing?.selection;
  late String? _dshPreset = widget.existing?.preset;
  late String? _externalModel = widget.existing?.model;

  late final HostRef _ownerHost;
  late final ReadListIdentity? _ownerIdentity;
  late final String _cleanSignature;
  bool _saving = false;
  bool _deleting = false;
  bool _settled = false;
  String? _nameError;
  String? _formError;

  bool get _isEdit => widget.existing != null;

  bool _ownerMatchesRead() =>
      _ownerIdentity != null &&
      ref.read(activeHostProvider) == _ownerHost &&
      ref.read(verifiedHostPreferenceIdentityProvider) == _ownerIdentity;

  String _signature() => jsonEncode([
    _name.text,
    _agent,
    _dshSelection?.toJson(),
    _dshPreset,
    _externalModel,
  ]);

  bool get _isDirty => !_settled && _signature() != _cleanSignature;

  @override
  void initState() {
    super.initState();
    _ownerHost = ref.read(activeHostProvider);
    _ownerIdentity = ref.read(verifiedHostPreferenceIdentityProvider);
    _cleanSignature = _signature();
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _selectAgent(String nextAgent, List<AgentConversationAgent>? catalog) {
    if (!_ownerMatchesRead() || nextAgent == _agent) return;
    setState(() {
      _agent = nextAgent;
      _formError = null;
      if (nextAgent == 'dsh') {
        _externalModel = null;
      } else {
        _dshSelection = null;
        _dshPreset = null;
        final offered = resolveHostCatalogAgent(catalog, nextAgent);
        if (_externalModel != null && (offered == null || !realModelsForAgent(offered).contains(_externalModel))) {
          _externalModel = null;
        }
      }
    });
  }

  Future<void> _pickDshModel(ModelCatalog? catalog) async {
    if (!_ownerMatchesRead()) return;
    await showModelSheet(
      context,
      current: _dshSelection ?? catalog?.defaultSelection,
      confirmSelection: true,
      onSelected: (next) {
        if (!mounted || !_ownerMatchesRead()) return;
        setState(() {
          _dshSelection = next;
          _formError = null;
        });
      },
    );
  }

  Future<void> _pickDshPreset(List<AgentPresetInfo> presets) async {
    if (!_ownerMatchesRead()) return;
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
                  SheetTitleBar(l10n.agentProfilePresetLabel),
                  SheetGroup(
                    children: [
                      ListPageRow(
                        key: AgentProfileFormPage.presetDefaultKey,
                        icon: AppIcons.configure,
                        title: l10n.agentProfilePresetHostDefault,
                        chevron: false,
                        trailing: _dshPreset == null
                            ? Icon(AppIcons.selected, size: 20, color: scheme.primary)
                            : const SizedBox(width: 20),
                        onTap: () => Navigator.of(sheet).pop(''),
                      ),
                      for (final preset in presets)
                        if (preset.broken == null)
                          ListPageRow(
                            key: AgentProfileFormPage.presetOptionKey(preset.id),
                            icon: presetIcon(preset.id),
                            title: agentPresetName(preset),
                            subtitle: agentPresetDescription(preset),
                            subtitleMaxLines: 2,
                            chevron: false,
                            trailing: _dshPreset == preset.id
                                ? Icon(AppIcons.selected, size: 20, color: scheme.primary)
                                : const SizedBox(width: 20),
                            onTap: () => Navigator.of(sheet).pop(preset.id),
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
    if (picked == null || !mounted || !_ownerMatchesRead()) return;
    setState(() {
      _dshPreset = picked.isEmpty ? null : picked;
      _formError = null;
    });
  }

  Future<void> _pickExternalModel(AgentConversationAgent offered, List<String> models) async {
    if (!_ownerMatchesRead()) return;
    final l10n = context.l10n;
    final hostDefault = offered.model?.trim();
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
                    '${agentDisplayName(offered.id, sheet.l10n)} · ${sheet.l10n.agentProfileModelLabel}',
                    leading: AgentBrandMark(agentId: offered.id, size: 22),
                  ),
                  SheetGroup(
                    children: [
                      ListPageRow(
                        key: AgentProfileFormPage.externalModelDefaultKey,
                        icon: AppIcons.model,
                        title: l10n.agentProfileModelHostDefault,
                        subtitle: hostDefault != null && hostDefault.isNotEmpty ? hostDefault : null,
                        chevron: false,
                        trailing: _externalModel == null
                            ? Icon(AppIcons.selected, size: 20, color: scheme.primary)
                            : const SizedBox(width: 20),
                        onTap: () => Navigator.of(sheet).pop(''),
                      ),
                      for (final model in models)
                        ListPageRow(
                          key: AgentProfileFormPage.externalModelOptionKey(model),
                          icon: AppIcons.modelItem,
                          title: model,
                          titleMaxLines: 2,
                          subtitle: model == hostDefault ? l10n.agentLaunchModelHostDefault : null,
                          chevron: false,
                          trailing: _externalModel == model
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
    if (picked == null || !mounted || !_ownerMatchesRead()) return;
    setState(() {
      _externalModel = picked.isEmpty ? null : picked;
      _formError = null;
    });
  }

  Future<void> _save() async {
    if (_saving || _deleting) return;
    final l10n = context.l10n;
    final trimmedName = _name.text.trim();
    if (trimmedName.isEmpty) {
      setState(() => _nameError = l10n.agentProfileNameRequired);
      return;
    }
    if (!_ownerMatchesRead()) {
      setState(() => _formError = l10n.agentSettingsHostIdentityRequired);
      return;
    }

    final profile = AgentLaunchProfile(
      id: widget.existing?.id ?? uuidV4(),
      name: trimmedName,
      agent: _agent,
      selection: _agent == 'dsh' ? _dshSelection : null,
      model: _agent == 'dsh' ? null : _externalModel,
      preset: _agent == 'dsh' ? _dshPreset : null,
    );

    setState(() {
      _saving = true;
      _nameError = null;
      _formError = null;
    });
    try {
      if (!_ownerMatchesRead()) {
        setState(() {
          _saving = false;
          _formError = l10n.agentSettingsHostIdentityRequired;
        });
        return;
      }
      await ref.read(agentLaunchProfilesProvider.notifier).save(profile);
      if (!mounted) return;
      _settled = true;
      showBriefNotice(context, l10n.agentProfileSaved(profile.name));
      Navigator.of(context).pop(profile);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _formError = l10n.agentProfileSaveFailed('$error');
      });
    }
  }

  Future<void> _delete(String hostName) async {
    final existing = widget.existing;
    if (existing == null || _saving || _deleting || !_ownerMatchesRead()) return;
    final l10n = context.l10n;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(l10n.agentProfileDeleteTitle(existing.name)),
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
    if (!_ownerMatchesRead()) {
      setState(() => _formError = l10n.agentSettingsHostIdentityRequired);
      return;
    }

    setState(() {
      _deleting = true;
      _formError = null;
    });
    try {
      await ref.read(agentLaunchProfilesProvider.notifier).remove(existing.id);
      if (!mounted) return;
      _settled = true;
      showBriefNotice(context, l10n.agentProfileDeleted(existing.name));
      Navigator.of(context).pop();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _deleting = false;
        _formError = l10n.agentProfileDeleteFailed('$error');
      });
    }
  }

  /// Builds the deduplicated runtime choices: DSH first, then detected host
  /// external agents (preserving host extras), then discoverable missing CLIs
  /// so users can save pending entries prior to installation.
  List<({String id, AgentConversationAgent? offered, bool discoverablePending})> _runtimeChoices(
    List<AgentConversationAgent>? catalog,
  ) {
    final seen = <String>{'dsh'};
    final choices = <({String id, AgentConversationAgent? offered, bool discoverablePending})>[
      (id: 'dsh', offered: resolveHostCatalogAgent(catalog, 'dsh'), discoverablePending: false),
    ];
    if (catalog != null) {
      for (final agent in catalog) {
        if (!agent.installed || !(agent.chat || agent.cli) || !seen.add(agent.id)) continue;
        choices.add((id: agent.id, offered: agent, discoverablePending: false));
      }
    }
    for (final cliId in knownDiscoverableCliIds) {
      if (seen.add(cliId)) {
        choices.add((id: cliId, offered: null, discoverablePending: true));
      }
    }
    if (seen.add(_agent)) {
      choices.add((id: _agent, offered: null, discoverablePending: false));
    }
    return choices;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);

    final currentHost = ref.watch(activeHostProvider);
    final currentIdentity = ref.watch(verifiedHostPreferenceIdentityProvider);
    final ownerMatches = _ownerIdentity != null && currentHost == _ownerHost && currentIdentity == _ownerIdentity;
    final hostName = activeHostDisplayName(context, ref);

    final catalogAsync = ref.watch(agentConversationCatalogProvider);
    final catalog = catalogAsync.isLoading || catalogAsync.hasError ? null : catalogAsync.value;
    final dshCatalog = ref.watch(currentModelCatalogProvider);
    final presetsAsync = ref.watch(agentPresetsProvider);
    final presets = newChatPresets(presetsAsync.value);

    final runtimes = _runtimeChoices(catalog);
    final selectedExternal = _agent == 'dsh' ? null : resolveHostCatalogAgent(catalog, _agent);
    final selectedExternalModels = selectedExternal == null ? const <String>[] : realModelsForAgent(selectedExternal);

    // DSH model label & staleness check.
    final dshModelMissing =
        _dshSelection != null && dshCatalog != null && !isValidModelSelection(dshCatalog, _dshSelection!);
    final dshModelLabel = _dshSelection == null
        ? l10n.agentProfileModelHostDefault
        : [
            modelShortName(_dshSelection, dshCatalog),
            if (_dshSelection!.reasoningEffort case final effort?) effortLabel(effort),
          ].join(' · ');

    // DSH preset label & availability.
    final resolvedPreset = _dshPreset == null
        ? null
        : presets.where((p) => p.id == _dshPreset && p.broken == null).firstOrNull;
    final dshPresetLabel = _dshPreset == null
        ? l10n.agentProfilePresetHostDefault
        : (resolvedPreset != null ? agentPresetName(resolvedPreset) : _dshPreset!);

    final externalModelMissing =
        _externalModel != null && selectedExternal != null && !selectedExternalModels.contains(_externalModel);

    final canEdit = ownerMatches && !_saving && !_deleting;

    return DiscardGuard(
      listenable: _name,
      isDirty: () => _isDirty,
      child: Stack(
        key: AgentProfileFormPage.pageKey,
        fit: StackFit.expand,
        children: [
          AppPage.list(
            title: _isEdit ? l10n.agentProfileEditTitle : l10n.agentProfileAddTitle,
            subtitle: Text(l10n.agentSettingsHostScopeNote(hostName)),
            children: [
              if (!ownerMatches)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
                  child: Text(
                    l10n.agentSettingsHostIdentityRequired,
                    style: theme.textTheme.bodySmall?.copyWith(color: dsh.warning),
                  ),
                ),
              if (_formError case final error?)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
                  child: Text(
                    error,
                    style: theme.textTheme.bodySmall?.copyWith(color: dsh.danger),
                  ),
                ),
              SettingsSection(
                title: l10n.agentProfileBasicSection,
                children: [
                  FormFieldGroup(
                    children: [
                      FormFieldBlock(
                        label: l10n.agentProfileNameLabel,
                        error: _nameError,
                        child: TextField(
                          key: AgentProfileFormPage.nameFieldKey,
                          controller: _name,
                          enabled: canEdit,
                          textInputAction: TextInputAction.done,
                          decoration: InputDecoration(
                            hintText: l10n.agentProfileNameHint,
                            error: _nameError == null ? null : const SizedBox.shrink(),
                          ),
                          onChanged: (_) {
                            if (_nameError != null || _formError != null) {
                              setState(() {
                                _nameError = null;
                                _formError = null;
                              });
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              SettingsSection(
                title: l10n.agentProfileEngineSection,
                children: [
                  for (final choice in runtimes)
                    ListPageRow(
                      key: AgentProfileFormPage.agentOptionKey(choice.id),
                      leading: AgentBrandMark(agentId: choice.id, size: 22),
                      title: agentDisplayName(choice.id, l10n),
                      badge: choice.id != 'dsh' &&
                              choice.offered == null &&
                              !catalogAsync.isLoading &&
                              !catalogAsync.hasError
                          ? StatusChip(tone: StatusTone.warn, label: l10n.agentSettingsPendingBadge)
                          : null,
                      subtitle: choice.id == 'dsh'
                          ? l10n.agentProfileEngineDshHint
                          : catalogAsync.isLoading
                          ? l10n.agentSettingsCatalogChecking
                          : catalogAsync.hasError
                          ? l10n.agentSettingsCatalogFailed
                          : choice.offered != null
                          ? l10n.agentProfileEngineDetectedHint
                          : choice.discoverablePending
                          ? l10n.agentProfileEnginePendingHint
                          : l10n.agentProfileEngineUnavailableHint,
                      subtitleMaxLines: 2,
                      chevron: false,
                      trailing: _agent == choice.id
                          ? Icon(AppIcons.radioOn, size: 20, color: scheme.primary)
                          : Icon(AppIcons.radioOff, size: 20, color: dsh.textTertiary),
                      onTap: canEdit ? () => _selectAgent(choice.id, catalog) : null,
                    ),
                ],
              ),
              if (_agent == 'dsh')
                SettingsSection(
                  title: l10n.agentProfileDshConfigSection,
                  children: [
                    ListPageRow(
                      key: AgentProfileFormPage.modelRowKey,
                      icon: AppIcons.model,
                      title: l10n.agentProfileModelLabel,
                      value: dshModelLabel,
                      subtitle: dshModelMissing ? l10n.agentProfileModelNotInCatalog(_dshSelection!.model) : null,
                      subtitleColor: dshModelMissing ? dsh.warning : null,
                      subtitleMaxLines: 2,
                      trailing: _dshSelection == null
                          ? null
                          : FormSmallButton(
                              label: l10n.agentProfileModelUseDefault,
                              onPressed: canEdit ? () => setState(() => _dshSelection = null) : null,
                            ),
                      onTap: canEdit ? () => unawaited(_pickDshModel(dshCatalog)) : null,
                    ),
                    ListPageRow(
                      key: AgentProfileFormPage.presetRowKey,
                      icon: _dshPreset == null ? AppIcons.configure : presetIcon(_dshPreset!),
                      title: l10n.agentProfilePresetLabel,
                      value: dshPresetLabel,
                      subtitle: presetsAsync.hasError || (presets.isEmpty && !presetsAsync.isLoading)
                          ? l10n.agentProfilePresetUnavailable
                          : null,
                      subtitleMaxLines: 2,
                      onTap: canEdit && presets.isNotEmpty ? () => unawaited(_pickDshPreset(presets)) : null,
                    ),
                  ],
                )
              else
                SettingsSection(
                  title: l10n.agentProfileExternalConfigSection,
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
                      )
                    else if (selectedExternal != null) ...[
                      if (selectedExternalModels.isNotEmpty)
                        ListPageRow(
                          key: AgentProfileFormPage.modelRowKey,
                          icon: AppIcons.model,
                          title: l10n.agentProfileModelLabel,
                          value: _externalModel ?? l10n.agentProfileModelHostDefault,
                          subtitle: externalModelMissing ? l10n.agentProfileModelNotInCatalog(_externalModel!) : null,
                          subtitleColor: externalModelMissing ? dsh.warning : null,
                          subtitleMaxLines: 2,
                          onTap: canEdit
                              ? () => unawaited(_pickExternalModel(selectedExternal, selectedExternalModels))
                              : null,
                        )
                      else
                        ListPageRow(
                          icon: AppIcons.model,
                          title: l10n.agentProfileModelLabel,
                          subtitle: _externalModel != null
                              ? l10n.agentProfileModelNotInCatalog(_externalModel!)
                              : l10n.agentProfileExternalNoModels(agentDisplayName(_agent, l10n)),
                          subtitleColor: _externalModel != null ? dsh.warning : null,
                          subtitleMaxLines: 2,
                          trailing: _externalModel == null
                              ? null
                              : FormSmallButton(
                                  label: l10n.agentProfileModelUseDefault,
                                  onPressed: canEdit ? () => setState(() => _externalModel = null) : null,
                                ),
                        ),
                    ] else ...[
                      ListPageRow(
                        icon: AppIcons.info,
                        title: l10n.agentProfileExternalPendingTitle(agentDisplayName(_agent, l10n), hostName),
                        titleMaxLines: 2,
                        subtitle: l10n.agentProfileExternalPendingBody,
                        subtitleMaxLines: 3,
                      ),
                      if (_externalModel != null)
                        ListPageRow(
                          icon: AppIcons.model,
                          title: l10n.agentProfileModelLabel,
                          value: _externalModel,
                          trailing: FormSmallButton(
                            label: l10n.agentProfileModelUseDefault,
                            onPressed: canEdit ? () => setState(() => _externalModel = null) : null,
                          ),
                        ),
                      ListPageRow(
                        key: AgentProfileFormPage.pendingSetupButtonKey,
                        icon: AppIcons.configure,
                        title: l10n.agentProfileExternalPendingSetupAction,
                        onTap: ownerMatches
                            ? () => unawaited(
                                showAgentCliSetupSheet(
                                  context,
                                  agentId: _agent,
                                  profile: widget.existing,
                                ),
                              )
                            : null,
                      ),
                    ],
                  ],
                ),
              if (_isEdit)
                SettingsSection(
                  children: [
                    ListPageRow(
                      key: AgentProfileFormPage.deleteButtonKey,
                      icon: AppIcons.delete,
                      title: l10n.agentProfileDeleteAction,
                      danger: true,
                      chevron: false,
                      onTap: canEdit ? () => unawaited(_delete(hostName)) : null,
                    ),
                  ],
                ),
              const SizedBox(height: FormBottomBar.height),
            ],
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: FormBottomBar(
              child: FilledButton(
                key: AgentProfileFormPage.saveButtonKey,
                onPressed: canEdit ? () => unawaited(_save()) : null,
                style: FilledButton.styleFrom(minimumSize: const Size(double.infinity, 48)),
                child: _saving
                    ? SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2, color: scheme.onPrimary),
                      )
                    : Text(l10n.commonSave),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
