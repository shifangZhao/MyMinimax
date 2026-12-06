import 'dart:convert';

/// 脚本库里的一条 Python 脚本。
class PythonScript {
  const PythonScript({
    required this.id,
    required this.name,
    this.description = '',
    required this.code,
    this.paramsJson = '{}',
    this.timeoutMs = 60000,
    this.scheduleEnabled = false,
    this.scheduleIntervalSeconds = 0,
    this.scheduleDueAt,
    this.scheduleTaskId,
    this.lastRunAt,
    this.lastStatus,
    this.lastOutput,
    this.runCount = 0,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String name;
  final String description;
  final String code;
  final String paramsJson;
  final int timeoutMs;
  final bool scheduleEnabled;
  final int scheduleIntervalSeconds;
  final DateTime? scheduleDueAt;
  final String? scheduleTaskId;
  final DateTime? lastRunAt;
  final String? lastStatus;
  final String? lastOutput;
  final int runCount;
  final DateTime createdAt;
  final DateTime updatedAt;

  Map<String, dynamic> get params {
    try {
      final decoded = jsonDecode(paramsJson);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return const {};
  }

  /// 把参数注入代码顶部，脚本里通过 `params['name']` 访问。
  /// [overrideParams] 用于本次手动运行覆盖脚本库里的默认参数。
  String buildCode([Map<String, dynamic>? overrideParams]) {
    final effective = overrideParams ?? params;
    final value = effective.isEmpty ? '{}' : jsonEncode(effective);
    return 'params = $value\n'
        '# 参数来自脚本库；可用 params["key"] 读取\n\n'
        '$code';
  }

  PythonScript copyWith({
    String? name,
    String? description,
    String? code,
    String? paramsJson,
    int? timeoutMs,
    bool? scheduleEnabled,
    int? scheduleIntervalSeconds,
    DateTime? scheduleDueAt,
    bool clearScheduleDueAt = false,
    String? scheduleTaskId,
    bool clearScheduleTaskId = false,
    DateTime? lastRunAt,
    String? lastStatus,
    String? lastOutput,
    int? runCount,
    DateTime? updatedAt,
  }) {
    return PythonScript(
      id: id,
      name: name ?? this.name,
      description: description ?? this.description,
      code: code ?? this.code,
      paramsJson: paramsJson ?? this.paramsJson,
      timeoutMs: timeoutMs ?? this.timeoutMs,
      scheduleEnabled: scheduleEnabled ?? this.scheduleEnabled,
      scheduleIntervalSeconds:
          scheduleIntervalSeconds ?? this.scheduleIntervalSeconds,
      scheduleDueAt:
          clearScheduleDueAt ? null : (scheduleDueAt ?? this.scheduleDueAt),
      scheduleTaskId:
          clearScheduleTaskId ? null : (scheduleTaskId ?? this.scheduleTaskId),
      lastRunAt: lastRunAt ?? this.lastRunAt,
      lastStatus: lastStatus ?? this.lastStatus,
      lastOutput: lastOutput ?? this.lastOutput,
      runCount: runCount ?? this.runCount,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  Map<String, dynamic> toDb() => {
        'id': id,
        'name': name,
        'description': description,
        'code': code,
        'params_json': paramsJson,
        'timeout_ms': timeoutMs,
        'schedule_enabled': scheduleEnabled ? 1 : 0,
        'schedule_interval_seconds': scheduleIntervalSeconds,
        'schedule_due_at': scheduleDueAt?.millisecondsSinceEpoch,
        'schedule_task_id': scheduleTaskId,
        'last_run_at': lastRunAt?.millisecondsSinceEpoch,
        'last_status': lastStatus,
        'last_output': lastOutput,
        'run_count': runCount,
        'created_at': createdAt.millisecondsSinceEpoch,
        'updated_at': updatedAt.millisecondsSinceEpoch,
      };

  factory PythonScript.fromDb(Map<String, dynamic> row) => PythonScript(
        id: row['id'] as String,
        name: (row['name'] as String?) ?? '',
        description: (row['description'] as String?) ?? '',
        code: (row['code'] as String?) ?? '',
        paramsJson: (row['params_json'] as String?) ?? '{}',
        timeoutMs: (row['timeout_ms'] as int?) ?? 60000,
        scheduleEnabled: ((row['schedule_enabled'] as int?) ?? 0) == 1,
        scheduleIntervalSeconds:
            (row['schedule_interval_seconds'] as int?) ?? 0,
        scheduleDueAt: _date(row['schedule_due_at']),
        scheduleTaskId: row['schedule_task_id'] as String?,
        lastRunAt: _date(row['last_run_at']),
        lastStatus: row['last_status'] as String?,
        lastOutput: row['last_output'] as String?,
        runCount: (row['run_count'] as int?) ?? 0,
        createdAt: _date(row['created_at']) ?? DateTime.now(),
        updatedAt: _date(row['updated_at']) ?? DateTime.now(),
      );
}

/// 一次脚本执行记录。
class PythonScriptRun {
  const PythonScriptRun({
    required this.id,
    required this.scriptId,
    required this.status,
    this.output,
    this.error,
    this.exitCode,
    this.durationMs,
    this.trigger = 'manual',
    required this.startedAt,
    this.finishedAt,
  });

  final String id;
  final String scriptId;
  final String status; // success / failed
  final String? output;
  final String? error;
  final int? exitCode;
  final int? durationMs;
  final String trigger; // manual / schedule
  final DateTime startedAt;
  final DateTime? finishedAt;

  bool get success => status == 'success';

  static const int maxStoredOutput = 200 * 1024;

  Map<String, dynamic> toDb() => {
        'id': id,
        'script_id': scriptId,
        'status': status,
        'output': output,
        'error': error,
        'exit_code': exitCode,
        'duration_ms': durationMs,
        'trigger': trigger,
        'started_at': startedAt.millisecondsSinceEpoch,
        'finished_at': finishedAt?.millisecondsSinceEpoch,
      };

  factory PythonScriptRun.fromDb(Map<String, dynamic> row) => PythonScriptRun(
        id: row['id'] as String,
        scriptId: row['script_id'] as String,
        status: (row['status'] as String?) ?? 'failed',
        output: row['output'] as String?,
        error: row['error'] as String?,
        exitCode: row['exit_code'] as int?,
        durationMs: row['duration_ms'] as int?,
        trigger: (row['trigger'] as String?) ?? 'manual',
        startedAt: _date(row['started_at']) ?? DateTime.now(),
        finishedAt: _date(row['finished_at']),
      );
}

DateTime? _date(Object? raw) {
  if (raw is int) return DateTime.fromMillisecondsSinceEpoch(raw);
  return null;
}
