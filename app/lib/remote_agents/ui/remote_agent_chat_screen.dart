// [custom:remote-agents]
// Native DSH-Go-styled chat screen for remote Codex and Antigravity sessions.
// Reuses DSH Go's GlassSurface, DshSurfaces, AppShape, FileGlyph, and MarkdownBody,
// with native-style model/effort pills, mode/permission switcher, clickable files,
// workspace browser, inline images, and paginated history loading.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/connection_state.dart';
import '../../ui/chat/render/markdown_body.dart';
import '../../ui/files/file_glyph.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';
import 'remote_agent_file_viewer.dart';
import 'remote_agent_model_sheet.dart';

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
    final caps = ref.watch(remoteAgentCapabilitiesProvider);
    final activeAgyBackend = ref.watch(remoteAgentAgyBackendProvider);
    final chat = ref.watch(remoteAgentChatProvider);
    final hostLabel = ref.watch(activeConnectionProvider).value?.label ?? '远程主机';
    final scheme = Theme.of(context).colorScheme;
    final surfaces = DshSurfaces.of(context);
    final topPad = MediaQuery.paddingOf(context).top;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final bottomPad = MediaQuery.paddingOf(context).bottom;

    // Only auto-scroll to bottom when appending new entries (not when loading older history).
    ref.listen<(int, bool)>(
      remoteAgentChatProvider.select((s) => (s.entries.length, s.loadingOlder)),
      (prev, next) {
        final prevCount = prev?.$1 ?? 0;
        final wasLoadingOlder = prev?.$2 ?? false;
        if (!wasLoadingOlder && !next.$2 && next.$1 > prevCount) {
          _scrollToBottom();
        }
      },
    );

    final agyProfileLabel = backend == RemoteAgentKind.antigravity
        ? (caps.agyBackendById(activeAgyBackend)?.label ?? '桌面端')
        : null;
    final backendDisplay = agyProfileLabel != null ? 'AGY $agyProfileLabel' : backend.label;
    final title = chat.conversation?.title ?? '$backendDisplay 新对话';
    final statusText = chat.streaming
        ? '生成中…'
        : (chat.loading ? '加载记录…' : '$backendDisplay · $hostLabel');

    final selectedModel = chat.selectedModel;
    final modelPillText = () {
      if (selectedModel != null) {
        final eff = selectedModel.reasoningEffort;
        return (eff != null && eff.isNotEmpty)
            ? '${selectedModel.displayName} · ${formatRemoteEffortLabel(eff)}'
            : selectedModel.displayName;
      }
      if (chat.loadingModels) return '加载模型…';
      return '选择模型';
    }();

    final modeOrPermText = () {
      final mode = chat.currentMode;
      if (mode != null) return mode.name;
      return formatRemotePermissionLabel(chat.permissionPreset);
    }();

    final itemCount = chat.entries.length + (chat.hasMoreHistory ? 1 : 0);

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
              if (chat.conversation != null) ...[
                const SizedBox(width: 6),
                GlassSurface(
                  tier: GlassTier.chrome,
                  circle: true,
                  padding: const EdgeInsets.all(10),
                  onTap: () => unawaited(showRemoteWorkspaceBrowser(context, ref)),
                  child: Icon(Icons.folder_open_rounded, size: 19, color: scheme.onSurface),
                ),
              ],
              const SizedBox(width: 6),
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
                            '已切换到远程 $backendDisplay',
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: scheme.onSurface),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            chat.conversation == null
                                ? '直接发送消息开始新对话，或左滑打开抽屉选择已有会话。'
                                : '在下方可切换模型与权限，直接输入消息即可驱动电脑上的 $backendDisplay。',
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
                  itemCount: itemCount,
                  itemBuilder: (context, index) {
                    if (chat.hasMoreHistory && index == 0) {
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 14),
                        child: Center(
                          child: GlassSurface(
                            tier: GlassTier.pill,
                            stadium: true,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                            onTap: chat.loadingOlder
                                ? null
                                : () => unawaited(ref.read(remoteAgentChatProvider.notifier).loadOlderHistory()),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (chat.loadingOlder)
                                  const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2))
                                else
                                  Icon(Icons.history_rounded, size: 15, color: scheme.primary),
                                const SizedBox(width: 6),
                                Text(
                                  chat.loadingOlder ? '加载更早消息…' : '加载更早消息',
                                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: scheme.primary),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }
                    final entry = chat.entries[chat.hasMoreHistory ? index - 1 : index];
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 14),
                      child: _ChatEntryTile(
                        entry: entry,
                        surfaces: surfaces,
                        onOpenFile: (path) => unawaited(openRemoteFilePreview(context, ref, path)),
                        onExpandDetail: (toolId, detailId) => unawaited(
                          ref.read(remoteAgentChatProvider.notifier).expandToolDetail(entry.id, toolId, detailId),
                        ),
                      ),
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

        // Floating glass composer matching native DSH Go layout (input + control pills row)
        Padding(
          padding: EdgeInsets.fromLTRB(12, 4, 12, (bottomInset > 0 ? bottomInset : bottomPad) + 10),
          child: GlassSurface(
            tier: GlassTier.chrome,
            borderRadius: AppShape.radiusXl,
            padding: const EdgeInsets.fromLTRB(14, 6, 8, 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: _inputController,
                  minLines: 1,
                  maxLines: 5,
                  textInputAction: TextInputAction.newline,
                  decoration: InputDecoration(
                    hintText: '给远程 $backendDisplay 发消息…',
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    filled: false,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _ComposerPill(
                              icon: Icons.auto_awesome_rounded,
                              label: modelPillText,
                              onTap: () => unawaited(showRemoteModelSheet(context, ref)),
                            ),
                            const SizedBox(width: 6),
                            _ComposerPill(
                              icon: chat.permissionPreset == 'danger-full-access'
                                  ? Icons.bolt_rounded
                                  : Icons.shield_outlined,
                              label: modeOrPermText,
                              accentColor: chat.permissionPreset == 'danger-full-access'
                                  ? const Color(0xFFF59E0B)
                                  : null,
                              onTap: () => unawaited(showRemoteModeAndPermissionSheet(context, ref)),
                            ),
                            if (chat.conversation != null) ...[
                              const SizedBox(width: 6),
                              _ComposerPill(
                                icon: Icons.folder_outlined,
                                label: '文件',
                                onTap: () => unawaited(showRemoteWorkspaceBrowser(context, ref)),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (chat.streaming)
                      IconButton.filled(
                        style: IconButton.styleFrom(
                          backgroundColor: scheme.errorContainer,
                          foregroundColor: scheme.error,
                          minimumSize: const Size(38, 38),
                        ),
                        tooltip: '停止生成',
                        onPressed: () => ref.read(remoteAgentChatProvider.notifier).interrupt(),
                        icon: const Icon(Icons.stop_rounded, size: 20),
                      )
                    else
                      IconButton.filled(
                        style: IconButton.styleFrom(minimumSize: const Size(38, 38)),
                        tooltip: '发送',
                        onPressed: _send,
                        icon: const Icon(Icons.arrow_upward_rounded, size: 20),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ComposerPill extends StatelessWidget {
  const _ComposerPill({
    required this.icon,
    required this.label,
    required this.onTap,
    this.accentColor,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final Color? accentColor;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fg = accentColor ?? scheme.onSurface;
    return Material(
      color: (accentColor ?? scheme.onSurface).withValues(alpha: 0.07),
      shape: const StadiumBorder(),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: accentColor ?? scheme.primary),
              const SizedBox(width: 5),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 160),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: fg),
                ),
              ),
              const SizedBox(width: 2),
              Icon(Icons.keyboard_arrow_down_rounded, size: 14, color: scheme.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChatEntryTile extends StatelessWidget {
  const _ChatEntryTile({
    required this.entry,
    required this.surfaces,
    required this.onOpenFile,
    required this.onExpandDetail,
  });

  final RemoteChatEntry entry;
  final DshSurfaces surfaces;
  final ValueChanged<String> onOpenFile;
  final void Function(String toolId, String detailId) onExpandDetail;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (entry.role == RemoteMessageRole.user) {
      return Align(
        alignment: AlignmentDirectional.centerEnd,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.84),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (entry.images.isNotEmpty) ...[
                _ImageStrip(images: entry.images),
                const SizedBox(height: 6),
              ],
              if (entry.text.isNotEmpty)
                Material(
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
              if (entry.filePaths.isNotEmpty) ...[
                const SizedBox(height: 6),
                _FilePathChips(paths: entry.filePaths, onTap: onOpenFile),
              ],
            ],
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
                    padding: const EdgeInsets.only(bottom: 8),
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
                        if (tool.filePaths.isNotEmpty) ...[
                          const SizedBox(height: 5),
                          _FilePathChips(paths: tool.filePaths, onTap: onOpenFile),
                        ],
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
                              tool.output!.length > 1400 ? '${tool.output!.substring(0, 1400)}…' : tool.output!,
                              style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: scheme.onSurfaceVariant),
                            ),
                          ),
                        ],
                        if (tool.remoteDetailId != null) ...[
                          const SizedBox(height: 4),
                          Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: TextButton.icon(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              ),
                              onPressed: () => onExpandDetail(tool.id, tool.remoteDetailId!),
                              icon: const Icon(Icons.unfold_more_rounded, size: 15),
                              label: const Text('展开完整输出', style: TextStyle(fontSize: 12)),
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
        if (entry.images.isNotEmpty) ...[
          _ImageStrip(images: entry.images),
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
        if (entry.filePaths.isNotEmpty) ...[
          const SizedBox(height: 8),
          _FilePathChips(paths: entry.filePaths, onTap: onOpenFile),
        ],
      ],
    );
  }
}

class _FilePathChips extends StatelessWidget {
  const _FilePathChips({required this.paths, required this.onTap});

  final List<String> paths;
  final ValueChanged<String> onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final path in paths.take(6))
          Material(
            color: scheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.55 : 0.7),
            shape: AppShape.outlined(scheme.outlineVariant.withValues(alpha: 0.45), radius: AppShape.sm),
            child: InkWell(
              borderRadius: AppShape.radiusSm,
              onTap: () => onTap(path),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(6, 5, 10, 5),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FileGlyph(name: remoteWorkspaceBasename(path), size: 20),
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 190),
                      child: Text(
                        remoteWorkspaceBasename(path),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: scheme.onSurface),
                      ),
                    ),
                    const SizedBox(width: 3),
                    Icon(Icons.open_in_new_rounded, size: 12, color: scheme.primary),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _ImageStrip extends ConsumerWidget {
  const _ImageStrip({required this.images});

  final List<RemoteChatImage> images;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final img in images) _RemoteInlineImageCard(image: img),
      ],
    );
  }
}

class _RemoteInlineImageCard extends ConsumerStatefulWidget {
  const _RemoteInlineImageCard({required this.image});

  final RemoteChatImage image;

  @override
  ConsumerState<_RemoteInlineImageCard> createState() => _RemoteInlineImageCardState();
}

class _RemoteInlineImageCardState extends ConsumerState<_RemoteInlineImageCard> {
  Uint8List? _bytes;
  bool _loading = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _initImage();
  }

  void _initImage() {
    final rawB64 = widget.image.base64Data;
    if (rawB64 != null && rawB64.isNotEmpty) {
      try {
        _bytes = base64Decode(rawB64);
        return;
      } catch (_) {
        _failed = true;
        return;
      }
    }
    if (widget.image.attachmentId != null || widget.image.path != null) {
      unawaited(_loadRemoteBytes());
    }
  }

  Future<void> _loadRemoteBytes() async {
    setState(() => _loading = true);
    try {
      Uint8List? data;
      final ctrl = ref.read(remoteAgentChatProvider.notifier);
      if (widget.image.attachmentId != null) {
        data = await ctrl.readCodexAttachment(widget.image.attachmentId!);
      } else if (widget.image.path != null) {
        final content = await ctrl.readWorkspaceFileBytes(widget.image.path!);
        data = content.bytes;
      }
      if (!mounted) return;
      setState(() {
        _bytes = data;
        _loading = false;
        _failed = data == null || data.isEmpty;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final title = widget.image.path != null ? remoteWorkspaceBasename(widget.image.path!) : '图片附件';
    if (_bytes != null) {
      return GestureDetector(
        onTap: () => unawaited(openRemoteImageViewer(context, title: title, bytes: _bytes!)),
        child: ClipRRect(
          borderRadius: AppShape.radiusMd,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 220, maxHeight: 180),
            child: Image.memory(_bytes!, fit: BoxFit.cover),
          ),
        ),
      );
    }
    return Container(
      width: 120,
      height: 84,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: AppShape.radiusMd,
      ),
      alignment: Alignment.center,
      child: _loading
          ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
          : InkWell(
              onTap: _failed ? _loadRemoteBytes : null,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.image_outlined, size: 22, color: scheme.onSurfaceVariant),
                  const SizedBox(height: 4),
                  Text(
                    _failed ? '点击重试' : title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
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
