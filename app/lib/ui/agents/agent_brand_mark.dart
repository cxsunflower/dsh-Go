// Shared offline provider identity mark for the mixed-agent workbench,
// drawer, history, launch roster, and collaboration views.
//
// - DSH, Claude Code, Codex, and Antigravity render their bundled first-party
//   PNG logos without artificial tinting, color filters, or aspect distortion,
//   optically normalized to share the same visual footprint despite differing
//   internal PNG padding.
// - DSH uses bundled transparent rasters rendered from the project's official
//   `glyph-light.svg` and `glyph-dark.svg` masters (`dsh-light.png` /
//   `dsh-dark.png`), selected by the immediate surface brightness so the mark
//   renders reliably on Android glass/sheet surfaces without touching the
//   vector `BrandMark` used elsewhere in the app.
// - Unknown host-advertised providers render distinguishing neutral uppercase
//   initials (preserving identity when two unknown providers share a title
//   without adjacent provider text), falling back to a neutral bot glyph only
//   when the id is blank.

import 'package:flutter/material.dart';

import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'provider_theme.dart';

/// Offline brand identity mark for a mixed-agent provider.
class AgentBrandMark extends StatelessWidget {
  const AgentBrandMark({
    super.key,
    required this.agentId,
    this.size = 20,
    this.framed = false,
    this.surfaceBrightness,
    this.unknownColor,
    this.semanticLabel,
  });

  /// Provider identifier (e.g. `dsh`, `claude`, `codex`, `antigravity`, or an
  /// unknown host-advertised agent id).
  final String agentId;

  /// Outer square footprint in logical pixels.
  final double size;

  /// Whether to render inside a squircle tile (used for headers, avatars, and
  /// draft hero states).
  final bool framed;

  /// Brightness of the immediate surface behind this mark when it differs from
  /// `Theme.of(context).brightness` (for example, an inverted selected filter
  /// capsule). Picks `dsh-light.png` vs `dsh-dark.png` and subtle neutral frame
  /// fills without artificially recoloring PNG logos.
  final Brightness? surfaceBrightness;

  /// Foreground color for neutral unknown-provider fallbacks.
  final Color? unknownColor;

  /// Optional accessibility label. Leave `null` (decorative) whenever adjacent
  /// visible text or an enclosing row's `Semantics` already names the provider.
  final String? semanticLabel;

  static const dshLightAsset = 'assets/brand/agents/dsh-light.png';
  static const dshDarkAsset = 'assets/brand/agents/dsh-dark.png';
  static const claudeAsset = 'assets/brand/agents/claude.png';
  static const codexAsset = 'assets/brand/agents/codex.png';
  static const antigravityAsset = 'assets/brand/agents/antigravity.png';
  static const geminiCliAsset = 'assets/brand/agents/gemini-cli.png';
  static const opencodeLightAsset = 'assets/brand/agents/opencode-light.png';
  static const opencodeDarkAsset = 'assets/brand/agents/opencode-dark.png';

  static String _normalizeId(String raw) => raw.toLowerCase().trim();

  /// Bundled asset path for first-party PNG marks, or `null` for unknown
  /// providers. For DSH and OpenCode, chooses dark-surface vs light-surface
  /// rasters based on [brightness].
  static String? assetPathFor(String agentId, {Brightness brightness = Brightness.light}) {
    final parsed = CollaborationAgent.tryParse(agentId);
    if (parsed != null) {
      return switch (parsed) {
        CollaborationAgent.dsh => brightness == Brightness.dark ? dshDarkAsset : dshLightAsset,
        CollaborationAgent.claude => claudeAsset,
        CollaborationAgent.codex => codexAsset,
        CollaborationAgent.antigravity => antigravityAsset,
      };
    }
    return switch (_normalizeId(agentId)) {
      'gemini' || 'gemini-cli' || 'gemini_cli' => geminiCliAsset,
      'opencode' => brightness == Brightness.dark ? opencodeDarkAsset : opencodeLightAsset,
      _ => null,
    };
  }

  /// Measured opaque width/height fill ratio of each bundled PNG so all marks
  /// share the same optical footprint without stretching or clipping.
  ///
  /// - `dsh-light.png` / `dsh-dark.png` (256x245): opaque bbox fills 1.000.
  /// - `claude.png` (160x160): opaque bbox fills 1.000 of canvas.
  /// - `codex.png` (104x104): opaque bbox fills 0.885 of canvas.
  /// - `antigravity.png` (256x256): opaque bbox fills 0.770 of canvas (has
  ///   ~11.5-14.5% transparent internal padding on every side).
  /// - `gemini-cli.png` (1645x1645): opaque bbox fills 1.000 of canvas.
  /// - `opencode-light.png` / `opencode-dark.png` (480x600): opaque bbox fills
  ///   1.000 of canvas height under [BoxFit.contain].
  static double _pngOpticalFill(String asset) => switch (asset) {
    codexAsset => 0.885,
    antigravityAsset => 0.770,
    _ => 1.0,
  };

  /// Target visible ink span inside the outer square box.
  static const _inlineOpticalTarget = 0.84;
  static const _framedOpticalTarget = 0.74;

  /// Neutral 1-2 grapheme-cluster uppercase initials for an unknown provider id,
  /// or `null` when [agentId] is blank. Uses [StringCharacters] so surrogate
  /// pairs and multi-codepoint emoji/grapheme clusters are never split.
  static String? unknownInitials(String agentId) {
    final clean = agentId.trim();
    if (clean.isEmpty) return null;
    return clean.characters.take(2).toString().toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final effectiveBrightness = surfaceBrightness ?? theme.brightness;
    final darkSurface = effectiveBrightness == Brightness.dark;
    final asset = assetPathFor(agentId, brightness: effectiveBrightness);

    final Widget content = asset != null
        ? _buildPngMark(context, asset, scheme, darkSurface)
        : _buildUnknownFallback(scheme, darkSurface);

    // Center(widthFactor: 1, heightFactor: 1) preserves the exact [size] square
    // even inside tight parent slots such as ChoiceChip's 18x18 avatar box.
    final box = Center(
      widthFactor: 1,
      heightFactor: 1,
      child: SizedBox.square(dimension: size, child: content),
    );
    if (semanticLabel != null) {
      return Semantics(
        label: semanticLabel,
        image: true,
        excludeSemantics: true,
        child: box,
      );
    }
    return ExcludeSemantics(child: box);
  }

  Widget _buildPngMark(BuildContext context, String asset, ColorScheme scheme, bool darkSurface) {
    final target = framed ? _framedOpticalTarget : _inlineOpticalTarget;
    final drawFactor = target / _pngOpticalFill(asset);
    final decodePx = asset == geminiCliAsset
        ? (size * drawFactor * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(1, 512)
        : null;
    final image = Image.asset(
      asset,
      fit: BoxFit.contain,
      cacheWidth: decodePx,
      cacheHeight: decodePx,
      filterQuality: FilterQuality.medium,
      isAntiAlias: true,
      excludeFromSemantics: true,
    );

    final Widget sizedMark;
    if (drawFactor <= 1.0) {
      final inset = size * (1.0 - drawFactor) / 2;
      sizedMark = Padding(
        padding: EdgeInsets.all(inset),
        child: image,
      );
    } else {
      // Uniform optical compensation for PNGs with generous internal
      // transparent margin (e.g. Antigravity). Opaque ink stays strictly inside
      // [0.08 * size, 0.92 * size], so ClipRect clips only transparent pixels.
      sizedMark = ClipRect(
        child: Transform.scale(
          scale: drawFactor,
          child: image,
        ),
      );
    }

    if (!framed) return sizedMark;
    return _neutralFrame(scheme, darkSurface, sizedMark);
  }

  Widget _buildUnknownFallback(ColorScheme scheme, bool darkSurface) {
    final fg = unknownColor ?? (framed ? scheme.onSecondaryContainer : scheme.onSurfaceVariant);
    final initials = unknownInitials(agentId);
    if (initials == null) {
      final iconSize = (size * (framed ? 0.54 : 0.80)).clamp(12.0, 24.0);
      final glyph = Center(child: Icon(AppIcons.bot, size: iconSize, color: fg));
      return framed ? _neutralFrame(scheme, darkSurface, glyph, tinted: true) : glyph;
    }

    final text = Center(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: framed ? 3 : 2),
          child: Text(
            initials,
            textScaler: TextScaler.noScaling,
            style: AppType.mono(
              size: (size * (framed ? 0.38 : 0.50)).clamp(8.5, 13.0),
              weight: FontWeight.w700,
              height: 1,
              color: fg,
            ),
          ),
        ),
      ),
    );
    if (framed) return _neutralFrame(scheme, darkSurface, text, tinted: true);

    final fill = unknownColor != null
        ? unknownColor!.withValues(alpha: 0.14)
        : scheme.onSurface.withValues(alpha: darkSurface ? 0.10 : 0.06);
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: fill,
        shape: Squircle.border(
          size * 0.28,
          side: BorderSide(color: fg.withValues(alpha: 0.20), width: 0.5),
        ),
      ),
      child: text,
    );
  }

  Widget _neutralFrame(ColorScheme scheme, bool darkSurface, Widget child, {bool tinted = false}) {
    final fill = tinted
        ? scheme.secondaryContainer
        : darkSurface
        ? scheme.surfaceContainerHigh
        : scheme.surfaceContainerLowest;
    final rim = darkSurface
        ? Colors.white.withValues(alpha: 0.12)
        : scheme.outlineVariant;
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: fill,
        shape: Squircle.border(
          size * 0.28,
          side: BorderSide(color: rim, width: 0.5),
        ),
      ),
      child: child,
    );
  }
}
