// [custom:remote-agents]
// Built-in beginner-friendly tutorial and 1-tap mainstream provider templates
// for DSH's "添加渠道" (ProviderFormPage).

import 'package:flutter/material.dart';

import '../../state/providers_state.dart' show ProviderApi;
import '../../ui/common/app_sheet.dart';
import '../../ui/common/capsule_chip.dart';
import '../../ui/common/list_page_row.dart';
import '../../ui/common/sheet_title_bar.dart';
import '../../ui/settings/settings_widgets.dart';
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';

class ProviderChannelPreset {
  const ProviderChannelPreset({
    required this.name,
    required this.shortName,
    required this.api,
    required this.baseUrl,
    required this.keyHint,
    required this.exampleModels,
    required this.note,
  });

  final String name;
  final String shortName;
  final ProviderApi api;
  final String baseUrl;
  final String keyHint;
  final String exampleModels;
  final String note;

  String get protocolName => switch (api) {
    ProviderApi.openaiCompletions => 'OpenAI',
    ProviderApi.anthropicMessages => 'Anthropic',
    ProviderApi.openaiResponses => 'Responses',
  };
}

const List<ProviderChannelPreset> kProviderChannelPresets = [
  ProviderChannelPreset(
    name: 'DeepSeek 官方',
    shortName: 'DeepSeek',
    api: ProviderApi.openaiCompletions,
    baseUrl: 'https://api.deepseek.com/v1',
    keyHint: '在 platform.deepseek.com 创建 API Key',
    exampleModels: 'deepseek-chat / deepseek-reasoner',
    note: '国内直连、性价比高，选 OpenAI 协议',
  ),
  ProviderChannelPreset(
    name: 'OpenAI 官方',
    shortName: 'OpenAI',
    api: ProviderApi.openaiResponses,
    baseUrl: 'https://api.openai.com/v1',
    keyHint: '在 platform.openai.com 创建 sk-… 密钥',
    exampleModels: 'gpt-5.4 / gpt-5.3-codex / gpt-4o',
    note: 'GPT-5 / Codex 系推理模型推荐 Responses 协议',
  ),
  ProviderChannelPreset(
    name: 'Anthropic (Claude)',
    shortName: 'Claude',
    api: ProviderApi.anthropicMessages,
    baseUrl: 'https://api.anthropic.com',
    keyHint: '在 console.anthropic.com 创建 sk-ant-… 密钥',
    exampleModels: 'claude-sonnet-4-6 / claude-opus-4-6',
    note: '注意 Anthropic 协议的 Base URL 不带 /v1',
  ),
  ProviderChannelPreset(
    name: 'Google Gemini',
    shortName: 'Gemini',
    api: ProviderApi.openaiCompletions,
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    keyHint: '在 aistudio.google.com 获取 Gemini API Key',
    exampleModels: 'gemini-2.5-pro / gemini-2.5-flash',
    note: '使用 Google 官方 OpenAI 兼容端点',
  ),
  ProviderChannelPreset(
    name: 'OpenRouter 聚合',
    shortName: 'OpenRouter',
    api: ProviderApi.openaiCompletions,
    baseUrl: 'https://openrouter.ai/api/v1',
    keyHint: '在 openrouter.ai/keys 创建 sk-or-… 密钥',
    exampleModels: 'anthropic/claude-sonnet-4.5 / openai/gpt-5',
    note: '一个 Key 调用几乎所有主流大模型',
  ),
  ProviderChannelPreset(
    name: '硅基流动 SiliconFlow',
    shortName: '硅基流动',
    api: ProviderApi.openaiCompletions,
    baseUrl: 'https://api.siliconflow.cn/v1',
    keyHint: '在 cloud.siliconflow.cn 获取 API Key',
    exampleModels: 'deepseek-ai/DeepSeek-V3 / Qwen/Qwen3-235B',
    note: '国内直连聚合平台，支持 DeepSeek / Qwen 等',
  ),
  ProviderChannelPreset(
    name: '阿里百炼 (通义千问)',
    shortName: '阿里百炼',
    api: ProviderApi.openaiCompletions,
    baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
    keyHint: '在 bailian.console.aliyun.com 获取 API Key',
    exampleModels: 'qwen-plus / qwen-max / qwen3-coder-plus',
    note: '阿里云百炼 OpenAI 兼容模式',
  ),
  ProviderChannelPreset(
    name: '火山方舟 (豆包)',
    shortName: '火山方舟',
    api: ProviderApi.openaiCompletions,
    baseUrl: 'https://ark.cn-beijing.volces.com/api/v3',
    keyHint: '在 console.volcengine.com/ark 创建 API Key',
    exampleModels: 'doubao-seed-1-6 / deepseek-v3-250324',
    note: '字节火山引擎方舟（注意末尾是 /api/v3）',
  ),
  ProviderChannelPreset(
    name: '第三方中转站 (One-API)',
    shortName: '中转站',
    api: ProviderApi.openaiCompletions,
    baseUrl: 'https://你的中转域名/v1',
    keyHint: '填写中转站后台生成的 sk-… 令牌',
    exampleModels: '点「获取模型」自动拉取中转站支持列表',
    note: '大多数 One-API / New-API 选 OpenAI + /v1',
  ),
];

/// Compact native-styled guide + 1-tap preset strip shown at the top of
/// `ProviderFormPage` ("添加渠道").
class ProviderChannelGuideSection extends StatelessWidget {
  const ProviderChannelGuideSection({
    super.key,
    required this.isEdit,
    required this.busy,
    required this.selectedName,
    required this.onApplyPreset,
  });

  final bool isEdit;
  final bool busy;
  final String selectedName;
  final ValueChanged<ProviderChannelPreset> onApplyPreset;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);

    return SettingsSection(
      title: '快速配置与教程',
      children: [
        SettingsTile(
          icon: AppIcons.question,
          tint: 1,
          title: '看不懂怎么填？查看配置教程',
          subtitle: '30 秒搞懂协议区别、Base URL 填法及与 Codex/Antigravity 的区别',
          chevron: true,
          onTap: () => showProviderChannelGuideSheet(
            context,
            onApplyPreset: isEdit || busy ? null : onApplyPreset,
          ),
        ),
        if (!isEdit)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '点下方常用平台一键填好名称、协议和 Base URL（只需再粘贴 API Key）：',
                  style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                ),
                const SizedBox(height: 8),
                Theme(
                  data: theme.copyWith(canvasColor: Colors.transparent),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final (i, preset) in kProviderChannelPresets.indexed) ...[
                          if (i > 0) const SizedBox(width: 8),
                          CapsuleChoiceChip(
                            label: preset.shortName,
                            selected: selectedName.trim() == preset.name,
                            onSelected: busy ? () {} : () => onApplyPreset(preset),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// Native DSH bottom sheet explaining channel setup + clickable presets.
Future<void> showProviderChannelGuideSheet(
  BuildContext context, {
  ValueChanged<ProviderChannelPreset>? onApplyPreset,
}) {
  const margin = EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12);
  return showAppSheet<void>(
    context,
    isScrollControlled: true,
    builder: (sheetCtx) {
      final theme = Theme.of(sheetCtx);
      final scheme = theme.colorScheme;
      final dsh = DshColors.of(sheetCtx);
      return SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.85),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SheetTitleBar('渠道配置教程'),
                SheetGroup(
                  title: '1. 这里是配什么的？（先别配错地方）',
                  margin: margin,
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _BulletLine(
                            title: '本页面「添加渠道」',
                            body: '用于给 DSH 原生助手 接入各大模型 API（DeepSeek、OpenAI、Claude、Gemini、第三方中转站等）。',
                          ),
                          const SizedBox(height: 8),
                          _BulletLine(
                            title: '电脑端 Codex / Antigravity',
                            body: '不需要在这里配！在左侧抽屉底部切到你的电脑主机，再点顶部「Codex」或「Antigravity」即可直接用电脑上已登录的账号。',
                          ),
                          const SizedBox(height: 8),
                          _BulletLine(
                            title: '手机本机 Codex',
                            body: '也不需要在这里配！在左侧抽屉底部切到「本机」，再点顶部「本机 Codex」，按提示一键下载并用 ChatGPT 设备码或 API Key 登录。',
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                SheetGroup(
                  title: '2. 只需 4 步完成接入',
                  margin: margin,
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _StepLine('①', '点击上方或下方常用平台模板（自动填好名称、兼容协议和 Base URL），或自己填写中转站地址。'),
                          const SizedBox(height: 6),
                          _StepLine('②', '粘贴你的 API Key（通常以 sk- 开头，在对应平台控制台生成）。'),
                          const SizedBox(height: 6),
                          _StepLine('③', '点击下方「获取模型」自动拉取模型并勾选；如果中转站不支持自动拉取，点「手动添加」输入模型 ID（例如 deepseek-chat）。'),
                          const SizedBox(height: 6),
                          _StepLine('④', '点击底部蓝色「保存」按钮；「请求头（可选）」99% 情况留空不用填。'),
                        ],
                      ),
                    ),
                  ],
                ),
                SheetGroup(
                  title: '3. 「兼容协议」三选一怎么选？',
                  margin: margin,
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _ProtocolRow(
                            badge: 'OpenAI',
                            color: scheme.primary,
                            desc: '最通用！90% 平台与 One-API/New-API 中转站都选它（DeepSeek、OpenRouter、硅基流动、阿里百炼、火山方舟、Gemini 兼容等）。Base URL 通常以 /v1 结尾。',
                          ),
                          const SizedBox(height: 10),
                          _ProtocolRow(
                            badge: 'Anthropic',
                            color: dsh.warning,
                            desc: '仅用于 Claude 官方（https://api.anthropic.com）或专门提供 Claude Messages 格式的中转。Base URL 通常不要加 /v1。',
                          ),
                          const SizedBox(height: 10),
                          _ProtocolRow(
                            badge: 'Responses',
                            color: const Color(0xFF0E9F6E),
                            desc: 'OpenAI 新一代接口（/v1/responses），推荐用于 OpenAI 官方 GPT-5 / Codex 系推理模型，或明确标注支持 Responses 的中转站。',
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                SheetGroup(
                  title: onApplyPreset != null ? '4. 常用渠道模板（点击一键填入）' : '4. 常用渠道参考参数',
                  margin: margin,
                  children: [
                    for (final preset in kProviderChannelPresets)
                      ListPageRow(
                        icon: AppIcons.providers,
                        title: '${preset.name}（${preset.protocolName}）',
                        subtitle: '${preset.baseUrl}\n${preset.note} · 例：${preset.exampleModels}',
                        subtitleMaxLines: 2,
                        chevron: onApplyPreset != null,
                        onTap: onApplyPreset == null
                            ? null
                            : () {
                                Navigator.of(sheetCtx).pop();
                                onApplyPreset(preset);
                              },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _BulletLine extends StatelessWidget {
  const _BulletLine({required this.title, required this.body});

  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return RichText(
      text: TextSpan(
        style: theme.textTheme.bodySmall?.copyWith(
          fontSize: 13,
          height: 1.5,
          color: theme.colorScheme.onSurfaceVariant,
        ),
        children: [
          TextSpan(
            text: '• $title：',
            style: TextStyle(fontWeight: FontWeight.w600, color: theme.colorScheme.onSurface),
          ),
          TextSpan(text: body),
        ],
      ),
    );
  }
}

class _StepLine extends StatelessWidget {
  const _StepLine(this.step, this.text);

  final String step;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          step,
          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: theme.colorScheme.primary),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: 13, height: 1.45, color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}

class _ProtocolRow extends StatelessWidget {
  const _ProtocolRow({required this.badge, required this.color, required this.desc});

  final String badge;
  final Color color;
  final String desc;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 78,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.12),
            borderRadius: AppShape.radiusSm,
          ),
          child: Text(
            badge,
            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: color),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            desc,
            style: TextStyle(fontSize: 12.5, height: 1.45, color: scheme.onSurfaceVariant),
          ),
        ),
      ],
    );
  }
}
