import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/session_attention_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/agents/agent_conversation_tab_bar.dart';
import 'package:dsh_app/ui/common/status_dot.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';

class _FakeBackend implements AgentConversationBackend {
  final List<AgentConversation> conversations = [];
  int resumeCalls = 0;
  int createCalls = 0;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => const [
    AgentConversationAgent(id: 'dsh', chat: true, cli: false),
    AgentConversationAgent(id: 'claude', models: ['sonnet'], model: 'sonnet', chat: true, cli: true),
    AgentConversationAgent(id: 'codex', models: ['gpt-5'], model: 'gpt-5', chat: true, cli: true),
    AgentConversationAgent(id: 'antigravity', models: ['gemini'], model: 'gemini', chat: true, cli: true),
  ];

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async => AgentConversationPage(
    conversations: [
      for (final c in conversations)
        if (query.scope == 'all' || query.cwd == null || c.cwd == query.cwd) c,
    ],
  );

  @override
  Future<AgentConversation> create({
    required String requestId,
    required String agent,
    String? cwd,
    String? workspaceId,
    String? model,
    String surface = 'chat',
    String? prompt,
  }) async {
    createCalls++;
    throw UnimplementedError();
  }

  @override
  Future<AgentConversation> resume(String id, {required String requestId, String surface = 'chat'}) async {
    resumeCalls++;
    throw UnimplementedError();
  }

  @override
  Future<List<CollaborationItem>> transcript(String id) async => const [];
}

class _FakePendingInteractions extends PendingInteractionsController {
  _FakePendingInteractions(this.initial);

  final Map<String, PendingKind> initial;

  @override
  Map<String, PendingKind> build() => initial;
}

Future<ProviderContainer> _pumpTabBar(
  WidgetTester tester, {
  required _FakeBackend backend,
  required VoidCallback onNew,
  Brightness brightness = Brightness.light,
  Size surfaceSize = const Size(390, 844),
  double textScale = 1.0,
  List<SessionSummary>? sessions,
  Map<String, PendingKind>? pendingInteractions,
  String? currentSession = 's1',
  Workspace? selectedWorkspace,
}) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = Size(surfaceSize.width * 2, surfaceSize.height * 2);
  tester.view.padding = const FakeViewPadding(top: 24 * 2, bottom: 16 * 2);
  tester.view.viewPadding = const FakeViewPadding(top: 24 * 2, bottom: 16 * 2);
  addTearDown(tester.view.reset);

  final now = DateTime.utc(2026, 11, 21, 7, 0);
  await tester.pumpWidget(
    goldenApp(
      brightness: brightness,
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: Scaffold(
            body: SafeArea(
              child: Column(
                children: [
                  AgentConversationTabBar(onNew: onNew),
                  const Expanded(child: SizedBox.shrink()),
                ],
              ),
            ),
          ),
        ),
      ),
      overrides: [
        agentConversationBackendProvider.overrideWithValue(backend),
        sessionsProvider.overrideWith(
          () => FakeSessions(
            sessions ??
                [
                  SessionSummary(
                    sessionId: 's1',
                    updatedAt: now,
                    running: false,
                    blank: false,
                    agentAvailable: false,
                    cwd: '/repo/app',
                    projections: const SessionProjections(1, {'title': 'Native DSH Chat'}),
                  ),
                ],
          ),
        ),
        if (pendingInteractions != null)
          pendingInteractionsProvider.overrideWith(() => _FakePendingInteractions(pendingInteractions)),
        if (selectedWorkspace != null) selectedWorkspaceProvider.overrideWithValue(selectedWorkspace),
        currentSessionProvider.overrideWith(() => FakeCurrentSession(currentSession)),
      ],
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  return ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
}

Future<void> _selectTabFromSheet(WidgetTester tester, String tabKey) async {
  await tester.tap(find.byKey(AgentConversationTabBar.countButtonKey));
  await tester.pumpAndSettle();
  final sheetFinder = find.byKey(AgentConversationTabBar.sheetKey);
  expect(sheetFinder, findsOneWidget);
  final sheetList = find.descendant(of: sheetFinder, matching: find.byType(Scrollable));
  final rowFinder = find.byKey(AgentConversationTabBar.sheetRowKey(tabKey));
  await tester.scrollUntilVisible(rowFinder, 120, scrollable: sheetList);
  await tester.pumpAndSettle();
  await tester.tap(rowFinder);
  await tester.pumpAndSettle();
}

void main() {
  for (final switcher in [false, true]) {
    testWidgets('profile draft names render in the phone ${switcher ? 'switcher rows' : 'active tab'}', (tester) async {
      final container = await _pumpTabBar(tester, backend: _FakeBackend(), onNew: () {}, currentSession: null);
      final wb = container.read(agentWorkbenchProvider.notifier);
      final native = wb.newDraft(const AgentConversationAgent(id: 'dsh'), displayName: 'Native reviewer');
      final external = wb.newDraft(const AgentConversationAgent(id: 'codex'), displayName: 'Build assistant');
      await tester.pumpAndSettle();
      if (switcher) {
        await tester.tap(find.byKey(AgentConversationTabBar.countButtonKey));
        await tester.pumpAndSettle();
      }
      for (final (key, label) in [(native, 'Native reviewer'), (external, 'Build assistant')]) {
        if (!switcher) {
          wb.activate(key);
          await tester.pumpAndSettle();
        }
        final target = switcher ? AgentConversationTabBar.sheetRowKey(key) : AgentConversationTabBar.activeCellKey;
        expect(find.descendant(of: find.byKey(target), matching: find.text(label)), findsOneWidget);
      }
    });
  }

  testWidgets('hidden on legacy / when no workbench tabs are open', (tester) async {
    final backend = _FakeBackend();
    await _pumpTabBar(tester, backend: backend, onNew: () {});
    expect(find.byKey(AgentConversationTabBar.barKey), findsNothing);
  });

  testWidgets('handset compact bar switches via sheet & swipe, tap opens actions, plus triggers onNew, close only closes tab', (
    tester,
  ) async {
    final backend = _FakeBackend();
    final now = DateTime.utc(2026, 11, 21, 7, 0);
    final claudeConv = AgentConversation(
      id: 'ext-claude-1',
      agent: 'claude',
      title: 'Fix auth race',
      cwd: '/repo/app',
      status: 'running',
      updatedAt: now,
      canResume: true,
    );
    final dshConv = AgentConversation(
      id: 'dsh-conv-s1',
      agent: 'dsh',
      title: 'Native DSH Chat',
      cwd: '/repo/app',
      status: 'idle',
      updatedAt: now,
      nativeId: 's1',
    );
    backend.conversations.addAll([dshConv, claudeConv]);

    var newTapped = 0;
    final container = await _pumpTabBar(tester, backend: backend, onNew: () => newTapped++);
    final workbench = container.read(agentWorkbenchProvider.notifier);

    final dshKey = workbench.open(dshConv);
    final draftKey = workbench.newDraft(const AgentConversationAgent(id: 'dsh', chat: true));
    final claudeKey = workbench.open(claudeConv, surface: 'cli');
    await tester.pumpAndSettle();

    // Handset renders count button, single full-width active cell (no multi-pill strip), and +.
    final activeCell = find.byKey(AgentConversationTabBar.activeCellKey);
    expect(find.byKey(AgentConversationTabBar.barKey), findsOneWidget);
    expect(find.byKey(AgentConversationTabBar.countButtonKey), findsOneWidget);
    expect(activeCell, findsOneWidget);
    expect(find.byKey(AgentConversationTabBar.tabPillKey(dshKey)), findsNothing);
    expect(find.byKey(AgentConversationTabBar.tabPillKey(claudeKey)), findsNothing);
    expect(find.text('3'), findsOneWidget);
    expect(container.read(agentWorkbenchProvider).activeKey, claudeKey);
    expect(find.descendant(of: activeCell, matching: find.text('Fix auth race')), findsOneWidget);
    expect(find.descendant(of: activeCell, matching: find.text('Native DSH Chat')), findsNothing);

    // Select native DSH tab via count sheet -> selects native session s1 and updates cell immediately.
    await _selectTabFromSheet(tester, dshKey);
    expect(container.read(currentSessionProvider), 's1');
    expect(container.read(agentWorkbenchProvider).activeKey, dshKey);
    expect(find.descendant(of: activeCell, matching: find.text('Native DSH Chat')), findsOneWidget);

    // Swipe right at the first tab is a no-op (edge resistance, no wrap).
    await tester.fling(activeCell, const Offset(160, 0), 900);
    await tester.pumpAndSettle();
    expect(container.read(agentWorkbenchProvider).activeKey, dshKey);

    // Swipe left on active cell -> switches to next tab (DSH draft, sets currentSessionProvider to null).
    await tester.fling(activeCell, const Offset(-160, 0), 900);
    await tester.pumpAndSettle();
    expect(container.read(currentSessionProvider), isNull);
    expect(container.read(agentWorkbenchProvider).activeKey, draftKey);

    // Swipe left again -> switches to Claude CLI tab.
    await tester.fling(activeCell, const Offset(-160, 0), 900);
    await tester.pumpAndSettle();
    expect(container.read(agentWorkbenchProvider).activeKey, claudeKey);
    expect(find.descendant(of: activeCell, matching: find.text('Fix auth race')), findsOneWidget);

    // Swipe left at the last tab is a no-op (edge resistance, no wrap).
    await tester.fling(activeCell, const Offset(-160, 0), 900);
    await tester.pumpAndSettle();
    expect(container.read(agentWorkbenchProvider).activeKey, claudeKey);

    // Tap + -> invokes onNew.
    await tester.tap(find.byKey(AgentConversationTabBar.newButtonKey));
    await tester.pump();
    expect(newTapped, 1);

    // Tap active Claude CLI cell -> opens action sheet, allows switching surface to Chat.
    await tester.tap(activeCell);
    await tester.pumpAndSettle();
    expect(find.byKey(AgentConversationTabBar.actionSheetKey), findsOneWidget);
    expect(find.byKey(AgentConversationTabBar.actionSwitchChatKey), findsOneWidget);
    await tester.tap(find.byKey(AgentConversationTabBar.actionSwitchChatKey));
    await tester.pumpAndSettle();
    expect(container.read(agentWorkbenchProvider).activeTab?.surface, 'chat');

    // Tap active Claude tab again -> Close tab removes ONLY the tab (never stops/deletes host conversation).
    await tester.tap(activeCell);
    await tester.pumpAndSettle();
    expect(find.byKey(AgentConversationTabBar.actionSwitchCliKey), findsOneWidget);
    await tester.tap(find.byKey(AgentConversationTabBar.actionCloseTabKey));
    await tester.pumpAndSettle();
    expect(container.read(agentWorkbenchProvider).tabs.map((t) => t.key), isNot(contains(claudeKey)));
    expect(backend.conversations.any((c) => c.id == claudeConv.id && c.status == 'running'), isTrue);
    expect(backend.createCalls, 0);
    expect(backend.resumeCalls, 0);
  });

  testWidgets(
    'handset regression: selecting 6th tab via sheet or sidebar shows it immediately without scrolling and switching back updates title',
    (tester) async {
      final backend = _FakeBackend();
      final now = DateTime.utc(2026, 11, 21, 7, 0);
      final sessions = [
        SessionSummary(
          sessionId: 's1',
          updatedAt: now,
          running: false,
          blank: false,
          agentAvailable: false,
          cwd: '/repo/app',
          projections: const SessionProjections(1, {'title': 'Native Home Thread'}),
        ),
      ];
      final conv1 = AgentConversation(
        id: 'codex-1',
        agent: 'codex',
        title: 'Remember the code Cedar-1A',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: now,
      );
      final conv2 = AgentConversation(
        id: 'ag-1',
        agent: 'antigravity',
        title: 'Birch-2B',
        cwd: '/repo/app',
        status: 'idle',
        updatedAt: now,
      );
      final conv3 = AgentConversation(
        id: 'claude-1',
        agent: 'claude',
        title: 'Maple-3C',
        cwd: '/repo/app',
        status: 'idle',
        updatedAt: now,
      );
      final conv4 = AgentConversation(
        id: 'codex-2',
        agent: 'codex',
        title: 'Spruce-5E',
        cwd: '/repo/app',
        status: 'waiting',
        updatedAt: now,
      );
      // Same provider as conv2 ('antigravity'), distinct title, 6th tab overall.
      final conv6Larch = AgentConversation(
        id: 'ag-larch',
        agent: 'antigravity',
        title: 'Larch-4N',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: now,
      );
      backend.conversations.addAll([conv1, conv2, conv3, conv4, conv6Larch]);

      final container = await _pumpTabBar(
        tester,
        backend: backend,
        onNew: () {},
        sessions: sessions,
        currentSession: 's1',
      );
      final workbench = container.read(agentWorkbenchProvider.notifier);

      // Opening 5 external tabs captures native:s1 as tab #1 -> 6 open tabs total, Larch-4N is #6.
      final k1 = workbench.open(conv1);
      final k2 = workbench.open(conv2);
      workbench.open(conv3);
      workbench.open(conv4);
      final k6 = workbench.open(conv6Larch);
      await tester.pumpAndSettle();

      final bar = find.byKey(AgentConversationTabBar.barKey);
      final activeCell = find.byKey(AgentConversationTabBar.activeCellKey);
      expect(container.read(agentWorkbenchProvider).tabs, hasLength(6));
      expect(find.descendant(of: find.byKey(AgentConversationTabBar.countButtonKey), matching: find.text('6')), findsOneWidget);

      // 6th tab (Larch-4N) is immediately visible in the active cell with zero manual scrolling;
      // unrelated earlier tabs are NOT cluttering the handset bar.
      expect(find.descendant(of: activeCell, matching: find.text('Larch-4N')), findsOneWidget);
      expect(find.descendant(of: bar, matching: find.text('Remember the code Cedar-1A')), findsNothing);
      expect(find.descendant(of: bar, matching: find.text('Native Home Thread')), findsNothing);
      expect(
        tester.widget<StatusDot>(find.descendant(of: activeCell, matching: find.byType(StatusDot))).tone,
        StatusTone.busy,
      );

      // Switch to earlier same-provider tab (#3 Birch-2B) via sidebar/workbench activation -> title updates immediately.
      workbench.activate(k2);
      await tester.pumpAndSettle();
      expect(find.descendant(of: activeCell, matching: find.text('Birch-2B')), findsOneWidget);
      expect(find.descendant(of: activeCell, matching: find.text('Larch-4N')), findsNothing);

      // Select 6th tab (Larch-4N) via the count sheet -> immediately shown without manual scrolling.
      await _selectTabFromSheet(tester, k6);
      expect(container.read(agentWorkbenchProvider).activeKey, k6);
      expect(find.descendant(of: activeCell, matching: find.text('Larch-4N')), findsOneWidget);

      // Switch back to first external tab (#2 Cedar-1A) via sheet -> title updates cleanly.
      await _selectTabFromSheet(tester, k1);
      expect(container.read(agentWorkbenchProvider).activeKey, k1);
      expect(find.descendant(of: activeCell, matching: find.text('Remember the code Cedar-1A')), findsOneWidget);

      // Switch back to native DSH tab (#1) via sidebar `showNative` -> title updates to Native Home Thread.
      workbench.showNative('s1');
      await tester.pumpAndSettle();
      expect(find.descendant(of: activeCell, matching: find.text('Native Home Thread')), findsOneWidget);

      // Re-select 6th tab directly via sidebar `open(conv6Larch)` -> immediately shows Larch-4N again.
      workbench.open(conv6Larch);
      await tester.pumpAndSettle();
      expect(find.descendant(of: activeCell, matching: find.text('Larch-4N')), findsOneWidget);
    },
  );

  testWidgets('wide view keeps multi-tab pill strip, inline close, direct pill switching, and reveals active tab', (
    tester,
  ) async {
    final backend = _FakeBackend();
    final now = DateTime.utc(2026, 11, 21, 7, 0);
    final claudeConv = AgentConversation(
      id: 'wide-claude',
      agent: 'claude',
      title: 'Wide Claude Task',
      cwd: '/repo/app',
      status: 'running',
      updatedAt: now,
    );
    final codexConv = AgentConversation(
      id: 'wide-codex',
      agent: 'codex',
      title: 'Wide Codex Task',
      cwd: '/repo/app',
      status: 'waiting',
      updatedAt: now,
    );
    final larchConv = AgentConversation(
      id: 'wide-ag-6',
      agent: 'antigravity',
      title: 'Larch-4N',
      cwd: '/repo/app',
      status: 'running',
      updatedAt: now,
    );
    backend.conversations.addAll([
      claudeConv,
      codexConv,
      AgentConversation(id: 'wide-3', agent: 'claude', title: 'Alpha Thread', cwd: '/repo/app', status: 'idle', updatedAt: now),
      AgentConversation(id: 'wide-4', agent: 'codex', title: 'Beta Thread', cwd: '/repo/app', status: 'idle', updatedAt: now),
      larchConv,
    ]);

    var newTapped = 0;
    final container = await _pumpTabBar(
      tester,
      backend: backend,
      onNew: () => newTapped++,
      surfaceSize: const Size(960, 720),
    );
    final workbench = container.read(agentWorkbenchProvider.notifier);

    final claudeKey = workbench.open(claudeConv, surface: 'cli');
    final codexKey = workbench.open(codexConv);
    workbench.open(backend.conversations[2]);
    workbench.open(backend.conversations[3]);
    final larchKey = workbench.open(larchConv);
    await tester.pumpAndSettle();

    // Wide uses multi-pill strip, not handset compact cell.
    expect(find.byKey(AgentConversationTabBar.activeCellKey), findsNothing);
    expect(find.byKey(AgentConversationTabBar.tabPillKey(larchKey)), findsOneWidget);
    expect(find.byKey(AgentConversationTabBar.tabPillKey(claudeKey)), findsOneWidget);
    expect(find.byKey(AgentConversationTabBar.tabPillKey(codexKey)), findsOneWidget);

    // 6th tab (Larch-4N) is auto-revealed inside the wide bar viewport.
    final barRect = tester.getRect(find.byKey(AgentConversationTabBar.barKey));
    final larchRect = tester.getRect(find.byKey(AgentConversationTabBar.tabPillKey(larchKey)));
    expect(larchRect.right, lessThanOrEqualTo(barRect.right));
    expect(larchRect.left, greaterThanOrEqualTo(barRect.left));

    // Tap Codex pill directly on the wide strip.
    await tester.ensureVisible(find.byKey(AgentConversationTabBar.tabPillKey(codexKey)));
    await tester.tap(find.byKey(AgentConversationTabBar.tabPillKey(codexKey)));
    await tester.pumpAndSettle();
    expect(container.read(agentWorkbenchProvider).activeKey, codexKey);
    expect(
      tester
          .widget<StatusDot>(
            find.descendant(of: find.byKey(AgentConversationTabBar.tabPillKey(codexKey)), matching: find.byType(StatusDot)),
          )
          .tone,
      StatusTone.warn,
    );

    // Inline close on active Codex pill removes ONLY the tab.
    await tester.tap(find.byKey(AgentConversationTabBar.tabCloseKey(codexKey)));
    await tester.pumpAndSettle();
    expect(container.read(agentWorkbenchProvider).tabs.map((t) => t.key), isNot(contains(codexKey)));
    expect(backend.conversations.any((c) => c.id == codexConv.id && c.status == 'waiting'), isTrue);

    // Plus button works on wide strip too.
    await tester.tap(find.byKey(AgentConversationTabBar.newButtonKey));
    await tester.pump();
    expect(newTapped, 1);
  });

  testWidgets('count sheet lists open tabs, switches on tap, and swipe-dismisses tab only', (tester) async {
    final backend = _FakeBackend();
    final now = DateTime.utc(2026, 11, 21, 7, 0);
    final c1 = AgentConversation(
      id: 'ext-1',
      agent: 'claude',
      title: 'Claude Review',
      cwd: '/repo/app',
      status: 'running',
      updatedAt: now,
    );
    final c2 = AgentConversation(
      id: 'ext-2',
      agent: 'codex',
      title: 'Codex Patch',
      cwd: '/repo/app',
      status: 'waiting',
      updatedAt: now,
    );

    final container = await _pumpTabBar(tester, backend: backend, onNew: () {});
    final workbench = container.read(agentWorkbenchProvider.notifier);
    final k1 = workbench.open(c1);
    final k2 = workbench.open(c2);
    await tester.pumpAndSettle();
    expect(container.read(agentWorkbenchProvider).activeKey, k2);

    // Horizontal swipe right on count button switches to previous tab (k1).
    await tester.fling(find.byKey(AgentConversationTabBar.countButtonKey), const Offset(160, 0), 900);
    await tester.pumpAndSettle();
    expect(container.read(agentWorkbenchProvider).activeKey, k1);

    // Open count sheet.
    await tester.tap(find.byKey(AgentConversationTabBar.countButtonKey));
    await tester.pumpAndSettle();
    expect(find.byKey(AgentConversationTabBar.sheetKey), findsOneWidget);
    expect(find.byKey(AgentConversationTabBar.sheetRowKey(k1)), findsOneWidget);
    expect(find.byKey(AgentConversationTabBar.sheetRowKey(k2)), findsOneWidget);

    // Swipe k2 in sheet to close only the tab (native:s1 and k1 stay open).
    await tester.drag(find.byKey(AgentConversationTabBar.sheetRowKey(k2)), const Offset(-400, 0));
    await tester.pumpAndSettle();
    expect(container.read(agentWorkbenchProvider).tabs.map((t) => t.key), isNot(contains(k2)));
    expect(container.read(agentWorkbenchProvider).tabs.map((t) => t.key), contains(k1));
  });

  testWidgets(
    'switcher labels only unbound drafts as Draft, resolves known native DSH status or omits unknown, and preserves external tabs',
    (tester) async {
      final backend = _FakeBackend();
      final now = DateTime.utc(2026, 11, 21, 7, 0);
      final sessions = [
        SessionSummary(
          sessionId: 's-idle',
          updatedAt: now,
          running: false,
          blank: false,
          agentAvailable: false,
          cwd: '/repo/app',
          projections: const SessionProjections(1, {'title': 'Idle Native DSH'}),
        ),
        SessionSummary(
          sessionId: 's-running',
          updatedAt: now,
          running: true,
          blank: false,
          agentAvailable: false,
          cwd: '/repo/app',
          projections: const SessionProjections(1, {'title': 'Running Native DSH'}),
        ),
        SessionSummary(
          sessionId: 's-waiting',
          updatedAt: now,
          running: true,
          blank: false,
          agentAvailable: false,
          cwd: '/repo/app',
          projections: const SessionProjections(1, {'title': 'Waiting Native DSH'}),
        ),
      ];
      final claudeConv = AgentConversation(
        id: 'ext-claude-live',
        agent: 'claude',
        title: 'Claude Live',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: now,
      );
      backend.conversations.add(claudeConv);

      final container = await _pumpTabBar(
        tester,
        backend: backend,
        onNew: () {},
        sessions: sessions,
        pendingInteractions: const {'s-waiting': PendingKind.approval},
        currentSession: 's-idle',
      );
      final workbench = container.read(agentWorkbenchProvider.notifier);

      // Opening an external tab captures current native session `s-idle` as a persisted DSH tab (`conversation == null`).
      final extLiveKey = workbench.open(claudeConv, surface: 'cli');
      final extDraftKey = workbench.newDraft(const AgentConversationAgent(id: 'claude', chat: true));
      final dshDraftKey = workbench.newDraft(const AgentConversationAgent(id: 'dsh', chat: true));
      workbench.showNative('s-running');
      workbench.showNative('s-waiting');
      workbench.showNative('s-unknown');
      await tester.pumpAndSettle();

      // Active handset cell reflects live native DSH running/waiting status when those tabs are active.
      final activeCell = find.byKey(AgentConversationTabBar.activeCellKey);
      await _selectTabFromSheet(tester, 'native:s-running');
      expect(find.descendant(of: activeCell, matching: find.text('Running Native DSH')), findsOneWidget);
      expect(
        tester.widget<StatusDot>(find.descendant(of: activeCell, matching: find.byType(StatusDot))).tone,
        StatusTone.busy,
      );

      // Swipe left from s-running -> s-waiting (next tab) reflects live waiting dot immediately.
      await tester.fling(activeCell, const Offset(-160, 0), 900);
      await tester.pumpAndSettle();
      expect(find.descendant(of: activeCell, matching: find.text('Waiting Native DSH')), findsOneWidget);
      expect(
        tester.widget<StatusDot>(find.descendant(of: activeCell, matching: find.byType(StatusDot))).tone,
        StatusTone.warn,
      );

      // Open phone tab switcher sheet.
      await tester.tap(find.byKey(AgentConversationTabBar.countButtonKey));
      await tester.pumpAndSettle();

      final sheetFinder = find.byKey(AgentConversationTabBar.sheetKey);
      expect(sheetFinder, findsOneWidget);
      final l10n = tester.element(sheetFinder).l10n;
      final sheetList = find.descendant(of: sheetFinder, matching: find.byType(Scrollable));

      Future<void> expectRowSubtitle(String tabKey, String expectedSubtitle, {bool mustNotShowDraft = false}) async {
        final rowFinder = find.byKey(AgentConversationTabBar.sheetRowKey(tabKey));
        await tester.scrollUntilVisible(rowFinder, 120, scrollable: sheetList);
        await tester.pumpAndSettle();
        final columnTexts = tester
            .widgetList<Text>(
              find.descendant(
                of: find.descendant(of: rowFinder, matching: find.byType(Column)),
                matching: find.byType(Text),
              ),
            )
            .toList();
        expect(columnTexts, hasLength(2));
        final subtitle = columnTexts[1].data;
        expect(subtitle, expectedSubtitle);
        if (mustNotShowDraft) {
          expect(subtitle, isNot(contains(l10n.agentSidebarDraftBadge)));
        }
      }

      // Check rows in list order so downward scrolling reaches every lazy ListView item.
      await expectRowSubtitle('native:s-idle', 'DSH · ${l10n.agentSidebarStatusIdle}', mustNotShowDraft: true);
      await expectRowSubtitle(
        extLiveKey,
        'Claude Code · ${l10n.agentSidebarStatusRunning} · ${l10n.agentSidebarSurfaceCli}',
      );
      await expectRowSubtitle(extDraftKey, 'Claude Code · ${l10n.agentSidebarDraftBadge}');
      await expectRowSubtitle(dshDraftKey, 'DSH · ${l10n.agentSidebarDraftBadge}');
      await expectRowSubtitle('native:s-running', 'DSH · ${l10n.agentSidebarStatusRunning}', mustNotShowDraft: true);
      await expectRowSubtitle('native:s-waiting', 'DSH · ${l10n.agentSidebarStatusWaiting}', mustNotShowDraft: true);
      await expectRowSubtitle('native:s-unknown', 'DSH', mustNotShowDraft: true);
    },
  );

  for (final (label, size) in [('handset', const Size(390, 844)), ('wide', const Size(960, 720))]) {
    testWidgets('renders cleanly on $label in dark mode at 1.3x text scale', (tester) async {
      final backend = _FakeBackend();
      final now = DateTime.utc(2026, 11, 21, 7, 0);
      final container = await _pumpTabBar(
        tester,
        backend: backend,
        onNew: () {},
        brightness: Brightness.dark,
        surfaceSize: size,
        textScale: 1.3,
      );
      final workbench = container.read(agentWorkbenchProvider.notifier);
      workbench.open(
        AgentConversation(
          id: 'ext-long-1',
          agent: 'antigravity',
          title: 'Very long conversation title that must truncate smoothly at 1.3 scale',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: now,
        ),
        surface: 'cli',
      );
      final secondKey = workbench.open(
        AgentConversation(
          id: 'ext-long-2',
          agent: 'claude',
          title: 'Second tab in dark mode',
          cwd: '/repo/app',
          status: 'waiting',
          updatedAt: now,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(AgentConversationTabBar.barKey), findsOneWidget);
      if (label == 'handset') {
        expect(find.byKey(AgentConversationTabBar.activeCellKey), findsOneWidget);
        expect(find.byKey(AgentConversationTabBar.tabPillKey(secondKey)), findsNothing);
      } else {
        expect(find.byKey(AgentConversationTabBar.activeCellKey), findsNothing);
        expect(find.byKey(AgentConversationTabBar.tabPillKey(secondKey)), findsOneWidget);
      }
    });
  }

  testWidgets(
    'cross-workspace external tab with non-placeholder title resolves authoritative host Idle status over stale Running in tab bar and sheet',
    (tester) async {
      final backend = _FakeBackend();
      final now = DateTime.utc(2026, 11, 22, 7, 30);
      final staleRunning = AgentConversation(
        id: 'ext-claude-cross-ws',
        agent: 'claude',
        title: 'Audit Auth Guard',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: now,
        canResume: true,
      );
      // Host authoritative row (returned via scope: 'all' because selectedWorkspace is /repo/other-ws) is now Idle.
      backend.conversations.add(
        AgentConversation(
          id: 'ext-claude-cross-ws',
          agent: 'claude',
          title: 'Audit Auth Guard',
          cwd: '/repo/app',
          status: 'idle',
          updatedAt: now.add(const Duration(minutes: 1)),
          canResume: true,
        ),
      );

      final container = await _pumpTabBar(
        tester,
        backend: backend,
        onNew: () {},
        selectedWorkspace: const Workspace(
          workspaceId: 'ws-other',
          title: 'Other',
          path: '/repo/other-ws',
          sessionIds: [],
        ),
      );
      final key = container.read(agentWorkbenchProvider.notifier).open(staleRunning);
      await tester.pumpAndSettle();

      // Active cell must reflect host Idle (no busy StatusDot).
      final activeCell = find.byKey(AgentConversationTabBar.activeCellKey);
      expect(find.descendant(of: activeCell, matching: find.byType(StatusDot)), findsNothing);

      // Open Tabs sheet must also show Idle, not stale Running.
      await tester.tap(find.byKey(AgentConversationTabBar.countButtonKey));
      await tester.pumpAndSettle();
      final sheetFinder = find.byKey(AgentConversationTabBar.sheetKey);
      final l10n = tester.element(sheetFinder).l10n;
      final row = find.byKey(AgentConversationTabBar.sheetRowKey(key));
      expect(find.descendant(of: row, matching: find.text('Claude Code · ${l10n.agentSidebarStatusIdle}')), findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.textContaining(l10n.agentSidebarStatusRunning)),
        findsNothing,
      );
    },
  );
}
