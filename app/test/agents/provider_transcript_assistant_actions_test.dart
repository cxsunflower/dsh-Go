// Focused widget tests for complete assistant response copy, native message
// menu ("Copy" / "Select text" -> "Copy all"), link & code-block preservation,
// accessibility semantics, and narrow-layout safety in
// `ProviderTranscriptItemView` (shared by `AgentConversationView`,
// `CollaborationMemberPage`, `CollaborationResultCard`, and
// `CollaborationTaskDetailSheet`).

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/collaboration_state.dart';
import 'package:dsh_app/ui/agents/provider_theme.dart';
import 'package:dsh_app/ui/agents/provider_transcript_widgets.dart';
import 'package:dsh_app/ui/chat/render/code_block.dart';
import 'package:dsh_app/ui/chat/widgets/collaboration_result_card.dart';
import 'package:dsh_app/ui/chat/widgets/message_actions.dart';
import 'package:dsh_app/ui/settings/settings_widgets.dart' show SettingsTile;
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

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
  String agentId = 'claude',
}) {
  final spec = ProviderVisualSpec.of(agentId, brightness);
  final agent = CollaborationAgent.tryParse(agentId);
  return Scaffold(
    body: ListView.separated(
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

void main() {
  setUpAll(loadTestFonts);
  tearDown(() => AppLocale.use(AppLocale.zhCN));

  testWidgets('copies complete external assistant reply only on explicit tap and omits actions on non-assistant rows', (
    tester,
  ) async {
    usePhoneView(tester);
    final copied = _captureClipboard(tester);

    const firstReply = 'First conclusion.\n\n- Check auth\n- Verify retries';
    const secondReply = 'Second answer with trailing spaces and newline.  \n';
    const items = [
      CollaborationItem(id: 'u1', kind: 'user', title: '', text: 'Audit auth'),
      CollaborationItem(id: 't1', kind: 'tool', title: 'Read', text: 'lib/auth.dart'),
      CollaborationItem(id: 'tr1', kind: 'tool-result', title: 'Read', text: '42 lines'),
      CollaborationItem(id: 's1', kind: 'stream', title: 'stdout', text: 'running tests'),
      CollaborationItem(id: 'e1', kind: 'error', title: 'stderr', text: 'warning line'),
      CollaborationItem(id: 'a1', kind: 'assistant', title: 'commentary', text: firstReply),
      CollaborationItem(id: 'a2', kind: 'assistant', title: 'final', text: secondReply),
      CollaborationItem(id: 'a-title-only', kind: 'assistant', title: 'phase', text: '   '),
      CollaborationItem(id: 'a-empty', kind: 'assistant', title: '', text: '   '),
    ];

    await tester.pumpWidget(testApp(_transcriptList(items: items)));
    await pumpFrames(tester, 6);

    // Zero clipboard writes until an explicit user action.
    expect(copied, isEmpty);

    // Action rows appear ONLY for non-empty assistant replies (a1 & a2).
    expect(find.byType(ReplyActionRow), findsNWidgets(2));
    final firstActions = find.byKey(ProviderTranscriptItemView.assistantActionsKey('a1'));
    final secondActions = find.byKey(ProviderTranscriptItemView.assistantActionsKey('a2'));
    expect(firstActions, findsOneWidget);
    expect(secondActions, findsOneWidget);
    expect(find.byKey(ProviderTranscriptItemView.assistantActionsKey('a-title-only')), findsNothing);
    expect(find.byKey(ProviderTranscriptItemView.assistantActionsKey('a-empty')), findsNothing);
    expect(find.text('phase'), findsOneWidget);

    // Tapping Copy on the first reply copies its complete Markdown text (without eyebrow metadata).
    await tester.tap(find.descendant(of: firstActions, matching: find.byTooltip('复制')));
    await pumpFrames(tester, 2);
    expect(copied, [firstReply]);
    expect(find.descendant(of: firstActions, matching: find.byTooltip('已复制')), findsOneWidget);

    // Tapping Copy on the second reply preserves verbatim trailing spaces and newline.
    await tester.tap(find.descendant(of: secondActions, matching: find.byTooltip('复制')));
    await pumpFrames(tester, 2);
    expect(copied, [firstReply, secondReply]);

    // Let ReplyActionRow's 1.4s feedback timer finish cleanly.
    await tester.pump(const Duration(seconds: 2));
    expect(find.descendant(of: firstActions, matching: find.byTooltip('复制')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('More menu offers native Copy and Select text sheet (Copy all) without unsupported DSH-only actions', (
    tester,
  ) async {
    usePhoneView(tester);
    final copied = _captureClipboard(tester);

    const reply = 'Review **complete**.\n\n1. Safe boundary\n2. Clean diff  \n';
    await tester.pumpWidget(
      testApp(
        _transcriptList(
          items: const [CollaborationItem(id: 'a1', kind: 'assistant', title: '', text: reply)],
        ),
      ),
    );
    await pumpFrames(tester, 6);

    final actions = find.byKey(ProviderTranscriptItemView.assistantActionsKey('a1'));
    final moreButton = find.descendant(of: actions, matching: find.byTooltip('更多'));
    expect(moreButton, findsOneWidget);

    // Open menu -> Copy.
    await tester.tap(moreButton);
    await pumpFrames(tester, 8);
    expect(find.widgetWithText(SettingsTile, '复制'), findsOneWidget);
    expect(find.widgetWithText(SettingsTile, '选择文字'), findsOneWidget);
    expect(find.widgetWithText(SettingsTile, '分享'), findsNothing);
    expect(find.widgetWithText(SettingsTile, '重新回答'), findsNothing);
    expect(find.widgetWithText(SettingsTile, '从这里分叉'), findsNothing);
    expect(find.widgetWithText(SettingsTile, '编辑后重发'), findsNothing);

    await tester.tap(find.widgetWithText(SettingsTile, '复制'));
    await pumpFrames(tester, 6);
    expect(copied, [reply]);
    expect(find.text('已复制'), findsOneWidget);

    // Open menu -> Select text -> Copy all.
    await tester.tap(moreButton);
    await pumpFrames(tester, 8);
    await tester.tap(find.widgetWithText(SettingsTile, '选择文字'));
    await pumpFrames(tester, 8);
    expect(find.text('全部复制'), findsOneWidget);
    await tester.tap(find.text('全部复制'));
    await pumpFrames(tester, 6);
    expect(copied, [reply, reply]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('preserves fenced CodeBlock copy/wrap actions and Markdown link taps alongside full-response copy', (
    tester,
  ) async {
    usePhoneView(tester);
    final copied = _captureClipboard(tester);

    const snippet = "void main() {\n  print('hello');\n}";
    const reply = 'Patch summary:\n\n```dart\n$snippet\n```\n\nDocs: [官网](example.com)';
    await tester.pumpWidget(
      testApp(
        _transcriptList(
          items: const [CollaborationItem(id: 'code-link', kind: 'assistant', title: '', text: reply)],
        ),
      ),
    );
    await pumpFrames(tester, 6);

    final codeBlock = find.byType(CodeBlock);
    final actions = find.byKey(ProviderTranscriptItemView.assistantActionsKey('code-link'));
    expect(codeBlock, findsOneWidget);
    expect(actions, findsOneWidget);

    // 1. Code block's own Copy copies only the code snippet.
    await tester.tap(find.descendant(of: codeBlock, matching: find.byTooltip('复制')));
    await pumpFrames(tester, 2);
    expect(copied, [snippet]);

    // 2. Code block's wrap-lines toggle still switches cleanly.
    final wrapButton = find.descendant(of: codeBlock, matching: find.byTooltip('自动换行'));
    expect(wrapButton, findsOneWidget);
    await tester.tap(wrapButton);
    await pumpFrames(tester, 2);
    expect(find.descendant(of: codeBlock, matching: find.byTooltip('不换行')), findsOneWidget);

    // 3. ReplyActionRow's Copy copies the complete assistant response.
    await tester.tap(find.descendant(of: actions, matching: find.byTooltip('复制')));
    await pumpFrames(tester, 2);
    expect(copied, [snippet, reply]);

    // 4. Markdown link still opens the native browser confirmation prompt.
    tester.widget<GptMarkdown>(find.byType(GptMarkdown)).onLinkTap!('example.com', '官网');
    await pumpFrames(tester, 6);
    expect(find.text('在浏览器打开 example.com？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await pumpFrames(tester, 6);

    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('exposes semantic long-press action and localized labels, and renders cleanly on narrow 320dp/1.3x screens', (
    tester,
  ) async {
    final copied = _captureClipboard(tester);
    final semantics = tester.ensureSemantics();
    try {
      for (final (locale, brightness, copyLabel, moreLabel, selectLabel) in const [
        (AppLocale.zhCN, Brightness.light, '复制', '更多', '选择文字'),
        (AppLocale.en, Brightness.dark, 'Copy', 'More', 'Select text'),
      ]) {
        AppLocale.use(locale);
        tester.view.devicePixelRatio = 2;
        tester.view.physicalSize = const Size(320 * 2, 740 * 2);
        addTearDown(tester.view.reset);

        const text = 'Narrow viewport response with `inline_code` and enough text to wrap cleanly across lines.';
        await tester.pumpWidget(
          testApp(
            MediaQuery(
              data: const MediaQueryData(size: Size(320, 740), textScaler: TextScaler.linear(1.3)),
              child: _transcriptList(
                brightness: brightness,
                items: const [CollaborationItem(id: 'narrow-1', kind: 'assistant', title: 'final', text: text)],
              ),
            ),
            brightness: brightness,
          ),
        );
        await pumpFrames(tester, 6);
        expect(tester.takeException(), isNull);

        final actions = find.byKey(ProviderTranscriptItemView.assistantActionsKey('narrow-1'));
        expect(find.descendant(of: actions, matching: find.byTooltip(copyLabel)), findsOneWidget);
        expect(find.descendant(of: actions, matching: find.byTooltip(moreLabel)), findsOneWidget);

        // Screen-reader semantic long-press on the assistant item opens the native menu.
        final itemSemantics = tester.getSemantics(find.byType(ProviderTranscriptItemView));
        expect(itemSemantics.getSemanticsData().hasAction(SemanticsAction.longPress), isTrue);
        itemSemantics.owner!.performAction(itemSemantics.id, SemanticsAction.longPress);
        await pumpFrames(tester, 8);
        expect(find.widgetWithText(SettingsTile, copyLabel), findsOneWidget);
        expect(find.widgetWithText(SettingsTile, selectLabel), findsOneWidget);

        await tester.tap(find.widgetWithText(SettingsTile, copyLabel));
        await pumpFrames(tester, 6);
        expect(copied.last, text);
        expect(tester.takeException(), isNull);
      }
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('in-place long-press selection toolbar offers More -> native message menu copy', (tester) async {
    usePhoneView(tester);
    final copied = _captureClipboard(tester);

    const reply = 'External response ready to select in place.';
    await tester.pumpWidget(
      testApp(
        _transcriptList(
          items: const [CollaborationItem(id: 'sel-1', kind: 'assistant', title: '', text: reply)],
        ),
      ),
    );
    await pumpFrames(tester, 6);

    await tester.longPress(find.textContaining('select in place', findRichText: true).first);
    await pumpFrames(tester, 6);
    await tester.tap(find.widgetWithText(TextSelectionToolbarTextButton, '更多'));
    await pumpFrames(tester, 8);

    expect(find.widgetWithText(SettingsTile, '复制'), findsOneWidget);
    expect(find.widgetWithText(SettingsTile, '选择文字'), findsOneWidget);
    await tester.tap(find.widgetWithText(SettingsTile, '复制'));
    await pumpFrames(tester, 6);
    expect(copied, [reply]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('CollaborationResultCard inline transcript lets users copy member assistant replies directly', (
    tester,
  ) async {
    usePhoneView(tester);
    final copied = _captureClipboard(tester);
    CollaborationTranscriptController.pollInterval = Duration.zero;
    addTearDown(() => CollaborationTranscriptController.pollInterval = const Duration(seconds: 2));

    const memberReply = 'Verified cleanup endpoint enforces selected-only removal.';
    final backend = FakeCollaborationBackend(
      transcripts: const {
        'task-42': [
          CollaborationItem(id: 'item-1', kind: 'message', title: 'Claude', text: memberReply),
        ],
      },
    );

    await tester.pumpWidget(
      testApp(
        const Scaffold(
          body: SingleChildScrollView(
            padding: EdgeInsets.all(16),
            child: CollaborationResultCard(
              sessionId: 'lead-1',
              text: 'Security review completed.',
              sourceRaw: {
                'kind': 'dsh-go-collaboration',
                'leadId': 'lead-1',
                'taskId': 'task-42',
                'agent': 'claude',
                'status': 'completed',
                'summary': 'Security review',
              },
            ),
          ),
        ),
        overrides: [collaborationBackendProvider.overrideWithValue(backend)],
      ),
    );
    await pumpFrames(tester, 6);

    await tester.tap(find.byKey(CollaborationResultCard.toggleTranscriptKey('task-42')));
    await pumpFrames(tester, 10);

    final actions = find.byKey(ProviderTranscriptItemView.assistantActionsKey('item-1'));
    expect(actions, findsOneWidget);
    await tester.tap(find.descendant(of: actions, matching: find.byTooltip('复制')));
    await pumpFrames(tester, 2);
    expect(copied, [memberReply]);

    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });
}
