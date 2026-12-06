import 'task.dart';

/// 一个到期任务在当前时刻应该做什么。
enum DueDecisionKind { none, run, miss }

/// 纯决策结果：不读写数据库、不碰平台通道。
///
/// - [DueDecisionKind.none]：未到期或任务非活跃。
/// - [DueDecisionKind.run]：补跑一次，[scheduledAt] 为原计划时刻（用于幂等去重）。
/// - [DueDecisionKind.miss]：记录为已错过，[scheduledAt] 为第一个错过的计划时刻。
class DueDecision {
  const DueDecision._(this.kind, this.scheduledAt);

  const DueDecision.none() : this._(DueDecisionKind.none, null);

  const DueDecision.run(DateTime at) : this._(DueDecisionKind.run, at);

  const DueDecision.miss(DateTime at) : this._(DueDecisionKind.miss, at);

  final DueDecisionKind kind;
  final DateTime? scheduledAt;
}

/// App 运行期间的 30 秒轮询和 UI 共用同一套“错过怎么办”的判定。
class TaskDuePlanner {
  static const runOnce = 'run_once';
  static const skip = 'skip';

  static DueDecision decide(Task task, DateTime now) {
    if (!task.isActive) return const DueDecision.none();
    final scheduledAt = task.nextRunAt;
    if (scheduledAt == null || scheduledAt.isAfter(now)) {
      return const DueDecision.none();
    }
    return task.catchUpPolicy == runOnce
        ? DueDecision.run(scheduledAt)
        : DueDecision.miss(scheduledAt);
  }
}
