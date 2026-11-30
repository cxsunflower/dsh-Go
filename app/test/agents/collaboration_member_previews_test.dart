// Fixture-driven visual, theme-isolation, font-scale (1.0x & 1.3x), shared-PTY,
// and preview-export widget tests for `CollaborationMemberPage`,
// `ProviderVisualSpec`, and `CollaborationTerminalView`.
//
// ALL DATA IN THIS FILE IS EXPLICITLY MARKED DEMO FIXTURE DATA (never real host
// traffic). To export fixture QA PNGs to a temporary directory, run:
//
//   flutter test --dart-define=EXPORT_PREVIEWS=true --dart-define=PREVIEW_OUT_DIR=<tmp> test/agents/collaboration_member_previews_test.dart

import 'dart:io';
import 'dart:ui' as ui;

import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/terminal_state.dart';
import 'package:dsh_app/ui/agents/collaboration_member_page.dart';
import 'package:dsh_app/ui/agents/provider_theme.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart' show fakeConnection;
import '../shell/golden_harness.dart' show loadGoldenFonts;
import '../support/test_fonts.dart' show withTestFonts;
import '../terminal/support.dart' show FakeTerminalBackend, infoJson, settleTerminal;

const _exportPreviews = bool.fromEnvironment('EXPORT_PREVIEWS');
const _previewOutDir = String.fromEnvironment('PREVIEW_OUT_DIR');

// ── FIXTURE DATA (explicitly marked for preview/regression tests) ────────────

const _fixtureLeadId = 'fixture-lead-01';

const _fixtureClaudeTask = CollaborationTask(
  id: 'fixture-claude-review',
  title: '[FIXTURE] Review login debounce patch',
  description: 'Read the upstream Codex worktree and verify edge cases.',
  agent: 'claude',
  status: 'running',
  write: false,
  blockedBy: ['fixture-codex-impl'],
  sourceTaskId: 'fixture-codex-impl',
  terminalId: 'fixture-pty-claude',
  cwd: '/workspace/.worktrees/fixture-codex-impl',
);

const _fixtureCodexTask = CollaborationTask(
  id: 'fixture-codex-impl',
  title: '[FIXTURE] Implement idempotent submit guard',
  description: 'Prevent duplicate login submissions and add unit coverage.',
  agent: 'codex',
  status: 'running',
  write: true,
  terminalId: 'fixture-pty-codex',
  cwd: '/workspace/.worktrees/fixture-codex-impl',
);

const _fixtureAntigravityTask = CollaborationTask(
  id: 'fixture-ag-verify',
  title: '[FIXTURE] Verify widget layout at 1.3x scale',
  description: 'Inspect light/dark surfaces and confirm zero overflow.',
  agent: 'antigravity',
  status: 'completed',
  write: false,
  sourceTaskId: 'fixture-codex-impl',
  terminalId: 'fixture-pty-ag',
  cwd: '/workspace/.worktrees/fixture-codex-impl',
  result: '[FIXTURE] Verified 1.0x and 1.3x font scaling with zero RenderFlex overflow.',
);

const _fixtureClaudeItems = <CollaborationItem>[
  CollaborationItem(
    id: 'cc-1',
    kind: 'user',
    title: '',
    text: '[FIXTURE] Review the login debounce patch in the upstream worktree.',
  ),
  CollaborationItem(
    id: 'cc-2',
    kind: 'tool',
    title: 'Read',
    text: 'lib/auth/login_controller.dart',
  ),
  CollaborationItem(
    id: 'cc-3',
    kind: 'tool-result',
    title: 'Read',
    text: 'Read 142 lines from lib/auth/login_controller.dart',
  ),
  CollaborationItem(
    id: 'cc-4',
    kind: 'assistant',
    title: '',
    text: '[FIXTURE] The submit lock clears in finally, and retries keep the same requestId. One edge case: check cancellation on dispose.',
  ),
];

const _fixtureCodexItems = <CollaborationItem>[
  CollaborationItem(
    id: 'cx-1',
    kind: 'user',
    title: '',
    text: '[FIXTURE] Guard double-tap submit and run auth tests.',
  ),
  CollaborationItem(
    id: 'cx-2',
    kind: 'assistant',
    title: 'commentary',
    text: '[FIXTURE] Inspecting login_controller.dart and existing auth tests.',
  ),
  CollaborationItem(
    id: 'cx-3',
    kind: 'tool',
    title: 'apply_patch',
    text: 'lib/auth/login_controller.dart',
  ),
  CollaborationItem(
    id: 'cx-4',
    kind: 'tool-result',
    title: 'shell_command',
    text: '00:02 +14: All tests passed!',
  ),
  CollaborationItem(
    id: 'cx-5',
    kind: 'assistant',
    title: 'final',
    text: '[FIXTURE] Added in-flight submit guard and 14 passing auth tests.',
  ),
];

const _fixtureAntigravityItems = <CollaborationItem>[
  CollaborationItem(
    id: 'ag-1',
    kind: 'user',
    title: '',
    text: '[FIXTURE] Verify responsive header and composer at 1.3x text scale.',
  ),
  CollaborationItem(
    id: 'ag-2',
    kind: 'tool',
    title: 'run_command',
    text: 'flutter test test/agents/collaboration_member_previews_test.dart',
  ),
  CollaborationItem(
    id: 'ag-3',
    kind: 'tool-result',
    title: 'run_command',
    text: 'All fixture layout checks passed.',
  ),
  CollaborationItem(
    id: 'ag-4',
    kind: 'assistant',
    title: '',
    text: '[FIXTURE] Both 1.0x and 1.3x font scales stay clear of overflow across all three providers.',
  ),
];

const _fixturePtyScreen =
    '\x1b[38;2;120;200;255m[FIXTURE SHARED PTY]\x1b[0m ~/workspace\r\n'
    '\x1b[32m✓\x1b[0m Attached to live task terminal (truecolor preserved)\r\n'
    '\$ ';

class _FixtureCollaborationBackend implements CollaborationBackend {
  _FixtureCollaborationBackend({
    required this.boardData,
    required this.transcripts,
  });

  CollaborationBoard boardData;
  final Map<String, List<CollaborationItem>> transcripts;
  int transcriptCalls = 0;

  @override
  Future<CollaborationBoard?> board(String leadId) async => boardData;

  @override
  Future<CollaborationTask> createTask(
    String leadId, {
    required String requestId,
    required String title,
    required String description,
    required String agent,
    List<String> blockedBy = const [],
    bool write = false,
    String? sourceTaskId,
    String? language,
  }) async => throw UnimplementedError();

  @override
  Future<CollaborationTask> updateTask(
    String leadId,
    String taskId, {
    required String action,
    required String requestId,
  }) async => throw UnimplementedError();

  @override
  Future<List<CollaborationItem>> transcript(String leadId, String taskId) async {
    transcriptCalls++;
    return transcripts[taskId] ?? const [];
  }

  @override
  Future<String> sendLeadGoal(String leadId, String text, {String? requestId}) async => 'goal-1';
}

FakeTerminalBackend _fixtureTerminalBackend(CollaborationTask task) {
  final id = task.terminalId!;
  final backend = FakeTerminalBackend(
    terminals: [infoJson(id, title: task.agent, cwd: task.cwd ?? '/workspace')],
  );
  backend.screens[id] = _fixturePtyScreen;
  return backend;
}

Widget _wrapApp({
  required Widget child,
  required Brightness brightness,
  required List<Override> overrides,
  AppAccent dshAccent = AppAccent.mist,
  double textScale = 1.0,
}) {
  return ProviderScope(
    key: UniqueKey(),
    overrides: [
      activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(fakeConnection)),
      ...overrides,
    ],
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: withTestFonts(buildLightTheme(accent: dshAccent)),
      darkTheme: withTestFonts(buildDarkTheme(accent: dshAccent)),
      themeMode: brightness == Brightness.dark ? ThemeMode.dark : ThemeMode.light,
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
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
}

Future<void> _pumpMember(
  WidgetTester tester, {
  required CollaborationTask task,
  required List<CollaborationItem> items,
  required Brightness brightness,
  Map<String, String> themes = const {},
  AppAccent dshAccent = AppAccent.mist,
  double textScale = 1.0,
  CollaborationMemberViewMode initialMode = CollaborationMemberViewMode.transcript,
  _FixtureCollaborationBackend? collabBackend,
  FakeTerminalBackend? termBackend,
  GlobalKey? captureKey,
}) async {
  await tester.runAsync(loadGoldenFonts);
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = const Size(390 * 2, 844 * 2);
  tester.view.padding = const FakeViewPadding(top: 32 * 2, bottom: 24 * 2);
  tester.view.viewPadding = const FakeViewPadding(top: 32 * 2, bottom: 24 * 2);
  addTearDown(tester.view.reset);

  final collab =
      collabBackend ??
      _FixtureCollaborationBackend(
        boardData: CollaborationBoard(
          agents: const ['dsh', 'codex', 'antigravity', 'claude'],
          tasks: [task],
          themes: themes,
        ),
        transcripts: {task.id: items},
      );
  final term = termBackend ?? _fixtureTerminalBackend(task);

  Widget page = CollaborationMemberPage(
    leadId: _fixtureLeadId,
    task: task,
    initialMode: initialMode,
  );
  if (captureKey != null) {
    page = RepaintBoundary(key: captureKey, child: page);
  }

  await tester.pumpWidget(
    _wrapApp(
      brightness: brightness,
      dshAccent: dshAccent,
      textScale: textScale,
      overrides: [
        collaborationBackendProvider.overrideWithValue(collab),
        terminalBackendProvider.overrideWith((ref, sessionId) => term),
      ],
      child: page,
    ),
  );
  await settleTerminal(tester);
}

Future<void> _maybeExportPng(WidgetTester tester, GlobalKey key, String filename) async {
  if (!_exportPreviews) return;
  await tester.runAsync(() async {
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final dirPath = _previewOutDir.isNotEmpty
        ? _previewOutDir
        : '${Directory.systemTemp.path}/dsh_collab_fixture_previews';
    final dir = Directory(dirPath);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    File('${dir.path}/$filename').writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

void main() {
  setUp(() {
    CollaborationTranscriptController.pollInterval = const Duration(milliseconds: 250);
    TaskTerminalController.resizeSettle = Duration.zero;
  });
  tearDown(() {
    CollaborationTranscriptController.pollInterval = const Duration(seconds: 2);
    TaskTerminalController.resizeSettle = const Duration(milliseconds: 150);
  });

  testWidgets('member page touch UI follows DSH accent and theme across Claude, Codex, Antigravity', (tester) async {
    for (final (task, items) in [
      (_fixtureClaudeTask, _fixtureClaudeItems),
      (_fixtureCodexTask, _fixtureCodexItems),
      (_fixtureAntigravityTask, _fixtureAntigravityItems),
    ]) {
      final vividDshAccent = AppAccent.derive(const Color(0xFFD91E73));
      final expectedTheme = buildLightTheme(accent: vividDshAccent);
      await _pumpMember(
        tester,
        task: task,
        items: items,
        brightness: Brightness.light,
        dshAccent: vividDshAccent,
      );
      final scaffold = tester.widget<Scaffold>(find.byType(Scaffold));
      final theme = Theme.of(tester.element(find.byType(Scaffold)));
      expect(theme.colorScheme.primary, expectedTheme.colorScheme.primary);
      expect(scaffold.backgroundColor, expectedTheme.scaffoldBackgroundColor);
    }
  });

  testWidgets('host-selected CLI themes override brightness and terminal surface (solarized, tokyo-night, colorblind)', (
    tester,
  ) async {
    // 1. Explicit light host override while app is dark.
    await _pumpMember(
      tester,
      task: _fixtureClaudeTask,
      items: _fixtureClaudeItems,
      brightness: Brightness.dark,
      themes: const {'claude': 'light'},
      initialMode: CollaborationMemberViewMode.terminal,
    );
    expect(find.byKey(const ValueKey('collab-member-page-claude-claude-light')), findsOneWidget);
    final claudeShell = tester.widget<DecoratedBox>(find.byKey(const ValueKey('collab-terminal-shell')));
    expect((claudeShell.decoration as BoxDecoration).color, ProviderTerminalPalette.claudeLight.background);

    // 2. Antigravity Solarized Light.
    await _pumpMember(
      tester,
      task: _fixtureAntigravityTask,
      items: _fixtureAntigravityItems,
      brightness: Brightness.dark,
      themes: const {'antigravity': 'solarized-light'},
      initialMode: CollaborationMemberViewMode.terminal,
    );
    expect(find.byKey(const ValueKey('collab-member-page-antigravity-antigravity-solarized-light')), findsOneWidget);
    final solShell = tester.widget<DecoratedBox>(find.byKey(const ValueKey('collab-terminal-shell')));
    expect((solShell.decoration as BoxDecoration).color, ProviderTerminalPalette.solarizedLight.background);

    // 3. Antigravity Tokyo Night.
    await _pumpMember(
      tester,
      task: _fixtureAntigravityTask,
      items: _fixtureAntigravityItems,
      brightness: Brightness.light,
      themes: const {'antigravity': 'tokyo-night'},
    );
    expect(find.byKey(const ValueKey('collab-member-page-antigravity-antigravity-tokyo-night')), findsOneWidget);

    // 4. Antigravity Colorblind Dark.
    await _pumpMember(
      tester,
      task: _fixtureAntigravityTask,
      items: _fixtureAntigravityItems,
      brightness: Brightness.light,
      themes: const {'antigravity': 'dark-colorblind'},
    );
    expect(
      find.byKey(const ValueKey('collab-member-page-antigravity-antigravity-dark-colorblind')),
      findsOneWidget,
    );

    // 5. Explicit dark CLI names dracula & catppuccin-mocha resolve vendor dark
    //    on a light phone in both touch UI and xterm, while default follows ambient.
    for (final themeName in const ['dracula', 'catppuccin-mocha']) {
      await _pumpMember(
        tester,
        task: _fixtureCodexTask,
        items: _fixtureCodexItems,
        brightness: Brightness.light,
        themes: {'codex': themeName},
        initialMode: CollaborationMemberViewMode.terminal,
      );
      expect(find.byKey(const ValueKey('collab-member-page-codex-codex-dark')), findsOneWidget);
      final shell = tester.widget<DecoratedBox>(find.byKey(const ValueKey('collab-terminal-shell')));
      expect((shell.decoration as BoxDecoration).color, ProviderTerminalPalette.codexDark.background);
    }
    await _pumpMember(
      tester,
      task: _fixtureCodexTask,
      items: _fixtureCodexItems,
      brightness: Brightness.light,
      themes: const {'codex': 'default'},
      initialMode: CollaborationMemberViewMode.terminal,
    );
    expect(find.byKey(const ValueKey('collab-member-page-codex-codex-light')), findsOneWidget);
    final defaultShell = tester.widget<DecoratedBox>(find.byKey(const ValueKey('collab-terminal-shell')));
    expect((defaultShell.decoration as BoxDecoration).color, ProviderTerminalPalette.codexLight.background);
  });

  testWidgets('outcome presentation reserves green Result for completed, avoids duplicates, keeps failed/cancelled distinct', (
    tester,
  ) async {
    // 1. Running task whose incremental result matches the last visible assistant reply ("608"):
    //    must NOT duplicate "608" or show a green Result card in transcript or details sheet.
    const runningWithEcho = CollaborationTask(
      id: 'fixture-running-608',
      title: '检查任务边界',
      description: 'Verify incremental result handling.',
      agent: 'codex',
      status: 'running',
      write: false,
      terminalId: 'fixture-pty-running-608',
      result: '608',
    );
    const items608 = [
      CollaborationItem(id: 'u1', kind: 'user', title: '', text: 'Sum 389 + 219'),
      CollaborationItem(id: 'a1', kind: 'assistant', title: '', text: '608'),
    ];
    await _pumpMember(
      tester,
      task: runningWithEcho,
      items: items608,
      brightness: Brightness.light,
    );
    expect(find.text('608'), findsOneWidget);
    expect(find.byKey(const ValueKey('collab-member-outcome-result')), findsNothing);
    expect(find.byKey(const ValueKey('collab-member-outcome-summary')), findsNothing);

    // Details sheet shows neutral Summary (never green Result) for the running task.
    await tester.tap(find.byKey(const ValueKey('collab-member-details')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('collab-member-outcome-result')), findsNothing);
    expect(find.byKey(const ValueKey('collab-member-outcome-summary')), findsOneWidget);
    expect(find.text('概要'), findsOneWidget);
    expect(find.text('结果'), findsNothing);

    // 2. Completed task with distinct summary shows green Result in transcript and details.
    await _pumpMember(
      tester,
      task: _fixtureAntigravityTask,
      items: _fixtureAntigravityItems,
      brightness: Brightness.light,
    );
    expect(find.byKey(const ValueKey('collab-member-outcome-result')), findsOneWidget);
    expect(find.text('结果'), findsOneWidget);

    // Completed task whose result duplicates last visible assistant omits duplicate in transcript,
    // while details sheet still surfaces green Result.
    const completedSame = CollaborationTask(
      id: 'fixture-completed-608',
      title: '已完成核对',
      description: '',
      agent: 'claude',
      status: 'completed',
      write: false,
      terminalId: 'fixture-pty-done-608',
      result: '608',
    );
    await _pumpMember(
      tester,
      task: completedSame,
      items: items608,
      brightness: Brightness.dark,
    );
    expect(find.text('608'), findsOneWidget);
    expect(find.byKey(const ValueKey('collab-member-outcome-result')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('collab-member-details')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('collab-member-outcome-result')), findsOneWidget);

    // 3. Failed task shows danger Error + neutral Summary, never green Result.
    const failedTask = CollaborationTask(
      id: 'fixture-failed',
      title: '失败任务',
      description: '',
      agent: 'codex',
      status: 'failed',
      write: false,
      terminalId: 'fixture-pty-failed',
      result: 'Partial output before crash',
      error: 'Process exited with code 1',
    );
    await _pumpMember(
      tester,
      task: failedTask,
      items: items608,
      brightness: Brightness.light,
    );
    expect(find.byKey(const ValueKey('collab-member-outcome-result')), findsNothing);
    expect(find.byKey(const ValueKey('collab-member-outcome-summary')), findsOneWidget);
    expect(find.byKey(const ValueKey('collab-member-outcome-error')), findsOneWidget);
    expect(find.text('Process exited with code 1'), findsOneWidget);

    // 4. Cancelled task shows distinct muted Cancelled footer, never green Result.
    const cancelledTask = CollaborationTask(
      id: 'fixture-cancelled',
      title: '已取消任务',
      description: '',
      agent: 'claude',
      status: 'cancelled',
      write: false,
      terminalId: 'fixture-pty-cancelled',
      result: '608',
    );
    await _pumpMember(
      tester,
      task: cancelledTask,
      items: items608,
      brightness: Brightness.dark,
    );
    expect(find.byKey(const ValueKey('collab-member-outcome-result')), findsNothing);
    expect(find.byKey(const ValueKey('collab-member-outcome-status')), findsOneWidget);
    expect(find.text('已取消'), findsNWidgets(2));
  });

  testWidgets('switching transcript and terminal shares one PTY and pauses transcript polling', (tester) async {
    final collab = _FixtureCollaborationBackend(
      boardData: const CollaborationBoard(
        agents: ['dsh', 'codex', 'antigravity', 'claude'],
        tasks: [_fixtureClaudeTask],
      ),
      transcripts: {_fixtureClaudeTask.id: _fixtureClaudeItems},
    );
    final term = _fixtureTerminalBackend(_fixtureClaudeTask);
    await _pumpMember(
      tester,
      task: _fixtureClaudeTask,
      items: _fixtureClaudeItems,
      brightness: Brightness.dark,
      collabBackend: collab,
      termBackend: term,
    );

    expect(term.attaches, hasLength(1));
    expect(find.text('Read'), findsWidgets);

    // Send input from touch composer directly to the shared PTY.
    await tester.enterText(find.byKey(const ValueKey('collab-member-composer')), 'continue');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('collab-member-send')));
    await tester.pump(TaskTerminalController.submitWaitFor('continue'));
    await tester.pump();
    expect(term.attachOf(_fixtureClaudeTask.terminalId!).written, 'continue\r');

    // Switch to Raw Terminal: same PTY attachment, transcript polling stops.
    await tester.tap(find.byKey(const ValueKey('collab-member-mode-terminal')));
    await tester.pump();
    final pollsWhenHidden = collab.transcriptCalls;
    await tester.pump(const Duration(milliseconds: 800));
    expect(collab.transcriptCalls, pollsWhenHidden);
    expect(term.attaches, hasLength(1));

    // Switch back to Transcript: still same PTY, polling resumes.
    await tester.tap(find.byKey(const ValueKey('collab-member-mode-transcript')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(collab.transcriptCalls, greaterThan(pollsWhenHidden));
    expect(term.attaches, hasLength(1));
  });

  testWidgets('all providers render cleanly at 1.3x text scale without overflow', (tester) async {
    for (final (task, items) in [
      (_fixtureClaudeTask, _fixtureClaudeItems),
      (_fixtureCodexTask, _fixtureCodexItems),
      (_fixtureAntigravityTask, _fixtureAntigravityItems),
    ]) {
      await _pumpMember(
        tester,
        task: task,
        items: items,
        brightness: Brightness.light,
        textScale: 1.3,
      );
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('fixture previews for Claude, Codex, Antigravity and CLI theme overrides', (tester) async {
    final scenarios = <(String, CollaborationTask, List<CollaborationItem>, Brightness, Map<String, String>, CollaborationMemberViewMode)>[
      ('fixture_claude_touch_light.png', _fixtureClaudeTask, _fixtureClaudeItems, Brightness.light, const {}, CollaborationMemberViewMode.transcript),
      ('fixture_claude_touch_dark.png', _fixtureClaudeTask, _fixtureClaudeItems, Brightness.dark, const {}, CollaborationMemberViewMode.transcript),
      ('fixture_codex_touch_light.png', _fixtureCodexTask, _fixtureCodexItems, Brightness.light, const {}, CollaborationMemberViewMode.transcript),
      ('fixture_codex_touch_dark.png', _fixtureCodexTask, _fixtureCodexItems, Brightness.dark, const {}, CollaborationMemberViewMode.transcript),
      ('fixture_antigravity_touch_dark.png', _fixtureAntigravityTask, _fixtureAntigravityItems, Brightness.dark, const {}, CollaborationMemberViewMode.transcript),
      ('fixture_antigravity_solarized_light.png', _fixtureAntigravityTask, _fixtureAntigravityItems, Brightness.dark, const {'antigravity': 'solarized-light'}, CollaborationMemberViewMode.transcript),
      ('fixture_antigravity_tokyo_night.png', _fixtureAntigravityTask, _fixtureAntigravityItems, Brightness.light, const {'antigravity': 'tokyo-night'}, CollaborationMemberViewMode.transcript),
      ('fixture_antigravity_colorblind_dark.png', _fixtureAntigravityTask, _fixtureAntigravityItems, Brightness.light, const {'antigravity': 'dark-colorblind'}, CollaborationMemberViewMode.transcript),
      ('fixture_claude_terminal_dark.png', _fixtureClaudeTask, _fixtureClaudeItems, Brightness.dark, const {}, CollaborationMemberViewMode.terminal),
      ('fixture_codex_terminal_light.png', _fixtureCodexTask, _fixtureCodexItems, Brightness.dark, const {'codex': 'light'}, CollaborationMemberViewMode.terminal),
      ('fixture_antigravity_terminal_solarized_light.png', _fixtureAntigravityTask, _fixtureAntigravityItems, Brightness.dark, const {'antigravity': 'solarized-light'}, CollaborationMemberViewMode.terminal),
    ];

    for (final (name, task, items, brightness, themes, mode) in scenarios) {
      final key = GlobalKey();
      await _pumpMember(
        tester,
        task: task,
        items: items,
        brightness: brightness,
        themes: themes,
        initialMode: mode,
        captureKey: key,
      );
      expect(tester.takeException(), isNull);
      await _maybeExportPng(tester, key, name);
    }
  });
}
