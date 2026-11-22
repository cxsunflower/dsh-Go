// Provider identity metadata (labels, icons, monograms) and raw xterm CLI
// terminal palettes for external collaboration providers (Claude Code, Codex,
// Antigravity) and neutral metadata for DSH.
//
// Touch UI surfaces follow the native dsh-Go theme; raw xterm screens retain
// the resolved vendor/CLI `ProviderTerminalPalette` (light or dark) while
// preserving truecolor escape sequences.
//
// Supports host-selected CLI themes via `CollaborationBoard.themes[agent]` /
// `AgentConversation.theme`:
// - explicit `light` / `dark` overrides (plus `dracula`, `catppuccin-mocha`)
// - `colorblind` / `daltonized` (light & dark)
// - `solarized-light`, `solarized-dark`, and `tokyo-night`.

import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart' show TerminalTheme;

import '../../l10n/l10n.dart';
import '../theme/app_icons.dart';

/// Known collaboration agent identifiers from `CollaborationBoard.agents`.
enum CollaborationAgent {
  dsh('dsh'),
  codex('codex'),
  antigravity('antigravity'),
  claude('claude');

  const CollaborationAgent(this.id);

  final String id;

  static CollaborationAgent? tryParse(String raw) => switch (raw.toLowerCase().trim()) {
    'dsh' => dsh,
    'codex' => codex,
    'antigravity' => antigravity,
    'claude' || 'claude-code' || 'claude_code' => claude,
    _ => null,
  };

  bool get isExternal => this != dsh;

  String label(L10n l10n) => switch (this) {
    dsh => l10n.collabAgentDsh,
    codex => l10n.collabAgentCodex,
    antigravity => l10n.collabAgentAntigravity,
    claude => l10n.collabAgentClaude,
  };

  /// Provider-authentic label for `write == false`.
  String readOnlyModeLabel(L10n l10n) => switch (this) {
    codex => l10n.collabModeCodexReadOnly,
    claude => l10n.collabModeClaudePlan,
    antigravity => l10n.collabModeAntigravityPlanSandbox,
    dsh => l10n.collabReadOnly,
  };

  String get monogram => switch (this) {
    dsh => 'D',
    codex => 'CX',
    antigravity => 'AG',
    claude => 'CC',
  };

  IconData get icon => switch (this) {
    dsh => AppIcons.bot,
    codex => AppIcons.terminal,
    antigravity => AppIcons.providers,
    claude => AppIcons.code,
  };
}

String agentDisplayName(String agentId, L10n l10n) =>
    CollaborationAgent.tryParse(agentId)?.label(l10n) ??
    switch (agentId.toLowerCase().trim()) {
      'gemini' || 'gemini-cli' || 'gemini_cli' => l10n.collabAgentGeminiCli,
      'opencode' => l10n.collabAgentOpenCode,
      _ => agentId,
    };

String agentReadOnlyLabel(String agentId, L10n l10n) =>
    CollaborationAgent.tryParse(agentId)?.readOnlyModeLabel(l10n) ?? l10n.collabReadOnly;

/// Self-contained vendor/CLI palette for raw xterm screens inside external
/// member pages (independent of DSH's AppAccent). Follows the resolved CLI
/// scheme (light or dark) and preserves truecolor output.
@immutable
class ProviderTerminalPalette {
  const ProviderTerminalPalette({
    required this.brightness,
    required this.background,
    required this.barBackground,
    required this.keyBackground,
    required this.foreground,
    required this.muted,
    required this.cursor,
    required this.selection,
    required this.hairline,
    required this.ansi,
  });

  final Brightness brightness;
  final Color background;
  final Color barBackground;
  final Color keyBackground;
  final Color foreground;
  final Color muted;
  final Color cursor;
  final Color selection;
  final Color hairline;
  final List<Color> ansi;

  bool get isDark => brightness == Brightness.dark;

  TerminalTheme get theme => _build(cursor: cursor);
  TerminalTheme get quiet => _build(cursor: const Color(0x00000000));

  TerminalTheme _build({required Color cursor}) => TerminalTheme(
    cursor: cursor,
    selection: selection,
    foreground: foreground,
    background: background,
    black: ansi[0],
    red: ansi[1],
    green: ansi[2],
    yellow: ansi[3],
    blue: ansi[4],
    magenta: ansi[5],
    cyan: ansi[6],
    white: ansi[7],
    brightBlack: ansi[8],
    brightRed: ansi[9],
    brightGreen: ansi[10],
    brightYellow: ansi[11],
    brightBlue: ansi[12],
    brightMagenta: ansi[13],
    brightCyan: ansi[14],
    brightWhite: ansi[15],
    searchHitBackground: ansi[3],
    searchHitBackgroundCurrent: ansi[2],
    searchHitForeground: background,
  );

  // ── ANSI 16 palettes ───────────────────────────────────────────────────────

  static const _neutralDarkAnsi = <Color>[
    Color(0xFF282C34),
    Color(0xFFE06C75),
    Color(0xFF7CC68D),
    Color(0xFFE5C07B),
    Color(0xFF61AFEF),
    Color(0xFFC678DD),
    Color(0xFF56B6C2),
    Color(0xFFDCDFE4),
    Color(0xFF5C6370),
    Color(0xFFFF7B86),
    Color(0xFF98E0A8),
    Color(0xFFF2D28B),
    Color(0xFF7CC0FF),
    Color(0xFFDC94F2),
    Color(0xFF73D2DE),
    Color(0xFFFFFFFF),
  ];

  static const _neutralLightAnsi = <Color>[
    Color(0xFF1F2328),
    Color(0xFFCF222E),
    Color(0xFF116329),
    Color(0xFF9A6700),
    Color(0xFF0969DA),
    Color(0xFF8250DF),
    Color(0xFF1B7C83),
    Color(0xFF6E7781),
    Color(0xFF57606A),
    Color(0xFFA40E26),
    Color(0xFF1A7F37),
    Color(0xFFBF8700),
    Color(0xFF218BFF),
    Color(0xFFA475F9),
    Color(0xFF3192AA),
    Color(0xFF8C959F),
  ];

  /// Okabe-Ito inspired colorblind-safe ANSI palette (blue / vermilion / sky /
  /// gold — unambiguous under protanopia, deuteranopia, and tritanopia).
  static const _colorblindDarkAnsi = <Color>[
    Color(0xFF1E242E),
    Color(0xFFE67E35),
    Color(0xFF56B4E9),
    Color(0xFFF0E442),
    Color(0xFF4D9DE0),
    Color(0xFFCC79A7),
    Color(0xFF7AD4E8),
    Color(0xFFE6ECF5),
    Color(0xFF637082),
    Color(0xFFFF9B54),
    Color(0xFF84CEFA),
    Color(0xFFFFF275),
    Color(0xFF7EBDF5),
    Color(0xFFE69BC4),
    Color(0xFFA5E5F5),
    Color(0xFFFFFFFF),
  ];

  static const _colorblindLightAnsi = <Color>[
    Color(0xFF1A222E),
    Color(0xFFC44D00),
    Color(0xFF0072B2),
    Color(0xFFA36E00),
    Color(0xFF005B96),
    Color(0xFF9E3F79),
    Color(0xFF007E99),
    Color(0xFF5A6577),
    Color(0xFF475366),
    Color(0xFFD55E00),
    Color(0xFF0088CC),
    Color(0xFFC78900),
    Color(0xFF1C7ED6),
    Color(0xFFB8548E),
    Color(0xFF0099B8),
    Color(0xFF8A95A5),
  ];

  /// Official Ethan Schoonover Solarized ANSI 16.
  static const _solarizedAnsi = <Color>[
    Color(0xFF073642),
    Color(0xFFDC322F),
    Color(0xFF859900),
    Color(0xFFB58900),
    Color(0xFF268BD2),
    Color(0xFFD33682),
    Color(0xFF2AA198),
    Color(0xFFEEE8D5),
    Color(0xFF002B36),
    Color(0xFFCB4B16),
    Color(0xFF586E75),
    Color(0xFF657B83),
    Color(0xFF839496),
    Color(0xFF6C71C4),
    Color(0xFF93A1A1),
    Color(0xFFFDF6E3),
  ];

  /// Authentic Tokyo Night ANSI 16.
  static const _tokyoNightAnsi = <Color>[
    Color(0xFF15161E),
    Color(0xFFF7768E),
    Color(0xFF9ECE6A),
    Color(0xFFE0AF68),
    Color(0xFF7AA2F7),
    Color(0xFFBB9AF7),
    Color(0xFF7DCFFF),
    Color(0xFFA9B1D6),
    Color(0xFF414868),
    Color(0xFFF7768E),
    Color(0xFF9ECE6A),
    Color(0xFFE0AF68),
    Color(0xFF7AA2F7),
    Color(0xFFBB9AF7),
    Color(0xFF7DCFFF),
    Color(0xFFC0CAF5),
  ];

  // ── Provider terminal palettes ─────────────────────────────────────────────

  static const claudeDark = ProviderTerminalPalette(
    brightness: Brightness.dark,
    background: Color(0xFF171614),
    barBackground: Color(0xFF1F1D1A),
    keyBackground: Color(0xFF2B2824),
    foreground: Color(0xFFF2EEE7),
    muted: Color(0xFFA0988C),
    cursor: Color(0xFFE08666),
    selection: Color(0x52E08666),
    hairline: Color(0x18FFFFFF),
    ansi: _neutralDarkAnsi,
  );

  static const claudeLight = ProviderTerminalPalette(
    brightness: Brightness.light,
    background: Color(0xFFFAF7F0),
    barBackground: Color(0xFFF1ECE1),
    keyBackground: Color(0xFFE5DED0),
    foreground: Color(0xFF231F1B),
    muted: Color(0xFF766E63),
    cursor: Color(0xFFC96442),
    selection: Color(0x3DC96442),
    hairline: Color(0x1C1F1C18),
    ansi: _neutralLightAnsi,
  );

  static const codexDark = ProviderTerminalPalette(
    brightness: Brightness.dark,
    background: Color(0xFF0C0E12),
    barBackground: Color(0xFF13161C),
    keyBackground: Color(0xFF20252E),
    foreground: Color(0xFFEBEFF4),
    muted: Color(0xFF8C96A6),
    cursor: Color(0xFF19C37D),
    selection: Color(0x4D19C37D),
    hairline: Color(0x1AFFFFFF),
    ansi: _neutralDarkAnsi,
  );

  static const codexLight = ProviderTerminalPalette(
    brightness: Brightness.light,
    background: Color(0xFFFAFBFC),
    barBackground: Color(0xFFEEF1F5),
    keyBackground: Color(0xFFE1E6EC),
    foreground: Color(0xFF0E1116),
    muted: Color(0xFF636C79),
    cursor: Color(0xFF10A37F),
    selection: Color(0x3D10A37F),
    hairline: Color(0x1C0E1116),
    ansi: _neutralLightAnsi,
  );

  static const antigravityDark = ProviderTerminalPalette(
    brightness: Brightness.dark,
    background: Color(0xFF0D1119),
    barBackground: Color(0xFF131A26),
    keyBackground: Color(0xFF1E293B),
    foreground: Color(0xFFE7EEF8),
    muted: Color(0xFF8BA0BE),
    cursor: Color(0xFF38BDF8),
    selection: Color(0x4D38BDF8),
    hairline: Color(0x1AFFFFFF),
    ansi: _neutralDarkAnsi,
  );

  static const antigravityLight = ProviderTerminalPalette(
    brightness: Brightness.light,
    background: Color(0xFFF6F9FE),
    barBackground: Color(0xFFEAF0FA),
    keyBackground: Color(0xFFDCE6F6),
    foreground: Color(0xFF0F172A),
    muted: Color(0xFF5A6B84),
    cursor: Color(0xFF2563EB),
    selection: Color(0x3D2563EB),
    hairline: Color(0x1C0F172A),
    ansi: _neutralLightAnsi,
  );

  static const solarizedLight = ProviderTerminalPalette(
    brightness: Brightness.light,
    background: Color(0xFFFDF6E3),
    barBackground: Color(0xFFEEE8D5),
    keyBackground: Color(0xFFE2DAC3),
    foreground: Color(0xFF586E75),
    muted: Color(0xFF839496),
    cursor: Color(0xFF268BD2),
    selection: Color(0x3D268BD2),
    hairline: Color(0x22073642),
    ansi: _solarizedAnsi,
  );

  static const solarizedDark = ProviderTerminalPalette(
    brightness: Brightness.dark,
    background: Color(0xFF002B36),
    barBackground: Color(0xFF073642),
    keyBackground: Color(0xFF0D4452),
    foreground: Color(0xFF93A1A1),
    muted: Color(0xFF657B83),
    cursor: Color(0xFF2AA198),
    selection: Color(0x4D268BD2),
    hairline: Color(0x2493A1A1),
    ansi: _solarizedAnsi,
  );

  static const tokyoNight = ProviderTerminalPalette(
    brightness: Brightness.dark,
    background: Color(0xFF1A1B26),
    barBackground: Color(0xFF1F2335),
    keyBackground: Color(0xFF292E42),
    foreground: Color(0xFFC0CAF5),
    muted: Color(0xFF737AA2),
    cursor: Color(0xFF7AA2F7),
    selection: Color(0x4D7AA2F7),
    hairline: Color(0x22C0CAF5),
    ansi: _tokyoNightAnsi,
  );

  static const colorblindDark = ProviderTerminalPalette(
    brightness: Brightness.dark,
    background: Color(0xFF0E131B),
    barBackground: Color(0xFF161D29),
    keyBackground: Color(0xFF232D3F),
    foreground: Color(0xFFF0F4FA),
    muted: Color(0xFF93A3BA),
    cursor: Color(0xFF56B4E9),
    selection: Color(0x5256B4E9),
    hairline: Color(0x22FFFFFF),
    ansi: _colorblindDarkAnsi,
  );

  static const colorblindLight = ProviderTerminalPalette(
    brightness: Brightness.light,
    background: Color(0xFFFAFAFC),
    barBackground: Color(0xFFEDEFF5),
    keyBackground: Color(0xFFDFE4EE),
    foreground: Color(0xFF111827),
    muted: Color(0xFF5B6578),
    cursor: Color(0xFF0072B2),
    selection: Color(0x3D0072B2),
    hairline: Color(0x1E111827),
    ansi: _colorblindLightAnsi,
  );

  static const neutralDark = ProviderTerminalPalette(
    brightness: Brightness.dark,
    background: Color(0xFF121417),
    barBackground: Color(0xFF191C21),
    keyBackground: Color(0xFF252A32),
    foreground: Color(0xFFECEFF4),
    muted: Color(0xFF949CA8),
    cursor: Color(0xFFD8DEE9),
    selection: Color(0x4DD8DEE9),
    hairline: Color(0x18FFFFFF),
    ansi: _neutralDarkAnsi,
  );

  static const neutralLight = ProviderTerminalPalette(
    brightness: Brightness.light,
    background: Color(0xFFF8F9FB),
    barBackground: Color(0xFFECEEF2),
    keyBackground: Color(0xFFE0E3EA),
    foreground: Color(0xFF15181E),
    muted: Color(0xFF646C7A),
    cursor: Color(0xFF2C3440),
    selection: Color(0x3D2C3440),
    hairline: Color(0x1C15181E),
    ansi: _neutralLightAnsi,
  );
}

/// Resolved provider identity and raw CLI terminal palette.
@immutable
class ProviderVisualSpec {
  const ProviderVisualSpec({
    required this.agentId,
    required this.themeId,
    required this.brightness,
    required this.terminalPalette,
  });

  final String agentId;

  /// Canonical resolved CLI theme identifier (e.g. `claude-light`,
  /// `antigravity-solarized-light`, `antigravity-tokyo-night`, `claude-dark-colorblind`).
  final String themeId;
  final Brightness brightness;
  final ProviderTerminalPalette terminalPalette;

  bool get isDark => brightness == Brightness.dark;

  /// Normalizes a host-selected CLI theme string (e.g. `"Solarized Light"`,
  /// `"light-daltonized"`, `"tokyo_night"`, `"dark"`).
  static String _normalizeTheme(String? raw) {
    if (raw == null) return '';
    return raw.trim().toLowerCase().replaceAll(RegExp(r'[\s_]+'), '-');
  }

  /// Resolves the provider's identity and raw CLI terminal palette for
  /// [agentId], ambient [brightness], and optional host-selected CLI
  /// [hostTheme].
  static ProviderVisualSpec of(String agentId, Brightness brightness, {String? hostTheme}) {
    final norm = _normalizeTheme(hostTheme);
    final agent = CollaborationAgent.tryParse(agentId);

    final bool hasLight = norm.contains('light');
    final bool hasDark =
        norm.contains('dark') ||
        norm.contains('night') ||
        norm == 'dracula' ||
        norm == 'catppuccin-mocha';
    final bool isColorblind =
        norm.contains('colorblind') ||
        norm.contains('daltonized') ||
        norm.contains('deuteranopia') ||
        norm.contains('protanopia') ||
        norm.contains('tritanopia');
    final bool isSolarized = norm.contains('solarized');
    final bool isTokyoNight = norm.contains('tokyo-night') || norm.contains('tokyonight');

    final bool dark = hasLight
        ? false
        : hasDark
        ? true
        : brightness == Brightness.dark;

    if (isSolarized) {
      return ProviderVisualSpec(
        agentId: agentId,
        themeId: dark ? '$agentId-solarized-dark' : '$agentId-solarized-light',
        brightness: dark ? Brightness.dark : Brightness.light,
        terminalPalette: dark ? ProviderTerminalPalette.solarizedDark : ProviderTerminalPalette.solarizedLight,
      );
    }
    if (isTokyoNight) {
      return ProviderVisualSpec(
        agentId: agentId,
        themeId: '$agentId-tokyo-night',
        brightness: Brightness.dark,
        terminalPalette: ProviderTerminalPalette.tokyoNight,
      );
    }

    final (resolvedId, basePalette) = switch (agent) {
      CollaborationAgent.claude => (
        'claude',
        dark ? ProviderTerminalPalette.claudeDark : ProviderTerminalPalette.claudeLight,
      ),
      CollaborationAgent.codex => (
        'codex',
        dark ? ProviderTerminalPalette.codexDark : ProviderTerminalPalette.codexLight,
      ),
      CollaborationAgent.antigravity => (
        'antigravity',
        dark ? ProviderTerminalPalette.antigravityDark : ProviderTerminalPalette.antigravityLight,
      ),
      _ => (
        agentId,
        dark ? ProviderTerminalPalette.neutralDark : ProviderTerminalPalette.neutralLight,
      ),
    };

    final mode = dark ? 'dark' : 'light';
    return ProviderVisualSpec(
      agentId: resolvedId,
      themeId: isColorblind ? '$resolvedId-$mode-colorblind' : '$resolvedId-$mode',
      brightness: dark ? Brightness.dark : Brightness.light,
      terminalPalette: isColorblind
          ? (dark ? ProviderTerminalPalette.colorblindDark : ProviderTerminalPalette.colorblindLight)
          : basePalette,
    );
  }
}
