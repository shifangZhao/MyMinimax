import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../app/app.dart';
import '../data/memory_cache.dart';
import '../data/memory_entry.dart';
import '../data/memory_repository.dart';
import '../domain/user_memory.dart';

final memoryRepositoryProvider = Provider((ref) => MemoryRepository());

class MemoryPage extends ConsumerStatefulWidget {
  const MemoryPage({super.key});
  @override
  ConsumerState<MemoryPage> createState() => _MemoryPageState();
}

class _MemoryPageState extends ConsumerState<MemoryPage> {
  UserMemory _memory = const UserMemory();
  Map<String, List<MemoryEntry>> _openEntries = {};  // category → entries
  final Map<String, bool> _sectionExpanded = {
    'static': true, 'dynamic': true, 'pref': true, 'note': true,
    'interest': true, 'fact': true, 'experience': true, 'relationship': true,
    'health': true, 'professional': true, 'plan': true,
  };
  bool _isLoading = true;
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';
  List<MemoryEntry> _searchResults = [];
  Timer? _searchDebounce;

  bool get _isDark => Theme.of(context).brightness == Brightness.dark;

  @override
  void initState() {
    super.initState();
    _load();
    MemoryCache.instance.addListener(_onCacheChanged);
    _searchController.addListener(_onSearchChanged);
  }

  @override
  void dispose() {
    MemoryCache.instance.removeListener(_onCacheChanged);
    _searchController.dispose();
    _searchDebounce?.cancel();
    super.dispose();
  }

  void _onCacheChanged() {
    if (mounted) _load();
  }

  Future<void> _load() async {
    final repo = ref.read(memoryRepositoryProvider);
    await repo.init();
    final memory = await repo.loadMemory();
    if (mounted) {
      setState(() {
      _memory = memory;
      _openEntries = _loadOpenEntries();
      _isLoading = false;
    });
    }
  }

  /// Collect active memories from open categories (not covered by the 17 preset fields).
  Map<String, List<MemoryEntry>> _loadOpenEntries() {
    final map = <String, List<MemoryEntry>>{};
    final presetKeys = {
      'static': {'birthday', 'gender', 'nativeLanguage'},
      'dynamic': {'knowledgeBackground', 'currentIdentity', 'location', 'usingLanguage',
                  'shortTermGoals', 'shortTermInterests', 'behaviorHabits', 'namePreference'},
      'preference': {'answerStyle', 'detailLevel', 'formatPreference', 'visualPreference'},
      'notice': {'communicationRules', 'prohibitedItems', 'otherRequirements'},
    };

    for (final m in MemoryCache.instance.allActive) {
      // Skip preset keys — they're shown in the dedicated sections
      final presetForCat = presetKeys[m.category];
      if (presetForCat != null && m.key != null && presetForCat.contains(m.key)) continue;
      map.putIfAbsent(m.category, () => []).add(m);
    }
    return map;
  }

  void _refresh() {
    if (mounted) {
      setState(() {
      _memory = UserMemory(
        birthday: MemoryCache.instance.get('static', 'birthday') ?? '',
        gender: MemoryCache.instance.get('static', 'gender') ?? '',
        nativeLanguage: MemoryCache.instance.get('static', 'nativeLanguage') ?? '',
        knowledgeBackground: MemoryCache.instance.get('dynamic', 'knowledgeBackground') ?? '',
        currentIdentity: MemoryCache.instance.get('dynamic', 'currentIdentity') ?? '',
        location: MemoryCache.instance.get('dynamic', 'location') ?? '',
        usingLanguage: MemoryCache.instance.get('dynamic', 'usingLanguage') ?? '',
        shortTermGoals: MemoryCache.instance.get('dynamic', 'shortTermGoals') ?? '',
        shortTermInterests: MemoryCache.instance.get('dynamic', 'shortTermInterests') ?? '',
        behaviorHabits: MemoryCache.instance.get('dynamic', 'behaviorHabits') ?? '',
        namePreference: MemoryCache.instance.get('dynamic', 'namePreference') ?? '',
        answerStyle: MemoryCache.instance.get('preference', 'answerStyle') ?? '',
        detailLevel: MemoryCache.instance.get('preference', 'detailLevel') ?? '',
        formatPreference: MemoryCache.instance.get('preference', 'formatPreference') ?? '',
        visualPreference: MemoryCache.instance.get('preference', 'visualPreference') ?? '',
        communicationRules: MemoryCache.instance.get('notice', 'communicationRules') ?? '',
        prohibitedItems: MemoryCache.instance.get('notice', 'prohibitedItems') ?? '',
        otherRequirements: MemoryCache.instance.get('notice', 'otherRequirements') ?? '',
      );
      _openEntries = _loadOpenEntries();
    });
    }
  }

  @override
  Widget build(BuildContext context) {
    final textPrimary = _isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary;
    final textMuted = _isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted;
    final dividerColor = _isDark ? PixelTheme.darkBorderSubtle : PixelTheme.border;

    return Scaffold(
      backgroundColor: _isDark ? PixelTheme.darkBase : PixelTheme.background,
      appBar: AppBar(
        title: Text('用户记忆', style: TextStyle(fontFamily: 'monospace', color: textPrimary)),
        centerTitle: true,
        backgroundColor: _isDark ? PixelTheme.darkBase : PixelTheme.background,
        foregroundColor: textPrimary, elevation: 0,
        actions: [
          PopupMenuButton<String>(
            icon: Icon(Icons.more_vert, color: textMuted),
            color: _isDark ? PixelTheme.darkSurface : PixelTheme.surface,
            onSelected: (v) {
              if (v == 'refresh') _refresh();
            },
            itemBuilder: (ctx) => [
              const PopupMenuItem(value: 'refresh', child: Text('刷新')),
            ],
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator(color: PixelTheme.brandBlue))
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              children: [
                _buildSearchBar(textMuted),
                const SizedBox(height: 8),
                if (_searchQuery.isNotEmpty)
                  ..._buildSearchResultChildren(textPrimary, textMuted)
                else ...[
                  _buildSection('静态画像', Icons.person_outline, 'static',
                  children: [
                    _fieldRow('性别', _memory.gender, onTap: () => _editStaticChip('性别', 'static', 'gender', const ['', '男', '女', '其他']), dividerColor: dividerColor),
                    _fieldRow('生日', _memory.birthday, onTap: _editStaticDate, dividerColor: dividerColor),
                    _fieldRow('母语', _memory.nativeLanguage, onTap: () => _editStaticChip('母语', 'static', 'nativeLanguage', const ['', '中文', 'English', '其他']), dividerColor: dividerColor, isLast: true),
                  ], textPrimary: textPrimary, textMuted: textMuted),
                const SizedBox(height: 4),
                _buildSection('动态画像', Icons.auto_awesome, 'dynamic',
                  children: [
                    _fieldRow('知识背景', _memory.knowledgeBackground, dividerColor: dividerColor),
                    _fieldRow('当前身份', _memory.currentIdentity, dividerColor: dividerColor),
                    _fieldRow('所在地区', _memory.location, dividerColor: dividerColor),
                    _fieldRow('使用语言', _memory.usingLanguage, dividerColor: dividerColor),
                    _fieldRow('短期目标', _memory.shortTermGoals, dividerColor: dividerColor),
                    _fieldRow('短期兴趣', _memory.shortTermInterests, dividerColor: dividerColor),
                    _fieldRow('行为习惯', _memory.behaviorHabits, dividerColor: dividerColor),
                    _fieldRow('称呼偏好', _memory.namePreference, dividerColor: dividerColor, isLast: true),
                  ], textPrimary: textPrimary, textMuted: textMuted),
                const SizedBox(height: 4),
                _buildSection('交互偏好', Icons.tune, 'pref',
                  children: [
                    _fieldRow('回答风格', _memory.answerStyle, dividerColor: dividerColor),
                    _fieldRow('详细程度', _memory.detailLevel, dividerColor: dividerColor),
                    _fieldRow('格式偏好', _memory.formatPreference, dividerColor: dividerColor),
                    _fieldRow('视觉偏好', _memory.visualPreference, dividerColor: dividerColor, isLast: true),
                  ], textPrimary: textPrimary, textMuted: textMuted),
                const SizedBox(height: 4),
                _buildSection('注意事项', Icons.info_outline, 'note',
                  children: [
                    _fieldRow('沟通规则', _memory.communicationRules, dividerColor: dividerColor, multiline: true),
                    _fieldRow('禁止事项', _memory.prohibitedItems, dividerColor: dividerColor, multiline: true),
                    _fieldRow('其他要求', _memory.otherRequirements, dividerColor: dividerColor, multiline: true, isLast: true),
                  ], textPrimary: textPrimary, textMuted: textMuted),

                // ── 开放类别区（AI 提取的活跃记忆）──
                ..._buildOpenCategorySections(textPrimary, textMuted, dividerColor),

              ],
              ],
            ),
    );
  }

  // ═══ Section header + body ═══
  Widget _buildSection(
    String title, IconData icon, String sectionKey, {
    required List<Widget> children,
    required Color textPrimary,
    required Color textMuted,
  }) {
    final expanded = _sectionExpanded[sectionKey] ?? true;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: () => setState(() => _sectionExpanded[sectionKey] = !expanded),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
          child: Row(children: [
            Icon(icon, size: 18, color: _isDark ? PixelTheme.darkPrimary : PixelTheme.primary),
            const SizedBox(width: 8),
            Text(title, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: textPrimary)),
            const Spacer(),
            AnimatedRotation(turns: expanded ? 0.25 : 0, duration: const Duration(milliseconds: 200), child: Icon(Icons.chevron_right, size: 20, color: textMuted)),
          ]),
        ),
      ),
      AnimatedCrossFade(
        firstChild: const SizedBox(width: double.infinity),
        secondChild: Column(children: children),
        crossFadeState: expanded ? CrossFadeState.showSecond : CrossFadeState.showFirst,
        duration: const Duration(milliseconds: 200),
      ),
    ]);
  }

  // ═══ Compact field row ═══
  Widget _fieldRow(String label, String value, {
    required Color dividerColor, VoidCallback? onTap,
    bool multiline = false,
    bool isLast = false,
  }) {
    final hasValue = value.isNotEmpty;
    return Column(
      children: [
        InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(6),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
            child: Row(
              crossAxisAlignment: multiline ? CrossAxisAlignment.start : CrossAxisAlignment.center,
              children: [
                SizedBox(
                  width: 72,
                  child: Text(label, style: TextStyle(fontSize: 13, color: _isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted)),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    hasValue ? value : '(未设置)',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: hasValue ? FontWeight.w500 : FontWeight.normal,
                      color: hasValue
                          ? (_isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary)
                          : (_isDark ? PixelTheme.darkTextMuted.withValues(alpha: 0.5) : PixelTheme.textMuted.withValues(alpha: 0.5)),
                    ),
                    maxLines: multiline ? 3 : 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (onTap != null)
                  Icon(Icons.chevron_right, size: 16, color: _isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted),
              ],
            ),
          ),
        ),
        if (!isLast) Divider(height: 1, color: dividerColor, indent: 4, endIndent: 4),
      ],
    );
  }

  // ═══ Static field editing ═══

  Future<void> _editStaticChip(String label, String type, String key, List<String> options) async {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final current = _getStaticValue(key);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: isDark ? PixelTheme.darkSurface : PixelTheme.cardBackground,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(label, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary)),
        content: Wrap(spacing: 8, runSpacing: 8, children: options.map((opt) {
          final isSel = opt == current;
          final display = opt.isEmpty ? '(不指定)' : opt;
          return GestureDetector(
            onTap: () => Navigator.pop(ctx, opt),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              decoration: BoxDecoration(
                gradient: isSel ? PixelTheme.primaryGradient : null,
                color: isSel ? null : (isDark ? PixelTheme.darkElevated : PixelTheme.surfaceVariant),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(display, style: TextStyle(fontSize: 13, fontWeight: isSel ? FontWeight.w600 : FontWeight.normal, color: isSel ? Colors.white : (isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary))),
            ),
          );
        }).toList()),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消'))],
      ),
    );
    if (result != null && result != current) {
      await MemoryCache.instance.set(type, key, result, confirmed: true);
      _refresh();
    }
  }

  Future<void> _editStaticDate() async {
    final now = DateTime.now();
    final current = _memory.birthday;
    final initial = current.isNotEmpty ? DateTime.tryParse(current) ?? now : now;
    final picked = await showDatePicker(context: context, initialDate: initial, firstDate: DateTime(1900), lastDate: now);
    if (picked != null) {
      final v = '${picked.year}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
      if (v != current) {
        await MemoryCache.instance.set('static', 'birthday', v, confirmed: true);
        _refresh();
      }
    }
  }

  String _getStaticValue(String key) {
    switch (key) {
      case 'gender': return _memory.gender;
      case 'nativeLanguage': return _memory.nativeLanguage;
      default: return '';
    }
  }

  // ═══ 开放类别记忆区（AI 提取的非预设字段） ═══

  static const _openCategoryMeta = {
    'interest':   ('兴趣爱好', Icons.favorite_outline, '收录娱乐、阅读、影视等偏好'),
    'fact':       ('个人事实', Icons.lightbulb_outline, '杂项个人信息'),
    'experience': ('经历事件', Icons.auto_stories, '过往经历和重要事件'),
    'relationship': ('人际关系', Icons.people_outline, '家人、朋友、同事等'),
    'health':     ('健康养生', Icons.monitor_heart_outlined, '饮食、运动、健康相关'),
    'professional': ('职业工作', Icons.work_outline, '工作、技能、职业发展'),
    'plan':       ('计划目标', Icons.flag_outlined, '未来计划和目标'),
  };

  List<Widget> _buildOpenCategorySections(Color textPrimary, Color textMuted, Color dividerColor) {
    final sections = <Widget>[];
    for (final cat in _openCategoryMeta.keys) {
      final entries = _openEntries[cat];
      if (entries == null || entries.isEmpty) continue;
      final meta = _openCategoryMeta[cat]!;
      sections.add(const SizedBox(height: 4));
      sections.add(_buildSection(
        meta.$1, meta.$2, cat,
        children: [
          for (final entry in entries)
            _buildOpenMemoryCard(entry, textPrimary, textMuted, dividerColor),
        ],
        textPrimary: textPrimary, textMuted: textMuted,
      ));
    }
    return sections;
  }

  /// Card for an open-category memory entry with link indicator and actions.
  Widget _buildOpenMemoryCard(MemoryEntry entry, Color textPrimary, Color textMuted, Color dividerColor) {
    final confColor = entry.confidence == 'high'
        ? PixelTheme.success
        : entry.confidence == 'low'
            ? PixelTheme.warning
            : PixelTheme.brandBlue;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: PixelCard(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          // Content
          Text(entry.content, style: TextStyle(fontSize: 13, color: textPrimary, height: 1.4)),
          const SizedBox(height: 10),
          // Meta row
          Row(children: [
            _badge(entry.confidence == 'high' ? '高' : entry.confidence == 'low' ? '低' : '中', confColor),
            const SizedBox(width: 6),
            if (entry.key != null) ...[
              _badge(entry.key!, textMuted),
              const SizedBox(width: 6),
            ],
            Text(_timeAgo(entry.createdAt), style: TextStyle(fontSize: 10, color: textMuted)),
            const Spacer(),
            // Delete
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () async {
                await MemoryCache.instance.remove(entry.category, entry.key ?? '');
                _refresh();
              },
              child: Icon(Icons.close, size: 16, color: textMuted.withValues(alpha: 0.5)),
            ),
          ]),
        ]),
      ),
    );
  }

  String _timeAgo(DateTime dt) {
    final diff = DateTime.now().difference(dt);
    if (diff.inDays > 30) return '${diff.inDays ~/ 30}月前';
    if (diff.inDays > 0) return '${diff.inDays}天前';
    if (diff.inHours > 0) return '${diff.inHours}小时前';
    return '刚刚';
  }

  Widget _badge(String label, Color color) => Container(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2), decoration: BoxDecoration(color: color.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(4)), child: Text(label, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: color)));

  // ═══ Search ═══

  void _onSearchChanged() {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 300), () {
      final q = _searchController.text.trim();
      if (q == _searchQuery) return;
      setState(() => _searchQuery = q);
      if (q.isNotEmpty) {
        _performSearch(q);
      } else {
        setState(() => _searchResults = []);
      }
    });
  }

  Future<void> _performSearch(String query) async {
    try {
      final results = await MemoryCache.instance.retrieveRelevant(query, topK: 20);
      if (mounted && _searchController.text.trim() == query) {
        setState(() => _searchResults = results);
      }
    } catch (_) {}
  }

  Widget _buildSearchBar(Color textMuted) {
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: BorderSide(
        color: _isDark ? PixelTheme.darkBorderSubtle : PixelTheme.border,
      ),
    );
    final focusBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: PixelTheme.brandBlue, width: 1.5),
    );

    return TextField(
      controller: _searchController,
      style: TextStyle(fontSize: 13, color: _isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary),
      decoration: InputDecoration(
        hintText: '搜索记忆...',
        hintStyle: TextStyle(fontSize: 13, color: textMuted),
        prefixIcon: Icon(Icons.search, size: 18, color: textMuted),
        suffixIcon: _searchQuery.isNotEmpty
            ? InkWell(
                onTap: () {
                  _searchController.clear();
                  setState(() {
                    _searchQuery = '';
                    _searchResults = [];
                  });
                },
                child: Icon(Icons.close, size: 16, color: textMuted),
              )
            : null,
        filled: true,
        fillColor: _isDark ? PixelTheme.darkSurface : PixelTheme.surfaceVariant,
        border: border,
        enabledBorder: border,
        focusedBorder: focusBorder,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      ),
    );
  }

  List<Widget> _buildSearchResultChildren(Color textPrimary, Color textMuted) {
    if (_searchResults.isEmpty && _searchQuery.isNotEmpty) {
      return [
        Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Text('未找到相关记忆', style: TextStyle(color: textMuted)),
          ),
        ),
      ];
    }

    return [
      Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text('搜索结果 (${_searchResults.length})', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: textPrimary)),
      ),
      for (final entry in _searchResults)
        _buildOpenMemoryCard(entry, textPrimary, textMuted, _isDark ? PixelTheme.darkBorderSubtle : PixelTheme.border),
    ];
  }

}
