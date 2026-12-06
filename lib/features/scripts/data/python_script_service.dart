import 'dart:convert';

import '../../../core/storage/database_helper.dart';
import '../../settings/data/settings_repository.dart';
import '../../tasks/data/task_service.dart';
import '../../tasks/domain/task.dart';
import '../../tools/data/tool_executor.dart';
import '../domain/python_script.dart';
import 'python_script_repository.dart';

class PythonScriptRunResult {
  const PythonScriptRunResult({
    required this.success,
    required this.output,
    this.error,
    this.exitCode,
    this.durationMs,
  });

  final bool success;
  final String output;
  final String? error;
  final int? exitCode;
  final int? durationMs;
}

/// 脚本库的唯一业务入口：CRUD、执行、定时（复用任务系统）。
class PythonScriptService {
  PythonScriptService._();

  static final PythonScriptService instance = PythonScriptService._();

  /// 定时脚本任务用这个标记把 description 和环境区分开。
  static const String taskMarkerPrefix = '[[PY_SCRIPT:';
  static const String taskMarkerSuffix = ']]';

  final PythonScriptRepository _repo = PythonScriptRepository();

  Future<List<PythonScript>> listScripts() => _repo.listScripts();

  Future<PythonScript?> getScript(String id) => _repo.getScript(id);

  Future<List<PythonScriptRun>> listRuns(String scriptId, {int limit = 20}) =>
      _repo.listRuns(scriptId, limit: limit);

  Future<PythonScript> createScript({
    required String name,
    String description = '',
    required String code,
    String paramsJson = '{}',
    int timeoutMs = 60000,
  }) async {
    final now = DateTime.now();
    final script = PythonScript(
      id: 'script_${now.microsecondsSinceEpoch}',
      name: name.trim().isEmpty ? '未命名脚本' : name.trim(),
      description: description.trim(),
      code: code,
      paramsJson: _normalizeParams(paramsJson),
      timeoutMs: timeoutMs.clamp(1000, 300000),
      createdAt: now,
      updatedAt: now,
    );
    await _repo.save(script);
    return script;
  }

  Future<void> saveScript(PythonScript script) => _repo.save(script);

  Future<void> deleteScript(String id) async {
    final script = await _repo.getScript(id);
    final taskId = script?.scheduleTaskId;
    if (taskId != null && taskId.isNotEmpty) {
      await _deleteScheduleTask(taskId);
    }
    await _repo.delete(id);
  }

  /// 执行一次脚本。参数覆盖只影响本次运行。
  Future<PythonScriptRunResult> runScript(
    PythonScript script, {
    Map<String, dynamic>? overrideParams,
    String trigger = 'manual',
  }) async {
    final startedAt = DateTime.now();
    final executor = ToolExecutor(
      settingsRepo: SettingsRepository(),
      db: DatabaseHelper(),
    );
    final result = await executor.execute('python_run', {
      'code': script.buildCode(overrideParams),
      'timeoutMs': script.timeoutMs,
    });
    final finishedAt = DateTime.now();
    final durationMs =
        result.durationMs ?? finishedAt.difference(startedAt).inMilliseconds;
    final output = _truncate(result.output);
    final run = PythonScriptRun(
      id: 'pyrun_${startedAt.microsecondsSinceEpoch}',
      scriptId: script.id,
      status: result.success ? 'success' : 'failed',
      output: output,
      error: result.error,
      exitCode: result.exitCode,
      durationMs: durationMs,
      trigger: trigger,
      startedAt: startedAt,
      finishedAt: finishedAt,
    );
    await _repo.addRun(run);

    final latest = await _repo.getScript(script.id) ?? script;
    await _repo.save(latest.copyWith(
      lastRunAt: finishedAt,
      lastStatus: run.status,
      lastOutput: output,
      runCount: latest.runCount + 1,
      updatedAt: finishedAt,
    ));

    return PythonScriptRunResult(
      success: result.success,
      output: output,
      error: result.error,
      exitCode: result.exitCode,
      durationMs: durationMs,
    );
  }

  /// 开启/关闭脚本定时。复用任务系统，App 运行时才会触发。
  Future<PythonScript> setSchedule(
    PythonScript script, {
    required bool enabled,
    required int intervalSeconds,
  }) async {
    final now = DateTime.now();
    final interval = intervalSeconds.clamp(60, 86400 * 365).toInt();
    var updated = script.copyWith(
      scheduleEnabled: enabled,
      scheduleIntervalSeconds: enabled ? interval : 0,
      updatedAt: now,
    );

    final existingTaskId = script.scheduleTaskId;
    if (!enabled) {
      if (existingTaskId != null && existingTaskId.isNotEmpty) {
        await _deleteScheduleTask(existingTaskId);
      }
      updated = updated.copyWith(clearScheduleTaskId: true);
      await _repo.save(updated);
      return updated;
    }

    await TaskService.instance.initialize();
    final description = '$taskMarkerPrefix${script.id}$taskMarkerSuffix\n'
        '定时运行 Python 脚本「${script.name}」';
    final timeoutSeconds = (script.timeoutMs / 1000).ceil() + 30;

    final existing = existingTaskId == null
        ? null
        : await TaskService.instance.getTask(existingTaskId);
    if (existing == null) {
      final created = await TaskService.instance.createTask(
        title: '脚本 · ${script.name}',
        description: description,
        type: TaskType.recurring,
        intervalSeconds: interval,
        timeoutSeconds: timeoutSeconds,
        toolPolicy: 'script',
        catchUpPolicy: 'skip',
      );
      updated = updated.copyWith(scheduleTaskId: created.id);
    } else {
      await TaskService.instance.updateTask(existing.copyWith(
        title: '脚本 · ${script.name}',
        description: description,
        type: TaskType.recurring,
        status: TaskStatus.active,
        intervalSeconds: interval,
        timeoutSeconds: timeoutSeconds,
        clearLastError: true,
      ));
      updated = updated.copyWith(scheduleTaskId: existing.id);
    }
    await _repo.save(updated);
    return updated;
  }

  /// 由任务系统回调：直接执行脚本，不经过模型。
  Future<PythonScriptRunResult> runScheduled(String scriptId) async {
    final script = await _repo.getScript(scriptId);
    if (script == null) {
      return const PythonScriptRunResult(
        success: false,
        output: '',
        error: '脚本不存在或已删除',
      );
    }
    return runScript(script, trigger: 'schedule');
  }

  /// 从任务 description 中解析脚本 id。
  static String? scriptIdFromDescription(String description) {
    final start = description.indexOf(taskMarkerPrefix);
    if (start < 0) return null;
    final from = start + taskMarkerPrefix.length;
    final end = description.indexOf(taskMarkerSuffix, from);
    if (end < 0) return null;
    final id = description.substring(from, end).trim();
    return id.isEmpty ? null : id;
  }

  Future<void> _deleteScheduleTask(String taskId) async {
    try {
      await TaskService.instance.initialize();
      await TaskService.instance.deleteTask(taskId);
    } catch (_) {}
  }

  static String _normalizeParams(String raw) {
    if (raw.trim().isEmpty) return '{}';
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return jsonEncode(decoded);
    } catch (_) {}
    return '{}';
  }

  static String _truncate(String text) {
    if (text.length <= PythonScriptRun.maxStoredOutput) return text;
    return '${text.substring(0, PythonScriptRun.maxStoredOutput)}\n'
        '[输出已截断，原始长度 ${text.length} 字符]';
  }
}
