// [custom:remote-agents]
// Protocol & wire-schema regression tests for CodexRemoteAdapter and AgyAcpAdapter
// matching ds-harness-remote v0.6.9 strict Zod schemas.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/remote_agents/agy_acp_adapter.dart';
import 'package:dsh_app/remote_agents/codex_remote_adapter.dart';
import 'package:dsh_app/remote_agents/remote_agent_models.dart';
import 'package:dsh_app/remote_agents/remote_agent_state.dart';
import 'package:dsh_app/remote_agents/remote_agent_uuid.dart';
import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final RegExp _uuidV4Pattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

typedef RpcHandler = FutureOr<Object?> Function(String method, Object? params);

class _FakeRemoteRpcClient implements RemoteRpcClient {
  _FakeRemoteRpcClient(this._handler);

  final RpcHandler _handler;
  final List<({String method, Object? params})> calls = [];
  final StreamController<RemoteEvent> _events = StreamController.broadcast(sync: true);
  final Completer<SecureChannelClosed> _done = Completer();

  void emit(RemoteEvent event) => _events.add(event);

  @override
  Stream<RemoteEvent> get events => _events.stream;

  @override
  Future<SecureChannelClosed> get done => _done.future;

  @override
  bool get isClosed => _done.isCompleted;

  @override
  Duration get defaultTimeout => const Duration(seconds: 35);

  @override
  Duration get sinceInbound => Duration.zero;

  @override
  SecureChannel get channel => throw UnimplementedError();

  @override
  Future<Object?> call(String method, Object? params, {Duration? timeout}) async {
    calls.add((method: method, params: params));
    return await _handler(method, params);
  }

  @override
  Future<void> close() async {
    if (!_done.isCompleted) {
      _done.complete(const SecureChannelClosed('CLIENT_CLOSED', 'closed', retryable: false));
    }
    await _events.close();
  }
}

void main() {
  group('generateRemoteUuidV4', () {
    test('produces strict RFC 4122 UUID v4 strings required by z.string().uuid()', () {
      final seen = <String>{};
      for (var i = 0; i < 64; i++) {
        final id = generateRemoteUuidV4();
        expect(_uuidV4Pattern.hasMatch(id), isTrue, reason: 'Invalid UUID v4: $id');
        expect(seen.add(id), isTrue, reason: 'Duplicate UUID: $id');
      }
    });
  });

  group('CodexRemoteAdapter protocol compliance', () {
    test('loadCatalog parses sanitizeProject roots[0].path and thread/list data', () async {
      final rpc = _FakeRemoteRpcClient((method, params) {
        expect(method, 'codex.app.call');
        final env = params! as Map<String, Object?>;
        if (env['method'] == 'project/list') {
          expect(env['params'], isEmpty);
          return {
            'data': [
              {
                'id': 'proj-1',
                'name': 'Demo Repo',
                'roots': [
                  {'path': r'D:\Projects\demo-repo'},
                ],
                'updatedAt': 1796640000,
              },
            ],
            'nextCursor': null,
          };
        }
        if (env['method'] == 'thread/list') {
          expect(env['params'], {'limit': 100});
          return {
            'data': [
              {
                'id': '01a25051-818b-7751-bfdb-c0523b4b894c',
                'name': '优化团日答辩PPT',
                'cwd': r'D:\Documents\Codex\ppt',
                'createdAt': 1796643851,
                'updatedAt': 1796643852,
                'status': {'type': 'notLoaded'},
              },
            ],
            'nextCursor': null,
          };
        }
        fail('Unexpected codex method: ${env['method']}');
      });

      final catalog = await CodexRemoteAdapter(rpc).loadCatalog();
      expect(catalog.workspaces.map((w) => w.path), containsAll([r'D:\Projects\demo-repo', r'D:\Documents\Codex\ppt']));
      expect(catalog.workspaces.firstWhere((w) => w.path == r'D:\Projects\demo-repo').name, 'Demo Repo');
      expect(catalog.conversations, hasLength(1));
      expect(catalog.conversations.first.title, '优化团日答辩PPT');
    });

    test('loadHistory sends UUID v4 transferId, decodes chunked response, and parses all item types', () async {
      final responsePayload = {
        'thread': {
          'id': 'thread-123',
          'name': 'Test Thread',
          'cwd': r'D:\work',
          'status': {'type': 'active'},
          'turns': [
            {
              'id': 'turn-1',
              'status': 'inProgress',
              'items': [
                {
                  'type': 'userMessage',
                  'id': 'u1',
                  'content': [
                    {'type': 'text', 'text': 'hello codex'},
                  ],
                },
                {
                  'type': 'reasoning',
                  'id': 'r1',
                  'summary': ['thinking step'],
                },
                {
                  'type': 'commandExecution',
                  'id': 'c1',
                  'command': ['git', 'status'],
                  'aggregatedOutput': 'clean',
                  'status': 'completed',
                },
                {
                  'type': 'mcpToolCall',
                  'id': 'm1',
                  'server': 'fs',
                  'tool': 'read_file',
                  'result': {'text': 'file body'},
                  'status': 'completed',
                },
                {
                  'type': 'imageView',
                  'id': 'img1',
                  'path': r'C:\tmp\preview.png',
                  'status': 'completed',
                },
                {
                  'type': 'agentMessage',
                  'id': 'a1',
                  'text': 'All done!',
                },
              ],
            },
          ],
        },
      };
      final responseBytes = utf8.encode(jsonEncode(responsePayload));
      String? openedTransferId;
      final uploadedChunks = <int>[];

      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        switch (method) {
          case 'codex.app.transfer.open':
            final tid = p['transferId'] as String;
            expect(_uuidV4Pattern.hasMatch(tid), isTrue, reason: 'transferId must be UUID v4');
            expect(p.keys.toSet(), {'transferId', 'totalBytes', 'totalChunks'});
            openedTransferId = tid;
            return {'opened': true, 'transferId': tid};
          case 'codex.app.transfer.chunk':
            expect(p['transferId'], openedTransferId);
            expect(p.keys.toSet(), {'transferId', 'index', 'data'});
            uploadedChunks.addAll(base64Decode(p['data'] as String));
            return {'accepted': true, 'transferId': openedTransferId, 'index': p['index']};
          case 'codex.app.transfer.commit':
            expect(p, {'transferId': openedTransferId});
            final decodedEnvelope = jsonDecode(utf8.decode(uploadedChunks)) as Map<String, Object?>;
            expect(decodedEnvelope['method'], 'thread/read');
            expect(decodedEnvelope['params'], {'threadId': 'thread-123', 'includeTurns': true});
            return {
              'kind': 'chunked',
              'transferId': openedTransferId,
              'totalBytes': responseBytes.length,
              'totalChunks': 1,
            };
          case 'codex.app.transfer.read':
            expect(p, {'transferId': openedTransferId, 'index': 0});
            return {
              'transferId': openedTransferId,
              'index': 0,
              'data': base64Encode(responseBytes),
            };
          case 'codex.app.transfer.close':
            expect(p, {'transferId': openedTransferId});
            return {'closed': true};
          default:
            fail('Unexpected RPC method: $method');
        }
      });

      final history = await CodexRemoteAdapter(rpc).loadHistory('thread-123');
      expect(history.activeTurnId, 'turn-1');
      expect(history.entries, hasLength(2));
      expect(history.entries[0].role, RemoteMessageRole.user);
      expect(history.entries[0].text, 'hello codex');
      expect(history.entries[1].role, RemoteMessageRole.assistant);
      expect(history.entries[1].reasoning, 'thinking step');
      expect(history.entries[1].text, 'All done!');
      expect(history.entries[1].tools.map((t) => t.name), [
        '命令: git status',
        'MCP: fs/read_file',
        '查看图片: preview.png',
      ]);
    });

    test('sendPrompt resumes thread first and turn/interrupt skips call when turnId is missing', () async {
      final rpc = _FakeRemoteRpcClient((method, params) {
        final env = params! as Map<String, Object?>;
        if (env['method'] == 'thread/resume') {
          expect(env['params'], {'threadId': 't-1'});
          return {'thread': {'id': 't-1'}};
        }
        if (env['method'] == 'turn/start') {
          expect(env['params'], {
            'threadId': 't-1',
            'input': [
              {'type': 'text', 'text': 'hi'},
            ],
          });
          return {'turn': {'id': 'turn-99'}};
        }
        if (env['method'] == 'turn/interrupt') {
          expect(env['params'], {'threadId': 't-1', 'turnId': 'turn-99'});
          return {};
        }
        fail('Unexpected call: $env');
      });

      final adapter = CodexRemoteAdapter(rpc);
      final turnId = await adapter.sendPrompt('t-1', 'hi');
      expect(turnId, 'turn-99');

      // Missing turnId must NOT send invalid `turn/interrupt` RPC.
      expect(await adapter.interrupt('t-1', turnId: null), isFalse);
      expect(await adapter.interrupt('t-1', turnId: ''), isFalse);
      expect(rpc.calls.length, 2);

      // Present turnId sends valid strict `turn/interrupt`.
      expect(await adapter.interrupt('t-1', turnId: 'turn-99'), isTrue);
      expect(rpc.calls.length, 3);
    });
  });

  group('AgyAcpAdapter protocol compliance', () {
    test('loadHistory sends UUID v4 transferId and unwraps wrapped {type: "event", event: {...}} records', () async {
      String? openedTransferId;
      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        switch (method) {
          case 'agent.acp.transfer.open':
            final tid = p['transferId'] as String;
            expect(_uuidV4Pattern.hasMatch(tid), isTrue, reason: 'ACP transferId must be UUID v4');
            openedTransferId = tid;
            return {'opened': true, 'transferId': tid};
          case 'agent.acp.transfer.chunk':
            expect(p['transferId'], openedTransferId);
            return {'accepted': true, 'transferId': openedTransferId, 'index': p['index']};
          case 'agent.acp.transfer.commit':
            expect(p, {'transferId': openedTransferId});
            return {
              'kind': 'inline',
              'response': {
                'running': false,
                'events': [
                  {
                    'type': 'event',
                    'event': {
                      'type': 'turn/start',
                      'seq': 0,
                      'time': 0,
                      'data': {'turn': 1},
                    },
                  },
                  {
                    'type': 'event',
                    'event': {
                      'type': 'user/message',
                      'seq': 1,
                      'time': 1000,
                      'data': {
                        'id': 'antigravity-history:s1:1',
                        'role': 'user',
                        'content': [
                          {'type': 'text', 'text': '缓存命中什么意思'},
                        ],
                        'source': {'kind': 'user'},
                      },
                    },
                  },
                  {
                    'type': 'event',
                    'event': {
                      'type': 'tool/call',
                      'seq': 2,
                      'time': 1001,
                      'data': {
                        'turn': 1,
                        'step': 1,
                        'callId': 'call-1',
                        'name': 'search_web',
                        'arguments': '{"q":"cache hit"}',
                      },
                    },
                  },
                  {
                    'type': 'event',
                    'event': {
                      'type': 'tool/result',
                      'seq': 3,
                      'time': 1002,
                      'data': {
                        'turn': 1,
                        'step': 1,
                        'message': {
                          'id': 'antigravity-history:s1:3',
                          'role': 'user',
                          'source': {'kind': 'tool', 'callId': 'call-1'},
                          'content': [
                            {
                              'type': 'tool-result',
                              'toolCallId': 'call-1',
                              'content': [
                                {'type': 'text', 'text': 'Cache hit definition'},
                              ],
                            },
                          ],
                        },
                      },
                    },
                  },
                  {
                    'type': 'event',
                    'event': {
                      'type': 'assistant/message',
                      'seq': 4,
                      'time': 1003,
                      'data': {
                        'turn': 1,
                        'step': 1,
                        'message': {
                          'id': 'antigravity-history:s1:4',
                          'role': 'assistant',
                          'content': [
                            {'type': 'reasoning', 'text': '解释缓存命中概念'},
                            {'type': 'text', 'text': '缓存命中是指直接从高速缓存读取数据。'},
                          ],
                        },
                        'stream': <Object>[],
                      },
                    },
                  },
                ],
              },
            };
          case 'agent.acp.transfer.close':
            return {'closed': true};
          default:
            fail('Unexpected ACP method: $method');
        }
      });

      final history = await AgyAcpAdapter(rpc).loadHistory('s1');
      expect(history.running, isFalse);
      expect(history.entries, hasLength(2));
      expect(history.entries[0].role, RemoteMessageRole.user);
      expect(history.entries[0].text, '缓存命中什么意思');
      expect(history.entries[1].role, RemoteMessageRole.assistant);
      expect(history.entries[1].reasoning, '解释缓存命中概念');
      expect(history.entries[1].text, '缓存命中是指直接从高速缓存读取数据。');
      expect(history.entries[1].tools, hasLength(1));
      expect(history.entries[1].tools.first.name, 'search_web');
      expect(history.entries[1].tools.first.output, 'Cache hit definition');
    });

    test('loadSession omits forbidden cwd and sendPrompt returns inProgress=true without premature completion', () async {
      final rpc = _FakeRemoteRpcClient((method, params) {
        expect(method, 'agent.acp.call');
        final env = params! as Map<String, Object?>;
        if (env['method'] == 'session/load') {
          expect(env['params'], {'sessionId': 'sess-1', 'backend': 'antigravity'});
          return {'sessionId': 'sess-1'};
        }
        if (env['method'] == 'session/prompt') {
          expect(env['params'], {
            'sessionId': 'sess-1',
            'backend': 'antigravity',
            'prompt': [
              {'type': 'text', 'text': '你好'},
            ],
          });
          return {'accepted': true, 'stopReason': 'in_progress', 'turnId': 'turn-acp-1'};
        }
        fail('Unexpected ACP call: $env');
      });

      final adapter = AgyAcpAdapter(rpc);
      await adapter.loadSession('sess-1');
      final res = await adapter.sendPrompt('sess-1', '你好');
      expect(res.inProgress, isTrue);
      expect(res.turnId, 'turn-acp-1');
      expect(res.stopReason, 'in_progress');
    });

    test('subscribe matches streamId, session:<id>, and nested frame.params.sessionId', () async {
      final rpc = _FakeRemoteRpcClient((method, params) {
        if (method == 'agent.acp.stream.open') {
          final p = params! as Map<String, Object?>;
          expect(_uuidV4Pattern.hasMatch(p['streamId'] as String), isTrue);
          expect(p['sessionId'], 'sess-abc');
          return {'opened': true};
        }
        if (method == 'agent.acp.stream.close') return {'closed': true};
        fail('Unexpected method: $method');
      });

      final received = <Map<String, Object?>>[];
      final handle = await AgyAcpAdapter(rpc).subscribe(
        'sess-abc',
        onFrame: received.add,
      );

      rpc.emit(RemoteEvent('agent.acp.frame', {'streamId': handle.streamId, 'frame': {'method': 'm1'}}));
      rpc.emit(RemoteEvent('agent.acp.frame', {'streamId': 'session:sess-abc', 'frame': {'method': 'm2'}}));
      rpc.emit(RemoteEvent('agent.acp.frame', {
        'streamId': 'other',
        'frame': {'method': 'session/update', 'params': {'sessionId': 'sess-abc'}},
      }));
      rpc.emit(RemoteEvent('agent.acp.frame', {
        'streamId': 'other',
        'frame': {'method': 'session/update', 'params': {'sessionId': 'different-session'}},
      }));

      expect(received, hasLength(3));
      await handle.close();
    });
  });

  group('RemoteAgentChatController end-to-end streaming reducers', () {
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
    });

    ProviderContainer makeContainer(_FakeRemoteRpcClient rpc) {
      return ProviderContainer(
        overrides: [
          remoteAgentCarrierProvider.overrideWithValue(null),
          remoteAgentHostSessionProvider.overrideWith((_) => Stream<RemoteHostSession?>.value(null)),
          remoteAgentRpcProvider.overrideWithValue(rpc),
          remoteAgentCapabilitiesProvider.overrideWithValue(
            const RemoteAgentCapabilities(codex: true, antigravity: true),
          ),
        ],
      );
    }

    test('Antigravity keeps streaming until prompt_completed and replays catchUp if live stream missed chunks', () async {
      String? openedStreamId;
      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        if (method == 'agent.acp.transfer.open') return {'opened': true, 'transferId': p['transferId']};
        if (method == 'agent.acp.transfer.chunk') return {'accepted': true};
        if (method == 'agent.acp.transfer.commit') {
          return {'kind': 'inline', 'response': {'events': <Object>[], 'running': false}};
        }
        if (method == 'agent.acp.transfer.close') return {'closed': true};
        if (method == 'agent.acp.stream.open') {
          openedStreamId = p['streamId'] as String;
          return {'opened': true};
        }
        if (method == 'agent.acp.stream.close') return {'closed': true};
        if (method == 'agent.acp.call') {
          final innerMethod = p['method'] as String;
          if (innerMethod == 'session/prompt') {
            return {'accepted': true, 'stopReason': 'in_progress', 'turnId': 'turn-1'};
          }
        }
        fail('Unexpected RPC: $method $params');
      });

      final container = makeContainer(rpc);
      addTearDown(container.dispose);

      container.read(remoteAgentBackendProvider.notifier).select(RemoteAgentKind.antigravity);
      final chatNotifier = container.read(remoteAgentChatProvider.notifier);
      await chatNotifier.openConversation(
        const RemoteAgentConversation(id: 'agy-1', kind: RemoteAgentKind.antigravity, title: 'Desktop Chat'),
      );
      expect(openedStreamId, isNotNull);

      await chatNotifier.sendMessage('解释一下');
      // Must STILL be streaming while background prompt runs!
      expect(container.read(remoteAgentChatProvider).streaming, isTrue);
      expect(container.read(remoteAgentChatProvider).activeTurnId, 'turn-1');

      // Deliver terminal frame with catchUp (simulating missed live chunks).
      rpc.emit(
        RemoteEvent('agent.acp.frame', {
          'streamId': openedStreamId,
          'frame': {
            'method': 'session/update',
            'params': {
              'sessionId': 'agy-1',
              'update': {
                'sessionUpdate': 'prompt_completed',
                'stopReason': 'end_turn',
                'catchUp': [
                  {
                    'method': 'session/update',
                    'params': {
                      'sessionId': 'agy-1',
                      'update': {
                        'sessionUpdate': 'agent_thought_chunk',
                        'content': {'type': 'text', 'text': '先思考'},
                      },
                    },
                  },
                  {
                    'method': 'session/update',
                    'params': {
                      'sessionId': 'agy-1',
                      'update': {
                        'sessionUpdate': 'agent_message_chunk',
                        'content': {'type': 'text', 'text': '这是完整回复。'},
                      },
                    },
                  },
                ],
              },
            },
          },
        }),
      );

      final finalState = container.read(remoteAgentChatProvider);
      expect(finalState.streaming, isFalse);
      expect(finalState.entries, hasLength(2));
      expect(finalState.entries.last.reasoning, '先思考');
      expect(finalState.entries.last.text, '这是完整回复。');
    });

    test('Codex multi-agentMessage turn preserves earlier paragraphs instead of overwriting', () async {
      String? openedStreamId;
      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        if (method == 'codex.app.transfer.open') return {'opened': true, 'transferId': p['transferId']};
        if (method == 'codex.app.transfer.chunk') return {'accepted': true};
        if (method == 'codex.app.transfer.commit') {
          return {
            'kind': 'inline',
            'response': {'thread': {'id': 'cx-1', 'name': 'Codex', 'turns': <Object>[]}},
          };
        }
        if (method == 'codex.app.transfer.close') return {'closed': true};
        if (method == 'codex.app.stream.open') {
          openedStreamId = p['streamId'] as String;
          return {'opened': true};
        }
        if (method == 'codex.app.stream.close') return {'closed': true};
        if (method == 'codex.app.call') {
          if (p['method'] == 'thread/resume') return {'thread': {'id': 'cx-1'}};
          if (p['method'] == 'turn/start') return {'turn': {'id': 'turn-cx-1'}};
        }
        fail('Unexpected RPC: $method $params');
      });

      final container = makeContainer(rpc);
      addTearDown(container.dispose);

      container.read(remoteAgentBackendProvider.notifier).select(RemoteAgentKind.codex);
      final chatNotifier = container.read(remoteAgentChatProvider.notifier);
      await chatNotifier.openConversation(
        const RemoteAgentConversation(id: 'cx-1', kind: RemoteAgentKind.codex, title: 'Codex'),
      );
      await chatNotifier.sendMessage('run checks');

      void sendFrame(String method, Map<String, Object?> params) {
        rpc.emit(RemoteEvent('codex.app.frame', {
          'streamId': openedStreamId,
          'frame': {'method': method, 'params': params},
        }));
      }

      sendFrame('item/started', {'item': {'type': 'agentMessage', 'id': 'a1'}});
      sendFrame('item/agentMessage/delta', {'delta': 'First step done.'});
      sendFrame('item/completed', {'item': {'type': 'agentMessage', 'id': 'a1', 'text': 'First step done.'}});
      sendFrame('item/started', {'item': {'type': 'agentMessage', 'id': 'a2'}});
      sendFrame('item/agentMessage/delta', {'delta': 'Final summary.'});
      sendFrame('item/completed', {'item': {'type': 'agentMessage', 'id': 'a2', 'text': 'Final summary.'}});
      sendFrame('turn/completed', {});

      final finalState = container.read(remoteAgentChatProvider);
      expect(finalState.streaming, isFalse);
      expect(finalState.entries.last.text, 'First step done.\n\nFinal summary.');
    });
  });
}
