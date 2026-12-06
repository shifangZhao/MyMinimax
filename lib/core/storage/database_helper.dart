import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';

class DatabaseHelper {
  static Database? _database;

  /// 轻量单例：底层 [_database] 是静态的，因此多处 new 出来的实例共用同一连接。
  /// 给不持有依赖注入链的 core 层组件（如 ToolActivationStore）一个直接入口。
  static final DatabaseHelper instance = DatabaseHelper();

  Future<Database> get database async {
    _database ??= await _initDatabase();
    return _database!;
  }

  Future<Database> _initDatabase() async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, 'agent_app.db');

return openDatabase(
      path,
      version: 10,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
  }

  Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE conversations (
        id TEXT PRIMARY KEY,
        title TEXT,
        summary TEXT,
        context_data TEXT,
        kind TEXT DEFAULT 'chat',
        tool_groups TEXT,
        created_at INTEGER,
        updated_at INTEGER
      )
    ''');

    await db.execute('''
      CREATE TABLE messages (
        id TEXT PRIMARY KEY,
        conversation_id TEXT,
        role TEXT,
        content TEXT,
        created_at INTEGER,
        is_truncated INTEGER DEFAULT 0,
        partial_content TEXT,
        token_offset INTEGER DEFAULT 0,
        content_hash TEXT,
        message_version INTEGER DEFAULT 1,
        depends_on TEXT,
        stream_state TEXT DEFAULT "completed",
        image_base64 TEXT,
        thinking TEXT,
        file_name TEXT,
        file_type TEXT,
        mime_type TEXT,
        file_size INTEGER,
        extracted_text TEXT,
        parts TEXT,
        FOREIGN KEY (conversation_id) REFERENCES conversations(id)
      )
    ''');

    await db.execute('''
      CREATE TABLE tool_calls (
        id TEXT PRIMARY KEY,
        conversation_id TEXT NOT NULL,
        message_id TEXT,
        tool_name TEXT NOT NULL,
        input_summary TEXT,
        output_summary TEXT,
        success INTEGER NOT NULL DEFAULT 0,
        duration_ms INTEGER,
        risk_score REAL,
        created_at INTEGER,
        FOREIGN KEY (conversation_id) REFERENCES conversations(id)
      )
    ''');


    // 记忆系统 — memories + tasks 表
    await db.execute('''
      CREATE TABLE IF NOT EXISTS memories (
        id TEXT PRIMARY KEY,
        memory_type TEXT NOT NULL DEFAULT 'semantic',
        content TEXT NOT NULL,
        content_hash TEXT,
        category TEXT DEFAULT 'static',
        key TEXT,
        entities TEXT DEFAULT '[]',
        confidence TEXT DEFAULT 'medium',
        source TEXT DEFAULT 'ai',
        source_detail TEXT DEFAULT '',
        status TEXT DEFAULT 'active',
        superseded_by TEXT,
        created_at INTEGER NOT NULL,
        updated_at INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS tasks (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL DEFAULT '',
        description TEXT NOT NULL DEFAULT '',
        task_type TEXT NOT NULL DEFAULT 'scheduled',
        interval_seconds INTEGER NOT NULL DEFAULT 0,
        due_at INTEGER,
        next_run_at INTEGER,
        status TEXT NOT NULL DEFAULT 'active',
        is_active INTEGER NOT NULL DEFAULT 1,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        timeout_seconds INTEGER NOT NULL DEFAULT 120,
        max_retries INTEGER NOT NULL DEFAULT 1,
        origin_conversation_id TEXT,
        thread_conversation_id TEXT,
        last_run_at INTEGER,
        run_count INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        catch_up_policy TEXT NOT NULL DEFAULT 'skip',
        tool_policy TEXT NOT NULL DEFAULT 'safe',
        context_policy TEXT NOT NULL DEFAULT 'fresh'
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS task_runs (
        id TEXT PRIMARY KEY,
        task_id TEXT NOT NULL,
        scheduled_at INTEGER NOT NULL,
        started_at INTEGER,
        finished_at INTEGER,
        status TEXT NOT NULL DEFAULT 'scheduled',
        attempt INTEGER NOT NULL DEFAULT 0,
        lease_until INTEGER,
        error TEXT,
        result_summary TEXT,
        conversation_id TEXT,
        created_at INTEGER NOT NULL,
        UNIQUE(task_id, scheduled_at)
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_tasks_status ON tasks(status)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_tasks_next_run ON tasks(next_run_at)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_task_runs_task ON task_runs(task_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_task_runs_status ON task_runs(status)');

    // pause_checkpoints — 流式断点恢复
    await db.execute('''
      CREATE TABLE IF NOT EXISTS pause_checkpoints (
        id TEXT PRIMARY KEY,
        message_id TEXT NOT NULL,
        context_data TEXT,
        created_at INTEGER NOT NULL
      )
    ''');

    // agent_traces — 代理执行追踪
    await db.execute('''
      CREATE TABLE IF NOT EXISTS agent_traces (
        id TEXT PRIMARY KEY,
        conversation_id TEXT NOT NULL,
        trace_data TEXT NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_agent_traces_conv ON agent_traces(conversation_id)');

    // trend_platforms — 热搜平台
    await db.execute('''
      CREATE TABLE IF NOT EXISTS trend_platforms (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        category TEXT,
        created_at INTEGER NOT NULL
      )
    ''');

    // trend_news_items — 热搜新闻条目
    await db.execute('''
      CREATE TABLE IF NOT EXISTS trend_news_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        platform_id TEXT NOT NULL,
        rank INTEGER,
        url TEXT,
        mobile_url TEXT,
        hot_value TEXT,
        extra TEXT,
        cover TEXT,
        first_crawl_time INTEGER,
        last_crawl_time INTEGER,
        crawl_count INTEGER DEFAULT 1
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_trend_news_platform ON trend_news_items(platform_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_trend_news_title ON trend_news_items(title)');

    // trend_crawl_records — 爬取批次记录
    await db.execute('''
      CREATE TABLE IF NOT EXISTS trend_crawl_records (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        crawl_time INTEGER NOT NULL,
        news_count INTEGER DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');

    // trend_crawl_source_statuses — 各数据源爬取状态
    await db.execute('''
      CREATE TABLE IF NOT EXISTS trend_crawl_source_statuses (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        record_id INTEGER NOT NULL,
        platform_id TEXT NOT NULL,
        status TEXT NOT NULL,
        created_at INTEGER NOT NULL
      )
    ''');

    // trend_rank_history — 热搜排名历史
    await db.execute('''
      CREATE TABLE IF NOT EXISTS trend_rank_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        news_item_id INTEGER NOT NULL,
        rank INTEGER NOT NULL,
        crawl_time INTEGER NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_trend_rank_news ON trend_rank_history(news_item_id)');

    // python_scripts — Python 脚本库
    await db.execute('''
      CREATE TABLE IF NOT EXISTS python_scripts (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        description TEXT NOT NULL DEFAULT '',
        code TEXT NOT NULL,
        params_json TEXT NOT NULL DEFAULT '{}',
        timeout_ms INTEGER NOT NULL DEFAULT 60000,
        schedule_enabled INTEGER NOT NULL DEFAULT 0,
        schedule_interval_seconds INTEGER NOT NULL DEFAULT 0,
        schedule_due_at INTEGER,
        schedule_task_id TEXT,
        last_run_at INTEGER,
        last_status TEXT,
        last_output TEXT,
        run_count INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS python_script_runs (
        id TEXT PRIMARY KEY,
        script_id TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'success',
        output TEXT,
        error TEXT,
        exit_code INTEGER,
        duration_ms INTEGER,
        trigger TEXT NOT NULL DEFAULT 'manual',
        started_at INTEGER NOT NULL,
        finished_at INTEGER
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_py_script_runs_script ON python_script_runs(script_id)');

  }

  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 9) {
      // v8 → v9: 移除未使用的 Notes / 文档 / 向量缓存表
      await db.execute('DROP TABLE IF EXISTS notes_fts');
      await db.execute('DROP TABLE IF EXISTS note_links');
      await db.execute('DROP TABLE IF EXISTS note_templates');
      await db.execute('DROP TABLE IF EXISTS notes');
      await db.execute('DROP TABLE IF EXISTS documents');
      await db.execute('DROP TABLE IF EXISTS memory_embeddings');
    }
    if (oldVersion < 10) {
      // v9 → v10: Python 脚本库与运行历史
      await db.execute('''
        CREATE TABLE IF NOT EXISTS python_scripts (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          description TEXT NOT NULL DEFAULT '',
          code TEXT NOT NULL,
          params_json TEXT NOT NULL DEFAULT '{}',
          timeout_ms INTEGER NOT NULL DEFAULT 60000,
          schedule_enabled INTEGER NOT NULL DEFAULT 0,
          schedule_interval_seconds INTEGER NOT NULL DEFAULT 0,
          schedule_due_at INTEGER,
          schedule_task_id TEXT,
          last_run_at INTEGER,
          last_status TEXT,
          last_output TEXT,
          run_count INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS python_script_runs (
          id TEXT PRIMARY KEY,
          script_id TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'success',
          output TEXT,
          error TEXT,
          exit_code INTEGER,
          duration_ms INTEGER,
          trigger TEXT NOT NULL DEFAULT 'manual',
          started_at INTEGER NOT NULL,
          finished_at INTEGER
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS idx_py_script_runs_script ON python_script_runs(script_id)');
    }
  }

  // Conversation CRUD
  Future<String> createConversation(String title, {String? id, String kind = 'chat'}) async {
    final db = await database;
    id ??= DateTime.now().millisecondsSinceEpoch.toString();
    final now = DateTime.now().millisecondsSinceEpoch;
    await db.insert('conversations', {
      'id': id,
      'title': title,
      'summary': '',
      'kind': kind,
      'created_at': now,
      'updated_at': now,
    });
    return id;
  }

  Future<List<Map<String, dynamic>>> getConversations({bool includeTaskThreads = false}) async {
    final db = await database;
    return db.query(
      'conversations',
      where: includeTaskThreads ? null : "COALESCE(kind, 'chat') != 'task'",
      orderBy: 'updated_at DESC',
    );
  }

  Future<Map<String, dynamic>?> getConversation(String id) async {
    final db = await database;
    final rows = await db.query('conversations', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  Future<void> deleteConversation(String id) async {
    final db = await database;
    await db.delete('messages', where: 'conversation_id = ?', whereArgs: [id]);
    await db.delete('conversations', where: 'id = ?', whereArgs: [id]);
  }

  Future<void> deleteMessagesByConversation(String conversationId) async {
    final db = await database;
    await db.delete('messages', where: 'conversation_id = ?', whereArgs: [conversationId]);
  }

  Future<void> deleteMessage(String messageId) async {
    final db = await database;
    await db.delete('messages', where: 'id = ?', whereArgs: [messageId]);
  }

  Future<void> updateConversationSummary(String conversationId, String summary) async {
    final db = await database;
    await db.update(
      'conversations',
      {'summary': summary, 'updated_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [conversationId],
    );
  }


  Future<String?> getConversationSummary(String conversationId) async {
    final db = await database;
    final result = await db.query(
      'conversations',
      columns: ['summary'],
      where: 'id = ?',
      whereArgs: [conversationId],
    );
    return result.isNotEmpty ? result.first['summary'] as String? : null;
  }

  /// 已激活的工具组（逗号分隔组名，空/不存在 = 仅 basic）。
  Future<String?> getConversationToolGroups(String conversationId) async {
    final db = await database;
    final result = await db.query(
      'conversations',
      columns: ['tool_groups'],
      where: 'id = ?',
      whereArgs: [conversationId],
    );
    return result.isNotEmpty ? result.first['tool_groups'] as String? : null;
  }

  Future<void> updateConversationToolGroups(
      String conversationId, String groups) async {
    final db = await database;
    await db.update(
      'conversations',
      {'tool_groups': groups},
      where: 'id = ?',
      whereArgs: [conversationId],
    );
  }

  Future<void> updateConversationContext(String conversationId, Map<String, dynamic> contextData) async {
    final db = await database;
    await db.update(
      'conversations',
      {
        'context_data': contextData.isNotEmpty ? jsonEncode(contextData) : null,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [conversationId],
    );
  }

  Future<Map<String, dynamic>?> getConversationContext(String conversationId) async {
    final db = await database;
    final result = await db.query(
      'conversations',
      columns: ['context_data'],
      where: 'id = ?',
      whereArgs: [conversationId],
    );
    if (result.isEmpty || result.first['context_data'] == null) return null;
    try {
      return jsonDecode(result.first['context_data'] as String) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  // Message CRUD
  Future<String> addMessage(String conversationId, String role, String content, {
    String? id,
    String? imageBase64,
    String? thinking,
    String? fileName,
    String? fileType,
    String? mimeType,
    int? fileSize,
    String? extractedText,
    String? parts,
  }) async {
    final db = await database;
    final msgId = id ?? DateTime.now().microsecondsSinceEpoch.toString();
    await db.insert('messages', {
      'id': msgId,
      'conversation_id': conversationId,
      'role': role,
      'content': content,
      'created_at': DateTime.now().millisecondsSinceEpoch,
      'is_truncated': 0,
      'partial_content': null,
      'token_offset': 0,
      'content_hash': null,
      'message_version': 1,
      'depends_on': null,
      'stream_state': 'completed',
      'image_base64': imageBase64,
      'thinking': thinking,
      'file_name': fileName,
      'file_type': fileType,
      'mime_type': mimeType,
      'file_size': fileSize,
      'extracted_text': extractedText,
      'parts': parts,
    });
    await db.update(
      'conversations',
      {'updated_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [conversationId],
    );
    return msgId;
  }

  Future<List<Map<String, dynamic>>> getMessages(String conversationId) async {
    final db = await database;
    return db.query('messages', where: 'conversation_id = ?', whereArgs: [conversationId], orderBy: 'created_at ASC');
  }

  /// 回溯：删除指定消息及之后的所有消息（物理删除）
  Future<int> deleteMessagesFrom(String conversationId, String messageId) async {
    final db = await database;
    final results = await db.query('messages',
      where: 'id = ?', whereArgs: [messageId],
      columns: ['created_at']);
    if (results.isEmpty) return 0;
    final ts = results.first['created_at'] as int;
    return db.delete('messages',
      where: 'conversation_id = ? AND created_at >= ?',
      whereArgs: [conversationId, ts]);
  }

  Future<void> updatePartialMessage({
    required String messageId,
    String? conversationId,
    required String partialContent,
    required int tokenOffset,
    required bool isTruncated,
    required String streamState,
    String? parts,
  }) async {
    final db = await database;
    final affected = await db.update(
      'messages',
      {
        'partial_content': partialContent,
        'token_offset': tokenOffset,
        'is_truncated': isTruncated ? 1 : 0,
        'stream_state': streamState,
        if (parts != null) 'parts': parts,
      },
      where: 'id = ?',
      whereArgs: [messageId],
    );
    if (affected == 0 && conversationId != null) {
      await db.insert('messages', {
        'id': messageId,
        'conversation_id': conversationId,
        'role': 'assistant',
        'content': '',
        'created_at': DateTime.now().millisecondsSinceEpoch,
        'is_truncated': isTruncated ? 1 : 0,
        'partial_content': partialContent,
        'token_offset': tokenOffset,
        'stream_state': streamState,
        'message_version': 1,
        if (parts != null) 'parts': parts,
      });
    }
  }

  Future<void> updateMessageDependsOn(String messageId, String? dependsOn) async {
    final db = await database;
    await db.update(
      'messages',
      {'depends_on': dependsOn},
      where: 'id = ?',
      whereArgs: [messageId],
    );
  }

  Future<void> updateMessageVersion(String messageId, int version) async {
    final db = await database;
    await db.update(
      'messages',
      {'message_version': version},
      where: 'id = ?',
      whereArgs: [messageId],
    );
  }

  Future<void> updateConversationLastTruncated(String conversationId, String? messageId) async {
    final db = await database;
    await db.update(
      'conversations',
      {'last_truncated_id': messageId},
      where: 'id = ?',
      whereArgs: [conversationId],
    );
  }

  Future<List<Map<String, dynamic>>> getTruncatedMessages(String conversationId) async {
    final db = await database;
    return db.query(
      'messages',
      where: 'conversation_id = ? AND is_truncated = 1',
      whereArgs: [conversationId],
      orderBy: 'created_at DESC',
    );
  }

  // ===== Tool Calls (v11) =====

  Future<void> insertToolCall({
    required String id,
    required String conversationId,
    String? messageId,
    required String toolName,
    String? inputSummary,
    String? outputSummary,
    required bool success,
    int? durationMs,
    double? riskScore,
  }) async {
    final db = await database;
    await db.insert('tool_calls', {
      'id': id,
      'conversation_id': conversationId,
      'message_id': messageId,
      'tool_name': toolName,
      'input_summary': inputSummary,
      'output_summary': outputSummary,
      'success': success ? 1 : 0,
      'duration_ms': durationMs,
      'risk_score': riskScore,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> updateToolCallEnd({
    required String id,
    required bool success,
    required String outputSummary,
    required int durationMs,
  }) async {
    final db = await database;
    await db.update(
      'tool_calls',
      {
        'success': success ? 1 : 0,
        'output_summary': outputSummary,
        'duration_ms': durationMs,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<List<Map<String, dynamic>>> getToolCallsForConversation(
    String conversationId, {
    int limit = 100,
  }) async {
    final db = await database;
    return db.query(
      'tool_calls',
      where: 'conversation_id = ?',
      whereArgs: [conversationId],
      orderBy: 'created_at DESC',
      limit: limit,
    );
  }

  Future<List<Map<String, dynamic>>> getToolCallsByTool(
    String toolName, {
    int limit = 100,
  }) async {
    final db = await database;
    return db.query(
      'tool_calls',
      where: 'tool_name = ?',
      whereArgs: [toolName],
      orderBy: 'created_at DESC',
      limit: limit,
    );
  }

  Future<Map<String, dynamic>> getToolCallStats(String conversationId) async {
    final db = await database;
    final result = await db.rawQuery('''
      SELECT
        COUNT(*) as totalCalls,
        CAST(SUM(CASE WHEN success = 1 THEN 1 ELSE 0 END) AS REAL) / COUNT(*) as successRate,
        AVG(duration_ms) as avgDurationMs,
        AVG(risk_score) as avgRiskScore
      FROM tool_calls
      WHERE conversation_id = ?
    ''', [conversationId]);
    if (result.isEmpty || result.first['totalCalls'] == 0) {
      return {'totalCalls': 0, 'successRate': 0.0, 'avgDurationMs': 0, 'avgRiskScore': 0.0};
    }
    return result.first;
  }

  Future<void> deleteToolCallsForConversation(String conversationId) async {
    final db = await database;
    await db.delete('tool_calls', where: 'conversation_id = ?', whereArgs: [conversationId]);
  }

  /// 重写某条消息的正文（续写/重新生成时改写同一行，并抬版本号）
  Future<void> updateMessageContent(String messageId, String newContent) async {
    final db = await database;
    await db.update(
      'messages',
      {'content': newContent, 'message_version': 1},
      where: 'id = ?',
      whereArgs: [messageId],
    );
  }

  // ===== Memory CRUD =====

  Future<List<Map<String, dynamic>>> getAllMemories({String? status}) async {
    final db = await database;
    if (status != null) {
      return db.query('memories', where: 'status = ?', whereArgs: [status]);
    }
    return db.query('memories');
  }

  Future<void> insertMemory(Map<String, dynamic> row) async {
    final db = await database;
    await db.insert('memories', row);
  }

  Future<void> updateMemory(String id, Map<String, dynamic> data) async {
    final db = await database;
    data['updated_at'] = DateTime.now().millisecondsSinceEpoch;
    await db.update('memories', data, where: 'id = ?', whereArgs: [id]);
  }

  Future<void> deleteMemory(String id) async {
    final db = await database;
    await db.delete('memories', where: 'id = ?', whereArgs: [id]);
  }

  Future<List<Map<String, dynamic>>> searchMemoriesFts(String query) async {
    final db = await database;
    // LIKE-based fallback (FTS5 virtual table requires complex setup).
    // Filters active memories where content or key contains the query.
    final like = '%$query%';
    return db.query(
      'memories',
      where: 'status = ? AND (content LIKE ? OR key LIKE ?)',
      whereArgs: ['active', like, like],
    );
  }

  // ===== Pause Checkpoints =====
  Future<void> savePauseCheckpoint(String messageId, String contextData) async {
    final db = await database;
    // 同一消息只保留最新快照：快照含完整历史与图片，只插不删会持续膨胀。
    await db.delete(
      'pause_checkpoints',
      where: 'message_id = ?',
      whereArgs: [messageId],
    );
    // 顺带清理 7 天前的快照（被放弃的会话不会一直占空间）。
    await db.delete(
      'pause_checkpoints',
      where: 'created_at < ?',
      whereArgs: [
        DateTime.now()
            .subtract(const Duration(days: 7))
            .millisecondsSinceEpoch
      ],
    );
    await db.insert('pause_checkpoints', {
      'id': DateTime.now().microsecondsSinceEpoch.toString(),
      'message_id': messageId,
      'context_data': contextData,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> deletePauseCheckpoint(String messageId) async {
    final db = await database;
    await db.delete(
      'pause_checkpoints',
      where: 'message_id = ?',
      whereArgs: [messageId],
    );
  }

  Future<Map<String, dynamic>?> getPauseCheckpoint(String messageId) async {
    final db = await database;
    final result = await db.query(
      'pause_checkpoints',
      where: 'message_id = ?',
      whereArgs: [messageId],
      orderBy: 'created_at DESC',
      limit: 1,
    );
    return result.isNotEmpty ? result.first : null;
  }

  // ===== Stream Messages =====
  Future<void> finalizeStreamMessage({
    required String messageId,
    required String conversationId,
    required String content,
    String? thinking,
    String? parts,
  }) async {
    final db = await database;
    final affected = await db.update(
      'messages',
      {
        'content': content,
        'thinking': thinking,
        if (parts != null) 'parts': parts,
        'is_truncated': 0,
        'partial_content': null,
        'stream_state': 'completed',
      },
      where: 'id = ?',
      whereArgs: [messageId],
    );
    if (affected == 0) {
      await db.insert('messages', {
        'id': messageId,
        'conversation_id': conversationId,
        'role': 'assistant',
        'content': content,
        'created_at': DateTime.now().millisecondsSinceEpoch,
        'is_truncated': 0,
        'partial_content': null,
        'token_offset': 0,
        'stream_state': 'completed',
        'message_version': 1,
        'thinking': thinking,
        'parts': parts,
      });
    }
    // Touch conversation updated_at
    await db.update(
      'conversations',
      {'updated_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [conversationId],
    );
  }

  Future<List<String>> fixInterruptedMessages() async {
    final db = await database;
    final result = await db.query(
      'messages',
      where: "stream_state IN ('streaming', 'paused', 'failed')",
    );
    final ids = result.map((m) => m['id'] as String).toList();
    for (final id in ids) {
      await db.update('messages', {'stream_state': 'completed'}, where: 'id = ?', whereArgs: [id]);
    }
    return ids;
  }

  Future<bool> hasInterruptedMessages(String conversationId) async {
    final db = await database;
    final result = await db.query(
      'messages',
      where: "conversation_id = ? AND stream_state IN ('streaming', 'paused', 'failed')",
      whereArgs: [conversationId],
      limit: 1,
    );
    return result.isNotEmpty;
  }

  // ===== Agent Traces =====
  Future<void> insertAgentTrace({
    required String id,
    required String conversationId,
    required String traceData,
  }) async {
    final db = await database;
    await db.insert('agent_traces', {
      'id': id,
      'conversation_id': conversationId,
      'trace_data': traceData,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 聚合 agent_traces 里各 trace 落库的 `cache` 汇总（[AgentTracer.cacheSummary]），
  /// 用来对比断点布局改动前后的命中率。
  /// [sinceMs] 只统计 created_at 之后写入的 trace；[limit] 限制扫描行数。
  Future<Map<String, dynamic>> getCacheStats({
    String? conversationId,
    int? sinceMs,
    int limit = 200,
  }) async {
    final db = await database;
    final where = <String>[];
    final whereArgs = <Object?>[];
    if (conversationId != null) {
      where.add('conversation_id = ?');
      whereArgs.add(conversationId);
    }
    if (sinceMs != null) {
      where.add('created_at >= ?');
      whereArgs.add(sinceMs);
    }
    final rows = await db.query(
      'agent_traces',
      columns: ['id', 'created_at', 'trace_data'],
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
      orderBy: 'created_at DESC',
      limit: limit,
    );

    var read = 0;
    var create = 0;
    var fresh = 0;
    var rounds = 0;
    var roundsWithUsage = 0;
    final missReasons = <String, int>{};
    final series = <Map<String, dynamic>>[];
    for (final row in rows) {
      try {
        final data = jsonDecode(row['trace_data'] as String) as Map<String, dynamic>;
        final cache = data['cache'] as Map<String, dynamic>?;
        if (cache == null) continue; // 旧 trace 没有汇总字段
        read += (cache['cache_read'] as int?) ?? 0;
        create += (cache['cache_create'] as int?) ?? 0;
        fresh += (cache['cache_fresh'] as int?) ?? 0;
        rounds += (cache['rounds'] as int?) ?? 0;
        roundsWithUsage += (cache['rounds_with_cache_usage'] as int?) ?? 0;
        final reasons = cache['miss_reasons'];
        if (reasons is Map) {
          for (final e in reasons.entries) {
            final key = e.key.toString();
            missReasons[key] = (missReasons[key] ?? 0) + ((e.value as int?) ?? 0);
          }
        }
        series.add({
          'trace_id': row['id'],
          'created_at': row['created_at'],
          'hit_rate': cache['hit_rate'],
          'rounds': cache['rounds'],
        });
      } catch (_) {
        continue; // 脏数据不影响整体统计
      }
    }
    final total = read + create + fresh;
    return {
      'traces': series.length,
      'rounds': rounds,
      'rounds_with_cache_usage': roundsWithUsage,
      'cache_read': read,
      'cache_create': create,
      'cache_fresh': fresh,
      'hit_rate': total == 0 ? 0.0 : read / total,
      'miss_reasons': missReasons,
      'series': series,
    };
  }

  // ===== Trends: Platforms =====
  Future<void> batchUpsertTrendPlatforms(List<({String id, String name, String category})> platforms) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final batch = db.batch();
    for (final p in platforms) {
      batch.insert('trend_platforms', {
        'id': p.id,
        'name': p.name,
        'category': p.category,
        'created_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  // ===== Trends: News Items =====
  Future<void> batchUpsertTrendNewsItems(List<({
    String title,
    String platformId,
    int rank,
    String url,
    String? mobileUrl,
    String? hotValue,
    String? extra,
    String? cover,
    int? firstCrawlTime,
    int? lastCrawlTime,
    int? crawlCount,
  })> items) async {
    final db = await database;
    final now = DateTime.now().millisecondsSinceEpoch;
    final batch = db.batch();
    for (final item in items) {
      // Check if exists by (title, platform_id)
      final existing = await db.query(
        'trend_news_items',
        where: 'title = ? AND platform_id = ?',
        whereArgs: [item.title, item.platformId],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        final row = existing.first;
        batch.update(
          'trend_news_items',
          {
            'rank': item.rank,
            'url': item.url,
            'mobile_url': item.mobileUrl,
            'hot_value': item.hotValue,
            'extra': item.extra,
            'cover': item.cover,
            'last_crawl_time': now,
            'crawl_count': (row['crawl_count'] as int? ?? 1) + 1,
          },
          where: 'id = ?',
          whereArgs: [row['id']],
        );
      } else {
        batch.insert('trend_news_items', {
          'title': item.title,
          'platform_id': item.platformId,
          'rank': item.rank,
          'url': item.url,
          'mobile_url': item.mobileUrl,
          'hot_value': item.hotValue,
          'extra': item.extra,
          'cover': item.cover,
          'first_crawl_time': item.firstCrawlTime ?? now,
          'last_crawl_time': item.lastCrawlTime ?? now,
          'crawl_count': item.crawlCount ?? 1,
        });
      }
    }
    await batch.commit(noResult: true);
  }

  Future<Map<String, int>> getTrendNewsItemIdsByKeys(List<({String title, String platformId})> keys) async {
    final db = await database;
    final result = <String, int>{};
    for (final key in keys) {
      final rows = await db.query(
        'trend_news_items',
        columns: ['id'],
        where: 'title = ? AND platform_id = ?',
        whereArgs: [key.title, key.platformId],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        result['${key.title}|${key.platformId}'] = rows.first['id'] as int;
      }
    }
    return result;
  }

  Future<List<Map<String, dynamic>>> getTrendNewsItems({String? platformId, int limit = 100}) async {
    final db = await database;
    var where = '';
    final args = <dynamic>[];
    if (platformId != null) {
      where = 'platform_id = ?';
      args.add(platformId);
    }
    return db.query(
      'trend_news_items',
      where: where.isNotEmpty ? where : null,
      whereArgs: args.isNotEmpty ? args : null,
      orderBy: 'last_crawl_time DESC',
      limit: limit,
    );
  }

  // ===== Trends: Rank History =====
  Future<void> batchInsertTrendRankHistory(List<({int newsItemId, int rank, int crawlTime})> entries) async {
    final db = await database;
    final batch = db.batch();
    for (final e in entries) {
      batch.insert('trend_rank_history', {
        'news_item_id': e.newsItemId,
        'rank': e.rank,
        'crawl_time': e.crawlTime,
      });
    }
    await batch.commit(noResult: true);
  }

  Future<Map<int, List<int>>> getTrendRankHistoryBatch(List<int> newsItemIds) async {
    final db = await database;
    if (newsItemIds.isEmpty) return {};
    final placeholders = newsItemIds.map((_) => '?').join(',');
    final result = await db.rawQuery(
      'SELECT news_item_id, rank FROM trend_rank_history WHERE news_item_id IN ($placeholders) ORDER BY crawl_time ASC',
      newsItemIds,
    );
    final map = <int, List<int>>{};
    for (final row in result) {
      final id = row['news_item_id'] as int;
      final rank = row['rank'] as int;
      map.putIfAbsent(id, () => []).add(rank);
    }
    return map;
  }

  // ===== Trends: Today First Time =====
  Future<Map<String, Map<String, int>>> getTodayNewsFirstTime(int todayStart) async {
    final db = await database;
    final result = await db.query(
      'trend_news_items',
      where: 'first_crawl_time >= ?',
      whereArgs: [todayStart],
    );
    final map = <String, Map<String, int>>{};
    for (final row in result) {
      final pid = row['platform_id'] as String;
      final title = row['title'] as String;
      final firstTime = row['first_crawl_time'] as int? ?? 0;
      map.putIfAbsent(pid, () => {})[title] = firstTime;
    }
    return map;
  }

  Future<void> deleteOldTrendNews(int cutoff) async {
    final db = await database;
    // Delete rank history for old news
    await db.rawDelete(
      'DELETE FROM trend_rank_history WHERE news_item_id IN (SELECT id FROM trend_news_items WHERE last_crawl_time < ?)',
      [cutoff],
    );
    await db.delete('trend_news_items', where: 'last_crawl_time < ?', whereArgs: [cutoff]);
  }

}
