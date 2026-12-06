import 'dart:convert';
import 'package:dio/dio.dart';
import 'prompt_cache_policy.dart';
import '../../../core/api/llm_client.dart';
import '../../../core/api/json_repair.dart';
import '../../../core/storage/database_helper.dart';
import '../../../core/tools/tool_registry.dart';
import '../../../core/tools/tool_groups.dart';
import '../../../core/tools/tool_activation_state.dart';
import '../../../core/tools/tool_activation_store.dart';
import '../../../core/engine/tool_execution_handler.dart';
import '../../../core/engine/loop_monitor.dart';
import '../../../core/hooks/hook_pipeline.dart';
import '../../../core/skills/skill.dart';
import '../../../core/skills/skill_loader.dart';
import '../../../core/logging/agent_tracer.dart';
import '../../../core/engine/conversation_session.dart';
import '../domain/chat_message.dart';
import '../domain/chat_part.dart';
import '../domain/chat_conversation.dart';
import '../../tools/domain/tool.dart';

class ChatRepository {

  ChatRepository({required LlmClient client, required DatabaseHelper db})
      : _client = client,
        _db = db;
  final LlmClient _client;
  final DatabaseHelper _db;

  /// 全量工具定义（仅在明确需要"不过滤"时使用；正常对话走 [toolsFor]）
  static List<Map<String, dynamic>> get tools => ToolRegistry.instance.anthropicSchemas;

  /// 按会话当前激活的工具组过滤后的 schema —— 每轮 LLM 调用应使用这个。
  static List<Map<String, dynamic>> toolsFor(ToolActivationState state) =>
      ToolRegistry.instance.schemasForState(state);

  /// 上一轮请求的指纹，用于缓存未命中归因。仅进程内有效：重启后首次请求
  /// 记为 first_request（这也是真实情况，进程重启后本来就没有缓存上下文）。
  static final Map<String, CacheFingerprint> _cacheFingerprints = {};

  // 缓存布局的纯逻辑（字段清洗、token 粗估、未命中归因）在
  // prompt_cache_policy.dart，便于无插件环境下单测。

  /// 恢复模式实际查询的 checkpoint id。
  /// 快照按被中断消息 id 写入，而恢复时传入的是新消息 id，两者必须区分。
  static String? resolveResumeCheckpointId({
    required bool resumeFromCheckpoint,
    String? resumeCheckpointId,
    String? messageId,
  }) {
    if (!resumeFromCheckpoint) return null;
    return resumeCheckpointId ?? messageId;
  }

  /// 深拷贝一份上下文快照，保留 `_ctx` / `_tail` 标记。
  /// 恢复时要靠这些标记剔除上一轮注入的旧记忆/时间块；真正的内部字段
  /// 清洗在发送前由 [sanitizeMessages] 完成。
  static List<Map<String, dynamic>> buildCheckpointSnapshot(
    List<Map<String, dynamic>> apiMessages, {
    String? partialText,
  }) {
    final snapshot = <Map<String, dynamic>>[
      for (final m in apiMessages)
        {
          ...Map<String, dynamic>.from(m),
          if (m['content'] is List)
            'content': [
              for (final b in (m['content'] as List))
                if (b is Map) Map<String, dynamic>.from(b) else b,
            ],
        },
    ];
    final text = partialText?.trim() ?? '';
    if (text.isNotEmpty) {
      snapshot.add({
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': text},
        ],
      });
    }
    return snapshot;
  }

  /// 组装稳定前缀：顶层 system + 历史消息。
  ///
  /// [systemPrompt] 为 List（含 cache_control）时，history 里的 system 消息
  /// （历史摘要）必须并进同一个顶层 system 消息。Anthropic 的 messages 不允许
  /// system 角色，若像以前那样跳过，摘要会永远到不了模型。
  /// 抽成静态方法便于单测断言"摘要确实进入请求"。
  static List<Map<String, dynamic>> buildInitialMessages({
    required dynamic systemPrompt,
    required List<Map<String, String>>? history,
  }) {
    final apiMessages = <Map<String, dynamic>>[];
    final historyHasSystem =
        history != null && history.any((m) => m['role'] == 'system');

    if (systemPrompt is List) {
      final sysBlocks = <Map<String, dynamic>>[
        for (final block in systemPrompt)
          if (block is Map) Map<String, dynamic>.from(block),
      ];
      if (history != null) {
        for (final m in history) {
          if (m['role'] != 'system') continue;
          final text = (m['content'] ?? '').toString();
          if (text.trim().isNotEmpty) {
            sysBlocks.add({'type': 'text', 'text': text});
          }
        }
      }
      apiMessages.add({'role': 'system', 'content': sysBlocks});
    } else if (systemPrompt is String &&
        systemPrompt.isNotEmpty &&
        !historyHasSystem) {
      apiMessages.add({'role': 'system', 'content': systemPrompt});
    }

    if (history != null) {
      for (final m in history) {
        final role = m['role'] ?? 'user';
        final text = m['content'] ?? '';
        if (role == 'system') {
          if (systemPrompt is List) continue;
          if (systemPrompt is String && systemPrompt.isNotEmpty) {
            apiMessages.add(
                {'role': 'system', 'content': '$text\n\n$systemPrompt'});
            continue;
          }
        }
        // 统一成 content block 数组：跨轮渲染一致，前缀才能逐字命中
        apiMessages.add({
          'role': role,
          'content': <Map<String, dynamic>>[
            {'type': 'text', 'text': text},
          ],
        });
      }
    }
    return apiMessages;
  }

  Future<String> sendMessage({
    required String conversationId,
    required String message,
    String? imageBase64,
    String? fileName,
    String? fileType,
    String? mimeType,
    int? fileSize,
    String? extractedText,
  }) async {
    final history = await getMessages(conversationId);
    final historyForApi = history
        .where((m) => m.role != MessageRole.system && m.role != MessageRole.tool)
        .map((m) => {'role': m.role.name, 'content': m.content})
        .toList();

    String response;
    if (imageBase64 != null && fileType != 'document') {
      final displayContent = message.isEmpty ? '[用户发送了一张图片]' : '[用户发送了一张图片]\n$message';
      final prompt = message.isEmpty ? '请描述这张图片的内容。' : message;
      // 当前模型自带视觉能力，直接把原图随消息送入多模态对话接口。
      response = await _client.chatCollect(
        prompt,
        history: historyForApi,
        imageBase64: imageBase64,
        imageMimeType: mimeType ?? 'image/jpeg',
      );

      await _db.addMessage(conversationId, 'user', displayContent, imageBase64: imageBase64);
      await _db.addMessage(conversationId, 'assistant', response);
    } else {
      response = await _client.chatCollect(message, history: historyForApi);
      await _db.addMessage(conversationId, 'user', message,
        fileName: fileName, fileType: fileType, mimeType: mimeType,
        fileSize: fileSize, extractedText: extractedText);
      await _db.addMessage(conversationId, 'assistant', response);
    }

    return response;
  }

  Stream<ChatMessage> sendMessageStream({
    required String conversationId,
    required String message,
    String? imageBase64,
    String? fileName,
    String? fileType,
    String? mimeType,
    int? fileSize,
    String? extractedText,
    dynamic systemPrompt,  // String (backward compat) or List<Map> (with cache_control)
    List<Map<String, String>>? history,
    bool skipSaveUserMessage = false,
    CancelToken? cancelToken,
    double temperature = 1.0,
    double topP = 0.95,
    int maxTokens = 16384,
    int thinkingBudgetTokens = 6000,
    Map<String, dynamic>? toolChoice,
  }) async* {
    if (imageBase64 != null && fileType != 'document') {
      final prompt = message.isEmpty ? '请描述这张图片的内容。' : message;
      // 当前模型自带视觉能力，原图直接随消息送入多模态对话接口。
      final response = await _client.chatCollect(
        prompt,
        history: history,
        imageBase64: imageBase64,
        imageMimeType: mimeType ?? 'image/jpeg',
      );
      final msg = ChatMessage(
        id: 'temp_${DateTime.now().millisecondsSinceEpoch}',
        conversationId: conversationId,
        role: MessageRole.assistant,
        content: response,
        createdAt: DateTime.now(),
      );
      yield msg;
      await _db.addMessage(conversationId, 'user', '[用户发送了一张图片]$message', imageBase64: imageBase64);
      await _db.addMessage(conversationId, 'assistant', response);
      return;
    }

    if (!skipSaveUserMessage) {
      await _db.addMessage(conversationId, 'user', message,
        fileName: fileName, fileType: fileType, mimeType: mimeType,
        fileSize: fileSize, extractedText: extractedText);
    }

    String fullThinking = '';
    String fullContent = '';

    final activation = await ToolActivationStore.instance.load(conversationId);
    await for (final chunk in _client.chatStream(
      message,
      history: history,
      systemPrompt: systemPrompt,
      tools: ChatRepository.toolsFor(activation),
      cancelToken: cancelToken,
      temperature: temperature,
      topP: topP,
      maxTokens: maxTokens,
      thinkingBudgetTokens: thinkingBudgetTokens,
      toolChoice: toolChoice,
    )) {
      if (chunk.hasThinking && chunk.thinking != null) {
        fullThinking = chunk.thinking!;
      }
      if (chunk.hasContent && chunk.content != null) {
        fullContent = chunk.content!;
      }

      // 如果是工具调用完成
      if (chunk.isToolCallFinished && chunk.toolName != null) {
        final toolMsg = ChatMessage(
          id: 'temp_${DateTime.now().millisecondsSinceEpoch}',
          conversationId: conversationId,
          role: MessageRole.assistant,
          content: fullContent,
          createdAt: DateTime.now(),
          thinking: fullThinking.isNotEmpty ? fullThinking : null,
          toolCall: chunk.toolName,
          toolInput: chunk.toolInput,
        );
        yield toolMsg;
        continue;
      }

      // 只在有实际内容更新时 yield（避免重复）
      if (chunk.hasContent || chunk.hasThinking) {
        yield ChatMessage(
          id: 'temp_${DateTime.now().millisecondsSinceEpoch}',
          conversationId: conversationId,
          role: MessageRole.assistant,
          content: fullContent,
          createdAt: DateTime.now(),
          thinking: fullThinking.isNotEmpty ? fullThinking : null,
        );
      }
    }

    // 不在 sendMessageStream 中自动保存，由调用方（chat_page）负责保存
    // 避免工具调用流程中产生双重保存（auto-save + chat_page 手动保存）
  }

  /// 原生 Anthropic tool_use 流式发送 —— 内部处理完整工具调用循环
  Stream<ChatMessage> sendMessageStreamNative({
    required String conversationId,
    required String message,
    required Future<ToolResult> Function(String toolName, Map<String, dynamic> args) executeTool, String? imageBase64,
    String? fileName,
    String? fileType,
    String? mimeType,
    int? fileSize,
    String? extractedText,
    dynamic systemPrompt,  // String (backward compat) or List<Map> (with cache_control)
    /// 易变上下文（时间/透镜/技能目录等）。追加在当前用户消息末尾、最后一个
    /// 缓存断点之后，不进入任何缓存前缀。
    String? dynamicTail,

    /// 记忆与行为指令。注入当前用户消息、稳定历史之后（BP3 后），
    /// 记忆变化只影响尾部，不会作废 tools + system + 历史前缀。
    List<Map<String, dynamic>>? contextBlocks,
    List<Map<String, String>>? history,
    bool skipSaveUserMessage = false,
    CancelToken? cancelToken,
    double temperature = 1.0,
    double topP = 0.95,
    int maxTokens = 16384,
    int thinkingBudgetTokens = 6000,
    Map<String, dynamic>? toolChoice,
    List<Map<String, dynamic>>? toolsOverride,
    String? messageId,
    PauseToken? pauseToken,
    HookPipeline? hookPipeline,
    Set<String> activeSkills = const {},

    /// 工具执行事件（开始/结束），供 UI 实时渲染工具执行组。
    void Function(ToolStepEvent event)? onToolEvent,
    /// 恢复模式：从 checkpoint 直接加载上下文，不依赖 LLM 续写
    bool resumeFromCheckpoint = false,
    /// 恢复模式：快照写入时使用的原始消息 id。
    /// 恢复时传入的是新消息 id（用于落库），不能用它查 checkpoint。
    String? resumeCheckpointId,
  }) async* {
    if (pauseToken != null && pauseToken.isPaused) return;

    // 保存用户消息到数据库
    if (!skipSaveUserMessage) {
      await _db.addMessage(conversationId, 'user', message,
        imageBase64: imageBase64,
        fileName: fileName, fileType: fileType, mimeType: mimeType,
        fileSize: fileSize, extractedText: extractedText,
        );
    }

    // ─── 单盒生长：一个 turn 的全部段（text / thinking / toolGroup） ───
    // 段一旦提交顺序就固定，后续只翻状态，不重排结构。
    final turnParts = <ChatPart>[];

    // ─── Hook 包裹：Agent 循环层统一 intercept 所有工具调用 ───
    Future<ToolResult> executeToolWithHooks(String toolName, Map<String, dynamic> args) async {
      // 工具步骤开始：追加到当前工具段（连续调用合并成组）
      final stepId = 'call_${DateTime.now().microsecondsSinceEpoch}';
      final argsSummary = _summarizeArgs(args);
      final argsFull = _truncate(argsJson(args), 4000);
      _appendStepInPlace(
        turnParts,
        ToolStep(
          callId: stepId,
          name: toolName,
          argsSummary: argsSummary,
          argsFull: argsFull,
        ),
      );
      onToolEvent?.call(ToolStepEvent(
        callId: stepId,
        toolName: toolName,
        argsSummary: argsSummary,
        argsFull: argsFull,
        parts: List<ChatPart>.of(turnParts),
      ));

      if (hookPipeline != null) {
        final ctx = HookContext.forToolUse(
          toolName: toolName,
          params: args,
          conversationId: conversationId,
        );
        await hookPipeline!.execute(HookEvent.beforeToolUse, ctx);
        if (ctx.isBlocked) {
          final blocked = ToolResult(
            toolName: toolName,
            success: false,
            output: '',
            error: ctx.blockReason ?? '安全策略阻止',
            status: ToolStatus.denied,
          );
          _finishStepInPlace(turnParts, stepId, blocked);
          onToolEvent?.call(ToolStepEvent(
            callId: stepId,
            toolName: toolName,
            argsSummary: argsSummary,
            argsFull: argsFull,
            result: blocked,
            parts: List<ChatPart>.of(turnParts),
          ));
          return blocked;
        }
      }

      final result = await executeTool(toolName, args);
      _finishStepInPlace(turnParts, stepId, result);
      onToolEvent?.call(ToolStepEvent(
        callId: stepId,
        toolName: toolName,
        argsSummary: argsSummary,
        argsFull: argsFull,
        result: result,
        parts: List<ChatPart>.of(turnParts),
      ));

      if (hookPipeline != null) {
        if (!result.success) {
          final failCtx = HookContext(HookEvent.onToolFailure, {
            'toolName': toolName,
            'params': args,
            'error': result.error,
            'conversationId': conversationId,
          });
          await hookPipeline!.execute(HookEvent.onToolFailure, failCtx);
        }
        final afterCtx = HookContext(HookEvent.afterToolUse, {
          'toolName': toolName,
          'params': args,
          'success': result.success,
          'output': result.success ? result.output : (result.error ?? ''),
          'conversationId': conversationId,
        });
        await hookPipeline!.execute(HookEvent.afterToolUse, afterCtx);
      }

      return result;
    }

    // ─── 构建初始 API 消息列表 ───
    final apiMessages = <Map<String, dynamic>>[];

    // 易变尾巴：排在最后一个缓存断点之后，不进入任何缓存前缀
    final tailBlocks = <Map<String, dynamic>>[];
    final tailText = dynamicTail?.trim() ?? '';
    if (tailText.isNotEmpty) {
      // _tail 标记让"恢复快照里的旧尾巴"也能被识别并剔除；
      // 发请求前由 sanitizeMessages 统一剥掉。
      tailBlocks.add({'type': 'text', 'text': tailText, '_tail': true});
    }
    bool isTailBlock(Object? block) =>
        block is Map &&
        (block['_tail'] == true || tailBlocks.any((t) => identical(t, block)));

    // 记忆/行为块：带 _ctx 标记，快照恢复时据此替换成最新内容；
    // 请求前 syncCacheControl 会清掉标记，不会发给 API。
    final contextBlockList = <Map<String, dynamic>>[
      for (final block in contextBlocks ?? const <Map<String, dynamic>>[])
        {...Map<String, dynamic>.from(block), '_ctx': true},
    ];

    // 稳定历史末尾的消息索引：断点 3 落在这里，跨轮可复用
    var historyEndIndex = -1;

    // 恢复模式：从 context_snapshot 加载完整的 apiMessages 快照。
    // 快照写入时用的是被中断消息 id，恢复时不能用新消息 id 查询，
    // 因此优先使用 resumeCheckpointId。
    final checkpointId = resolveResumeCheckpointId(
      resumeFromCheckpoint: resumeFromCheckpoint,
      resumeCheckpointId: resumeCheckpointId,
      messageId: messageId,
    );
    if (resumeFromCheckpoint && checkpointId != null) {
      final checkpoint = await _db.getPauseCheckpoint(checkpointId);
      if (checkpoint != null && checkpoint['context_data'] != null) {
        final decoded = jsonDecode(checkpoint['context_data'] as String);
        if (decoded is List) {
          for (final m in decoded) {
            if (m is Map<String, dynamic>) apiMessages.add(m);
          }
        }
      }

      if (apiMessages.isNotEmpty) {
        // 暂停期间可能改了预设/记忆：system 用当前配置重建，不再沿用快照里
        // 暂停那一刻的 system。历史摘要仍然保留，只是并进新的 system blocks。
        if (systemPrompt is List ||
            (systemPrompt is String && systemPrompt.isNotEmpty)) {
          final summary = await _db.getConversationSummary(conversationId);
          final freshSystem = buildInitialMessages(
            systemPrompt: systemPrompt,
            history: (summary != null && summary.trim().isNotEmpty)
                ? [
                    {'role': 'system', 'content': summary},
                  ]
                : null,
          ).where((m) => m['role'] == 'system').toList();
          apiMessages.removeWhere((m) => m['role'] == 'system');
          apiMessages.insertAll(0, freshSystem);
        }

        historyEndIndex = apiMessages.length - 1;

        // 旧快照里的记忆块与易变尾巴都是上一轮的临时内容：先移除，
        // 再按最新内容重新注入，避免时间/浏览器状态重复或过期。
        for (final m in apiMessages) {
          final content = m['content'];
          if (content is List) {
            content.removeWhere(
                (b) => b is Map && (b['_ctx'] == true || b['_tail'] == true));
          }
        }

        final trailingBlocks = <Map<String, dynamic>>[
          // 继续生成的指令是当前轮的用户输入；恢复时随记忆/时间尾巴一起追加
          if (message.trim().isNotEmpty) {'type': 'text', 'text': message},
          ...contextBlockList,
          ...tailBlocks,
        ];
        if (trailingBlocks.isNotEmpty) {
          final last = apiMessages.last;
          final content = last['content'];
          if (last['role'] == 'user' && content is List) {
            content.addAll(trailingBlocks);
          } else if (last['role'] == 'assistant' &&
              !(content is List &&
                  content.any((b) => b is Map && b['type'] == 'tool_use'))) {
            apiMessages.add({'role': 'user', 'content': [...trailingBlocks]});
          }
        }
      }
    }

    // 快照缺失或为空时回退到 history 构建，避免发出空 messages 导致 400。
    if (apiMessages.isEmpty) {
      apiMessages.addAll(buildInitialMessages(
        systemPrompt: systemPrompt,
        history: history,
      ));

      historyEndIndex = apiMessages.length - 1;

      // 当前用户消息：文本在前（断点 4 落在这里），图片与易变尾巴排在其后
      final userText = message.isEmpty && imageBase64 != null
          ? '请描述这张图片的内容。'
          : message;
      final extra = <Map<String, dynamic>>[
        if (imageBase64 != null)
          {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': mimeType ?? 'image/jpeg',
              'data': imageBase64,
            },
          },
        ...contextBlockList,
        ...tailBlocks,
      ];

      if (apiMessages.isNotEmpty && apiMessages.last['role'] == 'user') {
        // 与 ContextBuilder 的同角色合并规则保持一致（'\n\n' 连接），
        // 这样下一轮从 DB 重建历史时前缀逐字相同。
        final rawBlocks = apiMessages.last['content'] as List;
        apiMessages.last['content'] = mergeUserMessageContent(
          rawBlocks: rawBlocks,
          text: userText,
          extra: extra,
        );
      } else {
        apiMessages.add({
          'role': 'user',
          'content': <Map<String, dynamic>>[
            {'type': 'text', 'text': userText},
            ...extra,
          ],
        });
      }
    }

    final tempMsgId = messageId ?? 'native_${DateTime.now().millisecondsSinceEpoch}';
    final toolHandler = ToolExecutionHandler();
    final loopMonitor = LoopMonitor(windowSize: 30);
    const progressInterval = 5;
    const safetyLimit = 200;
    final tracer = AgentTracer(conversationId: conversationId, db: _db);

    // ─── 工具组激活状态（会话级，落库；basic 恒可用） ───
    var activation = await ToolActivationStore.instance.load(conversationId);
    final systemHash = cacheHashOf(systemPrompt);

    // ─── 缓存断点同步 ───
    // 显式缓存最多 4 个 cache_control 断点（MiniMax 等网关），按 tools → system → messages 分层，
    // 改动哪一层，该层及之后的缓存全部失效。所以断点只落在稳定内容上：
    //   1) tools 最后一个工具（在 llm_client 内处理）
    //   2) system 最后一个 block —— 覆盖全部稳定系统提示
    //   3) history 最后一条消息末尾 —— 跨轮复用的锚点
    //   4) 当前消息最后一个稳定 block —— 工具循环里每轮后移，实现增量缓存
    // 记忆块、易变尾巴与图片排在断点之后，不进入任何缓存前缀：
    // 记忆块是每轮临时注入的，若放它进前缀，下一轮从 DB 重建的历史
    // （不含记忆块）就和上一轮发送内容对不上，整段历史会掉出缓存。
    bool isContextBlock(Object? block) =>
        block is Map && block['_ctx'] == true;

    void markBreakpoint(Map<String, dynamic> msg) {
      final content = msg['content'];
      if (content is! List) return;
      for (var i = content.length - 1; i >= 0; i--) {
        final block = content[i];
        if (block is Map &&
            block['type'] != 'image' &&
            !isTailBlock(block) &&
            !isContextBlock(block)) {
          // 历史 block 可能是 Map<String, String>，直接赋值类型不匹配，整块替换
          content[i] = <String, dynamic>{
            ...Map<String, dynamic>.from(block),
            'cache_control': {'type': 'ephemeral'},
          };
          return;
        }
      }
    }

    void syncCacheControl() {
      // Step 1: 清除旧断点（checkpoint 快照里可能残留）。
      // _ctx 标记要保留：它是本轮临时块的唯一标识，发请求前由
      // _sanitizeMessages 统一剥掉，不能在这里删。
      for (final msg in apiMessages) {
        final content = msg['content'];
        if (content is List) {
          for (final block in content) {
            if (block is Map) {
              block.remove('cache_control');
            }
          }
        }
      }

      // Step 2: system 末尾
      final sysIdx = apiMessages.indexWhere((m) => m['role'] == 'system');
      if (sysIdx >= 0) markBreakpoint(apiMessages[sysIdx]);

      // Step 3: 稳定历史末尾
      if (historyEndIndex >= 0 && historyEndIndex < apiMessages.length) {
        markBreakpoint(apiMessages[historyEndIndex]);
      }

      // Step 4: 当前消息末尾（每轮后移）
      if (apiMessages.isNotEmpty) markBreakpoint(apiMessages.last);
    }
    syncCacheControl();

    // 暂停时落 checkpoint：保存当前 apiMessages 快照（可附加本轮已生成正文）。
    // 恢复时模型能看到完整上下文与原文，直接续写，而不是重新作答或硬拼片段。
    Future<void> persistResumeCheckpoint({String? partialText}) async {
      final id = messageId;
      if (id == null) return;
      final snapshot = buildCheckpointSnapshot(apiMessages,
          partialText: partialText);
      try {
        await _db.savePauseCheckpoint(id, jsonEncode(snapshot));
      } catch (e) {
        // checkpoint 只是续写优化，写失败不能影响暂停本身
        print('[Chat] save pause checkpoint failed: $e');
      }
    }

    // ─── 工具调用循环 ───
    for (int round = 0; round < safetyLimit; round++) {
      if (pauseToken != null && pauseToken.isPaused) {
        await persistResumeCheckpoint();
        break;
      }
      if (cancelToken != null && cancelToken.isCancelled) break;

      // —— LLM 流式调用 ——
      String fullThinking = '';
      String thinkingSignature = '';
      String fullText = '';
      final toolUseBlocks = <Map<String, dynamic>>[];
      bool inToolBlock = false;
      String? currentToolId;
      String? currentToolName;
      String currentToolInput = '';

      final activeTools = toolsOverride ?? ChatRepository.toolsFor(activation);
      final toolsHash = cacheHashOf(activeTools);
      await for (final chunk in _client.chatStream(
        '',
        tools: activeTools,
        directMessages: sanitizeMessages(apiMessages),
        cancelToken: cancelToken,
        temperature: temperature,
        topP: topP,
        maxTokens: maxTokens,
        thinkingBudgetTokens: thinkingBudgetTokens,
        toolChoice: toolChoice,
      )) {
        if (chunk.isCacheInfo) {
          tracer.recordCacheUsage(
            cacheRead: chunk.cacheReadInputTokens,
            cacheCreate: chunk.cacheCreationInputTokens,
            cacheFresh: chunk.cacheFreshInputTokens,
          );
          final total = chunk.cacheReadInputTokens + chunk.cacheCreationInputTokens + chunk.cacheFreshInputTokens;
          if (total > 0) print('[CACHE] round=$round ${chunk.cacheHitSummary}');
          if (round == 0 && chunk.cacheReadInputTokens == 0 && total > 0) {
            final prev = _cacheFingerprints[conversationId];
            final now = DateTime.now();
            final estimated = estimatePromptTokens(apiMessages);
            final reason = classifyCacheMiss(
              prev: prev,
              now: now,
              toolsHash: toolsHash,
              systemHash: systemHash,
              cacheCreate: chunk.cacheCreationInputTokens,
              estimatedTokens: estimated,
              ttlSeconds: cacheTtlSecondsFor(_client.baseUrl),
            );
            tracer.recordCacheMiss(reason);
            final gap = prev == null ? -1 : now.difference(prev.at).inSeconds;
            print('[CACHE-MISS] reason=$reason gap=${gap}s '
                'tools=$toolsHash system=$systemHash est=$estimated');
          }
          continue;
        }

        if (chunk.isReconnecting) {
          yield ChatMessage(
            id: 'reconnect_${DateTime.now().millisecondsSinceEpoch}',
            conversationId: conversationId,
            role: MessageRole.system,
            content: chunk.content ?? '🔄 正在重连...',
            createdAt: DateTime.now(),
          );
          continue;
        }

        if (chunk.hasThinking && chunk.thinking != null) fullThinking = chunk.thinking!;
        if (chunk.thinkingSignature != null) thinkingSignature = chunk.thinkingSignature!;
        if (chunk.hasContent && chunk.content != null) fullText = chunk.content!;

        if (chunk.isToolCall && chunk.toolName != null && chunk.toolUseId != null) {
          if (!inToolBlock) {
            inToolBlock = true;
            currentToolId = chunk.toolUseId;
            currentToolName = chunk.toolName;
            currentToolInput = chunk.toolInput ?? '';
          }
        }
        if (chunk.isToolCall && chunk.toolInput != null) {
          currentToolInput = chunk.toolInput!;
        }
        if (chunk.isToolCallFinished && inToolBlock && currentToolId != null) {
          toolUseBlocks.add({
            'id': currentToolId,
            'name': currentToolName ?? 'unknown',
            'input': _parseToolArgs(currentToolInput),
          });
          inToolBlock = false;
          currentToolId = null;
        }

        // 暂停检测 + 取消检测：循环内实时检测，阻断期间所有 yield
        if (pauseToken != null && pauseToken.isPaused) break;
        if (cancelToken != null && cancelToken.isCancelled) break;

        yield ChatMessage(
          id: tempMsgId,
          conversationId: conversationId,
          role: MessageRole.assistant,
          // 整个 turn 的累计正文（跨轮不覆盖）
          content: ChatParts.textOf(turnParts, liveText: fullText),
          createdAt: DateTime.now(),
          thinking: ChatParts.lastThinkingOf(turnParts, live: fullThinking),
          toolCall: inToolBlock ? currentToolName : null,
          toolInput: inToolBlock ? currentToolInput : null,
          // 段快照：已提交段 + 正在生长的 thinking/text 尾段
          parts: ChatParts.withLiveTail(
            turnParts,
            thinking: fullThinking,
            text: fullText,
          ),
        );

        // 内容结束，退出本轮
        if (chunk.isContentFinished) break;
      }

      // —— 本轮文本/思考提交为段：段序到此固定，后续工具执行只追加 ——
      if (fullThinking.trim().isNotEmpty) {
        turnParts.add(ChatPart.thinking(fullThinking));
      }
      if (fullText.trim().isNotEmpty) {
        turnParts.add(ChatPart.text(fullText));
      }

      // 暂停检测：用户主动暂停时，保存 partial content 与上下文快照，然后停止
      if (pauseToken != null && pauseToken.isPaused) {
        final partialText = ChatParts.textOf(turnParts);
        if (messageId != null) {
          await _db.updatePartialMessage(
            messageId: messageId,
            conversationId: conversationId,
            partialContent: partialText,
            tokenOffset: 0,
            isTruncated: true,
            streamState: 'paused',
            parts: ChatParts.encode(turnParts),
          );
        }
        await persistResumeCheckpoint(partialText: partialText);
        break;
      }

      // HTTP 流被取消（非暂停）
      if (cancelToken != null && cancelToken.isCancelled) break;

      // —— 截断检测 ——
      if (inToolBlock && currentToolId != null && currentToolName != null) {
        toolUseBlocks.add({
          'id': currentToolId,
          'name': currentToolName,
          'input': _parseToolArgs(currentToolInput),
          '_truncated': true,
        });
        inToolBlock = false;
      }

      if (cancelToken != null && cancelToken.isCancelled) break;

      tracer.recordLlmCall(
        model: _client.model,
        round: round,
        thinkingChars: fullThinking.length,
        thinkingBudget: thinkingBudgetTokens,
        truncated: toolUseBlocks.any((b) => b['_truncated'] == true),
      );

      // —— 无工具调用：正常结束 ——
      if (toolUseBlocks.isEmpty) {
        final turnText = ChatParts.textOf(turnParts);
        final turnThinking = ChatParts.lastThinkingOf(turnParts);
        if (turnText.isNotEmpty || turnThinking != null) {
          if (messageId != null) {
            await _db.finalizeStreamMessage(
              messageId: messageId, conversationId: conversationId,
              content: turnText,
              thinking: turnThinking,
              parts: ChatParts.encode(turnParts),
            );
          } else {
            await _db.addMessage(conversationId, 'assistant', turnText,
                id: tempMsgId,
                thinking: turnThinking,
                parts: ChatParts.encode(turnParts));
          }
        }
        break;
      }

      // —— 构建 assistant content blocks ——
      final assistantContent = <Map<String, dynamic>>[];
      if (fullThinking.isNotEmpty) {
        final tb = <String, dynamic>{'type': 'thinking', 'thinking': fullThinking};
        if (thinkingSignature.isNotEmpty) tb['signature'] = thinkingSignature;
        assistantContent.add(tb);
      }
      if (fullText.isNotEmpty) {
        assistantContent.add({'type': 'text', 'text': fullText});
      }
      for (final tb in toolUseBlocks) {
        assistantContent.add({
          'type': 'tool_use',
          'id': tb['id'], 'name': tb['name'], 'input': tb['input'],
        });
      }
      apiMessages.add({'role': 'assistant', 'content': assistantContent});

      // —— 上下文用量检查（不截断 thinking，思维链连续性优先） ——
      // thinking 块必须完整保留，兼容要求回传签名的网关（如 MiniMax Interleaved Thinking）。
      // 当上下文用量超过 80% 阈值时，向 UI 层发出信号，
      // 由 ContextManager 的滚动摘要机制在每轮结束后处理压缩。
      if (_isContextNearLimit(apiMessages)) {
        yield ChatMessage(
          id: 'ctx_warn_${DateTime.now().millisecondsSinceEpoch}',
          conversationId: conversationId,
          role: MessageRole.system,
          content: '⚠️ 上下文用量已达 ${(_estimateApiTokens(apiMessages) / apiContextLimit * 100).toStringAsFixed(0)}%，将在本轮结束后自动压缩。',
          createdAt: DateTime.now(),
        );
      }

      // —— 中间轮次：把当前 turn 的段写回 DB（工具执行前先落盘，崩溃可恢复） ——
      if (messageId != null) {
        await _db.updatePartialMessage(
          messageId: messageId,
          conversationId: conversationId,
          partialContent: ChatParts.textOf(turnParts),
          tokenOffset: 0,
          isTruncated: false,
          streamState: 'streaming',
          parts: ChatParts.encode(turnParts),
        );
      }
      // 工具调用结果已通过 tool role 消息保留完整上下文

      // —— handle skill_load / skill_unload before regular tool execution ——
      // 收集所有 meta tool 的 tool_result block，与 regular tool results 合并为一条 user 消息
      final nonActivationBlocks = <Map<String, dynamic>>[];
      final metaToolResultBlocks = <Map<String, dynamic>>[];
      for (final tb in toolUseBlocks) {
        if (tb['name'] == 'skill_load') {
          // ── LLM 自主加载 Skill ──
          final args = tb['input'] is Map
              ? Map<String, dynamic>.from(tb['input'] as Map)
              : <String, dynamic>{};
          final skillName = args['skill_name'] as String? ?? '';
          var skill = SkillRegistry.instance.getSkill(skillName);
          if (skill == null && skillName.isNotEmpty) {
            // 可能是用户/模型刚写进 skills/ 的新技能：立刻重扫一次再查
            await SkillLoader.rescanFromSettings();
            skill = SkillRegistry.instance.getSkill(skillName);
          }
          final buf = StringBuffer();
          if (skill != null) {
            activeSkills.add(skillName);
            SkillRegistry.instance.recordUse(skillName);
            // 技能内容只通过 tool_result 进入上下文：改 system 会让该层及之后的缓存全部失效
            buf.writeln('Skill "$skillName" 已加载。以下为该模块的工作指引：');
            buf.writeln(skill.systemPromptSnippet);
            // 技能声明的工具组自动激活 —— 省掉模型"先激活再干活"的一次往返
            if (skill.requiredGroups.isNotEmpty) {
              final outcome = ToolRegistry.instance.processActivateTools(
                skill.requiredGroups,
                activation,
              );
              if (outcome.added.isNotEmpty || outcome.overflow.isNotEmpty) {
                activation = outcome.state;
                await ToolActivationStore.instance.save(conversationId, activation);
                buf.writeln();
                buf.writeln('[工具组] ${outcome.describe()}');
                print('[Activation] skill=$skillName groups=${activation.activeGroupLabels} '
                    'tools=${activation.activeToolNames.length}');
              }
            }
          } else {
            buf.writeln('Skill "$skillName" 未找到。可用 skills: ${SkillRegistry.instance.enabledNames.join(", ")}');
          }
          metaToolResultBlocks.add({
            'type': 'tool_result',
            'tool_use_id': tb['id'],
            'content': buf.toString(),
          });
        } else if (tb['name'] == 'skill_unload') {
          // ── LLM 卸载 Skill ──
          final args = tb['input'] is Map
              ? Map<String, dynamic>.from(tb['input'] as Map)
              : <String, dynamic>{};
          final skillName = args['skill_name'] as String? ?? '';
          activeSkills.remove(skillName);
          metaToolResultBlocks.add({
            'type': 'tool_result',
            'tool_use_id': tb['id'],
            'content': 'Skill "$skillName" 已卸载。',
          });
        } else if (tb['name'] == 'activate_tools') {
          // ── LLM 激活/停用工具组：改本轮之后所有请求的 schema 可见范围 ──
          final args = tb['input'] is Map
              ? Map<String, dynamic>.from(tb['input'] as Map)
              : <String, dynamic>{};
          final rawGroups = args['tool_groups'];
          final outcome = ToolRegistry.instance.processActivateTools(
            rawGroups is List ? rawGroups : null,
            activation,
          );
          activation = outcome.state;
          await ToolActivationStore.instance.save(conversationId, activation);
          print('[Activation] conversation=$conversationId '
              'groups=${activation.activeGroupLabels} tools=${activation.activeToolNames.length}');
          metaToolResultBlocks.add({
            'type': 'tool_result',
            'tool_use_id': tb['id'],
            'content': outcome.describe(),
          });
        } else {
          nonActivationBlocks.add(tb);
        }
      }

      // —— 执行工具（委托给 ToolExecutionHandler） ——
      final execResult = nonActivationBlocks.isEmpty
          ? const ToolExecutionResult(toolResultBlocks: [])
          : await toolHandler.executeTools(
              blocks: nonActivationBlocks,
              executeTool: executeToolWithHooks,
              loopDetector: loopMonitor.detector,
              onToolStart: (name, argsJson) {},
              onFatal: (reason) {},
            );

      // HTTP 流被取消（非暂停）
      if (cancelToken != null && cancelToken.isCancelled) {
        yield ChatMessage(
          id: 'paused_${DateTime.now().millisecondsSinceEpoch}',
          conversationId: conversationId,
          role: MessageRole.system,
          content: '⏸️ 生成已暂停，工具结果已阻断。点击继续按钮恢复。',
          createdAt: DateTime.now(),
        );
        break;
      }

      if (execResult.fatalError != null) {
        yield ChatMessage(
          id: 'efatal_${DateTime.now().millisecondsSinceEpoch}',
          conversationId: conversationId,
          role: MessageRole.system,
          content: '⚠️ ${execResult.fatalError}',
          createdAt: DateTime.now(),
        );
        await tracer.flush();
        return;
      }

      // —— 合并所有 tool_result block（meta + regular），保持一条 user 消息 ——
      final allToolResultBlocks = [
        ...metaToolResultBlocks,
        ...execResult.toolResultBlocks,
      ];

      // —— 保存工具结果到 DB ——
      for (final tb in toolUseBlocks) {
        final tr = allToolResultBlocks.firstWhere(
            (r) => r['tool_use_id'] == tb['id'],
            orElse: () => {'tool_use_id': tb['id'], 'content': ''},
          );
        final toolName = tb['name'] as String;
        final content = tr['content'] as String;
        final ok = !content.startsWith('Error:');
        await _db.addMessage(conversationId, 'tool',
            ok ? '【$toolName 执行成功】\n$content' : '【$toolName 执行失败】\n错误：$content',
            );
      }

      // —— 追加到上下文 ——
      if (allToolResultBlocks.isNotEmpty) {
        apiMessages.add({'role': 'user', 'content': allToolResultBlocks});
      }

      // 暂停检测：工具结果已并入上下文，落 checkpoint 后停止，恢复时可直接续跑
      if (pauseToken != null && pauseToken.isPaused) {
        if (messageId != null) {
          await _db.updatePartialMessage(
            messageId: messageId,
            conversationId: conversationId,
            partialContent: ChatParts.textOf(turnParts),
            tokenOffset: 0,
            isTruncated: true,
            streamState: 'paused',
            parts: ChatParts.encode(turnParts),
          );
        }
        await persistResumeCheckpoint();
        break;
      }

      // —— 循环检测 ——
      final loopResult = loopMonitor.check();
      if (loopResult.hardStop != null) {
        tracer.recordLoopDetection(nudge: loopResult.hardStop!, severity: 'hard', round: round);
        await tracer.flush();
        yield ChatMessage(
          id: 'loop_hard_${DateTime.now().millisecondsSinceEpoch}',
          conversationId: conversationId,
          role: MessageRole.system,
          content: loopResult.hardStop!,
          createdAt: DateTime.now(),
        );
        return;
      }
      if (loopResult.softNudge != null) {
        tracer.recordLoopDetection(nudge: loopResult.softNudge!, severity: 'soft', round: round);
        // Merge nudge into last tool_result block to avoid consecutive user messages
        final lastUserMsg = apiMessages.last;
        final content = lastUserMsg['content'];
        if (content is List && content.isNotEmpty) {
          final lastBlock = content.last;
          if (lastBlock is Map<String, dynamic>) {
            lastBlock['content'] = '${lastBlock['content']}\n\n[SYSTEM]: ${loopResult.softNudge}';
          }
        }
      }

      // —— 同步缓存断点，下一轮 API 调用可命中本轮增量 ——
      syncCacheControl();
      _cacheFingerprints[conversationId] = CacheFingerprint(
        at: DateTime.now(),
        toolsHash: toolsHash,
        systemHash: systemHash,
      );

      // —— 进度提示 ——
      if ((round + 1) % progressInterval == 0) {
        yield ChatMessage(
          id: 'progress_${DateTime.now().millisecondsSinceEpoch}',
          conversationId: conversationId,
          role: MessageRole.system,
          content: '⏳ 已完成 ${round + 1} 轮工具调用，任务仍在进行中...',
          createdAt: DateTime.now(),
        );
      }
    }
    await tracer.flush(); // persist execution trace
  }

  /// 把工具步骤追加到段序列（原地修改：连续 tool_use 合并成一组）。
  static void _appendStepInPlace(List<ChatPart> parts, ToolStep step) {
    if (parts.isNotEmpty && parts.last.isTool) {
      parts[parts.length - 1] = parts.last.upsertStep(step);
    } else {
      parts.add(ChatPart.tool([step]));
    }
  }

  /// 把某个步骤翻成终态（只改状态，不动段序）。
  static void _finishStepInPlace(
      List<ChatPart> parts, String stepId, ToolResult result) {
    for (var i = parts.length - 1; i >= 0; i--) {
      final part = parts[i];
      if (!part.isTool) continue;
      final idx = part.steps.indexWhere((s) => s.callId == stepId);
      if (idx < 0) continue;
      final old = part.steps[idx];
      final merged = ToolStep.fromResult(
        callId: old.callId,
        name: old.name,
        argsSummary: old.argsSummary,
        argsFull: old.argsFull,
        result: result,
      );
      final nextSteps = List<ToolStep>.of(part.steps);
      nextSteps[idx] = merged;
      parts[i] = part.copyWith(steps: nextSteps);
      return;
    }
  }

  /// 参数摘要：优先挑出最 informative 的字段，一行内展示。
  static String _summarizeArgs(Map<String, dynamic> args) {
    const preferred = [
      'path', 'filePath', 'from', 'to', 'command', 'code', 'query',
      'url', 'skill_name', 'name', 'title', 'prompt',
    ];
    final parts = <String>[];
    for (final key in preferred) {
      final v = args[key];
      if (v == null) continue;
      final s = v.toString().replaceAll('\n', ' ').trim();
      if (s.isEmpty) continue;
      parts.add('$key: ${s.length > 48 ? '${s.substring(0, 48)}…' : s}');
      if (parts.length >= 2) break;
    }
    if (parts.isEmpty) {
      for (final entry in args.entries) {
        final s = entry.value.toString().replaceAll('\n', ' ').trim();
        if (s.isEmpty || s == 'null') continue;
        parts.add('${entry.key}: ${s.length > 24 ? '${s.substring(0, 24)}…' : s}');
        if (parts.length >= 2) break;
      }
    }
    return parts.join(' · ');
  }

  static String argsJson(Map<String, dynamic> args) {
    try {
      return jsonEncode(args);
    } catch (_) {
      return args.toString();
    }
  }

  static String _truncate(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max)}…（已截断）';

  /// 解析工具调用参数：先直接解析，失败则 JSON 修复
  static Map<String, dynamic> _parseToolArgs(String input) {
    if (input.isEmpty) return {};
    try {
      final decoded = jsonDecode(input);
      if (decoded is Map<String, dynamic>) return decoded;
      return {};
    } catch (_) {}
    final repaired = JsonRepair.repair(input);
    if (repaired != null) {
      try {
        final decoded = jsonDecode(repaired);
        if (decoded is Map<String, dynamic>) return decoded;
      } catch (_) {}
    }
    return {};
  }

  /// 估算 apiMessages 列表的 token 开销。
  /// 只做粗略估算，用于判断是否接近上下文窗口上限。
  int _estimateApiTokens(List<Map<String, dynamic>> apiMessages) {
    int totalChars = 0;
    for (final msg in apiMessages) {
      final content = msg['content'];
      if (content is String) {
        totalChars += content.length;
      } else if (content is List) {
        for (final block in content) {
          if (block is Map) {
            final text = block['text'] ?? block['thinking'] ?? '';
            if (text is String) totalChars += text.length;
            final input = block['input'];
            if (input is Map) totalChars += input.toString().length;
            final toolContent = block['content'];
            if (toolContent is String) totalChars += toolContent.length;
          }
        }
      }
    }
    // 中文 ~2 chars/token, 英文 ~4 chars/token, 取中间值 3 + JSON 结构 15% 开销
    return (totalChars / 3.0 * 1.15).round();
  }

  /// 上下文窗口的估算上限，由当前 API 预设的 contextWindow 驱动；
  /// 未设置时退回 180K。只用于本轮内的"接近上限"提示，
  /// 真正的滚动摘要阈值由 [ContextManager] 按同一窗口计算。
  static int apiContextLimit = 180000;
  static const double _apiContextWarnThreshold = 0.80;

  /// 检查 apiMessages 是否接近上下文窗口上限。
  /// 返回 true 表示应该触发上下文压缩（由上层
  /// [ConversationSession.contextManager] 的滚动摘要机制处理）。
  bool _isContextNearLimit(List<Map<String, dynamic>> apiMessages) {
    final estimated = _estimateApiTokens(apiMessages);
    return estimated > (apiContextLimit * _apiContextWarnThreshold).round();
  }

  Stream<ChatMessage> streamResponse({
    required String message,
    String? systemPrompt,
    List<Map<String, String>>? history,
    List<Map<String, dynamic>>? tools,
    CancelToken? cancelToken,
    double temperature = 1.0,
    double topP = 0.95,
    int maxTokens = 16384,
    int thinkingBudgetTokens = 6000,
    Map<String, dynamic>? toolChoice,
  }) async* {
    String fullThinking = '';
    String fullContent = '';
    String? toolName;
    String? toolInput;
    bool toolFinished = false;

    await for (final chunk in _client.chatStream(message,
      history: history,
      systemPrompt: systemPrompt,
      tools: tools,
      cancelToken: cancelToken,
      temperature: temperature,
      topP: topP,
      maxTokens: maxTokens,
      thinkingBudgetTokens: thinkingBudgetTokens,
      toolChoice: toolChoice,
    )) {
      // 重连提示：显示在 UI 但不累积到 fullContent，不写入上下文
      if (chunk.isReconnecting) {
        yield ChatMessage(
          id: 'reconnect_${DateTime.now().millisecondsSinceEpoch}',
          conversationId: '',
          role: MessageRole.system,
          content: chunk.content ?? '🔄 正在重连...',
          createdAt: DateTime.now(),
        );
        continue;
      }

      if (chunk.hasThinking && chunk.thinking != null) {
        fullThinking = chunk.thinking!;
      }
      if (chunk.hasContent && chunk.content != null) {
        fullContent = chunk.content!;
      }

      // 追踪原生工具调用
      if (chunk.isToolCall) {
        toolName = chunk.toolName;
        toolInput = chunk.toolInput;
      }
      if (chunk.isToolCallFinished) {
        toolFinished = true;
      }

      yield ChatMessage(
        id: 'temp_${DateTime.now().millisecondsSinceEpoch}',
        conversationId: '',
        role: MessageRole.assistant,
        content: fullContent,
        createdAt: DateTime.now(),
        thinking: fullThinking.isNotEmpty ? fullThinking : null,
        toolCall: toolFinished ? toolName : null,
        toolInput: toolFinished ? toolInput : null,
      );
    }
  }

  Stream<ChatMessage> streamResponseWithTools({
    required String message,
    required Future<String> Function(String toolName, Map<String, dynamic> args) executeTool, String? systemPrompt,
    List<Map<String, String>>? history,
    CancelToken? cancelToken,
  }) async* {
    String fullThinking = '';
    String fullContent = '';
    final buffer = StringBuffer();

    await for (final chunk in _client.chatStream(message, history: history, systemPrompt: systemPrompt, cancelToken: cancelToken)) {
      if (chunk.hasThinking && chunk.thinking != null) {
        fullThinking = chunk.thinking!;
        yield ChatMessage(
          id: 'thinking_${DateTime.now().millisecondsSinceEpoch}',
          conversationId: '',
          role: MessageRole.assistant,
          content: '',
          createdAt: DateTime.now(),
          thinking: fullThinking,
        );
      }

      if (chunk.hasContent && chunk.content != null) {
        buffer.write(chunk.content);
        var content = buffer.toString();

        int toolStart;
        while ((toolStart = content.indexOf('<tool>')) != -1) {
          final beforeTool = content.substring(0, toolStart);
          if (beforeTool.isNotEmpty) {
            fullContent += beforeTool;
            yield ChatMessage(
              id: 'temp_${DateTime.now().millisecondsSinceEpoch}',
              conversationId: '',
              role: MessageRole.assistant,
              content: fullContent,
              createdAt: DateTime.now(),
            );
          }

          content = content.substring(toolStart + 6);
          buffer.clear();
          buffer.write(content);

          final toolEnd = content.indexOf('</tool>');
          if (toolEnd != -1) {
            final toolJson = content.substring(0, toolEnd);
            content = content.substring(toolEnd + 7);
            buffer.clear();
            buffer.write(content);

            try {
              final json = jsonDecode(toolJson) as Map<String, dynamic>;
              final toolName = json['name'] as String?;
              final args = json['arguments'] as Map<String, dynamic>? ?? {};

              if (toolName != null) {
                yield ChatMessage(
                  id: 'tool_call_${DateTime.now().millisecondsSinceEpoch}',
                  conversationId: '',
                  role: MessageRole.tool,
                  content: '{"name":"$toolName","arguments":$args}',
                  createdAt: DateTime.now(),
                  fileName: toolName,
                );

                final result = await executeTool(toolName, args);
                yield ChatMessage(
                  id: 'tool_result_${DateTime.now().millisecondsSinceEpoch}',
                  conversationId: '',
                  role: MessageRole.tool,
                  content: result,
                  createdAt: DateTime.now(),
                );

                fullContent = '';
              }
            } catch (_) {
              fullContent += '<tool>$toolJson</tool>';
            }
          } else {
            break;
          }
        }

        if (content.isNotEmpty && !content.contains('</tool>')) {
          fullContent += content;
          yield ChatMessage(
            id: 'temp_${DateTime.now().millisecondsSinceEpoch}',
            conversationId: '',
            role: MessageRole.assistant,
            content: fullContent,
            createdAt: DateTime.now(),
          );
          buffer.clear();
        }
      }

      if (chunk.isContentFinished) {
        yield ChatMessage(
          id: 'final_${DateTime.now().millisecondsSinceEpoch}',
          conversationId: '',
          role: MessageRole.assistant,
          content: fullContent,
          createdAt: DateTime.now(),
          thinking: fullThinking.isNotEmpty ? fullThinking : null,
        );
      }
    }
  }

  Future<List<ChatMessage>> getMessages(String conversationId) async {
    final msgs = await _db.getMessages(conversationId);
    return msgs.map((m) => ChatMessage(
      id: m['id'] as String,
      conversationId: m['conversation_id'] as String,
      role: MessageRole.values.firstWhere((r) => r.name == m['role']),
      content: m['content'] as String,
      createdAt: DateTime.fromMillisecondsSinceEpoch(m['created_at'] as int),
      isTruncated: (m['is_truncated'] as int?) == 1,
      partialContent: m['partial_content'] as String?,
      tokenOffset: (m['token_offset'] as int?) ?? 0,
      contentHash: m['content_hash'] as String?,
      messageVersion: (m['message_version'] as int?) ?? 1,
      dependsOn: m['depends_on'] as String?,
      streamState: m['stream_state'] as String? ?? 'completed',
      imageBase64: m['image_base64'] as String?,
      thinking: m['thinking'] as String?,
      fileName: m['file_name'] as String?,
      fileType: m['file_type'] as String?,
      mimeType: m['mime_type'] as String?,
      fileSize: m['file_size'] as int?,
      extractedText: m['extracted_text'] as String?,
      parts: ChatParts.decode(m['parts'] as String?),


    )).toList();
  }

  /// 回溯到指定消息：物理删除该消息及之后的所有消息
  Future<int> backtrackTo(String conversationId, String messageId) async {
    return _db.deleteMessagesFrom(conversationId, messageId);
  }

  Future<void> deleteMessage(String messageId) => _db.deleteMessage(messageId);

  Future<String> addMessage(String conversationId, String role, String content, {
    String? thinking,
    String? fileName,
    String? fileType,
    String? mimeType,
    int? fileSize,
    String? extractedText,
  }) =>
      _db.addMessage(conversationId, role, content, thinking: thinking,
        fileName: fileName, fileType: fileType, mimeType: mimeType,
        fileSize: fileSize, extractedText: extractedText,
        );

  Future<String> createConversation(String title, {String? id, String kind = 'chat'}) =>
      _db.createConversation(title, id: id, kind: kind);
  Future<List<ChatConversation>> getConversations({bool includeTaskThreads = false}) async {
    final convs = await _db.getConversations(includeTaskThreads: includeTaskThreads);
    return convs.map((c) => ChatConversation(
      id: c['id'] as String,
      title: c['title'] as String,
      summary: c['summary'] as String?,
      kind: (c['kind'] as String?) ?? 'chat',

      createdAt: DateTime.fromMillisecondsSinceEpoch(c['created_at'] as int),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(c['updated_at'] as int),
    )).toList();
  }
  Future<void> deleteConversation(String id) => _db.deleteConversation(id);
  Future<void> deleteMessages(String conversationId) => _db.deleteMessagesByConversation(conversationId);

  Future<void> updateSummary(String conversationId, String summary) =>
      _db.updateConversationSummary(conversationId, summary);
  Future<String?> getSummary(String conversationId) =>
      _db.getConversationSummary(conversationId);
  Future<void> saveContext(String conversationId, {
    required int tokenCount,
    required int messageCount,
    int? summaryUntilMs,
    bool clearSummaryUntilMs = false,
  }) async {
    // context_data 是整块覆盖写，先合并旧字段，避免丢失摘要边界等信息。
    final existing =
        await _db.getConversationContext(conversationId) ?? <String, dynamic>{};
    final merged = <String, dynamic>{
      ...existing,
      'tokenCount': tokenCount,
      'messageCount': messageCount,
      'lastActive': DateTime.now().millisecondsSinceEpoch,
    };
    if (clearSummaryUntilMs) {
      merged.remove('summaryUntilMs');
    } else if (summaryUntilMs != null) {
      merged['summaryUntilMs'] = summaryUntilMs;
    }
    await _db.updateConversationContext(conversationId, merged);
  }

  Future<Map<String, dynamic>?> getContext(String conversationId) =>
      _db.getConversationContext(conversationId);

  Future<void> deletePauseCheckpoint(String messageId) =>
      _db.deletePauseCheckpoint(messageId);

  Future<void> updatePartialMessage({
    required String messageId,
    required String conversationId,
    required String partialContent,
    required int tokenOffset,
    required bool isTruncated,
    required String streamState,
  }) =>
      _db.updatePartialMessage(
        messageId: messageId,
        conversationId: conversationId,
        partialContent: partialContent,
        tokenOffset: tokenOffset,
        isTruncated: isTruncated,
        streamState: streamState,
      );

  Future<void> updateMessageDependsOn(String messageId, String? dependsOn) =>
      _db.updateMessageDependsOn(messageId, dependsOn);

  Future<void> updateMessageVersion(String messageId, int version) =>
      _db.updateMessageVersion(messageId, version);

  Future<Map<String, dynamic>?> getPauseCheckpoint(String messageId) =>
      _db.getPauseCheckpoint(messageId);

  Future<void> updateConversationLastTruncated(String conversationId, String? messageId) =>
      _db.updateConversationLastTruncated(conversationId, messageId);

  Future<List<ChatMessage>> getTruncatedMessages(String conversationId) async {
    final msgs = await _db.getTruncatedMessages(conversationId);
    return msgs.map((m) => ChatMessage(
      id: m['id'] as String,
      conversationId: m['conversation_id'] as String,
      role: MessageRole.values.firstWhere((r) => r.name == m['role']),
      content: m['content'] as String,
      createdAt: DateTime.fromMillisecondsSinceEpoch(m['created_at'] as int),
      isTruncated: (m['is_truncated'] as int?) == 1,
      partialContent: m['partial_content'] as String?,
      tokenOffset: (m['token_offset'] as int?) ?? 0,
      contentHash: m['content_hash'] as String?,
      messageVersion: (m['message_version'] as int?) ?? 1,
      dependsOn: m['depends_on'] as String?,
      streamState: (m['stream_state'] as String?) ?? 'completed',
      imageBase64: m['image_base64'] as String?,
      thinking: m['thinking'] as String?,
      fileName: m['file_name'] as String?,
      fileType: m['file_type'] as String?,
      mimeType: m['mime_type'] as String?,
      fileSize: m['file_size'] as int?,
      extractedText: m['extracted_text'] as String?,
    )).toList();
  }
}
