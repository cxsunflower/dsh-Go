// Behavioral widget tests for `AgentConversationView` (standalone external
// agent conversations: Claude Code, Codex, Antigravity) exercising real
// Riverpod state (`agentWorkbenchProvider`, `agentConversationCatalogProvider`,
// `agentConversationTranscriptProvider`, `taskTerminalProvider`), real
// `TerminalAttachment` frames, and real `CollaborationTerminalView`.

import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/terminal_state.dart';
import 'package:dsh_app/state/workspaces_state.dart';
import 'package:dsh_app/ui/agents/agent_conversation_view.dart';
import 'package:dsh_app/ui/agents/collaboration_terminal_view.dart';
import 'package:dsh_app/ui/agents/provider_theme.dart';
import 'package:dsh_app/ui/common/side_insets.dart';
import 'package:dsh_app/ui/common/status_dot.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/test_fonts.dart' show withTestFonts;

// ── Self-contained fakes (real TerminalAttachment + AgentConversationBackend) ─

Map<String, Object?> _terminalInfoJson(String id, {String state = 'running', int? exitCode}) => {
  'id': id,
  'shell': {'path': '/bin/bash', 'name': 'bash', 'args': ['-i']},
  'title': id,
  'cwd': '/repo/app',
  'cols': 80,
  'rows': 24,
  'state': state,
  'exitCode': exitCode,
};

class _FakeAttach {
  _FakeAttach(this.id);

  final String id;
  final down = StreamController<Object?>();
  final sent = <Map<String, Object?>>[];
  int _seq = 0;
  bool cancelled = false;

  String get written => [
    for (final c in sent)
      if (c['type'] == 'write') c['data']! as String,
  ].join();

  void snapshot(Map<String, Object?> info, {String screen = '', bool writable = true}) {
    _seq = 3;
    down.add({
      'type': 'snapshot',
      'sequence': _seq,
      'screen': screen,
      'info': info,
      'writable': writable,
      'inputWindow': {'maxBytes': 262144, 'frameOverheadBytes': 74},
    });
  }

  void output(String data) => down.add({'type': 'output', 'sequence': ++_seq, 'data': data});

  void state(Map<String, Object?> info, {bool writable = true}) =>
      down.add({'type': 'state', 'info': info, 'writable': writable});

  void receive(Object? value) {
    final command = (value! as Map).cast<String, Object?>();
    sent.add(command);
    scheduleMicrotask(() => down.add({'type': 'ack', 'sequence': command['sequence']}));
  }
}

class _FakeTerminalBackend implements TerminalBackend {
  _FakeTerminalBackend({Map<String, String> screens = const {}}) {
    for (final entry in screens.entries) {
      host[entry.key] = _terminalInfoJson(entry.key);
      this.screens[entry.key] = entry.value;
    }
  }

  @override
  bool supported = true;

  @override
  bool offOnHost = false;

  final Map<String, Map<String, Object?>> host = {};
  final Map<String, String> screens = {};
  final calls = <String>[];
  final attaches = <_FakeAttach>[];
  final _reconnects = StreamController<void>.broadcast();

  @override
  Stream<void> get reconnected => _reconnects.stream;

  @override
  Future<TerminalEnvironment> environment() async => const TerminalEnvironment(cwd: '/repo/app');

  @override
  Future<List<TerminalShell>> shells() async => const [
    TerminalShell(path: '/bin/bash', name: 'bash', args: ['-i']),
  ];

  @override
  Future<List<TerminalInfo>> list() async => [for (final t in host.values) TerminalInfo.fromJson(t)!];

  @override
  Future<TerminalInfo> create(String id, {required int cols, required int rows, String? shellPath}) async {
    calls.add('create');
    final info = _terminalInfoJson(id);
    host[id] = info;
    return TerminalInfo.fromJson(info)!;
  }

  @override
  Future<void> rename(String id, String title) async => calls.add('rename:$id');

  @override
  Future<void> close(String id) async => calls.add('close:$id');

  @override
  Stream<void> retain(String id) {
    calls.add('retain:$id');
    final controller = StreamController<void>();
    scheduleMicrotask(() {
      if (!controller.isClosed) controller.add(null);
    });
    return controller.stream;
  }

  @override
  TerminalAttachment attach(String id, TerminalEnvironment environment) {
    calls.add('attach:$id');
    final fake = _FakeAttach(id);
    attaches.add(fake);
    final attachment = TerminalAttachment.over(
      items: fake.down.stream,
      send: fake.receive,
      cancel: () async => fake.cancelled = true,
      environment: environment,
    );
    final info = host[id];
    if (info == null) {
      fake.down.addError(const DshRemoteException('terminal/unavailable', 'Terminal no longer exists'));
    } else {
      fake.snapshot(info, screen: screens[id] ?? '', writable: info['state'] == 'running');
    }
    return attachment;
  }
}

class _RecordedCreate {
  const _RecordedCreate({
    required this.requestId,
    required this.agent,
    required this.cwd,
    required this.workspaceId,
    required this.model,
    required this.surface,
    required this.prompt,
  });

  final String requestId;
  final String agent;
  final String? cwd;
  final String? workspaceId;
  final String? model;
  final String surface;
  final String? prompt;
}

class _RecordedResume {
  const _RecordedResume({required this.id, required this.requestId, required this.surface, this.restart = false});

  final String id;
  final String requestId;
  final String surface;
  final bool restart;
}

class _FakeAgentConversationBackend implements AgentConversationBackend {
  _FakeAgentConversationBackend({
    this.agents = const [],
    List<AgentConversation>? historyRows,
    Map<String, List<CollaborationItem>>? transcripts,
    this.onCreate,
    this.onResume,
    this.transcriptError,
  }) : historyRows = [...?historyRows],
       transcripts = {
         if (transcripts != null)
           for (final entry in transcripts.entries) entry.key: [...entry.value],
       };

  List<AgentConversationAgent>? agents;
  List<AgentConversation> historyRows;
  final Map<String, List<CollaborationItem>> transcripts;
  Future<AgentConversation> Function(_RecordedCreate call)? onCreate;
  Future<AgentConversation> Function(_RecordedResume call)? onResume;
  Object? transcriptError;
  Object? historyError;

  final createCalls = <_RecordedCreate>[];
  final resumeCalls = <_RecordedResume>[];
  final deleteCalls = <({String id, String requestId})>[];
  final transcriptCalls = <String>[];
  int _seq = 1;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => agents == null ? null : [...agents!];

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async {
    if (historyError case final err?) throw err;
    final filtered = [
      for (final row in historyRows)
        if (query.scope != 'workspace' || query.cwd == null || row.cwd == query.cwd) row,
    ];
    return AgentConversationPage(conversations: filtered);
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
    final call = _RecordedCreate(
      requestId: requestId,
      agent: agent,
      cwd: cwd,
      workspaceId: workspaceId,
      model: model,
      surface: surface,
      prompt: prompt,
    );
    createCalls.add(call);
    if (onCreate != null) return onCreate!(call);
    final n = _seq++;
    return AgentConversation(
      id: 'conv-$agent-$n',
      agent: agent,
      title: prompt?.trim().isNotEmpty == true ? prompt!.trim() : '$agent session',
      cwd: cwd ?? '/workspace/app',
      status: 'running',
      updatedAt: DateTime.utc(2026, 11, 21, 7, 0, n),
      model: model,
      ownerSessionId: 'owner-sess-$n',
      terminalId: 'pty-$agent-$n',
      canResume: true,
    );
  }

  @override
  Future<AgentConversation> resume(
    String id, {
    required String requestId,
    String surface = 'chat',
    bool restart = false,
  }) async {
    final call = _RecordedResume(id: id, requestId: requestId, surface: surface, restart: restart);
    resumeCalls.add(call);
    if (onResume != null) return onResume!(call);
    return AgentConversation(
      id: id,
      agent: 'claude',
      title: 'Resumed $id',
      cwd: '/workspace/app',
      status: 'running',
      updatedAt: DateTime.utc(2026, 11, 21, 7, 5),
      ownerSessionId: 'owner-resumed-1',
      terminalId: 'pty-resumed-1',
      canResume: true,
    );
  }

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
  Future<void> delete(String id, {required String requestId}) async {
    deleteCalls.add((id: id, requestId: requestId));
    historyRows.removeWhere((row) => row.id == id);
  }

  @override
  Future<List<CollaborationItem>> transcript(String id) async {
    transcriptCalls.add(id);
    if (transcriptError case final err?) throw err;
    return [...(transcripts[id] ?? const <CollaborationItem>[])];
  }
}

class _MutableHostController extends ActiveHostController {
  _MutableHostController(this._initial);

  final HostRef _initial;

  @override
  HostRef build() => _initial;

  void switchHost(HostRef next) => state = next;
}

const _claudeAgent = AgentConversationAgent(
  id: 'claude',
  models: ['claude-sonnet-4-5', 'claude-opus-4-1'],
  model: 'claude-sonnet-4-5',
  chat: true,
  cli: true,
);

const _codexAgent = AgentConversationAgent(
  id: 'codex',
  models: ['gpt-5.3-codex', 'o3'],
  model: 'gpt-5.3-codex',
  chat: true,
  cli: true,
);

const _antigravityAgent = AgentConversationAgent(
  id: 'antigravity',
  models: ['gemini-2.5-pro'],
  model: 'gemini-2.5-pro',
  theme: 'tokyo-night',
  chat: true,
  cli: true,
);

List<Override> _overrides({
  required _FakeAgentConversationBackend backend,
  _FakeTerminalBackend? terminal,
  void Function(String sessionId)? onTerminalSessionWatch,
  HostRef initialHost = HostRef.local,
}) => [
  activeHostProvider.overrideWith(() => _MutableHostController(initialHost)),
  operatingSystemProvider.overrideWithValue('android'),
  agentConversationBackendProvider.overrideWithValue(backend),
  if (terminal != null)
    terminalBackendProvider.overrideWith((ref, sessionId) {
      onTerminalSessionWatch?.call(sessionId);
      return terminal;
    }),
];

Future<void> _settle(WidgetTester tester, {Duration delay = const Duration(milliseconds: 300)}) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump();
  }
  await tester.pump(delay);
  for (var i = 0; i < 3; i++) {
    await tester.pump();
  }
}

Future<ProviderContainer> _pumpViewApp(
  WidgetTester tester, {
  required Widget home,
  required List<Override> overrides,
  Brightness brightness = Brightness.light,
  AppAccent accent = AppAccent.mist,
  Locale locale = AppLocale.zhCN,
  Size logicalSize = const Size(412, 892),
}) async {
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = logicalSize * 2;
  tester.view.padding = const FakeViewPadding(top: 64, bottom: 48);
  tester.view.viewPadding = const FakeViewPadding(top: 64, bottom: 48);
  addTearDown(tester.view.reset);

  final previousLocale = AppLocale.current;
  AppLocale.use(locale);
  addTearDown(() => AppLocale.use(previousLocale));

  await tester.pumpWidget(
    ProviderScope(
      overrides: overrides,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: withTestFonts(buildLightTheme(accent: accent)),
        darkTheme: withTestFonts(buildDarkTheme(accent: accent)),
        themeMode: brightness == Brightness.dark ? ThemeMode.dark : ThemeMode.light,
        locale: locale,
        supportedLocales: AppLocale.supported,
        localizationsDelegates: L10n.localizationsDelegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: MirroredSideInsets(child: child!),
        ),
        home: home,
      ),
    ),
  );
  await _settle(tester);
  return ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
}

/// Host widget mirroring `AgentWorkbenchHost` mounting `AgentConversationView`
/// with a per-tab ValueKey.
class _WorkbenchTestHost extends ConsumerWidget {
  const _WorkbenchTestHost({this.onOpenDrawer, this.keyByTab = true});

  final VoidCallback? onOpenDrawer;
  final bool keyByTab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tab = ref.watch(agentWorkbenchProvider).activeTab;
    if (tab == null) return const Scaffold(body: SizedBox.shrink());
    return AgentConversationView(
      key: keyByTab ? ValueKey('agent-conv-${tab.key}') : null,
      tab: tab,
      onOpenDrawer: onOpenDrawer,
    );
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('External drafts, model selection, and exact first SEND', () {
    testWidgets('draft renders immediate composer, supports setModel before start, and clears only matching draft on ack', (
      tester,
    ) async {
      final startGate = Completer<AgentConversation>();
      final backend = _FakeAgentConversationBackend(
        agents: const [_claudeAgent, _codexAgent],
        onCreate: (call) => startGate.future,
      );
      final terminal = _FakeTerminalBackend(screens: const {'pty-claude-1': 'claude> ready\r\n'});
      var drawerTapped = 0;

      final container = await _pumpViewApp(
        tester,
        home: _WorkbenchTestHost(onOpenDrawer: () => drawerTapped++),
        overrides: _overrides(backend: backend, terminal: terminal),
      );

      final wb = container.read(agentWorkbenchProvider.notifier);
      final tabKey = wb.newDraft(_claudeAgent, cwd: '/repo/dsh-Go');
      await _settle(tester);

      // Drawer callback button works when provided.
      expect(find.byKey(AgentConversationView.drawerButtonKey), findsOneWidget);
      await tester.tap(find.byKey(AgentConversationView.drawerButtonKey));
      await tester.pump();
      expect(drawerTapped, 1);

      // Shows agent + configured model + draft ready card + immediate composer.
      expect(find.byKey(AgentConversationView.draftReadyCardKey), findsOneWidget);
      expect(find.text('claude-sonnet-4-5'), findsOneWidget);

      // Model can be changed via setModel before first start.
      await tester.tap(find.byKey(AgentConversationView.modelSelectorKey));
      await _settle(tester);
      await tester.tap(find.byKey(AgentConversationView.modelOptionKey('claude-opus-4-1')));
      await _settle(tester);
      expect(container.read(agentWorkbenchProvider).activeTab?.model, 'claude-opus-4-1');
      expect(find.text('claude-opus-4-1'), findsOneWidget);

      // Exact prompt is sent via controller.start(key, prompt: exactText).
      const exactPrompt = '  Inspect bridge 404 edge case  ';
      await tester.enterText(find.byKey(AgentConversationView.composerKey), exactPrompt);
      await tester.pump();
      await tester.tap(find.byKey(AgentConversationView.sendButtonKey));
      await tester.pump();

      expect(backend.createCalls, hasLength(1));
      expect(backend.createCalls.single.agent, 'claude');
      expect(backend.createCalls.single.model, 'claude-opus-4-1');
      expect(backend.createCalls.single.surface, 'chat');
      expect(backend.createCalls.single.prompt, exactPrompt);

      // Before ack: draft is NOT prematurely cleared.
      final fieldBeforeAck = tester.widget<TextField>(find.byKey(AgentConversationView.composerKey));
      expect(fieldBeforeAck.controller?.text, exactPrompt);
      expect(container.read(agentWorkbenchProvider).activeTab?.draft, exactPrompt);

      // Complete ack -> matching draft clears cleanly.
      startGate.complete(
        AgentConversation(
          id: 'conv-claude-live',
          agent: 'claude',
          title: 'Inspect bridge 404 edge case',
          cwd: '/repo/dsh-Go',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 10),
          model: 'claude-opus-4-1',
          ownerSessionId: 'owner-sess-1',
          terminalId: 'pty-claude-1',
          canResume: true,
        ),
      );
      await _settle(tester);

      final fieldAfterAck = tester.widget<TextField>(find.byKey(AgentConversationView.composerKey));
      expect(fieldAfterAck.controller?.text, isEmpty);
      expect(container.read(agentWorkbenchProvider).tabs.firstWhere((t) => t.key == tabKey).draft, isEmpty);
    });

    testWidgets('editing draft while awaiting start ack preserves the newer draft', (tester) async {
      final startGate = Completer<AgentConversation>();
      final backend = _FakeAgentConversationBackend(
        agents: const [_codexAgent],
        onCreate: (_) => startGate.future,
      );
      final terminal = _FakeTerminalBackend(screens: const {'pty-codex-1': 'codex> ready\r\n'});

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(backend: backend, terminal: terminal),
      );

      final wb = container.read(agentWorkbenchProvider.notifier);
      wb.newDraft(_codexAgent, cwd: '/repo/dsh-Go');
      await _settle(tester);

      await tester.enterText(find.byKey(AgentConversationView.composerKey), 'first message');
      await tester.pump();
      await tester.tap(find.byKey(AgentConversationView.sendButtonKey));
      await tester.pump();
      expect(backend.createCalls.single.prompt, 'first message');

      // User edits draft while start() is still awaiting ack.
      await tester.enterText(find.byKey(AgentConversationView.composerKey), 'follow-up already typed');
      await tester.pump();

      startGate.complete(
        AgentConversation(
          id: 'conv-codex-1',
          agent: 'codex',
          title: 'first message',
          cwd: '/repo/dsh-Go',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 11),
          model: 'gpt-5.3-codex',
          ownerSessionId: 'owner-codex-1',
          terminalId: 'pty-codex-1',
          canResume: true,
        ),
      );
      await _settle(tester);

      // Non-matching draft must remain intact in both composer and controller.
      final field = tester.widget<TextField>(find.byKey(AgentConversationView.composerKey));
      expect(field.controller?.text, 'follow-up already typed');
      expect(container.read(agentWorkbenchProvider).activeTab?.draft, 'follow-up already typed');
    });
  });

  group('Shared ownerSessionId + terminalId continuity & CLI startup', () {
    testWidgets('subsequent sends reuse ownerSessionId + terminalId, respect takeover/writable, and CLI has zero overlays', (
      tester,
    ) async {
      const ownerId = 'owner-session-42';
      const terminalId = 'pty-claude-42';
      final watchedTerminalSessions = <String>[];
      final backend = _FakeAgentConversationBackend(
        agents: const [_claudeAgent],
        transcripts: {
          'conv-live-42': const [
            CollaborationItem(id: 'm1', kind: 'user', title: '', text: 'Audit auth'),
            CollaborationItem(id: 'm2', kind: 'tool', title: 'Read', text: 'lib/auth.dart'),
            CollaborationItem(id: 'm3', kind: 'assistant', title: '', text: 'Checking auth guards.'),
          ],
        },
      );
      final terminal = _FakeTerminalBackend(screens: const {terminalId: 'claude> live session\r\n'});

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(
          backend: backend,
          terminal: terminal,
          onTerminalSessionWatch: watchedTerminalSessions.add,
        ),
      );

      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-live-42',
          agent: 'claude',
          title: 'Audit auth',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 12),
          model: 'claude-sonnet-4-5',
          ownerSessionId: ownerId,
          terminalId: terminalId,
          canResume: true,
        ),
      );
      await _settle(tester);

      // Attached through taskTerminalProvider with leadId == ownerSessionId.
      expect(watchedTerminalSessions, contains(ownerId));
      expect(terminal.attaches, hasLength(1));
      final sharedAttach = terminal.attaches.single;
      expect(sharedAttach.id, terminalId);
      expect(terminal.calls, isNot(contains('create')));

      // Subsequent send writes directly to the SAME authentic PTY.
      const followUp = 'check token expiry too';
      await tester.enterText(find.byKey(AgentConversationView.composerKey), followUp);
      await tester.pump();
      await tester.tap(find.byKey(AgentConversationView.sendButtonKey));
      await _settle(tester, delay: TaskTerminalController.submitWaitFor(followUp));
      expect(sharedAttach.written, '$followUp\r');
      expect(backend.createCalls, isEmpty);

      // Switch to CLI: same single attachment, live PTY output renders cleanly without chat composer overlay.
      await tester.tap(find.byKey(AgentConversationView.surfaceCliKey));
      await _settle(tester);
      expect(find.byKey(const ValueKey('collab-terminal-shell')), findsOneWidget);
      expect(find.byKey(AgentConversationView.composerKey), findsNothing);
      expect(terminal.attaches, hasLength(1));
      expect(identical(terminal.attaches.single, sharedAttach), isTrue);

      sharedAttach.output('STREAM_RAW_OK\r\n');
      await tester.pump();
      final liveState = container.read(taskTerminalProvider((leadId: ownerId, terminalId: terminalId)));
      expect(liveState.terminal.buffer.getText(), contains('STREAM_RAW_OK'));

      backend.onResume = (call) async => AgentConversation(
        id: call.id,
        agent: 'claude',
        title: 'Live Claude',
        cwd: '/repo/app',
        status: 'running',
        updatedAt: DateTime.utc(2026, 11, 21, 7, 11),
        model: 'claude-sonnet-4-5',
        ownerSessionId: ownerId,
        terminalId: terminalId,
        canResume: true,
      );
      await tester.tap(find.byKey(AgentConversationView.refreshButtonKey));
      await _settle(tester);
      expect(terminal.attaches.map((a) => a.id), [terminalId, terminalId]);
      expect(terminal.attaches.last.written, isEmpty);
      expect(backend.createCalls, isEmpty);
      expect(backend.resumeCalls, hasLength(1));
      expect(backend.resumeCalls.single.restart, isTrue);

      // Switch back to Chat and simulate write refusal (taken by another client).
      await tester.tap(find.byKey(AgentConversationView.surfaceChatKey));
      await _settle(tester);

      terminal.attaches.last.state(_terminalInfoJson(terminalId, state: 'running'), writable: false);
      await _settle(tester);
      expect(find.text(AppLocale.l10n.collabTerminalTakeControl), findsOneWidget);

      // Taking over reconnects to the SAME terminalId and restores writable input.
      await tester.tap(find.text(AppLocale.l10n.collabTerminalTakeControl));
      await _settle(tester);
      expect(terminal.attaches.last.id, terminalId);
      expect(container.read(taskTerminalProvider((leadId: ownerId, terminalId: terminalId))).canType, isTrue);
    });

    testWidgets('choosing CLI on a draft starts CLI shell without sending any dummy first prompt', (tester) async {
      final backend = _FakeAgentConversationBackend(
        agents: const [_codexAgent],
        onCreate: (call) async => AgentConversation(
          id: 'conv-cli-only',
          agent: call.agent,
          title: 'Codex CLI',
          cwd: call.cwd ?? '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 15),
          model: call.model,
          ownerSessionId: 'owner-cli-1',
          terminalId: 'pty-cli-1',
          canResume: true,
        ),
      );
      final terminal = _FakeTerminalBackend(screens: const {'pty-cli-1': 'codex cli ready\r\n'});

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(backend: backend, terminal: terminal),
      );

      final wb = container.read(agentWorkbenchProvider.notifier);
      final key = wb.newDraft(_codexAgent, cwd: '/repo/app');
      await _settle(tester);

      await tester.enterText(find.byKey(AgentConversationView.composerKey), 'unsent draft');
      await tester.pump();

      // Switch to CLI surface: starts real CLI shell with prompt == null.
      await tester.tap(find.byKey(AgentConversationView.surfaceCliKey));
      await _settle(tester);

      expect(backend.createCalls, hasLength(1));
      expect(backend.createCalls.single.surface, 'cli');
      expect(backend.createCalls.single.prompt, isNull);
      expect(find.byKey(const ValueKey('collab-terminal-shell')), findsOneWidget);
      expect(terminal.attaches.single.id, 'pty-cli-1');
      // Unsent chat draft was not hijacked or cleared by CLI start.
      expect(container.read(agentWorkbenchProvider).tabs.firstWhere((t) => t.key == key).draft, 'unsent draft');
    });

    testWidgets('opening a draft directly in CLI mode starts CLI shell without dummy prompt', (tester) async {
      final backend = _FakeAgentConversationBackend(
        agents: const [_codexAgent],
        onCreate: (call) async => AgentConversation(
          id: 'conv-cli-direct',
          agent: call.agent,
          title: 'Codex CLI',
          cwd: call.cwd ?? '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 16),
          model: call.model,
          ownerSessionId: 'owner-cli-2',
          terminalId: 'pty-cli-2',
          canResume: true,
        ),
      );
      final terminal = _FakeTerminalBackend(screens: const {'pty-cli-2': 'codex direct cli\r\n'});

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(backend: backend, terminal: terminal),
      );

      container.read(agentWorkbenchProvider.notifier).newDraft(_codexAgent, surface: 'cli', cwd: '/repo/app');
      await _settle(tester);

      expect(backend.createCalls, hasLength(1));
      expect(backend.createCalls.single.surface, 'cli');
      expect(backend.createCalls.single.prompt, isNull);
      expect(find.byKey(const ValueKey('collab-terminal-shell')), findsOneWidget);
    });
  });

  group('Transcript polling, native tool names, error/stream states, and per-tab restoration', () {
    testWidgets('renders native tool names, stream/error items, and pauses polling on CLI surface', (tester) async {
      final backend = _FakeAgentConversationBackend(
        agents: const [_codexAgent],
        transcripts: {
          'conv-poll-1': const [
            CollaborationItem(id: 'i1', kind: 'user', title: '', text: 'Run tests'),
            CollaborationItem(id: 'i2', kind: 'tool', title: 'apply_patch', text: 'lib/app.dart'),
            CollaborationItem(id: 'i3', kind: 'stream', title: 'stdout', text: 'running 12 tests...'),
            CollaborationItem(id: 'i4', kind: 'error', title: 'rate_limit', text: '429 usage limit hit'),
          ],
        },
      );
      final terminal = _FakeTerminalBackend(screens: const {'pty-poll-1': 'codex>\r\n'});

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(backend: backend, terminal: terminal),
      );

      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-poll-1',
          agent: 'codex',
          title: 'Run tests',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 20),
          ownerSessionId: 'owner-poll-1',
          terminalId: 'pty-poll-1',
          canResume: true,
        ),
      );
      await _settle(tester);

      expect(find.text('apply_patch'), findsOneWidget);
      expect(find.text('running 12 tests...'), findsOneWidget);
      expect(find.text('429 usage limit hit'), findsOneWidget);

      // Switch to CLI: transcript provider is unwatched, so 2s poll stops completely.
      await tester.tap(find.byKey(AgentConversationView.surfaceCliKey));
      await _settle(tester);
      final callsBeforeCliWait = backend.transcriptCalls.length;
      await tester.pump(const Duration(seconds: 3));
      expect(backend.transcriptCalls.length, callsBeforeCliWait);

      // Switch back to Chat: transcript watch resumes and loads fresh output.
      backend.transcripts['conv-poll-1'] = [
        ...backend.transcripts['conv-poll-1']!,
        const CollaborationItem(id: 'i5', kind: 'assistant', title: 'final', text: 'Recovered and passed.'),
      ];
      await tester.tap(find.byKey(AgentConversationView.surfaceChatKey));
      await _settle(tester);
      expect(backend.transcriptCalls.length, greaterThan(callsBeforeCliWait));
      expect(find.text('Recovered and passed.'), findsOneWidget);
    });

    testWidgets('restores per-tab draft input, surface mode, and host-scoped reading position from initial latest', (
      tester,
    ) async {
      final longItems = [
        for (var i = 0; i < 30; i++)
          CollaborationItem(
            id: 'line-$i',
            kind: i.isEven ? 'user' : 'assistant',
            title: '',
            text: 'Transcript entry number $i with enough body content to span multiple lines in the viewport.',
          ),
      ];
      final backend = _FakeAgentConversationBackend(
        agents: const [_claudeAgent, _codexAgent],
        transcripts: {'conv-scroll-a': longItems},
      );
      final terminal = _FakeTerminalBackend(
        screens: const {
          'pty-a': 'claude>\r\n',
          'pty-b': 'codex>\r\n',
        },
      );

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(keyByTab: true),
        overrides: _overrides(backend: backend, terminal: terminal),
      );

      final wb = container.read(agentWorkbenchProvider.notifier);
      final keyA = wb.open(
        AgentConversation(
          id: 'conv-scroll-a',
          agent: 'claude',
          title: 'Long Thread A',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 25),
          ownerSessionId: 'owner-a',
          terminalId: 'pty-a',
          canResume: true,
        ),
      );
      await _settle(tester);

      // Initial open lands at the latest entry, not the top.
      expect(find.byKey(const ValueKey<String>('agent-conv-item-line-29')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('agent-conv-item-line-0')), findsNothing);

      // Type per-tab draft and scroll up toward older entries on Tab A.
      await tester.enterText(find.byKey(AgentConversationView.composerKey), 'draft for tab A');
      await tester.pump();
      await tester.drag(find.byKey(AgentConversationView.transcriptListKey('claude')), const Offset(0, 600));
      await _settle(tester);
      expect(find.byKey(const ValueKey<String>('agent-conv-item-line-29')), findsNothing);
      final visibleBeforeSwitch = [
        for (var i = 0; i < 30; i++)
          if (find.byKey(ValueKey<String>('agent-conv-item-line-$i')).evaluate().isNotEmpty) 'line-$i',
      ];
      expect(visibleBeforeSwitch, isNotEmpty);
      final anchorId = visibleBeforeSwitch.first;
      final anchorTopBefore = tester.getTopLeft(find.byKey(ValueKey<String>('agent-conv-item-$anchorId'))).dy;

      // Open Tab B in CLI mode (unmounts Tab A just like AgentWorkbenchHost).
      final keyB = wb.open(
        AgentConversation(
          id: 'conv-b',
          agent: 'codex',
          title: 'CLI Thread B',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 26),
          ownerSessionId: 'owner-b',
          terminalId: 'pty-b',
          canResume: true,
        ),
        surface: 'cli',
      );
      await _settle(tester);
      expect(find.byKey(const ValueKey('collab-terminal-shell')), findsOneWidget);

      // Switch back to Tab A -> restores chat surface, draft text, and reading position!
      wb.activate(keyA);
      await _settle(tester);
      expect(find.byKey(AgentConversationView.composerKey), findsOneWidget);
      final restoredField = tester.widget<TextField>(find.byKey(AgentConversationView.composerKey));
      expect(restoredField.controller?.text, 'draft for tab A');
      final anchorFinderAfter = find.byKey(ValueKey<String>('agent-conv-item-$anchorId'));
      expect(anchorFinderAfter, findsOneWidget);
      expect(tester.getTopLeft(anchorFinderAfter).dy, closeTo(anchorTopBefore, 2.0));

      // Switch back to Tab B -> restores CLI mode.
      wb.activate(keyB);
      await _settle(tester);
      expect(find.byKey(const ValueKey('collab-terminal-shell')), findsOneWidget);

      // Switching hosts isolates reading positions even for the same conversation id:
      // remote host opens at initial latest rather than inheriting local's older offset.
      (container.read(activeHostProvider.notifier) as _MutableHostController).switchHost(const HostRef.ssh('remote-1'));
      await _settle(tester);
      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-scroll-a',
          agent: 'claude',
          title: 'Long Thread A',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 25),
          ownerSessionId: 'owner-a',
          terminalId: 'pty-a',
          canResume: true,
        ),
      );
      await _settle(tester);
      expect(find.byKey(const ValueKey<String>('agent-conv-item-line-29')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('agent-conv-item-line-0')), findsNothing);
    });
  });

  group('Historic rows, explicit resume, and real missing CLI / login / rate-limit errors', () {
    testWidgets('historic row is readable without auto-resume and resumes explicitly by opaque id', (tester) async {
      final backend = _FakeAgentConversationBackend(
        agents: const [_claudeAgent],
        transcripts: {
          'opaque-hist-99': const [
            CollaborationItem(id: 'h1', kind: 'user', title: '', text: 'Previous question'),
            CollaborationItem(id: 'h2', kind: 'assistant', title: '', text: 'Previous answer from history'),
          ],
        },
        onResume: (call) async => AgentConversation(
          id: call.id,
          agent: 'claude',
          title: 'Historic Thread',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 30),
          model: 'claude-sonnet-4-5',
          ownerSessionId: 'owner-resumed-99',
          terminalId: 'pty-resumed-99',
          canResume: true,
        ),
      );
      final terminal = _FakeTerminalBackend(screens: const {'pty-resumed-99': 'claude> resumed\r\n'});

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(backend: backend, terminal: terminal),
      );

      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'opaque-hist-99',
          agent: 'claude',
          title: 'Historic Thread',
          cwd: '/repo/app',
          status: 'idle',
          updatedAt: DateTime.utc(2026, 11, 20, 18, 0),
          model: 'claude-sonnet-4-5',
          canResume: true,
        ),
      );
      await _settle(tester);

      // Transcript is readable, no automatic resume occurred.
      expect(find.text('Previous answer from history'), findsOneWidget);
      expect(backend.resumeCalls, isEmpty);
      expect(find.byKey(AgentConversationView.resumeButtonKey), findsOneWidget);

      // Explicit Resume calls backend.resume with the exact opaque id.
      await tester.tap(find.byKey(AgentConversationView.resumeButtonKey));
      await _settle(tester);

      expect(backend.resumeCalls, hasLength(1));
      expect(backend.resumeCalls.single.id, 'opaque-hist-99');
      expect(find.byKey(AgentConversationView.composerKey), findsOneWidget);
      expect(terminal.attaches.single.id, 'pty-resumed-99');
    });

    testWidgets('surfaces real missing CLI, login required, and rate limit DshRemoteException messages verbatim', (
      tester,
    ) async {
      Object nextError = const DshRemoteException('cli-not-found', 'claude executable not found in PATH');
      final backend = _FakeAgentConversationBackend(
        agents: const [_claudeAgent],
        onCreate: (_) async => throw nextError,
      );

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(backend: backend),
      );

      final l10n = AppLocale.l10n;
      container.read(agentWorkbenchProvider.notifier).newDraft(_claudeAgent, cwd: '/repo/app');
      await _settle(tester);

      await tester.enterText(find.byKey(AgentConversationView.composerKey), 'hello');
      await tester.pump();
      await tester.tap(find.byKey(AgentConversationView.sendButtonKey));
      await _settle(tester);

      expect(find.byKey(AgentConversationView.errorBannerKey), findsOneWidget);
      expect(find.text(l10n.agentConvErrorCliMissingTitle), findsOneWidget);
      expect(find.text('claude executable not found in PATH'), findsOneWidget);

      // Auth required error.
      nextError = const DshRemoteException('auth-required', 'Run claude login to authenticate');
      await tester.tap(find.byKey(AgentConversationView.errorRetryButtonKey));
      await _settle(tester);
      expect(find.text(l10n.agentConvErrorLoginRequiredTitle), findsOneWidget);
      expect(find.text('Run claude login to authenticate'), findsOneWidget);

      // Rate limit error.
      nextError = const DshRemoteException('rate-limited', 'Rate limit exceeded; retry after 60s');
      await tester.tap(find.byKey(AgentConversationView.errorRetryButtonKey));
      await _settle(tester);
      expect(find.text(l10n.agentConvErrorRateLimitTitle), findsOneWidget);
      expect(find.text('Rate limit exceeded; retry after 60s'), findsOneWidget);
    });

    testWidgets('transcript load failure shows real error and recovers on retry', (tester) async {
      final backend = _FakeAgentConversationBackend(
        agents: const [_claudeAgent],
        transcriptError: const DshRemoteException('auth-required', 'Session token expired'),
        transcripts: {
          'conv-err-1': const [
            CollaborationItem(id: 'ok-1', kind: 'assistant', title: '', text: 'Transcript loaded after retry.'),
          ],
        },
      );

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(backend: backend),
      );

      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-err-1',
          agent: 'claude',
          title: 'Recoverable transcript',
          cwd: '/repo/app',
          status: 'idle',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 32),
          canResume: false,
        ),
      );
      await _settle(tester);

      expect(find.text(AppLocale.l10n.agentConvErrorLoginRequiredTitle), findsOneWidget);
      expect(find.text('Session token expired'), findsOneWidget);
      expect(find.byKey(AgentConversationView.retryTranscriptKey), findsOneWidget);

      backend.transcriptError = null;
      await tester.tap(find.byKey(AgentConversationView.retryTranscriptKey));
      await _settle(tester);
      expect(find.text('Transcript loaded after retry.'), findsOneWidget);
    });
  });

  group('DSH native theme/accent on touch chat, opposite host CLI mode, and 1.3x scale safety', () {
    testWidgets('touch chat uses ambient DSH theme and accent over transparent Scaffold while raw CLI retains host light terminalPalette', (
      tester,
    ) async {
      const lightClaude = AgentConversationAgent(
        id: 'claude',
        models: ['claude-sonnet-4-5'],
        model: 'claude-sonnet-4-5',
        theme: 'light',
        chat: true,
        cli: true,
      );
      final backend = _FakeAgentConversationBackend(agents: const [lightClaude]);
      final terminal = _FakeTerminalBackend(screens: const {'pty-claude-light': 'claude>\r\n'});

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(backend: backend, terminal: terminal),
        brightness: Brightness.dark,
        accent: AppAccent.amber,
      );

      container.read(agentWorkbenchProvider.notifier).newDraft(lightClaude);
      await _settle(tester);

      final expected = ProviderVisualSpec.of('claude', Brightness.dark, hostTheme: 'light');
      expect(expected.terminalPalette.brightness, Brightness.light);
      expect(expected.terminalPalette.background, ProviderTerminalPalette.claudeLight.background);
      expect(find.byKey(AgentConversationView.viewKey('claude', expected.themeId)), findsOneWidget);

      // Transparent Scaffold over HomeShell wallpaper + ambient DSH dark theme & amber accent.
      final scaffold = tester.widget<Scaffold>(find.byKey(AgentConversationView.viewKey('claude', expected.themeId)));
      expect(scaffold.backgroundColor, Colors.transparent);
      final darkAmberTheme = buildDarkTheme(accent: AppAccent.amber);
      final headerElement = tester.element(find.byKey(AgentConversationView.headerKey('claude')));
      final theme = Theme.of(headerElement);
      expect(theme.brightness, Brightness.dark);
      expect(theme.colorScheme.primary, darkAmberTheme.colorScheme.primary);
      expect(DshColors.of(headerElement).codeWellBg, DshColors.forAccent(Brightness.dark, AppAccent.amber).codeWellBg);

      // Switching to raw CLI retains the host-requested light terminalPalette.
      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-claude-light-cli',
          agent: 'claude',
          title: 'Light CLI under dark DSH',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 34),
          model: 'claude-sonnet-4-5',
          theme: 'light',
          ownerSessionId: 'owner-claude-light',
          terminalId: 'pty-claude-light',
          canResume: true,
        ),
        surface: 'cli',
      );
      await _settle(tester);

      final termView = tester.widget<CollaborationTerminalView>(find.byType(CollaborationTerminalView));
      expect(termView.spec.terminalPalette.brightness, Brightness.light);
      expect(termView.spec.terminalPalette.background, ProviderTerminalPalette.claudeLight.background);
    });

    testWidgets('touch chat keeps light DSH theme under opposite host Tokyo Night CLI at 1.3x text scale with zero overflow', (
      tester,
    ) async {
      final backend = _FakeAgentConversationBackend(
        agents: const [_antigravityAgent],
        transcripts: {
          'conv-ag-tokyo': const [
            CollaborationItem(id: 'a1', kind: 'user', title: '', text: 'Check narrow phone width at 1.3x scale'),
            CollaborationItem(id: 'a2', kind: 'tool', title: 'run_command', text: 'flutter test'),
            CollaborationItem(id: 'a3', kind: 'assistant', title: '', text: 'Zero overflow confirmed.'),
          ],
        },
      );
      final terminal = _FakeTerminalBackend(screens: const {'pty-ag-tokyo': 'antigravity>\r\n'});

      final container = await _pumpViewApp(
        tester,
        home: MediaQuery(
          data: const MediaQueryData(size: Size(360, 780), textScaler: TextScaler.linear(1.3)),
          child: const _WorkbenchTestHost(),
        ),
        overrides: _overrides(backend: backend, terminal: terminal),
        brightness: Brightness.light,
        accent: AppAccent.amber,
        logicalSize: const Size(360, 780),
      );

      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-ag-tokyo',
          agent: 'antigravity',
          title: 'Narrow phone layout verification with a very long title',
          cwd: '/workspace/very-long-project-name',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 7, 35),
          model: 'gemini-2.5-pro',
          theme: 'tokyo-night',
          ownerSessionId: 'owner-ag-1',
          terminalId: 'pty-ag-tokyo',
          canResume: true,
        ),
      );
      await _settle(tester);

      final expected = ProviderVisualSpec.of('antigravity', Brightness.light, hostTheme: 'tokyo-night');
      expect(expected.terminalPalette.brightness, Brightness.dark);
      expect(expected.terminalPalette.background, ProviderTerminalPalette.tokyoNight.background);
      expect(find.byKey(AgentConversationView.viewKey('antigravity', expected.themeId)), findsOneWidget);

      final scaffold = tester.widget<Scaffold>(
        find.byKey(AgentConversationView.viewKey('antigravity', expected.themeId)),
      );
      expect(scaffold.backgroundColor, Colors.transparent);
      final lightAmberTheme = buildLightTheme(accent: AppAccent.amber);
      final theme = Theme.of(tester.element(find.byKey(AgentConversationView.headerKey('antigravity'))));
      expect(theme.brightness, Brightness.light);
      expect(theme.colorScheme.primary, lightAmberTheme.colorScheme.primary);
      expect(find.byKey(AgentConversationView.runningTerminalBannerKey), findsNothing);
      expect(find.text('run_command'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Raw CLI surface still gets the dark Tokyo Night terminalPalette.
      await tester.tap(find.byKey(AgentConversationView.surfaceCliKey));
      await _settle(tester);
      final termView = tester.widget<CollaborationTerminalView>(find.byType(CollaborationTerminalView));
      expect(termView.spec.terminalPalette.brightness, Brightness.dark);
      expect(termView.spec.terminalPalette.background, ProviderTerminalPalette.tokyoNight.background);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      '360dp/1.3x header compacts long model name so localized status and provider remain untruncated and readable',
      (tester) async {
        const longModel = 'qa/wb-deepseek-v4-preview-20261121';
        const longModelAgent = AgentConversationAgent(
          id: 'antigravity',
          models: [longModel, 'gemini-2.5-pro'],
          model: longModel,
          theme: 'tokyo-night',
          chat: true,
          cli: true,
        );

        for (final locale in [AppLocale.zhCN, AppLocale.en]) {
          final backend = _FakeAgentConversationBackend(
            agents: const [longModelAgent],
            transcripts: {
              'conv-ag-360': const [
                CollaborationItem(id: 'm1', kind: 'user', title: '', text: 'Remember the code Larch-4N'),
                CollaborationItem(id: 'm2', kind: 'assistant', title: '', text: 'Larch-4N'),
              ],
            },
          );
          final terminal = _FakeTerminalBackend(screens: const {'pty-ag-360': 'antigravity>\r\n'});
          var drawerTapped = 0;

          final container = await _pumpViewApp(
            tester,
            home: MediaQuery(
              data: const MediaQueryData(size: Size(360, 780), textScaler: TextScaler.linear(1.3)),
              child: _WorkbenchTestHost(onOpenDrawer: () => drawerTapped++),
            ),
            overrides: _overrides(backend: backend, terminal: terminal),
            locale: locale,
            logicalSize: const Size(360, 780),
          );

          container.read(agentWorkbenchProvider.notifier).open(
            AgentConversation(
              id: 'conv-ag-360',
              agent: 'antigravity',
              title: 'Larch-4N',
              cwd: '/workspace/very-long-project-name',
              status: 'running',
              updatedAt: DateTime.utc(2026, 11, 21, 13, 19),
              model: longModel,
              theme: 'tokyo-night',
              ownerSessionId: 'owner-ag-360',
              terminalId: 'pty-ag-360',
              canResume: true,
            ),
          );
          await _settle(tester);

          final l10n = AppLocale.l10n;
          final header = find.byKey(AgentConversationView.headerKey('antigravity'));
          expect(header, findsOneWidget);
          expect(tester.takeException(), isNull);

          // Drawer, refresh, and Chat/CLI controls remain intact.
          expect(find.byKey(AgentConversationView.drawerButtonKey), findsOneWidget);
          expect(find.byKey(AgentConversationView.refreshButtonKey), findsOneWidget);
          expect(find.byKey(AgentConversationView.surfaceChatKey), findsOneWidget);
          expect(find.byKey(AgentConversationView.surfaceCliKey), findsOneWidget);

          // Long model name collapses to a compact icon button with full model tooltip & sheet.
          expect(find.descendant(of: header, matching: find.text(longModel)), findsNothing);
          final modelIconButton = find.descendant(of: header, matching: find.byTooltip(l10n.viewModelLabel(longModel)));
          expect(modelIconButton, findsOneWidget);
          expect(find.descendant(of: header, matching: find.byIcon(AppIcons.model)), findsOneWidget);
          expect(tester.getSize(modelIconButton).width, lessThanOrEqualTo(52));

          // Main title pill gets the flexible width and renders title + localized status + provider untruncated.
          final titleFinder = find.descendant(of: header, matching: find.text('Larch-4N'));
          expect(titleFinder, findsOneWidget);
          final titlePill = find.ancestor(of: titleFinder, matching: find.byType(GlassSurface)).first;
          expect(tester.getSize(titlePill).width, greaterThanOrEqualTo(180));
          final titleParagraph = tester.renderObject<RenderParagraph>(titleFinder);
          expect(titleParagraph.didExceedMaxLines, isFalse);

          final expectedSubtitle = '${l10n.collabStatusRunning} · ${l10n.collabAgentAntigravity}';
          final subtitleFinder = find.descendant(of: header, matching: find.text(expectedSubtitle));
          expect(subtitleFinder, findsOneWidget);
          final subtitleParagraph = tester.renderObject<RenderParagraph>(subtitleFinder);
          expect(subtitleParagraph.didExceedMaxLines, isFalse);

          // Tapping compact model icon inspects the full model name in a bottom sheet.
          await tester.tap(modelIconButton);
          await _settle(tester);
          expect(find.text(longModel), findsOneWidget);
          Navigator.of(tester.element(find.text(longModel))).pop();
          await _settle(tester);

          // Drawer and refresh actions still work cleanly.
          await tester.tap(find.byKey(AgentConversationView.drawerButtonKey));
          await tester.pump();
          expect(drawerTapped, 1);

          final callsBeforeRefresh = backend.transcriptCalls.length;
          await tester.tap(find.byKey(AgentConversationView.refreshButtonKey));
          await _settle(tester);
          expect(backend.transcriptCalls.length, greaterThan(callsBeforeRefresh));
          expect(tester.takeException(), isNull);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        }
      },
    );

    testWidgets(
      'compact draft model button preserves real model choice at 360dp/1.3x without truncating provider or status',
      (tester) async {
        const longDefaultModel = 'qa/wb-deepseek-v4-default-20261121';
        const longAltModel = 'qa/wb-deepseek-v4-alt-20261121';
        const draftAgent = AgentConversationAgent(
          id: 'claude',
          models: [longDefaultModel, longAltModel],
          model: longDefaultModel,
          chat: true,
          cli: true,
        );

        final backend = _FakeAgentConversationBackend(agents: const [draftAgent]);
        final container = await _pumpViewApp(
          tester,
          home: MediaQuery(
            data: const MediaQueryData(size: Size(360, 780), textScaler: TextScaler.linear(1.3)),
            child: _WorkbenchTestHost(onOpenDrawer: () {}),
          ),
          overrides: _overrides(backend: backend),
          logicalSize: const Size(360, 780),
        );

        container.read(agentWorkbenchProvider.notifier).newDraft(draftAgent, cwd: '/repo/dsh-Go');
        await _settle(tester);

        final l10n = AppLocale.l10n;
        final header = find.byKey(AgentConversationView.headerKey('claude'));
        expect(find.descendant(of: header, matching: find.text(longDefaultModel)), findsNothing);
        expect(find.byKey(AgentConversationView.modelSelectorKey), findsOneWidget);
        expect(
          find.descendant(of: header, matching: find.byTooltip(l10n.viewModelLabel(longDefaultModel))),
          findsOneWidget,
        );

        final providerFinder = find.descendant(of: header, matching: find.text(l10n.collabAgentClaude));
        expect(providerFinder, findsOneWidget);
        expect(tester.renderObject<RenderParagraph>(providerFinder).didExceedMaxLines, isFalse);

        final statusFinder = find.descendant(of: header, matching: find.text('${l10n.agentConvStatusDraft} · dsh-Go'));
        expect(statusFinder, findsOneWidget);
        expect(tester.renderObject<RenderParagraph>(statusFinder).didExceedMaxLines, isFalse);

        await tester.tap(find.byKey(AgentConversationView.modelSelectorKey));
        await _settle(tester);
        await tester.tap(find.byKey(AgentConversationView.modelOptionKey(longAltModel)));
        await _settle(tester);
        expect(container.read(agentWorkbenchProvider).activeTab?.model, longAltModel);
        expect(
          find.descendant(of: header, matching: find.byTooltip(l10n.viewModelLabel(longAltModel))),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'wide header keeps expanded model name alongside title, status, provider, and workspace',
      (tester) async {
        const longModel = 'qa/wb-deepseek-v4-alt-20261121';
        const wideAgent = AgentConversationAgent(
          id: 'claude',
          models: [longModel],
          model: longModel,
          chat: true,
          cli: true,
        );

        final backend = _FakeAgentConversationBackend(
          agents: const [wideAgent],
          transcripts: {
            'conv-wide-1': const [
              CollaborationItem(id: 'w1', kind: 'assistant', title: '', text: 'Wide layout ready.'),
            ],
          },
        );
        final terminal = _FakeTerminalBackend(screens: const {'pty-wide-1': 'claude>\r\n'});
        final container = await _pumpViewApp(
          tester,
          home: _WorkbenchTestHost(onOpenDrawer: () {}),
          overrides: _overrides(backend: backend, terminal: terminal),
          logicalSize: const Size(720, 900),
        );

        container.read(agentWorkbenchProvider.notifier).open(
          AgentConversation(
            id: 'conv-wide-1',
            agent: 'claude',
            title: 'Larch-4N wide thread',
            cwd: '/repo/dsh-Go',
            status: 'running',
            updatedAt: DateTime.utc(2026, 11, 21, 13, 25),
            model: longModel,
            ownerSessionId: 'owner-wide-1',
            terminalId: 'pty-wide-1',
            canResume: true,
          ),
        );
        await _settle(tester);

        final l10n = AppLocale.l10n;
        final header = find.byKey(AgentConversationView.headerKey('claude'));
        expect(find.descendant(of: header, matching: find.text(longModel)), findsOneWidget);
        final subtitle = '${l10n.collabStatusRunning} · ${l10n.collabAgentClaude} · dsh-Go';
        final subtitleFinder = find.descendant(of: header, matching: find.text(subtitle));
        expect(subtitleFinder, findsOneWidget);
        expect(tester.renderObject<RenderParagraph>(subtitleFinder).didExceedMaxLines, isFalse);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Compact header keeps the title visible beside chrome on real phone widths', () {
    // Regression for the signed 274dp build where the title line vanished and
    // the pill showed only the status: the title must stay readable with the
    // drawer, model, reload, and More controls all still reachable, on BOTH the
    // chat and CLI surfaces (they share one header).
    Future<void> expectVisibleHeader(
      WidgetTester tester, {
      required Size logicalSize,
      required double textScale,
      required String title,
    }) async {
      final backend = _FakeAgentConversationBackend(
        agents: const [_codexAgent],
        transcripts: {
          'conv-visible': const [
            CollaborationItem(id: 'm1', kind: 'assistant', title: '', text: 'Visible body'),
          ],
        },
      );
      final terminal = _FakeTerminalBackend(screens: const {'pty-visible': 'codex>\r\n'});
      final container = await _pumpViewApp(
        tester,
        home: MediaQuery(
          data: MediaQueryData(size: logicalSize, textScaler: TextScaler.linear(textScale)),
          child: _WorkbenchTestHost(onOpenDrawer: () {}),
        ),
        overrides: _overrides(backend: backend, terminal: terminal),
        logicalSize: logicalSize,
      );
      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-visible',
          agent: 'codex',
          title: title,
          cwd: '/repo/dsh-Go',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 22, 9, 0),
          model: _codexAgent.model,
          ownerSessionId: 'owner-visible',
          terminalId: 'pty-visible',
          canResume: true,
        ),
      );
      await _settle(tester);

      final l10n = AppLocale.l10n;
      final header = find.byKey(AgentConversationView.headerKey('codex'));
      expect(header, findsOneWidget);
      expect(tester.takeException(), isNull);

      // Every chrome control remains reachable on the compact header.
      expect(find.byKey(AgentConversationView.drawerButtonKey), findsOneWidget);
      expect(find.byKey(AgentConversationView.refreshButtonKey), findsOneWidget);
      expect(find.byKey(AgentConversationView.actionsButtonKey), findsOneWidget);
      expect(
        find.descendant(of: header, matching: find.byTooltip(l10n.viewModelLabel(_codexAgent.model!))),
        findsOneWidget,
      );

      void expectTitleVisible(String where) {
        final titleFinder = find.descendant(of: header, matching: find.text(title));
        expect(titleFinder, findsOneWidget, reason: 'title missing on $where at $logicalSize');
        final size = tester.getSize(titleFinder);
        expect(
          size.width,
          greaterThan(40),
          reason: 'title collapsed to an unreadable width on $where at $logicalSize x$textScale',
        );
        expect(
          size.height,
          greaterThan(8),
          reason: 'title collapsed to an unreadable height on $where at $logicalSize x$textScale',
        );
        final rect = tester.getRect(titleFinder);
        expect(rect.overlaps(tester.getRect(header)), isTrue);
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(logicalSize.width));
      }

      expectTitleVisible('chat');

      // The same shared header must keep the title on the CLI surface.
      await tester.tap(find.byKey(AgentConversationView.surfaceCliKey));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(AgentConversationView.actionsButtonKey), findsOneWidget);
      expect(find.byKey(AgentConversationView.refreshButtonKey), findsOneWidget);
      expectTitleVisible('CLI');
    }

    testWidgets('274dp portrait keeps the title visible in chat and CLI', (tester) async {
      await expectVisibleHeader(
        tester,
        logicalSize: const Size(274, 610),
        textScale: 1.0,
        title: 'Larch-4N visible title',
      );
    });

    testWidgets('320dp with large text keeps the title visible in chat and CLI', (tester) async {
      await expectVisibleHeader(
        tester,
        logicalSize: const Size(320, 610),
        textScale: 1.3,
        title: 'Larch-4N visible title',
      );
    });

    // A restored historic conversation whose catalog has no model/default still
    // only gets `remaining` width beside reload/More. The header must validate
    // that width (not force a single row) or the title clips to ~38dp at 274dp.
    testWidgets('274dp model-less historic conversation keeps the title visible in chat and CLI', (tester) async {
      const modelLessAgent = AgentConversationAgent(id: 'codex', chat: true, cli: true);
      final backend = _FakeAgentConversationBackend(
        agents: const [modelLessAgent],
        transcripts: {
          'conv-nomodel': const [
            CollaborationItem(id: 'm1', kind: 'assistant', title: '', text: 'Historic body'),
          ],
        },
      );
      final container = await _pumpViewApp(
        tester,
        home: MediaQuery(
          data: const MediaQueryData(size: Size(274, 610), textScaler: TextScaler.linear(1.0)),
          child: _WorkbenchTestHost(onOpenDrawer: () {}),
        ),
        overrides: _overrides(backend: backend),
        logicalSize: const Size(274, 610),
      );
      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-nomodel',
          agent: 'codex',
          title: 'Larch-4N historic no model',
          cwd: '/repo/dsh-Go',
          status: 'idle',
          updatedAt: DateTime.utc(2026, 11, 22, 10, 0),
          canResume: true,
        ),
      );
      await _settle(tester);

      final header = find.byKey(AgentConversationView.headerKey('codex'));
      expect(header, findsOneWidget);
      expect(tester.takeException(), isNull);
      // No model control because the catalog exposes no model or default.
      expect(find.descendant(of: header, matching: find.byIcon(AppIcons.model)), findsNothing);
      expect(find.byKey(AgentConversationView.refreshButtonKey), findsOneWidget);
      expect(find.byKey(AgentConversationView.actionsButtonKey), findsOneWidget);

      void expectTitleVisible(String where) {
        final titleFinder = find.descendant(of: header, matching: find.text('Larch-4N historic no model'));
        expect(titleFinder, findsOneWidget, reason: 'title missing on $where');
        final size = tester.getSize(titleFinder);
        expect(size.width, greaterThan(40), reason: 'title clipped to $size on $where');
        expect(size.height, greaterThan(8));
      }

      expectTitleVisible('chat');

      await tester.tap(find.byKey(AgentConversationView.surfaceCliKey));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expectTitleVisible('CLI');
    });

    // The 96dp header Resume is the worst case: with no model control the old
    // single-row title left ~6dp. Stacking keeps the name readable.
    testWidgets('274dp model-less CLI historic with header Resume keeps the title visible', (tester) async {
      const modelLessAgent = AgentConversationAgent(id: 'codex', chat: true, cli: true);
      final backend = _FakeAgentConversationBackend(
        agents: const [modelLessAgent],
        transcripts: {'conv-end': const []},
      );
      final terminal = _FakeTerminalBackend();
      terminal.host['pty-end'] = _terminalInfoJson('pty-end', state: 'exited', exitCode: 0);
      final container = await _pumpViewApp(
        tester,
        home: MediaQuery(
          data: const MediaQueryData(size: Size(274, 610), textScaler: TextScaler.linear(1.0)),
          child: _WorkbenchTestHost(onOpenDrawer: () {}),
        ),
        overrides: _overrides(backend: backend, terminal: terminal),
        logicalSize: const Size(274, 610),
      );
      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-end',
          agent: 'codex',
          title: 'Larch-4N ended resume',
          cwd: '/repo/dsh-Go',
          status: 'idle',
          updatedAt: DateTime.utc(2026, 11, 22, 10, 5),
          ownerSessionId: 'owner-end',
          terminalId: 'pty-end',
          canResume: true,
        ),
      );
      await _settle(tester);

      await tester.tap(find.byKey(AgentConversationView.surfaceCliKey));
      await _settle(tester);

      final header = find.byKey(AgentConversationView.headerKey('codex'));
      expect(find.byKey(AgentConversationView.resumeButtonKey), findsOneWidget);
      expect(find.descendant(of: header, matching: find.byIcon(AppIcons.model)), findsNothing);
      expect(tester.takeException(), isNull);

      final titleFinder = find.descendant(of: header, matching: find.text('Larch-4N ended resume'));
      expect(titleFinder, findsOneWidget);
      final size = tester.getSize(titleFinder);
      expect(size.width, greaterThan(40), reason: 'title clipped to $size with header Resume');
      expect(size.height, greaterThan(8));
    });
  });

  group('Header host history status sync without copying control fields', () {
    testWidgets(
      'header shows current host idle status over cached running without copying differing terminalId or changing Resume behavior',
      (tester) async {
        final watchedTerminalSessions = <String>[];
        final backend = _FakeAgentConversationBackend(
          agents: const [_codexAgent],
          historyRows: [
            AgentConversation(
              id: 'conv-paper-kites',
              agent: 'codex',
              title: 'Paper kites',
              cwd: '/repo/app',
              status: 'idle',
              updatedAt: DateTime.utc(2026, 11, 21, 14, 10),
              model: 'gpt-5.3-codex',
              ownerSessionId: 'owner-host-other',
              terminalId: 'pty-host-other',
              canResume: false,
            ),
          ],
          transcripts: {
            'conv-paper-kites': const [
              CollaborationItem(id: 'pk1', kind: 'user', title: '', text: 'Draft paper kites poem'),
              CollaborationItem(id: 'pk2', kind: 'assistant', title: '', text: 'Paper kites drift over the ridge.'),
            ],
          },
          onResume: (call) async => AgentConversation(
            id: call.id,
            agent: 'codex',
            title: 'Paper kites',
            cwd: '/repo/app',
            status: 'running',
            updatedAt: DateTime.utc(2026, 11, 21, 14, 12),
            model: 'gpt-5.3-codex',
            ownerSessionId: 'owner-resumed-kites',
            terminalId: 'pty-resumed-kites',
            canResume: true,
          ),
        );
        // Only the host row's differing terminal and the future resumed terminal
        // are live; the cached tab's terminal is missing so Resume stays shown.
        final terminal = _FakeTerminalBackend(
          screens: const {
            'pty-host-other': 'codex> unrelated host terminal\r\n',
            'pty-resumed-kites': 'codex> resumed\r\n',
          },
        );

        final container = await _pumpViewApp(
          tester,
          home: const _WorkbenchTestHost(),
          overrides: _overrides(
            backend: backend,
            terminal: terminal,
            onTerminalSessionWatch: watchedTerminalSessions.add,
          ),
          locale: AppLocale.en,
          logicalSize: const Size(360, 780),
        );

        container.read(agentWorkbenchProvider.notifier).open(
          AgentConversation(
            id: 'conv-paper-kites',
            agent: 'codex',
            title: 'Paper kites',
            cwd: '/repo/app',
            status: 'running',
            updatedAt: DateTime.utc(2026, 11, 21, 14, 0),
            model: 'gpt-5.3-codex',
            ownerSessionId: 'owner-cached-1',
            terminalId: 'pty-cached-ended',
            canResume: true,
          ),
        );
        await _settle(tester);

        final l10n = AppLocale.l10n;
        final header = find.byKey(AgentConversationView.headerKey('codex'));
        expect(header, findsOneWidget);
        expect(find.descendant(of: header, matching: find.text('Paper kites')), findsOneWidget);
        expect(
          find.descendant(of: header, matching: find.text('${l10n.agentConvStatusIdle} · ${l10n.collabAgentCodex}')),
          findsOneWidget,
        );
        expect(find.descendant(of: header, matching: find.textContaining(l10n.collabStatusRunning)), findsNothing);
        expect(
          tester.widget<StatusDot>(find.descendant(of: header, matching: find.byType(StatusDot))).tone,
          StatusTone.ok,
        );

        // Cached tab control fields and PTY attachment are untouched by hostRow.
        expect(watchedTerminalSessions, contains('owner-cached-1'));
        expect(watchedTerminalSessions, isNot(contains('owner-host-other')));
        expect(terminal.attaches, hasLength(1));
        expect(terminal.attaches.single.id, 'pty-cached-ended');
        expect(find.byKey(AgentConversationView.composerKey), findsNothing);
        expect(find.byKey(AgentConversationView.resumeButtonKey), findsOneWidget);

        final cachedConv = container.read(agentWorkbenchProvider).activeTab!.conversation!;
        expect(cachedConv.status, 'running');
        expect(cachedConv.ownerSessionId, 'owner-cached-1');
        expect(cachedConv.terminalId, 'pty-cached-ended');
        expect(cachedConv.canResume, isTrue);

        // Explicit Resume still calls backend.resume by opaque id and attaches
        // to the resumed terminal without interference from hostRow.
        await tester.tap(find.byKey(AgentConversationView.resumeButtonKey));
        await _settle(tester);
        expect(backend.resumeCalls, hasLength(1));
        expect(backend.resumeCalls.single.id, 'conv-paper-kites');
        expect(terminal.attaches.last.id, 'pty-resumed-kites');
        expect(find.byKey(AgentConversationView.composerKey), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'header preserves live and stopped host statuses across workspaces, falls back when unavailable, and preserves drafts',
      (tester) async {
        final watchedTerminalSessions = <String>[];
        final backend = _FakeAgentConversationBackend(
          agents: const [_codexAgent],
          historyRows: [
            AgentConversation(
              id: 'conv-live-codex',
              agent: 'codex',
              title: 'Live Codex Thread',
              cwd: '/repo/app',
              status: 'running',
              updatedAt: DateTime.utc(2026, 11, 21, 14, 15),
              model: 'gpt-5.3-codex',
              ownerSessionId: 'owner-host-ignored',
              terminalId: 'pty-host-ignored',
              canResume: false,
            ),
          ],
          transcripts: {
            'conv-live-codex': const [
              CollaborationItem(id: 'l1', kind: 'assistant', title: '', text: 'Working on checks.'),
            ],
          },
        );
        final terminal = _FakeTerminalBackend(
          screens: const {
            'pty-live-1': 'codex> live\r\n',
            'pty-host-ignored': 'codex> ignored\r\n',
          },
        );

        final container = await _pumpViewApp(
          tester,
          home: const _WorkbenchTestHost(),
          overrides: [
            ..._overrides(
              backend: backend,
              terminal: terminal,
              onTerminalSessionWatch: watchedTerminalSessions.add,
            ),
            selectedWorkspaceProvider.overrideWithValue(
              const Workspace(workspaceId: 'ws-other', path: '/repo/other-ws', title: 'Other', sessionIds: []),
            ),
          ],
          logicalSize: const Size(360, 780),
        );

        final wb = container.read(agentWorkbenchProvider.notifier);
        wb.open(
          AgentConversation(
            id: 'conv-live-codex',
            agent: 'codex',
            title: 'Live Codex Thread',
            cwd: '/repo/app',
            status: 'running',
            updatedAt: DateTime.utc(2026, 11, 21, 14, 14),
            model: 'gpt-5.3-codex',
            ownerSessionId: 'owner-live-1',
            terminalId: 'pty-live-1',
            canResume: true,
          ),
        );
        await _settle(tester);

        final l10n = AppLocale.l10n;
        final header = find.byKey(AgentConversationView.headerKey('codex'));
        expect(
          find.descendant(of: header, matching: find.text('${l10n.collabStatusRunning} · ${l10n.collabAgentCodex}')),
          findsOneWidget,
        );
        expect(
          tester.widget<StatusDot>(find.descendant(of: header, matching: find.byType(StatusDot))).tone,
          StatusTone.busy,
        );
        expect(find.byKey(AgentConversationView.composerKey), findsOneWidget);
        expect(watchedTerminalSessions, contains('owner-live-1'));
        expect(watchedTerminalSessions, isNot(contains('owner-host-ignored')));
        expect(terminal.attaches, hasLength(1));
        final liveAttach = terminal.attaches.single;
        expect(liveAttach.id, 'pty-live-1');

        // Host row transitions to stopped (and drops terminalId/canResume):
        // header shows Stopped via scope:all lookup while live PTY stays intact.
        backend.historyRows = [
          AgentConversation(
            id: 'conv-live-codex',
            agent: 'codex',
            title: 'Live Codex Thread',
            cwd: '/repo/app',
            status: 'stopped',
            updatedAt: DateTime.utc(2026, 11, 21, 14, 16),
            model: 'gpt-5.3-codex',
            ownerSessionId: 'owner-host-ignored',
            terminalId: null,
            canResume: false,
          ),
        ];
        container.invalidate(agentConversationHistoryProvider);
        await _settle(tester);

        expect(
          find.descendant(of: header, matching: find.text('${l10n.agentConvStatusStopped} · ${l10n.collabAgentCodex}')),
          findsOneWidget,
        );
        expect(
          tester.widget<StatusDot>(find.descendant(of: header, matching: find.byType(StatusDot))).tone,
          StatusTone.idle,
        );
        expect(terminal.attaches, hasLength(1));
        expect(identical(terminal.attaches.single, liveAttach), isTrue);
        expect(find.byKey(AgentConversationView.composerKey), findsOneWidget);

        // A failed refresh retains the last verified host status via `.value`,
        // matching AgentConversationTabBar.
        backend.historyError = const DshRemoteException('unavailable', 'Host history offline');
        container.invalidate(agentConversationHistoryProvider);
        await _settle(tester);

        expect(
          find.descendant(of: header, matching: find.text('${l10n.agentConvStatusStopped} · ${l10n.collabAgentCodex}')),
          findsOneWidget,
        );
        expect(
          tester.widget<StatusDot>(find.descendant(of: header, matching: find.byType(StatusDot))).tone,
          StatusTone.idle,
        );

        // When host history succeeds without a matching row, header falls back
        // to cached status.
        backend.historyError = null;
        backend.historyRows = [];
        container.invalidate(agentConversationHistoryProvider);
        await _settle(tester);

        expect(
          find.descendant(of: header, matching: find.text('${l10n.collabStatusRunning} · ${l10n.collabAgentCodex}')),
          findsOneWidget,
        );
        expect(
          tester.widget<StatusDot>(find.descendant(of: header, matching: find.byType(StatusDot))).tone,
          StatusTone.busy,
        );

        // Draft tabs keep Draft/New status and draft UI untouched.
        wb.newDraft(_codexAgent, cwd: '/repo/app');
        await _settle(tester);

        expect(find.byKey(AgentConversationView.draftReadyCardKey), findsOneWidget);
        expect(
          find.descendant(of: header, matching: find.text('${l10n.agentConvStatusDraft} · app')),
          findsOneWidget,
        );
        expect(
          tester.widget<StatusDot>(find.descendant(of: header, matching: find.byType(StatusDot))).tone,
          StatusTone.idle,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('header falls back to cached status when initial host history is unavailable', (tester) async {
      final backend = _FakeAgentConversationBackend(
        agents: const [_codexAgent],
        transcripts: {
          'conv-cold-offline': const [
            CollaborationItem(id: 'c1', kind: 'assistant', title: '', text: 'Offline transcript.'),
          ],
        },
      )..historyError = const DshRemoteException('unavailable', 'Host history offline');
      final terminal = _FakeTerminalBackend(screens: const {'pty-cold-1': 'codex> live\r\n'});

      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(backend: backend, terminal: terminal),
        logicalSize: const Size(360, 780),
      );

      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-cold-offline',
          agent: 'codex',
          title: 'Cold Offline Thread',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 14, 20),
          model: 'gpt-5.3-codex',
          ownerSessionId: 'owner-cold-1',
          terminalId: 'pty-cold-1',
          canResume: true,
        ),
      );
      await _settle(tester);

      final l10n = AppLocale.l10n;
      final header = find.byKey(AgentConversationView.headerKey('codex'));
      expect(
        find.descendant(of: header, matching: find.text('${l10n.collabStatusRunning} · ${l10n.collabAgentCodex}')),
        findsOneWidget,
      );
      expect(
        tester.widget<StatusDot>(find.descendant(of: header, matching: find.byType(StatusDot))).tone,
        StatusTone.busy,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('Explicit newAttempt retry contract for create conflicts', () {
    testWidgets(
      'chat error banner keeps original receipt on Retry, reveals Start a new conversation only for resume-unavailable/request-conflict, and retains draft until fresh create succeeds',
      (tester) async {
        var attempt = 0;
        final seenRequestIds = <String>[];
        final backend = _FakeAgentConversationBackend(
          agents: const [_codexAgent],
          onCreate: (call) async {
            seenRequestIds.add(call.requestId);
            attempt++;
            if (attempt <= 2) {
              throw const DshRemoteException('resume-unavailable', 'Original create receipt cannot be resumed');
            }
            return AgentConversation(
              id: 'conv-fresh-1',
              agent: 'codex',
              title: call.prompt ?? 'codex',
              cwd: '/repo/app',
              status: 'running',
              updatedAt: DateTime.utc(2026, 11, 22, 6, 0),
              model: 'gpt-5.3-codex',
              ownerSessionId: 'owner-fresh-1',
              terminalId: 'pty-fresh-1',
              canResume: true,
            );
          },
        );
        final terminal = _FakeTerminalBackend(screens: const {'pty-fresh-1': 'codex> ready\r\n'});

        final container = await _pumpViewApp(
          tester,
          home: const _WorkbenchTestHost(),
          overrides: _overrides(backend: backend, terminal: terminal),
          locale: AppLocale.en,
          logicalSize: const Size(360, 780),
        );

        final tabKey = container.read(agentWorkbenchProvider.notifier).newDraft(_codexAgent, cwd: '/repo/app');
        await _settle(tester);

        await tester.enterText(find.byKey(AgentConversationView.composerKey), 'Check retry safety');
        await tester.pump();
        await tester.tap(find.byKey(AgentConversationView.sendButtonKey));
        await _settle(tester);

        // First failure: draft retained, ordinary Retry + explicit Start a new conversation both visible.
        expect(container.read(agentWorkbenchProvider).activeTab?.draft, 'Check retry safety');
        expect(find.byKey(AgentConversationView.errorRetryButtonKey), findsOneWidget);
        expect(find.byKey(AgentConversationView.errorNewAttemptButtonKey), findsOneWidget);
        expect(find.text('Start a new conversation'), findsOneWidget);
        expect(seenRequestIds, [tabKey]);

        // Ordinary Retry MUST keep the exact original receipt (no automatic fresh request ID).
        await tester.tap(find.byKey(AgentConversationView.errorRetryButtonKey));
        await _settle(tester);
        expect(seenRequestIds, [tabKey, tabKey]);
        expect(container.read(agentWorkbenchProvider).activeTab?.draft, 'Check retry safety');

        // Explicit Start a new conversation sends a fresh requestId and clears draft only once accepted.
        await tester.tap(find.byKey(AgentConversationView.errorNewAttemptButtonKey));
        await _settle(tester);
        expect(seenRequestIds.length, 3);
        expect(seenRequestIds[2], isNot(tabKey));
        expect(container.read(agentWorkbenchProvider).activeTab?.conversation?.id, 'conv-fresh-1');
        expect(container.read(agentWorkbenchProvider).activeTab?.draft, isEmpty);
      },
    );

    testWidgets(
      'CLI error banner shows Start a new conversation on request-conflict (not ordinary errors) and uses newAttempt on explicit tap',
      (tester) async {
        var failMode = 'unavailable';
        final seenRequestIds = <String>[];
        final backend = _FakeAgentConversationBackend(
          agents: const [_codexAgent],
          onCreate: (call) async {
            seenRequestIds.add(call.requestId);
            if (failMode == 'unavailable') {
              throw const DshRemoteException('unavailable', 'Host temporarily unreachable');
            }
            if (failMode == 'request-conflict') {
              throw const DshRemoteException('request-conflict', 'Create receipt belongs to another request');
            }
            return AgentConversation(
              id: 'conv-cli-fresh',
              agent: 'codex',
              title: 'codex',
              cwd: '/repo/app',
              status: 'running',
              updatedAt: DateTime.utc(2026, 11, 22, 6, 5),
              model: 'gpt-5.3-codex',
              ownerSessionId: 'owner-cli-fresh',
              terminalId: 'pty-cli-fresh',
              canResume: true,
            );
          },
        );
        final terminal = _FakeTerminalBackend(screens: const {'pty-cli-fresh': 'codex>\r\n'});

        final container = await _pumpViewApp(
          tester,
          home: const _WorkbenchTestHost(),
          overrides: _overrides(backend: backend, terminal: terminal),
          locale: AppLocale.zhCN,
          logicalSize: const Size(360, 780),
        );

        final tabKey = container.read(agentWorkbenchProvider.notifier).newDraft(
              _codexAgent,
              cwd: '/repo/app',
              surface: 'cli',
            );
        await _settle(tester);

        // Ordinary unavailable error: Retry shown, Start a new conversation MUST NOT appear.
        expect(find.byKey(AgentConversationView.errorRetryButtonKey), findsOneWidget);
        expect(find.byKey(AgentConversationView.errorNewAttemptButtonKey), findsNothing);
        expect(seenRequestIds, [tabKey]);

        // Retry gets request-conflict -> still same receipt, now explicit 开启新对话 appears.
        failMode = 'request-conflict';
        await tester.tap(find.byKey(AgentConversationView.errorRetryButtonKey));
        await _settle(tester);
        expect(seenRequestIds, [tabKey, tabKey]);
        expect(find.byKey(AgentConversationView.errorNewAttemptButtonKey), findsOneWidget);
        expect(find.text('开启新对话'), findsOneWidget);

        // Explicit 开启新对话 sends fresh requestId and starts CLI session.
        failMode = 'ok';
        await tester.tap(find.byKey(AgentConversationView.errorNewAttemptButtonKey));
        await _settle(tester);
        expect(seenRequestIds.length, 3);
        expect(seenRequestIds[2], isNot(tabKey));
        expect(container.read(agentWorkbenchProvider).activeTab?.conversation?.id, 'conv-cli-fresh');
      },
    );
  });

  group('Host-refused explicit title surfaces one localized notice', () {
    testWidgets('visible conversation shows shellRenameFailed once then acknowledges', (tester) async {
      final backend = _FakeAgentConversationBackend(
        agents: const [_codexAgent],
        transcripts: {'conv-rej': const []},
      );
      final container = await _pumpViewApp(
        tester,
        home: const _WorkbenchTestHost(),
        overrides: _overrides(backend: backend),
      );
      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-rej',
          agent: 'codex',
          title: 'Prompt-derived title',
          cwd: '/repo/dsh-Go',
          status: 'idle',
          updatedAt: DateTime.utc(2026, 11, 22, 9, 30),
          model: _codexAgent.model,
          canResume: false,
        ),
      );
      await _settle(tester);

      // The state owner reports the host's refusal of the user's chosen name.
      container.read(agentConversationTitleRejectionsProvider.notifier).report('conv-rej');
      await _settle(tester);

      // The visible view localizes it once and claims it so it cannot repeat.
      expect(find.text(AppLocale.l10n.shellRenameFailed), findsOneWidget);
      expect(container.read(agentConversationTitleRejectionsProvider), isEmpty);

      // A rebuild must not surface the notice again.
      await _settle(tester);
      expect(find.text(AppLocale.l10n.shellRenameFailed), findsOneWidget);
    });
  });
}
