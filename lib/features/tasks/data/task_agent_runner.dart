import 'dart:async';

import 'package:dio/dio.dart';

import '../../../core/api/llm_client.dart';
import '../../../core/storage/database_helper.dart';
import '../../../core/tools/tool_registry.dart';
import '../../chat/data/chat_repository.dart';
import '../../chat/data/context_builder.dart';
import '../../chat/domain/chat_message.dart';
import '../../settings/data/settings_repository.dart';
import '../../scripts/data/python_script_service.dart';
import '../../tools/data/tool_executor.dart';
import '../../tools/domain/tool.dart';
import '../domain/task.dart';

class TaskExecutionResult {
  const TaskExecutionResult({required this.success, required this.summary, this.error});

  final bool success;
  final String summary;
  final String? error;
}

/// 任务执行器只做一件事：把一条 TaskRun 交给与聊天相同的 Agent 循环。
/// 系统提示、工具 schema、工具执行、流式取消全部复用 ChatRepository，
/// 不再像旧 TaskScheduler 那样自己 new 一套 LlmClient/ToolExecutor。
class TaskAgentRunner {
  TaskAgentRunner({DatabaseHelper? db}) : _db = db ?? DatabaseHelper();

  final DatabaseHelper _db;

  Future<TaskExecutionResult> execute(Task task, TaskRun run) async {
    // 脚本定时任务不经过模型：直接跑 Python，避免每次定时都消耗一次 LLM 调用。
    final scriptId = PythonScriptService.scriptIdFromDescription(task.description);
    if (scriptId != null) {
      final result = await PythonScriptService.instance.runScheduled(scriptId);
      final summary = result.output.trim();
      return TaskExecutionResult(
        success: result.success,
        summary: summary.length > 2000 ? summary.substring(0, 2000) : summary,
        error: result.error,
      );
    }

    final settings = SettingsRepository();
    final connection = await settings.getActiveConnection();
    if (connection.apiKey.trim().isEmpty) {
      return const TaskExecutionResult(
        success: false,
        summary: '',
        error: '未配置模型 API Key',
      );
    }

    final client = LlmClient(
      apiKey: connection.apiKey,
      baseUrl: connection.baseUrl,
      model: connection.model,
      protocol: protocolFromString(connection.protocol),
    );
    final repo = ChatRepository(client: client, db: _db);
    // 上下文窗口跟随当前 API 预设，避免后台任务沿用旧的 180K 阈值
    if (connection.contextWindow > 7000) {
      ChatRepository.apiContextLimit = connection.contextWindow - 7000;
    }
    final executor = ToolExecutor(settingsRepo: settings, db: _db);
    final threadId = task.threadConversationId ?? 'task_thread_${task.id}';

    final systemBlocks = await settings.buildTaskSystemContent();
    final history = await _buildHistory(task, threadId);
    final allowedTools = _allowedToolNames(task);
    final schemas = _schemasFor(task, allowedTools);

    final cancelToken = CancelToken();
    var summary = '';
    try {
      final stream = repo.sendMessageStreamNative(
        conversationId: threadId,
        message: SettingsRepository.wrapTaskMessage(task.title, task.description),
        executeTool: (toolName, args) => _executeTool(
          executor: executor,
          threadId: threadId,
          allowedTools: allowedTools,
          toolName: toolName,
          args: args,
        ),
        systemPrompt: systemBlocks,
        dynamicTail: settings.buildTaskDynamicTail(),
        contextBlocks: await settings.buildContextBlocks(),
        history: history,
        cancelToken: cancelToken,
        toolsOverride: schemas,
        hookPipeline: null,
      );

      await for (final message in stream.timeout(
        Duration(seconds: task.timeoutSeconds.clamp(10, 1800)),
        onTimeout: (sink) {
          cancelToken.cancel('任务执行超时');
          sink.addError(TimeoutException('任务执行超时'));
          sink.close();
        },
      )) {
        if (message.role == MessageRole.assistant &&
            message.toolCall == null &&
            message.content.trim().isNotEmpty) {
          summary = message.content.trim();
        }
      }
    } on TimeoutException {
      cancelToken.cancel('任务执行超时');
      return TaskExecutionResult(
        success: false,
        summary: summary,
        error: '任务执行超时（${task.timeoutSeconds} 秒）',
      );
    } catch (e) {
      return TaskExecutionResult(
        success: false,
        summary: summary,
        error: e.toString(),
      );
    } finally {
      if (!cancelToken.isCancelled) cancelToken.cancel('任务执行结束');
    }

    if (summary.isEmpty) {
      final messages = await repo.getMessages(threadId);
      for (final message in messages.reversed) {
        if (message.role == MessageRole.assistant && message.content.trim().isNotEmpty) {
          summary = message.content.trim();
          break;
        }
      }
    }

    if (summary.isEmpty) {
      return const TaskExecutionResult(
        success: false,
        summary: '',
        error: 'Agent 没有返回结果',
      );
    }
    return TaskExecutionResult(success: true, summary: summary);
  }

  Future<List<Map<String, String>>> _buildHistory(Task task, String threadId) async {
    if (task.contextPolicy != 'continue') return const [];
    final db = await _db.database;
    final rows = await db.query(
      'messages',
      where: "conversation_id = ? AND role IN ('user','assistant')",
      whereArgs: [threadId],
      orderBy: 'created_at DESC',
      limit: 20,
    );
    if (rows.isEmpty) return const [];
    final messages = rows.reversed.map((row) => ChatMessage(
          id: row['id'] as String,
          conversationId: threadId,
          role: (row['role'] as String) == 'assistant' ? MessageRole.assistant : MessageRole.user,
          content: (row['content'] as String?) ?? '',
          createdAt: DateTime.fromMillisecondsSinceEpoch(
            (row['created_at'] as int?) ?? DateTime.now().millisecondsSinceEpoch,
          ),
        )).toList();
    return ContextBuilder.buildContext(messages: messages);
  }

  Set<String> _allowedToolNames(Task task) {
    if (task.toolPolicy == 'full') {
      return ToolRegistry.instance.allTools.map((t) => t.name).toSet();
    }
    // 默认：只允许文件、检索、记忆、地图等非破坏性工具。
    // 电话、短信、删除、Python、任务写操作一律需要显式 full 授权。
    const taskReadOnly = {'task_list', 'task_history'};
    final names = <String>{};
    for (final tool in ToolRegistry.instance.allTools) {
      if (taskReadOnly.contains(tool.name)) {
        names.add(tool.name);
        continue;
      }
      if (tool.category == ToolCategory.file ||
          tool.category == ToolCategory.search ||
          tool.category == ToolCategory.memory ||
          tool.category == ToolCategory.map) {
        if (!tool.requiresConfirmation &&
            !tool.tags.contains('destructive') &&
            !tool.tags.contains('dangerous')) {
          names.add(tool.name);
        }
      }
    }
    return names;
  }

  List<Map<String, dynamic>> _schemasFor(Task task, Set<String> allowed) {
    return ToolRegistry.instance.allTools
        .where((tool) => tool.isEnabled && allowed.contains(tool.name))
        .map((tool) => tool.toAnthropicSchema())
        .toList();
  }

  Future<ToolResult> _executeTool({
    required ToolExecutor executor,
    required String threadId,
    required Set<String> allowedTools,
    required String toolName,
    required Map<String, dynamic> args,
  }) async {
    if (!allowedTools.contains(toolName)) {
      return ToolResult(
        toolName: toolName,
        success: false,
        output: '',
        error: '该任务未授权工具 $toolName。需要时在任务设置中显式开启完整权限。',
      );
    }
    return executor.execute(
      toolName,
      args,
      conversationId: threadId,
    );
  }
}
