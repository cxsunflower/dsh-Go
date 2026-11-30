import 'dart:ui' as ui;

import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/common/scroll_edge_fade.dart';
import 'package:dsh_app/ui/shell/drawer/agent_history_view.dart';
import 'package:dsh_app/ui/shell/drawer/agent_sidebar_widgets.dart';
import 'package:dsh_app/ui/shell/session_search_page.dart';
import 'package:dsh_app/ui/shell/sessions_drawer.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';

class _FakeHistoryBackend implements AgentConversationBackend {
  final List<AgentHistoryQuery> queries = [];
  final List<String> transcriptRequests = [];
  final List<String> resumeRequests = [];
  final List<String> deleteRequests = [];
  final List<({String id, String? title, bool? pinned, bool? archived})> updateRequests = [];
  bool managementSupported = false;
  bool failResume = false;

  late Future<AgentConversationPage> Function(AgentHistoryQuery query) onHistory;
  late Future<List<CollaborationItem>> Function(String id) onTranscript;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => const [
    AgentConversationAgent(id: 'dsh', chat: true, cli: false),
    AgentConversationAgent(id: 'claude', models: ['sonnet'], model: 'sonnet', chat: true, cli: true),
    AgentConversationAgent(id: 'codex', models: ['gpt-5'], model: 'gpt-5', chat: true, cli: true),
  ];

  @override
  Future<bool> supportsManagement() async => managementSupported;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) {
    queries.add(query);
    return onHistory(query);
  }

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
  }) async {
    resumeRequests.add(id);
    if (failResume) throw const DshRemoteException('resume-failed', 'Native session missing');
    return AgentConversation(
      id: id,
      agent: 'claude',
      title: 'Resumed session',
      cwd: '/repo/app',
      status: 'running',
      updatedAt: DateTime.utc(2026, 11, 21, 7, 5),
      nativeId: 'claude-native-1234567890',
      canResume: true,
    );
  }

  @override
  Future<AgentConversation> update(
    String id, {
    required String requestId,
    String? title,
    bool? pinned,
    bool? archived,
  }) async {
    updateRequests.add((id: id, title: title, pinned: pinned, archived: archived));
    return AgentConversation(
      id: id,
      agent: 'claude',
      title: title ?? 'Updated session',
      customTitle: title,
      cwd: '/repo/app',
      status: 'idle',
      updatedAt: DateTime.utc(2026, 11, 21, 7, 6),
      pinned: pinned ?? false,
      archived: archived ?? false,
      canResume: true,
    );
  }

  @override
  Future<String> renameNativeSession(String sessionId, String title) async => title;

  @override
  Future<void> delete(String id, {required String requestId}) async {
    deleteRequests.add(id);
  }

  @override
  Future<List<CollaborationItem>> transcript(String id) {
    transcriptRequests.add(id);
    return onTranscript(id);
  }
}

class _FixedWorkspaces extends WorkspacesController {
  _FixedWorkspaces(this.initial);
  final WorkspacesState initial;
  @override
  WorkspacesState build() => initial;
}

class _FixedWorkspacePrefs extends WorkspacePrefsController {
  _FixedWorkspacePrefs(this.initial);
  final WorkspacePrefs initial;
  @override
  WorkspacePrefs build() => initial;
}

Future<ProviderContainer> _pumpHistory(
  WidgetTester tester, {
  required _FakeHistoryBackend backend,
  required VoidCallback onClose,
  Workspace? selectedWorkspace,
  Brightness brightness = Brightness.light,
  double textScale = 1.0,
}) async {
  SharedPreferences.setMockInitialValues({});
  usePhoneSurface(tester);
  final now = DateTime.utc(2026, 11, 21, 7, 10);
  var query = TextEditingValue.empty;
  await tester.pumpWidget(
    goldenApp(
      brightness: brightness,
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: Scaffold(
            body: SafeArea(
              child: SizedBox(
                width: 320,
                child: StatefulBuilder(
                  builder: (context, setState) => Column(
                    children: [
                      TextField(onChanged: (text) => setState(() => query = TextEditingValue(text: text))),
                      Expanded(child: AgentHistoryView(onClose: onClose, now: now, query: query)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      overrides: [
        agentConversationBackendProvider.overrideWithValue(backend),
        sessionsProvider.overrideWith(() => FakeSessions(const [])),
        currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
        workspacesProvider.overrideWith(
          () => _FixedWorkspaces(
            WorkspacesState(
              status: WorkspacesStatus.ready,
              workspaces: [?selectedWorkspace],
            ),
          ),
        ),
        workspacePrefsProvider.overrideWith(
          () => _FixedWorkspacePrefs(
            WorkspacePrefs(loaded: true, selected: selectedWorkspace?.workspaceId),
          ),
        ),
      ],
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  return ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
}

void main() {
  final now = DateTime.utc(2026, 11, 21, 7, 0);
  const ws = Workspace(workspaceId: 'w1', path: '/repo/app', title: 'App Repo', sessionIds: []);

  testWidgets('switching hosts before a history query settles clears the pending search', (tester) async {
    final backend = _FakeHistoryBackend()
      ..onHistory = (_) async => const AgentConversationPage(conversations: []);
    final container = await _pumpHistory(tester, backend: backend, onClose: () {});
    final field = find.byType(TextField);
    await tester.enterText(field, 'old-host-only');
    await tester.pump();
    container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(backend.queries.map((q) => q.query), isNot(contains('old-host-only')));
  });

  testWidgets('defaults to viewport workspace, toggles all-workspaces, groups by directory, filters and paginates', (
    tester,
  ) async {
    final backend = _FakeHistoryBackend();
    backend.onTranscript = (_) async => const [];
    backend.onHistory = (q) async {
        if (q.cursor == 'page-2') {
          return AgentConversationPage(
            conversations: [
              AgentConversation(
                id: 'c3',
                agent: 'codex',
                title: 'Old Codex Migration',
                cwd: '/repo/docs',
                status: 'completed',
                updatedAt: now.subtract(const Duration(hours: 2)),
              ),
            ],
            nextCursor: null,
          );
        }
        if (q.scope == 'workspace') {
          return AgentConversationPage(
            conversations: [
              AgentConversation(
                id: 'c1',
                agent: 'claude',
                title: 'Workspace Claude Chat',
                cwd: '/repo/app',
                status: 'completed',
                updatedAt: now,
                nativeId: 'claude-native-1234567890',
                canResume: true,
              ),
            ],
            nextCursor: null,
          );
        }
        return AgentConversationPage(
          conversations: [
            AgentConversation(
              id: 'c1',
              agent: 'claude',
              title: 'Workspace Claude Chat',
              cwd: '/repo/app',
              status: 'completed',
              updatedAt: now,
              nativeId: 'claude-native-1234567890',
              canResume: true,
            ),
            AgentConversation(
              id: 'c2',
              agent: 'codex',
              title: 'Docs Codex Run',
              cwd: '/repo/docs',
              status: 'idle',
              updatedAt: now.subtract(const Duration(minutes: 20)),
            ),
          ],
          nextCursor: 'page-2',
        );
      };

    await _pumpHistory(tester, backend: backend, onClose: () {}, selectedWorkspace: ws);

    // Default query uses viewport workspace scope and cwd.
    expect(backend.queries.first.scope, 'workspace');
    expect(backend.queries.first.cwd, '/repo/app');
    expect(find.byKey(AgentHistoryView.dirHeaderKey('/repo/app')), findsOneWidget);
    expect(find.text('Workspace Claude Chat'), findsOneWidget);
    expect(find.byKey(AgentHistoryView.loadMoreKey), findsNothing);

    // Toggle to all workspaces on current host -> groups both directories and shows real pagination button.
    await tester.tap(find.byKey(AgentHistoryView.scopeAllKey));
    await tester.pumpAndSettle();
    expect(backend.queries.last.scope, 'all');
    expect(backend.queries.last.cwd, isNull);
    expect(find.byKey(AgentHistoryView.dirHeaderKey('/repo/app')), findsOneWidget);
    expect(find.byKey(AgentHistoryView.dirHeaderKey('/repo/docs')), findsOneWidget);
    expect(find.byKey(AgentHistoryView.loadMoreKey), findsOneWidget);

    // Paginate based on actual server nextCursor.
    await tester.scrollUntilVisible(
      find.byKey(AgentHistoryView.loadMoreKey),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.byKey(AgentHistoryView.loadMoreKey));
    await tester.pumpAndSettle();
    expect(backend.queries.last.cursor, 'page-2');
    expect(find.text('Old Codex Migration'), findsOneWidget);
    expect(find.byKey(AgentHistoryView.loadMoreKey), findsNothing);

    // Filter by agent & search text.
    final claudeChip = find.byKey(AgentHistoryView.agentFilterKey('claude'));
    await tester.ensureVisible(claudeChip);
    await tester.pumpAndSettle();
    await tester.tap(claudeChip);
    await tester.pumpAndSettle();
    expect(backend.queries.last.agent, 'claude');

    await tester.enterText(find.byType(TextField), 'auth');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(backend.queries.last.query, 'auth');
  });

  final historyTextScale = ValueVariant<double>({1.0, 1.3});
  testWidgets('expands recent transcript preview lazily and resumes old native ID with error handling', (
    tester,
  ) async {
    final backend = _FakeHistoryBackend();
    backend.onHistory = (_) async => AgentConversationPage(
      conversations: [
        AgentConversation(
          id: 'c-old',
          agent: 'claude',
          title: 'Legacy Native Thread',
          cwd: '/repo/app',
          status: 'stopped',
          updatedAt: now,
          nativeId: 'claude-native-1234567890',
          lastMessage: 'Summary line before preview',
          canResume: true,
        ),
      ],
    );
    backend.onTranscript = (_) async => const [
        CollaborationItem(id: 'm1', kind: 'user', title: '', text: 'Check the retry logic'),
        CollaborationItem(id: 'm2', kind: 'assistant', title: '', text: 'Found two edge cases in retry.'),
      ];

    var closed = 0;
    await _pumpHistory(
      tester,
      backend: backend,
      onClose: () => closed++,
      selectedWorkspace: ws,
      brightness: Brightness.dark,
      textScale: historyTextScale.currentValue!,
    );

    // Transcript is not requested while collapsed.
    expect(backend.transcriptRequests, isEmpty);
    expect(find.textContaining('claude-n…7890'), findsOneWidget);

    final preview = find.byKey(AgentHistoryView.previewToggleKey('c-old'));
    final resume = find.byKey(AgentHistoryView.resumeButtonKey('c-old'));
    final previewRect = tester.getRect(preview);
    final resumeRect = tester.getRect(resume);
    for (final rect in [previewRect, resumeRect]) {
      expect(rect.height, greaterThanOrEqualTo(48));
      expect(rect.width, greaterThanOrEqualTo(48));
    }
    expect(previewRect.overlaps(resumeRect), isFalse);
    await tester.tapAt(Offset(previewRect.center.dx, previewRect.top + 2));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(backend.transcriptRequests, ['c-old']);
    expect(find.text('Check the retry logic'), findsOneWidget);
    expect(find.text('Found two edge cases in retry.'), findsOneWidget);
    expect(backend.resumeRequests, isEmpty);
    expect(closed, 0);

    final previewFocus = Focus.of(tester.element(find.descendant(of: preview, matching: find.byType(Text))));
    previewFocus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(find.text('Check the retry logic'), findsNothing);
    expect(backend.resumeRequests, isEmpty);

    backend.failResume = true;
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final resumeFocus = Focus.of(tester.element(find.descendant(of: resume, matching: find.byType(Text))));
    expect(resumeFocus.hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(backend.resumeRequests, ['c-old']);
    expect(closed, 0);
    expect(find.textContaining('Native session missing'), findsOneWidget);

    // Successful resume closes drawer.
    backend.failResume = false;
    final target = tester.getRect(resume);
    await tester.tapAt(Offset(target.center.dx, target.bottom - 2));
    await tester.pumpAndSettle();
    expect(backend.resumeRequests, ['c-old', 'c-old']);
    expect(closed, 1);
    expect(tester.takeException(), isNull);
  }, variant: historyTextScale);

  testWidgets(
    'tapping body of historical idle Claude card browses transcript with zero resume while explicit Resume triggers exactly one resume',
    (tester) async {
      final backend = _FakeHistoryBackend();
      backend.onHistory = (_) async => AgentConversationPage(
        conversations: [
          AgentConversation(
            id: 'c-idle-claude',
            agent: 'claude',
            title: 'Historic Idle Claude Thread',
            cwd: '/repo/app',
            status: 'idle',
            updatedAt: now,
            nativeId: 'claude-native-99887766',
            lastMessage: 'Completed analysis ready to read',
            canResume: true,
          ),
        ],
      );
      backend.onTranscript = (_) async => const [
        CollaborationItem(id: 'm1', kind: 'assistant', title: '', text: 'Historic transcript entry.'),
      ];

      var closed = 0;
      await _pumpHistory(tester, backend: backend, onClose: () => closed++, selectedWorkspace: ws);
      final container = ProviderScope.containerOf(tester.element(find.byType(AgentHistoryView)), listen: false);

      // 1. Tapping card body opens the historic conversation for browsing with ZERO resume calls.
      await tester.tap(find.text('Historic Idle Claude Thread'));
      await tester.pumpAndSettle();

      expect(backend.resumeRequests, isEmpty);
      expect(closed, 1);
      expect(container.read(agentWorkbenchProvider).activeTab?.conversation?.id, 'c-idle-claude');
      expect(container.read(agentWorkbenchProvider).activeTab?.conversation?.status, 'idle');

      // 2. Tapping the explicit Resume button triggers exactly ONE resume call.
      await tester.tap(find.byKey(AgentHistoryView.resumeButtonKey('c-idle-claude')));
      await tester.pumpAndSettle();

      expect(backend.resumeRequests, ['c-idle-claude']);
      expect(closed, 2);
      expect(tester.takeException(), isNull);
    },
  );

  group('History fixed filter chips stay unmasked above scrollable fade', () {
    List<AgentConversation> manyRows() => [
      for (var i = 0; i < 16; i++)
        AgentConversation(
          id: 'h-$i',
          agent: i.isEven ? 'dsh' : 'claude',
          title: 'History conversation item $i',
          cwd: '/repo/app',
          status: 'idle',
          updatedAt: now.subtract(Duration(minutes: i * 5)),
          lastMessage: 'Summary preview for row $i',
        ),
    ];

    Future<Color> samplePixel(WidgetTester tester, GlobalKey boundaryKey, Offset globalPoint) async {
      final boundaryBox = boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final local = boundaryBox.globalToLocal(globalPoint);
      late final ByteData data;
      late final int width;
      late final int height;
      const dpr = 2.0;
      await tester.runAsync(() async {
        final image = await boundaryBox.toImage(pixelRatio: dpr);
        width = image.width;
        height = image.height;
        data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
        image.dispose();
      });
      final px = (local.dx * dpr).round().clamp(0, width - 1);
      final py = (local.dy * dpr).round().clamp(0, height - 1);
      final offset = (py * width + px) * 4;
      final bytes = data.buffer.asUint8List();
      return Color.fromARGB(bytes[offset + 3], bytes[offset], bytes[offset + 1], bytes[offset + 2]);
    }

    int colorDistance(Color a, Color b) =>
        ((a.r * 255).round() - (b.r * 255).round()).abs() +
        ((a.g * 255).round() - (b.g * 255).round()).abs() +
        ((a.b * 255).round() - (b.b * 255).round()).abs();

    Future<void> expectChipTopUnfaded(
      WidgetTester tester, {
      required GlobalKey boundaryKey,
      required Finder chipFinder,
      required Color expectedFill,
      required String label,
    }) async {
      // No ShaderMask ancestor may mask the fixed filter chip bar.
      expect(
        find.ancestor(of: chipFinder, matching: find.byType(ShaderMask)),
        findsNothing,
        reason: '$label chip must sit outside any ShaderMask',
      );
      final rect = tester.getRect(chipFinder);
      // Sample the solid selected capsule fill right near its top edge (top + 2.5dp)
      // and near its bottom edge (bottom - 2.5dp), horizontally centred inside the pill.
      final topColor = await samplePixel(tester, boundaryKey, Offset(rect.center.dx, rect.top + 2.5));
      final bottomColor = await samplePixel(tester, boundaryKey, Offset(rect.center.dx, rect.bottom - 2.5));
      expect(
        colorDistance(topColor, expectedFill),
        lessThan(18),
        reason: '$label top edge ($topColor) should match solid selected fill ($expectedFill) without top-edge fade',
      );
      expect(
        colorDistance(topColor, bottomColor),
        lessThan(18),
        reason: '$label top ($topColor) and bottom ($bottomColor) capsule fills should match evenly',
      );
    }

    for (final brightness in Brightness.values) {
      for (final scale in const [1.0, 1.3]) {
        testWidgets(
          'drawer history selected 全部工作区 & DSH chips have crisp top edges at rest and on scroll (${brightness.name}, ${scale}x)',
          (tester) async {
            SharedPreferences.setMockInitialValues({});
            usePhoneSurface(tester);
            final backend = _FakeHistoryBackend();
            backend.onHistory = (_) async => AgentConversationPage(conversations: manyRows());
            backend.onTranscript = (_) async => const [];
            final boundaryKey = GlobalKey();

            await tester.pumpWidget(
              goldenApp(
                brightness: brightness,
                home: Builder(
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
                    child: Scaffold(
                      body: SizedBox(
                        width: 320,
                        child: RepaintBoundary(
                          key: boundaryKey,
                          child: SessionsDrawer(onClose: () {}, onOpen: (_) {}, now: now),
                        ),
                      ),
                    ),
                  ),
                ),
                overrides: [
                  agentConversationBackendProvider.overrideWithValue(backend),
                  localRuntimeProvider.overrideWith(
                    () => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus)),
                  ),
                  settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
                  sessionsProvider.overrideWith(() => FakeSessions(sampleSessions())),
                  currentSessionProvider.overrideWith(() => FakeCurrentSession('s2')),
                ],
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 100));

            // Top search bar and Open-mode _EdgeFade remain intact.
            expect(find.byType(SessionSearchBar), findsOneWidget);
            expect(find.byType(ShaderMask), findsOneWidget);

            // Switch to History tab.
            final container = ProviderScope.containerOf(tester.element(find.byType(SessionsDrawer)), listen: false);
            container.read(agentSidebarModeProvider.notifier).set(AgentSidebarMode.history);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 100));

            // Select DSH filter (全部工作区 is already selected when no workspace is selected).
            final scopeAll = find.byKey(AgentHistoryView.scopeAllKey);
            final dshChip = find.byKey(AgentHistoryView.agentFilterKey('dsh'));
            await tester.ensureVisible(dshChip);
            await tester.pump();
            await tester.tap(dshChip);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 600));

            // Scroll back to start of horizontal chip bar so 全部工作区 is visible, check its top edge.
            final chipScroll = find.ancestor(of: scopeAll, matching: find.byType(SingleChildScrollView));
            await tester.drag(chipScroll, const Offset(200, 0));
            await tester.pump();
            final selectedFill = Theme.of(tester.element(scopeAll)).colorScheme.onSurface;
            await expectChipTopUnfaded(
              tester,
              boundaryKey: boundaryKey,
              chipFinder: scopeAll,
              expectedFill: selectedFill,
              label: '全部工作区 (at rest)',
            );

            // Ensure DSH chip is visible and check its top edge at rest.
            await tester.ensureVisible(dshChip);
            await tester.pump();
            await expectChipTopUnfaded(
              tester,
              boundaryKey: boundaryKey,
              chipFinder: dshChip,
              expectedFill: selectedFill,
              label: 'DSH (at rest)',
            );

            // Scrollable history list sits inside ScrollEdgeFade below the fixed chip bar.
            final listView = find.descendant(of: find.byType(AgentHistoryView), matching: find.byType(ListView));
            final fade = find.ancestor(of: listView, matching: find.byType(ScrollEdgeFade));
            expect(fade, findsOneWidget);
            final dshRectBefore = tester.getRect(dshChip);
            expect(tester.getRect(fade).top, greaterThanOrEqualTo(dshRectBefore.bottom));

            // Scroll the vertical history list down so ScrollEdgeFade activates its top fade;
            // fixed selected chips above must stay stationary, unmasked, and crisp.
            await tester.drag(listView, const Offset(0, -240));
            await tester.pump();
            expect(tester.getRect(dshChip), dshRectBefore);
            await expectChipTopUnfaded(
              tester,
              boundaryKey: boundaryKey,
              chipFinder: dshChip,
              expectedFill: selectedFill,
              label: 'DSH (after scroll)',
            );
            await tester.drag(chipScroll, const Offset(200, 0));
            await tester.pump();
            await expectChipTopUnfaded(
              tester,
              boundaryKey: boundaryKey,
              chipFinder: scopeAll,
              expectedFill: selectedFill,
              label: '全部工作区 (after scroll)',
            );

            // Unique uppermost search bar stays preserved above history controls.
            expect(find.byType(SessionSearchBar), findsOneWidget);
            expect(tester.takeException(), isNull);
          },
        );
      }
    }

    testWidgets('full-screen SessionSearchPage embedded history keeps selected chips unmasked and aligned at rest and on scroll', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      usePhoneSurface(tester);
      final backend = _FakeHistoryBackend();
      backend.onHistory = (_) async => AgentConversationPage(conversations: manyRows());
      backend.onTranscript = (_) async => const [];
      final boundaryKey = GlobalKey();

      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: RepaintBoundary(
            key: boundaryKey,
            child: SessionSearchPage(now: now, onHistoryPick: () {}),
          ),
          overrides: [
            agentConversationBackendProvider.overrideWithValue(backend),
            localRuntimeProvider.overrideWith(
              () => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus)),
            ),
            settingsProvider.overrideWith(() => FakeSettings(const AppSettings(loaded: true))),
            sessionsProvider.overrideWith(() => FakeSessions(sampleSessions())),
            currentSessionProvider.overrideWith(() => FakeCurrentSession('s2')),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Switch full-screen search page to History tab.
      await tester.tap(find.text('历史'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final scopeAll = find.byKey(AgentHistoryView.scopeAllKey);
      final dshChip = find.byKey(AgentHistoryView.agentFilterKey('dsh'));
      final expectedSide = SessionSearchPage.sideFor(tester.getSize(find.byType(SessionSearchPage)).width);
      expect(tester.getRect(scopeAll).left, closeTo(expectedSide, 0.5));

      final selectedFill = Theme.of(tester.element(scopeAll)).colorScheme.onSurface;
      await expectChipTopUnfaded(
        tester,
        boundaryKey: boundaryKey,
        chipFinder: scopeAll,
        expectedFill: selectedFill,
        label: 'SessionSearchPage 全部工作区 (at rest)',
      );

      await tester.ensureVisible(dshChip);
      await tester.pump();
      await tester.tap(dshChip);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      final dshRectBefore = tester.getRect(dshChip);
      await expectChipTopUnfaded(
        tester,
        boundaryKey: boundaryKey,
        chipFinder: dshChip,
        expectedFill: selectedFill,
        label: 'SessionSearchPage DSH (at rest)',
      );

      final listView = find.descendant(of: find.byType(AgentHistoryView), matching: find.byType(ListView));
      final fade = find.ancestor(of: listView, matching: find.byType(ScrollEdgeFade));
      expect(fade, findsOneWidget);
      expect(tester.getRect(fade).top, greaterThanOrEqualTo(dshRectBefore.bottom));

      await tester.drag(listView, const Offset(0, -240));
      await tester.pump();
      expect(tester.getRect(dshChip), dshRectBefore);
      await expectChipTopUnfaded(
        tester,
        boundaryKey: boundaryKey,
        chipFinder: dshChip,
        expectedFill: selectedFill,
        label: 'SessionSearchPage DSH (after scroll)',
      );
      final chipScroll = find.ancestor(of: scopeAll, matching: find.byType(SingleChildScrollView));
      await tester.drag(chipScroll, const Offset(200, 0));
      await tester.pump();
      await expectChipTopUnfaded(
        tester,
        boundaryKey: boundaryKey,
        chipFinder: scopeAll,
        expectedFill: selectedFill,
        label: 'SessionSearchPage 全部工作区 (after scroll)',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('opening a history row when transport/owner closed catches DshClosedException and shows a SnackBar', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      usePhoneSurface(tester);
      final backend = _FakeHistoryBackend();
      backend.onTranscript = (_) async => const [];
      backend.onHistory = (_) async => AgentConversationPage(
          conversations: [
            AgentConversation(
              id: 'c-stale',
              agent: 'claude',
              title: 'Stale Transport Row',
              cwd: '/repo/app',
              status: 'completed',
              updatedAt: now,
              nativeId: 'claude-stale-1',
              canResume: true,
            ),
          ],
        );

      var closed = 0;
      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Scaffold(
            body: AgentHistoryView(onClose: () => closed++, now: now),
          ),
          overrides: [
            agentConversationBackendProvider.overrideWithValue(backend),
            agentWorkbenchProvider.overrideWith(_ThrowingOpenWorkbench.new),
            sessionsProvider.overrideWith(() => FakeSessions(const [])),
            currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
            workspacesProvider.overrideWith(
              () => _FixedWorkspaces(const WorkspacesState(status: WorkspacesStatus.ready, workspaces: [ws])),
            ),
            workspacePrefsProvider.overrideWith(
              () => _FixedWorkspacePrefs(WorkspacePrefs(loaded: true, selected: ws.workspaceId)),
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(AgentHistoryView.rowKey('c-stale')), findsOneWidget);
      await tester.tap(find.byKey(AgentHistoryView.rowKey('c-stale')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(tester.takeException(), isNull);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(closed, 0);
    });

    testWidgets('deletes an external conversation from History after confirmation', (tester) async {
      SharedPreferences.setMockInitialValues({});
      usePhoneSurface(tester);
      final backend = _FakeHistoryBackend();
      final rows = [
        AgentConversation(
          id: 'c-del-1',
          agent: 'claude',
          title: 'Delete me from history',
          cwd: '/repo/app',
          status: 'idle',
          updatedAt: now,
          nativeId: 'claude-del-1',
          canResume: true,
        ),
      ];
      backend.onTranscript = (_) async => const [];
      backend.onHistory = (_) async => AgentConversationPage(
        conversations: [
          for (final r in rows)
            if (!backend.deleteRequests.contains(r.id)) r,
        ],
      );

      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Scaffold(body: AgentHistoryView(onClose: () {}, now: now)),
          overrides: [
            agentConversationBackendProvider.overrideWithValue(backend),
            sessionsProvider.overrideWith(() => FakeSessions(const [])),
            currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
            workspacesProvider.overrideWith(
              () => _FixedWorkspaces(const WorkspacesState(status: WorkspacesStatus.ready, workspaces: [ws])),
            ),
            workspacePrefsProvider.overrideWith(
              () => _FixedWorkspacePrefs(WorkspacePrefs(loaded: true, selected: ws.workspaceId)),
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(AgentHistoryView.deleteButtonKey('c-del-1')), findsOneWidget);
      await tester.tap(find.byKey(AgentHistoryView.deleteButtonKey('c-del-1')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('agent-history-delete-confirm')));
      await tester.pumpAndSettle();

      expect(backend.deleteRequests, ['c-del-1']);
      expect(find.byKey(AgentHistoryView.rowKey('c-del-1')), findsNothing);
    });

    testWidgets(
      'gates archived external history on agentConversationManagementProvider, queries archived external only, and restores explicitly',
      (tester) async {
        final backend = _FakeHistoryBackend()..managementSupported = false;
        final archivedRows = [
          AgentConversation(
            id: 'c-arch-1',
            agent: 'claude',
            title: 'Archived Claude audit',
            cwd: '/repo/app',
            status: 'idle',
            updatedAt: now,
            archived: true,
            canResume: true,
          ),
        ];
        backend.onTranscript = (_) async => const [];
        backend.onHistory = (q) async {
          if (q.archived) {
            return AgentConversationPage(
              conversations: [
                for (final r in archivedRows)
                  if (!backend.updateRequests.any((u) => u.id == r.id && u.archived == false)) r,
              ],
            );
          }
          return const AgentConversationPage(conversations: []);
        };

        // 1. Without management capability, the Archived chip is hidden and archived queries are never sent.
        final container = await _pumpHistory(tester, backend: backend, onClose: () {}, selectedWorkspace: ws);
        expect(find.byKey(AgentHistoryView.archivedFilterKey), findsNothing);
        expect(backend.queries.every((q) => !q.archived), isTrue);

        // 2. With management capability, Archived chip is discoverable, hides DSH filter, and restores explicitly.
        // The capability is probed per backend owner; re-probe it on the same container
        // (a re-pump would reuse the live autoDispose result).
        backend.managementSupported = true;
        backend.queries.clear();
        container.invalidate(agentConversationManagementProvider);
        await tester.pumpAndSettle();
        expect(find.byKey(AgentHistoryView.archivedFilterKey), findsOneWidget);

        // Select DSH first, then toggle Archived -> DSH filter clears and DSH chip hides.
        final dshChip = find.byKey(AgentHistoryView.agentFilterKey('dsh'));
        await tester.ensureVisible(dshChip);
        await tester.tap(dshChip);
        await tester.pumpAndSettle();
        expect(backend.queries.last.agent, 'dsh');

        final archivedChip = find.byKey(AgentHistoryView.archivedFilterKey);
        await tester.ensureVisible(archivedChip);
        await tester.tap(archivedChip);
        await tester.pumpAndSettle();

        expect(backend.queries.last.archived, isTrue);
        expect(backend.queries.last.agent, isNull);
        expect(find.byKey(AgentHistoryView.agentFilterKey('dsh')), findsNothing);
        expect(find.text('Archived Claude audit'), findsOneWidget);
        expect(find.byKey(AgentHistoryView.resumeButtonKey('c-arch-1')), findsNothing);
        expect(find.byKey(AgentHistoryView.restoreButtonKey('c-arch-1')), findsOneWidget);

        // Tap explicit Restore button -> updates archived: false and shows localized archived empty state.
        await tester.tap(find.byKey(AgentHistoryView.restoreButtonKey('c-arch-1')));
        await tester.pumpAndSettle();
        expect(backend.updateRequests, hasLength(1));
        expect(backend.updateRequests.single.id, 'c-arch-1');
        expect(backend.updateRequests.single.archived, isFalse);
        expect(find.byKey(AgentHistoryView.rowKey('c-arch-1')), findsNothing);
        expect(find.text('已归档'), findsAtLeastNWidgets(2)); // chip + empty title
        expect(find.text('还没有对话'), findsOneWidget);
      },
    );

    testWidgets(
      'prioritizes explicit updated titles including provider ID names and opens consistent native and external actions',
      (tester) async {
        final backend = _FakeHistoryBackend()..managementSupported = true;
        backend.onTranscript = (_) async => const [];
        backend.onHistory = (_) async => AgentConversationPage(
          conversations: [
            AgentConversation(
              id: 'c-ext-rename',
              agent: 'codex',
              title: 'Stale history title',
              customTitle: 'codex',
              cwd: '/repo/app',
              status: 'idle',
              updatedAt: now,
              canResume: true,
            ),
            AgentConversation(
              id: 'dsh-s1',
              agent: 'dsh',
              title: 'Stale native title',
              cwd: '/repo/app',
              status: 'idle',
              updatedAt: now.subtract(const Duration(minutes: 1)),
              nativeId: 's1',
            ),
          ],
        );

        SharedPreferences.setMockInitialValues({});
        usePhoneSurface(tester);
        await tester.pumpWidget(
          goldenApp(
            brightness: Brightness.light,
            home: Scaffold(body: AgentHistoryView(onClose: () {}, now: now)),
            overrides: [
              agentConversationBackendProvider.overrideWithValue(backend),
              sessionsProvider.overrideWith(
                () => FakeSessions([
                  SessionSummary(
                    sessionId: 's1',
                    updatedAt: now,
                    running: false,
                    blank: false,
                    agentAvailable: false,
                    cwd: '/repo/app',
                    projections: const SessionProjections(1, {'title': 'Live Renamed Native'}),
                  ),
                ]),
              ),
              currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
              workspacesProvider.overrideWith(
                () => _FixedWorkspaces(const WorkspacesState(status: WorkspacesStatus.ready, workspaces: [ws])),
              ),
              workspacePrefsProvider.overrideWith(
                () => _FixedWorkspacePrefs(WorkspacePrefs(loaded: true, selected: ws.workspaceId)),
              ),
            ],
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('codex'), findsOneWidget);
        expect(find.text('Stale history title'), findsNothing);
        expect(find.text('Live Renamed Native'), findsOneWidget);
        expect(find.text('Stale native title'), findsNothing);

        // Native row actions sheet opens via more button without multi-select.
        await tester.tap(find.byKey(AgentHistoryView.moreActionsButtonKey('dsh-s1')));
        await tester.pumpAndSettle();
        expect(find.text('重命名'), findsOneWidget);
        expect(find.text('归档'), findsOneWidget);
        expect(find.text('多选'), findsNothing);
        Navigator.of(tester.element(find.text('重命名'))).pop();
        await tester.pumpAndSettle();

        // External row actions sheet opens via more button.
        await tester.tap(find.byKey(AgentHistoryView.moreActionsButtonKey('c-ext-rename')));
        await tester.pumpAndSettle();
        expect(find.text('删除对话'), findsOneWidget);
      },
    );
  });
}

class _ThrowingOpenWorkbench extends AgentWorkbenchController {
  @override
  String open(AgentConversation conversation, {String surface = 'chat'}) {
    throw const DshClosedException('Conversation history owner changed');
  }
}
