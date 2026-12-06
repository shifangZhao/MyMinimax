import 'package:sqflite/sqflite.dart';

import '../../../core/storage/database_helper.dart';
import '../domain/task.dart';

/// 任务与执行记录的唯一持久化入口。除本类之外，不再直接读写 tasks/task_runs。
class TaskRepository {
  TaskRepository({DatabaseHelper? db}) : _db = db ?? DatabaseHelper();

  final DatabaseHelper _db;

  Future<Database> get _database => _db.database;

  // ── Task ──

  Future<void> insertTask(Task task) async {
    final db = await _database;
    await db.insert('tasks', task.toDb(), conflictAlgorithm: ConflictAlgorithm.abort);
  }

  Future<void> updateTask(Task task) async {
    final db = await _database;
    await db.update('tasks', task.toDb(), where: 'id = ?', whereArgs: [task.id]);
  }

  Future<Task?> getTask(String id) async {
    final db = await _database;
    final rows = await db.query('tasks', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : Task.fromDb(rows.first);
  }

  Future<List<Task>> listTasks({bool includeArchived = true}) async {
    final db = await _database;
    final rows = await db.query(
      'tasks',
      where: includeArchived ? null : "status IN ('active','paused')",
      orderBy: 'created_at DESC',
    );
    return rows.map(Task.fromDb).toList();
  }

  Future<List<Task>> dueTasks(DateTime now) async {
    final db = await _database;
    final rows = await db.query(
      'tasks',
      where: "status = 'active' AND next_run_at IS NOT NULL AND next_run_at <= ?",
      whereArgs: [now.millisecondsSinceEpoch],
      orderBy: 'next_run_at ASC',
    );
    return rows.map(Task.fromDb).toList();
  }

  Future<void> deleteTask(String id) async {
    final db = await _database;
    await db.transaction((txn) async {
      await txn.delete('task_runs', where: 'task_id = ?', whereArgs: [id]);
      await txn.delete('tasks', where: 'id = ?', whereArgs: [id]);
    });
  }

  // ── TaskRun ──

  /// 唯一键 task_id + scheduled_at：同一计划时刻只允许存在一条执行记录。
  Future<TaskRun> ensureRun({
    required Task task,
    required DateTime scheduledAt,
  }) async {
    final db = await _database;
    final scheduledMs = scheduledAt.millisecondsSinceEpoch;
    final rows = await db.query(
      'task_runs',
      where: 'task_id = ? AND scheduled_at = ?',
      whereArgs: [task.id, scheduledMs],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      final existing = TaskRun.fromDb(rows.first);
      // 上一次进程中断留下的 failed run 在重试预算内重新入队。
      if (existing.status == TaskRunStatus.failed &&
          existing.attempt <= task.maxRetries) {
        await db.update(
          'task_runs',
          {
            'status': TaskRunStatus.scheduled.name,
            'lease_until': null,
            'error': null,
            'finished_at': null,
          },
          where: 'id = ?',
          whereArgs: [existing.id],
        );
        return existing.copyWith(
          status: TaskRunStatus.scheduled,
          clearLeaseUntil: true,
          clearError: true,
        );
      }
      return existing;
    }

    final run = TaskRun(
      id: '${task.id}_$scheduledMs',
      taskId: task.id,
      scheduledAt: scheduledAt,
      status: TaskRunStatus.scheduled,
      attempt: 0,
      createdAt: DateTime.now(),
      conversationId: task.threadConversationId,
    );
    try {
      await db.insert('task_runs', run.toDb());
      return run;
    } on DatabaseException {
      // 另一个调度器同时插入了同一时刻，读取已有记录。
      final again = await db.query(
        'task_runs',
        where: 'task_id = ? AND scheduled_at = ?',
        whereArgs: [task.id, scheduledMs],
        limit: 1,
      );
      if (again.isEmpty) rethrow;
      return TaskRun.fromDb(again.first);
    }
  }

  /// 原子 claim。返回 null 表示已被其他进程/协程抢到。
  Future<TaskRun?> claimRun(TaskRun run, {required Duration lease}) async {
    final db = await _database;
    final now = DateTime.now();
    final count = await db.update(
      'task_runs',
      {
        'status': TaskRunStatus.claimed.name,
        'attempt': run.attempt + 1,
        'lease_until': now.add(lease).millisecondsSinceEpoch,
        'started_at': now.millisecondsSinceEpoch,
      },
      where: "id = ? AND status = 'scheduled' AND (lease_until IS NULL OR lease_until < ?)",
      whereArgs: [run.id, now.millisecondsSinceEpoch],
    );
    if (count == 0) return null;
    return getRun(run.id);
  }

  Future<TaskRun?> getRun(String id) async {
    final db = await _database;
    final rows = await db.query('task_runs', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : TaskRun.fromDb(rows.first);
  }

  Future<void> markRunning(String runId, {required Duration lease}) async {    final db = await _database;
    await db.update(
      'task_runs',
      {
        'status': TaskRunStatus.running.name,
        'lease_until': DateTime.now().add(lease).millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [runId],
    );
  }

  Future<void> requeueRun(String runId) async {
    final db = await _database;
    await db.update(
      'task_runs',
      {
        'status': TaskRunStatus.scheduled.name,
        'lease_until': null,
        'error': null,
        'finished_at': null,
      },
      where: 'id = ?',
      whereArgs: [runId],
    );
  }

  Future<void> finishRun(
    TaskRun run, {
    required TaskRunStatus status,
    String? resultSummary,
    String? error,
  }) async {
    final db = await _database;
    await db.update(
      'task_runs',
      {
        'status': status.name,
        'finished_at': DateTime.now().millisecondsSinceEpoch,
        'lease_until': null,
        'result_summary': resultSummary,
        'error': error,
      },
      where: 'id = ?',
      whereArgs: [run.id],
    );
  }

  Future<List<TaskRun>> listRuns(String taskId, {int limit = 20}) async {
    final db = await _database;
    final rows = await db.query(
      'task_runs',
      where: 'task_id = ?',
      whereArgs: [taskId],
      orderBy: 'scheduled_at DESC',
      limit: limit,
    );
    return rows.map(TaskRun.fromDb).toList();
  }

  Future<TaskRun?> latestRun(String taskId) async {
    final db = await _database;
    final rows = await db.query(
      'task_runs',
      where: 'task_id = ?',
      whereArgs: [taskId],
      orderBy: 'scheduled_at DESC',
      limit: 1,
    );
    return rows.isEmpty ? null : TaskRun.fromDb(rows.first);
  }

  /// 崩溃恢复：claim 或 running 超时的记录标记 failed，等待重试预算决定是否重新入队。
  Future<void> recoverExpiredRuns() async {
    final db = await _database;
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.update(
      'task_runs',
      {
        'status': TaskRunStatus.failed.name,
        'finished_at': now,
        'error': '执行进程中断或租约过期',
        'lease_until': null,
      },
      where: "status IN ('claimed','running') AND lease_until IS NOT NULL AND lease_until < ?",
      whereArgs: [now],
    );
  }
}
