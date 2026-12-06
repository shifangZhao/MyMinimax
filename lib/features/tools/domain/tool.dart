import 'dart:convert';

import 'package:equatable/equatable.dart';

enum ToolCategory { file, search, system, custom, memory, phone, map, cron }

class Tool extends Equatable {

  const Tool({
    required this.name,
    required this.description,
    required this.category,
    this.isEnabled = true,
  });
  final String name;
  final String description;
  final ToolCategory category;
  final bool isEnabled;

  @override
  List<Object?> get props => [name, description, category, isEnabled];
}

class InteractivePrompt {
  final String question;
  final List<String> options;
  final bool multiSelect;

  const InteractivePrompt({
    required this.question,
    required this.options,
    this.multiSelect = false,
  });
}

/// 工具执行终态。对齐 AnyCode `ToolResult.status`：
/// ok / error / denied（被策略拦截）/ cancelled（用户取消）。
enum ToolStatus { ok, error, denied, cancelled }

class ToolResult extends Equatable {

  const ToolResult({
    required this.toolName,
    required this.success,
    required this.output,
    this.error,
    this.data,
    this.interactive,
    this.status,
    this.exitCode,
    this.durationMs,
  });
  final String toolName;
  final bool success;
  final String output;
  final String? error;
  final String? data;
  final InteractivePrompt? interactive;

  /// 显式终态；为空时由 [resolvedStatus] 从 success 推导。
  final ToolStatus? status;

  /// 命令/进程类工具的退出码（python_run 等）
  final int? exitCode;

  /// 执行耗时（毫秒）
  final int? durationMs;

  ToolStatus get resolvedStatus => status ?? (success ? ToolStatus.ok : ToolStatus.error);

  bool get isDenied => resolvedStatus == ToolStatus.denied;

  ToolResult copyWith({
    bool? success,
    String? output,
    String? error,
    String? data,
    ToolStatus? status,
    int? exitCode,
    int? durationMs,
  }) =>
      ToolResult(
        toolName: toolName,
        success: success ?? this.success,
        output: output ?? this.output,
        error: error ?? this.error,
        data: data ?? this.data,
        interactive: interactive,
        status: status ?? this.status,
        exitCode: exitCode ?? this.exitCode,
        durationMs: durationMs ?? this.durationMs,
      );

  /// 从工具输出的原始文本机械推断终态（移植 AnyCode `ToolResult::classify`）。
  ///
  /// 覆盖：JSON 里的 `exit_code` / `success:false` / `error`、文本协议
  /// `Exit: N`、`❌`、`Error`、`Permission`、`Blocked:`、`[cancelled`。
  static ToolResult classify({
    required String toolName,
    required String content,
    bool success = true,
    String? error,
    int? durationMs,
  }) {
    var isError = !success;
    int? exitCode;

    try {
      final decoded = jsonDecode(content);
      if (decoded is Map) {
        final code = decoded['exit_code'];
        if (code is num) {
          exitCode = code.toInt();
          if (exitCode != 0) isError = true;
        }
        if (decoded['success'] == false) isError = true;
        final err = decoded['error'];
        if (err is String && err.trim().isNotEmpty) isError = true;
      }
    } catch (_) {}

    final trimmed = content.trimLeft();
    if (trimmed.startsWith('Exit:')) {
      final token = trimmed.substring(5).trim().split(RegExp(r'\s+')).first;
      final code = int.tryParse(token);
      if (code != null) {
        exitCode = code;
        if (code != 0) isError = true;
      }
    }

    if (trimmed.startsWith('❌') ||
        trimmed.startsWith('Error') ||
        trimmed.startsWith('error:') ||
        trimmed.startsWith('Permission') ||
        trimmed.startsWith('[cancelled') ||
        trimmed.contains('internal error')) {
      isError = true;
    }

    final ToolStatus status;
    if (trimmed.startsWith('[cancelled') ||
        trimmed == '{"error":"cancelled"}') {
      status = ToolStatus.cancelled;
    } else if (trimmed.startsWith('Permission') ||
        trimmed.startsWith('Blocked:') ||
        trimmed.startsWith('已拦截')) {
      status = ToolStatus.denied;
    } else if (isError) {
      status = ToolStatus.error;
    } else {
      status = ToolStatus.ok;
    }

    return ToolResult(
      toolName: toolName,
      success: status == ToolStatus.ok,
      output: content,
      error: error,
      status: status,
      exitCode: exitCode,
      durationMs: durationMs,
    );
  }

  @override
  List<Object?> get props =>
      [toolName, success, output, error, data, interactive, status, exitCode, durationMs];
}