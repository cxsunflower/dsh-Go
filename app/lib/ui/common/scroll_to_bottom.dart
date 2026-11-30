// Shared scroll-to-bottom UI and bottom-pinned centered CustomScrollView
// primitives reused by both native `ChatList` and external
// `ProviderTranscriptListView`.

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// Native DSH 44dp chrome-glass circular jump-to-bottom control with
/// [AppIcons.scrollToBottom] and an optional primary new-output dot.
class JumpToBottomCircle extends StatelessWidget {
  const JumpToBottomCircle({
    super.key,
    required this.hasNew,
    required this.onTap,
    this.newOutputKey,
    this.size = defaultSize,
  });

  static const defaultSize = 44.0;

  final ValueListenable<bool> hasNew;
  final VoidCallback onTap;
  final Key? newOutputKey;
  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final quick = AppMotion.of(context, AppMotion.quick);
    final fluid = AppMotion.fluid(context);

    return SizedBox.square(
      dimension: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: GlassSurface(
              tier: GlassTier.chrome,
              // Floating over scrolling/streaming rows: avoid per-frame backdrop sampling.
              blur: false,
              circle: true,
              onTap: onTap,
              child: Center(child: Icon(AppIcons.scrollToBottom, size: 22, color: colors.onSurface)),
            ),
          ),
          // Badge center sits on the 45° edge of the circle (22 * (1 - cos45°) ≈ 6.4).
          Positioned(
            top: 2,
            right: 2,
            child: ValueListenableBuilder<bool>(
              valueListenable: hasNew,
              builder: (context, fresh, _) => AnimatedScale(
                scale: fresh ? 1 : 0,
                duration: fluid && fresh ? AppMotion.popCurve.duration : quick,
                curve: fluid && fresh ? AppMotion.popCurve : AppMotion.std,
                child: Container(
                  key: fresh ? newOutputKey : null,
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    color: colors.primary,
                    shape: BoxShape.circle,
                    border: Border.all(color: colors.surface, width: 1.5),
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

/// Bottom-pinned scroll physics: when following and already resting at the
/// trailing edge, keeps the viewport aligned with `newPosition.maxScrollExtent`
/// in the same layout pass without interfering with drags or flings.
class FollowBottomScrollPhysics extends ScrollPhysics {
  const FollowBottomScrollPhysics(this.follows, {this.glides, super.parent});

  final bool Function() follows;

  /// Optional fluid-glide predicate: when true and content grew taller, leaves
  /// the catch-up to the glide ticker while still snapping shorter content
  /// immediately so no trailing gap opens.
  final bool Function()? glides;

  @override
  FollowBottomScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      FollowBottomScrollPhysics(follows, glides: glides, parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    final adjusted = super.adjustPositionForNewDimensions(
      oldPosition: oldPosition,
      newPosition: newPosition,
      isScrolling: isScrolling,
      velocity: velocity,
    );
    if (isScrolling || velocity != 0 || !follows()) return adjusted;
    final at = newPosition.pixels > oldPosition.pixels ? newPosition.pixels : oldPosition.pixels;
    final gliding = glides?.call() ?? false;
    if (oldPosition.maxScrollExtent - at > 1 && !gliding) return adjusted;
    if (gliding && newPosition.maxScrollExtent >= at) return adjusted;
    return newPosition.maxScrollExtent;
  }
}

/// Layout-pass scroll offset adjustment callback invoked after leading/trailing
/// bounds are finalized.
typedef TopBoundedLayoutAdjustment =
    double Function(double minScrollExtent, double maxScrollExtent, double pixels, bool hasContentDimensions);

/// Centered-viewport [ScrollController] that removes Flutter's artificial
/// leading gap for short reverse segments via [leadingBoundary] and supports
/// layout-pass anchor/initial corrections without canceling active drags.
class TopBoundedScrollController extends ScrollController {
  TopBoundedScrollController({
    required this.leadingBoundary,
    this.beforeLeadingAdjustment,
    this.afterBoundsAdjustment,
    this.autoSnapInitialToBottom = false,
  });

  final double? Function() leadingBoundary;
  final double Function()? beforeLeadingAdjustment;
  final TopBoundedLayoutAdjustment? afterBoundsAdjustment;
  final bool autoSnapInitialToBottom;

  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics, ScrollContext context, ScrollPosition? oldPosition) =>
      _TopBoundedScrollPosition(
        leadingBoundary: leadingBoundary,
        beforeLeadingAdjustment: beforeLeadingAdjustment,
        afterBoundsAdjustment: afterBoundsAdjustment,
        autoSnapInitialToBottom: autoSnapInitialToBottom,
        physics: physics,
        context: context,
        initialPixels: initialScrollOffset,
        keepScrollOffset: keepScrollOffset,
        oldPosition: oldPosition,
        debugLabel: debugLabel,
      );
}

class _TopBoundedScrollPosition extends ScrollPositionWithSingleContext {
  _TopBoundedScrollPosition({
    required this.leadingBoundary,
    required this.beforeLeadingAdjustment,
    required this.afterBoundsAdjustment,
    required this.autoSnapInitialToBottom,
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  final double? Function() leadingBoundary;
  final double Function()? beforeLeadingAdjustment;
  final TopBoundedLayoutAdjustment? afterBoundsAdjustment;
  final bool autoSnapInitialToBottom;

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final preCorrection = beforeLeadingAdjustment?.call() ?? 0;
    if (preCorrection.abs() > precisionErrorTolerance) {
      correctBy(preCorrection);
      return false;
    }
    if (minScrollExtent == 0) {
      final leading = leadingBoundary();
      if (leading != null && leading.isFinite && leading > 0) {
        minScrollExtent = leading;
        maxScrollExtent = math.max(leading, maxScrollExtent);
      }
    }
    if (afterBoundsAdjustment case final adjust?) {
      final hadDimensions = hasContentDimensions;
      final currentPixels = hasPixels ? pixels : 0.0;
      final delta = adjust(minScrollExtent, maxScrollExtent, currentPixels, hadDimensions);
      if (delta.abs() > precisionErrorTolerance) {
        final target = (currentPixels + delta).clamp(minScrollExtent, maxScrollExtent);
        if (!hadDimensions) {
          if (target != currentPixels) {
            correctPixels(target);
            return false;
          }
        } else {
          final applied = target - currentPixels;
          if (applied.abs() > precisionErrorTolerance) {
            correctBy(applied);
            return false;
          }
        }
      }
    } else if (autoSnapInitialToBottom && (!hasContentDimensions || minScrollExtent == maxScrollExtent)) {
      final initial = hasContentDimensions ? pixels.clamp(minScrollExtent, maxScrollExtent) : maxScrollExtent;
      if (initial != pixels) {
        correctPixels(initial);
        return false;
      }
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}
