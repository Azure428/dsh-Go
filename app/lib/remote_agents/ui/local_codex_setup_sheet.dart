// [custom:remote-agents]
// On-device PRoot Codex setup card & management bottom sheet:
// - 1-tap download & install official `@openai/codex-linux-arm64` into DSH-Go's Ubuntu PRoot
// - ChatGPT OAuth device-code sign-in OR OpenAI / custom compatible API key configuration
// - Start / stop / logout / upgrade controls

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../feel/feel.dart';
import '../../ui/common/app_sheet.dart';
import '../../ui/common/fluid_bits.dart';
import '../../ui/common/sheet_title_bar.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../local_codex_bridge.dart';

/// Opens the full Local Codex management & auth sheet.
Future<void> showLocalCodexSetupSheet(BuildContext context, WidgetRef ref) async {
  unawaited(ref.read(localCodexProvider.notifier).refreshStatus());
  await showAppSheet<void>(
    context,
    glass: true,
    isScrollControlled: true,
    builder: (_) => const _LocalCodexSheetBody(),
  );
}

/// Inline onboarding card displayed on Local Codex chat screen whenever local Codex
/// is not yet installed, authenticated, or started.
class LocalCodexSetupCard extends ConsumerStatefulWidget {
  const LocalCodexSetupCard({super.key, this.compact = false});

  final bool compact;

  @override
  ConsumerState<LocalCodexSetupCard> createState() => _LocalCodexSetupCardState();
}

class _LocalCodexSetupCardState extends ConsumerState<LocalCodexSetupCard> {
  final _apiKeyController = TextEditingController();
  final _baseUrlController = TextEditingController();
  bool _showApiKeyForm = false;
  bool _savingKey = false;

  @override
  void dispose() {
    _apiKeyController.dispose();
    _baseUrlController.dispose();
    super.dispose();
  }

  Future<void> _saveApiKey() async {
    final key = _apiKeyController.text.trim();
    if (key.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('请先输入 API Key')));
      return;
    }
    setState(() => _savingKey = true);
    try {
      await ref.read(localCodexProvider.notifier).configureApiKey(
            apiKey: key,
            baseUrl: _baseUrlController.text.trim(),
          );
      if (mounted) {
        setState(() => _showApiKeyForm = false);
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已保存 API Key 并启动本机 Codex')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('保存失败：$e')));
      }
    } finally {
      if (mounted) setState(() => _savingKey = false);
    }
  }

  static const _kChatGptSecurityUrl = 'https://chatgpt.com/#settings/Security';

  Future<void> _openDeviceUrl(String url, String? code) async {
    if (code != null && code.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: code));
    }
    final uri = Uri.tryParse(url);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
    if (mounted && code != null && code.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('已复制设备码 $code 并打开登录页')));
    }
  }

  Future<void> _openSecuritySettings() async {
    await Clipboard.setData(const ClipboardData(text: _kChatGptSecurityUrl));
    final uri = Uri.parse(_kChatGptSecurityUrl);
    final ok = await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
    if (!ok) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已复制安全设置链接；请勿用 ChatGPT App 打开，在浏览器「设置 → 安全」开启 Codex 设备码登录')),
      );
    }
  }

  Future<void> _showDiagnosticsSheet() async {
    Feel.tick();
    final logs = await ref.read(localCodexProvider.notifier).fetchDiagnostics();
    if (!mounted) return;
    final text = logs.isEmpty ? '暂无运行日志（本机 Codex 尚未输出 stderr 或事件）' : logs.join('\n');
    await showAppSheet<void>(
      context,
      glass: true,
      isScrollControlled: true,
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.72),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar(
                '本机 Codex 诊断日志',
                actions: [
                  IconButton(
                    tooltip: '复制全部日志',
                    icon: const Icon(AppIcons.copy, size: 19),
                    onPressed: () {
                      unawaited(Clipboard.setData(ClipboardData(text: text)));
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制诊断日志')));
                    },
                  ),
                ],
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: ShapeDecoration(
                      color: DshColors.of(sheetCtx).codeWellBg,
                      shape: AppShape.card,
                    ),
                    child: SelectableText(
                      text,
                      style: AppType.monoSmall(color: DshColors.of(sheetCtx).codeWellFg),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final status = ref.watch(localCodexProvider);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);

    return GlassSurface(
      tier: GlassTier.card,
      borderRadius: AppShape.radiusLg,
      padding: EdgeInsets.all(widget.compact ? 14 : 18),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: ShapeDecoration(
                  color: colors.primary.withValues(alpha: 0.12),
                  shape: Squircle.border(10),
                ),
                child: Icon(Icons.terminal_rounded, size: 20, color: colors.primary),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '本机 Codex (PRoot Linux ARM64)',
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    Text(
                      status.installed
                          ? '已安装 ${status.version ?? ''} · ${status.running ? '运行中' : (status.starting ? '启动中…' : '未启动')}'
                          : '运行于 DSH-Go 内置 Ubuntu 24.04 容器，按需下载不占 APK 体积',
                      style: TextStyle(fontSize: 11.5, color: dsh.textTertiary),
                    ),
                  ],
                ),
              ),
              StatusDot(
                tone: status.running
                    ? StatusTone.ok
                    : (status.starting || status.installing || status.loggingIn ? StatusTone.busy : StatusTone.idle),
                size: 8,
              ),
            ],
          ),
          if (status.lastError != null && status.lastError!.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: colors.errorContainer.withValues(alpha: 0.45),
                borderRadius: AppShape.radiusSm,
              ),
              child: Text(
                status.lastError!,
                style: TextStyle(fontSize: 12, color: colors.error),
              ),
            ),
          ],
          const SizedBox(height: 12),

          // Stage 1: Rootfs not yet unpacked
          if (!status.rootfsInstalled) ...[
            Text(
              '本机 Ubuntu 运行时尚未初始化。请先切回 DSH 并启动一次本机引擎，完成后即可一键安装本机 Codex。',
              style: TextStyle(fontSize: 12.5, color: colors.onSurfaceVariant, height: 1.45),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: () => unawaited(ref.read(localCodexProvider.notifier).refreshStatus()),
              icon: const Icon(Icons.refresh_rounded, size: 17),
              label: const Text('重新检测运行时'),
            ),
          ]
          // Stage 2: Installing
          else if (status.installing) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: LinearProgressIndicator(
                value: status.installProgress > 0 ? status.installProgress : null,
                minHeight: 6,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              status.installMessage ?? '正在下载并部署本机 Codex…',
              style: TextStyle(fontSize: 12.5, color: colors.onSurfaceVariant),
            ),
          ]
          // Stage 3: Not installed yet
          else if (!status.installed) ...[
            Text(
              '将从国内 npmmirror 镜像（自动回退 npmjs / GitHub Releases）按需流式下载官方 @openai/codex ARM64 静态二进制（约 110–150 MB）并写入 PRoot 兼容配置。',
              style: TextStyle(fontSize: 12.5, color: colors.onSurfaceVariant, height: 1.45),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: () => unawaited(ref.read(localCodexProvider.notifier).install()),
              icon: const Icon(Icons.download_rounded, size: 18),
              label: const Text('一键安装本机 Codex'),
            ),
          ]
          // Stage 4: Device login in progress
          else if (status.loggingIn) ...[
            Text(
              '正在等待 ChatGPT 账号设备码授权…',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: colors.onSurface),
            ),
            const SizedBox(height: 8),
            if (status.deviceCode != null && status.deviceCode!.isNotEmpty) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: colors.primary.withValues(alpha: 0.1),
                  borderRadius: AppShape.radiusMd,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: SelectableText(
                        status.deviceCode!,
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 2,
                          color: colors.primary,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '复制设备码',
                      icon: Icon(AppIcons.copy, size: 18, color: colors.primary),
                      onPressed: () {
                        unawaited(Clipboard.setData(ClipboardData(text: status.deviceCode!)));
                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制设备码')));
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '1. 点下方按钮打开浏览器并粘贴设备码（如提示“会话已结束”，先点“登录”）。\n'
                '2. 若提示“请启用设备代码登录”且「继续」按钮为灰色，需先在网页版 ChatGPT（非手机 App）开启该开关，再取消并重新获取设备码。',
                style: TextStyle(fontSize: 11.5, color: dsh.textTertiary, height: 1.45),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => unawaited(_openSecuritySettings()),
                  icon: const Icon(Icons.security_rounded, size: 15),
                  label: const Text('打开网页版 ChatGPT 安全设置', style: TextStyle(fontSize: 12)),
                ),
              ),
            ] else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(
                  children: [
                    QuietArc(size: 16, color: colors.primary),
                    const SizedBox(width: 8),
                    const Text('正在向 OpenAI 请求设备验证码…', style: TextStyle(fontSize: 12.5)),
                  ],
                ),
              ),
            const SizedBox(height: 10),
            Row(
              children: [
                if (status.deviceUrl != null &&
                    status.deviceUrl!.isNotEmpty &&
                    status.deviceCode != null &&
                    status.deviceCode!.isNotEmpty) ...[
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: () => unawaited(_openDeviceUrl(status.deviceUrl!, status.deviceCode)),
                      icon: const Icon(Icons.open_in_new_rounded, size: 16),
                      label: const Text('复制并打开登录页'),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                OutlinedButton(
                  onPressed: () => unawaited(ref.read(localCodexProvider.notifier).cancelDeviceLogin()),
                  child: const Text('取消'),
                ),
              ],
            ),
          ]
          // Stage 5: Installed, needs login/auth or manual API key form
          else if (!status.hasAuth || _showApiKeyForm) ...[
            if (!_showApiKeyForm) ...[
              Text(
                '选择登录方式以启动本机 Codex（支持 ChatGPT 订阅账号或 OpenAI / 兼容中转 API Key）：',
                style: TextStyle(fontSize: 12.5, color: colors.onSurfaceVariant, height: 1.45),
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: () => unawaited(ref.read(localCodexProvider.notifier).startDeviceLogin()),
                icon: const Icon(Icons.login_rounded, size: 18),
                label: const Text('ChatGPT 账号设备码登录'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: () => setState(() => _showApiKeyForm = true),
                icon: const Icon(Icons.key_rounded, size: 17),
                label: const Text('使用 OpenAI / 自定义 API Key'),
              ),
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.surfaceContainerHighest.withValues(alpha: 0.45),
                  borderRadius: AppShape.radiusSm,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '首次使用 ChatGPT 设备码登录提示',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: colors.onSurface),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '• 需保持手机 VPN/代理开启（连接 auth.openai.com）。\n'
                      '• 需先在网页版浏览器（注意：ChatGPT 手机 App 内看不到此开关）进入 chatgpt.com → 设置 → 安全，开启「为 Codex 启用设备代码登录」；如自动跳回 App，请在浏览器切“电脑版网页”或在电脑浏览器开启一次即可。',
                      style: TextStyle(fontSize: 11.5, color: colors.onSurfaceVariant, height: 1.45),
                    ),
                    const SizedBox(height: 4),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () => unawaited(_openSecuritySettings()),
                      icon: const Icon(Icons.open_in_browser_rounded, size: 15),
                      label: const Text('打开网页安全设置并复制链接', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ),
              ),
            ] else ...[
              TextField(
                controller: _apiKeyController,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'OpenAI API Key',
                  hintText: 'sk-...',
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _baseUrlController,
                decoration: const InputDecoration(
                  labelText: '自定义 Base URL（可选）',
                  hintText: '留空使用官方，例如 https://api.example.com/v1',
                  isDense: true,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      onPressed: _savingKey ? null : _saveApiKey,
                      child: Text(_savingKey ? '保存中…' : '保存并启动'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: () => setState(() => _showApiKeyForm = false),
                    child: const Text('返回'),
                  ),
                ],
              ),
            ],
          ]
          // Stage 6: Installed & authenticated
          else ...[
            if (status.starting && !status.running)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Row(
                  children: [
                    QuietArc(size: 16, color: colors.primary),
                    const SizedBox(width: 8),
                    Text(
                      '正在启动 PRoot 本机 Codex 并完成握手…',
                      style: TextStyle(fontSize: 12.5, color: colors.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            Row(
              children: [
                if (!status.running)
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: status.starting
                          ? null
                          : () {
                              Feel.tick();
                              unawaited(ref.read(localCodexProvider.notifier).start());
                            },
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: Text(status.starting ? '启动中…' : '启动本机 Codex'),
                    ),
                  )
                else
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () {
                        Feel.tick();
                        unawaited(ref.read(localCodexProvider.notifier).stop());
                      },
                      icon: const Icon(Icons.stop_rounded, size: 18),
                      label: const Text('停止运行'),
                    ),
                  ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: () {
                    Feel.tick();
                    setState(() => _showApiKeyForm = true);
                  },
                  child: const Text('换 Key'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                TextButton.icon(
                  onPressed: () {
                    Feel.tick();
                    unawaited(ref.read(localCodexProvider.notifier).install());
                  },
                  icon: const Icon(Icons.system_update_alt_rounded, size: 16),
                  label: const Text('更新', style: TextStyle(fontSize: 12.5)),
                ),
                TextButton.icon(
                  onPressed: () => unawaited(_showDiagnosticsSheet()),
                  icon: const Icon(Icons.article_outlined, size: 16),
                  label: const Text('诊断日志', style: TextStyle(fontSize: 12.5)),
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: () {
                    Feel.tick();
                    unawaited(ref.read(localCodexProvider.notifier).logout());
                  },
                  icon: Icon(Icons.logout_rounded, size: 16, color: colors.error),
                  label: Text('退出登录', style: TextStyle(fontSize: 12.5, color: colors.error)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _LocalCodexSheetBody extends StatelessWidget {
  const _LocalCodexSheetBody();

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(16, 6, 16, bottomInset + 20),
        child: const LocalCodexSetupCard(),
      ),
    );
  }
}
