// Host- and identity-scoped navigation state and header for the left sidebar:
// extends the existing Open / History view selector with a discoverable
// Projects entry and pairs it with a 48dp Activity bell toggle that restores
// the prior Conversations (Open or History) or Projects choice when toggled off.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/l10n.dart';
import '../../../state/hosts_state.dart';
import '../../../state/read_list_identity.dart';
import '../../common/segmented_pill.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'agent_activity_view.dart' show agentActivityCountProvider;
import 'agent_sidebar_widgets.dart' show AgentSidebarMode, AgentSidebarModeBar, agentSidebarModeProvider;

/// Primary view of the multi-agent sidebar when Activity is not active.
enum SidebarPrimaryView { conversations, projects }

/// Active navigation state of the sidebar for the current host and identity.
@immutable
class SidebarNavigationState {
  const SidebarNavigationState({
    this.primary = SidebarPrimaryView.conversations,
    this.activityOpen = false,
  });

  final SidebarPrimaryView primary;
  final bool activityOpen;

  bool get showingActivity => activityOpen;
  bool get showingProjects => !activityOpen && primary == SidebarPrimaryView.projects;
  bool get showingConversations => !activityOpen && primary == SidebarPrimaryView.conversations;

  @override
  bool operator ==(Object other) =>
      other is SidebarNavigationState && primary == other.primary && activityOpen == other.activityOpen;

  @override
  int get hashCode => Object.hash(primary, activityOpen);
}

/// Manages [SidebarNavigationState] scoped to the active host and verified
/// read-list identity so switching hosts or identities always returns to the
/// default conversations view.
class SidebarNavigationController extends Notifier<SidebarNavigationState> {
  @override
  SidebarNavigationState build() {
    ref.watch(activeHostProvider);
    ref.watch(readListIdentityProvider);
    return const SidebarNavigationState();
  }

  void selectPrimary(SidebarPrimaryView view) {
    if (state.primary == view && !state.activityOpen) return;
    state = SidebarNavigationState(primary: view, activityOpen: false);
  }

  void toggleActivity() {
    state = SidebarNavigationState(primary: state.primary, activityOpen: !state.activityOpen);
  }

  void openActivity() {
    if (state.activityOpen) return;
    state = SidebarNavigationState(primary: state.primary, activityOpen: true);
  }

  void closeActivity() {
    if (!state.activityOpen) return;
    state = SidebarNavigationState(primary: state.primary, activityOpen: false);
  }
}

final sidebarNavigationProvider = NotifierProvider<SidebarNavigationController, SidebarNavigationState>(
  SidebarNavigationController.new,
);

/// Native dsh-Go sidebar navigation row: Open / History / Projects selector
/// beside a 48dp Activity bell toggle with a live count badge.
class SidebarNavigationHeader extends ConsumerWidget {
  const SidebarNavigationHeader({super.key});

  static const headerKey = ValueKey<String>('sidebar-navigation-header');
  static const openKey = ValueKey<String>('sidebar-nav-open');
  static const historyKey = ValueKey<String>('sidebar-nav-history');
  static const projectsKey = ValueKey<String>('sidebar-nav-projects');
  static const activityBellKey = ValueKey<String>('sidebar-nav-activity-bell');
  static const activityBadgeKey = ValueKey<String>('sidebar-nav-activity-badge');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final nav = ref.watch(sidebarNavigationProvider);
    final mode = ref.watch(agentSidebarModeProvider);
    final rawCount = ref.watch(agentActivityCountProvider);
    final count = rawCount > 0 ? rawCount : 0;
    final navController = ref.read(sidebarNavigationProvider.notifier);
    final modeController = ref.read(agentSidebarModeProvider.notifier);

    final int? selectedIndex;
    if (nav.activityOpen) {
      selectedIndex = null;
    } else if (nav.primary == SidebarPrimaryView.projects) {
      selectedIndex = 2;
    } else if (mode == AgentSidebarMode.history) {
      selectedIndex = 1;
    } else {
      selectedIndex = 0;
    }

    return Padding(
      key: headerKey,
      // Pill left edge sits on the drawer's 10dp grid; the bell's 36dp visual
      // circle inside its 48dp hit target lands its right edge on the 10dp
      // right grid (4dp padding + 6dp inset) with an 8dp visual gap (2dp + 6dp).
      padding: const EdgeInsets.fromLTRB(10, 0, 4, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: _SidebarViewSelector(
              key: AgentSidebarModeBar.barKey,
              selectedIndex: selectedIndex,
              segments: [
                (
                  openKey,
                  l10n.agentSidebarTabOpen,
                  () {
                    HapticFeedback.selectionClick();
                    modeController.set(AgentSidebarMode.open);
                    navController.selectPrimary(SidebarPrimaryView.conversations);
                  },
                ),
                (
                  historyKey,
                  l10n.agentSidebarTabHistory,
                  () {
                    HapticFeedback.selectionClick();
                    modeController.set(AgentSidebarMode.history);
                    navController.selectPrimary(SidebarPrimaryView.conversations);
                  },
                ),
                (
                  projectsKey,
                  l10n.sidebarNavProjects,
                  () {
                    HapticFeedback.selectionClick();
                    navController.selectPrimary(SidebarPrimaryView.projects);
                  },
                ),
              ],
            ),
          ),
          const SizedBox(width: 2),
          _ActivityBellButton(
            active: nav.activityOpen,
            count: count,
            onTap: () {
              HapticFeedback.selectionClick();
              navController.toggleActivity();
            },
          ),
        ],
      ),
    );
  }
}

/// Three-option capsule selector styled identically to [SegmentedPill], with
/// support for an unselected state (`selectedIndex == null`) while Activity is
/// open.
class _SidebarViewSelector extends StatelessWidget {
  const _SidebarViewSelector({
    super.key,
    required this.selectedIndex,
    required this.segments,
  });

  final int? selectedIndex;
  final List<(Key, String, VoidCallback)> segments;

  static const _minHeight = 36.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final track = dark ? Colors.white.withValues(alpha: 0.07) : colors.onSurface.withValues(alpha: 0.06);
    final thumb = dark ? Colors.white.withValues(alpha: 0.2) : Colors.white;
    final style = SegmentedPill.labelStyle(context);
    final height = math.max(
      _minHeight,
      MediaQuery.textScalerOf(context).scale(style.fontSize!) * style.height! + 2 * SegmentedPill.inset + 14,
    );
    final moveDuration = AppMotion.of(context, AppMotion.standard);
    final quick = AppMotion.of(context, AppMotion.quick);

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final segmentWidth = math.max(0.0, (width - 2 * SegmentedPill.inset) / segments.length);
        final thumbStart = SegmentedPill.inset + (selectedIndex ?? 0) * segmentWidth;

        return Container(
          width: width,
          height: height,
          decoration: ShapeDecoration(color: track, shape: const StadiumBorder()),
          child: Stack(
            children: [
              AnimatedPositionedDirectional(
                duration: moveDuration,
                curve: AppMotion.std,
                start: thumbStart,
                top: SegmentedPill.inset,
                bottom: SegmentedPill.inset,
                width: segmentWidth,
                child: AnimatedOpacity(
                  duration: quick,
                  opacity: selectedIndex == null ? 0 : 1,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: thumb,
                      shape: const StadiumBorder(),
                      shadows: dark
                          ? null
                          : [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.08),
                                blurRadius: 6,
                                offset: const Offset(0, 1),
                              ),
                            ],
                    ),
                  ),
                ),
              ),
              Row(
                children: [
                  for (var i = 0; i < segments.length; i++)
                    Expanded(
                      child: Semantics(
                        key: segments[i].$1,
                        button: true,
                        selected: selectedIndex == i,
                        inMutuallyExclusiveGroup: true,
                        label: segments[i].$2,
                        onTap: segments[i].$3,
                        excludeSemantics: true,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: segments[i].$3,
                          child: Center(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 4),
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: AnimatedDefaultTextStyle(
                                  duration: quick,
                                  style: style.copyWith(
                                    fontWeight: selectedIndex == i ? FontWeight.w600 : FontWeight.w500,
                                    color: selectedIndex == i ? colors.onSurface : colors.onSurfaceVariant,
                                  ),
                                  child: Text(segments[i].$2, maxLines: 1, softWrap: false),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 48dp Activity bell toggle with a real bell glyph, toggled state, accessible
/// uncapped count label, and a visual badge capped at `99+` (hidden at zero).
class _ActivityBellButton extends StatelessWidget {
  const _ActivityBellButton({
    required this.active,
    required this.count,
    required this.onTap,
  });

  final bool active;
  final int count;
  final VoidCallback onTap;

  static const targetSize = 48.0;
  static const circleSize = 36.0;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final track = dark ? Colors.white.withValues(alpha: 0.07) : scheme.onSurface.withValues(alpha: 0.06);
    final activeFill = scheme.primary.withValues(alpha: dark ? 0.22 : 0.12);
    final semanticLabel = count > 0 ? l10n.sidebarNavActivityWithCount(count) : l10n.sidebarNavActivity;

    return Tooltip(
      message: semanticLabel,
      child: Semantics(
        key: SidebarNavigationHeader.activityBellKey,
        button: true,
        toggled: active,
        label: semanticLabel,
        onTap: onTap,
        excludeSemantics: true,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: onTap,
            customBorder: const CircleBorder(),
            child: SizedBox.square(
              dimension: targetSize,
              child: Center(
                child: Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.center,
                  children: [
                    AnimatedContainer(
                      duration: AppMotion.of(context, AppMotion.quick),
                      width: circleSize,
                      height: circleSize,
                      decoration: ShapeDecoration(
                        color: active ? activeFill : track,
                        shape: const CircleBorder(),
                      ),
                      child: Center(
                        child: Icon(
                          active ? AppIcons.notificationsOn : AppIcons.notifications,
                          size: 20,
                          color: active
                              ? scheme.primary
                              : count > 0
                                  ? scheme.onSurface
                                  : scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (count > 0)
                      Positioned(
                        top: -3,
                        right: -5,
                        child: _ActivityCountBadge(
                          key: SidebarNavigationHeader.activityBadgeKey,
                          count: count,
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

class _ActivityCountBadge extends StatelessWidget {
  const _ActivityCountBadge({super.key, required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final display = count > 99 ? '99+' : '$count';
    return ConstrainedBox(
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
    );
  }
}
