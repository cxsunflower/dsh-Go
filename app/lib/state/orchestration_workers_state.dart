// The host's own answer to "who can take a collaboration task?" — the
// read-only worker list behind 设置 › 编排.
//
// Deliberately not the app's agent catalog: the catalog lists every CLI the
// host can chat with (Gemini CLI, OpenCode…), while the board only dispatches
// to vendors the host has enabled for collaboration and can actually run. Nor
// is the Agent Teams bundle this answer: that bundle is the native team panel,
// a separate capability.
//
// A null answer means the host has no such route (an older host, or one
// without the mixed collaboration board): the page then says the board isn't
// offered rather than inventing a list.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'connection_state.dart';
import 'hosts_state.dart' show activeHostProvider;

/// One Host's read-only worker list. Tests swap in a fake.
abstract class OrchestrationWorkersBackend {
  /// Vendors that can take a task now; null when this host offers no board.
  Future<List<String>?> workers();
}

/// `DshClient.collaborationWorkers()`: a plain read (`GET
/// /dsh-go/v1/collaboration/workers`), never a board read.
class ClientOrchestrationWorkersBackend implements OrchestrationWorkersBackend {
  const ClientOrchestrationWorkersBackend(this.client);

  final DshClient client;

  @override
  Future<List<String>?> workers() => client.collaborationWorkers();
}

/// Null while there is no active host connection.
final orchestrationWorkersBackendProvider = Provider<OrchestrationWorkersBackend?>((ref) {
  ref.watch(activeHostProvider);
  final client = ref.watch(activeConnectionProvider.select((c) => c.value?.client));
  return client == null ? null : ClientOrchestrationWorkersBackend(client);
});

/// The active host's worker list. Asking is side-effect free; Refresh re-reads
/// it. Null data means the host offers no collaboration board — or that there
/// is no host to ask.
final orchestrationWorkersProvider = FutureProvider.autoDispose<List<String>?>((ref) async {
  if (ref.watch(activeConnectionProvider).value == null) return null;
  final backend = ref.watch(orchestrationWorkersBackendProvider);
  if (backend == null) return null;
  return backend.workers();
});
