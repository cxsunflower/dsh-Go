// Shared compact host-global activity count badge and multi-agent menu button
// helpers used across the sidebar bell, native ChatHeader menu, AdaptiveRail
// menu, and external chat/CLI drawer menu.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/agent_conversations_state.dart' show agentConversationCatalogProvider;
import '../../agents/agent_workbench_host.dart' show AgentWorkbenchScope;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../adaptive/adaptive_scaffold.dart' show AdaptiveChrome;
import 'agent_activity_view.dart' show agentActivityCountProvider;

/// Compact count pill capped visually at `99+` and hidden when [count] <= 0.
///
/// Wrapped in [IgnorePointer] and [ExcludeSemantics] so it never steals taps
/// from its host button and lets the button announce the exact uncapped count.
class ActivityCountBadge extends StatelessWidget {
  const ActivityCountBadge({super.key, required this.count});

  final int count;

  static String formatCount(int count) => count > 99 ? '99+' : '$count';

  @override
  Widget build(BuildContext context) {
    if (count <= 0) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final display = formatCount(count);
    return IgnorePointer(
      child: ExcludeSemantics(
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 16, minHeight: 16, maxHeight: 16),
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: scheme.primary,
              shape: const StadiumBorder(),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4.5),
              child: Center(
                widthFactor: 1,
                child: Text(
                  display,
                  maxLines: 1,
                  softWrap: false,
                  textScaler: TextScaler.noScaling,
                  style: AppType.tabular(
                    Theme.of(context).textTheme.labelSmall!.copyWith(
                      fontSize: 10.5,
                      height: 1,
                      fontWeight: FontWeight.w700,
                      color: scheme.onPrimary,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Accessible label combining a menu button's [baseLabel] with the uncapped
/// actionable activity [count] when positive.
String menuActivitySemanticLabel(L10n l10n, String baseLabel, int count) {
  if (count <= 0) return baseLabel;
  return '$baseLabel${l10n.shellSemanticsSeparator}${l10n.sidebarNavActivityWithCount(count)}';
}

/// Watches the host-global deduplicated [agentActivityCountProvider] only when
/// multi-agent support is established on the active host.
///
/// On legacy/native-only hosts (`catalog == null`) or standalone native widget
/// trees without an active workbench/adaptive shell, this skips instantiating
/// the full activity snapshot and avoids extra agent RPCs.
int watchMultiAgentMenuActivityCount(
  BuildContext context,
  WidgetRef ref, {
  bool inAdaptiveChrome = false,
  bool assumeMultiAgent = false,
}) {
  final hasShellGate =
      assumeMultiAgent ||
      AgentWorkbenchScope.of(context) ||
      (inAdaptiveChrome && AdaptiveChrome.maybeOf(context) != null);
  if (!hasShellGate && !ref.exists(agentConversationCatalogProvider)) {
    return 0;
  }
  final hasAgents = ref.watch(
    agentConversationCatalogProvider.select((a) => !a.isLoading && !a.hasError && a.value != null),
  );
  if (!hasAgents) return 0;
  final raw = ref.watch(agentActivityCountProvider);
  return raw > 0 ? raw : 0;
}

/// 44dp circular chrome-glass drawer menu button for external agent chat/CLI
/// headers, displaying the shared host-global activity badge.
class ExternalDrawerMenuButton extends ConsumerWidget {
  const ExternalDrawerMenuButton({
    super.key,
    required this.onOpenDrawer,
  });

  final VoidCallback onOpenDrawer;

  static const size = 44.0;
  static const activityBadgeKey = ValueKey<String>('agent-conv-drawer-activity-badge');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final colors = Theme.of(context).colorScheme;
    final count = watchMultiAgentMenuActivityCount(context, ref, assumeMultiAgent: true);
    final label = menuActivitySemanticLabel(l10n, l10n.agentConvOpenDrawer, count);

    return Semantics(
      container: true,
      button: true,
      enabled: true,
      label: label,
      onTap: onOpenDrawer,
      excludeSemantics: true,
      child: Tooltip(
        message: label,
        child: SizedBox.square(
          dimension: size,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(
                child: GlassSurface(
                  tier: GlassTier.chrome,
                  circle: true,
                  grouped: true,
                  onTap: onOpenDrawer,
                  child: Center(child: Icon(AppIcons.menu, size: 20, color: colors.onSurface)),
                ),
              ),
              if (count > 0)
                Positioned(
                  top: -3,
                  right: -4,
                  child: ActivityCountBadge(key: activityBadgeKey, count: count),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
