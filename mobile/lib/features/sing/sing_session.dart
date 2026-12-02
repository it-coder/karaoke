/// 一次演唱的会话状态。
///
/// 之前演唱页用 `_isPlaying` / `_started` / `_preparing` 几个互相独立的布尔量，
/// 组合出的"非法状态"比合法状态还多：点了播放却没开麦、开了麦却没播伴奏、
/// 先开麦后播放导致采集时间基错位（S4-20 的直接原因）。
///
/// 这里把它收成一条单向主干 + 两个分叉：
///
/// ```
/// idle → preparing → countdown → singing ⇄ paused
///                        ↓            ↓
///                       (跳过)      finished → (重唱) → countdown
/// ```
///
/// 本类只负责**迁移规则**，不碰播放器、不碰麦克风，因此可以纯单测。
enum SingStage {
  /// 还没开始，页面上是「开始演唱」
  idle,

  /// 提取音轨、加载播放器、申请麦克风权限
  preparing,

  /// 倒数，伴奏与采集都还没开始
  countdown,

  /// 正在演唱：伴奏在放、麦克风在录、歌词在滚
  singing,

  /// 演唱中暂停
  paused,

  /// 唱完（或用户主动结束），已出分
  finished,
}

extension SingStageX on SingStage {
  /// 伴奏/采集是否处于"进行中"（含暂停）。用于决定要不要画跟唱提示条。
  bool get isActive => this == SingStage.singing || this == SingStage.paused;

  /// 是否处于过渡态。过渡态里主按钮不可重复点击。
  bool get isBusy => this == SingStage.preparing || this == SingStage.countdown;
}

/// 状态机本体。所有迁移方法都对非法调用静默无操作，调用方不需要事先判断。
class SingSession {
  SingStage stage = SingStage.idle;

  /// 倒数剩余秒数。仅在 [SingStage.countdown] 有意义。
  int countdownValue = 0;

  bool get isActive => stage.isActive;
  bool get isBusy => stage.isBusy;

  /// 能否发起一次新的演唱（从 idle 或已经出分的 finished 重来）。
  bool get canStart => stage == SingStage.idle || stage == SingStage.finished;

  /// 进入准备阶段。[canStart] 为 false 时无操作。
  void prepare() {
    if (!canStart) return;
    stage = SingStage.preparing;
    countdownValue = 0;
  }

  /// 准备完成，开始倒数。[from] 为 0 表示不倒数，直接进入演唱。
  ///
  /// 真实曲目的首行常常是「3... 2... 1...」，那种情况下由歌自己倒数，
  /// 页面会传 `from: 0`，避免出现两次倒数。
  void startCountdown({int from = 3}) {
    if (stage != SingStage.preparing) return;
    if (from <= 0) {
      stage = SingStage.singing;
      countdownValue = 0;
      return;
    }
    stage = SingStage.countdown;
    countdownValue = from;
  }

  /// 倒数走一秒。返回 true 表示倒数结束、已经切到 [SingStage.singing]。
  bool tickCountdown() {
    if (stage != SingStage.countdown) return false;
    countdownValue -= 1;
    if (countdownValue > 0) return false;
    countdownValue = 0;
    stage = SingStage.singing;
    return true;
  }

  /// 跳过剩余倒数。
  bool skipCountdown() {
    if (stage != SingStage.countdown) return false;
    countdownValue = 0;
    stage = SingStage.singing;
    return true;
  }

  void pause() {
    if (stage != SingStage.singing) return;
    stage = SingStage.paused;
  }

  void resume() {
    if (stage != SingStage.paused) return;
    stage = SingStage.singing;
  }

  /// 收尾（唱完自动触发，或用户点「结束」）。倒数中被打断也算收尾。
  void finish() {
    if (stage == SingStage.finished) return;
    stage = SingStage.finished;
    countdownValue = 0;
  }

  /// 重唱：回到倒数，从头再来。
  void restart({int from = 3}) {
    if (stage != SingStage.finished) return;
    if (from <= 0) {
      stage = SingStage.singing;
      countdownValue = 0;
      return;
    }
    stage = SingStage.countdown;
    countdownValue = from;
  }

  /// 放弃本次演唱，回到 idle（准备失败、权限被拒、用户退出）。
  void abort() {
    stage = SingStage.idle;
    countdownValue = 0;
  }

  /// 是否已经播到结尾，应当自动收尾。
  ///
  /// [toleranceMs] 是提前量：等精确到最后一毫秒再停，UI 上会多出一次
  /// "唱完了但还没出分"的空窗。留 150ms 让评分与界面切换衔接得上。
  bool shouldAutoFinish(int positionMs, int durationMs, {int toleranceMs = 150}) {
    if (stage != SingStage.singing) return false;
    if (durationMs <= 0) return false;
    return positionMs >= durationMs - toleranceMs;
  }
}
