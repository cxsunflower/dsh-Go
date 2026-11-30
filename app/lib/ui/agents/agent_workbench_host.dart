// Shared workbench host mounted in HomeShell and respected by standalone
// ChatScreen without duplicating chrome or pushing an extra route.
//
// Renders [AgentConversationView] when an external agent tab is active, or
// [nativeChild] directly with zero layout overhead and untouched status-bar
// safe area when native DSH is active.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/agent_conversations_state.dart';
import '../wallpaper/wallpaper_backdrop.dart';
import 'agent_conversation_view.dart';
import 'agent_launch_sheet.dart';

/// Marks that an ancestor ([HomeShell]) already mounts [AgentWorkbenchHost],
/// so a nested [ChatScreen] does not duplicate external tab switching.
class AgentWorkbenchScope extends InheritedWidget {
  const AgentWorkbenchScope({super.key, required super.child});

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AgentWorkbenchScope>() != null;

  @override
  bool updateShouldNotify(AgentWorkbenchScope oldWidget) => false;
}

/// Hosts the active conversation surface: either [AgentConversationView] for
/// an external agent tab or [nativeChild] for native DSH.
class AgentWorkbenchHost extends ConsumerWidget {
  const AgentWorkbenchHost({
    super.key,
    required this.nativeChild,
    this.onOpenDrawer,
    this.backdrop = false,
  });

  final Widget nativeChild;
  final VoidCallback? onOpenDrawer;

  /// Paint [WallpaperBackdrop] around the external surface when mounted
  /// standalone (outside [HomeShell]).
  final bool backdrop;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Keep the autoDispose catalog warm while switching between native DSH and
    // external tabs so tapping + or NewChatButton never drops back to loading.
    ref.watch(agentConversationCatalogProvider);
    final activeTab = ref.watch(agentWorkbenchProvider.select((s) => s.activeTab));
    final externalTab = isExternalAgentTab(activeTab) ? activeTab : null;

    final Widget content = externalTab != null
        ? AgentConversationView(
            key: ValueKey('agent-conv-${externalTab.key}'),
            tab: externalTab,
            onOpenDrawer: onOpenDrawer,
          )
        : nativeChild;

    final Widget framed = backdrop && externalTab != null ? WallpaperBackdrop(child: content) : content;

    return AgentWorkbenchScope(child: framed);
  }
}
