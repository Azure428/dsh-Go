// [custom:remote-agents]
// Native DSH-Go-styled chat screen for remote Codex and Antigravity sessions.
// Reuses DSH Go's WallpaperBackdrop, GlassSurface, DshSurfaces, AppShape, and MarkdownBody.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/connection_state.dart';
import '../../ui/chat/render/markdown_body.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';

class RemoteAgentChatScreen extends ConsumerStatefulWidget {
  const RemoteAgentChatScreen({super.key, required this.onOpenDrawer});

  final VoidCallback onOpenDrawer;

  @override
  ConsumerState<RemoteAgentChatScreen> createState() => _RemoteAgentChatScreenState();
}

class _RemoteAgentChatScreenState extends ConsumerState<RemoteAgentChatScreen> {
  final _inputController = TextEditingController();
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _inputController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }

  Future<void> _send() async {
    final text = _inputController.text.trim();
    if (text.isEmpty) return;
    _inputController.clear();
    _scrollToBottom();
    await ref.read(remoteAgentChatProvider.notifier).sendMessage(text);
    _scrollToBottom();
  }

  Future<void> _newChat() async {
    final catalog = ref.read(remoteAgentCatalogProvider);
    final cwd = catalog.selectedWorkspacePath ?? (catalog.workspaces.isNotEmpty ? catalog.workspaces.first.path : null);
    if (cwd == null || cwd.isEmpty) {
      widget.onOpenDrawer();
      return;
    }
    try {
      final created = await ref.read(remoteAgentCatalogProvider.notifier).createConversation(cwd);
      if (created != null) {
        unawaited(ref.read(remoteAgentChatProvider.notifier).openConversation(created));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('新建对话失败: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final backend = ref.watch(remoteAgentBackendProvider);
    final chat = ref.watch(remoteAgentChatProvider);
    final hostLabel = ref.watch(activeConnectionProvider).value?.label ?? '远程主机';
    final scheme = Theme.of(context).colorScheme;
    final surfaces = DshSurfaces.of(context);
    final topPad = MediaQuery.paddingOf(context).top;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final bottomPad = MediaQuery.paddingOf(context).bottom;

    ref.listen<int>(remoteAgentChatProvider.select((s) => s.entries.length), (prev, next) {
      if (next > (prev ?? 0)) _scrollToBottom();
    });

    final title = chat.conversation?.title ?? '${backend.label} 新对话';
    final statusText = chat.streaming
        ? '生成中…'
        : (chat.loading ? '加载记录…' : '${backend.label} · $hostLabel');

    return Column(
      children: [
        // Floating glass chrome header matching DSH Go's ChatHeader
        Padding(
          padding: EdgeInsets.fromLTRB(12, topPad + 8, 12, 8),
          child: Row(
            children: [
              GlassSurface(
                tier: GlassTier.chrome,
                circle: true,
                padding: const EdgeInsets.all(10),
                onTap: widget.onOpenDrawer,
                child: Icon(Icons.menu_rounded, size: 20, color: scheme.onSurface),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GlassSurface(
                  tier: GlassTier.chrome,
                  stadium: true,
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                  onTap: widget.onOpenDrawer,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Row(
                        children: [
                          Container(
                            width: 6,
                            height: 6,
                            margin: const EdgeInsets.only(right: 5),
                            decoration: BoxDecoration(
                              color: chat.streaming ? const Color(0xFF22C55E) : scheme.primary,
                              shape: BoxShape.circle,
                            ),
                          ),
                          Expanded(
                            child: Text(
                              statusText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              GlassSurface(
                tier: GlassTier.chrome,
                circle: true,
                padding: const EdgeInsets.all(10),
                onTap: _newChat,
                child: Icon(Icons.add_rounded, size: 20, color: scheme.onSurface),
              ),
            ],
          ),
        ),

        // Error banner
        if (chat.error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: GlassSurface(
              tier: GlassTier.card,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(Icons.warning_amber_rounded, size: 17, color: scheme.error),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(chat.error!, style: TextStyle(fontSize: 12.5, color: scheme.error)),
                  ),
                ],
              ),
            ),
          ),

        // Messages list
        Expanded(
          child: chat.loading && chat.entries.isEmpty
              ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
              : chat.entries.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(28),
                    child: GlassSurface(
                      tier: GlassTier.card,
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            backend == RemoteAgentKind.codex ? Icons.terminal_rounded : Icons.auto_awesome_rounded,
                            size: 28,
                            color: scheme.primary,
                          ),
                          const SizedBox(height: 10),
                          Text(
                            '已切换到远程 ${backend.label}',
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: scheme.onSurface),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            chat.conversation == null
                                ? '直接发送消息开始新对话，或左滑打开抽屉选择已有会话。'
                                : '在下方输入消息即可远程驱动电脑上的 ${backend.label}。',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.fromLTRB(AppSpace.gutter, 8, AppSpace.gutter, 16),
                  itemCount: chat.entries.length,
                  itemBuilder: (context, index) {
                    final entry = chat.entries[index];
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 14),
                      child: _ChatEntryTile(entry: entry, surfaces: surfaces),
                    );
                  },
                ),
        ),

        // Pending tool approval cards
        for (final req in chat.pendingApprovals)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: GlassSurface(
              tier: GlassTier.card,
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.shield_outlined, size: 18, color: scheme.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          req.toolName,
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: scheme.onSurface),
                        ),
                      ),
                    ],
                  ),
                  if (req.detail != null && req.detail!.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      req.detail!,
                      maxLines: 5,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      OutlinedButton(
                        onPressed: () => ref.read(remoteAgentChatProvider.notifier).respondApproval(req, allow: false),
                        child: const Text('拒绝'),
                      ),
                      const SizedBox(width: 10),
                      FilledButton(
                        onPressed: () => ref.read(remoteAgentChatProvider.notifier).respondApproval(req, allow: true),
                        child: const Text('允许'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

        // Floating glass composer
        Padding(
          padding: EdgeInsets.fromLTRB(12, 4, 12, (bottomInset > 0 ? bottomInset : bottomPad) + 10),
          child: GlassSurface(
            tier: GlassTier.chrome,
            borderRadius: AppShape.radiusXl,
            padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: TextField(
                    controller: _inputController,
                    minLines: 1,
                    maxLines: 5,
                    textInputAction: TextInputAction.newline,
                    decoration: InputDecoration(
                      hintText: '给远程 ${backend.label} 发消息…',
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      filled: false,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 8),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (chat.streaming)
                  IconButton.filled(
                    style: IconButton.styleFrom(backgroundColor: scheme.errorContainer, foregroundColor: scheme.error),
                    tooltip: '停止生成',
                    onPressed: () => ref.read(remoteAgentChatProvider.notifier).interrupt(),
                    icon: const Icon(Icons.stop_rounded, size: 20),
                  )
                else
                  IconButton.filled(
                    tooltip: '发送',
                    onPressed: _send,
                    icon: const Icon(Icons.arrow_upward_rounded, size: 20),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ChatEntryTile extends StatelessWidget {
  const _ChatEntryTile({required this.entry, required this.surfaces});

  final RemoteChatEntry entry;
  final DshSurfaces surfaces;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (entry.role == RemoteMessageRole.user) {
      return Align(
        alignment: AlignmentDirectional.centerEnd,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.82),
          child: Material(
            color: surfaces.userBubble,
            shape: AppShape.bubble,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: SelectableText(
                entry.text,
                style: TextStyle(fontSize: 15, height: 1.45, color: surfaces.onUserBubble),
              ),
            ),
          ),
        ),
      );
    }

    if (entry.role == RemoteMessageRole.error) {
      return GlassSurface(
        tier: GlassTier.card,
        padding: const EdgeInsets.all(12),
        child: Text(entry.text, style: TextStyle(color: scheme.error, fontSize: 13.5)),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (entry.reasoning.isNotEmpty) ...[
          _CollapsibleSection(
            icon: Icons.psychology_outlined,
            title: entry.streaming && entry.text.isEmpty ? '思考中…' : '思考过程',
            initiallyExpanded: false,
            child: MarkdownBody(text: entry.reasoning, secondary: true, streaming: entry.streaming && entry.text.isEmpty),
          ),
          const SizedBox(height: 8),
        ],
        if (entry.tools.isNotEmpty) ...[
          _CollapsibleSection(
            icon: Icons.build_outlined,
            title: '工具调用 (${entry.tools.length})',
            initiallyExpanded: entry.tools.any((t) => t.isRunning),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final tool in entry.tools)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              tool.isFailed
                                  ? Icons.error_outline_rounded
                                  : (tool.isRunning ? Icons.timelapse_rounded : Icons.check_circle_outline_rounded),
                              size: 14,
                              color: tool.isFailed
                                  ? scheme.error
                                  : (tool.isRunning ? scheme.primary : const Color(0xFF22C55E)),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                tool.name,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: scheme.onSurface),
                              ),
                            ),
                          ],
                        ),
                        if (tool.output != null && tool.output!.trim().isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
                              borderRadius: AppShape.radiusSm,
                            ),
                            child: SelectableText(
                              tool.output!.length > 1200 ? '${tool.output!.substring(0, 1200)}…' : tool.output!,
                              style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: scheme.onSurfaceVariant),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (entry.text.isNotEmpty)
          MarkdownBody(text: entry.text, streaming: entry.streaming)
        else if (entry.streaming && entry.reasoning.isEmpty && entry.tools.isEmpty)
          Row(
            children: [
              const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 8),
              Text('正在等待响应…', style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant)),
            ],
          ),
      ],
    );
  }
}

class _CollapsibleSection extends StatefulWidget {
  const _CollapsibleSection({
    required this.icon,
    required this.title,
    required this.child,
    this.initiallyExpanded = false,
  });

  final IconData icon;
  final String title;
  final Widget child;
  final bool initiallyExpanded;

  @override
  State<_CollapsibleSection> createState() => _CollapsibleSectionState();
}

class _CollapsibleSectionState extends State<_CollapsibleSection> {
  late bool _expanded = widget.initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return GlassSurface(
      tier: GlassTier.card,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Row(
              children: [
                Icon(widget.icon, size: 15, color: scheme.onSurfaceVariant),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    widget.title,
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: scheme.onSurfaceVariant),
                  ),
                ),
                Icon(
                  _expanded ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                  size: 18,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
          if (_expanded) ...[
            const SizedBox(height: 8),
            widget.child,
          ],
        ],
      ),
    );
  }
}
