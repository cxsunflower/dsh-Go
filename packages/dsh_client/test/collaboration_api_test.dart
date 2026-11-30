import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

void main() {
  late HttpServer host;
  late DshClient client;
  late Future<void> Function(HttpRequest) handle;

  setUp(() async {
    host = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final authority = '127.0.0.1:${host.port}';
    client = DshClient(
      DshConnection(
        Uri.parse('http://$authority'),
        cookie: DshCookie(name: 'dsh-auth-test', value: 'fixture', authority: authority),
      ),
    );
    host.listen((request) => handle(request));
  });
  tearDown(() async {
    await client.close();
    await host.close(force: true);
  });

  Future<void> reply(HttpRequest request, int status, Object? value) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(value));
    await request.response.close();
  }

  const task = {
    'id': 'review',
    'agent': 'claude',
    'title': 'Read the diff',
    'status': 'running',
    'blockedBy': ['design'],
    'sourceTaskId': 'design',
    'terminalId': 'pty-7',
  };

  test('the board, task and terminal use the same authenticated Lead', () async {
    final requests = <String>[];
    handle = (request) async {
      requests.add(request.method);
      expect(request.headers.value('cookie'), 'dsh-auth-test=fixture');
      if (request.method == 'GET') {
        expect(request.uri.queryParameters, {'leadId': 'lead 1'});
        return reply(request, 200, {
          'version': 1,
          'agents': ['dsh', 'claude'],
          'tasks': [task],
        });
      }
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      expect(body, {
        'action': 'create',
        'leadId': 'lead 1',
        'requestId': 'stable-id',
        'agent': 'claude',
        'title': 'Read the diff',
        'description': 'Use the designer worktree',
        'write': false,
        'blockedBy': ['design'],
        'sourceTaskId': 'design',
      });
      return reply(request, 201, {'version': 1, 'task': task});
    };
    final board = await client.collaborationBoard('lead 1');
    expect(board!.agents, ['dsh', 'claude']);
    final created = await client.createCollaborationTask(
      'lead 1',
      requestId: 'stable-id',
      title: 'Read the diff',
      description: 'Use the designer worktree',
      agent: 'claude',
      blockedBy: ['design'],
      sourceTaskId: 'design',
    );
    expect(created.terminalId, board.tasks.single.terminalId);
    expect(created.sourceTaskId, 'design');
    expect(requests, ['GET', 'POST']);
  });

  test('legacy host absence differs from a recognized host refusal', () async {
    handle = (request) => reply(request, 404, {
      'error': {'code': 'route-not-found'},
    });
    expect(await client.collaborationBoard('old'), isNull);
    handle = (request) => reply(request, 404, {
      'error': {'code': 'lead-not-found'},
    });
    await expectLater(
      client.collaborationBoard('gone'),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'lead-not-found')),
    );
  });

  test('worker discovery needs no Lead and distinguishes unsupported, denied and empty', () async {
    handle = (request) async {
      expect(request.method, 'GET');
      expect(request.uri.path, '/dsh-go/v1/collaboration/workers');
      expect(request.uri.hasQuery, isFalse);
      expect(request.headers.value('cookie'), 'dsh-auth-test=fixture');
      await reply(request, 200, {'version': 1, 'agents': ['dsh', 'codex']});
    };
    expect(await client.collaborationWorkers(), ['dsh', 'codex']);
    handle = (request) => reply(request, 200, {'version': 1, 'agents': []});
    expect(await client.collaborationWorkers(), isEmpty);
    handle = (request) => reply(request, 404, {'error': {'code': 'route-not-found'}});
    expect(await client.collaborationWorkers(), isNull);
    handle = (request) => reply(request, 403, {'error': {'code': 'forbidden', 'message': 'Denied'}});
    await expectLater(client.collaborationWorkers(), throwsA(isA<DshRemoteException>()));
    handle = (request) => reply(request, 200, {'version': 1, 'agents': ['codex', 1]});
    await expectLater(client.collaborationWorkers(), throwsA(isA<DshProtocolException>()));
  });

  test('transcripts preserve ordering, native tool names and original text', () async {
    handle = (request) {
      expect(request.uri.path, '/dsh-go/v1/collaboration/transcript');
      expect(request.uri.queryParameters, {'leadId': 'lead', 'taskId': 'review'});
      return reply(request, 200, {
        'version': 1,
        'items': [
          {'id': 'one', 'kind': 'tool', 'title': 'Read', 'text': 'lib/main.dart'},
          {'id': 'two', 'kind': 'assistant', 'title': '', 'text': '已读。'},
        ],
      });
    };
    final items = await client.collaborationTranscript('lead', 'review');
    expect(items.map((i) => i.id), ['one', 'two']);
    expect(items.first.title, 'Read');
    expect(items.last.text, '已读。');
  });

  test('cleanup submits only selected task IDs and verifies the returned IDs', () async {
    var outputId = 'worktree/with space';
    const item = {
      'taskId': 'worktree/with space',
      'agent': 'claude',
      'title': 'Read the diff',
      'status': 'completed',
      'cwd': '/work/review',
      'dirty': false,
      'evaluation': 'removable',
      'reason': 'clean-task-worktree',
    };
    handle = (request) async {
      expect(request.uri.path, '/dsh-go/v1/collaboration/cleanup');
      expect(request.headers.value('cookie'), 'dsh-auth-test=fixture');
      if (request.method == 'GET') {
        expect(request.uri.queryParameters, {'leadId': 'lead 1'});
        return reply(request, 200, {
          'version': 1,
          'items': [item],
        });
      }
      expect(request.method, 'POST');
      expect(jsonDecode(await utf8.decoder.bind(request).join()), {
        'leadId': 'lead 1',
        'requestId': 'cleanup-once',
        'taskIds': ['worktree/with space'],
      });
      return reply(request, 200, {
        'version': 1,
        'items': [
          {...item, 'taskId': outputId, 'outcome': 'removed'},
        ],
      });
    };
    final preview = (await client.collaborationCleanupPreview('lead 1'))!.single;
    expect(preview.evaluation, 'removable');
    Future<CollaborationCleanupResult?> remove() =>
        client.cleanupCollaborationWorkspaces('lead 1', requestId: 'cleanup-once', taskIds: [preview.taskId]);
    expect((await remove())!.items.single.outcome, 'removed');
    outputId = 'unexpected';
    await expectLater(remove(), throwsA(isA<DshProtocolException>()));
  });

  test('a mutation must acknowledge the addressed task', () async {
    handle = (request) => reply(request, 200, {'version': 1, 'task': task});
    await expectLater(
      client.updateCollaborationTask('lead', 'other', action: 'complete', requestId: 'once'),
      throwsA(isA<DshProtocolException>()),
    );
  });
}
