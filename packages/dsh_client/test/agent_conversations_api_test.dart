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
    expect(page.conversations.single.pinned, isFalse);
    expect(page.conversations.single.archived, isFalse);
    expect(page.conversations.single.customTitle, isNull);
    expect(page.nextCursor, 'b/c');
  });

  test('external metadata update preserves explicit false and returns the canonical host row', () async {
    serve = (request) async {
      expect(request.method, 'POST');
      expect(request.uri.path, '/dsh-go/v1/agent-conversations');
      expect(request.headers.contentType?.mimeType, 'application/json');
      expect(jsonDecode(await utf8.decoder.bind(request).join()), {
        'op': 'update',
        'id': 'old-alias',
        'requestId': 'edit-1',
        'title': 'claude',
        'pinned': false,
        'archived': false,
      });
      return reply(request, 200, {
        'version': 1,
        'conversation': {...row, 'title': 'claude', 'customTitle': 'claude', 'pinned': false, 'archived': false},
      });
    };
    final updated = await client.updateAgentConversation(
      'old-alias',
      title: 'claude',
      pinned: false,
      archived: false,
      requestId: 'edit-1',
    );
    expect(updated.id, 'opaque/id');
    expect(updated.title, 'claude');
    expect(updated.customTitle, 'claude');
    expect(updated.pinned, isFalse);
    expect(updated.archived, isFalse);
    expect(AgentConversation.fromJson(updated.toJson()).customTitle, 'claude');
  });

  test('archived history sends an explicit filter and requires host acknowledgement', () async {
    serve = (request) {
      expect(request.uri.queryParameters, {'scope': 'all', 'archived': 'true', 'cursor': 'archive/cursor'});
      return reply(request, 200, {
        'version': 1,
        'archived': true,
        'conversations': [
          {...row, 'pinned': true, 'archived': true, 'canResume': false},
        ],
        'nextCursor': null,
      });
    };
    final page = await client.agentConversations(scope: 'all', archived: true, cursor: 'archive/cursor');
    final archived = AgentConversation.fromJson(page.conversations.single.toJson());
    expect(archived.pinned, isTrue);
    expect(archived.archived, isTrue);
    expect(archived.canResume, isFalse);

    serve = (request) => reply(request, 200, {
      'version': 1,
      'conversations': [row],
    });
    await expectLater(
      client.agentConversationHistory(archived: true),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'agent-conversation-management-unavailable')),
    );
  });

  test('archive propagates the host refusal while omitting fields that did not change', () async {
    serve = (request) async {
      expect(jsonDecode(await utf8.decoder.bind(request).join()), {
        'op': 'update',
        'id': 'opaque/id',
        'requestId': 'archive-active',
        'archived': true,
      });
      return reply(request, 409, {
        'error': {'code': 'conversation-active', 'message': 'Stop active work before archiving this conversation'},
      });
    };
    await expectLater(
      client.updateAgentConversation('opaque/id', archived: true, requestId: 'archive-active'),
      throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'conversation-active')),
    );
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
