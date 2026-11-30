// Focused widget regressions for collapsible user-visible reasoning summaries
// on external Agent CLI touch transcripts (`ProviderTranscriptItemView`,
// `AgentConversationView`, and `CollaborationMemberPage`).

import 'dart:ui' show Tristate;

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/terminal_state.dart';
import 'package:dsh_app/ui/agents/agent_conversation_view.dart';
import 'package:dsh_app/ui/agents/collaboration_member_page.dart';
import 'package:dsh_app/ui/agents/provider_theme.dart';
import 'package:dsh_app/ui/agents/provider_transcript_widgets.dart';
import 'package:dsh_app/ui/chat/widgets/message_actions.dart';
import 'package:dsh_app/ui/common/think_glyph.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart' show loadTestFonts, pumpFrames, testApp, usePhoneView;
import 'collaboration_acceptance_support.dart';

List<String> _captureClipboard(WidgetTester tester) {
  final copied = <String>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      copied.add((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return copied;
}

Widget _transcriptList({
  required List<CollaborationItem> items,
  Brightness brightness = Brightness.light,
  String agentId = 'codex',
}) {
  final spec = ProviderVisualSpec.of(agentId, brightness);
  final agent = CollaborationAgent.tryParse(agentId);
  return Scaffold(
    body: ListView.separated(
      key: const PageStorageKey<String>('reasoning-test-list'),
      padding: const EdgeInsets.all(16),
      itemCount: items.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder: (_, i) => ProviderTranscriptItemView(
        spec: spec,
        agent: agent,
        item: items[i],
        stepNumber: i + 1,
        isLast: i == items.length - 1,
      ),
    ),
  );
}

class _FixedHostController extends ActiveHostController {
  @override
  HostRef build() => HostRef.local;
}

class _FakeConversationBackend implements AgentConversationBackend {
  _FakeConversationBackend(this.items);

  final List<CollaborationItem> items;

  @override
  Future<List<AgentConversationAgent>?> catalog() async => const [
        AgentConversationAgent(id: 'codex', models: ['gpt-5-codex'], model: 'gpt-5-codex', chat: true, cli: true),
      ];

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
  }) =>
      throw UnimplementedError();

  @override
  Future<AgentConversation> resume(
    String id, {
    required String requestId,
    String surface = 'chat',
    bool restart = false,
  }) => throw UnimplementedError();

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
  Future<void> delete(String id, {required String requestId}) => throw UnimplementedError();

  @override
  Future<List<CollaborationItem>> transcript(String id) async => items;
}

void main() {
  setUpAll(loadTestFonts);
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  testWidgets('reasoning summary starts collapsed, expands/collapses on tap, and stays distinct from assistant copy', (
    tester,
  ) async {
    usePhoneView(tester);
    final copied = _captureClipboard(tester);

    const reasoningText = '**Inspecting parser**\nChecking Codex summary_text redaction before editing widgets.';
    const finalReply = 'Final answer for the user.';
    const items = [
      CollaborationItem(id: 'u1', kind: 'user', title: '', text: 'Audit parser'),
      CollaborationItem(id: 'r1', kind: 'reasoning', title: '', text: reasoningText),
      CollaborationItem(id: 'r-empty', kind: 'reasoning', title: '', text: '   '),
      CollaborationItem(id: 'a1', kind: 'assistant', title: '', text: finalReply),
    ];

    await tester.pumpWidget(testApp(_transcriptList(items: items)));
    await pumpFrames(tester, 6);

    // Non-empty reasoning summary renders collapsed with ThinkGlyph, label, and first-line preview.
    final toggle = find.byKey(ProviderTranscriptItemView.reasoningToggleKey('r1'));
    final body = find.byKey(ProviderTranscriptItemView.reasoningBodyKey('r1'));
    expect(toggle, findsOneWidget);
    expect(find.descendant(of: toggle, matching: find.byType(ThinkGlyph)), findsOneWidget);
    expect(find.descendant(of: toggle, matching: find.text('思考')), findsOneWidget);
    expect(find.descendant(of: toggle, matching: find.text('Inspecting parser')), findsOneWidget);
    expect(body, findsNothing);
    expect(find.textContaining('Checking Codex summary_text', findRichText: true), findsNothing);

    // Empty reasoning item renders no toggle and no placeholder.
    expect(find.byKey(ProviderTranscriptItemView.reasoningToggleKey('r-empty')), findsNothing);

    // Assistant action row belongs strictly to the assistant reply, never to reasoning.
    expect(find.byType(ReplyActionRow), findsOneWidget);
    final assistantActions = find.byKey(ProviderTranscriptItemView.assistantActionsKey('a1'));
    expect(assistantActions, findsOneWidget);
    expect(find.byKey(ProviderTranscriptItemView.assistantActionsKey('r1')), findsNothing);

    // Tap header to expand full reasoning summary.
    await tester.tap(toggle);
    await pumpFrames(tester, 12);
    expect(body, findsOneWidget);
    expect(find.textContaining('Checking Codex summary_text', findRichText: true), findsOneWidget);
    expect(find.byType(ReplyActionRow), findsOneWidget);

    // Assistant copy still copies only the assistant answer.
    await tester.tap(find.descendant(of: assistantActions, matching: find.byTooltip('复制')));
    await pumpFrames(tester, 2);
    expect(copied, [finalReply]);

    // Tap header again to collapse.
    await tester.tap(toggle);
    await pumpFrames(tester, 20);
    expect(body, findsNothing);
    expect(find.textContaining('Checking Codex summary_text', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reasoning summary toggle exposes accessible semantics and handles narrow light/dark zh/en layouts', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(280, 720);
    addTearDown(tester.view.reset);

    final semantics = tester.ensureSemantics();
    try {
      for (final (locale, expectedLabel) in [
        (AppLocale.zhCN, '思考'),
        (AppLocale.en, 'Thinking'),
      ]) {
        AppLocale.use(locale);
        for (final brightness in Brightness.values) {
          await tester.pumpWidget(
            testApp(
              _transcriptList(
                brightness: brightness,
                items: const [
                  CollaborationItem(
                    id: 'narrow-r1',
                    kind: 'reasoning',
                    title: '',
                    text: '**Long reasoning headline that fades cleanly on narrow screens**\nSecond line detail.',
                  ),
                ],
              ),
              brightness: brightness,
            ),
          );
          await pumpFrames(tester, 6);
          expect(tester.takeException(), isNull);

          final toggle = find.byKey(ProviderTranscriptItemView.reasoningToggleKey('narrow-r1'));
          final node = tester.getSemantics(toggle);
          final collapsed = node.getSemanticsData();
          expect(collapsed.flagsCollection.isButton, isTrue);
          expect(collapsed.flagsCollection.isExpanded, Tristate.isFalse);
          expect(collapsed.hasAction(SemanticsAction.tap), isTrue);
          expect(collapsed.label, contains(expectedLabel));

          node.owner!.performAction(node.id, SemanticsAction.tap);
          await pumpFrames(tester, 12);
          final expanded = tester.getSemantics(toggle).getSemanticsData();
          expect(expanded.flagsCollection.isExpanded, Tristate.isTrue);
          expect(find.byKey(ProviderTranscriptItemView.reasoningBodyKey('narrow-r1')), findsOneWidget);

          node.owner!.performAction(node.id, SemanticsAction.tap);
          await pumpFrames(tester, 20);
          expect(tester.getSemantics(toggle).getSemanticsData().flagsCollection.isExpanded, Tristate.isFalse);
          expect(tester.takeException(), isNull);
        }
      }
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('AgentConversationView renders external CLI reasoning summaries collapsed and expandable', (
    tester,
  ) async {
    usePhoneView(tester);
    SharedPreferences.setMockInitialValues({});

    const items = [
      CollaborationItem(id: 'u1', kind: 'user', title: '', text: 'Verify summary'),
      CollaborationItem(id: 'r1', kind: 'reasoning', title: '', text: '**Checking files**\nVerified safe summary.'),
      CollaborationItem(id: 'a1', kind: 'assistant', title: '', text: 'All checks passed.'),
    ];

    final conversation = AgentConversation(
      id: 'codex:conv-1',
      agent: 'codex',
      title: 'Codex check',
      cwd: '/repo/app',
      status: 'historic',
      updatedAt: DateTime.utc(2026, 11, 22, 10, 0),
      canResume: false,
    );
    final tab = AgentConversationTab(
      key: 'conv:${conversation.id}',
      agent: 'codex',
      cwd: conversation.cwd,
      conversation: conversation,
    );
    final terminal = FakeTerminalBackend();

    await tester.pumpWidget(
      testApp(
        AgentConversationView(tab: tab),
        overrides: [
          activeHostProvider.overrideWith(_FixedHostController.new),
          operatingSystemProvider.overrideWithValue('android'),
          agentConversationBackendProvider.overrideWithValue(_FakeConversationBackend(items)),
          terminalBackendProvider.overrideWith((ref, _) => terminal),
        ],
      ),
    );
    await pumpFrames(tester, 10);

    expect(find.byKey(ProviderTranscriptItemView.reasoningToggleKey('r1')), findsOneWidget);
    expect(find.byKey(ProviderTranscriptItemView.reasoningBodyKey('r1')), findsNothing);
    expect(find.byKey(ProviderTranscriptItemView.assistantActionsKey('a1')), findsOneWidget);
    await tester.tap(find.byKey(ProviderTranscriptItemView.reasoningToggleKey('r1')));
    await pumpFrames(tester, 12);
    expect(find.byKey(ProviderTranscriptItemView.reasoningBodyKey('r1')), findsOneWidget);
    expect(find.textContaining('Verified safe summary.', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('CollaborationMemberPage renders reasoning collapsed and keeps task result deduplication on assistant', (
    tester,
  ) async {
    usePhoneView(tester);
    CollaborationTranscriptController.pollInterval = const Duration(hours: 1);
    addTearDown(() => CollaborationTranscriptController.pollInterval = const Duration(seconds: 2));

    const items = [
      CollaborationItem(id: 'u1', kind: 'user', title: '', text: 'Verify summary'),
      CollaborationItem(id: 'r1', kind: 'reasoning', title: '', text: '**Checking files**\nVerified safe summary.'),
      CollaborationItem(id: 'a1', kind: 'assistant', title: '', text: 'All checks passed.'),
      CollaborationItem(id: 'r2', kind: 'reasoning', title: '', text: 'Post-reply summary should not replace result.'),
    ];
    const task = CollaborationTask(
      id: 'task-codex-1',
      title: 'Codex review',
      description: 'Verify summary',
      agent: 'codex',
      status: 'completed',
      result: 'All checks passed.',
    );
    final collabBackend = FakeCollaborationBackend(
      board: const CollaborationBoard(agents: ['codex'], tasks: [task]),
      transcripts: const {'task-codex-1': items},
    );
    final terminal = FakeTerminalBackend();

    await tester.pumpWidget(
      testApp(
        const CollaborationMemberPage(leadId: 'lead-1', task: task),
        overrides: [
          collaborationBackendProvider.overrideWithValue(collabBackend),
          terminalBackendProvider.overrideWith((ref, _) => terminal),
        ],
      ),
    );
    await pumpFrames(tester, 10);

    expect(find.byKey(ProviderTranscriptItemView.reasoningToggleKey('r1')), findsOneWidget);
    expect(find.byKey(ProviderTranscriptItemView.reasoningBodyKey('r1')), findsNothing);
    // Because the last assistant item matches task.result ('All checks passed.'),
    // trailing reasoning item r2 must NOT prevent outcome deduplication.
    expect(find.byKey(const ValueKey('collab-member-outcome-result')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
