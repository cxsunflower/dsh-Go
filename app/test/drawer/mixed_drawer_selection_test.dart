// Mixed external/native bulk drawer selection flows:
// select-all, action bar capability gating, bulk pin/unpin, bulk move-to-folder
// with collapsed external counts and owner-guarded undo, bulk archive with
// active refusal and undo, and confirmed permanent deletion with vanish
// retirement and partial-failure reporting.
//
//   flutter test test/drawer/mixed_drawer_selection_test.dart

import 'dart:async';

import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/drawer_view_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/image_snapshots.dart';
import 'package:dsh_app/state/read_list_cache.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/session_deletion_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/shell/drawer/agent_drawer_selection.dart';
import 'package:dsh_app/ui/shell/drawer/drawer_actions.dart';
import 'package:dsh_app/ui/shell/drawer/selection_bars.dart';
import 'package:dsh_app/ui/shell/home_shell.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';
import '../state/read_list_refresh_test.dart' show SwitchConnection, switchConnectionProvider;
import '../workspace/support.dart';
import 'support.dart';

class _NoSnapshots extends ImageSnapshots {
  @override
  Future<void> removeSession(String host, String sessionId) async {}
}

class _MixedAgentBackend implements AgentConversationBackend {
  _MixedAgentBackend({
    List<AgentConversation> rows = const [],
    this.managementSupported = true,
  }) : rows = List<AgentConversation>.of(rows);

  List<AgentConversation> rows;
  bool managementSupported;
  int managementChecks = 0;
  final List<({String id, String? title, bool? pinned, bool? archived})> updateCalls = [];
  final List<String> deleteCalls = [];
  final Map<String, Object> updateErrors = {};
  final Map<String, Object> deleteErrors = {};
  Completer<void>? holdFirstUpdate;
  Completer<void>? holdFirstDelete;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => const [
    AgentConversationAgent(id: 'dsh'),
    AgentConversationAgent(id: 'codex'),
  ];

  @override
  Future<bool> supportsManagement() async {
    managementChecks++;
    return managementSupported;
  }

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async => AgentConversationPage(
    conversations: [
      for (final row in rows)
        if (row.archived == query.archived &&
            (query.cwd == null || row.cwd == query.cwd) &&
            (query.agent == null || row.agent == query.agent))
          row,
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
  }) => throw UnimplementedError();

  @override
  Future<AgentConversation> resume(
    String id, {
    required String requestId,
    String surface = 'chat',
    bool restart = false,
  }) => throw UnimplementedError();

  @override
  Future<AgentConversation> update(
    String id, {
    required String requestId,
    String? title,
    bool? pinned,
    bool? archived,
  }) async {
    updateCalls.add((id: id, title: title, pinned: pinned, archived: archived));
    final gate = holdFirstUpdate;
    if (gate != null && updateCalls.length == 1) await gate.future;
    final error = updateErrors[id];
    if (error != null) throw error;
    final index = rows.indexWhere((row) => row.id == id);
    if (index < 0) throw const DshRemoteException('conversation-not-found', 'Conversation not found');
    final current = rows[index];
    final next = AgentConversation(
      id: current.id,
      agent: current.agent,
      title: title ?? current.title,
      cwd: current.cwd,
      status: current.status,
      updatedAt: current.updatedAt,
      model: current.model,
      theme: current.theme,
      nativeId: current.nativeId,
      ownerSessionId: current.ownerSessionId,
      terminalId: current.terminalId,
      leadId: current.leadId,
      taskId: current.taskId,
      lastMessage: current.lastMessage,
      canResume: current.canResume,
      pinned: pinned ?? current.pinned,
      archived: archived ?? current.archived,
    );
    rows[index] = next;
    return next;
  }

  @override
  Future<String> renameNativeSession(String sessionId, String title) async => title;

  @override
  Future<void> delete(String id, {required String requestId}) async {
    deleteCalls.add(id);
    final gate = holdFirstDelete;
    if (gate != null && deleteCalls.length == 1) await gate.future;
    final error = deleteErrors[id];
    if (error != null) throw error;
    rows.removeWhere((row) => row.id == id);
  }

  @override
  Future<List<CollaborationItem>> transcript(String id) async => const [];
}

class _MixedDeletionBackend implements SessionDeletionBackend {
  final hosts = <DshClient, DrawerHost>{};
  final calls = <({DshClient client, String id})>[];
  final failures = <String, String>{};
  bool available = true;
  int supportChecks = 0;

  @override
  Future<bool> supported(DshClient client) async {
    supportChecks++;
    return available;
  }

  @override
  Future<void> delete(DshClient client, String sessionId) async {
    calls.add((client: client, id: sessionId));
    final code = failures[sessionId];
    if (code == 'connection-lost') throw const DshClosedException('controlled transport loss');
    if (code == 'protocol-error') throw const DshProtocolException('controlled protocol error');
    if (code != null) throw DshRemoteException(code, 'controlled rejection');
    hosts[client]?.sessions.removeWhere((row) => row['sessionId'] == sessionId);
  }
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 450));
  await tester.pump(const Duration(milliseconds: 450));
}

final _ownerA = ReadListIdentity.of(['local', 'acct-a']);
final _now = DateTime.utc(2026, 11, 22, 10, 0);

AgentConversation _ext(
  String id,
  String title, {
  String status = 'open',
  bool pinned = false,
  bool archived = false,
  String? terminalId,
  String cwd = '/root/A',
}) => AgentConversation(
  id: id,
  agent: 'codex',
  title: title,
  cwd: cwd,
  status: status,
  updatedAt: _now,
  pinned: pinned,
  archived: archived,
  terminalId: terminalId,
);

Future<
  ({
    DrawerHost host,
    HostConnection connection,
    ProviderContainer container,
    _MixedAgentBackend agentBackend,
    _MixedDeletionBackend deletionBackend,
  })
>
_start(
  WidgetTester tester, {
  List<AgentConversation>? externalRows,
  bool managementSupported = true,
  bool nativeDeleteSupported = true,
  bool includeRunningNative = false,
  List<String> nativePinned = const [],
  Map<String, Object> prefs = const {},
}) async {
  SharedPreferences.setMockInitialValues(prefs);
  final host = DrawerHost();
  host.seedSession('s1', 'Native One', _now);
  host.seedSession('s2', 'Native Two', _now.subtract(const Duration(seconds: 1)));
  if (includeRunningNative) {
    host.seedSession('s-run', 'Native Running', _now.subtract(const Duration(seconds: 2)), running: true);
  }
  host.seedWorkspace(
    '/root/A',
    sessionIds: ['s1', 's2', if (includeRunningNative) 's-run'],
  );
  host.pinned = List<String>.of(nativePinned);
  final connection = workspaceHost(host);
  addTearDown(connection.client.close);

  final agentBackend = _MixedAgentBackend(
    rows: externalRows ??
        [
          _ext('codex:e1', 'External Idle'),
          _ext('codex:e2', 'External Pinned', pinned: true),
        ],
    managementSupported: managementSupported,
  );
  final deletionBackend = _MixedDeletionBackend()
    ..available = nativeDeleteSupported
    ..hosts[connection.client] = host;

  usePhoneSurface(tester);
  await tester.pumpWidget(
    goldenApp(
      brightness: Brightness.light,
      home: HomeShell(chatBuilder: (_) => const SizedBox.expand(), initiallyOpen: true),
      overrides: [
        ...workspaceOverrides(host, current: 's1', prefs: const WorkspacePrefs(loaded: true)).skip(1),
        switchConnectionProvider.overrideWith(() => SwitchConnection(connection)),
        activeConnectionProvider.overrideWith((ref) => ref.watch(switchConnectionProvider)),
        agentConversationBackendProvider.overrideWithValue(agentBackend),
        verifiedHostPreferenceIdentityProvider.overrideWithValue(_ownerA),
        sessionDeletionBackendProvider.overrideWithValue(deletionBackend),
        imageSnapshotsProvider.overrideWithValue(_NoSnapshots()),
      ],
    ),
  );
  await _settle(tester);
  final container = ProviderScope.containerOf(tester.element(find.byType(HomeShell)));
  return (
    host: host,
    connection: connection,
    container: container,
    agentBackend: agentBackend,
    deletionBackend: deletionBackend,
  );
}

InkWell _actionButton(WidgetTester tester, String label) {
  final finder = find.descendant(of: find.byType(SelectionActionBar), matching: find.text(label));
  return tester.widget<InkWell>(find.ancestor(of: finder, matching: find.byType(InkWell)).first);
}

void main() {
  testWidgets('select-all includes visible external rows and excludes collapsed external members and drafts', (
    tester,
  ) async {
    final e1Key = drawerAgentMemberKey(_ownerA, 'codex:e1');
    final eCollapsedKey = drawerAgentMemberKey(_ownerA, 'codex:e-collapsed');
    final fixture = await _start(
      tester,
      externalRows: [
        _ext('codex:e1', 'External Visible'),
        _ext('codex:e-collapsed', 'External Collapsed'),
      ],
      prefs: storedView(
        DrawerView(
          loaded: true,
          folders: [
            DrawerFolder(id: 'f1', name: 'Closed', collapsed: true, sessionIds: ['s2', eCollapsedKey]),
          ],
        ),
      ),
    );
    // Open an external draft tab; drafts have no host conversation and are not selectable.
    fixture.container.read(agentWorkbenchProvider.notifier).newDraft(const AgentConversationAgent(id: 'codex'));
    fixture.container.read(drawerSelectionProvider.notifier).start();
    await _settle(tester);

    expect(fixture.container.read(drawerAgentRowsProvider).keys, [e1Key]);
    await tester.tap(find.descendant(of: find.byType(DrawerSelectionHeader), matching: find.text('全选')));
    await _settle(tester);
    expect(fixture.container.read(drawerSelectionProvider), {'s1', e1Key});
    expect(find.descendant(of: find.byType(DrawerSelectionHeader), matching: find.text('取消全选')), findsOneWidget);

    await tester.tap(find.descendant(of: find.byType(DrawerSelectionHeader), matching: find.text('取消全选')));
    await _settle(tester);
    expect(fixture.container.read(drawerSelectionProvider), isEmpty);
  });

  testWidgets('action bar avoids extra capability probes and disables disappeared external rows', (tester) async {
    final e1Key = drawerAgentMemberKey(_ownerA, 'codex:e1');
    final goneKey = drawerAgentMemberKey(_ownerA, 'codex:gone');
    final fixture = await _start(
      tester,
      externalRows: [_ext('codex:e1', 'External One')],
      nativeDeleteSupported: false,
    );
    fixture.container.read(drawerSelectionProvider.notifier).start('s1');
    await _settle(tester);
    // Native-only selection must not trigger external management capability requests.
    expect(fixture.agentBackend.managementChecks, 0);

    // Disappeared external row must never be treated as native and disables bulk actions.
    fixture.container.read(drawerSelectionProvider.notifier).setAll([goneKey]);
    await _settle(tester);
    expect(_actionButton(tester, '移到文件夹').onTap, isNull);
    expect(_actionButton(tester, '置顶').onTap, isNull);
    expect(_actionButton(tester, '归档').onTap, isNull);
    expect(_actionButton(tester, '删除').onTap, isNull);

    // External-only selection works for delete even when native session deletion is unsupported.
    fixture.container.read(drawerSelectionProvider.notifier).setAll([e1Key]);
    await _settle(tester);
    expect(_actionButton(tester, '移到文件夹').onTap, isNotNull);
    expect(_actionButton(tester, '置顶').onTap, isNotNull);
    expect(_actionButton(tester, '归档').onTap, isNotNull);
    expect(_actionButton(tester, '删除').onTap, isNotNull);
  });

  testWidgets('unsupported agent management disables external pin and archive but keeps local folder move and delete', (
    tester,
  ) async {
    final e1Key = drawerAgentMemberKey(_ownerA, 'codex:e1');
    final fixture = await _start(
      tester,
      externalRows: [_ext('codex:e1', 'External One')],
      managementSupported: false,
    );
    fixture.container.read(drawerSelectionProvider.notifier).start(e1Key);
    await _settle(tester);

    expect(_actionButton(tester, '移到文件夹').onTap, isNotNull);
    expect(_actionButton(tester, '置顶').onTap, isNull);
    expect(_actionButton(tester, '归档').onTap, isNull);
    expect(_actionButton(tester, '删除').onTap, isNotNull);
  });

  testWidgets('mixed bulk pin/unpin routes only native ids to workspace RPC and external ids to updateConversation', (
    tester,
  ) async {
    final e1Key = drawerAgentMemberKey(_ownerA, 'codex:e1');
    final fixture = await _start(
      tester,
      externalRows: [_ext('codex:e1', 'External One', pinned: false)],
    );
    fixture.container.read(drawerSelectionProvider.notifier).start('s1');
    fixture.container.read(drawerSelectionProvider.notifier).toggle(e1Key);
    await _settle(tester);

    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('置顶')));
    await _settle(tester);

    expect(fixture.host.argsOf('workspace/pinSession').map((a) => (a['request']! as Map)['sessionId']), ['s1']);
    expect(fixture.agentBackend.updateCalls, [(id: 'codex:e1', title: null, pinned: true, archived: null)]);
    expect(fixture.container.read(drawerSelectionProvider), isNull);
    expect(find.text('已置顶 2 个对话'), findsOneWidget);

    // Now both are pinned -> action label flips to 取消置顶 and unpins both.
    fixture.container.read(drawerSelectionProvider.notifier).start('s1');
    fixture.container.read(drawerSelectionProvider.notifier).toggle(e1Key);
    await _settle(tester);
    expect(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('取消置顶')), findsOneWidget);

    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('取消置顶')));
    await _settle(tester);
    expect(fixture.host.argsOf('workspace/unpinSession').map((a) => (a['request']! as Map)['sessionId']), ['s1']);
    expect(fixture.agentBackend.updateCalls.last, (id: 'codex:e1', title: null, pinned: false, archived: null));
    expect(find.text('已取消置顶 2 个对话'), findsOneWidget);
  });

  testWidgets('mixed bulk pin reports partial failure instead of silent full success', (tester) async {
    final e1Key = drawerAgentMemberKey(_ownerA, 'codex:e1');
    final fixture = await _start(
      tester,
      externalRows: [_ext('codex:e1', 'External One')],
    );
    fixture.agentBackend.updateErrors['codex:e1'] = const DshRemoteException('unavailable', 'failed');
    fixture.container.read(drawerSelectionProvider.notifier).start('s1');
    fixture.container.read(drawerSelectionProvider.notifier).toggle(e1Key);
    await _settle(tester);

    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('置顶')));
    await _settle(tester);

    expect(find.textContaining('已置顶 1 个对话'), findsOneWidget);
    expect(find.textContaining('没能置顶'), findsOneWidget);
  });

  testWidgets('move to folder counts collapsed external rows, moves mixed keys, and retires undo on host switch', (
    tester,
  ) async {
    final e1Key = drawerAgentMemberKey(_ownerA, 'codex:e1');
    final eCollapsedKey = drawerAgentMemberKey(_ownerA, 'codex:e-collapsed');
    final fixture = await _start(
      tester,
      externalRows: [
        _ext('codex:e1', 'External One'),
        _ext('codex:e-collapsed', 'External Collapsed'),
      ],
      prefs: storedView(
        DrawerView(
          loaded: true,
          folders: [
            DrawerFolder(id: 'f1', name: '项目', collapsed: true, sessionIds: ['s2', eCollapsedKey]),
          ],
        ),
      ),
    );
    fixture.container.read(drawerSelectionProvider.notifier).start('s1');
    fixture.container.read(drawerSelectionProvider.notifier).toggle(e1Key);
    await _settle(tester);

    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('移到文件夹')));
    await _settle(tester);
    // Folder count includes both s2 and collapsed external eCollapsedKey -> "2".
    expect(find.text('2'), findsWidgets);

    await tester.tap(find.text('项目').last);
    await _settle(tester);
    expect(fixture.container.read(drawerViewProvider).folderOf['s1'], 'f1');
    expect(fixture.container.read(drawerViewProvider).folderOf[e1Key], 'f1');
    expect(fixture.container.read(drawerSelectionProvider), isNull);

    // Undo on same host restores both assignments.
    await tester.tap(find.text('撤销'));
    await _settle(tester);
    expect(fixture.container.read(drawerViewProvider).folderOf.containsKey('s1'), isFalse);
    expect(fixture.container.read(drawerViewProvider).folderOf.containsKey(e1Key), isFalse);

    // Move again, then switch Host A -> B -> A: undo must stay permanently retired.
    fixture.container.read(drawerSelectionProvider.notifier).start(e1Key);
    await _settle(tester);
    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('移到文件夹')));
    await _settle(tester);
    await tester.tap(find.text('项目').last);
    await _settle(tester);
    expect(fixture.container.read(drawerViewProvider).folderOf[e1Key], 'f1');

    final hostB = DrawerHost()..seedSession('b1', 'B Chat', _now);
    final connB = workspaceHost(hostB, local: false);
    addTearDown(connB.client.close);
    fixture.container.read(switchConnectionProvider.notifier).set(connB);
    fixture.container.read(activeHostProvider.notifier).select(const HostRef.ssh('pc'));
    await _settle(tester);
    fixture.container.read(switchConnectionProvider.notifier).set(fixture.connection);
    fixture.container.read(activeHostProvider.notifier).select(HostRef.local);
    await _settle(tester);

    if (find.text('撤销').evaluate().isNotEmpty) {
      await tester.tap(find.text('撤销'));
      await _settle(tester);
    }
    expect(fixture.container.read(drawerViewProvider).folderOf[e1Key], 'f1');
  });

  testWidgets('mixed bulk archive never passes external keys to native RPC and undo restores both', (tester) async {
    final e1Key = drawerAgentMemberKey(_ownerA, 'codex:e1');
    final fixture = await _start(
      tester,
      externalRows: [_ext('codex:e1', 'External Idle')],
    );
    fixture.container.read(drawerSelectionProvider.notifier).start('s1');
    fixture.container.read(drawerSelectionProvider.notifier).toggle(e1Key);
    await _settle(tester);

    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('归档')));
    await _settle(tester);

    expect(fixture.host.argsOf('workspace/archiveSession'), isEmpty);
    expect(fixture.agentBackend.updateCalls, [(id: 'codex:e1', title: null, pinned: null, archived: true)]);
    expect(find.text('已归档 2 个对话'), findsOneWidget);
    expect(fixture.container.read(drawerSelectionProvider), isNull);

    await tester.tap(find.text('撤销'));
    await _settle(tester);
    await tester.pump(const Duration(seconds: 5));
    expect(fixture.host.argsOf('workspace/archiveSession'), isEmpty);
    expect(fixture.agentBackend.updateCalls.last, (id: 'codex:e1', title: null, pinned: null, archived: false));
    expect(fixture.agentBackend.rows.single.archived, isFalse);
  });

  testWidgets('host refusal, not local running status, refuses external archive and keeps native undo in mixed batch', (
    tester,
  ) async {
    final activeKey = drawerAgentMemberKey(_ownerA, 'codex:running');
    final refusedKey = drawerAgentMemberKey(_ownerA, 'codex:race-active');
    final fixture = await _start(
      tester,
      externalRows: [
        _ext('codex:running', 'External Running', status: 'running', terminalId: 'term-1'),
        _ext('codex:race-active', 'External Race Active', status: 'open'),
      ],
    );
    // Only the host decides whether active work blocks archiving: both rows are
    // running/active client-side and both are still attempted.
    final refusal = const DshRemoteException('conversation-active', 'Stop active work before archiving this conversation');
    fixture.agentBackend.updateErrors['codex:running'] = refusal;
    fixture.agentBackend.updateErrors['codex:race-active'] = refusal;

    // External-only host refusal: shows failure, no silent success, keeps selection.
    fixture.container.read(drawerSelectionProvider.notifier).start(refusedKey);
    await _settle(tester);
    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('归档')));
    await _settle(tester);
    expect(fixture.agentBackend.updateCalls.map((c) => c.id), ['codex:race-active']);
    expect(find.text('没能归档，稍后再试'), findsOneWidget);
    expect(fixture.container.read(drawerSelectionProvider), {refusedKey});

    // Mixed native + a locally "running" external row: the row still reaches
    // the host, archives native with Undo, and reports partial failure.
    fixture.container.read(drawerSelectionProvider.notifier).setAll(['s1', activeKey]);
    await _settle(tester);
    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('归档')));
    await _settle(tester);

    expect(fixture.agentBackend.updateCalls.where((c) => c.id == 'codex:running'), [
      (id: 'codex:running', title: null, pinned: null, archived: true),
    ]);
    expect(find.text('已归档 1 个对话，1 个没能归档'), findsOneWidget);
    expect(fixture.container.read(drawerSelectionProvider), {activeKey});

    await tester.tap(find.text('撤销'));
    await _settle(tester);
    await tester.pump(const Duration(seconds: 5));
    expect(fixture.host.argsOf('workspace/archiveSession'), isEmpty);
  });

  testWidgets('locally running external row archives when the host accepts it', (tester) async {
    final runningKey = drawerAgentMemberKey(_ownerA, 'codex:running');
    final fixture = await _start(
      tester,
      externalRows: [_ext('codex:running', 'External Running', status: 'running', terminalId: 'term-1')],
    );
    fixture.container.read(drawerSelectionProvider.notifier).start(runningKey);
    await _settle(tester);

    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('归档')));
    await _settle(tester);

    // The client's own "running" reading never blocks the request.
    expect(fixture.agentBackend.updateCalls, [(id: 'codex:running', title: null, pinned: null, archived: true)]);
    expect(find.text('已归档 1 个对话'), findsOneWidget);
    expect(fixture.container.read(drawerSelectionProvider), isNull);
  });

  testWidgets('mixed confirmed delete routes native and external separately, clears folders, and reports partial failure', (
    tester,
  ) async {
    final e1Key = drawerAgentMemberKey(_ownerA, 'codex:e1');
    final e2Key = drawerAgentMemberKey(_ownerA, 'codex:e2');
    final fixture = await _start(
      tester,
      externalRows: [
        _ext('codex:e1', 'External Ok'),
        _ext('codex:e2', 'External Failing'),
      ],
      prefs: storedView(
        DrawerView(
          loaded: true,
          folders: [
            DrawerFolder(id: 'f1', name: '项目', sessionIds: ['s1', e1Key, e2Key]),
          ],
        ),
      ),
    );
    fixture.agentBackend.deleteErrors['codex:e2'] = const DshRemoteException('unavailable', 'busy');
    fixture.container.read(drawerSelectionProvider.notifier).start('s1');
    fixture.container.read(drawerSelectionProvider.notifier).toggle(e1Key);
    fixture.container.read(drawerSelectionProvider.notifier).toggle(e2Key);
    await _settle(tester);

    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('删除')));
    await _settle(tester);
    expect(find.byKey(const ValueKey('session-delete-confirmation')), findsOneWidget);
    expect(find.text('永久删除 3 个对话？'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('session-delete-confirm')));
    await _settle(tester);

    // Native deletion backend receives ONLY s1, never external keys.
    expect(fixture.deletionBackend.calls.map((c) => c.id), ['s1']);
    expect(fixture.agentBackend.deleteCalls, ['codex:e1', 'codex:e2']);
    expect(fixture.container.read(drawerViewProvider).folderOf.containsKey('s1'), isFalse);
    expect(fixture.container.read(drawerViewProvider).folderOf.containsKey(e1Key), isFalse);
    expect(fixture.container.read(drawerViewProvider).folderOf[e2Key], 'f1');
    expect(fixture.container.read(drawerSelectionProvider), {e2Key});
    expect(find.byKey(const ValueKey('session-delete-failures')), findsOneWidget);
    expect(find.text('已删除 2 个，失败 1 个'), findsOneWidget);
    expect(find.textContaining('External Failing\ncodex:e2\n'), findsOneWidget);
    expect(find.textContaining('(unavailable)'), findsOneWidget);
  });

  testWidgets('mixed delete still enforces strict native running check', (tester) async {
    final e1Key = drawerAgentMemberKey(_ownerA, 'codex:e1');
    final fixture = await _start(
      tester,
      includeRunningNative: true,
      externalRows: [_ext('codex:e1', 'External One')],
    );
    fixture.container.read(drawerSelectionProvider.notifier).start('s-run');
    fixture.container.read(drawerSelectionProvider.notifier).toggle(e1Key);
    await _settle(tester);

    expect(_actionButton(tester, '删除').onTap, isNull);
    expect(fixture.deletionBackend.calls, isEmpty);
    expect(fixture.agentBackend.deleteCalls, isEmpty);
  });

  testWidgets('vanishing external row before confirmation permanently retires delete consent even if it reappears', (
    tester,
  ) async {
    final e1 = _ext('codex:e1', 'External Ephemeral');
    final e1Key = drawerAgentMemberKey(_ownerA, 'codex:e1');
    final fixture = await _start(
      tester,
      externalRows: [e1],
      nativeDeleteSupported: false,
    );
    fixture.container.read(drawerSelectionProvider.notifier).start(e1Key);
    await _settle(tester);
    expect(fixture.deletionBackend.supportChecks, 0);

    await tester.tap(find.descendant(of: find.byType(SelectionActionBar), matching: find.text('删除')));
    await _settle(tester);
    expect(find.byKey(const ValueKey('session-delete-confirmation')), findsOneWidget);

    // External row vanishes from host history while confirmation is open.
    fixture.agentBackend.rows = [];
    fixture.container.invalidate(agentConversationHistoryProvider);
    await _settle(tester);
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('session-delete-confirm'))).onPressed, isNull);

    // Even if the same ID reappears (ABA), confirmation stays permanently retired.
    fixture.agentBackend.rows = [e1];
    fixture.container.invalidate(agentConversationHistoryProvider);
    await _settle(tester);
    expect(tester.widget<FilledButton>(find.byKey(const ValueKey('session-delete-confirm'))).onPressed, isNull);
    expect(fixture.agentBackend.deleteCalls, isEmpty);
  });

  testWidgets('moveToFolderFlow with verified conversation files a history-only idle row without opening or resuming', (
    tester,
  ) async {
    final historyOnly = _ext('codex:hist-idle', 'History Idle Row', status: 'idle');
    final historyKey = drawerAgentMemberKey(_ownerA, historyOnly.id);
    final fixture = await _start(
      tester,
      externalRows: [historyOnly],
      prefs: storedView(
        const DrawerView(
          loaded: true,
          folders: [DrawerFolder(id: 'f1', name: '项目')],
        ),
      ),
    );
    // An idle history-only row is absent from drawerAgentRowsProvider.
    expect(fixture.container.read(drawerAgentRowsProvider).containsKey(historyKey), isFalse);
    // Stamp the history row for the current identity & backend (as history provider does).
    final identity = fixture.container.read(readListIdentityProvider);
    fixture.container.read(readListCacheProvider).stamp(historyOnly, identity, fixture.agentBackend);

    final element = tester.element(find.byType(HomeShell));
    // Mismatched id must be refused without opening the sheet.
    await moveToFolderFlow(element, element as WidgetRef, ['s1'], conversation: historyOnly);
    expect(find.text('移到文件夹'), findsNothing);

    // A conversation stamped for another owner and backend must be refused
    // before the sheet opens. An unstamped value cannot test this: readListCache
    // deliberately treats untagged values as explicit provider overrides, so
    // they pass the live check.
    final foreign = _ext('codex:foreign', 'Foreign Idle', status: 'idle');
    fixture.container
        .read(readListCacheProvider)
        .stamp(foreign, ReadListIdentity.of(['local', 'acct-b']), Object());
    await moveToFolderFlow(
      element,
      element as WidgetRef,
      [drawerAgentMemberKey(_ownerA, foreign.id)],
      conversation: foreign,
    );
    expect(find.text('移到文件夹'), findsNothing);

    // Verified history-only row can be filed via nested new-folder editor and undone.
    final flow = moveToFolderFlow(element, element as WidgetRef, [historyKey], conversation: historyOnly);
    await _settle(tester);
    await tester.tap(find.text('新建文件夹'));
    await _settle(tester);
    await tester.enterText(find.byType(TextField), '归档外');
    await tester.pump();
    await tester.tap(find.text('创建'));
    await _settle(tester);

    final createdFolderId = fixture.container.read(drawerViewProvider).folderOf[historyKey];
    expect(createdFolderId, isNotNull);
    // Never opened or resumed a workbench tab.
    expect(fixture.container.read(agentWorkbenchProvider).tabs, isEmpty);
    expect(fixture.agentBackend.updateCalls, isEmpty);

    // The flow itself waits for the undo notice to close, and that close is a
    // real timer. Fake time only moves while the test pumps, so tap 撤销, let the
    // notice window elapse, and only then await the flow. Awaiting it earlier
    // would stall the test body with no pump left to advance the timer.
    await tester.tap(find.text('撤销'));
    await _settle(tester);
    await tester.pump(const Duration(seconds: 5));
    await flow;
    expect(fixture.container.read(drawerViewProvider).folderOf.containsKey(historyKey), isFalse);
    expect(fixture.container.read(agentWorkbenchProvider).tabs, isEmpty);
  });

  testWidgets('disappeared external row never reaches native archive or pin RPCs', (tester) async {
    final goneKey = drawerAgentMemberKey(_ownerA, 'codex:gone');
    final fixture = await _start(
      tester,
      externalRows: [_ext('codex:e1', 'External One')],
    );
    fixture.container.read(drawerSelectionProvider.notifier).start('s1');
    fixture.container.read(drawerSelectionProvider.notifier).toggle(goneKey);
    await _settle(tester);

    final element = tester.element(find.byType(HomeShell));
    await pinSelectionFlow(element, element as WidgetRef);
    await archiveSelectionFlow(element, element as WidgetRef);
    await _settle(tester);

    expect(fixture.host.argsOf('workspace/pinSession'), isEmpty);
    expect(fixture.host.argsOf('workspace/archiveSession'), isEmpty);
    expect(fixture.agentBackend.updateCalls, isEmpty);
  });
}
