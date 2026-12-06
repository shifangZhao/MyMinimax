// LlmClient — 通用 LLM 传输层。
//
// 只需一套配置（protocol + baseUrl + apiKey + model）即可驱动，不绑定任何厂商：
// - anthropic: Messages API（/v1/messages），SSE 事件流 + thinking/签名
// - openai:    Chat Completions（/chat/completions），OpenAI SSE 流
//
// 内部消息格式保持 Anthropic 风格 block（text/tool_use/tool_result/thinking），
// 与消费者的 agent 工具循环解耦：openai 协议在传输边界做消息/工具转换。
// 早期单厂商客户端的对话职责由本类接管。

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;

/// 支持的 API 协议
enum LlmProtocol { openai, anthropic }

LlmProtocol protocolFromString(String? s) =>
    s == 'openai' ? LlmProtocol.openai : LlmProtocol.anthropic;

String protocolToString(LlmProtocol p) =>
    p == LlmProtocol.openai ? 'openai' : 'anthropic';

/// 已知在 OpenAI 协议下支持显式 `cache_control` 断点的网关域名后缀。
/// 官方 OpenAI 会因为未知字段直接 400，所以其余主机一律不透传。
const _kOpenAiCacheControlHosts = <String>[
  'aliyuncs.com', // 阿里云百炼 / DashScope
  'moonshot.cn', // Moonshot
  'kimi.com', // Kimi
  'minimaxi.com', // MiniMax 国际站
  'minimax.chat', // MiniMax 国内站
  'minimax.io',
];

bool openAiCacheControlSupported(String baseUrl) {
  var host = Uri.tryParse(baseUrl)?.host ?? '';
  if (host.isEmpty) {
    // 用户可能填了不带 scheme 的 baseUrl
    host = baseUrl.split('/').first.split('@').last.split(':').first;
  }
  host = host.toLowerCase();
  if (host.isEmpty) return false;
  return _kOpenAiCacheControlHosts.any(host.endsWith);
}

/// 通用 API 异常
class LlmApiException implements Exception {
  final String message;
  final int? statusCode;
  LlmApiException(this.message, {this.statusCode});

  @override
  String toString() =>
      statusCode != null ? 'LlmApiException($statusCode): $message' : 'LlmApiException: $message';
}

class ChatStreamResponse {
  ChatStreamResponse({
    this.thinking,
    this.content,
    this.isThinkingFinished = false,
    this.isContentFinished = false,
    this.thinkingSignature,
    this.serviceTier,
    this.stopReason,
    this.toolName,
    this.toolInput,
    this.toolUseId,
    this.isToolCall = false,
    this.isToolCallFinished = false,
    this.isToolCallTruncated = false,
    this.isReconnecting = false,
    this.cacheReadInputTokens = 0,
    this.cacheCreationInputTokens = 0,
    this.cacheFreshInputTokens = 0,
    this.isCacheInfo = false,
  });
  final String? thinking;
  final String? content;
  final bool isThinkingFinished;
  final bool isContentFinished;
  // 思考签名（用于验证完整性，仅 Anthropic 协议提供）
  final String? thinkingSignature;
  // 服务层级
  final String? serviceTier;
  // 停止原因
  final String? stopReason;
  // 工具调用相关
  final String? toolName;
  final String? toolInput;
  final String? toolUseId;
  final bool isToolCall;
  final bool isToolCallFinished;
  // 工具调用输入被截断（未收到 content_block_stop）
  final bool isToolCallTruncated;
  // 重连状态（不计入上下文，仅用于 UI 提示）
  final bool isReconnecting;
  // 缓存性能指标
  final int cacheReadInputTokens;
  final int cacheCreationInputTokens;
  final int cacheFreshInputTokens;
  final bool isCacheInfo; // 标记这是缓存元数据 chunk，非内容

  /// 缓存命中率描述
  String get cacheHitSummary {
    final total = cacheReadInputTokens + cacheCreationInputTokens + cacheFreshInputTokens;
    if (total == 0) return '';
    final hitRate = (cacheReadInputTokens / total * 100).toStringAsFixed(1);
    final read = _formatTokens(cacheReadInputTokens);
    final create = _formatTokens(cacheCreationInputTokens);
    final fresh = _formatTokens(cacheFreshInputTokens);
    return '缓存: 命中=$read 写入=$create 新鲜=$fresh | 命中率=$hitRate%';
  }

  static String _formatTokens(int n) {
    if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}k';
    return n.toString();
  }

  bool get hasThinking => thinking != null && thinking!.isNotEmpty;
  bool get hasContent => content != null && content!.isNotEmpty;
  bool get hasToolCall => isToolCall && toolName != null;
}

class LlmClient {
  LlmClient({
    required this.apiKey,
    this.baseUrl = 'https://api.openai.com/v1',
    this.model = '',
    this.protocol = LlmProtocol.openai,
    this.openAiCacheControl,
  }) {
    _initDio();
  }
  late Dio _dio;
  String apiKey;
  String baseUrl;
  String model;
  LlmProtocol protocol;

  /// OpenAI 协议下是否透传 content block 上的 `cache_control`。
  /// null（默认）= 按 [openAiCacheControlSupported] 根据 baseUrl 自动判断。
  bool? openAiCacheControl;

  bool get _emitOpenAiCacheControl =>
      openAiCacheControl ?? openAiCacheControlSupported(baseUrl);

  void _initDio() {
    final headers = <String, dynamic>{
      'Authorization': 'Bearer $apiKey',
      'Content-Type': 'application/json',
    };
    // Anthropic 官方端点读 x-api-key；同时带 Bearer 兼容各类
    // Anthropic 兼容网关（如 MiniMax /anthropic）。
    if (protocol == LlmProtocol.anthropic) {
      headers['x-api-key'] = apiKey;
      headers['anthropic-version'] = '2023-06-01';
    }
    _dio = Dio(BaseOptions(
      baseUrl: baseUrl,
      connectTimeout: const Duration(seconds: 30),
      receiveTimeout: const Duration(minutes: 5),
      sendTimeout: const Duration(minutes: 2),
      headers: headers,
    ));
  }

  void updateConfig({
    String? apiKey,
    String? model,
    String? baseUrl,
    LlmProtocol? protocol,
    bool? openAiCacheControl,
  }) {
    if (apiKey != null) this.apiKey = apiKey;
    if (model != null) this.model = model;
    if (baseUrl != null) this.baseUrl = baseUrl;
    if (protocol != null) this.protocol = protocol;
    if (openAiCacheControl != null) this.openAiCacheControl = openAiCacheControl;
    _initDio();
  }

  // ============ 文本对话 (流式) ============
  /// [systemPrompt] 支持 String 或 List<Map>（含 cache_control 的 content blocks）。
  /// [directMessages] 为 Anthropic 风格消息列表（多轮工具循环用）。
  Stream<ChatStreamResponse> chatStream(String message, {
    List<Map<String, String>>? history,
    dynamic systemPrompt,
    List<Map<String, dynamic>>? tools,
    List<Map<String, dynamic>>? directMessages,
    String? imageBase64,
    String imageMimeType = 'image/jpeg',
    CancelToken? cancelToken,
    double temperature = 1.0,
    double topP = 0.95,
    int maxTokens = 16384,
    int thinkingBudgetTokens = 6000,
    Map<String, dynamic>? toolChoice,
  }) async* {
    // ── 组装内部（Anthropic 风格）消息 ──
    final messages = <Map<String, dynamic>>[];
    if (directMessages != null && directMessages.isNotEmpty) {
      messages.addAll(directMessages);
    } else {
      final historyHasSystem = history != null && history.any((m) => m['role'] == 'system');
      if (systemPrompt != null) {
        if (systemPrompt is List) {
          messages.add({'role': 'system', 'content': systemPrompt});
          if (history != null) {
            for (final m in history) {
              if (m['role'] != 'system') {
                messages.add(m);
              }
            }
          }
        } else if (systemPrompt is String && systemPrompt.isNotEmpty) {
          if (historyHasSystem) {
            final mergedHistory = <Map<String, dynamic>>[];
            for (final m in history) {
              if (m['role'] == 'system') {
                mergedHistory.add({'role': 'system', 'content': '${m['content']}\n\n$systemPrompt'});
              } else {
                mergedHistory.add(m);
              }
            }
            messages.addAll(mergedHistory);
          } else {
            messages.add({'role': 'system', 'content': systemPrompt});
            if (history != null) messages.addAll(history);
          }
        }
      } else {
        if (history != null) messages.addAll(history);
      }

      if (message.isNotEmpty || imageBase64 != null) {
        final blocks = <Map<String, dynamic>>[];
        if (message.isNotEmpty) {
          blocks.add({'type': 'text', 'text': message});
        }
        if (imageBase64 != null) {
          blocks.add({
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': imageMimeType,
              'data': imageBase64,
            },
          });
        }
        if (blocks.length == 1 && blocks.first['type'] == 'text') {
          messages.add({'role': 'user', 'content': blocks.first['text']});
        } else {
          if (blocks.isEmpty || blocks.first['type'] != 'text') {
            blocks.insert(0, {'type': 'text', 'text': '请描述这张图片的内容。'});
          }
          messages.add({'role': 'user', 'content': blocks});
        }
      }
    }

    // Anthropic 协议：messages 里不允许 system 角色。把 system 消息抽到顶层
    // system 字段（保留 cache_control），否则历史摘要/系统提示会触发 400。
    final anthropicMessages = <Map<String, dynamic>>[];
    final anthropicSystemBlocks = <Map<String, dynamic>>[];
    for (final msg in messages) {
      if (msg['role'] == 'system') {
        final content = msg['content'];
        if (content is String) {
          if (content.trim().isNotEmpty) {
            anthropicSystemBlocks.add({'type': 'text', 'text': content});
          }
        } else if (content is List) {
          for (final block in content) {
            if (block is Map) {
              anthropicSystemBlocks.add(Map<String, dynamic>.from(block));
            }
          }
        }
      } else {
        anthropicMessages.add(msg);
      }
    }

    // Anthropic 协议：最后一个工具加 cache_control（缓存所有工具定义）
    List<Map<String, dynamic>>? anthropicTools;
    if (protocol == LlmProtocol.anthropic && tools != null && tools.isNotEmpty) {
      anthropicTools = List<Map<String, dynamic>>.from(tools);
      final last = Map<String, dynamic>.from(anthropicTools.last);
      if (!last.containsKey('cache_control')) {
        last['cache_control'] = {'type': 'ephemeral'};
        anthropicTools[anthropicTools.length - 1] = last;
      }
    }

    int retryCount = 0;
    const maxRetries = 10;

    while (true) {
      try {
        final ResponseBody responseData;
        if (protocol == LlmProtocol.anthropic) {
          final data = <String, dynamic>{
            'model': model,
            'max_tokens': maxTokens,
            'temperature': temperature,
            'stream': true,
          };
          if (thinkingBudgetTokens > 0) {
            data['thinking'] = {'type': 'enabled', 'budget_tokens': thinkingBudgetTokens};
          }
          if (anthropicTools != null && anthropicTools.isNotEmpty) {
            data['tools'] = anthropicTools;
            data['tool_choice'] = toolChoice ?? {'type': 'auto'};
          }
          if (anthropicSystemBlocks.isNotEmpty) {
            data['system'] = anthropicSystemBlocks;
          }
          data['messages'] = anthropicMessages;

          final response = await _dio.post<ResponseBody>(
            '/v1/messages',
            data: data,
            cancelToken: cancelToken,
            options: Options(responseType: ResponseType.stream, followRedirects: true),
          );
          responseData = response.data as ResponseBody;
          await for (final entry in _parseAnthropicSse(responseData)) {
            if (!entry.$2) break;
            yield entry.$1;
          }
        } else {
          final data = <String, dynamic>{
            'model': model,
            'messages': _toOpenAiMessages(messages, systemPrompt),
            'max_tokens': maxTokens,
            'stream': true,
            'stream_options': {'include_usage': true},
          };
          if (tools != null && tools.isNotEmpty) {
            data['tools'] = tools.map(_anthropicToolToOpenAi).toList();
            data['tool_choice'] = 'auto';
          }
          final response = await _dio.post<ResponseBody>(
            '/chat/completions',
            data: data,
            cancelToken: cancelToken,
            options: Options(responseType: ResponseType.stream, followRedirects: true),
          );
          responseData = response.data as ResponseBody;
          await for (final entry in _parseOpenAiSse(responseData)) {
            if (!entry.$2) break;
            yield entry.$1;
          }
        }
        return; // 成功完成，退出重试循环
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) return;

        final statusCode = e.response?.statusCode;
        final isRateLimited = statusCode == 429 ||
            (e.type == DioExceptionType.badResponse && statusCode == 429);
        final isServerError = statusCode != null && statusCode >= 500 && statusCode < 600;
        final isTransient = isRateLimited ||
            isServerError ||
            e.type == DioExceptionType.connectionError ||
            e.type == DioExceptionType.receiveTimeout ||
            e.type == DioExceptionType.connectionTimeout ||
            (e.type == DioExceptionType.unknown && (e.message?.contains('Connection') == true || e.message?.contains('Socket') == true));

        if (!isTransient || retryCount >= maxRetries) {
          throw _handleDioError(e);
        }

        retryCount++;
        if (isRateLimited) {
          final delaySec = (1 << retryCount).clamp(1, 60);
          yield ChatStreamResponse(
            content: '🔄 API 请求频率超限，$delaySec秒后自动重试... ($retryCount/$maxRetries)',
            isReconnecting: true,
          );
          await Future.delayed(Duration(seconds: delaySec));
        } else if (isServerError) {
          final delaySec = (retryCount * 3).clamp(1, 30);
          yield ChatStreamResponse(
            content: '🔄 服务端异常 (HTTP $statusCode)，${delaySec}秒后自动重试... ($retryCount/$maxRetries)',
            isReconnecting: true,
          );
          await Future.delayed(Duration(seconds: delaySec));
        } else {
          final errMsg = e.message ?? 'network';
          yield ChatStreamResponse(
            content: '🔄 网络波动（$errMsg），正在重连... ($retryCount/$maxRetries)',
            isReconnecting: true,
          );
          await Future.delayed(Duration(seconds: retryCount * 2));
        }
      } catch (e) {
        if (cancelToken != null && cancelToken.isCancelled) return;
        if (retryCount >= maxRetries) rethrow;
        retryCount++;
        final errMsg = e.toString();
        final shortMsg = errMsg.length > 60 ? '${errMsg.substring(0, 60)}...' : errMsg;
        yield ChatStreamResponse(
          content: '🔄 连接中断，${retryCount * 2}秒后重连... ($retryCount/$maxRetries)',
          isReconnecting: true,
        );
        await Future.delayed(Duration(seconds: retryCount * 2));
      }
    }
  }

  // ============ 文本对话 (非流式收集) ============
  Future<String> chatCollect(String message, {
    List<Map<String, String>>? history,
    dynamic systemPrompt,
    List<Map<String, dynamic>>? tools,
    String? imageBase64,
    String imageMimeType = 'image/jpeg',
    double temperature = 1.0,
    double topP = 0.95,
    int maxTokens = 16384,
    int thinkingBudgetTokens = 6000,
    Map<String, dynamic>? toolChoice,
  }) async {
    String result = '';
    await for (final chunk in chatStream(message,
      history: history,
      systemPrompt: systemPrompt,
      tools: tools,
      imageBase64: imageBase64,
      imageMimeType: imageMimeType,
      temperature: temperature,
      topP: topP,
      maxTokens: maxTokens,
      thinkingBudgetTokens: thinkingBudgetTokens,
      toolChoice: toolChoice,
    )) {
      if (chunk.hasContent && chunk.content != null) {
        result = chunk.content!;
      }
    }
    return result;
  }

  // ============ Anthropic SSE 解析 ============
  Stream<(ChatStreamResponse, bool)> _parseAnthropicSse(ResponseBody responseStream) async* {
    final buffer = StringBuffer();

    String currentThinking = '';
    String currentContent = '';
    String currentToolName = '';
    String currentToolInput = '';
    String currentSignature = '';
    String? serviceTier;
    String? stopReason;
    bool inToolBlock = false;

    await for (final text in responseStream.stream.cast<List<int>>().transform(utf8.decoder)) {
      buffer.write(text);

      final content = buffer.toString();
      final lines = content.split('\n');

      String lastLine = lines.removeLast();
      buffer.clear();
      buffer.write(lastLine);

      for (final line in lines) {
        if (!line.startsWith('data:')) continue;
        final fieldValue = line.substring(5).trim();
        if (fieldValue.isEmpty || fieldValue == '[DONE]') continue;

        try {
          final json = jsonDecode(fieldValue);
          final type = json['type'] as String?;

          if (type == 'message_start') {
            final message = json['message'] as Map?;
            serviceTier = message?['service_tier'] as String?;
            final usage = message?['usage'] as Map?;
            if (usage != null) {
              yield (
                ChatStreamResponse(
                  cacheReadInputTokens: (usage['cache_read_input_tokens'] as int?) ?? 0,
                  cacheCreationInputTokens: (usage['cache_creation_input_tokens'] as int?) ?? 0,
                  cacheFreshInputTokens: (usage['input_tokens'] as int?) ?? 0,
                  isCacheInfo: true,
                ),
                true,
              );
            }
          } else if (type == 'content_block_start') {
            final contentBlock = json['content_block'] as Map?;
            final blockType = contentBlock?['type'] as String?;
            if (blockType == 'thinking') {
              if (currentThinking.isNotEmpty) {
                currentThinking += '\n\n---\n\n';
              }
              currentSignature = '';
              final initThinking = contentBlock?['thinking'] as String?;
              if (initThinking != null && initThinking.isNotEmpty) {
                currentThinking += initThinking;
                yield (ChatStreamResponse(thinking: currentThinking), true);
              }
            } else if (blockType == 'tool_use') {
              inToolBlock = true;
              currentToolName = contentBlock?['name'] as String? ?? '';
              final toolUseId = contentBlock?['id'] as String?;
              final directInput = contentBlock?['input'];
              if (directInput is Map && directInput.isEmpty) {
                currentToolInput = '';
              } else if (directInput != null) {
                currentToolInput = directInput is String ? directInput : jsonEncode(directInput);
              } else {
                currentToolInput = '';
              }
              yield (ChatStreamResponse(
                toolName: currentToolName,
                toolUseId: toolUseId,
                toolInput: currentToolInput,
                isToolCall: true,
              ), true);
            }
          } else if (type == 'content_block_delta') {
            final delta = json['delta'] as Map?;
            if (delta == null) continue;
            final deltaType = delta['type'] as String?;
            if (deltaType == 'thinking_delta') {
              final thinkingText = delta['thinking'] as String?;
              if (thinkingText != null) {
                currentThinking += thinkingText;
                yield (ChatStreamResponse(thinking: currentThinking), true);
              }
            } else if (deltaType == 'signature_delta') {
              final sig = delta['signature'] as String?;
              if (sig != null) {
                currentSignature = sig;
                yield (ChatStreamResponse(
                  thinking: currentThinking,
                  thinkingSignature: currentSignature,
                ), true);
              }
            } else if (deltaType == 'text_delta') {
              final textText = delta['text'] as String?;
              if (textText != null) {
                currentContent += textText;
                yield (ChatStreamResponse(content: currentContent), true);
              }
            } else if (deltaType == 'input_json_delta') {
              final partialJson = delta['partial_json'] as String?;
              if (partialJson != null) {
                currentToolInput += partialJson;
                yield (ChatStreamResponse(
                  content: currentContent,
                  toolName: currentToolName,
                  toolInput: currentToolInput,
                  isToolCall: true,
                ), true);
              }
            }
          } else if (type == 'content_block_stop') {
            if (inToolBlock) {
              yield (ChatStreamResponse(
                content: currentContent,
                toolName: currentToolName,
                toolInput: currentToolInput,
                isToolCall: true,
                isToolCallFinished: true,
              ), true);
              inToolBlock = false;
            }
          } else if (type == 'message_delta') {
            final delta = json['delta'] as Map?;
            stopReason = delta?['stop_reason'] as String?;
            yield (ChatStreamResponse(
              content: currentContent,
              thinking: currentThinking,
              thinkingSignature: currentSignature,
              stopReason: stopReason,
            ), true);
          } else if (type == 'message_stop') {
            yield (ChatStreamResponse(
              isContentFinished: true,
              isThinkingFinished: true,
              thinkingSignature: currentSignature,
              serviceTier: serviceTier,
              stopReason: stopReason,
            ), false);
          }
        } catch (e) {
          debugPrint('[SSE] parse error: $e');
        }
      }
    }
  }

  // ============ OpenAI SSE 解析 ============
  Stream<(ChatStreamResponse, bool)> _parseOpenAiSse(ResponseBody responseStream) async* {
    final buffer = StringBuffer();
    String currentContent = '';
    String currentThinking = '';
    String? stopReason;

    // 工具调用按 index 累积；finish 时按顺序逐个发出（消费者一次处理一个工具块）
    final toolIds = <int, String>{};
    final toolNames = <int, String>{};
    final toolArgs = <int, StringBuffer>{};

    await for (final text in responseStream.stream.cast<List<int>>().transform(utf8.decoder)) {
      buffer.write(text);
      final content = buffer.toString();
      final lines = content.split('\n');
      String lastLine = lines.removeLast();
      buffer.clear();
      buffer.write(lastLine);

      for (final line in lines) {
        if (!line.startsWith('data:')) continue;
        final fieldValue = line.substring(5).trim();
        if (fieldValue.isEmpty) continue;
        if (fieldValue == '[DONE]') {
          // 兜底：部分网关不发 finish_reason 就直接 DONE
          for (final idx in toolArgs.keys.toList()..sort()) {
            yield (ChatStreamResponse(
              content: currentContent,
              toolName: toolNames[idx],
              toolUseId: toolIds[idx],
              toolInput: toolArgs[idx]?.toString() ?? '',
              isToolCall: true,
              isToolCallFinished: true,
            ), true);
          }
          yield (ChatStreamResponse(
            isContentFinished: true,
            isThinkingFinished: true,
            stopReason: stopReason,
          ), false);
          return;
        }

        try {
          final json = jsonDecode(fieldValue);

          // usage chunk（通常随最后一个 chunk 或空 choices 到达）
          final usage = json['usage'] as Map?;
          if (usage != null) {
            final prompt = (usage['prompt_tokens'] as int?) ?? 0;
            final cached = ((usage['prompt_tokens_details'] as Map?)?['cached_tokens'] as int?) ?? 0;
            yield (
              ChatStreamResponse(
                cacheReadInputTokens: cached,
                cacheCreationInputTokens: 0,
                cacheFreshInputTokens: prompt - cached > 0 ? prompt - cached : 0,
                isCacheInfo: true,
              ),
              true,
            );
          }

          final choices = json['choices'] as List?;
          if (choices == null || choices.isEmpty) continue;
          final choice = choices[0] as Map;
          final delta = choice['delta'] as Map?;

          if (delta != null) {
            // 推理内容（DeepSeek reasoning_content / OpenRouter reasoning）
            for (final key in ['reasoning_content', 'reasoning']) {
              final t = delta[key] as String?;
              if (t != null && t.isNotEmpty) {
                currentThinking += t;
                yield (ChatStreamResponse(thinking: currentThinking), true);
              }
            }

            final textPart = delta['content'] as String?;
            if (textPart != null && textPart.isNotEmpty) {
              currentContent += textPart;
              yield (ChatStreamResponse(content: currentContent), true);
            }

            final toolCalls = delta['tool_calls'] as List?;
            if (toolCalls != null) {
              for (final tc in toolCalls) {
                final idx = (tc['index'] as int?) ?? 0;
                final id = tc['id'] as String?;
                if (id != null && id.isNotEmpty) {
                  toolIds[idx] = id;
                } else {
                  toolIds.putIfAbsent(idx, () => 'openai_tool_$idx');
                }
                final fn = tc['function'] as Map?;
                final name = fn?['name'] as String?;
                if (name != null && name.isNotEmpty) {
                  toolNames[idx] = name;
                }
                final args = fn?['arguments'] as String?;
                if (args != null && args.isNotEmpty) {
                  (toolArgs[idx] ??= StringBuffer()).write(args);
                }
              }
            }
          }

          final finishReason = choice['finish_reason'] as String?;
          if (finishReason != null && finishReason.isNotEmpty) {
            stopReason = switch (finishReason) {
              'tool_calls' || 'function_call' => 'tool_use',
              'stop' => 'end_turn',
              'length' => 'max_tokens',
              _ => finishReason,
            };
            // 逐个按 index 顺序发出完成的工具调用
            for (final idx in toolArgs.keys.toList()..sort()) {
              yield (ChatStreamResponse(
                content: currentContent,
                thinking: currentThinking,
                toolName: toolNames[idx],
                toolUseId: toolIds[idx],
                toolInput: toolArgs[idx]?.toString() ?? '',
                isToolCall: true,
                isToolCallFinished: true,
              ), true);
            }
            yield (ChatStreamResponse(
              content: currentContent,
              thinking: currentThinking,
              stopReason: stopReason,
            ), true);
          }
        } catch (e) {
          debugPrint('[SSE-OAI] parse error: $e');
        }
      }
    }
  }

  // ============ 内部格式转换（Anthropic block → OpenAI wire format） ============

  String _systemPromptToText(dynamic systemPrompt) {
    if (systemPrompt == null) return '';
    if (systemPrompt is String) return systemPrompt;
    if (systemPrompt is List) {
      final texts = <String>[];
      for (final b in systemPrompt) {
        if (b is Map && b['text'] is String) texts.add(b['text'] as String);
      }
      return texts.join('\n\n');
    }
    return '';
  }

  /// 文本 part：网关支持显式断点时带上 cache_control，否则只是普通文本 part。
  Map<String, dynamic> _openAiTextPart(Map block) {
    final marker = block['cache_control'];
    return <String, dynamic>{
      'type': 'text',
      'text': block['text'] ?? '',
      if (_emitOpenAiCacheControl && marker != null) 'cache_control': marker,
    };
  }

  /// system 消息的 content：无断点标记时压成单个字符串，兼容性最好。
  dynamic _openAiTextContent(dynamic content) {
    if (content is! List) return content ?? '';
    final parts = <Map<String, dynamic>>[];
    for (final block in content) {
      if (block is! Map || block['type'] != 'text') continue;
      parts.add(_openAiTextPart(block));
    }
    if (parts.isEmpty) return '';
    if (parts.length == 1 && !parts.first.containsKey('cache_control')) {
      return parts.first['text'];
    }
    return parts;
  }

  List<Map<String, dynamic>> _toOpenAiMessages(List<Map<String, dynamic>> messages, dynamic systemPrompt) {
    final out = <Map<String, dynamic>>[];
    // messages 里已经有 system 消息时不再用 systemPrompt 补一份，否则会重复发送
    final hasSystemMsg = messages.any((m) => m['role'] == 'system');
    if (!hasSystemMsg) {
      final sysText = _systemPromptToText(systemPrompt);
      if (sysText.trim().isNotEmpty) {
        out.add({'role': 'system', 'content': sysText});
      }
    }
    for (final msg in messages) {
      final role = msg['role'] as String? ?? 'user';
      final content = msg['content'];
      switch (role) {
        case 'system':
          out.add({'role': 'system', 'content': _openAiTextContent(content)});
          break;
        case 'assistant':
          final textParts = <String>[];
          final toolCalls = <Map<String, dynamic>>[];
          if (content is List) {
            for (final block in content) {
              if (block is! Map) continue;
              switch (block['type']) {
                case 'text':
                  final t = block['text'] as String?;
                  if (t != null && t.isNotEmpty) textParts.add(t);
                  break;
                case 'tool_use':
                  toolCalls.add({
                    'id': block['id'] ?? '',
                    'type': 'function',
                    'function': {
                      'name': block['name'] ?? '',
                      'arguments': jsonEncode(block['input'] ?? <String, dynamic>{}),
                    },
                  });
                  break;
                // thinking blocks 在 OpenAI 协议中没有对应物，丢弃
              }
            }
          } else if (content is String && content.isNotEmpty) {
            textParts.add(content);
          }
          if (toolCalls.isEmpty) {
            out.add({'role': 'assistant', 'content': textParts.join('\n')});
          } else {
            out.add({'role': 'assistant', 'content': null, 'tool_calls': toolCalls});
          }
          break;
        case 'user':
          if (content is List) {
            final parts = <Map<String, dynamic>>[];
            final toolMsgs = <Map<String, dynamic>>[];
            for (final block in content) {
              if (block is! Map) continue;
              switch (block['type']) {
                case 'text':
                  parts.add(_openAiTextPart(block));
                  break;
                case 'image':
                  final source = block['source'];
                  if (source is Map && source['type'] == 'base64') {
                    parts.add({
                      'type': 'image_url',
                      'image_url': {'url': 'data:${source['media_type']};base64,${source['data']}'},
                    });
                  } else if (source is Map && source['type'] == 'url') {
                    parts.add({
                      'type': 'image_url',
                      'image_url': {'url': source['url'] ?? ''},
                    });
                  }
                  break;
                case 'tool_result':
                  toolMsgs.add({
                    'role': 'tool',
                    'tool_call_id': block['tool_use_id'] ?? '',
                    'content': _toolResultToString(block['content']),
                  });
                  break;
              }
            }
            out.addAll(toolMsgs);
            if (parts.isNotEmpty) {
              if (parts.length == 1 &&
                  parts[0]['type'] == 'text' &&
                  !parts[0].containsKey('cache_control')) {
                out.add({'role': 'user', 'content': parts[0]['text']});
              } else {
                out.add({'role': 'user', 'content': parts});
              }
            }
          } else {
            out.add({'role': 'user', 'content': content ?? ''});
          }
          break;
        case 'tool':
          out.add(msg); // 已是 OpenAI 形态，透传
          break;
      }
    }
    return out;
  }

  String _toolResultToString(dynamic content) {
    if (content is String) return content;
    if (content is List) {
      final out = StringBuffer();
      for (final b in content) {
        if (b is Map) {
          if (b['type'] == 'text') {
            out.write(b['text'] ?? '');
          } else if (b['type'] == 'image') {
            out.write('[image]');
          }
        }
      }
      return out.toString();
    }
    return '';
  }

  Map<String, dynamic> _anthropicToolToOpenAi(Map<String, dynamic> tool) {
    return {
      'type': 'function',
      'function': {
        'name': tool['name'] ?? '',
        'description': tool['description'],
        'parameters': tool['input_schema'] ?? {'type': 'object'},
      },
    };
  }

  // ============ 错误处理 ============
  LlmApiException _handleDioError(DioException e) {
    final status = e.response?.statusCode;
    final data = e.response?.data;
    String message = e.message ?? 'Request failed';

    // Anthropic: {"error": {"type", "message"}} / OpenAI: {"error": {"message"}}
    if (data is Map) {
      final err = data['error'];
      if (err is Map) {
        message = err['message'] as String? ?? message;
      } else if (err is String) {
        message = err;
      } else if (data['message'] is String) {
        message = data['message'] as String;
      }
    }
    return LlmApiException(message, statusCode: status);
  }
}
