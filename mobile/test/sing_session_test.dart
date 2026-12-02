import 'package:flutter_test/flutter_test.dart';
import 'package:karaoke_mobile/features/sing/sing_session.dart';

void main() {
  group('正常主干', () {
    test('从 idle 走到 singing 需要经过 preparing', () {
      final s = SingSession();
      expect(s.stage, SingStage.idle);
      s.prepare();
      expect(s.stage, SingStage.preparing);
      s.startCountdown(from: 3);
      expect(s.stage, SingStage.countdown);
      expect(s.countdownValue, 3);

      expect(s.tickCountdown(), isFalse);
      expect(s.countdownValue, 2);
      expect(s.tickCountdown(), isFalse);
      expect(s.tickCountdown(), isTrue);
      expect(s.stage, SingStage.singing);
      expect(s.countdownValue, 0);
    });

    test('from: 0 时跳过倒数，直接演唱', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 0);
      expect(s.stage, SingStage.singing);
    });

    test('暂停与继续可以来回切', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 0);
      s.pause();
      expect(s.stage, SingStage.paused);
      s.resume();
      expect(s.stage, SingStage.singing);
      expect(s.isActive, isTrue);
    });

    test('finished 之后可以重唱回到倒数', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 0);
      s.finish();
      expect(s.stage, SingStage.finished);
      expect(s.canStart, isTrue);
      s.restart(from: 3);
      expect(s.stage, SingStage.countdown);
      expect(s.countdownValue, 3);
    });
  });

  group('非法迁移不改变状态', () {
    test('idle 直接 startCountdown 无效', () {
      final s = SingSession();
      s.startCountdown(from: 3);
      expect(s.stage, SingStage.idle);
    });

    test('singing 状态下 prepare 无效（防止重复起唱）', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 0);
      s.prepare();
      expect(s.stage, SingStage.singing);
    });

    test('未在演唱时 pause / resume 无效', () {
      final s = SingSession();
      s.pause();
      expect(s.stage, SingStage.idle);
      s.resume();
      expect(s.stage, SingStage.idle);
    });

    test('重复 finish 是幂等的', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 0);
      s.finish();
      s.finish();
      expect(s.stage, SingStage.finished);
    });

    test('非 finished 时 restart 无效', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 0);
      s.restart();
      expect(s.stage, SingStage.singing);
    });

    test('abort 回到 idle 并清掉倒数', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 3);
      s.abort();
      expect(s.stage, SingStage.idle);
      expect(s.countdownValue, 0);
    });
  });

  group('倒计时边界', () {
    test('跳过倒数直接进入演唱', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 3);
      expect(s.skipCountdown(), isTrue);
      expect(s.stage, SingStage.singing);
    });

    test('非倒数状态下跳过返回 false', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 0);
      expect(s.skipCountdown(), isFalse);
    });
  });

  group('自动收尾判定', () {
    test('播到结尾前 150ms 内触发', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 0);
      expect(s.shouldAutoFinish(183409 - 300, 183409), isFalse);
      expect(s.shouldAutoFinish(183409 - 150, 183409), isTrue);
      expect(s.shouldAutoFinish(183409, 183409), isTrue);
    });

    test('暂停时不会自动收尾', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 0);
      s.pause();
      expect(s.shouldAutoFinish(200000, 183409), isFalse);
    });

    test('时长未知时不自动收尾', () {
      final s = SingSession()..prepare();
      s.startCountdown(from: 0);
      expect(s.shouldAutoFinish(99999, 0), isFalse);
    });
  });
}
