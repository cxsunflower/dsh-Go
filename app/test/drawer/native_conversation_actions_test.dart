// Owner/inventory guard shared by the drawer's native long-press paths
// (History, Projects, Activity and the full-screen session search).
//
//   flutter test test/drawer/native_conversation_actions_test.dart

import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/read_list_identity.dart';
import 'package:dsh_app/state/sessions_state.dart';
import 'package:dsh_app/ui/shell/drawer/native_conversation_actions.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';

SessionSummary _row(String id) => SessionSummary(
  sessionId: id,
  updatedAt: DateTime.utc(2026, 11, 21, 7, 0),
  running: false,
  blank: false,
  agentAvailable: false,
  cwd: '/repo/app',
);

class _ArchivedSessions extends FakeSessions {
  _ArchivedSessions(super.sessions, this.archived);

  final List<SessionSummary> archived;

  @override
  List<SessionSummary> get archivedSessions => archived;
}

/// A sessions controller whose build fails to produce an inventory, so
/// `sessionsProvider.value` stays null while a long-press callback fires.
class _MissingInventory extends SessionsController {
  @override
  Future<List<SessionSummary>> build() => Future<List<SessionSummary>>.error(StateError('offline'));
}

/// Pumps a `Consumer` that watches the inventory and runs [use] with its
/// [WidgetRef] once the fake list has landed — the ref shape the production
/// callers hold when a long-press callback fires.
Future<void> _withLoadedRef(
  WidgetTester tester,
  List<SessionSummary> live,
  List<SessionSummary> archived,
  void Function(WidgetRef ref) use,
) async {
  SharedPreferences.setMockInitialValues({});
  usePhoneSurface(tester);
  var ran = false;
  await tester.pumpWidget(
    goldenApp(
      brightness: Brightness.light,
      home: Consumer(
        builder: (context, ref, _) {
          if (ref.watch(sessionsProvider).hasValue && !ran) {
            ran = true;
            use(ref);
          }
          return const SizedBox.shrink();
        },
      ),
      overrides: [sessionsProvider.overrideWith(() => _ArchivedSessions(live, archived))],
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  expect(ran, isTrue, reason: 'the fake inventory should have landed');
}

void main() {
  group('native long-press inventory guard', () {
    testWidgets('is true for a session in the live inventory', (tester) async {
      await _withLoadedRef(tester, [_row('s1'), _row('s2')], const [], (ref) {
        expect(isNativeSessionIdActionTargetCurrent(ref, 's1'), isTrue);
        expect(isNativeSessionActionTargetCurrent(ref, _row('s2')), isTrue);
      });
    });

    testWidgets('is false once the inventory no longer lists the session', (tester) async {
      await _withLoadedRef(tester, [_row('s1')], const [], (ref) {
        expect(isNativeSessionIdActionTargetCurrent(ref, 'gone'), isFalse);
        expect(isNativeSessionActionTargetCurrent(ref, _row('gone')), isFalse);
      });
    });

    testWidgets('archived rows are judged against the archive inventory', (tester) async {
      await _withLoadedRef(tester, [_row('s1')], [_row('a1')], (ref) {
        expect(isNativeSessionIdActionTargetCurrent(ref, 'a1'), isFalse);
        expect(isNativeSessionIdActionTargetCurrent(ref, 'a1', archived: true), isTrue);
        expect(isNativeSessionIdActionTargetCurrent(ref, 's1', archived: true), isFalse);
        expect(isNativeSessionIdActionTargetCurrent(ref, 's1'), isTrue);
      });
    });

    testWidgets('a null inventory at invocation proves nothing, so the guard refuses', (tester) async {
      SharedPreferences.setMockInitialValues({});
      usePhoneSurface(tester);
      var ran = false;
      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Consumer(
            builder: (context, ref, _) {
              if (!ran) {
                ran = true;
                expect(ref.read(sessionsProvider).value, isNull);
                expect(
                  isNativeSessionIdActionTargetCurrent(ref, 's1'),
                  isFalse,
                  reason: 'a missing inventory must not be read as "current"',
                );
                expect(isNativeSessionActionTargetCurrent(ref, _row('s1')), isFalse);
                expect(resolveNativeSessionActionRow(ref, 's1'), isNull);
              }
              return const SizedBox.shrink();
            },
          ),
          overrides: [sessionsProvider.overrideWith(_MissingInventory.new)],
        ),
      );
      await tester.pump();
      expect(ran, isTrue);
    });
  });

  group('rendered-owner stamp', () {
    testWidgets('a callback rendered for another host is refused', (tester) async {
      await _withLoadedRef(tester, [_row('s1')], const [], (ref) {
        final rendered = captureNativeActionsOwner(ref);
        expect(isNativeActionsOwnerCurrent(ref, rendered), isTrue);

        // Same-host replacement: identical ids, but a different identity (the
        // account signed in between render and invocation).
        final otherIdentity = NativeActionsOwner(
          host: rendered.host,
          identity: const ReadListIdentity('someone-else'),
          client: rendered.client,
        );
        expect(isNativeActionsOwnerCurrent(ref, otherIdentity), isFalse);
        // A stale owner also forfeits the inventory guard even though the id is
        // still listed, so the new owner's same-id session is never mutated.
        expect(isNativeSessionIdActionTargetCurrent(ref, 's1', owner: otherIdentity), isFalse);
        expect(isNativeSessionIdActionTargetCurrent(ref, 's1', owner: rendered), isTrue);
      });
    });

    testWidgets('a callback rendered on another host is refused', (tester) async {
      await _withLoadedRef(tester, [_row('s1')], const [], (ref) {
        final rendered = captureNativeActionsOwner(ref);
        final other = NativeActionsOwner(
          host: const HostRef.ssh('other'),
          identity: rendered.identity,
          client: rendered.client,
        );
        expect(isNativeActionsOwnerCurrent(ref, other), isFalse);
        expect(isNativeSessionActionTargetCurrent(ref, _row('s1'), owner: other), isFalse);
      });
    });
  });

  group('shared entry refuses a stale rendered owner', () {
    testWidgets('no sheet opens for a stale owner, even though the id is listed', (tester) async {
      SharedPreferences.setMockInitialValues({});
      usePhoneSurface(tester);
      final stale = NativeActionsOwner(
        host: const HostRef.ssh('previous-host'),
        identity: const ReadListIdentity('previous-account'),
        client: null,
      );
      late WidgetRef captured;
      await tester.pumpWidget(
        goldenApp(
          brightness: Brightness.light,
          home: Consumer(
            builder: (context, ref, _) {
              captured = ref;
              return const SizedBox.shrink();
            },
          ),
          overrides: [sessionsProvider.overrideWith(() => _ArchivedSessions([_row('s1')], const []))],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final context = tester.element(find.byType(SizedBox));
      await showNativeConversationActions(context, captured, _row('s1'), owner: stale);
      // Also the DSH resolver path: the same stale owner must not resolve or
      // open an "unavailable" sheet either.
      await showDshConversationActions(
        context,
        captured,
        title: 'Gone',
        conversationId: 'dsh-1',
        candidateNativeIds: const ['s1'],
        owner: stale,
      );
      await tester.pumpAndSettle();

      expect(find.text('重命名'), findsNothing);
      expect(find.byKey(nativeConversationUnavailableKey('dsh-1')), findsNothing);
      expect(find.byType(BottomSheet), findsNothing);
    });
  });
}