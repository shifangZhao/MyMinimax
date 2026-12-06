import 'dart:async';

import '../../../core/storage/database_helper.dart';
import '../domain/task.dart';
import '../domain/task_due_planner.dart';
import 'task_agent_runner.dart';
import 'task_repository.dart';

class TaskEvent {
  const TaskEvent({required this.taskId, required this.kind, this.run});

  final String taskId;
  final String kind; // created / updated / started / finished / failed
  final TaskRun? run;
}

class TaskScheduler {
  TaskScheduler({required this.onTick});

  final Future<void> Function() onTick;
  Timer? _timer;
  bool _busy = false;

  void start() {
    _timer ??= Timer.periodic(const Duration(seconds: 30), (_) => _tick());
    _tick();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _tick() async {
    if (_busy) return;
    _busy = true;
    try {
      await onTick();
    } finally {
      _busy = false;
    }
  }
}

/// 任务系统的唯一业务入口：创建、更新、取消、执行、补偿都在这里。
class TaskService {
  TaskService._();

  static final TaskService instance = TaskService._();

  final _events = StreamController<TaskEvent>.broadcast();
  final Set<String> _running = <String>{};
  TaskRepository? _repository;
  TaskAgentRunner? _runner;
  DatabaseHelper? _db;
  TaskScheduler? _scheduler;
  bool _initialized = false;

  Stream<TaskEvent> get events => _events.stream;
  bool get isInitialized => _initialized;

  Future<void> initialize({bool startScheduler = false}) async {
    if (_initialized) {
      if (startScheduler) _startScheduler();
      return;
    }
    _db = DatabaseHelper();
    _repository = TaskRepository(db: _db);
    _runner = TaskAgentRunner(db: _db);
    await _cleanupOrphans();
    await _repository!.recoverExpiredRuns();
    _initialized = true;
    if (startScheduler) _startScheduler();
  }

  void _startScheduler() {
    _scheduler ??= TaskScheduler(onTick: runDueTasks);
    _scheduler!.start();
  }

  /// 清理旧版本遗留的孤儿数据：任务已删除，但任务卡消息或任务线程还在。
  Future<void> _cleanupOrphans() async {
    final db = await _db!.database;
    final orphanThreads = await db.query(
      'conversations',
      columns: ['id'],
      where: "kind = 'task' AND id NOT IN "
          "(SELECT thread_conversation_id FROM tasks "
          "WHERE thread_conversation_id IS NOT NULL)",
    );
    for (final row in orphanThreads) {
      final id = row['id'] as String;
      await db.delete('messages', where: 'conversation_id = ?', whereArgs: [id]);
      await db.delete('conversations', where: 'id = ?', whereArgs: [id]);
    }
    await db.delete(
      'messages',
      where: "id LIKE 'task_card_%' AND id NOT IN "
          "(SELECT 'task_card_' || id FROM tasks)",
    );

    // 旧版本可能把任务卡协议文本混进普通助手消息；只保留独立的卡片消息，
    // 其余消息截断到协议标记之前，避免模型在后续轮次模仿输出。
    final dirty = await db.query(
      'messages',
      columns: ['id', 'content'],
      where: "content LIKE '%[[TASK_CARD]]%'",
    );
    for (final row in dirty) {
      final id = row['id'] as String;
      final content = row['content'] as String;
      if (content.startsWith('[[TASK_CARD]]')) continue;
      final marker = content.indexOf('[[TASK_CARD]]');
      if (marker < 0) continue;
      await db.update(
        'messages',
        {'content': content.substring(0, marker).trim()},
        where: 'id = ?',
        whereArgs: [id],
      );
    }
  }

  TaskRepository get repository {
    final repo = _repository;
    if (repo == null) throw StateError('TaskService 尚未 initialize');
    return repo;
  }

  Future<List<Task>> listTasks({bool includeArchived = true}) =>
      repository.listTasks(includeArchived: includeArchived);

  Future<Task?> getTask(String id) => repository.getTask(id);

  Future<List<TaskRun>> listRuns(String taskId, {int limit = 20}) =>
      repository.listRuns(taskId, limit: limit);

  Future<Task> createTask({
    required String title,
    String description = '',
    required TaskType type,
    DateTime? dueAt,
    int intervalSeconds = 0,
    int timeoutSeconds = 120,
    int maxRetries = 1,
    String? originConversationId,
    String? catchUpPolicy,
    String toolPolicy = 'safe',
    String contextPolicy = 'fresh',
  }) async {
    final now = DateTime.now();
    final id = 'task_${now.microsecondsSinceEpoch}';
    final threadConversationId = 'task_thread_$id';
    await _db!.createConversation('任务 · $title', id: threadConversationId, kind: 'task');

    var task = Task(
      id: id,
      title: title.trim().isEmpty ? '未命名任务' : title.trim(),
      description: description.trim(),
      type: type,
      status: TaskStatus.active,
      intervalSeconds: type == TaskType.recurring ? intervalSeconds.clamp(60, 86400 * 365).toInt() : 0,
      dueAt: dueAt,
      nextRunAt: null,
      timeoutSeconds: timeoutSeconds.clamp(10, 1800).toInt(),
      maxRetries: maxRetries.clamp(0, 5).toInt(),
      originConversationId: originConversationId,
      threadConversationId: threadConversationId,
      catchUpPolicy: catchUpPolicy ??
          (type == TaskType.recurring
              ? TaskDuePlanner.runOnce
              : TaskDuePlanner.skip),
      toolPolicy: toolPolicy,
      contextPolicy: contextPolicy,
      createdAt: now,
      updatedAt: now,
    );
    task = task.copyWith(nextRunAt: _initialNextRun(task, now));
    await repository.insertTask(task);
    await _syncCard(task);
    _events.add(TaskEvent(taskId: task.id, kind: 'created'));
    return task;
  }

  Future<Task> updateTask(Task task) async {
    final now = DateTime.now();
    var updated = task.copyWith(updatedAt: now);
    updated = updated.copyWith(nextRunAt: _nextAfterEdit(updated, now));
    await repository.updateTask(updated);
    await _syncCard(updated);
    _events.add(TaskEvent(taskId: updated.id, kind: 'updated'));
    return updated;
  }

  Future<void> pauseTask(String id) async {
    final task = await repository.getTask(id);
    if (task == null) return;
    final updated = task.copyWith(
      status: TaskStatus.paused,
      clearNextRunAt: true,
      updatedAt: DateTime.now(),
    );
    await repository.updateTask(updated);
    await _syncCard(updated);
    _events.add(TaskEvent(taskId: id, kind: 'updated'));
  }

  Future<void> resumeTask(String id) async {
    final task = await repository.getTask(id);
    if (task == null) return;
    var updated = task.copyWith(status: TaskStatus.active, updatedAt: DateTime.now());
    updated = updated.copyWith(nextRunAt: _initialNextRun(updated, DateTime.now()));
    await repository.updateTask(updated);
    await _syncCard(updated);
    _events.add(TaskEvent(taskId: id, kind: 'updated'));
  }

  Future<void> cancelTask(String id) async {
    final task = await repository.getTask(id);
    if (task == null) return;
    final updated = task.copyWith(
      status: TaskStatus.canceled,
      clearNextRunAt: true,
      updatedAt: DateTime.now(),
    );
    await repository.updateTask(updated);
    await _syncCard(updated);
    _events.add(TaskEvent(taskId: id, kind: 'updated'));
  }

  Future<void> deleteTask(String id) async {
    final task = await repository.getTask(id);
    await repository.deleteTask(id);
    if (task != null) {
      final db = await _db!.database;
      await db.delete(
        'messages',
        where: 'id = ?',
        whereArgs: ['task_card_$id'],
      );
      final thread = task.threadConversationId;
      if (thread != null && thread.isNotEmpty) {
        await _db!.deleteConversation(thread);
      }
    }
    _events.add(TaskEvent(taskId: id, kind: 'deleted'));
  }

  Future<void> runNow(String id) async {
    final task = await repository.getTask(id);
    if (task == null) return;
    await _executeTask(task, scheduledAt: DateTime.now(), manual: true);
  }

  Future<void> runDueTasks() async {
    final now = DateTime.now();
    final due = await repository.dueTasks(now);
    for (final task in due) {
      final decision = TaskDuePlanner.decide(task, now);
      final scheduledAt = decision.scheduledAt;
      if (scheduledAt == null) continue;
      switch (decision.kind) {
        case DueDecisionKind.run:
          await _executeTask(task, scheduledAt: scheduledAt);
          break;
        case DueDecisionKind.miss:
          await _markMissed(task, scheduledAt: scheduledAt);
          break;
        case DueDecisionKind.none:
          break;
      }
    }
  }

  Future<void> _executeTask(
    Task task, {
    required DateTime scheduledAt,
    bool manual = false,
  }) async {
    if (task.status != TaskStatus.active) return;
    if (_running.contains(task.id)) return;

    var run = await repository.ensureRun(task: task, scheduledAt: scheduledAt);
    // 同一 scheduledAt 的 Run 已终态：说明前台/后台已经执行过，不能重复推进 runCount。
    if (run.isTerminal) return;
    // 另一个执行者已 claim 或正在跑，让 lease 机制处理，不并发执行。
    if (run.status == TaskRunStatus.claimed || run.status == TaskRunStatus.running) {
      return;
    }

    _running.add(task.id);
    _events.add(TaskEvent(taskId: task.id, kind: 'started', run: run));
    TaskExecutionResult? result;
    TaskRun? finished;
    try {
      for (var attempt = 0; attempt <= task.maxRetries; attempt++) {
        final claimed = await repository.claimRun(
          run,
          lease: Duration(seconds: task.timeoutSeconds + 90),
        );
        if (claimed == null) return;
        final running = claimed.copyWith(status: TaskRunStatus.running);
        await repository.markRunning(
          running.id,
          lease: Duration(seconds: task.timeoutSeconds + 90),
        );
        run = running;

        result = await _runner!.execute(task, running);
        if (result.success) {
          await repository.finishRun(
            running,
            status: TaskRunStatus.succeeded,
            resultSummary: result.summary,
          );
          finished = running.copyWith(status: TaskRunStatus.succeeded);
          break;
        }

        await repository.finishRun(
          running,
          status: TaskRunStatus.failed,
          resultSummary: result.summary,
          error: result.error,
        );
        finished = running.copyWith(status: TaskRunStatus.failed, error: result.error);
        if (attempt < task.maxRetries) {
          await Future<void>.delayed(const Duration(seconds: 2));
          await repository.requeueRun(running.id);
          final requeued = await repository.getRun(running.id);
          if (requeued != null) run = requeued;
        }
      }
    } catch (e) {
      result = TaskExecutionResult(success: false, summary: '', error: e.toString());
    } finally {
      _running.remove(task.id);
    }

    if (result == null || finished == null) return;
    await _advanceAfterRun(
      task,
      finished,
      success: result.success,
      summary: result.summary,
      manual: manual,
    );
    _events.add(TaskEvent(
      taskId: task.id,
      kind: result.success ? 'finished' : 'failed',
      run: finished,
    ));
  }

  /// 策略为 skip 时，把到期但没跑的这一次记成 missed，并把任务推进到未来，
  /// 避免每 30 秒轮询都重复处理同一个过期时刻。
  Future<void> _markMissed(Task task, {required DateTime scheduledAt}) async {
    if (task.status != TaskStatus.active) return;
    final run = await repository.ensureRun(task: task, scheduledAt: scheduledAt);
    if (run.isTerminal) {
      // 上一次可能在写任务状态前中断，只需补一次推进。
      if (run.status == TaskRunStatus.missed) {
        await _advanceMissed(task, run);
      }
      return;
    }
    final claimed = await repository.claimRun(
      run,
      lease: Duration(seconds: task.timeoutSeconds + 90),
    );
    if (claimed == null) return;
    final missed = claimed.copyWith(status: TaskRunStatus.missed);
    await repository.finishRun(
      missed,
      status: TaskRunStatus.missed,
      resultSummary: '错过 · 未补跑',
    );
    await _advanceMissed(task, missed);
    _events.add(TaskEvent(taskId: task.id, kind: 'updated', run: missed));
  }

  Future<void> _advanceMissed(Task task, TaskRun run) async {
    final now = DateTime.now();
    DateTime? next;
    var status = task.status;
    if (task.type == TaskType.recurring) {
      final interval = task.intervalSeconds <= 0 ? 3600 : task.intervalSeconds;
      next = run.scheduledAt.add(Duration(seconds: interval));
      if (!next.isAfter(now)) {
        final missed = now.difference(next).inSeconds ~/ interval + 1;
        next = next.add(Duration(seconds: missed * interval));
      }
      status = TaskStatus.active;
    } else {
      // 一次性任务错过即视为结束，不再补跑。
      next = null;
      status = TaskStatus.completed;
    }

    final updated = task.copyWith(
      status: status,
      nextRunAt: next,
      clearNextRunAt: next == null,
      updatedAt: now,
    );
    await repository.updateTask(updated);
    await _syncCard(updated, lastRun: run);
  }

  Future<void> _advanceAfterRun(
    Task task,
    TaskRun run, {
    required bool success,
    String? summary,
    bool manual = false,
  }) async {
    final now = DateTime.now();
    var next = task.nextRunAt;
    TaskStatus status = task.status;

    if (manual) {
      // “立即执行”是额外的一次 Run，不改变原有下一次触发时间。
      next = task.nextRunAt;
      status = task.status;
    } else if (task.type == TaskType.recurring) {
      if (success) {
        final interval = task.intervalSeconds <= 0 ? 3600 : task.intervalSeconds;
        next = run.scheduledAt.add(Duration(seconds: interval));
        if (!next.isAfter(now)) {
          final missed = now.difference(next).inSeconds ~/ interval + 1;
          next = next.add(Duration(seconds: missed * interval));
        }
        status = TaskStatus.active;
      } else {
        next = run.scheduledAt.add(Duration(seconds: task.intervalSeconds <= 0 ? 3600 : task.intervalSeconds));
        if (!next.isAfter(now)) next = now.add(const Duration(minutes: 5));
        status = TaskStatus.active;
      }
    } else {
      next = null;
      status = success ? TaskStatus.completed : TaskStatus.paused;
    }

    final updated = task.copyWith(
      status: status,
      nextRunAt: next,
      clearNextRunAt: next == null,
      lastRunAt: now,
      runCount: task.runCount + 1,
      lastError: success ? null : (run.error ?? summary ?? task.lastError),
      clearLastError: success,
      updatedAt: now,
    );
    await repository.updateTask(updated);
    await _syncCard(updated, lastRun: run);
  }

  DateTime? _initialNextRun(Task task, DateTime now) {
    switch (task.type) {
      case TaskType.scheduled:
      case TaskType.countdown:
        return task.dueAt;
      case TaskType.recurring:
        final base = task.dueAt ?? now.add(Duration(seconds: task.intervalSeconds));
        return base.isAfter(now) ? base : now.add(Duration(seconds: task.intervalSeconds));
    }
  }

  DateTime? _nextAfterEdit(Task task, DateTime now) {
    if (task.status != TaskStatus.active) return null;
    if (task.type == TaskType.scheduled || task.type == TaskType.countdown) {
      return task.dueAt;
    }
    return _initialNextRun(task, now);
  }

  Future<void> _syncCard(Task task, {TaskRun? lastRun}) async {
    final origin = task.originConversationId;
    if (origin == null || origin.isEmpty) return;
    final db = await _db!.database;
    final messageId = 'task_card_${task.id}';
    final content = TaskCardCodec.encode(task, lastRun: lastRun);
    final rows = await db.query('messages', where: 'id = ?', whereArgs: [messageId], limit: 1);
    if (rows.isEmpty) {
      await _db!.addMessage(origin, 'assistant', content, id: messageId);
    } else {
      await _db!.updateMessageContent(messageId, content);
    }
  }
}
