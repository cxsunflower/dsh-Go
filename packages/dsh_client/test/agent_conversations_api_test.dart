import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

void main() {
  late HttpServer server;
  late DshClient client;
  late Future<void> Function(HttpRequest request) serve;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final authority = '127.0.0.1:${server.port}';
    client = DshClient(
      DshConnection(
        Uri.http(authority, '/'),
        cookie: DshCookie(name: 'dsh-auth-test', value: 'fixture', authority: authority),
      ),
    );
    server.listen((req) => serve(req));
  });
  tearDown(() async {
    await client.close();
    await server.close(force: true);
  });

  Future<void> reply(HttpRequest request, int status, Object data) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(data));
    await request.response.close();
  }

  const row = {
    'id': 'opaque/id',
    'agent': 'claude',
    'title': 'Original prompt',
    'cwd': '/qa/mobile work',
    'status': 'running',
    'updatedAt': '2026-11-21T04:00:00Z',
    'nativeId': 'native',
    'ownerSessionId': 'owner',
    'terminalId': 'pty',
    'canResume': true,
  };
  test('first prompt is verbatim and exact conversation is resumed without sending another prompt', () async {
    final calls = <Map<String, dynamic>>[];
    serve = (request) async {
      expect(request.headers.value('cookie'), 'dsh-auth-test=fixture');
      expect(request.uri.path, '/dsh-go/v1/agent-conversations');
      calls.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>);
      return reply(request, 200, {'version': 1, 'conversation': row});
    };
    final created = await client.createAgentConversation(
      requestId: 'first',
      agent: 'claude',
      cwd: '/qa/mobile work',
      model: 'route-a',
      prompt: '  原样\n第二行',
    );
    final resumed = await client.resumeAgentConversation(created.id, requestId: 'second', surface: 'cli');
    expect(calls, [
      {
        'op': 'create',
        'requestId': 'first',
        'agent': 'claude',
        'cwd': '/qa/mobile work',
        'model': 'route-a',
        'surface': 'chat',
        'prompt': '  原样\n第二行',
      },
      {'op': 'resume', 'requestId': 'second', 'surface': 'cli', 'id': 'opaque/id'},
    ]);
    expect(resumed.terminalId, created.terminalId);
    expect(AgentConversation.fromJson(created.toJson()).nativeId, 'native');
    await expectLater(
      client.resumeAgentConversation('wrong-id', requestId: 'third'),
      throwsA(isA<DshProtocolException>()),
    );
  });

  test('history preserves opaque ids, cursor and provider store filters', () async {
    serve = (request) async {
      expect(request.uri.queryParameters, {'scope': 'all', 'query': 'a & b', 'agent': 'claude', 'cursor': 'a/b'});
      return reply(request, 200, {
        'version': 1,
        'conversations': [row],
        'nextCursor': 'b/c',
      });
    };
    final page = await client.agentConversationHistory(scope: 'all', query: 'a & b', agent: 'claude', cursor: 'a/b');
    expect(page.conversations.single.ownerSessionId, 'owner');
    expect(page.nextCursor, 'b/c');
  });

  test('vendor settings use the addressed host and retain explicit CLI enablement', () async {
    const settings = {
      'defaultAgentId': 'gemini',
      'defaultSurface': 'chat',
      'vendors': {
        'gemini': {'enabled': true, 'surface': 'cli', 'permissionMode': 'plan'},
        'claude': {'enabled': false, 'surface': 'chat', 'permissionMode': 'default'},
      },
    };
    final calls = <String>[];
    serve = (request) async {
      expect(request.headers.value('cookie'), 'dsh-auth-test=fixture');
      expect(request.uri.path, '/dsh-go/v1/agent-conversations/settings');
      calls.add(request.method);
      if (request.method == 'POST') {
        expect(jsonDecode(await utf8.decoder.bind(request).join()), settings);
      }
      return reply(request, 200, {'version': 1, 'settings': settings});
    };
    final preferences = (await client.agentVendorSettings())!;
    expect(preferences.defaultAgentId, 'gemini');
    expect(preferences.vendors['gemini']?.permissionMode, 'plan');
    expect((await client.saveAgentVendorSettings(preferences))?.toJson(), settings);
    expect(calls, ['GET', 'POST']);
  });

  test('capability probe distinguishes missing route from failed authentication', () async {
    serve = (r) => reply(r, 404, {
      'error': {'code': 'route-not-found'},
    });
    expect(await client.agentConversationCatalog(), isNull);
    serve = (r) => reply(r, 403, {
      'error': {'code': 'forbidden', 'message': 'Denied'},
    });
    await expectLater(
      client.agentConversationCatalog(),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'forbidden')),
    );
  });

  test('CLI management reads host capability and sends only vendor and action', () async {
    serve = (r) => reply(r, 200, {
      'version': 1,
      'agents': [
        {'id': 'dsh', 'chat': true},
        {
          'id': 'codex',
          'cli': true,
          'cliManagement': {
            'managed': true,
            'version': '1.2.3',
            'actions': ['update', 'uninstall', 'unknown-future-action'],
          },
        },
      ],
    });
    final catalog = (await client.agentConversationCatalog())!;
    expect(catalog.first.cliManagement, isNull);
    final management = catalog.last.cliManagement!;
    expect(management.managed, isTrue);
    expect(management.version, '1.2.3');
    expect(management.actions, {AgentCliAction.update, AgentCliAction.uninstall});
    serve = (request) async {
      expect(request.headers.value('cookie'), 'dsh-auth-test=fixture');
      expect(request.uri.path, '/dsh-go/v1/agent-conversations/cli');
      expect(request.method, 'POST');
      expect(jsonDecode(await utf8.decoder.bind(request).join()), {'agent': 'codex', 'action': 'update'});
      return reply(request, 200, {'version': 1, 'agent': 'codex'});
    };
    await client.manageAgentCli('codex', AgentCliAction.update);
  });
}
