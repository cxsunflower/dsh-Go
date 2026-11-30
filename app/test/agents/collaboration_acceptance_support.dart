// Shared fakes and widget-test harness for multi-agent collaboration acceptance
// tests. Exercises real Flutter widgets, Riverpod state controllers, and real
// TerminalAttachment pipes with in-memory CollaborationBackend and
// FakeTerminalBackend overrides.

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/balance_state.dart';
import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/plugins_state.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/state/terminal_state.dart';
import 'package:dsh_app/ui/common/side_insets.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart' show FixedSession, fakeConnection, testCatalog;
import '../shell/golden_harness.dart' show FakeConnection, loadGoldenFonts, usePhoneSurface;
import '../support/test_fonts.dart' show withTestFonts;
import '../terminal/support.dart' show FakeTerminalBackend, infoJson;
import 'support.dart' show FakeInstalled, agentsOverrides, parentId, sampleAgentSessions;

export '../terminal/support.dart' show FakeAttach, FakeTerminalBackend, infoJson;
export 'support.dart' show FakeInstalled, parentId, sampleAgentSessions, sampleMessages, sampleTeam, teamBundleOff;

@immutable
class RecordedCreateTask {
  const RecordedCreateTask({
    required this.leadId,
    required this.requestId,
    required this.title,
    required this.description,
    required this.agent,
    required this.blockedBy,
    required this.write,
    required this.sourceTaskId,
    this.language,
  });

  final String leadId;
  final String requestId;
  final String title;
  final String description;
  final String agent;
  final List<String> blockedBy;
  final bool write;
  final String? sourceTaskId;
  final String? language;
}

@immutable
class RecordedUpdateTask {
  const RecordedUpdateTask({
    required this.leadId,
    required this.taskId,
    required this.action,
    required this.requestId,
  });

  final String leadId;
  final String taskId;
  final String action;
  final String requestId;
}

@immutable
class RecordedLeadGoal {
  const RecordedLeadGoal({required this.leadId, required this.text, required this.requestId});

  final String leadId;
  final String text;
  final String? requestId;
}

/// Scriptable in-memory [CollaborationBackend] that records every board read,
/// task creation/update, transcript poll, and Lead goal dispatch with exact
/// arguments.
class FakeCollaborationBackend implements CollaborationBackend {
  FakeCollaborationBackend({
    CollaborationBoard? board,
    Map<String, List<CollaborationItem>>? transcripts,
    this.boardError,
    this.createError,
    this.updateError,
    this.transcriptError,
    this.goalError,
    this.onCreateTask,
  }) : currentBoard = board,
       transcripts = {
         if (transcripts != null)
           for (final entry in transcripts.entries) entry.key: [...entry.value],
       };

  CollaborationBoard? currentBoard;
  final Map<String, List<CollaborationItem>> transcripts;
  Object? boardError;
  Object? createError;
  Object? updateError;
  Object? transcriptError;
  Object? goalError;
  CollaborationTask Function(RecordedCreateTask call, int sequence)? onCreateTask;

  final boardCalls = <String>[];
  final createdTasks = <RecordedCreateTask>[];
  final updatedTasks = <RecordedUpdateTask>[];
  final transcriptCalls = <({String leadId, String taskId})>[];
  final sentLeadGoals = <RecordedLeadGoal>[];
  int _nextTaskSeq = 1;
  int _nextGoalSeq = 1;

  void setBoard(CollaborationBoard? next) => currentBoard = next;

  @override
  Future<CollaborationBoard?> board(String leadId) async {
    boardCalls.add(leadId);
    if (boardError case final error?) throw error;
    final current = currentBoard;
    if (current == null) return null;
    return CollaborationBoard(
      agents: [...current.agents],
      tasks: [...current.tasks],
      themes: {...current.themes},
    );
  }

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
  }) async {
    final recorded = RecordedCreateTask(
      leadId: leadId,
      requestId: requestId,
      title: title,
      description: description,
      agent: agent,
      blockedBy: List<String>.unmodifiable(blockedBy),
      write: write,
      sourceTaskId: sourceTaskId,
      language: language,
    );
    createdTasks.add(recorded);
    if (createError case final error?) throw error;

    final seq = _nextTaskSeq++;
    final created =
        onCreateTask?.call(recorded, seq) ??
        CollaborationTask(
          id: 'task-created-$seq',
          title: title,
          description: description,
          agent: agent,
          status: blockedBy.isEmpty ? 'running' : 'pending',
          write: write,
          blockedBy: [...blockedBy],
          sourceTaskId: sourceTaskId,
          terminalId: agent == 'dsh' ? null : 'pty-created-$seq',
          sessionId: agent == 'dsh' ? 'child-dsh-$seq' : null,
          cwd: '/worktree/task-created-$seq',
        );

    final current = currentBoard;
    if (current != null) {
      currentBoard = CollaborationBoard(
        agents: [...current.agents],
        tasks: [...current.tasks, created],
        themes: {...current.themes},
      );
    }
    return created;
  }

  @override
  Future<CollaborationTask> updateTask(
    String leadId,
    String taskId, {
    required String action,
    required String requestId,
  }) async {
    updatedTasks.add(RecordedUpdateTask(leadId: leadId, taskId: taskId, action: action, requestId: requestId));
    if (updateError case final error?) throw error;
    final current = currentBoard;
    final index = current?.tasks.indexWhere((t) => t.id == taskId) ?? -1;
    if (current == null || index < 0) {
      throw const DshRemoteException('task-not-found', 'Collaboration task not found');
    }
    final existing = current.tasks[index];
    final nextStatus = switch (action) {
      'complete' => 'completed',
      'cancel' => 'cancelled',
      _ => existing.status,
    };
    final updated = CollaborationTask(
      id: existing.id,
      title: existing.title,
      description: existing.description,
      agent: existing.agent,
      status: nextStatus,
      write: existing.write,
      blockedBy: existing.blockedBy,
      sourceTaskId: existing.sourceTaskId,
      terminalId: existing.terminalId,
      sessionId: existing.sessionId,
      cwd: existing.cwd,
      error: existing.error,
      result: existing.result,
    );
    final tasks = [...current.tasks]..[index] = updated;
    currentBoard = CollaborationBoard(agents: [...current.agents], tasks: tasks, themes: {...current.themes});
    return updated;
  }

  @override
  Future<List<CollaborationItem>> transcript(String leadId, String taskId) async {
    transcriptCalls.add((leadId: leadId, taskId: taskId));
    if (transcriptError case final error?) throw error;
    return [...(transcripts[taskId] ?? const <CollaborationItem>[])];
  }

  @override
  Future<String> sendLeadGoal(String leadId, String text, {String? requestId}) async {
    sentLeadGoals.add(RecordedLeadGoal(leadId: leadId, text: text, requestId: requestId));
    if (goalError case final error?) throw error;
    return 'goal-turn-${_nextGoalSeq++}';
  }
}

/// Builds a [FakeTerminalBackend] pre-populated with running shared PTYs for
/// external collaboration tasks.
FakeTerminalBackend fakeCollaborationTerminalBackend({
  required Map<String, String> screensByTerminalId,
  Map<String, String> titlesByTerminalId = const {},
  Map<String, String> statesByTerminalId = const {},
  bool supported = true,
}) {
  final terminals = [
    for (final id in screensByTerminalId.keys)
      infoJson(
        id,
        title: titlesByTerminalId[id] ?? id,
        state: statesByTerminalId[id] ?? 'running',
      ),
  ];
  final backend = FakeTerminalBackend(terminals: terminals, supported: supported);
  backend.screens.addAll(screensByTerminalId);
  return backend;
}

/// Full Riverpod overrides for rendering collaboration screens without touching
/// real network/storage layers.
List<Override> collaborationOverrides({
  required FakeCollaborationBackend collaboration,
  FakeTerminalBackend? terminal,
  TeamSnapshot? team,
  List<TeamMessage> messages = const [],
  FakeInstalled? installed,
  Map<String, SessionSummary>? sessions,
  String currentSessionId = parentId,
  String os = 'android',
  List<Override> extra = const [],
}) => [
  localConnectionProvider.overrideWith(FakeConnection.new),
  activeConnectionProvider.overrideWithValue(AsyncData<HostConnection?>(fakeConnection)),
  currentSessionProvider.overrideWith(() => FixedSession(currentSessionId)),
  modelCatalogProvider.overrideWith((ref) async => testCatalog),
  localSafeModeProvider.overrideWithValue(false),
  accountWalletBalanceProvider.overrideWithValue(null),
  operatingSystemProvider.overrideWithValue(os),
  ...agentsOverrides(
    sessions ?? sampleAgentSessions(withTeam: team != null),
    team: team,
    messages: messages,
    installed: installed,
    collaboration: collaboration,
  ),
  if (terminal != null) terminalBackendProvider.overrideWith((ref, sessionId) => terminal),
  ...extra,
];

/// Pumps a real MaterialApp wired with DSH's theme, localization delegates, and
/// Riverpod overrides. Pass a distinctive [accent] (such as [AppAccent.amber]
/// or [AppAccent.dusk]) when asserting that external providers stay isolated
/// from DSH's accent colors.
Future<ProviderContainer> pumpCollaborationApp(
  WidgetTester tester, {
  required Widget home,
  required List<Override> overrides,
  Brightness brightness = Brightness.light,
  AppAccent accent = AppAccent.mist,
  Locale locale = AppLocale.zhCN,
  Size? logicalSize,
}) async {
  await tester.runAsync(loadGoldenFonts);
  if (logicalSize != null) {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = logicalSize * 2;
    tester.view.padding = const FakeViewPadding(top: 64, bottom: 48);
    tester.view.viewPadding = const FakeViewPadding(top: 64, bottom: 48);
    addTearDown(tester.view.reset);
  } else {
    usePhoneSurface(tester);
  }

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
  await settleCollaboration(tester);
  return ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
}

/// Pumps enough microtasks and frames for async board/transcript/terminal
/// snapshots and route transitions to land without hanging on periodic polling
/// timers.
Future<void> settleCollaboration(WidgetTester tester, {Duration settleDelay = const Duration(milliseconds: 450)}) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump();
  }
  await tester.pump(settleDelay);
  for (var i = 0; i < 3; i++) {
    await tester.pump();
  }
}
