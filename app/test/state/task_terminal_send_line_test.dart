import 'dart:async';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/terminal_state.dart';
import 'package:dsh_app/ui/agents/agent_conversation_view.dart';
import 'package:dsh_app/ui/agents/collaboration_member_page.dart';
import 'package:dsh_app/ui/common/side_insets.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/test_fonts.dart' show withTestFonts;

const _leadId = 'lead-send-line';
const _terminalId = 'pty-send-line-1';
const _key = (leadId: _leadId, terminalId: _terminalId);

Map<String, Object?> _terminalInfoJson(String id, {String state = 'running'}) => {
  'id': id,
  'shell': {'path': '/bin/bash', 'name': 'bash', 'args': ['-i']},
  'title': id,
  'cwd': '/repo/app',
  'cols': 80,
  'rows': 24,
  'state': state,
  'exitCode': null,
};

class _FakeAttach {
  _FakeAttach(this.id, {this.autoAck = true});

  final String id;
  bool autoAck;
  final down = StreamController<Object?>();
  final sent = <Map<String, Object?>>[];
  void Function(String)? onWrite;
  int _seq = 0;
  bool cancelled = false;

  List<String> get writes => [
    for (final frame in sent)
      if (frame['type'] == 'write') frame['data']! as String,
  ];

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

  void ack(int sequence, {String? refusal}) => down.add({
    'type': 'ack',
    'sequence': sequence,
    'refusal': ?refusal,
  });

  void state(Map<String, Object?> info, {bool writable = true}) =>
      down.add({'type': 'state', 'info': info, 'writable': writable});

  void receive(Object? value) {
    final command = (value! as Map).cast<String, Object?>();
    sent.add(command);
    if (command['type'] == 'write') onWrite?.call(command['data']! as String);
    if (autoAck) {
      scheduleMicrotask(() => down.add({'type': 'ack', 'sequence': command['sequence']}));
    }
  }
}

class _FakeTerminalBackend implements TerminalBackend {
  _FakeTerminalBackend(
    this.screens, {
    this.autoAck = true,
    this.env = const TerminalEnvironment(cwd: '/repo/app'),
  }) {
    for (final id in screens.keys) {
      host[id] = _terminalInfoJson(id);
    }
  }

  final Map<String, String> screens;
  final bool autoAck;
  final TerminalEnvironment env;
  final Map<String, Map<String, Object?>> host = {};
  final attaches = <_FakeAttach>[];
  final _reconnects = StreamController<void>.broadcast();

  @override
  bool supported = true;

  @override
  bool offOnHost = false;

  @override
  Stream<void> get reconnected => _reconnects.stream;

  @override
  Future<TerminalEnvironment> environment() async => env;

  @override
  Future<List<TerminalShell>> shells() async => const [
    TerminalShell(path: '/bin/bash', name: 'bash', args: ['-i']),
  ];

  @override
  Future<List<TerminalInfo>> list() async => [for (final t in host.values) TerminalInfo.fromJson(t)!];

  @override
  Future<TerminalInfo> create(String id, {required int cols, required int rows, String? shellPath}) async =>
      throw UnimplementedError();

  @override
  Future<void> rename(String id, String title) async {}

  @override
  Future<void> close(String id) async {}

  @override
  Stream<void> retain(String id) {
    final controller = StreamController<void>();
    scheduleMicrotask(() {
      if (!controller.isClosed) controller.add(null);
    });
    return controller.stream;
  }

  @override
  TerminalAttachment attach(String id, TerminalEnvironment environment) {
    final fake = _FakeAttach(id, autoAck: autoAck);
    attaches.add(fake);
    final attachment = TerminalAttachment.over(
      items: fake.down.stream,
      send: fake.receive,
      cancel: () async => fake.cancelled = true,
      environment: environment,
    );
    final info = host[id];
    if (info != null) {
      fake.snapshot(info, screen: screens[id] ?? '', writable: info['state'] == 'running');
    }
    return attachment;
  }
}

class _StubCollaborationBackend implements CollaborationBackend {
  _StubCollaborationBackend(this.task);

  final CollaborationTask task;

  @override
  Future<CollaborationBoard?> board(String leadId) async => CollaborationBoard(agents: const ['claude'], tasks: [task]);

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
  }) => throw UnimplementedError();

  @override
  Future<CollaborationTask> updateTask(
    String leadId,
    String taskId, {
    required String action,
    required String requestId,
  }) => throw UnimplementedError();

  @override
  Future<List<CollaborationItem>> transcript(String leadId, String taskId) async => const [];

  @override
  Future<String> sendLeadGoal(String leadId, String text, {String? requestId}) => throw UnimplementedError();
}

Future<void> _pumpMicrotasks([int count = 6]) async {
  for (var i = 0; i < count; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _FixedHostController extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
}

class _StubAgentBackend implements AgentConversationBackend {
  @override
  Future<List<AgentConversationAgent>?> catalog() async => const [
    AgentConversationAgent(id: 'claude', models: ['claude-sonnet-4-5'], model: 'claude-sonnet-4-5', chat: true, cli: true),
  ];

  @override
  Future<bool> supportsManagement() async => false;

  @override
  Future<AgentConversationPage> history(AgentHistoryQuery query) async =>
      const AgentConversationPage(conversations: []);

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
  }) => throw UnimplementedError();

  @override
  Future<String> renameNativeSession(String sessionId, String title) => throw UnimplementedError();

  @override
  Future<void> delete(String id, {required String requestId}) => throw UnimplementedError();

  @override
  Future<List<CollaborationItem>> transcript(String id) async => const [];
}

Widget _app(Widget home) => MaterialApp(
  theme: withTestFonts(buildLightTheme(accent: AppAccent.mist)),
  locale: AppLocale.zhCN,
  supportedLocales: AppLocale.supported,
  localizationsDelegates: L10n.localizationsDelegates,
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: true),
    child: MirroredSideInsets(child: child!),
  ),
  home: home,
);

void main() {
  final defaultDelay = TaskTerminalController.submitDelay;
  final defaultIngestPerChar = TaskTerminalController.submitIngestPerChar;
  final defaultMaxIngest = TaskTerminalController.maxSubmitIngestDelay;
  final defaultAckTimeout = TaskTerminalController.ackTimeout;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TaskTerminalController.submitDelay = defaultDelay;
    TaskTerminalController.submitIngestPerChar = defaultIngestPerChar;
    TaskTerminalController.maxSubmitIngestDelay = defaultMaxIngest;
    TaskTerminalController.ackTimeout = defaultAckTimeout;
  });

  tearDown(() {
    TaskTerminalController.submitDelay = defaultDelay;
    TaskTerminalController.submitIngestPerChar = defaultIngestPerChar;
    TaskTerminalController.maxSubmitIngestDelay = defaultMaxIngest;
    TaskTerminalController.ackTimeout = defaultAckTimeout;
  });

  group('TaskTerminalController.sendLine', () {
    test('separates bracketed paste from single Enter with Codex-safe spacing and preserves multiline/trailing spaces', () async {
      final backend = _FakeTerminalBackend(const {_terminalId: '\x1b[?2004hclaude> '});
      final container = ProviderContainer(
        overrides: [terminalBackendProvider.overrideWith((ref, sessionId) => backend)],
      );
      addTearDown(container.dispose);

      final sub = container.listen(taskTerminalProvider(_key), (_, _) {});
      addTearDown(sub.close);
      await _pumpMicrotasks();

      final attach = backend.attaches.single;
      final state = container.read(taskTerminalProvider(_key));
      expect(state.canType, isTrue);
      expect(state.terminal.bracketedPasteMode, isTrue);
      expect(TaskTerminalController.submitDelay.inMilliseconds, greaterThanOrEqualTo(150));

      const message = 'line one  \r\nline two   ';
      final future = container.read(taskTerminalProvider(_key).notifier).sendLine(message);

      // Paste goes out immediately, bounded by DEC 2004 markers, WITHOUT Enter.
      expect(attach.writes, ['\x1b[200~line one  \nline two   \x1b[201~']);
      expect(container.read(taskTerminalProvider(_key)).sending, isTrue);

      // Second concurrent call is deduplicated and writes nothing.
      final dup = await container.read(taskTerminalProvider(_key).notifier).sendLine('second tap');
      expect(dup, isFalse);
      expect(attach.writes, hasLength(1));

      // Before submitDelay elapses, Enter has still not been sent.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(attach.writes, hasLength(1));

      // After submitDelay, exactly one Enter is sent to the same PTY attachment.
      final ok = await future;
      expect(ok, isTrue);
      expect(attach.writes, ['\x1b[200~line one  \nline two   \x1b[201~', '\r']);
      expect(container.read(taskTerminalProvider(_key)).sending, isFalse);
      expect(backend.attaches, hasLength(1));
    });

    test('falls back to plain body + spaced single Enter when bracketed paste mode is off', () async {
      final backend = _FakeTerminalBackend(const {_terminalId: 'codex> '});
      final container = ProviderContainer(
        overrides: [terminalBackendProvider.overrideWith((ref, sessionId) => backend)],
      );
      addTearDown(container.dispose);

      final sub = container.listen(taskTerminalProvider(_key), (_, _) {});
      addTearDown(sub.close);
      await _pumpMicrotasks();

      final attach = backend.attaches.single;
      expect(container.read(taskTerminalProvider(_key)).terminal.bracketedPasteMode, isFalse);

      TaskTerminalController.submitDelay = const Duration(milliseconds: 40);
      final future = container.read(taskTerminalProvider(_key).notifier).sendLine('keep trailing  \nnext ');
      expect(attach.writes, ['keep trailing  \nnext ']);

      expect(await future, isTrue);
      expect(attach.writes, ['keep trailing  \nnext ', '\r']);
    });

    test('never submits Enter across a new attachment after reconnect during settle window', () async {
      final backend = _FakeTerminalBackend(const {_terminalId: '\x1b[?2004hclaude> '});
      final container = ProviderContainer(
        overrides: [terminalBackendProvider.overrideWith((ref, sessionId) => backend)],
      );
      addTearDown(container.dispose);

      final sub = container.listen(taskTerminalProvider(_key), (_, _) {});
      addTearDown(sub.close);
      await _pumpMicrotasks();

      final firstAttach = backend.attaches.single;
      TaskTerminalController.submitDelay = const Duration(milliseconds: 80);

      final sendFuture = container.read(taskTerminalProvider(_key).notifier).sendLine('do not cross attach');
      expect(firstAttach.writes, ['\x1b[200~do not cross attach\x1b[201~']);

      // Reconnect spawns a second attachment before submitDelay elapses.
      container.read(taskTerminalProvider(_key).notifier).reconnect();
      await _pumpMicrotasks();
      expect(backend.attaches, hasLength(2));
      final secondAttach = backend.attaches.last;
      expect(container.read(taskTerminalProvider(_key)).canType, isTrue);

      final ok = await sendFuture;
      expect(ok, isFalse);

      // Even after the original submitDelay elapses, neither attachment receives a late Enter.
      await Future<void>.delayed(const Duration(milliseconds: 110));
      expect(firstAttach.writes, ['\x1b[200~do not cross attach\x1b[201~']);
      expect(secondAttach.writes, isEmpty);
    });

    test('cancels Enter when control is lost (read-only lock or host refusal) before submit', () async {
      final backend = _FakeTerminalBackend(const {_terminalId: '\x1b[?2004hcodex> '});
      final container = ProviderContainer(
        overrides: [terminalBackendProvider.overrideWith((ref, sessionId) => backend)],
      );
      addTearDown(container.dispose);

      final sub = container.listen(taskTerminalProvider(_key), (_, _) {});
      addTearDown(sub.close);
      await _pumpMicrotasks();

      final attach = backend.attaches.single;
      TaskTerminalController.submitDelay = const Duration(milliseconds: 80);

      // 1. User enables read-only lock mid-flight.
      final lockedFuture = container.read(taskTerminalProvider(_key).notifier).sendLine('locked mid-flight');
      container.read(taskTerminalProvider(_key).notifier).setReadOnlyLocked(true);
      expect(await lockedFuture, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(attach.writes, ['\x1b[200~locked mid-flight\x1b[201~']);

      // 2. Host revokes write permission mid-flight.
      container.read(taskTerminalProvider(_key).notifier).setReadOnlyLocked(false);
      final revokedFuture = container.read(taskTerminalProvider(_key).notifier).sendLine('revoked mid-flight');
      attach.state(_terminalInfoJson(_terminalId, state: 'running'), writable: false);
      await _pumpMicrotasks();
      expect(await revokedFuture, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(attach.writes, ['\x1b[200~locked mid-flight\x1b[201~', '\x1b[200~revoked mid-flight\x1b[201~']);
    });

    test('measures ingest and settle from host ACK of the last paste chunk, not local write', () async {
      final backend = _FakeTerminalBackend(
        const {_terminalId: '\x1b[?2004hcodex> '},
        autoAck: false,
        env: const TerminalEnvironment(cwd: '/repo/app', maxInputBytes: 40),
      );
      final container = ProviderContainer(
        overrides: [terminalBackendProvider.overrideWith((ref, sessionId) => backend)],
      );
      addTearDown(container.dispose);

      final sub = container.listen(taskTerminalProvider(_key), (_, _) {});
      addTearDown(sub.close);
      await _pumpMicrotasks();

      final attach = backend.attaches.single;
      TaskTerminalController.submitDelay = const Duration(milliseconds: 60);
      TaskTerminalController.submitIngestPerChar = const Duration(milliseconds: 1);

      const prompt = 'What are the last two characters of the code I gave you earlier? Use no tools.';
      final sendFuture = container.read(taskTerminalProvider(_key).notifier).sendLine(prompt);

      // Multi-chunk paste is enqueued, but no Enter may go out while host ACKs are pending.
      expect(attach.writes.length, greaterThan(1));
      final chunkCount = attach.writes.length;
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(attach.writes, hasLength(chunkCount));

      // Ack all chunks except the final one: still must not start settle or send Enter.
      for (var seq = 1; seq < chunkCount; seq++) {
        attach.ack(seq);
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(attach.writes, hasLength(chunkCount));

      // Ack the final paste chunk: ingest + settle begins now.
      attach.ack(chunkCount);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(attach.writes, hasLength(chunkCount), reason: 'must wait post-ACK ingest+settle before Enter');

      // Once ingest + settle completes, Enter is sent once and waits for its own ACK.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(attach.writes, hasLength(chunkCount + 1));
      expect(attach.writes.last, '\r');

      attach.ack(chunkCount + 1);
      expect(await sendFuture, isTrue);
      expect(attach.writes.where((w) => w == '\r'), hasLength(1));
    });

    test('long Codex prompt budgets character-aware Windows ingest (>180ms) and honors verified draft echo', () async {
      const longPrompt =
          'What are the last two characters of the code I gave you earlier in this chat? '
          'Reply with just those two characters. Use no tools.';
      final expectedBracketedLen = '\x1b[200~$longPrompt\x1b[201~'.length;
      expect(
        TaskTerminalController.submitIngestBudget(expectedBracketedLen).inMilliseconds,
        greaterThan(350),
        reason: '131-char Codex prompt must exceed Windows 2.3ms/char ConPTY read time before settling',
      );
      expect(TaskTerminalController.submitIngestBudget(20000), TaskTerminalController.maxSubmitIngestDelay);

      final backend = _FakeTerminalBackend(const {_terminalId: '\x1b[?2004h› '});
      final container = ProviderContainer(
        overrides: [terminalBackendProvider.overrideWith((ref, sessionId) => backend)],
      );
      addTearDown(container.dispose);

      final sub = container.listen(taskTerminalProvider(_key), (_, _) {});
      addTearDown(sub.close);
      await _pumpMicrotasks();

      final attach = backend.attaches.single;
      TaskTerminalController.submitDelay = const Duration(milliseconds: 80);
      TaskTerminalController.submitIngestPerChar = const Duration(milliseconds: 4);

      final watch = Stopwatch()..start();
      final sendFuture = container.read(taskTerminalProvider(_key).notifier).sendLine(longPrompt);
      await _pumpMicrotasks();

      // Simulate Codex finishing ConPTY read and rendering the wrapped prompt with ANSI escapes.
      await Future<void>.delayed(const Duration(milliseconds: 40));
      attach.output(
        '\x1b[37mWhat are the last two characters of the code I gave you earlier in this chat?\r\n'
        '  Reply with just those two charac\r\n'
        '  ters. Use no \x1b[0mtools.',
      );

      // Still must wait full settle window AFTER echo (not fire immediately on echo).
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(attach.writes, hasLength(1));

      expect(await sendFuture, isTrue);
      watch.stop();
      expect(attach.writes, ['\x1b[200~$longPrompt\x1b[201~', '\r']);
      // Verified echo shortened the ~570ms fallback ingest budget while preserving the 80ms settle window.
      expect(watch.elapsedMilliseconds, lessThan(450));
      expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(100));
    });

    test('pre-existing screen text does not short-circuit ingest wait, and late echo extends settle once', () async {
      const prompt = 'Check that the recall suffix appears cleanly at the end.';
      final backend = _FakeTerminalBackend({_terminalId: '\x1b[?2004h› $prompt\r\n› '});
      final container = ProviderContainer(
        overrides: [terminalBackendProvider.overrideWith((ref, sessionId) => backend)],
      );
      addTearDown(container.dispose);

      final sub = container.listen(taskTerminalProvider(_key), (_, _) {});
      addTearDown(sub.close);
      await _pumpMicrotasks();

      final attach = backend.attaches.single;
      TaskTerminalController.submitDelay = const Duration(milliseconds: 60);
      TaskTerminalController.submitIngestPerChar = const Duration(milliseconds: 3);

      final watch = Stopwatch()..start();
      final sendFuture = container.read(taskTerminalProvider(_key).notifier).sendLine(prompt);
      await _pumpMicrotasks();
      // Even if spinner/output arrives immediately, probe was disabled because text was already on screen.
      attach.output('\x1b[2K⠋ working');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(attach.writes, hasLength(1));

      expect(await sendFuture, isTrue);
      watch.stop();
      expect(attach.writes, ['\x1b[200~$prompt\x1b[201~', '\r']);
      expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(200));

      // Fresh prompt whose echo arrives late during the settle window extends settle once
      // so Enter never lands inside Codex's post-render suppression window.
      const latePrompt = 'Fresh prompt rendered late after ingest estimate expires.';
      TaskTerminalController.submitDelay = const Duration(milliseconds: 90);
      TaskTerminalController.submitIngestPerChar = const Duration(milliseconds: 1);
      final lateWatch = Stopwatch()..start();
      final lateFuture = container.read(taskTerminalProvider(_key).notifier).sendLine(latePrompt);
      await _pumpMicrotasks();
      // Let ingest (~69ms) finish and enter settle, then echo 45ms into settle.
      await Future<void>.delayed(const Duration(milliseconds: 115));
      expect(attach.writes.last, '\x1b[200~$latePrompt\x1b[201~');
      attach.output(latePrompt);
      // 50ms after late echo (< 90ms settle), Enter must STILL be withheld.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(attach.writes.last, '\x1b[200~$latePrompt\x1b[201~');
      expect(await lateFuture, isTrue);
      lateWatch.stop();
      expect(attach.writes.last, '\r');
      expect(lateWatch.elapsedMilliseconds, greaterThanOrEqualTo(190));
    });

    test('aborts cleanly on ACK timeout or host refusal without infinite wait or multi-submit', () async {
      final backend = _FakeTerminalBackend(const {_terminalId: '\x1b[?2004hcodex> '}, autoAck: false);
      final container = ProviderContainer(
        overrides: [terminalBackendProvider.overrideWith((ref, sessionId) => backend)],
      );
      addTearDown(container.dispose);

      final sub = container.listen(taskTerminalProvider(_key), (_, _) {});
      addTearDown(sub.close);
      await _pumpMicrotasks();

      final attach = backend.attaches.single;
      TaskTerminalController.ackTimeout = const Duration(milliseconds: 60);
      TaskTerminalController.submitDelay = const Duration(milliseconds: 30);
      TaskTerminalController.submitIngestPerChar = Duration.zero;

      // 1. Stalled host never acks body -> times out finitely, clears sending, never writes Enter.
      final timedOut = await container.read(taskTerminalProvider(_key).notifier).sendLine('stalled body');
      expect(timedOut, isFalse);
      expect(container.read(taskTerminalProvider(_key)).sending, isFalse);
      expect(attach.writes, ['\x1b[200~stalled body\x1b[201~']);

      // Reconnect to a fresh attachment and test refusal on Enter ACK.
      container.read(taskTerminalProvider(_key).notifier).reconnect();
      await _pumpMicrotasks();
      final second = backend.attaches.last;
      TaskTerminalController.ackTimeout = const Duration(seconds: 2);

      final receivedEnter = Completer<void>();
      second.onWrite = (data) {
        if (data == '\r') receivedEnter.complete();
      };
      final refusedEnter = container.read(taskTerminalProvider(_key).notifier).sendLine('body ok enter refused');
      await _pumpMicrotasks();
      second.ack(1);
      await receivedEnter.future.timeout(const Duration(seconds: 2));
      expect(second.writes, ['\x1b[200~body ok enter refused\x1b[201~', '\r']);
      second.ack(2, refusal: 'read-only');
      expect(await refusedEnter, isFalse);
      expect(container.read(taskTerminalProvider(_key)).sending, isFalse);
      expect(second.writes.where((w) => w == '\r'), hasLength(1));
    });
  });

  group('Touch composer dedup and draft retention on local failure', () {
    testWidgets('AgentConversationView preserves multiline/trailing spaces, dedups taps, keeps draft on local failure', (
      tester,
    ) async {
      final terminal = _FakeTerminalBackend(const {_terminalId: '\x1b[?2004hclaude> '});
      final backend = _StubAgentBackend();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeHostProvider.overrideWith(_FixedHostController.new),
            operatingSystemProvider.overrideWithValue('android'),
            agentConversationBackendProvider.overrideWithValue(backend),
            terminalBackendProvider.overrideWith((ref, sessionId) => terminal),
          ],
          child: _app(
            Consumer(
              builder: (context, ref, _) {
                final tab = ref.watch(agentWorkbenchProvider).activeTab;
                if (tab == null) return const Scaffold(body: SizedBox.shrink());
                return AgentConversationView(tab: tab);
              },
            ),
          ),
        ),
      );
      final container = ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
      container.read(agentWorkbenchProvider.notifier).open(
        AgentConversation(
          id: 'conv-send-1',
          agent: 'claude',
          title: 'Claude Live',
          cwd: '/repo/app',
          status: 'running',
          updatedAt: DateTime.utc(2026, 11, 21, 9, 0),
          ownerSessionId: _leadId,
          terminalId: _terminalId,
          canResume: true,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final attach = terminal.attaches.single;

      // Rapid double-tap sends one paste and one Enter, preserving multiline + trailing spaces.
      const msg = 'first line  \nsecond line   ';
      await tester.enterText(find.byKey(AgentConversationView.composerKey), msg);
      await tester.pump();
      await tester.tap(find.byKey(AgentConversationView.sendButtonKey));
      await tester.tap(find.byKey(AgentConversationView.sendButtonKey));
      await tester.pump();

      expect(attach.writes, ['\x1b[200~$msg\x1b[201~']);
      expect(tester.widget<TextField>(find.byKey(AgentConversationView.composerKey)).controller?.text, msg);

      await tester.pump(TaskTerminalController.submitWaitFor(msg, bracketedPaste: true));
      await tester.pump();
      expect(attach.writes, ['\x1b[200~$msg\x1b[201~', '\r']);
      expect(tester.widget<TextField>(find.byKey(AgentConversationView.composerKey)).controller?.text, isEmpty);
      expect(container.read(agentWorkbenchProvider).activeTab?.draft, isEmpty);

      // User editing the composer while sendLine is awaiting ACK/settle protects the new draft.
      const originalMsg = 'submitted while typing next';
      const editedMsg = 'draft edited mid-flight';
      await tester.enterText(find.byKey(AgentConversationView.composerKey), originalMsg);
      await tester.pump();
      await tester.tap(find.byKey(AgentConversationView.sendButtonKey));
      await tester.pump();
      await tester.enterText(find.byKey(AgentConversationView.composerKey), editedMsg);
      await tester.pump();

      await tester.pump(TaskTerminalController.submitWaitFor(originalMsg, bracketedPaste: true));
      await tester.pump();
      expect(attach.writes, ['\x1b[200~$msg\x1b[201~', '\r', '\x1b[200~$originalMsg\x1b[201~', '\r']);
      expect(tester.widget<TextField>(find.byKey(AgentConversationView.composerKey)).controller?.text, editedMsg);
      expect(container.read(agentWorkbenchProvider).activeTab?.draft, editedMsg);

      // Local failure (control lost before submit): draft is preserved and no Enter is sent.
      const failMsg = 'keep my draft  ';
      await tester.enterText(find.byKey(AgentConversationView.composerKey), failMsg);
      await tester.pump();
      await tester.tap(find.byKey(AgentConversationView.sendButtonKey));
      await tester.pump();

      attach.state(_terminalInfoJson(_terminalId, state: 'running'), writable: false);
      await tester.pump(TaskTerminalController.submitWaitFor(failMsg, bracketedPaste: true));
      await tester.pump();

      expect(attach.writes, [
        '\x1b[200~$msg\x1b[201~',
        '\r',
        '\x1b[200~$originalMsg\x1b[201~',
        '\r',
        '\x1b[200~$failMsg\x1b[201~',
      ]);
      expect(tester.widget<TextField>(find.byKey(AgentConversationView.composerKey)).controller?.text, failMsg);
      expect(container.read(agentWorkbenchProvider).activeTab?.draft, failMsg);
    });

    testWidgets('CollaborationMemberPage preserves multiline/trailing spaces, dedups taps, keeps draft on local failure', (
      tester,
    ) async {
      const task = CollaborationTask(
        id: 'task-send-1',
        title: 'Claude member',
        description: 'Test sendLine',
        agent: 'claude',
        status: 'running',
        write: true,
        terminalId: _terminalId,
      );
      final collab = _StubCollaborationBackend(task);
      final terminal = _FakeTerminalBackend(const {_terminalId: '\x1b[?2004hclaude> '});

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            operatingSystemProvider.overrideWithValue('android'),
            collaborationBackendProvider.overrideWithValue(collab),
            terminalBackendProvider.overrideWith((ref, sessionId) => terminal),
          ],
          child: _app(const CollaborationMemberPage(leadId: _leadId, task: task)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final attach = terminal.attaches.single;

      const msg = '  keep spaces  \nline two  ';
      await tester.enterText(find.byKey(const ValueKey('collab-member-composer')), msg);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('collab-member-send')));
      await tester.tap(find.byKey(const ValueKey('collab-member-send')));
      await tester.pump();

      expect(attach.writes, ['\x1b[200~$msg\x1b[201~']);
      expect(tester.widget<TextField>(find.byKey(const ValueKey('collab-member-composer'))).controller?.text, msg);

      await tester.pump(TaskTerminalController.submitWaitFor(msg, bracketedPaste: true));
      await tester.pump();

      expect(attach.writes, ['\x1b[200~$msg\x1b[201~', '\r']);
      expect(tester.widget<TextField>(find.byKey(const ValueKey('collab-member-composer'))).controller?.text, isEmpty);

      // Reconnect mid-flight aborts Enter and keeps the draft intact.
      const keepDraft = 'draft survives reconnect ';
      await tester.enterText(find.byKey(const ValueKey('collab-member-composer')), keepDraft);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('collab-member-send')));
      await tester.pump();

      final container = ProviderScope.containerOf(tester.element(find.byType(CollaborationMemberPage)));
      container.read(taskTerminalProvider(_key).notifier).reconnect();
      await tester.pump(TaskTerminalController.submitWaitFor(keepDraft, bracketedPaste: true));
      await tester.pump();

      expect(terminal.attaches, hasLength(2));
      expect(terminal.attaches.first.writes, ['\x1b[200~$msg\x1b[201~', '\r', '\x1b[200~$keepDraft\x1b[201~']);
      expect(terminal.attaches.last.writes, isEmpty);
      expect(tester.widget<TextField>(find.byKey(const ValueKey('collab-member-composer'))).controller?.text, keepDraft);
    });
  });
}
