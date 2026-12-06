/// 内嵌 CPython 运行时（Chaquopy 后端）
///
/// Android 侧由 `PythonRuntimeHandler.kt` + `assets/python/runner.py` 提供，
/// 只负责「沙箱目录里跑一段代码，回 stdout/stderr/exitCode」。
/// 文件从工作区搬进沙箱、产物搬回工作区，都在调用方（tool_executor）做，
/// 这样 Python 侧永远拿不到 SAF 授权，也看不到沙箱以外的路径。
library;

import 'dart:convert';

import 'package:flutter/services.dart';

class PythonRunResult {
  const PythonRunResult({
    required this.stdout,
    required this.stderr,
    required this.exitCode,
    required this.timedOut,
  });

  final String stdout;
  final String stderr;
  final int exitCode;
  final bool timedOut;

  bool get ok => exitCode == 0 && !timedOut;

  factory PythonRunResult.fromJson(Map<String, dynamic> json) {
    return PythonRunResult(
      stdout: (json['stdout'] ?? '') as String,
      stderr: (json['stderr'] ?? '') as String,
      exitCode: (json['exitCode'] as num?)?.toInt() ?? 0,
      timedOut: (json['timedOut'] ?? false) as bool,
    );
  }
}

class PythonRuntime {
  static const MethodChannel _channel = MethodChannel('com.pocketagent/python');

  /// 是否能拿到解释器（不可用时返回 null，不抛异常）
  static Future<String?> version() async {
    try {
      final v = await _channel.invokeMethod<String>('isAvailable');
      return v;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 在 [workdir] 里执行 [code]，超时返回 timedOut=true
  static Future<PythonRunResult> run({
    required String code,
    required String workdir,
    int timeoutMs = 30000,
  }) async {
    final raw = await _channel.invokeMethod<String>('run', {
      'code': code,
      'workdir': workdir,
      'timeoutMs': timeoutMs,
    });
    if (raw == null || raw.isEmpty) {
      return const PythonRunResult(
        stdout: '',
        stderr: 'python 运行器返回空结果',
        exitCode: 1,
        timedOut: false,
      );
    }
    final decoded = jsonDecode(raw);
    return PythonRunResult.fromJson(Map<String, dynamic>.from(decoded as Map));
  }

  // ── 持久会话：像电脑上开一个 Python 终端 ──────────────────────────

  /// 新建会话，返回 {session, name, workdir}
  static Future<Map<String, dynamic>> startSession({String name = 'python'}) async {
    final raw = await _channel.invokeMethod<String>('sessionStart', {'name': name});
    return Map<String, dynamic>.from(jsonDecode(raw ?? '{}') as Map);
  }

  /// 在会话里执行一段代码。
  ///
  /// 超过 [waitMs] 仍未结束时返回 {running: true}，代码继续在后台跑，
  /// 用 [sessionStatus] 拉增量日志。
  static Future<Map<String, dynamic>> execSession({
    required String session,
    required String code,
    int waitMs = 10000,
    int timeoutMs = 0,
  }) async {
    final raw = await _channel.invokeMethod<String>('sessionExec', {
      'session': session,
      'code': code,
      'waitMs': waitMs,
      'timeoutMs': timeoutMs,
    });
    return Map<String, dynamic>.from(jsonDecode(raw ?? '{}') as Map);
  }

  /// 拉取会话增量输出：{state, running, exitCode, offset, output}
  ///
  /// [waitMs] > 0 时，若命令仍在跑会等到结束或超时再返回（最多 30 秒），
  /// 用来一次拿到结果，避免 Agent 反复轮询。
  static Future<Map<String, dynamic>> sessionStatus({
    required String session,
    int offset = 0,
    int waitMs = 0,
  }) async {
    final raw = await _channel.invokeMethod<String>('sessionStatus', {
      'session': session,
      'offset': offset,
      'waitMs': waitMs,
    });
    return Map<String, dynamic>.from(jsonDecode(raw ?? '{}') as Map);
  }

  /// 请求取消当前执行（协作式中断，等价 Ctrl-C）
  static Future<void> stopSession(String session) async {
    await _channel.invokeMethod<String>('sessionStop', {'session': session});
  }

  static Future<List<Map<String, dynamic>>> listSessions() async {
    final raw = await _channel.invokeMethod<String>('sessionList');
    final obj = jsonDecode(raw ?? '{}') as Map;
    final list = (obj['sessions'] as List?) ?? const [];
    return list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  static Future<void> closeSession(String session) async {
    await _channel.invokeMethod<String>('sessionClose', {'session': session});
  }
}
