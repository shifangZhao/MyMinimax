import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mime/mime.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../app/theme.dart';
import '../../../core/engine/conversation_session.dart';
import '../../../core/saf/saf_client.dart';
import '../../files/presentation/file_tree_modal.dart';
import '../../../app/app.dart';
import '../../../shared/widgets/pixel_icon_button.dart';
import '../../../shared/widgets/pixel_app_bar.dart';
import '../../../shared/widgets/chat_bubble.dart';
import '../../../shared/widgets/message_action_sheet.dart';
import '../../../shared/utils/responsive.dart';
import '../../../shared/utils/file_utils.dart';
import '../../../core/api/llm_client.dart';
import '../../../core/persona/persona_registry.dart';
import '../../../core/skills/skill.dart';
import '../../memory/data/memory_cache.dart';
import '../../tasks/data/task_service.dart';
import '../../tasks/domain/task.dart';
import '../../tasks/presentation/task_card_bubble.dart';
import '../../tasks/presentation/task_panel.dart';
import '../../../core/permission/permission_manager.dart';
import '../../../core/storage/database_helper.dart';
import '../../settings/data/settings_repository.dart';
import '../../tools/data/tool_executor.dart';
import '../../tools/domain/tool.dart';
import '../domain/chat_message.dart';
import '../domain/chat_part.dart';
import 'widgets/assistant_turn_box.dart';
import 'widgets/timeline_nav.dart';
import '../domain/chat_conversation.dart';
import '../data/chat_repository.dart';
import '../data/context_builder.dart';
import '../data/context_manager.dart';
import '../data/rolling_summary.dart';
import '../../../core/engine/agent_engine_provider.dart';
import '../../../core/engine/feedback_processor.dart' show StrategyUpgrade;
import '../../../core/engine/agent_state_persistence.dart';
import '../../../core/engine/network_resilience.dart';
import '../../../core/engine/battery_aware_executor.dart';
import '../../../core/saf/saf_client.dart';
import '../../../core/engine/tool_cancel_registry.dart' hide CancelToken;
import '../../../core/tools/tool_registry.dart';
import '../../../core/tools/tool_groups.dart';
import '../../../core/state/session_state_machine.dart';
import '../../../core/instructor/instructor.dart' hide MessageRole;
import '../../../core/hooks/hook_pipeline.dart';
import '../../../core/logging/tool_call_logger.dart';

final llmClientProvider =
    StateNotifierProvider<LlmClientNotifier, LlmClient>((ref) {
  return LlmClientNotifier();
});

class LlmClientNotifier extends StateNotifier<LlmClient> {
  LlmClientNotifier() : super(LlmClient(apiKey: ''));

  Future<void> loadFromSettings() async {
    final settings = SettingsRepository();
    final conn = await settings.getActiveConnection();
    state = LlmClient(
      apiKey: conn.apiKey,
      model: conn.model,
      baseUrl: conn.baseUrl,
      protocol: protocolFromString(conn.protocol),
    );
  }
}

final databaseHelperProvider = Provider((ref) => DatabaseHelper());

final chatRepositoryProvider = Provider((ref) {
  final client = ref.watch(llmClientProvider);
  final db = ref.watch(databaseHelperProvider);
  return ChatRepository(client: client, db: db);
});

// Settings change notifier
final settingsChangedProvider =
    ChangeNotifierProvider((ref) => SettingsChangeNotifier());

/// 外部模块（如热点 Tab）写入 prompt → ChatPage 自动填入输入框
final pendingChatInputProvider = StateProvider<String?>((ref) => null);

/// Tracks which conversations have a running agent (for green spinner in drawer)
final agentSessionProvider =
    StateNotifierProvider<AgentSessionNotifier, Map<String, bool>>((ref) {
  return AgentSessionNotifier();
});

class AgentSessionNotifier extends StateNotifier<Map<String, bool>> {
  AgentSessionNotifier() : super({});

  void setGenerating(String conversationId, bool value) {
    if (value) {
      state = {...state, conversationId: true};
    } else {
      final next = Map<String, bool>.from(state);
      next.remove(conversationId);
      state = next;
    }
  }
}

class SettingsChangeNotifier extends ChangeNotifier {
  int _version = 0;
  int get version => _version;

  void notify() {
    _version++;
    notifyListeners();
  }
}

class ChatPage extends ConsumerStatefulWidget {
  const ChatPage({super.key, this.onNavigateToSettings});
  final VoidCallback? onNavigateToSettings;

  @override
  ConsumerState<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends ConsumerState<ChatPage>
    with WidgetsBindingObserver {
  // ── Session management ──
  final Map<String, ConversationSession> _sessions = {};
  ConversationSession? _activeSession;
  /// Safe session accessor — returns a harmless empty session if accessed
  /// after dispose (e.g., late async callback). Prevents null crash.
  ConversationSession get _session {
    return _activeSession ?? ConversationSession(conversationId: '__disposed__');
  }

  /// 否定词 — 关键词前出现这些词时跳过匹配
  ConversationSession _ensureSession(String id) {
    return _sessions.putIfAbsent(
        id, () => ConversationSession(conversationId: id));
  }

  // ── Shared UI fields (not per-conversation) ──
  final _messageController = TextEditingController();
  final _inputFocusNode = FocusNode(skipTraversal: true);
  final _scrollController = ScrollController();
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  bool _userTappedInput = false;
  /// 上一次的键盘高度，用于判断键盘是弹起还是收起。
  double _lastKeyboardInset = 0;
  List<ChatConversation> _conversations = [];
  String? _currentConversationId;
  StreamSubscription<TaskEvent>? _taskEventSub;
  Set<String> _interruptedConvIds =
      {}; // Conversations with interrupted messages

  // Floating chat
  bool _isConfigured = false;
  bool _isProcessingImage = false;
  final List<_AttachmentItem> _attachments = [];
  bool _attachmentsExpanded = true;
  bool get _hasPendingAttachment => _attachments.isNotEmpty;
  int _lastSettingsVersion = 0;
  static const _lensDecayMax = 2;
  static const _skillPromptCap = 3;
  static const _skillDecayMax = 3;
  static const Duration _minSaveInterval = Duration(milliseconds: 300);
  final HookPipeline _hookPipeline = HookPipeline.instance;
  final NetworkResilience _networkResilience = NetworkResilience();
  StreamSubscription<NetworkStatus>? _networkSubscription;
  StreamSubscription<SessionState>? _sessionStateSubscription;

  // ── Per-conversation getters/setters (delegate to active session) ──

  List<ChatMessage> get _messages => _session.messages;
  set _messages(List<ChatMessage> v) => _session.messages = v;
  List<ChatMessage> get _visibleMessages => _session.visibleMessages;

  /// 送进模型的消息窗口起点（毫秒时间戳）。UI 始终展示全量 [_messages]，
  /// 压缩只影响这个窗口，避免旧消息从界面上永久消失。
  int? _summaryUntilMs;

  List<ChatMessage> get _contextMessages {
    final boundary = _summaryUntilMs;
    if (boundary == null) return _messages;
    final window = _messages
        .where((m) => m.createdAt.millisecondsSinceEpoch >= boundary)
        .toList();
    // 边界异常（如回溯删除了边界后的消息）时兜底为全量，避免空上下文
    return window.isEmpty ? _messages : window;
  }

  bool get _isLoading => _session.isLoading;
  set _isLoading(bool v) => _session.isLoading = v;

  // _isGenerating must NOT delegate through _session because _activeSession
  // can be replaced mid-send (e.g. _ensureSession returns a new instance).
  // Delegation would read from a session that was never marked generating.
  bool _isGenerating = false;
  InteractivePrompt? _interactivePrompt;
  CancelToken? _cancelTokenForNewSession;
  String? _backtrackTargetId;

  CancelToken? get _currentCancelToken => _session.cancelToken;
  set _currentCancelToken(CancelToken? v) => _session.cancelToken = v;
  StreamState get _currentStreamState => _session.streamState;
  set _currentStreamState(StreamState v) => _session.streamState = v;
  bool get _streamInterrupted => _session.streamInterrupted;
  set _streamInterrupted(bool v) => _session.streamInterrupted = v;
  PauseToken get _pauseToken => _session.pauseToken;
  Map<String, String> get _streamingContent => _session.streamingContent;

  String get _currentSummary => _session.summary;
  set _currentSummary(String v) => _session.summary = v;
  String? get _originalQuestion => _session.originalQuestion;
  set _originalQuestion(String? v) => _session.originalQuestion = v;

  Set<String> get _activeLenses => _session.activeLenses;
  set _activeLenses(Set<String> v) => _session.activeLenses = v;
  int get _lensDecayCounter => _session.lensDecayCounter;
  set _lensDecayCounter(int v) => _session.lensDecayCounter = v;
  Set<String> get _activeSkills => _session.activeSkills;
  set _activeSkills(Set<String> v) => _session.activeSkills = v;
  Map<String, int> get _skillDecayCounters => _session.skillDecayCounters;
  set _skillDecayCounters(Map<String, int> v) =>
      _session.skillDecayCounters = v;
  Set<String> get _lastInjectedSkills => _session.lastInjectedSkills;
  set _lastInjectedSkills(Set<String> v) => _session.lastInjectedSkills = v;
  Map<String, int> get _skillUsageThisTurn => _session.skillUsageThisTurn;
  set _skillUsageThisTurn(Map<String, int> v) =>
      _session.skillUsageThisTurn = v;
  bool get _suppressUserSave => _session.suppressUserSave;
  set _suppressUserSave(bool v) => _session.suppressUserSave = v;
  OptimizeData? get _optimizeResult => _session.optimizeResult;
  set _optimizeResult(OptimizeData? v) => _session.optimizeResult = v;

  SessionStateMachine get _sessionStateMachine => _session.sessionStateMachine;
  ContextManager get _contextManager => _session.contextManager;

  String? get _tokenPlanErrorMessage => _session.tokenPlanErrorMessage;
  set _tokenPlanErrorMessage(String? v) => _session.tokenPlanErrorMessage = v;

  Map<String, List<String>> get _dependencies => _session.dependencies;

  String? get _lastTruncatedMessageId => _session.lastTruncatedMessageId;
  set _lastTruncatedMessageId(String? v) => _session.lastTruncatedMessageId = v;
  String? get _lastTruncatedContent => _session.lastTruncatedContent;
  set _lastTruncatedContent(String? v) => _session.lastTruncatedContent = v;
  DateTime? get _lastPartialSave => _session.lastPartialSave;
  set _lastPartialSave(DateTime? v) => _session.lastPartialSave = v;

  bool get _userScrolledAway => _session.userScrolledAway;
  set _userScrolledAway(bool v) => _session.userScrolledAway = v;


  void _recordDependency(String baseMessageId, String dependentMessageId) {
    _session.recordDependency(baseMessageId, dependentMessageId);
  }

  void _invalidateDependentMessages(String baseMessageId) {
    _session.invalidateDependentMessages(baseMessageId);
  }

  void _onMessageCompleted(String messageId) {
    _session.onMessageCompleted(messageId);
  }

  void _transitionState(StreamState newState) {
    _session.transitionState(newState);
  }

  /// 引擎决策分析（集成输入层+决策层）
  void _analyzeEngineDecision(String input, List<Map<String, String>> history) {
    try {
      final engine = ref.read(agentEngineProvider);
      final info = engine.analyzeInput(input, history: history);
    } catch (e) {
      print('[chat] error: $e');
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollController.addListener(_onScroll);
    _messageController.addListener(_onTextChanged);
    // 仅当用户显式点击输入框时才允许获得焦点，阻止系统自动恢复焦点导致键盘弹出
    _inputFocusNode.addListener(() {
      if (_inputFocusNode.hasFocus && !_userTappedInput) {
        _inputFocusNode.unfocus();
      }
      _userTappedInput = false;
    });
    // Create a default session so getters never return null
    _activeSession = ConversationSession(conversationId: '__default__');
    _initAndLoad();
    _initNetworkResilience();
    BatteryAwareExecutor.instance.init();
    _taskEventSub = TaskService.instance.events.listen((event) {
      if (!mounted) return;
      final id = _currentConversationId;
      if (id == null) return;
      // 任务创建/更新会在原会话插入或刷新任务卡；任务执行只影响任务线程。
      if (event.kind == 'created' ||
          event.kind == 'updated' ||
          event.kind == 'deleted') {
        _loadMessages();
        return;
      }
      if (event.run?.conversationId == id ||
          (id.startsWith('task_thread_') && event.taskId.isNotEmpty)) {
        _loadMessages();
      }
    });
    _sessionStateSubscription = _sessionStateMachine.stateStream.listen((_) {
      if (mounted) setState(() {});
    });
  }

  /// 任务执行完成 → 任务线程由 TaskService 写入，事件监听负责刷新。
  void _onTextChanged() {
    // 文本变化时触发 UI 更新（更新发送按钮状态）
    setState(() {});
  }

  void _initNetworkResilience() {
    _networkResilience.init();
    _networkSubscription =
        _networkResilience.networkStatusStream.listen((status) {
      if (status == NetworkStatus.online) {
        _retryPendingOperation();
      } else {
        _handleNetworkOffline();
      }
    });
  }

  void _retryPendingOperation() {
    if (_currentStreamState == StreamState.paused) {
    }
  }

  void _handleNetworkOffline() {
    if (_isGenerating) {
    }
  }

  Future<void> _checkPendingToolState() async {
    final pendingState = await AgentStatePersistence.load();
    if (pendingState != null && mounted) {
      final shouldRetry = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: PixelTheme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: const BorderSide(color: PixelTheme.pixelBorder, width: 2)),
          title: const Row(
            children: [
              Icon(Icons.pending_actions, color: PixelTheme.primary, size: 20),
              SizedBox(width: 8),
              Text('工具执行中断',
                  style: TextStyle(fontFamily: 'monospace', fontSize: 16)),
            ]),
          content: Text(
            '上次工具 "${pendingState.toolName}" 执行被中断。\n\n是否重试？',
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child:
                  const Text('取消', style: TextStyle(fontFamily: 'monospace'))),
            ElevatedButton(
              onPressed: () => Navigator.pop(ctx, true),
              child:
                  const Text('重试', style: TextStyle(fontFamily: 'monospace'))),
          ]));

      if (shouldRetry == true) {
      } else {
        await AgentStatePersistence.clear();
      }
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final maxScroll = _scrollController.position.maxScrollExtent;
    final currentScroll = _scrollController.position.pixels;
    const threshold = 50.0; // 底部阈值

    if (maxScroll - currentScroll > threshold) {
      // 用户滚到了上方，不再自动滚动
      _userScrolledAway = true;
    } else {
      // 用户滚回了底部，恢复自动滚动
      _userScrolledAway = false;
    }
    _syncNavCurrent();
  }

  // ── 时间轴状态 ──
  /// 每个用户轮次的消息 id → GlobalKey（用于精确跳转）
  final Map<String, GlobalKey> _turnKeys = {};
  int _navCurrent = 0;
  bool _navJumping = false;

  GlobalKey _turnKeyFor(String msgId) =>
      _turnKeys.putIfAbsent(msgId, () => GlobalKey());

  /// 当前可视轮次：取"顶部已越过视口上沿"的最后一个用户轮次。
  void _syncNavCurrent() {
    if (_navJumping) return;
    final users = _visibleMessages.where((m) => m.isUser).toList();
    if (users.isEmpty) return;
    var current = 0;
    for (var i = 0; i < users.length; i++) {
      final ctx = _turnKeys[users[i].id]?.currentContext;
      final box = ctx?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) continue;
      final dy = box.localToGlobal(Offset.zero).dy;
      if (dy <= 180) current = i;
    }
    if (current != _navCurrent && mounted) {
      setState(() => _navCurrent = current);
    }
  }

  /// 时间轴跳转：先按比例粗定位（让目标 item 进入构建窗口），
  /// 再 ensureVisible 精确对齐 —— 零第三方依赖。
  Future<void> _jumpToTurn(int index) async {
    final users = _visibleMessages.where((m) => m.isUser).toList();
    if (index < 0 || index >= users.length) return;
    final key = _turnKeyFor(users[index].id);

    _navJumping = true;
    try {
      if (key.currentContext != null) {
        await Scrollable.ensureVisible(
          key.currentContext!,
          alignment: 0.05,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      } else if (_scrollController.hasClients) {
        final pos = _scrollController.position;
        final ratio = users.length <= 1 ? 0.0 : index / (users.length - 1);
        final coarse = (pos.maxScrollExtent * ratio).clamp(
          pos.minScrollExtent,
          pos.maxScrollExtent,
        );
        _scrollController.jumpTo(coarse.toDouble());
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final ctx = key.currentContext;
        if (ctx != null) {
          await Scrollable.ensureVisible(
            ctx,
            alignment: 0.05,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
          );
        }
      }
      if (mounted) setState(() => _navCurrent = index);
    } finally {
      await Future<void>.delayed(const Duration(milliseconds: 240));
      _navJumping = false;
    }
  }

  /// 时间轴节点：每个用户轮次 + 其后到下一轮之间的工具步骤数。
  List<TimelineNode> _timelineNodes() {
    final msgs = _visibleMessages;
    final nodes = <TimelineNode>[];
    for (var i = 0; i < msgs.length; i++) {
      if (!msgs[i].isUser) continue;
      var steps = 0;
      for (var j = i + 1; j < msgs.length && !msgs[j].isUser; j++) {
        steps += ChatParts.toolStepCount(msgs[j].parts);
      }
      final text = msgs[i].content.replaceAll('\n', ' ').trim();
      nodes.add(TimelineNode(
        preview: text.length > 18 ? '${text.substring(0, 18)}…' : text,
        toolSteps: steps,
      ));
    }
    return nodes;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.dispose();
    _messageController.dispose();
    _inputFocusNode.dispose();
    _scaffoldKey.currentState?.dispose();
    _networkSubscription?.cancel();
    _sessionStateSubscription?.cancel();
    _taskEventSub?.cancel();
    _networkResilience.dispose();
    _consolidationTimer?.cancel();
    
    // Cancel all active sessions
    for (final session in _sessions.values) {
      session.dispose();
    }
    _sessions.clear();
    _activeSession = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkSettingsChanged();
      _checkPendingToolState();
    }
  }

  @override
  void didChangeMetrics() {
    final views = WidgetsBinding.instance.platformDispatcher.views;
    final inset = views.isEmpty ? 0.0 : views.first.viewInsets.bottom;
    final opening = inset > _lastKeyboardInset + 1;
    _lastKeyboardInset = inset;
    // 键盘弹起会让消息列表可视区变矮。若用户原本停在底部，补一次滚底，
    // 否则最新消息会滑到输入框和键盘下面，看起来像被遮住。
    if (opening && !_userScrolledAway) _scrollToBottom();
  }

  Future<void> _checkSettingsChanged() async {
    final settings = SettingsRepository();
    final isConfigured = await settings.isConfigured();
    final settingsNotifier = ref.read(settingsChangedProvider);

    if (settingsNotifier.version != _lastSettingsVersion ||
        _isConfigured != isConfigured) {
      _lastSettingsVersion = settingsNotifier.version;
      if (mounted) {
        setState(() => _isConfigured = isConfigured);
      }
    }
  }

  Future<void> _initAndLoad() async {
    await ref.read(llmClientProvider.notifier).loadFromSettings();
    MemoryCache.instance.configure(client: ref.read(llmClientProvider));
    final settings = SettingsRepository();
    final isConfigured = await settings.isConfigured();
    if (mounted) {
      setState(() => _isConfigured = isConfigured);
      await _loadConversations();
      // Fix messages left in streaming/paused state by a previous crash
      final db = ref.read(databaseHelperProvider);
      final interruptedIds = await db.fixInterruptedMessages();
      _interruptedConvIds = interruptedIds.toSet();
      if (_currentConversationId == null && _conversations.isNotEmpty) {
        _currentConversationId = _conversations.first.id;
      }
      if (_currentConversationId != null) {
        await _loadMessages();
      }
    }
  }

  Future<void> _loadConversations() async {
    final repo = ref.read(chatRepositoryProvider);
    final convs = await repo.getConversations();

    if (mounted) {
      setState(() {
        _conversations = convs;
      });
    }
  }

  Future<void> _loadMessages() async {
    if (_currentConversationId == null) return;
    _activeSession = _ensureSession(_currentConversationId!);
    final repo = ref.read(chatRepositoryProvider);
    final db = ref.read(databaseHelperProvider);

    try {
      // 同时加载会话摘要和两层摘要
      final summary = await repo.getSummary(_currentConversationId!);
      // summaryUntilMs 之前的消息已进摘要，重启后不再全量回灌，避免超窗
      final ctxData = await repo.getContext(_currentConversationId!);
      final summaryUntilMs = ctxData?['summaryUntilMs'] as int?;
      // 上下文窗口边界属于当前会话，切换会话时先同步过来
      _summaryUntilMs = summaryUntilMs;

      // If session is still actively generating, keep in-memory messages.
      // But if the CancelToken was cancelled (stream ended in background),
      // force reload from DB since generation may have completed silently.
      final providerGenerating = ref.read(agentSessionProvider)[_currentConversationId] == true;
      final sessionGenerating = _session.isGenerating || providerGenerating;
      final isActuallyGenerating = sessionGenerating &&
          _session.cancelToken != null &&
          !_session.cancelToken!.isCancelled;
      if (!isActuallyGenerating) {
        // Ensure state is clean if generation stopped in background
        if (sessionGenerating) {
          _session.isGenerating = false;
          _session.isLoading = false;
          _session.sessionStateMachine.reset();
        }
        final msgs = await repo.getMessages(_currentConversationId!);
        debugPrint(
            '[Chat] Loaded ${msgs.length} messages for conversation $_currentConversationId');

        final Map<String, ChatMessage> uniqueMsgs = {};
        for (final msg in msgs) {
          uniqueMsgs[msg.id] = msg;
        }
        final dedupedMsgs = uniqueMsgs.values.toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));

        var loadedMsgs = dedupedMsgs;

        if (mounted) {
          setState(() {
            // UI 保留全量消息；压缩边界只作用于送模型的上下文窗口
            _messages = loadedMsgs;
            _currentSummary = summary ?? '';
            // Sync UI state with session's actual generating state
            _isGenerating = _session.isGenerating;
            _isLoading = _session.isLoading;
          });
          _contextManager.loadFromMessages(_contextMessages,
              summary: summary ?? '');
        }
      } else {
        // Session is still generating — keep live messages, just update metadata
        if (mounted) {
          setState(() {
            _currentSummary = summary ?? '';
            // Sync UI state with session's actual generating state
            _isGenerating = _session.isGenerating;
            _isLoading = _session.isLoading;
          });
        }
      }
      if (ctxData != null && ctxData['tokenCount'] is int) {
        final savedTokens = ctxData['tokenCount'] as int;
        if (savedTokens > 0) {
          _contextManager.currentTokens = savedTokens;
        }
      }
      _updateContextStatus();
      if (mounted) {
        _scrollToBottom();
      }
    } catch (e, stack) {
      debugPrint('[Chat] _loadMessages error: $e\n$stack');
    }
  }

  void _updateContextStatus() {
    final status = _contextManager.getStatus();
  }

  /// 发送消息到指定会话。conversationId 为 null 时使用当前会话。
  /// silent=true 时不在 UI 中显示消息（用于定时任务等后台执行）
  Future<void> _sendMessage(
      {String? conversationId,
      String? messageText,
      bool silent = false}) async {
    if (!_isConfigured) {
      // 不再强制跳转设置页，只做一次轻提示，跳转由用户主动点击
      if (!silent) {
        _showSnackBar(
          '还没有配置模型，先在「设置 → 模型与推理」添加 API 预设',
          action: SnackBarAction(
            label: '去设置',
            onPressed: () => widget.onNavigateToSettings?.call(),
          ),
        );
      }
      return;
    }

    if (_isLoading || _isGenerating) {
      return;
    }

    final text = messageText ?? _messageController.text.trim();
    if (text.isEmpty && !_hasPendingAttachment) return;

    if (text == '/压缩') {
      await _performManualCompress();
      _messageController.clear();
      return;
    }

    _messageController.clear();
    _interactivePrompt = null;
    _selectedIndices = {};

    // Determine target conversation and capture its session
    String? targetConvId = conversationId ?? _currentConversationId;
    // We don't know the conversation ID yet if it's a new one; we'll create it below

    // Save original state for silent/background mode
    final originalConversationId = _currentConversationId;
    final originalMessages = silent ? List<ChatMessage>.from(_messages) : null;

    // For silent sends, we'll use a dedicated session; for normal sends, the active session IS the target
    if (!silent && targetConvId != null) {
      _activeSession = _ensureSession(targetConvId);
    }

    // Capture the session reference that will be used throughout this method.
    // We'll resolve it fully after conversation creation below.
    ConversationSession? capturedSession;

    _sessionStateMachine.onSendStart();

    setState(() {
      _isLoading = true;
      _isGenerating = true;
      _backtrackTargetId = null;
      _originalQuestion = text;
    });
    _currentCancelToken?.cancel();
    final newCancelToken = CancelToken();
    _currentCancelToken = newCancelToken;
    _cancelTokenForNewSession = newCancelToken;

    try {
      await ref.read(llmClientProvider.notifier).loadFromSettings();
      final repo = ref.read(chatRepositoryProvider);

      // 切换到目标会话
      if (conversationId != null) {
        _currentConversationId = conversationId;
      }
      _currentConversationId ??= await repo.createConversation(
        text.length > 20 ? '${text.substring(0, 20)}...' : text);
      if (_currentConversationId == null) {
        throw StateError('创建会话失败 / Failed to create conversation');
      }

      // Resolve the captured session
      capturedSession = _ensureSession(_currentConversationId!);
      // 上下文窗口以当前 API 预设为准（不同 provider 差异很大）
      final activeConn =
          await SettingsRepository().getActiveConnection();
      capturedSession.contextManager.setContextLimit(activeConn.contextWindow);
      ChatRepository.apiContextLimit =
          capturedSession.contextManager.contextLimit;
      // Sync session state — for new conversations the earlier writes
      // went to the __new__ placeholder; re-apply to the real session.
      capturedSession.isLoading = true;
      capturedSession.isGenerating = true;
      capturedSession.cancelToken = _cancelTokenForNewSession ?? capturedSession.cancelToken;
      if (!silent) {
        _activeSession = capturedSession;
      }
      ref
          .read(agentSessionProvider.notifier)
          .setGenerating(_currentConversationId!, true);

      // 立即添加用户消息到 UI
      final userMsgId = 'user_${DateTime.now().millisecondsSinceEpoch}';

      final attachments = List<_AttachmentItem>.from(_attachments);
      final firstAttachment = attachments.isNotEmpty ? attachments.first : null;
      final extraInfo = attachments.length > 1
          ? attachments
              .skip(1)
              .map((a) => '[附件: ${a.fileName}]${a.extractedText ?? ""}')
              .join('\n')
          : null;
      final combinedExtracted = [
        if (firstAttachment?.extractedText != null)
          firstAttachment!.extractedText!,
        if (extraInfo != null) extraInfo
      ].join('\n');

      final userMsg = ChatMessage(
        id: userMsgId,
        conversationId: _currentConversationId!,
        role: MessageRole.user,
        content: text,
        createdAt: DateTime.now(),
        imageBase64: firstAttachment?.type == AttachmentType.image
            ? firstAttachment!.base64
            : null,
        fileName: firstAttachment?.fileName,
        fileType: firstAttachment?.type == AttachmentType.document
            ? 'document'
            : (firstAttachment?.base64 != null ? 'image' : null),
        mimeType: firstAttachment?.mimeType,
        fileSize: firstAttachment?.fileSize,
        extractedText: combinedExtracted.isNotEmpty ? combinedExtracted : null);

      // 保存临时变量供后续 API 调用
      final pendingImage = firstAttachment?.type == AttachmentType.image
          ? firstAttachment!.base64
          : null;
      final pendingFileName = firstAttachment?.fileName;
      final pendingMimeType = firstAttachment?.mimeType;
      final pendingFileSize = firstAttachment?.fileSize;
      final pendingType = firstAttachment?.type ?? AttachmentType.document;
      final pendingExtractedText =
          combinedExtracted.isNotEmpty ? combinedExtracted : null;
      _attachments.clear();

      // 创建临时的 assistant 消息用于流式显示
      final tempMsgId = 'temp_${DateTime.now().millisecondsSinceEpoch + 1}';
      String fullResponse = '';

      // 立即更新 UI 显示用户消息（去重）。必须在预发送压缩之前，
      // 否则压缩重建上下文列表时会漏掉当前消息，token 统计偏低。
      if (!_messages.any((m) => m.id == userMsgId)) {
        if (!mounted) return;
        setState(() {
          _messages.add(userMsg);
        });
        _scrollToBottom();
      }

      // 将用户消息加入上下文管理器
      _contextManager.confirmMessage(userMsg);
      final preSendStatus = _contextManager.getStatus();

      // 检查是否需要摘要（超过75%）。发送前先压缩，避免把窗口顶满；
      // 后台 silent 执行没有对应 UI 会话，跳过。
      if (_contextManager.needsSummary && !silent) {
        await _rollingSummarize();
      }

      // 引擎决策分析（可选，用于日志/调试）
      // history在此处未定义，移至流式响应前调用

      String fullResponseContent = '';
      if (pendingImage != null && pendingType != AttachmentType.document) {
        // 视觉模式：图片+文字一起分析，注入透镜到 prompt
        final baseVisionPrompt = text.isEmpty ? '请详细描述这张图片的内容' : text;
        final visionLens = _buildPersonaLens(baseVisionPrompt, false);
        final visionPrompt = visionLens.isEmpty
            ? baseVisionPrompt
            : '$visionLens\n\n$baseVisionPrompt';
        _isGenerating = true;
        setState(() {});

        try {
          fullResponse = await repo.sendMessage(
            conversationId: _currentConversationId!,
            message: visionPrompt,
            imageBase64: pendingImage,
            fileName: pendingFileName,
            fileType: 'image',
            mimeType: pendingMimeType,
            fileSize: pendingFileSize);
          fullResponseContent = fullResponse;
        } catch (e) {
          if (e.toString().contains('Token Plan')) {
            _showTokenPlanErrorBanner('图片理解需要 Token Plan 服务');
          }
          rethrow;
        }
        // 更新 UI 添加助手消息
        if (mounted) {
          final cleanContent = _cleanSystemTags(fullResponse);
          setState(() {
            _messages.add(ChatMessage(
              id: tempMsgId,
              conversationId: _currentConversationId!,
              role: MessageRole.assistant,
              content: cleanContent,
              createdAt: DateTime.now()));
          });
        }
      } else {
        // Build the message — for documents, prepend extracted text as context
        String fullMessage = text;
        if (pendingExtractedText != null && pendingExtractedText.isNotEmpty) {
          final docCtx = '[文件: $pendingFileName]\n\n$pendingExtractedText';
          fullMessage = text.isNotEmpty ? '$text\n\n$docCtx' : docCtx;
        }

        // 构建动态上下文（排除刚添加的用户消息，因为它会作为当前消息发送）
        final settings = SettingsRepository();
        // 稳定前缀进 system；易变内容（时间/透镜/技能目录）走尾巴，
        // 由 ChatRepository 追加在最后一个缓存断点之后
        final systemContent = silent
            ? await settings.buildTaskSystemContent()
            : await settings.buildSystemContent();
        final tailParts = <String>[
          silent ? settings.buildTaskDynamicTail() : settings.buildDynamicTail(),
          if (!silent) await _buildPersonaLensHybrid(fullMessage) + _buildSkillCatalog(),
        ];
        final dynamicTail =
            tailParts.where((s) => s.trim().isNotEmpty).join('\n\n');
        // 记忆/行为指令走消息层（BP3 之后），记忆写入不会作废 tools+system+历史前缀
        final contextBlocks = await settings.buildContextBlocks();
        final systemPrompt = systemContent;  // List<Map> → dynamic
        // 如果发送到非当前会话，加载目标会话的历史
        List<ChatMessage> historyMessages;
        String summaryForHistory = _currentSummary;
        if (conversationId != null &&
            conversationId != originalConversationId) {
          final targetMsgs = await repo.getMessages(conversationId);
          final targetCtx = await repo.getContext(conversationId);
          final targetBoundary = targetCtx?['summaryUntilMs'] as int?;
          final targetWindow = targetBoundary == null
              ? targetMsgs
              : targetMsgs
                  .where((m) =>
                      m.createdAt.millisecondsSinceEpoch >= targetBoundary)
                  .toList();
          historyMessages =
              targetWindow.isEmpty ? targetMsgs : targetWindow;
          summaryForHistory = await repo.getSummary(conversationId) ?? '';
        } else {
          final window = _contextMessages;
          historyMessages = window.length > 1
              ? window.sublist(0, window.length - 1)
              : <ChatMessage>[];
        }
        final history = ContextBuilder.buildContext(
          messages: historyMessages,
          summary: summaryForHistory.isNotEmpty ? summaryForHistory : null);

        // 引擎决策分析
        _analyzeEngineDecision(fullMessage, history);

        // beforeSend hook (may mask PII in message)
        final beforeSendCtx = HookContext(HookEvent.beforeSend, {
          'message': fullMessage,
          'conversationId': _currentConversationId,
        });
        await _hookPipeline.execute(HookEvent.beforeSend, beforeSendCtx);
        fullMessage = beforeSendCtx.data['message'] as String? ?? fullMessage;

        // PII 检测反馈
        if (beforeSendCtx.data['pii_masked'] == true) {
          final types =
              (beforeSendCtx.data['pii_types'] as List<dynamic>?)?.join('、') ??
                  '';
          _showSnackBar('已自动脱敏: $types', duration: const Duration(seconds: 2));
        }

        // 读取推理参数（各 provider 通用的保守默认值）
        final temperature = await settings.getTemperature();
        final maxTokens = await settings.getMaxTokens();
        final thinkingBudget = await settings.getThinkingBudget();
        final toolChoiceStr = await settings.getToolChoice();
        final toolChoice =
            toolChoiceStr == 'any' ? <String, dynamic>{'type': 'any'} : null;

        // 清除工具结果缓存（新一轮对话）
        ToolExecutor.clearResultCache();

        // 先保存用户消息，防止导航离开后丢失
        try {
          await repo.addMessage(
            _currentConversationId!,
            'user',
            fullMessage,
            fileName: pendingFileName,
            fileType:
                pendingType == AttachmentType.document ? 'document' : null,
            mimeType: pendingMimeType,
            fileSize: pendingFileSize,
            extractedText: pendingExtractedText);
          capturedSession!.suppressUserSave = true;
        } catch (e) {
          print('[chat] save user message failed: $e');
        }
        // 流式获取响应（原生 tool_use —— 内部处理工具调用循环）
          // 流式获取响应（原生 tool_use —— 内部处理工具调用循环）
          // Wrap executeTool to capture the session for background execution
          final sessionRef = capturedSession;
          final stream = repo.sendMessageStreamNative(
            conversationId: _currentConversationId!,
            message: fullMessage,
            systemPrompt: systemPrompt,
            dynamicTail: dynamicTail,
            contextBlocks: contextBlocks,
            history: history,
            fileName: pendingFileName,
            fileType:
                pendingType == AttachmentType.document ? 'document' : null,
            mimeType: pendingMimeType,
            fileSize: pendingFileSize,
            extractedText: pendingExtractedText,
            cancelToken: sessionRef.cancelToken,
            
            skipSaveUserMessage: sessionRef.suppressUserSave,
            executeTool: (toolName, args) =>
                _executeToolCallNativeForSession(sessionRef, toolName, args),
            temperature: temperature,
            maxTokens: maxTokens,
            thinkingBudgetTokens: thinkingBudget,
            toolChoice: toolChoice,
            messageId: tempMsgId,
            pauseToken: sessionRef.pauseToken,
            hookPipeline: _hookPipeline,
            activeSkills: _activeSkills,
            // 工具执行事件 → 立即刷新（单盒内工具组实时长出来）
            onToolEvent: (event) {
              if (!mounted || _activeSession != sessionRef) return;
              if (event.parts.isEmpty) return;
              final idx =
                  sessionRef.messages.indexWhere((m) => m.id == tempMsgId);
              if (idx >= 0) {
                sessionRef.messages[idx] = sessionRef.messages[idx]
                    .copyWith(parts: List.of(event.parts));
                setState(() {});
                _scrollToBottom();
              }
            });

          DateTime lastUpdate = DateTime.now();
          const minInterval = Duration(milliseconds: 300);
          String fullThinking = ''; // 完整思考内容
          capturedSession.streamInterrupted = false;
          sessionRef.pauseToken.resume(); // 重置暂停状态
          capturedSession.transitionState(StreamState.streaming);
          capturedSession.lastPartialSave = DateTime.now();


          bool firstTokenEmitted = false;

          try {
            await for (final msg in stream) {
              // Signal first token to state machine (unlocks input once streaming confirmed)
              if (!firstTokenEmitted && (msg.content.isNotEmpty || msg.thinking != null)) {
                firstTokenEmitted = true;
                capturedSession.sessionStateMachine.onFirstToken();
              }

              final now = DateTime.now();
              final shouldUpdate = now.difference(lastUpdate) >= minInterval;

              // 累积回复内容
              fullResponseContent = msg.content;
              if (msg.thinking != null) {
                fullThinking = msg.thinking!;
              }

              if (!mounted) break;

              // conversationId 可能已被压缩等操作清除
              if (_currentConversationId == null) {
                break;
              }

              final existingIndex =
                  capturedSession.messages.indexWhere((m) => m.id == tempMsgId);

              final streamingMsg = ChatMessage(
                id: tempMsgId,
                conversationId: _currentConversationId!,
                role: MessageRole.assistant,
                content: msg.content,
                createdAt: DateTime.now(),
                thinking: msg.thinking,
                parts: msg.parts);

              if (existingIndex >= 0) {
                capturedSession.messages[existingIndex] = streamingMsg;
              } else {
                capturedSession.messages.add(streamingMsg);
              }

              if (shouldUpdate &&
                  mounted &&
                  _activeSession == capturedSession) {
                lastUpdate = now;
                setState(() {});
                _scrollToBottom();
              }

              // 增量保存 partial content（每 300ms 保存一次）
              if (capturedSession.lastPartialSave != null &&
                  now.difference(capturedSession.lastPartialSave!) >=
                      _minSaveInterval) {
                await repo.updatePartialMessage(
                  messageId: tempMsgId,
                  conversationId: _currentConversationId!,
                  partialContent: msg.content,
                  tokenOffset:
                      capturedSession.contextManager.estimateMessageTokens(
                    ChatMessage(
                        id: tempMsgId,
                        conversationId: _currentConversationId!,
                        role: MessageRole.assistant,
                        content: msg.content,
                        createdAt: DateTime.now())),
                  isTruncated: true,
                  streamState: StreamState.paused.name);
                capturedSession.lastTruncatedMessageId = tempMsgId;
                capturedSession.lastTruncatedContent = msg.content;
                capturedSession.lastPartialSave = now;
              }
            }

            // 清理系统标记，避免暴露给用户
            final cleanContent = _cleanSystemTags(fullResponseContent);
            if (cleanContent != fullResponseContent) {
              final existingIndex =
                  capturedSession.messages.indexWhere((m) => m.id == tempMsgId);
              if (existingIndex >= 0) {
                capturedSession.messages[existingIndex] = capturedSession
                    .messages[existingIndex]
                    .copyWith(content: cleanContent);
              }
            }

            if (capturedSession.streamInterrupted) {
              // 用户主动暂停：保留 lastTruncatedMessageId，让"继续生成"入口立刻出现
              capturedSession.transitionState(StreamState.paused);
            } else {
              capturedSession.transitionState(StreamState.completed);
              capturedSession.lastTruncatedMessageId = null;
              capturedSession.lastTruncatedContent = null;
            }
          } catch (e, st) {
            print('[Chat] stream error: $e\n$st');
            // 暂停导致的取消：如果 streamInterrupted 已设置，说明是用户主动暂停
            if (capturedSession.streamInterrupted) {
              if (mounted && _activeSession == capturedSession) {
                setState(() {
                  capturedSession!.isGenerating = false;
                  _isGenerating = false;
                  _isLoading = false;
                });
              } else {
                capturedSession.isGenerating = false;
                _isGenerating = false;
                _isLoading = false;
              }
              return;
            }
            capturedSession.transitionState(StreamState.failed);
            await ref.read(llmClientProvider.notifier).loadFromSettings();
            // 保留部分内容，标记为失败状态让用户可以重试
            final existingIndex =
                capturedSession.messages.indexWhere((m) => m.id == tempMsgId);
            if (existingIndex >= 0 && fullResponseContent.isNotEmpty) {
              capturedSession.messages[existingIndex] =
                  capturedSession.messages[existingIndex].copyWith(
                streamState: 'failed',
                isTruncated: true);
            }
            if (mounted) {
              final errStr = e.toString();
              if (errStr.contains('连接超时') ||
                  errStr.contains('网络错误') ||
                  errStr.contains('Connection')) {
                _showError('网络连接失败，请检查网络后重试');
              } else if (errStr.contains('接收响应超时')) {
                _showError('响应超时，请重试');
              } else {
                _showError(
                    '响应异常: ${errStr.length > 60 ? '${errStr.substring(0, 60)}...' : errStr}');
              }
            }
          }

          // 如果是被中断的流式响应，跳过后续的自动处理流程
          if (capturedSession.streamInterrupted) {
            _interactivePrompt = null;
            _selectedIndices = {};
            if (mounted && _activeSession == capturedSession) {
              setState(() {
                capturedSession!.isGenerating = false;
                _isGenerating = false;
                _isLoading = false;
              });
            } else {
              capturedSession.isGenerating = false;
              _isGenerating = false;
              _isLoading = false;
            }
            return;
          }

          // 流式结束后，检查上下文状态
          final postStreamStatus = capturedSession.contextManager.getStatus();

          // 如果达到75%阈值，保留最近消息 + 对旧消息生成滚动摘要。
          // 只在用户仍停留在完成的这个会话时压缩：_rollingSummarize 操作的是
          // 当前会话，切走后压缩会把新会话提前摘要掉。
          if (postStreamStatus.needsSummary &&
              capturedSession.messages.length > 4 &&
              mounted &&
              _activeSession == capturedSession &&
              _currentConversationId == capturedSession.conversationId) {
            await _rollingSummarize();
          }

          // 最终更新 (only if user is still viewing this session)
          if (mounted && _activeSession == capturedSession) {
            setState(() {});
            _scrollToBottom();
          }

      // afterReceive hook + 状态机完成
      await _hookPipeline.execute(
          HookEvent.afterReceive,
          HookContext(HookEvent.afterReceive, {
            'conversationId': _currentConversationId,
            'success': !capturedSession.streamInterrupted,
          }));
      capturedSession.sessionStateMachine.onStreamDone();
      // Reset state machine to idle so input box is re-enabled
      capturedSession.sessionStateMachine.reset();

      await _loadConversations();
      }
    } finally {
      // Guard: capturedSession may be null if createConversation() failed
      if (capturedSession == null) {
        _isGenerating = false;
        _isLoading = false;
        _sessionStateMachine.reset();
        if (mounted) {
          _messageController.clear();
          _attachments.clear();
        }
        return;
      }

      capturedSession!.suppressUserSave = false;

      // Clean up session state
      capturedSession!.isLoading = false;
      capturedSession!.isGenerating = false;
      _isGenerating = false;
      _isLoading = false;
      ref
          .read(agentSessionProvider.notifier)
          .setGenerating(capturedSession!.conversationId, false);
      capturedSession!.sessionStateMachine.reset();

      // 恢复原始会话
      if (silent && originalConversationId != null) {
        _currentConversationId = originalConversationId;
      }

      if (mounted) {
        // Only call setState if user is viewing this session
        final isActive = _activeSession == capturedSession;
        if (isActive) {
          setState(() {
            _messageController.clear();
            _attachments.clear();

            // 恢复原始消息列表
            if (silent && originalMessages != null) {
              capturedSession!.messages = originalMessages;
              // 添加简短通知
              final taskTitle =
                  text.length > 30 ? '${text.substring(0, 30)}...' : text;
              capturedSession!.messages.add(ChatMessage(
                id: 'task_notify_${DateTime.now().millisecondsSinceEpoch}',
                conversationId: _currentConversationId ?? '',
                role: MessageRole.assistant,
                content: '⏰ $taskTitle — 已完成，回复保存到定时任务记录。',
                createdAt: DateTime.now()));
            }
          });
        } else {
          _messageController.clear();
          _attachments.clear();
          if (silent && originalMessages != null) {
            capturedSession!.messages = originalMessages;
          }
        }
        if (!silent) {
          _saveContextToDb();
        }
      }
    }

    // 工具可能在生成过程中写入任务卡；生成结束后统一回读数据库，
    // 让任务卡与最终回复处于同一条已落盘的消息链上。
    if (!silent && mounted && _activeSession == capturedSession) {
      await _loadMessages();
    }
  }

  Future<void> _performManualCompress() async {
    if (_currentConversationId == null) {
      _showSnackBar('请先发送一条消息');
      return;
    }

    final status = _contextManager.getStatus();
    if (_messages.length < 2) {
      _showSnackBar('消息太少，无需压缩');
      return;
    }

    // 确认压缩
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: PixelTheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: PixelTheme.pixelBorder, width: 2)),
        title: const Row(
          children: [
            Icon(Icons.compress, color: PixelTheme.primary, size: 20),
            SizedBox(width: 8),
            Text('🔒 上下文压缩',
                style: TextStyle(fontFamily: 'monospace', fontSize: 16)),
          ]),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('当前上下文: ${status.description}',
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
            const SizedBox(height: 8),
            Text('消息数量: ${_messages.length}',
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
            const SizedBox(height: 12),
            const Text('将旧消息压缩为摘要，注入上下文。消息记录永久保留不会删除。',
                style: TextStyle(fontFamily: 'monospace', fontSize: 12)),
          ]),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消', style: TextStyle(fontFamily: 'monospace'))),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('压缩', style: TextStyle(fontFamily: 'monospace'))),
        ]));

    if (confirmed != true) return;

    setState(() {
      _isLoading = true;
      _isGenerating = false;
    });
    try {
      await _rollingSummarize();
      final afterStatus = _contextManager.getStatus();

      if (mounted) {
        _showSnackBar('压缩完成: ${afterStatus.description}');
      }
    } catch (e, st) {
      if (mounted) {
        _showError('压缩失败: $e');
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _stopGenerating() {
    // 先暂停，阻断所有信息传给智能体
    _pauseToken.pause();
    _currentCancelToken?.cancel();
    _currentCancelToken = null;
    _streamInterrupted = true;
    if (_currentConversationId != null) {
      ref
          .read(agentSessionProvider.notifier)
          .setGenerating(_currentConversationId!, false);
    }
    _session.isGenerating = false;
    setState(() {
      _isLoading = false;
      _isGenerating = false;
    });
    _sessionStateMachine.reset();
  }

  /// 处理继续生成（断点恢复）
  Future<void> _handleResume(String truncatedMessageId) async {
    final repo = ref.read(chatRepositoryProvider);
    final truncatedMsg = _messages.firstWhere(
      (m) => m.id == truncatedMessageId,
      orElse: () => throw Exception(
          'Message not found: $truncatedMessageId / 消息不存在: $truncatedMessageId'));

    // 检查是否有依赖此消息的后续消息
    final dependentMessages = _messages
        .where(
          (m) => m.dependsOn == truncatedMessageId)
        .toList();

    if (dependentMessages.isNotEmpty) {
      // 存在依赖消息，提示用户。只有确认"继续生成"才清除它们；
      // 取消则什么都不做，既不删消息也不发起恢复。
      final shouldResume = await _showContextConflictDialog();
      if (!shouldResume) return;
      for (final dep in dependentMessages) {
        await repo.deleteMessage(dep.id);
        _messages.removeWhere((m) => m.id == dep.id);
      }
      _contextManager.loadFromMessages(_contextMessages, summary: _currentSummary);
      setState(() {});
    }

    // 构造恢复请求
    _transitionState(StreamState.resumed);

    // 加载 checkpoint 中的完整上下文（如果存在）
    final checkpoint = await repo.getPauseCheckpoint(truncatedMessageId);
    final useCheckpointMode =
        checkpoint != null && checkpoint['context_data'] != null;

    // 简单的继续 prompt（即使有 checkpoint 也保留，用于追加新内容）
    final resumeContent = useCheckpointMode
        ? '请继续输出上一次中断后的内容，保持自然衔接。'
        : '请继续输出上一次中断后的内容，保持自然衔接。\n\n--- 已生成内容 ---\n${truncatedMsg.partialContent ?? truncatedMsg.content}\n--- 结束 ---';

    // 创建新的助手消息，标记依赖
    final newMsgId = 'resume_${DateTime.now().millisecondsSinceEpoch}';
    final resumeMsg = ChatMessage(
      id: newMsgId,
      conversationId: _currentConversationId!,
      role: MessageRole.assistant,
      content: '',
      createdAt: DateTime.now(),
      streamState: StreamState.streaming.name,
      dependsOn: truncatedMessageId,
      messageVersion: 1);

    _messages.add(resumeMsg);
    _recordDependency(truncatedMessageId, newMsgId);

    // 更新截断消息的版本
    await repo.updateMessageVersion(
        truncatedMessageId, truncatedMsg.messageVersion + 1);

    setState(() {
      _isGenerating = true;
      _isLoading = true;
    });
    _session.isGenerating = true;
    ref
        .read(agentSessionProvider.notifier)
        .setGenerating(_currentConversationId!, true);

    final sessionRef = _session;
    final resumeCancelToken = CancelToken();
    sessionRef.cancelToken = resumeCancelToken;
    sessionRef.pauseToken.resume();
    ToolExecutor.clearResultCache();

    try {
      // 获取系统提示词
      final settings = SettingsRepository();
      final systemPrompt = await settings.buildSystemContent();
      final temperature = await settings.getTemperature();
      final maxTokens = await settings.getMaxTokens();
      final thinkingBudget = await settings.getThinkingBudget();
      final toolChoiceStr = await settings.getToolChoice();
      final toolChoice =
          toolChoiceStr == 'any' ? <String, dynamic>{'type': 'any'} : null;

      // 流式发送（resumeFromCheckpoint=true 时跳过 history 构建，直接用 checkpoint 的 apiMessages）
      final stream = repo.sendMessageStreamNative(
        conversationId: _currentConversationId!,
        // checkpoint 模式也要带上"继续输出"指令：上下文来自快照，
        // 需要这条 user 消息告诉模型从断点续写，而不是重新作答。
        message: resumeContent,
        systemPrompt: systemPrompt,
        dynamicTail: settings.buildDynamicTail(),
        contextBlocks: await settings.buildContextBlocks(),
        history: useCheckpointMode
            ? null
            : _buildContextWithoutTruncated(truncatedMessageId),
        
        temperature: temperature,
        maxTokens: maxTokens,
        thinkingBudgetTokens: thinkingBudget,
        // 续写时模型仍可能调用工具，必须接真实执行器，否则会拿到失败结果反复重试
        executeTool: (toolName, args) =>
            _executeToolCallNativeForSession(sessionRef, toolName, args),
        messageId: newMsgId,
        cancelToken: resumeCancelToken,
        pauseToken: sessionRef.pauseToken,
        // 快照写入时用的是被中断消息 id，新消息 id 查不到 checkpoint
        resumeCheckpointId: useCheckpointMode ? truncatedMessageId : null,
        skipSaveUserMessage: true,
        resumeFromCheckpoint: useCheckpointMode,
        hookPipeline: _hookPipeline,
        activeSkills: _activeSkills,
        onToolEvent: (event) {
          if (!mounted || _activeSession != sessionRef) return;
          if (event.parts.isEmpty) return;
          final idx = sessionRef.messages.indexWhere((m) => m.id == newMsgId);
          if (idx >= 0) {
            sessionRef.messages[idx] = sessionRef.messages[idx]
                .copyWith(parts: List.of(event.parts));
            setState(() {});
            _scrollToBottom();
          }
        });

      DateTime lastUpdate = DateTime.now();
      const minInterval = Duration(milliseconds: 50);

      await for (final chunk in stream) {
        final now = DateTime.now();
        final shouldUpdate = now.difference(lastUpdate) >= minInterval;

        // 更新消息内容
        final index = _messages.indexWhere((m) => m.id == newMsgId);
        if (index >= 0) {
          _messages[index] = _messages[index].copyWith(
            content: chunk.content,
            partialContent: chunk.content);
        }

        if (shouldUpdate) {
          lastUpdate = now;
          setState(() {});
          _scrollToBottom();
        }
      }

      _transitionState(StreamState.completed);
      _onMessageCompleted(newMsgId);

      // 流结束时 finalizeStreamMessage 已用 newMsgId 落库，这里只补版本依赖，
      // 不能再 addMessage，否则同一条回答会存两份。
      await repo.updateMessageDependsOn(newMsgId, truncatedMessageId);

      // 更新原始截断消息为已完成
      await repo.updatePartialMessage(
        messageId: truncatedMessageId,
        conversationId: _currentConversationId!,
        partialContent: truncatedMsg.partialContent ?? truncatedMsg.content,
        tokenOffset: truncatedMsg.tokenOffset,
        isTruncated: false,
        streamState: StreamState.completed.name);
      // 快照已被消费，删除避免 pause_checkpoints 持续膨胀
      if (useCheckpointMode) {
        await repo.deletePauseCheckpoint(truncatedMessageId);
      }
      _lastTruncatedMessageId = null;
      _lastTruncatedContent = null;
      // Refresh drawer indicator — may clear the warning icon
      await _refreshInterruptedStatus();
    } catch (e) {
      print('[chat] error: $e');
      _transitionState(StreamState.failed);
      if (mounted) {
        _showError('恢复失败: $e');
      }
    } finally {
      if (mounted) {
        setState(() {
          _isGenerating = false;
          _isLoading = false;
        });
      }
      _session.isGenerating = false;
      _session.isLoading = false;
      if (_currentConversationId != null) {
        ref
            .read(agentSessionProvider.notifier)
            .setGenerating(_currentConversationId!, false);
      }
    }
  }

  /// 构建排除指定消息的上下文
  List<Map<String, String>> _buildContextWithoutTruncated(String? excludeId) {
    final result = <Map<String, String>>[];
    for (final msg in _contextMessages) {
      if (msg.id == excludeId) continue;
      // 对于截断中的消息，优先用 partialContent；跳过空内容消息
      final content = msg.partialContent?.isNotEmpty == true
          ? msg.partialContent!
          : msg.content;
      if (content.isEmpty) continue;
      result.add({'role': msg.role.name, 'content': content});
    }
    return result;
  }

  /// 显示上下文冲突对话框
  Future<bool> _showContextConflictDialog() async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: PixelTheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: PixelTheme.pixelBorder, width: 2)),
        title: const Text('⚠️ 上下文冲突'),
        content: const Text(
          '检测到截断消息后有后续消息，继续生成可能会导致上下文不一致。\n\n'
          '是否清除后续消息并继续生成？',
          style: TextStyle(fontFamily: 'monospace')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('继续生成')),
        ]));
    return result ?? false;
  }

  /// Scheme 1: 工具执行确认对话框 — 改为 Overlay 叠加视图，显示在输入框上方

  /// 弹出工具菜单（文件管理、定时任务、浏览器）
  void _showToolsMenu(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgColor = isDark ? PixelTheme.darkSurface : Colors.white;
    final textColor =
        isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary;
    final iconColor =
        isDark ? PixelTheme.darkSecondaryText : PixelTheme.textSecondary;

    _inputFocusNode.unfocus();
    showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(9999, 48, 16, 0),
      color: bgColor,
      elevation: 4,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      items: [
        PopupMenuItem(
          value: 'file',
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.folder_outlined, size: 18, color: iconColor),
              const SizedBox(width: 8),
              Text('文件管理',
                  style: TextStyle(
                      fontFamily: 'monospace', fontSize: 12, color: textColor)),
            ])),
        PopupMenuItem(
          value: 'task',
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.schedule, size: 18, color: iconColor),
              const SizedBox(width: 8),
              Text('定时任务',
                  style: TextStyle(
                      fontFamily: 'monospace', fontSize: 12, color: textColor)),
            ])),
      ]).then((value) {
      switch (value) {
        case 'file':
          FileTreeModal.show(context);
        case 'task':
          TaskPanel.show(context,
              originConversationId: _currentConversationId)
              .then((_) {
            if (mounted) _loadMessages();
          });
      }
    });
  }

  /// 处理截断恢复按钮点击
  void _onResumeTruncation(ChatMessage message) {
    if (_isGenerating) {
      _showSnackBar('正在生成中，请稍后');
      return;
    }
    _handleResume(message.id);
  }

  /// 处理结束截断（用户选择不继续）
  void _onDismissTruncation(String messageId) {
    final index = _messages.indexWhere((m) => m.id == messageId);
    if (index >= 0) {
      _messages[index] = _messages[index].copyWith(
        streamState: StreamState.completed.name);
      setState(() {});
    }
    _refreshInterruptedStatus();
  }

  /// 检查当前会话是否还有中断消息，更新抽屉指示器
  Future<void> _refreshInterruptedStatus() async {
    if (_currentConversationId == null) return;
    final db = ref.read(databaseHelperProvider);
    final hasInterrupted =
        await db.hasInterruptedMessages(_currentConversationId!);
    if (!hasInterrupted) {
      _interruptedConvIds.remove(_currentConversationId!);
    }
  }

  /// 优化提示词
  Future<void> _optimizePrompt() async {
    final text = _messageController.text.trim();
    if (text.isEmpty) {
      _showSnackBar('请先输入内容');
      return;
    }

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final scaffoldMessenger = ScaffoldMessenger.of(context);

    // 显示顶 部 SnackBar（处理优化中状态）
    final optimizationSnackBar = SnackBar(
      margin: const EdgeInsets.all(16),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      backgroundColor: isDark ? PixelTheme.darkSurface : PixelTheme.surface,
      content: Row(
        children: [
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              valueColor: AlwaysStoppedAnimation(
                  isDark ? PixelTheme.darkPrimary : PixelTheme.primary))),
          const SizedBox(width: 12),
          Text(
            '正在优化提示词...',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 13,
              color:
                  isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary)),
        ]),
      duration: const Duration(seconds: 30));

    scaffoldMessenger.showSnackBar(optimizationSnackBar);

    setState(() {
      _isLoading = true;
      _isGenerating = false;
    });

    try {
      await ref.read(llmClientProvider.notifier).loadFromSettings();
      final client = ref.read(llmClientProvider);

      const optimizePrompt = '<instructions>\n'
          '改进以下提示词，使其更清晰、具体、可执行。\n'
          '保留原意和所有关键信息，不要添加用户没提到的功能或需求。\n'
          '- 模糊措辞 → 具体描述（"搞好一点" → "对齐间距，统一字体大小"）\n'
          '- 缺少约束 → 补充必要限定（范围、数量、格式、受众）\n'
          '- 结构混乱 → 拆分为清晰的步骤或要点\n'
          '- 冗长重复 → 合并同类信息，删废话\n'
          '回复规则：只输出优化后的完整文本，不加任何解释、标签、标记。\n'
          '</instructions>\n\n'
          '<content>\n'
          'TEXT_PLACEHOLDER\n'
          '</content>';


      var raw = await client.chatCollect(
        optimizePrompt.replaceFirst('TEXT_PLACEHOLDER', text),
        history: []);

      // 过滤思考内容（最快方法：正则移除所有<think>...</think>块）
      raw = _filterThinking(raw);

      // 移除任何残留的XML标签
      raw = raw.replaceAll(RegExp(r'<\/?[a-zA-Z][^>]*>'), '');
      // 移除优化提示词模板残留
      raw = raw.replaceAll(
          RegExp(r'\[OPTIMIZED\]|\[/OPTIM\]|\[/OPTIMIZED\]|\[TIPS\]|\[/TIPS\]'),
          '');
      raw = raw.trim();

      if (mounted && raw.isNotEmpty) {
        // 直接填充到输入框
        _messageController.text = raw;
        _messageController.selection =
            TextSelection.collapsed(offset: raw.length);

        // 隐藏处理中 SnackBar，显示成功 SnackBar
        scaffoldMessenger.hideCurrentSnackBar();
        scaffoldMessenger.showSnackBar(
          SnackBar(
            margin: const EdgeInsets.all(16),
            behavior: SnackBarBehavior.floating,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            backgroundColor:
                isDark ? PixelTheme.darkSurface : PixelTheme.surface,
            content: Row(
              children: [
                Icon(Icons.check_circle,
                    color: isDark ? PixelTheme.darkPrimary : PixelTheme.primary,
                    size: 18),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '已填充到输入框',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 13,
                      color: isDark
                          ? PixelTheme.darkPrimaryText
                          : PixelTheme.textPrimary))),
              ]),
            duration: const Duration(seconds: 2)));
      }
    } catch (e) {
      print('[chat] error: $e');
      scaffoldMessenger.hideCurrentSnackBar();
      if (mounted) {
        scaffoldMessenger.showSnackBar(
          SnackBar(
            margin: const EdgeInsets.all(16),
            behavior: SnackBarBehavior.floating,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            backgroundColor:
                isDark ? const Color(0xFF2D1B1B) : const Color(0xFFFEF2F2),
            content: Row(
              children: [
                const Icon(Icons.error_outline,
                    color: PixelTheme.error, size: 18),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '优化失败: $e',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 13,
                      color: isDark
                          ? PixelTheme.darkPrimaryText
                          : PixelTheme.textPrimary))),
              ]),
            duration: const Duration(seconds: 3)));
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  Widget _buildConversationDrawer() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final screenWidth = MediaQuery.of(context).size.width;

    return Drawer(
      width: screenWidth * 0.6,
      backgroundColor: isDark ? PixelTheme.darkSurface : PixelTheme.surface,
      elevation: 0,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
      child: _ConversationDrawerContent(
        conversations: _conversations,
        currentConversationId: _currentConversationId,
        interruptedConvIds: _interruptedConvIds,
        onSelectConversation: (conv) {
          Navigator.pop(context);
          _saveContextToDb(); // Save current context before switching away
          // NOTE: Don't cancel the old session's token — let it keep running in background
          setState(() {
            _currentConversationId = conv.id;
            _currentSummary = conv.summary ?? '';
            _userScrolledAway = false;
          });
          _loadMessages(); // Creates/activates session for this conversation
        },
        onDeleteConversation: (conv) async {
          // If this conversation has a running agent, cancel it first
          final session = _sessions[conv.id];
          if (session != null && session.isGenerating) {
            session.cancelToken?.cancel();
            ref
                .read(agentSessionProvider.notifier)
                .setGenerating(conv.id, false);
          }
          _sessions.remove(conv.id);
          await ref.read(chatRepositoryProvider).deleteConversation(conv.id);
          if (_currentConversationId == conv.id) {
            if (mounted) {
              setState(() {
                _currentConversationId = null;
                _messages = [];
                _summaryUntilMs = null;
              });
            }
          }
          await _loadConversations();
        }));
  }

  /// Reset UI state for a fresh conversation. Does NOT cancel the old session's
  /// CancelToken — background agents keep running independently.
  void _resetChatState() {
    // Don't cancel _currentCancelToken — let background sessions keep running
    _currentCancelToken = null;
    _isLoading = false;
    _isGenerating = false;
    _currentStreamState = StreamState.idle;
    _streamInterrupted = false;
    _streamingContent.clear();
    _attachments.clear();
    _messageController.clear();
    _contextManager.reset();
    _summaryUntilMs = null;
    
    
    
    _activeLenses.clear();
    _lensDecayCounter = 0;
    _activeSkills.clear();
    _skillDecayCounters.clear();
    _lastInjectedSkills.clear();
    _skillUsageThisTurn.clear();
    MemoryCache.instance.remove(_memCategory, 'active_skills');
    MemoryCache.instance.remove(_memCategory, 'skill_decay');
  }

  Future<void> _saveContextToDb(
      {int? summaryUntilMs, bool clearSummaryUntilMs = false}) async {
    if (_currentConversationId == null) return;
    try {
      final repo = ref.read(chatRepositoryProvider);
      final status = _contextManager.getStatus();
      await repo.saveContext(
        _currentConversationId!,
        tokenCount: status.usedTokens,
        messageCount:
            _contextMessages.where((m) => m.role != MessageRole.tool).length,
        summaryUntilMs: summaryUntilMs,
        clearSummaryUntilMs: clearSummaryUntilMs);
    } catch (e) {
      print('[chat] error: $e');
      // Silently fail — context save is best-effort, not critical
    }
  }

  Timer? _consolidationTimer;

  Future<void> _newConversation() async {
    await _saveContextToDb();
    // Don't cancel old session's token — let it keep running in background
    _currentConversationId = null;
    // Create a fresh placeholder session for empty state
    _activeSession = ConversationSession(conversationId: '__new__');
    _attachments.clear();
    _messageController.clear();
    
    
    _isGenerating = false;
    MemoryCache.instance.remove(_memCategory, 'active_skills');
    MemoryCache.instance.remove(_memCategory, 'skill_decay');
    setState(() {});
    await _loadConversations();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
        settingsChangedProvider, (prev, next) => _checkSettingsChanged());
    ref.listen(pendingChatInputProvider, (prev, next) {
      if (next != null && next.isNotEmpty) {
        _messageController.text = next;
        ref.read(pendingChatInputProvider.notifier).state = null;
      }
    });
    ref.listen<int>(navigationIndexProvider, (prev, next) {
      if (prev == 0 && next != 0) {
        _inputFocusNode.unfocus();
      }
    });
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textColor =
        isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary;
    final iconColor =
        isDark ? PixelTheme.darkSecondaryText : PixelTheme.textSecondary;
    final dividerColor = isDark
        ? PixelTheme.darkBorderSubtle
        : Colors.grey.withValues(alpha: 0.12);

    return Stack(children: [
      Scaffold(
        key: _scaffoldKey,
        resizeToAvoidBottomInset: false,
        drawer: _buildConversationDrawer(),
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              // 自定义顶部栏 - 44dp 紧凑高度
              Container(
                height: 44,
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Row(
                  children: [
                    // 菜单按钮
                    PixelTopBarButton(
                      icon: Icons.menu,
                      onTap: () {
                        _inputFocusNode.unfocus();
                        _scaffoldKey.currentState?.openDrawer();
                      },
                      iconColor: iconColor),
                    // 标题（Expanded 居中）
                    const Expanded(child: SizedBox.shrink()),
                    // 新建会话按钮
                    PixelTopBarButton(
                      icon: Icons.add,
                      onTap: _newConversation,
                      iconColor: iconColor),
                    const SizedBox(width: 4),
                    // 工具菜单（文件管理、定时任务、浏览器）
                    PixelTopBarButton(
                      icon: Icons.more_horiz,
                      onTap: () => _showToolsMenu(context),
                      iconColor: iconColor),
                  ])),
              // 底部分割线
              Divider(height: 1, thickness: 0.5, color: dividerColor),
              // Token Plan 错误横幅
              if (_tokenPlanErrorMessage != null)
                _TokenPlanBanner(
                  message: _tokenPlanErrorMessage!,
                  onDismiss: _dismissTokenPlanBanner),
              // 内容区域
              Expanded(
                child: Column(
                  children: [
                    Expanded(
                      child: _messages.isEmpty
                          ? _buildEmptyState()
                          : _buildMessageList()),
                    if (_interactivePrompt != null) _buildInteractiveCard(),
                    _buildAttachmentPreview(),
                    _buildInputArea(),
                  ])),
            ]))),
    ]);
  }

  String _buildPersonaLens(String userMessage, bool silent) {
    if (silent) return '';
    // 快速通道：仅关键词（用于视觉模式等同步场景）
    final personas = PersonaRegistry.detect(userMessage);
    if (personas.isEmpty) return '';
    return PersonaRegistry.buildLensPrompt(personas);
  }

  /// 混合透镜检测（带粘性）：同话题延续透镜，话题切才重新检测
  Future<String> _buildPersonaLensHybrid(String userMessage) async {
    // ── 粘性延续：当前话题是否延续上轮透镜 ──
    if (_activeLenses.isNotEmpty && _lensDecayCounter < _lensDecayMax) {
      final quick = PersonaRegistry.detectHybrid(userMessage);
      final quickIds = quick.map((s) => s.persona.id).toSet();
      final overlap = _activeLenses.intersection(quickIds);
      if (overlap.isNotEmpty || quick.isEmpty) {
        // 话题延续：重用上轮透镜
        _lensDecayCounter = 0;
        final personas = _activeLenses
            .map((id) => PersonaRegistry.all.firstWhere((p) => p.id == id))
            .toList();
        return PersonaRegistry.buildLensPrompt(personas);
      }
      // 话题切换 → 衰减
      _lensDecayCounter++;
    }

    // ── 重新检测 ──
    final scored = PersonaRegistry.detectHybrid(userMessage);
    if (scored.isEmpty) {
      _activeLenses.clear();
      _lensDecayCounter = 0;
      return '';
    }

    final first = scored.first;
    List<Persona> selected;

    if (first.confidence == LensConfidence.direct) {
      selected = scored.map((s) => s.persona).toList();
    } else {
      try {
        final client = ref.read(llmClientProvider);
        final result = await _classifyLenses(client, userMessage, scored);
        if (result.isNotEmpty) {
          // Parse back to personas (result is a prompt string, extract by checking ids)
          selected = scored
              .where((s) => result.contains(s.persona.id))
              .map((s) => s.persona)
              .toList();
          if (selected.isEmpty) selected = [first.persona];
        } else {
          selected = [first.persona];
        }
      } catch (_) {
        selected = [first.persona];
      }
    }

    // 更新粘性状态
    _activeLenses = selected.map((p) => p.id).toSet();
    _lensDecayCounter = 0;
    return PersonaRegistry.buildLensPrompt(selected);
  }

  Future<String> _classifyLenses(
    LlmClient client,
    String userMessage,
    List<ScoredPersona> candidates) async {
    final ids = candidates.map((s) => s.persona.id).join(', ');
    final labels = candidates
        .map((s) => '${s.persona.id}(${s.persona.lensLabel})')
        .join(', ');
    final response = await client.chatCollect(
      '''从以下思维透镜中选择最适合回答这个问题的 1-2 个（只回复 id，逗号分隔，不要解释）：
$labels

用户: $userMessage
透镜:''',
      systemPrompt: '你是精准的意图分类器。只看用户问题的本质，不看表面用词。只回复 id。',
      maxTokens: 20,
      thinkingBudgetTokens: 0);

    // Parse: extract only valid persona IDs
    final resultIds = <String>{};
    for (final c in candidates) {
      if (response.contains(c.persona.id)) resultIds.add(c.persona.id);
    }
    if (resultIds.isEmpty) return '';

    final selected = candidates
        .where((s) => resultIds.contains(s.persona.id))
        .map((s) => s.persona)
        .take(2)
        .toList();
    return PersonaRegistry.buildLensPrompt(selected);
  }

  /// 技能透镜：关键词初筛 + 跨轮持久化 + 多技能竞争 + 反馈学习
  ///
  /// 1. 从 MemoryCache 恢复上轮已激活的技能（跨轮粘性）
  /// 2. 对当前消息做关键词匹配，计算评分
  /// 3. 合并活跃集 + 新匹配 → 按评分排序 → 最多注入 3 个完整提示
  /// 4. 未匹配的活跃技能累计衰减，超阈值自动失活
  /// 5. 本轮结束后检测工具调用情况，写入技能统计到 MemoryCache
  /// 构建 Skill 目录（替代旧的 _buildSkillLens 关键词匹配）。
  /// LLM 自行判断是否需要某个 Skill，需要时调用 skill_load 加载。
  String _buildSkillCatalog() {
    _restoreActiveSkillsFromMemory();

    final skills = SkillRegistry.instance.enabledSkills;
    if (skills.isEmpty) return '';

    final buf = StringBuffer();
    buf.writeln();
    buf.writeln('## 可用专业能力模块');
    buf.writeln('当你需要某个领域的专业知识时，调用 skill_load 加载对应模块。');
    buf.writeln('加载后该模块的完整工作流程和工具指引会自动注入上下文。');
    buf.writeln();
    for (final skill in skills) {
      buf.writeln('- **${skill.name}**: ${skill.description}');
    }
    buf.writeln();
    // 列出当前已加载的技能
    if (_activeSkills.isNotEmpty) {
      buf.writeln('当前已加载: ${_activeSkills.join(", ")}');
    }

    _lastInjectedSkills = Set.from(_activeSkills);
    _skillUsageThisTurn.clear();
    _persistActiveSkillsToMemory();
    return buf.toString();
  }

  // ============================================
  //  技能持久化 & 反馈 helper
  // ============================================

  static const _memCategory = 'session';

  /// 从 MemoryCache 恢复活跃技能
  void _restoreActiveSkillsFromMemory() {
    if (_activeSkills.isNotEmpty) return; // 已加载
    final raw = MemoryCache.instance.get(_memCategory, 'active_skills');
    if (raw != null && raw.isNotEmpty) {
      _activeSkills = raw.split(',').toSet();
      // 恢复衰减计数器
      final decayRaw = MemoryCache.instance.get(_memCategory, 'skill_decay');
      if (decayRaw != null && decayRaw.isNotEmpty) {
        try {
          final map = jsonDecode(decayRaw) as Map<String, dynamic>;
          _skillDecayCounters = map.map((k, v) => MapEntry(k, v as int));
        } catch (_) {}
      }
    }
  }

  /// 将活跃技能持久化到 MemoryCache
  void _persistActiveSkillsToMemory() {
    if (_activeSkills.isEmpty) {
      MemoryCache.instance.remove(_memCategory, 'active_skills');
      MemoryCache.instance.remove(_memCategory, 'skill_decay');
    } else {
      MemoryCache.instance
          .set(_memCategory, 'active_skills', _activeSkills.join(','));
      MemoryCache.instance
          .set(_memCategory, 'skill_decay', jsonEncode(_skillDecayCounters));
    }
  }

  /// 加载历史上有用的技能名集合
  Set<String> _loadHistoricallyUseful() {
    final raw = MemoryCache.instance.get('skill_stats', 'useful_names');
    if (raw != null && raw.isNotEmpty) {
      return raw.split(',').toSet();
    }
    return {};
  }

  /// 反馈：检查上轮注入的技能是否有工具被实际调用
  void _runSkillFeedback() {
    if (_lastInjectedSkills.isEmpty) return;

    for (final skillName in _lastInjectedSkills) {
      final skill = SkillRegistry.instance.getSkill(skillName);
      if (skill == null) continue;

      final used = (_skillUsageThisTurn[skillName] ?? 0) > 0;
      _updateSkillStats(skillName, used);
    }

    // 未被使用的技能加速衰减
    for (final skillName in _lastInjectedSkills) {
      if ((_skillUsageThisTurn[skillName] ?? 0) == 0) {
        _skillDecayCounters[skillName] =
            (_skillDecayCounters[skillName] ?? 0) + 1;
      }
    }
  }

  /// 更新技能统计数据到 MemoryCache
  void _updateSkillStats(String skillName, bool wasUseful) {
    final raw = MemoryCache.instance.get('skill_stats', skillName);
    int activations = 0;
    int usefulTurns = 0;
    if (raw != null && raw.isNotEmpty) {
      try {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        activations = map['activations'] as int? ?? 0;
        usefulTurns = map['usefulTurns'] as int? ?? 0;
      } catch (_) {}
    }
    activations++;
    if (wasUseful) usefulTurns++;

    MemoryCache.instance.set(
        'skill_stats',
        skillName,
        jsonEncode({
          'activations': activations,
          'usefulTurns': usefulTurns,
        }));

    // 维护有用技能名列表（usefulTurns >= activations/2）
    final usefulNames = _loadHistoricallyUseful().toList();
    if (usefulTurns >= activations / 2 && !usefulNames.contains(skillName)) {
      usefulNames.add(skillName);
      MemoryCache.instance
          .set('skill_stats', 'useful_names', usefulNames.join(','));
    }
  }

  /// 供 _executeToolCallNative 调用的工具使用追踪
  void _trackSkillToolUsage(String toolName) {
    for (final skillName in _lastInjectedSkills) {
      final skill = SkillRegistry.instance.getSkill(skillName);
      if (skill != null && skill.suggestedTools.contains(toolName)) {
        _skillUsageThisTurn[skillName] =
            (_skillUsageThisTurn[skillName] ?? 0) + 1;
      }
    }
  }

  void _trackSkillToolUsageForSession(
      ConversationSession session, String toolName) {
    for (final skillName in session.lastInjectedSkills) {
      final skill = SkillRegistry.instance.getSkill(skillName);
      if (skill != null && skill.suggestedTools.contains(toolName)) {
        session.skillUsageThisTurn[skillName] =
            (session.skillUsageThisTurn[skillName] ?? 0) + 1;
      }
    }
  }

  Widget _buildEmptyState() {
    return const SizedBox.shrink();
  }

  Widget _buildMessageList() {
    final nodes = _timelineNodes();
    final showTimeline = nodes.length >= 3;

    final list = ListView.builder(
      controller: _scrollController,
      padding: EdgeInsets.only(
          top: 8, bottom: 8, right: showTimeline ? 26 : 2),
      itemCount: _visibleMessages.length,
      itemBuilder: (ctx, i) {
        final msg = _visibleMessages[i];
        final isStreaming = _isGenerating &&
            i == _visibleMessages.length - 1 &&
            msg.role == MessageRole.assistant;

        final taskCard = TaskCardCodec.decode(msg.content);
        if (taskCard != null) {
          return TaskCardBubble(card: taskCard);
        }

        // 单盒生长：assistant turn 由一个容器按段渲染
        if (msg.role == MessageRole.assistant) {
          final box = AssistantTurnBox(
            key: ValueKey(msg.id),
            message: msg,
            isStreaming: isStreaming,
          );
          // 被中断的回合提供继续入口（此前只有回调、没有 UI，功能不可达）。
          // 刚暂停时内存消息还没有 isTruncated 标记，用 session 记录的 id 兜底。
          final canResume = !_isGenerating &&
              (msg.isTruncated ||
                  msg.streamState == StreamState.paused.name ||
                  _lastTruncatedMessageId == msg.id);
          if (!canResume) return box;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              box,
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => _onResumeTruncation(msg),
                    icon: const Icon(Icons.play_arrow_rounded, size: 16),
                    label: const Text('继续生成'),
                  ),
                ),
              ),
            ],
          );
        }

        return ChatBubble(
          key: msg.isUser ? _turnKeyFor(msg.id) : ValueKey(msg.id),
          message: msg,
          isStreaming: isStreaming,
          onBacktrack: msg.isUser ? () => _backtrackTo(msg) : null,
          isBacktrackPending: _backtrackTargetId == msg.id,
          onLongPress: null);
      });

    if (!showTimeline) return list;

    return Stack(
      children: [
        Positioned.fill(child: list),
        Positioned(
          right: 0,
          top: 0,
          bottom: 0,
          child: IgnorePointer(
            ignoring: false,
            child: TimelineNav(
              nodes: nodes,
              currentIndex: _navCurrent.clamp(0, nodes.length - 1),
              isStreaming: _isGenerating,
              onJump: _jumpToTurn,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildAttachmentPreview() {
    if (_attachments.isEmpty && !_isProcessingImage)
      return const SizedBox.shrink();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final count = _attachments.length;

    if (_isProcessingImage && _attachments.isEmpty) {
      return Container(
        margin: const EdgeInsets.symmetric(horizontal: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color:
              isDark ? PixelTheme.darkHighElevated : PixelTheme.surfaceVariant,
          borderRadius: BorderRadius.circular(12)),
        child: Row(children: [
          const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 8),
          Text('正在处理图片...',
              style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: isDark
                      ? PixelTheme.darkSecondaryText
                      : PixelTheme.textSecondary)),
        ]));
    }

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: isDark ? PixelTheme.darkHighElevated : PixelTheme.surfaceVariant,
        borderRadius: BorderRadius.circular(12)),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        // 标题栏：可点击收缩
        InkWell(
          borderRadius: BorderRadius.vertical(
              top: count > 1 ? const Radius.circular(12) : Radius.zero,
              bottom: _attachmentsExpanded && count > 1
                  ? Radius.zero
                  : const Radius.circular(12)),
          onTap: count > 1
              ? () =>
                  setState(() => _attachmentsExpanded = !_attachmentsExpanded)
              : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(children: [
              Icon(
                  count > 1
                      ? Icons.attach_file
                      : (_attachments.first.type == AttachmentType.image
                          ? Icons.image
                          : Icons.insert_drive_file),
                  size: 18,
                  color: isDark
                      ? PixelTheme.darkSecondaryText
                      : PixelTheme.textSecondary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  count > 1 ? '$count 个附件' : _attachments.first.fileName,
                  style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                      color: isDark ? PixelTheme.darkPrimaryText : null),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis)),
              if (count > 1)
                AnimatedRotation(
                    turns: _attachmentsExpanded ? 0.5 : 0,
                    duration: const Duration(milliseconds: 200),
                    child: Icon(Icons.expand_more,
                        size: 20,
                        color: isDark
                            ? PixelTheme.darkSecondaryText
                            : PixelTheme.textSecondary))
              else
                GestureDetector(
                  onTap: () => _removeAttachment(0),
                  child: Icon(Icons.close,
                      size: 18,
                      color: isDark
                          ? PixelTheme.darkSecondaryText
                          : PixelTheme.textSecondary)),
            ]))),
        // 展开列表
        if (count > 1 && _attachmentsExpanded)
          Column(
            children: _attachments.asMap().entries.map((e) {
              final i = e.key;
              final a = e.value;
              return _buildAttachmentRow(a, i, isDark);
            }).toList()),
      ]));
  }

  Widget _buildAttachmentRow(_AttachmentItem a, int index, bool isDark) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        border: Border(
            top: BorderSide(
                color: isDark ? PixelTheme.darkBorderSubtle : Colors.black12,
                width: 0.5))),
      child: Row(children: [
        if (a.type == AttachmentType.image && a.thumbnailBytes != null) ...[
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: Image.memory(
              a.thumbnailBytes!,
              width: 28,
              height: 28,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => Icon(Icons.broken_image,
                  size: 20,
                  color:
                      isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted))),
        ] else if (a.type == AttachmentType.image)
          Icon(Icons.broken_image,
              size: 20,
              color: isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted)
        else
          _buildFileTypeIcon(a.mimeType),
        const SizedBox(width: 8),
        Expanded(
          child: Text(a.fileName,
              style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: isDark
                      ? PixelTheme.darkPrimaryText
                      : PixelTheme.textPrimary),
              maxLines: 1,
              overflow: TextOverflow.ellipsis)),
        Text(a.formattedSize,
            style: TextStyle(
                fontSize: 10,
                color:
                    isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted)),
        const SizedBox(width: 4),
        GestureDetector(
          onTap: () => _removeAttachment(index),
          child: Icon(Icons.close,
              size: 16,
              color: isDark
                  ? PixelTheme.darkSecondaryText
                  : PixelTheme.textSecondary)),
      ]));
  }

  Widget _buildFileTypeIcon(String mimeType) {
    IconData icon;
    Color color;
    if (mimeType == 'application/pdf') {
      icon = Icons.picture_as_pdf;
      color = Colors.red;
    } else if (mimeType.contains('spreadsheet') || mimeType == 'text/csv') {
      icon = Icons.table_chart;
      color = Colors.green;
    } else if (mimeType.contains('presentation')) {
      icon = Icons.slideshow;
      color = Colors.orange;
    } else if (mimeType.contains('wordprocessing')) {
      icon = Icons.description;
      color = Colors.blue;
    } else if (mimeType.startsWith('text/')) {
      icon = Icons.article;
      color = Colors.teal;
    } else {
      icon = Icons.insert_drive_file;
      color = Colors.grey;
    }
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
          color: color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(8)),
      child: Icon(icon, color: color, size: 28));
  }

  void _clearPendingAttachment() {
    setState(() => _attachments.clear());
  }

  void _removeAttachment(int index) {
    setState(() => _attachments.removeAt(index));
  }

  Widget _buildInputArea() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final iconColor =
        isDark ? PixelTheme.darkSecondaryText : PixelTheme.textSecondary;

    final keyboardH = MediaQuery.of(context).viewInsets.bottom;
    // 扣掉底部导航栏高度(~65dp)，消除输入框与键盘之间的间隙
    final padBottom = keyboardH > 0 ? (8 + keyboardH - 65.0).clamp(0.0, double.infinity) : 8.0;
    return Container(
      padding: EdgeInsets.fromLTRB(4, 8, 4, padBottom),
      decoration: BoxDecoration(
        color: isDark ? PixelTheme.darkBase : PixelTheme.surface,
        border: isDark
            ? const Border(
                top: BorderSide(color: PixelTheme.darkBorderSubtle, width: 1))
            : null,
        boxShadow: isDark
            ? null
            : [
                BoxShadow(
                    color: Colors.black.withValues(alpha: 0.05),
                    blurRadius: 10,
                    offset: const Offset(0, -2)),
              ]),
      child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 主输入框区域 - 紧凑一体化设计
            GestureDetector(
              onLongPress: _messageController.text.trim().isNotEmpty
                  ? _optimizePrompt
                  : null,
              child: Container(
                decoration: BoxDecoration(
                  color: isDark
                      ? PixelTheme.darkHighElevated
                      : PixelTheme.surfaceVariant,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(
                    color: isDark
                        ? PixelTheme.darkBorderDefault
                        : PixelTheme.pixelBorder.withValues(alpha: 0.5),
                    width: 0.5)),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 主输入行
                    Row(
                      children: [
                        // 左侧"+"按钮 - 展开更多功能
                        Padding(
                          padding: const EdgeInsets.all(10),
                          child: _PlusMenuButton(
                            onCameraPressed:
                                (!_isLoading && !_sessionStateMachine.isActive)
                                    ? () => _pickImageFromCamera()
                                    : null,
                            onImagePressed:
                                (!_isLoading && !_sessionStateMachine.isActive)
                                    ? _pickImage
                                    : null,
                            onFilePressed:
                                (!_isLoading && !_sessionStateMachine.isActive)
                                    ? _pickFile
                                    : null)),
                        // 输入框
                        Expanded(
                          child: TextField(
                            focusNode: _inputFocusNode,
                            onTap: () => _userTappedInput = true,
                            controller: _messageController,
                            maxLines: 5,
                            minLines: 1,
                            enabled:
                                !_isLoading && !_sessionStateMachine.isActive,
                            textInputAction: TextInputAction.send,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 14,
                              color: isDark ? PixelTheme.darkPrimaryText : null),
                            onSubmitted: (_) => _sendMessage(),
                            onChanged: (_) => setState(() {}),
                            decoration: InputDecoration(
                              hintText: '输入消息...',
                              hintStyle: TextStyle(
                                color: isDark
                                    ? PixelTheme.darkTextMuted
                                    : PixelTheme.textMuted,
                                fontSize: 14),
                              filled: false,
                              border: InputBorder.none,
                              enabledBorder: InputBorder.none,
                              focusedBorder: InputBorder.none,
                              contentPadding:
                                  const EdgeInsets.symmetric(vertical: 12),
                              isDense: true,
                              suffixIcon:
                                  _messageController.text.trim().isNotEmpty
                                      ? IconButton(
                                          icon: Icon(Icons.auto_awesome,
                                              size: 18, color: iconColor),
                                          onPressed: _optimizePrompt,
                                          splashRadius: 16,
                                          padding: EdgeInsets.zero,
                                          constraints: const BoxConstraints(
                                              minWidth: 32, minHeight: 32))
                                      : null))),
                        // 右侧功能组
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // 发送/停止按钮
                            _SendButton(
                              isLoading: _isLoading && !_isGenerating,
                              isGenerating: _isGenerating,
                              enabled: _messageController.text.isNotEmpty ||
                                  _hasPendingAttachment,
                              onPressed: _sendMessage,
                              onStop: _stopGenerating),
                          ]),
                      ]),
                  ]))), // GestureDetector onLongPress
          ]));
  }

  Widget _buildIconButton({
    required IconData icon,
    required String tooltip,
    VoidCallback? onPressed,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final defaultColor =
        isDark ? PixelTheme.darkSecondaryText : PixelTheme.textSecondary;
    final highlightColor = isDark ? PixelTheme.darkPrimary : PixelTheme.primary;

    return InkWell(
      onTap: onPressed,
      borderRadius: BorderRadius.circular(8),
      highlightColor: Colors.transparent,
      splashColor: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.all(8),
        child: Icon(
          icon,
          size: 22,
          color: defaultColor)));
  }

  bool _canSend() =>
      !_isLoading &&
      (_messageController.text.isNotEmpty || _hasPendingAttachment);

  void _scrollToBottom() {
    void toBottom() {
      if (!_scrollController.hasClients) return;
      _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
    }

    // 初次加载时 ListView 还没挂载，且可变高消息的 maxScrollExtent 会随
    // 懒加载逐步修正；当前帧滚一次，稍后再校准一次，任务卡才不会停在屏幕外。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      toBottom();
      Future.delayed(const Duration(milliseconds: 250), toBottom);
    });
  }

  Future<void> _pickImage() async {
    try {
      final ok =
          await PermissionManager().request(context, AppPermission.storage);
      if (!ok) return;
      final picker = ImagePicker();
      final image = await picker.pickImage(
          source: ImageSource.gallery,
          maxWidth: 2048,
          maxHeight: 2048,
          imageQuality: 85);
      if (image == null) return;
      setState(() => _isProcessingImage = true);
      final bytes = await image.readAsBytes();
      final sizeError =
          FileUtils.validateFileSize(bytes.length, AttachmentType.image);
      if (sizeError != null) {
        _showError(sizeError);
        setState(() => _isProcessingImage = false);
        return;
      }
      final formatError = FileUtils.validateImageFormat(bytes);
      if (formatError != null) {
        _showError(formatError);
        setState(() => _isProcessingImage = false);
        return;
      }
      final base64 = base64Encode(bytes);
      // 相册返回的临时文件扩展名可能和真实编码不一致（例如 .png 实际是 JPEG），
      // 以文件头为准，避免把错误的 media_type 传给多模态接口。
      final mimeType = lookupMimeType(image.path, headerBytes: bytes.take(16).toList()) ?? 'image/jpeg';
      if (!mounted) return;
      setState(() {
        _isProcessingImage = false;
        _attachments.add(_AttachmentItem(
          type: AttachmentType.image,
          base64: base64,
          fileName: image.name,
          mimeType: mimeType,
          fileSize: bytes.length));
        _attachmentsExpanded = true;
      });
    } catch (e) {
      print('[chat] error: $e');
      _showError('选取图片失败: $e');
      if (mounted) setState(() => _isProcessingImage = false);
    }
  }

  Future<void> _pickImageFromCamera() async {
    try {
      final ok =
          await PermissionManager().request(context, AppPermission.camera);
      if (!ok) return;
      final picker = ImagePicker();
      final image = await picker.pickImage(
          source: ImageSource.camera,
          maxWidth: 2048,
          maxHeight: 2048,
          imageQuality: 85);
      if (image == null) return;
      setState(() => _isProcessingImage = true);
      final bytes = await image.readAsBytes();
      final sizeError =
          FileUtils.validateFileSize(bytes.length, AttachmentType.image);
      if (sizeError != null) {
        _showError(sizeError);
        setState(() => _isProcessingImage = false);
        return;
      }
      final formatError = FileUtils.validateImageFormat(bytes);
      if (formatError != null) {
        _showError(formatError);
        setState(() => _isProcessingImage = false);
        return;
      }
      final base64 = base64Encode(bytes);
      if (!mounted) return;
      setState(() {
        _isProcessingImage = false;
        _attachments.add(_AttachmentItem(
          type: AttachmentType.image,
          base64: base64,
          fileName: 'photo_${DateTime.now().millisecondsSinceEpoch}.jpg',
          mimeType: 'image/jpeg',
          fileSize: bytes.length));
        _attachmentsExpanded = true;
      });
    } catch (e) {
      print('[chat] error: $e');
      _showError('拍照失败: $e');
      if (mounted) setState(() => _isProcessingImage = false);
    }
  }

  Future<void> _pickFile() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.any,
      allowMultiple: false);
    if (result == null || result.files.isEmpty) return;

    final pickedFile = result.files.first;
    final filePath = pickedFile.path;
    if (filePath == null) return;

    final fileName = pickedFile.name;
    final fileSize = pickedFile.size;
    final mimeType = FileUtils.detectMimeType(fileName);
    final attachmentType = FileUtils.classifyFile(mimeType);

    // Validate size
    final sizeError = FileUtils.validateFileSize(fileSize, attachmentType,
        mimeType: mimeType);
    if (sizeError != null) {
      _showError(sizeError);
      return;
    }

    if (attachmentType == AttachmentType.image) {
      try {
        setState(() => _isProcessingImage = true);
        final bytes = pickedFile.bytes ?? await File(filePath).readAsBytes();
        final sizeError =
            FileUtils.validateFileSize(bytes.length, AttachmentType.image);
        if (sizeError != null) {
          _showError(sizeError);
          setState(() => _isProcessingImage = false);
          return;
        }
        final formatError = FileUtils.validateImageFormat(bytes);
        if (formatError != null) {
          _showError(formatError);
          setState(() => _isProcessingImage = false);
          return;
        }
        final base64 = base64Encode(bytes);
        if (!mounted) return;
        setState(() {
          _isProcessingImage = false;
          _attachments.add(_AttachmentItem(
            type: AttachmentType.image,
            base64: base64,
            fileName: fileName,
            mimeType: mimeType,
            fileSize: fileSize));
          _attachmentsExpanded = true;
        });
      } catch (e) {
        print('[chat] error: $e');
        _showError('无法读取图片: $e');
        if (mounted) setState(() => _isProcessingImage = false);
      }
    } else {
      try {
        final extractedText = await FileUtils.extractText(filePath, mimeType);
        if (extractedText.trim().isEmpty) {
          _showError('文件中未找到可读文本（可能是扫描图片型 PDF 或加密文件）');
          return;
        }
        setState(() {
          _attachments.add(_AttachmentItem(
            type: AttachmentType.document,
            base64: null,
            fileName: fileName,
            mimeType: mimeType,
            fileSize: fileSize,
            extractedText: extractedText));
          _attachmentsExpanded = true;
        });
      } catch (e) {
        print('[chat] error: $e');
        _showError('无法解析文件: $e');
      }
    }
  }

  void _showSnackBar(
    String message, {
    Color? backgroundColor,
    Color? textColor,
    Duration duration = const Duration(seconds: 3),
    SnackBarAction? action,
    bool isError = false,
  }) {
    if (!mounted) return;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(
        message,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          color: textColor ??
              (isDark ? PixelTheme.darkPrimaryText : PixelTheme.primaryText))),
      backgroundColor: backgroundColor ??
          (isDark ? PixelTheme.darkSurface : PixelTheme.surface),
      behavior: SnackBarBehavior.floating,
      duration: duration,
      action: action,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      margin: const EdgeInsets.all(12)));
  }

  void _showError(String message) {
    _showSnackBar(message,
        backgroundColor: PixelTheme.error,
        textColor: Colors.white,
        isError: true);
  }

  void _showTokenPlanErrorBanner(String message) {
    if (!mounted) return;
    setState(() {
      _tokenPlanErrorMessage = message;
    });
  }

  void _dismissTokenPlanBanner() {
    setState(() {
      _tokenPlanErrorMessage = null;
    });
  }

  Future<ToolResult> _executeToolCallNative(
      String toolName, Map<String, dynamic> args) async {
    // 技能反馈追踪：记录工具调用
    _trackSkillToolUsage(toolName);

    // Build executor with full integrations
    final db = ref.read(databaseHelperProvider);
    final executor = ToolExecutor(
      settingsRepo: SettingsRepository(),
      hookPipeline: _hookPipeline,
      toolLogger: ToolCallLogger(db),
      db: db);
    try {
      _sessionStateMachine.onToolExecutionStart();
      final result = await executor.execute(
        toolName,
        args,
        conversationId: _currentConversationId);
      _sessionStateMachine.onToolExecutionComplete(result.success);
      return result;
    } catch (e) {
      print('[chat] error: $e');
      return ToolResult(
          toolName: toolName, success: false, output: '', error: e.toString());
    }
  }

  /// Session-aware variant of _executeToolCallNative — uses the captured session
  /// directly so background agent execution doesn't corrupt the active session.
  Future<ToolResult> _executeToolCallNativeForSession(
      ConversationSession session,
      String toolName,
      Map<String, dynamic> args) async {
    // Track skill tool usage against the session's state
    _trackSkillToolUsageForSession(session, toolName);

    final db = ref.read(databaseHelperProvider);
    final executor = ToolExecutor(
      settingsRepo: SettingsRepository(),
      hookPipeline: _hookPipeline,
      toolLogger: ToolCallLogger(db),
      db: db);
    try {
      session.sessionStateMachine.onToolExecutionStart();

      final result = await executor.execute(
        toolName,
        args,
        conversationId: _currentConversationId,
        pauseToken: session.pauseToken);
      if (result.interactive != null && mounted) {
        _interactivePrompt = result.interactive;
      }
      session.sessionStateMachine.onToolExecutionComplete(result.success);
      return result;
    } catch (e) {
      print('[chat] error: $e');
      return ToolResult(
          toolName: toolName, success: false, output: '', error: e.toString());
    }
  }

  // ─── Backtrack section removed ───────────────────────────────


  Set<int> _selectedIndices = {};

  void _onInteractiveToggle(int index) {
    final prompt = _interactivePrompt;
    if (prompt == null) return;

    setState(() {
      if (prompt.multiSelect) {
        if (_selectedIndices.contains(index)) {
          _selectedIndices.remove(index);
        } else {
          _selectedIndices.add(index);
        }
      } else {
        _selectedIndices = {index};
      }
    });
  }

  void _onInteractiveConfirm() {
    final prompt = _interactivePrompt;
    if (prompt == null || _selectedIndices.isEmpty) return;

    final selection = _selectedIndices
        .map((i) => prompt.options[i])
        .join(', ');
    _interactivePrompt = null;
    _selectedIndices = {};
    if (mounted) setState(() {});
    _messageController.text = selection;
    _sendMessage();
  }

  void _onInteractiveDismiss() {
    _interactivePrompt = null;
    _selectedIndices = {};
    if (mounted) setState(() {});
  }

  Widget _buildInteractiveCard() {
    final prompt = _interactivePrompt!;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cardBg = isDark ? PixelTheme.darkSurface : PixelTheme.surface;
    final textColor = isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary;
    final secondaryColor = isDark ? PixelTheme.darkSecondaryText : PixelTheme.textSecondary;
    final hasSelection = _selectedIndices.isNotEmpty;

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: PixelTheme.primary.withValues(alpha: 0.35),
          width: 1.5),
        boxShadow: [
          BoxShadow(
            color: PixelTheme.primary.withValues(alpha: isDark ? 0.12 : 0.06),
            blurRadius: 8,
            offset: const Offset(0, 2)),
        ]),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                prompt.multiSelect ? Icons.checklist : Icons.help_outline,
                size: 18,
                color: PixelTheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  prompt.question,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: textColor))),
              if (prompt.multiSelect)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: Text(
                    '多选',
                    style: TextStyle(
                      fontSize: 11,
                      color: PixelTheme.primary.withValues(alpha: 0.7),
                      fontFamily: 'monospace'))),
              GestureDetector(
                onTap: _onInteractiveDismiss,
                child: Icon(Icons.close, size: 16, color: secondaryColor)),
            ]),
          const SizedBox(height: 12),
          ...List.generate(prompt.options.length, (i) {
            final opt = prompt.options[i];
            final selected = _selectedIndices.contains(i);
            return Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: SizedBox(
                width: double.infinity,
                child: OutlinedButton(
                  onPressed: () => _onInteractiveToggle(i),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: selected ? PixelTheme.primary : textColor,
                    backgroundColor: selected
                        ? PixelTheme.primary.withValues(alpha: isDark ? 0.15 : 0.06)
                        : Colors.transparent,
                    side: BorderSide(
                      color: selected
                          ? PixelTheme.primary
                          : (isDark ? PixelTheme.darkBorderDefault : PixelTheme.border),
                      width: selected ? 1.5 : 1),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14)),
                  child: Row(
                    children: [
                      Icon(
                        prompt.multiSelect
                            ? (selected ? Icons.check_box : Icons.check_box_outline_blank)
                            : (selected ? Icons.radio_button_checked : Icons.radio_button_unchecked),
                        size: 18,
                        color: selected ? PixelTheme.primary : secondaryColor),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          opt,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 13,
                            fontWeight: selected ? FontWeight.w600 : FontWeight.normal),
                          textAlign: TextAlign.left)),
                    ]))));
          }),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _onInteractiveDismiss,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: secondaryColor,
                    side: BorderSide(color: isDark ? PixelTheme.darkBorderDefault : PixelTheme.border),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    padding: const EdgeInsets.symmetric(vertical: 12)),
                  child: const Text('取消', style: TextStyle(fontFamily: 'monospace')))),
              const SizedBox(width: 10),
              Expanded(
                flex: 2,
                child: ElevatedButton(
                  onPressed: hasSelection ? _onInteractiveConfirm : null,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: PixelTheme.primary,
                    foregroundColor: Colors.white,
                    disabledBackgroundColor: PixelTheme.primary.withValues(alpha: 0.35),
                    disabledForegroundColor: Colors.white.withValues(alpha: 0.5),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    elevation: 0),
                  child: Text(
                    hasSelection ? '确认${prompt.multiSelect ? " (${_selectedIndices.length})" : ""}' : '请选择',
                    style: const TextStyle(fontFamily: 'monospace', fontWeight: FontWeight.w600)))),
            ]),
        ]));
  }

  // ─── Message Actions (long-press) ──────────────────────────

  Future<void> _backtrackTo(ChatMessage msg) async {
    if (_currentConversationId == null || _isGenerating) return;

    // 第一击：选中状态
    if (_backtrackTargetId != msg.id) {
      _backtrackTargetId = msg.id;
      if (mounted) setState(() {});
      return;
    }

    // 第二击：执行回溯
    final repo = ref.read(chatRepositoryProvider);
    await repo.backtrackTo(_currentConversationId!, msg.id);

    // 回填消息文本到输入框
    _messageController.text = msg.content;

    // 强制清除生成状态
    _session.isGenerating = false;
    _session.generationActive = false;
    _session.cancelToken = null;
    ref.read(agentSessionProvider.notifier).state[_currentConversationId!] = false;
    _isGenerating = false;
    _isLoading = false;

    // 直接就地移除消息，不依赖 _loadMessages() 的复杂状态检查
    final targetIdx = _session.messages.indexWhere((m) => m.id == msg.id);
    if (targetIdx >= 0) {
      _session.messages.removeRange(targetIdx, _session.messages.length);
    }

    // 回溯点可能落在摘要边界之前：摘要与边界必须一并失效，
    // 否则模型仍会"记得"已经被删除的内容。
    _currentSummary = '';
    _summaryUntilMs = null;
    await repo.updateSummary(_currentConversationId!, '');
    _contextManager.loadFromMessages(_contextMessages, summary: '');
    await _saveContextToDb(clearSummaryUntilMs: true);

    _backtrackTargetId = null;
    if (mounted) {
      setState(() {});
      _scrollToBottom();
    }
  }

  void _onMessageLongPress(ChatMessage msg, bool isLastUserMessage) {
    HapticFeedback.mediumImpact();
    MessageActionSheet.show(
      context: context,
      message: msg,
      isLastUserMessage: isLastUserMessage,
      onAction: (action) => _handleMessageAction(action, msg));
  }

  Future<void> _handleMessageAction(
      MessageAction action, ChatMessage msg) async {
    if (_currentConversationId == null) return;
    // 流式响应期间阻止会触发 _loadMessages 的操作（防止内存消息列表被不完整的 DB 状态覆盖）
    if (_isGenerating && action != MessageAction.copy) {
      _showSnackBar('正在生成回复，请稍后再试', duration: const Duration(seconds: 2));
      return;
    }
    switch (action) {
      case MessageAction.edit:
        break;
      case MessageAction.retry:
        break;
      case MessageAction.delete:
        break;
      case MessageAction.copy:
        await Clipboard.setData(ClipboardData(text: msg.content));
        break;
      case MessageAction.branch:
        break;
      case MessageAction.backtrack:
        await _backtrackTo(msg);
        break;
    }
  }



  /// 滚动摘要：保留最近 N 条完整消息，旧消息生成摘要后删除
  Future<void> _rollingSummarize() async {
    const keepRecent = 10;

    // 只裁剪送模型的上下文窗口，UI 的 _messages 保持全量。
    final sorted = List<ChatMessage>.from(_contextMessages)
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));

    if (sorted.length <= keepRecent) return;

    final oldMessages = sorted.sublist(0, sorted.length - keepRecent);
    final recentMessages = sorted.sublist(sorted.length - keepRecent);

    // 对旧消息生成摘要
    final toSummarize =
        oldMessages.where((m) => m.role != MessageRole.tool).toList();
    if (toSummarize.isNotEmpty) {
      final ok = await _generateAndSaveSummary(toSummarize);
      // 摘要失败时不能裁剪：否则这批历史既没进摘要、又从上下文消失，
      // 重启后直接丢历史。
      if (!ok) return;
    }

    // 记录上下文窗口起点（旧消息仍在 DB 和 UI 中，只是不再逐条送模型）
    _summaryUntilMs = recentMessages.first.createdAt.millisecondsSinceEpoch;

    // 重新计算上下文 token（摘要也会随请求发送，必须一起计入）
    _contextManager.loadFromMessages(recentMessages, summary: _currentSummary);

    // 持久化摘要边界：重启后按这个时间点裁剪上下文窗口
    await _saveContextToDb(summaryUntilMs: _summaryUntilMs);

    final afterStatus = _contextManager.getStatus();
  }

  Future<bool> _generateAndSaveSummary(
      List<ChatMessage> messagesToSummarize) async {
    if (messagesToSummarize.isEmpty) return true;

    final repo = ref.read(chatRepositoryProvider);
    final client = ref.read(llmClientProvider);

    // 累积摘要：必须把上一份摘要一起交给模型合并。否则第二次压缩后，
    // 第一批对话的事实会被新摘要直接覆盖，用户就会觉得"聊久了记不住"。
    var previousSummary = _currentSummary.trim();
    if (previousSummary.isEmpty && _currentConversationId != null) {
      previousSummary = (await repo.getSummary(_currentConversationId!))?.trim() ?? '';
    }

    // 用 Instructor 强制结构化输出摘要
    try {
      final instructor = Instructor.fromClient(client);
      final summarySchema = SchemaDefinition(
        name: 'generate_summary',
        description: 'Generate a concise conversation summary',
        inputSchema: {
          'type': 'object',
          'properties': {
            'summary': {
              'type': 'string',
              'description': 'Concise summary of the conversation'
            },
          },
          'required': ['summary'],
        },
        fromJson: (json) => json['summary'] as String);

      final maybe = await instructor.extract<String>(
        schema: summarySchema,
        messages: [
          Message.system(RollingSummary.systemPrompt),
          Message.user(RollingSummary.buildRequest(
            messages: messagesToSummarize,
            previousSummary: previousSummary,
            length: _contextManager.recommendedSummaryLength,
          )),
        ],
        maxRetries: 1);

      final summary = maybe.isSuccess ? maybe.value.trim() : null;
      if (summary != null && summary.isNotEmpty) {
        _currentSummary = summary;
        _contextManager.setSummary(summary);
        if (_currentConversationId != null) {
          await repo.updateSummary(_currentConversationId!, summary);
        }
        return true;
      }
      return false;
    } catch (e) {
      print('[chat] error: $e');
      return false;
    }
  }

  String _filterThinking(String text) {
    // 移除<think>...</think> 块
    return text.replaceAll(RegExp(r'<think>[\s\S]*?</think>'), '');
  }

  /// 清理本地 UI 协议标记，避免模型把任务卡当作普通文本复述出来。
  String _cleanSystemTags(String text) {
    final cleaned = text.replaceAll(
        RegExp(r'\[\[TASK_CARD\]\][\s\S]*$'), '');
    return cleaned.trim();
  }

  /// 移除 minimax:tool_call XML 块（AI 在工具不可用时可能输出此格式）
  String _stripThinkingFromOptimize(String text) {
    // 移除<think>...</think> 块
    var result = text;
    result = result.replaceAll(RegExp(r'<think>[\s\S]*?</think>'), '');
    return result.trim();
  }

  void _applyOptimizedPrompt() {
    if (_optimizeResult != null) {
      _messageController.text = _optimizeResult!.optimized;
      _messageController.selection =
          TextSelection.collapsed(offset: _optimizeResult!.optimized.length);
      setState(() => _optimizeResult = null);
    }
  }

  void _dismissOptimizeBanner() {
    setState(() => _optimizeResult = null);
  }
}

/// 优化提示词结果数据
/// 优化提示词横幅 - 可滑动消除 + 倒计时自动消失
class _OptimizePromptBanner extends StatefulWidget {
  const _OptimizePromptBanner({
    required this.optimized,
    required this.onApply,
    required this.onDismiss,
  });
  final OptimizeData optimized;
  final VoidCallback onApply;
  final VoidCallback onDismiss;

  @override
  State<_OptimizePromptBanner> createState() => _OptimizePromptBannerState();
}

class _OptimizePromptBannerState extends State<_OptimizePromptBanner>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _slideAnimation;
  late Animation<double> _fadeAnimation;
  bool _dismissed = false;

  static const Duration _displayDuration = Duration(seconds: 10);

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      duration: const Duration(milliseconds: 300),
      vsync: this);
    _slideAnimation = Tween<double>(begin: -1.0, end: 0.0).animate(
      CurvedAnimation(parent: _controller, curve: Curves.easeOut));
    _fadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _controller, curve: Curves.easeOut));

    // 入场动画
    _controller.forward();

    // 启动倒计时
    Future.delayed(_displayDuration, () {
      if (mounted && !_dismissed) {
        _dismiss();
      }
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _dismiss() {
    if (_dismissed) return;
    _dismissed = true;
    _controller.reverse().then((_) {
      widget.onDismiss();
    });
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        return SlideTransition(
          position: _slideAnimation.drive(
            Tween(begin: const Offset(0, -1), end: Offset.zero).chain(
              CurveTween(curve: Curves.easeOut))),
          child: FadeTransition(
            opacity: _fadeAnimation,
            child: child));
      },
      child: Dismissible(
        key: const ValueKey('optimize_banner'),
        direction: DismissDirection.up,
        onDismissed: (_) => widget.onDismiss(),
        child: GestureDetector(
          onTap: () => _showDetailSheet(context),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: isDark
                    ? [
                        PixelTheme.darkPrimary.withValues(alpha: 0.15),
                        PixelTheme.darkSecondary.withValues(alpha: 0.15)
                      ]
                    : [
                        PixelTheme.primary.withValues(alpha: 0.1),
                        PixelTheme.secondary.withValues(alpha: 0.1)
                      ]),
              border: Border(
                bottom: BorderSide(
                  color: isDark
                      ? PixelTheme.darkBorderSubtle
                      : PixelTheme.pixelBorder,
                  width: 1))),
            child: SafeArea(
              bottom: false,
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: isDark
                          ? PixelTheme.darkElevated
                          : PixelTheme.surfaceVariant,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                          color: isDark
                              ? PixelTheme.darkPrimary
                              : PixelTheme.primary,
                          width: 1)),
                    child: Icon(Icons.auto_fix_high,
                        size: 16,
                        color: isDark
                            ? PixelTheme.darkPrimary
                            : PixelTheme.primary)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '提示词已优化',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: isDark
                                ? PixelTheme.darkPrimaryText
                                : PixelTheme.textPrimary)),
                        const SizedBox(height: 2),
                        Text(
                          '点击查看详情 · 10秒后自动消失',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11,
                            color: isDark
                                ? PixelTheme.darkTextMuted
                                : PixelTheme.textMuted)),
                      ])),
                  _buildApplyButton(isDark),
                  const SizedBox(width: 4),
                  GestureDetector(
                    onTap: _dismiss,
                    child: Icon(
                      Icons.close,
                      size: 18,
                      color: isDark
                          ? PixelTheme.darkTextMuted
                          : PixelTheme.textMuted)),
                ]))))));
  }

  Widget _buildApplyButton(bool isDark) {
    return GestureDetector(
      onTap: () {
        _dismiss();
        widget.onApply();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          gradient: isDark
              ? PixelTheme.darkPrimaryGradient
              : PixelTheme.primaryGradient,
          borderRadius: BorderRadius.circular(16)),
        child: const Text(
          '应用',
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: Colors.white))));
  }

  void _showDetailSheet(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    showModalBottomSheet(
      context: context,
      enableDrag: true,
      backgroundColor: isDark ? PixelTheme.darkSurface : PixelTheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      isScrollControlled: true,
      builder: (ctx) {
        return DraggableScrollableSheet(
          initialChildSize: 0.6,
          minChildSize: 0.3,
          maxChildSize: 0.9,
          expand: false,
          builder: (ctx, scrollController) {
            return Column(
              children: [
                // 拖动条
                Container(
                  margin: const EdgeInsets.only(top: 12),
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: isDark
                        ? PixelTheme.darkBorderDefault
                        : PixelTheme.pixelBorder,
                    borderRadius: BorderRadius.circular(2))),
                // 标题
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          gradient: isDark
                              ? PixelTheme.darkPrimaryGradient
                              : PixelTheme.primaryGradient,
                          borderRadius: BorderRadius.circular(8)),
                        child: const Icon(Icons.auto_fix_high,
                            size: 20, color: Colors.white)),
                      const SizedBox(width: 12),
                      const Text(
                        '提示词优化结果',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 16,
                          fontWeight: FontWeight.w600)),
                      const Spacer(),
                      IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.pop(ctx)),
                    ])),
                const Divider(height: 1),
                // 内容
                Expanded(
                  child: ListView(
                    controller: scrollController,
                    padding: const EdgeInsets.all(16),
                    children: [
                      // 优化后的提示词
                      const Text(
                        '优化后',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: PixelTheme.primary)),
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: isDark
                              ? PixelTheme.darkCodeBlockBg
                              : PixelTheme.surfaceVariant,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isDark
                                ? PixelTheme.darkBorderSubtle
                                : PixelTheme.pixelBorder)),
                        child: SelectableText(
                          widget.optimized.optimized,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 13,
                            color: isDark
                                ? PixelTheme.darkPrimaryText
                                : PixelTheme.textPrimary,
                            height: 1.5))),
                      // 优化建议
                      if (widget.optimized.tips.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        const Text(
                          '优化建议',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: PixelTheme.primary)),
                        const SizedBox(height: 8),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: isDark
                                ? PixelTheme.darkElevated.withValues(alpha: 0.5)
                                : PixelTheme.surfaceVariant
                                    .withValues(alpha: 0.5),
                            borderRadius: BorderRadius.circular(8)),
                          child: Text(
                            widget.optimized.tips,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12,
                              color: isDark
                                  ? PixelTheme.darkSecondaryText
                                  : PixelTheme.textSecondary,
                              height: 1.6))),
                      ],
                      const SizedBox(height: 24),
                      // 应用按钮
                      SizedBox(
                        width: double.infinity,
                        child: GradientButton(
                          onPressed: () {
                            Navigator.pop(ctx);
                            _dismiss();
                            widget.onApply();
                          },
                          child: const Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(Icons.check, color: Colors.white, size: 18),
                              SizedBox(width: 8),
                              Text(
                                '应用此提示词',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w600,
                                  fontSize: 14)),
                            ]))),
                    ])),
              ]);
          });
      });
  }
}

class _SendButton extends StatelessWidget {
  const _SendButton({
    required this.isLoading,
    required this.enabled,
    required this.onPressed,
    this.isGenerating = false,
    this.onStop,
  });
  final bool isLoading;
  final bool isGenerating;
  final bool enabled;
  final VoidCallback? onPressed;
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final gradient =
        isDark ? PixelTheme.darkPrimaryGradient : PixelTheme.primaryGradient;

    if (isGenerating) {
      return GestureDetector(
        onTap: onStop,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          width: 40,
          height: 40,
          decoration: const BoxDecoration(
            color: PixelTheme.error,
            shape: BoxShape.circle),
          child: const Center(
            child: Icon(Icons.stop_rounded, size: 20, color: Colors.white))));
    }

    final bool canSend = enabled && !isLoading;

    return GestureDetector(
      onTap: canSend ? onPressed : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        width: 40,
        height: 40,
        decoration: BoxDecoration(
          gradient: canSend ? gradient : null,
          color: canSend
              ? null
              : (isDark ? PixelTheme.darkElevated : PixelTheme.surfaceVariant),
          shape: BoxShape.circle,
          border: canSend
              ? null
              : Border.all(
                  color: isDark
                      ? PixelTheme.darkBorderDefault
                      : PixelTheme.pixelBorder,
                  width: 1)),
        child: Center(
          child: isLoading
              ? SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation(
                      isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted)))
              : Icon(
                  Icons.send_rounded,
                  size: 20,
                  color: canSend
                      ? Colors.white
                      : (isDark
                          ? PixelTheme.darkTextMuted
                          : PixelTheme.textMuted)))));
  }
}

/// + 号菜单按钮组件
class _PlusMenuButton extends StatefulWidget {
  const _PlusMenuButton({
    this.onCameraPressed,
    this.onImagePressed,
    this.onFilePressed,
  });
  final VoidCallback? onCameraPressed;
  final VoidCallback? onImagePressed;
  final VoidCallback? onFilePressed;

  @override
  State<_PlusMenuButton> createState() => _PlusMenuButtonState();
}

class _PlusMenuButtonState extends State<_PlusMenuButton>
    with SingleTickerProviderStateMixin {
  final LayerLink _layerLink = LayerLink();
  OverlayEntry? _overlayEntry;
  bool _isMenuOpen = false;

  void _toggleMenu() {
    if (_isMenuOpen) {
      _closeMenu();
    } else {
      _openMenu();
    }
  }

  void _openMenu() {
    final overlay = Overlay.of(context);

    _overlayEntry = OverlayEntry(
      builder: (context) => Stack(
        children: [
          // 点击外部关闭菜单
          Positioned.fill(
            child: GestureDetector(
              onTap: _closeMenu,
              behavior: HitTestBehavior.opaque,
              child: Container(color: Colors.transparent))),
          // 气泡菜单
          Positioned(
            width: 90,
            child: CompositedTransformFollower(
              link: _layerLink,
              targetAnchor: Alignment.topLeft,
              followerAnchor: Alignment.bottomLeft,
              offset: const Offset(0, 4),
              child: _buildBubbleMenu())),
        ]));

    overlay.insert(_overlayEntry!);
    setState(() => _isMenuOpen = true);
  }

  void _closeMenu() {
    _overlayEntry?.remove();
    _overlayEntry = null;
    setState(() => _isMenuOpen = false);
  }

  Widget _buildBubbleMenu() {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Material(
      color: Colors.transparent,
      child: AnimatedScale(
        scale: _isMenuOpen ? 1.0 : 0.85,
        duration: const Duration(milliseconds: 150),
        child: AnimatedOpacity(
          opacity: _isMenuOpen ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 150),
          child: Container(
            decoration: BoxDecoration(
              color:
                  isDark ? PixelTheme.darkElevated : PixelTheme.surfaceElevated,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: isDark
                    ? PixelTheme.darkBorderDefault
                    : PixelTheme.pixelBorder,
                width: 1),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.15),
                  blurRadius: 12,
                  offset: const Offset(0, 4)),
              ]),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                PixelMenuItem(
                  compact: true,
                  icon: Icons.camera_alt_outlined,
                  label: '拍照',
                  onTap: () {
                    _closeMenu();
                    widget.onCameraPressed?.call();
                  }),
                Divider(
                  height: 1,
                  color: isDark
                      ? PixelTheme.darkBorderSubtle
                      : PixelTheme.pixelBorder.withValues(alpha: 0.3)),
                PixelMenuItem(
                  compact: true,
                  icon: Icons.image_outlined,
                  label: '图片',
                  onTap: () {
                    _closeMenu();
                    widget.onImagePressed?.call();
                  }),
                Divider(
                  height: 1,
                  color: isDark
                      ? PixelTheme.darkBorderSubtle
                      : PixelTheme.pixelBorder.withValues(alpha: 0.3)),
                PixelMenuItem(
                  compact: true,
                  icon: Icons.attach_file,
                  label: '附件',
                  onTap: () {
                    _closeMenu();
                    widget.onFilePressed?.call();
                  }),
              ])))));
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return CompositedTransformTarget(
      link: _layerLink,
      child: GestureDetector(
        onTap: _toggleMenu,
        child: AnimatedRotation(
          turns: _isMenuOpen ? 0.125 : 0, // 45度旋转
          duration: const Duration(milliseconds: 200),
          child: Icon(
            Icons.add,
            size: 22,
            color: isDark
                ? PixelTheme.darkSecondaryText
                : PixelTheme.textSecondary))));
  }
}

/// 历史对话抽屉内容组件
class _ConversationDrawerContent extends ConsumerStatefulWidget {
  const _ConversationDrawerContent({
    required this.conversations,
    required this.currentConversationId,
    required this.interruptedConvIds,
    required this.onSelectConversation,
    required this.onDeleteConversation,
  });
  final List<ChatConversation> conversations;
  final String? currentConversationId;
  final Set<String> interruptedConvIds;
  final Function(ChatConversation) onSelectConversation;
  final Function(ChatConversation) onDeleteConversation;

  @override
  ConsumerState<_ConversationDrawerContent> createState() =>
      _ConversationDrawerContentState();
}

class _ConversationDrawerContentState
    extends ConsumerState<_ConversationDrawerContent> {
  String _formatTime(DateTime dateTime) {
    final now = DateTime.now();
    final diff = now.difference(dateTime);

    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inHours < 1) return '${diff.inMinutes}分钟前';
    if (diff.inDays < 1) return '${diff.inHours}小时前';
    if (diff.inDays < 7) return '${diff.inDays}天前';
    return '${dateTime.month}/${dateTime.day}';
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primaryColor = isDark ? PixelTheme.darkPrimary : PixelTheme.primary;
    final generatingSessions = ref.watch(agentSessionProvider);

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.only(left: 6),
        child: Column(
          children: [
            // 标题栏
            Padding(
              padding: const EdgeInsets.all(20),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: isDark
                          ? PixelTheme.darkElevated
                          : PixelTheme.surfaceVariant,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: primaryColor, width: 1)),
                    child: Icon(Icons.chat_bubble_rounded,
                        size: 20, color: primaryColor)),
                  const SizedBox(width: 14),
                  Text(
                    '历史对话',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w600,
                      color: isDark
                          ? PixelTheme.darkPrimaryText
                          : PixelTheme.textPrimary)),
                ])),
            // 对话列表
            Expanded(
              child: widget.conversations.isEmpty
                  ? _buildEmptyState()
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      addAutomaticKeepAlives: false,
                      addRepaintBoundaries: true,
                      itemCount: widget.conversations.length,
                      itemBuilder: (ctx, i) {
                        final conv = widget.conversations[i];
                        final isSelected =
                            conv.id == widget.currentConversationId;
                        final isGenerating =
                            generatingSessions[conv.id] == true;
                        final hasInterrupted =
                            widget.interruptedConvIds.contains(conv.id);
                        return _ConversationTile(
                          key: ValueKey(conv.id),
                          conversation: conv,
                          isSelected: isSelected,
                          isGenerating: isGenerating,
                          hasInterrupted: hasInterrupted,
                          formatTime: _formatTime,
                          onTap: () => widget.onSelectConversation(conv),
                          onDelete: () => widget.onDeleteConversation(conv));
                      })),
          ])));
  }

  Widget _buildEmptyState() {
    // 普通对话空态不放引导文案。
    return const SizedBox.shrink();
  }

  // ignore: unused_element
  void _showDeleteDialog(ChatConversation conv) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: PixelTheme.surfaceElevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(PixelTheme.radiusLg)),
        title: const Text('删除对话',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
        content: Text(
          '确定删除 "${conv.title}" 吗？\n此操作不可恢复。',
          style: const TextStyle(fontSize: 14)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消')),
          GradientButton(
            onPressed: () {
              Navigator.pop(ctx);
              widget.onDeleteConversation(conv);
            },
            child: const Text('删除', style: TextStyle(color: Colors.white))),
        ]));
  }
}

/// 单个对话项组件
class _ConversationTile extends StatefulWidget {
  const _ConversationTile({
    required this.conversation,
    required this.isSelected,
    required this.formatTime,
    required this.onTap,
    required this.onDelete,
    super.key,
    this.isGenerating = false,
    this.hasInterrupted = false,
  });
  final ChatConversation conversation;
  final bool isSelected;
  final bool isGenerating;
  final bool hasInterrupted;
  final String Function(DateTime) formatTime;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  State<_ConversationTile> createState() => _ConversationTileState();
}

class _ConversationTileState extends State<_ConversationTile>
    with SingleTickerProviderStateMixin {
  bool _pendingDelete = false;
  bool _removing = false;
  late final AnimationController _removeController;
  late final Animation<double> _removeAnimation;

  @override
  void initState() {
    super.initState();
    _removeController = AnimationController(
        duration: const Duration(milliseconds: 300), vsync: this);
    _removeAnimation =
        CurvedAnimation(parent: _removeController, curve: Curves.easeIn);
  }

  @override
  void dispose() {
    _removeController.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_ConversationTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isSelected != oldWidget.isSelected ||
        widget.conversation.id != oldWidget.conversation.id) {
      if (_pendingDelete) {
        setState(() => _pendingDelete = false);
      }
    }
  }

  void _handleDelete() {
    if (_pendingDelete) {
      // 确认删除：播放滑出动画，完成后真正删除
      setState(() => _removing = true);
      _removeController.forward().then((_) {
        if (mounted) widget.onDelete();
      });
    } else {
      setState(() => _pendingDelete = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (_removing) {
      return SizeTransition(
        sizeFactor: Tween<double>(begin: 1, end: 0).animate(_removeAnimation),
        child: FadeTransition(
          opacity: Tween<double>(begin: 1, end: 0).animate(_removeAnimation),
          child: _buildTile(isDark)));
    }

    return Dismissible(
      key: Key(widget.conversation.id),
      direction: DismissDirection.endToStart,
      confirmDismiss: (_) async {
        _handleDelete();
        return false;
      },
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        color: PixelTheme.error.withValues(alpha: 0.15),
        child: const Icon(Icons.delete_outline, color: PixelTheme.error)),
      child: _buildTile(isDark));
  }

  Widget _buildTile(bool isDark) {
    final selectedBg = isDark
        ? PixelTheme.darkPrimary.withValues(alpha: 0.1)
        : PixelTheme.primary.withValues(alpha: 0.1);
    final unselectedBg = isDark
        ? PixelTheme.darkElevated
        : PixelTheme.surfaceVariant.withValues(alpha: 0.3);
    final iconBgColor = widget.isSelected
        ? null
        : (isDark ? PixelTheme.darkElevated : PixelTheme.surfaceVariant);
    final iconFgColor =
        widget.isSelected ? Colors.white : PixelTheme.textSecondaryFor(isDark);
    final titleColor = widget.isSelected
        ? PixelTheme.primaryFor(isDark)
        : PixelTheme.textPrimaryFor(isDark);
    final subtitleColor =
        _pendingDelete ? PixelTheme.error : PixelTheme.textMutedFor(isDark);
    final deleteIconColor =
        _pendingDelete ? PixelTheme.error : PixelTheme.textMutedFor(isDark);

    return InkWell(
      borderRadius: BorderRadius.circular(12),
      highlightColor: Colors.transparent,
      splashColor: Colors.transparent,
      onTap: () {
        if (_pendingDelete) {
          setState(() => _pendingDelete = false);
        }
        widget.onTap();
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        decoration: BoxDecoration(
          color: widget.isSelected ? selectedBg : unselectedBg,
          borderRadius: BorderRadius.circular(12),
          border: _pendingDelete
              ? Border.all(color: PixelTheme.error, width: 1.5)
              : (widget.isSelected
                  ? Border.all(
                      color:
                          PixelTheme.primaryFor(isDark).withValues(alpha: 0.3),
                      width: 1)
                  : null)),
        child: Row(
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                gradient: widget.isSelected
                    ? (isDark
                        ? PixelTheme.darkPrimaryGradient
                        : PixelTheme.primaryGradient)
                    : null,
                color: iconBgColor,
                borderRadius: BorderRadius.circular(10)),
              child: widget.hasInterrupted
                  ? const Icon(
                      Icons.warning_amber_rounded,
                      size: 20,
                      color: PixelTheme.warning)
                  : Icon(
                      Icons.chat_bubble_rounded,
                      size: 20,
                      color: iconFgColor)),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 150),
                    child: _pendingDelete
                        ? const Text(
                            '再次点击删除',
                            key: ValueKey('delete_confirm'),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: PixelTheme.error),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis)
                        : Text(
                            widget.conversation.title,
                            key: const ValueKey('title'),
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: widget.isSelected
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                              color: titleColor),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis)),
                  const SizedBox(height: 4),
                  Text(
                    _pendingDelete
                        ? '确定要删除此对话吗？'
                        : widget.hasInterrupted
                            ? '生成中断 · ${widget.formatTime(widget.conversation.updatedAt)}'
                            : widget.formatTime(widget.conversation.updatedAt),
                    style: TextStyle(
                      fontSize: 12,
                      color: widget.hasInterrupted && !_pendingDelete
                          ? PixelTheme.warning
                          : subtitleColor)),
                ])),
            if (widget.isGenerating)
              const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: PixelTheme.success))
            else
              IconButton(
                icon: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 200),
                  child: Icon(
                    _pendingDelete
                        ? Icons.warning_amber_rounded
                        : Icons.delete_outline,
                    key: ValueKey(_pendingDelete),
                    size: 20,
                    color: deleteIconColor)),
                onPressed: _handleDelete),
          ])));
  }
}

/// 截断检测器
// ignore: unused_element
class _TruncationDetector {
  // ignore: unused_element
  static bool isTruncated(String content) {
    if (content.isEmpty) return false;

    if (_endsWithMidSentencePunctuation(content)) return true;
    if (_hasUnclosedBrackets(content)) return true;
    if (_hasUnclosedQuotes(content)) return true;
    if (_hasUnclosedCodeBlock(content)) return true;
    if (_isIncompleteMarkdown(content)) return true;

    return false;
  }

  static bool _endsWithMidSentencePunctuation(String content) {
    final midSentencePatterns = [
      RegExp(r'[,，;；:：]$'),
      RegExp(r'[,，]\s*$'),
      RegExp(r'\.\.\.$'),
      RegExp(r'[,，]\s*\n$'),
    ];
    return midSentencePatterns.any((p) => p.hasMatch(content));
  }

  static bool _hasUnclosedBrackets(String content) {
    final brackets = {'(': ')', '[': ']', '{': '}', '<': '>'};
    final stack = <String>[];
    bool inCodeBlock = false;

    for (int i = 0; i < content.length; i++) {
      if (i + 2 < content.length && content.substring(i, i + 3) == '```') {
        inCodeBlock = !inCodeBlock;
        i += 2;
        continue;
      }
      if (inCodeBlock) continue;

      final c = content[i];
      if (brackets.containsKey(c)) {
        stack.add(c);
      } else if (brackets.containsValue(c)) {
        if (stack.isEmpty) return true;
        final last = stack.removeLast();
        if (brackets[last] != c) return true;
      }
    }
    return stack.isNotEmpty;
  }

  static bool _hasUnclosedQuotes(String content) {
    int singleQuotes = 0;
    int doubleQuotes = 0;
    bool inCode = false;

    for (int i = 0; i < content.length; i++) {
      final c = content[i];
      if (c == '`' && (i == 0 || content[i - 1] != '\\')) {
        inCode = !inCode;
        continue;
      }
      if (inCode) continue;

      if (c == "'" && (i == 0 || content[i - 1] != '\\')) singleQuotes++;
      if (c == '"' && (i == 0 || content[i - 1] != '\\')) doubleQuotes++;
    }
    return singleQuotes % 2 != 0 || doubleQuotes % 2 != 0;
  }

  static bool _hasUnclosedCodeBlock(String content) {
    final codeBlockCount = '```'.allMatches(content).length;
    return codeBlockCount % 2 != 0;
  }

  static bool _isIncompleteMarkdown(String content) {
    if (content.contains('|') && !content.contains('\n|')) return true;
    final tableRows =
        content.split('\n').where((l) => l.startsWith('|')).length;
    if (tableRows > 0 && !content.contains('---')) return true;
    return false;
  }
}

/// Token Plan 错误提示（简化版）
class _TokenPlanBanner extends StatelessWidget {
  const _TokenPlanBanner({required this.message, required this.onDismiss});
  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF2D1B1B) : const Color(0xFFFEF2F2),
        border: Border(
          bottom: BorderSide(
              color: PixelTheme.error.withValues(alpha: 0.3), width: 1))),
      child: SafeArea(
        bottom: false,
        child: Row(
          children: [
            const Icon(Icons.info_outline, size: 16, color: PixelTheme.error),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                message,
                style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 12,
                    color: isDark
                        ? PixelTheme.darkPrimaryText
                        : PixelTheme.textPrimary))),
            GestureDetector(
              onTap: onDismiss,
              child: Icon(Icons.close,
                  size: 18,
                  color:
                      isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted)),
          ])));
  }
}

class _AttachmentItem {
  _AttachmentItem({
    required this.type,
    required this.fileName,
    required this.mimeType,
    required this.fileSize,
    this.base64,
    this.extractedText,
  }) {
    if (base64 != null && base64!.isNotEmpty) {
      try {
        _cachedBytes = base64Decode(base64!);
      } catch (_) {
        _cachedBytes = null;
      }
    }
  }
  final AttachmentType type;
  final String? base64;
  final String fileName;
  final String mimeType;
  final int fileSize;
  final String? extractedText;
  Uint8List? _cachedBytes;

  Uint8List? get thumbnailBytes => _cachedBytes;

  String get formattedSize {
    if (fileSize < 1024) return '${fileSize}B';
    if (fileSize < 1024 * 1024)
      return '${(fileSize / 1024).toStringAsFixed(1)}KB';
    return '${(fileSize / (1024 * 1024)).toStringAsFixed(1)}MB';
  }
}
