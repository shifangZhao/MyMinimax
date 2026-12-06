import '../domain/user_memory.dart';
import 'memory_cache.dart';

class MemoryRepository {

  MemoryRepository({MemoryCache? cache}) : _cache = cache ?? MemoryCache.instance;
  final MemoryCache _cache;

  MemoryCache get cache => _cache;

  // ── 初始化 ──

  Future<void> init() async {
    await _cache.load();
  }

  // ── 加载 ──

  Future<UserMemory> loadMemory() async {
    await _cache.load();
    return _toUserMemory();
  }

  UserMemory _toUserMemory() {
    return UserMemory(
      birthday: _cache.get('static', 'birthday') ?? '',
      gender: _cache.get('static', 'gender') ?? '',
      nativeLanguage: _cache.get('static', 'nativeLanguage') ?? '',
      knowledgeBackground: _cache.get('dynamic', 'knowledgeBackground') ?? '',
      currentIdentity: _cache.get('dynamic', 'currentIdentity') ?? '',
      location: _cache.get('dynamic', 'location') ?? '',
      usingLanguage: _cache.get('dynamic', 'usingLanguage') ?? '',
      shortTermGoals: _cache.get('dynamic', 'shortTermGoals') ?? '',
      shortTermInterests: _cache.get('dynamic', 'shortTermInterests') ?? '',
      behaviorHabits: _cache.get('dynamic', 'behaviorHabits') ?? '',
      namePreference: _cache.get('dynamic', 'namePreference') ?? '',
      answerStyle: _cache.get('preference', 'answerStyle') ?? '',
      detailLevel: _cache.get('preference', 'detailLevel') ?? '',
      formatPreference: _cache.get('preference', 'formatPreference') ?? '',
      visualPreference: _cache.get('preference', 'visualPreference') ?? '',
      communicationRules: _cache.get('notice', 'communicationRules') ?? '',
      prohibitedItems: _cache.get('notice', 'prohibitedItems') ?? '',
      otherRequirements: _cache.get('notice', 'otherRequirements') ?? '',
    );
  }

}
