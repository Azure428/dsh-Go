// [custom:remote-agents]
// Unified models for remote Codex and Antigravity (ACP) agents exposed by
// ds-harness-remote over the existing RemoteTunnelCarrier channel.

import 'package:flutter/foundation.dart';

/// Which backend is currently selected on a remote ds-harness-remote host.
enum RemoteAgentKind {
  dsh,
  codex,
  antigravity;

  String get label => switch (this) {
    RemoteAgentKind.dsh => 'DSH',
    RemoteAgentKind.codex => 'Codex',
    RemoteAgentKind.antigravity => 'Antigravity',
  };

  String get shortLabel => switch (this) {
    RemoteAgentKind.dsh => 'DSH',
    RemoteAgentKind.codex => 'Codex',
    RemoteAgentKind.antigravity => 'AGY',
  };
}

/// Capabilities advertised by the connected ds-harness-remote host.
@immutable
class RemoteAgentCapabilities {
  const RemoteAgentCapabilities({
    this.codex = false,
    this.antigravity = false,
    this.acpHistoryPage = false,
  });

  final bool codex;
  final bool antigravity;
  final bool acpHistoryPage;

  bool get hasAnyExtraAgent => codex || antigravity;

  bool supports(RemoteAgentKind kind) => switch (kind) {
    RemoteAgentKind.dsh => true,
    RemoteAgentKind.codex => codex,
    RemoteAgentKind.antigravity => antigravity,
  };

  List<RemoteAgentKind> get availableKinds => [
    RemoteAgentKind.dsh,
    if (codex) RemoteAgentKind.codex,
    if (antigravity) RemoteAgentKind.antigravity,
  ];

  @override
  bool operator ==(Object other) =>
      other is RemoteAgentCapabilities &&
      other.codex == codex &&
      other.antigravity == antigravity &&
      other.acpHistoryPage == acpHistoryPage;

  @override
  int get hashCode => Object.hash(codex, antigravity, acpHistoryPage);

  /// Parses `capabilities` and `workspaceTypes` from `RemoteHostSession`.
  static RemoteAgentCapabilities fromHostSession({
    required List<String> capabilities,
    Object? workspaceTypes,
  }) {
    final capSet = capabilities.toSet();
    final typeMap = <String, bool>{};
    if (workspaceTypes is List) {
      for (final raw in workspaceTypes) {
        if (raw is Map) {
          final id = raw['id'];
          final avail = raw['available'];
          if (id is String && avail is bool) {
            typeMap[id] = avail;
          }
        }
      }
    }

    bool isAvailable(String id, String capability) {
      if (!capSet.contains(capability)) return false;
      final explicit = typeMap[id];
      return explicit ?? true;
    }

    return RemoteAgentCapabilities(
      codex: isAvailable('codex', 'codex.appserver.v1'),
      antigravity: isAvailable('antigravity', 'agent.acp.antigravity.v1'),
      acpHistoryPage: capSet.contains('agent.acp.history.page.v1'),
    );
  }
}

/// A remote project/workspace root on the connected computer.
@immutable
class RemoteAgentWorkspace {
  const RemoteAgentWorkspace({
    required this.path,
    required this.name,
    this.updatedAtMs = 0,
  });

  final String path;
  final String name;
  final int updatedAtMs;
}

/// A single conversation/thread belonging to Codex or Antigravity.
@immutable
class RemoteAgentConversation {
  const RemoteAgentConversation({
    required this.id,
    required this.kind,
    required this.title,
    this.cwd,
    this.preview,
    this.model,
    this.status = 'idle',
    this.updatedAtMs = 0,
  });

  final String id;
  final RemoteAgentKind kind;
  final String title;
  final String? cwd;
  final String? preview;
  final String? model;
  final String status;
  final int updatedAtMs;

  bool get isRunning => status == 'running' || status == 'waiting';

  RemoteAgentConversation copyWith({
    String? title,
    String? preview,
    String? model,
    String? status,
    int? updatedAtMs,
  }) {
    return RemoteAgentConversation(
      id: id,
      kind: kind,
      title: title ?? this.title,
      cwd: cwd,
      preview: preview ?? this.preview,
      model: model ?? this.model,
      status: status ?? this.status,
      updatedAtMs: updatedAtMs ?? this.updatedAtMs,
    );
  }
}

enum RemoteMessageRole { user, assistant, system, error }

/// A collapsible tool execution or file-change entry inside an assistant turn.
@immutable
class RemoteToolStep {
  const RemoteToolStep({
    required this.id,
    required this.name,
    this.inputSummary,
    this.output,
    this.status = 'running',
  });

  final String id;
  final String name;
  final String? inputSummary;
  final String? output;
  final String status;

  bool get isRunning => status == 'running' || status == 'inProgress' || status == 'pending';
  bool get isFailed => status == 'failed' || status == 'declined';

  RemoteToolStep copyWith({
    String? name,
    String? inputSummary,
    String? output,
    String? status,
  }) {
    return RemoteToolStep(
      id: id,
      name: name ?? this.name,
      inputSummary: inputSummary ?? this.inputSummary,
      output: output ?? this.output,
      status: status ?? this.status,
    );
  }
}

/// A single rendered chat entry (user message, assistant reply with optional
/// reasoning/tool steps, or error banner).
@immutable
class RemoteChatEntry {
  const RemoteChatEntry({
    required this.id,
    required this.role,
    this.text = '',
    this.reasoning = '',
    this.tools = const [],
    this.streaming = false,
  });

  final String id;
  final RemoteMessageRole role;
  final String text;
  final String reasoning;
  final List<RemoteToolStep> tools;
  final bool streaming;

  RemoteChatEntry copyWith({
    String? text,
    String? reasoning,
    List<RemoteToolStep>? tools,
    bool? streaming,
  }) {
    return RemoteChatEntry(
      id: id,
      role: role,
      text: text ?? this.text,
      reasoning: reasoning ?? this.reasoning,
      tools: tools ?? this.tools,
      streaming: streaming ?? this.streaming,
    );
  }
}

/// An interactive tool/permission approval card waiting for the user's tap.
@immutable
class RemoteApprovalRequest {
  const RemoteApprovalRequest({
    required this.requestHandle,
    required this.kind,
    required this.toolName,
    this.detail,
    this.method,
  });

  final String requestHandle;
  final RemoteAgentKind kind;
  final String toolName;
  final String? detail;
  final String? method;
}

/// Extracts the last path component from a Windows or POSIX directory path.
String remoteWorkspaceBasename(String path) {
  final trimmed = path.replaceAll(RegExp(r'[/\\]+$'), '');
  if (trimmed.isEmpty) return path;
  final parts = trimmed.split(RegExp(r'[/\\]'));
  return parts.isEmpty ? trimmed : parts.last;
}
