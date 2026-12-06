import 'package:flutter/material.dart';

import '../../../app/theme.dart';
import '../data/task_service.dart';
import '../domain/task.dart';
import 'task_thread_page.dart';

class TaskPanel {
  static Future<void> show(BuildContext context, {String? originConversationId}) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => TaskPanelSheet(originConversationId: originConversationId),
    );
  }
}

class TaskPanelSheet extends StatefulWidget {
  const TaskPanelSheet({super.key, this.originConversationId});

  final String? originConversationId;

  @override
  State<TaskPanelSheet> createState() => _TaskPanelSheetState();
}

class _TaskPanelSheetState extends State<TaskPanelSheet> {
  List<Task> _tasks = const [];
  Map<String, TaskRun?> _latestRuns = {};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await TaskService.instance.initialize();
    final tasks = await TaskService.instance.listTasks();
    final runs = <String, TaskRun?>{};
    for (final task in tasks) {
      runs[task.id] = await TaskService.instance.repository.latestRun(task.id);
    }
    if (!mounted) return;
    setState(() {
      _tasks = tasks;
      _latestRuns = runs;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final height = MediaQuery.of(context).size.height;
    return Container(
      height: height * 0.82,
      decoration: BoxDecoration(
        color: isDark ? PixelTheme.darkSurface : PixelTheme.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          children: [
            Container(
              width: 42,
              height: 4,
              margin: const EdgeInsets.only(top: 10, bottom: 8),
              decoration: BoxDecoration(
                color: isDark ? PixelTheme.darkBorderSubtle : PixelTheme.pixelBorder,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 12, 10),
              child: Row(
                children: [
                  const Icon(Icons.schedule, size: 22),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      '任务中心',
                      style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新',
                    onPressed: _load,
                    icon: const Icon(Icons.refresh),
                  ),
                  FilledButton.icon(
                    onPressed: () => _openEditor(),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('新建'),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _tasks.isEmpty
                      ? _EmptyTasks(onCreate: _openEditor)
                      : RefreshIndicator(
                          onRefresh: _load,
                          child: ListView.builder(
                            padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                            itemCount: _tasks.length,
                            itemBuilder: (context, index) {
                              final task = _tasks[index];
                              return _TaskTile(
                                task: task,
                                lastRun: _latestRuns[task.id],
                                onOpen: () => TaskThreadPage.open(context, task.id),
                                onAction: (action) => _handleAction(action, task),
                              );
                            },
                          ),
                        ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _handleAction(String action, Task task) async {
    switch (action) {
      case 'run':
        await TaskService.instance.runNow(task.id);
        break;
      case 'pause':
        await TaskService.instance.pauseTask(task.id);
        break;
      case 'resume':
        await TaskService.instance.resumeTask(task.id);
        break;
      case 'edit':
        await _openEditor(task);
        break;
      case 'delete':
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('删除任务'),
            content: Text('确定删除「${task.title}」？执行记录也会一起删除。'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('删除')),
            ],
          ),
        );
        if (ok == true) {
          await TaskService.instance.deleteTask(task.id);
        }
        break;
    }
    await _load();
  }

  Future<void> _openEditor([Task? task]) async {
    final draft = await showModalBottomSheet<TaskDraft>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => TaskEditorSheet(
        task: task,
        originConversationId: task?.originConversationId ?? widget.originConversationId,
      ),
    );
    if (draft == null) return;

    if (task == null) {
      await TaskService.instance.createTask(
        title: draft.title,
        description: draft.description,
        type: draft.type,
        dueAt: draft.dueAt,
        intervalSeconds: draft.intervalSeconds,
        timeoutSeconds: draft.timeoutSeconds,
        maxRetries: draft.maxRetries,
        originConversationId: draft.originConversationId,
        toolPolicy: draft.toolPolicy,
        contextPolicy: draft.contextPolicy,
        catchUpPolicy: draft.catchUpPolicy,
      );
    } else {
      final updated = task.copyWith(
        title: draft.title,
        description: draft.description,
        type: draft.type,
        dueAt: draft.dueAt,
        intervalSeconds: draft.intervalSeconds,
        timeoutSeconds: draft.timeoutSeconds,
        maxRetries: draft.maxRetries,
        status: TaskStatus.active,
        toolPolicy: draft.toolPolicy,
        contextPolicy: draft.contextPolicy,
        catchUpPolicy: draft.catchUpPolicy,
      );
      await TaskService.instance.updateTask(updated);
    }
    await _load();
  }
}

class _TaskTile extends StatelessWidget {
  const _TaskTile({
    required this.task,
    required this.lastRun,
    required this.onOpen,
    required this.onAction,
  });

  final Task task;
  final TaskRun? lastRun;
  final VoidCallback onOpen;
  final ValueChanged<String> onAction;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final color = switch (task.status) {
      TaskStatus.active => PixelTheme.success,
      TaskStatus.paused => PixelTheme.warning,
      TaskStatus.completed => PixelTheme.brandBlue,
      TaskStatus.canceled => isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted,
    };

    return Card(
      color: isDark ? PixelTheme.darkElevated : PixelTheme.surfaceVariant,
      elevation: 0,
      margin: const EdgeInsets.symmetric(vertical: 5),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: PixelTheme.borderSubtleFor(isDark)),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 4, 12),
          child: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(_typeIcon(task.type), color: color, size: 20),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            task.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: color.withValues(alpha: 0.10),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            _statusLabel(task.status),
                            style: TextStyle(color: color, fontSize: 11),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _subtitle(task, lastRun),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: isDark
                            ? PixelTheme.darkSecondaryText
                            : PixelTheme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              PopupMenuButton<String>(
                tooltip: '任务操作',
                onSelected: onAction,
                itemBuilder: (_) => [
                  if (task.status == TaskStatus.active)
                    const PopupMenuItem(value: 'run', child: Text('立即执行')),
                  if (task.status == TaskStatus.active)
                    const PopupMenuItem(value: 'pause', child: Text('暂停'))
                  else if (task.status == TaskStatus.paused)
                    const PopupMenuItem(value: 'resume', child: Text('恢复')),
                  const PopupMenuItem(value: 'edit', child: Text('编辑')),
                  const PopupMenuItem(value: 'delete', child: Text('删除')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  static IconData _typeIcon(TaskType type) => switch (type) {
        TaskType.scheduled => Icons.event,
        TaskType.recurring => Icons.repeat,
        TaskType.countdown => Icons.timer_outlined,
      };

  static String _statusLabel(TaskStatus status) => switch (status) {
        TaskStatus.active => '运行中',
        TaskStatus.paused => '已暂停',
        TaskStatus.completed => '已完成',
        TaskStatus.canceled => '已取消',
      };

  static String _subtitle(Task task, TaskRun? lastRun) {
    final type = switch (task.type) {
      TaskType.scheduled => '定时',
      TaskType.recurring => '周期 · ${_formatInterval(task.intervalSeconds)}',
      TaskType.countdown => '倒计时',
    };
    final next = task.nextRunAt == null ? '无下次触发' : _formatTime(task.nextRunAt!);
    final last = lastRun == null ? '' : ' · 上次 ${_runLabel(lastRun.status)}';
    return '$type · 下次 $next$last';
  }

  static String _runLabel(TaskRunStatus status) => switch (status) {
        TaskRunStatus.scheduled => '待执行',
        TaskRunStatus.claimed => '已领取',
        TaskRunStatus.running => '执行中',
        TaskRunStatus.succeeded => '成功',
        TaskRunStatus.failed => '失败',
        TaskRunStatus.canceled => '已取消',
        TaskRunStatus.missed => '已错过',
      };

  static String _formatInterval(int seconds) {
    if (seconds < 60) return '$seconds 秒';
    if (seconds < 3600) return '${seconds ~/ 60} 分钟';
    if (seconds < 86400) return '${seconds ~/ 3600} 小时';
    return '${seconds ~/ 86400} 天';
  }

  static String _formatTime(DateTime time) {
    final local = time.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.month}/${local.day} ${two(local.hour)}:${two(local.minute)}';
  }
}

class _EmptyTasks extends StatelessWidget {
  const _EmptyTasks({required this.onCreate});

  final VoidCallback onCreate;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.schedule, size: 48, color: PixelTheme.textMuted),
          const SizedBox(height: 12),
          const Text('还没有任务'),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: onCreate,
            icon: const Icon(Icons.add),
            label: const Text('创建第一个任务'),
          ),
        ],
      ),
    );
  }
}

class TaskDraft {
  const TaskDraft({
    required this.title,
    required this.description,
    required this.type,
    required this.dueAt,
    required this.intervalSeconds,
    required this.timeoutSeconds,
    required this.maxRetries,
    required this.toolPolicy,
    required this.contextPolicy,
    required this.catchUpPolicy,
    this.originConversationId,
  });

  final String title;
  final String description;
  final TaskType type;
  final DateTime? dueAt;
  final int intervalSeconds;
  final int timeoutSeconds;
  final int maxRetries;
  final String toolPolicy;
  final String contextPolicy;
  final String catchUpPolicy;
  final String? originConversationId;
}

class TaskEditorSheet extends StatefulWidget {
  const TaskEditorSheet({super.key, this.task, this.originConversationId});

  final Task? task;
  final String? originConversationId;

  @override
  State<TaskEditorSheet> createState() => _TaskEditorSheetState();
}

class _TaskEditorSheetState extends State<TaskEditorSheet> {
  late final TextEditingController _title;
  late final TextEditingController _description;
  late TaskType _type;
  late DateTime _date;
  late TimeOfDay _time;
  late int _intervalSeconds;
  late int _timeoutSeconds;
  late int _maxRetries;
  late String _toolPolicy;
  late String _contextPolicy;
  late String _catchUpPolicy;
  String? _originConversationId;

  @override
  void initState() {
    super.initState();
    final task = widget.task;
    _title = TextEditingController(text: task?.title ?? '');
    _description = TextEditingController(text: task?.description ?? '');
    _type = task?.type ?? TaskType.scheduled;
    final due = task?.dueAt ?? DateTime.now().add(const Duration(hours: 1));
    _date = DateTime(due.year, due.month, due.day);
    _time = TimeOfDay(hour: due.hour, minute: due.minute);
    _intervalSeconds = task?.intervalSeconds ?? 3600;
    _timeoutSeconds = task?.timeoutSeconds ?? 120;
    _maxRetries = task?.maxRetries ?? 1;
    _toolPolicy = task?.toolPolicy ?? 'safe';
    _contextPolicy = task?.contextPolicy ?? 'fresh';
    _catchUpPolicy = task?.catchUpPolicy ?? _defaultCatchUpPolicy(_type);
    _originConversationId = task?.originConversationId ?? widget.originConversationId;
  }

  /// 周期任务默认补跑最近一次，定时/倒计时默认跳过。
  static String _defaultCatchUpPolicy(TaskType type) =>
      type == TaskType.recurring ? 'run_once' : 'skip';

  @override
  void dispose() {
    _title.dispose();
    _description.dispose();
    super.dispose();
  }

  DateTime get _dueAt => DateTime(
        _date.year,
        _date.month,
        _date.day,
        _time.hour,
        _time.minute,
      );

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bottom = MediaQuery.of(context).viewInsets.bottom;
    return Container(
      padding: EdgeInsets.fromLTRB(20, 16, 20, 16 + bottom),
      decoration: BoxDecoration(
        color: isDark ? PixelTheme.darkSurface : PixelTheme.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Text(
                  widget.task == null ? '新建任务' : '编辑任务',
                  style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                ),
                const Spacer(),
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _title,
              autofocus: widget.task == null,
              decoration: const InputDecoration(
                labelText: '任务名称',
                hintText: '例如：每天早上整理科技新闻',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _description,
              minLines: 2,
              maxLines: 5,
              decoration: const InputDecoration(
                labelText: '任务说明（Agent 执行时会看到）',
                hintText: '例如：搜索过去 24 小时的 AI 新闻，按重要性列 5 条，附来源。',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            const Text('触发方式', style: TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            SegmentedButton<TaskType>(
              segments: const [
                ButtonSegment(value: TaskType.scheduled, label: Text('定时'), icon: Icon(Icons.event)),
                ButtonSegment(value: TaskType.recurring, label: Text('周期'), icon: Icon(Icons.repeat)),
                ButtonSegment(value: TaskType.countdown, label: Text('倒计时'), icon: Icon(Icons.timer_outlined)),
              ],
              selected: {_type},
              onSelectionChanged: (value) => setState(() {
                _type = value.first;
                // 新建任务时跟随触发方式给出推荐策略；编辑已有任务尊重用户选择。
                if (widget.task == null) {
                  _catchUpPolicy = _defaultCatchUpPolicy(_type);
                }
              }),
            ),
            const SizedBox(height: 12),
            if (_type == TaskType.scheduled || _type == TaskType.countdown) ...[
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _pickDate,
                      icon: const Icon(Icons.calendar_today, size: 18),
                      label: Text('${_date.month}/${_date.day}'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _pickTime,
                      icon: const Icon(Icons.access_time, size: 18),
                      label: Text(_time.format(context)),
                    ),
                  ),
                ],
              ),
              if (_type == TaskType.countdown)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '倒计时 = 从创建时刻到上面选定时间的间隔。',
                    style: TextStyle(
                      fontSize: 12,
                      color: isDark ? PixelTheme.darkSecondaryText : PixelTheme.textSecondary,
                    ),
                  ),
                ),
            ] else ...[
              DropdownButtonFormField<int>(
                value: _intervalSeconds,
                decoration: const InputDecoration(
                  labelText: '执行间隔',
                  border: OutlineInputBorder(),
                ),
                items: const [
                  DropdownMenuItem(value: 300, child: Text('每 5 分钟')),
                  DropdownMenuItem(value: 900, child: Text('每 15 分钟')),
                  DropdownMenuItem(value: 3600, child: Text('每 1 小时')),
                  DropdownMenuItem(value: 21600, child: Text('每 6 小时')),
                  DropdownMenuItem(value: 86400, child: Text('每天')),
                  DropdownMenuItem(value: 604800, child: Text('每周')),
                ],
                onChanged: (value) {
                  if (value != null) setState(() => _intervalSeconds = value);
                },
              ),
              const SizedBox(height: 4),
              Text(
                _catchUpPolicy == 'run_once'
                    ? '任务仅在 App 运行中执行；周期任务按“计划时刻 + 间隔”推进，错过的周期只补跑最近一次。'
                    : '任务仅在 App 运行中执行；周期任务按“计划时刻 + 间隔”推进，错过的周期不补跑，会记录为已错过。',
                style: TextStyle(
                  fontSize: 12,
                  color: isDark ? PixelTheme.darkSecondaryText : PixelTheme.textSecondary,
                ),
              ),
            ],
            const SizedBox(height: 16),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              childrenPadding: EdgeInsets.zero,
              title: const Text('高级设置', style: TextStyle(fontSize: 14)),
              children: [
                Row(
                  children: [
                    Expanded(
                      child: TextFormField(
                        initialValue: _timeoutSeconds.toString(),
                        decoration: const InputDecoration(
                          labelText: '超时（秒）',
                          border: OutlineInputBorder(),
                        ),
                        keyboardType: TextInputType.number,
                        onChanged: (v) => _timeoutSeconds = int.tryParse(v) ?? _timeoutSeconds,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextFormField(
                        initialValue: _maxRetries.toString(),
                        decoration: const InputDecoration(
                          labelText: '失败重试',
                          border: OutlineInputBorder(),
                        ),
                        keyboardType: TextInputType.number,
                        onChanged: (v) => _maxRetries = int.tryParse(v) ?? _maxRetries,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  value: _catchUpPolicy,
                  decoration: const InputDecoration(
                    labelText: '错过后的处理',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 'run_once', child: Text('补跑一次（周期任务推荐）')),
                    DropdownMenuItem(value: 'skip', child: Text('跳过，只记录为已错过')),
                  ],
                  onChanged: (v) => setState(() => _catchUpPolicy = v ?? 'skip'),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  value: _contextPolicy,
                  decoration: const InputDecoration(
                    labelText: '上下文',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 'fresh', child: Text('每次全新上下文（推荐）')),
                    DropdownMenuItem(value: 'continue', child: Text('延续本任务上次结果')),
                  ],
                  onChanged: (v) => setState(() => _contextPolicy = v ?? 'fresh'),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  value: _toolPolicy,
                  decoration: const InputDecoration(
                    labelText: '工具权限',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 'safe', child: Text('只读 + 工作区文件（推荐）')),
                    DropdownMenuItem(value: 'full', child: Text('完整权限（含电话/短信/删除）')),
                  ],
                  onChanged: (v) => setState(() => _toolPolicy = v ?? 'safe'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _save,
                child: Text(widget.task == null ? '创建任务' : '保存修改'),
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _pickDate() async {
    final value = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime.now().subtract(const Duration(days: 1)),
      lastDate: DateTime.now().add(const Duration(days: 365 * 5)),
    );
    if (value != null) setState(() => _date = value);
  }

  Future<void> _pickTime() async {
    final value = await showTimePicker(context: context, initialTime: _time);
    if (value != null) setState(() => _time = value);
  }

  void _save() {
    final title = _title.text.trim();
    if (title.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请填写任务名称')),
      );
      return;
    }
    Navigator.pop(
      context,
      TaskDraft(
        title: title,
        description: _description.text.trim(),
        type: _type,
        dueAt: _type == TaskType.recurring ? null : _dueAt,
        intervalSeconds: _intervalSeconds,
        timeoutSeconds: _timeoutSeconds,
        maxRetries: _maxRetries,
        toolPolicy: _toolPolicy,
        contextPolicy: _contextPolicy,
        catchUpPolicy: _catchUpPolicy,
        originConversationId: _originConversationId,
      ),
    );
  }
}
