// Focused widget tests for the shared native-parity action sheet used by
// external agent conversations and unsent drafts
// (`showAgentConversationActions`).
//
//   flutter test test/agents/agent_conversation_actions_test.dart

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/artifacts.dart' show FilesChannel;
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_cache.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/ui/agents/agent_conversation_actions.dart';
import 'package:dsh_app/ui/replay/conversation_out.dart';
import 'package:dsh_app/ui/share/share_panel.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/test_fonts.dart' show withTestFonts;

final _owner = ReadListIdentity.of(['local', 'acct-a']);
final _now = DateTime.utc(2026, 11, 22, 10, 0);

AgentConversation _ext(
  String id,
  String title, {
  String status = 'idle',
  bool pinned = false,
  bool archived = false,
}) => AgentConversation(
  id: id,
  agent: 'codex',
  title: title,
  cwd: '/root/A',
  status: status,
  updatedAt: _now,
  pinned: pinned,
  archived: archived,
);

class _FakeBackend implements AgentConversationBackend {
  _FakeBackend({
    List<AgentConversation> rows = const [],
    this.managementSupported = true,
    Map<String, List<CollaborationItem>>? transcripts,
  }) : rows = List<AgentConversation>.of(rows),
       transcripts = {...?transcripts};

  List<AgentConversation> rows;
  final Map<String, List<CollaborationItem>> transcripts;
  bool managementSupported;
  final List<({String id, String? title, bool? pinned, bool? archived})> updateCalls = [];
  final List<String> deleteCalls = [];

  @override
  Future<List<AgentConversationAgent>?> catalog() async => const [
    AgentConversationAgent(id: 'codex', models: ['gpt-5.3-codex'], chat: true, cli: true),
    AgentConversationAgent(id: 'claude', chat: true, cli: true),
  ];

  @override
  Future<bool> supportsManagement() async => managementSupported;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async => AgentConversationPage(
    conversations: [
      for (final row in rows)
        if (row.archived == query.archived && (query.cwd == null || row.cwd == query.cwd)) row,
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
    final index = rows.indexWhere((row) => row.id == id);
    if (index < 0) throw const DshRemoteException('conversation-not-found', 'Conversation not found');
    final current = rows[index];
    rows[index] = AgentConversation(
      id: current.id,
      agent: current.agent,
      title: title ?? current.title,
      cwd: current.cwd,
      status: current.status,
      updatedAt: current.updatedAt,
      pinned: pinned ?? current.pinned,
      archived: archived ?? current.archived,
    );
    return rows[index];
  }

  @override
  Future<String> renameNativeSession(String sessionId, String title) => throw UnimplementedError();

  @override
  Future<void> delete(String id, {required String requestId}) async {
    deleteCalls.add(id);
    rows.removeWhere((row) => row.id == id);
  }

  @override
  Future<List<CollaborationItem>> transcript(String id) async => [...(transcripts[id] ?? const [])];
}

/// Records any plain-text share so tests can prove there is no preview fallback.
class _RecordingOut extends ConversationOut {
  _RecordingOut() : super(files: const FilesChannel());

  final List<String> textShares = [];

  @override
  Future<void> shareText(String text) async => textShares.add(text);
}

class _HostController extends ActiveHostController {
  _HostController(this._initial);

  final HostRef _initial;

  @override
  HostRef build() => _initial;

  void switchHost(HostRef next) => state = next;
}

typedef _Harness = ({ProviderContainer container, _FakeBackend backend, _RecordingOut out, WidgetRef ref});

Future<_Harness> _pump(WidgetTester tester, {required _FakeBackend backend, _RecordingOut? out}) async {
  SharedPreferences.setMockInitialValues({});
  final recording = out ?? _RecordingOut();
  late WidgetRef capturedRef;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        activeHostProvider.overrideWith(() => _HostController(HostRef.local)),
        operatingSystemProvider.overrideWithValue('android'),
        readListIdentityProvider.overrideWithValue(_owner),
        verifiedHostPreferenceIdentityProvider.overrideWithValue(_owner),
        agentConversationBackendProvider.overrideWithValue(backend),
        conversationOutProvider.overrideWithValue(recording),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: withTestFonts(buildLightTheme()),
        locale: AppLocale.zhCN,
        supportedLocales: AppLocale.supported,
        localizationsDelegates: L10n.localizationsDelegates,
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) {
              capturedRef = ref;
              return const SizedBox.expand();
            },
          ),
        ),
      ),
    ),
  );
  await _settle(tester);
  final container = ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
  return (container: container, backend: backend, out: recording, ref: capturedRef);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump();
  }
  await tester.pump(const Duration(milliseconds: 320));
  for (var i = 0; i < 4; i++) {
    await tester.pump();
  }
}

BuildContext _ctx(WidgetTester tester) => tester.element(find.byType(Scaffold));

void main() {
  setUp(() {
    AppLocale.use(AppLocale.zhCN);
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('sheet shows external actions and rename updates the conversation title', (tester) async {
    final conv = _ext('codex:e1', 'Old title');
    final h = await _pump(tester, backend: _FakeBackend(rows: [conv]));
    h.container.read(readListCacheProvider).stamp(conv, _owner, h.backend);
    final l10n = AppLocale.l10n;

    final future = showAgentConversationActions(_ctx(tester), h.ref, title: 'Old title', conversation: conv);
    await _settle(tester);

    expect(find.byKey(agentConversationActionPinKey), findsOneWidget);
    expect(find.byKey(agentConversationActionRenameKey), findsOneWidget);
    expect(find.byKey(agentConversationActionFolderKey), findsOneWidget);
    expect(find.byKey(agentConversationActionShareKey), findsOneWidget);
    expect(find.byKey(agentConversationActionArchiveKey), findsOneWidget);
    expect(find.byKey(agentConversationActionDeleteKey), findsOneWidget);

    await tester.tap(find.byKey(agentConversationActionRenameKey));
    await _settle(tester);
    expect(find.text(l10n.shellRenameChat), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Renamed by sheet');
    await tester.tap(find.text(l10n.commonSave));
    await _settle(tester);
    await future;

    expect(h.backend.updateCalls, [(id: 'codex:e1', title: 'Renamed by sheet', pinned: null, archived: null)]);
  });

  testWidgets('pin and unpin route to updateConversation', (tester) async {
    final conv = _ext('codex:e1', 'Pin me');
    final h = await _pump(tester, backend: _FakeBackend(rows: [conv]));
    h.container.read(readListCacheProvider).stamp(conv, _owner, h.backend);
    final l10n = AppLocale.l10n;

    var future = showAgentConversationActions(_ctx(tester), h.ref, title: 'Pin me', conversation: conv);
    await _settle(tester);
    await tester.tap(find.byKey(agentConversationActionPinKey));
    await _settle(tester);
    await future;
    expect(h.backend.updateCalls.last, (id: 'codex:e1', title: null, pinned: true, archived: null));

    // Now the row is pinned, so the sheet offers Unpin.
    final pinnedRow = h.backend.rows.single;
    future = showAgentConversationActions(_ctx(tester), h.ref, title: 'Pin me', conversation: pinnedRow);
    await _settle(tester);
    expect(find.text(l10n.shellUnpin), findsOneWidget);
    await tester.tap(find.byKey(agentConversationActionPinKey));
    await _settle(tester);
    await future;
    expect(h.backend.updateCalls.last, (id: 'codex:e1', title: null, pinned: false, archived: null));
  });

  testWidgets('archive updates the conversation and Undo restores it', (tester) async {
    final conv = _ext('codex:e1', 'Archive me');
    final h = await _pump(tester, backend: _FakeBackend(rows: [conv]));
    h.container.read(readListCacheProvider).stamp(conv, _owner, h.backend);
    final l10n = AppLocale.l10n;

    showAgentConversationActions(_ctx(tester), h.ref, title: 'Archive me', conversation: conv);
    await _settle(tester);
    await tester.tap(find.byKey(agentConversationActionArchiveKey));
    await _settle(tester);
    expect(h.backend.updateCalls.last, (id: 'codex:e1', title: null, pinned: null, archived: true));

    await tester.tap(find.text(l10n.shellUndo));
    await _settle(tester);
    expect(h.backend.updateCalls.last, (id: 'codex:e1', title: null, pinned: null, archived: false));
  });

  testWidgets('delete asks for confirmation before deleting', (tester) async {
    final conv = _ext('codex:e1', 'Delete me');
    final h = await _pump(tester, backend: _FakeBackend(rows: [conv]));
    h.container.read(readListCacheProvider).stamp(conv, _owner, h.backend);

    final future = showAgentConversationActions(_ctx(tester), h.ref, title: 'Delete me', conversation: conv);
    await _settle(tester);
    await tester.tap(find.byKey(agentConversationActionDeleteKey));
    await _settle(tester);
    expect(find.byKey(agentConversationActionDeleteConfirmDialogKey), findsOneWidget);

    await tester.tap(find.byKey(agentConversationActionDeleteConfirmButtonKey));
    await _settle(tester);
    await future;
    expect(h.backend.deleteCalls, ['codex:e1']);
  });

  testWidgets('draft rename uses renameDraft and never touches the host', (tester) async {
    final h = await _pump(tester, backend: _FakeBackend());
    final notifier = h.container.read(agentWorkbenchProvider.notifier);
    notifier.newDraft(const AgentConversationAgent(id: 'codex'));
    await _settle(tester);
    final draft = h.container.read(agentWorkbenchProvider).activeTab!;
    final l10n = AppLocale.l10n;

    final future = showAgentConversationActions(_ctx(tester), h.ref, title: 'Draft', tab: draft);
    await _settle(tester);
    expect(find.byKey(agentConversationActionRenameKey), findsOneWidget);
    expect(find.byKey(agentConversationActionCloseTabKey), findsOneWidget);
    // A draft has no host conversation: pin/archive/share/delete are absent.
    expect(find.byKey(agentConversationActionPinKey), findsNothing);
    expect(find.byKey(agentConversationActionDeleteKey), findsNothing);

    await tester.tap(find.byKey(agentConversationActionRenameKey));
    await _settle(tester);
    await tester.enterText(find.byType(TextField), 'My draft name');
    await tester.tap(find.text(l10n.commonSave));
    await _settle(tester);
    await future;

    expect(h.container.read(agentWorkbenchProvider).activeTab?.displayName, 'My draft name');
    expect(h.backend.updateCalls, isEmpty);
  });

  testWidgets('unsupported management hides pin and archive but keeps folder and delete', (tester) async {
    final conv = _ext('codex:e1', 'No manage');
    final h = await _pump(tester, backend: _FakeBackend(rows: [conv], managementSupported: false));
    h.container.read(readListCacheProvider).stamp(conv, _owner, h.backend);

    showAgentConversationActions(_ctx(tester), h.ref, title: 'No manage', conversation: conv);
    await _settle(tester);

    expect(find.byKey(agentConversationActionPinKey), findsNothing);
    expect(find.byKey(agentConversationActionArchiveKey), findsNothing);
    expect(find.byKey(agentConversationActionFolderKey), findsOneWidget);
    expect(find.byKey(agentConversationActionDeleteKey), findsOneWidget);
  });

  testWidgets('share with an empty transcript reports empty and never falls back to text', (tester) async {
    final conv = _ext('codex:e1', 'Nothing to share');
    final h = await _pump(tester, backend: _FakeBackend(rows: [conv], transcripts: {'codex:e1': const []}));
    h.container.read(readListCacheProvider).stamp(conv, _owner, h.backend);
    final l10n = AppLocale.l10n;

    final future = showAgentConversationActions(_ctx(tester), h.ref, title: 'Nothing to share', conversation: conv);
    await _settle(tester);
    await tester.tap(find.byKey(agentConversationActionShareKey));
    await _settle(tester);
    await future;

    expect(find.text(l10n.viewShareEmpty), findsOneWidget);
    expect(h.out.textShares, isEmpty, reason: 'share must not fall back to a plain-text preview');
    expect(find.byType(SharePanel), findsNothing);
  });

  testWidgets('share opens the share panel built from the visible transcript', (tester) async {
    final conv = _ext('codex:e1', 'Share me');
    final h = await _pump(
      tester,
      backend: _FakeBackend(
        rows: [conv],
        transcripts: {
          'codex:e1': const [
            CollaborationItem(id: 'u1', kind: 'user', title: '', text: 'Question?'),
            CollaborationItem(id: 'a1', kind: 'assistant', title: '', text: 'Answer.'),
          ],
        },
      ),
    );
    h.container.read(readListCacheProvider).stamp(conv, _owner, h.backend);

    showAgentConversationActions(_ctx(tester), h.ref, title: 'Share me', conversation: conv);
    await _settle(tester);
    await tester.tap(find.byKey(agentConversationActionShareKey));
    await _settle(tester);

    expect(find.byType(SharePanel), findsOneWidget);
    expect(h.out.textShares, isEmpty);
  });

  testWidgets('switching host while the sheet is open drops the action', (tester) async {
    final conv = _ext('codex:e1', 'Owner fence');
    final h = await _pump(tester, backend: _FakeBackend(rows: [conv]));
    h.container.read(readListCacheProvider).stamp(conv, _owner, h.backend);

    showAgentConversationActions(_ctx(tester), h.ref, title: 'Owner fence', conversation: conv);
    await _settle(tester);
    expect(find.byKey(agentConversationActionPinKey), findsOneWidget);

    // The account/host changes while the sheet is open.
    h.container.read(activeHostProvider.notifier).select(const HostRef.ssh('other'));
    await _settle(tester);
    await tester.tap(find.byKey(agentConversationActionPinKey));
    await _settle(tester);

    expect(h.backend.updateCalls, isEmpty);
  });
}
