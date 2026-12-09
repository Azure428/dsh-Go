// [custom:remote-agents]
// Widget tests verifying RemoteAgentChatScreen renders populated conversations,
// streaming turns, approval cards, and new-chat states with zero Flutter layout
// or ParentDataWidget errors (prevents release-mode gray ErrorWidget overlays).

import 'package:dsh_app/remote_agents/remote_agent_models.dart';
import 'package:dsh_app/remote_agents/remote_agent_state.dart';
import 'package:dsh_app/remote_agents/ui/remote_agent_chat_screen.dart';
import 'package:dsh_app/remote_agents/ui/remote_agent_chat_widgets.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart';

class _StubRemoteBackend extends RemoteAgentBackendController {
  _StubRemoteBackend(this._kind);
  final RemoteAgentKind _kind;

  @override
  RemoteAgentKind build() => _kind;
}

class _StubRemoteCatalog extends RemoteAgentCatalogController {
  _StubRemoteCatalog(this._initial);
  final RemoteAgentCatalogState _initial;

  @override
  RemoteAgentCatalogState build() => _initial;
}

class _StubRemoteChat extends RemoteAgentChatController {
  _StubRemoteChat(this._initial);
  final RemoteAgentChatState _initial;

  @override
  RemoteAgentChatState build() => _initial;
}

class _StubRemoteQuota extends RemoteAgentQuotaController {
  _StubRemoteQuota(this._initial);
  final RemoteQuotaState _initial;

  @override
  RemoteQuotaState build() => _initial;
}

class _StubActiveHost extends ActiveHostController {
  _StubActiveHost(this._host);
  final HostRef _host;

  @override
  HostRef build() => _host;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('RemoteAgentChatScreen renders populated conversation without ParentDataWidget/ErrorWidget errors', (
    tester,
  ) async {
    usePhoneSurface(tester);

    const conv = RemoteAgentConversation(
      id: 'agy-1',
      kind: RemoteAgentKind.antigravity,
      backendId: 'antigravity',
      title: 'dsh-go扩展',
      cwd: r'C:\repo\dsh-go',
    );
    final chatState = RemoteAgentChatState(
      conversation: conv,
      permissionPreset: 'danger-full-access',
      models: const [
        RemoteModelOption(id: 'gemini-4-carbon', name: 'Gemini 4 Carbon'),
        RemoteModelOption(id: 'claude-opus-5', name: 'Claude Opus 5'),
      ],
      selectedModel: const RemoteModelSelection(modelId: 'gemini-4-carbon', modelName: 'Gemini 4 Carbon'),
      entries: const [
        RemoteChatEntry(
          id: 'u1',
          role: RemoteMessageRole.user,
          text: '检查对话排版和模型选择',
        ),
        RemoteChatEntry(
          id: 'a1',
          role: RemoteMessageRole.assistant,
          reasoning: '正在核对自定义布局与模型列表拉取逻辑',
          tools: [
            RemoteToolStep(
              id: 't1',
              name: '读取: app/lib/remote_agents/ui/remote_agent_chat_screen.dart',
              status: 'completed',
              output: 'OK',
            ),
          ],
          text: '1. 已修复 LayoutBuilder 包裹 Stack。\n2. 已对齐原生思考与工具条。',
        ),
      ],
      pendingApprovals: const [
        RemoteApprovalRequest(
          kind: RemoteAgentKind.antigravity,
          requestHandle: 'req-1',
          toolName: '运行命令',
          detail: 'flutter test',
          method: 'commandExecution',
        ),
      ],
    );

    final errors = <FlutterErrorDetails>[];
    final prevOnError = FlutterError.onError;
    FlutterError.onError = (details) => errors.add(details);
    addTearDown(() => FlutterError.onError = prevOnError);

    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.light,
        overrides: [
          activeHostProvider.overrideWith(() => _StubActiveHost(const HostRef.relay('relay-1'))),
          settingsProvider.overrideWith(() => FakeSettings(const AppSettings())),
          remoteAgentBackendProvider.overrideWith(() => _StubRemoteBackend(RemoteAgentKind.antigravity)),
          remoteAgentCapabilitiesProvider.overrideWithValue(
            const RemoteAgentCapabilities(
              codex: true,
              antigravity: true,
              agyBackends: [AcpBackendOption(id: 'antigravity', label: '桌面端')],
            ),
          ),
          remoteAgentRpcProvider.overrideWithValue(null),
          remoteAgentCatalogProvider.overrideWith(
            () => _StubRemoteCatalog(
              const RemoteAgentCatalogState(
                kind: RemoteAgentKind.antigravity,
                conversations: [conv],
              ),
            ),
          ),
          remoteAgentChatProvider.overrideWith(() => _StubRemoteChat(chatState)),
          remoteAgentQuotaProvider.overrideWith(() => _StubRemoteQuota(const RemoteQuotaState())),
        ],
        home: AppBackdrop(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            resizeToAvoidBottomInset: false,
            body: RemoteAgentChatScreen(onOpenDrawer: () {}),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(errors, isEmpty, reason: errors.map((e) => e.exceptionAsString()).join('\n'));
    expect(find.byType(ErrorWidget), findsNothing);
    expect(find.text('dsh-go扩展'), findsOneWidget);
    expect(find.byType(RemoteJumpToBottom), findsOneWidget);
    expect(find.byType(RemoteApprovalCard), findsOneWidget);
    expect(find.textContaining('检查对话排版和模型选择'), findsOneWidget);
  });

  testWidgets('RemoteAgentChatScreen renders New Chat state cleanly without errors', (tester) async {
    usePhoneSurface(tester);

    final errors = <FlutterErrorDetails>[];
    final prevOnError = FlutterError.onError;
    FlutterError.onError = (details) => errors.add(details);
    addTearDown(() => FlutterError.onError = prevOnError);

    await tester.pumpWidget(
      goldenApp(
        brightness: Brightness.dark,
        overrides: [
          activeHostProvider.overrideWith(() => _StubActiveHost(const HostRef.relay('relay-1'))),
          settingsProvider.overrideWith(() => FakeSettings(const AppSettings())),
          remoteAgentBackendProvider.overrideWith(() => _StubRemoteBackend(RemoteAgentKind.antigravity)),
          remoteAgentCapabilitiesProvider.overrideWithValue(
            const RemoteAgentCapabilities(
              codex: true,
              antigravity: true,
              agyBackends: [AcpBackendOption(id: 'antigravity', label: '桌面端')],
            ),
          ),
          remoteAgentRpcProvider.overrideWithValue(null),
          remoteAgentCatalogProvider.overrideWith(
            () => _StubRemoteCatalog(const RemoteAgentCatalogState(kind: RemoteAgentKind.antigravity)),
          ),
          remoteAgentChatProvider.overrideWith(
            () => _StubRemoteChat(
              const RemoteAgentChatState(
                models: [RemoteModelOption(id: 'gemini-4-carbon', name: 'Gemini 4 Carbon')],
                selectedModel: RemoteModelSelection(modelId: 'gemini-4-carbon', modelName: 'Gemini 4 Carbon'),
              ),
            ),
          ),
          remoteAgentQuotaProvider.overrideWith(() => _StubRemoteQuota(const RemoteQuotaState())),
        ],
        home: AppBackdrop(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            resizeToAvoidBottomInset: false,
            body: RemoteAgentChatScreen(onOpenDrawer: () {}),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(errors, isEmpty, reason: errors.map((e) => e.exceptionAsString()).join('\n'));
    expect(find.byType(ErrorWidget), findsNothing);
    expect(find.text('新对话'), findsOneWidget);
  });
}
