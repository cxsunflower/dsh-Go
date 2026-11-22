import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_conversations_state.dart';
import 'agent_launch_profiles.dart';
import 'features_state.dart' show agentPresetsProvider;
import 'models_state.dart' show currentModelCatalogProvider, isValidModelSelection;
import 'new_chat_modes.dart';
import 'sessions_state.dart';
import 'workspaces_state.dart';

/// Model picks from the current host's workbench, including restored drafts.
class DshDraftModelsController extends Notifier<Map<String, ModelSelection>> {
  @override
  Map<String, ModelSelection> build() =>
      Map.unmodifiable({for (final tab in ref.watch(agentWorkbenchProvider).tabs) tab.key: ?tab.draftModel});

  void select(String tabKey, ModelSelection? selection) =>
      ref.read(agentWorkbenchProvider.notifier).setNativeDraftModel(tabKey, selection);

  void clear(String tabKey) => select(tabKey, null);
}

final dshDraftModelsProvider = NotifierProvider<DshDraftModelsController, Map<String, ModelSelection>>(
  DshDraftModelsController.new,
);

/// Resolves the actual surface (`'chat'` or `'cli'`) supported by [agent] for
/// the user's [preferred] selection.
String resolveLaunchSurface(AgentConversationAgent agent, String preferred) {
  if (preferred == 'cli') {
    if (agent.cli) return 'cli';
    if (agent.chat) return 'chat';
    return 'cli';
  }
  if (agent.chat) return 'chat';
  if (agent.cli) return 'cli';
  return 'chat';
}

/// Real host-reported model choices for [agent], deduplicated in host order.
/// Never invents models when the host reports none.
List<String> realModelsForAgent(AgentConversationAgent agent) {
  final out = <String>[];
  final seen = <String>{};
  void add(String? raw) {
    final value = raw?.trim();
    if (value == null || value.isEmpty || !seen.add(value)) return;
    out.add(value);
  }

  for (final model in agent.models) {
    add(model);
  }
  add(agent.model);
  return out;
}

/// Workspace captured by the draft, including its registry membership.
Workspace? readLaunchWorkspace(WidgetRef ref, {Workspace? workspace}) {
  return workspace ?? ref.read(selectedWorkspaceProvider) ?? ref.read(recentWorkspaceForNewChatProvider);
}

/// The saved configuration is unavailable on the current host.
class AgentLaunchProfileUnavailable implements Exception {
  const AgentLaunchProfileUnavailable();
}

/// Opens the same workbench draft as a regular launch. The first send creates
/// the real session, applying any native preset and model on that tab.
String startAgentLaunchProfile(
  WidgetRef ref,
  AgentLaunchProfile profile, {
  Workspace? workspace,
  String surface = 'chat',
}) {
  final AgentConversationAgent agent;
  final String? model;
  if (profile.agent == 'dsh') {
    // Native chat also exists on hosts without the agent-conversation API.
    if (profile.selection case final selection?) {
      final catalog = ref.read(currentModelCatalogProvider);
      if (catalog != null && !isValidModelSelection(catalog, selection)) throw const AgentLaunchProfileUnavailable();
    }
    if (profile.preset case final preset?) {
      final catalog = ref.read(agentPresetsProvider);
      final presets = catalog.isLoading || catalog.hasError ? null : catalog.value;
      if (hiddenNewChatPresets.contains(preset) ||
          presets != null && !presets.any((p) => p.id == preset && p.broken == null)) {
        throw const AgentLaunchProfileUnavailable();
      }
    }
    agent = const AgentConversationAgent(id: 'dsh');
    model = profile.selection?.model;
  } else {
    final catalog = ref.read(agentConversationCatalogProvider);
    // Riverpod can retain the previous host's value during a reload.
    final offered = catalog.isLoading || catalog.hasError
        ? null
        : catalog.value?.where((entry) => entry.id == profile.agent).firstOrNull;
    if (offered == null || !(offered.chat || offered.cli)) throw const AgentLaunchProfileUnavailable();
    final models = realModelsForAgent(offered);
    if (profile.model != null && !models.contains(profile.model)) throw const AgentLaunchProfileUnavailable();
    agent = offered;
    model = profile.model ?? (models.contains(agent.model?.trim()) ? agent.model!.trim() : models.firstOrNull);
  }

  return ref
      .read(agentWorkbenchProvider.notifier)
      .newDraft(
        agent,
        displayName: profile.name,
        model: model,
        draftModel: profile.selection,
        draftPreset: profile.preset,
        surface: resolveLaunchSurface(agent, surface),
        workspace: readLaunchWorkspace(ref, workspace: workspace),
      );
}
