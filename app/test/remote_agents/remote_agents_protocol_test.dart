// [custom:remote-agents]
// Comprehensive protocol, wire-schema, caching, multi-backend, model/mode,
// workspace-files, and controller regression tests matching ds-harness-remote v0.6.9.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/remote_agents/agy_acp_adapter.dart';
import 'package:dsh_app/remote_agents/codex_remote_adapter.dart';
import 'package:dsh_app/remote_agents/local_codex_bridge.dart';
import 'package:dsh_app/remote_agents/remote_agent_cache.dart';
import 'package:dsh_app/remote_agents/remote_agent_models.dart';
import 'package:dsh_app/remote_agents/remote_agent_state.dart';
import 'package:dsh_app/remote_agents/remote_agent_upload.dart';
import 'package:dsh_app/remote_agents/remote_agent_uuid.dart';
import 'package:dsh_app/remote_agents/ui/remote_agent_chat_widgets.dart' show splitRemoteToolLabel;
import 'package:dsh_app/state/attachments.dart' show DraftAttachment;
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
  group('generateRemoteUuidV4 & helpers', () {
    test('produces strict RFC 4122 UUID v4 strings required by z.string().uuid()', () {
      final seen = <String>{};
      for (var i = 0; i < 64; i++) {
        final id = generateRemoteUuidV4();
        expect(_uuidV4Pattern.hasMatch(id), isTrue, reason: 'Invalid UUID v4: $id');
        expect(seen.add(id), isTrue, reason: 'Duplicate UUID: $id');
      }
    });

    test('RemoteAgentCapabilities discovers and orders Antigravity Desktop, AGY CLI, and custom accounts', () {
      final caps = RemoteAgentCapabilities.fromHostSession(
        capabilities: const [
          'codex.appserver.v1',
          'agent.acp.agy-acc2.v1',
          'agent.acp.agy-cli.v1',
          'agent.acp.antigravity.v1',
          'agent.acp.claude.v1',
          'agent.acp.history.page.v1',
        ],
        workspaceTypes: const [
          {'id': 'codex', 'available': true},
          {'id': 'antigravity', 'available': true},
          {'id': 'agy-cli', 'available': true},
          {'id': 'agy-acc2', 'available': true},
        ],
      );
      expect(caps.codex, isTrue);
      expect(caps.antigravity, isTrue);
      expect(caps.acpHistoryPage, isTrue);
      expect(caps.agyBackends.map((b) => b.id).toList(), ['antigravity', 'agy-cli', 'agy-acc2']);
      expect(caps.agyBackends.map((b) => b.label).toList(), ['桌面端', 'AGY CLI', 'AGY·acc2']);
      expect(caps.defaultAgyBackendId, 'antigravity');
    });

    test('extractRemoteFilePaths extracts Windows, file://, and code-span paths while ignoring web URLs', () {
      const sample = '''
Check [notes](file:///C:/Users/azure/notes.md#L10), edit `app/lib/main.dart:42` and
C:\\Projects\\demo\\report.pdf, and ignore https://example.com/foo/bar.png.
''';
      final paths = extractRemoteFilePaths(sample);
      expect(paths, containsAll(['C:/Users/azure/notes.md', r'C:\Projects\demo\report.pdf', 'app/lib/main.dart']));
      expect(paths.any((p) => p.contains('example.com')), isFalse);
    });
  });

  group('CodexRemoteAdapter protocol compliance', () {
    test('loadCatalog runs project/list and thread/list and parses roots[0].path', () async {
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

    test('loadHistory uses 1-RTT dsh/sessionHistory with previewHistory=true, parses preview tool detail & pagination', () async {
      final rpc = _FakeRemoteRpcClient((method, params) {
        expect(method, 'codex.app.call');
        final env = params! as Map<String, Object?>;
        if (env['method'] == 'dsh/sessionHistory') {
          expect(env['previewHistory'], isTrue);
          expect(env['params'], {'threadId': 't-fast', 'maxMessages': 30});
          return {
            'header': {'id': 'codex:t-fast', 'model': 'gpt-6.2-sol', 'reasoningEffort': 'high'},
            'cursor': 20,
            'nextTurn': 2,
            'hasMore': true,
            'activeTurnId': null,
            'permissionPreset': 'workspace-write',
            'records': [
              {
                'type': 'event',
                'event': {
                  'type': 'user/message',
                  'seq': 10,
                  'time': 1000,
                  'data': {
                    'id': 'u10',
                    'role': 'user',
                    'content': [
                      {'type': 'text', 'text': 'check `src/app.ts`'},
                    ],
                  },
                },
              },
              {
                'type': 'event',
                'event': {
                  'type': 'tool/call',
                  'seq': 11,
                  'time': 1001,
                  'data': {
                    'callId': 'c11',
                    'name': 'codex.command',
                    'arguments': '{"command":["npm","test"]}',
                  },
                },
              },
              {
                'type': 'event',
                'event': {
                  'type': 'tool/result',
                  'seq': 12,
                  'time': 1002,
                  'data': {
                    'message': {
                      'source': {'kind': 'tool', 'callId': 'c11'},
                      'content': [
                        {'type': 'text', 'text': 'Expand to load tool output'},
                      ],
                    },
                    'remoteDetail': {'threadId': 't-fast', 'detailId': 'det-99'},
                  },
                },
              },
              {
                'type': 'event',
                'event': {
                  'type': 'assistant/message',
                  'seq': 13,
                  'time': 1003,
                  'data': {
                    'message': {
                      'id': 'a13',
                      'role': 'assistant',
                      'content': [
                        {'type': 'reasoning', 'text': 'checking output'},
                        {'type': 'text', 'text': 'All green in `src/app.ts`.'},
                      ],
                    },
                  },
                },
              },
            ],
          };
        }
        if (env['method'] == 'dsh/historyDetail') {
          expect(env['params'], {'threadId': 't-fast', 'detailId': 'det-99'});
          return {
            'type': 'event',
            'event': {
              'type': 'tool/result',
              'seq': 12,
              'data': {
                'message': {
                  'content': [
                    {
                      'type': 'tool-result',
                      'toolCallId': 'c11',
                      'content': [
                        {'type': 'text', 'text': 'FULL TEST LOG 12345'},
                      ],
                    },
                  ],
                },
              },
            },
          };
        }
        fail('Unexpected call: $env');
      });

      final adapter = CodexRemoteAdapter(rpc);
      final page = await adapter.loadHistory('t-fast');
      expect(rpc.calls, hasLength(1), reason: 'Should complete in 1 RTT without chunked transfer');
      expect(page.hasMore, isTrue);
      expect(page.oldestSeq, 10);
      expect(page.model, 'gpt-6.2-sol');
      expect(page.reasoningEffort, 'high');
      expect(page.permissionPreset, 'workspace-write');
      expect(page.entries, hasLength(2));
      expect(page.entries[0].filePaths, contains('src/app.ts'));
      expect(page.entries[1].tools.single.name, '命令: npm test');
      expect(page.entries[1].tools.single.remoteDetailId, 'det-99');

      final expanded = await adapter.loadHistoryDetail('t-fast', 'det-99');
      expect(expanded, 'FULL TEST LOG 12345');
    });

    test('loadHistory falls back to legacy thread/read UUID chunked transfer when dsh/sessionHistory is unsupported', () async {
      final responsePayload = {
        'thread': {
          'id': 'thread-123',
          'name': 'Legacy Thread',
          'cwd': r'D:\work',
          'status': {'type': 'active'},
          'turns': [
            {
              'id': 'turn-1',
              'status': 'inProgress',
              'items': [
                {'type': 'userMessage', 'id': 'u1', 'content': [{'type': 'text', 'text': 'hello codex'}]},
                {'type': 'agentMessage', 'id': 'a1', 'text': 'All done!'},
              ],
            },
          ],
        },
      };
      final responseBytes = utf8.encode(jsonEncode(responsePayload));
      String? openedTransferId;

      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        if (method == 'codex.app.call' && p['method'] == 'dsh/sessionHistory') {
          throw const RemoteRpcException('METHOD_NOT_ALLOWED', 'not supported');
        }
        switch (method) {
          case 'codex.app.transfer.open':
            final tid = p['transferId'] as String;
            expect(_uuidV4Pattern.hasMatch(tid), isTrue);
            openedTransferId = tid;
            return {'opened': true, 'transferId': tid};
          case 'codex.app.transfer.chunk':
            return {'accepted': true, 'transferId': openedTransferId, 'index': p['index']};
          case 'codex.app.transfer.commit':
            return {
              'kind': 'chunked',
              'transferId': openedTransferId,
              'totalBytes': responseBytes.length,
              'totalChunks': 1,
            };
          case 'codex.app.transfer.read':
            return {'transferId': openedTransferId, 'index': 0, 'data': base64Encode(responseBytes)};
          case 'codex.app.transfer.close':
            return {'closed': true};
          default:
            fail('Unexpected RPC method: $method');
        }
      });

      final history = await CodexRemoteAdapter(rpc).loadHistory('thread-123');
      expect(history.activeTurnId, 'turn-1');
      expect(history.entries, hasLength(2));
      expect(history.entries[1].text, 'All done!');
    });

    test('listModels, sendPrompt with model/effort/permissionPreset, rename, archive, and workspaceFiles work', () async {
      final samplePng = Uint8List.fromList([137, 80, 78, 71]);
      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        if (method == 'codex.app.call') {
          switch (p['method']) {
            case 'model/list':
              return {
                'data': [
                  {
                    'id': 'gpt-6.2-sol',
                    'model': 'gpt-6.2-sol',
                    'displayName': 'GPT-6.2 Sol',
                    'isDefault': true,
                    'defaultReasoningEffort': 'medium',
                    'supportedReasoningEfforts': [
                      {'reasoningEffort': 'low', 'description': 'Fast'},
                      {'reasoningEffort': 'high', 'description': 'Deep'},
                    ],
                  },
                ],
              };
            case 'thread/resume':
              expect(p['params'], {'threadId': 't-1', 'model': 'gpt-6.2-sol', 'permissionPreset': 'danger-full-access'});
              return {'thread': {'id': 't-1'}};
            case 'turn/start':
              expect(p['params'], {
                'threadId': 't-1',
                'input': [{'type': 'text', 'text': 'hi'}],
                'model': 'gpt-6.2-sol',
                'effort': 'high',
                'permissionPreset': 'danger-full-access',
              });
              return {'turn': {'id': 'turn-99'}};
            case 'thread/name/set':
              expect(p['params'], {'threadId': 't-1', 'name': 'New Name'});
              return {};
            case 'thread/archive':
              expect(p['params'], {'threadId': 't-1'});
              return {};
            case 'turn/interrupt':
              expect(p['params'], {'threadId': 't-1', 'turnId': 'turn-99'});
              return {};
          }
        }
        if (method == 'harness.remote.call') {
          final endpoint = p['endpoint'] as String;
          final args = ((p['payload'] as Map)['args'] as Map);
          expect(args['workspaceFileScopeId'], 'codex:t-1');
          if (endpoint == 'workspaceFiles/list') {
            return {
              'ok': true,
              'value': {
                'path': '.',
                'entries': [
                  {'name': 'README.md', 'type': 'file', 'size': 42},
                  {'name': 'src', 'type': 'directory'},
                ],
                'truncated': false,
              },
            };
          }
          if (endpoint == 'workspaceFiles/read') {
            expect(args['range'], {'offset': 0, 'limit': 200000});
            return {
              'ok': true,
              'value': {'absolutePath': r'D:\repo\README.md', 'text': '# Hello', 'offset': 0, 'eof': true},
            };
          }
          if (endpoint == 'workspaceFiles/readBytes') {
            return {
              'ok': true,
              'value': {
                'absolutePath': r'D:\repo\shot.png',
                'bytes': samplePng.length,
                'offset': 0,
                'data': base64Encode(samplePng),
                'eof': true,
              },
            };
          }
        }
        fail('Unexpected call: $method $params');
      });

      final adapter = CodexRemoteAdapter(rpc);
      final models = await adapter.listModels();
      expect(models.single.name, 'GPT-6.2 Sol');
      expect(models.single.efforts.map((e) => e.id).toList(), ['low', 'high']);

      final turnId = await adapter.sendPrompt(
        't-1',
        'hi',
        model: 'gpt-6.2-sol',
        effort: 'high',
        permissionPreset: 'danger-full-access',
      );
      expect(turnId, 'turn-99');
      await adapter.renameThread('t-1', 'New Name');
      await adapter.archiveThread('t-1');
      expect(await adapter.interrupt('t-1', turnId: null), isFalse);
      expect(await adapter.interrupt('t-1', turnId: 'turn-99'), isTrue);

      final listing = await adapter.listWorkspaceFiles('t-1');
      expect(listing.entries.first.name, 'src', reason: 'Directories sort first');
      expect(listing.entries.last.name, 'README.md');
      final text = await adapter.readWorkspaceFileText('t-1', 'README.md');
      expect(text.text, '# Hello');
      final bin = await adapter.readWorkspaceFileBytes('t-1', 'shot.png');
      expect(bin.bytes, samplePng);
    });
  });

  group('AgyAcpAdapter protocol compliance', () {
    test('loadCatalog uses 2 parallel RPCs, tags backendId & pinned sessions, and skips per-workspace fanout', () async {
      final rpc = _FakeRemoteRpcClient((method, params) {
        expect(method, 'agent.acp.call');
        final env = params! as Map<String, Object?>;
        if (env['method'] == 'dsh/workspaceList') {
          expect(env['params'], {'backend': 'agy-cli'});
          return [
            {'path': r'C:\projA', 'title': 'projA'},
            {'path': r'C:\projB', 'title': 'projB'},
          ];
        }
        if (env['method'] == 'dsh/sessionList') {
          expect(env['params'], {'path': '', 'backend': 'agy-cli', 'limit': 100});
          return {
            'pinnedSessionIds': ['s-pinned'],
            'items': [
              {'conversationId': 's-newer', 'title': 'Newer', 'cwd': r'C:\projA', 'updatedAt': 2000},
              {'conversationId': 's-pinned', 'title': 'Pinned', 'cwd': r'C:\projB', 'updatedAt': 1000},
            ],
          };
        }
        fail('Unexpected ACP call: $env');
      });

      final catalog = await AgyAcpAdapter(rpc, backend: 'agy-cli').loadCatalog();
      expect(rpc.calls, hasLength(2), reason: 'Should only make 2 RPCs (workspaceList + unfiltered sessionList)');
      expect(catalog.conversations.first.id, 's-pinned', reason: 'Pinned session should sort first');
      expect(catalog.conversations.first.pinned, isTrue);
      expect(catalog.conversations.first.backendId, 'agy-cli');
    });

    test('loadHistory uses 1-RTT direct call first and falls back to UUID transfer on RESPONSE_TOO_LARGE', () async {
      String? openedTransferId;
      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        if (method == 'agent.acp.call' && p['method'] == 'dsh/sessionHistory') {
          throw const RemoteRpcException('RESPONSE_TOO_LARGE', 'too big');
        }
        switch (method) {
          case 'agent.acp.transfer.open':
            final tid = p['transferId'] as String;
            expect(_uuidV4Pattern.hasMatch(tid), isTrue);
            openedTransferId = tid;
            return {'opened': true, 'transferId': tid};
          case 'agent.acp.transfer.chunk':
            return {'accepted': true};
          case 'agent.acp.transfer.commit':
            return {
              'kind': 'inline',
              'response': {
                'running': false,
                'hasMore': true,
                'oldestSeq': 1,
                'permissionPreset': 'workspace-write',
                'events': [
                  {
                    'type': 'event',
                    'event': {
                      'type': 'user/message',
                      'seq': 1,
                      'data': {'id': 'u1', 'role': 'user', 'content': [{'type': 'text', 'text': '缓存命中什么意思'}]},
                    },
                  },
                  {
                    'type': 'event',
                    'event': {
                      'type': 'assistant/message',
                      'seq': 2,
                      'data': {
                        'message': {
                          'id': 'a2',
                          'role': 'assistant',
                          'content': [
                            {'type': 'reasoning', 'text': '解释概念'},
                            {'type': 'text', 'text': '从缓存读取数据。'},
                          ],
                        },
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
      expect(history.hasMore, isTrue);
      expect(history.oldestSeq, 1);
      expect(history.permissionPreset, 'workspace-write');
      expect(history.entries, hasLength(2));
      expect(history.entries[1].reasoning, '解释概念');
      expect(openedTransferId, isNotNull);
    });

    test('selectModel enforces 2-step ACP rule when changing model and workspace tools use acp:/agy-cli: scope', () async {
      final selectCalls = <Map<String, Object?>>[];
      final rpc = _FakeRemoteRpcClient((method, params) {
        expect(method, 'agent.acp.call');
        final env = params! as Map<String, Object?>;
        final inner = env['method'] as String;
        final p = env['params']! as Map<String, Object?>;
        if (inner == 'dsh/selectModel') {
          selectCalls.add(p);
          return {'selected': {'model': p['model'], 'reasoningEffort': ?p['reasoningEffort']}};
        }
        if (inner == 'dsh/toolCall') {
          final args = p['args']! as Map<String, Object?>;
          if (p['backend'] == 'antigravity') {
            expect(args['workspaceFileScopeId'], 'acp:sess-1');
          } else {
            expect(args['workspaceFileScopeId'], 'agy-cli:sess-2');
          }
          return {'path': '.', 'entries': [{'name': 'main.py', 'type': 'file', 'size': 12}], 'truncated': false};
        }
        fail('Unexpected ACP call: $env');
      });

      final desktopAdapter = AgyAcpAdapter(rpc, backend: 'antigravity');
      await desktopAdapter.selectModel('sess-1', modelId: 'gemini-3-pro', currentModelId: 'gemini-3-flash', reasoningEffort: 'high');
      expect(selectCalls, hasLength(2));
      expect(selectCalls[0].containsKey('reasoningEffort'), isFalse, reason: 'Step 1 must omit reasoningEffort on model change');
      expect(selectCalls[1]['reasoningEffort'], 'high');

      final desktopFiles = await desktopAdapter.listWorkspaceFiles('sess-1');
      expect(desktopFiles.entries.single.name, 'main.py');

      final cliAdapter = AgyAcpAdapter(rpc, backend: 'agy-cli');
      final cliFiles = await cliAdapter.listWorkspaceFiles('sess-2');
      expect(cliFiles.entries.single.name, 'main.py');
    });
  });

  group('RemoteAgentChatController end-to-end flows', () {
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
            const RemoteAgentCapabilities(
              codex: true,
              antigravity: true,
              agyBackends: [
                AcpBackendOption(id: 'antigravity', label: '桌面端'),
                AcpBackendOption(id: 'agy-cli', label: 'AGY CLI'),
              ],
            ),
          ),
        ],
      );
    }

    test('Blank thread skips loadHistory and Antigravity keeps streaming until prompt_completed with catchUp', () async {
      String? openedStreamId;
      var historyCalls = 0;
      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        if (method == 'agent.acp.stream.open') {
          openedStreamId = p['streamId'] as String;
          return {'opened': true};
        }
        if (method == 'agent.acp.stream.close') return {'closed': true};
        if (method == 'agent.acp.call') {
          final inner = p['method'] as String;
          if (inner == 'dsh/sessionHistory') {
            historyCalls++;
            return {'events': <Object>[], 'running': false};
          }
          if (inner == 'dsh/sessionModels') {
            return {
              'current': {'provider': 'antigravity', 'model': 'gemini-3-pro'},
              'routable': true,
              'groups': [{'id': 'antigravity', 'name': 'Antigravity', 'models': [{'id': 'gemini-3-pro', 'name': 'Gemini 3 Pro'}]}],
            };
          }
          if (inner == 'dsh/sessionModes') {
            return {'currentModeId': 'agent', 'availableModes': [{'id': 'agent', 'name': 'Agent'}]};
          }
          if (inner == 'session/prompt') {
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
        const RemoteAgentConversation(
          id: 'agy-blank',
          kind: RemoteAgentKind.antigravity,
          backendId: 'antigravity',
          title: '新对话',
          isBlank: true,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(historyCalls, 0, reason: 'Blank conversation must skip dsh/sessionHistory');
      expect(openedStreamId, isNotNull);
      expect(container.read(remoteAgentChatProvider).selectedModel?.modelId, 'gemini-3-pro');
      expect(container.read(remoteAgentChatProvider).currentModeId, 'agent');

      await chatNotifier.sendMessage('解释一下');
      expect(container.read(remoteAgentChatProvider).streaming, isTrue);

      rpc.emit(
        RemoteEvent('agent.acp.frame', {
          'streamId': openedStreamId,
          'frame': {
            'method': 'session/update',
            'params': {
              'sessionId': 'agy-blank',
              'update': {
                'sessionUpdate': 'prompt_completed',
                'stopReason': 'end_turn',
                'catchUp': [
                  {
                    'method': 'session/update',
                    'params': {
                      'sessionId': 'agy-blank',
                      'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': '完整回复。'}},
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
      expect(finalState.entries.last.text, '完整回复。');
    });

    test('Codex pagination prepends older history and multi-agentMessage turn preserves paragraphs', () async {
      String? openedStreamId;
      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        if (method == 'codex.app.stream.open') {
          openedStreamId = p['streamId'] as String;
          return {'opened': true};
        }
        if (method == 'codex.app.stream.close') return {'closed': true};
        if (method == 'codex.app.call') {
          final inner = p['method'] as String;
          final innerParams = p['params'] as Map<String, Object?>;
          if (inner == 'dsh/sessionHistory') {
            if (innerParams['beforeSeq'] == null) {
              return {
                'header': {'model': 'gpt-6.2-sol'},
                'hasMore': true,
                'records': [
                  {
                    'type': 'event',
                    'event': {'type': 'user/message', 'seq': 5, 'data': {'id': 'u5', 'role': 'user', 'content': [{'type': 'text', 'text': 'second'}]}},
                  },
                ],
              };
            }
            expect(innerParams['beforeSeq'], 5);
            return {
              'header': {'model': 'gpt-6.2-sol'},
              'hasMore': false,
              'records': [
                {
                  'type': 'event',
                  'event': {'type': 'user/message', 'seq': 1, 'data': {'id': 'u1', 'role': 'user', 'content': [{'type': 'text', 'text': 'first'}]}},
                },
              ],
            };
          }
          if (inner == 'model/list') return {'data': <Object>[]};
          if (inner == 'thread/resume') return {'thread': {'id': 'cx-1'}};
          if (inner == 'turn/start') return {'turn': {'id': 'turn-cx-1'}};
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
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(remoteAgentChatProvider).hasMoreHistory, isTrue);
      expect(container.read(remoteAgentChatProvider).entries.map((e) => e.text).toList(), ['second']);

      await chatNotifier.loadOlderHistory();
      expect(container.read(remoteAgentChatProvider).hasMoreHistory, isFalse);
      expect(container.read(remoteAgentChatProvider).entries.map((e) => e.text).toList(), ['first', 'second']);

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

    test('LRU cache restores previously visited conversation instantaneously on switch back', () async {
      var historyFetchesA = 0;
      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        if (method == 'codex.app.stream.open') return {'opened': true};
        if (method == 'codex.app.stream.close') return {'closed': true};
        if (method == 'codex.app.call') {
          final inner = p['method'] as String;
          final innerParams = p['params'] as Map<String, Object?>;
          if (inner == 'model/list') return {'data': <Object>[]};
          if (inner == 'dsh/sessionHistory') {
            final tid = innerParams['threadId'] as String;
            if (tid == 'thread-A') {
              historyFetchesA++;
              return {
                'hasMore': false,
                'records': [
                  {
                    'type': 'event',
                    'event': {
                      'type': 'user/message',
                      'seq': 1,
                      'data': {'id': 'uA', 'role': 'user', 'content': [{'type': 'text', 'text': 'Cached Thread A'}]},
                    },
                  },
                ],
              };
            }
            return {
              'hasMore': false,
              'records': [
                {
                  'type': 'event',
                  'event': {
                    'type': 'user/message',
                    'seq': 1,
                    'data': {'id': 'uB', 'role': 'user', 'content': [{'type': 'text', 'text': 'Thread B'}]},
                  },
                },
              ],
            };
          }
        }
        fail('Unexpected RPC: $method $params');
      });

      final container = makeContainer(rpc);
      addTearDown(container.dispose);
      container.read(remoteAgentBackendProvider.notifier).select(RemoteAgentKind.codex);
      final chat = container.read(remoteAgentChatProvider.notifier);

      const convA = RemoteAgentConversation(id: 'thread-A', kind: RemoteAgentKind.codex, title: 'A');
      const convB = RemoteAgentConversation(id: 'thread-B', kind: RemoteAgentKind.codex, title: 'B');

      await chat.openConversation(convA);
      expect(container.read(remoteAgentChatProvider).entries.single.text, 'Cached Thread A');
      await chat.openConversation(convB);
      expect(container.read(remoteAgentChatProvider).entries.single.text, 'Thread B');

      // Switching back to A should synchronously restore cached entries with loading=false!
      await chat.openConversation(convA);
      final restored = container.read(remoteAgentChatProvider);
      expect(restored.loading, isFalse);
      expect(restored.entries.single.text, 'Cached Thread A');
      expect(historyFetchesA, greaterThanOrEqualTo(1));
    });

    test('sendMessage uploads non-image files via workspace.upload.* and sends inline images via transfer', () async {
      final pngBytes = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4]);
      final pdfBytes = Uint8List.fromList(List<int>.filled(70 * 1024, 65)); // 70KB -> 2 chunks
      final uploadedChunks = <int>[];
      String? uploadId;
      Map<String, Object?>? committedPrompt;
      final transferBuf = <int>[];

      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params! as Map<String, Object?>;
        switch (method) {
          case 'agent.acp.stream.open':
            return {'opened': true};
          case 'agent.acp.stream.close':
            return {'closed': true};
          case 'agent.acp.call':
            final inner = p['method'] as String;
            if (inner == 'dsh/sessionModels') return {'groups': <Object>[], 'routable': false};
            if (inner == 'dsh/sessionModes') return {'availableModes': <Object>[]};
            fail('Unexpected direct ACP call: $p');
          case 'workspace.upload.open':
            expect(p['sessionId'], 'acp:agy-up');
            expect(_uuidV4Pattern.hasMatch(p['uploadId'] as String), isTrue);
            expect(p['name'], 'spec.pdf');
            expect(p['totalBytes'], pdfBytes.length);
            uploadId = p['uploadId'] as String;
            return {'uploadId': uploadId, 'chunkBytes': 64 * 1024};
          case 'workspace.upload.chunk':
            expect(p['uploadId'], uploadId);
            expect(p['offset'], uploadedChunks.length);
            uploadedChunks.addAll(base64Decode(p['data'] as String));
            return {'uploadId': uploadId, 'receivedBytes': uploadedChunks.length};
          case 'workspace.upload.commit':
            expect(p, {'sessionId': 'acp:agy-up', 'uploadId': uploadId});
            return {'name': 'spec.pdf', 'path': './spec.pdf', 'bytes': pdfBytes.length};
          case 'agent.acp.transfer.open':
            expect(_uuidV4Pattern.hasMatch(p['transferId'] as String), isTrue);
            transferBuf.clear();
            return {'opened': true, 'transferId': p['transferId']};
          case 'agent.acp.transfer.chunk':
            transferBuf.addAll(base64Decode(p['data'] as String));
            return {'accepted': true};
          case 'agent.acp.transfer.commit':
            committedPrompt = jsonDecode(utf8.decode(transferBuf)) as Map<String, Object?>;
            return {'kind': 'inline', 'response': {'accepted': true, 'stopReason': 'in_progress', 'turnId': 't-img'}};
          case 'agent.acp.transfer.close':
            return {'closed': true};
          default:
            fail('Unexpected RPC: $method $params');
        }
      });

      final container = makeContainer(rpc);
      addTearDown(container.dispose);
      container.read(remoteAgentBackendProvider.notifier).select(RemoteAgentKind.antigravity);
      final chat = container.read(remoteAgentChatProvider.notifier);

      await chat.openConversation(
        const RemoteAgentConversation(
          id: 'agy-up',
          kind: RemoteAgentKind.antigravity,
          backendId: 'antigravity',
          title: 'Upload Test',
          isBlank: true,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      await chat.sendMessage(
        '看下这两份材料',
        attachments: [
          DraftAttachment.sniff('shot.png', pngBytes),
          DraftAttachment.sniff('spec.pdf', pdfBytes),
        ],
      );

      expect(uploadedChunks.length, pdfBytes.length);
      expect(committedPrompt, isNotNull);
      expect(committedPrompt!['method'], 'session/prompt');
      final promptParams = committedPrompt!['params']! as Map<String, Object?>;
      final blocks = promptParams['prompt']! as List<Object?>;
      expect(blocks, hasLength(2));
      expect((blocks[0]! as Map)['type'], 'text');
      expect((blocks[0]! as Map)['text'], contains('./spec.pdf'));
      expect((blocks[1]! as Map)['type'], 'image');
      expect((blocks[1]! as Map)['mimeType'], 'image/png');
      expect((blocks[1]! as Map)['data'], base64Encode(pngBytes));
    });

    test('sendMessage returns false and rolls back optimistic bubble when RPC fails before streaming', () async {
      final rpc = _FakeRemoteRpcClient((method, params) {
        if (method == 'codex.app.stream.open') return {'opened': true};
        if (method == 'codex.app.stream.close') return {'closed': true};
        if (method == 'codex.app.call') {
          final inner = (params! as Map)['method'] as String;
          if (inner == 'model/list') return {'data': <Object>[]};
          if (inner == 'turn/start') {
            throw const RemoteRpcException('RPC_TIMEOUT', 'timed out');
          }
        }
        return <String, Object?>{};
      });

      final container = makeContainer(rpc);
      addTearDown(container.dispose);
      container.read(remoteAgentBackendProvider.notifier).select(RemoteAgentKind.codex);
      final chat = container.read(remoteAgentChatProvider.notifier);

      await chat.openConversation(
        const RemoteAgentConversation(id: 't-fail', kind: RemoteAgentKind.codex, title: 'Fail Test', isBlank: true),
      );
      final ok = await chat.sendMessage('do not lose this draft');
      expect(ok, isFalse);
      final s = container.read(remoteAgentChatProvider);
      expect(s.entries, isEmpty);
      expect(s.streaming, isFalse);
      expect(s.error, contains('超时'));
    });

    test('Antigravity loads models directly via dsh/sessionModels without blocking on session/load', () async {
      var sessionLoadCalls = 0;
      final rpc = _FakeRemoteRpcClient((method, params) {
        if (method == 'agent.acp.stream.open') return {'opened': true};
        if (method == 'agent.acp.stream.close') return {'closed': true};
        if (method == 'agent.acp.call') {
          final env = params! as Map<String, Object?>;
          final inner = env['method'] as String;
          if (inner == 'session/load') {
            sessionLoadCalls++;
            throw const RemoteRpcException('CURSOR_SESSION_OWNED', 'Another Remote connection owns this session.');
          }
          if (inner == 'dsh/sessionHistory') {
            return {'events': <Object>[], 'running': false, 'hasMore': false};
          }
          if (inner == 'dsh/sessionModels') {
            return {
              'routable': true,
              'current': {'provider': 'antigravity', 'model': 'gemini-4-carbon'},
              'groups': [
                {
                  'id': 'antigravity',
                  'models': [
                    {'id': 'gemini-4-carbon', 'name': 'Gemini 4 Carbon'},
                    {'id': 'claude-opus-5', 'name': 'Claude Opus 5'},
                  ],
                },
              ],
            };
          }
          if (inner == 'dsh/sessionModes') {
            return {'currentModeId': 'agent', 'availableModes': <Object>[]};
          }
        }
        return <String, Object?>{};
      });

      final container = makeContainer(rpc);
      addTearDown(container.dispose);
      container.read(remoteAgentBackendProvider.notifier).select(RemoteAgentKind.antigravity);
      final chat = container.read(remoteAgentChatProvider.notifier);

      await chat.openConversation(
        const RemoteAgentConversation(
          id: 'agy-direct-models',
          kind: RemoteAgentKind.antigravity,
          backendId: 'antigravity',
          title: 'Direct Models Test',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));

      final s = container.read(remoteAgentChatProvider);
      expect(sessionLoadCalls, 0);
      expect(s.models.map((m) => m.id).toList(), ['gemini-4-carbon', 'claude-opus-5']);
      expect(s.selectedModel?.modelId, 'gemini-4-carbon');
      expect(s.modelsError, isNull);
    });

    test('switching away from a running Antigravity chat keeps its stream alive in background and resumes seamlessly', () async {
      final openedStreams = <String, String>{};
      final closedStreamIds = <String>[];
      var historyCallsForA = 0;

      final rpc = _FakeRemoteRpcClient((method, params) {
        final p = params is Map ? Map<String, Object?>.from(params) : const <String, Object?>{};
        if (method == 'agent.acp.stream.open') {
          final sid = p['sessionId'] as String;
          final streamId = p['streamId'] as String;
          openedStreams[sid] = streamId;
          return {'opened': true, 'streamId': streamId};
        }
        if (method == 'agent.acp.stream.close') {
          closedStreamIds.add(p['streamId'] as String);
          return {'closed': true};
        }
        if (method == 'agent.acp.call') {
          final inner = p['method'] as String;
          final innerParams = p['params'] is Map ? p['params']! as Map : const <String, Object?>{};
          if (inner == 'session/prompt') {
            return {'accepted': true, 'stopReason': 'in_progress', 'turnId': 'turn-a1'};
          }
          if (inner == 'dsh/sessionHistory') {
            if (innerParams['sessionId'] == 'agy-a') historyCallsForA++;
            return {'events': <Object>[], 'running': false, 'hasMore': false};
          }
          if (inner == 'dsh/sessionModels') {
            return {'routable': true, 'groups': <Object>[]};
          }
          if (inner == 'dsh/sessionModes') {
            return {'currentModeId': 'agent', 'availableModes': <Object>[]};
          }
          if (inner == 'dsh/quotaStatus') {
            return {'groups': <Object>[]};
          }
        }
        return <String, Object?>{};
      });

      final container = makeContainer(rpc);
      addTearDown(container.dispose);
      container.read(remoteAgentBackendProvider.notifier).select(RemoteAgentKind.antigravity);
      final chat = container.read(remoteAgentChatProvider.notifier);

      const convA = RemoteAgentConversation(
        id: 'agy-a',
        kind: RemoteAgentKind.antigravity,
        backendId: 'antigravity',
        title: 'Task A',
        isBlank: true,
      );
      const convB = RemoteAgentConversation(
        id: 'agy-b',
        kind: RemoteAgentKind.antigravity,
        backendId: 'antigravity',
        title: 'Task B',
        isBlank: true,
      );

      await chat.openConversation(convA);
      final sent = await chat.sendMessage('run long build');
      expect(sent, isTrue);
      final streamIdA = openedStreams['agy-a']!;
      expect(container.read(remoteAgentChatProvider).streaming, isTrue);

      // Switch to convB while convA is still streaming: stream A must NOT be closed.
      await chat.openConversation(convB);
      expect(closedStreamIds, isNot(contains(streamIdA)));
      expect(chat.backgroundStreamCount, 1);
      expect(container.read(remoteAgentChatProvider).conversation?.id, 'agy-b');
      expect(container.read(remoteAgentChatProvider).streaming, isFalse);

      // Emit streaming chunk on convA while viewing convB.
      rpc.emit(
        RemoteEvent('agent.acp.frame', {
          'streamId': streamIdA,
          'frame': {
            'method': 'session/update',
            'params': {
              'update': {'sessionUpdate': 'agent_message_chunk', 'text': 'Step 1 done. '},
            },
          },
        }),
      );
      expect(container.read(remoteAgentChatProvider).entries, isEmpty);

      // Switch back to convA: re-attaches live background stream at 0ms with no history refetch!
      await chat.openConversation(convA.copyWith(isBlank: false));
      expect(chat.backgroundStreamCount, 0);
      expect(historyCallsForA, 0);
      final resumedA = container.read(remoteAgentChatProvider);
      expect(resumedA.conversation?.id, 'agy-a');
      expect(resumedA.streaming, isTrue);
      expect(resumedA.entries.last.text, 'Step 1 done. ');

      // Switch to convB again, then finish convA in background.
      await chat.openConversation(convB);
      expect(chat.backgroundStreamCount, 1);

      rpc.emit(
        RemoteEvent('agent.acp.frame', {
          'streamId': streamIdA,
          'frame': {
            'method': 'session/update',
            'params': {
              'update': {'sessionUpdate': 'agent_message_chunk', 'text': 'All finished!'},
            },
          },
        }),
      );
      rpc.emit(
        RemoteEvent('agent.acp.frame', {
          'streamId': streamIdA,
          'frame': {
            'method': 'session/update',
            'params': {
              'update': {'sessionUpdate': 'prompt_completed'},
            },
          },
        }),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(chat.backgroundStreamCount, 0);
      expect(closedStreamIds, contains(streamIdA));
      expect(container.read(remoteUnreadIdsProvider), contains('agy-a'));

      // Opening convA now renders the complete reply immediately from RAM cache and clears unread.
      await chat.openConversation(convA.copyWith(isBlank: false));
      expect(container.read(remoteUnreadIdsProvider), isNot(contains('agy-a')));
      expect(container.read(remoteAgentChatProvider).entries.last.text, 'Step 1 done. All finished!');
      expect(container.read(remoteAgentChatProvider).streaming, isFalse);
    });

    test('switching DSH <-> Antigravity restores the last active conversation instead of resetting to New Chat', () async {
      final rpc = _FakeRemoteRpcClient((method, params) {
        if (method == 'agent.acp.stream.open') return {'opened': true};
        if (method == 'agent.acp.stream.close') return {'closed': true};
        if (method == 'agent.acp.call') {
          final inner = (params! as Map)['method'] as String;
          if (inner == 'session/prompt') {
            return {'accepted': true, 'stopReason': 'in_progress', 'turnId': 't-mem'};
          }
          if (inner == 'dsh/sessionHistory') {
            return {'events': <Object>[], 'running': false, 'hasMore': false};
          }
          if (inner == 'dsh/sessionModels') return {'routable': true, 'groups': <Object>[]};
          if (inner == 'dsh/sessionModes') return {'currentModeId': 'agent', 'availableModes': <Object>[]};
        }
        return <String, Object?>{};
      });

      final container = makeContainer(rpc);
      addTearDown(container.dispose);
      final backendCtrl = container.read(remoteAgentBackendProvider.notifier);
      final chat = container.read(remoteAgentChatProvider.notifier);

      backendCtrl.select(RemoteAgentKind.antigravity);
      const conv = RemoteAgentConversation(
        id: 'agy-remember',
        kind: RemoteAgentKind.antigravity,
        backendId: 'antigravity',
        title: 'Remembered Chat',
        isBlank: true,
      );
      await chat.openConversation(conv);
      await chat.sendMessage('keep running while in DSH');
      expect(container.read(remoteAgentChatProvider).conversation?.id, 'agy-remember');
      expect(container.read(remoteAgentChatProvider).streaming, isTrue);

      // Switch to DSH: Antigravity turn detaches into background stream pool.
      backendCtrl.select(RemoteAgentKind.dsh);
      expect(chat.backgroundStreamCount, 1);
      expect(container.read(remoteAgentChatProvider).conversation, isNull);

      // Switch back to Antigravity: restores 'agy-remember' immediately with live streaming intact!
      backendCtrl.select(RemoteAgentKind.antigravity);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final restored = container.read(remoteAgentChatProvider);
      expect(restored.conversation?.id, 'agy-remember');
      expect(restored.streaming, isTrue);
      expect(chat.backgroundStreamCount, 0);

      // Explicit startNewChat clears memory for this backend so switching to DSH & back stays on New Chat.
      chat.startNewChat();
      expect(container.read(remoteAgentChatProvider).conversation, isNull);
      backendCtrl.select(RemoteAgentKind.dsh);
      backendCtrl.select(RemoteAgentKind.antigravity);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(container.read(remoteAgentChatProvider).conversation, isNull);
    });
  });

  group('normalizeRemoteFilePath & uploadRemoteWorkspaceFile', () {
    test('normalizes file:// URIs, leading Windows slash, and line suffixes', () {
      expect(normalizeRemoteFilePath('file:///C:/Users/azure/test.dart#L10-L20'), 'C:/Users/azure/test.dart');
      expect(normalizeRemoteFilePath('/C:/Users/azure/app.ts:42:8'), 'C:/Users/azure/app.ts');
      expect(joinRemotePath(r'C:\repo\demo', 'app/lib/main.dart'), r'C:\repo\demo\app\lib\main.dart');
    });

    test('uploadRemoteWorkspaceFile aborts cleanly if chunk fails', () async {
      var aborted = false;
      final rpc = _FakeRemoteRpcClient((method, params) {
        if (method == 'workspace.upload.open') {
          return {'uploadId': (params! as Map)['uploadId'], 'chunkBytes': 64 * 1024};
        }
        if (method == 'workspace.upload.chunk') {
          throw const RemoteRpcException('UPLOAD_FAILED', 'boom');
        }
        if (method == 'workspace.upload.abort') {
          aborted = true;
          return {'aborted': true};
        }
        fail('Unexpected method: $method');
      });

      await expectLater(
        uploadRemoteWorkspaceFile(
          rpc,
          scopedSessionId: 'codex:t-fail',
          name: 'bad.txt',
          bytes: Uint8List.fromList([1, 2, 3]),
        ),
        throwsA(isA<RemoteRpcException>()),
      );
      expect(aborted, isTrue);
    });
  });

  group('Compact model naming, draft isolation, and 5h/weekly quotas', () {
    test('formatRemoteShortModelName strips vendor prefixes and trailing tags cleanly', () {
      expect(formatRemoteShortModelName('Gemini 4 Carbon (Medium)'), '4 Carbon');
      expect(formatRemoteShortModelName('GPT-6.2 Astra'), '6.2 Astra');
      expect(formatRemoteShortModelName('GPT-5.3-Codex'), '5.3 Codex');
      expect(formatRemoteShortModelName('Claude Opus 5.5'), 'Opus 5.5');
      expect(formatRemoteShortModelName('DeepSeek-V4-Pro'), 'V4 Pro');
      expect(formatRemoteShortModelName('host-settings'), '默认模型');
    });

    test('remoteAgentDraftKey isolates Codex, Antigravity backends, and new vs existing chats', () {
      expect(remoteAgentDraftKey(kind: RemoteAgentKind.codex), 'codex:new');
      expect(remoteAgentDraftKey(kind: RemoteAgentKind.codex, conversationId: 't-1'), 'codex:t-1');
      expect(
        remoteAgentDraftKey(kind: RemoteAgentKind.antigravity, agyBackendId: 'antigravity'),
        'agy:antigravity:new',
      );
      expect(
        remoteAgentDraftKey(kind: RemoteAgentKind.antigravity, agyBackendId: 'agy-cli', conversationId: 'c-9'),
        'agy:agy-cli:c-9',
      );
    });

    test('CodexRemoteAdapter.readRateLimits parses 5h and 7d remaining percent and degrades gracefully', () async {
      final rpcOk = _FakeRemoteRpcClient((method, params) {
        expect(method, 'codex.app.call');
        final env = params! as Map<String, Object?>;
        expect(env['method'], 'account/rateLimits/read');
        return {
          'fetchedAt': 1796700000000,
          'rateLimits': {
            'limitId': 'codex',
            'planType': 'plus',
            'primary': {'usedPercent': 18, 'windowDurationMins': 300, 'resetsAt': 1796713383},
            'secondary': {'usedPercent': 50, 'windowDurationMins': 10080, 'resetsAt': 1796891035},
          },
        };
      });

      final snap = await CodexRemoteAdapter(rpcOk).readRateLimits();
      expect(snap.unsupported, isFalse);
      expect(snap.planType, 'plus');
      expect(snap.groups, hasLength(1));
      expect(snap.groups.first.fiveHour?.remainingPercent, 82);
      expect(snap.groups.first.weekly?.remainingPercent, 50);

      final rpcFallback = _FakeRemoteRpcClient((method, params) {
        final env = params! as Map<String, Object?>;
        if (env['method'] == 'account/rateLimits/read') {
          throw const RemoteRpcException('METHOD_NOT_ALLOWED', 'not allowed');
        }
        if (env['method'] == 'account/read') {
          return {
            'authenticated': true,
            'account': {'planType': 'pro'},
          };
        }
        fail('Unexpected call: $env');
      });
      final degraded = await CodexRemoteAdapter(rpcFallback).readRateLimits();
      expect(degraded.unsupported, isTrue);
      expect(degraded.planType, 'pro');
    });

    test('AgyAcpAdapter.readQuota parses Gemini and Claude/GPT groups and picks active group by model', () async {
      final rpc = _FakeRemoteRpcClient((method, params) {
        expect(method, 'agent.acp.call');
        final env = params! as Map<String, Object?>;
        expect(env['method'], 'dsh/quotaStatus');
        return {
          'fetchedAt': 1796700000000,
          'groups': [
            {
              'name': 'Gemini Models',
              'buckets': [
                {'id': 'gemini-weekly', 'window': 'weekly', 'remainingFraction': 0.659, 'resetTime': '2026-12-13T02:08:47Z'},
                {'id': 'gemini-5h', 'window': '5h', 'remainingFraction': 0.776, 'resetTime': '2026-12-08T05:09:59Z'},
              ],
            },
            {
              'name': 'Claude and GPT models',
              'buckets': [
                {'id': '3p-weekly', 'window': 'weekly', 'remainingFraction': 0.0, 'resetTime': '2026-12-10T12:40:08Z'},
                {'id': '3p-5h', 'window': '5h', 'disabled': true, 'remainingFraction': 1.0},
              ],
            },
          ],
        };
      });

      final snap = await AgyAcpAdapter(rpc, backend: 'antigravity').readQuota(refresh: true);
      expect(snap.unsupported, isFalse);
      expect(snap.groups, hasLength(2));
      final gemini = snap.primaryGroupForModel('Gemini 4 Carbon (Medium)');
      expect(gemini?.name, 'Gemini Models');
      expect(gemini?.fiveHour?.remainingPercent, 78);
      expect(gemini?.weekly?.remainingPercent, 66);

      final claude = snap.primaryGroupForModel('Claude Opus 5.5');
      expect(claude?.name, 'Claude and GPT models');
      expect(claude?.weekly?.remainingPercent, 0);
      expect(claude?.fiveHour?.disabled, isTrue);
    });

    test('formatQuotaResetCountdown produces concise Chinese reset strings', () {
      final base = DateTime.utc(2026, 12, 8, 2, 0, 0);
      expect(formatQuotaResetCountdown(base.add(const Duration(hours: 3, minutes: 5)), now: base), '3小时5分后重置');
      expect(formatQuotaResetCountdown(base.add(const Duration(days: 5, hours: 2)), now: base), '5天2小时后重置');
      expect(formatQuotaResetCountdown(base.subtract(const Duration(minutes: 1)), now: base), '即将重置');
    });
  });

  group('Drawer grouping, fork RPCs, and LocalCodexRpcClient bridge', () {
    test('groupRemoteConversationsByDay groups pinned, today, yesterday, last 7 days, and older', () {
      final now = DateTime(2026, 12, 8, 13, 0);
      final list = [
        RemoteAgentConversation(
          id: 'p1',
          kind: RemoteAgentKind.antigravity,
          title: 'Pinned',
          pinned: true,
          updatedAtMs: DateTime(2026, 11, 1).millisecondsSinceEpoch,
        ),
        RemoteAgentConversation(
          id: 't1',
          kind: RemoteAgentKind.codex,
          title: 'Today',
          updatedAtMs: DateTime(2026, 12, 8, 9, 0).millisecondsSinceEpoch,
        ),
        RemoteAgentConversation(
          id: 'y1',
          kind: RemoteAgentKind.codex,
          title: 'Yesterday',
          updatedAtMs: DateTime(2026, 12, 7, 15, 0).millisecondsSinceEpoch,
        ),
        RemoteAgentConversation(
          id: 'w1',
          kind: RemoteAgentKind.codex,
          title: 'Last week',
          updatedAtMs: DateTime(2026, 12, 4, 10, 0).millisecondsSinceEpoch,
        ),
        RemoteAgentConversation(
          id: 'o1',
          kind: RemoteAgentKind.codex,
          title: 'Older',
          updatedAtMs: DateTime(2026, 11, 20, 10, 0).millisecondsSinceEpoch,
        ),
      ];
      final groups = groupRemoteConversationsByDay(list, now: now);
      expect(groups.map((g) => g.label).toList(), ['置顶', '今天', '昨天', '近 7 天', '更早']);
      expect(groups[0].items.single.id, 'p1');
      expect(groups[1].items.single.id, 't1');
      expect(groups[2].items.single.id, 'y1');
      expect(groups[3].items.single.id, 'w1');
      expect(groups[4].items.single.id, 'o1');
    });

    test('CodexRemoteAdapter.forkThread and AgyAcpAdapter.forkSession invoke protocol fork RPCs', () async {
      final codexRpc = _FakeRemoteRpcClient((method, params) {
        expect(method, 'codex.app.call');
        final env = params! as Map<String, Object?>;
        expect(env['method'], 'thread/fork');
        final p = env['params']! as Map<String, Object?>;
        expect(p['threadId'], 't-src');
        expect(p['lastTurnId'], 'turn-2');
        return {
          'thread': {'id': 't-branch', 'name': 'Branch Title', 'cwd': r'C:\repo'},
        };
      });
      final forkedCodex = await CodexRemoteAdapter(codexRpc).forkThread('t-src', lastTurnId: 'turn-2');
      expect(forkedCodex?.id, 't-branch');
      expect(forkedCodex?.title, 'Branch Title');

      final agyRpc = _FakeRemoteRpcClient((method, params) {
        expect(method, 'agent.acp.call');
        final env = params! as Map<String, Object?>;
        expect(env['method'], 'session/fork');
        final p = env['params']! as Map<String, Object?>;
        expect(p['sessionId'], 's-src');
        expect(p['backend'], 'antigravity');
        return {'sessionId': 's-branch'};
      });
      final forkedAgy = await AgyAcpAdapter(agyRpc, backend: 'antigravity').forkSession('s-src', title: 'Origin');
      expect(forkedAgy?.id, 's-branch');
      expect(forkedAgy?.title, 'Origin (分支)');
    });

    test('LocalCodexRpcClient handshakes, translates PRoot sandbox, streams frames, and responds to approvals', () async {
      final sent = <Map<String, Object?>>[];
      late LocalCodexRpcClient client;
      client = LocalCodexRpcClient(
        defaultWorkspace: '/root/workspace',
        sendLine: (line) async {
          final msg = Map<String, Object?>.from(jsonDecode(line) as Map);
          sent.add(msg);
          final method = msg['method'];
          final id = msg['id'];
          if (method == 'initialize') {
            client.handleStdoutLine(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': {'serverInfo': {'name': 'codex'}}}));
          } else if (method == 'thread/start') {
            final p = msg['params']! as Map<String, Object?>;
            expect(p['sandbox'], 'danger-full-access');
            expect(p['approvalPolicy'], 'on-request');
            expect(p.containsKey('permissionPreset'), isFalse);
            client.handleStdoutLine(jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'result': {'thread': {'id': 'local-t1', 'cwd': '/root/workspace', 'name': 'Local Chat'}},
            }));
          } else if (method == 'turn/start') {
            final p = msg['params']! as Map<String, Object?>;
            expect(p.containsKey('sandbox'), isFalse);
            expect((p['sandboxPolicy']! as Map)['type'], 'dangerFullAccess');
            expect(p['approvalPolicy'], 'on-request');
            final inputs = p['input']! as List;
            expect((inputs[1] as Map)['url'], 'data:image/png;base64,AAAA');
            client.handleStdoutLine(jsonEncode({
              'id': id,
              'result': {'turn': {'id': 'turn-local-1', 'status': 'inProgress'}},
            }));
          }
        },
      );

      final openRes = await client.call('codex.app.stream.open', {'threadId': 'local-t1'}) as Map;
      final streamId = openRes['streamId'] as String;
      final frames = <Map<String, Object?>>[];
      final sub = client.events.listen((e) {
        if (e.event == 'codex.app.frame') {
          frames.add(Map<String, Object?>.from(e.data! as Map));
        }
      });

      final created = await CodexRemoteAdapter(client).createThread('/root/workspace');
      expect(created.id, 'local-t1');
      expect(sent.any((m) => m['method'] == 'initialize'), isTrue);
      expect(sent.any((m) => m['method'] == 'initialized'), isTrue);

      final turnId = await CodexRemoteAdapter(client).sendPrompt(
        'local-t1',
        'hello local',
        images: [(mediaType: 'image/png', bytes: Uint8List.fromList([0, 0, 0]))],
        skipResume: true,
      );
      expect(turnId, 'turn-local-1');

      // Simulate server-initiated approval request on stdout
      client.handleStdoutLine(jsonEncode({
        'jsonrpc': '2.0',
        'id': 9001,
        'method': 'item/commandExecution/requestApproval',
        'params': {'threadId': 'local-t1', 'command': 'ls -la'},
      }));
      // Simulate turn/completed with nested turn.threadId
      client.handleStdoutLine(jsonEncode({
        'method': 'turn/completed',
        'params': {'turn': {'id': 'turn-local-1', 'threadId': 'local-t1', 'status': 'completed'}},
      }));
      expect(frames, hasLength(2));
      expect(frames.first['streamId'], streamId);
      expect(frames.last['streamId'], streamId);
      final frameParams = (frames.first['frame']! as Map)['params']! as Map;
      final handle = frameParams['requestHandle'] as String;

      await client.call('codex.app.respond', {'requestHandle': handle, 'result': {'decision': 'accept'}});
      expect(sent.last['id'], 9001);
      expect((sent.last['result']! as Map)['decision'], 'accept');

      await sub.cancel();
      await client.close();
    });

    test('LocalCodexRpcClient responds to project/list immediately without upstream RPC wait', () async {
      var upstreamCalls = 0;
      late LocalCodexRpcClient client;
      client = LocalCodexRpcClient(
        defaultWorkspace: '/root/workspace',
        sendLine: (line) async {
          final msg = Map<String, Object?>.from(jsonDecode(line) as Map);
          if (msg['method'] == 'initialize') {
            client.handleStdoutLine(jsonEncode({'id': msg['id'], 'result': <String, Object?>{}}));
          } else if (msg['method'] == 'project/list') {
            upstreamCalls++;
          }
        },
      );
      final res = await client.call('codex.app.call', {'method': 'project/list', 'params': const <String, Object?>{}}) as Map;
      expect(upstreamCalls, 0);
      final data = res['data'] as List;
      expect(data, isNotEmpty);
      expect(((data.first as Map)['roots'] as List).first, {'path': '/root/workspace'});
      await client.close();
    });

    test('RemoteAgentDiskCache round-trips catalog, quota, models, and chat snapshots', () async {
      await RemoteAgentDiskCache.writeCatalog(
        'relay:h1|codex|',
        workspaces: const [RemoteAgentWorkspace(path: '/repo', name: 'repo', updatedAtMs: 100)],
        conversations: const [
          RemoteAgentConversation(id: 'c1', kind: RemoteAgentKind.codex, title: 'Saved Chat', updatedAtMs: 200),
        ],
      );
      final cat = await RemoteAgentDiskCache.readCatalog('relay:h1|codex|');
      expect(cat, isNotNull);
      expect(cat!.workspaces.single.path, '/repo');
      expect(cat.conversations.single.title, 'Saved Chat');

      final snap = RemoteQuotaSnapshot(
        kind: RemoteAgentKind.codex,
        planType: 'plus',
        fetchedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        groups: [
          RemoteQuotaGroup(
            name: 'Codex',
            fiveHour: RemoteQuotaWindow(
              id: '5h',
              label: '5h',
              windowType: '5h',
              remainingPercent: 84,
              resetsAt: DateTime.fromMillisecondsSinceEpoch(1700018000000),
            ),
          ),
        ],
      );
      await RemoteAgentDiskCache.writeQuota('relay:h1|codex|', snap);
      final restoredQuota = await RemoteAgentDiskCache.readQuota('relay:h1|codex|');
      expect(restoredQuota?.planType, 'plus');
      expect(restoredQuota?.groups.single.fiveHour?.remainingPercent, 84);

      await RemoteAgentDiskCache.writeChat(
        'relay:h1|codex||c1',
        const DiskCachedChat(
          conversation: RemoteAgentConversation(id: 'c1', kind: RemoteAgentKind.codex, title: 'Saved Chat'),
          entries: [
            RemoteChatEntry(id: 'u1', role: RemoteMessageRole.user, text: 'hi'),
            RemoteChatEntry(id: 'a1', role: RemoteMessageRole.assistant, text: 'hello', reasoning: 'think'),
          ],
          hasMoreHistory: false,
          oldestSeq: 1,
        ),
      );
      final restoredChat = await RemoteAgentDiskCache.readChat('relay:h1|codex||c1');
      expect(restoredChat?.entries.length, 2);
      expect(restoredChat?.entries.last.reasoning, 'think');
    });

    test('splitRemoteToolLabel maps Codex & Antigravity tool names to native DSH verb + summary', () {
      final cmd = splitRemoteToolLabel('命令: flutter test');
      expect(cmd.verb, '运行');
      expect(cmd.summary, 'flutter test');
      expect(cmd.isCode, isTrue);

      final edit = splitRemoteToolLabel('文件变更');
      expect(edit.verb, '编辑');
      expect(edit.summary, '');

      final read = splitRemoteToolLabel('read_file lib/main.dart');
      expect(read.verb, '读取');
      expect(read.summary, 'lib/main.dart');
      expect(read.isCode, isTrue);
    });

    test('reconcileLatestPage avoids duplicating truncated Antigravity seq-renumbered history', () {
      // Simulate prior truncated load (seq 1410..1441) vs fresh truncated load where
      // host dropped older turns and re-numbered events as 1650..1688 with brand-new IDs.
      const existing = [
        RemoteChatEntry(id: 'agy:s:u:1410', role: RemoteMessageRole.user, seq: 1410, text: 'old pc msg'),
        RemoteChatEntry(id: 'agy:s:a:1411', role: RemoteMessageRole.assistant, seq: 1411, text: 'old pc reply'),
        RemoteChatEntry(id: 'agy:s:u:1440', role: RemoteMessageRole.user, seq: 1440, text: 'recent msg'),
        RemoteChatEntry(id: 'agy:s:a:1441', role: RemoteMessageRole.assistant, seq: 1441, text: 'recent reply'),
      ];
      const latest = [
        RemoteChatEntry(id: 'agy:s:u:1650', role: RemoteMessageRole.user, seq: 1650, text: 'recent msg'),
        RemoteChatEntry(id: 'agy:s:a:1651', role: RemoteMessageRole.assistant, seq: 1651, text: 'recent reply'),
        RemoteChatEntry(id: 'agy:s:u:1680', role: RemoteMessageRole.user, seq: 1680, text: 'brand new msg'),
        RemoteChatEntry(id: 'agy:s:a:1681', role: RemoteMessageRole.assistant, seq: 1681, text: 'brand new reply'),
      ];

      final res = RemoteAgentChatController.reconcileLatestPage(existing, latest, keepStreaming: false);
      expect(res.replaced, isTrue);
      expect(res.entries.map((e) => e.text).toList(), [
        'recent msg',
        'recent reply',
        'brand new msg',
        'brand new reply',
      ]);
    });

    test('reconcileLatestPage preserves existing paginated list when tail content is unchanged', () {
      const existing = [
        RemoteChatEntry(id: 'agy:s:u:100', role: RemoteMessageRole.user, seq: 100, text: 'earlier loaded page'),
        RemoteChatEntry(id: 'agy:s:u:1440', role: RemoteMessageRole.user, seq: 1440, text: 'latest u'),
        RemoteChatEntry(id: 'agy:s:a:1441', role: RemoteMessageRole.assistant, seq: 1441, text: 'latest a'),
      ];
      // Same tail content even with re-numbered seqs/IDs -> keep existing pagination intact!
      const latest = [
        RemoteChatEntry(id: 'agy:s:u:1680', role: RemoteMessageRole.user, seq: 1680, text: 'latest u'),
        RemoteChatEntry(id: 'agy:s:a:1681', role: RemoteMessageRole.assistant, seq: 1681, text: 'latest a'),
      ];

      final res = RemoteAgentChatController.reconcileLatestPage(existing, latest, keepStreaming: false);
      expect(res.replaced, isFalse);
      expect(res.entries.length, 3);
    });

    test('filterPrependedOlderEntries trims seq>=beforeSeq and content-overlapping suffix', () {
      const current = [
        RemoteChatEntry(id: 'agy:s:u:100', role: RemoteMessageRole.user, seq: 100, text: 'msg B'),
        RemoteChatEntry(id: 'agy:s:a:101', role: RemoteMessageRole.assistant, seq: 101, text: 'reply B'),
      ];
      // Host re-numbered older page so msg B appears again with a new ID and seq=99 < 100.
      const olderPage = [
        RemoteChatEntry(id: 'agy:s:u:90', role: RemoteMessageRole.user, seq: 90, text: 'msg A'),
        RemoteChatEntry(id: 'agy:s:a:91', role: RemoteMessageRole.assistant, seq: 91, text: 'reply A'),
        RemoteChatEntry(id: 'agy:s:u:98', role: RemoteMessageRole.user, seq: 98, text: 'msg B'),
        RemoteChatEntry(id: 'agy:s:a:99', role: RemoteMessageRole.assistant, seq: 99, text: 'reply B'),
        RemoteChatEntry(id: 'agy:s:u:105', role: RemoteMessageRole.user, seq: 105, text: 'out of range'),
      ];

      final prepended = RemoteAgentChatController.filterPrependedOlderEntries(olderPage, current, beforeSeq: 100);
      expect(prepended.map((e) => e.text).toList(), ['msg A', 'reply A']);
    });

    test('reconcileLatestPage preserves unpersisted local-u optimistic message at tail', () {
      const existing = [
        RemoteChatEntry(id: 'agy:s:u:1', role: RemoteMessageRole.user, seq: 1, text: 'earlier'),
        RemoteChatEntry(id: 'local-u-123', role: RemoteMessageRole.user, text: 'just sent on phone'),
        RemoteChatEntry(id: 'local-a-124', role: RemoteMessageRole.assistant, text: 'streamed reply'),
      ];
      const latest = [
        RemoteChatEntry(id: 'agy:s:u:1', role: RemoteMessageRole.user, seq: 1, text: 'earlier'),
        RemoteChatEntry(id: 'agy:s:a:2', role: RemoteMessageRole.assistant, seq: 2, text: 'older reply'),
      ];

      final res = RemoteAgentChatController.reconcileLatestPage(existing, latest, keepStreaming: false);
      expect(res.replaced, isTrue);
      expect(res.entries.map((e) => e.text).toList(), [
        'earlier',
        'older reply',
        'just sent on phone',
        'streamed reply',
      ]);
    });

    test('AgyAcpAdapter.loadHistory retries cleanly when host returns ACP_PROCESS_LIMIT', () async {
      var attempts = 0;
      final rpc = _FakeRemoteRpcClient((method, params) {
        expect(method, 'agent.acp.call');
        attempts++;
        if (attempts == 1) {
          throw const RemoteRpcException('ACP_PROCESS_LIMIT', 'A Antigravity history read is already in progress.');
        }
        return {
          'running': false,
          'hasMore': false,
          'events': [
            {
              'type': 'event',
              'event': {
                'type': 'user/message',
                'seq': 1,
                'data': {'id': 'u1', 'role': 'user', 'content': [{'type': 'text', 'text': 'recovered'}]},
              },
            },
          ],
        };
      });

      final history = await AgyAcpAdapter(rpc).loadHistory('s-busy');
      expect(attempts, 2);
      expect(history.entries.single.text, 'recovered');
    });
  });
}
