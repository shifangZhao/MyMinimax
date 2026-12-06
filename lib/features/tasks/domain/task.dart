import 'dart:convert';

/// 任务定义生命周期。一次执行的结果记录在 [TaskRun] 上，不混入 Task。
enum TaskStatus { active, paused, completed, canceled }

/// 三种用户可见的触发方式：定时、周期、倒计时。
enum TaskType { scheduled, recurring, countdown }

/// TaskRun 是“某一次应该执行”的不可变计划 + 可变执行结果。
enum TaskRunStatus { scheduled, claimed, running, succeeded, failed, canceled, missed }

class Task {
  const Task({
    required this.id,
    required this.title,
    required this.description,
    required this.type,
    required this.status,
    required this.createdAt,
    required this.updatedAt,
    this.intervalSeconds = 0,
    this.dueAt,
    this.nextRunAt,
    this.timeoutSeconds = 120,
    this.maxRetries = 1,
    this.originConversationId,
    this.threadConversationId,
    this.lastRunAt,
    this.runCount = 0,
    this.lastError,
    this.catchUpPolicy = 'skip',
    this.toolPolicy = 'safe',
    this.contextPolicy = 'fresh',
  });

  final String id;
  final String title;
  final String description;
  final TaskType type;
  final TaskStatus status;
  final int intervalSeconds;
  final DateTime? dueAt;
  final DateTime? nextRunAt;
  final int timeoutSeconds;
  final int maxRetries;
  final String? originConversationId;
  final String? threadConversationId;
  final DateTime? lastRunAt;
  final int runCount;
  final String? lastError;
  final String catchUpPolicy;
  final String toolPolicy;
  final String contextPolicy;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isActive => status == TaskStatus.active;

  Task copyWith({
    String? title,
    String? description,
    TaskType? type,
    TaskStatus? status,
    int? intervalSeconds,
    DateTime? dueAt,
    DateTime? nextRunAt,
    bool clearNextRunAt = false,
    int? timeoutSeconds,
    int? maxRetries,
    String? originConversationId,
    String? threadConversationId,
    DateTime? lastRunAt,
    int? runCount,
    String? lastError,
    bool clearLastError = false,
    String? catchUpPolicy,
    String? toolPolicy,
    String? contextPolicy,
    DateTime? updatedAt,
  }) {
    return Task(
      id: id,
      title: title ?? this.title,
      description: description ?? this.description,
      type: type ?? this.type,
      status: status ?? this.status,
      intervalSeconds: intervalSeconds ?? this.intervalSeconds,
      dueAt: dueAt ?? this.dueAt,
      nextRunAt: clearNextRunAt ? null : (nextRunAt ?? this.nextRunAt),
      timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
      maxRetries: maxRetries ?? this.maxRetries,
      originConversationId: originConversationId ?? this.originConversationId,
      threadConversationId: threadConversationId ?? this.threadConversationId,
      lastRunAt: lastRunAt ?? this.lastRunAt,
      runCount: runCount ?? this.runCount,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
      catchUpPolicy: catchUpPolicy ?? this.catchUpPolicy,
      toolPolicy: toolPolicy ?? this.toolPolicy,
      contextPolicy: contextPolicy ?? this.contextPolicy,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  /// 下一次执行时间：只由这里计算，调度器和 UI 不各自推算。
  DateTime? computeNextRunAt(DateTime now) {
    if (status != TaskStatus.active) return null;
    switch (type) {
      case TaskType.scheduled:
      case TaskType.countdown:
        final due = dueAt;
        if (due == null) return null;
        if (due.isAfter(now)) return due;
        return catchUpPolicy == 'skip' ? null : now;
      case TaskType.recurring:
        if (intervalSeconds <= 0) return null;
        final base = nextRunAt ?? now;
        var next = base;
        // 进程可能休眠很久，跳过已经错过的周期，避免启动时雪崩。
        if (!next.isAfter(now)) {
          final missed = now.difference(next).inSeconds ~/ intervalSeconds + 1;
          next = next.add(Duration(seconds: missed * intervalSeconds));
        }
        return next;
    }
  }

  Map<String, dynamic> toDb() => {
        'id': id,
        'title': title,
        'description': description,
        'task_type': type.name,
        'interval_seconds': intervalSeconds,
        'due_at': dueAt?.millisecondsSinceEpoch,
        'next_run_at': nextRunAt?.millisecondsSinceEpoch,
        'status': status.name,
        'is_active': isActive ? 1 : 0,
        'created_at': createdAt.millisecondsSinceEpoch,
        'updated_at': updatedAt.millisecondsSinceEpoch,
        'timeout_seconds': timeoutSeconds,
        'max_retries': maxRetries,
        'origin_conversation_id': originConversationId,
        'thread_conversation_id': threadConversationId,
        'last_run_at': lastRunAt?.millisecondsSinceEpoch,
        'run_count': runCount,
        'last_error': lastError,
        'catch_up_policy': catchUpPolicy,
        'tool_policy': toolPolicy,
        'context_policy': contextPolicy,
      };

  factory Task.fromDb(Map<String, dynamic> row) => Task(
        id: row['id'] as String,
        title: (row['title'] as String?) ?? '',
        description: (row['description'] as String?) ?? '',
        type: _enumByName(TaskType.values, row['task_type'], TaskType.scheduled),
        status: _enumByName(TaskStatus.values, row['status'], TaskStatus.active),
        intervalSeconds: (row['interval_seconds'] as int?) ?? 0,
        dueAt: _date(row['due_at']),
        nextRunAt: _date(row['next_run_at']),
        timeoutSeconds: (row['timeout_seconds'] as int?) ?? 120,
        maxRetries: (row['max_retries'] as int?) ?? 1,
        originConversationId: row['origin_conversation_id'] as String?,
        threadConversationId: row['thread_conversation_id'] as String?,
        lastRunAt: _date(row['last_run_at']),
        runCount: (row['run_count'] as int?) ?? 0,
        lastError: row['last_error'] as String?,
        catchUpPolicy: (row['catch_up_policy'] as String?) ?? 'skip',
        toolPolicy: (row['tool_policy'] as String?) ?? 'safe',
        contextPolicy: (row['context_policy'] as String?) ?? 'fresh',
        createdAt: _date(row['created_at']) ?? DateTime.now(),
        updatedAt: _date(row['updated_at']) ?? DateTime.now(),
      );
}

class TaskRun {
  const TaskRun({
    required this.id,
    required this.taskId,
    required this.scheduledAt,
    required this.status,
    required this.attempt,
    required this.createdAt,
    this.startedAt,
    this.finishedAt,
    this.leaseUntil,
    this.error,
    this.resultSummary,
    this.conversationId,
  });

  final String id;
  final String taskId;
  final DateTime scheduledAt;
  final TaskRunStatus status;
  final int attempt;
  final DateTime createdAt;
  final DateTime? startedAt;
  final DateTime? finishedAt;
  final DateTime? leaseUntil;
  final String? error;
  final String? resultSummary;
  final String? conversationId;

  bool get isTerminal =>
      status == TaskRunStatus.succeeded ||
      status == TaskRunStatus.failed ||
      status == TaskRunStatus.canceled ||
      status == TaskRunStatus.missed;

  TaskRun copyWith({
    TaskRunStatus? status,
    int? attempt,
    DateTime? startedAt,
    DateTime? finishedAt,
    DateTime? leaseUntil,
    bool clearLeaseUntil = false,
    String? error,
    bool clearError = false,
    String? resultSummary,
    String? conversationId,
  }) =>
      TaskRun(
        id: id,
        taskId: taskId,
        scheduledAt: scheduledAt,
        status: status ?? this.status,
        attempt: attempt ?? this.attempt,
        createdAt: createdAt,
        startedAt: startedAt ?? this.startedAt,
        finishedAt: finishedAt ?? this.finishedAt,
        leaseUntil: clearLeaseUntil ? null : (leaseUntil ?? this.leaseUntil),
        error: clearError ? null : (error ?? this.error),
        resultSummary: resultSummary ?? this.resultSummary,
        conversationId: conversationId ?? this.conversationId,
      );

  Map<String, dynamic> toDb() => {
        'id': id,
        'task_id': taskId,
        'scheduled_at': scheduledAt.millisecondsSinceEpoch,
        'started_at': startedAt?.millisecondsSinceEpoch,
        'finished_at': finishedAt?.millisecondsSinceEpoch,
        'status': status.name,
        'attempt': attempt,
        'lease_until': leaseUntil?.millisecondsSinceEpoch,
        'error': error,
        'result_summary': resultSummary,
        'conversation_id': conversationId,
        'created_at': createdAt.millisecondsSinceEpoch,
      };

  factory TaskRun.fromDb(Map<String, dynamic> row) => TaskRun(
        id: row['id'] as String,
        taskId: row['task_id'] as String,
        scheduledAt: _date(row['scheduled_at']) ?? DateTime.now(),
        status: _enumByName(TaskRunStatus.values, row['status'], TaskRunStatus.scheduled),
        attempt: (row['attempt'] as int?) ?? 0,
        createdAt: _date(row['created_at']) ?? DateTime.now(),
        startedAt: _date(row['started_at']),
        finishedAt: _date(row['finished_at']),
        leaseUntil: _date(row['lease_until']),
        error: row['error'] as String?,
        resultSummary: row['result_summary'] as String?,
        conversationId: row['conversation_id'] as String?,
      );
}

/// 原会话里的任务卡以一条带标记的消息保存，避免再建一套消息类型。
class TaskCardCodec {
  static const marker = '[[TASK_CARD]]';

  static String encode(Task task, {TaskRun? lastRun}) => marker +
      jsonEncode({
        'taskId': task.id,
        'title': task.title,
        'status': task.status.name,
        'type': task.type.name,
        'nextRunAt': task.nextRunAt?.millisecondsSinceEpoch,
        'threadConversationId': task.threadConversationId,
        'lastRunStatus': lastRun?.status.name,
        'lastError': task.lastError,
      });

  static bool isTaskCard(String content) => content.startsWith(marker);

  static Map<String, dynamic>? decode(String content) {
    if (!isTaskCard(content)) return null;
    try {
      final value = jsonDecode(content.substring(marker.length));
      return value is Map<String, dynamic> ? value : null;
    } catch (_) {
      return null;
    }
  }
}

T _enumByName<T extends Enum>(List<T> values, Object? raw, T fallback) {
  if (raw is! String) return fallback;
  for (final value in values) {
    if (value.name == raw) return value;
  }
  return fallback;
}

DateTime? _date(Object? raw) {
  if (raw is int) return DateTime.fromMillisecondsSinceEpoch(raw);
  return null;
}
