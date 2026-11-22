// Shared workbench host mounted in HomeShell and respected by standalone
// ChatScreen without duplicating chrome or pushing an extra route.
//
// When no agent workbench tabs are open (`tabs.isEmpty`) and no external tab
// is active, renders [nativeChild] directly with zero layout overhead so
// legacy hosts and existing ChatScreen / HomeShell geometry stay untouched.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/agent_conversations_state.dart';
import '../wallpaper/wallpaper_backdrop.dart';
import 'agent_conversation_tab_bar.dart';
import 'agent_conversation_view.dart';
import 'agent_launch_sheet.dart';

/// Marks that an ancestor ([HomeShell]) already mounts [AgentWorkbenchHost],
/// so a nested [ChatScreen] does not duplicate [AgentConversationTabBar] or
/// external tab switching.
class AgentWorkbenchScope extends InheritedWidget {
  const AgentWorkbenchScope({super.key, required super.child});

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AgentWorkbenchScope>() != null;

  @override
  bool updateShouldNotify(AgentWorkbenchScope oldWidget) => false;
}

/// Hosts [AgentConversationTabBar] above the active conversation surface:
/// either [AgentConversationView] for an external agent tab or [nativeChild]
/// for native DSH.
class AgentWorkbenchHost extends ConsumerWidget {
  const AgentWorkbenchHost({
    super.key,
    required this.nativeChild,
    this.onOpenDrawer,
    this.backdrop = false,
  });

  final Widget nativeChild;
  final VoidCallback? onOpenDrawer;

  /// Paint [WallpaperBackdrop] + transparent [Scaffold] around the host when
  /// mounted standalone (outside [HomeShell]).
  final bool backdrop;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Keep the autoDispose catalog warm while switching between native DSH and
    // external tabs so tapping + or NewChatButton never drops back to loading.
    ref.watch(agentConversationCatalogProvider);
    final workbench = ref.watch(agentWorkbenchProvider);
    final activeTab = workbench.activeTab;
    final externalTab = isExternalAgentTab(activeTab) ? activeTab : null;
    final hasTabs = workbench.tabs.isNotEmpty;

    final Widget content = externalTab != null
        ? AgentConversationView(
            key: ValueKey('agent-conv-${externalTab.key}'),
            tab: externalTab,
            onOpenDrawer: onOpenDrawer,
          )
        : nativeChild;

    final Widget body = !hasTabs
        ? content
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SafeArea(
                bottom: false,
                child: AgentConversationTabBar(
                  onNew: () => unawaited(openNewConversationEntry(context, ref)),
                ),
              ),
              Expanded(
                child: MediaQuery.removePadding(
                  context: context,
                  removeTop: true,
                  child: content,
                ),
              ),
            ],
          );

    final Widget framed = backdrop && (hasTabs || externalTab != null)
        ? WallpaperBackdrop(
            child: Scaffold(
              backgroundColor: Colors.transparent,
              resizeToAvoidBottomInset: false,
              body: body,
            ),
          )
        : body;

    return AgentWorkbenchScope(child: framed);
  }
}
