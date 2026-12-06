import 'package:flutter/material.dart';

import '../../../app/theme.dart';
import '../../../core/storage/database_helper.dart';
import '../data/task_service.dart';
import '../domain/task.dart';

class TaskThreadPage extends StatefulWidget {
  const TaskThreadPage({super.key, required this.taskId});

  final String taskId;

  static Future<void> open(BuildContext context, String taskId) {
    return Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => TaskThreadPage(taskId: taskId),
    ));
  }

  @override
  State<TaskThreadPage> createState() => _TaskThreadPageState();
}

class _TaskThreadPageState extends State<TaskThreadPage> {
  Task? _task;
  List<Map<String, dynamic>> _messages = const [];
  List<TaskRun> _runs = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await TaskService.instance.initialize();
    final task = await TaskService.instance.getTask(widget.taskId);
    final runs = await TaskService.instance.listRuns(widget.taskId);
    final db = DatabaseHelper();
    final messages = task?.threadConversationId == null
        ? <Map<String, dynamic>>[]
        : await db.getMessages(task!.threadConversationId!);
    if (!mounted) return;
    setState(() {
      _task = task;
      _runs = runs;
      _messages = messages.where((m) {
        final role = m['role'] as String? ?? '';
        return role == 'user' || role == 'assistant';
      }).toList();
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: isDark ? PixelTheme.darkBackground : PixelTheme.background,
      appBar: AppBar(
        title: Text(_task?.title ?? '任务线程'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _task == null
              ? const Center(child: Text('任务不存在或已删除'))
              : ListView(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                  children: [
                    _StatusCard(task: _task!, runs: _runs, onRefresh: _load),
                    const SizedBox(height: 16),
                    if (_messages.isEmpty)
                      Text(
                        '还没有执行记录。点击“立即执行”或等待下一次触发。',
                        style: TextStyle(
                          color: isDark
                              ? PixelTheme.darkSecondaryText
                              : PixelTheme.textSecondary,
                        ),
                      )
                    else
                      ..._messages.map((m) => _MessageRow(message: m)),
                  ],
                ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({
    required this.task,
    required this.runs,
    required this.onRefresh,
  });

  final Task task;
  final List<TaskRun> runs;
  final Future<void> Function() onRefresh;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final last = runs.isEmpty ? null : runs.first;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: isDark ? PixelTheme.darkSurface : PixelTheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: PixelTheme.borderSubtleFor(isDark),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  task.description.isEmpty ? task.title : task.description,
                  style: const TextStyle(fontSize: 14, height: 1.5),
                ),
              ),
              const SizedBox(width: 12),
              _StatusPill(status: task.status),
            ],
          ),
          const SizedBox(height: 12),
          _InfoLine(label: '类型', value: _typeLabel(task.type)),
          _InfoLine(
            label: '下次执行',
            value: _formatTime(task.nextRunAt),
          ),
          _InfoLine(
            label: '上次执行',
            value: last == null
                ? '暂无'
                : '${_formatTime(last.scheduledAt)} · ${_runLabel(last.status)}',
          ),
          if (task.lastError != null && task.lastError!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              task.lastError!,
              style: const TextStyle(color: PixelTheme.error, fontSize: 12),
            ),
          ],
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (task.status == TaskStatus.active)
                FilledButton.icon(
                  onPressed: () async {
                    await TaskService.instance.runNow(task.id);
                    await onRefresh();
                  },
                  icon: const Icon(Icons.play_arrow, size: 18),
                  label: const Text('立即执行'),
                ),
              if (task.status == TaskStatus.active ||
                  task.status == TaskStatus.paused)
                OutlinedButton.icon(
                  onPressed: () async {
                    if (task.status == TaskStatus.active) {
                      await TaskService.instance.pauseTask(task.id);
                    } else {
                      await TaskService.instance.resumeTask(task.id);
                    }
                    await onRefresh();
                  },
                  icon: Icon(
                    task.status == TaskStatus.active
                        ? Icons.pause
                        : Icons.play_arrow,
                    size: 18,
                  ),
                  label: Text(task.status == TaskStatus.active ? '暂停' : '恢复'),
                ),
              if (task.status == TaskStatus.completed ||
                  task.status == TaskStatus.canceled)
                Text(
                  '任务已结束',
                  style: TextStyle(
                    color: PixelTheme.textMuted,
                    fontSize: 12,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  static String _typeLabel(TaskType type) {
    switch (type) {
      case TaskType.scheduled:
        return '定时';
      case TaskType.recurring:
        return '周期';
      case TaskType.countdown:
        return '倒计时';
    }
  }

  static String _runLabel(TaskRunStatus status) {
    switch (status) {
      case TaskRunStatus.scheduled:
        return '待执行';
      case TaskRunStatus.claimed:
        return '已领取';
      case TaskRunStatus.running:
        return '执行中';
      case TaskRunStatus.succeeded:
        return '成功';
      case TaskRunStatus.failed:
        return '失败';
      case TaskRunStatus.canceled:
        return '已取消';
      case TaskRunStatus.missed:
        return '已错过';
    }
  }

  static String _formatTime(DateTime? time) {
    if (time == null) return '暂无';
    final local = time.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.month}/${local.day} ${two(local.hour)}:${two(local.minute)}';
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.status});

  final TaskStatus status;

  @override
  Widget build(BuildContext context) {
    final color = switch (status) {
      TaskStatus.active => PixelTheme.success,
      TaskStatus.paused => PixelTheme.warning,
      TaskStatus.completed => PixelTheme.brandBlue,
      TaskStatus.canceled => PixelTheme.textMuted,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        switch (status) {
          TaskStatus.active => '运行中',
          TaskStatus.paused => '已暂停',
          TaskStatus.completed => '已完成',
          TaskStatus.canceled => '已取消',
        },
        style: TextStyle(color: color, fontSize: 12),
      ),
    );
  }
}

class _InfoLine extends StatelessWidget {
  const _InfoLine({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        children: [
          SizedBox(
            width: 68,
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: isDark
                    ? PixelTheme.darkSecondaryText
                    : PixelTheme.textSecondary,
              ),
            ),
          ),
          Expanded(
            child: Text(value, style: const TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }
}

class _MessageRow extends StatelessWidget {
  const _MessageRow({required this.message});

  final Map<String, dynamic> message;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isUser = (message['role'] as String?) == 'user';
    final content = (message['content'] as String?) ?? '';
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        constraints: const BoxConstraints(maxWidth: 560),
        decoration: BoxDecoration(
          color: isUser
              ? PixelTheme.primary.withValues(alpha: isDark ? 0.28 : 0.10)
              : (isDark ? PixelTheme.darkSurface : PixelTheme.surface),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: PixelTheme.borderSubtleFor(isDark),
          ),
        ),
        child: Text(content, style: const TextStyle(fontSize: 13, height: 1.5)),
      ),
    );
  }
}
