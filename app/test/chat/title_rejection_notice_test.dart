// A draft renamed before its first send keeps the user's name even when the
// host refuses it. Only the surface showing that conversation says so, once.

import 'package:dsh_app/state/agent_conversations_state.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/ui/chat/chat_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

void main() {
  setUpAll(loadTestFonts);

  testWidgets('a refused title is said once, and only on the conversation it named', (tester) async {
    usePhoneView(tester);
    final harness = ChatHarness(session: 's1', states: {'s1': const ChatState(loading: false)});
    await tester.pumpWidget(testApp(const ChatScreen(), overrides: harness.overrides));
    await pumpFrames(tester);

    final container = ProviderScope.containerOf(tester.element(find.byType(ChatScreen)));
    container.read(agentWorkbenchProvider.notifier).showNative('s1');
    await pumpFrames(tester);
    expect(container.read(visibleNativeSessionProvider), 's1');

    // A refusal for a conversation this screen is not showing stays queued.
    container.read(agentConversationTitleRejectionsProvider.notifier).report('dsh:elsewhere');
    await pumpFrames(tester);
    expect(find.text('没能重命名，稍后再试'), findsNothing);
    expect(container.read(agentConversationTitleRejectionsProvider), {'dsh:elsewhere'});

    // The one on screen is reported once; the launched conversation stays usable.
    container.read(agentConversationTitleRejectionsProvider.notifier).report('dsh:s1');
    await pumpFrames(tester);
    expect(find.text('没能重命名，稍后再试'), findsOneWidget);
    expect(container.read(agentConversationTitleRejectionsProvider), {'dsh:elsewhere'});

    // Shown once: the acknowledgement already cleared this conversation.
    await pumpFrames(tester);
    expect(find.text('没能重命名，稍后再试'), findsOneWidget);
    expect(container.read(agentConversationTitleRejectionsProvider), {'dsh:elsewhere'});
  });
}