import 'package:flutter/material.dart';

import '../../../app/theme.dart';
import '../domain/task.dart';
import 'task_thread_page.dart';

class TaskCardBubble extends StatelessWidget {
  const TaskCardBubble({super.key, required this.card, this.onTap});

  final Map<String, dynamic> card;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final taskId = card['taskId'] as String? ?? '';
    final title = card['title'] as String? ?? '定时任务';
    final status = card['status'] as String? ?? 'active';
    final nextRunAt = card['nextRunAt'] as int?;
    final lastStatus = card['lastRunStatus'] as String?;
    final threadId = card['threadConversationId'] as String?;
    final color = _statusColor(status, isDark);

    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        constraints: const BoxConstraints(maxWidth: 560),
        decoration: BoxDecoration(
          color: isDark ? PixelTheme.darkSurface : PixelTheme.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: PixelTheme.borderSubtleFor(isDark)),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap ??
              (threadId == null
                  ? null
                  : () => TaskThreadPage.open(context, taskId)),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(Icons.schedule, color: color, size: 20),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _subtitle(status, nextRunAt, lastStatus),
                        style: TextStyle(
                          fontSize: 12,
                          color: isDark
                              ? PixelTheme.darkSecondaryText
                              : PixelTheme.textSecondary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(
                  Icons.chevron_right,
                  color: isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static String _subtitle(String status, int? nextRunAt, String? lastStatus) {
    final statusText = switch (status) {
      'active' => '运行中',
      'paused' => '已暂停',
      'completed' => '已完成',
      'canceled' => '已取消',
      _ => status,
    };
    final next = nextRunAt == null
        ? '无下次触发'
        : '下次 ${_format(DateTime.fromMillisecondsSinceEpoch(nextRunAt))}';
    final last = lastStatus == null ? '' : ' · 上次 ${_runLabel(lastStatus)}';
    return '$statusText · $next$last';
  }

  static String _runLabel(String status) => switch (status) {
        'succeeded' => '成功',
        'failed' => '失败',
        'running' => '执行中',
        'scheduled' => '待执行',
        'canceled' => '已取消',
        'missed' => '已错过',
        _ => status,
      };

  static String _format(DateTime time) {
    final local = time.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.month}/${local.day} ${two(local.hour)}:${two(local.minute)}';
  }

  static Color _statusColor(String status, bool isDark) => switch (status) {
        'active' => PixelTheme.success,
        'paused' => PixelTheme.warning,
        'completed' => PixelTheme.brandBlue,
        'canceled' => isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted,
        _ => PixelTheme.primary,
      };
}
