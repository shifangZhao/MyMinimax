import 'package:flutter/material.dart';

import '../../../../app/app.dart';

/// 设置页视觉基座：与地图页 `_mapPanel` 保持同一套参数
/// （圆角 16 / 0.5~0.8px 发丝边框 / 单层 18 blur 阴影）。
class SettingsTokens {
  const SettingsTokens._();

  static bool isDark(BuildContext c) => Theme.of(c).brightness == Brightness.dark;

  static Color bg(BuildContext c) =>
      isDark(c) ? PixelTheme.darkBackground : PixelTheme.background;

  static Color panel(BuildContext c) =>
      isDark(c) ? const Color(0xF7151524) : const Color(0xF7FFFFFF);

  static Color hairline(BuildContext c) =>
      isDark(c) ? const Color(0x1FFFFFFF) : const Color(0x14000000);

  static Color divider(BuildContext c) =>
      isDark(c) ? const Color(0x14FFFFFF) : const Color(0x0F000000);

  static Color title(BuildContext c) =>
      isDark(c) ? PixelTheme.darkPrimaryText : PixelTheme.primaryText;

  static Color body(BuildContext c) =>
      isDark(c) ? PixelTheme.darkSecondaryText : PixelTheme.secondaryText;

  static Color muted(BuildContext c) =>
      isDark(c) ? PixelTheme.darkTextMuted : PixelTheme.textMuted;

  static Color fill(BuildContext c) =>
      isDark(c) ? const Color(0xFF1E1E2E) : const Color(0xFFF2F3F7);

  static List<BoxShadow> shadow(BuildContext c) => [
        BoxShadow(
          color: Colors.black.withValues(alpha: isDark(c) ? 0.28 : 0.06),
          blurRadius: 18,
          offset: const Offset(0, 6),
        ),
      ];
}

/// 页面骨架：自绘 44px 标题栏 + 滚动内容
class SettingsScaffold extends StatelessWidget {
  const SettingsScaffold({
    super.key,
    required this.title,
    required this.children,
    this.showBack = false,
    this.trailing,
  });

  final String title;
  final List<Widget> children;
  final bool showBack;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: SettingsTokens.bg(context),
      body: SafeArea(
        child: Column(
          children: [
            SizedBox(
              height: 48,
              child: Row(
                children: [
                  if (showBack)
                    Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: IconButton(
                        icon: Icon(
                          Icons.arrow_back_ios_new_rounded,
                          size: 18,
                          color: SettingsTokens.title(context),
                        ),
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                    )
                  else
                    const SizedBox(width: 20),
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: showBack ? 16.5 : 20,
                      fontWeight: FontWeight.w600,
                      color: SettingsTokens.title(context),
                      letterSpacing: -0.2,
                    ),
                  ),
                  const Spacer(),
                  if (trailing != null) trailing!,
                  const SizedBox(width: 16),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 40),
                children: children,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 组标题
class SettingsSectionLabel extends StatelessWidget {
  const SettingsSectionLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.4,
          color: SettingsTokens.muted(context),
        ),
      ),
    );
  }
}

/// 圆角分组容器，子项之间自动补发丝分隔线
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, required this.children, this.padding, this.showDivider = true});

  final List<Widget> children;
  final EdgeInsets? padding;
  final bool showDivider;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0 && showDivider) {
        rows.add(Divider(
          height: 0.6,
          thickness: 0.6,
          indent: 54,
          color: SettingsTokens.divider(context),
        ));
      }
      rows.add(children[i]);
    }

    return Container(
      decoration: BoxDecoration(
        color: SettingsTokens.panel(context),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: SettingsTokens.hairline(context), width: 0.8),
        boxShadow: SettingsTokens.shadow(context),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: padding == null
            ? rows
            : [Padding(padding: padding!, child: Column(mainAxisSize: MainAxisSize.min, children: rows))],
      ),
    );
  }
}

/// 单行设置项：图标 + 标题/副标题 + 右侧控件
class SettingsTile extends StatelessWidget {
  const SettingsTile({
    super.key,
    required this.title,
    this.icon,
    this.iconColor,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.chevron = false,
    this.destructive = false,
  });

  final String title;
  final IconData? icon;
  final Color? iconColor;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool chevron;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final isDark = SettingsTokens.isDark(context);
    final titleColor = destructive ? PixelTheme.error : SettingsTokens.title(context);
    final accent = iconColor ?? (isDark ? PixelTheme.darkPrimary : PixelTheme.primary);

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 11, 12, 11),
        child: Row(
          children: [
            if (icon != null) ...[
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: isDark ? 0.18 : 0.12),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(icon, size: 17, color: accent),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w500,
                      color: titleColor,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 1),
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: SettingsTokens.muted(context)),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 8),
              trailing!,
            ],
            if (chevron)
              Icon(Icons.chevron_right_rounded, size: 20, color: SettingsTokens.muted(context)),
          ],
        ),
      ),
    );
  }
}

class SettingsSegOption {
  const SettingsSegOption({this.label, this.icon, this.tooltip});

  final String? label;
  final IconData? icon;
  final String? tooltip;
}

/// 胶囊分段控件（替代原三套 selector）
class SettingsSegmented extends StatelessWidget {
  const SettingsSegmented({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
    this.compact = false,
  });

  final List<SettingsSegOption> options;
  final int selected;
  final ValueChanged<int> onChanged;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 30,
      padding: const EdgeInsets.all(2.5),
      decoration: BoxDecoration(
        color: SettingsTokens.fill(context),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < options.length; i++)
            GestureDetector(
              onTap: () => onChanged(i),
              behavior: HitTestBehavior.opaque,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOut,
                padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 12),
                height: 25,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: i == selected ? PixelTheme.brandBlue : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: i == selected
                      ? [
                          BoxShadow(
                            color: PixelTheme.brandBlue.withValues(alpha: 0.35),
                            blurRadius: 8,
                            offset: const Offset(0, 2),
                          ),
                        ]
                      : null,
                ),
                child: options[i].icon != null
                    ? Icon(
                        options[i].icon,
                        size: 15,
                        color: i == selected ? Colors.white : SettingsTokens.muted(context),
                      )
                    : Text(
                        options[i].label ?? '',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: i == selected ? FontWeight.w600 : FontWeight.normal,
                          color: i == selected ? Colors.white : SettingsTokens.muted(context),
                        ),
                      ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 输入框：无边框填充风格，聚焦时只换描边
class SettingsField extends StatelessWidget {
  const SettingsField({
    super.key,
    required this.controller,
    required this.hint,
    this.label,
    this.obscure = false,
    this.suffix,
    this.keyboardType,
    this.onSubmitted,
    this.maxLines = 1,
  });

  final TextEditingController controller;
  final String hint;
  final String? label;
  final bool obscure;
  final Widget? suffix;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onSubmitted;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    final isDark = SettingsTokens.isDark(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (label != null)
          Padding(
            padding: const EdgeInsets.only(left: 2, bottom: 6),
            child: Text(
              label!,
              style: TextStyle(fontSize: 12, color: SettingsTokens.muted(context)),
            ),
          ),
        TextField(
          controller: controller,
          obscureText: obscure,
          keyboardType: keyboardType,
          maxLines: obscure ? 1 : maxLines,
          onSubmitted: onSubmitted,
          style: TextStyle(
            fontSize: 14,
            color: SettingsTokens.title(context),
            fontFamily: maxLines > 1 ? 'monospace' : null,
          ),
          decoration: InputDecoration(
            isDense: true,
            hintText: hint,
            hintStyle: TextStyle(fontSize: 13, color: SettingsTokens.muted(context)),
            filled: true,
            fillColor: SettingsTokens.fill(context),
            suffixIcon: suffix,
            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(
                color: isDark ? PixelTheme.brandBlue : PixelTheme.brandBlue,
                width: 1.4,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 说明文字块
class SettingsNote extends StatelessWidget {
  const SettingsNote(this.text, {super.key, this.icon = Icons.info_outline_rounded});

  final String text;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 10, 4, 0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 13, color: SettingsTokens.muted(context)),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 11.5,
                height: 1.5,
                color: SettingsTokens.muted(context),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 状态点
class SettingsDot extends StatelessWidget {
  const SettingsDot({super.key, required this.active, this.activeColor});

  final bool active;
  final Color? activeColor;

  @override
  Widget build(BuildContext context) {
    final color = active
        ? (activeColor ?? PixelTheme.success)
        : (SettingsTokens.isDark(context) ? const Color(0xFF6B7280) : const Color(0xFF9CA3AF));
    return Container(
      width: 7,
      height: 7,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color,
        boxShadow: active ? [BoxShadow(color: color.withValues(alpha: 0.55), blurRadius: 5)] : null,
      ),
    );
  }
}
