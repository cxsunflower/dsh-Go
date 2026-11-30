// Focused widget and real-bundle-asset render tests for [AgentBrandMark] and
// mixed-agent brand identity across launch roster, optional model sheets,
// tab bar / switcher, mixed drawer & history filter/rows, touch conversation
// header/draft, collaboration board/member/hero, and dispatch sheets.

import 'dart:ui' as ui;

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/ui/agents/agent_brand_mark.dart';
import 'package:dsh_app/ui/agents/agent_conversation_view.dart';
import 'package:dsh_app/ui/agents/agent_launch_sheet.dart';
import 'package:dsh_app/ui/agents/collaboration_board.dart';
import 'package:dsh_app/ui/agents/collaboration_member_page.dart';
import 'package:dsh_app/ui/agents/collaboration_sheets.dart';
import 'package:dsh_app/ui/agents/provider_theme.dart';
import 'package:dsh_app/ui/agents/provider_transcript_widgets.dart';
import 'package:dsh_app/ui/agents/team_page.dart';
import 'package:dsh_app/ui/common/page_hero.dart';
import 'package:dsh_app/ui/shell/brand_mark.dart';
import 'package:dsh_app/ui/shell/drawer/agent_history_view.dart';
import 'package:dsh_app/ui/shell/drawer/agent_sidebar_widgets.dart';
import 'package:dsh_app/ui/shell/drawer/mixed_conversation_list.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/test_fonts.dart' show withTestFonts;
import 'collaboration_acceptance_support.dart';

const _allAgents = <AgentConversationAgent>[
  AgentConversationAgent(id: 'dsh', chat: true, cli: false),
  AgentConversationAgent(
    id: 'claude',
    models: ['claude-sonnet-4-5', 'claude-opus-4-1'],
    model: 'claude-sonnet-4-5',
    chat: true,
    cli: true,
  ),
  AgentConversationAgent(
    id: 'codex',
    models: ['gpt-5.3-codex', 'o3'],
    model: 'gpt-5.3-codex',
    chat: true,
    cli: true,
  ),
  AgentConversationAgent(
    id: 'antigravity',
    models: ['gemini-2.5-pro'],
    model: 'gemini-2.5-pro',
    chat: true,
    cli: true,
  ),
  AgentConversationAgent(id: 'custom-cli', models: ['custom-1'], model: 'custom-1', chat: true, cli: true),
  AgentConversationAgent(id: 'a🚀b', models: ['emoji-1'], model: 'emoji-1', chat: true, cli: true),
];

class _StubAgentBackend implements AgentConversationBackend {
  _StubAgentBackend({this.historyRows = const []});

  final List<AgentConversation> historyRows;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => _allAgents;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async =>
      AgentConversationPage(conversations: historyRows);

  @override
  Future<AgentConversation> create({
    required String requestId,
    required String agent,
    String? cwd,
    String? workspaceId,
    String? model,
    String surface = 'chat',
    String? prompt,
  }) => throw UnimplementedError();

  @override
  Future<AgentConversation> resume(
    String id, {
    required String requestId,
    String surface = 'chat',
    bool restart = false,
  }) => throw UnimplementedError();

  @override
  Future<bool> supportsManagement() async => false;

  @override
  Future<AgentConversation> update(
    String id, {
    required String requestId,
    String? title,
    bool? pinned,
    bool? archived,
  }) => throw UnimplementedError();

  @override
  Future<String> renameNativeSession(String sessionId, String title) => throw UnimplementedError();

  @override
  Future<void> delete(String id, {required String requestId}) => throw UnimplementedError();

  @override
  Future<List<CollaborationItem>> transcript(String id) async => const [];
}

void _expectAuthenticLogo(WidgetTester tester, Finder scope, String agentId, {Brightness? expectedBrightness}) {
  final markFinder = find.descendant(
    of: scope,
    matching: find.byWidgetPredicate((w) => w is AgentBrandMark && w.agentId == agentId),
  );
  expect(markFinder, findsAtLeastNWidgets(1), reason: 'Expected AgentBrandMark($agentId) inside $scope');
  final mark = markFinder.first;
  final markWidget = tester.widget<AgentBrandMark>(mark);
  final effectiveBrightness =
      expectedBrightness ?? markWidget.surfaceBrightness ?? Theme.of(tester.element(mark)).brightness;

  final assetPath = AgentBrandMark.assetPathFor(agentId, brightness: effectiveBrightness);
  if (assetPath != null) {
    final imageFinder = find.descendant(of: mark, matching: find.byType(Image));
    expect(imageFinder, findsOneWidget);
    final image = tester.widget<Image>(imageFinder);
    final provider = image.image;
    if (assetPath == AgentBrandMark.geminiCliAsset) {
      expect(provider, isA<ResizeImage>());
      final resized = provider as ResizeImage;
      expect(resized.width, isNotNull);
      expect(resized.height, isNotNull);
      expect(resized.width!, lessThan(1645));
      expect(resized.height!, lessThan(1645));
      expect(resized.imageProvider, isA<AssetImage>().having((a) => a.assetName, 'assetName', assetPath));
    } else {
      expect(provider, isA<AssetImage>().having((a) => a.assetName, 'assetName', assetPath));
    }
    expect(image.color, isNull, reason: 'Bundled logo $assetPath must not be artificially tinted');
    expect(image.colorBlendMode, isNull);
    expect(image.fit, BoxFit.contain);
    expect(find.descendant(of: mark, matching: find.byType(ColorFiltered)), findsNothing);
    expect(find.descendant(of: mark, matching: find.byType(BrandMark)), findsNothing);
  } else {
    final initials = AgentBrandMark.unknownInitials(agentId);
    if (initials != null) {
      expect(find.descendant(of: mark, matching: find.text(initials)), findsOneWidget);
    } else {
      expect(find.descendant(of: mark, matching: find.byIcon(AppIcons.bot)), findsOneWidget);
    }
    expect(find.descendant(of: mark, matching: find.byType(Image)), findsNothing);
    expect(find.descendant(of: mark, matching: find.byType(BrandMark)), findsNothing);
  }
}

Future<({int width, int height, Rect? inkBounds, double avgR, double avgG, double avgB, int inkCount})>
_measureFramedInk(WidgetTester tester, GlobalKey boundaryKey) async {
  late final ByteData pixels;
  late final int width;
  late final int height;
  await tester.runAsync(() async {
    final boundary = boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    width = image.width;
    height = image.height;
    pixels = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    image.dispose();
  });

  final data = pixels.buffer.asUint8List();
  // Sample the frame's interior fill near top-left inside the squircle rim.
  final sx = (width * 0.14).round();
  final sy = (height * 0.14).round();
  final sOff = (sy * width + sx) * 4;
  final bgR = data[sOff];
  final bgG = data[sOff + 1];
  final bgB = data[sOff + 2];

  final margin = (width * 0.08).round();
  var minX = width;
  var minY = height;
  var maxX = -1;
  var maxY = -1;
  var sumR = 0;
  var sumG = 0;
  var sumB = 0;
  var count = 0;

  for (var y = margin; y < height - margin; y++) {
    for (var x = margin; x < width - margin; x++) {
      final offset = (y * width + x) * 4;
      final a = data[offset + 3];
      if (a < 24) continue;
      final r = data[offset];
      final g = data[offset + 1];
      final b = data[offset + 2];
      final diff = (r - bgR).abs() + (g - bgG).abs() + (b - bgB).abs();
      if (diff > 36) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
        sumR += r;
        sumG += g;
        sumB += b;
        count++;
      }
    }
  }

  return (
    width: width,
    height: height,
    inkBounds: count == 0 ? null : Rect.fromLTRB(minX.toDouble(), minY.toDouble(), maxX + 1.0, maxY + 1.0),
    avgR: count == 0 ? 0.0 : sumR / count,
    avgG: count == 0 ? 0.0 : sumG / count,
    avgB: count == 0 ? 0.0 : sumB / count,
    inkCount: count,
  );
}

Future<({int width, int height, Rect? opaqueBounds, double avgR, double avgG, double avgB, int opaqueCount})>
_measurePaintedBounds(WidgetTester tester, GlobalKey boundaryKey) async {
  late final ByteData pixels;
  late final int width;
  late final int height;
  await tester.runAsync(() async {
    final boundary = boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    width = image.width;
    height = image.height;
    pixels = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
    image.dispose();
  });

  final data = pixels.buffer.asUint8List();
  var minX = width;
  var minY = height;
  var maxX = -1;
  var maxY = -1;
  var sumR = 0;
  var sumG = 0;
  var sumB = 0;
  var count = 0;

  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final offset = (y * width + x) * 4;
      final a = data[offset + 3];
      if (a > 24) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
        sumR += data[offset];
        sumG += data[offset + 1];
        sumB += data[offset + 2];
        count++;
      }
    }
  }

  return (
    width: width,
    height: height,
    opaqueBounds: count == 0 ? null : Rect.fromLTRB(minX.toDouble(), minY.toDouble(), maxX + 1.0, maxY + 1.0),
    avgR: count == 0 ? 0.0 : sumR / count,
    avgG: count == 0 ? 0.0 : sumG / count,
    avgB: count == 0 ? 0.0 : sumB / count,
    opaqueCount: count,
  );
}

Widget _appShell({
  required Widget child,
  Brightness brightness = Brightness.light,
  double textScale = 1.0,
  List<Override> overrides = const [],
}) => ProviderScope(
  key: ValueKey(brightness),
  overrides: overrides,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: withTestFonts(buildLightTheme()),
    darkTheme: withTestFonts(buildDarkTheme()),
    themeMode: brightness == Brightness.dark ? ThemeMode.dark : ThemeMode.light,
    locale: AppLocale.en,
    supportedLocales: AppLocale.supported,
    localizationsDelegates: L10n.localizationsDelegates,
    builder: (context, widget) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: true,
        textScaler: TextScaler.linear(textScale),
      ),
      child: widget!,
    ),
    home: child,
  ),
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('AgentBrandMark real bundle assets and optical render parity', () {
    const allBundledAssets = [
      AgentBrandMark.dshLightAsset,
      AgentBrandMark.dshDarkAsset,
      AgentBrandMark.claudeAsset,
      AgentBrandMark.codexAsset,
      AgentBrandMark.antigravityAsset,
      AgentBrandMark.geminiCliAsset,
      AgentBrandMark.opencodeLightAsset,
      AgentBrandMark.opencodeDarkAsset,
    ];

    testWidgets('all 8 real bundled PNGs decode and render ink for inline and framed marks in light & dark modes', (
      tester,
    ) async {
      // 1. Verify all 8 exact first-party PNGs decode from rootBundle, and that
      //    CLI-only Gemini CLI & OpenCode stay outside CollaborationAgent enum.
      expect(CollaborationAgent.tryParse('gemini'), isNull);
      expect(CollaborationAgent.tryParse('opencode'), isNull);
      expect(agentDisplayName('gemini', AppLocale.l10n), 'Gemini CLI');
      expect(agentDisplayName('opencode', AppLocale.l10n), 'OpenCode');

      await tester.runAsync(() async {
        for (final asset in allBundledAssets) {
          final bytes = await rootBundle.load(asset);
          expect(bytes.lengthInBytes, greaterThan(1000), reason: '$asset must be bundled');
          final codec = await ui.instantiateImageCodec(bytes.buffer.asUint8List());
          final frame = await codec.getNextFrame();
          expect(frame.image.width, greaterThanOrEqualTo(64));
          expect(frame.image.height, greaterThanOrEqualTo(64));
          frame.image.dispose();
          codec.dispose();
        }
      });

      final dshLumByBrightness = <Brightness, double>{};
      final opencodeLumByBrightness = <Brightness, double>{};

      for (final brightness in const [Brightness.light, Brightness.dark]) {
        const renderedIds = ['dsh', 'claude', 'codex', 'antigravity', 'gemini', 'opencode'];
        final inlineKeys = {for (final id in renderedIds) id: GlobalKey()};
        final framedKeys = {for (final id in renderedIds) id: GlobalKey()};

        await tester.pumpWidget(
          _appShell(
            brightness: brightness,
            child: ColoredBox(
              color: Colors.transparent,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final entry in inlineKeys.entries)
                          RepaintBoundary(
                            key: entry.value,
                            child: AgentBrandMark(agentId: entry.key, size: 48),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final entry in framedKeys.entries)
                          RepaintBoundary(
                            key: entry.value,
                            child: AgentBrandMark(agentId: entry.key, size: 40, framed: true),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        await tester.runAsync(() async {
          final ctx = tester.element(find.byType(Column));
          for (final asset in allBundledAssets) {
            await precacheImage(AssetImage(asset), ctx);
          }
          for (final image in tester.widgetList<Image>(find.byType(Image))) {
            await precacheImage(image.image, ctx);
          }
        });
        await tester.pump();

        // 2. Inline: real visible ink, authentic colors, zero clipping, and equal optical footprint.
        final inlineSpans = <String, double>{};
        for (final entry in inlineKeys.entries) {
          _expectAuthenticLogo(tester, find.byKey(entry.value), entry.key, expectedBrightness: brightness);
          final stats = await _measurePaintedBounds(tester, entry.value);
          expect(stats.opaqueCount, greaterThan(200), reason: 'inline ${entry.key} ($brightness) must paint ink');
          final bounds = stats.opaqueBounds!;
          expect(bounds.left, greaterThanOrEqualTo(2), reason: '${entry.key} clipped on left');
          expect(bounds.top, greaterThanOrEqualTo(2), reason: '${entry.key} clipped on top');
          expect(bounds.right, lessThanOrEqualTo(stats.width - 2), reason: '${entry.key} clipped on right');
          expect(bounds.bottom, lessThanOrEqualTo(stats.height - 2), reason: '${entry.key} clipped on bottom');
          inlineSpans[entry.key] = bounds.width > bounds.height ? bounds.width : bounds.height;

          if (entry.key == 'dsh') {
            expect(stats.avgB, greaterThan(stats.avgR + 20), reason: 'DSH mark ($brightness) must retain blue/lilac ink');
            dshLumByBrightness[brightness] = 0.2126 * stats.avgR + 0.7152 * stats.avgG + 0.0722 * stats.avgB;
          } else if (entry.key == 'claude') {
            expect(stats.avgR, greaterThan(stats.avgB + 40), reason: 'Claude starburst should retain terracotta hue');
          } else if (entry.key == 'codex') {
            expect(stats.avgB, greaterThan(stats.avgR + 50), reason: 'Codex cloud logo should retain authentic blue hue');
          } else if (entry.key == 'antigravity') {
            expect(stats.avgB, greaterThan(110), reason: 'Antigravity logo should retain vibrant multicolor hues');
          } else if (entry.key == 'gemini') {
            expect(stats.avgB, greaterThan(stats.avgR + 20), reason: 'Gemini CLI logo should retain blue/indigo hue');
          } else if (entry.key == 'opencode') {
            opencodeLumByBrightness[brightness] = 0.2126 * stats.avgR + 0.7152 * stats.avgG + 0.0722 * stats.avgB;
          }
        }
        final minS = inlineSpans.values.reduce((a, b) => a < b ? a : b);
        final maxS = inlineSpans.values.reduce((a, b) => a > b ? a : b);
        expect(maxS / minS, lessThanOrEqualTo(1.15), reason: 'Inline optical spans drifted ($brightness): $inlineSpans');

        // 3. Framed: real visible ink pixels distinct from the squircle frame fill for all 6 marks.
        final framedSpans = <String, double>{};
        for (final entry in framedKeys.entries) {
          _expectAuthenticLogo(tester, find.byKey(entry.value), entry.key, expectedBrightness: brightness);
          final ink = await _measureFramedInk(tester, entry.value);
          expect(
            ink.inkCount,
            greaterThan(150),
            reason: 'framed ${entry.key} ($brightness) must paint distinct non-background ink',
          );
          framedSpans[entry.key] = ink.inkBounds!.width > ink.inkBounds!.height
              ? ink.inkBounds!.width
              : ink.inkBounds!.height;
          if (entry.key == 'dsh') {
            expect(ink.avgB, greaterThan(ink.avgR + 20), reason: 'framed DSH ($brightness) must paint blue/lilac ink');
          }
        }
        final minFS = framedSpans.values.reduce((a, b) => a < b ? a : b);
        final maxFS = framedSpans.values.reduce((a, b) => a > b ? a : b);
        expect(maxFS / minFS, lessThanOrEqualTo(1.20), reason: 'Framed optical spans drifted ($brightness): $framedSpans');
      }

      // dsh-dark.png and opencode-dark.png must paint noticeably lighter ink than their light counterparts.
      expect(
        dshLumByBrightness[Brightness.dark]!,
        greaterThan(dshLumByBrightness[Brightness.light]! + 40),
        reason: 'Dark-surface DSH raster should be lighter than light-surface DSH raster',
      );
      expect(
        opencodeLumByBrightness[Brightness.dark]!,
        greaterThan(opencodeLumByBrightness[Brightness.light]! + 120),
        reason: 'Dark-surface OpenCode raster should be lighter than light-surface OpenCode raster',
      );
    });

    testWidgets('preserves distinguishing initials for unknown providers, blank fallback, framed tiles, and semantics', (
      tester,
    ) async {
      for (final brightness in const [Brightness.light, Brightness.dark]) {
        await tester.pumpWidget(
          _appShell(
            brightness: brightness,
            child: Scaffold(
              body: Column(
                children: [
                  for (final id in const ['dsh', 'claude', 'codex', 'antigravity', 'gemini', 'opencode', 'aider', 'amp', ''])
                    KeyedSubtree(
                      key: ValueKey('framed-$id'),
                      child: AgentBrandMark(agentId: id, size: 34, framed: true),
                    ),
                  const KeyedSubtree(
                    key: ValueKey('dsh-decorative'),
                    child: AgentBrandMark(agentId: 'dsh', size: 16),
                  ),
                  const KeyedSubtree(
                    key: ValueKey('dsh-inverted'),
                    child: AgentBrandMark(
                      agentId: 'dsh',
                      size: 16,
                      surfaceBrightness: Brightness.dark,
                      semanticLabel: 'DSH',
                    ),
                  ),
                  const KeyedSubtree(
                    key: ValueKey('opencode-inverted'),
                    child: AgentBrandMark(
                      agentId: 'opencode',
                      size: 16,
                      surfaceBrightness: Brightness.dark,
                    ),
                  ),
                  // Two unknown providers sharing an identical title remain visually distinct via initials.
                  const Row(
                    key: ValueKey('unknown-pair'),
                    children: [
                      AgentProviderMark(agentId: 'aider', size: 18),
                      Text('Fix build'),
                      AgentProviderMark(agentId: 'amp', size: 18),
                      Text('Fix build'),
                    ],
                  ),
                  // Emoji & multi-codepoint grapheme cluster host IDs never split UTF-16 surrogates.
                  const Row(
                    key: ValueKey('unknown-unicode'),
                    children: [
                      AgentBrandMark(agentId: 'a🚀b', size: 20),
                      AgentBrandMark(agentId: '🚀agent', size: 20, framed: true),
                      AgentBrandMark(agentId: '👨‍👩‍👧‍👦bot', size: 20),
                      AgentBrandMark(agentId: '🇺🇸🚀x', size: 20),
                    ],
                  ),
                  // Tight 18x18 ChoiceChip avatar constraints keep exact 16x16 inner footprint.
                  const SizedBox.square(
                    dimension: 18,
                    child: AgentBrandMark(key: ValueKey('tight-slot'), agentId: 'claude', size: 16),
                  ),
                  KeyedSubtree(
                    key: const ValueKey('provider-mark-codex'),
                    child: ProviderMark(
                      spec: ProviderVisualSpec.of('codex', brightness),
                      agent: CollaborationAgent.codex,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();

        for (final id in const ['dsh', 'claude', 'codex', 'antigravity', 'gemini', 'opencode', 'aider', 'amp', '']) {
          _expectAuthenticLogo(tester, find.byKey(ValueKey('framed-$id')), id, expectedBrightness: brightness);
        }

        // Decorative mark excludes semantics (no redundant announcement beside visible text).
        expect(
          find.descendant(of: find.byKey(const ValueKey('dsh-decorative')), matching: find.byType(ExcludeSemantics)),
          findsOneWidget,
        );

        // Inverted surfaceBrightness selects dark-surface rasters even in light mode.
        _expectAuthenticLogo(
          tester,
          find.byKey(const ValueKey('dsh-inverted')),
          'dsh',
          expectedBrightness: Brightness.dark,
        );
        _expectAuthenticLogo(
          tester,
          find.byKey(const ValueKey('opencode-inverted')),
          'opencode',
          expectedBrightness: Brightness.dark,
        );

        // Distinct initials distinguish two unknown providers with identical titles.
        final pair = find.byKey(const ValueKey('unknown-pair'));
        expect(find.descendant(of: pair, matching: find.text('AI')), findsOneWidget);
        expect(find.descendant(of: pair, matching: find.text('AM')), findsOneWidget);

        // Emoji and long grapheme clusters take 2 full grapheme clusters with zero UTF-16 split errors.
        expect(AgentBrandMark.unknownInitials('a🚀b'), 'A🚀');
        expect(AgentBrandMark.unknownInitials('🚀agent'), '🚀A');
        expect(AgentBrandMark.unknownInitials('👨‍👩‍👧‍👦bot'), '👨‍👩‍👧‍👦B');
        expect(AgentBrandMark.unknownInitials('🇺🇸🚀x'), '🇺🇸🚀');
        final unicodeRow = find.byKey(const ValueKey('unknown-unicode'));
        expect(find.descendant(of: unicodeRow, matching: find.text('A🚀')), findsOneWidget);
        expect(find.descendant(of: unicodeRow, matching: find.text('🚀A')), findsOneWidget);
        expect(find.descendant(of: unicodeRow, matching: find.text('👨‍👩‍👧‍👦B')), findsOneWidget);
        expect(find.descendant(of: unicodeRow, matching: find.text('🇺🇸🚀')), findsOneWidget);

        // Tight parent slot (like ChoiceChip's 18x18 avatar) preserves exact 16x16 inner square.
        final innerSquare = find.descendant(
          of: find.byKey(const ValueKey('tight-slot')),
          matching: find.byType(SizedBox),
        );
        expect(tester.getSize(innerSquare), const Size(16, 16));

        _expectAuthenticLogo(tester, find.byKey(const ValueKey('provider-mark-codex')), 'codex');
        expect(tester.takeException(), isNull);
      }
    });
  });

  group('Mixed-agent brand identity across all UI surfaces (360dp / 1.3x, light & dark)', () {
    testWidgets('launch roster, optional model sheet, and home first-entry picker render real provider marks', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(360 * 2, 780 * 2);
      addTearDown(tester.view.reset);

      final backend = _StubAgentBackend();
      await tester.pumpWidget(
        _appShell(
          brightness: Brightness.dark,
          textScale: 1.3,
          overrides: [
            agentConversationBackendProvider.overrideWithValue(backend),
            modelCatalogProvider.overrideWith((_) async => null),
          ],
          child: Builder(
            builder: (context) => Scaffold(
              body: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const HomeAgentFirstEntryPicker(),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: () => showAgentLaunchSheet(context),
                    child: const Text('open-launch'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Home first-entry picker: all real providers + neutral unknown + generic "+ More" action.
      for (final agent in _allAgents) {
        _expectAuthenticLogo(tester, find.byKey(HomeAgentFirstEntryPicker.agentChipKey(agent.id)), agent.id);
      }
      expect(
        find.descendant(of: find.byKey(HomeAgentFirstEntryPicker.moreKey), matching: find.byIcon(AppIcons.add)),
        findsOneWidget,
      );

      // Launch roster sheet.
      await tester.tap(find.text('open-launch'));
      await tester.pumpAndSettle();
      for (final agent in _allAgents) {
        _expectAuthenticLogo(tester, find.byKey(AgentLaunchSheet.agentTileKey(agent.id)), agent.id);
      }
      // Generic model button icon remains AppIcons.model.
      expect(
        find.descendant(of: find.byKey(AgentLaunchSheet.agentModelButtonKey('claude')), matching: find.byIcon(AppIcons.model)),
        findsOneWidget,
      );

      // Optional model sheet shows provider logo in header while keeping generic modelItem/selected icons.
      await tester.tap(find.byKey(AgentLaunchSheet.agentModelButtonKey('claude')));
      await tester.pumpAndSettle();
      _expectAuthenticLogo(tester, find.byType(BottomSheet).last, 'claude');
      expect(find.byIcon(AppIcons.modelItem), findsAtLeastNWidgets(2));
      expect(find.byIcon(AppIcons.selected), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('sidebar list, history filter/cards, and touch conversation header/draft render real marks', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(360 * 2, 780 * 2);
      addTearDown(tester.view.reset);

      final now = DateTime.utc(2026, 11, 21, 14, 0);
      final backend = _StubAgentBackend(
        historyRows: [
          AgentConversation(
            id: 'h-dsh',
            agent: 'dsh',
            title: 'Native planning',
            cwd: '/repo/app',
            status: 'idle',
            updatedAt: now,
          ),
          AgentConversation(
            id: 'h-claude',
            agent: 'claude',
            title: 'Audit auth',
            cwd: '/repo/app',
            status: 'running',
            updatedAt: now,
          ),
          AgentConversation(
            id: 'h-codex',
            agent: 'codex',
            title: 'Fix tests',
            cwd: '/repo/app',
            status: 'idle',
            updatedAt: now,
          ),
          AgentConversation(
            id: 'h-ag',
            agent: 'antigravity',
            title: 'Check UI',
            cwd: '/repo/app',
            status: 'completed',
            updatedAt: now,
          ),
        ],
      );

      await tester.pumpWidget(
        _appShell(
          brightness: Brightness.light,
          textScale: 1.3,
          overrides: [
            activeHostProvider.overrideWith(_LocalHostController.new),
            agentConversationBackendProvider.overrideWithValue(backend),
          ],
          child: Scaffold(
            body: Column(
              children: [
                SizedBox(
                  height: 160,
                  child: Consumer(
                    builder: (context, ref, _) {
                      final tabs = ref.watch(agentWorkbenchProvider.select((w) => w.tabs));
                      return MixedConversationList(
                        onOpenNative: (_) {},
                        onLongPressNative: (_) {},
                        onCloseDrawer: () {},
                        localTabs: tabs,
                        historyById: const {},
                      );
                    },
                  ),
                ),
                Expanded(
                  child: Consumer(
                    builder: (context, ref, _) {
                      final active = ref.watch(agentWorkbenchProvider).activeTab;
                      if (active == null) return AgentHistoryView(onClose: () {}, now: now);
                      return AgentConversationView(tab: active, onOpenDrawer: () {});
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // History filter chips and cards render real marks for all 4 known providers + neutral unknown.
      for (final agent in _allAgents) {
        _expectAuthenticLogo(tester, find.byKey(AgentHistoryView.agentFilterKey(agent.id)), agent.id);
      }
      _expectAuthenticLogo(tester, find.byKey(AgentHistoryView.rowKey('h-dsh')), 'dsh');
      _expectAuthenticLogo(tester, find.byKey(AgentHistoryView.rowKey('h-claude')), 'claude');
      _expectAuthenticLogo(tester, find.byKey(AgentHistoryView.rowKey('h-codex')), 'codex');
      _expectAuthenticLogo(tester, find.byKey(AgentHistoryView.rowKey('h-ag')), 'antigravity');
      // History cards expose provider name via mark semantics because adjacent provider text is absent.
      final claudeRowMark = tester.widget<AgentBrandMark>(
        find.descendant(of: find.byKey(AgentHistoryView.rowKey('h-claude')), matching: find.byType(AgentBrandMark)),
      );
      expect(claudeRowMark.semanticLabel, AppLocale.l10n.collabAgentClaude);

      // Open Codex and Antigravity drafts -> verify sidebar rows, touch header, and draft canvas.
      final container = ProviderScope.containerOf(tester.element(find.byType(Scaffold)), listen: false);
      final codexKey = container.read(agentWorkbenchProvider.notifier).newDraft(_allAgents[2], cwd: '/repo/app');
      final agKey = container.read(agentWorkbenchProvider.notifier).newDraft(_allAgents[3], cwd: '/repo/app');
      await tester.pumpAndSettle();

      _expectAuthenticLogo(tester, find.byKey(MixedConversationList.externalTileKey('tab:$codexKey')), 'codex');
      _expectAuthenticLogo(tester, find.byKey(MixedConversationList.externalTileKey('tab:$agKey')), 'antigravity');
      _expectAuthenticLogo(tester, find.byKey(AgentConversationView.headerKey('antigravity')), 'antigravity');
      _expectAuthenticLogo(tester, find.byKey(AgentConversationView.draftReadyCardKey), 'antigravity');
      expect(tester.takeException(), isNull);
    });

    testWidgets('collaboration board, hero stack, dispatch sheets, and member page render real marks at 1.3x', (
      tester,
    ) async {
      const claudeTask = CollaborationTask(
        id: 't-claude',
        title: 'Audit auth guard',
        description: 'Inspect session guards',
        agent: 'claude',
        status: 'running',
        write: false,
        terminalId: 'pty-c1',
      );
      const codexTask = CollaborationTask(
        id: 't-codex',
        title: 'Write unit test',
        description: 'Cover retry branch',
        agent: 'codex',
        status: 'pending',
        write: true,
        terminalId: 'pty-x1',
      );
      final collab = FakeCollaborationBackend(
        board: const CollaborationBoard(
          agents: ['dsh', 'claude', 'codex', 'antigravity'],
          tasks: [claudeTask, codexTask],
        ),
        transcripts: const {'t-claude': []},
      );
      final terminal = fakeCollaborationTerminalBackend(
        screensByTerminalId: const {'pty-c1': 'claude>\r\n'},
      );

      await pumpCollaborationApp(
        tester,
        brightness: Brightness.dark,
        logicalSize: const Size(360, 780),
        home: MediaQuery(
          data: const MediaQueryData(size: Size(360, 780), textScaler: TextScaler.linear(1.3)),
          child: const TeamPage(),
        ),
        overrides: collaborationOverrides(collaboration: collab, terminal: terminal, team: null),
      );

      // Hero stack + filter chips + task badges render real marks.
      for (final id in const ['dsh', 'claude', 'codex', 'antigravity']) {
        _expectAuthenticLogo(tester, find.byType(PageHero), id);
        _expectAuthenticLogo(tester, find.byKey(CollaborationBoardView.agentFilterKey(id)), id);
      }
      _expectAuthenticLogo(tester, find.byKey(CollaborationBoardView.taskRowKey('t-claude')), 'claude');
      _expectAuthenticLogo(tester, find.byKey(CollaborationBoardView.taskRowKey('t-codex')), 'codex');

      // New task sheet agent chips: real logos + padded 48dp clickable & semantics bounds (single-select).
      await tester.tap(find.byKey(CollaborationBoardView.newTaskButtonKey));
      await settleCollaboration(tester);
      for (final id in const ['dsh', 'claude', 'codex', 'antigravity']) {
        _expectAuthenticLogo(tester, find.byKey(CreateCollaborationTaskSheet.agentOptionKey(id)), id);
      }
      final taskCodex = find.byKey(CreateCollaborationTaskSheet.agentOptionKey('codex'));
      final taskClaude = find.byKey(CreateCollaborationTaskSheet.agentOptionKey('claude'));
      await tester.ensureVisible(taskCodex);
      final taskCodexRect = tester.getRect(taskCodex);
      final taskCodexChip = find.descendant(of: taskCodex, matching: find.byType(ChoiceChip));
      expect(taskCodexRect.height, greaterThanOrEqualTo(48));
      expect(tester.getSemantics(taskCodexChip).rect.height, greaterThanOrEqualTo(48));
      await tester.tapAt(Offset(taskCodexRect.center.dx, taskCodexRect.top + 1));
      await settleCollaboration(tester);
      expect(tester.widget<ChoiceChip>(taskCodexChip).selected, isTrue);
      await tester.ensureVisible(taskClaude);
      final taskClaudeRect = tester.getRect(taskClaude);
      await tester.tapAt(Offset(taskClaudeRect.center.dx, taskClaudeRect.bottom - 1));
      await settleCollaboration(tester);
      expect(tester.widget<ChoiceChip>(find.descendant(of: taskClaude, matching: find.byType(ChoiceChip))).selected, isTrue);
      expect(tester.widget<ChoiceChip>(taskCodexChip).selected, isFalse);
      Navigator.of(tester.element(find.byKey(CreateCollaborationTaskSheet.sheetKey))).pop();
      await settleCollaboration(tester);

      // Lead goal sheet preferred agent chips: real logos + padded 48dp clickable & semantics bounds (multi-select).
      await tester.tap(find.byKey(CollaborationBoardView.leadGoalButtonKey));
      await settleCollaboration(tester);
      for (final id in const ['dsh', 'claude', 'codex', 'antigravity']) {
        _expectAuthenticLogo(tester, find.byKey(LeadGoalSheet.preferredAgentKey(id)), id);
      }
      final goalCodex = find.byKey(LeadGoalSheet.preferredAgentKey('codex'));
      final goalClaude = find.byKey(LeadGoalSheet.preferredAgentKey('claude'));
      await tester.ensureVisible(goalCodex);
      final goalCodexRect = tester.getRect(goalCodex);
      final goalCodexChip = find.descendant(of: goalCodex, matching: find.byType(ChoiceChip));
      expect(goalCodexRect.height, greaterThanOrEqualTo(48));
      expect(tester.getSemantics(goalCodexChip).rect.height, greaterThanOrEqualTo(48));
      await tester.tapAt(Offset(goalCodexRect.center.dx, goalCodexRect.top + 1));
      await settleCollaboration(tester);
      expect(tester.widget<ChoiceChip>(goalCodexChip).selected, isTrue);
      await tester.ensureVisible(goalClaude);
      final goalClaudeRect = tester.getRect(goalClaude);
      await tester.tapAt(Offset(goalClaudeRect.center.dx, goalClaudeRect.bottom - 1));
      await settleCollaboration(tester);
      expect(tester.widget<ChoiceChip>(find.descendant(of: goalClaude, matching: find.byType(ChoiceChip))).selected, isTrue);
      expect(tester.widget<ChoiceChip>(goalCodexChip).selected, isTrue);
      Navigator.of(tester.element(find.byKey(LeadGoalSheet.sheetKey))).pop();
      await settleCollaboration(tester);

      // Task detail sheet shows real mark in badge + agent row.
      final codexAction = find.byKey(CollaborationBoardView.taskActionKey('t-codex'));
      await tester.ensureVisible(codexAction);
      await tester.pump();
      await tester.tap(codexAction);
      await settleCollaboration(tester);
      _expectAuthenticLogo(tester, find.byKey(CollaborationTaskDetailSheet.sheetKey), 'codex');
      Navigator.of(tester.element(find.byKey(CollaborationTaskDetailSheet.sheetKey))).pop();
      await settleCollaboration(tester);

      // Opening external task renders CollaborationMemberPage header & empty transcript card with real mark.
      final claudeRow = find.byKey(CollaborationBoardView.taskRowKey('t-claude'));
      await tester.ensureVisible(claudeRow);
      await tester.pump();
      await tester.tap(claudeRow);
      await settleCollaboration(tester);
      expect(find.byType(CollaborationMemberPage), findsOneWidget);
      _expectAuthenticLogo(tester, find.byKey(const ValueKey('collab-member-header-claude')), 'claude');
      _expectAuthenticLogo(tester, find.byType(CollaborationMemberPage), 'claude');
      expect(tester.takeException(), isNull);
    });
  });
}

class _LocalHostController extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
}
