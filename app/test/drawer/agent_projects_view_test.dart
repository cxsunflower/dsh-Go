import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/shell/drawer/agent_projects_view.dart';
import 'package:dsh_app/ui/shell/drawer/native_conversation_actions.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import '../workspace/support.dart';

class _ProjectsBackend implements AgentConversationBackend {
  _ProjectsBackend(this.rows, {this.nextCursor});

  final List<AgentConversation> rows;
  final String? nextCursor;
  final List<AgentHistoryQuery> historyQueries = [];
  final List<String> deleteRequests = [];
  int writes = 0;
  int transcripts = 0;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => const [
    AgentConversationAgent(id: 'dsh'),
    AgentConversationAgent(id: 'codex'),
    AgentConversationAgent(id: 'claude'),
  ];

  @override
  Future<bool> supportsManagement() async => true;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async {
    historyQueries.add(query);
    if (query.cursor == null) return AgentConversationPage(conversations: rows, nextCursor: nextCursor);
    return AgentConversationPage(
      conversations: [
        AgentConversation(
          id: 'x-older',
          agent: 'claude',
          title: 'Older external chat',
          cwd: '/nowhere',
          status: 'stopped',
          updatedAt: sampleNow.subtract(const Duration(days: 40)).toUtc(),
        ),
      ],
    );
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
  }) async {
    writes++;
    throw UnimplementedError();
  }

  @override
  Future<AgentConversation> resume(
    String id, {
    required String requestId,
    String surface = 'chat',
    bool restart = false,
  }) async {
    writes++;
    throw UnimplementedError();
  }

  @override
  Future<AgentConversation> update(
    String id, {
    required String requestId,
    String? title,
    bool? pinned,
    bool? archived,
  }) async {
    writes++;
    return AgentConversation(
      id: id,
      agent: 'claude',
      title: title ?? 'Updated',
      customTitle: title,
      cwd: '/repo/app',
      status: 'idle',
      updatedAt: sampleNow.toUtc(),
      pinned: pinned ?? false,
      archived: archived ?? false,
    );
  }

  @override
  Future<String> renameNativeSession(String sessionId, String title) async => title;

  @override
  Future<void> delete(String id, {required String requestId}) async {
    writes++;
    deleteRequests.add(id);
    rows.removeWhere((row) => row.id == id);
  }

  @override
  Future<List<CollaborationItem>> transcript(String id) async {
    transcripts++;
    return const [];
  }
}

AgentConversation _conv(
  String id,
  String agent,
  String title,
  String cwd, {
  String status = 'idle',
  String? leadId,
  String? nativeId,
  int minutesAgo = 5,
}) => AgentConversation(
  id: id,
  agent: agent,
  title: title,
  cwd: cwd,
  status: status,
  leadId: leadId,
  nativeId: nativeId,
  updatedAt: sampleNow.subtract(Duration(minutes: minutesAgo)).toUtc(),
);

/// Three workspaces: `app` (/repo/app: s1, s2), its nested folder `lib`
/// (/repo/app/lib: s3) and a same-named `app` elsewhere (/other/app, empty).
/// s4 belongs to none of them.
FakeWorkspaceHost _host() {
  final host = FakeWorkspaceHost(folders: ['/repo/app', '/repo/app/lib', '/other/app']);
  host.seedSession('s1', 'Lead session', sampleNow.subtract(const Duration(minutes: 1)), running: true);
  host.seedSession('s2', 'Second app chat', sampleNow.subtract(const Duration(minutes: 30)));
  host.seedSession('s3', 'Nested lib chat', sampleNow.subtract(const Duration(minutes: 40)));
  host.seedSession('s4', 'Loose chat', sampleNow.subtract(const Duration(minutes: 50)));
  host.seedWorkspace('/repo/app', title: 'app', sessionIds: ['s1', 's2']); // ws-1
  host.seedWorkspace('/repo/app/lib', title: 'lib', sessionIds: ['s3']); // ws-2
  host.seedWorkspace('/other/app', title: 'app'); // ws-3
  return host;
}

List<AgentConversation> _rows() => [
  _conv('x-lib', 'codex', 'Lib refactor', '/repo/app/lib'),
  _conv('x-app', 'claude', 'App review', '/repo/app/', status: 'running', minutesAgo: 2),
  _conv('x-child', 'codex', 'Child task', '/somewhere/else', leadId: 's1'),
  _conv('x-loose', 'codex', 'Loose external', '/unknown'),
  _conv('x-dsh', 'dsh', 'Second app chat', '/repo/app', nativeId: 's2'),
];

Future<(ProviderContainer, List<int>)> _pump(
  WidgetTester tester,
  _ProjectsBackend backend, {
  Size size = const Size(390, 844),
  double textScale = 1,
  String current = 's1',
}) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final closes = <int>[];
  await tester.pumpWidget(
    goldenApp(
      brightness: Brightness.light,
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
          child: Scaffold(body: AgentProjectsView(onClose: () => closes.add(1))),
        ),
      ),
      overrides: [
        ...workspaceOverrides(_host(), prefs: const WorkspacePrefs(loaded: true), current: current),
        agentConversationBackendProvider.overrideWithValue(backend),
      ],
    ),
  );
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
  final container = ProviderScope.containerOf(tester.element(find.byType(AgentProjectsView)));
  return (container, closes);
}

Finder _row(String groupId, String key) => find.byKey(AgentProjectsView.rowKey(groupId, key));

void main() {
  testWidgets('groups by exact membership and normalized path, nests tasks, keeps loose rows reachable', (
    tester,
  ) async {
    final backend = _ProjectsBackend(_rows());
    await _pump(tester, backend);

    for (final id in ['ws-1', 'ws-2', 'ws-3']) {
      expect(find.byKey(AgentProjectsView.workspaceHeaderKey(id)), findsOneWidget);
    }
    expect(find.byKey(AgentProjectsView.unassignedHeaderKey), findsOneWidget);
    expect(find.text('/repo/app'), findsOneWidget);
    expect(find.text('/other/app'), findsOneWidget);

    // The workspace holding the current conversation opens by default.
    expect(_row('ws:ws-1', 'native:s1'), findsOneWidget);
    expect(_row('ws:ws-1', 'native:s2'), findsOneWidget);
    expect(_row('ws:ws-1', 'conv:x-app'), findsOneWidget, reason: 'trailing slash normalizes to /repo/app');
    expect(_row('ws:ws-1', 'native:s1/conv:x-child'), findsOneWidget, reason: 'nested under its Lead');
    expect(_row('ws:ws-1', 'conv:x-lib'), findsNothing, reason: 'nested folder is a different workspace');
    expect(find.text('Second app chat'), findsOneWidget, reason: 'DSH history row deduplicated with native row');

    // Others start collapsed; expanding is per workspace id, not per title.
    expect(_row('ws:ws-2', 'conv:x-lib'), findsNothing);
    await tester.tap(find.byKey(AgentProjectsView.workspaceHeaderKey('ws-2')));
    await tester.pump();
    expect(_row('ws:ws-2', 'native:s3'), findsOneWidget);
    expect(_row('ws:ws-2', 'conv:x-lib'), findsOneWidget);

    await tester.tap(find.byKey(AgentProjectsView.workspaceHeaderKey('ws-3')));
    await tester.pump();
    expect(find.text('这里还没有对话'), findsOneWidget);
    expect(_row('ws:ws-3', 'native:s1'), findsNothing);

    await tester.scrollUntilVisible(find.byKey(AgentProjectsView.unassignedHeaderKey), 200);
    await tester.tap(find.byKey(AgentProjectsView.unassignedHeaderKey));
    await tester.pump();
    await tester.scrollUntilVisible(_row('unassigned', 'conv:x-loose'), 200);
    expect(_row('unassigned', 'native:s4'), findsOneWidget);
    expect(_row('unassigned', 'conv:x-loose'), findsOneWidget);

    // Collapsing the current workspace hides its rows.
    await tester.scrollUntilVisible(find.byKey(AgentProjectsView.workspaceHeaderKey('ws-1')), -200);
    await tester.tap(find.byKey(AgentProjectsView.workspaceHeaderKey('ws-1')));
    await tester.pump();
    expect(_row('ws:ws-1', 'native:s1'), findsNothing);

    expect(backend.historyQueries.every((q) => q.scope == 'all'), isTrue);
    expect(backend.writes, 0);
    expect(backend.transcripts, 0, reason: 'rendering loads no transcript or board');
  });

  testWidgets('marks the current conversation and its workspace', (tester) async {
    final semantics = tester.ensureSemantics();
    await _pump(tester, _ProjectsBackend(_rows()));

    expect(find.bySemanticsLabel(RegExp('Lead session.*当前')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^app.*/repo/app.*包含当前对话')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^app.*/other/app.*包含当前对话')), findsNothing);
    semantics.dispose();
  });

  testWidgets('native rows use drawer navigation; history rows open without resuming', (tester) async {
    final backend = _ProjectsBackend(_rows());
    final (container, closes) = await _pump(tester, backend);

    await tester.tap(_row('ws:ws-1', 'native:s2'));
    await tester.pump();
    expect(container.read(currentSessionProvider), 's2');
    expect(closes, hasLength(1));

    await tester.tap(_row('ws:ws-1', 'conv:x-app'));
    await tester.pump();
    final active = container.read(agentWorkbenchProvider).activeTab;
    expect(active?.conversation?.id, 'x-app');
    expect(closes, hasLength(2));
    expect(backend.writes, 0, reason: 'opening history is a browse, not a resume');

    // The opened conversation is now the current row.
    await tester.pump();
    expect(_row('ws:ws-1', 'tab:x-app'), findsOneWidget);
  });

  testWidgets('drafts land in the workspace they were started in', (tester) async {
    final (container, _) = await _pump(tester, _ProjectsBackend(_rows()));
    final lib = container.read(workspacesProvider).byId('ws-2')!;
    final key = container
        .read(agentWorkbenchProvider.notifier)
        .newDraft(
          const AgentConversationAgent(id: 'codex'),
          workspace: lib,
          displayName: 'Plan lib',
        );
    await tester.pump();

    // The draft is now current, so its workspace opens.
    expect(_row('ws:ws-2', 'tab:$key'), findsOneWidget);
    expect(find.text('Plan lib'), findsOneWidget);
    expect(_row('ws:ws-1', 'tab:$key'), findsNothing);
  });

  testWidgets('pages more agent history on request only', (tester) async {
    final backend = _ProjectsBackend(_rows(), nextCursor: 'c2');
    await _pump(tester, backend, current: 's4');
    expect(backend.historyQueries.where((q) => q.cursor == 'c2'), isEmpty);

    await tester.scrollUntilVisible(find.byKey(AgentProjectsView.loadMoreKey), 200);
    await tester.tap(find.byKey(AgentProjectsView.loadMoreKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(backend.historyQueries.where((q) => q.cursor == 'c2'), hasLength(1));
    await tester.scrollUntilVisible(_row('unassigned', 'conv:x-older'), 200);
    expect(_row('unassigned', 'conv:x-older'), findsOneWidget);
  });

  testWidgets('stays readable at 360dp with large text', (tester) async {
    await _pump(tester, _ProjectsBackend(_rows()), size: const Size(360, 720), textScale: 2);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(AgentProjectsView.workspaceHeaderKey('ws-2')));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(_row('ws:ws-1', 'native:s1'), findsOneWidget);
  });

  testWidgets('deletes external conversations in both workspace and unassigned groups', (tester) async {
    final backend = _ProjectsBackend(_rows());
    await _pump(tester, backend, current: 's4');

    // Expand workspace ws-1 and delete external row in workspace ws-1.
    await tester.tap(find.byKey(AgentProjectsView.workspaceHeaderKey('ws-1')));
    await tester.pump();
    final wsDeleteBtn = find.byKey(AgentProjectsView.deleteButtonKey('ws:ws-1', 'conv:x-app'));
    await tester.scrollUntilVisible(wsDeleteBtn, 200);
    await tester.tap(wsDeleteBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-projects-delete-confirm')));
    await tester.pumpAndSettle();
    expect(backend.deleteRequests, contains('x-app'));

    // Delete external row in unassigned group.
    final unassignedDeleteBtn = find.byKey(AgentProjectsView.deleteButtonKey('unassigned', 'conv:x-loose'));
    await tester.scrollUntilVisible(unassignedDeleteBtn, 200);
    await tester.tap(unassignedDeleteBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-projects-delete-confirm')));
    await tester.pumpAndSettle();
    expect(backend.deleteRequests, contains('x-loose'));
  });

  testWidgets(
    'long-press opens consistent native and external actions without multi-select and prioritizes explicit titles',
    (tester) async {
      final rows = [
        ..._rows(),
        AgentConversation(
          id: 'x-custom-id',
          agent: 'codex',
          title: 'Stale provider title',
          customTitle: 'codex',
          cwd: '/repo/app',
          status: 'idle',
          updatedAt: sampleNow.subtract(const Duration(minutes: 2)).toUtc(),
        ),
        AgentConversation(
          id: 'x-archived',
          agent: 'codex',
          title: 'Hidden archived chat',
          cwd: '/repo/app',
          status: 'idle',
          updatedAt: sampleNow.subtract(const Duration(minutes: 3)).toUtc(),
          archived: true,
        ),
      ];
      final backend = _ProjectsBackend(rows);
      final (container, _) = await _pump(tester, backend);

      // Archived external rows are excluded from Projects.
      expect(_row('ws:ws-1', 'conv:x-archived'), findsNothing);

      // Authoritative customTitle matching provider ID beats stale history title.
      expect(find.descendant(of: _row('ws:ws-1', 'conv:x-custom-id'), matching: find.text('codex')), findsOneWidget);
      expect(find.text('Stale provider title'), findsNothing);

      // Explicit updated title matching provider ID overrides stale history row title.
      container.read(agentConversationTitlesProvider.notifier).confirmExplicitTitle('x-app', 'claude');
      await tester.pump();
      expect(find.descendant(of: _row('ws:ws-1', 'conv:x-app'), matching: find.text('claude')), findsOneWidget);
      expect(find.text('App review'), findsNothing);

      // Long-pressing a native row opens shared native actions without multi-select.
      await tester.longPress(_row('ws:ws-1', 'native:s2'));
      await tester.pumpAndSettle();
      expect(find.text('重命名'), findsOneWidget);
      expect(find.text('归档'), findsOneWidget);
      expect(find.text('多选'), findsNothing);
      Navigator.of(tester.element(find.text('重命名'))).pop();
      await tester.pumpAndSettle();

      // Long-pressing an external row opens shared external actions.
      await tester.longPress(_row('ws:ws-1', 'conv:x-app'));
      await tester.pumpAndSettle();
      expect(find.text('删除对话'), findsOneWidget);
    },
  );

  testWidgets('at 274x610 the native sheet shows real Rename/Pin/Folder/Archive controls', (tester) async {
    // QA's borrowed-phone geometry. The sheet must fit its controls inside the
    // 9/16 height cap so none are clipped away.
    await _pump(tester, _ProjectsBackend(_rows()), size: const Size(274, 610));

    await tester.longPress(_row('ws:ws-1', 'native:s2'));
    await tester.pumpAndSettle();

    // Every control is rendered and hit-testable, not just the title.
    for (final label in ['置顶', '重命名', '移到文件夹', '分享', '归档']) {
      final tile = find.text(label);
      expect(tile, findsOneWidget, reason: '"$label" must be offered at 274x610');
      final rect = tester.getRect(find.ancestor(of: tile, matching: find.byType(ListTile)));
      final sheetHeight = tester.getRect(find.byType(BottomSheet)).height;
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(sheetHeight + 1), reason: '"$label" must sit inside the sheet');
    }

    // Tapping Rename opens the rename prompt for that chat.
    await tester.tap(find.text('重命名'));
    await tester.pumpAndSettle();
    expect(find.text('重命名对话'), findsOneWidget);
    Navigator.of(tester.element(find.text('重命名对话'))).maybePop();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a DSH history row with no live inventory match explains itself instead of showing an empty action group',
    (tester) async {
      // QA: a DSH AgentConversation whose native session the host no longer
      // lists used to fall through to the external sheet, which gates every
      // DSH mutation off and leaves a title over an empty group.
      final backend = _ProjectsBackend([
        ..._rows(),
        AgentConversation(
          id: 'dsh-gone',
          agent: 'dsh',
          title: 'QA DSH Control',
          cwd: '/repo/app',
          status: 'idle',
          updatedAt: sampleNow.subtract(const Duration(minutes: 4)).toUtc(),
          nativeId: 'stale-not-in-inventory',
        ),
      ]);
      await _pump(tester, backend);

      final row = _row('ws:ws-1', 'conv:dsh-gone');
      expect(row, findsOneWidget);

      await tester.longPress(row);
      await tester.pumpAndSettle();

      // Native "unavailable" explanation with a non-destructive retry — never
      // the empty external sheet, and never a permanent-delete confirmation.
      expect(find.byKey(nativeConversationUnavailableKey('dsh-gone')), findsOneWidget);
      expect(find.byKey(nativeConversationRefreshKey('dsh-gone')), findsOneWidget);
      expect(find.text('删除对话'), findsNothing);
      expect(find.text('重命名'), findsNothing);
      expect(find.byKey(const ValueKey('agent-projects-delete-confirmation')), findsNothing);

      // Retry refreshes both inventories instead of mutating anything.
      await tester.tap(find.byKey(nativeConversationRefreshKey('dsh-gone')));
      await tester.pumpAndSettle();
      expect(backend.writes, 0);
      expect(backend.deleteRequests, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );
}
