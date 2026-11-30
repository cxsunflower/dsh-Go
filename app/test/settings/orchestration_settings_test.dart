// 设置 › 编排: the page reads what the host itself answers — the Agent Teams
// bundle, the host's own read-only worker list, the native DSH subagent
// limits — and opens the page that owns each of them. Opening it must not read
// a collaboration board (that lets the host keep dispatching ready tasks), and
// the board entry only ever names the conversation that is on screen.

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/runtime/runtime_state.dart' show LocalRuntimeState, localRuntimeProvider;
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/agents_state.dart' show agentTeamBundle;
import 'package:dsh_app/state/collaboration_state.dart' show collaborationBoardProvider;
import 'package:dsh_app/state/orchestration_workers_state.dart';
import 'package:dsh_app/state/sessions_state.dart' show currentSessionProvider, sessionsProvider;
import 'package:dsh_app/ui/agents/agent_ui_preferences.dart';
import 'package:dsh_app/ui/agents/orchestration_settings_page.dart';
import 'package:dsh_app/ui/agents/team_page.dart';
import 'package:dsh_app/ui/common/list_page_row.dart';
import 'package:dsh_app/ui/engine_settings/namespace_copy.dart' show copyOf;
import 'package:dsh_app/ui/engine_settings/schema_fields.dart' show FieldUnit, formatFieldNumber;
import 'package:dsh_app/ui/shell/page_frame.dart' show GlassIconButton;
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import '../engine_settings/support.dart' show FakeSettingsHost, engineOverrides, fakeClient, pumpPage, settle;
import '../shell/golden_harness.dart' show FakeCurrentSession, FakeRuntime, FakeSessions, runningStatus;

final _zh = lookupL10n(AppLocale.zhCN);

/// Stands in for `GET /dsh-go/v1/collaboration/workers`.
class _FakeWorkers implements OrchestrationWorkersBackend {
  _FakeWorkers(this.answer);

  /// Null: an older host without the route.
  List<String>? answer;
  Object? error;
  int reads = 0;

  @override
  Future<List<String>?> workers() async {
    reads++;
    if (error case final error?) throw error;
    return answer;
  }
}

SessionSummary _session(String id, {String? origin, String? parentSessionId, Map<String, Object?>? agentTeam}) =>
    SessionSummary(
      sessionId: id,
      updatedAt: DateTime.utc(2026, 11, 22, 12),
      running: false,
      blank: false,
      agentAvailable: true,
      cwd: '/repo/demo',
      origin: origin,
      parentSessionId: parentSessionId,
      projections: SessionProjections(5, {'title': 'Chat', 'agentTeam': ?agentTeam}),
    );

/// The official Agent Teams bundle as `pluginManager/listBundles` reports it.
Map<String, Object?> _teamBundle({bool enabled = true}) => {
  'name': agentTeamBundle,
  'official': true,
  'availability': 'profile',
  'version': '0.1.27',
  'enabled': enabled,
  'installed': true,
  'rows': <Object?>[],
  'overrides': <Object?>[],
};

List<Override> _overrides({
  required _FakeWorkers workers,
  List<SessionSummary> sessions = const [],
  String? currentSession,
  AgentUiPreferences prefs = const AgentUiPreferences(),
  DshClient? client,
}) => [
  ...engineOverrides(client),
  // The app's runtime bridge opens a platform event channel; these pages never
  // need it, so keep the engine state static.
  localRuntimeProvider.overrideWith(() => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus))),
  orchestrationWorkersBackendProvider.overrideWithValue(workers),
  agentUiPreferencesProvider.overrideWithBuild((_, _) => prefs),
  sessionsProvider.overrideWith(() => FakeSessions(sessions)),
  currentSessionProvider.overrideWith(() => FakeCurrentSession(currentSession)),
];

ListPageRow _row(WidgetTester tester, Key key) => tester.widget<ListPageRow>(find.byKey(key));

/// Rows below the fold live in a lazy list: scroll one into view first.
Future<ListPageRow> _rowAt(WidgetTester tester, Key key) async {
  final target = find.byKey(key);
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(target, 200, scrollable: find.byType(Scrollable).first);
    await settle(tester);
  }
  return tester.widget<ListPageRow>(target);
}

/// Rows below the fold live in a lazy list: bring one into view first.
Future<void> _tap(WidgetTester tester, Key key) async {
  final target = find.byKey(key);
  if (target.evaluate().isEmpty) {
    await tester.scrollUntilVisible(target, 200, scrollable: find.byType(Scrollable).first);
    await settle(tester);
  }
  await tester.tap(target);
  await settle(tester);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.empty();
  });

  group('what this host advertises', () {
    testWidgets('the host’s own worker list, not the app catalog, drives the workers row', (tester) async {
      final host = FakeSettingsHost()..bundles = [_teamBundle()];
      final client = await fakeClient(host);
      // The host says Codex can take tasks; the app catalog also lists a
      // chat-only Gemini CLI and a disabled Codex, neither of which counts.
      final workers = _FakeWorkers(['dsh', 'codex']);
      await pumpPage(
        tester,
        const OrchestrationSettingsPage(),
        overrides: _overrides(
          client: client,
          workers: workers,
          prefs: const AgentUiPreferences(permissionModes: {'codex': 'read-only', 'claude': 'workspace-write'}),
        ),
      );

      expect(_row(tester, OrchestrationSettingsPage.workersRowKey).subtitle, _zh.orchestrationWorkersList('DSH, Codex', 2));
      expect(
        _row(tester, OrchestrationSettingsPage.accessRowKey).subtitle,
        _zh.orchestrationAccessReadOnly,
        reason: 'Codex is the only external worker and it starts read-only',
      );

      // The bundle row reports the host's own row for it.
      expect(_row(tester, OrchestrationSettingsPage.hostCollabRowKey).subtitle, _zh.orchestrationHostCollabOn);
      expect(
        find.descendant(
          of: find.byKey(OrchestrationSettingsPage.hostCollabRowKey),
          matching: find.text(_zh.stateInventoryEnabled),
        ),
        findsOneWidget,
      );

      // The DSH subagent limits come from the engine's own namespace.
      String limit(String key) => formatFieldNumber(
        key == 'maxDepth' ? 1 : 8,
        FieldUnit.plain,
        copyOf('subagent', [key]),
      );
      expect(_row(tester, OrchestrationSettingsPage.subagentDepthRowKey).subtitle, limit('maxDepth'));
      expect(_row(tester, OrchestrationSettingsPage.subagentConcurrencyRowKey).subtitle, limit('maxActiveSubagents'));
    });

    testWidgets('an empty host list, a missing route, and a failed read each say their own thing', (tester) async {
      final host = FakeSettingsHost();
      final client = await fakeClient(host);
      final workers = _FakeWorkers(const []);
      await pumpPage(
        tester,
        const OrchestrationSettingsPage(),
        overrides: _overrides(client: client, workers: workers),
      );
      expect(_row(tester, OrchestrationSettingsPage.workersRowKey).subtitle, _zh.orchestrationWorkersNone);
      expect((await _rowAt(tester, OrchestrationSettingsPage.boardRowKey)).subtitle, _zh.orchestrationBoardNone);

      // An older host: no workers route at all.
      workers.answer = null;
      await tester.tap(find.byKey(OrchestrationSettingsPage.refreshButtonKey));
      await settle(tester);
      expect(_row(tester, OrchestrationSettingsPage.workersRowKey).subtitle, _zh.orchestrationWorkersUnavailable);
      expect(_row(tester, OrchestrationSettingsPage.accessRowKey).subtitle, _zh.orchestrationAccessUnavailable);
      expect((await _rowAt(tester, OrchestrationSettingsPage.boardRowKey)).subtitle, _zh.orchestrationBoardUnavailable);
      expect((await _rowAt(tester, OrchestrationSettingsPage.boardRowKey)).onTap, isNull);

      // A host that recognises the route but fails.
      workers
        ..error = StateError('host offline')
        ..answer = const ['dsh'];
      await tester.tap(find.byKey(OrchestrationSettingsPage.refreshButtonKey));
      await settle(tester);
      expect(_row(tester, OrchestrationSettingsPage.workersRowKey).subtitle, _zh.orchestrationWorkersFailed);
    });

    test('access splits the host’s workers by the saved per-agent mode', () {
      const prefs = AgentUiPreferences(permissionModes: {'codex': 'read-only', 'claude': 'acceptEdits'});
      final access = orchestrationAccess(const ['dsh', 'codex', 'claude'], prefs);
      expect(access.writable, ['claude']);
      expect(access.readOnly, ['codex'], reason: 'DSH subagents follow each task’s own write flag');
    });

    testWidgets('Refresh re-reads the bundle: missing, then off, then on', (tester) async {
      final host = FakeSettingsHost();
      final client = await fakeClient(host);
      final workers = _FakeWorkers(const ['dsh']);
      await pumpPage(
        tester,
        const OrchestrationSettingsPage(),
        overrides: _overrides(client: client, workers: workers),
      );

      expect(_row(tester, OrchestrationSettingsPage.hostCollabRowKey).subtitle, _zh.orchestrationHostCollabMissing);
      expect(
        find.descendant(
          of: find.byKey(OrchestrationSettingsPage.hostCollabRowKey),
          matching: find.text(_zh.orchestrationNotOffered),
        ),
        findsOneWidget,
      );

      host.bundles = [_teamBundle(enabled: false)];
      await tester.tap(find.byKey(OrchestrationSettingsPage.refreshButtonKey));
      await settle(tester);
      expect(_row(tester, OrchestrationSettingsPage.hostCollabRowKey).subtitle, _zh.orchestrationHostCollabOff);
      expect(
        find.descendant(
          of: find.byKey(OrchestrationSettingsPage.hostCollabRowKey),
          matching: find.text(_zh.stateInventoryDisabled),
        ),
        findsOneWidget,
      );

      host.bundles = [_teamBundle()];
      await tester.tap(find.byKey(OrchestrationSettingsPage.refreshButtonKey));
      await settle(tester);
      expect(_row(tester, OrchestrationSettingsPage.hostCollabRowKey).subtitle, _zh.orchestrationHostCollabOn);
    });

    testWidgets('offline: every row is inert and says why', (tester) async {
      final workers = _FakeWorkers(const ['dsh']);
      await pumpPage(
        tester,
        const OrchestrationSettingsPage(),
        overrides: _overrides(workers: workers, currentSession: 'chat-1'),
      );
      expect(_row(tester, OrchestrationSettingsPage.hostCollabRowKey).subtitle, _zh.orchestrationOffline);
      expect(_row(tester, OrchestrationSettingsPage.workersRowKey).subtitle, _zh.orchestrationOffline);
      expect((await _rowAt(tester, OrchestrationSettingsPage.boardRowKey)).subtitle, _zh.orchestrationBoardOffline);
      expect((await _rowAt(tester, OrchestrationSettingsPage.boardRowKey)).onTap, isNull);
      expect((await _rowAt(tester, OrchestrationSettingsPage.cleanupRowKey)).onTap, isNull);
      final refresh = tester.widget<GlassIconButton>(find.byKey(OrchestrationSettingsPage.refreshButtonKey));
      expect(refresh.onPressed, isNull, reason: 'nothing on the host can be re-read while offline');
      expect(workers.reads, 0, reason: 'no host, no question');
    });
  });

  group('the board entry', () {
    testWidgets('an ordinary DSH chat is a Lead: its board opens on the Collab tab, unread', (tester) async {
      final host = FakeSettingsHost();
      final client = await fakeClient(host);
      await pumpPage(
        tester,
        const OrchestrationSettingsPage(),
        overrides: _overrides(
          client: client,
          workers: _FakeWorkers(const ['dsh']),
          sessions: [_session('chat-1')],
          currentSession: 'chat-1',
        ),
      );

      expect((await _rowAt(tester, OrchestrationSettingsPage.boardRowKey)).subtitle, _zh.orchestrationBoardReady);

      // Opening the page must not have read the board: reading one lets the
      // host keep dispatching tasks that are already ready.
      final container = ProviderScope.containerOf(
        tester.element(find.byType(OrchestrationSettingsPage)),
        listen: false,
      );
      expect(container.exists(collaborationBoardProvider('chat-1')), isFalse);

      await _tap(tester, OrchestrationSettingsPage.boardRowKey);
      final page = tester.widget<TeamPage>(find.byType(TeamPage));
      expect(page.initialCollab, isTrue);
      expect(page.sessionId, 'chat-1');
    });

    testWidgets('a subagent conversation is still the visible conversation', (tester) async {
      // The host's own `resolveLead` refuses subagents, so this page does not
      // try to tell them apart from the session list: the row follows what is
      // visible, and the board answers for itself.
      final host = FakeSettingsHost();
      final client = await fakeClient(host);
      await pumpPage(
        tester,
        const OrchestrationSettingsPage(),
        overrides: _overrides(
          client: client,
          workers: _FakeWorkers(const ['dsh']),
          sessions: [_session('child-1', origin: 'subagent', parentSessionId: 'lead-1')],
          currentSession: 'child-1',
        ),
      );
      expect((await _rowAt(tester, OrchestrationSettingsPage.boardRowKey)).subtitle, _zh.orchestrationBoardReady);
    });

    testWidgets('an external draft on screen never acts on a hidden native conversation', (tester) async {
      final host = FakeSettingsHost();
      final client = await fakeClient(host);
      await pumpPage(
        tester,
        const OrchestrationSettingsPage(),
        overrides: _overrides(
          client: client,
          workers: _FakeWorkers(const ['dsh', 'codex']),
          sessions: [_session('chat-1')],
          currentSession: 'chat-1',
        ),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(OrchestrationSettingsPage)),
        listen: false,
      );
      // The native chat is still the current session; an external agent takes
      // the screen, which hides it.
      container.read(agentWorkbenchProvider.notifier).newDraft(
        const AgentConversationAgent(id: 'codex', chat: true, cli: true),
      );
      await settle(tester);
      expect(container.read(currentSessionProvider), 'chat-1');
      expect(container.read(visibleNativeSessionProvider), isNull);

      expect((await _rowAt(tester, OrchestrationSettingsPage.boardRowKey)).subtitle, _zh.orchestrationBoardExternal);
      expect(
        (await _rowAt(tester, OrchestrationSettingsPage.boardRowKey)).onTap,
        isNull,
        reason: 'the hidden conversation must not be acted on',
      );
      await tester.tap(find.byKey(OrchestrationSettingsPage.boardRowKey), warnIfMissed: false);
      await settle(tester);
      expect(find.byType(TeamPage), findsNothing);
    });

    test('board states follow the conversation on screen, not a hidden selection', () {
      OrchestrationBoardState state({
        bool connected = true,
        bool offered = true,
        String? current,
        String? visible,
      }) => orchestrationBoardState(
        connected: connected,
        boardOffered: offered,
        currentSessionId: current,
        visibleNativeSessionId: visible,
      );

      expect(state(connected: false, current: 'lead-1', visible: 'lead-1'), OrchestrationBoardState.offline);
      expect(state(offered: false, current: 'lead-1', visible: 'lead-1'), OrchestrationBoardState.unavailable);
      expect(state(), OrchestrationBoardState.noChat);
      expect(state(current: 'lead-1'), OrchestrationBoardState.external);
      expect(
        state(visible: 'lead-1'),
        OrchestrationBoardState.ready,
        reason: 'a visible native conversation may open its board even with no other conversation',
      );
    });
  });

  testWidgets('rows that change something open the pages that own it', (tester) async {
    final host = FakeSettingsHost()..bundles = [_teamBundle()];
    final client = await fakeClient(host);
    await pumpPage(
      tester,
      const OrchestrationSettingsPage(),
      overrides: _overrides(client: client, workers: _FakeWorkers(const ['dsh'])),
    );

    await _tap(tester, OrchestrationSettingsPage.subagentDepthRowKey);
    expect(find.text(_zh.engineSubagentTitle), findsWidgets);
    Navigator.of(tester.element(find.byType(Scaffold).last)).pop();
    await settle(tester);

    await _tap(tester, OrchestrationSettingsPage.cleanupRowKey);
    expect(find.text(_zh.workspaceCleanupTitle), findsWidgets);
  });

  testWidgets('orchestration message language row switches between Chinese and English', (tester) async {
    final host = FakeSettingsHost()..bundles = [_teamBundle()];
    final client = await fakeClient(host);
    await pumpPage(
      tester,
      const OrchestrationSettingsPage(),
      overrides: [
        ...engineOverrides(client),
        localRuntimeProvider.overrideWith(() => FakeRuntime(const LocalRuntimeState(loaded: true, status: runningStatus))),
        orchestrationWorkersBackendProvider.overrideWithValue(_FakeWorkers(const ['dsh'])),
        sessionsProvider.overrideWith(() => FakeSessions(const [])),
        currentSessionProvider.overrideWith(() => FakeCurrentSession(null)),
      ],
    );

    expect((await _rowAt(tester, OrchestrationSettingsPage.messageLanguageRowKey)).value, _zh.orchestrationMessageLanguageEn);
    await _tap(tester, OrchestrationSettingsPage.messageLanguageRowKey);
    await tester.tap(find.byKey(OrchestrationSettingsPage.messageLanguageOptionKey('zh')));
    await settle(tester);
    expect((await _rowAt(tester, OrchestrationSettingsPage.messageLanguageRowKey)).value, _zh.orchestrationMessageLanguageZh);
  });
}
