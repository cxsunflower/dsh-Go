import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_conversations_state.dart' show agentCliManagementProvider, agentCliStatusProvider;
import 'hosts_state.dart';
import 'read_list_identity.dart';

/// How a locally initiated CLI install/update/uninstall ended. The UI maps it
/// to a localized notice; state never carries user-facing words.
enum AgentCliOperationOutcome {
  /// The host accepted the operation.
  succeeded,

  /// Another change is already running for this CLI on that host.
  busy,

  /// The host no longer offers this action for the vendor.
  unavailable,

  /// Any other failure (offline, protocol, host error).
  failed,
}

/// Identifies one in-flight CLI operation. Both the verified host identity and
/// the host itself are part of the key, so a different host — or a re-verified
/// account on the same host — neither inherits the status nor picks up an
/// operation queued elsewhere.
@immutable
class AgentCliOperationKey {
  const AgentCliOperationKey({required this.host, required this.identity, required this.agent});

  final HostRef host;
  final ReadListIdentity identity;
  final String agent;

  @override
  bool operator ==(Object other) =>
      other is AgentCliOperationKey && other.host == host && other.identity == identity && other.agent == agent;

  @override
  int get hashCode => Object.hash(host, identity, agent);
}

/// Process-local percentage progress (`0..100`) for active CLI operations.
class AgentCliOperationProgressController extends Notifier<Map<AgentCliOperationKey, int>> {
  @override
  Map<AgentCliOperationKey, int> build() => const {};

  int progressFor(AgentCliOperationKey key) => state[key] ?? 0;

  void setProgress(AgentCliOperationKey key, int progress) {
    final clamped = progress.clamp(0, 100);
    if (state[key] == clamped) return;
    state = Map.unmodifiable({...state, key: clamped});
  }

  void clear(AgentCliOperationKey key) {
    if (!state.containsKey(key)) return;
    state = Map.unmodifiable(Map<AgentCliOperationKey, int>.of(state)..remove(key));
  }
}

final agentCliOperationProgressProvider =
    NotifierProvider<AgentCliOperationProgressController, Map<AgentCliOperationKey, int>>(
      AgentCliOperationProgressController.new,
    );

/// Process-local registry of CLI management operations this app started, so a
/// setup sheet that is dismissed and reopened on the same host and vendor shows
/// the same real in-flight action and keeps duplicate controls disabled.
///
/// Deliberately not persisted and not polled after process exit: an operation
/// abandoned by the process is unknown here, and the host's own `agent-cli-busy`
/// reply remains the authority after a restart.
class AgentCliOperationsController extends Notifier<Map<AgentCliOperationKey, AgentCliAction>> {
  @override
  Map<AgentCliOperationKey, AgentCliAction> build() => const {};

  /// The action currently running for [key], or null when none is.
  AgentCliAction? actionFor(AgentCliOperationKey key) => state[key];

  /// Starts [action] for the owner of [key] unless one is already running.
  /// Returns null when nothing was started: no connection is available or the
  /// operation is already in flight for this exact owner.
  Future<AgentCliOperationOutcome?> start(AgentCliOperationKey key, AgentCliAction action) async {
    final run = ref.read(agentCliManagementProvider);
    if (run == null || state.containsKey(key)) return null;
    final statusFn = ref.read(agentCliStatusProvider);
    final progressNotifier = ref.read(agentCliOperationProgressProvider.notifier);
    state = Map.unmodifiable({...state, key: action});
    progressNotifier.setProgress(key, 0);
    var polling = false;
    final timer = Timer.periodic(const Duration(milliseconds: 350), (_) async {
      if (polling || !ref.mounted || !state.containsKey(key)) return;
      polling = true;
      try {
        final current = ref.read(agentCliOperationProgressProvider)[key] ?? 0;
        if (statusFn != null) {
          final status = await statusFn(key.agent);
          if (!ref.mounted || !state.containsKey(key)) return;
          final reported = status?.progress;
          if (reported != null) {
            progressNotifier.setProgress(key, reported > current ? reported : current);
            return;
          }
        }
        if (current < 90) {
          final step = current < 30 ? 8 : (current < 65 ? 5 : 2);
          progressNotifier.setProgress(key, (current + step).clamp(0, 90));
        }
      } catch (_) {
        // Ignore transient status poll errors while the main operation is running.
      } finally {
        polling = false;
      }
    });
    try {
      await run(key.agent, action);
      if (ref.mounted && state.containsKey(key)) {
        progressNotifier.setProgress(key, 100);
      }
      return AgentCliOperationOutcome.succeeded;
    } on DshRemoteException catch (error) {
      return switch (error.code) {
        'agent-cli-busy' => AgentCliOperationOutcome.busy,
        'agent-cli-action-unavailable' => AgentCliOperationOutcome.unavailable,
        _ => AgentCliOperationOutcome.failed,
      };
    } catch (_) {
      return AgentCliOperationOutcome.failed;
    } finally {
      timer.cancel();
      if (ref.mounted) {
        progressNotifier.clear(key);
        if (state.containsKey(key)) {
          state = Map.unmodifiable(Map<AgentCliOperationKey, AgentCliAction>.of(state)..remove(key));
        }
      }
    }
  }
}

final agentCliOperationsProvider =
    NotifierProvider<AgentCliOperationsController, Map<AgentCliOperationKey, AgentCliAction>>(
      AgentCliOperationsController.new,
    );
