// ignore_for_file: avoid_dynamic_calls

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:glob/glob.dart';
import 'package:glob/list_local_fs.dart';
import 'package:mime/mime.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../shared/providers.dart';
import '../../../core/api/llm_client.dart';
import '../../../core/engine/conversation_session.dart';
import '../../../core/engine/tool_cancel_registry.dart';
import '../../../core/mcp/mcp_registry.dart';
import '../../../core/mcp/mcp_client.dart' show McpException;
import '../../../shared/state/file_change_notifier.dart';
import '../../../core/browser_min/render_service.dart';
import '../../../core/saf/saf_client.dart';
import '../../../core/python/python_runtime.dart';
import '../../../core/python/workspace_mirror.dart';
import '../../../core/tools/tool_registry.dart';
import '../../../core/tools/tool_activation_store.dart';
import '../../../core/tools/command_guard.dart';
import '../../../core/api/weather_client.dart' show WeatherClient, WeatherException;
import '../../../core/api/amap_client.dart' show AmapClient, AmapException, GeoPoint, StaticMapMarker, StaticMapLabel, StaticMapPath, GrasproadPoint, TrafficInfo;
import '../../map/data/map_action.dart' show mapActionBus, mapActionPending, addToHistory, ShowPoisAction, ShowRouteAction, ShowLocationAction, ShowTrafficEventsAction, TrafficEventItem, ShowTrafficRoadsAction, TrafficRoadItem, ShowGrasproadAction, ShowFutureRouteAction, FutureRoutePathItem;
import '../../../core/api/worldtime_client.dart' show WorldTimeClient, WorldTimeException;
import '../../../core/phone/phone_client.dart';
import '../../../core/phone/location_client.dart';
import '../../../core/phone/sms_client.dart';
import '../../../core/phone/notification_listener_client.dart';
import '../../../core/phone/screen_capture_client.dart';

import '../../../core/ocr/ocr_bridge.dart';
import '../../../core/map/map_agent.dart';
import '../../../core/ooxml/ooxml_service.dart';
import '../../../core/hooks/hook_pipeline.dart';
import '../../../core/logging/tool_call_logger.dart';
import '../../../core/storage/database_helper.dart';
import '../../settings/data/settings_repository.dart';
import '../../memory/data/memory_cache.dart';
import '../../memory/data/memory_md.dart';
import '../../../shared/utils/temp_file_manager.dart';
import '../../../shared/document_generator/docx_writer.dart';
import '../../../shared/document_generator/xlsx_writer.dart';
import '../../../shared/document_generator/pptx_writer.dart';
import '../../../shared/document_generator/pdf_writer.dart';
import '../domain/tool.dart';
import '../../../core/tools/trend_tools.dart';
import 'content/content_extractor.dart';
import '../domain/extracted_content.dart';
import '../../../shared/utils/content_budget.dart';
import '../../../shared/utils/text_cleaner.dart';
import '../../../features/memory/data/self_improving_store.dart';
import '../../../features/tasks/data/task_service.dart';
import '../../../features/tasks/domain/task.dart';

class _WorkspaceInfo {

  const _WorkspaceInfo({required this.path, this.useSaf = false, this.safUri});
  final String path;
  final bool useSaf;
  final String? safUri;

  bool get isConfigured => useSaf && safUri != null && safUri!.isNotEmpty;
}

/// 一个持久 Python 会话的本地镜像状态。
class _PySessionState {
  const _PySessionState({required this.workdir, required this.mirror});

  final Directory workdir;
  final WorkspaceMirror mirror;
}

class ToolExecutor {

  ToolExecutor({
    SettingsRepository? settingsRepo,
    SafClient? safClient,
    HookPipeline? hookPipeline,
    ToolCallLogger? toolLogger,
    DatabaseHelper? db,
    Ref? ref,
  })  : _settingsRepo = settingsRepo ?? SettingsRepository(),
        _safClient = safClient ?? SafClient(),
        _hookPipeline = hookPipeline ?? HookPipeline.instance,
        _toolLogger = toolLogger ?? (db != null ? ToolCallLogger(db) : null),
        _ref = ref;
  final SettingsRepository _settingsRepo;
  final SafClient _safClient;
  final HookPipeline _hookPipeline;
  final ToolCallLogger? _toolLogger;
  final Ref? _ref;
  LlmClient? _auxLlmClient;

  /// 构建 [_auxLlmClient] 时的连接配置快照；切换 API 预设后据此重建。
  String? _auxLlmConfigKey;
  AmapClient? _amapClient;

  /// 持久 Python 会话 → 工作目录与镜像状态（用于 exec/status/close 时回写）。
  ///
  /// 每次工具调用都会新建 ToolExecutor，因此这里必须是静态的；否则
  /// python_session 跨调用拿不到镜像状态，exec 后无法回写工作区。
  static final Map<String, _PySessionState> _pySessions = <String, _PySessionState>{};

  /// 地图截图回调：MapPage 注册，ToolExecutor 等待结果。返回截图路径。
  static String? Function(String?)? onScreenshotComplete;

  /// Per-round result cache (toolName + argsHash → result).
  /// Cleared at the start of each new user message.
  static final Map<String, ToolResult> _resultCache = {};

  /// Clear the shared result cache. Call before starting a new stream.
  static void clearResultCache() => _resultCache.clear();

  static const _allowedUrlSchemas = ['http', 'https'];

  /// Release all static callbacks and resources. Call when recreating the executor
  /// (e.g., API key / settings change) to prevent stale callback leakage (X8).
  void dispose() {
    _auxLlmClient = null;
    _auxLlmConfigKey = null;
    TempFileManager().dispose();
  }

  /// 可用工具（从 ToolRegistry 获取，不再重复维护）
  static List<Tool> get availableTools => ToolRegistry.instance.toToolModels();

  Future<ToolResult> _executeMcpTool(String toolName, Map<String, dynamic> params) async {
    try {
      final result = await McpRegistry.instance.callTool(toolName, params);
      return ToolResult(
        toolName: toolName,
        success: true,
        output: result.text,
      );
    } on McpException catch (e) {
      return ToolResult(toolName: toolName, success: false, output: '', error: e.message);
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: toolName, success: false, output: '', error: 'MCP call failed: $e / MCP 调用失败: $e');
    }
  }

  Future<_WorkspaceInfo> _getWorkspace() async {
    if (!SafClient.isSupported) {
      return const _WorkspaceInfo(path: '');
    }

    final safUri = await _settingsRepo.getSafUri();
    if (safUri.isEmpty) {
      return const _WorkspaceInfo(path: '');
    }

    return _WorkspaceInfo(path: '', useSaf: true, safUri: safUri);
  }

  bool _isOoxmlPath(String path) {
    final lower = path.toLowerCase();
    return lower.endsWith('.docx') || lower.endsWith('.xlsx') || lower.endsWith('.pptx');
  }

  String _toRelativePath(String path) {
    String rel = path.trim();
    // Strip leading slashes and "./" prefixes
    while (rel.startsWith('/')) {
      rel = rel.substring(1);
    }
    while (rel.startsWith('./')) {
      rel = rel.substring(2);
    }
    // Normalize "." and ".." segments
    final segments = rel.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty && s != '.').toList();
    final resolved = <String>[];
    for (final seg in segments) {
      if (seg == '..') {
        if (resolved.isNotEmpty) resolved.removeLast();
      } else {
        resolved.add(seg);
      }
    }
    if (resolved.isEmpty) return '';
    return resolved.join('/');
  }

  /// 如果路径被标准化了，在消息中注明
  String _pathNote(String original, String normalized) {
    final trimmed = original.trim();
    if (trimmed != normalized) {
      return '$normalized (Original path / 原始路径: $trimmed)';
    }
    return normalized;
  }

  /// Deterministic JSON encoding for cache keys (key-order-independent).
  static String _sortedJson(Map<String, dynamic> map) {
    final sortedKeys = map.keys.toList()..sort();
    final buf = StringBuffer();
    buf.write('{');
    for (var i = 0; i < sortedKeys.length; i++) {
      if (i > 0) buf.write(',');
      buf.write('"${sortedKeys[i]}":');
      final v = map[sortedKeys[i]];
      if (v is String) {
        buf.write('"$v"');
      } else if (v == null) {
        buf.write('null');
      } else {
        buf.write('$v');
      }
    }
    buf.write('}');
    return buf.toString();
  }

  /// Tools that modify state and should invalidate the cache.
  static bool _isMutatingTool(String name) {
    switch (name) {
      case 'writeFile':
      case 'updateFile':
      case 'deleteFile':
      case 'moveFile':
      case 'mkdir':
      case 'appendFile':
      case 'generateDocx':
      case 'generateXlsx':
      case 'generatePptx':
      case 'generatePdf':
      case 'document_patch':
      case 'python_run':
      case 'python_session':
      case 'task_set':
      case 'task_delete':
      case 'calendar_create':
      case 'calendar_delete':
      case 'contacts_create':
      case 'contacts_delete':
      case 'sms_send':
      case 'sms_delete':
      case 'phone_call':
      case 'memory_change':
      case 'memory_delete':
        return true;
      default:
        return false;
    }
  }

  /// 只读工具 — 无需 SAF 授权即可使用（尝试 SAF，不行就走本地）
  static const _readFileTools = {'readFile', 'listFiles', 'glob', 'grep'};

  /// 写入/删除/生成工具 — 必须在 SAF 授权目录内操作
  static const _writeFileTools = {
    'writeFile', 'updateFile', 'deleteFile', 'appendFile', 'mkdir', 'moveFile',
    'generateDocx', 'generateXlsx', 'generatePptx', 'generatePdf',
    'document_patch',
  };

  String _missingParamError(String toolName, [String? detail]) {
    return 'Missing required parameter for $toolName'
        '${detail == null ? '' : ' ($detail)'}. '
        'Check the tool input_schema for required fields.';
  }

  /// 截断过长的工具输出，防止撑爆上下文
  String _truncateOutput(String output, {int maxChars = 8000}) {
    if (output.length <= maxChars) return output;
    // 在行边界截断
    final cutoff = output.lastIndexOf('\n', maxChars);
    final splitAt = cutoff > maxChars ~/ 2 ? cutoff : maxChars;
    final truncated = output.substring(0, splitAt);
    final remaining = output.length - splitAt;
    return '$truncated\n\n（...输出已截断，剩余约 $remaining 字符。如需完整内容，请用更精确的查询或分页读取。）';
  }

  /// 拦截：只允许在 SAF 授权目录内进行写入/删除操作
  ToolResult? _guardWorkspace(String toolName, Map<String, dynamic> params, _WorkspaceInfo workspace) {
    if (!_writeFileTools.contains(toolName)) return null;

    if (!workspace.isConfigured) {
      return ToolResult(
        toolName: toolName, success: false, output: '',
        error: '拦截：未授权存储目录。写入/删除操作需要在设置中授权 SAF 目录。',
      );
    }

    final path = (params['path'] as String?) ??
        (params['source'] as String?) ??
        (params['filePath'] as String?) ??
        (params['dirPath'] as String?) ??
        '';
    if (path.isEmpty) return null; // 后面会报 missing param

    // 拒绝绝对路径
    if (RegExp(r'^[a-zA-Z]:[/\\]').hasMatch(path) || path.startsWith('/')) {
      return ToolResult(
        toolName: toolName, success: false, output: '',
        error: '拦截：拒绝绝对路径 "$path"。只能操作已授权 SAF 目录内的相对路径。',
      );
    }

    // 拒绝试图越权的 ../
    final normalized = _toRelativePath(path);
    final depth = '../'.allMatches(path).length;
    if (depth > 0 && normalized.isEmpty) {
      return ToolResult(
        toolName: toolName, success: false, output: '',
        error: '拦截：路径 "$path" 试图越权访问授权目录之外的位置。操作被拒绝。',
      );
    }

    return null;
  }

  /// 核心工具分发逻辑（不包含 hook、风险评估、日志）。
  Future<ToolResult> _executeCore(String toolName, Map<String, dynamic> params, {PauseToken? pauseToken, String? conversationId}) async {
    final pause = pauseToken;
    try {
      final workspace = await _getWorkspace();

      // 拦截：只在 SAF 授权目录内允许写入/删除
      final guardResult = _guardWorkspace(toolName, params, workspace);
      if (guardResult != null) return guardResult;

      switch (toolName) {
        case 'readFile':
          final path = params['path'] as String?;
          if (path == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return workspace.isConfigured
              ? await _safReadFile(workspace.safUri!, path)
              : await _localReadFile(path);
        case 'document_inspect':
          final path = params['path'] as String?;
          if (path == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return await _documentInspect(workspace, path);
        case 'document_read':
          final path = params['path'] as String?;
          if (path == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return await _documentRead(workspace, path, params['target'] as String?);
        case 'document_patch':
          final path = params['path'] as String?;
          final operations = params['operations'] as List?;
          if (path == null || operations == null || operations.isEmpty) {
            return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          }
          return await _documentPatch(workspace, path, operations);
        case 'ocr_image':
          final path = params['path'] as String?;
          if (path == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return await _ocrImage(workspace, path);
        case 'python_run':
          return await _runPython(params, workspace);
        case 'python_session':
          return await _pythonSession(params, workspace);
        case 'generateDocx':
          final content = params['content'] as String?;
          if (content == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          final path = (params['outputPath'] as String?) ?? 'output.docx';
          return await _safGenerateDocx(workspace.safUri!, path, content, overwrite: params['overwrite'] == true);
        case 'generateXlsx':
          final sheets = params['sheets'] as List?;
          if (sheets == null || sheets.isEmpty) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          final path = (params['outputPath'] as String?) ?? 'output.xlsx';
          final data = jsonEncode(sheets);
          return await _safGenerateXlsx(workspace.safUri!, path, data, overwrite: params['overwrite'] == true);
        case 'generatePptx':
          final slides = params['slides'] as List?;
          if (slides == null || slides.isEmpty) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          final path = (params['outputPath'] as String?) ?? 'output.pptx';
          final content = slides.map((s) => s.toString()).join('\n---\n');
          return await _safGeneratePptx(workspace.safUri!, path, content, overwrite: params['overwrite'] == true);
        case 'generatePdf':
          final content = params['content'] as String?;
          if (content == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          final path = (params['outputPath'] as String?) ?? 'output.pdf';
          return await _safGeneratePdf(workspace.safUri!, path, content, overwrite: params['overwrite'] == true);
        case 'writeFile':
          final path = params['path'] as String?;
          final content = params['content'] as String?;
          if (path == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          if (content == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return await _safWriteFile(workspace.safUri!, path, content);
        case 'updateFile':
          final path = params['path'] as String?;
          final oldStr = params['old_str'] as String?;
          final newStr = params['new_str'] as String?;
          if (path == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          if (oldStr == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          if (newStr == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return await _safUpdateFile(workspace.safUri!, path, oldStr, newStr);
        case 'deleteFile':
          final path = params['path'] as String?;
          if (path == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return await _safDeleteFile(workspace.safUri!, path);
        case 'listFiles':
          final path = params['path'] as String?;
          return workspace.isConfigured
              ? await _safListFiles(workspace.safUri!, path)
              : await _localListFiles(path);
        case 'fetchUrl':
          final url = params['url'] as String?;
          if (url == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return await _fetchUrl(url);
        case 'city_policy_lookup':
          return await _doCityPolicyLookup(toolName, params);
        case 'ask':
          final question = params['question'] as String?;
          final options = params['options'] as String?;
          if (question == null || question.trim().isEmpty) {
            return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          }
          final optionsList = (options ?? '是,否')
              .split(',')
              .map((s) => s.trim())
              .where((s) => s.isNotEmpty)
              .toList();
          final multiSelect = params['multiSelect'] == true;
          return ToolResult(
            toolName: toolName,
            success: true,
            output: '已向用户提问：$question\n选项：${optionsList.join('、')}',
            interactive: InteractivePrompt(
              question: question,
              options: optionsList,
              multiSelect: multiSelect,
            ),
          );
        case 'grep':
          final grepPattern = params['pattern'] as String?;
          if (grepPattern == null || grepPattern.isEmpty) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          final grepPath = params['path'] as String?;
          final grepInclude = params['include'] as String?;
          return await _doGrep(grepPattern, grepPath, grepInclude, workspace);
        case 'glob':
          final globPattern = params['pattern'] as String?;
          if (globPattern == null || globPattern.isEmpty) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          final globPath = params['path'] as String?;
          return await _doGlob(globPattern, globPath, workspace);
        case 'moveFile':
          final source = params['source'] as String?;
          final destination = params['destination'] as String?;
          if (source == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          if (destination == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return await _safMoveFile(workspace.safUri!, source, destination);
        case 'mkdir':
          final dirPath = params['path'] as String?;
          if (dirPath == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return await _safMkdir(workspace.safUri!, dirPath);
        case 'appendFile':
          final appendPath = params['path'] as String?;
          final appendContent = params['content'] as String?;
          if (appendPath == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          if (appendContent == null) return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
          return await _safAppendFile(workspace.safUri!, appendPath, appendContent);
        case 'getWeather':
          return await _getWeather(params);

        // ── 高德地图能力 ──
        case 'geocode':
          return await _amapGeocode(params);
        case 'regeocode':
          return await _amapRegeocode(params);
        case 'search_places':
          return await _amapSearchPlaces(params);
        case 'search_nearby':
          return await _amapSearchNearby(params);
        case 'plan_driving_route':
          return await _amapDrivingRoute(params);
        case 'plan_transit_route':
          return await _amapTransitRoute(params);
        case 'plan_walking_route':
          return await _amapWalkingRoute(params);
        case 'plan_cycling_route':
          return await _amapCyclingRoute(params);
        case 'plan_electrobike_route':
          return await _amapElectrobikeRoute(params);
        case 'get_bus_arrival':
          return await _amapBusArrival(params);
        case 'get_traffic_status':
          return await _amapTrafficStatus(params);
        case 'get_district_info':
          return await _amapDistrictInfo(params);
        case 'get_traffic_events':
          return await _amapTrafficEvents(params);
        case 'grasproad':
          return await _amapGrasproad(params);
        case 'future_route':
          return await _amapFutureRoute(params);
        case 'map_agent':
          return await _runMapAgent(params, pause);
        case 'static_map':
          return await _staticMap(params);
        case 'distance_calc':
          return await _distanceCalc(params);
        case 'map_screenshot':
          return await _mapScreenshotTool(params);
        case 'coordinate_converter':
          return await _coordinateConverter(params);
        case 'poi_detail':
          return await _amapPoiDetail(params);
        case 'bus_stop_by_id':
          return await _amapBusStopById(params);
        case 'search_bus_stop':
          return await _amapSearchBusStop(params);
        case 'bus_line_by_id':
          return await _amapBusLineById(params);
        case 'search_bus_line':
          return await _amapSearchBusLine(params);

        // ── 手机原生能力 ──
        case 'getCurrentTime':
          return await _getCurrentTime(params);
        case 'contacts_search':
          return await _contactsSearch(params);
        case 'contacts_list':
          return await _contactsSearch({'query': ''});
        case 'contacts_get':
          return await _contactsGet(params);
        case 'contacts_create':
          return await _contactsCreate(params);
        case 'contacts_delete':
          return await _contactsDelete(params);
        case 'calendar_query':
          return await _calendarQuery(params);
        case 'calendar_create':
          return await _calendarCreate(params);
        case 'calendar_delete':
          return await _calendarDelete(params);
        case 'phone_call':
          return await _phoneCall(params);
        case 'phone_call_log':
          return await _phoneCallLog(params);
        case 'location_get':
          return await _locationGet(params);
        case 'sms_read':
          return await _smsRead(params);
        case 'sms_send':
          return await _smsSend(params);
        case 'sms_delete':
          return await _smsDelete(params);
        case 'clipboard_write':
          return await _clipboardWrite(params);
        case 'vibrate':
          return await _vibrate(params);
        case 'task_set':
          return await _taskSet(params, conversationId: conversationId);
        case 'task_list':
          return await _taskList(params);
        case 'task_delete':
          return await _taskDelete(params);
        case 'task_update':
          return await _taskUpdate(params);
        case 'task_history':
          return await _taskHistory(params);
        case 'notification_read':
          return await _notificationRead(params);
        case 'notification_post':
          return await _notificationPost(params);
        case 'screen_capture':
          return await _screenCapture(params);

        // ── 热点趋势工具 ──
        case 'trend_query':
          return await TrendTools.execute(toolName, params);

        // ── 记忆管理工具 ──
        case 'memory_list':
          return await _memoryList(params);
        case 'memory_search':
          return await _memorySearch(params);
        case 'memory_delete':
          return await _memoryDelete(params);
        case 'memory_change':
          return await _memoryAdd(params);

        default:
          // 路由到 MCP 服务器
          if (toolName.startsWith('mcp__') || McpRegistry.instance.mcpToolNames.contains(toolName)) {
            return await _executeMcpTool(toolName, params);
          }
          return ToolResult(toolName: toolName, success: false, output: '', error: 'Unknown tool: $toolName');
      }
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: toolName, success: false, output: '', error: e.toString());
    }
  }

  /// 工具存在、但所属组当前未激活时给出可纠正的错误。
  /// 返回 null 表示可以继续执行（未知工具也放行，交给 unknown 分支报错）。
  Future<ToolResult?> _checkNotActive(String toolName, String conversationId) async {
    final groupLabel = ToolActivationStore.instance.groupLabelOf(toolName);
    if (groupLabel == null) return null; // 注册表里没有 → 让 unknown 分支处理

    final active = await ToolActivationStore.instance.isToolActive(conversationId, toolName);
    if (active) return null;

    final state = ToolActivationStore.instance.stateOf(conversationId);
    final message = 'tool_not_active: 工具 $toolName 属于「$groupLabel」组，当前未激活。'
        '请先调用 activate_tools(["$groupLabel"])，然后重新调用 $toolName。'
        '${state.describe()}';
    print('[ToolExecutor] not active: $toolName group=$groupLabel');
    return ToolResult(
      toolName: toolName,
      success: false,
      output: message,
      error: message,
    );
  }

  /// 带缓存 + 日志 + 危险操作拦截的工具执行（Hook 已提升到 Agent 循环层）。
  Future<ToolResult> execute(
    String toolName,
    Map<String, dynamic> params, {
    String? conversationId,
    String? messageId,
    PauseToken? pauseToken,
  }) async {
    // 0. 危险命令 / 危险路径拦截（前置，不进入执行与缓存）
    final verdict = CommandGuard.evaluate(toolName, params);
    if (verdict.blocked) {
      final blocked = CommandGuard.deniedResult(toolName, verdict);
      print('[ToolExecutor] blocked $toolName: ${verdict.rule}');
      if (_toolLogger != null && conversationId != null) {
        final cid = await _toolLogger.logCallStart(
          conversationId: conversationId,
          toolName: toolName,
          inputSummary: params.toString(),
          messageId: messageId,
          riskScore: 1,
        );
        await _toolLogger.logCallEnd(cid,
            success: false, outputSummary: blocked.error ?? '已拦截');
      }
      return blocked;
    }

    // 0.5 工具组可见性闸门：工具存在但所属组未激活 → 返回可纠正的错误，
    //     而不是让它落到 unknown tool（模型会以为自己没有这个能力）。
    if (conversationId != null) {
      final notActive = await _checkNotActive(toolName, conversationId);
      if (notActive != null) return notActive;
    }

    // 日志开始
    String? callId;
    if (_toolLogger != null && conversationId != null) {
      callId = await _toolLogger.logCallStart(
        conversationId: conversationId,
        toolName: toolName,
        inputSummary: params.toString(),
        messageId: messageId,
        riskScore: 0,
      );
    }

    final stopwatch = Stopwatch()..start();

    // 执行（优先命中缓存）
    final cacheKey = '$toolName:${_sortedJson(params)}';
    ToolResult result;
    if (_resultCache.containsKey(cacheKey)) {
      result = _resultCache[cacheKey]!;
    } else {
      result = await _executeCore(toolName, params, pauseToken: pauseToken, conversationId: conversationId);
      if (result.success && !_isMutatingTool(toolName)) {
        _resultCache[cacheKey] = result;
      }
      if (_isMutatingTool(toolName)) {
        _resultCache.clear();
      }
    }

    stopwatch.stop();
    // 未显式给出终态时，从输出文本机械推断（Exit: N / ❌ / Permission …）
    result = result.copyWith(
      durationMs: result.durationMs ?? stopwatch.elapsedMilliseconds,
      status: result.status ??
          ToolResult.classify(
            toolName: toolName,
            content: result.success ? result.output : (result.error ?? ''),
            success: result.success,
          ).status,
    );

    // 5. 日志结束
    if (_toolLogger != null && callId != null) {
      await _toolLogger.logCallEnd(callId,
        success: result.success,
        outputSummary: result.success ? result.output : (result.error ?? ''),
      );
    }

    return result;
  }

  Future<ToolResult> executeWithTimeout(
    String toolName,
    Map<String, dynamic> params, {
    Duration timeout = const Duration(seconds: 30),
    CancelToken? cancelToken,
  }) async {
    return await Future.any([
      execute(toolName, params),
      Future.delayed(timeout, () => ToolResult(
        toolName: toolName,
        success: false,
        output: '',
        error: '工具执行超时（${timeout.inSeconds}秒）',
      )),
      if (cancelToken != null) cancelToken.cancelledResult(toolName, () => ToolResult(
        toolName: toolName,
        success: false,
        output: '',
        error: '工具执行已取消',
      )),
    ]);
  }

  // ─── 本地文件读取（SAF 未授权时的 fallback） ──────────

  Future<ToolResult> _localReadFile(String path) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = File('${dir.path}/$path');
      if (!await file.exists()) {
        return ToolResult(
          toolName: 'readFile',
          success: false,
          output: '',
          error: '文件不存在: $path（工作目录未授权，读取范围限于应用内部存储）',
        );
      }
      if (_isOoxmlPath(path)) {
        return ToolResult(
          toolName: 'readFile',
          success: true,
          output: '这是 Office 文档，请用 document_inspect / document_read / document_patch，'
              '不要用 readFile 直接读二进制。',
        );
      }
      final content = await file.readAsString();
      return ToolResult(toolName: 'readFile', success: true, output: _truncateOutput(content));
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(
        toolName: 'readFile',
        success: false,
        output: '',
        error: '读取失败: $e',
      );
    }
  }

  Future<ToolResult> _localListFiles(String? dirPath) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final targetDir = Directory(dirPath != null ? '${dir.path}/$dirPath' : dir.path);
      if (!await targetDir.exists()) {
        return ToolResult(
          toolName: 'listFiles',
          success: false,
          output: '',
          error: '目录不存在: ${dirPath ?? "/"}（工作目录未授权，读取范围限于应用内部存储）',
        );
      }
      final entries = await targetDir.list().toList();
      final buf = StringBuffer();
      for (final e in entries) {
        final name = e.path.split('/').last;
        buf.writeln(e is Directory ? '[DIR]  $name/' : '[FILE] $name');
      }
      return ToolResult(toolName: 'listFiles', success: true,
          output: buf.isEmpty ? '目录为空' : _truncateOutput(buf.toString()));
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(
        toolName: 'listFiles',
        success: false,
        output: '',
        error: '列出目录失败: $e',
      );
    }
  }

  Future<ToolResult> _doGlob(String pattern, String? searchPath, _WorkspaceInfo workspace) async {
    var effective = pattern.trim();
    final searchRoot = (searchPath == null || searchPath.trim().isEmpty)
        ? ''
        : _toRelativePath(searchPath.trim());
    // 用户常把搜索目录又写进 pattern（path=skills + pattern=skills/**/*），这里去掉重复前缀
    if (searchRoot.isNotEmpty) {
      if (effective == searchRoot) {
        effective = '**/*';
      } else if (effective.startsWith('$searchRoot/')) {
        effective = effective.substring(searchRoot.length + 1);
      }
    }
    final glob = Glob(effective);
    final matchBasename = !effective.contains('/');

    if (workspace.isConfigured) {
      // SAF 模式：listFiles 只列一层且返回的是裸名字，必须自己递归，
      // 否则 `**/*` 这类模式永远匹配不到（真机上 skills/**/* 返回"无匹配文件"）
      final matched = <String>[];
      final queue = <String>[searchRoot];
      var visited = 0;
      try {
        while (queue.isNotEmpty && matched.length < 400 && visited < 4000) {
          final dir = queue.removeAt(0);
          visited++;
          final entries =
              await _safClient.listFiles(workspace.safUri!, dir.isEmpty ? null : dir);
          for (final e in entries) {
            final rel = dir.isEmpty ? e.name : '$dir/${e.name}';
            if (e.isDirectory) {
              if (rel.split('/').length < 6) queue.add(rel);
            } else if (glob.matches(rel) || (matchBasename && glob.matches(e.name))) {
              matched.add(rel);
            }
          }
        }
      } catch (e) {
        return ToolResult(toolName: 'glob', success: false, output: '', error: 'glob 失败: $e');
      }
      matched.sort();
      return ToolResult(toolName: 'glob', success: true,
          output: matched.isEmpty ? '无匹配文件' : _truncateOutput(matched.join('\n')));
    }
    try {
      final dir = await getApplicationDocumentsDirectory();
      final root = searchPath != null ? '${dir.path}/$searchPath' : dir.path;
      if (!Directory(root).existsSync()) {
        return ToolResult(toolName: 'glob', success: false, output: '', error: '目录不存在: ${searchPath ?? "/"}');
      }
      final matched = glob.listSync(root: root)
          .whereType<File>()
          .map((f) => f.path)
          .toList();
      matched.sort();
      return ToolResult(toolName: 'glob', success: true,
          output: matched.isEmpty ? '无匹配文件' : _truncateOutput(matched.join('\n')));
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'glob', success: false, output: '', error: 'glob 失败: $e');
    }
  }

  /// 在临时沙箱里跑一段 Python：输入文件搬进去、产物搬回工作区。
  /// Python 侧看不到 SAF，权限边界在这里收口。
  Future<ToolResult> _runPython(Map<String, dynamic> params, _WorkspaceInfo workspace) async {
    final code = params['code'] as String?;
    if (code == null || code.trim().isEmpty) {
      return ToolResult(
        toolName: 'python_run', success: false, output: '',
        error: _missingParamError('python_run', 'need code'),
      );
    }
    final timeoutMs = ((params['timeoutMs'] as num?)?.toInt() ?? 60000).clamp(1000, 300000);
    var outputDir = ((params['outputDir'] as String?) ?? '').trim();
    outputDir = outputDir.replaceAll('\\', '/');
    while (outputDir.startsWith('/')) {
      outputDir = outputDir.substring(1);
    }
    while (outputDir.endsWith('/')) {
      outputDir = outputDir.substring(0, outputDir.length - 1);
    }
    final inputFiles = (params['files'] as List?)
            ?.map((e) => e.toString().trim())
            .where((e) => e.isNotEmpty)
            .toList() ??
        const <String>[];

    final startedAt = DateTime.now();
    final tmpRoot = await getTemporaryDirectory();
    final sandbox = Directory('${tmpRoot.path}/py_runs/${DateTime.now().millisecondsSinceEpoch}');
    await sandbox.create(recursive: true);
    final mirror = workspace.isConfigured
        ? WorkspaceMirror(safUri: workspace.safUri!, safClient: _safClient)
        : null;
    final mirrorNotes = <String>[];

    try {
      // 1. 工作区镜像进沙箱（manifest 增量比对）
      if (mirror != null) {
        final stats = await mirror.syncIn(sandbox);
        final desc = stats.describe();
        if (desc.isNotEmpty) mirrorNotes.add('同步工作区：$desc');
        mirrorNotes.addAll(stats.notes);
      }

      // 2. files 仅作额外补充：已镜像的文件直接跳过
      if (mirror != null) {
        for (final rel in inputFiles) {
          final norm = _toRelativePath(rel);
          if (norm.contains('..')) {
            return ToolResult(
              toolName: 'python_run', success: false, output: '',
              error: 'files 里不允许出现 .. 路径: $rel',
            );
          }
          final target = File('${sandbox.path}/$norm');
          if (target.existsSync()) continue;
          try {
            final bytes = await _safClient.readFileBytes(workspace.safUri!, norm);
            if (bytes == null) {
              return ToolResult(
                toolName: 'python_run', success: false, output: '',
                error: '读取输入文件失败: $rel（文件不存在或为空）',
              );
            }
            await target.parent.create(recursive: true);
            await target.writeAsBytes(bytes);
          } catch (e) {
            return ToolResult(
              toolName: 'python_run', success: false, output: '',
              error: '读取输入文件失败: $rel — $e',
            );
          }
        }
      }

      // 3. 跑
      PythonRunResult run;
      try {
        run = await PythonRuntime.run(
          code: code,
          workdir: sandbox.path,
          timeoutMs: timeoutMs,
        ).timeout(
          Duration(milliseconds: timeoutMs + 8000),
          onTimeout: () => const PythonRunResult(
            stdout: '', stderr: '运行器无响应（可能卡在阻塞调用）', exitCode: 124, timedOut: true,
          ),
        );
      } on MissingPluginException {
        return ToolResult(
          toolName: 'python_run', success: false, output: '',
          error: '当前构建没有内嵌 Python 运行时（Chaquopy 通道缺失）',
        );
      } on PlatformException catch (e) {
        return ToolResult(
          toolName: 'python_run', success: false, output: '',
          error: 'Python 解释器启动失败: ${e.message}',
        );
      }

      final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;

      // 4. 新增/修改的文件增量回写工作区（删除不回写）
      final produced = <String>[];
      final artifactEntries = <Map<String, dynamic>>[];
      if (mirror != null) {
        final stats = await mirror.syncOut(sandbox, outputDir: outputDir);
        produced.addAll(stats.uploadedPaths);
        final desc = stats.describe();
        if (desc.isNotEmpty) mirrorNotes.add('回写工作区：$desc');
        mirrorNotes.addAll(stats.notes);

        // 在应用缓存留一份小文件，供执行卡片预览（图片/CSV/文本）
        if (stats.uploadedSources.isNotEmpty) {
          await _cleanupPyArtifacts(tmpRoot);
          final artifactRoot = Directory(
              '${tmpRoot.path}/py_artifacts/${DateTime.now().millisecondsSinceEpoch}');
          await artifactRoot.create(recursive: true);
          for (var i = 0;
              i < stats.uploadedSources.length && i < 20;
              i++) {
            final rel = stats.uploadedSources[i];
            final display = i < stats.uploadedPaths.length
                ? stats.uploadedPaths[i]
                : rel;
            final local = File('${sandbox.path}/$rel');
            if (!local.existsSync()) continue;
            final size = local.lengthSync();
            var localPath = '';
            if (size <= 5 * 1024 * 1024) {
              try {
                final target = File('${artifactRoot.path}/$rel');
                await target.parent.create(recursive: true);
                await target.writeAsBytes(local.readAsBytesSync());
                localPath = target.path;
              } catch (_) {}
            }
            artifactEntries.add({
              'name': display,
              'size': size,
              'local': localPath,
            });
          }
        }
      }

      final buf = StringBuffer();
      buf.writeln('[python exit=${run.exitCode}${run.timedOut ? ' timeout' : ''}'
          ' 用时 ${_formatElapsed(elapsedMs)}]');
      if (mirrorNotes.isNotEmpty) {
        buf.writeln('--- 工作区 ---');
        for (final line in mirrorNotes.take(20)) {
          buf.writeln(line);
        }
        if (mirrorNotes.length > 20) {
          buf.writeln('...（另外 ${mirrorNotes.length - 20} 条镜像提示已省略）');
        }
      }
      if (run.stdout.trim().isNotEmpty) {
        buf.writeln('--- stdout ---');
        buf.writeln(run.stdout.trimRight());
      }
      if (run.stderr.trim().isNotEmpty) {
        buf.writeln('--- stderr ---');
        buf.writeln(run.stderr.trimRight());
      }
      if (run.stdout.trim().isEmpty && run.stderr.trim().isEmpty) {
        buf.writeln('（无输出）');
      }
      if (produced.isNotEmpty) {
        buf.writeln('--- 产物已写回 ---');
        for (final rel in produced.take(50)) {
          buf.writeln(rel);
        }
        if (produced.length > 50) {
          buf.writeln('...（另外 ${produced.length - 50} 个文件已写回）');
        }
      }
      return ToolResult(
        toolName: 'python_run',
        success: run.ok,
        output: _truncateOutput(buf.toString()),
        error: run.ok ? null : (run.timedOut ? '执行超时' : 'exitCode=${run.exitCode}'),
        data: artifactEntries.isEmpty
            ? null
            : jsonEncode({'artifacts': artifactEntries}),
        exitCode: run.exitCode,
        durationMs: elapsedMs,
      );
    } finally {
      try {
        if (sandbox.existsSync()) await sandbox.delete(recursive: true);
      } catch (_) {}
    }
  }

  static String _formatElapsed(int ms) =>
      ms < 1000 ? '${ms}ms' : '${(ms / 1000).toStringAsFixed(1)}s';

  /// 清掉 3 天前的产物预览副本，避免缓存无限增长。
  static Future<void> _cleanupPyArtifacts(Directory tmpRoot) async {
    try {
      final root = Directory('${tmpRoot.path}/py_artifacts');
      if (!root.existsSync()) return;
      final cutoff = DateTime.now().subtract(const Duration(days: 3));
      for (final entry in root.listSync()) {
        if (entry is! Directory) continue;
        try {
          if (entry.statSync().modified.isBefore(cutoff)) {
            entry.deleteSync(recursive: true);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  // ── Python 持久会话（像电脑上的终端）────────────────────────────────

  /// python_session 的唯一入口：按 action 分派到具体会话操作。
  /// 合并前的 6 个独立工具（start/exec/status/stop/list/close）对模型来说
  /// 名字高度相似、极易选错，统一成一个带 action 的工具。
  Future<ToolResult> _pythonSession(Map<String, dynamic> params, _WorkspaceInfo workspace) async {
    final action = (params['action'] as String?)?.trim().toLowerCase() ?? '';
    switch (action) {
      case 'start':
        return _pythonStart(params, workspace);
      case 'exec':
        return _pythonExec(params);
      case 'status':
        return _pythonStatus(params);
      case 'stop':
        return _pythonStop(params);
      case 'list':
        return _pythonList();
      case 'close':
        return _pythonClose(params);
      default:
        return ToolResult(
          toolName: 'python_session',
          success: false,
          output: '',
          error: 'action 必须是 start/exec/status/stop/list/close 之一，收到「$action」',
        );
    }
  }

  Future<ToolResult> _pythonStart(Map<String, dynamic> params, _WorkspaceInfo workspace) async {
    final name = (params['name'] as String?)?.trim();
    try {
      final info = await PythonRuntime.startSession(
        name: (name == null || name.isEmpty) ? 'python' : name,
      );
      final sid = (info['session'] ?? '').toString();
      if (sid.isEmpty) {
        return const ToolResult(toolName: 'python_session', success: false, output: '', error: '会话创建失败');
      }
      final workdirPath = (info['workdir'] ?? '').toString();
      var mirrorLine = '';
      if (workspace.isConfigured && workdirPath.isNotEmpty) {
        final workdir = Directory(workdirPath);
        final tmp = await getTemporaryDirectory();
        final mirror = WorkspaceMirror(
          safUri: workspace.safUri!,
          safClient: _safClient,
          stateFile: File('${tmp.path}/py_mirror/$sid.json'),
        );
        final stats = await mirror.syncIn(workdir);
        _pySessions[sid] = _PySessionState(workdir: workdir, mirror: mirror);
        final desc = stats.describe();
        if (desc.isNotEmpty) mirrorLine = '\n工作区镜像：$desc';
        if (stats.notes.isNotEmpty) {
          mirrorLine += '\n${stats.notes.take(10).join('\n')}';
        }
      }
      return ToolResult(
        toolName: 'python_session',
        success: true,
        output: '已开会话 $sid（${info['name']}）\n'
            '工作目录：$workdirPath\n'
            '工作区已镜像，可直接用相对路径读写；新增/修改的文件会在执行结束后回写。'
            '$mirrorLine\n'
            '变量和导入会在多次 exec 之间保留；action=close 关闭，action=list 查看所有会话。',
      );
    } on MissingPluginException {
      return const ToolResult(toolName: 'python_session', success: false, output: '',
          error: '当前构建没有内嵌 Python 运行时（Chaquopy 通道缺失）');
    } catch (e) {
      return ToolResult(toolName: 'python_session', success: false, output: '', error: '开会话失败: $e');
    }
  }

  Future<ToolResult> _pythonExec(Map<String, dynamic> params) async {
    final session = (params['session'] as String?)?.trim() ?? '';
    final code = params['code'] as String?;
    if (session.isEmpty || code == null || code.trim().isEmpty) {
      return const ToolResult(toolName: 'python_session', success: false, output: '',
          error: '需要 session 和 code');
    }
    final waitMs = ((params['waitMs'] as num?)?.toInt() ?? 10000).clamp(1000, 60000);
    final timeoutMs = ((params['timeoutMs'] as num?)?.toInt() ?? 0).clamp(0, 3600000);
    final sessionState = _pySessions[session];
    var mirrorLine = '';
    try {
      // 每次 exec 前增量同步工作区（已有变量/文件不受影响）
      if (sessionState != null) {
        final inStats = await sessionState.mirror.syncIn(sessionState.workdir);
        final desc = inStats.describe();
        if (desc.isNotEmpty) mirrorLine += '\n同步工作区：$desc';
      }
      final startedAt = DateTime.now();
      final res = await PythonRuntime.execSession(
        session: session,
        code: code,
        waitMs: waitMs,
        timeoutMs: timeoutMs,
      );
      final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
      if (res['running'] == true) {
        return ToolResult(
          toolName: 'python_session',
          success: true,
          output: '[running] 命令还在跑（已等 ${waitMs}ms），后台继续。\n'
              '会话：$session\n用 action=status 拉增量输出，或 action=stop 中断。$mirrorLine',
          durationMs: elapsedMs,
        );
      }
      if (sessionState != null) {
        final outStats = await sessionState.mirror.syncOut(sessionState.workdir);
        final desc = outStats.describe();
        if (desc.isNotEmpty) mirrorLine += '\n回写工作区：$desc';
        if (outStats.uploadedPaths.isNotEmpty) {
          mirrorLine += '\n产物：${outStats.uploadedPaths.take(20).join('、')}';
        }
        if (outStats.notes.isNotEmpty) {
          mirrorLine += '\n${outStats.notes.take(10).join('\n')}';
        }
      }
      final buf = StringBuffer();
      final exitCode = (res['exitCode'] as num?)?.toInt() ?? 0;
      final timedOut = res['timedOut'] == true;
      final cancelled = res['cancelled'] == true;
      buf.writeln('[session=$session exit=$exitCode${timedOut ? ' timeout' : ''}'
          '${cancelled ? ' cancelled' : ''} 用时 ${_formatElapsed(elapsedMs)}]');
      if (mirrorLine.isNotEmpty) {
        buf.writeln('--- 工作区 ---');
        buf.writeln(mirrorLine.trimLeft());
      }
      final stdout = (res['stdout'] ?? '').toString().trimRight();
      final stderr = (res['stderr'] ?? '').toString().trimRight();
      if (stdout.isNotEmpty) {
        buf.writeln(stdout);
      }
      if (stderr.isNotEmpty) {
        buf.writeln('--- stderr ---');
        buf.writeln(stderr);
      }
      if (stdout.isEmpty && stderr.isEmpty) buf.writeln('（无输出）');
      final ok = exitCode == 0 && !timedOut && !cancelled;
      return ToolResult(
        toolName: 'python_session',
        success: ok,
        output: _truncateOutput(buf.toString()),
        error: ok ? null : (timedOut ? '执行超时' : (cancelled ? '已取消' : 'exitCode=$exitCode')),
        exitCode: exitCode,
        durationMs: elapsedMs,
      );
    } on MissingPluginException {
      return const ToolResult(toolName: 'python_session', success: false, output: '',
          error: '当前构建没有内嵌 Python 运行时（Chaquopy 通道缺失）');
    } catch (e) {
      return ToolResult(toolName: 'python_session', success: false, output: '', error: '执行失败: $e');
    }
  }

  Future<ToolResult> _pythonStatus(Map<String, dynamic> params) async {
    final session = (params['session'] as String?)?.trim() ?? '';
    if (session.isEmpty) {
      return const ToolResult(toolName: 'python_session', success: false, output: '', error: '需要 session');
    }
    final offset = (params['offset'] as num?)?.toInt() ?? 0;
    final waitMs = ((params['waitMs'] as num?)?.toInt() ?? 0).clamp(0, 30000);
    try {
      final res = await PythonRuntime.sessionStatus(
        session: session,
        offset: offset,
        waitMs: waitMs,
      );
      final buf = StringBuffer();
      buf.writeln('[state=${res['state']} running=${res['running']} '
          'exit=${res['exitCode']} offset=${res['offset']}]');
      final output = (res['output'] ?? '').toString();
      if (output.isEmpty) {
        buf.writeln('（暂无新增输出）');
      } else {
        buf.writeln(output.trimRight());
      }
      // 命令刚结束时做一次增量回写，避免用户必须再 close 才能拿到产物
      final state = _pySessions[session];
      if (res['running'] != true && state != null) {
        final stats = await state.mirror.syncOut(state.workdir);
        final desc = stats.describe();
        if (desc.isNotEmpty) {
          buf.writeln('--- 回写工作区 ---');
          buf.writeln(desc);
        }
        if (stats.uploadedPaths.isNotEmpty) {
          for (final path in stats.uploadedPaths.take(20)) {
            buf.writeln(path);
          }
        }
      }
      return ToolResult(
        toolName: 'python_session',
        success: true,
        output: _truncateOutput(buf.toString()),
      );
    } on MissingPluginException {
      return const ToolResult(toolName: 'python_session', success: false, output: '',
          error: '当前构建没有内嵌 Python 运行时（Chaquopy 通道缺失）');
    } catch (e) {
      return ToolResult(toolName: 'python_session', success: false, output: '', error: '读取状态失败: $e');
    }
  }

  Future<ToolResult> _pythonStop(Map<String, dynamic> params) async {
    final session = (params['session'] as String?)?.trim() ?? '';
    if (session.isEmpty) {
      return const ToolResult(toolName: 'python_session', success: false, output: '', error: '需要 session');
    }
    try {
      await PythonRuntime.stopSession(session);
      return ToolResult(
        toolName: 'python_session',
        success: true,
        output: '已发送取消请求到会话 $session（等价 Ctrl-C）。'
            '纯 Python 代码会在下一行中断；C 层阻塞调用需要等它返回。',
      );
    } catch (e) {
      return ToolResult(toolName: 'python_session', success: false, output: '', error: '取消失败: $e');
    }
  }

  Future<ToolResult> _pythonList() async {
    try {
      final list = await PythonRuntime.listSessions();
      if (list.isEmpty) {
        return const ToolResult(toolName: 'python_session', success: true, output: '（没有会话，用 action=start 开一个）');
      }
      final buf = StringBuffer('会话 ${list.length} 个：\n');
      for (final s in list) {
        buf.writeln('- ${s['session']}  ${s['name']}  state=${s['state']}  exit=${s['exitCode']}');
      }
      return ToolResult(toolName: 'python_session', success: true, output: buf.toString().trimRight());
    } catch (e) {
      return ToolResult(toolName: 'python_session', success: false, output: '', error: '列会话失败: $e');
    }
  }

  Future<ToolResult> _pythonClose(Map<String, dynamic> params) async {
    final session = (params['session'] as String?)?.trim() ?? '';
    if (session.isEmpty) {
      return const ToolResult(toolName: 'python_session', success: false, output: '', error: '需要 session');
    }
    try {
      final state = _pySessions.remove(session);
      String finalLine = '';
      if (state != null) {
        final stats = await state.mirror.syncOut(state.workdir);
        final desc = stats.describe();
        if (desc.isNotEmpty) finalLine = '\n最终回写：$desc';
      }
      await PythonRuntime.closeSession(session);
      return ToolResult(
        toolName: 'python_session',
        success: true,
        output: '会话 $session 已关闭$finalLine',
      );
    } catch (e) {
      return ToolResult(toolName: 'python_session', success: false, output: '', error: '关闭失败: $e');
    }
  }

  Future<ToolResult> _doGrep(String pattern, String? searchPath, String? include, _WorkspaceInfo workspace) async {    final re = RegExp(pattern, caseSensitive: false);    final fileGlob = include != null ? Glob(include) : null;
    final buf = StringBuffer();
    int totalMatches = 0;

    void addMatch(String path, int lineNum, String text) {
      buf.writeln('$path:$lineNum: $text');
      totalMatches++;
    }

    if (workspace.isConfigured) {
      // SAF mode: list files, filter by glob, read & search each
      final safResult = await _safListFiles(workspace.safUri!, searchPath);
      if (!safResult.success) return safResult;
      for (final line in safResult.output.split('\n')) {
        if (!line.startsWith('[FILE] ')) continue;
        final fileName = line.substring(7).trim();
        if (fileGlob != null && !fileGlob.matches(fileName)) continue;
        final prefix = searchPath != null ? '$searchPath/' : '';
        final relPath = '$prefix$fileName';
        try {
          final content = await _safClient.readFile(workspace.safUri!, relPath);
          final fileLines = content.split('\n');
          for (var i = 0; i < fileLines.length && totalMatches < 200; i++) {
            if (re.hasMatch(fileLines[i])) addMatch(relPath, i + 1, fileLines[i].trim());
          }
        } catch (_) {}
        if (totalMatches >= 200) {
          buf.writeln('...(truncated, 200 matches limit)');
          return ToolResult(toolName: 'grep', success: true, output: buf.toString());
        }
      }
      return ToolResult(toolName: 'grep', success: true,
          output: buf.isEmpty ? '无匹配结果' : buf.toString());
    }
    try {
      final dir = await getApplicationDocumentsDirectory();
      final root = searchPath != null ? '${dir.path}/$searchPath' : dir.path;
      if (!Directory(root).existsSync()) {
        return ToolResult(toolName: 'grep', success: false, output: '', error: '目录不存在: ${searchPath ?? "/"}');
      }
      final entries = fileGlob != null
          ? fileGlob.listSync(root: root).whereType<File>()
          : Directory(root).listSync(recursive: true).whereType<File>();
      for (final file in entries) {
        if (totalMatches >= 200) {
          buf.writeln('...(truncated, 200 matches limit)');
          return ToolResult(toolName: 'grep', success: true, output: buf.toString());
        }
        try {
          final lines = await file.readAsLines();
          for (var i = 0; i < lines.length && totalMatches < 200; i++) {
            if (re.hasMatch(lines[i])) addMatch(file.path, i + 1, lines[i].trim());
          }
        } catch (_) {}
      }
      return ToolResult(toolName: 'grep', success: true,
          output: buf.isEmpty ? '无匹配结果' : buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'grep', success: false, output: '', error: 'grep 失败: $e');
    }
  }

  // ─── SAF 文件操作实现 ────────────────────────────────────

  Future<ToolResult> _safReadFile(String safUri, String path) async {
    final relPath = _toRelativePath(path);
    final mimeType = lookupMimeType(relPath);

    if (mimeType == 'application/pdf') {
      return ToolResult(
        toolName: 'readFile',
        success: false,
        output: '',
        error: 'PDF 读取与转换已移除，请用系统应用打开该文件。',
      );
    }

    if (_isOoxmlPath(relPath)) {
      return ToolResult(
        toolName: 'readFile',
        success: true,
        output: '这是 Office 文档，不要用 readFile 直接读二进制。\n'
            '先调用 document_inspect(path="$relPath") 查看结构，'
            '再用 document_read(path="$relPath", target="节点ID") 读正文；'
            '修改用 document_patch。',
      );
    }

    // Office 文档不再自动转 Markdown。需要结构/正文请用
    // document_inspect / document_read，修改请用 document_patch。
    final content = await _safClient.readFile(safUri, relPath);
    return ToolResult(toolName: 'readFile', success: true, output: _truncateOutput(content));
  }

  // ─── OOXML 文档读取 / 原位修改 ─────────────────────────

  Future<Uint8List?> _readDocumentBytes(_WorkspaceInfo workspace, String path) async {
    final relPath = _toRelativePath(path);
    if (workspace.isConfigured) {
      return _safClient.readFileBytes(workspace.safUri!, relPath);
    }
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/$relPath');
    if (!await file.exists()) return null;
    return file.readAsBytes();
  }

  Future<void> _writeDocumentBytes(_WorkspaceInfo workspace, String path, Uint8List bytes) async {
    final relPath = _toRelativePath(path);
    if (workspace.isConfigured) {
      await _safClient.writeFileBytes(workspace.safUri!, relPath, bytes);
      return;
    }
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/$relPath');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
  }

  Future<ToolResult> _documentInspect(_WorkspaceInfo workspace, String path) async {
    try {
      final bytes = await _readDocumentBytes(workspace, path);
      if (bytes == null) {
        return ToolResult(toolName: 'document_inspect', success: false, output: '', error: '文件不存在或无法读取: $path');
      }
      final outline = OoxmlService.inspect(bytes);
      return ToolResult(
        toolName: 'document_inspect',
        success: true,
        output: const JsonEncoder.withIndent('  ').convert(outline),
      );
    } catch (e) {
      return ToolResult(toolName: 'document_inspect', success: false, output: '', error: '解析失败: $e');
    }
  }

  Future<ToolResult> _documentRead(_WorkspaceInfo workspace, String path, String? target) async {
    try {
      final bytes = await _readDocumentBytes(workspace, path);
      if (bytes == null) {
        return ToolResult(toolName: 'document_read', success: false, output: '', error: '文件不存在或无法读取: $path');
      }
      final text = OoxmlService.read(bytes, target: target);
      return ToolResult(toolName: 'document_read', success: true, output: _truncateOutput(text));
    } catch (e) {
      return ToolResult(toolName: 'document_read', success: false, output: '', error: '读取失败: $e');
    }
  }

  Future<ToolResult> _documentPatch(_WorkspaceInfo workspace, String path, List<dynamic> operations) async {
    try {
      final bytes = await _readDocumentBytes(workspace, path);
      if (bytes == null) {
        return ToolResult(toolName: 'document_patch', success: false, output: '', error: '文件不存在或无法读取: $path');
      }
      final result = OoxmlService.patch(bytes, operations);
      await _writeDocumentBytes(workspace, path, result.bytes);

      // 写回后立即回读校验；失败则把原始字节写回，避免留下半坏文件。
      final verify = await _readDocumentBytes(workspace, path);
      if (verify == null || !listEquals(verify, result.bytes)) {
        try {
          await _writeDocumentBytes(workspace, path, bytes);
        } catch (_) {}
        return ToolResult(
          toolName: 'document_patch',
          success: false,
          output: '',
          error: '写入后回读校验失败，已尝试恢复原文件。',
        );
      }

      fileChangeNotifier.value++;
      return ToolResult(
        toolName: 'document_patch',
        success: true,
        output: '已原位修改 ${_pathNote(path, _toRelativePath(path))}\n'
            '${const JsonEncoder.withIndent('  ').convert(result.summary)}',
      );
    } catch (e) {
      return ToolResult(toolName: 'document_patch', success: false, output: '', error: '修改失败，原文件未写入: $e');
    }
  }

  // ─── OCR（视觉模型的备用工具） ───────────────────────

  Future<ToolResult> _ocrImage(_WorkspaceInfo workspace, String path) async {
    File? temp;
    try {
      final bytes = await _readDocumentBytes(workspace, path);
      if (bytes == null) {
        return ToolResult(toolName: 'ocr_image', success: false, output: '', error: '图片不存在或无法读取: $path');
      }
      if (bytes.length > 20 * 1024 * 1024) {
        return ToolResult(toolName: 'ocr_image', success: false, output: '', error: '图片超过 20MB，OCR 已拒绝。');
      }
      final ext = path.contains('.') ? path.split('.').last.toLowerCase() : 'png';
      final safeExt = const {'png', 'jpg', 'jpeg', 'webp', 'bmp'}.contains(ext) ? ext : 'png';
      temp = File('${Directory.systemTemp.path}/ocr_tool_${DateTime.now().microsecondsSinceEpoch}.$safeExt');
      await temp.writeAsBytes(bytes, flush: true);

      final loaded = await OcrBridge.ensureLoaded();
      if (!loaded) {
        return ToolResult(toolName: 'ocr_image', success: false, output: '', error: 'OCR 模型未加载或当前平台不支持。');
      }
      final result = await OcrBridge().recognizeFile(temp.path);
      if (!result.hasText) {
        return ToolResult(toolName: 'ocr_image', success: true, output: '未识别到文字。');
      }
      return ToolResult(toolName: 'ocr_image', success: true, output: _truncateOutput(result.text));
    } catch (e) {
      return ToolResult(toolName: 'ocr_image', success: false, output: '', error: 'OCR 失败: $e');
    } finally {
      try {
        await temp?.delete();
      } catch (_) {}
    }
  }

  // ─── 文档生成 ────────────────────────────────────────

  Future<bool> _safFileExists(String safUri, String relPath) async {
    final normalized = _toRelativePath(relPath);
    final slash = normalized.lastIndexOf('/');
    final dir = slash >= 0 ? normalized.substring(0, slash) : null;
    final name = slash >= 0 ? normalized.substring(slash + 1) : normalized;
    final files = await _safClient.listFiles(safUri, dir);
    // Android 的共享存储通常大小写不敏感，按小写比较避免同名不同大小写漏判。
    final target = name.toLowerCase();
    return files.any((f) => !f.isDirectory && f.name.toLowerCase() == target);
  }

  /// 生成器默认不覆盖已有文件，避免把“改一段”走成整份重建。
  Future<ToolResult?> _generationConflict(
    String toolName,
    String safUri,
    String relPath,
    bool overwrite,
  ) async {
    if (overwrite) return null;
    try {
      if (!await _safFileExists(safUri, relPath)) return null;
    } catch (e) {
      return ToolResult(
        toolName: toolName,
        success: false,
        output: '',
        error: '无法确认目标文件是否存在，为避免误覆盖已拒绝生成: $e。'
            '确认要整份重建请显式传 overwrite=true。',
      );
    }
    return ToolResult(
      toolName: toolName,
      success: false,
      output: '',
      error: '目标文件已存在：$relPath。生成器默认不覆盖已有文件；'
          '编辑已有文档请用 document_patch，确实要整份重建请显式传 overwrite=true。',
    );
  }

  Future<ToolResult> _safGenerateDocx(
    String safUri,
    String path,
    String markdown, {
    bool overwrite = false,
  }) async {
    final relPath = _toRelativePath(path);
    final conflict = await _generationConflict('generateDocx', safUri, relPath, overwrite);
    if (conflict != null) return conflict;
    try {
      final bytes = DocxWriter(markdown).build();
      await _safClient.writeFileBytes(safUri, relPath, bytes);
      fileChangeNotifier.value++;
      return ToolResult(toolName: 'generateDocx', success: true, output: 'Word document generated: ${_pathNote(path, relPath)} / Word 文档已生成: ${_pathNote(path, relPath)}');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'generateDocx', success: false, output: '', error: 'Generation failed: $e / 生成失败: $e');
    }
  }

  Future<ToolResult> _safGenerateXlsx(
    String safUri,
    String path,
    String data, {
    bool overwrite = false,
  }) async {
    final relPath = _toRelativePath(path);
    final conflict = await _generationConflict('generateXlsx', safUri, relPath, overwrite);
    if (conflict != null) return conflict;
    try {
      final bytes = XlsxWriter(data).build();
      await _safClient.writeFileBytes(safUri, relPath, bytes);
      fileChangeNotifier.value++;
      return ToolResult(toolName: 'generateXlsx', success: true, output: 'Excel spreadsheet generated: ${_pathNote(path, relPath)} / Excel 表格已生成: ${_pathNote(path, relPath)}');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'generateXlsx', success: false, output: '', error: 'Generation failed: $e / 生成失败: $e');
    }
  }

  Future<ToolResult> _safGeneratePptx(
    String safUri,
    String path,
    String markdown, {
    bool overwrite = false,
  }) async {
    final relPath = _toRelativePath(path);
    final conflict = await _generationConflict('generatePptx', safUri, relPath, overwrite);
    if (conflict != null) return conflict;
    try {
      final bytes = PptxWriter(markdown).build();
      await _safClient.writeFileBytes(safUri, relPath, bytes);
      fileChangeNotifier.value++;
      return ToolResult(toolName: 'generatePptx', success: true, output: 'PPT generated: ${_pathNote(path, relPath)} / PPT 已生成: ${_pathNote(path, relPath)}');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'generatePptx', success: false, output: '', error: 'Generation failed: $e / 生成失败: $e');
    }
  }

  Future<ToolResult> _safGeneratePdf(
    String safUri,
    String path,
    String markdown, {
    bool overwrite = false,
  }) async {
    final relPath = _toRelativePath(path);
    final conflict = await _generationConflict('generatePdf', safUri, relPath, overwrite);
    if (conflict != null) return conflict;
    try {
      final bytes = await PdfWriter(markdown).build();
      await _safClient.writeFileBytes(safUri, relPath, bytes);
      fileChangeNotifier.value++;
      return ToolResult(toolName: 'generatePdf', success: true, output: 'PDF generated: ${_pathNote(path, relPath)} / PDF 已生成: ${_pathNote(path, relPath)}');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'generatePdf', success: false, output: '', error: 'Generation failed: $e / 生成失败: $e');
    }
  }

  Future<ToolResult> _safWriteFile(String safUri, String path, String content) async {
    final relPath = _toRelativePath(path);
    String? existingContent;
    bool fileExists = false;
    try {
      existingContent = await _safClient.readFile(safUri, relPath);
      fileExists = true; // read succeeded → file exists (even if empty)
    } catch (_) {}
    await _safClient.writeFile(safUri, relPath, content);
    fileChangeNotifier.value++;
    return ToolResult(toolName: 'writeFile', success: true, output: 'File saved: ${_pathNote(path, relPath)} / 文件已保存: ${_pathNote(path, relPath)}');
  }

  Future<ToolResult> _safUpdateFile(String safUri, String path, String oldStr, String newStr) async {
    final relPath = _toRelativePath(path);
    final content = await _safClient.readFile(safUri, relPath);
    if (!content.contains(oldStr)) {
      return const ToolResult(toolName: 'updateFile', success: false, output: '', error: 'Specified text not found, replace failed / 未找到指定文本，替换失败');
    }
    final updated = content.replaceFirst(oldStr, newStr);
    await _safClient.writeFile(safUri, relPath, updated);
    fileChangeNotifier.value++;
    return const ToolResult(toolName: 'updateFile', success: true, output: 'Replaced / 已替换');
  }

  Future<ToolResult> _safDeleteFile(String safUri, String path) async {
    final relPath = _toRelativePath(path);
    String? content;
    try { content = await _safClient.readFile(safUri, relPath); } catch (_) {}
    await _safClient.deleteFile(safUri, relPath);
    fileChangeNotifier.value++;
    return ToolResult(toolName: 'deleteFile', success: true, output: 'Deleted: ${_pathNote(path, relPath)} / 已删除: ${_pathNote(path, relPath)}');
  }

  Future<ToolResult> _safListFiles(String safUri, String? path) async {
    final relPath = (path == null || path.isEmpty) ? null : _toRelativePath(path);
    final files = await _safClient.listFiles(safUri, relPath);
    // 构造完整相对路径，让模型能直接用于后续文件操作
    final prefix = (relPath != null && relPath.isNotEmpty) ? '$relPath/' : '';
    final output = files.map((f) {
      final type = f.isDirectory ? '[DIR]' : '[FILE]';
      final size = f.isDirectory ? '' : ' (${f.size}B)';
      final fullPath = '$prefix${f.name}';
      return '$type $fullPath$size';
    }).join('\n');
    return ToolResult(toolName: 'listFiles', success: true, output: output.isEmpty ? '(empty directory) / （空目录）' : output);
  }

  /// Tier 3: render URL in browser, wait for SPA hydration, return rendered page.
  ///
  /// 只依赖最小化的无头渲染引擎（[BrowserRenderService]），
  /// 不再需要交互式浏览器 / CDP 后端 / 多标签。
  Future<RenderResult?> _renderUrl(String url) async {
    try {
      final result = await BrowserRenderService.instance.render(url);
      debugPrint('[render] ok=${result.ok} html=${result.html.length} '
          'text=${result.text.length} url=$url err=${result.error}');
      if (!result.ok) return null;
      return result;
    } catch (e) {
      debugPrint('[render] fail $url $e');
      return null;
    }
  }

  /// Returns true when the extracted content looks like an SPA shell —
  /// content is near-empty and the HTML itself was clearly JS-dependent.
  bool _isSpaResult(ExtractedLinkContent r) {
    return r.totalCharacters < 200 ||
        (r.content.length < 200 && r.description == null);
  }

  Future<ToolResult> _fetchUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !_allowedUrlSchemas.contains(uri.scheme)) {
      return const ToolResult(
        toolName: 'fetchUrl',
        success: false,
        output: '',
        error:
            'Security restriction: only http/https protocols supported / 安全限制：仅支持 http/https 协议',
      );
    }

    return _extractWithTiers(
      url: url,
      toolName: 'fetchUrl',
      maxChars: 12000,
      formatOutput: (extracted, usedBrowser) {
        final buffer = StringBuffer();
        if (extracted.title != null) {
          buffer.writeln('# ${extracted.title}');
        }
        if (extracted.siteName != null) {
          buffer.writeln('*Source: ${extracted.siteName}*');
        }
        if (extracted.author != null) {
          buffer.writeln('*Author: ${extracted.author}*');
        }
        if (extracted.publishedDate != null) {
          buffer.writeln('*Published: ${extracted.publishedDate}*');
        }
        if (extracted.description != null) {
          buffer.writeln('> ${extracted.description}');
        }
        buffer.writeln('*Reading time: ~${extracted.readingTimeMinutes} min*');
        if (extracted.truncated) {
          buffer.writeln(
              '*[Content truncated at ${extracted.totalCharacters} chars]*');
        }
        if (usedBrowser) {
          buffer.writeln('*[Rendered via browser for JS-heavy page]*');
        }
        buffer.writeln();
        buffer.writeln('## Extracted Content');
        buffer.writeln();
        buffer.write(extracted.content);
        return buffer.toString();
      },
    );
  }

  /// Tiered extraction: HTTP first → browser fallback for SPA/empty pages.
  Future<ToolResult> _extractWithTiers({
    required String url,
    required String toolName,
    required int maxChars,
    required String Function(ExtractedLinkContent extracted, bool usedBrowser)
        formatOutput,
  }) async {
    const extractor = ContentExtractor();
    final sizedExtractor = ContentExtractor(maxCharacters: maxChars);
    ExtractedLinkContent? extracted;
    bool usedBrowser = false;

    // Tier 1: Static HTTP fetch (with charset detection)
    try {
      final (html, source) = await extractor.fetchHtmlForTiered(url);
      extracted = await sizedExtractor.extractFromHtml(html, url);
    } catch (_) {
      // HTTP fetch totally failed — will try browser below
    }

    // Tier 2 & 3: If result looks like SPA shell, try browser render
    if (extracted == null || _isSpaResult(extracted)) {
      try {
        final rendered = await _renderUrl(url);
        if (rendered != null && rendered.html.isNotEmpty) {
          final browserResult =
              await sizedExtractor.extractFromHtml(rendered.html, url);
          // Only replace if browser gave more content
          if (browserResult.totalCharacters >
              (extracted?.totalCharacters ?? 0)) {
            extracted = browserResult;
            usedBrowser = true;
          }
          // 渲染后的正文是 SPA 的最终状态：抽取器如果丢内容（比如无 <article> 结构），
          // 直接用 innerText，避免"渲染成功但正文为空"。
          final plain = normalizeForPrompt(rendered.text);
          final currentChars = extracted?.totalCharacters ?? 0;
          if (plain.length >= 200 && plain.length > currentChars * 1.5) {
            final budget = applyContentBudget(plain, maxChars);
            extracted = ExtractedLinkContent(
              url: url,
              title: browserResult.title ?? extracted?.title,
              description: browserResult.description ?? extracted?.description,
              siteName: browserResult.siteName ?? extracted?.siteName,
              publishedDate: browserResult.publishedDate,
              author: browserResult.author,
              content: budget.content,
              truncated: budget.truncated,
              totalCharacters: budget.totalCharacters,
              wordCount: budget.wordCount,
            );
            usedBrowser = true;
          }
        }
      } catch (_) {
        // Browser unavailable or failed — use static fallback if any
      }
    }

    // If everything failed
    debugPrint('[fetch] url=$url static=${extracted?.totalCharacters} '
        'usedBrowser=$usedBrowser chars=${extracted?.totalCharacters}');
    if (extracted == null) {
      return ToolResult(
        toolName: toolName,
        success: false,
        output: '',
        error:
            'All extraction methods failed for $url / 所有抓取方式均失败: $url',
      );
    }

    return ToolResult(
      toolName: toolName,
      success: true,
      output: formatOutput(extracted, usedBrowser),
    );
  }

  /// 安全从 Map 取值，避免 String→Map 类型转换崩溃
  static Map<String, dynamic> _safeMap(Map<String, dynamic> map, String key) {
    final v = map[key];
    if (v is Map<String, dynamic>) return v;
    if (v is Map) return v.cast<String, dynamic>();
    return <String, dynamic>{};
  }

  /// 安全从 Map 取列表，自动过滤非 Map 元素
  static List<Map<String, dynamic>> _safeList(Map<String, dynamic> map, String key) {
    final v = map[key];
    if (v == null) return [];
    if (v is List) return v.whereType<Map>().map((e) => e.cast<String, dynamic>()).toList();
    return [];
  }

  /// 安全提取 List<dynamic>（用于 guidance 等简单值列表）
  static List _safeListRaw(Map<String, dynamic> map, String key) {
    final v = map[key];
    if (v is List) return v;
    return [];
  }

  static const _policyTypeLabels = {
    'social_insurance': '社保 缴费基数 报销比例',
    'housing_fund': '公积金 缴存 提取 贷款',
    'hukou': '落户 户籍 迁入条件',
    'residence_permit': '居住证 办理 条件',
    'traffic_restriction': '限行 尾号 限行区域',
    'education': '学区 入学政策 积分入学',
    'medical_insurance': '医保 报销 异地就医',
    'housing_purchase': '购房资格 限购政策',
    'general': '',
  };

  static const _policySiteFilters = [
    'site:gov.cn',
    'site:12333.cn',
    'site:gjj.gov.cn',
  ];

  Future<ToolResult> _doCityPolicyLookup(String toolName, Map<String, dynamic> params) async {
    final city = params['city'] as String?;
    final policyType = params['policyType'] as String?;
    final keyword = params['keyword'] as String?;
    final year = params['year'] as String?;

    if (city == null || city.trim().isEmpty) {
      return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
    }
    if (policyType == null || policyType.trim().isEmpty) {
      return ToolResult(toolName: toolName, success: false, output: '', error: _missingParamError(toolName));
    }

    final label = _policyTypeLabels[policyType] ?? '';
    final yearStr = year ?? DateTime.now().year.toString();
    final kw = keyword != null && keyword.isNotEmpty ? ' $keyword' : '';

    // 构建精准搜索查询：城市 + 政策类型 + 年份 + 关键词
    final query = '$city $label$kw $yearStr';

    // 加上 gov.cn 限域，优先政府官网
    final govQuery = '$query (${_policySiteFilters.join(" OR ")})';

    // 通过通用 fetchUrl 抓取搜索引擎结果页（原 MiniMax 专属搜索端点已下线）
    final encoded = Uri.encodeComponent(govQuery);
    try {
      final page = await _fetchUrl('https://www.bing.com/search?q=$encoded');
      if (page.success && page.output.trim().isNotEmpty) {
        final buf = StringBuffer();
        buf.writeln('【$city - ${label.isNotEmpty ? label : policyType} 政策查询】');
        if (keyword != null && keyword.isNotEmpty) buf.writeln('关键词: $keyword');
        buf.writeln();
        buf.writeln(page.output);
        return ToolResult(toolName: toolName, success: true, output: _truncateOutput(buf.toString()));
      }
      return ToolResult(toolName: toolName, success: true,
        output: '未找到"$city"关于"${label.isNotEmpty ? label : policyType}"的政策信息（搜索页抓取失败）。'
            '建议：① 检查城市名是否为全称（如"杭州市"）；② 尝试换一个 policyType；'
            '③ 用 general 类型 + 具体关键词重试。');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: toolName, success: false, output: '',
        error: '城市政策查询失败: $e / City policy lookup failed: $e');
    }
  }

  Future<void> _ensureLlmClient() async {
    // 优先使用当前 API 预设：协议/baseUrl/model 都跟着预设走，
    // 否则换到 DeepSeek 之类网关后辅助调用会打回默认 OpenAI 端点。
    final settings = _settingsRepo;
    final conn = await settings.getActiveConnection();
    var apiKey = conn.apiKey;
    var model = conn.model;
    var baseUrl = conn.baseUrl;
    var protocol = protocolFromString(conn.protocol);

    if (apiKey.isEmpty) {
      // 旧版 minimax_* 配置兜底
      final standardKey = await settings.getApiKeyStandard();
      final tokenKey = await settings.getApiKey();
      final activeType = await settings.getActiveApiKeyType();
      if (activeType == 'standard' && standardKey.isNotEmpty) {
        apiKey = standardKey;
      } else if (tokenKey.isNotEmpty) {
        apiKey = tokenKey;
      }
      if (apiKey.isNotEmpty) {
        model = await settings.getModel();
        baseUrl = await settings.getBaseUrl();
        protocol = LlmProtocol.anthropic;
      }
    }

    if (apiKey.isEmpty) {
      _auxLlmClient = null;
      _auxLlmConfigKey = null;
      return;
    }

    // 预设切换后必须重建：LlmClient 的鉴权头在构造时写死，复用旧实例会一直打旧端点。
    // 每次都读一次当前配置做比对（SharedPreferences 有内存缓存，成本可忽略）。
    final configKey = '${protocol.name}|$baseUrl|$model|$apiKey';
    if (_auxLlmClient != null && _auxLlmConfigKey == configKey) return;

    _auxLlmClient = LlmClient(
      apiKey: apiKey,
      model: model,
      baseUrl: baseUrl,
      protocol: protocol,
    );
    _auxLlmConfigKey = configKey;
  }

  Future<ToolResult> _safMoveFile(String safUri, String source, String destination) async {
    final relSrc = _toRelativePath(source);
    final relDst = _toRelativePath(destination);
    try {
      final content = await _safClient.readFile(safUri, relSrc);
      await _safClient.writeFile(safUri, relDst, content);
      await _safClient.deleteFile(safUri, relSrc);
      fileChangeNotifier.value++;
      return ToolResult(toolName: 'moveFile', success: true, output: 'Moved: ${_pathNote(source, relSrc)} -> ${_pathNote(destination, relDst)} / 已移动: ${_pathNote(source, relSrc)} -> ${_pathNote(destination, relDst)}');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'moveFile', success: false, output: '', error: 'Move failed: $e / 移动失败: $e');
    }
  }

  Future<ToolResult> _safMkdir(String safUri, String dirPath) async {
    final relPath = '${_toRelativePath(dirPath)}/.keep';
    try {
      await _safClient.writeFile(safUri, relPath, '');
      fileChangeNotifier.value++;
      return ToolResult(toolName: 'mkdir', success: true, output: 'Directory created: ${_pathNote(dirPath, _toRelativePath(dirPath))} / 已创建目录: ${_pathNote(dirPath, _toRelativePath(dirPath))}');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'mkdir', success: false, output: '', error: 'Create directory failed: $e / 创建目录失败: $e');
    }
  }

  Future<ToolResult> _safAppendFile(String safUri, String filePath, String content) async {
    final relPath = _toRelativePath(filePath);
    try {
      final existing = await _safClient.readFile(safUri, relPath);
      await _safClient.writeFile(safUri, relPath, '$existing$content');
      fileChangeNotifier.value++;
      return ToolResult(toolName: 'appendFile', success: true, output: 'Content appended to: ${_pathNote(filePath, relPath)} / 已追加内容到: ${_pathNote(filePath, relPath)}');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'appendFile', success: false, output: '', error: 'Append failed: $e / 追加失败: $e');
    }
  }

  Future<ToolResult> _getWeather(Map<String, dynamic> params) async {
    try {
      String? city = params['city'] as String?;
      String? adcode = params['adcode'] as String?;
      // 用户没指定城市：自动用设备定位（GPS 优先，失败回落 IP），不要反问地址
      if ((city == null || city.isEmpty) && (adcode == null || adcode.isEmpty)) {
        try {
          final pos = await LocationClient().getCurrentPosition();
          final lat = (pos['latitude'] as num?)?.toDouble();
          final lng = (pos['longitude'] as num?)?.toDouble();
          if (lat != null && lng != null) {
            try {
              final geo = await (await _getAmapClient()).regeocode(GeoPoint(lng, lat));
              if (geo != null) {
                adcode = geo.adcode;
                city = geo.city;
              }
            } catch (_) {
              // 高德 Key 未配置等情况：继续用 IP 定位结果
            }
          }
          if ((city == null || city.isEmpty) && (adcode == null || adcode.isEmpty)) {
            final ipCity = pos['city'] as String?;
            if (ipCity != null && ipCity.isNotEmpty) city = ipCity;
          }
        } catch (_) {
          // 定位失败时不传城市，交给天气接口按请求 IP 定位
        }
      }
      final extended = params['extended'] as bool? ?? true;
      final forecast = params['forecast'] as bool? ?? true;
      final hourly = params['hourly'] as bool? ?? false;
      final minutely = params['minutely'] as bool? ?? false;
      final indices = params['indices'] as bool? ?? false;
      final lang = params['lang'] as String? ?? 'zh';

      final client = WeatherClient();
      final data = await client.query(
        city: city, adcode: adcode, extended: extended,
        forecast: forecast, hourly: hourly,
        minutely: minutely, indices: indices, lang: lang,
      );

      final buf = StringBuffer();

      // === 第一部分：位置 + 当前实况 ===
      final province = data['province'] as String?;
      final cityName = data['city'] as String?;
      final district = data['district'] as String?;
      final loc = [province, cityName, district].where((s) => s != null && s.isNotEmpty).join(' ');
      buf.writeln('📍 $loc');
      final icon = data['weather_icon'] as String?;
      buf.writeln('🌤 ${data['weather'] ?? '-'} ${icon != null ? '[$icon] ' : ''} ${data['temperature'] ?? '-'}°C');
      buf.writeln('💧 湿度: ${data['humidity'] ?? '-'}%  风向: ${data['wind_direction'] ?? '-'} ${data['wind_power'] ?? '-'}');
      buf.writeln('🕐 更新时间: ${data['report_time'] ?? '-'}');

      // === 第二部分：扩展数据 (extended=true) ===
      if (extended) {
        final feels = data['feels_like'];
        final vis = data['visibility'];
        final pres = data['pressure'];
        final uv = data['uv'];
        final precip = data['precipitation'];
        final cloud = data['cloud'];
        final aqi = data['aqi'];
        final aqiLevel = data['aqi_level'];
        final aqiCat = data['aqi_category'];
        final aqiPrimary = data['aqi_primary'];

        final hasExtended = feels != null || vis != null || pres != null ||
            uv != null || precip != null || cloud != null || aqi != null;
        if (hasExtended) {
          buf.writeln();
          buf.writeln('--- 扩展数据 ---');
          if (feels != null) buf.write('体感: $feels°C  ');
          if (vis != null) buf.write('能见度: ${vis}km  ');
          if (pres != null) buf.write('气压: ${pres}hPa  ');
          if (uv != null) buf.write('紫外线: $uv  ');
          if (precip != null) buf.write('降水量: ${precip}mm  ');
          if (cloud != null) buf.write('云量: $cloud%  ');
          buf.writeln();
          if (aqi != null) {
            buf.write('AQI: $aqi (');
            if (aqiCat != null) buf.write('$aqiCat');
            if (aqiLevel != null) buf.write(' Lv.$aqiLevel');
            buf.write(')');
            if (aqiPrimary != null) buf.write(' 主要污染物: $aqiPrimary');
            buf.writeln();
          }

          final pollutants = _safeMap(data, 'air_pollutants');
          if (pollutants.isNotEmpty) {
            buf.write('污染物: ');
            final parts = <String>[];
            if (pollutants['pm25'] != null) parts.add('PM2.5=${pollutants['pm25']}μg/m³');
            if (pollutants['pm10'] != null) parts.add('PM10=${pollutants['pm10']}μg/m³');
            if (pollutants['o3'] != null) parts.add('O₃=${pollutants['o3']}μg/m³');
            if (pollutants['no2'] != null) parts.add('NO₂=${pollutants['no2']}μg/m³');
            if (pollutants['so2'] != null) parts.add('SO₂=${pollutants['so2']}μg/m³');
            if (pollutants['co'] != null) parts.add('CO=${pollutants['co']}mg/m³');
            buf.writeln(parts.join(', '));
          }
        }
      }

      // === 第三部分：多天预报 (forecast=true) ===
      if (forecast) {
        final tempMax = data['temp_max'];
        final tempMin = data['temp_min'];
        if (tempMax != null || tempMin != null) {
          buf.writeln();
          buf.write('📊 今天: ');
          if (tempMin != null) buf.write('↓$tempMin°C  ');
          if (tempMax != null) buf.write('↑$tempMax°C');
          buf.writeln();
        }

        final fList = _safeList(data, 'forecast');
        if (fList.isNotEmpty) {
          buf.writeln('--- 多天预报 ---');
          for (final day in fList.take(7)) {
            final d = day.cast<String, dynamic>();
            final date = d['date'] ?? '';
            final week = d['week'] ?? '';
            final wDay = d['weather_day'] ?? '-';
            final wNight = d['weather_night'] ?? '';
            final tMin = d['temp_min'] ?? '';
            final tMax = d['temp_max'] ?? '';
            final hum = d['humidity'] ?? '';
            final sr = d['sunrise'] ?? '';
            final ss = d['sunset'] ?? '';
            final wDirD = d['wind_dir_day'] ?? '';
            final wScaleD = d['wind_scale_day'] ?? '';
            final wSpeedD = d['wind_speed_day'] ?? '';
            final p = d['precip'] ?? '';
            final dVis = d['visibility'] ?? '';
            final dUv = d['uv_index'] ?? '';

            buf.write('$date $week: ');
            buf.write(wNight.isNotEmpty && wNight != wDay ? '$wDay→$wNight  ' : '$wDay  ');
            buf.write('↓$tMin°C ↑$tMax°C');
            if (hum != '') buf.write('  💧$hum%');
            if (p != '' && p != 0) buf.write('  🌧${p}mm');
            if (sr != '' && ss != '') buf.write('  ☀$sr-$ss');
            buf.writeln();
            if (wDirD != '' || wScaleD != '' || wSpeedD != '') {
              buf.write('  风: ');
              if (wDirD != '') buf.write('$wDirD ');
              if (wScaleD != '') buf.write('$wScaleD ');
              if (wSpeedD != '') buf.write('${wSpeedD}km/h');
              buf.writeln();
            }
            if (dVis != '' || dUv != '') {
              buf.write('  ');
              if (dVis != '') buf.write('能见度: ${dVis}km  ');
              if (dUv != '') buf.write('紫外线: $dUv');
              buf.writeln();
            }
          }
        }
      }

      // === 第四部分：逐小时预报 (hourly=true) ===
      if (hourly) {
        final hList = _safeList(data, 'hourly_forecast');
        if (hList.isNotEmpty) {
          buf.writeln();
          buf.writeln('--- 逐小时预报 ---');
          for (final d in hList.take(24)) {
            final time = (d['time'] as String?) ?? '';
            final t = d['temperature'] ?? '';
            final w = d['weather'] ?? '';
            final fl = d['feels_like'] ?? '';
            final pop = d['pop'] ?? '';
            final hHum = d['humidity'] ?? '';
            final hPrecip = d['precip'] ?? '';
            final hVis = d['visibility'] ?? '';
            final hUv = d['uv_index'] ?? '';
            final hWindDir = d['wind_direction'] ?? '';
            final hWindSpeed = d['wind_speed'] ?? '';
            final hWindScale = d['wind_scale'] ?? '';

            final shortTime = time.length > 16 ? time.substring(11, 16) : time;
            buf.write('$shortTime: $w  $t°C');
            if (fl != '') buf.write(' (体感$fl°C)');
            if (pop != '' && pop != 0) buf.write('  💧降水概率$pop%');
            if (hHum != '') buf.write('  湿度$hHum%');
            if (hPrecip != '' && hPrecip != 0) buf.write('  降水${hPrecip}mm');
            if (hWindDir != '' || hWindScale != '' || hWindSpeed != '') {
              buf.write('  ');
              if (hWindDir != '') buf.write('$hWindDir ');
              if (hWindScale != '') buf.write('$hWindScale ');
              if (hWindSpeed != '') buf.write('${hWindSpeed}km/h');
            }
            if (hVis != '') buf.write('  能见度${hVis}km');
            if (hUv != '' && hUv != 0) buf.write('  UV$hUv');
            buf.writeln();
          }
        }
      }

      // === 第五部分：分钟级降水 (minutely=true, 仅国内) ===
      if (minutely) {
        final mp = _safeMap(data, 'minutely_precip');
        if (mp.isNotEmpty) {
          buf.writeln();
          buf.writeln('--- 分钟级降水 ---');
          buf.writeln('${mp['summary'] ?? '-'}');
          buf.writeln('更新时间: ${mp['update_time'] ?? '-'}');
          final mpData = _safeList(mp, 'data');
          if (mpData.isNotEmpty) {
            buf.writeln('未来降水趋势:');
            for (final p in mpData.take(15)) {
              final ptTime = (p['time'] as String?) ?? '';
              final ptPrecip = p['precip'] ?? 0;
              final ptType = p['type'] as String? ?? '';
              final shortTime = ptTime.length > 16 ? ptTime.substring(11, 16) : ptTime;
              final icon2 = ptType == 'snow' ? '❄' : '🌧';
              buf.writeln('  $shortTime: $icon2 ${ptPrecip}mm');
            }
          }
        }
      }

      // === 第六部分：生活指数 (indices=true) ===
      if (indices) {
        final idx = _safeMap(data, 'life_indices');
        if (idx.isNotEmpty) {
          buf.writeln();
          buf.writeln('--- 18项生活指数 ---');
          const names = {
            'clothing': '穿衣', 'uv': '紫外线', 'car_wash': '洗车', 'drying': '晾晒',
            'air_conditioner': '空调', 'cold_risk': '感冒', 'exercise': '运动',
            'comfort': '舒适度', 'travel': '出行', 'fishing': '钓鱼',
            'allergy': '过敏', 'sunscreen': '防晒', 'mood': '心情',
            'beer': '啤酒', 'umbrella': '雨伞', 'traffic': '交通',
            'air_purifier': '空气净化器', 'pollen': '花粉',
          };
          const order = [
            'comfort', 'clothing', 'uv', 'sunscreen', 'umbrella', 'car_wash',
            'drying', 'air_conditioner', 'cold_risk', 'exercise', 'travel',
            'traffic', 'fishing', 'beer', 'mood', 'allergy', 'air_purifier', 'pollen',
          ];
          for (final key in order) {
            final v = _safeMap(idx, key);
            if (v.isNotEmpty) {
              final level = v['level'] as String? ?? '';
              final advice = v['advice'] as String? ?? '';
              buf.writeln('  ${names[key] ?? key}: $level — $advice');
            }
          }
        }
      }

      // === 第七部分：气象预警 ===
      final alerts = _safeList(data, 'alerts');
      if (alerts.isNotEmpty) {
        buf.writeln();
        buf.writeln('⚠️ 气象预警 (${alerts.length}条):');
        for (final alert in alerts) {
          buf.writeln('  【${alert['type'] ?? ''}${alert['level'] ?? ''}】${alert['title'] ?? ''}');
          final text = alert['text']?.toString();
          if (text != null && text.isNotEmpty) {
            buf.writeln('    $text');
          }
          final pubTime = alert['publish_time']?.toString();
          final publisher = alert['publisher']?.toString();
          if (pubTime != null || publisher != null) {
            buf.write('    发布时间: ${pubTime ?? '-'}');
            if (publisher != null) buf.write('  发布单位: $publisher');
            buf.writeln();
          }
          final guidance = _safeListRaw(alert, 'guidance');
          if (guidance.isNotEmpty) {
            buf.writeln('    防御指引:');
            for (final g in guidance) {
              buf.writeln('      - $g');
            }
          }
        }
      }

      final output = buf.toString();
      return ToolResult(toolName: 'getWeather', success: true, output: '\n\n$output\n\n');
    } on WeatherException catch (e) {
      return ToolResult(toolName: 'getWeather', success: false, output: '',
          error: '天气查询失败: ${e.message}');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'getWeather', success: false, output: '',
          error: '天气查询失败: $e');
    }
  }

  // ═══════════════════════════════════════════════════════════
  // 高德地图工具实现
  // ═══════════════════════════════════════════════════════════

  Future<AmapClient> _getAmapClient() async {
    final key = await _settingsRepo.getAmapApiKey();
    if (key.isEmpty) {
      throw AmapException('NO_KEY', '请先在设置中配置高德地图 API Key');
    }
    // Always create fresh client to pick up key changes from settings
    final client = AmapClient(apiKey: key);
    _amapClient = client;
    return client;
  }

  String _formatDistance(double meters) {
    if (meters >= 1000) {
      return '${(meters / 1000).toStringAsFixed(1)} 公里';
    }
    return '${meters.toInt()} 米';
  }

  // ── 地理编码 ──
  Future<ToolResult> _amapGeocode(Map<String, dynamic> params) async {
    try {
      final address = params['address'] as String?;
      if (address == null || address.isEmpty) {
        return const ToolResult(toolName: 'geocode', success: false, output: '', error: '缺少 address 参数');
      }
      final city = params['city'] as String?;
      final client = await _getAmapClient();
      final results = await client.geocode(address, city: city);

      if (results.isEmpty) {
        return ToolResult(toolName: 'geocode', success: true, output: '未找到与 "$address" 匹配的坐标。请尝试更详细的地址。');
      }

      final buf = StringBuffer();
      buf.writeln('地理编码结果（共 ${results.length} 条）:');
      for (final r in results) {
        buf.writeln('  📍 ${r.name ?? r.address}');
        buf.writeln('     坐标: ${r.location.lng}, ${r.location.lat}');
        if (r.city != null) buf.writeln('     城市: ${r.city}');
        if (r.adcode != null) buf.writeln('     区划代码: ${r.adcode}');
      }

      // Publish to map
      final first = results.first;
      final action = ShowLocationAction(
        location: first.location,
        name: first.name,
        address: first.address,
      );
      mapActionBus.value = action;
      addToHistory(action);
      mapActionPending.value = action;

      return ToolResult(toolName: 'geocode', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'geocode', success: false, output: '', error: '地理编码失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'geocode', success: false, output: '', error: '地理编码失败: $e');
    }
  }

  // ── 逆地理编码 ──
  Future<ToolResult> _amapRegeocode(Map<String, dynamic> params) async {
    try {
      final lng = (params['lng'] as num?)?.toDouble();
      final lat = (params['lat'] as num?)?.toDouble();
      if (lng == null || lat == null) {
        return const ToolResult(toolName: 'regeocode', success: false, output: '', error: '缺少 lng/lat 参数');
      }
      final client = await _getAmapClient();
      final result = await client.regeocode(GeoPoint(lng, lat));

      if (result == null) {
        return const ToolResult(toolName: 'regeocode', success: true, output: '未找到该坐标对应的地址。');
      }

      final buf = StringBuffer();
      buf.writeln('逆地理编码结果:');
      buf.writeln('  📍 ${result.address}');
      if (result.city != null) buf.writeln('  城市: ${result.city}');
      if (result.adcode != null) buf.writeln('  区划代码: ${result.adcode}');
      buf.writeln('  坐标: $lng, $lat');
      return ToolResult(toolName: 'regeocode', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'regeocode', success: false, output: '', error: '逆地理编码失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'regeocode', success: false, output: '', error: '逆地理编码失败: $e');
    }
  }

  // ── POI 搜索 ──
  Future<ToolResult> _amapSearchPlaces(Map<String, dynamic> params) async {
    try {
      final keywords = params['keywords'] as String?;
      if (keywords == null || keywords.isEmpty) {
        return const ToolResult(toolName: 'search_places', success: false, output: '', error: '缺少 keywords 参数');
      }
      final city = params['city'] as String?;
      final type = params['type'] as String?;
      final region = params['region'] as String?;
      final cityLimit = params['city_limit'] == true;
      final showFieldsStr = params['show_fields'] as String?;
      final showFields = showFieldsStr?.split(',');
      final page = (params['page'] as num?)?.toInt() ?? 1;
      final pageSize = (params['page_size'] as num?)?.toInt() ?? 20;
      final client = await _getAmapClient();
      final result = await client.searchPoi(
        keywords,
        city: city,
        type: type,
        region: region,
        cityLimit: cityLimit,
        showFields: showFields,
        page: page,
        offset: pageSize,
      );

      if (result.pois.isEmpty) {
        return ToolResult(toolName: 'search_places', success: true,
            output: '未找到与 "$keywords" 相关的地点。');
      }

      final buf = StringBuffer();
      buf.writeln('搜索 "$keywords" 结果（共 ${result.count} 条，显示前 ${result.pois.length} 条）:');
      for (int i = 0; i < result.pois.length; i++) {
        final p = result.pois[i];
        buf.writeln('  ${i + 1}. ${p.name}');
        buf.writeln('     地址: ${p.address}');
        if (p.tel != null && p.tel!.isNotEmpty) buf.writeln('     电话: ${p.tel}');
        if (p.distance != null) buf.writeln('     距离: ${p.distance}米');
        buf.writeln('     坐标: ${p.location.lng}, ${p.location.lat}');
        if (p.type != null) buf.writeln('     类型: ${p.type}');
        if (p.typecode != null) buf.writeln('     类型码: ${p.typecode}');
      }

      // Publish to map
      final poisAction = ShowPoisAction(title: '搜索: $keywords', pois: result.pois);
      mapActionBus.value = poisAction;
      addToHistory(poisAction);
      mapActionPending.value = poisAction;

      return ToolResult(toolName: 'search_places', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'search_places', success: false, output: '', error: 'POI搜索失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'search_places', success: false, output: '', error: 'POI搜索失败: $e');
    }
  }

  // ── POI详情查询 ──
  Future<ToolResult> _amapPoiDetail(Map<String, dynamic> params) async {
    try {
      final poiId = params['poi_id'] as String?;
      if (poiId == null || poiId.isEmpty) {
        return const ToolResult(toolName: 'poi_detail', success: false, output: '', error: '缺少 poi_id 参数');
      }
      final client = await _getAmapClient();
      final detail = await client.getPoiDetail(poiId);

      if (detail == null) {
        return ToolResult(toolName: 'poi_detail', success: true, output: '未找到该POI的详细信息。');
      }

      final buf = StringBuffer();
      buf.writeln('【${detail.name}】');
      if (detail.address.isNotEmpty) buf.writeln('地址: ${detail.address}');
      if (detail.tel != null && detail.tel!.isNotEmpty) buf.writeln('电话: ${detail.tel}');
      if (detail.type != null && detail.type!.isNotEmpty) buf.writeln('类型: ${detail.type}');
      if (detail.typecode != null) buf.writeln('类型码: ${detail.typecode}');
      if (detail.province != null && detail.province!.isNotEmpty) buf.writeln('省份: ${detail.province}');
      if (detail.city != null && detail.city!.isNotEmpty) buf.writeln('城市: ${detail.city}');
      if (detail.district != null && detail.district!.isNotEmpty) buf.writeln('区域: ${detail.district}');
      if (detail.rating != null) buf.writeln('评分: ${detail.rating}');
      if (detail.openingHours != null && detail.openingHours!.isNotEmpty) buf.writeln('营业时间: ${detail.openingHours}');
      if (detail.businessArea != null && detail.businessArea!.isNotEmpty) buf.writeln('商圈: ${detail.businessArea}');
      if (detail.website != null && detail.website!.isNotEmpty) buf.writeln('网站: ${detail.website}');
      if (detail.email != null && detail.email!.isNotEmpty) buf.writeln('邮箱: ${detail.email}');
      buf.writeln('坐标: ${detail.location.lng}, ${detail.location.lat}');
      if (detail.photos != null && detail.photos!.isNotEmpty) {
        buf.writeln('图片: ${detail.photos!.length}张');
        for (int i = 0; i < detail.photos!.length && i < 3; i++) {
          buf.writeln('  ${detail.photos![i]}');
        }
      }

      return ToolResult(toolName: 'poi_detail', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'poi_detail', success: false, output: '', error: 'POI详情查询失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'poi_detail', success: false, output: '', error: 'POI详情查询失败: $e');
    }
  }

  // ── 周边搜索 ──
  Future<ToolResult> _amapSearchNearby(Map<String, dynamic> params) async {
    try {
      var lng = (params['lng'] as num?)?.toDouble();
      var lat = (params['lat'] as num?)?.toDouble();
      if (lng == null || lat == null) {
        // Auto-fetch current location
        try {
          final loc = await LocationClient().getCurrentPosition();
          lng = (loc['longitude'] as num?)?.toDouble();
          lat = (loc['latitude'] as num?)?.toDouble();
        } catch (_) {}
        if (lng == null || lat == null) {
          return const ToolResult(toolName: 'search_nearby', success: false, output: '', error: '缺少坐标参数，且无法获取当前设备位置');
        }
      }
      final radius = params['radius'] as int? ?? 1000;
      final keywords = params['keywords'] as String?;
      final sortrule = params['sortrule'] as String?;
      final region = params['region'] as String?;
      final cityLimit = params['city_limit'] == true;
      final showFieldsStr = params['show_fields'] as String?;
      final showFields = showFieldsStr?.split(',');
      final page = (params['page'] as num?)?.toInt() ?? 1;
      final pageSize = (params['page_size'] as num?)?.toInt() ?? 20;
      final client = await _getAmapClient();
      final result = await client.searchNearby(
        GeoPoint(lng, lat),
        radius,
        keywords: keywords,
        sortrule: sortrule,
        region: region,
        cityLimit: cityLimit,
        showFields: showFields,
        page: page,
        offset: pageSize,
      );

      if (result.pois.isEmpty) {
        return ToolResult(toolName: 'search_nearby', success: true,
            output: '在坐标 ($lng, $lat) 周边 $radius米 范围内未找到${keywords != null ? " \"$keywords\"" : ""}相关地点。');
      }

      final buf = StringBuffer();
      buf.writeln('周边搜索${keywords != null ? " \"$keywords\"" : ""} 结果（半径 $radius米，共 ${result.count} 条）:');
      for (int i = 0; i < result.pois.length; i++) {
        final p = result.pois[i];
        buf.writeln('  ${i + 1}. ${p.name}');
        buf.writeln('     地址: ${p.address}');
        if (p.distance != null) buf.writeln('     距离: ${p.distance}米');
        if (p.tel != null && p.tel!.isNotEmpty) buf.writeln('     电话: ${p.tel}');
        if (p.type != null) buf.writeln('     类型: ${p.type}');
        if (p.rating != null) buf.writeln('     评分: ${p.rating}');
      }

      // Publish to map
      final nearbyAction = ShowPoisAction(title: '周边: ${keywords ?? "附近"}', pois: result.pois);
      mapActionBus.value = nearbyAction;
      addToHistory(nearbyAction);
      mapActionPending.value = nearbyAction;

      return ToolResult(toolName: 'search_nearby', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'search_nearby', success: false, output: '', error: '周边搜索失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'search_nearby', success: false, output: '', error: '周边搜索失败: $e');
    }
  }

  // ── 驾车路线 ──
  Future<ToolResult> _amapDrivingRoute(Map<String, dynamic> params) async {
    try {
      final oLng = (params['origin_lng'] as num?)?.toDouble();
      final oLat = (params['origin_lat'] as num?)?.toDouble();
      final dLng = (params['dest_lng'] as num?)?.toDouble();
      final dLat = (params['dest_lat'] as num?)?.toDouble();
      if (oLng == null || oLat == null || dLng == null || dLat == null) {
        return const ToolResult(toolName: 'plan_driving_route', success: false, output: '', error: '缺少起终点坐标参数');
      }
      final strategy = params['strategy'] as int? ?? 0;
      final client = await _getAmapClient();
      final route = await client.drivingRoute(GeoPoint(oLng, oLat), GeoPoint(dLng, dLat), strategy: strategy);

      final buf = StringBuffer();
      buf.writeln('🚗 驾车路线:');
      buf.writeln('  距离: ${_formatDistance(route.distance)}');
      buf.writeln('  预计用时: ${route.duration}');
      if (route.taxiCost != null) buf.writeln('  预估费用: ${route.taxiCost}');
      if (route.steps != null && route.steps!.isNotEmpty) {
        buf.writeln('  路线步骤:');
        for (int i = 0; i < route.steps!.length; i++) {
          final s = route.steps![i];
          buf.writeln('    ${i + 1}. ${s.instruction} (${s.distance} / ${s.duration})');
        }
      }

      // Publish to map
      final drivingAction = ShowRouteAction(
        routeType: 'driving',
        origin: GeoPoint(oLng, oLat),
        destination: GeoPoint(dLng, dLat),
        distance: route.distance,
        duration: route.duration,
        polyline: route.polyline,
        steps: route.steps,
        taxiCost: route.taxiCost,
      );
      mapActionBus.value = drivingAction;
      addToHistory(drivingAction);
      mapActionPending.value = drivingAction;

      return ToolResult(toolName: 'plan_driving_route', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'plan_driving_route', success: false, output: '', error: '驾车路线规划失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'plan_driving_route', success: false, output: '', error: '驾车路线规划失败: $e');
    }
  }

  // ── 公交路线 ──
  Future<ToolResult> _amapTransitRoute(Map<String, dynamic> params) async {
    try {
      final oLng = (params['origin_lng'] as num?)?.toDouble();
      final oLat = (params['origin_lat'] as num?)?.toDouble();
      final dLng = (params['dest_lng'] as num?)?.toDouble();
      final dLat = (params['dest_lat'] as num?)?.toDouble();
      if (oLng == null || oLat == null || dLng == null || dLat == null) {
        return const ToolResult(toolName: 'plan_transit_route', success: false, output: '', error: '缺少起终点坐标参数');
      }
      final city = params['city'] as String?;
      final strategy = params['strategy'] as int? ?? 0;
      final client = await _getAmapClient();
      final routes = await client.transitRoute(GeoPoint(oLng, oLat), GeoPoint(dLng, dLat), city: city, strategy: strategy);

      if (routes.isEmpty) {
        return const ToolResult(toolName: 'plan_transit_route', success: true, output: '未找到公交/地铁路线方案。请检查起终点是否正确，或尝试其他出行方式。');
      }

      final buf = StringBuffer();
      buf.writeln('🚌 公交/地铁路线（共 ${routes.length} 条方案）:');
      for (int r = 0; r < routes.length; r++) {
        final route = routes[r];
        buf.writeln('');
        buf.writeln('═══ 方案 ${r + 1} ═══');
        buf.writeln('  总距离: ${_formatDistance(route.distance)}');
        buf.writeln('  总用时: ${route.duration}');
        if (route.cost != null && route.cost! > 0) buf.writeln('  费用: ¥${route.cost!.toStringAsFixed(1)}');
        if (route.taxiCost != null) buf.writeln('  打车参考价: ${route.taxiCost}');

        if (route.transitSegments != null) {
          buf.writeln('  换乘方案:');
          for (int s = 0; s < route.transitSegments!.length; s++) {
            final seg = route.transitSegments![s];
            final icon = seg.type == 'walk' ? '🚶' : seg.type == 'subway' ? '🚇' : '🚌';
            if (seg.type == 'walk') {
              buf.writeln('    $icon 步行 ${seg.distance} (${seg.duration})');
            } else {
              buf.writeln('    $icon ${seg.lineName ?? ""} (${seg.type == "subway" ? "地铁" : "公交"})');
              if (seg.departureStop != null) buf.writeln('        上车: ${seg.departureStop}');
              if (seg.arrivalStop != null) buf.writeln('        下车: ${seg.arrivalStop}');
              if (seg.stopCount > 0) buf.writeln('        经停: ${seg.stopCount} 站');
            }
          }
        }
      }

      // Publish first route to map (transit has no polyline)
      if (routes.isNotEmpty) {
        final first = routes.first;
        final transitAction = ShowRouteAction(
          routeType: 'transit',
          origin: GeoPoint(oLng, oLat),
          destination: GeoPoint(dLng, dLat),
          distance: first.distance,
          duration: first.duration,
          polyline: null,
          cost: first.cost,
          taxiCost: first.taxiCost,
        );
        mapActionBus.value = transitAction;
        addToHistory(transitAction);
        mapActionPending.value = transitAction;
      }

      return ToolResult(toolName: 'plan_transit_route', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'plan_transit_route', success: false, output: '', error: '公交路线规划失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'plan_transit_route', success: false, output: '', error: '公交路线规划失败: $e');
    }
  }

  // ── 步行路线 ──
  Future<ToolResult> _amapWalkingRoute(Map<String, dynamic> params) async {
    try {
      final oLng = (params['origin_lng'] as num?)?.toDouble();
      final oLat = (params['origin_lat'] as num?)?.toDouble();
      final dLng = (params['dest_lng'] as num?)?.toDouble();
      final dLat = (params['dest_lat'] as num?)?.toDouble();
      if (oLng == null || oLat == null || dLng == null || dLat == null) {
        return const ToolResult(toolName: 'plan_walking_route', success: false, output: '', error: '缺少起终点坐标参数');
      }
      final client = await _getAmapClient();
      final route = await client.walkingRoute(GeoPoint(oLng, oLat), GeoPoint(dLng, dLat));

      final buf = StringBuffer();
      buf.writeln('🚶 步行路线:');
      buf.writeln('  距离: ${_formatDistance(route.distance)}');
      buf.writeln('  预计用时: ${route.duration}');
      if (route.steps != null && route.steps!.isNotEmpty) {
        buf.writeln('  路线步骤:');
        for (int i = 0; i < route.steps!.length; i++) {
          final s = route.steps![i];
          buf.writeln('    ${i + 1}. ${s.instruction} (${s.distance})');
        }
      }

      // Publish to map
      final walkingAction = ShowRouteAction(
        routeType: 'walking',
        origin: GeoPoint(oLng, oLat),
        destination: GeoPoint(dLng, dLat),
        distance: route.distance,
        duration: route.duration,
        polyline: route.polyline,
        steps: route.steps,
      );
      mapActionBus.value = walkingAction;
      addToHistory(walkingAction);
      mapActionPending.value = walkingAction;

      return ToolResult(toolName: 'plan_walking_route', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'plan_walking_route', success: false, output: '', error: '步行路线规划失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'plan_walking_route', success: false, output: '', error: '步行路线规划失败: $e');
    }
  }

  // ── 骑行路线 ──
  Future<ToolResult> _amapCyclingRoute(Map<String, dynamic> params) async {
    try {
      final oLng = (params['origin_lng'] as num?)?.toDouble();
      final oLat = (params['origin_lat'] as num?)?.toDouble();
      final dLng = (params['dest_lng'] as num?)?.toDouble();
      final dLat = (params['dest_lat'] as num?)?.toDouble();
      if (oLng == null || oLat == null || dLng == null || dLat == null) {
        return const ToolResult(toolName: 'plan_cycling_route', success: false, output: '', error: '缺少起终点坐标参数');
      }
      final client = await _getAmapClient();
      final route = await client.cyclingRoute(GeoPoint(oLng, oLat), GeoPoint(dLng, dLat));

      final buf = StringBuffer();
      buf.writeln('🚴 骑行路线:');
      buf.writeln('  距离: ${_formatDistance(route.distance)}');
      buf.writeln('  预计用时: ${route.duration}');
      if (route.steps != null && route.steps!.isNotEmpty) {
        buf.writeln('  路线步骤:');
        for (int i = 0; i < route.steps!.length; i++) {
          final s = route.steps![i];
          buf.writeln('    ${i + 1}. ${s.instruction} (${s.distance})');
        }
      }

      // Publish to map (cycling v4 API may not return polyline)
      final cyclingAction = ShowRouteAction(
        routeType: 'cycling',
        origin: GeoPoint(oLng, oLat),
        destination: GeoPoint(dLng, dLat),
        distance: route.distance,
        duration: route.duration,
        polyline: route.polyline,
        steps: route.steps,
      );
      mapActionBus.value = cyclingAction;
      addToHistory(cyclingAction);
      mapActionPending.value = cyclingAction;

      return ToolResult(toolName: 'plan_cycling_route', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'plan_cycling_route', success: false, output: '', error: '骑行路线规划失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'plan_cycling_route', success: false, output: '', error: '骑行路线规划失败: $e');
    }
  }

  // ── 电动车路线 ──
  Future<ToolResult> _amapElectrobikeRoute(Map<String, dynamic> params) async {
    try {
      final oLng = (params['origin_lng'] as num?)?.toDouble();
      final oLat = (params['origin_lat'] as num?)?.toDouble();
      final dLng = (params['dest_lng'] as num?)?.toDouble();
      final dLat = (params['dest_lat'] as num?)?.toDouble();
      if (oLng == null || oLat == null || dLng == null || dLat == null) {
        return const ToolResult(toolName: 'plan_electrobike_route', success: false, output: '', error: '缺少起终点坐标参数');
      }
      final client = await _getAmapClient();
      final route = await client.electrobikeRoute(GeoPoint(oLng, oLat), GeoPoint(dLng, dLat));

      final buf = StringBuffer();
      buf.writeln('🛵 电动车路线:');
      buf.writeln('  距离: ${_formatDistance(route.distance)}');
      buf.writeln('  预计用时: ${route.duration}');
      if (route.steps != null && route.steps!.isNotEmpty) {
        buf.writeln('  路线步骤:');
        for (int i = 0; i < route.steps!.length; i++) {
          final s = route.steps![i];
          buf.writeln('    ${i + 1}. ${s.instruction} (${s.distance})');
        }
      }

      final electrobikeAction = ShowRouteAction(
        routeType: 'electrobike',
        origin: GeoPoint(oLng, oLat),
        destination: GeoPoint(dLng, dLat),
        distance: route.distance,
        duration: route.duration,
        polyline: route.polyline,
        steps: route.steps,
      );
      mapActionBus.value = electrobikeAction;
      addToHistory(electrobikeAction);
      mapActionPending.value = electrobikeAction;

      return ToolResult(toolName: 'plan_electrobike_route', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'plan_electrobike_route', success: false, output: '', error: '电动车路线规划失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'plan_electrobike_route', success: false, output: '', error: '电动车路线规划失败: $e');
    }
  }

  // ── 实时公交到站 ──
  Future<ToolResult> _amapBusArrival(Map<String, dynamic> params) async {
    try {
      final city = params['city'] as String?;
      final stopName = params['stop_name'] as String?;
      if (city == null || city.isEmpty || stopName == null || stopName.isEmpty) {
        return const ToolResult(toolName: 'get_bus_arrival', success: false, output: '', error: '缺少 city/stop_name 参数');
      }
      final lineName = params['line_name'] as String?;
      final client = await _getAmapClient();
      final arrivals = await client.getBusArrival(city, stopName, busName: lineName);

      if (arrivals.isEmpty) {
        return ToolResult(toolName: 'get_bus_arrival', success: true,
            output: '未查询到 "$stopName" 的实时公交信息。可能原因：该站点不存在、该城市不支持实时数据、无经过线路。');
      }

      final buf = StringBuffer();
      buf.writeln('🚏 公交实时到站 - $stopName ($city):');
      for (final a in arrivals) {
        buf.writeln('');
        buf.writeln('  ${a.busName} (往 ${a.direction}):');
        for (final l in a.lines) {
          buf.write('    ➤ ${l.name}');
          if (l.etaText != null) {
            buf.write(' — ${l.etaText}');
          } else if (l.etaSeconds != null) {
            final mins = l.etaSeconds! ~/ 60;
            buf.write(' — 约$mins分钟后到达');
          }
          if (l.distanceMeters != null) buf.write(' (距本站 ${l.distanceMeters} 米)');
          if (l.busCount != null && l.busCount! > 0) buf.write(' [${l.busCount} 辆在途]');
          buf.writeln();
        }
      }
      return ToolResult(toolName: 'get_bus_arrival', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'get_bus_arrival', success: false, output: '', error: '公交到站查询失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'get_bus_arrival', success: false, output: '', error: '公交到站查询失败: $e');
    }
  }

  // ── 公交站 ID 查询 ──
  Future<ToolResult> _amapBusStopById(Map<String, dynamic> params) async {
    try {
      final stopId = params['stop_id'] as String?;
      if (stopId == null || stopId.isEmpty) {
        return const ToolResult(toolName: 'bus_stop_by_id', success: false, output: '', error: '缺少 stop_id 参数');
      }
      final extensions = params['extensions'] as String?;
      final client = await _getAmapClient();
      final stop = await client.getBusStopById(stopId, extensions: extensions);
      if (stop == null) {
        return ToolResult(toolName: 'bus_stop_by_id', success: true, output: '未找到该公交站信息。');
      }
      final buf = StringBuffer();
      buf.writeln('🚏 公交站信息 - ${stop.name}:');
      buf.writeln('  ID: ${stop.id}');
      buf.writeln('  坐标: ${stop.location.lng}, ${stop.location.lat}');
      if (stop.adcode != null) buf.writeln('  行政区划: ${stop.adcode}');
      if (stop.citycode != null) buf.writeln('  城市码: ${stop.citycode}');
      if (stop.buslines != null && stop.buslines!.isNotEmpty) {
        buf.writeln('  途经线路 (${stop.buslines!.length} 条):');
        for (final line in stop.buslines!) {
          buf.writeln('    • ${line.name} (${line.startStop} → ${line.endStop})');
        }
      }
      return ToolResult(toolName: 'bus_stop_by_id', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'bus_stop_by_id', success: false, output: '', error: '公交站查询失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'bus_stop_by_id', success: false, output: '', error: '公交站查询失败: $e');
    }
  }

  // ── 公交站关键字查询 ──
  Future<ToolResult> _amapSearchBusStop(Map<String, dynamic> params) async {
    try {
      final keywords = params['keywords'] as String?;
      if (keywords == null || keywords.isEmpty) {
        return const ToolResult(toolName: 'search_bus_stop', success: false, output: '', error: '缺少 keywords 参数');
      }
      final city = params['city'] as String?;
      final extensions = params['extensions'] as String?;
      final page = (params['page'] as num?)?.toInt() ?? 1;
      final offset = (params['offset'] as num?)?.toInt() ?? 20;
      final client = await _getAmapClient();
      final stops = await client.searchBusStop(keywords, city: city, page: page, offset: offset, extensions: extensions);
      if (stops.isEmpty) {
        return ToolResult(toolName: 'search_bus_stop', success: true, output: '未找到 "$keywords" 相关的公交站。');
      }
      final buf = StringBuffer();
      buf.writeln('🚌 公交站搜索 "$keywords" 结果 (共 ${stops.length} 条):');
      for (int i = 0; i < stops.length; i++) {
        final s = stops[i];
        buf.writeln('  ${i + 1}. ${s.name}');
        buf.writeln('     坐标: ${s.location.lng}, ${s.location.lat}');
        if (s.buslines != null && s.buslines!.isNotEmpty) {
          buf.writeln('     途经: ${s.buslines!.map((l) => l.name).join(', ')}');
        }
      }
      return ToolResult(toolName: 'search_bus_stop', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'search_bus_stop', success: false, output: '', error: '公交站搜索失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'search_bus_stop', success: false, output: '', error: '公交站搜索失败: $e');
    }
  }

  // ── 公交路线 ID 查询 ──
  Future<ToolResult> _amapBusLineById(Map<String, dynamic> params) async {
    try {
      final lineId = params['line_id'] as String?;
      if (lineId == null || lineId.isEmpty) {
        return const ToolResult(toolName: 'bus_line_by_id', success: false, output: '', error: '缺少 line_id 参数');
      }
      final extensions = params['extensions'] as String?;
      final client = await _getAmapClient();
      final line = await client.getBusLineById(lineId, extensions: extensions);
      if (line == null) {
        return ToolResult(toolName: 'bus_line_by_id', success: true, output: '未找到该公交线路信息。');
      }
      final buf = StringBuffer();
      buf.writeln('🚌 公交线路 - ${line.name}:');
      buf.writeln('  类型: ${line.type}');
      buf.writeln('  区间: ${line.startStop} → ${line.endStop}');
      if (line.startTime != null && line.endTime != null) buf.writeln('  运营时间: ${line.startTime} - ${line.endTime}');
      if (line.distance != null) buf.writeln('  全程距离: ${line.distance} 公里');
      if (line.basicPrice != null && line.totalPrice != null) buf.writeln('  票价: ¥${line.basicPrice} - ¥${line.totalPrice}');
      if (line.company != null) buf.writeln('  所属公司: ${line.company}');
      if (line.loop != null) buf.writeln('  环线: ${line.loop == 1 ? "是" : "否"}');
      buf.writeln('  坐标串: ${line.polyline}');
      if (line.busstops != null && line.busstops!.isNotEmpty) {
        buf.writeln('  途经站点 (${line.busstops!.length} 站):');
        for (final st in line.busstops!) {
          buf.writeln('    ${st.sequence}. ${st.name}');
        }
      }
      return ToolResult(toolName: 'bus_line_by_id', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'bus_line_by_id', success: false, output: '', error: '公交线路查询失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'bus_line_by_id', success: false, output: '', error: '公交线路查询失败: $e');
    }
  }

  // ── 公交路线关键字查询 ──
  Future<ToolResult> _amapSearchBusLine(Map<String, dynamic> params) async {
    try {
      final keywords = params['keywords'] as String?;
      if (keywords == null || keywords.isEmpty) {
        return const ToolResult(toolName: 'search_bus_line', success: false, output: '', error: '缺少 keywords 参数');
      }
      final city = params['city'] as String?;
      if (city == null || city.isEmpty) {
        return const ToolResult(toolName: 'search_bus_line', success: false, output: '', error: '缺少 city 参数');
      }
      final extensions = params['extensions'] as String?;
      final page = (params['page'] as num?)?.toInt() ?? 1;
      final offset = (params['offset'] as num?)?.toInt() ?? 20;
      final client = await _getAmapClient();
      final lines = await client.searchBusLine(keywords, city: city, page: page, offset: offset, extensions: extensions);
      if (lines.isEmpty) {
        return ToolResult(toolName: 'search_bus_line', success: true, output: '未找到 "$keywords" 相关的公交线路。');
      }
      final buf = StringBuffer();
      buf.writeln('🚌 公交线路搜索 "$keywords" 结果 (共 ${lines.length} 条):');
      for (int i = 0; i < lines.length; i++) {
        final l = lines[i];
        buf.writeln('  ${i + 1}. ${l.name}');
        buf.writeln('     类型: ${l.type} | ${l.startStop} → ${l.endStop}');
        if (l.startTime != null && l.endTime != null) buf.writeln('     运营: ${l.startTime}-${l.endTime}');
        if (l.distance != null) buf.writeln('     全程: ${l.distance}公里');
      }
      return ToolResult(toolName: 'search_bus_line', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'search_bus_line', success: false, output: '', error: '公交线路搜索失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'search_bus_line', success: false, output: '', error: '公交线路搜索失败: $e');
    }
  }

  // ── 交通路况 (圆形/线路/矩形) ──
  Future<ToolResult> _amapTrafficStatus(Map<String, dynamic> params) async {
    try {
      final type = params['type'] as String? ?? 'circle';
      final level = params['level'] as int? ?? 6;
      final allExtensions = params['extensions'] != 'base';
      final client = await _getAmapClient();

      TrafficInfo? status;

      if (type == 'road') {
        // 指定线路交通态势
        final roadName = params['road_name'] as String?;
        final adcode = params['adcode'] as String?;
        if (roadName == null || roadName.isEmpty) {
          return const ToolResult(toolName: 'get_traffic_status', success: false, output: '', error: '缺少 road_name 参数');
        }
        if (adcode == null || adcode.isEmpty) {
          return const ToolResult(toolName: 'get_traffic_status', success: false, output: '', error: '缺少 adcode 参数');
        }
        status = await client.getRoadTrafficStatus(
          roadName: roadName,
          adcode: adcode,
          level: level,
          allExtensions: allExtensions,
        );
      } else if (type == 'rectangle') {
        // 矩形区域交通态势
        final swLng = (params['sw_lng'] as num?)?.toDouble();
        final swLat = (params['sw_lat'] as num?)?.toDouble();
        final neLng = (params['ne_lng'] as num?)?.toDouble();
        final neLat = (params['ne_lat'] as num?)?.toDouble();
        if (swLng == null || swLat == null || neLng == null || neLat == null) {
          return const ToolResult(toolName: 'get_traffic_status', success: false, output: '', error: '缺少矩形坐标参数 (sw_lng/sw_lat/ne_lng/ne_lat)');
        }
        status = await client.getRectangleTrafficStatus(
          southwest: GeoPoint(swLng, swLat),
          northeast: GeoPoint(neLng, neLat),
          level: level,
          allExtensions: allExtensions,
        );
      } else {
        // 圆形区域交通态势
        var lng = (params['lng'] as num?)?.toDouble();
        var lat = (params['lat'] as num?)?.toDouble();
        if (lng == null || lat == null) {
          try {
            final loc = await LocationClient().getCurrentPosition();
            lng = (loc['longitude'] as num?)?.toDouble();
            lat = (loc['latitude'] as num?)?.toDouble();
          } catch (_) {}
          if (lng == null || lat == null) {
            return const ToolResult(toolName: 'get_traffic_status', success: false, output: '', error: '缺少坐标参数，且无法获取当前设备位置');
          }
        }
        final radius = params['radius'] as int? ?? 1000;
        status = await client.getTrafficStatus(
          GeoPoint(lng, lat),
          radius: radius,
          level: level,
          allExtensions: allExtensions,
        );
      }

      if (status == null) {
        return const ToolResult(toolName: 'get_traffic_status', success: true, output: '未获取到该位置的交通态势数据。');
      }

      final emoji = {'0': '❓', '1': '🟢', '2': '🟡', '3': '🟠', '4': '🔴'};
      final labels = {'0': '未知', '1': '畅通', '2': '缓行', '3': '拥堵', '4': '严重拥堵'};
      final buf = StringBuffer();
      buf.writeln('🚥 交通态势:');
      buf.writeln('  ${emoji[status.status] ?? "❓"} ${labels[status.status] ?? status.description}');
      buf.writeln('  ${status.description}');
      if (status.expedite != null) {
        buf.writeln('  📊 畅通 ${status.expedite!.toStringAsFixed(1)}% | 缓行 ${status.congested?.toStringAsFixed(1) ?? "0"}% | 拥堵 ${status.blocked?.toStringAsFixed(1) ?? "0"}%');
      }
      if (status.roads != null && status.roads!.isNotEmpty) {
        buf.writeln('  道路详情 (${status.roads!.length}条):');
        for (final r in status.roads!) {
          buf.writeln('  • ${r.name} [${labels[r.status] ?? r.status}] ${r.speed}km/h ${r.direction}');
        }
      }

      // 收集道路列表用于地图渲染
      final roadItems = <TrafficRoadItem>[];
      if (status.roads != null && status.roads!.isNotEmpty) {
        for (final r in status.roads!) {
          roadItems.add(TrafficRoadItem(
            name: r.name,
            status: r.status,
            direction: r.direction,
            speed: r.speed,
            polyline: r.polyline,
          ));
        }
      }

      // 推送地图交通态势
      if (roadItems.isNotEmpty) {
        final trafficAction = ShowTrafficRoadsAction(
          type: type,
          status: status.status,
          description: status.description,
          expedite: status.expedite,
          congested: status.congested,
          blocked: status.blocked,
          roads: roadItems,
        );
        mapActionBus.value = trafficAction;
        addToHistory(trafficAction);
        mapActionPending.value = trafficAction;
      }

      return ToolResult(toolName: 'get_traffic_status', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'get_traffic_status', success: false, output: '', error: '路况查询失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'get_traffic_status', success: false, output: '', error: '路况查询失败: $e');
    }
  }

  // ── 未来路径规划 (高级/企业) ──
  Future<ToolResult> _amapFutureRoute(Map<String, dynamic> params) async {
    try {
      final oLng = (params['origin_lng'] as num?)?.toDouble();
      final oLat = (params['origin_lat'] as num?)?.toDouble();
      final dLng = (params['dest_lng'] as num?)?.toDouble();
      final dLat = (params['dest_lat'] as num?)?.toDouble();
      if (oLng == null || oLat == null || dLng == null || dLat == null) {
        return const ToolResult(toolName: 'future_route', success: false, output: '', error: '缺少起终点坐标参数');
      }
      final firstTime = params['first_time'] as int?;
      if (firstTime == null) {
        return const ToolResult(toolName: 'future_route', success: false, output: '', error: '缺少 first_time 参数（Unix时间戳秒）');
      }
      final interval = params['interval'] as int? ?? 60;
      final count = params['count'] as int? ?? 10;

      final client = await _getAmapClient();
      final result = await client.getFutureRoute(
        origin: GeoPoint(oLng, oLat),
        destination: GeoPoint(dLng, dLat),
        firstTime: firstTime,
        interval: interval,
        count: count > 48 ? 48 : (count < 1 ? 1 : count),
        strategy: params['strategy'] as int? ?? 1,
        province: params['province'] as String?,
        number: params['number'] as String?,
        carType: params['car_type'] as int? ?? 0,
      );

      if (result.paths.isEmpty) {
        return ToolResult(toolName: 'future_route', success: true, output: '未找到符合条件的路线。');
      }

      final buf = StringBuffer();
      buf.writeln('🚗 未来路径规划 (${result.paths.length}条路线):');
      for (int i = 0; i < result.paths.length; i++) {
        final path = result.paths[i];
        buf.writeln('路线${i + 1}: ${(path.distance / 1000).toStringAsFixed(2)}公里 红绿灯${path.trafficLights}个');
        if (path.steps.isNotEmpty) {
          buf.writeln('  首段: ${path.steps.first.road} ${path.steps.first.distance}米');
        }
        // 显示第一个时间段的预览
        if (path.steps.isNotEmpty && path.steps.first.timeInfos != null && path.steps.first.timeInfos!.isNotEmpty) {
          final ti = path.steps.first.timeInfos!.first;
          if (ti.elements.isNotEmpty) {
            final el = ti.elements.first;
            buf.writeln('  出发 ${ti.starttime}: 预计${el.duration}分钟 收费${el.tolls}元 ${el.restriction == 0 ? "不限行" : "⚠️限行"}');
          }
        }
      }
      buf.writeln('\n💡 提示：此接口为企业高级服务，请确保已申请相应权限。');

      // 推送地图未来路线（取第一时间段的路线）
      final pathItems = <FutureRoutePathItem>[];
      for (int i = 0; i < result.paths.length; i++) {
        final path = result.paths[i];
        String depTime = '';
        int duration = 0;
        double tolls = 0;
        int restriction = 0;
        String? polyline;

        // 从第一时间信息获取
        for (final step in path.steps) {
          if (step.timeInfos != null && step.timeInfos!.isNotEmpty) {
            final ti = step.timeInfos!.first;
            depTime = ti.starttime;
            if (ti.elements.isNotEmpty) {
              final el = ti.elements.first;
              duration = el.duration;
              tolls = el.tolls;
              restriction = el.restriction;
            }
            break;
          }
        }

        // 合并所有 step 的 polyline
        if (path.steps.isNotEmpty) {
          final parts = <String>[];
          for (final s in path.steps) {
            if (s.polyline != null && s.polyline!.isNotEmpty) parts.add(s.polyline!);
          }
          if (parts.isNotEmpty) polyline = parts.join(';');
        }

        pathItems.add(FutureRoutePathItem(
          departureTime: depTime,
          duration: duration,
          tolls: tolls,
          restriction: restriction,
          polyline: polyline,
        ));
      }

      final futureAction = ShowFutureRouteAction(
        origin: GeoPoint(oLng, oLat),
        destination: GeoPoint(dLng, dLat),
        paths: pathItems,
      );
      mapActionBus.value = futureAction;
      addToHistory(futureAction);
      mapActionPending.value = futureAction;

      return ToolResult(toolName: 'future_route', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'future_route', success: false, output: '', error: '未来路径规划失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'future_route', success: false, output: '', error: '未来路径规划失败: $e');
    }
  }

  // ── 行政区划 ──
  Future<ToolResult> _amapDistrictInfo(Map<String, dynamic> params) async {
    try {
      final keywords = params['keywords'] as String?;
      if (keywords == null || keywords.isEmpty) {
        return const ToolResult(toolName: 'get_district_info', success: false, output: '', error: '缺少 keywords 参数');
      }
      final subdistrict = params['subdistrict'] as int? ?? 0;
      final client = await _getAmapClient();
      final districts = await client.getDistricts(keywords, subdistrict: subdistrict);

      if (districts.isEmpty) {
        return ToolResult(toolName: 'get_district_info', success: true, output: '未找到 "$keywords" 的行政区划信息。');
      }

      final buf = StringBuffer();
      for (final d in districts) {
        buf.writeln('${d.name} (${d.level})');
        buf.writeln('  adcode: ${d.adcode}');
        if (d.center != null) buf.writeln('  中心坐标: ${d.center!.lng}, ${d.center!.lat}');
        if (d.children != null && d.children!.isNotEmpty) {
          for (final c in d.children!) {
            buf.writeln('  ├─ ${c.name} (adcode: ${c.adcode})');
            if (c.center != null) buf.writeln('  │  中心: ${c.center!.lng}, ${c.center!.lat}');
          }
        }
      }
      return ToolResult(toolName: 'get_district_info', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'get_district_info', success: false, output: '', error: '行政区划查询失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'get_district_info', success: false, output: '', error: '行政区划查询失败: $e');
    }
  }

  // ── 交通事件查询 ──
  Future<ToolResult> _amapTrafficEvents(Map<String, dynamic> params) async {
    try {
      final adcode = params['adcode'] as String?;
      if (adcode == null || adcode.isEmpty) {
        return const ToolResult(toolName: 'get_traffic_events', success: false, output: '', error: '缺少 adcode 参数');
      }
      final client = await _getAmapClient();
      final events = await client.getTrafficEvents(
        adcode: adcode,
        clientKey: params['client_key'] as String?,
        eventType: params['event_type'] as String?,
        isExpressway: params['is_expressway'] as bool? ?? false,
      );

      if (events.isEmpty) {
        return ToolResult(toolName: 'get_traffic_events', success: true, output: '该区域暂无交通事件。');
      }

      final buf = StringBuffer();
      buf.writeln('🚧 交通事件 (${adcode}) 共${events.length}条:');
      final eventItems = <TrafficEventItem>[];
      for (final e in events) {
        buf.writeln('• ${e.eventType}: ${e.description}');
        buf.writeln('  路段: ${e.roadName} ${e.direction}');
        if (e.delayTime != null) buf.writeln('  预计延时: ${e.delayTime}');
        if (e.startTime.isNotEmpty) buf.writeln('  时间: ${e.startTime} ~ ${e.endTime}');
        if (e.lat != null && e.lng != null) buf.writeln('  坐标: ${e.lng}, ${e.lat}');
        buf.writeln();
        if (e.lat != null && e.lng != null) {
          eventItems.add(TrafficEventItem(
            id: e.id,
            eventType: e.eventType,
            description: e.description,
            roadName: e.roadName,
            direction: e.direction,
            location: GeoPoint(e.lng!, e.lat!),
          ));
        }
      }

      // 推送地图标注
      if (eventItems.isNotEmpty) {
        final trafficEventsAction = ShowTrafficEventsAction(adcode: adcode, events: eventItems);
        mapActionBus.value = trafficEventsAction;
        addToHistory(trafficEventsAction);
        mapActionPending.value = trafficEventsAction;
      }

      return ToolResult(toolName: 'get_traffic_events', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'get_traffic_events', success: false, output: '', error: '交通事件查询失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'get_traffic_events', success: false, output: '', error: '交通事件查询失败: $e');
    }
  }

  // ── 轨迹纠偏 ──
  Future<ToolResult> _amapGrasproad(Map<String, dynamic> params) async {
    try {
      final pointsRaw = params['points'] as List<dynamic>?;
      if (pointsRaw == null || pointsRaw.isEmpty) {
        return const ToolResult(toolName: 'grasproad', success: false, output: '', error: '缺少 points 参数');
      }
      final points = pointsRaw.map((p) {
        return GrasproadPoint(
          lng: (p['lng'] as num).toDouble(),
          lat: (p['lat'] as num).toDouble(),
          speed: (p['speed'] as num).toDouble(),
          angle: (p['angle'] as num).toDouble(),
          timestamp: (p['timestamp'] as num).toInt(),
        );
      }).toList();

      final client = await _getAmapClient();
      final result = await client.grasproad(points);

      if (result.errcode != null && result.errcode != 0) {
        return ToolResult(toolName: 'grasproad', success: false, output: '',
            error: '轨迹纠偏失败: ${result.errmsg ?? "errcode=${result.errcode}"}');
      }

      final buf = StringBuffer();
      buf.writeln('🛣️ 轨迹纠偏结果:');
      buf.writeln('  纠偏后总距离: ${(result.distance / 1000).toStringAsFixed(2)} 公里');
      buf.writeln('  坐标点数: ${result.points.length}');
      if (result.points.isNotEmpty) {
        buf.writeln('  起点: ${result.points.first.lng.toStringAsFixed(6)}, ${result.points.first.lat.toStringAsFixed(6)}');
        buf.writeln('  终点: ${result.points.last.lng.toStringAsFixed(6)}, ${result.points.last.lat.toStringAsFixed(6)}');
      }

      // 推送地图轨迹纠偏结果
      final grasproadAction = ShowGrasproadAction(distance: result.distance, points: result.points);
      mapActionBus.value = grasproadAction;
      addToHistory(grasproadAction);
      mapActionPending.value = grasproadAction;

      return ToolResult(toolName: 'grasproad', success: true, output: buf.toString());
    } on AmapException catch (e) {
      return ToolResult(toolName: 'grasproad', success: false, output: '', error: '轨迹纠偏失败: $e');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'grasproad', success: false, output: '', error: '轨迹纠偏失败: $e');
    }
  }

  // ── 静态地图 ──
  Future<ToolResult> _staticMap(Map<String, dynamic> params) async {
    final lng = (params['lng'] as num?)?.toDouble();
    final lat = (params['lat'] as num?)?.toDouble();
    if (lng == null || lat == null) {
      return ToolResult(toolName: 'static_map', success: false, output: '', error: '缺少 lng/lat 参数');
    }
    try {
      final repo = SettingsRepository();
      final key = await repo.getAmapApiKey();
      if (key.isEmpty) return ToolResult(toolName: 'static_map', success: false, output: '', error: '请先配置高德 API Key');
      final client = AmapClient(apiKey: key);

      // 解析标注 markers
      List<StaticMapMarker>? markers;
      if (params['markers'] != null) {
        markers = (params['markers'] as List<dynamic>).map((m) {
          final points = (m['points'] as List<dynamic>).map((p) => GeoPoint(
            (p['lng'] as num).toDouble(),
            (p['lat'] as num).toDouble(),
          )).toList();
          return StaticMapMarker(
            size: m['size'] as String? ?? 'mid',
            color: m['color'] != null ? (m['color'] as num).toInt() : null,
            label: m['label'] as String?,
            iconUrl: m['iconUrl'] as String?,
            points: points,
          );
        }).toList();
      }

      // 解析文字标签 labels
      List<StaticMapLabel>? labels;
      if (params['labels'] != null) {
        labels = (params['labels'] as List<dynamic>).map((l) {
          final points = (l['points'] as List<dynamic>).map((p) => GeoPoint(
            (p['lng'] as num).toDouble(),
            (p['lat'] as num).toDouble(),
          )).toList();
          return StaticMapLabel(
            content: l['content'] as String,
            font: l['font'] as int? ?? 0,
            bold: l['bold'] as bool? ?? false,
            fontSize: l['fontSize'] as int? ?? 10,
            fontColor: l['fontColor'] != null ? (l['fontColor'] as num).toInt() : 0xFFFFFF,
            background: l['background'] != null ? (l['background'] as num).toInt() : 0x5288d8,
            points: points,
          );
        }).toList();
      }

      // 解析折线/多边形 paths
      List<StaticMapPath>? paths;
      if (params['paths'] != null) {
        paths = (params['paths'] as List<dynamic>).map((p) {
          final points = (p['points'] as List<dynamic>).map((pt) => GeoPoint(
            (pt['lng'] as num).toDouble(),
            (pt['lat'] as num).toDouble(),
          )).toList();
          return StaticMapPath(
            weight: p['weight'] as int? ?? 5,
            color: p['color'] != null ? (p['color'] as num).toInt() : 0x0000FF,
            transparency: p['transparency'] != null ? (p['transparency'] as num).toDouble() : 1.0,
            fillColor: p['fillColor'] != null ? (p['fillColor'] as num).toInt() : null,
            fillTransparency: p['fillTransparency'] != null ? (p['fillTransparency'] as num).toDouble() : 0.5,
            points: points,
          );
        }).toList();
      }

      final url = client.staticMapUrl(
        center: GeoPoint(lng, lat),
        zoom: (params['zoom'] as num?)?.toInt() ?? 14,
        width: (params['width'] as num?)?.toInt() ?? 600,
        height: (params['height'] as num?)?.toInt() ?? 400,
        scale: (params['scale'] as num?)?.toInt() ?? 1,
        traffic: params['traffic'] == true,
        markers: markers,
        labels: labels,
        paths: paths,
      );
      return ToolResult(toolName: 'static_map', success: true, output: '![]($url)\n\n静态地图已生成，可复制链接查看。');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'static_map', success: false, output: '', error: '静态地图生成失败: $e');
    }
  }

  // ── 距离计算 ──
  Future<ToolResult> _distanceCalc(Map<String, dynamic> params) async {
    final oLng = (params['origin_lng'] as num?)?.toDouble();
    final oLat = (params['origin_lat'] as num?)?.toDouble();
    final dLng = (params['dest_lng'] as num?)?.toDouble();
    final dLat = (params['dest_lat'] as num?)?.toDouble();
    if (oLng == null || oLat == null || dLng == null || dLat == null) {
      return ToolResult(toolName: 'distance_calc', success: false, output: '', error: '缺少起终点坐标');
    }
    // Haversine formula
    const r = 6371000.0;
    final dLatRad = (dLat - oLat) * pi / 180.0;
    final dLngRad = (dLng - oLng) * pi / 180.0;
    final a = sin(dLatRad / 2) * sin(dLatRad / 2) +
        cos(oLat * pi / 180.0) * cos(dLat * pi / 180.0) *
            sin(dLngRad / 2) * sin(dLngRad / 2);
    final c = 2 * atan2(sqrt(a), sqrt(1 - a));
    final distance = r * c;
    final km = (distance / 1000).toStringAsFixed(2);
    return ToolResult(toolName: 'distance_calc', success: true,
        output: '两点直线距离: ${distance.toInt()} 米 (约 $km 公里)');
  }

  // ── 地图截图 ──
  Future<ToolResult> _mapScreenshotTool(Map<String, dynamic> params) async {
    // 触发 MapPage 执行截图
    _ref?.read(mapScreenshotRequestProvider.notifier).state =
        DateTime.now().millisecondsSinceEpoch.toString();

    // 等待截图结果（MapPage 会通过 onScreenshotComplete 回调传入路径）
    // 使用 Completer 将同步回调转换为异步 Future
    final completer = Completer<String?>();
    String? pendingResult;
    onScreenshotComplete = (result) {
      pendingResult = result;
      if (!completer.isCompleted) completer.complete(result);
    };
    try {
      final result = await completer.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () => pendingResult,
      );
      if (result != null && result.isNotEmpty) {
        return ToolResult(
          toolName: 'map_screenshot',
          success: true,
          output: '地图截图已保存: $result',
        );
      }
      return ToolResult(
        toolName: 'map_screenshot',
        success: true,
        output: '截图已完成，请在地图页面查看。',
      );
    } finally {
      onScreenshotComplete = null;
    }
  }

  // ── 坐标转换 ──
  Future<ToolResult> _coordinateConverter(Map<String, dynamic> params) async {
    final lng = (params['lng'] as num?)?.toDouble();
    final lat = (params['lat'] as num?)?.toDouble();
    final type = params['type'] as String? ?? 'gps2gcj';
    if (lng == null || lat == null) {
      return ToolResult(toolName: 'coordinate_converter', success: false, output: '', error: '缺少 lng/lat 参数');
    }
    double outLng, outLat;
    if (type == 'gps2gcj') {
      final r = _wgs84ToGcj02(lng, lat);
      outLng = r.$1; outLat = r.$2;
    } else {
      final r = _gcj02ToWgs84(lng, lat);
      outLng = r.$1; outLat = r.$2;
    }
    return ToolResult(toolName: 'coordinate_converter', success: true,
        output: '坐标转换 ($type):\n- 原始: $lng, $lat\n- 结果: $outLng, $outLat');
  }

  // GCJ-02 ↔ WGS-84 conversion
  static (double, double) _wgs84ToGcj02(double lng, double lat) {
    const pi = 3.141592653589793;
    const a = 6378245.0;
    const ee = 0.00669342162296594323;
    double dLat = _transformLat(lng - 105.0, lat - 35.0);
    double dLng = _transformLng(lng - 105.0, lat - 35.0);
    double radLat = lat / 180.0 * pi;
    double magic = sin(radLat);
    magic = 1 - ee * magic * magic;
    double sqrtMagic = sqrt(magic);
    dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * pi);
    dLng = (dLng * 180.0) / (a / sqrtMagic * cos(radLat) * pi);
    return (lng + dLng, lat + dLat);
  }

  static (double, double) _gcj02ToWgs84(double lng, double lat) {
    final gcj = _wgs84ToGcj02(lng, lat);
    return (lng * 2 - gcj.$1, lat * 2 - gcj.$2);
  }

  static double _transformLat(double x, double y) {
    const pi = 3.141592653589793;
    double ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(x.abs());
    ret += (20.0 * sin(6.0 * x * pi) + 20.0 * sin(2.0 * x * pi)) * 2.0 / 3.0;
    ret += (20.0 * sin(y * pi) + 40.0 * sin(y / 3.0 * pi)) * 2.0 / 3.0;
    ret += (160.0 * sin(y / 12.0 * pi) + 320.0 * sin(y * pi / 30.0)) * 2.0 / 3.0;
    return ret;
  }

  static double _transformLng(double x, double y) {
    const pi = 3.141592653589793;
    double ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(x.abs());
    ret += (20.0 * sin(6.0 * x * pi) + 20.0 * sin(2.0 * x * pi)) * 2.0 / 3.0;
    ret += (20.0 * sin(x * pi) + 40.0 * sin(x / 3.0 * pi)) * 2.0 / 3.0;
    ret += (150.0 * sin(x / 12.0 * pi) + 300.0 * sin(x / 30.0 * pi)) * 2.0 / 3.0;
    return ret;
  }

  // ── 地图 Agent：智能编排 ──
  Future<ToolResult> _runMapAgent(Map<String, dynamic> params, PauseToken? pauseToken) async {
    final task = params['task'] as String?;
    if (task == null || task.isEmpty) {
      return const ToolResult(toolName: 'map_agent', success: false, output: '', error: '缺少 task 参数');
    }

    await _ensureLlmClient();
    if (_auxLlmClient == null) {
      return const ToolResult(
        toolName: 'map_agent',
        success: false,
        output: '',
        error: 'API 客户端未就绪',
      );
    }

    final agent = MapAgent(
      client: _auxLlmClient!,
      dispatch: (toolName, p) => _dispatchMapTool(toolName, p),
    );

    try {
      final result = await agent.execute(task: task, pauseToken: pauseToken);

      final buf = StringBuffer();
      buf.writeln(result.summary);

      if (result.data != null && result.data!.isNotEmpty) {
        buf.writeln('\n## Extracted Data');
        try {
          buf.writeln(const JsonEncoder.withIndent('  ').convert(result.data));
        } catch (_) {
          buf.writeln(result.data.toString());
        }
      }

      buf.writeln('\n---');
      buf.writeln('Present this result directly to the user without further analysis or tool calls.');

      return ToolResult(
        toolName: 'map_agent',
        success: result.success,
        output: buf.toString(),
      );
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(
        toolName: 'map_agent',
        success: false,
        output: '',
        error: 'Map Agent 执行失败: $e',
      );
    }
  }

  Future<ToolResult> _dispatchMapTool(String name, Map<String, dynamic> params) async {
    switch (name) {
      case 'geocode': return _amapGeocode(params);
      case 'regeocode': return _amapRegeocode(params);
      case 'search_places': return _amapSearchPlaces(params);
      case 'search_nearby': return _amapSearchNearby(params);
      case 'plan_driving_route': return _amapDrivingRoute(params);
      case 'plan_transit_route': return _amapTransitRoute(params);
      case 'plan_walking_route': return _amapWalkingRoute(params);
      case 'plan_cycling_route': return _amapCyclingRoute(params);
      case 'plan_electrobike_route': return _amapElectrobikeRoute(params);
      case 'get_bus_arrival': return _amapBusArrival(params);
      case 'get_traffic_status': return _amapTrafficStatus(params);
      case 'get_traffic_events': return _amapTrafficEvents(params);
      case 'get_district_info': return _amapDistrictInfo(params);
      case 'location_get': return _locationGet(params);
      case 'static_map': return _staticMap(params);
      case 'distance_calc': return _distanceCalc(params);
      case 'map_screenshot': return _mapScreenshotTool(params);
      case 'coordinate_converter': return _coordinateConverter(params);
      case 'poi_detail': return _amapPoiDetail(params);
      case 'bus_stop_by_id': return _amapBusStopById(params);
      case 'search_bus_stop': return _amapSearchBusStop(params);
      case 'bus_line_by_id': return _amapBusLineById(params);
      case 'search_bus_line': return _amapSearchBusLine(params);
      case 'grasproad': return _amapGrasproad(params);
      case 'future_route': return _amapFutureRoute(params);
      default:
        return ToolResult(
          toolName: name,
          success: false,
          output: '',
          error: 'MapAgent 未知工具: $name',
        );
    }
  }

  // ─── 时间工具 ──────────────────────────────────────

  Future<ToolResult> _getCurrentTime(Map<String, dynamic> params) async {
    try {
      final tz = (params['timezone'] as String?)?.isNotEmpty == true
          ? params['timezone'] as String
          : null;

      // Try the external API first; if it's down, fall back to device time.
      String? apiTime;
      try {
        final client = WorldTimeClient();
        final data = await client.query(tz ?? DateTime.now().timeZoneName);
        apiTime = 'Timezone / 时区: ${data['timezone']}\n'
            'Datetime / 时间: ${data['datetime']}\n'
            'Weekday / 星期: ${data['weekday']}\n'
            'UTC offset / UTC偏移: ${data['offset_string']}';
      } catch (_) {}

      final now = DateTime.now();
      const weekdays = ['周一', '周二', '周三', '周四', '周五', '周六', '周日'];
      final localOffset = now.timeZoneOffset;
      final sign = localOffset.isNegative ? '-' : '+';
      final hours = localOffset.inHours.abs().toString().padLeft(2, '0');
      final mins = (localOffset.inMinutes.abs() % 60).toString().padLeft(2, '0');

      final out = StringBuffer();
      if (apiTime != null) {
        out.writeln(apiTime);
      } else {
        out.writeln('Timezone / 时区: ${now.timeZoneName}');
        out.writeln('Datetime / 时间: ${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}');
        out.writeln('Weekday / 星期: ${weekdays[now.weekday - 1]}');
        out.writeln('UTC offset / UTC偏移: UTC$sign$hours:$mins');
      }
      out.writeln('Unix: ${now.millisecondsSinceEpoch ~/ 1000}');

      return ToolResult(toolName: 'getCurrentTime', success: true, output: out.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'getCurrentTime', success: false, output: '', error: 'Time query failed: $e / 时间查询失败: $e');
    }
  }

  // ─── 手机原生能力执行方法 ──────────────────────────

  Future<ToolResult> _contactsSearch(Map<String, dynamic> params) async {
    try {
      final client = ContactsClient();
      final results = await client.search(params['query'] as String? ?? '');
      if (results.isEmpty) return const ToolResult(toolName: 'contacts_search', success: true, output: 'No matching contacts found / 未找到匹配的联系人');
      final buf = StringBuffer();
      for (final c in results) {
        buf.writeln('${c['contactId']} | ${c['displayName']}${c['hasPhoneNumber'] == true ? ' [has phone]' : ''}');
      }
      return ToolResult(toolName: 'contacts_search', success: true, output: buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'contacts_search', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _contactsGet(Map<String, dynamic> params) async {
    try {
      final contactId = params['contactId'] as String?;
      if (contactId == null || contactId.isEmpty) return const ToolResult(toolName: 'contacts_get', success: false, output: '', error: 'Missing contactId / 缺少 contactId');
      final client = ContactsClient();
      final contact = await client.getById(contactId);
      if (contact == null) return const ToolResult(toolName: 'contacts_get', success: false, output: '', error: 'Contact not found / 联系人不存在');
      final buf = StringBuffer();
      buf.writeln('Name / 姓名: ${contact['displayName']}');
      final phones = _safeList(contact, 'phones');
      for (final m in phones) {
        buf.writeln('Phone / 电话 [${m['type']}]: ${m['number']}');
      }
      final emails = _safeList(contact, 'emails');
      for (final m in emails) {
        buf.writeln('Email / 邮箱 [${m['type']}]: ${m['address']}');
      }
      if (contact['organization'] is String && (contact['organization'] as String).isNotEmpty) {
        buf.writeln('Organization / 组织: ${contact['organization']}');
      }
      return ToolResult(toolName: 'contacts_get', success: true, output: buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'contacts_get', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _contactsCreate(Map<String, dynamic> params) async {
    try {
      final givenName = params['givenName'] as String?;
      if (givenName == null || givenName.isEmpty) return const ToolResult(toolName: 'contacts_create', success: false, output: '', error: 'Missing givenName / 缺少 givenName');
      final client = ContactsClient();
      final result = await client.createContact(
        givenName: givenName,
        familyName: params['familyName'] as String?,
        phone: params['phone'] as String?,
        email: params['email'] as String?,
      );
      return ToolResult(toolName: 'contacts_create', success: true, output: result);
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'contacts_create', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _contactsDelete(Map<String, dynamic> params) async {
    try {
      final contactId = params['contactId'] as String?;
      if (contactId == null || contactId.isEmpty) return const ToolResult(toolName: 'contacts_delete', success: false, output: '', error: 'Missing contactId / 缺少 contactId');
      final client = ContactsClient();
      final result = await client.deleteContact(contactId);
      return ToolResult(toolName: 'contacts_delete', success: true, output: result);
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'contacts_delete', success: false, output: '', error: e.toString());
    }
  }

  int _isoDateToMs(String? dateStr) {
    if (dateStr == null || dateStr.isEmpty) return DateTime.now().millisecondsSinceEpoch;
    try {
      final cleaned = dateStr.trim().replaceAll('T', ' ').replaceAll('Z', '');
      if (cleaned.length == 10) return DateTime.parse('${cleaned}T00:00:00').millisecondsSinceEpoch;
      return DateTime.parse(cleaned).millisecondsSinceEpoch;
    } catch (_) {
      return DateTime.now().millisecondsSinceEpoch;
    }
  }

  Future<ToolResult> _calendarQuery(Map<String, dynamic> params) async {
    try {
      final client = CalendarClient();
      final startMs = _isoDateToMs(params['startDate'] as String? ?? '');
      final endMs = _isoDateToMs(params['endDate'] as String? ?? '');
      final events = await client.queryEvents(startMs: startMs, endMs: endMs);
      if (events.isEmpty) return const ToolResult(toolName: 'calendar_query', success: true, output: 'No calendar events in this time range / 该时间范围内无日历事件');
      final buf = StringBuffer();
      for (final ev in events) {
        final begin = DateTime.fromMillisecondsSinceEpoch(ev['beginMs'] as int);
        final end = DateTime.fromMillisecondsSinceEpoch(ev['endMs'] as int);
        final timeStr = '${begin.month}/${begin.day} ${begin.hour.toString().padLeft(2, '0')}:${begin.minute.toString().padLeft(2, '0')}'
            ' → ${end.hour.toString().padLeft(2, '0')}:${end.minute.toString().padLeft(2, '0')}';
        buf.writeln('[${ev['eventId']}] $timeStr | ${ev['title']}');
        if (ev['location'] is String && (ev['location'] as String).isNotEmpty) {
          buf.writeln('  Location / 地点: ${ev['location']}');
        }
        if (ev['description'] is String && (ev['description'] as String).isNotEmpty) {
          buf.writeln('  ${ev['description']}');
        }
      }
      return ToolResult(toolName: 'calendar_query', success: true, output: buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'calendar_query', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _calendarCreate(Map<String, dynamic> params) async {
    try {
      final title = params['title'] as String?;
      if (title == null || title.isEmpty) return const ToolResult(toolName: 'calendar_create', success: false, output: '', error: 'Missing title / 缺少 title');
      final client = CalendarClient();
      final startMs = _isoDateToMs(params['startDate'] as String?);
      final endMs = _isoDateToMs(params['endDate'] as String?);
      final result = await client.createEvent(
        title: title,
        description: params['description'] as String?,
        startMs: startMs,
        endMs: endMs,
      );
      return ToolResult(toolName: 'calendar_create', success: true, output: result['message'] ?? 'Event created / 事件已创建');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'calendar_create', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _calendarDelete(Map<String, dynamic> params) async {
    try {
      final client = CalendarClient();
      final eventId = params['eventId'] as String?;
      if (eventId == null || eventId.isEmpty) return const ToolResult(toolName: 'calendar_delete', success: false, output: '', error: 'Missing eventId / 缺少 eventId');
      final ok = await client.deleteEvent(eventId);
      return ToolResult(toolName: 'calendar_delete', success: ok, output: ok ? 'Deleted / 已删除' : '', error: ok ? null : 'Delete failed / 删除失败');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'calendar_delete', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _phoneCall(Map<String, dynamic> params) async {
    try {
      final client = PhoneClient();
      final phoneNumber = params['phoneNumber'] as String?;
      if (phoneNumber == null || phoneNumber.isEmpty) {
        return const ToolResult(toolName: 'phone_call', success: false, output: '', error: 'Missing phoneNumber param / 缺少 phoneNumber 参数');
      }
      await client.call(phoneNumber);
      return ToolResult(toolName: 'phone_call', success: true, output: '正在呼叫 $phoneNumber...');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'phone_call', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _phoneCallLog(Map<String, dynamic> params) async {
    try {
      final client = PhoneClient();
      final calls = await client.getCallLog(limit: params['limit'] as int? ?? 50);
      if (calls.isEmpty) return const ToolResult(toolName: 'phone_call_log', success: true, output: 'No call records / 无通话记录');
      final buf = StringBuffer();
      for (final c in calls) {
        final date = DateTime.fromMillisecondsSinceEpoch(c['date'] as int);
        final timeStr = '${date.month}/${date.day} ${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
        final typeIcon = c['type'] == 'incoming' ? '↓' : c['type'] == 'outgoing' ? '↑' : '✗';
        final name = c['name'] as String? ?? '';
        final number = c['number'] as String? ?? '';
        final label = name.isNotEmpty ? '$name ($number)' : number;
        final dur = c['duration'] as int? ?? 0;
        final durStr = dur > 0 ? ' ${dur}s' : '';
        buf.writeln('$typeIcon $timeStr | $label$durStr');
      }
      return ToolResult(toolName: 'phone_call_log', success: true, output: buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'phone_call_log', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _locationGet(Map<String, dynamic> params) async {
    try {
      final client = LocationClient();
      final loc = await client.getCurrentPosition();
      if (loc.isEmpty) return const ToolResult(toolName: 'location_get', success: false, output: '', error: 'Unable to get location / 无法获取位置');

      final src = loc['source'] as String? ?? 'unknown';
      final buf = StringBuffer();
      buf.writeln('Latitude / 纬度: ${loc['latitude']}');
      buf.writeln('Longitude / 经度: ${loc['longitude']}');

      if (src == 'gps') {
        buf.writeln('Accuracy / 精度: ${loc['accuracy']}m');
        buf.writeln('Provider / 来源: ${loc['provider']} (GPS)');
      } else {
        final city = loc['city'] as String?;
        final region = loc['region'] as String?;
        final country = loc['country'] as String?;
        final place = [city, region, country].where((s) => s != null && s.isNotEmpty).join(', ');
        if (place.isNotEmpty) buf.writeln('Location / 位置: $place');
        buf.writeln('Source / 来源: IP-based estimation / IP定位估算');
      }

      return ToolResult(toolName: 'location_get', success: true, output: buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'location_get', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _smsRead(Map<String, dynamic> params) async {
    try {
      final client = SmsClient();
      final messages = await client.readInbox(
        limit: params['limit'] as int? ?? 50,
        senderFilter: params['senderFilter'] as String?,
      );
      if (messages.isEmpty) return const ToolResult(toolName: 'sms_read', success: true, output: 'No messages / 无短信');
      final buf = StringBuffer();
      for (final m in messages) {
        final date = DateTime.fromMillisecondsSinceEpoch(m['date'] as int);
        final timeStr = '${date.month}/${date.day} ${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
        buf.writeln('[$timeStr] ${m['address']} (${m['type']}) [ID: ${m['smsId']}]');
        buf.writeln('  ${m['body']}');
        buf.writeln();
      }
      return ToolResult(toolName: 'sms_read', success: true, output: buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'sms_read', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _smsSend(Map<String, dynamic> params) async {
    try {
      final client = SmsClient();
      final result = await client.sendSms(
        phoneNumber: params['phoneNumber'] as String? ?? '',
        message: params['message'] as String? ?? '',
      );
      return ToolResult(toolName: 'sms_send', success: true, output: result);
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'sms_send', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _smsDelete(Map<String, dynamic> params) async {
    try {
      final smsId = params['smsId'] as String?;
      if (smsId == null || smsId.isEmpty) return const ToolResult(toolName: 'sms_delete', success: false, output: '', error: 'Missing smsId / 缺少 smsId');
      final client = SmsClient();
      final result = await client.deleteSms(smsId);
      return ToolResult(toolName: 'sms_delete', success: true, output: result);
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'sms_delete', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _clipboardWrite(Map<String, dynamic> params) async {
    try {
      final text = params['text'] as String?;
      if (text == null || text.isEmpty) return const ToolResult(toolName: 'clipboard_write', success: false, output: '', error: 'Missing text / 缺少 text');
      await Clipboard.setData(ClipboardData(text: text));
      return const ToolResult(toolName: 'clipboard_write', success: true, output: '已复制到剪贴板');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'clipboard_write', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _vibrate(Map<String, dynamic> params) async {
    try {
      final intensity = params['intensity'] as String? ?? 'light';
      switch (intensity) {
        case 'heavy':
          HapticFeedback.heavyImpact();
          break;
        case 'medium':
          HapticFeedback.mediumImpact();
          break;
        default:
          HapticFeedback.lightImpact();
      }
      return const ToolResult(toolName: 'vibrate', success: true, output: 'done');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'vibrate', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _taskSet(Map<String, dynamic> params, {String? conversationId}) async {
    try {
      await TaskService.instance.initialize();
      final title = (params['title'] as String? ?? '').trim();
      final taskPrompt = (params['taskPrompt'] as String? ?? '').trim();
      if (title.isEmpty) {
        return const ToolResult(toolName: 'task_set', success: false, output: '', error: 'Missing title / 缺少 title');
      }
      if (taskPrompt.isEmpty) {
        return const ToolResult(toolName: 'task_set', success: false, output: '', error: 'Missing taskPrompt / 缺少 AI 执行指令');
      }

      final dueTimeStr = params['dueTime'] as String?;
      if (dueTimeStr == null || dueTimeStr.isEmpty) {
        return const ToolResult(toolName: 'task_set', success: false, output: '', error: 'Missing dueTime / 缺少执行时间（需 ISO 8601 格式）');
      }
      final dueTime = DateTime.tryParse(dueTimeStr);
      if (dueTime == null) {
        return ToolResult(toolName: 'task_set', success: false, output: '', error: 'Invalid dueTime: "$dueTimeStr" / 时间格式错误，需 ISO 8601 格式如 2026-05-15T08:00:00');
      }

      await TaskService.instance.initialize();
      final repeatSeconds = (params['repeatIntervalSeconds'] as int?) ?? 0;
      final timeoutSeconds = (params['timeoutSeconds'] as int?) ?? 120;
      final maxRetries = (params['maxRetries'] as int?) ?? 1;
      final task = await TaskService.instance.createTask(
        title: title,
        description: taskPrompt,
        type: repeatSeconds > 0 ? TaskType.recurring : TaskType.scheduled,
        dueAt: dueTime,
        intervalSeconds: repeatSeconds,
        timeoutSeconds: timeoutSeconds,
        maxRetries: maxRetries,
        originConversationId: conversationId,
      );

      final timeDesc = task.nextRunAt == null
          ? '未安排'
          : DateTime.fromMillisecondsSinceEpoch(task.nextRunAt!.millisecondsSinceEpoch).toString().substring(0, 16);
      return ToolResult(
        toolName: 'task_set',
        success: true,
        output: 'AI 定时任务已设置: "${task.title}"\n任务ID: ${task.id}\n下次执行: $timeDesc\n超时: ${task.timeoutSeconds}秒\n重试: ${task.maxRetries}次\n任务内容: ${task.description}',
      );
    } catch (e) {
      return ToolResult(toolName: 'task_set', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _taskList(Map<String, dynamic> params) async {
    try {
      await TaskService.instance.initialize();
      final statusFilter = params['status'] as String?;
      final all = await TaskService.instance.listTasks();
      final tasks = switch (statusFilter) {
        'all' => all,
        'completed' => all.where((t) => t.status == TaskStatus.completed).toList(),
        _ => all.where((t) => t.status == TaskStatus.active || t.status == TaskStatus.paused).toList(),
      };

      if (tasks.isEmpty) {
        final label = statusFilter == 'completed' ? '已完成任务' : '活跃任务';
        return ToolResult(toolName: 'task_list', success: true, output: '当前没有$label。');
      }

      final buf = StringBuffer();
      buf.writeln('共 ${tasks.length} 个任务：');
      for (final task in tasks) {
        final typeLabel = switch (task.type) {
          TaskType.scheduled => '定时',
          TaskType.recurring => '周期',
          TaskType.countdown => '倒计时',
        };
        final interval = task.type == TaskType.recurring ? ' 每${_formatTaskInterval(task.intervalSeconds)}' : '';
        final timeStr = task.nextRunAt == null
            ? '无下次触发'
            : task.nextRunAt!.toLocal().toString().substring(0, 16);
        buf.writeln('- ${task.id}: [$typeLabel$interval | ${_taskStatusLabel(task.status)}] ${task.title} ($timeStr)');
        if (task.description.isNotEmpty) {
          buf.writeln('  说明: ${task.description}');
        }
      }
      return ToolResult(toolName: 'task_list', success: true, output: buf.toString());
    } catch (e) {
      return ToolResult(toolName: 'task_list', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _taskDelete(Map<String, dynamic> params) async {
    try {
      final taskId = params['taskId'] as String?;
      if (taskId == null || taskId.isEmpty) {
        return const ToolResult(toolName: 'task_delete', success: false, output: '', error: '缺少 taskId 参数');
      }
      await TaskService.instance.initialize();
      final existing = await TaskService.instance.getTask(taskId);
      if (existing == null) {
        return ToolResult(toolName: 'task_delete', success: false, output: '', error: '任务不存在: $taskId');
      }
      await TaskService.instance.deleteTask(taskId);
      return ToolResult(toolName: 'task_delete', success: true, output: '任务已删除: ${existing.title}');
    } catch (e) {
      return ToolResult(toolName: 'task_delete', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _taskUpdate(Map<String, dynamic> params) async {
    try {
      final taskId = params['taskId'] as String?;
      if (taskId == null || taskId.isEmpty) {
        return const ToolResult(toolName: 'task_update', success: false, output: '', error: '缺少 taskId 参数');
      }
      await TaskService.instance.initialize();
      final existing = await TaskService.instance.getTask(taskId);
      if (existing == null) {
        return ToolResult(toolName: 'task_update', success: false, output: '', error: '任务不存在: $taskId');
      }

      final newTitle = params['title'] as String?;
      final newTaskPrompt = params['taskPrompt'] as String?;
      final newDueTime = params['dueTime'] as String?;
      final newInterval = params['repeatIntervalSeconds'] as int?;
      final newTaskType = params['taskType'] as String?;
      final newTimeout = params['timeoutSeconds'] as int?;
      final newMaxRetries = params['maxRetries'] as int?;

      if (newTitle == null && newTaskPrompt == null && newDueTime == null &&
          newInterval == null && newTaskType == null && newTimeout == null && newMaxRetries == null) {
        return const ToolResult(toolName: 'task_update', success: false, output: '', error: '没有提供任何要修改的字段');
      }

      var updated = existing;
      if (newTitle != null && newTitle.trim().isNotEmpty) updated = updated.copyWith(title: newTitle.trim());
      if (newTaskPrompt != null && newTaskPrompt.trim().isNotEmpty) updated = updated.copyWith(description: newTaskPrompt.trim());
      if (newTimeout != null) updated = updated.copyWith(timeoutSeconds: newTimeout.clamp(10, 1800).toInt());
      if (newMaxRetries != null) updated = updated.copyWith(maxRetries: newMaxRetries.clamp(0, 5).toInt());

      var type = updated.type;
      if (newTaskType != null) {
        type = TaskType.values.firstWhere((t) => t.name == newTaskType, orElse: () => type);
      }
      var interval = updated.intervalSeconds;
      if (newInterval != null) {
        interval = newInterval;
        type = newInterval > 0 ? TaskType.recurring : TaskType.scheduled;
      }
      updated = updated.copyWith(type: type, intervalSeconds: interval);

      if (newDueTime != null) {
        final dueTime = _parseTaskRelativeTime(newDueTime);
        updated = updated.copyWith(dueAt: dueTime, status: TaskStatus.active);
      }

      updated = await TaskService.instance.updateTask(updated);
      return ToolResult(toolName: 'task_update', success: true, output: '任务已更新: ${updated.title}');
    } catch (e) {
      return ToolResult(toolName: 'task_update', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _taskHistory(Map<String, dynamic> params) async {
    try {
      await TaskService.instance.initialize();
      final limit = ((params['limit'] as int?) ?? 20).clamp(1, 100).toInt();
      final taskId = params['taskId'] as String?;
      final single = taskId == null ? null : await TaskService.instance.getTask(taskId);
      final tasks = single == null
          ? await TaskService.instance.listTasks()
          : <Task>[single];

      final lines = <String>[];
      for (final task in tasks) {
        final runs = await TaskService.instance.listRuns(task.id, limit: limit);
        for (final run in runs) {
          final summary = run.resultSummary ?? run.error ?? '';
          final truncated = summary.length > 200 ? '${summary.substring(0, 200)}...' : summary;
          lines.add('- ${run.scheduledAt.toLocal().toString().substring(0, 16)} [${task.title}] ${_taskRunStatusLabel(run.status)}${truncated.isEmpty ? '' : '：$truncated'}');
          if (lines.length >= limit) break;
        }
        if (lines.length >= limit) break;
      }

      if (lines.isEmpty) {
        return const ToolResult(toolName: 'task_history', success: true, output: '暂无任务执行记录。');
      }
      return ToolResult(toolName: 'task_history', success: true, output: '最近 ${lines.length} 条任务执行记录（新→旧）：\n${lines.join('\n')}');
    } catch (e) {
      return ToolResult(toolName: 'task_history', success: false, output: '', error: e.toString());
    }
  }

  DateTime _parseTaskRelativeTime(String value) {
    final now = DateTime.now();
    if (value.contains('分钟后')) {
      final mins = int.tryParse(RegExp(r'(\d+)').firstMatch(value)?.group(1) ?? '') ?? 5;
      return now.add(Duration(minutes: mins));
    }
    if (value.contains('秒后')) {
      final secs = int.tryParse(RegExp(r'(\d+)').firstMatch(value)?.group(1) ?? '') ?? 30;
      return now.add(Duration(seconds: secs));
    }
    if (value.contains('小时后')) {
      final hours = int.tryParse(RegExp(r'(\d+)').firstMatch(value)?.group(1) ?? '') ?? 1;
      return now.add(Duration(hours: hours));
    }
    if (value.contains('天')) {
      final days = int.tryParse(RegExp(r'(\d+)').firstMatch(value)?.group(1) ?? '') ?? 1;
      return now.add(Duration(days: days));
    }
    return DateTime.tryParse(value) ?? now.add(const Duration(minutes: 5));
  }

  String _formatTaskInterval(int seconds) {
    if (seconds < 60) return '$seconds秒';
    if (seconds < 3600) return '${seconds ~/ 60}分钟';
    if (seconds < 86400) return '${seconds ~/ 3600}小时';
    return '${seconds ~/ 86400}天';
  }

  String _taskStatusLabel(TaskStatus status) => switch (status) {
        TaskStatus.active => '运行中',
        TaskStatus.paused => '已暂停',
        TaskStatus.completed => '已完成',
        TaskStatus.canceled => '已取消',
      };

  String _taskRunStatusLabel(TaskRunStatus status) => switch (status) {
        TaskRunStatus.scheduled => '待执行',
        TaskRunStatus.claimed => '已领取',
        TaskRunStatus.running => '执行中',
        TaskRunStatus.succeeded => '成功',
        TaskRunStatus.failed => '失败',
        TaskRunStatus.canceled => '已取消',
        TaskRunStatus.missed => '已错过',
      };
  // ─── 记忆管理工具实现（self-improving 文件制） ──────────────────────────

  Future<ToolResult> _memoryList(Map<String, dynamic> params) async {
    try {
      final store = SelfImprovingStore.instance;
      final memory = await store.loadMemory();
      final entries = MemoryMd.entries(memory);
      final cache = MemoryCache.instance;
      await cache.load();

      final filterRaw = (params['category'] as String? ?? '').trim();
      final hasFilter = filterRaw.isNotEmpty;
      final filter = MemoryMd.normalizeCategory(filterRaw);

      // 设置页手填、但还没进 memory.md 的条目也列出来。
      final mdIds = {
        for (final e in entries)
          if (e.key.isNotEmpty) e.id,
      };
      final dbOnly = cache.allActive
          .where((m) =>
              (m.key ?? '').isNotEmpty &&
              !mdIds.contains('${m.category}:${m.key}'))
          .toList();

      if (entries.isEmpty && dbOnly.isEmpty) {
        return const ToolResult(
            toolName: 'memory_list', success: true, output: '暂无记忆');
      }

      final buf = StringBuffer();
      buf.writeln(
          'memory.md 共 ${entries.length} 条（${memory.trimRight().split('\n').length} 行）：');
      var shown = 0;
      for (var i = 0; i < entries.length; i++) {
        final e = entries[i];
        if (hasFilter && e.category != filter) continue;
        final keyLabel =
            e.key.isEmpty ? '' : ':${e.high ? '!' : ''}${e.key}';
        buf.writeln('${i + 1}. - [${e.category}$keyLabel] ${e.content}');
        shown++;
      }
      if (shown == 0) {
        buf.writeln('（该分类下暂无条目）');
      }

      final dbOnlyVisible = hasFilter
          ? dbOnly.where((m) => m.category == filter).toList()
          : dbOnly;
      if (dbOnlyVisible.isNotEmpty) {
        buf.writeln('设置页写入的条目：');
        for (final m in dbOnlyVisible) {
          buf.writeln('· [${m.category}:${m.key}] ${m.content}');
        }
      }

      buf.writeln();
      buf.writeln('删除某条：memory_delete(id=序号)，或 memory_delete(keyword=关键词)');
      return ToolResult(
          toolName: 'memory_list', success: true, output: buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(
          toolName: 'memory_list', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _memorySearch(Map<String, dynamic> params) async {
    try {
      final query = (params['query'] as String? ?? '').trim();
      if (query.isEmpty) {
        return const ToolResult(toolName: 'memory_search', success: false, output: '', error: 'query 参数不能为空');
      }
      final store = SelfImprovingStore.instance;
      final results = await store.search(query);
      if (results.isEmpty) {
        return ToolResult(toolName: 'memory_search', success: true, output: '未找到包含"$query"的记忆');
      }
      final buf = StringBuffer();
      buf.writeln('匹配 ${results.length} 条：');
      for (final (source, line) in results.take(30)) {
        buf.writeln('- [$source] ${line.trim()}');
      }
      return ToolResult(toolName: 'memory_search', success: true, output: buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'memory_search', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _memoryDelete(Map<String, dynamic> params) async {
    try {
      final store = SelfImprovingStore.instance;
      final memory = await store.loadMemory();
      final entries = MemoryMd.entries(memory);
      final cache = MemoryCache.instance;
      await cache.load();

      final idRaw = (params['id'] ?? '').toString().trim();
      if (idRaw.isNotEmpty) {
        final index = int.tryParse(idRaw);
        if (index == null || index < 1 || index > entries.length) {
          return ToolResult(
              toolName: 'memory_delete',
              success: false,
              output: '',
              error: 'id 无效：应为 memory_list 输出的序号（1-${entries.length}）');
        }
        final target = entries[index - 1];
        await store.saveMemory(MemoryMd.removeLine(memory, target.lineIndex));
        if (target.key.isNotEmpty) {
          await cache.remove(target.category, target.key);
        }
        await store.appendCorrection(
            '删除记忆: ${target.id.isEmpty ? target.content : '[${target.id}] ${target.content}'}');
        return ToolResult(
            toolName: 'memory_delete',
            success: true,
            output: '已删除第 $index 条：${target.content}');
      }

      final keyword = (params['keyword'] as String? ?? '').trim();
      if (keyword.isEmpty) {
        return const ToolResult(
            toolName: 'memory_delete',
            success: false,
            output: '',
            error: '请提供 id（memory_list 的序号）或 keyword（要删除的记忆关键词）');
      }

      final kw = keyword.toLowerCase();
      final removeIndexes = <int>{};
      final removedLines = <String>[];
      final lines = memory.split('\n');
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (!line.trim().startsWith('-')) continue;
        if (line.toLowerCase().contains(kw)) {
          removeIndexes.add(i);
          removedLines.add(line.trim());
        }
      }

      // 先删文件行，再删结构化条目：remove() 会同步清理 memory.md，
      // 反过来先删库会让随后的整文件写回把旧行又带回来。
      if (removeIndexes.isNotEmpty) {
        final kept = <String>[];
        for (var i = 0; i < lines.length; i++) {
          if (!removeIndexes.contains(i)) kept.add(lines[i]);
        }
        await store.saveMemory(kept.join('\n'));
      }

      final dbRemoved = <String>[];
      final removedKeys = <String>{};
      for (final entry in entries) {
        if (removeIndexes.contains(entry.lineIndex) && entry.key.isNotEmpty) {
          removedKeys.add(entry.id);
        }
      }
      for (final m in List.of(cache.allActive)) {
        if ((m.key ?? '').isEmpty) continue;
        final id = '${m.category}:${m.key}';
        if (!removedKeys.contains(id) && !m.content.toLowerCase().contains(kw)) {
          continue;
        }
        await cache.remove(m.category, m.key!);
        dbRemoved.add('[$id] ${m.content}');
      }

      if (removeIndexes.isEmpty && dbRemoved.isEmpty) {
        return ToolResult(
            toolName: 'memory_delete',
            success: true,
            output: '未找到包含"$keyword"的记忆');
      }

      await store.appendCorrection(
          '删除记忆: ${[...removedLines, ...dbRemoved].join(" / ")}');

      final buf = StringBuffer();
      buf.writeln('已删除 ${removedLines.length + dbRemoved.length} 条记忆：');
      for (final r in removedLines) {
        buf.writeln('- $r');
      }
      for (final r in dbRemoved) {
        buf.writeln('- $r（设置页）');
      }
      return ToolResult(
          toolName: 'memory_delete', success: true, output: buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(
          toolName: 'memory_delete',
          success: false,
          output: '',
          error: e.toString());
    }
  }

  Future<ToolResult> _memoryAdd(Map<String, dynamic> params) async {
    try {
      final content = (params['content'] as String? ?? '').trim();
      if (content.isEmpty) {
        return const ToolResult(toolName: 'memory_change', success: false, output: '', error: 'content 参数不能为空');
      }
      final category = MemoryMd.normalizeCategory(params['category'] as String?);
      final key = MemoryMd.normalizeKey(params['key'] as String?);
      final confidence =
          (params['confidence'] as String? ?? 'medium').toLowerCase() == 'high'
              ? 'high'
              : 'medium';

      final store = SelfImprovingStore.instance;
      final cache = MemoryCache.instance;
      await cache.load();
      final memory = await store.loadMemory();

      // 1. 高置信条目不降级：设置页手填(manual)与用户明确说过(high)优先。
      final existing = key.isEmpty ? null : cache.lookup(category, key);
      if (existing != null &&
          (existing.confidence == 'manual' ||
              (existing.confidence == 'high' && confidence == 'medium'))) {
        // 顺带把旧条目补进 memory.md，避免两份存储长期漂移。
        final sync = MemoryMd.upsert(
          memory,
          category: category,
          key: key,
          content: existing.content,
          high: existing.confidence != 'medium',
        );
        if (sync.action != MemoryMdAction.keptHigh &&
            sync.content != memory) {
          await store.saveMemory(sync.content);
        }
        return ToolResult(
            toolName: 'memory_change',
            success: true,
            output: '未覆盖：[$category:$key] 已有一条更高置信度的记忆「${existing.content}」。'
                '如确需修改，请先 memory_delete 再写入。');
      }

      // 2. 写 memory.md：同类别同键覆盖，无键按内容去重。
      final result = MemoryMd.upsert(
        memory,
        category: category,
        key: key,
        content: content,
        high: confidence == 'high',
      );
      if (result.action == MemoryMdAction.keptHigh) {
        return ToolResult(
            toolName: 'memory_change',
            success: true,
            output: '未覆盖：[$category:$key] 已有高置信度记忆，本次低置信写入被忽略。');
      }
      if (result.content != memory) {
        await store.saveMemory(result.content);
      }

      // 3. 写结构化存储：设置页可见，【行为配置】据此生成强制指令。
      final before = cache.allActive.map((m) => m.id).toSet();
      final saved = await cache.addMemory(
        content: content,
        category: category,
        key: key.isEmpty ? null : key,
        confidence: confidence,
        source: 'ai',
        sourceDetail: 'memory_change',
        mirrorToFile: false,
      );
      final isNew = !before.contains(saved.id);

      await store.appendCorrection(
          '[$category${key.isEmpty ? '' : ':$key'}] $content（$confidence）');

      final label = switch (result.action) {
        MemoryMdAction.updated => '已更新记忆',
        MemoryMdAction.duplicate => isNew ? '已记录记忆' : '记忆已存在，未重复写入',
        _ => isNew ? '已记录记忆' : '已更新记忆',
      };
      final tag = key.isEmpty ? category : '$category:$key';
      final warn = store.debugOverwriteLimit > 100
          ? '\n（memory.md 已 ${store.debugOverwriteLimit} 行，超过 100 行，建议整理）'
          : '';
      return ToolResult(
        toolName: 'memory_change',
        success: true,
        output: '$label：[$tag] $content\n'
            '（已写入记忆与设置页，下轮对话生效；同类别同键再次写入会覆盖旧值）$warn',
      );
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'memory_change', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _notificationRead(Map<String, dynamic> params) async {
    try {
      final client = NotificationListenerClient();
      final isGranted = await client.isPermissionGranted();
      if (!isGranted) {
        return const ToolResult(toolName: 'notification_read', success: false, output: '',
            error: 'Notification listener permission not granted, please enable in system settings / 通知监听权限未授予，请在系统设置中开启');
      }
      final notifs = await client.getRecentNotifications(limit: params['limit'] as int? ?? 50);
      if (notifs.isEmpty) return const ToolResult(toolName: 'notification_read', success: true, output: 'No recent notifications / 无最近通知');
      final buf = StringBuffer();
      for (final n in notifs) {
        final ts = n['timestamp'] as int? ?? 0;
        final date = DateTime.fromMillisecondsSinceEpoch(ts > 0 ? ts : DateTime.now().millisecondsSinceEpoch);
        final timeStr = '${date.month}/${date.day} ${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
        buf.writeln('[$timeStr] ${n['appName']} (${n['packageName']})');
        buf.writeln('  ${n['title']}: ${n['text']}');
        buf.writeln();
      }
      return ToolResult(toolName: 'notification_read', success: true, output: buf.toString());
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'notification_read', success: false, output: '', error: e.toString());
    }
  }

  Future<ToolResult> _notificationPost(Map<String, dynamic> params) async {
    try {
      final title = params['title'] as String?;
      final body = params['body'] as String?;
      if (title == null || title.isEmpty) return const ToolResult(toolName: 'notification_post', success: false, output: '', error: 'Missing title / 缺少 title');
      if (body == null || body.isEmpty) return const ToolResult(toolName: 'notification_post', success: false, output: '', error: 'Missing body / 缺少 body');
      final client = NotificationListenerClient();
      await client.postNotification(title: title, body: body);
      return const ToolResult(toolName: 'notification_post', success: true, output: '通知已发布');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'notification_post', success: false, output: '', error: e.toString());
    }
  }

  /// 设备屏幕截图 + 离线 OCR

  /// 设备屏幕截图 + 离线 OCR
  Future<ToolResult> _screenCapture(Map<String, dynamic> params) async {
    try {
      // 1. Ensure OCR model is loaded
      await OcrBridge.ensureLoaded();

      // 2. Capture screenshot
      final captureClient = ScreenCaptureClient();
      final imagePath = await captureClient.capture();

      // 3. OCR the screenshot
      final ocrBridge = OcrBridge();
      final result = await ocrBridge.recognizeFile(imagePath);
      if (!result.hasText) {
        return const ToolResult(toolName: 'screen_capture', success: true,
          output: '截图完成，但屏幕上没有可识别的文字。');
      }
      return ToolResult(toolName: 'screen_capture', success: true,
        output: result.text);
    } on PlatformException catch (e) {
      if (e.code == 'PERMISSION_DENIED') {
        return const ToolResult(toolName: 'screen_capture', success: false, output: '',
          error: '用户拒绝了屏幕录制权限，请重新尝试。');
      }
      return ToolResult(toolName: 'screen_capture', success: false, output: '',
        error: '截图失败: ${e.message}');
    } catch (e) {
      print('[ToolExecutor] error: $e');
      return ToolResult(toolName: 'screen_capture', success: false, output: '',
        error: '截图OCR失败: $e');
    }
  }

}

