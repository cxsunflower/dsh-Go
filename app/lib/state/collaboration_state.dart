// Mixed-agent collaboration state: board lifecycle, task creation/updates,
// Lead goal decomposition, visibility-gated transcript polling, and shared PTY
// attachment reusing TerminalBackend / TerminalAttachment (leadId + terminalId).

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xterm/xterm.dart' show Terminal;

import 'connection_state.dart';
import 'terminal_state.dart';

/// Stable RFC 4122 v4 request identifier for idempotent collaboration calls,
/// reusing `dsh_client`'s own RPC/idempotency generator.
String newCollaborationRequestId() => uuidV4();

// ── Backend seam ─────────────────────────────────────────────────────────────

/// Collaboration operations on one connected Host. Tests swap in a fake via
/// [collaborationBackendProvider].
abstract class CollaborationBackend {
  /// Reads the Lead's collaboration board. Null means this Host does not expose
  /// the mixed collaboration route (legacy host).
  Future<CollaborationBoard?> board(String leadId);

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
  });

  Future<CollaborationTask> updateTask(
    String leadId,
    String taskId, {
    required String action,
    required String requestId,
  });

  Future<List<CollaborationItem>> transcript(String leadId, String taskId);

  /// Sends a high-level goal prompt to the DSH Lead so it decomposes work using
  /// the team's host collaboration tools.
  Future<String> sendLeadGoal(String leadId, String text, {String? requestId});
}

class ClientCollaborationBackend implements CollaborationBackend {
  ClientCollaborationBackend(this.client);

  final DshClient client;

  @override
  Future<CollaborationBoard?> board(String leadId) => client.collaborationBoard(leadId);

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
  }) => client.createCollaborationTask(
    leadId,
    requestId: requestId,
    title: title,
    description: description,
    agent: agent,
    blockedBy: blockedBy,
    write: write,
    sourceTaskId: sourceTaskId,
    language: language,
  );

  @override
  Future<CollaborationTask> updateTask(
    String leadId,
    String taskId, {
    required String action,
    required String requestId,
  }) => client.updateCollaborationTask(leadId, taskId, action: action, requestId: requestId);

  @override
  Future<List<CollaborationItem>> transcript(String leadId, String taskId) =>
      client.collaborationTranscript(leadId, taskId);

  @override
  Future<String> sendLeadGoal(String leadId, String text, {String? requestId}) =>
      client.prompt(leadId, text, requestId: requestId);
}

/// Null while there is no active host connection. Watching this refreshes the
/// collaboration board automatically on every host switch.
final collaborationBackendProvider = Provider.autoDispose<CollaborationBackend?>((ref) {
  final client = ref.watch(activeConnectionProvider.select((c) => c.value?.client));
  return client == null ? null : ClientCollaborationBackend(client);
});

// ── Board state ──────────────────────────────────────────────────────────────

/// Formats the goal prompt delivered to the DSH Lead session so it uses the
/// team's host collaboration tools to decompose and dispatch tasks.
String formatLeadGoalPrompt({
  required String goal,
  List<String> availableAgents = const [],
  List<String> preferredAgents = const [],
  String language = 'en',
}) {
  final trimmed = goal.trim();
  if (language.trim().toLowerCase() == 'zh') {
    final buffer = StringBuffer()
      ..writeln('请将以下协作目标拆解为子任务，并使用团队的主机协作工具进行派发。')
      ..writeln();
    if (preferredAgents.isNotEmpty) {
      buffer.writeln('优先使用的智能体：${preferredAgents.join(', ')}');
    } else if (availableAgents.isNotEmpty) {
      buffer.writeln('当前主机可用的智能体：${availableAgents.join(', ')}');
    }
    buffer
      ..writeln('请根据需要设置任务依赖（blockedBy）、写入权限（write），并在代码审查任务中引用上游工作树（sourceTaskId）。')
      ..writeln()
      ..write('目标：\n$trimmed');
    return buffer.toString();
  }
  final buffer = StringBuffer()
    ..writeln('Please decompose the following collaboration goal into tasks and dispatch them using the team\'s host collaboration tools.')
    ..writeln();
  if (preferredAgents.isNotEmpty) {
    buffer.writeln('Preferred agents: ${preferredAgents.join(', ')}');
  } else if (availableAgents.isNotEmpty) {
    buffer.writeln('Available agents on this host: ${availableAgents.join(', ')}');
  }
  buffer
    ..writeln('Set task dependencies (blockedBy), write permissions, and upstream worktree references (sourceTaskId) for reviews where appropriate.')
    ..writeln()
    ..write('Goal:\n$trimmed');
  return buffer.toString();
}

/// Live mixed-agent board for one Lead session. Refreshes on build (active
/// screen / host switch), explicit [refresh], and every task mutation.
class CollaborationBoardController extends Notifier<AsyncValue<CollaborationBoard?>> {
  CollaborationBoardController(this.leadId);

  final String leadId;
  int _buildEpoch = 0;
  int _ticket = 0;
  CollaborationBackend? _activeBackend;

  @override
  AsyncValue<CollaborationBoard?> build() {
    final backend = ref.watch(collaborationBackendProvider);
    final buildEpoch = ++_buildEpoch;
    final ticket = ++_ticket;
    _activeBackend = backend;
    ref.onDispose(() {
      if (buildEpoch == _buildEpoch) _buildEpoch++;
      if (identical(_activeBackend, backend)) _activeBackend = null;
    });
    if (backend == null) return const AsyncData(null);
    scheduleMicrotask(() => _load(backend, buildEpoch, ticket, retainOnError: false));
    return const AsyncLoading();
  }

  bool _sameHost(Ref r, int buildEpoch, CollaborationBackend backend) =>
      r.mounted && buildEpoch == _buildEpoch && identical(_activeBackend, backend);

  Future<void> _load(
    CollaborationBackend backend,
    int buildEpoch,
    int ticket, {
    required bool retainOnError,
  }) async {
    final r = ref;
    try {
      final board = await backend.board(leadId);
      if (!_sameHost(r, buildEpoch, backend) || ticket != _ticket) return;
      state = AsyncData(board);
    } catch (error, stack) {
      if (!_sameHost(r, buildEpoch, backend) || ticket != _ticket) return;
      if (!retainOnError || !state.hasValue) {
        state = AsyncError(error, stack);
      }
    }
  }

  /// Refreshes the board from the currently active host without wiping visible
  /// data while reloading (unless the previous attempt failed).
  Future<void> refresh() async {
    final backend = _activeBackend;
    final buildEpoch = _buildEpoch;
    if (backend == null) {
      if (ref.mounted) state = const AsyncData(null);
      return;
    }
    final ticket = ++_ticket;
    final hadValue = state.hasValue;
    if (!hadValue) state = const AsyncLoading();
    await _load(backend, buildEpoch, ticket, retainOnError: hadValue);
  }

  /// Creates a task and refreshes the board (guarded against host switches and
  /// disposal).
  Future<CollaborationTask> createTask({
    required String requestId,
    required String title,
    required String description,
    required String agent,
    List<String> blockedBy = const [],
    bool write = false,
    String? sourceTaskId,
    String? language,
  }) async {
    final r = ref;
    final backend = _activeBackend;
    final buildEpoch = _buildEpoch;
    if (backend == null) throw const DshRemoteException('unavailable', 'Not connected to host');
    final created = await backend.createTask(
      leadId,
      requestId: requestId,
      title: title,
      description: description,
      agent: agent,
      blockedBy: blockedBy,
      write: write,
      sourceTaskId: sourceTaskId,
      language: language,
    );
    if (_sameHost(r, buildEpoch, backend)) {
      _upsertLocal(created);
      unawaited(refresh());
    }
    return created;
  }

  /// Marks [taskId] completed (`action: 'complete'`) and refreshes the board.
  Future<CollaborationTask> completeTask(String taskId, {String? requestId}) =>
      _updateTask(taskId, action: 'complete', requestId: requestId ?? newCollaborationRequestId());

  /// Cancels [taskId] (`action: 'cancel'`) and refreshes the board.
  Future<CollaborationTask> cancelTask(String taskId, {String? requestId}) =>
      _updateTask(taskId, action: 'cancel', requestId: requestId ?? newCollaborationRequestId());

  Future<CollaborationTask> _updateTask(String taskId, {required String action, required String requestId}) async {
    final r = ref;
    final backend = _activeBackend;
    final buildEpoch = _buildEpoch;
    if (backend == null) throw const DshRemoteException('unavailable', 'Not connected to host');
    final updated = await backend.updateTask(leadId, taskId, action: action, requestId: requestId);
    if (_sameHost(r, buildEpoch, backend)) {
      _upsertLocal(updated);
      unawaited(refresh());
    }
    return updated;
  }

  /// Sends a high-level goal prompt to the DSH Lead so it decomposes tasks.
  Future<String> sendLeadGoal(
    String goal, {
    List<String> preferredAgents = const [],
    String? requestId,
    String language = 'en',
  }) async {
    final r = ref;
    final backend = _activeBackend;
    final buildEpoch = _buildEpoch;
    if (backend == null) throw const DshRemoteException('unavailable', 'Not connected to host');
    final prompt = formatLeadGoalPrompt(
      goal: goal,
      availableAgents: state.value?.agents ?? const [],
      preferredAgents: preferredAgents,
      language: language,
    );
    final id = await backend.sendLeadGoal(leadId, prompt, requestId: requestId ?? newCollaborationRequestId());
    if (_sameHost(r, buildEpoch, backend)) {
      unawaited(refresh());
    }
    return id;
  }

  void _upsertLocal(CollaborationTask task) {
    final current = state.value;
    if (current == null || !ref.mounted) return;
    final tasks = [...current.tasks];
    final index = tasks.indexWhere((t) => t.id == task.id);
    if (index >= 0) {
      tasks[index] = task;
    } else {
      tasks.add(task);
    }
    state = AsyncData(CollaborationBoard(agents: current.agents, tasks: tasks, themes: current.themes));
  }
}

final collaborationBoardProvider = NotifierProvider.autoDispose
    .family<CollaborationBoardController, AsyncValue<CollaborationBoard?>, String>(CollaborationBoardController.new);

// ── Transcript polling (strictly visibility-gated) ───────────────────────────

typedef CollaborationTaskKey = ({String leadId, String taskId});

/// Reads and polls one task's provider transcript **only while visible**.
/// Switching to the Raw Terminal view or backgrounding pauses polling; leaving
/// the page disposes the timer completely.
class CollaborationTranscriptController extends Notifier<AsyncValue<List<CollaborationItem>>> {
  CollaborationTranscriptController(this.key);

  final CollaborationTaskKey key;

  @visibleForTesting
  static Duration pollInterval = const Duration(seconds: 2);

  Timer? _timer;
  bool _visible = true;
  int? _inFlightToken;
  int _requestSeq = 0;
  int _appliedSeq = 0;
  int _epoch = 0;
  CollaborationBackend? _activeBackend;

  @override
  AsyncValue<List<CollaborationItem>> build() {
    final backend = ref.watch(collaborationBackendProvider);
    final epoch = ++_epoch;
    _activeBackend = backend;
    _stopTimer();
    _inFlightToken = null;
    _appliedSeq = _requestSeq;
    ref.onDispose(() {
      if (epoch == _epoch) {
        _epoch++;
        _inFlightToken = null;
      }
      if (identical(_activeBackend, backend)) _activeBackend = null;
      _stopTimer();
    });
    if (backend == null) return const AsyncData([]);
    if (_visible) {
      scheduleMicrotask(() => _poll(backend, epoch, initial: true));
      _startTimer(backend, epoch);
    }
    return const AsyncLoading();
  }

  /// Visibility gate: the transcript page calls `setVisible(false)` whenever
  /// the Raw Terminal view is shown or the app is backgrounded.
  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    if (!ref.mounted) return;
    final backend = _activeBackend;
    if (visible && backend != null) {
      final epoch = _epoch;
      unawaited(_poll(backend, epoch, initial: !state.hasValue));
      _startTimer(backend, epoch);
    } else {
      _stopTimer();
    }
  }

  Future<void> refresh() async {
    final backend = _activeBackend;
    if (backend == null) return;
    await _poll(backend, _epoch, initial: !state.hasValue);
  }

  void _startTimer(CollaborationBackend backend, int epoch) {
    _stopTimer();
    if (!_visible || pollInterval <= Duration.zero) return;
    _timer = Timer.periodic(pollInterval, (_) => unawaited(_poll(backend, epoch, initial: false)));
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _poll(CollaborationBackend backend, int epoch, {required bool initial}) async {
    final r = ref;
    if (!_visible || _inFlightToken != null || epoch != _epoch || !r.mounted || !identical(_activeBackend, backend)) {
      return;
    }
    final token = ++_requestSeq;
    _inFlightToken = token;
    try {
      final items = await backend.transcript(key.leadId, key.taskId);
      if (!r.mounted || epoch != _epoch || !identical(_activeBackend, backend) || token <= _appliedSeq) {
        return;
      }
      _appliedSeq = token;
      state = AsyncData(items);
    } catch (error, stack) {
      if (!r.mounted || epoch != _epoch || !identical(_activeBackend, backend) || token <= _appliedSeq) {
        return;
      }
      if (initial || !state.hasValue) {
        _appliedSeq = token;
        state = AsyncError(error, stack);
      }
    } finally {
      if (_inFlightToken == token) _inFlightToken = null;
    }
  }
}

final collaborationTranscriptProvider = NotifierProvider.autoDispose
    .family<CollaborationTranscriptController, AsyncValue<List<CollaborationItem>>, CollaborationTaskKey>(
      CollaborationTranscriptController.new,
    );

// ── Shared task terminal attachment (leadId + terminalId) ────────────────────

typedef TaskTerminalKey = ({String leadId, String terminalId});

@immutable
class TaskTerminalState {
  const TaskTerminalState({
    required this.terminal,
    this.phase = TerminalPhase.connecting,
    this.writable = false,
    this.readOnlyLocked = false,
    this.sending = false,
    this.supported = true,
    this.offline = false,
    this.info,
    this.message,
  });

  final Terminal terminal;
  final TerminalPhase phase;

  /// True when the Host granted input control to this attachment.
  final bool writable;

  /// Local user lock to inspect output without sending keystrokes.
  final bool readOnlyLocked;

  /// True while a touch-composer `sendLine` is waiting between paste and Enter.
  final bool sending;
  final bool supported;
  final bool offline;
  final TerminalInfo? info;
  final String? message;

  /// Live attachment with Host write permission and not locally locked.
  bool get canType => phase == TerminalPhase.live && writable && !readOnlyLocked;

  /// Live attachment where another client holds input control.
  bool get takenByOther => phase == TerminalPhase.live && !writable;

  bool get canReloadView => supported && !offline && !sending &&
      ((phase == TerminalPhase.live && writable) || phase == TerminalPhase.disconnected || phase == TerminalPhase.failed);

  int? get exitCode => info?.exitCode;

  TaskTerminalState copyWith({
    Terminal? terminal,
    TerminalPhase? phase,
    bool? writable,
    bool? readOnlyLocked,
    bool? sending,
    bool? supported,
    bool? offline,
    TerminalInfo? info,
    String? message,
    bool clearMessage = false,
  }) => TaskTerminalState(
    terminal: terminal ?? this.terminal,
    phase: phase ?? this.phase,
    writable: writable ?? this.writable,
    readOnlyLocked: readOnlyLocked ?? this.readOnlyLocked,
    sending: sending ?? this.sending,
    supported: supported ?? this.supported,
    offline: offline ?? this.offline,
    info: info ?? this.info,
    message: clearMessage ? null : message ?? this.message,
  );
}

/// Attaches to an external task's existing shared terminal (`leadId`,
/// `terminalId`) using [terminalBackendProvider] and [TerminalAttachment].
///
/// Never calls `create` or `close` — only `retain` + `attach` — so switching
/// between the touch transcript and raw terminal never loses the PTY or spawns
/// a second agent.
class TaskTerminalController extends Notifier<TaskTerminalState> {
  TaskTerminalController(this.key);

  final TaskTerminalKey key;

  TerminalBackend? _backend;
  TerminalEnvironment _environment = TerminalEnvironment.defaults;
  TerminalAttachment? _attachment;
  StreamSubscription<TerminalFrame>? _frames;
  StreamSubscription<void>? _retain;
  StreamSubscription<void>? _reconnects;
  Timer? _resizeTimer;
  Timer? _submitTimer;
  Completer<void>? _submitWait;
  _SubmitEchoTracker? _submitEcho;
  bool _retained = false;
  void Function()? _onRetained;
  int _epoch = 0;
  int _generation = 0;
  int _submitToken = 0;
  int? _activeSubmitToken;

  @override
  TaskTerminalState build() {
    final backend = ref.watch(terminalBackendProvider(key.leadId));
    final epoch = ++_epoch;
    _backend = backend;
    ref.onDispose(() => _teardown(epoch));
    if (backend == null) {
      return TaskTerminalState(terminal: _emulator(null, null), phase: TerminalPhase.disconnected, offline: true);
    }
    if (!backend.supported) {
      return TaskTerminalState(terminal: _emulator(null, null), phase: TerminalPhase.disconnected, supported: false);
    }
    _reconnects = backend.reconnected.listen((_) => reconnectIfNeeded());
    if (backend.offOnHost) {
      return TaskTerminalState(
        terminal: _emulator(null, null),
        phase: TerminalPhase.disconnected,
        message: TerminalCopy.disabledOnHost,
      );
    }
    scheduleMicrotask(() => _bootstrap(epoch));
    return TaskTerminalState(terminal: _emulator(null, null), phase: TerminalPhase.connecting);
  }

  void _teardown(int epoch) {
    if (epoch == _epoch) _epoch++;
    _generation++;
    _resizeTimer?.cancel();
    _resizeTimer = null;
    unawaited(_reconnects?.cancel());
    _reconnects = null;
    _detach();
    unawaited(_retain?.cancel());
    _retain = null;
    _retained = false;
    _onRetained = null;
  }

  void _cancelPendingSubmit() {
    _submitToken++;
    _activeSubmitToken = null;
    _submitEcho = null;
    _submitTimer?.cancel();
    _submitTimer = null;
    final wait = _submitWait;
    _submitWait = null;
    if (wait != null && !wait.isCompleted) wait.complete();
  }

  void _detach() {
    _cancelPendingSubmit();
    unawaited(_frames?.cancel());
    _frames = null;
    final old = _attachment;
    _attachment = null;
    if (old != null) unawaited(old.close());
  }

  bool _stale(int epoch) => epoch != _epoch || !ref.mounted;

  Future<void> _bootstrap(int epoch) async {
    final backend = _backend;
    if (backend == null || _stale(epoch)) return;
    try {
      _environment = await backend.environment();
    } on Object {
      _environment = TerminalEnvironment.defaults;
    }
    if (_stale(epoch)) return;
    _connect();
  }

  void _hold() {
    final backend = _backend;
    if (backend == null || _retain != null) return;
    _retained = false;
    final token = _generation;
    _retain = backend
        .retain(key.terminalId)
        .listen(
          (_) {
            if (_retained) return;
            _retained = true;
            final pending = _onRetained;
            _onRetained = null;
            pending?.call();
          },
          onError: (Object error) {
            _retained = false;
            _retain = null;
            _onRetained = null;
            _onError(token, error);
          },
          onDone: () {
            _retained = false;
            _retain = null;
          },
        );
  }

  void _connect() {
    final backend = _backend;
    if (backend == null || !ref.mounted) return;
    _detach();
    final token = ++_generation;
    state = state.copyWith(phase: TerminalPhase.connecting, writable: false, sending: false, clearMessage: true);

    void attach() {
      if (token != _generation || !ref.mounted) return;
      final attachment = backend.attach(key.terminalId, _environment);
      _attachment = attachment;
      _frames = attachment.frames.listen(
        (frame) => _onFrame(token, frame),
        onError: (Object error) => _onError(token, error),
        onDone: () => _onDone(token),
      );
    }

    if (_retained && _retain != null) {
      attach();
      return;
    }
    _onRetained = attach;
    _hold();
  }

  /// Re-attaches after a drop, or takes input control back from another client.
  void reconnect() {
    if (_backend == null || !ref.mounted) return;
    _connect();
  }

  void reconnectIfNeeded() {
    if (!ref.mounted) return;
    if (state.phase == TerminalPhase.disconnected) _connect();
  }

  /// Toggles local read-only lock (keeps the PTY attached and streaming).
  void setReadOnlyLocked(bool locked) {
    if (!ref.mounted || state.readOnlyLocked == locked) return;
    if (locked) _cancelPendingSubmit();
    state = state.copyWith(readOnlyLocked: locked, sending: locked ? false : state.sending);
  }

  /// Sends raw bytes / keystrokes directly to the shared PTY.
  bool sendRaw(String data) {
    if (state.readOnlyLocked || !state.writable) return false;
    return _attachment?.write(data) ?? false;
  }

  /// Post-paste settle window after the host acknowledges and finishes
  /// ingesting/rendering the pasted body before sending Enter (`\r`).
  /// Covers Codex's Windows PasteBurst idle flush (~60ms) + Enter-suppression
  /// window (120ms) with margin for Windows timer ticks and frame scheduling.
  @visibleForTesting
  static Duration submitDelay = const Duration(milliseconds: 250);

  /// Conservative per-character ingest budget for Windows ConPTY console input
  /// (`ReadConsoleInputW`, measured ~2.3 ms/char in Codex, budgeted 3 ms/char).
  @visibleForTesting
  static Duration submitIngestPerChar = const Duration(milliseconds: 3);

  /// Upper bound on character-based ingest waiting so huge pastes stay finite.
  @visibleForTesting
  static Duration maxSubmitIngestDelay = const Duration(seconds: 10);

  /// Upper bound waiting for a host `TerminalAck` frame so a stalled link never
  /// hangs `sendLine` indefinitely.
  @visibleForTesting
  static Duration ackTimeout = const Duration(seconds: 10);

  static final _whitespacePattern = RegExp(r'\s+');
  static const _minTailProbeRunes = 10;
  static const _maxTailProbeRunes = 24;

  static String _stripBracketedPasteMarkers(String text) =>
      text.replaceAll('\x1b[201~', '').replaceAll('\x1b[200~', '');

  static String _compactWhitespace(String text) => text.replaceAll(_whitespacePattern, '');

  static String? _tailProbe(String text) {
    final runes = _compactWhitespace(text).runes.toList(growable: false);
    if (runes.length < _minTailProbeRunes) return null;
    final start = runes.length > _maxTailProbeRunes ? runes.length - _maxTailProbeRunes : 0;
    return String.fromCharCodes(runes.sublist(start));
  }

  static String _recentScreenCompact(Terminal terminal) {
    final lines = terminal.buffer.lines;
    final total = lines.length;
    final window = terminal.viewHeight > 40 ? terminal.viewHeight : 40;
    final start = total > window ? total - window : 0;
    final buffer = StringBuffer();
    for (var i = start; i < total; i++) {
      buffer.write(lines[i].toString());
    }
    return _compactWhitespace(buffer.toString());
  }

  /// Character-aware ingest budget for [payloadLength] UTF-16 code units sent
  /// to the PTY, bounded by [maxSubmitIngestDelay].
  @visibleForTesting
  static Duration submitIngestBudget(int payloadLength) {
    if (payloadLength <= 0 || submitDelay <= Duration.zero || submitIngestPerChar <= Duration.zero) {
      return Duration.zero;
    }
    final estimated = Duration(microseconds: payloadLength * submitIngestPerChar.inMicroseconds);
    return estimated > maxSubmitIngestDelay ? maxSubmitIngestDelay : estimated;
  }

  /// Total fallback post-ACK wait (ingest budget + settle window) for [text]
  /// when no terminal echo shortens the ingest phase.
  @visibleForTesting
  static Duration submitWaitFor(String text, {bool bracketedPaste = false}) {
    final normalized = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final payload = bracketedPaste
        ? '\x1b[200~${_stripBracketedPasteMarkers(normalized)}\x1b[201~'
        : normalized;
    return submitIngestBudget(payload.length) + submitDelay;
  }

  /// Sends text from a provider touch composer to the shared PTY while
  /// preserving multiline content and trailing spaces: writes the body (using
  /// bracketed paste when the terminal enabled DEC mode 2004), waits for host
  /// acknowledgement of the final body chunk, waits for observed draft render
  /// or bounded character-aware ingest plus the post-paste settle window,
  /// verifies the exact same live writable attachment still holds control, then
  /// sends a single acknowledged Enter (`\r`).
  Future<bool> sendLine(String text) async {
    if (_activeSubmitToken != null || text.trim().isEmpty || !ref.mounted || !state.canType) {
      return false;
    }
    final attachment = _attachment;
    if (attachment == null || !attachment.writable) return false;

    final epoch = _epoch;
    final generation = _generation;
    final terminal = state.terminal;
    final submitToken = ++_submitToken;
    _activeSubmitToken = submitToken;
    state = state.copyWith(sending: true);

    bool sameLiveControl() =>
        ref.mounted &&
        epoch == _epoch &&
        generation == _generation &&
        submitToken == _submitToken &&
        identical(_attachment, attachment) &&
        identical(state.terminal, terminal) &&
        state.canType &&
        attachment.writable;

    Future<bool> awaitAck(Future<bool> ackFuture) async {
      final done = Completer<bool>();
      final wait = Completer<void>();
      _submitWait = wait;
      Timer? timer;
      void finish(bool value) {
        timer?.cancel();
        timer = null;
        if (identical(_submitWait, wait)) {
          _submitTimer = null;
          _submitWait = null;
        }
        if (!wait.isCompleted) wait.complete();
        if (!done.isCompleted) done.complete(value);
      }

      if (ackTimeout > Duration.zero) {
        timer = Timer(ackTimeout, () => finish(false));
        _submitTimer = timer;
      }
      unawaited(wait.future.then((_) => finish(false)));
      unawaited(ackFuture.then(finish, onError: (_, _) => finish(false)));
      return done.future;
    }

    try {
      final normalized = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
      final payload = terminal.bracketedPasteMode
          ? '\x1b[200~${_stripBracketedPasteMarkers(normalized)}\x1b[201~'
          : normalized;

      final probe = _tailProbe(normalized);
      final echoProbe = probe != null && !_recentScreenCompact(terminal).contains(probe) ? probe : null;
      final echo = echoProbe == null ? null : _SubmitEchoTracker(echoProbe);
      _submitEcho = echo;

      final bodyAcked = await awaitAck(attachment.writeAcknowledged(payload));
      if (!bodyAcked || !sameLiveControl()) return false;

      final ingest = submitIngestBudget(payload.length);
      if (ingest > Duration.zero && !(echo?.matched ?? false)) {
        final wait = Completer<void>();
        _submitWait = wait;
        void wakeIngest() {
          if (identical(_submitWait, wait)) {
            _submitTimer?.cancel();
            _submitTimer = null;
            _submitWait = null;
          }
          if (!wait.isCompleted) wait.complete();
        }

        echo?.onMatched = wakeIngest;
        _submitTimer = Timer(ingest, wakeIngest);
        await wait.future;
        echo?.onMatched = null;
      }
      if (!sameLiveControl()) return false;

      final settle = submitDelay;
      if (settle > Duration.zero) {
        var settled = false;
        while (!settled) {
          settled = true;
          final wait = Completer<void>();
          _submitWait = wait;
          var restartForLateEcho = false;
          void finishSettle() {
            if (identical(_submitWait, wait)) {
              _submitTimer?.cancel();
              _submitTimer = null;
              _submitWait = null;
            }
            if (!wait.isCompleted) wait.complete();
          }

          if (echo != null && !echo.matched) {
            echo.onMatched = () {
              restartForLateEcho = true;
              finishSettle();
            };
          }
          _submitTimer = Timer(settle, finishSettle);
          await wait.future;
          echo?.onMatched = null;
          if (!sameLiveControl()) return false;
          if (restartForLateEcho) settled = false;
        }
      }

      if (!sameLiveControl()) return false;
      _submitEcho = null;

      final enterAcked = await awaitAck(attachment.writeAcknowledged('\r'));
      return enterAcked && sameLiveControl();
    } finally {
      if (_activeSubmitToken == submitToken) {
        _activeSubmitToken = null;
        _submitEcho = null;
        _submitTimer?.cancel();
        _submitTimer = null;
        final wait = _submitWait;
        _submitWait = null;
        if (wait != null && !wait.isCompleted) wait.complete();
        if (ref.mounted && state.sending) {
          state = state.copyWith(sending: false);
        }
      }
    }
  }

  /// Debounce window before sending PTY resize frames.
  @visibleForTesting
  static Duration resizeSettle = const Duration(milliseconds: 150);

  void resize(int cols, int rows) {
    _resizeTimer?.cancel();
    if (resizeSettle == Duration.zero) {
      _attachment?.resize(cols, rows);
      return;
    }
    _resizeTimer = Timer(resizeSettle, () {
      _resizeTimer = null;
      _attachment?.resize(cols, rows);
    });
  }

  Terminal _emulator(TerminalInfo? info, String? screen) {
    final scrollback = _environment.scrollback;
    final terminal = Terminal(maxLines: (scrollback < 200 ? 200 : scrollback) + 200);
    if (info != null) terminal.resize(info.cols, info.rows);
    if (screen != null && screen.isNotEmpty) terminal.write(screen);
    terminal.onOutput = (data) => sendRaw(data);
    terminal.onResize = (cols, rows, _, _) => resize(cols, rows);
    return terminal;
  }

  void _onFrame(int token, TerminalFrame frame) {
    if (token != _generation || !ref.mounted) return;
    final writable = _attachment?.writable ?? false;
    switch (frame) {
      case TerminalSnapshot(:final info, :final screen):
        _cancelPendingSubmit();
        state = state.copyWith(
          terminal: _emulator(info, screen),
          info: info,
          phase: info.running ? TerminalPhase.live : TerminalPhase.ended,
          writable: writable,
          sending: false,
          clearMessage: true,
        );
      case TerminalOutput(:final data):
        state.terminal.write(data);
        _submitEcho?.check(state.terminal);
      case TerminalStatus(:final info):
        final nextPhase = info.running ? TerminalPhase.live : TerminalPhase.ended;
        final lostControl = !writable || nextPhase != TerminalPhase.live;
        if (lostControl) _cancelPendingSubmit();
        state = state.copyWith(
          info: info,
          phase: nextPhase,
          writable: writable,
          sending: lostControl ? false : state.sending,
        );
      case TerminalAck(:final refusal):
        if (refusal != null) {
          _cancelPendingSubmit();
          state = state.copyWith(writable: false, sending: false);
        }
    }
  }

  void _onError(int token, Object error) {
    if (token != _generation || !ref.mounted) return;
    _detach();
    final missing = error is DshRemoteException && error.code == 'terminal/unavailable';
    final off = TerminalCopy.isDisabledOnHost(error) ? TerminalCopy.disabledOnHost : null;
    if (missing) {
      state = state.copyWith(phase: TerminalPhase.missing, writable: false, sending: false);
    } else if (state.info != null && !state.info!.running) {
      state = state.copyWith(phase: TerminalPhase.ended, writable: false, sending: false);
    } else {
      state = state.copyWith(
        phase: TerminalPhase.disconnected,
        writable: false,
        sending: false,
        message: off,
        clearMessage: off == null,
      );
    }
  }

  void _onDone(int token) {
    if (token != _generation || !ref.mounted) return;
    _detach();
    state = state.copyWith(phase: TerminalPhase.ended, writable: false, sending: false);
  }
}

final taskTerminalProvider = NotifierProvider.autoDispose.family<TaskTerminalController, TaskTerminalState, TaskTerminalKey>(
  TaskTerminalController.new,
);

class _SubmitEchoTracker {
  _SubmitEchoTracker(this.probe);

  final String probe;
  bool matched = false;
  void Function()? onMatched;

  void check(Terminal terminal) {
    if (matched) return;
    if (!TaskTerminalController._recentScreenCompact(terminal).contains(probe)) return;
    matched = true;
    final callback = onMatched;
    onMatched = null;
    callback?.call();
  }
}
